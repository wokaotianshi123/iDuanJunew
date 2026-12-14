import Foundation

/// XBPQ 规则（TVBox 爬虫 JSON）的字段表、请求头集合与内置模板。
///
/// 与 Android `core/compat/XbpqRule.kt`、Go 侧车 `provider_xbpq.go`
/// （`xbpqRule` / `parseXBPQRule` / `xbpqRenderURL`）逐函数对齐。规则是用户原样贴进来的，
/// 字段名归一化、别名顺序、模板家族的合并顺序任何一处漂移都会直接变成
/// 「分类空 / 列表 0 条 / 分集塌成 1 集」。
struct XbpqRule {

    private(set) var fields: [String: String]
    private(set) var order: [String]

    init(fields: [String: String], order: [String]) {
        self.fields = fields
        self.order = order
    }

    /// 依次尝试多个字段名，返回第一个非空值（字段名会先归一化）。
    func field(_ names: String...) -> String {
        for name in names {
            let key = XbpqRule.normalizeKey(name)
            if let value = fields[key], !value.isEmpty { return value }
        }
        return ""
    }

    /// 主页地址：`主页url` 缺省时按 `分类url` 推导（实测 61% 的源不写主页）。
    ///
    /// 推导要**保留路径**：MacCMS 站点根在 `/index.php/...`，只取 host 会让列表/详情的相对
    /// 路径解析全错（与 Go `xbpqRule.homeURL` 同行为）。
    func homeUrl() -> String {
        var value = field("主页url", "首页url", "请求")
        if value.isEmpty {
            for alt in ["分类url", "分类Url", "搜索url"] {
                let category = field(alt)
                if category.hasPrefix("http") {
                    value = category
                    break
                }
            }
        }
        if value.isEmpty { return "" }
        if !value.contains("://") { value = "https://" + value }
        guard let schemeEnd = value.range(of: "://") else { return "" }
        let scheme = value[value.startIndex..<schemeEnd.lowerBound].lowercased()
        if scheme != "http" && scheme != "https" { return "" }
        let rest = String(value[schemeEnd.upperBound...])
        let cut = rest.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" }
        let authority = cut.map { String(rest[rest.startIndex..<$0]) } ?? rest
        if authority.isEmpty { return "" }
        let tail = cut.map { String(rest[$0...]) } ?? ""
        var path = tail
        if let q = path.firstIndex(of: "?") { path = String(path[path.startIndex..<q]) }
        if let h = path.firstIndex(of: "#") { path = String(path[path.startIndex..<h]) }
        while path.hasSuffix("/") { path.removeLast() }
        return scheme + "://" + authority + path
    }

    /// 规则自带的 UA（`请求头` 字段里抠 `user-agent`）；非法就返回空串，交给宿主默认值。
    func userAgent() -> String {
        var value = field("请求头", "User-Agent", "UA")
        if value.isEmpty { return "" }
        let lower = value.lowercased()
        if let range = lower.range(of: "user-agent") {
            let offset = lower.distance(from: lower.startIndex, to: range.lowerBound) + "user-agent".count
            value = String(value.dropFirst(offset)).trimmingCharacters(in: .whitespaces)
            var rest = Substring(value)
            while let first = rest.first, "$:：= \t".contains(first) { rest = rest.dropFirst() }
            value = String(rest)
            let parts = value.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            if parts.count == 1 { value = parts[0] }
        }
        if value.isEmpty || value.count > 240 { return "" }
        if value.contains("\r") || value.contains("\n") || value.contains("\u{0}") { return "" }
        return value
    }

    /// 站点级附加头（`头部集合` / `请求头集合` / `Headers`）。
    func headerSet() -> [String: String] {
        XbpqRule.parseHeaderSet(field("头部集合", "请求头集合", "Headers"))
    }

    /// 播放阶段附加头：站点级 + `播放请求头`，后者覆盖前者。
    func playHeaderSet() -> [String: String] {
        let site = headerSet()
        let play = XbpqRule.parseHeaderSet(field("播放请求头", "播放头部集合"))
        if site.isEmpty && play.isEmpty { return [:] }
        var merged = site
        for (key, value) in play { merged[key] = value }
        return merged
    }

