package com.iduanjunew.app.core.compat

import java.net.URLDecoder
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * XBPQ 规则引擎的行为测试：用「给定页面 → 期望动作结果」的固定样本对齐 Go 侧车。
 *
 * 这些样本对应桌面 `provider_xbpq.go` 的实测形态（分类串、`&&` 截取、`$$$` 多线路、
 * 分隔符自适应、`j:` JSON 模式、`p:` 选择器），改动引擎前后都必须全绿。
 */
class XbpqEngineTest {

    private class Stub(private val pages: Map<String, String>) {
        val calls = ArrayList<String>()
        fun fetch(spec: String, referer: String, headers: Map<String, String>): String {
            calls.add(spec)
            return pages[spec] ?: throw PluginError("E_NETWORK", "测试没有准备这个地址：$spec")
        }
    }

    private fun engine(pages: Map<String, String>): Pair<XbpqEngine, Stub> {
        val stub = Stub(pages)
        return XbpqEngine(stub::fetch) to stub
    }

    private fun ruleOf(vararg pairs: Pair<String, String>): String =
        JSONObject().apply { for ((key, value) in pairs) put(key, value) }.toString()

    private fun decodeId(id: String): String = URLDecoder.decode(id.removePrefix("u"), "UTF-8")

    @Test
    fun categoriesKeepMainAndSubEntries() {
        val (engine, _) = engine(emptyMap())
        val rule = ruleOf(
            "主页url" to "https://demo.test",
            "分类url" to "https://demo.test/list/{cateId}/{catePg}.html",
            "分类" to "电视剧\$1#电影\$2||1--动作片\$11#喜剧片\$12",
        )
        val out = engine.run(rule, "测试源", JSONObject().put("action", "categories")) as JSONObject
        val rows = out.getJSONArray("class")
        val pairs = (0 until rows.length()).map {
            rows.getJSONObject(it).getString("id") to rows.getJSONObject(it).getString("name")
        }
        assertEquals(listOf("1" to "电视剧", "2" to "电影", "11" to "动作片", "12" to "喜剧片"), pairs)
    }

    @Test
    fun catalogCutsItemsAndAbsolutizesLinks() {
        val pageUrl = "https://demo.test/list/1/1.html"
        val html = """
            <html><body><ul>
              <li class="item"><a href="/detail/1.html" title="第一季"><img data-src="/c1.jpg"></a><span>更新至5集</span></li>
              <li class="item"><a href="/detail/2.html" title="第二季"><img data-src="/c2.jpg"></a><span>全12集</span></li>
            </ul></body></html>
        """.trimIndent()
        val (engine, stub) = engine(mapOf(pageUrl to html))
        val rule = ruleOf(
            "主页url" to "https://demo.test",
            "分类url" to "https://demo.test/list/{cateId}/{catePg}.html",
            "分类" to "电视剧\$1",
            "数组" to "<li class=\"item\"&&</li>",
            "标题" to "title=\"&&\"",
            "链接" to "href=\"&&\"",
            "图片" to "data-src=\"&&\"",
            "副标题" to "<span>&&</span>",
        )
        val out = engine.run(rule, "测试源", JSONObject().put("action", "catalog").put("page", 1)) as JSONObject
        assertEquals(listOf(pageUrl), stub.calls)
        val items = out.getJSONArray("items")
        assertEquals(2, items.length())
        val first = items.getJSONObject(0)
        assertEquals("第一季", first.getString("title"))
        assertEquals("https://demo.test/detail/1.html", decodeId(first.getString("sourceId")))
        assertEquals("https://demo.test/c1.jpg", first.getString("cover"))
        assertEquals("更新至5集", first.getString("remark"))
    }

