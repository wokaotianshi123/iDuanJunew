import Foundation

/// XBPQ 截取引擎（纯规则解释层），Android `XbpqCut.kt` 的 Swift 同构。
///
/// 与 Go 侧车 `provider_xbpq.go`（`xbpqSplitUnescaped` 起）与 `provider_xbpq_json.go`
/// 逐函数对齐。语法规约（实测 334 份真实规则得出的边界，别按直觉改）：
///
/// - `start&&end` 截取：`||` 多组备选、单侧截取（只写 start 或只写 end）；
/// - `*` 惰性通配（一个字段只用一次通配）；`\$ \# \& \* \[ \] \\` 是转义；
/// - `+` 顶层拼接：含 `&&` 的段按截取求值、不含的段按字面量（`'…'` 引号段也按字面量）；
/// - `[包含:x,y] [不包含:x,y] [替换:a>>b#c>>d] [序号:n] [排序:a>b>c]` 修饰符；
/// - `j:` JSON 路径：下标 0-based，`[n]` 取第 n 个、`[]` 取全部、`[a,]` 跳前 a 个、`[-1]` 倒数第一；
/// - `Base64` / `Base64(a&&b)` 二次截取解码。
///
/// 下标一律按 UTF-16 计算（`NSString`），与 Kotlin/JVM 的 `String` 语义完全一致。
enum XbpqCut {

    /// 一条截取步骤（Go 的 `xbpqStep` 按值传递，这里用 `clone()` 保住同样的语义）。
    struct Step {
        var start = ""
        var end = ""
        var contains: [String] = []
        var notContains: [String] = []
        var replaces: [(String, String)] = []
        var order: [String] = []
        var index = 0

        func clone() -> Step {
            Step(start: start, end: end, contains: contains, notContains: notContains,
                 replaces: replaces, order: order, index: index)
        }
    }

    static let modifiers: Set<String> = ["包含", "不包含", "替换", "序号", "含序号", "截右", "右截", "排序"]

    // MARK: - 基础切分

    /// 按分隔符切分，但跳过被反斜杠转义的分隔符（`\$ \# \& \* \[ \]` 表示该字符是本义）。
    static func splitUnescaped(_ source: String, _ separator: String) -> [String] {
        if separator.isEmpty { return [source] }
        let text = source as NSString
        let sep = separator as NSString
        var out: [String] = []
        let current = NSMutableString()
        var index = 0
        while index < text.length {
            let ch = text.substring(with: NSRange(location: index, length: 1))
            if ch == "\\" && index + 1 < text.length {
                current.append(text.substring(with: NSRange(location: index, length: 2)))
                index += 2
                continue
            }
            if index + sep.length <= text.length,
               text.substring(with: NSRange(location: index, length: sep.length)) == separator {
                out.append(current as String)
                current.setString("")
                index += sep.length
                continue
            }
            current.append(ch)
            index += 1
        }
        out.append(current as String)
        return out
    }

    /// 去掉转义：`\$ \# \& \* \[ \] \\` → 原字符。
    static func unescape(_ source: String) -> String {
        if !source.contains("\\") { return source }
        let text = source as NSString
        let out = NSMutableString()
        var index = 0
        while index < text.length {
            if text.substring(with: NSRange(location: index, length: 1)) == "\\" && index + 1 < text.length {
                let next = text.substring(with: NSRange(location: index + 1, length: 1))
                if "$#&*[]\\".contains(next), next.count == 1 {
                    out.append(next)
                    index += 2
                    continue
                }
            }
            out.append(text.substring(with: NSRange(location: index, length: 1)))
            index += 1
        }
        return out as String
    }

