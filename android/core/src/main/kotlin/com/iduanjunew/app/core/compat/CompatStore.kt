package com.iduanjunew.app.core.compat

import java.io.File
import java.security.MessageDigest
import org.json.JSONArray
import org.json.JSONObject

/**
 * 兼容源落库与虚拟插件注册（`desktop/rust/src/state/compat.rs` 的 Kotlin 同构）。
 *
 * 落库位置 `<root>/compat/`：`index.json` + 每个源一个目录（`meta.json` + `files/`），
 * 刻意与插件目录分开，不动插件持久化结构。注册时把源转译成 idj1 脚本，
 * 生成 .idjplugin archive 交给 [VirtualInstaller]（app 层的 PluginStore）。
 */
class CompatStore(private val root: File) {

    interface VirtualInstaller {
        /** 安装/覆盖一个虚拟插件；返回插件 id。装不上应抛异常。 */
        fun installArchive(archive: String, virtualId: String)

        /** 卸载虚拟插件（源删除时）。 */
        fun uninstallPlugin(virtualId: String)
    }

    private val compatDir = File(root, "compat")
    private val indexFile = File(compatDir, "index.json")
    private val versionFile = File(compatDir, "adapter.version")
    private val lock = Any()

    init {
        compatDir.mkdirs()
    }

    // ---------------------------------------------------------------- 索引

    fun list(): List<JSONObject> = synchronized(lock) {
        val raw = runCatching { indexFile.readText() }.getOrNull()
        val arr = runCatching { JSONArray(raw ?: "[]") }.getOrElse { JSONArray() }
        (0 until arr.length()).mapNotNull { arr.optJSONObject(it) }
    }

    private fun saveIndex(items: List<JSONObject>) {
        compatDir.mkdirs()
        val arr = JSONArray()
        items.forEach { arr.put(it) }
        indexFile.writeText(arr.toString())
    }

    fun find(id: String): JSONObject? = list().firstOrNull { it.optString("id") == id }

    fun remove(id: String, installer: VirtualInstaller? = null): Boolean = synchronized(lock) {
        val items = list()
        val meta = items.firstOrNull { it.optString("id") == id } ?: return false
        meta.optString("virtualId").takeIf { it.isNotEmpty() }?.let { vpid ->
            runCatching { installer?.uninstallPlugin(vpid) }
        }
        meta.optString("dir").takeIf { it.isNotEmpty() }?.let { d ->
            runCatching { File(compatDir, d).deleteRecursively() }
        }
        saveIndex(items.filter { it.optString("id") != id })
        true
    }

    // ---------------------------------------------------------------- 导入

    data class ImportResult(
        val carrier: String,
        val kind: String,
        val imported: List<String>,
        val skipped: List<String> = emptyList(),
        val notes: List<String> = emptyList(),
    )

