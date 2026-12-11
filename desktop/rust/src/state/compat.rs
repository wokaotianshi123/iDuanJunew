//! 兼容源落库与导入分派（有副作用，所以放 state 层，不塞进 `compat` 纯函数区）。
//!
//! 只做 S2 该做的事：**识别 + 落盘 + 可列出/可删除**，不接执行层。
//! 磁盘布局（与 `state.json` 完全分开，免得动持久化 schema）：
//!
//! ```text
//! <data>/compat/index.json          // 全部源的元数据数组
//! <data>/compat/<dir>/meta.json     // 单个源的元数据（与 index 里那份一致）
//! <data>/compat/<dir>/files/...     // 原样落盘的脚本/清单/模块文件
//! ```

use super::CoreEngine;
use crate::compat::ids::{sanitize_rel, short_hash, slug};
use crate::compat::{detect, unpack, zip, CompatKind};
use crate::security::is_blocked_private_host;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};

/// 远程单文件上限（与 `FORMATS_ZH §5` 的 8 MB 一致）。
const MAX_REMOTE_BYTES: usize = 8 * 1024 * 1024;

const NOTE_PENDING: &str = "已识别并落库，执行层（S3/S4）接入后即可播放";

pub struct CompatStore {
    pub dir: PathBuf,
}

impl CompatStore {
    pub fn open(dir: PathBuf) -> Result<Self, String> {
        std::fs::create_dir_all(&dir).map_err(|e| format!("创建兼容源目录失败：{}", e))?;
        Ok(Self { dir })
    }

    fn index_path(&self) -> PathBuf {
        self.dir.join("index.json")
    }

    pub fn list(&self) -> Vec<Value> {
        let Ok(bytes) = std::fs::read(self.index_path()) else {
            return Vec::new();
        };
        serde_json::from_slice::<Vec<Value>>(&bytes).unwrap_or_default()
    }

    fn save(&self, items: &[Value]) -> Result<(), String> {
        let tmp = self.index_path().with_extension("json.tmp");
        let body = serde_json::to_vec_pretty(items).map_err(|e| e.to_string())?;
        std::fs::write(&tmp, body).map_err(|e| format!("写入索引失败：{}", e))?;
        std::fs::rename(&tmp, self.index_path()).map_err(|e| format!("提交索引失败：{}", e))
    }

    /// 落盘一个源；同 id 覆盖（重复导入等于更新）。
    pub fn put(&self, meta: Value, files: &[(String, Vec<u8>)]) -> Result<(), String> {
        let id = meta.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
        if id.is_empty() {
            return Err("源缺少 id".into());
        }
        let name = meta.get("dir").and_then(|v| v.as_str()).unwrap_or("").to_string();
        let dir = self.dir.join(&name);
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("files")).map_err(|e| format!("创建源目录失败：{}", e))?;
        for (path, bytes) in files {
            let rel = sanitize_rel(path);
            if rel.is_empty() {
                continue;
            }
            let target = dir.join("files").join(&rel);
            if let Some(parent) = target.parent() {
                std::fs::create_dir_all(parent).map_err(|e| format!("创建子目录失败：{}", e))?;
            }
            std::fs::write(&target, bytes).map_err(|e| format!("写入 {} 失败：{}", rel, e))?;
        }
        let body = serde_json::to_vec_pretty(&meta).map_err(|e| e.to_string())?;
        std::fs::write(dir.join("meta.json"), body).map_err(|e| format!("写入元数据失败：{}", e))?;

        let mut items = self.list();
        items.retain(|it| it.get("id").and_then(|v| v.as_str()) != Some(id.as_str()));
        items.insert(0, meta);
        self.save(&items)
    }

    pub fn remove(&self, id: &str) -> Result<(), String> {
        let mut items = self.list();
        let mut removed = None;
        items.retain(|it| {
            if it.get("id").and_then(|v| v.as_str()) == Some(id) {
                removed = it.get("dir").and_then(|v| v.as_str()).map(|s| s.to_string());
                false
            } else {
                true
            }
        });
        if let Some(dir) = removed {
            let _ = std::fs::remove_dir_all(self.dir.join(dir));
        }
        self.save(&items)
    }
}

fn param(p: &Value, key: &str) -> String {
    p.get(key)
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_string()
}

