//! Python 宿主子进程客户端（py: 兼容源用）。
//!
//! 协议见 `docs/guoapp-compat/PY_HOST_ZH.md` 与 `shared/py-host/idj_py_host.py`：
//! 一行一个 JSON 请求/回包，`call` 用 `{path, request}` 调脚本的 Spider 方法。
//! 这里刻意**不把脚本 stdout 当日志**——宿主已经把 RPC 通道 dup 出来并把
//! fd 1 指向 stderr，父进程只读协议行，日志从 stderr 单独收集尾部。

use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::{Arc, Mutex};
use std::time::Duration;

const CALL_TIMEOUT: Duration = Duration::from_secs(60);
const LOG_LIMIT: usize = 500;

/// Windows 上让子进程不弹控制台窗口。
///
/// Flutter 桌面端是 GUI 子系统（`windows_subsystem = "windows"`），它 spawn 一个
/// 控制台程序（python.exe / 侧车 .exe）时，Windows 默认会给子进程分配一个新的
/// 控制台窗口——用户看到的就是「黑框闪一下」。`CREATE_NO_WINDOW` 让子进程
/// 不接管也没有新控制台，stdin/stdout 管道照常工作。
///
/// 其它平台是空操作。
#[cfg(windows)]
pub fn hide_console_window(cmd: &mut Command) {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    cmd.creation_flags(CREATE_NO_WINDOW);
}

#[cfg(not(windows))]
pub fn hide_console_window(_cmd: &mut Command) {}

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

/// `base.spider` 等 TVBox py 脚本库目录（含 `ios_site/` 那套 requests/lxml/Crypto shim）。
///
/// 查找顺序：
/// 1. `IDJ_TVBOX_PY` 环境变量（开发/排障用）
/// 2. `<exe目录>/tvbox-py`（发布包约定；打包脚本把 `shared/tvbox/py` 同步到这里）
/// 3. `<exe目录>/../Resources/tvbox-py`（macOS .app 的 Resources）
/// 4. `CARGO_MANIFEST_DIR/../../shared/tvbox/py`（仅 `cargo test`/`cargo run` 时有意义）
///
/// 第 4 条以前是唯一路径，导致发布包里恒为 None：`requests`/`Crypto` 都 import
/// 不到，py 源一跑就 `ModuleNotFoundError`。
pub fn resolve_tvbox_py(exe_dir: &Path) -> Option<PathBuf> {
    if let Ok(raw) = std::env::var("IDJ_TVBOX_PY") {
        let p = PathBuf::from(raw.trim());
        if p.is_dir() {
            return Some(p);
        }
    }
    let candidates = [
        exe_dir.join("tvbox-py"),
        exe_dir.join("../Resources/tvbox-py"),
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared/tvbox/py"),
    ];
    for p in candidates {
        if p.is_dir() {
            // 能规范化就规范化；失败时仍返回，避免 Windows 上长路径/权限问题误伤。
            return Some(p.canonicalize().unwrap_or(p));
        }
    }
    None
}

/// 一个长驻的 Python 宿主进程。
///
/// 早先所有调用都被 `&mut self` 串行化，`/proxy` 这类从 axum 线程进来的
/// 请求根本发不出 RPC。现在把「写 stdin」和「读 stdout」拆成两个可共享
/// 的半边：写侧带锁，读侧由一个专职线程把回包按 id 塞进 `pending`，
/// 任何线程都能凭 id 等待自己的回包。
pub struct PyHostClient {
    child: Mutex<Child>,
    stdin: Mutex<ChildStdin>,
    /// RPC id → 等待者。读线程收到带 id 的回包后填进这里并唤醒。
    pending: Mutex<HashMap<i64, mpsc::Sender<Value>>>,
    next_id: AtomicI64,
    logs: Mutex<VecDeque<String>>,
    /// `_idj_host.call` 的执行器。由 `HostBridgeState` 注入，让 py 源发出的
    /// 请求真正走宿主自己的 HTTP 栈（带域名白名单、cookie jar、代理与超时策略）。
    host_exec: Mutex<Option<HostExec>>,
    /// 读线程还活着时为 true；子进程没了要能立刻让所有等待者失败。
    alive: AtomicBool,
}

/// `name` + `args_json` → `{"v": ...}` 或 `{"e": "..."}`。
pub type HostExec = std::sync::Arc<dyn Fn(&str, &str) -> Value + Send + Sync>;

