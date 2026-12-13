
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
