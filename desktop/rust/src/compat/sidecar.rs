//! guoappxp Go 侧车的极简客户端（XBPQ 源用）。
//!
//! 侧车是 `ADAPTER_ZH.md §1` 的已验证基线：只监听 127.0.0.1，统一走
//! `POST /api/request`。这里不实现 XBPQ 规则引擎——那是对照实现，端上
//! 原生引擎没落地前，侧车就是 XBPQ 源的执行层。找不到侧车时显式报
//! `E_SIDECAR_MISSING`，不静默把源标成可播。

use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

static SIDECAR: OnceLock<Mutex<Option<SidecarClient>>> = OnceLock::new();
static SOURCES: OnceLock<Mutex<HashMap<String, String>>> = OnceLock::new();

/// 找侧车可执行文件。发布包约定放在 `<exe目录>/guoapp-compat/`；
/// macOS 的 .app 里 exe 在 `Contents/MacOS`，打包脚本把侧车放在
/// `Contents/Resources/guoapp-compat/`，所以额外回退一层。
/// 开发时可用 `IDJ_COMPAT_SIDECAR` 指向本地编译产物。
pub fn resolve_sidecar(exe_dir: &Path) -> Option<PathBuf> {
    if let Ok(raw) = std::env::var("IDJ_COMPAT_SIDECAR") {
        let p = PathBuf::from(raw.trim());
        if p.is_file() {
            return Some(p);
        }
    }
    let candidates = [
        exe_dir.join("guoapp-compat/idj-guoa-compat.exe"),
        exe_dir.join("guoapp-compat/idj-guoa-compat"),
        exe_dir.join("../Resources/guoapp-compat/idj-guoa-compat"),
        exe_dir.join("idj-guoa-compat.exe"),
        exe_dir.join("idj-guoa-compat"),
    ];
    candidates.into_iter().find(|p| p.is_file())
}

/// 从 XBPQ 规则文本里抓站点根。常见字段都试一遍，取第一个像 URL 的。
pub fn rule_base(rule: &str) -> String {
    let value: Value = match serde_json::from_str(rule.trim()) {
        Ok(v) => v,
        Err(_) => return String::new(),
    };
    let mut objects = Vec::new();
    match &value {
        Value::Object(_) => objects.push(value.clone()),
        Value::Array(items) => objects.extend(items.iter().filter(|v| v.is_object()).cloned()),
        _ => {}
    }
    for key in ["主页url", "首页url", "请求", "分类url", "分类Url", "搜索url", "base", "baseUrl"] {
        for obj in &objects {
            if let Some(raw) = obj.get(key).and_then(|v| v.as_str()) {
                let trimmed = raw.trim();
                if trimmed.starts_with("http://") || trimmed.starts_with("https://") {
                    let clean = trimmed.split('{').next().unwrap_or(trimmed);
                    let clean = clean.trim_end_matches('/');
                    if !clean.is_empty() {
                        return clean.to_string();
                    }
                }
            }
        }
    }
    String::new()
}

/// 侧车以 `base` 为唯一键（`addCustomSource` 遇到重复网址直接报错），宿主这边
/// 却按规则 hash 缓存 source id。进程重启、或切换到「侧车已注册但本进程还没
/// 访问过」的源时，缓存没命中就会重复注册，侧车回
/// `该网址已存在，请直接编辑或更换`，上层把错误一抛，分类和列表就都不加载了。
/// 这里在重复错误时把已有源按 base 认领回来，而不是让整个源失效。
fn find_registered_source(
    client: &mut SidecarClient,
    base: &str,
) -> Result<Option<String>, (String, String)> {
    if base.trim().is_empty() {
        return Ok(None);
    }
    let reply = client.request(json!({ "action": "customSources" }))?;
    Ok(registered_id_from_reply(&reply, base))
}

/// 从侧车 `customSources` 回包里按 base 找已有源 id，兼容 `data.items`
/// 和顶层 `items` 两种信封形态。
fn registered_id_from_reply(reply: &Value, base: &str) -> Option<String> {
    let items = reply
        .get("data")
        .and_then(|v| v.get("items"))
        .and_then(|v| v.as_array())
        .or_else(|| reply.get("items").and_then(|v| v.as_array()))?;
    let wanted = normalize_base(base);
    items.iter().find_map(|item| {
        let id = item.get("id").and_then(|v| v.as_str())?;
        let row_base = item.get("base").and_then(|v| v.as_str()).unwrap_or("");
        (normalize_base(row_base) == wanted).then(|| id.to_string())
    })
}

