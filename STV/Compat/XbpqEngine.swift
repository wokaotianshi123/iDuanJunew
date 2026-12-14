import Foundation

/// XBPQ 规则引擎（iOS）：`host.compat.xbpq` 的动作层。
///
/// 与 Android `core/compat/XbpqEngine.kt`、桌面 Go 侧车 `provider_xbpq.go` 逐动作对齐
/// （`xbpqCategories` / `xbpqCatalog` / `xbpqSearch` / `xbpqDetail` / `xbpqEpisodes` / `xbpqResolve*`）。
/// 规则解释全在 `XbpqRule` + `XbpqCut` 里，本类只做「抓页面 → 抽条目 → 组动作结果」。
///
/// 抓取走宿主注入的 `fetch`：复用插件的 `http.request`，域名白名单、UA、Cookie、限流、
/// Cloudflare 处理与 js 源完全一致 —— 规则引擎不允许自建 HTTP 通道，否则白名单形同虚设。
///
/// 与 Android 相同的三处端上简化：
/// 1. 不做多线路并发预解析（JS 适配器一次只要一条 stream）；
/// 2. macplus 加密串云端解析（`/static/player/<from>.js`）不移植，降级为整页直链嗅探；
/// 3. `p.` / `c1.` 密文目录名解码不移植，直链原样交给播放器。
final class XbpqEngine {

    /// `spec` 形如 `url` 或 `url;post;body`；返回值必须是**已按页面 charset 解码**的文本。
    typealias Fetch = (_ spec: String, _ referer: String, _ headers: [String: String]) throws -> String

    private let fetch: Fetch

    init(fetch: @escaping Fetch) {
        self.fetch = fetch
    }

    var available: Bool { true }

