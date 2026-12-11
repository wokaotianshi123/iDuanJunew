import SwiftUI

/// Standalone Yimeng-styled Music root tab (`发现 · 排行 · 典藏 · 曲库`), mounted directly in `RootTabView`'s
/// bottom tab bar & iPad left navigation rail with 100% direct no-proxy upstream connections.
struct MusicHomeView: View {
    enum SubTab: String, CaseIterable, Hashable {
        case discover = "发现"
        case charts = "排行"
        case archive = "典藏"
        case library = "曲库"
    }

    var isRootTab: Bool = true

    init(isRootTab: Bool = true) {
        self.isRootTab = isRootTab
    }
    @Environment(\.colorScheme) var scheme
    @Environment(\.layoutMetrics) var layout
    @Environment(\.railLeadingInset) var railInset
    @Environment(\.dismiss) var dismiss
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @ObservedObject var store = MusicStore.shared
    @ObservedObject var player = MusicPlayerEngine.shared
    @ObservedObject var arbiter = AppAudioArbiter.shared
    @ObservedObject var pluginStore = PluginStore.shared
    @ObservedObject var accounts = PluginAccountManager.shared
    @ObservedObject var lxStore = LXMusicSourceStore.shared
    @ObservedObject var mfStore = MusicFreePluginStore.shared

    @State var subTab: SubTab = .discover
    @State var chartPluginID: String? = nil
    @State var charts: [MusicChart] = []
    @State var dailyTracks: [MusicTrack] = []
    @State var dailyIsPersonalized = false
    @State var recommendedPlaylists: [MusicPlaylist] = []
    @State var recPlaylistsPersonalized = false
    @State var fmTracks: [MusicTrack] = []
    @State var fmIsPersonalized = false
    @State var fmSourceLabel = "私人 FM"
    @State var loadingFM = false
    @State var heroIndex = 0
    @State var loadingCharts = false
    @State var openedChart: MusicChart?
    struct YueqianPayload: Identifiable {
        let id = UUID()
        let track: MusicTrack
        let coverURL: String
        let hook: String
    }

    @State var searchText = ""
    @State var searchResults: [MusicTrack] = []
    @State var searching = false
    @State var presentedYueqian: YueqianPayload?
    @State var yueqianHook: String = "谁都只得那双手 靠拥抱亦难任你拥有"
    @State var toastText: String?
    @State var archiveFocus: Double = 0
    @State var archiveDrag: CGFloat = 0
    @State var archiveLastIdx: Int = 0
    @State var librarySegment = 0
    @State var showAddNASSheet = false
    @State var showImportMF = false
    @State var showNewPlaylistAlert = false
    @State var newPlaylistName = ""
    @State var editingCookieSource: MusicSourcePref?
    @State var cookieDraft = ""
    @State var openedPlaylist: MusicPlaylist?

    var pad: CGFloat { layout.pagePadding }

    var body: some View {
        ZStack(alignment: .top) {
            YMTheme.base(scheme)
                .padding(.leading, -railInset)
                .ignoresSafeArea()
            if let cover = player.currentTrack?.coverURL.nilIfEmpty ?? charts.first?.coverURLs.first {
                MusicHomeAmbientBackdrop(coverURL: cover, isDark: scheme == .dark)
                    .equatable()
                    .padding(.leading, -railInset)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            VStack(spacing: 0) {
                if !isRootTab {
                    HStack(spacing: 12) {
                        Button { dismiss() } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(YMTheme.fg(scheme))
                                .frame(width: 38, height: 38)
                                .ymControlSurface(Circle(), floating: true)
                        }
                        .buttonStyle(GlassPress())
                        Text("音乐")
                            .font(.system(size: 20, weight: .heavy))
                            .foregroundStyle(YMTheme.fg(scheme))
                        Spacer()
                    }
                    .padding(.horizontal, pad)
                    .padding(.top, 8)
                    .padding(.bottom, 2)
                }

                // Yimeng signature DoodleTabs directly at top (zero double top bar)
                HStack(spacing: 10) {
                    YMDoodleTabs(items: SubTab.allCases, selection: $subTab) { $0.rawValue }
                    Spacer(minLength: 4)
                    Button { Router.push(.musicSettings) } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(YMTheme.secondary(scheme))
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(YMTheme.fill(scheme)))
                    }
                    .buttonStyle(GlassPress())
                    .accessibilityLabel("音乐与音源设置")
                }
                .padding(.horizontal, pad)
                .padding(.top, isRootTab ? 10 : 6)
                .padding(.bottom, 6)

                Group {
                    switch subTab {
                    case .discover: discoverScroll
                    case .charts: chartsScroll
                    case .archive: archiveStage
                    case .library: libraryScroll
                    }
                }
            }