    @Test
    fun detailBuildsChaptersAndAbsolutizesPlayLinks() {
        val detailUrl = "https://demo.test/detail/7.html"
        val html = """
            <html><head><meta property="og:image" content="/cover.jpg"></head><body>
            <h1>测试剧</h1>
            <ul class="playlist">
              <li><a href="/play/7-1.html">第1集</a></li>
              <li><a href="/play/7-2.html">第2集</a></li>
            </ul></body></html>
        """.trimIndent()
        val (engine, _) = engine(mapOf(detailUrl to html))
        val rule = ruleOf(
            "主页url" to "https://demo.test",
            "分类url" to "https://demo.test/list/{cateId}/{catePg}.html",
            "详情url" to "https://demo.test/detail/{id}.html",
            "播放数组" to "<ul class=\"playlist\"&&</ul>",
            "播放标题" to ">&&</a>",
            "播放链接" to "href=\"&&\"",
        )
        val payload = JSONObject().put("action", "detail").put("drama", JSONObject().put("sourceId", "7"))
        val out = engine.run(rule, "测试源", payload) as JSONObject
        val chapters = out.getJSONArray("chapters")
        assertEquals(2, chapters.length())
        assertEquals("第1集", chapters.getJSONObject(0).getString("title"))
        assertEquals("https://demo.test/play/7-1.html", chapters.getJSONObject(0).getString("url"))
        val drama = out.getJSONObject("drama")
        assertEquals("测试剧", drama.getString("title"))
        assertEquals("https://demo.test/cover.jpg", drama.getString("cover"))
    }

    @Test
    fun playArrayWithHashSeparatorAndRouteArray() {
        val detailUrl = "https://demo.test/vod/9.html"
        val html = """
            <html><body>
              <div class="module-play-list-content">
                <a href="/play/9-1-1.html">第1集</a><a href="/play/9-1-2.html">第2集</a>
              </div>
              <div class="module-play-list-content">
                <a href="/play/9-2-1.html">第1集</a><a href="/play/9-2-2.html">第2集</a>
              </div>
            </body></html>
        """.trimIndent()
        val (engine, _) = engine(mapOf(detailUrl to html))
        val rule = ruleOf(
            "主页url" to "https://demo.test",
            "分类url" to "https://demo.test/list/{cateId}/{catePg}.html",
            "详情url" to "https://demo.test/vod/{id}.html",
            // 线路容器（每条线路一段），引擎用 $$$ 拼起来后取集数最多的一条
            "线路数组" to "class=\"module-play-list-content\"&&</div>",
            "播放数组" to "第0段不会命中&&</div>",
            "播放列表" to "<a",
            "播放标题" to ">&&</a>",
            "播放链接" to "href=\"&&\"",
        )
        val payload = JSONObject().put("action", "detail").put("drama", JSONObject().put("sourceId", "9"))
        val out = engine.run(rule, "测试源", payload) as JSONObject
        val chapters = out.getJSONArray("chapters")
        assertEquals(2, chapters.length())
        assertEquals("https://demo.test/play/9-1-1.html", chapters.getJSONObject(0).getString("url"))
    }

    @Test
    fun jsonModeRuleReadsApiPayload() {
        val apiUrl = "https://demo.test/api.php/provide/vod/?ac=list&pg=1"
        val body = """
            {"code":1,"data":{"list":[
              {"vod_id":101,"vod_name":"甲","vod_pic":"https://img.test/a.jpg","vod_remarks":"更新至3集"},
              {"vod_id":102,"vod_name":"乙","vod_pic":"https://img.test/b.jpg","vod_remarks":"全10集"}
            ]}}
        """.trimIndent()
        val (engine, _) = engine(mapOf(apiUrl to body))
        val rule = ruleOf(
            "主页url" to "https://demo.test",
            "分类url" to "https://demo.test/api.php/provide/vod/?ac=list&pg={catePg}",
            "数组" to "j:data.list",
            "标题" to "j:vod_name",
            "图片" to "j:vod_pic",
            "副标题" to "j:vod_remarks",
            "链接" to "/index.php/vod/detail/id/+j:vod_id+.html",
            "详情url" to "/index.php/vod/detail/id/{id}.html",
        )
        val out = engine.run(rule, "测试源", JSONObject().put("action", "catalog").put("page", 1)) as JSONObject
        val items = out.getJSONArray("items")
        assertEquals(2, items.length())
        assertEquals("甲", items.getJSONObject(0).getString("title"))
        // 规则写了 详情url（数字 ID 模板）：ID 取数字，详情阶段可无损还原
        assertEquals("101", items.getJSONObject(0).getString("sourceId"))
        assertEquals("https://img.test/a.jpg", items.getJSONObject(0).getString("cover"))
    }

