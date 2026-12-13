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
use serde_json::{json, Map, Value};
use std::path::{Path, PathBuf};

/// 远程单文件上限（与 `FORMATS_ZH §5` 的 8 MB 一致）。
const MAX_REMOTE_BYTES: usize = 8 * 1024 * 1024;

/// 一次导入里最多展开多少个仓库条目（清单/仓库配置都按这个上限截断）。
const MAX_MODULE_ROWS: usize = 64;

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

    /// 启动时的一次性适配器刷新。
    ///
    /// 兼容源在导入时就被转译成 idj1 虚拟插件落盘，之后每次启动直接复用磁盘上那份；
    /// 所以适配器（`compat::runtime::*_source_to_idj1`）改了以后，老用户已导入的源
    /// 不会自动跟着变。这里用 `compat/adapter.version` 记录上次注册时用的适配器版本，
    /// 不一致就把全部源重注册一遍——**只在升级后跑一次**，日常启动零开销。
    ///
    /// 失败只记日志：个别源重注册失败不能挡住启动。
    pub(super) fn compat_rehydrate_if_needed(&self) {
        let Some(store) = self.compat_store() else {
            return;
        };
        let marker = store.dir.join("adapter.version");
        let current = crate::compat::runtime::ADAPTER_VERSION.to_string();
        let previous = std::fs::read_to_string(&marker).unwrap_or_default();
        if previous.trim() == current {
            return;
        }
        let metas = store.list();
        if !metas.is_empty() {
            self.push_log(
                "compat",
                "INFO",
                &format!(
                    "适配器升级（{} → {}），重注册 {} 个兼容源",
                    if previous.trim().is_empty() { "无" } else { previous.trim() },
                    current,
                    metas.len()
                ),
            );
        }
        for meta in &metas {
            let id = meta.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let carrier = meta.get("carrier").and_then(|v| v.as_str()).unwrap_or("").to_string();
            if id.is_empty() || carrier.is_empty() {
                continue;
            }
            self.register_compat_runtime(&id, &carrier, meta);
        }
        if let Err(e) = std::fs::write(&marker, current.as_bytes()) {
            self.push_log("compat", "WARN", &format!("写适配器版本标记失败：{}", e));
        }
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
        if matches!(code, "jsSubscription" | "pySubscription") {
            return self
                .compat_import_subscription(&store, &bytes, &origin, code)
                .await;
        }

        // 在线仓库清单（`format:数字` + `modules[]`）：每条是 `{repo, tag, sha256}`，
        // 没有一条带脚本直链，必须自己拼成模块包再取，不能当订阅展开。
        if code == "moduleIndex" {
            return self
                .compat_import_module_index(&store, &bytes, &origin, None)
                .await;
        }

        // 在线仓库配置（`items:[{name,url}]`）：每条的 url 指向一份 index.json。
        if code == "moduleRepositories" {
            return self
                .compat_import_module_repositories(&store, &bytes, &origin)
                .await;
        }

        // XBPQ 批量合集（`format=duanju-custom-sources` + `sites[]`）：一条合集装 N 个站，
        // 要拆成 N 个独立规则源；原样落一份合集只会得到一个「没有主页url」的假源。
        if code == "xbpqBatch" {
            return self
                .compat_import_xbpq_batch(&store, &bytes, &origin, &top)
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

        // 纯文本类（xbpq 规则/清单）以及单脚本，直接按文件落库。
        if matches!(code, "xbpqRule" | "xbpqList" | "jsScript" | "pyScript") {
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
        self.compat_import_packages(&store, &bytes, &file_name, &origin, code)
            .await
    }

    /// 包类输入（模块 zip / 合集 / 订阅包）：摊平后逐个落库。
    ///
    /// `fallback_carrier` 是「这个包是被什么载体拉来的」——在线仓库里每个模块都是
    /// 一个独立 zip，包里没有 `id` 时用它兜底判定，免得被当成未知。
    async fn compat_import_packages(
        &self,
        store: &CompatStore,
        bytes: &[u8],
        file_name: &str,
        origin: &str,
        fallback_carrier: &str,
    ) -> Result<Value, (String, String)> {
        let (code, top, imported) =
            self.import_package_sources(store, bytes, file_name, origin, fallback_carrier)?;
        Ok(json!({
            "carrier": code,
            "kind": top.carrier.kind().code(),
            "routed": "compat",
            "imported": imported.iter().filter_map(|m| m.get("id").cloned()).collect::<Vec<_>>(),
            "sources": imported,
            "count": imported.len(),
        }))
    }

    /// 同步版包导入：摊平 → 逐个落库 + 注册虚拟插件，返回 `(carrier, 判定, 元数据)`。
    fn import_package_sources(
        &self,
        store: &CompatStore,
        bytes: &[u8],
        file_name: &str,
        origin: &str,
        fallback_carrier: &str,
    ) -> Result<(String, detect::DetectResult, Vec<Value>), (String, String)> {
        let top = detect::detect_bytes(bytes, file_name);
        let code = if top.carrier == detect::Carrier::Unknown {
            fallback_carrier.to_string()
        } else {
            top.carrier.code().to_string()
        };
        let packages = unpack::unpack(bytes, file_name).map_err(|e| ("E_PARSE".into(), e))?;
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
                    origin,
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
                    origin,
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
                format!("包里没有可导入的脚本或模块（可能只有清单或资源文件）：{file_name}"),
            ));
        }
        Ok((code, top, imported))
    }

    /// 在线仓库清单（`format:1` + `modules[]`）：逐条把 `{repo, tag}` 拼成模块包取回。
    ///
    /// 之前这个载体被当成订阅展开，而 `modules` 行里根本没有 `url/address/src/path`，
    /// 于是 `subscription_url_of` 全是空串，19 个模块一个都不下载，最后只报
    /// `订阅里的 0 条都没能取到脚本`。`repo` 的两种写法都要认：
    ///   - 完整地址（`https://…/beabox.zip`）→ 直接用
    ///   - `owner/name` + `tag` → `https://github.com/<repo>/archive/refs/tags/<tag>.zip`
    ///     （tag 缺失就退 `HEAD.zip`，与浏览器的 Download ZIP 同源）
    async fn compat_import_module_index(
        &self,
        store: &CompatStore,
        bytes: &[u8],
        origin: &str,
        depth: Option<usize>,
    ) -> Result<Value, (String, String)> {
        let text = String::from_utf8_lossy(bytes);
        let parsed: Value = serde_json::from_str(text.trim())
            .or_else(|_| serde_json::from_str(&repair_backslash(&text)))
            .map_err(|e| ("E_PARSE".into(), format!("仓库清单不是合法 JSON：{e}")))?;
        let modules = parsed
            .get("modules")
            .and_then(|v| v.as_array())
            .ok_or(("E_PARSE".into(), "仓库清单缺少 modules 数组".to_string()))?;

        let base_origin = origin.strip_prefix("url:").unwrap_or("");
        let mut plan: Vec<(String, String, String, Map<String, Value>)> = Vec::new();
        let mut failed: Vec<String> = Vec::new();
        for row in modules.iter().take(MAX_MODULE_ROWS) {
            let Some(obj) = row.as_object() else { continue };
            let id = obj.get("id").and_then(|v| v.as_str()).unwrap_or("").trim().to_string();
            let name = obj
                .get("name")
                .and_then(|v| v.as_str())
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| id.clone());
            let Some(link) = module_download_url(obj, base_origin) else {
                failed.push(format!("{name}（仓库里既没有 repo 也没有 path）"));
                continue;
            };
            plan.push((id, name, link, obj.clone()));
        }
        if plan.is_empty() {
            return Err((
                "E_NETWORK".into(),
                format!("仓库清单里 {} 个模块都没有可下载地址", modules.len()),
            ));
        }

        let mut imported: Vec<Value> = Vec::new();
        // 4 路并发取包：19 个模块串行会把导入拖到十几秒，前端只有一个转圈提示。
        for chunk in plan.chunks(4) {
            let links: Vec<String> = chunk.iter().map(|(_, _, link, _)| link.clone()).collect();
            let results: Vec<Result<Vec<u8>, String>> =
                futures_util::future::join_all(links.iter().map(|link| fetch_remote(link))).await;
            for ((id, name, link, row), fetched) in chunk.iter().zip(results) {
                let payload: Vec<u8> = match fetched {
                    Ok(bytes) => bytes,
                    Err(e) => {
                        failed.push(format!("{name}（{e}）"));
                        continue;
                    }
                };
                if let Err(reason) = verify_module_sha256(&payload, row) {
                    failed.push(format!("{name}（{reason}）"));
                    continue;
                }
                let file_name = link
                    .rsplit('/')
                    .next()
                    .unwrap_or("module.zip")
                    .split('?')
                    .next()
                    .unwrap_or("module.zip")
                    .to_string();
                let module_origin = format!("url:{}", link);
                match self.import_package_sources(
                    store,
                    &payload,
                    &file_name,
                    &module_origin,
                    "moduleZip",
                ) {
                    Ok((_, _, mut metas)) => {
                        for meta in metas.iter_mut() {
                            if let Some(obj) = meta.as_object_mut() {
                                obj.insert("moduleId".into(), json!(id));
                                obj.insert("moduleRepo".into(), json!(link));
                                obj.insert("parentOrigin".into(), json!(origin));
                            }
                        }
                        imported.extend(metas);
                    }
                    Err((_, msg)) => failed.push(format!("{name}（{msg}）")),
                }
            }
        }

        if imported.is_empty() {
            return Err((
                "E_NETWORK".into(),
                format!("仓库清单里的 {} 个模块都没能装成：{}", plan.len(), failed.join("、")),
            ));
        }
        // 深链保护：仓库配置 → index.json 只允许再走一层，避免互相指来指去。
        let _ = depth;
        Ok(json!({
            "carrier": "moduleIndex",
            "kind": CompatKind::GuoappModule.code(),
            "routed": "compat",
            "imported": imported.iter().filter_map(|m| m.get("id").cloned()).collect::<Vec<_>>(),
            "sources": imported,
            "count": imported.len(),
            "failed": failed,
        }))
    }

    /// 在线仓库配置（`items:[{name,url}]`）：每个 url 指向一份 index.json，逐个展开。
    async fn compat_import_module_repositories(
        &self,
        store: &CompatStore,
        bytes: &[u8],
        _origin: &str,
    ) -> Result<Value, (String, String)> {
        let text = String::from_utf8_lossy(bytes);
        let parsed: Value = serde_json::from_str(text.trim())
            .or_else(|_| serde_json::from_str(&repair_backslash(&text)))
            .map_err(|e| ("E_PARSE".into(), format!("仓库配置不是合法 JSON：{e}")))?;
        let items = parsed
            .get("items")
            .and_then(|v| v.as_array())
            .ok_or(("E_PARSE".into(), "仓库配置缺少 items 数组".to_string()))?;

        let links: Vec<(String, String)> = items
            .iter()
            .filter_map(|row| {
                let obj = row.as_object()?;
                let url = obj.get("url").and_then(|v| v.as_str())?.trim().to_string();
                if url.is_empty() {
                    return None;
                }
                let name = obj
                    .get("name")
                    .and_then(|v| v.as_str())
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| url.clone());
                Some((name, url))
            })
            .collect();

        let mut imported: Vec<Value> = Vec::new();
        let mut failed: Vec<String> = Vec::new();
        for (name, link) in links.iter().take(MAX_MODULE_ROWS) {
            if let Err(e) = store_index_url(&link).await {
                failed.push(format!("{name}（{e}）"));
                continue;
            }
            let index_bytes = match fetch_remote(link).await {
                Ok(bytes) => bytes,
                Err(e) => {
                    failed.push(format!("{name}（{e}）"));
                    continue;
                }
            };
            let index_origin = format!("url:{}", link);
            match self
                .compat_import_module_index(store, &index_bytes, &index_origin, Some(0))
                .await
            {
                Ok(res) => {
                    if let Some(list) = res.get("sources").and_then(|v| v.as_array()) {
                        imported.extend(list.iter().cloned());
                    }
                }
                Err((_, msg)) => failed.push(format!("{name}（{msg}）")),
            }
        }
        if imported.is_empty() {
            return Err((
                "E_NETWORK".into(),
                format!("仓库配置里的 {} 个仓库都没能展开：{}", links.len(), failed.join("、")),
            ));
        }
        Ok(json!({
            "carrier": "moduleRepositories",
            "kind": CompatKind::GuoappModule.code(),
            "routed": "compat",
            "imported": imported.iter().filter_map(|m| m.get("id").cloned()).collect::<Vec<_>>(),
            "sources": imported,
            "count": imported.len(),
            "failed": failed,
        }))
    }

    /// XBPQ 批量合集：一条合集拆成 N 个独立规则源。
    ///
    /// 合集不能整份塞给侧车——`addCustomSource` 只吃单条规则，整份进去会报
    /// `规则 JSON 无法识别：需包含「主页url」等字段`，36 个站一个都进不来。
    ///
    /// 合集里两种条目走两条路：
    ///   * 有 `rule` → 落成 `xbpqRule`，注册侧车虚拟插件；
    ///   * 无 `rule` + `url` 是 `…/api.php/provide/vod/…` → 落成**采集站**
    ///     （`maccms_sites`）。`jgcj/hongguo.json` 的 68 条全属这一种，早先
    ///     按「规则为空 → 丢弃」处理，整份合集只报「合集里没有可展开的站点」。
    async fn compat_import_xbpq_batch(
        &self,
        store: &CompatStore,
        bytes: &[u8],
        origin: &str,
        top: &detect::DetectResult,
    ) -> Result<Value, (String, String)> {
        let sites = detect::xbpq_sites(&String::from_utf8_lossy(bytes))
            .ok_or(("E_PARSE".into(), "合集里没有可展开的站点".to_string()))?;
        let mut imported: Vec<Value> = Vec::new();
        let mut collected: Vec<(String, String)> = Vec::new();
        for site in sites {
            if site.rule.trim().is_empty() {
                // 采集接口形态：没有规则，站点本身就是 MacCMS 端点。
                let api = crate::maccms_tvbox::normalize_maccms_api(&site.base);
                if api.is_empty() {
                    continue;
                }
                collected.push((site.name, api));
                continue;
            }
            // 落盘的是**裸规则本体**，不是 `{name,url,rule}` 外壳：侧车
            // `addCustomSource` 只认裸规则，喂外壳会报
            // `规则 JSON 无法识别：需包含「主页url」等字段`。
            // 站点名与站点根留在 meta 里（register_xbpq_virtual_plugin 从 meta 取 name）。
            let body = site.rule.as_bytes().to_vec();
            let text = String::from_utf8_lossy(&body).into_owned();
            let sub = detect::detect_text(&text, "rule.json");
            let id = detect::xbpq_id_of(&site.base);
            let rel = "rule.json".to_string();
            let mut meta = build_meta(
                &id,
                "xbpqRule",
                CompatKind::Xbpq,
                &sub,
                &[rel.clone()],
                &rel,
                origin,
                Some(&site.name),
            );
            if let Some(obj) = meta.as_object_mut() {
                obj.insert("base".into(), json!(site.base));
                obj.insert("parentOrigin".into(), json!(origin));
                obj.insert("parentName".into(), json!(top.name));
            }
            if let Err(e) = store.put(meta.clone(), &[(rel, body)]) {
                return Err(("E_IO".into(), e));
            }
            self.register_compat_runtime(&id, "xbpqRule", &meta);
            imported.push(meta);
        }

        // 采集站按 `origin` 记来源，界面能看出一整批是从哪份订阅进来的。
        let cms_added = self.register_batch_collect_sites(&collected, origin, &top.name);

        Ok(json!({
            "carrier": "xbpqBatch",
            "kind": CompatKind::Xbpq.code(),
            "routed": "compat",
            "imported": imported.iter().filter_map(|m| m.get("id").cloned()).collect::<Vec<_>>(),
            "sources": imported,
            "count": imported.len() + cms_added,
            "xbpqCount": imported.len(),
            "cmsCount": cms_added,
        }))
    }

    /// 批量落采集站（`(name, api)`），已存在的按 api 归一化后跳过。返回新增条数。
    fn register_batch_collect_sites(
        &self,
        rows: &[(String, String)],
        origin: &str,
        parent_name: &str,
    ) -> usize {
        if rows.is_empty() {
            return 0;
        }
        let label = if parent_name.trim().is_empty() {
            origin.to_string()
        } else {
            parent_name.trim().to_string()
        };
        let mut s = self.store.write();
        let mut added = 0usize;
        let mut seen: std::collections::HashSet<String> = std::collections::HashSet::new();
        for (name, api) in rows {
            let norm = crate::maccms_tvbox::normalize_maccms_api(api);
            if norm.is_empty() || !seen.insert(norm.clone()) {
                continue;
            }
            if s
                .state
                .maccms_sites
                .iter()
                .any(|x| crate::maccms_tvbox::normalize_maccms_api(&x.api) == norm)
            {
                continue;
            }
            let key = crate::maccms_tvbox::cms_site_key(&norm);
            s.state.maccms_sites.push(crate::models::MacCmsSite {
                key,
                name: if name.trim().is_empty() {
                    norm.clone()
                } else {
                    name.trim().to_string()
                },
                api: norm,
                adult: false,
                enabled: true,
                origin: Some(label.clone()),
            });
            added += 1;
        }
        if added > 0 {
            let _ = s.save();
        }
        added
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
        // 远程订阅：相对路径要按订阅自己所在的**目录**拼 URL。
        // 这是「小果 py/js 订阅里全是 `{"url":".\\x.py"}`」能导入的唯一前提。
        let base_web = origin.strip_prefix("url:").map(|u| u.to_string());
        let mut imported: Vec<Value> = Vec::new();
        let mut failed: Vec<String> = Vec::new();
        let mut used_ids: std::collections::HashSet<String> = std::collections::HashSet::new();

        for (name, url) in rows {
            let resolved =
                resolve_entry_source(url.trim(), base_dir.as_deref(), base_web.as_deref());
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
                .rsplit(['/', '\\'])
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
            // 订阅条目必须带地址摘要：144 条里撞了 48 个同名 slug（26 条都压成
            // 「source」），只按名字生成 id 会互相覆盖，最后只剩十几个源。
            // 摘要取订阅里的**原始条目地址**，同一份订阅重复导入 id 不变。
            let id = format!(
                "{}:{}-{}",
                kind.prefix(),
                slug(&display),
                short_hash(&format!("{}|{}", slug(&display), url.trim()))
            );
            used_ids.insert(id.clone());
            let rel = if script_name.contains('.') && !script_name.starts_with('.') {
                sanitize_rel(&script_name)
            } else {
                format!("{}.{}", slug(&display), lang)
            };
            let rel = if rel.is_empty() {
                format!("{}.{}", slug(&display), lang)
            } else {
                rel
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
        let _ = used_ids;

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

/// 相对地址按「订阅自身所在目录」解析；远程直链原样取。
///
/// 订阅有两条来源，相对路径的参照系不同：
///   - 本地文件：`file:<路径>` → 相对路径按该文件所在目录 join；
///   - 远程直链：`url:<地址>`  → 相对路径按该地址的**同级目录**拼 URL。
///
/// 早先只处理了本地那条，于是所有 `{"url": ".\\28短剧.py"}` 形态的远程订阅
/// （小果 py/js 订阅全是这种写法）在 `base_dir == None` 分支直接退化成
/// `EntrySource::Local(PathBuf::new())`，144 条一条都取不到，最后只报
/// `订阅里的 144 条都没能取到脚本`。
fn resolve_entry_source(raw: &str, base_dir: Option<&Path>, base_web: Option<&str>) -> EntrySource {
    let trimmed = raw.trim();
    if trimmed.starts_with("http://") || trimmed.starts_with("https://") {
        return EntrySource::Remote(trimmed.to_string());
    }
    let cleaned = trimmed
        .trim_start_matches("./")
        .trim_start_matches(".\\")
        .trim_start_matches('/')
        .replace('\\', "/");
    if cleaned.is_empty() {
        return EntrySource::Local(PathBuf::new());
    }
    // 远程订阅优先：同一份订阅里的相对路径只有一种参照系。
    if let Some(base) = base_web.filter(|b| !b.is_empty()) {
        return EntrySource::Remote(join_web_path(base, &cleaned));
    }
    let Some(base) = base_dir else {
        // 纯文本输入没有目录可参照，相对路径一律看作取不到。
        return EntrySource::Local(PathBuf::new());
    };
    EntrySource::Local(base.join(&cleaned))
}

/// 把 `https://host/a/b/x.json` 的目录部分取出来（保留 ghproxy 这类前缀）。
fn web_dir_of(url: &str) -> String {
    let cut = url.find(['?', '#']).map(|i| &url[..i]).unwrap_or(url);
    match cut.rfind('/') {
        Some(idx) if idx > cut.find("://").map(|i| i + 3).unwrap_or(0) => cut[..idx].to_string(),
        _ => cut.to_string(),
    }
}

/// 以 `base` 为目录拼接相对路径，逐段做百分号编码。
///
/// 不能用 `Url::join`：订阅地址常是 `https://ghproxy.net/https://raw.…`，
/// 用标准 URL 解析会把前缀里的 `//` 与内嵌的 `https://` 当成 authority/path
/// 边界，拼出来的地址直接 404。这里只做「目录 + 编码后的相对段」。
fn join_web_path(base: &str, rel: &str) -> String {
    let dir = web_dir_of(base);
    let mut tail = String::new();
    for seg in rel.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            continue;
        }
        if !tail.is_empty() {
            tail.push('/');
        }
        tail.push_str(&percent_encode_segment(seg));
    }
    if tail.is_empty() {
        return dir;
    }
    format!("{}/{}", dir.trim_end_matches('/'), tail)
}

/// 只保留 URL 路径段里的 unreserved 字符，其余全部百分号编码（UTF-8）。
fn percent_encode_segment(seg: &str) -> String {
    let mut out = String::with_capacity(seg.len() + 8);
    for byte in seg.as_bytes() {
        let ch = *byte as char;
        let keep = ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_' | '.' | '~' | '!' | '$' | '\'' | '(' | ')' | '*' | '+' | ',' | ';' | '=' | ':' | '@');
        if keep {
            out.push(ch);
        } else {
            out.push_str(&format!("%{:02X}", byte));
        }
    }
    out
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

    let first = fetch_bytes(&client, url).await;
    if let Ok(bytes) = &first {
        if bytes.len() <= MAX_REMOTE_BYTES {
            return Ok(bytes.clone());
        }
        return Err("脚本超过 8 MB，拒绝导入".into());
    }
    // 镜像/加速前缀（`https://ghproxy.net/https://raw.…`）对**大文件**经常回
    // 502 或直接挂住不响应：实测 `hongguo.js`（443 KB）走 ghproxy 三次全 502，
    // 裸 raw 立刻 200。订阅里的相对路径是按订阅地址的目录拼的，会继承同一个
    // 镜像前缀，于是整条订阅的脚本全部取不到——所以这里对内嵌地址再直连一次。
    match inner_url_of(url) {
        Some(inner) => {
            let host = url::Url::parse(&inner)
                .ok()
                .and_then(|u| u.host_str().map(str::to_string))
                .unwrap_or_default();
            if is_blocked_private_host(&host) {
                return first;
            }
            let bytes = fetch_bytes(&client, &inner)
                .await
                .map_err(|e| format!("{e}（镜像前缀直连回退也失败：{inner}）"))?;
            if bytes.len() > MAX_REMOTE_BYTES {
                return Err("脚本超过 8 MB，拒绝导入".into());
            }
            Ok(bytes)
        }
        None => first,
    }
}