            if let toastText {
                Text(toastText)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(scheme == .dark ? .black : .white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(scheme == .dark ? YMTheme.lime : Color.black))
                    .padding(.top, 52)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .task {
            syncChartPlatformWithEnabledSources()
            if charts.isEmpty || recommendedPlaylists.isEmpty { await reloadCharts(force: false) }
            if store.hasAnyLoggedInSource && store.cloudPlaylists.isEmpty {
                _ = await store.syncCloudPlaylists()
            }
        }
        .compatOnChange(of: enabledSourcesFingerprint) { _ in
            syncChartPlatformWithEnabledSources()
            let allowSet = Set(catalogSources.map(\.id))
            charts = charts.filter { $0.pluginId.map { allowSet.contains($0) } ?? false }
            recommendedPlaylists = recommendedPlaylists.filter { $0.pluginId.map { allowSet.contains($0) } ?? false }
            dailyTracks = dailyTracks.filter { $0.pluginId.map { allowSet.contains($0) } ?? false }
            fmTracks = fmTracks.filter { $0.pluginId.map { allowSet.contains($0) } ?? false }
            heroIndex = 0
            Task { await reloadCharts(force: true) }
        }
        .compatOnChange(of: store.loginFingerprint) { _ in
            Task {
                await reloadCharts(force: true)
                if store.hasAnyLoggedInSource {
                    _ = await store.syncCloudPlaylists()
                }
            }
        }
        .task(id: yueqianTrack?.id) {
            guard let t = yueqianTrack else { return }
            let lrc = await MusicProviderHub.shared.fetchLyrics(
                for: t,
                lrclibEnabled: store.settings.lrclibEnabled
            )
            if let hook = MusicLyricsParser.pickYueqianHook(from: lrc) {
                yueqianHook = hook
            }
        }
        .compatOnChange(of: chartPluginID) { _ in
            Task { await reloadCharts(force: false) }
        }
        .sheet(item: $openedChart) { chart in
            MusicTrackListSheet(
                title: chart.name,
                subtitle: chart.updatedLabel,
                sourceLabel: chart.displaySourceLabel,
                tracks: chart.tracks,
                canClone: true,
                onClone: {
                    let res = store.cloneChartAsPlaylist(name: chart.name, tracks: chart.tracks)
                    showToast("已克隆到本地歌单：导入 \(res.added) 首\(res.skipped > 0 ? "，跳过 \(res.skipped) 首重复" : "")")
                }
            )
        }
        .sheet(item: $openedPlaylist) { pl in
            MusicTrackListSheet(
                title: pl.name,
                subtitle: pl.subtitle,
                sourceLabel: "本地歌单",
                tracks: pl.tracks,
                canClone: false,
                onClone: nil
            )
        }
        .sheet(item: $presentedYueqian) { payload in
            YueqianSheetView(track: payload.track, coverURL: payload.coverURL, lyricHook: payload.hook)
        }
        .sheet(isPresented: $showAddNASSheet) {
            MusicAddNASSheet { cfg in
                store.saveNAS(cfg)
                showToast("已保存 \(cfg.kind.label) 直连配置")
                Task {
                    let tracks = await MusicProviderHub.shared.fetchNASTracks(config: cfg)
                    store.setNASTracks(tracks, for: cfg.id)
                    if !tracks.isEmpty { showToast("已直连 \(cfg.name)：加载 \(tracks.count) 首曲目") }
                }
            }
        }
        .sheet(isPresented: $showImportMF) {
            MusicImportMFSheet { msg in
                showToast(msg)
                Task { await reloadCharts(force: true) }
            }
        }
        .sheet(item: $editingCookieSource) { src in
            DSSheet("配置 \(src.kind.fullName) Cookie", subtitle: "可选：仅存于本机，用于解锁无损/会员直链，无任何服务端中转") {
                VStack(alignment: .leading, spacing: 14) {
                    TextEditor(text: $cookieDraft)
                        .font(.system(size: 13, design: .monospaced))
                        .frame(height: 120)
                        .padding(8)
                        .background(YMTheme.fill(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    HStack(spacing: 12) {
                        Button("清除") {
                            store.setSourceCookie(src.id, cookie: nil)
                            editingCookieSource = nil
                            showToast("已清除本机 Cookie")
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(YMTheme.fill(scheme), in: Capsule())
                        Button("保存") {
                            store.setSourceCookie(src.id, cookie: cookieDraft)
                            editingCookieSource = nil
                            showToast("已保存至本机存储")
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(scheme == .dark ? .black : .white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Capsule().fill(YMTheme.fg(scheme)))
                    }
                    Spacer()
                }
                .padding(20)
            }
        }
        .alert("新建本地歌单", isPresented: $showNewPlaylistAlert) {
            TextField("歌单名称", text: $newPlaylistName)
            Button("取消", role: .cancel) { newPlaylistName = "" }
            Button("创建") {
                store.createPlaylist(name: newPlaylistName)
                newPlaylistName = ""
                showToast("已创建本地歌单")
            }
        }
    }

    // MARK: - 1. 发现 (Discover: Quick Search + Hero + 今日乐签 + 每日推荐 + 私人 FM + 最近常听)

    struct MusicCatalogEntry: Identifiable, Hashable {
        let id: String
        let name: String
        let version: String
    }

    var installedMusicPlugins: [InstalledPlugin] {
        pluginStore.plugins.filter { $0.enabled && $0.manifest.type == .music }
    }

    var catalogSources: [MusicCatalogEntry] {
        installedMusicPlugins.map { MusicCatalogEntry(id: $0.id, name: $0.manifest.name, version: $0.manifest.version) }
            + mfStore.enabledPlugins().map { MusicCatalogEntry(id: $0.pluginID, name: $0.name, version: $0.version) }
    }

    var enabledSourcesFingerprint: String {
        catalogSources.map { "\($0.id):\($0.version)" }.joined(separator: ",")
    }

    var visibleCharts: [MusicChart] {
        let allow = Set(catalogSources.map(\.id))
        return charts.filter { $0.pluginId.map { allow.contains($0) } ?? false }
    }

    var visibleRecommendedPlaylists: [MusicPlaylist] {
        let allow = Set(catalogSources.map(\.id))
        return recommendedPlaylists.filter { $0.pluginId.map { allow.contains($0) } ?? false }
    }

    var searchPlaceholderText: String {
        var names = catalogSources.map(\.name)
        if !store.nasConfigs.isEmpty { names.append("个人 NAS") }
        if names.isEmpty { return "请先安装音乐插件或导入 MusicFree" }
        return names.count > 1 ? "聚合搜歌（\(names.joined(separator: " / "))）" : "搜歌（\(names[0])）"
    }

    var heroTracks: [MusicTrack] {
        let pool = dailyTracks
            + visibleCharts.flatMap(\.tracks)
            + store.recents
        var seen = Set<String>()
        var picked: [MusicTrack] = []
        for t in pool where !t.coverURL.isEmpty && seen.insert(t.id).inserted {
            picked.append(t)
            if picked.count >= 5 { break }
        }
        if picked.isEmpty, let first = pool.first { return [first] }
        return picked
    }

    func syncChartPlatformWithEnabledSources() {
        let ids = catalogSources.map(\.id)
        if ids.isEmpty {
            chartPluginID = nil
        } else if let cur = chartPluginID {
            if !ids.contains(cur) { chartPluginID = ids.count == 1 ? ids.first : nil }
        } else if ids.count == 1 {
            chartPluginID = ids.first
        }
    }

    var yueqianTrack: MusicTrack? {
        let base = store.favorites.first(where: { !$0.coverURL.isEmpty })
            ?? store.recents.first(where: { !$0.coverURL.isEmpty })
            ?? dailyTracks.first(where: { !$0.coverURL.isEmpty })
            ?? visibleCharts.first?.tracks.first
            ?? store.favorites.first
            ?? store.recents.first
        return base
    }

    func resolvedCover(for track: MusicTrack) -> String {
        if !track.coverURL.isEmpty { return track.coverURL }
        for c in visibleCharts {
            if let hit = c.tracks.first(where: { ($0.id == track.id || $0.title == track.title) && !$0.coverURL.isEmpty }) {
                return hit.coverURL
            }
        }
        return visibleCharts.first?.coverURLs.first ?? ""
    }

    var discoverScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Multi-source instant search bar (client-side parallel search)
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(YMTheme.secondary(scheme))
                    TextField(
                        "",
                        text: $searchText,
                        prompt: Text(searchPlaceholderText).foregroundColor(YMTheme.secondary(scheme))
                    )
                    .font(.system(size: 14.5))
                    .foregroundStyle(YMTheme.fg(scheme))
                    .submitLabel(.search)
                    .onSubmit { Task { await runSearch() } }
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                            searchResults = []
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(YMTheme.secondary(scheme))
                        }
                        .buttonStyle(.plain)
                    }
                    Button {
                        Task { await runSearch() }
                    } label: {
                        Text(searching ? "搜…" : "搜索")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundStyle(scheme == .dark ? .black : .white)
                            .padding(.horizontal, 12)
                            .frame(height: 28)
                            .background(Capsule().fill(YMTheme.fg(scheme)))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .frame(height: 44)
                .background(Capsule().fill(YMTheme.fill(scheme)))
                .overlay(
                    Capsule().strokeBorder(
                        YMTheme.dashBorder(scheme),
                        style: StrokeStyle(lineWidth: 1.0, lineCap: .round, dash: [5.5, 3.8])
                    )
                )

                if !searchResults.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("聚合搜索结果（\(searchResults.count)）")
                                .font(.system(size: 16, weight: .bold))
                            Spacer()
                            Button("清空") { searchResults = []; searchText = "" }
                                .font(.system(size: 12.5))
                                .foregroundStyle(YMTheme.secondary(scheme))
                        }
                        ForEach(searchResults.prefix(20)) { t in
                            MusicTrackRow(track: t, isCurrent: player.currentTrack?.id == t.id) {
                                player.play(track: t, in: searchResults, openFull: false)
                            }
                        }
                    }
                } else if catalogSources.isEmpty {
                    let activeLX = lxStore.sources.filter(\.enabled)
                    VStack(spacing: 16) {
                        Image(systemName: activeLX.isEmpty ? "music.note.list" : "waveform.badge.magnifyingglass")
                            .font(.system(size: 34, weight: .semibold))
                            .foregroundStyle(YMTheme.accent(scheme))
                            .frame(width: 68, height: 68)
                            .background(Circle().fill(YMTheme.fill(scheme)))
                        VStack(spacing: 6) {
                            Text(activeLX.isEmpty ? "暂未安装音乐插件" : "已导入洛雪音源，还需曲库插件")
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(YMTheme.fg(scheme))
                            Text(
                                activeLX.isEmpty
                                    ? "App 保持纯净，不内置第三方在线音乐平台。可导入外部音乐插件（.idjplugin）、社区 MusicFree 插件（.js / 订阅），或连接个人 NAS 与洛雪音源。"
                                    : "已启用「\(activeLX.map(\.name).joined(separator: "、"))」。洛雪 .js 仅负责音频直链解析，不含搜索与榜单；导入任意 .idjplugin 或 MusicFree 插件即可搜歌看榜并自动联动。"
                            )
                                .font(.system(size: 13))
                                .foregroundStyle(YMTheme.secondary(scheme))
                                .multilineTextAlignment(.center)
                                .lineSpacing(4)
                        }
                        HStack(spacing: 8) {
                            Button {
                                Router.push(.plugins)
                            } label: {
                                Text("插件管理")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(scheme == .dark ? .black : .white)
                                    .padding(.horizontal, 14)
                                    .frame(height: 36)
                                    .background(Capsule().fill(YMTheme.fg(scheme)))
                            }
                            .buttonStyle(GlassPress())
                            Button {
                                showImportMF = true
                            } label: {
                                Text("导入 MusicFree")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(YMTheme.fg(scheme))
                                    .padding(.horizontal, 14)
                                    .frame(height: 36)
                                    .background(Capsule().fill(YMTheme.fill(scheme)))
                            }
                            .buttonStyle(GlassPress())
                            Button {
                                showAddNASSheet = true
                            } label: {
                                Text("连接 NAS")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(YMTheme.fg(scheme))
                                    .padding(.horizontal, 14)
                                    .frame(height: 36)
                                    .background(Capsule().fill(YMTheme.fill(scheme)))
                            }
                            .buttonStyle(GlassPress())
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                    .padding(.horizontal, 20)
                    .ymCard(radius: 22)

                    if !store.nasTracks.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("个人 NAS 曲库（\(store.nasTracks.count)）")
                                    .font(.system(size: 17, weight: .bold))
                                Spacer()
                                Button("查看全部 ›") { subTab = .library; librarySegment = 2 }
                                    .font(.system(size: 13))
                                    .foregroundStyle(YMTheme.secondary(scheme))
                            }
                            VStack(spacing: 4) {
                                ForEach(Array(store.nasTracks.prefix(6).enumerated()), id: \.element.id) { idx, t in
                                    MusicTrackRow(rank: idx + 1, track: t, list: store.nasTracks)
                                }
                            }
                        }
                    }

