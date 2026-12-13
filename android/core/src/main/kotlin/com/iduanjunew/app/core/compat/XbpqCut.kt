package com.iduanjunew.app.core.compat

import java.util.Base64
import org.jsoup.Jsoup
import org.jsoup.nodes.Document
import org.jsoup.nodes.Element
import org.json.JSONArray
import org.json.JSONObject
import org.json.JSONTokener

/**
 * XBPQ 截取引擎（纯规则解释层）。
 *
 * 与 Go 侧车 `provider_xbpq.go`（`xbpqSplitUnescaped` 起）与 `provider_xbpq_json.go`
 * 逐函数对齐。语法规约（实测 334 份真实规则得出的边界，别按直觉改）：
 *
 * - `start&&end` 截取：`||` 多组备选、单侧截取（只写 start 或只写 end）；
 * - `*` 惰性通配（一个字段只用一次通配）；`\$ \# \& \* \[ \] \\` 是转义；
 * - `+` 顶层拼接：含 `&&` 的段按截取求值、不含的段按字面量（`'…'` 引号段也按字面量）；
 * - `[包含:x,y] [不包含:x,y] [替换:a>>b#c>>d] [序号:n] [排序:a>b>c]` 修饰符；
 * - `p:` / `jsoup:` 选择器子集：`tag.class#id[attr=val]` 空格分隔后代 + 文本/属性提取；
 * - `j:` JSON 路径：下标 0-based，`[n]` 取第 n 个、`[]` 取全部、`[a,]` 跳前 a 个、`[-1]` 倒数第一；
 * - `Base64` / `Base64(a&&b)` 二次截取解码。
 */
internal object XbpqCut {

    /** 一条截取步骤（Go 的 `xbpqStep` 按值传递，这里用 [clone] 保住同样的语义）。 */
    internal class Step(
        var start: String = "",
        var end: String = "",
        val contains: MutableList<String> = ArrayList(),
        val notContains: MutableList<String> = ArrayList(),
        val replaces: MutableList<Pair<String, String>> = ArrayList(),
        val order: MutableList<String> = ArrayList(),
        var index: Int = 0,
    ) {
        fun clone(): Step = Step(start, end, ArrayList(contains), ArrayList(notContains), ArrayList(replaces), ArrayList(order), index)
    }

    private val MODIFIERS = setOf("包含", "不包含", "替换", "序号", "含序号", "截右", "右截", "排序")
    private val TAG = Regex("<[^>]*>")

    // ------------------------------------------------------------------ 基础切分

    /**
     * 按分隔符切分，但跳过被反斜杠转义的分隔符（`\$ \# \& \* \[ \]` 表示该字符是本义）。
     */
    fun splitUnescaped(source: String, separator: String): List<String> {
        if (separator.isEmpty()) return listOf(source)
        val out = ArrayList<String>()
        val current = StringBuilder()
        var index = 0
        while (index < source.length) {
            if (source[index] == '\\' && index + 1 < source.length) {
                current.append(source[index]).append(source[index + 1])
                index += 2
                continue
            }
            if (source.startsWith(separator, index)) {
                out.add(current.toString())
                current.setLength(0)
                index += separator.length
                continue
            }
            current.append(source[index])
            index++
        }
        out.add(current.toString())
        return out
    }

    /** 去掉转义：`\$ \# \& \* \[ \] \\` → 原字符。 */
    fun unescape(source: String): String {
        if (!source.contains('\\')) return source
        val out = StringBuilder(source.length)
        var index = 0
        while (index < source.length) {
            if (source[index] == '\\' && index + 1 < source.length) {
                when (source[index + 1]) {
                    '$', '#', '&', '*', '[', ']', '\\' -> {
                        out.append(source[index + 1])
                        index += 2
                        continue
                    }
                }
            }
            out.append(source[index])
            index++
        }
        return out.toString()
    }

    fun splitList(payload: String): List<String> =
        payload.split(",").map { it.trim() }.filter { it.isNotEmpty() }