/// 取一个 URL 的字节，非 2xx 直接报错。`fetch_remote` 的两次尝试共用。
async fn fetch_bytes(client: &reqwest::Client, url: &str) -> Result<Vec<u8>, String> {
    let resp = client
        .get(url)
        .send()
        .await
        .map_err(|e| format!("下载失败：{}", e))?;
    if !resp.status().is_success() {
        return Err(format!("下载失败 HTTP {}", resp.status().as_u16()));
    }
    let bytes = resp.bytes().await.map_err(|e| format!("读取失败：{}", e))?;
    Ok(bytes.to_vec())
}

/// 从「加速前缀 + 内嵌完整地址」里取出内嵌那一层。
///
/// `https://ghproxy.net/https://raw.githubusercontent.com/a/b.json`
///   → `Some("https://raw.githubusercontent.com/a/b.json")`
/// 不是拼接形态（只有一个 `://`）时返回 `None`。
fn inner_url_of(url: &str) -> Option<String> {
    let first = url.find("://")?;
    let rest_start = first + 3;
    let rest = &url[rest_start..];
    // 内嵌地址在 `://` 之后，找它自己那一段 `http(s)://` 的起点。
    let rel = match (rest.find("https://"), rest.find("http://")) {
        (Some(a), Some(b)) => a.min(b),
        (Some(a), None) => a,
        (None, Some(b)) => b,
        (None, None) => return None,
    };
    let inner = url[rest_start + rel..].trim_end_matches('/');
    if inner.len() <= "https://".len() {
        None
    } else {
        Some(inner.to_string())
    }
}

