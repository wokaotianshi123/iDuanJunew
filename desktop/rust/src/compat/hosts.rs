//! 兼容源域名白名单提取。
//!
//! 兼容源（小果模块 / TVBox py / CatPaw js / XBPQ 规则）自带站点地址，
//! 但它不是以 manifest 形式声明的：地址散落在脚本字面量里，很多还是拼出来的
//! （`"api5-normal-%s.fqnovel.com" % shard`）。原生 idj1 插件必须把域名写进
//! `manifest.permissions.http`，否则宿主的 SSRF 白名单会拦掉每一次请求，
//! 错误长这样：
//!
//! ```text
//! [UNAUTH_DOMAIN:vpid:api5-normal-sinfonlineb.fqnovel.com] 域名未在 permissions.http 中声明
//! ```
//!
//! 症状非常有迷惑性：**分类能出、列表和播放全空**。原因是分类常常是源里写死的
//! 静态数组（本地算出来，不联网），而列表/详情/取流每一步都要回源。用户看到的
//! 就是「只显示分类」。
//!
//! 这里做两件事：
//! 1. 从脚本文本里捞出所有 `http(s)://host` 与引号包裹的裸域名；
//! 2. 每个 host 同时登记「精确域名」和「其可注册域的 `*.` 通配」。
//!
//! 第 2 步是必须的：CDN 分片是运行时拼的（`api5-normal-lf` / `-lq` / `-sinfonlinea`
//! 三个都在同一个源里出现），只登记脚本里出现过的那一个，换台机器就会换分片，
//! 播放立刻又变成 403。通配到可注册域既覆盖分片，也不会越界到别人的站点。

use std::path::Path;

/// 需要按三级取根的二级后缀（`a.com.cn` 的可注册域是 `a.com.cn`，不是 `com.cn`）。
const TWO_PART_TLDS: &[&str] = &[
    "com.cn", "net.cn", "org.cn", "gov.cn", "edu.cn", "co.jp", "ne.jp", "or.jp", "co.kr", "or.kr",
    "co.uk", "org.uk", "com.hk", "com.tw", "org.tw", "idv.tw", "com.au", "net.au", "com.sg",
    "com.my",
];

/// 取可注册域（eTLD+1）。`a.b.example.com` → `example.com`，
/// `x.foo.com.cn` → `foo.com.cn`。单段或非法输入回 None。
pub fn registrable_root(host: &str) -> Option<String> {
    let host = host.trim().trim_matches('.').to_ascii_lowercase();
    let parts: Vec<&str> = host.split('.').filter(|p| !p.is_empty()).collect();
    if parts.len() < 2 {
        return None;
    }
    let last2 = format!("{}.{}", parts[parts.len() - 2], parts[parts.len() - 1]);
    if TWO_PART_TLDS.contains(&last2.as_str()) {
        if parts.len() < 3 {
            return None;
        }
        return Some(format!("{}.{}", parts[parts.len() - 3], last2));
    }
    // 顶级域必须是纯字母，否则是 `192.168.1.1` 这类 IP，或者 `%s.foo` 拼串残片。
    if !parts[parts.len() - 1].chars().all(|c| c.is_ascii_alphabetic()) {
        return None;
    }
    Some(last2)
}

/// 常见顶级域。裸字符串候选（不带 scheme）必须落在这些后缀上才认。
///
/// 这一步是必须的：py 源里全是 `requests.session`、`com.phoenix.read`、
/// `os2.0`、`3.7.2.cn`、`v04.06.04-ml-android` 这类 Java 包名 / 版本号 /
/// User-Agent 片段，形状和域名一模一样。不卡 TLD 就会把它们全注册成
/// 白名单规则，既没用又把 UI 的域名列表搞脏。
const KNOWN_TLDS: &[&str] = &[
    "com", "net", "org", "cn", "io", "co", "me", "tv", "cc", "xyz", "top", "vip", "club", "site",
    "online", "info", "biz", "app", "dev", "pro", "link", "live", "fun", "shop", "store", "tech",
    "space", "website", "host", "cloud", "wang", "ren", "ink", "ltd", "group", "work", "art",
    "design", "studio", "media", "news", "blog", "wiki", "zone", "world", "life", "today", "email",
    "hk", "tw", "mo", "jp", "kr", "sg", "my", "th", "vn", "ph", "id", "in", "pk", "bd", "lk",
    "uk", "de", "fr", "it", "es", "nl", "be", "ch", "at", "se", "no", "dk", "fi", "pl", "cz",
    "ru", "ua", "tr", "il", "ae", "sa", "eg", "za", "ng", "ke", "br", "ar", "cl", "mx", "pe",
    "ca", "us", "au", "nz", "to", "ws", "fm", "am", "gg", "sh", "ac", "ly", "gl", "is", "ie",
    "pt", "gr", "ro", "hu", "bg", "hr", "sk", "si", "lt", "lv", "ee", "by", "kz", "uz", "np",
    "mm", "kh", "la", "mn", "kz", "su", "eu", "ai", "one", "page", "run", "best", "plus",
];

