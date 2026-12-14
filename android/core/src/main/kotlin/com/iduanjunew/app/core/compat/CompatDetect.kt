package com.iduanjunew.app.core.compat

import java.io.ByteArrayInputStream
import java.security.MessageDigest
import java.util.Base64
import java.util.zip.GZIPInputStream
import org.json.JSONArray
import org.json.JSONObject

/**
 * 统一格式探测（Android 端）。
 *
 * **这份文件是 `prototypes/guoapp-compat/dart/lib/compat_detect.dart` 的逐条移植**，
 * 判定顺序、阈值、键表、提示文案必须与该参考实现完全一致；对拍基准是
 * `docs/guoapp-compat/fixtures/detect_golden.json`（51 条，覆盖全部 carrier）。
 *
 * 规则编号（本文件里的 `@T`/`@Z`/`@A`/`@J`/`@C`/`@P` 加两位数字）是四端共用的锚点：
 * 改规则要连编号一起改，否则 `bin/compat_audit.dart` 会报「规则序列不一致」。
 *
 * 一处刻意的差异：`org.json` 比 Dart 的 `jsonDecode` 宽松（允许单引号、
 * 裸键、尾逗号）。这是**超集**，只影响本就畸形的输入，不影响 golden 用例；
 * 若真要在四端统一，应该统一"更宽松"而不是把 Android 收紧。
 */
object CompatDetect {

    /** 载体：源在磁盘/网络上的具体形态。`code` 与 Dart `Carrier.code` 逐字一致。 */
    enum class Carrier(val code: String) {
        ModuleZip("moduleZip"),
        ModuleBundle("moduleBundle"),
        ModuleIndex("moduleIndex"),
        ModuleRepositories("moduleRepositories"),
        ModuleManifest("moduleManifest"),
        ModuleScript("moduleScript"),
        ManifestOnly("manifestOnly"),
        XbpqRule("xbpqRule"),
        XbpqBatch("xbpqBatch"),
        XbpqList("xbpqList"),
        JsScript("jsScript"),
        JsSubscription("jsSubscription"),
        JsSubscriptionZip("jsSubscriptionZip"),
        PyScript("pyScript"),
        PySubscription("pySubscription"),
        PySubscriptionZip("pySubscriptionZip"),
        /** HGhubX 源包（`hg.json` / `hghubx-src://` 口令）：manifest + code 装在一个 JSON 里。 */
        HgxPackage("hgxPackage"),
        IdjPlugin("idjPlugin"),
        IdjSubscription("idjSubscription"),
        IdjBackup("idjBackup"),
        IdjLegadoSource("idjLegadoSource"),
        Tvbox("tvbox"),
        M3u("m3u"),
        UrlList("urlList"),
        Unknown("unknown");

        /** 该载体产出哪类源；仓库/订阅本身不是源，归到它将要产出的类型。 */
        val kind: CompatKind
            get() = when (this) {
                ModuleZip, ModuleBundle, ModuleIndex, ModuleRepositories, ModuleManifest,
                ModuleScript, ManifestOnly -> CompatKind.GuoappModule

                XbpqRule, XbpqBatch, XbpqList -> CompatKind.Xbpq
                JsScript, JsSubscription, JsSubscriptionZip, HgxPackage -> CompatKind.Js
                PyScript, PySubscription, PySubscriptionZip -> CompatKind.Py
                IdjPlugin, IdjSubscription, IdjBackup, IdjLegadoSource, Tvbox, M3u,
                UrlList, Unknown -> CompatKind.None
            }

        /** 该载体本身就是一个可直接安装的源吗（仓库/订阅要先展开）。 */
        val isDirectSource: Boolean
            get() = this == ModuleZip || this == XbpqRule || this == JsScript ||
                this == PyScript || this == HgxPackage
    }

    enum class CompatKind(val code: String, val label: String, val prefix: String) {
        GuoappModule("guoappModule", "小果模块", "guoapp:"),
        Xbpq("xbpq", "XBPQ 规则", "xbpq:"),
        Js("js", "JS 沙箱源", "js:"),
        Py("py", "PY 沙箱源", "py:"),
        None("none", "未识别", ""),
    }

    /** 探测结果。三端只依赖这里列出的字段，别各自加私货。 */
    data class DetectResult(
        val carrier: Carrier,
        val reason: String,
        val name: String = "",
        val sourceIds: List<String> = emptyList(),
        val score: Int = 0,
        val entries: Int = 0,
    ) {
        val kind: CompatKind get() = carrier.kind
        val ok: Boolean get() = carrier != Carrier.Unknown
    }

    // 下面 6 组键表是四端必须逐字一致的判定数据。
    // 审计工具（`bin/compat_audit.dart`）按 `@set` 标记跨语言对拍，改动必须四端同步。

    // @set begin xbpqStrong
    private val XBPQ_STRONG_KEYS = setOf("分类url", "分类Url", "分类", "播放数组", "数组", "跳转播放链接")
    // @set end

