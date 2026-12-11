import 'dart:io';
import 'dart:ui';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import '../core/app_controller.dart';
import '../core/models.dart';
import '../theme/doodle_kit.dart';
import '../theme/idj_theme.dart';
import '../theme/motion_kit.dart';
import '../widgets/desktop_chrome.dart';

/// Studio EQ presets applied live through libmpv `af` filter graphs in `AppController`.
const List<({String id, String label, String desc})> kMusicEqPresets = [
  (id: 'flat', label: '原声', desc: '关闭均衡器，直出纯净原声'),
  (id: 'bass', label: '重低音', desc: '增强 60–170Hz 低频下潜与弹性'),
  (id: 'pop', label: '流行', desc: '适度修饰高低频，流行人声更饱满'),
  (id: 'rock', label: '摇滚', desc: '强化鼓点冲击力与吉他高音明度'),
  (id: 'jazz', label: '爵士', desc: '温润中低频与舒缓高频空气感'),
  (id: 'surround', label: '3D环绕', desc: '拓宽立体声场，营造沉浸空间感'),
  (id: 'vocal', label: '人声', desc: '突出中频人声细节，轻降环境底噪'),
];

String musicEqLabel(String id) {
  for (final p in kMusicEqPresets) {
    if (p.id == id) return p.label;
  }
  return '原声';
}

/// Full-bleed global Now Playing overlay opened by tapping the Music Mini Bar anywhere.
/// Shares the exact same `MusicNowPlayingBody` as `MusicScreen` subtab 3 so both entry points
/// are 100% consistent in visuals and capabilities.
class MusicNowPlayingOverlay extends StatelessWidget {
  final AppController ctrl;
  const MusicNowPlayingOverlay({super.key, required this.ctrl});

