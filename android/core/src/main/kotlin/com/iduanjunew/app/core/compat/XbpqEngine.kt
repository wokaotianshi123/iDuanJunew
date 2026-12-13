package com.iduanjunew.app.core.compat

import java.net.URI
import org.jsoup.Jsoup
import org.jsoup.nodes.Document
import org.jsoup.nodes.Element
import org.json.JSONArray
import org.json.JSONObject
import org.json.JSONTokener

/** XBPQ 规则引擎入口：宿主持有一份，不依赖 Python（nopython 包里的 XBPQ 源照样能跑）。 */
interface XbpqRunner {
    val available: Boolean
    fun run(rule: String, name: String, payload: JSONObject): Any?
}

/**
 * XBPQ 规则引擎（Android）：`host.compat.xbpq` 的动作层。
 *
 * 与桌面 Go 侧车 `provider_xbpq.go` 的动作层对齐（`xbpqCategories` / `xbpqCatalog` /
 * `xbpqSearch` / `xbpqDetail` / `xbpqEpisodes` / `xbpqResolve*`）。规则解释全部在
 * [XbpqRule] + [XbpqCut] 里，本类只做「抓页面 → 抽条目 → 组动作结果」。
 *
 * 三处刻意的端上简化（不影响规则命中率，只影响取流兜底的深度）：
 * 1. 不做多线路并发预解析 —— JS 适配器一次只要一条 stream，多线路留给播放器自己切；
 * 2. macplus 加密串的云端解析（`/static/player/<from>.js`）不移植，降级为页面内直链嗅探；
 * 3. `p.`/`c1.` 密文目录名解码不移植，直链原样交给播放器。
 */