    // @set begin xbpqWeak
    private val XBPQ_WEAK_KEYS = setOf(
        "主页url", "首页url", "标题", "链接", "列表图片", "搜索url", "详情url", "二次截取", "请求头",
        "类型", "线路数组", "播放列表", "播放标题", "播放链接",
    )
    // @set end

    // @set begin xbpqVeto
    private val XBPQ_VETO_KEYS = setOf("bookSourceUrl", "ruleSearch", "bookSourceName")
    // @set end

    // @set begin subscriptionContainer
    private val SUBSCRIPTION_CONTAINER_KEYS = listOf("sources", "js", "scripts", "list", "data", "plugins", "urls")
    // @set end

    // @set begin subscriptionUrl
    private val SUBSCRIPTION_URL_KEYS = listOf("url", "address", "src", "path")
    // @set end

    // @set begin subscriptionName
    private val SUBSCRIPTION_NAME_KEYS = listOf("name", "title")
    // @set end

    // ---------------------------------------------------------------- 入口

    /** 统一入口：先给字节就给字节，否则按文本判。 */
    fun detect(text: String? = null, bytes: ByteArray? = null, fileName: String = ""): DetectResult {
        if (bytes != null && bytes.isNotEmpty()) return detectBytes(bytes, fileName)
        if (text != null && text.isNotEmpty()) return detectText(text, fileName)
        return DetectResult(Carrier.Unknown, "没有输入")
    }

    /** 文本输入探测。 */
    fun detectText(text: String, fileName: String = ""): DetectResult {
        val body = stripBom(text).replace("\r\n", "\n").replace('\r', '\n')
        val trimmed = body.trim()
        if (trimmed.isEmpty()) {
            // @T01
            return DetectResult(Carrier.Unknown, "内容为空")
        }
        if (trimmed.startsWith("#EXTM3U")) {
            // @T02
            return DetectResult(Carrier.M3u, "以 #EXTM3U 开头")
        }
        if (trimmed.startsWith("hghubx-src://")) {
            // @T06
            hgxFromShare(trimmed.substring("hghubx-src://".length))?.let { return it }
            return DetectResult(Carrier.Unknown, "HGhubX 口令解码后不是有效源包")
        }
        if (looksLikeBareShare(trimmed)) {
            // 裸 base64 可能只是随手粘贴的脚本/配置，解不动就走原来的判定，不能直接报错。
            hgxFromShare(trimmed)?.let { return it }
        }
        if (trimmed.startsWith("{") || trimmed.startsWith("[")) {
            // @T03
            val parsed = parseJsonLoose(trimmed)
            if (parsed != null) return classifyJson(parsed, fileName)
            // 看着像 JSON 但解析失败：可能是脚本里带了 JSON 字面量，继续按代码试。
        }
        classifyCode(trimmed, fileName)?.let { return it } // @T04
        // @T05
        return classifyPlainLines(trimmed)
    }

