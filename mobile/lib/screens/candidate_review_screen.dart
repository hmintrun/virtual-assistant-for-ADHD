import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/api_client.dart';
import '../core/responsive_layout.dart';
import '../core/theme.dart';
import '../models/planning_models.dart';
import '../providers/task_provider.dart';
import '../services/auth_service.dart';
import '../services/plan_voice_summary.dart';
import '../services/pre_session_reminder_sync.dart';
import '../services/voice_playback_service.dart';
import '../widgets/calendar_fallback.dart';
import '../widgets/melbel_ui.dart';
import 'task_summary_screen.dart';
import 'uf2_screens.dart'
    show
        DecompositionChoiceScreen,
        FeasibilityAdjustment,
        FeasibilityScreen,
        PlanLockedScreen,
        UnconfirmedPlanScreen,
        VoiceAssistantModal,
        showMelbelExtendDeadlineSheet;

/// Đọc to lời Melbel. Tách interface để test thay bằng bản giả (không phát tiếng).
abstract class PlanSpeaker {
  Future<void> speak(String text);
  Future<void> stop();

  /// Tải sẵn audio vào cache (không phát) để lúc mở màn đọc được ngay.
  Future<void> prefetch(String text);
}

/// Mặc định: Edge-TTS qua Backend, quá 2,5s thì đọc bằng `flutter_tts` trên máy.
class VoicePlaybackPlanSpeaker implements PlanSpeaker {
  VoicePlaybackPlanSpeaker._()
      : _voice =
            VoicePlaybackService(cache: kIsWeb ? MemoryTtsAudioCache() : null);

  /// Dùng chung 1 instance: request tải sẵn đang chạy được màn duyệt dùng lại
  /// (không gọi Backend 2 lần) và cache bộ nhớ trên web không bị mất.
  static final VoicePlaybackPlanSpeaker shared = VoicePlaybackPlanSpeaker._();

  final VoicePlaybackService _voice;

  @override
  Future<void> speak(String text) async {
    await _voice.speakText(text);
  }

  @override
  Future<void> prefetch(String text) async {
    await _voice.prefetchText(text);
  }

  @override
  Future<void> stop() => _voice.stop();
}

class CandidateReviewScreen extends StatefulWidget {
  const CandidateReviewScreen({super.key, this.speaker});

  /// null → [defaultSpeaker] (Edge-TTS dùng chung).
  final PlanSpeaker? speaker;

  /// Bộ đọc mặc định; test thay bằng bản giả để không phát tiếng / gọi mạng.
  @visibleForTesting
  static PlanSpeaker? debugDefaultSpeaker;

  static PlanSpeaker get defaultSpeaker =>
      debugDefaultSpeaker ?? VoicePlaybackPlanSpeaker.shared;

  /// Gọi ngay sau khi AI trả phương án, TRƯỚC khi chuyển sang màn duyệt:
  /// tải sẵn audio lời Melbel trong lúc màn hình đang chuyển cảnh.
  static void prefetchVoice(BuildContext context) {
    final task = Provider.of<TaskProvider>(context, listen: false);
    final candidate = task.candidate;
    if (candidate == null) return;
    final speech =
        speechFor(task, candidate, displayName: displayNameOf(context));
    unawaited(defaultSpeaker.prefetch(speech).catchError((_) {}));
  }

  static String? displayNameOf(BuildContext context) {
    try {
      return Provider.of<AuthService?>(context, listen: false)
          ?.user?['display_name'] as String?;
    } catch (_) {
      return null; // Không có AuthService (test/web demo) → gọi "bạn".
    }
  }

  static bool hasPastSession(PlanCandidateModel candidate, DateTime now) =>
      candidate.sessions.any((session) {
        final value =
            DateTime.tryParse(session['scheduled_start'] as String? ?? '');
        return value == null || !value.isAfter(now);
      });

