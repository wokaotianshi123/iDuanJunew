import SwiftUI

// MARK: - 3. Artist Detail View (歌手详情 — Yimeng Faithful Push Route)

struct MusicArtistDetailView: View {
    let ref: MusicArtistRef
    @Environment(\.colorScheme) private var scheme
    @Environment(\.layoutMetrics) private var layout
    @ObservedObject private var player = MusicPlayerEngine.shared
    @ObservedObject private var store = MusicStore.shared

    @State private var detail: MusicArtistDetail?
    @State private var loading = true
    @State private var bioExpanded = false

    private var pad: CGFloat { layout.pagePadding }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Hero header
                ZStack(alignment: .bottomLeading) {
                    YMCoverImage(url: detail?.coverURL.isEmpty == false ? detail!.coverURL : (ref.coverURL ?? ""), corner: 24)
                        .frame(maxWidth: .infinity)
                        .frame(height: layout.useRail ? 280 : 250)
                        .clipped()
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.32), YMTheme.base(scheme)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    VStack(alignment: .leading, spacing: 4) {
                        Text(detail?.name ?? ref.name)
                            .font(.system(size: 28, weight: .black))
                            .foregroundStyle(YMTheme.fg(scheme))
                        HStack(spacing: 8) {
                            YMQualityBadge(label: ref.source.label, lossless: false)
                            if let d = detail {
                                Text("\(d.hotSongs.count) 首热门 · \(d.albums.count) 张专辑")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(YMTheme.secondary(scheme))
                            }
                        }
                    }
                    .padding(.horizontal, pad)
                    .padding(.bottom, 10)
                }

                // Action buttons
                HStack(spacing: 12) {
                    Button {
                        if let list = detail?.hotSongs, let first = list.first {
                            player.play(track: first, in: list, openFull: false)
                        }
                    } label: {
                        Label("播放热门", systemImage: "play.fill")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(scheme == .dark ? .black : .white)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(Capsule().fill(YMTheme.fg(scheme)))
                    }
                    .buttonStyle(.plain)
                    .disabled(detail?.hotSongs.isEmpty ?? true)

                    Button {
                        if let list = detail?.hotSongs, !list.isEmpty {
                            let shuf = list.shuffled()
                            player.playMode = .shuffle
                            player.play(track: shuf[0], in: shuf, openFull: false)
                        }
                    } label: {
                        Label("随机播放", systemImage: "shuffle")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(YMTheme.fg(scheme))
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(Capsule().fill(YMTheme.fill(scheme)))
                    }
                    .buttonStyle(.plain)
                    .disabled(detail?.hotSongs.isEmpty ?? true)
                }
                .padding(.horizontal, pad)

                // Collapsible Artist Bio
                if let bio = detail?.bio, !bio.isEmpty {
                    Button {
                        withAnimation(.snappy) { bioExpanded.toggle() }
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(bio)
                                .font(.system(size: 13.5))
                                .foregroundStyle(YMTheme.fg(scheme).opacity(0.86))
                                .lineLimit(bioExpanded ? nil : 3)
                                .multilineTextAlignment(.leading)
                            Text(bioExpanded ? "收起简介" : "展开全部简介")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(YMTheme.accent(scheme))
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .ymCard(radius: 16)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, pad)
                }

                if loading {
                    HStack { Spacer(); ProgressView().tint(YMTheme.accent(scheme)); Spacer() }
                        .padding(.vertical, 40)
                } else if let d = detail {
                    // Hot Songs
                    if !d.hotSongs.isEmpty {
                        Text("热门歌曲")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(YMTheme.fg(scheme))
                            .padding(.horizontal, pad)
                        LazyVStack(spacing: 4) {
                            ForEach(Array(d.hotSongs.prefix(20).enumerated()), id: \.element.id) { idx, t in
                                MusicTrackRow(rank: idx + 1, track: t, list: d.hotSongs)
                            }
                        }
                        .padding(.horizontal, pad)
                    }

                    // Albums Grid
                    if !d.albums.isEmpty {
                        Text("专辑作品")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(YMTheme.fg(scheme))
                            .padding(.horizontal, pad)
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: layout.useRail ? 155 : 140), spacing: 14)],
                            spacing: 16
                        ) {
                            ForEach(d.albums) { al in
                                NavigationLink(value: Route.musicAlbum(MusicAlbumRef(
                                    name: al.name,
                                    albumId: al.id,
                                    artist: al.artist,
                                    artistId: al.artistId,
                                    source: al.source,
                                    coverURL: al.coverURL
                                ))) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        YMCoverImage(url: al.coverURL, corner: 14)
                                            .aspectRatio(1, contentMode: .fit)
                                        Text(al.name)
                                            .font(.system(size: 13.5, weight: .bold))
                                            .foregroundStyle(YMTheme.fg(scheme))
                                            .lineLimit(1)
                                        Text([al.yearText, al.trackCount > 0 ? "\(al.trackCount) 首" : nil].compactMap { $0 }.joined(separator: " · "))
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(YMTheme.secondary(scheme))
                                            .lineLimit(1)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, pad)
                    }
                }
            }
            .padding(.bottom, player.shouldShowGlobalMiniBar ? 96 : 36)
        }
        .scrollIndicators(.hidden)
        .background(YMTheme.base(scheme).ignoresSafeArea())
        .dsNavigation(ref.name)
        .task(id: ref.id) {
            loading = true
            detail = await MusicProviderHub.shared.fetchArtistDetail(ref: ref)
            loading = false
        }
    }
}

