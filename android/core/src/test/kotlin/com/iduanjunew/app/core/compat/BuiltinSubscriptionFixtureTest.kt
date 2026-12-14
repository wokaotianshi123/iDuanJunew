package com.iduanjunew.app.core.compat

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 五个内置订阅（`BuiltinSubscriptions.kt` 的清单）全部用**真实抓取**的响应验证。
 *
 * fixtures 于 2026-12-14 从 `ghproxy.net` 镜像实际下载：
 * - `xiaoguo-js.json`  小果 js 源（3 条，`.\x.js` 相对路径）
 * - `xiaoguo-py.json`  小果 py 源（144 条，同上）
 * - `hongguo-xbpq.json` 网页 XBPQ（`format=duanju-custom-sources` + 36 sites，带 rule）
 * - `hongguo-jgcj.json` 采集站合集（同上 + 37 sites，rule 为空、type=json）
 * - `module-index.json` 在线模块仓库（`format:1` + 19 modules）
 *
 * 这五个文件是「用户点内置订阅时到底会发生什么」的唯一可信依据。
 */
class BuiltinSubscriptionFixtureTest {

    private fun text(name: String): String = String(bytes(name), Charsets.UTF_8)

    private fun bytes(name: String): ByteArray =
        BuiltinSubscriptionFixtureTest::class.java.getResourceAsStream("/compat-fixtures/$name")!!
            .use { it.readBytes() }

    // ---------------------------------------------------------------- 识别

    @Test
    fun jsSubscriptionIsRecognized() {
        val r = CompatDetect.detect(text = text("xiaoguo-js.json"), fileName = "xiaoguo.json")
        assertTrue("js 订阅识别失败：${r.reason}", r.ok)
        assertEquals(CompatDetect.Carrier.JsSubscription, r.carrier)
        assertEquals(3, r.entries)
    }

    @Test
    fun pySubscriptionIsRecognized() {
        val r = CompatDetect.detect(text = text("xiaoguo-py.json"), fileName = "xiaoguo.json")
        assertTrue("py 订阅识别失败：${r.reason}", r.ok)
        assertEquals(CompatDetect.Carrier.PySubscription, r.carrier)
        assertEquals(144, r.entries)
    }

    @Test
    fun xbpqBatchIsRecognized() {
        val r = CompatDetect.detect(text = text("hongguo-xbpq.json"), fileName = "config.json")
        assertTrue("XBPQ 合集识别失败：${r.reason}", r.ok)
        assertEquals(CompatDetect.Carrier.XbpqBatch, r.carrier)
        assertEquals(36, r.entries)
    }

    @Test
    fun collectBatchIsRecognized() {
        val r = CompatDetect.detect(text = text("hongguo-jgcj.json"), fileName = "hongguo.json")
        assertTrue("采集站合集识别失败：${r.reason}", r.ok)
        assertEquals(CompatDetect.Carrier.XbpqBatch, r.carrier)
        assertEquals(37, r.entries)
    }

    @Test
    fun moduleIndexIsRecognized() {
        val r = CompatDetect.detect(bytes = bytes("module-index.json"), fileName = "index.json")
        assertTrue("模块仓库识别失败：${r.reason}", r.ok)
        assertEquals(CompatDetect.Carrier.ModuleIndex, r.carrier)
        assertEquals(19, r.entries)
    }

    // ---------------------------------------------------------------- 条目展开

    @Test
    fun jsSubscriptionEntriesAllResolve() {
        val rows = Subscription.entries(
            text("xiaoguo-js.json"),
            "https://ghproxy.net/https://raw.githubusercontent.com/wokaotianshi123/config/refs/heads/main/xiaoguojs/xiaoguo.json",
        )
        assertEquals(3, rows.size)
        assertEquals(listOf("官方免费短剧", "红果显季", "国产剧网"), rows.map { it.name })
        for (row in rows) {
            assertTrue("${row.name} 没解析成绝对地址：${row.url}", row.url.startsWith("https://"))
            assertTrue("${row.name} 地址没按清单目录拼：${row.url}", row.url.contains("/xiaoguojs/"))
            assertTrue("${row.name} 丢了扩展名：${row.url}", row.url.endsWith(".js"))
        }
    }

    @Test
    fun pySubscriptionEntriesAllResolve() {
        val rows = Subscription.entries(
            text("xiaoguo-py.json"),
            "https://ghproxy.net/https://raw.githubusercontent.com/wokaotianshi123/config/refs/heads/main/xiaoguopy/xiaoguo.json",
        )
        assertEquals(144, rows.size)
        for (row in rows) {
            assertTrue("${row.name} 地址异常：${row.url}", row.url.startsWith("https://") && row.url.endsWith(".py"))
        }
    }

    /**
     * XBPQ 合集：36 个站里 34 个能独立成源。
     *
     * 剩下 2 个（`feikuai` / `huox`）是 `rule` 为空、`type:"json"`、URL 又不含
     * `/api.php` 的裸域名 —— 桌面端把它们交给采集站通道（`normalize_maccms_api` 只清
     * query，不判端点），Android 侧的采集站是独立模块（`CMSStore`），不在这条链路上。
     * 这里钉住「有规则的 + 明确采集端点的」一个不丢，而不是硬凑 36。
     */
    @Test
    fun xbpqBatchSitesAllUsable() {
        val sites = XbpqBatch.sites(text("hongguo-xbpq.json"))
        assertEquals(34, sites.size)
        for (site in sites) {
            assertTrue("站点没有主页地址", site.base.startsWith("http"))
            assertTrue("站点既没规则也不是采集端点：${site.name}", site.rule.isNotEmpty() || CompatDetect.isCollectEndpoint(site.base))
        }
        // 有规则的那批必须全部带规则本体（裸规则才能被规则引擎解析）
        assertTrue("带规则的站点太少", sites.count { it.rule.isNotEmpty() } >= 30)
    }

    /** 采集站合集：rule 为空但都是 `/api.php/provide/vod` 端点，必须保留。 */
    @Test
    fun collectBatchSitesAllUsable() {
        val sites = XbpqBatch.sites(text("hongguo-jgcj.json"))
        assertEquals(37, sites.size)
        for (site in sites) {
            assertTrue("采集端点没有保留：${site.name} / ${site.base}", CompatDetect.isCollectEndpoint(site.base))
        }
    }

    @Test
    fun moduleIndexRowsAllDownloadable() {
        val rows = ModuleIndex.entries(
            text("module-index.json"),
            "https://ghproxy.net/https://raw.githubusercontent.com/guoapp-modules/index/main/index.json",
        )
        assertEquals(19, rows.size)
        for (row in rows) {
            assertTrue("${row.name} 没有下载地址", row.url.startsWith("https://"))
            assertTrue("${row.name} 不是归档包：${row.url}", row.url.endsWith(".zip"))
            assertTrue("${row.name} 缺 id", row.id.isNotEmpty())
        }
    }
}
