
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
