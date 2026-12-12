import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:provider/provider.dart';

import '../core/api_client.dart';
import '../core/api_session.dart';
import '../core/responsive_layout.dart';
import '../core/theme.dart';
import '../models/planning_models.dart';
import '../providers/task_provider.dart';
import '../services/voice_endpointing.dart';
import '../services/auth_service.dart';
import '../services/plan_voice_intent.dart';
import '../services/plan_voice_summary.dart';
import '../services/pre_session_reminder_sync.dart';
import '../services/schedule_service.dart';
import '../services/voice_playback_service.dart';
import '../services/voice_service.dart' show OnDeviceSpeechService;
import '../widgets/calendar_fallback.dart';
import '../widgets/melbel_ui.dart';
import 'task_summary_screen.dart';
import 'uf2_screens.dart'
    show
        FeasibilityAdjustment,
        FeasibilityScreen,
        PlanLockedScreen,
        UnconfirmedPlanScreen,
        showMelbelExtendDeadlineSheet;

/// Đọc to lời Melbel. Tách interface để test thay bằng bản giả (không phát tiếng).
abstract class PlanSpeaker {
  Future<void> speak(String text);
  Future<void> stop();

  /// Tải sẵn audio vào cache (không phát) để lúc mở màn đọc được ngay.
  Future<void> prefetch(String text);
}

/// Giọng Melbel dùng chung cả app ([VoicePlaybackService]): Gemini stream →
/// Edge-TTS → giọng máy, cùng nhịp đọc với UF5 Check-in và màn hỏi lịch.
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

/// Báo khi không bật được mic ở màn Tóm tắt / Kế hoạch đề xuất (#142).
const String planVoiceMicUnavailableMessage =
    'Chưa bật được mic. Bấm Chỉnh sửa để thử lại hoặc sửa trực tiếp trên màn hình.';

/// Nghe lệnh giọng nói ngắn ở màn duyệt ("chốt", "dời bước 2 sang tối mai").
/// Tách interface để test giả lập câu nói, không cần mic thật.
abstract class PlanCommandListener {
  /// Trả false nếu không bật được mic/nhận diện tiếng Việt.
  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
  });

  /// Kết thúc lượt do người dùng muốn xử lý câu vừa nói.
  Future<void> stop();

  /// Bỏ lượt hiện tại, ưu tiên hủy ở tầng nhận diện để tránh kết quả cuối.
  Future<void> cancel() => stop();

  Future<void> dispose();
}

/// Nhận diện trên máy (`speech_to_text`): hiện chữ ngay khi nói, im 4s tự
/// dừng, không tốn lượt STT của Backend (lệnh chỉ dài vài từ).
class OnDevicePlanCommandListener implements PlanCommandListener {
  final OnDeviceSpeechService _speech = OnDeviceSpeechService();

  @override
  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
  }) =>
      _speech.start(onWords: onWords, onError: onError, onDone: onDone);

  @override
  Future<void> stop() {
    // Hai màn xử lý chữ đã nhận trong _heard khi người dùng dừng mic.
    // Android speech_to_text 7.5.0 bỏ qua cancel sau khi stop tắt listening.
    // Hủy ngay ở đây để kết quả cuối của lượt cũ không lọt sang lượt mới.
    return _speech.cancel();
  }

  @override
  Future<void> cancel() => _speech.cancel();

  @override
  Future<void> dispose() => _speech.dispose();
}

class CandidateReviewScreen extends StatefulWidget {
  const CandidateReviewScreen({
    super.key,
    this.speaker,
    this.listener,
    this.scheduledSessions,
  });

  /// null → [defaultSpeaker] (giọng Melbel dùng chung).
  final PlanSpeaker? speaker;

  /// null → nghe bằng nhận diện giọng nói trên máy.
  final PlanCommandListener? listener;

  /// Phiên đã chốt truyền sẵn cho test/màn gọi; null → tự tải ngầm nếu có session.
  final List<Map<String, dynamic>>? scheduledSessions;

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

  static int _minutes(int seconds) => (seconds / 60).ceil();

  /// Tách số liệu thời lượng do Backend Python cung cấp (`estimated_base_seconds`,
  /// `buffered_work_seconds`, `buffer_extra_seconds`, `buffer_multiplier` hoặc
  /// tổng `work_seconds` của các phiên). Không tự bịa công thức buffer mới ở client.
  static ({int baseMinutes, int extraMinutes, int workMinutes})
      stepDurationBreakdown(
    Map<String, dynamic> step, {
    Iterable<Map<String, dynamic>> sessions = const [],
  }) {
    final baseSec = (step['estimated_base_seconds'] as num?)?.toInt() ?? 0;
    final baseMin = baseSec > 0 ? _minutes(baseSec) : 0;
    final bufferedSec = (step['buffered_work_seconds'] as num?)?.toInt() ?? 0;
    final hasExtraField = step['buffer_extra_seconds'] is num;
    final extraSec = (step['buffer_extra_seconds'] as num?)?.toInt() ?? 0;
    final bufferMultiplier =
        (step['buffer_multiplier'] as num?)?.toDouble() ?? 0;
    final sessionWorkSec = sessions.fold<int>(
      0,
      (sum, s) => sum + ((s['work_seconds'] as num?)?.toInt() ?? 0),
    );
    final int totalSec;
    if (bufferedSec > 0) {
      totalSec = bufferedSec;
    } else if (extraSec > 0 && baseSec > 0) {
      totalSec = baseSec + extraSec;
    } else if (hasExtraField && extraSec == 0 && baseSec > 0) {
      totalSec = baseSec;
    } else if (sessionWorkSec > 0) {
      totalSec = sessionWorkSec;
    } else if (baseSec > 0 && bufferMultiplier > 1.0) {
      totalSec = (baseSec * bufferMultiplier).ceil();
    } else {
      totalSec = baseSec;
    }
    final workMin = totalSec > 0 ? _minutes(totalSec) : baseMin;
    final extraMin = (baseMin > 0 && workMin > baseMin) ? workMin - baseMin : 0;
    return (
      baseMinutes: baseMin,
      extraMinutes: extraMin,
      workMinutes: workMin,
    );
  }

  /// Chuỗi phân tách ước lượng gốc và thời gian đệm của 1 bước.
  static String? formatStepDurationBreakdown(
    Map<String, dynamic> step, {
    Iterable<Map<String, dynamic>> sessions = const [],
  }) {
    final parts = stepDurationBreakdown(step, sessions: sessions);
    if (parts.workMinutes <= 0 && parts.baseMinutes <= 0) return null;
    if (parts.baseMinutes > 0 && parts.extraMinutes > 0) {
      return '${parts.workMinutes}p (${parts.baseMinutes}p gốc + ${parts.extraMinutes}p đệm)';
    }
    if (parts.baseMinutes > 0) {
      if (parts.workMinutes > 0 && parts.workMinutes < parts.baseMinutes) {
        return '${parts.baseMinutes}p gốc · đã xếp ${parts.workMinutes}p';
      }
      return '${parts.baseMinutes}p gốc';
    }
    return '${parts.workMinutes}p dự kiến';
  }

