package com.iduanjunew.app

import android.app.Application
import com.iduanjunew.app.core.hongguo.HGPlayerDevice
import com.iduanjunew.app.core.hongguo.HongguoClient
import com.iduanjunew.app.data.LibraryStore
import com.iduanjunew.app.data.SettingsStore

class IdjApp : Application(), coil.ImageLoaderFactory {
    lateinit var settings: SettingsStore
        private set
    /** 用户可配置的内容过滤词表（我的 → 内容过滤词表）；启动时把保存的词推入 core 过滤器。 */
    lateinit var contentFilter: com.iduanjunew.app.data.ContentFilterStore
        private set
    lateinit var hongguo: HongguoClient
        private set
    lateinit var hgWebAccount: com.iduanjunew.app.data.HongguoWebAccount
        private set
    lateinit var library: LibraryStore
        private set
    lateinit var cms: com.iduanjunew.app.data.CMSStore
    lateinit var tvbox: com.iduanjunew.app.tvbox.TVBoxStore
        private set
    lateinit var plugins: com.iduanjunew.app.plugin.PluginStore
        private set
    lateinit var pluginAccounts: com.iduanjunew.app.plugin.PluginAccountManager
        private set
    lateinit var tdlib: com.iduanjunew.app.tg.TDLibService
        private set
    lateinit var tg: com.iduanjunew.app.tg.TGStore
        private set
    lateinit var manga: com.iduanjunew.app.manga.MangaStore
        private set
    lateinit var huangguo: com.iduanjunew.app.core.huangguo.HuangguoClient
        private set
    lateinit var updater: com.iduanjunew.app.update.AppUpdater
        private set
    lateinit var webdav: com.iduanjunew.app.data.WebDAVSync
        private set
    lateinit var musicStore: com.iduanjunew.app.music.MusicStore
        private set
    lateinit var lxMusicStore: com.iduanjunew.app.music.LXMusicSourceStore
        private set
    lateinit var musicFreeStore: com.iduanjunew.app.music.MusicFreePluginStore
        private set
    lateinit var musicPlayer: com.iduanjunew.app.music.MusicPlayerController
        private set

    /** Covers: 黄果 CDNs obfuscate images (AES / XOR) — decoded in an OkHttp interceptor; TVBox covers carry request headers. */
    override fun newImageLoader(): coil.ImageLoader = coil.ImageLoader.Builder(this)
        .okHttpClient {
            okhttp3.OkHttpClient.Builder().addInterceptor(com.iduanjunew.app.huangguo.CoverDecryptInterceptor)
                .dns(com.iduanjunew.app.tvbox.TVBoxPictureGuard).addNetworkInterceptor(com.iduanjunew.app.tvbox.TVBoxPictureGuard).build()
        }
        .components {
            add(com.iduanjunew.app.tvbox.TVBoxPictureInterceptor)
            add(com.iduanjunew.app.plugin.PluginImageFetcher.Factory())
            add(com.iduanjunew.app.tg.TDLibImageFetcher.Factory())
        }
        .crossfade(true).build()