    /// `分类url` 形态 → 补齐内置模板缺失字段（不覆盖已写字段，幂等）。
    ///
    /// 家族按「专用 → 通用」排序，命中的家族**依次合并**（不 break），后面的家族只补缺口。
    mutating func applyTemplate() {
        if let applied = fields["模板已套用"], !applied.isEmpty { return }
        let category = field("分类url", "分类Url")
        if category.isEmpty { return }
        for family in XbpqRule.families {
            guard family.match.firstMatch(in: category) != nil else { continue }
            let origin = XbpqRule.hostOrigin(category)
            for (rawKey, rawValue) in family.fields {
                let key = XbpqRule.normalizeKey(rawKey)
                var value = rawValue
                if value.contains("{host}") {
                    if origin.isEmpty { continue }
                    value = value.replacingOccurrences(of: "{host}", with: origin)
                }
                let current = fields[key] ?? ""
                if current.trimmingCharacters(in: .whitespaces).isEmpty {
                    fields[key] = value
                    order.append(key)
                }
            }
        }
        fields["模板已套用"] = "1"
    }

    /// 供导出与自检使用：规则里的全部字段（归一化键）。
    func keys() -> [String] { order }
}

// MARK: - 解析与工具

extension XbpqRule {

    /// 与 `customSourceMaxBytes` 同值：超过 256KB 的文本不可能是爬虫规则。
    static let maxTextBytes = 256 * 1024