    /** 本地识别 + 落库 + 注册。`text`/`bytes` 二选一，`fileName` 只用于提示与扩展名。 */
    fun importPayload(
        text: String? = null,
        bytes: ByteArray? = null,
        fileName: String = "",
        origin: String = "manual",
        installer: VirtualInstaller? = null,
        fetcher: ((String) -> String?)? = null,
        /** 二进制拉取（模块 zip）。文本 [fetcher] 走 UTF-8 会破坏 zip 字节，必须分开。 */
        binaryFetcher: ((String) -> ByteArray?)? = null,
    ): ImportResult {
        val payload = bytes ?: (text ?: "").toByteArray(Charsets.UTF_8)
        if (payload.isEmpty()) throw PluginError("E_INVALID", "内容为空")
        val result = CompatDetect.detect(text = text, bytes = if (bytes != null) bytes else null, fileName = fileName)
        if (!result.ok) throw PluginError("E_UNRECOGNIZED", "无法识别的格式：${result.reason}")
        val carrier = result.carrier.code

        val imported = ArrayList<String>()
        val skipped = ArrayList<String>()
        val notes = ArrayList<String>()

        when (result.carrier) {
            CompatDetect.Carrier.JsScript -> imported += putSingle("js", carrier, result, "main.js", payload, origin, installer)
            CompatDetect.Carrier.PyScript -> imported += putSingle("py", carrier, result, "source.py", payload, origin, installer)
            CompatDetect.Carrier.XbpqRule -> imported += putSingle("xbpq", carrier, result, "rule.json", payload, origin, installer)
            CompatDetect.Carrier.HgxPackage -> imported += putSingle("js", carrier, result, "hg.json", payload, origin, installer)

            CompatDetect.Carrier.ModuleZip, CompatDetect.Carrier.ModuleBundle -> {
                val modules = unpackModules(payload, fileName)
                if (modules.isEmpty()) throw PluginError("E_LAYOUT", "模块包里没有可用的 main.js + manifest.json")
                for (m in modules) {
                    // id 用 manifest 的机器名（`beabox`），显示名用中文（`笔盒`）：
                    // slug() 会把中文滤成空，只拿中文名当 id 会变成 `guoapp:source-<hash>`。
                    val id = "guoapp:" + slug(m.sourceId.ifEmpty { m.name })
                    val meta = baseMeta(id, carrier, "guoapp", "小果模块", m.name.ifEmpty { m.sourceId.ifEmpty { id } }, origin, m.files, m.entry)
                    imported += commit(meta, m.payloads, installer)
                }
            }

            CompatDetect.Carrier.XbpqBatch, CompatDetect.Carrier.XbpqList -> {
                val sites = XbpqBatch.sites(String(payload, Charsets.UTF_8))
                if (sites.isEmpty()) throw PluginError("E_XBPQ", "合集里没有可用的站点（规则与采集端点都为空）")
                for (s in sites) {
                    val id = "xbpq:" + CompatDetect.xbpqIdOf(s.base).removePrefix("xbpq:")
                    val body = if (s.rule.isNotBlank()) s.rule else JSONObject().put("主页url", s.base).toString()
                    val meta = baseMeta(id, "xbpqRule", "xbpq", "XBPQ 规则", s.name.ifEmpty { id }, origin, listOf("rule.json"), "rule.json")
                    imported += commit(meta, listOf("rule.json" to body.toByteArray(Charsets.UTF_8)), installer)
                }
            }

            CompatDetect.Carrier.JsSubscription, CompatDetect.Carrier.PySubscription,
            CompatDetect.Carrier.JsSubscriptionZip, CompatDetect.Carrier.PySubscriptionZip -> {
                val kind = if (result.kind == CompatDetect.CompatKind.Py) "py" else "js"
                val ext = if (kind == "py") "py" else "js"
                // origin 形如 `url:https://…/xiaoguo.json`：订阅条目常写相对路径，要按清单目录拼。
                val subBase = origin.removePrefix("url:").takeIf { it.startsWith("http") } ?: ""
                val rows = Subscription.entries(String(payload, Charsets.UTF_8), subBase)
                if (rows.isEmpty()) throw PluginError("E_UNRECOGNIZED", "订阅里没有可导入的源条目")
                for (row in rows) {
                    val body = try {
                        fetcher?.invoke(row.url) ?: throw PluginError("E_NETWORK", "订阅条目需要联网拉取：${row.url}")
                    } catch (e: Exception) {
                        skipped += row.name
                        notes += "${row.name} 拉取失败：${e.message}"
                        continue
                    }
                    val name = row.name.ifEmpty { row.url.substringAfterLast('/') }
                    val id = "$kind:" + slug(name)
                    val meta = baseMeta(id, if (kind == "py") "pyScript" else "jsScript", kind, if (kind == "py") "PY 沙箱源" else "JS 沙箱源", name, origin, listOf("main.$ext"), "main.$ext")
                    imported += commit(meta, listOf("main.$ext" to body.toByteArray(Charsets.UTF_8)), installer)
                }
            }

            // 在线仓库清单（`format:数字` + `modules[]`）：每条只有 `{repo, tag, sha256}`，
            // 没有脚本直链，必须自己拼成模块包再取。以前落到 else 直接抛「不是兼容源格式」，
            // 用户看到的就是「导入小果模块订阅显示无法识别」。
            CompatDetect.Carrier.ModuleIndex, CompatDetect.Carrier.ModuleRepositories -> {
                // origin 形如 `url:https://…/index.json`，`path` 形态的相对地址要按它的目录拼。
                val baseOrigin = origin.removePrefix("url:").takeIf { it.startsWith("http") } ?: ""
                val rows = ModuleIndex.entries(String(payload, Charsets.UTF_8), baseOrigin)
                if (rows.isEmpty()) throw PluginError("E_UNRECOGNIZED", "仓库清单里没有可下载的模块")
                for (row in rows) {
                    val link = row.url
                    val body = try {
                        (binaryFetcher?.invoke(link)
                            ?: fetcher?.invoke(link)?.toByteArray(Charsets.ISO_8859_1))
                            ?: throw PluginError("E_NETWORK", "模块包需要联网拉取：$link")
                    } catch (e: Exception) {
                        skipped += row.name
                        notes += "${row.name} 拉取失败：${e.message}"
                        continue
                    }
                    val modules = try {
                        unpackModules(body, row.fileName)
                    } catch (e: Exception) {
                        skipped += row.name
                        notes += "${row.name} 解包失败：${e.message}"
                        continue
                    }
                    if (modules.isEmpty()) {
                        skipped += row.name
                        notes += "${row.name} 包里没有 manifest.json + 入口脚本"
                        continue
                    }
                    for (m in modules) {
                        val id = "guoapp:" + slug(m.sourceId.ifEmpty { row.id.ifEmpty { m.name } })
                        val meta = baseMeta(id, "moduleZip", "guoapp", "小果模块", m.name.ifEmpty { row.id.ifEmpty { id } }, origin, m.files, m.entry)
                        meta.put("moduleId", row.id)
                        meta.put("moduleRepo", link)
                        imported += commit(meta, m.payloads, installer)
                    }
                }
                if (imported.isEmpty()) {
                    throw PluginError("E_NETWORK", notes.firstOrNull() ?: "仓库里的模块都没拉下来")
                }
            }

            else -> throw PluginError("E_NATIVE", "这不是兼容源格式（${result.carrier}），请走原安装入口")
        }

        return ImportResult(carrier, result.kind.code, imported, skipped, notes)
    }

