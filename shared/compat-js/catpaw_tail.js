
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