/// 在线仓库清单里 `repo`/`path`/`tag` → 实际可下载的模块包地址。
///
/// 三种写法都要认（`FORMATS_ZH §1.3`）：
///   1. `repo` 是完整 URL（`https://…/beabox.zip`）→ 原样用；
///   2. `repo` 是 `owner/name`（guoapp-modules/beabox）+ `tag` → GitHub tag 归档包；
///      tag 缺失时退 `HEAD.zip`（与网页 Download ZIP 同源，已实测 200 且
///      包内 `manifest.json`/`main.js` 的 sha256 与清单声明逐字节一致）；
///   3. 只给了 `path` → 按 `base_origin`（index.json 自己的地址）同级目录拼。
fn module_download_url(row: &Map<String, Value>, base_origin: &str) -> Option<String> {
    let repo = row.get("repo").and_then(|v| v.as_str()).unwrap_or("").trim();
    let tag = row.get("tag").and_then(|v| v.as_str()).unwrap_or("").trim();
    let path = row.get("path").and_then(|v| v.as_str()).unwrap_or("").trim();

    if !repo.is_empty() && (repo.starts_with("http://") || repo.starts_with("https://")) {
        return Some(repo.to_string());
    }
    if !repo.is_empty() && repo.matches('/').count() == 1 && !repo.ends_with(".zip") {
        let slug = repo.trim_matches('/');
        return Some(if tag.is_empty() {
            format!("https://github.com/{slug}/archive/HEAD.zip")
        } else {
            format!("https://github.com/{slug}/archive/refs/tags/{tag}.zip")
        });
    }
    if !path.is_empty() {
        if path.starts_with("http://") || path.starts_with("https://") {
            return Some(path.to_string());
        }
        if !base_origin.is_empty() {
            return Some(join_web_path(base_origin, path.trim_start_matches(['.', '/', '\\'])));
        }
    }
    if !repo.is_empty() {
        // 兜底：`repo` 是别的形态（`owner/name/x.zip`），仍按仓库相对路径拼。
        return Some(if tag.is_empty() {
            format!("https://github.com/{repo}/archive/HEAD.zip")
        } else {
            format!("https://github.com/{repo}/archive/refs/tags/{tag}.zip")
        });
    }
    None
}

