import 'package:flutter/material.dart';

import '../core/theme.dart';

/// Một thanh ngang biểu diễn một thành phần trong bảng phân rã quỹ giờ
/// (giờ rảnh thô, trừ lịch bận, trừ việc đã chốt, phần vụn, còn lại).
class MelbelBudgetBar extends StatelessWidget {
  const MelbelBudgetBar({
    required this.label,
    required this.minutes,
    required this.maxMinutes,
    required this.color,
    this.prefix = '',
    super.key,
  });

  final String label;
  final int minutes;
  final int maxMinutes;
  final Color color;
  final String prefix;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final safeMax = maxMinutes <= 0 ? 1 : maxMinutes;
    final ratio = (minutes / safeMax).clamp(0.0, 1.0).toDouble();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: textTheme.bodySmall?.copyWith(
                  color: palette.onAmberSoft,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '$prefix${minutes}p',
              style: textTheme.bodySmall?.copyWith(
                color: palette.onAmberSoft,
                fontWeight: FontWeight.w700,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        ClipRRect(
          borderRadius: BorderRadius.circular(999),
          child: SizedBox(
            height: 7,
            child: Stack(
              fit: StackFit.expand,
              children: [
                ColoredBox(
                  color: palette.surface.withValues(alpha: 0.55),
                ),
                FractionallySizedBox(
                  alignment: Alignment.centerLeft,
                  widthFactor: ratio == 0 ? 0.02 : ratio,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: color,
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// Hiển thị dải thác nước phân rã quỹ giờ (khi Backend T2 trả [breakdown])
/// hoặc thanh đối chiếu cần/rảnh hiện có, kèm fallback chữ đầy đủ.
class MelbelBudgetBreakdownView extends StatelessWidget {
  const MelbelBudgetBreakdownView({
    this.breakdown,
    this.summaryLines = const [],
    this.showWholePlanTotal = false,
    this.longestSlotMinutes,
    this.requiredMinutes,
    this.availableMinutes,
    this.deadlineLabel,
    this.earliestFeasibleEndAt,
    this.suggestedExtraFreeMinutesPerDay,
    super.key,
  });

  final Map<String, dynamic>? breakdown;
  final List<String> summaryLines;
  final bool showWholePlanTotal;
  final int? longestSlotMinutes;
  final int? requiredMinutes;
  final int? availableMinutes;
  final String? deadlineLabel;
  final DateTime? earliestFeasibleEndAt;
  final int? suggestedExtraFreeMinutesPerDay;

  static int? _secondsToMinutes(Object? raw, {bool floor = false}) {
    if (raw is! num) return null;
    final seconds = raw.toDouble();
    if (seconds <= 0) return 0;
    return floor ? (seconds / 60).floor() : (seconds / 60).ceil();
  }

  String _formatShortDateTime(DateTime dateTime) {
    final local = dateTime.toLocal();
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    final dd = local.day.toString().padLeft(2, '0');
    final mo = local.month.toString().padLeft(2, '0');
    return '$hh:$mm $dd/$mo';
  }

  List<String> _quantitativeSuggestions() {
    final lines = <String>[];
    final endAt = earliestFeasibleEndAt;
    if (endAt != null) {
      lines.add('Mốc sớm nhất đủ chỗ: ${_formatShortDateTime(endAt)}');
    }
    final extraMin = suggestedExtraFreeMinutesPerDay;
    if (extraMin != null && extraMin > 0) {
      lines.add('Hoặc mở thêm khoảng $extraMin phút rảnh/ngày');
    }
    return lines;
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;

    final rawMin = _secondsToMinutes(breakdown?['raw_free_seconds']);
    final busyMin =
        _secondsToMinutes(breakdown?['calendar_busy_deducted_seconds']);
    final fixedMin =
        _secondsToMinutes(breakdown?['fixed_tasks_deducted_seconds']);
    final fragMin =
        _secondsToMinutes(breakdown?['fragmented_unusable_seconds']);
    final netMin = _secondsToMinutes(
      breakdown?['net_available_seconds'],
      floor: true,
    );

    final hasStructuredBreakdown = longestSlotMinutes != null ||
        rawMin != null ||
        busyMin != null ||
        fixedMin != null ||
        fragMin != null ||
        netMin != null;

    final suggestionLines = _quantitativeSuggestions();

    Widget withSuggestions(Widget content) {
      if (suggestionLines.isEmpty) return content;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          content,
          const SizedBox(height: 8),
          for (final line in suggestionLines)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                '• $line',
                style: textTheme.bodySmall?.copyWith(
                  color: palette.onAmberSoft,
                  fontWeight: FontWeight.w600,
                  height: 1.35,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
        ],
      );
    }

    if (hasStructuredBreakdown) {
      final bars = <({String label, int minutes, Color color, String prefix})>[
        if (rawMin != null)
          (
            label: showWholePlanTotal
                ? 'Giờ rảnh ban đầu (tất cả ngày)'
                : 'Giờ rảnh ban đầu',
            minutes: rawMin,
            color: palette.sage,
            prefix: '',
          ),
        if (busyMin != null && busyMin > 0)
          (
            label: 'Trừ lịch bận',
            minutes: busyMin,
            color: palette.amber,
            prefix: '-',
          ),
        if (fixedMin != null && fixedMin > 0)
          (
            label: 'Trừ việc đã chốt',
            minutes: fixedMin,
            color: palette.softError,
            prefix: '-',
          ),
        if (fragMin != null && fragMin > 0)
          (
            label: 'Khoảng vụn khó dùng',
            minutes: fragMin,
            color: palette.onSurfaceVariant,
            prefix: '-',
          ),
        if (netMin != null && (!showWholePlanTotal || netMin != rawMin))
          (
            label: showWholePlanTotal
                ? 'Tổng giờ rảnh cả kế hoạch'
                : 'Còn dùng được',
            minutes: netMin,
            color: palette.accentInk,
            prefix: '',
          ),
        if (longestSlotMinutes != null)
          (
            label: 'Khung dài nhất theo yêu cầu',
            minutes: longestSlotMinutes!,
            color: palette.accentInk,
            prefix: '',
          ),
      ];
      final maxMinutes = bars.fold<int>(
        requiredMinutes ?? 1,
        (best, item) => item.minutes > best ? item.minutes : best,
      );

      return withSuggestions(
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < bars.length; i++) ...[
              if (i > 0) const SizedBox(height: 8),
              MelbelBudgetBar(
                label: bars[i].label,
                minutes: bars[i].minutes,
                maxMinutes: maxMinutes,
                color: bars[i].color,
                prefix: bars[i].prefix,
              ),
            ],
            if (requiredMinutes != null) ...[
              const SizedBox(height: 8),
              MelbelBudgetBar(
                label: 'Tổng thời gian cần (gồm đệm ADHD)',
                minutes: requiredMinutes!,
                maxMinutes: maxMinutes,
                color: palette.amberInk,
              ),
            ],
            if (summaryLines.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                summaryLines.join('\n'),
                style: textTheme.bodySmall
                    ?.copyWith(color: palette.onAmberSoft, height: 1.35),
              ),
            ],
          ],
        ),
      );
    }

    if ((availableMinutes == null || requiredMinutes == null) &&
        (requiredMinutes != null || summaryLines.isNotEmpty)) {
      return withSuggestions(
        Text(
          [
            if (requiredMinutes != null)
              'Tổng thời gian cần (gồm đệm ADHD): $requiredMinutes phút',
            ...summaryLines,
          ].join('\n'),
          style: textTheme.bodySmall?.copyWith(
            color: palette.onAmberSoft,
            height: 1.35,
            fontWeight: FontWeight.w600,
          ),
        ),
      );
    }

    if (requiredMinutes != null && availableMinutes != null) {
      final maxMinutes = requiredMinutes! > availableMinutes!
          ? requiredMinutes!
          : availableMinutes!;
      final safeMax = maxMinutes <= 0 ? 1 : maxMinutes;
      return withSuggestions(
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            MelbelBudgetBar(
              label: 'Thời gian cần (gồm đệm ADHD)',
              minutes: requiredMinutes!,
              maxMinutes: safeMax,
              color: palette.amberInk,
            ),
            const SizedBox(height: 8),
            MelbelBudgetBar(
              label: deadlineLabel != null
                  ? 'Giờ rảnh trước $deadlineLabel'
                  : 'Giờ rảnh hiện có',
              minutes: availableMinutes!,
              maxMinutes: safeMax,
              color: palette.sage,
            ),
            const SizedBox(height: 8),
            Text(
              'Tổng thời gian cần (gồm đệm ADHD): $requiredMinutes phút\n'
              'Giờ rảnh hiện có${deadlineLabel != null ? ' trước $deadlineLabel' : ' trước hạn'}: $availableMinutes phút',
              style: textTheme.bodySmall?.copyWith(
                color: palette.onAmberSoft,
                height: 1.35,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (summaryLines.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                summaryLines.join('\n'),
                style: textTheme.bodySmall
                    ?.copyWith(color: palette.onAmberSoft, height: 1.35),
              ),
            ],
          ],
        ),
      );
    }

    return withSuggestions(
      Text(
        'Giờ rảnh trước hạn chưa đủ cho toàn bộ các bước.',
        style: textTheme.bodySmall?.copyWith(
          color: palette.onAmberSoft,
          height: 1.35,
        ),
      ),
    );
  }
}
