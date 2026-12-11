import SwiftUI

// MARK: - Track Row, Track List Sheet, Yueqian Sheet, NAS Config Sheet

struct MusicTrackRow: View {
    let track: MusicTrack
    let isCurrent: Bool
    var rank: Int? = nil
    let onTap: () -> Void
    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var store = MusicStore.shared
    @ObservedObject private var accounts = PluginAccountManager.shared
    @ObservedObject private var player = MusicPlayerEngine.shared

    init(track: MusicTrack, isCurrent: Bool, rank: Int? = nil, onTap: @escaping () -> Void) {
        self.track = track
        self.isCurrent = isCurrent
        self.rank = rank
        self.onTap = onTap
    }

    init(rank: Int?, track: MusicTrack, list: [MusicTrack]) {
        self.track = track
        self.isCurrent = MusicPlayerEngine.shared.currentTrack?.id == track.id
        self.rank = rank
        self.onTap = {
            MusicPlayerEngine.shared.play(track: track, in: list)
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onTap) {
                HStack(spacing: 10) {
                    if let rank {
                        YMRankBadge(rank: rank)
                    }
                    YMCoverImage(url: track.coverURL, corner: 9)
                        .frame(width: 46, height: 46)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(track.title)
                                .font(.system(size: 15, weight: isCurrent ? .bold : .medium))
                                .foregroundStyle(isCurrent ? YMTheme.accent(scheme) : YMTheme.fg(scheme))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            let _ = accounts.profiles
                            let showPreview = (track.source == .itunes)
                                || (track.entitlement == .preview && !store.isTrackLoggedIn(track))
                                || (isCurrent && player.activeEntitlement == .preview)
                            if showPreview {
                                YMPreviewCapsule()
                            }
                        }
                        HStack(spacing: 6) {
                            Text(track.album.isEmpty ? track.artist : "\(track.artist) · \(track.album)")
                                .font(.system(size: 12.5))
                                .foregroundStyle(YMTheme.secondary(scheme))
                                .lineLimit(1)
                            Text(track.sourceDisplayLabel)
                                .font(.system(size: 10.5))
                                .foregroundStyle(YMTheme.secondary(scheme).opacity(0.8))
                        }
                    }
                    Spacer(minLength: 4)
                    Text(track.formattedDuration)
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(YMTheme.secondary(scheme))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                Button {
                    Router.push(.musicArtist(MusicArtistRef(
                        name: track.primaryArtistName,
                        artistId: track.artistId,
                        source: track.source,
                        coverURL: track.coverURL,
                        pluginId: track.pluginId
                    )))
                } label: {
                    Label("查看歌手：\(track.primaryArtistName)", systemImage: "person.wave.2")
                }

                if !track.album.isEmpty {
                    Button {
                        Router.push(.musicAlbum(MusicAlbumRef(
                            name: track.album,
                            albumId: track.albumId,
                            artist: track.primaryArtistName,
                            artistId: track.artistId,
                            source: track.source,
                            coverURL: track.coverURL,
                            pluginId: track.pluginId
                        )))
                    } label: {
                        Label("查看专辑：\(track.album)", systemImage: "opticaldisc")
                    }
                }

                Button {
                    store.toggleFavorite(track)
                } label: {
                    Label(store.isFavorite(track) ? "取消红心" : "加入红心", systemImage: store.isFavorite(track) ? "heart.slash" : "heart")
                }

                Button {
                    onTap()
                    MusicPlayerEngine.shared.showFullPlayer = true
                } label: {
                    Label("打开全屏播放", systemImage: "play.circle")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(YMTheme.secondary(scheme))
                    .frame(width: 30, height: 34)
                    .contentShape(Rectangle())
            }
        }
        .padding(.vertical, 6)
    }
}

struct MusicTrackListSheet: View {
    let title: String
    let subtitle: String
    let sourceLabel: String
    let tracks: [MusicTrack]
    let canClone: Bool
    let onClone: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var player = MusicPlayerEngine.shared