    /** 从右往左找与末尾 `]` 配对的 `[`（不嵌套，简单取最右）。 */
    fun matchBracket(token: String): Int {
        var index = token.length - 2
        while (index >= 0) {
            when (token[index]) {
                ']' -> return -1
                '[' -> return index
            }
            index--
        }
        return -1
    }

    // ------------------------------------------------------------------ 锚点

    /** 截取锚点：无通配/转义时是纯字面串（快路径），否则是惰性正则。 */
    internal class Anchor(val literal: String?, val regex: Regex?)

    private val anchorCache = HashMap<String, Anchor>()

    private fun anchor(pattern: String): Anchor = synchronized(anchorCache) {
        anchorCache.getOrPut(pattern) { buildAnchor(pattern) }
    }

    private fun buildAnchor(pattern: String): Anchor {
        if (pattern.none { it == '*' || it == '\\' }) return Anchor(pattern, null)
        val out = StringBuilder("(?s)")
        var index = 0
        while (index < pattern.length) {
            val ch = pattern[index]
            if (ch == '\\' && index + 1 < pattern.length) {
                out.append(Regex.escape(pattern[index + 1].toString()))
                index += 2
                continue
            }
            if (ch == '*') {
                out.append(".*?") // 惰性：一个字段仅一个通配符
                index++
                continue
            }
            out.append(Regex.escape(ch.toString()))
            index++
        }
        return runCatching { Anchor(null, Regex(out.toString())) }.getOrElse { Anchor(unescape(pattern), null) }
    }

    /** 从 [offset] 起找锚点，返回 `(内容起点, 匹配结束点)`；找不到返回 `-1 to -1`。 */
    private fun matchStartFrom(anchor: Anchor, source: String, offset: Int): Pair<Int, Int> {
        if (offset > source.length) return -1 to -1
        val sub = source.substring(offset)
        val literal = anchor.literal
        if (literal != null) {
            if (literal.isEmpty()) return -1 to -1
            val index = sub.indexOf(literal)
            if (index < 0) return -1 to -1
            return (offset + index) to (offset + index + literal.length)
        }
        val match = anchor.regex!!.find(sub) ?: return -1 to -1
        return (offset + match.range.first) to (offset + match.range.last + 1)
    }

    private fun matchStart(anchor: Anchor, source: String): Int = matchStartFrom(anchor, source, 0).second

    /** 锚点在 source 中首次出现的起点；找不到返回 -1。 */
    private fun matchEnd(anchor: Anchor, source: String): Int {
        val literal = anchor.literal
        if (literal != null) return if (literal.isEmpty()) -1 else source.indexOf(literal)
        val match = anchor.regex!!.find(source) ?: return -1
        return match.range.first
    }

    // ------------------------------------------------------------------ 步骤

    /** 从 token 尾部剥出 `[修饰符]` 列表，返回剩余字面与修饰符。 */
    fun trimModifier(token: String): Pair<String, List<Step>> {
        val mods = ArrayList<Step>()
        var work = token
        while (true) {
            if (!work.endsWith("]")) break
            var open = matchBracket(work)
            if (open < 0) break
            val body = work.substring(open + 1, work.length - 1)
            val colon = body.indexOfFirst { it == ':' || it == '：' }
            var word = body
            var payload = ""
            if (colon >= 0) {
                word = body.substring(0, colon)
                payload = body.substring(colon + 1)
            }
            word = word.trim()
            if (word !in MODIFIERS) break
            val mod = if (mods.isNotEmpty()) mods[0].clone() else Step()
            when (word) {
                "包含" -> mod.contains.addAll(splitList(payload))
                "不包含" -> mod.notContains.addAll(splitList(payload))
                "替换" -> for (pair in payload.split("#")) {
                    val at = pair.indexOf(">>")
                    if (at >= 0) mod.replaces.add(pair.substring(0, at) to pair.substring(at + 2))
                }
                "序号", "含序号" -> {
                    val number = payload.trim().toIntOrNull()
                    if (number != null && number >= 1) mod.index = number
                }
                "排序" -> for (item in splitUnescaped(payload, ">")) {
                    val keyword = item.trim()
                    if (keyword.isNotEmpty()) mod.order.add(keyword)
                }
                else -> {
                    // [右截] 等未支持项：保留字面，不再剥
                    mod.index = -1
                    open = -1
                }
            }
            if (open < 0) break
            work = work.substring(0, open).trim()
            mods.add(0, mod)
        }
        return work to mods
    }

