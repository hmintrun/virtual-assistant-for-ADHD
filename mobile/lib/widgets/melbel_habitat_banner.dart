import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/responsive_layout.dart';
import '../core/theme.dart';
import '../providers/streak_provider.dart';
import 'melbel_ui.dart';

/// Living habitat hero displaying the Handoff v1.0 header strip (optional
/// [topOverlay]), exact `630:333` clean [RoomScene] room artwork with smooth
/// 240ms Day/Night crossfade, a live interactive [MelbelMascot], live speech
/// bubble, and an optional static streak pill once unlocked.
class MelbelHabitatBanner extends StatelessWidget {
  const MelbelHabitatBanner({
    required this.greeting,
    required this.compactDate,
    required this.expression,
    this.interactive = true,
    this.onPetted,
    this.whisper,
    this.streak,
    this.outfitMonth,
    this.onTapStreak,
    this.fullBleed = false,
    this.includeSafeTop = true,
    this.topOverlay,
    this.compact = false,
    super.key,
  });

  final String greeting;
  final String compactDate;
  final CatExpression expression;
  final bool interactive;
  final ValueChanged<String>? onPetted;
  final String? whisper;
  final StreakProvider? streak;
  final int? outfitMonth;
  final VoidCallback? onTapStreak;
  final bool fullBleed;
  final bool includeSafeTop;
  final Widget? topOverlay;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final animDuration =
        reducedMotion ? Duration.zero : const Duration(milliseconds: 240);
    final topInset =
        fullBleed && includeSafeTop ? MediaQuery.paddingOf(context).top : 0.0;
    final currentStreak = streak;

    final wallHeader = topOverlay != null
        ? AnnotatedRegion<SystemUiOverlayStyle>(
            value:
                isDark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
            child: AnimatedContainer(
              duration: animDuration,
              curve: Curves.easeInOut,
              color: MelbelCalmSurface.canvas(isDark),
              padding: EdgeInsets.fromLTRB(16, topInset, 12, 0),
              child: SizedBox(
                height: MelbelMetrics.headerHeight,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: topOverlay!,
                ),
              ),
            ),
          )
        : (topInset > 0
            ? AnimatedContainer(
                duration: animDuration,
                curve: Curves.easeInOut,
                height: topInset,
                color: MelbelFinchColors.wall(isDark),
              )
            : const SizedBox.shrink());

    final roomScene = _RoomSceneView(
      key: const ValueKey('melbel_room_scene'),
      isDark: isDark,
      reducedMotion: reducedMotion,
      expression: expression,
      interactive: interactive,
      outfitMonth: outfitMonth,
      whisper: whisper,
      compact: compact,
      onPetted: onPetted,
    );

    final showStreakFooter =
        currentStreak != null && !currentStreak.introDismissed;

    final habitatContent = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        wallHeader,
        roomScene,
        if (showStreakFooter)
          _HabitatStreakBadge(
            streak: currentStreak,
            isDark: isDark,
            highContrast: highContrast,
            fullBleed: fullBleed,
          ),
      ],
    );

    if (fullBleed) {
      return habitatContent;
    }

    return AnimatedContainer(
      duration: animDuration,
      curve: Curves.easeInOut,
      decoration: BoxDecoration(
        color: showStreakFooter
            ? MelbelFinchColors.bg(isDark)
            : MelbelFinchColors.surface(isDark),
        borderRadius: BorderRadius.circular(20),
        border: highContrast
            ? Border.all(color: palette.controlOutline, width: 1.5)
            : null,
        boxShadow: MelbelFinchColors.specShadow(highContrast: highContrast),
      ),
      clipBehavior: Clip.antiAlias,
      child: habitatContent,
    );
  }
}

class _RoomSceneView extends StatefulWidget {
  const _RoomSceneView({
    required this.isDark,
    required this.reducedMotion,
    required this.expression,
    this.interactive = true,
    this.onPetted,
    this.outfitMonth,
    this.whisper,
    this.compact = false,
    super.key,
  });

  final bool isDark;
  final bool reducedMotion;
  final CatExpression expression;
  final bool interactive;
  final int? outfitMonth;
  final String? whisper;
  final bool compact;
  final ValueChanged<String>? onPetted;

  @override
  State<_RoomSceneView> createState() => _RoomSceneViewState();
}

