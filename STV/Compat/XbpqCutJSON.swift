import Foundation

// MARK: - JSON 路径 / Base64 / 文本

extension XbpqCut {

    // MARK: JSON 路径

    private static func lookupFold(_ node: [String: Any], _ key: String) -> (Bool, Any?) {
        if let value = node[key] { return (true, value) }
        for (name, value) in node where name.caseInsensitiveCompare(key) == .orderedSame { return (true, value) }
        return (false, nil)
    }

    /// 拆 `list[0]` → key=`list`, index=`0`。
    private static func cutSegment(_ segment: String) -> (String, String, Bool) {
        let text = segment as NSString
        let open = text.range(of: "[").location
        if open == NSNotFound { return (segment, "", false) }
        let close = text.range(of: "]", options: .backwards).location
        if close == NSNotFound || close <= open { return (segment, "", false) }
        return (text.substring(to: open), text.substring(with: NSRange(location: open + 1, length: close - open - 1)), true)
    }

    private static func clamp(_ value: Int, _ low: Int, _ high: Int) -> Int {
        min(max(value, low), high)
    }

    /// 对数组应用下标/切片（0-based）：`""`/`*` → 全部；`n` → 第 n 个；`a,` → 自 a 起；`a-b`/`a:b` → `[a,b)`。
    private static func applyIndex(_ value: Any?, _ expression0: String) -> Any? {
        guard let array = value as? [Any] else { return value }
        let expression = expression0.trimmingCharacters(in: .whitespaces)
        if expression.isEmpty || expression == "*" { return array }
        if let raw = Int(expression) {
            var index = raw
            if index < 0 { index += array.count }
            if index < 0 || index >= array.count { return NSNull() }
            return array[index]
        }
        if let separator = expression.firstIndex(where: { $0 == "-" || $0 == ":" || $0 == "," }) {
            let left = String(expression[expression.startIndex..<separator]).trimmingCharacters(in: .whitespaces)
            let right = String(expression[expression.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
            var start = 0
            var end = array.count
            if !left.isEmpty, let value = Int(left) { start = clamp(value, 0, array.count) }
            if !right.isEmpty, let value = Int(right) { end = clamp(value, 0, array.count) }
            if start >= end { return [Any]() }
            return Array(array[start..<end])
        }
        return array
    }

    /// 按 json 路径取值；取不到返回 `NSNull()`。
    static func jsonPathValue(_ source: String, _ rawPath: String) -> Any {
        var path = rawPath.trimmingCharacters(in: .whitespaces)
        if path.hasPrefix("$") { path = String(path.dropFirst()) }
        if path.hasPrefix("j:") { path = String(path.dropFirst(2)) }
        if source.isEmpty || path.isEmpty { return NSNull() }
        guard var current = XbpqRule.decode(source) else { return NSNull() }
        for segment in path.split(separator: ".", omittingEmptySubsequences: false).map(String.init) {
            let parsed = cutSegment(segment)
            let key = parsed.0
            if !key.isEmpty {
                if let node = current as? [String: Any] {
                    let (found, value) = lookupFold(node, key)
                    if !found { return NSNull() }
                    current = value ?? NSNull()
                } else if let array = current as? [Any] {
                    // 数组上直接取键：对每个元素取键；全取不到则视为对数组本身继续。
                    var picked: [Any] = []
                    for item in array {
                        guard let one = item as? [String: Any] else { continue }
                        let (found, value) = lookupFold(one, key)
                        if found { picked.append(value ?? NSNull()) }
                    }
                    if picked.isEmpty { continue }
                    current = picked
                    continue
                } else {
                    return NSNull()
                }
            }
            if parsed.2 { current = applyIndex(current, parsed.1) ?? NSNull() }
        }
        return current
    }

    static func jsonStringValue(_ source: String, _ path: String) -> String {
        let value = jsonPathValue(source, path)
        return value is NSNull ? "" : XbpqRule.stringValue(value)
    }

    /// 路径取到的对象/数组序列化回 JSON 文本（二次截取缩小范围用）。
    static func jsonPathRaw(_ source: String, _ path: String) -> String {
        let value = jsonPathValue(source, path)
        if value is NSNull { return "" }
        if let text = value as? String { return text }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return XbpqRule.stringValue(value)
    }

    /// 路径迭代：数组逐元素序列化；对象返回单条。
    static func jsonArrayItems(_ source: String, _ path: String) -> [String] {
        let value = jsonPathValue(source, path)
        if value is NSNull { return [] }
        guard let array = value as? [Any] else {
            return [JSONSerialization.isValidJSONObject(value) ? jsonPathRaw(source, path) : XbpqRule.stringValue(value)]
        }
        return array.map { item -> String in
            if let text = item as? String { return text }
            if JSONSerialization.isValidJSONObject(item),
               let data = try? JSONSerialization.data(withJSONObject: item, options: [.fragmentsAllowed]),
               let text = String(data: data, encoding: .utf8) {
                return text
            }
            return XbpqRule.stringValue(item)
        }
    }

    /// source 是否是 JSON 文档（首个非空白字符为 `{` / `[`）。
    static func jsonLikely(_ source: String) -> Bool {
        for ch in source {
            if ch == " " || ch == "\n" || ch == "\r" || ch == "\t" { continue }
            return ch == "{" || ch == "["
        }
        return false
    }

    /// pattern 是否是 json 模式（`j:` / `$` 前缀，或纯点路径）。
    static func isJsonPattern(_ pattern: String) -> Bool {
        if pattern.isEmpty { return false }
        if pattern.hasPrefix("j:") || pattern.hasPrefix("$") { return true }
        if pattern.contains("&") || pattern.contains("\"") || pattern.contains("'") || pattern.contains(" ") { return false }
        if pattern.contains("://") { return false }
        if !pattern.contains(".") { return false }
        for ch in pattern {
            if ch == "[" || ch == "]" { continue }
            if ch == "_" || ch == "." || ch.isASCII && (ch.isLetter || ch.isNumber) { continue }
            return false
        }
        return true
    }

    // MARK: Base64

    /// Base64 解码（失败或含 NUL 返回原串）。
    static func decodeBase64Segment(_ source: String) -> String {
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return text }
        let padding = (4 - text.count % 4) % 4
        let padded = text + String(repeating: "=", count: padding)
        guard let data = Data(base64Encoded: padded, options: []) else { return text }
        if data.contains(0) { return text }
        return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
    }

    /// 识别 `Base64(inner)` 形态。
    static func base64Wrapper(_ pattern: String) -> String? {
        let text = pattern.trimmingCharacters(in: .whitespaces)
        if !text.lowercased().hasPrefix("base64(") || !text.hasSuffix(")") { return nil }
        let start = text.index(text.startIndex, offsetBy: "Base64(".count)
        let end = text.index(before: text.endIndex)
        return String(text[start..<end])
    }

    // MARK: 文本

    /// 去标签、解实体、折空白（列表标题/副标题/分集标题都走它）。
    static func cleanText(_ value: String) -> String {
        var text = value.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
        text = text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&#13;", with: "")
            .replacingOccurrences(of: "\t", with: " ")
        return text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}