fn is_script(path: &str) -> Option<&'static str> {
    let lower = path.to_lowercase();
    if lower.ends_with(".py") {
        Some("py")
    } else if lower.ends_with(".js") {
        Some("js")
    } else {
        None
    }
}

/// 从模块包的 manifest.json 里取字段（取不到就退 None）。
fn manifest_field(pkg: &unpack::UnpackedPackage, key: &str) -> Option<String> {
    let file = pkg.file("manifest.json")?;
    let value: Value = serde_json::from_slice(&file.bytes).ok()?;
    value
        .get(key)
        .and_then(|v| v.as_str())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

/// 从模块包的 manifest.json 里取 id（取不到就退包名）。
fn module_id(pkg: &unpack::UnpackedPackage) -> Option<String> {
    manifest_field(pkg, "id")
}

impl CoreEngine {
    pub(super) fn compat_store(&self) -> Option<CompatStore> {
        let dir = self.store.read().data_dir.join("compat");
        CompatStore::open(dir).ok()
    }

    /// 探测磁盘上的一个文件或一段文本，只回报判定结果，不落盘。
    pub(super) fn compat_detect(&self, p: &Value) -> Result<Value, (String, String)> {
        let (bytes, file_name) = read_detect_input(p)?;
        let result = if zip::is_zip(&bytes) {
            detect::detect_bytes(&bytes, &file_name)
        } else {
            let text = String::from_utf8_lossy(&bytes).into_owned();
            detect::detect_text(&text, &file_name)
        };
        Ok(json!({
            "carrier": result.carrier.code(),
            "kind": result.carrier.kind().code(),
            "kindLabel": result.carrier.kind().label(),
            "compatDomain": is_compat_carrier(result.carrier.code()),
            "name": result.name,
            "reason": result.reason,
            "entries": result.entries,
            "score": result.score,
            "ids": result.source_ids,
            "fileName": file_name,
        }))
    }

    /// 把兼容域的输入落库。返回本次新建/更新的源列表。
    pub(super) async fn compat_import(&self, p: &Value) -> Result<Value, (String, String)> {
        let store = self
            .compat_store()
            .ok_or(("E_IO".into(), "无法初始化兼容源目录".to_string()))?;

        let (bytes, file_name, origin) = read_import_input(p).await?;
        let top = if zip::is_zip(&bytes) {
            detect::detect_bytes(&bytes, &file_name)
        } else {
            detect::detect_text(&String::from_utf8_lossy(&bytes), &file_name)
        };
        let code = top.carrier.code();
        if !is_compat_carrier(code) {
            return Err((
                "E_NATIVE".into(),
                format!("该格式由既有导入入口处理：{}（{}）", top.reason, code),
            ));
        }

        // 订阅 JSON（远程或本地）先展开成脚本条目，再逐个落库。
        if matches!(
            code,
            "jsSubscription" | "pySubscription" | "moduleIndex" | "moduleRepositories"
        ) {
            return self
                .compat_import_subscription(&store, &bytes, &origin, code)
                .await;
        }

        // 只有清单或只有入口脚本：按规范必须提示「要和对方一起打成 zip」。
        if matches!(code, "manifestOnly" | "moduleScript" | "moduleManifest") {
            return Err((
                "E_LAYOUT".into(),
                "这是个清单/入口脚本本体，需要和 main.js 一起打包成模块 zip 再导入".to_string(),
            ));
        }

        // HGhubX 源包：`hg.json` 本身就是一份源（manifest + code 装在一起），
        // 原样落盘即可；执行层由 JS 沙箱按 manifest 里的 id/name 认源。
        if code == "hgxPackage" {
            let kind = CompatKind::Js;
            let id = format!("{}:{}", kind.prefix(), slug(&top.name));
            let rel = "hg.json".to_string();
            let meta = build_meta(
                &id,
                code,
                kind,
                &top,
                &[rel.clone()],
                &rel,
                &origin,
                None,
            );
            store
                .put(meta, &[(rel, bytes.clone())])
                .map_err(|e| ("E_IO".into(), e))?;
            return Ok(json!({
                "carrier": code,
                "kind": kind.code(),
                "routed": "compat",
                "imported": [id],
                "count": 1,
            }));
        }

        // 纯文本类（xbpq 规则/批量/清单）以及单脚本，直接按文件落库。
        if matches!(code, "xbpqRule" | "xbpqBatch" | "xbpqList" | "jsScript" | "pyScript") {
            let kind = top.carrier.kind();
            let id = format!("{}:{}", kind.prefix(), slug(&top.name));
            let ext = if code == "jsScript" {
                "js"
            } else if code == "pyScript" {
                "py"
            } else {
                "json"
            };
            let rel = format!("{}.{}", slug(&top.name), ext);
            let meta = build_meta(
                &id,
                code,
                kind,
                &top,
                &[rel.clone()],
                &rel,
                &origin,
                None,
            );
            store
                .put(meta, &[(rel, bytes.clone())])
                .map_err(|e| ("E_IO".into(), e))?;
            return Ok(json!({
                "carrier": code,
                "kind": kind.code(),
                "routed": "compat",
                "imported": [id],
                "count": 1,
            }));
        }

        // 包类（小果模块 / 订阅包）：摊平后逐个落库。
        let packages = unpack::unpack(&bytes, &file_name).map_err(|e| ("E_PARSE".into(), e))?;
        let mut imported: Vec<Value> = Vec::new();
        for pkg in &packages {
            if pkg.files.is_empty() {
                continue;
            }
            if pkg.has_root("manifest.json") {
                let id = format!(
                    "guoapp:{}",
                    slug(&module_id(pkg).unwrap_or_else(|| pkg.name_hint.clone()))
                );
                let files: Vec<(String, Vec<u8>)> = pkg
                    .files
                    .iter()
                    .map(|f| (f.path.clone(), f.bytes.clone()))
                    .collect();
                let entry = if pkg.has_root("main.js") { "main.js" } else { "manifest.json" };
                // 显示名取清单里的 name，别拿 zip 文件名冒充（用户在列表里认的是站名）。
                let display = manifest_field(pkg, "name").unwrap_or_else(|| pkg.name_hint.clone());
                let meta = build_meta(
                    &id,
                    "moduleZip",
                    CompatKind::GuoappModule,
                    &top,
                    &files.iter().map(|(p, _)| p.clone()).collect::<Vec<_>>(),
                    entry,
                    &origin,
                    Some(&display),
                );
                if let Err(e) = store.put(meta.clone(), &files) {
                    return Err(("E_IO".into(), e));
                }
                imported.push(meta);
                continue;
            }
            // 订阅包：每个脚本一个源，脚本带上包内其余资源（清单/图标）。
            let scripts: Vec<&unpack::UnpackedFile> = pkg
                .files
                .iter()
                .filter(|f| is_script(&f.path).is_some())
                .collect();
            if scripts.is_empty() {
                continue;
            }
            let extras: Vec<&unpack::UnpackedFile> = pkg
                .files
                .iter()
                .filter(|f| is_script(&f.path).is_none())
                .collect();
            for script in scripts {
                let Some(lang) = is_script(&script.path) else {
                    continue;
                };
                let text = String::from_utf8_lossy(&script.bytes).into_owned();
                let sub = detect::detect_text(&text, &script.path);
                let kind = if lang == "py" { CompatKind::Py } else { CompatKind::Js };
                let display = if sub.name.trim().is_empty() {
                    Path::new(&script.path)
                        .file_stem()
                        .map(|s| s.to_string_lossy().into_owned())
                        .unwrap_or_else(|| pkg.name_hint.clone())
                } else {
                    sub.name.clone()
                };
                let id = format!("{}:{}", kind.prefix(), slug(&display));
                let mut files: Vec<(String, Vec<u8>)> = vec![(script.path.clone(), script.bytes.clone())];
                for extra in &extras {
                    files.push((extra.path.clone(), extra.bytes.clone()));
                }
                let meta = build_meta(
                    &id,
                    if lang == "py" { "pyScript" } else { "jsScript" },
                    kind,
                    &sub,
                    &files.iter().map(|(p, _)| p.clone()).collect::<Vec<_>>(),
                    &script.path,
                    &origin,
                    Some(&display),
                );
                if let Err(e) = store.put(meta.clone(), &files) {
                    return Err(("E_IO".into(), e));
                }
                imported.push(meta);
            }
        }

        if imported.is_empty() {
            return Err((
                "E_EMPTY".into(),
                "包里没有可导入的脚本或模块（可能只有清单或资源文件）".to_string(),
            ));
        }
        Ok(json!({
            "carrier": code,
            "kind": top.carrier.kind().code(),
            "routed": "compat",
            "imported": imported.iter().filter_map(|m| m.get("id").cloned()).collect::<Vec<_>>(),
            "sources": imported,
            "count": imported.len(),
        }))
    }

    /// 订阅 JSON：条目可能是本地相对路径，也可能是远程直链。
    async fn compat_import_subscription(
        &self,
        store: &CompatStore,
        bytes: &[u8],
        origin: &str,
        carrier_code: &str,
    ) -> Result<Value, (String, String)> {
        let rows = crate::compat::detect::subscription_entries(&String::from_utf8_lossy(bytes))
            .ok_or(("E_PARSE".into(), "订阅 JSON 里没有可识别的条目".to_string()))?;
        let base_dir = origin
            .strip_prefix("file:")
            .and_then(|path| Path::new(path).parent())
            .map(|p| p.to_path_buf());
        let mut imported: Vec<Value> = Vec::new();
        let mut failed: Vec<String> = Vec::new();

        for (name, url) in rows {
            let resolved = resolve_entry_source(url.trim(), base_dir.as_deref());
            let payload = match resolved {
                EntrySource::Local(path) if path.as_os_str().is_empty() => None,
                EntrySource::Local(path) => std::fs::read(&path).ok(),
                EntrySource::Remote(link) => fetch_remote(&link).await.ok(),
            };
            let Some(payload) = payload else {
                failed.push(format!("{}（{}）", name, url));
                continue;
            };
            let script_name = url
                .rsplit('/')
                .next()
                .unwrap_or("source.js")
                .split('?')
                .next()
                .unwrap_or("source.js")
                .to_string();
            let lang = is_script(&script_name).unwrap_or_else(|| {
                if carrier_code == "pySubscription" || carrier_code == "pySubscriptionZip" {
                    "py"
                } else {
                    "js"
                }
            });
            let text = String::from_utf8_lossy(&payload).into_owned();
            let sub = detect::detect_text(&text, &script_name);
            let kind = if lang == "py" { CompatKind::Py } else { CompatKind::Js };
            let display = if name.trim().is_empty() { sub.name.clone() } else { name };
            let id = format!("{}:{}", kind.prefix(), slug(&display));
            let rel = if script_name.contains('.') {
                script_name
            } else {
                format!("{}.{}", slug(&display), lang)
            };
            let meta = build_meta(
                &id,
                if lang == "py" { "pyScript" } else { "jsScript" },
                kind,
                &sub,
                &[rel.clone()],
                &rel,
                origin,
                Some(&display),
            );
            if let Err(e) = store.put(meta.clone(), &[(rel, payload)]) {
                return Err(("E_IO".into(), e));
            }
            imported.push(meta);
        }

        if imported.is_empty() {
            return Err((
                "E_NETWORK".into(),
                format!("订阅里的 {} 条都没能取到脚本：{}", failed.len(), failed.join("、")),
            ));
        }
        Ok(json!({
            "carrier": carrier_code,
            "kind": if carrier_code.starts_with("py") { "py" } else { "js" },
            "routed": "compat",
            "imported": imported.iter().filter_map(|m| m.get("id").cloned()).collect::<Vec<_>>(),
            "sources": imported,
            "count": imported.len(),
            "failed": failed,
        }))
    }
}

enum EntrySource {
    Local(PathBuf),
    Remote(String),
}

/// 相对地址按订阅 JSON 自身目录解析；远程直链原样取。
fn resolve_entry_source(raw: &str, base_dir: Option<&Path>) -> EntrySource {
    if raw.starts_with("http://") || raw.starts_with("https://") {
        return EntrySource::Remote(raw.to_string());
    }
    let cleaned = raw.trim_start_matches("./").trim_start_matches(".\\");
    let Some(base) = base_dir else {
        // 文本/直链输入没有本地目录，相对路径一律看作取不到。
        return EntrySource::Local(PathBuf::new());
    };
    let joined = base.join(cleaned.replace('\\', "/"));
    EntrySource::Local(joined)
}

async fn fetch_remote(url: &str) -> Result<Vec<u8>, String> {
    let parsed = url::Url::parse(url).map_err(|e| format!("链接无效：{}", e))?;
    if is_blocked_private_host(parsed.host_str().unwrap_or("")) {
        return Err("拒绝从本机或内网地址拉取脚本".into());
    }
    let client = crate::net_proxy::apply_proxy_policy(
        reqwest::Client::builder()
            .connect_timeout(std::time::Duration::from_secs(10))
            .timeout(std::time::Duration::from_secs(25)),
    )
    .build()
    .map_err(|e| e.to_string())?;
    let resp = client
        .get(url)
        .send()
        .await
        .map_err(|e| format!("下载失败：{}", e))?;
    if !resp.status().is_success() {
        return Err(format!("下载失败 HTTP {}", resp.status().as_u16()));
    }
    let bytes = resp.bytes().await.map_err(|e| format!("读取失败：{}", e))?;
    if bytes.len() > MAX_REMOTE_BYTES {
        return Err("脚本超过 8 MB，拒绝导入".into());
    }
    Ok(bytes.to_vec())
}

/// 兼容层自己负责落库的载体；其余交给既有导入入口，不得抢。
pub fn is_compat_carrier(code: &str) -> bool {
    matches!(
        code,
        "moduleZip"
            | "moduleBundle"
            | "moduleIndex"
            | "moduleRepositories"
            | "moduleManifest"
            | "moduleScript"
            | "manifestOnly"
            | "xbpqRule"
            | "xbpqBatch"
            | "xbpqList"
            | "jsScript"
            | "jsSubscription"
            | "jsSubscriptionZip"
            | "hgxPackage"
            | "pyScript"
            | "pySubscription"
            | "pySubscriptionZip"
    )
}

fn build_meta(
    id: &str,
    carrier: &str,
    kind: CompatKind,
    result: &detect::DetectResult,
    files: &[String],
    entry_file: &str,
    origin: &str,
    name_override: Option<&str>,
) -> Value {
    let name = name_override
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| result.name.clone());
    json!({
        "id": id,
        "dir": format!("{}-{}", kind.code(), short_hash(id)),
        "carrier": carrier,
        "kind": kind.code(),
        "kindLabel": kind.label(),
        "name": if name.is_empty() { id.to_string() } else { name },
        "entries": result.entries.max(1),
        "files": files,
        "entryFile": entry_file,
        "sourceIds": if result.source_ids.is_empty() { vec![id.to_string()] } else { result.source_ids.clone() },
        "reason": result.reason,
        "origin": origin,
        "importedAtMs": chrono::Utc::now().timestamp_millis(),
        "runnable": false,
        "note": NOTE_PENDING,
        "adult": false,
        "hosts": Vec::<String>::new(),
    })
}

