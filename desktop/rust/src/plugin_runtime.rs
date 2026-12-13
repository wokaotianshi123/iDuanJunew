use crate::compat::py::PyHostClient;
use crate::crypto_host::{
    aes_crypt_aad, decode_bytes, encode_bytes, gunzip_bytes, hash_bytes, hmac_bytes, parse_m3u8, random_hex,
    rsa_encrypt, rsa_verify, unpack_packer,
};
use crate::html_host::HtmlSession;
use crate::models::{CookieShareRule, InstalledPlugin, PLUGIN_COMPAT_VERSION};
use crate::security::{substitute_secrets, DomainPolicy, DomainRule};
use parking_lot::Mutex;
use rquickjs::{Context, Function, Runtime};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use url::Url;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StoredCookie {
    pub name: String,
    pub value: String,
    pub domain: String,
    #[serde(default = "default_cookie_path")]
    pub path: String,
    #[serde(default)]
    pub secure: bool,
    #[serde(default)]
    pub expires_ms: Option<i64>,
}

fn default_cookie_path() -> String {
    "/".to_string()
}

fn is_valid_cookie_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 128
        && !name
            .chars()
            .any(|c| c == ';' || c == '=' || c == '\r' || c == '\n' || c.is_whitespace())
}

fn sanitize_cookie_map(raw: Option<&Value>, settings: &HashMap<String, String>) -> Vec<(String, String)> {
    let mut out = Vec::new();
    let Some(obj) = raw.and_then(|v| v.as_object()) else {
        return out;
    };
    let mut keys: Vec<&String> = obj.keys().collect();
    keys.sort();
    for k in keys {
        let name = k.trim();
        if !is_valid_cookie_name(name) {
            continue;
        }
        let v = &obj[k];
        let raw_val = match v {
            Value::String(s) => s.clone(),
            Value::Null => String::new(),
            other => other.to_string(),
        };
        let val = substitute_secrets(&raw_val, settings)
            .replace('\r', "")
            .replace('\n', "");
        if val.len() <= 4096 && !val.contains(';') {
            out.push((name.to_string(), val));
        }
    }
    out
}

pub fn load_plugin_cookies(dir: &Path) -> Vec<StoredCookie> {
    let p = dir.join("cookies.json");
    std::fs::read(&p)
        .ok()
        .and_then(|b| serde_json::from_slice::<Vec<StoredCookie>>(&b).ok())
        .unwrap_or_default()
}

pub fn save_plugin_cookies(dir: &Path, cookies: &[StoredCookie], persist_session: bool) {
    let now = chrono::Utc::now().timestamp_millis();
    let kept: Vec<&StoredCookie> = cookies
        .iter()
        .filter(|c| {
            if let Some(exp) = c.expires_ms {
                exp > now
            } else {
                persist_session
            }
        })
        .collect();
    if let Ok(bytes) = serde_json::to_vec_pretty(&kept) {
        let p = dir.join("cookies.json");
        let tmp = dir.join("cookies.json.tmp");
        if std::fs::write(&tmp, bytes).is_ok() {
            let _ = std::fs::rename(&tmp, &p);
        }
    }
}

pub fn clear_plugin_cookies(dir: &Path) {
    let _ = std::fs::remove_file(dir.join("cookies.json"));
}

/// Derives parent registrable domain (e.g. `y.qq.com` -> `.qq.com`) so imported login cookies
/// work seamlessly across sibling API subdomains (e.g. `u.y.qq.com`, `c.y.qq.com`).
fn parent_cookie_domain(host: &str) -> Option<String> {
    let h = host.trim().trim_start_matches('.').to_ascii_lowercase();
    let parts: Vec<&str> = h.split('.').filter(|p| !p.is_empty()).collect();
    if parts.len() < 3 {
        return None;
    }
    let last2 = format!("{}.{}", parts[parts.len() - 2], parts[parts.len() - 1]);
    let root = if matches!(
        last2.as_str(),
        "com.cn" | "net.cn" | "org.cn" | "co.kr" | "co.jp" | "co.uk"
    ) && parts.len() >= 4
    {
        format!("{}.{}", parts[parts.len() - 3], last2)
    } else {
        last2
    };
    Some(format!(".{}", root))
}

/// Imports cookies pasted by the user (either raw `Cookie:` header / `k=v; k2=v2` lines,
/// or a JSON array exported by browser Cookie-Editor/EditThisCookie) into this plugin's jar.
pub fn import_raw_cookies(
    dir: &Path,
    target_url: &str,
    raw: &str,
    extra_domains: &[String],
) -> Result<usize, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("请粘贴有效的 Cookie 内容".into());
    }
    let default_host = Url::parse(target_url)
        .ok()
        .and_then(|u| u.host_str().map(|h| h.to_ascii_lowercase()))
        .or_else(|| {
            extra_domains
                .iter()
                .map(|d| d.trim_start_matches("*.").to_ascii_lowercase())
                .find(|d| !d.is_empty())
        })
        .ok_or_else(|| "无法确定目标域名".to_string())?;

    let now = chrono::Utc::now().timestamp_millis();
    let default_exp = now + 30 * 24 * 3600 * 1000;
    let mut jar = load_plugin_cookies(dir);
    let mut added = 0usize;

    fn upsert(jar: &mut Vec<StoredCookie>, added: &mut usize, c: StoredCookie) {
        jar.retain(|x| !(x.name == c.name && x.domain.eq_ignore_ascii_case(&c.domain) && x.path == c.path));
        jar.push(c);
        *added += 1;
    }

    // 1) Support JSON array export (Cookie-Editor / EditThisCookie)
    if trimmed.starts_with('[') {
        if let Ok(arr) = serde_json::from_str::<Vec<Value>>(trimmed) {
            for item in arr {
                let name = item.get("name").and_then(|v| v.as_str()).unwrap_or("").trim();
                let value = item.get("value").and_then(|v| v.as_str()).unwrap_or("").trim();
                if !is_valid_cookie_name(name) {
                    continue;
                }
                let dom = item
                    .get("domain")
                    .and_then(|v| v.as_str())
                    .map(|s| s.trim().to_ascii_lowercase())
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| default_host.clone());
                let path = item
                    .get("path")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or("/")
                    .to_string();
                let secure = item.get("secure").and_then(|v| v.as_bool()).unwrap_or(false);
                let exp = item
                    .get("expirationDate")
                    .or_else(|| item.get("expires"))
                    .and_then(|v| v.as_f64())
                    .map(|sec| {
                        if sec > 1e12 {
                            sec as i64
                        } else {
                            (sec * 1000.0) as i64
                        }
                    })
                    .filter(|&ms| ms > now)
                    .or(Some(default_exp));
                upsert(
                    &mut jar,
                    &mut added,
                    StoredCookie {
                        name: name.to_string(),
                        value: value.to_string(),
                        domain: dom,
                        path,
                        secure,
                        expires_ms: exp,
                    },
                );
            }
            if added > 0 {
                save_plugin_cookies(dir, &jar, true);
                return Ok(added);
            }
        }
    }

    // 2) Raw Cookie header (`Cookie: a=1; b=2` or newline-separated `k=v`)
    let cleaned = trimmed
        .strip_prefix("Cookie:")
        .or_else(|| trimmed.strip_prefix("cookie:"))
        .unwrap_or(trimmed);
    let parent_dom = parent_cookie_domain(&default_host);
    for seg in cleaned.split(|c| c == ';' || c == '\n' || c == '\r') {
        let part = seg.trim();
        let Some((k, v)) = part.split_once('=') else {
            continue;
        };
        let name = k.trim();
        let val = v.trim();
        if !is_valid_cookie_name(name) || val.is_empty() {
            continue;
        }
        // Skip common Set-Cookie attribute tokens if user pasted a raw Set-Cookie line
        if matches!(
            name.to_ascii_lowercase().as_str(),
            "path" | "domain" | "expires" | "max-age" | "samesite" | "priority"
        ) {
            continue;
        }
        let target_dom = parent_dom.clone().unwrap_or_else(|| default_host.clone());
        upsert(
            &mut jar,
            &mut added,
            StoredCookie {
                name: name.to_string(),
                value: val.to_string(),
                domain: target_dom,
                path: "/".into(),
                secure: false,
                expires_ms: Some(default_exp),
            },
        );
    }

    if added == 0 {
        return Err("未能从粘贴内容中识别到有效的 key=value Cookie".into());
    }
    save_plugin_cookies(dir, &jar, true);
    Ok(added)
}

pub fn cookie_header_for_url(
    cookies: &[StoredCookie],
    url: &Url,
    share_rules: &[CookieShareRule],
) -> Option<String> {
    let host = url.host_str()?.to_ascii_lowercase();
    let path = if url.path().is_empty() { "/" } else { url.path() };
    let is_https = url.scheme().eq_ignore_ascii_case("https");
    let now = chrono::Utc::now().timestamp_millis();

    let mut pairs: Vec<(String, String)> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();

    for c in cookies {
        if let Some(exp) = c.expires_ms {
            if exp <= now {
                continue;
            }
        }
        if c.secure && !is_https {
            continue;
        }
        let d = c.domain.to_ascii_lowercase();
        let domain_ok = if let Some(stripped) = d.strip_prefix('.') {
            host == stripped || host.ends_with(&d)
        } else {
            host == d || host.ends_with(&format!(".{}", d))
        };
        let cpath = if c.path.is_empty() { "/" } else { c.path.as_str() };
        if domain_ok && path.starts_with(cpath) && seen.insert(c.name.clone()) {
            pairs.push((c.name.clone(), c.value.clone()));
        }
    }

    if is_https && !share_rules.is_empty() {
        for rule in share_rules {
            let target_ok = rule
                .to
                .iter()
                .filter_map(|t| DomainRule::parse(t))
                .any(|dr| dr.matches(&host));
            if !target_ok {
                continue;
            }
            let Some(from_rule) = DomainRule::parse(&rule.from) else {
                continue;
            };
            let from_host = rule.from.trim_start_matches("*.").to_ascii_lowercase();
            let allowed: HashSet<&str> = rule.names.iter().map(|s| s.as_str()).collect();
            for c in cookies {
                if let Some(exp) = c.expires_ms {
                    if exp <= now {
                        continue;
                    }
                }
                if !allowed.contains(c.name.as_str()) || seen.contains(&c.name) {
                    continue;
                }
                let raw_dom = c.domain.to_ascii_lowercase();
                let chost = raw_dom.trim_start_matches('.');
                let parent_match = raw_dom.starts_with('.')
                    && !chost.is_empty()
                    && (from_host == chost || from_host.ends_with(&format!(".{}", chost)));
                if from_rule.matches(chost) || parent_match {
                    seen.insert(c.name.clone());
                    pairs.push((c.name.clone(), c.value.clone()));
                }
            }
        }
    }

    if pairs.is_empty() {
        None
    } else {
        Some(
            pairs
                .into_iter()
                .map(|(k, v)| format!("{}={}", k, v))
                .collect::<Vec<_>>()
                .join("; "),
        )
    }
}

