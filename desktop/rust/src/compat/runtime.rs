//! 兼容源执行层：把四类方言脚本转译成 idj1 方言，注册成虚拟插件，
//! 从而让兼容源复用 iDuanJu 现有的 `plugin.home/category/detail/play` 播放链路。
//!
//! 设计要点见 `docs/guoapp-compat/ADAPTER_ZH.md`。本模块只生成**脚本文本**
//! （纯函数，可单测）；真正的落盘与注册在 `state/compat.rs`。
//!
//! 各方言映射：
//! - JS 源（CatPawOpen）：`var spider={home,category,detail,play,search}` → idj1
//! - 小果模块：`module.exports={categories,catalogPage,detail,resolveMedia,search}` → idj1
//! - PY 源（TVBox）：不在这里转译，虚拟插件脚本通过 `__host.callPy` 转调 Python 子进程
//! - XBPQ 规则：虚拟插件脚本通过 `__host.callXbpq` 转调 Go 侧车规则引擎

/// 虚拟插件 id 前缀。必须是反向域名格式（≥3 段、小写、点分隔）以通过
/// `security::validate_manifest`；兼容源原始 id 里的冒号/中文都不能直接做插件 id。
pub const VIRTUAL_ID_PREFIX: &str = "app.idj.compat";

/// 把兼容源 id（`js:xxx` / `py:xxx` / `xbpq:xxx` / `guoapp:xxx`）映射成稳定的
/// 反向域名式虚拟插件 id：`app.idj.compat.<16 位十六进制>`。
/// 用 sha256 取前 8 字节，保证同一源每次映射一致、不同源不碰撞。
pub fn virtual_plugin_id(compat_id: &str) -> String {
    use sha2::{Digest, Sha256};
    let digest = Sha256::digest(compat_id.as_bytes());
    let hex = hex::encode(&digest[..8]);
    format!("{}.{}", VIRTUAL_ID_PREFIX, hex)
}

/// CatPawOpen spider → idj1 的适配前缀。注入 fetch/global 变量，脚本本体随后拼接。
const CATPAW_PRELUDE: &str = r#"
'use strict';
// ---- CatPawOpen → idj1 适配层 ----
// CatPawOpen 脚本使用全局 fetch / jina / req；这里用 host.http 提供等价能力。
function __queryString(o) {
  if (!o) return '';
  const usp = [];
  for (const k of Object.keys(o)) {
    const v = o[k];
    if (v === undefined || v === null) continue;
    if (Array.isArray(v)) { for (const x of v) usp.push(encodeURIComponent(k) + '=' + encodeURIComponent(String(x))); }
    else usp.push(encodeURIComponent(k) + '=' + encodeURIComponent(String(v)));
  }
  return usp.join('&');
}
function __makeHeaders(h) {
  const out = {};
  if (h) for (const k of Object.keys(h)) out[k] = String(h[k]);
  return out;
}
async function __fetchImpl(url, opts) {
  opts = opts || {};
  let u = String(url);
  if (opts.params) u += (u.indexOf('?') >= 0 ? '&' : '?') + __queryString(opts.params);
  const r = await host.http.request({
    url: u,
    method: opts.method || 'GET',
    headers: __makeHeaders(opts.headers),
    body: opts.body,
    responseType: 'text'
  });
  const text = (typeof r.body === 'string') ? r.body : JSON.stringify(r.body == null ? '' : r.body);
  return {
    ok: r.status >= 200 && r.status < 300,
    status: r.status,
    url: r.url || u,
    headers: r.headers || {},
    text: async () => text,
    json: async () => { try { return typeof r.body === 'string' ? JSON.parse(r.body) : r.body; } catch (e) { return null; } }
  };
}
globalThis.fetch = __fetchImpl;
// 常见 CatPawOpen 全局别名
globalThis.jina = async (u, o) => (await __fetchImpl(u, o)).text();
globalThis.req = async (u, o) => (await __fetchImpl(u, o)).text();
"#;