    /// 字段名归一化：全角方括号转半角、去掉所有空白。
    static func normalizeKey(_ key: String) -> String {
        key.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "〔", with: "[")
            .replacingOccurrences(of: "〕", with: "]")
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\t", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
    }

    static func normalizeValue(_ value: String) -> String {
        value.replacingOccurrences(of: "〔", with: "[")
            .replacingOccurrences(of: "〕", with: "]")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// JSON 标量 → 规则里的字符串值（浮点整数值不带 `.0`，与 Go 的精度格式一致）。
    static func stringValue(_ value: Any?) -> String {
        guard let value else { return "" }
        if value is NSNull { return "" }
        if let text = value as? String { return text }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            let double = number.doubleValue
            if double.truncatingRemainder(dividingBy: 1) == 0, abs(double) < 9.0e18 {
                return String(number.int64Value)
            }
            return String(double)
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return String(describing: value)
    }

    /// 解析爬虫 JSON 文本。兼容形态：整体对象、`[{对象}]` 数组、`@long-text` 拼接片段、尾部多余逗号。
    static func parse(_ text: String) -> XbpqRule? {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.isEmpty || body.utf8.count > maxTextBytes { return nil }
        if let longTextAt = body.range(of: "@long-text:") {
            let head = trimTrailingComma(String(body[body.startIndex..<longTextAt.lowerBound]))
            let tail = String(body[longTextAt.lowerBound...])
            if decode(head) is [String: Any] {
                let embedded = extractLongText(tail)
                if !embedded.isEmpty, let merged = mergeLongText(head, embedded), !merged.isEmpty {
                    body = merged
                }
            }
        }
        var decoded = decode(body)
        if decoded == nil { decoded = decode(trimTrailingComma(body)) }
        guard let root = decoded else { return nil }
        var fields: [String: String] = [:]
        var order: [String] = []
        func collect(_ node: [String: Any]) {
            for (key, value) in node {
                let normalized = normalizeKey(key)
                if normalized.isEmpty { continue }
                if fields[normalized] == nil { order.append(normalized) }
                fields[normalized] = normalizeValue(stringValue(value))
            }
        }
        if let object = root as? [String: Any] {
            collect(object)
        } else if let array = root as? [Any] {
            for item in array {
                if let object = item as? [String: Any] { collect(object) }
            }
        } else {
            return nil
        }
        if ["主页url", "首页url", "请求", "分类url", "分类Url"].allSatisfy({ (fields[$0] ?? "").isEmpty }) {
            return nil // 不是 XBPQ 爬虫 JSON
        }
        var rule = XbpqRule(fields: fields, order: order)
        rule.applyTemplate()
        return rule
    }

    /// 去尾逗号（爬虫导出里很常见），反复替换到稳定。
    static func trimTrailingComma(_ text: String) -> String {
        let pattern = ",\\s*([}\\]])"
        var current = text
        while true {
            let cleaned = current.replacingOccurrences(of: pattern, with: "$1", options: .regularExpression)
            if cleaned == current { return current }
            current = cleaned
        }
    }

    /// 解析任意 JSON 值（等价于 `JSONTokener.nextValue()`：允许尾部有残留内容）。
    static func decode(_ text: String) -> Any? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if let value = JSONValue.parsePrefix(trimmed) { return value }
        guard let data = trimmed.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    static func extractLongText(_ tail: String) -> String {
        let body = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = body.range(of: #"@long-text:\s*"((?:[^"\\]|\\.)*)"\s*;?\s*$"#, options: .regularExpression) else { return "" }
        let literal = String(body[match])
        guard let first = literal.firstIndex(of: "\""),
              let last = literal.lastIndex(of: "\""), first < last else { return "" }
        let inner = String(literal[literal.index(after: first)..<last])
        return unescapeJSONString(inner)
    }

    static func unescapeJSONString(_ text: String) -> String {
        let wrapped = "\"" + text + "\""
        guard let data = wrapped.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? String
        else { return "" }
        return value
    }

    static func mergeLongText(_ head: String, _ embedded: String) -> String? {
        guard let headNode = decode(head) as? [String: Any] else { return nil }
        guard let embeddedNode = decode(embedded) as? [String: Any] else { return head }
        var merged = headNode
        for (key, value) in embeddedNode where headNode[key] == nil { merged[key] = value }
        guard let data = try? JSONSerialization.data(withJSONObject: merged, options: [.fragmentsAllowed]) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// 从绝对地址提取 `scheme://host`；不是绝对地址返回空串。
    static func hostOrigin(_ address: String) -> String {
        guard let range = address.range(of: "://") else { return "" }
        let rest = String(address[range.upperBound...])
        let cut = rest.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" }
        let authority = cut.map { String(rest[rest.startIndex..<$0]) } ?? rest
        return String(address[address.startIndex..<range.upperBound]) + authority
    }

    /// `scheme://host[:port]` 里的 authority；不是绝对地址返回 nil。
    static func authorityOf(_ address: String) -> String? {
        guard let range = address.range(of: "://"), range.lowerBound > address.startIndex else { return nil }
        let rest = String(address[range.upperBound...])
        let cut = rest.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" }
        let authority = cut.map { String(rest[rest.startIndex..<$0]) } ?? rest
        return authority.isEmpty ? nil : authority
    }

    /// 填充占位符并把相对路径转绝对。
    ///
    /// 规则里的绝对域名与站源当前地址不一致时（镜像、换域名），以站源地址为准重写 host ——
    /// XBPQ 规则惯例「分类url 域名 = 主页url 域名」，重写只影响请求模板，不影响内容链接。
    static func renderUrl(_ template: String, base: String, values: [String: String]) -> String {
        var text = template.trimmingCharacters(in: .whitespacesAndNewlines)
        if let semicolon = text.range(of: ";;") { text = String(text[text.startIndex..<semicolon.lowerBound]) }
        for (key, value) in values { text = text.replacingOccurrences(of: "{\(key)}", with: value) }
        text = text.replacingOccurrences(of: "\t", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "" }
        if !text.hasPrefix("http") && !text.hasPrefix("//") {
            if !text.hasPrefix("/") { text = "/" + text }
            text = base + text
        }
        if text.hasPrefix("//") { text = "https:" + text }
        guard let host = authorityOf(text), let schemeRange = text.range(of: "://") else { return "" }
        if let baseHost = authorityOf(base), host != baseHost {
            let rest = String(text[schemeRange.upperBound...])
            let cut = rest.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" }
            let tail = cut.map { String(rest[$0...]) } ?? ""
            let scheme = base.contains("://")
                ? String(base[base.startIndex..<base.range(of: "://")!.lowerBound])
                : "https"
            text = scheme + "://" + baseHost + tail
        }
        return text
    }

    /// 清洗渲染后的空筛选段（`/area//id` → `/id`、`/year/.html` → `.html`、空 query 参数）。
    static func cleanEmptySegments(_ address: String) -> String {
        var text = address
        while let range = text.range(of: #"/[a-zA-Z][a-zA-Z0-9_]*//"#, options: .regularExpression) {
            text.replaceSubrange(range, with: "/")
        }
        while let range = text.range(of: #"/[a-zA-Z][a-zA-Z0-9_]*/(\.[a-zA-Z]{2,5}(?:\?|$))"#, options: .regularExpression) {
            let matched = String(text[range])
            let tail = matched.range(of: ".")
                .map { String(matched[$0.lowerBound...]) } ?? ""
            text.replaceSubrange(range, with: tail)
        }
        if let queryAt = text.firstIndex(of: "?") {
            let head = String(text[text.startIndex..<queryAt])
            let query = String(text[text.index(after: queryAt)...])
            var kept: [String] = []
            var dropped = false
            for pair in query.split(separator: "&", omittingEmptySubsequences: false).map(String.init) {
                if let equals = pair.firstIndex(of: "=") {
                    let value = String(pair[pair.index(after: equals)...])
                    let key = String(pair[pair.startIndex..<equals])
                    if value.isEmpty && !key.contains("{") {
                        dropped = true
                        continue
                    }
                }
                if !pair.isEmpty { kept.append(pair) }
            }
            if dropped {
                if kept.isEmpty { return head }
                return head + "?" + kept.joined(separator: "&")
            }
        }
        return text
    }

    /// 头名必须是合法 token（字母数字与 `-_`），用来在 `$ : =` 三种键值写法里挑对分隔符。
    static func validHeaderName(_ name: String) -> Bool {
        if name.isEmpty || name.count > 64 { return false }
        return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// `Key$Value#Key$Value`（分隔符兼容 `#` / 换行 / `||`，键值兼容 `$ ： : =`）。
    static func parseHeaderSet(_ raw: String) -> [String: String] {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return [:] }
        var headers: [String: String] = [:]
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "#")
            .replacingOccurrences(of: "\n", with: "#")
            .replacingOccurrences(of: "||", with: "#")
        for rawEntry in normalized.split(separator: "#", omittingEmptySubsequences: false) {
            let entry = rawEntry.trimmingCharacters(in: .whitespaces)
            if entry.isEmpty { continue }
            var name = ""
            var value = ""
            var found = false
            for separator in ["$", "：", ":", "="] {
                guard let at = entry.range(of: separator) else { continue }
                let head = String(entry[entry.startIndex..<at.lowerBound]).trimmingCharacters(in: .whitespaces)
                if !validHeaderName(head) { continue }
                name = head
                value = String(entry[at.upperBound...])
                found = true
                break
            }
            if !found { continue }
            name = name.trimmingCharacters(in: .whitespaces)
            value = value.trimmingCharacters(in: .whitespaces)
            if value.isEmpty || value.count > 2048 { continue }
            if value.contains("\r") || value.contains("\n") || value.contains("\u{0}") { continue }
            headers[canonicalHeaderKey(name)] = value
        }
        return headers
    }

    /// 大小写不敏感取某个头。
    static func headerValue(_ headers: [String: String], _ name: String) -> String {
        for (key, value) in headers where key.caseInsensitiveCompare(name) == .orderedSame { return value }
        return ""
    }

    /// 播放阶段 Referer：规则写了就用规则的，否则回落默认值。
    static func playReferer(_ rule: XbpqRule, fallback: String) -> String {
        let value = headerValue(rule.playHeaderSet(), "Referer")
        return value.isEmpty ? fallback : value
    }

    static func canonicalHeaderKey(_ name: String) -> String {
        name.split(separator: "-", omittingEmptySubsequences: false).map { part -> String in
            guard let first = part.first else { return "" }
            return String(first).uppercased() + part.dropFirst().lowercased()
        }.joined(separator: "-")
    }
}

// MARK: - 内置模板家族

extension XbpqRule {

    /// 一个 `分类url` 形态对应的默认字段集。
    struct Family {
        let match: NSRegularExpression
        let fields: [(String, String)]
    }

    static func family(_ pattern: String, _ pairs: [(String, String)]) -> Family {
        let regex = (try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]))
            ?? (try! NSRegularExpression(pattern: ".", options: []))
        return Family(match: regex, fields: pairs)
    }

    /// `&&` 截取串的多组备选（`||` 分隔）。
    static func cuts(_ parts: String...) -> String { parts.joined(separator: "||") }

    /// `name="&&"` 形态的属性截取。
    static func attr(_ name: String) -> String { name + #"="&&""# }

    /// 内置模板家族，按「专用 → 通用」排序（对齐 wrxbpq 的 `internal/xbpq/template.go`）。
    /// 已写字段一律不覆盖，后面的家族只补缺口；与 Go 侧车 `xbpqTemplateFamilies` 逐项同值。
    static let families: [Family] = [
        // 苹果CMS新版 mxone 皮肤：分类「目录 + index-{cateId}-{catePg}.html」，详情 /{dir}/{数字}.html，
        // 播放 /{dir}/play-{id}-{线}-{集}.html，列表条目 div class="module-item"。
        family(
            #"/index-(?:\{cateId\}|[0-9])[^/"]*\.html"#,
            [
                ("数组", cuts(
                    #"<div class="module-item"&&<div class="module-item""#,
                    #"class="module-item"><div class="module-item-cover"&&</div></div>"#,
                    #"<div class="module-item"&&</div></div>"#,
                    #"<li&&</li>"#
                )),
                ("标题", attr("title")),
                ("副标题", #"class="module-item-text">&&</div>"#),
                ("图片", cuts(#"data-src="&&""#, #"data-original="&&""#)),
                ("链接", attr("href")),
                ("播放数组", #"class="module-list module-player-list tab-list sort-list&&</div>"#),
                ("线路数组", #"class="module-list module-player-list tab-list sort-list&&</div>"#),
                ("播放列表", "</a>"),
                ("播放标题", "<span>&&</span>"),
                ("播放链接", attr("href")),
                ("搜索数组", #"<div class="module-search-item"&&<div class="video-info-main">"#),
                ("搜索标题", "<h3>&&</h3>"),
                ("搜索链接", #"video-serial" href="&&""#),
                ("搜索图片", #"data-src="&&""#),
            ]
        ),
        // MacCMS 自带 API（/api.php/provide/vod/）：列表层是 JSON，详情/播放仍走 HTML 详情页。
        family(
            #"api\.php/provide/vod|/provide/vod/?|ac=videolist"#,
            [
                ("数组", "j:list"),
                ("标题", "j:vod_name"),
                ("图片", "j:vod_pic"),
                ("副标题", "j:vod_remarks"),
                ("链接", "/index.php/vod/detail/id/+j:vod_id+.html"),
                ("详情url", "/index.php/vod/detail/id/{id}.html"),
                ("搜索url", "{host}/index.php/vod/search.html?wd={wd}"),
                ("播放数组", cuts(#"<ul class="stui-content__playlist&&</ul>"#, #"<ul class="myui-content__list&&</ul>"#)),
                ("播放列表", "<a"),
                ("播放标题", cuts(">&&</a>", ">&&<")),
                ("播放链接", attr("href")),
                ("跳转播放链接", #"var player_*"url":"&&""#),
            ]
        ),
        // 苹果CMS/MacCMS 家族：/index.php/vod/show|type|art/…、/vodshow/…、/list/{cateId}-{catePg}.html。
        family(
            #"/index\.php/(vod|art)/|/vod(show|type|play|detail)/|/list/(?:\{cateId\}|[0-9])[^/"]*\.html|vod-(?:list|play)-id-"#,
            [
                ("数组", cuts(
                    #"<a class="myui-vodlist__thumb&&</a>"#,
                    #"class="myui-vodlist__box&&</a>"#,
                    #"class="stui-vodlist__thumb&&</a>"#,
                    #"stui-vodlist__box">&&</div></div>"#,
                    #"hl-item-thumb hl-lazy"&&</a>"#,
                    "<a &&</a>[包含:module-poster-item module-item]",
                    #"<li class="col-md-6&&</li>"#,
                    "<li&&</li>"
                )),
                ("标题", cuts(attr("title"), attr("alt"))),
                ("图片", cuts(attr("data-original"), attr("data-src"), attr("src"))),
                ("副标题", cuts(
                    #"pic-text text-right">&&</span>"#,
                    #"class="remark">&&<"#,
                    #"module-item-text">&&</div>"#,
                    #"class="module-item-note">&&</div>"#
                )),
                ("链接", attr("href")),
                ("简介", cuts(
                    #"detail-content" style=*>&&</span>"#,
                    #"class="stui-content__detail&&</div>"#,
                    "简介：</em>&&",
                    #"class="module-info-intro-content&&</div>"#
                )),
                ("播放数组", cuts(
                    #"<ul class="stui-content__playlist&&</ul>"#,
                    #"<ul class="myui-content__list&&</ul>"#,
                    #"id="hl-plays-list"&&</ul>"#,
                    "mod play-list&&</ul",
                    #"class="play_box&&</div>"#,
                    #"class="module-play-list-content&&</div>"#
                )),
                // mxone 皮肤线路数组：每个 module-play-list-content 容器即一条线路，
                // 引擎按线路数组循环截取并以 $$$ 拼多线路（见 XbpqEngine.episodes）。
                ("线路数组", #"class="module-play-list-content&&</div>"#),
                // 播放列表是**分集分隔符**（字面 split），不是截取串：写 `<a&&</a>` 会切不中塌成 1 集。
                ("播放列表", "<a"),
                ("播放标题", cuts(">&&</a>", ">&&<", "<span>&&</span>")),
                ("播放链接", attr("href")),
                ("线路标题", cuts(
                    #"<h3 class="title">&&</h3>"#,
                    #"<span class="title">&&</span>"#,
                    "play_tit&&</",
                    #"data-name="&&""#
                )),
                // 聚类最高频跳转形态（带尾引号，单侧无尾锚会吃到页尾）。
                ("跳转播放链接", cuts(#"var player_*"url":"&&""#, #"player_aaaa_*"url":"&&""#)),
                ("搜索url", "{host}/index.php/vod/search.html?wd={wd}"),
                ("搜索数组", cuts(
                    #"<div class="module-card-item module-item&&<div class="module-card-item module-item"#,
                    #"class="stui-vodlist__thumb&&</a>"#,
                    "<li&&</li>"
                )),
                ("搜索标题", cuts(attr("title"), "<strong>&&</strong>", attr("alt"))),
                ("搜索链接", attr("href")),
                ("搜索图片", cuts(attr("data-original"), attr("data-src"))),
            ]
        ),
        // 短剧/路径式 CMS：/show/{id}-…html、/vs/、/vshow/、/type/{slug}/{pg}/、/fenlei/…。
        family(
            #"/(show|vs|vshow|screen|list|type|category|fenlei)/(?:\{cateId\}|[0-9a-z])"#,
            [
                ("数组", cuts(#"class="stui-vodlist__thumb&&</a>"#, "module-item&&</a>", "<li&&</li>")),
                ("标题", cuts(attr("title"), attr("alt"))),
                ("图片", cuts(attr("data-original"), attr("data-src"), attr("src"))),
                ("副标题", cuts(#"pic-text text-right">&&</span>"#, #"module-item-text">&&</div>"#)),
                ("链接", attr("href")),
                ("简介", cuts(#"detail-content" style=*>&&</span>"#, #"class="video-info&&</div>"#)),
                // 容器备选顺序与分隔符 `<li` 对齐：先 <li> 连排的 ul，再 <a> 连排的 div（靠分隔符自适应兜底）。
                ("播放数组", cuts(
                    #"<ul class="stui-content__playlist&&</ul>"#,
                    #"<ul class="myui-content__list&&</ul>"#,
                    #"<ul class="content-list&&</ul>"#,
                    #"class="module-play-list&&</div>"#
                )),
                ("播放列表", "<li"),
                ("播放标题", cuts(">&&</a>", ">&&<")),
                ("播放链接", attr("href")),
                ("线路标题", #"<h3 class="title">&&</h3>"#),
                ("跳转播放链接", #"var player_*"url":"&&""#),
            ]
        ),
        // 通用高频字段兜底：只补最稳的字段，绝不猜 数组/播放数组 这类站专属结构。
        family(
            ".",
            [
                ("标题", cuts(attr("title"), attr("alt"))),
                ("链接", attr("href")),
                ("图片", cuts(attr("data-original"), attr("data-src"), attr("src"))),
                ("播放标题", cuts(">&&</a>", ">&&<")),
                ("播放链接", attr("href")),
            ]
        ),
    ]
}