/// 与侧车的 `strings.ToLower(strings.TrimRight(base, "/"))` 对齐。
fn normalize_base(value: &str) -> String {
    value.trim().trim_end_matches('/').to_ascii_lowercase()
}

fn is_duplicate_source_error(msg: &str) -> bool {
    let lower = msg.to_ascii_lowercase();
    msg.contains("该网址已存在")
        || msg.contains("已被其他源使用")
        || lower.contains("already exists")
}

/// 确保规则已经注册到侧车，返回侧车分配的 source id。
pub fn ensure_source(
    rt: tokio::runtime::Handle,
    exe_dir: &Path,
    data_dir: &Path,
    key: &str,
    name: &str,
    rule: &str,
) -> Result<String, (String, String)> {
    let sources = SOURCES.get_or_init(|| Mutex::new(HashMap::new()));
    if let Some(id) = sources.lock().ok().and_then(|m| m.get(key).cloned()) {
        return Ok(id);
    }
    let mut sidecar = with_sidecar(rt, exe_dir, data_dir)?;
    let client = sidecar
        .as_mut()
        .ok_or_else(|| ("E_SIDECAR".into(), "侧车未启动".into()))?;
    let base = rule_base(rule);
    let add = json!({
        "action": "addCustomSource",
        "name": name,
        "base": base,
        "rule": rule,
        "kind": "maccms"
    });
    let reply = match client.request(add) {
        Ok(reply) => reply,
        Err(err) if is_duplicate_source_error(&err.1) => {
            if let Some(id) = find_registered_source(client, &base)? {
                if let Ok(mut m) = sources.lock() {
                    m.insert(key.to_string(), id.clone());
                }
                return Ok(id);
            }
            return Err(err);
        }
        Err(err) => return Err(err),
    };
    // 侧车把结果包在 data 里（`{"ok":true,"data":{"id":...}}`），旧版顶层也认，
    // 两种都试一遍，避免侧车版本差异导致 XBPQ 源注册失败。
    let id = reply
        .get("data")
        .and_then(|v| v.get("id"))
        .and_then(|v| v.as_str())
        .or_else(|| reply.get("id").and_then(|v| v.as_str()))
        .map(str::to_string)
        .ok_or_else(|| {
            (
                "E_SIDECAR".into(),
                format!("侧车没有返回自定义源 id：{}", reply),
            )
        })?;
    if let Ok(mut m) = sources.lock() {
        m.insert(key.to_string(), id.clone());
    }
    Ok(id)
}

/// 直接调侧车动作（categories / catalog / detail / resolve…）。
///
/// 侧车统一用 `{"ok":true,"data":{...}}` 信封，这里把 `data` 解开再返回，
/// 让虚拟插件脚本直接看到 `items` / `hasMore` / `streams` 这类字段，
/// 不用每个方言各写一遍信封兼容。没有 `data` 时原样返回。
pub fn call_action(
    rt: tokio::runtime::Handle,
    exe_dir: &Path,
    data_dir: &Path,
    payload: Value,
) -> Result<Value, (String, String)> {
    let mut sidecar = with_sidecar(rt, exe_dir, data_dir)?;
    let client = sidecar
        .as_mut()
        .ok_or_else(|| ("E_SIDECAR".into(), "侧车未启动".into()))?;
    let reply = client.request(payload)?;
    let base = client.base.clone();
    let mut data = match reply.get("data") {
        Some(inner) if !inner.is_null() => inner.clone(),
        _ => reply,
    };
    absolutize_sidecar_stream_urls(&mut data, &base);
    Ok(data)
}

