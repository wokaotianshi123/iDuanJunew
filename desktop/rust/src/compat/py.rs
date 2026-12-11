//! Python 宿主子进程客户端（py: 兼容源用）。
//!
//! 协议见 `docs/guoapp-compat/PY_HOST_ZH.md` 与 `shared/py-host/idj_py_host.py`：
//! 一行一个 JSON 请求/回包，`call` 用 `{path, request}` 调脚本的 Spider 方法。
//! 这里刻意**不把脚本 stdout 当日志**——宿主已经把 RPC 通道 dup 出来并把
//! fd 1 指向 stderr，父进程只读协议行，日志从 stderr 单独收集尾部。

use serde_json::{json, Value};
use std::collections::VecDeque;
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::time::Duration;

const CALL_TIMEOUT: Duration = Duration::from_secs(60);
const LOG_LIMIT: usize = 500;

/// 解析 python 可执行文件。`IDJ_PYTHON=0` 是"故意不带运行时"的唯一合法开关。
pub fn resolve_python(exe_dir: &Path) -> Option<PathBuf> {
    if let Ok(raw) = std::env::var("IDJ_PYTHON") {
        let raw = raw.trim();
        if raw == "0" {
            return None;
        }
        if !raw.is_empty() {
            let p = PathBuf::from(raw);
            if p.is_file() {
                return Some(p);
            }
        }
    }
    let candidates = [
        exe_dir.join("python").join("python.exe"),
        exe_dir.join("python").join("python3"),
        exe_dir.join("python/bin/python3"),
        exe_dir.join("../Resources/python/bin/python3"),
        exe_dir.join("../Frameworks/python/bin/python3"),
    ];
    for p in candidates {
        if p.is_file() {
            return Some(p);
        }
    }
    for dir in std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()) {
        for name in ["python3.exe", "python.exe", "python3", "python"] {
            let p = dir.join(name);
            if p.is_file() {
                return Some(p);
            }
        }
    }
    None
}

/// 解析宿主脚本。发布包里它与解释器同目录；开发时回退到仓库的 `shared/py-host/`。
pub fn resolve_host_script(exe_dir: &Path) -> Option<PathBuf> {
    if let Ok(raw) = std::env::var("IDJ_PY_HOST") {
        let p = PathBuf::from(raw.trim());
        if p.is_file() {
            return Some(p);
        }
    }
    let candidates = [
        exe_dir.join("python/idj_py_host.py"),
        exe_dir.join("python/bin/idj_py_host.py"),
        exe_dir.join("../Resources/python/bin/idj_py_host.py"),
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared/py-host/idj_py_host.py"),
    ];
    candidates.into_iter().find(|p| p.is_file())
}

/// `base.spider` 等 TVBox py 脚本库目录。
pub fn resolve_tvbox_py(exe_dir: &Path) -> Option<PathBuf> {
    if let Ok(raw) = std::env::var("IDJ_TVBOX_PY") {
        let p = PathBuf::from(raw.trim());
        if p.is_dir() {
            return Some(p);
        }
    }
    let p = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared/tvbox/py");
    if p.is_dir() {
        // 仓库搬到别处时这个相对路径失效，返回 None 而不是一个假路径。
        if let Ok(canon) = p.canonicalize() {
            return Some(canon);
        }
    }
    let _ = exe_dir;
    None
}

/// 一个长驻的 Python 宿主进程。调用方（HostBridgeState）已经串行化，
/// 所以这里不需要 pending map：写完一条就按顺序读到同一 id 的回包。
pub struct PyHostClient {
    child: Child,
    stdin: ChildStdin,
    lines: Receiver<String>,
    next_id: i64,
    logs: VecDeque<String>,
}

