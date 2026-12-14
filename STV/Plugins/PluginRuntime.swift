import Foundation
import CQuickJS
import Security

/// Dedicated thread per plugin (8 MB stack; QuickJS stack cap 2 MB). Jobs run strictly one at a time.
final class PluginThread: Thread, @unchecked Sendable {
    private let cond = NSCondition()
    private var jobs: [() -> Void] = []
    private var stopping = false

    init(name: String) {
        super.init()
        self.name = name
        stackSize = 8 << 20
        qualityOfService = .userInitiated
    }

    override func main() {
        while true {
            cond.lock()
            while jobs.isEmpty && !stopping { cond.wait() }
            if jobs.isEmpty && stopping { cond.unlock(); return }
            let job = jobs.removeFirst()
            cond.unlock()
            autoreleasepool { job() }
        }
    }

    func enqueue(_ job: @escaping () -> Void) {
        cond.lock(); jobs.append(job); cond.signal(); cond.unlock()
    }

    func stop() { cond.lock(); stopping = true; cond.signal(); cond.unlock() }
}

/// What a plugin's host calls can touch: its own manifest, its own cookie jar / storage / settings / log.
final class PluginHostContext: @unchecked Sendable {
    final class PolicyBox: @unchecked Sendable {
        private let lock = NSLock()
        private let baseDomains: [String]
        private var extraDomains: [String]
        private var cached: DomainPolicy

        init(baseDomains: [String], extraDomains: [String]) {
            self.baseDomains = baseDomains
            self.extraDomains = extraDomains
            self.cached = DomainPolicy(baseDomains + extraDomains)
        }

        func policy() -> DomainPolicy {
            lock.lock(); defer { lock.unlock() }
            return cached
        }

        func add(_ ruleText: String) {
            lock.lock()
            if !extraDomains.contains(ruleText) {
                extraDomains.append(ruleText)
                cached = DomainPolicy(baseDomains + extraDomains)
            }
            lock.unlock()
        }
    }

    let id: String
    let manifest: PluginManifest
    let dir: URL
    let net: PluginNet
    let html = HTMLSession()
    private let policyBox: PolicyBox
    private var settings: [String: String]
    private let lock = NSLock()
    private var kv: [String: Any]
    private var requestsThisCall = 0
    static let maxRequestsPerCall = 60
    static let storageLimit = 1 << 20
    var learnedUA: String?

    /// 兼容源虚拟插件的执行器（py 沙箱 / 规则引擎）。仅 `app.idj.compat.*` 插件被注入；
    /// nil 时 `compat.*` 分支会明确报 E_UNSUPPORTED，不静默返回空。
    var compat: CompatExec?

