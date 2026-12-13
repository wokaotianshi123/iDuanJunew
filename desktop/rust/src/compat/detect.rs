//! 统一格式探测（桌面端）。
//!
//! **这份文件是 `prototypes/guoapp-compat/dart/lib/compat_detect.dart` 的逐条移植**，
//! 判定顺序、阈值、键表、提示文案必须与该参考实现完全一致；对拍基准是
//! `docs/guoapp-compat/fixtures/detect_golden.json`（51 条，覆盖全部 carrier）。
//!
//! 规则编号（本文件里的 `@T`/`@Z`/`@A`/`@J`/`@C`/`@P` 加两位数字）是四端共用的锚点：
//! 改规则要连编号一起改，否则 `bin/compat_audit.dart` 会报「规则序列不一致」。
//!
//! 已知与规范文字的差异：`FORMATS_ZH.md` 提过"容错：注释、尾逗号"，
//! 但参考实现只修反斜杠路径（小果产出的 JSON 都是严格的，注释容忍没人用）。
//! 四端一律照参考实现，别自己加戏。

use std::collections::BTreeSet;

use once_cell::sync::Lazy;
use regex::Regex;
use serde_json::{Map, Value};
use sha2::{Digest, Sha256};

use super::zip;

// ---------------------------------------------------------------- 结果模型

/// 载体：源在磁盘/网络上的具体形态。
///
/// `ModuleManifest` 与 Dart 版对齐保留（当前判定路径不用它），避免四端枚举
/// 不一致导致 golden 里出现"某端没有这个载体"。
#[allow(dead_code)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Carrier {
    ModuleZip,
    ModuleBundle,
    ModuleIndex,
    ModuleRepositories,
    ModuleManifest,
    ModuleScript,
    ManifestOnly,
    XbpqRule,
    XbpqBatch,
    XbpqList,
    JsScript,
    JsSubscription,
    JsSubscriptionZip,
    PyScript,
    PySubscription,
    PySubscriptionZip,
    /// HGhubX 源包（`hg.json` / `hghubx-src://` 口令）：manifest + code 装在一个 JSON 里。
    HgxPackage,
    IdjPlugin,
    IdjSubscription,
    IdjBackup,
    IdjLegadoSource,
    Tvbox,
    M3u,
    UrlList,
    Unknown,
}

impl Carrier {
    /// 与 Dart `Carrier.code`（即 enum 名）逐字一致，golden 里存的就是它。
    pub fn code(self) -> &'static str {
        match self {
            Carrier::ModuleZip => "moduleZip",
            Carrier::ModuleBundle => "moduleBundle",
            Carrier::ModuleIndex => "moduleIndex",
            Carrier::ModuleRepositories => "moduleRepositories",
            Carrier::ModuleManifest => "moduleManifest",
            Carrier::ModuleScript => "moduleScript",
            Carrier::ManifestOnly => "manifestOnly",
            Carrier::XbpqRule => "xbpqRule",
            Carrier::XbpqBatch => "xbpqBatch",
            Carrier::XbpqList => "xbpqList",
            Carrier::JsScript => "jsScript",
            Carrier::JsSubscription => "jsSubscription",
            Carrier::JsSubscriptionZip => "jsSubscriptionZip",
            Carrier::PyScript => "pyScript",
            Carrier::PySubscription => "pySubscription",
            Carrier::PySubscriptionZip => "pySubscriptionZip",
            Carrier::HgxPackage => "hgxPackage",
            Carrier::IdjPlugin => "idjPlugin",
            Carrier::IdjSubscription => "idjSubscription",
            Carrier::IdjBackup => "idjBackup",
            Carrier::IdjLegadoSource => "idjLegadoSource",
            Carrier::Tvbox => "tvbox",
            Carrier::M3u => "m3u",
            Carrier::UrlList => "urlList",
            Carrier::Unknown => "unknown",
        }
    }

    /// 该载体产出哪类源；仓库/订阅本身不是源，归到它将要产出的类型。
    pub fn kind(self) -> CompatKind {
        match self {
            Carrier::ModuleZip
            | Carrier::ModuleBundle
            | Carrier::ModuleIndex
            | Carrier::ModuleRepositories
            | Carrier::ModuleManifest
            | Carrier::ModuleScript
            | Carrier::ManifestOnly => CompatKind::GuoappModule,
            Carrier::XbpqRule | Carrier::XbpqBatch | Carrier::XbpqList => CompatKind::Xbpq,
            Carrier::JsScript
            | Carrier::JsSubscription
            | Carrier::JsSubscriptionZip
            | Carrier::HgxPackage => CompatKind::Js,
            Carrier::PyScript | Carrier::PySubscription | Carrier::PySubscriptionZip => {
                CompatKind::Py
            }
            Carrier::IdjPlugin
            | Carrier::IdjSubscription
            | Carrier::IdjBackup
            | Carrier::IdjLegadoSource
            | Carrier::Tvbox
            | Carrier::M3u
            | Carrier::UrlList
            | Carrier::Unknown => CompatKind::None,
        }
    }

    /// 该载体本身就是一个可直接安装的源吗（仓库/订阅要先展开）。
    pub fn is_direct_source(self) -> bool {
        matches!(
            self,
            Carrier::ModuleZip
                | Carrier::XbpqRule
                | Carrier::JsScript
                | Carrier::PyScript
                | Carrier::HgxPackage
        )
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CompatKind {
    GuoappModule,
    Xbpq,
    Js,
    Py,
    None,
}

impl CompatKind {
    pub fn code(self) -> &'static str {
        match self {
            CompatKind::GuoappModule => "guoappModule",
            CompatKind::Xbpq => "xbpq",
            CompatKind::Js => "js",
            CompatKind::Py => "py",
            CompatKind::None => "none",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            CompatKind::GuoappModule => "小果模块",
            CompatKind::Xbpq => "XBPQ 规则",
            CompatKind::Js => "JS 沙箱源",
            CompatKind::Py => "PY 沙箱源",
            CompatKind::None => "未识别",
        }
    }

    /// 入库时用的 ID 前缀（见 SPEC §3.1）。
    pub fn prefix(self) -> &'static str {
        match self {
            CompatKind::GuoappModule => "guoapp:",
            CompatKind::Xbpq => "xbpq:",
            CompatKind::Js => "js:",
            CompatKind::Py => "py:",
            CompatKind::None => "",
        }
    }
}

/// 探测结果。三端只依赖这里列出的字段，别各自加私货。
#[derive(Debug, Clone)]
pub struct DetectResult {
    pub carrier: Carrier,
    pub reason: String,
    pub name: String,
    pub source_ids: Vec<String>,
    pub score: i32,
    pub entries: usize,
}