// MARK: - 4. Album Detail View (专辑详情 — Yimeng Faithful Push Route)

struct MusicAlbumDetailView: View {
    let ref: MusicAlbumRef
    @Environment(\.colorScheme) private var scheme
    @Environment(\.layoutMetrics) private var layout
    @ObservedObject private var player = MusicPlayerEngine.shared
    @ObservedObject private var store = MusicStore.shared

    @State private var detail: MusicAlbumDetail?
    @State private var loading = true
    @State private var toast: String?

    private var pad: CGFloat { layout.pagePadding }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                // Centered Album Art Hero
                YMCoverImage(url: detail?.coverURL.isEmpty == false ? detail!.coverURL : (ref.coverURL ?? ""), corner: 20)
                    .frame(width: 224, height: 224)
                    .shadow(color: .black.opacity(0.38), radius: 22, y: 12)
                    .padding(.top, 12)

                VStack(spacing: 6) {
                    Text(detail?.name ?? ref.name)
                        .font(.system(size: 22, weight: .black))
                        .foregroundStyle(YMTheme.fg(scheme))
                        .multilineTextAlignment(.center)
                    NavigationLink(value: Route.musicArtist(MusicArtistRef(
                        name: detail?.artist ?? ref.artist,
                        artistId: detail?.artistId ?? ref.artistId,
                        source: ref.source,
                        coverURL: detail?.coverURL ?? ref.coverURL
                    ))) {
                        HStack(spacing: 4) {
                            Text(detail?.artist ?? ref.artist)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(YMTheme.accent(scheme))
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(YMTheme.accent(scheme))
                        }
                    }
                    .buttonStyle(.plain)

                    let meta = [detail?.releaseDate, detail?.company, detail.map { "\($0.tracks.count) 首歌曲" }]
                        .compactMap { $0 }
                        .filter { !$0.isEmpty }
                        .joined(separator: " · ")
                    if !meta.isEmpty {
                        Text(meta)
                            .font(.system(size: 12))
                            .foregroundStyle(YMTheme.secondary(scheme))
                    }
                }
                .padding(.horizontal, pad)

                // Play All + Shuffle + Clone
                HStack(spacing: 10) {
                    Button {
                        if let list = detail?.tracks, let first = list.first {
                            player.play(track: first, in: list, openFull: false)
                        }
                    } label: {
                        Label("播放专辑", systemImage: "play.fill")
                            .font(.system(size: 14.5, weight: .bold))
                            .foregroundStyle(scheme == .dark ? .black : .white)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(Capsule().fill(YMTheme.fg(scheme)))
                    }
                    .buttonStyle(.plain)
                    .disabled(detail?.tracks.isEmpty ?? true)

                    Button {
                        if let d = detail, !d.tracks.isEmpty {
                            let res = store.cloneChartAsPlaylist(name: d.name, tracks: d.tracks)
                            toast = "已收藏专辑为歌单（\(res.added) 首）"
                        }
                    } label: {
                        Label("收进歌单", systemImage: "plus.rectangle.on.folder")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(YMTheme.fg(scheme))
                            .padding(.horizontal, 16).frame(height: 44)
                            .background(Capsule().fill(YMTheme.fill(scheme)))
                    }
                    .buttonStyle(.plain)
                    .disabled(detail?.tracks.isEmpty ?? true)
                }
                .padding(.horizontal, pad)