    /**
     * 把「数组/列表」形态的 pattern 拆成截取步骤链：`A&&B&&C&&D` → `(A,B)`、`(C,D)`。
     * `&&` 支持 `\` 转义（`\&&` 中吃掉一个 `&`，剩下字面 `&`）。
     */
    fun parseSteps(pattern: String): List<Step> {
        val parts = splitUnescaped(pattern, "&&")
        if (parts.size == 1) return emptyList() // 无 && 的单 token 不构成截取指令
        val steps = ArrayList<Step>()
        var index = 0
        while (index < parts.size) {
            val (startToken, startMods) = trimModifier(parts[index].trim())
            var end = ""
            var endMods: List<Step> = emptyList()
            if (index + 1 < parts.size) {
                val pair = trimModifier(parts[index + 1].trim())
                end = pair.first
                endMods = pair.second
            }
            var step = Step(start = unescape(startToken), end = unescape(end))
            if (startMods.isNotEmpty()) {
                step = startMods[0].clone()
                step.start = unescape(startToken)
                step.end = unescape(end)
                val extra = endMods.firstOrNull()
                if (extra != null) {
                    step.contains.addAll(extra.contains)
                    step.notContains.addAll(extra.notContains)
                    step.replaces.addAll(extra.replaces)
                    step.order.addAll(extra.order)
                    if (extra.index != 0 && step.index == 0) step.index = extra.index
                }
            } else if (endMods.isNotEmpty()) {
                step = endMods[0].clone()
                step.start = unescape(startToken)
                step.end = unescape(end)
            }
            steps.add(step)
            index += 2
        }
        return steps
    }

    /** 按 `+` 切分，跳过 `[修饰符]` 内部与被转义的 `+`；没有可切分的顶层 `+` 返回 null。 */
    fun splitTopLevelPlus(pattern: String): List<String>? {
        val out = ArrayList<String>()
        val current = StringBuilder()
        var depth = 0
        var hasPlus = false
        var index = 0
        while (index < pattern.length) {
            if (pattern[index] == '\\' && index + 1 < pattern.length) {
                current.append(pattern[index]).append(pattern[index + 1])
                index += 2
                continue
            }
            when (pattern[index]) {
                '[' -> depth++
                ']' -> if (depth > 0) depth--
                '+' -> if (depth == 0) {
                    out.add(current.toString())
                    current.setLength(0)
                    hasPlus = true
                    index++
                    continue
                }
            }
            current.append(pattern[index])
            index++
        }
        if (!hasPlus) return null
        out.add(current.toString())
        return out
    }

    /** `+` 拼接：含 `&&` 的段按截取求值，不含的段按字面量（单引号包裹的段也是字面量）。 */
    private fun concatCut(source: String, pattern: String): String? {
        if (!pattern.contains('+')) return null
        val segments = splitTopLevelPlus(pattern) ?: return null
        if (segments.size < 2) return null
        val fromJson = jsonLikely(source)
        var hasCut = false
        for (segment in segments) {
            if (segment.contains("&&") || (fromJson && isJsonPattern(segment.trim()))) hasCut = true
        }
        if (!hasCut) return null
        val out = StringBuilder()
        for (segment0 in segments) {
            val segment = segment0.trim()
            if (segment.isEmpty()) continue
            if (segment.length >= 2 && segment.startsWith("'") && segment.endsWith("'")) {
                out.append(segment, 1, segment.length - 1)
                continue
            }
            when {
                segment.contains("&&") -> out.append(cutOnce(source, segment))
                fromJson && isJsonPattern(segment) -> out.append(jsonStringValue(source, segment))
                else -> out.append(unescape(segment))
            }
        }
        return out.toString()
    }