  /// Giải thích ngữ nghĩa từ Backend cho từng bước (`estimation_rationale`).
  static String? formatStepRationale(Map<String, dynamic> step) {
    final serverRationale = (step['estimation_rationale'] as String?)?.trim();
    if (serverRationale != null && serverRationale.isNotEmpty) {
      return serverRationale;
    }
    if (const {'manual', 'user_confirmed'}
        .contains((step['estimate_source'] as String?)?.trim())) {
      return 'Thời lượng do bạn chỉnh sửa.';
    }
    return null;
  }

  /// Dòng tóm tắt gồm cả phân tách gốc/đệm và giải thích ngữ nghĩa (nếu có).
  static String? formatStepEstimateLine(
    Map<String, dynamic> step, {
    Iterable<Map<String, dynamic>> sessions = const [],
  }) {
    final breakdown = formatStepDurationBreakdown(step, sessions: sessions);
    final rationale = formatStepRationale(step);
    if (breakdown != null && rationale != null) {
      return '$breakdown · $rationale';
    }
    return breakdown ?? rationale;
  }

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
  bool _showEstimationRationale = false;
  int _speakTurn = 0;

  // Lệnh giọng nói ("chốt", "dời bước 2 sang tối mai").
  PlanCommandListener? _commandListener;
  bool _listening = false;
  bool _applyingVoice = false;
  String _heard = '';
  VoidCallback? _finishListening;

  /// Hành động của nút chính hiện tại — nói "ok/chốt" = bấm nút này.
  VoidCallback? _primaryAction;

  /// Nút chính đang là "chốt kế hoạch" (ghi lịch chính thức) chứ không phải
  /// mở sheet nới hạn → chốt bằng giọng phải có Hoàn tác 5 giây.
  bool _primaryWritesSchedule = false;

  /// Chốt bằng giọng đang chờ hết 5 giây Hoàn tác mới gửi Backend.
  Timer? _pendingVoiceConfirm;
  ({
    ScaffoldMessengerState messenger,
    ScaffoldFeatureController<SnackBar, SnackBarClosedReason> controller,
    int guardToken,
  })? _voiceConfirmSnackBar;
  late final _routeCover = MelbelRouteCoverSubscription(_pauseVoiceForOverlay);

  /// Tăng mỗi lần mở mic / rời màn / app vào nền → callback STT tới muộn của
  /// lượt cũ bị bỏ qua, không sửa hay chốt nhầm phương án.
  int _voiceToken = 0;

  /// Đang sửa bằng giọng → không đọc lại cả kế hoạch, chỉ đọc phần thay đổi.
  bool _suppressAnnouncement = false;

  /// Hạn chót trước lần sửa bằng giọng → báo "đã nới hạn sang …".
  DateTime? _deadlineBefore;
  List<Map<String, dynamic>> _scheduledSessions = const [];

  PlanCommandListener get _listener =>
      _commandListener ??= widget.listener ?? OnDevicePlanCommandListener();

