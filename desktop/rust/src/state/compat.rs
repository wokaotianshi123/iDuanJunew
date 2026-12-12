//! 兼容源落库与导入分派（有副作用，所以放 state 层，不塞进 `compat` 纯函数区）。
//!
//! 在 S2 的「识别 + 落盘 + 可列出/可删除」之上，落库成功后还会把四类源
//! 注册成 idj1 虚拟插件（执行层）；注册失败只记日志，不影响落库。
//! 磁盘布局（与 `state.json` 完全分开，免得动持久化 schema）：
//!
//! ```text
//! <data>/compat/index.json          // 全部源的元数据数组
//! <data>/compat/<dir>/meta.json     // 单个源的元数据（与 index 里那份一致）
//! <data>/compat/<dir>/files/...     // 原样落盘的脚本/清单/模块文件
//! ```

use super::CoreEngine;
use crate::compat::ids::{sanitize_rel, short_hash, slug};
use crate::compat::runtime::{
    js_source_to_idj1, module_source_to_idj1, py_source_to_idj1, virtual_plugin_archive_with,
    virtual_plugin_id, xbpq_source_to_idj1,
};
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

    /// 只更新元数据，不动已落盘的文件（与 put 的"整目录重写"语义区分开）。
    pub fn update_meta(&self, meta: Value) -> Result<(), String> {
        let id = meta.get("id").and_then(|v| v.as_str()).unwrap_or("");
        let dir_name = meta.get("dir").and_then(|v| v.as_str()).unwrap_or("");
        if id.is_empty() || dir_name.is_empty() {
            return Err("源缺少 id/dir，无法更新元数据".into());
        }
        let body = serde_json::to_vec_pretty(&meta).map_err(|e| e.to_string())?;
        let dir = self.dir.join(dir_name);
        std::fs::create_dir_all(&dir)
            .map_err(|e| format!("创建源目录失败：{}", e))?;
        std::fs::write(dir.join("meta.json"), body)
            .map_err(|e| format!("写入元数据失败：{}", e))?;
        let mut items = self.list();
        if let Some(existing) = items.iter_mut().find(|it| it.get("id").and_then(|v| v.as_str()) == Some(id)) {
            *existing = meta;
        }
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

    /// 从已落盘的兼容源文件里扫出域名规则（精确 + 可注册域通配）。
    fn compat_declared_hosts(&self, meta: &Value) -> Vec<String> {
        let dir_name = meta.get("dir").and_then(|v| v.as_str()).unwrap_or("");
        if dir_name.is_empty() {
            return Vec::new();
        }
        let data_dir = self.store.read().data_dir.clone();
        let files_dir = data_dir.join("compat").join(dir_name).join("files");
        let files: Vec<String> = meta
            .get("files")
            .and_then(|v| v.as_array())
            .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
            .unwrap_or_default();
        // 清单里没列全（有的源把子目录整棵塞进 entries）就退化成扫整个 files 目录。
        if files.is_empty() {
            let mut found = Vec::new();
            if let Ok(rd) = std::fs::read_dir(&files_dir) {
                for entry in rd.flatten() {
                    if let Some(name) = entry.file_name().to_str() {
                        found.push(name.to_string());
                    }
                }
            }
            return crate::compat::hosts::hosts_from_files(&files_dir, &found);
        }
        crate::compat::hosts::hosts_from_files(&files_dir, &files)
    }

    /// 把转译后的 idj1 脚本注册成虚拟插件，并把它写回兼容源元数据（runnable=true）。
    /// 重复导入同一个源会覆盖同 id 插件，等价于更新。
    fn install_virtual_plugin(
        &self,
        meta: &Value,
        script: &str,
        context: &Value,
    ) -> Result<(), (String, String)> {
        let compat_id = meta.get("id").and_then(|v| v.as_str()).unwrap_or("");
        let name = meta.get("name").and_then(|v| v.as_str()).unwrap_or("兼容源");
        let mut hosts: Vec<String> = meta
            .get("hosts")
            .and_then(|v| v.as_array())
            .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
            .unwrap_or_default();
        // 兼容源从来不自带 manifest.hosts：站点地址散在脚本字面量里。
        // 不在这里补出来，虚拟插件就只声明了 `example.com` 占位域名，
        // 于是源发出的每一次请求都被 SSRF 白名单拦掉。症状极具迷惑性 ——
        // 分类是源里写死的静态数组（本地算，不联网）所以能显示，
        // 列表 / 详情 / 取流每一步都要回源，全部失败。
        if hosts.is_empty() {
            hosts = self.compat_declared_hosts(meta);
            if !hosts.is_empty() {
                self.push_log(
                    compat_id,
                    "INFO",
                    &format!("从脚本中提取到 {} 条域名规则", hosts.len()),
                );
            }
        }
        let archive = virtual_plugin_archive_with(compat_id, name, script, &hosts, context);
        let vpid = virtual_plugin_id(compat_id);
        self.install_plugin_archive_text(&archive, None)
            .map_err(|e| ("E_PLUGIN".into(), format!("注册虚拟插件 {} 失败：{}", vpid, e.1)))?;
        let store = self.compat_store().ok_or_else(|| {
            ("E_IO".into(), "无法写回兼容源元数据".to_string())
        })?;
        let mut updated = meta.clone();
        if let Some(obj) = updated.as_object_mut() {
            obj.insert("runnable".into(), json!(true));
            obj.insert("note".into(), json!("已接入执行层，可在源列表中播放"));
            obj.insert("pluginId".into(), json!(vpid));
            // 把提取出的域名规则写回元数据：重启后重新注册虚拟插件时直接用，
            // 不必再扫一遍脚本；也让 UI 能把域名列出来给用户看/手工补。
            if !hosts.is_empty() {
                obj.insert("hosts".into(), json!(hosts));
            }
        }
        if let Err(e) = store.update_meta(updated) {
            self.push_log(compat_id, "WARN", &format!("更新兼容源元数据失败：{}", e));
        }
        self.push_log(
            compat_id,
            "OK",
            &format!("已注册可播放的虚拟插件 {}（{}）", vpid, name),
        );
        Ok(())
    }

    fn compat_source_file(&self, meta: &Value) -> Result<(PathBuf, String), (String, String)> {
        let dir_name = meta.get("dir").and_then(|v| v.as_str()).unwrap_or("");
        let entry = meta.get("entryFile").and_then(|v| v.as_str()).unwrap_or("");
        if dir_name.is_empty() || entry.is_empty() {
            return Err(("E_IO".into(), "兼容源缺少目录或入口文件".into()));
        }
        let data_dir = self.store.read().data_dir.clone();
        let path = data_dir.join("compat").join(dir_name).join("files").join(entry);
        if !path.is_file() {
            return Err(("E_IO".into(), format!("兼容源入口不存在：{}", path.display())));
        }
        let source = std::fs::read_to_string(&path)
            .map_err(|e| ("E_IO".into(), format!("读取兼容源失败：{}", e)))?;
        Ok((path, source))
    }

    /// 按载体分派执行层注册。失败只记日志，绝不影响源已落库。
    fn register_compat_runtime(&self, id: &str, carrier: &str, meta: &Value) {
        let result = match carrier {
            "jsScript" => self.register_js_virtual_plugin(meta),
            "moduleZip" | "moduleBundle" => self.register_module_virtual_plugin(meta),
            "pyScript" => self.register_py_virtual_plugin(meta),
            "xbpqRule" | "xbpqBatch" | "xbpqList" => self.register_xbpq_virtual_plugin(meta),
            _ => Ok(()),
        };
        if let Err((code, msg)) = result {
            self.push_log(id, "WARN", &format!("虚拟插件注册失败（{}）：{}", code, msg));
        }
    }

    /// JS 源 → CatPawOpen 适配器 → idj1 虚拟插件。
    pub(super) fn register_js_virtual_plugin(&self, meta: &Value) -> Result<(), (String, String)> {
        if meta.get("carrier").and_then(|v| v.as_str()).unwrap_or("") != "jsScript" {
            return Ok(());
        }
        let (_, source) = self.compat_source_file(meta)?;
        let script = js_source_to_idj1(&source);
        let compat_id = meta.get("id").and_then(|v| v.as_str()).unwrap_or("");
        let context = json!({
            "source": compat_id,
            "kind": "js",
            "dataDir": self.store.read().data_dir.to_string_lossy().to_string()
        });
        self.install_virtual_plugin(meta, &script, &context)
    }

    /// 小果模块 zip → CommonJS 模块适配器 → idj1 虚拟插件。
    pub(super) fn register_module_virtual_plugin(&self, meta: &Value) -> Result<(), (String, String)> {
        let (path, source) = self.compat_source_file(meta)?;
        if !path.extension().and_then(|e| e.to_str()).map(|e| e.eq_ignore_ascii_case("js")).unwrap_or(false) {
            self.push_log(
                meta.get("id").and_then(|v| v.as_str()).unwrap_or(""),
                "WARN",
                "模块包没有 main.js，无法注册为可播放插件",
            );
            return Ok(());
        }
        let data_dir = self.store.read().data_dir.clone();
        let module_dir = path.parent().unwrap_or(&data_dir);
        let manifest = module_dir
            .join("manifest.json")
            .canonicalize()
            .ok()
            .and_then(|p| std::fs::read_to_string(p).ok())
            .unwrap_or_else(|| "{}".into());
        let value: Value = serde_json::from_str(&manifest).unwrap_or_else(|_| json!({}));
        let source_id = value
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or_else(|| meta.get("id").and_then(|v| v.as_str()).unwrap_or("guoapp"))
            .to_string();
        let base_url = value
            .get("baseUrl")
            .or_else(|| value.get("base"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let script = module_source_to_idj1(&source, &source_id, &manifest, &base_url);
        let context = json!({
            "source": source_id,
            "kind": "guoapp",
            "manifest": value,
            "baseUrl": base_url,
            "dataDir": data_dir.to_string_lossy().to_string()
        });
        self.install_virtual_plugin(meta, &script, &context)
    }

    /// py 源 → Python 宿主适配器 → idj1 虚拟插件。
    pub(super) fn register_py_virtual_plugin(&self, meta: &Value) -> Result<(), (String, String)> {
        let (path, _) = self.compat_source_file(meta)?;
        let compat_id = meta.get("id").and_then(|v| v.as_str()).unwrap_or("py");
        let name = meta.get("name").and_then(|v| v.as_str()).unwrap_or("py 源");
        let script = py_source_to_idj1(&path.to_string_lossy(), name);
        let context = json!({
            "source": compat_id,
            "kind": "py",
            "path": path.to_string_lossy().to_string(),
            "dataDir": self.store.read().data_dir.to_string_lossy().to_string()
        });
        self.install_virtual_plugin(meta, &script, &context)
    }

    /// XBPQ 规则 → 侧车适配器 → idj1 虚拟插件。
    pub(super) fn register_xbpq_virtual_plugin(&self, meta: &Value) -> Result<(), (String, String)> {
        let (path, rule) = self.compat_source_file(meta)?;
        let compat_id = meta.get("id").and_then(|v| v.as_str()).unwrap_or("xbpq");
        let name = meta.get("name").and_then(|v| v.as_str()).unwrap_or("XBPQ 源");
        let script = xbpq_source_to_idj1(&path.to_string_lossy(), name, &rule);
        let context = json!({
            "source": compat_id,
            "kind": "xbpq",
            "path": path.to_string_lossy().to_string(),
            "dataDir": self.store.read().data_dir.to_string_lossy().to_string()
        });
        self.install_virtual_plugin(meta, &script, &context)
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
                .put(meta.clone(), &[(rel, bytes.clone())])
                .map_err(|e| ("E_IO".into(), e))?;
            // 转译成 idj1 虚拟插件，直接进入播放链路；失败不影响落库。
            self.register_compat_runtime(&id, code, &meta);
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
                self.register_compat_runtime(&id, "moduleZip", &meta);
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
                self.register_compat_runtime(&id, meta.get("carrier").and_then(|v| v.as_str()).unwrap_or(""), &meta);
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
            self.register_compat_runtime(&id, meta.get("carrier").and_then(|v| v.as_str()).unwrap_or(""), &meta);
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