impl DetectResult {
    fn new(carrier: Carrier, reason: impl Into<String>) -> Self {
        Self {
            carrier,
            reason: reason.into(),
            name: String::new(),
            source_ids: Vec::new(),
            score: 0,
            entries: 0,
        }
    }

    fn name(mut self, name: impl Into<String>) -> Self {
        self.name = name.into();
        self
    }

    fn ids(mut self, ids: Vec<String>) -> Self {
        self.source_ids = ids;
        self
    }

    fn score(mut self, score: i32) -> Self {
        self.score = score;
        self
    }

    fn entries(mut self, entries: usize) -> Self {
        self.entries = entries;
        self
    }

    pub fn kind(&self) -> CompatKind {
        self.carrier.kind()
    }

    pub fn ok(&self) -> bool {
        self.carrier != Carrier::Unknown
    }
}

// 下面 6 组键表是四端必须逐字一致的判定数据。
// 审计工具（`bin/compat_audit.dart`）按 `@set` 标记跨语言对拍，改动必须四端同步。

// @set begin xbpqStrong
const XBPQ_STRONG_KEYS: &[&str] = &["分类url", "分类Url", "分类", "播放数组", "数组", "跳转播放链接"];
// @set end

// @set begin xbpqWeak
const XBPQ_WEAK_KEYS: &[&str] = &[
    "主页url", "首页url", "标题", "链接", "列表图片", "搜索url", "详情url", "二次截取", "请求头",
    "类型", "线路数组", "播放列表", "播放标题", "播放链接",
];
// @set end

// @set begin xbpqVeto
const XBPQ_VETO_KEYS: &[&str] = &["bookSourceUrl", "ruleSearch", "bookSourceName"];
// @set end

// @set begin subscriptionContainer
const SUBSCRIPTION_CONTAINER_KEYS: &[&str] = &["sources", "js", "scripts", "list", "data", "plugins", "urls"];
// @set end

// @set begin subscriptionUrl
const SUBSCRIPTION_URL_KEYS: &[&str] = &["url", "address", "src", "path"];
// @set end

// @set begin subscriptionName
const SUBSCRIPTION_NAME_KEYS: &[&str] = &["name", "title"];
// @set end

// ---------------------------------------------------------------- 入口

/// 统一入口：先给字节就给字节，否则按文本判。
pub fn detect(text: Option<&str>, bytes: Option<&[u8]>, file_name: &str) -> DetectResult {
    if let Some(raw) = bytes.filter(|b| !b.is_empty()) {
        return detect_bytes(raw, file_name);
    }
    match text.filter(|t| !t.is_empty()) {
        Some(t) => detect_text(t, file_name),
        None => DetectResult::new(Carrier::Unknown, "没有输入"),
    }
}

/// 文本输入探测。
pub fn detect_text(text: &str, file_name: &str) -> DetectResult {
    let body = text
        .strip_prefix('\u{feff}')
        .unwrap_or(text)
        .replace("\r\n", "\n")
        .replace('\r', "\n");
    let trimmed = body.trim();
    if trimmed.is_empty() {
        // @T01
        return DetectResult::new(Carrier::Unknown, "内容为空");
    }
    if trimmed.starts_with("#EXTM3U") {
        // @T02
        return DetectResult::new(Carrier::M3u, "以 #EXTM3U 开头");
    }
    if let Some(payload) = trimmed.strip_prefix("hghubx-src://") {
        // @T06
        if let Some(result) = hgx_from_share(payload) {
            return result;
        }
        return DetectResult::new(Carrier::Unknown, "HGhubX 口令解码后不是有效源包");
    }
    if looks_like_bare_share(trimmed) {
        // 裸 base64 可能只是随手粘贴的脚本/配置，解不动就走原来的判定，不能直接报错。
        if let Some(result) = hgx_from_share(trimmed) {
            return result;
        }
    }
    if trimmed.starts_with('{') || trimmed.starts_with('[') {
        // @T03
        if let Some(parsed) = parse_json_loose(trimmed) {
            return classify_json(&parsed, file_name);
        }
        // 看着像 JSON 但解析失败：可能是脚本里带了 JSON 字面量，继续按代码试。
    }
    if let Some(result) = classify_code(trimmed, file_name) {
        // @T04
        return result;
    }
    // @T05
    classify_plain_lines(trimmed)
}