class _RoomSceneViewState extends State<_RoomSceneView> {
  static const _daySceneAsset = AssetImage('assets/scenes/room_day_bg.jpg');
  static const _nightSceneAsset = AssetImage('assets/scenes/room_night_bg.jpg');
  bool _precached = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_precached) {
      _precached = true;
      precacheImage(_daySceneAsset, context);
      precacheImage(_nightSceneAsset, context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final fadeDuration =
        widget.reducedMotion ? Duration.zero : const Duration(milliseconds: 140);
    final bubbleText =
        (widget.whisper != null && widget.whisper!.trim().isNotEmpty)
            ? widget.whisper!.trim()
            : 'Chào bạn!';

    return RepaintBoundary(
      child: AspectRatio(
        aspectRatio: widget.compact ? 630 / 235 : 630 / 333,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final w = constraints.maxWidth;
            final h = constraints.maxHeight;
            final mascotW = w * (widget.compact ? 0.255 : 0.312);
            final mascotH = h * (widget.compact ? 0.68 : 0.558);

            return Stack(
              fit: StackFit.expand,
              clipBehavior: Clip.none,
              children: [
                ColoredBox(
                  color: MelbelFinchColors.wall(widget.isDark),
                ),
                const Image(
                  image: _daySceneAsset,
                  fit: BoxFit.cover,
                  filterQuality: FilterQuality.medium,
                  gaplessPlayback: true,
                  excludeFromSemantics: true,
                ),
                AnimatedOpacity(
                  opacity: widget.isDark ? 1.0 : 0.0,
                  duration: fadeDuration,
                  curve: Curves.easeOut,
                  child: const RepaintBoundary(
                    child: Image(
                      image: _nightSceneAsset,
                      fit: BoxFit.cover,
                      filterQuality: FilterQuality.medium,
                      gaplessPlayback: true,
                      excludeFromSemantics: true,
                    ),
                  ),
                ),
                Positioned(
                  left: w * 0.475,
                  top: h * (widget.compact ? 0.10 : 0.195),
                  child: IgnorePointer(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: w * 0.43),
                      child: _RoomSpeechBubble(
                        text: bubbleText,
                        isDark: widget.isDark,
                        reducedMotion: widget.reducedMotion,
                      ),
                    ),
                  ),
                ),
                Positioned(
                  left: w * 0.382,
                  top: h * (widget.compact ? 0.26 : 0.389),
                  width: mascotW,
                  height: mascotH,
                  child: Center(
                    child: MelbelMascot(
                      expression: widget.expression,
                      outfitMonth: widget.outfitMonth,
                      width: mascotW,
                      height: mascotH,
                      showBackdrop: false,
                      interactive: widget.interactive,
                      onPetted: widget.onPetted,
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _RoomSpeechBubble extends StatelessWidget {
  const _RoomSpeechBubble({
    required this.text,
    required this.isDark,
    required this.reducedMotion,
  });

  final String text;
  final bool isDark;
  final bool reducedMotion;

  @override
  Widget build(BuildContext context) {
    final duration =
        reducedMotion ? Duration.zero : const Duration(milliseconds: 140);
    final palette = context.melbel;
    final bubbleBg = palette.surface;
    final highContrast = MediaQuery.highContrastOf(context);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
          decoration: BoxDecoration(
            color: bubbleBg,
            borderRadius: BorderRadius.circular(18),
            border: highContrast
                ? Border.all(color: palette.controlOutline, width: 1.5)
                : null,
            boxShadow: MelbelFinchColors.specShadow(highContrast: highContrast),
          ),
          child: AnimatedSwitcher(
            duration: duration,
            child: Text(
              text,
              key: ValueKey(text),
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelLarge?.copyWith(
                    fontSize: 15,
                    height: 1.25,
                    fontWeight: FontWeight.w700,
                    color: palette.onSurface,
                  ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(left: 22),
          child: CustomPaint(
            size: const Size(12, 6),
            painter: _RoomBubbleTailPainter(color: bubbleBg),
          ),
        ),
      ],
    );
  }
}

class _RoomBubbleTailPainter extends CustomPainter {
  const _RoomBubbleTailPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..moveTo(0, 0)
      ..lineTo(size.width * 0.35, size.height)
      ..lineTo(size.width, 0)
      ..close();
    canvas.drawPath(path, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_RoomBubbleTailPainter oldDelegate) =>
      oldDelegate.color != color;
}

class _HabitatStreakBadge extends StatelessWidget {
  const _HabitatStreakBadge({
    required this.streak,
    required this.isDark,
    required this.highContrast,
    required this.fullBleed,
  });

  final StreakProvider streak;
  final bool isDark;
  final bool highContrast;
  final bool fullBleed;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final days = streak.effectiveDisplayStreak;
    final unlocked = streak.isUnlocked;
    final flameColor =
        isDark ? const Color(0xFFF4D68E) : const Color(0xFFD97706);
    final progress = days.clamp(0, StreakProvider.unlockDays - 1);
    final semanticLabel = unlocked
        ? 'Chuỗi tập trung $days ngày'
        : 'Nhịp tập trung $progress trên ${StreakProvider.unlockDays} ngày';
    final displayText = unlocked
        ? 'Chuỗi $days ngày'
        : 'Nhịp tập trung · $progress/${StreakProvider.unlockDays} ngày';

    final pill = Semantics(
      label: semanticLabel,
      excludeSemantics: true,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: palette.amberSoft,
          borderRadius: BorderRadius.circular(999),
          border: highContrast
              ? Border.all(color: palette.controlOutline, width: 1.5)
              : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              unlocked
                  ? Icons.local_fire_department_rounded
                  : Icons.eco_outlined,
              size: unlocked ? 17 : 16,
              color: unlocked ? flameColor : palette.onAmberSoft,
            ),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                displayText,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.labelLarge?.copyWith(
                  fontSize: 13.5,
                  height: 18 / 13.5,
                  color: palette.onAmberSoft,
                  fontWeight: FontWeight.w700,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
        ),
      ),
    );

    return Padding(
      padding: fullBleed
          ? const EdgeInsets.fromLTRB(16, 10, 16, 0)
          : const EdgeInsets.fromLTRB(12, 10, 12, 10),
      child: Align(
        alignment: Alignment.centerLeft,
        child: pill,
      ),
    );
  }
}
