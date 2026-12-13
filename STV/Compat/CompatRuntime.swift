import Foundation
import CryptoKit

/// 兼容源执行层（iOS）：把四类方言脚本转译成 idj1 方言，注册成虚拟插件，
/// 从而让兼容源复用现有的 `plugin.home/category/detail/play` 播放链路。
///
/// 与 `desktop/rust/src/compat/runtime.rs`、Android `core/compat/CompatRuntime.kt` 同构；
/// JS 模板放在 `shared/compat-js/`（三端共用一份，禁止端上各写一份 —— 会漂移）。
enum CompatRuntime {

    /// 虚拟插件 id 前缀。必须是反向域名格式（≥3 段、小写、点分隔）以通过 `PluginManifest.problems`。
    static let virtualIDPrefix = "app.idj.compat"

    /// 适配器版本号。适配器是在**导入时**把源脚本转译成 idj1 虚拟插件并落盘的，
    /// 之后每次启动都直接用磁盘上那份 —— 改了适配器，老用户已导入的源不会跟着变。
    ///
    /// **改动任何 `*ToIdj1` 的行为时必须 +1。**
    static let adapterVersion = 3

    enum TemplateError: LocalizedError {
        case missing(String)
        var errorDescription: String? {
            if case .missing(let name) = self { return "兼容层资源缺失：\(name)（compat-js 未打进 App bundle）" }
            return nil
        }
    }

    private final class BundleToken {}

    private static let cache = NSCache<NSString, NSString>()

    /// 读共享 JS 模板（`shared/compat-js/` 以 bundle 目录 "compat-js" 打进 App）。
    static func js(_ name: String) throws -> String {
        if let hit = cache.object(forKey: name as NSString) { return hit as String }
        let stem = (name as NSString).deletingPathExtension
        var bundles: [Bundle] = [Bundle.main, Bundle(for: BundleToken.self)]
        bundles += Bundle.allBundles
        bundles += Bundle.allFrameworks
        for bundle in bundles {
            if let url = bundle.url(forResource: stem, withExtension: "js", subdirectory: "compat-js"),
               let text = try? String(contentsOf: url, encoding: .utf8) {
                cache.setObject(text as NSString, forKey: name as NSString)
                return text
            }
        }
        throw TemplateError.missing(name)
    }

    /// 兼容源 id（`js:xxx` / `py:xxx` / `xbpq:xxx` / `guoapp:xxx`）→ 稳定的反向域名虚拟插件 id。
    static func virtualPluginID(_ compatID: String) -> String {
        let digest = SHA256.hash(data: Data(compatID.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(virtualIDPrefix).\(hex)"
    }

    /// CatPawOpen JS 源 → idj1。
    static func jsSourceToIdj1(_ source: String) throws -> String {
        try js("catpaw_prelude.js") + "\n" + source + "\n" + (try js("catpaw_tail.js"))
    }

    /// 小果模块 → idj1。`module`/`exports` shim 由宿主的 idj1 包装层提供。
    static func moduleSourceToIdj1(source: String, sourceID: String, manifestJSON: String, baseURL: String) throws -> String {
        let manifest = (try? JSONSerialization.jsonObject(with: Data(manifestJSON.utf8))) as? [String: Any] ?? [:]
        let ctx: [String: Any] = ["source": sourceID, "manifest": manifest, "baseUrl": baseURL]
        return try "'use strict';\n"
            + "const __compat = " + Self.json(ctx) + ";\n"
            + source + "\n"
            + (try js("common_helpers.js"))
            + (try js("module_tail.js"))
    }

    /// py 源 → idj1：真实执行交给内嵌 CPython，脚本只做协议与数据形态转换。
    static func pySourceToIdj1(path: String, name: String) throws -> String {
        try "'use strict';\n"
            + "const __compat = " + Self.json(["path": path, "name": name]) + ";\n"
            + (try js("common_helpers.js"))
            + (try js("py_tail.js"))
    }

    /// XBPQ 规则 → idj1。规则本体不进 JS，交给规则引擎解析。
    static func xbpqSourceToIdj1(path: String, name: String, rule: String) throws -> String {
        try "'use strict';\n"
            + "const __compat = " + Self.json(["path": path, "name": name, "rule": rule]) + ";\n"
            + (try js("common_helpers.js"))
            + (try js("xbpq_tail.js"))
    }

    /// 生成可传给 `PluginStore` 安装的 .idjplugin archive JSON。
    static func virtualPluginArchive(
        compatID: String,
        name: String,
        script: String,
        hosts: [String],
        context: [String: Any]
    ) -> String {
        let vpid = virtualPluginID(compatID)
        // validate_manifest 要求 permissions.http 至少 1 个域名
        var http = ["example.com"]
        for raw in hosts {
            var host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            for prefix in ["https://", "http://"] where host.hasPrefix(prefix) { host.removeFirst(prefix.count) }
            host = String(host.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)[0])
            host = host.trimmingCharacters(in: .whitespaces)
            if host.isEmpty || http.contains(host) { continue }
            http.append(host)
        }
        let manifest: [String: Any] = [
            "schema": 1,
            "id": vpid,
            "name": String(name.prefix(40)),
            "version": "1.0.0",
            "author": ["name": "兼容层"],
            "type": "shortdrama",
            "adult": false,
            "minAppVersion": "1.5",
            "entry": "main.js",
            "description": "idj-compat-context:" + Self.json(context),
            "permissions": ["http": http, "storage": true],
            // `danmaku` 必须声明：宿主只对声明了该能力的插件在 play() 之后追问一次弹幕。
            "capabilities": ["home", "category", "detail", "play", "search", "danmaku"],
        ]
        return Self.json(["manifest": manifest, "files": ["main.js": script]])
    }

    /// 稳定 JSON（键排序，避免同一份源两次导出的字节不同）。
    static func json(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
