var meta = {
  id: "demo-js",
  name: "演示 JS 源",
  version: "1.0.0",
  type: "video",
  author: "fixture",
  icon: "",
  description: "兼容层回归用最小 CatPawOpen 脚本",
  requiresAuth: false,
  features: ["search"]
};

var HOST = "https://js.example.com";

var spider = {
  home: function (filter, extend) {
    return [
      { type_id: "1", type_name: "电影" },
      { type_id: "2", type_name: "剧集" }
    ];
  },

  category: function (content, filter, extend) {
    return {
      list: [
        {
          vod_id: "1001",
          vod_name: "演示影片一",
          vod_pic: HOST + "/pic/1001.jpg",
          vod_remarks: "更新至 2 集",
          vod_play_from: "line1",
          vod_play_url: "第1集$" + HOST + "/play/1001-1.m3u8#第2集$" + HOST + "/play/1001-2.m3u8"
        }
      ],
      page: 1,
      pagecount: 1,
      total: 1
    };
  },

  search: function (keyword, quick, page) {
    return { list: [], page: 1, pagecount: 0, total: 0 };
  },

  detail: function (id) {
    return {
      list: [
        {
          vod_id: String(id),
          vod_name: "演示影片一",
          vod_pic: HOST + "/pic/1001.jpg",
          vod_content: "回归用例",
          vod_play_from: "line1",
          vod_play_url: "第1集$" + HOST + "/play/1001-1.m3u8"
        }
      ]
    };
  },

  play: function (flag, id, flags) {
    return { parse: 0, url: id, header: { Referer: HOST + "/" } };
  }
};
