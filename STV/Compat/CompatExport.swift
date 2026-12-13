import Foundation

/// 统一导出的 Swift 实现（与 Android `CompatExport.kt`、Dart 原型同构）。
///
/// 布局与命名见 `docs/guoapp-compat/FORMATS_ZH.md §7`。硬性要求：产物必须能被小果原版
/// 原样导入（round-trip），所以字段顺序、2 空格缩进、`&<>` 不转义三条都不能省，
/// 否则同一份源在两端的 diff 永远不干净。
enum CompatExport {

    static let moduleBundleFile = "xiaoguo-modules.zip"
    static let xbpqBatchFile = "xiaoguo-xbpq.json"
    static let jsSubscriptionFile = "xiaoguo-js.zip"
    static let pySubscriptionFile = "xiaoguo-py.zip"
    static let subscriptionConfig = "xiaoguo.json"

    struct ModuleEntry { var id: String; var manifest: String; var code: String }
    struct ScriptEntry { var name: String; var fileName: String; var script: String }
    struct XbpqEntry { var name: String; var url: String; var type: String; var rule: String }

    enum ExportError: LocalizedError {
        case empty(String)
        case unsupported(String)
        var errorDescription: String? {
            switch self {
            case .empty(let m): return m
            case .unsupported(let m): return m
            }
        }
    }

    /// 模块合集：成员 `<id>.zip`，每个子包根目录放 manifest.json + main.js。
    static func moduleBundle(_ entries: [ModuleEntry]) throws -> Data {
        guard !entries.isEmpty else { throw ExportError.empty("没有可导出的模块") }
        var used = Set<String>()
        var files: [(String, Data)] = []
        for entry in entries {
            let id = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let stem = safeFileName(id.isEmpty ? "module" : id)
            var fileName = stem + ".zip"
            var index = 2
            while used.contains(fileName.lowercased()) {
                fileName = "\(stem)-\(index).zip"
                index += 1
            }
            used.insert(fileName.lowercased())
            files.append((fileName, modulePackage(entry)))
        }
        return zip(files)
    }

    /// 单个模块包。
    static func modulePackage(_ entry: ModuleEntry) -> Data {
        zip([
            ("manifest.json", Data(entry.manifest.utf8)),
            ("main.js", Data(entry.code.utf8)),
        ])
    }

    /// XBPQ 批量：`duanju-custom-sources`，字段顺序固定、2 空格缩进、`&<>` 不转义。
    static func xbpqBatch(_ entries: [XbpqEntry]) throws -> String {
        guard !entries.isEmpty else { throw ExportError.empty("没有可导出的 XBPQ 规则") }
        var out = "{\n  \"format\": \"duanju-custom-sources\",\n  \"version\": 1,\n"
        out += "  \"count\": \(entries.count),\n  \"sites\": [\n"
        for (i, e) in entries.enumerated() {
            out += "    {\n"
            out += "      \"name\": " + quote(e.name) + ",\n"
            out += "      \"url\": " + quote(e.url) + ",\n"
            if !e.type.isEmpty { out += "      \"type\": " + quote(e.type) + ",\n" }
            out += "      \"rule\": " + quote(e.rule) + "\n"
            out += "    " + (i < entries.count - 1 ? "," : "") + "\n"
        }
        out += "  ]\n}\n"
        return out
    }

    /// 脚本订阅包：`xiaoguo.json` + 脚本，地址写 `.\\文件名`。
    static func scriptSubscription(_ entries: [ScriptEntry], ext extensionRaw: String) throws -> Data {
        let ext = extensionRaw.lowercased().replacingOccurrences(of: ".", with: "")
        guard ext == "js" || ext == "py" else { throw ExportError.unsupported("订阅包只支持 js / py，收到 \(extensionRaw)") }
        guard !entries.isEmpty else { throw ExportError.empty("没有可导出的脚本源") }

        var used = Set<String>()
        var files: [(String, Data)] = []
        var rows: [(String, String)] = []
        for entry in entries {
            var name = entry.fileName.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
            if let slash = name.lastIndex(of: "/") { name = String(name[name.index(after: slash)...]) }
            if name.isEmpty { name = entry.name.trimmingCharacters(in: .whitespacesAndNewlines) }
            if name.isEmpty { name = "source" }
            if !name.lowercased().hasSuffix("." + ext) { name = (entry.name.isEmpty ? "source" : entry.name) + "." + ext }

            var unique = safeFileName(name)
            var stem = unique
            if let dot = unique.lastIndex(of: ".") { stem = String(unique[unique.startIndex..<dot]) }
            var index = 2
            while used.contains(unique.lowercased()) {
                unique = "\(stem)-\(index).\(ext)"
                index += 1
            }
            used.insert(unique.lowercased())
            files.append((unique, Data(entry.script.utf8)))
            rows.append((entry.name, ".\\" + unique))
        }

        var cfg = "{\n  \"sources\": [\n"
        for (i, row) in rows.enumerated() {
            cfg += "    {\n      \"name\": " + quote(row.0) + ",\n"
            cfg += "      \"url\": " + quote(row.1) + "\n    }"
            cfg += i < rows.count - 1 ? "," : ""
            cfg += "\n"
        }
        cfg += "  ]\n}\n"
        files.append((subscriptionConfig, Data(cfg.utf8)))
        return zip(files)
    }