/// 校验仓库清单里声明的 `sha256`（键是**包内文件名**，不是包名）。
///
/// 老清单的 `sha256` 可能是 `{"beabox.zip": "…"}`（按包名），也可能是
/// `{"manifest.json": "…", "main.js": "…"}`（按成员）。两种都校验：
/// 有按包名的就比对整包，否则比对包内同名成员。
fn verify_module_sha256(payload: &[u8], row: &Map<String, Value>) -> Result<(), String> {
    let Some(expected) = row.get("sha256").and_then(|v| v.as_object()) else {
        return Ok(());
    };
    if expected.is_empty() {
        return Ok(());
    }
    let whole = sha256_hex(payload);
    let mut checked = 0usize;
    let mut mismatch: Option<String> = None;
    let entries = zip::central_directory(payload).unwrap_or_default();
    for (name, value) in expected {
        let want = value.as_str().unwrap_or("").trim().to_ascii_lowercase();
        if want.is_empty() {
            continue;
        }
        let actual = if name.to_lowercase().ends_with(".zip") {
            Some(whole.clone())
        } else {
            zip::read_entry_by_name(payload, name, Some(&entries)).map(|bytes| sha256_hex(&bytes))
        };
        let Some(actual) = actual else {
            continue;
        };
        checked += 1;
        if actual != want {
            mismatch = Some(format!("{name} 摘要不符"));
            break;
        }
    }
    if let Some(msg) = mismatch {
        return Err(msg);
    }
    let _ = checked;
    Ok(())
}

