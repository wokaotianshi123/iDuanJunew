package com.iduanjunew.app.core.compat

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 订阅清单条目解析。
 *
 * 真实订阅（小果 `xiaoguo.json`）写的是**相对路径**且用 Windows 反斜杠：
 * `{"name":"官方免费短剧","url":".\\hongguo.js"}`。
 * 以前 `Subscription.entries` 只收 `startsWith("http")` 的地址，于是整份订阅的条目
 * 全被丢弃 → 抛「订阅里没有可导入的源条目」→ 用户看到导入失败。
 */
class SubscriptionEntriesTest {

    private val realJsSub = """
        {
          "sources": [
            { "name": "官方免费短剧", "url": ".\\hongguo.js" },
            { "name": "红果显季", "url": ".\\redguoxianji.js" },
            { "name": "国产剧网", "url": ".\\volcanoexpo-com.js" }
          ]
        }
    """.trimIndent()

    @Test
    fun windowsBackslashRelativePathsAreResolved() {
        val rows = Subscription.entries(
            realJsSub,
            "https://ghproxy.net/https://raw.githubusercontent.com/wokaotianshi123/config/refs/heads/main/xiaoguojs/xiaoguo.json",
        )
        assertEquals(3, rows.size)
        assertEquals("官方免费短剧", rows[0].name)
        assertEquals(
            "https://ghproxy.net/https://raw.githubusercontent.com/wokaotianshi123/config/refs/heads/main/xiaoguojs/hongguo.js",
            rows[0].url,
        )
    }

    @Test
    fun plainAndDotSlashFormsAreEquivalent() {
        val base = "https://a.test/dir/sub.json"
        val a = Subscription.entries("""{"list":[{"name":"x","url":"x.js"}]}""", base).single().url
        val b = Subscription.entries("""{"list":[{"name":"x","url":"./x.js"}]}""", base).single().url
        val c = Subscription.entries("""{"list":[{"name":"x","url":".\\x.js"}]}""", base).single().url
        assertEquals("https://a.test/dir/x.js", a)
        assertEquals(a, b)
        assertEquals(a, c)
    }

    @Test
    fun absoluteUrlsAreKept() {
        val rows = Subscription.entries(
            """{"sources":[{"name":"a","url":"https://cdn.test/a.js"}]}""",
            "https://a.test/index.json",
        )
        assertEquals("https://cdn.test/a.js", rows.single().url)
    }

    /** 无 baseUrl 且是相对路径时无法定位 —— 宁可不收，也不要生成一个假地址。 */
    @Test
    fun relativePathWithoutBaseIsDropped() {
        assertTrue(Subscription.entries(realJsSub, "").isEmpty())
    }

    /** 端到端：相对路径订阅能真的拉取并注册（用桩 fetcher）。 */
    @Test
    fun relativeSubscriptionImportsAndRegisters() {
        val js = """
            var spider = {
              meta: { name: "官方免费短剧" },
              home: function () { return { class: [] }; },
              category: function () { return { list: [] }; },
              detail: function () { return { list: [] }; },
              play: function () { return { parse: 0, url: "" } },
              search: function () { return { list: [] } }
            };
        """.trimIndent()
        val installer = object : CompatStore.VirtualInstaller {
            val ids = ArrayList<String>()
            override fun installArchive(archive: String, virtualId: String) { ids += virtualId }
            override fun uninstallPlugin(virtualId: String) { ids.remove(virtualId) }
        }
        val store = CompatStore(java.nio.file.Files.createTempDirectory("compat-sub").toFile())
        val result = store.importPayload(
            text = """{"sources":[{"name":"官方免费短剧","url":".\\hongguo.js"}]}""",
            fileName = "xiaoguo.json",
            origin = "url:https://a.test/xiaoguojs/xiaoguo.json",
            installer = installer,
            fetcher = { url -> if (url == "https://a.test/xiaoguojs/hongguo.js") js else null },
        )
        assertEquals("jsSubscription", result.carrier)
        assertEquals(1, result.imported.size)
        assertTrue(result.skipped.isEmpty())
        val meta = store.list().single()
        assertTrue("注册失败：${meta.optString("note")}", meta.optBoolean("runnable"))
        assertEquals("官方免费短剧", meta.optString("name"))
    }
}
