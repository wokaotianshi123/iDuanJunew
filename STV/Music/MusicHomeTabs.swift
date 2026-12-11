import SwiftUI

extension MusicHomeView {
    // MARK: - 2. 排行 (ChartsView)

    var chartsScroll: some View {
        let plugins = catalogSources
        var platforms: [(id: String?, label: String)] = plugins.map { ($0.id, $0.name) }
        if plugins.count > 1 {
            platforms.append((nil, "全源聚合"))
        }
        let shownCharts = visibleCharts.filter { chartPluginID == nil || $0.pluginId == chartPluginID }
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !platforms.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(platforms, id: \.label) { item in
                                let on = chartPluginID == item.id
                                Button {
                                    chartPluginID = item.id
                                } label: {
                                    Text(item.label)
                                        .font(.system(size: 13, weight: on ? .bold : .medium))
                                        .foregroundStyle(on ? (scheme == .dark ? .black : .white) : YMTheme.secondary(scheme))
                                        .padding(.horizontal, 13)
                                        .frame(height: 30)
                                        .background(Capsule().fill(on ? YMTheme.fg(scheme) : YMTheme.fill(scheme)))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                if plugins.isEmpty {
                    let activeLX = lxStore.sources.filter(\.enabled)
                    VStack(spacing: 12) {
                        Text(activeLX.isEmpty ? "暂未安装音乐插件" : "洛雪音源不含榜单，请搭配音乐插件")
                            .font(.system(size: 15, weight: .semibold))
                        Text(
                            activeLX.isEmpty
                                ? "App 不内置第三方音乐榜单，请在「插件管理」导入外部音乐插件后查看"
                                : "已启用「\(activeLX.map(\.name).joined(separator: "、"))」，但它仅负责音频直链解析。请在「插件管理」导入任意音乐目录插件以查看排行榜并联动播放。"
                        )
                            .font(.system(size: 12.5))
                            .foregroundStyle(YMTheme.secondary(scheme))
                            .multilineTextAlignment(.center)
                        Button("前往安装插件") { Router.push(.plugins) }
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(scheme == .dark ? .black : .white)
                            .padding(.horizontal, 18)
                            .frame(height: 36)
                            .background(Capsule().fill(YMTheme.fg(scheme)))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 60)
                } else if loadingCharts && shownCharts.isEmpty {
                    VStack(spacing: 12) {
                        ProgressView().tint(YMTheme.accent(scheme))
                        Text("正在客户端直连拉取实时榜单…")
                            .font(.system(size: 13))
                            .foregroundStyle(YMTheme.secondary(scheme))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 60)
                } else if shownCharts.isEmpty {
                    VStack(spacing: 12) {
                        Text("暂时未能拉取榜单")
                            .font(.system(size: 15, weight: .semibold))
                        Button("重新加载") { Task { await reloadCharts(force: true) } }
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(scheme == .dark ? .black : .white)
                            .padding(.horizontal, 18)
                            .frame(height: 36)
                            .background(Capsule().fill(YMTheme.fg(scheme)))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 60)
                } else {
                    LazyVStack(spacing: 14) {
                        ForEach(shownCharts) { chart in
                            chartCard(chart)
                        }
                    }
                }
            }
            .padding(.horizontal, pad)
            .padding(.top, 8)
            .padding(.bottom, player.hasActiveSession ? 176 : 112)
        }
        .refreshable { await reloadCharts(force: true) }
    }

