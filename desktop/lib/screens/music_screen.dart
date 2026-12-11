import 'package:material_ui/material_ui.dart';
import '../core/app_controller.dart';
import '../core/models.dart';
import '../theme/doodle_kit.dart';
import '../theme/idj_theme.dart';
import '../theme/skeleton_kit.dart';
import '../widgets/add_music_source_dialog.dart';
import '../widgets/desktop_chrome.dart';
import 'detail_actor_screens.dart';
import 'music_now_playing_overlay.dart';

/// Complete 5-Tab Yimeng Serverless Desktop Music Hub (发现 / 排行 / 典藏 / 正在播放 / 音源).
class MusicScreen extends StatefulWidget {
  final AppController ctrl;
  const MusicScreen({super.key, required this.ctrl});

  @override
  State<MusicScreen> createState() => _MusicScreenState();
}

class _MusicScreenState extends State<MusicScreen> {
  final _searchCtrl = TextEditingController();

  int get _subTab => widget.ctrl.musicSubTab;
  set _subTab(int idx) => widget.ctrl.setMusicSubTab(idx);
  String _chartPlatformFilter = 'all';
  bool _showingSearch = false;
  int _lastSearchTrigger = 0;

  // Inline tracklist drawer/view for opened Chart / Playlist / Daily / FM / NAS
  String? _openedCollectionTitle;
  String? _openedCollectionSubtitle;
  String? _openedCollectionCover;
  List<MusicTrack>? _openedCollectionTracks;
  bool _loadingCollection = false;

