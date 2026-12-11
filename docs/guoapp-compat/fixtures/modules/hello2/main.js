var BASE = "https://example.org";

module.exports = {
  categories: function () {
    return [{ id: "all", name: "全部" }];
  },
  catalogPage: function (page) {
    if (page > 1) return { items: [], more: false };
    return {
      items: [
        {
          id: host.dramaId("9"),
          source: host.source,
          sourceId: "9",
          title: "示例影片九",
          episodes: 1,
          category: "all"
        }
      ],
      more: false
    };
  },
  detail: function (sourceId) {
    return {
      drama: {
        id: host.dramaId(String(sourceId)),
        source: host.source,
        sourceId: String(sourceId),
        title: "示例影片九",
        episodes: 1
      },
      chapters: [
        { id: host.chapterId(String(sourceId), "0"), title: "正片", videoUrl: BASE + "/demo.mp4" }
      ]
    };
  }
};