    init(manifest: PluginManifest, dir: URL, settings: [String: String], extraDomains: [String], learnedUA: String?) {
        id = manifest.id
        self.manifest = manifest
        self.dir = dir
        self.settings = settings
        self.learnedUA = learnedUA
        let jar = PluginCookieJar(file: dir.appendingPathComponent("cookies.plist"), persistSessionCookies: manifest.allowsLogin)
        let box = PolicyBox(baseDomains: manifest.httpDomains, extraDomains: extraDomains)
        self.policyBox = box
        let rules = manifest.cookieShareRules
        let pid = manifest.id
        let pname = manifest.name
        net = PluginNet(
            pluginID: pid,
            jar: jar,
            policy: { box.policy() },
            shareRules: { rules },
            onUnauthorizedDomain: { host in
                PluginDomainAuthorizer.requestApprovalBlocking(
                    pluginID: pid,
                    pluginName: pname,
                    host: host,
                    isAlreadyAllowed: { box.policy().allows(host) },
                    onGrant: { box.add($0) }
                )
            },
            log: { PluginLog.add(pid, $0) }
        )
        let f = dir.appendingPathComponent("storage.json")
        kv = (try? Data(contentsOf: f)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }

    func addExtraDomain(_ ruleText: String) {
        policyBox.add(ruleText)
    }

    func beginCall() { requestsThisCall = 0 }
    func endCall() { html.reset() }

    static let defaultUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Mobile/15E148 Safari/604.1"

    func handle(_ name: String, _ argsJSON: String) -> Result<String?, PluginError> {
        do {
            let a = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8), options: [.fragmentsAllowed])) as? [String: Any] ?? [:]
            func str(_ k: String) -> String { a[k] as? String ?? (a[k].map { "\($0)" } ?? "") }
            func out(_ v: Any) throws -> String? {
                let d = try JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed])
                return String(decoding: d, as: UTF8.self)
            }
            switch name {
            case "host.version": return .success(try out(["app": AppInfo.pluginCompatVersion, "spec": "idj1"]))
            case "host.has":
                var caps: Set<String> = ["http", "http.direct", "http.cookies", "cookie", "cookieShare", "html", "crypto.hash", "crypto.hmac", "crypto.aes", "crypto.rsa", "codec", "m3u8", "storage", "settings", "url",
                                         "image.stripes", "image.aes"]
                // 只有真的接了执行器才声明能力：缺 py 运行时必须让源显式报 unsupported，
                // 而不是拿到一个「能调但永远空」的 compat.py。
                if let compat {
                    caps.insert("compat")
                    if compat.pyAvailable { caps.insert("compat.py") }
                    // XBPQ 由 Swift 规则引擎提供，与 py 运行时无关（无 Python 版本也能跑）。
                    if xbpqRunner.available { caps.insert("compat.xbpq") }
                }
                return .success(try out(caps.contains(str("cap"))))
            case "http.request": return .success(try out(try httpRequest(a)))
            case "http.allowed": return .success(try out(URL(string: str("url")).map(net.allowed) ?? false))
            case "cookie.get": return .success(try out(try cookieGet(a)))
            case "cookie.set":
                try cookieSet(a)
                return .success(nil)
            case "html.parse": return .success(try out(try html.parse(str("text"))))
            case "html.select": return .success(try out(try html.select(a["id"] as? Int ?? 0, str("q"), first: a["first"] as? Bool ?? false)))
            case "html.text": return .success(try out(try html.text(a["id"] as? Int ?? 0)))
            case "html.html": return .success(try out(try html.html(a["id"] as? Int ?? 0, outer: false)))
            case "html.outer": return .success(try out(try html.html(a["id"] as? Int ?? 0, outer: true)))
            case "html.attr": return .success(try out(try html.attr(a["id"] as? Int ?? 0, str("k"))))
            case "url.resolve":
                let base = URL(string: str("base"))
                return .success(try out(URL(string: str("rel"), relativeTo: base)?.absoluteString ?? str("rel")))
            case "crypto.hash":
                let d = try PluginCrypto.decode(str("data"), a["in"] as? String)
                return .success(try out(try PluginCrypto.encode(try PluginCrypto.hash(alg: str("alg"), d), a["out"] as? String)))
            case "crypto.hmac":
                let k = try PluginCrypto.decode(str("key"), a["keyEncoding"] as? String)
                let d = try PluginCrypto.decode(str("data"), a["in"] as? String)
                return .success(try out(try PluginCrypto.encode(try PluginCrypto.hmac(alg: str("alg"), key: k, d), a["out"] as? String)))
            case "crypto.aes":
                let enc = str("op") == "encrypt"
                let kenc = a["keyEncoding"] as? String
                let key = try PluginCrypto.decode(str("key"), kenc)
                let iv = a["iv"] as? String
                let aadStr = a["aad"] as? String
                let aad: Data? = try aadStr.flatMap { $0.isEmpty ? nil : try PluginCrypto.decode($0, a["aadEncoding"] as? String ?? kenc) }
                let data = try PluginCrypto.decode(str("data"), a["in"] as? String ?? (enc ? "utf8" : "base64"))
                let r = try PluginCrypto.aes(encrypt: enc, mode: a["mode"] as? String ?? "cbc", key: key,
                                             iv: try iv.map { try PluginCrypto.decode($0, a["ivEncoding"] as? String ?? kenc) },
                                             data: data, padding: (a["padding"] as? String ?? "pkcs7") != "none", aad: aad)
                return .success(try out(try PluginCrypto.encode(r, a["out"] as? String ?? (enc ? "base64" : "utf8"))))
            case "crypto.rsa":
                let pem = str("publicKeyPem")
                let data = try PluginCrypto.decode(str("data"), a["in"] as? String)
                if str("op") == "verify" {
                    let sig = try PluginCrypto.decode(str("signature"), "base64")
                    return .success(try out(try PluginCrypto.rsaVerify(pem: pem, data: data, signature: sig, hash: a["hash"] as? String ?? "sha256")))
                }
                let r = try PluginCrypto.rsaEncrypt(pem: pem, data: data, oaep: str("padding") == "oaep")
                return .success(try out(try PluginCrypto.encode(r, a["out"] as? String ?? "base64")))
            case "crypto.random":
                let n = min(max(a["n"] as? Int ?? 16, 1), 1024)
                return .success(try out(Bytes.hex(Bytes.random(n))))
            case "codec.convert":
                let d = try PluginCrypto.decode(str("data"), a["from"] as? String)
                return .success(try out(try PluginCrypto.encode(d, a["to"] as? String)))
            case "codec.gunzip":
                let d = try PluginCrypto.decode(str("data"), "base64")
                return .success(try out(String(decoding: try PluginCrypto.gunzip(d), as: UTF8.self)))
            case "codec.unpack": return .success(try out(JSUnpacker.unpack(str("js")) ?? ""))
            case "m3u8.parse": return .success(try out(PluginM3U8.parse(str("text"), base: URL(string: str("base")))))
            case "storage.get":
                try needStorage()
                lock.lock(); let v = kv[str("k")]; lock.unlock()
                return .success(try out(v ?? NSNull()))
            case "storage.set", "storage.remove":
                try needStorage()
                lock.lock()
                var next = kv
                if name == "storage.remove" || a["v"] is NSNull { next[str("k")] = nil } else { next[str("k")] = a["v"] }
                let data = (try? JSONSerialization.data(withJSONObject: next)) ?? Data()
                guard data.count <= Self.storageLimit else { lock.unlock(); throw PluginError.runtime(code: "E_STORAGE_FULL", message: "插件存储超过 1MB") }
                kv = next
                lock.unlock()
                try? data.write(to: dir.appendingPathComponent("storage.json"), options: .atomic)
                return .success(nil)
            case "settings.all":
                var visible = settings
                for s in manifest.settings ?? [] where s.type == "secret" { visible[s.key] = "@@secret:\(s.key)@@" }
                for s in manifest.settings ?? [] where visible[s.key] == nil { visible[s.key] = s.default ?? "" }
                return .success(try out(visible))
            case "log":
                PluginLog.add(id, "📝 " + String(str("m").prefix(500)))
                return .success(nil)
            // ---- 兼容层（小果模块 / JS / PY / XBPQ 虚拟插件专用）----
            case "compat.meta": return .success(try out(compatMeta(str("key")) ?? NSNull()))
            case "compat.id":
                let kind = str("kind"), did = str("id"), ckey = str("key")
                return .success(try out(kind == "chapter" ? "\(manifest.name):\(did):\(ckey)" : "\(manifest.name):\(did)"))
            case "compat.fetch": return .success(try out(try compatFetch(a)))
            case "compat.pyCall": return .success(try out(try compatPyCall(a)))
            case "compat.xbpq": return .success(try out(try compatXbpq(a)))
            default:
                throw PluginError.runtime(code: "E_UNSUPPORTED", message: "未知的宿主能力 \(name)")
            }
        } catch let e as PluginError {
            return .failure(e)
        } catch {
            return .failure(.runtime(code: "E_INTERNAL", message: error.localizedDescription))
        }
    }

    private func needStorage() throws {
        guard manifest.allowsStorage else { throw PluginError.runtime(code: "E_PERMISSION", message: "manifest 没有声明 permissions.storage") }
    }

    private func needLogin() throws {
        guard manifest.allowsLogin else { throw PluginError.runtime(code: "E_PERMISSION", message: "manifest 没有声明 permissions.login") }
    }

    private static func sanitizeCookieMap(_ raw: Any?) -> [String: String] {
        guard let dict = raw as? [String: Any], !dict.isEmpty else { return [:] }
        var out: [String: String] = [:]
        for (k, v) in dict {
            let name = k.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name.count <= 128,
                  !name.contains(where: { $0 == ";" || $0 == "=" || $0 == "\r" || $0 == "\n" || $0.isWhitespace }) else { continue }
            let val = "\(v)".replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            guard val.count <= 4096, !val.contains(";") else { continue }
            out[name] = val
        }
        return out
    }

    private func cookieGet(_ a: [String: Any]) throws -> Any {
        try needLogin()
        guard let url = URL(string: substituteSecrets(a["url"] as? String ?? "")) else {
            throw PluginError.runtime(code: "E_PERMISSION", message: "地址无效")
        }
        try net.check(url)
        let cs = net.jar.cookies(for: url, shareRules: manifest.cookieShareRules)
        let name = (a["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty {
            return cs.first(where: { $0.name == name })?.value ?? NSNull()
        }
        var map: [String: String] = [:]
        for c in cs where map[c.name] == nil { map[c.name] = c.value }
        return map
    }

    private func cookieSet(_ a: [String: Any]) throws {
        try needLogin()
        guard let url = URL(string: substituteSecrets(a["url"] as? String ?? "")), let host = url.host?.lowercased() else {
            throw PluginError.runtime(code: "E_PERMISSION", message: "地址无效")
        }
        try net.check(url)
        let name = (a["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 128,
              !name.contains(where: { $0 == ";" || $0 == "=" || $0 == "\r" || $0 == "\n" || $0.isWhitespace }) else {
            throw PluginError.runtime(code: "E_PARSE", message: "Cookie 名称不合法")
        }
        let val = substituteSecrets(a["value"] as? String ?? "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        guard val.count <= 4096, !val.contains(";") else {
            throw PluginError.runtime(code: "E_PARSE", message: "Cookie 值不合法")
        }
        let props: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: val,
            .domain: host,
            .path: "/",
            .expires: Date(timeIntervalSinceNow: 30 * 24 * 3600),
        ]
        if let hc = HTTPCookie(properties: props) {
            net.jar.add([hc])
        }
    }

    /// `@@secret:key@@` → Keychain value, only ever inside a request to an allow-listed host.
    func substituteSecrets(_ s: String) -> String {
        guard s.contains("@@secret:") else { return s }
        var r = s
        for st in manifest.settings ?? [] where st.type == "secret" {
            let token = "@@secret:\(st.key)@@"
            if r.contains(token) { r = r.replacingOccurrences(of: token, with: PluginSecrets.get(id, st.key) ?? "") }
        }
        return r
    }

    // MARK: - 兼容层（与 Android `PluginHost.compat*` 逐函数对齐）

    /// `idj-compat-context:{…}` 塞在 manifest.description 里（与 desktop `state/compat.rs` 同约定），
    /// 不额外改持久化 schema。
    private lazy var compatContext: [String: Any] = {
        let text = manifest.description ?? ""
        guard text.hasPrefix("idj-compat-context:") else { return [:] }
        let json = String(text.dropFirst("idj-compat-context:".count))
        return (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
    }()

    private func compatMeta(_ key: String) -> Any? {
        if key.isEmpty { return compatContext }
        if let value = compatContext[key] { return value }
        switch key {
        case "source": return manifest.name
        case "preferredSite": return (compatContext["baseUrl"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        default: return nil
        }
    }

    /// 模块方言的抓取：`referer`/`userAgent`/`cookie` 是**顶层字段**（guoappxp `jsTextRequest` 的形状），
    /// `http.request` 只认 `headers` —— 不翻译就会把请求头整条丢掉（a123 详情页没 Referer 直接 403）。
    private func compatFetch(_ a: [String: Any]) throws -> [String: Any] {
        var req = a
        if let timeout = a["timeoutMs"] as? Int { req["timeout"] = timeout }
        if (a["noRedirect"] as? Bool) == true { req["redirect"] = "manual" }
        var headers = (a["headers"] as? [String: Any]) ?? [:]
        func fill(_ field: String, _ header: String) {
            let value = (a[field] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return }
            if !headers.keys.contains(where: { $0.caseInsensitiveCompare(header) == .orderedSame }) { headers[header] = value }
            req.removeValue(forKey: field)
        }
        fill("referer", "Referer")
        fill("referrer", "Referer")
        fill("userAgent", "User-Agent")
        fill("user_agent", "User-Agent")
        fill("cookie", "Cookie")
        let binary = (a["binary"] as? Bool) ?? false
        req.removeValue(forKey: "binary")
        if (req["responseType"] as? String ?? "").isEmpty { req["responseType"] = binary ? "base64" : "text" }
        req["headers"] = headers
        return try httpRequest(req)
    }

    private func compatPyCall(_ a: [String: Any]) throws -> Any {
        guard let compat else { throw PluginError.runtime(code: "E_UNSUPPORTED", message: "本端未接入兼容层执行器") }
        guard compat.pyAvailable else {
            throw PluginError.runtime(code: "E_PY_UNSUPPORTED", message: "本版本未包含 Python 运行时，py 源无法执行")
        }
        let path = a["path"] as? String ?? ""
        guard !path.isEmpty else { throw PluginError.runtime(code: "E_PY_PATH", message: "py 源脚本路径为空") }
        let request = (a["request"] as? [String: Any]) ?? [:]
        let value = try compat.pyCall(path: path, request: request) { name, args in
            self.pyHostCall(name, args)
        }
        return value ?? NSNull()
    }

    /// XBPQ 规则引擎：跟宿主实例走（每次插件调用一个宿主），抓取复用 [httpRequest]，
    /// 所以域名白名单、UA、Cookie、限流、Cloudflare 处理与 js 源完全一致 —— 规则引擎
    /// 不允许自建 HTTP 通道，否则白名单形同虚设。
    private lazy var xbpqRunner = XbpqEngine { [weak self] spec, referer, headers in
        guard let host = self else {
            throw PluginError.runtime(code: "E_XBPQ", message: "宿主已释放")
        }
        return try host.xbpqFetch(spec, referer, headers)
    }

    private func compatXbpq(_ a: [String: Any]) throws -> Any {
        guard compat != nil else { throw PluginError.runtime(code: "E_UNSUPPORTED", message: "本端未接入兼容层执行器") }
        guard xbpqRunner.available else { throw PluginError.runtime(code: "E_XBPQ_UNSUPPORTED", message: "本版本未包含 XBPQ 规则引擎") }
        let rule = a["rule"] as? String ?? ""
        guard !rule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PluginError.runtime(code: "E_XBPQ", message: "XBPQ 规则为空")
        }
        return try xbpqRunner.run(ruleText: rule, name: a["name"] as? String ?? "兼容源", payload: a)
    }

    /// XBPQ 规则的抓取出口：`spec` 形如 `url` 或 `url;post;body`，返回**已按页面
    /// charset 解码**的文本（GBK 站点不转码，后面所有截取都是乱码）。
    private func xbpqFetch(_ spec: String, _ referer: String, _ headers: [String: String]) throws -> String {
        let parts = spec.components(separatedBy: ";")
        let address = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        if address.isEmpty { throw PluginError.runtime(code: "E_XBPQ", message: "规则地址为空") }
        let post = parts.count > 1 && parts[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "post"
        var outHeaders = headers
        func has(_ name: String) -> Bool {
            outHeaders.keys.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
        }
        if !referer.isEmpty && !has("Referer") { outHeaders["Referer"] = referer }
        if post && !has("Content-Type") { outHeaders["Content-Type"] = "application/x-www-form-urlencoded" }
        var req: [String: Any] = ["url": address, "headers": outHeaders, "responseType": "text"]
        if post {
            req["method"] = "POST"
            req["body"] = parts.count > 2 ? parts[2...].joined(separator: ";") : ""
            req["bodyType"] = "text"
        }
        let response = try httpRequest(req)
        return (response["body"] as? String) ?? ""
    }

    /// py 源的宿主回调（桌面 `py_host_exec` 的 iOS 等价）。`_idj_http` / `Crypto` shim
    /// 会 `call("http"|"inflate"|"cipher"|"hash"|"rsa", …)`：HTTP 走本类已有实现
    /// （UA/Referer/Cookie/SSRF 白名单与 js 源完全一致），加解密复用 `crypto.*` 分支。
    private func pyHostCall(_ name: String, _ argsJSON: String) -> String {
        func ok(_ value: Any) -> String { CompatRuntime.json(["ok": true, "data": value]) }
        func fail(_ message: String) -> String { CompatRuntime.json(["ok": false, "error": message]) }
        let args = RT.object(argsJSON) ?? [:]
        do {
            switch name {
            case "http": return ok(try pyHTTP(args))
            case "inflate": return ok(try pyInflate(args))
            case "cipher", "hash", "rsa": return ok(try pyCrypto(name, args))
            default: return fail("宿主不支持的回调：\(name)")
            }
        } catch {
            return fail(error.localizedDescription)
        }
    }

    private func pyHTTP(_ a: [String: Any]) throws -> [String: Any] {
        var req: [String: Any] = [
            "url": a["url"] as? String ?? "",
            "method": a["method"] as? String ?? "GET",
            "timeout": min(max((a["timeout"] as? Int) ?? 25_000, 1_000), 55_000),
            "redirect": ((a["redirect"] as? Bool) ?? true) ? "follow" : "manual",
            "responseType": "base64",
        ]
        if let headers = a["headers"] as? [String: Any] { req["headers"] = headers }
        if let body = a["bodyB64"] as? String, !body.isEmpty {
            req["body"] = body
            req["bodyType"] = "base64"
        }
        let r = try httpRequest(req)
        // py ABI 要求 name -> [values]（多值），`set-cookie` 依赖它逐条还原。
        var headers: [String: [String]] = [:]
        for (k, v) in (r["headers"] as? [String: String]) ?? [:] { headers[k] = [v] }
        let status = r["status"] as? Int ?? 0
        return [
            "status": status,
            "code": status,           // 两个 ABI 版本：早期 i短剧读 code，iDuanJu/guoappxp 读 status
            "url": r["url"] as? String ?? "",
            "headers": headers,
            "body": r["body"] as? String ?? "",
        ]
    }

    private func pyInflate(_ a: [String: Any]) throws -> String {
        guard let raw = Data(base64Encoded: a["b64"] as? String ?? "") else {
            throw PluginError.runtime(code: "E_PY", message: "inflate 输入不是合法 base64")
        }
        let kind = a["kind"] as? String ?? "gzip"
        let out: Data
        switch kind {
        case "gzip": out = try PluginCrypto.gunzip(raw)
        case "deflate": out = try (raw as NSData).decompressed(using: .zlib) as Data
        default: throw PluginError.runtime(code: "E_UNSUPPORTED", message: "不支持的压缩格式：\(kind)")
        }
        return out.base64EncodedString()
    }

    private func pyCrypto(_ name: String, _ a: [String: Any]) throws -> Any {
        switch name {
        case "cipher":
            let alg = a["alg"] as? String ?? "aes"
            guard alg.caseInsensitiveCompare("aes") == .orderedSame else {
                throw PluginError.runtime(code: "E_UNSUPPORTED", message: "py 源只接入了 AES 分组算法，收到 \(alg)")
            }
            let pad = a["pad"] as? String ?? "pkcs7"
            var req: [String: Any] = [
                "op": ((a["encrypt"] as? Bool) ?? true) ? "encrypt" : "decrypt",
                "mode": a["mode"] as? String ?? "cbc",
                "padding": (pad.caseInsensitiveCompare("none") == .orderedSame || pad.caseInsensitiveCompare("zero") == .orderedSame) ? "none" : "pkcs7",
                "key": a["keyB64"] as? String ?? "",
                "keyEncoding": "base64",
                "data": a["dataB64"] as? String ?? "",
                "in": "base64",
                "out": "base64",
            ]
            if let iv = a["ivB64"] as? String, !iv.isEmpty { req["iv"] = iv; req["ivEncoding"] = "base64" }
            return try cryptoRPC("crypto.aes", req)
        case "hash":
            // ABI 约定这一支返回 hex（py 侧 `bytes.fromhex(call("hash", …))`）。
            return try cryptoRPC("crypto.hash", [
                "alg": a["alg"] as? String ?? "md5",
                "data": a["b64"] as? String ?? "",
                "in": "base64",
                "out": "hex",
            ])
        default:
            var req: [String: Any] = [
                "op": a["op"] as? String ?? "encrypt",
                "publicKeyPem": a["key"] as? String ?? "",
                "data": a["dataB64"] as? String ?? "",
                "in": "base64",
                "out": "base64",
                "hash": a["hash"] as? String ?? "sha256",
                "padding": a["pad"] as? String ?? "pkcs1",
            ]
            if let sig = a["sigB64"] as? String, !sig.isEmpty { req["signature"] = sig }
            return try cryptoRPC("crypto.rsa", req)
        }
    }

    /// 复用 `handle()` 里已有的 crypto 分支，省掉一份加解密实现。
    private func cryptoRPC(_ name: String, _ args: [String: Any]) throws -> Any {
        guard let text = try handle(name, CompatRuntime.json(args)).get(), !text.isEmpty else { return NSNull() }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])) ?? NSNull()
    }

    private func httpRequest(_ a: [String: Any]) throws -> [String: Any] {
        requestsThisCall += 1
        guard requestsThisCall <= Self.maxRequestsPerCall else {
            throw PluginError.runtime(code: "E_RATE_LIMIT", message: "单次调用最多 \(Self.maxRequestsPerCall) 个请求")
        }
        guard let url = URL(string: substituteSecrets(a["url"] as? String ?? "")) else { throw PluginError.runtime(code: "E_PERMISSION", message: "地址无效") }
        var req = URLRequest(url: url)
        req.httpMethod = (a["method"] as? String ?? "GET").uppercased()
        req.setValue(learnedUA ?? Self.defaultUA, forHTTPHeaderField: "User-Agent")
        req.setValue("zh-CN,zh;q=0.9,en;q=0.7", forHTTPHeaderField: "Accept-Language")
        for (k, v) in a["headers"] as? [String: Any] ?? [:] { req.setValue(substituteSecrets("\(v)"), forHTTPHeaderField: k) }
        if let body = a["body"], !(body is NSNull) {
            switch a["bodyType"] as? String ?? (body is String ? "text" : "json") {
            case "json":
                req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.fragmentsAllowed])
                if req.value(forHTTPHeaderField: "Content-Type") == nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
            case "form":
                let o = body as? [String: Any] ?? [:]
                let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._*"))
                req.httpBody = Data(o.keys.sorted().map { k in
                    "\(k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k)=\(substituteSecrets("\(o[k]!)").addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
                }.joined(separator: "&").utf8)
                if req.value(forHTTPHeaderField: "Content-Type") == nil { req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type") }
            case "base64": req.httpBody = try PluginCrypto.decode("\(body)", "base64")
            default: req.httpBody = Data(substituteSecrets("\(body)").utf8)
            }
        }
        let timeout = min(Double(a["timeout"] as? Int ?? 20_000) / 1000, 60)
        let follow = (a["redirect"] as? String ?? "follow") != "manual"
        let direct = (a["direct"] as? Bool) ?? false
        let extraCookies = Self.sanitizeCookieMap(a["cookies"]).mapValues { substituteSecrets($0) }
        wantJSON = (a["responseType"] as? String) == "json"
        var r = try net.perform(req, follow: follow, timeout: timeout, direct: direct, extraCookies: extraCookies)
        var text: String? = nil
        if (a["responseType"] as? String ?? "text") != "base64" { text = Self.decodeText(r.body, contentType: r.headers["content-type"]) }
        let cfMode = a["cloudflare"] as? String ?? "auto"
        if let t = text, CFDetect.isChallenge(status: r.status, headers: r.headers, body: t) {
            guard manifest.allowsCF, cfMode != "off" else {
                PluginLog.add(id, "⚠︎ \(url.host ?? "") 返回 Cloudflare 验证页（插件未申请 cloudflare 权限）")
                return pack(r, text)
            }
            PluginLog.add(id, "☁︎ \(url.host ?? "") 需要 Cloudflare 验证，后台验证中…")
            if PluginCF.solveBlocking(self, url: r.url) {
                req.setValue(learnedUA ?? Self.defaultUA, forHTTPHeaderField: "User-Agent")
                if let again = try? net.perform(req, follow: follow, timeout: timeout, direct: direct, extraCookies: extraCookies) {
                    let t2 = Self.decodeText(again.body, contentType: again.headers["content-type"])
                    if !CFDetect.isChallenge(status: again.status, headers: again.headers, body: t2) {
                        PluginLog.add(id, "☁︎ 验证通过，App 请求成功")
                        r = again
                        return pack(r, (a["responseType"] as? String) == "base64" ? nil : t2)
                    }
                }
                if req.httpMethod == "GET", let page = PluginCF.fetchBlocking(self, url: r.url) {
                    PluginLog.add(id, "☁︎ App 请求仍被拦，改用验证浏览器取页面")
                    return ["status": 200, "url": r.url.absoluteString, "headers": [String: String](), "body": page]
                }
            }
            throw PluginError.runtime(code: "E_CF_REQUIRED", message: r.url.absoluteString)
        }
        return pack(r, text)
    }

    private var wantJSON = false
    private func pack(_ r: PluginNet.Response, _ text: String?) -> [String: Any] {
        var body: Any = text ?? r.body.base64EncodedString()
        if wantJSON, let t = text {
            body = (try? JSONSerialization.jsonObject(with: Data(t.utf8), options: [.fragmentsAllowed])) ?? NSNull()
        }
        return ["status": r.status, "url": r.url.absoluteString, "headers": r.headers, "body": body]
    }

    static func decodeText(_ d: Data, contentType: String?) -> String {
        let ct = (contentType ?? "").lowercased()
        if ct.contains("gbk") || ct.contains("gb2312") || ct.contains("gb18030") {
            let enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
            if let s = String(data: d, encoding: enc) { return s }
        }
        if ct.contains("big5") {
            let enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue)))
            if let s = String(data: d, encoding: enc) { return s }
        }
        return String(decoding: d, as: UTF8.self)
    }
}

