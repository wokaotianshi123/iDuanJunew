import Foundation
import CryptoKit

/// 兼容源落库与虚拟插件注册（`desktop/rust/src/state/compat.rs`、Android `CompatStore.kt` 的 Swift 同构）。
///
/// 落库位置 `<root>/compat/`：`index.json` + 每个源一个目录（`meta.json` + `files/`），
/// 刻意与插件目录分开，不动插件持久化结构。注册时把源转译成 idj1 脚本，
/// 生成 .idjplugin archive 交给 `VirtualInstaller`（PluginStore）。
final class CompatStore: @unchecked Sendable {

    /// 注册/卸载虚拟插件。实现方是 @MainActor 的 PluginStore，所以协议用 async：
    /// 导入路径本身是 async，直接 `await MainActor.run { … }` 即可，不需要
    /// 「后台线程同步等主线程」那种容易死锁的桥。
    protocol VirtualInstaller: AnyObject {
        /// 安装/覆盖一个虚拟插件；装不上应抛异常。
        func installArchive(_ archive: String, virtualID: String) async throws
        /// 卸载虚拟插件（源删除时）。
        func uninstallPlugin(_ virtualID: String) async
    }

    struct ImportResult {
        var carrier: String
        var kind: String
        var imported: [String] = []
        var skipped: [String] = []
        var notes: [String] = []
    }

    private let root: URL
    private let compatDir: URL
    private let lock = NSLock()
    private let fm = FileManager.default

    init(root: URL) {
        self.root = root
        compatDir = root.appendingPathComponent("compat", isDirectory: true)
        try? fm.createDirectory(at: compatDir, withIntermediateDirectories: true)
    }

    private var indexFile: URL { compatDir.appendingPathComponent("index.json") }
    private var versionFile: URL { compatDir.appendingPathComponent("adapter.version") }

    // MARK: - 索引