    /** 启动时按 adapter 版本重注册（老用户已导入的源不会自动跟着适配器变）。 */
    fun rehydrate(installer: VirtualInstaller) {
        val current = synchronized(lock) { runCatching { versionFile.readText().trim().toInt() }.getOrDefault(0) }
        // 版本一致也要兜一遍：注册失败过的源（runnable=false）不会因为版本没变就自己好起来。
        val pending = list().filter { current != CompatRuntime.ADAPTER_VERSION || !it.optBoolean("runnable") }
        if (pending.isEmpty()) {
            if (current != CompatRuntime.ADAPTER_VERSION) {
                synchronized(lock) { versionFile.writeText(CompatRuntime.ADAPTER_VERSION.toString()) }
            }
            return
        }
        val items = list().toMutableList()
        for (meta in pending) {
            val id = meta.optString("id")
            val ok = runCatching { register(meta, installer) }
                .onFailure { meta.put("note", "注册失败：${it.message}") }
                .isSuccess
            meta.put("runnable", ok)
            val at = items.indexOfFirst { it.optString("id") == id }
            if (at >= 0) items[at] = meta else items.add(meta)
        }
        synchronized(lock) {
            saveIndex(items)
            versionFile.writeText(CompatRuntime.ADAPTER_VERSION.toString())
        }
    }

    // ---------------------------------------------------------------- 注册

    private fun putSingle(
        kind: String,
        carrier: String,
        result: CompatDetect.DetectResult,
        entryFile: String,
        payload: ByteArray,
        origin: String,
        installer: VirtualInstaller?,
    ): String {
        val name = result.name.ifBlank { "${kind}_${slug(payload.size.toString())}" }
        val id = "$kind:" + slug(name)
        val meta = baseMeta(id, carrier, kind, kindLabel(kind), name, origin, listOf(entryFile), entryFile)
        return commit(meta, listOf(entryFile to payload), installer)
    }

