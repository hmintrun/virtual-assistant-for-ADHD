import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../core/theme.dart';
import '../core/responsive_layout.dart';
import '../services/candidate_timing.dart';
import '../services/voice_playback_service.dart';
import '../models/focus_session_model.dart';
import '../models/task_model.dart';
import '../providers/focus_provider.dart';
import '../providers/task_provider.dart';
import '../widgets/calendar_fallback.dart';
import '../widgets/melbel_ui.dart';
import '../widgets/melbel_context_scene.dart';
import 'candidate_review_screen.dart';
import 'focus_screen.dart';
import 'main_shell_screen.dart';

// Helper for opening new screens
Future<void> _open(BuildContext context, Widget page) => Navigator.push<void>(
      context,
      MaterialPageRoute<void>(builder: (_) => page),
    );

// ============================================================================
// D-21: CHIA VIỆC (TASK DECOMPOSITION SCREEN)
// ============================================================================

class DecompositionChoiceScreen extends StatefulWidget {
  const DecompositionChoiceScreen({super.key, this.returnToReview = false});

  final bool returnToReview;

  @override
  State<DecompositionChoiceScreen> createState() =>
      _DecompositionChoiceScreenState();
}

class _DecompositionChoiceScreenState extends State<DecompositionChoiceScreen> {
  final _intentController = TextEditingController();
  final _intentFocusNode = FocusNode();
  bool _isGenerating = false;

  @override
  void dispose() {
    _intentFocusNode.dispose();
    _intentController.dispose();
    super.dispose();
  }

  void _applyChip(String text) {
    setState(() {
      _intentController.text = text;
      _intentController.selection = TextSelection.fromPosition(
        TextPosition(offset: text.length),
      );
    });
  }

