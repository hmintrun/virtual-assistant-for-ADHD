import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show PathMetric;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/responsive_layout.dart';
import '../core/theme.dart';
import '../providers/streak_provider.dart';
import '../services/melbel_sound_service.dart';
import 'melbel_ui.dart';

/// Paints Melbel's rounded cat paw outline/fill matching the `38x43` geometry
/// used across the schedule calendar and streak ribbon views.
class MelbelPawPainter extends CustomPainter {
  const MelbelPawPainter({
    required this.fillColor,
    this.strokeColor,
    this.strokeWidth = 0,
    this.dashed = false,
  });

  final Color fillColor;
  final Color? strokeColor;
  final double strokeWidth;
  final bool dashed;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    final center = size.center(Offset.zero);
    canvas.translate(center.dx, center.dy - size.height * 0.13);
    canvas.scale(1.1);
    canvas.translate(-center.dx, -center.dy);
    canvas.scale(size.width / 38, size.height / 43);

    final pad = Path()
      ..moveTo(19, 15)
      ..cubicTo(12, 15, 5, 23, 5, 29)
      ..cubicTo(5, 35, 11, 38, 19, 38)
      ..cubicTo(27, 38, 33, 35, 33, 29)
      ..cubicTo(33, 23, 26, 15, 19, 15)
      ..close();

    final toes = [
      for (final c in const [
        Offset(5, 13),
        Offset(14, 7),
        Offset(24, 7),
        Offset(33, 13),
      ])
        Path()..addOval(Rect.fromCenter(center: c, width: 7, height: 9)),
    ];

    final fillPaint = Paint()..color = fillColor;
    canvas.drawPath(pad, fillPaint);
    for (final toe in toes) {
      canvas.drawPath(toe, fillPaint);
    }

    if (strokeColor != null && strokeWidth > 0) {
      final strokePaint = Paint()
        ..color = strokeColor!
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round;
      for (final path in [pad, ...toes]) {
        if (dashed) {
          _drawDashedPath(canvas, path, strokePaint);
        } else {
          canvas.drawPath(path, strokePaint);
        }
      }
    }
    canvas.restore();
  }

  static void _drawDashedPath(Canvas canvas, Path path, Paint paint) {
    const dashLength = 4.0;
    const gapLength = 3.0;
    for (final PathMetric metric in path.computeMetrics()) {
      var distance = 0.0;
      while (distance < metric.length) {
        final next = (distance + dashLength).clamp(0.0, metric.length);
        canvas.drawPath(metric.extractPath(distance, next), paint);
        distance += dashLength + gapLength;
      }
    }
  }

  @override
  bool shouldRepaint(MelbelPawPainter oldDelegate) =>
      fillColor != oldDelegate.fillColor ||
      strokeColor != oldDelegate.strokeColor ||
      strokeWidth != oldDelegate.strokeWidth ||
      dashed != oldDelegate.dashed;
}

/// Compact header pill showing current streak or 3-day warmup progress.
class MelbelStreakPill extends StatelessWidget {
  const MelbelStreakPill({
    required this.streak,
    required this.onTap,
    super.key,
  });

  final StreakProvider streak;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final highContrast = MediaQuery.highContrastOf(context);
    final days = streak.effectiveDisplayStreak;
    final unlocked = streak.isUnlocked;
    final repair = streak.repairPending;
    final todayDone = streak.todayDone;

    final Color bg;
    final Color border;
    final Color fg;
    final IconData icon;
    final String label;

    if (repair) {
      bg = palette.amberSoft;
      border = palette.amber.withValues(alpha: 0.65);
      fg = palette.amberInk;
      icon = Icons.healing_rounded;
      label = 'Nối $days';
    } else if (!unlocked) {
      bg = palette.mutedSurface;
      border = palette.hairline;
      fg = palette.onSurfaceVariant;
      icon = Icons.eco_outlined;
      label = '$days/${StreakProvider.unlockDays}';
    } else if (todayDone) {
      bg = palette.amberSoft;
      border = palette.amber.withValues(alpha: 0.55);
      fg = palette.onAmberSoft;
      icon = Icons.pets_rounded;
      label = '$days ngày';
    } else {
      bg = palette.sageSoft;
      border = palette.sage.withValues(alpha: 0.35);
      fg = palette.onSageSoft;
      icon = Icons.pets_rounded;
      label = '$days ngày';
    }

    final semantic = repair
        ? 'Chuỗi $days ngày đang chờ nối lại nhịp'
        : !unlocked
            ? 'Khởi động mở chuỗi: $days trên ${StreakProvider.unlockDays} ngày'
            : 'Chuỗi tập trung $days ngày liên tiếp';