private let idjHostCallback: idj_host_fn = { opaque, name, args, isErr in
    guard let opaque, let name else { return nil }
    let ctx = Unmanaged<PluginHostContext>.fromOpaque(opaque).takeUnretainedValue()
    switch ctx.handle(String(cString: name), args.map { String(cString: $0) } ?? "null") {
    case .success(let s): return s.flatMap { strdup($0) }
    case .failure(let e): isErr?.pointee = 1; return strdup(e.json)
    }
}

/// One loaded plugin: its own thread, QuickJS runtime/heap and host context.
final class PluginInstance: @unchecked Sendable {
    static let memoryLimit = 64 << 20
    static let stackLimit = 2 << 20
    let manifest: PluginManifest
    let host: PluginHostContext
    private let thread: PluginThread
    private var box: OpaquePointer?
    private(set) var exported: Set<String> = []

    init(manifest: PluginManifest, source: String, dir: URL, settings: [String: String], extraDomains: [String], learnedUA: String?) throws {
        self.manifest = manifest
        host = PluginHostContext(manifest: manifest, dir: dir, settings: settings, extraDomains: extraDomains, learnedUA: learnedUA)
        // 兼容源虚拟插件才注入执行器：原生插件看不到 compat.*，也不会因缺运行时被误判。
        if manifest.id.hasPrefix(CompatRuntime.virtualIDPrefix + ".") { host.compat = CompatLayer.exec }
        thread = PluginThread(name: "plugin." + manifest.id)
        thread.start()
        var failure: PluginError?
        let sem = DispatchSemaphore(value: 0)
        let h = host
        thread.enqueue { [self] in
            let b = idj_new(Self.memoryLimit, Self.stackLimit, idjHostCallback, Unmanaged.passUnretained(h).toOpaque())
            var err: UnsafeMutablePointer<CChar>?
            if let b, idj_load(b, PluginPrelude.source, source, manifest.entry, 5, &err) == 0 {
                box = b
                exported = Set([
                    "init", "home", "category", "search", "detail", "play", "pages", "danmaku",
                    "filterPanel", "peopleRank", "person", "suggestions",
                    "charts", "playlists", "searchPlaylists", "playlistDetail", "daily", "fm", "lyrics", "artist", "album", "accountPlaylists",
                    "authQrStart", "authQrPoll",
                    "accountProfile", "accountLogout", "accountHistory", "accountReportProgress",
                    "accountFavorites", "accountSetFavorite",
                    // type: "novel" (SPEC_ZH §6.6)
                    "chapters", "content", "contentBatch", "reviews", "paragraphComments", "audioPlay",
                    "accountBookshelf", "accountSetBookshelf", "accountReportNovelProgress",
                ].filter { idj_has(b, $0) != 0 })
            } else {
                failure = err.map { PluginError.runtime(json: String(cString: $0)) } ?? .runtime(code: "E_INTERNAL", message: "QuickJS 初始化失败")
                if let err { idj_str_free(err) }
                if let b { idj_free(b) }
            }
            h.endCall()
            sem.signal()
        }
        sem.wait()
        if let failure { h.net.cancel(); thread.stop(); throw failure }
    }