fn read_detect_input(p: &Value) -> Result<(Vec<u8>, String), (String, String)> {
    let path = param(p, "path");
    if !path.is_empty() {
        let bytes = std::fs::read(&path).map_err(|e| ("E_IO".into(), format!("读取文件失败：{}", e)))?;
        let name = Path::new(&path)
            .file_name()
            .map(|s| s.to_string_lossy().into_owned())
            .unwrap_or_else(|| path.clone());
        return Ok((bytes, name));
    }
    let text = param(p, "text");
    if !text.is_empty() {
        let name = {
            let n = param(p, "fileName");
            if n.is_empty() { "input.txt".to_string() } else { n }
        };
        return Ok((text.into_bytes(), name));
    }
    Err(("E_INVALID".into(), "需要提供 path 或 text".to_string()))
}

async fn read_import_input(p: &Value) -> Result<(Vec<u8>, String, String), (String, String)> {
    let url = param(p, "url");
    if !url.is_empty() {
        let bytes = fetch_remote(&url).await.map_err(|e| ("E_NETWORK".into(), e))?;
        let name = url
            .split('/')
            .next_back()
            .unwrap_or("download.zip")
            .split('?')
            .next()
            .unwrap_or("download.zip")
            .to_string();
        return Ok((bytes, name, format!("url:{}", url)));
    }
    let (bytes, name) = read_detect_input(p)?;
    let origin = {
        let path = param(p, "path");
        if path.is_empty() { format!("text:{}", name) } else { format!("file:{}", path) }
    };
    Ok((bytes, name, origin))
}