    /** 字节输入（zip）探测。 */
    fun detectBytes(bytes: ByteArray, fileName: String = ""): DetectResult {
        if (!CompatZip.isZip(bytes)) {
            return detectText(bytes.toString(Charsets.UTF_8), fileName)
        }
        val entries = try {
            CompatZip.centralDirectory(bytes)
        } catch (error: CompatZip.ZipFormatException) {
            return DetectResult(Carrier.Unknown, "压缩包损坏：${error.message}")
        }
        if (entries.isEmpty()) return DetectResult(Carrier.Unknown, "空压缩包")
        val names = entries.filter { !it.isDir }.map { it.name.replace('\\', '/') }
        val lower = names.map { it.lowercase() }.toSet()

        if ("backup.json" in lower) {
            // @Z01
            return DetectResult(Carrier.IdjBackup, "含 backup.json", entries = names.size)
        }

        if ("manifest.json" in lower) {
            val manifestBytes = CompatZip.readEntryByName(bytes, "manifest.json", entries)
            val manifest = manifestBytes?.let { objOrNull(parseJsonLoose(it.toString(Charsets.UTF_8))) }
            val hasMain = "main.js" in lower
            if (manifest != null) {
                val idjMark = manifest.has("idj") || manifest.has("engine") ||
                    manifest.has("script") || manifest.has("idjVersion")
                if (idjMark) {
                    // @Z02
                    return DetectResult(
                        Carrier.IdjPlugin,
                        "manifest 含 idj/engine/script 字段",
                        name = strOr(manifest, "name", ""),
                        sourceIds = idIfPresent(manifest, "id"),
                        score = 95,
                        entries = names.size,
                    )
                }
                val hasId = manifest.has("id") && !manifest.isNull("id")
                if (hasMain && hasId) {
                    // @Z03
                    return DetectResult(
                        Carrier.ModuleZip,
                        "根目录 manifest.json + main.js，清单有 id",
                        name = strOr(manifest, "name", strOr(manifest, "id", "")),
                        sourceIds = idIfPresent(manifest, "id"),
                        score = 100,
                        entries = names.size,
                    )
                }
                // manifest 用 `entry` 指向非 main.js 的入口（真实小果模块常见 `index.js` / `src/index.js`）。
                // 没有这一条就会被 @Z04 判成「清单有 id 但缺少 main.js」→ 用户看到「无法识别」。
                val declaredEntry = manifest.optString("entry").trim().trimStart('/')
                if (!hasMain && declaredEntry.isNotEmpty() && declaredEntry.lowercase() in lower) {
                    // @Z03b
                    return DetectResult(
                        Carrier.ModuleZip,
                        "根目录 manifest.json + 清单声明的入口 $declaredEntry",
                        name = strOr(manifest, "name", strOr(manifest, "id", "")),
                        sourceIds = idIfPresent(manifest, "id"),
                        score = 96,
                        entries = names.size,
                    )
                }
                if (!hasMain && hasId) {
                    // @Z04 只有清单：可能是资源包，也可能漏了入口脚本。
                    // 有任一 .js 就当模块包（入口名由 manifest.entry 或 unpackModules 兜底解析），
                    // 否则才是真的缺入口。
                    val anyJs = names.any { it.lowercase().endsWith(".js") }
                    if (anyJs) {
                        // @Z04b
                        return DetectResult(
                            Carrier.ModuleZip,
                            "根目录 manifest.json + 其它 .js 入口（清单未声明 entry 或与 main.js 不同名）",
                            name = strOr(manifest, "name", strOr(manifest, "id", "")),
                            sourceIds = idIfPresent(manifest, "id"),
                            score = 92,
                            entries = names.size,
                        )
                    }
                    return DetectResult(
                        Carrier.Unknown,
                        "清单有 id 但缺少 main.js",
                        name = strOr(manifest, "name", ""),
                        entries = names.size,
                    )
                }
            }
        }

        if ("xiaoguo.json" in lower) {
            val hasPy = names.any { it.lowercase().endsWith(".py") }
            val hasJs = names.any { it.lowercase().endsWith(".js") }
            if (hasPy && !hasJs) {
                // @Z05
                return DetectResult(
                    Carrier.PySubscriptionZip,
                    "含 xiaoguo.json 与 .py 脚本",
                    name = "xiaoguo.json",
                    entries = names.size,
                )
            }
            // @Z06
            return DetectResult(
                Carrier.JsSubscriptionZip,
                "含 xiaoguo.json 与 .js 脚本",
                name = "xiaoguo.json",
                entries = names.size,
            )
        }

        if (names.isNotEmpty() && names.all { it.lowercase().endsWith(".zip") }) {
            // @Z07
            return DetectResult(Carrier.ModuleBundle, "成员全部是子 zip", name = fileName, entries = names.size)
        }

        // 必须按**去重后的子目录**计数：一个目录的 manifest.json 与 main.js 两个成员
        // 都会走到这里，逐条计数会把 2 个目录数成 4（与 Dart 参考实现不一致）。
        val folders = LinkedHashSet<String>()
        for (name in names) {
            val cut = name.indexOf('/')
            if (cut <= 0) continue
            folders.add(name.substring(0, cut))
        }
        var folderModules = 0
        for (folder in folders) {
            val lowered = folder.lowercase()
            if ("$lowered/manifest.json" in lower && "$lowered/main.js" in lower) folderModules++
        }
        if (folderModules > 0) {
            // @Z08
            return DetectResult(
                Carrier.ModuleBundle,
                "一级子目录里含 manifest.json + main.js（$folderModules 个）",
                name = fileName,
                entries = names.size,
            )
        }

        // @Z09
        return DetectResult(Carrier.Unknown, "zip 结构合法，但没有找到可导入的内容", entries = names.size)
    }

    // ---------------------------------------------------------------- JSON 分支

    private val HGX_ID = Regex("^[a-z0-9][a-z0-9._-]{1,95}$")
    private val BARE_SHARE = Regex("^[A-Za-z0-9+/\\-_=\\s]+$")

    /**
     * HGhubX 源包的结构判定（`hg.json` 本体）。
     *
     * 条件与 guoappxp 的 `HgxSourcePackage.tryParse` 一致：manifest 是对象且 id/name
     * 非空、id 符合 `^[a-z0-9][a-z0-9._-]{1,95}$`、code 非空且不超过 256 KB。
     */
    private fun hgxResultOf(map: JSONObject): DetectResult? {
        val manifest = map.opt("manifest") as? JSONObject ?: return null
        val code = map.opt("code") as? String ?: return null
        val id = manifest.optString("id").trim()
        val name = manifest.optString("name").trim()
        if (id.isEmpty() || name.isEmpty()) return null
        if (!HGX_ID.matches(id)) return null
        val body = code.trim()
        if (body.isEmpty() || body.toByteArray(Charsets.UTF_8).size > 256 * 1024) return null
        return DetectResult(
            Carrier.HgxPackage,
            "HGhubX 源包（manifest + code）",
            name = name,
            entries = 1,
            score = 100,
        )
    }