    /** 按 pattern 在 source 上截取第一段；`||` 多组依次尝试，全失败返回空串。 */
    fun cutOnce(source: String, pattern: String): String {
        if (source.isEmpty() || pattern.isEmpty()) return ""
        if (pattern.startsWith("p:") || pattern.startsWith("jsoup:")) return selectorFirstString(source, pattern)
        // 二次截取填 "Base64"：整段只解码。
        if (pattern.trim().equals("Base64", ignoreCase = true)) return decodeBase64Segment(source)
        // Base64(a&&b)：截取结果再 Base64 解码。
        base64Wrapper(pattern)?.let { inner -> return decodeBase64Segment(cutOnce(source, inner)) }
        concatCut(source, pattern)?.let { value -> if (value.trim().isNotEmpty()) return value }
        if (isJsonPattern(pattern) && jsonLikely(source)) return jsonStringValue(source, pattern)
        // 不使用 && 的字段值是「指定字符串」（固定标题/线路标题等）。
        if (!isJsonPattern(pattern) && splitUnescaped(pattern, "&&").size == 1 &&
            !pattern.replace("\\||", "").contains("||")
        ) {
            return unescape(pattern.trim())
        }
        for (part in splitUnescaped(pattern, "||")) {
            val steps = parseSteps(part)
            if (steps.isEmpty()) continue
            var segment = source
            var ok = true
            for (step in steps) {
                val applied = applyStepOnce(segment, step)
                segment = applied.first
                ok = applied.second
                if (!ok) break
            }
            if (ok && segment.isNotBlank()) return segment
        }
        return ""
    }

    private fun applyStepOnce(source: String, step: Step): Pair<String, Boolean> {
        if (step.start.isEmpty() && step.end.isEmpty()) return source to true
        var rest = source
        if (step.start.isNotEmpty()) {
            val position = matchStart(anchor(step.start), rest)
            if (position < 0) return "" to false
            rest = rest.substring(position)
        }
        if (step.end.isNotEmpty()) {
            val index = matchEnd(anchor(step.end), rest)
            if (index < 0) return "" to false
            rest = rest.substring(0, index)
        }
        return finishSegment(rest, step) to true
    }

    private fun finishSegment(segment0: String, step: Step): String {
        var segment = segment0
        if (step.index > 0) {
            val matches = splitNumbered(segment)
            if (step.index <= matches.size) segment = matches[step.index - 1]
        }
        for (word in step.contains) if (!segment.contains(word)) return ""
        for (word in step.notContains) if (segment.contains(word)) return ""
        for ((before, after) in step.replaces) segment = segment.replace(before, after)
        return segment.trim()
    }

    /** `[含序号:n]` 语义：按换行/Tab 切分取第 n 段。 */
    private fun splitNumbered(segment: String): List<String> =
        segment.split('\n', '\t').filter { it.isNotEmpty() }

    // ------------------------------------------------------------------ 列表迭代

    /** 按数组 pattern 迭代抽取全部条目；`j:` 走 JSON 路径数组。 */
    fun list(source: String, pattern: String): List<String> {
        if (source.isEmpty() || pattern.isEmpty()) return emptyList()
        if (pattern.startsWith("j:") && jsonLikely(source)) return jsonArrayItems(source, pattern)
        for (part in splitUnescaped(pattern, "||")) {
            val steps = parseSteps(part)
            if (steps.isEmpty()) continue
            val first = steps[0]
            val items = ArrayList<String>()
            var rest = source
            while (true) {
                val scanned = applyStepScan(rest, first)
                if (!scanned.third) break
                var segment = scanned.first
                if (steps.size > 1) {
                    for (step in steps.subList(1, steps.size)) {
                        val applied = applyStepOnce(segment, step)
                        segment = applied.first
                        if (!applied.second) {
                            segment = ""
                            break
                        }
                    }
                }
                if (segment.isNotEmpty()) items.add(segment)
                if (scanned.second >= rest.length) break
                rest = rest.substring(scanned.second)
            }
            if (items.isNotEmpty()) {
                return if (first.order.isNotEmpty()) orderItems(items, first.order) else items
            }
        }
        return emptyList()
    }