    @Test
    fun resolveFollowsPlayerDataAndKeepsReferer() {
        val playUrl = "https://demo.test/play/7-1.html"
        val html = """
            <html><body><script>var player_aaaa={"url":"https:\/\/cdn.test\/v\/a.m3u8","from":"ck"};</script></body></html>
        """.trimIndent()
        val (engine, _) = engine(mapOf(playUrl to html))
        val rule = ruleOf(
            "主页url" to "https://demo.test",
            "分类url" to "https://demo.test/list/{cateId}/{catePg}.html",
            "头部集合" to "Referer\$https://demo.test/",
        )
        val chapter = JSONObject().put("url", playUrl).put("pageUrl", playUrl).put("title", "第1集")
        val out = engine.run(
            rule,
            "测试源",
            JSONObject().put("action", "resolve").put("chapter", chapter),
        ) as JSONObject
        assertEquals("https://cdn.test/v/a.m3u8", out.getString("url"))
        assertEquals("https://demo.test/", out.getJSONObject("headers").getString("Referer"))
    }

    @Test
    fun directMediaChapterSkipsPageFetch() {
        val (engine, stub) = engine(emptyMap())
        val rule = ruleOf(
            "主页url" to "https://demo.test",
            "分类url" to "https://demo.test/list/{cateId}/{catePg}.html",
        )
        val chapter = JSONObject().put("url", "https://cdn.test/x.m3u8?t=1")
        val out = engine.run(rule, "测试源", JSONObject().put("action", "resolve").put("chapter", chapter)) as JSONObject
        assertEquals("https://cdn.test/x.m3u8?t=1", out.getString("url"))
        assertTrue(stub.calls.isEmpty())
    }

    @Test
    fun templateFillsMissingFieldsForMacCms() {
        val rule = XbpqRule.parse(
            ruleOf(
                "分类url" to "https://demo.test/index.php/vod/show/id/{cateId}.html",
                "分类" to "电视剧\$1",
            ),
        )
        assertNotNull(rule)
        val target = rule!!
        // 主页由 分类url 推导（路径保留，与 Go 的 xbpqRule.homeURL 同行为）
        assertEquals("https://demo.test/index.php/vod/show/id/{cateId}.html", target.homeUrl())
        // 模板补出列表层与播放层默认值，规则本身没写
        assertTrue(target.field("数组").contains("myui-vodlist__thumb"))
        assertTrue(target.field("播放数组").contains("stui-content__playlist"))
        assertEquals("https://demo.test/index.php/vod/search.html?wd={wd}", target.field("搜索url"))
    }

    @Test
    fun cleanEmptySegmentsDropsBlankFilters() {
        // MacCMS 路径式 URL 的空筛选段必须整段删，否则站点直接 404
        assertEquals(
            "https://demo.test/show/12/1.html",
            XbpqRule.cleanEmptySegments("https://demo.test/show/12/year//1.html"),
        )
        assertEquals(
            "https://demo.test/show/12.html",
            XbpqRule.cleanEmptySegments("https://demo.test/show/12/year/.html"),
        )
        assertEquals(
            "https://demo.test/list/1?cateId=1",
            XbpqRule.cleanEmptySegments("https://demo.test/list/1?cateId=1&year=&area="),
        )
    }

    @Test
    fun anchorWildcardAndEscapedSeparator() {
        val html = "<div id=\"a\">甲</div><div id=\"b\">乙</div>"
        // * 惰性通配：只吃到第一个 >，不会跨标签
        assertEquals("甲", XbpqCut.cutOnce(html, "<div id=*>&&</div>"))
        // \& 转义：这串 && 不是分隔符，整条 pattern 退化成字面量
        assertEquals(1, XbpqCut.splitUnescaped("a\\&&b", "&&").size)
        assertEquals(2, XbpqCut.splitUnescaped("a&&b", "&&").size)
    }
}