    func list() -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return readIndexLocked()
    }

    private func readIndexLocked() -> [[String: Any]] {
        guard let data = try? Data(contentsOf: indexFile),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return [] }
        return raw.compactMap { $0 as? [String: Any] }
    }

    private func saveIndex(_ items: [[String: Any]]) {
        try? fm.createDirectory(at: compatDir, withIntermediateDirectories: true)
        let data = (try? JSONSerialization.data(withJSONObject: items, options: [.sortedKeys])) ?? Data("[]".utf8)
        try? data.write(to: indexFile, options: .atomic)
    }

    func find(_ id: String) -> [String: Any]? { list().first { ($0["id"] as? String) == id } }

    @discardableResult
    func remove(_ id: String, installer: VirtualInstaller? = nil) async -> Bool {
        let snapshot = lock.withLock { readIndexLocked() }
        guard let meta = snapshot.first(where: { ($0["id"] as? String) == id }) else { return false }
        if let vpid = meta["virtualId"] as? String, !vpid.isEmpty { await installer?.uninstallPlugin(vpid) }
        lock.lock(); defer { lock.unlock() }
        let items = readIndexLocked()
        if let dir = meta["dir"] as? String, !dir.isEmpty {
            try? fm.removeItem(at: compatDir.appendingPathComponent(dir))
        }
        saveIndex(items.filter { ($0["id"] as? String) != id })
        return true
    }

    // MARK: - 导入

    /// 本地识别 + 落库 + 注册。`text` / `bytes` 二选一，`fileName` 只用于提示与扩展名。
    func importPayload(
        text: String? = nil,
        bytes: Data? = nil,
        fileName: String = "",
        origin: String = "manual",
        installer: VirtualInstaller? = nil,
        fetcher: ((String) throws -> String)? = nil
    ) async throws -> ImportResult {
        let payload = bytes ?? Data((text ?? "").utf8)
        guard !payload.isEmpty else { throw PluginError.runtime(code: "E_INVALID", message: "内容为空") }
        let byteArray = bytes.map { [UInt8]($0) }
        let result = CompatDetect.detect(text: text, bytes: byteArray, fileName: fileName)
        guard result.ok else {
            throw PluginError.runtime(code: "E_UNRECOGNIZED", message: "无法识别的格式：\(result.reason)")
        }
        let carrier = result.carrier.code
        var imported: [String] = []
        var skipped: [String] = []
        var notes: [String] = []

        switch result.carrier {
        case .jsScript:
            imported.append(try await putSingle("js", carrier, result, "main.js", payload, origin, installer))
        case .pyScript:
            imported.append(try await putSingle("py", carrier, result, "source.py", payload, origin, installer))
        case .xbpqRule:
            imported.append(try await putSingle("xbpq", carrier, result, "rule.json", payload, origin, installer))
        case .hgxPackage:
            imported.append(try await putSingle("js", carrier, result, "hg.json", payload, origin, installer))

        case .moduleZip, .moduleBundle:
            let modules = unpackModules(payload, fileName)
            guard !modules.isEmpty else {
                throw PluginError.runtime(code: "E_LAYOUT", message: "模块包里没有可用的 main.js + manifest.json")
            }
            for m in modules {
                let id = "guoapp:" + Self.slug(m.name.isEmpty ? m.sourceID : m.name)
                let meta = baseMeta(id, carrier, "guoapp", "小果模块", m.name.isEmpty ? id : m.name, origin, m.files, m.entry)
                imported.append(try await commit(meta, m.payloads, installer))
            }

        case .xbpqBatch, .xbpqList:
            let sites = Self.xbpqSites(String(decoding: payload, as: UTF8.self))
            guard !sites.isEmpty else {
                throw PluginError.runtime(code: "E_XBPQ", message: "合集里没有可用的站点（规则与采集端点都为空）")
            }
            for s in sites {
                let id = "xbpq:" + CompatDetect.xbpqIdOf(s.base).replacingOccurrences(of: "xbpq:", with: "")
                let body = !s.rule.isEmpty ? s.rule : CompatRuntime.json(["主页url": s.base])
                let meta = baseMeta(id, "xbpqRule", "xbpq", "XBPQ 规则", s.name.isEmpty ? id : s.name, origin, ["rule.json"], "rule.json")
                imported.append(try await commit(meta, [("rule.json", Data(body.utf8))], installer))
            }

        case .jsSubscription, .pySubscription, .jsSubscriptionZip, .pySubscriptionZip:
            let kind = result.kind == .py ? "py" : "js"
            let ext = kind == "py" ? "py" : "js"
            let rows = Self.subscriptionEntries(String(decoding: payload, as: UTF8.self))
            guard !rows.isEmpty else {
                throw PluginError.runtime(code: "E_UNRECOGNIZED", message: "订阅里没有可导入的源条目")
            }
            for row in rows {
                let body: String
                do {
                    guard let fetcher else {
                        throw PluginError.runtime(code: "E_NETWORK", message: "订阅条目需要联网拉取：\(row.url)")
                    }
                    body = try fetcher(row.url)
                } catch {
                    skipped.append(row.name)
                    notes.append("\(row.name) 拉取失败：\(error.localizedDescription)")
                    continue
                }
                let name = row.name.isEmpty ? String(row.url.split(separator: "/").last ?? "") : row.name
                let id = "\(kind):" + Self.slug(name)
                let meta = baseMeta(id, kind == "py" ? "pyScript" : "jsScript", kind,
                                    kind == "py" ? "PY 沙箱源" : "JS 沙箱源", name, origin,
                                    ["main.\(ext)"], "main.\(ext)")
                imported.append(try await commit(meta, [("main.\(ext)", Data(body.utf8))], installer))
            }

        default:
            throw PluginError.runtime(code: "E_NATIVE", message: "这不是兼容源格式（\(result.carrier.rawValue)），请走原安装入口")
        }

        return ImportResult(carrier: carrier, kind: result.kind.code, imported: imported, skipped: skipped, notes: notes)
    }

    /// 启动时按 adapter 版本重注册（老用户已导入的源不会自动跟着适配器变）。
    func rehydrate(installer: VirtualInstaller) async {
        let current = lock.withLock { Int((try? String(contentsOf: versionFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0 }
        guard current != CompatRuntime.adapterVersion else { return }
        for meta in list() { try? await register(meta, installer: installer) }
        lock.withLock { try? "\(CompatRuntime.adapterVersion)".write(to: versionFile, atomically: true, encoding: .utf8) }
    }

    // MARK: - 注册

    private func putSingle(
        _ kind: String,
        _ carrier: String,
        _ result: DetectResult,
        _ entryFile: String,
        _ payload: Data,
        _ origin: String,
        _ installer: VirtualInstaller?
    ) async throws -> String {
        let name = result.name.isEmpty ? "\(kind)_\(Self.slug(String(payload.count)))" : result.name
        let id = "\(kind):" + Self.slug(name)
        let meta = baseMeta(id, carrier, kind, Self.kindLabel(kind), name, origin, [entryFile], entryFile)
        return try commit(meta, [(entryFile, payload)], installer)
    }

    private func baseMeta(
        _ id: String, _ carrier: String, _ kind: String, _ kindLabel: String,
        _ name: String, _ origin: String, _ files: [String], _ entryFile: String
    ) -> [String: Any] {
        [
            "id": id,
            "dir": "\(kind)-\(Self.shortHash(id))",
            "carrier": carrier,
            "kind": kind,
            "kindLabel": kindLabel,
            "name": name.isEmpty ? id : name,
            "entries": 1,
            "files": files,
            "entryFile": entryFile,
            "sourceIds": [id],
            "reason": carrier,
            "origin": origin,
            "importedAtMs": Int(Date().timeIntervalSince1970 * 1000),
            "runnable": false,
            "adult": false,
            "hosts": [],
        ]
    }

    /// 写盘 + 注册；返回兼容源 id。
    @discardableResult
    private func commit(_ meta: [String: Any], _ files: [(String, Data)], _ installer: VirtualInstaller?) async throws -> String {
        var meta = meta
        let id = meta["id"] as? String ?? ""
        let dir = compatDir.appendingPathComponent(meta["dir"] as? String ?? Self.shortHash(id))
        let filesDir = dir.appendingPathComponent("files", isDirectory: true)
        try fm.createDirectory(at: filesDir, withIntermediateDirectories: true)
        for (rel, body) in files {
            let clean = rel.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if clean.isEmpty || clean.contains("..") { continue }
            let url = filesDir.appendingPathComponent(clean)
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? body.write(to: url)
        }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys]) {
            try? data.write(to: dir.appendingPathComponent("meta.json"))
        }

        let hosts = CompatHosts.hostsFromFiles(filesDir, (meta["files"] as? [String]) ?? [])
        meta["hosts"] = hosts

        let vpid = CompatRuntime.virtualPluginID(id)
        meta["virtualId"] = vpid

        var runnable = false
        if let installer {
            do {
                try await register(meta, installer: installer)
                runnable = true
            } catch {
                meta["note"] = "注册失败：\(error.localizedDescription)"
            }
        }
        meta["runnable"] = runnable

        lock.lock()
        var items = readIndexLocked().filter { ($0["id"] as? String) != id }
        items.append(meta)
        saveIndex(items)
        lock.unlock()
        // 版本标记：首次导入后即视为已按当前适配器注册
        lock.withLock { try? "\(CompatRuntime.adapterVersion)".write(to: versionFile, atomically: true, encoding: .utf8) }
        return id
    }

    /// 生成 idj1 脚本并注册成虚拟插件（按 kind 分派，与 desktop 的 register_* 一一对应）。
    func register(_ meta: [String: Any], installer: VirtualInstaller) async throws {
        let id = meta["id"] as? String ?? ""
        let name = (meta["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
        let filesDir = compatDir
            .appendingPathComponent(meta["dir"] as? String ?? Self.shortHash(id))
            .appendingPathComponent("files", isDirectory: true)
        let entry = (meta["entryFile"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "main.js"
        let entryFile = filesDir.appendingPathComponent(entry)
        let hosts = (meta["hosts"] as? [String]) ?? []
        let kind = meta["kind"] as? String ?? ""

        func read(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
        let script: String
        switch kind {
        case "js":
            guard fm.fileExists(atPath: entryFile.path) else {
                throw PluginError.runtime(code: "E_LAYOUT", message: "缺少入口脚本 \(entry)")
            }
            script = try CompatRuntime.jsSourceToIdj1(read(entryFile))
        case "guoapp":
            guard fm.fileExists(atPath: entryFile.path) else {
                throw PluginError.runtime(code: "E_LAYOUT", message: "模块包没有 main.js")
            }
            let manifestText = read(entryFile.deletingLastPathComponent().appendingPathComponent("manifest.json"))
            let m = (try? JSONSerialization.jsonObject(with: Data((manifestText.isEmpty ? "{}" : manifestText).utf8))) as? [String: Any] ?? [:]
            script = try CompatRuntime.moduleSourceToIdj1(
                source: read(entryFile),
                sourceID: (m["id"] as? String) ?? id.replacingOccurrences(of: "guoapp:", with: ""),
                manifestJSON: manifestText.isEmpty ? "{}" : manifestText,
                baseURL: (m["baseUrl"] as? String) ?? (m["base"] as? String) ?? ""
            )
        case "py":
            script = try CompatRuntime.pySourceToIdj1(path: entryFile.path, name: name)
        case "xbpq":
            script = try CompatRuntime.xbpqSourceToIdj1(path: entryFile.path, name: name, rule: read(entryFile))
        default:
            throw PluginError.runtime(code: "E_UNSUPPORTED", message: "不支持的兼容源类型：\(kind)")
        }

        var context: [String: Any] = ["source": id, "kind": kind, "dataDir": root.path]
        if kind == "py" || kind == "xbpq" { context["path"] = entryFile.path }
        if kind == "xbpq" { context["rule"] = read(entryFile) }

        var allHosts = hosts
        if kind == "guoapp" {
            let manifestText = read(entryFile.deletingLastPathComponent().appendingPathComponent("manifest.json"))
            for h in CompatHosts.hostsInText(manifestText) where !allHosts.contains(h) { allHosts.append(h) }
        }
        let archive = CompatRuntime.virtualPluginArchive(
            compatID: id, name: name, script: script, hosts: allHosts, context: context
        )
        try await installer.installArchive(archive, virtualID: CompatRuntime.virtualPluginID(id))
    }

    // MARK: - 模块包

    private struct ModulePackage {
        var name: String
        var sourceID: String
        var files: [String]
        var entry: String
        var payloads: [(String, Data)]
    }

    /// 小果模块 zip：根目录或一级子目录里的 `manifest.json` + 入口 `.js`。
    /// 每个模块一个源，路径保留相对布局（脚本里可能按相对路径读同级文件）。
    private func unpackModules(_ payload: Data, _ fileName: String) -> [ModulePackage] {
        let bytes = [UInt8](payload)
        guard CompatZip.isZip(bytes) else { return [] }
        guard let entries = try? CompatZip.centralDirectory(bytes) else { return [] }
        let names = entries.filter { !$0.isDir }.map { $0.name.replacingOccurrences(of: "\\", with: "/") }
        let manifests = names.filter { $0 == "manifest.json" || $0.hasSuffix("/manifest.json") }
        guard !manifests.isEmpty else { return [] }
        var out: [ModulePackage] = []
        for mf in manifests {
            let prefix = mf.hasSuffix("manifest.json") ? String(mf.dropLast("manifest.json".count)) : ""
            guard let manifestBytes = CompatZip.readEntryByName(bytes, mf, entries: entries) else { continue }
            let manifestText = String(decoding: manifestBytes, as: UTF8.self)
            let manifest = (try? JSONSerialization.jsonObject(with: Data(manifestText.utf8))) as? [String: Any] ?? [:]
            let entryName = (manifest["entry"] as? String) ?? "main.js"
            let payloads: [(String, Data)] = names.filter { $0.hasPrefix(prefix) }.compactMap { n in
                guard let body = CompatZip.readEntryByName(bytes, n, entries: entries) else { return nil }
                return (String(n.dropFirst(prefix.count)), Data(body))
            }
            guard payloads.contains(where: { $0.0 == entryName }) else { continue }
            out.append(ModulePackage(
                name: (manifest["name"] as? String) ?? String(fileName.split(separator: ".").first ?? ""),
                sourceID: (manifest["id"] as? String) ?? "",
                files: payloads.map { $0.0 },
                entry: entryName,
                payloads: payloads
            ))
        }
        return out
    }

    // MARK: - 导出

    /// 按形态导出兼容源。`carrier` 用 `Carrier.code`：
    /// `moduleBundle` / `moduleZip` / `xbpqBatch` / `xbpqRule` / `jsSubscription` / `pySubscription` / `jsScript` / `pyScript`。
    func export(carrier: String, ids: [String]) throws -> (String, Data) {
        let metas = list().filter { ids.isEmpty || ids.contains($0["id"] as? String ?? "") }
        guard !metas.isEmpty else { throw PluginError.runtime(code: "E_EMPTY", message: "没有可导出的兼容源") }
        func filesDir(_ meta: [String: Any]) -> URL {
            compatDir.appendingPathComponent(meta["dir"] as? String ?? "")
                .appendingPathComponent("files", isDirectory: true)
        }
        func read(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
        func moduleEntry(_ meta: [String: Any]) -> CompatExport.ModuleEntry {
            let dir = filesDir(meta)
            let entry = (meta["entryFile"] as? String) ?? "main.js"
            return CompatExport.ModuleEntry(
                id: (meta["id"] as? String ?? "").replacingOccurrences(of: "guoapp:", with: ""),
                manifest: read(dir.appendingPathComponent("manifest.json")),
                code: read(dir.appendingPathComponent(entry))
            )
        }

        switch carrier {
        case "moduleBundle", "moduleIndex":
            let entries = metas.filter { ($0["kind"] as? String) == "guoapp" }.map(moduleEntry)
            return (CompatExport.moduleBundleFile, try CompatExport.moduleBundle(entries))
        case "moduleZip":
            let entry = moduleEntry(metas[0])
            return (CompatExport.safeFileName(entry.id) + ".zip", CompatExport.modulePackage(entry))
        case "xbpqBatch":
            let entries = metas.filter { ($0["kind"] as? String) == "xbpq" }.map { meta -> CompatExport.XbpqEntry in
                let rule = read(filesDir(meta).appendingPathComponent("rule.json"))
                let base = CompatDetect.ruleSiteBase(rule)
                return CompatExport.XbpqEntry(
                    name: meta["name"] as? String ?? "",
                    url: base,
                    type: base.contains("/provide/vod") ? "json" : "",
                    rule: rule
                )
            }
            return (CompatExport.xbpqBatchFile, Data(try CompatExport.xbpqBatch(entries).utf8))
        case "xbpqRule":
            let meta = metas[0]
            let rule = read(filesDir(meta).appendingPathComponent("rule.json"))
            let name = CompatExport.suggestedFileName("xbpqRule", name: meta["name"] as? String ?? "", id: meta["id"] as? String ?? "")
            return (name, Data((rule.isEmpty ? "{}" : rule).utf8))
        case "jsSubscription", "pySubscription":
            let kind = carrier.hasPrefix("py") ? "py" : "js"
            let ext = kind
            let entries = metas.filter { ($0["kind"] as? String) == kind }.map { meta -> CompatExport.ScriptEntry in
                let entry = (meta["entryFile"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "main.\(ext)"
                return CompatExport.ScriptEntry(
                    name: meta["name"] as? String ?? "",
                    fileName: "main.\(ext)",
                    script: read(filesDir(meta).appendingPathComponent(entry))
                )
            }
            let fileName = kind == "py" ? CompatExport.pySubscriptionFile : CompatExport.jsSubscriptionFile
            return (fileName, try CompatExport.scriptSubscription(entries, ext: ext))
        case "jsScript", "pyScript":
            let meta = metas[0]
            let ext = carrier == "pyScript" ? "py" : "js"
            let entry = (meta["entryFile"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "main.\(ext)"
            let url = filesDir(meta).appendingPathComponent(entry)
            let name = CompatExport.suggestedFileName(carrier, name: meta["name"] as? String ?? "", id: meta["id"] as? String ?? "")
            return (name, (try? Data(contentsOf: url)) ?? Data())
        default:
            throw PluginError.runtime(code: "E_UNSUPPORTED", message: "不支持的导出形态：\(carrier)")
        }
    }

    // MARK: - 工具

    private static func kindLabel(_ kind: String) -> String {
        switch kind {
        case "js": return "JS 沙箱源"
        case "py": return "PY 沙箱源"
        case "xbpq": return "XBPQ 规则"
        case "guoapp": return "小果模块"
        default: return kind
        }
    }

    static func shortHash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    static func slug(_ name: String) -> String {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().map { ch -> Character in
            let ascii = ch.unicodeScalars.allSatisfy { $0.isASCII }
            if ascii && (ch.isLetter || ch.isNumber) || ch == "-" || ch == "_" { return ch }
            return "-"
        }
        var text = String(cleaned)
        while text.hasPrefix("-") { text.removeFirst() }
        while text.hasSuffix("-") { text.removeLast() }
        while text.contains("--") { text = text.replacingOccurrences(of: "--", with: "-") }
        let base = text.isEmpty ? "source" : String(text.prefix(24))
        return "\(base)-\(shortHash(name))"
    }

    // MARK: - 合集 / 订阅解析

    struct XbpqSite { var name: String; var base: String; var rule: String }

    /// XBPQ 批量合集拆站（`format=duanju-custom-sources`）。
    static func xbpqSites(_ text: String) -> [XbpqSite] {
        guard let root = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              (root["format"] as? String) == "duanju-custom-sources",
              let arr = root["sites"] as? [Any] else { return [] }
        var out: [XbpqSite] = []
        for item in arr {
            guard let row = item as? [String: Any] else { continue }
            var rule = ""
            if let obj = row["rule"] as? [String: Any] { rule = CompatRuntime.json(obj) }
            else if let s = row["rule"] as? String { rule = s.trimmingCharacters(in: .whitespacesAndNewlines) }
            let declared = ((row["url"] as? String) ?? (row["base"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let base = declared.isEmpty ? CompatDetect.ruleSiteBase(rule) : declared
            if base.isEmpty { continue }
            if rule.isEmpty && !CompatDetect.isCollectEndpoint(base) { continue }
            out.append(XbpqSite(name: (row["name"] as? String) ?? base, base: base, rule: rule))
        }
        return out
    }

    struct SubscriptionEntry { var name: String; var url: String }

    /// JS/PY 订阅条目（`{plugins:[…]}` 或 `{js:[…]}` / `{sources:[…]}`）。
    static func subscriptionEntries(_ text: String) -> [SubscriptionEntry] {
        guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else { return [] }
        var out: [SubscriptionEntry] = []
        func addRow(_ obj: [String: Any]) {
            let keys = ["url", "address", "src", "path", "script", "link"]
            guard let url = keys.compactMap({ obj[$0] as? String }).first(where: { $0.hasPrefix("http") }) else { return }
            let fallback = String(url.split(separator: "/").last ?? "")
            let name = (obj["name"] as? String) ?? (obj["id"] as? String) ?? fallback
            out.append(SubscriptionEntry(name: name, url: url))
        }
        func walk(_ value: Any) {
            if let list = value as? [Any] {
                for item in list {
                    if let obj = item as? [String: Any] { addRow(obj) }
                    else if let s = item as? String, s.hasPrefix("http") {
                        out.append(SubscriptionEntry(name: String(s.split(separator: "/").last ?? ""), url: s))
                    }
                }
            } else if let obj = value as? [String: Any] {
                for key in ["plugins", "js", "scripts", "sources", "list", "data", "urls"] where obj[key] != nil {
                    walk(obj[key]!)
                }
            }
        }
        walk(root)
        var seen = Set<String>()
        return out.filter { seen.insert($0.url).inserted }
    }
}