    private fun baseMeta(
        id: String,
        carrier: String,
        kind: String,
        kindLabel: String,
        name: String,
        origin: String,
        files: List<String>,
        entryFile: String,
    ): JSONObject = JSONObject()
        .put("id", id)
        .put("dir", "$kind-${shortHash(id)}")
        .put("carrier", carrier)
        .put("kind", kind)
        .put("kindLabel", kindLabel)
        .put("name", name.ifBlank { id })
        .put("entries", 1)
        .put("files", JSONArray(files))
        .put("entryFile", entryFile)
        .put("sourceIds", JSONArray(listOf(id)))
        .put("reason", carrier)
        .put("origin", origin)
        .put("importedAtMs", System.currentTimeMillis())
        .put("runnable", false)
        .put("adult", false)
        .put("hosts", JSONArray())

    /** 写盘 + 注册；返回兼容源 id。 */
    private fun commit(meta: JSONObject, files: List<Pair<String, ByteArray>>, installer: VirtualInstaller?): String {
        val id = meta.optString("id")
        val dir = File(compatDir, meta.optString("dir"))
        val filesDir = File(dir, "files")
        filesDir.mkdirs()
        for ((rel, body) in files) {
            val clean = rel.trimStart('/')
            if (clean.isEmpty() || clean.contains("..")) continue
            val f = File(filesDir, clean)
            f.parentFile?.mkdirs()
            f.writeBytes(body)
        }
        dir.mkdirs()
        File(dir, "meta.json").writeText(meta.toString())

        val hosts = CompatHosts.hostsFromFiles(filesDir, meta.optJSONArray("files")?.let { a ->
            (0 until a.length()).map { a.optString(it) }
        } ?: emptyList())
        meta.put("hosts", JSONArray(hosts))

        val vpid = CompatRuntime.virtualPluginId(id)
        meta.put("virtualId", vpid)

        var runnable = false
        var failure: String? = null
        if (installer != null) {
            runCatching { register(meta, installer) }
                .onSuccess { runnable = true }
                .onFailure {
                    // 注册失败绝不能静默：以前只写进 meta.note 就照常返回 imported，
                    // 用户看到「已导入」却在工作台里找不到（py/js/模块全都中招）。
                    failure = it.message ?: it.javaClass.simpleName
                    meta.put("note", "注册失败：$failure")
                }
        }
        meta.put("runnable", runnable)

        synchronized(lock) {
            val items = list().filter { it.optString("id") != id } + meta
            saveIndex(items)
        }
        failure?.let { throw PluginError("E_REGISTER", "源已落库但注册成插件失败：$it") }
        return id
    }

    /** 生成 idj1 脚本并注册成虚拟插件（按 kind 分派，与 desktop 的 register_* 一一对应）。 */
    fun register(meta: JSONObject, installer: VirtualInstaller) {
        val id = meta.optString("id")
        val name = meta.optString("name").ifBlank { id }
        val filesDir = File(File(compatDir, meta.optString("dir")), "files")
        val entry = meta.optString("entryFile").ifBlank { "main.js" }
        val entryFile = File(filesDir, entry)
        val hosts = meta.optJSONArray("hosts")?.let { a -> (0 until a.length()).map { a.optString(it) } } ?: emptyList()
        val kind = meta.optString("kind")

        val script = when (kind) {
            "js" -> {
                if (!entryFile.isFile) throw PluginError("E_LAYOUT", "缺少入口脚本 $entry")
                CompatRuntime.jsSourceToIdj1(entryFile.readText())
            }
            "guoapp" -> {
                if (!entryFile.isFile) throw PluginError("E_LAYOUT", "模块包没有 main.js")
                val manifestFile = File(entryFile.parentFile, "manifest.json")
                val manifest = if (manifestFile.isFile) manifestFile.readText() else "{}"
                val m = runCatching { JSONObject(manifest) }.getOrElse { JSONObject() }
                CompatRuntime.moduleSourceToIdj1(
                    entryFile.readText(),
                    m.optString("id", id.removePrefix("guoapp:")),
                    manifest,
                    m.optString("baseUrl", m.optString("base", "")),
                )
            }
            "py" -> CompatRuntime.pySourceToIdj1(entryFile.absolutePath, name)
            "xbpq" -> CompatRuntime.xbpqSourceToIdj1(entryFile.absolutePath, name, entryFile.readText())
            else -> throw PluginError("E_UNSUPPORTED", "不支持的兼容源类型：$kind")
        }

        val context = JSONObject()
            .put("source", id)
            .put("kind", kind)
            .put("dataDir", root.absolutePath)
        if (kind == "py" || kind == "xbpq") context.put("path", entryFile.absolutePath)
        if (kind == "xbpq") context.put("rule", entryFile.readText())

        val vpid = CompatRuntime.virtualPluginId(id)
        // 模块脚本 declare 的域名从 manifest 里也补一遍（脚本里可能只有相对路径）
        val allHosts = LinkedHashSet(hosts)
        if (kind == "guoapp") {
            val manifestFile = File(entryFile.parentFile, "manifest.json")
            if (manifestFile.isFile) allHosts.addAll(CompatHosts.hostsInText(manifestFile.readText()))
        }
        val archive = CompatRuntime.virtualPluginArchive(id, name, script, allHosts.toList(), context)
        installer.installArchive(archive, vpid)
    }

