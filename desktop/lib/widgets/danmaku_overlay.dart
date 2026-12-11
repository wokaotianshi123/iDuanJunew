import 'dart:ui' as ui;
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import '../core/models.dart';
import '../theme/idj_theme.dart';

/// High-FPS, collision-free, non-clamping Danmaku engine.
/// - Pre-schedules fixed lanes per layout & item list so comments NEVER jump lanes mid-flight.
/// - Uses smooth Ticker-interpolated media clock anchored to libmpv stream position.
/// - Clips smoothly at viewport bounds with ZERO edge clamping so mini/narrow windows never stall at edges.
class DanmakuOverlay extends StatefulWidget {
  final List<DanmakuItem> items;
  final Player player;
  final double opacity;
  final double fontSize;
  final double topAreaRatio;
  final bool compact;
  final String fontPreset;

  const DanmakuOverlay({
    super.key,
    required this.items,
    required this.player,
    required this.opacity,
    required this.fontSize,
    required this.topAreaRatio,
    this.compact = false,
    this.fontPreset = 'bundled',
  });

  @override
  State<DanmakuOverlay> createState() => _DanmakuOverlayState();
}

class _DanmakuOverlayState extends State<DanmakuOverlay> with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  Duration _lastTickElapsed = Duration.zero;
  double _clockSec = 0.0;
  double _lastSyncedPlayerSec = -1.0;

  // Cached schedule invalidated only when items, viewport size, font size, or top ratio changes
  List<_ScheduledDanmaku> _scheduled = const [];
  List<DanmakuItem>? _scheduledForItems;
  int _scheduledItemCount = -1;
  double _scheduledWidth = 0;
  double _scheduledHeight = 0;
  double _scheduledFontSize = 0;
  String _scheduledFontPreset = '';

  @override
  void initState() {
    super.initState();
    _clockSec = widget.player.state.position.inMilliseconds / 1000.0;
    _lastSyncedPlayerSec = _clockSec;
    _ticker = createTicker(_onTick)..start();
  }

  @override
  void didUpdateWidget(covariant DanmakuOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.items, widget.items) || oldWidget.items.length != widget.items.length) {
      _scheduledForItems = null;
      _clockSec = widget.player.state.position.inMilliseconds / 1000.0;
      _lastSyncedPlayerSec = _clockSec;
    }
  }

  void _onTick(Duration elapsed) {
    if (!mounted) return;
    final dtSec = _lastTickElapsed == Duration.zero
        ? 0.0
        : (elapsed - _lastTickElapsed).inMicroseconds / 1000000.0;
    _lastTickElapsed = elapsed;

    final state = widget.player.state;
    final playerSec = state.position.inMilliseconds / 1000.0;
    final playing = state.playing && !state.buffering;

    // Resync smoothly on seek, episode reset, or >0.35s drift from libmpv position
    if ((playerSec - _lastSyncedPlayerSec).abs() > 0.001) {
      final drift = (playerSec - _clockSec).abs();
      if (drift > 0.35 || !playing) {
        _clockSec = playerSec;
      } else {
        // Gentle pull towards authoritative media position so animations never stutter
        _clockSec += (playerSec - _clockSec) * 0.25;
      }
      _lastSyncedPlayerSec = playerSec;
    }

    if (playing && dtSec > 0 && dtSec < 0.25) {
      final rate = state.rate > 0 ? state.rate : 1.0;
      _clockSec += dtSec * rate;
    }

    if (mounted) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  double get _effectiveFontSize {
    final base = widget.fontSize.clamp(14.0, 30.0);
    return widget.compact ? (base * 0.72).clamp(13.5, 17.5) : base;
  }

  static const _emojiMap = <String, String>{
    '[笑哭]': '😂',
    '[赞]': '👍',
    '[强]': '👍',
    '[捂脸]': '🤦',
    '[大哭]': '😭',
    '[泪奔]': '😭',
    '[流泪]': '😢',
    '[比心]': '🫶',
    '[爱心]': '❤️',
    '[狗头]': '🐶',
    '[玫瑰]': '🌹',
    '[色]': '😍',
    '[爱慕]': '🥰',
    '[呲牙]': '😁',
    '[偷笑]': '🤭',
    '[发怒]': '😠',
    '[惊呆]': '😲',
    '[惊讶]': '😮',
    '[鼓掌]': '👏',
    '[思考]': '🤔',
    '[好的]': '👌',
    '[灵机一动]': '💡',
    '[看]': '👀',
    '[吃瓜]': '🍉',
    '[打call]': '📣',
  };

  static String _formatDanmakuText(String raw) {
    var s = raw.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();
    if (s.contains('[')) {
      s = s.replaceAllMapped(RegExp(r'\[[^\]]{1,6}\]'), (m) => _emojiMap[m.group(0)] ?? m.group(0)!);
    }
    return s;
  }

  void _ensureSchedule(double width, double height) {
    final fontSize = _effectiveFontSize;
    if (identical(_scheduledForItems, widget.items) &&
        _scheduledItemCount == widget.items.length &&
        (_scheduledWidth - width).abs() < 4.0 &&
        (_scheduledHeight - height).abs() < 4.0 &&
        (_scheduledFontSize - fontSize).abs() < 0.2 &&
        _scheduledFontPreset == widget.fontPreset) {
      return;
    }

    _scheduledForItems = widget.items;
    _scheduledItemCount = widget.items.length;
    _scheduledWidth = width;
    _scheduledHeight = height;
    _scheduledFontSize = fontSize;
    _scheduledFontPreset = widget.fontPreset;

    if (widget.items.isEmpty || width < 80 || height < 24) {
      _scheduled = const [];
      return;
    }

    final laneHeight = (fontSize * 1.44).ceilToDouble();
    final maxLanes = (height / laneHeight).floor().clamp(1, widget.compact ? 3 : 7);

    // Copy & sort chronologically so lane scheduler is deterministic and never flickers
    final sorted = List<DanmakuItem>.from(widget.items)
      ..sort((a, b) => a.time.compareTo(b.time));

    final fontFamily = IdjFonts.primarySans(widget.fontPreset);
    final fallbacks = IdjFonts.sansFallback(widget.fontPreset);

    // Scroll speed scales comfortably with viewport width so narrow mini windows stay readable and never crawl
    final baseSpeed = widget.compact
        ? (width / 3.8).clamp(88.0, 128.0)
        : (width / 7.2).clamp(120.0, 195.0);
    final horizontalGap = widget.compact ? 22.0 : 38.0;

    final laneTailClearAt = List<double>.filled(maxLanes, -9999.0);
    final laneExitAt = List<double>.filled(maxLanes, -9999.0);
    final pinnedClearAt = List<double>.filled(maxLanes, -9999.0);

    final out = <_ScheduledDanmaku>[];
    final measurer = TextPainter(textDirection: ui.TextDirection.ltr, maxLines: 1);

    for (final dm in sorted) {
      final cleanText = _formatDanmakuText(dm.text);
      if (cleanText.isEmpty) continue;
      final isHot = dm.likes >= 50;
      final style = TextStyle(
        fontSize: fontSize,
        fontWeight: isHot ? FontWeight.w800 : FontWeight.w700,
        fontFamily: fontFamily,
        fontFamilyFallback: fallbacks,
        height: 1.15,
      );
      measurer.text = TextSpan(text: cleanText, style: style);
      measurer.layout();
      final tw = measurer.width;
      final color = _resolveColor(dm.color, isHot);

      if (dm.mode == 'top' || dm.mode == 'bottom') {
        // Fixed centered danmaku (non-overlapping top slots)
        int chosen = -1;
        for (int l = 0; l < maxLanes; l++) {
          if (dm.time >= pinnedClearAt[l]) {
            chosen = l;
            break;
          }
        }
        if (chosen == -1) continue;
        const dur = 3.8;
        pinnedClearAt[chosen] = dm.time + dur + 0.15;
        out.add(_ScheduledDanmaku(
          text: cleanText,
          color: color,
          isHot: isHot,
          time: dm.time,
          duration: dur,
          lane: chosen,
          topY: chosen * laneHeight + 2.0,
          textWidth: tw,
          speed: 0.0,
          pinned: true,
        ));
        continue;
      }

      // Slightly boost speed for long comments so they don't linger endlessly
      final lenBoost = 1.0 + (tw / width).clamp(0.0, 0.5) * 0.42;
      final speed = baseSpeed * lenBoost;
      final totalDist = width + tw + 16.0;
      final dur = totalDist / speed;
      final timeToEnterFully = (tw + horizontalGap) / speed;
      final timeToReachLeftEdge = width / speed;

      int chosen = -1;
      for (int l = 0; l < maxLanes; l++) {
        // Condition 1: previous comment's tail has fully entered viewport + margin
        // Condition 2: this comment won't overtake previous comment before previous exits left edge
        if (dm.time >= laneTailClearAt[l] && (dm.time + timeToReachLeftEdge) >= laneExitAt[l]) {
          chosen = l;
          break;
        }
      }
      if (chosen == -1) {
        // All lanes busy at this timestamp — drop cleanly instead of overlapping / flying wildly!
        continue;
      }

      laneTailClearAt[chosen] = dm.time + timeToEnterFully;
      laneExitAt[chosen] = dm.time + dur;
      out.add(_ScheduledDanmaku(
        text: cleanText,
        color: color,
        isHot: isHot,
        time: dm.time,
        duration: dur,
        lane: chosen,
        topY: chosen * laneHeight + 2.0,
        textWidth: tw,
        speed: speed,
        pinned: false,
      ));
    }

    _scheduled = out;
  }

  static Color _resolveColor(String hex, bool isHot) {
    final cleaned = hex.trim().replaceFirst('#', '');
    if (cleaned.length == 6) {
      final parsed = int.tryParse(cleaned, radix: 16);
      if (parsed != null) {
        final col = Color(0xFF000000 | parsed);
        if (col == Colors.white && isHot) {
          return const Color(0xFFFFF3B0);
        }
        return col;
      }
    }
    return isHot ? const Color(0xFFFFF3B0) : Colors.white;
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: LayoutBuilder(
        builder: (_, box) {
          final w = box.maxWidth;
          final h = box.maxHeight;
          _ensureSchedule(w, h);
          return ClipRect(
            child: Opacity(
              opacity: widget.opacity.clamp(0.15, 1.0),
              child: CustomPaint(
                size: Size(w, h),
                painter: _DanmakuPainter(
                  entries: _scheduled,
                  nowSec: _clockSec,
                  fontSize: _effectiveFontSize,
                  fontFamily: IdjFonts.primarySans(widget.fontPreset),
                  fontFallback: IdjFonts.sansFallback(widget.fontPreset),
                  compact: widget.compact,
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _ScheduledDanmaku {
  final String text;
  final Color color;
  final bool isHot;
  final double time;
  final double duration;
  final int lane;
  final double topY;
  final double textWidth;
  final double speed;
  final bool pinned;

  const _ScheduledDanmaku({
    required this.text,
    required this.color,
    required this.isHot,
    required this.time,
    required this.duration,
    required this.lane,
    required this.topY,
    required this.textWidth,
    required this.speed,
    required this.pinned,
  });
}

class _DanmakuPainter extends CustomPainter {
  final List<_ScheduledDanmaku> entries;
  final double nowSec;
  final double fontSize;
  final String fontFamily;
  final List<String> fontFallback;
  final bool compact;

  const _DanmakuPainter({
    required this.entries,
    required this.nowSec,
    required this.fontSize,
    required this.fontFamily,
    required this.fontFallback,
    required this.compact,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (entries.isEmpty || size.width <= 0 || size.height <= 0) return;

    // Binary search for first entry that could still be alive (max duration <= 18s)
    int lo = 0;
    int hi = entries.length;
    final cutoff = nowSec - 18.0;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (entries[mid].time < cutoff) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }

    final strokePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = compact ? 2.4 : 3.2
      ..strokeJoin = StrokeJoin.round
      ..color = const Color(0xE0000000);

    final tp = TextPainter(textDirection: ui.TextDirection.ltr, maxLines: 1);

    for (int i = lo; i < entries.length; i++) {
      final e = entries[i];
      if (e.time > nowSec) break;
      final elapsed = nowSec - e.time;
      if (elapsed < 0 || elapsed > e.duration) continue;

      final double x;
      if (e.pinned) {
        x = ((size.width - e.textWidth) * 0.5).clamp(8.0, size.width);
      } else {
        // Pure unclamped linear travel from right edge (+width) off the left edge (-textWidth)!
        x = size.width - elapsed * e.speed;
        if (x + e.textWidth < -2.0 || x > size.width + 2.0) continue;
      }

      if (e.topY + fontSize * 1.3 > size.height) continue;

      final weight = e.isHot ? FontWeight.w800 : FontWeight.w700;

      // 1) Crisp black outline for readability over bright scenes
      tp.text = TextSpan(
        text: e.text,
        style: TextStyle(
          fontSize: fontSize,
          fontWeight: weight,
          fontFamily: fontFamily,
          fontFamilyFallback: fontFallback,
          height: 1.15,
          foreground: strokePaint,
        ),
      );
      tp.layout();
      tp.paint(canvas, Offset(x, e.topY));

      // 2) Crisp filled foreground text
      tp.text = TextSpan(
        text: e.text,
        style: TextStyle(
          fontSize: fontSize,
          fontWeight: weight,
          fontFamily: fontFamily,
          fontFamilyFallback: fontFallback,
          height: 1.15,
          color: e.color,
        ),
      );
      tp.layout();
      tp.paint(canvas, Offset(x, e.topY));
    }
  }

  @override
  bool shouldRepaint(covariant _DanmakuPainter oldDelegate) =>
      oldDelegate.nowSec != nowSec ||
      !identical(oldDelegate.entries, entries) ||
      oldDelegate.fontSize != fontSize ||
      oldDelegate.fontFamily != fontFamily;
}
