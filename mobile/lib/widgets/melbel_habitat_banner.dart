import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/theme.dart';
import '../providers/streak_provider.dart';
import 'melbel_ui.dart';

/// Living habitat hero displaying the Handoff v1.0 header strip (optional
/// [topOverlay]), exact `630:333` clean [RoomScene] room artwork with smooth
/// 240ms Day/Night crossfade, a live interactive [MelbelMascot], live speech
/// bubble, and the interactive [StreakCard] strip.
class MelbelHabitatBanner extends StatelessWidget {
  const MelbelHabitatBanner({
    required this.greeting,
    required this.compactDate,
    required this.expression,
    required this.onPetted,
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
  final ValueChanged<String> onPetted;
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
            value: SystemUiOverlayStyle.light,
            child: AnimatedContainer(
              duration: animDuration,
              curve: Curves.easeInOut,
              color: isDark
                  ? const Color(0xFF3E236E)
                  : MelbelColors.kBrandLavender,
              padding: EdgeInsets.fromLTRB(16, topInset, 16, 0),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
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
          _HabitatRhythmFooter(
            streak: currentStreak,
            isDark: isDark,
            highContrast: highContrast,
            reducedMotion: reducedMotion,
            fullBleed: fullBleed,
            onTap: onTapStreak,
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
    required this.onPetted,
    this.outfitMonth,
    this.whisper,
    this.compact = false,
    super.key,
  });

  final bool isDark;
  final bool reducedMotion;
  final CatExpression expression;
  final int? outfitMonth;
  final String? whisper;
  final bool compact;
  final ValueChanged<String> onPetted;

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

class _HabitatRhythmFooter extends StatelessWidget {
  const _HabitatRhythmFooter({
    required this.streak,
    required this.isDark,
    required this.highContrast,
    required this.reducedMotion,
    required this.fullBleed,
    this.onTap,
  });

  final StreakProvider streak;
  final bool isDark;
  final bool highContrast;
  final bool reducedMotion;
  final bool fullBleed;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final animDuration =
        reducedMotion ? Duration.zero : const Duration(milliseconds: 240);
    final days = streak.effectiveDisplayStreak;
    final unlocked = streak.isUnlocked;
    final tier = streak.currentTier;

    final double progress;
    final String label;
    final String ratioText;
    if (!unlocked) {
      progress = (days / StreakProvider.unlockDays).clamp(0.0, 1.0).toDouble();
      label = 'Mở chuỗi tập trung';
      ratioText = '$days / ${StreakProvider.unlockDays}';
    } else if (days >= 100) {
      progress = 1.0;
      label = 'Chuỗi $days ngày';
      ratioText = 'Bền vững';
    } else {
      progress = (days / tier.nextTarget).clamp(0.0, 1.0).toDouble();
      label = 'Chuỗi $days ngày';
      ratioText = '$days / ${tier.nextTarget}';
    }

    final fgColor = MelbelFinchColors.text(isDark);
    final subColor = MelbelFinchColors.secondary(isDark);
    final cardSurface = MelbelFinchColors.surface(isDark);
    final gold = MelbelFinchColors.gold(isDark);
    final trackColor = highContrast
        ? palette.controlOutline.withValues(alpha: 0.3)
        : MelbelFinchColors.track(isDark);

    return Padding(
      padding: fullBleed
          ? const EdgeInsets.fromLTRB(16, 13.857, 16, 0)
          : const EdgeInsets.fromLTRB(12, 12, 12, 12),
      child: AnimatedContainer(
        duration: animDuration,
        curve: Curves.easeInOut,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          boxShadow: MelbelFinchColors.specShadow(highContrast: highContrast),
        ),
        child: Material(
          color: cardSurface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: highContrast
                ? BorderSide(color: palette.controlOutline, width: 1.5)
                : BorderSide.none,
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            borderRadius: BorderRadius.circular(20),
            onTap: onTap == null
                ? null
                : () {
                    HapticFeedback.selectionClick();
                    onTap!();
                  },
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 64),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: gold,
                        shape: BoxShape.circle,
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        streak.todayDone
                            ? Icons.bolt_rounded
                            : Icons.pets_rounded,
                        size: 20,
                        color: isDark
                            ? MelbelFinchColors.onPrimary(true)
                            : MelbelFinchColors.onGold(false),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: textTheme.titleMedium?.copyWith(
                                    fontSize: 17.5,
                                    height: 22 / 17.5,
                                    color: fgColor,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                ratioText,
                                style: textTheme.labelMedium?.copyWith(
                                  fontSize: 13.5,
                                  height: 18 / 13.5,
                                  color: subColor,
                                  fontWeight: FontWeight.w700,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 4),
                              Icon(
                                Icons.chevron_right_rounded,
                                size: 16,
                                color: subColor,
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(5),
                              child: SizedBox(
                                height: 10,
                                child: Stack(
                                  fit: StackFit.expand,
                                  children: [
                                    DecoratedBox(
                                      decoration:
                                          BoxDecoration(color: trackColor),
                                    ),
                                    FractionallySizedBox(
                                      alignment: Alignment.centerLeft,
                                      widthFactor: progress,
                                      child: Container(
                                        decoration: BoxDecoration(
                                          color: gold,
                                          borderRadius:
                                              BorderRadius.circular(5),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