fn known_tld(host: &str) -> bool {
    let last = host.rsplit('.').next().unwrap_or("");
    KNOWN_TLDS.contains(&last)
}

/// 单个 host 是否值得登记：必须是公网域名，不能是 IP / localhost / 内网。
fn worth_declaring(host: &str) -> bool {
    let h = host.trim().trim_matches('.').to_ascii_lowercase();
    if h.len() < 4 || h.len() > 253 || !h.contains('.') {
        return false;
    }
    // 裸 IP、私网、本机一律不登记（宿主本来也会拦，登记了只是噪声）。
    if crate::security::is_blocked_private_host(&h) {
        return false;
    }
    if h.parse::<std::net::IpAddr>().is_ok() {
        return false;
    }
    if h == "example.com" {
        return false;
    }
    // 只允许 host 合法字符，防止把 `foo/bar?x=1` 之类残片当域名。
    if !h
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'.')
    {
        return false;
    }
    // 每个 label 不能是纯数字（`3.7.2.cn`、`os2.0`、`6.18.0` 是版本号）。
    let labels: Vec<&str> = h.split('.').filter(|s| !s.is_empty()).collect();
    if labels.len() < 2
        || labels
            .iter()
            .any(|l| l.chars().all(|c| c.is_ascii_digit()))
    {
        return false;
    }
    if !known_tld(&h) {
        return false;
    }
    true
}

/// 从一段脚本文本里捞域名。返回精确 host（保序去重，不含通配）。
pub fn hosts_in_text(text: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut push = |h: &str| {
        let h = h.trim().trim_matches('.').to_ascii_lowercase();
        if worth_declaring(&h) && !out.iter().any(|x| x == &h) {
            out.push(h);
        }
    };

    // 1) 带 scheme 的 URL —— 覆盖面最广（py 的 SITE / js 的接口地址都是这种）。
    let mut rest = text;
    while let Some(idx) = rest.find("://") {
        let after = &rest[idx + 3..];
        let scheme_head = &rest[..idx];
        let is_http = scheme_head.ends_with("http") || scheme_head.ends_with("https");
        let end = after
            .find(|c: char| !(c.is_ascii_alphanumeric() || c == '.' || c == '-' || c == '_'))
            .unwrap_or(after.len());
        if is_http {
            push(&after[..end]);
        }
        rest = &after[end..];
    }

    // 2) 引号包裹的裸域名 —— 拼接场景（`host = "novel.snssdk.com"`）。
    for quote in ['"', '\''] {
        let mut rest = text;
        while let Some(i) = rest.find(quote) {
            let after = &rest[i + 1..];
            let Some(end) = after.find(quote) else { break };
            let candidate = &after[..end];
            if candidate.len() <= 253
                && candidate.contains('.')
                && !candidate.contains('/')
                && !candidate.contains(' ')
                && !candidate.contains('$')
                && !candidate.contains('%')
                && !candidate.contains('{')
                && !candidate.contains('\\')
                && candidate.chars().filter(|c| *c == '.').count() >= 1
            {
                push(candidate);
            }
            rest = &after[end + 1..];
        }
    }
    out
}

/// 把精确 host 列表扩成最终要写进 `permissions.http` 的规则列表：
/// 每个 host 一条精确规则 + 一条可注册域通配。
pub fn expand_to_rules(exact: &[String]) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut add = |s: String| {
        if !out.iter().any(|x| x == &s) {
            out.push(s);
        }
    };
    for h in exact {
        if !worth_declaring(h) {
            continue;
        }
        if let Some(root) = registrable_root(h) {
            add(format!("*.{}", root));
        }
        add(h.clone());
    }
    out
}

