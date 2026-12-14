package com.iduanjunew.app.core.compat

import org.json.JSONArray
import org.json.JSONObject
import org.json.JSONTokener

/**
 * XBPQ 规则（TVBox 爬虫 JSON）的字段表、请求头集合与内置模板。
 *
 * 与 Go 侧车 `provider_xbpq.go`（`xbpqRule` / `parseXBPQRule` / `xbpqRenderURL`）和
 * `provider_xbpq_template.go`（五族模板）逐函数对齐。规则是用户原样贴进来的，
 * 字段名归一化、别名顺序、模板家族的合并顺序任何一处漂移都会直接变成
 * 「分类空 / 列表 0 条 / 分集塌成 1 集」，所以这里不给端上留自由发挥的空间。
 */
class XbpqRule internal constructor(
    private val fields: LinkedHashMap<String, String>,
    val order: MutableList<String>,
) {

    /** 依次尝试多个字段名，返回第一个非空值（字段名会先归一化）。 */
    fun field(vararg names: String): String {
        for (name in names) {
            val key = normalizeKey(name)
            val value = fields[key]
            if (!value.isNullOrEmpty()) return value
        }
        return ""
    }

    /** 主页地址：`主页url` 缺省时按 `分类url` 的站点根推导（实测 61% 的源不写主页）。 */
    fun homeUrl(): String {
        var value = field("主页url", "首页url", "请求")
        if (value.isEmpty()) {
            for (alt in listOf("分类url", "分类Url", "搜索url")) {
                val category = field(alt)
                // 路径要保留：MacCMS 站点根在 `/index.php/...`，只取 host 会让详情/列表的相对路径解析全错
                if (category.startsWith("http")) {
                    value = category
                    break
                }
            }
        }
        if (value.isEmpty()) return ""
        if (!value.contains("://")) value = "https://$value"
        val schemeEnd = value.indexOf("://")
        if (schemeEnd <= 0) return ""
        val scheme = value.substring(0, schemeEnd).lowercase()
        if (scheme != "http" && scheme != "https") return ""
        val rest = value.substring(schemeEnd + 3)
        val cut = rest.indexOfFirst { it == '/' || it == '?' || it == '#' }
        val authority = if (cut < 0) rest else rest.substring(0, cut)
        if (authority.isEmpty()) return ""
        val tail = if (cut < 0) "" else rest.substring(cut)
        val path = tail.substringBefore('?').substringBefore('#').trimEnd('/')
        return "$scheme://$authority$path"
    }

    /** 规则自带的 UA（`请求头` 字段里抠 `user-agent`）；非法就返回空串，交给宿主默认值。 */
    fun userAgent(): String {
        var value = field("请求头", "User-Agent", "UA")
        if (value.isEmpty()) return ""
        val lower = value.lowercase()
        val index = lower.indexOf("user-agent")
        if (index >= 0) {
            value = value.substring(index + "user-agent".length).trim()
            value = value.trimStart('$', ':', '：', '=', ' ', '\t')
            val first = value.split(Regex("\\s+")).filter { it.isNotEmpty() }
            if (first.size == 1) value = first[0]
        }
        if (value.isEmpty() || value.length > 240) return ""
        if (value.any { it == '\r' || it == '\n' || it == '\u0000' }) return ""
        return value
    }

    /** 站点级附加头（`头部集合` / `请求头集合` / `Headers`）。 */
    fun headerSet(): Map<String, String> = parseHeaderSet(field("头部集合", "请求头集合", "Headers"))

    /** 播放阶段附加头：站点级 + `播放请求头`，后者覆盖前者。 */
    fun playHeaderSet(): Map<String, String> {
        val site = headerSet()
        val play = parseHeaderSet(field("播放请求头", "播放头部集合"))
        if (site.isEmpty() && play.isEmpty()) return emptyMap()
        val merged = LinkedHashMap<String, String>(site)
        merged.putAll(play)
        return merged
    }

    /**
     * `分类url` 形态 → 补齐内置模板缺失字段（不覆盖已写字段，幂等）。
     *
     * 与 wrxbpq 的 `template.go` 同步：家族按「专用 → 通用」排序，命中的家族
     * **依次合并**（不 break），后面的家族只补还没被覆盖的字段。
     */
    internal fun applyTemplate() {
        if (!fields["模板已套用"].isNullOrEmpty()) return
        val category = field("分类url", "分类Url")
        if (category.isEmpty()) return
        for (family in FAMILIES) {
            if (!family.match.containsMatchIn(category)) continue
            val origin = hostOrigin(category)
            for ((rawKey, rawValue) in family.fields) {
                val key = normalizeKey(rawKey)
                var value = rawValue
                if (value.contains("{host}")) {
                    if (origin.isEmpty()) continue
                    value = value.replace("{host}", origin)
                }
                if (fields[key].isNullOrBlank()) {
                    fields[key] = value
                    order.add(key)
                }
            }
        }
        fields["模板已套用"] = "1"
    }

    /** 供导出与自检使用：规则里的全部字段（归一化键）。 */
    fun keys(): List<String> = order.toList()

    companion object {

        /** 与 `customSourceMaxBytes` 同值：超过 256KB 的文本不可能是爬虫规则。 */
        private const val MAX_TEXT_BYTES = 256 * 1024

        private val TRAILING_COMMA = Regex(",\\s*([}\\]])")
        private val LONG_TEXT = Regex("(?s)@long-text:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"\\s*;?\\s*$")
        private val EMPTY_PATH_SEGMENT = Regex("/[a-zA-Z][a-zA-Z0-9_]*//")
        private val EMPTY_TAIL_SEGMENT = Regex("/[a-zA-Z][a-zA-Z0-9_]*/(\\.[a-zA-Z]{2,5}(?:\\?|$))")

        /** 字段名归一化：全角方括号转半角、去掉所有空白。 */
        fun normalizeKey(key: String): String = key.trim()
            .replace("〔", "[")
            .replace("〕", "]")
            .replace(" ", "")
            .replace("\t", "")
            .replace("\n", "")
            .replace("\r", "")

        fun normalizeValue(value: String): String = value.replace("〔", "[").replace("〕", "]").trim()

        /** JSON 标量 → 规则里的字符串值（浮点整数值不带 `.0`，与 Go 的 -1 精度格式一致）。 */
        fun stringValue(value: Any?): String = when (value) {
            null, JSONObject.NULL -> ""
            is String -> value
            is Number -> runCatching { JSONObject.numberToString(value) }.getOrDefault(value.toString())
            is Boolean -> value.toString()
            is JSONObject, is JSONArray -> value.toString()
            else -> value.toString()
        }

        /**
         * 解析爬虫 JSON 文本。兼容形态：整体对象、`[{对象}]` 数组、`@long-text` 拼接片段、
         * 尾部多余逗号。识别失败返回 null（调用方按「不是 XBPQ 规则」处理）。
         */
        fun parse(text: String): XbpqRule? {
            var body = text.trim()
            if (body.isEmpty() || body.length > MAX_TEXT_BYTES) return null
            val longTextAt = body.indexOf("@long-text:")
            if (longTextAt >= 0) {
                val head = trimTrailingComma(body.substring(0, longTextAt))
                val tail = body.substring(longTextAt)
                if (decode(head) is JSONObject) {
                    val embedded = extractLongText(tail)
                    if (embedded.isNotEmpty()) {
                        val merged = mergeLongText(head, embedded)
                        if (merged.isNotEmpty()) body = merged
                    }
                }
            }
            var decoded = decode(body)
            if (decoded == null) decoded = decode(trimTrailingComma(body))
            if (decoded !is JSONObject && decoded !is JSONArray) return null
            val fields = LinkedHashMap<String, String>()
            val order = ArrayList<String>()
            fun collect(node: JSONObject) {
                for (key in node.keys()) {
                    val normalized = normalizeKey(key)
                    if (normalized.isEmpty()) continue
                    val value = normalizeValue(stringValue(node.opt(key)))
                    if (!fields.containsKey(normalized)) order.add(normalized)
                    fields[normalized] = value
                }
            }
            val root = decoded
            if (root is JSONObject) {
                collect(root)
            } else if (root is JSONArray) {
                for (index in 0 until root.length()) {
                    (root.opt(index) as? JSONObject)?.let { collect(it) }
                }
            }
            if (fields["主页url"].isNullOrEmpty() && fields["首页url"].isNullOrEmpty() &&
                fields["请求"].isNullOrEmpty() && fields["分类url"].isNullOrEmpty() &&
                fields["分类Url"].isNullOrEmpty()
            ) {
                return null // 不是 XBPQ 爬虫 JSON
            }
            return XbpqRule(fields, order).also { it.applyTemplate() }
        }

        /** 去尾逗号（爬虫导出里很常见），反复替换到稳定。 */
        fun trimTrailingComma(text: String): String {
            var current = text
            while (true) {
                val cleaned = TRAILING_COMMA.replace(current, "\$1")
                if (cleaned == current) return current
                current = cleaned
            }
        }

        private fun decode(text: String): Any? = runCatching { JSONTokener(text).nextValue() }.getOrNull()

        private fun extractLongText(tail: String): String {
            val match = LONG_TEXT.find(tail.trim()) ?: return ""
            return runCatching {
                JSONTokener("\"" + match.groupValues[1] + "\"").nextValue() as? String ?: ""
            }.getOrDefault("")
        }

        private fun mergeLongText(head: String, embedded: String): String {
            val headNode = decode(head) as? JSONObject ?: return ""
            val embeddedNode = decode(embedded) as? JSONObject ?: return head
            for (key in embeddedNode.keys()) {
                if (!headNode.has(key)) headNode.put(key, embeddedNode.opt(key))
            }
            return headNode.toString()
        }

        /** 从绝对地址提取 `scheme://host`；不是绝对地址返回空串。 */
        fun hostOrigin(address: String): String {
            val index = address.indexOf("://")
            if (index < 0) return ""
            val rest = address.substring(index + 3)
            val slash = rest.indexOfFirst { it == '/' || it == '?' || it == '#' }
            val authority = if (slash >= 0) rest.substring(0, slash) else rest
            return address.substring(0, index + 3) + authority
        }

        /** `scheme://host[:port]` 里的 authority；不是绝对地址返回 null。 */
        fun authorityOf(address: String): String? {
            val index = address.indexOf("://")
            if (index <= 0) return null
            val rest = address.substring(index + 3)
            val slash = rest.indexOfFirst { it == '/' || it == '?' || it == '#' }
            val authority = if (slash >= 0) rest.substring(0, slash) else rest
            return authority.ifEmpty { null }
        }

        /**
         * 填充占位符并把相对路径转绝对。
         *
         * 规则里的绝对域名与站源当前地址不一致时（镜像、换域名），以站源地址为准重写 host ——
         * XBPQ 规则惯例「分类url 域名 = 主页url 域名」，重写只影响请求模板，不影响内容链接。
         */
        fun renderUrl(template: String, base: String, values: Map<String, String>): String {
            var text = template.trim()
            val semicolon = text.indexOf(";;")
            if (semicolon >= 0) text = text.substring(0, semicolon)
            for ((key, value) in values) text = text.replace("{$key}", value)
            text = text.replace("\t", "").replace("\r", "").replace("\n", "").trim()
            if (text.isEmpty()) return ""
            if (!text.startsWith("http") && !text.startsWith("//")) {
                if (!text.startsWith("/")) text = "/$text"
                text = base + text
            }
            if (text.startsWith("//")) text = "https:$text"
            val host = authorityOf(text) ?: return ""
            val baseHost = authorityOf(base)
            if (baseHost != null && host != baseHost) {
                val rest = text.substring(text.indexOf("://") + 3)
                val cut = rest.indexOfFirst { it == '/' || it == '?' || it == '#' }
                val tail = if (cut < 0) "" else rest.substring(cut)
                val scheme = if (base.contains("://")) base.substringBefore("://") else "https"
                text = "$scheme://$baseHost$tail"
            }
            return text
        }

        /** 清洗渲染后的空筛选段（`/area//id` → `/id`、`/year/.html` → `.html`、空 query 参数）。 */
        fun cleanEmptySegments(address: String): String {
            var text = address
            while (EMPTY_PATH_SEGMENT.containsMatchIn(text)) {
                text = EMPTY_PATH_SEGMENT.replace(text, "/")
            }
            while (EMPTY_TAIL_SEGMENT.containsMatchIn(text)) {
                text = EMPTY_TAIL_SEGMENT.replace(text, "\$1")
            }
            val queryAt = text.indexOf('?')
            if (queryAt >= 0) {
                val head = text.substring(0, queryAt)
                val query = text.substring(queryAt + 1)
                val kept = ArrayList<String>()
                var dropped = false
                for (pair in query.split("&")) {
                    val equals = pair.indexOf('=')
                    if (equals >= 0 && pair.substring(equals + 1).isEmpty() && !pair.substring(0, equals).contains("{")) {
                        dropped = true
                        continue
                    }
                    if (pair.isNotEmpty()) kept.add(pair)
                }
                if (dropped) {
                    if (kept.isEmpty()) return head
                    return head + "?" + kept.joinToString("&")
                }
            }
            return text
        }

        /** 头名必须是合法 token（字母数字与 `-_`），用来在 `$ : =` 三种键值写法里挑对分隔符。 */
        fun validHeaderName(name: String): Boolean {
            if (name.isEmpty() || name.length > 64) return false
            return name.all { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' || it == '-' || it == '_' }
        }

        /** `Key$Value#Key$Value`（分隔符兼容 `#` / 换行 / `||`，键值兼容 `$ ： : =`）。 */
        fun parseHeaderSet(raw: String): Map<String, String> {
            val text = raw.trim()
            if (text.isEmpty()) return emptyMap()
            val headers = LinkedHashMap<String, String>()
            val normalized = text.replace("\r\n", "#").replace("\n", "#").replace("||", "#")
            for (entry0 in normalized.split("#")) {
                val entry = entry0.trim()
                if (entry.isEmpty()) continue
                var name = ""
                var value = ""
                var found = false
                for (separator in listOf("$", "：", ":", "=")) {
                    val at = entry.indexOf(separator)
                    if (at < 0) continue
                    val head = entry.substring(0, at).trim()
                    if (!validHeaderName(head)) continue
                    name = head
                    value = entry.substring(at + separator.length)
                    found = true
                    break
                }
                if (!found) continue
                name = name.trim()
                value = value.trim()
                if (value.isEmpty() || value.length > 2048) continue
                if (value.any { it == '\r' || it == '\n' || it == '\u0000' }) continue
                headers[canonicalHeaderKey(name)] = value
            }
            return headers
        }

        /** 大小写不敏感取某个头。 */
        fun headerValue(headers: Map<String, String>, name: String): String {
            for ((key, value) in headers) if (key.equals(name, true)) return value
            return ""
        }

        /** 播放阶段 Referer：规则写了就用规则的，否则回落默认值。 */
        fun playReferer(rule: XbpqRule, fallback: String): String {
            val value = headerValue(rule.playHeaderSet(), "Referer")
            return value.ifEmpty { fallback }
        }

        private fun canonicalHeaderKey(name: String): String = name.split('-').joinToString("-") { part ->
            if (part.isEmpty()) part else part[0].uppercaseChar() + part.substring(1).lowercase()
        }

        /** 一个 `分类url` 形态对应的默认字段集。 */
        private class Family(val match: Regex, val fields: LinkedHashMap<String, String>)

        private fun family(match: String, vararg pairs: Pair<String, String>) = Family(
            Regex(match, RegexOption.IGNORE_CASE),
            LinkedHashMap<String, String>().apply { pairs.forEach { put(it.first, it.second) } },
        )

        /** `&&` 截取串的多组备选（`||` 分隔）。 */
        private fun cuts(vararg parts: String) = parts.joinToString("||")

        /** `name="&&"` 形态的属性截取。 */
        private fun attr(name: String) = name + "=\"&&\""

        /**
         * 内置模板家族，按「专用 → 通用」排序（对齐 wrxbpq 的 `internal/xbpq/template.go`）。
         * 已写字段一律不覆盖，后面的家族只补缺口；与 Go 侧车 `xbpqTemplateFamilies` 逐项同值。
         */
        private val FAMILIES: List<Family> = listOf(
            // 苹果CMS新版 mxone 皮肤：分类「目录 + index-{cateId}-{catePg}.html」，详情 /{dir}/{数字}.html，
            // 播放 /{dir}/play-{id}-{线}-{集}.html，列表条目 div class="module-item"，
            // 多线路 div class="module-list module-player-list tab-list sort-list"。
            family(
                "/index-(?:\\{cateId\\}|[0-9])[^/\"]*\\.html",
                "数组" to cuts(
                    "<div class=\"module-item\"&&<div class=\"module-item\"",
                    "class=\"module-item\"><div class=\"module-item-cover\"&&</div></div>",
                    "<div class=\"module-item\"&&</div></div>",
                    "<li&&</li>",
                ),
                "标题" to attr("title"),
                "副标题" to "class=\"module-item-text\">&&</div>",
                "图片" to cuts("data-src=\"&&\"", "data-original=\"&&\""),
                "链接" to attr("href"),
                "播放数组" to "class=\"module-list module-player-list tab-list sort-list&&</div>",
                "线路数组" to "class=\"module-list module-player-list tab-list sort-list&&</div>",
                "播放列表" to "</a>",
                "播放标题" to "<span>&&</span>",
                "播放链接" to attr("href"),
                "搜索数组" to "<div class=\"module-search-item\"&&<div class=\"video-info-main\">",
                "搜索标题" to "<h3>&&</h3>",
                "搜索链接" to "video-serial\" href=\"&&\"",
                "搜索图片" to "data-src=\"&&\"",
            ),
            // MacCMS 自带 API（/api.php/provide/vod/）：列表层是 JSON，详情/播放仍走 HTML 详情页。
            family(
                "api\\.php/provide/vod|/provide/vod/?|ac=videolist",
                "数组" to "j:list",
                "标题" to "j:vod_name",
                "图片" to "j:vod_pic",
                "副标题" to "j:vod_remarks",
                "链接" to "/index.php/vod/detail/id/+j:vod_id+.html",
                "详情url" to "/index.php/vod/detail/id/{id}.html",
                "搜索url" to "{host}/index.php/vod/search.html?wd={wd}",
                "播放数组" to cuts("<ul class=\"stui-content__playlist&&</ul>", "<ul class=\"myui-content__list&&</ul>"),
                "播放列表" to "<a",
                "播放标题" to cuts(">&&</a>", ">&&<"),
                "播放链接" to attr("href"),
                "跳转播放链接" to "var player_*\"url\":\"&&\"",
            ),
            // 苹果CMS/MacCMS 家族：/index.php/vod/show|type|art/…、/vodshow/…、/list/{cateId}-{catePg}.html。
            family(
                "/index\\.php/(vod|art)/|/vod(show|type|play|detail)/|/list/(?:\\{cateId\\}|[0-9])[^/\"]*\\.html|vod-(?:list|play)-id-",
                "数组" to cuts(
                    "<a class=\"myui-vodlist__thumb&&</a>",
                    "class=\"myui-vodlist__box&&</a>",
                    "class=\"stui-vodlist__thumb&&</a>",
                    "stui-vodlist__box\">&&</div></div>",
                    "hl-item-thumb hl-lazy\"&&</a>",
                    "<a &&</a>[包含:module-poster-item module-item]",
                    "<li class=\"col-md-6&&</li>",
                    "<li&&</li>",
                ),
                "标题" to cuts(attr("title"), attr("alt")),
                "图片" to cuts(attr("data-original"), attr("data-src"), attr("src")),
                "副标题" to cuts(
                    "pic-text text-right\">&&</span>",
                    "class=\"remark\">&&<",
                    "module-item-text\">&&</div>",
                    "class=\"module-item-note\">&&</div>",
                ),
                "链接" to attr("href"),
                "简介" to cuts(
                    "detail-content\" style=*>&&</span>",
                    "class=\"stui-content__detail&&</div>",
                    "简介：</em>&&",
                    "class=\"module-info-intro-content&&</div>",
                ),
                "播放数组" to cuts(
                    "<ul class=\"stui-content__playlist&&</ul>",
                    "<ul class=\"myui-content__list&&</ul>",
                    "id=\"hl-plays-list\"&&</ul>",
                    "mod play-list&&</ul",
                    "class=\"play_box&&</div>",
                    "class=\"module-play-list-content&&</div>",
                ),
                // mxone 皮肤线路数组：每个 module-play-list-content 容器即一条线路，
                // 引擎按线路数组循环截取并以 $$$ 拼多线路（见 XbpqEngine.episodes）。
                "线路数组" to "class=\"module-play-list-content&&</div>",
                // 播放列表是**分集分隔符**（字面 split），不是截取串：写 `<a&&</a>` 会切不中塌成 1 集。
                "播放列表" to "<a",
                "播放标题" to cuts(">&&</a>", ">&&<", "<span>&&</span>"),
                "播放链接" to attr("href"),
                "线路标题" to cuts(
                    "<h3 class=\"title\">&&</h3>",
                    "<span class=\"title\">&&</span>",
                    "play_tit&&</",
                    "data-name=\"&&\"",
                ),
                // 聚类最高频跳转形态（带尾引号，单侧无尾锚会吃到页尾）。
                "跳转播放链接" to cuts("var player_*\"url\":\"&&\"", "player_aaaa_*\"url\":\"&&\""),
                "搜索url" to "{host}/index.php/vod/search.html?wd={wd}",
                "搜索数组" to cuts(
                    "<div class=\"module-card-item module-item&&<div class=\"module-card-item module-item",
                    "class=\"stui-vodlist__thumb&&</a>",
                    "<li&&</li>",
                ),
                "搜索标题" to cuts(attr("title"), "<strong>&&</strong>", attr("alt")),
                "搜索链接" to attr("href"),
                "搜索图片" to cuts(attr("data-original"), attr("data-src")),
            ),
            // 短剧/路径式 CMS：/show/{id}-…html、/vs/、/vshow/、/type/{slug}/{pg}/、/fenlei/…。
            family(
                "/(show|vs|vshow|screen|list|type|category|fenlei)/(?:\\{cateId\\}|[0-9a-z])",
                "数组" to cuts("class=\"stui-vodlist__thumb&&</a>", "module-item&&</a>", "<li&&</li>"),
                "标题" to cuts(attr("title"), attr("alt")),
                "图片" to cuts(attr("data-original"), attr("data-src"), attr("src")),
                "副标题" to cuts("pic-text text-right\">&&</span>", "module-item-text\">&&</div>"),
                "链接" to attr("href"),
                "简介" to cuts("detail-content\" style=*>&&</span>", "class=\"video-info&&</div>"),
                // 容器备选顺序与分隔符 `<li` 对齐：先 <li> 连排的 ul，再 <a> 连排的 div（靠分隔符自适应兜底）。
                "播放数组" to cuts(
                    "<ul class=\"stui-content__playlist&&</ul>",
                    "<ul class=\"myui-content__list&&</ul>",
                    "<ul class=\"content-list&&</ul>",
                    "class=\"module-play-list&&</div>",
                ),
                "播放列表" to "<li",
                "播放标题" to cuts(">&&</a>", ">&&<"),
                "播放链接" to attr("href"),
                "线路标题" to "<h3 class=\"title\">&&</h3>",
                "跳转播放链接" to "var player_*\"url\":\"&&\"",
            ),
            // 通用高频字段兜底：只补最稳的字段，绝不猜 数组/播放数组 这类站专属结构。
            family(
                ".",
                "标题" to cuts(attr("title"), attr("alt")),
                "链接" to attr("href"),
                "图片" to cuts(attr("data-original"), attr("data-src"), attr("src")),
                "播放标题" to cuts(">&&</a>", ">&&<"),
                "播放链接" to attr("href"),
            ),
        )
    }
}
