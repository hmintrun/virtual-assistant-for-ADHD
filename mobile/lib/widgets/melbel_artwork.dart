import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/theme.dart';
import '../services/melbel_sound_service.dart';

/// Metadata for a high-resolution transparent PNG illustration from the Melbel asset pack.
class MelbelAssetSpec {
  final String path;
  final Size pixels;
  final Rect content;

  const MelbelAssetSpec(this.path, this.pixels, this.content);
}

/// Asset specifications exported verbatim from `MELBEL-ASSETS-NO-SKINS`.
abstract final class MelbelAssets {
  static const summaryCatChecklist = MelbelAssetSpec(
    'assets/melbel/summary/cat_checklist.png',
    Size(1536, 1024),
    Rect.fromLTRB(233, 155, 1301, 867),
  );
  static const summaryColorSwatches = MelbelAssetSpec(
    'assets/melbel/summary/color_swatches.png',
    Size(1312, 1199),
    Rect.fromLTRB(222, 166, 1039, 1042),
  );
  static const summaryTargetChecklist = MelbelAssetSpec(
    'assets/melbel/summary/target_checklist.png',
    Size(1312, 1199),
    Rect.fromLTRB(222, 233, 1056, 969),
  );
  static const sharedCalendar = MelbelAssetSpec(
    'assets/melbel/shared/calendar.png',
    Size(1536, 1024),
    Rect.fromLTRB(332, 173, 1182, 865),
  );
  static const sharedAlarmClock = MelbelAssetSpec(
    'assets/melbel/shared/alarm_clock.png',
    Size(1247, 1261),
    Rect.fromLTRB(270, 150, 983, 1056),
  );
  static const diaryCatPodium = MelbelAssetSpec(
    'assets/melbel/diary/cat_podium.png',
    Size(1536, 1024),
    Rect.fromLTRB(281, 141, 1255, 913),
  );
  static const String wavingMascot = 'assets/melbel/shared/melbel_waving.png';
  static const String avatarFrame = 'assets/melbel/shared/avatar_frame.png';
  static const String catInBox = 'assets/melbel/shared/cat_in_box.png';
  static const String calendarCat = 'assets/melbel/shared/calendar_cat.png';
  static const String clockAndCat = 'assets/melbel/shared/clock_and_cat.png';
}

/// Displays a transparent PNG illustration cropped tightly to its visible [asset.content]
/// using DPR-aware decoding and [RepaintBoundary] so theme switches stay instant.
///
/// Supports non-blocking press squish, GPU-composited spring bounce, sparkles, and
/// gentle haptic/meow cues on tap even when nested inside parent tappable cards.
class MelbelArtwork extends StatefulWidget {
  const MelbelArtwork({
    super.key,
    required this.asset,
    required this.width,
    required this.height,
    this.semanticLabel,
    this.interactive = true,
    this.onTap,
    this.playMeowOnTap,
    this.showReactionCue,
  });

  final MelbelAssetSpec asset;
  final double width;
  final double height;
  final String? semanticLabel;
  final bool interactive;
  final VoidCallback? onTap;
  final bool? playMeowOnTap;
  final bool? showReactionCue;

  @override
  State<MelbelArtwork> createState() => MelbelArtworkState();
}

