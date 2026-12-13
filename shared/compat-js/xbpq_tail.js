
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