  @override
  Widget build(BuildContext context) {
    final c = context.idj;
    final cover = ctrl.currentTrack?.cover ?? '';

    return Material(
      color: c.bg,
      child: Stack(
        fit: StackFit.expand,
        children: [
          _AmbientCoverBackdrop(coverUrl: cover),
          Padding(
            padding: EdgeInsets.fromLTRB(
              Platform.isMacOS ? 32 : 28,
              Platform.isMacOS ? 16 : 14,
              28,
              24,
            ),
            child: Column(
              children: [
                // Top window-draggable header bar (safely clear of macOS traffic lights)
                SizedBox(
                  height: 40,
                  child: Padding(
                    padding: EdgeInsets.only(left: Platform.isMacOS ? 60 : 0),
                    child: Row(
                      children: [
                        YMControlSurface(
                          radius: 999,
                          height: 36,
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          tooltip: '收起并返回当前页面 (Esc)',
                          onTap: () => ctrl.setMusicNowPlayingOpen(false),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.keyboard_arrow_down_rounded, color: c.text, size: 20),
                              const SizedBox(width: 4),
                              Text('收起', style: TextStyle(color: c.text, fontSize: 13, fontWeight: FontWeight.w700)),
                            ],
                          ),
                        ),
                        const SizedBox(width: 12),
                        if (ctrl.currentAudioSource.isNotEmpty || ctrl.currentAudioQuality.isNotEmpty)
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
                            decoration: BoxDecoration(
                              color: c.accent.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(color: c.accent.withValues(alpha: 0.35)),
                            ),
                            child: Text(
                              ctrl.currentAudioQuality.isNotEmpty
                                  ? (ctrl.currentAudioSource.isNotEmpty &&
                                          !ctrl.currentAudioQuality.contains(ctrl.currentAudioSource)
                                      ? '${ctrl.currentAudioSource} · ${ctrl.currentAudioQuality}'
                                      : ctrl.currentAudioQuality)
                                  : ctrl.currentAudioSource,
                              style: IdjFonts.monoStyle(
                                color: c.accent,
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        Expanded(
                          child: WindowDragSurface(
                            child: const SizedBox.expand(),
                          ),
                        ),
                        if (ctrl.activeTab != NavTab.music) ...[
                          YMControlSurface(
                            radius: 999,
                            height: 36,
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            onTap: () {
                              ctrl.setMusicNowPlayingOpen(false);
                              ctrl.setTab(NavTab.music);
                            },
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.library_music_rounded, size: 15, color: c.secondary),
                                const SizedBox(width: 6),
                                Text('去音乐馆', style: TextStyle(color: c.text, fontSize: 12.5, fontWeight: FontWeight.w600)),
                              ],
                            ),
                          ),
                        ],
                        if (!Platform.isMacOS) ...[
                          const SizedBox(width: 10),
                          WindowCaptionButtons(ctrl: ctrl),
                        ],
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Expanded(
                  child: MusicNowPlayingBody(ctrl: ctrl, isOverlay: true),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Unified Studio Music Now Playing Stage (used both inside `MusicNowPlayingOverlay` and `MusicScreen` subtab 3).
class MusicNowPlayingBody extends StatefulWidget {
  final AppController ctrl;
  final bool isOverlay;
  final void Function(MusicPlaylist playlist)? onOpenPlaylist;
  final void Function(String title, String subtitle, String cover, List<MusicTrack> tracks)? onOpenCollection;

  const MusicNowPlayingBody({
    super.key,
    required this.ctrl,
    this.isOverlay = false,
    this.onOpenPlaylist,
    this.onOpenCollection,
  });

  @override
  State<MusicNowPlayingBody> createState() => _MusicNowPlayingBodyState();
}

class _MusicNowPlayingBodyState extends State<MusicNowPlayingBody>
    with SingleTickerProviderStateMixin {
  late final AnimationController _vinylCtrl;
  final ScrollController _lyricScrollCtrl = ScrollController();

  int _rightTab = 0; // 0: 歌词, 1: 播放队列, 2: 歌单与典藏
  int _rightTabDir = 1;

  void _selectRightTab(int next) {
    if (next == _rightTab) return;
    setState(() {
      _rightTabDir = next > _rightTab ? 1 : -1;
      _rightTab = next;
    });
  }
  bool _artworkSquareMode = false; // false: 黑胶唱机, true: 高清大封面
  bool _eqPanelOpen = false;
  double? _scrubbingValue;

  // Cached parsed lyrics & scroll keys for reliable auto-centering
  String _cachedRawLrc = '';
  String _cachedRawTrans = '';
  String _cachedTrackUid = '';
  List<(double, String)> _parsedLines = const [];
  Map<int, String> _transMap = const {};
  List<GlobalKey> _lineKeys = const [];
  int _lastScrolledIdx = -1;
  DateTime _manualScrollUntil = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    _vinylCtrl = AnimationController(vsync: this, duration: const Duration(seconds: 20));
    if (widget.ctrl.musicPlaying) _vinylCtrl.repeat();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (!widget.ctrl.musicHubLoaded && !widget.ctrl.loadingMusicHub) {
        widget.ctrl.ensureMusicHubLoaded();
      }
    });
  }

  @override
  void dispose() {
    _vinylCtrl.dispose();
    _lyricScrollCtrl.dispose();
    super.dispose();
  }

  void _syncVinylSpin(bool playing) {
    if (playing && !_vinylCtrl.isAnimating) {
      _vinylCtrl.repeat();
    } else if (!playing && _vinylCtrl.isAnimating) {
      _vinylCtrl.stop();
    }
  }

  void _ensureLyricsParsed(AppController ctrl) {
    final uid = ctrl.currentTrack?.uid ?? '';
    final raw = ctrl.currentLyricsLrc;
    final trans = ctrl.currentLyricsTrans;
    if (uid == _cachedTrackUid && raw == _cachedRawLrc && trans == _cachedRawTrans) {
      return;
    }
    _cachedTrackUid = uid;
    _cachedRawLrc = raw;
    _cachedRawTrans = trans;
    _parsedLines = _parseLrc(raw);
    _transMap = _parseLrcMap(trans);
    _lineKeys = List<GlobalKey>.generate(_parsedLines.length, (_) => GlobalKey());
    _lastScrolledIdx = -1;
    _manualScrollUntil = DateTime.fromMillisecondsSinceEpoch(0);
    if (_lyricScrollCtrl.hasClients) {
      _lyricScrollCtrl.jumpTo(0);
    }
  }

  void _pauseAutoScroll() {
    final wasPaused = DateTime.now().isBefore(_manualScrollUntil);
    _manualScrollUntil = DateTime.now().add(const Duration(seconds: 4));
    if (!wasPaused && mounted) setState(() {});
  }

  void _scrollToActiveLine(int activeIdx, {bool force = false}) {
    if (_rightTab != 0 || _parsedLines.isEmpty) return;
    if (activeIdx < 0 || activeIdx >= _lineKeys.length) return;
    if (!force && activeIdx == _lastScrolledIdx) return;
    if (!force && DateTime.now().isBefore(_manualScrollUntil)) return;

    _lastScrolledIdx = activeIdx;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _rightTab != 0) return;
      if (activeIdx < 0 || activeIdx >= _lineKeys.length) return;
      final ctx = _lineKeys[activeIdx].currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          alignment: 0.38,
          duration: const Duration(milliseconds: 380),
          curve: Curves.easeOutCubic,
        );
      }
    });
  }

  int _computeActiveLineIndex(Duration pos) {
    if (_parsedLines.isEmpty) return -1;
    final posSec = pos.inMilliseconds / 1000.0 + 0.15;
    int idx = 0;
    for (int i = 0; i < _parsedLines.length; i++) {
      if (posSec >= _parsedLines[i].$1) {
        idx = i;
      } else {
        break;
      }
    }
    return idx;
  }

  Future<void> _playPlaylistNow(MusicPlaylist pl) async {
    final ctrl = widget.ctrl;
    if (pl.tracks.isNotEmpty) {
      await ctrl.playMusicTrack(pl.tracks.first, queue: pl.tracks);
      return;
    }
    ctrl.showToast('正在加载歌单「${pl.name}」…');
    final tracks = await ctrl.fetchPlaylistTracks(pl);
    if (!mounted) return;
    if (tracks.isNotEmpty) {
      await ctrl.playMusicTrack(tracks.first, queue: tracks);
    } else {
      ctrl.showToast('该歌单暂无可播放曲目');
    }
  }

  void _openSwitchSourceDialog(BuildContext context, AppController ctrl, MusicTrack track) {
    final c = context.idj;
    final lxSources = ctrl.musicPlugins.where((m) => m.protocol == 'lx').toList();
    showDialog<void>(
      context: context,
      builder: (_) => _DesktopMusicAlternativesDialog(
        ctrl: ctrl,
        track: track,
        lxSources: lxSources,
        colors: c,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.idj;
    final ctrl = widget.ctrl;
    _syncVinylSpin(ctrl.musicPlaying);
    _ensureLyricsParsed(ctrl);

    final track = ctrl.currentTrack;
    final activeIdx = _computeActiveLineIndex(ctrl.musicPosition);
    if (activeIdx >= 0 && activeIdx != _lastScrolledIdx) {
      _scrollToActiveLine(activeIdx);
    }

    final body = Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Left Stage: Artwork + Metadata (Artist/Album) + Scrubber + Transport + EQ + Volume
        SizedBox(
          width: 416,
          child: _buildDeckCard(c, ctrl, track),
        ),
        const SizedBox(width: 26),
        // Right Stage: Segmented Switcher (歌词 / 播放队列 / 歌单与典藏)
        Expanded(
          child: _buildRightStage(c, ctrl, activeIdx),
        ),
      ],
    );

    if (widget.isOverlay) return body;

    // Embedded mode inside MusicScreen subtab 3 gets its own subtle ambient backdrop card
    return ClipRRect(
      borderRadius: BorderRadius.circular(24),
      child: Stack(
        fit: StackFit.expand,
        children: [
          _AmbientCoverBackdrop(coverUrl: track?.cover ?? ''),
          Padding(
            padding: const EdgeInsets.all(18),
            child: body,
          ),
        ],
      ),
    );
  }

  // ==================== Left Deck Card ====================

  Widget _buildDeckCard(IdjColors c, AppController ctrl, MusicTrack? track) {
    final coverUrl = track?.cover ?? '';
    final durMs = ctrl.musicDuration.inMilliseconds;
    final posMs = ctrl.musicPosition.inMilliseconds;
    final progress = _scrubbingValue ?? (durMs > 0 ? (posMs / durMs).clamp(0.0, 1.0) : 0.0);
    final eqActive = ctrl.settings.musicEqPreset != 'flat';
    final playMode = ctrl.settings.musicPlayMode;
    final (modeIcon, modeTip) = switch (playMode) {
      'single' => (Icons.repeat_one_rounded, '单曲循环（点击切换）'),
      'shuffle' => (Icons.shuffle_rounded, '随机播放（点击切换）'),
      _ => (Icons.repeat_rounded, '列表循环（点击切换）'),
    };
    final volIcon = ctrl.musicMuted || ctrl.musicVolume <= 0.01
        ? Icons.volume_off_rounded
        : (ctrl.musicVolume < 0.5 ? Icons.volume_down_rounded : Icons.volume_up_rounded);

    return YMDockSurface(
      radius: 24,
      padding: const EdgeInsets.fromLTRB(22, 16, 22, 18),
      child: LayoutBuilder(
        builder: (context, constraints) {
          return SingleChildScrollView(
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: constraints.maxHeight),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  // Top artwork mode pill switcher
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      _DeckMiniPill(
                        label: '黑胶唱机',
                        icon: Icons.album_rounded,
                        active: !_artworkSquareMode,
                        onTap: () => setState(() => _artworkSquareMode = false),
                      ),
                      const SizedBox(width: 8),
                      _DeckMiniPill(
                        label: '专辑封面',
                        icon: Icons.photo_rounded,
                        active: _artworkSquareMode,
                        onTap: () => setState(() => _artworkSquareMode = true),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),

                  // Artwork Stage (Vinyl Turntable OR High-Res Square Cover)
                  AnimatedSwitcher(
                    duration: const Duration(milliseconds: 260),
                    switchInCurve: Curves.easeOutCubic,
                    child: _artworkSquareMode
                        ? _SquareAlbumArt(
                            key: ValueKey('sq_$coverUrl'),
                            coverUrl: coverUrl,
                            title: track?.title ?? '',
                          )
                        : SizedBox(
                            key: const ValueKey('vinyl'),
                            width: 236,
                            height: 236,
                            child: Stack(
                              alignment: Alignment.center,
                              children: [
                                RotationTransition(
                                  turns: _vinylCtrl,
                                  child: _StudioVinylDisc(coverUrl: coverUrl),
                                ),
                                Positioned(
                                  top: 4,
                                  right: 10,
                                  child: CustomPaint(
                                    size: const Size(58, 138),
                                    painter: _StudioTonearmPainter(playing: ctrl.musicPlaying, color: c.text),
                                  ),
                                ),
                              ],
                            ),
                          ),
                  ),
                  const SizedBox(height: 14),

                  // Song Title + Favorite Heart
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Flexible(
                        child: Text(
                          track?.title ?? '前往「发现」或「歌单」挑一首歌',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: c.text, fontSize: 18.5, fontWeight: FontWeight.w800),
                        ),
                      ),
                      if (track != null) ...[
                        const SizedBox(width: 6),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          tooltip: ctrl.isMusicFavorited(track) ? '移出我喜欢' : '加入我喜欢的音乐',
                          onPressed: () => ctrl.toggleMusicFavorite(track),
                          icon: Icon(
                            ctrl.isMusicFavorited(track) ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                            color: ctrl.isMusicFavorited(track) ? c.favorite : c.secondary,
                            size: 20,
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 6),

                  // Interactive Artist + Album + Source Metadata Chips
                  if (track != null)
                    Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        if (track.artist.trim().isNotEmpty)
                          _MetaChip(
                            icon: Icons.person_outline_rounded,
                            label: track.artist,
                            tooltip: '搜索歌手「${track.artist}」的歌曲',
                            onTap: () => ctrl.jumpToMusicSearch(track.artist),
                          ),
                        if (track.album.trim().isNotEmpty)
                          _MetaChip(
                            icon: Icons.album_outlined,
                            label: track.album,
                            tooltip: '搜索专辑「${track.album}」',
                            onTap: () => ctrl.jumpToMusicSearch(track.album),
                          ),
                        if (ctrl.currentAudioQuality.isNotEmpty)
                          _MetaChip(
                            icon: Icons.high_quality_rounded,
                            label: ctrl.currentAudioQuality,
                            accent: true,
                          ),
                      ],
                    )
                  else
                    Text(
                      '支持 7 档专业音效、滚动双语歌词、队列拖拽排序与歌单直达',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: c.secondary, fontSize: 12),
                    ),
                  const SizedBox(height: 12),

                  // Scrubber Slider
                  SliderTheme(
                    data: SliderThemeData(
                      trackHeight: 3.5,
                      activeTrackColor: c.accent,
                      inactiveTrackColor: c.hairline,
                      thumbColor: c.accent,
                      overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5.5),
                    ),
                    child: Slider(
                      value: progress,
                      onChanged: durMs > 0 ? (v) => setState(() => _scrubbingValue = v) : null,
                      onChangeEnd: durMs > 0
                          ? (v) {
                              setState(() => _scrubbingValue = null);
                              ctrl.musicPlayer.seek(Duration(milliseconds: (v * durMs).round()));
                            }
                          : null,
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          _fmtDur(_scrubbingValue != null
                              ? Duration(milliseconds: (_scrubbingValue! * durMs).round())
                              : ctrl.musicPosition),
                          style: IdjFonts.monoStyle(color: c.tertiary, fontSize: 11.5),
                        ),
                        Text(
                          _fmtDur(ctrl.musicDuration),
                          style: IdjFonts.monoStyle(color: c.tertiary, fontSize: 11.5),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),

                  // Transport Controls (PlayMode · Prev · Play/Pause · Next · EQ)
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      IconButton(
                        tooltip: modeTip,
                        onPressed: ctrl.cycleMusicPlayMode,
                        icon: Icon(
                          modeIcon,
                          color: playMode == 'loop' ? c.secondary : c.accent,
                          size: 21,
                        ),
                      ),
                      IconButton(
                        tooltip: '上一首',
                        onPressed: ctrl.playPrevMusic,
                        icon: Icon(Icons.skip_previous_rounded, color: c.text, size: 28),
                      ),
                      MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          onTap: () => ctrl.musicPlayer.playOrPause(),
                          child: Container(
                            width: 52,
                            height: 52,
                            decoration: BoxDecoration(
                              color: c.accent,
                              shape: BoxShape.circle,
                              boxShadow: [
                                BoxShadow(
                                  color: c.accent.withValues(alpha: 0.34),
                                  blurRadius: 16,
                                  offset: const Offset(0, 4),
                                ),
                              ],
                            ),
                            child: Icon(
                              ctrl.musicPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                              color: c.onAccent,
                              size: 28,
                            ),
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '下一首',
                        onPressed: ctrl.playNextMusic,
                        icon: Icon(Icons.skip_next_rounded, color: c.text, size: 28),
                      ),
                      IconButton(
                        tooltip: '音效均衡器 (${musicEqLabel(ctrl.settings.musicEqPreset)})',
                        onPressed: () => setState(() => _eqPanelOpen = !_eqPanelOpen),
                        icon: Icon(
                          Icons.graphic_eq_rounded,
                          color: (_eqPanelOpen || eqActive) ? c.accent : c.secondary,
                          size: 21,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),

                  // Volume + Quick EQ Trigger Row
                  Row(
                    children: [
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        tooltip: ctrl.musicMuted ? '取消静音' : '静音',
                        onPressed: ctrl.toggleMusicMute,
                        icon: Icon(volIcon, color: c.secondary, size: 18),
                      ),
                      Expanded(
                        child: SliderTheme(
                          data: SliderThemeData(
                            trackHeight: 2.8,
                            activeTrackColor: c.text.withValues(alpha: 0.78),
                            inactiveTrackColor: c.hairline,
                            thumbColor: c.text,
                            overlayShape: const RoundSliderOverlayShape(overlayRadius: 10),
                            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 4.5),
                          ),
                          child: Slider(
                            value: ctrl.musicMuted ? 0.0 : ctrl.musicVolume,
                            onChanged: ctrl.setMusicVolume,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      if (track != null) ...[
                        YMControlSurface(
                          radius: 999,
                          height: 28,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          tooltip: '并行探测可用音源或置顶洛雪音源',
                          onTap: () => _openSwitchSourceDialog(context, ctrl, track),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.swap_horiz_rounded, size: 14, color: c.accent),
                              const SizedBox(width: 4),
                              Text(
                                '换源',
                                style: TextStyle(
                                  color: c.accent,
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 6),
                      ],
                      YMControlSurface(
                        radius: 999,
                        height: 28,
                        focused: _eqPanelOpen || eqActive,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        tooltip: '展开 / 收起音效预设',
                        onTap: () => setState(() => _eqPanelOpen = !_eqPanelOpen),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.tune_rounded, size: 13, color: (_eqPanelOpen || eqActive) ? c.accent : c.secondary),
                            const SizedBox(width: 4),
                            Text(
                              '音效 · ${musicEqLabel(ctrl.settings.musicEqPreset)}',
                              style: TextStyle(
                                color: (_eqPanelOpen || eqActive) ? c.accent : c.secondary,
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),

                  // Expandable Studio EQ Preset Selector
                  AnimatedSize(
                    duration: const Duration(milliseconds: 220),
                    curve: Curves.easeOutCubic,
                    child: _eqPanelOpen
                        ? Padding(
                            padding: const EdgeInsets.only(top: 10),
                            child: Container(
                              width: double.infinity,
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: c.surface.withValues(alpha: 0.85),
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(color: c.hairline),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 6,
                                    children: kMusicEqPresets.map((preset) {
                                      final on = ctrl.settings.musicEqPreset == preset.id;
                                      return YMControlSurface(
                                        radius: 999,
                                        height: 28,
                                        focused: on,
                                        padding: const EdgeInsets.symmetric(horizontal: 10),
                                        tooltip: preset.desc,
                                        onTap: () => ctrl.setMusicEqPreset(preset.id),
                                        child: Center(
                                          widthFactor: 1.0,
                                          child: Text(
                                            preset.label,
                                            style: TextStyle(
                                              color: on ? c.accent : c.secondary,
                                              fontSize: 11.5,
                                              fontWeight: on ? FontWeight.w800 : FontWeight.w600,
                                            ),
                                          ),
                                        ),
                                      );
                                    }).toList(),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    kMusicEqPresets
                                        .firstWhere(
                                          (e) => e.id == ctrl.settings.musicEqPreset,
                                          orElse: () => kMusicEqPresets.first,
                                        )
                                        .desc,
                                    style: TextStyle(color: c.tertiary, fontSize: 11),
                                  ),
                                ],
                              ),
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  // ==================== Right Stage (Lyrics / Queue / Playlists) ====================

  Widget _buildRightStage(IdjColors c, AppController ctrl, int activeIdx) {
    final manualPaused = DateTime.now().isBefore(_manualScrollUntil);
    return YMDockSurface(
      radius: 24,
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Top Mode Switcher Bar — single shared sliding capsule (Mode g)!
          Row(
            children: [
              IdjSlidingCapsuleTabs(
                itemCount: 3,
                selectedIndex: _rightTab,
                height: 34,
                spacing: 8,
                capsuleColor: c.accentSoft,
                capsuleBorderColor: c.accentLine,
                itemBuilder: (idx, active) => switch (idx) {
                  0 => _StageTabPill(
                      label: '同步歌词',
                      icon: Icons.lyrics_rounded,
                      active: active,
                      onTap: () {
                        _selectRightTab(0);
                        _manualScrollUntil = DateTime.fromMillisecondsSinceEpoch(0);
                        _scrollToActiveLine(activeIdx, force: true);
                      },
                    ),
                  1 => _StageTabPill(
                      label: '播放队列 (${ctrl.musicQueue.length})',
                      icon: Icons.queue_music_rounded,
                      active: active,
                      onTap: () => _selectRightTab(1),
                    ),
                  _ => _StageTabPill(
                      label: '歌单与典藏',
                      icon: Icons.library_music_rounded,
                      active: active,
                      onTap: () {
                        _selectRightTab(2);
                        if (!ctrl.musicHubLoaded) ctrl.ensureMusicHubLoaded();
                      },
                    ),
                },
              ),
              const Spacer(),
              if (_rightTab == 0 && manualPaused && _parsedLines.isNotEmpty)
                YMControlSurface(
                  radius: 999,
                  height: 30,
                  focused: true,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  onTap: () {
                    setState(() => _manualScrollUntil = DateTime.fromMillisecondsSinceEpoch(0));
                    _scrollToActiveLine(activeIdx, force: true);
                  },
                  child: Center(
                    widthFactor: 1.0,
                    child: Text('回到当前句', style: TextStyle(color: c.accent, fontSize: 12, fontWeight: FontWeight.w700)),
                  ),
                )
              else if (_rightTab == 0 && ctrl.currentLyricsSource.isNotEmpty)
                Text(
                  '词源：${ctrl.currentLyricsSource}',
                  style: IdjFonts.monoStyle(color: c.tertiary, fontSize: 11.5),
                ),
              if (_rightTab == 1) ...[
                YMControlSurface(
                  radius: 999,
                  height: 30,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  onTap: () => setState(() => _rightTab = 0),
                  child: Center(
                    widthFactor: 1.0,
                    child: Text('切回歌词', style: TextStyle(color: c.accent, fontSize: 12, fontWeight: FontWeight.w700)),
                  ),
                ),
                if (ctrl.musicQueue.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  YMControlSurface(
                    radius: 999,
                    height: 30,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    tooltip: '清空当前播放队列',
                    onTap: ctrl.clearMusicQueue,
                    child: Center(
                      widthFactor: 1.0,
                      child: Text('清空', style: TextStyle(color: c.secondary, fontSize: 12, fontWeight: FontWeight.w600)),
                    ),
                  ),
                ],
              ],
            ],
          ),
          const SizedBox(height: 12),
          Divider(color: c.hairline, height: 1),
          const SizedBox(height: 8),
          Expanded(
            child: IdjDirectionalSwitcher(
              direction: _rightTabDir,
              duration: IdjMotion.capsule,
              child: switch (_rightTab) {
                0 => _buildLyricsPane(c, ctrl, activeIdx),
                1 => _buildQueuePane(c, ctrl),
                _ => _buildPlaylistsPane(c, ctrl),
              },
            ),
          ),
        ],
      ),
    );
  }

  // ==================== Right Tab 0: Auto-Scrolling Synced Lyrics ====================

  Widget _buildLyricsPane(IdjColors c, AppController ctrl, int activeIdx) {
    if (_parsedLines.isEmpty) {
      return Center(
        key: const ValueKey('lyrics_empty'),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(color: c.accentSoft, shape: BoxShape.circle),
                child: Icon(Icons.music_note_rounded, color: c.accent, size: 28),
              ),
              const SizedBox(height: 14),
              Text('逐句自动滚动歌词', style: TextStyle(color: c.text, fontSize: 18, fontWeight: FontWeight.w800)),
              const SizedBox(height: 8),
              Text(
                ctrl.currentTrack == null
                    ? '播放歌曲后将自动匹配原生音源或 LRCLIB 双语歌词，点击任意歌词即可精确跳转进度。'
                    : '正在匹配同步歌词，或当前曲目为纯音乐；可点击上方切换「播放队列」或「歌单与典藏」。',
                textAlign: TextAlign.center,
                style: TextStyle(color: c.secondary, fontSize: 13.5, height: 1.65),
              ),
            ],
          ),
        ),
      );
    }

    return Listener(
      key: ValueKey('lyrics_${ctrl.currentTrack?.uid ?? ""}'),
      onPointerSignal: (sig) {
        if (sig is PointerScrollEvent) _pauseAutoScroll();
      },
      child: NotificationListener<ScrollStartNotification>(
        onNotification: (n) {
          if (n.dragDetails != null) _pauseAutoScroll();
          return false;
        },
        child: ShaderMask(
          shaderCallback: (bounds) => const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Colors.transparent,
              Colors.white,
              Colors.white,
              Colors.transparent,
            ],
            stops: [0.0, 0.04, 0.90, 1.0],
          ).createShader(bounds),
          blendMode: BlendMode.dstIn,
          child: SingleChildScrollView(
            controller: _lyricScrollCtrl,
            padding: const EdgeInsets.fromLTRB(8, 36, 8, 140),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: List.generate(_parsedLines.length, (i) {
                final item = _parsedLines[i];
                final on = i == activeIdx;
                final trans = _transMap[item.$1.round()];
                return MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      final targetMs = (item.$1 * 1000).round().clamp(0, ctrl.musicDuration.inMilliseconds > 0 ? ctrl.musicDuration.inMilliseconds : 1 << 30);
                      ctrl.musicPlayer.seek(Duration(milliseconds: targetMs));
                      setState(() => _manualScrollUntil = DateTime.fromMillisecondsSinceEpoch(0));
                      _scrollToActiveLine(i, force: true);
                    },
                    child: Container(
                      key: _lineKeys[i],
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
                      decoration: BoxDecoration(
                        color: on ? c.accent.withValues(alpha: 0.08) : Colors.transparent,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          AnimatedDefaultTextStyle(
                            duration: const Duration(milliseconds: 220),
                            curve: Curves.easeOutCubic,
                            style: TextStyle(
                              fontFamily: IdjFonts.primarySans(ctrl.settings.fontPreset),
                              fontFamilyFallback: IdjFonts.sansFallback(ctrl.settings.fontPreset),
                              color: on ? c.accent : c.secondary.withValues(alpha: 0.68),
                              fontSize: on ? 22 : 16,
                              fontWeight: on ? FontWeight.w800 : FontWeight.w500,
                              height: 1.42,
                            ),
                            child: Text(item.$2),
                          ),
                          if (trans != null && trans.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(top: 4),
                              child: AnimatedDefaultTextStyle(
                                duration: const Duration(milliseconds: 220),
                                style: TextStyle(
                                  fontFamily: IdjFonts.primarySans(ctrl.settings.fontPreset),
                                  fontFamilyFallback: IdjFonts.sansFallback(ctrl.settings.fontPreset),
                                  color: on ? c.text.withValues(alpha: 0.88) : c.tertiary,
                                  fontSize: on ? 14 : 12.5,
                                  height: 1.38,
                                ),
                                child: Text(trans),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                );
              }),
            ),
          ),
        ),
      ),
    );
  }

  // ==================== Right Tab 1: Rich Interactive Play Queue ====================

  Widget _buildQueuePane(IdjColors c, AppController ctrl) {
    final queue = ctrl.musicQueue;
    if (queue.isEmpty) {
      return Center(
        key: const ValueKey('queue_empty'),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.queue_music_rounded, color: c.tertiary, size: 36),
            const SizedBox(height: 10),
            Text('当前播放队列为空', style: TextStyle(color: c.secondary, fontSize: 14, fontWeight: FontWeight.w600)),
            const SizedBox(height: 4),
            Text('切到「歌单与典藏」或「发现」点击任意歌曲即可加入队列', style: TextStyle(color: c.tertiary, fontSize: 12)),
          ],
        ),
      );
    }

    return Column(
      key: const ValueKey('queue_list'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 8, left: 4),
          child: Text(
            '拖拽左侧手柄可调整播放顺序 · 点击右侧可设为下一首、收藏或移除',
            style: TextStyle(color: c.tertiary, fontSize: 11.5),
          ),
        ),
        Expanded(
          child: ReorderableListView.builder(
            buildDefaultDragHandles: false,
            itemCount: queue.length,
            onReorderItem: (oldIndex, newIndex) => ctrl.reorderMusicQueue(oldIndex, newIndex),
            proxyDecorator: (child, index, animation) => Material(
              color: Colors.transparent,
              elevation: 6,
              borderRadius: BorderRadius.circular(12),
              child: child,
            ),
            itemBuilder: (_, i) {
              final t = queue[i];
              final on = ctrl.currentTrack?.uid == t.uid;
              final fav = ctrl.isMusicFavorited(t);
              return Container(
                key: ValueKey('q_${t.uid}_$i'),
                margin: const EdgeInsets.only(bottom: 4),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
                decoration: BoxDecoration(
                  color: on ? c.accent.withValues(alpha: 0.13) : c.surface.withValues(alpha: 0.42),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: on ? c.accent.withValues(alpha: 0.35) : c.hairline.withValues(alpha: 0.6)),
                ),
                child: Row(
                  children: [
                    ReorderableDragStartListener(
                      index: i,
                      child: MouseRegion(
                        cursor: SystemMouseCursors.grab,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                          child: Icon(Icons.drag_indicator_rounded, color: c.tertiary, size: 17),
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 26,
                      child: Center(
                        child: on
                            ? YMCrayonWave(active: ctrl.musicPlaying, width: 18, height: 11)
                            : Text(
                                '${i + 1}',
                                style: IdjFonts.monoStyle(color: c.tertiary, fontSize: 11.5, fontWeight: FontWeight.w600),
                              ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    // Track Cover Thumbnail
                    ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: t.cover.isNotEmpty
                          ? Image.network(
                              t.cover,
                              width: 38,
                              height: 38,
                              fit: BoxFit.cover,
                              gaplessPlayback: true,
                              errorBuilder: (_, _, _) => _MiniCoverFallback(title: t.title),
                            )
                          : _MiniCoverFallback(title: t.title),
                    ),
                    const SizedBox(width: 10),
                    // Track Title + Artist · Album
                    Expanded(
                      child: MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => ctrl.playMusicTrack(t),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                t.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: on ? c.accent : c.text,
                                  fontSize: 13.5,
                                  fontWeight: on ? FontWeight.w800 : FontWeight.w600,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '${t.artist}${t.album.isNotEmpty ? " · ${t.album}" : ""}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: c.secondary, fontSize: 11.5),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    if (!on)
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        tooltip: '下一首播放',
                        onPressed: () => ctrl.playTrackNextInQueue(t),
                        icon: Icon(Icons.playlist_play_rounded, color: c.secondary, size: 19),
                      ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: fav ? '移出我喜欢' : '收藏歌曲',
                      onPressed: () => ctrl.toggleMusicFavorite(t),
                      icon: Icon(
                        fav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                        color: fav ? c.favorite : c.tertiary,
                        size: 16.5,
                      ),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: '从队列移除',
                      onPressed: () => ctrl.removeFromMusicQueue(i),
                      icon: Icon(Icons.close_rounded, color: c.tertiary, size: 17),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  // ==================== Right Tab 2: Quick Playlists & Favorites ====================

  Widget _buildPlaylistsPane(IdjColors c, AppController ctrl) {
    final allPlaylists = [
      ...ctrl.musicCloudPlaylists,
      ...ctrl.musicPlaylists,
    ];
    return ListView(
      key: const ValueKey('playlists_pane'),
      padding: const EdgeInsets.only(bottom: 24),
      children: [
        // Quick Personal Cards
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            _QuickCollectionCard(
              icon: Icons.favorite_rounded,
              iconColor: c.favorite,
              title: '我喜欢的音乐',
              subtitle: '${ctrl.musicFavorites.length} 首典藏',
              onTap: () {
                if (ctrl.musicFavorites.isEmpty) {
                  ctrl.showToast('尚未收藏歌曲，点 ♥ 即可加入');
                } else {
                  ctrl.playMusicTrack(ctrl.musicFavorites.first, queue: ctrl.musicFavorites);
                }
              },
            ),
            _QuickCollectionCard(
              icon: Icons.auto_awesome_rounded,
              iconColor: c.accent,
              title: '每日推荐',
              subtitle: ctrl.musicDailyTracks.isNotEmpty ? '${ctrl.musicDailyTracks.length} 首精选' : '加载中或待导入音源',
              onTap: () {
                if (ctrl.musicDailyTracks.isNotEmpty) {
                  ctrl.playMusicTrack(ctrl.musicDailyTracks.first, queue: ctrl.musicDailyTracks);
                } else {
                  ctrl.ensureMusicHubLoaded(force: true);
                }
              },
            ),
            _QuickCollectionCard(
              icon: Icons.radio_rounded,
              iconColor: c.accentWarm,
              title: ctrl.musicFmLabel,
              subtitle: ctrl.musicFmTracks.isNotEmpty ? '${ctrl.musicFmTracks.length} 首漫游' : '私人频段',
              onTap: () {
                if (ctrl.musicFmTracks.isNotEmpty) {
                  ctrl.playMusicTrack(ctrl.musicFmTracks.first, queue: ctrl.musicFmTracks);
                } else {
                  ctrl.ensureMusicHubLoaded(force: true);
                }
              },
            ),
          ],
        ),
        const SizedBox(height: 18),
        Row(
          children: [
            Text('精选与云端歌单', style: TextStyle(color: c.text, fontSize: 14, fontWeight: FontWeight.w800)),
            const SizedBox(width: 8),
            Text('${allPlaylists.length} 个', style: IdjFonts.monoStyle(color: c.tertiary, fontSize: 11.5)),
            const Spacer(),
            YMAsyncButton(
              label: '刷新',
              loadingLabel: '刷新中…',
              height: 26,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              loading: ctrl.loadingMusicHub,
              onPressed: () => ctrl.ensureMusicHubLoaded(force: true),
            ),
          ],
        ),
        const SizedBox(height: 10),
        if (allPlaylists.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 28),
            child: Center(
              child: Text(
                ctrl.loadingMusicHub ? '正在拉取歌单列表…' : '暂无歌单，可在「音乐 -> 音源」导入音乐插件',
                style: TextStyle(color: c.secondary, fontSize: 13),
              ),
            ),
          )
        else
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: allPlaylists.length.clamp(0, 18),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 2,
              crossAxisSpacing: 10,
              mainAxisSpacing: 10,
              mainAxisExtent: 64,
            ),
            itemBuilder: (_, i) {
              final pl = allPlaylists[i];
              return MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  onTap: () => _playPlaylistNow(pl),
                  child: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: c.surface.withValues(alpha: 0.6),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: c.hairline),
                    ),
                    child: Row(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: pl.cover.isNotEmpty
                              ? Image.network(
                                  pl.cover,
                                  width: 46,
                                  height: 46,
                                  fit: BoxFit.cover,
                                  gaplessPlayback: true,
                                  errorBuilder: (_, _, _) => _MiniCoverFallback(title: pl.name, size: 46),
                                )
                              : _MiniCoverFallback(title: pl.name, size: 46),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                pl.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: c.text, fontSize: 13, fontWeight: FontWeight.w700),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '${pl.pluginName}${pl.playCountText.isNotEmpty ? " · ${pl.playCountText}" : ""}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: c.secondary, fontSize: 11),
                              ),
                            ],
                          ),
                        ),
                        Icon(Icons.play_circle_outline_rounded, color: c.accent, size: 20),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
      ],
    );
  }

  // ==================== LRC Multi-Timestamp Parser ====================

  String _fmtDur(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  /// Parses standard LRC, multi-timestamp chorus lines (`[00:12.34][01:42.50]text`),
  /// and millisecond LRC (`[00:12.345]`), then sorts chronologically.
  List<(double, String)> _parseLrc(String raw) {
    if (raw.trim().isEmpty) return const [];
    final out = <(double, String)>[];
    final tagRe = RegExp(r'\[(\d{1,3}):(\d{1,2})(?:[\.:](\d{1,3}))?\]');
    for (final rawLine in raw.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      final matches = tagRe.allMatches(line).toList();
      if (matches.isEmpty) continue;
      final text = line.replaceAll(tagRe, '').trim();
      if (text.isEmpty) continue;
      for (final m in matches) {
        final min = int.tryParse(m.group(1) ?? '') ?? 0;
        final sec = int.tryParse(m.group(2) ?? '') ?? 0;
        final fracStr = m.group(3) ?? '';
        double frac = 0.0;
        if (fracStr.length == 1) {
          frac = (int.tryParse(fracStr) ?? 0) / 10.0;
        } else if (fracStr.length == 2) {
          frac = (int.tryParse(fracStr) ?? 0) / 100.0;
        } else if (fracStr.length >= 3) {
          frac = (int.tryParse(fracStr.substring(0, 3)) ?? 0) / 1000.0;
        }
        out.add((min * 60.0 + sec + frac, text));
      }
    }
    out.sort((a, b) => a.$1.compareTo(b.$1));
    return out;
  }

  Map<int, String> _parseLrcMap(String raw) {
    final out = <int, String>{};
    for (final item in _parseLrc(raw)) {
      out[item.$1.round()] = item.$2;
    }
    return out;
  }
}

