package com.iduanjunew.app.core.compat

import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 内置订阅点击后**真实会发生什么**：从 `CompatDetect.detect` 一路到 `importPayload`。
 *
 * 这条链路此前只测过「识别」和「手搓样本导入」，没测过「真实订阅文本 + 无 fileName
 * + 有 installer」的组合 —— 而那正是 UI 点内置订阅时的调用形态
 * （`interpret(url)` → `download` → `compatImport(body, origin, name=null)`）。
 */
class BuiltinSubscriptionImportTest {

    private fun text(name: String): String =
        String(javaClass.getResourceAsStream("/compat-fixtures/$name")!!.use { it.readBytes() }, Charsets.UTF_8)

    private fun installer() = object : CompatStore.VirtualInstaller {
        val ids = ArrayList<String>()
        override fun installArchive(archive: String, virtualId: String) { ids += virtualId }
        override fun uninstallPlugin(virtualId: String) { ids.remove(virtualId) }
    }

    private fun store() = CompatStore(java.nio.file.Files.createTempDirectory("bi").toFile())

    /** UI 走的就是这个：无 fileName、有 origin url、有 fetcher。 */
    private fun importLikeUi(fixture: String, originUrl: String, fetcher: ((String) -> String?)? = null) =
        store().let { s ->
            val inst = installer()
            val r = s.importPayload(
                text = text(fixture),
                fileName = "",
                origin = "url:$originUrl",
                installer = inst,
                fetcher = fetcher,
            )
            Triple(s, inst, r)
        }

    @Test
    fun xbpqBatchImportsWithoutFileName() {
        val (s, inst, r) = importLikeUi(
            "hongguo-xbpq.json",
            "https://ghproxy.net/https://raw.githubusercontent.com/wokaotianshi123/wokaotianshi123.github.io/refs/heads/main/hongguo/config.json",
        )
        assertTrue("XBPQ 合集导入为空：${r.notes}", r.imported.isNotEmpty())
        assertTrue("有源没注册成插件", inst.ids.isNotEmpty())
        // 每个导入的源都必须 runnable，否则用户看不到
        val notRunnable = s.list().filter { !it.optBoolean("runnable") }
        assertTrue("有 ${notRunnable.size} 个源没注册成功：${notRunnable.firstOrNull()?.optString("note")}", notRunnable.isEmpty())
    }

    @Test
    fun collectBatchImportsWithoutFileName() {
        val (s, inst, r) = importLikeUi(
            "hongguo-jgcj.json",
            "https://ghproxy.net/https://raw.githubusercontent.com/wokaotianshi123/jgcj/refs/heads/main/hongguo.json",
        )
        assertTrue("采集站合集导入为空：${r.notes}", r.imported.isNotEmpty())
        assertTrue("有源没注册成插件", inst.ids.isNotEmpty())
        val notRunnable = s.list().filter { !it.optBoolean("runnable") }
        assertTrue("有 ${notRunnable.size} 个源没注册成功：${notRunnable.firstOrNull()?.optString("note")}", notRunnable.isEmpty())
    }

    /** 模块仓库：需要联网拉 zip，用桩 fetcher 提供 beabox 包。 */
    @Test
    fun moduleIndexImportsWithBinaryFetcher() {
        val zip = javaClass.getResourceAsStream("/compat-fixtures/beabox.zip")!!.use { it.readBytes() }
        val s = store()
        val inst = installer()
        val r = s.importPayload(
            text = text("module-index.json"),
            fileName = "",
            origin = "url:https://ghproxy.net/https://raw.githubusercontent.com/guoapp-modules/index/main/index.json",
            installer = inst,
            binaryFetcher = { url -> if (url.endsWith(".zip")) zip else null },
        )
        // 19 个模块都用同一个桩 zip，全部应导入
        assertTrue("模块仓库一个都没导入：${r.notes}", r.imported.isNotEmpty())
        assertTrue("模块没注册成插件", inst.ids.isNotEmpty())
        val notRunnable = s.list().filter { !it.optBoolean("runnable") }
        assertTrue("有 ${notRunnable.size} 个模块没注册成功：${notRunnable.firstOrNull()?.optString("note")}", notRunnable.isEmpty())
    }

    /** js 订阅：相对路径条目 + 无 fileName。 */
    @Test
    fun jsSubscriptionImportsWithRelativeEntries() {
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
        val (s, inst, r) = importLikeUi(
            "xiaoguo-js.json",
            "https://ghproxy.net/https://raw.githubusercontent.com/wokaotianshi123/config/refs/heads/main/xiaoguojs/xiaoguo.json",
            fetcher = { js },
        )
        assertTrue("js 订阅一条都没导入：${r.notes}", r.imported.isNotEmpty())
        assertTrue("js 源没注册", inst.ids.isNotEmpty())
        val notRunnable = s.list().filter { !it.optBoolean("runnable") }
        assertTrue("有 ${notRunnable.size} 个 js 源没注册成功：${notRunnable.firstOrNull()?.optString("note")}", notRunnable.isEmpty())
    }

    /** py 订阅：144 条相对路径。 */
    @Test
    fun pySubscriptionImportsWithRelativeEntries() {
        val py = """
            # -*- coding: utf-8 -*-
            class Spider(object):
                def init(self, extend=""): pass
                def homeContent(self, filter): return {"class": []}
                def categoryContent(self, tid, pg, filter, extend): return {"list": []}
                def detailContent(self, ids): return {"list": []}
                def playerContent(self, flag, id, vipFlags): return {"parse": 0, "url": ""}
                def searchContent(self, key, quick, pg="1"): return {"list": []}
        """.trimIndent()
        val (s, inst, r) = importLikeUi(
            "xiaoguo-py.json",
            "https://ghproxy.net/https://raw.githubusercontent.com/wokaotianshi123/config/refs/heads/main/xiaoguopy/xiaoguo.json",
            fetcher = { py },
        )
        assertTrue("py 订阅一条都没导入：${r.notes}", r.imported.isNotEmpty())
        assertTrue("py 源没注册", inst.ids.isNotEmpty())
        val notRunnable = s.list().filter { !it.optBoolean("runnable") }
        assertTrue("有 ${notRunnable.size} 个 py 源没注册成功：${notRunnable.firstOrNull()?.optString("note")}", notRunnable.isEmpty())
    }
}
