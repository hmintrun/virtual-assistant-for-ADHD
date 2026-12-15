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
    // Raw geometry spans x in [1.5, 36.5] (w=35.0, cx=19.0) and
    // y in [2.5, 38.0] (h=35.5, cy=20.25); keep strokes strictly inside bounds.
    final inset = strokeWidth > 0 ? strokeWidth * 0.65 : 0.5;
    final fitScale = math.min(
      (size.width - inset * 2) / 35.0,
      (size.height - inset * 2) / 35.5,
    );
    canvas.translate(center.dx, center.dy);
    canvas.scale(fitScale);
    canvas.translate(-19.0, -20.25);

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
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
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
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  color: bg,
                  borderRadius: BorderRadius.circular(999),
                  border: highContrast
                      ? Border.all(color: border, width: 1.4)
                      : null,
                ),
                child: Material(
                  type: MaterialType.transparency,
                  borderRadius: BorderRadius.circular(999),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(999),
                    onTap: () {
                      HapticFeedback.selectionClick();
                      onTap();
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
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
    final isDark = theme.brightness == Brightness.dark;
    final lilacCanvas =
        isDark ? const Color(0xFF312542) : const Color(0xFFF3E9FF);

    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: MelbelAppBar(
          title: 'Nhật ký',
          showBack: !embeddedInShell,
          showGlobalActions: true,
          showAccountAction: false,
          showTitleRays: false,
        ),
        body: ColoredBox(
          color: lilacCanvas,
          child: Stack(
            children: [
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                height: 112,
                child: ClipRect(
                  child: IgnorePointer(
                    child: RepaintBoundary(
                      child: CustomPaint(
                        painter: _JournalBotanicalFooterPainter(isDark: isDark),
                      ),
                    ),
                  ),
                ),
              ),
              Positioned.fill(
                child: streak != null
                    ? MelbelStreakJournalBody(
                        streak: streak,
                        padding: MelbelLayout.pageInsets(
                          context,
                          top: 6,
                          bottom: 108,
                        ),
                      )
                    : ListView(
                        padding: MelbelLayout.pageInsets(
                          context,
                          top: MelbelMetrics.pageTop,
                          bottom: 108,
                        ),
                        children: [
                          MelbelCard(
                            color: MelbelCalmSurface.warmCard(isDark),
                            elevated: false,
                            flatSpecShadow: false,
                            borderRadius: 22,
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
            ],
          ),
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
  bool _showTiers = false;
  bool _showMedals = false;
  bool _medalsToggledByUser = false;
  bool _showCloset = false;
  bool _closetToggledByUser = false;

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
        final cardSurface =
            isDark ? const Color(0xFF40344D) : const Color(0xFFFFFCF8);
        final inkColor =
            isDark ? const Color(0xFFFAF5FF) : const Color(0xFF351844);
        final secondaryInk =
            isDark ? const Color(0xFFCAB7D8) : const Color(0xFF87709B);
        final accentColor =
            isDark ? const Color(0xFFCBA8EF) : const Color(0xFF8958CE);
        final dividerColor =
            isDark ? const Color(0xFF5A4869) : const Color(0xFFEBDDF5);
        final goldColor =
            isDark ? const Color(0xFFEBCF8B) : const Color(0xFFF5C947);
        final goldInk =
            isDark ? const Color(0xFFEBCF8B) : const Color(0xFF8A6616);
        final badgeFill =
            isDark ? const Color(0xFF4E3B68) : const Color(0xFFE8D7FA);
        final badgeInk =
            isDark ? const Color(0xFFD9B8F1) : const Color(0xFF8958CE);
        final creamPillFill =
            isDark ? const Color(0xFF4A3B28) : const Color(0xFFFFF3D1);
        final creamPillInk =
            isDark ? const Color(0xFFF4D68E) : const Color(0xFF4B341C);
        final borderSide = highContrast
            ? BorderSide(color: palette.controlOutline, width: 1.5)
            : BorderSide.none;
        final equippedMonth = streak.equippedOutfitMonth;
        final equippedOutfit = equippedMonth == null
            ? null
            : StreakProvider.monthlyOutfits.firstWhere(
                (o) => o.month == equippedMonth,
              );

        final hasAlertNotice = streak.usedFreezeNotice ||
            streak.repairPending ||
            streak.warmupMissedNotice;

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
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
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
                                fontSize: 14,
                                color: secondaryInk,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        value,
                        maxLines: 1,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontSize: 21,
                          height: 1.05,
                          color: inkColor,
                          fontWeight: FontWeight.w800,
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
        final levelChipText = 'Lv.${tier.level} · ${tier.name}';

        return ListView(
          padding: widget.padding,
          children: [
            // 1. Lilac Canvas Hero (no card wrapper, direct Melbel + laurel podium)
            LayoutBuilder(
              builder: (context, constraints) {
                final maxW = constraints.maxWidth.isFinite
                    ? constraints.maxWidth
                    : 378.0;
                final heroArtWidth = (maxW * 0.45).clamp(112.0, 170.0);
                final heroArtHeight = heroArtWidth * (150.0 / 170.0);
                final heroCatWidth = heroArtWidth * (108.0 / 170.0);
                final heroCatHeight = heroArtWidth * (98.0 / 170.0);
                return ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 148),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      SizedBox(
                        width: heroArtWidth,
                        height: heroArtHeight,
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
                              bottom: heroArtHeight * 0.12,
                              child: MelbelMascot(
                                pose: equippedMonth == null
                                    ? MelbelPose.proudScarf
                                    : MelbelPose.sitting,
                                expression: CatExpression.neutral,
                                outfitMonth: equippedMonth,
                                width: heroCatWidth,
                                height: heroCatHeight,
                                showBackdrop: false,
                                interactive: false,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 5,
                              ),
                              decoration: BoxDecoration(
                                color: creamPillFill,
                                borderRadius: BorderRadius.circular(18),
                              ),
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  levelChipText,
                                  textAlign: TextAlign.center,
                                  maxLines: 1,
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    fontSize: 13.5,
                                    color: creamPillInk,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(height: 6),
                            FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                unlocked
                                    ? '$days ngày'
                                    : '$days/${StreakProvider.unlockDays}',
                                style: theme.textTheme.displaySmall?.copyWith(
                                  fontSize: 38,
                                  height: 1.05,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: -0.7,
                                  color: inkColor,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(height: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 5,
                              ),
                              decoration: BoxDecoration(
                                color: badgeFill,
                                borderRadius: BorderRadius.circular(18),
                                border: highContrast
                                    ? Border.all(
                                        color: palette.controlOutline,
                                        width: 1.5,
                                      )
                                    : null,
                              ),
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  unlocked ? 'liên tiếp' : 'khởi động',
                                  maxLines: 1,
                                  style: theme.textTheme.labelLarge?.copyWith(
                                    fontSize: 16.5,
                                    color: badgeInk,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
            const SizedBox(height: 8),
            // 2. White Statistics Card
            MelbelCard(
              color: cardSurface,
              elevated: false,
              flatSpecShadow: false,
              borderRadius: 15,
              padding: EdgeInsets.zero,
              child: SizedBox(
                height: 70,
                child: Row(
                  children: [
                    buildIntegratedStat(
                      iconName: 'trophy',
                      iconColor: goldInk,
                      label: 'Kỷ lục',
                      value: '${streak.longestStreak}',
                    ),
                    Container(width: 0.8, height: 42, color: dividerColor),
                    buildIntegratedStat(
                      iconName: 'shield',
                      iconColor: accentColor,
                      label: 'Khiên',
                      value: '${streak.freezeCount}/${StreakProvider.maxFreeze}',
                    ),
                    Container(width: 0.8, height: 42, color: dividerColor),
                    buildIntegratedStat(
                      iconName: 'calendar',
                      iconColor: goldInk,
                      label: 'Tháng này',
                      value: '${streak.activeDaysInMonth(now)}/30',
                    ),
                  ],
                ),
              ),
            ),
            if (hasAlertNotice) ...[
              const SizedBox(height: 8),
              _StreakNoticeBanner(streak: streak),
            ],
            const SizedBox(height: 12),
            // 3. Standalone Evolution Card
            Material(
              color: cardSurface,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(15),
                side: borderSide,
              ),
              clipBehavior: Clip.antiAlias,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  InkWell(
                    borderRadius: BorderRadius.circular(15),
                    onTap: () {
                      HapticFeedback.selectionClick();
                      setState(() => _showTiers = !_showTiers);
                    },
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 56),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 34,
                              height: 34,
                              decoration: BoxDecoration(
                                color: badgeFill,
                                shape: BoxShape.circle,
                              ),
                              alignment: Alignment.center,
                              child: Icon(
                                Icons.rocket_launch_rounded,
                                size: 19,
                                color: accentColor,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                'Các chặng tiến hoá cùng Melbel',
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w700,
                                  color: inkColor,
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
                                color: accentColor,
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
                            padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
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
                                                ? accentColor
                                                : secondaryInk,
                                          ),
                                          const SizedBox(width: 8),
                                          Expanded(
                                            child: Text(
                                              'Lv.${t.level} · ${t.name}',
                                              style: theme.textTheme.labelLarge
                                                  ?.copyWith(
                                                fontSize: 15.5,
                                                fontWeight: FontWeight.w700,
                                                color: inkColor,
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
                                              fontSize: 14.5,
                                              color: accentColor,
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
            const SizedBox(height: 12),
            // 4. Standalone Medals Disclosure Card
            Material(
              color: medalsExpanded
                  ? MelbelCalmSurface.goldWash(isDark)
                  : cardSurface,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(15),
                side: borderSide,
              ),
              clipBehavior: Clip.antiAlias,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 40),
                      child: Row(
                        children: [
                          const MelbelPackIcon('medal_unlocked', size: 22),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              medalsExpanded ? milestoneText : 'Huy chương',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontSize: 15.5,
                                color: medalsExpanded
                                    ? palette.onAmberSoft
                                    : inkColor,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          if (!medalsExpanded) ...[
                            const SizedBox(width: 4),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: creamPillFill,
                                borderRadius: BorderRadius.circular(15),
                              ),
                              child: Text(
                                '$unlockedMedalsCount/${milestoneBadges.length}',
                                style: theme.textTheme.labelMedium?.copyWith(
                                  fontSize: 13.5,
                                  color: goldInk,
                                  fontWeight: FontWeight.w700,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            ),
                          ],
                          const SizedBox(width: 4),
                          Material(
                            type: MaterialType.transparency,
                            borderRadius: BorderRadius.circular(12),
                            clipBehavior: Clip.antiAlias,
                            child: InkWell(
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
                                    horizontal: 4,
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
                                        color: accentColor,
                                      ),
                                      const SizedBox(width: 2),
                                      Text(
                                        medalsExpanded ? 'Thu gọn' : 'Mở xem',
                                        style: theme.textTheme.labelLarge
                                            ?.copyWith(
                                          fontSize: 14.5,
                                          color: accentColor,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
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
                                      style: theme.textTheme.labelSmall
                                          ?.copyWith(
                                        fontSize: 13.5,
                                        fontWeight: days >= targetDays
                                            ? FontWeight.w800
                                            : FontWeight.w600,
                                        color: days >= targetDays
                                            ? palette.onAmberSoft
                                            : goldInk.withValues(alpha: 0.72),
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
            ),
            const SizedBox(height: 16),
            // 5. Wardrobe Section Header + 4-Clasp Wardrobe Card
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: Row(
                children: [
                  MelbelPackIcon(
                    'hanger',
                    size: 22,
                    color: inkColor,
                  ),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Text(
                      'Tủ đồ của Melbel',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontSize: 19,
                        fontWeight: FontWeight.w700,
                        color: inkColor,
                      ),
                    ),
                  ),
                  Text(
                    '${streak.unlockedOutfitCount}/12',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontSize: 17.5,
                      color: accentColor,
                      fontWeight: FontWeight.w700,
                      fontFeatures: const [
                        FontFeature.tabularFigures(),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            Stack(
              clipBehavior: Clip.none,
              children: [
                Material(
                  color: cardSurface,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(15),
                    side: borderSide,
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 14, 10, 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        ConstrainedBox(
                          constraints: const BoxConstraints(minHeight: 48),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  'Trang phục 12 tháng',
                                  style: theme.textTheme.titleSmall?.copyWith(
                                    fontSize: 16.5,
                                    fontWeight: FontWeight.w700,
                                    color: inkColor,
                                  ),
                                ),
                              ),
                              Material(
                                type: MaterialType.transparency,
                                borderRadius: BorderRadius.circular(12),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(12),
                                  onTap: () {
                                    HapticFeedback.selectionClick();
                                    setState(() {
                                      _closetToggledByUser = true;
                                      _showCloset = !closetExpanded;
                                    });
                                  },
                                  child: ConstrainedBox(
                                    constraints:
                                        const BoxConstraints(minHeight: 40),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 8,
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            closetExpanded
                                                ? Icons.expand_less_rounded
                                                : Icons.expand_more_rounded,
                                            size: 18,
                                            color: accentColor,
                                          ),
                                          const SizedBox(width: 4),
                                          Text(
                                            closetExpanded
                                                ? 'Thu gọn'
                                                : 'Mở xem',
                                            style: theme.textTheme.labelLarge
                                                ?.copyWith(
                                              fontSize: 15,
                                              color: accentColor,
                                              fontWeight: FontWeight.w700,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                              Tooltip(
                                message: 'Cách mở khóa trang phục',
                                child: Material(
                                  type: MaterialType.transparency,
                                  shape: const CircleBorder(),
                                  clipBehavior: Clip.antiAlias,
                                  child: InkWell(
                                    customBorder: const CircleBorder(),
                                    onTap: () {
                                      showMelbelSnackBar(
                                        context,
                                        'Mỗi 30 ngày giữ chuỗi (1 tháng) sẽ mở khóa 1 trang phục mới cho Melbel.',
                                      );
                                    },
                                    child: SizedBox(
                                      width: 40,
                                      height: 40,
                                      child: Center(
                                        child: Icon(
                                          Icons.info_rounded,
                                          size: 22,
                                          color: goldColor,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (closetExpanded) ...[
                          const SizedBox(height: 6),
                          SizedBox(
                            height: 12,
                            child: RepaintBoundary(
                              child: CustomPaint(
                                painter: _ClosetRodPainter(
                                  railColor: dividerColor,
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
                                                  if (MelbelTapDebounce
                                                      .allow()) {
                                                    showMelbelSnackBar(
                                                      context,
                                                      'Giữ chuỗi ${outfit.requiredDays} ngày (Tháng ${outfit.month}) để mở "${outfit.name}" cho Melbel!',
                                                    );
                                                  }
                                                  return;
                                                }
                                                unawaited(
                                                  streak.selectOutfit(
                                                    isEquipped
                                                        ? null
                                                        : outfit.month,
                                                  ),
                                                );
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
                          if (equippedOutfit != null) ...[
                            const SizedBox(height: 10),
                            Text(
                              equippedOutfit.name,
                              textAlign: TextAlign.center,
                              style: theme.textTheme.bodySmall?.copyWith(
                                fontSize: 15,
                                color: secondaryInk,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ],
                      ],
                    ),
                  ),
                ),
                Positioned(
                  top: -10,
                  left: 24,
                  right: 24,
                  child: IgnorePointer(
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        for (var i = 0; i < 4; i++)
                          Container(
                            width: 11,
                            height: 23,
                            decoration: BoxDecoration(
                              color: goldColor,
                              borderRadius: BorderRadius.circular(6),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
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

class _HeroLaurelPodiumPainter extends CustomPainter {
  const _HeroLaurelPodiumPainter({required this.isDark});
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final cx = w / 2;
    final h = size.height;
    final scale = w / 170.0;

    final haloPaint = Paint()
      ..color = isDark
          ? const Color(0xFF4F3B73).withValues(alpha: 0.72)
          : const Color(0xFFFFF8E1).withValues(alpha: 0.96);
    canvas.drawCircle(Offset(cx, h * 0.45), 52 * scale, haloPaint);

    void drawSparkle(Offset center, double r, Color color) {
      final p = Path()
        ..moveTo(center.dx, center.dy - r)
        ..quadraticBezierTo(
          center.dx + r * 0.18,
          center.dy - r * 0.18,
          center.dx + r,
          center.dy,
        )
        ..quadraticBezierTo(
          center.dx + r * 0.18,
          center.dy + r * 0.18,
          center.dx,
          center.dy + r,
        )
        ..quadraticBezierTo(
          center.dx - r * 0.18,
          center.dy + r * 0.18,
          center.dx - r,
          center.dy,
        )
        ..quadraticBezierTo(
          center.dx - r * 0.18,
          center.dy - r * 0.18,
          center.dx,
          center.dy - r,
        )
        ..close();
      canvas.drawPath(p, Paint()..color = color);
    }

    drawSparkle(
      Offset(cx * 0.28, h * 0.19),
      7.5 * scale,
      isDark ? const Color(0xFFF3CA52) : const Color(0xFFF5C947),
    );
    drawSparkle(
      Offset(cx * 1.78, h * 0.14),
      9.0 * scale,
      isDark ? const Color(0xFFCBA8EF) : const Color(0xFF8958CE),
    );

    // Symmetrical golden laurel sprigs behind Melbel
    final leafPaint = Paint()
      ..color = isDark ? const Color(0xFFEBC76D) : const Color(0xFFF3C64E);
    final stemPaint = Paint()
      ..color = isDark ? const Color(0xFFD9AE48) : const Color(0xFFE0B23A)
      ..strokeWidth = 2.0 * scale
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    for (final side in [-1.0, 1.0]) {
      final stem = Path()
        ..moveTo(cx + side * 42 * scale, h * 0.78)
        ..quadraticBezierTo(
          cx + side * 66 * scale,
          h * 0.54,
          cx + side * 52 * scale,
          h * 0.26,
        );
      canvas.drawPath(stem, stemPaint);
      for (var i = 0; i < 6; i++) {
        final t = i / 5.0;
        final lx =
            cx + side * (46 + (1 - (t - 0.48).abs() * 1.3) * 11) * scale;
        final ly = h * (0.72 - t * 0.42);
        canvas.save();
        canvas.translate(lx, ly);
        canvas.rotate(side * (0.58 - t * 0.14));
        canvas.drawOval(
          Rect.fromCenter(
            center: Offset.zero,
            width: 9.5 * scale,
            height: 5.0 * scale,
          ),
          leafPaint,
        );
        canvas.restore();
      }
    }

    // Warm cream-gold tiered pedestal with center gold coin emblem
    final podiumTop = Paint()
      ..color = isDark ? const Color(0xFF58472C) : const Color(0xFFFFF3CC);
    final podiumSide = Paint()
      ..color = isDark ? const Color(0xFF3E311E) : const Color(0xFFF7E09E);
    final podiumRect = RRect.fromRectAndRadius(
      Rect.fromCenter(
        center: Offset(cx, h * 0.85),
        width: 122 * scale,
        height: 24 * scale,
      ),
      Radius.circular(12 * scale),
    );
    canvas.drawRRect(podiumRect, podiumSide);
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(cx, h * 0.77),
        width: 122 * scale,
        height: 20 * scale,
      ),
      podiumTop,
    );
    canvas.drawCircle(
      Offset(cx, h * 0.87),
      10 * scale,
      Paint()
        ..color = isDark ? const Color(0xFFF3CA52) : const Color(0xFFF5C947),
    );
  }

  @override
  bool shouldRepaint(_HeroLaurelPodiumPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

class _JournalBotanicalFooterPainter extends CustomPainter {
  const _JournalBotanicalFooterPainter({required this.isDark});
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    final cloudBack = Paint()
      ..color = isDark
          ? const Color(0xFF42335A).withValues(alpha: 0.55)
          : const Color(0xFFE7DAFA).withValues(alpha: 0.72);
    final cloudFront = Paint()
      ..color = isDark
          ? const Color(0xFF4A3B64).withValues(alpha: 0.72)
          : const Color(0xFFEDE2FC).withValues(alpha: 0.92);

    canvas.drawCircle(Offset(w * 0.08, h * 1.04), h * 0.48, cloudBack);
    canvas.drawCircle(Offset(w * 0.30, h * 1.10), h * 0.40, cloudFront);
    canvas.drawCircle(Offset(w * 0.54, h * 1.14), h * 0.34, cloudFront);
    canvas.drawCircle(Offset(w * 0.78, h * 1.09), h * 0.42, cloudBack);
    canvas.drawCircle(Offset(w * 0.94, h * 1.02), h * 0.50, cloudFront);

    final leafPaint = Paint()
      ..color = isDark
          ? const Color(0xFF8B6EC2).withValues(alpha: 0.55)
          : const Color(0xFFC5A8EF).withValues(alpha: 0.85);
    final stemPaint = Paint()
      ..color = isDark
          ? const Color(0xFF7D61B2).withValues(alpha: 0.60)
          : const Color(0xFFB393E8)
      ..strokeWidth = 2.0
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    void drawSprig(double originX, double dir) {
      final path = Path()
        ..moveTo(originX, h * 0.86)
        ..quadraticBezierTo(
          originX + dir * 10,
          h * 0.60,
          originX + dir * 14,
          h * 0.40,
        );
      canvas.drawPath(path, stemPaint);

      final leaves = [
        (originX + dir * 4, h * 0.66, dir * -0.55, 13.0, 6.5),
        (originX + dir * 14, h * 0.56, dir * 0.55, 13.0, 6.5),
        (originX + dir * 8, h * 0.44, dir * -0.35, 12.0, 6.0),
        (originX + dir * 15, h * 0.36, dir * 0.25, 11.0, 5.8),
      ];
      for (final (lx, ly, angle, lw, lh) in leaves) {
        canvas.save();
        canvas.translate(lx, ly);
        canvas.rotate(angle);
        canvas.drawOval(
          Rect.fromCenter(center: Offset.zero, width: lw, height: lh),
          leafPaint,
        );
        canvas.restore();
      }
    }

    drawSprig(w * 0.08, -1);
    drawSprig(w * 0.90, 1);
  }

  @override
  bool shouldRepaint(_JournalBotanicalFooterPainter oldDelegate) =>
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
      return const SizedBox.shrink();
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
                      showMelbelSnackBarWithMessenger(
                        messenger,
                        err ??
                            'Đã nối lại chuỗi ${streak.effectiveDisplayStreak} ngày!',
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
      final celebrationBg =
          isDark ? const Color(0xFF352845) : const Color(0xFF7B57C9);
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
                      borderRadius: BorderRadius.circular(24),
                      color: celebrationBg,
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
            'Mỗi ngày hoàn thành một phiên từ 2 phút.',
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
                    padding: const EdgeInsets.fromLTRB(20, 4, 20, 44),
                    children: [
                      MelbelCard(
                        tone: MelbelCardTone.sage,
                        elevated: false,
                        flatSpecShadow: false,
                        borderRadius: 20,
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
                      Builder(builder: (context) {
                        final isDark =
                            Theme.of(context).brightness == Brightness.dark;
                        final highContrast = MediaQuery.highContrastOf(context);
                        return Container(
                          decoration: BoxDecoration(
                            color: MelbelCalmSurface.warmCard(isDark),
                            borderRadius: BorderRadius.circular(20),
                            border: highContrast
                                ? Border.all(
                                    color: palette.controlOutline,
                                    width: 1.5,
                                  )
                                : null,
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 4,
                          ),
                          child: const Column(
                            children: [
                              _GuideRuleCard(
                                step: '1',
                                title:
                                    '3 ngày liên tiếp mở chuỗi (≥ 2 phút/ngày)',
                                description:
                                    'Mỗi ngày, tập trung ít nhất 2 phút trong một phiên rồi chọn “Hoàn thành” khi báo cáo.',
                              ),
                              MelbelFlatDivider(indent: 40),
                              _GuideRuleCard(
                                step: '2',
                                title: 'Tầng 1 · Khiên ngủ nướng tự động',
                                description:
                                    'Lỡ 1 ngày sẽ tự bật Khiên giữ chuỗi (tối đa 2 khiên).',
                              ),
                              MelbelFlatDivider(indent: 40),
                              _GuideRuleCard(
                                step: '3',
                                title: 'Tầng 2 · Nối lại nhịp trong 24h',
                                description:
                                    'Hết khiên vẫn có 24h làm ≥ 2 phút để nối tiếp (2 lượt/tháng).',
                              ),
                              MelbelFlatDivider(indent: 40),
                              _GuideRuleCard(
                                step: '4',
                                title: 'Tầng 3 · Tiến hoá Melbel & Giữ thành quả',
                                description:
                                    '5 mốc tiến hoá (3–100 ngày). Nghỉ dài vẫn giữ kỷ lục.',
                              ),
                            ],
                          ),
                        );
                      }),
                      const SizedBox(height: 14),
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
      padding: const EdgeInsets.symmetric(vertical: 14),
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
    );
  }
}