/// 字节输入（zip）探测。
pub fn detect_bytes(bytes: &[u8], file_name: &str) -> DetectResult {
    if !zip::is_zip(bytes) {
        // 不是 zip 就按文本再判一次，某些平台拿到的“文件”其实是文本。
        return detect_text(&String::from_utf8_lossy(bytes), file_name);
    }
    let entries = match zip::central_directory(bytes) {
        Ok(entries) => entries,
        Err(error) => return DetectResult::new(Carrier::Unknown, format!("压缩包损坏：{error}")),
    };
    if entries.is_empty() {
        return DetectResult::new(Carrier::Unknown, "空压缩包");
    }
    let names: Vec<String> = entries
        .iter()
        .filter(|entry| !entry.is_dir)
        .map(|entry| entry.name.replace('\\', "/"))
        .collect();
    let lower: BTreeSet<String> = names.iter().map(|n| n.to_lowercase()).collect();

    if lower.contains("backup.json") {
        // @Z01
        return DetectResult::new(Carrier::IdjBackup, "含 backup.json").entries(names.len());
    }

    if lower.contains("manifest.json") {
        let manifest = zip::read_entry_by_name(bytes, "manifest.json", Some(&entries))
            .map(|raw| parse_json_loose(&String::from_utf8_lossy(&raw)))
            .flatten();
        let map = manifest
            .as_ref()
            .and_then(|value| value.as_object())
            .cloned()
            .unwrap_or_default();
        let has_main = lower.contains("main.js");
        let idj_mark = map.contains_key("idj")
            || map.contains_key("engine")
            || map.contains_key("script")
            || map.contains_key("idjVersion");
        if idj_mark {
            // @Z02
            return DetectResult::new(Carrier::IdjPlugin, "manifest 含 idj/engine/script 字段")
                .name(str_or(&map, "name", ""))
                .ids(id_if_present(&map, "id"))
                .score(95)
                .entries(names.len());
        }
        if has_main && map.get("id").map(|v| !v.is_null()).unwrap_or(false) {
            // @Z03
            return DetectResult::new(Carrier::ModuleZip, "根目录 manifest.json + main.js，清单有 id")
                .name(str_or(&map, "name", &str_or(&map, "id", "")))
                .ids(id_if_present(&map, "id"))
                .score(100)
                .entries(names.len());
        }
        if !has_main && map.get("id").map(|v| !v.is_null()).unwrap_or(false) {
            // @Z04 只有清单：可能是资源包，也可能漏了入口脚本。
            return DetectResult::new(Carrier::Unknown, "清单有 id 但缺少 main.js")
                .name(str_or(&map, "name", ""))
                .entries(names.len());
        }
    }

    if lower.contains("xiaoguo.json") {
        let has_py = names.iter().any(|n| n.to_lowercase().ends_with(".py"));
        let has_js = names.iter().any(|n| n.to_lowercase().ends_with(".js"));
        if has_py && !has_js {
            // @Z05
            return DetectResult::new(Carrier::PySubscriptionZip, "含 xiaoguo.json 与 .py 脚本")
                .name("xiaoguo.json")
                .entries(names.len());
        }
        // @Z06
        return DetectResult::new(Carrier::JsSubscriptionZip, "含 xiaoguo.json 与 .js 脚本")
            .name("xiaoguo.json")
            .entries(names.len());
    }

    let all_zip = !names.is_empty() && names.iter().all(|n| n.to_lowercase().ends_with(".zip"));
    if all_zip {
        // @Z07
        return DetectResult::new(Carrier::ModuleBundle, "成员全部是子 zip")
            .name(file_name)
            .entries(names.len());
    }

    // 必须是**去重后的子目录集合**：同一个目录下 manifest.json + main.js 两个成员
    // 都会进来，用 Vec 直接 push 会把这个目录数成 2（golden 里 module-bundle-folder
    // 就是 2 个目录 4 个文件，数成 4 会与 Dart 参考实现不一致）。
    let mut folders: BTreeSet<String> = BTreeSet::new();
    for name in &names {
        if let Some(cut) = name.find('/') {
            if cut > 0 {
                folders.insert(name[..cut].to_string());
            }
        }
    }
    let mut folder_modules = 0;
    for folder in &folders {
        if lower.contains(&format!("{}/manifest.json", folder.to_lowercase()))
            && lower.contains(&format!("{}/main.js", folder.to_lowercase()))
        {
            folder_modules += 1;
        }
    }
    if folder_modules > 0 {
        // @Z08
        return DetectResult::new(
            Carrier::ModuleBundle,
            format!("一级子目录里含 manifest.json + main.js（{folder_modules} 个）"),
        )
        .name(file_name)
        .entries(names.len());
    }

    // @Z09
    DetectResult::new(Carrier::Unknown, "zip 结构合法，但没有找到可导入的内容").entries(names.len())
}

// ---------------------------------------------------------------- JSON 分支

/// HGhubX 源包的结构判定（`hg.json` 本体）。
///
/// 条件与 guoappxp 的 `HgxSourcePackage.tryParse` 一致：manifest 是对象且 id/name
/// 非空、id 符合 `^[a-z0-9][a-z0-9._-]{1,95}$`、code 非空且不超过 256 KB。
fn hgx_result_of(map: &Map<String, Value>) -> Option<DetectResult> {
    let manifest = map.get("manifest")?.as_object()?;
    let code = map.get("code")?.as_str()?;
    let id = manifest.get("id").and_then(|v| v.as_str()).unwrap_or("").trim();
    let name = manifest
        .get("name")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim();
    if id.is_empty() || name.is_empty() {
        return None;
    }
    if !HGX_ID.is_match(id) {
        return None;
    }
    let body = code.trim();
    if body.is_empty() || body.len() > 256 * 1024 {
        return None;
    }
    Some(
        DetectResult::new(Carrier::HgxPackage, "HGhubX 源包（manifest + code）")
            .name(name)
            .entries(1)
            .score(100),
    )
}

fn looks_like_bare_share(text: &str) -> bool {
    text.len() >= 80 && text.len() <= 4 * 1024 * 1024 && BARE_SHARE.is_match(text)
}

/// 解分享口令：base64url（标准 base64 也认）→ 可选 gzip → JSON → 源包。
fn hgx_from_share(payload: &str) -> Option<DetectResult> {
    use base64::Engine as _;
    let compact: String = payload.chars().filter(|c| !c.is_whitespace()).collect();
    // 口令正文可能是 url-safe 也可能是标准 base64，带不带 `=` 填充都得认：
    // 先按原样试两种，再削掉填充试两种（Dart 的 base64Url.encode 带填充，
    // 而多数分享口令是去填充的 base64url）。
    let trimmed = compact.trim_end_matches('=');
    let bytes = base64::engine::general_purpose::URL_SAFE
        .decode(compact.as_bytes())
        .or_else(|_| base64::engine::general_purpose::STANDARD.decode(compact.as_bytes()))
        .or_else(|_| base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(trimmed.as_bytes()))
        .or_else(|_| base64::engine::general_purpose::STANDARD_NO_PAD.decode(trimmed.as_bytes()))
        .ok()?;
    if bytes.len() > 8 * 1024 * 1024 {
        return None;
    }
    let raw = if bytes.len() > 2 && bytes[0] == 0x1f && bytes[1] == 0x8b {
        use std::io::Read;
        let mut out = Vec::new();
        flate2::read::GzDecoder::new(&bytes[..])
            .take(16 * 1024 * 1024)
            .read_to_end(&mut out)
            .ok()?;
        out
    } else {
        bytes
    };
    let parsed: Value = serde_json::from_slice(&raw).ok()?;
    hgx_result_of(parsed.as_object()?)
}