fn parse_and_store_set_cookies(
    jar: &mut Vec<StoredCookie>,
    headers: &reqwest::header::HeaderMap,
    url: &Url,
) -> bool {
    let default_domain = url.host_str().unwrap_or("").to_ascii_lowercase();
    if default_domain.is_empty() {
        return false;
    }
    let now = chrono::Utc::now().timestamp_millis();
    let mut changed = false;
    for hv in headers.get_all(reqwest::header::SET_COOKIE) {
        let Ok(raw) = hv.to_str() else { continue };
        let mut parts = raw.split(';');
        let Some(first) = parts.next() else { continue };
        let Some((name, value)) = first.split_once('=') else {
            continue;
        };
        let name = name.trim().to_string();
        let value = value.trim().to_string();
        if name.is_empty() {
            continue;
        }
        let mut domain = default_domain.clone();
        let mut path = "/".to_string();
        let mut secure = false;
        let mut expires_ms: Option<i64> = None;
        let mut expired = false;

        for attr in parts {
            let trimmed = attr.trim();
            if trimmed.eq_ignore_ascii_case("secure") {
                secure = true;
            } else if let Some((ak, av)) = trimmed.split_once('=') {
                let akl = ak.trim().to_ascii_lowercase();
                let avt = av.trim();
                match akl.as_str() {
                    "domain" => {
                        let d = avt.to_ascii_lowercase();
                        if !d.is_empty() {
                            domain = d;
                        }
                    }
                    "path" => {
                        if !avt.is_empty() {
                            path = avt.to_string();
                        }
                    }
                    "max-age" => {
                        if let Ok(sec) = avt.parse::<i64>() {
                            if sec <= 0 {
                                expired = true;
                            } else {
                                expires_ms = Some(now + sec * 1000);
                            }
                        }
                    }
                    "expires" => {
                        if expires_ms.is_none() {
                            let parsed_ms = chrono::DateTime::parse_from_rfc2822(avt)
                                .map(|dt| dt.timestamp_millis())
                                .ok()
                                .or_else(|| {
                                    chrono::NaiveDateTime::parse_from_str(avt, "%a, %d-%b-%Y %H:%M:%S GMT")
                                        .or_else(|_| {
                                            chrono::NaiveDateTime::parse_from_str(
                                                avt,
                                                "%a, %d %b %Y %H:%M:%S GMT",
                                            )
                                        })
                                        .ok()
                                        .map(|ndt| ndt.and_utc().timestamp_millis())
                                });
                            if let Some(ms) = parsed_ms {
                                if ms <= now {
                                    expired = true;
                                } else {
                                    expires_ms = Some(ms);
                                }
                            }
                        }
                    }
                    _ => {}
                }
            }
        }

        jar.retain(|c| !(c.name == name && c.domain.eq_ignore_ascii_case(&domain) && c.path == path));
        if !expired {
            jar.push(StoredCookie {
                name,
                value,
                domain,
                path,
                secure,
                expires_ms,
            });
            if jar.len() > 300 {
                let drain = jar.len() - 300;
                jar.drain(0..drain);
            }
        }
        changed = true;
    }
    changed
}