    /** 按 `[排序:a>b>c]` 的关键词优先级重排（稳定插入排序，与 Go 一致）。 */
    fun orderItems(items: List<String>, order: List<String>): List<String> {
        fun rank(item: String): Int {
            for (index in order.indices) if (item.contains(order[index])) return index
            return order.size
        }
        val out = ArrayList(items)
        for (i in 1 until out.size) {
            var j = i
            while (j > 0 && rank(out[j]) < rank(out[j - 1])) {
                val tmp = out[j]
                out[j] = out[j - 1]
                out[j - 1] = tmp
                j--
            }
        }
        return out
    }

    /**
     * 找第一个 `start&&end` 段：返回 `(段内容, 消费到的偏移, 是否找到)`。
     * start 截不出内容时自动跳到下一个 start 继续。
     */
    private fun applyStepScan(source: String, step: Step): Triple<String, Int, Boolean> {
        if (step.start.isEmpty()) return Triple("", 0, false)
        val startAnchor = anchor(step.start)
        val endAnchor = anchor(step.end)
        var offset = 0
        while (offset <= source.length) {
            val matched = matchStartFrom(startAnchor, source, offset)
            val contentStart = matched.first
            val matchEndOffset = matched.second
            if (matchEndOffset < 0) return Triple("", 0, false)
            var body = source.substring(matchEndOffset)
            var stop = source.length
            if (step.end.isNotEmpty()) {
                val endIndex = matchEnd(endAnchor, body)
                if (endIndex < 0) {
                    offset = contentStart + 1
                    continue
                }
                body = body.substring(0, endIndex)
                stop = matchEndOffset + endIndex
            }
            val segment = finishSegment(body, step)
            if (segment.isEmpty()) {
                offset = contentStart + 1
                continue
            }
            return Triple(segment, stop, true)
        }
        return Triple("", 0, false)
    }

    // ------------------------------------------------------------------ JSON 路径

    private val MISSING = Any()
    private val JSON_INDEX_SEPARATORS = charArrayOf('-', ':', ',')

    private fun lookupFold(node: JSONObject, key: String): Any? {
        if (node.has(key)) return node.opt(key)
        for (name in node.keys()) if (name.equals(key, true)) return node.opt(name)
        return MISSING
    }

    /** 拆 `list[0]` → key=`list`, index=`0`。 */
    private fun cutSegment(segment: String): Triple<String, String, Boolean> {
        val open = segment.indexOf('[')
        if (open < 0) return Triple(segment, "", false)
        val close = segment.lastIndexOf(']')
        if (close <= open) return Triple(segment, "", false)
        return Triple(segment.substring(0, open), segment.substring(open + 1, close), true)
    }

    private fun clamp(value: Int, low: Int, high: Int): Int = value.coerceIn(low, high)

    /** 对数组应用下标/切片（0-based）：`""`/`*` → 全部；`n` → 第 n 个；`a,` → 自 a 起；`a-b`/`a:b` → `[a,b)`。 */
    private fun applyIndex(value: Any?, expression0: String): Any? {
        val array = value as? JSONArray ?: return value
        val expression = expression0.trim()
        if (expression.isEmpty() || expression == "*") return array
        expression.toIntOrNull()?.let { raw ->
            var index = raw
            if (index < 0) index += array.length()
            if (index < 0 || index >= array.length()) return null
            return array.opt(index)
        }
        val separator = expression.indexOfFirst { it in JSON_INDEX_SEPARATORS }
        if (separator >= 0) {
            val left = expression.substring(0, separator).trim()
            val right = expression.substring(separator + 1).trim()
            var start = 0
            var end = array.length()
            if (left.isNotEmpty()) left.toIntOrNull()?.let { start = clamp(it, 0, array.length()) }
            if (right.isNotEmpty()) right.toIntOrNull()?.let { end = clamp(it, 0, array.length()) }
            if (start >= end) return JSONArray()
            val out = JSONArray()
            for (index in start until end) out.put(array.opt(index))
            return out
        }
        return array
    }