    // ---------------------------------------------------------------- 模块包

    private class ModulePackage(
        val name: String,
        val sourceId: String,
        val files: List<String>,
        val entry: String,
        val payloads: List<Pair<String, ByteArray>>,
    )

    /**
     * 小果模块 zip：根目录或一级子目录里的 `manifest.json` + 入口 `.js`。
     * 每个模块一个源，路径保留相对布局（脚本里可能按相对路径读同级文件）。
     *
     * 入口解析顺序：`manifest.entry` → `main.js` → 包内任意 `.js`（取层级最浅的那个）。
     * 真实小果模块不少用 `index.js` / `src/index.js`，只认 main.js 会整包判成「无法识别」。
     */
    private fun unpackModules(bytes: ByteArray, fileName: String): List<ModulePackage> {
        if (!CompatZip.isZip(bytes)) return emptyList()
        val entries = runCatching { CompatZip.centralDirectory(bytes) }.getOrNull() ?: return emptyList()
        val names = entries.filter { !it.isDir }.map { it.name.replace('\\', '/') }
        val manifests = names.filter { it == "manifest.json" || it.endsWith("/manifest.json") }
        if (manifests.isEmpty()) return emptyList()
        val out = ArrayList<ModulePackage>()
        for (mf in manifests) {
            val prefix = mf.removeSuffix("manifest.json")
            val manifestBytes = CompatZip.readEntryByName(bytes, mf, entries) ?: continue
            val manifestText = manifestBytes.toString(Charsets.UTF_8)
            val manifest = runCatching { JSONObject(manifestText) }.getOrElse { JSONObject() }
            val scoped = names.filter { it.startsWith(prefix) }.map { it.removePrefix(prefix) }
            val entryName = pickEntry(manifest.optString("entry").trim().trimStart('/'), scoped)
            if (entryName.isEmpty()) continue
            val payloads = names.filter { it.startsWith(prefix) }.mapNotNull { n ->
                val body = CompatZip.readEntryByName(bytes, n, entries) ?: return@mapNotNull null
                n.removePrefix(prefix) to body
            }
            if (payloads.none { it.first == entryName }) continue
            out += ModulePackage(
                name = manifest.optString("name", fileName.substringBeforeLast('.')),
                sourceId = manifest.optString("id", ""),
                files = payloads.map { it.first },
                entry = entryName,
                payloads = payloads,
            )
        }
        return out
    }

    /** 入口文件名解析：清单声明 → main.js → 层级最浅的 .js。都找不到返回空串。 */
    private fun pickEntry(declared: String, scoped: List<String>): String {
        if (declared.isNotEmpty() && scoped.any { it == declared }) return declared
        if (scoped.any { it == "main.js" }) return "main.js"
        return scoped
            .filter { it.lowercase().endsWith(".js") }
            .minByOrNull { it.count { ch -> ch == '/' } }
            .orEmpty()
    }

    // ---------------------------------------------------------------- 导出