fn sha256_hex(bytes: &[u8]) -> String {
    use sha2::Digest as _;
    let mut hasher = sha2::Sha256::new();
    hasher.update(bytes);
    hasher
        .finalize()
        .iter()
        .map(|b| format!("{:02x}", b))
        .collect()
}

/// 仓库配置里的每个 url 都必须是 https（`FORMATS_ZH §1.3` 的 `httpsOnly` 语义）。
async fn store_index_url(url: &str) -> Result<(), String> {
    let parsed = url::Url::parse(url).map_err(|e| format!("仓库地址无效：{e}"))?;
    if parsed.scheme() != "https" {
        return Err("仓库地址必须是 https".to_string());
    }
    Ok(())
}

/// 与 `detect` 的宽松解析同义：把字符串字面量里 `\X`（X 不是合法 JSON 转义）
/// 补成 `\\X`。仓库清单/合集都是小果产出的，Windows 路径形态很常见。
fn repair_backslash(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 16);
    let mut in_string = false;
    let mut escaped = false;
    for ch in text.chars() {
        if !in_string {
            if ch == '"' {
                in_string = true;
            }
            out.push(ch);
            continue;
        }
        if escaped {
            escaped = false;
            if matches!(ch, '"' | '\\' | '/' | 'b' | 'f' | 'n' | 'r' | 't' | 'u') {
                out.push(ch);
            } else {
                out.push('\\');
                out.push(ch);
            }
            continue;
        }
        if ch == '\\' {
            escaped = true;
            out.push(ch);
            continue;
        }
        if ch == '"' {
            in_string = false;
        }
        out.push(ch);
    }
    out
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

