import Compression
import CoreFoundation
import CryptoKit
import Foundation

/// 统一格式探测（iOS / macOS 端）。
///
/// **这份文件是 `prototypes/guoapp-compat/dart/lib/compat_detect.dart` 的逐条移植**，
/// 判定顺序、阈值、键表、提示文案必须与该参考实现完全一致；对拍基准是
/// `docs/guoapp-compat/fixtures/detect_golden.json`（51 条，覆盖全部 carrier）。
///
/// 规则编号（本文件里的 `@T`/`@Z`/`@A`/`@J`/`@C`/`@P` 加两位数字）是四端共用的锚点：
/// 改规则要连编号一起改，否则 `bin/compat_audit.dart` 会报「规则序列不一致」。
///
/// 一处刻意的差异：`JSONSerialization` 与 Dart 的 `jsonDecode` 都比 `org.json`
/// 严格，四端在合法 JSON 上行为一致；畸形输入的处理以 Dart 为准。
enum Carrier: String {
    case moduleZip
    case moduleBundle
    case moduleIndex
    case moduleRepositories
    case moduleManifest
    case moduleScript
    case manifestOnly
    case xbpqRule
    case xbpqBatch
    case xbpqList
    case jsScript
    case jsSubscription
    case jsSubscriptionZip
    case pyScript
    case pySubscription
    case pySubscriptionZip
    /// HGhubX 源包（`hg.json` / `hghubx-src://` 口令）：manifest + code 装在一个 JSON 里。
    case hgxPackage
    case idjPlugin
    case idjSubscription
    case idjBackup
    case idjLegadoSource
    case tvbox
    case m3u
    case urlList
    case unknown

    /// 该载体产出哪类源；仓库/订阅本身不是源，归到它将要产出的类型。
    var kind: CompatKind {
        switch self {
        case .moduleZip, .moduleBundle, .moduleIndex, .moduleRepositories, .moduleManifest,
             .moduleScript, .manifestOnly:
            return .guoappModule
        case .xbpqRule, .xbpqBatch, .xbpqList:
            return .xbpq
        case .jsScript, .jsSubscription, .jsSubscriptionZip, .hgxPackage:
            return .js
        case .pyScript, .pySubscription, .pySubscriptionZip:
            return .py
        case .idjPlugin, .idjSubscription, .idjBackup, .idjLegadoSource, .tvbox, .m3u,
             .urlList, .unknown:
            return .none
        }
    }

    /// 该载体本身就是一个可直接安装的源吗（仓库/订阅要先展开）。
    var isDirectSource: Bool {
        switch self {
        case .moduleZip, .xbpqRule, .jsScript, .pyScript, .hgxPackage:
            return true
        default:
            return false
        }
    }

    /// 与 Dart `Carrier.code` 一致（rawValue 本身就是）。
    var code: String { rawValue }
}

enum CompatKind: String {
    case guoappModule
    case xbpq
    case js
    case py
    case none

    var code: String { rawValue }

    var label: String {
        switch self {
        case .guoappModule: return "小果模块"
        case .xbpq: return "XBPQ 规则"
        case .js: return "JS 沙箱源"
        case .py: return "PY 沙箱源"
        case .none: return "未识别"
        }
    }

    /// 入库时用的 ID 前缀（见 SPEC §3.1）。
    var prefix: String {
        switch self {
        case .guoappModule: return "guoapp:"
        case .xbpq: return "xbpq:"
        case .js: return "js:"
        case .py: return "py:"
        case .none: return ""
        }
    }
}

/// 探测结果。三端只依赖这里列出的字段，别各自加私货。
struct DetectResult: Equatable {
    var carrier: Carrier
    var reason: String
    var name: String = ""
    var sourceIds: [String] = []
    var score: Int = 0
    var entries: Int = 0

    var kind: CompatKind { carrier.kind }
    var ok: Bool { carrier != .unknown }
}

// 下面 6 组键表是四端必须逐字一致的判定数据。
// 审计工具（`bin/compat_audit.dart`）按 `@set` 标记跨语言对拍，改动必须四端同步。

// @set begin xbpqStrong
let xbpqStrongKeys: Set<String> = ["分类url", "分类Url", "分类", "播放数组", "数组", "跳转播放链接"]
// @set end

// @set begin xbpqWeak
let xbpqWeakKeys: Set<String> = [
    "主页url", "首页url", "标题", "链接", "列表图片", "搜索url", "详情url", "二次截取", "请求头",
    "类型", "线路数组", "播放列表", "播放标题", "播放链接",
]
// @set end