/// idj1 导出尾巴：把 spider 的 5 个方法映射成 idj1 的 home/category/detail/play/search。
const CATPAW_TAIL: &str = r#"
// ---- spider → idj1 出口 ----
const __spider = (typeof spider !== 'undefined') ? spider : (typeof module !== 'undefined' ? module.exports : null);
function __catRows(v) {
  if (!v) return [];
  if (Array.isArray(v)) return v;
  if (Array.isArray(v.list)) return v.list;
  if (Array.isArray(v.results)) return v.results;
  return [];
}
function __cell(row, names) {
  for (const n of names) if (row[n] !== undefined && row[n] !== null && String(row[n]) !== '') return String(row[n]);
  return '';
}
function __catId(x) { return __cell(x, ['type_id','id','cateId','tid']); }
function __catName(x) { return __cell(x, ['type_name','name','title','cateName']); }
function __vodId(x) { return __cell(x, ['vod_id','id','videoid','video_id']); }
function __vodName(x) { return __cell(x, ['vod_name','title','name','vod_title']); }
function __vodPic(x) { return __cell(x, ['vod_pic','pic','cover','poster','img']); }
function __vodRemarks(x) { return __cell(x, ['vod_remarks','remarks','note','subtitle','desc']); }
// "第1集$url#第2集$url" → [{name,id}]；也兼容 "url,url" 纯地址列表
function __playUrlToEpisodes(raw) {
  const s = String(raw == null ? '' : raw);
  const out = [];
  const parts = s.split('#');
  for (let i = 0; i < parts.length; i++) {
    const p = parts[i].trim();
    if (!p) continue;
    const dollar = p.indexOf('$');
    let name, url;
    if (dollar >= 0) { name = p.slice(0, dollar).trim(); url = p.slice(dollar + 1).trim(); }
    else { name = '第' + (out.length + 1) + '集'; url = p; }
    if (!url) continue;
    out.push({ id: url, name: name || ('第' + (out.length + 1) + '集') });
  }
  return out;
}
function __playFrom(raw) { return String(raw == null ? '' : raw).split('#')[0].trim(); }
function __mapItems(v) {
  return __catRows(v).map((x, i) => {
    const id = __vodId(x) || ('item-' + i);
    const lines = [];
    const pf = __playFrom(x.vod_play_from || x.play_from || '');
    const eps = __playUrlToEpisodes(x.vod_play_url || x.play_url || '');
    if (eps.length) lines.push({ name: pf || '默认线路', episodes: eps });
    return {
      id: id,
      title: __vodName(x) || id,
      cover: __vodPic(x),
      remarks: __vodRemarks(x),
      lines: lines
    };
  });
}
async function __call(name, args) {
  if (!__spider || typeof __spider[name] !== 'function') {
    throw host.error('E_UNSUPPORTED', '脚本未实现 ' + name);
  }
  return await __spider[name].apply(__spider, args);
}
const __idj_export = {
  home: async function () {
    const raw = await __call('home', [{}, '']);
    const cats = __catRows(raw).map((x) => ({
      id: __catId(x),
      name: __catName(x),
      isHome: true
    })).filter((c) => c.id && c.name);
    return { categories: cats, items: [] };
  },
  category: async function (args) {
    const a = args || {};
    const raw = await __call('category', [String(a.id || ''), a.page || 1, {}, '']);
    const rows = raw && raw.list ? raw.list : __catRows(raw);
    return {
      items: __mapItems(rows),
      hasMore: !!(raw && raw.pagecount && (a.page || 1) < Number(raw.pagecount))
    };
  },
  search: async function (args) {
    const a = args || {};
    const raw = await __call('search', [String(a.keyword || ''), false, a.page || 1]);
    return { items: __mapItems(raw) };
  },
  detail: async function (args) {
    const a = args || {};
    const raw = await __call('detail', [String(a.id || '')]);
    const list = (raw && raw.list) ? raw.list : __catRows(raw);
    const first = list[0] || {};
    const pf = __playFrom(first.vod_play_from || first.play_from || '');
    const eps = __playUrlToEpisodes(first.vod_play_url || first.play_url || '');
    return {
      title: __vodName(first),
      cover: __vodPic(first),
      desc: __cell(first, ['vod_content','content','desc','description']),
      lines: eps.length ? [{ name: pf || '默认线路', episodes: eps }] : []
    };
  },
  play: async function (args) {
    const a = args || {};
    const ep = String(a.episodeId || '');
    const raw = await __call('play', [String(a.line || ''), ep, []]);
    if (raw && raw.parse === 1) {
      // 需要二次解析的源：交给 host 的通用解析器（若不存在则原样返回）
      if (typeof host.parsePlayUrl === 'function') {
        const parsed = await host.parsePlayUrl(ep);
        return { streams: [{ url: parsed.url || ep, headers: parsed.headers || {} }] };
      }
    }
    const url = raw ? String(raw.url || raw.playUrl || ep) : ep;
    return { streams: [{ url: url, headers: raw && raw.header ? __makeHeaders(raw.header) : {} }] };
  }
};
"#;

/// 把 CatPawOpen 源脚本转译成 idj1 方言脚本。
pub fn js_source_to_idj1(source: &str) -> String {
    let mut out = String::with_capacity(source.len() + CATPAW_PRELUDE.len() + CATPAW_TAIL.len());
    out.push_str(CATPAW_PRELUDE);
    out.push('\n');
    out.push_str(source);
    out.push('\n');
    out.push_str(CATPAW_TAIL);
    out
}