/// 侧车的 resolve 会把真流挂在自己身上做本机中转，回给宿主的是相对地址
/// （`/api/media/<hash>/<hash>.m3u8`）。它必须与侧车的 `base` 拼成完整 URL 才能播：
/// 直接转给播放器只会拿到一个没有 scheme 的路径，`is_safe_playback_url` 会把它
/// 判成非法地址丢掉，表现就是「列表、详情都正常，点播放 streams 为空」。
///
/// 只处理 `streams[].url`，不动封面/详情里的其它 url —— 那些是站点上的相对链接，
/// 拼到 127.0.0.1 就错了。
fn absolutize_sidecar_stream_urls(value: &mut Value, base: &str) {
    if base.is_empty() {
        return;
    }
    let base = base.trim_end_matches('/');

    // 侧车 resolve 既可能回 `streams:[{url}]`，也可能直接回 `{url}`（适配器
    // 两种都吃）。顶层只认它自己的媒体代理路径，避免把封面之类的站点相对
    // 链接错误地拼到 127.0.0.1 上。
    for field in ["url", "playUrl", "streamUrl"] {
        let Some(raw) = value.get(field).and_then(|v| v.as_str()) else {
            continue;
        };
        let raw = raw.trim();
        if raw.starts_with("/api/media/") {
            value[field] = json!(format!("{}{}", base, raw));
        }
    }

    let Some(streams) = value.get_mut("streams").and_then(|v| v.as_array_mut()) else {
        return;
    };
    for stream in streams {
        for field in ["url", "playUrl", "streamUrl"] {
            let Some(raw) = stream.get(field).and_then(|v| v.as_str()) else {
                continue;
            };
            let raw = raw.trim();
            // `//host/path` 是协议相对地址，不是侧车本地路径。
            if raw.starts_with('/') && !raw.starts_with("//") {
                stream[field] = json!(format!("{}{}", base, raw));
            }
        }
    }
}

fn with_sidecar<'a>(
    rt: tokio::runtime::Handle,
    exe_dir: &Path,
    data_dir: &Path,
) -> Result<std::sync::MutexGuard<'a, Option<SidecarClient>>, (String, String)> {
    let slot = SIDECAR.get_or_init(|| Mutex::new(None));
    let mut guard = slot
        .lock()
        .map_err(|_| ("E_SIDECAR".into(), "侧车状态被污染".into()))?;
    if guard.is_none() {
        *guard = Some(SidecarClient::start(rt.clone(), exe_dir, data_dir)?);
    }
    // 进程被用户杀掉时重建一次。
    let dead = guard
        .as_mut()
        .and_then(|c| c.child.try_wait().ok().flatten())
        .is_some();
    if dead {
        *guard = Some(SidecarClient::start(rt.clone(), exe_dir, data_dir)?);
    }
    Ok(guard)
}

struct SidecarClient {
    child: Child,
    base: String,
    http: reqwest::Client,
    rt: tokio::runtime::Handle,
}

impl SidecarClient {
    fn start(rt: tokio::runtime::Handle, exe_dir: &Path, data_dir: &Path) -> Result<Self, (String, String)> {
        let exe = resolve_sidecar(exe_dir).ok_or_else(|| {
            (
                "E_SIDECAR_MISSING".into(),
                "没有找到 guoappxp 侧车。请用 IDJ_COMPAT_SIDECAR 指向 idj-guoa-compat，或把可执行文件放到 guoapp-compat/ 目录。".into(),
            )
        })?;
        let listener = std::net::TcpListener::bind("127.0.0.1:0")
            .map_err(|e| ("E_SIDECAR".into(), format!("找空闲端口失败：{}", e)))?;
        let port = listener
            .local_addr()
            .map_err(|e| ("E_SIDECAR".into(), e.to_string()))?
            .port();
        drop(listener);

        let data = data_dir.join("guoapp-compat");
        std::fs::create_dir_all(&data)
            .map_err(|e| ("E_SIDECAR".into(), format!("创建侧车数据目录失败：{}", e)))?;
        let mut command = Command::new(&exe);
        command
            .arg("-host")
            .arg("127.0.0.1")
            .arg("-port")
            .arg(port.to_string())
            .arg("-data")
            .arg(&data)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        // 侧车是控制台程序，GUI 父进程直接 spawn 会闪黑框。
        crate::compat::py::hide_console_window(&mut command);
        let child = command
            .spawn()
            .map_err(|e| ("E_SIDECAR".into(), format!("启动侧车失败：{}", e)))?;
        let base = format!("http://127.0.0.1:{}", port);
        let http = reqwest::Client::builder()
            .no_proxy()
            .timeout(Duration::from_secs(45))
            .build()
            .map_err(|e| ("E_SIDECAR".into(), e.to_string()))?;
        let client = Self { child, base, http, rt: rt.clone() };
        client.wait_ready()?;
        Ok(client)
    }

