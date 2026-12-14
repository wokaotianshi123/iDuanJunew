import Foundation

/// 宽松 JSON 读取：等价于 org.json `JSONTokener.nextValue()` 的「只吃掉第一个值」语义。
///
/// Android 侧用 `JSONTokener` 解析页面里夹带的 JSON（`body.indexOf("[{")` 之后的那段），
/// 尾部往往还有 `</script>` 之类的残留；`JSONSerialization` 要求整串合法，所以这里先按
/// 括号配对切出第一个完整值再交给它。
enum JSONValue {

    static func parsePrefix(_ text: String) -> Any? {
        let chars = Array(text)
        var index = 0
        while index < chars.count, chars[index].isWhitespace { index += 1 }
        guard index < chars.count else { return nil }
        let start = index
        let end: Int
        switch chars[index] {
        case "{", "[":
            guard let close = matchingEnd(chars, from: index) else { return nil }
            end = close + 1
        case "\"":
            guard let close = stringEnd(chars, from: index) else { return nil }
            end = close + 1
        default:
            var cursor = index
            while cursor < chars.count, !",}] \n\r\t".contains(chars[cursor]) { cursor += 1 }
            end = cursor
        }
        let literal = String(chars[start..<end])
        guard let data = literal.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    static func object(_ text: String) -> [String: Any]? {
        parsePrefix(text) as? [String: Any]
    }

    static func array(_ text: String) -> [Any]? {
        parsePrefix(text) as? [Any]
    }

    /// 从 `from`（必须是 `{` 或 `[`）找到配对的结束下标；跳过字符串与转义。
    private static func matchingEnd(_ chars: [Character], from: Int) -> Int? {
        var depth = 0
        var index = from
        while index < chars.count {
            let ch = chars[index]
            if ch == "\"" {
                guard let close = stringEnd(chars, from: index) else { return nil }
                index = close + 1
                continue
            }
            if ch == "{" || ch == "[" {
                depth += 1
            } else if ch == "}" || ch == "]" {
                depth -= 1
                if depth == 0 { return index }
            }
            index += 1
        }
        return nil
    }

    /// 从 `from`（必须是 `"`）找到字符串结束的引号下标。
    private static func stringEnd(_ chars: [Character], from: Int) -> Int? {
        var index = from + 1
        while index < chars.count {
            if chars[index] == "\\" {
                index += 2
                continue
            }
            if chars[index] == "\"" { return index }
            index += 1
        }
        return nil
    }
}