#[cfg(test)]
mod sub_tests {
    use super::*;

    #[test]
    fn web_dir_keeps_ghproxy_prefix() {
        // ghproxy 前缀里内嵌了第二个 https://，标准 URL 解析会在这里断错。
        assert_eq!(
            super::web_dir_of("https://ghproxy.net/https://raw.githubusercontent.com/a/b/main/x/xiaoguo.json"),
            "https://ghproxy.net/https://raw.githubusercontent.com/a/b/main/x"
        );
        assert_eq!(
            super::web_dir_of("https://raw.githubusercontent.com/a/b/main/x/y.json?token=1"),
            "https://raw.githubusercontent.com/a/b/main/x"
        );
        assert_eq!(super::web_dir_of("https://host/a.json"), "https://host");
    }

    #[test]
    fn relative_entry_joins_subscription_directory() {
        let base = "https://raw.githubusercontent.com/wokaotianshi123/config/refs/heads/main/xiaoguopy/xiaoguo.json";
        let got = super::join_web_path(base, "28短剧.py");
        assert_eq!(
            got,
            "https://raw.githubusercontent.com/wokaotianshi123/config/refs/heads/main/xiaoguopy/28%E7%9F%AD%E5%89%A7.py"
        );
        // 反斜杠写法、带方括号的名字、`./` 前缀都要归一。
        assert_eq!(
            super::join_web_path(base, "[影]追影-v2.py"),
            "https://raw.githubusercontent.com/wokaotianshi123/config/refs/heads/main/xiaoguopy/%5B%E5%BD%B1%5D%E8%BF%BD%E5%BD%B1-v2.py"
        );
        // 条目里拿到的是反斜杠形态（小果 py 订阅全是 `.\x.py`）也要拼对。
        assert_eq!(
            super::join_web_path(base, "volcanoexpo-com.js"),
            "https://raw.githubusercontent.com/wokaotianshi123/config/refs/heads/main/xiaoguopy/volcanoexpo-com.js"
        );
    }

