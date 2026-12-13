import Foundation

/// 兼容层执行器的宿主侧入口（与 Android `core/compat/CompatExec.kt` 同构）。
///
/// core 不依赖具体运行时：iOS 是内嵌 CPython（`PythonEngine`）+ 规则引擎，由 App 注入。
/// 两个方法都必须**同步返回**（宿主在校验线程上调用），失败抛 `PluginError`。
protocol CompatExec: AnyObject {
    /// `host.compat.pyCall({path, request})`：在 py 源脚本里调 `categories/catalog/detail/resolve`。
    ///
    /// `hostCall` 是 py 源反向调用宿主的通道（`_idj_http` / `Crypto` shim 的
    /// `call("http"|"inflate"|"cipher"|"hash"|"rsa", …)`），返回 `{"ok":…,"data"|"error":…}` 的 JSON 文本。
    func pyCall(path: String, request: [String: Any], hostCall: ((String, String) -> String)?) throws -> Any?

    /// `host.compat.xbpq({path,name,rule,action,…})`：用 XBPQ 规则引擎执行。
    func xbpq(rule: String, name: String, payload: [String: Any]) throws -> Any?

    /// py 运行时是否可用（缺运行时必须显式报错而不是静默空列表）。
    var pyAvailable: Bool { get }
    /// XBPQ 规则引擎是否可用。
    var xbpqAvailable: Bool { get }
}

/// 内嵌 CPython 的 py 兼容源执行器。
///
/// 与桌面端同构：`shared/py-host/idj_py_host.py` 负责 Spider 装载与动作分发，
/// `shared/py-host/idj_compat_runner.py` 把 `handle(path, request)` 暴露成 PythonEngine
/// 的 `load/call` 协议，`_idj_host` 原生桥把 HTTP/加解密回调送回 [PluginHostContext]。
final class CompatPyExec: CompatExec, @unchecked Sendable {

    /// PythonEngine 的宿主回调路由按 key 分发；这个对象就是某个 py 源的宿主出口。
    private final class HostBox: ScriptHosting {
        let tag = NSObject()
        var handler: ((String, String) -> String)?
        func call(_ name: String, _ argsJson: String) -> String {
            handler?(name, argsJson) ?? #"{"ok":false,"error":"宿主未就绪"}"#
        }
        func endCall() {}
    }

    private let box = HostBox()
    private let lock = NSLock()
    private var loaded = Set<String>()
    private let xbpqEngine: CompatExec?

    init(xbpq: CompatExec? = nil) {
        xbpqEngine = xbpq
    }

    var pyAvailable: Bool { PythonRuntime.isAvailable }

    var xbpqAvailable: Bool { xbpqEngine?.xbpqAvailable ?? false }

    func pyCall(path: String, request: [String: Any], hostCall: ((String, String) -> String)?) throws -> Any? {
        guard PythonRuntime.isAvailable else {
            throw PluginError.runtime(code: "E_PY_UNSUPPORTED", message: "本版本未包含 Python 运行时，py 源无法执行")
        }
        guard !path.isEmpty else {
            throw PluginError.runtime(code: "E_PY_PATH", message: "py 源脚本路径为空")
        }
        let key = "compat:" + CompatStore.shortHash(path)
        let argsJSON = CompatRuntime.json(request)
        box.handler = hostCall
        defer { box.handler = nil }

        do {
            if !isLoaded(key) {
                try PythonEngine.shared.load(key: key, source: path, ext: "compat", siteKey: "", url: "",
                                             host: box, runner: "idj_compat_runner")
                markLoaded(key)
            }
            let raw = try PythonEngine.shared.call(key: key, method: "handle", argsJson: argsJSON)
            let reply = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] ?? [:]
            guard (reply["ok"] as? Bool) == true else {
                let message = (reply["error"] as? String) ?? "py 源执行失败"
                throw PluginError.runtime(code: "E_PY", message: message)
            }
            return reply["data"] ?? NSNull()
        } catch let error as PluginError {
            throw error
        } catch {
            throw PluginError.runtime(code: "E_PY", message: error.localizedDescription)
        }
    }

    func xbpq(rule: String, name: String, payload: [String: Any]) throws -> Any? {
        guard let xbpqEngine else {
            throw PluginError.runtime(code: "E_XBPQ_UNSUPPORTED", message: "本版本未包含 XBPQ 规则引擎")
        }
        return try xbpqEngine.xbpq(rule: rule, name: name, payload: payload)
    }

    private func isLoaded(_ key: String) -> Bool { lock.lock(); defer { lock.unlock() }; return loaded.contains(key) }
    private func markLoaded(_ key: String) { lock.lock(); loaded.insert(key); lock.unlock() }
}

/// 全局兼容层入口：App 生命周期内只有一份落库与执行器。
enum CompatLayer {
    /// 兼容源落库：`<applicationSupport>/compat/`（与插件目录 `Plugins/` 平级，互不影响）。
    static let store = CompatStore(root: PluginPaths.root.deletingLastPathComponent())
    /// py 沙箱执行器（内嵌 CPython；XBPQ 引擎接入后从 init 传入）。
    static let exec: CompatExec = CompatPyExec()

    /// 注册/卸载虚拟插件（实现方是 @MainActor 的 PluginStore）。
    static let installer: CompatStore.VirtualInstaller = CompatPluginInstaller()
}

/// 把 CompatStore 的安装动作转给 PluginStore（主线程）。
private final class CompatPluginInstaller: CompatStore.VirtualInstaller {
    func installArchive(_ archive: String, virtualID: String) async throws {
        try await MainActor.run {
            let pending = try PluginInstaller.prepare(bundle: Data(archive.utf8), origin: "compat")
            try PluginStore.shared.commit(pending)
        }
    }

    func uninstallPlugin(_ virtualID: String) async {
        await MainActor.run { PluginStore.shared.uninstall(virtualID) }
    }
}