    private fun looksLikeBareShare(text: String): Boolean =
        text.length in 80..(4 * 1024 * 1024) && BARE_SHARE.matches(text)

    /** 解分享口令：base64url（标准 base64 也认）→ 可选 gzip → JSON → 源包。 */
    private fun hgxFromShare(payload: String): DetectResult? {
        return try {
            val compact = payload.replace(Regex("\\s"), "")
            // 口令正文可能是 url-safe 也可能是标准 base64，带不带 `=` 填充都得认。
            val padded = when (compact.length % 4) {
                2 -> "$compact=="
                3 -> "$compact="
                else -> compact
            }
            var bytes = Base64.getUrlDecoder().decode(padded)
            if (bytes.size > 8 * 1024 * 1024) return null
            if (bytes.size > 2 && bytes[0] == 0x1f.toByte() && bytes[1] == 0x8b.toByte()) {
                bytes = GZIPInputStream(ByteArrayInputStream(bytes)).use { it.readBytes() }
            }
            val parsed = JSONObject(String(bytes, Charsets.UTF_8))
            hgxResultOf(parsed)
        } catch (_: Exception) {
            null
        }
    }

    private fun classifyJson(parsed: Any, fileName: String): DetectResult {
        // @A01 Legado 书源（数组或单条）：带 bookSourceUrl/ruleSearch，交给小说模块，
        // 绝不允许被订阅规则吞掉（真实踩过：书源数组会命中订阅容器）。
        if (looksLegado(parsed)) {
            return DetectResult(
                Carrier.IdjLegadoSource,
                "Legado 书源（bookSourceUrl/ruleSearch）",
                name = fileName,
                score = 95,
                entries = if (parsed is JSONArray) parsed.length() else 1,
            )
        }
        if (parsed is JSONArray) {
            // @A02 订阅数组：必须至少一条带地址，否则不是订阅。
            val rows = subscriptionRowsOfArray(parsed)
            if (rows.isNotEmpty()) {
                subscriptionResult(rows, "数组形态的订阅")?.let { return it }
            }
            return DetectResult(Carrier.Unknown, "数组里没有可识别的条目")
        }
        val map = parsed as? JSONObject
            ?: return DetectResult(Carrier.Unknown, "JSON 根不是对象/数组")

        // @A03 HGhubX 源包（`hg.json`）：manifest 与 code 装在同一个 JSON 里，本身就是源。
        // 必须先于 iDuanJu 插件包判定——两者都带 manifest，区别在于 HGX 带 `code` 而没有 `files`。
        hgxResultOf(map)?.let { return it }

        // @J01 小果自定义源合集。
        if (map.optString("format") == "duanju-custom-sources" && map.opt("sites") is JSONArray) {
            val sites = map.getJSONArray("sites")
            return DetectResult(
                Carrier.XbpqBatch,
                "format=duanju-custom-sources 且含 sites",
                name = fileName,
                sourceIds = xbpqIdsOf(sites),
                score = 100,
                entries = sites.length(),
            )
        }

        // @J02 iDuanJu 插件订阅。
        if (map.has("plugins") || map.has("cms")) {
            return DetectResult(
                Carrier.IdjSubscription,
                "顶层含 plugins / cms（iDuanJu 既有订阅）",
                name = strOr(map, "name", fileName),
                score = 100,
            )
        }

        // @J03 iDuanJu 插件包（真实形态是 JSON 文本：{manifest,files} 或裸清单 + schema）。
        if (looksIdjPluginJson(map)) {
            val manifest = objOrNull(map.opt("manifest"))
            val idValue = manifest?.opt("id") ?: map.opt("id")
            return DetectResult(
                Carrier.IdjPlugin,
                "JSON 插件包：manifest+files / schema 以 idj 开头",
                name = if (manifest != null) strOr(manifest, "name", fileName) else strOr(map, "name", fileName),
                sourceIds = if (idValue == null || idValue == JSONObject.NULL) emptyList() else listOf(jsonText(idValue)),
                score = 95,
                entries = 1,
            )
        }

        // @J04 在线仓库清单。
        val modules = map.opt("modules")
        if (modules is JSONArray && map.opt("format") is Number) {
            val ids = (0 until modules.length()).mapNotNull { index ->
                objOrNull(modules.opt(index))?.takeIf { it.has("id") }?.let { jsonText(it.opt("id")) }
            }
            return DetectResult(
                Carrier.ModuleIndex,
                "format 为数字且含 modules 数组",
                name = "在线仓库清单",
                sourceIds = ids,
                score = 90,
                entries = modules.length(),
            )
        }

        // @J05 在线仓库配置。
        val items = map.opt("items")
        if (items is JSONArray && !map.has("sites") && !map.has("plugins") && !map.has("modules")) {
            val looksRepo = items.length() > 0 && (0 until items.length()).all { index ->
                val row = objOrNull(items.opt(index))
                row != null && row.has("name") && row.has("url")
            }
            if (looksRepo) {
                return DetectResult(
                    Carrier.ModuleRepositories,
                    "items 每项含 name + url（在线仓库配置）",
                    name = "在线仓库配置",
                    entries = items.length(),
                    score = 60,
                )
            }
        }

        // @J06 单条模块清单：能认出来，但不是可导入载体（缺 main.js，导入端必须提示）。
        if (map.has("id") && !map.isNull("id") &&
            (map.has("hosts") || map.has("runtime") || map.has("capabilities"))
        ) {
            return DetectResult(
                Carrier.ManifestOnly,
                "模块清单：需要与 main.js 一起打包成 zip 才能导入",
                name = strOr(map, "name", strOr(map, "id", "")),
                score = 30,
            )
        }

        // @J07 单条规则：{name,url,rule}，rule 可为对象或字符串。
        if (map.has("rule") && (map.has("url") || map.has("urls"))) {
            val rule = map.opt("rule")
            val ruleObj = objOrNull(rule)
            if (ruleObj != null && xbpqScore(ruleObj) > 0) {
                return DetectResult(
                    Carrier.XbpqRule,
                    "含 rule 对象且命中 XBPQ 特征键",
                    name = strOr(map, "name", fileName),
                    sourceIds = idIfPresent(map, "url").map { xbpqIdOf(it) },
                    score = 95,
                )
            }
            if (rule is String && xbpqScore(parseJsonLoose(rule)) > 0) {
                return DetectResult(
                    Carrier.XbpqRule,
                    "含 rule 字符串且解析出 XBPQ 特征键",
                    name = strOr(map, "name", fileName),
                    score = 95,
                )
            }
        }

        // @J08 根对象直接带 XBPQ 特征键（≥2 分）。
        val directScore = xbpqScore(map)
        if (directScore >= 2) {
            return DetectResult(
                Carrier.XbpqRule,
                "根对象直接命中 XBPQ 特征键（score=$directScore）",
                name = strOr(map, "name", fileName),
                sourceIds = idIfPresent(map, "url").map { xbpqIdOf(it) },
                score = 80,
            )
        }

        // @J09 TVBox 配置：sites 元素带 api/key/type，或含 lives/spider/parses/pingtai。
        if (looksTvbox(map)) {
            val sites = map.opt("sites") as? JSONArray
            return DetectResult(
                Carrier.Tvbox,
                "TVBox 配置：sites/lives/spider/parses/pingtai",
                name = strOr(map, "name", "TVBox 配置"),
                score = 90,
                entries = sites?.length() ?: 0,
            )
        }

        // @J10 订阅容器 / 映射写法。
        val rows = subscriptionRowsOfMap(map)
        if (rows.isNotEmpty() && allowSubscriptionMap(map)) {
            subscriptionResult(rows, "订阅容器形态")?.let { return it }
        }

        // @J11 format 对但缺 sites。
        if (map.optString("format") == "duanju-custom-sources") {
            return DetectResult(Carrier.Unknown, "format 对但缺 sites")
        }
        // @J12 兜底。
        return DetectResult(Carrier.Unknown, "JSON 结构不属于任何已知格式")
    }

