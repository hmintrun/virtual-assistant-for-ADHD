import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/api_client.dart';
import '../core/api_session.dart';
import '../core/responsive_layout.dart';
import '../core/theme.dart';
import '../models/focus_session_model.dart';
import '../models/proposal_blockers.dart';
import '../models/reschedule_day.dart';
import '../providers/focus_provider.dart';
import '../providers/streak_provider.dart';
import '../services/adaptation_api.dart';
import '../services/calendar_api.dart';
import '../services/lock_screen_service.dart';
import '../services/pre_session_reminder_sync.dart';
import '../services/schedule_service.dart';
import '../services/voice_playback_service.dart';
import '../services/voice_service.dart' show CheckInVoiceHint;
import '../widgets/countdown_timer_widget.dart';
import '../widgets/melbel_budget_breakdown.dart';
import '../widgets/melbel_ui.dart';
import '../widgets/proposal_voice_dialog.dart';
import '../widgets/streak_widgets.dart';
import '../widgets/task_delete_sheet.dart';
import 'calendar_connect_screen.dart';
import 'candidate_review_screen.dart';
import 'focus_screen.dart';
import 'main_shell_screen.dart';

class ReviewHeader extends StatelessWidget {
  const ReviewHeader(
    this.title,
    this.subtitle, {
    this.expression = CatExpression.neutral,
    super.key,
  });

  final String title;
  final String? subtitle;
  final CatExpression expression;

  @override
  Widget build(BuildContext context) {
    final cleanSubtitle = subtitle?.trim();
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    return MelbelEntrance(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Semantics(
                  header: true,
                  child: Text(
                    title,
                    style: textTheme.headlineSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: palette.onSurface,
                    ),
                  ),
                ),
                if (cleanSubtitle != null && cleanSubtitle.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    cleanSubtitle,
                    style: textTheme.bodyMedium?.copyWith(
                      color: palette.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 12),
          MelbelMascot(
            expression: expression,
            width: 56,
            height: 50,
          ),
        ],
      ),
    );
  }
}

String formatFocusDuration(int seconds) {
  final safe = seconds < 0 ? 0 : seconds;
  if (safe == 0) {
    return '0 phút';
  }
  final mins = safe ~/ 60;
  final secs = safe % 60;
  if (mins == 0) {
    return '$secs giây';
  }
  if (secs == 0) {
    return '$mins phút';
  }
  return '$mins phút $secs giây';
}

class ReviewSessionCard extends StatelessWidget {
  const ReviewSessionCard({
    required this.session,
    this.actualSeconds,
    this.showSchedule = false,
    super.key,
  });

  final FocusSessionInfo session;
  final int? actualSeconds;
  final bool showSchedule;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final deadline = session.deadline?.toLocal();
    final labels = MaterialLocalizations.of(context);
    final deadlineText = deadline == null
        ? 'Chưa có hạn chót'
        : '${labels.formatCompactDate(deadline)} · ${labels.formatTimeOfDay(TimeOfDay.fromDateTime(deadline), alwaysUse24HourFormat: true)}';

    final isDark = Theme.of(context).brightness == Brightness.dark;
    return MelbelCard(
      color: MelbelCalmSurface.warmCard(isDark),
      elevated: false,
      flatSpecShadow: false,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            session.stepTitle,
            style: textTheme.titleMedium?.copyWith(
              color: palette.onSurface,
              fontWeight: FontWeight.w700,
            ),
          ),
          if (session.taskTitle != session.stepTitle) ...[
            const SizedBox(height: 4),
            Text(session.taskTitle,
                style: textTheme.bodyMedium
                    ?.copyWith(color: palette.onSurfaceVariant)),
          ],
          const SizedBox(height: 12),
          if (showSchedule) ...[
            Text(
                'Bắt đầu · ${labels.formatCompactDate(session.scheduledStart.toLocal())} '
                '${labels.formatTimeOfDay(TimeOfDay.fromDateTime(session.scheduledStart.toLocal()), alwaysUse24HourFormat: true)}',
                style: textTheme.bodyMedium),
            const SizedBox(height: 4),
            Text(
                'Kết thúc · ${labels.formatCompactDate(session.scheduledEnd.toLocal())} '
                '${labels.formatTimeOfDay(TimeOfDay.fromDateTime(session.scheduledEnd.toLocal()), alwaysUse24HourFormat: true)}',
                style: textTheme.bodyMedium),
            const SizedBox(height: 8),
          ],
          Text('Hạn chót · $deadlineText',
              style: textTheme.bodySmall
                  ?.copyWith(color: palette.onSurfaceVariant)),
          if (actualSeconds case final actual?) ...[
            const SizedBox(height: 12),
            if (session.plannedDurationSeconds != session.workSeconds) ...[
              Text(
                [
                  'Cả phiên ${formatFocusDuration(session.plannedDurationSeconds)}',
                  if (session.restSeconds > 0)
                    'Nghỉ ${formatFocusDuration(session.restSeconds)}',
                ].join(' · '),
                style: textTheme.bodySmall?.copyWith(color: palette.onSurfaceVariant),
              ),
              const SizedBox(height: 4),
              Text(
                'Đã tập trung ${formatFocusDuration(actual)} '
                'trên ${formatFocusDuration(session.workSeconds)} dự kiến',
                style: textTheme.bodyMedium?.copyWith(color: palette.onSurface),
              ),
            ] else
              Text(
                'Kế hoạch: ${formatFocusDuration(session.workSeconds)} · '
                'Thực tế: ${formatFocusDuration(actual)}',
                style: textTheme.bodySmall?.copyWith(
                  color: palette.onSurfaceVariant,
                ),
              ),
            if (session.workSeconds > 0) ...[
              const SizedBox(height: 8),
              MelbelAnimatedProgressBar(
                height: 8,
                value:
                    (actual / session.workSeconds).clamp(0.0, 1.0).toDouble(),
                semanticsLabel: 'Thời gian đã làm so với kế hoạch',
              ),
            ],
          ],
        ],
      ),
    );
  }
}

class FocusReviewPage extends StatelessWidget {
  const FocusReviewPage({
    required this.title,
    required this.children,
    this.bottomBar,
    super.key,
  });

  final String title;
  final List<Widget> children;
  final Widget? bottomBar;

  @override
  Widget build(BuildContext context) => MelbelPageBackdrop(
        showTopCloud: false,
        showBottomClouds: false,
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: MelbelAppBar(
            title: title,
            showBack: true,
            showAccountAction: false,
            showTitleRays: false,
          ),
          bottomNavigationBar: bottomBar,
          body: SafeArea(
            child: ListView(
              padding: MelbelLayout.pageInsets(
                context,
                top: 8,
                bottom: bottomBar != null ? 20 : 28,
              ),
              children: [
                for (final child in children)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 9),
                    child: child,
                  ),
              ],
            ),
          ),
        ),
      );
}

class UnfinishedReviewResult {
  const UnfinishedReviewResult({
    required this.outcome,
    required this.remainingNote,
  });

  final String outcome;
  final String remainingNote;
}

class UnfinishedReviewScreen extends StatefulWidget {
  const UnfinishedReviewScreen({
    required this.session,
    this.halfRemaining = false,
    this.checkInHint,
    this.listener,
    super.key,
  });

  final FocusSessionInfo session;
  final bool halfRemaining;
  final CheckInVoiceHint? checkInHint;
  final PlanCommandListener? listener;

  @override
  State<UnfinishedReviewScreen> createState() => _UnfinishedReviewScreenState();
}

class _UnfinishedReviewScreenState extends State<UnfinishedReviewScreen>
    with WidgetsBindingObserver {
  final _note = TextEditingController();
  late final PlanCommandListener _listener =
      widget.listener ?? PlanCommandListener.createDefault();
  late final bool _ownsListener = widget.listener == null;
  late final _routeCover =
      MelbelRouteCoverSubscription(_pauseVoiceForOverlay);
  bool _listening = false;
  bool _starting = false;
  int _voiceTurn = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _listener.statusNotice?.addListener(_refreshVoiceControls);
  }

  // Tệp tạm được dọn sau khi có bản chép. Mở lại cả form khi dọn xong.
  void _refreshVoiceControls() {
    if (mounted) setState(() {});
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

  Future<void> _toggleVoice() async {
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
            ++_voiceTurn;
            _listening = false;
            _starting = false;
          });
        }
      }
      return;
    }
    final turn = ++_voiceTurn;
    bool current() => mounted && turn == _voiceTurn &&
        ModalRoute.isCurrentOf(context) != false;
    var lastText = _note.text;
    FocusProvider? focus;
    try {
      focus = context.read<FocusProvider?>();
    } catch (_) {}
    setState(() {
      _starting = true;
      _listening = false;
    });
    void done() {
      if (!current()) return;
      // Android có thể trả kết quả cuối trước khi start() hoàn tất.
      setState(() {
        ++_voiceTurn;
        _listening = false;
        _starting = false;
      });
    }

    void voiceUnavailable(String _) {
      if (!current()) return;
      done();
      showMelbelSnackBar(
        context,
        'Chưa nhận được giọng nói. Bạn có thể nhập ghi chú.',
      );
    }

    try {
      await VoicePlaybackService.stopAny();
      if (!current()) return;
      try {
        await focus?.stopVoicePlayback();
      } catch (_) {}
      if (!current()) return;
      final started = await _listener.start(
        onWords: (words, isFinal) {
          if (!current()) return;
          if (words.trim().isNotEmpty && _note.text == lastText) {
            _note.text = lastText = words;
          }
          if (isFinal) done();
        },
        onError: voiceUnavailable,
        onDone: done,
      );
      // Lượt cũ không được hủy mic của lượt mới.
      if (!current()) return;
      if (started) {
        setState(() => _listening = true);
      } else {
        voiceUnavailable('');
      }
    } catch (_) {
      voiceUnavailable('');
    } finally {
      if (current()) setState(() => _starting = false);
    }
  }

  static const _half = 'Còn khoảng nửa';
  late String? _estimate =
      (widget.halfRemaining || widget.checkInHint?.remainingPercent == 50)
          ? _half
          : null;

  @override
  void dispose() {
    ++_voiceTurn;
    WidgetsBinding.instance.removeObserver(this);
    _listener.statusNotice?.removeListener(_refreshVoiceControls);
    _routeCover.dispose();
    if (_ownsListener) {
      unawaited(_listener.dispose().catchError((_) {}));
    } else {
      unawaited(_listener.cancel().catchError((_) {}));
    }
    _note.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final busyVoice = _listening || _starting || _listener.isProcessing;
    final statusNotice = _listener.statusNotice?.value;
    final hint = widget.checkInHint;
    final hasConfirmedHint = hint != null && _estimate == _half;
    return FocusReviewPage(
      title: 'Chưa xong',
      children: [
        if (hasConfirmedHint)
          ReviewHeader(
            'Đã làm ${hint.completedPercent}%, còn ${hint.remainingPercent}%',
            'Xác nhận tiến độ này hoặc chỉnh lại trước khi ghi nhận.',
          )
        else if (widget.halfRemaining && _estimate == _half)
          const ReviewHeader(
            'Còn khoảng một nửa',
            'Bạn có thể chỉnh lại trước khi ghi nhận.',
          )
        else
          const ReviewHeader(
              'Còn bao nhiêu việc?', 'Bạn có thể ước lượng hoặc để trống.'),
        ReviewSessionCard(session: widget.session),
        if (hasConfirmedHint)
          MelbelCard(
            key: const ValueKey('checkin-hint-confirmation-summary'),
            tone: MelbelCardTone.sage,
            elevated: false,
            flatSpecShadow: false,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: Text(
              hint.remainingNote,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
            ),
          ),
        Wrap(
          spacing: 8,
          children: [
            for (final option in const [
              'Còn ít',
              _half,
              'Còn nhiều'
            ])
              ChoiceChip(
                label: Text(option),
                selected: _estimate == option,
                onSelected: busyVoice
                    ? null
                    : (selected) =>
                        setState(() => _estimate = selected ? option : null),
              ),
          ],
        ),
        TextField(
          enabled: !busyVoice,
          controller: _note,
          maxLines: 3,
          decoration:
              const InputDecoration(labelText: 'Ghi chú (không bắt buộc)'),
        ),
        TextButton.icon(
          onPressed: (_starting || _listener.isProcessing) ? null : _toggleVoice,
          icon:
              Icon(_listening ? Icons.stop_circle_outlined : Icons.mic_none),
          label: Text(_listening ? 'Dừng nghe' : 'Nói nhanh ghi chú'),
        ),
        if (_starting && !_listening)
          Text(
            'Đang mở micro…',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        if (statusNotice != null && statusNotice.isNotEmpty)
          Text(statusNotice, style: Theme.of(context).textTheme.bodySmall),
        PrimaryCta(
          label: 'Ghi nhận tiến độ',
          onPressed: busyVoice
              ? null
              : () {
                  final extra = _note.text.trim();
                  final outcome =
                      hasConfirmedHint ? hint.sessionOutcome : 'incomplete';
                  final remainingNote = hasConfirmedHint
                      ? (extra.isEmpty
                          ? hint.remainingNote
                          : '${hint.remainingNote} · $extra')
                      : [
                          if (_estimate != null) _estimate!,
                          if (extra.isNotEmpty) extra,
                        ].join(' · ');
                  Navigator.pop(
                    context,
                    UnfinishedReviewResult(
                      outcome: outcome,
                      remainingNote: remainingNote,
                    ),
                  );
                },
        ),
      ],
    );
  }
}

class NextFocusActionScreen extends StatefulWidget {
  const NextFocusActionScreen({required this.session, super.key});

  final FocusSessionInfo session;

  @override
  State<NextFocusActionScreen> createState() => _NextFocusActionScreenState();
}

class _NextFocusActionScreenState extends State<NextFocusActionScreen> {
  late Future<FocusSessionInfo?> _nextSession;
  bool _starting = false;

  @override
  void initState() {
    super.initState();
    _nextSession = _loadNextSession();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final event = StreakProvider.maybeOf(context, listen: false)
          ?.consumePendingCelebration();
      if (event != null) {
        showMelbelStreakCelebration(context, event);
      }
    });
  }

  Future<FocusSessionInfo?> _loadNextSession() async {
    final now = DateTime.now();
    final rows = await ScheduleService(ApiClient()).loadSessions(
      now,
      now.add(const Duration(days: 21)),
      includeTitles: true,
    );
    final candidates = rows
        .where((row) => row['status'] == 'scheduled')
        .map(FocusSessionInfo.fromJson)
        .where((session) =>
            session.sessionId != widget.session.sessionId &&
            session.scheduledEnd.isAfter(now))
        .toList()
      ..sort((a, b) => a.scheduledStart.compareTo(b.scheduledStart));
    return candidates.isEmpty ? null : candidates.first;
  }

  Future<void> _continue(FocusSessionInfo next) async {
    if (_starting) return;
    setState(() => _starting = true);
    final focus = context.read<FocusProvider>();
    await focus.startSession(next, continueImmediately: true);
    await focus.startRun();
    if (!mounted) return;
    if (focus.isActiveRun || focus.stage == FocusStage.lateStart) {
      await Navigator.of(context).pushReplacement<void, void>(
        MaterialPageRoute<void>(builder: (_) => const FocusScreen()),
      );
      return;
    }
    await focus.restAfterCheckIn();
    if (!mounted) return;
    setState(() => _starting = false);
    showMelbelSnackBar(
      context,
      focus.runError ?? 'Chưa bắt đầu được phiên tiếp theo.',
      duration: const Duration(seconds: 5),
    );
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<FocusSessionInfo?>(
        future: _nextSession,
        builder: (context, snapshot) {
          final next = snapshot.data;
          final canStartNextNow = next != null &&
              !next.scheduledStart.isAfter(
                DateTime.now().add(const Duration(minutes: 15)),
              );
          return PopScope(
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop) return;
              final focus = context.read<FocusProvider>();
              if (!focus.isActiveRun) {
                unawaited(focus.restAfterCheckIn());
              }
            },
            child: FocusReviewPage(
              title: 'Tiếp theo',
            children: [
              const ReviewHeader('Đã ghi nhận phiên', null,
                  expression: CatExpression.happy),
              ReviewSessionCard(session: widget.session),
              if (canStartNextNow)
                SecondaryCta(
                  label: 'Làm tiếp ngay phiên kế',
                  icon: Icons.play_arrow_rounded,
                  onPressed: _starting ? null : () => _continue(next),
                ),
              if (snapshot.hasError)
                TextButton(
                  onPressed: () => setState(() {
                    _nextSession = _loadNextSession();
                  }),
                  child: const Text('Chưa tải được phiên kế · Thử lại'),
                ),
              PrimaryCta(
                key: const ValueKey('next-focus-return-home'),
                label: 'Về trang chủ',
                icon: Icons.home_rounded,
                onPressed: _starting
                    ? null
                    : () async {
                        await context.read<FocusProvider>().restAfterCheckIn();
                        if (!context.mounted) return;
                        MainShellScreen.returnHome(context, tabIndex: 0);
                      },
              ),
              Center(
                child: TextButton.icon(
                  onPressed: _starting
                      ? null
                      : () async {
                          await context
                              .read<FocusProvider>()
                              .restAfterCheckIn();
                          if (!context.mounted) return;
                          MainShellScreen.returnHome(context, tabIndex: 1);
                        },
                  icon: const Icon(Icons.calendar_month_outlined, size: 18),
                  label: const Text('Xem lịch'),
                ),
              ),
            ],
            ),
          );
        },
      );
}