fn classify_json(parsed: &Value, file_name: &str) -> DetectResult {
    // @A01 Legado 书源（数组或单条）：带 bookSourceUrl/ruleSearch，交给小说模块，
    // 绝不允许被订阅规则吞掉（真实踩过：书源数组会命中订阅容器）。
    if looks_legado(parsed) {
        return DetectResult::new(Carrier::IdjLegadoSource, "Legado 书源（bookSourceUrl/ruleSearch）")
            .name(file_name)
            .entries(if parsed.is_array() {
                parsed.as_array().map(|a| a.len()).unwrap_or(0)
            } else {
                1
            })
            .score(95);
    }
    if let Some(items) = parsed.as_array() {
        // @A02 订阅数组：必须至少一条带地址，否则不是订阅。
        let rows = subscription_rows_of_array(items);
        if !rows.is_empty() {
            if let Some(result) = subscription_result(&rows, "数组形态的订阅") {
                return result;
            }
        }
        return DetectResult::new(Carrier::Unknown, "数组里没有可识别的条目");
    }
    let Some(map) = parsed.as_object() else {
        return DetectResult::new(Carrier::Unknown, "JSON 根不是对象/数组");
    };

    // @A03 HGhubX 源包（`hg.json`）：manifest 与 code 装在同一个 JSON 里，本身就是源。
    // 必须先于 iDuanJu 插件包判定——两者都带 manifest，区别在于 HGX 带 `code` 而没有 `files`。
    if let Some(result) = hgx_result_of(map) {
        return result;
    }

    // @J01 小果自定义源合集。
    if map.get("format").and_then(|v| v.as_str()) == Some("duanju-custom-sources")
        && map.get("sites").map(|v| v.is_array()).unwrap_or(false)
    {
        let sites = map["sites"].as_array().cloned().unwrap_or_default();
        return DetectResult::new(
            Carrier::XbpqBatch,
            "format=duanju-custom-sources 且含 sites",
        )
        .name(file_name)
        .ids(xbpq_ids_of(&sites))
        .score(100)
        .entries(sites.len());
    }

    // @J02 iDuanJu 插件订阅。
    if map.contains_key("plugins") || map.contains_key("cms") {
        return DetectResult::new(
            Carrier::IdjSubscription,
            "顶层含 plugins / cms（iDuanJu 既有订阅）",
        )
        .name(str_or(map, "name", file_name))
        .score(100);
    }

    // @J03 iDuanJu 插件包（真实形态是 JSON 文本：{manifest,files} 或裸清单 + schema）。
    if looks_idj_plugin_json(map) {
        let manifest = map.get("manifest").and_then(|v| v.as_object());
        let id = match manifest {
            Some(m) => m.get("id"),
            None => map.get("id"),
        };
        let name = match manifest {
            Some(m) => str_or(m, "name", file_name),
            None => str_or(map, "name", file_name),
        };
        return DetectResult::new(
            Carrier::IdjPlugin,
            "JSON 插件包：manifest+files / schema 以 idj 开头",
        )
        .name(name)
        .ids(id.and_then(|v| v.as_str()).map(|s| vec![s.to_string()]).unwrap_or_default())
        .score(95)
        .entries(1);
    }

    // @J04 在线仓库清单。
    if map.get("modules").map(|v| v.is_array()).unwrap_or(false)
        && map.get("format").map(|v| v.is_number()).unwrap_or(false)
    {
        let modules = map["modules"].as_array().cloned().unwrap_or_default();
        let ids = modules
            .iter()
            .filter_map(|row| row.get("id").and_then(|v| v.as_str()).map(|s| s.to_string()))
            .collect();
        return DetectResult::new(Carrier::ModuleIndex, "format 为数字且含 modules 数组")
            .name("在线仓库清单")
            .ids(ids)
            .score(90)
            .entries(modules.len());
    }

    // @J05 在线仓库配置。
    if map.get("items").map(|v| v.is_array()).unwrap_or(false)
        && !map.contains_key("sites")
        && !map.contains_key("plugins")
        && !map.contains_key("modules")
    {
        let items = map["items"].as_array().cloned().unwrap_or_default();
        let looks_repo = !items.is_empty()
            && items.iter().all(|row| {
                row.get("name").map(|v| !v.is_null()).unwrap_or(false)
                    && row.get("url").map(|v| !v.is_null()).unwrap_or(false)
            });
        if looks_repo {
            return DetectResult::new(
                Carrier::ModuleRepositories,
                "items 每项含 name + url（在线仓库配置）",
            )
            .name("在线仓库配置")
            .entries(items.len())
            .score(60);
        }
    }

    // @J06 单条模块清单：能认出来，但不是可导入载体（缺 main.js，导入端必须提示）。
    if map.get("id").map(|v| !v.is_null()).unwrap_or(false)
        && (map.contains_key("hosts")
            || map.contains_key("runtime")
            || map.contains_key("capabilities"))
    {
        return DetectResult::new(
            Carrier::ManifestOnly,
            "模块清单：需要与 main.js 一起打包成 zip 才能导入",
        )
        .name(str_or(map, "name", &str_or(map, "id", "")))
        .score(30);
    }

    // @J07 单条规则：{name,url,rule}，rule 可为对象或字符串。
    if map.contains_key("rule") && (map.contains_key("url") || map.contains_key("urls")) {
        let rule = &map["rule"];
        if rule.is_object() && xbpq_score(rule) > 0 {
            return DetectResult::new(Carrier::XbpqRule, "含 rule 对象且命中 XBPQ 特征键")
                .name(str_or(map, "name", file_name))
                .score(95)
                .ids(id_if_present(map, "url").into_iter().map(|u| xbpq_id_of(&u)).collect());
        }
        if let Some(rule_text) = rule.as_str() {
            let parsed_rule = parse_json_loose(rule_text);
            if parsed_rule.as_ref().map(xbpq_score).unwrap_or(0) > 0 {
                return DetectResult::new(
                    Carrier::XbpqRule,
                    "含 rule 字符串且解析出 XBPQ 特征键",
                )
                .name(str_or(map, "name", file_name))
                .score(95);
            }
        }
    }

    // @J08 根对象直接带 XBPQ 特征键（≥2 分）。
    let direct_score = xbpq_score(parsed);
    if direct_score >= 2 {
        return DetectResult::new(
            Carrier::XbpqRule,
            format!("根对象直接命中 XBPQ 特征键（score={direct_score}）"),
        )
        .name(str_or(map, "name", file_name))
        .score(80)
        .ids(id_if_present(map, "url").into_iter().map(|u| xbpq_id_of(&u)).collect());
    }

    // @J09 TVBox 配置：sites 元素带 api/key/type，或含 lives/spider/parses/pingtai。
    if looks_tvbox(map) {
        let entries = map["sites"].as_array().map(|a| a.len()).unwrap_or(0);
        return DetectResult::new(Carrier::Tvbox, "TVBox 配置：sites/lives/spider/parses/pingtai")
            .name(str_or(map, "name", "TVBox 配置"))
            .score(90)
            .entries(entries);
    }

    // @J10 订阅容器 / 映射写法。
    let rows = subscription_rows_of_map(map);
    if !rows.is_empty() && allow_subscription_map(map) {
        if let Some(result) = subscription_result(&rows, "订阅容器形态") {
            return result;
        }
    }

    // @J11 format 对但缺 sites。
    if map.get("format").and_then(|v| v.as_str()) == Some("duanju-custom-sources") {
        return DetectResult::new(Carrier::Unknown, "format 对但缺 sites");
    }
    // @J12 兜底。
    DetectResult::new(Carrier::Unknown, "JSON 结构不属于任何已知格式")
}

