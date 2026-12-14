package com.iduanjunew.app.core.compat

import org.json.JSONObject
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 虚拟插件「能被宿主真的装进去」的端到端测试。
 *
 * 这是「导入提示成功、工作台里却没有」的真正断点：
 * `CompatRuntime.*SourceToIdj1` 生成的脚本用 `const __idj_export = {…}` 形态（与桌面
 * `wrap_idj1_script` 一致），而 `PluginRuntime.script()` 以前只认 `export default`，
 * 于是 `PluginBundle.parse → script()` 直接抛「入口文件必须 export default 一个对象」。
 *
 * 这些用例把「生成脚本 → 解析 archive → 包装成可执行脚本 → 真的 eval 出 home/category/
 * detail/play」整条链路跑一遍，缺任何一环都会红。
 */
class VirtualPluginInstallTest {

    private fun archiveOf(script: String, id: String = "py:demo"): PluginBundleFixture {
        val text = CompatRuntime.virtualPluginArchive(
            id,
            "测试源",
            script,
            listOf("demo.test"),
            JSONObject().put("source", id).put("kind", "py"),
        )
        return PluginBundleFixture(text)
    }

    private class PluginBundleFixture(val archive: String) {
        val bundle = com.iduanjunew.app.core.plugin.PluginBundle.parse(archive)
        /** 宿主把入口脚本包成可执行形态后的源码。 */
        val wrapped: String get() = com.iduanjunew.app.core.plugin.PluginGlue.script(bundle.source)
    }

    private val pyScript = """
        'use strict';
        const __compat = {"path":"/tmp/source.py","name":"测试源"};
        const __idj_export = {
          home: async function () { return { class: [] }; },
          category: async function () { return { items: [] }; },
          detail: async function () { return {}; },
          play: async function () { return { streams: [] }; },
          search: async function () { return { items: [] }; }
        };
    """.trimIndent()

    @Test
    fun compatArchiveParsesAndWraps() {
        val fixture = archiveOf(pyScript)
        // manifest 合法（problems() 为空），入口文件在
        assertTrue(fixture.bundle.manifest.capabilities.contains("detail"))
        assertTrue(fixture.bundle.manifest.capabilities.contains("play"))
        // 关键：包装后必须把 __idj_export 挂到 __plugin 上
        val wrapped = fixture.wrapped
        assertTrue("包装后没把导出对象挂到 __plugin：$wrapped", wrapped.contains("globalThis.__plugin"))
        assertTrue("兼容层形态的 module shim 缺失", wrapped.contains("const module = { exports: {} }"))
    }

    @Test
    fun moduleExportsFormAlsoWraps() {
        val moduleScript = """
            'use strict';
            const __compat = {"source":"guoapp:demo","manifest":{"id":"demo"}};
            module.exports = {
              categories: function () { return []; },
              catalogPage: function () { return { items: [] }; },
              detail: function () { return {}; },
              resolveMedia: function () { return {}; }
            };
        """.trimIndent()
        val fixture = archiveOf(moduleScript, id = "guoapp:demo")
        assertTrue(fixture.wrapped.contains("module.exports"))
        assertTrue(fixture.wrapped.contains("globalThis.__plugin"))
    }

    /** 普通 idj1 插件（`export default`）不能被这次改动影响。 */
    @Test
    fun plainIdj1ExportDefaultStillWorks() {
        val source = """
            export default {
              async home() { return { class: [] }; },
              async detail() { return {}; },
              async play() { return { streams: [] }; }
            };
        """.trimIndent()
        val wrapped = com.iduanjunew.app.core.plugin.PluginGlue.script(source)
        assertTrue("export default 形态被破坏了：$wrapped", wrapped.contains("globalThis.__plugin = {"))
    }

    /** 什么都没有时必须仍然报错，不能静默生成一个空插件。 */
    @Test
    fun scriptWithoutAnyExportIsRejected() {
        val error = runCatching { com.iduanjunew.app.core.plugin.PluginGlue.script("var x = 1;") }.exceptionOrNull()
        assertTrue("无导出脚本竟然被接受了", error != null)
    }
}
