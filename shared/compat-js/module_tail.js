
const __mod = (typeof module !== 'undefined' && module.exports) ? module.exports : {};
function __hasMod(n) { return __mod && typeof __mod[n] === 'function'; }
function __modItem(raw) {
  const d = raw && raw.drama ? raw.drama : (raw || {});
  const v = __mapVod(d);
  const total = Number(d.totalEpisode || d.total || d.episodes || 0) || 0;
  return { id: v.id || __text(d.sourceId || d.id), title: v.title, cover: v.cover,
            desc: v.desc, remarks: v.remarks, total: total, lines: v.lines };
}
const __idj_export = {
  home: async function () {
    const raw = __hasMod('categories') ? await __mod.categories() : [];
    const cats = __rows(raw).map((x) => ({
      id: __cell(x, ['id', 'type_id', 'cateId']),
      name: __cell(x, ['name', 'type_name', 'cateName']),
      isHome: true
    })).filter((c) => c.id && c.name);
    let items = [];
    if (__hasMod('catalogPage')) {
      try {
        const page = await __mod.catalogPage(1, cats.length ? cats[0].id : '');
        items = __rows(page).map(__modItem);
      } catch (e) { items = []; }
    }
    return { categories: cats, items: items };
  },
  category: async function (args) {
    const a = args || {};
    if (!__hasMod('catalogPage')) return { items: [], hasMore: false };
    const raw = await __mod.catalogPage(Number(a.page) || 1, __text(a.id));
    const items = __rows(raw).map(__modItem);
    return { items: items, hasMore: !!(raw && raw.hasMore) };
  },
  search: async function (args) {
    const a = args || {};
    if (!__hasMod('search')) return { items: [] };
    const raw = await __mod.search(Number(a.page) || 1, __text(a.keyword));
    return { items: __rows(raw).map(__modItem) };
  },
  detail: async function (args) {
    const a = args || {};
    if (!__hasMod('detail')) throw host.error('E_UNSUPPORTED', '模块未实现 detail');
    const raw = await __mod.detail(__text(a.id));
    const drama = (raw && raw.drama) ? raw.drama : {};
    const chapters = (raw && Array.isArray(raw.chapters)) ? raw.chapters : [];
    const lines = [{ name: '默认线路', episodes: chapters.map((c, i) => ({
      id: __cell(c, ['task']) || __route({ drama: drama, chapter: c, index: i }),
      name: __cell(c, ['title', 'name']) || ('第 ' + (i + 1) + ' 集'),
      rawId: __cell(c, ['id', 'currentEpisode']) || String(i + 1)
    })) }];
    return { title: __cell(drama, ['title', 'name']) || __text(a.id),
              cover: __cell(drama, ['cover', 'pic']),
              desc: __cell(drama, ['desc', 'intro', 'description']),
              lines: lines };
  },
  play: async function (args) {
    const a = args || {};
    const ep = (typeof a.episodeId === 'object') ? a.episodeId : __unroute(a.episodeId);
    const fallback = __text(a.episodeId);
    if (!ep) return { streams: __streams(null, fallback) };
    const drama = ep.drama || {};
    const chapter = ep.chapter || {};
    // 模块没导出 resolveMedia 时，分集自己就带直链（采集站常见），直接用；
    // 参考实现 `ResolveMedia` 也是这么兜底的。
    if (!__hasMod('resolveMedia')) {
      const direct = __text(chapter.videoUrl || chapter.url);
      return { streams: __streams(direct ? { url: direct, referer: chapter.referer } : null, fallback) };
    }
    // task 的形状必须和 guoappxp 侧车一致（`models.Task`）：
    //   { dramaId, dramaTitle, chapter, index, total }
    // 只给 `drama` 对象是不够的 —— 模块是按 `task.dramaId` 反解站点 id 的
    // （a123：`dramaId.indexOf(':')` 之后取后半段），拿不到就直接抛
    // 「播放分集信息无效，请刷新详情」。
    const raw = await __mod.resolveMedia({
      dramaId: __text(drama.id || drama.sourceId || a.id),
      dramaTitle: __text(drama.title || drama.name),
      chapter: chapter,
      index: Number(ep.index) || 0,
      total: Number(drama.totalEpisode || drama.total) || 0
    });
    return { streams: __streams(raw, fallback) };
  }
};