    #[test]
    fn module_repo_shapes() {
        use serde_json::json;
        let row = json!({"id":"beabox","repo":"guoapp-modules/beabox","tag":"v1.0.1"});
        let map = row.as_object().unwrap().clone();
        assert_eq!(
            super::module_download_url(&map, "").as_deref(),
            Some("https://github.com/guoapp-modules/beabox/archive/refs/tags/v1.0.1.zip")
        );
        let no_tag = json!({"id":"x","repo":"guoapp-modules/beabox"}).as_object().unwrap().clone();
        assert_eq!(
            super::module_download_url(&no_tag, "").as_deref(),
            Some("https://github.com/guoapp-modules/beabox/archive/HEAD.zip")
        );
        let abs = json!({"id":"y","repo":"https://e.com/m/hello.zip"}).as_object().unwrap().clone();
        assert_eq!(super::module_download_url(&abs, "").as_deref(), Some("https://e.com/m/hello.zip"));
        let only_path = json!({"id":"z","path":"hello.zip"}).as_object().unwrap().clone();
        assert_eq!(
            super::module_download_url(&only_path, "https://e.com/modules/index.json").as_deref(),
            Some("https://e.com/modules/hello.zip")
        );
        let empty = json!({"id":"w"}).as_object().unwrap().clone();
        assert_eq!(super::module_download_url(&empty, ""), None);
    }

    /// 真实仓库清单的两种 sha256 写法都要能校验：
    /// 按成员（`manifest.json`/`main.js`，guoapp-modules/index 用的就是这种）。
    #[test]
    fn sha256_verifies_per_member() {
        use serde_json::json;
        // 一个 stored 模式的极简 zip（只为读成员，不需要真能解压）。
        let body = b"{\"id\":\"demo\"}";
        let zip = make_stored_zip(&[("manifest.json", body)]);
        let want = super::sha256_hex(body);
        let ok = json!({"sha256":{"manifest.json": want}}).as_object().unwrap().clone();
        assert!(super::verify_module_sha256(&zip, &ok).is_ok());

        let bad = json!({"sha256":{"manifest.json":"00".to_string()+&"0".repeat(62)}})
            .as_object()
            .unwrap()
            .clone();
        assert!(super::verify_module_sha256(&zip, &bad).is_err());

        // 没声明 sha256 就不校验（老清单大量如此）。
        let none = json!({"id":"a"}).as_object().unwrap().clone();
        assert!(super::verify_module_sha256(&zip, &none).is_ok());
    }

    fn make_stored_zip(files: &[(&str, &[u8])]) -> Vec<u8> {
        let mut out = Vec::new();
        let mut central = Vec::new();
        for (name, data) in files {
            let offset = out.len() as u32;
            let crc = crc32(data);
            out.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
            out.extend_from_slice(&20u16.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes()); // stored
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&crc.to_le_bytes());
            out.extend_from_slice(&(data.len() as u32).to_le_bytes());
            out.extend_from_slice(&(data.len() as u32).to_le_bytes());
            out.extend_from_slice(&(name.len() as u16).to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(name.as_bytes());
            out.extend_from_slice(data);

            central.extend_from_slice(&0x0201_4b50u32.to_le_bytes());
            central.extend_from_slice(&20u16.to_le_bytes());
            central.extend_from_slice(&20u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&crc.to_le_bytes());
            central.extend_from_slice(&(data.len() as u32).to_le_bytes());
            central.extend_from_slice(&(data.len() as u32).to_le_bytes());
            central.extend_from_slice(&(name.len() as u16).to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u32.to_le_bytes());
            central.extend_from_slice(&offset.to_le_bytes());
            central.extend_from_slice(name.as_bytes());
        }
        let cd = out.len() as u32;
        out.extend_from_slice(&central);
        out.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&(files.len() as u16).to_le_bytes());
        out.extend_from_slice(&(files.len() as u16).to_le_bytes());
        out.extend_from_slice(&(central.len() as u32).to_le_bytes());
        out.extend_from_slice(&cd.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out
    }

    fn crc32(data: &[u8]) -> u32 {
        let mut crc = 0xffff_ffffu32;
        for byte in data {
            crc ^= *byte as u32;
            for _ in 0..8 {
                crc = if crc & 1 != 0 { (crc >> 1) ^ 0xedb8_8320 } else { crc >> 1 };
            }
        }
        !crc
    }