class MelbelArtworkState extends State<MelbelArtwork>
    with TickerProviderStateMixin {
  late final AnimationController _bounce = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 480),
  );
  late final AnimationController _sparkles = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 650),
  );

  bool _pressed = false;
  bool _showCue = false;
  int _tapSeed = 0;
  Offset? _pointerDownPos;
  Timer? _cueTimer;

  bool get _isCatAsset =>
      identical(widget.asset, MelbelAssets.diaryCatPodium) ||
      identical(widget.asset, MelbelAssets.summaryCatChecklist) ||
      widget.asset.path == MelbelAssets.diaryCatPodium.path ||
      widget.asset.path == MelbelAssets.summaryCatChecklist.path;

  @override
  void dispose() {
    _cueTimer?.cancel();
    _bounce.dispose();
    _sparkles.dispose();
    super.dispose();
  }

  /// Triggers MelbelArtwork's tap spring bounce and sparkle animation.
  void triggerTapAnimation() {
    if (!widget.interactive || !mounted) return;
    _tapSeed++;
    final isCat = _isCatAsset;
    if (isCat) {
      HapticFeedback.lightImpact();
    } else {
      HapticFeedback.selectionClick();
    }
    if (widget.playMeowOnTap ?? isCat) {
      unawaited(MelbelSoundService.instance.playMeow(volume: 0.45));
    }

    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    if (!reducedMotion) {
      _bounce.forward(from: 0);
      _sparkles.forward(from: 0);
    }

    final shouldCue = widget.showReactionCue ?? (isCat && widget.onTap == null);
    if (shouldCue) {
      if (!_showCue) {
        setState(() => _showCue = true);
      }
      _cueTimer?.cancel();
      _cueTimer = Timer(const Duration(milliseconds: 1100), () {
        if (mounted) {
          setState(() => _showCue = false);
        }
      });
    }

    widget.onTap?.call();
  }

  void _handlePointerDown(PointerDownEvent event) {
    if (!widget.interactive) return;
    _pointerDownPos = event.position;
    if (!_pressed) {
      setState(() => _pressed = true);
    }
  }

  void _handlePointerUp(PointerUpEvent event) {
    if (!widget.interactive) return;
    final start = _pointerDownPos;
    _pointerDownPos = null;
    if (_pressed) {
      setState(() => _pressed = false);
    }
    if (start != null && (event.position - start).distance <= 18.0) {
      triggerTapAnimation();
    }
  }

  void _handlePointerCancel(PointerCancelEvent event) {
    _pointerDownPos = null;
    if (_pressed) {
      setState(() => _pressed = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final scale = math.min(
      widget.width / widget.asset.content.width,
      widget.height / widget.asset.content.height,
    );
    final left = (widget.width - widget.asset.content.width * scale) / 2 -
        widget.asset.content.left * scale;
    final top = (widget.height - widget.asset.content.height * scale) / 2 -
        widget.asset.content.top * scale;
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 2.0;
    final decodeWidth = (widget.asset.pixels.width * scale * dpr)
        .round()
        .clamp(64, widget.asset.pixels.width.round());

    final croppedImage = SizedBox(
      width: widget.width,
      height: widget.height,
      child: ClipRect(
        child: Stack(
          clipBehavior: Clip.hardEdge,
          children: [
            Positioned(
              left: left,
              top: top,
              width: widget.asset.pixels.width * scale,
              height: widget.asset.pixels.height * scale,
              child: Image.asset(
                widget.asset.path,
                fit: BoxFit.fill,
                cacheWidth: decodeWidth,
                gaplessPlayback: true,
                filterQuality: FilterQuality.medium,
                excludeFromSemantics: true,
              ),
            ),
          ],
        ),
      ),
    );

    final animatedBody = RepaintBoundary(
      child: SizedBox(
        width: widget.width,
        height: widget.height,
        child: Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.center,
          children: [
            AnimatedScale(
              scale: _pressed && !reducedMotion ? 0.93 : 1.0,
              duration: reducedMotion
                  ? Duration.zero
                  : const Duration(milliseconds: 90),
              curve: Curves.easeOutCubic,
              child: AnimatedBuilder(
                animation: _bounce,
                builder: (context, child) {
                  final t = _bounce.value;
                  final wave = (t == 0 || t == 1 || reducedMotion)
                      ? 0.0
                      : math.sin(t * math.pi * 2) * (1 - t);
                  final hop = (t == 0 || t == 1 || reducedMotion)
                      ? 0.0
                      : math.sin(t * math.pi) * (1 - t * 0.45);
                  final scaleX = 1.0 + 0.09 * wave;
                  final scaleY = 1.0 - 0.08 * wave;
                  final tilt = (t == 0 || t == 1 || reducedMotion)
                      ? 0.0
                      : 0.06 * math.sin(t * math.pi * 3) * (1 - t);
                  return Transform.translate(
                    offset: Offset(0, -6.5 * hop),
                    child: Transform.rotate(
                      angle: tilt,
                      alignment: Alignment.bottomCenter,
                      child: Transform.scale(
                        scaleX: scaleX,
                        scaleY: scaleY,
                        alignment: Alignment.bottomCenter,
                        child: child,
                      ),
                    ),
                  );
                },
                child: croppedImage,
              ),
            ),
            if (widget.interactive)
              Positioned.fill(
                child: IgnorePointer(
                  child: AnimatedBuilder(
                    animation: _sparkles,
                    builder: (context, _) {
                      if (reducedMotion ||
                          _sparkles.value <= 0 ||
                          _sparkles.value >= 1) {
                        return const SizedBox.shrink();
                      }
                      return CustomPaint(
                        painter: _ArtworkSparklesPainter(
                          progress: _sparkles.value,
                          seed: _tapSeed,
                          primaryColor: palette.sage,
                          accentColor: palette.amber,
                        ),
                      );
                    },
                  ),
                ),
              ),
            if (widget.interactive && _showCue)
              Positioned(
                top: -10,
                right: -2,
                child: IgnorePointer(
                  child: AnimatedOpacity(
                    opacity: _showCue ? 1.0 : 0.0,
                    duration: reducedMotion
                        ? Duration.zero
                        : const Duration(milliseconds: 150),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: palette.amberSoft,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        'meo~',
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                              fontSize: 11.5,
                              color: palette.onAmberSoft,
                              fontWeight: FontWeight.w800,
                            ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );

    final interactiveLayer = widget.interactive
        ? MouseRegion(
            cursor: SystemMouseCursors.click,
            child: Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: _handlePointerDown,
              onPointerUp: _handlePointerUp,
              onPointerCancel: _handlePointerCancel,
              child: animatedBody,
            ),
          )
        : animatedBody;

    return widget.semanticLabel == null && widget.onTap == null
        ? ExcludeSemantics(child: interactiveLayer)
        : Semantics(
            label: widget.semanticLabel,
            image: true,
            button: widget.onTap != null,
            onTap: widget.onTap == null ? null : triggerTapAnimation,
            child: interactiveLayer,
          );
  }
}

class _ArtworkSparklesPainter extends CustomPainter {
  const _ArtworkSparklesPainter({
    required this.progress,
    required this.seed,
    required this.primaryColor,
    required this.accentColor,
  });

  final double progress;
  final int seed;
  final Color primaryColor;
  final Color accentColor;

  @override
  void paint(Canvas canvas, Size size) {
    final ease = Curves.easeOutCubic.transform(progress);
    final alpha = (1 - progress).clamp(0.0, 1.0);
    const particles = <(double dx, double startY, double lift, bool isSparkle)>[
      (0.18, 0.28, 16, true),
      (0.82, 0.22, 18, false),
      (0.48, 0.12, 20, true),
      (0.86, 0.62, 12, false),
    ];

    for (var i = 0; i < particles.length; i++) {
      final p = particles[i];
      final drift = math.sin((ease * math.pi) + i + seed) * 4;
      final center = Offset(
        size.width * p.$1 + drift,
        size.height * p.$2 - p.$3 * ease,
      );
      final scale = 0.6 + 0.45 * math.sin(progress * math.pi);
      final paint = Paint()
        ..color = (i.isEven ? accentColor : primaryColor)
            .withValues(alpha: alpha * 0.92)
        ..style = PaintingStyle.fill;
      if (p.$4) {
        final r = 5.0 * scale;
        final path = Path()
          ..moveTo(center.dx, center.dy - r)
          ..quadraticBezierTo(center.dx, center.dy, center.dx + r, center.dy)
          ..quadraticBezierTo(center.dx, center.dy, center.dx, center.dy + r)
          ..quadraticBezierTo(center.dx, center.dy, center.dx - r, center.dy)
          ..quadraticBezierTo(center.dx, center.dy, center.dx, center.dy - r)
          ..close();
        canvas.drawPath(path, paint);
      } else {
        canvas.drawCircle(center, 2.8 * scale, paint);
      }
    }
  }

  @override
  bool shouldRepaint(_ArtworkSparklesPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.seed != seed ||
      oldDelegate.primaryColor != primaryColor ||
      oldDelegate.accentColor != accentColor;
}

/// Lightweight PNG UI icon helper backed by `assets/melbel/icons/<name>.png`.
///
/// Only supply [color] for monochrome line/glyph icons (`document`, `edit`,
/// `hanger`, `lock`, `plus`, `chevron`, `info`, etc.); leave [color] null for
/// multi-colored icons (`paw_*`, `medal_*`). Set [bounceOnTap] true on standalone
/// Melbel objects (paws, medals) so tapping plays a non-blocking pop animation.
class MelbelPackIcon extends StatelessWidget {
  const MelbelPackIcon(
    this.name, {
    super.key,
    this.size = 22,
    this.color,
    this.semanticLabel,
    this.bounceOnTap = false,
  });

  final String name;
  final double size;
  final Color? color;
  final String? semanticLabel;
  final bool bounceOnTap;

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 2.0;
    final decodeSize = (size * dpr).round().clamp(24, 128);
    final image = Image.asset(
      'assets/melbel/icons/$name.png',
      width: size,
      height: size,
      cacheWidth: decodeSize,
      cacheHeight: decodeSize,
      color: color,
      gaplessPlayback: true,
      filterQuality: FilterQuality.medium,
      semanticLabel: semanticLabel,
      excludeFromSemantics: semanticLabel == null,
    );
    if (!bounceOnTap) return image;
    return _MelbelTapPop(child: image);
  }
}

class _MelbelTapPop extends StatefulWidget {
  const _MelbelTapPop({required this.child});

  final Widget child;

  @override
  State<_MelbelTapPop> createState() => _MelbelTapPopState();
}

class _MelbelTapPopState extends State<_MelbelTapPop>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pop = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 360),
  );
  bool _pressed = false;
  Offset? _downPos;

  @override
  void dispose() {
    _pop.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (e) {
        _downPos = e.position;
        if (!_pressed) setState(() => _pressed = true);
      },
      onPointerUp: (e) {
        final start = _downPos;
        _downPos = null;
        if (_pressed) setState(() => _pressed = false);
        if (start != null && (e.position - start).distance <= 18.0) {
          HapticFeedback.selectionClick();
          if (!reducedMotion) {
            _pop.forward(from: 0);
          }
        }
      },
      onPointerCancel: (_) {
        _downPos = null;
        if (_pressed) setState(() => _pressed = false);
      },
      child: AnimatedScale(
        scale: _pressed && !reducedMotion ? 0.90 : 1.0,
        duration:
            reducedMotion ? Duration.zero : const Duration(milliseconds: 85),
        curve: Curves.easeOutCubic,
        child: AnimatedBuilder(
          animation: _pop,
          builder: (context, child) {
            final t = _pop.value;
            final bounce = (t == 0 || t == 1 || reducedMotion)
                ? 0.0
                : math.sin(t * math.pi) * (1 - t * 0.35);
            final tilt = (t == 0 || t == 1 || reducedMotion)
                ? 0.0
                : 0.09 * math.sin(t * math.pi * 2) * (1 - t);
            return Transform.translate(
              offset: Offset(0, -3.5 * bounce),
              child: Transform.rotate(
                angle: tilt,
                child: Transform.scale(
                  scale: 1.0 + 0.16 * bounce,
                  child: child,
                ),
              ),
            );
          },
          child: widget.child,
        ),
      ),
    );
  }
}
