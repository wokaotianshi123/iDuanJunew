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
/// 兼容源适配器（`*_source_to_idj1`）的版本号。
///
/// 适配器是在**导入时**把源脚本转译成 idj1 虚拟插件并落盘的，之后每次启动都直接用
/// 磁盘上那份。也就是说改了适配器代码，**老用户已经导入的源不会跟着变** —— 表现就是
/// 「代码明明修了，界面还是老样子」，必须手工重新导入才生效。
///
/// 这里给适配器一个版本号：启动时比对 `compat/adapter.version`，不一致就把所有已导入的
/// 源按新适配器重注册一遍（一次性开销，之后启动不再做）。
///
/// **改动任何 `*_source_to_idj1` 的行为时必须 +1。**
pub const ADAPTER_VERSION: u32 = 3;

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
// TVBox / CatPaw 方言的 home() 回包是 `{ class:[分类], filters:{tid:[筛选]}, list:[首页剧集] }`。
// 分类在 **class**，不是 list —— 早期适配器只读 list，把首页剧集当分类，
// 全被 `filter(id && name)` 滤掉，UI 上就是「源没有分类」。
function __catClassRows(v) {
  if (!v) return [];
  if (Array.isArray(v.class)) return v.class;
  if (Array.isArray(v.classes)) return v.classes;
  if (Array.isArray(v.types)) return v.types;
  if (Array.isArray(v.categories)) return v.categories;
  if (Array.isArray(v)) {
    // 纯数组：元素带 type_id/type_name 才当分类，带 vod_id 的当剧集
    return v.filter((x) => x && typeof x === 'object' && !('vod_id' in x) && !('vodId' in x));
  }
  return [];
}
// home() 里自带的首页剧集
function __homeItems(v) {
  if (!v) return [];
  if (Array.isArray(v.list)) return v.list;
  if (Array.isArray(v.videos)) return v.videos;
  if (Array.isArray(v.items)) return v.items;
  if (Array.isArray(v)) return v.filter((x) => x && typeof x === 'object' && ('vod_id' in x || 'vodId' in x));
  return [];
}
// 筛选条件（class 里每个分类对应的 filters）缓存，category() 时合并进 extend。
const __filtersByCat = {};
function __rememberFilters(raw) {
  const f = raw && raw.filters;
  if (!f || typeof f !== 'object') return;
  for (const k of Object.keys(f)) __filtersByCat[k] = f[k];
}
function __extendFor(tid, extend) {
  const out = Object.assign({}, extend && typeof extend === 'object' ? extend : {});
  const spec = __filtersByCat[tid];
  if (Array.isArray(spec)) {
    for (const group of spec) {
      if (!group || !group.key) continue;
      if (out[group.key] !== undefined) continue;
      const vals = Array.isArray(group.value) ? group.value : [];
      const first = vals.find((x) => x && (x.v === '' || x.v === undefined)) || vals[0];
      if (first && first.v !== undefined && first.v !== '') out[group.key] = String(first.v);
    }
  }
  return out;
}
const __idj_export = {
  home: async function () {
    const raw = await __call('home', [{}, '']);
    __rememberFilters(raw);
    const cats = __catClassRows(raw).map((x) => ({
      id: __catId(x),
      name: __catName(x),
      isHome: true
    })).filter((c) => c.id && c.name);
    return { categories: cats, items: __mapItems(__homeItems(raw)) };
  },
  category: async function (args) {
    const a = args || {};
    const tid = String(a.id || '');
    const raw = await __call('category', [tid, a.page || 1, {}, __extendFor(tid, {})]);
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
    // 源自己报了错（NO_VARIANTS / NO_STREAM / MISSING_EPISODE …）就直接透出，
    // 别把 episodeId 当播放地址回退 —— 那串 `第N集$sid:vid` 不是 URL，
    // 宿主会当成非法地址滤掉，UI 上表现为「点了播放没反应」。
    if (raw && raw.error) throw host.error('E_NO_STREAM', '取流失败：' + String(raw.error));
    const url = raw ? String(raw.url || raw.playUrl || '') : '';
    if (!url) throw host.error('E_NO_STREAM', '该集没有可播放地址');
    // TVBox 方言里审计字段名是 decryptionKey / danmakuId；
    // 丢了 key 加密 m3u8 就解不开（红果一类全靠它），所以必须映射到 key。
    const stream = {
      url: url,
      headers: raw && raw.header ? __makeHeaders(raw.header) : {}
    };
    const key = raw && (raw.decryptionKey || raw.key || raw.cencKey || raw.hlsKey);
    if (key) stream.key = String(key);
    if (raw && raw.danmakuId) stream.danmakuId = String(raw.danmakuId);
    return { streams: [stream] };
  },
  // 弹幕：CatPawOpen 源把弹幕标识（红果是 `hongguo:<剧id>:<视频id>`）放在
  // `play()` 的 `danmakuId` 里，真正的取数接口是 `spider.danmaku(id, startMs, durationMs)`。
  //
  // 官方接口一次只吐一个 30 秒窗口（`nextMs` 指向下一段），所以要在这里循环
  // 拉完整集：短剧一集 1~3 分钟，也就是 2~6 次请求；上限 240 段（约 2 小时）
  // 只是防死循环，正常情况下远远用不到。
  danmaku: async function (args) {
    const a = args || {};
    const id = String(a.danmakuId || a.episodeId || a.id || '');
    if (!id || typeof __spider['danmaku'] !== 'function') return { items: [] };
    const end = Math.max(0, Number(a.durationMs) || 24 * 60 * 60 * 1000);
    const out = [];
    let start = 0;
    for (let guard = 0; guard < 240 && start < end; guard++) {
      let page;
      try { page = await __call('danmaku', [id, start, end]); } catch (e) { break; }
      const list = Array.isArray(page) ? page : (page && Array.isArray(page.items) ? page.items : []);
      for (const it of list) {
        if (!it) continue;
        const text = it.text != null ? it.text : it.content;
        if (text == null || String(text).trim() === '') continue;
        // 源给毫秒；host 侧 DanmakuItem.time 要秒。
        const ms = it.timeMs != null ? Number(it.timeMs) : Number(it.time);
        const time = Number.isFinite(ms) ? ms / 1000 : 0;
        out.push({ time: time, text: String(text), color: it.color ? String(it.color) : '#FFFFFF' });
      }
      const next = Number(page && page.nextMs);
      if (!Number.isFinite(next) || next <= start) break;
      start = next;
    }
    out.sort((x, y) => x.time - y.time);
    return { items: out };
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
            // `danmaku` 必须声明：宿主只对声明了该能力的插件在 `play()` 之后
            // 追问一次弹幕；漏掉它，包装层的 `danmaku` 永远没人调用，
            // 官方免费短剧就只能「有弹幕按钮、没有弹幕」。
            "capabilities": ["home", "category", "detail", "play", "search", "danmaku"]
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
// TVBox / py 方言的 homeContent 回包是 `{class:[分类], filters:{...}, list:[首页剧集]}`。
// 分类取 class，剧集取 list —— 不能共用一个「先 list 后 class」的函数，
// 否则首页有推荐位的源会把剧集当分类，分类全被滤空（UI 上就是「没有分类」）。
function __classRows(v) {
  if (!v) return [];
  if (Array.isArray(v.class)) return v.class;
  if (Array.isArray(v.classes)) return v.classes;
  if (Array.isArray(v.types)) return v.types;
  if (Array.isArray(v.categories)) return v.categories;
  if (Array.isArray(v)) {
    return v.filter((x) => x && typeof x === 'object' && !('vod_id' in x) && !('vodId' in x));
  }
  return [];
}
function __listRows(v) {
  if (!v) return [];
  if (Array.isArray(v.list)) return v.list;
  if (Array.isArray(v.videos)) return v.videos;
  if (Array.isArray(v.items)) return v.items;
  if (Array.isArray(v)) return v;
  if (Array.isArray(v.data)) return v.data;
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
  // TVBox 的 vod_play_from 用 `$$$` 分线路（如 `原画$$$蓝光$$$超清`），
  // vod_play_url 对应地用 `$$$` 分组。这里的 name 是**线路键**，
  // 播放时必须原样回传给 playerContent(flag, id)，所以不能只取第一段。
  const fromRaw = __cell(raw, ['vod_play_from', 'play_from', 'playFrom']);
  const fromParts = fromRaw ? fromRaw.split('$$$').map((s) => s.trim()).filter(Boolean) : [];
  const urlRaw = __cell(raw, ['vod_play_url', 'play_url', 'playUrl']);
  const groups = urlRaw ? urlRaw.split('$$$') : [];
  const lines = [];
  for (let i = 0; i < groups.length; i++) {
    const eps = __episodes(groups[i]);
    if (!eps.length) continue;
    lines.push({ name: fromParts[i] || (fromParts.length ? fromParts[0] : '默认线路'), episodes: eps });
  }
  if (lines.length) return lines;
  const eps = __episodes(urlRaw);
  if (eps.length) return [{ name: fromParts[0] || '默认线路', episodes: eps }];
  const direct = __cell(raw, ['videoUrl', 'url', 'playUrl']);
  if (direct) return [{ name: fromParts[0] || '默认线路', episodes: [{ id: direct, name: '正片' }] }];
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
// 播放地址是否像真流。源在取流失败时不会抛异常，而是回一个「软失败」对象：
// py 方言回 `{parse:1, url: SITE+'/', msg:'红果取流失败：…'}`，
// js 方言回 `{error:'NO_STREAM'}`。这类回包里的 url 是站点首页，
// 交给播放器只会拉到一段 HTML（UI 上就是「点了播放一直转圈/没反应」）。
// 所以带 msg/error 且地址不像流时，必须把源端原因抛出来。
function __looksPlayable(u) {
  const s = __text(u).toLowerCase();
  if (!s) return false;
  if (s.indexOf('.m3u8') >= 0 || s.indexOf('.mp4') >= 0 || s.indexOf('.m4v') >= 0) return true;
  if (s.indexOf('.flv') >= 0 || s.indexOf('.mkv') >= 0 || s.indexOf('.ts') >= 0) return true;
  if (s.indexOf('.m4a') >= 0 || s.indexOf('.mp3') >= 0 || s.indexOf('.mpd') >= 0) return true;
  if (s.indexOf('mime_type=video') >= 0 || s.indexOf('format=mp4') >= 0) return true;
  // 形如 `https://cdn/x/play?id=xxx` 的直链没有扩展名，靠 query 判不出来，放行。
  return false;
}
function __streams(raw, fallback) {
  const s = raw && typeof raw === 'object' ? raw : {};
  const url = __text(s.url || s.playUrl || s.streamUrl || fallback);
  const reason = __text(s.msg || s.error || s.message || s.errMsg);
  if (!url || (reason && !__looksPlayable(url))) {
    if (reason) throw host.error('E_NO_STREAM', reason);
  }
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
    if (!ep) return {{ streams: __streams(null, fallback) }};
    const drama = ep.drama || {{}};
    const chapter = ep.chapter || {{}};
    // 模块没导出 resolveMedia 时，分集自己就带直链（采集站常见），直接用；
    // 参考实现 `ResolveMedia` 也是这么兜底的。
    if (!__hasMod('resolveMedia')) {{
      const direct = __text(chapter.videoUrl || chapter.url);
      return {{ streams: __streams(direct ? {{ url: direct, referer: chapter.referer }} : null, fallback) }};
    }}
    // task 的形状必须和 guoappxp 侧车一致（`models.Task`）：
    //   {{ dramaId, dramaTitle, chapter, index, total }}
    // 只给 `drama` 对象是不够的 —— 模块是按 `task.dramaId` 反解站点 id 的
    // （a123：`dramaId.indexOf(':')` 之后取后半段），拿不到就直接抛
    // 「播放分集信息无效，请刷新详情」。
    const raw = await __mod.resolveMedia({{
      dramaId: __text(drama.id || drama.sourceId || a.id),
      dramaTitle: __text(drama.title || drama.name),
      chapter: chapter,
      index: Number(ep.index) || 0,
      total: Number(drama.totalEpisode || drama.total) || 0
    }});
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
    // py 方言的 homeContent 也是 {class, filters, list}：分类取 class，剧集取 list。
    const cats = __classRows(raw).map((x) => ({
      id: __cell(x, ['type_id', 'id', 'cateId', 'tid']),
      name: __cell(x, ['type_name', 'name', 'title', 'cateName']),
      isHome: true
    })).filter((c) => c.id && c.name);
    return { categories: cats, items: __listRows(raw).map(__mapVod) };
  },
  category: async function (args) {
    const a = args || {};
    const raw = await __py('catalog', { category: __text(a.id), page: Number(a.page) || 1, extend: {} });
    // categoryContent 一般回 {list, page, pagecount}：这里 list 就是列表，直接取。
    const page = Number(a.page) || 1;
    const pagecount = Number(raw && raw.pagecount) || 0;
    return {
      items: __listRows(raw).map(__mapVod),
      hasMore: !!(raw && raw.hasMore) || (pagecount > 0 && page < pagecount)
    };
  },
  search: async function (args) {
    const a = args || {};
    const raw = await __py('catalog', { query: __text(a.keyword), page: Number(a.page) || 1 });
    return { items: __listRows(raw).map(__mapVod), hasMore: !!(raw && raw.hasMore) };
  },
  detail: async function (args) {
    const a = args || {};
    const raw = await __py('detail', { vodId: __text(a.id) });
    const first = __listRows(raw)[0] || {};
    const v = __mapVod(first);
    return { title: v.title, cover: v.cover, desc: v.desc, lines: v.lines };
  },
  play: async function (args) {
    const a = args || {};
    const url0 = __text(a.episodeId);
    // TVBox py 的 playerContent(flag, id) 里：
    // - flag 是 `vod_play_from` 里用 `$$$` 分出来的线路键（如「原画」「蓝光」），
    //   不是线路显示名「默认线路」；显示名传下去源会解析不到线路。
    // - id 是 `vod_play_url` 里 `名$地址` 的地址部分，适配层已把整串塞进 episode 的 id。
    const line = __text(a.line);
    const flag = /\\$\\$\\$/.test(line) ? line.split('$$$')[0] : line;
    const raw = await __py('resolve', { flag: flag, playId: url0, extend: {} });
    if (!raw) throw host.error('E_NO_STREAM', '该集没有可播放地址');
    // jx=1 表示源回的是需要浏览器/解析器的网页地址，桌面端交给通用解析器。
    if (Number(raw.jx) === 1 && raw.url && typeof host.parsePlayUrl === 'function') {
      const parsed = await host.parsePlayUrl(String(raw.url));
      return { streams: [{ url: parsed.url || String(raw.url), headers: parsed.headers || {} }] };
    }
    return { streams: __streams(raw, url0) };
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

    /// 官方免费短剧的弹幕链路：`play()` 回 `danmakuId`，宿主按 `danmaku`
    /// 能力追问一次，包装层再按 30 秒窗口循环拉完整集。
    ///
    /// 之前 `capabilities` 里没有 `danmaku`，宿主从不追问；就算追问了，参数
    /// 里也只有普通分集 id，源会以「弹幕分集或时间范围无效」拒答。这里用一个
    /// 最小 spider 把两件事都钉住：能力声明 + `danmakuId` 透传 + 窗口翻页。
    #[test]
    fn catpaw_danmaku_is_fetched_through_capability() {
        use crate::CoreEngine;
        use serde_json::json;

        let catpaw = r#"
var meta = { id: 'demo-danmaku', name: '弹幕演示', version: '1.0.0' };
var spider = {
  home: function () { return [{ type_id: '1', type_name: '电影' }]; },
  category: function (tid, pg) {
    return { list: [{ vod_id: 'v1', vod_name: '演示片', vod_play_from: 'l1',
                      vod_play_url: '第1集$https://example.com/1.m3u8' }], page: pg, pagecount: 1 };
  },
  detail: function (id) {
    return { list: [{ vod_id: id, vod_name: '演示片', vod_play_from: 'l1',
                      vod_play_url: '第1集$https://example.com/1.m3u8' }] };
  },
  play: function (flag, id) {
    return { parse: 0, url: 'https://example.com/1.m3u8', danmakuId: 'demo:112233445566:778899001122' };
  },
  danmaku: function (id, startMs, durationMs) {
    if (String(id) !== 'demo:112233445566:778899001122') {
      throw new Error('弹幕分集或时间范围无效');
    }
    if (startMs >= 60000) return { items: [], nextMs: startMs };
    const items = startMs === 0
      ? [{ id: 'c1', timeMs: 1000, text: '第一条弹幕' }, { id: 'c2', timeMs: 2000, text: '第二条弹幕' }]
      : [{ id: 'c3', timeMs: 31000, text: '第二窗口弹幕' }];
    return { items: items, nextMs: Math.min(startMs + 30000, durationMs) };
  }
};
"#;
        let script = js_source_to_idj1(catpaw);
        let archive = virtual_plugin_archive_with(
            "js:demo-danmaku",
            "弹幕演示",
            &script,
            &["example.com".to_string()],
            &json!({}),
        );
        let vpid = virtual_plugin_id("js:demo-danmaku");
        let tmp = std::env::temp_dir().join(format!("idj_compat_dm_{}", uuid::Uuid::new_v4().simple()));
        let eng = CoreEngine::init(tmp.clone()).unwrap();
        let install = eng.invoke("plugin.install_text", json!({ "text": archive }));
        assert!(install.ok, "install failed: {:?}", install.error);

        let play = eng.invoke(
            "plugin.play",
            // 分集 id 故意不用直链：直链会命中宿主那条「看起来就是媒体」的快捷
            // 通道，绕过源、也就不会回弹幕——真实源的分集 id 正是这种普通串。
            json!({ "pluginId": vpid, "id": "v1", "episodeId": "v1:1", "line": "l1" }),
        );
        assert!(play.ok, "play failed: {:?}", play.error);
        let data = play.data.unwrap();
        let items = data["danmaku"].as_array().cloned().unwrap_or_default();
        assert_eq!(items.len(), 3, "弹幕条数不对：{:?}", data["danmaku"]);
        assert_eq!(items[0]["text"], "第一条弹幕");
        assert!((items[0]["time"].as_f64().unwrap() - 1.0).abs() < 0.001, "时间要换算成秒");
        assert_eq!(items[2]["text"], "第二窗口弹幕");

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

    /// 真实小果模块（`资源采集正常版_闪电分类版` 一类）用的是**同步** host API：
    ///
    /// ```js
    /// var response = host.fetch({ method:'GET', url: ..., anyStatus:true, limit: ... });
    /// if (response.blocked) ...  if (response.status < 200) ...
    /// JSON.parse(host.preserveIntegers(text))
    /// host.exclusive(function () { ... })
    /// ```
    ///
    /// 之前 prelude 的 `host.fetch` 是 `async`，同步调用拿到 Promise，
    /// `response.status` / `.blocked` 全是 undefined，模块逻辑必然抛错，
    /// UI 上表现为 `[E_INTERNAL] 列表加载失败`。这里做纯 JS 层的形状校验，
    /// 不需要联网：只要同步函数返回的对象带 status/blocked/body 就算过。
    #[test]
    fn module_host_surface_is_synchronous_and_shaped() {
        use crate::CoreEngine;
        use serde_json::json;

        // fetch 指向不可解析的域名，不能靠网络；
        // 关键断言是「返回值是对象而不是 Promise」，以及字段齐全。
        // 形状本身通过 categories 的第二个 id 回传出来（home 会原样带出 id/name），
        // 这样断言的是**运行时真实取值**，而不是源码里有没有某个字符串。
        let module = r#"
module.exports = {
  categories: function () {
    var ok = true;
    var err = '';
    var result = null;
    try {
      result = host.fetch({ method: 'GET', url: 'http://probe.invalid/probe',
                            timeoutMs: 300, anyStatus: true, limit: 1024 });
    } catch (e) { ok = false; err = String((e && e.message) || e); }
    var isPromise = !!(result && typeof result.then === 'function');
    var shapes = {
      fetchThrew: !ok,
      fetchError: err,
      isPromise: isPromise,
      type: typeof result,
      status: (result || {}).status,
      statusType: typeof (result || {}).status,
      // 连不上时宿主会降级成 status=0 并带一条 error，源侧靠它定位。
      error: (result || {}).error,
      blocked: (result || {}).blocked,
      blockedType: typeof (result || {}).blocked,
      bodyType: typeof (result || {}).body,
      preserved: host.preserveIntegers('{"uid":12345678901234567890,"n":1}'),
      exclusive: (function () {
        try { return host.exclusive(function () { return 'ok'; }); }
        catch (e) { return 'err:' + ((e && e.message) || e); }
      })(),
      exclusiveReentry: (function () {
        try {
          host.exclusive(function () { host.exclusive(function () { return 1; }); });
          return 'no-throw';
        } catch (e) { return 'threw'; }
      })()
    };
    return [{ id: 'probe', name: '探针' }, { id: JSON.stringify(shapes), name: 'shapes' }];
  },
  catalogPage: function () { return { items: [], hasMore: false }; },
  detail: function () { return { drama: {}, chapters: [] }; },
  resolveMedia: function () { return {}; },
  search: function () { return { items: [] }; }
};
"#;
        let tmp = std::env::temp_dir().join(format!("idj_compat_hshape_{}", uuid::Uuid::new_v4().simple()));
        let manifest = json!({ "id": "probe", "name": "形状探针", "baseUrl": "http://probe.invalid" });
        let script = module_source_to_idj1(
            module,
            "guoapp:probe",
            &manifest.to_string(),
            "http://probe.invalid",
        );
        let context = json!({
            "source": "guoapp:probe",
            "kind": "guoapp",
            "manifest": manifest,
            "baseUrl": "http://probe.invalid",
            "dataDir": tmp.to_string_lossy().to_string()
        });
        let vpid = virtual_plugin_id("guoapp:probe");
        let archive = virtual_plugin_archive_with(
            "guoapp:probe",
            "形状探针",
            &script,
            &["probe.invalid".to_string()],
            &context,
        );
        let eng = CoreEngine::init(tmp.clone()).unwrap();
        let install = eng.invoke("plugin.install_text", json!({ "text": archive }));
        assert!(install.ok, "install failed: {:?}", install.error);

        // home 会先跑 categories()，shapes 作为第二个分类的 id 被原样带出来。
        let home = eng.invoke("plugin.home", json!({ "pluginId": vpid }));
        assert!(home.ok, "home failed: {:?}", home.error);

        let data = home.data.expect("home 应返回 data");
        let cats = data["categories"].as_array().cloned().unwrap_or_default();
        let raw = cats
            .iter()
            .find(|c| c["name"] == "shapes")
            .and_then(|c| c["id"].as_str())
            .expect("shapes 分类缺失：categories() 没有把探针结果带出来")
            .to_string();
        let shapes: serde_json::Value = serde_json::from_str(&raw).expect("shapes 不是合法 JSON");

        // 核心回归：同步调用拿到的必须是对象，不是 Promise。
        assert_eq!(
            shapes["fetchThrew"], false,
            "host.fetch 不该抛异常：{}",
            shapes["fetchError"]
        );
        assert_eq!(shapes["isPromise"], false, "host.fetch 必须同步返回，不能是 Promise");
        assert_eq!(shapes["type"], "object", "host.fetch 返回值必须是对象");
        assert_eq!(shapes["statusType"], "number", "status 必须是数字，模块会做 `status < 200` 比较");
        // 连不上 / 上游报错时 status 必须是数字而不是 undefined：
        // 模块拿它做 `status < 200` 比较，undefined 会让判断恒为 false，
        // 失败被当成成功。具体是 0（DNS 挂）还是 502（上游网关）看网络环境，
        // 这里只锁「一定拿到数字」。降级成 status=0 时必须带 error 供定位。
        let status = shapes["status"].as_i64().unwrap_or(-1);
        assert!(
            status == 0 || status >= 500,
            "连不上/上游报错时 status 应是 0 或 5xx，实际 {}",
            shapes["status"]
        );
        if status == 0 {
            assert!(
                !shapes["error"].as_str().unwrap_or("").is_empty(),
                "status=0 却没带 error，源侧没法定位"
            );
        }
        assert_eq!(
            shapes["blockedType"], "boolean",
            "blocked 必须是布尔，模块会做 `if (response.blocked)` 判断"
        );
        assert_eq!(shapes["bodyType"], "string", "body 必须始终是字符串，不能是 undefined");

        // preserveIntegers 要把超过 2^53-1 的整数字面量加引号，避免 JSON.parse 丢精度。
        let preserved = shapes["preserved"].as_str().unwrap_or("");
        assert!(
            preserved.contains("\"12345678901234567890\""),
            "preserveIntegers 没保护大整数：{}",
            preserved
        );
        assert!(
            preserved.contains("\"n\":1"),
            "preserveIntegers 不该改写普通整数：{}",
            preserved
        );

        // exclusive 必须能正常执行，且防重入。
        assert_eq!(shapes["exclusive"], "ok", "host.exclusive 应同步执行回调并返回结果");
        assert_eq!(
            shapes["exclusiveReentry"], "threw",
            "host.exclusive 必须拒绝重入"
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    /// 拿**真实**小果模块跑一遍导入链路（`资源采集正常版_闪电分类版.zip` 解包后的
    /// `manifest.json` + `main.js`）。
    ///
    /// 这条测试只验证「宿主层不再抛 TypeError / 不再是 Promise」：
    /// - 模块自己的 `catalogPage` 在采集源全挂时会 throw `Error('列表加载失败，请稍后重试')`，
    ///   那是**业务降级**，适配器会 catch 掉，属正常；
    /// - 但 `response.status` / `response.blocked` 读到 undefined 导致的 `TypeError`，
    ///   以及 `host.exclusive is not a function` 之类，就是宿主 bug。
    ///
    /// 真实文件不在时静默跳过（CI 上没有桌面素材）。可用
    /// `IDJ_REAL_MODULE=<main.js 路径>` + `IDJ_REAL_MODULE_MANIFEST=<manifest.json 路径>` 指定。
    #[test]
    fn real_guoapp_module_imports_and_lists_categories() {
        use crate::CoreEngine;
        use serde_json::json;

        let module_path = std::env::var("IDJ_REAL_MODULE")
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|_| {
                std::path::PathBuf::from(r"C:\Users\高潮\Desktop\资源采集正常版_闪电分类版.zip")
            });
        // 支持直接给 zip：由 build 脚本解包后的目录同样可以用环境变量指过来。
        let (js_path, manifest_path) = if module_path.is_file()
            && module_path.extension().and_then(|e| e.to_str()) == Some("zip")
        {
            let tmp = std::env::temp_dir().join(format!("idj_real_mod_{}", uuid::Uuid::new_v4().simple()));
            let _ = std::fs::create_dir_all(&tmp);
            let status = std::process::Command::new("powershell")
                .args([
                    "-NoProfile",
                    "-NonInteractive",
                    "-Command",
                    &format!(
                        "Expand-Archive -LiteralPath '{}' -DestinationPath '{}' -Force",
                        module_path.display(),
                        tmp.display()
                    ),
                ])
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .status();
            match status {
                Ok(s) if s.success() => (tmp.join("main.js"), tmp.join("manifest.json")),
                _ => {
                    eprintln!("跳过：无法解包 {}", module_path.display());
                    return;
                }
            }
        } else {
            let manifest = std::env::var("IDJ_REAL_MODULE_MANIFEST")
                .map(std::path::PathBuf::from)
                .unwrap_or_else(|_| module_path.with_file_name("manifest.json"));
            (module_path, manifest)
        };

        if !js_path.is_file() || !manifest_path.is_file() {
            eprintln!(
                "跳过：真实模块不在（{} / {}）",
                js_path.display(),
                manifest_path.display()
            );
            return;
        }

        let source = std::fs::read_to_string(&js_path).expect("读 main.js 失败");
        let manifest_text = std::fs::read_to_string(&manifest_path).expect("读 manifest.json 失败");
        let manifest: serde_json::Value =
            serde_json::from_str(&manifest_text).expect("manifest.json 不是合法 JSON");
        let hosts: Vec<String> = manifest
            .get("hosts")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|x| x.as_str().map(|s| s.to_string()))
                    .collect()
            })
            .unwrap_or_default();

        let script = module_source_to_idj1(&source, "guoapp:thomas-normal", &manifest_text, "");
        let tmp = std::env::temp_dir().join(format!("idj_real_eng_{}", uuid::Uuid::new_v4().simple()));
        let _ = std::fs::create_dir_all(&tmp);
        let context = json!({
            "source": "guoapp:thomas-normal",
            "kind": "guoapp",
            "manifest": manifest,
            "baseUrl": "",
            "dataDir": tmp.to_string_lossy().to_string()
        });
        let vpid = virtual_plugin_id("guoapp:thomas-normal");
        let archive = virtual_plugin_archive_with(
            "guoapp:thomas-normal",
            "资源采集正常版·闪电分类",
            &script,
            &hosts,
            &context,
        );
        let eng = CoreEngine::init(tmp.clone()).unwrap();
        let install = eng.invoke("plugin.install_text", json!({ "text": archive }));
        assert!(install.ok, "真实模块安装失败：{:?}", install.error);

        // ---- 1) 分类列表：纯本地逻辑，必须成功且是真实的分类名 ----
        let home = eng.invoke("plugin.home", json!({ "pluginId": vpid }));
        assert!(home.ok, "真实模块 home 失败：{:?}", home.error);
        let data = home.data.expect("home 应返回 data");
        let cats = data["categories"].as_array().cloned().unwrap_or_default();
        let names: Vec<String> = cats
            .iter()
            .filter_map(|c| c["name"].as_str().map(|s| s.to_string()))
            .collect();
        eprintln!("真实模块分类 {} 个：{:?}", names.len(), &names[..names.len().min(8)]);
        assert!(!names.is_empty(), "真实模块没解析出分类，适配层没把 categories() 接上");
        assert!(
            names.iter().any(|n| n == "短剧"),
            "分类里应该有『短剧』，实际：{:?}",
            names
        );

        // ---- 2) 分类页：采集源靠网络，允许业务失败，但不允许宿主层 TypeError ----
        let first_id = cats
            .iter()
            .find_map(|c| c["id"].as_str().map(|s| s.to_string()))
            .expect("第一个分类缺 id");
        let cat = eng.invoke(
            "plugin.category",
            json!({ "pluginId": vpid, "categoryId": first_id, "page": 1 }),
        );
        eprintln!("真实模块 category 结果：ok={} err={:?}", cat.ok, cat.error);
        if let Some(err) = cat.error {
            let msg = format!("{} {}", err.code, err.message);
            // 宿主层 TypeError / 未定义函数是必须修的 bug；模块自己的业务异常是正常降级。
            for bad in [
                "is not a function",
                "of undefined",
                "of null",
                "Cannot read",
                "not iterable",
                "E_SCRIPT",
            ] {
                assert!(
                    !msg.contains(bad),
                    "宿主层不该抛 {:?}，真实报错：{}",
                    bad,
                    msg
                );
            }
            eprintln!("列表没出来（业务/网络），跳过详情与播放：{}", msg);
            let _ = std::fs::remove_dir_all(&tmp);
            return;
        }

        let cat_data = cat.data.clone().unwrap_or(json!({}));
        let items = cat_data["items"].as_array().cloned().unwrap_or_default();
        eprintln!("列表条数：{}", items.len());
        assert!(!items.is_empty(), "分类页一条都没有，列表没接上：{:?}", cat_data);
        let first = items[0].clone();
        let drama_id = first["id"].as_str().unwrap_or_default().to_string();
        eprintln!(
            "首条：id={:?} title={:?} lines={}",
            drama_id,
            first["title"],
            first["lines"].as_array().map(|a| a.len()).unwrap_or(0)
        );
        assert!(!drama_id.is_empty(), "列表项缺 id，点了进不去详情");

        // ---- 3) 详情：列表项的 id 必须能被 detail() 接受 ----
        let detail = eng.invoke("plugin.detail", json!({ "pluginId": vpid, "id": drama_id }));
        eprintln!("detail：ok={} err={:?}", detail.ok, detail.error);
        if detail.ok {
            let d = detail.data.clone().unwrap_or(json!({}));
            let lines = d["lines"].as_array().cloned().unwrap_or_default();
            eprintln!(
                "详情：title={:?} 线路 {} 条，首线集数 {}",
                d["title"],
                lines.len(),
                lines
                    .first()
                    .and_then(|l| l["episodes"].as_array())
                    .map(|a| a.len())
                    .unwrap_or(0)
            );
            // ---- 4) 播放：拿第一集去换直链 ----
            let ep = lines
                .first()
                .and_then(|l| l["episodes"].as_array())
                .and_then(|a| a.first())
                .cloned();
            if let Some(ep) = ep {
                let ep_id = ep["id"].as_str().unwrap_or_default().to_string();
                let line_name = lines
                    .first()
                    .and_then(|l| l["name"].as_str())
                    .unwrap_or("")
                    .to_string();
                eprintln!("第一集：id={:?} name={:?}", ep_id, ep["name"]);
                let play = eng.invoke(
                    "plugin.play",
                    json!({ "pluginId": vpid, "id": drama_id, "episodeId": ep_id, "line": line_name }),
                );
                eprintln!("play：ok={} err={:?}", play.ok, play.error);
                if play.ok {
                    let p = play.data.clone().unwrap_or(json!({}));
                    let streams = p["streams"].as_array().cloned().unwrap_or_default();
                    eprintln!(
                        "播放流 {} 条，首条 url={:?}",
                        streams.len(),
                        streams.first().and_then(|s| s["url"].as_str())
                    );
                    assert!(!streams.is_empty(), "play 返回没有 streams，播不了");
                    let url = streams[0]["url"].as_str().unwrap_or("");
                    assert!(
                        url.starts_with("http") || url.starts_with("idj:"),
                        "播放地址不是可用的 URL：{}",
                        url
                    );
                } else if let Some(err) = play.error {
                    let msg = format!("{} {}", err.code, err.message);
                    for bad in ["is not a function", "of undefined", "Cannot read", "not iterable"] {
                        assert!(!msg.contains(bad), "play 宿主层 TypeError：{}", msg);
                    }
                }
            }
        } else if let Some(err) = detail.error {
            let msg = format!("{} {}", err.code, err.message);
            for bad in ["is not a function", "of undefined", "Cannot read", "not iterable"] {
                assert!(!msg.contains(bad), "detail 宿主层 TypeError：{}", msg);
            }
        }

        let _ = std::fs::remove_dir_all(&tmp);
    }

    /// 真实 CatPaw 方言 js 源（`红果合辑弹幕.js`）走完整链路。
    ///
    /// 这个源跟小果模块的方言差别很大，容易在适配层漏接：
    /// - `home()` 返回 `{ class: [...], filters: {...}, list: [...] }` —— 分类在 **`class`**，
    ///   `list` 是首页剧集。适配层若把 `class` 漏掉、直接拿 `list` 当分类，
    ///   分类会被 `filter(c => c.id && c.name)` 全部滤掉，UI 上就是「没有分类」。
    /// - `fetch(url, opts).then(r => r.text())` 是浏览器风格 Response，
    ///   必须有 `.text()`，光有 `body` 字符串不行。
    /// - `play(flag, id, flags)` 返回 `{ parse: 0, url, header, decryptionKey }`。
    ///
    /// 真实文件不在时跳过；可用 `IDJ_REAL_JS=<path>` 指定。
    #[test]
    fn real_catpaw_js_source_lists_and_plays() {
        use crate::CoreEngine;
        use serde_json::json;

        let path = std::env::var("IDJ_REAL_JS")
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|_| std::path::PathBuf::from(r"C:\Users\高潮\Desktop\红果合辑弹幕.js"));
        if !path.is_file() {
            eprintln!("跳过：真实 js 源不在（{}）", path.display());
            return;
        }
        let source = std::fs::read_to_string(&path).expect("读 js 源失败");
        let script = js_source_to_idj1(&source);
        assert!(
            script.contains("text: async () => text") || script.contains("text: async"),
            "适配层 fetch 必须提供 Response.text()"
        );

        let vpid = virtual_plugin_id("js:红果合辑弹幕");
        let tmp = std::env::temp_dir().join(format!("idj_real_js_{}", uuid::Uuid::new_v4().simple()));
        let _ = std::fs::create_dir_all(&tmp);
        let hosts: Vec<String> = [
            "hongguoduanju.com",
            "api5-normal-lq.fqnovel.com",
            "api5-normal-sinfonlinea.fqnovel.com",
            "novel.snssdk.com",
            "reading.snssdk.com",
            "log.snssdk.com",
        ]
        .iter()
        .map(|s| s.to_string())
        .collect();
        let archive = virtual_plugin_archive_with(
            "js:红果合辑弹幕",
            "红果合辑弹幕",
            &script,
            &hosts,
            &json!({ "source": "js:红果合辑弹幕", "kind": "js", "dataDir": tmp.to_string_lossy().to_string() }),
        );
        let eng = CoreEngine::init(tmp.clone()).unwrap();
        let install = eng.invoke("plugin.install_text", json!({ "text": archive }));
        assert!(install.ok, "js 源安装失败：{:?}", install.error);

        // ---- 1) 分类必须从 `class` 读出来 ----
        let home = eng.invoke("plugin.home", json!({ "pluginId": vpid.clone() }));
        assert!(home.ok, "js 源 home 失败：{:?}", home.error);
        let home_data = home.data.clone().unwrap_or(json!({}));
        let cats = home_data["categories"].as_array().cloned().unwrap_or_default();
        let names: Vec<String> = cats
            .iter()
            .filter_map(|c| c["name"].as_str().map(|s| s.to_string()))
            .collect();
        eprintln!("js 源分类 {} 个：{:?}", names.len(), names);
        assert!(
            !names.is_empty(),
            "js 源没分类：home() 的 `class` 字段没被适配层读到，实际 home={:?}",
            home_data
        );
        assert!(
            names.iter().any(|n| n == "真人剧"),
            "分类里应该有『真人剧』，实际：{:?}",
            names
        );
        // home 里自带的首页剧集也要一并带出来（很多源首页就有片）
        let home_items = home_data["items"].as_array().cloned().unwrap_or_default();
        eprintln!("js 源首页自带 {} 条", home_items.len());

        // ---- 2) 列表 ----
        let first_cat = cats[0]["id"].as_str().unwrap_or("real-drama").to_string();
        let cat = eng.invoke(
            "plugin.category",
            json!({ "pluginId": vpid.clone(), "categoryId": first_cat, "page": 1 }),
        );
        eprintln!("js 源 category：ok={} err={:?}", cat.ok, cat.error);
        let cat_items = cat
            .data
            .clone()
            .unwrap_or(json!({}))
            .get("items")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        eprintln!("js 源列表 {} 条", cat_items.len());
        if let Some(err) = cat.error {
            let msg = format!("{} {}", err.code, err.message);
            for bad in ["is not a function", "of undefined", "Cannot read", "not iterable"] {
                assert!(!msg.contains(bad), "js 源 category 宿主层 TypeError：{}", msg);
            }
            eprintln!("列表没出来（网络），跳过详情：{}", msg);
            let _ = std::fs::remove_dir_all(&tmp);
            return;
        }
        assert!(
            !cat_items.is_empty(),
            "js 源列表一条都没有，适配层 category 没接上：{:?}",
            cat.data
        );

        // ---- 3) 详情 + 播放 ----
        let drama_id = cat_items[0]["id"].as_str().unwrap_or_default().to_string();
        eprintln!("首条 id={:?} title={:?}", drama_id, cat_items[0]["title"]);
        let detail = eng.invoke("plugin.detail", json!({ "pluginId": vpid.clone(), "id": drama_id }));
        eprintln!("js 源 detail：ok={} err={:?}", detail.ok, detail.error);
        if let Some(err) = detail.error {
            let msg = format!("{} {}", err.code, err.message);
            for bad in ["is not a function", "of undefined", "Cannot read", "not iterable"] {
                assert!(!msg.contains(bad), "js 源 detail 宿主层 TypeError：{}", msg);
            }
            let _ = std::fs::remove_dir_all(&tmp);
            return;
        }
        let d = detail.data.clone().unwrap_or(json!({}));
        let lines = d["lines"].as_array().cloned().unwrap_or_default();
        let eps = lines
            .first()
            .and_then(|l| l["episodes"].as_array())
            .cloned()
            .unwrap_or_default();
        eprintln!(
            "js 源详情：title={:?} 线路 {} 集数 {}",
            d["title"],
            lines.len(),
            eps.len()
        );
        assert!(!lines.is_empty(), "js 源详情没线路，播不了：{:?}", d);
        assert!(!eps.is_empty(), "js 源详情线路里没集数：{:?}", lines[0]);

        let ep_id = eps[0]["id"].as_str().unwrap_or_default().to_string();
        let line_name = lines[0]["name"].as_str().unwrap_or("").to_string();
        let play = eng.invoke(
            "plugin.play",
            json!({ "pluginId": vpid.clone(), "id": drama_id, "episodeId": ep_id, "line": line_name }),
        );
        eprintln!("js 源 play：ok={} err={:?}", play.ok, play.error);
        if let Some(err) = play.error {
            let msg = format!("{} {}", err.code, err.message);
            for bad in ["is not a function", "of undefined", "Cannot read", "not iterable"] {
                assert!(!msg.contains(bad), "js 源 play 宿主层 TypeError：{}", msg);
            }
            // 源内部取流失败（NO_STREAM / EMPTY_RESPONSE / BUSINESS_xxx）是源端签名或
            // 上游限流，不是宿主 bug。但要区分「宿主把请求丢了」——那种会报
            // E_PERMISSION / 域名未授权 / 地址无效。
            for bad in ["E_PERMISSION", "域名未授权", "地址无效", "E_HTTP"] {
                assert!(!msg.contains(bad), "宿主 HTTP 层没把请求发出去：{}", msg);
            }
            eprintln!("取流失败（源端签名/限流），宿主链路正常：{}", msg);
        } else {
            let p = play.data.clone().unwrap_or(json!({}));
            let streams = p["streams"].as_array().cloned().unwrap_or_default();
            eprintln!(
                "js 源播放流 {} 条，首条={:?}",
                streams.len(),
                streams.first()
            );
            assert!(!streams.is_empty(), "js 源 play 没有 streams：{:?}", p);
        }

        let _ = std::fs::remove_dir_all(&tmp);
    }

    /// 真实 TVBox py 源（`红果-合并集数带弹幕版-修复.py`）端到端。
    ///
    /// 这条覆盖本轮修掉的两个 shim bug：
    /// 1. `_idj_http.exchange` 只读 `reply["code"]`，而 iDuanJu 宿主回的是 `status`，
    ///    状态码恒为 0 → `requests` 的 `status_code` 永远 0，重定向/`raise_for_status`
    ///    全失效（现象：分类能出，列表和播放全空）。
    /// 2. `vod_play_from` 用 `$$$` 分多线路，早期只取第一段，线路键丢失后
    ///    `playerContent(flag, id)` 解析不到线路。
    ///
    /// 真实文件或 Python 不在时跳过。`IDJ_REAL_PY` 可指定路径。
    #[test]
    fn real_tvbox_py_source_lists_and_plays() {
        use crate::CoreEngine;
        use serde_json::json;

        let path = std::env::var("IDJ_REAL_PY")
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|_| {
                std::path::PathBuf::from(r"C://Users//高潮//Desktop//红果-合并集数带弹幕版-修复.py")
            });
        if !path.is_file() {
            eprintln!("跳过：真实 py 源不在（{}）", path.display());
            return;
        }
        let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
        let tvbox = repo_root.join("shared/tvbox/py");
        if !tvbox.join("ios_site").is_dir() {
            eprintln!("跳过：找不到 py shim（{}）", tvbox.display());
            return;
        }
        // 必须是绝对路径：py 子进程的 cwd 不确定，相对路径会解析失败，
        // 结果 shim 没进 sys.path，requests 退回系统真实库，宿主回调彻底失效。
        // Windows 的 canonicalize 会加 `\\?\` 前缀，Python 的 sys.path 认不了，
        // 所以这里只做「绝对化」不做 canonicalize。
        let tvbox = if tvbox.is_absolute() {
            tvbox
        } else {
            std::env::current_dir().unwrap_or_default().join(&tvbox)
        };
        std::env::set_var("IDJ_TVBOX_PY", &tvbox);

        let script = py_source_to_idj1(path.to_string_lossy().as_ref(), "红果短剧");
        let vpid = virtual_plugin_id("py:红果短剧");
        let tmp = std::env::temp_dir().join(format!("idj_real_py_{}", uuid::Uuid::new_v4().simple()));
        let _ = std::fs::create_dir_all(&tmp);
        // 白名单必须靠提取器从脚本里扫出来 —— 生产路径就是这样做的
        // （`compat::hosts::hosts_from_files`）。测试里手写一份会掩盖真实 bug：
        // 少一个 CDN 分片域名，取流就被 SSRF 白名单拦，表现为「只显示分类」。
        let source_text = std::fs::read_to_string(&path).unwrap_or_default();
        let exact = crate::compat::hosts::hosts_in_text(&source_text);
        let hosts = crate::compat::hosts::expand_to_rules(&exact);
        eprintln!("py 源提取域名 {} 条：{:?}", hosts.len(), exact);
        assert!(
            exact.iter().any(|h| h.contains("fqnovel")),
            "提取器没扫到取流域名，播放必然被白名单拦：{:?}",
            exact
        );
        let archive = virtual_plugin_archive_with(
            "py:红果短剧",
            "红果短剧",
            &script,
            &hosts,
            &json!({ "source": "py:红果短剧", "kind": "py", "dataDir": tmp.to_string_lossy().to_string() }),
        );
        let eng = CoreEngine::init(tmp.clone()).unwrap();
        let install = eng.invoke("plugin.install_text", json!({ "text": archive }));
        assert!(install.ok, "py 源安装失败：{:?}", install.error);

        let home = eng.invoke("plugin.home", json!({ "pluginId": vpid.clone() }));
        assert!(home.ok, "py 源 home 失败：{:?}", home.error);
        let home_data = home.data.clone().unwrap_or(json!({}));
        let cats = home_data["categories"].as_array().cloned().unwrap_or_default();
        let names: Vec<String> = cats
            .iter()
            .filter_map(|c| c["name"].as_str().map(|s| s.to_string()))
            .collect();
        eprintln!("py 源分类 {} 个：{:?}", names.len(), names);
        assert!(!names.is_empty(), "py 源没分类：home 的 class 没读到");
        assert!(names.iter().any(|n| n == "真人剧"), "分类缺『真人剧』：{:?}", names);

        let tid = cats
            .iter()
            .find(|c| c["name"] == "真人剧")
            .and_then(|c| c["id"].as_str())
            .unwrap_or("real-drama")
            .to_string();
        let cat = eng.invoke("plugin.category", json!({ "pluginId": vpid.clone(), "categoryId": tid, "page": 1 }));
        eprintln!("py 源 category：ok={} err={:?}", cat.ok, cat.error);
        if let Some(err) = cat.error {
            let msg = format!("{} {}", err.code, err.message);
            for bad in ["is not a function", "of undefined", "Cannot read", "not iterable", "not subscriptable"] {
                assert!(!msg.contains(bad), "py 源 category 适配层错误：{}", msg);
            }
            eprintln!("列表没出来（源端/网络）：{}", msg);
            let _ = std::fs::remove_dir_all(&tmp);
            return;
        }
        let items = cat
            .data
            .clone()
            .unwrap_or(json!({}))
            .get("items")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        eprintln!("py 源列表 {} 条", items.len());
        assert!(!items.is_empty(), "py 源列表一条都没有：{:?}", cat.data);

        let drama_id = items[0]["id"].as_str().unwrap_or_default().to_string();
        let detail = eng.invoke("plugin.detail", json!({ "pluginId": vpid.clone(), "id": drama_id.clone() }));
        eprintln!("py 源 detail：ok={} err={:?}", detail.ok, detail.error);
        if !detail.ok {
            let _ = std::fs::remove_dir_all(&tmp);
            return;
        }
        let d = detail.data.clone().unwrap_or(json!({}));
        let lines = d["lines"].as_array().cloned().unwrap_or_default();
        eprintln!("py 源详情线路 {} 条", lines.len());
        assert!(!lines.is_empty(), "py 源详情没线路：{:?}", d);
        // 真实源有 7 条线路（原画/蓝光/超清/…），这里的 name 必须是线路键
        let line_name = lines[0]["name"].as_str().unwrap_or("").to_string();
        eprintln!("首线 name={:?}（应为线路键，不是『默认线路』）", line_name);
        assert!(
            !line_name.is_empty() && line_name != "默认线路",
            "线路键丢了，播放时 playerContent(flag, id) 会解析不到：{:?}",
            line_name
        );

        let eps = lines[0]["episodes"].as_array().cloned().unwrap_or_default();
        assert!(!eps.is_empty(), "py 源首线没集数");
        let ep_id = eps[0]["id"].as_str().unwrap_or_default().to_string();
        let play = eng.invoke(
            "plugin.play",
            json!({ "pluginId": vpid.clone(), "id": drama_id, "episodeId": ep_id, "line": line_name }),
        );
        eprintln!("py 源 play：ok={} err={:?}", play.ok, play.error);
        if let Some(err) = play.error {
            let msg = format!("{} {}", err.code, err.message);
            // 适配层自身的错误（符号不存在、字段读错）一律算失败。
            for bad in ["is not a function", "of undefined", "Cannot read", "not iterable"] {
                assert!(!msg.contains(bad), "py 源 play 适配层错误：{}", msg);
            }
            // 源端取流失败（风控 / 设备号被拒 / 无可用路由）是软失败：它不抛异常，
            // 而是回 `{parse:1, url: SITE+'/', msg:'红果取流失败：…'}`。适配层必须把
            // 这个 msg 透出来，绝不能把站点首页当播放地址交给播放器 —— 那只会拉到
            // 一段 HTML，UI 上就是「点了播放一直转圈」。
            assert_eq!(err.code, "E_NO_STREAM", "py 源 play 非取流错误：{}", msg);
            eprintln!("py 源取流失败（源端软失败已正确透出）：{}", err.message);
            let _ = std::fs::remove_dir_all(&tmp);
            return;
        }
        let p = play.data.clone().unwrap_or(json!({}));
        let streams = p["streams"].as_array().cloned().unwrap_or_default();
        eprintln!("py 源播放流 {} 条，首条={:?}", streams.len(), streams.first());
        assert!(!streams.is_empty(), "py 源 play 没有 streams：{:?}", p);
        let url = streams[0]["url"].as_str().unwrap_or("");
        assert!(!url.is_empty(), "py 源播放地址为空");
        // 真流必须带媒体扩展名、或在查询串里声明了自己是媒体、或指向宿主本机代理，
        // 不能是站点首页。
        //
        // 红果/CDN 现在给的是「无扩展名 + 查询串」形态：
        //   https://v26-reading-video.qznovelvod.com/…/video/tos/cn/tos-cn-v-6fcc8e/…?
        //     a=8662&…&mime_type=video_mp4&…
        // 只认 `.mp4` 会把这种真流判成软失败，所以查询串里的媒体声明也得算数。
        let lower = url.to_ascii_lowercase();
        let has_ext = [".m3u8", ".mp4", ".m4v", ".flv", ".ts", ".mpd"]
            .iter()
            .any(|ext| lower.contains(ext));
        let declared_media = [
            "mime_type=video",
            "mime=video",
            "format=mp4",
            "format=m3u8",
            "type=video",
            "/video/tos/",
        ]
        .iter()
        .any(|hint| lower.contains(hint));
        let host_proxy = lower.contains("127.0.0.1") || lower.contains("localhost");
        assert!(
            has_ext || declared_media || host_proxy,
            "py 源播放地址不像真流（源端软失败没被拦住）：{}",
            url
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    /// 模块适配器传给 `resolveMedia` 的 task 形状必须和 guoappxp 侧车一致
    /// （`models.Task`：`{dramaId, dramaTitle, chapter, index, total}`）。
    /// 只给 `drama` 对象时，a123 这类按 `task.dramaId` 反解站点 id 的模块会直接抛
    /// 「播放分集信息无效，请刷新详情」。
    #[test]
    fn module_adapter_passes_guoapp_task_shape() {
        let script = module_source_to_idj1("module.exports={};", "a123", "{}", "https://a123tv.com");
        assert!(script.contains("dramaId: __text(drama.id || drama.sourceId || a.id)"));
        assert!(script.contains("dramaTitle:"));
        assert!(script.contains("chapter: chapter"));
        // 没导出 resolveMedia 时用分集自带直链兜底（侧车 ResolveMedia 同样这么做）。
        assert!(script.contains("chapter.videoUrl || chapter.url"));
    }


    /// 真实已装源的全链路探针：拿本机数据目录的**副本**起引擎，逐个源跑
    /// home → category → detail → play，把每一步的返回值/错误原样打出来。
    ///
    /// 排查「某个源分类有、列表空 / 播放取不到流」时用：
    /// `IDJ_DATA_DIR=… cargo test --lib -- --ignored real_installed_sources_probe --nocapture`
    #[test]
    #[ignore = "需要网络 + 本机已装数据；手工排查用"]
    fn real_installed_sources_probe() {
        use crate::CoreEngine;
        use serde_json::json;

        fn copy_dir(src: &std::path::Path, dst: &std::path::Path) {
            std::fs::create_dir_all(dst).unwrap();
            for entry in std::fs::read_dir(src).unwrap() {
                let entry = entry.unwrap();
                let to = dst.join(entry.file_name());
                if entry.file_type().unwrap().is_dir() {
                    copy_dir(&entry.path(), &to);
                } else {
                    let _ = std::fs::copy(entry.path(), &to);
                }
            }
        }


        fn percent_decode(input: &str) -> String {
            let bytes = input.as_bytes();
            let mut out: Vec<u8> = Vec::with_capacity(bytes.len());
            let mut i = 0;
            while i < bytes.len() {
                if bytes[i] == b'%' && i + 2 < bytes.len() {
                    let hex = std::str::from_utf8(&bytes[i + 1..i + 3]).unwrap_or("");
                    if let Ok(byte) = u8::from_str_radix(hex, 16) {
                        out.push(byte);
                        i += 3;
                        continue;
                    }
                }
                out.push(bytes[i]);
                i += 1;
            }
            String::from_utf8_lossy(&out).into_owned()
        }

        let src = std::env::var("IDJ_DATA_DIR").unwrap_or_else(|_| {
            r"C:/Users/高潮/AppData/Roaming/app.iduanju/iduanju_desktop/iduanju_core".to_string()
        });
        let src = std::path::PathBuf::from(src);
        assert!(src.join("state.json").is_file(), "数据目录不对：{}", src.display());
        let tmp = std::env::temp_dir().join(format!("idj_probe_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        copy_dir(&src, &tmp);

        let eng = CoreEngine::init(tmp.clone()).expect("起引擎");

        let targets: Vec<(String, String)> = std::env::var("IDJ_PROBE")
            .unwrap_or_else(|_| {
                "app.idj.compat.6acc46709d88df9d,app.idj.compat.02b0b41edd44e581".to_string()
            })
            .split(',')
            .filter(|s| !s.trim().is_empty())
            .map(|s| (s.trim().to_string(), String::new()))
            .collect();

        for (pid, _) in targets {
            eprintln!("\n================ {pid} ================");
            let home = eng.invoke("plugin.home", json!({ "pluginId": pid.clone() }));
            eprintln!("home ok={} err={:?}", home.ok, home.error);
            let hd = home.data.clone().unwrap_or(json!({}));
            let cats = hd["categories"].as_array().cloned().unwrap_or_default();
            eprintln!("  分类 {} 个：{:?}", cats.len(),
                cats.iter().take(8).map(|c| format!("{}={}", c["name"], c["id"])).collect::<Vec<_>>());
            eprintln!("  首页自带 {} 条", hd["items"].as_array().map(|a| a.len()).unwrap_or(0));
            if cats.is_empty() { continue; }

            let cid = cats[0]["id"].as_str().unwrap_or("").to_string();
            let cat = eng.invoke("plugin.category", json!({ "pluginId": pid.clone(), "categoryId": cid, "page": 1 }));
            eprintln!("category({cid}) ok={} err={:?}", cat.ok, cat.error);
            let cd = cat.data.clone().unwrap_or(json!({}));
            let items = cd["items"].as_array().cloned().unwrap_or_default();
            eprintln!("  列表 {} 条", items.len());
            if let Some(first) = items.first() {
                eprintln!("  首条 id={:?} title={:?}", first["id"], first["title"]);
            } else {
                eprintln!("  列表原始返回：{}", serde_json::to_string(&cd).unwrap_or_default().chars().take(400).collect::<String>());
                continue;
            }

            let did = items[0]["id"].as_str().unwrap_or("").to_string();
            let detail = eng.invoke("plugin.detail", json!({ "pluginId": pid.clone(), "id": did }));
            eprintln!("detail ok={} err={:?}", detail.ok, detail.error);
            let dd = detail.data.clone().unwrap_or(json!({}));
            let lines = dd["lines"].as_array().cloned().unwrap_or_default();
            eprintln!("  线路 {} 条，title={:?}", lines.len(), dd["title"]);
            let Some(line0) = lines.first() else {
                eprintln!("  详情原始返回：{}", serde_json::to_string(&dd).unwrap_or_default().chars().take(400).collect::<String>());
                continue;
            };
            let eps = line0["episodes"].as_array().cloned().unwrap_or_default();
            eprintln!("  首线路 {:?} 集数 {}", line0["name"], eps.len());
            let Some(ep0) = eps.first() else { continue; };

            eprintln!("  首集 id 原文：{}", ep0["id"].as_str().unwrap_or(""));
            if let Some(raw) = ep0["id"].as_str().and_then(|s| s.strip_prefix("idj:")) {
                let decoded = percent_decode(raw);
                eprintln!("  首集 route：{}", decoded.chars().take(700).collect::<String>());
            }
            let play = eng.invoke("plugin.play", json!({
                "pluginId": pid.clone(), "id": did,
                "episodeId": ep0["id"], "line": line0["name"]
            }));
            eprintln!("play ok={} err={:?}", play.ok, play.error);
            let pd = play.data.clone().unwrap_or(json!({}));
            eprintln!("  play 返回：{}", serde_json::to_string(&pd).unwrap_or_default().chars().take(900).collect::<String>());
            // 真流探针：侧车把媒体挂在自己的 /api/media/... 上，光看返回的 URL 不够，
            // 再实际拉一次，确认拿到的是 HLS 而不是空响应。
            if let Some(url) = pd.get("streams").and_then(|v| v.as_array())
                .and_then(|a| a.first()).and_then(|s| s.get("url")).and_then(|v| v.as_str())
                .and_then(|u| u.strip_prefix("http://")) {
                use std::io::{Read, Write};
                let (authority, path) = url.split_once('/').unwrap_or((url, ""));
                let request = format!("GET /{} HTTP/1.1\r\nHost: {}\r\nConnection: close\r\n\r\n", path, authority);
                match std::net::TcpStream::connect(authority) {
                    Ok(mut sock) => {
                        let _ = sock.write_all(request.as_bytes());
                        let mut body = String::new();
                        let _ = sock.read_to_string(&mut body);
                        let status = body.lines().next().unwrap_or("");
                        eprintln!("  实际拉流：{} | HLS={}", status, body.contains("#EXTM3U"));
                    }
                    Err(e) => eprintln!("  实际拉流失败：{}", e),
                }
            }
            let scoped = eng.invoke("logs.list", json!({ "scope": pid.clone() }));
            if let Some(arr) = scoped.data.and_then(|d| d.as_array().cloned()) {
                eprintln!("  ---- 该源日志（{} 条）----", arr.len());
                for l in arr.iter().rev().take(25) {
                    eprintln!("  [{}] {}", l["level"].as_str().unwrap_or(""), l["message"].as_str().unwrap_or(""));
                }
            }
        }

        let logs = eng.invoke("logs.list", json!({}));
        if let Some(arr) = logs.data.and_then(|d| d.as_array().cloned()) {
            eprintln!("\n---------------- 最近日志 ----------------");
            for l in arr.iter().rev().take(60) {
                eprintln!("[{}] {} {}", l["level"].as_str().unwrap_or(""), l["scope"].as_str().unwrap_or(""), l["message"].as_str().unwrap_or(""));
            }
        }

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
