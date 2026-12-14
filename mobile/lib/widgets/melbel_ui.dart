import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show PathMetric;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:provider/provider.dart';

import '../core/theme.dart';
import '../core/responsive_layout.dart';
import '../providers/streak_provider.dart';
import '../providers/theme_provider.dart';
import '../services/melbel_sound_service.dart';

export 'undo_snackbar.dart';

enum MelbelCardTone { neutral, muted, sage, amber, softError, success }

/// Shared warm calm surface tokens synced across Home, Calendar, Việc mới,
/// and all secondary screens (matching approved Light & Dark handoffs).
abstract final class MelbelCalmSurface {
  static Color canvas(bool isDark) =>
      isDark ? const Color(0xFF2B2139) : const Color(0xFFFEFAF7);
  static Color lilacBand(bool isDark) =>
      isDark ? const Color(0xFF352845) : const Color(0xFFF3E9FF);
  static Color lilacStage(bool isDark) =>
      isDark ? const Color(0xFF312542) : const Color(0xFFF1E7FD);
  static Color tintedPanel(bool isDark) =>
      isDark ? const Color(0xFF423452) : const Color(0xFFF7EEFE);
  static Color warmCard(bool isDark) =>
      isDark ? const Color(0xFF382B47) : const Color(0xFFFFFEFC);
  static Color goldWash(bool isDark) =>
      isDark ? const Color(0xFF46392C) : const Color(0xFFFEF2D8);
  static Color goldInk(bool isDark) =>
      isDark ? const Color(0xFFF0C652) : const Color(0xFFC98B2B);
  static Color hairline(bool isDark) =>
      isDark ? const Color(0xFF695672) : const Color(0xFFEBDDF5);
  static Color ink(bool isDark) =>
      isDark ? const Color(0xFFFAF5FF) : const Color(0xFF351844);
  static Color mutedInk(bool isDark) =>
      isDark ? const Color(0xFFD5C4DF) : const Color(0xFF6C5B7B);
  static Color accent(bool isDark) =>
      isDark ? const Color(0xFFD2AEF6) : const Color(0xFF8958CE);
}

class MelbelAppBar extends StatelessWidget implements PreferredSizeWidget {
  const MelbelAppBar({
    required this.title,
    this.showBack = false,
    this.showGlobalActions = true,
    this.showAccountAction = false,
    this.leadingIcon,
    this.showThemeToggle = false,
    this.showThemePill = true,
    this.showTitleRays = false,
    this.trailingAction,
    this.onBack,
    super.key,
  });

  final String title;
  final bool showBack;
  final bool showGlobalActions;
  final bool showAccountAction;
  final IconData? leadingIcon;
  final bool showThemeToggle;
  final bool showThemePill;
  final bool showTitleRays;
  final Widget? trailingAction;
  final VoidCallback? onBack;

