import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/theme.dart';

/// GPU-friendly 1-Step UI circular focus timer ring for UF3.
///
/// Renders inside a [RepaintBoundary] using a lightweight [CustomPainter] and
/// tabular numerals so digits never jitter horizontally at 60 FPS.
class MelbelFocusTimerRing extends StatelessWidget {
  const MelbelFocusTimerRing({
    required this.timeText,
    required this.progress,
    required this.subtitle,
    this.isBreak = false,
    this.isOffline = false,
    this.size = 224,
    super.key,
  });

  final String timeText;
  final double progress;
  final String subtitle;
  final bool isBreak;
  final bool isOffline;
  final double size;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final ringColor = isBreak ? palette.amber : palette.sage;
    final trackColor = isBreak ? palette.amberSoft : palette.sageSoft;
    final highlightColor = Color.lerp(
      ringColor,
      Colors.white,
      isDark ? 0.22 : 0.34,
    )!;
    final surfaceFill = palette.surface.withValues(alpha: isDark ? 0.56 : 0.88);
    final pillFill = isBreak
        ? MelbelFinchColors.goldSoft(isDark)
        : (isDark ? const Color(0xFF4B3566) : const Color(0xFFE4D2FC));
    final clamped = progress.clamp(0.0, 1.0).toDouble();

    return Semantics(
      container: true,
      excludeSemantics: true,
      label: isOffline ? '$subtitle · Ngoại tuyến' : subtitle,
      value: 'Còn lại $timeText',
      child: Center(
        child: RepaintBoundary(
          child: SizedBox(
            width: size,
            height: size,
            child: CustomPaint(
              painter: _FocusRingPainter(
                progress: clamped,
                ringColor: ringColor,
                highlightColor: highlightColor,
                trackColor: trackColor,
                surfaceFill: surfaceFill,
                strokeWidth: 13,
              ),
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          timeText,
                          maxLines: 1,
                          style: theme.textTheme.displayMedium?.copyWith(
                            fontSize: size >= 250
                                ? 60
                                : (size < 192 ? 40 : 44),
                            fontWeight: FontWeight.w800,
                            letterSpacing: -1.0,
                            color: palette.onSurface,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 11,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: pillFill,
                          borderRadius: BorderRadius.circular(999),
                          border: MediaQuery.highContrastOf(context)
                              ? Border.all(
                                  color: palette.controlOutline,
                                  width: 1.5,
                                )
                              : null,
                        ),
                        child: Text(
                          isOffline ? '$subtitle · Ngoại tuyến' : subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: isBreak
                                ? palette.onAmberSoft
                                : palette.accentInk,
                            fontWeight: FontWeight.w700,
                            letterSpacing: 0.2,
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
    );
  }
}

class _FocusRingPainter extends CustomPainter {
  const _FocusRingPainter({
    required this.progress,
    required this.ringColor,
    required this.highlightColor,
    required this.trackColor,
    required this.surfaceFill,
    required this.strokeWidth,
  });

  final double progress;
  final Color ringColor;
  final Color highlightColor;
  final Color trackColor;
  final Color surfaceFill;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = (math.min(size.width, size.height) - strokeWidth) / 2;
    final rect = Rect.fromCircle(center: center, radius: radius);

    final innerRadius = math.max(0.0, radius - strokeWidth / 2);
    if (innerRadius > 0) {
      final innerRect = Rect.fromCircle(center: center, radius: innerRadius);
      final fillPaint = Paint()
        ..shader = RadialGradient(
          colors: [surfaceFill, Colors.transparent],
        ).createShader(innerRect);
      canvas.drawCircle(center, innerRadius, fillPaint);
    }

    final trackPaint = Paint()
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    canvas.drawCircle(center, radius, trackPaint);

    if (progress <= 0) return;

    final clamped = progress.clamp(0.0, 1.0).toDouble();
    final sweepPaint = Paint()
      ..shader = SweepGradient(
        startAngle: 0,
        endAngle: 2 * math.pi,
        colors: [
          Color.lerp(ringColor, trackColor, 0.25) ?? ringColor,
          ringColor,
          highlightColor,
        ],
        transform: const GradientRotation(-math.pi / 2),
      ).createShader(rect)
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;

    canvas.drawArc(
      rect,
      -math.pi / 2,
      2 * math.pi * clamped,
      false,
      sweepPaint,
    );

    final headAngle = -math.pi / 2 + 2 * math.pi * clamped;
    final tip = Offset(
      center.dx + radius * math.cos(headAngle),
      center.dy + radius * math.sin(headAngle),
    );
    canvas.drawCircle(
      tip,
      strokeWidth * 0.72,
      Paint()..color = ringColor.withValues(alpha: 0.28),
    );
    canvas.drawCircle(
      tip,
      strokeWidth * 0.44,
      Paint()..color = ringColor,
    );
    canvas.drawCircle(
      tip,
      strokeWidth * 0.2,
      Paint()..color = Colors.white.withValues(alpha: 0.9),
    );
  }

  @override
  bool shouldRepaint(_FocusRingPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.ringColor != ringColor ||
      oldDelegate.highlightColor != highlightColor ||
      oldDelegate.trackColor != trackColor ||
      oldDelegate.surfaceFill != surfaceFill ||
      oldDelegate.strokeWidth != strokeWidth;
}