  @override
  void initState() {
    super.initState();
    _lastSearchTrigger = widget.ctrl.musicSearchTrigger;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.ctrl.ensureMusicHubLoaded();
    });
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  void _openAddSourceModal({int initialTab = 0}) {
    showDialog<bool>(
      context: context,
      builder: (_) => AddMusicSourceDialog(ctrl: widget.ctrl, initialTab: initialTab),
    );
  }

  Future<void> _openPlaylist(MusicPlaylist pl) async {
    if (_subTab == 3) _subTab = 0;
    setState(() {
      _openedCollectionTitle = pl.name;
      _openedCollectionSubtitle = pl.subtitle;
      _openedCollectionCover = pl.cover;
      _openedCollectionTracks = pl.tracks.isNotEmpty ? pl.tracks : null;
      _loadingCollection = pl.tracks.isEmpty;
    });
    if (pl.tracks.isEmpty) {
      final fetched = await widget.ctrl.fetchPlaylistTracks(pl);
      if (!mounted) return;
      setState(() {
        _openedCollectionTracks = fetched;
        _loadingCollection = false;
      });
    }
  }

  void _openStaticCollection(String title, String subtitle, String cover, List<MusicTrack> tracks) {
    if (_subTab == 3) _subTab = 0;
    setState(() {
      _openedCollectionTitle = title;
      _openedCollectionSubtitle = subtitle;
      _openedCollectionCover = cover;
      _openedCollectionTracks = tracks;
      _loadingCollection = false;
    });
  }

  void _closeCollection() {
    setState(() {
      _openedCollectionTitle = null;
      _openedCollectionTracks = null;
      _loadingCollection = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.idj;
    final ctrl = widget.ctrl;
    if (ctrl.musicSearchTrigger != _lastSearchTrigger) {
      _lastSearchTrigger = ctrl.musicSearchTrigger;
      _searchCtrl.text = ctrl.musicSearchQuery;
      _showingSearch = true;
      _openedCollectionTitle = null;
    }
    final sources = ctrl.unifiedMusicSources;

    return Padding(
      padding: const EdgeInsets.fromLTRB(92, 62, 32, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              YMDoodleTab(
                label: '发现',
                active: !_showingSearch && _openedCollectionTitle == null && _subTab == 0,
                onTap: () => setState(() {
                  _showingSearch = false;
                  _openedCollectionTitle = null;
                  _subTab = 0;
                }),
              ),
              const SizedBox(width: 6),
              YMDoodleTab(
                label: '排行',
                active: !_showingSearch && _openedCollectionTitle == null && _subTab == 1,
                onTap: () => setState(() {
                  _showingSearch = false;
                  _openedCollectionTitle = null;
                  _subTab = 1;
                }),
              ),
              const SizedBox(width: 6),
              YMDoodleTab(
                label: '典藏',
                active: !_showingSearch && _openedCollectionTitle == null && _subTab == 2,
                onTap: () => setState(() {
                  _showingSearch = false;
                  _openedCollectionTitle = null;
                  _subTab = 2;
                }),
              ),
              const SizedBox(width: 6),
              YMDoodleTab(
                label: '正在播放',
                active: !_showingSearch && _openedCollectionTitle == null && _subTab == 3,
                onTap: () => setState(() {
                  _showingSearch = false;
                  _openedCollectionTitle = null;
                  _subTab = 3;
                }),
              ),
              const SizedBox(width: 6),
              YMDoodleTab(
                label: '音源 (${sources.length})',
                active: !_showingSearch && _openedCollectionTitle == null && _subTab == 4,
                onTap: () => setState(() {
                  _showingSearch = false;
                  _openedCollectionTitle = null;
                  _subTab = 4;
                }),
              ),
              const Spacer(),
              if (_subTab != 3 && _subTab != 4)
                SizedBox(
                  width: 248,
                  child: YMTextField(
                    controller: _searchCtrl,
                    placeholder: '搜索歌曲、歌手或专辑',
                    leadingIcon: Icons.search_rounded,
                    onSubmitted: (q) {
                      if (q.trim().isEmpty) return;
                      setState(() {
                        _showingSearch = true;
                        _openedCollectionTitle = null;
                      });
                      ctrl.searchMusic(q);
                    },
                  ),
                ),
            ],
          ),
          const SizedBox(height: 18),
          Expanded(
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 220),
              switchInCurve: Curves.easeOutCubic,
              child: KeyedSubtree(
                key: ValueKey('ms_${_openedCollectionTitle ?? ""}_${_showingSearch}_$_subTab'),
                child: _openedCollectionTitle != null
                    ? _buildCollectionView(c, ctrl)
                    : _showingSearch
                        ? _buildSearchCatalog(c, ctrl)
                        : switch (_subTab) {
                            0 => _buildDiscoverTab(c, ctrl, sources),
                            1 => _buildChartsTab(c, ctrl),
                            2 => _buildCollectionTab(c, ctrl),
                            3 => MusicNowPlayingBody(ctrl: ctrl, isOverlay: false),
                            _ => _buildMusicSources(c, ctrl, sources),
                          },
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ==================== 0. 发现 (Discover) ====================

  Widget _buildDiscoverTab(IdjColors c, AppController ctrl, List<UnifiedMusicSource> sources) {
    if (sources.isEmpty) {
      return _buildNoMusicSourceEmpty(c);
    }
    if (ctrl.loadingMusicHub && ctrl.musicPlaylists.isEmpty && ctrl.musicDailyTracks.isEmpty) {
      return LayoutBuilder(
        builder: (_, box) {
          final cols = box.maxWidth >= 1200 ? 6 : (box.maxWidth >= 900 ? 5 : 4);
          return YMMusicDiscoverSkeleton(columns: cols);
        },
      );
    }

    final dailyCover = ctrl.musicDailyTracks.firstOrNull?.cover ?? '';
    final fmCover = ctrl.musicFmTracks.firstOrNull?.cover ?? '';
    final now = DateTime.now();

    return LayoutBuilder(
      builder: (context, box) {
        final cols = box.maxWidth >= 1200 ? 6 : (box.maxWidth >= 900 ? 5 : 4);
        return CustomScrollView(
          slivers: [
            // Top Hero Row: Daily Rec + Personal FM + Perforated `今日乐签`
            SliverToBoxAdapter(
              child: Row(
                children: [
                  Expanded(
                    flex: 34,
                    child: _MusicHeroCard(
                      kicker: '${now.month}月${now.day}日 · 每日推荐',
                      title: ctrl.musicDailyTracks.isNotEmpty
                          ? '今日专属 ${ctrl.musicDailyTracks.length} 首'
                          : '每日精选推荐',
                      subtitle: ctrl.musicDailyTracks.take(2).map((t) => t.title).join(' · '),
                      coverUrl: dailyCover,
                      accentColor: c.accent,
                      onPlay: () {
                        if (ctrl.musicDailyTracks.isNotEmpty) {
                          ctrl.playMusicTrack(ctrl.musicDailyTracks.first, queue: ctrl.musicDailyTracks);
                        }
                      },
                      onTap: () {
                        if (ctrl.musicDailyTracks.isNotEmpty) {
                          _openStaticCollection(
                            '每日推荐',
                            '共 ${ctrl.musicDailyTracks.length} 首 · 每日更新',
                            dailyCover,
                            ctrl.musicDailyTracks,
                          );
                        }
                      },
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    flex: 32,
                    child: _MusicHeroCard(
                      kicker: '漫游电台',
                      title: ctrl.musicFmLabel,
                      subtitle: ctrl.musicFmTracks.isNotEmpty
                          ? ctrl.musicFmTracks.take(2).map((t) => '${t.title} - ${t.artist}').join(' · ')
                          : '随心播放你的私人频段',
                      coverUrl: fmCover,
                      accentColor: c.accentWarm,
                      onPlay: () {
                        if (ctrl.musicFmTracks.isNotEmpty) {
                          ctrl.playMusicTrack(ctrl.musicFmTracks.first, queue: ctrl.musicFmTracks);
                        }
                      },
                      onTap: () {
                        if (ctrl.musicFmTracks.isNotEmpty) {
                          _openStaticCollection(
                            ctrl.musicFmLabel,
                            '私人频段 · ${ctrl.musicFmTracks.length} 首',
                            fmCover,
                            ctrl.musicFmTracks,
                          );
                        }
                      },
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    flex: 34,
                    child: SizedBox(
                      height: 156,
                      child: YMTicketStub(
                        tag: '今日乐签',
                        quote: ctrl.currentTrack != null
                            ? '「${ctrl.currentTrack!.title}」正在唱机旋转'
                            : '「好歌不必等，点开歌单就能听」',
                        subtitle: ctrl.currentTrack != null
                            ? '${ctrl.currentTrack!.artist}  ·  ${ctrl.currentAudioQuality.isNotEmpty ? ctrl.currentAudioQuality : ctrl.currentTrack!.platform}'
                            : '已接入 ${sources.where((s) => s.enabled).length} 个在线音源 · 自动跨源无损补全',
                      ),
                    ),
                  ),
                ],
              ),
            ),

            // Recommended Playlists Section
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.only(top: 26, bottom: 14),
                child: YMDoodleSectionHeader(
                  title: '推荐歌单',
                  note: '${ctrl.musicPlaylists.length} 个精选歌单',
                  trailing: YMAsyncButton(
                    label: '刷新',
                    loadingLabel: '刷新中…',
                    icon: Icons.refresh_rounded,
                    height: 30,
                    loading: ctrl.loadingMusicHub,
                    onPressed: () => ctrl.ensureMusicHubLoaded(force: true),
                  ),
                ),
              ),
            ),

            SliverPadding(
              padding: const EdgeInsets.only(bottom: 92),
              sliver: SliverGrid(
                delegate: SliverChildBuilderDelegate(
                  (_, i) {
                    final pl = ctrl.musicPlaylists[i];
                    return _PlaylistTile(playlist: pl, onTap: () => _openPlaylist(pl));
                  },
                  childCount: ctrl.musicPlaylists.length,
                ),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: cols,
                  crossAxisSpacing: 16,
                  mainAxisSpacing: 20,
                  childAspectRatio: 0.76,
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  // ==================== 1. 排行 (Charts) ====================

  Widget _buildChartsTab(IdjColors c, AppController ctrl) {
    if (ctrl.loadingMusicHub && ctrl.musicCharts.isEmpty) {
      return const YMMusicChartsSkeleton();
    }
    if (ctrl.musicCharts.isEmpty) {
      return _buildNoMusicSourceEmpty(c);
    }

    final platforms = <String>{'all', ...ctrl.musicCharts.map((e) => e.pluginName)}.toList();
    final List<MusicChart> shown;
    if (_chartPlatformFilter == 'all') {
      // Deduplicate identical charts when an aggregator mirrors a dedicated platform chart
      final seen = <String>{};
      final deduped = <MusicChart>[];
      final ordered = [
        ...ctrl.musicCharts.where((e) => !e.pluginName.contains('全平台')),
        ...ctrl.musicCharts.where((e) => e.pluginName.contains('全平台')),
      ];
      for (final ch in ordered) {
        final topKey = ch.tracks.isNotEmpty ? ch.tracks.first.title : '';
        final sig = '${ch.name}::$topKey';
        if (seen.add(sig)) deduped.add(ch);
      }
      shown = deduped;
    } else {
      shown = ctrl.musicCharts.where((e) => e.pluginName == _chartPlatformFilter).toList();
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          height: 34,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: platforms.length,
            separatorBuilder: (_, _) => const SizedBox(width: 8),
            itemBuilder: (_, i) {
              final p = platforms[i];
              final on = _chartPlatformFilter == p;
              return YMControlSurface(
                radius: 999,
                focused: on,
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                onTap: () => setState(() => _chartPlatformFilter = p),
                child: Text(
                  p == 'all' ? '全部平台 (${ctrl.musicCharts.length})' : p,
                  style: TextStyle(
                    color: on ? c.accent : c.secondary,
                    fontSize: 12.5,
                    fontWeight: on ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              );
            },
          ),
        ),
        const SizedBox(height: 16),
        Expanded(
          child: GridView.builder(
            padding: const EdgeInsets.only(bottom: 92),
            itemCount: shown.length,
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 2,
              crossAxisSpacing: 16,
              mainAxisSpacing: 14,
              mainAxisExtent: 142,
            ),
            itemBuilder: (_, i) {
              final chart = shown[i];
              return _ChartCard(
                chart: chart,
                onTap: () => _openStaticCollection(
                  chart.name,
                  '${chart.pluginName} · ${chart.updatedLabel} · ${chart.tracks.length} 首',
                  chart.covers.firstOrNull ?? '',
                  chart.tracks,
                ),
                onPlayFirst: () {
                  if (chart.tracks.isNotEmpty) {
                    ctrl.playMusicTrack(chart.tracks.first, queue: chart.tracks);
                  }
                },
              );
            },
          ),
        ),
      ],
    );
  }

  // ==================== 2. 典藏 (Favorites + Cloud Playlists) ====================

  Widget _buildCollectionTab(IdjColors c, AppController ctrl) {
    final loginSources = ctrl.unifiedMusicSources.where((s) => s.enabled && s.allowsLogin).toList();
    final unloggedSources = loginSources.where((s) => s.profile == null).toList();
    final loggedSources = loginSources.where((s) => s.profile != null).toList();
    return ListView(
      padding: const EdgeInsets.only(bottom: 92),
      children: [
        YMDoodleSectionHeader(
          title: '我喜欢的音乐',
          note: '${ctrl.musicFavorites.length} 首',
          trailing: ctrl.musicFavorites.isNotEmpty
              ? YMControlSurface(
                  radius: 999,
                  focused: true,
                  height: 30,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  onTap: () {
                    ctrl.playMusicTrack(ctrl.musicFavorites.first, queue: ctrl.musicFavorites);
                  },
                  child: Center(widthFactor: 1.0, child: Text('播放全部', style: TextStyle(color: c.accent, fontSize: 12, fontWeight: FontWeight.w700))),
                )
              : null,
        ),
        const SizedBox(height: 12),
        if (ctrl.musicFavorites.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 22),
            child: Text('点击任意歌曲右侧 ♥ 即可收入你的桌面音乐典藏', style: TextStyle(color: c.secondary, fontSize: 13)),
          )
        else
          ...ctrl.musicFavorites.map((t) => _MusicTrackRowTile(
                track: t,
                active: ctrl.currentTrack?.uid == t.uid,
                favorited: true,
                onTap: () {
                  ctrl.playMusicTrack(t, queue: ctrl.musicFavorites);
                },
                onPlayNext: () => ctrl.playTrackNextInQueue(t),
                onToggleFav: () => ctrl.toggleMusicFavorite(t),
              )),
        const SizedBox(height: 26),
        YMDoodleSectionHeader(
          title: '云端歌单',
          note: ctrl.musicCloudPlaylists.isNotEmpty
              ? '${ctrl.musicCloudPlaylists.length} 个（已连接 ${loggedSources.length} 个账号）'
              : '登录后同步',
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (loggedSources.isNotEmpty) ...[
                YMAsyncButton(
                  label: '同步云歌单',
                  loadingLabel: '同步中…',
                  icon: Icons.sync_rounded,
                  height: 30,
                  onPressed: () async {
                    for (final s in loggedSources) {
                      await ctrl.syncAccount(s.id);
                    }
                  },
                ),
                const SizedBox(width: 8),
              ],
              ...unloggedSources.take(3).map((s) => Padding(
                    padding: const EdgeInsets.only(left: 6),
                    child: YMControlSurface(
                      radius: 999,
                      focused: true,
                      height: 30,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      onTap: () => showDialog(
                        context: context,
                        builder: (_) => QrLoginDialog(
                          ctrl: ctrl,
                          pluginId: s.id,
                          pluginName: s.name,
                          supportsQr: s.supportsQrLogin,
                          loginUrl: s.loginUrl,
                        ),
                      ),
                      child: Center(
                        widthFactor: 1.0,
                        child: Text(
                          '登录 ${s.name}',
                          style: TextStyle(color: c.accent, fontSize: 12, fontWeight: FontWeight.w700),
                        ),
                      ),
                    ),
                  )),
            ],
          ),
        ),
        const SizedBox(height: 12),
        if (ctrl.musicCloudPlaylists.isEmpty)
          Text(
            '在「音源」登录任意支持账号同步的音乐源（扫码或浏览器 Cookie 均可）后，你的云端红心歌单与日推将自动同步到此处。',
            style: TextStyle(color: c.secondary, fontSize: 13),
          )
        else
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: ctrl.musicCloudPlaylists.length,
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 5,
              crossAxisSpacing: 16,
              mainAxisSpacing: 18,
              childAspectRatio: 0.76,
            ),
            itemBuilder: (_, i) => _PlaylistTile(
              playlist: ctrl.musicCloudPlaylists[i],
              onTap: () => _openPlaylist(ctrl.musicCloudPlaylists[i]),
            ),
          ),
      ],
    );
  }

  // ==================== 4. 音源管理 (Modal Add + Rich Accounts + Multi-NAS) ====================

  String _formatSyncTime(int? ms) {
    if (ms == null || ms <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(ms);
    final diff = DateTime.now().difference(dt);
    if (diff.inMinutes < 1) return '刚刚同步';
    if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前同步';
    if (diff.inHours < 24) return '${diff.inHours} 小时前同步';
    return '${dt.month}/${dt.day} ${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
  }

  Widget _buildMusicSources(IdjColors c, AppController ctrl, List<UnifiedMusicSource> sources) {
    final pluginSources = sources.where((s) => s.protocol != 'nas').toList();
    final nasSources = sources.where((s) => s.protocol == 'nas').toList();

    return ListView(
      padding: const EdgeInsets.only(bottom: 92),
      children: [
        // Top Action Banner with Modal Launchers
        YMDockSurface(
          radius: 18,
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(color: c.accentSoft, borderRadius: BorderRadius.circular(12)),
                child: Icon(Icons.library_music_rounded, color: c.accent, size: 22),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('自由扩展桌面音乐库', style: TextStyle(color: c.text, fontSize: 15, fontWeight: FontWeight.w800)),
                    const SizedBox(height: 2),
                    Text(
                      '支持插件订阅 / MusicFree / 洛雪自定义源，以及 Navidrome / Emby / Jellyfin / 飞牛音乐直连',
                      style: TextStyle(color: c.secondary, fontSize: 12),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              YMControlSurface(
                radius: 999,
                height: 36,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                onTap: () => _openAddSourceModal(initialTab: 2),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.dns_rounded, size: 15, color: c.accent),
                    const SizedBox(width: 6),
                    Text('直连个人 NAS', style: TextStyle(color: c.text, fontSize: 12.5, fontWeight: FontWeight.w700)),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              YMAsyncButton(
                label: '添加音乐音源',
                icon: Icons.add_rounded,
                filled: true,
                height: 36,
                onPressed: () async => _openAddSourceModal(initialTab: 0),
              ),
            ],
          ),
        ),

        // Section 1: Online Music Plugins & Accounts (Rich Account Cards)
        const SizedBox(height: 22),
        YMDoodleSectionHeader(
          title: '在线音乐源与账号管理',
          note: '${pluginSources.length} 个音源 · 支持扫码与网页 Cookie 登录',
        ),
        const SizedBox(height: 12),
        if (pluginSources.isEmpty)
          YMDockSurface(
            radius: 16,
            padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 20),
            child: Center(
              child: Column(
                children: [
                  Text('尚未接入在线音乐源', style: TextStyle(color: c.text, fontSize: 14, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 6),
                  Text('点击右上角「添加音乐音源」或直接拖拽 .idjplugin / .js 文件到窗口',
                      style: TextStyle(color: c.secondary, fontSize: 12.5)),
                ],
              ),
            ),
          )
        else
          ...pluginSources.map((s) => _buildMusicSourceCard(c, ctrl, s)),

        // Section 2: Personal NAS Direct Libraries (Navidrome / Emby / Jellyfin / 飞牛音乐)
        const SizedBox(height: 24),
        YMDoodleSectionHeader(
          title: '个人曲库直连（NAS）',
          note: 'Navidrome · Emby · Jellyfin · 飞牛音乐 (${nasSources.length})',
          trailing: YMControlSurface(
            radius: 999,
            focused: true,
            height: 30,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            onTap: () => _openAddSourceModal(initialTab: 2),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.add_rounded, size: 15, color: c.accent),
                const SizedBox(width: 4),
                Text('添加 NAS', style: TextStyle(color: c.accent, fontSize: 12, fontWeight: FontWeight.w700)),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        if (nasSources.isEmpty)
          MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              onTap: () => _openAddSourceModal(initialTab: 2),
              child: YMDockSurface(
                radius: 16,
                padding: const EdgeInsets.all(16),
                child: Row(
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(color: c.accentSoft, borderRadius: BorderRadius.circular(11)),
                      child: Icon(Icons.cloud_queue_rounded, color: c.accent, size: 20),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('直连你的 Navidrome / Emby / Jellyfin / 飞牛音乐',
                              style: TextStyle(color: c.text, fontSize: 14, fontWeight: FontWeight.w700)),
                          const SizedBox(height: 2),
                          Text('电脑直连家中 FLAC / ALAC 原流，无需中转服务器，支持全库浏览与全局搜歌',
                              style: TextStyle(color: c.secondary, fontSize: 12)),
                        ],
                      ),
                    ),
                    Icon(Icons.chevron_right_rounded, color: c.secondary, size: 20),
                  ],
                ),
              ),
            ),
          )
        else
          ...nasSources.map((s) => _buildNasSourceCard(c, ctrl, s)),

        // Section 3: Audio Interruption Resume Policy (iOS/Android Parity)
        const SizedBox(height: 24),
        const YMDoodleSectionHeader(title: '看视频打断后的音乐续播策略', note: '切走看剧后自动恢复听歌'),
        const SizedBox(height: 12),
        YMDockSurface(
          radius: 16,
          padding: const EdgeInsets.all(14),
          child: Align(
            alignment: Alignment.centerLeft,
            child: YMSegmentedTabs(
              labels: const ['智能续播（3分钟内）', '总是自动续播', '不自动续播'],
              selectedIndex: switch (ctrl.settings.musicResumePolicy) {
                'always' => 1,
                'never' => 2,
                _ => 0,
              },
              onChanged: (i) {
                final next = i == 1 ? 'always' : (i == 2 ? 'never' : 'smart');
                ctrl.updateSettings(ctrl.settings.copyWith(musicResumePolicy: next));
              },
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildMusicSourceCard(IdjColors c, AppController ctrl, UnifiedMusicSource s) {
    final prof = s.profile;
    final syncTime = _formatSyncTime(prof?.lastSyncedAtMs);
    final metaChips = <String>[
      if (prof != null && prof.id.isNotEmpty) 'ID: ${prof.id}',
      if (prof != null && prof.level != null) 'Lv.${prof.level}',
      if (prof != null && prof.playlistCount != null) '云歌单 ${prof.playlistCount} 个',
      if (prof != null && prof.cookieCount > 0) '会话 ${prof.cookieCount} 项',
      if (syncTime.isNotEmpty) syncTime,
    ];

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: YMDockSurface(
        radius: 18,
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                // Avatar or Protocol Icon
                if (prof != null)
                  Container(
                    width: 46,
                    height: 46,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(color: c.accent.withValues(alpha: 0.6), width: 1.5),
                    ),
                    child: ClipOval(
                      child: prof.avatarUrl.isNotEmpty
                          ? Image.network(
                              prof.avatarUrl,
                              width: 46,
                              height: 46,
                              fit: BoxFit.cover,
                              gaplessPlayback: true,
                              errorBuilder: (_, _, _) => _UserInitialAvatar(
                                text: prof.nickname.isNotEmpty ? prof.nickname[0] : s.name[0],
                              ),
                            )
                          : _UserInitialAvatar(
                              text: prof.nickname.isNotEmpty ? prof.nickname[0] : s.name[0],
                            ),
                    ),
                  )
                else
                  Container(
                    width: 44,
                    height: 44,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: s.enabled ? c.accentSoft : c.surface,
                      borderRadius: BorderRadius.circular(13),
                    ),
                    child: s.name.isNotEmpty
                        ? Text(
                            s.name.substring(0, 1).toUpperCase(),
                            style: TextStyle(
                              color: s.enabled ? c.accent : c.tertiary,
                              fontSize: 18,
                              fontWeight: FontWeight.w900,
                            ),
                          )
                        : Icon(
                            Icons.music_note_rounded,
                            color: s.enabled ? c.accent : c.tertiary,
                            size: 22,
                          ),
                  ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Text(s.name, style: TextStyle(color: c.text, fontSize: 15, fontWeight: FontWeight.w800)),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                            decoration: BoxDecoration(
                              color: c.surface,
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(color: c.hairline),
                            ),
                            child: Text(s.protocolLabel,
                                style: TextStyle(color: c.secondary, fontSize: 10.5, fontWeight: FontWeight.w600)),
                          ),
                          if (prof != null) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                              decoration: BoxDecoration(
                                color: c.accent.withValues(alpha: 0.16),
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text('已登录',
                                  style: TextStyle(color: c.accent, fontSize: 10.5, fontWeight: FontWeight.w800)),
                            ),
                            if (prof.vipLabel.isNotEmpty) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                decoration: BoxDecoration(
                                  color: c.accentWarm.withValues(alpha: 0.18),
                                  borderRadius: BorderRadius.circular(999),
                                ),
                                child: Text(prof.vipLabel,
                                    style: TextStyle(color: c.accentWarm, fontSize: 10.5, fontWeight: FontWeight.w800)),
                              ),
                            ],
                          ],
                        ],
                      ),
                      const SizedBox(height: 4),
                      if (prof != null) ...[
                        Text(
                          '${prof.nickname}${prof.subtitle.isNotEmpty ? "  ·  ${prof.subtitle}" : ""}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: c.text.withValues(alpha: 0.9), fontSize: 13, fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          metaChips.isNotEmpty
                              ? metaChips.join('  ·  ')
                              : (prof.lastSyncNote.isNotEmpty ? prof.lastSyncNote : '登录会话有效，支持云端歌单与红心同步'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: IdjFonts.monoStyle(color: c.secondary, fontSize: 11.2),
                        ),
                      ] else ...[
                        Text(
                          'v${s.version}  ·  ${_localizeMusicCaps(s.capabilities)}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: c.secondary, fontSize: 12),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                YMToggleSwitch(
                  value: s.enabled,
                  onChanged: (v) async {
                    await ctrl.core?.invoke('music.toggle', {'id': s.id, 'enabled': v});
                    await ctrl.refreshSnapshot();
                    ctrl.musicHubLoaded = false;
                  },
                ),
                const SizedBox(width: 6),
                YMAsyncIconButton(
                  icon: Icons.delete_outline_rounded,
                  tooltip: '移除该音源',
                  onPressed: () async {
                    await ctrl.core?.invoke('music.remove', {'id': s.id});
                    await ctrl.refreshSnapshot();
                    ctrl.musicHubLoaded = false;
                    ctrl.showToast('已移除音源「${s.name}」');
                  },
                ),
              ],
            ),
            // Dedicated Account Action Bar for ALL login-capable sources (QR + Web/Cookie!)
            if (s.allowsLogin && s.enabled) ...[
              const SizedBox(height: 12),
              Divider(color: c.hairline, height: 1),
              const SizedBox(height: 10),
              Row(
                children: [
                  if (prof != null) ...[
                    YMAsyncButton(
                      label: '同步云歌单',
                      loadingLabel: '同步中…',
                      icon: Icons.sync_rounded,
                      height: 30,
                      focused: true,
                      onPressed: () => ctrl.syncAccount(s.id),
                    ),
                    const SizedBox(width: 8),
                    YMAsyncButton(
                      label: '刷新资料',
                      loadingLabel: '刷新中…',
                      icon: Icons.badge_outlined,
                      height: 30,
                      onPressed: () => ctrl.refreshAccountProfile(s.id),
                    ),
                    const SizedBox(width: 8),
                    YMControlSurface(
                      radius: 999,
                      height: 30,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      onTap: () => showDialog(
                        context: context,
                        builder: (_) => QrLoginDialog(
                          ctrl: ctrl,
                          pluginId: s.id,
                          pluginName: s.name,
                          supportsQr: s.supportsQrLogin,
                          loginUrl: s.loginUrl,
                        ),
                      ),
                      child: Center(
                        widthFactor: 1.0,
                        child: Text('重新登录 / Cookie',
                            style: TextStyle(color: c.secondary, fontSize: 12, fontWeight: FontWeight.w600)),
                      ),
                    ),
                    const Spacer(),
                    YMAsyncButton(
                      label: '退出账号',
                      loadingLabel: '退出中…',
                      danger: true,
                      height: 30,
                      onPressed: () => ctrl.logoutAccount(s.id),
                    ),
                  ] else ...[
                    Icon(
                      s.supportsQrLogin ? Icons.qr_code_2_rounded : Icons.language_rounded,
                      size: 15,
                      color: c.tertiary,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        s.supportsQrLogin
                            ? '支持官方 App 扫码登录，也支持浏览器 Cookie 导入'
                            : '支持浏览器打开官网登录并导入 Cookie，解锁完整无损音质与云歌单',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: c.secondary, fontSize: 12),
                      ),
                    ),
                    const SizedBox(width: 10),
                    YMAsyncButton(
                      label: s.supportsQrLogin ? '扫码 / 账号登录' : '网页 / Cookie 登录',
                      icon: s.supportsQrLogin ? Icons.qr_code_scanner_rounded : Icons.login_rounded,
                      filled: true,
                      height: 32,
                      onPressed: () async {
                        await showDialog(
                          context: context,
                          builder: (_) => QrLoginDialog(
                            ctrl: ctrl,
                            pluginId: s.id,
                            pluginName: s.name,
                            supportsQr: s.supportsQrLogin,
                            loginUrl: s.loginUrl,
                          ),
                        );
                      },
                    ),
                  ],
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  String _localizeMusicCaps(List<String> caps) {
    const map = <String, String>{
      'play': '播放',
      'search': '搜歌',
      'charts': '排行榜',
      'playlists': '歌单',
      'playlistDetail': '歌单详情',
      'lyrics': '同步歌词',
      'daily': '每日推荐',
      'fm': '漫游 FM',
      'accountProfile': '账号同步',
      'accountPlaylists': '云歌单',
      'accountLogin': '账号登录',
      'lossless': '无损音质',
    };
    final out = <String>[];
    for (final cap in caps) {
      final label = map[cap];
      if (label != null && !out.contains(label)) out.add(label);
    }
    return out.isEmpty ? '标准在线音源' : out.take(7).join(' · ');
  }

  Widget _buildNasSourceCard(IdjColors c, AppController ctrl, UnifiedMusicSource s) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: YMDockSurface(
        radius: 16,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
        child: Row(
          children: [
            Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                color: s.enabled ? c.accentSoft : c.surface,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(Icons.dns_rounded, color: s.enabled ? c.accent : c.tertiary, size: 20),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(s.name, style: TextStyle(color: c.text, fontSize: 14.5, fontWeight: FontWeight.w800)),
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                        decoration: BoxDecoration(
                          color: c.accent.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(s.protocolLabel,
                            style: TextStyle(color: c.accent, fontSize: 10.5, fontWeight: FontWeight.w700)),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    s.sourceUrl ?? s.author,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: IdjFonts.monoStyle(color: c.secondary, fontSize: 11.5),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            YMAsyncButton(
              label: '浏览曲库',
              loadingLabel: '拉取中…',
              icon: Icons.library_music_outlined,
              focused: true,
              height: 32,
              onPressed: () async {
                final tracks = await ctrl.fetchNasTracks(s.id);
                if (!mounted) return;
                if (tracks.isEmpty) {
                  ctrl.showToast('未拉取到曲目，请检查 NAS 服务状态或账号权限');
                } else {
                  _openStaticCollection(
                    s.name,
                    '${s.protocolLabel} · 共 ${tracks.length} 首无损曲目',
                    tracks.first.cover,
                    tracks,
                  );
                }
              },
            ),
            const SizedBox(width: 10),
            YMToggleSwitch(
              value: s.enabled,
              onChanged: (v) async {
                await ctrl.core?.invoke('music.toggle', {'id': s.id, 'enabled': v});
                await ctrl.refreshSnapshot();
              },
            ),
            const SizedBox(width: 4),
            YMAsyncIconButton(
              icon: Icons.delete_outline_rounded,
              tooltip: '移除 NAS 配置',
              onPressed: () async {
                await ctrl.core?.invoke('music.remove', {'id': s.id});
                await ctrl.refreshSnapshot();
                ctrl.showToast('已移除 NAS「${s.name}」');
              },
            ),
          ],
        ),
      ),
    );
  }

  // ==================== Inline Search Results & Opened Playlist/Chart ====================

  Widget _buildSearchCatalog(IdjColors c, AppController ctrl) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            YMControlSurface(
              radius: 999,
              height: 32,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              onTap: () => setState(() => _showingSearch = false),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.arrow_back_rounded, size: 14, color: c.text),
                  const SizedBox(width: 5),
                  Text('返回', style: TextStyle(color: c.text, fontSize: 12.5)),
                ],
              ),
            ),
            const SizedBox(width: 12),
            Text('搜索结果 · ${ctrl.musicResults.length} 首',
                style: TextStyle(color: c.text, fontSize: 15, fontWeight: FontWeight.w700)),
          ],
        ),
        const SizedBox(height: 12),
        Expanded(
          child: ctrl.searchingMusic
              ? const YMMusicTrackListSkeleton()
              : ctrl.musicResults.isEmpty
                  ? Center(child: Text('未找到匹配歌曲', style: TextStyle(color: c.secondary, fontSize: 14)))
                  : ListView.builder(
                      padding: const EdgeInsets.only(bottom: 92),
                      itemCount: ctrl.musicResults.length,
                      itemBuilder: (_, i) {
                        final t = ctrl.musicResults[i];
                        return _MusicTrackRowTile(
                          track: t,
                          index: i + 1,
                          active: ctrl.currentTrack?.uid == t.uid,
                          favorited: ctrl.isMusicFavorited(t),
                          onTap: () {
                            ctrl.playMusicTrack(t, queue: ctrl.musicResults);
                          },
                          onPlayNext: () => ctrl.playTrackNextInQueue(t),
                          onToggleFav: () => ctrl.toggleMusicFavorite(t),
                        );
                      },
                    ),
        ),
      ],
    );
  }

  Widget _buildCollectionView(IdjColors c, AppController ctrl) {
    final tracks = _openedCollectionTracks ?? const <MusicTrack>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            YMControlSurface(
              radius: 999,
              height: 34,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              onTap: _closeCollection,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.arrow_back_rounded, size: 15, color: c.text),
                  const SizedBox(width: 5),
                  Text('返回', style: TextStyle(color: c.text, fontSize: 12.5, fontWeight: FontWeight.w600)),
                ],
              ),
            ),
            const SizedBox(width: 14),
            if (_openedCollectionCover != null && _openedCollectionCover!.isNotEmpty) ...[
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: Image.network(_openedCollectionCover!, width: 44, height: 44, fit: BoxFit.cover,
                    gaplessPlayback: true,
                    errorBuilder: (_, _, _) => const SizedBox.shrink()),
              ),
              const SizedBox(width: 12),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(_openedCollectionTitle ?? '',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: c.text, fontSize: 17, fontWeight: FontWeight.w800)),
                  if (_openedCollectionSubtitle != null)
                    Text(_openedCollectionSubtitle!, style: TextStyle(color: c.secondary, fontSize: 12)),
                ],
              ),
            ),
            if (tracks.isNotEmpty)
              MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  onTap: () {
                    ctrl.playMusicTrack(tracks.first, queue: tracks);
                  },
                  child: Container(
                    height: 36,
                    padding: const EdgeInsets.symmetric(horizontal: 18),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(color: c.accent, borderRadius: BorderRadius.circular(999)),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.play_arrow_rounded, color: c.onAccent, size: 18),
                        const SizedBox(width: 4),
                        Text('播放全部 (${tracks.length})',
                            style: TextStyle(color: c.onAccent, fontSize: 13, fontWeight: FontWeight.w800)),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 14),
        Expanded(
          child: _loadingCollection
              ? const YMMusicTrackListSkeleton()
              : tracks.isEmpty
                  ? Center(child: Text('暂无歌曲列表', style: TextStyle(color: c.secondary, fontSize: 14)))
                  : ListView.builder(
                      padding: const EdgeInsets.only(bottom: 92),
                      itemCount: tracks.length,
                      itemBuilder: (_, i) {
                        final t = tracks[i];
                        return _MusicTrackRowTile(
                          track: t,
                          index: i + 1,
                          active: ctrl.currentTrack?.uid == t.uid,
                          favorited: ctrl.isMusicFavorited(t),
                          onTap: () {
                            ctrl.playMusicTrack(t, queue: tracks);
                          },
                          onPlayNext: () => ctrl.playTrackNextInQueue(t),
                          onToggleFav: () => ctrl.toggleMusicFavorite(t),
                        );
                      },
                    ),
        ),
      ],
    );
  }

  Widget _buildNoMusicSourceEmpty(IdjColors c) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.music_note_rounded, size: 42, color: c.tertiary),
          const SizedBox(height: 12),
          Text('尚未安装音乐插件或音源', style: TextStyle(color: c.text, fontSize: 17, fontWeight: FontWeight.w800)),
          const SizedBox(height: 6),
          Text('可在「音源」导入插件订阅、MusicFree / 洛雪 JS 或添加个人 Navidrome NAS',
              style: TextStyle(color: c.secondary, fontSize: 13)),
          const SizedBox(height: 18),
          YMControlSurface(
            radius: 999,
            focused: true,
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
            onTap: () => setState(() => _subTab = 4),
            child: Text('前往音源设置', style: TextStyle(color: c.accent, fontSize: 13.5, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
  }
}

// ==================== Sub-Widgets ====================

class _MusicHeroCard extends StatelessWidget {
  final String kicker;
  final String title;
  final String subtitle;
  final String coverUrl;
  final Color accentColor;
  final VoidCallback onPlay;
  final VoidCallback onTap;

  const _MusicHeroCard({
    required this.kicker,
    required this.title,
    required this.subtitle,
    required this.coverUrl,
    required this.accentColor,
    required this.onPlay,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.idj;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(20),
          child: SizedBox(
            height: 156,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (coverUrl.isNotEmpty)
                  Image.network(coverUrl, fit: BoxFit.cover, gaplessPlayback: true, errorBuilder: (_, _, _) => Container(color: c.surface))
                else
                  Container(color: c.surface),
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.centerLeft,
                      end: Alignment.centerRight,
                      colors: [
                        Colors.black.withValues(alpha: 0.86),
                        Colors.black.withValues(alpha: 0.56),
                        Colors.black.withValues(alpha: 0.35),
                      ],
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(kicker, style: TextStyle(color: accentColor, fontSize: 11.5, fontWeight: FontWeight.w800)),
                      const SizedBox(height: 6),
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w800),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Color(0xCCFFFFFF), fontSize: 12),
                      ),
                      const Spacer(),
                      Row(
                        children: [
                          GestureDetector(
                            onTap: onPlay,
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                              decoration: BoxDecoration(
                                color: accentColor,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: const [
                                  Icon(Icons.play_arrow_rounded, color: Color(0xFF0A0A0C), size: 16),
                                  SizedBox(width: 4),
                                  Text('立即聆听', style: TextStyle(color: Color(0xFF0A0A0C), fontSize: 12, fontWeight: FontWeight.w800)),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PlaylistTile extends StatefulWidget {
  final MusicPlaylist playlist;
  final VoidCallback onTap;

  const _PlaylistTile({required this.playlist, required this.onTap});

  @override
  State<_PlaylistTile> createState() => _PlaylistTileState();
}

class _PlaylistTileState extends State<_PlaylistTile> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.idj;
    final pl = widget.playlist;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (pl.cover.isNotEmpty)
                      Image.network(pl.cover, fit: BoxFit.cover, gaplessPlayback: true, errorBuilder: (_, _, _) => Container(color: c.surface))
                    else
                      Container(
                        color: c.surface,
                        alignment: Alignment.center,
                        child: Icon(Icons.album_rounded, color: c.tertiary, size: 32),
                      ),
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      height: 44,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [Colors.transparent, Colors.black.withValues(alpha: 0.86)],
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      left: 8,
                      right: 8,
                      bottom: 6,
                      child: Row(
                        children: [
                          Text(pl.pluginName,
                              style: const TextStyle(color: Color(0xDDFFFFFF), fontSize: 10.5, fontWeight: FontWeight.w600)),
                          const Spacer(),
                          if (pl.playCountText.isNotEmpty)
                            Text(pl.playCountText,
                                style: const TextStyle(color: Color(0xCCFFFFFF), fontSize: 10.5, fontFamily: IdjFonts.mono, fontFamilyFallback: IdjFonts.monoFallback)),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              height: 36,
              child: Text(
                pl.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: _hovered ? c.accent : c.text,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  height: 1.32,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ChartCard extends StatelessWidget {
  final MusicChart chart;
  final VoidCallback onTap;
  final VoidCallback onPlayFirst;

  const _ChartCard({required this.chart, required this.onTap, required this.onPlayFirst});

  Color _medal(int idx) => switch (idx) {
        0 => const Color(0xFFFFD166),
        1 => const Color(0xFFD0D5DD),
        _ => const Color(0xFFE08E5A),
      };

  @override
  Widget build(BuildContext context) {
    final c = context.idj;
    final cover = chart.covers.firstOrNull ?? '';
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: YMDockSurface(
          radius: 18,
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              Stack(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: cover.isNotEmpty
                        ? Image.network(cover, width: 108, height: 108, fit: BoxFit.cover,
                            gaplessPlayback: true,
                            errorBuilder: (_, _, _) => _ChartFallbackCover(title: chart.name))
                        : _ChartFallbackCover(title: chart.name),
                  ),
                  Positioned(
                    right: 6,
                    bottom: 6,
                    child: GestureDetector(
                      onTap: onPlayFirst,
                      child: Container(
                        width: 30,
                        height: 30,
                        decoration: BoxDecoration(color: c.accent, shape: BoxShape.circle),
                        child: Icon(Icons.play_arrow_rounded, color: c.onAccent, size: 18),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(chart.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: c.text, fontSize: 15.5, fontWeight: FontWeight.w800)),
                        ),
                        const SizedBox(width: 6),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 106),
                          child: Text(
                            chart.pluginName.replaceAll('全平台音乐目录（洛雪伴侣）', '全平台目录'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: c.accent, fontSize: 11, fontWeight: FontWeight.w700),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    ...chart.tracks.take(3).toList().asMap().entries.map((entry) {
                      final i = entry.key;
                      final t = entry.value;
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Row(
                          children: [
                            SizedBox(
                              width: 16,
                              child: Text('${i + 1}',
                                  style: TextStyle(color: _medal(i), fontSize: 12, fontWeight: FontWeight.w800, fontFamily: IdjFonts.mono, fontFamilyFallback: IdjFonts.monoFallback)),
                            ),
                            Expanded(
                              child: Text(
                                '${t.title} - ${t.artist}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: c.secondary, fontSize: 12.2),
                              ),
                            ),
                          ],
                        ),
                      );
                    }),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MusicTrackRowTile extends StatelessWidget {
  final MusicTrack track;
  final int? index;
  final bool active;
  final bool favorited;
  final VoidCallback onTap;
  final VoidCallback? onPlayNext;
  final VoidCallback onToggleFav;

  const _MusicTrackRowTile({
    required this.track,
    this.index,
    required this.active,
    required this.favorited,
    required this.onTap,
    this.onPlayNext,
    required this.onToggleFav,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.idj;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
          decoration: BoxDecoration(
            color: active ? c.accentSoft : Colors.transparent,
            borderRadius: active ? BorderRadius.circular(10) : null,
            border: Border(bottom: BorderSide(color: c.hairline)),
          ),
          child: Row(
            children: [
              if (index != null)
                SizedBox(
                  width: 30,
                  child: Text(
                    '$index',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: active ? c.accent : c.tertiary,
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      fontFamily: IdjFonts.mono, fontFamilyFallback: IdjFonts.monoFallback,
                    ),
                  ),
                ),
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: track.cover.isNotEmpty
                    ? Image.network(track.cover, width: 42, height: 42, fit: BoxFit.cover,
                        gaplessPlayback: true,
                        errorBuilder: (_, _, _) => Container(width: 42, height: 42, color: c.surface))
                    : Container(
                        width: 42,
                        height: 42,
                        color: c.surface,
                        child: Icon(Icons.music_note_rounded, color: c.secondary, size: 18),
                      ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      track.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: active ? c.accent : c.text,
                        fontSize: 14,
                        fontWeight: active ? FontWeight.w700 : FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${track.artist}${track.album.isNotEmpty ? " · ${track.album}" : ""}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: c.secondary, fontSize: 12),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Text(track.platform, style: TextStyle(color: c.tertiary, fontSize: 11.5)),
              if (onPlayNext != null) ...[
                const SizedBox(width: 4),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: '下一首播放',
                  onPressed: onPlayNext,
                  icon: Icon(Icons.playlist_play_rounded, color: c.secondary, size: 19),
                ),
              ],
              const SizedBox(width: 2),
              IconButton(
                visualDensity: VisualDensity.compact,
                onPressed: onToggleFav,
                icon: Icon(
                  favorited ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                  color: favorited ? c.favorite : c.tertiary,
                  size: 18,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _UserInitialAvatar extends StatelessWidget {
  final String text;
  const _UserInitialAvatar({required this.text});

  @override
  Widget build(BuildContext context) {
    final c = context.idj;
    return Container(
      color: c.accentSoft,
      alignment: Alignment.center,
      child: Text(
        text.toUpperCase(),
        style: TextStyle(color: c.accent, fontSize: 18, fontWeight: FontWeight.w900),
      ),
    );
  }
}

class _ChartFallbackCover extends StatelessWidget {
  final String title;
  const _ChartFallbackCover({required this.title});

  @override
  Widget build(BuildContext context) {
    final c = context.idj;
    final ch = title.isNotEmpty ? title.substring(0, 1) : '榜';
    return Container(
      width: 108,
      height: 108,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [c.accent.withValues(alpha: 0.28), const Color(0xFF17171D)],
        ),
      ),
      alignment: Alignment.center,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(ch, style: TextStyle(color: c.accent, fontSize: 32, fontWeight: FontWeight.w900)),
          const SizedBox(height: 2),
          Text('TOP CHART', style: TextStyle(color: c.secondary, fontSize: 9, fontFamily: IdjFonts.mono, fontFamilyFallback: IdjFonts.monoFallback, letterSpacing: 1)),
        ],
      ),
    );
  }
}