                if loading {
                    ProgressView().tint(YMTheme.accent(scheme)).padding(.vertical, 40)
                } else if let d = detail, !d.tracks.isEmpty {
                    LazyVStack(spacing: 4) {
                        ForEach(Array(d.tracks.enumerated()), id: \.element.id) { idx, t in
                            MusicTrackRow(rank: idx + 1, track: t, list: d.tracks)
                        }
                    }
                    .padding(.horizontal, pad)

                    if !d.description.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("专辑介绍")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(YMTheme.fg(scheme))
                            Text(d.description)
                                .font(.system(size: 13))
                                .foregroundStyle(YMTheme.secondary(scheme))
                                .lineSpacing(4)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .ymCard(radius: 16)
                        .padding(.horizontal, pad)
                    }
                } else {
                    Text("暂未获取到该专辑的曲目列表")
                        .font(.system(size: 14))
                        .foregroundStyle(YMTheme.secondary(scheme))
                        .padding(.top, 36)
                }
            }
            .padding(.bottom, player.shouldShowGlobalMiniBar ? 96 : 36)
        }
        .scrollIndicators(.hidden)
        .background(YMTheme.base(scheme).ignoresSafeArea())
        .dsNavigation(ref.name)
        .dsToast($toast, icon: "checkmark.circle.fill", bottom: player.shouldShowGlobalMiniBar ? 78 : 18)
        .task(id: ref.id) {
            loading = true
            detail = await MusicProviderHub.shared.fetchAlbumDetail(ref: ref)
            loading = false
        }
    }
}

// MARK: - 5. Pushable Track List View (榜单详情 / 歌单详情 — Keeps Global Mini Bar Visible!)

struct MusicTrackListView: View {
    let title: String
    let subtitle: String
    let sourceLabel: String
    let tracks: [MusicTrack]
    let canClone: Bool
    var remoteSource: MusicSourceKind? = nil
    var remotePlaylistId: String? = nil
    var remotePluginId: String? = nil
    var playlistId: String? = nil

    @Environment(\.colorScheme) private var scheme
    @Environment(\.layoutMetrics) private var layout
    @ObservedObject private var player = MusicPlayerEngine.shared
    @ObservedObject private var store = MusicStore.shared
    @State private var loadedTracks: [MusicTrack] = []
    @State private var loadingRemote = false
    @State private var toast: String?

    private var pad: CGFloat { layout.pagePadding }
    private var displayTracks: [MusicTrack] { loadedTracks.isEmpty ? tracks : loadedTracks }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Button {
                        if let first = displayTracks.first {
                            player.play(track: first, in: displayTracks, openFull: false)
                        }
                    } label: {
                        Label("全部播放（\(displayTracks.count) 首）", systemImage: "play.fill")
                            .font(.system(size: 14.5, weight: .bold))
                            .foregroundStyle(scheme == .dark ? .black : .white)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(Capsule().fill(YMTheme.fg(scheme)))
                    }
                    .buttonStyle(.plain)
                    .disabled(displayTracks.isEmpty)