    return Semantics(
      button: true,
      label: semantic,
      child: Tooltip(
        message: 'Nhịp cùng Melbel',
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(999),
            onTap: () {
              HapticFeedback.selectionClick();
              onTap();
            },
            child: ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              child: Center(
                widthFactor: 1,
                child: AnimatedContainer(
                  duration: MediaQuery.disableAnimationsOf(context)
                      ? Duration.zero
                      : const Duration(milliseconds: 220),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: bg,
                    borderRadius: BorderRadius.circular(999),
                    border: highContrast
                        ? Border.all(color: border, width: 1.4)
                        : null,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(icon, size: 15, color: fg),
                      const SizedBox(width: 5),
                      Text(
                        label,
                        maxLines: 1,
                        softWrap: false,
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: fg,
                          fontWeight: FontWeight.w700,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Opens the "Nhịp cùng Melbel" modal bottom sheet showing current streak,
/// 3-day unlock progress, 7-day strip, shields, 24h repair status, and
/// Melbel's 5 evolution tiers.
Future<void> showMelbelStreakSheet(
  BuildContext context,
  StreakProvider streak,
) {
  final isDark = Theme.of(context).brightness == Brightness.dark;
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    backgroundColor: MelbelFinchColors.streakSheetBg(isDark),
    builder: (sheetContext) => _MelbelStreakSheet(streak: streak),
  );
}

class _MelbelStreakSheet extends StatelessWidget {
  const _MelbelStreakSheet({required this.streak});

  final StreakProvider streak;

  @override
  Widget build(BuildContext context) {
    final maxH = MediaQuery.sizeOf(context).height * 0.90;
    final theme = Theme.of(context);
    final palette = context.melbel;
    final isDark = theme.brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final cardColor = MelbelFinchColors.cardSurface(isDark);
    final lipColor = MelbelFinchColors.streakCardLip(isDark);

    Widget buildHeaderButton({
      required String tooltip,
      required IconData icon,
      required VoidCallback onPressed,
    }) =>
        IconButton(
          tooltip: tooltip,
          constraints: const BoxConstraints(
            minWidth: 48,
            minHeight: 48,
          ),
          padding: EdgeInsets.zero,
          onPressed: onPressed,
          icon: Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: cardColor,
              borderRadius: BorderRadius.circular(14),
              border: highContrast
                  ? Border.all(color: palette.controlOutline, width: 1.5)
                  : null,
              boxShadow: highContrast
                  ? const []
                  : [
                      BoxShadow(
                        color: lipColor,
                        blurRadius: 0,
                        offset: const Offset(0, 2.5),
                      ),
                    ],
            ),
            alignment: Alignment.center,
            child: Icon(icon, size: 20, color: palette.onSurface),
          ),
        );

    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxH),
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 12, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Chuỗi tập trung',
                      style: theme.textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w900,
                        color: palette.onSurface,
                      ),
                    ),
                  ),
                  buildHeaderButton(
                    tooltip: 'Cách hoạt động',
                    icon: Icons.help_outline_rounded,
                    onPressed: () => showMelbelStreakGuide(
                      context,
                      streak: streak,
                    ),
                  ),
                  const SizedBox(width: 4),
                  buildHeaderButton(
                    tooltip: 'Đóng',
                    icon: Icons.close_rounded,
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            Expanded(
              child: MelbelStreakJournalBody(
                streak: streak,
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Top-level "Nhật ký" tab placed on the bottom navigation bar so users can
/// inspect streak progress, weekly history, outfits, and toggle the Home card.
class MelbelJournalTab extends StatelessWidget {
  const MelbelJournalTab({this.embeddedInShell = false, super.key});

  final bool embeddedInShell;

  @override
  Widget build(BuildContext context) {
    final streak = StreakProvider.maybeOf(context);
    final theme = Theme.of(context);
    final palette = context.melbel;

    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: true,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: MelbelAppBar(
          title: 'Nhật ký',
          showBack: !embeddedInShell,
          showGlobalActions: true,
          showAccountAction: false,
          showTitleRays: false,
        ),
        body: streak != null
            ? MelbelStreakJournalBody(
                streak: streak,
                padding: MelbelLayout.pageInsets(
                  context,
                  top: MelbelMetrics.pageTop,
                  bottom: 32,
                ),
              )
            : ListView(
                padding: MelbelLayout.pageInsets(
                  context,
                  top: MelbelMetrics.pageTop,
                  bottom: 32,
                ),
                children: [
                  MelbelCard(
                    borderRadius: MelbelMetrics.cardRadius,
                    padding: const EdgeInsets.all(20),
                    child: Column(
                      children: [
                        const MelbelMascot(
                          pose: MelbelPose.proudScarf,
                          expression: CatExpression.happy,
                          width: 96,
                          height: 84,
                          showBackdrop: true,
                        ),
                        const SizedBox(height: 12),
                        Text(
                          'Nhật ký tập trung cùng Melbel',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w800,
                            color: palette.onSurface,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'Hoàn thành phiên tập trung ít nhất 2 phút mỗi ngày để ghi lại chuỗi ngày và mở trang phục cho Melbel.',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: palette.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

class MelbelStreakJournalBody extends StatefulWidget {
  const MelbelStreakJournalBody({
    required this.streak,
    this.padding = const EdgeInsets.fromLTRB(16, 4, 16, 24),
    super.key,
  });

  final StreakProvider streak;
  final EdgeInsetsGeometry padding;

  @override
  State<MelbelStreakJournalBody> createState() =>
      _MelbelStreakJournalBodyState();
}

class _MelbelStreakJournalBodyState extends State<MelbelStreakJournalBody> {
  final GlobalKey<MelbelMascotState> _portraitKey =
      GlobalKey<MelbelMascotState>();
  bool _showTiers = false;
  bool _showWeekDetail = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final reducedMotion = MediaQuery.disableAnimationsOf(context);

    return AnimatedBuilder(
      animation: widget.streak,
      builder: (context, _) {
        final streak = widget.streak;
        final palette = context.melbel;
        final isDark = Theme.of(context).brightness == Brightness.dark;
        final highContrast = MediaQuery.highContrastOf(context);
        final days = streak.effectiveDisplayStreak;
        final unlocked = streak.isUnlocked;
        final tier = streak.currentTier;
        final now = DateTime.now();
        final cardColor = MelbelFinchColors.cardSurface(isDark);
        final lipColor = MelbelFinchColors.streakCardLip(isDark);
        final claspColor = MelbelFinchColors.streakClasp(isDark);
        final equippedMonth = streak.equippedOutfitMonth;
        final equippedOutfit = equippedMonth == null
            ? null
            : StreakProvider.monthlyOutfits.firstWhere(
                (o) => o.month == equippedMonth,
              );

        final double progressRatio;
        final String progressLabel;
        final String progressRatioText;
        if (!unlocked) {
          progressRatio = days / StreakProvider.unlockDays;
          progressLabel = 'Mở chuỗi';
          progressRatioText = '$days / ${StreakProvider.unlockDays}';
        } else if (days >= 100) {
          progressRatio = 1.0;
          progressLabel = 'Bền vững';
          progressRatioText = '$days ngày';
        } else {
          final span = (tier.nextTarget - tier.minDays).clamp(1, 999);
          progressRatio = ((days - tier.minDays) / span)
              .clamp(0.08, 1.0)
              .toDouble();
          progressLabel = 'Mốc ${tier.nextTarget} ngày';
          progressRatioText = '$days / ${tier.nextTarget}';
        }

        final expression = streak.repairPending
            ? CatExpression.sleepy
            : streak.todayDone
                ? CatExpression.happy
                : CatExpression.neutral;

        final hasAlertNotice = streak.usedFreezeNotice ||
            streak.repairPending ||
            streak.warmupMissedNotice ||
            streak.softResetNotice;

        final mondayOffset = now.weekday - 1;
        final weekStart = DateTime(
          now.year,
          now.month,
          now.day - mondayOffset,
        );
        final daysToTarget = (tier.nextTarget - days).clamp(0, 999);
        final milestoneText = !unlocked
            ? 'Thêm ${(StreakProvider.unlockDays - days).clamp(1, 3)} ngày để mở chuỗi ${StreakProvider.unlockDays}'
            : days >= 100
                ? 'Đã chạm mốc ${tier.name} ($days ngày)'
                : 'Thêm $daysToTarget ngày để đạt mốc ${tier.nextTarget}';

        Widget buildCompactMetric({
          required IconData icon,
          required String label,
          required String value,
        }) =>
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(icon, size: 15, color: palette.accentInk),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: palette.onSurfaceVariant,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    value,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(
                      color: palette.onSurface,
                      fontWeight: FontWeight.w900,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            );

        return ListView(
          padding: widget.padding,
          children: [
                      // 1. Podium Hero (Finch-inspired purple/gold celebration podium)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Row(
                          children: [
                            Expanded(
                              flex: 6,
                              child: SizedBox(
                                height: 108,
                                child: Stack(
                                  clipBehavior: Clip.none,
                                  alignment: Alignment.bottomCenter,
                                  children: [
                                    Positioned.fill(
                                      child: IgnorePointer(
                                        child: RepaintBoundary(
                                          child: CustomPaint(
                                            painter: _StreakPodiumPainter(
                                              isDark: isDark,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    Positioned(
                                      bottom: 22,
                                      child: MelbelMascot(
                                        key: _portraitKey,
                                        pose: equippedMonth == null
                                            ? MelbelPose.proudScarf
                                            : MelbelPose.sitting,
                                        expression: unlocked
                                            ? CatExpression.happy
                                            : expression,
                                        outfitMonth: equippedMonth,
                                        width: 80,
                                        height: 70,
                                        showBackdrop: false,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              flex: 5,
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: Text(
                                      unlocked
                                          ? '$days ngày'
                                          : '$days/${StreakProvider.unlockDays}',
                                      style: theme.textTheme.displaySmall
                                          ?.copyWith(
                                        fontWeight: FontWeight.w900,
                                        letterSpacing: -0.8,
                                        color: palette.onSurface,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 14,
                                      vertical: 5,
                                    ),
                                    decoration: BoxDecoration(
                                      color: isDark
                                          ? const Color(0xFF4D3769)
                                          : const Color(0xFFE2D0FA),
                                      borderRadius: BorderRadius.circular(999),
                                      border: Border.all(
                                        color: palette.sage.withValues(
                                          alpha: isDark ? 0.45 : 0.24,
                                        ),
                                      ),
                                    ),
                                    child: Text(
                                      unlocked ? 'liên tiếp' : 'khởi động',
                                      style:
                                          theme.textTheme.labelLarge?.copyWith(
                                        color: palette.accentInk,
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (hasAlertNotice) ...[
                        const SizedBox(height: 10),
                        _StreakNoticeBanner(streak: streak),
                      ],
                      const SizedBox(height: 10),
                      // 2. 7-day circle check strip card
                      MelbelCard(
                        color: cardColor,
                        lipColor: lipColor,
                        borderRadius: 20,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 12,
                        ),
                        onTap: () {
                          HapticFeedback.selectionClick();
                          setState(() => _showWeekDetail = !_showWeekDetail);
                        },
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                for (var i = 0; i < 7; i++)
                                  () {
                                    final day = DateTime(
                                      weekStart.year,
                                      weekStart.month,
                                      weekStart.day + i,
                                    );
                                    final status = streak.dayStatus(day);
                                    final isToday =
                                        DateUtils.isSameDay(day, now);
                                    final isDone =
                                        status == StreakDayKind.done;
                                    final isFreeze =
                                        status == StreakDayKind.freeze;
                                    final isRepair =
                                        status == StreakDayKind.repair;
                                    return Container(
                                      width: 34,
                                      height: 34,
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        color: isDone
                                            ? const Color(0xFFF5B923)
                                            : isFreeze
                                                ? palette.sageSoft
                                                : isRepair
                                                    ? palette.amberSoft
                                                    : isToday
                                                        ? palette.amberSoft
                                                        : (isDark
                                                            ? const Color(
                                                                0xFF433257)
                                                            : const Color(
                                                                0xFFF0E6FC)),
                                        border: isDone
                                            ? null
                                            : Border.all(
                                                color: isFreeze
                                                    ? palette.sage
                                                    : isRepair || isToday
                                                        ? palette.amber
                                                        : (isDark
                                                            ? const Color(
                                                                0xFF6B538C)
                                                            : const Color(
                                                                0xFFD8C6F2)),
                                                width: isToday || isFreeze
                                                    ? 1.5
                                                    : 1.2,
                                              ),
                                      ),
                                      alignment: Alignment.center,
                                      child: isDone
                                          ? const Icon(
                                              Icons.check_rounded,
                                              size: 18,
                                              color: MelbelColors.kOnBrandHoney,
                                            )
                                          : isFreeze
                                              ? Icon(
                                                  Icons.shield_outlined,
                                                  size: 16,
                                                  color: palette.accentInk,
                                                )
                                              : isRepair
                                                  ? Icon(
                                                      Icons.refresh_rounded,
                                                      size: 16,
                                                      color: palette.amberInk,
                                                    )
                                                  : null,
                                    );
                                  }(),
                              ],
                            ),
                            AnimatedSize(
                              duration: reducedMotion
                                  ? Duration.zero
                                  : const Duration(milliseconds: 220),
                              curve: Curves.easeOutCubic,
                              alignment: Alignment.topCenter,
                              child: !_showWeekDetail
                                  ? const SizedBox(
                                      width: double.infinity,
                                      height: 0,
                                    )
                                  : Padding(
                                      padding: const EdgeInsets.only(top: 14),
                                      child: Column(
                                        children: [
                                          Row(
                                            mainAxisAlignment:
                                                MainAxisAlignment.spaceBetween,
                                            children: [
                                              Text(
                                                progressLabel,
                                                style: theme
                                                    .textTheme.labelMedium
                                                    ?.copyWith(
                                                  fontWeight: FontWeight.w700,
                                                  color: palette.onSurface,
                                                ),
                                              ),
                                              Text(
                                                progressRatioText,
                                                style: theme
                                                    .textTheme.labelMedium
                                                    ?.copyWith(
                                                  color: palette.accentInk,
                                                  fontWeight: FontWeight.w800,
                                                  fontFeatures: const [
                                                    FontFeature
                                                        .tabularFigures(),
                                                  ],
                                                ),
                                              ),
                                            ],
                                          ),
                                          const SizedBox(height: 6),
                                          MelbelAnimatedProgressBar(
                                            value: progressRatio,
                                            height: 10,
                                            semanticsLabel: progressLabel,
                                          ),
                                          const SizedBox(height: 14),
                                          _WeekStreakStrip(
                                            streak: streak,
                                            today: now,
                                          ),
                                        ],
                                      ),
                                    ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 10),
                      // 3. 3-column summary stats card
                      MelbelCard(
                        color: cardColor,
                        lipColor: lipColor,
                        borderRadius: 20,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 12,
                        ),
                        child: IntrinsicHeight(
                          child: Row(
                            children: [
                              buildCompactMetric(
                                icon: Icons.emoji_events_outlined,
                                label: 'Kỷ lục',
                                value: '${streak.longestStreak}',
                              ),
                              VerticalDivider(
                                width: 12,
                                thickness: 1,
                                color: palette.hairline,
                              ),
                              buildCompactMetric(
                                icon: Icons.shield_outlined,
                                label: 'Khiên',
                                value:
                                    '${streak.freezeCount}/${StreakProvider.maxFreeze}',
                              ),
                              VerticalDivider(
                                width: 12,
                                thickness: 1,
                                color: palette.hairline,
                              ),
                              buildCompactMetric(
                                icon: Icons.calendar_today_outlined,
                                label: 'Tháng này',
                                value: '${streak.activeDaysInMonth(now)}/30',
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      // 4. Honey milestone banner
                      MelbelCard(
                        tone: MelbelCardTone.amber,
                        lipColor: lipColor,
                        borderRadius: 18,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 11,
                        ),
                        onTap: () {
                          HapticFeedback.selectionClick();
                          setState(() => _showTiers = !_showTiers);
                        },
                        child: Row(
                          children: [
                            Icon(
                              Icons.bolt_rounded,
                              size: 18,
                              color: palette.amberInk,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                milestoneText,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleSmall?.copyWith(
                                  color: palette.onAmberSoft,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ),
                            Icon(
                              Icons.chevron_right_rounded,
                              size: 20,
                              color: palette.amberInk,
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 16),
                      // Card 3: 12-Month Outfit Collection (locked = dark silhouette)
                      MelbelSectionHeader(
                        'Tủ đồ của Melbel',
                        icon: Icons.checkroom_rounded,
                        padding: const EdgeInsets.fromLTRB(2, 0, 2, 10),
                        trailing: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: isDark
                                ? const Color(0xFF4D3769)
                                : const Color(0xFFE2D0FA),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: palette.sage.withValues(
                                alpha: isDark ? 0.45 : 0.24,
                              ),
                            ),
                          ),
                          child: Text(
                            '${streak.unlockedOutfitCount}/12',
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: palette.accentInk,
                              fontWeight: FontWeight.w800,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                      ),
                      Stack(
                        clipBehavior: Clip.none,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(top: 10),
                            child: MelbelCard(
                              color: cardColor,
                              lipColor: lipColor,
                              borderRadius: 26,
                              padding: const EdgeInsets.fromLTRB(
                                14,
                                20,
                                14,
                                16,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          'Trang phục 12 tháng',
                                          style: theme.textTheme.titleSmall
                                              ?.copyWith(
                                            fontWeight: FontWeight.w800,
                                            color: palette.onSurface,
                                          ),
                                        ),
                                      ),
                                      IconButton(
                                        tooltip: 'Cách mở khóa trang phục',
                                        constraints: const BoxConstraints(
                                          minWidth: 36,
                                          minHeight: 36,
                                        ),
                                        padding: EdgeInsets.zero,
                                        onPressed: () {
                                          ScaffoldMessenger.maybeOf(context)
                                              ?.showSnackBar(
                                            const SnackBar(
                                              content: Text(
                                                'Mỗi 30 ngày giữ chuỗi (1 tháng) sẽ mở khóa 1 trang phục mới cho Melbel.',
                                              ),
                                              behavior:
                                                  SnackBarBehavior.floating,
                                            ),
                                          );
                                        },
                                        icon: Icon(
                                          Icons.info_rounded,
                                          size: 20,
                                          color: claspColor,
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 8),
                                  Column(
                                    children: [
                                      for (var row = 0; row < 4; row++) ...[
                                        if (row > 0)
                                          const SizedBox(height: 10),
                                        Row(
                                          children: [
                                            for (var col = 0; col < 3; col++) ...[
                                              if (col > 0)
                                                const SizedBox(width: 10),
                                              Expanded(
                                                child: SizedBox(
                                                  height: 104,
                                                  child: () {
                                                    final outfit = StreakProvider
                                                            .monthlyOutfits[
                                                        row * 3 + col];
                                                    final outfitUnlocked = streak
                                                        .isOutfitUnlocked(
                                                            outfit.month);
                                                    final isEquipped =
                                                        equippedMonth ==
                                                            outfit.month;
                                                    return _OutfitCollectionSlot(
                                                      outfit: outfit,
                                                      unlocked: outfitUnlocked,
                                                      equipped: isEquipped,
                                                      isDark: isDark,
                                                      highContrast:
                                                          highContrast,
                                                      onTap: () {
                                                        HapticFeedback
                                                            .selectionClick();
                                                        if (!outfitUnlocked) {
                                                          ScaffoldMessenger.maybeOf(
                                                                  context)
                                                              ?.showSnackBar(
                                                            SnackBar(
                                                              content: Text(
                                                                'Giữ chuỗi ${outfit.requiredDays} ngày (Tháng ${outfit.month}) để mở "${outfit.name}" cho Melbel!',
                                                              ),
                                                              behavior:
                                                                  SnackBarBehavior
                                                                      .floating,
                                                            ),
                                                          );
                                                          return;
                                                        }
                                                        unawaited(
                                                          streak.selectOutfit(
                                                            isEquipped
                                                                ? null
                                                                : outfit.month,
                                                          ),
                                                        );
                                                        if (!isEquipped) {
                                                          _portraitKey
                                                              .currentState
                                                              ?.pet();
                                                        }
                                                      },
                                                    );
                                                  }(),
                                                ),
                                              ),
                                            ],
                                          ],
                                        ),
                                      ],
                                    ],
                                  ),
                                  const SizedBox(height: 10),
                                  Text(
                                    equippedOutfit != null
                                        ? 'Đang mặc: ${equippedOutfit.name} · Chạm để đổi'
                                        : 'Mở trang phục khi đủ 30 ngày',
                                    textAlign: TextAlign.center,
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: palette.onSurfaceVariant,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          Positioned(
                            top: 0,
                            left: 28,
                            right: 28,
                            child: IgnorePointer(
                              child: Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  for (var i = 0; i < 4; i++)
                                    Container(
                                      width: 11,
                                      height: 22,
                                      decoration: BoxDecoration(
                                        color: claspColor,
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      MelbelCard(
                        color: cardColor,
                        lipColor: lipColor,
                        borderRadius: 20,
                        padding: EdgeInsets.zero,
                        child: SwitchListTile(
                          secondary: Icon(
                            streak.introDismissed
                                ? Icons.push_pin_outlined
                                : Icons.push_pin_rounded,
                            color: palette.accentInk,
                          ),
                          value: !streak.introDismissed,
                          onChanged: (show) => unawaited(
                            streak.setIntroDismissed(!show),
                          ),
                          title: Text(
                            'Hiện thẻ ở Trang chủ',
                            style: theme.textTheme.labelLarge?.copyWith(
                              fontWeight: FontWeight.w700,
                              color: palette.onSurface,
                            ),
                          ),
                        ),
                      ),
                      if (days >= 30) ...[
                        const SizedBox(height: 12),
                        MelbelCard(
                          color: cardColor,
                          lipColor: lipColor,
                          borderRadius: 20,
                          padding: EdgeInsets.zero,
                          child: SwitchListTile(
                            value: streak.crownEnabled,
                            onChanged: (value) => unawaited(
                              streak.setCrownEnabled(value),
                            ),
                            title: Text(
                              'Nơ sao Bạn tri kỷ (30+ ngày)',
                              style: theme.textTheme.labelLarge?.copyWith(
                                fontWeight: FontWeight.w700,
                                color: palette.onSurface,
                              ),
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(height: 12),
                      MelbelCard(
                        color: cardColor,
                        lipColor: lipColor,
                        borderRadius: 20,
                        padding: EdgeInsets.zero,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            InkWell(
                              borderRadius: BorderRadius.circular(20),
                              onTap: () {
                                HapticFeedback.selectionClick();
                                setState(() => _showTiers = !_showTiers);
                              },
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(minHeight: 52),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 10,
                                  ),
                                  child: Row(
                                    children: [
                                      Container(
                                        width: 30,
                                        height: 30,
                                        decoration: BoxDecoration(
                                          color: palette.sageSoft,
                                          shape: BoxShape.circle,
                                        ),
                                        child: Icon(
                                          Icons.eco_rounded,
                                          size: 17,
                                          color: palette.accentInk,
                                        ),
                                      ),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: Text(
                                          'Các chặng tiến hoá cùng Melbel',
                                          style: theme.textTheme.titleSmall
                                              ?.copyWith(
                                            fontWeight: FontWeight.w700,
                                            color: palette.onSurface,
                                          ),
                                        ),
                                      ),
                                      AnimatedRotation(
                                        turns: _showTiers ? 0.25 : 0.0,
                                        duration: reducedMotion
                                            ? Duration.zero
                                            : const Duration(milliseconds: 200),
                                        child: Icon(
                                          Icons.chevron_right_rounded,
                                          color: palette.onSurfaceVariant,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            AnimatedSize(
                              duration: reducedMotion
                                  ? Duration.zero
                                  : const Duration(milliseconds: 220),
                              curve: Curves.easeOutCubic,
                              alignment: Alignment.topCenter,
                              child: !_showTiers
                                  ? const SizedBox(
                                      width: double.infinity,
                                      height: 0,
                                    )
                                  : Padding(
                                      padding: const EdgeInsets.fromLTRB(
                                        12,
                                        0,
                                        12,
                                        12,
                                      ),
                                      child: Column(
                                        children: [
                                          for (final t in StreakProvider.tiers)
                                            Padding(
                                              padding: const EdgeInsets.only(
                                                top: 6,
                                              ),
                                              child: Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                  horizontal: 12,
                                                  vertical: 9,
                                                ),
                                                decoration: BoxDecoration(
                                                  color: tier.level == t.level
                                                      ? palette.sageSoft
                                                      : palette.mutedSurface,
                                                  borderRadius:
                                                      BorderRadius.circular(14),
                                                ),
                                                child: Row(
                                                  children: [
                                                    Icon(
                                                      days >= t.minDays
                                                          ? Icons
                                                              .check_circle_rounded
                                                          : Icons
                                                              .lock_outline_rounded,
                                                      size: 17,
                                                      color: days >= t.minDays
                                                          ? palette.accentInk
                                                          : palette
                                                              .onSurfaceVariant,
                                                    ),
                                                    const SizedBox(width: 8),
                                                    Expanded(
                                                      child: Text(
                                                        'Lv.${t.level} · ${t.name}',
                                                        style: theme.textTheme
                                                            .labelMedium
                                                            ?.copyWith(
                                                          fontWeight:
                                                              FontWeight.w700,
                                                          color:
                                                              palette.onSurface,
                                                        ),
                                                      ),
                                                    ),
                                                    const SizedBox(width: 8),
                                                    Text(
                                                      days >= t.minDays
                                                          ? 'Đã mở'
                                                          : '${t.minDays} ngày',
                                                      style: theme
                                                          .textTheme.labelSmall
                                                          ?.copyWith(
                                                        color:
                                                            palette.accentInk,
                                                        fontWeight:
                                                            FontWeight.w700,
                                                        fontFeatures: const [
                                                          FontFeature
                                                              .tabularFigures(),
                                                        ],
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                                    ),
                            ),
                          ],
                        ),
                      ),
          ],
        );
      },
    );
  }
}

class _OutfitCollectionSlot extends StatelessWidget {
  const _OutfitCollectionSlot({
    required this.outfit,
    required this.unlocked,
    required this.equipped,
    required this.isDark,
    required this.highContrast,
    required this.onTap,
  });

  final MelbelMonthlyOutfit outfit;
  final bool unlocked;
  final bool equipped;
  final bool isDark;
  final bool highContrast;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    return Semantics(
      button: true,
      label: unlocked
          ? 'Tháng ${outfit.month}, ${outfit.name}${equipped ? ', đang mặc' : ''}'
          : 'Tháng ${outfit.month}, ${outfit.name}, cần ${outfit.requiredDays} ngày để mở',
      child: Material(
        color: MelbelFinchColors.streakSlotBg(isDark),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: equipped
              ? BorderSide(color: palette.sage, width: 2.0)
              : highContrast
                  ? BorderSide(color: palette.controlOutline, width: 1.2)
                  : BorderSide.none,
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(18),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(6, 6, 6, 6),
            child: Stack(
              children: [
                Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Center(
                        child: MelbelMascot(
                          interactive: false,
                          showBackdrop: false,
                          outfitMonth: outfit.month,
                          silhouetteColor: unlocked
                              ? null
                              : MelbelFinchColors.silhouetteColor(isDark),
                          width: 62,
                          height: 56,
                        ),
                      ),
                    ),
                    const SizedBox(height: 2),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        unlocked
                            ? '${outfit.shortLabel} · ${outfit.name}'
                            : '${outfit.shortLabel} · ${outfit.requiredDays}n',
                        maxLines: 1,
                        style: textTheme.labelSmall?.copyWith(
                          fontSize: 11,
                          fontWeight:
                              equipped ? FontWeight.w800 : FontWeight.w700,
                          color: unlocked
                              ? palette.onSurface
                              : palette.onSurfaceVariant,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ],
                ),
                Positioned(
                  top: 0,
                  right: 0,
                  child: unlocked
                      ? (equipped
                          ? Container(
                              width: 18,
                              height: 18,
                              decoration: BoxDecoration(
                                color: palette.sage,
                                shape: BoxShape.circle,
                              ),
                              alignment: Alignment.center,
                              child: Icon(
                                Icons.check_rounded,
                                size: 12,
                                color: palette.onSage,
                              ),
                            )
                          : const SizedBox.shrink())
                      : Icon(
                          Icons.lock_outline_rounded,
                          size: 13,
                          color: palette.onSurfaceVariant.withValues(alpha: 0.7),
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

class _StreakPodiumPainter extends CustomPainter {
  const _StreakPodiumPainter({required this.isDark});
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    final haloPaint = Paint()
      ..color = isDark
          ? const Color(0xFF423462).withValues(alpha: 0.7)
          : const Color(0xFFFFF4CC);
    canvas.drawCircle(Offset(w * 0.5, h * 0.44), 38, haloPaint);

    // Gold laurel sprigs flanking the podium
    final leafPaint = Paint()
      ..color = isDark ? const Color(0xFFEBC76D) : const Color(0xFFF3C64E);
    final stemPaint = Paint()
      ..color = isDark ? const Color(0xFFD9AE48) : const Color(0xFFE0B23A)
      ..strokeWidth = 2.0
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    for (final side in [-1.0, 1.0]) {
      final stem = Path()
        ..moveTo(w * 0.5 + side * 34, h * 0.72)
        ..quadraticBezierTo(
          w * 0.5 + side * 48,
          h * 0.52,
          w * 0.5 + side * 42,
          h * 0.30,
        );
      canvas.drawPath(stem, stemPaint);
      for (var i = 0; i < 4; i++) {
        final t = i / 3.0;
        final cx = w * 0.5 + side * (38 + (1 - (t - 0.5).abs() * 1.4) * 8);
        final cy = h * (0.64 - t * 0.30);
        canvas.save();
        canvas.translate(cx, cy);
        canvas.rotate(side * 0.55);
        canvas.drawOval(
          Rect.fromCenter(center: Offset.zero, width: 8, height: 4.5),
          leafPaint,
        );
        canvas.restore();
      }
    }

    // Cream-gold tiered podium base
    final podiumTop = Paint()
      ..color = isDark ? const Color(0xFF4F4028) : const Color(0xFFFFF0C2);
    final podiumSide = Paint()
      ..color = isDark ? const Color(0xFF392D1B) : const Color(0xFFF3D58D);
    final podiumRect = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset(w * 0.5, h * 0.78), width: 88, height: 22),
      const Radius.circular(11),
    );
    canvas.drawRRect(podiumRect, podiumSide);
    canvas.drawOval(
      Rect.fromCenter(center: Offset(w * 0.5, h * 0.70), width: 88, height: 18),
      podiumTop,
    );

    // Center gold star badge
    final badgePaint = Paint()
      ..color = isDark ? const Color(0xFFF3CA52) : const Color(0xFFF5B722);
    canvas.drawCircle(Offset(w * 0.5, h * 0.80), 8.5, badgePaint);
  }

  @override
  bool shouldRepaint(_StreakPodiumPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

class _StreakNoticeBanner extends StatelessWidget {
  const _StreakNoticeBanner({required this.streak});

  final StreakProvider streak;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final MelbelCardTone tone;
    final String text;
    if (streak.usedFreezeNotice) {
      tone = MelbelCardTone.sage;
      text =
          'Khiên ngủ nướng đã tự động bật hôm qua (còn ${streak.freezeCount}/${StreakProvider.maxFreeze}).';
    } else if (streak.repairPending) {
      tone = MelbelCardTone.amber;
      text =
          'Chờ nối lại nhịp 24h: làm ≥ 2 phút hôm nay để nối chuỗi ${streak.repairPreviousStreak} ngày!';
    } else if (streak.warmupMissedNotice) {
      tone = MelbelCardTone.muted;
      text =
          'Chưa đủ 3 ngày mở chuỗi nên Khiên ngủ nướng (${streak.freezeCount}/${StreakProvider.maxFreeze}) vẫn còn nguyên.';
    } else {
      tone = MelbelCardTone.muted;
      text = 'Bắt đầu nhịp mới thật nhẹ nhàng — thành quả cũ vẫn được giữ.';
    }

    return MelbelCard(
      tone: tone,
      borderRadius: 16,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            text,
            style: theme.textTheme.labelMedium?.copyWith(
              color: tone == MelbelCardTone.amber
                  ? palette.onAmberSoft
                  : palette.onSurface,
              fontWeight: FontWeight.w600,
            ),
          ),
          if (streak.canRepairNow) ...[
            const SizedBox(height: 10),
            PrimaryCta(
              label: streak.isRepairing
                  ? 'Đang nối lại nhịp…'
                  : 'Nối lại nhịp 24h ngay (còn ${streak.repairsLeftThisMonth} lượt)',
              icon: Icons.healing_rounded,
              height: 48,
              onPressed: streak.isRepairing
                  ? null
                  : () async {
                      final messenger = ScaffoldMessenger.maybeOf(context);
                      final err = await streak.repairWithBackend();
                      if (!context.mounted) return;
                      messenger?.showSnackBar(
                        SnackBar(
                          content: Text(
                            err ??
                                'Đã nối lại chuỗi ${streak.effectiveDisplayStreak} ngày!',
                          ),
                          behavior: SnackBarBehavior.floating,
                        ),
                      );
                    },
            ),
          ],
        ],
      ),
    );
  }
}

class _WeekStreakStrip extends StatelessWidget {
  const _WeekStreakStrip({required this.streak, required this.today});

  final StreakProvider streak;
  final DateTime today;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final mondayOffset = today.weekday - 1;
    final weekStart = DateTime(
      today.year,
      today.month,
      today.day - mondayOffset,
    );
    const labels = ['T2', 'T3', 'T4', 'T5', 'T6', 'T7', 'CN'];

    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        for (var i = 0; i < 7; i++)
          () {
            final day = DateTime(
              weekStart.year,
              weekStart.month,
              weekStart.day + i,
            );
            final status = streak.dayStatus(day);
            final isToday = DateUtils.isSameDay(day, today);
            final fillColor = switch (status) {
              StreakDayKind.done => palette.sage,
              StreakDayKind.freeze => palette.surface,
              StreakDayKind.repair => palette.amberSoft,
              null => isToday ? palette.amberSoft : palette.mutedSurface,
            };
            final strokeColor = switch (status) {
              StreakDayKind.freeze => palette.sage,
              StreakDayKind.repair => palette.amber,
              StreakDayKind.done => null,
              null => isToday ? palette.amber : null,
            };

            return Expanded(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.center,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 32,
                      height: 34,
                      child: Stack(
                        clipBehavior: Clip.none,
                        alignment: Alignment.bottomCenter,
                        children: [
                          if (isToday)
                            Positioned(
                              top: -4,
                              child: IgnorePointer(
                                child: CustomPaint(
                                  size: const Size(24, 9),
                                  painter:
                                      _MiniPawRaysPainter(color: palette.amber),
                                ),
                              ),
                            ),
                          SizedBox(
                            width: 28,
                            height: 30,
                            child: CustomPaint(
                              painter: MelbelPawPainter(
                                fillColor: fillColor,
                                strokeColor: strokeColor,
                                strokeWidth: strokeColor != null ? 2.2 : 0,
                                dashed: status == StreakDayKind.repair,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 3),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5,
                        vertical: 1,
                      ),
                      decoration: isToday
                          ? BoxDecoration(
                              color: palette.amberSoft,
                              borderRadius: BorderRadius.circular(999),
                            )
                          : null,
                      child: Text(
                        labels[i],
                        style: theme.textTheme.labelSmall?.copyWith(
                          fontWeight:
                              isToday ? FontWeight.w800 : FontWeight.w500,
                          color: isToday
                              ? palette.amberInk
                              : palette.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          }(),
      ],
    );
  }
}

class _MiniPawRaysPainter extends CustomPainter {
  const _MiniPawRaysPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round;
    final cx = size.width / 2;
    canvas.drawLine(Offset(cx, 1), Offset(cx, 6), paint);
    canvas.drawLine(Offset(cx - 8, 3.5), Offset(cx - 4.5, 7), paint);
    canvas.drawLine(Offset(cx + 8, 3.5), Offset(cx + 4.5, 7), paint);
  }

  @override
  bool shouldRepaint(_MiniPawRaysPainter oldDelegate) =>
      oldDelegate.color != color;
}

/// Calm celebration sheet shown once per day upon completing a focus session
/// (or 2-minute kickoff) that advances warmup or active streak progress.
Future<void> showMelbelStreakCelebration(
  BuildContext context,
  StreakCelebrationEvent event,
) {
  unawaited(MelbelSoundService.instance.playMeow(volume: 0.6));
  final unlocked = event.streakDays >= StreakProvider.unlockDays;
  final eyebrow = event.justUnlocked
      ? 'CHÍNH THỨC MỞ KHÓA CHUỖI'
      : event.restoredFromRepair
          ? 'ĐÃ NỐI LẠI NHỊP THÀNH CÔNG'
          : !unlocked
              ? 'KHỞI ĐỘNG NGÀY ${event.streakDays}/${StreakProvider.unlockDays}'
              : event.evolved
                  ? 'LÊN MỐC MỚI · ${event.tier.name.toUpperCase()}'
                  : 'ĐÃ THẮP SÁNG NHỊP HÔM NAY';
  final headline = event.justUnlocked
      ? 'Mở khóa Chuỗi tập trung!'
      : event.restoredFromRepair
          ? 'Chuỗi cũ đã được nối lại!'
          : !unlocked
              ? 'Còn ${StreakProvider.unlockDays - event.streakDays} ngày nữa để mở chuỗi!'
              : event.evolved
                  ? 'Chạm mốc ${event.tier.name}!'
                  : 'Nhịp hôm nay đã sáng rồi!';
  final bigCount = unlocked
      ? '${event.streakDays} ngày'
      : '${event.streakDays}/${StreakProvider.unlockDays} ngày';
  final double barValue = !unlocked
      ? event.streakDays / StreakProvider.unlockDays
      : event.streakDays >= 100
          ? 1.0
          : ((event.streakDays - event.tier.minDays) /
                  (event.tier.nextTarget - event.tier.minDays).clamp(1, 999))
              .clamp(0.1, 1.0)
              .toDouble();

  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetContext) {
      final theme = Theme.of(sheetContext);
      final palette = sheetContext.melbel;
      final isDark = theme.brightness == Brightness.dark;
      final skyTop = isDark ? const Color(0xFF282040) : const Color(0xFF7C59D4);
      final skyBottom =
          isDark ? const Color(0xFF1B152C) : const Color(0xFF5635AD);
      final haloColor =
          isDark ? const Color(0xFF7D6229) : const Color(0xFFF6D76B);
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 22),
          child: MelbelEntrance(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.fromLTRB(18, 18, 18, 20),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(28),
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [skyTop, skyBottom],
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        Positioned.fill(
                          child: CustomPaint(
                            painter: _FinchSunburstPainter(
                              rayColor: Colors.white.withValues(
                                alpha: isDark ? 0.06 : 0.14,
                              ),
                            ),
                          ),
                        ),
                        Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 9,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(18),
                                boxShadow: [
                                  BoxShadow(
                                    color:
                                        Colors.black.withValues(alpha: 0.10),
                                    blurRadius: 10,
                                    offset: const Offset(0, 4),
                                  ),
                                ],
                              ),
                              child: Text(
                                event.tier.whisper,
                                textAlign: TextAlign.center,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: const Color(0xFF1E1A26),
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            const SizedBox(height: 12),
                            SizedBox(
                              width: 132,
                              height: 120,
                              child: Stack(
                                alignment: Alignment.center,
                                children: [
                                  CustomPaint(
                                    size: const Size(124, 124),
                                    painter:
                                        _ScallopedSunPainter(color: haloColor),
                                  ),
                                  const MelbelMascot(
                                    expression: CatExpression.happy,
                                    showBackdrop: false,
                                    width: 96,
                                    height: 86,
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              bigCount,
                              style: theme.textTheme.displaySmall?.copyWith(
                                color: Colors.white,
                                fontWeight: FontWeight.w800,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              eyebrow,
                              textAlign: TextAlign.center,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: Colors.white.withValues(alpha: 0.90),
                                fontWeight: FontWeight.w800,
                                letterSpacing: 0.8,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                  Text(
                    headline,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w800,
                      color: palette.onSurface,
                    ),
                  ),
                  if (event.earnedFreeze) ...[
                    const SizedBox(height: 10),
                    const MelbelStatusPill(
                      label: 'Tặng thêm +1 Khiên ngủ nướng',
                      icon: Icons.shield_outlined,
                      tone: MelbelCardTone.amber,
                    ),
                  ],
                  const SizedBox(height: 14),
                  MelbelAnimatedProgressBar(
                    value: barValue,
                    height: 8,
                    semanticsLabel: 'Tiến độ chuỗi tập trung',
                  ),
                  const SizedBox(height: 18),
                  PrimaryCta(
                    label: 'Tiếp tục cùng Melbel',
                    onPressed: () => Navigator.of(sheetContext).pop(),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}

class _FinchSunburstPainter extends CustomPainter {
  const _FinchSunburstPainter({required this.rayColor});

  final Color rayColor;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width * 0.5, size.height * 0.52);
    final radius = size.longestSide * 0.95;
    final rayPaint = Paint()..color = rayColor;
    const rays = 12;
    for (var i = 0; i < rays; i++) {
      final start = (i * 2 * math.pi) / rays;
      final path = Path()
        ..moveTo(center.dx, center.dy)
        ..lineTo(
          center.dx + radius * math.cos(start),
          center.dy + radius * math.sin(start),
        )
        ..lineTo(
          center.dx + radius * math.cos(start + 0.17),
          center.dy + radius * math.sin(start + 0.17),
        )
        ..close();
      canvas.drawPath(path, rayPaint);
    }

    const confetti = [
      (0.12, 0.24, 0.25, Color(0xFFF7D464)),
      (0.86, 0.20, -0.35, Color(0xFFC9B6F7)),
      (0.16, 0.68, -0.25, Color(0xFFE5B43B)),
      (0.84, 0.66, 0.30, Color(0xFFFFFDFA)),
      (0.24, 0.44, 0.50, Color(0xFF9F82E8)),
      (0.76, 0.42, -0.45, Color(0xFFF7D464)),
    ];
    for (final (nx, ny, angle, color) in confetti) {
      canvas.save();
      canvas.translate(size.width * nx, size.height * ny);
      canvas.rotate(angle);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          const Rect.fromLTWH(-6, -3, 12, 6),
          const Radius.circular(2),
        ),
        Paint()..color = color,
      );
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_FinchSunburstPainter oldDelegate) =>
      oldDelegate.rayColor != rayColor;
}

class _ScallopedSunPainter extends CustomPainter {
  const _ScallopedSunPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final outer = size.width * 0.48;
    final inner = size.width * 0.39;
    const spikes = 12;
    final path = Path();
    for (var i = 0; i < spikes * 2; i++) {
      final r = i.isEven ? outer : inner;
      final a = (i * math.pi) / spikes - math.pi / 2;
      final pt = Offset(center.dx + r * math.cos(a), center.dy + r * math.sin(a));
      if (i == 0) {
        path.moveTo(pt.dx, pt.dy);
      } else {
        path.lineTo(pt.dx, pt.dy);
      }
    }
    path.close();
    canvas.drawPath(path, Paint()..color = color);
    canvas.drawCircle(
      center,
      inner * 0.94,
      Paint()..color = Colors.white.withValues(alpha: 0.20),
    );
  }

  @override
  bool shouldRepaint(_ScallopedSunPainter oldDelegate) =>
      oldDelegate.color != color;
}

/// Dismissible first-time feature introduction card for [HomeScreen].
class MelbelStreakIntroCard extends StatelessWidget {
  const MelbelStreakIntroCard({
    required this.streak,
    required this.onLearnMore,
    required this.onDismiss,
    super.key,
  });

  final StreakProvider streak;
  final VoidCallback onLearnMore;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = context.melbel;
    final days = streak.effectiveDisplayStreak;
    return MelbelCard(
      tone: MelbelCardTone.sage,
      borderRadius: 24,
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Flexible(
                child: MelbelStatusPill(
                  label: 'Mới · Nhịp cùng Melbel',
                  icon: Icons.auto_awesome_rounded,
                  tone: MelbelCardTone.amber,
                ),
              ),
              const SizedBox(width: 8),
              MelbelIconObjectButton(
                icon: Icons.visibility_off_outlined,
                tooltip: 'Ẩn thẻ Streak',
                size: 44,
                tone: MelbelCardTone.neutral,
                onPressed: onDismiss,
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            'Giữ 3 ngày liên tiếp để mở Streak',
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w700,
              color: palette.onSageSoft,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '≥ 2 phút/ngày · có Khiên & nối nhịp 24h.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: palette.onSurfaceVariant,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: Wrap(
              spacing: 12,
              runSpacing: 8,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 24,
                      height: 26,
                      child: CustomPaint(
                        painter: MelbelPawPainter(
                          fillColor: palette.amberSoft,
                          strokeColor: palette.amber,
                          strokeWidth: 2.2,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '$days/${StreakProvider.unlockDays} ngày',
                      style: theme.textTheme.labelLarge?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: palette.accentInk,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
                MelbelIconObjectButton(
                  icon: Icons.auto_stories_rounded,
                  tooltip: 'Xem giới thiệu',
                  size: 48,
                  tone: MelbelCardTone.neutral,
                  onPressed: onLearnMore,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Illustrated bottom sheet introducing the 3-day unlock rule, ADHD-safe
/// protection layers, and Melbel's evolution milestones.
Future<void> showMelbelStreakGuide(
  BuildContext context, {
  StreakProvider? streak,
  bool showOpenStreakCta = false,
}) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) {
        final theme = Theme.of(sheetContext);
        final palette = sheetContext.melbel;
        final maxH = MediaQuery.sizeOf(sheetContext).height * 0.84;
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxH),
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 4, 12, 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'GIỚI THIỆU TÍNH NĂNG',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: palette.accentInk,
                                fontWeight: FontWeight.w700,
                                letterSpacing: 0.6,
                              ),
                            ),
                            Text(
                              'Nhịp cùng Melbel (Streak)',
                              style: theme.textTheme.titleLarge?.copyWith(
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: 'Đóng',
                        constraints:
                            const BoxConstraints(minWidth: 48, minHeight: 48),
                        onPressed: () => Navigator.of(sheetContext).pop(),
                        icon: const Icon(Icons.close_rounded),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
                    children: [
                      MelbelCard(
                        tone: MelbelCardTone.sage,
                        borderRadius: 22,
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          children: [
                            const MelbelMascot(
                              expression: CatExpression.happy,
                              width: 88,
                              height: 78,
                            ),
                            const SizedBox(height: 12),
                            Wrap(
                              spacing: 10,
                              runSpacing: 8,
                              alignment: WrapAlignment.center,
                              children: [
                                _GuidePawLegendChip(
                                  label: 'Giữ nhịp',
                                  fill: palette.sage,
                                ),
                                _GuidePawLegendChip(
                                  label: 'Khiên ngủ nướng',
                                  fill: palette.surface,
                                  stroke: palette.sage,
                                ),
                                _GuidePawLegendChip(
                                  label: 'Chờ nối 24h',
                                  fill: palette.amberSoft,
                                  stroke: palette.amber,
                                  dashed: true,
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                      const _GuideRuleCard(
                        step: '1',
                        title: '3 ngày liên tiếp mở chuỗi (≥ 2 phút/ngày)',
                        description:
                            'Làm ≥ 2 phút/ngày trong 3 ngày liên tiếp để bật chuỗi.',
                      ),
                      const _GuideRuleCard(
                        step: '2',
                        title: 'Tầng 1 · Khiên ngủ nướng tự động',
                        description:
                            'Lỡ 1 ngày sẽ tự bật Khiên giữ chuỗi (tối đa 2 khiên).',
                      ),
                      const _GuideRuleCard(
                        step: '3',
                        title: 'Tầng 2 · Nối lại nhịp trong 24h',
                        description:
                            'Hết khiên vẫn có 24h làm ≥ 2 phút để nối tiếp (2 lượt/tháng).',
                      ),
                      const _GuideRuleCard(
                        step: '4',
                        title: 'Tầng 3 · Tiến hoá Melbel & Giữ thành quả',
                        description:
                            '5 mốc tiến hoá (3–100 ngày). Nghỉ dài vẫn giữ kỷ lục.',
                      ),
                      const SizedBox(height: 8),
                      PrimaryCta(
                        label: 'Đã hiểu · Bắt đầu giữ nhịp',
                        onPressed: () {
                          if (streak != null) {
                            unawaited(streak.dismissIntro());
                          }
                          Navigator.of(sheetContext).pop();
                        },
                      ),
                      if (showOpenStreakCta && streak != null) ...[
                        const SizedBox(height: 10),
                        SecondaryCta(
                          label: 'Xem chuỗi của tôi',
                          onPressed: () {
                            Navigator.of(sheetContext).pop();
                            showMelbelStreakSheet(context, streak);
                          },
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );

class _GuidePawLegendChip extends StatelessWidget {
  const _GuidePawLegendChip({
    required this.label,
    required this.fill,
    this.stroke,
    this.dashed = false,
  });

  final String label;
  final Color fill;
  final Color? stroke;
  final bool dashed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = context.melbel;
    final highContrast = MediaQuery.highContrastOf(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: BorderRadius.circular(999),
        border: highContrast ? Border.all(color: palette.controlOutline) : null,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 14,
            height: 16,
            child: CustomPaint(
              painter: MelbelPawPainter(
                fillColor: fill,
                strokeColor: stroke,
                strokeWidth: stroke != null ? 2.4 : 0,
                dashed: dashed,
              ),
            ),
          ),
          const SizedBox(width: 6),
          Text(
            label,
            style: theme.textTheme.labelSmall?.copyWith(
              fontWeight: FontWeight.w600,
              color: palette.onSurface,
            ),
          ),
        ],
      ),
    );
  }
}

class _GuideRuleCard extends StatelessWidget {
  const _GuideRuleCard({
    required this.step,
    required this.title,
    required this.description,
  });

  final String step;
  final String title;
  final String description;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = context.melbel;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: MelbelCard(
        borderRadius: 20,
        padding: const EdgeInsets.all(14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                color: palette.sageSoft,
                shape: BoxShape.circle,
              ),
              alignment: Alignment.center,
              child: Text(
                step,
                style: theme.textTheme.labelLarge?.copyWith(
                  fontWeight: FontWeight.w800,
                  color: palette.accentInk,
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    description,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: palette.onSurfaceVariant,
                      height: 1.4,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