    fn wait_ready(&self) -> Result<(), (String, String)> {
        let url = format!("{}/api/info", self.base);
        let http = self.http.clone();
        self.rt.block_on(async move {
            for _ in 0..40 {
                if let Ok(resp) = http.get(&url).send().await {
                    if resp.status().is_success() {
                        return Ok(());
                    }
                }
                tokio::time::sleep(Duration::from_millis(150)).await;
            }
            Err((
                "E_SIDECAR".into(),
                "侧车启动后 6 秒内健康检查未通过（/api/info）".into(),
            ))
        })
    }

    fn request(&mut self, payload: Value) -> Result<Value, (String, String)> {
        let url = format!("{}/api/request", self.base);
        let http = self.http.clone();
        self.rt.block_on(async move {
            let resp = http
                .post(&url)
                .json(&payload)
                .send()
                .await
                .map_err(|e| ("E_SIDECAR".into(), format!("请求侧车失败：{}", e)))?;
            let status = resp.status();
            let text = resp
                .text()
                .await
                .map_err(|e| ("E_SIDECAR".into(), format!("读侧车回包失败：{}", e)))?;
            if !status.is_success() {
                return Err(("E_SIDECAR".into(), format!("侧车 HTTP {}: {}", status.as_u16(), trim(&text))));
            }
            let value: Value = serde_json::from_str(&text)
                .map_err(|e| ("E_SIDECAR".into(), format!("侧车回包不是 JSON：{}", e)))?;
            if value.get("ok") == Some(&json!(false)) {
                let msg = value
                    .get("error")
                    .and_then(|v| v.as_str())
                    .unwrap_or("侧车执行失败");
                return Err(("E_SIDECAR".into(), msg.to_string()));
            }
            Ok(value)
        })
    }
}

impl Drop for SidecarClient {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn trim(text: &str) -> String {
    text.chars().take(200).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 侧车返回的 `/api/media/...` 必须拼上自己的监听地址，否则播放时会因
    /// 「非公网/受限地址」被丢掉，用户看到的就是 streams 为空。
    #[test]
    fn reuses_registered_source_by_base() {
        let reply = json!({
            "ok": true,
            "data": { "items": [
                { "id": "custom:aaa", "name": "A", "base": "https://www.haoyizl.com" },
                { "id": "custom:bbb", "name": "B", "base": "https://www.lkakbys.com/" },
                { "id": "custom:ccc", "name": "C", "base": "https://www.hanjuds.com" }
            ] }
        });
        // 尾部斜杠、大小写差异都要认出来 —— 侧车自己也是这么归一化的。
        assert_eq!(
            registered_id_from_reply(&reply, "https://WWW.LKAKbys.com/"),
            Some("custom:bbb".into())
        );
        assert_eq!(
            registered_id_from_reply(&reply, "https://www.haoyizl.com"),
            Some("custom:aaa".into())
        );
        assert_eq!(
            registered_id_from_reply(&reply, "https://www.unknown.com"),
            None
        );
        // 兼容旧版侧车把 items 直接放在顶层的回包。
        let flat = json!({ "ok": true, "items": [
            { "id": "custom:ddd", "base": "https://m.huisanpay.com" }
        ] });
        assert_eq!(
            registered_id_from_reply(&flat, "https://m.huisanpay.com"),
            Some("custom:ddd".into())
        );
    }

    #[test]
    fn absolutizes_sidecar_media_streams() {
        let mut value = json!({
            "streams": [
                { "url": "/api/media/aaa/bbb.m3u8", "headers": { "Referer": "https://example.com/" } },
                { "url": "https://cdn.example.com/live.m3u8" },
                { "url": "//cdn.example.com/protocol-relative.m3u8" }
            ],
            "cover": "/poster.jpg",
            "url": "/api/media/direct/index.m3u8"
        });
        absolutize_sidecar_stream_urls(&mut value, "http://127.0.0.1:34567");

        assert_eq!(
            value["url"],
            "http://127.0.0.1:34567/api/media/direct/index.m3u8"
        );
        assert_eq!(
            value["streams"][0]["url"],
            "http://127.0.0.1:34567/api/media/aaa/bbb.m3u8"
        );
        assert_eq!(
            value["streams"][1]["url"],
            "https://cdn.example.com/live.m3u8"
        );
        assert_eq!(
            value["streams"][2]["url"],
            "//cdn.example.com/protocol-relative.m3u8"
        );
        // 封面等站点相对路径不能拼到侧车地址上。
        assert_eq!(value["cover"], "/poster.jpg");
    }
}