  /// Lời Melbel cho [candidate] — dùng chung cho bong bóng, đọc to và tải sẵn.
  static String speechFor(
    TaskProvider task,
    PlanCandidateModel candidate, {
    String? displayName,
    DateTime? now,
  }) {
    final clock = now ?? DateTime.now();
    final deficitSeconds = candidate.feasibility['deficit_seconds'] as int?;
    DateTime? startOf(Map<String, dynamic> step) {
      final starts = candidate.sessions
          .where((s) => s['client_step_key'] == step['client_step_key'])
          .map((s) => DateTime.tryParse(s['scheduled_start'] as String? ?? '')
              ?.toLocal())
          .whereType<DateTime>()
          .toList()
        ..sort();
      return starts.firstOrNull;
    }

    return PlanVoiceSummary.build(
      displayName: displayName,
      taskTitle: task.title.isEmpty ? 'Công việc' : task.title,
      steps: [
        for (final step in candidate.steps)
          (title: step['title'] as String? ?? '', start: startOf(step)),
      ],
      deadline: task.deadline,
      feasible: candidate.isFeasible && !hasPastSession(candidate, clock),
      deficitMinutes:
          deficitSeconds == null ? null : (deficitSeconds / 60).ceil(),
      now: clock,
    );
  }

  @override
  State<CandidateReviewScreen> createState() => _CandidateReviewScreenState();
}