    /// 导出文件名建议（与三端同一张表）。
    static func suggestedFileName(_ carrier: String, name: String = "", id: String = "") -> String {
        switch carrier {
        case "moduleBundle", "moduleIndex", "moduleRepositories": return moduleBundleFile
        case "moduleZip": return safeFileName(id.isEmpty ? name : id) + ".zip"
        case "xbpqBatch": return xbpqBatchFile
        case "xbpqRule": return safeFileName(name.isEmpty ? "xbpq" : name) + ".json"
        case "jsSubscription", "jsSubscriptionZip": return jsSubscriptionFile
        case "pySubscription", "pySubscriptionZip": return pySubscriptionFile
        case "jsScript": return safeFileName(id.isEmpty ? name : id) + ".js"
        case "pyScript": return safeFileName(id.isEmpty ? name : id) + ".py"
        default: return "xiaoguo-export.zip"
        }
    }

    static func safeFileName(_ raw: String) -> String {
        let bad = CharacterSet(charactersIn: "\\/:*?\"<>|")
        var name = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).map { ch -> Character in
            if let scalar = ch.unicodeScalars.first, scalar.value < 0x20 || bad.contains(scalar) { return "_" }
            return ch
        })
        name = name.replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { name = "source" }
        if name.count > 80 { name = String(name.prefix(80)) }
        return name
    }

    // MARK: - JSON 引号

    /// JSON 字符串转义，但 `& < >` 保持原样（小果的导出器不过滤它们，过滤了两端 diff 不干净）。
    static func quote(_ raw: String) -> String {
        var out = "\""
        for scalar in raw.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 { out += String(format: "\\u%04x", scalar.value) } else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }

    // MARK: - 确定性 zip（store 方式，固定时间戳，保证同一份源两次导出字节一致）

    private static func zip(_ files: [(String, Data)]) -> Data {
        var out = Data()
        var central = Data()
        for (name, body) in files {
            let nameBytes = Array(name.utf8)
            let crc = crc32(body)
            let offset = UInt32(out.count)

            out.appendU32(0x0403_4b50)
            out.appendU16(20)                 // version needed
            out.appendU16(0)                  // flags
            out.appendU16(0)                  // method: store
            out.appendU16(0)                  // time 00:00
            out.appendU16(0x0021)             // date 1980-01-01
            out.appendU32(crc)
            out.appendU32(UInt32(body.count)) // compressed
            out.appendU32(UInt32(body.count)) // uncompressed
            out.appendU16(UInt16(nameBytes.count))
            out.appendU16(0)                  // extra length
            out.append(contentsOf: nameBytes)
            out.append(body)

            central.appendU32(0x0201_4b50)
            central.appendU16(20)             // version made by
            central.appendU16(20)             // version needed
            central.appendU16(0)
            central.appendU16(0)
            central.appendU16(0)
            central.appendU16(0x0021)
            central.appendU32(crc)
            central.appendU32(UInt32(body.count))
            central.appendU32(UInt32(body.count))
            central.appendU16(UInt16(nameBytes.count))
            central.appendU16(0)              // extra
            central.appendU16(0)              // comment
            central.appendU16(0)              // disk
            central.appendU16(0)              // internal attrs
            central.appendU32(0)              // external attrs
            central.appendU32(offset)
            central.append(contentsOf: nameBytes)
        }
        let cdOffset = UInt32(out.count)
        out.append(central)
        out.appendU32(0x0605_4b50)
        out.appendU16(0)
        out.appendU16(0)
        out.appendU16(UInt16(files.count))
        out.appendU16(UInt16(files.count))
        out.appendU32(UInt32(central.count))
        out.appendU32(cdOffset)
        out.appendU16(0)
        return out
    }

    private static let crcTable: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1) }
            return c
        }
    }()

    private static func crc32(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for byte in data { c = crcTable[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }
}

private extension Data {
    mutating func appendU16(_ v: UInt16) {
        append(UInt8(v & 0xFF)); append(UInt8((v >> 8) & 0xFF))
    }
    mutating func appendU32(_ v: UInt32) {
        append(UInt8(v & 0xFF)); append(UInt8((v >> 8) & 0xFF))
        append(UInt8((v >> 16) & 0xFF)); append(UInt8((v >> 24) & 0xFF))
    }
}