  PlanSpeaker get _voice =>
      _speaker ??= widget.speaker ?? CandidateReviewScreen.defaultSpeaker;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _deadlineBefore = context.read<TaskProvider>().deadline;
    if (widget.scheduledSessions != null) {
      _scheduledSessions = widget.scheduledSessions!;
    } else if (ApiSession.current != null) {
      unawaited(_loadScheduledSessions());
    }
  }

  Future<void> _loadScheduledSessions() async {
    try {
      final now = DateTime.now();
      final items = await ScheduleService(ApiClient()).loadSessions(
        now.subtract(const Duration(hours: 12)),
        now.add(const Duration(days: 30)),
        includeTitles: true,
      );
      if (mounted) {
        setState(() => _scheduledSessions = items);
      }
    } catch (_) {
      // Lý do trùng giờ là bổ trợ; lỗi tải lịch không chặn màn kế hoạch.
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _routeCover.bind(ModalRoute.of(context));
  }

  @override
  void dispose() {
    _routeCover.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _voiceToken++;
    _cancelPendingVoiceConfirm();
    final speaker = _speaker;
    if (speaker != null) unawaited(speaker.stop().catchError((_) {}));
    final listener = _commandListener;
    if (listener != null) unawaited(listener.dispose().catchError((_) {}));
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _pauseVoiceForOverlay();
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
    if (_suppressAnnouncement || !_isCurrentRoute) return;
    final candidate = task.candidate;
    if (candidate == null || !task.takeCandidateAnnouncement(candidate)) return;
    final token = _voiceToken;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _isCurrentRoute && token == _voiceToken) {
        unawaited(_speak(speech));
      }
    });
  }

  // ---------------------------------------------------------------------------
  // Lệnh giọng nói
  // ---------------------------------------------------------------------------

  bool get _isCurrentRoute => ModalRoute.of(context)?.isCurrent ?? true;

  /// Phương án mà câu nói đang nhắm tới (đổi revision → lệnh cũ hết hiệu lực).
  static String? _candidateKey(PlanCandidateModel? candidate) =>
      candidate == null
          ? null
          : '${candidate.candidateId}:${candidate.raw['review_revision']}';

  /// Dừng mic ngay, bỏ mọi kết quả STT còn tới muộn (rời màn, mở sheet, nền).
  void _invalidateVoice() {
    _voiceToken++;
    final wasListening = _listening || _finishListening != null;
    _finishListening = null;
    if (wasListening) {
      unawaited(_listener.cancel().catchError((_) {}));
      if (mounted) {
        setState(() {
          _listening = false;
          _heard = '';
        });
      }
    }
  }

  void _cancelPendingVoiceConfirm() {
    _pendingVoiceConfirm?.cancel();
    _pendingVoiceConfirm = null;
    _removeVoiceConfirmSnackBar();
  }

  void _removeVoiceConfirmSnackBar() {
    final snackBar = _voiceConfirmSnackBar;
    if (snackBar == null) return;

    void remove() {
      if (_voiceConfirmSnackBar != snackBar) return;
      _voiceConfirmSnackBar = null;
      MelbelSnackBarGuard.clearUndo(snackBar.guardToken);
      if (snackBar.messenger.mounted) snackBar.messenger.removeCurrentSnackBar();
    }

    // didChangeDependencies/dispose có thể chạy trong lúc Flutter dựng cây.
    // Messenger cập nhật Scaffold tổ tiên, nên chờ lượt dựng đó kết thúc.
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      scheduleMicrotask(remove);
    } else {
      remove();
    }
  }

  /// Trước khi mở sheet/màn khác lên trên: tắt mic, bỏ lệnh chốt bằng giọng
  /// đang chờ (đóng sheet quay lại không được tự chốt), Melbel im.
  void _pauseVoiceForOverlay() {
    _cancelPendingVoiceConfirm();
    _invalidateVoice();
    unawaited(_stopSpeaking());
  }

  Future<void> _toggleListening() async {
    if (_listening) return _stopListening();
    if (_applyingVoice) return;
    _cancelPendingVoiceConfirm();
    // Lấy token TRƯỚC khi chờ loa dừng: app vào nền lúc đang chờ sẽ đổi token
    // → không bật mic khi app đã ở nền.
    final token = ++_voiceToken;
    // Mic và loa không chạy chồng: Melbel im trước khi nghe.
    await _stopSpeaking();
    if (!mounted || token != _voiceToken || !_isCurrentRoute) return;
    final target = _candidateKey(context.read<TaskProvider>().candidate);
    setState(() {
      _listening = true;
      _heard = '';
    });
    var finished = false;
    bool stale() => token != _voiceToken || !mounted;
    void finish({bool process = true}) {
      if (finished || stale()) return;
      finished = true;
      _finishListening = null;
      setState(() => _listening = false);
      if (process) {
        unawaited(_handleCommand(_heard, token: token, target: target));
      }
    }

    _finishListening = finish;
    bool started;
    try {
      final starting = _listener.start(
        onWords: (words, isFinal) {
          if (finished || stale()) return;
          if (!_isCurrentRoute) {
            // Đã mở sheet/màn khác lên trên → không nghe tiếp cho màn này.
            _invalidateVoice();
            return;
          }
          setState(() => _heard = words);
          if (isFinal) finish();
        },
        onError: (_) {
          if (finished || stale()) return;
          finish(process: false);
          if (_isCurrentRoute) {
            unawaited(_speak(PlanVoiceSummary.unclearPrompt));
          }
        },
        onDone: finish,
      );
      // #142: bật mic không trả lời thì tự thoát "Đang nghe…". Chờ lâu hơn
      // mức hộp thoại xin quyền micro lần đầu để không cắt ngang người dùng.
      started = await starting.timeout(
        kVoicePermissionPromptTimeout + const Duration(seconds: 2),
        onTimeout: () {
          if (!finished && !stale()) {
            unawaited(_listener.stop().catchError((_) {}));
          }
          return false;
        },
      );
    } catch (_) {
      started = false;
    }
    if (!started && !finished && !stale()) {
      finish(process: false);
      if (mounted) {
        showMelbelSnackBar(context, planVoiceMicUnavailableMessage);
      }
    }
  }

  Future<void> _stopListening() async {
    final finish = _finishListening;
    try {
      await _listener.stop();
    } catch (_) {}
    // Dừng tay → xử lý phần đã nghe được nếu callback chưa chốt lượt.
    finish?.call();
  }

  /// Hiểu câu vừa nói rồi làm luôn: chốt (có Hoàn tác 5s), để sau, hoặc gửi
  /// câu sửa cho AI. Câu đồng ý/để sau không tốn lượt AI.
  Future<void> _handleCommand(String transcript,
      {int? token, String? target}) async {
    if (!mounted) return;
    // Câu tới muộn sau khi rời màn / mở sheet / phương án đã đổi → bỏ qua.
    if (token != null && token != _voiceToken) return;
    if (!_isCurrentRoute) return;
    final task = context.read<TaskProvider>();
    final candidate = task.candidate;
    if (candidate == null) return;
    if (target != null && _candidateKey(candidate) != target) return;
    switch (PlanVoiceIntentParser.classify(transcript)) {
      case PlanVoiceIntent.confirm:
        // Như tự bấm nút chính. Nếu nút đó ghi lịch chính thức → chốt sau
        // 5 giây, có Hoàn tác (AGENTS.md §4), không đếm ngược.
        final action = _primaryAction;
        if (action == null) {
          await _speak(PlanVoiceSummary.cannotConfirmPrompt);
        } else if (_primaryWritesSchedule) {
          _confirmByVoiceWithUndo();
        } else {
          action();
        }
      case PlanVoiceIntent.later:
        _saveForLater(task);
      case PlanVoiceIntent.adjust:
        await _adjustByVoiceCommand(transcript.trim());
      case PlanVoiceIntent.needsDetail:
        await _speak(PlanVoiceSummary.needsDetailPrompt);
      case PlanVoiceIntent.unclear:
        await _speak(PlanVoiceSummary.unclearPrompt);
    }
  }

  /// Nói "chốt" → hiện "Melbel chốt kế hoạch nhé · Hoàn tác". Hết 5 giây mà
  /// không Hoàn tác, vẫn ở màn này và phương án chưa đổi thì mới gửi Backend.
  void _confirmByVoiceWithUndo() {
    _cancelPendingVoiceConfirm();
    final target = _candidateKey(context.read<TaskProvider>().candidate);
    const window = Duration(seconds: 5);
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger != null) {
      final guardToken = MelbelSnackBarGuard.markUndoStarted(window, owner: this);
      messenger
        ..removeCurrentSnackBar()
        ..clearSnackBars();
      final controller = messenger.showSnackBar(
        SnackBar(
          duration: window,
          persist: false,
          actionOverflowThreshold: 0.45,
          behavior: SnackBarBehavior.floating,
          showCloseIcon: true,
          content: const Text('Melbel chốt kế hoạch nhé'),
          action: SnackBarAction(
            label: 'Hoàn tác',
            onPressed: () {
              if (!MelbelSnackBarGuard.isUndoValid(guardToken, owner: this)) {
                return;
              }
              _voiceConfirmSnackBar = null;
              MelbelSnackBarGuard.clearUndo(guardToken);
              _cancelPendingVoiceConfirm();
            },
          ),
        ),
      );
      _voiceConfirmSnackBar = (
        messenger: messenger,
        controller: controller,
        guardToken: guardToken,
      );
      unawaited(controller.closed.then((_) {
        if (_voiceConfirmSnackBar?.controller == controller) {
          _voiceConfirmSnackBar = null;
        }
        MelbelSnackBarGuard.clearUndo(guardToken);
      }));
    }
    _pendingVoiceConfirm = Timer(window, () {
      _pendingVoiceConfirm = null;
      // Gỡ SnackBar trước khi ghi lịch: nút "Hoàn tác" không còn bấm được sau
      // khi đã chốt (kể cả khi TalkBack giữ SnackBar lâu hơn 5 giây).
      _removeVoiceConfirmSnackBar();
      if (!mounted || !_isCurrentRoute) return;
      if (_candidateKey(context.read<TaskProvider>().candidate) != target) {
        return;
      }
      _primaryAction?.call();
    });
  }

  void _saveForLater(TaskProvider task) {
    _cancelPendingVoiceConfirm();
    _invalidateVoice();
    unawaited(_stopSpeaking());
    task.savePlanForLater();
    Navigator.push(
      context,
      MaterialPageRoute<void>(builder: (_) => const UnconfirmedPlanScreen()),
    );
  }

  static List<({String key, String title, DateTime? start, int minutes})>
      _spokenSteps(PlanCandidateModel candidate) => [
            for (final step in candidate.steps)
              (
                key: step['client_step_key'] as String? ?? '',
                title: step['title'] as String? ?? '',
                start: (candidate.sessions
                        .where((s) =>
                            s['client_step_key'] == step['client_step_key'])
                        .map(_start)
                        .whereType<DateTime>()
                        .toList()
                      ..sort())
                    .firstOrNull,
                minutes: CandidateReviewScreen._minutes(candidate.sessions
                    .where(
                        (s) => s['client_step_key'] == step['client_step_key'])
                    .fold<int>(
                        0,
                        (sum, s) =>
                            sum + ((s['work_seconds'] as num?)?.toInt() ?? 0))),
              ),
          ];

  /// Sửa bằng giọng rồi CHỈ đọc phần thay đổi (không hiện thông báo — muốn
  /// đổi nữa thì nói tiếp).
  /// - Đổi hạn chót / giờ rảnh / làm sớm-muộn hơn → sửa bản tóm tắt UF1 rồi
  ///   xếp lại, giữ nguyên các bước.
  /// - Sửa bước (tách, gộp, đổi thời lượng…) → AI sửa phương án
  ///   (`user_instruction`); Backend báo cần sửa tóm tắt → chuyển nhánh trên.
  /// - Phương án đã cũ / có phiên qua giờ → tạo lại theo câu nói.
  Future<void> _adjustByVoiceCommand(String instruction) async {
    final token = _voiceToken;
    bool canRespond() => mounted && _isCurrentRoute && token == _voiceToken;
    final task = context.read<TaskProvider>();
    final before = task.candidate;
    if (before == null || task.isApiBusy) return;
    setState(() => _applyingVoice = true);
    _suppressAnnouncement = true;
    String? reply;
    var backToSummary = false;
    try {
      final regenerate = before.stale ||
          CandidateReviewScreen.hasPastSession(before, DateTime.now());
      Future<void> reviseSummary() async {
        final result = await task.reviseDraftByInstruction(instruction);
        if (result.changed) {
          backToSummary = true;
        } else {
          reply = result.question ?? 'no_change';
        }
      }

      if (PlanVoiceIntentParser.touchesDraft(instruction)) {
        await reviseSummary();
      } else if (regenerate) {
        await task.generateCandidateOnBackend(stepProposal: instruction);
      } else {
        try {
          await task.adjustCandidateByInstruction(instruction);
        } on ApiException catch (error) {
          if (error.code != 'DRAFT_UPDATE_REQUIRED') rethrow;
          if (!canRespond()) return;
          await reviseSummary();
        }
      }
    } on ApiException catch (error) {
      reply = const {
                'ADJUSTMENT_REQUIRES_CLARIFICATION',
                'UNSUPPORTED_CANDIDATE_CHANGE',
              }.contains(error.code) &&
              error.message.trim().isNotEmpty
          ? error.message.trim()
          : PlanVoiceSummary.adjustFailedPrompt;
    } catch (_) {
      reply = PlanVoiceSummary.adjustFailedPrompt;
    } finally {
      _suppressAnnouncement = false;
      if (mounted) setState(() => _applyingVoice = false);
    }
    if (!mounted) return;
    final after = task.candidate;
    if (after != null) task.takeCandidateAnnouncement(after);
    if (!canRespond()) return;
    if (backToSummary) {
      // Tóm tắt đã đổi (hạn/giờ rảnh) → người dùng duyệt lại ở màn Tóm tắt;
      // Melbel ở đó đọc lại bản mới và mời "Tạo phương án".
      _openSummaryForReview();
      return;
    }
    if (reply == 'no_change') {
      reply = PlanVoiceSummary.noDraftChangePrompt;
    }
    if (reply != null || after == null) {
      unawaited(_speak(reply ?? PlanVoiceSummary.adjustFailedPrompt));
      return;
    }
    final now = DateTime.now();
    final deficitSeconds = after.feasibility['deficit_seconds'] as int?;
    final summary = PlanVoiceSummary.changes(
      before: _spokenSteps(before),
      after: _spokenSteps(after),
      feasible:
          after.isFeasible && !CandidateReviewScreen.hasPastSession(after, now),
      deficitMinutes:
          deficitSeconds == null ? null : (deficitSeconds / 60).ceil(),
      deadline: task.deadline,
      previousDeadline: _deadlineBefore,
      now: now,
    );
    _deadlineBefore = task.deadline;
    unawaited(_speak(summary));
  }

  void _openSummaryForReview() {
    _invalidateVoice();
    unawaited(_stopSpeaking());
    final navigator = Navigator.of(context);
    if (TaskSummaryScreen.isOpenBelow && navigator.canPop()) {
      navigator.pop();
    } else {
      navigator.pushReplacement(MaterialPageRoute<void>(
        builder: (_) => const TaskSummaryScreen(),
      ));
    }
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

    Iterable<Map<String, dynamic>> sessionsOf(Map<String, dynamic> step) =>
        candidate.sessions
            .where((s) => s['client_step_key'] == step['client_step_key']);

    final totalWorkSeconds = candidate.sessions
        .fold<int>(0, (sum, s) => sum + ((s['work_seconds'] as int?) ?? 0));
    final totalWorkMinutes = CandidateReviewScreen._minutes(totalWorkSeconds);
    final scheduledLabel =
        'Đã xếp ${totalWorkMinutes}p · ${candidate.sessions.length} phiên';
    final stepBreakdowns = [
      for (final step in candidate.steps)
        CandidateReviewScreen.stepDurationBreakdown(
          step,
          sessions: sessionsOf(step),
        ),
    ];
    final totalBaseMinutes =
        stepBreakdowns.fold<int>(0, (sum, b) => sum + b.baseMinutes);
    final planWorkMinutes =
        stepBreakdowns.fold<int>(0, (sum, b) => sum + b.workMinutes);
    final totalRestMinutes = CandidateReviewScreen._minutes(
      candidate.sessions.fold<int>(
        0,
        (sum, s) => sum + ((s['rest_seconds'] as int?) ?? 0),
      ),
    );
    final bufferMinutes =
        stepBreakdowns.fold<int>(0, (sum, b) => sum + b.extraMinutes);
    final bufferPercent = totalBaseMinutes > 0 && bufferMinutes > 0
        ? ((bufferMinutes / totalBaseMinutes) * 100).round()
        : 0;
    final speech = CandidateReviewScreen.speechFor(
      task,
      candidate,
      displayName: CandidateReviewScreen.displayNameOf(context),
      now: now,
    );
    _announceIfFresh(task, speech);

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
          feasibility: feasibility,
          unscheduledStepTitles: stepsWithoutFullSchedule,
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
                        if (candidate.sessions.isNotEmpty ||
                            candidate.steps.isNotEmpty)
                          if (MediaQuery.textScalerOf(context).scale(14) > 18)
                            Text(
                              scheduledLabel,
                              style: textTheme.labelLarge?.copyWith(
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                            )
                          else
                            MelbelStatusPill(
                              label: scheduledLabel,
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
                  elevated: false,
                  flatSpecShadow: false,
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    candidate.stale
                        ? 'Thông tin vừa đổi · Chạm mic và nói "xếp lại" để tạo lại.'
                        : 'Có phiên đã qua giờ · Chạm mic và nói "xếp lại" để xếp lại.',
                    style: textTheme.bodyMedium?.copyWith(
                      color: palette.onAmberSoft,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 10),
              if (candidate.steps.isNotEmpty) ...[
                Material(
                  type: MaterialType.transparency,
                  borderRadius: BorderRadius.circular(14),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    key: const ValueKey('plan-estimation-rationale'),
                    borderRadius: BorderRadius.circular(14),
                    onTap: () => setState(
                      () =>
                          _showEstimationRationale = !_showEstimationRationale,
                    ),
                    child: MelbelCard(
                      tone: MelbelCardTone.muted,
                      elevated: false,
                      flatSpecShadow: false,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(
                                Icons.info_outline_rounded,
                                size: 18,
                                color: palette.accentInk,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'Ước lượng toàn kế hoạch: ${planWorkMinutes > 0 ? planWorkMinutes : totalBaseMinutes}p'
                                  '${bufferMinutes > 0 ? ' (${totalBaseMinutes > 0 ? '${totalBaseMinutes}p gốc, ' : ''}đã cộng +${bufferMinutes}p đệm ADHD)' : totalBaseMinutes > 0 ? ' (${totalBaseMinutes}p gốc)' : ''}',
                                  style: textTheme.labelLarge?.copyWith(
                                    color: palette.onSurface,
                                    fontWeight: FontWeight.w700,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ),
                              Icon(
                                _showEstimationRationale
                                    ? Icons.keyboard_arrow_up_rounded
                                    : Icons.keyboard_arrow_down_rounded,
                                size: 20,
                                color: palette.onSurfaceVariant,
                              ),
                            ],
                          ),
                          if (_showEstimationRationale) ...[
                            const SizedBox(height: 8),
                            Text(
                              _buildEstimationBreakdownText(
                                candidate: candidate,
                                sessionsOf: sessionsOf,
                                totalBaseMinutes: totalBaseMinutes,
                                bufferMinutes: bufferMinutes,
                                bufferPercent: bufferPercent,
                                totalRestMinutes: totalRestMinutes,
                              ),
                              style: textTheme.bodySmall?.copyWith(
                                color: palette.onSurfaceVariant,
                                height: 1.4,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Eyebrow('${candidate.steps.length} bước của bạn'),
                const SizedBox(height: 8),
                Builder(builder: (context) {
                  final isDark =
                      Theme.of(context).brightness == Brightness.dark;
                  final highContrast = MediaQuery.highContrastOf(context);
                  return Container(
                    decoration: BoxDecoration(
                      color: MelbelCalmSurface.warmCard(isDark),
                      borderRadius: BorderRadius.circular(20),
                      border: highContrast
                          ? Border.all(
                              color: palette.controlOutline, width: 1.5)
                          : null,
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Column(
                      children: [
                        for (var i = 0; i < candidate.steps.length; i++) ...[
                          if (i > 0) const MelbelFlatDivider(indent: 52),
                          _stepRow(
                            context,
                            candidate.steps[i],
                            i,
                            sessionsOf(candidate.steps[i]),
                            now,
                          ),
                        ],
                      ],
                    ),
                  );
                }),
              ] else if (candidate.sessions.isNotEmpty)
                Builder(builder: (context) {
                  final isDark =
                      Theme.of(context).brightness == Brightness.dark;
                  final highContrast = MediaQuery.highContrastOf(context);
                  return Container(
                    decoration: BoxDecoration(
                      color: MelbelCalmSurface.warmCard(isDark),
                      borderRadius: BorderRadius.circular(20),
                      border: highContrast
                          ? Border.all(
                              color: palette.controlOutline, width: 1.5)
                          : null,
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Column(
                      children: [
                        for (var i = 0; i < candidate.sessions.length; i++) ...[
                          if (i > 0) const MelbelFlatDivider(indent: 14),
                          _sessionCard(context, candidate.sessions[i]),
                        ],
                      ],
                    ),
                  );
                }),
              if (hasRemainder) ...[
                const SizedBox(height: 8),
                MelbelCard(
                  padding: const EdgeInsets.all(14),
                  tone: MelbelCardTone.amber,
                  elevated: false,
                  flatSpecShadow: false,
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
                      if (stepsWithoutFullSchedule.isNotEmpty)
                        Builder(builder: (context) {
                          final candidateIds = candidate.sessions
                              .map((s) => s['session_id']?.toString())
                              .whereType<String>()
                              .toSet();
                          final conflicts = <ScheduledSlotConflict>[
                            for (final slot in task.editableAvailabilitySlots)
                              ...findOverlappingScheduledSessions(
                                slot.start,
                                slot.end,
                                _scheduledSessions,
                                excludeSessionIds: candidateIds,
                                excludeTaskId: task.confirmedTask?.taskId,
                              ),
                          ];
                          if (conflicts.isEmpty) return const SizedBox.shrink();
                          return Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              formatCandidateConflictReason(conflicts),
                              key: const ValueKey('candidate-conflict-reason'),
                              style: textTheme.bodySmall?.copyWith(
                                color: palette.onAmberSoft,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          );
                        }),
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
                  elevated: false,
                  flatSpecShadow: false,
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
    required Map<String, dynamic> feasibility,
    required List<String> unscheduledStepTitles,
  }) {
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
              _openFeasibility(
                context,
                feasibility,
                unscheduledStepTitles: unscheduledStepTitles,
              );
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
    _primaryAction = primaryAction;
    _primaryWritesSchedule = feasible;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: MelbelCalmSurface.canvas(isDark),
        border: Border(
          top: BorderSide(color: MelbelCalmSurface.hairline(isDark), width: 1),
        ),
      ),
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
                onPressed: primaryAction == null
                    ? null
                    : () {
                        // Bấm tay trong lúc lệnh chốt bằng giọng đang chờ → chỉ chạy 1 lần.
                        _cancelPendingVoiceConfirm();
                        primaryAction?.call();
                      },
              ),
              const SizedBox(height: 8),
              if (_listening || _heard.isNotEmpty || _applyingVoice)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    _applyingVoice
                        ? 'Melbel đang xếp lại theo lời bạn…'
                        : _heard.isEmpty
                            ? 'Đang nghe… nói xong im vài giây là được'
                            : 'Bạn nói: “$_heard”',
                    key: const ValueKey('plan-voice-heard'),
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: context.melbel.onSurfaceVariant,
                        ),
                  ),
                ),
              Row(
                children: [
                  Expanded(
                    flex: 3,
                    child: SecondaryCta(
                      key: const ValueKey('plan-voice-command'),
                      label: _listening
                          ? 'Đang nghe…'
                          : _applyingVoice
                              ? 'Đang xếp lại…'
                              : 'Chỉnh sửa',
                      icon: _listening
                          ? Icons.graphic_eq_rounded
                          : Icons.mic_none_rounded,
                      height: 48,
                      onPressed: (busy && !_listening) || _applyingVoice
                          ? null
                          : () => unawaited(_toggleListening()),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 2,
                    child: SecondaryCta(
                      key: const ValueKey('plan-later'),
                      label: 'Để sau',
                      icon: Icons.schedule_outlined,
                      height: 48,
                      onPressed: busy ? null : () => _saveForLater(task),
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

  /// 1 dòng / bước: số thứ tự, tên và 1 dòng nhỏ "từ … tới …"; nút bút chì mở
  /// sheet chỉnh bước. Đầu ra & micro-task chỉ ẩn khỏi UI (dữ liệu vẫn giữ).
  Widget _stepRow(
    BuildContext context,
    Map<String, dynamic> step,
    int index,
    Iterable<Map<String, dynamic>> sessions,
    DateTime now,
  ) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    // Keep each start with its own end, excluding gaps between sessions.
    final slots = [
      for (final session in sessions)
        if (_start(session) case final start?)
          (
            start: start,
            end: DateTime.tryParse(session['scheduled_end'] as String? ?? '')
                ?.toLocal(),
          ),
    ]..sort((a, b) => a.start.compareTo(b.start));
    final times = <String>[
      if (slots.isEmpty) 'Chưa xếp giờ',
      if (slots.length > 1) '${slots.length} phiên',
      for (final (:start, :end) in slots)
        if (end == null)
          _shortSlot(start, now)
        else
          '${_shortSlot(start, now)} – ${DateUtils.isSameDay(start, end) ? _clock(end) : _shortSlot(end, now)}',
    ];
    final durationBreakdown = CandidateReviewScreen.formatStepDurationBreakdown(
      step,
      sessions: sessions,
    );
    final rationale = CandidateReviewScreen.formatStepRationale(step);
    return Padding(
      key: ValueKey('plan-step-$index'),
      padding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: CircleAvatar(
              radius: 15,
              backgroundColor: palette.sageSoft,
              foregroundColor: palette.onSageSoft,
              child: Text(
                '${index + 1}',
                style:
                    textTheme.labelLarge?.copyWith(color: palette.onSageSoft),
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
                  style:
                      textTheme.titleSmall?.copyWith(color: palette.onSurface),
                ),
                const SizedBox(height: 2),
                Text(
                  times.join('\n'),
                  style: textTheme.bodySmall?.copyWith(
                    color: palette.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                if (durationBreakdown != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    durationBreakdown,
                    key: ValueKey('plan-step-duration-$index'),
                    style: textTheme.bodySmall?.copyWith(
                      color: palette.accentInk,
                      fontWeight: FontWeight.w600,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
                if (rationale != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    rationale,
                    key: ValueKey('plan-step-rationale-$index'),
                    style: textTheme.bodySmall?.copyWith(
                      color: palette.onSurfaceVariant,
                      height: 1.35,
                    ),
                  ),
                ],
              ],
            ),
          ),
          IconButton(
            key: ValueKey('plan-step-edit-$index'),
            tooltip: 'Chỉnh bước này',
            constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            onPressed: () {
              unawaited(_stopSpeaking());
              _editStep(context, step, sessions: sessions);
            },
            icon: Icon(Icons.edit_outlined, color: palette.accentInk),
          ),
        ],
      ),
    );
  }

  String _buildEstimationBreakdownText({
    required PlanCandidateModel candidate,
    required Iterable<Map<String, dynamic>> Function(Map<String, dynamic> step)
        sessionsOf,
    required int totalBaseMinutes,
    required int bufferMinutes,
    required int bufferPercent,
    required int totalRestMinutes,
  }) {
    final lines = <String>[
      '• Thời gian gốc từng bước: ${totalBaseMinutes}p',
      if (bufferMinutes > 0)
        '• Thời gian đệm ADHD${bufferPercent > 0 ? ' (+$bufferPercent%)' : ''}: +${bufferMinutes}p (tránh ước lượng thiếu & bù trừ chuyển việc)',
    ];
    for (final step in candidate.steps) {
      final serverRationale = CandidateReviewScreen.formatStepRationale(step);
      final durationText = CandidateReviewScreen.formatStepDurationBreakdown(
        step,
        sessions: sessionsOf(step),
      );
      final rawTitle = (step['title'] as String?)?.trim() ?? '';
      final stepTitle = rawTitle.isEmpty ? 'Bước' : rawTitle;
      if (durationText != null && serverRationale != null) {
        lines.add('• $stepTitle: $durationText — $serverRationale');
      } else if (durationText != null) {
        lines.add('• $stepTitle: $durationText');
      } else if (serverRationale != null) {
        lines.add('• $stepTitle: $serverRationale');
      }
    }
    if (totalRestMinutes > 0) {
      lines.add('• Nghỉ ngắn xen kẽ: ${totalRestMinutes}p');
    }
    lines.add('• Chạm biểu tượng bút chì ở mỗi bước để tự chỉnh thời lượng.');
    return lines.join('\n');
  }

  Widget _sessionCard(
    BuildContext context,
    Map<String, dynamic> session, {
    bool hasBuffer = false,
  }) {
    final textTheme = Theme.of(context).textTheme;
    final start =
        DateTime.tryParse(session['scheduled_start'] as String? ?? '');
    final end = DateTime.tryParse(session['scheduled_end'] as String? ?? '');
    String time(DateTime? value) => value == null
        ? 'Chưa xếp giờ'
        : '${value.toLocal().day.toString().padLeft(2, '0')}/${value.toLocal().month.toString().padLeft(2, '0')} ${value.toLocal().hour.toString().padLeft(2, '0')}:${value.toLocal().minute.toString().padLeft(2, '0')}';

    return Padding(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('${time(start)} – ${time(end)}', style: textTheme.titleSmall),
          const SizedBox(height: 4),
          Text(
              '${CandidateReviewScreen._minutes(session['work_seconds'] as int? ?? 0)}p'
              '${hasBuffer ? ' (gồm đệm)' : ''} · '
              'nghỉ ${CandidateReviewScreen._minutes(session['rest_seconds'] as int? ?? 0)}p',
              style: textTheme.bodySmall),
        ],
      ),
    );
  }

  Future<void> _editStep(
    BuildContext context,
    Map<String, dynamic> step, {
    Iterable<Map<String, dynamic>> sessions = const [],
  }) async {
    _pauseVoiceForOverlay();
    final task = context.read<TaskProvider>();
    final durationBreakdown = CandidateReviewScreen.formatStepDurationBreakdown(
      step,
      sessions: sessions,
    );
    final rationale = CandidateReviewScreen.formatStepRationale(step);
    final initialTitle = step['title'] as String? ?? '';
    final initialOutput = step['expected_output'] as String? ?? '';
    final initialMinutes =
        ((step['estimated_base_seconds'] as int? ?? 1500) / 60)
            .round()
            .toString();
    final result = await showModalBottomSheet<
        ({String title, String output, int minutes})>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _CandidateStepEditSheet(
        initialTitle: initialTitle,
        initialOutput: initialOutput,
        initialMinutes: initialMinutes,
        durationBreakdown: durationBreakdown,
        rationale: rationale,
      ),
    );
    if (result == null || !context.mounted) return;
    try {
      await task.editCandidateStep(
        clientStepKey: step['client_step_key'] as String,
        title: result.title,
        expectedOutput: result.output,
        estimatedBaseSeconds: result.minutes * 60,
      );
    } catch (error) {
      if (context.mounted) {
        showMelbelSnackBar(context, 'Chưa sửa được phương án: $error');
      }
    }
  }

  Future<void> _confirm(
    BuildContext context, {
    bool allowPartial = false,
  }) async {
    _pauseVoiceForOverlay();
    final task = context.read<TaskProvider>();
    if (task.planLocked && task.confirmedTask != null) {
      final currentRoute = ModalRoute.of(context);
      await Navigator.pushAndRemoveUntil<void>(
        context,
        MaterialPageRoute<void>(builder: (_) => const PlanLockedScreen()),
        (route) => route.isFirst && route != currentRoute,
      );
      return;
    }
    try {
      await task.confirmCandidateOnBackend(allowPartial: allowPartial);
      unawaited(PreSessionReminderSync.instance.sync());
      if (!context.mounted) return;
      final currentRoute = ModalRoute.of(context);
      await Navigator.pushAndRemoveUntil<void>(
        context,
        MaterialPageRoute<void>(builder: (_) => const PlanLockedScreen()),
        (route) => route.isFirst && route != currentRoute,
      );
    } catch (error) {
      if (context.mounted) {
        showMelbelSnackBar(context, 'Chưa chốt được kế hoạch: $error');
      }
    }
  }

  Future<void> _openFeasibility(
    BuildContext context,
    Map<String, dynamic> feasibility, {
    List<String> unscheduledStepTitles = const [],
  }) async {
    _pauseVoiceForOverlay();
    final task = context.read<TaskProvider>();
    // Khóa phương án lúc mở sheet: đổi revision trong lúc sheet mở thì lựa
    // chọn cũ không được áp lên phương án mới.
    final openedOn = _candidateKey(task.candidate);
    final deficitSeconds = (feasibility['deficit_seconds'] as num?)?.toInt();
    final requiredSeconds = (feasibility['required_seconds'] as num?)?.toInt();
    final availableSeconds =
        (feasibility['available_seconds'] as num?)?.toInt();
    final rawBreakdown = feasibility['breakdown'];
    final summaryLines =
        rawBreakdown is Map && rawBreakdown['summary_lines'] is List
            ? (rawBreakdown['summary_lines'] as List)
                .whereType<String>()
                .map((e) => e.trim())
                .where((e) => e.isNotEmpty)
                .toList()
            : const <String>[];
    final earliestFeasible = DateTime.tryParse(
      feasibility['earliest_feasible_end_at'] as String? ?? '',
    );
    final suggestedExtraSeconds =
        (feasibility['suggested_extra_free_seconds_per_day'] as num?)?.toInt();
    final suggestedExtraMinutes =
        suggestedExtraSeconds != null && suggestedExtraSeconds > 0
            ? (suggestedExtraSeconds / 60).ceil()
            : null;
    final currentCandidate = task.candidate;
    final hasPastSession = currentCandidate != null &&
        currentCandidate.sessions.any((session) {
          final value =
              DateTime.tryParse(session['scheduled_start'] as String? ?? '');
          return value == null || !value.isAfter(DateTime.now());
        });
    final canConfirmPartial = currentCandidate != null &&
        currentCandidate.sessions.isNotEmpty &&
        !hasPastSession;
    final choice = await Navigator.push<FeasibilityAdjustment>(
      context,
      MaterialPageRoute(
        builder: (_) => FeasibilityScreen(
          deficitMinutes:
              deficitSeconds == null ? null : (deficitSeconds / 60).ceil(),
          requiredMinutes:
              requiredSeconds == null ? null : (requiredSeconds / 60).ceil(),
          availableMinutes:
              availableSeconds == null ? null : (availableSeconds / 60).floor(),
          unscheduledStepTitles: unscheduledStepTitles,
          deadlineLabel: task.deadline == null
              ? null
              : _lowerFirst(task.formatDeadline(task.deadline)),
          breakdown: rawBreakdown is Map
              ? Map<String, dynamic>.from(rawBreakdown)
              : null,
          breakdownSummaryLines: summaryLines,
          earliestFeasibleEndAt: earliestFeasible,
          suggestedExtraFreeMinutesPerDay: suggestedExtraMinutes,
          canConfirmPartial: canConfirmPartial,
          scheduledSessionCount: currentCandidate?.sessions.length ?? 0,
        ),
      ),
    );
    if (choice == null || !context.mounted) return;
    if (_candidateKey(context.read<TaskProvider>().candidate) != openedOn) {
      showMelbelSnackBar(
          context, 'Phương án vừa được cập nhật, bạn xem lại nhé.');
      return;
    }
    if (choice == FeasibilityAdjustment.keepCurrent) {
      final task = context.read<TaskProvider>();
      final currentCandidate = task.candidate;
      final hasPastSession = currentCandidate != null &&
          currentCandidate.sessions.any((session) {
            final value =
                DateTime.tryParse(session['scheduled_start'] as String? ?? '');
            return value == null || !value.isAfter(DateTime.now());
          });
      if (currentCandidate != null &&
          currentCandidate.sessions.isNotEmpty &&
          !hasPastSession) {
        await _confirm(
          context,
          allowPartial: !currentCandidate.isFeasible,
        );
        return;
      }
      task.savePlanForLater();
      await Navigator.push<void>(
        context,
        MaterialPageRoute(builder: (_) => const UnconfirmedPlanScreen()),
      );
      return;
    }
    if (choice == FeasibilityAdjustment.applySuggestedDeadline) {
      if (earliestFeasible != null) {
        await _applyRevisedDeadline(context, earliestFeasible);
      } else {
        await _reviseDeadline(context);
      }
      return;
    }
    if (choice == FeasibilityAdjustment.deadline) {
      await _reviseDeadline(context, suggestedDeadline: earliestFeasible);
      return;
    }
    await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => const TaskSummaryScreen(returnToReview: true),
      ),
    );
  }

  Future<void> _reviseDeadline(
    BuildContext context, {
    DateTime? suggestedDeadline,
  }) async {
    final task = context.read<TaskProvider>();
    final revised = await showMelbelExtendDeadlineSheet(
      context,
      currentDeadline: task.deadline,
      suggestedDeadline: suggestedDeadline,
      formatDeadline: task.formatDeadline,
    );
    if (revised == null || !context.mounted) return;
    await _applyRevisedDeadline(context, revised);
  }

  Future<void> _applyRevisedDeadline(
    BuildContext context,
    DateTime revised,
  ) async {
    final task = context.read<TaskProvider>();
    try {
      await task.reviseDeadlineAndRegenerate(revised);
      final effectiveDeadline = task.deadline ?? revised;
      _deadlineBefore = effectiveDeadline;
      final updated = task.candidate;
      final deficitSec =
          (updated?.feasibility['deficit_seconds'] as num?)?.toInt() ?? 0;
      final deficitMin = deficitSec > 0 ? (deficitSec / 60).ceil() : 0;
      final hasPast = updated != null &&
          CandidateReviewScreen.hasPastSession(updated, DateTime.now());
      final deadlineLabel = task.formatDeadline(effectiveDeadline);
      final String message;
      if (updated == null) {
        message =
            'Đã cập nhật hạn chót đến $deadlineLabel, nhưng chưa nhận được phương án mới.';
      } else if (updated.isFeasible && !hasPast) {
        message = 'Đã nới hạn chót đến $deadlineLabel — lịch đã đủ giờ.';
      } else if (deficitMin > 0) {
        message =
            'Đã đổi hạn chót đến $deadlineLabel, nhưng vẫn thiếu ${deficitMin}p trước hạn.';
      } else {
        message =
            'Đã đổi hạn chót đến $deadlineLabel, lịch vẫn chưa đủ giờ trước hạn.';
      }
      if (context.mounted) {
        showMelbelSnackBar(context, message);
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
      showMelbelSnackBar(context, 'Chưa tính lại được: ${error.message}');
    } catch (error) {
      if (context.mounted) {
        showMelbelSnackBar(context, 'Chưa tính lại được: $error');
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
        showMelbelSnackBar(context, 'Chưa tạo được phương án: $error');
      }
    }
  }
}

class _CandidateStepEditSheet extends StatefulWidget {
  const _CandidateStepEditSheet({
    required this.initialTitle,
    required this.initialOutput,
    required this.initialMinutes,
    this.durationBreakdown,
    this.rationale,
  });

  final String initialTitle;
  final String initialOutput;
  final String initialMinutes;
  final String? durationBreakdown;
  final String? rationale;

  @override
  State<_CandidateStepEditSheet> createState() =>
      _CandidateStepEditSheetState();
}

class _CandidateStepEditSheetState extends State<_CandidateStepEditSheet> {
  final _form = GlobalKey<FormState>();
  late String _title = widget.initialTitle;
  late String _output = widget.initialOutput;
  late String _minutes = widget.initialMinutes;
  late final TextEditingController _minutesController =
      TextEditingController(text: widget.initialMinutes);

  @override
  void dispose() {
    _minutesController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final selectedMin = int.tryParse(_minutes.trim());
    final durationBreakdown = widget.durationBreakdown;
    final rationale = widget.rationale;
    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          20,
          8,
          20,
          MediaQuery.viewInsetsOf(context).bottom + 20,
        ),
        child: Form(
          key: _form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Chỉnh bước kế hoạch',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              if (durationBreakdown != null || rationale != null) ...[
                const SizedBox(height: 10),
                MelbelCard(
                  key: const ValueKey('step-editor-rationale-card'),
                  elevated: false,
                  borderRadius: MelbelMetrics.miniCardRadius,
                  tone: MelbelCardTone.muted,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.schedule_rounded,
                        size: 18,
                        color: context.melbel.accentInk,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (durationBreakdown != null)
                              Text(
                                'Cách tính: $durationBreakdown',
                                style: Theme.of(context)
                                    .textTheme
                                    .bodySmall
                                    ?.copyWith(
                                  color: context.melbel.onSurface,
                                  fontWeight: FontWeight.w600,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            if (rationale != null) ...[
                              if (durationBreakdown != null)
                                const SizedBox(height: 4),
                              Text(
                                durationBreakdown == null
                                    ? 'Cách tính: $rationale'
                                    : rationale,
                                style: Theme.of(context)
                                    .textTheme
                                    .bodySmall
                                    ?.copyWith(
                                      color: context.melbel.onSurfaceVariant,
                                      height: 1.35,
                                    ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 14),
              TextFormField(
                initialValue: _title,
                minLines: 1,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: 'Tên bước',
                ),
                onChanged: (value) => _title = value,
                validator: (value) =>
                    (value ?? '').trim().isEmpty ? 'Nhập tên bước.' : null,
              ),
              const SizedBox(height: 12),
              TextFormField(
                initialValue: _output,
                minLines: 1,
                maxLines: null,
                decoration: const InputDecoration(
                  labelText: 'Kết quả mong muốn',
                ),
                onChanged: (value) => _output = value,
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
                        setState(() {
                          _minutes = '$preset';
                          _minutesController.text = _minutes;
                          _minutesController.selection =
                              TextSelection.collapsed(offset: _minutes.length);
                        });
                      },
                    ),
                ],
              ),
              const SizedBox(height: 8),
              TextFormField(
                controller: _minutesController,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  hintText: 'Thời lượng ước tính (phút)',
                  floatingLabelBehavior: FloatingLabelBehavior.never,
                ),
                onChanged: (value) => setState(() => _minutes = value),
                validator: (value) =>
                    (int.tryParse(value?.trim() ?? '') ?? 0) < 1
                        ? 'Nhập số phút từ 1 trở lên.'
                        : null,
              ),
              const SizedBox(height: 16),
              PrimaryCta(
                label: 'Gửi thay đổi',
                onPressed: () {
                  if (_form.currentState!.validate()) {
                    Navigator.pop(
                      context,
                      (
                        title: _title.trim(),
                        output: _output.trim(),
                        minutes: int.parse(_minutes.trim()),
                      ),
                    );
                  }
                },
              ),
              const SizedBox(height: 8),
              SecondaryCta(
                label: 'Để sau',
                onPressed: () => Navigator.pop(context),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