    /**
     * 订阅判定：**没有一条带地址就不算订阅**（早先只看行数，会把 Legado 书源、
     * 纯清单对象都吞成 js 订阅）。返回 null 表示"不是订阅"，由调用方继续往下判。
     */
    private fun subscriptionResult(rows: List<JSONObject>, reason: String): DetectResult? {
        val urls = rows.map { subscriptionUrlOf(it) }.filter { it.isNotEmpty() }
        if (urls.isEmpty()) return null
        val hasPy = urls.any { extOf(it) == "py" }
        val hasJs = urls.any { extOf(it) == "js" }
        val firstName = rows.firstOrNull()?.let { subscriptionNameOf(it) } ?: ""
        if (hasPy && !hasJs) {
            return DetectResult(
                Carrier.PySubscription,
                "$reason，条目指向 .py",
                name = firstName,
                entries = urls.size,
                score = 85,
            )
        }
        if (hasJs) {
            return DetectResult(
                Carrier.JsSubscription,
                "$reason，条目指向 .js",
                name = firstName,
                entries = urls.size,
                score = 85,
            )
        }
        // 条目没有扩展名：默认按 JS 订阅处理（脚本体再逐个洗一遍判定）。
        return DetectResult(
            Carrier.JsSubscription,
            "$reason，条目类型待拉取后确定",
            name = firstName,
            entries = urls.size,
            score = 70,
        )
    }

