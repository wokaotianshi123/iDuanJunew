package com.iduanjunew.app.core.compat

import java.io.ByteArrayOutputStream
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import org.json.JSONObject

/**
 * 统一导出的 Android 实现（`prototypes/guoapp-compat/dart/lib/compat_export.dart` 的同构）。
 *
 * 布局与命名见 `docs/guoapp-compat/FORMATS_ZH.md §7`。硬性要求：产物必须能被小果原版
 * 原样导入（round-trip），所以字段顺序、2 空格缩进、`&<>` 不转义三条都不能省，
 * 否则同一份源在两端的 diff 永远不干净。
 */
object CompatExport {

    const val MODULE_BUNDLE_FILE = "xiaoguo-modules.zip"
    const val XBPQ_BATCH_FILE = "xiaoguo-xbpq.json"
    const val JS_SUBSCRIPTION_FILE = "xiaoguo-js.zip"
    const val PY_SUBSCRIPTION_FILE = "xiaoguo-py.zip"
    const val SUBSCRIPTION_CONFIG = "xiaoguo.json"

    data class ModuleEntry(val id: String, val manifest: String, val code: String)
    data class ScriptEntry(val name: String, val fileName: String, val script: String)
    data class XbpqEntry(val name: String, val url: String, val type: String, val rule: String)

    /** 模块合集：成员 `<id>.zip`，每个子包根目录放 manifest.json + main.js。 */
    fun moduleBundle(entries: List<ModuleEntry>): ByteArray {
        require(entries.isNotEmpty()) { "没有可导出的模块" }
        val used = HashSet<String>()
        val out = linkedMapOf<String, ByteArray>()
        for (entry in entries) {
            val id = entry.id.trim().ifEmpty { "module" }
            var fileName = safeFileName(id) + ".zip"
            var index = 2
            while (!used.add(fileName.lowercase())) {
                fileName = safeFileName(id) + "-$index.zip"
                index++
            }
            out[fileName] = modulePackage(entry)
        }
        return zip(out)
    }

    /** 单个模块包。 */
    fun modulePackage(entry: ModuleEntry): ByteArray = zip(
        linkedMapOf(
            "manifest.json" to entry.manifest.toByteArray(Charsets.UTF_8),
            "main.js" to entry.code.toByteArray(Charsets.UTF_8),
        ),
    )

    /** XBPQ 批量：`duanju-custom-sources`，字段顺序固定、2 空格缩进、`&<>` 不转义。 */
    fun xbpqBatch(entries: List<XbpqEntry>): String {
        require(entries.isNotEmpty()) { "没有可导出的 XBPQ 规则" }
        val sb = StringBuilder()
        sb.append("{\n  \"format\": \"duanju-custom-sources\",\n  \"version\": 1,\n")
        sb.append("  \"count\": ").append(entries.size).append(",\n  \"sites\": [\n")
        entries.forEachIndexed { i, e ->
            sb.append("    {\n")
            sb.append("      \"name\": ").append(quote(e.name)).append(",\n")
            sb.append("      \"url\": ").append(quote(e.url)).append(",\n")
            if (e.type.isNotEmpty()) sb.append("      \"type\": ").append(quote(e.type)).append(",\n")
            sb.append("      \"rule\": ").append(quote(e.rule)).append('\n')
            sb.append("    }").append(if (i < entries.size - 1) "," else "").append('\n')
        }
        sb.append("  ]\n}\n")
        return sb.toString()
    }

    /** 脚本订阅包：`xiaoguo.json` + 脚本，地址写 `.\\文件名`。 */
    fun scriptSubscription(entries: List<ScriptEntry>, extension: String): ByteArray {
        val ext = extension.lowercase().replace(".", "")
        require(ext == "js" || ext == "py") { "订阅包只支持 js / py，收到 $extension" }
        require(entries.isNotEmpty()) { "没有可导出的脚本源" }
        val used = HashSet<String>()
        val files = linkedMapOf<String, ByteArray>()
        val rows = ArrayList<Pair<String, String>>()
        for (entry in entries) {
            var name = entry.fileName.trim().ifEmpty { entry.name }.replace('\\', '/')
            if (name.contains('/')) name = name.substringAfterLast('/')
            if (!name.lowercase().endsWith(".$ext")) {
                name = (entry.name.trim().ifEmpty { "source" }) + ".$ext"
            }
            var unique = safeFileName(name)
            var stem = unique.substring(0, unique.length - ext.length - 1)
            var index = 2
            while (!used.add(unique.lowercase())) {
                unique = "$stem-$index.$ext"
                index++
            }
            files[unique] = entry.script.toByteArray(Charsets.UTF_8)
            rows += entry.name to ".\\$unique"
        }
        val cfg = StringBuilder("{\n  \"sources\": [\n")
        rows.forEachIndexed { i, (n, u) ->
            cfg.append("    {\n      \"name\": ").append(quote(n)).append(",\n")
            cfg.append("      \"url\": ").append(quote(u)).append("\n    }")
                .append(if (i < rows.size - 1) "," else "").append('\n')
        }
        cfg.append("  ]\n}\n")
        files[SUBSCRIPTION_CONFIG] = cfg.toString().toByteArray(Charsets.UTF_8)
        return zip(files)
    }

    /** 导出文件名建议（与三端同一张表）。 */
    fun suggestedFileName(carrier: String, name: String = "", id: String = ""): String = when (carrier) {
        "moduleBundle", "moduleIndex", "moduleRepositories" -> MODULE_BUNDLE_FILE
        "moduleZip" -> safeFileName(if (id.isEmpty()) name else id) + ".zip"
        "xbpqBatch" -> XBPQ_BATCH_FILE
        "xbpqRule" -> safeFileName(if (name.isEmpty()) "xbpq" else name) + ".json"
        "jsSubscription", "jsSubscriptionZip" -> JS_SUBSCRIPTION_FILE
        "pySubscription", "pySubscriptionZip" -> PY_SUBSCRIPTION_FILE
        "jsScript" -> safeFileName(if (id.isEmpty()) name else id) + ".js"
        "pyScript" -> safeFileName(if (id.isEmpty()) name else id) + ".py"
        else -> "xiaoguo-export.zip"
    }

    // ---------------------------------------------------------------- 内部

    private fun quote(raw: String): String = JSONObject.quote(raw)
        .replace("\\u0026", "&").replace("\\u003c", "<").replace("\\u003e", ">")

    /** 确定性 zip：固定时间戳与顺序，保证同一份源导出两次字节一致。 */
    private fun zip(files: Map<String, ByteArray>): ByteArray {
        val buffer = ByteArrayOutputStream()
        ZipOutputStream(buffer).use { out ->
            for ((name, body) in files) {
                val entry = ZipEntry(name)
                entry.time = 315_532_800_000L // 1980-01-01，固定值让 diff 稳定
                out.putNextEntry(entry)
                out.write(body)
                out.closeEntry()
            }
        }
        return buffer.toByteArray()
    }

    fun safeFileName(raw: String): String {
        var name = raw.trim().map { ch ->
            if (ch in "\\/:*?\"<>|" || ch.code in 0..31) '_' else ch
        }.joinToString("")
        name = name.replace(Regex("\\s+"), " ").trim()
        if (name.isEmpty()) name = "source"
        if (name.length > 80) name = name.substring(0, 80)
        return name
    }
}
