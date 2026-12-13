import Foundation

/// 兼容源域名白名单提取（`desktop/rust/src/compat/hosts.rs`、Android `CompatHosts.kt` 的 Swift 同构）。
///
/// 兼容源（小果模块 / TVBox py / CatPaw js / XBPQ 规则）自带站点地址，但它不是以 manifest
/// 形式声明的：地址散落在脚本字面量里，很多还是拼出来的（`"api5-normal-%s.fqnovel.com" % shard`）。
/// 原生 idj1 插件必须把域名写进 `manifest.permissions.http`，否则宿主的 SSRF 白名单会拦掉
/// 每一次请求，症状是**分类能出、列表和播放全空**（分类是静态数组，不联网）。
enum CompatHosts {

    /// 需要按三级取根的二级后缀（`a.com.cn` 的可注册域是 `a.com.cn`，不是 `com.cn`）。
    private static let twoPartTLDs: Set<String> = [
        "com.cn", "net.cn", "org.cn", "gov.cn", "edu.cn", "co.jp", "ne.jp", "or.jp", "co.kr", "or.kr",
        "co.uk", "org.uk", "com.hk", "com.tw", "org.tw", "idv.tw", "com.au", "net.au", "com.sg", "com.my",
    ]

    /// 常见顶级域。裸字符串候选（不带 scheme）必须落在这些后缀上才认。
    private static let knownTLDs: Set<String> = [
        "com", "net", "org", "cn", "io", "co", "me", "tv", "cc", "xyz", "top", "vip", "club", "site",
        "online", "info", "biz", "app", "dev", "pro", "link", "live", "fun", "shop", "store", "tech",
        "space", "website", "host", "cloud", "wang", "ren", "ink", "ltd", "group", "work", "art",
        "design", "studio", "media", "news", "blog", "wiki", "zone", "world", "life", "today", "email",
        "hk", "tw", "mo", "jp", "kr", "sg", "my", "th", "vn", "ph", "id", "in", "pk", "bd", "lk",
        "uk", "de", "fr", "it", "es", "nl", "be", "ch", "at", "se", "no", "dk", "fi", "pl", "cz",
        "ru", "ua", "tr", "il", "ae", "sa", "eg", "za", "ng", "ke", "br", "ar", "cl", "mx", "pe",
        "ca", "us", "au", "nz", "to", "ws", "fm", "am", "gg", "sh", "ac", "ly", "gl", "is", "ie",
        "pt", "gr", "ro", "hu", "bg", "hr", "sk", "si", "lt", "lv", "ee", "by", "kz", "uz", "np",
        "mm", "kh", "la", "mn", "su", "eu", "ai", "one", "page", "run", "best", "plus",
    ]

    /// 取可注册域（eTLD+1）。`a.b.example.com` → `example.com`，`x.foo.com.cn` → `foo.com.cn`。
    static func registrableRoot(_ host: String) -> String? {
        let h = host.trimmingCharacters(in: CharacterSet(charactersIn: " .")).lowercased()
        let parts = h.split(separator: ".").map(String.init).filter { !$0.isEmpty }
        guard parts.count >= 2 else { return nil }
        let last2 = parts[parts.count - 2] + "." + parts[parts.count - 1]
        if twoPartTLDs.contains(last2) {
            guard parts.count >= 3 else { return nil }
            return parts[parts.count - 3] + "." + last2
        }
        // 顶级域必须是纯字母，否则是 `192.168.1.1` 这类 IP，或者 `%s.foo` 拼串残片。
        let tld = parts[parts.count - 1]
        guard !tld.isEmpty, tld.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
        return last2
    }

    /// IPv4/IPv6 字面量（Python 侧 host 不需要声明 IP）。
    static func isIPLiteral(_ host: String) -> Bool {
        if host.contains(":") { return true }
        let parts = host.split(separator: ".")
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { p in
            guard !p.isEmpty, p.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(p) else { return false }
            return n >= 0 && n <= 255
        }
    }