    deinit { shutdown() }

    func shutdown() {
        guard let b = box else { return }
        box = nil
        let t = thread
        let h = host
        h.net.cancel()
        t.enqueue { idj_free(b); _ = h }
        t.stop()
    }

    /// Calls `default[fn](arg)` on the plugin thread. `timeout` limits script execution time (host calls excluded).
    func call(_ fn: String, _ arg: [String: Any], timeout: Double = 10) async throws -> Any {
        let argJSON = String(decoding: (try? JSONSerialization.data(withJSONObject: arg)) ?? Data("{}".utf8), as: UTF8.self)
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Any, Error>) in
            thread.enqueue { [self] in
                guard let b = box else { cont.resume(throwing: PluginError.runtime(code: "E_INTERNAL", message: "插件已停用")); return }
                host.beginCall()
                var err: UnsafeMutablePointer<CChar>?
                let r = idj_call(b, fn, argJSON, timeout, &err)
                host.endCall()
                if let r {
                    let s = String(cString: r)
                    idj_str_free(r)
                    let v = (try? JSONSerialization.jsonObject(with: Data(s.utf8), options: [.fragmentsAllowed])) ?? NSNull()
                    cont.resume(returning: v)
                } else {
                    let e = err.map { PluginError.runtime(json: String(cString: $0)) } ?? .runtime(code: "E_INTERNAL", message: "unknown")
                    if let err { idj_str_free(err) }
                    cont.resume(throwing: e)
                }
            }
        }
    }

    /// Tests: evaluate a snippet inside the same sandbox (still eval-less).
    func evalForTest(_ src: String) async throws -> Any {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Any, Error>) in
            thread.enqueue { [self] in
                guard let b = box else { cont.resume(throwing: PluginError.runtime(code: "E_INTERNAL", message: "no box")); return }
                var err: UnsafeMutablePointer<CChar>?
                if let r = idj_eval_script(b, src, 2, &err) {
                    let s = String(cString: r); idj_str_free(r)
                    cont.resume(returning: (try? JSONSerialization.jsonObject(with: Data(s.utf8), options: [.fragmentsAllowed])) ?? NSNull())
                } else {
                    let e = err.map { PluginError.runtime(json: String(cString: $0)) } ?? .runtime(code: "E_INTERNAL", message: "unknown")
                    if let err { idj_str_free(err) }
                    cont.resume(throwing: e)
                }
            }
        }
    }

    var memoryUsed: Int {
        let sem = DispatchSemaphore(value: 0)
        var n = 0
        thread.enqueue { [self] in if let b = box { n = idj_memory_used(b) }; sem.signal() }
        sem.wait()
        return n
    }
}

