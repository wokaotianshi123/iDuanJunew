package com.iduanjunew.app.core.compat

import java.io.File
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/**
 * 兼容源导入 → 落库 → 注册 的端到端测试。
 *
 * 这段链路此前**没有任何测试覆盖**，于是「提示导入成功、工作台里却没有」这种
 * 静默失败能一路活到用户手上：`CompatStore.commit` 把注册异常吞进 `meta.note`，
 * 只要不抛出去，`importPayload` 就照常返回 `imported` 列表。
 *
 * 这里的断言刻意盯「注册真的成功了」，而不是「importPayload 没抛异常」。
 */
class CompatStoreTest {

    @get:Rule
    val temp = TemporaryFolder()

    /** 记录注册调用；`fail` 非空时模拟宿主安装失败。 */
    private class RecordingInstaller(private val fail: String? = null) : CompatStore.VirtualInstaller {
        val installed = ArrayList<String>()
        override fun installArchive(archive: String, virtualId: String) {
            if (fail != null) throw IllegalStateException(fail)
            installed += virtualId
        }

        override fun uninstallPlugin(virtualId: String) {
            installed.remove(virtualId)
        }
    }

    private fun zipOf(vararg entries: Pair<String, ByteArray>): ByteArray {
        val out = java.io.ByteArrayOutputStream()
        java.util.zip.ZipOutputStream(out).use { z ->
            for ((name, body) in entries) {
                z.putNextEntry(java.util.zip.ZipEntry(name))
                z.write(body)
                z.closeEntry()
            }
        }
        return out.toByteArray()
    }

    private fun store() = CompatStore(temp.newFolder("root"))

    private val pySource = """
        # -*- coding: utf-8 -*-
        import json

        class Spider(object):
            def init(self, extend=""):
                pass

            def homeContent(self, filter):
                return {"class": [{"type_id": "1", "type_name": "电影"}]}

            def categoryContent(self, tid, pg, filter, extend):
                return {"list": []}

            def detailContent(self, ids):
                return {"list": []}

            def playerContent(self, flag, id, vipFlags):
                return {"parse": 0, "url": ""}

            def searchContent(self, key, quick, pg="1"):
                return {"list": []}
    """.trimIndent()

    private val jsSource = """
        var spider = {
          meta: { name: "测试 JS 源", author: "test", version: "1" },
          home: function () { return { class: [] } },
          category: function (tid, pg) { return { list: [] } },
          detail: function (id) { return { list: [] } },
          play: function (flag, id) { return { parse: 0, url: "" } },
          search: function (wd, quick, pg) { return { list: [] } }
        };
    """.trimIndent()

    @Test
    fun pyScriptImportRegistersRunnablePlugin() {
        val installer = RecordingInstaller()
        val s = store()
        val result = s.importPayload(text = pySource, fileName = "demo.py", origin = "file", installer = installer)

        assertEquals("pyScript", result.carrier)
        assertEquals(1, result.imported.size)
        // 核心断言：真的注册成了虚拟插件，而不是「落库了但 runnable=false」
        assertEquals(1, installer.installed.size)

        val meta = s.list().single()
        assertEquals("py", meta.optString("kind"))
        assertTrue(
            "注册失败但导入照样返回成功：${meta.optString("note")}",
            meta.optBoolean("runnable"),
        )
        assertEquals(installer.installed.single(), meta.optString("virtualId"))
    }

    @Test
    fun jsScriptImportRegistersRunnablePlugin() {
        val installer = RecordingInstaller()
        val s = store()
        val result = s.importPayload(text = jsSource, fileName = "demo.js", origin = "file", installer = installer)

        assertEquals("jsScript", result.carrier)
        assertEquals(1, installer.installed.size)
        val meta = s.list().single()
        assertEquals("js", meta.optString("kind"))
        assertTrue("注册失败但导入照样返回成功：${meta.optString("note")}", meta.optBoolean("runnable"))
    }

    /**
     * 注册失败时**必须让调用方知道**。
     *
     * 现状是 `commit` 把异常吞成 `meta.note`，`importPayload` 照常返回成功 →
     * 用户看到「已导入」但工作台里没有。这条用例钉的是修复后的契约。
     */
    @Test
    fun registrationFailureSurfacesToCaller() {
        val installer = RecordingInstaller(fail = "宿主拒绝安装")
        val s = store()
        val error = runCatching {
            s.importPayload(text = pySource, fileName = "demo.py", origin = "file", installer = installer)
        }.exceptionOrNull()
        assertTrue("注册失败被静默吞掉了：$error", error != null)
    }

    /** 小果模块 zip：manifest.json + 入口 js，必须能拆出来并注册。 */
    @Test
    fun moduleZipUnpacksAndRegisters() {
        val manifest = JSONObject()
            .put("id", "demo-module")
            .put("name", "演示模块")
            .put("entry", "main.js")
            .put("baseUrl", "https://demo.test")
            .toString()
        val code = """
            module.exports = {
              categories: function () { return []; },
              catalogPage: function () { return { items: [] }; },
              detail: function () { return {}; },
              resolveMedia: function () { return {}; }
            };
        """.trimIndent()
        val zip = zipOf(
            "manifest.json" to manifest.toByteArray(Charsets.UTF_8),
            "main.js" to code.toByteArray(Charsets.UTF_8),
        )
        val installer = RecordingInstaller()
        val s = store()
        val result = s.importPayload(bytes = zip, fileName = "demo-module.zip", origin = "file", installer = installer)

        assertEquals("moduleZip", result.carrier)
        assertEquals(1, result.imported.size)
        assertEquals(1, installer.installed.size)
        val meta = s.list().single()
        assertEquals("guoapp", meta.optString("kind"))
        assertTrue("模块注册失败：${meta.optString("note")}", meta.optBoolean("runnable"))
    }

    /** 落库目录结构：`<root>/compat/<dir>/files/<entry>`，重启后能重新注册。 */
    @Test
    fun storedSourceSurvivesRestartAndRehydrates() {
        val first = store()
        val installer = RecordingInstaller()
        first.importPayload(text = pySource, fileName = "demo.py", origin = "file", installer = installer)
        val entry = File(first.list().single().optString("dir").let { File(File(temp.root, "root/compat"), it) }, "files/source.py")
        assertTrue("入口脚本没有落到磁盘：$entry", entry.isFile)

        // 模拟重启：同一 root 新建 store，rehydrate 应按当前适配器版本重注册
        val second = CompatStore(File(temp.root, "root"))
        val reinstall = RecordingInstaller()
        second.rehydrate(reinstall)
        assertTrue("重启后没有重注册任何源", reinstall.installed.isNotEmpty())
    }
}