/// 生成一个可传给 `plugin.install_text` 的 .idjplugin archive JSON，
/// 把转译后的脚本注册成虚拟插件，从而复用现有播放链路。
///
/// - `compat_id`：兼容源原始 id（`js:xxx` 等）
/// - `name`：显示名
/// - `script`：转译后的 idj1 脚本
/// - `hosts`：脚本声明的域名白名单（从 meta.hosts 或脚本 URL 提取）
pub fn virtual_plugin_archive(compat_id: &str, name: &str, script: &str, hosts: &[String]) -> String {
    virtual_plugin_archive_with(compat_id, name, script, hosts, &serde_json::json!({}))
}

/// 带上下文的 archive：把兼容源信息塞进 `manifest.description`。
///
/// `InstalledPlugin` 已经会把 description 原样带进沙箱，宿主 `compat.meta`
/// 读它即可，不需要改持久化 schema，也不需要给 invoke_idj1 加参数。
pub fn virtual_plugin_archive_with(
    compat_id: &str,
    name: &str,
    script: &str,
    hosts: &[String],
    context: &serde_json::Value,
) -> String {
    use serde_json::json;
    let vpid = virtual_plugin_id(compat_id);
    let mut http = vec!["example.com".to_string()]; // validate_manifest 要求至少 1 个域名
    for h in hosts {
        let trimmed = h.trim().trim_start_matches("https://").trim_start_matches("http://");
        let host = trimmed.split('/').next().unwrap_or("").trim();
        if !host.is_empty() && !http.iter().any(|x| x == host) {
            http.push(host.to_string());
        }
    }
    let mut ctx = context.clone();
    if !ctx.is_object() {
        ctx = json!({});
    }
    let description = format!(
        "idj-compat-context:{}",
        serde_json::to_string(&ctx).unwrap_or_else(|_| "{}".into())
    );
    let archive = json!({
        "manifest": {
            "schema": 1,
            "id": vpid,
            "name": name.chars().take(40).collect::<String>(),
            "version": "1.0.0",
            "author": { "name": "兼容层" },
            "type": "shortdrama",
            "adult": false,
            "minAppVersion": "1.5",
            "entry": "main.js",
            "description": description,
            "permissions": { "http": http, "storage": true },
            "capabilities": ["home", "category", "detail", "play", "search"]
        },
        "files": { "main.js": script }
    });
    archive.to_string()
}

/// 四种兼容源共用的小工具。只依赖 idj1 已注入的 host，不引入外部库。
const COMMON_HELPERS: &str = r#"
// ---- 兼容源通用映射工具 ----
function __text(v) { return v === undefined || v === null ? '' : String(v); }
function __cell(row, names) {
  if (!row || typeof row !== 'object') return '';
  for (const n of names) if (row[n] !== undefined && row[n] !== null && __text(row[n]) !== '') return __text(row[n]);
  return '';
}
function __rows(v) {
  if (!v) return [];
  if (Array.isArray(v)) return v;
  if (Array.isArray(v.list)) return v.list;
  if (Array.isArray(v.items)) return v.items;
  if (Array.isArray(v.class)) return v.class;
  if (Array.isArray(v.categories)) return v.categories;
  if (Array.isArray(v.results)) return v.results;
  return [];
}
function __playFrom(raw) { return __text(raw).split('#')[0].trim(); }
function __episodes(raw) {
  const out = [];
  for (const part of __text(raw).split('#')) {
    const p = part.trim();
    if (!p) continue;
    const at = p.indexOf('$');
    const name = at >= 0 ? p.slice(0, at).trim() : ('第' + (out.length + 1) + '集');
    const url = at >= 0 ? p.slice(at + 1).trim() : p;
    if (url) out.push({ id: url, name: name || ('第' + (out.length + 1) + '集') });
  }
  return out;
}
function __linesFrom(raw) {
  const from = __playFrom(__cell(raw, ['vod_play_from', 'play_from', 'playFrom']));
  const eps = __episodes(__cell(raw, ['vod_play_url', 'play_url', 'playUrl']));
  const direct = __cell(raw, ['videoUrl', 'url', 'playUrl']);
  if (eps.length) return [{ name: from || '默认线路', episodes: eps }];
  if (direct) return [{ name: from || '默认线路', episodes: [{ id: direct, name: '正片' }] }];
  return [];
}
function __mapVod(raw) {
  const id = __cell(raw, ['sourceId', 'vod_id', 'id', 'videoid', 'video_id']);
  const lines = __linesFrom(raw);
  return {
    id: id,
    title: __cell(raw, ['title', 'vod_name', 'name', 'vod_title']) || id,
    cover: __cell(raw, ['cover', 'vod_pic', 'pic', 'poster', 'img']),
    desc: __cell(raw, ['desc', 'vod_content', 'content', 'description', 'intro']),
    remarks: __cell(raw, ['remarks', 'vod_remarks', 'note', 'badge']),
    lines: lines
  };
}
function __streams(raw, fallback) {
  const s = raw && typeof raw === 'object' ? raw : {};
  const url = __text(s.url || s.playUrl || s.streamUrl || fallback);
  const headers = {};
  if (s.headers && typeof s.headers === 'object') {
    for (const k of Object.keys(s.headers)) headers[k] = __text(s.headers[k]);
  }
  if (s.header && typeof s.header === 'object') {
    for (const k of Object.keys(s.header)) headers[k] = __text(s.header[k]);
  }
  if (s.referer) headers.Referer = __text(s.referer);
  if (s.userAgent || s.ua) headers['User-Agent'] = __text(s.userAgent || s.ua);
  if (s.cookie) headers.Cookie = __text(s.cookie);
  if (!url) return [];
  return [{
    url: url,
    headers: headers,
    key: __text(s.cencKey || s.hlsKey || s.decryptionKey || ''),
    playlist: __text(s.playlist || '')
  }];
}
function __route(obj) { return 'idj:' + encodeURIComponent(JSON.stringify(obj || {})); }
function __unroute(id) {
  const raw = __text(id);
  if (raw.indexOf('idj:') !== 0) return null;
  try { return JSON.parse(decodeURIComponent(raw.slice(4))); } catch (e) { return null; }
}
"#;