    func run(ruleText: String, name: String, payload: [String: Any]) throws -> Any {
        guard let rule = XbpqRule.parse(ruleText) else {
            throw PluginError.runtime(code: "E_XBPQ", message: "XBPQ 规则无法解析")
        }
        let sourceName = name.isEmpty ? "兼容源" : name
        let action = xbpqText(payload["action"])
        switch action {
        case "categories":
            return categories(rule)
        case "catalog":
            let query = xbpqText(payload["query"]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !query.isEmpty { return try search(rule, sourceName, query) }
            let page = xbpqInt(payload["page"]) ?? 1
            return try catalog(rule, sourceName, page: page, category: xbpqText(payload["category"]))
        case "detail":
            let drama = (payload["drama"] as? [String: Any]) ?? [:]
            return try detail(rule, sourceName, drama)
        case "resolve", "fallback", "selectRoute":
            return try resolve(rule, sourceName, payload)
        default:
            throw PluginError.runtime(code: "E_XBPQ", message: "不支持的动作：\(action)")
        }
    }

    // MARK: - 动作：分类

    private func categories(_ rule: XbpqRule) -> [String: Any] {
        let rows: [[String: Any]] = ruleCategories(rule).map { ["id": $0.0, "name": $0.1] }
        return ["class": rows, "categories": rows]
    }

    /// `分类` 字段：`name$id#name$id`（含 `主分类--子分类$id` 变体）。
    private func ruleCategories(_ rule: XbpqRule) -> [(String, String)] {
        let raw = rule.field("分类")
        if raw.isEmpty { return [] }
        var out: [(String, String)] = []
        var seen = Set<String>()
        func add(_ id: String, _ name: String) {
            guard !id.isEmpty, !name.isEmpty else { return }
            guard seen.insert(id).inserted else { return }
            out.append((id, name))
        }
        for line0 in raw.components(separatedBy: "||") {
            let line = line0.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line == "空" { continue }
            for entry in line.components(separatedBy: "#") {
                guard let dollar = entry.firstIndex(of: "$") else { continue }
                let name = XbpqCut.cleanText(String(entry[entry.startIndex..<dollar]))
                let id = String(entry[entry.index(after: dollar)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if let dash = name.range(of: "--") {
                    let main = String(name[name.startIndex..<dash.lowerBound])
                    let subName = String(name[dash.upperBound...])
                    if XbpqEngine.isCategoryId(main) {
                        // 子分类就地挂在主分类之后（面板分组顺序 = 规则书写顺序，不能攒到末尾）
                        if !subName.isEmpty { add(id, subName) }
                        continue
                    }
                }
                if XbpqEngine.isCategoryId(id) && !name.isEmpty { add(id, name) }
            }
        }
        return out
    }

    // MARK: - 动作：目录 / 搜索

    private func catalog(_ rule: XbpqRule, _ name: String, page: Int, category: String) throws -> [String: Any] {
        let base = try self.base(rule, name)
        let pageNo = page <= 0 ? 1 : page
        var categoryId = category.trimmingCharacters(in: .whitespacesAndNewlines)
        // `分类` 参数规范化：`/123.html` → `123`
        if let found = XbpqEngine.pageId(categoryId.hasPrefix("/") ? String(categoryId.dropFirst()) : categoryId) {
            categoryId = found
        }
        if categoryId.isEmpty { categoryId = ruleCategories(rule).first?.0 ?? "" }
        let pageUrl = categoryUrl(rule, base, categoryId, pageNo)
        if pageUrl.isEmpty { throw PluginError.runtime(code: "E_XBPQ", message: "规则缺少分类url") }
        let prefix = categoryId.isEmpty ? "" : "列表"
        let items = try extractItems(rule, base, pageUrl, prefix)
        if items.isEmpty {
            throw PluginError.runtime(code: "E_XBPQ", message: "规则未抽取到列表条目（\(mismatchHint(rule, prefix))）")
        }
        let dramas = itemsToCatalog(items, pageUrl, rule, prefix)
        if dramas.isEmpty { throw PluginError.runtime(code: "E_XBPQ", message: "规则抽取的条目缺少标题或链接") }
        return ["items": dramas, "hasMore": dramas.count >= XbpqEngine.pageFull]
    }

    private func categoryUrl(_ rule: XbpqRule, _ base: String, _ categoryId: String, _ page: Int) -> String {
        var template = rule.field("分类url", "分类Url")
        if template.isEmpty { return "" }
        let values: [String: String] = [
            "cateId": categoryId,
            "catePg": String(page),
            "handurl": base + "/",
            "limit": "20",
            "area": "", "class": "", "lang": "", "year": "", "letter": "", "by": "",
        ]
        if let hash = template.firstIndex(of: "#"), template.contains("二级") {
            template = String(template[template.startIndex..<hash])
        }
        return XbpqRule.cleanEmptySegments(XbpqRule.renderUrl(template, base: base, values: values))
    }

    private func search(_ rule: XbpqRule, _ name: String, _ query: String) throws -> [String: Any] {
        let base = try self.base(rule, name)
        let template = rule.field("搜索url", "搜索Url")
        if template.isEmpty { throw PluginError.runtime(code: "E_XBPQ", message: "规则缺少搜索url") }
        let encoded = XbpqEngine.urlEncode(query)
        let pathEscaped = encoded.replacingOccurrences(of: "+", with: "%20")
        let candidates = [
            template.replacingOccurrences(of: "{wd}", with: encoded),
            template.replacingOccurrences(of: "{wd}", with: pathEscaped),
        ]
        var lastError: PluginError?
        for candidate in candidates {
            let spec = splitSpec(candidate)
            if spec.address.isEmpty { continue }
            if spec.address.contains("{wd}") { continue }
            let pageUrl = XbpqRule.renderUrl(spec.address, base: base, values: ["wd": encoded])
            if pageUrl.isEmpty { continue }
            // `{wd}` 留在 query 里时 renderUrl 已替换；POST 体里的 `{wd}` 用原文。
            let body = (!spec.method.isEmpty && spec.body.contains("{wd}"))
                ? spec.body.replacingOccurrences(of: "{wd}", with: query)
                : spec.body
            let items: [Item]
            do {
                items = try extractItems(rule, base, composeSpec(pageUrl, spec.method, body), "搜索")
            } catch let error as PluginError {
                throw error
            } catch {
                throw PluginError.runtime(code: "E_XBPQ", message: error.localizedDescription)
            }
            if items.isEmpty {
                lastError = PluginError.runtime(code: "E_XBPQ", message: "搜索页未抽取到结果（\(mismatchHint(rule, "搜索"))）")
                continue
            }
            let dramas = itemsToCatalog(items, pageUrl, rule, "搜索")
            if dramas.isEmpty {
                lastError = PluginError.runtime(code: "E_XBPQ", message: "搜索结果的条目缺少标题或链接")
                continue
            }
            return ["items": dramas, "hasMore": dramas.count >= XbpqEngine.pageFull]
        }
        throw lastError ?? PluginError.runtime(code: "E_XBPQ", message: "搜索规则不可用")
    }

    private func itemsToCatalog(_ items: [Item], _ pageUrl: String, _ rule: XbpqRule, _ prefix: String) -> [[String: Any]] {
        let titlePattern = rule.field(prefix + "标题", "标题")
        let linkPattern = rule.field(prefix + "链接", "链接")
        let picturePattern = rule.field(prefix + "图片", "图片", "主图", "封面图")
        let remarkPattern = rule.field("副标题", prefix + "副标题", "备注")
        let numeric = !rule.field("详情url", "详情页url").isEmpty
        var out: [[String: Any]] = []
        out.reserveCapacity(items.count)
        for item in items {
            let title = XbpqCut.cleanText(itemField(item, titlePattern))
            let link = joinLink(pageUrl, itemField(item, linkPattern))
            if title.isEmpty || link.isEmpty || !link.hasPrefix("http") { continue }
            let id = idFromLink(link, numeric)
            let remark = XbpqCut.cleanText(itemField(item, remarkPattern))
            let cover = joinLink(pageUrl, itemField(item, picturePattern))
            out.append([
                "id": id,
                "sourceId": id,
                "title": title,
                "cover": cover,
                "remark": remark,
            ])
        }
        return out
    }

    // MARK: - 动作：详情

    private func detail(_ rule: XbpqRule, _ name: String, _ drama: [String: Any]) throws -> [String: Any] {
        let base = try self.base(rule, name)
        var sourceId = xbpqText(drama["sourceId"])
        if sourceId.isEmpty { sourceId = xbpqText(drama["id"]) }
        var pageUrl = linkFromId(sourceId)
        if pageUrl.isEmpty {
            pageUrl = XbpqRule.renderUrl(rule.field("详情url", "详情页url"), base: base, values: ["id": sourceId])
        }
        if pageUrl.isEmpty { pageUrl = detailCandidate(base, sourceId) }
        if pageUrl.isEmpty { throw PluginError.runtime(code: "E_XBPQ", message: "无法定位详情页地址") }
        let body = try fetch(pageUrl, base + "/", fetchHeaders(rule))
        if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw PluginError.runtime(code: "E_XBPQ", message: "详情页返回空内容")
        }
        let session = HTMLSession()
        let doc = ((try? session.parse(body)) ?? 0)
        let item = Item(text: body, node: 0, session: session, document: doc == 0 ? nil : doc)
        func pick(_ patterns: String...) -> String {
            for pattern in patterns where !pattern.isEmpty {
                let value = itemField(item, pattern)
                if !value.isEmpty { return XbpqCut.cleanText(value) }
            }
            return ""
        }

        // 详情标题优先用规则 `影片名称`（`标题` 字段是列表层语义，这里不借用）。
        var title = pick(rule.field("影片名称"), rule.field("name"))
        if title.isEmpty { title = pick("p:h1", "p:.title h1", "p:h2") }
        if title.isEmpty { title = XbpqCut.cleanText(firstHeading(session, doc)) }
        if title.isEmpty { title = xbpqText(drama["title"]) }

        var intro = pick(rule.field("简介"))
        if intro.isEmpty { intro = detailIntro(session, doc) }
        var cover = joinLink(pageUrl, itemField(item, rule.field("封面", "图片")))
        if cover.isEmpty { cover = detailCover(session, doc, pageUrl) }
        var category = pick(rule.field("类型"))
        if category.isEmpty { category = detailCategory(session, doc) }
        let remark = pick(rule.field("状态", "影片状态"))

        let episodes = self.episodes(body, pageUrl, rule)
        if episodes.isEmpty { throw PluginError.runtime(code: "E_XBPQ", message: "规则未解析到分集") }
        var chapters: [[String: Any]] = []
        var number = 0
        for episode in episodes {
            let link = joinLink(pageUrl, episode.url)
            if link.isEmpty { continue }
            number += 1
            let label = episode.title.isEmpty ? "第\(number)集" : episode.title
            chapters.append([
                "title": label,
                "name": label,
                "url": link,
                "pageUrl": link,
                "referer": base + "/",
                "number": number,
            ])
        }
        if chapters.isEmpty { throw PluginError.runtime(code: "E_XBPQ", message: "规则未解析到可播放分集") }
        let out: [String: Any] = [
            "id": sourceId,
            "sourceId": sourceId,
            "title": title,
            "cover": cover,
            "desc": intro,
            "intro": intro,
            "category": category,
            "remark": remark,
            "episodeCount": chapters.count,
        ]
        return ["drama": out, "chapters": chapters]
    }

    // MARK: - 动作：取流

    private func resolve(_ rule: XbpqRule, _ name: String, _ payload: [String: Any]) throws -> [String: Any] {
        let base = try self.base(rule, name)
        let chapter = (payload["chapter"] as? [String: Any]) ?? [:]
        let address = trimm(xbpqText(chapter["url"]))
        var pageUrl = trimm(xbpqText(chapter["pageUrl"]))
        if pageUrl.isEmpty { pageUrl = address }
        var referer = trimm(xbpqText(chapter["referer"]))
        if referer.isEmpty { referer = base + "/" }
        referer = XbpqRule.playReferer(rule, fallback: referer)
        let headers = fetchHeaders(rule)
        // 分集本身就是直链（不少接口型规则直接给 m3u8/mp4）：不再抓页面。
        if isHttpUrl(address) && looksLikeMedia(address) { return stream(address, referer, headers) }
        if pageUrl.isEmpty { throw PluginError.runtime(code: "E_XBPQ", message: "分集没有播放页地址") }
        var playHeaders = headers
        for (key, value) in rule.playHeaderSet() { playHeaders[key] = value }
        guard let resolved = try resolveOne(rule, pageUrl, referer, playHeaders) else {
            let label = trimm(xbpqText(chapter["title"]))
            throw PluginError.runtime(code: "E_XBPQ", message: (label.isEmpty ? name : label) + "未解析到播放地址")
        }
        return stream(resolved.1, resolved.0, playHeaders)
    }

    /// 单个播放页取直链，返回 `(交给播放器的 Referer, 直链)`。
    private func resolveOne(
        _ rule: XbpqRule,
        _ pageUrl: String,
        _ referer: String,
        _ headers: [String: String]
    ) throws -> (String, String)? {
        let body = try fetch(pageUrl, referer, headers)
        // 交给播放器的 Referer：规则指定优先，否则用播放页地址（CDN 只认有 Referer 的站）。
        let mediaReferer = XbpqRule.playReferer(rule, fallback: pageUrl)
        let jump = rule.field("跳转播放链接")
        if !jump.isEmpty {
            for candidate0 in jumpCandidates(body, jump) {
                // 模板里的跳转多为 JSON 字段（`var player_*"url":"&&"`），取出来是 `https:\/\/…`：
                // 必须先还原斜杠再拼绝对地址，否则会被当成相对路径拼成 `页面/https://…`。
                let unescaped = candidate0.replacingOccurrences(of: "\\/", with: "/")
                let candidate = normalizePlaybackUrl(joinLink(pageUrl, unescaped))
                if isHttpUrl(candidate) && looksLikeMedia(candidate) { return (mediaReferer, candidate) }
                if candidate.hasPrefix("http") && !looksLikeMedia(candidate) {
                    // 跳转到二级播放页：再取一次
                    guard let second = try? fetch(candidate, pageUrl, headers) else { continue }
                    let direct = normalizePlaybackUrl(jumpValue(second, jump))
                    if isHttpUrl(direct) { return (candidate, direct) }
                }
            }
        }
        let player = playerUrl(body)
        if !player.isEmpty {
            let normalized = normalizePlaybackUrl(player)
            if isHttpUrl(normalized) { return (mediaReferer, normalized) }
        }
        return nil
    }

    private func jumpValue(_ body: String, _ jump: String) -> String {
        let value = XbpqCut.cutOnce(body, jump)
        if value.isEmpty { return "" }
        if let cut = value.firstIndex(where: { $0 == "\r" || $0 == "\n" }) {
            return trimm(String(value[value.startIndex..<cut]))
        }
        return trimm(value)
    }

    private func jumpCandidates(_ body: String, _ jump: String) -> [String] {
        var out: [String] = []
        let primary = jumpValue(body, jump)
        if !primary.isEmpty { out.append(primary) }
        for part in XbpqCut.splitUnescaped(jump, "||") {
            let steps = XbpqCut.parseSteps(part)
            if steps.isEmpty { continue }
            let scanned = XbpqCut.scanStep(body, steps[0])
            let segment = scanned.0
            if scanned.2 && !segment.isEmpty && !segment.contains("\n") && !segment.contains(" ") {
                out.append(segment)
            }
        }
        var seen = Set<String>()
        return out.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// 播放页直链：`player_data` / `player_aaaa` → 常见 `$.url` / m3u8 正则 → iframe base64。
    private func playerUrl(_ body: String) -> String {
        let ns = body as NSString
        let full = NSRange(location: 0, length: ns.length)
        if let match = XbpqEngine.playerBlob.firstMatch(in: body, range: full), match.numberOfRanges > 1 {
            let blob = ns.substring(with: match.range(at: 1)).replacingOccurrences(of: "\\/", with: "/")
            if let node = JSONValue.parsePrefix(blob) as? [String: Any] {
                let raw = xbpqText(node["url"])
                if raw.lowercased().hasPrefix("http") { return raw }
            }
        }
        for pattern in XbpqEngine.playerFallbacks {
            guard let match = pattern.firstMatch(in: body, range: full), match.numberOfRanges > 1 else { continue }
            let value = ns.substring(with: match.range(at: 1))
            if !value.isEmpty { return value.replacingOccurrences(of: "\\/", with: "/") }
        }
        if let match = XbpqEngine.iframeBase64.firstMatch(in: body, range: full), match.numberOfRanges > 1 {
            if let value = decodeIframeUrl(ns.substring(with: match.range(at: 1))) { return value }
        }
        return ""
    }

    private func decodeIframeUrl(_ raw: String) -> String? {
        let padded = raw + String(repeating: "=", count: (4 - raw.count % 4) % 4)
        guard let data = Data(base64Encoded: padded, options: [.ignoreUnknownCharacters]) else { return nil }
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for candidate in text.components(separatedBy: ",") {
            let value = trimm(candidate)
            if value.lowercased().hasPrefix("http") { return value }
        }
        return nil
    }

    // MARK: - 列表抽取

    private struct Item {
        let text: String
        /// `HTMLSession` 的节点 id（1 起）；0 表示纯文本条目，没有节点范围。
        let node: Int
        let session: HTMLSession?
        /// 整页节点：条目内选择器没命中时回落到整页（与 jsoup `doc.select` 语义一致）。
        let document: Int?
    }

    private struct Episode {
        let title: String
        let url: String
    }

    private func extractItems(_ rule: XbpqRule, _ base: String, _ pageUrl: String, _ prefix: String) throws -> [Item] {
        var body = try fetch(pageUrl, base + "/", fetchHeaders(rule))
        if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw PluginError.runtime(code: "E_XBPQ", message: "站点返回空页面")
        }
        let arrayPattern = rule.field(prefix + "数组", "数组")
        // json 模式数组：二次截取先按路径缩小，数组按路径迭代元素。
        if arrayPattern.hasPrefix("j:") {
            let region = rule.field(prefix + "二次截取", "二次截取")
            if region.hasPrefix("j:") {
                let scoped = XbpqCut.jsonPathRaw(body, region)
                if !scoped.isEmpty { body = scoped }
            }
            let rows = XbpqCut.jsonArrayItems(body, arrayPattern).map { jsonItem($0) }
            if !rows.isEmpty { return rows }
        }
        if arrayPattern.isEmpty { return jsonList(body) }
        var session = HTMLSession()
        var doc = ((try? session.parse(body)) ?? 0)
        if arrayPattern.hasPrefix("p:") || arrayPattern.hasPrefix("jsoup:") {
            let nodes = XbpqSelect.elements(in: doc, session: session, pattern: arrayPattern)
            return nodes.map { node in
                let markup = (try? session.html(node, outer: true)) ?? ""
                return Item(text: markup, node: node, session: session, document: doc == 0 ? nil : doc)
            }
        }
        // 截掉 [列表] 之外的部分：二次截取先行
        let region = rule.field(prefix + "二次截取", "二次截取")
        if !region.isEmpty {
            let cut = XbpqCut.cutOnce(body, region)
            if !cut.isEmpty {
                body = cut
                session = HTMLSession()
                doc = ((try? session.parse(body)) ?? 0)
            }
        }
        let scope = doc == 0 ? nil : doc
        var items = XbpqCut.list(body, arrayPattern).map {
            Item(text: $0, node: 0, session: session, document: scope)
        }
        if items.isEmpty {
            // 通用兜底：主数组截不到时试通用容器，救回未覆盖的站点结构。
            for fallback in XbpqEngine.fallbackArrays {
                let extra = XbpqCut.list(body, fallback)
                if !extra.isEmpty {
                    items = extra.map { Item(text: $0, node: 0, session: session, document: scope) }
                    break
                }
            }
        }
        if items.isEmpty { return jsonList(body) }
        return items
    }

    /// 页面里嵌着 MacCMS 风格 JSON（`vod_name`/`vod_id`…）时兜底直接解析。
    private func jsonList(_ body: String) -> [Item] {
        guard let start = body.range(of: "[{") else { return [] }
        guard let decoded = JSONValue.parsePrefix(String(body[start.lowerBound...])) else { return [] }
        var rows: [Any] = []
        if let array = decoded as? [Any] {
            rows = array
        } else if let object = decoded as? [String: Any] {
            for key in ["list", "data", "result", "rows"] {
                if let array = object[key] as? [Any] { rows = array; break }
            }
        }
        return rows.compactMap { $0 as? [String: Any] }.map { jsonItem(XbpqEngine.jsonText($0)) }
    }

    private func jsonItem(_ text: String) -> Item {
        Item(text: text, node: 0, session: nil, document: nil)
    }

    private func itemField(_ item: Item, _ pattern: String) -> String {
        if pattern.isEmpty || item.text.isEmpty { return "" }
        if pattern.hasPrefix("p:") || pattern.hasPrefix("jsoup:") {
            if item.node != 0, let session = item.session {
                return XbpqSelect.value(in: item.node, session: session, document: item.document, pattern: pattern)
            }
            return XbpqSelect.firstString(html: item.text, pattern: pattern)
        }
        // 形如 `"vod_name":"&&"` 的 JSON 字段截取
        if pattern.contains("\""), item.text.contains("{"), isJsonObject(item.text) {
            let value = jsonField(item.text, pattern)
            if !value.isEmpty { return value }
        }
        return XbpqCut.cutOnce(item.text, pattern)
    }

    private func jsonField(_ itemJson: String, _ pattern: String) -> String {
        guard let node = JSONValue.parsePrefix(itemJson) as? [String: Any] else { return "" }
        var key = XbpqCut.cutOnce(pattern, "\"&&\"")
        if key.isEmpty {
            key = pattern
                .replacingOccurrences(of: "\"", with: "")
                .replacingOccurrences(of: ":", with: "")
                .replacingOccurrences(of: "&&", with: "")
                .replacingOccurrences(of: "+", with: "")
                .trimmingCharacters(in: .whitespaces)
        }
        for (name, value) in node where trimm(name).caseInsensitiveCompare(key) == .orderedSame {
            return XbpqRule.stringValue(value)
        }
        return ""
    }

    private func isJsonObject(_ text: String) -> Bool {
        JSONValue.parsePrefix(text) is [String: Any]
    }

    // MARK: - 分集

    /// 播放串解析：`播放数组` → `$$$` 线路 → `#` 分集 → `标题$链接`。
    ///
    /// 写了 `线路数组` 时按该 pattern 循环截取线路容器再拼 `$$$`；否则退回单次截取。
    /// 返回「集数最多的那条线路」（与 API 链路同策略）。
    private func episodes(_ body: String, _ pageUrl: String, _ rule: XbpqRule) -> [Episode] {
        let arrayPattern = rule.field("播放数组")
        if arrayPattern.isEmpty { return [] }
        var raw = ""
        let routeArray = rule.field("线路数组")
        if !routeArray.isEmpty {
            let segments = XbpqCut.list(body, routeArray)
            if !segments.isEmpty { raw = segments.joined(separator: "$$$") }
        }
        if raw.isEmpty { raw = XbpqCut.cutOnce(body, arrayPattern) }
        if raw.isEmpty { return [] }
        raw = raw.replacingOccurrences(of: "\r\n", with: "#").replacingOccurrences(of: "\\/", with: "/")
        var listSplit = rule.field("播放列表")
        if listSplit.isEmpty || listSplit == "&&" { listSplit = "#" }
        let titlePattern = rule.field("播放标题")
        let linkPattern = rule.field("播放链接")

        func parseItems(_ group: String, _ separator: String) -> [Episode] {
            var entries: [Episode] = []
            for rawItem in group.components(separatedBy: separator) {
                let item = trimm(rawItem)
                if item.isEmpty { continue }
                var title = item
                var address = ""
                if let dollar = item.firstIndex(of: "$") {
                    title = String(item[item.startIndex..<dollar])
                    address = String(item[item.index(after: dollar)...])
                }
                if !titlePattern.isEmpty {
                    let cut = XbpqCut.cutOnce(item, titlePattern)
                    if !cut.isEmpty { title = cut }
                }
                if !linkPattern.isEmpty {
                    let cut = XbpqCut.cutOnce(item, linkPattern)
                    if !cut.isEmpty { address = cut }
                }
                if address.hasPrefix("$") { continue }
                address = normalizePlaybackUrl(address)
                title = XbpqCut.cleanText(title)
                if title.isEmpty && address.contains("://") { title = "第\(entries.count + 1)集" }
                if title.isEmpty || address.isEmpty { continue }
                entries.append(Episode(title: title, url: address))
            }
            return entries
        }

        var best: [Episode] = []
        for group0 in raw.components(separatedBy: "$$$") {
            let group = trimm(group0)
            if group.isEmpty { continue }
            var entries = parseItems(group, listSplit)
            // 分隔符自适应：模板给的唯一分隔符可能与该站容器不符 —— 典型是 <a> 连排却按 <li 切，
            // 整段会塌成 1 集。判据「只切出 ≤1 段、且段内 ≥2 个 href」，单集的电影页不会误触发。
            if entries.count <= 1 && countOf(group, "href=") >= 2 {
                let alternate = parseItems(group, "<a")
                if alternate.count > entries.count { entries = alternate }
            }
            if entries.count > best.count { best = entries }
        }
        var out: [Episode] = []
        for entry in best {
            let link = entry.url
            if link.isEmpty { continue }
            if !link.contains("://") && !link.hasPrefix("/") { continue }
            let resolved = link.hasPrefix("http") ? link : absolute(pageUrl, link)
            if resolved.isEmpty { continue }
            out.append(Episode(title: entry.title, url: resolved))
        }
        return out
    }

    // MARK: - URL / ID

    private func base(_ rule: XbpqRule, _ name: String) throws -> String {
        let value = rule.homeUrl()
        if value.isEmpty {
            throw PluginError.runtime(code: "E_XBPQ", message: "规则缺少主页url（\(name)）")
        }
        return value
    }

    private func fetchHeaders(_ rule: XbpqRule) -> [String: String] {
        var headers = rule.headerSet()
        let agent = rule.userAgent()
        if !agent.isEmpty && !headers.keys.contains(where: { $0.caseInsensitiveCompare("User-Agent") == .orderedSame }) {
            headers["User-Agent"] = agent
        }
        return headers
    }

    /// 处理「多线链接」风格的 `+` 拼接（字面量用引号包裹，其余段丢弃）。
    private func joinLink(_ pageUrl: String, _ raw0: String) -> String {
        var raw = trimm(raw0)
        if raw.isEmpty || raw.hasPrefix("$") { return "" }
        if raw.lowercased().hasPrefix("href=") { raw = String(raw.dropFirst("href=".count)) }
        if raw.contains("+") {
            raw = raw.components(separatedBy: "+")
                .filter { $0.count >= 2 && $0.hasPrefix("\"") && $0.hasSuffix("\"") }
                .map { String($0.dropFirst().dropLast()) }
                .joined()
        }
        if raw.isEmpty { return "" }
        return absolute(pageUrl, raw)
    }

    /// 从详情链接提取稳定 ID：规则给了 `详情url` 模板时提数字 ID，否则整个链接编码成 ID。
    private func idFromLink(_ link: String, _ numeric: Bool) -> String {
        if numeric {
            let id = numericIdFromLink(link)
            if !id.isEmpty { return id }
        }
        return "u" + XbpqEngine.urlEncode(link)
    }

    /// 还原 SourceID 对应的详情页 URL（`u` 前缀是整条链接）。
    private func linkFromId(_ id: String) -> String {
        if !id.hasPrefix("u") { return "" }
        let decoded = XbpqEngine.urlDecode(String(id.dropFirst()))
        return decoded.hasPrefix("http") ? decoded : ""
    }

    private func numericIdFromLink(_ link: String) -> String {
        var path = link
        if let scheme = path.range(of: "://") { path = String(path[scheme.upperBound...]) }
        if let slash = path.firstIndex(of: "/") {
            path = String(path[path.index(after: slash)...])
        } else {
            path = ""
        }
        if let q = path.firstIndex(of: "?") { path = String(path[path.startIndex..<q]) }
        if let h = path.firstIndex(of: "#") { path = String(path[path.startIndex..<h]) }

        let ns = path as NSString
        if let match = XbpqEngine.gluedId.firstMatch(in: path, range: NSRange(location: 0, length: ns.length)),
           match.numberOfRanges > 1 {
            return ns.substring(with: match.range(at: 1))
        }
        let parts = path.components(separatedBy: "/").filter { !$0.isEmpty }
        for index in parts.indices.reversed() {
            var candidate = parts[index]
            if candidate.hasSuffix(".html") { candidate.removeLast(5) }
            if XbpqEngine.isNumericId(candidate) { return candidate }
            if let dash = candidate.lastIndex(of: "-") {
                let tail = String(candidate[candidate.index(after: dash)...])
                if XbpqEngine.isNumericId(tail) { return tail }
            }
        }
        if let q = link.firstIndex(of: "?") {
            for pair in String(link[link.index(after: q)...]).components(separatedBy: "&") {
                let equal = pair.firstIndex(of: "=")
                let key = equal.map { String(pair[pair.startIndex..<$0]) } ?? pair
                let value = equal.map { String(pair[pair.index(after: $0)...]) } ?? ""
                if key == "id" && XbpqEngine.isNumericId(value) { return value }
            }
        }
        return ""
    }

    private func detailCandidate(_ base: String, _ sourceId: String) -> String {
        var id = numericIdFromLink(sourceId)
        if id.isEmpty && XbpqEngine.isNumericId(sourceId) { id = sourceId }
        if id.isEmpty { return "" }
        return base + "/index.php/vod/detail/id/\(id).html"
    }

    private struct Spec {
        let address: String
        let method: String
        let body: String
    }

    /// 解析 `url;post;body` / `url;get` 形态。
    private func splitSpec(_ raw0: String) -> Spec {
        let raw = trimm(raw0)
        if raw.isEmpty { return Spec(address: "", method: "", body: "") }
        let parts = raw.components(separatedBy: ";")
        let address = trimm(parts[0])
        if parts.count > 1 && trimm(parts[1]).caseInsensitiveCompare("post") == .orderedSame {
            let body = parts.count > 2 ? parts[2...].joined(separator: ";") : ""
            return Spec(address: address, method: "POST", body: body)
        }
        return Spec(address: address, method: "", body: "")
    }

    private func composeSpec(_ address: String, _ method: String, _ body: String) -> String {
        method.isEmpty ? address : address + ";" + method + ";" + body
    }

    private func absolute(_ baseUrl: String, _ reference: String) -> String {
        let ref = trimm(reference)
        if ref.isEmpty { return "" }
        if ref.hasPrefix("//") { return "https:" + ref }
        if ref.hasPrefix("http://") || ref.hasPrefix("https://") { return ref }
        let origin = baseUrl.hasSuffix("/") ? baseUrl : baseUrl + "/"
        let escaped = ref.replacingOccurrences(of: " ", with: "%20")
        if let baseURL = URL(string: origin), let resolved = URL(string: escaped, relativeTo: baseURL) {
            return resolved.absoluteString
        }
        return origin + (ref.hasPrefix("/") ? String(ref.dropFirst()) : ref)
    }

    private func normalizePlaybackUrl(_ raw0: String) -> String {
        let raw = trimm(raw0).replacingOccurrences(of: "\\/", with: "/")
        let junk = CharacterSet(charactersIn: ",\\;；，。")
        return trimm(raw.trimmingCharacters(in: junk))
    }

    private func stream(_ url: String, _ referer: String, _ headers: [String: String]) -> [String: Any] {
        var out = headers
        if !referer.isEmpty { out["Referer"] = referer }
        return ["url": url, "headers": out, "referer": referer]
    }

    private func isHttpUrl(_ url: String) -> Bool {
        let text = trimm(url)
        let lower = text.lowercased()
        if !lower.hasPrefix("http://") && !lower.hasPrefix("https://") { return false }
        return XbpqRule.authorityOf(text) != nil
    }

    private func looksLikeMedia(_ url: String) -> Bool {
        let lower = url.lowercased()
        return lower.contains(".m3u8") || lower.contains(".mp4") || lower.contains(".flv")
    }

    private func countOf(_ source: String, _ needle: String) -> Int {
        if needle.isEmpty { return 0 }
        var count = 0
        var start = source.startIndex
        while let found = source.range(of: needle, range: start..<source.endIndex) {
            count += 1
            start = found.upperBound
        }
        return count
    }

    private func mismatchHint(_ rule: XbpqRule, _ prefix: String) -> String {
        var pattern = trimm(rule.field(prefix + "数组", "数组"))
        if pattern.isEmpty { return "规则没有「\(prefix)数组」字段" }
        pattern = XbpqCut.cleanText(pattern)
        if pattern.count > 80 { pattern = String(pattern.prefix(80)) + "…" }
        return "数组「\(pattern)」没有匹配到站点结构"
    }

    // MARK: - 详情兜底

    private func firstHeading(_ session: HTMLSession, _ doc: Int) -> String {
        if doc == 0 { return "" }
        for tag in ["h1", "h2"] {
            guard let node = (try? session.select(doc, tag, first: true))?.first else { continue }
            let text = (try? session.text(node)) ?? ""
            if (2...60).contains(text.count) { return text }
        }
        return ""
    }

    private func detailIntro(_ session: HTMLSession, _ doc: Int) -> String {
        if doc == 0 { return "" }
        let selectors = [".detail-content", ".stui-content__detail", ".module-info-intro-content", ".video-info"]
        for selector in selectors {
            guard let node = (try? session.select(doc, selector, first: true))?.first else { continue }
            let text = XbpqCut.cleanText((try? session.text(node)) ?? "")
            if !text.isEmpty { return text }
        }
        for selector in ["meta[name=\"description\"]", "meta[property=\"og:description\"]"] {
            guard let node = (try? session.select(doc, selector, first: true))?.first else { continue }
            return XbpqCut.cleanText((try? session.attr(node, "content")) ?? "")
        }
        return ""
    }

    private func detailCover(_ session: HTMLSession, _ doc: Int, _ pageUrl: String) -> String {
        if doc == 0 { return "" }
        for selector in ["meta[property=\"og:image\"]", "meta[name=\"og:image\"]"] {
            guard let node = (try? session.select(doc, selector, first: true))?.first else { continue }
            let value = trimm((try? session.attr(node, "content")) ?? "")
            if !value.isEmpty { return absolute(pageUrl, value) }
        }
        for selector in ["img[data-original]", "img[data-src]", "img[src]"] {
            guard let node = (try? session.select(doc, selector, first: true))?.first else { continue }
            for attribute in ["data-original", "data-src", "src"] {
                let value = trimm((try? session.attr(node, attribute)) ?? "")
                if !value.isEmpty { return absolute(pageUrl, value) }
            }
        }
        return ""
    }

    private func detailCategory(_ session: HTMLSession, _ doc: Int) -> String {
        if doc == 0 { return "" }
        for selector in [".stui-content__detail .data", ".module-info-tag-link"] {
            guard let node = (try? session.select(doc, selector, first: true))?.first else { continue }
            return XbpqCut.cleanText((try? session.text(node)) ?? "")
        }
        return ""
    }

    // MARK: - 常量

    /// 一页抽满这么多条就认为还有下一页（规则源普遍每页 20+，8 是安全下界）。
    private static let pageFull = 8

    private static let fallbackArrays = [
        "<li&&</li>", "<a &&</a>", "<article&&</article>",
        "class=\"item\"&&</div>", "class=\"card\"&&</div>",
    ]

    /// 分类 ID 既收纯数字也收路径片段（`tv`、`/fenlei/1`）。
    private static func isCategoryId(_ text: String) -> Bool {
        let chars = Array(text)
        if chars.isEmpty || chars.count > 80 { return false }
        func allowed(_ character: Character) -> Bool {
            if !character.isASCII { return false }
            return character.isLetter || character.isNumber
                || character == "_" || character == "/" || character == "-"
        }
        guard allowed(chars[0]) else { return false }
        return chars.allSatisfy(allowed)
    }

    /// `分类` 参数规范化：`123` / `123.html` → `123`。
    private static func pageId(_ text0: String) -> String? {
        var text = text0
        if text.hasSuffix(".html") { text.removeLast(5) }
        if text.isEmpty || text.count > 6 { return nil }
        guard text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return text
    }

    private static func isNumericId(_ text: String) -> Bool {
        if text.isEmpty || text.count > 18 { return false }
        return text.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func urlEncode(_ text: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.*")
        let encoded = text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
        return encoded.replacingOccurrences(of: "%20", with: "+")
    }

    private static func urlDecode(_ text: String) -> String {
        let plus = text.replacingOccurrences(of: "+", with: " ")
        return plus.removingPercentEncoding ?? plus
    }

    private static func jsonText(_ object: [String: Any]) -> String {
        if !JSONSerialization.isValidJSONObject(object) { return "" }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed]) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// 播放页里的播放器对象（macplus 用 `player_data`，苹果CMS 用 `player_aaaa`）。
    private static let playerBlob = try! NSRegularExpression(
        pattern: "(?is)player_(?:aaaa|data)\\s*=\\s*(\\{.*?})\\s*(?:</script>|;|$)"
    )

    private static let playerFallbacks: [NSRegularExpression] = [
        try! NSRegularExpression(pattern: "(?i)\\$\\.url\\s*=\\s*\"([^\"]+)\""),
        try! NSRegularExpression(pattern: "(?i)\"url\"\\s*:\\s*\"([^\"]+\\.(?:m3u8|mp4)[^\"]*)\""),
        try! NSRegularExpression(pattern: "(?i)(https?://[^\\s\"'<>]+\\.(?:m3u8|mp4)[^\\s\"'<>]*)"),
    ]

    /// mxone 新版皮肤：`iframe src="…/url?url=<base64 m3u8>"`。
    private static let iframeBase64 = try! NSRegularExpression(
        pattern: "(?is)<iframe[^>]*?[?&]url=([A-Za-z0-9+/]{20,}={0,2})"
    )

    private static let gluedId = try! NSRegularExpression(
        pattern: "(?i)/(?:voddetail|detail|show|vod|drama|movie|tv|xs|vs)([1-9][0-9]{0,17})(?:[-./]|$)"
    )
}

// MARK: - 取值小工具（与 org.json 的 optString/optInt 语义对齐）

/// `JSONObject.optString`：缺失/null → 空串，标量按文本返回，容器不展开。
private func xbpqText(_ value: Any?) -> String {
    guard let value else { return "" }
    if value is NSNull { return "" }
    if let text = value as? String { return text }
    if let number = value as? NSNumber {
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
        let double = number.doubleValue
        if double == double.rounded(), abs(double) < 1e15 { return String(number.int64Value) }
        return String(double)
    }
    return ""
}

/// `JSONObject.optInt`：缺失/null/非数字 → nil。
private func xbpqInt(_ value: Any?) -> Int? {
    guard let value, !(value is NSNull) else { return nil }
    if let number = value as? NSNumber { return number.intValue }
    if let text = value as? String { return Int(text.trimmingCharacters(in: .whitespaces)) }
    return nil
}

private func trimm(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines)
}