    /**
     * 按形态导出兼容源。`carrier` 用 `CompatDetect.Carrier.code`：
     * `moduleBundle` / `moduleZip` / `xbpqBatch` / `xbpqRule` / `jsSubscription` / `pySubscription` / `jsScript` / `pyScript`。
     *
     * 返回 `Pair(文件名, 字节)`；文本产物（xbpq json / 单脚本）也按字节返回，写盘时原样落。
     */
    fun export(carrier: String, ids: List<String>): Pair<String, ByteArray> {
        val metas = list().filter { ids.isEmpty() || it.optString("id") in ids }
        if (metas.isEmpty()) throw PluginError("E_EMPTY", "没有可导出的兼容源")
        fun filesDir(meta: JSONObject) = File(File(compatDir, meta.optString("dir")), "files")

        return when (carrier) {
            "moduleBundle", "moduleIndex" -> {
                val entries = metas.filter { it.optString("kind") == "guoapp" }.map { meta ->
                    val dir = filesDir(meta)
                    val manifest = File(dir, "manifest.json")
                    val code = File(dir, meta.optString("entryFile"))
                    CompatExport.ModuleEntry(
                        meta.optString("id").removePrefix("guoapp:"),
                        if (manifest.isFile) manifest.readText() else "{}",
                        if (code.isFile) code.readText() else "",
                    )
                }
                CompatExport.MODULE_BUNDLE_FILE to CompatExport.moduleBundle(entries)
            }
            "moduleZip" -> {
                val meta = metas.first()
                val dir = filesDir(meta)
                val manifest = File(dir, "manifest.json")
                val code = File(dir, meta.optString("entryFile"))
                val entry = CompatExport.ModuleEntry(
                    meta.optString("id").removePrefix("guoapp:"),
                    if (manifest.isFile) manifest.readText() else "{}",
                    if (code.isFile) code.readText() else "",
                )
                CompatExport.safeFileName(entry.id) + ".zip" to CompatExport.modulePackage(entry)
            }
            "xbpqBatch" -> {
                val entries = metas.filter { it.optString("kind") == "xbpq" }.map { meta ->
                    val rule = File(filesDir(meta), "rule.json").let { if (it.isFile) it.readText() else "" }
                    val base = CompatDetect.ruleSiteBase(rule)
                    CompatExport.XbpqEntry(meta.optString("name"), base, if (base.contains("/provide/vod")) "json" else "", rule)
                }
                CompatExport.XBPQ_BATCH_FILE to CompatExport.xbpqBatch(entries).toByteArray(Charsets.UTF_8)
            }
            "xbpqRule" -> {
                val meta = metas.first()
                val rule = File(filesDir(meta), "rule.json").let { if (it.isFile) it.readText() else "{}" }
                CompatExport.suggestedFileName("xbpqRule", meta.optString("name"), meta.optString("id")) to
                    rule.toByteArray(Charsets.UTF_8)
            }
            "jsSubscription", "pySubscription" -> {
                val kind = if (carrier.startsWith("py")) "py" else "js"
                val ext = if (kind == "py") "py" else "js"
                val entries = metas.filter { it.optString("kind") == kind }.map { meta ->
                    val entry = File(filesDir(meta), meta.optString("entryFile").ifBlank { "main.$ext" })
                    CompatExport.ScriptEntry(
                        meta.optString("name"),
                        "main.$ext",
                        if (entry.isFile) entry.readText() else "",
                    )
                }
                val name = if (kind == "py") CompatExport.PY_SUBSCRIPTION_FILE else CompatExport.JS_SUBSCRIPTION_FILE
                name to CompatExport.scriptSubscription(entries, ext)
            }
            "jsScript", "pyScript" -> {
                val meta = metas.first()
                val ext = if (carrier == "pyScript") "py" else "js"
                val entry = File(filesDir(meta), meta.optString("entryFile").ifBlank { "main.$ext" })
                CompatExport.suggestedFileName(carrier, meta.optString("name"), meta.optString("id")) to
                    (if (entry.isFile) entry.readBytes() else ByteArray(0))
            }
            else -> throw PluginError("E_UNSUPPORTED", "不支持的导出形态：$carrier")
        }
    }

    // ---------------------------------------------------------------- 工具

    private fun kindLabel(kind: String) = when (kind) {
        "js" -> "JS 沙箱源"
        "py" -> "PY 沙箱源"
        "xbpq" -> "XBPQ 规则"
        "guoapp" -> "小果模块"
        else -> kind
    }