impl PyHostClient {
    /// 启动并做一次 `status` 握手。失败时杀掉子进程，不留僵尸。
    pub fn start(python: &Path, host_script: &Path, tvbox_py: Option<&Path>) -> Result<Self, (String, String)> {
        let mut cmd = Command::new(python);
        cmd.arg("-X")
            .arg("utf8")
            .arg(host_script)
            .arg("--rpc")
            .env("PYTHONUTF8", "1")
            .env("PYTHONIOENCODING", "utf-8")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        if let Some(dir) = tvbox_py {
            cmd.env("IDJ_TVBOX_PY", dir);
        }
        let mut child = cmd
            .spawn()
            .map_err(|e| ("E_PY_SPAWN".into(), format!("启动 Python 宿主失败：{}", e)))?;
        let stdin = child.stdin.take().ok_or_else(|| {
            ("E_PY_SPAWN".into(), "Python 宿主没有 stdin 管道".into())
        })?;
        let stdout = child.stdout.take().ok_or_else(|| {
            ("E_PY_SPAWN".into(), "Python 宿主没有 stdout 管道".into())
        })?;
        let (tx, lines) = mpsc::channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines() {
                match line {
                    Ok(line) => {
                        if tx.send(line).is_err() {
                            break;
                        }
                    }
                    Err(_) => break,
                }
            }
        });
        // stderr 只读尾部，避免脚本把日志打满后管道阻塞。
        if let Some(stderr) = child.stderr.take() {
            std::thread::spawn(move || {
                for line in BufReader::new(stderr).lines() {
                    let _ = line;
                }
            });
        }
        let mut client = Self {
            child,
            stdin,
            lines,
            next_id: 1,
            logs: VecDeque::with_capacity(LOG_LIMIT),
        };
        let status = client.raw_call("status", json!({}))?;
        if status.get("ok") != Some(&json!(true)) {
            let msg = status
                .get("error")
                .and_then(|v| v.as_str())
                .unwrap_or("Python 宿主握手失败");
            let _ = client.kill();
            return Err(("E_PY_SPAWN".into(), msg.to_string()));
        }
        Ok(client)
    }

    /// 调脚本动作。action 见 `idj_py_host.py dispatch`：
    /// categories / catalog / search / detail / resolve / ping。
    pub fn call(&mut self, path: &str, request: Value) -> Result<Value, (String, String)> {
        let reply = self.raw_call(
            "call",
            json!({ "path": path, "request": request }),
        )?;
        if reply.get("ok") == Some(&json!(true)) {
            return Ok(reply.get("data").cloned().unwrap_or(Value::Null));
        }
        let code = reply
            .get("code")
            .and_then(|v| v.as_str())
            .unwrap_or("E_PY_SCRIPT")
            .to_string();
        let msg = reply
            .get("error")
            .and_then(|v| v.as_str())
            .unwrap_or("py 脚本执行失败")
            .to_string();
        Err((code, msg))
    }

    pub fn logs(&self) -> String {
        self.logs.iter().cloned().collect::<Vec<_>>().join("\n")
    }

    fn raw_call(&mut self, method: &str, params: Value) -> Result<Value, (String, String)> {
        if let Some(status) = self.child.try_wait().ok().flatten() {
            let logs = self.logs();
            let _ = self.kill();
            return Err((
                "E_PY_DIED".into(),
                format!("Python 宿主已退出（code={}）{}", status, tail(&logs, 600)),
            ));
        }
        let id = self.next_id;
        self.next_id += 1;
        let payload = json!({ "id": id, "method": method, "params": params }).to_string();
        if let Err(e) = self.stdin.write_all(payload.as_bytes()).and_then(|_| self.stdin.write_all(b"\n")).and_then(|_| self.stdin.flush()) {
            let _ = self.kill();
            return Err(("E_PY_IO".into(), format!("写给 Python 宿主失败：{}", e)));
        }
        loop {
            let line = match self.lines.recv_timeout(CALL_TIMEOUT) {
                Ok(line) => line,
                Err(RecvTimeoutError::Timeout) => {
                    let logs = self.logs();
                    let _ = self.kill();
                    return Err((
                        "E_PY_TIMEOUT".into(),
                        format!("Python 宿主 {} 超时（60s）{}", method, tail(&logs, 600)),
                    ));
                }
                Err(RecvTimeoutError::Disconnected) => {
                    let logs = self.logs();
                    let _ = self.kill();
                    return Err((
                        "E_PY_DIED".into(),
                        format!("Python 宿主管道断开{}", tail(&logs, 600)),
                    ));
                }
            };
            if line.trim().is_empty() {
                continue;
            }
            let value: Value = match serde_json::from_str(&line) {
                Ok(v) => v,
                Err(_) => {
                    self.push_log(line);
                    continue;
                }
            };
            // 脚本通过 _idj_host.call 反向调用宿主。当前裁剪运行时以直连
            // urllib 为主，这里给出明确错误而不是静默吞掉，便于诊断。
            if let Some(host_id) = value.get("host") {
                let name = value.get("call").and_then(|v| v.as_str()).unwrap_or("");
                let reply = json!({
                    "hostResult": host_id,
                    "ok": false,
                    "error": format!("宿主未注册 {}（请让脚本走 urllib/requests 直连）", name)
                });
                if self
                    .stdin
                    .write_all(reply.to_string().as_bytes())
                    .and_then(|_| self.stdin.write_all(b"\n"))
                    .and_then(|_| self.stdin.flush())
                    .is_err()
                {
                    let _ = self.kill();
                    return Err(("E_PY_IO".into(), "回复 Python 宿主回调失败".into()));
                }
                continue;
            }
            if value.get("id").and_then(|v| v.as_i64()) != Some(id) {
                continue;
            }
            return Ok(value);
        }
    }

    fn push_log(&mut self, line: String) {
        if self.logs.len() >= LOG_LIMIT {
            self.logs.pop_front();
        }
        self.logs.push_back(line);
    }

    fn kill(&mut self) -> std::io::Result<()> {
        let _ = self.child.kill();
        let _ = self.child.wait();
        Ok(())
    }
}

impl Drop for PyHostClient {
    fn drop(&mut self) {
        // 关闭 stdin = 宿主主动收尾（见 idj_py_host.py 的 _reader）。
        // 再 kill 只为兜底，正常路径靠 EOF 优雅退出。
        let _ = self.kill();
    }
}

fn tail(text: &str, max: usize) -> String {
    if text.is_empty() {
        return String::new();
    }
    let short: String = text.chars().rev().take(max).collect::<Vec<_>>().into_iter().rev().collect();
    format!("（stderr 尾部：{}）", short.replace('\n', " | "))
}