/// 小果模块 → idj1：模块导出 `module.exports = {categories, catalogPage, detail, resolveMedia, search}`。
/// 包脚本本体原样拼接，`module`/`exports` 由 wrap_idj1_script 提供。
pub fn module_source_to_idj1(source: &str, source_id: &str, manifest: &str, base_url: &str) -> String {
    let ctx = serde_json::json!({
        "source": source_id,
        "manifest": serde_json::from_str::<serde_json::Value>(manifest)
            .unwrap_or_else(|_| serde_json::json!({})),
        "baseUrl": base_url,
    });
    let mut out = String::with_capacity(source.len() + COMMON_HELPERS.len() + 3000);
    out.push_str("'use strict';\n");
    out.push_str(&format!("const __compat = {};\n", serde_json::to_string(&ctx).unwrap_or_default()));
    out.push_str(source);
    out.push('\n');
    out.push_str(COMMON_HELPERS);
    out.push_str(&format!(
        r#"
const __mod = (typeof module !== 'undefined' && module.exports) ? module.exports : {{}};
function __hasMod(n) {{ return __mod && typeof __mod[n] === 'function'; }}
function __modItem(raw) {{
  const d = raw && raw.drama ? raw.drama : (raw || {{}});
  const v = __mapVod(d);
  const total = Number(d.totalEpisode || d.total || d.episodes || 0) || 0;
  return {{ id: v.id || __text(d.sourceId || d.id), title: v.title, cover: v.cover,
            desc: v.desc, remarks: v.remarks, total: total, lines: v.lines }};
}}
const __idj_export = {{
  home: async function () {{
    const raw = __hasMod('categories') ? await __mod.categories() : [];
    const cats = __rows(raw).map((x) => ({{
      id: __cell(x, ['id', 'type_id', 'cateId']),
      name: __cell(x, ['name', 'type_name', 'cateName']),
      isHome: true
    }})).filter((c) => c.id && c.name);
    let items = [];
    if (__hasMod('catalogPage')) {{
      try {{
        const page = await __mod.catalogPage(1, cats.length ? cats[0].id : '');
        items = __rows(page).map(__modItem);
      }} catch (e) {{ items = []; }}
    }}
    return {{ categories: cats, items: items }};
  }},
  category: async function (args) {{
    const a = args || {{}};
    if (!__hasMod('catalogPage')) return {{ items: [], hasMore: false }};
    const raw = await __mod.catalogPage(Number(a.page) || 1, __text(a.id));
    const items = __rows(raw).map(__modItem);
    return {{ items: items, hasMore: !!(raw && raw.hasMore) }};
  }},
  search: async function (args) {{
    const a = args || {{}};
    if (!__hasMod('search')) return {{ items: [] }};
    const raw = await __mod.search(Number(a.page) || 1, __text(a.keyword));
    return {{ items: __rows(raw).map(__modItem) }};
  }},
  detail: async function (args) {{
    const a = args || {{}};
    if (!__hasMod('detail')) throw host.error('E_UNSUPPORTED', '模块未实现 detail');
    const raw = await __mod.detail(__text(a.id));
    const drama = (raw && raw.drama) ? raw.drama : {{}};
    const chapters = (raw && Array.isArray(raw.chapters)) ? raw.chapters : [];
    const lines = [{{ name: '默认线路', episodes: chapters.map((c, i) => ({{
      id: __cell(c, ['task']) || __route({{ drama: drama, chapter: c, index: i }}),
      name: __cell(c, ['title', 'name']) || ('第 ' + (i + 1) + ' 集'),
      rawId: __cell(c, ['id', 'currentEpisode']) || String(i + 1)
    }})) }}];
    return {{ title: __cell(drama, ['title', 'name']) || __text(a.id),
              cover: __cell(drama, ['cover', 'pic']),
              desc: __cell(drama, ['desc', 'intro', 'description']),
              lines: lines }};
  }},
  play: async function (args) {{
    const a = args || {{}};
    const ep = (typeof a.episodeId === 'object') ? a.episodeId : __unroute(a.episodeId);
    const fallback = __text(a.episodeId);
    if (!ep || !__hasMod('resolveMedia')) {{
      return {{ streams: __streams(null, fallback) }};
    }}
    const raw = await __mod.resolveMedia({{ drama: ep.drama, chapter: ep.chapter, index: ep.index || 0 }});
    return {{ streams: __streams(raw, fallback) }};
  }}
}};
"#
    ));
    out
}