// @set begin xbpqVeto
let xbpqVetoKeys: Set<String> = ["bookSourceUrl", "ruleSearch", "bookSourceName"]
// @set end

// @set begin subscriptionContainer
let subscriptionContainerKeys: [String] = ["sources", "js", "scripts", "list", "data", "plugins", "urls"]
// @set end

// @set begin subscriptionUrl
let subscriptionUrlKeys: [String] = ["url", "address", "src", "path"]
// @set end

// @set begin subscriptionName
let subscriptionNameKeys: [String] = ["name", "title"]
// @set end

enum CompatDetect {

    // ---------------------------------------------------------------- 入口

    /// 统一入口：先给字节就给字节，否则按文本判。
    static func detect(text: String? = nil, bytes: [UInt8]? = nil, fileName: String = "") -> DetectResult {
        if let bytes, !bytes.isEmpty { return detectBytes(bytes, fileName: fileName) }
        if let text, !text.isEmpty { return detectText(text, fileName: fileName) }
        return DetectResult(carrier: .unknown, reason: "没有输入")
    }

    /// 文本输入探测。
    static func detectText(_ text: String, fileName: String = "") -> DetectResult {
        var body = text
        if body.hasPrefix("\u{FEFF}") { body.removeFirst() }
        body = body.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            // @T01
            return DetectResult(carrier: .unknown, reason: "内容为空")
        }
        if trimmed.hasPrefix("#EXTM3U") {
            // @T02
            return DetectResult(carrier: .m3u, reason: "以 #EXTM3U 开头")
        }
        if trimmed.hasPrefix("hghubx-src://") {
            // @T06
            let payload = String(trimmed.dropFirst("hghubx-src://".count))
            if let result = hgxFromShare(payload) { return result }
            return DetectResult(carrier: .unknown, reason: "HGhubX 口令解码后不是有效源包")
        }
        if looksLikeBareShare(trimmed) {
            // 裸 base64 可能只是随手粘贴的脚本/配置，解不动就走原来的判定，不能直接报错。
            if let result = hgxFromShare(trimmed) { return result }
        }
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            // @T03
            if let parsed = parseJsonLoose(trimmed) {
                return classifyJson(parsed, fileName: fileName)
            }
            // 看着像 JSON 但解析失败：可能是脚本里带了 JSON 字面量，继续按代码试。
        }
        if let code = classifyCode(trimmed, fileName: fileName) {
            // @T04
            return code
        }
        // @T05
        return classifyPlainLines(trimmed)
    }

    /// 字节输入（zip）探测。
    static func detectBytes(_ bytes: [UInt8], fileName: String = "") -> DetectResult {
        guard CompatZip.isZip(bytes) else {
            return detectText(String(decoding: bytes, as: UTF8.self), fileName: fileName)
        }
        let entries: [CompatZip.Entry]
        do {
            entries = try CompatZip.centralDirectory(bytes)
        } catch {
            return DetectResult(carrier: .unknown, reason: "压缩包损坏：\(error)")
        }
        if entries.isEmpty {
            return DetectResult(carrier: .unknown, reason: "空压缩包")
        }
        let names = entries.filter { !$0.isDir }.map { $0.name.replacingOccurrences(of: "\\", with: "/") }
        let lower = Set(names.map { $0.lowercased() })

        if lower.contains("backup.json") {
            // @Z01
            return DetectResult(carrier: .idjBackup, reason: "含 backup.json", entries: names.count)
        }

        if lower.contains("manifest.json") {
            let manifestBytes = CompatZip.readEntryByName(bytes, "manifest.json", entries: entries)
            let manifest = manifestBytes.flatMap { mapOrNil(parseJsonLoose(String(decoding: $0, as: UTF8.self))) }
            let hasMain = lower.contains("main.js")
            if let manifest {
                let idjMark = manifest["idj"] != nil || manifest["engine"] != nil
                    || manifest["script"] != nil || manifest["idjVersion"] != nil
                if idjMark {
                    // @Z02
                    return DetectResult(
                        carrier: .idjPlugin,
                        reason: "manifest 含 idj/engine/script 字段",
                        name: strOr(manifest, "name", ""),
                        sourceIds: idIfPresent(manifest, "id"),
                        score: 95,
                        entries: names.count
                    )
                }
                let hasId: Bool = {
                    guard let idValue = manifest["id"] else { return false }
                    return !(idValue is NSNull)
                }()
                if hasMain && hasId {
                    // @Z03
                    return DetectResult(
                        carrier: .moduleZip,
                        reason: "根目录 manifest.json + main.js，清单有 id",
                        name: strOr(manifest, "name", strOr(manifest, "id", "")),
                        sourceIds: idIfPresent(manifest, "id"),
                        score: 100,
                        entries: names.count
                    )
                }
                if !hasMain && hasId {
                    // @Z04 只有清单：可能是资源包，也可能漏了入口脚本。
                    return DetectResult(
                        carrier: .unknown,
                        reason: "清单有 id 但缺少 main.js",
                        name: strOr(manifest, "name", ""),
                        entries: names.count
                    )
                }
            }
        }

        if lower.contains("xiaoguo.json") {
            let hasPy = names.contains { $0.lowercased().hasSuffix(".py") }
            let hasJs = names.contains { $0.lowercased().hasSuffix(".js") }
            if hasPy && !hasJs {
                // @Z05
                return DetectResult(
                    carrier: .pySubscriptionZip,
                    reason: "含 xiaoguo.json 与 .py 脚本",
                    name: "xiaoguo.json",
                    entries: names.count
                )
            }
            // @Z06
            return DetectResult(
                carrier: .jsSubscriptionZip,
                reason: "含 xiaoguo.json 与 .js 脚本",
                name: "xiaoguo.json",
                entries: names.count
            )
        }

        if !names.isEmpty && names.allSatisfy({ $0.lowercased().hasSuffix(".zip") }) {
            // @Z07
            return DetectResult(carrier: .moduleBundle, reason: "成员全部是子 zip", name: fileName, entries: names.count)
        }

        // 必须按**去重后的子目录**计数：一个目录的 manifest.json 与 main.js 两个成员
        // 都会走到这里，逐条计数会把 2 个目录数成 4（与 Dart 参考实现不一致）。
        var folders: Set<String> = []
        for name in names {
            guard let cut = name.firstIndex(of: "/"), cut != name.startIndex else { continue }
            folders.insert(String(name[..<cut]))
        }
        var folderModules = 0
        for folder in folders {
            let lowered = folder.lowercased()
            if lower.contains("\(lowered)/manifest.json") && lower.contains("\(lowered)/main.js") {
                folderModules += 1
            }
        }
        if folderModules > 0 {
            // @Z08
            return DetectResult(
                carrier: .moduleBundle,
                reason: "一级子目录里含 manifest.json + main.js（\(folderModules) 个）",
                name: fileName,
                entries: names.count
            )
        }

        // @Z09
        return DetectResult(carrier: .unknown, reason: "zip 结构合法，但没有找到可导入的内容", entries: names.count)
    }

    // ---------------------------------------------------------------- JSON 分支

    private static let hgxIdPattern = try! NSRegularExpression(
        pattern: "^[a-z0-9][a-z0-9._-]{1,95}$"
    )
    private static let bareSharePattern = try! NSRegularExpression(
        pattern: "^[A-Za-z0-9+/\\-_=\\s]+$"
    )

    /// HGhubX 源包的结构判定（`hg.json` 本体）。
    ///
    /// 条件与 guoappxp 的 `HgxSourcePackage.tryParse` 一致：manifest 是对象且 id/name
    /// 非空、id 符合 `^[a-z0-9][a-z0-9._-]{1,95}$`、code 非空且不超过 256 KB。
    private static func hgxResultOf(_ map: [String: Any]) -> DetectResult? {
        guard let manifest = map["manifest"] as? [String: Any],
              let code = map["code"] as? String else { return nil }
        let id = (manifest["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (manifest["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if id.isEmpty || name.isEmpty { return nil }
        let range = NSRange(location: 0, length: (id as NSString).length)
        guard hgxIdPattern.firstMatch(in: id, options: [], range: range) != nil else { return nil }
        let body = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.isEmpty || body.utf8.count > 256 * 1024 { return nil }
        return DetectResult(
            carrier: .hgxPackage,
            reason: "HGhubX 源包（manifest + code）",
            name: name,
            entries: 1,
            score: 100
        )
    }

    private static func looksLikeBareShare(_ text: String) -> Bool {
        let count = text.utf8.count
        guard count >= 80, count <= 4 * 1024 * 1024 else { return false }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return bareSharePattern.firstMatch(in: text, options: [], range: range) != nil
    }

    /// 解分享口令：base64url（标准 base64 也认）→ 可选 gzip → JSON → 源包。
    private static func hgxFromShare(_ payload: String) -> DetectResult? {
        let compact = payload.filter { !$0.isWhitespace }
        var base64 = compact.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64.append("=") }
        guard var bytes = Data(base64Encoded: base64) else { return nil }
        if bytes.count > 8 * 1024 * 1024 { return nil }
        let raw = [UInt8](bytes)
        if raw.count > 2 && raw[0] == 0x1f && raw[1] == 0x8b {
            guard let unzipped = CompatZip.gunzip(raw) else { return nil }
            bytes = Data(unzipped)
        }
        guard let parsed = try? JSONSerialization.jsonObject(with: bytes),
              let map = parsed as? [String: Any] else { return nil }
        return hgxResultOf(map)
    }

    private static func classifyJson(_ parsed: Any, fileName: String) -> DetectResult {
        // @A01 Legado 书源（数组或单条）：带 bookSourceUrl/ruleSearch，交给小说模块，
        // 绝不允许被订阅规则吞掉（真实踩过：书源数组会命中订阅容器）。
        if looksLegado(parsed) {
            return DetectResult(
                carrier: .idjLegadoSource,
                reason: "Legado 书源（bookSourceUrl/ruleSearch）",
                name: fileName,
                score: 95,
                entries: parsed is [Any] ? (parsed as! [Any]).count : 1
            )
        }
        if let items = parsed as? [Any] {
            // @A02 订阅数组：必须至少一条带地址，否则不是订阅。
            let rows = subscriptionRowsOfArray(items)
            if !rows.isEmpty {
                if let result = subscriptionResult(rows, reason: "数组形态的订阅") { return result }
            }
            return DetectResult(carrier: .unknown, reason: "数组里没有可识别的条目")
        }
        guard let map = parsed as? [String: Any] else {
            return DetectResult(carrier: .unknown, reason: "JSON 根不是对象/数组")
        }

        // @A03 HGhubX 源包（`hg.json`）：manifest 与 code 装在同一个 JSON 里，本身就是源。
        // 必须先于 iDuanJu 插件包判定——两者都带 manifest，区别在于 HGX 带 `code` 而没有 `files`。
        if let result = hgxResultOf(map) { return result }

        // @J01 小果自定义源合集。
        if (map["format"] as? String) == "duanju-custom-sources", let sites = map["sites"] as? [Any] {
            return DetectResult(
                carrier: .xbpqBatch,
                reason: "format=duanju-custom-sources 且含 sites",
                name: fileName,
                sourceIds: xbpqIdsOf(sites),
                score: 100,
                entries: sites.count
            )
        }

        // @J02 iDuanJu 插件订阅。
        if map["plugins"] != nil || map["cms"] != nil {
            return DetectResult(
                carrier: .idjSubscription,
                reason: "顶层含 plugins / cms（iDuanJu 既有订阅）",
                name: strOr(map, "name", fileName),
                score: 100
            )
        }

        // @J03 iDuanJu 插件包（真实形态是 JSON 文本：{manifest,files} 或裸清单 + schema）。
        if looksIdjPluginJson(map) {
            let manifest = mapOrNil(map["manifest"])
            let idValue = manifest?["id"] ?? map["id"]
            return DetectResult(
                carrier: .idjPlugin,
                reason: "JSON 插件包：manifest+files / schema 以 idj 开头",
                name: manifest.map { strOr($0, "name", fileName) } ?? strOr(map, "name", fileName),
                sourceIds: idValue.map { [jsonText($0)] } ?? [],
                score: 95,
                entries: 1
            )
        }

        // @J04 在线仓库清单。
        if let modules = map["modules"] as? [Any], isJsonNumber(map["format"]) {
            let ids: [String] = modules.compactMap { row in
                mapOrNil(row).flatMap { $0["id"] }.map { jsonText($0) }
            }
            return DetectResult(
                carrier: .moduleIndex,
                reason: "format 为数字且含 modules 数组",
                name: "在线仓库清单",
                sourceIds: ids,
                score: 90,
                entries: modules.count
            )
        }

        // @J05 在线仓库配置。
        if let items = map["items"] as? [Any], map["sites"] == nil, map["plugins"] == nil, map["modules"] == nil {
            let looksRepo = !items.isEmpty && items.allSatisfy { row in
                guard let row = mapOrNil(row) else { return false }
                return row["name"] != nil && row["url"] != nil
            }
            if looksRepo {
                return DetectResult(
                    carrier: .moduleRepositories,
                    reason: "items 每项含 name + url（在线仓库配置）",
                    name: "在线仓库配置",
                    entries: items.count,
                    score: 60
                )
            }
        }

        // @J06 单条模块清单：能认出来，但不是可导入载体（缺 main.js，导入端必须提示）。
        if let id = map["id"], !(id is NSNull),
           map["hosts"] != nil || map["runtime"] != nil || map["capabilities"] != nil {
            return DetectResult(
                carrier: .manifestOnly,
                reason: "模块清单：需要与 main.js 一起打包成 zip 才能导入",
                name: strOr(map, "name", strOr(map, "id", "")),
                score: 30
            )
        }

        // @J07 单条规则：{name,url,rule}，rule 可为对象或字符串。
        if let rule = map["rule"], map["url"] != nil || map["urls"] != nil {
            if let ruleObj = mapOrNil(rule), xbpqScore(ruleObj) > 0 {
                return DetectResult(
                    carrier: .xbpqRule,
                    reason: "含 rule 对象且命中 XBPQ 特征键",
                    name: strOr(map, "name", fileName),
                    sourceIds: idIfPresent(map, "url").map { xbpqIdOf($0) },
                    score: 95
                )
            }
            if let ruleText = rule as? String, xbpqScore(parseJsonLoose(ruleText) ?? NSNull()) > 0 {
                return DetectResult(
                    carrier: .xbpqRule,
                    reason: "含 rule 字符串且解析出 XBPQ 特征键",
                    name: strOr(map, "name", fileName),
                    score: 95
                )
            }
        }

        // @J08 根对象直接带 XBPQ 特征键（≥2 分）。
        let directScore = xbpqScore(map)
        if directScore >= 2 {
            return DetectResult(
                carrier: .xbpqRule,
                reason: "根对象直接命中 XBPQ 特征键（score=\(directScore)）",
                name: strOr(map, "name", fileName),
                sourceIds: idIfPresent(map, "url").map { xbpqIdOf($0) },
                score: 80
            )
        }

        // @J09 TVBox 配置：sites 元素带 api/key/type，或含 lives/spider/parses/pingtai。
        if looksTvbox(map) {
            return DetectResult(
                carrier: .tvbox,
                reason: "TVBox 配置：sites/lives/spider/parses/pingtai",
                name: strOr(map, "name", "TVBox 配置"),
                score: 90,
                entries: (map["sites"] as? [Any])?.count ?? 0
            )
        }

        // @J10 订阅容器 / 映射写法。
        let rows = subscriptionRowsOfMap(map)
        if !rows.isEmpty, allowSubscriptionMap(map) {
            if let result = subscriptionResult(rows, reason: "订阅容器形态") { return result }
        }

        // @J11 format 对但缺 sites。
        if (map["format"] as? String) == "duanju-custom-sources" {
            return DetectResult(carrier: .unknown, reason: "format 对但缺 sites")
        }
        // @J12 兜底。
        return DetectResult(carrier: .unknown, reason: "JSON 结构不属于任何已知格式")
    }

    /// 订阅判定：**没有一条带地址就不算订阅**（早先只看行数，会把 Legado 书源、
    /// 纯清单对象都吞成 js 订阅）。返回 nil 表示"不是订阅"，由调用方继续往下判。
    private static func subscriptionResult(_ rows: [[String: Any]], reason: String) -> DetectResult? {
        let urls = rows.map { subscriptionUrlOf($0) }.filter { !$0.isEmpty }
        if urls.isEmpty { return nil }
        let hasPy = urls.contains { extOf($0) == "py" }
        let hasJs = urls.contains { extOf($0) == "js" }
        let firstName = rows.first.map { subscriptionNameOf($0) } ?? ""
        if hasPy && !hasJs {
            return DetectResult(
                carrier: .pySubscription,
                reason: "\(reason)，条目指向 .py",
                name: firstName,
                entries: urls.count,
                score: 85
            )
        }
        if hasJs {
            return DetectResult(
                carrier: .jsSubscription,
                reason: "\(reason)，条目指向 .js",
                name: firstName,
                entries: urls.count,
                score: 85
            )
        }
        // 条目没有扩展名：默认按 JS 订阅处理（脚本体再逐个洗一遍判定）。
        return DetectResult(
            carrier: .jsSubscription,
            reason: "\(reason)，条目类型待拉取后确定",
            name: firstName,
            entries: urls.count,
            score: 70
        )
    }

    private static func xbpqScore(_ node: Any) -> Int {
        guard let map = node as? [String: Any] else { return 0 }
        let keys = Set(map.keys)
        if !keys.isDisjoint(with: xbpqVetoKeys) { return 0 }
        var score = 0
        for key in keys {
            if xbpqStrongKeys.contains(key) { score += 2 }
            if xbpqWeakKeys.contains(key) { score += 1 }
        }
        return score
    }

    /// 与 guoappxp `customMaccmsID` 同算法，只换前缀：`sha256(lower(trimSlash(base)))[0..8]`。
    static func xbpqIdOf(_ base: String) -> String {
        var normalized = base.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while normalized.hasSuffix("/") { normalized.removeLast() }
        let digest = SHA256.hash(data: Data(normalized.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "xbpq:\(hex)"
    }

    /// 采集端点判定（`/api.php` / `/provide/vod`）：这类 base 即使没有规则也能直接跑。
    static func isCollectEndpoint(_ base: String) -> Bool {
        let lower = base.lowercased()
        return lower.contains("/api.php") || lower.contains("/provide/vod")
    }

    /// 从规则文本里抓站点根（`主页url` / `首页url` / `分类url` … 取第一个像 URL 的）。
    /// 与 `desktop/rust/src/compat/detect.rs::rule_site_base` 同语义。
    static func ruleSiteBase(_ rule: String) -> String {
        let trimmedRule = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = try? JSONSerialization.jsonObject(with: Data(trimmedRule.utf8)) else { return "" }
        var objects: [[String: Any]] = []
        if let one = parsed as? [String: Any] { objects.append(one) }
        if let list = parsed as? [Any] { for item in list { if let one = item as? [String: Any] { objects.append(one) } } }
        let keys = ["主页url", "首页url", "请求", "分类url", "分类Url", "搜索url", "base", "baseUrl"]
        for key in keys {
            for obj in objects {
                guard let raw = obj[key] as? String else { continue }
                let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard value.hasPrefix("http://") || value.hasPrefix("https://") else { continue }
                var clean = value
                if let brace = clean.firstIndex(of: "{") { clean = String(clean[clean.startIndex..<brace]) }
                while clean.hasSuffix("/") { clean.removeLast() }
                clean = clean.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { return clean }
            }
        }
        return ""
    }

    private static func xbpqIdsOf(_ sites: [Any]) -> [String] {
        sites.compactMap { row in
            guard let row = mapOrNil(row) else { return nil }
            let url = stringOrNil(row["url"]) ?? stringOrNil(row["base"]) ?? ""
            return url.isEmpty ? nil : xbpqIdOf(url)
        }
    }

    // ---------------------------------------------------------------- 代码分支

    private static func classifyCode(_ text: String, fileName: String) -> DetectResult? {
        let lower = text.lowercased()
        let looksPy = lower.contains("class spider")
            || (lower.contains("def categorycontent(") && lower.contains("def detailcontent("))
        if looksPy {
            // @C01
            return DetectResult(
                carrier: .pyScript,
                reason: "含 class Spider / categoryContent + detailContent",
                name: fileName,
                score: 88
            )
        }
        let hasSpider = lower.contains("var spider")
            || matches(text, #"\bspider\s*=\s*\{"#)
            || lower.contains("spider.home")
            || lower.contains("spider.category")
        let hasMeta = matches(text, #"\bvar\s+meta\b|\bmeta\s*=\s*\{"#)
        if hasSpider && hasMeta {
            // @C02
            return DetectResult(
                carrier: .jsScript,
                reason: "含 spider 定义与 meta 字面量",
                name: jsMetaName(text),
                score: 88
            )
        }
        if lower.contains("module.exports") || (lower.contains("exports.") && lower.contains("host.")) {
            // @C03
            return DetectResult(
                carrier: .moduleScript,
                reason: "含 module.exports（模块入口脚本，需与 manifest.json 一起打包）",
                name: fileName
            )
        }
        if hasSpider {
            // @C04
            return DetectResult(
                carrier: .jsScript,
                reason: "含 spider 定义（缺 meta，导入时补文件名兜底）",
                name: fileName
            )
        }
        return nil
    }

    private static func classifyPlainLines(_ text: String) -> DetectResult {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix("//") }
        if lines.isEmpty {
            // @P01
            return DetectResult(carrier: .unknown, reason: "没有有效行")
        }
        var named = 0
        var bare = 0
        for line in lines {
            if looksLikeSiteAddress(line) {
                bare += 1
                continue
            }
            let parts = splitLineParts(line)
            if parts.count >= 2, looksLikeSiteAddress(parts[parts.count - 1]) { named += 1 }
        }
        if named > 0 {
            // @P02
            return DetectResult(
                carrier: .xbpqList,
                reason: "文本清单：\(named) 行「名称,网址」",
                entries: named + bare,
                score: 50
            )
        }
        if bare > 0 {
            // @P03
            let anyScript = lines.contains { extOf($0) == "js" || extOf($0) == "py" }
            return DetectResult(
                carrier: anyScript ? .urlList : .xbpqList,
                reason: "文本清单：\(bare) 行地址",
                entries: bare,
                score: 40
            )
        }
        // @P04
        return DetectResult(carrier: .unknown, reason: "文本里没有可识别的地址")
    }

    // ---------------------------------------------------------------- 工具

    /// 按 Dart `RegExp(r'[,，\s]')` 的逐字符语义切分（等价于按任意分隔符切开）。
    private static func splitLineParts(_ line: String) -> [String] {
        var parts: [String] = []
        var current = ""
        for ch in line {
            if ch == "," || ch == "，" || ch.isWhitespace {
                parts.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        parts.append(current)
        return parts
    }

    private static func looksLikeSiteAddress(_ candidate: String) -> Bool {
        let value = candidate.trimmingCharacters(in: .whitespaces)
        if value.isEmpty || value.contains(" ") || value.contains("\t") { return false }
        return value.hasPrefix("http://") || value.hasPrefix("https://") || value.hasPrefix("www.")
    }

    private static func extOf(_ url: String) -> String {
        let noFragment = url.split(separator: "#", maxSplits: 1).first.map(String.init) ?? url
        let clean = noFragment.split(separator: "?", maxSplits: 1).first.map(String.init) ?? noFragment
        guard let dot = clean.lastIndex(of: ".") else { return "" }
        return String(clean[clean.index(after: dot)...])
            .lowercased()
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "\\", with: "")
    }

    private static func subscriptionUrlOf(_ row: [String: Any]) -> String {
        for key in subscriptionUrlKeys {
            if let value = stringOrNil(row[key])?.trimmingCharacters(in: .whitespaces), !value.isEmpty {
                return value
            }
        }
        return ""
    }

    private static func subscriptionNameOf(_ row: [String: Any]) -> String {
        for key in subscriptionNameKeys {
            if let value = stringOrNil(row[key])?.trimmingCharacters(in: .whitespaces), !value.isEmpty {
                return value
            }
        }
        return ""
    }

    /// Legado 书源：单条对象或数组元素里出现这些键，一律归小说模块。
    ///
    /// 这条规则是移植时补的：书源数组的元素本身就是对象，早先会被
    /// `subscriptionRowsOf*` 收成「订阅行」，再被兜底判成 js 订阅。
    private static func looksLegado(_ node: Any) -> Bool {
        if let items = node as? [Any] {
            return items.contains { isLegadoRow(mapOrNil($0)) }
        }
        return isLegadoRow(mapOrNil(node))
    }

    private static func isLegadoRow(_ row: [String: Any]?) -> Bool {
        guard let row else { return false }
        return row["bookSourceUrl"] != nil || row["ruleSearch"] != nil
    }

    /// iDuanJu 插件包的真实形态：JSON 文本 `{manifest:{…},files:{…}}`，
    /// 或裸清单（`schema` 以 `idj` 开头）+ 入口脚本。
    ///
    /// 注意：zip 里带 `idj` 字段的清单走 `detectBytes` 的 `@Z02`，
    /// 两条路都是 `idjPlugin`，但入口不同，别合并。
    private static func looksIdjPluginJson(_ map: [String: Any]) -> Bool {
        if mapOrNil(map["manifest"]) != nil, mapOrNil(map["files"]) != nil { return true }
        if let schema = map["schema"] as? String { return schema.lowercased().hasPrefix("idj") }
        return false
    }

    /// TVBox 配置：`sites` 元素带 api/key/type，或直接有 lives/spider/parses/pingtai。
    ///
    /// 与 `xbpqBatch` 的区分点：小果合集必有 `format: "duanju-custom-sources"`，
    /// 而 TVBox 的 sites 元素是 `api`/`key`/`type`，不是 `rule`。
    private static func looksTvbox(_ map: [String: Any]) -> Bool {
        if (map["format"] as? String) == "duanju-custom-sources" { return false }
        if let sites = map["sites"] as? [Any] {
            for row in sites {
                guard let row = mapOrNil(row) else { continue }
                if row["api"] != nil || row["key"] != nil || row["type"] != nil { return true }
            }
        }
        return ["lives", "spider", "parses", "pingtai"].contains { map[$0] != nil }
    }

    /// 映射写法订阅的保护：根对象像「已知格式」时不许被当成 {源名: 地址} 映射。
    ///
    /// 真实踩过的坑：`{"主页url":"https://a/"}` 只有一个站点地址值的对象，
    /// 早先会被误判成映射订阅，导致残缺的 XBPQ 规则被当成 js 订阅装进去。
    private static func allowSubscriptionMap(_ map: [String: Any]) -> Bool {
        let keys = Set(map.keys)
        if !keys.isDisjoint(with: xbpqVetoKeys) { return false }
        let hasContainer = !keys.isDisjoint(with: Set(subscriptionContainerKeys))
        if !keys.isDisjoint(with: xbpqStrongKeys.union(xbpqWeakKeys)), !hasContainer { return false }
        let known: Set<String> = [
            "id", "name", "version", "api", "runtime", "hosts", "capabilities", "format", "modules",
            "items", "plugins", "cms", "sites", "type", "manifest", "files", "schema", "lives",
            "spider", "parses", "pingtai",
        ]
        if !keys.isDisjoint(with: known), !hasContainer { return false }
        return true
    }

    private static func subscriptionRowsOfArray(_ items: [Any]) -> [[String: Any]] {
        var rows: [[String: Any]] = []
        for item in items {
            if let map = mapOrNil(item) {
                rows.append(map)
            } else if let text = item as? String, looksLikeSiteAddress(text) {
                rows.append(["url": text])
            }
        }
        return rows
    }

    private static func subscriptionRowsOfMap(_ root: [String: Any]) -> [[String: Any]] {
        for key in subscriptionContainerKeys {
            guard let list = root[key] as? [Any], !list.isEmpty else { continue }
            let usable = list.contains { row in
                guard let row = mapOrNil(row) else { return false }
                return !subscriptionUrlOf(row).isEmpty
            }
            if usable { return subscriptionRowsOfArray(list) }
        }
        if !subscriptionUrlOf(root).isEmpty { return [root] }
        // 映射写法：{"源名": "https://…"}
        var mapped: [[String: Any]] = []
        for (key, value) in root {
            if let text = value as? String, looksLikeSiteAddress(text) {
                mapped.append(["name": key, "url": text])
            }
        }
        return mapped
    }

    /// 宽松解析：先严格解，失败再修反斜杠路径重解（Windows 路径形态的规则全靠它）。
    private static func parseJsonLoose(_ text: String) -> Any? {
        if let value = strictParse(text) { return value }
        let repaired = repairBackslashPaths(text)
        if repaired == text { return nil }
        return strictParse(repaired)
    }

    private static func strictParse(_ text: String) -> Any? {
        guard let data = text.data(using: .utf8) else { return nil }
        let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        if value is NSNull { return nil }
        return value
    }

    private static func repairBackslashPaths(_ text: String) -> String {
        var out = String()
        out.reserveCapacity(text.count + 16)
        var inString = false
        var escaped = false
        let legal: Set<Character> = ["\"", "\\", "/", "b", "f", "n", "r", "t", "u"]
        for ch in text {
            if !inString {
                if ch == "\"" { inString = true }
                out.append(ch)
                continue
            }
            if escaped {
                escaped = false
                // 上一个字符是反斜杠：判断这个是不是合法转义。
                if legal.contains(ch) {
                    out.append(ch)
                } else {
                    out.append("\\")
                    out.append(ch)
                }
                continue
            }
            if ch == "\\" {
                escaped = true
                out.append(ch)
                continue
            }
            if ch == "\"" { inString = false }
            out.append(ch)
        }
        return out
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func jsMetaName(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"\bname\s*:\s*["']([^"']+)["']"#) else { return "" }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1,
              let captured = Range(match.range(at: 1), in: text) else { return "" }
        return String(text[captured])
    }

    // ---------------------------------------------------------------- 值处理

    private static func mapOrNil(_ value: Any?) -> [String: Any]? {
        guard let value, !(value is NSNull) else { return nil }
        return value as? [String: Any]
    }

    private static func stringOrNil(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        return value as? String
    }

    /// JSON 不像 JS：`1` 与 `true` 的 `NSNumber` 要分开，否则 `format is num` 会错判。
    private static func isJsonNumber(_ value: Any?) -> Bool {
        guard let value, let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) != CFBooleanGetTypeID()
    }

    /// 按 Dart `'${value}'` 的语义把 JSON 值转成字符串。
    private static func jsonText(_ value: Any) -> String {
        if value is NSNull { return "" }
        if let text = value as? String { return text }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            return number.stringValue
        }
        if let list = value as? [Any] {
            return "[" + list.map { jsonText($0) }.joined(separator: ",") + "]"
        }
        if let map = value as? [String: Any] {
            let body = map.map { "\"\($0.key)\":\(jsonText($0.value))" }.joined(separator: ",")
            return "{\(body)}"
        }
        return "\(value)"
    }

    private static func strOr(_ map: [String: Any], _ key: String, _ fallback: String) -> String {
        guard let value = map[key], !(value is NSNull) else { return fallback }
        return jsonText(value)
    }

    private static func idIfPresent(_ map: [String: Any], _ key: String) -> [String] {
        guard let value = map[key], !(value is NSNull) else { return [] }
        return [jsonText(value)]
    }
}
