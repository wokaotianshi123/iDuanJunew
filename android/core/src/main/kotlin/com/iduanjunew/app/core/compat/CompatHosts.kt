package com.iduanjunew.app.core.compat

import com.iduanjunew.app.core.util.NetGuard
import java.io.File

/**
 * 兼容源域名白名单提取（`desktop/rust/src/compat/hosts.rs` 的 Kotlin 同构）。
 *
 * 兼容源（小果模块 / TVBox py / CatPaw js / XBPQ 规则）自带站点地址，但它不是以 manifest
 * 形式声明的：地址散落在脚本字面量里，很多还是拼出来的（`"api5-normal-%s.fqnovel.com" % shard`）。
 * 原生 idj1 插件必须把域名写进 `manifest.permissions.http`，否则宿主的 SSRF 白名单会拦掉
 * 每一次请求，症状是**分类能出、列表和播放全空**（分类是静态数组，不联网）。
 */
object CompatHosts {

    /** 需要按三级取根的二级后缀（`a.com.cn` 的可注册域是 `a.com.cn`，不是 `com.cn`）。 */
    private val TWO_PART_TLDS = setOf(
        "com.cn", "net.cn", "org.cn", "gov.cn", "edu.cn", "co.jp", "ne.jp", "or.jp", "co.kr", "or.kr",
        "co.uk", "org.uk", "com.hk", "com.tw", "org.tw", "idv.tw", "com.au", "net.au", "com.sg", "com.my",
    )

    /** 常见顶级域。裸字符串候选（不带 scheme）必须落在这些后缀上才认。 */
    private val KNOWN_TLDS = setOf(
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
    )

    /** 取可注册域（eTLD+1）。`a.b.example.com` → `example.com`，`x.foo.com.cn` → `foo.com.cn`。 */
    fun registrableRoot(host: String): String? {
        val h = host.trim().trim('.').lowercase()
        val parts = h.split('.').filter { it.isNotEmpty() }
        if (parts.size < 2) return null
        val last2 = parts[parts.size - 2] + "." + parts[parts.size - 1]
        if (last2 in TWO_PART_TLDS) {
            if (parts.size < 3) return null
            return parts[parts.size - 3] + "." + last2
        }
        // 顶级域必须是纯字母，否则是 `192.168.1.1` 这类 IP，或者 `%s.foo` 拼串残片。
        if (!parts[parts.size - 1].all { it.isLetter() && it.code < 128 }) return null
        return last2
    }

    private fun knownTld(host: String) = host.substringAfterLast('.', "") in KNOWN_TLDS

    /** 单个 host 是否值得登记：必须是公网域名，不能是 IP / localhost / 内网。 */
    private fun worthDeclaring(raw: String): Boolean {
        val h = raw.trim().trim('.').lowercase()
        if (h.length < 4 || h.length > 253 || !h.contains('.')) return false
        if (NetGuard.isIPLiteral(h)) return false
        if (h == "localhost" || h.endsWith(".localhost") || h.endsWith(".local")) return false
        if (h == "example.com") return false
        // 只允许 host 合法字符，防止把 `foo/bar?x=1` 之类残片当域名。
        if (!h.all { it.isLetterOrDigit() && it.code < 128 || it == '-' || it == '.' }) return false
        // 每个 label 不能是纯数字（`3.7.2.cn`、`os2.0`、`6.18.0` 是版本号）。
        val labels = h.split('.').filter { it.isNotEmpty() }
        if (labels.size < 2 || labels.any { l -> l.all { it.isDigit() } }) return false
        if (!knownTld(h)) return false
        return true
    }

    /** 从一段脚本文本里捞域名。返回精确 host（保序去重，不含通配）。 */
    fun hostsInText(text: String): List<String> {
        val out = LinkedHashSet<String>()
        fun push(raw: String) {
            val h = raw.trim().trim('.').lowercase()
            if (worthDeclaring(h)) out.add(h)
        }

        // 1) 带 scheme 的 URL —— 覆盖面最广（py 的 SITE / js 的接口地址都是这种）。
        var i = 0
        while (true) {
            val idx = text.indexOf("://", i)
            if (idx < 0) break
            val schemeHead = text.substring(0, idx)
            val after = text.substring(idx + 3)
            val isHttp = schemeHead.endsWith("http") || schemeHead.endsWith("https")
            val end = after.indexOfFirst { !(it.isLetterOrDigit() && it.code < 128 || it == '.' || it == '-' || it == '_') }
                .let { if (it < 0) after.length else it }
            if (isHttp) push(after.substring(0, end))
            i = idx + 3 + end
        }

        // 2) 引号包裹的裸域名 —— 拼接场景（`host = "novel.snssdk.com"`）。
        for (quote in charArrayOf('"', '\'')) {
            var j = 0
            while (true) {
                val s = text.indexOf(quote, j)
                if (s < 0) break
                val e = text.indexOf(quote, s + 1)
                if (e < 0) break
                val candidate = text.substring(s + 1, e)
                if (candidate.length <= 253 && candidate.contains('.') &&
                    !candidate.any { it == '/' || it == ' ' || it == '$' || it == '%' || it == '{' || it == '\\' } &&
                    candidate.count { it == '.' } >= 1
                ) {
                    push(candidate)
                }
                j = e + 1
            }
        }
        return out.toList()
    }

    /** 精确 host 列表 → 写进 `permissions.http` 的规则：每个 host 一条精确规则 + 一条可注册域通配。 */
    fun expandToRules(exact: List<String>): List<String> {
        val out = LinkedHashSet<String>()
        for (h in exact) {
            if (!worthDeclaring(h)) continue
            registrableRoot(h)?.let { out.add("*.$it") }
            out.add(h)
        }
        return out.toList()
    }

    /**
     * 读兼容源目录下的所有文本文件，合并出域名规则。
     * 单文件超过 8 MB 或含 NUL 的跳过（二进制资源扫不出域名）。
     */
    fun hostsFromFiles(filesDir: File, files: List<String>): List<String> {
        val maxText = 8L * 1024 * 1024
        val exact = LinkedHashSet<String>()
        for (rel in files) {
            val clean = rel.trimStart('/')
            if (clean.isEmpty() || clean.contains("..")) continue
            val f = File(filesDir, clean)
            if (!f.isFile || f.length() > maxText) continue
            val bytes = runCatching { f.readBytes() }.getOrNull() ?: continue
            if (bytes.any { it == 0.toByte() }) continue
            exact.addAll(hostsInText(String(bytes, Charsets.UTF_8)))
        }
        return expandToRules(exact.toList())
    }
}