/// 读一个兼容源目录下的所有文本文件，合并出域名规则。
///
/// `files` 是相对 `files_dir` 的路径清单（兼容源落库时的 `meta.files`）。
/// 单个文件超过 8 MB 跳过：那是二进制资源，扫也扫不出域名。
pub fn hosts_from_files(files_dir: &Path, files: &[String]) -> Vec<String> {
    const MAX_TEXT: u64 = 8 * 1024 * 1024;
    let mut exact: Vec<String> = Vec::new();
    for rel in files {
        let clean = rel.trim_start_matches('/');
        if clean.is_empty() || clean.contains("..") {
            continue;
        }
        let path = files_dir.join(clean);
        let Ok(meta) = std::fs::metadata(&path) else {
            continue;
        };
        if !meta.is_file() || meta.len() > MAX_TEXT {
            continue;
        }
        let Ok(bytes) = std::fs::read(&path) else {
            continue;
        };
        // 兼容源脚本是文本；含 NUL 的直接跳过，别把 zip/图片当字符串扫。
        if bytes.contains(&0) {
            continue;
        }
        let text = String::from_utf8_lossy(&bytes);
        for h in hosts_in_text(&text) {
            if !exact.iter().any(|x| x == &h) {
                exact.push(h);
            }
        }
    }
    expand_to_rules(&exact)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn registrable_root_handles_shards_and_two_part_tlds() {
        assert_eq!(
            registrable_root("api5-normal-sinfonlineb.fqnovel.com").as_deref(),
            Some("fqnovel.com")
        );
        assert_eq!(registrable_root("novel.snssdk.com").as_deref(), Some("snssdk.com"));
        assert_eq!(registrable_root("hongguoduanju.com").as_deref(), Some("hongguoduanju.com"));
        assert_eq!(registrable_root("x.foo.com.cn").as_deref(), Some("foo.com.cn"));
        assert_eq!(
            registrable_root("v14.yaaabc.com").as_deref(),
            Some("yaaabc.com")
        );
        assert_eq!(registrable_root("localhost"), None);
        assert_eq!(registrable_root("192.168.1.1"), None);
        assert_eq!(registrable_root("api5-normal-"), None);
    }

    #[test]
    fn hosts_in_text_extracts_urls_quoted_hosts_and_skips_private() {
        let src = r#"
            SITE = "https://hongguoduanju.com"
            API = "https://api5-normal-%s.fqnovel.com/novel/%s"
            HOST = "novel.snssdk.com"
            LOCAL = "http://127.0.0.1:8405/stream/x.mp4"
            OTHER = "https://log.snssdk.com/service/2/device_register/"
            BOGUS = "http://example.com/"
        "#;
        let got = hosts_in_text(src);
        assert!(got.iter().any(|h| h == "hongguoduanju.com"), "{:?}", got);
        assert!(got.iter().any(|h| h == "novel.snssdk.com"), "{:?}", got);
        assert!(got.iter().any(|h| h == "log.snssdk.com"), "{:?}", got);
        // 模板占位符把 host 截在 `api5-normal-`，不是合法域名，靠通配兜住兄弟分片。
        assert!(!got.iter().any(|h| h == "127.0.0.1"), "{:?}", got);
        assert!(!got.iter().any(|h| h == "example.com"), "{:?}", got);
    }

    #[test]
    fn hosts_in_text_rejects_package_names_and_versions() {
        // py 源里这些串到处都是，形状和域名一样：Java 包名、SDK 版本、UA 片段。
        // 不卡 TLD 和「numeric label」就会把它们全写进 permissions.http。
        let src = r#"
            import requests
            PKG = "com.phoenix.read"
            SDK = "6.18.0"
            OS = "os2.0"
            BUILD = "bp2a.250605.031.a3"
            PY = "3.7.2.cn"
            VER = "v04.06.04-ml-android"
            REAL = "https://api5-normal-lf.fqnovel.com/novel/proxy"
        "#;
        let got = hosts_in_text(src);
        for junk in [
            "com.phoenix.read",
            "6.18.0",
            "os2.0",
            "bp2a.250605.031.a3",
            "3.7.2.cn",
            "v04.06.04-ml-android",
            "requests.session",
        ] {
            assert!(!got.iter().any(|h| h == junk), "把非域名当成域名了：{} in {:?}", junk, got);
        }
        assert!(got.iter().any(|h| h == "api5-normal-lf.fqnovel.com"), "{:?}", got);
    }

    #[test]
    fn expand_to_rules_covers_shards_without_crossing_registrable_domain() {
        let rules = expand_to_rules(&[
            "api5-normal-lf.fqnovel.com".to_string(),
            "novel.snssdk.com".to_string(),
        ]);
        assert!(rules.iter().any(|r| r == "*.fqnovel.com"));
        assert!(rules.iter().any(|r| r == "api5-normal-lf.fqnovel.com"));
        assert!(rules.iter().any(|r| r == "*.snssdk.com"));
        // 兄弟分片必须被通配命中，否则换台机器取流就 403。
        let policy = crate::security::DomainPolicy::new(&rules);
        assert!(policy.allows_host("api5-normal-lq.fqnovel.com"));
        assert!(policy.allows_host("api5-normal-sinfonlinea.fqnovel.com"));
        assert!(policy.allows_host("reading.snssdk.com"));
        // 但不能越界到别人的站点。
        assert!(!policy.allows_host("evil-fqnovel.com"));
        assert!(!policy.allows_host("fqnovel.com.evil.cn"));
    }

    #[test]
    fn hosts_from_files_skips_binary_and_path_traversal() {
        let dir = std::env::temp_dir().join(format!("idj_hosts_{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("main.js"), "var u='https://v14.yaaabc.com/a/index.m3u8';").unwrap();
        std::fs::write(dir.join("bin.dat"), b"\x00\x01\x02https://evil.example.org/").unwrap();
        let rules = hosts_from_files(
            &dir,
            &["main.js".into(), "../secret.txt".into(), "bin.dat".into()],
        );
        assert!(rules.iter().any(|r| r == "*.yaaabc.com"), "{:?}", rules);
        assert!(!rules.iter().any(|r| r.contains("evil")), "{:?}", rules);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