/// Exact idj1 trusted prelude matching STV/Plugins/PluginPrelude.swift.
const IDJ1_PRELUDE: &str = r#"
(function (h) {
  'use strict';
  const call = (n, a) => {
    const r = h(n, JSON.stringify(a === undefined ? null : a));
    if (r === undefined || r === null || r === '') return undefined;
    const parsed = JSON.parse(r);
    if (parsed && parsed.__idj_err) {
      const e = new Error(parsed.message || parsed.code || 'Host error');
      e.code = parsed.code || 'E_INTERNAL';
      throw e;
    }
    return parsed.__idj_val;
  };
  const deepFreeze = (o) => {
    for (const k of Object.getOwnPropertyNames(o)) {
      const v = o[k];
      if (v && typeof v === 'object' && !Object.isFrozen(v)) deepFreeze(v);
    }
    return Object.freeze(o);
  };
  const node = (id) => Object.freeze({
    text: () => call('html.text', { id }),
    html: () => call('html.html', { id }),
    outerHtml: () => call('html.outer', { id }),
    attr: (k) => call('html.attr', { id, k: String(k) }),
    select: (q) => call('html.select', { id, q: String(q) }).map(node),
    selectFirst: (q) => { const r = call('html.select', { id, q: String(q), first: true }); return r.length ? node(r[0]) : null; }
  });
  const opt = (o, extra) => Object.assign({}, o || {}, extra);
  // host.fetch 有两种调用形状：
  //   host.fetch({ url, method, headers, ... })      —— 小果模块（单对象参数）
  //   host.fetch(url, { method, headers, ... })      —— 类 CatPaw / 标准 fetch
  // 统一成内部 { url, ... } 后再走 compat.fetch；binary 时把 base64 体解回
  // Uint8Array，模块拿到的是字节而不是字符串。
  function normalizeFetchOptions(a, b) {
    let o;
    if (typeof a === 'string') {
      o = Object.assign({}, b || {}, { url: a });
    } else {
      o = Object.assign({}, a || {});
    }
    const out = Object.assign({}, o);
    // 标准 fetch 的 body 在 init 里；小果模块用 body 直传，语义相同。
    if (out.body !== undefined && out.data === undefined) out.data = out.body;
    return out;
  }
  // compat.fetch 回来的是 { status, url, headers, body, binary }。
  // binary 请求的 body 是 base64，这里解回 Uint8Array，模块/probeMedia 拿到的是字节。
  function __fetchResult(o) {
    const r = call('compat.fetch', normalizeFetchOptions(o)) || {};
    if (r && r.binary && typeof r.body === 'string') {
      try { r.body = __b64Bytes(r.body); } catch (e) { /* 解码失败保留原始字符串 */ }
    }
    // 小果模块用 r.blocked / r.status 判活，缺字段时给安全默认值。
    if (r.status === undefined || r.status === null) r.status = 0;
    if (r.blocked === undefined) r.blocked = false;
    if (r.body === undefined) r.body = '';
    return r;
  }
  const __compatMeta = call('compat.meta') || {};
  // 小果模块 host 用 Uint8Array，idj1 host 用字符串；这几对函数只在边界转换。
  const __b64chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  function __b64Bytes(s) {
    const text = String(s || '').replace(/[\r\n\s=-]/g, '');
    const out = [];
    let acc = 0, bits = 0;
    for (let i = 0; i < text.length; i++) {
      const idx = __b64chars.indexOf(text.charAt(i));
      if (idx < 0) continue;
      acc = (acc << 6) | idx;
      bits += 6;
      if (bits >= 8) { bits -= 8; out.push((acc >> bits) & 255); }
    }
    return new Uint8Array(out);
  }
  function __bytesB64(bytes) {
    const arr = bytes || [];
    let out = '';
    for (let i = 0; i < arr.length; i += 3) {
      const b0 = arr[i] || 0, b1 = arr[i + 1], b2 = arr[i + 2];
      out += __b64chars.charAt(b0 >> 2);
      out += __b64chars.charAt(((b0 & 3) << 4) | ((b1 === undefined ? 0 : b1) >> 4));
      out += b1 === undefined ? '=' : __b64chars.charAt(((b1 & 15) << 2) | ((b2 === undefined ? 0 : b2) >> 6));
      out += b2 === undefined ? '=' : __b64chars.charAt(b2 & 63);
    }
    return out;
  }
  function __bytesArg(v) {
    if (v === undefined || v === null) return new Uint8Array(0);
    if (typeof v === 'string') {
      const out = [];
      for (let i = 0; i < v.length; i++) {
        let c = v.charCodeAt(i);
        if (c < 0x80) out.push(c);
        else if (c < 0x800) out.push(0xc0 | (c >> 6), 0x80 | (c & 63));
        else out.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
      }
      return new Uint8Array(out);
    }
    if (typeof v.length === 'number') {
      const out = new Uint8Array(v.length);
      for (let i = 0; i < v.length; i++) out[i] = v[i] & 255;
      return out;
    }
    return new Uint8Array(0);
  }
  function __hexBytes(s) {
    const text = String(s || '').replace(/[^0-9a-fA-F]/g, '');
    const out = new Uint8Array(Math.floor(text.length / 2));
    for (let i = 0; i < out.length; i++) out[i] = parseInt(text.substr(i * 2, 2), 16);
    return out;
  }
  function __bytesHex(bytes) {
    const arr = __bytesArg(bytes);
    let out = '';
    for (let i = 0; i < arr.length; i++) out += ('0' + arr[i].toString(16)).slice(-2);
    return out;
  }
  function __bytesUtf8(bytes) {
    const arr = __bytesArg(bytes);
    const parts = [];
    let i = 0;
    while (i < arr.length) {
      const b = arr[i++];
      if (b < 0x80) { parts.push(String.fromCharCode(b)); continue; }
      let c, n;
      if ((b & 0xe0) === 0xc0) { c = b & 31; n = 1; }
      else if ((b & 0xf0) === 0xe0) { c = b & 15; n = 2; }
      else if ((b & 0xf8) === 0xf0) { c = b & 7; n = 3; }
      else { parts.push('\ufffd'); continue; }
      for (let j = 0; j < n && i < arr.length; j++) c = (c << 6) | (arr[i++] & 63);
      parts.push(String.fromCodePoint ? String.fromCodePoint(c) : String.fromCharCode(c));
    }
    return parts.join('');
  }
  function __hashBytes(alg, key, data) {
    const args = { alg: alg, data: __bytesB64(data), in: 'base64', out: 'base64' };
    if (key !== null) { args.key = __bytesB64(key); args.keyEncoding = 'base64'; }
    return __b64Bytes(call(key !== null ? 'crypto.hmac' : 'crypto.hash', args));
  }
  // 小果模块的 host.exclusive 用它防重入，必须在 host 对象之前声明。
  let __exclusiveBusy = false;
  const host = {
    version: call('host.version'),
    has: (cap) => call('host.has', { cap: String(cap) }),
    http: {
      request: async (o) => call('http.request', o || {}),
      get: async (url, o) => call('http.request', opt(o, { url: String(url) })),
      post: async (url, body, o) => call('http.request', opt(o, { url: String(url), method: 'POST', body: body })),
      allowed: (url) => call('http.allowed', { url: String(url) })
    },
    cookie: {
      get: (url, name) => call('cookie.get', { url: String(url), name: name == null ? '' : String(name) }),
      set: (url, name, value) => { call('cookie.set', { url: String(url), name: String(name), value: value == null ? '' : String(value) }); }
    },
    html: { parse: (text, baseUrl) => node(call('html.parse', { text: text == null ? '' : String(text), base: baseUrl ? String(baseUrl) : '' })) },
    url: {
      resolve: (base, rel) => call('url.resolve', { base: String(base), rel: String(rel) }),
      encodeForm: (obj) => Object.keys(obj || {}).map(k => encodeURIComponent(k) + '=' + encodeURIComponent(obj[k] == null ? '' : String(obj[k]))).join('&')
    },
    crypto: {
      md5: (s, o) => call('crypto.hash', opt(o, { alg: 'md5', data: String(s) })),
      sha1: (s, o) => call('crypto.hash', opt(o, { alg: 'sha1', data: String(s) })),
      sha256: (s, o) => call('crypto.hash', opt(o, { alg: 'sha256', data: String(s) })),
      sha512: (s, o) => call('crypto.hash', opt(o, { alg: 'sha512', data: String(s) })),
      hmac: (alg, key, data, o) => call('crypto.hmac', opt(o, { alg: String(alg), key: String(key), data: String(data) })),
      aes: (o) => call('crypto.aes', o || {}),
      rsa: (o) => call('crypto.rsa', o || {}),
      random: (n) => call('crypto.random', { n: n | 0 }),
      randomHex: (n) => call('crypto.random', { n: n | 0 })
    },
    codec: {
      base64Encode: (s, o) => call('codec.convert', opt(o, { data: String(s), from: (o && o.from) || 'utf8', to: 'base64' })),
      base64Decode: (s, o) => call('codec.convert', opt(o, { data: String(s), from: 'base64', to: (o && o.to) || 'utf8' })),
      hexEncode: (s, o) => call('codec.convert', opt(o, { data: String(s), from: (o && o.from) || 'utf8', to: 'hex' })),
      convert: (s, from, to) => call('codec.convert', { data: String(s), from: String(from), to: String(to) }),
      gunzip: (b64) => call('codec.gunzip', { data: String(b64) }),
      unpackPacker: (js) => call('codec.unpack', { js: String(js) })
    },
    m3u8: { parse: (text, baseUrl) => call('m3u8.parse', { text: String(text), base: baseUrl ? String(baseUrl) : '' }) },
    storage: {
      get: (k) => call('storage.get', { k: String(k) }),
      set: (k, v) => { call('storage.set', { k: String(k), v: v === undefined ? null : v }); },
      remove: (k) => { call('storage.remove', { k: String(k) }); }
    },
    settings: call('settings.all') || {},
    // ---- guoapp 兼容源模块用到的最小 host 面 ----
    source: (__compatMeta && __compatMeta.source) ? String(__compatMeta.source) : '',
    dramaId: (id) => call('compat.id', { kind: 'drama', id: String(id) }),
    chapterId: (id, key) => call('compat.id', { kind: 'chapter', id: String(id), key: String(key == null ? '' : key) }),
    manifest: () => call('compat.meta', { key: 'manifest' }),
    baseUrl: () => call('compat.meta', { key: 'baseUrl' }),
    preferredSite: () => call('compat.meta', { key: 'preferredSite' }),
    cookieGet: (address, name) => call('cookie.get', { url: String(address), name: String(name) }),
    cookieSet: (address, name, value) => { call('cookie.set', { url: String(address), name: String(name), value: String(value) }); return true; },
    loadState: (name) => call('storage.get', { k: 'compat:' + String(name) }),
    saveState: (name, value) => { call('storage.set', { k: 'compat:' + String(name), v: value === undefined ? null : value }); },
    // `__host` bridge 本身是同步的（rquickjs 调 Rust，执行完才返回字符串），
    // 所以 host.fetch 做成同步函数：小果模块的 `var r = host.fetch({...})`
    // 直接拿到结果对象；CatPaw 类的 `await host.fetch(...)` 对普通值 await
    // 也是合法的，两种方言都能用。之前把这里写成 async，同步调用拿到的是
    // Promise，`r.status` / `r.blocked` 全是 undefined，模块逻辑必然踩空。
    fetch: (a, b) => __fetchResult(typeof a === 'string' ? Object.assign({}, b || {}, { url: a }) : a),
    fetchText: (a, b) => __fetchResult(typeof a === 'string' ? Object.assign({}, b || {}, { url: a }) : a),
    utf8Encode: (s) => __bytesArg(String(s)),
    utf8Decode: (b) => __bytesUtf8(b),
    hexEncode: (b) => __bytesHex(b),
    hexDecode: (s) => __hexBytes(String(s)),
    base64Encode: (b) => __bytesB64(__bytesArg(b)),
    base64Decode: (s) => __b64Bytes(String(s)),
    md5: (b) => __hashBytes('md5', null, __bytesArg(b)),
    sha1: (b) => __hashBytes('sha1', null, __bytesArg(b)),
    sha256: (b) => __hashBytes('sha256', null, __bytesArg(b)),
    sha512: (b) => __hashBytes('sha512', null, __bytesArg(b)),
    hmacSha256: (key, data) => __hashBytes('sha256', __bytesArg(key), __bytesArg(data)),
    randomBytes: (n) => __hexBytes(call('crypto.random', { n: Number(n) || 16 })),
    gunzip: (b) => __b64Bytes(call('codec.gunzip', { data: __bytesB64(__bytesArg(b)) })),
    resolveUrl: (base, rel) => call('url.resolve', { base: String(base), rel: String(rel) }),
    // 小果模块方言的 HTML 入口是**顶层** `host.parseHtml(text)`，返回的是整棵
    // `{tag, attrs, text, children[]}` 对象树（guoappxp 侧车 `moduleHTMLTree` 的形状）。
    //
    // **不能**转调 `host.html.parse`：那条返回的是句柄 id，`node(id)` 包出来的是
    // idj1 的 `{select, attr, text}` 包装器。a123 这类模块直接读
    // `node.tag` / `node.attrs[name]` / `node.children`，拿到包装器时全是 undefined，
    // `findAll` 一个元素都找不到 —— 症状是「HTTP 200、列表 0 条」，极易误判成站点改版。
    parseHtml: (text, baseUrl) => call('html.tree', {
      text: text == null ? '' : String(text),
      base: baseUrl ? String(baseUrl) : ''
    }),
    // 模块缓存：`cacheGet` 没命中返回 null（侧车语义），`cacheSet` 的 ttl 单位是毫秒。
    // 用 storage 存 `{v, exp}`，过期即视为未命中；模块里通常包了 try/catch，
    // 但给对了形状才能真的缓存住（2048 模块用它缓存动态 API 域名）。
    cacheGet: (key) => {
      const raw = call('storage.get', { k: 'compat:cache:' + String(key) });
      if (!raw || typeof raw !== 'object' || raw.v === undefined) return null;
      if (raw.exp && Number(raw.exp) > 0 && Date.now() > Number(raw.exp)) return null;
      return raw.v;
    },
    cacheSet: (key, value, ttl) => {
      const text = value == null ? '' : String(value);
      const ms = Number(ttl) || 0;
      call('storage.set', {
        k: 'compat:cache:' + String(key),
        v: { v: text, exp: ms > 0 ? Date.now() + ms : 0 }
      });
      return true;
    },
    // ---- 小果模块方言里额外用到、但 idj1 host 没有的几个 ----
    // 互斥执行：模块用它串行化共享状态（分页游标、缓存）。单线程 JS 里
    // 同步执行本身就是串行的，这里只需防重入。
    exclusive: (fn) => {
      if (typeof fn !== 'function') throw host.error('E_MODULE', 'exclusive 需要一个函数');
      if (__exclusiveBusy) throw host.error('E_MODULE', 'exclusive 不可重入');
      __exclusiveBusy = true;
      try { return fn(); } finally { __exclusiveBusy = false; }
    },
    // JSON 大整数保护：把超出 2^53-1 的整数字面量先加引号再解析，
    // 避免 JSON.parse 丢精度（模块解析上游接口里的 uid / 时间戳用）。
    preserveIntegers: (text) => {
      const src = String(text == null ? '' : text);
      let out = '';
      let inStr = false, esc = false;
      for (let i = 0; i < src.length; i++) {
        const ch = src.charAt(i);
        if (inStr) {
          out += ch;
          if (esc) esc = false;
          else if (ch === '\\') esc = true;
          else if (ch === '"') inStr = false;
          continue;
        }
        if (ch === '"') { inStr = true; out += ch; continue; }
        if (ch === '-' || (ch >= '0' && ch <= '9')) {
          let j = i + 1;
          while (j < src.length && '0123456789+-.eE'.indexOf(src.charAt(j)) >= 0) j++;
          const token = src.slice(i, j);
          const isPlainInt = !/[.eE+]/.test(token);
          const value = isPlainInt ? Number(token) : NaN;
          if (isPlainInt && (!isFinite(value) || Math.abs(value) > 9007199254740991)) {
            out += '"' + token + '"';
          } else {
            out += token;
          }
          i = j - 1;
          continue;
        }
        out += ch;
      }
      return out;
    },
    // m3u8 网页播放准备：桌面端播放器直连 m3u8 即可，这里原样透传，
    // 只补齐模块期望的字段形状，避免它读到 undefined。
    prepareWebMedia: (media) => media,
    parseUrl: (u) => {
      const m = /^([a-z][a-z0-9+.-]*):\/\/([^\/?#]*)([^?#]*)(\?[^#]*)?(#.*)?$/i.exec(String(u || ''));
      if (!m) return { href: String(u || ''), scheme: '', host: '', path: '', query: '', fragment: '' };
      return { href: String(u), scheme: m[1].toLowerCase(), host: m[2], path: m[3] || '/',
               query: (m[4] || '').replace(/^\?/, ''), fragment: (m[5] || '').replace(/^#/, '') };
    },
    compat: {
      meta: (key) => call('compat.meta', { key: key == null ? '' : String(key) }),
      pyCall: async (o) => call('compat.pyCall', o || {}),
      xbpq: async (o) => call('compat.xbpq', o || {})
    },
    error: (code, message) => { const e = new Error(String(message == null ? code : message)); e.code = String(code); return e; },
    log: (...a) => { call('log', { m: a.map(x => typeof x === 'string' ? x : JSON.stringify(x)).join(' ') }); }
  };
  deepFreeze(host);
  Object.defineProperty(globalThis, 'host', { value: host, enumerable: false, writable: false, configurable: false });
  const con = Object.freeze({ log: host.log, info: host.log, warn: host.log, error: host.log });
  Object.defineProperty(globalThis, 'console', { value: con, enumerable: false, writable: false, configurable: false });
})(globalThis.__host);
delete globalThis.__host;
"#;

const DEFAULT_UA: &str = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Safari/605.1.15";

/// `host.parseHtml` 的输入上限，与 guoappxp 侧车 `moduleHTMLBytes` 一致（8 MB）。
/// 整树要序列化成 JSON 再进 QuickJS，不设上限的话一个超长页面就能把 64 MB 的
/// 沙箱内存顶爆。
const MAX_MODULE_HTML_BYTES: usize = 8 << 20;

pub type LogSink = Arc<dyn Fn(&str, &str, &str) + Send + Sync>;

/// 兼容源转译出的虚拟插件 id 前缀（`app.idj.compat.<hex>`）。
const COMPAT_VIRTUAL_PREFIX: &str = "app.idj.compat";

/// 是否为兼容源虚拟插件。
fn is_compat_virtual(plugin_id: &str) -> bool {
    plugin_id.starts_with(COMPAT_VIRTUAL_PREFIX)
}

/// 兼容源的运行时域名放行判断。
///
/// 兼容源（py / js / 模块 / xbpq）有一个绕不过去的事实：**取流域名只在 API 回包里出现**。
/// 红果源就是这样 —— 播放 CDN 是 `v9-reading-video.qznovelvod.com`，这个名字
/// 在 539 KB 的脚本里一次都没出现过，它是 `video_model` 响应里下发的。
/// 静态提取只能覆盖站点主域和接口域，CDN 域永远补不全，于是「分类能出、
/// 列表能出、详情能出、一播放就失败」。
///
/// 而且这类源的网络能力本来就不在沙箱里：Python 子进程可以自己开 socket 直连
/// （`idj_py_host` 的非 RPC 分支就是这么干的），JS 侧也能通过 `host.http` 出去。
/// 白名单对它们不是防护，只是故障源。所以这里对兼容源按需放行**公网**主机，
/// 私网 / 本机 / 裸 IP / 带凭据的地址照旧拦死。
fn compat_allows_url(plugin_id: &str, policy: &DomainPolicy, raw: &str) -> bool {
    if policy.allows_url(raw) {
        return true;
    }
    if !is_compat_virtual(plugin_id) {
        return false;
    }
    let Ok(u) = Url::parse(raw.trim()) else {
        return false;
    };
    if u.scheme() != "http" && u.scheme() != "https" {
        return false;
    }
    if !u.username().is_empty() || u.password().is_some() {
        return false;
    }
    let Some(host) = u.host_str() else {
        return false;
    };
    let h = host.trim_matches(|c| c == '[' || c == ']');
    if crate::security::is_blocked_private_host(h) || h.parse::<std::net::IpAddr>().is_ok() {
        return false;
    }
    true
}

struct HostBridgeState {
    plugin: InstalledPlugin,
    storage_dir: PathBuf,
    storage_path: PathBuf,
    kv: HashMap<String, Value>,
    cookies: Vec<StoredCookie>,
    policy: DomainPolicy,
    html: HtmlSession,
    requests_count: usize,
    http_client: reqwest::Client,
    direct_client: reqwest::Client,
    rt_handle: tokio::runtime::Handle,
    log_sink: LogSink,
    /// py: 源的长驻 Python 宿主，首次调用时惰性创建。
    py: Option<std::sync::Arc<PyHostClient>>,
}

/// `host.fetch` 的哪些错误该降级成「status=0 的响应」而不是抛出。
///
/// 只认连接层失败：DNS 解析不了、连不上、超时、重定向打转。
/// 越权域名（`E_PERMISSION`）、参数错（`E_PARSE`）、限流（`E_RATE_LIMIT`）
/// 都属于「源自己写错了」，必须抛出去 —— 静默成 status=0 会让这类 bug
/// 表现成「网络偶发失败」，排查时完全找不到方向。
fn fetch_error_is_degradable(code: &str, _msg: &str) -> bool {
    code.starts_with("E_NETWORK") || code.starts_with("E_TIMEOUT")
}

/// 把连接层失败包成模块方言期望的响应对象。
fn fetch_degraded_response(req: &Value, binary: bool, msg: &str) -> Value {
    json!({
        "status": 0,
        "url": req.get("url").cloned().unwrap_or(Value::Null),
        "headers": {},
        "body": "",
        "binary": binary,
        "blocked": false,
        "oversized": false,
        // 源侧唯一能看到的原因，必须带。
        "error": msg,
    })
}

impl HostBridgeState {
    fn handle(&mut self, name: &str, args_json: &str) -> Result<Value, (String, String)> {
        let a: Value = serde_json::from_str(args_json).unwrap_or(json!({}));
        let s = |k: &str| -> String {
            match a.get(k) {
                Some(Value::String(v)) => v.clone(),
                Some(Value::Null) | None => String::new(),
                Some(other) => other.to_string(),
            }
        };
        match name {
            "host.version" => Ok(json!({ "app": PLUGIN_COMPAT_VERSION, "spec": "idj1" })),
            "host.has" => {
                let cap = s("cap");
                let supported = matches!(
                    cap.as_str(),
                    "http"
                        | "http.direct"
                        | "http.cookies"
                        | "cookie"
                        | "cookieShare"
                        | "html"
                        | "crypto.hash"
                        | "crypto.hmac"
                        | "crypto.aes"
                        | "crypto.rsa"
                        | "codec"
                        | "m3u8"
                        | "storage"
                        | "settings"
                        | "url"
                        | "image.stripes"
                        | "image.aes"
                        | "compat"
                        | "compat.py"
                        | "compat.xbpq"
                );
                Ok(json!(supported))
            }
            "http.allowed" => Ok(json!(self.policy.allows_url(&s("url")))),
            "proxyUrl" => {
                // `getProxyUrl()` / `base.localProxy.Proxy.getUrl()` 的唯一数据来源。
                // 之前这个回调没实现，脚本拿到的是空串，所有依赖本机代理的源都废掉。
                let kind = {
                    let k = s("kind");
                    if k.is_empty() { "py".to_string() } else { k }
                };
                let site_key = {
                    let k = s("siteKey");
                    if k.is_empty() { self.plugin.id.clone() } else { k }
                };
                match crate::proxy::local_proxy_base() {
                    Some(port) => Ok(json!(crate::proxy::local_proxy_url(
                        port, &kind, &site_key
                    ))),
                    None => Ok(json!("")),
                }
            }
            "http.request" => self.http_request(&a),
            "cookie.get" => self.cookie_get(&a),
            "cookie.set" => {
                self.cookie_set(&a)?;
                Ok(Value::Null)
            }
            "html.parse" => Ok(json!(self.html.parse(&s("text")))),
            // 小果模块方言的整树入口：和 `html.parse`（返回句柄 id）不是一回事，
            // 模块要的是能直接读 `tag/attrs/children` 的对象树。
            "html.tree" => {
                let text = s("text");
                if text.len() > MAX_MODULE_HTML_BYTES {
                    return Err(("E_PARSE".into(), "网页内容过大".into()));
                }
                Ok(crate::html_host::tree(&text))
            }
            "html.select" => {
                let id = a.get("id").and_then(|v| v.as_i64()).unwrap_or(0);
                let first = a.get("first").and_then(|v| v.as_bool()).unwrap_or(false);
                self.html
                    .select(id, &s("q"), first)
                    .map(|ids| json!(ids))
                    .map_err(|e| ("E_PARSE".into(), e))
            }
            "html.text" => {
                let id = a.get("id").and_then(|v| v.as_i64()).unwrap_or(0);
                Ok(json!(self.html.text(id)))
            }
            "html.html" => {
                let id = a.get("id").and_then(|v| v.as_i64()).unwrap_or(0);
                Ok(json!(self.html.html(id, false)))
            }
            "html.outer" => {
                let id = a.get("id").and_then(|v| v.as_i64()).unwrap_or(0);
                Ok(json!(self.html.html(id, true)))
            }
            "html.attr" => {
                let id = a.get("id").and_then(|v| v.as_i64()).unwrap_or(0);
                Ok(json!(self.html.attr(id, &s("k"))))
            }
            "url.resolve" => {
                let resolved = Url::parse(&s("base"))
                    .ok()
                    .and_then(|b| b.join(&s("rel")).ok())
                    .map(|u| u.to_string())
                    .unwrap_or_else(|| s("rel"));
                Ok(json!(resolved))
            }
            "crypto.hash" => {
                let data = decode_bytes(&s("data"), a.get("in").and_then(|v| v.as_str()))
                    .map_err(|e| ("E_INTERNAL".into(), e))?;
                let hashed = hash_bytes(&s("alg"), &data).map_err(|e| ("E_INTERNAL".into(), e))?;
                let out = encode_bytes(&hashed, a.get("out").and_then(|v| v.as_str()))
                    .map_err(|e| ("E_INTERNAL".into(), e))?;
                Ok(json!(out))
            }
            "crypto.hmac" => {
                let key = decode_bytes(&s("key"), a.get("keyEncoding").and_then(|v| v.as_str()))
                    .map_err(|e| ("E_INTERNAL".into(), e))?;
                let data = decode_bytes(&s("data"), a.get("in").and_then(|v| v.as_str()))
                    .map_err(|e| ("E_INTERNAL".into(), e))?;
                let mac = hmac_bytes(&s("alg"), &key, &data).map_err(|e| ("E_INTERNAL".into(), e))?;
                let out = encode_bytes(&mac, a.get("out").and_then(|v| v.as_str()))
                    .map_err(|e| ("E_INTERNAL".into(), e))?;
                Ok(json!(out))
            }
            "crypto.aes" => {
                let enc = s("op") == "encrypt";
                let kenc = a.get("keyEncoding").and_then(|v| v.as_str());
                let key = decode_bytes(&s("key"), kenc).map_err(|e| ("E_INTERNAL".into(), e))?;
                let iv = match a.get("iv").and_then(|v| v.as_str()) {
                    Some(v) if !v.is_empty() => Some(
                        decode_bytes(v, a.get("ivEncoding").and_then(|x| x.as_str()).or(kenc))
                            .map_err(|e| ("E_INTERNAL".into(), e))?,
                    ),
                    _ => None,
                };
                let in_enc =
                    a.get("in")
                        .and_then(|v| v.as_str())
                        .unwrap_or(if enc { "utf8" } else { "base64" });
                let data = decode_bytes(&s("data"), Some(in_enc)).map_err(|e| ("E_INTERNAL".into(), e))?;
                let aad = match a.get("aad").and_then(|v| v.as_str()) {
                    Some(v) if !v.is_empty() => Some(
                        decode_bytes(v, a.get("aadEncoding").and_then(|x| x.as_str()).or(kenc))
                            .map_err(|e| ("E_INTERNAL".into(), e))?,
                    ),
                    _ => None,
                };
                let padding = a.get("padding").and_then(|v| v.as_str()).unwrap_or("pkcs7") != "none";
                let mode = a.get("mode").and_then(|v| v.as_str()).unwrap_or("cbc");
                let res = aes_crypt_aad(enc, mode, &key, iv.as_deref(), &data, padding, aad.as_deref())
                    .map_err(|e| ("E_INTERNAL".into(), e))?;
                let out_enc =
                    a.get("out")
                        .and_then(|v| v.as_str())
                        .unwrap_or(if enc { "base64" } else { "utf8" });
                let out = encode_bytes(&res, Some(out_enc)).map_err(|e| ("E_INTERNAL".into(), e))?;
                Ok(json!(out))
            }
            "crypto.rsa" => {
                let pem = s("publicKeyPem");
                let data = decode_bytes(&s("data"), a.get("in").and_then(|v| v.as_str()))
                    .map_err(|e| ("E_INTERNAL".into(), e))?;
                if s("op") == "verify" {
                    let sig = decode_bytes(&s("signature"), Some("base64"))
                        .map_err(|e| ("E_INTERNAL".into(), e))?;
                    let hash = a.get("hash").and_then(|v| v.as_str()).unwrap_or("sha256");
                    let ok = rsa_verify(&pem, &data, &sig, hash).map_err(|e| ("E_INTERNAL".into(), e))?;
                    Ok(json!(ok))
                } else {
                    let oaep = s("padding").eq_ignore_ascii_case("oaep");
                    let enc = rsa_encrypt(&pem, &data, oaep).map_err(|e| ("E_INTERNAL".into(), e))?;
                    let out = encode_bytes(&enc, a.get("out").and_then(|v| v.as_str()).or(Some("base64")))
                        .map_err(|e| ("E_INTERNAL".into(), e))?;
                    Ok(json!(out))
                }
            }
            "crypto.random" => {
                let n = a.get("n").and_then(|v| v.as_u64()).unwrap_or(16) as usize;
                Ok(json!(random_hex(n)))
            }
            "codec.convert" => {
                let data = decode_bytes(&s("data"), a.get("from").and_then(|v| v.as_str()))
                    .map_err(|e| ("E_INTERNAL".into(), e))?;
                let out = encode_bytes(&data, a.get("to").and_then(|v| v.as_str()))
                    .map_err(|e| ("E_INTERNAL".into(), e))?;
                Ok(json!(out))
            }
            "codec.gunzip" => {
                let data = decode_bytes(&s("data"), Some("base64")).map_err(|e| ("E_INTERNAL".into(), e))?;
                let dec = gunzip_bytes(&data).map_err(|e| ("E_INTERNAL".into(), e))?;
                Ok(json!(String::from_utf8_lossy(&dec).into_owned()))
            }
            "codec.unpack" => Ok(json!(unpack_packer(&s("js")))),
            "m3u8.parse" => Ok(parse_m3u8(&s("text"), &s("base"))),
            "storage.get" => {
                if !self.plugin.manifest.permissions.storage.unwrap_or(false) {
                    return Err((
                        "E_PERMISSION".into(),
                        "manifest 未声明 permissions.storage".into(),
                    ));
                }
                Ok(self.kv.get(&s("k")).cloned().unwrap_or(Value::Null))
            }
            "storage.set" | "storage.remove" => {
                if !self.plugin.manifest.permissions.storage.unwrap_or(false) {
                    return Err((
                        "E_PERMISSION".into(),
                        "manifest 未声明 permissions.storage".into(),
                    ));
                }
                let k = s("k");
                if name == "storage.remove" || a.get("v").map(|v| v.is_null()).unwrap_or(true) {
                    self.kv.remove(&k);
                } else if let Some(v) = a.get("v") {
                    self.kv.insert(k, v.clone());
                }
                let serialized = serde_json::to_vec(&self.kv).unwrap_or_default();
                if serialized.len() > 1_048_576 {
                    return Err(("E_STORAGE_FULL".into(), "插件存储超过 1MB 上限".into()));
                }
                let _ = std::fs::write(&self.storage_path, serialized);
                Ok(Value::Null)
            }
            "settings.all" => {
                let mut visible = serde_json::Map::new();
                if let Some(ref specs) = self.plugin.manifest.settings {
                    for st in specs {
                        if st.kind == "secret" {
                            visible.insert(st.key.clone(), json!(format!("@@secret:{}@@", st.key)));
                        } else {
                            let val = self
                                .plugin
                                .settings
                                .get(&st.key)
                                .cloned()
                                .or_else(|| st.default.clone())
                                .unwrap_or_default();
                            visible.insert(st.key.clone(), json!(val));
                        }
                    }
                }
                Ok(Value::Object(visible))
            }
            "log" => {
                let msg: String = s("m").chars().take(500).collect();
                (self.log_sink)(&self.plugin.id, "INFO", &msg);
                Ok(Value::Null)
            }
            "compat.meta" => Ok(self.compat_meta(&s("key"))),
            "compat.id" => Ok(self.compat_id(&s("kind"), &s("id"), &s("key"))),
            "compat.fetch" => self.compat_fetch(&a),
            "compat.pyCall" => self.compat_py_call(&a),
            "compat.xbpq" => self.compat_xbpq(&a),
            other => Err(("E_UNSUPPORTED".into(), format!("未知宿主能力 {}", other))),
        }
    }

    fn cookie_get(&self, a: &Value) -> Result<Value, (String, String)> {
        if self.plugin.manifest.permissions.login != Some(true) {
            return Err((
                "E_PERMISSION".into(),
                "manifest 没有声明 permissions.login".into(),
            ));
        }
        let raw_url = a.get("url").and_then(|v| v.as_str()).unwrap_or("");
        let resolved_url = substitute_secrets(raw_url, &self.plugin.settings);
        let parsed = Url::parse(&resolved_url).map_err(|_| ("E_PERMISSION".into(), "地址无效".into()))?;
        if !compat_allows_url(&self.plugin.id, &self.policy, parsed.as_str()) {
            return Err((
                "E_PERMISSION".into(),
                crate::security::format_unauth_domain_error(
                    &self.policy,
                    &self.plugin.id,
                    parsed.as_str(),
                    format!("域名未授权：{}", resolved_url),
                ),
            ));
        }
        let share_rules = self
            .plugin
            .manifest
            .permissions
            .cookie_share
            .as_deref()
            .unwrap_or(&[]);
        let name = a.get("name").and_then(|v| v.as_str()).unwrap_or("").trim();
        let header = cookie_header_for_url(&self.cookies, &parsed, share_rules).unwrap_or_default();
        let mut map = serde_json::Map::new();
        for piece in header.split(';') {
            if let Some((k, v)) = piece.trim().split_once('=') {
                let kk = k.trim();
                if !kk.is_empty() && !map.contains_key(kk) {
                    map.insert(kk.to_string(), json!(v.trim()));
                }
            }
        }
        if !name.is_empty() {
            Ok(map.get(name).cloned().unwrap_or(Value::Null))
        } else {
            Ok(Value::Object(map))
        }
    }

    fn cookie_set(&mut self, a: &Value) -> Result<(), (String, String)> {
        if self.plugin.manifest.permissions.login != Some(true) {
            return Err((
                "E_PERMISSION".into(),
                "manifest 没有声明 permissions.login".into(),
            ));
        }
        let raw_url = a.get("url").and_then(|v| v.as_str()).unwrap_or("");
        let resolved_url = substitute_secrets(raw_url, &self.plugin.settings);
        let parsed = Url::parse(&resolved_url).map_err(|_| ("E_PERMISSION".into(), "地址无效".into()))?;
        if !compat_allows_url(&self.plugin.id, &self.policy, parsed.as_str()) {
            return Err((
                "E_PERMISSION".into(),
                crate::security::format_unauth_domain_error(
                    &self.policy,
                    &self.plugin.id,
                    parsed.as_str(),
                    format!("域名未授权：{}", resolved_url),
                ),
            ));
        }
        let host = parsed
            .host_str()
            .ok_or(("E_PERMISSION".into(), "地址无效".into()))?
            .to_ascii_lowercase();
        let name = a.get("name").and_then(|v| v.as_str()).unwrap_or("").trim();
        if !is_valid_cookie_name(name) {
            return Err(("E_PARSE".into(), "Cookie 名称不合法".into()));
        }
        let raw_val = match a.get("value") {
            Some(Value::String(s)) => s.clone(),
            Some(Value::Null) | None => String::new(),
            Some(other) => other.to_string(),
        };
        let val = substitute_secrets(&raw_val, &self.plugin.settings)
            .replace('\r', "")
            .replace('\n', "");
        if val.len() > 4096 || val.contains(';') {
            return Err(("E_PARSE".into(), "Cookie 值不合法".into()));
        }
        let expires_ms = chrono::Utc::now().timestamp_millis() + 30 * 24 * 3600 * 1000;
        self.cookies
            .retain(|c| !(c.name == name && c.domain.eq_ignore_ascii_case(&host) && c.path == "/"));
        self.cookies.push(StoredCookie {
            name: name.to_string(),
            value: val,
            domain: host,
            path: "/".to_string(),
            secure: parsed.scheme() == "https",
            expires_ms: Some(expires_ms),
        });
        save_plugin_cookies(&self.storage_dir, &self.cookies, true);
        Ok(())
    }

    fn http_request(&mut self, a: &Value) -> Result<Value, (String, String)> {
        self.requests_count += 1;
        if self.requests_count > 60 {
            return Err(("E_RATE_LIMIT".into(), "单次调用超过 60 次请求限制".into()));
        }
        let raw_url = a.get("url").and_then(|v| v.as_str()).unwrap_or("");
        let resolved_url = substitute_secrets(raw_url, &self.plugin.settings);
        if !compat_allows_url(&self.plugin.id, &self.policy, &resolved_url) {
            (self.log_sink)(
                &self.plugin.id,
                "WARN",
                &format!("拦截越权请求: {}", resolved_url),
            );
            return Err((
                "E_PERMISSION".into(),
                crate::security::format_unauth_domain_error(
                    &self.policy,
                    &self.plugin.id,
                    &resolved_url,
                    format!("域名未在 permissions.http 中声明：{}", resolved_url),
                ),
            ));
        }
        let method_str = a
            .get("method")
            .and_then(|v| v.as_str())
            .unwrap_or("GET")
            .to_ascii_uppercase();
        let method = reqwest::Method::from_bytes(method_str.as_bytes()).unwrap_or(reqwest::Method::GET);
        let timeout_ms = a
            .get("timeout")
            .and_then(|v| v.as_u64())
            .unwrap_or(18_000)
            .clamp(1_000, 55_000);
        let follow = a.get("redirect").and_then(|v| v.as_str()).unwrap_or("follow") != "manual";
        let direct = a.get("direct").and_then(|v| v.as_bool()).unwrap_or(false);
        let extra_cookies = sanitize_cookie_map(a.get("cookies"), &self.plugin.settings);

        let mut req_headers: Vec<(String, String)> = Vec::new();
        let mut has_ua = false;
        let mut has_ct = false;
        if let Some(hdrs) = a.get("headers").and_then(|v| v.as_object()) {
            for (k, v) in hdrs {
                if k.eq_ignore_ascii_case("user-agent") {
                    has_ua = true;
                }
                if k.eq_ignore_ascii_case("content-type") {
                    has_ct = true;
                }
                let val_str = substitute_secrets(v.as_str().unwrap_or(&v.to_string()), &self.plugin.settings);
                req_headers.push((k.clone(), val_str));
            }
        }
        if !has_ua {
            req_headers.push(("User-Agent".to_string(), DEFAULT_UA.to_string()));
        }

        let body_bytes: Option<Vec<u8>> = if let Some(body) = a.get("body") {
            if body.is_null() {
                None
            } else {
                let btype = a
                    .get("bodyType")
                    .and_then(|v| v.as_str())
                    .unwrap_or(if body.is_string() { "text" } else { "json" });
                match btype {
                    "base64" => Some(
                        decode_bytes(body.as_str().unwrap_or(""), Some("base64"))
                            .map_err(|e| ("E_INTERNAL".into(), e))?,
                    ),
                    "form" => {
                        if !has_ct {
                            req_headers.push((
                                "Content-Type".to_string(),
                                "application/x-www-form-urlencoded".to_string(),
                            ));
                        }
                        if let Some(obj) = body.as_object() {
                            let mut ser = url::form_urlencoded::Serializer::new(String::new());
                            for (k, v) in obj {
                                let raw = v.as_str().map(|x| x.to_string()).unwrap_or_else(|| v.to_string());
                                ser.append_pair(k, &substitute_secrets(&raw, &self.plugin.settings));
                            }
                            Some(ser.finish().into_bytes())
                        } else {
                            Some(
                                substitute_secrets(body.as_str().unwrap_or(""), &self.plugin.settings)
                                    .into_bytes(),
                            )
                        }
                    }
                    "json" => {
                        if !has_ct {
                            req_headers.push(("Content-Type".to_string(), "application/json".to_string()));
                        }
                        Some(serde_json::to_vec(body).unwrap_or_default())
                    }
                    _ => Some(
                        substitute_secrets(body.as_str().unwrap_or(&body.to_string()), &self.plugin.settings)
                            .into_bytes(),
                    ),
                }
            }
        } else {
            None
        };

        let response_type = a
            .get("responseType")
            .and_then(|v| v.as_str())
            .unwrap_or("text")
            .to_string();
        let policy = self.policy.clone();
        let share_rules = self
            .plugin
            .manifest
            .permissions
            .cookie_share
            .clone()
            .unwrap_or_default();
        let persist_session = self.plugin.manifest.permissions.login.unwrap_or(false);
        let plugin_id = self.plugin.id.clone();
        let sink = self.log_sink.clone();
        let client = if direct {
            self.direct_client.clone()
        } else {
            self.http_client.clone()
        };
        let mut cookies_local = self.cookies.clone();
        let storage_dir = self.storage_dir.clone();

        let started = std::time::Instant::now();
        let (res, updated_cookies, cookies_dirty) = self.rt_handle.block_on(async move {
            let mut cur_url = match Url::parse(&resolved_url) {
                Ok(u) => u,
                Err(e) => {
                    return (
                        Err(("E_PERMISSION".to_string(), e.to_string())),
                        cookies_local,
                        false,
                    )
                }
            };
            let mut cur_method = method;
            let mut cur_body = body_bytes;
            let mut dirty = false;

            for hop in 0..=6 {
                if !compat_allows_url(&plugin_id, &policy, cur_url.as_str()) {
                    return (
                        Err((
                            "E_PERMISSION".to_string(),
                            crate::security::format_unauth_domain_error(
                                &policy,
                                &plugin_id,
                                cur_url.as_str(),
                                format!("跳转目标不在域名白名单内：{}", cur_url),
                            ),
                        )),
                        cookies_local,
                        dirty,
                    );
                }
                let mut builder = client
                    .request(cur_method.clone(), cur_url.clone())
                    .timeout(std::time::Duration::from_millis(timeout_ms));

                let mut caller_cookie: Option<String> = None;
                for (k, v) in &req_headers {
                    if k.eq_ignore_ascii_case("cookie") {
                        caller_cookie = Some(v.clone());
                    } else {
                        builder = builder.header(k.as_str(), v.as_str());
                    }
                }
                let jar_cookie = cookie_header_for_url(&cookies_local, &cur_url, &share_rules);
                let mut combined_parts: Vec<String> = Vec::new();
                let mut seen_names: HashSet<String> = HashSet::new();
                if let Some(jc) = jar_cookie {
                    for piece in jc.split(';') {
                        let p = piece.trim();
                        if let Some((k, _)) = p.split_once('=') {
                            seen_names.insert(k.trim().to_string());
                        }
                        if !p.is_empty() {
                            combined_parts.push(p.to_string());
                        }
                    }
                }
                for (ek, ev) in &extra_cookies {
                    if !seen_names.contains(ek) {
                        seen_names.insert(ek.clone());
                        combined_parts.push(format!("{}={}", ek, ev));
                    }
                }
                if let Some(cc) = caller_cookie {
                    for piece in cc.split(';') {
                        let p = piece.trim();
                        if let Some((k, _)) = p.split_once('=') {
                            if !seen_names.contains(k.trim()) {
                                seen_names.insert(k.trim().to_string());
                                combined_parts.push(p.to_string());
                            }
                        }
                    }
                }
                if !combined_parts.is_empty() {
                    builder = builder.header("Cookie", combined_parts.join("; "));
                }
                if let Some(ref b) = cur_body {
                    builder = builder.body(b.clone());
                }

                let resp = match builder.send().await {
                    Ok(r) => r,
                    Err(e) => {
                        let pair = if e.is_timeout() {
                            ("E_TIMEOUT".to_string(), format!("请求超时：{}", e))
                        } else {
                            ("E_NETWORK".to_string(), format!("网络请求失败：{}", e))
                        };
                        return (Err(pair), cookies_local, dirty);
                    }
                };

                if parse_and_store_set_cookies(&mut cookies_local, resp.headers(), &cur_url) {
                    dirty = true;
                }

                let status = resp.status().as_u16();
                if follow && matches!(status, 301 | 302 | 303 | 307 | 308) && hop < 6 {
                    if let Some(loc) = resp
                        .headers()
                        .get(reqwest::header::LOCATION)
                        .and_then(|v| v.to_str().ok())
                    {
                        if let Ok(next_url) = cur_url.join(loc) {
                            if matches!(status, 301 | 302 | 303) {
                                cur_method = reqwest::Method::GET;
                                cur_body = None;
                            }
                            cur_url = next_url;
                            continue;
                        }
                    }
                }

                let final_url = resp.url().to_string();
                let mut resp_headers = serde_json::Map::new();
                for (k, v) in resp.headers() {
                    if let Ok(vs) = v.to_str() {
                        let kl = k.as_str().to_ascii_lowercase();
                        if kl == "set-cookie" {
                            if let Some(Value::String(prev)) = resp_headers.get(&kl) {
                                resp_headers.insert(kl, json!(format!("{}\n{}", prev, vs)));
                            } else {
                                resp_headers.insert(kl, json!(vs));
                            }
                        } else {
                            resp_headers.insert(kl, json!(vs));
                        }
                    }
                }
                let bytes = match resp.bytes().await {
                    Ok(b) => b,
                    Err(e) => {
                        return (
                            Err(("E_NETWORK".to_string(), e.to_string())),
                            cookies_local,
                            dirty,
                        )
                    }
                };
                (sink)(
                    &plugin_id,
                    "INFO",
                    &format!(
                        "{} {} -> {} ({}ms)",
                        method_str,
                        final_url.chars().take(72).collect::<String>(),
                        status,
                        started.elapsed().as_millis()
                    ),
                );
                let body_val = match response_type.as_str() {
                    "json" => serde_json::from_slice(&bytes).unwrap_or(Value::Null),
                    "base64" => json!(encode_bytes(&bytes, Some("base64")).unwrap_or_default()),
                    _ => json!(String::from_utf8_lossy(&bytes).into_owned()),
                };
                return (
                    Ok(json!({
                        "status": status,
                        "url": final_url,
                        "headers": resp_headers,
                        "body": body_val
                    })),
                    cookies_local,
                    dirty,
                );
            }
            (
                Err(("E_NETWORK".to_string(), "重定向次数过多".to_string())),
                cookies_local,
                dirty,
            )
        });
        if cookies_dirty {
            self.cookies = updated_cookies;
            save_plugin_cookies(&storage_dir, &self.cookies, persist_session);
        }
        res
    }

    // ==================== guoapp 兼容源宿主能力 ====================

    fn compat_context(&self) -> Value {
        let Some(desc) = self.plugin.manifest.description.as_deref() else {
            return json!({});
        };
        let Some(raw) = desc.strip_prefix("idj-compat-context:") else {
            return json!({});
        };
        serde_json::from_str(raw).unwrap_or(json!({}))
    }

    fn compat_meta(&self, key: &str) -> Value {
        let ctx = self.compat_context();
        if key.is_empty() {
            return ctx;
        }
        if let Some(v) = ctx.get(key) {
            if !v.is_null() {
                return v.clone();
            }
        }
        match key {
            "source" => json!(self.plugin.manifest.name),
            "preferredSite" => ctx
                .get("manifest")
                .and_then(|m| m.get("baseUrl"))
                .cloned()
                .unwrap_or(Value::Null),
            _ => Value::Null,
        }
    }

    fn compat_id(&self, kind: &str, id: &str, key: &str) -> Value {
        let source = self
            .compat_meta("source")
            .as_str()
            .map(str::to_string)
            .unwrap_or_else(|| self.plugin.manifest.name.clone());
        let id = match kind {
            "chapter" => format!("{}:{}:{}", source, id, key),
            _ => format!("{}:{}", source, id),
        };
        json!(id)
    }

    /// 模块 host.fetch/fetchText → idj1 http.request，回包补成模块期望的形态。
    /// 模块方言的契约是「host.fetch 永远返回响应对象，不抛」：
    /// 源里写的是 `var r = host.fetch(...); if (r.status < 200) ...`，
    /// 一抛异常整条链路就死在 try/catch 外面。
    ///
    /// 所以「连接层失败」（DNS 解析不了、连不上、超时、重定向打转）不能当异常
    /// 往上冒 —— 那是「这次请求没成功」，等价于一个 status=0 的响应。
    /// 只有请求本身不合法（越权域名 / 参数错）才继续抛，那是源的 bug，
    /// 静默成 status=0 反而更难查。
    fn compat_fetch(&mut self, a: &Value) -> Result<Value, (String, String)> {
        let mut req = a.clone();
        let mut binary = false;
        if let Some(obj) = req.as_object_mut() {
            if let Some(timeout_ms) = obj.get("timeoutMs").cloned() {
                obj.insert("timeout".into(), timeout_ms);
            }
            if obj.get("noRedirect").and_then(|v| v.as_bool()).unwrap_or(false) {
                obj.insert("redirect".into(), json!("manual"));
            }
            // 模块方言的 `referer` / `userAgent` / `cookie` 是**顶层字段**（guoappxp
            // 侧车 `jsTextRequest` 的形状），而 `http_request` 只认 `headers`。
            // 不在这里翻译，模块设的请求头就整条丢掉 —— a123 的详情页
            // `/v/{slug}.html` 没有 Referer 直接 403，于是「列表 36 条、详情一条都没有」。
            // 显式写在 headers 里的同名键优先，不覆盖。
            for (field, header) in [
                ("referer", "Referer"),
                ("referrer", "Referer"),
                ("userAgent", "User-Agent"),
                ("user_agent", "User-Agent"),
                ("cookie", "Cookie"),
            ] {
                let Some(value) = obj
                    .get(field)
                    .and_then(|v| v.as_str())
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                else {
                    continue;
                };
                let headers = obj
                    .entry("headers".to_string())
                    .or_insert_with(|| json!({}));
                if let Some(map) = headers.as_object_mut() {
                    if !map.keys().any(|k| k.eq_ignore_ascii_case(header)) {
                        map.insert(header.to_string(), json!(value));
                    }
                }
                obj.remove(field);
            }
            if let Some(headers) = obj.get_mut("headers").and_then(|v| v.as_object_mut()) {
                for value in headers.values_mut() {
                    if let Some(first) = value.as_array().and_then(|arr| arr.first()).cloned() {
                        *value = first;
                    }
                }
            }
            binary = obj.get("binary").and_then(|v| v.as_bool()).unwrap_or(false);
            obj.insert(
                "responseType".into(),
                json!(if binary { "base64" } else { "text" }),
            );
            // 模块方言把请求体放在 data（或经 normalizeFetchOptions 从 body 转来）。
            // http_request 认 body；两个字段都接受时以 body 为准，避免重复设置。
            if obj.get("body").is_none() {
                if let Some(data) = obj.get("data").cloned() {
                    obj.insert("body".into(), data);
                }
            }
            // 模块方言的 anyStatus / limit / followRedirects 是模块运行时概念，
            // 这里不是 idj1 的字段，透传下去会干扰 http_request 的参数校验，
            // 统一摘掉（任何状态码都会正常返回 status，不会因为非 2xx 报错）。
            obj.remove("anyStatus");
            obj.remove("limit");
            obj.remove("followRedirects");
            obj.remove("data");
            if obj.get("method").and_then(|v| v.as_str()).is_some() {
                let upper = obj
                    .get("method")
                    .and_then(|v| v.as_str())
                    .unwrap_or("GET")
                    .to_ascii_uppercase();
                obj.insert("method".into(), json!(upper));
            }
        }
        // 模块方言的契约是「host.fetch 永远返回响应对象，不抛」：
        // 源里写的是 `var r = host.fetch(...); if (r.status < 200) ...`，
        // 一抛异常整条链路就死在 try/catch 外面。
        //
        // 所以「连接层失败」（DNS 解析不了、连不上、超时、重定向打转）不能当异常
        // 往上冒 —— 那是「这次请求没成功」，等价于一个 status=0 的响应。
        // 只有请求本身不合法（越权域名 / 参数错）才继续抛，那是源的 bug，
        // 静默成 status=0 反而更难查。
        let resp = match self.http_request(&req) {
            Ok(v) => v,
            Err(e) if fetch_error_is_degradable(&e.0, &e.1) => {
                return Ok(fetch_degraded_response(&req, binary, &e.1));
            }
            Err(e) => return Err(e),
        };
        let mut headers = serde_json::Map::new();
        if let Some(src) = resp.get("headers").and_then(|v| v.as_object()) {
            for (k, v) in src {
                headers.insert(k.clone(), json!(vec![v.clone()]));
            }
        }
        // binary 请求把 body 以 base64 交给 JS，由 normalizeFetchOptions 解回字节；
        // 文本请求原样返回字符串。
        Ok(json!({
            "status": resp.get("status").cloned().unwrap_or(json!(0)),
            "url": resp.get("url").cloned().unwrap_or(Value::Null),
            "headers": headers,
            "body": resp.get("body").cloned().unwrap_or(Value::Null),
            "binary": binary,
            "blocked": false,
            "oversized": false
        }))
    }

    /// 给 Python 宿主回调（`_idj_host.call`）用的执行器。
    ///
    /// 只克隆必要字段，**不借用 `self`**：`compat.pyCall` 全程持有 `&mut self`，
    /// 回调里再借一次会把借用检查器和 block_on 一起卡死。
    ///
    /// 为什么不让 shim 直接走 `urllib`：py 源里的 requests Session 会自动带
    /// cookie、走 `allow_redirects`、校验状态码——这些能力全靠宿主 HTTP 栈，
    /// 换成 urllib 就走不通（实测状态码恒 0，重定向不跟）。
    fn py_host_exec(&self) -> crate::compat::py::HostExec {
        let client = self.http_client.clone();
        let policy = self.policy.clone();
        let plugin_id = self.plugin.id.clone();
        let sink = self.log_sink.clone();
        let settings = self.plugin.settings.clone();
        std::sync::Arc::new(move |name: &str, args_json: &str| -> Value {
            let args: Value = serde_json::from_str(args_json).unwrap_or_else(|_| json!({}));
            if name == "inflate" {
                let kind = args.get("kind").and_then(|v| v.as_str()).unwrap_or("gzip");
                let raw = args.get("b64").and_then(|v| v.as_str()).unwrap_or("");
                let bytes = match decode_bytes(raw, Some("base64")) {
                    Ok(b) => b,
                    Err(e) => return json!({ "e": format!("inflate 解码失败：{}", e) }),
                };
                let out = match kind {
                    "gzip" => {
                        use std::io::Read;
                        let mut d = flate2::read::GzDecoder::new(bytes.as_slice());
                        let mut v = Vec::new();
                        d.read_to_end(&mut v).map(|_| v).map_err(|e| e.to_string())
                    }
                    "deflate" => {
                        use std::io::Read;
                        let mut d = flate2::read::ZlibDecoder::new(bytes.as_slice());
                        let mut v = Vec::new();
                        d.read_to_end(&mut v).map(|_| v).map_err(|e| e.to_string())
                    }
                    other => Err(format!("不支持的压缩格式：{}", other)),
                };
                return match out {
                    Ok(v) => json!({ "v": crate::crypto_host::encode_bytes(&v, Some("base64")).unwrap_or_default() }),
                    Err(e) => json!({ "e": e }),
                };
            }
            // ---- cipher / hash / rsa ----
            // `shared/tvbox/py/ios_site/Crypto` 是纯 Python 的 pycryptodome 替身，
            // 它自己不做分组运算，全部转给宿主：
            //   Crypto/Cipher/_modes.py  -> `call("cipher", alg, mode, pad, encrypt, keyB64, ivB64?, dataB64)`
            //   Crypto/Hash/_base.py     -> `call("hash", alg, b64)`（返回 **hex**，不是 base64）
            //   Crypto/PublicKey/RSA.py  -> `call("rsa", op, ...)`
            // 桌面端 py 桥以前只认 http/inflate，于是红果这类一取流就
            // `cipher: 本地模式不支持宿主调用：cipher`，本机 /hg.mp4 直接 502，
            // 播放器拿到的响应体是错误文本 —— 报的就是 `Failed to recognize file format`。
            if name == "cipher" {
                let b64 = |k: &str| -> Result<Vec<u8>, String> {
                    match args.get(k).and_then(|v| v.as_str()) {
                        Some(s) if !s.is_empty() => decode_bytes(s, Some("base64")),
                        _ => Ok(Vec::new()),
                    }
                };
                let alg = args.get("alg").and_then(|v| v.as_str()).unwrap_or("aes");
                let mode = args.get("mode").and_then(|v| v.as_str()).unwrap_or("cbc");
                let encrypt = args.get("encrypt").and_then(|v| v.as_bool()).unwrap_or(true);
                let pad = args.get("pad").and_then(|v| v.as_str()).unwrap_or("pkcs7");
                let key = match b64("keyB64") {
                    Ok(v) => v,
                    Err(e) => return json!({ "e": format!("cipher key 解码失败：{}", e) }),
                };
                let iv = match b64("ivB64") {
                    Ok(v) => if v.is_empty() { None } else { Some(v) },
                    Err(e) => return json!({ "e": format!("cipher iv 解码失败：{}", e) }),
                };
                let data = match b64("dataB64") {
                    Ok(v) => v,
                    Err(e) => return json!({ "e": format!("cipher data 解码失败：{}", e) }),
                };
                if !alg.eq_ignore_ascii_case("aes") {
                    return json!({ "e": format!("py 源只接入了 AES 分组算法，收到 {}", alg) });
                }
                let padding = !(pad.eq_ignore_ascii_case("none") || pad.eq_ignore_ascii_case("zero"));
                return match aes_crypt_aad(encrypt, mode, &key, iv.as_deref(), &data, padding, None) {
                    Ok(out) => {
                        json!({ "v": encode_bytes(&out, Some("base64")).unwrap_or_default() })
                    }
                    Err(e) => json!({ "e": e }),
                };
            }
            if name == "hash" {
                let alg = args.get("alg").and_then(|v| v.as_str()).unwrap_or("md5");
                let data = match args
                    .get("b64")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| "hash 缺少 b64".to_string())
                    .and_then(|s| decode_bytes(s, Some("base64")))
                {
                    Ok(v) => v,
                    Err(e) => return json!({ "e": e }),
                };
                return match hash_bytes(alg, &data) {
                    // ABI 约定这一支返回 hex（`bytes.fromhex(call("hash", …))`）。
                    Ok(v) => json!({ "v": v.iter().map(|b| format!("{:02x}", b)).collect::<String>() }),
                    Err(e) => json!({ "e": e }),
                };
            }
            if name == "rsa" {
                let op = args.get("op").and_then(|v| v.as_str()).unwrap_or("encrypt");
                let key = args.get("key").and_then(|v| v.as_str()).unwrap_or("");
                let data = match args
                    .get("dataB64")
                    .and_then(|v| v.as_str())
                    .map(|s| decode_bytes(s, Some("base64")))
                    .transpose()
                {
                    Ok(v) => v.unwrap_or_default(),
                    Err(e) => return json!({ "e": e }),
                };
                let pad = args.get("pad").and_then(|v| v.as_str()).unwrap_or("pkcs1");
                return match op {
                    "verify" => {
                        let sig = match args
                            .get("sigB64")
                            .and_then(|v| v.as_str())
                            .map(|s| decode_bytes(s, Some("base64")))
                            .transpose()
                        {
                            Ok(v) => v.unwrap_or_default(),
                            Err(e) => return json!({ "e": e }),
                        };
                        let hash = args.get("hash").and_then(|v| v.as_str()).unwrap_or("sha256");
                        match rsa_verify(key, &data, &sig, hash) {
                            Ok(ok) => json!({ "v": ok }),
                            Err(e) => json!({ "e": e }),
                        }
                    }
                    "encrypt" => match rsa_encrypt(key, &data, pad.eq_ignore_ascii_case("oaep")) {
                        Ok(v) => json!({ "v": encode_bytes(&v, Some("base64")).unwrap_or_default() }),
                        Err(e) => json!({ "e": e }),
                    },
                    other => json!({ "e": format!("py 源未接入的 RSA 操作：{}", other) }),
                };
            }

            if name != "http" {
                return json!({ "e": format!("宿主不支持的回调：{}", name) });
            }

            let url = args.get("url").and_then(|v| v.as_str()).unwrap_or("");
            if !compat_allows_url(&plugin_id, &policy, url) {
                (sink)(
                    &plugin_id,
                    "WARN",
                    &format!("py 源拦截越权请求: {}", url),
                );
                return json!({
                    "e": crate::security::format_unauth_domain_error(
                        &policy,
                        &plugin_id,
                        url,
                        format!("域名未在 permissions.http 中声明：{}", url),
                    )
                });
            }
            let method_str = args
                .get("method")
                .and_then(|v| v.as_str())
                .unwrap_or("GET")
                .to_ascii_uppercase();
            let method =
                reqwest::Method::from_bytes(method_str.as_bytes()).unwrap_or(reqwest::Method::GET);
            let timeout_ms = args
                .get("timeout")
                .and_then(|v| v.as_u64())
                .unwrap_or(25_000)
                .clamp(1_000, 55_000);
            let follow = args
                .get("redirect")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            let body: Option<Vec<u8>> = args
                .get("bodyB64")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .and_then(|s| decode_bytes(s, Some("base64")).ok());
            let headers = args.get("headers").cloned().unwrap_or_else(|| json!({}));

            // 全部 move 进来：async 块要跨线程跑，不能借用外层局部变量。
            let settings_in = settings.clone();
            let client_in = client.clone();
            let policy_in = policy.clone();
            let url_in = url.to_string();
            let headers_in = headers.clone();
            let plugin_id_in = plugin_id.clone();
            let run = async move {
                let policy = policy_in;
                let client = client_in;
                let settings = settings_in;
                let headers = headers_in;
                let plugin_id_in = plugin_id_in;
                let follow = follow;
                let timeout_ms = timeout_ms;
                let body = body;
                let method = method;
                let mut cur_url = Url::parse(&url_in).map_err(|e| e.to_string())?;
                let mut cur_method = method;
                let mut cur_body = body;
                for _hop in 0..=6 {
                    if !compat_allows_url(&plugin_id_in, &policy, cur_url.as_str()) {
                        return Err(format!("跳转目标不在域名白名单内：{}", cur_url));
                    }
                    let mut builder = client
                        .request(cur_method.clone(), cur_url.clone())
                        .timeout(std::time::Duration::from_millis(timeout_ms));
                    if let Some(obj) = headers.as_object() {
                        for (k, v) in obj {
                            let raw = v.as_str().map(str::to_string).unwrap_or_else(|| v.to_string());
                            builder = builder.header(
                                k.as_str(),
                                substitute_secrets(&raw, &settings),
                            );
                        }
                    }
                    if let Some(b) = cur_body.clone() {
                        builder = builder.body(b);
                    }
                    let resp = builder.send().await.map_err(|e| e.to_string())?;
                    let status = resp.status().as_u16();
                    if follow && matches!(status, 301 | 302 | 303 | 307 | 308) {
                        if let Some(loc) = resp.headers().get(reqwest::header::LOCATION) {
                            if let Ok(text) = loc.to_str() {
                                if let Ok(next) = cur_url.join(text) {
                                    if matches!(status, 301 | 302 | 303) {
                                        cur_method = reqwest::Method::GET;
                                        cur_body = None;
                                    }
                                    cur_url = next;
                                    continue;
                                }
                            }
                        }
                    }
                    let final_url = resp.url().to_string();
                    let mut hmap = serde_json::Map::new();
                    for (k, v) in resp.headers().iter() {
                        let key = k.as_str().to_string();
                        let val = v.to_str().unwrap_or("").to_string();
                        match hmap.get_mut(&key) {
                            Some(Value::Array(arr)) => arr.push(json!(val)),
                            Some(existing) => {
                                let prev = existing.clone();
                                hmap.insert(key, json!([prev, val]));
                            }
                            None => {
                                hmap.insert(key, json!([val]));
                            }
                        }
                    }
                    let bytes = resp.bytes().await.map_err(|e| e.to_string())?;
                    return Ok(json!({
                        "status": status,
                        "code": status,
                        "url": final_url,
                        "headers": hmap,
                        "body": crate::crypto_host::encode_bytes(&bytes, Some("base64")).unwrap_or_default(),
                    }));
                }
                Err("跳转次数过多".to_string())
            };
            // 嵌套 block_on 会直接 panic（调用链本身已经在 tokio runtime 里）。
            // 用独立线程跑阻塞，拿到结果再返回。
            let handle = std::thread::spawn(move || {
                match tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                {
                    Ok(local) => local.block_on(run),
                    Err(e) => Err(format!("建临时 runtime 失败：{}", e)),
                }
            });
            match handle.join() {
                Ok(Ok(v)) => json!({ "v": v }),
                Ok(Err(e)) => json!({ "e": e }),
                Err(_) => json!({ "e": "http 执行线程 panic" }),
            }
        })
    }

    fn compat_py_call(&mut self, a: &Value) -> Result<Value, (String, String)> {
        let path = a.get("path").and_then(|v| v.as_str()).unwrap_or("");
        let request = a.get("request").cloned().unwrap_or_else(|| json!({}));
        if path.is_empty() {
            return Err(("E_PY_PATH".into(), "py 源脚本路径为空".into()));
        }
        let exe_dir = current_exe_dir();
        let python = crate::compat::py::resolve_python(&exe_dir).ok_or_else(|| {
            (
                "E_PY_UNSUPPORTED".into(),
                "本版本未包含 Python 运行时。请设置 IDJ_PYTHON 指向 python 可执行文件，或使用带 py 宿主的构建。".into(),
            )
        })?;
        let host_script = crate::compat::py::resolve_host_script(&exe_dir).ok_or_else(|| {
            (
                "E_PY_UNSUPPORTED".into(),
                "找不到 idj_py_host.py。请设置 IDJ_PY_HOST 指向宿主脚本。".into(),
            )
        })?;
        let tvbox = crate::compat::py::resolve_tvbox_py(&exe_dir);
        // py 源的网络请求走 `_idj_host.call("http", ...)` 回调。执行器必须在
        // 首次 call 之前注入，否则 py 源只能拿到本地算出来的分类，
        // 列表 / 详情 / 播放全部失败（现象就是「只显示分类」）。
        let exec = self.py_host_exec();
        if self.py.is_none() {
            self.py = Some(PyHostClient::start(&python, &host_script, tvbox.as_deref())?);
        }
        let client = self.py.as_ref().expect("py client just initialized").clone();
        if client.needs_host_exec() {
            client.set_host_exec(exec);
        }
        // 同一个 py 进程还要接 `/proxy?...&do=py` 的 localProxy 回调，
        // 把地址和脚本路径登记进代理层（重复注册是幂等的）。
        crate::proxy::register_py_local_proxy(client.clone(), path.to_string());
        match client.call(path, request) {
            Ok(v) => Ok(v),
            Err(err) => {
                // 进程级错误（崩溃/超时）丢掉旧进程，下次重新拉起。
                if err.0.starts_with("E_PY_") {
                    crate::proxy::unregister_py_local_proxy();
                    self.py = None;
                }
                Err(err)
            }
        }
    }

    fn compat_xbpq(&mut self, a: &Value) -> Result<Value, (String, String)> {
        let rule = a.get("rule").and_then(|v| v.as_str()).unwrap_or("");
        if rule.trim().is_empty() {
            return Err(("E_XBPQ".into(), "XBPQ 规则为空".into()));
        }
        let name = a.get("name").and_then(|v| v.as_str()).unwrap_or("兼容源");
        let key = crate::compat::ids::short_hash(rule);
        let exe_dir = current_exe_dir();
        let ctx = self.compat_context();
        let data_dir = ctx
            .get("dataDir")
            .and_then(|v| v.as_str())
            .map(PathBuf::from)
            .unwrap_or_else(|| self.storage_dir.clone());
        let source = crate::compat::sidecar::ensure_source(
            self.rt_handle.clone(),
            &exe_dir,
            &data_dir,
            &key,
            name,
            rule,
        )?;
        let action = a.get("action").and_then(|v| v.as_str()).unwrap_or("");
        let mut payload = serde_json::Map::new();
        payload.insert("action".into(), json!(action));
        payload.insert("source".into(), json!(source));
        payload.insert("force".into(), json!(true));
        match action {
            "categories" => {}
            "catalog" => {
                if let Some(v) = a.get("page") { payload.insert("page".into(), v.clone()); }
                if let Some(v) = a.get("category") { payload.insert("category".into(), v.clone()); }
                if let Some(v) = a.get("query") { payload.insert("query".into(), v.clone()); }
            }
            "detail" => {
                if let Some(v) = a.get("drama") { payload.insert("drama".into(), v.clone()); }
            }
            "resolve" | "fallback" | "selectRoute" => {
                for field in ["drama", "chapter", "index", "quality", "session", "route"] {
                    if let Some(v) = a.get(field) {
                        payload.insert(field.into(), v.clone());
                    }
                }
            }
            _ => return Err(("E_XBPQ".into(), format!("不支持的侧车动作 {}", action))),
        }
        crate::compat::sidecar::call_action(
            self.rt_handle.clone(),
            &exe_dir,
            &data_dir,
            Value::Object(payload),
        )
    }
}

fn current_exe_dir() -> PathBuf {
    std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(Path::to_path_buf))
        .unwrap_or_else(|| PathBuf::from("."))
}

/// Converts `export default { ... }` single-file idj1 script into an evaluable expression returning the default object.
fn wrap_idj1_script(script: &str) -> String {
    let rewritten = script.replace("export default", "const __idj_export =");
    format!(
        "(function(){{\n'use strict';\nconst module = {{ exports: {{}} }}; const exports = module.exports;\n{}\nreturn typeof __idj_export !== 'undefined' ? __idj_export : module.exports;\n}})()",
        rewritten
    )
}

/// Executes a single idj1 plugin method (`home`, `category`, `search`, `detail`, `play`, `pages`, `danmaku`) inside an isolated QuickJS runtime on a dedicated blocking thread.
pub async fn invoke_idj1(
    plugin: InstalledPlugin,
    script: String,
    storage_dir: PathBuf,
    method: String,
    arg: Value,
    log_sink: LogSink,
) -> Result<Value, (String, String)> {
    let rt_handle = tokio::runtime::Handle::current();
    tokio::task::spawn_blocking(move || {
        let storage_path = storage_dir.join("storage.json");
        let kv: HashMap<String, Value> = std::fs::read(&storage_path)
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default();

        let cookies = load_plugin_cookies(&storage_dir);

        let mut all_domains = plugin.manifest.permissions.http.clone();
        all_domains.extend(plugin.extra_domains.clone());
        let policy = DomainPolicy::new(&all_domains);

        let http_client = crate::net_proxy::apply_proxy_policy(
            reqwest::Client::builder().redirect(reqwest::redirect::Policy::none()),
        )
        .build()
        .map_err(|e| ("E_INTERNAL".to_string(), e.to_string()))?;
        let direct_client = reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .map_err(|e| ("E_INTERNAL".to_string(), e.to_string()))?;

        let bridge = Arc::new(Mutex::new(HostBridgeState {
            plugin: plugin.clone(),
            storage_dir,
            storage_path,
            kv,
            cookies,
            policy,
            html: HtmlSession::default(),
            requests_count: 0,
            http_client,
            direct_client,
            rt_handle,
            log_sink,
            py: None,
        }));

        let runtime = Runtime::new().map_err(|e| ("E_INTERNAL".into(), e.to_string()))?;
        runtime.set_memory_limit(64 * 1024 * 1024);
        runtime.set_max_stack_size(2 * 1024 * 1024);
        let ctx = Context::full(&runtime).map_err(|e| ("E_INTERNAL".into(), e.to_string()))?;

        ctx.with(|ctx| -> Result<(), (String, String)> {
            let bridge_clone = bridge.clone();
            let host_fn = Function::new(ctx.clone(), move |name: String, args_json: String| -> String {
                let res = bridge_clone.lock().handle(&name, &args_json);
                match res {
                    Ok(v) => json!({ "__idj_val": v }).to_string(),
                    Err((code, message)) => {
                        json!({ "__idj_err": true, "code": code, "message": message }).to_string()
                    }
                }
            })
            .map_err(|e| ("E_INTERNAL".to_string(), e.to_string()))?;

            ctx.globals()
                .set("__host", host_fn)
                .map_err(|e| ("E_INTERNAL".to_string(), e.to_string()))?;

            // Disable eval / Function constructor in idj1 sandbox
            let _: () = ctx
                .eval(IDJ1_PRELUDE)
                .map_err(|e| ("E_INTERNAL".to_string(), format!("Prelude 错误：{}", e)))?;

            let wrapped = wrap_idj1_script(&script);
            let module_val: rquickjs::Value = ctx
                .eval(wrapped.as_str())
                .map_err(|e| extract_js_error(&ctx, e))?;

            ctx.globals()
                .set("__idj_mod", module_val)
                .map_err(|e| ("E_INTERNAL".to_string(), e.to_string()))?;

            let arg_str = serde_json::to_string(&arg).unwrap_or_else(|_| "{}".into());
            let call_driver = format!(
                r#"
                globalThis.__idj_done = false;
                globalThis.__idj_out = null;
                globalThis.__idj_fail = null;
                (async function() {{
                  try {{
                    const mod = globalThis.__idj_mod;
                    if (typeof mod.init === 'function') {{ await mod.init({{}}); }}
                    const fn = mod[{method}];
                    if (typeof fn !== 'function') {{
                      throw host.error('E_UNSUPPORTED', '插件未实现 ' + {method});
                    }}
                    const res = await fn({arg});
                    globalThis.__idj_out = JSON.stringify(res === undefined ? null : res);
                  }} catch (e) {{
                    globalThis.__idj_fail = JSON.stringify({{
                      code: (e && e.code) ? String(e.code) : 'E_INTERNAL',
                      message: (e && e.message) ? String(e.message) : String(e)
                    }});
                  }} finally {{
                    globalThis.__idj_done = true;
                  }}
                }})();
                "#,
                method = serde_json::to_string(&method).unwrap(),
                arg = arg_str
            );

            let _: rquickjs::Value = ctx
                .eval(call_driver.as_str())
                .map_err(|e| extract_js_error(&ctx, e))?;
            Ok(())
        })?;

        // Drive QuickJS microtask/promise queue outside `ctx.with` to avoid RefCell re-borrow.
        while runtime.is_job_pending() {
            let _ = runtime.execute_pending_job();
        }

        ctx.with(|ctx| -> Result<Value, (String, String)> {
            let fail_val: rquickjs::Value = ctx
                .globals()
                .get("__idj_fail")
                .unwrap_or(rquickjs::Value::new_null(ctx.clone()));
            if let Some(fail_s) = fail_val.as_string().and_then(|s| s.to_string().ok()) {
                if let Ok(fj) = serde_json::from_str::<Value>(&fail_s) {
                    return Err((
                        fj.get("code")
                            .and_then(|v| v.as_str())
                            .unwrap_or("E_INTERNAL")
                            .to_string(),
                        fj.get("message")
                            .and_then(|v| v.as_str())
                            .unwrap_or("插件执行失败")
                            .to_string(),
                    ));
                }
            }

            let out_val: rquickjs::Value = ctx
                .globals()
                .get("__idj_out")
                .unwrap_or(rquickjs::Value::new_null(ctx.clone()));
            let out_s = out_val
                .as_string()
                .and_then(|s| s.to_string().ok())
                .unwrap_or_else(|| "null".to_string());
            serde_json::from_str(&out_s).map_err(|e| ("E_PARSE".to_string(), e.to_string()))
        })
    })
    .await
    .map_err(|e| ("E_INTERNAL".to_string(), format!("沙箱线程异常：{}", e)))?
}

fn extract_js_error<'js>(ctx: &rquickjs::Ctx<'js>, err: rquickjs::Error) -> (String, String) {
    let exc = ctx.catch();
    if let Some(obj) = exc.as_object() {
        let code: String = obj.get("code").unwrap_or_else(|_| "E_INTERNAL".to_string());
        let msg: String = obj.get("message").unwrap_or_else(|_| format!("{}", err));
        return (code, msg);
    }
    ("E_INTERNAL".to_string(), format!("{}", err))
}

#[cfg(test)]
mod fetch_contract_tests {
    use super::*;

    #[test]
    fn connection_errors_degrade_but_source_bugs_propagate() {
        // 连接层失败：模块方言要求 host.fetch 回响应对象而不是抛。
        assert!(fetch_error_is_degradable("E_NETWORK", "dns error"));
        assert!(fetch_error_is_degradable("E_TIMEOUT", "timed out"));
        // 源自己的错：越权域名、参数错、限流。这些静默成 status=0 会让
        // 「源写错了」看起来像「网络偶发失败」，必须抛。
        assert!(!fetch_error_is_degradable("E_PERMISSION", "域名未授权"));
        assert!(!fetch_error_is_degradable("E_PARSE", "地址无效"));
        assert!(!fetch_error_is_degradable("E_RATE_LIMIT", "超过 60 次"));
        assert!(!fetch_error_is_degradable("E_INTERNAL", "boom"));
    }

    #[test]
    fn degraded_response_keeps_status_numeric_and_carries_error() {
        let resp = fetch_degraded_response(
            &json!({ "url": "http://probe.invalid/probe" }),
            false,
            "网络请求失败：dns error",
        );
        // status 必须是数字：模块拿它做 `status < 200`，undefined 会让
        // 失败被当成成功。
        assert_eq!(resp["status"].as_i64(), Some(0), "status 必须是数字 0");
        assert_eq!(resp["blocked"], json!(false), "blocked 必须是布尔");
        assert_eq!(resp["body"].as_str(), Some(""), "body 必须是空字符串");
        assert_eq!(
            resp["url"].as_str(),
            Some("http://probe.invalid/probe"),
            "url 要原样带回去，源侧靠它判断是哪个请求失败"
        );
        assert!(
            resp["error"].as_str().map(str::is_empty) == Some(false),
            "必须带 error，否则源侧完全看不到原因"
        );
    }
}