/// Plugin secrets (settings of type "secret"). Stored by the host in the Keychain; scripts only ever see the
/// `@@secret:key@@` handle, which the host substitutes inside requests to the plugin's own allow-listed domains.
enum PluginSecrets {
    static let service = "stv.plugin.secret"
    static func get(_ plugin: String, _ key: String) -> String? {
        let q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: plugin + "#" + key,
                                  kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]
        var r: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &r) == errSecSuccess, let d = r as? Data else { return nil }
        return String(decoding: d, as: UTF8.self)
    }
    static func set(_ plugin: String, _ key: String, _ value: String?) {
        let base: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: plugin + "#" + key]
        SecItemDelete(base as CFDictionary)
        guard let value, !value.isEmpty else { return }
        var add = base
        add[kSecValueData] = Data(value.utf8)
        add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
    static func removeAll(_ plugin: String, keys: [String]) { for k in keys { set(plugin, k, nil) } }
}

/// Per-plugin request / error log (memory ring, persisted to the plugin's directory).
enum PluginLog {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var rings: [String: [String]] = [:]
    static let limit = 300
    static let changed = Notification.Name("stv.plugin.log")
    private static let fmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm:ss"; return f }()

    static func add(_ id: String, _ line: String) {
        let l = fmt.string(from: Date()) + " " + line
        lock.lock()
        var r = rings[id] ?? load(id)
        r.append(l)
        if r.count > limit { r.removeFirst(r.count - limit) }
        rings[id] = r
        lock.unlock()
        #if DEBUG
        print("[plugin \(id)] \(line)")
        #endif
        persist(id)
    }

