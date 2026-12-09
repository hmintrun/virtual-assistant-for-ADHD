import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/theme.dart';
import '../core/responsive_layout.dart';
import '../models/focus_session_model.dart';
import '../models/task_model.dart';
import '../providers/focus_provider.dart';
import 'countdown_timer_widget.dart';
import 'melbel_ui.dart';

class FocusSessionSummaryCard extends StatelessWidget {
  const FocusSessionSummaryCard({
    required this.session,
    this.compact = false,
    this.showMicroTask = true,
    super.key,
  });

  final FocusSessionInfo session;
  final bool compact;
  final bool showMicroTask;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final (stickerBg, stickerFg) =
        MelbelFinchColors.stickerPair(0, isDark: isDark);
    final rawGoal = session.sessionGoal?.trim() ?? '';
    final normalizedGoal = rawGoal.toLowerCase();
    final normalizedStep = session.stepTitle.trim().toLowerCase();
    final showGoal = normalizedGoal.isNotEmpty &&
        normalizedGoal != normalizedStep &&
        normalizedGoal != 'hoàn thành trọn vẹn bước: $normalizedStep';

    return MelbelCard(
      borderRadius: MelbelMetrics.cardRadius,
      padding: EdgeInsets.zero,
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              width: 4.5,
              color: palette.sage,
            ),
            Expanded(
              child: Padding(
                padding: EdgeInsets.all(
                  compact
                      ? MelbelMetrics.compactPadding
                      : MelbelMetrics.cardPadding,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        MelbelStickerBadge(
                          icon: Icons.auto_awesome_rounded,
                          backgroundColor: stickerBg,
                          iconColor: stickerFg,
                          size: compact ? 36 : 40,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Semantics(
                            header: true,
                            child: Text(
                              session.stepTitle,
                              style:
                                  (compact ? text.titleMedium : text.titleLarge)
                                      ?.copyWith(
                                color: palette.onSurface,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (session.taskTitle != session.stepTitle &&
                        session.taskTitle != 'Phiên tập trung') ...[
                      const SizedBox(height: 5),
                      Text(
                        session.taskTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: text.bodyMedium?.copyWith(
                          color: palette.onSurfaceVariant,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                    if (showGoal) ...[
                      const SizedBox(height: 4),
                      Text(
                        rawGoal,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: text.bodySmall?.copyWith(
                          color: palette.onSurfaceVariant,
                        ),
                      ),
                    ],
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        _CompactMetaChip(
                          icon: Icons.schedule_rounded,
                          label:
                              '${formatFocusClock(session.scheduledStart)} · ${focusMinutes(session.workSeconds)}p',
                        ),
                        if (session.deadline case final deadline?)
                          _CompactMetaChip(
                            icon: Icons.flag_outlined,
                            label: 'Hạn ${formatFocusDateTime(deadline)}',
                          ),
                      ],
                    ),
                    if (compact &&
                        (session.expectedOutput?.trim().isNotEmpty ?? false) &&
                        session.expectedOutput!.trim() !=
                            session.sessionGoal?.trim() &&
                        session.expectedOutput!.trim() !=
                            session.stepTitle.trim()) ...[
                      const SizedBox(height: 8),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: palette.mutedSurface,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 1),
                              child: Icon(
                                Icons.flag_outlined,
                                size: 15,
                                color: palette.accentInk,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                '${session.expectedOutput}',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: text.bodySmall?.copyWith(
                                  color: palette.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    if (!compact &&
                        showMicroTask &&
                        session.microTaskText.trim().isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: palette.sageSoft,
                          borderRadius: BorderRadius.circular(16),
                          border: MediaQuery.highContrastOf(context)
                              ? Border.all(
                                  color: palette.controlOutline,
                                  width: 1.5,
                                )
                              : null,
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Container(
                              width: 26,
                              height: 26,
                              decoration: BoxDecoration(
                                color: palette.surface,
                                shape: BoxShape.circle,
                              ),
                              alignment: Alignment.center,
                              child: Icon(
                                Icons.spa_outlined,
                                size: 15,
                                color: palette.accentInk,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'Khởi động 2 phút · ${session.microTaskText.trim()}',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: text.bodySmall?.copyWith(
                                  color: palette.onSageSoft,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CompactMetaChip extends StatelessWidget {
  const _CompactMetaChip({
    required this.icon,
    required this.label,
  });

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final highContrast = MediaQuery.highContrastOf(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: palette.mutedSurface,
        borderRadius: BorderRadius.circular(999),
        border: highContrast
            ? Border.all(color: palette.controlOutline, width: 1.5)
            : null,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: palette.accentInk),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: palette.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
            ),
          ),
        ],
      ),
    );
  }
}

class FocusTimerProgressCard extends StatelessWidget {
  const FocusTimerProgressCard({
    required this.segment,
    required this.index,
    required this.count,
    required this.remaining,
    required this.progress,
    this.isOffline = false,
    this.ringSize = 180,
    super.key,
  });

  final SessionSegmentModel? segment;
  final int index;
  final int count;
  final int remaining;
  final double progress;
  final bool isOffline;
  final double ringSize;

  @override
  Widget build(BuildContext context) {
    final isRest = segment?.kind == 'rest';
    final palette = context.melbel;
    final theme = Theme.of(context);
    final subtitle = isRest ? 'Đang nghỉ' : 'Đang tập trung';
    final endAnchor = remaining > 0
        ? formatFocusClock(DateTime.now().add(Duration(seconds: remaining)))
        : null;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (count > 1) ...[
            Text(
              'Chặng ${index + 1}/$count',
              textAlign: TextAlign.center,
              style: theme.textTheme.labelLarge
                  ?.copyWith(color: palette.onSurfaceVariant),
            ),
            const SizedBox(height: 6),
          ],
          MelbelFocusTimerRing(
            timeText: formatFocusTimer(remaining),
            progress: 1 - progress.clamp(0.0, 1.0).toDouble(),
            subtitle: subtitle,
            isBreak: isRest,
            isOffline: isOffline,
            size: ringSize.clamp(180.0, MediaQuery.sizeOf(context).width - 64),
          ),
          if (endAnchor != null) ...[
            const SizedBox(height: 8),
            Center(
              child: MelbelStatusPill(
                label: isRest
                    ? 'Quay lại lúc $endAnchor'
                    : 'Hết giờ lúc $endAnchor',
                icon: Icons.schedule_rounded,
                tone: MelbelCardTone.neutral,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// UF4 Push-to-Talk raw audio button with calm haptic & scale feedback.
class FocusHoldToRecord extends StatefulWidget {
  const FocusHoldToRecord({
    required this.isRecording,
    required this.onStart,
    required this.onStop,
    required this.onCancel,
    this.label = 'Cất suy nghĩ',
    this.minimal = false,
    super.key,
  });

  final bool isRecording;
  final Future<void> Function() onStart;
  final Future<void> Function() onStop;
  final Future<void> Function() onCancel;
  final String label;
  final bool minimal;

  @override
  State<FocusHoldToRecord> createState() => _FocusHoldToRecordState();
}

class _FocusHoldToRecordState extends State<FocusHoldToRecord> {
  bool _showFocus = false;
  bool _activating = false;
  Future<void>? _holdStart;

  void _startHold(LongPressStartDetails _) {
    if (_holdStart != null || _activating) return;
    unawaited(HapticFeedback.mediumImpact());
    _holdStart = widget.onStart();
  }

  Future<void> _finishHold({bool cancel = false}) async {
    final start = _holdStart;
    if (start == null) return;
    final finish = cancel ? widget.onCancel : widget.onStop;
    try {
      await start;
      if (!cancel) unawaited(HapticFeedback.lightImpact());
      await finish();
    } finally {
      _holdStart = null;
    }
  }

  Future<void> _activate() async {
    if (_activating || _holdStart != null) return;
    _activating = true;
    try {
      if (widget.isRecording) {
        await widget.onStop();
      } else {
        await widget.onStart();
      }
    } finally {
      _activating = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final isRecording = widget.isRecording;
    final label = widget.label;
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    final reducedMotion = MediaQuery.disableAnimationsOf(context);

    return Center(
      child: FocusableActionDetector(
        onShowFocusHighlight: (focused) => setState(() => _showFocus = focused),
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        },
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) {
            unawaited(_activate());
            return null;
          }),
        },
        child: Semantics(
          label: isRecording ? 'Lưu ghi âm' : label,
          hint: isRecording
              ? 'Kết thúc ghi âm và lưu vào hộp nháp'
              : 'Kích hoạt để bắt đầu ghi âm',
          button: true,
          excludeSemantics: true,
          onTap: _activate,
          child: GestureDetector(
            onLongPressStart: _startHold,
            onLongPressEnd: (_) => _finishHold(),
            onLongPressCancel: () => _finishHold(cancel: true),
            child: widget.minimal
                ? Tooltip(
                    message:
                        isRecording ? 'Thả tay để lưu' : 'Nhấn giữ để cất suy nghĩ',
                    child: RepaintBoundary(
                      child: AnimatedScale(
                        scale: isRecording && !reducedMotion ? 1.06 : 1.0,
                        duration: reducedMotion
                            ? Duration.zero
                            : const Duration(milliseconds: 140),
                        curve: Curves.easeOutCubic,
                        child: AnimatedContainer(
                          duration: reducedMotion
                              ? Duration.zero
                              : const Duration(milliseconds: 160),
                          width: 56,
                          height: 56,
                          decoration: BoxDecoration(
                            color: isRecording
                                ? palette.amber
                                : palette.surface,
                            shape: BoxShape.circle,
                            border: (_showFocus ||
                                    isRecording ||
                                    MediaQuery.highContrastOf(context))
                                ? Border.all(
                                    color: _showFocus
                                        ? palette.onSurface
                                        : isRecording
                                            ? palette.amber
                                            : palette.controlOutline,
                                    width: _showFocus ? 2.5 : 1.5,
                                  )
                                : null,
                          ),
                          child: Icon(
                            isRecording
                                ? Icons.graphic_eq_rounded
                                : Icons.mic_none_rounded,
                            size: 24,
                            color: isRecording
                                ? MelbelColors.kOnBrandHoney
                                : palette.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  )
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      RepaintBoundary(
                        child: AnimatedScale(
                          scale: isRecording && !reducedMotion ? 1.05 : 1.0,
                          duration: reducedMotion
                              ? Duration.zero
                              : const Duration(milliseconds: 140),
                          curve: Curves.easeOutCubic,
                          child: AnimatedContainer(
                            duration: reducedMotion
                                ? Duration.zero
                                : const Duration(milliseconds: 160),
                            width: 78,
                            height: 78,
                            decoration: BoxDecoration(
                              color: isRecording
                                  ? palette.amber
                                  : palette.sageSoft,
                              shape: BoxShape.circle,
                              border: (_showFocus ||
                                      isRecording ||
                                      MediaQuery.highContrastOf(context))
                                  ? Border.all(
                                      color: _showFocus
                                          ? palette.onSurface
                                          : isRecording
                                              ? palette.amber
                                              : palette.controlOutline,
                                      width: _showFocus ? 3 : 2,
                                    )
                                  : null,
                            ),
                            child: Icon(
                              isRecording
                                  ? Icons.graphic_eq_rounded
                                  : Icons.mic_none_rounded,
                              size: 30,
                              color: isRecording
                                  ? MelbelColors.kOnBrandHoney
                                  : palette.accentInk,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        isRecording ? 'Đang cất suy nghĩ' : label,
                        style:
                            text.titleMedium?.copyWith(color: palette.onSurface),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _showFocus
                            ? (isRecording
                                ? 'Nhấn Enter để lưu'
                                : 'Nhấn Enter để nói')
                            : (isRecording
                                ? 'Thả tay để lưu'
                                : 'Nhấn giữ để nói'),
                        style: text.bodySmall?.copyWith(
                          color: palette.onSurfaceVariant,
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

class FocusThoughtTile extends StatelessWidget {
  const FocusThoughtTile({
    required this.thought,
    required this.isPlaying,
    required this.onPlay,
    required this.onDelete,
    this.onConvert,
    super.key,
  });

  final ThoughtRecord thought;
  final bool isPlaying;
  final VoidCallback? onPlay;
  final VoidCallback onDelete;
  final VoidCallback? onConvert;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    final hasAudio = thought.audioPath != null && onPlay != null;
    final now = DateTime.now();
    final created = thought.createdAt.toLocal();
    final sameDay = DateUtils.isSameDay(created, now);
    final timeLabel = sameDay
        ? formatFocusClock(created)
        : formatFocusThoughtTime(created, now: now);

    final (badgeBg, badgeFg, ribbonColor) =
        switch (thought.id.hashCode.abs() % 4) {
      0 => (
          palette.sageSoft,
          palette.accentInk,
          palette.sage,
        ),
      1 => (
          palette.amberSoft,
          palette.amberInk,
          palette.amber,
        ),
      2 => (
          Color.lerp(palette.sageSoft, palette.amberSoft, 0.35)!,
          palette.accentInk,
          palette.sage.withValues(alpha: 0.85),
        ),
      _ => (
          Color.lerp(palette.amberSoft, palette.sageSoft, 0.25)!,
          palette.amberInk,
          palette.amber.withValues(alpha: 0.9),
        ),
    };
    const noteIcon = Icons.lightbulb_outline_rounded;

    return MelbelCard(
      flatSpecShadow: true,
      color: palette.surface,
      borderRadius: 18,
      padding: EdgeInsets.zero,
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              width: 4.5,
              color: hasAudio ? palette.sage : ribbonColor,
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 12, 8, 12),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (hasAudio)
                      IconButton(
                        tooltip: isPlaying ? 'Dừng phát' : 'Phát ghi âm',
                        constraints:
                            const BoxConstraints(minWidth: 48, minHeight: 48),
                        padding: EdgeInsets.zero,
                        onPressed: onPlay,
                        color: palette.sage,
                        icon: Container(
                          width: 42,
                          height: 42,
                          decoration: BoxDecoration(
                            color: palette.sageSoft,
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Icon(
                            isPlaying
                                ? Icons.stop_rounded
                                : Icons.play_arrow_rounded,
                            size: 22,
                            color: palette.accentInk,
                          ),
                        ),
                      )
                    else
                      Container(
                        width: 42,
                        height: 42,
                        decoration: BoxDecoration(
                          color: badgeBg,
                          borderRadius: BorderRadius.circular(14),
                        ),
                        alignment: Alignment.center,
                        child: Icon(
                          noteIcon,
                          size: 21,
                          color: badgeFg,
                        ),
                      ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            thought.text ?? 'Ghi âm suy nghĩ',
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: text.titleSmall?.copyWith(
                              fontSize: 16.5,
                              height: 1.32,
                              fontWeight: FontWeight.w700,
                              color: palette.onSurface,
                            ),
                          ),
                          const SizedBox(height: 5),
                          Row(
                            children: [
                              Icon(
                                Icons.schedule_rounded,
                                size: 15,
                                color: palette.onSurfaceVariant,
                              ),
                              const SizedBox(width: 4),
                              Flexible(
                                child: Text(
                                  timeLabel,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: text.labelMedium?.copyWith(
                                    fontSize: 15,
                                    color: palette.onSurfaceVariant,
                                    fontWeight: FontWeight.w600,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                          if (onConvert != null) ...[
                            const SizedBox(height: 8),
                            Material(
                              color: badgeBg,
                              shape: StadiumBorder(
                                side: MediaQuery.highContrastOf(context)
                                    ? BorderSide(
                                        color: context.melbel.controlOutline,
                                        width: 1.5,
                                      )
                                    : BorderSide.none,
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: InkWell(
                                onTap: onConvert,
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 6,
                                  ),
                                  child: Text(
                                    'Tạo công việc →',
                                    style: text.labelMedium?.copyWith(
                                      fontSize: 15,
                                      color: badgeFg,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    PopupMenuButton<String>(
                      tooltip: 'Tùy chọn ghi chú',
                      padding: EdgeInsets.zero,
                      constraints:
                          const BoxConstraints(minWidth: 48, minHeight: 48),
                      icon: Icon(
                        Icons.more_horiz_rounded,
                        color: palette.onSurfaceVariant,
                      ),
                      onSelected: (value) {
                        if (value == 'convert') {
                          onConvert?.call();
                        } else if (value == 'delete') {
                          onDelete();
                        }
                      },
                      itemBuilder: (_) => [
                        if (onConvert != null)
                          const PopupMenuItem<String>(
                            value: 'convert',
                            child: Row(
                              children: [
                                Icon(Icons.playlist_add_rounded, size: 18),
                                SizedBox(width: 8),
                                Text('Tạo việc từ suy nghĩ'),
                              ],
                            ),
                          ),
                        const PopupMenuItem<String>(
                          value: 'delete',
                          child: Row(
                            children: [
                              Icon(Icons.delete_outline_rounded, size: 18),
                              SizedBox(width: 8),
                              Text('Xóa ghi chú'),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class FocusInfoCard extends StatelessWidget {
  const FocusInfoCard({
    required this.icon,
    required this.title,
    this.subtitle,
    this.tone = MelbelCardTone.neutral,
    super.key,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final MelbelCardTone tone;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    final hasSubtitle = subtitle != null && subtitle!.trim().isNotEmpty;
    final (accent, titleColor, subtitleColor) = switch (tone) {
      MelbelCardTone.amber => (
          palette.amber,
          palette.onAmberSoft,
          palette.onAmberSoft.withValues(alpha: 0.85),
        ),
      MelbelCardTone.sage => (
          palette.sage,
          palette.onSageSoft,
          palette.onSageSoft.withValues(alpha: 0.85),
        ),
      MelbelCardTone.softError => (
          palette.softError,
          palette.onSoftErrorSoft,
          palette.onSoftErrorSoft.withValues(alpha: 0.85),
        ),
      MelbelCardTone.success => (
          palette.success,
          palette.onSuccessSoft,
          palette.onSuccessSoft.withValues(alpha: 0.85),
        ),
      _ => (palette.sage, palette.onSurface, palette.onSurfaceVariant),
    };

    return MelbelCard(
      tone: tone,
      child: Row(
        crossAxisAlignment:
            hasSubtitle ? CrossAxisAlignment.start : CrossAxisAlignment.center,
        children: [
          Icon(icon, color: accent, size: 22),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: text.titleSmall?.copyWith(color: titleColor),
                ),
                if (hasSubtitle) ...[
                  const SizedBox(height: 4),
                  Text(
                    subtitle!,
                    style: text.bodySmall?.copyWith(color: subtitleColor),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class FocusOfflineBanner extends StatelessWidget {
  const FocusOfflineBanner({super.key});

  @override
  Widget build(BuildContext context) => const FocusInfoCard(
        icon: Icons.cloud_off_outlined,
        title: 'Kết nối tạm gián đoạn',
        subtitle: 'Phiên đang chạy trên thiết bị. Ghi âm vẫn được lưu cục bộ.',
        tone: MelbelCardTone.amber,
      );
}

String formatFocusTimer(int seconds) {
  final mins = (seconds ~/ 60).toString().padLeft(2, '0');
  final secs = (seconds % 60).toString().padLeft(2, '0');
  return '$mins:$secs';
}

String formatFocusClock(DateTime date) {
  final local = date.toLocal();
  return '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
}

String formatFocusDateTime(DateTime date) {
  final local = date.toLocal();
  return '${formatFocusClock(local)} ${local.day}/${local.month}';
}

String formatFocusThoughtTime(DateTime date, {DateTime? now}) {
  final local = date.toLocal();
  final ref = (now ?? DateTime.now()).toLocal();
  final sameDay = local.year == ref.year &&
      local.month == ref.month &&
      local.day == ref.day;
  if (sameDay) {
    return 'Hôm nay · ${formatFocusClock(local)}';
  }
  return '${local.day.toString().padLeft(2, '0')}/${local.month.toString().padLeft(2, '0')} · ${formatFocusClock(local)}';
}

String formatFocusWeekday(DateTime date) {
  final local = date.toLocal();
  const days = [
    'Thứ 2',
    'Thứ 3',
    'Thứ 4',
    'Thứ 5',
    'Thứ 6',
    'Thứ 7',
    'Chủ nhật',
  ];
  return '${days[local.weekday - 1]}, ngày ${local.day} tháng ${local.month}';
}

int focusMinutes(int seconds) => (seconds / 60).ceil();

enum FocusLaunchpadMode { upcoming, ready, lateStart }

/// Visual focal centerpiece for pre-focus and start-session stages.
class FocusLaunchpadHero extends StatelessWidget {
  const FocusLaunchpadHero({
    required this.session,
    required this.mode,
    this.reminderAt,
    this.supportsDnd = false,
    this.dndPermission = false,
    this.onOpenDnd,
    super.key,
  });

  final FocusSessionInfo session;
  final FocusLaunchpadMode mode;
  final DateTime? reminderAt;
  final bool supportsDnd;
  final bool dndPermission;
  final VoidCallback? onOpenDnd;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final text = theme.textTheme;
    final isDark = theme.brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final isLate = mode == FocusLaunchpadMode.lateStart;
    final now = DateTime.now();
    final projectedEnd = (isLate || now.isAfter(session.scheduledStart))
        ? now.add(Duration(
            seconds: session.effectiveSegments.fold<int>(
                0, (total, segment) => total + segment.durationSeconds)))
        : session.scheduledEnd;
    final ringSize =
        (MediaQuery.sizeOf(context).width - 170).clamp(172.0, 196.0);
    final lateMin =
        now.difference(session.scheduledStart).inMinutes.clamp(1, 999);
    final showTaskTitle = session.taskTitle != session.stepTitle &&
        session.taskTitle != 'Phiên tập trung';
    final cushionColor =
        isDark ? const Color(0xFF47376B) : const Color(0xFFD0B8F5);
    final cushionLip =
        isDark ? const Color(0xFF33264F) : const Color(0xFFB597EA);

    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
      decoration: BoxDecoration(
        color: MelbelFinchColors.surface(isDark),
        borderRadius: BorderRadius.circular(20),
        boxShadow: highContrast ? const [] : MelbelFinchColors.specShadow(),
        border: highContrast
            ? Border.all(color: palette.controlOutline, width: 1.5)
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              if (mode == FocusLaunchpadMode.upcoming)
                MelbelStatusPill(
                  label:
                      '${formatFocusClock(session.scheduledStart)}–${formatFocusClock(session.scheduledEnd)}',
                  icon: Icons.schedule_rounded,
                  tone: MelbelCardTone.sage,
                )
              else if (mode == FocusLaunchpadMode.ready)
                const MelbelStatusPill(
                  label: 'Sẵn sàng',
                  icon: Icons.bolt_rounded,
                  tone: MelbelCardTone.sage,
                )
              else
                MelbelStatusPill(
                  label: 'Trễ ${lateMin}p',
                  icon: Icons.history_toggle_off_rounded,
                  tone: MelbelCardTone.amber,
                ),
              MelbelStatusPill(
                label: 'Tập trung ${focusMinutes(session.workSeconds)}p',
                icon: Icons.timer_outlined,
                tone: MelbelCardTone.sage,
              ),
              if (session.restSeconds > 0)
                MelbelStatusPill(
                  label: 'Nghỉ ${(session.restSeconds / 60).round()}p',
                  icon: Icons.local_cafe_outlined,
                  tone: MelbelCardTone.amber,
                ),
              if (supportsDnd)
                _DndTogglePill(
                  granted: dndPermission,
                  onTap: dndPermission ? null : onOpenDnd,
                ),
            ],
          ),
          const SizedBox(height: 12),
          Center(
            child: SizedBox(
              width: ringSize,
              height: ringSize + 18,
              child: Stack(
                clipBehavior: Clip.none,
                alignment: Alignment.topCenter,
                children: [
                  MelbelFocusTimerRing(
                    timeText: formatFocusTimer(session.workSeconds),
                    progress: 1.0,
                    subtitle: 'Kết thúc ${formatFocusClock(projectedEnd)}',
                    isBreak: isLate,
                    size: ringSize,
                  ),
                  Positioned(
                    bottom: 0,
                    child: Container(
                      width: 104,
                      height: 18,
                      decoration: BoxDecoration(
                        color: cushionColor,
                        borderRadius: BorderRadius.circular(999),
                        boxShadow: [
                          BoxShadow(
                            color: cushionLip,
                            blurRadius: 0,
                            offset: const Offset(0, 2.5),
                          ),
                        ],
                      ),
                    ),
                  ),
                  Positioned(
                    right: 12,
                    bottom: 2,
                    child: IgnorePointer(
                      child: RepaintBoundary(
                        child: CustomPaint(
                          size: const Size(34, 14),
                          painter: _StudyDeskBookPainter(
                            isDark: isDark,
                            gold: palette.amber,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const Positioned(
                    bottom: 6,
                    child: MelbelMascot(
                      pose: MelbelPose.perched,
                      width: 74,
                      height: 58,
                      showBackdrop: false,
                      expression: CatExpression.neutral,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Semantics(
            header: true,
            child: Text(
              session.stepTitle,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: text.titleLarge?.copyWith(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                color: MelbelFinchColors.text(isDark),
              ),
            ),
          ),
          if (showTaskTitle) ...[
            const SizedBox(height: 4),
            Text(
              session.taskTitle,
              textAlign: TextAlign.center,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: text.bodyMedium?.copyWith(
                fontSize: 15,
                color: MelbelFinchColors.secondary(isDark),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _StudyDeskBookPainter extends CustomPainter {
  const _StudyDeskBookPainter({
    required this.isDark,
    required this.gold,
  });

  final bool isDark;
  final Color gold;

  @override
  void paint(Canvas canvas, Size size) {
    final cover = isDark ? const Color(0xFF7B57C9) : const Color(0xFF7B4BDF);
    final pages = isDark ? const Color(0xFFF3EBFF) : const Color(0xFFFFFCF6);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(0, 3, size.width, size.height - 3),
        const Radius.circular(4),
      ),
      Paint()..color = cover,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(4, 0, size.width - 6, size.height - 6),
        const Radius.circular(3),
      ),
      Paint()..color = pages,
    );
    canvas.drawRect(
      Rect.fromLTWH(size.width - 10, 6, 4, size.height - 4),
      Paint()..color = gold,
    );
  }

  @override
  bool shouldRepaint(_StudyDeskBookPainter oldDelegate) =>
      oldDelegate.isDark != isDark || oldDelegate.gold != gold;
}

class _DndTogglePill extends StatelessWidget {
  const _DndTogglePill({
    required this.granted,
    this.onTap,
  });

  final bool granted;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final bg = granted ? palette.sageSoft : palette.amberSoft;
    final fg = granted ? palette.onSageSoft : palette.onAmberSoft;
    final iconColor = granted ? palette.accentInk : palette.amberInk;

    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(999),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 32),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                granted
                    ? Icons.do_not_disturb_on_rounded
                    : Icons.do_not_disturb_off_outlined,
                size: 14,
                color: iconColor,
              ),
              const SizedBox(width: 5),
              Text(
                granted ? 'DND bật' : 'Bật DND',
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: fg,
                      fontWeight: FontWeight.w700,
                    ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Tactile 1-tap card to launch the 2-minute micro-start warm-up.
class FocusWarmupActionCard extends StatelessWidget {
  const FocusWarmupActionCard({
    required this.microTaskText,
    required this.onTap,
    this.seconds,
    super.key,
  });

  final String microTaskText;
  final VoidCallback onTap;
  final int? seconds;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    final mins = ((seconds ?? 120) / 60).ceil();

    return MelbelCard(
      tone: MelbelCardTone.amber,
      borderRadius: MelbelMetrics.cardRadius,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      onTap: onTap,
      child: Row(
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: palette.amber,
              shape: BoxShape.circle,
            ),
            alignment: Alignment.center,
            child: const Icon(
              Icons.bolt_rounded,
              color: MelbelColors.kOnBrandHoney,
              size: 18,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              'Khởi động $mins phút',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: text.titleSmall?.copyWith(
                color: palette.onAmberSoft,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Icon(
            Icons.chevron_right_rounded,
            size: 20,
            color: palette.amberInk,
          ),
        ],
      ),
    );
  }
}

/// Visual ring stage for the optional 2-minute micro-start stage.
class FocusWarmupDeck extends StatelessWidget {
  const FocusWarmupDeck({
    required this.session,
    required this.isRunning,
    required this.remainingSeconds,
    required this.progress,
    super.key,
  });

  final FocusSessionInfo session;
  final bool isRunning;
  final int remainingSeconds;
  final double progress;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final text = theme.textTheme;
    final highContrast = MediaQuery.highContrastOf(context);
    final totalSecs = session.microTaskSeconds ?? 120;
    final mins = (totalSecs / 60).ceil();
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(28),
        border: highContrast
            ? Border.all(color: palette.controlOutline, width: 1.5)
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(isRunning ? 'Đang vào nhịp' : '$mins phút đầu',
              textAlign: TextAlign.center, style: text.titleMedium),
          const SizedBox(height: 12),
          Center(
              child: MelbelFocusTimerRing(
            timeText:
                formatFocusTimer(isRunning ? remainingSeconds : totalSecs),
            progress: isRunning ? (1 - progress.clamp(0.0, 1.0)).toDouble() : 1,
            subtitle: isRunning ? 'Bước nhỏ đang làm' : 'Sẵn sàng khởi động',
            isBreak: true,
            size: 220,
          )),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              const MelbelMascot(
                  width: 72,
                  height: 64,
                  expression: CatExpression.happy,
                  showBackdrop: false),
              const SizedBox(width: 12),
              Expanded(
                  child: Text(session.microTaskText, style: text.titleMedium)),
            ],
          ),
          const SizedBox(height: 12),
          Text('Tiếp theo · ${session.stepTitle}',
              textAlign: TextAlign.center, style: text.bodySmall),
        ],
      ),
    );
  }
}

/// Authentic dark lock-screen preview showing pre-session reminder notification.
class FocusLockScreenPreviewCard extends StatelessWidget {
  const FocusLockScreenPreviewCard({
    required this.session,
    required this.now,
    super.key,
  });

  final FocusSessionInfo session;
  final DateTime now;

  String _formatShortLockDate(DateTime date) {
    final local = date.toLocal();
    const days = [
      'Thứ 2',
      'Thứ 3',
      'Thứ 4',
      'Thứ 5',
      'Thứ 6',
      'Thứ 7',
      'CN',
    ];
    return '${days[local.weekday - 1]}, ${local.day} thg ${local.month}';
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;

    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(32),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF171226).withValues(alpha: 0.24),
            blurRadius: 22,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(32),
        child: Container(
          width: double.infinity,
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Color(0xFF171226),
                Color(0xFF2B2049),
                Color(0xFF3E2D66),
              ],
            ),
            border: Border.all(color: Colors.white.withValues(alpha: 0.16)),
            borderRadius: BorderRadius.circular(32),
          ),
          child: Stack(
            children: [
              const Positioned.fill(
                child: RepaintBoundary(
                  child: CustomPaint(painter: _LockScreenAuroraPainter()),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 14, 18, 14),
                child: Column(
                  children: [
                    const Row(
                      children: [
                        SizedBox(width: 34),
                        Expanded(
                          child: Center(
                            child: Icon(
                              Icons.lock_outline_rounded,
                              size: 16,
                              color: Colors.white70,
                            ),
                          ),
                        ),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.wifi_rounded,
                              size: 13,
                              color: Colors.white54,
                            ),
                            SizedBox(width: 4),
                            Icon(
                              Icons.battery_full_rounded,
                              size: 13,
                              color: Colors.white54,
                            ),
                          ],
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(
                      formatFocusClock(now),
                      style: text.displayMedium?.copyWith(
                        fontSize: 50,
                        color: Colors.white,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -1.4,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _formatShortLockDate(now),
                      style: text.bodyMedium?.copyWith(color: Colors.white70),
                    ),
                    const SizedBox(height: 16),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(22),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              const MelbelMascot(
                                width: 28,
                                height: 24,
                                interactive: true,
                                showBackdrop: false,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'Melbel',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: text.labelLarge?.copyWith(
                                    color: Colors.white,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Flexible(
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: const Color(0x38F5B942),
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const Icon(
                                        Icons.schedule_rounded,
                                        size: 12,
                                        color: Color(0xFFFFD670),
                                      ),
                                      const SizedBox(width: 4),
                                      Flexible(
                                        child: Text(
                                          '${formatFocusClock(session.scheduledStart)} · -15p',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: text.labelSmall?.copyWith(
                                            color: Colors.white,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Text(
                            session.taskTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: text.titleSmall?.copyWith(
                              color: Colors.white,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          if (session.microTaskText.trim().isNotEmpty) ...[
                            const SizedBox(height: 8),
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 7,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0x2AF5B942),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Icon(
                                    Icons.bolt_rounded,
                                    size: 15,
                                    color: Color(0xFFFFD670),
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      'Khởi động 2 phút: ${session.microTaskText}',
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: text.bodySmall?.copyWith(
                                        color: Colors.white
                                            .withValues(alpha: 0.94),
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: 14),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        _lockShortcutBadge(Icons.flashlight_on_outlined),
                        Container(
                          width: 84,
                          height: 4,
                          decoration: BoxDecoration(
                            color: Colors.white38,
                            borderRadius: BorderRadius.circular(99),
                          ),
                        ),
                        _lockShortcutBadge(Icons.photo_camera_outlined),
                      ],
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

  static Widget _lockShortcutBadge(IconData icon) => Container(
        width: 28,
        height: 28,
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.10),
          shape: BoxShape.circle,
        ),
        alignment: Alignment.center,
        child: Icon(icon, size: 14, color: Colors.white60),
      );
}

class _LockScreenAuroraPainter extends CustomPainter {
  const _LockScreenAuroraPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final topRightCenter = Offset(size.width * 0.85, size.height * 0.14);
    final topRightRadius = size.width * 0.48;
    canvas.drawCircle(
      topRightCenter,
      topRightRadius,
      Paint()
        ..shader = const RadialGradient(
          colors: [Color(0x38A78BFA), Colors.transparent],
        ).createShader(
          Rect.fromCircle(center: topRightCenter, radius: topRightRadius),
        ),
    );

    final bottomLeftCenter = Offset(size.width * 0.14, size.height * 0.86);
    final bottomLeftRadius = size.width * 0.44;
    canvas.drawCircle(
      bottomLeftCenter,
      bottomLeftRadius,
      Paint()
        ..shader = const RadialGradient(
          colors: [Color(0x2EF5B942), Colors.transparent],
        ).createShader(
          Rect.fromCircle(center: bottomLeftCenter, radius: bottomLeftRadius),
        ),
    );

    const stars = [
      (0.14, 0.18, 1.8, 0.45),
      (0.28, 0.10, 1.3, 0.30),
      (0.76, 0.28, 1.6, 0.40),
      (0.90, 0.42, 2.0, 0.55),
      (0.10, 0.54, 1.4, 0.25),
      (0.68, 0.88, 1.5, 0.35),
    ];
    for (final (nx, ny, r, alpha) in stars) {
      canvas.drawCircle(
        Offset(size.width * nx, size.height * ny),
        r,
        Paint()..color = Colors.white.withValues(alpha: alpha),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _LockScreenAuroraPainter oldDelegate) => false;
}