                    if canClone {
                        Button {
                            let res = store.cloneChartAsPlaylist(name: title, tracks: displayTracks)
                            toast = "已克隆到曲库：导入 \(res.added) 首\(res.skipped > 0 ? "，跳过 \(res.skipped) 首重复" : "")"
                        } label: {
                            Label("克隆歌单", systemImage: "doc.on.doc")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(YMTheme.fg(scheme))
                                .padding(.horizontal, 16).frame(height: 44)
                                .background(Capsule().fill(YMTheme.fill(scheme)))
                        }
                        .buttonStyle(.plain)
                        .disabled(displayTracks.isEmpty)
                    }
                }
                .padding(.horizontal, pad)
                .padding(.top, 6)

                Text("\(sourceLabel) · \(subtitle)")
                    .font(.system(size: 12))
                    .foregroundStyle(YMTheme.secondary(scheme))
                    .padding(.horizontal, pad)

                if loadingRemote && displayTracks.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView().tint(YMTheme.accent(scheme))
                        Text("正在直连拉取歌单曲目…")
                            .font(.system(size: 13.5))
                            .foregroundStyle(YMTheme.secondary(scheme))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                } else if displayTracks.isEmpty {
                    Text("该歌单暂未拉取到可播放曲目，可下拉刷新重试")
                        .font(.system(size: 13.5))
                        .foregroundStyle(YMTheme.secondary(scheme))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                } else {
                    LazyVStack(spacing: 4) {
                        ForEach(Array(displayTracks.enumerated()), id: \.element.id) { idx, t in
                            MusicTrackRow(rank: idx + 1, track: t, list: displayTracks)
                        }
                    }
                    .padding(.horizontal, pad)
                }
            }
            .padding(.bottom, player.shouldShowGlobalMiniBar ? 96 : 36)
        }
        .scrollIndicators(.hidden)
        .background(YMTheme.base(scheme).ignoresSafeArea())
        .dsNavigation(title)
        .dsToast($toast, icon: "checkmark.circle.fill", bottom: player.shouldShowGlobalMiniBar ? 78 : 18)
        .task {
            await loadRemoteIfNeeded(force: false)
        }
        .refreshable {
            await loadRemoteIfNeeded(force: true)
        }
    }

    private func loadRemoteIfNeeded(force: Bool) async {
        guard let rid = remotePlaylistId, !rid.isEmpty, (remoteSource != nil || remotePluginId != nil) else { return }
        if !force && !displayTracks.isEmpty { return }
        loadingRemote = true
        defer { loadingRemote = false }
        let src = remoteSource ?? .plugin
        let fetched = await MusicProviderHub.shared.fetchRemotePlaylistTracks(
            source: src,
            remoteId: rid,
            cookie: nil,
            pluginId: remotePluginId
        )
        if !fetched.isEmpty {
            loadedTracks = fetched
            if let pid = playlistId, pid.hasPrefix("cloud:") {
                store.updateCloudPlaylistTracks(playlistId: pid, tracks: fetched)
            }
        }
    }
}

// MARK: - 5. Dedicated Daily Recommendations Detail View (每日推荐详情页)

struct MusicDailyRecView: View {
    let initialTracks: [MusicTrack]
    @Environment(\.colorScheme) private var scheme
    @Environment(\.layoutMetrics) private var layout
    @ObservedObject private var player = MusicPlayerEngine.shared
    @ObservedObject private var store = MusicStore.shared
    @State private var tracks: [MusicTrack] = []
    @State private var subtitleText: String = "正在拉取今日专属推荐…"
    @State private var isPersonalized: Bool = false
    @State private var loading = false
    @State private var toast: String?

    private var pad: CGFloat { layout.pagePadding }

