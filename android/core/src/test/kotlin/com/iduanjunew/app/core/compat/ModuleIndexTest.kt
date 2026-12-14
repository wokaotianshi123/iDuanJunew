package com.iduanjunew.app.core.compat

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 在线模块仓库清单（`moduleIndex` / `moduleRepositories`）的解析与导入。
 *
 * 这条链路以前完全没实现：`CompatDetect` 能识别出 `ModuleIndex`，但
 * `CompatStore.importPayload` 的 `when` 里没有这个分支，落到 `else` 抛
 * 「这不是兼容源格式（moduleIndex）」—— 用户看到的就是「导入小果模块订阅显示无法识别」。
 */
class ModuleIndexTest {

    @Test
    fun downloadUrlFollowsRepoTagRules() {
        // owner/name + tag → GitHub tag 归档
        assertEquals(
            "https://github.com/guoapp-modules/beabox/archive/refs/tags/v1.2.0.zip",
            ModuleIndex.entries(
                """{"format":1,"modules":[{"id":"beabox","repo":"guoapp-modules/beabox","tag":"v1.2.0"}]}""",
            ).single().url,
        )
        // 没 tag → HEAD 归档
        assertEquals(
            "https://github.com/guoapp-modules/beabox/archive/HEAD.zip",
            ModuleIndex.entries("""{"format":1,"modules":[{"id":"beabox","repo":"guoapp-modules/beabox"}]}""").single().url,
        )
        // repo 是 http 直链 → 原样
        assertEquals(
            "https://cdn.test/a.zip",
            ModuleIndex.entries("""{"format":1,"modules":[{"id":"a","repo":"https://cdn.test/a.zip"}]}""").single().url,
        )
        // 只有 path + 清单来源 → 相对清单地址拼
        assertEquals(
            "https://ghproxy.net/https://raw.githubusercontent.com/x/y/main/pkg/a.zip",
            ModuleIndex.entries(
                """{"format":1,"modules":[{"id":"a","path":"./pkg/a.zip"}]}""",
                baseOrigin = "https://ghproxy.net/https://raw.githubusercontent.com/x/y/main/index.json",
            ).single().url,
        )
    }

    @Test
    fun repositoriesFormReadsItems() {
        val rows = ModuleIndex.entries(
            """{"items":[{"name":"主仓库","url":"https://a.test/index.json"},{"url":"https://b.test/index.json"}]}""",
        )
        assertEquals(2, rows.size)
        assertEquals("主仓库", rows[0].name)
        assertEquals("https://b.test/index.json", rows[1].url)
    }

    @Test
    fun fileNameComesFromUrl() {
        assertEquals("v1.2.0.zip", ModuleIndex.entries(
            """{"format":1,"modules":[{"id":"x","repo":"o/n","tag":"v1.2.0"}]}""",
        ).single().fileName)
    }

    /** 真导入：清单 → 拉包（用二进制 fetcher 桩）→ 解包 → 注册。 */
    @Test
    fun importModuleIndexDownloadsAndRegisters() {
        val manifest = """{"id":"beabox","name":"笔盒","entry":"main.js"}"""
        val code = """
            module.exports = {
              categories: function () { return []; },
              catalogPage: function () { return { items: [] }; },
              detail: function () { return {}; },
              resolveMedia: function () { return {}; }
            };
        """.trimIndent()
        val zip = zipOf(
            "beabox-main/manifest.json" to manifest.toByteArray(),
            "beabox-main/main.js" to code.toByteArray(),
        )
        val index = """{"format":1,"modules":[{"id":"beabox","name":"笔盒","repo":"o/beabox","tag":"v1"}]}"""

        val dir = java.nio.file.Files.createTempDirectory("compat").toFile()
        val installer = object : CompatStore.VirtualInstaller {
            val ids = ArrayList<String>()
            override fun installArchive(archive: String, virtualId: String) { ids += virtualId }
            override fun uninstallPlugin(virtualId: String) { ids.remove(virtualId) }
        }
        val store = CompatStore(dir)
        val result = store.importPayload(
            text = index,
            fileName = "index.json",
            origin = "url:https://x.test/index.json",
            installer = installer,
            binaryFetcher = { url -> if (url.endsWith(".zip")) zip else null },
        )
        assertEquals("moduleIndex", result.carrier)
        assertEquals(1, result.imported.size)
        assertEquals("注册失败：${store.list().single().optString("note")}", 1, installer.ids.size)
        assertTrue(store.list().single().optBoolean("runnable"))
        // 来源信息要留在 meta 里，便于「模块来自哪个仓库」追溯
        assertEquals("beabox", store.list().single().optString("moduleId"))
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
}
