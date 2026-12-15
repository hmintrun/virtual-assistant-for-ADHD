import 'dart:math' as math;

import 'package:flutter/material.dart';
import '../core/theme.dart';
import '../core/responsive_layout.dart';
import 'melbel_ui.dart';

enum MelbelContextArt { book, calendar, inbox }

/// Context art reuses Melbel and the Purple & Gold palette without embedded text.
class MelbelContextScene extends StatelessWidget {
  const MelbelContextScene({
    required this.art,
    this.pose,
    this.showSyncArrows = false,
    this.width = MelbelMetrics.sceneWidth,
    this.height = MelbelMetrics.sceneHeight,
    this.expression = CatExpression.neutral,
    this.onPetted,
    super.key,
  });

  final MelbelContextArt art;
  final MelbelPose? pose;
  final bool showSyncArrows;
  final double width;
  final double height;
  final CatExpression expression;
  final ValueChanged<String>? onPetted;

  MelbelPose get _resolvedPose =>
      pose ??
      switch (art) {
        MelbelContextArt.book => MelbelPose.perched,
        MelbelContextArt.calendar => MelbelPose.curiousRight,
        MelbelContextArt.inbox => MelbelPose.boxPeek,
      };

  @override
  Widget build(BuildContext context) => SizedBox(
        width: width,
        height: height,
        child: LayoutBuilder(builder: (context, bounds) {
          final w = bounds.maxWidth;
          final h = bounds.maxHeight;
          final dark = Theme.of(context).brightness == Brightness.dark;
          final mascotLeft = switch (art) {
            MelbelContextArt.calendar => w * 0.06,
            MelbelContextArt.book => w * 0.22,
            MelbelContextArt.inbox => w * 0.23,
          };
          final mascotTop = switch (art) {
            MelbelContextArt.book => h * 0.04,
            MelbelContextArt.calendar => h * 0.14,
            MelbelContextArt.inbox => h * 0.06,
          };
          final mascotW =
              art == MelbelContextArt.calendar ? w * 0.48 : w * 0.56;
          final mascotH =
              art == MelbelContextArt.calendar ? h * 0.66 : h * 0.70;
          return Stack(clipBehavior: Clip.none, children: [
            Positioned.fill(
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: _ScenePainter(
                    art,
                    context.melbel,
                    isDark: dark,
                    showSyncArrows: showSyncArrows,
                  ),
                ),
              ),
            ),
            Positioned(
              left: mascotLeft,
              top: mascotTop,
              width: mascotW,
              height: mascotH,
              child: MelbelMascot(
                width: mascotW,
                height: mascotH,
                pose: _resolvedPose,
                expression: expression,
                showBackdrop: false,
                interactive: false,
                onPetted: onPetted,
              ),
            ),
            if (art == MelbelContextArt.inbox)
              Positioned.fill(
                child: IgnorePointer(
                  child: RepaintBoundary(
                    child: CustomPaint(
                      painter: _ScenePainter(
                        art,
                        context.melbel,
                        isDark: dark,
                        foreground: true,
                        showSyncArrows: showSyncArrows,
                      ),
                    ),
                  ),
                ),
              ),
            Positioned(
              top: 0,
              right: 2,
              child: IgnorePointer(
                child: MelbelDoodleRays(
                  size: 12,
                  color: context.melbel.amber,
                ),
              ),
            ),
          ]);
        }),
      );
}

/// Unified 20px-radius composer card shared by TaskEntry and CalendarVoice
/// with a compact 2D Melbel companion accent, unified input bar, morphing
/// mic button, and expandable chips/status footer.
class MelbelVoiceComposerCard extends StatelessWidget {
  const MelbelVoiceComposerCard({
    required this.art,
    required this.pose,
    required this.speechText,
    required this.onPetted,
    required this.inputChild,
    required this.listening,
    required this.onMicPressed,
    this.starting = false,
    this.trailingAction,
    this.footer,
    super.key,
  });

