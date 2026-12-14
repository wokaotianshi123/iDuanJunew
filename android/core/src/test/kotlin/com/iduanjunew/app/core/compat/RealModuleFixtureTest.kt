package com.iduanjunew.app.core.compat

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 用**真实**小果模块仓库清单与模块包跑识别 + 导入。
 *
 * fixtures 来自 2026-12-14 实测下载：
 * - `module-index.json`：`guoapp-modules/index` 的 index.json（`format:1` + `modules[19]`）
 * - `beabox.zip`：`guoapp-modules/beabox` 的 v1.0.1 归档（`beabox-1.0.1/manifest.json` + `main.js`）
 *
 * 这两个文件钉住的是「用户实际会导入的东西」，而不是我手搓的样本。
 */
class RealModuleFixtureTest {

    private fun fixture(name: String): ByteArray =
        RealModuleFixtureTest::class.java.getResourceAsStream("/compat-fixtures/$name")!!.use { it.readBytes() }

    @Test
    fun realModuleIndexIsRecognized() {
        val result = CompatDetect.detect(bytes = fixture("module-index.json"), fileName = "index.json")
        assertTrue("真实仓库清单识别失败：${result.reason}", result.ok)
        assertEquals(CompatDetect.Carrier.ModuleIndex, result.carrier)
        // 19 个模块
        assertEquals(19, result.entries)
    }

    @Test
    fun realModuleZipIsRecognized() {
        val result = CompatDetect.detect(bytes = fixture("beabox.zip"), fileName = "beabox.zip")
        assertTrue("真实模块包识别失败：${result.reason}", result.ok)
        assertEquals(CompatDetect.Carrier.ModuleBundle, result.carrier)
    }

    @Test
    fun realModuleZipUnpacksAndRegisters() {
        val installer = object : CompatStore.VirtualInstaller {
            val ids = ArrayList<String>()
            override fun installArchive(archive: String, virtualId: String) { ids += virtualId }
            override fun uninstallPlugin(virtualId: String) { ids.remove(virtualId) }
        }
        val dir = java.nio.file.Files.createTempDirectory("compat-real").toFile()
        val store = CompatStore(dir)
        val result = store.importPayload(
            bytes = fixture("beabox.zip"),
            fileName = "beabox.zip",
            origin = "file",
            installer = installer,
        )
        assertEquals("moduleBundle", result.carrier)
        assertEquals(1, result.imported.size)
        val meta = store.list().single()
        assertTrue("真实模块注册失败：${meta.optString("note")}", meta.optBoolean("runnable"))
        // id = `guoapp:<manifest.id>-<hash>`（hash 用于同名去重）；显示名保持中文原名
        assertTrue(
            "模块 id 没用到 manifest.id：${meta.optString("id")}",
            meta.optString("id").removePrefix("guoapp:").startsWith("beabox"),
        )
        assertEquals("笔盒", meta.optString("name"))
        assertEquals(1, installer.ids.size)
    }

    /** 真实清单里的每条都能拼出可下载地址（repo/tag 形态）。 */
    @Test
    fun realModuleIndexEveryRowHasDownloadUrl() {
        val text = String(fixture("module-index.json"), Charsets.UTF_8)
        val rows = ModuleIndex.entries(text, "https://ghproxy.net/https://raw.githubusercontent.com/guoapp-modules/index/main/index.json")
        assertEquals(19, rows.size)
        for (row in rows) {
            assertTrue("${row.name} 没有下载地址", row.url.startsWith("https://"))
            assertTrue("${row.name} 地址不像归档包：${row.url}", row.url.endsWith(".zip"))
        }
    }
}
