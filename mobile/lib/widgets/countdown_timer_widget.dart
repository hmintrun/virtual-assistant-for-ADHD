import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/theme.dart';

/// GPU-friendly 1-Step UI circular focus timer ring for UF3.
///
/// Renders flat solid fills (no gradients) inside a [RepaintBoundary] using a
/// lightweight [CustomPainter] and tabular numerals so digits never jitter.
class MelbelFocusTimerRing extends StatelessWidget {
  const MelbelFocusTimerRing({
    required this.timeText,
    required this.progress,
    required this.subtitle,
    this.isBreak = false,
    this.isOffline = false,
    this.showWaveBackdrop = false,
    this.size = 224,
    super.key,
  });

  final String timeText;
  final double progress;
  final String subtitle;
  final bool isBreak;
  final bool isOffline;
  final bool showWaveBackdrop;
  final double size;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final ringColor = isBreak ? palette.amber : palette.sage;
    final trackColor = isBreak ? palette.amberSoft : palette.sageSoft;
    final innerSurface =
        isDark ? const Color(0xFF382B47) : const Color(0xFFFFFFFF);
    final pillFill = isBreak
        ? MelbelFinchColors.goldSoft(isDark)
        : (isDark ? const Color(0xFF4B3566) : const Color(0xFFEBDDFB));
    final inkColor =
        isDark ? const Color(0xFFFAF5FF) : const Color(0xFF351844);
    final clamped = progress.clamp(0.0, 1.0).toDouble();

    final ringCore = SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _FocusRingPainter(
          progress: clamped,
          ringColor: ringColor,
          trackColor: trackColor,
          innerSurface: innerSurface,
          strokeWidth: 14,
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
                      fontSize: size >= 250 ? 52 : (size < 192 ? 40 : 46),
                      fontWeight: FontWeight.w800,
                      letterSpacing: -1.0,
                      color: inkColor,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 5,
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
                        color:
                            isBreak ? palette.onAmberSoft : palette.accentInk,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.1,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    return Semantics(
      container: true,
      excludeSemantics: true,
      label: isOffline ? '$subtitle · Ngoại tuyến' : subtitle,
      value: 'Còn lại $timeText',
      child: RepaintBoundary(
        child: showWaveBackdrop
            ? ClipRect(
                child: SizedBox(
                  width: double.infinity,
                  height: size + 24,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Positioned.fill(
                        child: IgnorePointer(
                          child: CustomPaint(
                            painter: _TimerRingWaveBackdropPainter(
                              isDark: isDark,
                              isBreak: isBreak,
                              ringSize: size,
                            ),
                          ),
                        ),
                      ),
                      ringCore,
                    ],
                  ),
                ),
              )
            : Center(child: ringCore),
      ),
    );
  }
}

class _TimerRingWaveBackdropPainter extends CustomPainter {
  const _TimerRingWaveBackdropPainter({
    required this.isDark,
    required this.isBreak,
    required this.ringSize,
  });

  final bool isDark;
  final bool isBreak;
  final double ringSize;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final waveColor = isBreak
        ? (isDark ? const Color(0xFF3E3228) : const Color(0xFFFDF0D4))
        : (isDark ? const Color(0xFF352847) : const Color(0xFFF2E7FE));

    final wave = Path()
      ..moveTo(0, h * 0.42)
      ..cubicTo(w * 0.22, h * 0.20, w * 0.36, h * 0.50, w * 0.56, h * 0.28)
      ..cubicTo(w * 0.78, h * 0.08, w * 0.90, h * 0.18, w, h * 0.14)
      ..lineTo(w, h * 0.80)
      ..cubicTo(w * 0.78, h * 0.96, w * 0.56, h * 0.72, w * 0.32, h * 0.92)
      ..cubicTo(w * 0.16, h * 1.00, w * 0.06, h * 0.84, 0, h * 0.86)
      ..close();
    canvas.drawPath(wave, Paint()..color = waveColor);