    private fun xbpqScore(node: Any?): Int {
        val map = objOrNull(node) ?: return 0
        val keys = map.keys().asSequence().toSet()
        if (keys.any { it in XBPQ_VETO_KEYS }) return 0
        var score = 0
        for (key in keys) {
            if (key in XBPQ_STRONG_KEYS) score += 2
            if (key in XBPQ_WEAK_KEYS) score += 1
        }
        return score
    }

    /** 与 guoappxp `customMaccmsID` 同算法，只换前缀：`sha256(lower(trimSlash(base)))[0..8]`。 */
    fun xbpqIdOf(base: String): String {
        val normalized = base.trim().trimEnd('/').lowercase()
        val digest = MessageDigest.getInstance("SHA-256").digest(normalized.toByteArray(Charsets.UTF_8))
        val hex = digest.take(8).joinToString("") { (it.toInt() and 0xFF).toString(16).padStart(2, '0') }
        return "xbpq:$hex"
    }

    private fun xbpqIdsOf(sites: JSONArray): List<String> {
        val ids = ArrayList<String>(sites.length())
        for (index in 0 until sites.length()) {
            val row = objOrNull(sites.opt(index)) ?: continue
            val url = jsonText(row.opt("url") ?: row.opt("base"))
            if (url.isNotEmpty()) ids.add(xbpqIdOf(url))
        }
        return ids
    }

    /** 采集接口形态（苹果 CMS）：`/api.php` 或 `/provide/vod`。空 rule 时必须命中才值得落库。 */
    fun isCollectEndpoint(base: String): Boolean {
        val lower = base.lowercase()
        return lower.contains("/api.php") || lower.contains("/provide/vod")
    }

    /**
     * 从规则文本里抓站点根（`主页url` / `首页url` / `分类url` … 取第一个像 URL 的）。
     * 与 `desktop/rust/src/compat/detect.rs::rule_site_base` 同语义。
     */
    fun ruleSiteBase(rule: String): String {
        val parsed = runCatching { org.json.JSONTokener(rule.trim()).nextValue() }.getOrNull() ?: return ""
        val objects = ArrayList<JSONObject>()
        when (parsed) {
            is JSONObject -> objects.add(parsed)
            is JSONArray -> for (i in 0 until parsed.length()) (parsed.opt(i) as? JSONObject)?.let { objects.add(it) }
        }
        val keys = listOf("主页url", "首页url", "请求", "分类url", "分类Url", "搜索url", "base", "baseUrl")
        for (key in keys) {
            for (obj in objects) {
                val raw = if (obj.has(key) && !obj.isNull(key)) obj.get(key) as? String ?: continue else continue
                val trimmed = raw.trim()
                if (trimmed.startsWith("http://") || trimmed.startsWith("https://")) {
                    val clean = trimmed.substringBefore('{').trimEnd('/')
                    if (clean.isNotEmpty()) return clean
                }
            }
        }
        return ""
    }


    // ---------------------------------------------------------------- 代码分支

    private fun classifyCode(text: String, fileName: String): DetectResult? {
        val lower = text.lowercase()
        val looksPy = lower.contains("class spider") ||
            (lower.contains("def categorycontent(") && lower.contains("def detailcontent("))
        if (looksPy) {
            // @C01
            return DetectResult(
                Carrier.PyScript,
                "含 class Spider / categoryContent + detailContent",
                name = fileName,
                score = 88,
            )
        }
        val hasSpider = lower.contains("var spider") ||
            SPIDER_ASSIGN.containsMatchIn(text) ||
            lower.contains("spider.home") ||
            lower.contains("spider.category")
        val hasMeta = META_LITERAL.containsMatchIn(text)
        if (hasSpider && hasMeta) {
            // @C02
            return DetectResult(
                Carrier.JsScript,
                "含 spider 定义与 meta 字面量",
                name = jsMetaName(text),
                score = 88,
            )
        }
        if (lower.contains("module.exports") || (lower.contains("exports.") && lower.contains("host."))) {
            // @C03
            return DetectResult(
                Carrier.ModuleScript,
                "含 module.exports（模块入口脚本，需与 manifest.json 一起打包）",
                name = fileName,
            )
        }
        if (hasSpider) {
            // @C04
            return DetectResult(
                Carrier.JsScript,
                "含 spider 定义（缺 meta，导入时补文件名兜底）",
                name = fileName,
            )
        }
        return null
    }

