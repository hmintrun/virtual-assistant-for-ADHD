import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show PathMetric;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/responsive_layout.dart';
import '../core/theme.dart';
import '../providers/streak_provider.dart';
import '../services/melbel_sound_service.dart';
import 'melbel_artwork.dart';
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
  bool _showMedals = false;
  bool _medalsToggledByUser = false;
  bool _showCloset = false;
  bool _closetToggledByUser = false;
  String? _heroWhisper;

  @override
  void initState() {
    super.initState();
    _showMedals = widget.streak.isUnlocked;
    _showCloset =
        widget.streak.unlockedOutfitCount > 0 || widget.streak.isUnlocked;
  }

  @override
  void didUpdateWidget(covariant MelbelStreakJournalBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_medalsToggledByUser && widget.streak.isUnlocked) {
      _showMedals = true;
    }
    if (!_closetToggledByUser &&
        (widget.streak.unlockedOutfitCount > 0 || widget.streak.isUnlocked)) {
      _showCloset = true;
    }
  }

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
        final cardColor = palette.surface;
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
          progressRatio = (days / tier.nextTarget).clamp(0.0, 1.0).toDouble();
          progressLabel = 'Mốc ${tier.nextTarget} ngày';
          progressRatioText = '$days/${tier.nextTarget}';
        }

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
        const weekdayLabels = ['T2', 'T3', 'T4', 'T5', 'T6', 'T7', 'CN'];
        const milestoneBadges = [3, 7, 14, 30, 60, 100];
        final daysToTarget = (tier.nextTarget - days).clamp(0, 999);
        final milestoneText = !unlocked
            ? 'Còn ${(StreakProvider.unlockDays - days).clamp(1, 3)} ngày mở chuỗi'
            : days >= 100
                ? 'Mốc ${tier.name} · $days ngày'
                : 'Còn $daysToTarget ngày · mốc ${tier.nextTarget}';

        Widget buildIntegratedStat({
          required String iconName,
          required Color iconColor,
          required String label,
          required String value,
        }) =>
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        MelbelPackIcon(
                          iconName,
                          size: 18,
                          color: iconColor,
                        ),
                        const SizedBox(width: 5),
                        Flexible(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Text(
                              label,
                              maxLines: 1,
                              softWrap: false,
                              style: theme.textTheme.labelMedium?.copyWith(
                                fontSize: 14.5,
                                color: palette.onSurfaceVariant,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        value,
                        maxLines: 1,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontSize: 17.5,
                          color: palette.onSurface,
                          fontWeight: FontWeight.w900,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );

        final hasUnlockedCollection =
            streak.unlockedOutfitCount > 0 || streak.isUnlocked;
        final medalsExpanded = _medalsToggledByUser
            ? _showMedals
            : (streak.isUnlocked || _showMedals);
        final unlockedMedalsCount =
            milestoneBadges.where((targetDays) => days >= targetDays).length;
        final closetExpanded =
            _closetToggledByUser ? _showCloset : (hasUnlockedCollection || _showCloset);
        return ListView(
          padding: widget.padding,
          children: [
            // 1. Illustrated Sanctuary Hero Card
            MelbelCard(
              color: cardColor,
              lipColor: lipColor,
              borderRadius: 24,
              padding: EdgeInsets.zero,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(23),
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: IgnorePointer(
                        child: RepaintBoundary(
                          child: CustomPaint(
                            painter: _StreakPodiumPainter(
                              isDark: isDark,
                              showPodium: false,
                            ),
                          ),
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (_heroWhisper != null)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 6),
                              child: Center(
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 4,
                                  ),
                                  decoration: BoxDecoration(
                                    color:
                                        palette.surface.withValues(alpha: 0.96),
                                    borderRadius: BorderRadius.circular(999),
                                    border: Border.all(
                                      color: palette.hairline,
                                    ),
                                  ),
                                  child: Text(
                                    _heroWhisper!,
                                    maxLines: 2,
                                    textAlign: TextAlign.center,
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      fontSize: 14,
                                      color: palette.onSurface,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              Expanded(
                                flex: 6,
                                child: SizedBox(
                                  height: 100,
                                  child: Stack(
                                    clipBehavior: Clip.none,
                                    alignment: Alignment.bottomCenter,
                                    children: [
                                      Positioned.fill(
                                        child: IgnorePointer(
                                          child: RepaintBoundary(
                                            child: CustomPaint(
                                              painter: _HeroLaurelPodiumPainter(
                                                isDark: isDark,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                      Positioned(
                                        bottom: 12,
                                        child: MelbelMascot(
                                          key: _portraitKey,
                                          pose: equippedMonth == null
                                              ? MelbelPose.proudScarf
                                              : MelbelPose.sitting,
                                          expression: CatExpression.neutral,
                                          outfitMonth: equippedMonth,
                                          width: 86,
                                          height: 78,
                                          showBackdrop: false,
                                          onPetted: (whisper) => setState(
                                            () => _heroWhisper = whisper,
                                          ),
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
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: palette.amberSoft,
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: Text(
                                      'Lv.${tier.level} · ${tier.name}',
                                      maxLines: 1,
                                      style:
                                          theme.textTheme.labelSmall?.copyWith(
                                        fontSize: 13.5,
                                        color: palette.onAmberSoft,
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 4),
                                FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(
                                    unlocked
                                        ? '$days ngày'
                                        : '$days/${StreakProvider.unlockDays}',
                                    style:
                                        theme.textTheme.displaySmall?.copyWith(
                                      fontSize: 29,
                                      fontWeight: FontWeight.w900,
                                      letterSpacing: -0.7,
                                      color: palette.onSurface,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 5),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 4,
                                  ),
                                  decoration: BoxDecoration(
                                    color: palette.sageSoft,
                                    borderRadius: BorderRadius.circular(999),
                                    border: Border.all(
                                      color: palette.sage.withValues(
                                        alpha: isDark ? 0.45 : 0.24,
                                      ),
                                    ),
                                  ),
                                  child: Text(
                                    unlocked ? 'liên tiếp' : 'khởi động',
                                    style: theme.textTheme.labelLarge?.copyWith(
                                      fontSize: 15,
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
                    ],
                  ),
                ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 6),
            // 1b. Compact 3-column stats card
            MelbelCard(
              color: cardColor,
              lipColor: lipColor,
              borderRadius: 20,
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
              child: IntrinsicHeight(
                child: Row(
                  children: [
                    buildIntegratedStat(
                      iconName: 'trophy',
                      iconColor: palette.amberInk,
                      label: 'Kỷ lục',
                      value: '${streak.longestStreak}',
                    ),
                    VerticalDivider(
                      width: 6,
                      thickness: 1,
                      color: palette.hairline,
                    ),
                    buildIntegratedStat(
                      iconName: 'shield',
                      iconColor: palette.accentInk,
                      label: 'Khiên',
                      value:
                          '${streak.freezeCount}/${StreakProvider.maxFreeze}',
                    ),
                    VerticalDivider(
                      width: 6,
                      thickness: 1,
                      color: palette.hairline,
                    ),
                    buildIntegratedStat(
                      iconName: 'calendar',
                      iconColor: palette.amberInk,
                      label: 'Tháng này',
                      value: '${streak.activeDaysInMonth(now)}/30',
                    ),
                  ],
                ),
              ),
            ),
            if (hasAlertNotice) ...[
              const SizedBox(height: 6),
              _StreakNoticeBanner(streak: streak),
            ],
            const SizedBox(height: 6),
            // 2. Illustrated 7-Day Cat-Paw Medallion & Progress Card
            MelbelCard(
              color: cardColor,
              lipColor: lipColor,
              borderRadius: 22,
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
              onTap: () {
                HapticFeedback.selectionClick();
                setState(() => _showWeekDetail = !_showWeekDetail);
              },
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      const MelbelPackIcon('paw_done', size: 22),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Nhịp tuần này',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontSize: 16.5,
                            fontWeight: FontWeight.w800,
                            color: palette.onSurface,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: palette.sageSoft,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          progressRatioText,
                          style: theme.textTheme.labelMedium?.copyWith(
                            fontSize: 14.5,
                            color: palette.accentInk,
                            fontWeight: FontWeight.w800,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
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
                          final isToday = DateUtils.isSameDay(day, now);
                          final isDone = status == StreakDayKind.done;
                          final isFreeze = status == StreakDayKind.freeze;
                          final isRepair = status == StreakDayKind.repair;
                          final pawIconName = isDone
                              ? 'paw_done'
                              : isFreeze
                                  ? 'paw_protected'
                                  : isRepair || isToday
                                      ? 'paw_today'
                                      : 'paw_pending';
                          return Expanded(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  MelbelPackIcon(
                                    pawIconName,
                                    size: 30,
                                    bounceOnTap: true,
                                  ),
                                  const SizedBox(height: 4),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 1.5,
                                    ),
                                    decoration: isToday
                                        ? BoxDecoration(
                                            color: palette.amberSoft,
                                            borderRadius:
                                                BorderRadius.circular(999),
                                          )
                                        : null,
                                    child: Text(
                                      weekdayLabels[i],
                                      style:
                                          theme.textTheme.labelSmall?.copyWith(
                                        fontSize: 14,
                                        fontWeight: isToday || isDone
                                            ? FontWeight.w800
                                            : FontWeight.w600,
                                        color: isToday
                                            ? palette.onAmberSoft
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
                  ),
                  const SizedBox(height: 8),
                  MelbelAnimatedProgressBar(
                    value: progressRatio,
                    height: 10,
                    semanticsLabel: progressLabel,
                  ),
                  AnimatedSize(
                    duration: reducedMotion
                        ? Duration.zero
                        : const Duration(milliseconds: 220),
                    curve: Curves.easeOutCubic,
                    alignment: Alignment.topCenter,
                    child: !_showWeekDetail
                        ? const SizedBox(width: double.infinity, height: 0)
                        : Padding(
                            padding: const EdgeInsets.only(top: 10),
                            child: Container(
                              width: double.infinity,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 9,
                              ),
                              decoration: BoxDecoration(
                                color: palette.mutedSurface,
                                borderRadius: BorderRadius.circular(14),
                              ),
                              child: Text(
                                'Hoàn thành phiên ≥ 2 phút mỗi ngày để thắp sáng dấu chân Melbel.',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  fontSize: 15,
                                  color: palette.onSurface,
                                ),
                              ),
                            ),
                          ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            MelbelCard(
              color: cardColor,
              lipColor: lipColor,
              borderRadius: 20,
              padding: EdgeInsets.zero,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SwitchListTile(
                    dense: true,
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
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w700,
                        color: palette.onSurface,
                      ),
                    ),
                  ),
                  const MelbelFlatDivider(indent: 48),
                  InkWell(
                    borderRadius: BorderRadius.vertical(
                      bottom: Radius.circular(_showTiers ? 0 : 20),
                    ),
                    onTap: () {
                      HapticFeedback.selectionClick();
                      setState(() => _showTiers = !_showTiers);
                    },
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 48),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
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
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontSize: 15.5,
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
                        ? const SizedBox(width: double.infinity, height: 0)
                        : Padding(
                            padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                            child: Column(
                              children: [
                                for (final t in StreakProvider.tiers)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 6),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12,
                                        vertical: 10,
                                      ),
                                      decoration: BoxDecoration(
                                        color: tier.level == t.level
                                            ? palette.sageSoft
                                            : palette.mutedSurface,
                                        borderRadius: BorderRadius.circular(14),
                                      ),
                                      child: Row(
                                        children: [
                                          Icon(
                                            days >= t.minDays
                                                ? Icons.check_circle_rounded
                                                : Icons.lock_outline_rounded,
                                            size: 18,
                                            color: days >= t.minDays
                                                ? palette.accentInk
                                                : palette.onSurfaceVariant,
                                          ),
                                          const SizedBox(width: 8),
                                          Expanded(
                                            child: Text(
                                              'Lv.${t.level} · ${t.name}',
                                              style: theme.textTheme.labelLarge
                                                  ?.copyWith(
                                                fontSize: 16,
                                                fontWeight: FontWeight.w700,
                                                color: palette.onSurface,
                                              ),
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                          Text(
                                            days >= t.minDays
                                                ? 'Đã mở'
                                                : '${t.minDays} ngày',
                                            style: theme.textTheme.labelMedium
                                                ?.copyWith(
                                              fontSize: 15,
                                              color: palette.accentInk,
                                              fontWeight: FontWeight.w700,
                                              fontFeatures: const [
                                                FontFeature.tabularFigures(),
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
            const SizedBox(height: 6),
            // 3. Collapsible Milestone Medal Shelf (placed at bottom rewards section)
            MelbelCard(
              tone: medalsExpanded
                  ? MelbelCardTone.amber
                  : MelbelCardTone.neutral,
              lipColor: lipColor,
              borderRadius: 20,
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      const MelbelPackIcon('medal_unlocked', size: 20),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          medalsExpanded ? milestoneText : 'Huy chương',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontSize: 15,
                            color: medalsExpanded
                                ? palette.onAmberSoft
                                : palette.onSurface,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                      if (!medalsExpanded) ...[
                        const SizedBox(width: 4),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: palette.amberSoft,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            '$unlockedMedalsCount/${milestoneBadges.length}',
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: palette.amberInk,
                              fontWeight: FontWeight.w800,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(width: 4),
                      InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: () {
                          HapticFeedback.selectionClick();
                          setState(() {
                            _medalsToggledByUser = true;
                            _showMedals = !medalsExpanded;
                          });
                        },
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(minHeight: 36),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 6,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  medalsExpanded
                                      ? Icons.expand_less_rounded
                                      : Icons.expand_more_rounded,
                                  size: 16,
                                  color: palette.accentInk,
                                ),
                                const SizedBox(width: 2),
                                Text(
                                  medalsExpanded ? 'Thu gọn' : 'Mở xem',
                                  style: theme.textTheme.labelLarge?.copyWith(
                                    color: palette.accentInk,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (medalsExpanded) ...[
                    const SizedBox(height: 10),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        for (final targetDays in milestoneBadges)
                          Expanded(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  MelbelPackIcon(
                                    days >= targetDays
                                        ? 'medal_unlocked'
                                        : 'medal_locked',
                                    size: 36,
                                    bounceOnTap: true,
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    '${targetDays}n',
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      fontSize: 13.5,
                                      fontWeight: days >= targetDays
                                          ? FontWeight.w800
                                          : FontWeight.w600,
                                      color: days >= targetDays
                                          ? palette.onAmberSoft
                                          : palette.amberInk
                                              .withValues(alpha: 0.72),
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 14),
            // 4. 12-Month Outfit Collection Closet (locked = dark silhouette)
            MelbelSectionHeader(
              'Tủ đồ của Melbel',
              leading: MelbelPackIcon(
                'hanger',
                size: 20,
                color: palette.onSurface,
              ),
              padding: const EdgeInsets.fromLTRB(2, 0, 2, 8),
              trailing: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 4,
                ),
                decoration: BoxDecoration(
                  color: palette.sageSoft,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: palette.sage.withValues(alpha: isDark ? 0.45 : 0.24),
                  ),
                ),
                child: Text(
                  '${streak.unlockedOutfitCount}/12',
                  style: theme.textTheme.labelMedium?.copyWith(
                    fontSize: 15,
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
                      12,
                      18,
                      12,
                      14,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                'Trang phục 12 tháng',
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontSize: 16.5,
                                  fontWeight: FontWeight.w800,
                                  color: palette.onSurface,
                                ),
                              ),
                            ),
                            TextButton.icon(
                              style: TextButton.styleFrom(
                                minimumSize: const Size(48, 36),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                ),
                              ),
                              onPressed: () {
                                HapticFeedback.selectionClick();
                                setState(() {
                                  _closetToggledByUser = true;
                                  _showCloset = !closetExpanded;
                                });
                              },
                              icon: Icon(
                                closetExpanded
                                    ? Icons.expand_less_rounded
                                    : Icons.expand_more_rounded,
                                size: 18,
                              ),
                              label: Text(closetExpanded ? 'Thu gọn' : 'Mở xem'),
                            ),
                            IconButton(
                              tooltip: 'Cách mở khóa trang phục',
                              constraints: const BoxConstraints(
                                minWidth: 44,
                                minHeight: 44,
                              ),
                              padding: EdgeInsets.zero,
                              onPressed: () {
                                ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                                  const SnackBar(
                                    content: Text(
                                      'Mỗi 30 ngày giữ chuỗi (1 tháng) sẽ mở khóa 1 trang phục mới cho Melbel.',
                                    ),
                                    behavior: SnackBarBehavior.floating,
                                  ),
                                );
                              },
                              icon: Icon(
                                Icons.info_rounded,
                                size: 21,
                                color: claspColor,
                              ),
                            ),
                          ],
                        ),
                        if (!closetExpanded) ...[
                          const SizedBox(height: 6),
                          Text(
                            'Mỗi 30 ngày giữ chuỗi sẽ mở khóa 1 trang phục cho Melbel. Chạm "Mở xem" để xem bộ sưu tập.',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: palette.onSurfaceVariant,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ] else ...[
                          SizedBox(
                            height: 12,
                            child: RepaintBoundary(
                              child: CustomPaint(
                                painter: _ClosetRodPainter(
                                  railColor: palette.hairline,
                                  accentColor: palette.amber,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 6),
                          Column(
                            children: [
                              for (var row = 0; row < 4; row++) ...[
                                if (row > 0) const SizedBox(height: 8),
                                Row(
                                  children: [
                                    for (var col = 0; col < 3; col++) ...[
                                      if (col > 0) const SizedBox(width: 8),
                                      Expanded(
                                        child: SizedBox(
                                          height: 94,
                                          child: () {
                                            final outfit =
                                                StreakProvider.monthlyOutfits[
                                                    row * 3 + col];
                                            final outfitUnlocked = streak
                                                .isOutfitUnlocked(outfit.month);
                                            final isEquipped =
                                                equippedMonth == outfit.month;
                                            return _OutfitCollectionSlot(
                                              outfit: outfit,
                                              unlocked: outfitUnlocked,
                                              equipped: isEquipped,
                                              isDark: isDark,
                                              highContrast: highContrast,
                                              onTap: () {
                                                HapticFeedback.selectionClick();
                                                if (!outfitUnlocked) {
                                                  ScaffoldMessenger.maybeOf(
                                                          context)
                                                      ?.showSnackBar(
                                                    SnackBar(
                                                      content: Text(
                                                        'Giữ chuỗi ${outfit.requiredDays} ngày (Tháng ${outfit.month}) để mở "${outfit.name}" cho Melbel!',
                                                      ),
                                                      behavior: SnackBarBehavior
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
                                                  _portraitKey.currentState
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
                                ? equippedOutfit.name
                                : 'Mở khóa mỗi 30 ngày',
                            textAlign: TextAlign.center,
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontSize: 15,
                              color: palette.onSurfaceVariant,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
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
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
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
          ],
        );
      },
    );
  }
}

class _OutfitCollectionSlot extends StatefulWidget {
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
  State<_OutfitCollectionSlot> createState() => _OutfitCollectionSlotState();
}

class _OutfitCollectionSlotState extends State<_OutfitCollectionSlot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _anim = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 420),
  );

  @override
  void dispose() {
    _anim.dispose();
    super.dispose();
  }

  void _handleTap() {
    if (!MediaQuery.disableAnimationsOf(context)) {
      _anim.forward(from: 0);
    }
    widget.onTap();
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    return Semantics(
      button: true,
      label: widget.unlocked
          ? 'Tháng ${widget.outfit.month}, ${widget.outfit.name}${widget.equipped ? ', đang mặc' : ''}'
          : 'Tháng ${widget.outfit.month}, ${widget.outfit.name}, cần ${widget.outfit.requiredDays} ngày để mở',
      child: Material(
        color: widget.unlocked && widget.equipped
            ? Color.lerp(palette.sageSoft, palette.amberSoft, 0.25)
            : palette.sageSoft,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: widget.equipped
              ? BorderSide(color: palette.sage, width: 2.0)
              : widget.highContrast
                  ? BorderSide(color: palette.controlOutline, width: 1.2)
                  : BorderSide.none,
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: _handleTap,
          borderRadius: BorderRadius.circular(18),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(6, 5, 6, 5),
            child: Stack(
              children: [
                Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Center(
                        child: AnimatedBuilder(
                          animation: _anim,
                          builder: (context, child) {
                            final t = _anim.value;
                            if (t == 0 || t == 1 || reducedMotion) {
                              return child!;
                            }
                            if (widget.unlocked) {
                              final hop = math.sin(t * math.pi) * (1 - t * 0.4);
                              final wave =
                                  math.sin(t * math.pi * 2) * (1 - t);
                              return Transform.translate(
                                offset: Offset(0, -5.5 * hop),
                                child: Transform.rotate(
                                  angle:
                                      0.07 * math.sin(t * math.pi * 3) * (1 - t),
                                  child: Transform.scale(
                                    scaleX: 1.0 + 0.1 * wave,
                                    scaleY: 1.0 - 0.08 * wave,
                                    child: child,
                                  ),
                                ),
                              );
                            }
                            final shake =
                                math.sin(t * math.pi * 4) * (1 - t);
                            return Transform.translate(
                              offset: Offset(4.5 * shake, 0),
                              child: Transform.rotate(
                                angle: 0.06 * shake,
                                child: child,
                              ),
                            );
                          },
                          child: MelbelMascot(
                            interactive: false,
                            showBackdrop: false,
                            outfitMonth: widget.outfit.month,
                            silhouetteColor: widget.unlocked
                                ? null
                                : MelbelFinchColors.silhouetteColor(
                                    widget.isDark,
                                  ),
                            width: 58,
                            height: 52,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 2),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        widget.unlocked
                            ? '${widget.outfit.shortLabel} · ${widget.outfit.name}'
                            : '${widget.outfit.shortLabel} · ${widget.outfit.requiredDays}n',
                        maxLines: 1,
                        style: textTheme.labelSmall?.copyWith(
                          fontSize: 14,
                          fontWeight: widget.equipped
                              ? FontWeight.w800
                              : FontWeight.w700,
                          color: widget.unlocked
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
                  child: widget.unlocked
                      ? (widget.equipped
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
                      : MelbelPackIcon(
                          'lock',
                          size: 13,
                          color:
                              palette.onSurfaceVariant.withValues(alpha: 0.72),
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
  const _StreakPodiumPainter({
    required this.isDark,
    this.showPodium = true,
  });
  final bool isDark;
  final bool showPodium;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    // 1. Twilight / sunlit lavender sky backdrop gradient
    final skyPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: isDark
            ? const [Color(0xFF2B2040), Color(0xFF3E2D59)]
            : const [Color(0xFFEDE0FC), Color(0xFFFFF8EB)],
      ).createShader(Rect.fromLTWH(0, 0, w, h));
    canvas.drawRect(Rect.fromLTWH(0, 0, w, h), skyPaint);

    // 2. Layered rolling pastel meadow hills
    final farHill = Path()
      ..moveTo(0, h * 0.72)
      ..quadraticBezierTo(w * 0.28, h * 0.56, w * 0.56, h * 0.68)
      ..quadraticBezierTo(w * 0.82, h * 0.78, w, h * 0.62)
      ..lineTo(w, h)
      ..lineTo(0, h)
      ..close();
    canvas.drawPath(
      farHill,
      Paint()
        ..color = isDark
            ? const Color(0xFF473364).withValues(alpha: 0.72)
            : const Color(0xFFE4D2FC).withValues(alpha: 0.7),
    );

    final nearHill = Path()
      ..moveTo(0, h * 0.84)
      ..quadraticBezierTo(w * 0.34, h * 0.74, w * 0.68, h * 0.84)
      ..quadraticBezierTo(w * 0.86, h * 0.88, w, h * 0.80)
      ..lineTo(w, h)
      ..lineTo(0, h)
      ..close();
    canvas.drawPath(
      nearHill,
      Paint()
        ..color = isDark
            ? const Color(0xFF533B74).withValues(alpha: 0.65)
            : const Color(0xFFFFF1CE).withValues(alpha: 0.72),
    );

    // 3. Twinkling 4-point stars + crescent moon / sun halo
    final starColor =
        isDark ? const Color(0xFFF3CA52) : const Color(0xFFF5B923);
    void drawStar(Offset c, double r, Color color) {
      final path = Path()
        ..moveTo(c.dx, c.dy - r)
        ..quadraticBezierTo(c.dx, c.dy, c.dx + r, c.dy)
        ..quadraticBezierTo(c.dx, c.dy, c.dx, c.dy + r)
        ..quadraticBezierTo(c.dx, c.dy, c.dx - r, c.dy)
        ..quadraticBezierTo(c.dx, c.dy, c.dx, c.dy - r)
        ..close();
      canvas.drawPath(path, Paint()..color = color);
    }

    drawStar(Offset(w * 0.12, h * 0.22), 5.5, starColor.withValues(alpha: 0.9));
    drawStar(
      Offset(w * 0.45, h * 0.16),
      4.0,
      (isDark ? const Color(0xFFD0ACF5) : const Color(0xFF8B62D9))
          .withValues(alpha: 0.75),
    );
    drawStar(Offset(w * 0.88, h * 0.20), 6.0, starColor.withValues(alpha: 0.9));
    drawStar(
      Offset(w * 0.72, h * 0.30),
      3.5,
      (isDark ? const Color(0xFFD0ACF5) : const Color(0xFF8B62D9))
          .withValues(alpha: 0.6),
    );

    // Podium center under Melbel when custom outfit MelbelMascot is active
    if (showPodium) {
      final podiumCx = w * 0.29;
      final haloPaint = Paint()
        ..color = isDark
            ? const Color(0xFF594480).withValues(alpha: 0.58)
            : const Color(0xFFFFF3C8).withValues(alpha: 0.92);
      canvas.drawCircle(Offset(podiumCx, h * 0.48), 44, haloPaint);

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
          ..moveTo(podiumCx + side * 36, h * 0.78)
          ..quadraticBezierTo(
            podiumCx + side * 52,
            h * 0.56,
            podiumCx + side * 44,
            h * 0.34,
          );
        canvas.drawPath(stem, stemPaint);
        for (var i = 0; i < 4; i++) {
          final t = i / 3.0;
          final cx = podiumCx + side * (40 + (1 - (t - 0.5).abs() * 1.4) * 8);
          final cy = h * (0.70 - t * 0.32);
          canvas.save();
          canvas.translate(cx, cy);
          canvas.rotate(side * 0.55);
          canvas.drawOval(
            Rect.fromCenter(center: Offset.zero, width: 8.5, height: 4.5),
            leafPaint,
          );
          canvas.restore();
        }
      }

      // Cream-gold tiered podium base
      final podiumTop = Paint()
        ..color = isDark ? const Color(0xFF58472C) : const Color(0xFFFFF0C2);
      final podiumSide = Paint()
        ..color = isDark ? const Color(0xFF3E311E) : const Color(0xFFF3D58D);
      final podiumRect = RRect.fromRectAndRadius(
        Rect.fromCenter(
            center: Offset(podiumCx, h * 0.83), width: 96, height: 22),
        const Radius.circular(11),
      );
      canvas.drawRRect(podiumRect, podiumSide);
      canvas.drawOval(
        Rect.fromCenter(
            center: Offset(podiumCx, h * 0.75), width: 96, height: 18),
        podiumTop,
      );

      // Center gold star medal on podium front
      canvas.drawCircle(
        Offset(podiumCx, h * 0.85),
        9,
        Paint()
          ..color = isDark ? const Color(0xFFF3CA52) : const Color(0xFFF5B722),
      );
    }
  }

  @override
  bool shouldRepaint(_StreakPodiumPainter oldDelegate) =>
      oldDelegate.isDark != isDark || oldDelegate.showPodium != showPodium;
}

class _HeroLaurelPodiumPainter extends CustomPainter {
  const _HeroLaurelPodiumPainter({required this.isDark});
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final h = size.height;

    final haloPaint = Paint()
      ..color = isDark
          ? const Color(0xFF594480).withValues(alpha: 0.62)
          : const Color(0xFFFFF3C8).withValues(alpha: 0.94);
    canvas.drawCircle(Offset(cx, h * 0.45), 46, haloPaint);

    // Symmetrical golden laurel sprigs behind Melbel
    final leafPaint = Paint()
      ..color = isDark ? const Color(0xFFEBC76D) : const Color(0xFFF3C64E);
    final stemPaint = Paint()
      ..color = isDark ? const Color(0xFFD9AE48) : const Color(0xFFE0B23A)
      ..strokeWidth = 2.0
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    for (final side in [-1.0, 1.0]) {
      final stem = Path()
        ..moveTo(cx + side * 36, h * 0.80)
        ..quadraticBezierTo(
          cx + side * 56,
          h * 0.56,
          cx + side * 46,
          h * 0.30,
        );
      canvas.drawPath(stem, stemPaint);
      for (var i = 0; i < 5; i++) {
        final t = i / 4.0;
        final lx = cx + side * (40 + (1 - (t - 0.48).abs() * 1.3) * 10);
        final ly = h * (0.72 - t * 0.38);
        canvas.save();
        canvas.translate(lx, ly);
        canvas.rotate(side * (0.58 - t * 0.14));
        canvas.drawOval(
          Rect.fromCenter(center: Offset.zero, width: 9.0, height: 4.8),
          leafPaint,
        );
        canvas.restore();
      }
    }

    // Warm cream-gold tiered pedestal with center gold star emblem
    final podiumTop = Paint()
      ..color = isDark ? const Color(0xFF58472C) : const Color(0xFFFFF0C2);
    final podiumSide = Paint()
      ..color = isDark ? const Color(0xFF3E311E) : const Color(0xFFF3D58D);
    final podiumRect = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset(cx, h * 0.86), width: 102, height: 22),
      const Radius.circular(11),
    );
    canvas.drawRRect(podiumRect, podiumSide);
    canvas.drawOval(
      Rect.fromCenter(center: Offset(cx, h * 0.78), width: 102, height: 18),
      podiumTop,
    );
    canvas.drawCircle(
      Offset(cx, h * 0.88),
      9,
      Paint()
        ..color = isDark ? const Color(0xFFF3CA52) : const Color(0xFFF5B722),
    );
  }

  @override
  bool shouldRepaint(_HeroLaurelPodiumPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

class _ClosetRodPainter extends CustomPainter {
  const _ClosetRodPainter({
    required this.railColor,
    required this.accentColor,
  });

  final Color railColor;
  final Color accentColor;

  @override
  void paint(Canvas canvas, Size size) {
    final y = size.height * 0.5;
    final railPaint = Paint()
      ..color = railColor
      ..strokeWidth = 2.5
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(Offset(4, y), Offset(size.width - 4, y), railPaint);

    final hookPaint = Paint()
      ..color = accentColor.withValues(alpha: 0.72)
      ..style = PaintingStyle.fill;
    for (final fx in const [0.16, 0.50, 0.84]) {
      canvas.drawCircle(Offset(size.width * fx, y), 3.0, hookPaint);
    }
  }

  @override
  bool shouldRepaint(_ClosetRodPainter oldDelegate) =>
      oldDelegate.railColor != railColor ||
      oldDelegate.accentColor != accentColor;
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
          Row(
            children: [
              MelbelPackIcon(
                'shield_check',
                size: 22,
                color: tone == MelbelCardTone.amber
                    ? palette.onAmberSoft
                    : palette.accentInk,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  text,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: tone == MelbelCardTone.amber
                        ? palette.onAmberSoft
                        : palette.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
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