    /** 按 json 路径取值；取不到返回 null。 */
    fun jsonPathValue(source: String, rawPath: String): Any? {
        var path = rawPath.trim()
        if (path.startsWith("$")) path = path.substring(1)
        if (path.startsWith("j:")) path = path.substring(2)
        if (source.isEmpty() || path.isEmpty()) return null
        var current: Any? = runCatching { JSONTokener(source).nextValue() }.getOrNull() ?: return null
        for (segment in path.split(".")) {
            val parsed = cutSegment(segment)
            val key = parsed.first
            if (key.isNotEmpty()) {
                val node = current as? JSONObject
                if (node == null) {
                    // 数组上直接取键：对每个元素取键；全取不到则视为对数组本身继续。
                    val array = current as? JSONArray ?: return null
                    val picked = JSONArray()
                    for (index in 0 until array.length()) {
                        val one = array.opt(index) as? JSONObject ?: continue
                        val value = lookupFold(one, key)
                        if (value !== MISSING) picked.put(value)
                    }
                    if (picked.length() == 0) continue
                    current = picked
                    continue
                }
                val value = lookupFold(node, key)
                if (value === MISSING) return null
                current = value
            }
            if (parsed.third) current = applyIndex(current, parsed.second)
        }
        return current
    }

    fun jsonStringValue(source: String, path: String): String = XbpqRule.stringValue(jsonPathValue(source, path))

    /** 路径取到的对象/数组序列化回 JSON 文本（二次截取缩小范围用）。 */
    fun jsonPathRaw(source: String, path: String): String {
        val value = jsonPathValue(source, path) ?: return ""
        return when (value) {
            is String -> value
            is JSONObject, is JSONArray -> value.toString()
            else -> XbpqRule.stringValue(value)
        }
    }

    /** 路径迭代：数组逐元素序列化；对象返回单条。 */
    fun jsonArrayItems(source: String, path: String): List<String> {
        val value = jsonPathValue(source, path) ?: return emptyList()
        val array = value as? JSONArray ?: return listOf(value.toString())
        val out = ArrayList<String>(array.length())
        for (index in 0 until array.length()) out.add(array.opt(index).toString())
        return out
    }

    /** source 是否是 JSON 文档（首个非空白字符为 `{` / `[`）。 */
    fun jsonLikely(source: String): Boolean {
        for (ch in source) {
            if (ch == ' ' || ch == '\n' || ch == '\r' || ch == '\t') continue
            return ch == '{' || ch == '['
        }
        return false
    }

    /** pattern 是否是 json 模式（`j:` / `$` 前缀，或纯点路径）。 */
    fun isJsonPattern(pattern: String): Boolean {
        if (pattern.isEmpty()) return false
        if (pattern.startsWith("j:") || pattern.startsWith("$")) return true
        if (pattern.any { it == '&' || it == '"' || it == '\'' || it == ' ' }) return false
        if (pattern.contains("://")) return false
        if (!pattern.contains('.')) return false
        for (ch in pattern) {
            if (ch == '[' || ch == ']') continue
            if (ch == '_' || ch == '.' || ch in 'a'..'z' || ch in 'A'..'Z' || ch in '0'..'9') continue
            return false
        }
        return true
    }

    /** Base64 解码（失败或含 NUL 返回原串）。 */
    fun decodeBase64Segment(source: String): String {
        val text = source.trim()
        if (text.isEmpty()) return text
        val padded = text + "=".repeat((4 - text.length % 4) % 4)
        val bytes = runCatching { Base64.getDecoder().decode(padded) }.getOrNull() ?: return text
        if (bytes.any { it == 0.toByte() }) return text
        return String(bytes, Charsets.UTF_8)
    }