// ==================== Visual Sub-Widgets ====================

class _AmbientCoverBackdrop extends StatelessWidget {
  final String coverUrl;
  const _AmbientCoverBackdrop({required this.coverUrl});

  @override
  Widget build(BuildContext context) {
    final c = context.idj;
    return IgnorePointer(
      child: Stack(
        fit: StackFit.expand,
        children: [
          Container(color: c.bg),
          if (coverUrl.isNotEmpty)
            ImageFiltered(
              imageFilter: ImageFilter.blur(sigmaX: 54, sigmaY: 54),
              child: Opacity(
                opacity: 0.28,
                child: Image.network(
                  coverUrl,
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                  errorBuilder: (_, _, _) => const SizedBox.shrink(),
                ),
              ),
            ),
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: RadialGradient(
                center: const Alignment(-0.45, -0.2),
                radius: 1.15,
                colors: [
                  c.accent.withValues(alpha: coverUrl.isEmpty ? 0.08 : 0.05),
                  c.bg.withValues(alpha: 0.72),
                  c.bg.withValues(alpha: 0.94),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DeckMiniPill extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool active;
  final VoidCallback onTap;

  const _DeckMiniPill({
    required this.label,
    required this.icon,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.idj;
    return YMControlSurface(
      radius: 999,
      height: 28,
      focused: active,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      onTap: onTap,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13.5, color: active ? c.accent : c.secondary),
          const SizedBox(width: 5),
          Text(
            label,
            style: TextStyle(
              color: active ? c.accent : c.secondary,
              fontSize: 11.5,
              fontWeight: active ? FontWeight.w800 : FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

class _StageTabPill extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool active;
  final VoidCallback onTap;

  const _StageTabPill({
    required this.label,
    required this.icon,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.idj;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          height: 34,
          padding: const EdgeInsets.symmetric(horizontal: 13),
          alignment: Alignment.center,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: active ? c.accent : c.secondary),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  color: active ? c.accent : c.text,
                  fontSize: 12.5,
                  fontWeight: active ? FontWeight.w800 : FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MetaChip extends StatelessWidget {
  final IconData icon;
  final String label;
  final String? tooltip;
  final bool accent;
  final VoidCallback? onTap;

  const _MetaChip({
    required this.icon,
    required this.label,
    this.tooltip,
    this.accent = false,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.idj;
    final chip = Container(
      constraints: BoxConstraints(maxWidth: accent ? 310 : 185),
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(
        color: accent ? c.accent.withValues(alpha: 0.14) : c.surface.withValues(alpha: 0.8),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: accent ? c.accent.withValues(alpha: 0.35) : c.hairline),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: accent ? c.accent : c.secondary),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: accent ? c.accent : c.secondary,
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
    if (onTap == null) return chip;
    final interactive = MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(onTap: onTap, child: chip),
    );
    return tooltip != null ? Tooltip(message: tooltip!, child: interactive) : interactive;
  }
}

class _SquareAlbumArt extends StatelessWidget {
  final String coverUrl;
  final String title;
  const _SquareAlbumArt({super.key, required this.coverUrl, required this.title});

  @override
  Widget build(BuildContext context) {
    final c = context.idj;
    return Container(
      width: 236,
      height: 236,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: c.hairline, width: 1.5),
        boxShadow: const [BoxShadow(color: Color(0x66000000), blurRadius: 28, offset: Offset(0, 14))],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(19),
        child: coverUrl.isNotEmpty
            ? Image.network(
                coverUrl,
                width: 236,
                height: 236,
                fit: BoxFit.cover,
                gaplessPlayback: true,
                errorBuilder: (_, _, _) => _LargeCoverFallback(title: title),
              )
            : _LargeCoverFallback(title: title),
      ),
    );
  }
}

class _LargeCoverFallback extends StatelessWidget {
  final String title;
  const _LargeCoverFallback({required this.title});

  @override
  Widget build(BuildContext context) {
    final c = context.idj;
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [c.accent.withValues(alpha: 0.24), const Color(0xFF141519)],
        ),
      ),
      alignment: Alignment.center,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.music_note_rounded, color: c.accent, size: 54),
          if (title.isNotEmpty) ...[
            const SizedBox(height: 10),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 18),
              child: Text(
                title,
                maxLines: 2,
                textAlign: TextAlign.center,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: c.text.withValues(alpha: 0.85), fontSize: 13.5, fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _MiniCoverFallback extends StatelessWidget {
  final String title;
  final double size;
  const _MiniCoverFallback({required this.title, this.size = 38});

  @override
  Widget build(BuildContext context) {
    final c = context.idj;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [c.accent.withValues(alpha: 0.22), c.surface],
        ),
      ),
      alignment: Alignment.center,
      child: Icon(Icons.music_note_rounded, color: c.accent, size: size * 0.45),
    );
  }
}

class _QuickCollectionCard extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  const _QuickCollectionCard({
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.idj;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          width: 178,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
          decoration: BoxDecoration(
            color: c.surface.withValues(alpha: 0.72),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: c.hairline),
          ),
          child: Row(
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: iconColor.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, color: iconColor, size: 19),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: c.text, fontSize: 13, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 2),
                    Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: c.secondary, fontSize: 11)),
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

class _StudioVinylDisc extends StatelessWidget {
  final String coverUrl;
  const _StudioVinylDisc({required this.coverUrl});

  @override
  Widget build(BuildContext context) {
    final c = context.idj;
    return Container(
      width: 218,
      height: 218,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: const RadialGradient(
          colors: [Color(0xFF26262C), Color(0xFF0E0E12), Color(0xFF1F1F24), Color(0xFF0A0A0D)],
          stops: [0.35, 0.55, 0.78, 1.0],
        ),
        border: Border.all(color: c.hairline, width: 1.5),
        boxShadow: const [BoxShadow(color: Color(0x66000000), blurRadius: 24, offset: Offset(0, 12))],
      ),
      alignment: Alignment.center,
      child: Container(
        width: 102,
        height: 102,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: Colors.black, width: 3),
        ),
        child: ClipOval(
          child: coverUrl.isNotEmpty
              ? Image.network(
                  coverUrl,
                  width: 96,
                  height: 96,
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                  errorBuilder: (_, _, _) => Container(
                    width: 96,
                    height: 96,
                    color: c.surface,
                    child: Icon(Icons.music_note_rounded, color: c.accent, size: 36),
                  ),
                )
              : Container(
                  width: 96,
                  height: 96,
                  color: c.surface,
                  child: Icon(Icons.music_note_rounded, color: c.accent, size: 36),
                ),
        ),
      ),
    );
  }
}

class _StudioTonearmPainter extends CustomPainter {
  final bool playing;
  final Color color;
  const _StudioTonearmPainter({required this.playing, required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.translate(size.width * 0.72, 14);
    canvas.rotate(playing ? 0.14 : -0.10);
    final arm = Paint()
      ..color = color.withValues(alpha: 0.82)
      ..strokeWidth = 3.2
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    final path = Path()
      ..moveTo(0, 0)
      ..lineTo(-8, 68)
      ..lineTo(-18, 96);
    canvas.drawPath(path, arm);
    canvas.drawCircle(Offset.zero, 8, Paint()..color = color.withValues(alpha: 0.92));
    canvas.drawCircle(const Offset(-18, 96), 4.5, Paint()..color = const Color(0xFFC8F542));
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _StudioTonearmPainter old) =>
      old.playing != playing || old.color != color;
}

class _DesktopMusicAlternativesDialog extends StatefulWidget {
  final AppController ctrl;
  final MusicTrack track;
  final List<MusicPluginConfig> lxSources;
  final IdjColors colors;

  const _DesktopMusicAlternativesDialog({
    required this.ctrl,
    required this.track,
    required this.lxSources,
    required this.colors,
  });

  @override
  State<_DesktopMusicAlternativesDialog> createState() =>
      _DesktopMusicAlternativesDialogState();
}

class _DesktopMusicAlternativesDialogState
    extends State<_DesktopMusicAlternativesDialog> {
  bool _loading = true;
  List<Map<String, dynamic>> _alts = const [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final list = await widget.ctrl.fetchMusicAlternatives(widget.track);
    if (!mounted) return;
    setState(() {
      _alts = list;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.colors;
    final topLxId = widget.lxSources.where((m) => m.enabled).firstOrNull?.id;
    return Dialog(
      backgroundColor: Colors.transparent,
      child: YMDockSurface(
        radius: 22,
        padding: const EdgeInsets.all(22),
        child: SizedBox(
          width: 520,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.swap_horiz_rounded, color: c.accent, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '换源 · 音源切换',
                          style: TextStyle(color: c.text, fontSize: 16, fontWeight: FontWeight.w800),
                        ),
                        Text(
                          '${widget.track.title} — ${widget.track.artist}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: c.secondary, fontSize: 11.5),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    onPressed: () => Navigator.of(context).pop(),
                    icon: Icon(Icons.close_rounded, color: c.secondary, size: 19),
                  ),
                ],
              ),
              if (widget.lxSources.isNotEmpty) ...[
                const SizedBox(height: 14),
                Text(
                  '快捷切换洛雪音源（点选即启用并置顶重解）',
                  style: TextStyle(color: c.secondary, fontSize: 11.5, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: widget.lxSources.map((lx) {
                    final isTop = lx.id == topLxId;
                    return YMControlSurface(
                      radius: 999,
                      height: 30,
                      focused: isTop,
                      padding: const EdgeInsets.symmetric(horizontal: 11),
                      onTap: () async {
                        Navigator.of(context).pop();
                        await widget.ctrl.promoteAndResolveMusicSource(lx.id, lx.name);
                      },
                      child: Text(
                        isTop ? '★ ${lx.name}' : (lx.enabled ? lx.name : '${lx.name}（停用）'),
                        style: TextStyle(
                          color: isTop ? c.accent : (lx.enabled ? c.text : c.tertiary),
                          fontSize: 12,
                          fontWeight: isTop ? FontWeight.w700 : FontWeight.w500,
                        ),
                      ),
                    );
                  }).toList(),
                ),
              ],
              const SizedBox(height: 14),
              Text(
                '本曲可用直连线路',
                style: TextStyle(color: c.secondary, fontSize: 11.5, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 8),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 280),
                child: _loading
                    ? Padding(
                        padding: const EdgeInsets.symmetric(vertical: 28),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                            const SizedBox(width: 10),
                            Text('正在并行检索全部已启用音源…', style: TextStyle(color: c.secondary, fontSize: 13)),
                          ],
                        ),
                      )
                    : _alts.isEmpty
                        ? Padding(
                            padding: const EdgeInsets.symmetric(vertical: 24),
                            child: Center(
                              child: Text(
                                '暂未匹配到其他可播线路，可点上方切换洛雪音源或在「音源」页导入更多插件',
                                style: TextStyle(color: c.secondary, fontSize: 12.5),
                              ),
                            ),
                          )
                        : ListView.separated(
                            shrinkWrap: true,
                            itemCount: _alts.length,
                            separatorBuilder: (_, _) => const SizedBox(height: 8),
                            itemBuilder: (_, idx) {
                              final alt = _alts[idx];
                              final label = (alt['sourceLabel'] ?? '').toString();
                              final quality = (alt['quality'] ?? '').toString();
                              final ent = (alt['entitlement'] ?? 'full').toString();
                              return YMControlSurface(
                                radius: 12,
                                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                onTap: () async {
                                  Navigator.of(context).pop();
                                  await widget.ctrl.switchMusicToAlternative(alt);
                                },
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            '$label · $quality',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: c.text,
                                              fontSize: 13,
                                              fontWeight: FontWeight.w700,
                                            ),
                                          ),
                                          Text(
                                            '${alt['title'] ?? widget.track.title} — ${alt['artist'] ?? widget.track.artist}',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(color: c.secondary, fontSize: 11.5),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Text(
                                      ent == 'full' ? '完整' : '试听',
                                      style: TextStyle(
                                        color: c.accent,
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