    func chartCard(_ chart: MusicChart) -> some View {
        Button {
            Router.push(.musicChart(chart))
        } label: {
            HStack(alignment: .center, spacing: 14) {
                YMChartCollage(urls: chart.coverURLs)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(chart.name)
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(YMTheme.fg(scheme))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(chart.displaySourceLabel)
                            .font(.system(size: 11))
                            .foregroundStyle(YMTheme.secondary(scheme))
                    }
                    ForEach(Array(chart.previewTracks.prefix(3).enumerated()), id: \.offset) { idx, t in
                        HStack(spacing: 7) {
                            YMRankBadge(rank: idx + 1)
                            Text("\(t.title) — \(t.artist)")
                                .font(.system(size: 13))
                                .foregroundStyle(YMTheme.fg(scheme).opacity(0.80))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Text(chart.updatedLabel)
                        .font(.system(size: 11))
                        .foregroundStyle(YMTheme.secondary(scheme))
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .ymCard(radius: 18)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 3. 典藏 (Yimeng Faithful Vertical-Drag 3D Animated Card Deck)

    var archiveItems: [MusicTrack] {
        var combined = store.favorites + store.recents + store.nasTracks + (charts.first?.tracks ?? [])
        var seen = Set<String>()
        combined = combined.filter { seen.insert($0.album.isEmpty ? $0.id : $0.album).inserted }
        return Array(combined.prefix(16))
    }

    var archiveStage: some View {
        let items = archiveItems
        let n = items.count
        let f = n == 0 ? 0.0 : max(0.0, min(Double(n - 1), archiveFocus - Double(archiveDrag / 200.0)))
        let ci = n == 0 ? 0 : Int(f.rounded()).clamped(to: 0...(n - 1))
        let current = n > 0 ? items[ci] : nil

        return VStack(spacing: 0) {
            if items.isEmpty {
                Spacer()
                Text("收藏歌曲或加载榜单后，上下滑动翻阅 3D 典藏唱片架")
                    .font(.system(size: 14))
                    .foregroundStyle(YMTheme.secondary(scheme))
                    .padding(.horizontal, pad)
                Spacer()
            } else if let current {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("典藏唱片架")
                            .font(.system(size: 20, weight: .black))
                            .foregroundStyle(YMTheme.fg(scheme))
                        Text("上下滑动翻阅 · \(ci + 1) / \(n)")
                            .font(.system(size: 12))
                            .foregroundStyle(YMTheme.secondary(scheme))
                    }
                    Spacer()
                    Button {
                        let next = ci + 1 < n ? Double(ci + 1) : 0
                        if reduceMotion {
                            var tx = Transaction()
                            tx.animation = nil
                            withTransaction(tx) {
                                archiveFocus = next
                                archiveLastIdx = Int(next)
                            }
                        } else {
                            withAnimation(.interpolatingSpring(stiffness: 200, damping: 26)) {
                                archiveFocus = next
                                archiveLastIdx = Int(next)
                            }
                        }
                        DS.tick()
                    } label: {
                        Label("下一张", systemImage: "arrow.up.arrow.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(YMTheme.fg(scheme))
                            .padding(.horizontal, 12).frame(height: 30)
                            .background(Capsule().fill(YMTheme.fill(scheme)))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, pad)
                .padding(.top, 8)

                ZStack {
                    let lo = max(0, ci - 2)
                    let hi = min(n, ci + 6)
                    ForEach(Array(lo..<hi).reversed(), id: \.self) { idx in
                        let item = items[idx]
                        let rel = Double(idx) - f
                        let isFocus = abs(rel) < 0.5
                        let lift = max(0.0, 1.0 - abs(rel))
                        YMCoverImage(url: item.coverURL, corner: 20)
                            .frame(width: layout.useRail ? 276 : 244, height: layout.useRail ? 276 : 244)
                            .overlay(
                                RoundedRectangle(cornerRadius: 20, style: .continuous)
                                    .stroke(Color.white.opacity(isFocus ? 0.24 : 0.08), lineWidth: 1)
                            )
                            .shadow(color: YMTheme.accent(scheme).opacity(0.28 * lift), radius: 26 * lift)
                            .shadow(color: .black.opacity(0.40), radius: 20, y: 14)
                            .rotation3DEffect(
                                .degrees(reduceMotion ? 0 : (rel > 0 ? -36 : min(12, -rel * 10))),
                                axis: (x: 1, y: 0, z: 0),
                                anchor: .top,
                                perspective: 0.62
                            )
                            .scaleEffect(reduceMotion ? 1.0 : (1.0 - min(0.30, abs(rel) * 0.08) + 0.04 * lift))
                            .offset(y: reduceMotion ? 0 : (rel > 0 ? -CGFloat(rel) * 34 + 28 : -CGFloat(rel) * 240 + 28))
                            .opacity(reduceMotion ? (isFocus ? 1 : 0) : (rel < -1.1 ? 0 : (rel > 4.2 ? 0 : 1)))
                            .animation(reduceMotion ? .easeOut(duration: 0.15) : nil, value: ci)
                            .zIndex(isFocus ? 100 : -abs(rel))
                            .id(item.id)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: layout.useRail ? 360 : 326)
                .contentShape(Rectangle())
                .onTapGesture {
                    player.play(track: current, in: items, openFull: false)
                }
                .highPriorityGesture(
                    DragGesture(minimumDistance: 6)
                        .onChanged { v in
                            archiveDrag = -v.translation.height
                            let liveF = max(0.0, min(Double(n - 1), archiveFocus - Double(archiveDrag / 200.0)))
                            let liveIdx = Int(liveF.rounded())
                            if liveIdx != archiveLastIdx {
                                archiveLastIdx = liveIdx
                                DS.tick()
                            }
                        }
                        .onEnded { v in
                            let predicted = (archiveFocus - Double(-v.predictedEndTranslation.height / 200.0)).rounded()
                            let clamped = max(0.0, min(Double(n - 1), predicted))
                            archiveFocus = f
                            archiveDrag = 0
                            if reduceMotion {
                                var tx = Transaction()
                                tx.animation = nil
                                withTransaction(tx) { archiveFocus = clamped }
                            } else {
                                withAnimation(.interpolatingSpring(stiffness: 200, damping: 26)) {
                                    archiveFocus = clamped
                                }
                            }
                            archiveLastIdx = Int(clamped)
                        }
                )

                VStack(spacing: 6) {
                    Text(current.title)
                        .font(.system(size: 21, weight: .black))
                        .foregroundStyle(YMTheme.fg(scheme))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .animation(DS.motion(.easeOut(duration: 0.18), reduce: reduceMotion), value: current.id)
                    HStack(spacing: 8) {
                        Button {
                            Router.push(.musicArtist(MusicArtistRef(
                                name: current.primaryArtistName,
                                artistId: current.artistId,
                                source: current.source,
                                coverURL: current.coverURL
                            )))
                        } label: {
                            Text(current.primaryArtistName)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(YMTheme.accent(scheme))
                        }
                        .buttonStyle(.plain)
                        if !current.album.isEmpty {
                            Text("·").foregroundStyle(YMTheme.secondary(scheme))
                            Button {
                                Router.push(.musicAlbum(MusicAlbumRef(
                                    name: current.album,
                                    albumId: current.albumId,
                                    artist: current.primaryArtistName,
                                    artistId: current.artistId,
                                    source: current.source,
                                    coverURL: current.coverURL
                                )))
                            } label: {
                                Text(current.album)
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(YMTheme.secondary(scheme))
                                    .lineLimit(1)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, pad)

                HStack(spacing: 12) {
                    Button {
                        player.play(track: current, in: items, openFull: true)
                    } label: {
                        Label("播放", systemImage: "play.fill")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(scheme == .dark ? .black : .white)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(Capsule().fill(YMTheme.fg(scheme)))
                    }
                    .buttonStyle(.plain)

                    Button {
                        if !current.album.isEmpty {
                            Router.push(.musicAlbum(MusicAlbumRef(
                                name: current.album,
                                albumId: current.albumId,
                                artist: current.primaryArtistName,
                                artistId: current.artistId,
                                source: current.source,
                                coverURL: current.coverURL
                            )))
                        } else {
                            Router.push(.musicArtist(MusicArtistRef(
                                name: current.primaryArtistName,
                                artistId: current.artistId,
                                source: current.source,
                                coverURL: current.coverURL
                            )))
                        }
                    } label: {
                        Text(current.album.isEmpty ? "歌手" : "专辑")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(YMTheme.fg(scheme))
                            .frame(width: 96, height: 46)
                            .background(Capsule().fill(YMTheme.fill(scheme)))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, pad + 8)
                .padding(.top, 14)

                Spacer(minLength: player.shouldShowGlobalMiniBar ? 84 : 24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 4. 曲库 (Local Favorites, Playlists, NAS & Offline Cache)

    var libraryScroll: some View {
        let totalPlaylists = store.cloudPlaylists.count + store.playlists.count
        let segs = ["收藏", totalPlaylists > 0 ? "歌单 (\(totalPlaylists))" : "歌单", "个人 NAS", "最近"]
        let cloudLiked = store.cloudPlaylists.first(where: { $0.playCountText == "红心" || $0.name.contains("我喜欢") })
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    ForEach(segs.indices, id: \.self) { i in
                        let on = librarySegment == i
                        Button { librarySegment = i } label: {
                            Text(segs[i])
                                .font(.system(size: 13, weight: on ? .bold : .medium))
                                .foregroundStyle(on ? (scheme == .dark ? .black : .white) : YMTheme.secondary(scheme))
                                .padding(.horizontal, 13)
                                .frame(height: 30)
                                .background(Capsule().fill(on ? YMTheme.fg(scheme) : YMTheme.fill(scheme)))
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                    if librarySegment == 1 {
                        if store.hasAnyLoggedInSource {
                            Button {
                                Task {
                                    let count = await store.syncCloudPlaylists()
                                    showToast(count > 0 ? "已同步 \(count) 个云端歌单" : "未拉取到云端歌单，请检查登录状态")
                                }
                            } label: {
                                if store.syncingCloudPlaylists {
                                    ProgressView().scaleEffect(0.75).frame(width: 30, height: 30)
                                } else {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(YMTheme.accent(scheme))
                                        .frame(width: 30, height: 30)
                                        .background(Circle().fill(YMTheme.fill(scheme)))
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("同步账号云端歌单")
                        }
                        Button { showNewPlaylistAlert = true } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 14, weight: .bold))
                                .frame(width: 30, height: 30)
                                .background(Circle().fill(YMTheme.fill(scheme)))
                        }
                        .buttonStyle(.plain)
                    }
                    Button { Router.push(.musicSettings) } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(YMTheme.secondary(scheme))
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(YMTheme.fill(scheme)))
                    }
                    .buttonStyle(.plain)
                }

                if librarySegment == 0 {
                    if let liked = cloudLiked {
                        Button { Router.push(.musicPlaylist(liked)) } label: {
                            HStack(spacing: 12) {
                                YMCoverImage(url: liked.displayCoverURL, corner: 12)
                                    .frame(width: 52, height: 52)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(liked.name)
                                            .font(.system(size: 15, weight: .bold))
                                            .foregroundStyle(YMTheme.fg(scheme))
                                            .lineLimit(1)
                                        Text("云端红心")
                                            .font(.system(size: 9.5, weight: .black))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1.5)
                                            .background(Capsule().fill(YMTheme.heart))
                                    }
                                    Text(liked.subtitle)
                                        .font(.system(size: 12))
                                        .foregroundStyle(YMTheme.secondary(scheme))
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.system(size: 12)).foregroundStyle(YMTheme.secondary(scheme))
                            }
                            .padding(12)
                            .ymCard(radius: 16)
                        }
                        .buttonStyle(.plain)
                    }
                    if store.favorites.isEmpty {
                        if cloudLiked == nil {
                            emptyHint("还没有收藏歌曲，在播放页点小红心或排行榜收藏")
                        } else {
                            Text("本机收藏为空，在播放页点红心可离线收藏到本机")
                                .font(.system(size: 12.5))
                                .foregroundStyle(YMTheme.secondary(scheme))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 20)
                        }
                    } else {
                        LazyVStack(spacing: 4) {
                            ForEach(store.favorites) { t in
                                MusicTrackRow(track: t, isCurrent: player.currentTrack?.id == t.id) {
                                    player.play(track: t, in: store.favorites)
                                }
                            }
                        }
                    }
                } else if librarySegment == 1 {
                    // 1) Synced Account Cloud Playlists
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("账号云端歌单（\(store.cloudPlaylists.count)）")
                                .font(.system(size: 14.5, weight: .bold))
                                .foregroundStyle(YMTheme.fg(scheme))
                            Spacer()
                            if store.hasAnyLoggedInSource {
                                Button {
                                    Task {
                                        let count = await store.syncCloudPlaylists()
                                        showToast(count > 0 ? "已同步 \(count) 个云端歌单" : "暂未获取到云端歌单")
                                    }
                                } label: {
                                    Text(store.syncingCloudPlaylists ? "同步中…" : "立即同步")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(YMTheme.accent(scheme))
                                }
                                .buttonStyle(.plain)
                            } else {
                                Button("登录同步 ›") { Router.push(.musicSettings) }
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(YMTheme.accent(scheme))
                                    .buttonStyle(.plain)
                            }
                        }
                        if store.cloudPlaylists.isEmpty {
                            Text(store.hasAnyLoggedInSource
                                ? (store.syncingCloudPlaylists ? "正在直连同步你的云端歌单…" : "点右上角「立即同步」拉取已登录账号的云端歌单")
                                : "在已安装的音乐插件中登录账号后自动同步云端歌单")
                                .font(.system(size: 12.5))
                                .foregroundStyle(YMTheme.secondary(scheme))
                                .padding(.vertical, 8)
                        } else {
                            ForEach(store.cloudPlaylists) { pl in
                                Button { Router.push(.musicPlaylist(pl)) } label: {
                                    HStack(spacing: 12) {
                                        YMCoverImage(url: pl.displayCoverURL, corner: 12)
                                            .frame(width: 56, height: 56)
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 6) {
                                                Text(pl.name)
                                                    .font(.system(size: 15, weight: .semibold))
                                                    .foregroundStyle(YMTheme.fg(scheme))
                                                    .lineLimit(1)
                                                if pl.playCountText == "红心" {
                                                    Image(systemName: "heart.fill")
                                                        .font(.system(size: 10))
                                                        .foregroundStyle(YMTheme.heart)
                                                }
                                            }
                                            Text(pl.subtitle)
                                                .font(.system(size: 12))
                                                .foregroundStyle(YMTheme.secondary(scheme))
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        if let src = pl.source {
                                            Text(src.label)
                                                .font(.system(size: 10, weight: .bold))
                                                .foregroundStyle(YMTheme.accent(scheme))
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 3)
                                                .background(Capsule().fill(YMTheme.fill(scheme)))
                                        }
                                        Image(systemName: "chevron.right").font(.system(size: 12)).foregroundStyle(YMTheme.secondary(scheme))
                                    }
                                    .padding(12)
                                    .ymCard(radius: 16)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    // 2) Local Playlists
                    VStack(alignment: .leading, spacing: 10) {
                        Text("本机歌单（\(store.playlists.count)）")
                            .font(.system(size: 14.5, weight: .bold))
                            .foregroundStyle(YMTheme.fg(scheme))
                        if store.playlists.isEmpty {
                            Text("暂无本机歌单，点右上角 + 新建，或在歌单/榜单页一键「克隆歌单」")
                                .font(.system(size: 12.5))
                                .foregroundStyle(YMTheme.secondary(scheme))
                                .padding(.vertical, 8)
                        } else {
                            ForEach(store.playlists) { pl in
                                Button { Router.push(.musicPlaylist(pl)) } label: {
                                    HStack(spacing: 12) {
                                        YMCoverImage(url: pl.displayCoverURL, corner: 12)
                                            .frame(width: 56, height: 56)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(pl.name).font(.system(size: 15.5, weight: .semibold)).foregroundStyle(YMTheme.fg(scheme))
                                            Text("\(pl.tracks.count) 首 · 本机存储").font(.system(size: 12)).foregroundStyle(YMTheme.secondary(scheme))
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right").font(.system(size: 12)).foregroundStyle(YMTheme.secondary(scheme))
                                    }
                                    .padding(12)
                                    .ymCard(radius: 16)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                } else if librarySegment == 2 {
                    if store.nasTracks.isEmpty {
                        VStack(spacing: 10) {
                            emptyHint("尚未直连个人 NAS 曲库（支持 Navidrome / Emby / 飞牛音乐，无需部署 Go Core）")
                            Button("添加个人 NAS 直连") { showAddNASSheet = true }
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(scheme == .dark ? .black : .white)
                                .padding(.horizontal, 18)
                                .frame(height: 36)
                                .background(Capsule().fill(YMTheme.fg(scheme)))
                        }
                    } else {
                        LazyVStack(spacing: 4) {
                            ForEach(store.nasTracks) { t in
                                MusicTrackRow(track: t, isCurrent: player.currentTrack?.id == t.id) {
                                    player.play(track: t, in: store.nasTracks)
                                }
                            }
                        }
                    }
                } else {
                    if store.recents.isEmpty {
                        emptyHint("还没有听歌记录")
                    } else {
                        LazyVStack(spacing: 4) {
                            ForEach(store.recents) { t in
                                MusicTrackRow(track: t, isCurrent: player.currentTrack?.id == t.id) {
                                    player.play(track: t, in: store.recents)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, pad)
            .padding(.top, 8)
            .padding(.bottom, player.hasActiveSession ? 176 : 112)
        }
        .refreshable {
            if store.hasAnyLoggedInSource {
                _ = await store.syncCloudPlaylists()
            }
        }
    }

    // MARK: - 5. 音源 (Serverless Sources, NAS Direct, Resume Policy & LRU Cache)

    var sourcesScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Online sources & priority order
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("本机直连音源与容错顺位")
                            .font(.system(size: 15, weight: .bold))
                        Spacer()
                        Text("零服务端 · 点序号置顶")
                            .font(.system(size: 11.5))
                            .foregroundStyle(YMTheme.secondary(scheme))
                    }
                    ForEach(Array(store.sourcePrefs.enumerated()), id: \.element.id) { idx, pref in
                        HStack(spacing: 10) {
                            Button { store.promoteSource(pref.id) } label: {
                                Text("\(idx + 1)")
                                    .font(.system(size: 11, weight: .heavy, design: .rounded))
                                    .foregroundStyle(idx == 0 ? .black : YMTheme.fg(scheme))
                                    .frame(width: 22, height: 22)
                                    .background(Circle().fill(idx == 0 ? YMTheme.lime : YMTheme.fill(scheme)))
                            }
                            .buttonStyle(.plain)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(pref.kind.fullName).font(.system(size: 14, weight: .semibold))
                                Text(pref.customCookie != nil ? "已配置本机 Cookie" : "客户端公开接口直解")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(YMTheme.secondary(scheme))
                            }
                            Spacer()
                            if pref.kind == .netease {
                                Button("Cookie") {
                                    cookieDraft = pref.customCookie ?? ""
                                    editingCookieSource = pref
                                }
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(YMTheme.accent(scheme))
                                .padding(.horizontal, 8)
                                .frame(height: 24)
                                .overlay(Capsule().stroke(YMTheme.accent(scheme).opacity(0.6), lineWidth: 1))
                                .buttonStyle(.plain)
                            }
                            Toggle("", isOn: Binding(
                                get: { pref.enabled },
                                set: { _ in store.toggleSource(pref.id) }
                            ))
                            .labelsHidden()
                            .toggleStyle(YMToggleStyle())
                        }
                        if idx < store.sourcePrefs.count - 1 {
                            Divider().overlay(YMTheme.divider(scheme))
                        }
                    }
                }
                .padding(14)
                .ymCard(radius: 20)

                // Public lyrics & auto-fallback toggles
                VStack(alignment: .leading, spacing: 12) {
                    Text("歌词补全与容错")
                        .font(.system(size: 15, weight: .bold))
                    Toggle("版权受限自动跨源容错换源", isOn: $store.settings.autoFallback)
                        .font(.system(size: 14))
                        .toggleStyle(YMToggleStyle())
                    Toggle("LRCLIB 公网同步歌词兜底", isOn: $store.settings.lrclibEnabled)
                        .font(.system(size: 14))
                        .toggleStyle(YMToggleStyle())
                }
                .padding(14)
                .ymCard(radius: 20)

                // Video / Audiobook Interruption Smart Resume Policy
                VStack(alignment: .leading, spacing: 10) {
                    Text("看视频 / 听书中断后恢复音乐")
                        .font(.system(size: 15, weight: .bold))
                    HStack(spacing: 8) {
                        ForEach(MusicResumePolicy.allCases) { p in
                            let on = arbiter.resumePolicy == p
                            Button { arbiter.resumePolicy = p } label: {
                                Text(p.label)
                                    .font(.system(size: 12.5, weight: on ? .bold : .medium))
                                    .foregroundStyle(on ? (scheme == .dark ? .black : .white) : YMTheme.secondary(scheme))
                                    .frame(maxWidth: .infinity, minHeight: 32)
                                    .background(Capsule().fill(on ? YMTheme.fg(scheme) : YMTheme.fill(scheme)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    Text(arbiter.resumePolicy.detail + "（拔出耳机永远不自动恢复）")
                        .font(.system(size: 11.5))
                        .foregroundStyle(YMTheme.secondary(scheme))
                }
                .padding(14)
                .ymCard(radius: 20)

                // Direct Personal NAS (Navidrome / Emby / 飞牛音乐)
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("个人 NAS 纯前端直连（无需 Core）")
                            .font(.system(size: 15, weight: .bold))
                        Spacer()
                        Button("+ 添加") { showAddNASSheet = true }
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundStyle(YMTheme.accent(scheme))
                    }
                    if store.nasConfigs.isEmpty {
                        Text("支持 Navidrome (Subsonic)、Emby / Jellyfin、飞牛音乐 (fnOS)，直连家庭曲库无损原流。")
                            .font(.system(size: 12))
                            .foregroundStyle(YMTheme.secondary(scheme))
                    } else {
                        ForEach(store.nasConfigs) { cfg in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(cfg.name) · \(cfg.kind.label)").font(.system(size: 14, weight: .semibold))
                                    Text(cfg.serverURL).font(.system(size: 11.5)).foregroundStyle(YMTheme.secondary(scheme)).lineLimit(1)
                                }
                                Spacer()
                                Button("同步") {
                                    Task {
                                        let tracks = await MusicProviderHub.shared.fetchNASTracks(config: cfg)
                                        store.setNASTracks(tracks, for: cfg.id)
                                        showToast(tracks.isEmpty ? "未能连接 \(cfg.name)，请检查地址与账号" : "已加载 \(tracks.count) 首 NAS 曲目")
                                    }
                                }
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(YMTheme.accent(scheme))
                                Button(role: .destructive) { store.removeNAS(id: cfg.id) } label: {
                                    Image(systemName: "trash").font(.system(size: 13))
                                }
                                .padding(.leading, 8)
                            }
                        }
                    }
                }
                .padding(14)
                .ymCard(radius: 20)

                // Local LRU Cache & .idjbackup note
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("本机离线缓存与备份")
                            .font(.system(size: 15, weight: .bold))
                        Spacer()
                        Button("清空缓存") {
                            store.clearCache()
                            showToast("已清空本机音频缓存")
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(YMTheme.secondary(scheme))
                    }
                    let mb = Double(store.cacheBytes) / 1_048_576.0
                    Text(String(format: "已缓存 %.1f MB（%d 首）· 歌单/收藏/NAS 配置自动随 .idjbackup 与 WebDAV 同步", mb, store.cachedCount))
                        .font(.system(size: 12))
                        .foregroundStyle(YMTheme.secondary(scheme))
                }
                .padding(14)
                .ymCard(radius: 20)
            }
            .padding(.horizontal, pad)
            .padding(.top, 8)
            .padding(.bottom, player.hasActiveSession ? 176 : 112)
        }
    }

    func emptyHint(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13.5))
            .foregroundStyle(YMTheme.secondary(scheme))
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 48)
    }

    func reloadCharts(force: Bool) async {
        syncChartPlatformWithEnabledSources()
        let plugins = catalogSources
        if plugins.isEmpty {
            charts = []
            dailyTracks = []
            dailyIsPersonalized = false
            recommendedPlaylists = []
            recPlaylistsPersonalized = false
            fmTracks = []
            fmIsPersonalized = false
            return
        }
        loadingCharts = true
        defer { loadingCharts = false }
        let targetPID = (chartPluginID != nil && plugins.contains { $0.id == chartPluginID }) ? chartPluginID : (plugins.count == 1 ? plugins.first?.id : nil)
        async let chartsTask = MusicProviderHub.shared.fetchCharts(for: nil, enabledSources: [.plugin], forceRefresh: force, pluginID: targetPID)
        async let dailyTask = MusicProviderHub.shared.fetchDailyRecommendations(cookies: [:], enabledSources: [.plugin], forceRefresh: force)
        async let recPlTask = MusicProviderHub.shared.fetchRecommendedPlaylists(cookies: [:], enabledSources: [.plugin], forceRefresh: force)
        async let fmTask = MusicProviderHub.shared.fetchPersonalFM(cookies: [:], enabledSources: [.plugin])
        let (fetched, dailyRes, recRes, fmRes) = await (chartsTask, dailyTask, recPlTask, fmTask)
        let allowSet = Set(plugins.map(\.id))
        charts = fetched.filter { $0.pluginId.map { allowSet.contains($0) } ?? false }
        dailyTracks = dailyRes.tracks.filter { $0.pluginId.map { allowSet.contains($0) } ?? false }
        dailyIsPersonalized = dailyRes.isPersonalized && !dailyTracks.isEmpty
        recommendedPlaylists = recRes.playlists.filter { $0.pluginId.map { allowSet.contains($0) } ?? false }
        recPlaylistsPersonalized = recRes.isPersonalized && !recommendedPlaylists.isEmpty
        fmTracks = fmRes.tracks.filter { $0.pluginId.map { allowSet.contains($0) } ?? false }
        fmIsPersonalized = fmRes.isPersonalized && !fmTracks.isEmpty
        fmSourceLabel = fmRes.sourceLabel
        if store.hasAnyLoggedInSource && (force || store.cloudPlaylists.isEmpty) {
            _ = await store.syncCloudPlaylists()
        }
    }

    func runSearch() async {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { searchResults = []; return }
        searching = true
        defer { searching = false }
        searchResults = await MusicProviderHub.shared.search(
            query: q,
            enabledSources: store.enabledOnlineSources,
            nasConfigs: store.nasConfigs
        )
    }

    func showToast(_ msg: String) {
        withAnimation(DS.motion(.easeOut(duration: 0.2), reduce: reduceMotion)) { toastText = msg }
        Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            withAnimation(DS.motion(.easeIn(duration: 0.2), reduce: reduceMotion)) {
                if toastText == msg { toastText = nil }
            }
        }
    }
}

private extension Int {
    func clamped(to range: ClosedRange<Int>) -> Int {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}