    static func lines(_ id: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        if rings[id] == nil { rings[id] = load(id) }
        return rings[id] ?? []
    }

    static func clear(_ id: String) {
        lock.lock()
        rings[id] = []
        pendingPersist.remove(id)
        lock.unlock()
        queue.async { try? "".write(to: file(id), atomically: true, encoding: .utf8) }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.changed, object: id)
        }
    }

    private static func file(_ id: String) -> URL { PluginPaths.dir(id).appendingPathComponent("log.txt") }
    private static func load(_ id: String) -> [String] {
        (try? String(contentsOf: file(id), encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
    }
    private static let queue = DispatchQueue(label: "stv.plugin.log", qos: .utility)
    nonisolated(unsafe) private static var pendingPersist: Set<String> = []
    private static func persist(_ id: String) {
        lock.lock()
        let scheduled = pendingPersist.insert(id).inserted
        lock.unlock()
        guard scheduled else { return }
        queue.asyncAfter(deadline: .now() + 2.0) {
            lock.lock()
            pendingPersist.remove(id)
            let snapshot = rings[id] ?? []
            lock.unlock()
            let text = snapshot.joined(separator: "\n")
            try? text.write(to: file(id), atomically: true, encoding: .utf8)
        }
    }
}

enum PluginPaths {
    static var root: URL {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Plugins", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        var v = u
        var rv = URLResourceValues(); rv.isExcludedFromBackup = true
        try? v.setResourceValues(rv)
        return u
    }
    static func dir(_ id: String) -> URL {
        let safe = String(id.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" })
        let u = root.appendingPathComponent(safe, isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
}