    override fun onCreate() {
        super.onCreate()
        instance = this
        com.iduanjunew.app.ui.components.GlassRenderSafety.init(this)
        com.iduanjunew.app.ui.components.StartupCrashLog.install(this)
        settings = SettingsStore(this)
        contentFilter = com.iduanjunew.app.data.ContentFilterStore(this).also { it.apply() }
        com.iduanjunew.app.core.novel.NovelSources.configureStorage(filesDir)
        HGPlayerDevice.storageDir = filesDir
        com.iduanjunew.app.core.hongguo.HGNet.playerUsesSystemProxy = settings.playerUsesSystemProxy
        HGPlayerDevice.overrideProvider = {
            settings.playerDeviceOverride()?.let { it }
        }
        hongguo = HongguoClient(filesDir)
        hgWebAccount = com.iduanjunew.app.data.HongguoWebAccount(this)
        com.iduanjunew.app.core.hls.HLSAdFilter.enabled = getSharedPreferences("idj", MODE_PRIVATE).getBoolean("stv.hls.adstrip", true)
        library = LibraryStore(this)
        cms = com.iduanjunew.app.data.CMSStore(this)
        tvbox = com.iduanjunew.app.tvbox.TVBoxStore(this)
        plugins = com.iduanjunew.app.plugin.PluginStore(this)
        // 兼容层执行器：py 源走内嵌 CPython（无 python 的包如实报 E_PY_UNSUPPORTED），
        // XBPQ 规则引擎由 Kotlin 侧提供（不依赖 Python）。装完再按适配器版本重注册，
        // 否则已导入的兼容源在 App 重启后不会被识别为虚拟插件。
        plugins.compatExec = com.iduanjunew.app.plugin.CompatPyExec(this)
        plugins.rehydrateCompat()
        pluginAccounts = com.iduanjunew.app.plugin.PluginAccountManager(this)
        tdlib = com.iduanjunew.app.tg.TDLibService(this)
        tdlib.bootstrapAsync()
        tg = com.iduanjunew.app.tg.TGStore(this)
        manga = com.iduanjunew.app.manga.MangaStore(this)
        huangguo = com.iduanjunew.app.core.huangguo.HuangguoClient(filesDir, com.iduanjunew.app.huangguo.PrefsMap(this), com.iduanjunew.app.huangguo.WebViewCookieJar)
        com.iduanjunew.app.core.hls.HLSAdFilter.enabled = settings.adStripEnabled
        updater = com.iduanjunew.app.update.AppUpdater(this)
        webdav = com.iduanjunew.app.data.WebDAVSync(this)
        com.iduanjunew.app.music.AppAudioArbiter.init(this)
        musicStore = com.iduanjunew.app.music.MusicStore(this)
        lxMusicStore = com.iduanjunew.app.music.LXMusicSourceStore(this)
        musicFreeStore = com.iduanjunew.app.music.MusicFreePluginStore(this)
        musicPlayer = com.iduanjunew.app.music.MusicPlayerController(this, musicStore)
        // idj1 novel plugins: core engine asks the app for a plugin instance; the reader's progress writes push
        // to the site's official bookshelf through the shared PluginAccountManager (SPEC_ZH §6.6).
        com.iduanjunew.app.core.plugin.PluginNovelBridge.resolver = { id ->
            runCatching { plugins.novel(id) }.getOrNull()
        }
        com.iduanjunew.app.core.novel.NovelSources.onChapterLoaded = { sourceId, bookId, chapterIndex, chapterId ->
            com.iduanjunew.app.core.plugin.PluginNovelSource.pluginIdOf(sourceId)?.let { pid ->
                pluginAccounts.notePluginChapter(pid, bookId, chapterIndex, chapterId)
            }
        }
        com.iduanjunew.app.core.novel.NovelSources.onProgress = { sourceId, bookId, chapterIndex, _ ->
            com.iduanjunew.app.core.plugin.PluginNovelSource.pluginIdOf(sourceId)?.let { pid ->
                pluginAccounts.reportNovelProgressAsync(pid, bookId, chapterIndex)
            }
        }
        com.iduanjunew.app.core.novel.LegadoWebView.backstage = com.iduanjunew.app.novel.AndroidBackstageWebView(this)
        com.iduanjunew.app.core.novel.LegadoCookies.bridge = object : com.iduanjunew.app.core.novel.LegadoCookies.PlatformBridge {
            override fun getCookies(url: String): String? = runCatching { android.webkit.CookieManager.getInstance().getCookie(url) }.getOrNull()
            override fun setCookie(url: String, cookieHeader: String) {
                runCatching {
                    val cm = android.webkit.CookieManager.getInstance()
                    cm.setAcceptCookie(true)
                    cm.setCookie(url, cookieHeader)
                    cm.flush()
                }
            }
            override fun removeCookiesForDomain(url: String) {
                runCatching {
                    val cm = android.webkit.CookieManager.getInstance()
                    val existing = cm.getCookie(url) ?: return
                    for (part in existing.split(';')) {
                        val name = part.substringBefore('=').trim()
                        if (name.isNotEmpty()) cm.setCookie(url, "$name=; Max-Age=0; Path=/")
                    }
                    cm.flush()
                }
            }
        }
    }

    companion object {
        lateinit var instance: IdjApp
            private set
    }
}