class XbpqEngine(
    private val fetch: (spec: String, referer: String, headers: Map<String, String>) -> String,
) : XbpqRunner {

    override val available: Boolean get() = true

    override fun run(ruleText: String, name: String, payload: JSONObject): Any? {
        val rule = XbpqRule.parse(ruleText) ?: throw PluginError("E_XBPQ", "XBPQ 规则无法解析")
        val sourceName = name.ifBlank { "兼容源" }
        val action = payload.optString("action")
        return when (action) {
            "categories" -> categories(rule)
            "catalog" -> {
                val query = payload.optString("query").trim()
                if (query.isNotEmpty()) {
                    search(rule, sourceName, query)
                } else {
                    catalog(rule, sourceName, payload.optInt("page", 1), payload.optString("category"))
                }
            }
            "detail" -> detail(rule, sourceName, payload.optJSONObject("drama") ?: JSONObject())
            "resolve", "fallback", "selectRoute" -> resolve(rule, sourceName, payload)
            else -> throw PluginError("E_XBPQ", "不支持的动作：$action")
        }
    }

    // ---------------------------------------------------------------- 动作：分类

    private fun categories(rule: XbpqRule): JSONObject {
        val rows = JSONArray()
        for ((id, name) in ruleCategories(rule)) {
            rows.put(JSONObject().put("id", id).put("name", name))
        }
        return JSONObject().put("class", rows).put("categories", rows)
    }

    /** `分类` 字段：`name$id#name$id`（含 `主分类--子分类$id` 变体）。 */
    private fun ruleCategories(rule: XbpqRule): List<Pair<String, String>> {
        val raw = rule.field("分类")
        if (raw.isEmpty()) return emptyList()
        val out = ArrayList<Pair<String, String>>()
        val seen = HashSet<String>()
        val subs = ArrayList<Triple<String, String, String>>()
        fun add(id: String, name: String) {
            if (id.isEmpty() || name.isEmpty() || !seen.add(id)) return
            out.add(id to name)
        }
        for (line0 in raw.split("||")) {
            val line = line0.trim()
            if (line.isEmpty() || line == "空") continue
            for (entry in line.split("#")) {
                val dollar = entry.indexOf('$')
                if (dollar < 0) continue
                val name = XbpqCut.cleanText(entry.substring(0, dollar))
                val id = entry.substring(dollar + 1).trim()
                val dash = name.indexOf("--")
                if (dash >= 0) {
                    val main = name.substring(0, dash)
                    val subName = name.substring(dash + 2)
                    if (CATEGORY_ID.matches(main)) {
                        if (subName.isNotEmpty()) subs.add(Triple(main, id, subName))
                        continue
                    }
                }
                if (CATEGORY_ID.matches(id) && name.isNotEmpty()) add(id, name)
            }
        }
        // 子分类挂到主分类之后（子 ID 独立成项，名称带主分类前缀的语义由规则自己保证）
        for (sub in subs) {
            if (!seen.add(sub.second)) continue
            out.add(sub.second to sub.third)
        }
        return out
    }

    // ---------------------------------------------------------------- 动作：目录 / 搜索

    private fun catalog(rule: XbpqRule, name: String, page: Int, category: String): JSONObject {
        val base = base(rule, name)
        val pageNo = if (page <= 0) 1 else page
        var categoryId = category.trim()
        CATEGORY_PAGE.find(categoryId.removePrefix("/"))?.let { categoryId = it.groupValues[1] }
        if (categoryId.isEmpty()) categoryId = ruleCategories(rule).firstOrNull()?.first ?: ""
        val pageUrl = categoryUrl(rule, base, categoryId, pageNo)
        if (pageUrl.isEmpty()) throw PluginError("E_XBPQ", "规则缺少分类url")
        val prefix = if (categoryId.isNotEmpty()) "列表" else ""
        val items = extractItems(rule, base, pageUrl, prefix)
        if (items.isEmpty()) {
            throw PluginError("E_XBPQ", "规则未抽取到列表条目（${mismatchHint(rule, prefix)}）")
        }
        val dramas = itemsToCatalog(items, pageUrl, rule, prefix)
        if (dramas.isEmpty()) throw PluginError("E_XBPQ", "规则抽取的条目缺少标题或链接")
        return JSONObject().put("items", JSONArray(dramas)).put("hasMore", dramas.size >= PAGE_FULL)
    }

    private fun categoryUrl(rule: XbpqRule, base: String, categoryId: String, page: Int): String {
        var template = rule.field("分类url", "分类Url")
        if (template.isEmpty()) return ""
        val values = mapOf(
            "cateId" to categoryId,
            "catePg" to page.toString(),
            "handurl" to "$base/",
            "limit" to "20",
            "area" to "", "class" to "", "lang" to "", "year" to "", "letter" to "", "by" to "",
        )
        val hash = template.indexOf('#')
        if (hash >= 0 && template.contains("二级")) template = template.substring(0, hash)
        return XbpqRule.cleanEmptySegments(XbpqRule.renderUrl(template, base, values))
    }

    private fun search(rule: XbpqRule, name: String, query: String): JSONObject {
        val base = base(rule, name)
        val template = rule.field("搜索url", "搜索Url")
        if (template.isEmpty()) throw PluginError("E_XBPQ", "规则缺少搜索url")
        val encoded = java.net.URLEncoder.encode(query, "UTF-8")
        val pathEscaped = encoded.replace("+", "%20")
        val candidates = listOf(template.replace("{wd}", encoded), template.replace("{wd}", pathEscaped))
        var lastError: PluginError? = null
        for (candidate in candidates) {
            val spec = splitSpec(candidate)
            if (spec.address.isEmpty()) continue
            if (spec.address.contains("{wd}")) continue
            val pageUrl = XbpqRule.renderUrl(spec.address, base, mapOf("wd" to encoded))
            if (pageUrl.isEmpty()) continue
            val body = if (spec.method.isNotEmpty() && spec.body.contains("{wd}")) {
                spec.body.replace("{wd}", query)
            } else {
                spec.body
            }
            // `{wd}` 留在 query 里时 renderUrl 已替换；POST 体里的 `{wd}` 用原文。
            val items = runCatching { extractItems(rule, base, composeSpec(pageUrl, spec.method, body), "搜索") }
                .getOrElse { throw (it as? PluginError ?: PluginError("E_XBPQ", it.message ?: "搜索失败")) }
            if (items.isEmpty()) {
                lastError = PluginError("E_XBPQ", "搜索页未抽取到结果（${mismatchHint(rule, "搜索")}）")
                continue
            }
            val dramas = itemsToCatalog(items, pageUrl, rule, "搜索")
            if (dramas.isEmpty()) {
                lastError = PluginError("E_XBPQ", "搜索结果的条目缺少标题或链接")
                continue
            }
            return JSONObject().put("items", JSONArray(dramas)).put("hasMore", dramas.size >= PAGE_FULL)
        }
        throw lastError ?: PluginError("E_XBPQ", "搜索规则不可用")
    }

    private fun itemsToCatalog(items: List<Item>, pageUrl: String, rule: XbpqRule, prefix: String): List<JSONObject> {
        val titlePattern = rule.field(prefix + "标题", "标题")
        val linkPattern = rule.field(prefix + "链接", "链接")
        val picturePattern = rule.field(prefix + "图片", "图片", "主图", "封面图")
        val remarkPattern = rule.field("副标题", prefix + "副标题", "备注")
        val numeric = rule.field("详情url", "详情页url").isNotEmpty()
        val out = ArrayList<JSONObject>(items.size)
        for (item in items) {
            val title = XbpqCut.cleanText(itemField(item, titlePattern))
            val link = joinLink(pageUrl, itemField(item, linkPattern))
            if (title.isEmpty() || link.isEmpty() || !link.startsWith("http")) continue
            val id = idFromLink(link, numeric)
            val remark = XbpqCut.cleanText(itemField(item, remarkPattern))
            val cover = joinLink(pageUrl, itemField(item, picturePattern))
            out.add(
                JSONObject()
                    .put("id", id)
                    .put("sourceId", id)
                    .put("title", title)
                    .put("cover", cover)
                    .put("remark", remark),
            )
        }
        return out
    }

    // ---------------------------------------------------------------- 动作：详情

    private fun detail(rule: XbpqRule, name: String, drama: JSONObject): JSONObject {
        val base = base(rule, name)
        val sourceId = drama.optString("sourceId").ifEmpty { drama.optString("id") }
        var pageUrl = linkFromId(sourceId)
        if (pageUrl.isEmpty()) {
            pageUrl = XbpqRule.renderUrl(rule.field("详情url", "详情页url"), base, mapOf("id" to sourceId))
        }
        if (pageUrl.isEmpty()) pageUrl = detailCandidate(base, sourceId)
        if (pageUrl.isEmpty()) throw PluginError("E_XBPQ", "无法定位详情页地址")
        val body = fetch(pageUrl, "$base/", fetchHeaders(rule))
        if (body.isBlank()) throw PluginError("E_XBPQ", "详情页返回空内容")
        val document = Jsoup.parse(body)
        val item = Item(body, null, document)
        fun pick(vararg patterns: String): String {
            for (pattern in patterns) {
                if (pattern.isEmpty()) continue
                val value = itemField(item, pattern)
                if (value.isNotEmpty()) return XbpqCut.cleanText(value)
            }
            return ""
        }

        // 详情标题优先用规则 `影片名称`（`标题` 字段是列表层语义，这里不借用）。
        var title = pick(rule.field("影片名称"), rule.field("name"))
        if (title.isEmpty()) title = pick("p:h1", "p:.title h1", "p:h2")
        if (title.isEmpty()) title = XbpqCut.cleanText(firstHeading(document))
        if (title.isEmpty()) title = drama.optString("title")

        val intro = pick(rule.field("简介")).ifEmpty { detailIntro(document) }
        var cover = joinLink(pageUrl, itemField(item, rule.field("封面", "图片")))
        if (cover.isEmpty()) cover = detailCover(document, pageUrl)
        val category = pick(rule.field("类型")).ifEmpty { detailCategory(document) }
        val remark = pick(rule.field("状态", "影片状态"))
        val out = JSONObject()
            .put("id", sourceId)
            .put("sourceId", sourceId)
            .put("title", title)
            .put("cover", cover)
            .put("desc", intro)
            .put("intro", intro)
            .put("category", category)
            .put("remark", remark)

        val episodes = episodes(body, pageUrl, rule)
        if (episodes.isEmpty()) throw PluginError("E_XBPQ", "规则未解析到分集")
        val chapters = JSONArray()
        var number = 0
        for (episode in episodes) {
            val link = joinLink(pageUrl, episode.url)
            if (link.isEmpty()) continue
            number++
            chapters.put(
                JSONObject()
                    .put("title", episode.title.ifEmpty { "第${number}集" })
                    .put("name", episode.title.ifEmpty { "第${number}集" })
                    .put("url", link)
                    .put("pageUrl", link)
                    .put("referer", "$base/")
                    .put("number", number),
            )
        }
        if (chapters.length() == 0) throw PluginError("E_XBPQ", "规则未解析到可播放分集")
        out.put("episodeCount", chapters.length())
        return JSONObject().put("drama", out).put("chapters", chapters)
    }

    // ---------------------------------------------------------------- 动作：取流

    private fun resolve(rule: XbpqRule, name: String, payload: JSONObject): JSONObject {
        val base = base(rule, name)
        val chapter = payload.optJSONObject("chapter") ?: JSONObject()
        val address = chapter.optString("url").trim()
        val pageUrl = chapter.optString("pageUrl").trim().ifEmpty { address }
        var referer = chapter.optString("referer").trim().ifEmpty { "$base/" }
        referer = XbpqRule.playReferer(rule, referer)
        val headers = fetchHeaders(rule)
        // 分集本身就是直链（不少接口型规则直接给 m3u8/mp4）：不再抓页面。
        if (isHttpUrl(address) && looksLikeMedia(address)) return stream(address, referer, headers)
        if (pageUrl.isEmpty()) throw PluginError("E_XBPQ", "分集没有播放页地址")
        val playHeaders = LinkedHashMap(headers).apply { putAll(rule.playHeaderSet()) }
        val resolved = resolveOne(rule, pageUrl, referer, playHeaders)
            ?: throw PluginError("E_XBPQ", "${chapter.optString("title", name)}未解析到播放地址")
        return stream(resolved.second, resolved.first, playHeaders)
    }

    /** 单个播放页取直链，返回 `(交给播放器的 Referer, 直链)`。 */
    private fun resolveOne(
        rule: XbpqRule,
        pageUrl: String,
        referer: String,
        headers: Map<String, String>,
    ): Pair<String, String>? {
        val body = fetch(pageUrl, referer, headers)
        // 交给播放器的 Referer：规则指定优先，否则用播放页地址（CDN 只认有 Referer 的站）。
        val mediaReferer = XbpqRule.playReferer(rule, pageUrl)
        val jump = rule.field("跳转播放链接")
        if (jump.isNotEmpty()) {
            for (candidate0 in jumpCandidates(body, jump)) {
                val candidate = normalizePlaybackUrl(joinLink(pageUrl, candidate0))
                if (isHttpUrl(candidate) && looksLikeMedia(candidate)) return mediaReferer to candidate
                if (candidate.startsWith("http") && !looksLikeMedia(candidate)) {
                    // 跳转到二级播放页：再取一次
                    val second = runCatching { fetch(candidate, pageUrl, headers) }.getOrNull() ?: continue
                    val direct = normalizePlaybackUrl(jumpValue(second, jump))
                    if (isHttpUrl(direct)) return candidate to direct
                }
            }
        }
        val player = playerUrl(body)
        if (player.isNotEmpty()) {
            val normalized = normalizePlaybackUrl(player)
            if (isHttpUrl(normalized)) return mediaReferer to normalized
        }
        return null
    }

    private fun jumpValue(body: String, jump: String): String {
        val value = XbpqCut.cutOnce(body, jump)
        if (value.isEmpty()) return ""
        val newline = value.indexOfFirst { it == '\r' || it == '\n' }
        return (if (newline >= 0) value.substring(0, newline) else value).trim()
    }

    private fun jumpCandidates(body: String, jump: String): List<String> {
        val out = ArrayList<String>()
        val primary = jumpValue(body, jump)
        if (primary.isNotEmpty()) out.add(primary)
        for (part in XbpqCut.splitUnescaped(jump, "||")) {
            val steps = XbpqCut.parseSteps(part)
            if (steps.isEmpty()) continue
            val scanned = XbpqCut.scanStep(body, steps[0])
            val segment = scanned.first
            if (scanned.third && segment.isNotEmpty() && !segment.contains('\n') && !segment.contains(' ')) {
                out.add(segment)
            }
        }
        return out.filter { it.isNotEmpty() }.distinct()
    }

    /** 播放页直链：`player_data` / `player_aaaa` → 常见 `$.url` / m3u8 正则 → iframe base64。 */
    private fun playerUrl(body: String): String {
        PLAYER_BLOB.find(body)?.let { match ->
            val blob = match.groupValues[1].replace("\\/", "/")
            val node = runCatching { JSONTokener(blob).nextValue() as? JSONObject }.getOrNull()
            val raw = node?.optString("url").orEmpty()
            if (raw.startsWith("http", true)) return raw
        }
        for (pattern in PLAYER_FALLBACKS) {
            val match = pattern.find(body) ?: continue
            val value = match.groupValues.getOrNull(1) ?: continue
            if (value.isNotEmpty()) return value.replace("\\/", "/")
        }
        IFRAME_BASE64.find(body)?.let { match -> decodeIframeUrl(match.groupValues[1])?.let { return it } }
        return ""
    }

    private fun decodeIframeUrl(raw: String): String? {
        val padded = raw + "=".repeat((4 - raw.length % 4) % 4)
        val decoded = runCatching { java.util.Base64.getDecoder().decode(padded) }.getOrNull() ?: return null
        for (candidate in String(decoded, Charsets.UTF_8).split(",")) {
            val text = candidate.trim()
            if (text.startsWith("http", true)) return text
        }
        return null
    }

    // ---------------------------------------------------------------- 列表抽取

    private class Item(val text: String, val node: Element? = null, val doc: Document? = null)

    private class Episode(val title: String, val url: String)

    private fun extractItems(rule: XbpqRule, base: String, pageUrl: String, prefix: String): List<Item> {
        var body = fetch(pageUrl, "$base/", fetchHeaders(rule))
        if (body.isBlank()) throw PluginError("E_XBPQ", "站点返回空页面")
        val arrayPattern = rule.field(prefix + "数组", "数组")
        // json 模式数组：二次截取先按路径缩小，数组按路径迭代元素。
        if (arrayPattern.startsWith("j:")) {
            val region = rule.field(prefix + "二次截取", "二次截取")
            if (region.startsWith("j:")) {
                val scoped = XbpqCut.jsonPathRaw(body, region)
                if (scoped.isNotEmpty()) body = scoped
            }
            val rows = XbpqCut.jsonArrayItems(body, arrayPattern).map { Item(it) }
            if (rows.isNotEmpty()) return rows
        }
        if (arrayPattern.isEmpty()) return jsonList(body)
        var document: Document = Jsoup.parse(body)
        if (arrayPattern.startsWith("p:") || arrayPattern.startsWith("jsoup:")) {
            return XbpqCut.selectorElements(document, arrayPattern).map { Item(it.outerHtml(), it, document) }
        }
        // 截掉 [列表] 之外的部分：二次截取先行
        val region = rule.field(prefix + "二次截取", "二次截取")
        if (region.isNotEmpty()) {
            val cut = XbpqCut.cutOnce(body, region)
            if (cut.isNotEmpty()) {
                body = cut
                document = Jsoup.parse(body)
            }
        }
        var items = XbpqCut.list(body, arrayPattern).map { Item(it, null, document) }
        if (items.isEmpty()) {
            // 通用兜底：主数组截不到时试通用容器，救回未覆盖的站点结构。
            for (fallback in FALLBACK_ARRAYS) {
                val extra = XbpqCut.list(body, fallback)
                if (extra.isNotEmpty()) {
                    items = extra.map { Item(it, null, document) }
                    break
                }
            }
        }
        if (items.isEmpty()) return jsonList(body)
        return items
    }

    /** 页面里嵌着 MacCMS 风格 JSON（`vod_name`/`vod_id`…）时兜底直接解析。 */
    private fun jsonList(body: String): List<Item> {
        val start = body.indexOf("[{")
        if (start < 0) return emptyList()
        val decoded = runCatching { JSONTokener(body.substring(start)).nextValue() }.getOrNull() ?: return emptyList()
        val rows: List<Any?> = when (decoded) {
            is JSONArray -> (0 until decoded.length()).map { decoded.opt(it) }
            is JSONObject -> {
                val keys = listOf("list", "data", "result", "rows")
                val found = keys.firstNotNullOfOrNull { decoded.optJSONArray(it) }
                if (found == null) emptyList() else (0 until found.length()).map { found.opt(it) }
            }
            else -> emptyList()
        }
        return rows.mapNotNull { it as? JSONObject }.map { Item(it.toString()) }
    }

    private fun itemField(item: Item, pattern: String): String {
        if (pattern.isEmpty() || item.text.isEmpty()) return ""
        if (pattern.startsWith("p:") || pattern.startsWith("jsoup:")) {
            val node = item.node
            if (node != null) return XbpqCut.selectorValueIn(node, item.doc, pattern)
            return XbpqCut.selectorFirstString(item.text, pattern)
        }
        // 形如 `"vod_name":"&&"` 的 JSON 字段截取
        if (pattern.contains('"') && item.text.contains('{') && isJsonObject(item.text)) {
            val value = jsonField(item.text, pattern)
            if (value.isNotEmpty()) return value
        }
        return XbpqCut.cutOnce(item.text, pattern)
    }

    private fun jsonField(itemJson: String, pattern: String): String {
        val node = runCatching { JSONTokener(itemJson).nextValue() as? JSONObject }.getOrNull() ?: return ""
        var key = XbpqCut.cutOnce(pattern, "\"&&\"")
        if (key.isEmpty()) {
            key = pattern.replace("\"", "").replace(":", "").replace("&&", "").replace("+", "").trim()
        }
        for (name in node.keys()) {
            if (name.trim().equals(key, true)) return XbpqRule.stringValue(node.opt(name))
        }
        return ""
    }

    private fun isJsonObject(text: String): Boolean =
        runCatching { JSONTokener(text).nextValue() is JSONObject }.getOrDefault(false)

    // ---------------------------------------------------------------- 分集

    /**
     * 播放串解析：`播放数组` → `$$$` 线路 → `#` 分集 → `标题$链接`。
     * 写了 `线路数组` 时按该 pattern 循环截取线路容器再拼 `$$$`；否则退回单次截取。
     * 返回「集数最多的那条线路」（与 API 链路同策略）。
     */
    private fun episodes(body: String, pageUrl: String, rule: XbpqRule): List<Episode> {
        val arrayPattern = rule.field("播放数组")
        if (arrayPattern.isEmpty()) return emptyList()
        var raw = ""
        val routeArray = rule.field("线路数组")
        if (routeArray.isNotEmpty()) {
            val segments = XbpqCut.list(body, routeArray)
            if (segments.isNotEmpty()) raw = segments.joinToString("$$$")
        }
        if (raw.isEmpty()) raw = XbpqCut.cutOnce(body, arrayPattern)
        if (raw.isEmpty()) return emptyList()
        raw = raw.replace("\r\n", "#").replace("\\/", "/")
        var listSplit = rule.field("播放列表")
        if (listSplit.isEmpty() || listSplit == "&&") listSplit = "#"
        val titlePattern = rule.field("播放标题")
        val linkPattern = rule.field("播放链接")

        fun parseItems(group: String, separator: String): List<Episode> {
            val entries = ArrayList<Episode>()
            for (rawItem in group.split(separator)) {
                val item = rawItem.trim()
                if (item.isEmpty()) continue
                var title = item
                var address = ""
                val dollar = item.indexOf('$')
                if (dollar >= 0) {
                    title = item.substring(0, dollar)
                    address = item.substring(dollar + 1)
                }
                if (titlePattern.isNotEmpty()) {
                    val cut = XbpqCut.cutOnce(item, titlePattern)
                    if (cut.isNotEmpty()) title = cut
                }
                if (linkPattern.isNotEmpty()) {
                    val cut = XbpqCut.cutOnce(item, linkPattern)
                    if (cut.isNotEmpty()) address = cut
                }
                if (address.startsWith("$")) continue
                address = normalizePlaybackUrl(address)
                title = XbpqCut.cleanText(title)
                if (title.isEmpty() && address.contains("://")) title = "第${entries.size + 1}集"
                if (title.isEmpty() || address.isEmpty()) continue
                entries.add(Episode(title, address))
            }
            return entries
        }

        var best: List<Episode> = emptyList()
        for (group0 in raw.split("$$$")) {
            val group = group0.trim()
            if (group.isEmpty()) continue
            var entries = parseItems(group, listSplit)
            // 分隔符自适应：模板给的唯一分隔符可能与该站容器不符 —— 典型是 <a> 连排却按 <li 切，
            // 整段会塌成 1 集。判据「只切出 ≤1 段、且段内 ≥2 个 href」，单集的电影页不会误触发。
            if (entries.size <= 1 && countOf(group, "href=") >= 2) {
                val alternate = parseItems(group, "<a")
                if (alternate.size > entries.size) entries = alternate
            }
            if (entries.size > best.size) best = entries
        }
        val out = ArrayList<Episode>(best.size)
        for (entry in best) {
            val link = entry.url
            if (link.isEmpty()) continue
            if (!link.contains("://") && !link.startsWith("/")) continue
            val resolved = if (link.startsWith("http")) link else absolute(pageUrl, link)
            if (resolved.isEmpty()) continue
            out.add(Episode(entry.title, resolved))
        }
        return out
    }

    // ---------------------------------------------------------------- URL / ID

    private fun base(rule: XbpqRule, name: String): String {
        val value = rule.homeUrl()
        if (value.isEmpty()) throw PluginError("E_XBPQ", "规则缺少主页url（$name）")
        return value
    }

    private fun fetchHeaders(rule: XbpqRule): Map<String, String> {
        val headers = LinkedHashMap(rule.headerSet())
        val agent = rule.userAgent()
        if (agent.isNotEmpty() && headers.keys.none { it.equals("User-Agent", true) }) {
            headers["User-Agent"] = agent
        }
        return headers
    }

    /** 处理「多线链接」风格的 `+` 拼接（字面量用引号包裹，其余段丢弃）。 */
    private fun joinLink(pageUrl: String, raw0: String): String {
        var raw = raw0.trim()
        if (raw.isEmpty() || raw.startsWith("$")) return ""
        if (raw.startsWith("href=", true)) raw = raw.substring("href=".length)
        if (raw.contains('+')) {
            raw = raw.split("+")
                .filter { it.length >= 2 && it.startsWith("\"") && it.endsWith("\"") }
                .joinToString("") { it.substring(1, it.length - 1) }
        }
        if (raw.isEmpty()) return ""
        return absolute(pageUrl, raw)
    }

    /** 从详情链接提取稳定 ID：规则给了 `详情url` 模板时提数字 ID，否则整个链接编码成 ID。 */
    private fun idFromLink(link: String, numeric: Boolean): String {
        if (numeric) {
            val id = numericIdFromLink(link)
            if (id.isNotEmpty()) return id
        }
        return "u" + java.net.URLEncoder.encode(link, "UTF-8")
    }

    /** 还原 SourceID 对应的详情页 URL（`u` 前缀是整条链接）。 */
    private fun linkFromId(id: String): String {
        if (!id.startsWith("u")) return ""
        val decoded = runCatching { java.net.URLDecoder.decode(id.substring(1), "UTF-8") }.getOrNull() ?: return ""
        return if (decoded.startsWith("http")) decoded else ""
    }

    private fun numericIdFromLink(link: String): String {
        val path = link.substringAfter("://", link).substringAfter('/', "").substringBefore('?').substringBefore('#')
        GLUED_ID.find(path)?.let { return it.groupValues[1] }
        val parts = path.trim('/').split('/')
        for (index in parts.indices.reversed()) {
            val candidate = parts[index].removeSuffix(".html")
            if (NUMERIC_ID.matches(candidate)) return candidate
            val dash = candidate.lastIndexOf('-')
            if (dash >= 0) {
                val tail = candidate.substring(dash + 1)
                if (NUMERIC_ID.matches(tail)) return tail
            }
        }
        for (pair in link.substringAfter('?', "").split("&")) {
            val key = pair.substringBefore('=')
            val value = pair.substringAfter('=', "")
            if (key == "id" && NUMERIC_ID.matches(value)) return value
        }
        return ""
    }

    private fun detailCandidate(base: String, sourceId: String): String {
        val id = numericIdFromLink(sourceId).ifEmpty { if (NUMERIC_ID.matches(sourceId)) sourceId else "" }
        if (id.isEmpty()) return ""
        return "$base/index.php/vod/detail/id/$id.html"
    }

    private class Spec(val address: String, val method: String, val body: String)

    /** 解析 `url;post;body` / `url;get` 形态。 */
    private fun splitSpec(raw0: String): Spec {
        val raw = raw0.trim()
        if (raw.isEmpty()) return Spec("", "", "")
        val parts = raw.split(";")
        val address = parts[0].trim()
        if (parts.size > 1 && parts[1].trim().equals("post", true)) {
            val body = if (parts.size > 2) parts.subList(2, parts.size).joinToString(";") else ""
            return Spec(address, "POST", body)
        }
        return Spec(address, "", "")
    }

    private fun composeSpec(address: String, method: String, body: String): String =
        if (method.isEmpty()) address else "$address;$method;$body"

    private fun absolute(baseUrl: String, reference: String): String {
        val ref = reference.trim()
        if (ref.isEmpty()) return ""
        if (ref.startsWith("//")) return "https:$ref"
        if (ref.startsWith("http://") || ref.startsWith("https://")) return ref
        val origin = if (baseUrl.endsWith("/")) baseUrl else "$baseUrl/"
        return runCatching { URI(origin).resolve(ref.replace(" ", "%20")).toString() }
            .getOrElse { origin + ref.removePrefix("/") }
    }

    private fun normalizePlaybackUrl(raw0: String): String {
        var raw = raw0.trim().replace("\\/", "/")
        raw = raw.trim(',', '\\', '。', '，', ';', '；').trim()
        return raw
    }

    private fun stream(url: String, referer: String, headers: Map<String, String>): JSONObject {
        val out = JSONObject()
        for ((key, value) in headers) out.put(key, value)
        if (referer.isNotEmpty()) out.put("Referer", referer)
        return JSONObject().put("url", url).put("headers", out).put("referer", referer)
    }

    private fun isHttpUrl(url: String): Boolean {
        val text = url.trim()
        if (!text.startsWith("http://", true) && !text.startsWith("https://", true)) return false
        return XbpqRule.authorityOf(text) != null
    }

    private fun looksLikeMedia(url: String): Boolean {
        val lower = url.lowercase()
        return lower.contains(".m3u8") || lower.contains(".mp4") || lower.contains(".flv")
    }

    private fun countOf(source: String, needle: String): Int {
        var count = 0
        var index = source.indexOf(needle)
        while (index >= 0) {
            count++
            index = source.indexOf(needle, index + needle.length)
        }
        return count
    }

    private fun mismatchHint(rule: XbpqRule, prefix: String): String {
        var pattern = rule.field(prefix + "数组", "数组").trim()
        if (pattern.isEmpty()) return "规则没有「${prefix}数组」字段"
        pattern = XbpqCut.cleanText(pattern)
        if (pattern.length > 80) pattern = pattern.substring(0, 80) + "…"
        return "数组「$pattern」没有匹配到站点结构"
    }

    // ---------------------------------------------------------------- 详情兜底

    private fun firstHeading(document: Document): String {
        for (tag in listOf("h1", "h2")) {
            val element = document.selectFirst(tag) ?: continue
            val text = element.text()
            if (text.length in 2..60) return text
        }
        return ""
    }

    private fun detailIntro(document: Document): String {
        val selectors = listOf(
            ".detail-content", ".stui-content__detail", ".module-info-intro-content", ".video-info",
        )
        for (selector in selectors) {
            val element = document.selectFirst(selector) ?: continue
            val text = XbpqCut.cleanText(element.text())
            if (text.isNotEmpty()) return text
        }
        val meta = document.selectFirst("meta[name=\"description\"]") ?: document.selectFirst("meta[property=\"og:description\"]")
        return XbpqCut.cleanText(meta?.attr("content") ?: "")
    }

    private fun detailCover(document: Document, pageUrl: String): String {
        for (selector in listOf("meta[property=\"og:image\"]", "meta[name=\"og:image\"]")) {
            val element = document.selectFirst(selector) ?: continue
            val value = element.attr("content").trim()
            if (value.isNotEmpty()) return absolute(pageUrl, value)
        }
        val image = document.selectFirst("img[data-original]") ?: document.selectFirst("img[data-src]")
            ?: document.selectFirst("img[src]")
        val value = image?.let {
            it.attr("data-original").ifEmpty { it.attr("data-src").ifEmpty { it.attr("src") } }
        }.orEmpty().trim()
        return if (value.isEmpty()) "" else absolute(pageUrl, value)
    }

    private fun detailCategory(document: Document): String {
        val element = document.selectFirst(".stui-content__detail .data") ?: document.selectFirst(".module-info-tag-link")
        return XbpqCut.cleanText(element?.text() ?: "")
    }

    private companion object {
        /** 分类 ID 既收纯数字也收路径片段（`tv`、`/fenlei/1`）。 */
        val CATEGORY_ID = Regex("^[A-Za-z0-9][A-Za-z0-9_/-]{0,79}$")

        /** `分类` 参数规范化：`/123.html` → `123`。 */
        val CATEGORY_PAGE = Regex("^(\\d{1,6})(?:\\.html)?$")

        /** 一页抽满这么多条就认为还有下一页（规则源普遍每页 20+，8 是安全下界）。 */
        const val PAGE_FULL = 8

        val FALLBACK_ARRAYS = listOf(
            "<li&&</li>", "<a &&</a>", "<article&&</article>", "class=\"item\"&&</div>", "class=\"card\"&&</div>",
        )

        val NUMERIC_ID = Regex("^\\d{1,18}$")
        val GLUED_ID = Regex("(?i)/(?:voddetail|detail|show|vod|drama|movie|tv|xs|vs)([1-9][0-9]{0,17})(?:[-./]|$)")

        /** 播放页里的播放器对象（macplus 用 `player_data`，苹果CMS 用 `player_aaaa`）。 */
        val PLAYER_BLOB = Regex("(?is)player_(?:aaaa|data)\\s*=\\s*(\\{.*?})\\s*(?:</script>|;|$)")

        val PLAYER_FALLBACKS = listOf(
            Regex("(?i)\\$\\.url\\s*=\\s*\"([^\"]+)\""),
            Regex("(?i)\"url\"\\s*:\\s*\"([^\"]+\\.(?:m3u8|mp4)[^\"]*)\""),
            Regex("(?i)(https?://[^\\s\"'<>]+\\.(?:m3u8|mp4)[^\\s\"'<>]*)"),
        )

        /** mxone 新版皮肤：`iframe src="…/url?url=<base64 m3u8>"`。 */
        val IFRAME_BASE64 = Regex("(?is)<iframe[^>]*?[?&]url=([A-Za-z0-9+/]{20,}={0,2})")
    }
}