class FocusRestScreen extends StatefulWidget {
  const FocusRestScreen({super.key});

  @override
  State<FocusRestScreen> createState() => _FocusRestScreenState();
}

class _FocusRestScreenState extends State<FocusRestScreen> {
  static const int _initialRestSeconds = 300;
  final int _totalSeconds = _initialRestSeconds;
  int _remainingSeconds = _initialRestSeconds;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    unawaited(LockScreenService.instance.stopFocusPinning());
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (_remainingSeconds <= 1) {
        _timer?.cancel();
        unawaited(LockScreenService.instance.stopFocusPinning());
        setState(() => _remainingSeconds = 0);
        return;
      }
      setState(() => _remainingSeconds--);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  String _formatClock(int sec) {
    final m = (sec ~/ 60).toString().padLeft(2, '0');
    final s = (sec % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final progress =
        _totalSeconds > 0 ? _remainingSeconds / _totalSeconds : 0.0;
    return FocusReviewPage(
      title: 'Nghỉ giải lao',
      children: [
        ReviewHeader(
          _remainingSeconds > 0
              ? 'Nghỉ một chút'
              : 'Hết giờ nghỉ · Quay về trang chủ hoặc bắt đầu phiên kế',
          _remainingSeconds > 0 ? 'Thả lỏng mắt hoặc uống nước.' : null,
          expression: CatExpression.sleepy,
        ),
        Center(
          child: MelbelFocusTimerRing(
            timeText: _formatClock(_remainingSeconds),
            progress: progress.clamp(0.0, 1.0),
            subtitle: _remainingSeconds > 0 ? 'Đang nghỉ' : 'Hết giờ nghỉ',
            isBreak: true,
            size: 176,
          ),
        ),
        PrimaryCta(
          label: 'Về trang chủ',
          onPressed: () => MainShellScreen.returnHome(context),
        ),
      ],
    );
  }
}

class ScheduleChangeReasonScreen extends StatefulWidget {
  const ScheduleChangeReasonScreen(
      {this.session, this.runId, this.initialReason, super.key});

  final String? runId;
  final String? initialReason;

  final FocusSessionInfo? session;