/// 订阅判定：**没有一条带地址就不算订阅**（早先只看行数，会把 Legado 书源、
/// 纯清单对象都吞成 js 订阅）。返回 `None` 表示"不是订阅"，由调用方继续往下判。
fn subscription_result(rows: &[Map<String, Value>], reason: &str) -> Option<DetectResult> {
    let urls: Vec<String> = rows
        .iter()
        .map(subscription_url_of)
        .filter(|url| !url.is_empty())
        .collect();
    if urls.is_empty() {
        return None;
    }
    let has_py = urls.iter().any(|url| ext_of(url) == "py");
    let has_js = urls.iter().any(|url| ext_of(url) == "js");
    let first_name = rows.first().map(subscription_name_of).unwrap_or_default();
    if has_py && !has_js {
        return Some(
            DetectResult::new(Carrier::PySubscription, format!("{reason}，条目指向 .py"))
                .name(first_name)
                .entries(urls.len())
                .score(85),
        );
    }
    if has_js {
        return Some(
            DetectResult::new(Carrier::JsSubscription, format!("{reason}，条目指向 .js"))
                .name(first_name)
                .entries(urls.len())
                .score(85),
        );
    }
    // 条目没有扩展名：默认按 JS 订阅处理（脚本体再逐个洗一遍判定）。
    Some(
        DetectResult::new(
            Carrier::JsSubscription,
            format!("{reason}，条目类型待拉取后确定"),
        )
        .name(first_name)
        .entries(urls.len())
        .score(70),
    )
}

fn xbpq_score(node: &Value) -> i32 {
    let Some(map) = node.as_object() else {
        return 0;
    };
    if XBPQ_VETO_KEYS.iter().any(|key| map.contains_key(*key)) {
        return 0;
    }
    let mut score = 0;
    for key in map.keys() {
        if XBPQ_STRONG_KEYS.contains(&key.as_str()) {
            score += 2;
        }
        if XBPQ_WEAK_KEYS.contains(&key.as_str()) {
            score += 1;
        }
    }
    score
}

/// 与 guoappxp `customMaccmsID` 同算法，只换前缀：`sha256(lower(trimSlash(base)))[0..8]`。
pub fn xbpq_id_of(base: &str) -> String {
    let normalized = base.trim().trim_end_matches('/').to_lowercase();
    let digest = Sha256::digest(normalized.as_bytes());
    format!("xbpq:{}", &hex::encode(digest)[..16])
}

fn xbpq_ids_of(sites: &[Value]) -> Vec<String> {
    let mut ids = Vec::new();
    for row in sites {
        let url = row
            .get("url")
            .or_else(|| row.get("base"))
            .and_then(|v| v.as_str())
            .unwrap_or("");
        if !url.is_empty() {
            ids.push(xbpq_id_of(url));
        }
    }
    ids
}

/// 批量合集里的一条站点，已规整成「单条规则」形态。
pub struct XbpqSite {
    /// 显示名（取不到就退站点根）。
    pub name: String,
    /// 站点根，取不到时从规则里的 `主页url` 反推。
    pub base: String,
    /// 规则本体 JSON 文本（对象或字符串两种历史写法都归一成对象）。
    /// **可以合法为空**：`type:"json"` 的苹果 CMS 采集接口没有 XBPQ 规则，
    /// 站点本身就是 `…/api.php/provide/vod/…` 采集端点，导入端要走
    /// `maccms_sites` 而不是侧车规则。
    pub rule: String,
}

/// 判断站点根是不是苹果 CMS 采集端点（`…/api.php/provide/vod/…` 形态）。
/// 加速前缀拼接形态（`https://加速域名/https://真实站/api.php/provide/vod/at/xml`）
/// 也算——`Url::parse` 后整段都在 path 里，字符串判断同样命中。
pub fn is_collect_endpoint(base: &str) -> bool {
    let lower = base.to_lowercase();
    lower.contains("/api.php") || lower.contains("/provide/vod")
}