/// py: 源 → idj1。真实执行交给 Python 宿主，脚本只做协议与数据形态转换。
pub fn py_source_to_idj1(path: &str, name: &str) -> String {
    let ctx = serde_json::json!({ "path": path, "name": name });
    let mut out = format!("'use strict';\nconst __compat = {};\n", ctx);
    out.push_str(COMMON_HELPERS);
    out.push_str(
        r#"
async function __py(action, extra) {
  const req = Object.assign({ action: action }, extra || {});
  return await host.compat.pyCall({ path: __compat.path, request: req });
}
const __idj_export = {
  home: async function () {
    const raw = await __py('categories', {});
    const cats = __rows(raw).map((x) => ({
      id: __cell(x, ['type_id', 'id', 'cateId', 'tid']),
      name: __cell(x, ['type_name', 'name', 'title', 'cateName']),
      isHome: true
    })).filter((c) => c.id && c.name);
    return { categories: cats, items: [] };
  },
  category: async function (args) {
    const a = args || {};
    const raw = await __py('catalog', { category: __text(a.id), page: Number(a.page) || 1, extend: {} });
    return { items: __rows(raw).map(__mapVod), hasMore: !!(raw && raw.hasMore) };
  },
  search: async function (args) {
    const a = args || {};
    const raw = await __py('catalog', { query: __text(a.keyword), page: Number(a.page) || 1 });
    return { items: __rows(raw).map(__mapVod), hasMore: !!(raw && raw.hasMore) };
  },
  detail: async function (args) {
    const a = args || {};
    const raw = await __py('detail', { vodId: __text(a.id) });
    const first = __rows(raw)[0] || {};
    const v = __mapVod(first);
    return { title: v.title, cover: v.cover, desc: v.desc, lines: v.lines };
  },
  play: async function (args) {
    const a = args || {};
    const raw = await __py('resolve', {
      flag: __text(a.line), playId: __text(a.episodeId), extend: {}
    });
    return { streams: __streams(raw, __text(a.episodeId)) };
  }
};
"#,
    );
    out
}