  @override
  Size get preferredSize => const Size.fromHeight(MelbelMetrics.headerHeight);

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final barBg = MelbelCalmSurface.canvas(isDark);
    final titleInk = MelbelCalmSurface.ink(isDark);
    final actionAccent = MelbelCalmSurface.accent(isDark);

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: isDark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
      child: ColoredBox(
        color: barBg,
        child: SafeArea(
          bottom: false,
          child: Container(
            height: MelbelMetrics.headerHeight,
            padding: EdgeInsets.only(
                left: showBack || (showThemeToggle && !showThemePill) ? 8 : 16,
                right: 12),
            color: Colors.transparent,
            child: Row(
              children: [
                if (showBack)
                  IconButton(
                    tooltip: 'Quay lại',
                    constraints:
                        const BoxConstraints(minWidth: 48, minHeight: 48),
                    padding: EdgeInsets.zero,
                    onPressed: onBack ?? () => Navigator.maybePop(context),
                    icon: Icon(
                      Icons.arrow_back_rounded,
                      color: titleInk,
                      size: 24,
                    ),
                  )
                else if (showThemeToggle && !showThemePill)
                  IconButton(
                    tooltip: isDark ? 'Bật chế độ sáng' : 'Bật chế độ tối',
                    constraints:
                        const BoxConstraints(minWidth: 48, minHeight: 48),
                    padding: EdgeInsets.zero,
                    onPressed: () {
                      HapticFeedback.selectionClick();
                      context.read<ThemeProvider>().setAppearance(
                            isDark ? 'light' : 'dark',
                          );
                    },
                    icon: Icon(
                      isDark
                          ? Icons.nightlight_outlined
                          : Icons.wb_sunny_outlined,
                      color: titleInk,
                      size: 22,
                    ),
                  )
                else if (leadingIcon != null) ...[
                  Icon(
                    leadingIcon,
                    color: titleInk,
                    size: 20,
                  ),
                  const SizedBox(width: 8),
                ],
                if (showBack || (showThemeToggle && !showThemePill))
                  const SizedBox(width: 4),
                Expanded(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: title.length > 20
                            ? Text(
                                title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.headlineSmall?.copyWith(
                                  fontSize: 20.0,
                                  height: 1.2,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: -0.35,
                                  color: titleInk,
                                ),
                              )
                            : FittedBox(
                                fit: BoxFit.scaleDown,
                                alignment: Alignment.centerLeft,
                                child: Text(
                                  title,
                                  maxLines: 1,
                                  softWrap: false,
                                  style:
                                      theme.textTheme.headlineSmall?.copyWith(
                                    fontSize: MelbelMetrics.pageTitleSize,
                                    height: 1.2,
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: -0.35,
                                    color: titleInk,
                                  ),
                                ),
                              ),
                      ),
                      if (showTitleRays) ...[
                        const SizedBox(width: 4),
                        Transform.translate(
                          offset: const Offset(0, -6),
                          child: Transform.rotate(
                            angle: 0.22,
                            child: MelbelDoodleRays(
                              size: 15,
                              color: palette.amber,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (trailingAction != null || showThemePill || showGlobalActions)
                  const SizedBox(width: 8),
                if (trailingAction != null) ...[
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth:
                          (MediaQuery.sizeOf(context).width - 215).clamp(72.0, 148.0),
                    ),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: TextButtonTheme(
                        data: TextButtonThemeData(
                          style: TextButton.styleFrom(
                            foregroundColor: actionAccent,
                            disabledForegroundColor:
                                actionAccent.withValues(alpha: 0.45),
                          ),
                        ),
                        child: DefaultTextStyle.merge(
                          style: TextStyle(color: actionAccent),
                          child: IconTheme.merge(
                            data: IconThemeData(color: actionAccent),
                            child: trailingAction!,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                ],
                if (showThemePill) ...[
                  MelbelThemeTogglePill(
                    isDark: isDark,
                    onToggle: () {
                      try {
                        context.read<ThemeProvider>().setAppearance(
                              isDark ? 'light' : 'dark',
                            );
                      } on ProviderNotFoundException {
                        MelbelColors.isDark = !isDark;
                      }
                    },
                  ),
                  if (showGlobalActions) const SizedBox(width: 4),
                ],
                if (showGlobalActions) ...[
                  IconButton(
                    tooltip: 'Trợ giúp & Hướng dẫn',
                    constraints:
                        const BoxConstraints(minWidth: 48, minHeight: 48),
                    padding: EdgeInsets.zero,
                    onPressed: () => Navigator.of(context).pushNamed('/help'),
                    icon: Icon(
                      Icons.help_outline_rounded,
                      color: titleInk,
                      size: 23,
                    ),
                  ),
                  if (showAccountAction)
                    Tooltip(
                      message: 'Tài khoản',
                      child: Semantics(
                        button: true,
                        label: 'Tài khoản',
                        excludeSemantics: true,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () =>
                              Navigator.of(context).pushNamed('/account'),
                          child: SizedBox(
                            width: 48,
                            height: 48,
                            child: Center(
                              child: _MelbelPressScale(
                                enabled: true,
                                pressTranslateY: 1.5,
                                child: Material(
                                  color: palette.amberSoft,
                                  shape: CircleBorder(
                                    side: highContrast
                                        ? BorderSide(
                                            color: palette.controlOutline,
                                            width: 1.5,
                                          )
                                        : BorderSide.none,
                                  ),
                                  clipBehavior: Clip.antiAlias,
                                  child: InkWell(
                                    customBorder: const CircleBorder(),
                                    onTap: () => Navigator.of(context)
                                        .pushNamed('/account'),
                                    child: SizedBox(
                                      width: 40,
                                      height: 40,
                                      child: Center(
                                        child: CatAccountIcon(
                                          size: 19,
                                          color: palette.onAmberSoft,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Segmented `[ ☀️ | 🌙 ]` theme switcher matching Handoff v1.0 (`88 × 40`,
/// `40 × 32` goldSoft active capsule, 240ms easeInOut slide) inside a >= 48dp
/// accessible hit target.
class MelbelThemeTogglePill extends StatelessWidget {
  const MelbelThemeTogglePill({
    required this.isDark,
    required this.onToggle,
    super.key,
  });

  final bool isDark;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final highContrast = MediaQuery.highContrastOf(context);
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final animDuration =
        reducedMotion ? Duration.zero : const Duration(milliseconds: 160);
    final pillBg = palette.surface;
    final activeBg = palette.amberSoft;
    final activeFg = palette.onAmberSoft;
    final inactiveFg = palette.onSurfaceVariant;
    final sunColor = isDark ? inactiveFg : activeFg;
    final moonColor = isDark ? activeFg : inactiveFg;

    void handleTap() {
      HapticFeedback.selectionClick();
      onToggle();
    }

    return RepaintBoundary(
      child: Tooltip(
        message: isDark ? 'Bật chế độ sáng' : 'Bật chế độ tối',
        child: Semantics(
          button: true,
          toggled: isDark,
          label: isDark ? 'Bật chế độ sáng' : 'Bật chế độ tối',
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: handleTap,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 88, minHeight: 48),
              child: Center(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(20),
                    boxShadow:
                        MelbelFinchColors.specShadow(highContrast: highContrast),
                  ),
                  child: Material(
                    color: pillBg,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(20),
                      side: highContrast
                          ? BorderSide(
                              color: palette.controlOutline,
                              width: 1.5,
                            )
                          : BorderSide.none,
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(20),
                      onTap: handleTap,
                      child: SizedBox(
                        width: 88,
                        height: 40,
                        child: Padding(
                          padding: const EdgeInsets.all(4),
                          child: Stack(
                            children: [
                              AnimatedAlign(
                                alignment: isDark
                                    ? Alignment.centerRight
                                    : Alignment.centerLeft,
                                duration: animDuration,
                                curve: Curves.easeOutCubic,
                                child: Container(
                                  width: 40,
                                  height: 32,
                                  decoration: BoxDecoration(
                                    color: activeBg,
                                    borderRadius: BorderRadius.circular(16),
                                  ),
                                ),
                              ),
                              Row(
                                children: [
                                  Expanded(
                                    child: Center(
                                      child: AnimatedRotation(
                                        turns: isDark ? -0.08 : 0.0,
                                        duration: animDuration,
                                        curve: Curves.easeOutCubic,
                                        child: AnimatedScale(
                                          scale: isDark ? 0.92 : 1.08,
                                          duration: animDuration,
                                          curve: Curves.easeOutCubic,
                                          child: Icon(
                                            Icons.wb_sunny_outlined,
                                            size: 18,
                                            color: sunColor,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                  Expanded(
                                    child: Center(
                                      child: AnimatedRotation(
                                        turns: isDark ? 0.06 : 0.0,
                                        duration: animDuration,
                                        curve: Curves.easeOutCubic,
                                        child: AnimatedScale(
                                          scale: isDark ? 1.08 : 0.92,
                                          duration: animDuration,
                                          curve: Curves.easeOutCubic,
                                          child: Icon(
                                            Icons.nightlight_outlined,
                                            size: 18,
                                            color: moonColor,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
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
        ),
      ),
    );
  }
}

Future<void> showMelbelInfo(
  BuildContext context, {
  required String title,
  required String message,
  required IconData icon,
}) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (sheetContext) {
      final palette = sheetContext.melbel;
      final textTheme = Theme.of(sheetContext).textTheme;
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: palette.sageSoft,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(icon, color: palette.sage, size: 24),
              ),
              const SizedBox(height: 14),
              Text(
                title,
                style: textTheme.titleLarge?.copyWith(
                  color: palette.onSurface,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                message,
                style: textTheme.bodyMedium?.copyWith(
                  color: palette.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 20),
              PrimaryCta(
                label: 'Đã hiểu',
                height: 48,
                onPressed: () => Navigator.pop(sheetContext),
              ),
            ],
          ),
        ),
      );
    },
  );
}

enum CatExpression { neutral, happy, sleepy }

enum MelbelPose {
  sitting,
  peeking,
  boxPeek,
  perched,
  curiousRight,
  proudScarf,
}

/// Interactive Melbel VA companion mascot.
///
/// Supports tap and gentle stroking ("petting") with GPU-composited spring
/// bounce, soft haptic feedback, and calm floating sparkles inside a
/// [RepaintBoundary] so animations stay locked at 60 FPS with zero idle cost.
class MelbelMascot extends StatefulWidget {
  const MelbelMascot({
    this.expression = CatExpression.neutral,
    this.pose = MelbelPose.sitting,
    this.interactive = false,
    this.width = 120,
    this.height = 100,
    this.showBackdrop = true,
    this.outfitMonth,
    this.silhouetteColor,
    this.onPetted,
    super.key,
  });

  static const Color lightBackdropColor = Color(0xFFFFF8E2);
  static const Color darkBackdropColor = Color(0xFFA797C4);

  static Color backdropColor(bool isDark) =>
      isDark ? darkBackdropColor : lightBackdropColor;

  final CatExpression expression;
  final MelbelPose pose;
  final bool interactive;
  final double width;
  final double height;
  final bool showBackdrop;
  final int? outfitMonth;
  final Color? silhouetteColor;
  final ValueChanged<String>? onPetted;

  static const List<String> companionWhispers = [
    'Mình ở đây cùng bạn nhé.',
    'Cứ làm từng bước thật nhỏ thôi.',
    'Hít sâu một nhịp rồi mình tiếp tục nha.',
    'Bạn đang cố gắng rất tốt rồi đấy.',
    'Nghỉ một chút cũng là một phần của tiến độ.',
    'Không cần hoàn hảo ngay đâu, cứ bắt đầu thôi.',
  ];

  @override
  State<MelbelMascot> createState() => MelbelMascotState();
}

class MelbelMascotState extends State<MelbelMascot>
    with TickerProviderStateMixin {
  AnimationController? _bounce;
  AnimationController? _sparkles;

  bool _petted = false;
  bool _cuddling = false;
  double _strokeLean = 0.0;
  int _petCount = 0;
  bool _strokeCoolingDown = false;
  Timer? _strokeCooldownTimer;
  Timer? _relaxTimer;

  void _ensureInteractiveControllers() {
    _bounce ??= AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 520),
    );
    _sparkles ??= AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 850),
    );
  }

  @override
  void initState() {
    super.initState();
    if (widget.interactive) {
      _ensureInteractiveControllers();
    }
  }

  @override
  void didUpdateWidget(covariant MelbelMascot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.interactive && !oldWidget.interactive) {
      _ensureInteractiveControllers();
    }
  }

  @override
  void dispose() {
    _relaxTimer?.cancel();
    _strokeCooldownTimer?.cancel();
    _bounce?.dispose();
    _sparkles?.dispose();
    super.dispose();
  }

  /// Triggers Melbel's standard tap-pet reaction (haptic, meow, bounce,
  /// sparkles, happy expression, and `meo~` cue).
  void pet() => _triggerPet(isStroke: false);

  void _triggerPet({required bool isStroke}) {
    if (!widget.interactive) return;
    if (isStroke && _strokeCoolingDown) {
      return;
    }
    if (isStroke) {
      _strokeCoolingDown = true;
      _strokeCooldownTimer?.cancel();
      _strokeCooldownTimer = Timer(const Duration(milliseconds: 240), () {
        _strokeCoolingDown = false;
      });
    }
    _petCount++;

    if (isStroke) {
      HapticFeedback.selectionClick();
    } else {
      HapticFeedback.lightImpact();
    }
    unawaited(
      MelbelSoundService.instance.playMeow(
        volume: isStroke ? 0.45 : 0.6,
      ),
    );

    final whisper = MelbelMascot.companionWhispers[
        (_petCount - 1) % MelbelMascot.companionWhispers.length];
    widget.onPetted?.call(whisper);

    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    if (!reducedMotion) {
      _ensureInteractiveControllers();
      _bounce?.forward(from: 0);
      _sparkles?.forward(from: 0);
    }

    if (!_petted) {
      setState(() => _petted = true);
    }

    _relaxTimer?.cancel();
    _relaxTimer = Timer(const Duration(milliseconds: 1700), () {
      if (mounted) {
        setState(() {
          _petted = false;
          _strokeLean = 0.0;
        });
      }
    });
  }

  void _handleStrokeUpdate(DragUpdateDetails details) {
    if (!widget.interactive) return;
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    if (!reducedMotion) {
      final nextLean =
          (_strokeLean + details.delta.dx * 0.004).clamp(-0.09, 0.09);
      if ((nextLean - _strokeLean).abs() > 0.002) {
        setState(() => _strokeLean = nextLean);
      }
    }
    _triggerPet(isStroke: true);
  }

  void _resetStrokeLean() {
    if (!mounted || _strokeLean == 0.0) return;
    setState(() => _strokeLean = 0.0);
  }

  void _startCuddle() {
    if (!widget.interactive) return;
    HapticFeedback.lightImpact();
    _relaxTimer?.cancel();
    if (!_cuddling) {
      setState(() => _cuddling = true);
    }
  }

  void _endCuddle() {
    if (!mounted || !_cuddling) return;
    setState(() => _cuddling = false);
    _triggerPet(isStroke: false);
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final palette = context.melbel;
    final activeExpression = _cuddling
        ? CatExpression.sleepy
        : (_petted ? CatExpression.happy : widget.expression);
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final isReacting = _petted || _cuddling;
    final svgWidth = widget.showBackdrop ? widget.width * 0.86 : widget.width;
    final svgHeight =
        widget.showBackdrop ? widget.height * 0.86 : widget.height;

    final resolvedOutfitMonth = widget.outfitMonth ??
        (widget.silhouetteColor == null
            ? StreakProvider.maybeOf(context)?.equippedOutfitMonth
            : null);
    final validMonth = resolvedOutfitMonth != null &&
            resolvedOutfitMonth >= 1 &&
            resolvedOutfitMonth <= 12
        ? resolvedOutfitMonth
        : null;
    final useOutfitOrBase = validMonth != null ||
        widget.silhouetteColor != null ||
        widget.pose == MelbelPose.sitting;
    final isHappy = activeExpression == CatExpression.happy;
    final catAssetPath = useOutfitOrBase
        ? 'assets/melbel_svg/cat_light_${activeExpression.name}.svg'
        : switch (widget.pose) {
            MelbelPose.sitting =>
              'assets/melbel_svg/cat_light_${activeExpression.name}.svg',
            MelbelPose.peeking => isHappy
                ? 'assets/melbel_svg/cat_pose_peeking_happy.svg'
                : 'assets/melbel_svg/cat_pose_peeking_neutral.svg',
            MelbelPose.boxPeek => isHappy
                ? 'assets/melbel_svg/cat_pose_box_happy.svg'
                : 'assets/melbel_svg/cat_pose_box_neutral.svg',
            MelbelPose.perched => isHappy
                ? 'assets/melbel_svg/cat_pose_perched_happy.svg'
                : 'assets/melbel_svg/cat_pose_perched_neutral.svg',
            MelbelPose.curiousRight => isHappy
                ? 'assets/melbel_svg/cat_pose_curious_happy.svg'
                : 'assets/melbel_svg/cat_pose_curious_neutral.svg',
            MelbelPose.proudScarf => isHappy
                ? 'assets/melbel_svg/cat_pose_scarf_happy.svg'
                : 'assets/melbel_svg/cat_pose_scarf_neutral.svg',
          };
    final baseCatSvg = AnimatedSwitcher(
      duration:
          reducedMotion ? Duration.zero : const Duration(milliseconds: 180),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      transitionBuilder: (child, animation) => FadeTransition(
        opacity: animation,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.94, end: 1.0).animate(animation),
          child: child,
        ),
      ),
      child: SvgPicture.asset(
        catAssetPath,
        key: ValueKey('black_${activeExpression.name}'),
        width: svgWidth,
        height: svgHeight,
        fit: BoxFit.contain,
        excludeFromSemantics: true,
      ),
    );
    Widget buildOutfitSvg() => SvgPicture.asset(
          'assets/melbel_outfits/outfit_${validMonth!.toString().padLeft(2, '0')}.svg',
          width: svgWidth,
          height: svgHeight,
          fit: BoxFit.contain,
          excludeFromSemantics: true,
        );
    final dressedFigure = validMonth == null
        ? baseCatSvg
        : SizedBox(
            width: svgWidth,
            height: svgHeight,
            child: Stack(
              alignment: Alignment.center,
              children: [
                baseCatSvg,
                buildOutfitSvg(),
              ],
            ),
          );

    Widget buildRimLayer(
      Widget silhouetteChild,
      Color rimColor,
      double offset,
    ) {
      final offsets = [
        Offset(-offset, -offset * 0.8),
        Offset(offset, -offset * 0.8),
        Offset(-offset, offset * 0.9),
        Offset(offset, offset * 0.9),
      ];
      return KeyedSubtree(
        key: const ValueKey('melbel_dark_rim'),
        child: ColorFiltered(
          colorFilter: ColorFilter.mode(rimColor, BlendMode.srcIn),
          child: Stack(
            alignment: Alignment.center,
            children: [
              for (final delta in offsets)
                Transform.translate(offset: delta, child: silhouetteChild),
            ],
          ),
        ),
      );
    }

    Widget buildRimSource() {
      final rimCatSvg = SvgPicture.asset(
        catAssetPath,
        width: svgWidth,
        height: svgHeight,
        fit: BoxFit.contain,
        excludeFromSemantics: true,
      );
      if (validMonth == null) return rimCatSvg;
      return SizedBox(
        width: svgWidth,
        height: svgHeight,
        child: Stack(
          alignment: Alignment.center,
          children: [
            rimCatSvg,
            buildOutfitSvg(),
          ],
        ),
      );
    }

    final Widget svg;
    if (widget.silhouetteColor == null) {
      if (!dark) {
        svg = dressedFigure;
      } else {
        svg = SizedBox(
          width: svgWidth,
          height: svgHeight,
          child: Stack(
            alignment: Alignment.center,
            children: [
              buildRimLayer(
                buildRimSource(),
                const Color(0x66B8A1F5),
                widget.showBackdrop ? 0.85 : 0.95,
              ),
              baseCatSvg,
              if (validMonth != null) buildOutfitSvg(),
            ],
          ),
        );
      }
    } else {
      final foregroundShadow = ColorFiltered(
        colorFilter: ColorFilter.mode(
          widget.silhouetteColor!,
          BlendMode.srcIn,
        ),
        child: dressedFigure,
      );
      svg = !dark
          ? foregroundShadow
          : SizedBox(
              width: svgWidth,
              height: svgHeight,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  buildRimLayer(
                    buildRimSource(),
                    const Color(0x99907FC4),
                    1.35,
                  ),
                  foregroundShadow,
                ],
              ),
            );
    }

    final animatedMascot = RepaintBoundary(
      child: SizedBox(
        width: widget.width,
        height: widget.height,
        child: Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.center,
          children: [
            if (widget.showBackdrop)
              Container(
                key: const ValueKey('melbel_mascot_backdrop'),
                width: math.min(widget.width, widget.height),
                height: math.min(widget.width, widget.height),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: MelbelMascot.backdropColor(dark),
                ),
              ),
            if (dark && !widget.showBackdrop && widget.silhouetteColor == null)
              Positioned(
                left: -widget.width * 0.09,
                right: -widget.width * 0.09,
                top: -widget.height * 0.09,
                bottom: -widget.height * 0.09,
                child: const IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: Color(0x22B8A1F5),
                    ),
                  ),
                ),
              ),
            if (!widget.interactive)
              svg
            else
              TweenAnimationBuilder<double>(
                tween: Tween<double>(
                  end: reducedMotion ? 0.0 : _strokeLean,
                ),
                duration: reducedMotion
                    ? Duration.zero
                    : const Duration(milliseconds: 130),
                curve: Curves.easeOutCubic,
                builder: (context, leanAngle, child) => AnimatedBuilder(
                  animation: _bounce!,
                  builder: (context, innerChild) {
                    final t = _bounce!.value;
                    final wave = (t == 0 || t == 1)
                        ? 0.0
                        : math.sin(t * math.pi * 2) * (1 - t);
                    final hop = (t == 0 || t == 1 || reducedMotion)
                        ? 0.0
                        : math.sin(t * math.pi) * (1 - t * 0.45);
                    final cuddleX = _cuddling && !reducedMotion ? 1.07 : 1.0;
                    final cuddleY = _cuddling && !reducedMotion ? 0.93 : 1.0;
                    final scaleX = (1.0 + 0.09 * wave) * cuddleX;
                    final scaleY = (1.0 - 0.08 * wave) * cuddleY;
                    final bounceTilt = (t == 0 || t == 1)
                        ? 0.0
                        : 0.05 * math.sin(t * math.pi * 3) * (1 - t);
                    return Transform.translate(
                      offset: Offset(0, -7.0 * hop),
                      child: Transform.rotate(
                        angle: bounceTilt + leanAngle,
                        alignment: Alignment.bottomCenter,
                        child: Transform.scale(
                          scaleX: scaleX,
                          scaleY: scaleY,
                          alignment: Alignment.bottomCenter,
                          child: innerChild,
                        ),
                      ),
                    );
                  },
                  child: child,
                ),
                child: svg,
              ),
            if (widget.interactive && _sparkles != null)
              Positioned.fill(
                child: IgnorePointer(
                  child: AnimatedBuilder(
                    animation: _sparkles!,
                    builder: (context, _) {
                      final v = _sparkles!.value;
                      if (v <= 0 || v >= 1) {
                        return const SizedBox.shrink();
                      }
                      return CustomPaint(
                        painter: _PetSparklesPainter(
                          progress: v,
                          seed: _petCount,
                          primaryColor: palette.sage,
                          accentColor: palette.amber,
                        ),
                      );
                    },
                  ),
                ),
              ),
            if (widget.interactive && widget.onPetted == null)
              Positioned(
                top: 6,
                left: -8,
                child: IgnorePointer(
                  child: AnimatedOpacity(
                    opacity: isReacting ? 1.0 : 0.0,
                    duration: reducedMotion
                        ? Duration.zero
                        : const Duration(milliseconds: 180),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: palette.amberSoft,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        _cuddling ? 'grrr~' : 'meo~',
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                              color: palette.onAmberSoft,
                              fontWeight: FontWeight.w700,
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

    if (!widget.interactive) return animatedMascot;

    return Semantics(
      button: true,
      label: 'Trợ lý Melbel. Chạm, vuốt nhẹ hoặc nhấn giữ để cưng nựng',
      child: MouseRegion(
        cursor:
            _cuddling ? SystemMouseCursors.grabbing : SystemMouseCursors.grab,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _triggerPet(isStroke: false),
          onHorizontalDragUpdate: _handleStrokeUpdate,
          onHorizontalDragEnd: (_) => _resetStrokeLean(),
          onHorizontalDragCancel: _resetStrokeLean,
          onLongPressStart: (_) => _startCuddle(),
          onLongPressEnd: (_) => _endCuddle(),
          onLongPressCancel: _endCuddle,
          child: animatedMascot,
        ),
      ),
    );
  }
}

class _PetSparklesPainter extends CustomPainter {
  const _PetSparklesPainter({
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
    final particles = <(double dx, double startY, double lift, int kind)>[
      (0.24, 0.28, 22, 0),
      (0.76, 0.24, 26, 1),
      (0.52, 0.14, 28, 0),
      (0.18, 0.56, 16, 2),
      (0.84, 0.54, 18, 2),
    ];

    for (var i = 0; i < particles.length; i++) {
      final p = particles[i];
      final drift = math.sin((ease * math.pi) + i + seed) * 5;
      final center = Offset(
        size.width * p.$1 + drift,
        size.height * p.$2 - p.$3 * ease,
      );
      final scale = 0.65 + 0.45 * math.sin(progress * math.pi);
      final color = (i.isEven ? primaryColor : accentColor)
          .withValues(alpha: alpha * 0.9);

      if (p.$4 == 0) {
        final paint = Paint()
          ..color = color
          ..style = PaintingStyle.fill;
        _drawMiniHeart(canvas, center, 5.5 * scale, paint);
      } else if (p.$4 == 1) {
        final paint = Paint()
          ..color = color
          ..style = PaintingStyle.fill;
        _drawMiniSparkle(canvas, center, 6.0 * scale, paint);
      } else {
        final stroke = Paint()
          ..color = color.withValues(alpha: alpha * 0.72)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6
          ..strokeCap = StrokeCap.round;
        _drawPurrWave(canvas, center, 6.5 * scale, stroke);
      }
    }
  }

  void _drawMiniHeart(Canvas canvas, Offset c, double r, Paint paint) {
    final path = Path()
      ..moveTo(c.dx, c.dy + r * 0.8)
      ..cubicTo(
        c.dx - r * 1.4,
        c.dy - r * 0.1,
        c.dx - r * 0.75,
        c.dy - r * 1.25,
        c.dx,
        c.dy - r * 0.45,
      )
      ..cubicTo(
        c.dx + r * 0.75,
        c.dy - r * 1.25,
        c.dx + r * 1.4,
        c.dy - r * 0.1,
        c.dx,
        c.dy + r * 0.8,
      )
      ..close();
    canvas.drawPath(path, paint);
  }

  void _drawMiniSparkle(Canvas canvas, Offset c, double r, Paint paint) {
    final path = Path()
      ..moveTo(c.dx, c.dy - r)
      ..quadraticBezierTo(c.dx, c.dy, c.dx + r, c.dy)
      ..quadraticBezierTo(c.dx, c.dy, c.dx, c.dy + r)
      ..quadraticBezierTo(c.dx, c.dy, c.dx - r, c.dy)
      ..quadraticBezierTo(c.dx, c.dy, c.dx, c.dy - r)
      ..close();
    canvas.drawPath(path, paint);
  }

  void _drawPurrWave(Canvas canvas, Offset c, double r, Paint paint) {
    final path = Path()
      ..moveTo(c.dx - r, c.dy)
      ..quadraticBezierTo(c.dx - r * 0.5, c.dy - r * 0.55, c.dx, c.dy)
      ..quadraticBezierTo(c.dx + r * 0.5, c.dy + r * 0.55, c.dx + r, c.dy);
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(_PetSparklesPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.seed != seed ||
      oldDelegate.primaryColor != primaryColor ||
      oldDelegate.accentColor != accentColor;
}

class CatAccountIcon extends StatelessWidget {
  const CatAccountIcon({required this.color, this.size = 24, super.key});

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) => CustomPaint(
        size: Size.square(size),
        painter: _CatAccountPainter(color),
      );
}

class _CatAccountPainter extends CustomPainter {
  const _CatAccountPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 24, size.height / 24);
    final fill = Paint()..color = color;
    canvas.drawPath(
      Path()
        ..moveTo(7, 8)
        ..lineTo(7, 3)
        ..quadraticBezierTo(7, 2, 8, 2.5)
        ..lineTo(11, 5)
        ..lineTo(13, 5)
        ..lineTo(16, 2.5)
        ..quadraticBezierTo(17, 2, 17, 3)
        ..lineTo(17, 8)
        ..close(),
      fill,
    );
    canvas.drawCircle(const Offset(12, 9), 5, fill);
    canvas.drawPath(
      Path()
        ..moveTo(4, 22)
        ..quadraticBezierTo(4, 16, 12, 16)
        ..quadraticBezierTo(20, 16, 20, 22)
        ..close(),
      fill,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CatAccountPainter oldDelegate) =>
      oldDelegate.color != color;
}

class MelbelEntrance extends StatefulWidget {
  const MelbelEntrance({
    required this.child,
    this.offsetY = 6,
    super.key,
  });

  final Widget child;
  final double offsetY;

  @override
  State<MelbelEntrance> createState() => _MelbelEntranceState();
}

class _MelbelEntranceState extends State<MelbelEntrance>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
  );
  late final CurvedAnimation _curved = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeOutCubic,
  );
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    if (MediaQuery.disableAnimationsOf(context)) {
      _controller.value = 1.0;
    } else {
      _controller.forward();
    }
  }

  @override
  void dispose() {
    _curved.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return widget.child;
    return RepaintBoundary(
      child: FadeTransition(
        opacity: _curved,
        child: AnimatedBuilder(
          animation: _curved,
          child: widget.child,
          builder: (context, child) => Transform.translate(
            offset: Offset(0, widget.offsetY * (1 - _curved.value)),
            child: child,
          ),
        ),
      ),
    );
  }
}

class MelbelStepProgressBar extends StatefulWidget {
  const MelbelStepProgressBar({
    required this.totalSteps,
    required this.currentStep,
    this.height = 6,
    this.spacing = 0,
    super.key,
  });

  final int totalSteps;
  final int currentStep;
  final double height;
  final double spacing;

  @override
  State<MelbelStepProgressBar> createState() => _MelbelStepProgressBarState();
}

class _MelbelStepProgressBarState extends State<MelbelStepProgressBar>
    with SingleTickerProviderStateMixin {
  late int _fromStep;
  late int _toStep;
  bool _hasStarted = false;
  bool _isMountAnimation = true;
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1150),
  );

  @override
  void initState() {
    super.initState();
    _toStep = widget.currentStep.clamp(0, widget.totalSteps);
    _fromStep = (_toStep - 1).clamp(0, widget.totalSteps);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    if (!_hasStarted) {
      _hasStarted = true;
      if (reducedMotion || _toStep == 0) {
        _controller.value = 1.0;
      } else {
        _controller.forward(from: 0.0);
      }
    } else if (reducedMotion && _controller.isAnimating) {
      _controller.value = 1.0;
    }
  }

  @override
  void didUpdateWidget(covariant MelbelStepProgressBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.currentStep != oldWidget.currentStep ||
        widget.totalSteps != oldWidget.totalSteps) {
      final nextTo = widget.currentStep.clamp(0, widget.totalSteps);
      if (widget.totalSteps != oldWidget.totalSteps) {
        _fromStep = (nextTo - 1).clamp(0, widget.totalSteps);
        _isMountAnimation = true;
      } else {
        _fromStep = oldWidget.currentStep.clamp(0, widget.totalSteps);
        _isMountAnimation = false;
      }
      _toStep = nextTo;
      if (MediaQuery.disableAnimationsOf(context)) {
        _controller.value = 1.0;
      } else {
        _controller.forward(from: 0.0);
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final trackColor =
        isDark ? const Color(0xFF3E3454) : const Color(0xFFE6DCF7);
    final accentHighlight = Color.lerp(
      palette.sage,
      Colors.white,
      isDark ? 0.24 : 0.16,
    )!;

    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, _) {
          final t = reducedMotion ? 1.0 : _controller.value;
          final fillInterval = _isMountAnimation
              ? const Interval(0.08, 0.54, curve: Curves.easeOutCubic)
              : const Interval(0.0, 0.48, curve: Curves.easeOutCubic);
          final sheenInterval = _isMountAnimation
              ? const Interval(0.50, 1.0, curve: Curves.easeInOutCubic)
              : const Interval(0.44, 1.0, curve: Curves.easeInOutCubic);
          final fillT = fillInterval.transform(t);
          final sheenT = sheenInterval.transform(t);
          final advancing = _toStep >= _fromStep;

          return ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: DecoratedBox(
              decoration: BoxDecoration(color: trackColor),
              child: Row(
                spacing: widget.spacing,
                children: [
                  for (var index = 1; index <= widget.totalSteps; index++)
                    () {
                      final double fill;
                      if (advancing) {
                        if (index <= _fromStep) {
                          fill = 1.0;
                        } else if (index <= _toStep) {
                          fill = fillT;
                        } else {
                          fill = 0.0;
                        }
                      } else {
                        if (index <= _toStep) {
                          fill = 1.0;
                        } else if (index <= _fromStep) {
                          fill = 1.0 - fillT;
                        } else {
                          fill = 0.0;
                        }
                      }

                      final showSheen = !reducedMotion &&
                          advancing &&
                          index == _toStep &&
                          sheenT > 0.0 &&
                          sheenT < 1.0;
                      final sheenOpacity = showSheen
                          ? math.sin(sheenT * math.pi).clamp(0.0, 1.0)
                          : 0.0;

                      return Expanded(
                        child: ClipRRect(
                          borderRadius: widget.spacing == 0
                              ? BorderRadius.zero
                              : BorderRadius.circular(999),
                          child: SizedBox(
                            height: widget.height,
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                if (fill > 0.001)
                                  Transform.scale(
                                    alignment: Alignment.centerLeft,
                                    scaleX: fill.clamp(0.0, 1.0),
                                    child: DecoratedBox(
                                      decoration: BoxDecoration(
                                        borderRadius: BorderRadius.circular(999),
                                        color: palette.sage,
                                      ),
                                    ),
                                  ),
                                if (showSheen && sheenOpacity > 0.01)
                                  FractionalTranslation(
                                    translation:
                                        Offset(-1.05 + 2.1 * sheenT, 0),
                                    child: DecoratedBox(
                                      decoration: BoxDecoration(
                                        color: accentHighlight.withValues(
                                          alpha: 0.32 * sheenOpacity,
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      );
                    }(),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class MelbelAnimatedProgressBar extends StatefulWidget {
  const MelbelAnimatedProgressBar({
    required this.value,
    this.height = 8,
    this.semanticsLabel,
    this.animateFromZeroOnMount = true,
    this.fillColor,
    this.trackColor,
    super.key,
  });

  final double value;
  final double height;
  final String? semanticsLabel;
  final bool animateFromZeroOnMount;
  final Color? fillColor;
  final Color? trackColor;

  @override
  State<MelbelAnimatedProgressBar> createState() =>
      _MelbelAnimatedProgressBarState();
}

class _MelbelAnimatedProgressBarState extends State<MelbelAnimatedProgressBar>
    with SingleTickerProviderStateMixin {
  late double _fromValue;
  late double _toValue;
  bool _hasStarted = false;
  late bool _playSheen;
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 680),
  );

  double _fillProgress(double t) {
    final curve = _playSheen
        ? const Interval(0.0, 0.65, curve: Curves.easeOutCubic)
        : Curves.easeOutCubic;
    final curved = curve.transform(t.clamp(0.0, 1.0));
    return (_fromValue + (_toValue - _fromValue) * curved).clamp(0.0, 1.0);
  }

  @override
  void initState() {
    super.initState();
    final clamped = widget.value.clamp(0.0, 1.0).toDouble();
    _toValue = clamped;
    _fromValue = widget.animateFromZeroOnMount ? 0.0 : clamped;
    _playSheen = widget.animateFromZeroOnMount && clamped > 0.05;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    if (!_hasStarted) {
      _hasStarted = true;
      if (reducedMotion || (_fromValue - _toValue).abs() < 0.001) {
        _controller.value = 1.0;
      } else {
        _controller.forward(from: 0.0);
      }
    } else if (reducedMotion && _controller.isAnimating) {
      _controller.value = 1.0;
    }
  }

  @override
  void didUpdateWidget(covariant MelbelAnimatedProgressBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = widget.value.clamp(0.0, 1.0).toDouble();
    if ((next - _toValue).abs() >= 0.0005) {
      _fromValue = _fillProgress(_controller.value);
      _toValue = next;
      _playSheen = false;
      _controller.duration = const Duration(milliseconds: 320);
      if (MediaQuery.disableAnimationsOf(context)) {
        _controller.value = 1.0;
      } else {
        _controller.forward(from: 0.0);
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final resolvedTrack = widget.trackColor ??
        (isDark ? const Color(0xFF3E3454) : const Color(0xFFE6DCF7));
    final baseFill = widget.fillColor ?? palette.sage;

    return Semantics(
      label: widget.semanticsLabel,
      value: '${(_toValue * 100).round()}%',
      child: RepaintBoundary(
        child: AnimatedBuilder(
          animation: _controller,
          builder: (context, _) {
            final t = reducedMotion ? 1.0 : _controller.value;
            final currentFill = reducedMotion ? _toValue : _fillProgress(t);

            return ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: SizedBox(
                width: double.infinity,
                height: widget.height,
                child: DecoratedBox(
                  decoration: BoxDecoration(color: resolvedTrack),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      Transform.scale(
                        alignment: Alignment.centerLeft,
                        scaleX: currentFill.clamp(0.0, 1.0),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: baseFill,
                            borderRadius: BorderRadius.circular(999),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class PlanningStageHeader extends StatelessWidget {
  const PlanningStageHeader({
    required this.step,
    required this.label,
    this.showMascot = false,
    super.key,
  });

  final int step;
  final String label;
  final bool showMascot;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = context.melbel;
    return Semantics(
      label: 'Bước $step trên 3: $label',
      child: MelbelEntrance(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                MelbelStatusPill(
                  label: 'Bước $step/3',
                  tone: MelbelCardTone.sage,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: palette.onSurfaceVariant,
                    ),
                  ),
                ),
                if (showMascot) ...[
                  const SizedBox(width: 8),
                  const MelbelMascot(
                    width: 44,
                    height: 38,
                    showBackdrop: false,
                  ),
                ],
              ],
            ),
            const SizedBox(height: 10),
            MelbelStepProgressBar(
              totalSteps: 3,
              currentStep: step,
            ),
          ],
        ),
      ),
    );
  }
}

class _MelbelPressScale extends StatefulWidget {
  const _MelbelPressScale({
    required this.enabled,
    required this.child,
    this.pressTranslateY = 0.0,
  });

  final bool enabled;
  final double pressTranslateY;
  final Widget child;

  @override
  State<_MelbelPressScale> createState() => _MelbelPressScaleState();
}

class _MelbelPressScaleState extends State<_MelbelPressScale>
    with SingleTickerProviderStateMixin {
  late final AnimationController _press = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 90),
  );

  void _setPressed(bool next) {
    if (!mounted) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _press.value = 0.0;
      return;
    }
    if (next) {
      _press.forward();
    } else {
      _press.reverse();
    }
  }

  @override
  void dispose() {
    _press.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final active = widget.enabled && !reducedMotion;
    if (!active && _press.value != 0.0) {
      _press.value = 0.0;
    }
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: active ? (_) => _setPressed(true) : null,
      onPointerUp: active ? (_) => _setPressed(false) : null,
      onPointerCancel: active ? (_) => _setPressed(false) : null,
      child: AnimatedBuilder(
        animation: _press,
        child: widget.child,
        builder: (context, child) {
          final t = active ? Curves.easeOutCubic.transform(_press.value) : 0.0;
          final s = 1.0 - 0.015 * t;
          return Transform.translate(
            offset: Offset(0, widget.pressTranslateY * t),
            child: Transform.scale(
              scale: s,
              child: child,
            ),
          );
        },
      ),
    );
  }
}

Color _sculptedLipColor(
  MelbelCardTone tone,
  MelbelPalette palette,
  bool isDark,
) {
  if (isDark) {
    return tone == MelbelCardTone.muted
        ? Colors.transparent
        : MelbelFinchColors.homeCardLip(true);
  }
  return switch (tone) {
    MelbelCardTone.neutral => const Color(0xFFE0D5F5),
    MelbelCardTone.sage => const Color(0xFFD5C6F5),
    MelbelCardTone.amber => const Color(0xFFEDD9A8),
    MelbelCardTone.success => const Color(0xFFC7E3D5),
    MelbelCardTone.softError => const Color(0xFFF0CBC8),
    MelbelCardTone.muted => Colors.transparent,
  };
}

class MelbelCard extends StatelessWidget {
  const MelbelCard({
    required this.child,
    this.padding = const EdgeInsets.all(MelbelMetrics.cardPadding),
    this.color,
    this.lipColor,
    this.borderColor,
    this.borderWidth = 0.0,
    this.borderRadius = MelbelMetrics.cardRadius,
    this.tone = MelbelCardTone.neutral,
    this.elevated = true,
    this.flatSpecShadow = true,
    this.onTap,
    super.key,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final Color? color;
  final Color? lipColor;
  final Color? borderColor;
  final double borderWidth;
  final double borderRadius;
  final MelbelCardTone tone;
  final bool elevated;
  final bool flatSpecShadow;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final (bg, stroke) = switch (tone) {
      MelbelCardTone.neutral => (
          palette.surface,
          palette.hairline,
        ),
      MelbelCardTone.muted => (palette.mutedSurface, palette.hairline),
      MelbelCardTone.sage => (
          palette.sageSoft,
          palette.sage.withValues(alpha: 0.28),
        ),
      MelbelCardTone.amber => (
          palette.amberSoft,
          palette.amber.withValues(alpha: isDark ? 0.44 : 0.36),
        ),
      MelbelCardTone.softError => (
          palette.softErrorSoft,
          palette.softError.withValues(alpha: 0.30),
        ),
      MelbelCardTone.success => (
          palette.successSoft,
          palette.success.withValues(alpha: 0.28),
        ),
    };

    final resolvedBg = color ?? bg;
    final effectiveBorderWidth =
        borderWidth > 0 ? borderWidth : (highContrast ? 1.5 : 0.0);
    final effectiveBorderColor = borderWidth > 0
        ? (borderColor ?? stroke)
        : highContrast
            ? palette.controlOutline
            : (tone == MelbelCardTone.neutral || tone == MelbelCardTone.muted
                ? palette.hairline
                : stroke);
    final side = effectiveBorderWidth <= 0
        ? BorderSide.none
        : BorderSide(color: effectiveBorderColor, width: effectiveBorderWidth);
    final resolvedLipColor =
        lipColor ?? _sculptedLipColor(tone, palette, isDark);
    final shadows = !elevated || tone == MelbelCardTone.muted || highContrast
        ? const <BoxShadow>[]
        : flatSpecShadow
            ? MelbelFinchColors.specShadow()
            : [
                BoxShadow(
                  color: isDark
                      ? Colors.black.withValues(alpha: 0.34)
                      : resolvedLipColor.withValues(alpha: 0.45),
                  blurRadius: isDark ? 10 : 8,
                  offset: Offset(0, isDark ? 3 : 2),
                ),
              ];
    final content = Padding(padding: padding, child: child);

    final card = SizedBox(
      width: double.infinity,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(borderRadius),
          boxShadow: shadows,
        ),
        child: Material(
          color: resolvedBg,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(borderRadius),
            side: side,
          ),
          clipBehavior: Clip.antiAlias,
          child: onTap == null
              ? content
              : Semantics(
                  button: true,
                  child: InkWell(
                    onTap: () {
                      HapticFeedback.selectionClick();
                      onTap!();
                    },
                    hoverColor: palette.accentInk.withValues(
                      alpha: isDark ? 0.08 : 0.05,
                    ),
                    focusColor: palette.accentInk.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(borderRadius),
                    child: content,
                  ),
                ),
        ),
      ),
    );
    return onTap == null
        ? card
        : _MelbelPressScale(enabled: true, pressTranslateY: 2.0, child: card);
  }
}

/// Unified section header matching Home's `_FinchHomeGoalHeader` scale (16px w700).
class MelbelSectionHeader extends StatelessWidget {
  const MelbelSectionHeader(
    this.title, {
    this.icon,
    this.leading,
    this.trailing,
    this.padding = const EdgeInsets.fromLTRB(2, 6, 2, 8),
    super.key,
  });

  final String title;
  final IconData? icon;
  final Widget? leading;
  final Widget? trailing;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final ink = context.melbel.onSurface;
    final style = Theme.of(context).textTheme.titleMedium?.copyWith(
          fontSize: MelbelMetrics.sectionTitleSize,
          height: 1.3,
          fontWeight: FontWeight.w800,
          color: ink,
        );
    return Semantics(
      header: true,
      child: Padding(
        padding: padding,
        child: Row(
          children: [
            if (leading != null) ...[
              leading!,
              const SizedBox(width: 8),
            ] else if (icon != null) ...[
              Icon(icon, size: 18, color: ink),
              const SizedBox(width: 8),
            ],
            Expanded(
              child: Text(
                title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: style,
              ),
            ),
            if (trailing != null) ...[
              const SizedBox(width: 8),
              trailing!,
            ],
          ],
        ),
      ),
    );
  }
}

/// Hairline divider between flat list rows without enclosing box containers.
class MelbelFlatDivider extends StatelessWidget {
  const MelbelFlatDivider({
    this.indent = 0,
    this.endIndent = 0,
    super.key,
  });

  final double indent;
  final double endIndent;

  @override
  Widget build(BuildContext context) => Divider(
        height: 1,
        thickness: 1,
        indent: indent,
        endIndent: endIndent,
        color: context.melbel.hairline,
      );
}

/// Unified list row matching Home's item scale (`minHeight: 56`, 38px badge).
class MelbelListRow extends StatelessWidget {
  const MelbelListRow({
    required this.icon,
    required this.title,
    this.subtitle,
    this.stickerIndex = 0,
    this.badgeBg,
    this.badgeFg,
    this.trailing,
    this.onTap,
    this.showChevron = true,
    this.minimal = false,
    this.minimalIconSize = 21,
    this.minimalCircleChevron = true,
    this.padding = const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
    super.key,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final int stickerIndex;
  final Color? badgeBg;
  final Color? badgeFg;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool showChevron;
  final bool minimal;
  final double minimalIconSize;
  final bool minimalCircleChevron;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final (defaultBg, defaultFg) =
        MelbelFinchColors.stickerPair(stickerIndex, isDark: isDark);
    final content = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: MelbelMetrics.rowMinHeight),
      child: Padding(
        padding: padding,
        child: Row(
          children: [
            if (minimal)
              SizedBox(
                width: math.max(28.0, minimalIconSize),
                height: math.max(28.0, minimalIconSize),
                child: Center(
                  child: Icon(
                    icon,
                    size: minimalIconSize,
                    color: badgeFg ?? palette.accentInk,
                  ),
                ),
              )
            else
              MelbelStickerBadge(
                icon: icon,
                backgroundColor: badgeBg ?? defaultBg,
                iconColor: badgeFg ?? defaultFg,
                size: MelbelMetrics.rowBadgeSize,
              ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontSize: MelbelMetrics.sectionTitleSize,
                      height: 1.3,
                      fontWeight: FontWeight.w700,
                      color: palette.onSurface,
                    ),
                  ),
                  if (subtitle != null && subtitle!.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontSize: MelbelMetrics.detailTextSize,
                        height: 1.4,
                        fontWeight: FontWeight.w500,
                        color: palette.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (trailing != null) ...[
              const SizedBox(width: 8),
              trailing!,
            ] else if (onTap != null && showChevron) ...[
              const SizedBox(width: 8),
              if (minimal && minimalCircleChevron)
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: MelbelCalmSurface.lilacBand(isDark),
                    border: MediaQuery.highContrastOf(context)
                        ? Border.all(
                            color: palette.controlOutline,
                            width: 1.5,
                          )
                        : null,
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: palette.accentInk,
                  ),
                )
              else
                Icon(
                  Icons.chevron_right_rounded,
                  size: 20,
                  color: minimal ? palette.accentInk : palette.onSurfaceVariant,
                ),
            ],
          ],
        ),
      ),
    );

    if (onTap == null) return content;

    final rowRadius = minimal ? BorderRadius.circular(14) : BorderRadius.zero;
    return Material(
      type: MaterialType.transparency,
      borderRadius: rowRadius,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        borderRadius: minimal ? rowRadius : null,
        onTap: () {
          HapticFeedback.selectionClick();
          onTap!();
        },
        hoverColor: palette.accentInk.withValues(alpha: isDark ? 0.08 : 0.05),
        focusColor: palette.accentInk.withValues(alpha: 0.12),
        child: content,
      ),
    );
  }
}

/// Groups related rows in a single 20px-radius Home-matched card with dividers,
/// or as a clean flat divider list directly on canvas when [flat] is true.
class MelbelGroupedListCard extends StatelessWidget {
  const MelbelGroupedListCard({
    required this.children,
    this.dividerIndent = 64,
    this.padding = const EdgeInsets.symmetric(vertical: 2),
    this.flat = false,
    super.key,
  });

  final List<Widget> children;
  final double dividerIndent;
  final EdgeInsetsGeometry padding;
  final bool flat;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    if (flat) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0)
              Divider(
                height: 1,
                thickness: 1,
                indent: dividerIndent,
                color: context.melbel.controlOutline
                    .withValues(alpha: isDark ? 0.22 : 0.18),
              ),
            children[i],
          ],
        ],
      );
    }
    return MelbelCard(
      flatSpecShadow: true,
      color: MelbelFinchColors.surface(isDark),
      borderRadius: MelbelMetrics.cardRadius,
      padding: padding,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < children.length; i++) ...[
              if (i > 0) MelbelFlatDivider(indent: dividerIndent),
              children[i],
            ],
          ],
        ),
      ),
    );
  }
}

/// Full-width flat row with bare icon, bold title, optional subtitle, and
/// trailing control or chevron — inspired by native Settings & Facebook lists.
class MelbelFlatRow extends StatelessWidget {
  const MelbelFlatRow({
    required this.icon,
    required this.title,
    this.subtitle,
    this.iconColor,
    this.trailing,
    this.showChevron = true,
    this.padding = const EdgeInsets.symmetric(horizontal: 4, vertical: 12),
    this.onTap,
    super.key,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final Color? iconColor;
  final Widget? trailing;
  final bool showChevron;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final effectiveIconColor = iconColor ?? palette.accentInk;
    final resolvedTrailing = trailing ??
        (onTap != null && showChevron
            ? Icon(
                Icons.chevron_right_rounded,
                color: palette.onSurfaceVariant,
              )
            : null);

    return Material(
      type: MaterialType.transparency,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap == null
            ? null
            : () {
                HapticFeedback.selectionClick();
                onTap!();
              },
        borderRadius: BorderRadius.circular(14),
        child: ConstrainedBox(
          constraints:
              const BoxConstraints(minHeight: MelbelMetrics.rowMinHeight),
          child: Padding(
            padding: padding,
            child: Row(
              children: [
                Icon(icon,
                    size: MelbelMetrics.iconSize, color: effectiveIconColor),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontSize: MelbelMetrics.sectionTitleSize,
                          fontWeight: FontWeight.w700,
                          color: palette.onSurface,
                        ),
                      ),
                      if (subtitle != null && subtitle!.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          subtitle!,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: palette.onSurfaceVariant,
                            height: 1.3,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (resolvedTrailing != null) ...[
                  const SizedBox(width: 8),
                  resolvedTrailing,
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Secondary details stay reachable without competing with the next action.
class MelbelDisclosure extends StatelessWidget {
  const MelbelDisclosure({
    required this.title,
    required this.children,
    this.summary,
    this.icon,
    this.boxed = true,
    this.initiallyExpanded = false,
    super.key,
  });

  final String title;
  final String? summary;
  final IconData? icon;
  final bool boxed;
  final bool initiallyExpanded;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final shape =
        RoundedRectangleBorder(borderRadius: BorderRadius.circular(24));
    final expansion = Theme(
      data: theme.copyWith(dividerColor: Colors.transparent),
      child: ExpansionTile(
        key: PageStorageKey<String>(title),
        initiallyExpanded: initiallyExpanded,
        shape: boxed ? shape : const Border(),
        collapsedShape: boxed ? shape : const Border(),
        tilePadding: boxed
            ? const EdgeInsets.symmetric(horizontal: 16, vertical: 6)
            : const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
        expansionAnimationStyle: MediaQuery.disableAnimationsOf(context)
            ? AnimationStyle.noAnimation
            : null,
        leading: icon == null
            ? null
            : boxed
                ? Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: palette.sageSoft,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Icon(
                      icon,
                      size: 20,
                      color: isDark ? palette.onSageSoft : palette.sage,
                    ),
                  )
                : Icon(
                    icon,
                    size: 22,
                    color: palette.accentInk,
                  ),
        title: Text(
          title,
          style: theme.textTheme.titleMedium?.copyWith(
            fontSize: 16.5,
            fontWeight: FontWeight.w700,
            color: palette.onSurface,
          ),
        ),
        subtitle: summary == null
            ? null
            : Text(
                summary!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: palette.onSurfaceVariant,
                ),
              ),
        childrenPadding: boxed
            ? const EdgeInsets.fromLTRB(16, 0, 16, 16)
            : const EdgeInsets.fromLTRB(4, 4, 4, 14),
        expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
    if (!boxed) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          expansion,
          const MelbelFlatDivider(),
        ],
      );
    }
    return MelbelCard(
      borderRadius: MelbelMetrics.cardRadius,
      padding: EdgeInsets.zero,
      child: expansion,
    );
  }
}

/// Cozy pill/rounded speech bubble with a pointer tail pointing toward Melbel.
class MelbelSpeechBubble extends StatelessWidget {
  const MelbelSpeechBubble({
    required this.text,
    this.textAlign = TextAlign.center,
    this.tailOnLeft = true,
    this.padding = const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
    super.key,
  });

  final String text;
  final TextAlign textAlign;
  final bool tailOnLeft;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final fill = isDark ? const Color(0xFF3E2E54) : Colors.white;

    return Stack(
      clipBehavior: Clip.none,
      alignment: tailOnLeft ? Alignment.centerLeft : Alignment.centerRight,
      children: [
        if (tailOnLeft)
          Positioned(
            left: -5,
            child: Transform.rotate(
              angle: 0.785398, // 45 deg
              child: Container(
                width: 12,
                height: 12,
                decoration: BoxDecoration(
                  color: fill,
                  borderRadius: BorderRadius.circular(2),
                  border: highContrast
                      ? Border.all(color: palette.controlOutline, width: 1.5)
                      : null,
                ),
              ),
            ),
          )
        else
          Positioned(
            right: -5,
            child: Transform.rotate(
              angle: 0.785398,
              child: Container(
                width: 12,
                height: 12,
                decoration: BoxDecoration(
                  color: fill,
                  borderRadius: BorderRadius.circular(2),
                  border: highContrast
                      ? Border.all(color: palette.controlOutline, width: 1.5)
                      : null,
                ),
              ),
            ),
          ),
        Container(
          padding: padding,
          decoration: BoxDecoration(
            color: fill,
            borderRadius: BorderRadius.circular(18),
            border: highContrast
                ? Border.all(color: palette.controlOutline, width: 1.5)
                : null,
          ),
          child: Text(
            text,
            textAlign: textAlign,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w800,
              color: palette.onSurface,
              height: 1.28,
            ),
          ),
        ),
      ],
    );
  }
}

class MelbelStatusPill extends StatelessWidget {
  const MelbelStatusPill({
    required this.label,
    this.icon,
    this.tone = MelbelCardTone.muted,
    super.key,
  });

  final String label;
  final IconData? icon;
  final MelbelCardTone tone;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final (bg, fg, borderColor) = switch (tone) {
      MelbelCardTone.neutral => (
          palette.surface,
          palette.onSurface,
          palette.hairline,
        ),
      MelbelCardTone.muted => (
          palette.mutedSurface,
          palette.onSurfaceVariant,
          palette.hairline,
        ),
      MelbelCardTone.sage => (
          isDark ? const Color(0xFF4C3566) : const Color(0xFFE3D0FA),
          palette.accentInk,
          palette.sage.withValues(alpha: isDark ? 0.45 : 0.24),
        ),
      MelbelCardTone.amber => (
          MelbelFinchColors.goldSoft(isDark),
          palette.onAmberSoft,
          palette.amber.withValues(alpha: isDark ? 0.48 : 0.36),
        ),
      MelbelCardTone.softError => (
          palette.softErrorSoft,
          palette.onSoftErrorSoft,
          palette.softError.withValues(alpha: 0.30),
        ),
      MelbelCardTone.success => (
          palette.successSoft,
          palette.onSuccessSoft,
          palette.success.withValues(alpha: 0.30),
        ),
    };

    final highContrast = MediaQuery.highContrastOf(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
        border: highContrast
            ? Border.all(color: palette.controlOutline, width: 1.5)
            : null,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 14, color: fg),
            const SizedBox(width: 5),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: fg,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.1,
                  ),
            ),
          ),
        ],
      ),
    );
  }
}

class PrimaryCta extends StatelessWidget {
  const PrimaryCta({
    required this.label,
    required this.onPressed,
    this.icon,
    this.height = MelbelMetrics.primaryButtonHeight,
    this.minHitHeight,
    this.borderRadius = MelbelMetrics.buttonRadius,
    this.flatSpecStyle = true,
    this.backgroundColor,
    this.foregroundColor,
    this.lipColor,
    super.key,
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final double height;
  final double? minHitHeight;
  final double borderRadius;
  final bool flatSpecStyle;
  final Color? backgroundColor;
  final Color? foregroundColor;
  final Color? lipColor;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final enabled = onPressed != null;
    final pillFill = backgroundColor ?? MelbelFinchColors.homeCtaFill(isDark);
    final fgColor = foregroundColor ?? MelbelFinchColors.homeCtaOnFill(isDark);
    final radius = BorderRadius.circular(borderRadius);
    final squircle = RoundedRectangleBorder(
      borderRadius: radius,
      side: highContrast
          ? BorderSide(color: palette.controlOutline, width: 1.5)
          : BorderSide.none,
    );

    if (flatSpecStyle) {
      return _MelbelPressScale(
        enabled: enabled,
        pressTranslateY: 1.5,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: minHitHeight ?? 44.0),
          child: SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(
                minimumSize: Size(0, height),
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                tapTargetSize: MaterialTapTargetSize.padded,
                backgroundColor: pillFill,
                foregroundColor: fgColor,
                disabledBackgroundColor: palette.selectedSurface,
                disabledForegroundColor: palette.onSurfaceVariant,
                shape: squircle,
                elevation: 0,
                shadowColor: Colors.transparent,
              ),
              onPressed: onPressed == null
                  ? null
                  : () {
                      HapticFeedback.selectionClick();
                      onPressed!();
                    },
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (icon != null) ...[
                    Icon(icon, size: 18),
                    const SizedBox(width: 6),
                  ],
                  Flexible(
                    child: Text(
                      label,
                      textAlign: TextAlign.center,
                      style: textTheme.titleMedium?.copyWith(
                        fontSize: 16.5,
                        height: 22 / 16.5,
                        fontWeight: FontWeight.w700,
                        color: enabled ? fgColor : palette.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return _MelbelPressScale(
      enabled: enabled,
      pressTranslateY: 2.5,
      child: SizedBox(
        width: double.infinity,
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: radius,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: height),
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
                backgroundColor: pillFill,
                foregroundColor: fgColor,
                disabledBackgroundColor: palette.selectedSurface,
                disabledForegroundColor: palette.onSurfaceVariant,
                shape: squircle,
                elevation: 0,
                shadowColor: Colors.transparent,
              ),
              onPressed: onPressed == null
                  ? null
                  : () {
                      HapticFeedback.selectionClick();
                      onPressed!();
                    },
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (icon != null) ...[
                    Icon(icon, size: 19),
                    const SizedBox(width: 6),
                  ],
                  Flexible(
                    child: Text(
                      label,
                      textAlign: TextAlign.center,
                      style: textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: enabled ? fgColor : palette.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class SecondaryCta extends StatelessWidget {
  const SecondaryCta({
    required this.label,
    required this.onPressed,
    this.icon,
    this.height = MelbelMetrics.primaryButtonHeight,
    this.borderRadius = MelbelMetrics.buttonRadius,
    this.backgroundColor,
    super.key,
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final double height;
  final double borderRadius;
  final Color? backgroundColor;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final enabled = onPressed != null;
    final bg = backgroundColor ?? MelbelCalmSurface.lilacBand(isDark);
    final radius = BorderRadius.circular(borderRadius);
    final borderSide = highContrast
        ? BorderSide(color: palette.controlOutline, width: 1.5)
        : BorderSide.none;

    return _MelbelPressScale(
      enabled: enabled,
      pressTranslateY: 1.5,
      child: SizedBox(
        width: double.infinity,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: height),
          child: OutlinedButton(
            style: OutlinedButton.styleFrom(
              minimumSize: Size(0, height),
              padding:
                  const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              tapTargetSize: MaterialTapTargetSize.padded,
              backgroundColor: bg,
              foregroundColor: palette.onSurface,
              disabledForegroundColor:
                  palette.onSurfaceVariant.withValues(alpha: 0.6),
              side: borderSide,
              shape: RoundedRectangleBorder(borderRadius: radius),
            ),
            onPressed: onPressed == null
                ? null
                : () {
                    HapticFeedback.selectionClick();
                    onPressed!();
                  },
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (icon != null) ...[
                  Icon(
                    icon,
                    size: 18,
                    color: enabled
                        ? palette.onSurface
                        : palette.onSurfaceVariant.withValues(alpha: 0.6),
                  ),
                  const SizedBox(width: 6),
                ],
                Flexible(
                  child: Text(
                    label,
                    textAlign: TextAlign.center,
                    style: textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: enabled
                          ? palette.onSurface
                          : palette.onSurfaceVariant.withValues(alpha: 0.6),
                    ),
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

class Eyebrow extends StatelessWidget {
  const Eyebrow(this.text, {this.color, super.key});

  final String text;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    return Text(
      text.toUpperCase(),
      style: Theme.of(context).textTheme.labelMedium?.copyWith(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.75,
            color: color ?? palette.onSurfaceVariant,
          ),
    );
  }
}

enum MelbelBubbleTail { left, right, top }

/// Creative conversational VA speech bubble replacing flat text blocks.
///
/// Renders a soft curved tail pointing toward Melbel, a gentle sender header
/// with a unified lavender/honey accent dot, and smooth message transitions
/// while staying GPU-light at 60 FPS.
class MelbelChatBubble extends StatelessWidget {
  const MelbelChatBubble({
    this.senderLabel = 'Melbel',
    this.badge,
    this.title,
    this.titleIsHeader = false,
    this.message,
    this.footnote,
    this.child,
    this.tone = MelbelCardTone.sage,
    this.tail = MelbelBubbleTail.left,
    this.centered = false,
    super.key,
  });

  final String? senderLabel;
  final String? badge;
  final String? title;
  final bool titleIsHeader;
  final String? message;
  final String? footnote;
  final Widget? child;
  final MelbelCardTone tone;
  final MelbelBubbleTail tail;
  final bool centered;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final textTheme = theme.textTheme;
    final reducedMotion = MediaQuery.disableAnimationsOf(context);

    final (bg, border, fg, dotColor, badgeBg, badgeFg) = switch (tone) {
      MelbelCardTone.amber => (
          palette.amberSoft,
          palette.amber.withValues(alpha: 0.42),
          palette.onAmberSoft,
          palette.amber,
          isDark
              ? const Color(0xFF4D4238)
              : palette.surface.withValues(alpha: 0.78),
          palette.onAmberSoft,
        ),
      MelbelCardTone.sage => (
          palette.sageSoft,
          palette.sage.withValues(alpha: 0.36),
          palette.onSageSoft,
          palette.amber,
          isDark
              ? const Color(0xFF4B3D65)
              : palette.surface.withValues(alpha: 0.78),
          palette.onSageSoft,
        ),
      MelbelCardTone.muted => (
          palette.mutedSurface,
          palette.hairline,
          palette.onSurface,
          palette.sage,
          palette.surface,
          palette.onSurfaceVariant,
        ),
      MelbelCardTone.softError => (
          palette.softErrorSoft,
          palette.softError.withValues(alpha: 0.38),
          palette.onSoftErrorSoft,
          palette.softError,
          palette.surface.withValues(alpha: 0.72),
          palette.onSoftErrorSoft,
        ),
      MelbelCardTone.success => (
          palette.successSoft,
          palette.success.withValues(alpha: 0.32),
          palette.onSuccessSoft,
          palette.success,
          palette.surface.withValues(alpha: 0.78),
          palette.onSuccessSoft,
        ),
      MelbelCardTone.neutral => (
          palette.surface,
          palette.hairline,
          palette.onSurface,
          palette.sage,
          palette.mutedSurface,
          palette.onSurfaceVariant,
        ),
    };

    final bubble = AnimatedContainer(
      duration:
          reducedMotion ? Duration.zero : const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      padding: EdgeInsets.fromLTRB(
        MelbelMetrics.cardPadding + (tail == MelbelBubbleTail.left ? 9 : 0),
        MelbelMetrics.cardPadding + (tail == MelbelBubbleTail.top ? 8 : 0),
        MelbelMetrics.cardPadding + (tail == MelbelBubbleTail.right ? 9 : 0),
        15,
      ),
      decoration: ShapeDecoration(
        color: bg,
        shadows: MediaQuery.highContrastOf(context)
            ? const []
            : const <BoxShadow>[],
        shape: _MelbelBubbleShape(
          tail: tail,
          borderColor: isDark
              ? (tone == MelbelCardTone.softError
                  ? border
                  : palette.hairline.withValues(alpha: 0.55))
              : palette.hairline,
          borderWidth: MediaQuery.highContrastOf(context) ? 1.5 : 0,
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment:
            centered ? CrossAxisAlignment.center : CrossAxisAlignment.start,
        children: [
          if (senderLabel != null || badge != null) ...[
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              alignment: centered ? WrapAlignment.center : WrapAlignment.start,
              children: [
                if (senderLabel != null)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: dotColor,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          senderLabel!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.labelSmall?.copyWith(
                            color: fg.withValues(alpha: 0.85),
                            fontWeight: FontWeight.w700,
                            letterSpacing: 0.2,
                          ),
                        ),
                      ),
                    ],
                  ),
                if (badge != null)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: badgeBg,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      badge!,
                      style: textTheme.labelSmall?.copyWith(
                        fontSize: 14,
                        color: badgeFg.withValues(alpha: 0.9),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 6),
          ],
          if (title != null) ...[
            Semantics(
              header: titleIsHeader,
              child: Text(
                title!,
                textAlign: centered ? TextAlign.center : TextAlign.start,
                style: textTheme.titleLarge?.copyWith(
                  fontSize: 19,
                  color: fg,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            if (message != null || child != null) const SizedBox(height: 4),
          ],
          if (message != null)
            AnimatedSwitcher(
              duration: reducedMotion
                  ? Duration.zero
                  : const Duration(milliseconds: 200),
              child: Align(
                key: ValueKey(message),
                alignment: centered ? Alignment.center : Alignment.centerLeft,
                child: Text(
                  message!,
                  textAlign: centered ? TextAlign.center : TextAlign.start,
                  style: textTheme.bodyLarge?.copyWith(
                    fontSize: title == null && child == null ? 17.5 : null,
                    fontWeight:
                        title == null && child == null ? FontWeight.w600 : null,
                    color: fg.withValues(alpha: title != null ? 0.92 : 1.0),
                    height: 1.42,
                  ),
                ),
              ),
            ),
          if (child != null) child!,
          if (footnote != null) ...[
            const SizedBox(height: 8),
            Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Icon(
                    Icons.auto_awesome_rounded,
                    size: 13,
                    color: dotColor,
                  ),
                ),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    footnote!,
                    style: textTheme.labelSmall?.copyWith(
                      color: fg.withValues(alpha: 0.72),
                      fontWeight: FontWeight.w500,
                      height: 1.35,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );

    if (tail == MelbelBubbleTail.top) {
      return bubble;
    }
    return SizedBox(width: double.infinity, child: bubble);
  }
}

class _MelbelBubbleShape extends ShapeBorder {
  const _MelbelBubbleShape({
    required this.tail,
    required this.borderColor,
    this.borderWidth = 1.1,
  });

  final MelbelBubbleTail tail;
  final Color borderColor;
  final double borderWidth;

  @override
  EdgeInsetsGeometry get dimensions => EdgeInsets.zero;

  @override
  ShapeBorder scale(double t) => _MelbelBubbleShape(
        tail: tail,
        borderColor: borderColor,
        borderWidth: borderWidth * t,
      );

  @override
  Path getInnerPath(Rect rect, {TextDirection? textDirection}) =>
      getOuterPath(rect.deflate(borderWidth), textDirection: textDirection);

  @override
  Path getOuterPath(Rect rect, {TextDirection? textDirection}) {
    final tailDepth = tail == MelbelBubbleTail.top ? 8.0 : 9.0;
    final tailSpan = tail == MelbelBubbleTail.top ? 16.0 : 14.0;

    final l = rect.left + (tail == MelbelBubbleTail.left ? tailDepth : 0.0);
    final t = rect.top + (tail == MelbelBubbleTail.top ? tailDepth : 0.0);
    final rEdge =
        rect.right - (tail == MelbelBubbleTail.right ? tailDepth : 0.0);
    final b = rect.bottom;

    final w = math.max(0.0, rEdge - l);
    final h = math.max(0.0, b - t);
    final maxR = math.min(w, h) / 2.0;

    final tlR = tail == MelbelBubbleTail.left
        ? math.min(10.0, maxR)
        : math.min(MelbelMetrics.cardRadius, maxR);
    final trR = tail == MelbelBubbleTail.right
        ? math.min(10.0, maxR)
        : math.min(MelbelMetrics.cardRadius, maxR);
    final blR = math.min(MelbelMetrics.cardRadius, maxR);
    final brR = math.min(MelbelMetrics.cardRadius, maxR);

    final path = Path()..moveTo(l + tlR, t);

    // Top edge (+ optional top tail centered horizontally)
    if (tail == MelbelBubbleTail.top && w >= tailSpan + tlR + trR + 8.0) {
      final cx = (l + rEdge) / 2.0;
      path
        ..lineTo(cx - tailSpan / 2.0, t)
        ..quadraticBezierTo(
            cx - tailSpan * 0.14, t - tailDepth * 0.65, cx, rect.top)
        ..quadraticBezierTo(
            cx + tailSpan * 0.14, t - tailDepth * 0.65, cx + tailSpan / 2.0, t);
    }
    path
      ..lineTo(rEdge - trR, t)
      ..arcToPoint(
        Offset(rEdge, t + trR),
        radius: Radius.circular(trR),
        clockwise: true,
      );

    // Right edge (+ optional right tail aligned with mascot vertically)
    if (tail == MelbelBubbleTail.right && h >= tailSpan + trR + brR + 4.0) {
      final minTop = t + trR + 2.0;
      final maxTop = math.max(minTop, b - brR - tailSpan - 2.0);
      final tailTop = (t + 20.0).clamp(minTop, maxTop);
      final tailBot = tailTop + tailSpan;
      final tailMid = (tailTop + tailBot) / 2.0;
      path
        ..lineTo(rEdge, tailTop)
        ..quadraticBezierTo(rEdge + tailDepth * 0.62, tailTop + tailSpan * 0.15,
            rect.right, tailMid)
        ..quadraticBezierTo(rEdge + tailDepth * 0.62, tailBot - tailSpan * 0.15,
            rEdge, tailBot);
    }
    path
      ..lineTo(rEdge, b - brR)
      ..arcToPoint(
        Offset(rEdge - brR, b),
        radius: Radius.circular(brR),
        clockwise: true,
      )
      ..lineTo(l + blR, b)
      ..arcToPoint(
        Offset(l, b - blR),
        radius: Radius.circular(blR),
        clockwise: true,
      );

    // Left edge (+ optional left tail aligned with mascot vertically)
    if (tail == MelbelBubbleTail.left && h >= tailSpan + tlR + blR + 4.0) {
      final minTop = t + tlR + 2.0;
      final maxTop = math.max(minTop, b - blR - tailSpan - 2.0);
      final tailTop = (t + 20.0).clamp(minTop, maxTop);
      final tailBot = tailTop + tailSpan;
      final tailMid = (tailTop + tailBot) / 2.0;
      path
        ..lineTo(l, tailBot)
        ..quadraticBezierTo(
            l - tailDepth * 0.62, tailBot - tailSpan * 0.15, rect.left, tailMid)
        ..quadraticBezierTo(
            l - tailDepth * 0.62, tailTop + tailSpan * 0.15, l, tailTop);
    }
    path
      ..lineTo(l, t + tlR)
      ..arcToPoint(
        Offset(l + tlR, t),
        radius: Radius.circular(tlR),
        clockwise: true,
      )
      ..close();

    return path;
  }

  @override
  void paint(Canvas canvas, Rect rect, {TextDirection? textDirection}) {
    if (borderWidth <= 0) return;
    final paint = Paint()
      ..color = borderColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = borderWidth
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round;
    canvas.drawPath(
      getOuterPath(rect.deflate(borderWidth / 2.0),
          textDirection: textDirection),
      paint,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is _MelbelBubbleShape &&
      other.tail == tail &&
      other.borderColor == borderColor &&
      other.borderWidth == borderWidth;

  @override
  int get hashCode => Object.hash(tail, borderColor, borderWidth);
}

/// Companion VA chat block pairing an interactive [MelbelMascot] avatar pad
/// with a [MelbelChatBubble] whose tail points directly toward Melbel.
class MelbelChatBlock extends StatelessWidget {
  const MelbelChatBlock({
    this.senderLabel = 'Melbel',
    this.badge,
    this.title,
    this.titleIsHeader = false,
    this.message,
    this.footnote,
    this.child,
    this.tone = MelbelCardTone.sage,
    this.expression = CatExpression.neutral,
    this.avatarOnRight = false,
    this.mascotWidth = MelbelMetrics.mascotWidth,
    this.mascotHeight = MelbelMetrics.mascotHeight,
    this.customImageAsset,
    this.onPetted,
    super.key,
  });

  final String? senderLabel;
  final String? badge;
  final String? title;
  final bool titleIsHeader;
  final String? message;
  final String? footnote;
  final Widget? child;
  final MelbelCardTone tone;
  final CatExpression expression;
  final bool avatarOnRight;
  final double mascotWidth;
  final double mascotHeight;
  final String? customImageAsset;
  final ValueChanged<String>? onPetted;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = math.min(mascotWidth, constraints.maxWidth * 0.30);
        final h = mascotHeight * w / mascotWidth;

        final avatar = MelbelCushionAvatar(
          expression: expression,
          width: w,
          height: h,
          customImageAsset: customImageAsset,
          onPetted: onPetted,
        );

        final bubble = Expanded(
          child: MelbelChatBubble(
            senderLabel: senderLabel,
            badge: badge,
            title: title,
            titleIsHeader: titleIsHeader,
            message: message,
            footnote: footnote,
            tone: tone,
            tail:
                avatarOnRight ? MelbelBubbleTail.right : MelbelBubbleTail.left,
            child: child,
          ),
        );

        return Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: avatarOnRight
              ? [bubble, const SizedBox(width: 8), avatar]
              : [avatar, const SizedBox(width: 8), bubble],
        );
      },
    );
  }
}

/// Compact Bento quick-action tile used across Home and Calendar grids.
class MelbelActionTile extends StatelessWidget {
  const MelbelActionTile({
    required this.icon,
    required this.title,
    required this.onTap,
    this.subtitle,
    this.useHoney = false,
    this.compact = false,
    super.key,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final bool useHoney;
  final bool compact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final text = Theme.of(context).textTheme;
    final badgeBg = useHoney
        ? (isDark ? const Color(0xFF483E36) : const Color(0xFFFDF1D2))
        : (isDark ? const Color(0xFF564576) : const Color(0xFFECE2FA));
    final iconColor = useHoney
        ? (isDark ? const Color(0xFFF0CA6C) : const Color(0xFFC99D3E))
        : (isDark ? const Color(0xFFC5B2F2) : const Color(0xFF8368C4));
    final badgeSize = compact ? 48.0 : 56.0;

    return MelbelCard(
      color: MelbelCalmSurface.tintedPanel(isDark),
      elevated: false,
      flatSpecShadow: false,
      padding: EdgeInsets.fromLTRB(
        16,
        compact ? MelbelMetrics.compactPadding : MelbelMetrics.cardPadding,
        16,
        compact ? 14 : 20,
      ),
      borderRadius: MelbelMetrics.cardRadius,
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            width: badgeSize,
            height: badgeSize,
            decoration: BoxDecoration(
              color: badgeBg,
              borderRadius: BorderRadius.circular(compact ? 16 : 18),
            ),
            child: Icon(icon, size: compact ? 23 : 26, color: iconColor),
          ),
          SizedBox(height: compact ? 12 : 16),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.center,
            child: Text(
              title,
              maxLines: 1,
              textAlign: TextAlign.center,
              style: text.titleMedium?.copyWith(
                fontSize: 16.0,
                color: palette.onSurface,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          if (subtitle != null) ...[
            const SizedBox(height: 4),
            Text(
              subtitle!,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: text.labelSmall?.copyWith(
                color: palette.onSurfaceVariant,
                height: 1.3,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Tactile squircle icon-first control (with optional 1–2 word micro-label and
/// counter badge) used to replace verbose text buttons across screens.
class MelbelIconObjectButton extends StatelessWidget {
  const MelbelIconObjectButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.label,
    this.badgeCount,
    this.tone = MelbelCardTone.neutral,
    this.selected = false,
    this.size = 48,
    super.key,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final String? label;
  final int? badgeCount;
  final MelbelCardTone tone;
  final bool selected;
  final double size;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final effectiveTone = selected ? MelbelCardTone.sage : tone;

    final Color bg;
    final Color iconColor;
    final Color labelColor;
    final Color medallionBg;

    switch (effectiveTone) {
      case MelbelCardTone.sage:
        bg = palette.sageSoft;
        iconColor = palette.accentInk;
        labelColor = palette.onSageSoft;
        medallionBg = palette.sage.withValues(alpha: 0.16);
      case MelbelCardTone.amber:
        bg = palette.amberSoft;
        iconColor = palette.amberInk;
        labelColor = palette.onAmberSoft;
        medallionBg = palette.amber.withValues(alpha: 0.18);
      case MelbelCardTone.softError:
        bg = palette.softErrorSoft;
        iconColor = palette.errorInk;
        labelColor = palette.onSoftErrorSoft;
        medallionBg = palette.softError.withValues(alpha: 0.16);
      case MelbelCardTone.success:
        bg = palette.successSoft;
        iconColor = palette.successInk;
        labelColor = palette.onSuccessSoft;
        medallionBg = palette.success.withValues(alpha: 0.16);
      case MelbelCardTone.muted:
        bg = palette.mutedSurface;
        iconColor = palette.onSurfaceVariant;
        labelColor = palette.onSurface;
        medallionBg = palette.surface;
      case MelbelCardTone.neutral:
        bg = palette.surface;
        iconColor = palette.onSurface;
        labelColor = palette.onSurface;
        medallionBg = palette.mutedSurface;
    }

    final count = badgeCount ?? 0;
    final badgeText = count > 9 ? '9+' : '$count';
    final hasBadge = count > 0;

    void handleTap() {
      HapticFeedback.selectionClick();
      onPressed?.call();
    }

    Widget badgePill() => Container(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
          constraints: const BoxConstraints(minWidth: 18, minHeight: 16),
          decoration: BoxDecoration(
            color: palette.sage,
            borderRadius: BorderRadius.circular(999),
          ),
          alignment: Alignment.center,
          child: Text(
            badgeText,
            style: theme.textTheme.labelSmall?.copyWith(
              fontSize: 10,
              fontWeight: FontWeight.w800,
              color: palette.onSage,
              height: 1.1,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        );

    final highContrast = MediaQuery.highContrastOf(context);
    final side = highContrast
        ? BorderSide(color: palette.controlOutline, width: 1.5)
        : (selected
            ? BorderSide(color: palette.sage, width: 1.8)
            : BorderSide.none);
    final radius = label == null ? 16.0 : 22.0;

    final Widget rawButton;
    if (label == null) {
      rawButton = Material(
        color: bg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radius),
          side: side,
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onPressed == null ? null : handleTap,
          borderRadius: BorderRadius.circular(radius),
          child: ConstrainedBox(
            constraints: BoxConstraints(minWidth: size, minHeight: size),
            child: Stack(
              alignment: Alignment.center,
              children: [
                Icon(
                  icon,
                  size: size >= 52 ? 24 : 21,
                  color: iconColor,
                ),
                if (hasBadge)
                  Positioned(
                    top: 4,
                    right: 4,
                    child: badgePill(),
                  ),
              ],
            ),
          ),
        ),
      );
    } else {
      rawButton = Material(
        color: bg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radius),
          side: side,
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onPressed == null ? null : handleTap,
          borderRadius: BorderRadius.circular(radius),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 56, minHeight: 74),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Stack(
                    clipBehavior: Clip.none,
                    alignment: Alignment.center,
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: medallionBg,
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Icon(icon, size: 21, color: iconColor),
                      ),
                      if (hasBadge)
                        Positioned(
                          top: -4,
                          right: -6,
                          child: badgePill(),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      label!,
                      maxLines: 1,
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: labelColor,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    final child = _MelbelPressScale(
      enabled: onPressed != null,
      pressTranslateY: 2.0,
      child: rawButton,
    );

    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        enabled: onPressed != null,
        selected: selected,
        label: tooltip,
        child: Opacity(
          opacity: onPressed == null ? 0.45 : 1.0,
          child: child,
        ),
      ),
    );
  }
}

/// Three playful hand-drawn radiating ticks (`\ | /`) used near Melbel and
/// section titles for gentle emotional warmth.
class MelbelDoodleRays extends StatelessWidget {
  const MelbelDoodleRays({
    required this.color,
    this.size = 20.0,
    super.key,
  });

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return ExcludeSemantics(
      child: RepaintBoundary(
        child: CustomPaint(
          size: Size.square(size),
          painter: _MelbelDoodleRaysPainter(color),
        ),
      ),
    );
  }
}

class _MelbelDoodleRaysPainter extends CustomPainter {
  const _MelbelDoodleRaysPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(2.0, size.width * 0.12)
      ..strokeCap = StrokeCap.round;

    final w = size.width;
    final h = size.height;
    // Left upward-left tick
    canvas.drawLine(
      Offset(w * 0.16, h * 0.44),
      Offset(w * 0.25, h * 0.84),
      paint,
    );
    // Center vertical-tilted tick
    canvas.drawLine(
      Offset(w * 0.56, h * 0.12),
      Offset(w * 0.48, h * 0.66),
      paint,
    );
    // Right diagonal tick
    canvas.drawLine(
      Offset(w * 0.94, h * 0.52),
      Offset(w * 0.66, h * 0.78),
      paint,
    );
  }

  @override
  bool shouldRepaint(_MelbelDoodleRaysPainter oldDelegate) =>
      oldDelegate.color != color;
}

/// Illustrated plush Hero Banner matching the Light & Dark Home mockups.
class MelbelHeroBanner extends StatelessWidget {
  const MelbelHeroBanner({
    required this.badge,
    required this.title,
    this.message,
    this.senderLabel = 'Melbel',
    this.expression = CatExpression.neutral,
    this.onPetted,
    super.key,
  });

  final String senderLabel;
  final String badge;
  final String title;
  final String? message;
  final CatExpression expression;
  final ValueChanged<String>? onPetted;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final textTheme = Theme.of(context).textTheme;
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final datePillBg = isDark
        ? palette.elevatedSurface
        : palette.surface.withValues(alpha: 0.80);
    final datePillFg = isDark
        ? palette.onSageSoft
        : palette.onSageSoft.withValues(alpha: 0.78);

    final highContrast = MediaQuery.highContrastOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 340;
        final sceneWidth = compact ? 104.0 : 134.0;
        final sceneHeight = compact ? 98.0 : 126.0;
        final mascotWidth = compact ? 82.0 : 104.0;
        final mascotHeight = compact ? 72.0 : 92.0;

        return Container(
          width: double.infinity,
          decoration: BoxDecoration(
            color: palette.heroSurface,
            borderRadius: BorderRadius.circular(28),
            border: highContrast
                ? Border.all(
                    color: palette.controlOutline,
                    width: 1.5,
                  )
                : null,
          ),
          clipBehavior: Clip.antiAlias,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    compact ? 16 : 20,
                    18,
                    6,
                    18,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 8,
                                  height: 8,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: palette.amber,
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  senderLabel,
                                  style: textTheme.titleSmall?.copyWith(
                                    fontSize: 15.5,
                                    fontWeight: FontWeight.w600,
                                    color: palette.onSageSoft,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Container(
                              padding: EdgeInsets.symmetric(
                                horizontal: compact ? 8 : 10,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: datePillBg,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                badge,
                                maxLines: 1,
                                softWrap: false,
                                style: textTheme.labelSmall?.copyWith(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  color: datePillFg,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Semantics(
                        header: true,
                        child: Text(
                          title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.headlineSmall?.copyWith(
                            fontSize: compact ? 20 : 24,
                            fontWeight: FontWeight.w800,
                            height: 1.2,
                            letterSpacing: -0.4,
                            color: palette.onSageSoft,
                          ),
                        ),
                      ),
                      if (message != null && message!.trim().isNotEmpty) ...[
                        const SizedBox(height: 6),
                        AnimatedSwitcher(
                          duration: reducedMotion
                              ? Duration.zero
                              : const Duration(milliseconds: 200),
                          child: Align(
                            key: ValueKey(message),
                            alignment: Alignment.centerLeft,
                            child: Text(
                              message!,
                              style: textTheme.bodyMedium?.copyWith(
                                fontSize: 15,
                                height: 1.4,
                                color:
                                    palette.onSageSoft.withValues(alpha: 0.86),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(
                  0,
                  10,
                  compact ? 8 : 12,
                  8,
                ),
                child: SizedBox(
                  width: sceneWidth,
                  height: sceneHeight,
                  child: Stack(
                    clipBehavior: Clip.none,
                    alignment: Alignment.center,
                    children: [
                      Positioned.fill(
                        child: RepaintBoundary(
                          child: CustomPaint(
                            painter: _MelbelCushionScenePainter(isDark: isDark),
                          ),
                        ),
                      ),
                      Positioned(
                        bottom: compact ? 11 : 14,
                        child: MelbelMascot(
                          expression: expression,
                          width: mascotWidth,
                          height: mascotHeight,
                          interactive: onPetted != null,
                          showBackdrop: false,
                          onPetted: onPetted,
                        ),
                      ),
                      Positioned(
                        top: compact ? 10 : 12,
                        right: compact ? 8 : 10,
                        child: Transform.rotate(
                          angle: 0.35,
                          child: MelbelDoodleRays(
                            size: compact ? 16 : 20,
                            color: isDark ? palette.amber : palette.sage,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _MelbelCushionScenePainter extends CustomPainter {
  const _MelbelCushionScenePainter({required this.isDark});

  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    // 1. Soft moon circle halo behind Melbel
    final moonPaint = Paint()
      ..color = isDark ? const Color(0xFFA797C4) : const Color(0xFFFFF8E2);
    final moonRadius = math.min(w, h) * 0.43;
    final moonCenter = Offset(w * 0.56, h * 0.45);
    canvas.drawCircle(moonCenter, moonRadius, moonPaint);

    // 2. Two tiny sage leaves peeking from the left edge of the pillow
    final leafPaint = Paint()
      ..color = isDark ? const Color(0xFF94A681) : const Color(0xFFAEBA99)
      ..style = PaintingStyle.fill;
    final veinPaint = Paint()
      ..color = isDark ? const Color(0xFF7D8E6B) : const Color(0xFF95A37E)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2
      ..strokeCap = StrokeCap.round;

    void drawLeaf(Offset base, double angle, double len, double halfWidth) {
      canvas.save();
      canvas.translate(base.dx, base.dy);
      canvas.rotate(angle);
      final path = Path()
        ..moveTo(0, 0)
        ..quadraticBezierTo(-halfWidth, -len * 0.45, 0, -len)
        ..quadraticBezierTo(halfWidth, -len * 0.45, 0, 0)
        ..close();
      canvas.drawPath(path, leafPaint);
      canvas.drawLine(Offset(0, -len * 0.1), Offset(0, -len * 0.78), veinPaint);
      canvas.restore();
    }

    drawLeaf(Offset(w * 0.19, h * 0.78), -0.58, h * 0.25, w * 0.055);
    drawLeaf(Offset(w * 0.16, h * 0.80), -1.08, h * 0.20, w * 0.048);

    // 3. Soft shadow underneath pillow
    final shadowRect = RRect.fromRectAndRadius(
      Rect.fromLTRB(w * 0.14, h * 0.85, w * 0.96, h * 0.97),
      const Radius.circular(99),
    );
    canvas.drawRRect(
      shadowRect,
      Paint()
        ..color = (isDark ? Colors.black : const Color(0xFF6B5399))
            .withValues(alpha: isDark ? 0.24 : 0.16),
    );

    // 4. Plush purple pillow cushion
    final pillowRect = RRect.fromRectAndRadius(
      Rect.fromLTRB(w * 0.10, h * 0.71, w * 0.96, h * 0.94),
      Radius.circular(h * 0.14),
    );
    canvas.drawRRect(
      pillowRect,
      Paint()
        ..color = isDark ? const Color(0xFF9B83C6) : const Color(0xFFC2AFE8),
    );

    final topPillowRect = RRect.fromRectAndRadius(
      Rect.fromLTRB(w * 0.12, h * 0.69, w * 0.94, h * 0.88),
      Radius.circular(h * 0.12),
    );
    canvas.drawRRect(
      topPillowRect,
      Paint()
        ..color = isDark ? const Color(0xFFB9A3DE) : const Color(0xFFD6C6F4),
    );
  }

  @override
  bool shouldRepaint(_MelbelCushionScenePainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

/// Handoff v1.0 floating bottom navigation bar (`radius 24`, goldSoft active
/// capsule, center bold highlighted "Thêm việc" primary CTA, `220ms` glide)
/// while preserving all icon/label contracts and >= 48dp hit targets.
class MelbelFloatingNavBar extends StatelessWidget {
  const MelbelFloatingNavBar(
      {required this.selectedIndex, required this.onSelected, super.key});
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  static const _items = [
    (Icons.home_outlined, Icons.home_rounded, 'Hôm nay'),
    (Icons.calendar_month_outlined, Icons.calendar_month_rounded, 'Lịch'),
    (Icons.add_circle_outline_rounded, Icons.add_circle_rounded, 'Thêm việc'),
    (Icons.auto_stories_outlined, Icons.auto_stories_rounded, 'Nhật ký'),
    (Icons.person_outline_rounded, Icons.person_rounded, 'Tài khoản'),
  ];

  Widget _tab(
    BuildContext context,
    int index,
    MelbelPalette palette,
    bool reducedMotion,
  ) {
    final (idleIcon, activeIcon, label) = _items[index];
    final selected = selectedIndex == index;
    final add = index == 2;
    final color = add
        ? palette.onSage
        : selected
            ? palette.onAmberSoft
            : palette.onSurface;
    final tab = Material(
      color: add ? palette.sage : Colors.transparent,
      borderRadius: BorderRadius.circular(18),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => onSelected(index),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 2),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              AnimatedScale(
                scale: selected ? 1.06 : 1,
                duration: reducedMotion
                    ? Duration.zero
                    : const Duration(milliseconds: 180),
                child: Icon(selected ? activeIcon : idleIcon,
                    size: 24, color: color),
              ),
              const SizedBox(height: 3),
              Text(
                label,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      fontSize: 12,
                      color: color,
                      fontWeight:
                          selected || add ? FontWeight.w800 : FontWeight.w600,
                    ),
              ),
            ],
          ),
        ),
      ),
    );
    return Semantics(
      selected: selected,
      button: true,
      child: Tooltip(
        message: label,
        excludeFromSemantics: true,
        child: add
            ? _MelbelPressScale(enabled: true, pressTranslateY: 1.5, child: tab)
            : tab,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final safeIndex = selectedIndex.clamp(0, _items.length - 1);
    final thumbAlignX = -1.0 + (2.0 * safeIndex / (_items.length - 1));
    final showCapsuleThumb = safeIndex != 2;

    return RepaintBoundary(
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: MelbelCalmSurface.canvas(dark),
          border: Border(
            top: BorderSide(color: MelbelCalmSurface.hairline(dark), width: 1),
          ),
        ),
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(6, 5, 6, 7),
            child: Material(
              type: MaterialType.transparency,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(24),
                side: highContrast
                    ? BorderSide(color: palette.controlOutline, width: 1.5)
                    : BorderSide.none,
              ),
              clipBehavior: Clip.antiAlias,
              child: Stack(
                children: [
                  Positioned.fill(
                    child: IgnorePointer(
                      child: AnimatedOpacity(
                        opacity: showCapsuleThumb ? 1.0 : 0.0,
                        duration: reducedMotion
                            ? Duration.zero
                            : const Duration(milliseconds: 180),
                        child: AnimatedAlign(
                          alignment: Alignment(thumbAlignX, 0),
                          duration: reducedMotion
                              ? Duration.zero
                              : const Duration(milliseconds: 220),
                          curve: Curves.easeOutCubic,
                          child: FractionallySizedBox(
                            widthFactor: 1 / _items.length,
                            heightFactor: 1,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: palette.amberSoft,
                                borderRadius: BorderRadius.circular(18),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  // Allow a second line on narrow devices and at large text sizes.
                  IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var i = 0; i < _items.length; i++)
                          Expanded(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(minHeight: 56),
                              child: _tab(context, i, palette, reducedMotion),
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
    );
  }
}

/// Shared 60fps sliding segmented pill control matching Home metrics (radius 16).
class MelbelMorphSegmentedControl<T> extends StatelessWidget {
  const MelbelMorphSegmentedControl({
    required this.options,
    required this.selected,
    required this.onChanged,
    super.key,
  });

  final List<({T value, String label, IconData? icon})> options;
  final T selected;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    if (options.isEmpty) return const SizedBox.shrink();
    final palette = context.melbel;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final activeIndex = math.max(
      0,
      options.indexWhere((opt) => opt.value == selected),
    );
    final trackColor =
        isDark ? const Color(0xFF282038) : const Color(0xFFE6DCF8);
    final thumbColor =
        isDark ? const Color(0xFF473766) : MelbelFinchColors.surface(false);
    final alignX = options.length <= 1
        ? 0.0
        : -1.0 + (2.0 * activeIndex / (options.length - 1));

    return Container(
      height: 44,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: trackColor,
        borderRadius: BorderRadius.circular(16),
        border: highContrast
            ? Border.all(color: palette.controlOutline, width: 1.5)
            : null,
      ),
      child: Stack(
        children: [
          Positioned.fill(
            child: IgnorePointer(
              child: AnimatedAlign(
                alignment: Alignment(alignX, 0),
                duration: reducedMotion
                    ? Duration.zero
                    : const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
                child: FractionallySizedBox(
                  widthFactor: 1 / options.length,
                  heightFactor: 1.0,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: thumbColor,
                      borderRadius: BorderRadius.circular(13),
                      border: highContrast
                          ? Border.all(
                              color: palette.controlOutline, width: 1.5)
                          : null,
                    ),
                  ),
                ),
              ),
            ),
          ),
          Row(
            children: [
              for (var i = 0; i < options.length; i++)
                Expanded(
                  child: Semantics(
                    selected: i == activeIndex,
                    button: true,
                    child: Material(
                      type: MaterialType.transparency,
                      borderRadius: BorderRadius.circular(13),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        borderRadius: BorderRadius.circular(13),
                        onTap: () {
                          HapticFeedback.selectionClick();
                          onChanged(options[i].value);
                        },
                        child: Center(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (options[i].icon != null) ...[
                                  Icon(
                                    options[i].icon,
                                    size: 16,
                                    color: i == activeIndex
                                        ? (isDark
                                            ? Colors.white
                                            : palette.accentInk)
                                        : palette.onSurfaceVariant,
                                  ),
                                  const SizedBox(width: 5),
                                ],
                                Flexible(
                                  child: Text(
                                    options[i].label,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style:
                                        theme.textTheme.labelMedium?.copyWith(
                                      fontSize: 14.5,
                                      fontWeight: i == activeIndex
                                          ? FontWeight.w700
                                          : FontWeight.w600,
                                      color: i == activeIndex
                                          ? (isDark
                                              ? Colors.white
                                              : palette.onSurface)
                                          : palette.onSurfaceVariant,
                                    ),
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
            ],
          ),
        ],
      ),
    );
  }
}

/// Tactile 48dp morphing microphone button shared across voice inputs.
class MelbelMorphMicButton extends StatefulWidget {
  const MelbelMorphMicButton({
    required this.listening,
    required this.onPressed,
    this.starting = false,
    this.size = 48,
    super.key,
  });

  final bool listening;
  final bool starting;
  final VoidCallback? onPressed;
  final double size;

  @override
  State<MelbelMorphMicButton> createState() => _MelbelMorphMicButtonState();
}

class _MelbelMorphMicButtonState extends State<MelbelMorphMicButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _wave = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncWave();
  }

  @override
  void didUpdateWidget(covariant MelbelMorphMicButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.listening != widget.listening ||
        oldWidget.starting != widget.starting) {
      _syncWave();
    }
  }

  void _syncWave() {
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    if ((widget.listening || widget.starting) && !reducedMotion) {
      if (!_wave.isAnimating) {
        _wave.repeat(reverse: true);
      }
    } else {
      if (_wave.isAnimating) _wave.stop();
      _wave.value = 0;
    }
  }

  @override
  void dispose() {
    _wave.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final active = widget.listening || widget.starting;
    final bg = widget.onPressed == null
        ? palette.selectedSurface
        : active
            ? MelbelFinchColors.gold(isDark)
            : MelbelFinchColors.primary(isDark);
    final fg = widget.onPressed == null
        ? palette.onSurfaceVariant
        : active
            ? MelbelFinchColors.onGold(isDark)
            : MelbelFinchColors.onPrimary(isDark);

    final micRadius = BorderRadius.circular(active ? widget.size / 2 : 16);

    return Tooltip(
      message: widget.listening ? 'Dừng nghe' : 'Bắt đầu nói',
      child: Semantics(
        button: true,
        label: widget.listening ? 'Dừng nghe' : 'Bắt đầu nói',
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onPressed,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minWidth: math.max(48.0, widget.size),
              minHeight: math.max(48.0, widget.size),
            ),
            child: Center(
              child: RepaintBoundary(
                child: AnimatedContainer(
                  duration: reducedMotion
                      ? Duration.zero
                      : const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  width: widget.size,
                  height: widget.size,
                  clipBehavior: Clip.antiAlias,
                  decoration: BoxDecoration(
                    color: bg,
                    borderRadius: micRadius,
                    border: highContrast
                        ? Border.all(
                            color: palette.controlOutline, width: 1.5)
                        : null,
                    boxShadow: MelbelFinchColors.specShadow(
                      highContrast: highContrast,
                    ),
                  ),
                  child: Material(
                    type: MaterialType.transparency,
                    borderRadius: micRadius,
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: widget.onPressed,
                      borderRadius: micRadius,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          if (active && !reducedMotion)
                            AnimatedBuilder(
                              animation: _wave,
                              builder: (context, _) {
                                final barA = 6.0 + 7.0 * _wave.value;
                                final barB = 13.0 - 7.0 * _wave.value;
                                return Row(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    Padding(
                                      padding: const EdgeInsets.only(left: 5),
                                      child: Container(
                                        width: 2.5,
                                        height: barA,
                                        decoration: BoxDecoration(
                                          color: fg.withValues(alpha: 0.65),
                                          borderRadius:
                                              BorderRadius.circular(2),
                                        ),
                                      ),
                                    ),
                                    Padding(
                                      padding: const EdgeInsets.only(right: 5),
                                      child: Container(
                                        width: 2.5,
                                        height: barB,
                                        decoration: BoxDecoration(
                                          color: fg.withValues(alpha: 0.65),
                                          borderRadius:
                                              BorderRadius.circular(2),
                                        ),
                                      ),
                                    ),
                                  ],
                                );
                              },
                            ),
                          AnimatedSwitcher(
                            duration: reducedMotion
                                ? Duration.zero
                                : const Duration(milliseconds: 180),
                            child: Icon(
                              widget.listening
                                  ? Icons.stop_rounded
                                  : Icons.mic_rounded,
                              key: ValueKey<bool>(widget.listening),
                              size: 22,
                              color: fg,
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

class MelbelCurvedHillHeader extends StatelessWidget {
  const MelbelCurvedHillHeader({
    required this.skyColors,
    required this.child,
    this.hillColor,
    this.hillHeight = 28.0,
    super.key,
  });

  final List<Color> skyColors;
  final Widget child;
  final Color? hillColor;
  final double hillHeight;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final resolvedHill = hillColor ?? MelbelCalmSurface.canvas(isDark);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: skyColors.isNotEmpty
            ? skyColors.first
            : MelbelCalmSurface.lilacBand(isDark),
      ),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: hillHeight,
            child: IgnorePointer(
              child: CustomPaint(
                painter: _CurvedHillPainter(hillColor: resolvedHill),
              ),
            ),
          ),
          child,
        ],
      ),
    );
  }
}

class _CurvedHillPainter extends CustomPainter {
  const _CurvedHillPainter({required this.hillColor});

  final Color hillColor;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..moveTo(0, size.height)
      ..lineTo(0, size.height * 0.72)
      ..quadraticBezierTo(
        size.width * 0.5,
        -size.height * 0.25,
        size.width,
        size.height * 0.72,
      )
      ..lineTo(size.width, size.height)
      ..close();
    canvas.drawPath(path, Paint()..color = hillColor);
  }

  @override
  bool shouldRepaint(_CurvedHillPainter oldDelegate) =>
      oldDelegate.hillColor != hillColor;
}

/// Plush lavender cloud backdrop with subtle corner paw print and bottom sparkle
/// ticks matching the reference Light and Dark storybooks cleanly.
class MelbelPageBackdrop extends StatelessWidget {
  const MelbelPageBackdrop({
    required this.child,
    this.showTopCloud = true,
    this.showBottomClouds = true,
    this.warmCanvas = true,
    super.key,
  });

  final Widget child;
  final bool showTopCloud;
  final bool showBottomClouds;
  final bool warmCanvas;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: warmCanvas
            ? MelbelCalmSurface.canvas(isDark)
            : MelbelCalmSurface.lilacStage(isDark),
      ),
      child: ClipRect(
        child: Stack(
          fit: StackFit.passthrough,
          children: [
            if (!warmCanvas || showTopCloud || showBottomClouds)
              Positioned.fill(
                child: IgnorePointer(
                  child: RepaintBoundary(
                    child: CustomPaint(
                      painter: _MelbelPageBackdropPainter(
                        isDark: isDark,
                        showTopCloud: showTopCloud,
                        showBottomClouds: showBottomClouds,
                      ),
                    ),
                  ),
                ),
              ),
            child,
          ],
        ),
      ),
    );
  }
}

class _MelbelPageBackdropPainter extends CustomPainter {
  const _MelbelPageBackdropPainter({
    required this.isDark,
    required this.showTopCloud,
    required this.showBottomClouds,
  });

  final bool isDark;
  final bool showTopCloud;
  final bool showBottomClouds;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final cloudPaint = Paint()
      ..color = isDark
          ? const Color(0xFF443659).withValues(alpha: 0.40)
          : Colors.white.withValues(alpha: 0.45);

    if (showTopCloud) {
      // Top-right scalloped pastel cloud
      canvas.drawCircle(Offset(w - 18, 16), 48, cloudPaint);
      canvas.drawCircle(Offset(w - 60, 4), 32, cloudPaint);
      canvas.drawCircle(Offset(w + 4, 52), 34, cloudPaint);

      // Cute subtle paw print tucked inside top-right cloud
      final pawPaint = Paint()
        ..color = isDark
            ? const Color(0xFF9F88D4).withValues(alpha: 0.72)
            : Colors.white.withValues(alpha: 0.88);
      canvas.save();
      canvas.translate(w - 28, 30);
      canvas.rotate(-0.22);
      canvas.drawOval(
        Rect.fromCenter(center: const Offset(0, 3.2), width: 10.5, height: 8.0),
        pawPaint,
      );
      canvas.drawCircle(const Offset(-6.2, -3.0), 2.1, pawPaint);
      canvas.drawCircle(const Offset(-2.1, -5.2), 2.2, pawPaint);
      canvas.drawCircle(const Offset(2.3, -5.1), 2.2, pawPaint);
      canvas.drawCircle(const Offset(6.2, -2.8), 2.0, pawPaint);
      canvas.restore();
    }

    if (showBottomClouds) {
      // Bottom-left soft cloud mound
      canvas.drawCircle(Offset(14, h + 10), 42, cloudPaint);
      canvas.drawCircle(Offset(58, h + 18), 32, cloudPaint);
      canvas.drawCircle(Offset(-10, h - 14), 28, cloudPaint);

      // Bottom-right soft cloud mound
      canvas.drawCircle(Offset(w - 16, h + 8), 46, cloudPaint);
      canvas.drawCircle(Offset(w - 62, h + 16), 34, cloudPaint);
      canvas.drawCircle(Offset(w + 8, h - 14), 30, cloudPaint);

      // Two tiny playful sparkle ticks above bottom-right cloud
      final tickPaint = Paint()
        ..color = isDark ? const Color(0xFFB49EE8) : const Color(0xFF9E85DA)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.1
        ..strokeCap = StrokeCap.round;
      canvas.drawLine(
        Offset(w - 34, h - 58),
        Offset(w - 30, h - 50),
        tickPaint,
      );
      canvas.drawLine(
        Offset(w - 21, h - 55),
        Offset(w - 22, h - 46),
        tickPaint,
      );
    }
  }

  @override
  bool shouldRepaint(_MelbelPageBackdropPainter oldDelegate) =>
      oldDelegate.isDark != isDark ||
      oldDelegate.showTopCloud != showTopCloud ||
      oldDelegate.showBottomClouds != showBottomClouds;
}

/// Crisp 4-point concave diamond sparkle star used across Melbel story scenes.
class MelbelSparkleStar extends StatelessWidget {
  const MelbelSparkleStar({
    required this.color,
    this.size = 16.0,
    super.key,
  });

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return ExcludeSemantics(
      child: RepaintBoundary(
        child: CustomPaint(
          size: Size.square(size),
          painter: _MelbelSparkleStarPainter(color),
        ),
      ),
    );
  }
}

class _MelbelSparkleStarPainter extends CustomPainter {
  const _MelbelSparkleStarPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final cx = w * 0.5;
    final cy = h * 0.5;
    final path = Path()
      ..moveTo(cx, 0)
      ..quadraticBezierTo(cx, cy, w, cy)
      ..quadraticBezierTo(cx, cy, cx, h)
      ..quadraticBezierTo(cx, cy, 0, cy)
      ..quadraticBezierTo(cx, cy, cx, 0)
      ..close();
    canvas.drawPath(path, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_MelbelSparkleStarPainter oldDelegate) =>
      oldDelegate.color != color;
}

/// Mini plush-cushion Melbel avatar with sage leaves, gold sparkle star, and
/// doodle rays (no circular ring), used in chat blocks and onboarding cards.
class MelbelCushionAvatar extends StatelessWidget {
  const MelbelCushionAvatar({
    this.expression = CatExpression.neutral,
    this.width = 80,
    this.height = 72,
    this.customImageAsset,
    this.onPetted,
    super.key,
  });

  final CatExpression expression;
  final double width;
  final double height;
  final String? customImageAsset;
  final ValueChanged<String>? onPetted;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final boxW = width + 18;
    final boxH = height + 16;

    return SizedBox(
      width: boxW,
      height: boxH,
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          Positioned.fill(
            child: IgnorePointer(
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: _MelbelCushionAvatarPainter(isDark: isDark),
                ),
              ),
            ),
          ),
          Positioned(
            left: boxW * 0.08,
            top: 2,
            child: MelbelSparkleStar(
              size: math.max(10, width * 0.16),
              color: isDark ? const Color(0xFFF3CA52) : const Color(0xFFF3C854),
            ),
          ),
          Positioned(
            bottom: customImageAsset != null ? 5 : 7,
            child: customImageAsset != null
                ? () {
                    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 2.0;
                    final imgW = width * 0.94;
                    final cacheSide = (imgW * dpr).round().clamp(96, 384);
                    return Semantics(
                      label: 'Melbel đồng hành',
                      image: true,
                      child: Image.asset(
                        customImageAsset!,
                        width: imgW,
                        height: height * 0.94,
                        cacheWidth: cacheSide,
                        cacheHeight: cacheSide,
                        gaplessPlayback: true,
                        filterQuality: FilterQuality.medium,
                        fit: BoxFit.contain,
                      ),
                    );
                  }()
                : MelbelMascot(
                    expression: expression,
                    width: width * 0.88,
                    height: height * 0.86,
                    interactive: onPetted != null,
                    showBackdrop: false,
                    onPetted: onPetted,
                  ),
          ),
          Positioned(
            right: 2,
            top: 2,
            child: Transform.rotate(
              angle: 0.34,
              child: MelbelDoodleRays(
                size: math.max(13, width * 0.20),
                color:
                    isDark ? const Color(0xFFB49EE8) : const Color(0xFF9E85DA),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MelbelCushionAvatarPainter extends CustomPainter {
  const _MelbelCushionAvatarPainter({required this.isDark});

  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    // 0. Soft moon circle halo behind Melbel (matches Home hero banner so dark
    //    Melbel stands out cleanly in both Light and Dark modes)
    final moonPaint = Paint()
      ..color = isDark ? const Color(0xFFA797C4) : const Color(0xFFFFF8E2);
    final moonRadius = math.min(w, h) * 0.41;
    canvas.drawCircle(Offset(w * 0.52, h * 0.48), moonRadius, moonPaint);

    // 1. Two curved Purple & Gold theme leaves behind Melbel's left shoulder
    final leafPaint = Paint()
      ..color = isDark ? const Color(0xFF8C72C9) : const Color(0xFF9E84DB);
    final veinPaint = Paint()
      ..color = isDark ? const Color(0xFF6B53A3) : const Color(0xFF7D62B8)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.1
      ..strokeCap = StrokeCap.round;

    void drawLeaf(Offset base, double angle, double len, double halfW) {
      canvas.save();
      canvas.translate(base.dx, base.dy);
      canvas.rotate(angle);
      final p = Path()
        ..moveTo(0, 0)
        ..quadraticBezierTo(-halfW, -len * 0.45, 0, -len)
        ..quadraticBezierTo(halfW, -len * 0.45, 0, 0)
        ..close();
      canvas.drawPath(p, leafPaint);
      canvas.drawLine(
          Offset(0, -len * 0.12), Offset(0, -len * 0.78), veinPaint);
      canvas.restore();
    }

    drawLeaf(Offset(w * 0.24, h * 0.74), -0.58, h * 0.42, w * 0.085);
    drawLeaf(Offset(w * 0.21, h * 0.78), -1.08, h * 0.32, w * 0.072);

    // 2. Soft ambient shadow under mini cushion
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTRB(w * 0.12, h * 0.85, w * 0.90, h * 0.98),
        const Radius.circular(99),
      ),
      Paint()
        ..color = (isDark ? Colors.black : const Color(0xFF6B5399))
            .withValues(alpha: isDark ? 0.26 : 0.15),
    );

    // 3. Plush purple pillow cushion
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTRB(w * 0.08, h * 0.73, w * 0.92, h * 0.95),
        Radius.circular(h * 0.16),
      ),
      Paint()
        ..color = isDark ? const Color(0xFF9178C3) : const Color(0xFFC0ACE7),
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTRB(w * 0.11, h * 0.70, w * 0.89, h * 0.88),
        Radius.circular(h * 0.14),
      ),
      Paint()
        ..color = isDark ? const Color(0xFFB39ADF) : const Color(0xFFD6C7F5),
    );
  }

  @override
  bool shouldRepaint(_MelbelCushionAvatarPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

/// Decorative art motif shown inside a [MelbelSectionBanner].
enum MelbelSectionArt { happyMelbel, sprout }

/// Rounded plush lavender section banner with storybook illustrations matching
/// the Help and Calendar setup headers in both Light and Dark modes.
class MelbelSectionBanner extends StatelessWidget {
  const MelbelSectionBanner({
    required this.title,
    required this.art,
    super.key,
  });

  final String title;
  final MelbelSectionArt art;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);

    return Semantics(
      header: true,
      child: Container(
        constraints: const BoxConstraints(minHeight: 58),
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: MelbelCalmSurface.tintedPanel(isDark),
          borderRadius: BorderRadius.circular(20),
          border: highContrast
              ? Border.all(
                  color: palette.controlOutline,
                  width: 1.5,
                )
              : null,
        ),
        child: Stack(
          alignment: Alignment.centerLeft,
          children: [
            Positioned(
              right: 0,
              bottom: 0,
              top: 0,
              width: 128,
              child: IgnorePointer(
                child: RepaintBoundary(
                  child: CustomPaint(
                    painter: _MelbelSectionBannerPainter(
                      art: art,
                      isDark: isDark,
                    ),
                  ),
                ),
              ),
            ),
            if (art == MelbelSectionArt.happyMelbel) ...[
              const Positioned(
                right: 16,
                bottom: -6,
                child: MelbelMascot(
                  expression: CatExpression.happy,
                  width: 64,
                  height: 56,
                  showBackdrop: false,
                ),
              ),
              Positioned(
                right: 16,
                bottom: 2,
                child: IgnorePointer(
                  child: RepaintBoundary(
                    child: CustomPaint(
                      size: const Size(64, 14),
                      painter: _SectionRimPawsPainter(isDark: isDark),
                    ),
                  ),
                ),
              ),
              Positioned(
                right: 6,
                top: 8,
                child: IgnorePointer(
                  child: Transform.rotate(
                    angle: 0.34,
                    child: MelbelDoodleRays(
                      size: 16,
                      color: isDark
                          ? const Color(0xFFB49EE8)
                          : const Color(0xFF534070),
                    ),
                  ),
                ),
              ),
            ],
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 118, 14),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontSize: 17.5,
                        fontWeight: FontWeight.w800,
                        letterSpacing: -0.3,
                        color: palette.onSurface,
                      ),
                    ),
                  ),
                  if (art == MelbelSectionArt.sprout) ...[
                    const SizedBox(width: 5),
                    Transform.translate(
                      offset: const Offset(0, -6),
                      child: Transform.rotate(
                        angle: 0.25,
                        child: MelbelDoodleRays(
                          size: 15,
                          color: isDark
                              ? const Color(0xFFB49EE8)
                              : const Color(0xFF9E85DA),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MelbelSectionBannerPainter extends CustomPainter {
  const _MelbelSectionBannerPainter({
    required this.art,
    required this.isDark,
  });

  final MelbelSectionArt art;
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    if (art == MelbelSectionArt.happyMelbel) {
      // Soft moon halo behind peeking Melbel so dark Melbel never blends into
      // Dark mode banner backgrounds
      final moonPaint = Paint()
        ..color = isDark ? const Color(0xFFA797C4) : const Color(0xFFFFF8E2);
      canvas.drawCircle(Offset(w - 48, h * 0.54), 30, moonPaint);
    }

    final cloudBack = Paint()
      ..color = isDark
          ? const Color(0xFF473766).withValues(alpha: 0.85)
          : const Color(0xFFD5C3F4).withValues(alpha: 0.72);
    final cloudFront = Paint()
      ..color = isDark
          ? const Color(0xFF5A487D).withValues(alpha: 0.85)
          : const Color(0xFFE1D3FA).withValues(alpha: 0.85);

    // Soft layered clouds at bottom-right
    canvas.drawCircle(Offset(w * 0.25, h * 0.96), 24, cloudBack);
    canvas.drawCircle(Offset(w * 0.56, h * 0.86), 30, cloudBack);
    canvas.drawCircle(Offset(w * 0.86, h * 0.78), 32, cloudBack);
    canvas.drawCircle(Offset(w * 0.36, h * 1.05), 24, cloudFront);
    canvas.drawCircle(Offset(w * 0.72, h * 0.98), 26, cloudFront);

    // Gold 4-point sparkle star above-left of the scene
    final starColor =
        isDark ? const Color(0xFFF3CA52) : const Color(0xFFF3C854);
    final starCx = art == MelbelSectionArt.sprout ? w * 0.36 : w * 0.20;
    final starCy = art == MelbelSectionArt.sprout ? h * 0.34 : h * 0.32;
    const starR = 6.5;
    final starPath = Path()
      ..moveTo(starCx, starCy - starR)
      ..quadraticBezierTo(starCx, starCy, starCx + starR, starCy)
      ..quadraticBezierTo(starCx, starCy, starCx, starCy + starR)
      ..quadraticBezierTo(starCx, starCy, starCx - starR, starCy)
      ..quadraticBezierTo(starCx, starCy, starCx, starCy - starR)
      ..close();
    canvas.drawPath(starPath, Paint()..color = starColor);

    final leafPaint = Paint()
      ..color = isDark ? const Color(0xFF8C72C9) : const Color(0xFF9E84DB);
    final leafLight = Paint()
      ..color = isDark ? const Color(0xFFE0B854) : const Color(0xFFF3C854);

    void drawLeaf(
      Offset base,
      double angle,
      double len,
      double halfW,
      Paint paint,
    ) {
      canvas.save();
      canvas.translate(base.dx, base.dy);
      canvas.rotate(angle);
      final p = Path()
        ..moveTo(0, 0)
        ..quadraticBezierTo(-halfW, -len * 0.45, 0, -len)
        ..quadraticBezierTo(halfW, -len * 0.45, 0, 0)
        ..close();
      canvas.drawPath(p, paint);
      canvas.restore();
    }

    if (art == MelbelSectionArt.sprout) {
      drawLeaf(Offset(w * 0.66, h * 0.88), -0.45, 28, 7.5, leafLight);
      drawLeaf(Offset(w * 0.68, h * 0.88), 0.58, 22, 6.2, leafPaint);
    } else {
      drawLeaf(Offset(w * 0.34, h * 0.86), -0.62, 22, 6.0, leafPaint);
    }
  }

  @override
  bool shouldRepaint(_MelbelSectionBannerPainter oldDelegate) =>
      oldDelegate.art != art || oldDelegate.isDark != isDark;
}

class _SectionRimPawsPainter extends CustomPainter {
  const _SectionRimPawsPainter({required this.isDark});

  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final pawFill = Paint()..color = const Color(0xFF2B2732);
    final rimStroke = Paint()
      ..color = isDark ? const Color(0xFF6B598F) : const Color(0xFFD6C7F5)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;

    for (final x in [size.width * 0.24, size.width * 0.76]) {
      final rect = Rect.fromCenter(
        center: Offset(x, size.height * 0.5),
        width: 14,
        height: 10,
      );
      canvas.drawOval(rect, pawFill);
      canvas.drawOval(rect, rimStroke);
    }
  }

  @override
  bool shouldRepaint(_SectionRimPawsPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

/// Circular user avatar framed with cute rounded cat ears perched on top.
class MelbelCatEarAvatar extends StatefulWidget {
  const MelbelCatEarAvatar({
    this.photoUrl,
    this.displayName,
    this.size = 76,
    super.key,
  });

  final String? photoUrl;
  final String? displayName;
  final double size;

  @override
  State<MelbelCatEarAvatar> createState() => _MelbelCatEarAvatarState();
}

class _MelbelCatEarAvatarState extends State<MelbelCatEarAvatar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _hop = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 420),
  );
  bool _pressed = false;
  Offset? _downPos;

  @override
  void dispose() {
    _hop.dispose();
    super.dispose();
  }

  Widget _buildFallback(MelbelPalette palette, bool isDark) {
    final trimmed = widget.displayName?.trim() ?? '';
    final hasCustomName = trimmed.isNotEmpty && trimmed != 'Tài khoản của bạn';
    final initial = hasCustomName ? trimmed[0].toUpperCase() : null;
    final bg = isDark ? palette.selectedSurface : const Color(0xFFFFF8E2);

    return DecoratedBox(
      decoration: BoxDecoration(shape: BoxShape.circle, color: bg),
      child: Center(
        child: initial != null
            ? Text(
                initial,
                style: TextStyle(
                  fontSize: widget.size * 0.38,
                  fontWeight: FontWeight.w800,
                  color: palette.accentInk,
                ),
              )
            : Icon(
                Icons.person_rounded,
                size: widget.size * 0.48,
                color: palette.accentInk,
              ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final borderColor =
        isDark ? const Color(0xFF6B5891) : Colors.white.withValues(alpha: 0.92);
    final earOuter = isDark ? const Color(0xFF4F3E6E) : palette.sage;
    final earInner = isDark ? const Color(0xFF2B223C) : const Color(0xFFFFF4DC);
    final trimmedUrl = widget.photoUrl?.trim();
    final fallback = _buildFallback(palette, isDark);

    return Semantics(
      image: true,
      label: 'Ảnh đại diện tài khoản Google',
      child: Listener(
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
              _hop.forward(from: 0);
            }
          }
        },
        onPointerCancel: (_) {
          _downPos = null;
          if (_pressed) setState(() => _pressed = false);
        },
        child: AnimatedScale(
          scale: _pressed && !reducedMotion ? 0.93 : 1.0,
          duration:
              reducedMotion ? Duration.zero : const Duration(milliseconds: 90),
          curve: Curves.easeOutCubic,
          child: AnimatedBuilder(
            animation: _hop,
            builder: (context, child) {
              final t = _hop.value;
              final bounce = (t == 0 || t == 1 || reducedMotion)
                  ? 0.0
                  : math.sin(t * math.pi) * (1 - t * 0.4);
              final wiggle = (t == 0 || t == 1 || reducedMotion)
                  ? 0.0
                  : 0.08 * math.sin(t * math.pi * 3) * (1 - t);
              return Transform.translate(
                offset: Offset(0, -4.5 * bounce),
                child: Transform.rotate(
                  angle: wiggle,
                  child: child,
                ),
              );
            },
            child: SizedBox(
              width: widget.size + 8,
              height: widget.size + 12,
              child: Stack(
                clipBehavior: Clip.none,
                alignment: Alignment.bottomCenter,
                children: [
                  Positioned.fill(
                    child: IgnorePointer(
                      child: RepaintBoundary(
                        child: CustomPaint(
                          painter: _CatEarAvatarFramePainter(
                            circleDiameter: widget.size,
                            outerColor: earOuter,
                            innerColor: earInner,
                            borderColor: borderColor,
                          ),
                        ),
                      ),
                    ),
                  ),
                  Container(
                    width: widget.size,
                    height: widget.size,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: isDark
                          ? palette.mutedSurface
                          : const Color(0xFFFFF8E2),
                      border: Border.all(color: borderColor, width: 2.5),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: ClipOval(
                      child: trimmedUrl != null && trimmedUrl.isNotEmpty
                          ? Image.network(
                              trimmedUrl,
                              width: widget.size,
                              height: widget.size,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => fallback,
                              loadingBuilder: (_, child, progress) =>
                                  progress == null ? child : fallback,
                            )
                          : fallback,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Curled Melbel PNG frame (`assets/melbel/shared/avatar_frame.png`) enclosing
/// the user's circular avatar cleanly inside the calibrated central opening.
class MelbelAvatarFrame extends StatelessWidget {
  const MelbelAvatarFrame({
    this.photoUrl,
    this.displayName,
    this.size = 116,
    this.onTap,
    this.frameAsset = 'assets/melbel/shared/avatar_frame.png',
    this.photoRect = const Rect.fromLTWH(0.20, 0.275, 0.56, 0.59),
    super.key,
  });

  final String? photoUrl;
  final String? displayName;
  final double size;
  final VoidCallback? onTap;
  final String frameAsset;
  final Rect photoRect;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final avatarFill =
        isDark ? const Color(0xFF8C6DA3) : const Color(0xFFFFF6DF);
    final avatarInk =
        isDark ? const Color(0xFFD9B8F1) : const Color(0xFF8958CE);
    final trimmedName = displayName?.trim() ?? '';
    final hasCustomName =
        trimmedName.isNotEmpty && trimmedName != 'Tài khoản của bạn';
    final initial = hasCustomName ? trimmedName[0].toUpperCase() : null;
    final trimmedUrl = photoUrl?.trim();
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 2.0;
    final cachePx = (size * dpr).round().clamp(120, 384);

    final fallback = ColoredBox(
      color: avatarFill,
      child: Center(
        child: initial != null
            ? Text(
                initial,
                style: TextStyle(
                  fontSize: size * 0.24,
                  fontWeight: FontWeight.w800,
                  color: avatarInk,
                ),
              )
            : Icon(
                Icons.person_rounded,
                size: size * 0.28,
                color: avatarInk,
              ),
      ),
    );

    final photoDiameter = size * math.min(photoRect.width, photoRect.height);
    final photoWidget = ClipOval(
      child: SizedBox.expand(
        child: trimmedUrl != null && trimmedUrl.isNotEmpty
            ? Image.network(
                trimmedUrl,
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => fallback,
                loadingBuilder: (_, child, progress) =>
                    progress == null ? child : fallback,
              )
            : fallback,
      ),
    );

    final innerContent = Stack(
      children: [
        Positioned(
          left: photoRect.left * size,
          top: photoRect.top * size,
          width: photoRect.width * size,
          height: photoRect.height * size,
          child: onTap == null
              ? photoWidget
              : Material(
                  type: MaterialType.transparency,
                  shape: const CircleBorder(),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: () {
                      HapticFeedback.selectionClick();
                      onTap!();
                    },
                    child: SizedBox(
                      width: photoDiameter,
                      height: photoDiameter,
                      child: photoWidget,
                    ),
                  ),
                ),
        ),
        Positioned.fill(
          child: IgnorePointer(
            child: ExcludeSemantics(
              child: Image.asset(
                frameAsset,
                fit: BoxFit.contain,
                filterQuality: FilterQuality.medium,
                gaplessPlayback: true,
                cacheWidth: cachePx,
                cacheHeight: cachePx,
              ),
            ),
          ),
        ),
      ],
    );

    return Semantics(
      image: true,
      button: onTap != null,
      label: 'Ảnh đại diện của bạn',
      child: SizedBox(
        width: size,
        height: size,
        child: innerContent,
      ),
    );
  }
}

class _CatEarAvatarFramePainter extends CustomPainter {
  const _CatEarAvatarFramePainter({
    required this.circleDiameter,
    required this.outerColor,
    required this.innerColor,
    required this.borderColor,
  });

  final double circleDiameter;
  final Color outerColor;
  final Color innerColor;
  final Color borderColor;

  @override
  void paint(Canvas canvas, Size size) {
    final radius = circleDiameter / 2;
    final center = Offset(size.width / 2, size.height - radius);
    final outerFill = Paint()..color = outerColor;
    final innerFill = Paint()..color = innerColor;
    final stroke = Paint()
      ..color = borderColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2
      ..strokeJoin = StrokeJoin.round;

    void drawEar(double dir) {
      final baseInner = center + Offset(dir * radius * 0.28, -radius * 0.88);
      final baseOuter = center + Offset(dir * radius * 0.88, -radius * 0.36);
      final tip = center + Offset(dir * radius * 0.80, -radius * 1.18);

      final path = Path()
        ..moveTo(baseInner.dx, baseInner.dy)
        ..quadraticBezierTo(
          center.dx + dir * radius * 0.56,
          center.dy - radius * 1.24,
          tip.dx,
          tip.dy,
        )
        ..quadraticBezierTo(
          center.dx + dir * radius * 0.96,
          center.dy - radius * 0.96,
          baseOuter.dx,
          baseOuter.dy,
        )
        ..close();

      canvas.drawPath(path, outerFill);
      canvas.drawPath(path, stroke);

      final innerTip = Offset.lerp(center, tip, 0.92)!;
      final innerA = Offset.lerp(baseInner, innerTip, 0.25)!;
      final innerB = Offset.lerp(baseOuter, innerTip, 0.25)!;
      final innerCenter = Offset.lerp(innerA, innerB, 0.5)!;
      final innerPath = Path()
        ..moveTo(innerA.dx, innerA.dy)
        ..quadraticBezierTo(
          innerTip.dx,
          innerTip.dy,
          innerB.dx,
          innerB.dy,
        )
        ..quadraticBezierTo(
          innerCenter.dx,
          innerCenter.dy,
          innerA.dx,
          innerA.dy,
        )
        ..close();
      canvas.drawPath(innerPath, innerFill);
    }

    drawEar(-1);
    drawEar(1);
  }

  @override
  bool shouldRepaint(_CatEarAvatarFramePainter oldDelegate) =>
      oldDelegate.circleDiameter != circleDiameter ||
      oldDelegate.outerColor != outerColor ||
      oldDelegate.innerColor != innerColor ||
      oldDelegate.borderColor != borderColor;
}

/// Rounds [value] upward to the nearest [step]-minute boundary with zeroed
/// seconds/milliseconds. Values already on an exact boundary stay unchanged.
DateTime roundUpToMinuteStep(DateTime value, {int step = 5}) {
  final base = value.isUtc
      ? DateTime.utc(value.year, value.month, value.day, value.hour, value.minute)
      : DateTime(value.year, value.month, value.day, value.hour, value.minute);
  final hasSubMinute =
      value.second > 0 || value.millisecond > 0 || value.microsecond > 0;
  final rem = base.minute % step;
  if (rem == 0 && !hasSubMinute) return base;
  final addMinutes = rem == 0 ? step : (step - rem);
  return base.add(Duration(minutes: addMinutes));
}

/// Unified 24-hour (`HH:mm`) tactile Melbel time picker with steppers, swipe wrap,
/// direct numeric entry, and clear Start vs End role cues.
Future<TimeOfDay?> showMelbelTimePicker({
  required BuildContext context,
  required TimeOfDay initialTime,
  String? helpText,
  String? confirmText,
  TimePickerEntryMode initialEntryMode = TimePickerEntryMode.dial,
  int? minuteStep,
}) {
  final isDark = Theme.of(context).brightness == Brightness.dark;
  final reducedMotion = MediaQuery.disableAnimationsOf(context);
  return showGeneralDialog<TimeOfDay>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Đóng chọn giờ',
    barrierColor: Colors.black.withValues(alpha: isDark ? 0.62 : 0.36),
    transitionDuration:
        reducedMotion ? Duration.zero : const Duration(milliseconds: 200),
    pageBuilder: (dialogContext, _, __) => _MelbelTimePickerDialog(
      initialTime: initialTime,
      helpText: helpText,
      confirmText: confirmText,
      minuteStep: minuteStep,
    ),
    transitionBuilder: (dialogContext, animation, _, child) {
      if (reducedMotion) return child;
      final curved = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeInCubic,
      );
      return FadeTransition(
        opacity: curved,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.94, end: 1.0).animate(curved),
          child: child,
        ),
      );
    },
  );
}

class _MelbelTimePickerDialog extends StatefulWidget {
  const _MelbelTimePickerDialog({
    required this.initialTime,
    this.helpText,
    this.confirmText,
    this.minuteStep,
  });

  final TimeOfDay initialTime;
  final String? helpText;
  final String? confirmText;
  final int? minuteStep;

  @override
  State<_MelbelTimePickerDialog> createState() =>
      _MelbelTimePickerDialogState();
}

class _MelbelTimePickerDialogState extends State<_MelbelTimePickerDialog> {
  static const _quickPresets = <(String label, int hour, int minute)>[
    ('09:00', 9, 0),
    ('14:00', 14, 0),
    ('19:30', 19, 30),
    ('21:00', 21, 0),
  ];

  late final TextEditingController _hourController;
  late final TextEditingController _minuteController;
  final FocusNode _hourFocus = FocusNode();
  final FocusNode _minuteFocus = FocusNode();
  double _hourDragDelta = 0;
  double _minuteDragDelta = 0;

  @override
  void initState() {
    super.initState();
    _hourController = TextEditingController(
      text: widget.initialTime.hour.toString().padLeft(2, '0'),
    );
    _minuteController = TextEditingController(
      text: widget.initialTime.minute.toString().padLeft(2, '0'),
    );
    _hourFocus.addListener(_onHourFocusChange);
    _minuteFocus.addListener(_onMinuteFocusChange);
  }

  void _onHourFocusChange() {
    if (_hourFocus.hasFocus) {
      _hourController.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _hourController.text.length,
      );
    } else {
      final h = _parsedHour;
      if (h != null) {
        _hourController.text = h.toString().padLeft(2, '0');
      }
    }
    if (mounted) setState(() {});
  }

  void _onMinuteFocusChange() {
    if (_minuteFocus.hasFocus) {
      _minuteController.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _minuteController.text.length,
      );
    } else {
      final m = _parsedMinute;
      if (m != null) {
        _minuteController.text = m.toString().padLeft(2, '0');
      }
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _hourFocus.removeListener(_onHourFocusChange);
    _minuteFocus.removeListener(_onMinuteFocusChange);
    _hourFocus.dispose();
    _minuteFocus.dispose();
    _hourController.dispose();
    _minuteController.dispose();
    super.dispose();
  }

  int? get _parsedHour {
    final raw = _hourController.text.trim();
    if (raw.isEmpty) return null;
    final val = int.tryParse(raw);
    if (val == null || val < 0 || val > 23) return null;
    return val;
  }

  int? get _parsedMinute {
    final raw = _minuteController.text.trim();
    if (raw.isEmpty) return null;
    final val = int.tryParse(raw);
    if (val == null || val < 0 || val > 59) return null;
    return val;
  }

  bool get _isMinuteStepValid {
    final step = widget.minuteStep;
    if (step == null || step <= 1) return true;
    final h = _parsedHour;
    final m = _parsedMinute;
    if (h == null || m == null) return false;
    if (m % step == 0) return true;
    return h == widget.initialTime.hour && m == widget.initialTime.minute;
  }

  bool get _isValid =>
      _parsedHour != null && _parsedMinute != null && _isMinuteStepValid;

  void _nudgeHour(int delta) {
    final current = _parsedHour ?? widget.initialTime.hour;
    final next = (current + delta) % 24;
    final wrapped = next < 0 ? next + 24 : next;
    _hourController.text = wrapped.toString().padLeft(2, '0');
    HapticFeedback.selectionClick();
    setState(() {});
  }

  void _nudgeMinute(int delta) {
    final current = _parsedMinute ?? widget.initialTime.minute;
    final step = widget.minuteStep;
    final int wrapped;
    if (step != null && step > 1) {
      if (delta > 0) {
        final next = ((current ~/ step) + 1) * step;
        wrapped = next >= 60 ? 0 : next;
      } else {
        final next =
            current % step == 0 ? current - step : (current ~/ step) * step;
        wrapped = next < 0 ? 60 - step : next;
      }
    } else {
      final next = (current + delta) % 60;
      wrapped = next < 0 ? next + 60 : next;
    }
    _minuteController.text = wrapped.toString().padLeft(2, '0');
    HapticFeedback.selectionClick();
    setState(() {});
  }

  void _applyPreset(int hour, int minute) {
    _hourController.text = hour.toString().padLeft(2, '0');
    _minuteController.text = minute.toString().padLeft(2, '0');
    HapticFeedback.selectionClick();
    setState(() {});
  }

  void _submit() {
    if (!_isValid) return;
    final h = _parsedHour;
    final m = _parsedMinute;
    if (h == null || m == null) return;
    HapticFeedback.selectionClick();
    Navigator.of(context).pop(TimeOfDay(hour: h, minute: m));
  }

  ({IconData icon, Color bg, Color fg}) _roleBadge(MelbelPalette palette) {
    final lower = (widget.helpText ?? '').toLowerCase();
    if (lower.contains('kết thúc')) {
      return (
        icon: Icons.stop_rounded,
        bg: palette.amberSoft,
        fg: palette.amberInk,
      );
    }
    if (lower.contains('bắt đầu')) {
      return (
        icon: Icons.play_arrow_rounded,
        bg: palette.sageSoft,
        fg: palette.accentInk,
      );
    }
    if (lower.contains('hạn')) {
      return (
        icon: Icons.flag_outlined,
        bg: palette.amberSoft,
        fg: palette.amberInk,
      );
    }
    return (
      icon: Icons.schedule_rounded,
      bg: palette.sageSoft,
      fg: palette.accentInk,
    );
  }

  Widget _stepperColumn({
    required String columnLabel,
    required String upTooltip,
    required String downTooltip,
    required TextEditingController controller,
    required FocusNode focusNode,
    required String semanticLabel,
    required MelbelPalette palette,
    required Color accentColor,
    required Color accentInk,
    required Color focusedBg,
    required bool isDark,
    required VoidCallback onIncrement,
    required VoidCallback onDecrement,
    required void Function(double delta) onDragUpdate,
    required VoidCallback onDragReset,
    required ValueChanged<String> onChanged,
    TextInputAction textInputAction = TextInputAction.next,
    VoidCallback? onSubmitted,
  }) {
    final focused = focusNode.hasFocus;
    final highContrast = MediaQuery.highContrastOf(context);
    final digitBg = focused
        ? focusedBg
        : (isDark ? const Color(0xFF332647) : Colors.white);
    final digitColor = focused ? accentInk : MelbelCalmSurface.ink(isDark);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onVerticalDragStart: (_) => onDragReset(),
      onVerticalDragUpdate: (details) => onDragUpdate(details.delta.dy),
      onVerticalDragEnd: (_) => onDragReset(),
      onVerticalDragCancel: onDragReset,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            columnLabel.toUpperCase(),
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  fontSize: 11.5,
                  letterSpacing: 0.6,
                  color: MelbelCalmSurface.mutedInk(isDark),
                  fontWeight: FontWeight.w700,
                ),
          ),
          const SizedBox(height: 2),
          IconButton(
            tooltip: upTooltip,
            constraints: const BoxConstraints(minWidth: 48, minHeight: 34),
            padding: EdgeInsets.zero,
            onPressed: onIncrement,
            icon: Icon(
              Icons.keyboard_arrow_up_rounded,
              size: 24,
              color: MelbelCalmSurface.mutedInk(isDark),
            ),
          ),
          Semantics(
            textField: true,
            label: semanticLabel,
            child: CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.arrowUp): onIncrement,
                const SingleActivator(LogicalKeyboardKey.arrowDown):
                    onDecrement,
              },
              child: AnimatedContainer(
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 140),
                width: 86,
                height: 64,
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  color: digitBg,
                  borderRadius: BorderRadius.circular(16),
                  border: focused
                      ? Border.all(color: accentColor, width: 1.8)
                      : highContrast
                          ? Border.all(color: palette.controlOutline, width: 1.5)
                          : null,
                ),
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    IgnorePointer(
                      child: Container(
                        height: 1,
                        color: MelbelCalmSurface.ink(isDark).withValues(
                          alpha: isDark ? 0.14 : 0.06,
                        ),
                      ),
                    ),
                    TextField(
                      controller: controller,
                      focusNode: focusNode,
                      keyboardType: TextInputType.number,
                      textAlign: TextAlign.center,
                      maxLines: 1,
                      textInputAction: textInputAction,
                      inputFormatters: [
                        FilteringTextInputFormatter.digitsOnly,
                        LengthLimitingTextInputFormatter(2),
                      ],
                      style: TextStyle(
                        fontFamily: 'Be Vietnam Pro',
                        fontSize: 36,
                        height: 1.0,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 1.8,
                        color: digitColor,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                      decoration: const InputDecoration(
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        errorBorder: InputBorder.none,
                        isDense: true,
                        filled: false,
                        contentPadding: EdgeInsets.zero,
                      ),
                      onChanged: onChanged,
                      onSubmitted: (_) => onSubmitted?.call(),
                    ),
                  ],
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: downTooltip,
            constraints: const BoxConstraints(minWidth: 48, minHeight: 34),
            padding: EdgeInsets.zero,
            onPressed: onDecrement,
            icon: Icon(
              Icons.keyboard_arrow_down_rounded,
              size: 24,
              color: MelbelCalmSurface.mutedInk(isDark),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final textTheme = theme.textTheme;
    final isDark = theme.brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final screenPadding = MediaQuery.viewInsetsOf(context);
    final role = _roleBadge(palette);
    final isEndRole =
        (widget.helpText ?? '').toLowerCase().contains('kết thúc');
    final accentColor =
        isEndRole ? palette.amber : MelbelCalmSurface.accent(isDark);
    final accentInk =
        isEndRole ? palette.amberInk : MelbelCalmSurface.accent(isDark);
    final focusedBg = isEndRole
        ? (isDark ? const Color(0xFF4A3B28) : const Color(0xFFFFF6DE))
        : (isDark ? const Color(0xFF453361) : const Color(0xFFECE2FC));
    final bezelBg =
        isDark ? const Color(0xFF21182F) : const Color(0xFFF3E9FF);
    final currentHour = _parsedHour;
    final currentMinute = _parsedMinute;

    return SafeArea(
      child: Center(
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            16,
            16,
            16,
            16 + screenPadding.bottom,
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: SingleChildScrollView(
              child: Material(
                color: MelbelCalmSurface.canvas(isDark),
                elevation: 0,
                shadowColor: Colors.transparent,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(24),
                  side: highContrast
                      ? BorderSide(color: palette.controlOutline, width: 1.5)
                      : BorderSide.none,
                ),
                clipBehavior: Clip.antiAlias,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(
                              color: role.bg,
                              borderRadius: BorderRadius.circular(11),
                            ),
                            alignment: Alignment.center,
                            child: Icon(role.icon, size: 19, color: role.fg),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              widget.helpText ?? 'Giờ bắt đầu',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: textTheme.titleLarge?.copyWith(
                                fontSize: 18.5,
                                fontWeight: FontWeight.w800,
                                letterSpacing: -0.3,
                                color: MelbelCalmSurface.ink(isDark),
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: 'Đóng',
                            constraints: const BoxConstraints(
                              minWidth: 48,
                              minHeight: 48,
                            ),
                            padding: EdgeInsets.zero,
                            onPressed: () => Navigator.of(context).pop(),
                            icon: Icon(
                              Icons.close_rounded,
                              size: 22,
                              color: MelbelCalmSurface.mutedInk(isDark),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
                        decoration: BoxDecoration(
                          color: bezelBg,
                          borderRadius: BorderRadius.circular(20),
                          border: highContrast
                              ? Border.all(
                                  color: palette.controlOutline,
                                  width: 1.5,
                                )
                              : null,
                        ),
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              _stepperColumn(
                                columnLabel: 'Giờ',
                                upTooltip: 'Tăng giờ',
                                downTooltip: 'Giảm giờ',
                                controller: _hourController,
                                focusNode: _hourFocus,
                                semanticLabel: 'Giờ (0 đến 23)',
                                palette: palette,
                                accentColor: accentColor,
                                accentInk: accentInk,
                                focusedBg: focusedBg,
                                isDark: isDark,
                                onIncrement: () => _nudgeHour(1),
                                onDecrement: () => _nudgeHour(-1),
                                onDragReset: () => _hourDragDelta = 0,
                                onDragUpdate: (dy) {
                                  _hourDragDelta += dy;
                                  if (_hourDragDelta <= -16) {
                                    _hourDragDelta = 0;
                                    _nudgeHour(1);
                                  } else if (_hourDragDelta >= 16) {
                                    _hourDragDelta = 0;
                                    _nudgeHour(-1);
                                  }
                                },
                                onChanged: (value) {
                                  setState(() {});
                                  final h = int.tryParse(value);
                                  if (value.length == 2 && h != null && h <= 23) {
                                    _minuteFocus.requestFocus();
                                  }
                                },
                              ),
                              Padding(
                                padding: const EdgeInsets.only(
                                  left: 12,
                                  right: 12,
                                  top: 16,
                                ),
                                child: ExcludeSemantics(
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Container(
                                        width: 6,
                                        height: 6,
                                        decoration: BoxDecoration(
                                          color: accentColor,
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                                      const SizedBox(height: 10),
                                      Container(
                                        width: 6,
                                        height: 6,
                                        decoration: BoxDecoration(
                                          color: accentColor,
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              _stepperColumn(
                                columnLabel: 'Phút',
                                upTooltip: 'Tăng phút',
                                downTooltip: 'Giảm phút',
                                controller: _minuteController,
                                focusNode: _minuteFocus,
                                semanticLabel: 'Phút (0 đến 59)',
                                palette: palette,
                                accentColor: accentColor,
                                accentInk: accentInk,
                                focusedBg: focusedBg,
                                isDark: isDark,
                                textInputAction: TextInputAction.done,
                                onIncrement: () => _nudgeMinute(5),
                                onDecrement: () => _nudgeMinute(-5),
                                onDragReset: () => _minuteDragDelta = 0,
                                onDragUpdate: (dy) {
                                  _minuteDragDelta += dy;
                                  if (_minuteDragDelta <= -16) {
                                    _minuteDragDelta = 0;
                                    _nudgeMinute(5);
                                  } else if (_minuteDragDelta >= 16) {
                                    _minuteDragDelta = 0;
                                    _nudgeMinute(-5);
                                  }
                                },
                                onChanged: (_) => setState(() {}),
                                onSubmitted: () {
                                  if (_isValid) _submit();
                                },
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final preset in _quickPresets)
                            Builder(builder: (context) {
                              final selected = currentHour == preset.$2 &&
                                  currentMinute == preset.$3;
                              return Material(
                                color: selected
                                    ? MelbelCalmSurface.lilacBand(isDark)
                                    : MelbelCalmSurface.warmCard(isDark),
                                shape: StadiumBorder(
                                  side: highContrast
                                      ? BorderSide(
                                          color: palette.controlOutline,
                                          width: 1.2,
                                        )
                                      : BorderSide.none,
                                ),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(
                                  customBorder: const StadiumBorder(),
                                  onTap: () =>
                                      _applyPreset(preset.$2, preset.$3),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 11,
                                      vertical: 7,
                                    ),
                                    child: Text(
                                      preset.$1,
                                      style: textTheme.labelMedium?.copyWith(
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w700,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures(),
                                        ],
                                        color: selected
                                            ? MelbelCalmSurface.accent(isDark)
                                            : MelbelCalmSurface.mutedInk(
                                                isDark,
                                              ),
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            }),
                        ],
                      ),
                      const SizedBox(height: 10),
                      SizedBox(
                        height: 24,
                        child: AnimatedSwitcher(
                          duration: reducedMotion
                              ? Duration.zero
                              : const Duration(milliseconds: 160),
                          child: !_isValid
                              ? Row(
                                  key: const ValueKey('time_err'),
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Icon(
                                      Icons.schedule_outlined,
                                      size: 18,
                                      color: palette.errorInk,
                                    ),
                                    const SizedBox(width: 6),
                                    Flexible(
                                      child: Text(
                                        _parsedHour != null &&
                                                _parsedMinute != null &&
                                                !_isMinuteStepValid
                                            ? 'Chọn phút theo bước ${widget.minuteStep} phút (00, 05, ..., 55)'
                                            : 'Nhập thời gian hợp lệ',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: textTheme.bodySmall?.copyWith(
                                          color: palette.errorInk,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                  ],
                                )
                              : Center(
                                  key: const ValueKey('time_hint'),
                                  child: Text(
                                    'Chạm mũi tên, gõ số hoặc chọn nhanh',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: textTheme.labelSmall?.copyWith(
                                      color: MelbelCalmSurface.mutedInk(isDark),
                                    ),
                                  ),
                                ),
                        ),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          TextButton(
                            style: TextButton.styleFrom(
                              foregroundColor:
                                  MelbelCalmSurface.mutedInk(isDark),
                            ),
                            onPressed: () => Navigator.of(context).pop(),
                            child: const Text('Hủy'),
                          ),
                          const SizedBox(width: 8),
                          _MelbelPressScale(
                            enabled: _isValid,
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(
                                minWidth: 104,
                                minHeight: 48,
                              ),
                              child: ElevatedButton(
                                style: ElevatedButton.styleFrom(
                                  minimumSize: const Size(104, 48),
                                  backgroundColor:
                                      MelbelFinchColors.primary(isDark),
                                  foregroundColor:
                                      MelbelFinchColors.onPrimary(isDark),
                                  disabledBackgroundColor:
                                      palette.selectedSurface,
                                  disabledForegroundColor:
                                      palette.onSurfaceVariant,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(
                                      MelbelMetrics.buttonRadius,
                                    ),
                                  ),
                                  elevation: 0,
                                  shadowColor: Colors.transparent,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 24,
                                    vertical: 12,
                                  ),
                                ),
                                onPressed: _isValid ? _submit : null,
                                child: Text(widget.confirmText ?? 'OK'),
                              ),
                            ),
                          ),
                        ],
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

/// Expands a daily availability [startTime]..[endTime] across
/// [startDay]..[endDay] inclusive (capped at [maxDays]), skipping past slots
/// and clamping each day's end time to [deadline] when applicable.
List<({DateTime start, DateTime end})> expandDailyAvailabilitySlots({
  required DateTime startDay,
  required DateTime endDay,
  required TimeOfDay startTime,
  required TimeOfDay endTime,
  DateTime? now,
  DateTime? deadline,
  int maxDays = 30,
}) {
  final startMin = startTime.hour * 60 + startTime.minute;
  final endMin = endTime.hour * 60 + endTime.minute;
  if (endMin <= startMin) return const [];
  final first = DateUtils.dateOnly(startDay);
  final last = DateUtils.dateOnly(endDay);
  if (last.isBefore(first)) return const [];
  final deadlineLocal = deadline?.toLocal();
  final results = <({DateTime start, DateTime end})>[];
  var cursor = first;
  var count = 0;
  while (!cursor.isAfter(last) && count < maxDays) {
    final fromLocal = DateTime(
      cursor.year,
      cursor.month,
      cursor.day,
      startTime.hour,
      startTime.minute,
    );
    var toLocal = DateTime(
      cursor.year,
      cursor.month,
      cursor.day,
      endTime.hour,
      endTime.minute,
    );
    if (deadlineLocal != null && toLocal.isAfter(deadlineLocal)) {
      if (!deadlineLocal.isAfter(fromLocal)) {
        cursor = cursor.add(const Duration(days: 1));
        count++;
        continue;
      }
      toLocal = deadlineLocal;
    }
    if (toLocal.isAfter(fromLocal) &&
        (now == null || toLocal.isAfter(now))) {
      results.add((start: fromLocal.toUtc(), end: toLocal.toUtc()));
    }
    cursor = cursor.add(const Duration(days: 1));
    count++;
  }
  return results;
}

/// Visual bottom-sheet picker for choosing an availability window with distinct
/// Start -> End times, 1-tap date chips, quick presets, and sensible defaults.
Future<({DateTime start, DateTime end})?> showMelbelAvailabilityRangeSheet({
  required BuildContext context,
  DateTime? deadline,
  DateTime? initialStart,
  DateTime? initialEnd,
  DateTime? preferredDay,
  bool hasExistingSlots = false,
  String title = 'Thêm khung giờ rảnh',
  String confirmLabel = 'Thêm khung giờ',
}) async {
  final slots = await showMelbelAvailabilitySlotsSheet(
    context: context,
    deadline: deadline,
    initialStart: initialStart,
    initialEnd: initialEnd,
    preferredDay: preferredDay,
    hasExistingSlots: hasExistingSlots,
    title: title,
    confirmLabel: confirmLabel,
    allowDailyRepeat: false,
  );
  if (slots == null || slots.isEmpty) return null;
  return slots.first;
}

/// Multi-day capable variant of [showMelbelAvailabilityRangeSheet] supporting
/// an explicit opt-in "Lặp lại hàng ngày" range.
Future<List<({DateTime start, DateTime end})>?> showMelbelAvailabilitySlotsSheet({
  required BuildContext context,
  DateTime? deadline,
  DateTime? initialStart,
  DateTime? initialEnd,
  DateTime? preferredDay,
  bool hasExistingSlots = false,
  String title = 'Thêm khung giờ rảnh',
  String confirmLabel = 'Thêm khung giờ',
  bool allowDailyRepeat = true,
}) {
  var showPresets = !hasExistingSlots;
  var repeatDaily = false;
  DateTime? repeatUntilDay;
  final now = DateTime.now();
  final today = DateUtils.dateOnly(now);
  final tomorrow = today.add(const Duration(days: 1));
  final deadlineLocal = deadline?.toLocal();
  final prefDay =
      preferredDay == null ? null : DateUtils.dateOnly(preferredDay);
  final hasValidPreferredDay = prefDay != null &&
      !prefDay.isBefore(today) &&
      (deadlineLocal == null ||
          !prefDay.isAfter(DateUtils.dateOnly(deadlineLocal)));

  bool fitsDeadline(DateTime end) =>
      deadlineLocal == null || !end.isAfter(deadlineLocal);

  ({TimeOfDay start, TimeOfDay end}) defaultTimesForDay(DateTime day) {
    if (day == today) {
      final candidates = [
        (const TimeOfDay(hour: 19, minute: 30), const TimeOfDay(hour: 21, minute: 30)),
        (const TimeOfDay(hour: 14, minute: 0), const TimeOfDay(hour: 16, minute: 0)),
        (const TimeOfDay(hour: 9, minute: 0), const TimeOfDay(hour: 11, minute: 0)),
      ];
      for (final (s, e) in candidates) {
        final sDt = DateTime(day.year, day.month, day.day, s.hour, s.minute);
        final eDt = DateTime(day.year, day.month, day.day, e.hour, e.minute);
        if (sDt.isAfter(now) && fitsDeadline(eDt)) {
          return (start: s, end: e);
        }
      }
      if (deadlineLocal != null &&
          DateUtils.isSameDay(deadlineLocal, today) &&
          deadlineLocal.isAfter(now)) {
        final dlMin = deadlineLocal.hour * 60 + deadlineLocal.minute;
        final minStart = ((now.hour * 60 + now.minute + 15) ~/ 5) * 5;
        var sMin = math.max(minStart, math.max(0, dlMin - 120));
        if (sMin >= dlMin) sMin = math.max(0, dlMin - 30);
        if (dlMin > sMin) {
          return (
            start: TimeOfDay(hour: (sMin ~/ 60).clamp(0, 23), minute: sMin % 60),
            end: TimeOfDay(hour: (dlMin ~/ 60).clamp(0, 23), minute: dlMin % 60),
          );
        }
      }
      return (
        start: const TimeOfDay(hour: 19, minute: 30),
        end: const TimeOfDay(hour: 21, minute: 30),
      );
    }

    final futureCandidates = [
      (const TimeOfDay(hour: 9, minute: 0), const TimeOfDay(hour: 11, minute: 0)),
      (const TimeOfDay(hour: 14, minute: 0), const TimeOfDay(hour: 16, minute: 0)),
    ];
    for (final (s, e) in futureCandidates) {
      final eDt = DateTime(day.year, day.month, day.day, e.hour, e.minute);
      if (fitsDeadline(eDt)) {
        return (start: s, end: e);
      }
    }
    if (deadlineLocal != null && DateUtils.isSameDay(deadlineLocal, day)) {
      var dlMin = deadlineLocal.hour * 60 + deadlineLocal.minute;
      if (dlMin < 15) dlMin = 15;
      final sMin = math.max(0, dlMin - 120);
      return (
        start: TimeOfDay(hour: (sMin ~/ 60).clamp(0, 23), minute: sMin % 60),
        end: TimeOfDay(hour: (dlMin ~/ 60).clamp(0, 23), minute: dlMin % 60),
      );
    }
    return (
      start: const TimeOfDay(hour: 9, minute: 0),
      end: const TimeOfDay(hour: 11, minute: 0),
    );
  }

  late DateTime selectedDay;
  late TimeOfDay startTime;
  late TimeOfDay endTime;

  // Mốc nghe được chỉ là gợi ý, chưa phải một khoảng rảnh để gửi đi.
  var needsEnd = initialStart != null && initialEnd == null;
  if (initialStart != null && needsEnd) {
    final local = initialStart.toLocal();
    selectedDay = DateUtils.dateOnly(local);
    startTime = TimeOfDay.fromDateTime(local);
    endTime = startTime;
  } else if (initialStart != null &&
      initialEnd != null &&
      initialEnd.isAfter(initialStart)) {
    final sLocal = initialStart.toLocal();
    final eLocal = initialEnd.toLocal();
    selectedDay = DateUtils.dateOnly(sLocal);
    startTime = TimeOfDay.fromDateTime(sLocal);
    endTime = TimeOfDay.fromDateTime(eLocal);
  } else if (hasValidPreferredDay) {
    selectedDay = prefDay;
    final defaults = defaultTimesForDay(selectedDay);
    startTime = defaults.start;
    endTime = defaults.end;
  } else {
    final tonightStart = DateTime(today.year, today.month, today.day, 19, 30);
    final tonightEnd = DateTime(today.year, today.month, today.day, 21, 30);
    final tomorrowEnd =
        DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 11, 0);

    if (tonightStart.isAfter(now) && fitsDeadline(tonightEnd)) {
      selectedDay = today;
      startTime = const TimeOfDay(hour: 19, minute: 30);
      endTime = const TimeOfDay(hour: 21, minute: 30);
    } else if (fitsDeadline(tomorrowEnd)) {
      selectedDay = tomorrow;
      startTime = const TimeOfDay(hour: 9, minute: 0);
      endTime = const TimeOfDay(hour: 11, minute: 0);
    } else if (deadlineLocal != null && deadlineLocal.isAfter(now)) {
      final candidateDay = DateUtils.dateOnly(deadlineLocal);
      var clampedEndMin = deadlineLocal.hour * 60 + deadlineLocal.minute;
      if (clampedEndMin <= 30 && candidateDay.isAfter(today)) {
        selectedDay = tomorrow;
        startTime = const TimeOfDay(hour: 9, minute: 0);
        endTime = const TimeOfDay(hour: 11, minute: 0);
      } else {
        if (clampedEndMin < 15) clampedEndMin = 15;
        final minAllowedStart = candidateDay == today
            ? ((now.hour * 60 + now.minute + 15) ~/ 5) * 5
            : 0;
        var clampedStartMin =
            math.max(minAllowedStart, math.max(0, clampedEndMin - 120));
        if (clampedStartMin >= clampedEndMin) {
          clampedStartMin = math.max(0, clampedEndMin - 30);
        }
        selectedDay = candidateDay;
        startTime = TimeOfDay(
          hour: (clampedStartMin ~/ 60).clamp(0, 23),
          minute: clampedStartMin % 60,
        );
        endTime = TimeOfDay(
          hour: (clampedEndMin ~/ 60).clamp(0, 23),
          minute: clampedEndMin % 60,
        );
      }
    } else {
      selectedDay = tomorrow;
      startTime = const TimeOfDay(hour: 9, minute: 0);
      endTime = const TimeOfDay(hour: 11, minute: 0);
    }
  }

  void selectDay(DateTime day) {
    selectedDay = day;
    if (needsEnd) return;
    final candidateStart = DateTime(
      day.year,
      day.month,
      day.day,
      startTime.hour,
      startTime.minute,
    );
    final candidateEnd = DateTime(
      day.year,
      day.month,
      day.day,
      endTime.hour,
      endTime.minute,
    );
    final currentCheck = DateTime.now();
    if (!candidateEnd.isAfter(candidateStart) ||
        !candidateEnd.isAfter(currentCheck) ||
        !fitsDeadline(candidateEnd)) {
      final defaults = defaultTimesForDay(day);
      startTime = defaults.start;
      endTime = defaults.end;
    }
  }

  int toMin(TimeOfDay t) => t.hour * 60 + t.minute;
  TimeOfDay fromMin(int m) {
    final clamped = m.clamp(0, 23 * 60 + 55);
    return TimeOfDay(hour: clamped ~/ 60, minute: clamped % 60);
  }

  String clock(TimeOfDay t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  String shortDate(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}';

  String formatDateChip(DateTime d) {
    if (d == today) return 'Hôm nay';
    if (d == tomorrow) return 'Ngày mai';
    return shortDate(d);
  }

  DateTime defaultRepeatEndFor(DateTime day) {
    final maxEnd = day.add(const Duration(days: 29));
    if (deadlineLocal != null) {
      final dlDay = DateUtils.dateOnly(deadlineLocal);
      if (!dlDay.isBefore(day)) {
        return dlDay.isAfter(maxEnd) ? maxEnd : dlDay;
      }
    }
    return day.add(const Duration(days: 6));
  }

  DateTime clampRepeatEnd(DateTime day, DateTime? current) {
    final maxEnd = day.add(const Duration(days: 29));
    var candidate =
        (current == null || current.isBefore(day)) ? defaultRepeatEndFor(day) : current;
    if (deadlineLocal != null) {
      final dlDay = DateUtils.dateOnly(deadlineLocal);
      if (!dlDay.isBefore(day) && candidate.isAfter(dlDay)) {
        candidate = dlDay;
      }
    }
    if (candidate.isAfter(maxEnd)) candidate = maxEnd;
    return candidate;
  }

  return showModalBottomSheet<List<({DateTime start, DateTime end})>>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetContext) => StatefulBuilder(
      builder: (context, setSheetState) {
        final palette = context.melbel;
        final textTheme = Theme.of(context).textTheme;
        final isDark = Theme.of(context).brightness == Brightness.dark;
        final highContrast = MediaQuery.highContrastOf(context);
        final fromLocal = DateTime(
          selectedDay.year,
          selectedDay.month,
          selectedDay.day,
          startTime.hour,
          startTime.minute,
        );
        final toLocal = DateTime(
          selectedDay.year,
          selectedDay.month,
          selectedDay.day,
          endTime.hour,
          endTime.minute,
        );
        final currentNow = DateTime.now();
        final effectiveEndDay = repeatDaily
            ? clampRepeatEnd(selectedDay, repeatUntilDay)
            : selectedDay;
        final rawMaxEnd = selectedDay.add(const Duration(days: 29));
        final dlDay =
            deadlineLocal == null ? null : DateUtils.dateOnly(deadlineLocal);
        final maxAllowedEnd = (dlDay != null &&
                !dlDay.isBefore(selectedDay) &&
                dlDay.isBefore(rawMaxEnd))
            ? dlDay
            : rawMaxEnd;
        final expandedSlots = repeatDaily
            ? expandDailyAvailabilitySlots(
                startDay: selectedDay,
                endDay: effectiveEndDay,
                startTime: startTime,
                endTime: endTime,
                now: currentNow,
                deadline: deadlineLocal,
              )
            : const <({DateTime start, DateTime end})>[];

        final invalidReason = needsEnd
            ? 'Chọn giờ kết thúc để thêm khung giờ.'
            : repeatDaily
            ? (!toLocal.isAfter(fromLocal)
                ? 'Giờ kết thúc phải sau giờ bắt đầu.'
                : expandedSlots.isEmpty
                    ? 'Không có ngày hợp lệ trong khoảng đã chọn.'
                    : null)
            : (!toLocal.isAfter(fromLocal)
                ? 'Giờ kết thúc phải sau giờ bắt đầu.'
                : !toLocal.isAfter(currentNow)
                    ? 'Khung giờ này đã qua. Hãy chọn giờ sau hiện tại.'
                    : deadlineLocal != null && toLocal.isAfter(deadlineLocal)
                        ? 'Khung giờ vượt hạn chót (${formatDateChip(DateUtils.dateOnly(deadlineLocal))} ${clock(TimeOfDay.fromDateTime(deadlineLocal))}).'
                        : null);

        final durationMin = toLocal.difference(fromLocal).inMinutes;
        final durationHours = durationMin ~/ 60;
        final durationRem = durationMin % 60;
        final durationText = durationMin <= 0
            ? ''
            : durationRem == 0
                ? 'Thời lượng: $durationHours giờ'
                : durationHours == 0
                    ? 'Thời lượng: $durationRem phút'
                    : 'Thời lượng: $durationHours giờ $durationRem phút';

        final isCustomDay = selectedDay != today &&
            selectedDay != tomorrow &&
            (!hasValidPreferredDay || selectedDay != prefDay);
        final effectiveConfirmLabel = repeatDaily && expandedSlots.length > 1
            ? 'Thêm ${expandedSlots.length} khung giờ'
            : confirmLabel;

        return SafeArea(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              20,
              2,
              20,
              MediaQuery.viewInsetsOf(context).bottom + 14,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                    title,
                    style: textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w800,
                      color: palette.onSurface,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Ngày rảnh',
                    style: textTheme.labelLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: palette.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      if (hasValidPreferredDay &&
                          prefDay != today &&
                          prefDay != tomorrow)
                        ChoiceChip(
                          key: const ValueKey('availability-preferred-day-chip'),
                          label: Text('Ngày đã chọn (${shortDate(prefDay)})'),
                          selected: selectedDay == prefDay,
                          onSelected: (_) =>
                              setSheetState(() => selectDay(prefDay)),
                        ),
                      for (final dayOption in [today, tomorrow])
                        ChoiceChip(
                          label: Text(formatDateChip(dayOption)),
                          selected: selectedDay == dayOption,
                          onSelected: (_) =>
                              setSheetState(() => selectDay(dayOption)),
                        ),
                      ActionChip(
                        avatar:
                            const Icon(Icons.calendar_today_outlined, size: 16),
                        label: Text(
                          isCustomDay
                              ? formatDateChip(selectedDay)
                              : 'Ngày khác',
                        ),
                        onPressed: () async {
                          final pickedDay = await showDatePicker(
                            context: context,
                            helpText: 'Chọn ngày bạn rảnh',
                            firstDate: today,
                            lastDate: DateTime(
                                today.year + 2, today.month, today.day),
                            initialDate: selectedDay.isBefore(today)
                                ? today
                                : selectedDay,
                          );
                          if (pickedDay != null && context.mounted) {
                            setSheetState(
                              () => selectDay(DateUtils.dateOnly(pickedDay)),
                            );
                          }
                        },
                      ),
                    ],
                  ),
                  if (allowDailyRepeat) ...[
                    const SizedBox(height: 6),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: FilterChip(
                        key: const ValueKey('availability-repeat-daily-toggle'),
                        avatar: Icon(
                          Icons.repeat_rounded,
                          size: 16,
                          color: repeatDaily
                              ? palette.accentInk
                              : palette.onSurfaceVariant,
                        ),
                        label: const Text('Lặp lại hàng ngày'),
                        selected: repeatDaily,
                        onSelected: (selected) => setSheetState(() {
                          repeatDaily = selected;
                          if (repeatDaily) {
                            repeatUntilDay = clampRepeatEnd(
                              selectedDay,
                              repeatUntilDay,
                            );
                          }
                        }),
                      ),
                    ),
                    if (repeatDaily) ...[
                      const SizedBox(height: 6),
                      Container(
                        key: const ValueKey('availability-repeat-range-bar'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: MelbelCalmSurface.warmCard(isDark),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: highContrast
                                ? palette.controlOutline
                                : palette.hairline,
                            width: highContrast ? 1.5 : 1,
                          ),
                        ),
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          alignment: WrapAlignment.spaceBetween,
                          children: [
                            Text(
                              'Áp dụng: ${shortDate(selectedDay)} – ${shortDate(effectiveEndDay)} (${expandedSlots.length} ngày)',
                              style: textTheme.bodySmall?.copyWith(
                                fontWeight: FontWeight.w700,
                                color: palette.onSurface,
                              ),
                            ),
                            ActionChip(
                              key: const ValueKey(
                                'availability-repeat-end-date-btn',
                              ),
                              avatar: const Icon(
                                Icons.date_range_outlined,
                                size: 16,
                              ),
                              label: Text(
                                'Đến ngày ${shortDate(effectiveEndDay)}',
                              ),
                              onPressed: () async {
                                final pickedEnd = await showDatePicker(
                                  context: context,
                                  helpText: 'Lặp lại đến ngày',
                                  firstDate: selectedDay,
                                  lastDate: maxAllowedEnd,
                                  initialDate: effectiveEndDay,
                                );
                                if (pickedEnd != null && context.mounted) {
                                  setSheetState(
                                    () => repeatUntilDay =
                                        DateUtils.dateOnly(pickedEnd),
                                  );
                                }
                              },
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                  const SizedBox(height: 8),
                  Container(
                    key: const ValueKey('availability-time-range-frame'),
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: MelbelCalmSurface.warmCard(isDark),
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(
                        color: highContrast
                            ? palette.controlOutline
                            : palette.hairline,
                        width: highContrast ? 1.5 : 1,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Material(
                                color: MelbelCalmSurface.lilacBand(isDark),
                                borderRadius: BorderRadius.circular(16),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(16),
                                  onTap: () async {
                                    final picked = await showMelbelTimePicker(
                                      context: context,
                                      helpText: 'Giờ bắt đầu',
                                      initialTime: startTime,
                                    );
                                    if (picked == null || !context.mounted) {
                                      return;
                                    }
                                    setSheetState(() {
                                      startTime = picked;
                                      if (needsEnd) {
                                        endTime = startTime;
                                      } else if (toMin(startTime) >= toMin(endTime)) {
                                        endTime =
                                            fromMin(toMin(startTime) + 120);
                                      }
                                    });
                                  },
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 14,
                                      vertical: 10,
                                    ),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            Icon(
                                              Icons.play_arrow_rounded,
                                              size: 16,
                                              color: MelbelCalmSurface.accent(
                                                isDark,
                                              ),
                                            ),
                                            const SizedBox(width: 4),
                                            Flexible(
                                              child: Text(
                                                'Giờ bắt đầu',
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: textTheme.labelMedium
                                                    ?.copyWith(
                                                  color:
                                                      MelbelCalmSurface.mutedInk(
                                                    isDark,
                                                  ),
                                                  fontWeight: FontWeight.w700,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(height: 4),
                                        Text(
                                          clock(startTime),
                                          style:
                                              textTheme.headlineSmall?.copyWith(
                                            fontSize: 26,
                                            fontWeight: FontWeight.w800,
                                            color:
                                                MelbelCalmSurface.ink(isDark),
                                            fontFeatures: const [
                                              FontFeature.tabularFigures(),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            Padding(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 8),
                              child: Icon(
                                Icons.arrow_forward_rounded,
                                color: palette.onSurfaceVariant,
                              ),
                            ),
                            Expanded(
                              child: Material(
                                color: MelbelCalmSurface.goldWash(isDark),
                                borderRadius: BorderRadius.circular(16),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(16),
                                  onTap: () async {
                                    final picked = await showMelbelTimePicker(
                                      context: context,
                                      helpText: 'Giờ kết thúc',
                                      initialTime: endTime,
                                    );
                                    if (picked == null || !context.mounted) {
                                      return;
                                    }
                                    setSheetState(() {
                                      endTime = picked;
                                      needsEnd = false;
                                    });
                                  },
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 14,
                                      vertical: 10,
                                    ),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            Icon(
                                              Icons.stop_rounded,
                                              size: 16,
                                              color: palette.amberInk,
                                            ),
                                            const SizedBox(width: 4),
                                            Flexible(
                                              child: Text(
                                                'Giờ kết thúc',
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: textTheme.labelMedium
                                                    ?.copyWith(
                                                  color:
                                                      MelbelCalmSurface.mutedInk(
                                                    isDark,
                                                  ),
                                                  fontWeight: FontWeight.w700,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(height: 4),
                                        Text(
                                          needsEnd ? '––:––' : clock(endTime),
                                          style:
                                              textTheme.headlineSmall?.copyWith(
                                            fontSize: 26,
                                            fontWeight: FontWeight.w800,
                                            color:
                                                MelbelCalmSurface.ink(isDark),
                                            fontFeatures: const [
                                              FontFeature.tabularFigures(),
                                            ],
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
                        const SizedBox(height: 8),
                        Wrap(
                          key: const ValueKey('availability-end-stepper-bar'),
                          spacing: 8,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          alignment: WrapAlignment.spaceBetween,
                          children: [
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.tune_rounded,
                                  size: 15,
                                  color: palette.amberInk,
                                ),
                                const SizedBox(width: 4),
                                Flexible(
                                  child: Text(
                                    'Chỉnh giờ kết thúc',
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: textTheme.labelMedium?.copyWith(
                                      color: palette.onSurfaceVariant,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            Wrap(
                              spacing: 6,
                              runSpacing: 4,
                              children: [
                                ActionChip(
                                  key: const ValueKey(
                                    'availability-step-minus-1h',
                                  ),
                                  label: const Text('-1 giờ'),
                                  onPressed:
                                      toMin(endTime) - toMin(startTime) > 60
                                          ? () => setSheetState(() {
                                                endTime = fromMin(
                                                    toMin(endTime) - 60);
                                              })
                                          : null,
                                ),
                                ActionChip(
                                  key: const ValueKey(
                                    'availability-step-plus-1h',
                                  ),
                                  label: const Text('+1 giờ'),
                                  onPressed: toMin(endTime) < 23 * 60 + 55 &&
                                          (!needsEnd || toMin(endTime) + 60 <= 23 * 60 + 55)
                                      ? () => setSheetState(() {
                                            needsEnd = false;
                                            endTime =
                                                fromMin(toMin(endTime) + 60);
                                          })
                                      : null,
                                ),
                              ],
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          invalidReason ?? durationText,
                          style: textTheme.bodySmall?.copyWith(
                            color: invalidReason != null
                                ? palette.errorInk
                                : palette.accentInk,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                  if (!showPresets)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        style: TextButton.styleFrom(
                          minimumSize: const Size(48, 40),
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                        ),
                        onPressed: () => setSheetState(() => showPresets = true),
                        icon: const Icon(Icons.auto_awesome_outlined, size: 17),
                        label: const Text('Xem giờ gợi ý'),
                      ),
                    )
                  else
                    Container(
                      key: const ValueKey('availability-quick-presets-box'),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: MelbelCalmSurface.warmCard(isDark),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: highContrast
                              ? palette.controlOutline
                              : palette.hairline,
                          width: highContrast ? 1.5 : 1,
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(
                            'Gợi ý nhanh',
                            style: textTheme.labelMedium?.copyWith(
                              fontWeight: FontWeight.w700,
                              color: palette.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Wrap(
                            spacing: 8,
                            runSpacing: 4,
                            children: [
                              for (final preset in const [
                                ('Sáng 09:00–11:00', 9, 0, 11, 0),
                                ('Chiều 14:00–16:00', 14, 0, 16, 0),
                                ('Tối 19:30–21:30', 19, 30, 21, 30),
                              ])
                                ActionChip(
                                  label: Text(preset.$1),
                                  onPressed: () => setSheetState(() {
                                    needsEnd = false;
                                    startTime = TimeOfDay(
                                      hour: preset.$2,
                                      minute: preset.$3,
                                    );
                                    endTime = TimeOfDay(
                                      hour: preset.$4,
                                      minute: preset.$5,
                                    );
                                  }),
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
          const SizedBox(height: 10),
          PrimaryCta(
            label: effectiveConfirmLabel,
            icon: Icons.check_rounded,
            onPressed: invalidReason != null
                ? null
                : () => Navigator.pop(
                      sheetContext,
                      repeatDaily
                          ? expandedSlots
                          : [
                              (
                                start: fromLocal.toUtc(),
                                end: toLocal.toUtc(),
                              ),
                            ],
                    ),
          ),
        ],
      ),
    ),
  );
      },
    ),
  );
}

/// Clean Apple-HIG-inspired field header positioned strictly above rounded
/// input containers so labels never straddle border lines.
class MelbelFieldLabel extends StatelessWidget {
  const MelbelFieldLabel(
    this.text, {
    this.icon,
    super.key,
  });

  final String text;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final style = Theme.of(context).textTheme.labelLarge?.copyWith(
          fontWeight: FontWeight.w700,
          color: palette.onSurface,
        );
    return Padding(
      padding: const EdgeInsets.only(left: 2, bottom: 6),
      child: icon == null
          ? Text(text, style: style)
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 15, color: palette.accentInk),
                const SizedBox(width: 6),
                Flexible(child: Text(text, style: style)),
              ],
            ),
    );
  }
}

/// Circular pastel sticker medallion used on goal rows, empty steps, and
/// session cards.
class MelbelStickerBadge extends StatelessWidget {
  const MelbelStickerBadge({
    required this.icon,
    required this.backgroundColor,
    required this.iconColor,
    this.size = 44.0,
    this.showRing = false,
    super.key,
  });

  final IconData icon;
  final Color backgroundColor;
  final Color iconColor;
  final double size;
  final bool showRing;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: backgroundColor,
        shape: BoxShape.circle,
        border: showRing
            ? Border.all(
                color: Colors.white.withValues(
                  alpha: Theme.of(context).brightness == Brightness.dark
                      ? 0.12
                      : 0.78,
                ),
                width: 2.0,
              )
            : null,
      ),
      alignment: Alignment.center,
      child: Icon(icon, size: size * 0.48, color: iconColor),
    );
  }
}

/// Soft borderless dashed-outline placeholder/action card inspired by Finch's
/// "Start a new area" action surface.
class MelbelDashedCard extends StatelessWidget {
  const MelbelDashedCard({
    required this.label,
    required this.onTap,
    this.icon = Icons.add_rounded,
    this.borderRadius = 22.0,
    super.key,
  });

  final String label;
  final VoidCallback? onTap;
  final IconData icon;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final highContrast = MediaQuery.highContrastOf(context);
    return _MelbelPressScale(
      enabled: onTap != null,
      pressTranslateY: 1.5,
      child: CustomPaint(
        painter: _DashedRRectPainter(
          color: highContrast
              ? palette.controlOutline
              : palette.controlOutline.withValues(alpha: 0.36),
          radius: borderRadius,
        ),
        child: Material(
          color: palette.mutedSurface.withValues(alpha: 0.72),
          borderRadius: BorderRadius.circular(borderRadius),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap == null
                ? null
                : () {
                    HapticFeedback.selectionClick();
                    onTap!();
                  },
            borderRadius: BorderRadius.circular(borderRadius),
            child: ConstrainedBox(
              constraints:
                  const BoxConstraints(minHeight: MelbelMetrics.rowMinHeight),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                child: Row(
                  children: [
                    Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        color: palette.surface,
                        shape: BoxShape.circle,
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        icon,
                        size: 20,
                        color: palette.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        label,
                        style: theme.textTheme.titleSmall?.copyWith(
                          color: palette.onSurfaceVariant,
                          fontWeight: FontWeight.w700,
                        ),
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

class _DashedRRectPainter extends CustomPainter {
  const _DashedRRectPainter({
    required this.color,
    required this.radius,
  });

  final Color color;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round;
    final path = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          Offset.zero & size,
          Radius.circular(radius),
        ),
      );
    const dash = 6.0;
    const gap = 5.0;
    for (final PathMetric metric in path.computeMetrics()) {
      var distance = 0.0;
      while (distance < metric.length) {
        final next = (distance + dash).clamp(0.0, metric.length);
        canvas.drawPath(metric.extractPath(distance, next), paint);
        distance += dash + gap;
      }
    }
  }

  @override
  bool shouldRepaint(_DashedRRectPainter oldDelegate) =>
      color != oldDelegate.color || radius != oldDelegate.radius;
}

/// Full-width wavy soft-lilac hero band matching Google Calendar & Settings handoffs.
class MelbelWaveHeroBand extends StatelessWidget {
  const MelbelWaveHeroBand({
    required this.height,
    required this.child,
    this.showSparkles = false,
    super.key,
  });

  final double height;
  final Widget child;
  final bool showSparkles;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return SizedBox(
      height: height,
      width: double.infinity,
      child: Stack(
        children: [
          Positioned.fill(
            child: IgnorePointer(
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: _MelbelWaveHeroPainter(
                    isDark: isDark,
                    showSparkles: showSparkles,
                  ),
                ),
              ),
            ),
          ),
          Positioned.fill(child: child),
        ],
      ),
    );
  }
}

class _MelbelWaveHeroPainter extends CustomPainter {
  const _MelbelWaveHeroPainter({
    required this.isDark,
    this.showSparkles = false,
  });

  final bool isDark;
  final bool showSparkles;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final bgColor =
        isDark ? const Color(0xFF352847) : const Color(0xFFF3E9FF);
    final foregroundColor =
        isDark ? const Color(0xFF44345C) : const Color(0xFFEADCFB);

    final bgPaint = Paint()..color = bgColor;

    canvas.drawPath(
      Path()
        ..moveTo(0, h * 0.12)
        ..cubicTo(w * 0.24, -h * 0.04, w * 0.32, h * 0.25, w * 0.55, h * 0.08)
        ..cubicTo(w * 0.80, -h * 0.04, w * 0.87, h * 0.11, w, h * 0.06)
        ..lineTo(w, h * 0.91)
        ..cubicTo(w * 0.62, h * 1.05, w * 0.30, h * 0.92, 0, h * 0.93)
        ..close(),
      bgPaint,
    );

    canvas.drawPath(
      Path()
        ..moveTo(0, h * 0.83)
        ..cubicTo(w * 0.26, h * 0.62, w * 0.36, h * 1.15, w * 0.64, h * 0.87)
        ..cubicTo(w * 0.82, h * 0.72, w * 0.92, h * 0.85, w, h * 0.90)
        ..lineTo(w, h * 0.95)
        ..quadraticBezierTo(w * 0.50, h * 1.05, 0, h * 0.94)
        ..close(),
      Paint()..color = foregroundColor,
    );

    if (showSparkles) {
      void drawStar(double x, double y, double r, Color color) {
        canvas.drawPath(
          Path()
            ..moveTo(x, y - r)
            ..quadraticBezierTo(x + r * 0.2, y - r * 0.2, x + r, y)
            ..quadraticBezierTo(x + r * 0.2, y + r * 0.2, x, y + r)
            ..quadraticBezierTo(x - r * 0.2, y + r * 0.2, x - r, y)
            ..quadraticBezierTo(x - r * 0.2, y - r * 0.2, x, y - r)
            ..close(),
          Paint()..color = color,
        );
      }

      void drawLeaf(double x, double y, double r, double angle) {
        canvas.save();
        canvas.translate(x, y);
        canvas.rotate(angle);
        canvas.drawOval(
          Rect.fromCenter(center: Offset.zero, width: r, height: r * 2.0),
          Paint()
            ..color = isDark
                ? const Color(0xFF7D62A8).withValues(alpha: 0.75)
                : const Color(0xFFC9AAE8),
        );
        canvas.drawLine(
          Offset(0, -r * 0.7),
          Offset(0, r),
          Paint()
            ..color = isDark ? const Color(0xFF9E83CE) : const Color(0xFFAB87D2)
            ..strokeWidth = 1.6
            ..strokeCap = StrokeCap.round,
        );
        canvas.restore();
      }

      final goldStar =
          isDark ? const Color(0xFFF3CA52) : const Color(0xFFFFD75C);
      final rayColor =
          isDark ? const Color(0xFFCBA8EF) : const Color(0xFF8754C6);
      drawStar(w * 0.56, h * 0.26, 6.5, goldStar);
      drawStar(w * 0.13, h * 0.80, 4.5, goldStar);
      drawStar(w * 0.89, h * 0.17, 4.2, goldStar);
      drawStar(w * 0.94, h * 0.68, 4.8, goldStar);
      drawLeaf(w * 0.55, h * 0.68, 9.5, -0.55);
      drawLeaf(w * 0.52, h * 0.80, 7.5, -0.95);
      drawLeaf(w * 0.93, h * 0.36, 9.5, 0.52);

      final rayPaint = Paint()
        ..color = rayColor
        ..strokeWidth = 2.6
        ..strokeCap = StrokeCap.round;
      canvas.drawLine(
        Offset(w * 0.69, h * 0.17),
        Offset(w * 0.70, h * 0.08),
        rayPaint,
      );
      canvas.drawLine(
        Offset(w * 0.71, h * 0.20),
        Offset(w * 0.735, h * 0.14),
        rayPaint,
      );
    }
  }

  @override
  bool shouldRepaint(_MelbelWaveHeroPainter oldDelegate) =>
      oldDelegate.isDark != isDark || oldDelegate.showSparkles != showSparkles;
}

/// Butter-gold halo, botanical leaves, stars and ray accents framing an
/// illustration asset (e.g. `calendar_cat.png`) on the Google Calendar hero.
class MelbelCalendarHeroArt extends StatelessWidget {
  const MelbelCalendarHeroArt({
    required this.width,
    required this.height,
    required this.assetPath,
    super.key,
  });

  final double width;
  final double height;
  final String assetPath;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 2.0;
    final cacheW = (width * dpr).round().clamp(160, 720);

    return SizedBox(
      width: width,
      height: height,
      child: Stack(
        alignment: Alignment.bottomCenter,
        children: [
          Positioned.fill(
            child: IgnorePointer(
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: _MelbelLeavesHaloPainter(isDark: isDark),
                ),
              ),
            ),
          ),
          Padding(
            padding: EdgeInsets.fromLTRB(
              width * 0.16,
              0,
              width * 0.12,
              height * 0.07,
            ),
            child: ExcludeSemantics(
              child: Image.asset(
                assetPath,
                fit: BoxFit.contain,
                filterQuality: FilterQuality.medium,
                gaplessPlayback: true,
                cacheWidth: cacheW,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MelbelLeavesHaloPainter extends CustomPainter {
  const _MelbelLeavesHaloPainter({required this.isDark});

  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    final haloColor =
        isDark ? const Color(0xFF4A3B28) : const Color(0xFFFFF0C6);
    canvas.drawCircle(
      Offset(w * 0.56, h * 0.43),
      w * 0.29,
      Paint()..color = haloColor,
    );

    void leaf(double x, double y, double r, double angle) {
      canvas.save();
      canvas.translate(x, y);
      canvas.rotate(angle);
      canvas.drawOval(
        Rect.fromCenter(center: Offset.zero, width: r, height: r * 2),
        Paint()
          ..color = isDark ? const Color(0xFF7D62A8) : const Color(0xFFC9AAE8),
      );
      canvas.drawLine(
        Offset(0, -r * 0.7),
        Offset(0, r),
        Paint()
          ..color = isDark ? const Color(0xFF9E83CE) : const Color(0xFFAB87D2)
          ..strokeWidth = 1.8
          ..strokeCap = StrokeCap.round,
      );
      canvas.restore();
    }

    leaf(w * 0.12, h * 0.67, w * 0.14, -0.65);
    leaf(w * 0.04, h * 0.78, w * 0.11, -0.95);
    leaf(w * 0.88, h * 0.72, w * 0.15, 0.65);

    void star(double x, double y, double r, Color color) {
      canvas.drawPath(
        Path()
          ..moveTo(x, y - r)
          ..quadraticBezierTo(x + r * 0.2, y - r * 0.2, x + r, y)
          ..quadraticBezierTo(x + r * 0.2, y + r * 0.2, x, y + r)
          ..quadraticBezierTo(x - r * 0.2, y + r * 0.2, x - r, y)
          ..quadraticBezierTo(x - r * 0.2, y - r * 0.2, x, y - r)
          ..close(),
        Paint()..color = color,
      );
    }

    star(
      w * 0.22,
      h * 0.15,
      w * 0.055,
      isDark ? const Color(0xFFF3CA52) : const Color(0xFFFFD75C),
    );
    star(
      w * 0.10,
      h * 0.36,
      w * 0.038,
      isDark ? const Color(0xFFCBA8EF) : const Color(0xFF8754C6),
    );

    final rayPaint = Paint()
      ..color = isDark ? const Color(0xFFCBA8EF) : const Color(0xFF8754C6)
      ..strokeWidth = 4
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(
      Offset(w * 0.81, h * 0.22),
      Offset(w * 0.85, h * 0.12),
      rayPaint,
    );
    canvas.drawLine(
      Offset(w * 0.86, h * 0.28),
      Offset(w * 0.93, h * 0.23),
      rayPaint,
    );
  }

  @override
  bool shouldRepaint(_MelbelLeavesHaloPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

/// Soft bottom-right lavender wave backdrop for subpages.
class MelbelBottomWavePainter extends CustomPainter {
  const MelbelBottomWavePainter({
    required this.isDark,
    this.showCornerTicks = false,
  });

  final bool isDark;
  final bool showCornerTicks;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawPath(
      Path()
        ..moveTo(0, size.height)
        ..cubicTo(
          size.width * 0.40,
          size.height - 10,
          size.width * 0.70,
          size.height - 85,
          size.width,
          size.height - 65,
        )
        ..lineTo(size.width, size.height)
        ..close(),
      Paint()
        ..color = isDark ? const Color(0xFF352845) : const Color(0xFFF3E9FF),
    );
    if (showCornerTicks) {
      final tickPaint = Paint()
        ..color = isDark ? const Color(0xFF9F7FE0) : const Color(0xFF9E70DF)
        ..strokeWidth = 2.4
        ..strokeCap = StrokeCap.round;
      final rightX = size.width - 28;
      canvas.drawLine(
        Offset(rightX - 6, size.height - 38),
        Offset(rightX - 10, size.height - 48),
        tickPaint,
      );
      canvas.drawLine(
        Offset(rightX + 2, size.height - 34),
        Offset(rightX + 4, size.height - 45),
        tickPaint,
      );
    }
  }

  @override
  bool shouldRepaint(MelbelBottomWavePainter oldDelegate) =>
      oldDelegate.isDark != isDark ||
      oldDelegate.showCornerTicks != showCornerTicks;
}