    /// 单个 host 是否值得登记：必须是公网域名，不能是 IP / localhost / 内网。
    private static func worthDeclaring(_ raw: String) -> Bool {
        let h = raw.trimmingCharacters(in: CharacterSet(charactersIn: " .")).lowercased()
        guard h.count >= 4, h.count <= 253, h.contains(".") else { return false }
        if isIPLiteral(h) { return false }
        if h == "localhost" || h.hasSuffix(".localhost") || h.hasSuffix(".local") { return false }
        if h == "example.com" { return false }
        // 只允许 host 合法字符，防止把 `foo/bar?x=1` 之类残片当域名。
        guard h.allSatisfy({ ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" || $0 == "." }) else { return false }
        // 每个 label 不能是纯数字（`3.7.2.cn`、`os2.0`、`6.18.0` 是版本号）。
        let labels = h.split(separator: ".").map(String.init).filter { !$0.isEmpty }
        if labels.count < 2 || labels.contains(where: { $0.allSatisfy { $0.isNumber } }) { return false }
        guard let tld = labels.last, knownTLDs.contains(tld) else { return false }
        return true
    }

    /// 从一段脚本文本里捞域名。返回精确 host（保序去重，不含通配）。
    static func hostsInText(_ text: String) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        func push(_ raw: String) {
            let h = raw.trimmingCharacters(in: CharacterSet(charactersIn: " .")).lowercased()
            guard worthDeclaring(h), seen.insert(h).inserted else { return }
            out.append(h)
        }

        // 1) 带 scheme 的 URL —— 覆盖面最广（py 的 SITE / js 的接口地址都是这种）。
        var searchStart = text.startIndex
        while let range = text.range(of: "://", range: searchStart..<text.endIndex) {
            let schemeHead = text[text.startIndex..<range.lowerBound]
            let after = text[range.upperBound...]
            let isHTTP = schemeHead.hasSuffix("http") || schemeHead.hasSuffix("https")
            let end = after.firstIndex { ch in
                !((ch.isASCII && (ch.isLetter || ch.isNumber)) || ch == "." || ch == "-" || ch == "_")
            } ?? after.endIndex
            if isHTTP { push(String(after[after.startIndex..<end])) }
            searchStart = end == after.endIndex ? text.endIndex : text.index(after: end)
            if searchStart >= text.endIndex { break }
        }

        // 2) 引号包裹的裸域名 —— 拼接场景（`host = "novel.snssdk.com"`）。
        for quote in ["\"", "'"] {
            var cursor = text.startIndex
            while let open = text.range(of: quote, range: cursor..<text.endIndex) {
                guard let close = text.range(of: quote, range: open.upperBound..<text.endIndex) else { break }
                let candidate = String(text[open.upperBound..<close.lowerBound])
                if candidate.count <= 253, candidate.contains("."),
                   !candidate.contains(where: { "/ $%{}\\".contains($0) }) {
                    push(candidate)
                }
                cursor = close.upperBound
            }
        }
        return out
    }

    /// 精确 host 列表 → 写进 `permissions.http` 的规则：每个 host 一条精确规则 + 一条可注册域通配。
    static func expandToRules(_ exact: [String]) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        for h in exact {
            guard worthDeclaring(h) else { continue }
            if let root = registrableRoot(h), seen.insert("*." + root).inserted { out.append("*." + root) }
            let lowered = h.lowercased()
            if seen.insert(lowered).inserted { out.append(lowered) }
        }
        return out
    }

    /// 读兼容源目录下的所有文本文件，合并出域名规则。
    /// 单文件超过 8 MB 或含 NUL 的跳过（二进制资源扫不出域名）。
    static func hostsFromFiles(_ filesDir: URL, _ files: [String]) -> [String] {
        let maxText = 8 * 1024 * 1024
        var exact: [String] = []
        var seen = Set<String>()
        let fm = FileManager.default
        for rel in files {
            let clean = rel.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if clean.isEmpty || clean.contains("..") { continue }
            let url = filesDir.appendingPathComponent(clean)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? Int, size <= maxText else { continue }
            guard let bytes = try? Data(contentsOf: url), !bytes.contains(0) else { continue }
            for h in hostsInText(String(decoding: bytes, as: UTF8.self)) where seen.insert(h).inserted {
                exact.append(h)
            }
        }
        return expandToRules(exact)
    }
}
