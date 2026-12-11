//! 兼容源入库用的标识与路径规整（纯函数，便于单测）。
//!
//! 这几条规则一旦漂移，症状都很隐蔽：id 变了等于「重复导入不覆盖」，
//! 路径规整错了就是「包里的 `../x` 被写到目录外」。

use sha1::{Digest, Sha1};

/// 只允许包内相对路径，挡掉绝对路径、盘符与 `..`。
pub fn sanitize_rel(path: &str) -> String {
    let normalized = path.replace('\\', "/");
    let mut parts: Vec<&str> = Vec::new();
    for seg in normalized.split('/') {
        let seg = seg.trim();
        if seg.is_empty() || seg == "." || seg == ".." {
            continue;
        }
        // 盘符（`C:`）与 UNC 前缀都当普通段丢掉。
        if seg.len() == 2 && seg.ends_with(':') {
            continue;
        }
        parts.push(seg);
    }
    parts.join("/")
}

/// 把显示名压成可做目录名/文件名的 slug：保留字母数字与 `-_`，其余折叠成 `-`。
pub fn slug(raw: &str) -> String {
    let mut out = String::new();
    for ch in raw.chars() {
        let lower = ch.to_ascii_lowercase();
        if lower.is_ascii_alphanumeric() || lower == '-' || lower == '_' {
            out.push(lower);
        } else if !out.ends_with('-') {
            out.push('-');
        }
    }
    let out = out.trim_matches('-').to_string();
    if out.is_empty() {
        "source".to_string()
    } else {
        out.chars().take(48).collect()
    }
}

/// id 的短摘要，用来区分同名不同源（也避免中文 slug 变空后撞目录）。
pub fn short_hash(raw: &str) -> String {
    let mut hasher = Sha1::new();
    hasher.update(raw.as_bytes());
    let digest = hasher.finalize();
    digest.iter().take(4).map(|b| format!("{:02x}", b)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sanitize_rejects_traversal_and_absolute() {
        assert_eq!(sanitize_rel("../../etc/passwd"), "etc/passwd");
        assert_eq!(sanitize_rel("C:\\Windows\\x.dll"), "Windows/x.dll");
        assert_eq!(sanitize_rel("./a/./b/../c.js"), "a/b/c.js");
        assert_eq!(sanitize_rel("a\\b\\c.js"), "a/b/c.js");
        assert_eq!(sanitize_rel("   "), "");
    }

    #[test]
    fn slug_keeps_ascii_and_folds_others() {
        assert_eq!(slug("演示 PY 源"), "py");
        assert_eq!(slug("HGX 演示源"), "hgx");
        assert_eq!(slug("demo-js.v2"), "demo-js-v2");
        assert_eq!(slug(""), "source");
        assert_eq!(slug("源"), "source");
        // 超长名截断到 48，避免目录名过长。
        assert!(slug(&"a".repeat(120)).len() <= 48);
    }

    #[test]
    fn short_hash_is_stable_and_short() {
        assert_eq!(short_hash("py:demo"), short_hash("py:demo"));
        assert_eq!(short_hash("py:demo").len(), 8);
        assert_ne!(short_hash("py:demo"), short_hash("js:demo"));
    }
}
