import XCTest
@testable import STV

/// XBPQ 规则引擎的端上对拍：与 `android/core/src/test/kotlin/.../XbpqEngineTest.kt` 同用例同断言。
///
/// 两端共用同一批「给定页面 → 期望动作结果」样本（Go 侧车 `provider_xbpq.go` 的实测形态），
/// 任何一端改动引擎后这里必须全绿，否则规则命中率会静默漂移。
/// 跑法：`xcodebuild test -scheme STV -only-testing:STVTests/XbpqEngineTests`
final class XbpqEngineTests: XCTestCase {

    private final class Stub {
        private let pages: [String: String]
        private(set) var calls: [String] = []

        init(_ pages: [String: String]) {
            self.pages = pages
        }

        func fetch(_ spec: String, _ referer: String, _ headers: [String: String]) throws -> String {
            calls.append(spec)
            guard let page = pages[spec] else {
                throw PluginError.runtime(code: "E_NETWORK", message: "测试没有准备这个地址：\(spec)")
            }
            return page
        }
    }

    private func makeEngine(_ pages: [String: String]) -> (XbpqEngine, Stub) {
        let stub = Stub(pages)
        return (XbpqEngine(fetch: stub.fetch), stub)
    }

    private func ruleJSON(_ pairs: [(String, String)]) -> String {
        var object: [String: Any] = [:]
        for (key, value) in pairs { object[key] = value }
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    /// `u` 前缀 ID 还原成整条链接（与 Android `URLDecoder` 一致）。
    private func decodeId(_ id: String) -> String {
        let body = String(id.dropFirst())
        return body.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? body
    }

    func testCategoriesKeepMainAndSubEntries() throws {
        let (engine, _) = makeEngine([:])
        let rule = ruleJSON([
            ("主页url", "https://demo.test"),
            ("分类url", "https://demo.test/list/{cateId}/{catePg}.html"),
            ("分类", "电视剧$1#电影$2||1--动作片$11#喜剧片$12"),
        ])
        let out = try engine.run(ruleText: rule, name: "测试源", payload: ["action": "categories"]) as? [String: Any]
        let rows = try XCTUnwrap(out?["class"] as? [[String: Any]])
        let pairs = rows.map { ((($0["id"] as? String) ?? "") + "=" + (($0["name"] as? String) ?? "")) }
        XCTAssertEqual(pairs, ["1=电视剧", "2=电影", "11=动作片", "12=喜剧片"])
    }

    func testCatalogCutsItemsAndAbsolutizesLinks() throws {
        let pageUrl = "https://demo.test/list/1/1.html"
        let html = #"""
        <html><body><ul>
          <li class="item"><a href="/detail/1.html" title="第一季"><img data-src="/c1.jpg"></a><span>更新至5集</span></li>
          <li class="item"><a href="/detail/2.html" title="第二季"><img data-src="/c2.jpg"></a><span>全12集</span></li>
        </ul></body></html>
        """#
        let (engine, stub) = makeEngine([pageUrl: html])
        let rule = ruleJSON([
            ("主页url", "https://demo.test"),
            ("分类url", "https://demo.test/list/{cateId}/{catePg}.html"),
            ("分类", "电视剧$1"),
            ("数组", "<li class=\"item\"&&</li>"),
            ("标题", "title=\"&&\""),
            ("链接", "href=\"&&\""),
            ("图片", "data-src=\"&&\""),
            ("副标题", "<span>&&</span>"),
        ])
        let out = try engine.run(ruleText: rule, name: "测试源", payload: ["action": "catalog", "page": 1]) as? [String: Any]
        XCTAssertEqual(stub.calls, [pageUrl])
        let items = try XCTUnwrap(out?["items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 2)
        let first = try XCTUnwrap(items.first)
        XCTAssertEqual(first["title"] as? String, "第一季")
        XCTAssertEqual(decodeId(first["sourceId"] as? String ?? ""), "https://demo.test/detail/1.html")
        XCTAssertEqual(first["cover"] as? String, "https://demo.test/c1.jpg")
        XCTAssertEqual(first["remark"] as? String, "更新至5集")
    }

    func testDetailBuildsChaptersAndAbsolutizesPlayLinks() throws {
        let detailUrl = "https://demo.test/detail/7.html"
        let html = #"""
        <html><head><meta property="og:image" content="/cover.jpg"></head><body>
        <h1>测试剧</h1>
        <ul class="playlist">
          <li><a href="/play/7-1.html">第1集</a></li>
          <li><a href="/play/7-2.html">第2集</a></li>
        </ul></body></html>
        """#
        let (engine, _) = makeEngine([detailUrl: html])
        let rule = ruleJSON([
            ("主页url", "https://demo.test"),
            ("分类url", "https://demo.test/list/{cateId}/{catePg}.html"),
            ("详情url", "https://demo.test/detail/{id}.html"),
            ("播放数组", "<ul class=\"playlist\"&&</ul>"),
            ("播放标题", ">&&</a>"),
            ("播放链接", "href=\"&&\""),
        ])
        let payload: [String: Any] = ["action": "detail", "drama": ["sourceId": "7"]]
        let out = try engine.run(ruleText: rule, name: "测试源", payload: payload) as? [String: Any]
        let chapters = try XCTUnwrap(out?["chapters"] as? [[String: Any]])
        XCTAssertEqual(chapters.count, 2)
        XCTAssertEqual(chapters.first?["title"] as? String, "第1集")
        XCTAssertEqual(chapters.first?["url"] as? String, "https://demo.test/play/7-1.html")
        let drama = try XCTUnwrap(out?["drama"] as? [String: Any])
        XCTAssertEqual(drama["title"] as? String, "测试剧")
        XCTAssertEqual(drama["cover"] as? String, "https://demo.test/cover.jpg")
    }

    func testPlayArrayWithHashSeparatorAndRouteArray() throws {
        let detailUrl = "https://demo.test/vod/9.html"
        let html = #"""
        <html><body>
          <div class="module-play-list-content">
            <a href="/play/9-1-1.html">第1集</a><a href="/play/9-1-2.html">第2集</a>
          </div>
          <div class="module-play-list-content">
            <a href="/play/9-2-1.html">第1集</a><a href="/play/9-2-2.html">第2集</a>
          </div>
        </body></html>
        """#
        let (engine, _) = makeEngine([detailUrl: html])
        let rule = ruleJSON([
            ("主页url", "https://demo.test"),
            ("分类url", "https://demo.test/list/{cateId}/{catePg}.html"),
            ("详情url", "https://demo.test/vod/{id}.html"),
            // 线路容器（每条线路一段），引擎用 $$$ 拼起来后取集数最多的一条
            ("线路数组", "class=\"module-play-list-content\"&&</div>"),
            ("播放数组", "第0段不会命中&&</div>"),
            ("播放列表", "<a"),
            ("播放标题", ">&&</a>"),
            ("播放链接", "href=\"&&\""),
        ])
        let payload: [String: Any] = ["action": "detail", "drama": ["sourceId": "9"]]
        let out = try engine.run(ruleText: rule, name: "测试源", payload: payload) as? [String: Any]
        let chapters = try XCTUnwrap(out?["chapters"] as? [[String: Any]])
        XCTAssertEqual(chapters.count, 2)
        XCTAssertEqual(chapters.first?["url"] as? String, "https://demo.test/play/9-1-1.html")
    }

    func testJSONModeRuleReadsAPIPayload() throws {
        let apiUrl = "https://demo.test/api.php/provide/vod/?ac=list&pg=1"
        let body = #"""
        {"code":1,"data":{"list":[
          {"vod_id":101,"vod_name":"甲","vod_pic":"https://img.test/a.jpg","vod_remarks":"更新至3集"},
          {"vod_id":102,"vod_name":"乙","vod_pic":"https://img.test/b.jpg","vod_remarks":"全10集"}
        ]}}
        """#
        let (engine, _) = makeEngine([apiUrl: body])
        let rule = ruleJSON([
            ("主页url", "https://demo.test"),
            ("分类url", "https://demo.test/api.php/provide/vod/?ac=list&pg={catePg}"),
            ("数组", "j:data.list"),
            ("标题", "j:vod_name"),
            ("图片", "j:vod_pic"),
            ("副标题", "j:vod_remarks"),
            ("链接", "/index.php/vod/detail/id/+j:vod_id+.html"),
            ("详情url", "/index.php/vod/detail/id/{id}.html"),
        ])
        let out = try engine.run(ruleText: rule, name: "测试源", payload: ["action": "catalog", "page": 1]) as? [String: Any]
        let items = try XCTUnwrap(out?["items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.first?["title"] as? String, "甲")
        // 规则写了 详情url（数字 ID 模板）：ID 取数字，详情阶段可无损还原
        XCTAssertEqual(items.first?["sourceId"] as? String, "101")
        XCTAssertEqual(items.first?["cover"] as? String, "https://img.test/a.jpg")
    }

    func testResolveFollowsPlayerDataAndKeepsReferer() throws {
        let playUrl = "https://demo.test/play/7-1.html"
        let html = #"""
        <html><body><script>var player_aaaa={"url":"https:\/\/cdn.test\/v\/a.m3u8","from":"ck"};</script></body></html>
        """#
        let (engine, _) = makeEngine([playUrl: html])
        let rule = ruleJSON([
            ("主页url", "https://demo.test"),
            ("分类url", "https://demo.test/list/{cateId}/{catePg}.html"),
            ("头部集合", "Referer$https://demo.test/"),
        ])
        let chapter: [String: Any] = ["url": playUrl, "pageUrl": playUrl, "title": "第1集"]
        let out = try engine.run(
            ruleText: rule,
            name: "测试源",
            payload: ["action": "resolve", "chapter": chapter]
        ) as? [String: Any]
        XCTAssertEqual(out?["url"] as? String, "https://cdn.test/v/a.m3u8")
        let headers = try XCTUnwrap(out?["headers"] as? [String: String])
        XCTAssertEqual(headers["Referer"], "https://demo.test/")
    }

    func testDirectMediaChapterSkipsPageFetch() throws {
        let (engine, stub) = makeEngine([:])
        let rule = ruleJSON([
            ("主页url", "https://demo.test"),
            ("分类url", "https://demo.test/list/{cateId}/{catePg}.html"),
        ])
        let chapter: [String: Any] = ["url": "https://cdn.test/x.m3u8?t=1"]
        let out = try engine.run(
            ruleText: rule,
            name: "测试源",
            payload: ["action": "resolve", "chapter": chapter]
        ) as? [String: Any]
        XCTAssertEqual(out?["url"] as? String, "https://cdn.test/x.m3u8?t=1")
        XCTAssertTrue(stub.calls.isEmpty)
    }

    func testTemplateFillsMissingFieldsForMacCMS() throws {
        let rule = try XCTUnwrap(XbpqRule.parse(ruleJSON([
            ("分类url", "https://demo.test/index.php/vod/show/id/{cateId}.html"),
            ("分类", "电视剧$1"),
        ])))
        // 主页由 分类url 推导（路径保留，与 Go 的 xbpqRule.homeURL 同行为）
        XCTAssertEqual(rule.homeUrl(), "https://demo.test/index.php/vod/show/id/{cateId}.html")
        // 模板补出列表层与播放层默认值，规则本身没写
        XCTAssertTrue(rule.field("数组").contains("myui-vodlist__thumb"))
        XCTAssertTrue(rule.field("播放数组").contains("stui-content__playlist"))
        XCTAssertEqual(rule.field("搜索url"), "https://demo.test/index.php/vod/search.html?wd={wd}")
    }

    func testCleanEmptySegmentsDropsBlankFilters() {
        // MacCMS 路径式 URL 的空筛选段必须整段删，否则站点直接 404
        XCTAssertEqual(
            XbpqRule.cleanEmptySegments("https://demo.test/show/12/year//1.html"),
            "https://demo.test/show/12/1.html"
        )
        XCTAssertEqual(
            XbpqRule.cleanEmptySegments("https://demo.test/show/12/year/.html"),
            "https://demo.test/show/12.html"
        )
        XCTAssertEqual(
            XbpqRule.cleanEmptySegments("https://demo.test/list/1?cateId=1&year=&area="),
            "https://demo.test/list/1?cateId=1"
        )
    }

    func testAnchorWildcardAndEscapedSeparator() {
        let html = #"<div id="a">甲</div><div id="b">乙</div>"#
        // * 惰性通配：只吃到第一个 >，不会跨标签
        XCTAssertEqual(XbpqCut.cutOnce(html, "<div id=*>&&</div>"), "甲")
        // \& 转义：这串 && 不是分隔符，整条 pattern 退化成字面量
        XCTAssertEqual(XbpqCut.splitUnescaped(#"a\&&b"#, "&&").count, 1)
        XCTAssertEqual(XbpqCut.splitUnescaped("a&&b", "&&").count, 2)
    }
}
