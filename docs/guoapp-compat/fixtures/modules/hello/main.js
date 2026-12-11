// 兼容层回归用最小模块：不联网，返回固定数据。
// 覆盖 host 的 P0 成员中最常用的几个：source / dramaId / chapterId / baseUrl / utf8Encode。
var CATEGORIES = [
  { id: "movie", name: "电影" },
  { id: "tv", name: "剧集" }
];

var ROWS = [
  { id: "1", title: "示例影片一", cover: "/cover/1.txt", remarks: "共 2 集", category: "movie" },
  { id: "2", title: "示例影片二", cover: "/cover/2.txt", remarks: "共 1 集", category: "tv" }
];

function dramaOf(row) {
  var sourceId = String(row.id);
  return {
    id: host.dramaId(sourceId),
    source: host.source,
    sourceId: sourceId,
    title: row.title,
    description: row.remarks,
    cover: host.baseUrl() + row.cover,
    episodes: 2,
    category: row.category,
    vip: false
  };
}

module.exports = {
  categories: function (force) {
    return CATEGORIES;
  },

  catalogPage: function (page, category) {
    if (page > 1) {
      return { items: [], more: false };
    }
    var items = [];
    for (var i = 0; i < ROWS.length; i++) {
      if (category && ROWS[i].category !== category) {
        continue;
      }
      items.push(dramaOf(ROWS[i]));
    }
    return { items: items, more: false };
  },

  search: function (page, query) {
    var items = [];
    var needle = host.utf8Decode(host.utf8Encode(String(query || "").toLowerCase()));
    for (var i = 0; i < ROWS.length; i++) {
      if (needle && ROWS[i].title.toLowerCase().indexOf(needle) < 0) {
        continue;
      }
      items.push(dramaOf(ROWS[i]));
    }
    return { items: items, more: false };
  },

  detail: function (sourceId) {
    var row = null;
    for (var i = 0; i < ROWS.length; i++) {
      if (String(ROWS[i].id) === String(sourceId)) {
        row = ROWS[i];
      }
    }
    if (!row) {
      throw new Error("示例站没有这个影片");
    }
    var drama = dramaOf(row);
    var chapters = [
      {
        id: host.chapterId(String(row.id), "0"),
        title: "第 1 集",
        videoUrl: "",
        referer: host.baseUrl() + "/"
      },
      {
        id: host.chapterId(String(row.id), "1"),
        title: "第 2 集",
        videoUrl: "",
        referer: host.baseUrl() + "/"
      }
    ];
    return { drama: drama, chapters: chapters };
  },

  resolveMedia: function (task) {
    // 回归包不联网，直接给一个固定的测试直链。
    return { url: host.baseUrl() + "/media/demo.m3u8", referer: host.baseUrl() + "/" };
  }
};