/// 从规则文本里抓站点根（`主页url`/`首页url`/`分类url`… 取第一个像 URL 的）。
///
/// `compat/sidecar.rs` 里有一份同样语义的 `rule_base`，但那是执行层模块（会
/// 拉进程、起 HTTP 客户端），纯判定区不能依赖它，否则 `detect` 被单独测试时
/// 会连带整个执行层一起编译。
fn rule_site_base(rule: &str) -> String {
    let Ok(value) = serde_json::from_str::<Value>(rule.trim()) else {
        return String::new();
    };
    let mut objects: Vec<&Value> = Vec::new();
    match &value {
        Value::Object(_) => objects.push(&value),
        Value::Array(items) => objects.extend(items.iter().filter(|v| v.is_object())),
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

/// 取 XBPQ 批量合集（`format=duanju-custom-sources` + `sites`）里的站点。
///
/// 判定仍然只在 `classify_json` 的 `@J01`；这里只做「拆条」，供导入端把
/// 一个合集展开成 N 个独立源。**必须先拆再喂侧车**：侧车 `addCustomSource`
/// 只吃单条规则，整份合集塞进去会报「规则 JSON 无法识别：需包含「主页url」等字段」，
/// 于是合集里 36 个站一个都进不来。
///
/// 两跳分流（这是 `jgcj/hongguo.json` 那种合集能导入的唯一前提）：
///   * 有 `rule` → XBPQ 规则源，走侧车；
///   * `rule` 为空且 `url` 是 `…/api.php/provide/vod/…` → 苹果 CMS 采集站，
///     走 `maccms_sites`。68 条全是这种空 rule 采集接口，早先按「规则为空就丢」
///     处理，结果整份合集只报「合集里没有可展开的站点」。
///
/// id 复用 `xbpq_id_of(base)`，和侧车自己算的 `custom:<sha16>` 同源，
/// 重复导入同一条站点会覆盖而不是堆出两份。
pub fn xbpq_sites(text: &str) -> Option<Vec<XbpqSite>> {
    let parsed = parse_json_loose(text)?;
    let map = parsed.as_object()?;
    if map.get("format").and_then(|v| v.as_str()) != Some("duanju-custom-sources") {
        return None;
    }
    let sites = map.get("sites")?.as_array()?;
    let mut out: Vec<XbpqSite> = Vec::new();
    for row in sites {
        let Some(obj) = row.as_object() else {
            continue;
        };
        // `rule` 允许是对象、JSON 字符串，也允许缺失/空串（采集接口形态）。
        let rule_text = match obj.get("rule") {
            Some(Value::Object(_)) => serde_json::to_string(obj.get("rule")?).ok()?,
            Some(Value::String(raw)) => raw.trim().to_string(),
            _ => String::new(),
        };
        let declared = obj
            .get("url")
            .or_else(|| obj.get("base"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_string();
        // 合集里有的条目只给了规则、没给站点根：从规则里反推，否则这条没法请求。
        let base = if declared.is_empty() {
            rule_site_base(&rule_text)
        } else {
            declared
        };
        if base.is_empty() {
            continue;
        }
        // 没规则的必须是采集端点，否则是一条「既没规则也没站点」的空壳，落了也没用。
        if rule_text.is_empty() && !is_collect_endpoint(&base) {
            continue;
        }
        let name = obj
            .get("name")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| base.clone());
        out.push(XbpqSite { name, base, rule: rule_text });
    }
    if out.is_empty() {
        None
    } else {
        Some(out)
    }
}

// ---------------------------------------------------------------- 代码分支

fn classify_code(text: &str, file_name: &str) -> Option<DetectResult> {
    let lower = text.to_lowercase();
    let looks_py = lower.contains("class spider")
        || (lower.contains("def categorycontent(") && lower.contains("def detailcontent("));
    if looks_py {
        // @C01
        return Some(
            DetectResult::new(
                Carrier::PyScript,
                "含 class Spider / categoryContent + detailContent",
            )
            .name(file_name)
            .score(88),
        );
    }
    let has_spider = lower.contains("var spider")
        || SPIDER_ASSIGN.is_match(text)
        || lower.contains("spider.home")
        || lower.contains("spider.category");
    let has_meta = META_LITERAL.is_match(text);
    if has_spider && has_meta {
        // @C02
        return Some(
            DetectResult::new(Carrier::JsScript, "含 spider 定义与 meta 字面量")
                .name(js_meta_name(text))
                .score(88),
        );
    }
    if lower.contains("module.exports") || (lower.contains("exports.") && lower.contains("host.")) {
        // @C03
        return Some(DetectResult::new(
            Carrier::ModuleScript,
            "含 module.exports（模块入口脚本，需与 manifest.json 一起打包）",
        )
        .name(file_name));
    }
    if has_spider {
        // @C04
        return Some(
            DetectResult::new(Carrier::JsScript, "含 spider 定义（缺 meta，导入时补文件名兜底）")
                .name(file_name),
        );
    }
    None
}

fn classify_plain_lines(text: &str) -> DetectResult {
    let lines: Vec<&str> = text
        .split('\n')
        .map(|line| line.trim())
        .filter(|line| !line.is_empty() && !line.starts_with('#') && !line.starts_with("//"))
        .collect();
    if lines.is_empty() {
        // @P01
        return DetectResult::new(Carrier::Unknown, "没有有效行");
    }
    let mut named = 0;
    let mut bare = 0;
    for line in &lines {
        if looks_like_site_address(line) {
            bare += 1;
            continue;
        }
        let parts: Vec<&str> = line
            .split(|c: char| c == ',' || c == '，' || c.is_whitespace())
            .collect();
        if parts.len() >= 2 && looks_like_site_address(parts[parts.len() - 1]) {
            named += 1;
        }
    }
    if named > 0 {
        // @P02
        return DetectResult::new(
            Carrier::XbpqList,
            format!("文本清单：{named} 行「名称,网址」"),
        )
        .entries(named + bare)
        .score(50);
    }
    if bare > 0 {
        // @P03
        let any_script = lines
            .iter()
            .any(|line| ext_of(line) == "js" || ext_of(line) == "py");
        let carrier = if any_script {
            Carrier::UrlList
        } else {
            Carrier::XbpqList
        };
        return DetectResult::new(carrier, format!("文本清单：{bare} 行地址"))
            .entries(bare)
            .score(40);
    }
    // @P04
    DetectResult::new(Carrier::Unknown, "文本里没有可识别的地址")
}

// ---------------------------------------------------------------- 工具

fn looks_like_site_address(candidate: &str) -> bool {
    let value = candidate.trim();
    if value.is_empty() || value.contains(' ') || value.contains('\t') {
        return false;
    }
    value.starts_with("http://") || value.starts_with("https://") || value.starts_with("www.")
}

fn ext_of(url: &str) -> String {
    let clean = url.split('#').next().unwrap_or(url);
    let clean = clean.split('?').next().unwrap_or(clean);
    match clean.rfind('.') {
        Some(dot) => clean[dot + 1..]
            .to_lowercase()
            .replace('"', "")
            .replace('\\', ""),
        None => String::new(),
    }
}

fn subscription_url_of(row: &Map<String, Value>) -> String {
    for key in SUBSCRIPTION_URL_KEYS {
        if let Some(value) = row.get(*key).and_then(|v| v.as_str()) {
            let trimmed = value.trim();
            if !trimmed.is_empty() {
                return trimmed.to_string();
            }
        }
    }
    String::new()
}

fn subscription_name_of(row: &Map<String, Value>) -> String {
    for key in SUBSCRIPTION_NAME_KEYS {
        if let Some(value) = row.get(*key).and_then(|v| v.as_str()) {
            let trimmed = value.trim();
            if !trimmed.is_empty() {
                return trimmed.to_string();
            }
        }
    }
    String::new()
}

/// Legado 书源：单条对象或数组元素里出现这些键，一律归小说模块。
///
/// 这条规则是移植时补的：书源数组的元素本身就是对象，早先会被
/// `subscription_rows_of_*` 收成「订阅行」，再被兜底判成 js 订阅。
fn looks_legado(node: &Value) -> bool {
    if let Some(items) = node.as_array() {
        return items.iter().any(|row| is_legado_row(row));
    }
    is_legado_row(node)
}

fn is_legado_row(row: &Value) -> bool {
    row.get("bookSourceUrl").is_some() || row.get("ruleSearch").is_some()
}

/// iDuanJu 插件包的真实形态：JSON 文本 `{manifest:{…},files:{…}}`，
/// 或裸清单（`schema` 以 `idj` 开头）+ 入口脚本。
///
/// 注意：zip 里带 `idj` 字段的清单走 `detect_bytes` 的 `@Z02`，
/// 两条路都是 `idjPlugin`，但入口不同，别合并。
fn looks_idj_plugin_json(map: &Map<String, Value>) -> bool {
    if map.get("manifest").map(|v| v.is_object()).unwrap_or(false)
        && map.get("files").map(|v| v.is_object()).unwrap_or(false)
    {
        return true;
    }
    map.get("schema")
        .and_then(|v| v.as_str())
        .map(|schema| schema.to_lowercase().starts_with("idj"))
        .unwrap_or(false)
}

/// TVBox 配置：`sites` 元素带 api/key/type，或直接有 lives/spider/parses/pingtai。
///
/// 与 `xbpqBatch` 的区分点：小果合集必有 `format: "duanju-custom-sources"`，
/// 而 TVBox 的 sites 元素是 `api`/`key`/`type`，不是 `rule`。
fn looks_tvbox(map: &Map<String, Value>) -> bool {
    if map.get("format").and_then(|v| v.as_str()) == Some("duanju-custom-sources") {
        return false;
    }
    if let Some(sites) = map.get("sites").and_then(|v| v.as_array()) {
        if sites.iter().any(|row| {
            row.get("api").is_some() || row.get("key").is_some() || row.get("type").is_some()
        }) {
            return true;
        }
    }
    ["lives", "spider", "parses", "pingtai"]
        .iter()
        .any(|key| map.contains_key(*key))
}

/// 映射写法订阅的保护：根对象像「已知格式」时不许被当成 {源名: 地址} 映射。
///
/// 真实踩过的坑：`{"主页url":"https://a/"}` 只有一个站点地址值的对象，
/// 早先会被误判成映射订阅，导致残缺的 XBPQ 规则被当成 js 订阅装进去。
fn allow_subscription_map(map: &Map<String, Value>) -> bool {
    let keys: Vec<&str> = map.keys().map(|k| k.as_str()).collect();
    if keys.iter().any(|key| XBPQ_VETO_KEYS.contains(key)) {
        return false;
    }
    let has_container = keys
        .iter()
        .any(|key| SUBSCRIPTION_CONTAINER_KEYS.contains(key));
    if keys
        .iter()
        .any(|key| XBPQ_STRONG_KEYS.contains(key) || XBPQ_WEAK_KEYS.contains(key))
        && !has_container
    {
        return false;
    }
    const KNOWN: &[&str] = &[
        "id", "name", "version", "api", "runtime", "hosts", "capabilities", "format", "modules",
        "items", "plugins", "cms", "sites", "type", "manifest", "files", "schema", "lives",
        "spider", "parses", "pingtai",
    ];
    if keys.iter().any(|key| KNOWN.contains(key)) && !has_container {
        return false;
    }
    true
}

fn subscription_rows_of_array(items: &[Value]) -> Vec<Map<String, Value>> {
    let mut rows = Vec::new();
    for item in items {
        if let Some(map) = item.as_object() {
            rows.push(map.clone());
        } else if let Some(text) = item.as_str() {
            if looks_like_site_address(text) {
                let mut row = Map::new();
                row.insert("url".to_string(), Value::String(text.to_string()));
                rows.push(row);
            }
        }
    }
    rows
}

fn subscription_rows_of_map(root: &Map<String, Value>) -> Vec<Map<String, Value>> {
    for key in SUBSCRIPTION_CONTAINER_KEYS {
        if let Some(list) = root.get(*key).and_then(|v| v.as_array()) {
            if !list.is_empty() {
                let usable = list
                    .iter()
                    .filter(|row| {
                        row.as_object()
                            .map(|m| !subscription_url_of(m).is_empty())
                            .unwrap_or(false)
                    })
                    .count();
                if usable > 0 {
                    return subscription_rows_of_array(list);
                }
            }
        }
    }
    if !subscription_url_of(root).is_empty() {
        return vec![root.clone()];
    }
    // 映射写法：{"源名": "https://…"}
    let mut mapped = Vec::new();
    for (key, value) in root {
        if let Some(text) = value.as_str() {
            if looks_like_site_address(text) {
                let mut row = Map::new();
                row.insert("name".to_string(), Value::String(key.clone()));
                row.insert("url".to_string(), Value::String(text.to_string()));
                mapped.push(row);
            }
        }
    }
    mapped
}

/// 按 Dart `'${value}'` 的语义把 JSON 值转成字符串（对象/数组走紧凑 JSON）。
fn json_text(value: &Value) -> String {
    match value {
        Value::String(text) => text.clone(),
        Value::Null => String::new(),
        other => other.to_string(),
    }
}

fn str_or(map: &Map<String, Value>, key: &str, fallback: &str) -> String {
    match map.get(key) {
        Some(value) if !value.is_null() => json_text(value),
        _ => fallback.to_string(),
    }
}

fn id_if_present(map: &Map<String, Value>, key: &str) -> Vec<String> {
    match map.get(key) {
        Some(value) if !value.is_null() => vec![json_text(value)],
        _ => Vec::new(),
    }
}

// ---------------------------------------------------------------- JSON 解析

/// 宽松解析：先严格解，失败再修反斜杠路径重解。
///
/// 等价于 Dart `_parseJsonLoose` + `_repairBackslashPaths`：字符串字面量里
/// `\X`（X 不是合法的 JSON 转义）补成 `\\X`。Windows 路径形态的规则全靠它。
fn parse_json_loose(text: &str) -> Option<Value> {
    if let Ok(value) = serde_json::from_str::<Value>(text) {
        return Some(value);
    }
    let repaired = repair_backslash_paths(text);
    if repaired == text {
        return None;
    }
    serde_json::from_str::<Value>(&repaired).ok()
}

/// 取订阅 JSON 的 `(名称, 地址)` 条目，供导入端展开。
///
/// 判定仍然只由 `detect` 负责：这里复用同一套行提取，绝不另写一套解析，
/// 免得「判成 js 订阅、导入时却读不出条目」。取不到条目就返回 `None`。
pub fn subscription_entries(text: &str) -> Option<Vec<(String, String)>> {
    let parsed = parse_json_loose(text)?;
    if looks_legado(&parsed) {
        return None;
    }
    let rows = if let Some(items) = parsed.as_array() {
        subscription_rows_of_array(items)
    } else {
        let map = parsed.as_object()?;
        // iDuanJu 既有订阅（plugins/cms）走插件安装，不在这里展开。
        if map.contains_key("plugins") || map.contains_key("cms") {
            return None;
        }
        let rows = subscription_rows_of_map(map);
        if rows.len() == 1 && subscription_url_of(&rows[0]).is_empty() {
            return None;
        }
        rows
    };
    let mut out: Vec<(String, String)> = Vec::new();
    for row in &rows {
        let url = subscription_url_of(row);
        if url.is_empty() {
            continue;
        }
        out.push((subscription_name_of(row), url));
    }
    if out.is_empty() {
        None
    } else {
        Some(out)
    }
}

fn repair_backslash_paths(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 16);
    let mut chars = text.chars().peekable();
    let mut in_string = false;
    let mut escaped = false;
    while let Some(ch) = chars.next() {
        if !in_string {
            if ch == '"' {
                in_string = true;
            }
            out.push(ch);
            continue;
        }
        if escaped {
            escaped = false;
            // 上一个字符是反斜杠：判断这个是不是合法转义。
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

static HGX_ID: Lazy<Regex> =
    Lazy::new(|| Regex::new(r"^[a-z0-9][a-z0-9._-]{1,95}$").unwrap());

static BARE_SHARE: Lazy<Regex> =
    Lazy::new(|| Regex::new(r"^[A-Za-z0-9+/\-_=\s]+$").unwrap());

static SPIDER_ASSIGN: Lazy<Regex> = Lazy::new(|| Regex::new(r"\bspider\s*=\s*\{").unwrap());
static META_LITERAL: Lazy<Regex> = Lazy::new(|| Regex::new(r"\bvar\s+meta\b|\bmeta\s*=\s*\{").unwrap());
static META_NAME: Lazy<Regex> =
    Lazy::new(|| Regex::new(r#"\bname\s*:\s*["']([^"']+)["']"#).unwrap());

fn js_meta_name(text: &str) -> String {
    META_NAME
        .captures(text)
        .and_then(|caps| caps.get(1).map(|m| m.as_str().to_string()))
        .unwrap_or_default()
}

// ---------------------------------------------------------------- 对拍

/// golden 对拍：`cargo test -p idj_core --lib compat` 必须全绿。
///
/// 断言七个字段全等（含 `reason` 文案）——文案不一致会让统一入口在四个端
/// 给出不同提示，那属于缺陷，不是"无所谓的差异"。
#[cfg(test)]
mod tests {
    use super::*;

    fn fixtures_dir() -> std::path::PathBuf {
        std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../docs/guoapp-compat/fixtures")
    }

    #[test]
    fn golden_cases_match_dart_reference() {
        let dir = fixtures_dir();
        let golden_path = dir.join("detect_golden.json");
        let raw = std::fs::read_to_string(&golden_path)
            .unwrap_or_else(|e| panic!("读不到 {}：{e}", golden_path.display()));
        let golden: Value = serde_json::from_str(&raw).expect("golden 不是合法 JSON");
        let cases = golden["cases"].as_array().expect("golden.cases 不是数组");
        assert!(!cases.is_empty(), "golden 用例为空");

        let mut failures = Vec::new();
        let mut checks = 0;

        for case in cases {
            let id = case["id"].as_str().unwrap_or("<无 id>");
            let input = &case["input"];
            let file_name = input["fileName"].as_str().unwrap_or("");
            let result = match input["kind"].as_str() {
                Some("text") => detect_text(input["text"].as_str().unwrap_or(""), file_name),
                Some("file") => {
                    let path = dir.join(input["path"].as_str().unwrap_or(""));
                    let bytes = std::fs::read(&path)
                        .unwrap_or_else(|e| panic!("读不到 {}：{e}", path.display()));
                    if zip::is_zip(&bytes) {
                        detect_bytes(&bytes, file_name)
                    } else {
                        detect_text(&String::from_utf8_lossy(&bytes), file_name)
                    }
                }
                other => panic!("{id}: 未知输入类型 {other:?}"),
            };
            let expect = &case["expect"];
            let mut compare = |field: &str, actual: String, expected: String| {
                checks += 1;
                if actual != expected {
                    failures.push(format!("{id} · {field}: 实际 {actual:?}，期望 {expected:?}"));
                }
            };
            compare(
                "carrier",
                result.carrier.code().to_string(),
                expect["carrier"].as_str().unwrap_or("").to_string(),
            );
            compare(
                "kind",
                result.kind().code().to_string(),
                expect["kind"].as_str().unwrap_or("").to_string(),
            );
            compare(
                "name",
                result.name.clone(),
                expect["name"].as_str().unwrap_or("").to_string(),
            );
            compare(
                "ids",
                result.source_ids.join(","),
                expect["ids"]
                    .as_array()
                    .map(|list| {
                        list.iter()
                            .filter_map(|v| v.as_str())
                            .collect::<Vec<_>>()
                            .join(",")
                    })
                    .unwrap_or_default(),
            );
            compare(
                "entries",
                result.entries.to_string(),
                expect["entries"].as_u64().unwrap_or(0).to_string(),
            );
            compare(
                "score",
                result.score.to_string(),
                expect["score"].as_i64().unwrap_or(0).to_string(),
            );
            compare(
                "reason",
                result.reason.clone(),
                expect["reason"].as_str().unwrap_or("").to_string(),
            );
        }

        if !failures.is_empty() {
            panic!(
                "{} / {} 项不一致：\n{}",
                failures.len(),
                checks,
                failures.join("\n")
            );
        }
        println!("compat golden：{checks} 项断言全绿（{} 条用例）", cases.len());
    }

    /// `jgcj/hongguo.json` 的真实形态：68 条 `type:"json"` 苹果 CMS 采集接口，
    /// `rule` 全为空串、`url` 全是「加速前缀 + 真实地址」拼接。
    ///
    /// 早先按「规则为空就丢弃」处理，`xbpq_sites` 返回 `None`，
    /// 界面只报「合集里没有可展开的站点」——68 个站一个都进不来。
    #[test]
    fn collect_endpoint_rows_survive_empty_rule() {
        let text = r#"{
          "format": "duanju-custom-sources",
          "version": 1,
          "count": 3,
          "sites": [
            {"name":"茅台资源站采集接口","url":"https://cfkua.wokaotianshi.eu.org/https://caiji.maotaizy.cc/api.php/provide/vod/at/xml","rule":"","type":"json"},
            {"name":"如意资源网采集接口","url":"https://cj.rycjapi.com/api.php/provide/vod/","rule":"","type":"json"},
            {"name":"空壳站","url":"https://empty.example.com","rule":"","type":"json"}
          ]
        }"#;
        let sites = super::xbpq_sites(text).expect("合集要能拆出站点");
        assert_eq!(sites.len(), 2, "空 rule 且不是采集端点的「空壳站」要丢掉");
        assert!(sites[0].rule.is_empty(), "采集接口条目的规则本来就是空的");
        assert_eq!(sites[0].name, "茅台资源站采集接口");
        // 加速拼接形态必须整体保留：只取 `scheme://host` 会丢到真实站点的路径。
        assert!(
            sites[0].base.contains("/api.php/provide/vod/at/xml"),
            "拼接形态要整段保留，不能只留加速域名：{}",
            sites[0].base
        );
        assert!(super::is_collect_endpoint(&sites[0].base));
        assert!(super::is_collect_endpoint(&sites[1].base));
        assert!(!super::is_collect_endpoint("https://t.8090kaifu.com"));
    }

    /// 带规则的合集不能因为新分流被误判成采集站。
    #[test]
    fn rule_rows_stay_xbpq() {
        let text = r#"{
          "format": "duanju-custom-sources",
          "sites": [
            {"name":"t8090","url":"https://t.8090kaifu.com","rule":{"主页url":"https://t.8090kaifu.com","分类":"短剧$30"}}
          ]
        }"#;
        let sites = super::xbpq_sites(text).expect("带规则的合集要能拆");
        assert_eq!(sites.len(), 1);
        assert!(!sites[0].rule.is_empty(), "规则条目要保留规则本体");
        assert!(super::xbpq_id_of("https://t.8090kaifu.com").ends_with("733ebd9d1e415937"));
    }
}