/// XBPQ 规则 → idj1。规则本体不进 JS，交给侧车解析；这里只做数据转换。
pub fn xbpq_source_to_idj1(path: &str, name: &str, rule: &str) -> String {
    let ctx = serde_json::json!({ "path": path, "name": name, "rule": rule });
    let mut out = format!("'use strict';\nconst __compat = {};\n", ctx);
    out.push_str(COMMON_HELPERS);
    out.push_str(
        r#"
async function __xbpq(extra) {
  return await host.compat.xbpq(Object.assign({
    path: __compat.path, name: __compat.name, rule: __compat.rule
  }, extra || {}));
}
function __xbpqItem(raw) {
  const drama = raw && typeof raw === 'object' ? raw : {};
  const v = __mapVod(drama);
  return {
    id: __route(drama),
    title: v.title || __cell(drama, ['title', 'name', 'vod_name']),
    cover: v.cover,
    desc: v.desc,
    remarks: v.remarks,
    lines: v.lines
  };
}
const __idj_export = {
  home: async function () {
    const raw = await __xbpq({ action: 'categories' });
    const cats = __rows(raw).map((x) => ({
      id: __cell(x, ['id', 'category', 'type_id', 'name']),
      name: __cell(x, ['name', 'title', 'type_name']),
      isHome: true
    })).filter((c) => c.id && c.name);
    return { categories: cats, items: [] };
  },
  category: async function (args) {
    const a = args || {};
    const raw = await __xbpq({ action: 'catalog', page: Number(a.page) || 1, category: __text(a.id) });
    return { items: __rows(raw).map(__xbpqItem), hasMore: !!(raw && raw.hasMore) };
  },
  search: async function (args) {
    const a = args || {};
    const raw = await __xbpq({ action: 'catalog', page: Number(a.page) || 1, query: __text(a.keyword) });
    return { items: __rows(raw).map(__xbpqItem), hasMore: !!(raw && raw.hasMore) };
  },
  detail: async function (args) {
    const a = args || {};
    const drama = __unroute(a.id) || { id: __text(a.id), title: __text(a.id) };
    const raw = await __xbpq({ action: 'detail', drama: drama });
    const d = (raw && raw.drama) ? raw.drama : drama;
    const chapters = (raw && Array.isArray(raw.chapters)) ? raw.chapters : [];
    const lines = chapters.length ? [{
      name: '默认线路',
      episodes: chapters.map((c, i) => ({
        id: __route({ drama: d, chapter: c, index: i }),
        name: __cell(c, ['title', 'name']) || ('第 ' + (i + 1) + ' 集')
      }))
    }] : __linesFrom(d);
    return { title: __cell(d, ['title', 'name', 'vod_name']), cover: __cell(d, ['cover', 'pic', 'vod_pic']),
             desc: __cell(d, ['desc', 'intro', 'description', 'vod_content']), lines: lines };
  },
  play: async function (args) {
    const a = args || {};
    const route = __unroute(a.episodeId) || {};
    const raw = await __xbpq({
      action: 'resolve',
      drama: route.drama || {},
      chapter: route.chapter || {},
      index: Number(route.index) || 0,
      quality: Number(a.quality) || 0,
      force: true
    });
    return { streams: __streams(raw, __text(a.episodeId)) };
  }
};
"#,
    );
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn virtual_id_is_safe_and_stable() {
        let a = virtual_plugin_id("js:示例 source");
        let b = virtual_plugin_id("js:示例 source");
        assert_eq!(a, b);
        assert!(a.starts_with(VIRTUAL_ID_PREFIX));
        // 至少三段、小写、点分隔 —— 满足 validate_manifest
        assert!(a.split('.').count() >= 3);
        assert!(a.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '.' || c == '-'));
        assert_ne!(a, virtual_plugin_id("js:另一个源"));
    }

    #[test]
    fn js_adapter_contains_required_parts() {
        let script = js_source_to_idj1("var meta={}; var spider={home:function(){return [];}};");
        assert!(script.contains("globalThis.fetch"));
        assert!(script.contains("const __idj_export"));
        assert!(script.contains("var spider"));
    }

    /// 端到端：CatPawOpen spider 转译后能被 idj1 QuickJS 沙箱执行，
    /// 且 home/category/detail/play 都能产出正确的 idj1 数据。
    #[test]
    fn catpaw_spider_transpiled_plays_through_idj1_sandbox() {
        use crate::CoreEngine;
        use serde_json::json;

        let catpaw = r#"
var meta = { id: 'demo-catpaw', name: 'CatPaw 演示', version: '1.0.0', type: 'video' };
var spider = {
  home: function () {
    return [{ type_id: '1', type_name: '电影' }, { type_id: '2', type_name: '剧集' }];
  },
  category: function (tid, pg) {
    return {
      list: [{ vod_id: 'v1', vod_name: '演示片', vod_pic: 'https://example.com/p.jpg',
               vod_play_from: 'line1', vod_play_url: '第1集$https://example.com/1.m3u8#第2集$https://example.com/2.m3u8' }],
      page: pg, pagecount: 1
    };
  },
  detail: function (id) {
    return { list: [{ vod_id: id, vod_name: '演示片',
      vod_play_from: 'line1', vod_play_url: '第1集$https://example.com/1.m3u8' }] };
  },
  play: function (flag, id, flags) { return { parse: 0, url: id, header: { Referer: 'https://example.com/' } }; },
  search: function (kw) { return { list: [] }; }
};
"#;
        let script = js_source_to_idj1(catpaw);
        let vpid = virtual_plugin_id("js:demo-catpaw");
        let archive = json!({
            "manifest": {
                "schema": 1,
                "id": vpid.clone(),
                "name": "CatPaw 演示",
                "version": "1.0.0",
                "author": { "name": "QA" },
                "type": "shortdrama",
                "adult": false,
                "minAppVersion": "1.5",
                "entry": "main.js",
                "permissions": { "http": ["example.com"], "storage": true },
                "capabilities": ["home", "detail", "play", "search"]
            },
            "files": { "main.js": script }
        });

        let tmp = std::env::temp_dir().join(format!("idj_compat_{}", uuid::Uuid::new_v4().simple()));
        let eng = CoreEngine::init(tmp.clone()).unwrap();
        let install = eng.invoke("plugin.install_text", json!({ "text": archive.to_string() }));
        assert!(install.ok, "install failed: {:?}", install.error);

        let home = eng.invoke("plugin.home", json!({ "pluginId": vpid.clone() }));
        assert!(home.ok, "home failed: {:?}", home.error);
        let home_data = home.data.unwrap();
        let cats = home_data["categories"].as_array().unwrap();
        assert_eq!(cats.len(), 2, "home categories: {:?}", home_data);
        assert_eq!(cats[0]["name"], "电影");

        let cat = eng.invoke(
            "plugin.category",
            json!({ "pluginId": vpid.clone(), "categoryId": "1", "page": 1 }),
        );
        assert!(cat.ok, "category failed: {:?}", cat.error);
        let cat_data = cat.data.unwrap();
        let items = cat_data["items"].as_array().unwrap_or_else(|| {
            panic!("category returned no items array: {:?}", cat_data)
        }).clone();
        assert_eq!(items.len(), 1, "category items: {:?}", items);
        assert_eq!(items[0]["title"], "演示片");

        let detail = eng.invoke(
            "plugin.detail",
            json!({ "pluginId": vpid.clone(), "id": "v1" }),
        );
        assert!(detail.ok, "detail failed: {:?}", detail.error);
        let d = detail.data.unwrap();
        assert_eq!(d["title"], "演示片");
        assert_eq!(d["lines"][0]["episodes"].as_array().unwrap().len(), 1);

        let _ = std::fs::remove_dir_all(&tmp);
    }

    /// 完整闭环：compat.import 导入 JS 源 → 自动注册虚拟插件 → plugin.home 能播。
    #[test]
    fn import_js_source_registers_playable_virtual_plugin() {
        use crate::CoreEngine;
        use serde_json::json;

        let catpaw = r#"
var meta = { id: '闭环测试', name: '闭环测试源', version: '1.0.0' };
var spider = {
  home: function () { return [{ type_id: '1', type_name: '电影' }]; },
  category: function (tid, pg) { return { list: [{ vod_id: 'x1', vod_name: '闭环影片' }], pagecount: 1 }; },
  detail: function (id) { return { list: [{ vod_id: id, vod_name: '闭环影片',
    vod_play_from: 'l1', vod_play_url: '正片$https://example.com/x.m3u8' }] }; },
  play: function (f, id) { return { parse: 0, url: id, header: {} }; },
  search: function () { return { list: [] }; }
};
"#;
        let tmp = std::env::temp_dir().join(format!("idj_compat_e2e_{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&tmp).unwrap();
        let js_path = tmp.join("source.js");
        std::fs::write(&js_path, catpaw).unwrap();

        let eng = CoreEngine::init(tmp.clone()).unwrap();

        // 1) 导入兼容源
        let imp = eng.invoke("compat.import", json!({ "path": js_path.to_string_lossy() }));
        assert!(imp.ok, "compat.import failed: {:?}", imp.error);
        let imported = imp.data.unwrap();
        let compat_id = imported["imported"][0].as_str().unwrap().to_string();
        assert!(compat_id.starts_with("js:"), "compat id: {}", compat_id);

        // 2) 虚拟插件应已注册，源列表里能找到
        let vpid = virtual_plugin_id(&compat_id);
        let snap = eng.invoke("library.snapshot", json!({}));
        assert!(snap.ok, "snapshot failed: {:?}", snap.error);
        let plugins = snap.data.unwrap()["plugins"].as_array().cloned().unwrap_or_default();
        assert!(plugins.iter().any(|p| p["id"].as_str() == Some(vpid.as_str())),
            "virtual plugin {} not found in plugins: {:?}", vpid, plugins);

        // 3) 虚拟插件能被 plugin.home 播放
        let home = eng.invoke("plugin.home", json!({ "pluginId": vpid.clone() }));
        assert!(home.ok, "plugin.home on virtual plugin failed: {:?}", home.error);
        let cats = home.data.unwrap()["categories"].as_array().cloned().unwrap_or_default();
        assert_eq!(cats.len(), 1, "home categories: {:?}", cats);
        assert_eq!(cats[0]["name"], "电影");

        let _ = std::fs::remove_dir_all(&tmp);
    }

    /// 端到端：小果模块（CommonJS）转译后能走完 home/category/detail/play，
    /// 并验证 host.source / host.dramaId / host.chapterId 这些模块专有 host 面。
    #[test]
    fn guoapp_module_transpiled_plays_through_idj1_sandbox() {
        use crate::CoreEngine;
        use serde_json::json;

        let module = r#"
module.exports = {
  categories: function () { return [{ id: '1', name: '电影' }]; },
  catalogPage: function (page, category) {
    return { items: [{ id: 'm1', title: '模块片', cover: 'https://example.com/p.jpg', totalEpisode: 1 }], hasMore: false };
  },
  detail: function (id) {
    return {
      drama: { id: host.dramaId(id), source: host.source, sourceId: id, title: '模块片', desc: '演示' },
      chapters: [{ id: host.chapterId(id, '1'), title: '第1集', currentEpisode: 1 }]
    };
  },
  resolveMedia: function (task) {
    return { url: 'https://example.com/ep' + (task.index || 0) + '.m3u8', referer: 'https://example.com/' };
  },
  search: function () { return { items: [] }; }
};
"#;
        let tmp = std::env::temp_dir().join(format!("idj_compat_module_{}", uuid::Uuid::new_v4().simple()));
        let manifest = json!({ "id": "demo", "name": "演示模块", "baseUrl": "https://example.com" });
        let script = module_source_to_idj1(
            module,
            "guoapp:demo",
            &manifest.to_string(),
            "https://example.com",
        );
        let context = json!({
            "source": "guoapp:demo",
            "kind": "guoapp",
            "manifest": manifest,
            "baseUrl": "https://example.com",
            "dataDir": tmp.to_string_lossy().to_string()
        });
        let vpid = virtual_plugin_id("guoapp:demo");
        let archive = virtual_plugin_archive_with(
            "guoapp:demo",
            "演示模块",
            &script,
            &["example.com".to_string()],
            &context,
        );
        let eng = CoreEngine::init(tmp.clone()).unwrap();
        let install = eng.invoke("plugin.install_text", json!({ "text": archive }));
        assert!(install.ok, "install failed: {:?}", install.error);

        let home = eng.invoke("plugin.home", json!({ "pluginId": vpid.clone() }));
        assert!(home.ok, "home failed: {:?}", home.error);
        let cats = home.data.unwrap()["categories"].as_array().cloned().unwrap_or_default();
        assert_eq!(cats.len(), 1, "home categories: {:?}", cats);
        assert_eq!(cats[0]["name"], "电影");

        let cat = eng.invoke(
            "plugin.category",
            json!({ "pluginId": vpid.clone(), "categoryId": "1", "page": 1 }),
        );
        assert!(cat.ok, "category failed: {:?}", cat.error);
        let items = cat.data.unwrap()["items"].as_array().cloned().unwrap_or_default();
        assert_eq!(items.len(), 1, "category items: {:?}", items);

        let detail = eng.invoke("plugin.detail", json!({ "pluginId": vpid.clone(), "id": "m1" }));
        assert!(detail.ok, "detail failed: {:?}", detail.error);
        let d = detail.data.unwrap();
        assert_eq!(d["title"], "模块片");
        let ep_id = d["lines"][0]["episodes"][0]["id"]
            .as_str()
            .unwrap_or("")
            .to_string();
        assert!(ep_id.starts_with("idj:"), "episode route: {}", ep_id);

        let play = eng.invoke(
            "plugin.play",
            json!({ "pluginId": vpid.clone(), "id": "m1", "episodeId": ep_id, "line": "默认线路" }),
        );
        assert!(play.ok, "play failed: {:?}", play.error);
        let streams = play.data.unwrap()["streams"].as_array().cloned().unwrap_or_default();
        assert_eq!(streams.len(), 1, "streams: {:?}", streams);
        assert!(streams[0]["url"].as_str().unwrap_or("").contains("ep0.m3u8"));

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn py_and_xbpq_adapters_call_compat_host() {
        let py = py_source_to_idj1("C:/tmp/source.py", "演示 py");
        assert!(py.contains("host.compat.pyCall"));
        assert!(py.contains("categories"));
        assert!(py.contains("resolve"));

        let xbpq = xbpq_source_to_idj1("C:/tmp/rule.json", "演示 xbpq", "{\"主页url\":\"https://example.com\"}");
        assert!(xbpq.contains("host.compat.xbpq"));
        assert!(xbpq.contains("catalog"));
        assert!(xbpq.contains("resolve"));
        assert_eq!(
            crate::compat::sidecar::rule_base("{\"主页url\":\"https://example.com/\"}"),
            "https://example.com"
        );
    }
}