  @override
  State<ScheduleChangeReasonScreen> createState() =>
      _ScheduleChangeReasonScreenState();
}

class _ScheduleChangeReasonScreenState
    extends State<ScheduleChangeReasonScreen> {
  late final bool _earlyStart = widget.initialReason == 'missed_start' &&
      widget.session?.scheduledStart.isAfter(DateTime.now()) == true;

  late final String? _checkInReason = switch (widget.initialReason) {
    'checkin_incomplete' => 'Chưa xong',
    'checkin_busy' => 'Bận việc khác',
    'checkin_skipped' => 'Hoãn phiên',
    'early_completion_pull_forward' => 'Xong sớm · làm phiên tiếp',
    'missed_start' => 'Bắt đầu trễ',
    'expand_next_horizon' => 'Mở rộng lịch tiếp',
    _ => null,
  };
  String? _selectedReason;
  String? get _reason => _checkInReason ?? _selectedReason;
  final TextEditingController _noteController = TextEditingController();

  @override
  void dispose() {
    _noteController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // missed_start không kèm giờ cụ thể sẽ dời phiên muộn hơn.
    if (_earlyStart) {
      return ManualTaskTimeRescheduleScreen(
        session: widget.session!,
        earlierOnly: true,
      );
    }
    return _buildReasonPage(context);
  }

  Widget _buildReasonPage(BuildContext context) => FocusReviewPage(
        title: 'Đổi lịch',
        children: [
          if (_checkInReason case final reason?)
            ReviewHeader(reason, null)
          else
            const ReviewHeader('Vì sao cần đổi lịch?', null),
          if (widget.session case final session?)
            ReviewSessionCard(session: session),
          if (_checkInReason == null) ...[
            const MelbelFlatDivider(),
            for (var i = 0; i < 3; i++) ...[
              if (i > 0) const MelbelFlatDivider(indent: 52),
              _buildReasonRow(
                context,
                reason: const [
                  'Chưa xong',
                  'Bận việc khác',
                  'Hoãn phiên',
                ][i],
                icon: const [
                  Icons.edit_note_outlined,
                  Icons.schedule_outlined,
                  Icons.update_outlined,
                ][i],
              ),
            ],
            const MelbelFlatDivider(),
          ],
          TextField(
            controller: _noteController,
            textCapitalization: TextCapitalization.sentences,
            decoration: const InputDecoration(
              labelText: 'Ghi chú đổi lịch (tùy chọn)',
              hintText: 'Ví dụ: Dời sang ngày mai hoặc tối nay',
            ),
          ),
          PrimaryCta(
              label: 'Xem thay đổi',
              onPressed: _reason == null
                  ? null
                  : () {
                      final note = _noteController.text.trim();
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                            builder: (_) => ScheduleComparisonScreen(
                                  reason: _reason!,
                                  runId: widget.runId,
                                  trigger: widget.initialReason ??
                                      switch (_reason) {
                                        'Chưa xong' => 'checkin_incomplete',
                                        'Bận việc khác' => 'checkin_busy',
                                        _ => 'checkin_skipped',
                                      },
                                  taskId: widget.session?.taskId,
                                  session: widget.session,
                                  requestText: note.isEmpty ? null : note,
                                )),
                      );
                    }),
          SecondaryCta(
              label: 'Để sau', onPressed: () => Navigator.pop(context)),
        ],
      );

  Widget _buildReasonRow(
    BuildContext context, {
    required String reason,
    required IconData icon,
  }) {
    final palette = context.melbel;
    final selected = _reason == reason;
    return Material(
      color: selected
          ? palette.sageSoft.withValues(alpha: 0.45)
          : Colors.transparent,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () => setState(() => _selectedReason = reason),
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
                  child: Text(
                    reason,
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color:
                              selected ? palette.onSageSoft : palette.onSurface,
                        ),
                  ),
                ),
                Icon(
                  selected
                      ? Icons.radio_button_checked_rounded
                      : Icons.radio_button_off_rounded,
                  color: selected ? palette.sage : palette.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class ScheduleComparisonScreen extends StatefulWidget {
  const ScheduleComparisonScreen({
    required this.reason,
    this.createVoiceListener,
    this.session,
    this.runId,
    this.taskId,
    this.trigger,
    this.proposalId,
    this.requestText,
    this.manualEdits,
    this.api,
    this.speaker,
    this.voicePlayback,
    super.key,
  });

  final String reason;
  final FocusSessionInfo? session;
  final String? runId;
  final String? taskId;
  final String? trigger;
  final String? proposalId;
  final String? requestText;
  final Map<String, dynamic>? manualEdits;
  final AdaptationApi? api;
  final PlanCommandListener Function()? createVoiceListener;
  final PlanSpeaker? speaker;
  final VoicePlaybackService? voicePlayback;

  @override
  State<ScheduleComparisonScreen> createState() =>
      _ScheduleComparisonScreenState();
}

class _ScheduleComparisonScreenState extends State<ScheduleComparisonScreen>
    with WidgetsBindingObserver {
  late final _api = widget.api ?? AdaptationApi(ApiClient());
  late String? _activeRequestText = widget.requestText;
  late RescheduleDay _requestedDay = RescheduleDay.parse(
    widget.trigger == 'user_reschedule' ? widget.requestText : null,
    deadline: widget.session?.deadline,
  );

  // A task-level response can contain other sessions. Check the selected one.
  String? _requestProblem(Map? proposal) {
    if (proposal == null) return null;
    final task = widget.taskId ?? widget.session?.taskId;
    final target = proposal['target_task_id'];
    if (task != null && target != null && task != target) {
      return 'Phương án này thuộc công việc khác. Lịch hiện tại vẫn được giữ nguyên.';
    }
    if (_activeManualEdits != null) return null;
    final day = _requestedDay.day;
    if (day == null) return null;
    final changes = proposal['proposed_changes'] as Map?;
    final moves = (changes?['sessions_to_move'] as List? ?? const []).whereType<Map>();
    for (final move in moves) {
      final id = move['session_id'];
      if (id != null && widget.session != null && id != widget.session!.sessionId) continue;
      if ((widget.session == null || id == null) && moves.length != 1) continue;
      final start = _parseLocal((move['after'] as Map?)?['start'] ?? move['to_start']);
      if (start != null && !_requestedDay.accepts(start)) {
        return 'Bạn chọn ${RescheduleDay.label(day)} nhưng giờ đề xuất thuộc ngày ${RescheduleDay.label(start)}. Hãy chọn lại ngày hoặc giờ rảnh.';
      }
    }
    return null;
  }
  late Map<String, dynamic>? _activeManualEdits = widget.manualEdits;
  Map<String, dynamic>? _proposal;
  String? _error;
  String? _notice;
  String? _savedAvailabilityStillBlockedReason;
  bool _busy = false;
  bool _cached = false;
  bool? _explanationExpanded;
  bool _showAllChanges = false;
  bool _showBudgetDetails = false;
  VoicePlaybackService? _conflictSpeaker;
  VoicePlaybackService? _summaryVoice;
  PlanSpeaker? _summarySpeaker;
  bool _ownsSummaryVoice = false;
  String? _spokenProposalKey;
  late final _routeCover = MelbelRouteCoverSubscription(_stopSummarySpeech);
  bool _readingConflict = false;
  final _originalSlots = <String, Map>{};

  // Các mục huỷ do đổi nhịp chỉ chứa ID. Lấy giờ cũ từ lịch đã lưu,
  // không suy ra từ giờ mới và không chặn thao tác duyệt nếu mất mạng.
  Future<void> _readOriginalSlots(Map<String, dynamic> proposal) async {
    final changes = proposal['proposed_changes'] as Map?;
    final rows = (changes?['sessions_to_cancel'] as List? ?? const []).whereType<Map>();
    final taskIds = <String>{
      for (final row in rows)
        if (row['reason'] == 'resegmented_by_settings_change' &&
            row['before'] == null && row['scheduled_start'] == null &&
            row['task_id'] is String)
          row['task_id'] as String,
    };
    for (final taskId in taskIds) {
      if (!mounted || !identical(_proposal, proposal)) return;
      if (taskId.isEmpty) continue;
      try {
        final task = await _api.client.getData('/tasks/${Uri.encodeComponent(taskId)}');
        if (!mounted || !identical(_proposal, proposal)) return;
        if (task['task_id'] != taskId) continue;
        final slots = (task['sessions'] as List? ?? const []).whereType<Map>();
        setState(() {
          for (final slot in slots) {
            final id = slot['session_id'];
            if (id is String) _originalSlots[id] = slot;
          }
        });
      } catch (_) {
        // Vẫn hiển thị thứ tự các phiên bị thay nếu thiếu chi tiết.
      }
    }
  }

  Future<void> _readConflict(String message) async {
    if (_readingConflict) {
      await _conflictSpeaker?.stop();
      return;
    }
    setState(() => _readingConflict = true);
    try {
      final voice = _conflictSpeaker ??= VoicePlaybackService(api: _api.client);
      await voice.speakText(message);
    } catch (_) {
      // Lời nhắc bằng chữ vẫn ở trên màn hình khi máy không phát được.
    } finally {
      if (mounted) setState(() => _readingConflict = false);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.proposalId != null ||
        widget.runId != null ||
        (widget.taskId != null && widget.trigger != null) ||
        widget.trigger == 'resume') {
      _load();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _routeCover.bind(ModalRoute.of(context));
  }

  void _stopSummarySpeech() {
    if (_summarySpeaker != null) {
      unawaited(_summarySpeaker!.stop().catchError((_) {}));
    }
    if (_summaryVoice != null) {
      unawaited(_summaryVoice!.stop().catchError((_) {}));
    }
    if (_conflictSpeaker != null) {
      unawaited(_conflictSpeaker!.stop().catchError((_) {}));
    }
  }

  Future<void> _speakSummary(String text) async {
    if (!mounted) return;
    if (widget.speaker != null ||
        CandidateReviewScreen.hasCustomDefaultSpeaker) {
      _summarySpeaker ??= RoutePlanSpeaker(
        widget.speaker ?? CandidateReviewScreen.defaultSpeaker,
      );
      try {
        await _summarySpeaker!.speak(text);
      } catch (_) {}
      return;
    }
    final voice = widget.voicePlayback ??
        (_summaryVoice ??= () {
          _ownsSummaryVoice = true;
          return VoicePlaybackService(api: _api.client);
        }());
    try {
      await voice.speakText(text);
    } catch (_) {}
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      _stopSummarySpeech();
    }
    if (state == AppLifecycleState.resumed &&
        _proposal?['status'] == 'pending') {
      _load();
    }
  }

  @override
  void dispose() {
    _routeCover.dispose();
    _stopSummarySpeech();
    unawaited(_conflictSpeaker?.dispose().catchError((_) {}));
    if (_ownsSummaryVoice) {
      unawaited(_summaryVoice?.dispose().catchError((_) {}));
    }
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  bool _needsRebuild(Map<String, dynamic>? proposal) =>
      proposal != null &&
      proposal['status'] == 'pending' &&
      (proposal['stale'] == true ||
          AdaptationApi.hasExpiredProposedSlots(proposal));

  Future<void> _perform(Future<void> Function() operation) async {
    if (_busy) return;
    if (_readingConflict) unawaited(_conflictSpeaker?.stop().catchError((_) {}));
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
      _savedAvailabilityStillBlockedReason = null;
    });
    try {
      await operation();
    } on ApiException catch (error) {
      if (error.statusCode == 409 &&
          error.requiresProposalRebuild &&
          _proposal != null) {
        try {
          Map<String, dynamic>? rebuilt;
          try {
            rebuilt = await _api.updateProposal('rebuild', _proposal!);
          } on ApiException catch (rebuildErr) {
            if (!rebuildErr.isRevisionConflict) rethrow;
            final latest = await _api.currentProposal();
            if (latest != null && latest['status'] == 'pending') {
              rebuilt = await _api.updateProposal('rebuild', latest);
            } else {
              rebuilt = latest;
            }
          }
          await _api.cacheProposal(rebuilt);
          if (mounted) {
            setState(() {
              _proposal = rebuilt;
              _cached = false;
              _explanationExpanded = null;
              _showAllChanges = false;
              _showBudgetDetails = false;
              if (rebuilt == null) {
                _error = 'Lịch đã thay đổi. Phương án cũ không còn để duyệt.';
              } else {
                _error = null;
                _notice =
                    'Nguồn lịch đã thay đổi. Phương án mới đã sẵn sàng để duyệt.';
              }
            });
          }
          return;
        } on ApiException {
          // Fall through to normal error handling if rebuild also fails.
        } catch (_) {
          // Fall through to normal error handling if rebuild also fails.
        }
      }
      if (error.statusCode == 409 &&
          error.isRevisionConflict &&
          _proposal != null) {
        try {
          var latest = await _api.currentProposal();
          if (_needsRebuild(latest)) {
            latest = await _api.updateProposal('rebuild', latest!);
          }
          await _api.cacheProposal(latest);
          if (mounted) {
            setState(() {
              _proposal = latest;
              _cached = false;
              _explanationExpanded = null;
              _showAllChanges = false;
              _showBudgetDetails = false;
              if (latest == null) {
                _error = 'Lịch đã thay đổi. Phương án cũ không còn để duyệt.';
              } else {
                _error = null;
                _notice =
                    'Lịch đã thay đổi. Hãy xem lại phương án mới trước khi duyệt.';
              }
            });
          }
          return;
        } on ApiException {
          // Keep the original conflict visible; the Retry action reloads it.
        } catch (_) {
          // Keep the original conflict visible; the Retry action reloads it.
        }
      }
      if (error.isActiveRunExists) {
        if (mounted) {
          setState(() {
            _error =
                'Đang có phiên tập trung hoạt động hoặc chờ check-in. Hãy hoàn tất check-in trước khi duyệt đổi lịch.';
          });
        }
        return;
      }
      final cached = error.statusCode == null && _proposal == null &&
              widget.taskId == null && widget.runId == null
          ? await _api.cachedProposal()
          : null;
      if (mounted) {
        setState(() {
          final requested = _requestedDay.day;
          _error = error.code == 'INVALID_STATE_TRANSITION' &&
                  requested != null && error.message.contains('Lịch đã ở đúng thời gian')
              ? 'Chưa có thay đổi cho ngày ${RescheduleDay.label(requested)}. Kiểm tra giờ rảnh hoặc chọn ngày khác.'
              : error.message;
          if (cached != null &&
              widget.runId == null &&
              (widget.proposalId == null ||
                  cached['proposal_id'] == widget.proposalId)) {
            _proposal = cached;
            _cached = true;
          }
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _load({bool forceCurrent = false}) => _perform(() async {
        if (!forceCurrent && _requestedDay.error != null) {
          setState(() => _error = _requestedDay.error);
          return;
        }
        final id = forceCurrent
            ? null
            : (_proposal?['proposal_id'] as String? ?? widget.proposalId);
        final run = id == null && !forceCurrent ? widget.runId : null;
        final taskId =
            id == null && run == null && !forceCurrent ? widget.taskId : null;
        final current = id != null
            ? await _api.proposal(id)
            : run != null
                ? await _api.createProposal(
                    run,
                    widget.trigger!,
                    requestText: _activeRequestText,
                  )
                : (taskId != null && widget.trigger != null)
                    ? await _api.createProposalForTask(
                        taskId: taskId,
                        reason: widget.trigger!,
                        manualEdits: _activeManualEdits,
                        requestText: _activeRequestText,
                      )
                    : await _api.currentProposal();
        if (!mounted) return;
        setState(() {
          _proposal = current;
          _cached = false;
          _explanationExpanded = null;
          _showAllChanges = false;
          _showBudgetDetails = false;
        });
        _originalSlots.clear();
        if (current != null) unawaited(_readOriginalSlots(current));
        await _api.cacheProposal(current);
        if (run == null && taskId == null && _needsRebuild(current)) {
          final rebuilt = await _api.updateProposal('rebuild', current!);
          if (mounted) {
            setState(() {
              _proposal = rebuilt;
              _explanationExpanded = null;
              _showAllChanges = false;
              _showBudgetDetails = false;
            });
          }
          await _api.cacheProposal(rebuilt);
        }
      });

  Future<void> _approveByVoice(Map<String, dynamic> target) async {
    if (_busy || !identical(target, _proposal)) return;
    _stopSummarySpeech();
    final id = target['proposal_id'];
    final revision = target['proposal_revision'];
    final result = await showDialog<bool>(
      context: context,
      builder: (_) => ProposalVoiceDialog(createListener: widget.createVoiceListener),
    );
    if (!mounted || result != true || ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    // Trong lúc nghe, một lần resume có thể đã tải lại phương án khác.
    if (_busy || _cached || _error != null || !identical(target, _proposal) ||
        target['proposal_id'] != id || target['proposal_revision'] != revision ||
        target['status'] != 'pending' || _needsRebuild(target) ||
        _requestProblem(target) != null ||
        !ProposalBlockers(target['feasibility'] as Map?).canConfirm) {
      showMelbelSnackBar(context, 'Lịch vừa thay đổi. Bạn kiểm tra lại trước khi duyệt nhé.');
      return;
    }
    await _act('approve');
  }

  Future<void> _act(String action) => _perform(() async {
        _stopSummarySpeech();
        final updated = await _api.updateProposal(action, _proposal!);
        if (!mounted) return;
        if (action == 'approve' && updated['status'] != 'approved') {
          setState(() {
            _proposal = updated;
            _error =
                'Chưa thể áp dụng lịch mới. Vui lòng kiểm tra lại phương án.';
          });
          return;
        }
        await _api.cacheProposal(action == 'rebuild' ? updated : null);
        if (!mounted) return;
        if (action == 'rebuild') {
          setState(() {
            _proposal = updated;
            _explanationExpanded = null;
            _showAllChanges = false;
          });
          return;
        }
        if (action == 'approve') {
          unawaited(PreSessionReminderSync.instance.sync());
          try {
            Provider.of<FocusProvider>(context, listen: false)
                .markScheduleSynced();
          } catch (_) {
            // Tests mounting ScheduleComparisonScreen without FocusProvider skip sync bump.
          }
          final updatedChanges = updated['proposed_changes'] as Map?;
          final updatedDiff = _buildDiffEntries(
            updatedChanges,
            sharedDay: _detectSharedDay(updatedChanges),
          );
          final isSettingsProposal =
              (updated['trigger_reason'] ?? widget.trigger) == 'settings_change';
          final hasEffectiveChanges = _hasActionableChanges(
            updated,
            updatedDiff,
            isSettingsChange: isSettingsProposal,
          );
          final syncStatus = (updated['calendar_sync_summary'] ??
                  updated['calendar_sync_status'])
              ?.toString()
              .trim();
          final message = !hasEffectiveChanges
              ? 'Đã giữ nguyên lịch hiện tại.'
              : switch (syncStatus) {
                  'synced' => 'Đã áp dụng lịch mới và đồng bộ Google Calendar.',
                  'pending' ||
                  'queued' ||
                  'outbox_queued' =>
                    'Đã áp dụng lịch mới trên app (đang đồng bộ Google Calendar).',
                  'failed' ||
                  'conflict' =>
                    'Đã áp dụng lịch mới trên app (Google Calendar chưa đồng bộ).',
                  _ => 'Đã áp dụng lịch mới.',
                };
          final messenger = ScaffoldMessenger.maybeOf(context);
          if (MainShellScreen.hasActiveShell) {
            MainShellScreen.returnHome(context, tabIndex: 1);
          } else if (Navigator.of(context).canPop()) {
            Navigator.of(context).popUntil((route) => route.isFirst);
          } else {
            setState(() {
              _proposal = updated;
              _explanationExpanded = null;
              _showAllChanges = false;
              _showBudgetDetails = false;
            });
          }
          WidgetsBinding.instance.addPostFrameCallback((_) {
            showMelbelSnackBarWithMessenger(messenger, message);
          });
          return;
        }
        final messenger = ScaffoldMessenger.maybeOf(context);
        if (Navigator.of(context).canPop()) {
          Navigator.pop(context, true);
        }
        WidgetsBinding.instance.addPostFrameCallback((_) {
          showMelbelSnackBarWithMessenger(messenger, 'Đã giữ lịch hiện tại.');
        });
      });

  String? _resolveReplayTrigger() {
    if (widget.trigger != null &&
        widget.trigger != 'settings_change' &&
        widget.trigger != 'resume') {
      return widget.trigger;
    }
    if (_activeManualEdits != null) return 'user_reschedule';
    final reason = (_proposal?['trigger_reason'] as String?)?.trim();
    if (reason != null && reason.isNotEmpty && reason != 'settings_change') {
      return reason;
    }
    if (_activeRequestText != null && _activeRequestText!.trim().isNotEmpty) {
      return 'user_reschedule';
    }
    return null;
  }

  String? _rescheduleIntentSummary(BuildContext context) {
    final moves = _activeManualEdits?['session_moves'];
    if (moves is List && moves.isNotEmpty && moves.first is Map) {
      final targetStart = _parseLocal((moves.first as Map)['target_start']);
      if (targetStart != null) {
        return 'Dời phiên sang ${_shortDay(targetStart)} · ${_clockOnly(targetStart)}';
      }
    }
    final cleanReq = _activeRequestText?.trim();
    if (cleanReq != null && cleanReq.isNotEmpty) return cleanReq;
    if (widget.session != null) return 'Tìm khe rảnh mới cho phiên này';
    return null;
  }

  bool _hasSessionMutations(Map<String, dynamic>? proposal) {
    final changes = proposal?['proposed_changes'];
    if (changes is! Map) return false;
    return (changes['sessions_to_move'] as List?)?.isNotEmpty == true ||
        (changes['sessions_to_add'] as List?)?.isNotEmpty == true ||
        (changes['sessions_to_cancel'] as List?)?.isNotEmpty == true;
  }

  bool _hasActionableChanges(
    Map<String, dynamic>? proposal,
    List<_ScheduleDiffEntry> diffEntries, {
    required bool isSettingsChange,
  }) {
    if (diffEntries.isNotEmpty) return true;
    if (isSettingsChange) return true;
    if (proposal?['settings_change_request_id'] != null ||
        proposal?['preference_suggestion_id'] != null) {
      return true;
    }
    final changes = proposal?['proposed_changes'];
    if (changes is Map) {
      if ((changes['steps_to_cancel'] as List?)?.isNotEmpty == true) {
        return true;
      }
      final settingsChanges = changes['settings_changes'];
      if (settingsChanges is Map && settingsChanges.isNotEmpty) return true;
      final proposedSettings = changes['proposed_settings'];
      if (proposedSettings is Map && proposedSettings.isNotEmpty) return true;
    }
    return false;
  }

  String _extractBlockingReasonText(Map<String, dynamic>? proposal) {
    final feasibility = proposal?['feasibility'] as Map?;
    final blockers = ProposalBlockers(feasibility);
    if (blockers.messages.isNotEmpty) return blockers.messages.join(' ');
    if (blockers.hasConstraint || blockers.shortage > 0) {
      return '${blockers.headline}. ${blockers.hint}';
    }
    final explanation = (proposal?['explanation'] as String?)?.trim();
    return explanation != null && explanation.isNotEmpty
        ? explanation
        : 'phiên vẫn đang vướng ràng buộc lịch hiện tại.';
  }

  ({DateTime date, TimeOfDay start, TimeOfDay end})? _initialEditorSlotFromIntent() {
    final moves = _activeManualEdits?['session_moves'];
    if (moves is! List || moves.isEmpty || moves.first is! Map) return null;
    final targetStart = _parseLocal((moves.first as Map)['target_start']);
    if (targetStart == null) return null;
    final sessionDurationMin = widget.session == null
        ? 60
        : math.max(
            15,
            widget.session!.scheduledEnd
                .difference(widget.session!.scheduledStart)
                .inMinutes,
          );
    final startMin =
        (targetStart.hour * 60 + targetStart.minute).clamp(0, 23 * 60 + 40);
    final endMin =
        (startMin + sessionDurationMin).clamp(startMin + 15, 23 * 60 + 55);
    return (
      date: DateUtils.dateOnly(targetStart),
      start: TimeOfDay(hour: startMin ~/ 60, minute: startMin % 60),
      end: TimeOfDay(hour: endMin ~/ 60, minute: endMin % 60),
    );
  }

  Future<void> _openAvailabilityEditor() async {
    _stopSummarySpeech();
    final taskId = (_proposal?['target_task_id'] as String?) ??
        widget.taskId ??
        widget.session?.taskId;
    if (taskId == null) {
      setState(
          () => _error = 'Phương án chưa chỉ rõ công việc cần điều chỉnh.');
      return;
    }
    AvailabilityAdjustmentOutcome? savedOutcome;
    final prefilled = _initialEditorSlotFromIntent();
    final proposalId = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => AvailabilityAdjustmentScreen(
          taskId: taskId,
          api: _api.client,
          session: widget.session,
          intentSummary: _rescheduleIntentSummary(context),
          initialDate: prefilled?.date,
          initialStart: prefilled?.start,
          initialEnd: prefilled?.end,
          onSaved: (outcome) => savedOutcome = outcome,
        ),
      ),
    );
    if (!mounted || proposalId == null) return;

    final replayTrigger = _resolveReplayTrigger();
    final hasRescheduleIntent = replayTrigger != null ||
        widget.session != null ||
        (_activeRequestText != null && _activeRequestText!.trim().isNotEmpty) ||
        _activeManualEdits != null ||
        widget.runId != null;

    if (!hasRescheduleIntent) {
      await Navigator.of(context).push<void>(MaterialPageRoute(
        builder: (_) => ScheduleComparisonScreen(
          reason: 'Mở thêm giờ rảnh',
          proposalId: proposalId,
          api: _api,
        ),
      ));
      if (mounted) await _load(forceCurrent: true);
      return;
    }

    await _applyAvailabilityAndReplayReschedule(
      taskId: taskId,
      availProposalId: proposalId,
      replayTrigger: replayTrigger ?? 'user_reschedule',
      savedOutcome: savedOutcome,
    );
  }

  Future<void> _applyAvailabilityAndReplayReschedule({
    required String taskId,
    required String availProposalId,
    required String replayTrigger,
    required AvailabilityAdjustmentOutcome? savedOutcome,
  }) =>
      _perform(() async {
        final availProposal = await _api.proposal(availProposalId);
        final availPending = availProposal['status'] == 'pending';
        final availConfirmable =
            ProposalBlockers(availProposal['feasibility'] as Map?).canConfirm;
        final availHasMoves = _hasSessionMutations(availProposal);
        final slotLabel = savedOutcome?.addedSlotLabel;

        Future<void> presentReplayed(Map<String, dynamic> rawReplayed) async {
          var replayed = rawReplayed;
          if (!replayed.containsKey('feasibility') &&
              replayed['proposal_id'] is String) {
            replayed = await _api.proposal(replayed['proposal_id'] as String);
          }
          await _api.cacheProposal(replayed);
          final replayedConfirmable =
              ProposalBlockers(replayed['feasibility'] as Map?).canConfirm;
          final replayedHasMoves = _hasSessionMutations(replayed);
          if (!mounted) return;
          if (replayedConfirmable && replayedHasMoves) {
            setState(() {
              _proposal = replayed;
              _cached = false;
              _explanationExpanded = null;
              _showAllChanges = false;
              _showBudgetDetails = false;
              _error = null;
              _savedAvailabilityStillBlockedReason = null;
              _notice = 'Đã lưu khung giờ rảnh mới'
                  '${slotLabel == null ? '' : ' ($slotLabel)'}'
                  ' và tính lại lịch đề xuất. Xem giờ trước/sau rồi bấm Áp dụng lịch mới.';
            });
          } else {
            final reasonText = _extractBlockingReasonText(replayed);
            setState(() {
              _proposal = replayed;
              _cached = false;
              _explanationExpanded = null;
              _showAllChanges = false;
              _showBudgetDetails = false;
              _error = null;
              _savedAvailabilityStillBlockedReason = reasonText;
              _notice = 'Đã lưu khung giờ rảnh mới'
                  '${slotLabel == null ? '' : ' ($slotLabel)'}'
                  ', nhưng phiên vẫn giữ ở giờ cũ: $reasonText';
            });
          }
        }

        if (availPending && availConfirmable && !availHasMoves) {
          await _api.updateProposal('approve', availProposal);
          unawaited(PreSessionReminderSync.instance.sync());
          try {
            if (mounted) {
              Provider.of<FocusProvider>(context, listen: false)
                  .markScheduleSynced();
            }
          } catch (_) {}

          try {
            final replayed = _activeManualEdits != null
                ? await _api.createFreshProposalForTask(
                    taskId: taskId,
                    reason: replayTrigger,
                    manualEdits: _activeManualEdits,
                  )
                : widget.runId != null
                    ? await _api.createFreshProposal(
                        widget.runId!,
                        replayTrigger,
                        requestText: _activeRequestText,
                      )
                    : await _api.createFreshProposalForTask(
                        taskId: taskId,
                        reason: replayTrigger,
                        requestText: _activeRequestText,
                      );
            await presentReplayed(replayed);
          } on ApiException catch (replayError) {
            if (!mounted) return;
            setState(() {
              _cached = false;
              _error = null;
              _savedAvailabilityStillBlockedReason = replayError.message;
              _notice = 'Đã lưu khung giờ rảnh mới'
                  '${slotLabel == null ? '' : ' ($slotLabel)'}'
                  ', nhưng phiên vẫn giữ ở giờ cũ: ${replayError.message}. '
                  'Hãy chọn "Mở thêm giờ rảnh" hoặc "Sửa yêu cầu đổi lịch" để thử lại.';
            });
          }
          return;
        }

        if (availPending &&
            availHasMoves &&
            _activeManualEdits != null &&
            savedOutcome?.updatedAvailability != null) {
          final combinedManualEdits = <String, dynamic>{
            ..._activeManualEdits!,
            'availability_override': savedOutcome!.updatedAvailability,
          };
          final replayed = await _api.createFreshProposalForTask(
            taskId: taskId,
            reason: replayTrigger,
            manualEdits: combinedManualEdits,
          );
          await presentReplayed(replayed);
          return;
        }

        await _api.cacheProposal(availProposal);
        if (!mounted) return;
        setState(() {
          _proposal = availProposal;
          _cached = false;
          _explanationExpanded = null;
          _showAllChanges = false;
          _showBudgetDetails = false;
          _error = null;
          _savedAvailabilityStillBlockedReason = availConfirmable
              ? null
              : _extractBlockingReasonText(availProposal);
        });
      });

  Future<void> _continueRescheduleForSameSession() async {
    final session = widget.session;
    final taskId = widget.taskId ?? session?.taskId ??
        (_proposal?['target_task_id'] as String?);
    if (session == null || taskId == null || taskId.isEmpty) return;

    if (_activeManualEdits != null) {
      Map<String, dynamic>? updatedEdits;
      final newProposalId = await Navigator.of(context).push<String>(
        MaterialPageRoute(
          builder: (_) => ManualTaskTimeRescheduleScreen(
            session: session,
            api: _api.client,
            onManualEditsCreated: (edits) => updatedEdits = edits,
          ),
        ),
      );
      if (!mounted || newProposalId == null) return;
      if (updatedEdits != null) {
        _activeManualEdits = updatedEdits;
      }
      await _perform(() async {
        final nextProposal = await _api.proposal(newProposalId);
        await _api.cacheProposal(nextProposal);
        if (!mounted) return;
        setState(() {
          _proposal = nextProposal;
          _cached = false;
          _explanationExpanded = null;
          _showAllChanges = false;
          _showBudgetDetails = false;
        });
      });
      return;
    }

    final note = await _askReschedulePreference(context, deadline: session.deadline, initial: _activeRequestText);
    if (!mounted || note == null) return;
    final trimmed = note.trim();
    _activeRequestText = trimmed.isEmpty ? null : trimmed;
    _requestedDay = RescheduleDay.parse(trimmed, deadline: session.deadline);
    final trigger = _resolveReplayTrigger() ?? 'user_reschedule';
    // Never present or retry the previous proposal as a newly edited request.
    _proposal = null;
    await _perform(() async {
      final nextProposal = widget.runId != null
          ? await _api.createFreshProposal(
              widget.runId!,
              trigger,
              requestText: _activeRequestText,
            )
          : await _api.createFreshProposalForTask(
              taskId: taskId,
              reason: trigger,
              requestText: _activeRequestText,
            );
      var resolved = nextProposal;
      if (!resolved.containsKey('feasibility') &&
          resolved['proposal_id'] is String) {
        resolved = await _api.proposal(resolved['proposal_id'] as String);
      }
      await _api.cacheProposal(resolved);
      if (!mounted) return;
      setState(() {
        _proposal = resolved;
        _cached = false;
        _explanationExpanded = null;
        _showAllChanges = false;
      });
    });
  }

  DateTime? _parseLocal(Object? value) =>
      value is String ? DateTime.tryParse(value)?.toLocal() : null;

  String _clockOnly(DateTime date) => MaterialLocalizations.of(context)
      .formatTimeOfDay(TimeOfDay.fromDateTime(date),
          alwaysUse24HourFormat: true);

  String _shortDay(DateTime date) =>
      '${date.day.toString().padLeft(2, '0')}/${date.month.toString().padLeft(2, '0')}';

  String _compactClockSpan(
    DateTime? start,
    DateTime? end, {
    DateTime? omitDateIfSameAs,
  }) {
    if (start == null) {
      return end == null
          ? 'Chưa có giờ'
          : 'Đến ${_shortDay(end)} · ${_clockOnly(end)}';
    }
    final showDate = omitDateIfSameAs == null ||
        !DateUtils.isSameDay(start, omitDateIfSameAs);
    final prefix = showDate ? '${_shortDay(start)} · ' : '';
    if (end == null) return '$prefix${_clockOnly(start)}';
    if (DateUtils.isSameDay(start, end)) {
      return '$prefix${_clockOnly(start)}–${_clockOnly(end)}';
    }
    return '$prefix${_clockOnly(start)} – ${_shortDay(end)} · ${_clockOnly(end)}';
  }

  List<_ScheduleDiffEntry> _buildDiffEntries(
    Map? changes, {
    required DateTime? sharedDay,
  }) {
    Iterable<Map> items(String key) =>
        (changes?[key] as List? ?? const []).whereType<Map>();
    final entries = <_ScheduleDiffEntry>[];
    final additions = <_ScheduleDiffEntry>[];

    for (final item in items('steps_to_add')) {
      entries.add(
        _ScheduleDiffEntry(
          icon: Icons.add_task_rounded,
          text: 'Thêm bước: ${item['title'] ?? ''}',
        ),
      );
    }
    final targetMoves = <_ScheduleDiffEntry>[];
    final otherMoves = <_ScheduleDiffEntry>[];
    final targetSessionId = widget.session?.sessionId;
    for (final item in items('sessions_to_move')) {
      final beforeMap = item['before'] as Map?;
      final afterMap = item['after'] as Map?;
      final bStart = _parseLocal(beforeMap?['start'] ?? item['from_start']);
      final bEnd = _parseLocal(beforeMap?['end'] ?? item['from_end']);
      final aStart = _parseLocal(afterMap?['start'] ?? item['to_start']);
      final aEnd = _parseLocal(afterMap?['end'] ?? item['to_end']);
      final baseDay = sharedDay ?? bStart;
      final entry = _ScheduleDiffEntry(
        icon: Icons.swap_horiz_rounded,
        oldRange: _compactClockSpan(
          bStart,
          bEnd,
          omitDateIfSameAs: sharedDay,
        ),
        newRange: _compactClockSpan(
          aStart,
          aEnd,
          omitDateIfSameAs: baseDay,
        ),
      );
      if (targetSessionId != null && item['session_id'] == targetSessionId) {
        targetMoves.add(entry);
      } else {
        otherMoves.add(entry);
      }
    }
    entries..addAll(targetMoves)..addAll(otherMoves);
    for (final item in items('sessions_to_add')) {
      final afterMap = item['after'] as Map?;
      final aStart = _parseLocal(afterMap?['start'] ?? item['scheduled_start']);
      final aEnd = _parseLocal(afterMap?['end'] ?? item['scheduled_end']);
      additions.add(
        _ScheduleDiffEntry(
          icon: Icons.add_circle_outline_rounded,
          newRange: _compactClockSpan(
            aStart,
            aEnd,
            omitDateIfSameAs: sharedDay,
          ),
          text: (_proposal?['trigger_reason'] ?? widget.trigger) == 'checkin_incomplete'
              ? 'Phiên bù'
              : 'Thêm phiên',
        ),
      );
    }
    // Phiên cần làm tiếp phải thấy được ngay cả khi còn nhiều phiên bị dời.
    entries.insertAll(0, additions);
    final cancelled = items('sessions_to_cancel');
    final resegmented = cancelled
        .where((item) => item['reason'] == 'resegmented_by_settings_change')
        .toList();
    for (final item in cancelled) {
      final before = item['before'] as Map?;
      final slot = _originalSlots[item['session_id']];
      final start = _parseLocal(before?['start'] ?? item['scheduled_start'] ?? slot?['scheduled_start']);
      final end = _parseLocal(before?['end'] ?? item['scheduled_end'] ?? slot?['scheduled_end']);
      final changed = item['reason'] == 'resegmented_by_settings_change';
      final order = resegmented.indexOf(item) + 1;
      entries.add(
        _ScheduleDiffEntry(
          icon: Icons.event_busy_outlined,
          text: changed
              ? 'Chia lại phiên cũ $order/${resegmented.length}'
              : 'Bỏ 1 phiên',
          newRange: start == null ? null : _compactClockSpan(start, end),
        ),
      );
    }

    DateTime? constraintDate(Object? raw) {
      if (raw is String) return _parseLocal(raw);
      if (raw is Map) {
        return _parseLocal(
          raw['deadline_at'] ?? raw['end_at'] ?? raw['start_at'],
        );
      }
      return null;
    }

    final newConstraint = constraintDate(changes?['proposed_time_constraint']);
    final oldConstraint = constraintDate(changes?['current_time_constraint']);
    if (newConstraint != null) {
      final newLabel = '${_shortDay(newConstraint)} · ${_clockOnly(newConstraint)}';
      final oldLabel = oldConstraint == null
          ? null
          : '${_shortDay(oldConstraint)} · ${_clockOnly(oldConstraint)}';
      entries.add(
        _ScheduleDiffEntry(
          icon: Icons.event_repeat_rounded,
          text: oldLabel == null
              ? 'Hạn chót mới: $newLabel'
              : 'Hạn chót: $oldLabel → $newLabel',
        ),
      );
    }

    final rawAvail = changes?['proposed_availability'];
    if (rawAvail is List) {
      for (final item in rawAvail.whereType<Map>()) {
        final label = (item['label'] as String?)?.trim();
        final start = _parseLocal(item['start']);
        final end = _parseLocal(item['end']);
        final text = (label != null && label.isNotEmpty)
            ? label
            : (start != null || end != null)
                ? _compactClockSpan(start, end, omitDateIfSameAs: sharedDay)
                : '';
        if (text.isNotEmpty) {
          entries.add(
            _ScheduleDiffEntry(
              icon: Icons.schedule_rounded,
              text: 'Giờ rảnh mới: $text',
            ),
          );
        }
      }
    } else if (rawAvail is Map) {
      final label = ((rawAvail['summary'] ?? rawAvail['label']) as String?)?.trim();
      if (label != null && label.isNotEmpty) {
        entries.add(
          _ScheduleDiffEntry(
            icon: Icons.schedule_rounded,
            text: 'Giờ rảnh mới: $label',
          ),
        );
      }
    }

    for (final item in items('steps_to_skip')) {
      final title = ((item['step_title'] ?? item['title']) as String?)?.trim() ?? '';
      final cancelled = (item['cancelled_session_count'] as num?)?.toInt() ?? 0;
      if (title.isEmpty && cancelled <= 0) continue;
      entries.add(
        _ScheduleDiffEntry(
          icon: Icons.remove_circle_outline_rounded,
          text: cancelled > 0
              ? 'Bỏ bước${title.isEmpty ? '' : ': $title'} · huỷ $cancelled phiên'
              : 'Bỏ bước: $title',
        ),
      );
    }

    return entries;
  }

  DateTime? _detectSharedDay(Map? changes) {
    if (changes == null) return null;
    DateTime? common;
    void inspect(Object? raw) {
      final dt = _parseLocal(raw);
      if (dt == null) return;
      final d = DateUtils.dateOnly(dt);
      common ??= d;
      if (!DateUtils.isSameDay(common, d)) {
        common = DateTime(1900);
      }
    }

    for (final item in (changes['sessions_to_move'] as List? ?? const [])
        .whereType<Map>()) {
      final b = item['before'] as Map?;
      final a = item['after'] as Map?;
      inspect(b?['start'] ?? item['from_start']);
      inspect(a?['start'] ?? item['to_start']);
    }
    for (final item
        in (changes['sessions_to_add'] as List? ?? const []).whereType<Map>()) {
      final a = item['after'] as Map?;
      inspect(a?['start']);
    }
    if (common == null || common!.year == 1900) return null;
    return common;
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final proposal = _proposal;
    final changes = proposal?['proposed_changes'] as Map?;
    final feasibility = proposal?['feasibility'] as Map?;
    final blockers = ProposalBlockers(feasibility);
    final pending = !_cached && proposal?['status'] == 'pending';
    final isStale = proposal?['stale'] == true;
    final requestProblem = _requestProblem(proposal);
    final confirmable = blockers.canConfirm && requestProblem == null;
    final blockedAfterAvailability =
        _savedAvailabilityStillBlockedReason != null &&
            !_hasSessionMutations(proposal);
    final canApply = pending &&
        !isStale &&
        confirmable &&
        !blockedAfterAvailability &&
        _error == null;
    final needsAdjustment =
        pending && !isStale && (!confirmable || blockedAfterAvailability);
    final manualOverlap = needsAdjustment && requestProblem == null &&
        _error == null && widget.session != null && _activeManualEdits != null &&
        blockers.codes.contains('OVERLAPS_OTHER_TASK') &&
        blockers.codes.every((code) => code == 'OVERLAPS_OTHER_TASK');
    const overlapHint =
        'Giờ này trùng lịch hoặc chưa cách phiên khác đủ 15 phút. Bạn chọn giờ khác nhé.';

    final targetTaskId = proposal?['target_task_id'] as String? ??
        widget.taskId ??
        widget.session?.taskId;
    final settingsChange =
        (proposal?['trigger_reason'] ?? widget.trigger) == 'settings_change';
    final reviewSettings = settingsChange &&
        (blockers.hasClosedWindow || (targetTaskId ?? '').trim().isEmpty);

    final sharedDay = _detectSharedDay(changes);
    final diffEntries = _buildDiffEntries(changes, sharedDay: sharedDay);
    final triggerReason = (proposal?['trigger_reason'] ?? widget.trigger)?.toString();
    final isCheckInInterruption = triggerReason == 'checkin_busy' ||
        triggerReason == 'checkin_incomplete';
    final isEmptyNoOpProposal = canApply &&
        !_hasActionableChanges(
          proposal,
          diffEntries,
          isSettingsChange: settingsChange,
        );
    final visibleCount =
        _showAllChanges ? diffEntries.length : math.min(diffEntries.length, 3);
    final contextLines = needsAdjustment
        ? blockers.describe(
            formatTime: (date) => '${RescheduleDay.label(date)} lúc ${_clockOnly(date)}',
            session: widget.session,
          )
        : '';
    final explanation = requestProblem ?? (contextLines.isNotEmpty
        ? contextLines
        : (proposal?['explanation'] as String?)?.trim());
    final hasExplanation = explanation != null && explanation.isNotEmpty;
    final explanationExpanded = _explanationExpanded ??
        (isCheckInInterruption || contextLines.isNotEmpty ||
            (hasExplanation && explanation.length <= 80));

    final fallbackReason =
        widget.reason == 'Đề xuất chờ duyệt' || widget.reason.trim().isEmpty
            ? 'Xem lại lịch'
            : widget.reason;

    final String statusHeadline;
    final String? statusHint;
    final MelbelCardTone statusTone;
    if (proposal == null) {
      statusHeadline = fallbackReason;
      statusHint = null;
      statusTone = MelbelCardTone.sage;
    } else if (manualOverlap) {
      statusHeadline = 'Chưa thể dùng giờ này';
      statusHint = overlapHint;
      statusTone = MelbelCardTone.amber;
    } else if (needsAdjustment) {
      statusHeadline = requestProblem != null ? 'Phương án chưa khớp yêu cầu' : blockers.headline;
      statusHint = requestProblem != null
          ? null
          : reviewSettings
              ? 'Chọn “Giữ lịch hiện tại”, rồi chỉnh thời lượng phiên hoặc giờ nghỉ trong Cài đặt trợ lý.'
              : blockers.hint;
      statusTone = MelbelCardTone.amber;
    } else if (isEmptyNoOpProposal) {
      statusHeadline = 'Không có thay đổi cần áp dụng';
      statusHint = isCheckInInterruption
          ? 'Chưa có phiên bù mới được đề xuất cho phiên vừa dừng. Bạn có thể kiểm tra Lịch hoặc tạo phiên mới để làm tiếp.'
          : 'Lịch hiện tại được giữ nguyên, không có mục nào cần cập nhật.';
      statusTone =
          isCheckInInterruption ? MelbelCardTone.amber : MelbelCardTone.sage;
    } else if (canApply) {
      statusHeadline = diffEntries.isNotEmpty
          ? '${diffEntries.length} thay đổi lịch'
          : 'Không có thay đổi cần áp dụng';
      statusHint = diffEntries.isNotEmpty
          ? 'Xem nhanh thay đổi rồi áp dụng.'
          : 'Lịch hiện tại đã khớp với yêu cầu.';
      statusTone = MelbelCardTone.sage;
    } else if (isStale) {
      statusHeadline = 'Phương án cần tính lại';
      statusHint = 'Bấm tính lại để cập nhật giờ mới.';
      statusTone = MelbelCardTone.amber;
    } else {
      statusHeadline = fallbackReason;
      statusHint = null;
      statusTone = MelbelCardTone.sage;
    }

    if (proposal != null && !_busy && _error == null) {
      final speechCategory = manualOverlap
          ? 'overlap'
          : isEmptyNoOpProposal
              ? 'noop'
              : canApply
                  ? 'apply'
                  : needsAdjustment
                      ? 'adjust'
                      : null;
      if (speechCategory != null) {
        final key =
            '${proposal['proposal_id']}:${proposal['proposal_revision']}:$speechCategory';
        final speechText = switch (speechCategory) {
          'overlap' => 'Giờ này trùng lịch. Bạn chọn giờ khác nhé.',
          'noop' => 'Lịch hiện tại không có thay đổi nào cần áp dụng.',
          'apply' => (isCheckInInterruption &&
                  diffEntries.isNotEmpty &&
                  diffEntries.first.newRange != null)
              ? 'Mình đã xếp ${(diffEntries.first.text ?? 'phiên mới').toLowerCase()} lúc ${diffEntries.first.newRange}. Kiểm tra rồi bấm Áp dụng nhé.'
              : 'Mình đã xếp lại lịch mới cho bạn. Kiểm tra rồi bấm Áp dụng nhé.',
          _ => reviewSettings
              ? 'Hãy chỉnh thời lượng trong Cài đặt hoặc giữ lịch hiện tại.'
              : 'Chưa đủ giờ rảnh trước hạn. Bạn mở thêm giờ rảnh nhé.',
        };
        final life = WidgetsBinding.instance.lifecycleState;
        if (_spokenProposalKey != key &&
            (life == null || life == AppLifecycleState.resumed) &&
            ModalRoute.of(context)?.isCurrent != false) {
          _spokenProposalKey = key;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted ||
                ModalRoute.of(context)?.isCurrent == false ||
                _spokenProposalKey != key) {
              return;
            }
            unawaited(_speakSummary(speechText));
          });
        }
      }
    }

    final Widget dock = Container(
      decoration: BoxDecoration(
        color: palette.elevatedSurface,
        border: Border(top: BorderSide(color: palette.hairline, width: 1)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 14),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_error != null) ...[
                PrimaryCta(
                  label: 'Thử lại',
                  icon: Icons.refresh_rounded,
                  onPressed: _busy ? null : () => _load(),
                ),
                const SizedBox(height: 8),
                SecondaryCta(
                  label: 'Giữ lịch hiện tại',
                  height: 48,
                  onPressed: _busy
                      ? null
                      : pending
                          ? () => _act('reject')
                          : () => Navigator.pop(context),
                ),
              ] else if (requestProblem != null) ...[
                if (widget.session != null) ...[
                  PrimaryCta(
                    label: 'Sửa yêu cầu đổi lịch',
                    icon: Icons.edit_calendar_outlined,
                    onPressed: _busy ? null : _continueRescheduleForSameSession,
                  ),
                  const SizedBox(height: 8),
                ],
                SecondaryCta(
                  label: 'Giữ lịch hiện tại',
                  height: 48,
                  onPressed: _busy ? null : () => Navigator.maybePop(context),
                ),
              ] else if (isEmptyNoOpProposal) ...[
                PrimaryCta(
                  label: 'Giữ lịch hiện tại',
                  icon: Icons.event_available_outlined,
                  onPressed: _busy ? null : () => _act('reject'),
                ),
                if (widget.session != null) ...[
                  const SizedBox(height: 8),
                  SecondaryCta(
                    label: 'Sửa yêu cầu đổi lịch',
                    height: 48,
                    onPressed:
                        _busy ? null : _continueRescheduleForSameSession,
                  ),
                ],
              ] else if (canApply) ...[
                PrimaryCta(
                  label: 'Áp dụng lịch mới',
                  icon: Icons.check_rounded,
                  onPressed: _busy ? null : () => _act('approve'),
                ),
                const SizedBox(height: 8),
                SecondaryCta(
                  label: 'Giữ lịch hiện tại',
                  height: 48,
                  onPressed: _busy ? null : () => _act('reject'),
                ),
              ] else if (manualOverlap) ...[
                PrimaryCta(
                  label: 'Chọn giờ khác',
                  icon: Icons.edit_calendar_outlined,
                  onPressed: _busy ? null : () async {
                    await _conflictSpeaker?.stop();
                    if (mounted) await _continueRescheduleForSameSession();
                  },
                ),
                SecondaryCta(
                  label: 'Giữ lịch hiện tại',
                  onPressed: _busy ? null : () => _act('reject'),
                ),
              ] else if (needsAdjustment && reviewSettings) ...[
                PrimaryCta(
                  label: 'Giữ lịch hiện tại',
                  icon: Icons.event_available_outlined,
                  onPressed: _busy ? null : () => _act('reject'),
                ),
              ] else if (needsAdjustment) ...[
                PrimaryCta(
                  label: 'Mở thêm giờ rảnh',
                  icon: Icons.more_time_rounded,
                  onPressed: _busy ? null : _openAvailabilityEditor,
                ),
                const SizedBox(height: 8),
                SecondaryCta(
                  label: 'Giữ lịch hiện tại',
                  height: 48,
                  onPressed: _busy ? null : () => _act('reject'),
                ),
              ] else if (pending) ...[
                PrimaryCta(
                  label: 'Tính lại phương án',
                  icon: Icons.refresh_rounded,
                  onPressed: _busy ? null : () => _act('rebuild'),
                ),
                const SizedBox(height: 8),
                SecondaryCta(
                  label: 'Giữ lịch hiện tại',
                  height: 48,
                  onPressed: _busy ? null : () => _act('reject'),
                ),
              ] else ...[
                if (widget.session == null &&
                    proposal == null &&
                    widget.trigger != 'resume') ...[
                  SecondaryCta(
                    label: 'Mở lịch hiện tại',
                    height: 48,
                    onPressed: () =>
                        Navigator.of(context).pushNamed('/calendar'),
                  ),
                  const SizedBox(height: 8),
                ],
                SecondaryCta(
                  label: 'Giữ lịch hiện tại',
                  height: 48,
                  onPressed: _busy ? null : () => Navigator.pop(context),
                ),
              ],
            ],
          ),
        ),
      ),
    );

    return FocusReviewPage(
      title: 'Điều chỉnh lịch',
      bottomBar: dock,
      children: [
        _ScheduleStatusBanner(
          headline: statusHeadline,
          hint: statusHint,
          tone: statusTone,
          expression:
              needsAdjustment ? CatExpression.sleepy : CatExpression.neutral,
          explanation: hasExplanation && !manualOverlap ? explanation : null,
          expanded: explanationExpanded,
          onToggleExplanation: hasExplanation && !manualOverlap
              ? () => setState(
                    () => _explanationExpanded = !explanationExpanded,
                  )
              : null,
        ),
        if (manualOverlap)
          TextButton.icon(
            onPressed: _busy ? null : () => _readConflict(overlapHint),
            icon: Icon(_readingConflict ? Icons.stop_rounded : Icons.volume_up_rounded),
            label: Text(_readingConflict ? 'Dừng đọc' : 'Nghe lý do'),
          )
        else if (widget.session case final session?)
          ReviewSessionCard(session: session, showSchedule: true),
        if (pending && settingsChange)
          const Text('Chọn “Giữ lịch hiện tại” cũng sẽ hủy thay đổi cài đặt đang chờ duyệt.'),
        if (needsAdjustment && !manualOverlap &&
            (feasibility?['breakdown'] is Map ||
                feasibility?['earliest_feasible_end_at'] is String ||
                feasibility?['suggested_extra_free_seconds_per_day'] is num ||
                feasibility?['required_seconds'] is num ||
                feasibility?['summary_lines'] is List ||
                (feasibility?['available_seconds'] is num &&
                    ((feasibility?['deficit_seconds'] as num?) ?? 0) > 1))) ...[
          () {
            final rawBreakdown = feasibility?['breakdown'];
            final breakdownMap = rawBreakdown is Map
                ? Map<String, dynamic>.from(rawBreakdown)
                : null;
            final summaryLines = [
              ...?breakdownMap?['summary_lines'] as List?,
              ...?feasibility?['summary_lines'] as List?,
            ]
                .whereType<String>()
                .map((e) => e.trim())
                .where((e) => e.isNotEmpty)
                .toSet()
                .toList();
            final availSec = (breakdownMap?['net_available_seconds'] as num? ??
                    feasibility?['available_seconds'] as num?)
                ?.toInt();
            // Dữ liệu cũ có thể chỉ nêu tổng thời lượng trong phần tóm tắt.
            // Thiếu chỗ cho một phiên không đồng nghĩa thiếu tổng thời gian.
            final missing = (feasibility?['deficit_seconds'] as num?)?.toInt();
            final hasWorkload = summaryLines
                .any((line) => line.toLowerCase().contains('cần xếp'));
            final details =
                (feasibility?['blocking_details'] as List? ?? const []).whereType<Map>();
            final hasDetails = details.isNotEmpty;
            // net_available_seconds spans the original plan. Only the blocker
            // describes the requested window. It gives a maximum, not a sum.
            final timedDetails = details.where((d) =>
                d['earliest_start'] != null && d['deadline'] != null);
            final scoped = timedDetails.length == 1 ? timedDetails.single : null;
            final longest = (scoped?['longest_slot_seconds'] as num?)?.toInt();
            if (timedDetails.isNotEmpty) {
              summaryLines.removeWhere((line) =>
                  line.startsWith('Quỹ giờ rảnh thực tế khả dụng') ||
                  line.startsWith('Tổng quỹ rảnh lý thuyết đủ'));
            }
            final canInfer = !hasWorkload &&
                availSec != null &&
                missing != null &&
                missing > 1 &&
                !hasDetails;
            final reqSec =
                (feasibility?['required_seconds'] as num?)?.toInt() ??
                    (canInfer ? availSec + missing : null);
            // Không để câu làm tròn của máy chủ mâu thuẫn với số giây thật.
            if (missing != null && missing > 0 && missing < 60) {
              const rounded = 'Còn thiếu ít nhất 1 phút';
              final oldPlaceholder = missing == 1 &&
                  feasibility?['status'] != 'deficit' &&
                  (reqSec == null ||
                      (!hasDetails && (availSec == null || reqSec <= availSec)));
              if (oldPlaceholder) {
                summaryLines.removeWhere((line) => line.startsWith(rounded));
              } else {
                for (var i = 0; i < summaryLines.length; i++) {
                  summaryLines[i] = summaryLines[i]
                      .replaceFirst(rounded, 'Còn thiếu ít nhất $missing giây');
                }
              }
            }
            final earliestEnd = DateTime.tryParse(
              feasibility?['earliest_feasible_end_at'] as String? ?? '',
            );
            final extraSec =
                (feasibility?['suggested_extra_free_seconds_per_day'] as num?)
                    ?.toInt();
            final extraMin = extraSec != null && extraSec > 0
                ? (extraSec / 60).ceil()
                : null;
            if (reqSec == null &&
                summaryLines.isEmpty &&
                earliestEnd == null &&
                (extraMin ?? 0) <= 0 &&
                !(breakdownMap?.values.any((value) => value is num) ?? false)) {
              return const SizedBox.shrink();
            }
            final hasRealSecDeficit = missing != null &&
                missing > 0 &&
                missing < 60 &&
                !(missing == 1 && feasibility?['status'] != 'deficit');
            final compactBudgetSummary = (missing != null && missing >= 60)
                ? 'Thiếu khoảng ${(missing / 60).ceil()} phút trước hạn.'
                : hasRealSecDeficit
                    ? 'Còn thiếu $missing giây trước hạn.'
                    : (longest != null &&
                            longest >= 0 &&
                            scoped?['required_slot_seconds'] is num)
                        ? 'Khung rảnh liên tục dài nhất ${(longest / 60).floor()} phút.'
                        : (summaryLines.isNotEmpty
                            ? summaryLines.first
                            : 'Xem chi tiết thời lượng để biết lý do.');
            if (!_showBudgetDetails) {
              return MelbelCard(
                tone: MelbelCardTone.amber,
                elevated: false,
                borderRadius: MelbelMetrics.miniCardRadius,
                padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        compactBudgetSummary,
                        style: textTheme.bodySmall?.copyWith(
                          color: palette.onAmberSoft,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    IconButton(
                      key: const ValueKey('comparison-budget-info-toggle'),
                      tooltip: 'Xem chi tiết thời lượng',
                      onPressed: () => setState(() => _showBudgetDetails = true),
                      icon: Icon(
                        Icons.info_outline_rounded,
                        size: 20,
                        color: palette.onAmberSoft,
                      ),
                    ),
                  ],
                ),
              );
            }
            return MelbelCard(
              key: const ValueKey('comparison-budget-breakdown'),
              tone: MelbelCardTone.amber,
              elevated: false,
              borderRadius: MelbelMetrics.miniCardRadius,
              padding: const EdgeInsets.fromLTRB(12, 6, 4, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Vì sao cần điều chỉnh?',
                          style: textTheme.titleSmall?.copyWith(
                            color: palette.onAmberSoft,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      IconButton(
                        key: const ValueKey('comparison-budget-info-toggle'),
                        tooltip: 'Thu gọn chi tiết thời lượng',
                        onPressed: () =>
                            setState(() => _showBudgetDetails = false),
                        icon: Icon(
                          Icons.info_rounded,
                          size: 20,
                          color: palette.onAmberSoft,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: MelbelBudgetBreakdownView(
                      breakdown: breakdownMap,
                      showWholePlanTotal: timedDetails.isNotEmpty,
                      longestSlotMinutes:
                          longest == null || longest < 0 ? null : longest ~/ 60,
                      summaryLines: summaryLines,
                      requiredMinutes:
                          reqSec == null ? null : (reqSec / 60).ceil(),
                      availableMinutes:
                          availSec == null ? null : (availSec / 60).floor(),
                      earliestFeasibleEndAt: earliestEnd,
                      suggestedExtraFreeMinutesPerDay: extraMin,
                    ),
                  ),
                ],
              ),
            );
          }(),
        ],
        if (_busy)
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: const LinearProgressIndicator(minHeight: 6),
          ),
        if (_error != null)
          MelbelCard(
            borderRadius: MelbelMetrics.cardRadius,
            tone: MelbelCardTone.amber,
            elevated: false,
            flatSpecShadow: false,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(_error!, textAlign: TextAlign.start),
              if (widget.session != null && widget.trigger == 'user_reschedule')
                TextButton.icon(
                  onPressed: _busy ? null : _continueRescheduleForSameSession,
                  icon: const Icon(Icons.edit_calendar_outlined),
                  label: const Text('Sửa yêu cầu đổi lịch'),
                ),
            ]),
          ),
        if (_notice != null && _error == null)
          MelbelCard(
            key: _savedAvailabilityStillBlockedReason != null
                ? const ValueKey('availability-saved-still-blocked-card')
                : null,
            borderRadius: MelbelMetrics.cardRadius,
            tone: _savedAvailabilityStillBlockedReason != null ||
                    !canApply
                ? MelbelCardTone.amber
                : MelbelCardTone.sage,
            elevated: false,
            flatSpecShadow: false,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(_notice!, textAlign: TextAlign.start),
                if (_savedAvailabilityStillBlockedReason != null &&
                    widget.session != null &&
                    ((_proposal?['target_task_id'] as String?) ??
                            widget.taskId ??
                            widget.session?.taskId) !=
                        null) ...[
                  const SizedBox(height: 10),
                  SecondaryCta(
                    key: const ValueKey('continue-same-session-reschedule'),
                    label: 'Đổi giờ khác cho phiên này',
                    icon: Icons.edit_calendar_outlined,
                    height: 44,
                    onPressed:
                        _busy ? null : _continueRescheduleForSameSession,
                  ),
                ],
              ],
            ),
          ),
        if (_cached)
          const Align(
            alignment: Alignment.centerLeft,
            child: MelbelStatusPill(
              label: 'Bản lưu trên máy · cần mạng để duyệt',
              icon: Icons.cloud_off_outlined,
              tone: MelbelCardTone.muted,
            ),
          ),
        if (!manualOverlap && (_error == null || diffEntries.isNotEmpty))
        Row(
          children: [
            const Expanded(child: Eyebrow('Lịch đề xuất')),
            if (canApply && !isEmptyNoOpProposal && proposal != null)
              IconButton(
                tooltip: 'Duyệt bằng giọng nói',
                icon: const Icon(Icons.mic_rounded),
                onPressed: _busy ? null : () => _approveByVoice(proposal),
              ),
            if (diffEntries.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(right: 4),
                child: Text(
                  '${diffEntries.length} thay đổi',
                  style: textTheme.labelSmall?.copyWith(
                    color: palette.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            if (pending && needsAdjustment && _error == null && requestProblem == null)
              IconButton(
                tooltip: 'Tính lại phương án',
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                onPressed: _busy ? null : () => _act('rebuild'),
                icon: Icon(
                  Icons.refresh_rounded,
                  size: 20,
                  color: palette.accentInk,
                ),
              ),
          ],
        ),
        if (proposal == null && !_busy && _error == null)
          Builder(builder: (context) {
            final isDark = Theme.of(context).brightness == Brightness.dark;
            return MelbelCard(
              color: MelbelCalmSurface.warmCard(isDark),
              elevated: false,
              flatSpecShadow: false,
              borderRadius: MelbelMetrics.cardRadius,
              child: Row(
                children: [
                  Icon(
                    Icons.event_available_outlined,
                    size: 20,
                    color: palette.accentInk,
                  ),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Text(
                      'Chưa có đề xuất đổi lịch.',
                      textAlign: TextAlign.start,
                    ),
                  ),
                ],
              ),
            );
          }),
        if (proposal != null && diffEntries.isEmpty && !manualOverlap)
          MelbelCard(
            key: const ValueKey('comparison-empty-changes'),
            tone: needsAdjustment ? MelbelCardTone.amber : MelbelCardTone.sage,
            elevated: false,
            child: Row(
              children: [
                Icon(
                  needsAdjustment
                      ? Icons.event_busy_outlined
                      : Icons.event_available_outlined,
                  color: needsAdjustment
                      ? palette.onAmberSoft
                      : palette.onSageSoft,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    needsAdjustment
                        ? 'Chưa xếp được phiên mới. Lịch hiện tại vẫn được giữ nguyên.'
                        : 'Không có phiên nào thay đổi trong phương án này.',
                    style: textTheme.bodyMedium?.copyWith(
                      color: needsAdjustment
                          ? palette.onAmberSoft
                          : palette.onSageSoft,
                    ),
                  ),
                ),
              ],
            ),
          ),
        if (proposal != null && diffEntries.isNotEmpty && !manualOverlap)
          Builder(builder: (context) {
            final isDark = Theme.of(context).brightness == Brightness.dark;
            return MelbelCard(
              color: MelbelCalmSurface.warmCard(isDark),
              elevated: false,
              flatSpecShadow: false,
              borderRadius: MelbelMetrics.cardRadius,
              padding: const EdgeInsets.all(14),
              child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (sharedDay != null) ...[
                  Align(
                    alignment: Alignment.centerLeft,
                    child: MelbelStatusPill(
                      label:
                          MaterialLocalizations.of(context).formatCompactDate(
                        sharedDay,
                      ),
                      icon: Icons.calendar_today_outlined,
                      tone: MelbelCardTone.muted,
                    ),
                  ),
                  const SizedBox(height: 10),
                ],
                for (var i = 0; i < visibleCount; i++) ...[
                  if (i > 0)
                    Divider(
                      height: 16,
                      thickness: 1,
                      color: palette.hairline,
                    ),
                  _DiffEntryRow(entry: diffEntries[i]),
                ],
                if (diffEntries.length > 3) ...[
                  Divider(
                    height: 16,
                    thickness: 1,
                    color: palette.hairline,
                  ),
                  Center(
                    child: TextButton.icon(
                      style: TextButton.styleFrom(
                        minimumSize: const Size(48, 44),
                      ),
                      onPressed: () =>
                          setState(() => _showAllChanges = !_showAllChanges),
                      icon: Icon(
                        _showAllChanges
                            ? Icons.expand_less_rounded
                            : Icons.expand_more_rounded,
                        size: 18,
                      ),
                      label: Text(
                        _showAllChanges
                            ? 'Thu gọn'
                            : 'Xem thêm ${diffEntries.length - 3} thay đổi',
                      ),
                    ),
                  ),
                ],
              ],
            ),
          );
          }),
      ],
    );
  }
}