    companion object {
        fun shortHash(text: String): String {
            val d = MessageDigest.getInstance("SHA-256").digest(text.toByteArray(Charsets.UTF_8))
            return d.take(6).joinToString("") { "%02x".format(it.toInt() and 0xff) }
        }

        fun slug(name: String): String {
            val cleaned = name.trim().lowercase()
                .map { if (it.isLetterOrDigit() && it.code < 128 || it == '-' || it == '_') it else '-' }
                .joinToString("")
                .trim('-')
                .replace(Regex("-{2,}"), "-")
            val base = cleaned.take(24).ifEmpty { "source" }
            return "$base-${shortHash(name)}"
        }
    }
}

/** 兼容层的可读错误（携带错误码，UI 直接展示 message）。 */
class PluginError(val code: String, message: String) : Exception(message)

/** XBPQ 批量合集拆站（`format=duanju-custom-sources`）。 */
/**
 * 在线模块仓库清单解析（`desktop/rust/src/state/compat.rs::compat_import_module_index` 的 Kotlin 同构）。
 *
 * 两种形态：
 * - `format:数字` + `modules:[{id,name,repo,tag,sha256,path}]` —— 模块仓库本体；
 * - `items:[{name,url}]` —— 仓库列表，每条 url 指向一份上面的 index.json。
 *
 * 每条都没有脚本直链，下载地址要自己拼：
 * `repo` 是 `owner/name` 时 → `https://github.com/<repo>/archive/[refs/tags/<tag>|HEAD].zip`；
 * 否则用 `path`（相对清单地址）或 `repo` 本身就是 http 直链。
 */
internal object ModuleIndex {
    data class Entry(val id: String, val name: String, val url: String, val fileName: String)

    private const val MAX_ROWS = 200

    fun entries(text: String, baseOrigin: String = ""): List<Entry> {
        val root = runCatching { org.json.JSONTokener(text.trim()).nextValue() }.getOrNull() as? JSONObject
            ?: return emptyList()
        val out = ArrayList<Entry>()
        val modules = root.optJSONArray("modules")
        if (modules != null) {
            for (i in 0 until minOf(modules.length(), MAX_ROWS)) {
                val row = modules.optJSONObject(i) ?: continue
                val id = row.optString("id").trim()
                val name = row.optString("name").trim().ifEmpty { id }
                val url = downloadUrl(row, baseOrigin) ?: continue
                out += Entry(id, name, url, fileNameOf(url))
            }
            return out
        }
        val items = root.optJSONArray("items")
        if (items != null) {
            for (i in 0 until minOf(items.length(), MAX_ROWS)) {
                val row = items.optJSONObject(i) ?: continue
                val url = row.optString("url").trim()
                if (url.isEmpty()) continue
                val name = row.optString("name").trim().ifEmpty { fileNameOf(url) }
                out += Entry(row.optString("id").trim().ifEmpty { name }, name, url, fileNameOf(url))
            }
        }
        return out
    }

    private fun downloadUrl(row: JSONObject, baseOrigin: String): String? {
        val repo = row.optString("repo").trim()
        val tag = row.optString("tag").trim()
        val path = row.optString("path").trim()
        if (repo.startsWith("http://") || repo.startsWith("https://")) return repo
        if (repo.isNotEmpty() && repo.count { it == '/' } == 1 && !repo.endsWith(".zip")) {
            val slug = repo.trim('/')
            return if (tag.isEmpty()) "https://github.com/$slug/archive/HEAD.zip"
            else "https://github.com/$slug/archive/refs/tags/$tag.zip"
        }
        if (path.isNotEmpty()) {
            if (path.startsWith("http://") || path.startsWith("https://")) return path
            if (baseOrigin.isNotEmpty()) {
                // baseOrigin 是**清单文件**的地址，相对路径要按它的目录拼，否则会拼成
                // `.../index.json/pkg/a.zip`（多出一层文件名）。
                val dir = baseOrigin.substringBefore('?').substringBefore('#').substringBeforeLast('/', "")
                val rel = path.trimStart('.', '/', '\\')
                return if (dir.isEmpty()) rel else dir.trimEnd('/') + "/" + rel
            }
        }
        if (repo.isNotEmpty()) {
            return if (tag.isEmpty()) "https://github.com/$repo/archive/HEAD.zip"
            else "https://github.com/$repo/archive/refs/tags/$tag.zip"
        }
        return null
    }