  Future<void> _dictateRequest() async {
    final words = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheet) => VoiceAssistantModal(
        applyLabel: 'Dùng yêu cầu này',
        onApply: (value) => Navigator.pop(sheet, value),
      ),
    );
    if (mounted && words != null) _applyChip(words);
  }

  Future<void> _generateCandidate({
    bool custom = false,
    bool useManualAvailability = false,
  }) async {
    FocusScope.of(context).unfocus();
    final task = context.read<TaskProvider>();
    if (_isGenerating || task.isApiBusy) return;
    task.setDecompositionChoice(custom ? 'manual' : 'ai');
    setState(() => _isGenerating = true);
    try {
      final proposal = custom ? _intentController.text.trim() : '';
      await task.generateCandidateOnBackend(
        stepProposal: proposal.isEmpty ? null : proposal,
        useManualAvailability: useManualAvailability,
      );
      if (!mounted) return;
      CandidateReviewScreen.prefetchVoice(context);
      if (widget.returnToReview) {
        Navigator.pop(context);
        return;
      }
      await Navigator.push(
        context,
        MaterialPageRoute<void>(builder: (_) => const CandidateReviewScreen()),
      );
    } catch (error) {
      if (!mounted) return;
      if (isCalendarUnavailable(error)) {
        showCalendarFallbackSnackBar(
          context,
          onUseManualAvailability: () => _generateCandidate(
            custom: custom,
            useManualAvailability: true,
          ),
        );
      } else {
        showMelbelSnackBar(context, 'Chưa tạo được phương án: $error');
      }
    } finally {
      if (mounted) setState(() => _isGenerating = false);
    }
  }

  List<Widget> _buildCustomFormFields(bool busy) {
    return [
      TextField(
        controller: _intentController,
        focusNode: _intentFocusNode,
        enabled: !busy,
        minLines: 1,
        maxLines: 4,
        decoration: const InputDecoration(
          labelText: 'Bạn muốn chia việc thế nào?',
          hintText: 'Ví dụ: Chia thành hai phiên 15 phút',
        ),
      ),
      const SizedBox(height: 8),
      Wrap(
        spacing: 8,
        runSpacing: 6,
        children: [
          for (final option in const [
            ('2 phiên 15 phút', '2 phiên nhẹ nhàng (15p)'),
            ('3 phiên có nghỉ', '3 chặng có nghỉ giãn cách'),
            ('Thử 5 phút', 'Làm thử 5 phút trước'),
          ])
            ActionChip(
              label: Text(option.$1),
              onPressed: busy ? null : () => _applyChip(option.$2),
            ),
        ],
      ),
      const SizedBox(height: 8),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          TextButton.icon(
            icon: const Icon(Icons.mic_none),
            label: const Text('Nói yêu cầu'),
            onPressed: busy ? null : _dictateRequest,
          ),
          Tooltip(
            message: 'Nhập bằng bàn phím',
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                backgroundColor: MelbelCalmSurface.warmCard(
                  Theme.of(context).brightness == Brightness.dark,
                ),
                elevation: 0,
                minimumSize: const Size(48, 44),
                shape: const StadiumBorder(),
                side: MediaQuery.highContrastOf(context)
                    ? BorderSide(
                        color: context.melbel.controlOutline,
                        width: 1.5,
                      )
                    : BorderSide.none,
              ),
              onPressed: busy ? null : () => _intentFocusNode.requestFocus(),
              icon: const Icon(Icons.keyboard_alt_outlined, size: 20),
              label: const Text('Nhập tay'),
            ),
          ),
        ],
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final task = context.watch<TaskProvider>();

    final busy = _isGenerating || task.isApiBusy;
    final text = Theme.of(context).textTheme;
    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: const MelbelAppBar(
          title: 'Chia nhỏ công việc',
          showBack: true,
          showTitleRays: false,
        ),
        body: SafeArea(
          top: false,
          child: ListView(
            padding: MelbelLayout.pageInsets(context,
                top: MelbelMetrics.pageTop, bottom: 32),
            children: [
              const PlanningStageHeader(step: 3, label: 'Lên phương án'),
              const SizedBox(height: 16),
              Row(
                children: [
                  const MelbelCushionAvatar(width: 60, height: 54),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          task.title.isEmpty ? 'Công việc của bạn' : task.title,
                          style: text.titleMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Hạn chót: ${task.formatDeadline(task.deadline)}',
                          style: text.bodyMedium?.copyWith(
                            color: context.melbel.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              const MelbelFlatDivider(),
              const SizedBox(height: 16),
              if (widget.returnToReview) ...[
                Text(
                  'Tùy chỉnh cách chia việc',
                  style: text.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 10),
                ..._buildCustomFormFields(busy),
                const SizedBox(height: 8),
                PrimaryCta(
                  label: busy ? 'Đang tạo phương án…' : 'Tạo theo ý tôi',
                  icon: Icons.tune_rounded,
                  onPressed:
                      busy ? null : () => _generateCandidate(custom: true),
                ),
                const SizedBox(height: 10),
                SecondaryCta(
                  label: busy ? 'Đang tạo phương án…' : 'Để AI đề xuất lại',
                  icon: Icons.auto_awesome_rounded,
                  onPressed: busy ? null : () => _generateCandidate(),
                ),
              ] else ...[
                PrimaryCta(
                  label: busy ? 'Đang tạo phương án…' : 'Để AI đề xuất',
                  icon: Icons.auto_awesome_rounded,
                  onPressed: busy ? null : () => _generateCandidate(),
                ),
                const SizedBox(height: 12),
                MelbelDisclosure(
                  boxed: false,
                  initiallyExpanded: false,
                  icon: Icons.tune_rounded,
                  title: 'Tùy chỉnh cách chia việc',
                  children: [
                    ..._buildCustomFormFields(busy),
                    const SizedBox(height: 6),
                    SecondaryCta(
                      label: busy ? 'Đang tạo phương án…' : 'Tạo theo ý tôi',
                      onPressed:
                          busy ? null : () => _generateCandidate(custom: true),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

// ============================================================================
// D-22: KẾ HOẠCH & TIẾN ĐỘ THỜI GIAN (PLAN OVERVIEW / SCHEDULE REVIEW)
// ============================================================================

class PlanOverviewScreen extends StatelessWidget {
  const PlanOverviewScreen({super.key});
  @override
  Widget build(BuildContext context) {
    if (context.watch<TaskProvider>().candidate != null)
      return const CandidateReviewScreen();
    return const MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: MelbelAppBar(
          title: 'Kế hoạch',
          showBack: true,
          showTitleRays: false,
        ),
        body: Center(
          child: Padding(
            padding: EdgeInsets.all(24),
            child: MelbelCard(
              elevated: false,
              flatSpecShadow: false,
              borderRadius: MelbelMetrics.cardRadius,
              child: Text(
                'Chưa có phương án từ máy chủ. Hãy quay lại bản nháp để tạo kế hoạch.',
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class VoiceAssistantModal extends StatefulWidget {
  const VoiceAssistantModal({
    required this.onApply,
    this.applyLabel = 'Tạo phương án mới',
    this.listener,
    super.key,
  });
  final String applyLabel;
  final ValueChanged<String> onApply;
  final PlanCommandListener? listener;

  @override
  State<VoiceAssistantModal> createState() => _VoiceAssistantModalState();
}

class _VoiceAssistantModalState extends State<VoiceAssistantModal>
    with WidgetsBindingObserver {
  final _controller = TextEditingController();
  final _inputFocusNode = FocusNode();
  late final PlanCommandListener _listener =
      widget.listener ?? PlanCommandListener.createDefault();
  late final bool _ownsListener = widget.listener == null;
  late final _routeCover =
      MelbelRouteCoverSubscription(_pauseVoiceForOverlay);
  bool _listening = false;
  bool _starting = false;
  int _voiceTurn = 0;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _routeCover.bind(ModalRoute.of(context));
  }

  void _pauseVoiceForOverlay() {
    ++_voiceTurn;
    final wasActive = _listening || _starting;
    unawaited(_listener.cancel().catchError((_) {}));
    if (mounted && wasActive) {
      setState(() {
        _listening = false;
        _starting = false;
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.hidden &&
        state != AppLifecycleState.paused &&
        state != AppLifecycleState.detached) {
      return;
    }
    _pauseVoiceForOverlay();
  }

  @override
  void dispose() {
    ++_voiceTurn;
    WidgetsBinding.instance.removeObserver(this);
    _routeCover.dispose();
    if (_ownsListener) {
      unawaited(_listener.dispose().catchError((_) {}));
    } else {
      unawaited(_listener.cancel().catchError((_) {}));
    }
    _inputFocusNode.dispose();
    _controller.dispose();
    super.dispose();
  }

  Future<void> _toggleMic() async {
    if (_starting || _listener.isProcessing) return;
    if (_listening) {
      final turn = _voiceTurn;
      setState(() => _starting = true);
      try {
        await _listener.stop();
      } catch (_) {
      } finally {
        if (mounted && turn == _voiceTurn) {
          setState(() {
            _listening = false;
            _starting = false;
          });
        }
      }
      return;
    }
    final turn = ++_voiceTurn;
    bool current() => mounted && turn == _voiceTurn;
    setState(() {
      _starting = true;
      _listening = false;
      _error = null;
    });
    void stop([String? error]) {
      if (!current()) return;
      setState(() {
        _listening = false;
        if (error != null) _error = error;
      });
    }

    try {
      await VoicePlaybackService.stopAny();
      if (!current()) return;
      final started = await _listener.start(
        onWords: (words, isFinal) {
          if (!current() || words.trim().isEmpty) return;
          setState(() {
            _controller.text = words;
            if (isFinal) _listening = false;
          });
        },
        onError: (msg) => stop(
          msg.trim().isNotEmpty && !msg.trim().startsWith('error_')
              ? msg
              : 'Chưa nhận được giọng nói. Bạn có thể gõ yêu cầu.',
        ),
        onDone: stop,
      );
      if (!current()) {
        if (started) unawaited(_listener.cancel().catchError((_) {}));
        return;
      }
      if (started) {
        setState(() => _listening = true);
      } else {
        stop('Chưa bật được mic. Bạn có thể gõ yêu cầu.');
      }
    } catch (_) {
      stop('Chưa bật được mic. Bạn có thể gõ yêu cầu.');
    } finally {
      if (current()) setState(() => _starting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final busyVoice = _listening || _starting || _listener.isProcessing;
    final statusNotice = _listener.statusNotice;
    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          20,
          8,
          20,
          20 + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('Tùy chỉnh phương án',
                style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 4),
            Text(
              'Nhập bằng bàn phím bên dưới hoặc chạm mic để nói',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                IconButton.filled(
                  tooltip: _listening ? 'Dừng nói' : 'Bắt đầu nói',
                  onPressed:
                      (_starting || _listener.isProcessing) ? null : _toggleMic,
                  icon: Icon(_listening ? Icons.graphic_eq : Icons.mic_none),
                ),
                Tooltip(
                  message: 'Nhập bằng bàn phím',
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      backgroundColor: MelbelCalmSurface.warmCard(
                        Theme.of(context).brightness == Brightness.dark,
                      ),
                      elevation: 0,
                      minimumSize: const Size(48, 44),
                      shape: const StadiumBorder(),
                      side: MediaQuery.highContrastOf(context)
                          ? BorderSide(
                              color: context.melbel.controlOutline,
                              width: 1.5,
                            )
                          : BorderSide.none,
                    ),
                    onPressed:
                        busyVoice ? null : () => _inputFocusNode.requestFocus(),
                    icon: const Icon(Icons.keyboard_alt_outlined, size: 20),
                    label: const Text('Nhập bằng bàn phím'),
                  ),
                ),
              ],
            ),
            if (_starting && !_listening)
              const Padding(
                padding: EdgeInsets.only(top: 6),
                child: Text('Đang mở micro…'),
              ),
            if (_listening) const Text('Đang nghe · tự dừng khi bạn nói xong'),
            if (statusNotice != null)
              ValueListenableBuilder<String?>(
                valueListenable: statusNotice,
                builder: (_, notice, __) => notice == null || notice.isEmpty
                    ? const SizedBox.shrink()
                    : Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          notice,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
              ),
            if (_error != null) Text(_error!),
            const SizedBox(height: 12),
            TextField(
              enabled: !busyVoice,
              controller: _controller,
              focusNode: _inputFocusNode,
              decoration: const InputDecoration(
                labelText: 'Yêu cầu chỉnh các bước',
                hintText: 'Ví dụ: Tách bước viết thành hai phần.',
              ),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 12),
            PrimaryCta(
              label: widget.applyLabel,
              onPressed: busyVoice || _controller.text.trim().isEmpty
                  ? null
                  : () => widget.onApply(_controller.text.trim()),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Hủy'),
            ),
          ],
        ),
      ),
    );
  }
}

enum FeasibilityAdjustment {
  deadline,
  applySuggestedDeadline,
  availability,
  scope,
  keepCurrent,
}

DateTime? _laterSuggestion(DateTime? suggested, DateTime? current) {
  if (suggested == null ||
      !suggested.isAfter(DateTime.now()) ||
      (current != null && !suggested.isAfter(current))) {
    return null;
  }
  return suggested.toLocal();
}

String _fullDeadline(DateTime deadline) =>
    DateFormat('HH:mm dd/MM/yyyy').format(deadline.toLocal());

/// Bảng chọn nới hạn chót dùng chung cho UF1 và UF2.
Future<DateTime?> showMelbelExtendDeadlineSheet(
  BuildContext context, {
  DateTime? currentDeadline,
  DateTime? suggestedDeadline,
  bool verifiedSuggestion = false,
  String? Function(DateTime)? warningFor,
  VoidCallback? onEditAvailability,
  required String Function(DateTime?) formatDeadline,
}) {
  final now = DateTime.now();
  final base = (currentDeadline != null && currentDeadline.isAfter(now))
      ? currentDeadline.toLocal()
      : roundUpToMinuteStep(now);
  final suggestion = _laterSuggestion(suggestedDeadline, currentDeadline);
  final quickOptions = <(String, DateTime, IconData)>[
    ('Thêm 2 giờ', base.add(const Duration(hours: 2)), Icons.more_time_rounded),
    ('Thêm 1 ngày', base.add(const Duration(days: 1)), Icons.today_rounded),
    (
      'Thêm 3 ngày',
      base.add(const Duration(days: 3)),
      Icons.date_range_rounded
    ),
  ];

  return showModalBottomSheet<DateTime>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (sheetContext) {
      final palette = sheetContext.melbel;
      final textTheme = Theme.of(sheetContext).textTheme;

      Future<void> choose(DateTime deadline) async {
        final warning = warningFor?.call(deadline);
        if (warning != null) {
          final decision = await showModalBottomSheet<String>(
            context: sheetContext,
            isScrollControlled: true,
            showDragHandle: true,
            builder: (warningContext) => SafeArea(
              child: SingleChildScrollView(
                padding: MelbelLayout.pageInsets(warningContext),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      _fullDeadline(deadline),
                      style: textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    Text(warning),
                    const SizedBox(height: 16),
                    PrimaryCta(
                      label: 'Chọn lại hạn chót',
                      onPressed: () => Navigator.pop(warningContext, 'retry'),
                    ),
                    const SizedBox(height: 12),
                    SecondaryCta(
                      label: 'Vẫn dùng mốc này',
                      onPressed: () => Navigator.pop(warningContext, 'confirm'),
                    ),
                    if (onEditAvailability != null) ...[
                      const SizedBox(height: 8),
                      TextButton.icon(
                        key: const ValueKey(
                            'extend-deadline-warning-edit-availability'),
                        icon: const Icon(Icons.access_time_rounded),
                        label: const Text('Sửa giờ rảnh'),
                        onPressed: () =>
                            Navigator.pop(warningContext, 'edit_availability'),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          );
          if (!sheetContext.mounted) return;
          if (decision == 'edit_availability') {
            Navigator.pop(sheetContext);
            onEditAvailability?.call();
            return;
          }
          if (decision != 'confirm') return;
        }
        Navigator.pop(sheetContext, deadline);
      }

      return SafeArea(
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            20,
            4,
            20,
            20 + MediaQuery.viewInsetsOf(sheetContext).bottom,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Nới hạn chót',
                style: textTheme.titleLarge?.copyWith(
                  color: palette.onSurface,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'Hạn hiện tại · ${formatDeadline(currentDeadline)}',
                style: textTheme.bodySmall?.copyWith(
                  color: palette.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 14),
              if (suggestion != null) ...[
                PrimaryCta(
                  label:
                      '${verifiedSuggestion ? 'Gợi ý đủ giờ' : 'Mốc tham khảo'}'
                      ' · ${_fullDeadline(suggestion)}',
                  onPressed: () => choose(suggestion),
                ),
                const SizedBox(height: 12),
              ],
              if (suggestion == null) ...[
                const Text(
                    'Đổi hạn không tự thêm giờ rảnh. Bạn có thể sửa giờ rảnh hoặc chọn Tạo phương án để kiểm tra mốc đủ giờ.'),
                if (onEditAvailability != null) ...[
                  const SizedBox(height: 10),
                  SecondaryCta(
                    key: const ValueKey('extend-deadline-edit-availability'),
                    label: 'Sửa giờ rảnh',
                    icon: Icons.access_time_rounded,
                    onPressed: () {
                      Navigator.pop(sheetContext);
                      onEditAvailability();
                    },
                  ),
                ],
                const SizedBox(height: 12),
              ],
              const MelbelSectionHeader('Tự chọn hạn'),
              MelbelGroupedListCard(
                children: [
                  for (var i = 0; i < quickOptions.length; i++)
                    MelbelListRow(
                      stickerIndex: i,
                      icon: quickOptions[i].$3,
                      title: quickOptions[i].$1,
                      subtitle: formatDeadline(quickOptions[i].$2),
                      onTap: () => choose(quickOptions[i].$2),
                    ),
                  MelbelListRow(
                    stickerIndex: 3,
                    icon: Icons.edit_calendar_rounded,
                    title: 'Chọn ngày & giờ khác',
                    subtitle: 'Tùy chỉnh ngày và giờ cụ thể',
                    onTap: () async {
                      final picked = await _pickDeadline(
                        sheetContext,
                        currentDeadline,
                      );
                      if (picked != null && sheetContext.mounted) {
                        await choose(picked);
                      }
                    },
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    },
  );
}

Future<DateTime?> _pickDeadline(
  BuildContext context,
  DateTime? currentDeadline,
) async {
  final latestNow = DateTime.now();
  final initial =
      (currentDeadline != null && currentDeadline.isAfter(latestNow))
          ? currentDeadline.toLocal()
          : roundUpToMinuteStep(latestNow.add(const Duration(days: 1)));
  final day = await showDatePicker(
    context: context,
    initialDate: initial,
    firstDate: DateUtils.dateOnly(latestNow),
    lastDate: DateTime(9999, 12, 31),
    helpText: 'Chọn ngày hạn mới',
  );
  if (day == null || !context.mounted) return null;
  final time = await showMelbelTimePicker(
    context: context,
    helpText: 'Giờ hạn mới',
    initialTime: TimeOfDay.fromDateTime(initial),
    minuteStep: 5,
  );
  if (time == null || !context.mounted) return null;
  final revised =
      DateTime(day.year, day.month, day.day, time.hour, time.minute);
  if (currentDeadline != null && !revised.isAfter(currentDeadline)) {
    showMelbelSnackBar(context, 'Hãy chọn mốc sau hạn hiện tại.');
    return null;
  }
  if (!revised.isAfter(DateTime.now())) {
    showMelbelSnackBar(context, 'Hãy chọn hạn chót trong tương lai.');
    return null;
  }
  return revised;
}

class FeasibilityScreen extends StatefulWidget {
  const FeasibilityScreen({
    super.key,
    this.deficitMinutes,
    this.requiredMinutes,
    this.availableMinutes,
    this.deficitSeconds,
    this.requiredSeconds,
    this.availableSeconds,
    this.unscheduledSeconds,
    this.blockingReasons = const [],
    this.unscheduledStepTitles = const [],
    this.deadlineLabel,
    this.currentDeadline,
    this.deadlineUnavailableReason,
    this.breakdown,
    this.breakdownSummaryLines = const [],
    this.earliestFeasibleEndAt,
    this.suggestedExtraFreeMinutesPerDay,
    this.canConfirmPartial = false,
    this.scheduledSessionCount = 0,
  });

  final int? deficitMinutes;
  final int? requiredMinutes;
  final int? availableMinutes;
  final int? deficitSeconds;
  final int? requiredSeconds;
  final int? availableSeconds;
  final int? unscheduledSeconds;
  final List<String> blockingReasons;
  final List<String> unscheduledStepTitles;
  final String? deadlineLabel;
  final DateTime? currentDeadline;
  final String? deadlineUnavailableReason;
  final Map<String, dynamic>? breakdown;
  final List<String> breakdownSummaryLines;
  final DateTime? earliestFeasibleEndAt;
  final int? suggestedExtraFreeMinutesPerDay;
  final bool canConfirmPartial;
  final int scheduledSessionCount;

  @override
  State<FeasibilityScreen> createState() => _FeasibilityScreenState();
}

class _FeasibilityScreenState extends State<FeasibilityScreen> {
  FeasibilityAdjustment _choice = FeasibilityAdjustment.availability;

  String get _keepCurrentLabel => widget.canConfirmPartial
      ? 'Chốt phần đã xếp lịch'
      : 'Lưu phương án chưa chốt';

  String get _ctaLabel => switch (_choice) {
        FeasibilityAdjustment.deadline => 'Chọn hạn chót mới',
        FeasibilityAdjustment.applySuggestedDeadline => 'Áp dụng mốc gợi ý',
        FeasibilityAdjustment.availability => 'Thêm giờ rảnh trước hạn',
        FeasibilityAdjustment.scope => 'Sửa phạm vi cần làm',
        FeasibilityAdjustment.keepCurrent => _keepCurrentLabel,
      };

  static String _formatExactDuration(int seconds) {
    final mins = seconds ~/ 60;
    final rem = seconds % 60;
    if (rem == 0) return '$mins phút';
    if (mins == 0) return '$rem giây';
    return '$mins phút $rem giây';
  }

  @override
  Widget build(BuildContext context) {
    final deficit = widget.deficitMinutes;
    final dailyExtra = widget.suggestedExtraFreeMinutesPerDay;
    final suggestion = _laterSuggestion(
      widget.earliestFeasibleEndAt,
      widget.currentDeadline,
    );
    final deadlineHints = [
      if (widget.deadlineLabel != null)
        'Hạn hiện tại · ${widget.deadlineLabel}',
      if (suggestion == null)
        widget.deadlineUnavailableReason ??
            'Cần thêm khung giờ rảnh sau hạn hiện tại để xếp đủ các phiên.',
    ];
    final netSeconds = widget.breakdown?['net_available_seconds'];
    final available = widget.availableMinutes ??
        (netSeconds is num ? (netSeconds / 60).floor() : null);
    final reqSec = widget.requiredSeconds;
    final availSec = widget.availableSeconds ??
        (netSeconds is num ? netSeconds.toInt() : null);
    final defSec = widget.deficitSeconds;
    final unschedSec = widget.unscheduledSeconds;
    final summary = <String>[
      if (reqSec != null && reqSec > 0)
        'Cần ${_formatExactDuration(reqSec)}'
      else if (widget.requiredMinutes != null && widget.requiredMinutes! > 0)
        'Cần ${widget.requiredMinutes} phút',
      if (availSec != null && availSec >= 0)
        'Rảnh ${_formatExactDuration(availSec)}'
      else if (available != null)
        'Rảnh $available phút',
      if (defSec != null && defSec > 0)
        'Thiếu ${_formatExactDuration(defSec)}'
      else if (defSec == null && deficit != null && deficit > 0)
        'Thiếu $deficit phút'
      else if (unschedSec != null && unschedSec > 0)
        'Chưa xếp ${_formatExactDuration(unschedSec)}',
    ];
    final primaryReason = widget.blockingReasons
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .firstOrNull ??
        widget.breakdownSummaryLines
            .map((e) => e.trim())
            .where((e) {
              final lower = e.toLowerCase();
              return lower.contains('thiếu') ||
                  lower.contains('chưa xếp') ||
                  lower.contains('chuyển tiếp') ||
                  lower.contains('chia vụn') ||
                  lower.contains('vượt quá');
            })
            .firstOrNull;
    final availabilityHints = [
      if (dailyExtra != null && dailyExtra > 0)
        'Thêm khoảng $dailyExtra phút rảnh/ngày',
      if (defSec != null && defSec > 0)
        'Tổng thiếu ${_formatExactDuration(defSec)}'
      else if (defSec == null && deficit != null && deficit > 0)
        'Tổng thiếu $deficit phút'
      else if (unschedSec != null && unschedSec > 0)
        'Chưa xếp ${_formatExactDuration(unschedSec)} · Mở khung dài hơn',
    ];
    final keepSubtitle = widget.canConfirmPartial
        ? (widget.scheduledSessionCount > 0
            ? 'Chốt trước ${widget.scheduledSessionCount} phiên đã xếp được'
            : 'Chốt trước các phiên đã xếp được')
        : 'Giữ phương án hiện tại để điều chỉnh sau';
    final options = [
      (
        FeasibilityAdjustment.deadline,
        'Nới hạn chót',
        deadlineHints.isEmpty ? null : deadlineHints.join('\n'),
        Icons.event_repeat_rounded,
      ),
      (
        FeasibilityAdjustment.availability,
        'Bổ sung giờ rảnh',
        availabilityHints.isEmpty
            ? 'Thêm khung giờ trống đủ dài trước hạn'
            : availabilityHints.join(' · '),
        Icons.access_time_rounded,
      ),
      (
        FeasibilityAdjustment.scope,
        'Giảm phạm vi',
        widget.unscheduledStepTitles.isEmpty
            ? 'Rút gọn khối lượng công việc'
            : 'Chưa xếp đủ lịch cho ${widget.unscheduledStepTitles.join(', ')}',
        Icons.tune_rounded,
      ),
      (
        FeasibilityAdjustment.keepCurrent,
        _keepCurrentLabel,
        keepSubtitle,
        Icons.bookmark_outline_rounded,
      ),
    ];

    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: const MelbelAppBar(
          title: 'Điều chỉnh kế hoạch',
          showBack: true,
          showAccountAction: false,
          showTitleRays: false,
        ),
        bottomNavigationBar: SafeArea(
          top: false,
          child: Padding(
            padding: MelbelLayout.pageInsets(context, top: 8, bottom: 16),
            child: PrimaryCta(
              label: _ctaLabel,
              icon: Icons.arrow_forward_rounded,
              onPressed: () => Navigator.pop(context, _choice),
            ),
          ),
        ),
        body: SafeArea(
          top: false,
          child: ListView(
            padding: MelbelLayout.pageInsets(context,
                top: MelbelMetrics.pageTop, bottom: 24),
            children: [
              if (summary.isNotEmpty || primaryReason != null) ...[
                MelbelCard(
                  key: const ValueKey('feasibility-rationale-card'),
                  tone: MelbelCardTone.amber,
                  elevated: false,
                  borderRadius: MelbelMetrics.miniCardRadius,
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (summary.isNotEmpty)
                        Text(
                          summary.join(' · '),
                          style: Theme.of(context).textTheme.titleSmall?.copyWith(
                            color: context.melbel.onAmberSoft,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      if (primaryReason != null) ...[
                        if (summary.isNotEmpty) const SizedBox(height: 6),
                        Text(
                          primaryReason,
                          key: const ValueKey('feasibility-blocking-reason'),
                          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: context.melbel.onAmberSoft,
                            height: 1.4,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 12),
              ],
              const MelbelSectionHeader('Chọn cách điều chỉnh'),
              for (final (option, label, subtitle, icon) in options) ...[
                Column(
                  key: ValueKey('feasibility-${option.name}'),
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _buildOptionRow(
                      context,
                      option: option,
                      label: label,
                      subtitle: subtitle,
                      icon: icon,
                    ),
                    if (option == FeasibilityAdjustment.deadline &&
                        suggestion != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: PrimaryCta(
                          key: const ValueKey(
                            'feasibility-apply-suggested-deadline',
                          ),
                          label: 'Gợi ý đủ giờ · ${_fullDeadline(suggestion)}',
                          onPressed: () => Navigator.pop(
                            context,
                            FeasibilityAdjustment.applySuggestedDeadline,
                          ),
                        ),
                      ),
                  ],
                ),
                MelbelFlatDivider(indent: option == options.last.$1 ? 0 : 52),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildOptionRow(
    BuildContext context, {
    required FeasibilityAdjustment option,
    required String label,
    required String? subtitle,
    required IconData icon,
  }) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final selected = _choice == option;
    return Material(
      color: selected
          ? palette.sageSoft.withValues(alpha: 0.45)
          : Colors.transparent,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () => setState(() => _choice = option),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 58),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
            child: Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: selected
                        ? palette.sage.withValues(alpha: 0.18)
                        : palette.sageSoft,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(
                    icon,
                    size: 20,
                    color: selected ? palette.sage : palette.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        label,
                        style: textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color:
                              selected ? palette.onSageSoft : palette.onSurface,
                        ),
                      ),
                      if (subtitle != null) ...[
                        const SizedBox(height: 1),
                        Text(
                          subtitle,
                          style: textTheme.bodySmall?.copyWith(
                            color: palette.onSurfaceVariant,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                Icon(
                  selected
                      ? Icons.radio_button_checked_rounded
                      : Icons.radio_button_off_rounded,
                  color: selected ? palette.sage : palette.controlOutline,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ============================================================================
// D-25: THÊM THỜI GIAN HOẶC HẠN MỚI (ADD TIME / NEW DEADLINE SCREEN)
// ============================================================================

class ExtendTimeScreen extends StatefulWidget {
  const ExtendTimeScreen({super.key});

  @override
  State<ExtendTimeScreen> createState() => _ExtendTimeScreenState();
}

class _ExtendTimeScreenState extends State<ExtendTimeScreen> {
  int _selectedOption = 1;

  @override
  Widget build(BuildContext context) {
    final task = context.watch<TaskProvider>();
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    final current = task.deadline;
    final origin = current ?? DateTime.now();
    final options = [
      ('Thêm 1 giờ', origin.add(const Duration(hours: 1))),
      ('Thêm 2 giờ', origin.add(const Duration(hours: 2))),
      ('Thêm 1 ngày', origin.add(const Duration(days: 1))),
    ];
    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: const MelbelAppBar(
          title: 'Thêm thời gian',
          showBack: true,
          showTitleRays: false,
        ),
        body: SafeArea(
          top: false,
          child: ListView(
            padding: MelbelLayout.pageInsets(context,
                top: MelbelMetrics.pageTop, bottom: 28),
            children: [
              const Center(
                  child: MelbelContextScene(
                      art: MelbelContextArt.calendar,
                      width: MelbelMetrics.sceneWidth,
                      height: MelbelMetrics.sceneHeight)),
              Text(task.title.isEmpty ? 'Công việc của bạn' : task.title,
                  style: text.headlineSmall),
              const SizedBox(height: 8),
              Text('Hạn hiện tại · ${task.formatDeadline(current)}',
                  style: text.bodyMedium
                      ?.copyWith(color: palette.onSurfaceVariant)),
              const SizedBox(height: MelbelMetrics.sectionGap),
              const MelbelSectionHeader('Chọn thêm thời gian'),
              MelbelCard(
                  color: MelbelCalmSurface.warmCard(
                    Theme.of(context).brightness == Brightness.dark,
                  ),
                  elevated: false,
                  flatSpecShadow: false,
                  padding: EdgeInsets.zero,
                  child: Column(children: [
                    for (var i = 0; i < options.length; i++) ...[
                      if (i > 0) const MelbelFlatDivider(indent: 16),
                      ListTile(
                        title: Text(options[i].$1),
                        subtitle: Text(task.formatDeadline(options[i].$2)),
                        trailing: Icon(
                            i == _selectedOption
                                ? Icons.radio_button_checked
                                : Icons.radio_button_unchecked,
                            color: palette.accentInk),
                        onTap: () => setState(() => _selectedOption = i),
                      ),
                    ],
                  ])),
              const SizedBox(height: 12),
              Text('Xem lại giờ rảnh và tạo lại phương án trước khi chốt lịch.',
                  style: text.bodyMedium),
              const SizedBox(height: MelbelMetrics.sectionGap),
              PrimaryCta(
                  label: 'Xem lại phương án',
                  icon: Icons.arrow_forward_rounded,
                  onPressed: () =>
                      Navigator.pop(context, options[_selectedOption].$2)),
            ],
          ),
        ),
      ),
    );
  }
}

// ============================================================================
// D-26: PHƯƠNG ÁN CHƯA XÁC NHẬN ĐƯỢC GIỮ NGUYÊN (UNCONFIRMED PLAN KEPT)
// ============================================================================

class UnconfirmedPlanScreen extends StatelessWidget {
  const UnconfirmedPlanScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final task = context.watch<TaskProvider>();
    final candidate = task.candidate;
    final displayTitle = task.title.isEmpty ? 'Công việc' : task.title;
    final sessionCount = candidate?.sessions.length ?? 0;
    final deficit = candidate?.feasibility['deficit_seconds'] as int? ?? 0;
    final unscheduled =
        candidate?.feasibility['unscheduled_seconds'] as int? ?? 0;
    final feasibilityText = candidate == null
        ? 'Chưa có phương án'
        : candidate.isFeasible
            ? 'Có thể xếp lịch'
            : deficit > 0
                ? 'Còn thiếu ${CandidateTiming.label(deficit)} trước hạn — bạn có thể nới hạn hoặc giảm phạm vi sau.'
                : unscheduled > 0
                    ? 'Còn ${CandidateTiming.label(unscheduled)} chưa xếp vào giờ rảnh — lịch chính thức chưa thay đổi.'
                    : 'Chưa thể xếp lịch với giờ rảnh hiện tại';

    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;

    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: const MelbelAppBar(
          title: 'Phương án chưa chốt',
          showBack: true,
          showAccountAction: false,
          showTitleRays: false,
        ),
        bottomNavigationBar: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                PrimaryCta(
                  label: 'Xem lại phương án',
                  icon: Icons.edit_calendar_rounded,
                  onPressed: () => Navigator.pop(context),
                ),
                const SizedBox(height: 10),
                SecondaryCta(
                  label: 'Để sau',
                  height: 50,
                  onPressed: () {
                    MainShellScreen.returnHome(context);
                  },
                ),
              ],
            ),
          ),
        ),
        body: SafeArea(
          top: false,
          child: ListView(
            padding: MelbelLayout.pageInsets(context,
                top: MelbelMetrics.pageTop, bottom: 24),
            children: [
              MelbelCard(
                tone: MelbelCardTone.sage,
                elevated: false,
                flatSpecShadow: false,
                borderRadius: MelbelMetrics.cardRadius,
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                child: Row(
                  children: [
                    Icon(
                      Icons.shield_outlined,
                      size: 20,
                      color: palette.accentInk,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'Chưa ghi vào lịch chính thức · Lịch của bạn vẫn an toàn',
                        style: textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: palette.onSageSoft,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              const MelbelStatusPill(
                label: 'Bản nháp tạm lưu',
                icon: Icons.edit_note_rounded,
                tone: MelbelCardTone.muted,
              ),
              const SizedBox(height: 10),
              Text(
                displayTitle,
                style: textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: palette.onSurface,
                ),
              ),
              const SizedBox(height: 14),
              const MelbelFlatDivider(),
              MelbelFlatRow(
                icon: Icons.pending_actions_outlined,
                iconColor: palette.onSurfaceVariant,
                title: 'Trạng thái',
                subtitle: feasibilityText,
              ),
              const MelbelFlatDivider(indent: 36),
              MelbelFlatRow(
                icon: Icons.timelapse_rounded,
                iconColor: palette.accentInk,
                title: 'Số phiên dự kiến',
                subtitle: '$sessionCount phiên đã đề xuất',
              ),
              const MelbelFlatDivider(indent: 36),
              MelbelFlatRow(
                icon: Icons.flag_outlined,
                iconColor: palette.onSurfaceVariant,
                title: 'Hạn chót',
                subtitle: task.formatDeadline(task.deadline),
              ),
              const MelbelFlatDivider(),
            ],
          ),
        ),
      ),
    );
  }
}

// ============================================================================
// D-27: ĐÃ CHỐT LỊCH THÀNH CÔNG (PLAN LOCKED SCREEN)
// ============================================================================

class PlanLockedScreen extends StatelessWidget {
  const PlanLockedScreen({super.key});

  static ({List<StepModel> steps, List<SessionModel> sessions})
      _effectiveConfirmedParts(
    TaskProvider taskProvider,
    TaskModel? task,
  ) {
    final steps = task?.steps ?? const <StepModel>[];
    final sessions = task?.sessions ?? const <SessionModel>[];
    if (sessions.isNotEmpty) {
      return (steps: steps, sessions: sessions);
    }
    final candidate = taskProvider.candidate;
    if (candidate == null || candidate.sessions.isEmpty) {
      return (steps: steps, sessions: sessions);
    }
    final resolvedSteps = steps.isNotEmpty
        ? steps
        : [
            for (final raw in candidate.steps)
              StepModel.fromJson({
                ...raw,
                if (raw['step_id'] == null && raw['client_step_key'] != null)
                  'step_id': raw['client_step_key'],
                if (raw['task_id'] == null && task != null)
                  'task_id': task.taskId,
              }),
          ];
    final resolvedSessions = [
      for (final raw in candidate.sessions)
        SessionModel.fromJson({
          ...raw,
          if (raw['session_id'] == null && raw['client_session_key'] != null)
            'session_id': raw['client_session_key'],
          if (raw['step_id'] == null && raw['client_step_key'] != null)
            'step_id': raw['client_step_key'],
        }),
    ];
    return (steps: resolvedSteps, sessions: resolvedSessions);
  }

  static Future<void> _startFirstSession(BuildContext context) async {
    final focus = context.read<FocusProvider>();
    if (focus.isActiveRun || focus.hasUnfinishedServerRun) {
      showMelbelSnackBar(
        context,
        'Bạn đang có phiên đang chạy hoặc chờ xác nhận.',
      );
      await Navigator.pushReplacement<void, void>(
        context,
        MaterialPageRoute<void>(builder: (_) => const FocusScreen()),
      );
      return;
    }
    final taskProvider = context.read<TaskProvider>();
    final task = taskProvider.confirmedTask;
    final resolved = _effectiveConfirmedParts(taskProvider, task);
    if (task == null || resolved.sessions.isEmpty) {
      showMelbelSnackBar(context, 'Chưa có phiên đầu tiên trong lịch.');
      return;
    }
    final session = resolved.sessions.first;
    if (session.scheduledStart
        .toLocal()
        .isAfter(DateTime.now().add(const Duration(minutes: 15)))) {
      showMelbelSnackBar(context, 'Chưa tới giờ bắt đầu phiên này.');
      return;
    }
    final matchingSteps =
        resolved.steps.where((step) => step.stepId == session.stepId);
    final step = matchingSteps.isNotEmpty
        ? matchingSteps.first
        : (resolved.steps.isEmpty ? null : resolved.steps.first);
    final focusSession = FocusSessionInfo(
      sessionId: session.sessionId,
      scheduleRevision: session.scheduleRevision,
      isLastSessionOfStep: !resolved.sessions.any((other) =>
          other.stepId == session.stepId &&
          other.status == 'scheduled' &&
          other.scheduledStart.isAfter(session.scheduledStart)),
      taskTitle: TaskProvider.conciseDraftTitle(
        taskProvider.title,
        taskProvider.inputText,
      ),
      stepTitle: step?.title ?? 'Bước hiện tại',
      expectedOutput:
          matchingSteps.isNotEmpty ? matchingSteps.first.expectedOutput : null,
      scheduledStart: session.scheduledStart,
      scheduledEnd: session.scheduledEnd,
      workSeconds: session.workSeconds,
      restSeconds: session.restSeconds,
      microTaskText: session.microTaskText,
      segments: session.segments,
      deadline: taskProvider.deadline,
    );
    await focus.previewSession(focusSession);
    if (!context.mounted) return;
    await Navigator.pushReplacement<void, void>(
      context,
      MaterialPageRoute<void>(builder: (_) => const FocusScreen()),
    );
  }

  @override
  Widget build(BuildContext context) {
    final task = context.watch<TaskProvider>();
    final palette = context.melbel;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final textTheme = Theme.of(context).textTheme;
    final confirmedTask = task.confirmedTask;
    final rawTitle = (confirmedTask?.title ?? task.title).trim();
    final conciseTitle =
        TaskProvider.conciseDraftTitle(rawTitle, task.inputText.trim());
    final displayTitle = conciseTitle.isEmpty ? 'Công việc' : conciseTitle;
    final effectiveParts =
        PlanLockedScreen._effectiveConfirmedParts(task, confirmedTask);
    final confirmedSessions = effectiveParts.sessions;
    final confirmedSteps = effectiveParts.steps;
    final firstSession = confirmedSessions.firstOrNull;
    final firstStep = firstSession == null
        ? confirmedSteps.firstOrNull
        : confirmedSteps
                .where((s) => s.stepId == firstSession.stepId)
                .firstOrNull ??
            confirmedSteps.firstOrNull;
    final firstMinutes = firstSession == null
        ? 0
        : (firstSession.plannedDurationSeconds / 60).ceil();
    final firstMicroTask = firstSession?.microTaskText.trim() ?? '';
    final localizations = MaterialLocalizations.of(context);
    final firstStart = firstSession?.scheduledStart.toLocal();
    final canStartNow = firstSession != null &&
        firstStart != null &&
        !firstStart.isAfter(DateTime.now().add(const Duration(minutes: 15)));
    final deadlineAt =
        task.draft?.summary['time_constraint']?['deadline_at'] as String?;
    final confirmedDeadline = deadlineAt == null
        ? task.formatDeadline(task.deadline)
        : task.formatDeadline(DateTime.tryParse(deadlineAt)?.toLocal());
    final calendarStatus = switch (task.calendarSyncState) {
      'synced' => 'Đã đồng bộ Google Calendar',
      'pending' || 'outbox_queued' => 'Đang chờ đồng bộ lịch',
      'not_integrated' => 'Chưa liên kết lịch để ghi phiên',
      'conflict' => 'Có thay đổi cần xem lại',
      'failed' => 'Đồng bộ chưa thành công',
      _ => 'Chưa có trạng thái đồng bộ',
    };
    final haloColor =
        isDark ? const Color(0xFFA797C4) : const Color(0xFFFFF8E2);

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (MainShellScreen.hasActiveShell) {
          MainShellScreen.returnHome(context);
        } else if (Navigator.of(context).canPop()) {
          Navigator.of(context).pop();
        }
      },
      child: MelbelPageBackdrop(
        showTopCloud: false,
        showBottomClouds: false,
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: const MelbelAppBar(
            title: 'Kế hoạch đã sẵn sàng',
            showBack: false,
            showAccountAction: false,
            showTitleRays: false,
          ),
          bottomNavigationBar: ColoredBox(
            color: Colors.transparent,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                20,
                8,
                20,
                16 + MediaQuery.paddingOf(context).bottom,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  PrimaryCta(
                    label: !canStartNow
                        ? 'Về trang chủ'
                        : firstMinutes > 0
                            ? 'Bắt đầu đếm giờ ${firstMinutes}p ngay bây giờ'
                            : 'Bắt đầu phiên đầu tiên',
                    icon: canStartNow
                        ? Icons.play_arrow_rounded
                        : Icons.notifications_active_outlined,
                    onPressed: !canStartNow
                        ? () => MainShellScreen.returnHome(context)
                        : confirmedSessions.isEmpty
                            ? null
                            : () => _startFirstSession(context),
                  ),
                  const SizedBox(height: 10),
                  SecondaryCta(
                    label: canStartNow
                        ? 'Để sau, nhắc theo cài đặt'
                        : 'Xem phiên sắp tới',
                    icon: canStartNow
                        ? Icons.notifications_active_outlined
                        : Icons.schedule_rounded,
                    height: 50,
                    onPressed: !canStartNow
                        ? (confirmedSessions.isEmpty
                            ? null
                            : () => MainShellScreen.returnHome(context,
                                tabIndex: 1))
                        : () => MainShellScreen.returnHome(context),
                  ),
                ],
              ),
            ),
          ),
          body: SafeArea(
            top: false,
            child: ListView(
              padding: MelbelLayout.pageInsets(context,
                  top: MelbelMetrics.pageTop, bottom: 28),
              children: [
                Row(
                  children: [
                    Container(
                      width: 64,
                      height: 64,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: haloColor,
                      ),
                      alignment: Alignment.center,
                      child: const MelbelMascot(
                        expression: CatExpression.happy,
                        showBackdrop: false,
                        width: 56,
                        height: 50,
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Kế hoạch đã sẵn sàng!',
                            style: textTheme.titleLarge?.copyWith(
                              fontWeight: FontWeight.w700,
                              color: palette.onSurface,
                            ),
                          ),
                          const SizedBox(height: 6),
                          MelbelStatusPill(
                            label: '${confirmedSessions.length} phiên đã xếp',
                            icon: Icons.event_available_rounded,
                            tone: MelbelCardTone.sage,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                MelbelCard(
                  color: MelbelCalmSurface.warmCard(isDark),
                  elevated: false,
                  flatSpecShadow: false,
                  borderRadius: MelbelMetrics.cardRadius,
                  padding: const EdgeInsets.all(MelbelMetrics.cardPadding),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Eyebrow('Phiên đầu tiên'),
                                const SizedBox(height: 4),
                                Text(
                                  firstStep?.title ?? displayTitle,
                                  style: textTheme.titleLarge?.copyWith(
                                    fontWeight: FontWeight.w700,
                                    color: palette.onSurface,
                                  ),
                                ),
                                if (firstStep != null &&
                                    firstStep.title != displayTitle) ...[
                                  const SizedBox(height: 2),
                                  Text(
                                    displayTitle,
                                    style: textTheme.bodySmall?.copyWith(
                                      color: palette.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(width: 12),
                          Container(
                            width: 40,
                            height: 40,
                            decoration: BoxDecoration(
                              color: palette.successSoft,
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: Icon(
                              Icons.event_available_rounded,
                              size: 20,
                              color: palette.successInk,
                            ),
                          ),
                        ],
                      ),
                      if (firstMicroTask.isNotEmpty) ...[
                        const SizedBox(height: 14),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                            color:
                                isDark ? palette.sageSoft : palette.amberSoft,
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                Icons.rocket_launch_outlined,
                                size: 18,
                                color: isDark ? palette.sage : palette.amber,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  'Khởi động 2p: $firstMicroTask',
                                  style: textTheme.bodySmall?.copyWith(
                                    fontWeight: FontWeight.w600,
                                    color: isDark
                                        ? palette.onSageSoft
                                        : palette.onAmberSoft,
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
                const MelbelSectionHeader('Chi tiết lịch'),
                MelbelFlatRow(
                  icon: Icons.play_circle_outline_rounded,
                  iconColor: palette.sage,
                  title: 'Bắt đầu phiên đầu tiên',
                  subtitle: firstStart == null
                      ? 'Chưa có giờ'
                      : '${firstStart.day.toString().padLeft(2, '0')}/${firstStart.month.toString().padLeft(2, '0')} ${firstStart.hour.toString().padLeft(2, '0')}:${firstStart.minute.toString().padLeft(2, '0')}',
                ),
                const MelbelFlatDivider(indent: 36),
                MelbelFlatRow(
                  icon: Icons.cloud_done_outlined,
                  iconColor: palette.sage,
                  title: 'Google Calendar',
                  subtitle: calendarStatus,
                ),
                if (task.canRefreshCalendarSync)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Padding(
                      padding: const EdgeInsets.only(left: 28, bottom: 4),
                      child: TextButton.icon(
                        icon: const Icon(Icons.sync_rounded, size: 18),
                        label: Text(task.isApiBusy
                            ? 'Đang cập nhật…'
                            : 'Cập nhật đồng bộ'),
                        onPressed: task.isApiBusy
                            ? null
                            : () async {
                                try {
                                  await task.refreshCalendarSync();
                                } catch (_) {
                                  if (!context.mounted) return;
                                  showMelbelSnackBar(
                                    context,
                                    'Chưa cập nhật được trạng thái lịch.',
                                  );
                                }
                              },
                      ),
                    ),
                  ),
                const MelbelFlatDivider(indent: 36),
                MelbelFlatRow(
                  icon: Icons.flag_outlined,
                  iconColor: palette.onSurfaceVariant,
                  title: 'Hạn chót',
                  subtitle: confirmedDeadline,
                ),
                const MelbelFlatDivider(),
                if (confirmedSessions.isNotEmpty)
                  MelbelDisclosure(
                    boxed: false,
                    icon: Icons.calendar_month_outlined,
                    title: 'Xem lịch ${confirmedSessions.length} phiên đã chốt',
                    children: [
                      for (var i = 0; i < confirmedSessions.length; i++) ...[
                        if (i > 0) const MelbelFlatDivider(indent: 36),
                        MelbelFlatRow(
                          icon: Icons.event_available_outlined,
                          iconColor: palette.accentInk,
                          title: localizations.formatShortDate(
                            confirmedSessions[i].scheduledStart.toLocal(),
                          ),
                          subtitle:
                              '${localizations.formatTimeOfDay(TimeOfDay.fromDateTime(confirmedSessions[i].scheduledStart.toLocal()), alwaysUse24HourFormat: true)} – '
                              '${localizations.formatTimeOfDay(TimeOfDay.fromDateTime(confirmedSessions[i].scheduledEnd.toLocal()), alwaysUse24HourFormat: true)}',
                        ),
                      ],
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ============================================================================
// D-28: LỖI AI / PHƯƠNG ÁN DỰ PHÒNG (AI ERROR FALLBACK SCREEN)
// ============================================================================

class AiFallbackScreen extends StatelessWidget {
  const AiFallbackScreen({super.key});

  Future<void> _requestFallback(BuildContext context) async {
    final task = context.read<TaskProvider>();
    try {
      await task.generateCandidateOnBackend();
      if (!context.mounted) return;
      CandidateReviewScreen.prefetchVoice(context);
      await Navigator.push(
        context,
        MaterialPageRoute<void>(builder: (_) => const CandidateReviewScreen()),
      );
    } catch (error) {
      if (context.mounted) {
        showMelbelSnackBar(
          context,
          'Chưa tạo được phương án dự phòng: $error',
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final task = context.watch<TaskProvider>();
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: const MelbelAppBar(
          title: 'Phương án dự phòng',
          showBack: true,
          showTitleRays: false,
        ),
        body: SafeArea(
          top: false,
          child: ListView(
            padding: MelbelLayout.pageInsets(context,
                top: MelbelMetrics.pageTop, bottom: 24),
            children: [
              const Center(
                  child: MelbelContextScene(
                      art: MelbelContextArt.book,
                      width: MelbelMetrics.sceneWidth,
                      height: MelbelMetrics.sceneHeight,
                      expression: CatExpression.sleepy)),
              const SizedBox(height: MelbelMetrics.sectionGap),
              Text('Mình thử một cách khác nhé',
                  textAlign: TextAlign.center, style: text.headlineSmall),
              const SizedBox(height: 8),
              Text('Tạo lại phương án để xem các bước và giờ làm phù hợp.',
                  textAlign: TextAlign.center, style: text.bodyMedium),
              const SizedBox(height: 28),
              MelbelCard(
                  color: MelbelCalmSurface.warmCard(isDark),
                  elevated: false,
                  flatSpecShadow: false,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                          task.title.isEmpty ? 'Công việc của bạn' : task.title,
                          style: text.titleMedium),
                      const SizedBox(height: 12),
                      Text('Hạn chót · ${task.formatDeadline(task.deadline)}',
                          style: text.bodyMedium
                              ?.copyWith(color: palette.onSurfaceVariant)),
                      const SizedBox(height: 8),
                      Text(task.availabilitySummary, style: text.bodyMedium),
                    ],
                  )),
              const SizedBox(height: MelbelMetrics.sectionGap),
              PrimaryCta(
                  label: task.isApiBusy
                      ? 'Đang tạo phương án…'
                      : 'Tạo phương án dự phòng',
                  icon: Icons.auto_awesome_rounded,
                  onPressed:
                      task.isApiBusy ? null : () => _requestFallback(context)),
              const SizedBox(height: 10),
              SecondaryCta(
                  label: 'Tự chỉnh tay',
                  onPressed: () => Navigator.pop(context)),
            ],
          ),
        ),
      ),
    );
  }
}

// ============================================================================
// D-29: NHẮC TRƯỚC PHIÊN (PRE-SESSION REMINDER SCREEN)
// ============================================================================

class SessionReminderScreen extends StatelessWidget {
  const SessionReminderScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final task = context.watch<TaskProvider>();
    final session = task.confirmedTask?.sessions.firstOrNull;
    final step = task.confirmedTask?.steps
        .where((step) => step.stepId == session?.stepId)
        .firstOrNull;
    final text = Theme.of(context).textTheme;
    final palette = context.melbel;
    final locale = MaterialLocalizations.of(context);
    String format(DateTime value) =>
        '${locale.formatShortDate(value.toLocal())} · '
        '${locale.formatTimeOfDay(TimeOfDay.fromDateTime(value.toLocal()), alwaysUse24HourFormat: true)}';
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: const MelbelAppBar(
          title: 'Chuẩn bị phiên',
          showBack: true,
          showTitleRays: false,
        ),
        body: SafeArea(
          top: false,
          child: ListView(
            padding: MelbelLayout.pageInsets(context,
                top: MelbelMetrics.pageTop, bottom: 28),
            children: [
              const Center(
                  child: MelbelContextScene(
                      art: MelbelContextArt.calendar,
                      width: MelbelMetrics.sceneWidth,
                      height: MelbelMetrics.sceneHeight)),
              const SizedBox(height: MelbelMetrics.sectionGap),
              Text(
                  session == null
                      ? 'Chưa có phiên đã chốt'
                      : 'Sắp đến phiên làm việc',
                  textAlign: TextAlign.center,
                  style: text.headlineSmall),
              const SizedBox(height: MelbelMetrics.sectionGap),
              MelbelCard(
                  color: MelbelCalmSurface.warmCard(isDark),
                  elevated: false,
                  flatSpecShadow: false,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(step?.title ?? task.title, style: text.titleLarge),
                      const SizedBox(height: 12),
                      Text('Hạn chót · ${task.formatDeadline(task.deadline)}'),
                      if (session != null) ...[
                        const Divider(height: 24),
                        Text('Bắt đầu · ${format(session.scheduledStart)}'),
                        const SizedBox(height: 6),
                        Text('Kết thúc · ${format(session.scheduledEnd)}'),
                        const SizedBox(height: 12),
                        Text('Khởi động 2 phút · ${session.microTaskText}',
                            style: text.bodyMedium
                                ?.copyWith(color: palette.onSurfaceVariant)),
                      ],
                    ],
                  )),
              const SizedBox(height: MelbelMetrics.sectionGap),
              PrimaryCta(
                  label: session == null
                      ? 'Xem kế hoạch'
                      : 'Mở phiên · ${(session.plannedDurationSeconds / 60).ceil()} phút',
                  icon: Icons.play_arrow_rounded,
                  onPressed: session == null
                      ? () => _open(context, const PlanOverviewScreen())
                      : () => PlanLockedScreen._startFirstSession(context)),
              const SizedBox(height: 10),
              SecondaryCta(
                  label: 'Để sau',
                  onPressed: () => MainShellScreen.returnHome(context)),
              const SizedBox(height: 12),
              TextButton.icon(
                  onPressed: () => _open(context, const PlanOverviewScreen()),
                  icon: const Icon(Icons.event_repeat_rounded),
                  label: const Text('Xem và điều chỉnh kế hoạch')),
              MelbelDisclosure(
                boxed: false,
                title: 'Lựa chọn khác',
                children: [
                  TextButton.icon(
                      icon: const Icon(Icons.snooze_outlined),
                      label: const Text('Nghỉ thêm 5 phút'),
                      onPressed: () => showMelbelSnackBar(
                            context,
                            'Bạn có thể nghỉ thêm 5 phút rồi quay lại mở phiên. Lịch chưa thay đổi.',
                          )),
                  TextButton.icon(
                      onPressed: () =>
                          _open(context, const LockScreenPreview()),
                      icon: const Icon(Icons.lock_clock_outlined),
                      label: const Text('Xem thử thông báo màn hình khóa')),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ============================================================================
// D-30: THÔNG BÁO MÀN HÌNH KHÓA (LOCK SCREEN NOTIFICATIONS PREVIEW)
// ============================================================================

class LockScreenPreview extends StatefulWidget {
  const LockScreenPreview({super.key});

  @override
  State<LockScreenPreview> createState() => _LockScreenPreviewState();
}

class _LockScreenPreviewState extends State<LockScreenPreview> {
  bool _flashlightOn = false;

  void _previewFeedback(String action) {
    showMelbelSnackBar(context, 'Xem thử thao tác: $action');
  }

  @override
  Widget build(BuildContext context) {
    final task = context.watch<TaskProvider>();
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    final now = DateTime.now();
    final locale = MaterialLocalizations.of(context);
    final session = task.confirmedTask?.sessions.firstOrNull;
    final workMinutes =
        session == null ? null : (session.plannedDurationSeconds / 60).ceil();
    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: const MelbelAppBar(
            title: 'Xem thử thông báo',
            showBack: true,
            showTitleRays: false,
            showGlobalActions: false),
        body: SafeArea(
          top: false,
          child: ListView(
            padding: MelbelLayout.pageInsets(context,
                top: MelbelMetrics.pageTop, bottom: 24),
            children: [
              Center(
                  child: Text(
                      locale.formatTimeOfDay(TimeOfDay.fromDateTime(now),
                          alwaysUse24HourFormat: true),
                      style: text.displayLarge)),
              Center(
                  child:
                      Text(locale.formatFullDate(now), style: text.bodyMedium)),
              const SizedBox(height: MelbelMetrics.sectionGap),
              _notificationCard(
                  title: 'Sắp đến phiên tập trung',
                  body: task.title.isEmpty
                      ? 'Công việc sẽ hiện tại đây.'
                      : '${task.title}\nHạn chót · ${task.formatDeadline(task.deadline)}',
                  timeAgo: 'Thông báo nhắc phiên',
                  btn1Text: workMinutes == null
                      ? 'Mở phiên'
                      : 'Bắt đầu $workMinutes phút',
                  btn2Text: 'Nhắc lại sau 5 phút',
                  onBtn1: () => _previewFeedback('Bắt đầu phiên'),
                  onBtn2: () => _previewFeedback('Nhắc lại sau 5 phút')),
              const SizedBox(height: 16),
              _notificationCard(
                  title: 'Hết phiên, bạn làm đến đâu rồi?',
                  body:
                      'Mở ứng dụng để ghi nhận kết quả và chọn bước tiếp theo.',
                  timeAgo: 'Thông báo cuối phiên',
                  btn1Text: 'Nghỉ giải lao',
                  btn2Text: 'Ghi nhận kết quả',
                  onBtn1: () => _previewFeedback('Nghỉ giải lao'),
                  onBtn2: () => _previewFeedback('Ghi nhận kết quả')),
              const SizedBox(height: MelbelMetrics.sectionGap),
              Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                IconButton.filledTonal(
                    tooltip: 'Đèn pin trong bản xem trước',
                    isSelected: _flashlightOn,
                    onPressed: () =>
                        setState(() => _flashlightOn = !_flashlightOn),
                    icon: Icon(Icons.flashlight_on_outlined,
                        color: _flashlightOn
                            ? palette.accentInk
                            : palette.onSurfaceVariant)),
                Icon(Icons.photo_camera_outlined,
                    color: palette.onSurfaceVariant),
              ]),
            ],
          ),
        ),
      ),
    );
  }

  Widget _notificationCard({
    required String title,
    required String body,
    required String timeAgo,
    required String btn1Text,
    required String btn2Text,
    required VoidCallback onBtn1,
    required VoidCallback onBtn2,
  }) {
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return MelbelCard(
        color: MelbelCalmSurface.warmCard(isDark),
        elevated: false,
        flatSpecShadow: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              Icon(Icons.pets_rounded, color: palette.accentInk, size: 20),
              const SizedBox(width: 10),
              Expanded(
                  child: Text('ProPlan VA · $timeAgo', style: text.bodySmall)),
            ]),
            const SizedBox(height: 12),
            Text(title, style: text.titleMedium),
            const SizedBox(height: 6),
            Text(body, style: text.bodyMedium),
            const Divider(height: 24),
            Wrap(spacing: 8, runSpacing: 4, children: [
              TextButton(onPressed: onBtn1, child: Text(btn1Text)),
              TextButton(onPressed: onBtn2, child: Text(btn2Text)),
            ]),
          ],
        ));
  }
}