class _ScheduleStatusBanner extends StatelessWidget {
  const _ScheduleStatusBanner({
    required this.headline,
    required this.tone,
    required this.expression,
    required this.expanded,
    this.hint,
    this.explanation,
    this.onToggleExplanation,
  });

  final String headline;
  final String? hint;
  final MelbelCardTone tone;
  final CatExpression expression;
  final String? explanation;
  final bool expanded;
  final VoidCallback? onToggleExplanation;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final isAmber = tone == MelbelCardTone.amber;
    final headlineColor = isAmber ? palette.onAmberSoft : palette.onSageSoft;
    final subColor = isAmber
        ? palette.onAmberSoft.withValues(alpha: 0.85)
        : palette.onSurfaceVariant;

    return MelbelCard(
      tone: tone,
      elevated: false,
      flatSpecShadow: false,
      borderRadius: MelbelMetrics.cardRadius,
      padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              MelbelMascot(
                expression: expression,
                width: 52,
                height: 46,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      headline,
                      textAlign: TextAlign.start,
                      style: textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: headlineColor,
                      ),
                    ),
                    if (hint != null) ...[
                      const SizedBox(height: 2),
                      Text(
                        hint!,
                        textAlign: TextAlign.start,
                        style: textTheme.bodySmall?.copyWith(
                          color: subColor,
                          height: 1.4,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (onToggleExplanation != null)
                IconButton(
                  tooltip: expanded ? 'Ẩn chi tiết' : 'Xem giải thích',
                  constraints:
                      const BoxConstraints(minWidth: 48, minHeight: 48),
                  onPressed: onToggleExplanation,
                  icon: Icon(
                    expanded
                        ? Icons.expand_less_rounded
                        : Icons.info_outline_rounded,
                    color: isAmber ? palette.amberInk : palette.accentInk,
                  ),
                ),
            ],
          ),
          AnimatedSize(
            duration: reducedMotion
                ? Duration.zero
                : const Duration(milliseconds: 200),
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: !expanded || explanation == null
                ? const SizedBox(width: double.infinity, height: 0)
                : Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: palette.surface.withValues(alpha: 0.68),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Text(
                        explanation!,
                        textAlign: TextAlign.start,
                        style: textTheme.bodySmall?.copyWith(
                          color: palette.onSurface,
                          height: 1.5,
                        ),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

class _ScheduleDiffEntry {
  const _ScheduleDiffEntry({
    required this.icon,
    this.oldRange,
    this.newRange,
    this.text,
  });

  final IconData icon;
  final String? oldRange;
  final String? newRange;
  final String? text;
}

class _DiffEntryRow extends StatelessWidget {
  const _DiffEntryRow({required this.entry});

  final _ScheduleDiffEntry entry;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;

    if (entry.oldRange != null && entry.newRange != null) {
      return Row(
        children: [
          Flexible(
            child: Text(
              entry.oldRange!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textTheme.bodySmall?.copyWith(
                color: palette.onSurfaceVariant,
                decoration: TextDecoration.lineThrough,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Icon(
              Icons.arrow_forward_rounded,
              size: 16,
              color: palette.accentInk,
            ),
          ),
          Flexible(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: palette.sageSoft,
                borderRadius: BorderRadius.circular(10),
              ),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  entry.newRange!,
                  maxLines: 1,
                  style: textTheme.labelMedium?.copyWith(
                    color: palette.onSageSoft,
                    fontWeight: FontWeight.w700,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    }

    return Row(
      children: [
        Icon(entry.icon, size: 18, color: palette.accentInk),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            entry.newRange != null && entry.text != null
                ? '${entry.text}: ${entry.newRange}'
                : (entry.text ?? entry.newRange ?? ''),
            textAlign: TextAlign.start,
            style: textTheme.bodyMedium?.copyWith(
              color: palette.onSurface,
              fontWeight: FontWeight.w600,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );
  }
}

class AvailabilityAdjustmentOutcome {
  const AvailabilityAdjustmentOutcome({
    required this.proposalId,
    required this.addedSlotLabel,
    required this.updatedAvailability,
  });

  final String proposalId;
  final String addedSlotLabel;
  final Map<String, dynamic> updatedAvailability;
}

class AvailabilityAdjustmentScreen extends StatefulWidget {
  const AvailabilityAdjustmentScreen({
    required this.taskId,
    this.api,
    this.calendarApi,
    this.session,
    this.intentSummary,
    this.initialDate,
    this.initialStart,
    this.initialEnd,
    this.onSaved,
    super.key,
  });

  final String taskId;
  final ApiClient? api;
  final CalendarApi? calendarApi;
  final FocusSessionInfo? session;
  final String? intentSummary;
  final DateTime? initialDate;
  final TimeOfDay? initialStart;
  final TimeOfDay? initialEnd;
  final ValueChanged<AvailabilityAdjustmentOutcome>? onSaved;

  static (int, int)? _parseClock(String? raw) {
    final m = RegExp(r'^(\d{1,2}):(\d{2})').firstMatch((raw ?? '').trim());
    if (m == null) return null;
    final h = int.tryParse(m[1]!);
    final min = int.tryParse(m[2]!);
    if (h == null || min == null || h < 0 || h > 23 || min < 0 || min > 59) {
      return null;
    }
    return (h, min);
  }

  /// Chuẩn hóa và gộp các khung giờ chồng lấn hoặc liền kề trong cùng một ngày
  /// trước khi gửi `changes.availability` lên UF6 (`/settings/change-requests`).
  @visibleForTesting
  static List<Map<String, String>> mergeDayIntervals(
    List<Map<String, dynamic>> rawIntervals,
  ) {
    final parsed = <({int startMin, int endMin})>[];
    for (final item in rawIntervals) {
      final s = _parseClock(item['start_local'] as String?);
      final e = _parseClock(item['end_local'] as String?);
      if (s == null || e == null) continue;
      final startMin = s.$1 * 60 + s.$2;
      final endMin = e.$1 * 60 + e.$2;
      if (endMin > startMin) {
        parsed.add((startMin: startMin, endMin: endMin));
      }
    }
    parsed.sort((a, b) => a.startMin != b.startMin
        ? a.startMin.compareTo(b.startMin)
        : a.endMin.compareTo(b.endMin));
    final merged = <({int startMin, int endMin})>[];
    for (final item in parsed) {
      if (merged.isEmpty || item.startMin > merged.last.endMin) {
        merged.add(item);
      } else if (item.endMin > merged.last.endMin) {
        merged[merged.length - 1] = (
          startMin: merged.last.startMin,
          endMin: item.endMin,
        );
      }
    }
    String fmt(int m) =>
        '${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}';
    return [
      for (final item in merged)
        {'start_local': fmt(item.startMin), 'end_local': fmt(item.endMin)},
    ];
  }

  @override
  State<AvailabilityAdjustmentScreen> createState() =>
      _AvailabilityAdjustmentScreenState();
}

class _AvailabilityAdjustmentScreenState
    extends State<AvailabilityAdjustmentScreen> {
  late final ApiClient _api = widget.api ?? ApiClient();
  late final CalendarApi _calendarApi =
      widget.calendarApi ?? CalendarApi(client: _api);
  late DateTime _date;
  late TimeOfDay _start;
  late TimeOfDay _end;
  bool _busy = false;
  String? _error;
  bool _loadingSuggestions = false;
  CalendarFreeSlotSuggestionsResult? _suggestionsResult;
  DateTime? _taskDeadline;
  CalendarFreeSlotSuggestion? _selectedSuggestion;
  bool _showAllDaysSuggestions = false;

  @override
  void initState() {
    super.initState();
    _date = widget.initialDate != null
        ? DateUtils.dateOnly(widget.initialDate!)
        : DateUtils.dateOnly(DateTime.now().add(const Duration(days: 1)));
    _start = widget.initialStart ?? const TimeOfDay(hour: 18, minute: 0);
    _end = widget.initialEnd ?? const TimeOfDay(hour: 19, minute: 0);
    if (widget.api != null ||
        widget.calendarApi != null ||
        ApiSession.current != null) {
      unawaited(_loadCalendarSuggestions());
    }
  }

  Future<void> _loadCalendarSuggestions() async {
    if (_loadingSuggestions) return;
    setState(() => _loadingSuggestions = true);
    DateTime? deadline;
    final confirmedBusy = <({DateTime start, DateTime end})>[];
    try {
      final task = await _api.getData(
        '/tasks/${Uri.encodeComponent(widget.taskId)}',
      );
      final tc = task['time_constraint'];
      if (tc is Map) {
        final rawDeadline = (tc['deadline_at'] ?? tc['end_at']) as String?;
        if (rawDeadline != null) {
          deadline = DateTime.tryParse(rawDeadline)?.toLocal();
        }
      }
      final rawSessions = task['sessions'];
      if (rawSessions is List) {
        for (final item in rawSessions.whereType<Map>()) {
          final status = item['status'] as String?;
          if (status != 'scheduled' && status != 'in_progress') continue;
          final s = DateTime.tryParse(item['scheduled_start'] as String? ?? '');
          final e = DateTime.tryParse(item['scheduled_end'] as String? ?? '');
          if (s != null && e != null && e.isAfter(s)) {
            confirmedBusy.add((start: s, end: e));
          }
        }
      }
    } catch (_) {
      // Lỗi đọc task không chặn việc thử tải gợi ý Google Calendar.
    }

    final now = DateTime.now();
    final windowEnd = (deadline != null && deadline.isAfter(now))
        ? deadline
        : (deadline ?? now.add(const Duration(days: 7)));
    final minSlotMinutes = widget.session != null
        ? widget.session!.scheduledEnd
            .difference(widget.session!.scheduledStart)
            .inMinutes
            .clamp(15, 120)
        : 30;
    final result = await _calendarApi.fetchFreeSlotSuggestionsWithStatus(
      windowStart: now,
      windowEnd: windowEnd,
      minSlotMinutes: minSlotMinutes,
      maxSuggestions: 12,
      confirmedBusy: confirmedBusy,
    );
    if (!mounted) return;

    CalendarFreeSlotSuggestionsResult filtered = result;
    if (result.status == CalendarFreeSlotSuggestionsStatus.ready) {
      final kept = result.suggestions.where((s) {
        final localStart = s.start.toLocal();
        final localEnd = s.end.toLocal();
        if (!localEnd.isAfter(now)) return false;
        if (deadline != null && localEnd.isAfter(deadline)) return false;
        for (final busy in confirmedBusy) {
          if (localStart.isBefore(busy.end.toLocal()) &&
              localEnd.isAfter(busy.start.toLocal())) {
            return false;
          }
        }
        return true;
      }).toList(growable: false);
      filtered = kept.isEmpty
          ? const CalendarFreeSlotSuggestionsResult(
              status: CalendarFreeSlotSuggestionsStatus.empty,
              message:
                  'Chưa có khe rảnh trống phù hợp trên Google Calendar trước hạn chót. Bạn có thể tự chọn khung giờ bên dưới.',
            )
          : CalendarFreeSlotSuggestionsResult(
              status: CalendarFreeSlotSuggestionsStatus.ready,
              suggestions: kept,
            );
    }

    setState(() {
      _taskDeadline = deadline;
      _loadingSuggestions = false;
      _suggestionsResult = filtered;
      _showAllDaysSuggestions = false;
    });
  }

  void _applySuggestion(CalendarFreeSlotSuggestion suggestion) {
    final localStart = suggestion.start.toLocal();
    final localEnd = suggestion.end.toLocal();
    setState(() {
      _date = DateUtils.dateOnly(localStart);
      _start = TimeOfDay.fromDateTime(localStart);
      _end = TimeOfDay.fromDateTime(localEnd);
      _selectedSuggestion = suggestion;
      _error = null;
    });
    showMelbelSnackBar(
      context,
      'Đã điền khung giờ gợi ý. Kiểm tra lại rồi bấm "Tạo phương án giờ rảnh".',
    );
  }

  String _formatSuggestionChip(CalendarFreeSlotSuggestion s) {
    final st = s.start.toLocal();
    final en = s.end.toLocal();
    final dayLabel =
        '${st.day.toString().padLeft(2, '0')}/${st.month.toString().padLeft(2, '0')}';
    return '$dayLabel · ${_clock(TimeOfDay.fromDateTime(st))}–${_clock(TimeOfDay.fromDateTime(en))}';
  }

  String _clock(TimeOfDay time) =>
      '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';

  Future<void> _save() async {
    if (_busy) return;
    final startMinutes = _start.hour * 60 + _start.minute;
    final endMinutes = _end.hour * 60 + _end.minute;
    if (endMinutes <= startMinutes) {
      setState(() => _error = 'Giờ kết thúc phải sau giờ bắt đầu.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final task = await _api.getData(
        '/tasks/${Uri.encodeComponent(widget.taskId)}',
      );
      final availability = await _loadTaskAvailabilityForEdit(_api, task);
      final dateKey =
          '${_date.year.toString().padLeft(4, '0')}-${_date.month.toString().padLeft(2, '0')}-${_date.day.toString().padLeft(2, '0')}';
      final weekdayRules = (availability['weekly_rules'] as List? ?? const [])
          .whereType<Map>()
          .where((rule) => rule['weekday'] == _date.weekday)
          .map((rule) => {
                'start_local': rule['start_local'],
                'end_local': rule['end_local'],
              })
          .toList();
      final overrides = (availability['date_overrides'] as List? ?? const [])
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList();
      final existingIndex = overrides.indexWhere(
        (item) => item['date'] == dateKey,
      );
      final baseIntervals = existingIndex >= 0
          ? (overrides[existingIndex]['intervals'] as List? ?? const [])
              .whereType<Map>()
              .map((interval) => {
                    'start_local': interval['start_local'],
                    'end_local': interval['end_local'],
                  })
              .toList()
          : weekdayRules;
      final addedInterval = {
        'start_local': _clock(_start),
        'end_local': _clock(_end),
      };
      if (baseIntervals.any((item) =>
          item['start_local'] == addedInterval['start_local'] &&
          item['end_local'] == addedInterval['end_local'])) {
        throw const ApiException('Khung giờ này đã có trong lịch rảnh.');
      }
      final mergedIntervals = AvailabilityAdjustmentScreen.mergeDayIntervals([
        ...baseIntervals,
        addedInterval,
      ]);
      final override = {'date': dateKey, 'intervals': mergedIntervals};
      if (existingIndex >= 0) {
        overrides[existingIndex] = override;
      } else {
        overrides.add(override);
      }
      final updatedAvailability = {
        'timezone': availability['timezone'],
        'weekly_rules': availability['weekly_rules'],
        'date_overrides': overrides,
      };
      final payload = {
        'target_task_id': widget.taskId,
        'expected_task_revision': task['revision'],
        'changes': {'availability': updatedAvailability},
      };
      const path = '/settings/change-requests';
      final result = await _api.postData(
        path,
        data: payload,
        idempotencyKey: ApiClient.stableIdempotencyKey(
          'task_availability_${widget.taskId}',
          payload.toString(),
        ),
      );
      final proposalId = result['pending_proposal_id'] as String?;
      if (proposalId == null || proposalId.isEmpty) {
        throw const ApiException('Chưa nhận được phương án UF6 để xem lại.');
      }
      final addedSlotLabel =
          '${_date.day.toString().padLeft(2, '0')}/${_date.month.toString().padLeft(2, '0')} · ${_clock(_start)}–${_clock(_end)}';
      widget.onSaved?.call(
        AvailabilityAdjustmentOutcome(
          proposalId: proposalId,
          addedSlotLabel: addedSlotLabel,
          updatedAvailability: updatedAvailability,
        ),
      );
      if (mounted) Navigator.of(context).pop(proposalId);
    } on ApiException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } catch (_) {
      if (mounted) setState(() => _error = 'Chưa cập nhật được giờ rảnh.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pickDate() async {
    final value = await showDatePicker(
      context: context,
      initialDate: _date,
      firstDate: DateUtils.dateOnly(DateTime.now()),
      lastDate: DateTime.now().add(const Duration(days: 365)),
    );
    if (value != null && mounted) {
      setState(() {
        _date = value;
        _selectedSuggestion = null;
        _showAllDaysSuggestions = false;
      });
    }
  }

  Future<void> _pickTime({required bool start}) async {
    final value = await showMelbelTimePicker(
      context: context,
      helpText: start ? 'Giờ bắt đầu' : 'Giờ kết thúc',
      initialTime: start ? _start : _end,
    );
    if (value == null || !mounted) return;
    setState(() {
      if (start) {
        _start = value;
        final startMin = value.hour * 60 + value.minute;
        final endMin = _end.hour * 60 + _end.minute;
        if (startMin >= endMin) {
          final bumped = (startMin + 120).clamp(0, 23 * 60 + 55);
          _end = TimeOfDay(hour: bumped ~/ 60, minute: bumped % 60);
        }
      } else {
        _end = value;
      }
      _selectedSuggestion = null;
      _error = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final cleanIntent = widget.intentSummary?.trim();
    final hasPreservedContext = widget.session != null ||
        (cleanIntent != null && cleanIntent.isNotEmpty);
    return FocusReviewPage(
      title: 'Mở thêm giờ rảnh',
      bottomBar: Container(
        decoration: BoxDecoration(
          color: palette.elevatedSurface,
          border: Border(top: BorderSide(color: palette.hairline, width: 1)),
        ),
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 14),
            child: PrimaryCta(
              label: 'Tạo phương án giờ rảnh',
              onPressed: _busy ? null : _save,
            ),
          ),
        ),
      ),
      children: [
        const ReviewHeader(
          'Thêm một khung giờ',
          null,
        ),
        if (hasPreservedContext) ...[
          if (widget.session case final session?)
            ReviewSessionCard(session: session, showSchedule: true),
          if (cleanIntent != null && cleanIntent.isNotEmpty)
            MelbelCard(
              key: const ValueKey('availability-preserved-intent-card'),
              tone: MelbelCardTone.muted,
              elevated: false,
              borderRadius: MelbelMetrics.miniCardRadius,
              padding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.swap_horiz_rounded,
                    size: 18,
                    color: context.melbel.accentInk,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Đang giữ yêu cầu dời lịch: $cleanIntent',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: context.melbel.onSurface,
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                  ),
                ],
              ),
            ),
        ],
        if (_loadingSuggestions || _suggestionsResult != null)
          _buildCalendarSuggestionsCard(context),
        TextButton.icon(
          onPressed: _busy ? null : _pickDate,
          icon: const Icon(Icons.calendar_today_outlined),
          label:
              Text(MaterialLocalizations.of(context).formatMediumDate(_date)),
        ),
          Wrap(
            spacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              OutlinedButton.icon(
                onPressed: _busy ? null : () => _pickTime(start: true),
                icon: const Icon(Icons.play_arrow_rounded, size: 18),
                label: Text('Bắt đầu: ${_clock(_start)}'),
              ),
              const Icon(Icons.arrow_forward_rounded, size: 18),
              OutlinedButton.icon(
                onPressed: _busy ? null : () => _pickTime(start: false),
                icon: const Icon(Icons.stop_rounded, size: 18),
                label: Text('Kết thúc: ${_clock(_end)}'),
              ),
            ],
          ),
          if (_error != null) Text(_error!),
          if (_busy) const LinearProgressIndicator(),
        ],
      );
  }

  Widget _buildCalendarSuggestionsCard(BuildContext context) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final result = _suggestionsResult;

    if (_loadingSuggestions) {
      return MelbelCard(
        key: const ValueKey('uf6-calendar-suggestions-card'),
        tone: MelbelCardTone.muted,
        elevated: false,
        borderRadius: MelbelMetrics.miniCardRadius,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Đang tải gợi ý từ Google Calendar…',
                style: textTheme.bodySmall?.copyWith(
                  color: palette.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (result == null) return const SizedBox.shrink();

    if (result.status != CalendarFreeSlotSuggestionsStatus.ready) {
      final icon = switch (result.status) {
        CalendarFreeSlotSuggestionsStatus.needsReconnect =>
          Icons.link_off_rounded,
        CalendarFreeSlotSuggestionsStatus.error => Icons.cloud_off_outlined,
        CalendarFreeSlotSuggestionsStatus.notConnected =>
          Icons.event_note_outlined,
        _ => Icons.event_busy_outlined,
      };
      final tone = result.status == CalendarFreeSlotSuggestionsStatus.needsReconnect ||
              result.status == CalendarFreeSlotSuggestionsStatus.error
          ? MelbelCardTone.amber
          : MelbelCardTone.muted;
      final canRetry =
          result.status != CalendarFreeSlotSuggestionsStatus.notConnected;
      return MelbelCard(
        key: const ValueKey('uf6-calendar-suggestions-card'),
        tone: tone,
        elevated: false,
        borderRadius: MelbelMetrics.miniCardRadius,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  icon,
                  size: 18,
                  color: tone == MelbelCardTone.amber
                      ? palette.amberInk
                      : palette.accentInk,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    result.message ??
                        'Chưa có gợi ý Google Calendar. Bạn vẫn có thể nhập giờ rảnh thủ công bên dưới.',
                    style: textTheme.bodySmall?.copyWith(
                      color: palette.onSurface,
                    ),
                  ),
                ),
              ],
            ),
            if (result.status ==
                    CalendarFreeSlotSuggestionsStatus.needsReconnect ||
                canRetry) ...[
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  if (result.status ==
                      CalendarFreeSlotSuggestionsStatus.needsReconnect)
                    FilledButton.tonalIcon(
                      key: const ValueKey('uf6-calendar-suggestions-reconnect'),
                      onPressed: _busy
                          ? null
                          : () async {
                              await Navigator.of(context).push(
                                MaterialPageRoute<void>(
                                  builder: (_) => const CalendarConnectScreen(),
                                ),
                              );
                              if (mounted) await _loadCalendarSuggestions();
                            },
                      icon: const Icon(Icons.link_rounded, size: 16),
                      label: const Text('Kết nối lại'),
                    ),
                  if (canRetry)
                    TextButton.icon(
                      key: const ValueKey('uf6-calendar-suggestions-retry'),
                      onPressed: _busy ? null : _loadCalendarSuggestions,
                      icon: const Icon(Icons.refresh_rounded, size: 16),
                      label: const Text('Thử lại'),
                    ),
                ],
              ),
            ],
          ],
        ),
      );
    }

    final allSlots = result.suggestions;
    final dayMatches = allSlots
        .where((s) => DateUtils.isSameDay(s.start.toLocal(), _date))
        .toList(growable: false);
    final showingDayFilter = dayMatches.isNotEmpty && !_showAllDaysSuggestions;
    final visibleSlots = showingDayFilter ? dayMatches : allSlots;
    final dateLabel =
        '${_date.day.toString().padLeft(2, '0')}/${_date.month.toString().padLeft(2, '0')}';

    return MelbelCard(
      key: const ValueKey('uf6-calendar-suggestions-card'),
      tone: MelbelCardTone.amber,
      elevated: false,
      borderRadius: MelbelMetrics.miniCardRadius,
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                Icons.auto_awesome_outlined,
                size: 16,
                color: palette.amberInk,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Gợi ý từ Google Calendar',
                  style: textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w800,
                    color: palette.onSurface,
                  ),
                ),
              ),
              const MelbelStatusPill(
                label: 'Gợi ý',
                tone: MelbelCardTone.amber,
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            dayMatches.isEmpty
                ? 'Ngày $dateLabel chưa có khe trống — gợi ý ngày khác trước hạn:'
                : 'Chạm để điền sẵn ngày và giờ (chưa tự lưu)',
            style: textTheme.bodySmall?.copyWith(
              color: palette.onSurfaceVariant,
            ),
          ),
          if (_taskDeadline != null) ...[
            const SizedBox(height: 2),
            Text(
              'Trước hạn chót: ${_taskDeadline!.day.toString().padLeft(2, '0')}/${_taskDeadline!.month.toString().padLeft(2, '0')} · ${_clock(TimeOfDay.fromDateTime(_taskDeadline!))}',
              style: textTheme.labelSmall?.copyWith(
                color: palette.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (var i = 0; i < visibleSlots.length; i++)
                ChoiceChip(
                  key: ValueKey('uf6-calendar-suggestion-chip-$i'),
                  avatar: Icon(
                    Icons.schedule_rounded,
                    size: 16,
                    color: palette.amberInk,
                  ),
                  label: Text(_formatSuggestionChip(visibleSlots[i])),
                  selected: _selectedSuggestion != null &&
                      _selectedSuggestion!.start
                          .isAtSameMomentAs(visibleSlots[i].start) &&
                      _selectedSuggestion!.end
                          .isAtSameMomentAs(visibleSlots[i].end),
                  onSelected: _busy
                      ? null
                      : (_) => _applySuggestion(visibleSlots[i]),
                ),
            ],
          ),
          if (dayMatches.isNotEmpty && allSlots.length > dayMatches.length) ...[
            const SizedBox(height: 4),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: _busy
                    ? null
                    : () => setState(
                          () => _showAllDaysSuggestions =
                              !_showAllDaysSuggestions,
                        ),
                child: Text(
                  _showAllDaysSuggestions
                      ? 'Chỉ xem ngày $dateLabel'
                      : 'Xem tất cả (${allSlots.length})',
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

Future<Map<String, dynamic>> _loadTaskAvailabilityForEdit(
  ApiClient api,
  Map<String, dynamic> task,
) async {
  final scoped = task['availability'];
  if (scoped is Map<String, dynamic>) return scoped;
  final reference = task['availability_ref'];
  if (reference is! Map) {
    throw const ApiException(
      'Công việc chưa có cấu hình giờ rảnh để mở rộng an toàn.',
    );
  }
  final shared = await api.getData('/availability');
  if (shared['availability_id'] != reference['availability_id'] ||
      shared['revision'] != reference['revision']) {
    throw const ApiException(
      'Nguồn giờ rảnh đã đổi. Hãy tải lại phương án trước khi sửa.',
    );
  }
  return shared;
}

/// Bảng quản lý lịch đã chốt bất kỳ lúc nào: đổi giờ thủ công, nhờ AI xếp lại
/// tự động (có thể gõ hoặc nói yêu cầu), hoặc xóa công việc.
Future<bool> showMelbelSessionManageSheet(
  BuildContext context, {
  required FocusSessionInfo session,
  ApiClient? api,
}) async {
  final client = api ?? ApiClient();
  final taskId = session.taskId;
  final choice = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (sheetContext) {
      final palette = sheetContext.melbel;
      final textTheme = Theme.of(sheetContext).textTheme;
      final title = session.taskTitle != 'Phiên tập trung'
          ? session.taskTitle
          : session.stepTitle;
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Chỉnh lịch phiên đã chốt',
                      style: textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: palette.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.bodySmall?.copyWith(
                        color: palette.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              if (taskId != null && taskId.isNotEmpty) ...[
                ListTile(
                  key: const ValueKey('session-manage-manual-time'),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                  leading: Icon(
                    Icons.edit_calendar_outlined,
                    color: palette.accentInk,
                  ),
                  title: const Text('Đổi ngày & giờ thủ công'),
                  subtitle: Text(
                    'Tự chọn ngày và khung giờ mới theo ý bạn',
                    style: textTheme.bodySmall?.copyWith(
                      color: palette.onSurfaceVariant,
                    ),
                  ),
                  onTap: () => Navigator.pop(sheetContext, 'manual'),
                ),
                ListTile(
                  key: const ValueKey('session-manage-ai-reschedule'),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                  leading: Icon(
                    Icons.auto_awesome_outlined,
                    color: palette.accentInk,
                  ),
                  title: const Text('Xếp lại tự động (AI)'),
                  subtitle: Text(
                    'Gõ hoặc nói mong muốn để AI tìm khe rảnh mới',
                    style: textTheme.bodySmall?.copyWith(
                      color: palette.onSurfaceVariant,
                    ),
                  ),
                  onTap: () => Navigator.pop(sheetContext, 'ai'),
                ),
                ListTile(
                  key: const ValueKey('session-manage-delete'),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                  leading: Icon(
                    Icons.delete_outline_rounded,
                    color: palette.amberInk,
                  ),
                  title: const Text('Xóa công việc'),
                  subtitle: Text(
                    'Xóa công việc và các phiên đang chờ khỏi lịch',
                    style: textTheme.bodySmall?.copyWith(
                      color: palette.onSurfaceVariant,
                    ),
                  ),
                  onTap: () => Navigator.pop(sheetContext, 'delete'),
                ),
              ] else
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    'Phiên này chưa gắn mã công việc để chỉnh trực tiếp.',
                    style: textTheme.bodyMedium?.copyWith(
                      color: palette.onSurfaceVariant,
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
    },
  );
  if (choice == null || !context.mounted || taskId == null || taskId.isEmpty) {
    return false;
  }

  if (choice == 'delete') {
    final title = session.taskTitle != 'Phiên tập trung'
        ? session.taskTitle
        : session.stepTitle;
    return confirmAndDeleteTask(
      context,
      taskId: taskId,
      taskTitle: title,
      taskRevision: session.taskRevision,
      api: client,
    );
  }

  if (choice == 'manual') {
    Map<String, dynamic>? capturedManualEdits;
    final proposalId = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => ManualTaskTimeRescheduleScreen(
          session: session,
          api: client,
          onManualEditsCreated: (edits) => capturedManualEdits = edits,
        ),
      ),
    );
    if (!context.mounted || proposalId == null) return false;
    final applied = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => ScheduleComparisonScreen(
          reason: 'Đổi giờ thủ công',
          trigger: 'user_reschedule',
          proposalId: proposalId,
          taskId: taskId,
          session: session,
          manualEdits: capturedManualEdits,
          api: AdaptationApi(client),
        ),
      ),
    );
    return applied == true;
  }

  if (choice == 'ai') {
    final note = await _askReschedulePreference(context, deadline: session.deadline);
    if (!context.mounted || note == null) return false;
    final trimmed = note.trim();
    final applied = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => ScheduleComparisonScreen(
          reason: 'Đổi lịch theo yêu cầu',
          trigger: 'user_reschedule',
          taskId: taskId,
          session: session,
          requestText: trimmed.isEmpty ? null : trimmed,
          api: AdaptationApi(client),
        ),
      ),
    );
    return applied == true;
  }

  return false;
}