  final MelbelContextArt art;
  final MelbelPose pose;
  final String speechText;
  final ValueChanged<String> onPetted;
  final Widget inputChild;
  final bool listening;
  final bool starting;
  final VoidCallback? onMicPressed;
  final Widget? trailingAction;
  final Widget? footer;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final inputFill =
        isDark ? MelbelFinchColors.wall(true) : palette.mutedSurface;

    return MelbelCard(
      flatSpecShadow: true,
      color: MelbelFinchColors.surface(isDark),
      borderRadius: 20,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              MelbelContextScene(
                art: art,
                pose: pose,
                width: 82,
                height: 64,
                onPetted: onPetted,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: MelbelSpeechBubble(
                  text: speechText,
                  textAlign: TextAlign.start,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(
            constraints: const BoxConstraints(minHeight: 48),
            padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
            decoration: BoxDecoration(
              color: inputFill,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: highContrast
                    ? palette.controlOutline
                    : MelbelFinchColors.line(isDark).withValues(alpha: 0.45),
                width: highContrast ? 1.5 : 1,
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(child: inputChild),
                const SizedBox(width: 6),
                MelbelMorphMicButton(
                  listening: listening,
                  starting: starting,
                  onPressed: onMicPressed,
                  size: 48,
                ),
                if (trailingAction != null) ...[
                  const SizedBox(width: 4),
                  trailingAction!,
                ],
              ],
            ),
          ),
          AnimatedSize(
            duration: reducedMotion
                ? Duration.zero
                : const Duration(milliseconds: 200),
            curve: Curves.easeOutCubic,
            child: footer != null
                ? Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: footer!,
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }
}

class _ScenePainter extends CustomPainter {
  const _ScenePainter(
    this.art,
    this.palette, {
    required this.isDark,
    this.foreground = false,
    this.showSyncArrows = false,
  });

  final MelbelContextArt art;
  final MelbelPalette palette;
  final bool isDark;
  final bool foreground;
  final bool showSyncArrows;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 240, size.height / 150);
    void rounded(Rect rect, double radius, Color color) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, Radius.circular(radius)),
        Paint()..color = color,
      );
    }

    void line(Offset start, Offset end, Color color, double width) {
      canvas.drawLine(
        start,
        end,
        Paint()
          ..color = color
          ..strokeWidth = width
          ..strokeCap = StrokeCap.round,
      );
    }

    if (!foreground) {
      canvas.drawOval(
        const Rect.fromLTWH(16, 118, 208, 22),
        Paint()
          ..color = isDark
              ? const Color(0xFF3E2D58).withValues(alpha: 0.72)
              : const Color(0xFFE3D3FA),
      );
    }
    switch (art) {
      case MelbelContextArt.book:
        final coverColor =
            isDark ? const Color(0xFF7B57C9) : const Color(0xFF7B4BDF);
        final spineColor =
            isDark ? const Color(0xFF593C99) : const Color(0xFF5D34B8);
        final pageColor =
            isDark ? const Color(0xFFF3EBFF) : const Color(0xFFFFFCF6);
        // Thick purple hardcover book beneath Melbel
        rounded(const Rect.fromLTWH(44, 102, 160, 29), 11, coverColor);
        rounded(const Rect.fromLTWH(54, 105, 144, 19), 7, pageColor);
        for (var i = 0; i < 3; i++) {
          line(
            Offset(72, 110 + i * 5),
            Offset(186, 110 + i * 5),
            isDark ? const Color(0xFFD0C0EB) : const Color(0xFFE4D8F8),
            1.1,
          );
        }
        rounded(const Rect.fromLTWH(38, 123, 170, 9), 4.5, spineColor);
        line(
          const Offset(66, 105),
          const Offset(66, 125),
          isDark ? const Color(0xFFA78AE8) : const Color(0xFFC5ACEF),
          4.5,
        );
        // Tiny golden bookmark ribbon peeking right
        final ribbon = Path()
          ..moveTo(164, 124)
          ..lineTo(176, 124)
          ..lineTo(176, 138)
          ..lineTo(170, 133)
          ..lineTo(164, 138)
          ..close();
        canvas.drawPath(ribbon, Paint()..color = palette.amber);
      case MelbelContextArt.calendar:
        final frameBack = palette.amber;
        final cardBody = isDark ? const Color(0xFF3B2C52) : Colors.white;
        final headerBar = palette.amber;
        final cellBg =
            isDark ? const Color(0xFF534072) : const Color(0xFFE9DBFC);
        final cellAccent = palette.sage;
        rounded(const Rect.fromLTWH(131, 59, 91, 74), 10, frameBack);
        rounded(const Rect.fromLTWH(126, 55, 89, 76), 10, cardBody);
        rounded(const Rect.fromLTWH(126, 55, 89, 18), 9, headerBar);
        for (var i = 0; i < 3; i++) {
          rounded(
            Rect.fromLTWH(139 + i * 26, 47, 6, 17),
            3,
            isDark ? const Color(0xFFF2C864) : const Color(0xFFE09F18),
          );
          for (var j = 0; j < 3; j++) {
            rounded(
              Rect.fromLTWH(137 + i * 24, 81 + j * 14, 15, 9),
              3,
              i == 1 && j == 1 ? cellAccent : cellBg,
            );
          }
        }
        if (showSyncArrows) {
          final arcPaint = Paint()
            ..color = palette.amber
            ..style = PaintingStyle.stroke
            ..strokeWidth = 3.8
            ..strokeCap = StrokeCap.round;
          const arcRect = Rect.fromLTWH(148, 12, 42, 28);
          canvas.drawArc(
              arcRect, -math.pi * 0.92, math.pi * 0.72, false, arcPaint);
          canvas.drawArc(
              arcRect, math.pi * 0.08, math.pi * 0.72, false, arcPaint);
          // Crisp arrowheads
          final topHead = Path()
            ..moveTo(186, 14)
            ..lineTo(194, 21)
            ..lineTo(183, 24)
            ..close();
          final botHead = Path()
            ..moveTo(152, 38)
            ..lineTo(144, 31)
            ..lineTo(155, 28)
            ..close();
          canvas.drawPath(topHead, Paint()..color = palette.amber);
          canvas.drawPath(botHead, Paint()..color = palette.amber);
        }
      case MelbelContextArt.inbox:
        if (foreground) {
          final body = Path()
            ..moveTo(61, 97)
            ..lineTo(118, 108)
            ..lineTo(118, 139)
            ..lineTo(61, 125)
            ..close();
          canvas.drawPath(body, Paint()..color = palette.sage);
          final right = Path()
            ..moveTo(118, 108)
            ..lineTo(188, 95)
            ..lineTo(188, 125)
            ..lineTo(118, 139)
            ..close();
          canvas.drawPath(
            right,
            Paint()..color = palette.sage.withValues(alpha: 0.78),
          );
          final flap = Path()
            ..moveTo(61, 97)
            ..lineTo(118, 108)
            ..lineTo(99, 121)
            ..lineTo(38, 106)
            ..close();
          canvas.drawPath(flap, Paint()..color = palette.selectedSurface);
          final other = Path()
            ..moveTo(118, 108)
            ..lineTo(188, 95)
            ..lineTo(213, 105)
            ..lineTo(142, 121)
            ..close();
          canvas.drawPath(other, Paint()..color = palette.sageSoft);
        } else {
          rounded(const Rect.fromLTWH(58, 92, 132, 23), 4, palette.sageSoft);
        }
    }
    if (!foreground) {
      line(const Offset(202, 26), const Offset(206, 17), palette.amber, 3);
      line(const Offset(211, 31), const Offset(220, 27), palette.amber, 3);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_ScenePainter oldDelegate) =>
      art != oldDelegate.art ||
      isDark != oldDelegate.isDark ||
      foreground != oldDelegate.foreground ||
      showSyncArrows != oldDelegate.showSyncArrows ||
      palette != oldDelegate.palette;
}
