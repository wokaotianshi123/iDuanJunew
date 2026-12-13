package com.iduanjunew.app.core.compat

import java.security.MessageDigest
import org.json.JSONArray
import org.json.JSONObject

/**
 * 兼容源执行层（Android）：把四类方言脚本转译成 idj1 方言，注册成虚拟插件，
 * 从而让兼容源复用现有的 `plugin.home/category/detail/play` 播放链路。
 *
 * 与 `desktop/rust/src/compat/runtime.rs` 同构，JS 模板放在
 * `shared/compat-js/`（三端共用一份，禁止端上各写一份 —— 会漂移）。
 *
 * 各方言映射：
 * - JS 源（CatPawOpen）：`spider={home,category,detail,play,search}` → idj1
 * - 小果模块：`module.exports={categories,catalogPage,detail,resolveMedia,search}` → idj1
 * - PY 源（TVBox）：虚拟插件脚本通过 `host.compat.pyCall` 转调内嵌 CPython
 * - XBPQ 规则：虚拟插件脚本通过 `host.compat.xbpq` 转调规则引擎
 */
object CompatRuntime {

    /** 虚拟插件 id 前缀。必须是反向域名格式（≥3 段、小写、点分隔）以通过 [PluginManifest.problems]。 */
    const val VIRTUAL_ID_PREFIX = "app.idj.compat"

    /**
     * 适配器版本号。适配器是在**导入时**把源脚本转译成 idj1 虚拟插件并落盘的，
     * 之后每次启动都直接用磁盘上那份 —— 改了适配器，老用户已导入的源不会跟着变。
     * 启动时比对 `compat/adapter.version`，不一致就把所有已导入的源按新适配器重注册一遍。
     *
     * **改动任何 `*SourceToIdj1` 的行为时必须 +1。**
     */
    const val ADAPTER_VERSION = 3

    private val jsCache = HashMap<String, String>()

    /** 读共享 JS 模板（`shared/compat-js/` 由 core 的 resources 挂进来）。 */
    private fun js(name: String): String = synchronized(jsCache) {
        jsCache.getOrPut(name) {
            val stream = CompatRuntime::class.java.getResourceAsStream("/compat-js/$name")
                ?: throw IllegalStateException("兼容层资源缺失：$name（core 的 resources 未挂 shared/compat-js）")
            stream.use { it.readBytes().toString(Charsets.UTF_8) }
        }
    }

    /** 兼容源 id（`js:xxx` / `py:xxx` / `xbpq:xxx` / `guoapp:xxx`）→ 稳定的反向域名虚拟插件 id。 */
    fun virtualPluginId(compatId: String): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(compatId.toByteArray(Charsets.UTF_8))
        val hex = digest.take(8).joinToString("") { "%02x".format(it.toInt() and 0xff) }
        return "$VIRTUAL_ID_PREFIX.$hex"
    }

    /** CatPawOpen JS 源 → idj1。 */
    fun jsSourceToIdj1(source: String): String =
        js("catpaw_prelude.js") + "\n" + source + "\n" + js("catpaw_tail.js")

    /** 小果模块 → idj1。`module`/`exports` shim 由宿主的 idj1 包装层提供。 */
    fun moduleSourceToIdj1(source: String, sourceId: String, manifestJson: String, baseUrl: String): String {
        val manifest = runCatching { JSONObject(manifestJson) }.getOrElse { JSONObject() }
        val ctx = JSONObject().put("source", sourceId).put("manifest", manifest).put("baseUrl", baseUrl)
        return buildString(source.length + 4096) {
            append("'use strict';\n")
            append("const __compat = ").append(ctx.toString()).append(";\n")
            append(source).append('\n')
            append(js("common_helpers.js"))
            append(js("module_tail.js"))
        }
    }

    /** py 源 → idj1：真实执行交给内嵌 CPython，脚本只做协议与数据形态转换。 */
    fun pySourceToIdj1(path: String, name: String): String {
        val ctx = JSONObject().put("path", path).put("name", name)
        return buildString(4096) {
            append("'use strict';\n")
            append("const __compat = ").append(ctx.toString()).append(";\n")
            append(js("common_helpers.js"))
            append(js("py_tail.js"))
        }
    }

    /** XBPQ 规则 → idj1。规则本体不进 JS，交给规则引擎解析。 */
    fun xbpqSourceToIdj1(path: String, name: String, rule: String): String {
        val ctx = JSONObject().put("path", path).put("name", name).put("rule", rule)
        return buildString(4096) {
            append("'use strict';\n")
            append("const __compat = ").append(ctx.toString()).append(";\n")
            append(js("common_helpers.js"))
            append(js("xbpq_tail.js"))
        }
    }

    /** 生成可传给 `PluginStore.install(text)` 的 .idjplugin archive JSON。 */
    fun virtualPluginArchive(compatId: String, name: String, script: String, hosts: List<String>): String =
        virtualPluginArchive(compatId, name, script, hosts, JSONObject())

    /**
     * 带上下文的 archive：把兼容源信息塞进 `manifest.description`（`idj-compat-context:`），
     * 宿主 `compat.meta` 读它即可，不需要改持久化 schema。
     */
    fun virtualPluginArchive(
        compatId: String,
        name: String,
        script: String,
        hosts: List<String>,
        context: JSONObject,
    ): String {
        val vpid = virtualPluginId(compatId)
        // validate_manifest 要求 permissions.http 至少 1 个域名
        val http = JSONArray().put("example.com")
        for (raw in hosts) {
            val host = raw.trim()
                .removePrefix("https://").removePrefix("http://")
                .substringBefore('/').trim()
            if (host.isEmpty()) continue
            if ((0 until http.length()).any { http.optString(it) == host }) continue
            http.put(host)
        }
        val description = "idj-compat-context:" + context.toString()
        val manifest = JSONObject()
            .put("schema", 1)
            .put("id", vpid)
            .put("name", name.take(40))
            .put("version", "1.0.0")
            .put("author", JSONObject().put("name", "兼容层"))
            .put("type", "shortdrama")
            .put("adult", false)
            .put("minAppVersion", "1.5")
            .put("entry", "main.js")
            .put("description", description)
            .put(
                "permissions",
                JSONObject().put("http", http).put("storage", true),
            )
            // `danmaku` 必须声明：宿主只对声明了该能力的插件在 play() 之后追问一次弹幕。
            .put("capabilities", JSONArray(listOf("home", "category", "detail", "play", "search", "danmaku")))
        return JSONObject()
            .put("manifest", manifest)
            .put("files", JSONObject().put("main.js", script))
            .toString()
    }
}