    /** 识别 `Base64(inner)` 形态。 */
    fun base64Wrapper(pattern: String): String? {
        val text = pattern.trim()
        if (!text.startsWith("base64(", ignoreCase = true) || !text.endsWith(")")) return null
        return text.substring("Base64(".length, text.length - 1)
    }

    // ------------------------------------------------------------------ 文本

    /** 去标签、解实体、折空白（列表标题/副标题/分集标题都走它）。 */
    fun cleanText(value: String): String {
        var text = TAG.replace(value, "")
        text = text.replace("&nbsp;", " ").replace("&amp;", "&").replace("&lt;", "<")
            .replace("&gt;", ">").replace("&#13;", "").replace("\t", " ")
        return text.split(Regex("\\s+")).filter { it.isNotEmpty() }.joinToString(" ").trim()
    }

    // ------------------------------------------------------------------ 选择器（p: / jsoup:）

    private class Part(
        var tag: String = "",
        val classes: MutableList<String> = ArrayList(),
        var id: String = "",
        val attrs: MutableList<Pair<String, String>> = ArrayList(),
        var attr: String = "",
        val contains: MutableList<String> = ArrayList(),
        val notContains: MutableList<String> = ArrayList(),
    )

    private class Selector(val ancestors: List<Part>, val target: Part, val extract: String)

    private fun attrIgnoreCase(element: Element, name: String): String? {
        for (attribute in element.attributes()) if (attribute.key.equals(name, true)) return attribute.value
        return null
    }

    private fun parseSelectorPart(token: String): Part? {
        val part = Part()
        val brackets = ArrayList<String>()
        val base = StringBuilder()
        var index = 0
        while (index < token.length) {
            if (token[index] == '[') {
                val closing = token.indexOf(']', index)
                if (closing < 0) return null
                brackets.add(token.substring(index + 1, closing))
                index = closing + 1
                continue
            }
            base.append(token[index])
            index++
        }
        var name = base.toString()
        val dot = name.indexOf('.')
        if (dot >= 0) {
            for (className in name.substring(dot + 1).split(".")) {
                if (className.isNotEmpty()) part.classes.add(className)
            }
            name = name.substring(0, dot)
        }
        val hash = name.indexOf('#')
        if (hash >= 0) {
            if (name.length > hash + 1) part.id = name.substring(hash + 1)
            name = name.substring(0, hash)
        }
        if (name.isNotEmpty()) part.tag = name.lowercase()
        for (bracket in brackets) {
            if (bracket.isEmpty()) continue
            if (bracket.any { it == '=' || it == '`' }) {
                val trimmed = bracket.trim('`')
                val equals = trimmed.indexOf('=')
                val key = if (equals >= 0) trimmed.substring(0, equals) else trimmed
                val value = if (equals >= 0) trimmed.substring(equals + 1).trim('\'', '"') else ""
                part.attrs.add(key.trim().lowercase() to value)
                continue
            }
            // `[href]` / `[data-value]` 简写：取属性
            part.attr = bracket
        }
        return part
    }

    private fun parseSelector(pattern: String): Selector? {
        var body = when {
            pattern.startsWith("p:") -> pattern.substring(2)
            pattern.startsWith("jsoup:") -> pattern.substring(6)
            else -> return null
        }
        // 修饰符后缀：`[包含:xx]` 作用于目标
        val contains = ArrayList<String>()
        val notContains = ArrayList<String>()
        while (body.endsWith("]")) {
            val open = matchBracket(body)
            if (open < 0) break
            val inner = body.substring(open + 1, body.length - 1)
            val colon = inner.indexOfFirst { it == ':' || it == '：' }
            val word = if (colon >= 0) inner.substring(0, colon) else inner
            val payload = if (colon >= 0) inner.substring(colon + 1) else ""
            when (word.trim()) {
                "包含" -> {
                    contains.addAll(splitList(payload))
                    body = body.substring(0, open).trim()
                    continue
                }
                "不包含" -> {
                    notContains.addAll(splitList(payload))
                    body = body.substring(0, open).trim()
                    continue
                }
            }
            break
        }
        val parts = body.split(Regex("[ >]+")).filter { it.isNotEmpty() }.map { parseSelectorPart(it) ?: return null }
        if (parts.isEmpty()) return null
        val target = parts.last()
        target.contains.addAll(contains)
        target.notContains.addAll(notContains)
        return Selector(if (parts.size > 1) parts.subList(0, parts.size - 1) else emptyList(), target, "text")
    }