@visibleForTesting
Future<String?> debugAskReschedulePreference(
  BuildContext context, {
  DateTime? deadline,
  String? initial,
  PlanCommandListener? listener,
}) =>
    _askReschedulePreference(
      context,
      deadline: deadline,
      initial: initial,
      listener: listener,
    );

Future<String?> _askReschedulePreference(
  BuildContext context, {
  DateTime? deadline,
  String? initial,
  PlanCommandListener? listener,
}) async =>
    showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => _ReschedulePreferenceSheet(
        deadline: deadline,
        initial: initial,
        listener: listener,
      ),
    );

class _ReschedulePreferenceSheet extends StatefulWidget {
  const _ReschedulePreferenceSheet({
    this.deadline,
    this.initial,
    this.listener,
  });
  final DateTime? deadline;
  final String? initial;
  final PlanCommandListener? listener;

  @override
  State<_ReschedulePreferenceSheet> createState() =>
      _ReschedulePreferenceSheetState();
}

class _ReschedulePreferenceSheetState
    extends State<_ReschedulePreferenceSheet>
    with WidgetsBindingObserver {
  late final _controller = TextEditingController(text: widget.initial);
  late final PlanCommandListener _listener =
      widget.listener ?? PlanCommandListener.createDefault();
  late final bool _ownsListener = widget.listener == null;
  late final _routeCover =
      MelbelRouteCoverSubscription(_pauseVoiceForOverlay);
  bool _listening = false;
  bool _starting = false;
  int _voiceTurn = 0;
  String? _voiceError;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _listener.statusNotice?.addListener(_refreshVoiceControls);
  }

  void _refreshVoiceControls() {
    if (mounted) setState(() {});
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
    _listener.statusNotice?.removeListener(_refreshVoiceControls);
    _routeCover.dispose();
    if (_ownsListener) {
      unawaited(_listener.dispose().catchError((_) {}));
    } else {
      unawaited(_listener.cancel().catchError((_) {}));
    }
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
            ++_voiceTurn;
            _listening = false;
            _starting = false;
          });
        }
      }
      return;
    }
    final turn = ++_voiceTurn;
    bool current() => mounted && turn == _voiceTurn &&
        ModalRoute.isCurrentOf(context) != false;
    var lastText = _controller.text;
    const unavailable = 'Chưa bật được mic. Bạn có thể gõ bàn phím.';
    void done([String? error]) {
      if (!current()) return;
      setState(() {
        ++_voiceTurn;
        _starting = false;
        _listening = false;
        _voiceError = error;
      });
    }
    setState(() {
      _starting = true;
      _listening = false;
      _voiceError = null;
    });
    try {
      await VoicePlaybackService.stopAny();
      if (!current()) return;
      final ok = await _listener.start(
        onWords: (words, isFinal) {
          if (!current()) return;
          if (words.trim().isNotEmpty && _controller.text == lastText) {
            _controller.text = lastText = words;
          }
          if (isFinal) done();
        },
        onError: (msg) => done(
            msg.trim().isNotEmpty && !msg.trim().startsWith('error_')
                ? msg
                : 'Chưa nghe rõ. Bạn có thể gõ bàn phím.'),
        onDone: done,
      );
      if (!current()) return;
      if (ok) {
        setState(() => _listening = true);
      } else {
        done(unavailable);
      }
    } catch (_) {
      done(unavailable);
    } finally {
      if (current()) setState(() => _starting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final requested =
        RescheduleDay.parse(_controller.text, deadline: widget.deadline);
    final busyVoice = _listening || _starting || _listener.isProcessing;
    final statusNotice = _listener.statusNotice?.value;
    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          20,
          4,
          20,
          20 + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Bạn muốn dời lịch thế nào?',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 6),
            Text(
              'Gõ trực tiếp hoặc chạm mic để nói (bỏ trống để AI chọn khe rảnh gần nhất).',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: TextField(
                    enabled: !busyVoice,
                    controller: _controller,
                    textCapitalization: TextCapitalization.sentences,
                    maxLines: 3,
                    minLines: 1,
                    onChanged: (_) => setState(() {}),
                    decoration: InputDecoration(
                      errorText: requested.error,
                      errorMaxLines: 4,
                      labelText: 'Yêu cầu dời lịch (tùy chọn)',
                      hintText: 'Ví dụ: Dời sang ngày mai',
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filledTonal(
                  tooltip: _listening ? 'Dừng mic' : 'Nói yêu cầu',
                  constraints: const BoxConstraints(
                    minWidth: 48,
                    minHeight: 48,
                  ),
                  onPressed:
                      (_starting || _listener.isProcessing) ? null : _toggleMic,
                  icon: Icon(
                    _listening ? Icons.stop_rounded : Icons.mic_none,
                  ),
                ),
              ],
            ),
            if (_starting && !_listening) ...[
              const SizedBox(height: 6),
              Text(
                'Đang mở micro…',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            if (statusNotice != null && statusNotice.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  statusNotice,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            if (_voiceError != null) ...[
              const SizedBox(height: 6),
              Text(
                _voiceError!,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final quick in const [
                  'Hôm nay dời trễ hơn',
                  'Dời sang ngày mai',
                ])
                  ActionChip(
                    label: Text(quick),
                    onPressed: busyVoice
                        ? null
                        : () {
                            _controller.text = quick;
                            setState(() {});
                          },
                  ),
              ],
            ),
            const SizedBox(height: 16),
            PrimaryCta(
              label: 'Tìm phương án mới',
              onPressed: requested.error != null || busyVoice
                  ? null
                  : () => Navigator.pop(context, _controller.text),
            ),
          ],
        ),
      ),
    );
  }
}