    var body: some View {
        let now = Date()
        let cal = Calendar.current
        let dayNum = String(format: "%02d", cal.component(.day, from: now))
        let monthNum = cal.component(.month, from: now)
        let wkNames = ["", "周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let wk = wkNames[cal.component(.weekday, from: now)]

        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Editorial Daily Banner
                HStack(spacing: 14) {
                    VStack(spacing: 2) {
                        Text("\(monthNum)月")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(YMTheme.accent(scheme))
                        Text(dayNum)
                            .font(.system(size: 36, weight: .black, design: .rounded))
                            .foregroundStyle(YMTheme.fg(scheme))
                        Text(wk)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(YMTheme.secondary(scheme))
                    }
                    .frame(width: 72, height: 84)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(YMTheme.fill(scheme)))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(YMTheme.accent(scheme).opacity(0.35), lineWidth: 1))

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text("每日推荐")
                                .font(.system(size: 22, weight: .heavy))
                                .foregroundStyle(YMTheme.fg(scheme))
                            if isPersonalized {
                                Text("私人日推")
                                    .font(.system(size: 10.5, weight: .black))
                                    .foregroundStyle(scheme == .dark ? .black : .white)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(Capsule().fill(YMTheme.accent(scheme)))
                            }
                        }
                        Text(subtitleText)
                            .font(.system(size: 13))
                            .foregroundStyle(YMTheme.secondary(scheme))
                        Text("点任意单曲可听，右侧 ··· 可看歌手与专辑")
                            .font(.system(size: 11.5))
                            .foregroundStyle(YMTheme.secondary(scheme).opacity(0.75))
                    }
                    Spacer(minLength: 0)
                }
                .padding(16)
                .ymCard(radius: 20)
                .padding(.horizontal, pad)
                .padding(.top, 6)

                // Action Pills
                HStack(spacing: 10) {
                    Button {
                        if let first = tracks.first {
                            player.play(track: first, in: tracks, openFull: false)
                        }
                    } label: {
                        Label("全部播放", systemImage: "play.fill")
                            .font(.system(size: 14.5, weight: .bold))
                            .foregroundStyle(scheme == .dark ? .black : .white)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(Capsule().fill(YMTheme.fg(scheme)))
                    }
                    .buttonStyle(.plain)
                    .disabled(tracks.isEmpty)

                    Button {
                        withAnimation(DS.select) { tracks.shuffle() }
                        toast = "已重排今日推荐顺序"
                    } label: {
                        Label("换一批", systemImage: "shuffle")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(YMTheme.fg(scheme))
                            .padding(.horizontal, 14).frame(height: 44)
                            .background(Capsule().fill(YMTheme.fill(scheme)))
                    }
                    .buttonStyle(.plain)
                    .disabled(tracks.isEmpty)

                    Button {
                        let name = "每日推荐 \(monthNum)/\(dayNum)"
                        let res = store.cloneChartAsPlaylist(name: name, tracks: tracks)
                        toast = "已存为歌单：导入 \(res.added) 首"
                    } label: {
                        Image(systemName: "plus.rectangle.on.folder")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(YMTheme.fg(scheme))
                            .frame(width: 44, height: 44)
                            .background(Circle().fill(YMTheme.fill(scheme)))
                    }
                    .buttonStyle(.plain)
                    .disabled(tracks.isEmpty)
                    .accessibilityLabel("存为本地歌单")
                }
                .padding(.horizontal, pad)

                if loading && tracks.isEmpty {
                    HStack {
                        Spacer()
                        ProgressView().tint(YMTheme.accent(scheme))
                        Spacer()
                    }
                    .padding(.vertical, 48)
                } else if tracks.isEmpty {
                    Text("暂未拉取到推荐曲目，请检查网络连接后重试")
                        .font(.system(size: 13.5))
                        .foregroundStyle(YMTheme.secondary(scheme))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 44)
                } else {
                    LazyVStack(spacing: 4) {
                        ForEach(Array(tracks.enumerated()), id: \.element.id) { idx, t in
                            MusicTrackRow(rank: idx + 1, track: t, list: tracks)
                        }
                    }
                    .padding(.horizontal, pad)
                }
            }
            .padding(.bottom, player.shouldShowGlobalMiniBar ? 96 : 36)
        }
        .scrollIndicators(.hidden)
        .background(YMTheme.base(scheme).ignoresSafeArea())
        .dsNavigation("每日推荐")
        .dsToast($toast, icon: "checkmark.circle.fill", bottom: player.shouldShowGlobalMiniBar ? 78 : 18)
        .task {
            if tracks.isEmpty && !initialTracks.isEmpty {
                tracks = initialTracks
            }
            loading = true
            var cookies: [MusicSourceKind: String] = [:]
            for p in store.sourcePrefs { if let c = p.customCookie { cookies[p.kind] = c } }
            let res = await MusicProviderHub.shared.fetchDailyRecommendations(
                cookies: cookies,
                enabledSources: store.enabledOnlineSources,
                forceRefresh: false
            )
            if !res.tracks.isEmpty {
                tracks = res.tracks
                isPersonalized = res.isPersonalized
                subtitleText = res.subtitle
            } else if !tracks.isEmpty {
                subtitleText = "多源今日混排精选 · 共 \(tracks.count) 首"
            }
            loading = false
        }
    }
}