    private fun classifyPlainLines(text: String): DetectResult {
        val lines = text.split('\n')
            .map { it.trim() }
            .filter { it.isNotEmpty() && !it.startsWith("#") && !it.startsWith("//") }
        if (lines.isEmpty()) {
            // @P01
            return DetectResult(Carrier.Unknown, "没有有效行")
        }
        var named = 0
        var bare = 0
        for (line in lines) {
            if (looksLikeSiteAddress(line)) {
                bare++
                continue
            }
            val parts = line.split(LINE_SPLIT)
            if (parts.size >= 2 && looksLikeSiteAddress(parts.last())) named++
        }
        if (named > 0) {
            // @P02
            return DetectResult(
                Carrier.XbpqList,
                "文本清单：$named 行「名称,网址」",
                entries = named + bare,
                score = 50,
            )
        }
        if (bare > 0) {
            // @P03
            val anyScript = lines.any { extOf(it) == "js" || extOf(it) == "py" }
            return DetectResult(
                if (anyScript) Carrier.UrlList else Carrier.XbpqList,
                "文本清单：$bare 行地址",
                entries = bare,
                score = 40,
            )
        }
        // @P04
        return DetectResult(Carrier.Unknown, "文本里没有可识别的地址")
    }

    // ---------------------------------------------------------------- 工具

    private val LINE_SPLIT = Regex("""[,，\s]""")
    private val SPIDER_ASSIGN = Regex("""\bspider\s*=\s*\{""")
    private val META_LITERAL = Regex("""\bvar\s+meta\b|\bmeta\s*=\s*\{""")
    private val META_NAME = Regex("""\bname\s*:\s*["']([^"']+)["']""")

    private fun stripBom(text: String): String =
        if (text.startsWith("\uFEFF")) text.substring(1) else text

    private fun looksLikeSiteAddress(candidate: String): Boolean {
        val value = candidate.trim()
        if (value.isEmpty() || value.contains(' ') || value.contains('\t')) return false
        return value.startsWith("http://") || value.startsWith("https://") || value.startsWith("www.")
    }

    private fun extOf(url: String): String {
        val clean = url.split('#').first().split('?').first()
        val dot = clean.lastIndexOf('.')
        if (dot < 0) return ""
        return clean.substring(dot + 1).lowercase().replace("\"", "").replace("\\", "")
    }

    private fun subscriptionUrlOf(row: JSONObject): String {
        for (key in SUBSCRIPTION_URL_KEYS) {
            val value = row.opt(key)
            if (value is String && value.trim().isNotEmpty()) return value.trim()
        }
        return ""
    }

    private fun subscriptionNameOf(row: JSONObject): String {
        for (key in SUBSCRIPTION_NAME_KEYS) {
            val value = row.opt(key)
            if (value is String && value.trim().isNotEmpty()) return value.trim()
        }
        return ""
    }

    /**
     * Legado 书源：单条对象或数组元素里出现这些键，一律归小说模块。
     *
     * 这条规则是移植时补的：书源数组的元素本身就是对象，早先会被
     * `subscriptionRowsOf*` 收成「订阅行」，再被兜底判成 js 订阅。
     */
    private fun looksLegado(node: Any?): Boolean {
        if (node is JSONArray) {
            for (index in 0 until node.length()) {
                if (isLegadoRow(objOrNull(node.opt(index)))) return true
            }
            return false
        }
        return isLegadoRow(objOrNull(node))
    }

    private fun isLegadoRow(row: JSONObject?): Boolean =
        row != null && (row.has("bookSourceUrl") || row.has("ruleSearch"))

    /**
     * iDuanJu 插件包的真实形态：JSON 文本 `{manifest:{…},files:{…}}`，
     * 或裸清单（`schema` 以 `idj` 开头）+ 入口脚本。
     *
     * 注意：zip 里带 `idj` 字段的清单走 `detectBytes` 的 `@Z02`，
     * 两条路都是 `idjPlugin`，但入口不同，别合并。
     */
    private fun looksIdjPluginJson(map: JSONObject): Boolean {
        if (objOrNull(map.opt("manifest")) != null && objOrNull(map.opt("files")) != null) return true
        val schema = map.opt("schema")
        return schema is String && schema.lowercase().startsWith("idj")
    }

    /**
     * TVBox 配置：`sites` 元素带 api/key/type，或直接有 lives/spider/parses/pingtai。
     *
     * 与 `xbpqBatch` 的区分点：小果合集必有 `format: "duanju-custom-sources"`，
     * 而 TVBox 的 sites 元素是 `api`/`key`/`type`，不是 `rule`。
     */
    private fun looksTvbox(map: JSONObject): Boolean {
        if (map.optString("format") == "duanju-custom-sources") return false
        val sites = map.opt("sites") as? JSONArray
        if (sites != null) {
            for (index in 0 until sites.length()) {
                val row = objOrNull(sites.opt(index)) ?: continue
                if (row.has("api") || row.has("key") || row.has("type")) return true
            }
        }
        return listOf("lives", "spider", "parses", "pingtai").any { map.has(it) }
    }

