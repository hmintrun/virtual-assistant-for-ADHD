import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/theme.dart';

/// Nút "Giữ 2 giây để kết thúc" của màn tập trung (1-Step UI, issue #65).
///
/// Chạm nhầm không kết thúc phiên; phải giữ đủ [holdDuration] (có thanh tiến
/// trình chạy) mới gọi [onConfirmed]. Thay hộp thoại "Bạn có chắc?" mà
/// `AGENTS.md` §4 cấm. Chạm nhanh chỉ hiện lời nhắc cách dùng.
class HoldToEndButton extends StatefulWidget {
  const HoldToEndButton({
    super.key,
    required this.onConfirmed,
    this.holdDuration = const Duration(seconds: 2),
    this.label = 'Giữ 2 giây để kết thúc',
  });

  final VoidCallback onConfirmed;
  final Duration holdDuration;
  final String label;

  @override
  State<HoldToEndButton> createState() => _HoldToEndButtonState();
}

class _HoldToEndButtonState extends State<HoldToEndButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _progress =
      AnimationController(vsync: this, duration: widget.holdDuration)
        ..addStatusListener(_onStatus);
  bool _showHint = false;
  bool _fired = false;

  void _onStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed || _fired) return;
    _fired = true;
    HapticFeedback.heavyImpact();
    widget.onConfirmed();
  }

  void _start() {
    if (_fired) return;
    HapticFeedback.selectionClick();
    setState(() => _showHint = false);
    _progress.forward();
  }

  void _release() {
    if (_fired) return;
    // Thả sớm → chưa kết thúc; nhắc giữ lâu hơn nếu chỉ chạm nhanh.
    if (_progress.value < 1) {
      final tappedBriefly = _progress.value < 0.25;
      _progress.animateBack(0, duration: const Duration(milliseconds: 180));
      if (tappedBriefly) setState(() => _showHint = true);
    }
  }

  @override
  void dispose() {
    _progress.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    final highContrast = MediaQuery.highContrastOf(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AnimatedSize(
          duration: const Duration(milliseconds: 160),
          child: _showHint
              ? Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text(
                    'Giữ nút khoảng 2 giây nếu muốn kết thúc. Phiên vẫn đang chạy.',
                    key: const ValueKey('focus-hold-hint'),
                    textAlign: TextAlign.center,
                    style: text.bodySmall?.copyWith(
                      color: palette.onSurfaceVariant,
                    ),
                  ),
                )
              : const SizedBox.shrink(),
        ),
        Semantics(
          button: true,
          label: 'Kết thúc phiên sớm, giữ 2 giây',
          onLongPress: widget.onConfirmed,
          excludeSemantics: true,
          // Listener (sự kiện chạm thô) thay GestureDetector: bộ nhận "nhấn
          // giữ" của GestureDetector hủy "chạm" sau ~0,5s → thanh bị tụt giữa chừng.
          child: Listener(
            key: const ValueKey('focus-hold-to-end'),
            behavior: HitTestBehavior.opaque,
            onPointerDown: (_) => _start(),
            onPointerUp: (_) => _release(),
            onPointerCancel: (_) => _release(),
            child: AnimatedBuilder(
              animation: _progress,
              builder: (context, _) => ClipRRect(
                borderRadius: BorderRadius.circular(22),
                child: Container(
                  constraints: const BoxConstraints(minHeight: 52),
                  decoration: BoxDecoration(
                    color: palette.surface,
                    borderRadius: BorderRadius.circular(22),
                    border: Border.all(
                      color: highContrast
                          ? palette.controlOutline
                          : palette.amber.withValues(alpha: 0.45),
                      width: highContrast ? 1.5 : 1,
                    ),
                  ),
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Positioned.fill(
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: FractionallySizedBox(
                            widthFactor: _progress.value,
                            heightFactor: 1,
                            child: ColoredBox(color: palette.amberSoft),
                          ),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 12),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(Icons.stop_circle_outlined,
                                size: 22, color: palette.amberInk),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                widget.label,
                                overflow: TextOverflow.ellipsis,
                                style: text.labelLarge?.copyWith(
                                  color: palette.amberInk,
                                  fontWeight: FontWeight.w700,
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
      ],
    );
  }
}