    var body: some View {
        DSSheet(title, subtitle: "\(sourceLabel) · \(subtitle)") {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Button {
                            if let first = tracks.first {
                                player.play(track: first, in: tracks, openFull: true)
                                dismiss()
                            }
                        } label: {
                            Label("播放全部（\(tracks.count)）", systemImage: "play.fill")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(scheme == .dark ? .black : .white)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(Capsule().fill(YMTheme.fg(scheme)))
                        }
                        .buttonStyle(.plain)

                        if canClone, let onClone {
                            Button {
                                onClone()
                            } label: {
                                Text("克隆歌单")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(YMTheme.fg(scheme))
                                    .padding(.horizontal, 16)
                                    .frame(height: 44)
                                    .background(Capsule().fill(YMTheme.fill(scheme)))
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    LazyVStack(spacing: 4) {
                        ForEach(Array(tracks.enumerated()), id: \.element.id) { idx, t in
                            HStack(spacing: 10) {
                                if idx < 3 {
                                    YMRankBadge(rank: idx + 1)
                                } else {
                                    Text("\(idx + 1)")
                                        .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                                        .foregroundStyle(YMTheme.secondary(scheme))
                                        .frame(width: 22)
                                }
                                MusicTrackRow(track: t, isCurrent: player.currentTrack?.id == t.id) {
                                    player.play(track: t, in: tracks, openFull: false)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 30)
            }
        }
    }
}

struct YueqianSheetView: View {
    let track: MusicTrack
    let coverURL: String
    let lyricHook: String
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var player = MusicPlayerEngine.shared

    var body: some View {
        let now = Date()
        let cal = Calendar.current
        let dateStr = String(format: "%02d / %02d", cal.component(.month, from: now), cal.component(.day, from: now))
        ZStack {
            LinearGradient(
                colors: [YMTheme.paper, Color(red: 0.92, green: 0.89, blue: 0.84)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ).ignoresSafeArea()

            VStack(spacing: 20) {
                HStack {
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(YMTheme.paperInk)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(Color.black.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 20)

                VStack(spacing: 16) {
                    YMCoverImage(url: coverURL.isEmpty ? track.coverURL : coverURL, corner: 14)
                        .frame(width: 228, height: 228)
                        .overlay(YMWobblyFrame(seed: track.seed, inset: -6).stroke(YMTheme.paperInk.opacity(0.45), lineWidth: 1.5))

                    Text(dateStr)
                        .font(.system(size: 40, weight: .black, design: .rounded))
                        .foregroundStyle(YMTheme.paperInk)

                    Text("「\(lyricHook)」")
                        .font(.system(size: 18, weight: .semibold, design: .serif))
                        .foregroundStyle(YMTheme.paperInk)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)

                    Text("\(track.title) — \(track.artist)")
                        .font(.system(size: 13))
                        .foregroundStyle(YMTheme.paperInk.opacity(0.62))

                    Button {
                        player.play(track: track, openFull: true)
                        dismiss()
                    } label: {
                        Label("听这首歌", systemImage: "play.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 170, height: 44)
                            .background(Capsule().fill(YMTheme.paperInk))
                    }
                    .buttonStyle(.plain)
                }
                .padding(24)
                .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(Color.white.opacity(0.85)))
                .padding(.horizontal, 24)

                Text("i短剧 × 译梦 · 今日乐签")
                    .font(.system(size: 12))
                    .foregroundStyle(YMTheme.paperInk.opacity(0.5))
                Spacer()
            }
            .padding(.top, 12)
        }
        // Scope light style strictly to this sheet's hosting VC — never propagates `.preferredColorScheme` to RootTabView (eliminates full-screen flash!).
        .stvLocalColorScheme(.light)
    }
}

struct MusicAddNASSheet: View {
    let onSave: (MusicNASConfig) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var kind: MusicSourceKind = .navidrome
    @State private var name = "我的 NAS 曲库"
    @State private var serverURL = "http://192.168.1.2:4533"
    @State private var username = ""
    @State private var password = ""

    var body: some View {
        DSSheet("添加个人 NAS 音乐直连", subtitle: "纯前端直连你的家庭媒体库，无需部署 Go Core") {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 8) {
                        ForEach([MusicSourceKind.navidrome, .fnos, .emby], id: \.self) { k in
                            let on = kind == k
                            Button {
                                kind = k
                                if k == .navidrome { serverURL = "http://192.168.1.2:4533" }
                                else if k == .emby { serverURL = "http://192.168.1.2:8096" }
                                else { serverURL = "http://192.168.1.2:5666" }
                            } label: {
                                Text(k.label)
                                    .font(.system(size: 13, weight: on ? .bold : .medium))
                                    .foregroundStyle(on ? (scheme == .dark ? .black : .white) : YMTheme.secondary(scheme))
                                    .frame(maxWidth: .infinity, minHeight: 34)
                                    .background(Capsule().fill(on ? YMTheme.fg(scheme) : YMTheme.fill(scheme)))
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    field("显示名称", text: $name)
                    field("服务器地址（含端口）", text: $serverURL)
                    field("用户名", text: $username)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("密码").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(YMTheme.secondary(scheme))
                        SecureField("输入密码", text: $password)
                            .padding(12)
                            .background(YMTheme.fill(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    Button {
                        let cfg = MusicNASConfig(
                            id: UUID().uuidString,
                            kind: kind,
                            name: name.isEmpty ? kind.label : name,
                            serverURL: serverURL,
                            username: username,
                            password: password,
                            enabled: true
                        )
                        onSave(cfg)
                        dismiss()
                    } label: {
                        Text("保存并直连")
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(scheme == .dark ? .black : .white)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(Capsule().fill(YMTheme.fg(scheme)))
                    }
                    .disabled(serverURL.trimmingCharacters(in: .whitespaces).isEmpty || username.isEmpty)
                    .padding(.top, 6)
                }
                .padding(20)
            }
        }
    }

    private func field(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(YMTheme.secondary(scheme))
            TextField(label, text: text)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .padding(12)
                .background(YMTheme.fill(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}

/// Equatable ambient backdrop for `MusicHomeView` so 0.25s playback time ticks never re-blur the cover image.
struct MusicHomeAmbientBackdrop: View, Equatable {
    let coverURL: String
    let isDark: Bool

    var body: some View {
        CoverBackdrop(url: coverURL)
            .frame(height: 320)
            .opacity(isDark ? 0.34 : 0.16)
            .mask(
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
            )
    }
}