    private fun partMatches(element: Element, part: Part): Boolean {
        if (part.tag.isNotEmpty() && !element.tagName().equals(part.tag, true)) return false
        if (part.id.isNotEmpty() && attrIgnoreCase(element, "id") != part.id) return false
        for (className in part.classes) if (!element.hasClass(className)) return false
        for ((key, value) in part.attrs) {
            val found = attrIgnoreCase(element, key) ?: return false
            if (value.isNotEmpty() && found != value) return false
        }
        if (part.contains.isNotEmpty()) {
            val text = element.text()
            for (word in part.contains) if (!text.contains(word)) return false
        }
        if (part.notContains.isNotEmpty()) {
            val text = element.text()
            for (word in part.notContains) if (text.contains(word)) return false
        }
        return true
    }

    private fun hasAncestorChain(element: Element, ancestors: List<Part>): Boolean {
        if (ancestors.isEmpty()) return true
        var need = ancestors.size - 1
        var current: Element? = element.parent()
        while (current != null && need >= 0) {
            if (partMatches(current, ancestors[need])) need--
            current = current.parent()
        }
        return need < 0
    }

    private fun selectorNodes(scope: Element, selector: Selector): List<Element> {
        val found = ArrayList<Element>()
        for (element in scope.allElements) {
            if (!partMatches(element, selector.target)) continue
            if (!hasAncestorChain(element, selector.ancestors)) continue
            found.add(element)
        }
        return found
    }

    private fun extractValue(element: Element, selector: Selector): String {
        if (selector.target.attr.isNotEmpty()) return (attrIgnoreCase(element, selector.target.attr) ?: "").trim()
        if (selector.extract == "html") return element.outerHtml()
        return element.text()
    }

    fun selectorStrings(sourceHTML: String, pattern: String): List<String> {
        val selector = parseSelector(pattern) ?: return emptyList()
        val document: Document = runCatching { Jsoup.parse(sourceHTML) }.getOrNull() ?: return emptyList()
        return selectorNodes(document, selector).map { extractValue(it, selector) }
    }

    fun selectorFirstString(sourceHTML: String, pattern: String): String =
        selectorStrings(sourceHTML, pattern).firstOrNull() ?: ""

    /**
     * 在**条目节点**内执行选择器：条目外的兄弟容器回落整页，但取值必须落在条目内
     * （`p:` 规则常把价格/集数写在相邻节点，整页取会串到别的条目）。
     */
    fun selectorValueIn(scope: Element, document: Document?, pattern: String): String {
        val selector = parseSelector(pattern) ?: return ""
        var nodes = selectorNodes(scope, selector)
        if (nodes.isEmpty() && document != null) nodes = selectorNodes(document, selector)
        for (node in nodes) {
            if (!partWithin(node, scope)) continue
            return extractValue(node, selector)
        }
        return if (nodes.isNotEmpty()) extractValue(nodes[0], selector) else ""
    }

    /** 选择器命中的节点（列表层 `p:` 数组用它保留节点，条目字段才能按节点范围取）。 */
    fun selectorElements(scope: Element, pattern: String): List<Element> {
        val selector = parseSelector(pattern) ?: return emptyList()
        return selectorNodes(scope, selector)
    }

    /** 单步扫描的对外入口（跳转播放链接的候选提取用）。 */
    fun scanStep(source: String, step: Step): Triple<String, Int, Boolean> = applyStepScan(source, step)

    /** node 是否在 scope 内（含自身）。 */
    fun partWithin(node: Element, scope: Element?): Boolean {
        if (scope == null) return true
        var current: Element? = node
        while (current != null) {
            if (current === scope) return true
            current = current.parent()
        }
        return false
    }
}
