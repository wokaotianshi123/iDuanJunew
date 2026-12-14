import Foundation

/// XBPQ 的 `p:` / `jsoup:` 选择器子集，落在 iOS 的 libxml2 文档（`HTMLSession`）上。
///
/// Android 用 jsoup，这里用 SDK 自带的 libxml2 + `CSSXPath`（`STV/Plugins/PluginHTML.swift`），
/// 语义按 `XbpqCut.kt` 的可选子集对齐：`tag.class#id[attr=val]` 空格式后代链，
/// `[attr]` 表示「取该属性」（只在最后一个片段生效），`[包含:x,y]` / `[不包含:x,y]` 过滤文本。
enum XbpqSelect {

    struct Selector {
        let css: String
        let attribute: String
        let contains: [String]
        let notContains: [String]
    }

    struct Part {
        var tag = ""
        var classes: [String] = []
        var id = ""
        var attrs: [(String, String)] = []
        var attribute = ""
    }

    // MARK: - 解析

    static func parse(_ pattern: String) -> Selector? {
        var body: String
        if pattern.hasPrefix("p:") {
            body = String(pattern.dropFirst(2))
        } else if pattern.hasPrefix("jsoup:") {
            body = String(pattern.dropFirst(6))
        } else {
            return nil
        }
        var contains: [String] = []
        var notContains: [String] = []
        while body.hasSuffix("]") {
            let open = XbpqCut.matchBracket(body)
            if open < 0 { break }
            let inner = (body as NSString).substring(with: NSRange(location: open + 1, length: (body as NSString).length - 1 - (open + 1)))
            let colon = inner.firstIndex { $0 == ":" || $0 == "：" }
            let word = (colon.map { String(inner[inner.startIndex..<$0]) } ?? inner).trimmingCharacters(in: .whitespaces)
            let payload = colon.map { String(inner[inner.index(after: $0)...]) } ?? ""
            if word == "包含" {
                contains.append(contentsOf: XbpqCut.splitList(payload))
                body = (body as NSString).substring(to: open).trimmingCharacters(in: .whitespaces)
                continue
            }
            if word == "不包含" {
                notContains.append(contentsOf: XbpqCut.splitList(payload))
                body = (body as NSString).substring(to: open).trimmingCharacters(in: .whitespaces)
                continue
            }
            break
        }
        let tokens = body.split(whereSeparator: { $0 == " " || $0 == ">" || $0 == "+" }).map(String.init).filter { !$0.isEmpty }
        if tokens.isEmpty { return nil }
        var parts: [Part] = []
        for token in tokens {
            guard let part = parsePart(token) else { return nil }
            parts.append(part)
        }
        guard var target = parts.last else { return nil }
        // 最后一个片段的 `[attr]` 是取值属性，不参与匹配。
        target.attribute = parts.last?.attribute ?? ""
        parts[parts.count - 1] = target
        let css = parts.map(cssText).joined(separator: " ")
        return Selector(css: css, attribute: target.attribute, contains: contains, notContains: notContains)
    }

    private static func parsePart(_ token: String) -> Part? {
        var part = Part()
        var brackets: [String] = []
        var base = ""
        let text = token as NSString
        var index = 0
        while index < text.length {
            if text.substring(with: NSRange(location: index, length: 1)) == "[" {
                let close = text.range(of: "]", options: [], range: NSRange(location: index, length: text.length - index))
                if close.location == NSNotFound { return nil }
                brackets.append(text.substring(with: NSRange(location: index + 1, length: close.location - index - 1)))
                index = close.location + 1
                continue
            }
            base += text.substring(with: NSRange(location: index, length: 1))
            index += 1
        }
        var name = base
        if let dot = name.firstIndex(of: ".") {
            for className in name[name.index(after: dot)...].split(separator: ".") where !className.isEmpty {
                part.classes.append(String(className))
            }
            name = String(name[name.startIndex..<dot])
        }
        if let hash = name.firstIndex(of: "#") {
            if name.distance(from: name.startIndex, to: hash) + 1 < name.count {
                part.id = String(name[name.index(after: hash)...])
            }
            name = String(name[name.startIndex..<hash])
        }
        if !name.isEmpty { part.tag = name.lowercased() }
        for bracket in brackets {
            if bracket.isEmpty { continue }
            if bracket.contains("=") || bracket.contains("`") {
                let trimmed = bracket.trimmingCharacters(in: CharacterSet(charactersIn: "`"))
                let equals = trimmed.firstIndex(of: "=")
                let key = equals.map { String(trimmed[trimmed.startIndex..<$0]) } ?? trimmed
                let value = equals.map {
                    String(trimmed[trimmed.index(after: $0)...]).trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                } ?? ""
                part.attrs.append((key.trimmingCharacters(in: .whitespaces).lowercased(), value))
                continue
            }
            part.attribute = bracket
        }
        return part
    }

    private static func cssText(_ part: Part) -> String {
        var out = part.tag.isEmpty ? "*" : part.tag
        out += part.classes.map { "." + $0 }.joined()
        if !part.id.isEmpty { out += "#" + part.id }
        for (key, value) in part.attrs {
            if value.isEmpty {
                out += "[\(key)]"
            } else if value.contains("\"") {
                out += "[\(key)='\(value)']"
            } else {
                out += "[\(key)=\"\(value)\"]"
            }
        }
        return out
    }

    // MARK: - 取值

    static func strings(html: String, pattern: String) -> [String] {
        guard let selector = parse(pattern) else { return [] }
        let session = HTMLSession()
        defer { session.reset() }
        guard let doc = try? session.parse(html) else { return [] }
        let nodes = (try? session.select(doc, selector.css, first: false)) ?? []
        return nodes.compactMap { extract($0, session: session, selector: selector) }
    }

    static func firstString(html: String, pattern: String) -> String {
        strings(html: html, pattern: pattern).first ?? ""
    }

    /// 选择器命中的节点 id（列表层 `p:` 数组用它保留节点，条目字段才能按节点范围取）。
    static func elements(in scope: Int, session: HTMLSession, pattern: String) -> [Int] {
        guard let selector = parse(pattern) else { return [] }
        let nodes = (try? session.select(scope, selector.css, first: false)) ?? []
        guard !selector.contains.isEmpty || !selector.notContains.isEmpty else { return nodes }
        return nodes.filter { node in
            let text = (try? session.text(node)) ?? ""
            for word in selector.contains where !text.contains(word) { return false }
            for word in selector.notContains where text.contains(word) { return false }
            return true
        }
    }

    /// 在**条目节点**内执行选择器：条目外回落整页，取值仍取第一个命中节点。
    static func value(in scope: Int, session: HTMLSession, document: Int?, pattern: String) -> String {
        guard let selector = parse(pattern) else { return "" }
        var nodes = (try? session.select(scope, selector.css, first: false)) ?? []
        if nodes.isEmpty, let doc = document {
            nodes = (try? session.select(doc, selector.css, first: false)) ?? []
        }
        for node in nodes {
            if let value = extract(node, session: session, selector: selector) { return value }
        }
        return ""
    }

    private static func extract(_ node: Int, session: HTMLSession, selector: Selector) -> String? {
        let value: String
        if !selector.attribute.isEmpty {
            value = (try? session.attr(node, selector.attribute))?.trimmingCharacters(in: .whitespaces) ?? ""
        } else {
            value = (try? session.text(node)) ?? ""
        }
        for word in selector.contains where !value.contains(word) { return nil }
        for word in selector.notContains where value.contains(word) { return nil }
        return value
    }
}