class _CandidateReviewScreenState extends State<CandidateReviewScreen>
    with WidgetsBindingObserver {
  PlanSpeaker? _speaker;
  bool _speaking = false;
  int _speakTurn = 0;
  final Set<int> _expandedSteps = {};

  PlanSpeaker get _voice =>
      _speaker ??= widget.speaker ?? CandidateReviewScreen.defaultSpeaker;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    final speaker = _speaker;
    if (speaker != null) unawaited(speaker.stop().catchError((_) {}));
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) unawaited(_stopSpeaking());
  }

  Future<void> _speak(String text) async {
    final turn = ++_speakTurn;
    if (mounted) setState(() => _speaking = true);
    try {
      await _voice.speak(text);
    } catch (_) {
      // Không đọc được thì vẫn còn chữ trong bong bóng.
    } finally {
      if (mounted && turn == _speakTurn) setState(() => _speaking = false);
    }
  }

  Future<void> _stopSpeaking() async {
    _speakTurn++;
    if (_speaking && mounted) setState(() => _speaking = false);
    final speaker = _speaker;
    if (speaker == null) return;
    try {
      await speaker.stop();
    } catch (_) {}
  }

  /// Phương án vừa tạo/tính lại → tự đọc to đúng 1 lần (sau khung hình đầu).
  void _announceIfFresh(TaskProvider task, String speech) {
    final candidate = task.candidate;
    if (candidate == null || !task.takeCandidateAnnouncement(candidate)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_speak(speech));
    });
  }

  static DateTime? _start(Map<String, dynamic> session) =>
      DateTime.tryParse(session['scheduled_start'] as String? ?? '')?.toLocal();

  static String _lowerFirst(String text) =>
      text.isEmpty ? text : text[0].toLowerCase() + text.substring(1);

  static String _clock(DateTime time) =>
      '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';

  static String _shortSlot(DateTime time, DateTime now) {
    final sameDay =
        time.year == now.year && time.month == now.month && time.day == now.day;
    return sameDay
        ? _clock(time)
        : '${time.day.toString().padLeft(2, '0')}/${time.month.toString().padLeft(2, '0')} ${_clock(time)}';
  }

  @override
  Widget build(BuildContext context) {
    final task = context.watch<TaskProvider>();
    final candidate = task.candidate;
    if (candidate == null) {
      return MelbelPageBackdrop(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: const MelbelAppBar(title: 'Kế hoạch', showBack: true),
          body: SafeArea(
              child: ListView(
            padding: MelbelLayout.pageInsets(context,
                top: MelbelMetrics.pageTop, bottom: 28),
            children: [
              const Center(
                  child: MelbelMascot(expression: CatExpression.sleepy)),
              const SizedBox(height: MelbelMetrics.sectionGap),
              Text(task.apiError ?? 'Chưa có phương án cho công việc này.',
                  textAlign: TextAlign.center),
              const SizedBox(height: MelbelMetrics.sectionGap),
              SecondaryCta(
                  label: 'Quay lại bản nháp',
                  onPressed: () => Navigator.maybePop(context)),
            ],
          )),
        ),
      );
    }
    final now = DateTime.now();
    final feasibility = candidate.feasibility;
    final deficitSeconds = feasibility['deficit_seconds'] as int?;
    final scheduledKeys =
        candidate.sessions.map((session) => session['client_step_key']).toSet();
    final unscheduledKeys =
        (feasibility['unscheduled_step_keys'] as List?)?.toSet() ?? const {};
    final stepsWithoutFullSchedule = candidate.steps
        .where((step) =>
            !scheduledKeys.contains(step['client_step_key']) ||
            unscheduledKeys.contains(step['client_step_key']))
        .map((step) => step['title'])
        .whereType<String>()
        .toList();
    final unexpandedScope = candidate.unexpandedScope?.trim() ?? '';
    final hasRemainder =
        unexpandedScope.isNotEmpty || stepsWithoutFullSchedule.isNotEmpty;
    final hasPastSession = CandidateReviewScreen.hasPastSession(candidate, now);
    final canConfirm =
        candidate.isFeasible && !hasPastSession && !task.isApiBusy;
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;

    final totalWorkMinutes = _minutes(candidate.sessions
        .fold<int>(0, (sum, s) => sum + ((s['work_seconds'] as int?) ?? 0)));
    final speech = CandidateReviewScreen.speechFor(
      task,
      candidate,
      displayName: CandidateReviewScreen.displayNameOf(context),
      now: now,
    );
    _announceIfFresh(task, speech);

    Iterable<Map<String, dynamic>> sessionsOf(Map<String, dynamic> step) =>
        candidate.sessions
            .where((s) => s['client_step_key'] == step['client_step_key']);

    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: const MelbelAppBar(
          title: 'Kế hoạch đề xuất',
          showBack: true,
          showAccountAction: false,
          showTitleRays: false,
        ),
        bottomNavigationBar: _decisionBar(
          context,
          task: task,
          canConfirm: canConfirm,
          feasible: candidate.isFeasible,
          hasRemainder: hasRemainder,
          hasSteps: candidate.steps.isNotEmpty,
          deficitSeconds: deficitSeconds,
        ),
        body: SafeArea(
          bottom: false,
          child: ListView(
            padding: MelbelLayout.pageInsets(context,
                top: MelbelMetrics.pageTop, bottom: 16),
            children: [
              const PlanningStageHeader(
                step: 3,
                label: 'Xem phương án',
              ),
              const SizedBox(height: 12),
              MelbelEntrance(
                child: MelbelChatBlock(
                  key: const ValueKey('plan-voice-bubble'),
                  expression: candidate.isFeasible
                      ? CatExpression.happy
                      : CatExpression.neutral,
                  tone: candidate.isFeasible && !hasPastSession
                      ? MelbelCardTone.sage
                      : MelbelCardTone.amber,
                  // Chỉ 1 câu ngắn; chi tiết do Melbel đọc + danh sách bước bên dưới.
                  message: 'Mình chia xong rồi nè',
                  footnote: candidate.reviewRevision > 1
                      ? 'Đã tính lại theo thay đổi mới nhất'
                      : null,
                  mascotWidth: 64,
                  mascotHeight: 58,
                ),
              ),
              const SizedBox(height: 8),
              // Hàng thông tin + nút loa nằm NGOÀI bong bóng → bong bóng rộng,
              // danh sách bước lên được màn hình đầu tiên.
              Row(
                children: [
                  Expanded(
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        MelbelStatusPill(
                          label:
                              'Hạn ${_lowerFirst(task.formatDeadline(task.deadline))}',
                          icon: Icons.flag_outlined,
                          tone: MelbelCardTone.muted,
                        ),
                        if (candidate.sessions.isNotEmpty)
                          MelbelStatusPill(
                            label:
                                '${candidate.sessions.length} phiên · ${totalWorkMinutes}p',
                            icon: Icons.schedule_rounded,
                            tone: MelbelCardTone.muted,
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 6),
                  IconButton.filledTonal(
                    key: const ValueKey('plan-voice-toggle'),
                    tooltip: _speaking ? 'Dừng đọc' : 'Nghe Melbel đọc',
                    constraints:
                        const BoxConstraints(minWidth: 48, minHeight: 48),
                    onPressed: () => _speaking
                        ? unawaited(_stopSpeaking())
                        : unawaited(_speak(speech)),
                    icon: Icon(_speaking
                        ? Icons.stop_rounded
                        : Icons.volume_up_rounded),
                  ),
                ],
              ),
              if (candidate.stale || hasPastSession) ...[
                const SizedBox(height: 10),
                MelbelCard(
                  tone: MelbelCardTone.amber,
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    candidate.stale
                        ? 'Thông tin vừa đổi · Bấm "Sửa một chút" để tạo lại.'
                        : 'Có phiên đã qua giờ · Bấm "Sửa một chút" để xếp lại.',
                    style: textTheme.bodyMedium?.copyWith(
                      color: palette.onAmberSoft,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 14),
              if (candidate.steps.isNotEmpty) ...[
                Eyebrow('${candidate.steps.length} bước của bạn'),
                const SizedBox(height: 8),
                for (var i = 0; i < candidate.steps.length; i++)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: _stepRow(
                      context,
                      candidate.steps[i],
                      i,
                      sessionsOf(candidate.steps[i]),
                      now,
                    ),
                  ),
              ] else
                for (final session in candidate.sessions)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: _sessionCard(context, session),
                  ),
              if (hasRemainder) ...[
                const SizedBox(height: 4),
                MelbelCard(
                  padding: const EdgeInsets.all(14),
                  tone: MelbelCardTone.amber,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Phần chưa có lịch',
                        style: textTheme.titleSmall?.copyWith(
                          color: palette.onAmberSoft,
                        ),
                      ),
                      const SizedBox(height: 6),
                      if (unexpandedScope.isNotEmpty)
                        Text(
                          'Chưa chia thành bước: $unexpandedScope',
                          style: textTheme.bodyMedium?.copyWith(
                            color: palette.onAmberSoft,
                          ),
                        ),
                      if (stepsWithoutFullSchedule.isNotEmpty)
                        Text(
                          'Bước chưa xếp đủ: ${stepsWithoutFullSchedule.join(', ')}',
                          style: textTheme.bodyMedium?.copyWith(
                            color: palette.onAmberSoft,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
              if (candidate.isPartiallyDecomposed) ...[
                const SizedBox(height: 4),
                Text(
                  'Phần dư sẽ chia tiếp sau.',
                  style: textTheme.bodySmall?.copyWith(
                    color: palette.onSurfaceVariant,
                  ),
                ),
              ],
              if (task.apiError != null) ...[
                const SizedBox(height: 12),
                MelbelCard(
                  tone: MelbelCardTone.amber,
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    task.apiError!,
                    style: textTheme.bodySmall?.copyWith(
                      color: palette.onAmberSoft,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// Thanh quyết định ghim đáy: 1 nút chính + 2 nút phụ, luôn thấy không cần cuộn.
  Widget _decisionBar(
    BuildContext context, {
    required TaskProvider task,
    required bool canConfirm,
    required bool feasible,
    required bool hasRemainder,
    required bool hasSteps,
    required int? deficitSeconds,
  }) {
    final palette = context.melbel;
    final busy = task.isApiBusy;
    final String primaryLabel;
    final IconData primaryIcon;
    final VoidCallback? primaryAction;
    if (!feasible) {
      primaryLabel = busy ? 'Đang tính lại…' : 'Nới hạn hoặc thêm giờ rảnh';
      primaryIcon = Icons.edit_calendar_outlined;
      primaryAction = busy
          ? null
          : () {
              unawaited(_stopSpeaking());
              _openFeasibility(context, deficitSeconds);
            };
    } else {
      primaryLabel = busy
          ? 'Đang xác nhận…'
          : hasRemainder
              ? 'Ổn rồi, chốt phần đã xếp lịch'
              : 'Ổn rồi, chốt kế hoạch';
      primaryIcon =
          busy ? Icons.hourglass_top_rounded : Icons.check_circle_rounded;
      primaryAction = canConfirm
          ? () {
              unawaited(_stopSpeaking());
              _confirm(context);
            }
          : null;
    }
    return Material(
      color: palette.surface,
      elevation: 6,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: MelbelLayout.pageInsets(context, top: 10, bottom: 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              PrimaryCta(
                key: const ValueKey('plan-primary-action'),
                label: primaryLabel,
                icon: primaryIcon,
                onPressed: primaryAction,
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: SecondaryCta(
                      key: const ValueKey('plan-customize'),
                      label: 'Sửa một chút',
                      icon: Icons.edit_outlined,
                      height: 48,
                      onPressed: busy
                          ? null
                          : () {
                              unawaited(_stopSpeaking());
                              _openCustomizeSheet(context, hasSteps: hasSteps);
                            },
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: SecondaryCta(
                      key: const ValueKey('plan-later'),
                      label: 'Để sau',
                      icon: Icons.schedule_outlined,
                      height: 48,
                      onPressed: busy
                          ? null
                          : () {
                              unawaited(_stopSpeaking());
                              task.savePlanForLater();
                              Navigator.push(
                                context,
                                MaterialPageRoute<void>(
                                  builder: (_) => const UnconfirmedPlanScreen(),
                                ),
                              );
                            },
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 1 dòng / bước: số thứ tự, tên, giờ phiên đầu, thời lượng. Chạm để xem chi tiết.
  Widget _stepRow(
    BuildContext context,
    Map<String, dynamic> step,
    int index,
    Iterable<Map<String, dynamic>> sessions,
    DateTime now,
  ) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final expanded = _expandedSteps.contains(index);
    final seconds = step['estimated_base_seconds'] as int? ?? 0;
    final bufferMultiplier =
        (step['buffer_multiplier'] as num?)?.toDouble() ?? 1.0;
    final scheduledWorkSeconds = sessions.fold<int>(
      0,
      (sum, s) => sum + ((s['work_seconds'] as int?) ?? 0),
    );
    final hasBuffer = bufferMultiplier > 1.0 ||
        (seconds > 0 && scheduledWorkSeconds > seconds);
    final output = step['expected_output'] as String?;
    final stepStarts = sessions.map(_start).whereType<DateTime>().toList()
      ..sort();
    final microTask = sessions
        .map((s) => (s['micro_task_text'] as String?)?.trim() ?? '')
        .where((text) => text.isNotEmpty)
        .firstOrNull;
    final minutes =
        _minutes(scheduledWorkSeconds > 0 ? scheduledWorkSeconds : seconds);

    return MelbelCard(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            key: ValueKey('plan-step-$index'),
            borderRadius: BorderRadius.circular(MelbelMetrics.cardRadius),
            onTap: () => setState(() {
              expanded
                  ? _expandedSteps.remove(index)
                  : _expandedSteps.add(index);
            }),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 56),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
                child: Row(
                  children: [
                    CircleAvatar(
                      radius: 15,
                      backgroundColor: palette.sageSoft,
                      foregroundColor: palette.onSageSoft,
                      child: Text(
                        '${index + 1}',
                        style: textTheme.labelLarge?.copyWith(
                          color: palette.onSageSoft,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            step['title'] as String? ?? 'Bước chưa có tên',
                            style: textTheme.titleSmall?.copyWith(
                              color: palette.onSurface,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            [
                              if (stepStarts.isNotEmpty)
                                _shortSlot(stepStarts.first, now)
                              else
                                'Chưa xếp giờ',
                              '${minutes}p',
                              if (sessions.length > 1)
                                '${sessions.length} phiên',
                            ].join(' · '),
                            style: textTheme.bodySmall?.copyWith(
                              color: palette.onSurfaceVariant,
                            ),
                          ),
                          if (index == 0 && microTask != null) ...[
                            const SizedBox(height: 4),
                            Text(
                              'Khởi động 2 phút: $microTask',
                              maxLines: expanded ? null : 1,
                              overflow: expanded
                                  ? TextOverflow.visible
                                  : TextOverflow.ellipsis,
                              style: textTheme.bodySmall?.copyWith(
                                color: palette.accentInk,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    Icon(
                      expanded
                          ? Icons.expand_less_rounded
                          : Icons.expand_more_rounded,
                      color: palette.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
          ),
          AnimatedSize(
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : const Duration(milliseconds: 180),
            child: !expanded
                ? const SizedBox(width: double.infinity)
                : Padding(
                    padding: const EdgeInsets.fromLTRB(52, 0, 12, 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Đầu ra: ${output == null || output.trim().isEmpty ? 'Chưa có kết quả đầu ra' : output}',
                          style: textTheme.bodyMedium,
                        ),
                        if (index != 0 && microTask != null) ...[
                          const SizedBox(height: 4),
                          Text(
                            'Khởi động 2 phút: $microTask',
                            style: textTheme.bodySmall?.copyWith(
                              color: palette.accentInk,
                            ),
                          ),
                        ],
                        for (final session in sessions) ...[
                          const SizedBox(height: 4),
                          Text(
                            _sessionLine(session, now, hasBuffer: hasBuffer),
                            style: textTheme.bodySmall?.copyWith(
                              color: palette.onSurfaceVariant,
                            ),
                          ),
                        ],
                        Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton.icon(
                            onPressed: () => _editStep(context, step),
                            icon: const Icon(Icons.edit_outlined, size: 18),
                            label: const Text('Chỉnh bước này'),
                          ),
                        ),
                      ],
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  static String _sessionLine(
    Map<String, dynamic> session,
    DateTime now, {
    required bool hasBuffer,
  }) {
    final start = _start(session);
    final end =
        DateTime.tryParse(session['scheduled_end'] as String? ?? '')?.toLocal();
    final slot = start == null
        ? 'Chưa xếp giờ'
        : '${_shortSlot(start, now)}${end == null ? '' : '–${_clock(end)}'}';
    return '$slot · làm ${_minutes(session['work_seconds'] as int? ?? 0)}p'
        '${hasBuffer ? ' (gồm đệm)' : ''} · nghỉ ${_minutes(session['rest_seconds'] as int? ?? 0)}p';
  }

  static int _minutes(int seconds) => (seconds / 60).ceil();

  Widget _sessionCard(
    BuildContext context,
    Map<String, dynamic> session, {
    bool hasBuffer = false,
  }) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final start =
        DateTime.tryParse(session['scheduled_start'] as String? ?? '');
    final end = DateTime.tryParse(session['scheduled_end'] as String? ?? '');
    String time(DateTime? value) => value == null
        ? 'Chưa xếp giờ'
        : '${value.toLocal().day.toString().padLeft(2, '0')}/${value.toLocal().month.toString().padLeft(2, '0')} ${value.toLocal().hour.toString().padLeft(2, '0')}:${value.toLocal().minute.toString().padLeft(2, '0')}';

    return MelbelCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('${time(start)} – ${time(end)}', style: textTheme.titleSmall),
          const SizedBox(height: 4),
          Text(
              '${_minutes(session['work_seconds'] as int? ?? 0)}p'
              '${hasBuffer ? ' (gồm đệm)' : ''} · '
              'nghỉ ${_minutes(session['rest_seconds'] as int? ?? 0)}p',
              style: textTheme.bodySmall),
          const SizedBox(height: 6),
          Text(
            'Khởi động 2 phút: ${session['micro_task_text'] ?? 'Chưa có gợi ý'}',
            style: textTheme.bodySmall?.copyWith(
              color: palette.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _editStep(
    BuildContext context,
    Map<String, dynamic> step,
  ) async {
    final task = context.read<TaskProvider>();
    var title = step['title'] as String? ?? '';
    var output = step['expected_output'] as String? ?? '';
    var minutes = ((step['estimated_base_seconds'] as int? ?? 1500) / 60)
        .round()
        .toString();
    final minutesController = TextEditingController(text: minutes);
    final form = GlobalKey<FormState>();
    bool? save;
    try {
      save = await showModalBottomSheet<bool>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (sheetContext) => SafeArea(
          child: StatefulBuilder(
            builder: (sheetContext, setSheetState) {
              final selectedMin = int.tryParse(minutes.trim());
              return SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(
                  20,
                  8,
                  20,
                  MediaQuery.viewInsetsOf(sheetContext).bottom + 20,
                ),
                child: Form(
                  key: form,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Chỉnh bước kế hoạch',
                          style: Theme.of(sheetContext).textTheme.titleLarge),
                      const SizedBox(height: 14),
                      TextFormField(
                        initialValue: title,
                        minLines: 1,
                        maxLines: 3,
                        decoration: const InputDecoration(
                          labelText: 'Tên bước',
                        ),
                        onChanged: (value) => title = value,
                        validator: (value) => (value ?? '').trim().isEmpty
                            ? 'Nhập tên bước.'
                            : null,
                      ),
                      const SizedBox(height: 12),
                      TextFormField(
                        initialValue: output,
                        minLines: 1,
                        maxLines: null,
                        decoration: const InputDecoration(
                          labelText: 'Kết quả mong muốn',
                        ),
                        onChanged: (value) => output = value,
                        validator: (value) => (value ?? '').trim().isEmpty
                            ? 'Nhập kết quả bạn muốn đạt.'
                            : null,
                      ),
                      const SizedBox(height: 12),
                      const MelbelFieldLabel('Thời lượng ước tính (phút)'),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          for (final preset in const [15, 25, 30, 45, 60])
                            ChoiceChip(
                              label: Text('${preset}p'),
                              selected: selectedMin == preset,
                              onSelected: (_) {
                                minutes = '$preset';
                                minutesController.text = minutes;
                                minutesController.selection =
                                    TextSelection.collapsed(
                                        offset: minutes.length);
                                setSheetState(() {});
                              },
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      TextFormField(
                        controller: minutesController,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          hintText: 'Thời lượng ước tính (phút)',
                          floatingLabelBehavior: FloatingLabelBehavior.never,
                        ),
                        onChanged: (value) {
                          minutes = value;
                          setSheetState(() {});
                        },
                        validator: (value) =>
                            (int.tryParse(value?.trim() ?? '') ?? 0) < 1
                                ? 'Nhập số phút từ 1 trở lên.'
                                : null,
                      ),
                      const SizedBox(height: 16),
                      PrimaryCta(
                        label: 'Gửi thay đổi',
                        onPressed: () {
                          if (form.currentState!.validate())
                            Navigator.pop(sheetContext, true);
                        },
                      ),
                      const SizedBox(height: 8),
                      SecondaryCta(
                        label: 'Để sau',
                        onPressed: () => Navigator.pop(sheetContext, false),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      );
    } finally {
      minutesController.dispose();
    }
    if (save != true || !context.mounted) return;
    try {
      await task.editCandidateStep(
        clientStepKey: step['client_step_key'] as String,
        title: title.trim(),
        expectedOutput: output.trim(),
        estimatedBaseSeconds: int.parse(minutes.trim()) * 60,
      );
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Chưa sửa được phương án: $error')),
        );
      }
    }
  }

  Future<void> _openCustomizeSheet(
    BuildContext context, {
    required bool hasSteps,
  }) async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) {
        final palette = sheetContext.melbel;
        final textTheme = Theme.of(sheetContext).textTheme;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  child: Text(
                    'Tùy chỉnh kế hoạch',
                    style: textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: palette.onSurface,
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                ListTile(
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                  leading: Icon(Icons.tune_rounded, color: palette.accentInk),
                  title: const Text('Tùy chỉnh theo ý tôi'),
                  subtitle: Text(
                    'Chọn cách chia bước hoặc thời lượng phiên',
                    style: textTheme.bodySmall?.copyWith(
                      color: palette.onSurfaceVariant,
                    ),
                  ),
                  onTap: () => Navigator.pop(sheetContext, 'manual'),
                ),
                if (hasSteps)
                  ListTile(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                    leading:
                        Icon(Icons.mic_none_rounded, color: palette.accentInk),
                    title: const Text('Tùy chỉnh bằng giọng nói'),
                    subtitle: Text(
                      'Nói yêu cầu để AI xếp lại nhanh',
                      style: textTheme.bodySmall?.copyWith(
                        color: palette.onSurfaceVariant,
                      ),
                    ),
                    onTap: () => Navigator.pop(sheetContext, 'voice'),
                  ),
              ],
            ),
          ),
        );
      },
    );
    if (choice == null || !context.mounted) return;
    if (choice == 'manual') {
      await Navigator.push<void>(
        context,
        MaterialPageRoute<void>(
          builder: (_) => const DecompositionChoiceScreen(
            returnToReview: true,
          ),
        ),
      );
    } else if (choice == 'voice') {
      await _adjustByVoice(context);
    }
  }

  Future<void> _adjustByVoice(BuildContext context) async {
    final task = context.read<TaskProvider>();
    final request = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) => VoiceAssistantModal(
        onApply: (value) => Navigator.pop(sheetContext, value),
      ),
    );
    if (request == null || !context.mounted || task.isApiBusy) return;
    try {
      await task.generateCandidateOnBackend(stepProposal: request);
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Chưa tạo được phương án mới.')),
      );
    }
  }

  Future<void> _confirm(BuildContext context) async {
    final task = context.read<TaskProvider>();
    try {
      await task.confirmCandidateOnBackend();
      unawaited(PreSessionReminderSync.instance.sync());
      if (!context.mounted) return;
      await Navigator.push(context,
          MaterialPageRoute<void>(builder: (_) => const PlanLockedScreen()));
    } catch (error) {
      if (context.mounted)
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Chưa chốt được kế hoạch: $error')));
    }
  }

  Future<void> _openFeasibility(
      BuildContext context, int? deficitSeconds) async {
    final choice = await Navigator.push<FeasibilityAdjustment>(
      context,
      MaterialPageRoute(
        builder: (_) => FeasibilityScreen(
          deficitMinutes:
              deficitSeconds == null ? null : (deficitSeconds / 60).ceil(),
        ),
      ),
    );
    if (choice == null || !context.mounted) return;
    if (choice == FeasibilityAdjustment.keepCurrent) {
      context.read<TaskProvider>().savePlanForLater();
      await Navigator.push<void>(
        context,
        MaterialPageRoute(builder: (_) => const UnconfirmedPlanScreen()),
      );
      return;
    }
    if (choice == FeasibilityAdjustment.deadline) {
      await _reviseDeadline(context);
      return;
    }
    await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => const TaskSummaryScreen(returnToReview: true),
      ),
    );
  }

  Future<void> _reviseDeadline(BuildContext context) async {
    final task = context.read<TaskProvider>();
    final revised = await showMelbelExtendDeadlineSheet(
      context,
      currentDeadline: task.deadline,
      formatDeadline: task.formatDeadline,
    );
    if (revised == null || !context.mounted) return;
    try {
      await task.reviseDeadlineAndRegenerate(revised);
      if (context.mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(
            content:
                Text('Đã nới hạn chót đến ${task.formatDeadline(revised)}'),
          ));
      }
    } on ApiException catch (error) {
      if (!context.mounted) return;
      if (error.code == 'NEEDS_SUMMARY_REVIEW') {
        await Navigator.push<bool>(
          context,
          MaterialPageRoute(
            builder: (_) => const TaskSummaryScreen(returnToReview: true),
          ),
        );
        return;
      }
      if (isCalendarUnavailable(error)) {
        showCalendarFallbackSnackBar(
          context,
          onUseManualAvailability: () =>
              unawaited(_regenerateManual(context, task)),
        );
        return;
      }
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text('Chưa tính lại được: ${error.message}')),
        );
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(content: Text('Chưa tính lại được: $error')),
          );
      }
    }
  }

  Future<void> _regenerateManual(
    BuildContext context,
    TaskProvider task,
  ) async {
    try {
      await task.generateCandidateOnBackend(useManualAvailability: true);
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(content: Text('Chưa tạo được phương án: $error')),
          );
      }
    }
  }
}