impl PyHostClient {
    /// 注入宿主回调执行器（在 `start` 之后、首次 `call` 之前设一次即可）。
    pub fn set_host_exec(&self, exec: HostExec) {
        *self.host_exec.lock().unwrap_or_else(|e| e.into_inner()) = Some(exec);
    }

    /// 还没注入执行器时需要补一次。
    pub fn needs_host_exec(&self) -> bool {
        self.host_exec
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_none()
    }

    /// 启动并做一次 `status` 握手。失败时杀掉子进程，不留僵尸。
    pub fn start(python: &Path, host_script: &Path, tvbox_py: Option<&Path>) -> Result<Arc<Self>, (String, String)> {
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
        // Windows：不弹黑色 cmd 窗口。Gui 子系统进程 spawn 控制台程序时，
        // 系统默认会新建一个控制台窗口，表现为「闪一下黑框」。
        hide_console_window(&mut cmd);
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
                    // 诊断开关：IDJ_PY_DEBUG=1 时把 py 侧 stderr 转发出来。
                    if std::env::var("IDJ_PY_DEBUG").as_deref() == Ok("1") {
                        if let Ok(line) = line {
                            eprintln!("[py] {}", line);
                        }
                    }
                }
            });
        }
        let client = Arc::new(Self {
            child: Mutex::new(child),
            stdin: Mutex::new(stdin),
            pending: Mutex::new(HashMap::new()),
            next_id: AtomicI64::new(1),
            logs: Mutex::new(VecDeque::with_capacity(LOG_LIMIT)),
            host_exec: Mutex::new(None),
            alive: AtomicBool::new(true),
        });
        client.spawn_reader(lines);
        // 这里用 `client.raw_call` 而不是 `Self::raw_call`：握手失败时
        // 只有 client 手里的 child 能杀掉，丢了就留僵尸。
        let status = client.raw_call("status", json!({}))?;
        if status.get("ok") != Some(&json!(true)) {
            let msg = status
                .get("error")
                .and_then(|v| v.as_str())
                .unwrap_or("Python 宿主握手失败");
            client.kill();
            return Err(("E_PY_SPAWN".into(), msg.to_string()));
        }
        Ok(client)
    }

    /// 专职读线程：把回包按 id 交给等待者，其它行（host 回调 / 非 JSON）就地处理。
    ///
    /// 这一层是 `/proxy` 能工作的关键 —— 代理请求从 axum 线程进来，
    /// 和插件调用并发向同一个 py 进程发 RPC，回包顺序不可预期，
    /// 必须靠 id 路由而不是「读完下一条」。
    fn spawn_reader(self: &Arc<Self>, lines: mpsc::Receiver<String>) {
        let weak = Arc::downgrade(self);
        std::thread::spawn(move || {
            // 用 recv 而不是遍历迭代器：`Receiver` 在这里只被这个线程消费。
            while let Ok(line) = lines.recv() {
                let Some(client) = weak.upgrade() else { break };
                client.handle_line(&line);
            }
            if let Some(client) = weak.upgrade() {
                // 管道断了 = 子进程没了，所有等待者必须立刻失败，不能挂到超时。
                client.alive.store(false, Ordering::SeqCst);
                let mut map = client.pending.lock().unwrap_or_else(|e| e.into_inner());
                for (_, tx) in map.drain() {
                    let _ = tx.send(json!({ "ok": false, "error": "Python 宿主管道断开" }));
                }
            }
        });
    }

    fn handle_line(self: &Arc<Self>, line: &str) {
        if line.trim().is_empty() {
            return;
        }
        let value: Value = match serde_json::from_str(line) {
            Ok(v) => v,
            Err(_) => {
                self.push_log(line.to_string());
                return;
            }
        };
        // 脚本通过 _idj_host.call 反向调用宿主（http / inflate / proxyUrl）。
        if let Some(host_id) = value.get("host") {
            let name = value.get("call").and_then(|v| v.as_str()).unwrap_or("");
            let args = value.get("args").and_then(|v| v.as_str()).unwrap_or("{}");
            let exec = self.host_exec.lock().unwrap_or_else(|e| e.into_inner()).clone();
            let reply = match exec {
                Some(exec) => {
                    let result = exec(name, args);
                    let mut out = serde_json::Map::new();
                    out.insert("hostResult".into(), host_id.clone());
                    match result.get("e") {
                        Some(err) => {
                            out.insert("ok".into(), json!(false));
                            out.insert("error".into(), err.clone());
                        }
                        None => {
                            out.insert("ok".into(), json!(true));
                            out.insert(
                                "data".into(),
                                result.get("v").cloned().unwrap_or(Value::Null),
                            );
                        }
                    }
                    Value::Object(out)
                }
                None => json!({
                    "hostResult": host_id,
                    "ok": false,
                    "error": format!("宿主未注册 {}（PyHostClient 未注入 host_exec）", name)
                }),
            };
            let payload = reply.to_string();
            let mut stdin = self.stdin.lock().unwrap_or_else(|e| e.into_inner());
            let _ = stdin
                .write_all(payload.as_bytes())
                .and_then(|_| stdin.write_all(b"\n"))
                .and_then(|_| stdin.flush());
            return;
        }
        let Some(id) = value.get("id").and_then(|v| v.as_i64()) else {
            self.push_log(line.to_string());
            return;
        };
        let tx = self
            .pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&id);
        if let Some(tx) = tx {
            let _ = tx.send(value);
        } else {
            // 迟到的回包（调用方已超时放弃）：记一笔便于定位。
            self.push_log(format!("未匹配的回包 id={}", id));
        }
    }

    /// 调脚本动作。action 见 `idj_py_host.py dispatch`：
    /// categories / catalog / search / detail / resolve / proxy / ping。
    pub fn call(&self, path: &str, request: Value) -> Result<Value, (String, String)> {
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
        self.logs
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .cloned()
            .collect::<Vec<_>>()
            .join("\n")
    }

    fn raw_call(&self, method: &str, params: Value) -> Result<Value, (String, String)> {
        if !self.alive.load(Ordering::SeqCst) {
            return Err((
                "E_PY_DIED".into(),
                format!("Python 宿主已退出{}", tail(&self.logs(), 600)),
            ));
        }
        let id = self.next_id.fetch_add(1, Ordering::SeqCst);
        let (tx, rx) = mpsc::channel();
        self.pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(id, tx);

        let payload = json!({ "id": id, "method": method, "params": params }).to_string();
        let write_result = {
            let mut stdin = self.stdin.lock().unwrap_or_else(|e| e.into_inner());
            stdin
                .write_all(payload.as_bytes())
                .and_then(|_| stdin.write_all(b"\n"))
                .and_then(|_| stdin.flush())
        };
        if let Err(e) = write_result {
            self.pending
                .lock()
                .unwrap_or_else(|e2| e2.into_inner())
                .remove(&id);
            self.kill();
            return Err(("E_PY_IO".into(), format!("写给 Python 宿主失败：{}", e)));
        }

        match rx.recv_timeout(CALL_TIMEOUT) {
            Ok(reply) => {
                // 读线程已经把它从 pending 里摘走了，这里只管解释结果。
                if reply.get("error").and_then(|v| v.as_str()) == Some("Python 宿主管道断开") {
                    return Err((
                        "E_PY_DIED".into(),
                        format!("Python 宿主管道断开{}", tail(&self.logs(), 600)),
                    ));
                }
                Ok(reply)
            }
            Err(RecvTimeoutError::Timeout) => {
                self.pending
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .remove(&id);
                self.kill();
                Err((
                    "E_PY_TIMEOUT".into(),
                    format!("Python 宿主 {} 超时（60s）{}", method, tail(&self.logs(), 600)),
                ))
            }
            Err(RecvTimeoutError::Disconnected) => {
                self.pending
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .remove(&id);
                Err((
                    "E_PY_DIED".into(),
                    format!("Python 宿主管道断开{}", tail(&self.logs(), 600)),
                ))
            }
        }
    }

    fn push_log(&self, line: String) {
        let mut logs = self.logs.lock().unwrap_or_else(|e| e.into_inner());
        if logs.len() >= LOG_LIMIT {
            logs.pop_front();
        }
        logs.push_back(line);
    }

    fn kill(&self) {
        self.alive.store(false, Ordering::SeqCst);
        if let Ok(mut child) = self.child.lock() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

fn tail(text: &str, max: usize) -> String {
    if text.is_empty() {
        return String::new();
    }
    let short: String = text.chars().rev().take(max).collect::<Vec<_>>().into_iter().rev().collect();
    format!("（stderr 尾部：{}）", short.replace('\n', " | "))
}