    private fun fileNameOf(url: String): String =
        url.substringBefore('?').substringAfterLast('/').ifEmpty { "module.zip" }
}

internal object XbpqBatch {
    data class Site(val name: String, val base: String, val rule: String)

    fun sites(text: String): List<Site> {
        val root = runCatching { org.json.JSONTokener(text).nextValue() }.getOrNull() as? JSONObject ?: return emptyList()
        if (root.optString("format") != "duanju-custom-sources") return emptyList()
        val arr = root.optJSONArray("sites") ?: return emptyList()
        val out = ArrayList<Site>()
        for (i in 0 until arr.length()) {
            val row = arr.optJSONObject(i) ?: continue
            val rule = when (val raw = row.opt("rule")) {
                is JSONObject -> raw.toString()
                is String -> raw.trim()
                else -> ""
            }
            val declared = row.optString("url", row.optString("base", "")).trim()
            val base = if (declared.isEmpty()) CompatDetect.ruleSiteBase(rule) else declared
            if (base.isEmpty()) continue
            if (rule.isEmpty() && !CompatDetect.isCollectEndpoint(base)) continue
            out += Site(row.optString("name", base), base, rule)
        }
        return out
    }
}

/** JS/PY 订阅条目（`{plugins:[…]}` 或 `{js:[…]}` / `{sources:[…]}`）。 */
internal object Subscription {
    data class Entry(val name: String, val url: String)

    /**
     * 订阅条目解析。`baseUrl` 是订阅清单自身的地址：真实订阅普遍写**相对路径**
     * （小果的 `xiaoguo.json` 就是 `".\\hongguo.js"` 这种 Windows 反斜杠形态），
     * 必须按清单目录拼成绝对地址，否则整份订阅会被判成「没有可导入的源条目」。
     */
    fun entries(text: String, baseUrl: String = ""): List<Entry> {
        val root = runCatching { org.json.JSONTokener(text).nextValue() }.getOrNull() ?: return emptyList()
        val out = ArrayList<Entry>()
        fun addRow(obj: JSONObject) {
            val raw = listOf("url", "address", "src", "path", "script", "link")
                .map { obj.optString(it, "") }.firstOrNull { it.isNotBlank() } ?: return
            val url = absolute(baseUrl, raw) ?: return
            out += Entry(obj.optString("name", obj.optString("id", url.substringAfterLast('/'))), url)
        }
        fun walk(value: Any?) {
            when (value) {
                is JSONArray -> value.forEach { item ->
                    when (item) {
                        is JSONObject -> addRow(item)
                        is String -> absolute(baseUrl, item)?.let { out += Entry(it.substringAfterLast('/'), it) }
                    }
                }
                is JSONObject -> {
                    for (key in listOf("plugins", "js", "scripts", "sources", "list", "data", "urls")) {
                        if (value.has(key)) walk(value.opt(key))
                    }
                }
            }
        }
        walk(root)
        return out.distinctBy { it.url }
    }

    /**
     * 条目地址 → 绝对地址。已经是 http(s) 的原样返回；相对路径按 [baseUrl] 的目录拼。
     * `.\x.js` / `./x.js` / `x.js` 三种写法等价（Windows 反斜杠统一成正斜杠）。
     */
    private fun absolute(baseUrl: String, raw0: String): String? {
        val raw = raw0.trim()
        if (raw.isEmpty()) return null
        if (raw.startsWith("http://") || raw.startsWith("https://")) return raw
        if (raw.startsWith("data:")) return null
        if (baseUrl.isEmpty()) return null
        val rel = raw.replace('\\', '/').removePrefix("./").trimStart('/')
        if (rel.isEmpty()) return null
        val dir = baseUrl.substringBefore('?').substringBefore('#').substringBeforeLast('/', "")
        return if (dir.isEmpty()) rel else "$dir/$rel"
    }
}