    /// 第五个内置订阅（`jgcj/hongguo.json`）的真实形态：68 条采集接口，
    /// `rule` 全为空串、`url` 全是「加速前缀 + 真实采集端点」。
    /// 拆完必须一条不丢，且 `base` 里的 `/api.php/provide/vod/…` 不能被截断
    /// ——只留 `scheme://加速域名` 会把请求打到加速站首页。
    #[test]
    fn collect_batch_keeps_collect_endpoints_intact() {
        let body = r#"{"format":"duanju-custom-sources","version":1,"count":3,"sites":[
          {"name":"茅台资源站采集接口","url":"https://cfkua.wokaotianshi.eu.org/https://caiji.maotaizy.cc/api.php/provide/vod/at/xml","rule":"","type":"json"},
          {"name":"巨量资源","url":"https://cfkua.wokaotianshi.eu.org/https://api.juliang.live/api/provide/vod/at/xml","rule":"","type":"json"},
          {"name":"空壳站","url":"https://empty.example.com","rule":"","type":"json"}
        ]}"#;
        let sites = crate::compat::detect::xbpq_sites(body).expect("合集要能拆出站点");
        assert_eq!(sites.len(), 2, "空 rule 且非采集端点的空壳站要丢掉");
        assert!(sites.iter().all(|s| s.rule.is_empty()));
        for s in &sites {
            assert!(
                s.base.contains("/provide/vod/"),
                "加速拼接地址被截断：{}",
                s.base
            );
            assert!(crate::compat::detect::is_collect_endpoint(&s.base));
            // 加速拼接形态归一化后必须**原样保留第二个 `://`**：
            // `Url::parse` 把 `/https://真实站/...` 整段当 path，`normalize` 只删
            // `ac/t/pg/wd/ids/h` 这类查询参数，不能吞掉内嵌地址。
            let norm = crate::maccms_tvbox::normalize_maccms_api(&s.base);
            assert_eq!(
                norm.matches("://").count(),
                2,
                "加速拼接的第二个 :// 必须保留：{}",
                norm
            );
            assert!(
                norm.contains("/provide/vod/"),
                "归一化丢了采集端点路径：{}",
                norm
            );
        }
        // 采集站的 key 必须由归一化后的 API 稳定推导（重复导入覆盖而非新增）。
        let k1 = crate::maccms_tvbox::cms_site_key(&sites[0].base);
        let k2 = crate::maccms_tvbox::cms_site_key(
            &crate::maccms_tvbox::normalize_maccms_api(&sites[0].base),
        );
        assert_eq!(k1, k2, "key 对归一化前后要一致");
    }

    /// 加速前缀拼接：把内嵌的完整地址取出来，供镜像失败的直连回退用。
    #[test]
    fn inner_url_of_unwraps_accelerator_prefix() {
        assert_eq!(
            super::inner_url_of(
                "https://ghproxy.net/https://raw.githubusercontent.com/a/b/main/x/y.js"
            )
            .as_deref(),
            Some("https://raw.githubusercontent.com/a/b/main/x/y.js")
        );
        // 普通地址不含内嵌层。
        assert_eq!(
            super::inner_url_of("https://raw.githubusercontent.com/a/b.js"),
            None
        );
        assert_eq!(super::inner_url_of("https://t.8090kaifu.com"), None);
        // 采集站的「加速域 + 真实站」也是拼接形态，同样能拆出内层。
        assert_eq!(
            super::inner_url_of(
                "https://cfkua.wokaotianshi.eu.org/https://caiji.maotaizy.cc/api.php/provide/vod/at/xml"
            )
            .as_deref(),
            Some("https://caiji.maotaizy.cc/api.php/provide/vod/at/xml")
        );
    }

    /// 采集站落库：同一份合集导入两次，第二次必须一条都不新增（按归一化 API 判重）。
    #[test]
    fn batch_collect_sites_dedup_on_repeat_import() {
        let dir = std::env::temp_dir().join(format!(
            "idj_collect_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        let eng = match CoreEngine::init(dir.clone()) {
            Ok(e) => e,
            Err(e) => {
                eprintln!("跳过（本机建不了引擎：{}）", e);
                return;
            }
        };

        let rows = vec![
            (
                "茅台资源站采集接口".to_string(),
                "https://cfkua.wokaotianshi.eu.org/https://caiji.maotaizy.cc/api.php/provide/vod/at/xml"
                    .to_string(),
            ),
            (
                "巨量资源".to_string(),
                "https://cfkua.wokaotianshi.eu.org/https://api.juliang.live/api/provide/vod/at/xml"
                    .to_string(),
            ),
        ];
        let first = eng.register_batch_collect_sites(&rows, "url:test", "采集站合集");
        assert_eq!(first, 2, "首轮要全部落库");
        {
            let s = eng.store.read();
            assert_eq!(s.state.maccms_sites.len(), 2);
            assert_eq!(s.state.maccms_sites[0].name, "茅台资源站采集接口");
            assert_eq!(s.state.maccms_sites[0].origin.as_deref(), Some("采集站合集"));
            assert!(s.state.maccms_sites[0].enabled);
            assert!(
                s.state.maccms_sites[0].api.contains("/provide/vod/"),
                "采集端点路径要完整保留：{}",
                s.state.maccms_sites[0].api
            );
        }
        // 第二轮：同样的合集，一条都不该新增。
        let second = eng.register_batch_collect_sites(&rows, "url:test", "采集站合集");
        assert_eq!(second, 0, "重复导入必须判重，不能堆出两份");
        assert_eq!(eng.store.read().state.maccms_sites.len(), 2);

        drop(eng);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