    /**
     * 映射写法订阅的保护：根对象像「已知格式」时不许被当成 {源名: 地址} 映射。
     *
     * 真实踩过的坑：`{"主页url":"https://a/"}` 只有一个站点地址值的对象，
     * 早先会被误判成映射订阅，导致残缺的 XBPQ 规则被当成 js 订阅装进去。
     */
    private fun allowSubscriptionMap(map: JSONObject): Boolean {
        val keys = map.keys().asSequence().toSet()
        if (keys.any { it in XBPQ_VETO_KEYS }) return false
        val hasContainer = keys.any { it in SUBSCRIPTION_CONTAINER_KEYS }
        if (keys.any { it in XBPQ_STRONG_KEYS || it in XBPQ_WEAK_KEYS } && !hasContainer) return false
        val known = setOf(
            "id", "name", "version", "api", "runtime", "hosts", "capabilities", "format", "modules",
            "items", "plugins", "cms", "sites", "type", "manifest", "files", "schema", "lives",
            "spider", "parses", "pingtai",
        )
        if (keys.any { it in known } && !hasContainer) return false
        return true
    }

    private fun subscriptionRowsOfArray(items: JSONArray): List<JSONObject> {
        val rows = ArrayList<JSONObject>(items.length())
        for (index in 0 until items.length()) {
            val value = items.opt(index)
            val row = objOrNull(value)
            if (row != null) {
                rows.add(row)
            } else if (value is String && looksLikeSiteAddress(value)) {
                rows.add(JSONObject().put("url", value))
            }
        }
        return rows
    }

    private fun subscriptionRowsOfMap(root: JSONObject): List<JSONObject> {
        for (key in SUBSCRIPTION_CONTAINER_KEYS) {
            val list = root.opt(key) as? JSONArray ?: continue
            if (list.length() == 0) continue
            var usable = 0
            for (index in 0 until list.length()) {
                val row = objOrNull(list.opt(index)) ?: continue
                if (subscriptionUrlOf(row).isNotEmpty()) usable++
            }
            if (usable > 0) return subscriptionRowsOfArray(list)
        }
        if (subscriptionUrlOf(root).isNotEmpty()) return listOf(root)
        // 映射写法：{"源名": "https://…"}
        val mapped = ArrayList<JSONObject>()
        val keys = root.keys()
        while (keys.hasNext()) {
            val key = keys.next()
            val value = root.opt(key)
            if (value is String && looksLikeSiteAddress(value)) {
                mapped.add(JSONObject().put("name", key).put("url", value))
            }
        }
        return mapped
    }

    /** 宽松解析：先严格解，失败再修反斜杠路径重解（Windows 路径形态的规则全靠它）。 */
    private fun parseJsonLoose(text: String): Any? {
        strictParse(text)?.let { return it }
        val repaired = repairBackslashPaths(text)
        if (repaired == text) return null
        return strictParse(repaired)
    }

    /** org.json 的 `JSONObject` 本身宽松；这里仍按 Dart 的顺序先试对象再试数组。 */
    private fun strictParse(text: String): Any? {
        val trimmed = text.trim()
        return try {
            when {
                trimmed.startsWith("{") -> JSONObject(trimmed)
                trimmed.startsWith("[") -> JSONArray(trimmed)
                else -> null
            }
        } catch (_: Exception) {
            null
        }
    }

    private fun repairBackslashPaths(text: String): String {
        val out = StringBuilder(text.length + 16)
        var inString = false
        var escaped = false
        for (ch in text) {
            if (!inString) {
                if (ch == '"') inString = true
                out.append(ch)
                continue
            }
            if (escaped) {
                escaped = false
                // 上一个字符是反斜杠：判断这个是不是合法转义。
                if (ch == '"' || ch == '\\' || ch == '/' || ch == 'b' || ch == 'f' ||
                    ch == 'n' || ch == 'r' || ch == 't' || ch == 'u'
                ) {
                    out.append(ch)
                } else {
                    out.append('\\').append(ch)
                }
                continue
            }
            if (ch == '\\') {
                escaped = true
                out.append(ch)
                continue
            }
            if (ch == '"') inString = false
            out.append(ch)
        }
        return out.toString()
    }

    private fun jsMetaName(text: String): String =
        META_NAME.find(text)?.groupValues?.getOrNull(1) ?: ""

    private fun objOrNull(value: Any?): JSONObject? = value as? JSONObject

    /** 按 Dart `'${value}'` 的语义把 JSON 值转成字符串。 */
    private fun jsonText(value: Any?): String = when (value) {
        null, JSONObject.NULL -> ""
        is String -> value
        is Number, is Boolean -> value.toString()
        else -> value.toString()
    }

    private fun strOr(map: JSONObject, key: String, fallback: String): String {
        val value = map.opt(key)
        return if (value == null || value == JSONObject.NULL) fallback else jsonText(value)
    }

    private fun idIfPresent(map: JSONObject, key: String): List<String> {
        val value = map.opt(key)
        return if (value == null || value == JSONObject.NULL) emptyList() else listOf(jsonText(value))
    }
}