                    if !store.recents.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("最近播放")
                                .font(.system(size: 19, weight: .bold))
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 12) {
                                    ForEach(store.recents.prefix(10)) { t in
                                        Button {
                                            player.play(track: t, in: store.recents)
                                        } label: {
                                            VStack(alignment: .leading, spacing: 6) {
                                                YMCoverImage(url: t.coverURL, corner: 12)
                                                    .frame(width: 124, height: 124)
                                                Text(t.title)
                                                    .font(.system(size: 13.5, weight: .semibold))
                                                    .foregroundStyle(YMTheme.fg(scheme))
                                                    .lineLimit(1)
                                                    .truncationMode(.middle)
                                                Text(t.artist)
                                                    .font(.system(size: 12))
                                                    .foregroundStyle(YMTheme.secondary(scheme))
                                                    .lineLimit(1)
                                            }
                                            .frame(width: 124)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                } else {
                    // Swipeable Hero Spotlight Carousel (left/right swipe across up to 5 picks)
                    if !heroTracks.isEmpty {
                        heroCarousel(heroTracks)
                    } else if loadingCharts {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(YMTheme.fill(scheme))
                            .frame(height: 184)
                            .overlay { ProgressView().tint(YMTheme.accent(scheme)) }
                    }

                    // 暖纸撕边「今日乐签」 (YueqianHomeTicket)
                    if let yTrack = yueqianTrack {
                        Button {
                            presentedYueqian = YueqianPayload(
                                track: yTrack,
                                coverURL: resolvedCover(for: yTrack),
                                hook: yueqianHook
                            )
                        } label: {
                            yueqianTicket(yTrack)
                        }
                        .buttonStyle(.plain)
                    }

                    // 每日推荐 + 私人 FM (Yimeng dashed cards)
                    HStack(spacing: 12) {
                        dailyMixCard
                        fmCard
                    }
                    .fixedSize(horizontal: false, vertical: true)

                    // 推荐歌单 (横向精选/个性推荐歌单卡片流)
                    if !visibleRecommendedPlaylists.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(alignment: .firstTextBaseline) {
                                HStack(spacing: 6) {
                                    YMDoodleSparkle()
                                        .fill(YMTheme.accent(scheme))
                                        .frame(width: 11, height: 11)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text("推荐歌单")
                                                .font(.system(size: 19, weight: .bold))
                                            if recPlaylistsPersonalized {
                                                Text("个性")
                                                    .font(.system(size: 9.5, weight: .black))
                                                    .foregroundStyle(scheme == .dark ? .black : .white)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1.5)
                                                    .background(Capsule().fill(YMTheme.accent(scheme)))
                                            }
                                        }
                                        YMScribbleUnderline()
                                            .stroke(YMTheme.accent(scheme).opacity(0.68), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                                            .frame(width: 30, height: 4)
                                    }
                                }
                                Spacer()
                                Button {
                                    Task { await reloadCharts(force: true) }
                                } label: {
                                    Label("换一批", systemImage: "arrow.clockwise")
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(YMTheme.secondary(scheme))
                                }
                                .buttonStyle(.plain)
                            }
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 12) {
                                    ForEach(visibleRecommendedPlaylists) { pl in
                                        Button {
                                            Router.push(.musicPlaylist(pl))
                                        } label: {
                                            VStack(alignment: .leading, spacing: 6) {
                                                ZStack(alignment: .bottomLeading) {
                                                    YMCoverImage(url: pl.displayCoverURL, corner: 14)
                                                        .frame(width: 136, height: 136)
                                                    LinearGradient(
                                                        colors: [.clear, .black.opacity(0.62)],
                                                        startPoint: .center,
                                                        endPoint: .bottom
                                                    )
                                                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                                    HStack(spacing: 4) {
                                                        if let badge = pl.playCountText, !badge.isEmpty {
                                                            Text(badge)
                                                                .font(.system(size: 10, weight: .bold))
                                                                .foregroundStyle(.white)
                                                                .padding(.horizontal, 6)
                                                                .padding(.vertical, 2)
                                                                .background(Capsule().fill(Color.black.opacity(0.55)))
                                                        }
                                                        Spacer(minLength: 2)
                                                        if let src = pl.source {
                                                            Text(src.label)
                                                                .font(.system(size: 9.5, weight: .bold))
                                                                .foregroundStyle(.black)
                                                                .padding(.horizontal, 5)
                                                                .padding(.vertical, 2)
                                                                .background(Capsule().fill(YMTheme.lime))
                                                        }
                                                    }
                                                    .padding(7)
                                                }
                                                .frame(width: 136, height: 136)
                                                Text(pl.name)
                                                    .font(.system(size: 13, weight: .semibold))
                                                    .foregroundStyle(YMTheme.fg(scheme))
                                                    .lineLimit(2)
                                                    .multilineTextAlignment(.leading)
                                                    .frame(width: 136, alignment: .leading)
                                            }
                                            .frame(width: 136, alignment: .topLeading)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }

                    // 为你推荐 (首页直出 4 首推荐歌曲预览)
                    if !dailyTracks.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(alignment: .firstTextBaseline) {
                                HStack(spacing: 6) {
                                    YMDoodleSparkle()
                                        .fill(YMTheme.accent(scheme))
                                        .frame(width: 11, height: 11)
                                    Text(dailyIsPersonalized ? "为你推荐" : "今日精选推荐")
                                        .font(.system(size: 19, weight: .bold))
                                }
                                Spacer()
                                Button("查看全部 \(dailyTracks.count) 首 ›") {
                                    Router.push(.musicDailyRec(dailyTracks))
                                }
                                .font(.system(size: 13))
                                .foregroundStyle(YMTheme.secondary(scheme))
                            }
                            VStack(spacing: 4) {
                                ForEach(Array(dailyTracks.prefix(4).enumerated()), id: \.element.id) { idx, t in
                                    MusicTrackRow(rank: idx + 1, track: t, list: dailyTracks)
                                }
                            }
                        }
                    }

                    // 权威榜单速览（严格仅展示已启用音源的榜单）
                    if !visibleCharts.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(alignment: .firstTextBaseline) {
                                HStack(spacing: 6) {
                                    YMDoodleSparkle()
                                        .fill(YMTheme.accent(scheme))
                                        .frame(width: 11, height: 11)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(catalogSources.count > 1 ? "权威多源榜单" : "\(catalogSources.first?.name ?? "音乐")实时榜单")
                                            .font(.system(size: 19, weight: .bold))
                                        YMScribbleUnderline()
                                            .stroke(YMTheme.accent(scheme).opacity(0.68), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                                            .frame(width: 30, height: 4)
                                    }
                                }
                                Spacer()
                                Button("全部榜单 ›") { subTab = .charts }
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(YMTheme.secondary(scheme))
                            }
                            ForEach(visibleCharts.prefix(2)) { c in
                                chartCard(c)
                            }
                        }
                    }

                    // 最近常听
                    if !store.recents.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("最近播放")
                                .font(.system(size: 19, weight: .bold))
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 12) {
                                    ForEach(store.recents.prefix(10)) { t in
                                        Button {
                                            player.play(track: t, in: store.recents)
                                        } label: {
                                            VStack(alignment: .leading, spacing: 6) {
                                                YMCoverImage(url: t.coverURL, corner: 12)
                                                    .frame(width: 124, height: 124)
                                                Text(t.title)
                                                    .font(.system(size: 13.5, weight: .semibold))
                                                    .foregroundStyle(YMTheme.fg(scheme))
                                                    .lineLimit(1)
                                                    .truncationMode(.middle)
                                                Text(t.artist)
                                                    .font(.system(size: 12))
                                                    .foregroundStyle(YMTheme.secondary(scheme))
                                                    .lineLimit(1)
                                            }
                                            .frame(width: 124)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, pad)
            .padding(.top, 6)
            .padding(.bottom, player.hasActiveSession ? 176 : 112)
        }
        .refreshable { await reloadCharts(force: true) }
    }

    func heroCarousel(_ tracks: [MusicTrack]) -> some View {
        let h: CGFloat = layout.useRail ? 216 : 168
        let corner: CGFloat = layout.useRail ? 24 : 22
        let safeIdx = min(max(0, heroIndex), max(0, tracks.count - 1))
        let currentCover = tracks.indices.contains(safeIdx) ? tracks[safeIdx].coverURL : ""

        return TabView(selection: Binding(
            get: { safeIdx },
            set: { heroIndex = $0 }
        )) {
            ForEach(Array(tracks.enumerated()), id: \.element.id) { idx, track in
                heroCard(track, queue: dailyTracks.isEmpty ? tracks : dailyTracks)
                    .tag(idx)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .frame(height: h)
        .background {
            ZStack {
                Color(red: 0.075, green: 0.078, blue: 0.095)
                if !currentCover.isEmpty {
                    CoverBackdrop(url: currentCover)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(0.76)
                }
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.28), location: 0),
                        .init(color: .black.opacity(0.56), location: 0.55),
                        .init(color: .black.opacity(0.80), location: 1),
                    ],
                    startPoint: .topTrailing,
                    endPoint: .bottomLeading
                )
            }
            .allowsHitTesting(false)
        }
        .overlay(alignment: .bottomTrailing) {
            if tracks.count > 1 {
                HStack(spacing: 4) {
                    ForEach(0..<tracks.count, id: \.self) { i in
                        Capsule()
                            .fill(i == safeIdx ? YMTheme.lime : Color.white.opacity(0.36))
                            .frame(width: i == safeIdx ? 16 : 5, height: 5)
                            .animation(DS.motion(.easeOut(duration: 0.2), reduce: reduceMotion), value: safeIdx)
                    }
                }
                .padding(.trailing, layout.useRail ? 22 : 14)
                .padding(.bottom, layout.useRail ? 20 : 25)
                .allowsHitTesting(false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .strokeBorder(Color.white.opacity(0.20), style: StrokeStyle(lineWidth: 1.15, lineCap: .round, dash: [7, 5]))
                .allowsHitTesting(false)
        )
        .shadow(color: .black.opacity(scheme == .dark ? 0.36 : 0.16), radius: 14, y: 8)
    }

    func heroCard(_ track: MusicTrack, queue: [MusicTrack]) -> some View {
        let isPersonal = dailyIsPersonalized && dailyTracks.contains(where: { $0.id == track.id })
        let artSize: CGFloat = layout.useRail ? 150 : 112
        let vinylSize: CGFloat = artSize - 8
        let vinylPeek: CGFloat = layout.useRail ? 24 : 18
        let padH: CGFloat = layout.useRail ? 20 : 14
        let seed = UInt64(abs(track.id.hashValue) % 97 + 7)

        return HStack(alignment: .center, spacing: layout.useRail ? 22 : 14) {
            // Left: intact 1:1 album sleeve + peeking dark vinyl edge (zero cropped heads!)
            ZStack(alignment: .leading) {
                Circle()
                    .fill(
                        AngularGradient(
                            colors: [
                                Color(white: 0.10), Color(white: 0.24), Color(white: 0.08),
                                Color(white: 0.22), Color(white: 0.09), Color(white: 0.10),
                            ],
                            center: .center
                        )
                    )
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.28), lineWidth: 1.0))
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.7).padding(9))
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.10), lineWidth: 0.7).padding(17))
                    .overlay(Circle().fill(YMTheme.lime.opacity(0.85)).frame(width: 24, height: 24))
                    .overlay(Circle().fill(Color.black).frame(width: 7, height: 7))
                    .frame(width: vinylSize, height: vinylSize)
                    .shadow(color: .black.opacity(0.45), radius: 8, x: 3, y: 3)
                    .offset(x: artSize - vinylSize + vinylPeek)

                YMCoverImage(url: track.coverURL, corner: layout.useRail ? 16 : 13)
                    .frame(width: artSize, height: artSize)
                    .overlay(
                        YMWobblyFrame(seed: seed, inset: -1.5)
                            .stroke(Color.white.opacity(0.42), lineWidth: 1.2)
                    )
                    .shadow(color: .black.opacity(0.42), radius: 12, y: 6)
            }
            .frame(width: artSize + vinylPeek, height: artSize, alignment: .leading)

            // Right: Yimeng editorial metadata stack + pure-white Play CTA
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 5) {
                    YMDoodleSparkle().fill(YMTheme.lime).frame(width: 9, height: 9)
                    Text("\(isPersonal ? "为你推荐" : "今日主打") · \(track.source.label)")
                        .font(.system(size: 11, weight: .heavy))
                        .tracking(0.4)
                        .foregroundStyle(YMTheme.lime)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.58))
                }

                Text(track.title)
                    .font(.system(size: layout.useRail ? 22 : 18, weight: .heavy))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)

                Button {
                    Router.push(.musicArtist(MusicArtistRef(
                        name: track.primaryArtistName,
                        artistId: track.artistId,
                        source: track.source,
                        coverURL: track.coverURL,
                        pluginId: track.pluginId
                    )))
                } label: {
                    HStack(spacing: 4) {
                        Text("\(track.artist) · \(track.qualityLabel)")
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                    }
                    .font(.system(size: layout.useRail ? 13 : 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.76))
                }
                .buttonStyle(.plain)
                .padding(.top, 5)

                Spacer(minLength: 8)

                Button {
                    player.play(track: track, in: queue, openFull: true)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "play.fill").font(.system(size: 10.5, weight: .bold))
                        Text("播放").font(.system(size: 12.5, weight: .bold))
                    }
                    .foregroundStyle(Color(red: 0.04, green: 0.04, blue: 0.05))
                    .padding(.horizontal, 14)
                    .frame(height: layout.useRail ? 34 : 30)
                    .background(Capsule().fill(Color.white))
                }
                .buttonStyle(PressScale(scale: 0.96))
            }
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .padding(.horizontal, padH)
        .padding(.vertical, layout.useRail ? 20 : 14)
        .contentShape(Rectangle())
        .onTapGesture {
            if !track.album.isEmpty || track.albumId != nil {
                Router.push(.musicAlbum(MusicAlbumRef(
                    name: track.album.isEmpty ? track.title : track.album,
                    albumId: track.albumId,
                    artist: track.primaryArtistName,
                    artistId: track.artistId,
                    source: track.source,
                    coverURL: track.coverURL
                )))
            } else {
                player.play(track: track, in: queue, openFull: true)
            }
        }
    }

    func yueqianTicket(_ track: MusicTrack) -> some View {
        let now = Date()
        let cal = Calendar.current
        let month = cal.component(.month, from: now)
        let day = cal.component(.day, from: now)
        let wkNames = ["", "周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let wk = wkNames[cal.component(.weekday, from: now)]

        return HStack(spacing: 0) {
            VStack(spacing: 2) {
                Text("\(month)月")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color(red: 0.45, green: 0.28, blue: 0.56))
                Text(String(format: "%02d", day))
                    .font(.system(size: 32, weight: .black, design: .rounded))
                    .foregroundStyle(YMTheme.paperInk)
                Text(wk)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(YMTheme.paperInk.opacity(0.55))
            }
            .frame(width: 82)

            Rectangle()
                .fill(Color.clear)
                .frame(width: 1)
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 0.5, y: 10))
                        p.addLine(to: CGPoint(x: 0.5, y: 88))
                    }
                    .stroke(YMTheme.paperInk.opacity(0.22), style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
                )

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("今日乐签")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(Color(red: 0.48, green: 0.22, blue: 0.62))
                    Text("「\(yueqianHook)」")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(YMTheme.paperInk)
                        .lineLimit(2)
                    Text("\(track.title) — \(track.artist)")
                        .font(.system(size: 11))
                        .foregroundStyle(YMTheme.paperInk.opacity(0.62))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                YMCoverImage(url: resolvedCover(for: track), corner: 8)
                    .frame(width: 58, height: 58)
                    .overlay(YMWobblyFrame(seed: track.seed, inset: -2).stroke(YMTheme.paperInk.opacity(0.45), lineWidth: 1.2))
                    .rotationEffect(.degrees(4))
            }
            .padding(.horizontal, 12)
        }
        .frame(height: 98)
        .background(YMTheme.paper)
        .clipShape(YMTicketShape(cornerRadius: 16, notchX: 82, notchRadius: 7))
        .shadow(color: .black.opacity(0.24), radius: 10, y: 4)
    }

    var dailyMixCard: some View {
        let previewTracks = dailyTracks
        let previewLine: String = {
            let names = previewTracks.prefix(2).map(\.title).joined(separator: " / ")
            if !names.isEmpty { return names }
            return store.hasAnyLoggedInSource ? "账号私人日推 · 30 首" : "今日精选混排 · 30 首"
        }()
        return Button {
            Router.push(.musicDailyRec(previewTracks))
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    HStack(spacing: 5) {
                        Text("每日推荐")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(YMTheme.fg(scheme))
                        if dailyIsPersonalized {
                            Text("私人")
                                .font(.system(size: 9.5, weight: .black))
                                .foregroundStyle(scheme == .dark ? .black : .white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(YMTheme.accent(scheme)))
                        }
                    }
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(scheme == .dark ? .black : .white)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(YMTheme.fg(scheme)))
                }
                Text(previewLine)
                    .font(.system(size: 12))
                    .foregroundStyle(YMTheme.secondary(scheme))
                    .lineLimit(2)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 108, maxHeight: .infinity, alignment: .topLeading)
            .ymCard(radius: 20)
        }
        .buttonStyle(.plain)
    }

    var fmCard: some View {
        let subtitle: String = {
            if let first = fmTracks.first { return "\(first.title) · \(first.primaryArtistName)" }
            return store.hasAnyLoggedInSource ? "账号私人 FM · 直连漫游" : "多源探索漫游 · 自动换源"
        }()
        return Button {
            Task {
                if !fmTracks.isEmpty {
                    let list = fmTracks
                    player.playMode = .loopAll
                    player.play(track: list[0], in: list, openFull: false)
                    showToast("\(fmSourceLabel) 已开启（共 \(list.count) 首）")
                    // Preload a fresh batch in the background for next tap
                    let fresh = await MusicProviderHub.shared.fetchPersonalFM(cookies: store.cookieMap, enabledSources: store.enabledOnlineSources)
                    if !fresh.tracks.isEmpty {
                        fmTracks = fresh.tracks
                        fmIsPersonalized = fresh.isPersonalized
                        fmSourceLabel = fresh.sourceLabel
                    }
                } else {
                    loadingFM = true
                    let res = await MusicProviderHub.shared.fetchPersonalFM(cookies: store.cookieMap, enabledSources: store.enabledOnlineSources)
                    loadingFM = false
                    let pool = res.tracks.isEmpty ? charts.flatMap(\.tracks).shuffled() : res.tracks
                    if let first = pool.first {
                        fmTracks = pool
                        fmIsPersonalized = res.isPersonalized
                        fmSourceLabel = res.sourceLabel
                        player.play(track: first, in: pool, openFull: false)
                        showToast("\(res.sourceLabel) 已开启（共 \(pool.count) 首）")
                    }
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    HStack(spacing: 5) {
                        Text("私人 FM")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(YMTheme.fg(scheme))
                        if fmIsPersonalized {
                            Text("私人")
                                .font(.system(size: 9.5, weight: .black))
                                .foregroundStyle(scheme == .dark ? .black : .white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(YMTheme.accent(scheme)))
                        }
                    }
                    Spacer()
                    if loadingFM {
                        ProgressView().scaleEffect(0.75).frame(width: 30, height: 30)
                    } else {
                        Image(systemName: "play.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(scheme == .dark ? .black : .white)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(YMTheme.fg(scheme)))
                    }
                }
                YMAnimatedWave(
                    waves: 4,
                    color: YMTheme.accent(scheme),
                    lineWidth: 2.2,
                    speed: player.isPlaying ? 3.4 : 1.6,
                    active: player.isPlaying && !player.showFullPlayer && subTab == .discover
                )
                    .frame(height: 16)
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(YMTheme.secondary(scheme))
                    .lineLimit(1)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 108, maxHeight: .infinity, alignment: .topLeading)
            .ymCard(radius: 20)
        }
        .buttonStyle(.plain)
    }

}