/// Màn chọn ngày & khung giờ thủ công cho một phiên đã chốt bất kỳ lúc nào.
class ManualTaskTimeRescheduleScreen extends StatefulWidget {
  const ManualTaskTimeRescheduleScreen({
    required this.session,
    this.api,
    this.onManualEditsCreated,
    this.earlierOnly = false,
    super.key,
  });

  final FocusSessionInfo session;
  final bool earlierOnly;
  final ApiClient? api;
  final ValueChanged<Map<String, dynamic>>? onManualEditsCreated;

  @override
  State<ManualTaskTimeRescheduleScreen> createState() =>
      _ManualTaskTimeRescheduleScreenState();
}

class _ManualTaskTimeRescheduleScreenState
    extends State<ManualTaskTimeRescheduleScreen> {
  late final _api = widget.api ?? ApiClient();
  late DateTime _date;
  late TimeOfDay _start;
  bool _busy = false;
  String? _error;

  DateTime get _chosenStart => DateTime(
        _date.year,
        _date.month,
        _date.day,
        _start.hour,
        _start.minute,
      );

  // So theo phút như trên bộ chọn giờ, kể cả khi lịch cũ có phần giây.
  bool get _isEarlier =>
      widget.session.scheduledStart.difference(_chosenStart).inMinutes > 0;

  Duration get _sessionDuration => widget.session.scheduledEnd
      .difference(widget.session.scheduledStart);

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    final baseStart = widget.session.scheduledStart.toLocal();
    final initialStart =
        baseStart.isAfter(now) ? baseStart : now.add(const Duration(minutes: 30));
    _date = DateUtils.dateOnly(initialStart);
    _start = TimeOfDay.fromDateTime(initialStart);
  }

  String _clock(TimeOfDay time) =>
      '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';

  void _applyPreset(DateTime targetStart) {
    setState(() {
      _date = DateUtils.dateOnly(targetStart);
      _start = TimeOfDay.fromDateTime(targetStart);
      _error = null;
    });
  }

  Future<void> _save() async {
    if (_busy) return;
    final taskId = widget.session.taskId;
    if (taskId == null || taskId.isEmpty) {
      setState(() => _error = 'Phiên chưa gắn công việc để đổi giờ.');
      return;
    }
    final chosenStart = _chosenStart;
    if (chosenStart.isBefore(DateTime.now().add(const Duration(minutes: 2)))) {
      setState(() => _error = 'Hãy chọn giờ bắt đầu cách hiện tại ít nhất 2 phút.');
      return;
    }
    if (widget.earlierOnly && !_isEarlier) {
      setState(() => _error = 'Hãy chọn giờ sớm hơn giờ bắt đầu đã chốt.');
      return;
    }
    if (chosenStart.isAtSameMomentAs(widget.session.scheduledStart)) {
      setState(() => _error = 'Giờ bắt đầu trùng với lịch hiện tại.');
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final manualEdits = <String, dynamic>{
        'session_moves': [
          {
            'session_id': widget.session.sessionId,
            'target_start': chosenStart.toUtc().toIso8601String(),
          },
        ],
      };
      final result = await AdaptationApi(_api).createProposalForTask(
        taskId: taskId,
        reason: 'user_reschedule',
        manualEdits: manualEdits,
      );
      final proposalId = result['proposal_id'] as String?;
      if (proposalId == null || proposalId.isEmpty) {
        throw const ApiException('Chưa nhận được đề xuất đổi giờ để xem lại.');
      }
      if (!mounted) return;
      if (widget.earlierOnly) {
        await Navigator.of(context).push<bool>(
          MaterialPageRoute(
            builder: (_) => ScheduleComparisonScreen(
              reason: 'Bắt đầu sớm',
              trigger: 'user_reschedule',
              proposalId: proposalId,
              taskId: taskId,
              session: widget.session,
              manualEdits: manualEdits,
              api: AdaptationApi(_api),
            ),
          ),
        );
        return;
      }
      widget.onManualEditsCreated?.call(manualEdits);
      if (mounted) Navigator.of(context).pop(proposalId);
    } on ApiException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'Chưa đổi được giờ cho phiên này.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pickDate() async {
    final value = await showDatePicker(
      context: context,
      initialDate: _date,
      firstDate: DateUtils.dateOnly(DateTime.now()),
      lastDate: DateTime.now().add(const Duration(days: 365)),
    );
    if (value != null && mounted) setState(() => _date = value);
  }

  Future<void> _pickTime() async {
    final value = await showMelbelTimePicker(
      context: context,
      helpText: 'Giờ bắt đầu mới',
      initialTime: _start,
    );
    if (value == null || !mounted) return;
    setState(() {
      _start = value;
      _error = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final end = _chosenStart.add(_sessionDuration);
    final endTime = _clock(TimeOfDay.fromDateTime(end));
    final endDate = MaterialLocalizations.of(context).formatMediumDate(end);
    final endLabel = DateUtils.isSameDay(_date, end) ? endTime : '$endTime ($endDate)';
    final now = DateTime.now();
    final today = DateUtils.dateOnly(now);
    final tomorrow = today.add(const Duration(days: 1));
    final inOneHour = now.add(const Duration(hours: 1));
    final tonight19 = DateTime(today.year, today.month, today.day, 19, 0);
    final tomorrow9 = DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 9, 0);
    final tomorrow14 =
        DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 14, 0);

    return FocusReviewPage(
      title: widget.earlierOnly ? 'Bắt đầu sớm' : 'Đổi giờ thủ công',
      children: [
        ReviewHeader(
          widget.earlierOnly ? 'Chọn giờ sớm hơn lịch cũ' : 'Chọn ngày & giờ mới',
          widget.session.stepTitle,
        ),
        ReviewSessionCard(session: widget.session, showSchedule: true),
        if (widget.earlierOnly) ...[
          if (now.add(const Duration(minutes: 5)).isBefore(widget.session.scheduledStart))
            ActionChip(
              label: const Text('Sau 5 phút'),
              onPressed: _busy
                  ? null
                  : () => _applyPreset(DateTime.now().add(const Duration(minutes: 5))),
            ),
        ] else
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              if (inOneHour.day == today.day && inOneHour.hour < 22)
                ActionChip(
                  label: const Text('Sau 1 giờ'),
                  onPressed: _busy ? null : () => _applyPreset(inOneHour),
                ),
              if (tonight19.isAfter(now.add(const Duration(minutes: 20))))
                ActionChip(
                  label: const Text('Tối nay 19:00'),
                  onPressed: _busy ? null : () => _applyPreset(tonight19),
                ),
              ActionChip(
                label: const Text('Sáng mai 09:00'),
                onPressed: _busy ? null : () => _applyPreset(tomorrow9),
              ),
              ActionChip(
                label: const Text('Chiều mai 14:00'),
                onPressed: _busy ? null : () => _applyPreset(tomorrow14),
              ),
            ],
          ),
        TextButton.icon(
          onPressed: _busy ? null : _pickDate,
          icon: const Icon(Icons.calendar_today_outlined),
          label: Text(MaterialLocalizations.of(context).formatMediumDate(_date)),
        ),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            OutlinedButton.icon(
              onPressed: _busy ? null : _pickTime,
              icon: const Icon(Icons.play_arrow_rounded, size: 18),
              label: Text('Từ: ${_clock(_start)}'),
            ),
            const Icon(Icons.arrow_forward_rounded, size: 18),
            Text('Đến: $endLabel'),
          ],
        ),
        if (_error != null) Text(_error!),
        if (_busy) const LinearProgressIndicator(),
        PrimaryCta(
          label: 'Xem lịch sau khi đổi',
          onPressed: _busy || (widget.earlierOnly && !_isEarlier) ? null : _save,
        ),
      ],
    );
  }
}