    final starColor =
        isDark ? const Color(0xFFF3CA52) : const Color(0xFFFFD15C);
    final tickColor =
        isDark ? const Color(0xFF9F7FE0) : const Color(0xFFA27AE6);
    final halfRing = ringSize * 0.5;
    final cx = w * 0.5;
    final cy = h * 0.5;

    void drawStar(double x, double y, double r) {
      if (x < 8 || x > w - 8) return;
      canvas.drawPath(
        Path()
          ..moveTo(x, y - r)
          ..quadraticBezierTo(x + r * 0.22, y - r * 0.22, x + r, y)
          ..quadraticBezierTo(x + r * 0.22, y + r * 0.22, x, y + r)
          ..quadraticBezierTo(x - r * 0.22, y + r * 0.22, x - r, y)
          ..quadraticBezierTo(x - r * 0.22, y - r * 0.22, x, y - r)
          ..close(),
        Paint()..color = starColor,
      );
    }

    drawStar(cx + halfRing + 18, cy - halfRing * 0.48, 8.5);
    drawStar(cx + halfRing + 28, cy - halfRing * 0.22, 6.0);
    drawStar(cx - halfRing - 24, cy + halfRing * 0.34, 7.5);

    final tickPaint = Paint()
      ..color = tickColor
      ..strokeWidth = 2.4
      ..strokeCap = StrokeCap.round;

    final leftTx = cx - halfRing - 16;
    final leftTy = cy - halfRing * 0.62;
    if (leftTx > 14) {
      canvas.drawLine(
        Offset(leftTx, leftTy),
        Offset(leftTx - 12, leftTy - 10),
        tickPaint,
      );
      canvas.drawLine(
        Offset(leftTx + 8, leftTy - 6),
        Offset(leftTx - 2, leftTy - 17),
        tickPaint,
      );
    }

    final rightTx = cx + halfRing + 8;
    final rightTy = cy + halfRing * 0.72;
    if (rightTx < w - 16) {
      canvas.drawLine(
        Offset(rightTx, rightTy),
        Offset(rightTx + 11, rightTy - 7),
        tickPaint,
      );
      canvas.drawLine(
        Offset(rightTx - 3, rightTy + 8),
        Offset(rightTx + 9, rightTy + 2),
        tickPaint,
      );
    }
  }

  @override
  bool shouldRepaint(_TimerRingWaveBackdropPainter oldDelegate) =>
      oldDelegate.isDark != isDark ||
      oldDelegate.isBreak != isBreak ||
      oldDelegate.ringSize != ringSize;
}

class _FocusRingPainter extends CustomPainter {
  const _FocusRingPainter({
    required this.progress,
    required this.ringColor,
    required this.trackColor,
    required this.innerSurface,
    required this.strokeWidth,
  });

  final double progress;
  final Color ringColor;
  final Color trackColor;
  final Color innerSurface;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = (math.min(size.width, size.height) - strokeWidth) / 2;
    final rect = Rect.fromCircle(center: center, radius: radius);

    final innerRadius = math.max(0.0, radius - strokeWidth / 2);
    if (innerRadius > 0) {
      canvas.drawCircle(center, innerRadius, Paint()..color = innerSurface);
    }

    final trackPaint = Paint()
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    canvas.drawCircle(center, radius, trackPaint);

    if (progress <= 0) return;

    final clamped = progress.clamp(0.0, 1.0).toDouble();
    final arcPaint = Paint()
      ..color = ringColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;

    canvas.drawArc(
      rect,
      -math.pi / 2,
      2 * math.pi * clamped,
      false,
      arcPaint,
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
      Paint()..color = Colors.white.withValues(alpha: 0.92),
    );
  }

  @override
  bool shouldRepaint(_FocusRingPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.ringColor != ringColor ||
      oldDelegate.trackColor != trackColor ||
      oldDelegate.innerSurface != innerSurface ||
      oldDelegate.strokeWidth != strokeWidth;
}
