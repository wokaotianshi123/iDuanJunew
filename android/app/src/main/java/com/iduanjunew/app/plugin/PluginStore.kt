package com.iduanjunew.app.plugin

import android.content.Context
import androidx.compose.runtime.mutableStateListOf
import com.iduanjunew.app.core.compat.CompatDetect
import com.iduanjunew.app.core.plugin.*
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/** Installed idj1 plugins (iOS PluginStore): files/plugins/<id>/{bundle.idjplugin,storage.json}; index in prefs. */
class PluginStore(private val ctx: Context,
    // Injectable only as an app-code dependency for deterministic native storage tests.
    // Production callers keep the HTTPS/NetGuard/capped downloader below.
    private val subscriptionLoader: (String) -> String = { download(it) }
) {
    data class Installed(
        val id: String,
        val name: String,
        val type: String,
        val adult: Boolean,
        val version: String,
        val enabled: Boolean,
        val origin: String,
        val extraDomains: List<String> = emptyList(),
    ) {
        fun toJSON() = JSONObject()
            .put("id", id)
            .put("name", name)
            .put("type", type)
            .put("adult", adult)
            .put("version", version)
            .put("enabled", enabled)
            .put("origin", origin)
            .apply {
                if (extraDomains.isNotEmpty()) put("extraDomains", JSONArray(extraDomains))
            }
        companion object {
            fun of(o: JSONObject): Installed {
                val arr = o.optJSONArray("extraDomains")
                val extra = if (arr != null) {
                    (0 until arr.length()).mapNotNull { idx ->
                        DomainRule.parse(arr.optString(idx))?.text
                    }.distinct()
                } else emptyList()
                return Installed(
                    id = o.optString("id"),
                    name = o.optString("name"),
                    type = o.optString("type"),
                    adult = o.optBoolean("adult"),
                    version = o.optString("version"),
                    enabled = o.optBoolean("enabled", true),
                    origin = o.optString("origin"),
                    extraDomains = extra,
                )
            }
        }
    }

    private val sp = ctx.getSharedPreferences("idj", Context.MODE_PRIVATE)
    private val root = File(ctx.filesDir, "plugins")
    private val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())
    val plugins = mutableStateListOf<Installed>()
    private val live = HashMap<String, PluginVideo>()
    private val danmakuCaps = java.util.concurrent.ConcurrentHashMap<String, Boolean>()
    private val manifestCache = java.util.concurrent.ConcurrentHashMap<String, PluginManifest>()
    private val capsCache = java.util.concurrent.ConcurrentHashMap<String, Set<String>>()
    private val extraDomainsCache = java.util.concurrent.ConcurrentHashMap<String, List<String>>()
    val logs = HashMap<String, ArrayDeque<String>>()

    init {
        allowInsecureURLs = sp.getBoolean(ALLOW_INSECURE, false)
        try { val a = JSONArray(sp.getString(KEY, "[]")); for (i in 0 until a.length()) plugins.add(Installed.of(a.getJSONObject(i))) } catch (_: Exception) {}
        plugins.forEach {
            extraDomainsCache[it.id] = it.extraDomains
            refreshDanmakuCap(it.id)
        }
    }

    val allowInsecureImports: Boolean get() = sp.getBoolean(ALLOW_INSECURE, false)

    fun setAllowInsecureImports(on: Boolean) {
        sp.edit().putBoolean(ALLOW_INSECURE, on).apply()
        allowInsecureURLs = on
    }

    private fun onMainSync(block: () -> Unit) {
        if (android.os.Looper.myLooper() == android.os.Looper.getMainLooper()) { block(); return }
        val latch = java.util.concurrent.CountDownLatch(1)
        var err: Throwable? = null
        mainHandler.post { try { block() } catch (t: Throwable) { err = t } finally { latch.countDown() } }
        latch.await()
        err?.let { throw it }
    }

    private fun save() { sp.edit().putString(KEY, JSONArray(plugins.map { it.toJSON() }).toString()).apply() }

    /** Cached manifest loaded from disk (never blocks QuickJS). */
    fun manifest(id: String): PluginManifest? = manifestCache[id] ?: runCatching {
        val text = File(root, "$id/bundle.idjplugin").takeIf { it.isFile }?.readText() ?: return null
        PluginBundle.parse(text).manifest.also { manifestCache[id] = it }
    }.getOrNull()

    /** Static capability check (manifest.capabilities or source export) — never blocks QuickJS on the main thread. */
    fun hasCapability(id: String, cap: String): Boolean {
        val caps = capsCache.getOrPut(id) { detectCapsFromDisk(id) }
        return cap in caps
    }

    fun hasDanmakuCapability(id: String): Boolean = danmakuCaps.getOrPut(id) {
        hasCapability(id, "danmaku")
    }

    fun videoPlugins(adultUnlocked: Boolean, capability: String? = null): List<Installed> =
        visible(adultUnlocked).filter {
            (it.type == "video" || it.type == "shortdrama") && (capability == null || hasCapability(it.id, capability))
        }

    fun musicPlugins(capability: String? = null): List<Installed> =
        plugins.filter {
            it.enabled && it.type == "music" && (capability == null || hasCapability(it.id, capability))
        }

    private fun refreshDanmakuCap(id: String, bundle: PluginBundle? = null) {
        if (bundle != null) {
            manifestCache[id] = bundle.manifest
            val caps = buildStaticCaps(bundle)
            capsCache[id] = caps
            danmakuCaps[id] = "danmaku" in caps
        } else {
            val caps = detectCapsFromDisk(id)
            capsCache[id] = caps
            danmakuCaps[id] = "danmaku" in caps
        }
    }

    private fun buildStaticCaps(b: PluginBundle): Set<String> {
        val out = HashSet<String>(b.manifest.capabilities)
        for (name in KNOWN_OPTIONAL_EXPORTS) {
            if (Regex("""(?:async\s+)?$name\s*(?:\(|:)""").containsMatchIn(b.source)) out.add(name)
        }
        return out
    }

    private fun detectCapsFromDisk(id: String): Set<String> = runCatching {
        val text = File(root, "$id/bundle.idjplugin").takeIf { it.isFile }?.readText() ?: return emptySet()
        val b = PluginBundle.parse(text)
        manifestCache[id] = b.manifest
        buildStaticCaps(b)
    }.getOrDefault(emptySet())

    fun reloadFromDisk() {
        synchronized(live) { live.values.forEach { runCatching { it.inst.close() } }; live.clear() }
        danmakuCaps.clear()
        manifestCache.clear()
        capsCache.clear()
        extraDomainsCache.clear()
        onMainSync {
            plugins.clear()
            runCatching { val a = JSONArray(sp.getString(KEY, "[]")); for (i in 0 until a.length()) plugins.add(Installed.of(a.getJSONObject(i))) }
            plugins.forEach {
                extraDomainsCache[it.id] = it.extraDomains
                refreshDanmakuCap(it.id)
            }
            subscriptions.clear()
            runCatching { val a = JSONArray(sp.getString(SUBS, "[]")); for (i in 0 until a.length()) subscriptions.add(PluginSubscription.fromJSON(a.getJSONObject(i))) }
            com.iduanjunew.app.ui.profile.invalidateActorRanking()
        }
    }

    fun log(id: String, m: String) {
        android.util.Log.i("idj-plugin", "[$id] $m")
        synchronized(logs) { val q = logs.getOrPut(id) { ArrayDeque() }; q.addLast(m); while (q.size > 200) q.removeFirst() }
    }

    fun logLines(id: String): List<String> = synchronized(logs) { logs[id]?.toList().orEmpty() }

    fun clearLogs(id: String) {
        synchronized(logs) { logs.remove(id) }
    }

    /** Validates + test-loads in a fresh engine before saving (a broken plugin never gets installed). */
    fun install(text: String, origin: String = "manual"): Installed {
        val b = PluginBundle.parse(text)
        val dir = File(root, b.manifest.id)
        val probe = PluginInstance(b, PluginHost(b.manifest, dir, log = { log(b.manifest.id, it) }), ::QuickJSEngine)
        try {
            val missing = b.manifest.type?.required.orEmpty().filterNot { probe.has(it) }
            if (missing.isNotEmpty()) {
                throw PluginException("E_INSTALL", "脚本缺少必需导出函数：${missing.joinToString("、")}")
            }
        } finally {
            probe.close()
        }
        dir.mkdirs(); File(dir, "bundle.idjplugin").writeText(text)
        synchronized(live) { live.remove(b.manifest.id)?.inst?.close() }
        refreshDanmakuCap(b.manifest.id, b)
        val m = b.manifest
        // 跨 lambda 赋值的 var 在 Kotlin 里拿不到 smart-cast，直接 `rec!!` 会在
        // 主线程投递失败/时序异常时抛「Required value was null」——用户看到的正是这句话。
        // 用 holder 让编译器与运行时都看得见赋值结果，null 时给可诊断的错误而不是裸 NPE。
        val rec = java.util.concurrent.atomic.AtomicReference<Installed?>(null)
        onMainSync {
            val prev = plugins.firstOrNull { it.id == m.id }
            val r = Installed(
                id = m.id,
                name = m.name,
                type = m.typeRaw,
                adult = m.adult,
                version = m.version,
                enabled = prev?.enabled ?: true,
                origin = origin,
                extraDomains = prev?.extraDomains.orEmpty(),
            )
            extraDomainsCache[m.id] = r.extraDomains
            val i = plugins.indexOfFirst { it.id == m.id }
            if (i >= 0) plugins[i] = r else plugins.add(r)
            save()
            com.iduanjunew.app.data.Catalog.invalidatePlugin(m.id)
            com.iduanjunew.app.ui.home.PluginEditorialCache.invalidate(m.id)
            com.iduanjunew.app.ui.home.BoardCache.invalidate(m.id)
            com.iduanjunew.app.ui.search.clearSearchHotCache()
            com.iduanjunew.app.ui.profile.invalidateActorRanking()
            rec.set(r)
        }
        log(m.id, "✓ 已安装 ${m.name} ${m.version}")
        return rec.get() ?: throw PluginException("E_INSTALL", "插件已落盘但未能加入列表（${m.id}），请重启 App 后重试")
    }

    fun remove(id: String) {
        synchronized(live) { live.remove(id)?.inst?.close() }
        danmakuCaps.remove(id)
        manifestCache.remove(id)
        capsCache.remove(id)
        extraDomainsCache.remove(id)
        com.iduanjunew.app.ui.components.DomainAuthHost.clearDenials(id)
        File(root, id).deleteRecursively()
        onMainSync {
            plugins.removeAll { it.id == id }
            save()
            com.iduanjunew.app.data.Catalog.invalidatePlugin(id)
            com.iduanjunew.app.ui.home.PluginEditorialCache.invalidate(id)
            com.iduanjunew.app.ui.home.BoardCache.invalidate(id)
            com.iduanjunew.app.ui.search.clearSearchHotCache()
            com.iduanjunew.app.ui.profile.invalidateActorRanking()
        }
        runCatching { com.iduanjunew.app.IdjApp.instance.pluginAccounts.onPluginRemoved(id) }
    }

    fun clearData(id: String) {
        synchronized(live) { live.remove(id)?.inst?.close() }
        val dir = File(root, id)
        runCatching { File(dir, "cookies.json").delete() }
        runCatching { File(dir, "storage.json").delete() }
        onMainSync {
            com.iduanjunew.app.data.Catalog.invalidatePlugin(id)
            com.iduanjunew.app.ui.home.PluginEditorialCache.invalidate(id)
            com.iduanjunew.app.ui.home.BoardCache.invalidate(id)
            com.iduanjunew.app.ui.search.clearSearchHotCache()
            com.iduanjunew.app.ui.profile.invalidateActorRanking()
        }
        runCatching { com.iduanjunew.app.IdjApp.instance.pluginAccounts.onPluginDataCleared(id) }
        log(id, "已清除 cookie 与插件存储")
    }

    fun clearCookies(id: String) {
        synchronized(live) { live[id]?.inst?.host?.clearCookies() }
        runCatching { File(root, "$id/cookies.json").delete() }
    }

    fun authorizedCookieProbeUrls(id: String): List<String> {
        val m = manifest(id)
        val rules: List<String> = m?.httpDomains.orEmpty() + extraDomains(id)
        val policy = DomainPolicy(rules)
        return buildList {
            for (d in rules) {
                val trimmed = d.trim().lowercase()
                val clean = trimmed.removePrefix("*.")
                if (clean.isEmpty()) continue
                if (policy.allows(clean)) add("https://$clean/")
                if (trimmed.startsWith("*.")) {
                    for (sub in listOf("www", "api", "m")) {
                        val subHost = "$sub.$clean"
                        if (policy.allows(subHost)) add("https://$subHost/")
                    }
                }
                val parts = clean.split('.')
                if (parts.size >= 3) {
                    val rootHost = "${parts[parts.size - 2]}.${parts[parts.size - 1]}"
                    if (policy.allows(rootHost)) add("https://$rootHost/")
                }
            }
        }.distinct()
    }

    fun importWebCookies(
        id: String,
        url: String,
        rawCookies: String,
        ua: String = "",
        perUrlCookies: Map<String, String> = emptyMap(),
    ) {
        val v = runCatching { video(id) }.getOrNull() ?: return
        val host = v.inst.host
        if (perUrlCookies.isNotEmpty()) {
            for ((u, raw) in perUrlCookies) {
                if (host.allowed(u) && raw.isNotBlank()) {
                    host.importCookies(u, raw)
                }
            }
        } else {
            host.importCookies(url, rawCookies)
        }
        if (ua.isNotBlank()) host.learnedUA = ua
        log(id, "已从登录/验证页同步 Cookie")
    }

    /**
     * Parses raw `k1=v1; k2=v2` header text or Cookie-Editor JSON array and writes cookies into the
     * plugin's isolated cookie jar across all authorized HTTP domains.
     */
    fun importManualCookies(id: String, rawCookie: String): Int {
        val trimmed = rawCookie.trim()
        if (trimmed.isEmpty()) return 0
        val v = runCatching { video(id) }.getOrNull() ?: return 0
        val m = v.m
        val hosts = linkedSetOf<String>()
        m.loginUrl?.trim()?.takeIf { it.isNotEmpty() }?.let { lu ->
            runCatching { java.net.URI(lu).host?.lowercase() }.getOrNull()?.takeIf { it.isNotEmpty() }?.let { hosts += it }
        }
        for (d in m.httpDomains + extraDomains(id)) {
            val clean = d.trim().lowercase().removePrefix("*.").trimStart('.')
            if (clean.isNotEmpty()) hosts += clean
        }
        for (rule in m.cookieShare) {
            val from = rule.from.trim().lowercase().removePrefix("*.").trimStart('.')
            if (from.isNotEmpty()) hosts += from
            for (t in rule.to) {
                val tc = t.trim().lowercase().removePrefix("*.").trimStart('.')
                if (tc.isNotEmpty()) hosts += tc
            }
        }
        if (hosts.isEmpty()) return 0

        if (trimmed.startsWith("[")) {
            val arr = runCatching { org.json.JSONArray(trimmed) }.getOrNull()
            if (arr != null && arr.length() > 0) {
                v.inst.host.importCookiesJson(arr)
                val pairs = buildString {
                    for (i in 0 until arr.length()) {
                        val o = arr.optJSONObject(i) ?: continue
                        val k = o.optString("name").trim()
                        val vl = o.optString("value").trim()
                        if (k.isNotEmpty()) {
                            if (isNotEmpty()) append("; ")
                            append("$k=$vl")
                        }
                    }
                }
                if (pairs.isNotEmpty()) {
                    for (h in hosts) v.inst.host.importCookies("https://$h/", pairs)
                }
                log(id, "已手动导入 ${arr.length()} 条登录 Cookie")
                return arr.length()
            }
        }

        val normalized = trimmed.replace("\r\n", ";").replace("\n", ";")
        val skipKeys = setOf("path", "domain", "expires", "max-age", "samesite", "secure", "httponly")
        val pairs = normalized.split(';').mapNotNull { seg ->
            val s = seg.trim()
            val eq = s.indexOf('=')
            if (eq <= 0) return@mapNotNull null
            val k = s.substring(0, eq).trim()
            val vl = s.substring(eq + 1).trim()
            if (k.isEmpty() || k.lowercase() in skipKeys) null else "$k=$vl"
        }
        if (pairs.isEmpty()) return 0
        val header = pairs.joinToString("; ")
        for (h in hosts) {
            v.inst.host.importCookies("https://$h/", header)
        }
        log(id, "已导入 ${pairs.size} 条登录 Cookie（覆盖 ${hosts.size} 个授权域）")
        return pairs.size
    }

    fun setEnabled(id: String, on: Boolean) {
        onMainSync {
            val i = plugins.indexOfFirst { it.id == id }
            if (i >= 0) {
                plugins[i] = plugins[i].copy(enabled = on)
                save()
                com.iduanjunew.app.data.Catalog.invalidatePlugin(id)
                com.iduanjunew.app.ui.profile.invalidateActorRanking()
            }
        }
    }

    fun setEnabledBatch(ids: Set<String>, on: Boolean): Int {
        if (ids.isEmpty()) return 0
        var changed = 0
        onMainSync {
            for (i in plugins.indices) {
                val p = plugins[i]
                if (p.id in ids && p.enabled != on) {
                    plugins[i] = p.copy(enabled = on)
                    com.iduanjunew.app.data.Catalog.invalidatePlugin(p.id)
                    changed++
                }
            }
            if (changed > 0) {
                save()
                com.iduanjunew.app.ui.profile.invalidateActorRanking()
            }
        }
        return changed
    }

    fun removeBatch(ids: Set<String>): Int {
        if (ids.isEmpty()) return 0
        var removed = 0
        synchronized(live) {
            for (id in ids) live.remove(id)?.inst?.close()
        }
        for (id in ids) {
            danmakuCaps.remove(id)
            manifestCache.remove(id)
            capsCache.remove(id)
            extraDomainsCache.remove(id)
            com.iduanjunew.app.ui.components.DomainAuthHost.clearDenials(id)
            File(root, id).deleteRecursively()
        }
        onMainSync {
            val before = plugins.size
            plugins.removeAll { it.id in ids }
            removed = before - plugins.size
            if (removed > 0) {
                save()
                for (id in ids) {
                    com.iduanjunew.app.data.Catalog.invalidatePlugin(id)
                    com.iduanjunew.app.ui.home.PluginEditorialCache.invalidate(id)
                    com.iduanjunew.app.ui.home.BoardCache.invalidate(id)
                }
                com.iduanjunew.app.ui.search.clearSearchHotCache()
                com.iduanjunew.app.ui.profile.invalidateActorRanking()
            }
        }
        for (id in ids) {
            runCatching { com.iduanjunew.app.IdjApp.instance.pluginAccounts.onPluginRemoved(id) }
        }
        return removed
    }

    fun visible(adultUnlocked: Boolean) = plugins
        .filter { it.enabled && (!it.adult || adultUnlocked) }
        .sortedBy { it.adult }

    fun extraDomains(id: String): List<String> = extraDomainsCache[id].orEmpty()

    fun addDomain(id: String, domain: String): Boolean {
        val rule = DomainRule.parse(domain) ?: return false
        var added = false
        onMainSync {
            val i = plugins.indexOfFirst { it.id == id }
            if (i >= 0) {
                val cur = plugins[i]
                val next = if (rule.text in cur.extraDomains) cur.extraDomains else (cur.extraDomains + rule.text)
                plugins[i] = cur.copy(extraDomains = next)
                extraDomainsCache[id] = next
                save()
                com.iduanjunew.app.data.Catalog.invalidatePlugin(id)
                com.iduanjunew.app.ui.home.PluginEditorialCache.invalidate(id)
                com.iduanjunew.app.ui.home.BoardCache.invalidate(id)
                added = true
            }
        }
        if (added) {
            synchronized(live) { live[id]?.inst?.host?.addExtraDomain(rule.text) }
            com.iduanjunew.app.ui.components.DomainAuthHost.clearDenials(id)
            log(id, "✓ 已授权域名 ${rule.text}")
        }
        return added
    }

    fun removeDomain(id: String, domain: String) {
        val normalized = DomainRule.parse(domain)?.text ?: domain.trim().lowercase()
        synchronized(live) { live.remove(id)?.inst?.close() }
        onMainSync {
            val i = plugins.indexOfFirst { it.id == id }
            if (i >= 0) {
                val cur = plugins[i]
                val next = cur.extraDomains.filterNot { it == normalized }
                plugins[i] = cur.copy(extraDomains = next)
                extraDomainsCache[id] = next
                save()
                com.iduanjunew.app.data.Catalog.invalidatePlugin(id)
                com.iduanjunew.app.ui.home.PluginEditorialCache.invalidate(id)
                com.iduanjunew.app.ui.home.BoardCache.invalidate(id)
            }
        }
        com.iduanjunew.app.ui.components.DomainAuthHost.clearDenials(id)
        log(id, "已移除授权域名 $normalized")
    }

    /** Loaded video/shortdrama provider (lazily creates the QuickJS instance on the caller's IO thread). */
    fun video(id: String): PluginVideo = synchronized(live) {
        live[id]?.takeIf { it.inst.broken == null }?.let { return it }
        val text = File(root, "$id/bundle.idjplugin").takeIf { it.exists() }?.readText() ?: throw PluginException("E_INTERNAL", "插件未安装")
        val b = PluginBundle.parse(text)
        refreshDanmakuCap(id, b)
        val initialExtra = extraDomains(id)
        val host = PluginHost(
            b.manifest,
            File(root, id),
            extraDomains = initialExtra,
            log = { log(id, it) },
            // 兼容源虚拟插件才注入执行器：原生插件拿到它反而会多出 host.has('compat') 的假能力。
            compat = if (isCompatVirtual(id)) compatExec else null,
        ).apply {
            onVerifyRequired = { url ->
                val probeUrls = authorizedCookieProbeUrls(id)
                com.iduanjunew.app.ui.components.SiteVerifyHost.requestUserVerificationBlocking(
                    title = b.manifest.name,
                    url = url,
                    extraCookieUrls = probeUrls,
                    onSyncedPerUrl = { perUrl, _ ->
                        for ((u, raw) in perUrl) {
                            if (allowed(u) && raw.isNotBlank()) importCookies(u, raw)
                        }
                    },
                ) { rawCookies, ua ->
                    importCookies(url, rawCookies)
                    if (ua.isNotBlank()) learnedUA = ua
                }
            }
            onDomainPermissionRequired = { reqHost ->
                com.iduanjunew.app.ui.components.DomainAuthHost.requestApprovalBlocking(
                    pluginId = id,
                    pluginName = b.manifest.name,
                    rawHost = reqHost,
                    isAlreadyAllowed = { currentMediaPolicy().allows(reqHost) && DomainPolicy(b.manifest.httpDomains + currentExtraDomains()).allows(reqHost) },
                    onGrant = { ruleText ->
                        addExtraDomain(ruleText)
                        addDomain(id, ruleText)
                    },
                )
            }
        }
        val v = PluginVideo(PluginInstance(b, host, ::QuickJSEngine), extraDomains = initialExtra)
        live[id] = v; v
    }

    /** Novel plugin runtime (shares the QuickJS instance with [video]) — idj1 `type: "novel"`. */
    fun novel(id: String): PluginNovel = PluginNovel(video(id).inst)

    /** Enabled `type: "novel"` plugins, optionally filtered by a declared capability (e.g. `accountBookshelf`). */
    fun novelPlugins(adultUnlocked: Boolean = false, capability: String? = null): List<Installed> =
        visible(adultUnlocked).filter {
            it.type == "novel" && (capability == null || hasCapability(it.id, capability))
        }

    /** Comic plugin as a manga provider (shares the QuickJS instance with [video]). */
    fun comic(id: String): com.iduanjunew.app.core.plugin.PluginComic {
        val v = video(id); val m = v.inst.bundle.manifest
        return com.iduanjunew.app.core.plugin.PluginComic(v.inst, m.name, m.description ?: "JS 插件")
    }
    /** Media allow-list for idjimg:// refs (manifest media + http + extra domains); null when the plugin is missing or disabled. */
    fun mediaPolicy(id: String): com.iduanjunew.app.core.plugin.DomainPolicy? {
        if (plugins.none { it.id == id && it.enabled }) return null
        return manifest(id)?.let { com.iduanjunew.app.core.plugin.DomainPolicy(it.mediaDomains + it.httpDomains + extraDomains(id)) }
    }

    // MARK: subscriptions (iOS PluginStore.subscriptions, key stv.plugins.subscriptions)
    val subscriptions = mutableStateListOf<PluginSubscription>().also { l ->
        runCatching { val a = JSONArray(sp.getString(SUBS, "[]")); for (i in 0 until a.length()) l.add(PluginSubscription.fromJSON(a.getJSONObject(i))) }
    }
    private fun saveSubs() { sp.edit().putString(SUBS, JSONArray(subscriptions.map { it.toJSON() }).toString()).apply() }
    fun addSubscription(url: String): PluginSubscription {
        val u = url.trim()
        val sub = PluginSubscription.apply(subscriptionLoader(u), u)
        onMainSync { subscriptions.removeAll { it.url == u }; subscriptions.add(sub); saveSubs() }
        return sub
    }
    fun refreshSubscription(url: String): PluginSubscription? {
        val u = url.trim()
        var existing: PluginSubscription? = null
        onMainSync { existing = subscriptions.firstOrNull { it.url == u } }
        val base = existing ?: return null
        val updated = runCatching { PluginSubscription.apply(subscriptionLoader(u), u) }
            .getOrElse { base.copy(error = (it as? PluginException)?.friendly ?: it.message) }
        onMainSync {
            val idx = subscriptions.indexOfFirst { it.url == u }
            if (idx >= 0) subscriptions[idx] = updated else subscriptions.add(updated)
            saveSubs()
        }
        return updated
    }

    fun refreshSubscriptions() {
        val snap = ArrayList<PluginSubscription>()
        onMainSync { snap.addAll(subscriptions) }
        if (snap.isEmpty()) return
        val workers = minOf(6, maxOf(1, snap.size))
        val pool = java.util.concurrent.Executors.newFixedThreadPool(workers)
        val updated = try {
            val futures = snap.map { s ->
                pool.submit<PluginSubscription> {
                    runCatching { PluginSubscription.apply(subscriptionLoader(s.url), s.url) }
                        .getOrElse { s.copy(error = (it as? PluginException)?.friendly ?: it.message) }
                }
            }
            futures.mapIndexed { idx, f ->
                runCatching { f.get() }.getOrElse { snap[idx].copy(error = it.message ?: "刷新失败") }
            }
        } finally {
            pool.shutdownNow()
        }
        onMainSync {
            subscriptions.clear()
            subscriptions.addAll(updated)
            saveSubs()
        }
    }

    fun removeFailedSubscriptions(): Int {
        var removed = 0
        onMainSync {
            val before = subscriptions.size
            subscriptions.removeAll { !it.error.isNullOrBlank() }
            removed = before - subscriptions.size
            if (removed > 0) saveSubs()
        }
        return removed
    }

    fun removeSubscription(url: String) { onMainSync { subscriptions.removeAll { it.url == url }; saveSubs() } }

    sealed class Pasted {
        data class Plugin(val rec: Installed) : Pasted()
        data class Subscription(val sub: PluginSubscription) : Pasted()
        /** A TVBox config (its text, or its address so relative paths resolve): the TVBox store imports the whole of it. */
        data class TVBox(val source: String) : Pasted()
        /** 兼容源（js/py/xbpq/小果模块/订阅包）：已落库并注册成虚拟插件。 */
        data class Compat(val count: Int, val kind: String) : Pasted()
    }

    /** 兼容源落库与虚拟插件注册（与 desktop `state/compat.rs` 同构）。 */
    val compat: com.iduanjunew.app.core.compat.CompatStore by lazy {
        com.iduanjunew.app.core.compat.CompatStore(ctx.filesDir)
    }

    private val compatInstaller = object : com.iduanjunew.app.core.compat.CompatStore.VirtualInstaller {
        override fun installArchive(archive: String, virtualId: String) {
            install(archive, "compat")
        }

        override fun uninstallPlugin(virtualId: String) {
            remove(virtualId)
        }
    }

    /** 启动时按适配器版本把已导入的兼容源重注册一遍（适配器改了才有开销）。 */
    fun rehydrateCompat() {
        runCatching { compat.rehydrate(compatInstaller) }
    }

    /** 这个插件是不是兼容源虚拟插件（决定要不要注入 compat 执行器）。 */
    private fun isCompatVirtual(id: String) = id.startsWith("app.idj.compat.")

    /** 兼容源执行器（py 沙箱；XBPQ 引擎未接时 pyAvailable 仍为真、xbpqAvailable 为假）。 */
    var compatExec: com.iduanjunew.app.core.compat.CompatExec? = null

    /**
     * 兼容域优先分流：命中 js/py/xbpq/小果模块/订阅包就走兼容层，其余原样交回既有逻辑。
     * 返回 null 表示「不是兼容源」，不改动任何状态。
     */
    private fun compatImport(text: String, origin: String?, name: String?): Pasted.Compat? {
        // 识别阶段的异常不能吞成「不是兼容源」：那会把真实错误（比如格式损坏）伪装成
        // 后续分支的「这个链接不是插件 manifest」，用户完全无从判断。
        val probe = try {
            com.iduanjunew.app.core.compat.CompatDetect.detect(text = text, fileName = name ?: "")
        } catch (e: Exception) {
            if (looksLikeCompatText(text)) {
                throw PluginException("E_COMPAT", "兼容源识别失败：${e.message ?: e.javaClass.simpleName}")
            }
            return null
        }
        val supported = setOf(
            CompatDetect.Carrier.JsScript, CompatDetect.Carrier.PyScript,
            CompatDetect.Carrier.XbpqRule, CompatDetect.Carrier.XbpqBatch, CompatDetect.Carrier.XbpqList,
            CompatDetect.Carrier.HgxPackage, CompatDetect.Carrier.ModuleZip, CompatDetect.Carrier.ModuleBundle,
            CompatDetect.Carrier.ModuleIndex, CompatDetect.Carrier.ModuleRepositories,
            CompatDetect.Carrier.JsSubscription, CompatDetect.Carrier.PySubscription,
            CompatDetect.Carrier.JsSubscriptionZip, CompatDetect.Carrier.PySubscriptionZip,
        )
        if (probe.carrier !in supported) return null
        val result = compat.importPayload(
            text = text,
            fileName = name ?: "",
            origin = origin ?: "manual",
            installer = compatInstaller,
            fetcher = { url -> runCatching { download(url) }.getOrNull() },
            binaryFetcher = { url -> runCatching { downloadBytes(url) }.getOrNull() },
        )
        return Pasted.Compat(result.imported.size, result.kind)
    }

    /** 粗判这段文本「像不像」兼容源，只用于把识别异常升级成可诊断错误。 */
    private fun looksLikeCompatText(text: String): Boolean {
        val head = text.trimStart().take(2048)
        if (head.isEmpty()) return false
        return head.startsWith("{") || head.startsWith("[") ||
            head.contains("class Spider") || head.contains("def categoryContent") ||
            head.contains("var spider") || head.contains("module.exports") ||
            head.contains("主页url") || head.contains("duanju-custom-sources")
    }

    /** iOS PluginInstaller.interpret: an https manifest / .idjplugin / subscription / M3U URL, or a pasted bundle or M3U. Blocking. */
    /**
     * 文件导入（SAF 选中的字节 + 显示名）。
     *
     * 与 [interpret] 的区别：zip 是**二进制**，绝不能先转 UTF-8 文本再识别 ——
     * 之前单文件分支就是这么做的，于是小果模块 zip 必然解包失败。
     * 这里按「是否 zip / 是否备份」分流，其余仍走文本链路。
     */
    fun interpretFile(bytes: ByteArray, fileName: String?): Pasted {
        val name = fileName?.trim().orEmpty()
        val baseName = name.substringBeforeLast('.', name).ifEmpty { null }
        if (com.iduanjunew.app.core.compat.CompatZip.isZip(bytes)) {
            val r = compat.importPayload(
                bytes = bytes,
                fileName = name,
                origin = "file",
                installer = compatInstaller,
                fetcher = { url -> runCatching { download(url) }.getOrNull() },
                binaryFetcher = { url -> runCatching { downloadBytes(url) }.getOrNull() },
            )
            return Pasted.Compat(r.imported.size, r.kind)
        }
        return interpret(bytes.toString(Charsets.UTF_8), "file", baseName)
    }

    fun interpret(text: String, origin: String? = null, name: String? = null): Pasted {
        val t = text.trim()
        if (M3UImport.isChannelList(t)) return Pasted.Plugin(installM3U(t, null, name, origin ?: "paste"))
        if (!t.startsWith("https://", ignoreCase = true) && !t.startsWith("http://", ignoreCase = true)) {
            compatImport(t, origin, name)?.let { return it }
            if (isTVBox(t)) return Pasted.TVBox(t)
            val decoded = runCatching { com.iduanjunew.app.core.tvbox.TVBoxDecoder.decode(t.toByteArray()) }.getOrNull()
            if (decoded != null && isTVBox(decoded)) return Pasted.TVBox(decoded)
            return Pasted.Plugin(install(t, origin ?: "paste"))
        }
        val body = download(t)
        if (M3UImport.isChannelList(body)) return Pasted.Plugin(installM3U(body, t, name, origin ?: t))
        compatImport(body, origin ?: t, name)?.let { return it }
        if (isTVBox(body)) return Pasted.TVBox(t)
        val decodedBody = runCatching { com.iduanjunew.app.core.tvbox.TVBoxDecoder.decode(body.toByteArray()) }.getOrNull()
        if (decodedBody != null && isTVBox(decodedBody)) return Pasted.TVBox(t)
        val o = runCatching { JSONObject(body) }.getOrNull() ?: throw PluginException("E_INSTALL", "这个链接不是插件 manifest / .idjplugin / 订阅列表 / M3U")
        return when {
            PluginSubscription.isSubscription(o) -> Pasted.Subscription(addSubscription(t))
            o.has("manifest") -> Pasted.Plugin(install(body, origin ?: t))
            o.has("schema") -> {
                val entry = o.optString("entry")
                if (!Regex("^[A-Za-z0-9_-]+\\.js$").matches(entry)) throw PluginException("E_INSTALL", "entry 地址无效")
                val js = download(java.net.URI(t).resolve(entry).toString())
                Pasted.Plugin(install(PluginSubscription.bundleFromManifest(body, js), origin ?: t))
            }
            else -> throw PluginException("E_INSTALL", "这个链接不是插件 manifest / .idjplugin / 订阅列表")
        }
    }

    /** Comments, trailing commas and bare keys are normal in these configs. */
    private fun isTVBox(text: String): Boolean {
        val o = com.iduanjunew.app.core.tvbox.LenientJson.objectOrNull(text) ?: return false
        return o.has("sites") || o.has("spider") || o.has("lives") || o.has("storeHouse") ||
            o.optJSONArray("pingtai") != null || o.optJSONArray("zhubo") != null ||
            (o.optJSONArray("urls") != null && !o.has("plugins"))
    }

    /** A reviewed M3U channel list becomes a static video plugin, under the same rules as scripts/source-compat/m3u_to_idj.py. */
    private fun installM3U(text: String, url: String?, name: String?, origin: String): Installed {
        val channels = try { M3UImport.parse(text, url) } catch (e: M3UImport.Rejected) { throw PluginException("E_INSTALL", "M3U 导入失败：${e.message}") }
        val title = name?.trim()?.takeIf { it.isNotEmpty() } ?: url?.let(M3UImport::nameFromUrl) ?: "M3U 频道列表"
        return install(M3UImport.bundle(channels, title, M3UImport.importId(url ?: text), author = "M3U 导入"), origin)
    }

    /** iOS bundles adult comic plugins under 推荐插件 (never auto-installed). */
    fun bundled(): List<String> = runCatching { ctx.assets.list("plugins")?.filter { it.endsWith(".idjplugin") }?.sorted() ?: emptyList() }.getOrDefault(emptyList())
    fun bundledText(name: String): String = ctx.assets.open("plugins/$name").use { it.readBytes().toString(Charsets.UTF_8) }
    /** (file, manifest) for 推荐插件; unparsable files and native built-in duplicates are skipped. */
    fun bundledManifests(): List<Pair<String, PluginManifest>> = bundled().mapNotNull { f ->
        runCatching { f to PluginBundle.parse(bundledText(f)).manifest }.getOrNull()
    }.filterNot { (_, m) -> m.id in NATIVE_BUNDLED_SKIP_IDS }

    companion object {
        private val NATIVE_BUNDLED_SKIP_IDS = setOf("com.iduanju.hongguo", "com.iduanju.huangguo")
        const val KEY = "stv.plugins.index"
        const val SUBS = "stv.plugins.subscriptions"
        const val ALLOW_INSECURE = "stv.plugins.allowInsecureURLs"
        private val KNOWN_OPTIONAL_EXPORTS = listOf(
            "danmaku", "filterPanel", "peopleRank", "person", "suggestions",
            "charts", "playlists", "searchPlaylists", "playlistDetail", "daily", "fm", "lyrics", "artist", "album", "accountPlaylists",
            "authQrStart", "authQrPoll",
            "accountProfile", "accountLogout", "accountHistory", "accountReportProgress",
            "accountFavorites", "accountSetFavorite",
            // type: "novel" (SPEC_ZH §6.6)
            "chapters", "content", "contentBatch", "reviews", "paragraphComments", "audioPlay",
            "accountBookshelf", "accountSetBookshelf", "accountReportNovelProgress",
        )
        private val http: okhttp3.OkHttpClient get() = com.iduanjunew.app.core.plugin.PluginInstallHttp.client

        /** Opt-in for self-hosted reverse proxies: http, custom ports, credentials, IP literals and LAN hosts. */
        @Volatile var allowInsecureURLs = false

        fun checkedDownloadURL(value:String):okhttp3.HttpUrl {
            val u=value.toHttpUrlOrNull()?:throw PluginException("E_INSTALL","插件地址无效")
            if(!allowInsecureURLs&&(u.scheme!="https"||u.username.isNotEmpty()||u.password.isNotEmpty()||u.port!=443||com.iduanjunew.app.core.util.NetGuard.isIPLiteral(u.host)))throw PluginException("E_INSTALL","插件/订阅地址只支持无凭证的 HTTPS 公网域名和443端口")
            return u
        }
        /** Validate every redirect BEFORE fetching it; no implicit HTTPS downgrade or private target. */
        fun download(url:String):String = String(downloadBytes(url), Charsets.UTF_8)

        /** 二进制下载：模块 zip 必须原样拿字节，走 [download] 的 UTF-8 转换会破坏压缩流。 */
        fun downloadBytes(url:String):ByteArray {
            var next=url
            for(hop in 0..5){
                val u=checkedDownloadURL(next)
                if(!allowInsecureURLs&&com.iduanjunew.app.core.util.NetGuard.resolvesToBlocked(u.host))throw PluginException("E_INSTALL","插件/订阅地址解析到本机或内网，已拦截")
                http.newCall(okhttp3.Request.Builder().url(u).build()).execute().use{r->
                    val location=r.header("Location")
                    if(r.code in listOf(301,302,303,307,308)&&location!=null){
                        if(hop==5)throw PluginException("E_INSTALL","插件跳转过多")
                        next=u.resolve(location)?.toString()?:throw PluginException("E_INSTALL","跳转地址无效")
                    }else{
                        if(!r.isSuccessful)throw PluginException("E_INSTALL","下载失败 HTTP ${r.code}")
                        val b=r.body?.byteStream()?.use{PluginHost.readCapped(it,(2 shl 20)+1)}?:ByteArray(0)
                        if(b.size>2 shl 20)throw PluginException("E_INSTALL","插件文件超过 2MB")
                        return b
                    }
                }
            }
            throw PluginException("E_INSTALL","插件跳转过多")
        }
    }
}