    static func splitList(_ payload: String) -> [String] {
        payload.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// 从右往左找与末尾 `]` 配对的 `[`（不嵌套，简单取最右）。
    static func matchBracket(_ token: String) -> Int {
        let text = token as NSString
        var index = text.length - 2
        while index >= 0 {
            let ch = text.substring(with: NSRange(location: index, length: 1))
            if ch == "]" { return -1 }
            if ch == "[" { return index }
            index -= 1
        }
        return -1
    }

    // MARK: - 锚点

    /// 截取锚点：无通配/转义时是纯字面串（快路径），否则是惰性正则。
    struct Anchor {
        let literal: String?
        let regex: NSRegularExpression?
    }

    private static var anchorCache: [String: Anchor] = [:]
    private static let anchorLock = NSLock()

    static func anchor(_ pattern: String) -> Anchor {
        anchorLock.lock()
        defer { anchorLock.unlock() }
        if let cached = anchorCache[pattern] { return cached }
        let built = buildAnchor(pattern)
        anchorCache[pattern] = built
        return built
    }

    private static func buildAnchor(_ pattern: String) -> Anchor {
        if !pattern.contains("*") && !pattern.contains("\\") { return Anchor(literal: pattern, regex: nil) }
        var out = "(?s)"
        let text = pattern as NSString
        var index = 0
        while index < text.length {
            let ch = text.substring(with: NSRange(location: index, length: 1))
            if ch == "\\" && index + 1 < text.length {
                out += NSRegularExpression.escapedPattern(for: text.substring(with: NSRange(location: index + 1, length: 1)))
                index += 2
                continue
            }
            if ch == "*" {
                out += ".*?" // 惰性：一个字段仅一个通配符
                index += 1
                continue
            }
            out += NSRegularExpression.escapedPattern(for: ch)
            index += 1
        }
        if let regex = try? NSRegularExpression(pattern: out) { return Anchor(literal: nil, regex: regex) }
        return Anchor(literal: unescape(pattern), regex: nil)
    }

    /// 从 `offset` 起找锚点，返回 `(内容起点, 匹配结束点)`；找不到返回 `(-1, -1)`。
    private static func matchStartFrom(_ anchor: Anchor, _ source: String, _ offset: Int) -> (Int, Int) {
        let text = source as NSString
        if offset > text.length { return (-1, -1) }
        let sub = text.substring(from: offset) as NSString
        if let literal = anchor.literal {
            if literal.isEmpty { return (-1, -1) }
            let range = sub.range(of: literal)
            if range.location == NSNotFound { return (-1, -1) }
            return (offset + range.location, offset + range.location + range.length)
        }
        guard let regex = anchor.regex else { return (-1, -1) }
        let range = regex.firstMatch(in: sub as String, options: [], range: NSRange(location: 0, length: sub.length))?.range
        guard let match = range, match.location != NSNotFound else { return (-1, -1) }
        return (offset + match.location, offset + match.location + match.length)
    }

    private static func matchStart(_ anchor: Anchor, _ source: String) -> Int {
        matchStartFrom(anchor, source, 0).1
    }

    /// 锚点在 source 中首次出现的起点；找不到返回 -1。
    private static func matchEnd(_ anchor: Anchor, _ source: String) -> Int {
        let text = source as NSString
        if let literal = anchor.literal {
            if literal.isEmpty { return -1 }
            let range = text.range(of: literal)
            return range.location == NSNotFound ? -1 : range.location
        }
        guard let regex = anchor.regex else { return -1 }
        let match = regex.firstMatch(in: source, options: [], range: NSRange(location: 0, length: text.length))
        guard let range = match?.range, range.location != NSNotFound else { return -1 }
        return range.location
    }

    // MARK: - 步骤

    /// 从 token 尾部剥出 `[修饰符]` 列表，返回剩余字面与修饰符。
    static func trimModifier(_ token: String) -> (String, [Step]) {
        var mods: [Step] = []
        var work = token
        while true {
            if !work.hasSuffix("]") { break }
            var open = matchBracket(work)
            if open < 0 { break }
            let workText = work as NSString
            let body = workText.substring(with: NSRange(location: open + 1, length: workText.length - 1 - (open + 1)))
            let colon = firstIndex(of: [":", "："], in: body)
            var word = body
            var payload = ""
            if colon >= 0 {
                let bodyText = body as NSString
                word = bodyText.substring(to: colon)
                payload = bodyText.substring(from: colon + 1)
            }
            word = word.trimmingCharacters(in: .whitespaces)
            if !modifiers.contains(word) { break }
            var mod = mods.isEmpty ? Step() : mods[0].clone()
            switch word {
            case "包含":
                mod.contains.append(contentsOf: splitList(payload))
            case "不包含":
                mod.notContains.append(contentsOf: splitList(payload))
            case "替换":
                for pair in payload.split(separator: "#", omittingEmptySubsequences: false).map(String.init) {
                    let pairText = pair as NSString
                    let at = pairText.range(of: ">>")
                    if at.location != NSNotFound {
                        mod.replaces.append((pairText.substring(to: at.location), pairText.substring(from: at.location + 2)))
                    }
                }
            case "序号", "含序号":
                if let number = Int(payload.trimmingCharacters(in: .whitespaces)), number >= 1 { mod.index = number }
            case "排序":
                for item in splitUnescaped(payload, ">") {
                    let keyword = item.trimmingCharacters(in: .whitespaces)
                    if !keyword.isEmpty { mod.order.append(keyword) }
                }
            default:
                // [右截] 等未支持项：保留字面，不再剥
                mod.index = -1
                open = -1
            }
            if open < 0 { break }
            work = (work as NSString).substring(to: open).trimmingCharacters(in: .whitespaces)
            mods.insert(mod, at: 0)
        }
        return (work, mods)
    }

    /// 把「数组/列表」形态的 pattern 拆成截取步骤链：`A&&B&&C&&D` → `(A,B)`、`(C,D)`。
    static func parseSteps(_ pattern: String) -> [Step] {
        let parts = splitUnescaped(pattern, "&&")
        if parts.count == 1 { return [] } // 无 && 的单 token 不构成截取指令
        var steps: [Step] = []
        var index = 0
        while index < parts.count {
            let (startToken, startMods) = trimModifier(parts[index].trimmingCharacters(in: .whitespaces))
            var end = ""
            var endMods: [Step] = []
            if index + 1 < parts.count {
                let pair = trimModifier(parts[index + 1].trimmingCharacters(in: .whitespaces))
                end = pair.0
                endMods = pair.1
            }
            var step = Step(start: unescape(startToken), end: unescape(end))
            if !startMods.isEmpty {
                step = startMods[0].clone()
                step.start = unescape(startToken)
                step.end = unescape(end)
                if let extra = endMods.first {
                    step.contains.append(contentsOf: extra.contains)
                    step.notContains.append(contentsOf: extra.notContains)
                    step.replaces.append(contentsOf: extra.replaces)
                    step.order.append(contentsOf: extra.order)
                    if extra.index != 0 && step.index == 0 { step.index = extra.index }
                }
            } else if !endMods.isEmpty {
                step = endMods[0].clone()
                step.start = unescape(startToken)
                step.end = unescape(end)
            }
            steps.append(step)
            index += 2
        }
        return steps
    }

    /// 按 `+` 切分，跳过 `[修饰符]` 内部与被转义的 `+`；没有可切分的顶层 `+` 返回 nil。
    static func splitTopLevelPlus(_ pattern: String) -> [String]? {
        let text = pattern as NSString
        var out: [String] = []
        let current = NSMutableString()
        var depth = 0
        var hasPlus = false
        var index = 0
        while index < text.length {
            let ch = text.substring(with: NSRange(location: index, length: 1))
            if ch == "\\" && index + 1 < text.length {
                current.append(text.substring(with: NSRange(location: index, length: 2)))
                index += 2
                continue
            }
            if ch == "[" { depth += 1 }
            if ch == "]" && depth > 0 { depth -= 1 }
            if ch == "+" && depth == 0 {
                out.append(current as String)
                current.setString("")
                hasPlus = true
                index += 1
                continue
            }
            current.append(ch)
            index += 1
        }
        if !hasPlus { return nil }
        out.append(current as String)
        return out
    }

    /// `+` 拼接：含 `&&` 的段按截取求值，不含的段按字面量（单引号包裹的段也是字面量）。
    private static func concatCut(_ source: String, _ pattern: String) -> String? {
        if !pattern.contains("+") { return nil }
        guard let segments = splitTopLevelPlus(pattern), segments.count >= 2 else { return nil }
        let fromJson = jsonLikely(source)
        var hasCut = false
        for segment in segments where segment.contains("&&") || (fromJson && isJsonPattern(segment.trimmingCharacters(in: .whitespaces))) {
            hasCut = true
        }
        if !hasCut { return nil }
        var out = ""
        for raw in segments {
            let segment = raw.trimmingCharacters(in: .whitespaces)
            if segment.isEmpty { continue }
            if segment.count >= 2 && segment.hasPrefix("'") && segment.hasSuffix("'") {
                out += String(segment.dropFirst().dropLast())
                continue
            }
            if segment.contains("&&") {
                out += cutOnce(source, segment)
            } else if fromJson && isJsonPattern(segment) {
                out += jsonStringValue(source, segment)
            } else {
                out += unescape(segment)
            }
        }
        return out
    }

    /// 按 pattern 在 source 上截取第一段；`||` 多组依次尝试，全失败返回空串。
    static func cutOnce(_ source: String, _ pattern: String) -> String {
        if source.isEmpty || pattern.isEmpty { return "" }
        if pattern.hasPrefix("p:") || pattern.hasPrefix("jsoup:") {
            return XbpqSelect.firstString(html: source, pattern: pattern)
        }
        // 二次截取填 "Base64"：整段只解码。
        if pattern.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("Base64") == .orderedSame {
            return decodeBase64Segment(source)
        }
        // Base64(a&&b)：截取结果再 Base64 解码。
        if let inner = base64Wrapper(pattern) { return decodeBase64Segment(cutOnce(source, inner)) }
        if let value = concatCut(source, pattern), !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return value
        }
        if isJsonPattern(pattern) && jsonLikely(source) { return jsonStringValue(source, pattern) }
        // 不使用 && 的字段值是「指定字符串」（固定标题/线路标题等）。
        if !isJsonPattern(pattern), splitUnescaped(pattern, "&&").count == 1,
           !pattern.replacingOccurrences(of: "\\||", with: "").contains("||") {
            return unescape(pattern.trimmingCharacters(in: .whitespaces))
        }
        for part in splitUnescaped(pattern, "||") {
            let steps = parseSteps(part)
            if steps.isEmpty { continue }
            var segment = source
            var ok = true
            for step in steps {
                let applied = applyStepOnce(segment, step)
                segment = applied.0
                ok = applied.1
                if !ok { break }
            }
            if ok && !segment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return segment }
        }
        return ""
    }

    private static func applyStepOnce(_ source: String, _ step: Step) -> (String, Bool) {
        if step.start.isEmpty && step.end.isEmpty { return (source, true) }
        var rest = source
        if !step.start.isEmpty {
            let position = matchStart(anchor(step.start), rest)
            if position < 0 { return ("", false) }
            rest = (rest as NSString).substring(from: position)
        }
        if !step.end.isEmpty {
            let index = matchEnd(anchor(step.end), rest)
            if index < 0 { return ("", false) }
            rest = (rest as NSString).substring(to: index)
        }
        return (finishSegment(rest, step), true)
    }

    private static func finishSegment(_ segment0: String, _ step: Step) -> String {
        var segment = segment0
        if step.index > 0 {
            let matches = splitNumbered(segment)
            if step.index <= matches.count { segment = matches[step.index - 1] }
        }
        for word in step.contains where !segment.contains(word) { return "" }
        for word in step.notContains where segment.contains(word) { return "" }
        for (before, after) in step.replaces { segment = segment.replacingOccurrences(of: before, with: after) }
        return segment.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `[含序号:n]` 语义：按换行/Tab 切分取第 n 段。
    private static func splitNumbered(_ segment: String) -> [String] {
        segment.split(whereSeparator: { $0 == "\n" || $0 == "\t" }).map(String.init).filter { !$0.isEmpty }
    }

    // MARK: - 列表迭代

    /// 按数组 pattern 迭代抽取全部条目；`j:` 走 JSON 路径数组。
    static func list(_ source: String, _ pattern: String) -> [String] {
        if source.isEmpty || pattern.isEmpty { return [] }
        if pattern.hasPrefix("j:") && jsonLikely(source) { return jsonArrayItems(source, pattern) }
        for part in splitUnescaped(pattern, "||") {
            let steps = parseSteps(part)
            if steps.isEmpty { continue }
            let first = steps[0]
            var items: [String] = []
            var rest = source
            while true {
                let scanned = applyStepScan(rest, first)
                if !scanned.2 { break }
                var segment = scanned.0
                if steps.count > 1 {
                    for step in steps.dropFirst() {
                        let applied = applyStepOnce(segment, step)
                        segment = applied.0
                        if !applied.1 {
                            segment = ""
                            break
                        }
                    }
                }
                if !segment.isEmpty { items.append(segment) }
                if scanned.1 >= (rest as NSString).length { break }
                rest = (rest as NSString).substring(from: scanned.1)
            }
            if !items.isEmpty { return first.order.isEmpty ? items : orderItems(items, first.order) }
        }
        return []
    }

    /// 按 `[排序:a>b>c]` 的关键词优先级重排（稳定插入排序，与 Go 一致）。
    static func orderItems(_ items: [String], _ order: [String]) -> [String] {
        func rank(_ item: String) -> Int {
            for (index, keyword) in order.enumerated() where item.contains(keyword) { return index }
            return order.count
        }
        var out = items
        for i in 1..<max(out.count, 1) {
            var j = i
            while j > 0 && rank(out[j]) < rank(out[j - 1]) {
                out.swapAt(j, j - 1)
                j -= 1
            }
        }
        return out
    }

    /// 找第一个 `start&&end` 段：返回 `(段内容, 消费到的偏移, 是否找到)`。
    /// start 截不出内容时自动跳到下一个 start 继续。
    private static func applyStepScan(_ source: String, _ step: Step) -> (String, Int, Bool) {
        if step.start.isEmpty { return ("", 0, false) }
        let startAnchor = anchor(step.start)
        let endAnchor = anchor(step.end)
        let text = source as NSString
        var offset = 0
        while offset <= text.length {
            let matched = matchStartFrom(startAnchor, source, offset)
            let contentStart = matched.0
            let matchEndOffset = matched.1
            if matchEndOffset < 0 { return ("", 0, false) }
            var body = text.substring(from: matchEndOffset)
            var stop = text.length
            if !step.end.isEmpty {
                let endIndex = matchEnd(endAnchor, body)
                if endIndex < 0 {
                    if contentStart + 1 <= offset { break }
                    offset = contentStart + 1
                    continue
                }
                body = (body as NSString).substring(to: endIndex)
                stop = matchEndOffset + endIndex
            }
            let segment = finishSegment(body, step)
            if segment.isEmpty {
                if contentStart + 1 <= offset { break }
                offset = contentStart + 1
                continue
            }
            return (segment, stop, true)
        }
        return ("", 0, false)
    }

    /// 单步扫描的对外入口（跳转播放链接的候选提取用）。
    static func scanStep(_ source: String, _ step: Step) -> (String, Int, Bool) { applyStepScan(source, step) }

    // MARK: - 小工具

    private static func firstIndex(of needles: [String], in text: String) -> Int {
        let host = text as NSString
        var best = -1
        for needle in needles {
            let range = host.range(of: needle)
            if range.location != NSNotFound && (best < 0 || range.location < best) { best = range.location }
        }
        return best
    }
}
