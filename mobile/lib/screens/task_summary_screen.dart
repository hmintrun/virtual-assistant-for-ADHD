import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/api_client.dart';
import '../core/api_session.dart';
import '../core/responsive_layout.dart';
import '../core/theme.dart';
import '../models/planning_models.dart';
import '../providers/task_provider.dart';
import '../services/voice_endpointing.dart';
import '../services/calendar_api.dart';
import '../services/availability_start_hint.dart';
import '../services/plan_voice_intent.dart';
import '../services/plan_voice_summary.dart';
import '../services/schedule_service.dart';
import '../widgets/calendar_fallback.dart';
import '../widgets/melbel_artwork.dart';
import '../widgets/melbel_ui.dart';
import 'calendar_connect_screen.dart';
import 'candidate_review_screen.dart';
import 'drafts_screen.dart';
import 'uf2_screens.dart';

/// Kết quả kiểm tra tính hợp lệ theo thời điểm hiện tại của một gợi ý
/// Google Calendar trong [TaskSummaryScreen] (#161).
@visibleForTesting
class ResolvedCalendarSuggestion {
  const ResolvedCalendarSuggestion({
    required this.original,
    required this.start,
    required this.end,
    required this.wasClipped,
  });

  final CalendarFreeSlotSuggestion original;
  final DateTime start;
  final DateTime end;
  final bool wasClipped;

  AvailabilitySlot toSlot() {
    final source = original.selection;
    // Khi chỉ nhận phần còn lại, nguồn và giờ lưu trong nháp phải trùng nhau.
    return AvailabilitySlot(
      start: start,
      end: end,
      selection: source == null
          ? null
          : (
              connectionId: source.connectionId,
              sourceKey: source.sourceKey,
              start: start,
              end: end,
            ),
    );
  }
}

@visibleForTesting
DateTime ceilToMinuteUtc(DateTime instant) {
  final utc = instant.toUtc();
  if (utc.second == 0 && utc.millisecond == 0 && utc.microsecond == 0) {
    return utc;
  }
  return DateTime.utc(utc.year, utc.month, utc.day, utc.hour, utc.minute)
      .add(const Duration(minutes: 1));
}

@visibleForTesting
ResolvedCalendarSuggestion? resolveValidCalendarSuggestion(
  CalendarFreeSlotSuggestion suggestion, {
  required DateTime now,
  DateTime? deadline,
}) {
  final nowUtc = now.toUtc();
  final startUtc = suggestion.start.toUtc();
  final endUtc = suggestion.end.toUtc();
  if (!endUtc.isAfter(nowUtc)) {
    return null;
  }
  if (deadline != null && endUtc.isAfter(deadline.toUtc())) {
    return null;
  }
  if (startUtc.isBefore(nowUtc)) {
    final clippedStart = ceilToMinuteUtc(nowUtc);
    if (!endUtc.isAfter(clippedStart)) {
      return null;
    }
    if (deadline != null && !clippedStart.isBefore(deadline.toUtc())) {
      return null;
    }
    return ResolvedCalendarSuggestion(
      original: suggestion,
      start: clippedStart,
      end: endUtc,
      wasClipped: true,
    );
  }
  if (!endUtc.isAfter(startUtc)) {
    return null;
  }
  return ResolvedCalendarSuggestion(
    original: suggestion,
    start: startUtc,
    end: endUtc,
    wasClipped: false,
  );
}

class TaskSummaryScreen extends StatefulWidget {
  const TaskSummaryScreen({
    super.key,
    this.returnToReview = false,
    this.speaker,
    this.listener,
    this.scheduledSessions,
    this.calendarSuggestions,
    this.calendarApi,
    this.nowProvider,
  });

  final bool returnToReview;

  /// null → giọng Melbel dùng chung (cùng giọng/nhịp với màn kế hoạch).
  final PlanSpeaker? speaker;

  /// null → nhận diện giọng nói trên máy.
  final PlanCommandListener? listener;

  /// Phiên đã chốt truyền sẵn cho test/màn gọi; null → tự tải ngầm nếu có session.
  final List<Map<String, dynamic>>? scheduledSessions;

  /// Gợi ý từ Google Calendar truyền sẵn cho test/demo (strictly non-binding).
  final List<CalendarFreeSlotSuggestion>? calendarSuggestions;

  /// CalendarApi dùng để tải gợi ý giờ rảnh nếu chưa truyền [calendarSuggestions].
  final CalendarApi? calendarApi;

  /// Nguồn thời gian hiện tại phục vụ kiểm thử gợi ý hết hạn (#161).
  final DateTime Function()? nowProvider;

  /// Bản tóm tắt đã đọc gần nhất: mở lại màn không đọc lặp.
  static String? _lastRecapKey;
  static final Map<String, String> _unsentClarifications = {};

  @visibleForTesting
  static void debugResetRecap() => _lastRecapKey = null;

  @visibleForTesting
  static void debugClearUnsentClarifications() => _unsentClarifications.clear();

  /// Số màn Tóm tắt đang nằm trong ngăn xếp: màn Kế hoạch dùng để biết nên
  /// quay lại (pop) hay mở mới khi cần người dùng duyệt lại tóm tắt.
  static int _openCount = 0;
  static bool get isOpenBelow => _openCount > 0;

  @override
  State<TaskSummaryScreen> createState() => _TaskSummaryScreenState();
}

class _TaskSummaryScreenState extends State<TaskSummaryScreen>
    with WidgetsBindingObserver {
  late final TextEditingController _scopeController;
  late final TextEditingController _clarificationController;
  late final FocusNode _scopeFocusNode;
  TaskProvider? _taskProvider;
  final List<AvailabilitySlot> _pendingRemovedSlots = [];
  List<Map<String, dynamic>> _scheduledSessions = const [];
  List<CalendarFreeSlotSuggestion> _calendarSuggestions = const [];
  bool _calendarSuggestionsRequested = false;
  bool _loadingCalendarSuggestions = false;
  bool _calendarNeedsReconnect = false;
  String? _calendarSuggestionMessage;
  bool _isSubmitting = false;
  bool _editingTitle = false;
  bool _hasTypedClarification = false;
  String? _clarificationError;

  DateTime? _initialDeadline;
  int? _initialSummaryRevision;
  String? _suppressedInitialRecapKey;
  String? _lastSyncedDraftId;
  int? _lastSyncedSummaryRevision;

  // Giọng Melbel: đọc lại thông tin + nghe lệnh "Chỉnh sửa".
  PlanSpeaker? _speakerInstance;
  PlanCommandListener? _listenerInstance;
  bool _listening = false;
  bool _openingMic = false;
  bool _startingMicNative = false;
  bool _voiceBusy = false;
  String _heard = '';
  VoidCallback? _finishListening;
  Future<void> Function({bool fromVoice})? _primaryAction;
  String _recap = '';
  late final _routeCover = MelbelRouteCoverSubscription(_pauseVoiceForOverlay);

  /// Tăng khi mở mic / rời màn / app vào nền → kết quả STT tới muộn bị bỏ.
  int _voiceToken = 0;

  bool get _isCurrentRoute => ModalRoute.of(context)?.isCurrent ?? true;

  bool _canRespondToVoice(int token) =>
      mounted && token == _voiceToken && _isCurrentRoute;

  void _invalidateVoice() {
    _voiceToken++;
    _openingMic = false;
    final wasListening =
        _listening || _startingMicNative || _finishListening != null;
    _finishListening = null;
    if (!wasListening) {
      _startingMicNative = false;
      _heard = '';
      return;
    }
    unawaited(_listener.cancel().catchError((_) {}));
    _heard = '';
    if (mounted) {
      setState(() {
        _listening = false;
        _startingMicNative = false;
      });
    } else {
      _startingMicNative = false;
    }
  }

  DateTime _currentNow() => (widget.nowProvider ?? DateTime.now)();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      final task = _taskProvider;
      if (task != null) {
        _saveClarificationCache(task, _clarificationController.text);
      }
    }
    if (state == AppLifecycleState.inactive && _startingMicNative) return;
    if (state != AppLifecycleState.resumed) {
      _pauseVoiceForOverlay();
      return;
    }
    if (!mounted || !_isCurrentRoute) return;
    setState(() {});
    unawaited(_taskProvider?.refreshCalendarReviews());
    if (widget.calendarSuggestions == null &&
        (widget.calendarApi != null || ApiSession.current != null)) {
      unawaited(_loadCalendarSuggestions());
    }
  }

  PlanSpeaker get _speaker => _speakerInstance ??=
      RoutePlanSpeaker(widget.speaker ?? CandidateReviewScreen.defaultSpeaker);

  void _onListenerStatusChanged() {
    if (mounted) setState(() {});
  }

  PlanCommandListener get _listener {
    final existing = _listenerInstance;
    if (existing != null) return existing;
    final created = widget.listener ?? PlanCommandListener.createDefault();
    _listenerInstance = created;
    created.statusNotice?.addListener(_onListenerStatusChanged);
    return created;
  }

  Future<void> _say(String text) async {
    if (!mounted || _listening || _openingMic || !_isCurrentRoute) return;
    try {
      await _speaker.speak(text);
    } catch (_) {}
  }

  Future<void> _hush() async {
    final speaker = _speakerInstance;
    if (speaker == null) return;
    try {
      await speaker.stop();
    } catch (_) {}
  }

  /// Bản tóm tắt mới (vừa phân tích / vừa sửa) → Melbel đọc lại 1 lần.
  void _recapIfFresh(TaskProvider task, String recap) {
    _recap = recap;
    final draft = task.draft;
    if (draft == null ||
        task.isApiBusy ||
        _isSubmitting ||
        _voiceBusy ||
        !_isCurrentRoute) {
      return;
    }
    final key = _recapKey(draft);
    if (_suppressedInitialRecapKey == key) return;
    if (TaskSummaryScreen._lastRecapKey == key) return;
    final life = WidgetsBinding.instance.lifecycleState;
    if (life != null && life != AppLifecycleState.resumed) return;
    final token = _voiceToken;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_canRespondToVoice(token) ||
          _listening ||
          _openingMic ||
          _recap != recap ||
          TaskSummaryScreen._lastRecapKey == key) {
        return;
      }
      TaskSummaryScreen._lastRecapKey = key;
      unawaited(_say(recap));
    });
  }

  String _recapKey(PlanningDraftModel draft) {
    final reviews = draft.clarificationIssues
        .where((issue) => issue['blocking'] == true && isReviewRequiredIssue(issue))
        .map((issue) => issue['question'] ?? issue['message'] ?? issue['code']);
    return '${draft.draftId}:${draft.summaryRevision}:${reviews.join('|')}';
  }

  // Không áp lệnh thu cho một bản nháp lên nội dung vừa được thay thế.
  Object _voiceTarget() {
    final task = context.read<TaskProvider>();
    final draft = task.draft;
    return (
      task,
      draft?.draftId,
      draft?.summaryRevision,
      draft?.planningInputRevision,
      task.title,
      _scopeController.text,
      _clarificationController.text,
      task.deadline,
      task.availabilitySummary,
    );
  }

  Future<void> _toggleListening() async {
    if (_listening) {
      if (_startingMicNative) {
        _invalidateVoice();
        return;
      }
      if (_listenerInstance?.isProcessing == true) return;
      final finish = _finishListening;
      try {
        await _listener.stop();
      } catch (_) {}
      finish?.call();
      return;
    }
    if (_voiceBusy || _openingMic) return;
    _openingMic = true;
    // Token lấy trước khi chờ loa dừng: vào nền giữa chừng → không bật mic.
    final token = ++_voiceToken;
    final target = _voiceTarget();
    await _hush();
    if (token == _voiceToken) _openingMic = false;
    if (!_canRespondToVoice(token) || target != _voiceTarget()) return;
    setState(() {
      _listening = true;
      _startingMicNative = true;
      _heard = '';
    });
    var finished = false;
    bool stale() => token != _voiceToken || !mounted;
    void finish({bool process = true}) {
      if (finished || stale()) return;
      finished = true;
      _finishListening = null;
      setState(() => _listening = false);
      if (!process) return;
      if (target != _voiceTarget()) {
        _heard = '';
        if (_isCurrentRoute) {
          showMelbelSnackBar(context, 'Thông tin vừa thay đổi. Bạn kiểm tra lại rồi nói nhé.');
        }
        return;
      }
      unawaited(_handleVoice(_heard, token: token));
    }

    void interrupted([String? customMessage]) {
      if (finished || stale()) return;
      finish(process: false);
      if (_isCurrentRoute) {
        final trimmed = customMessage?.trim() ?? '';
        final message = trimmed.contains(' ') && !trimmed.startsWith('error_')
            ? trimmed
            : 'Chưa nghe trọn câu. Bấm Chỉnh sửa để nói lại hoặc sửa trực tiếp.';
        showMelbelSnackBar(context, message);
      }
    }

    // Chạm dừng chỉ có thể gửi câu sửa. Lệnh chốt / để sau phải có
    // kết quả cuối, kể cả khi nhận phần đầu của câu hỏi "chốt được chưa?".
    void finishWithoutFinal() {
      if (PlanVoiceIntentParser.classify(_heard) == PlanVoiceIntent.adjust) {
        finish();
      } else {
        interrupted();
      }
    }

    _finishListening = finishWithoutFinal;
    bool started;
    try {
      final starting = _listener.start(
        onWords: (words, isFinal) {
          if (finished || stale()) return;
          if (!_isCurrentRoute) {
            _invalidateVoice();
            return;
          }
          setState(() => _heard = words);
          if (isFinal) finish();
        },
        onError: interrupted,
        onDone: finishWithoutFinal,
      );
      // #142: bật mic không trả lời thì tự thoát "Đang nghe…". Chờ lâu hơn
      // mức hộp thoại xin quyền micro lần đầu để không cắt ngang người dùng.
      started = await starting.timeout(
        kVoicePermissionPromptTimeout + const Duration(seconds: 2),
        onTimeout: () {
          if (!finished && !stale()) {
            unawaited(_listener.cancel().catchError((_) {}));
          }
          return false;
        },
      );
    } catch (_) {
      started = false;
    } finally {
      if (token == _voiceToken) {
        if (mounted) {
          setState(() => _startingMicNative = false);
        } else {
          _startingMicNative = false;
        }
      }
    }
    if (!started && !finished && !stale()) {
      finish(process: false);
      if (mounted) showMelbelSnackBar(context, planVoiceMicUnavailableMessage);
    }
  }

  /// "ok / tạo phương án" → đi tiếp; "để sau" → lưu nháp; câu khác → gửi AI
  /// sửa bản tóm tắt (Python tính ngày giờ) rồi Melbel đọc lại bản mới.
  Future<void> _handleVoice(String transcript, {required int token}) async {
    if (!_canRespondToVoice(token)) return;
    final task = context.read<TaskProvider>();
    switch (PlanVoiceIntentParser.classify(transcript)) {
      case PlanVoiceIntent.confirm:
        final action = _primaryAction;
        if (action == null) {
          await _say(_recap);
        } else {
          await action(fromVoice: true);
        }
        return;
      case PlanVoiceIntent.later:
        await _saveDraft(fromVoice: true);
        return;
      case PlanVoiceIntent.unclear:
        if (!task.canPlan &&
            RegExp(
              r'^(?:hôm\s+nay|tối\s+nay|sáng\s+nay|chiều\s+nay|trưa\s+nay|ngày\s+mai|mai|sáng\s+mai|chiều\s+mai|tối\s+mai)[.!]?$',
              caseSensitive: false,
            ).hasMatch(transcript.trim())) {
          break;
        }
        await _say(PlanVoiceSummary.unclearPrompt);
        return;
      case PlanVoiceIntent.needsDetail:
        await _say(PlanVoiceSummary.draftNeedsDetailPrompt);
        return;
      case PlanVoiceIntent.adjust:
        break;
    }
    if (task.isApiBusy) return;
    setState(() => _voiceBusy = true);
    final spokenScope = PlanVoiceIntentParser.scopeFrom(transcript)?.trim();
    if (spokenScope != null && spokenScope.isNotEmpty) {
      _scopeController.text = spokenScope;
    }
    task.setScope(_scopeController.text.trim());
    try {
      await task.submitClarification(transcript.trim());
      if (spokenScope != null &&
          spokenScope.isNotEmpty &&
          task.draft != null &&
          task.scope.trim().isEmpty) {
        _scopeController.text = spokenScope;
        task.setScope(spokenScope);
        await task.updateDraftOnBackend();
      }
      if (mounted) _initialDeadline = task.deadline;
    } catch (_) {
      if (_canRespondToVoice(token)) {
        unawaited(_say(PlanVoiceSummary.adjustFailedPrompt));
      }
      return;
    } finally {
      if (mounted) setState(() => _voiceBusy = false);
    }
    final draft = task.draft;
    if (mounted && !_canRespondToVoice(token) && draft != null) {
      // Giữ dữ liệu mới và bỏ lượt đọc lại của lệnh đã bị gián đoạn.
      TaskSummaryScreen._lastRecapKey = _recapKey(draft);
    }
  }

  String _clarificationCacheKey(TaskProvider task) =>
      task.draft?.draftId ?? 'no_draft:${task.inputText.trim()}';

  void _saveClarificationCache(TaskProvider task, String value) {
    final key = _clarificationCacheKey(task);
    if (value.trim().isEmpty) {
      TaskSummaryScreen._unsentClarifications.remove(key);
    } else {
      TaskSummaryScreen._unsentClarifications[key] = value;
    }
  }

  void _clearClarificationState(TaskProvider task) {
    _clarificationController.clear();
    _hasTypedClarification = false;
    TaskSummaryScreen._unsentClarifications
        .remove(_clarificationCacheKey(task));
  }

  void _clearPendingUndo() {
    _pendingRemovedSlots.clear();
    MelbelSnackBarGuard.invalidateOwner(
      this,
      messenger: ScaffoldMessenger.maybeOf(context),
    );
  }

  @override
  void initState() {
    super.initState();
    TaskSummaryScreen._openCount++;
    WidgetsBinding.instance.addObserver(this);
    final task = context.read<TaskProvider>();
    _taskProvider = task;
    unawaited(task.refreshCalendarReviews());
    _initialDeadline = task.deadline;
    _initialSummaryRevision = task.draft?.summaryRevision;
    _lastSyncedDraftId = task.draft?.draftId;
    _lastSyncedSummaryRevision = task.draft?.summaryRevision;
    if (widget.returnToReview && task.draft != null &&
        !task.draft!.clarificationIssues.any(
            (issue) => issue['blocking'] == true && isReviewRequiredIssue(issue))) {
      _suppressedInitialRecapKey = _recapKey(task.draft!);
    }
    _scopeController = TextEditingController(text: task.scope);
    _clarificationController = TextEditingController(
      text: TaskSummaryScreen
              ._unsentClarifications[_clarificationCacheKey(task)] ??
          '',
    );
    _hasTypedClarification = _clarificationController.text.trim().isNotEmpty;
    _scopeFocusNode = FocusNode();
    if (widget.scheduledSessions != null) {
      _scheduledSessions = widget.scheduledSessions!;
    } else if (ApiSession.current != null) {
      unawaited(_loadScheduledSessions());
    }
    if (widget.calendarSuggestions != null) {
      _calendarSuggestions = List.of(widget.calendarSuggestions!);
      _calendarSuggestionsRequested = true;
    }
  }

  Future<void> _loadCalendarSuggestions({bool userInitiated = false}) async {
    if (_loadingCalendarSuggestions) {
      return;
    }
    if (widget.calendarApi == null && ApiSession.current == null) {
      if (mounted) {
        setState(() {});
        if (userInitiated) {
          showMelbelSnackBar(
            context,
            'Chưa kết nối Google Calendar để tải gợi ý mới.',
          );
        }
      }
      return;
    }
    if (mounted) {
      setState(() => _loadingCalendarSuggestions = true);
    }
    try {
      final now = _currentNow();
      final deadline = _taskProvider?.deadline;
      final windowEnd = (deadline != null && deadline.isAfter(now))
          ? deadline
          : now.add(const Duration(days: 7));
      final calApi = widget.calendarApi ?? CalendarApi();
      final List<CalendarFreeSlotSuggestion> items;
      var needsReconnect = false;
      String? statusMessage;
      if (widget.calendarApi == null) {
        final result = await calApi.fetchFreeSlotSuggestionsWithStatus(
          windowStart: now,
          windowEnd: windowEnd,
        );
        items = result.suggestions;
        needsReconnect =
            result.status == CalendarFreeSlotSuggestionsStatus.needsReconnect;
        statusMessage = needsReconnect ? result.message : null;
      } else {
        items = await calApi.loadFreeSlotSuggestions(
          windowStart: now,
          windowEnd: windowEnd,
        );
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _calendarSuggestions = items;
        _calendarNeedsReconnect = needsReconnect;
        _calendarSuggestionMessage = statusMessage;
      });
      if (userInitiated && items.isEmpty && !needsReconnect) {
        showMelbelSnackBar(
          context,
          'Hiện chưa có thêm khung rảnh gợi ý từ Google Calendar.',
        );
      }
    } on ApiException catch (error) {
      if (!mounted) return;
      final needsReconnect = error.requiresCalendarReconnect ||
          error.code == 'CALENDAR_RECONNECT_REQUIRED' ||
          error.message.toLowerCase().contains('kết nối lại');
      setState(() {
        _calendarNeedsReconnect = needsReconnect;
        _calendarSuggestionMessage = needsReconnect ? error.message : null;
      });
      if (userInitiated && !needsReconnect) {
        showMelbelSnackBar(
          context,
          'Không tải được gợi ý Google Calendar mới. Thử lại nhé.',
        );
      }
    } catch (_) {
      if (mounted && userInitiated) {
        showMelbelSnackBar(
          context,
          'Không tải được gợi ý Google Calendar mới. Thử lại nhé.',
        );
      }
    } finally {
      if (mounted) {
        setState(() => _loadingCalendarSuggestions = false);
      }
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
      // Cảnh báo trùng giờ là gợi ý nhẹ; lỗi mạng không chặn tạo việc.
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _routeCover.bind(ModalRoute.of(context));
    _taskProvider = context.read<TaskProvider>();
    if (!_calendarSuggestionsRequested &&
        widget.calendarSuggestions == null &&
        (widget.calendarApi != null || ApiSession.current != null)) {
      _calendarSuggestionsRequested = true;
      unawaited(_loadCalendarSuggestions());
    }
  }

  @override
  void dispose() {
    _routeCover.dispose();
    TaskSummaryScreen._openCount--;
    WidgetsBinding.instance.removeObserver(this);
    _voiceToken++;
    final task = _taskProvider;
    if (task != null) {
      _saveClarificationCache(task, _clarificationController.text);
    }
    _pendingRemovedSlots.clear();
    MelbelSnackBarGuard.invalidateOwner(this);
    unawaited(_hush());
    final listener = _listenerInstance;
    if (listener != null) {
      listener.statusNotice?.removeListener(_onListenerStatusChanged);
      unawaited(listener.dispose().catchError((_) {}));
    }
    _scopeController.dispose();
    _clarificationController.dispose();
    _scopeFocusNode.dispose();
    super.dispose();
  }

  void _syncScopeFromBackend(
    String scope, {
    String? draftId,
    int? summaryRevision,
    DateTime? serverDeadline,
  }) {
    final draftChanged = draftId != _lastSyncedDraftId;
    final revisionChanged = summaryRevision != _lastSyncedSummaryRevision;
    if (draftChanged || revisionChanged) {
      _lastSyncedDraftId = draftId;
      _lastSyncedSummaryRevision = summaryRevision;
      _initialDeadline = serverDeadline;
    } else if (_scopeController.text.trim().isNotEmpty && scope.trim().isEmpty) {
      // Giữ phần Phạm vi người dùng đã gõ khi backend refresh bản nháp cũ chưa có scope (#194).
      return;
    }
    if (_scopeFocusNode.hasFocus || _scopeController.text == scope) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _scopeFocusNode.hasFocus) return;
      final latestScope = context.read<TaskProvider>().scope;
      if (!draftChanged &&
          _scopeController.text.trim().isNotEmpty &&
          latestScope.trim().isEmpty) {
        return;
      }
      if (_scopeController.text == latestScope) return;
      _scopeController.value = TextEditingValue(
        text: latestScope,
        selection: TextSelection.collapsed(offset: latestScope.length),
      );
    });
  }

  /// Trước khi mở sheet/màn khác: tắt mic + Melbel im, bỏ câu nói tới muộn.
  void _pauseVoiceForOverlay() {
    _invalidateVoice();
    unawaited(_hush());
  }

  // #206 Dùng mốc đã neo khi server nhận câu, không cộng lại độ trễ
  // theo đồng hồ mỗi lần dựng màn hình. Chỉ hỗ trợ hiển thị, không ghi khung.
  String? _pendingAvailabilityQuestion(TaskProvider task) {
    if (task.hasAvailability || task.availabilityCleared || task.hasConflict) {
      return null;
    }
    final pending = task.draft?.clarificationIssues.where((issue) =>
        issue['blocking'] == true && issue['field_path'] == 'availability');
    if (pending == null || pending.length != 1) return null;
    final question = pending.single['question']?.toString().trim() ?? '';
    if (RegExp(r'^Bạn rảnh từ \d{1,2}:\d{2}(?: ngày \d{1,2}/\d{1,2})? đến mấy giờ\?$')
            .hasMatch(question) ||
        question == 'Tối nay bạn rảnh từ mấy giờ đến mấy giờ?') {
      return question;
    }
    return null;
  }

  DateTime? _suggestedStart(TaskProvider task) {
    if (task.hasAvailability || task.availabilityCleared || task.hasConflict) {
      return null;
    }
    final now = _currentNow();
    final pending = _pendingAvailabilityQuestion(task);
    if (pending != null) {
      final fromQuestion = availabilityStartHintFromQuestion(
        pending,
        now: now,
        deadline: task.deadline,
      );
      if (fromQuestion != null) return fromQuestion;
    }
    return availabilityStartHint(
      task.inputText,
      now: now,
      deadline: task.deadline,
    );
  }

  Future<void> _pickAvailability(TaskProvider task) async {
    _pauseVoiceForOverlay();
    final picked = await showMelbelAvailabilitySlotsSheet(
      context: context,
      deadline: task.deadline,
      initialStart: _suggestedStart(task),
      preferredDay: task.preferredDay,
      hasExistingSlots: task.editableAvailabilitySlots.isNotEmpty,
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    final beforeCount = task.editableAvailabilitySlots.length;
    task.addAvailabilitySlots([
      for (final item in picked)
        AvailabilitySlot(start: item.start, end: item.end),
    ]);
    if (beforeCount > 0 &&
        task.editableAvailabilitySlots.length < beforeCount + picked.length) {
      showMelbelSnackBar(context, 'Đã gộp khung giờ trùng lặp.');
    }
  }

  Future<void> _editAvailability(
    TaskProvider task,
    int index,
    AvailabilitySlot slot,
  ) async {
    _pauseVoiceForOverlay();
    final picked = await showMelbelAvailabilityRangeSheet(
      context: context,
      deadline: task.deadline,
      initialStart: slot.start,
      initialEnd: slot.end,
      preferredDay: task.preferredDay,
      hasExistingSlots: true,
      title: 'Sửa khung giờ rảnh',
      confirmLabel: 'Lưu thay đổi',
    );
    if (picked == null || !mounted) return;
    _clearPendingUndo();
    final beforeCount = task.editableAvailabilitySlots.length;
    task.updateAvailabilitySlotAt(
      index,
      AvailabilitySlot(start: picked.start, end: picked.end),
    );
    if (task.editableAvailabilitySlots.length < beforeCount) {
      showMelbelSnackBar(context, 'Đã gộp khung giờ trùng lặp.');
    }
  }

  void _showPendingPlanSnackBarIfNeeded(TaskProvider task) {
    if (task.canPlan) return;
    final remainingBlockers = task.draft?.clarificationIssues
            .where((issue) => issue['blocking'] == true)
            .toList() ??
        const <JsonMap>[];
    final onlyReviewRemaining = remainingBlockers.isNotEmpty &&
        remainingBlockers.every(isReviewRequiredIssue);
    final missingLabels = <String>[
      if (task.deadline == null) 'hạn chót',
      if (!task.hasAvailability) 'giờ rảnh',
      if (task.scope.trim().isEmpty &&
          remainingBlockers.any((issue) =>
              issue['field_path'] == 'scope' ||
              issue['field_path'] == 'summary.scope' ||
              issue['code'] == 'MISSING_SCOPE'))
        'phạm vi',
    ];
    final String message;
    if (onlyReviewRemaining) {
      message = 'Cần xác nhận thông tin trước khi tạo phương án.';
    } else if (missingLabels.isNotEmpty) {
      message =
          'Chưa đủ thông tin bắt buộc: còn thiếu ${missingLabels.join(', ')}.';
    } else {
      message = 'Chưa đủ thông tin bắt buộc.';
    }
    showMelbelSnackBar(context, message);
  }

  Future<void> _skipWithDefaults(TaskProvider task) async {
    if (_isSubmitting || task.isApiBusy) return;
    _pauseVoiceForOverlay();
    setState(() {
      _clarificationError = null;
      _isSubmitting = true;
    });
    try {
      task.applyQuickDefaultsIfMissing(fillScopeFromTitle: true);
      if (task.scope.trim().isNotEmpty &&
          _scopeController.text.trim() != task.scope.trim()) {
        _scopeFocusNode.unfocus();
        _scopeController.text = task.scope;
      }
      if (task.draft != null) {
        // Mặc định chỉ điền phần thiếu. Đề xuất chỉnh giờ vẫn chờ người dùng.
        await task.updateDraftOnBackend();
      } else {
        await task.prepareDraftAndAnalyze();
      }
      if (!mounted) return;
      _initialDeadline = task.deadline;
      _clarificationController.clear();
      if (task.canPlan) {
        showMelbelSnackBar(
          context,
          'Đã điền mặc định · sẵn sàng tạo phương án.',
        );
      } else {
        _showPendingPlanSnackBarIfNeeded(task);
      }
      setState(() {});
    } on ApiException catch (error) {
      if (!mounted) return;
      _showDraftErrorSnackBar(task, error);
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  void _showDraftErrorSnackBar(
    TaskProvider task,
    ApiException error, {
    bool creatingCandidate = false,
  }) {
    if (error.isConfirmedDraftTransition) {
      unawaited(task.restoreBackendState());
      showMelbelSnackBar(context, 'Bản nháp này đã được chốt thành công việc.');
    } else if (isCalendarUnavailable(error)) {
      clearMelbelSnackBars(context);
      showCalendarFallbackSnackBar(context,
          onUseManualAvailability: _generateWithManualAvailability);
    } else {
      showMelbelSnackBar(
        context,
        creatingCandidate
            ? 'Đã lưu bản nháp, nhưng chưa tạo được phương án lịch: $error'
            : 'Chưa cập nhật được bản nháp: $error',
      );
    }
  }

  Future<void> _confirmKeepCurrent(
    TaskProvider task, {
    required bool availabilityOnly,
    bool keepAll = false,
  }) async {
    if (_isSubmitting || task.isApiBusy) return;
    _pauseVoiceForOverlay();
    _clearPendingUndo();
    setState(() {
      _clarificationError = null;
      _isSubmitting = true;
    });
    try {
      if (availabilityOnly) {
        await task.confirmKeepCurrentAvailabilityOnBackend();
      } else {
        await task.submitClarification(
          keepAll ? 'giữ nguyên tất cả' : 'giữ nguyên',
        );
      }
      if (!mounted) return;
      _initialDeadline = task.deadline;
      _clearClarificationState(task);
      _showPendingPlanSnackBarIfNeeded(task);
      setState(() {});
    } on ApiException catch (error) {
      if (!mounted) return;
      _showDraftErrorSnackBar(task, error);
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  Future<void> _submitQuickClarification(
    TaskProvider task,
    String message,
  ) async {
    if (_isSubmitting || task.isApiBusy) return;
    _pauseVoiceForOverlay();
    _clearPendingUndo();
    setState(() {
      _clarificationError = null;
      _isSubmitting = true;
    });
    try {
      await task.submitClarification(message);
      if (!mounted) return;
      _initialDeadline = task.deadline;
      _clearClarificationState(task);
      _showPendingPlanSnackBarIfNeeded(task);
      setState(() {});
    } on ApiException catch (error) {
      if (!mounted) return;
      _showDraftErrorSnackBar(task, error);
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  DateTime? _draftDeadlineOf(PlanningDraftModel? draft) {
    final tc = draft?.summary['time_constraint'];
    if (tc is! Map) return null;
    final raw = tc['deadline_at'] ?? tc['finish_by_at'] ?? tc['end_at'];
    return raw is String ? DateTime.tryParse(raw)?.toLocal() : null;
  }

  bool _sameInstant(DateTime? a, DateTime? b) {
    if (a == null || b == null) return a == b;
    return a.isAtSameMomentAs(b);
  }

  bool _hasTitleEdited(TaskProvider task, PlanningDraftModel draft) {
    final currentTitle = task.title.trim();
    final rawTitle = draft.summary['title'] ??
        draft.summary['goal'] ??
        draft.summary['description'];
    final normalizedServerTitle = TaskProvider.conciseDraftTitle(
      rawTitle is String ? rawTitle : null,
      draft.rawInput ?? task.inputText,
    ).trim();
    return currentTitle != draft.title.trim() &&
        currentTitle != normalizedServerTitle;
  }

  bool _hasDeadlineEdited(TaskProvider task, PlanningDraftModel draft) {
    final baseline = _draftDeadlineOf(draft) ?? _initialDeadline;
    return !_sameInstant(task.deadline, baseline);
  }

  bool _hasLocalFormChanges(
    TaskProvider task, {
    required String scopeText,
  }) {
    final draft = task.draft;
    if (draft == null) return false;
    return _hasTitleEdited(task, draft) ||
        scopeText.trim() != draft.scope.trim() ||
        task.availability != null ||
        task.availabilityCleared ||
        _hasDeadlineEdited(task, draft);
  }

  bool _canDefaultSelectProposedReview({
    required List<JsonMap> blockers,
    required bool hasFormChanges,
    required String answer,
  }) {
    if (answer.isNotEmpty || hasFormChanges || blockers.isEmpty) {
      return false;
    }
    final hasNonFallbackReview = blockers.any((issue) {
      final code = issue['code'] as String? ?? '';
      return code == 'AI_AVAILABILITY_REVIEW_REQUIRED' ||
          code == 'AI_TIME_REVIEW_REQUIRED' ||
          code == 'AI_FIELD_REVIEW_REQUIRED';
    });
    final hasFallbackReview = blockers.any(
      (issue) => issue['code'] == 'AI_FALLBACK_REVIEW_REQUIRED',
    );
    return blockers.every(isReviewRequiredIssue) &&
        hasNonFallbackReview &&
        !hasFallbackReview;
  }

  SummaryClarificationPlan _clarificationPlanFor(
    TaskProvider task, {
    String? scopeOverride,
  }) {
    final draft = task.draft;
    final scopeText = (scopeOverride ?? _scopeController.text).trim();
    final hasTitleEdited = draft != null && _hasTitleEdited(task, draft);
    final hasScopeEdited = draft != null && scopeText != draft.scope.trim();
    final hasAvailEdited = draft != null &&
        (task.availability != null || task.availabilityCleared);
    final hasDeadlineEdited =
        draft != null && _hasDeadlineEdited(task, draft);
    return buildSummaryClarificationPlan(
      draft?.clarificationIssues ?? const <JsonMap>[],
      hasTitle: task.title.trim().isNotEmpty,
      hasTitleEdited: hasTitleEdited,
      hasScope: scopeText.isNotEmpty,
      hasScopeEdited: hasScopeEdited,
      hasAvailability: task.hasAvailability,
      hasAvailabilityEdited: hasAvailEdited,
      hasDeadline: task.deadline != null,
      hasDeadlineEdited: hasDeadlineEdited,
    );
  }

  Future<void> _continue({
    bool createCandidate = true,
    bool fromVoice = false,
  }) async {
    _invalidateVoice();
    final token = _voiceToken;
    bool voiceInterrupted() => fromVoice && !_canRespondToVoice(token);
    unawaited(_hush());
    if (_isSubmitting) return;
    _clearPendingUndo();
    final task = context.read<TaskProvider>();
    if (task.isApiBusy) return;
    final draft = task.draft;
    final answer = _clarificationController.text.trim();
    final optionalRequirement = task.canPlan ? answer : '';

    final blockers = draft?.clarificationIssues
            .where((issue) => issue['blocking'] == true)
            .toList() ??
        const <JsonMap>[];
    final onlyAvailabilityIsBlocked =
        blockers.isNotEmpty && blockers.every(isAvailabilityClarificationIssue);
    final onlyScopeIsMissing = blockers.isNotEmpty &&
        blockers.every((issue) =>
            issue['field_path'] == 'scope' ||
            issue['field_path'] == 'summary.scope' ||
            issue['code'] == 'MISSING_SCOPE') &&
        (draft?.scope.trim().isEmpty ?? false);
    final needsDeadline = blockers.any((issue) {
          final code = (issue['code'] as String? ?? '').toUpperCase();
          final path = (issue['field_path'] as String? ?? '').toLowerCase();
          return path.contains('time_constraint') ||
              code.contains('TIME') ||
              code.contains('DEADLINE');
        }) ||
        task.deadline == null;
    final needsAvailability =
        blockers.any(isAvailabilityClarificationIssue) || !task.hasAvailability;
    final useAnswerAsScope = onlyScopeIsMissing && answer.isNotEmpty;
    final scope = useAnswerAsScope ? answer : _scopeController.text.trim();
    final hasFormChanges = _hasLocalFormChanges(task, scopeText: scope);
    // Mặc định chọn sẵn "Dùng đề xuất mới" khi đang so sánh đề xuất sửa từ voice/AI
    // và không có thay đổi form khác hoặc fallback/thiếu trường (#196).
    final canApplyDefaultProposedReview = _canDefaultSelectProposedReview(
      blockers: blockers,
      hasFormChanges: hasFormChanges,
      answer: answer,
    );
    if (canApplyDefaultProposedReview && !voiceInterrupted()) {
      await _submitQuickClarification(task, 'đồng ý dùng đề xuất');
      return;
    }
    if (answer.isEmpty &&
        blockers.any(isReviewRequiredIssue) &&
        _clarificationPlanFor(task, scopeOverride: scope)
            .reviewQuestions
            .isNotEmpty) {
      setState(() {
        _clarificationError = 'Nhập ngắn gọn hoặc chọn 1 gợi ý ở trên nhé.';
      });
      if (fromVoice) await _say(_recap);
      return;
    }
    if (draft != null &&
        !task.canPlan &&
        blockers.isNotEmpty &&
        answer.isEmpty &&
        !hasFormChanges) {
      final plan = _clarificationPlanFor(task, scopeOverride: scope);
      final hasReviewBlockers = blockers.any(isReviewRequiredIssue);
      if (hasReviewBlockers || plan.otherQuestions.isNotEmpty) {
        setState(() {
          _clarificationError = hasReviewBlockers
              ? 'Nhập ngắn gọn hoặc chọn 1 gợi ý ở trên nhé.'
              : 'Nhập câu trả lời ngắn gọn ở trên nhé.';
        });
      } else {
        if (scope.isEmpty) _scopeFocusNode.requestFocus();
        _showPendingPlanSnackBarIfNeeded(task);
      }
      return;
    }
    task.setScope(scope);
    setState(() {
      _clarificationError = null;
      _isSubmitting = true;
    });
    var creatingCandidate = false;
    try {
      final keepCurrentAvailability = draft != null &&
          !task.canPlan &&
          onlyAvailabilityIsBlocked &&
          task.hasAvailability &&
          answer.isNotEmpty &&
          !hasFormChanges &&
          isKeepCurrentAvailabilityAnswer(answer);
      if (keepCurrentAvailability) {
        await task.confirmKeepCurrentAvailabilityOnBackend(
          fallbackMessage: answer,
        );
        _initialDeadline = task.deadline;
        if (mounted) _clearClarificationState(task);
      } else {
        final useAnswerAsAvailability = onlyAvailabilityIsBlocked &&
            answer.isNotEmpty &&
            task.applyExplicitAvailabilityAnswer(answer);
        final appliedLocally = !onlyAvailabilityIsBlocked &&
            !useAnswerAsScope &&
            answer.isNotEmpty &&
            task.applyClarificationAnswerLocally(
              answer,
              needDeadline: needsDeadline,
              needAvailability: needsAvailability,
            );
        if (draft != null &&
            (useAnswerAsAvailability ||
                useAnswerAsScope ||
                appliedLocally ||
                optionalRequirement.isNotEmpty ||
                hasFormChanges)) {
          await task.updateDraftOnBackend(
              extraRequirement: optionalRequirement);
          if (mounted &&
              (optionalRequirement.isNotEmpty ||
                  useAnswerAsAvailability ||
                  task.canPlan)) {
            _clearClarificationState(task);
          }
          _initialDeadline = task.deadline;
          if (!task.canPlan && answer.isNotEmpty && !useAnswerAsScope) {
            await task.submitClarification(answer);
            _initialDeadline = task.deadline;
            if (mounted) _clearClarificationState(task);
          }
          if (mounted && useAnswerAsScope && task.scope.trim() == answer) {
            _scopeFocusNode.unfocus();
            _scopeController.text = task.scope;
            _clearClarificationState(task);
          }
        } else if (draft != null && !task.canPlan && answer.isNotEmpty) {
          await task.submitClarification(answer);
          _initialDeadline = task.deadline;
          if (mounted) _clearClarificationState(task);
        } else if (draft == null || !task.canPlan) {
          await task.prepareDraftAndAnalyze();
          _initialDeadline = task.deadline;
        }
      }
      if (!mounted || voiceInterrupted()) return;
      if (!task.canPlan) {
        _showPendingPlanSnackBarIfNeeded(task);
        setState(() {});
        return;
      }
      if (!createCandidate) return;
      // Check again after PATCH/analyze. A changed read calendar can make a
      // previously accepted suggestion busy without changing the draft revision.
      await task.refreshCalendarReviews();
      if (!mounted || voiceInterrupted()) return;
      if (task.editableAvailabilitySlots.any(task.hasCalendarConflict)) {
        showMelbelSnackBar(
            context, 'Có giờ trùng lịch Google. Chọn lại để tiếp tục.');
        return;
      }
      await task.confirmDraftSummaryOnBackend();
      if (!mounted || voiceInterrupted()) return;
      creatingCandidate = true;
      await task.generateCandidateOnBackend();
      if (!mounted || voiceInterrupted()) return;
      CandidateReviewScreen.prefetchVoice(context);
      if (widget.returnToReview) {
        Navigator.pop(context, true);
        return;
      }
      await Navigator.push(
          context,
          MaterialPageRoute<void>(
            builder: (_) => const CandidateReviewScreen(),
          ));
    } on ApiException catch (error) {
      if (!mounted || voiceInterrupted()) return;
      _showDraftErrorSnackBar(
        task,
        error,
        creatingCandidate: creatingCandidate,
      );
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  /// User đã thấy lỗi đọc Google Calendar và chọn xếp theo giờ rảnh nhập tay.
  Future<void> _generateWithManualAvailability() async {
    final task = context.read<TaskProvider>();
    if (_isSubmitting || task.isApiBusy) return;
    setState(() => _isSubmitting = true);
    try {
      await task.generateCandidateOnBackend(useManualAvailability: true);
      if (!mounted) return;
      CandidateReviewScreen.prefetchVoice(context);
      await Navigator.push(
          context,
          MaterialPageRoute<void>(
            builder: (_) => const CandidateReviewScreen(),
          ));
    } catch (error) {
      if (mounted) {
        showMelbelSnackBar(context, 'Chưa tạo được phương án: $error');
      }
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  Future<void> _pickSummaryDeadline(TaskProvider task) async {
    _pauseVoiceForOverlay();
    final now = DateTime.now();
    final current = task.deadline;
    final initial = current != null && current.isAfter(now)
        ? current.toLocal()
        : roundUpToMinuteStep(now.add(const Duration(days: 1)));
    final day = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateUtils.dateOnly(now),
      lastDate: DateTime(9999, 12, 31),
      helpText: 'Chọn hạn chót',
    );
    if (day == null || !mounted) return;
    final time = await showMelbelTimePicker(
      context: context,
      helpText: 'Giờ hạn chót',
      initialTime: TimeOfDay.fromDateTime(initial),
      initialEntryMode: TimePickerEntryMode.input,
      minuteStep: 5,
    );
    if (time == null || !mounted) return;
    final deadline =
        DateTime(day.year, day.month, day.day, time.hour, time.minute);
    if (!deadline.isAfter(DateTime.now())) {
      showMelbelSnackBar(context, 'Chọn hạn chót trong tương lai.');
      return;
    }
    task.setDeadline(deadline);
  }

  Future<void> _saveDraft({bool fromVoice = false}) async {
    final task = context.read<TaskProvider>();
    if (_isSubmitting || task.isApiBusy) return;
    _clearPendingUndo();
    _saveClarificationCache(task, _clarificationController.text);
    _invalidateVoice();
    final token = _voiceToken;
    bool voiceInterrupted() => fromVoice && !_canRespondToVoice(token);
    unawaited(_hush());
    setState(() => _isSubmitting = true);
    task.setScope(_scopeController.text.trim());
    task.saveDraft();
    try {
      try {
        await task.saveDraftToBackend();
      } catch (_) {
        if (!mounted || voiceInterrupted()) return;
        showMelbelSnackBar(context, 'Chưa lưu được bản nháp. Thử lại nhé.');
      }
      if (!mounted || voiceInterrupted()) return;
      await Navigator.push(context,
          MaterialPageRoute<void>(builder: (_) => const DraftSavedScreen()));
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final task = context.watch<TaskProvider>();
    final draft = task.draft;
    _syncScopeFromBackend(
      task.scope,
      draftId: draft?.draftId,
      summaryRevision: draft?.summaryRevision,
      serverDeadline: _draftDeadlineOf(draft) ?? task.deadline,
    );
    final title = task.title.trim();
    final original = task.inputText.trim();
    final firstSentence = original.split(RegExp(r'[.!?](?:\s|$)')).first.trim();
    final displayTitle = title.isNotEmpty &&
            original.startsWith(title) &&
            firstSentence.isNotEmpty &&
            firstSentence.length < title.length
        ? firstSentence
        : title;
    final issues = draft?.clarificationIssues ?? const <JsonMap>[];
    final scopeText = _scopeFocusNode.hasFocus
        ? _scopeController.text.trim()
        : task.scope.trim();
    final hasLocalFormChanges = _hasLocalFormChanges(
      task,
      scopeText: scopeText,
    );
    final clarificationPlan = _clarificationPlanFor(task);
    final hasBlockingConflict =
        task.hasConflict || clarificationPlan.conflictQuestions.isNotEmpty;
    final missingRequiredQuestions = clarificationPlan.missingQuestions;
    final reviewQuestions = clarificationPlan.reviewQuestions;
    final hasQuestions = clarificationPlan.hasAnyBlockingQuestions;
    final locallyReadyToPlan = !task.canPlan &&
        hasLocalFormChanges &&
        title.trim().isNotEmpty &&
        scopeText.isNotEmpty &&
        task.hasAvailability &&
        task.deadline != null &&
        !hasQuestions &&
        !hasBlockingConflict;

    final usedFallback = task.draft?.clarificationIssues.any((issue) =>
            issue['code'] == 'AI_FALLBACK_NOTICE' &&
            issue['blocking'] != true) ??
        false;
    final blockers =
        issues.where((issue) => issue['blocking'] == true).toList();
    final hasAvailReview = blockers.any(
      (issue) => issue['code'] == 'AI_AVAILABILITY_REVIEW_REQUIRED',
    );
    final hasAvailIncomplete = blockers.any(
      (issue) => issue['code'] == 'AI_AVAILABILITY_INCOMPLETE',
    );
    final hasTimeReview = blockers.any(
      (issue) => issue['code'] == 'AI_TIME_REVIEW_REQUIRED',
    );
    final hasFieldReview = blockers.any(
      (issue) => issue['code'] == 'AI_FIELD_REVIEW_REQUIRED',
    );
    final hasFallbackReview = blockers.any(
      (issue) => issue['code'] == 'AI_FALLBACK_REVIEW_REQUIRED',
    );
    final hasNonFallbackReview =
        hasAvailReview || hasTimeReview || hasFieldReview;
    final hasAnyReview = hasNonFallbackReview || hasFallbackReview;
    final isDefaultProposedSelected = _canDefaultSelectProposedReview(
      blockers: blockers,
      hasFormChanges: hasLocalFormChanges,
      answer: _clarificationController.text.trim(),
    );
    final reviewFieldRoots = blockers
        .where(isReviewRequiredIssue)
        .map((issue) {
          final path = (issue['field_path'] as String? ?? '').trim();
          final field = path.startsWith('summary.') ? path.substring(8) : path;
          final root = field.split('.').first;
          return root == 'availability_ref' ? 'availability' : root;
        })
        .where((root) => root.isNotEmpty)
        .toSet();
    final canKeepCurrentAvailability =
        (hasAvailReview || hasAvailIncomplete) && task.hasAvailability;

    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final editableSlots = task.editableAvailabilitySlots;
    final pendingQuestion =
        editableSlots.isEmpty ? _pendingAvailabilityQuestion(task) : null;
    final startHint = editableSlots.isEmpty ? _suggestedStart(task) : null;
    final startQuestion = pendingQuestion ??
        (startHint == null
            ? null
            : 'Bạn muốn bắt đầu lúc ${PlanVoiceSummary.spokenMoment(startHint, _currentNow())}. Bạn rảnh đến mấy giờ?');
    final conflictIndex = editableSlots.indexWhere(task.hasCalendarConflict);
    final canUseQuickDefaults = !task.canPlan &&
        (scopeText.isEmpty || task.deadline == null || !task.hasAvailability);
    final isFeasibilityAdjustment = widget.returnToReview ||
        task.needsFeasibilityRecheck ||
        (task.candidate != null && !task.candidate!.isFeasible);
    final hasAdjustmentChanges = hasLocalFormChanges ||
        task.needsFeasibilityRecheck ||
        (draft != null &&
            _initialSummaryRevision != null &&
            draft.summaryRevision != _initialSummaryRevision);
    _recapIfFresh(
      task,
      PlanVoiceSummary.draftRecap(
        title: displayTitle,
        scope: scopeText,
        deadline: task.deadline,
        slots: [
          for (final slot in editableSlots) (start: slot.start, end: slot.end),
        ],
        hasAvailability: task.hasAvailability,
        availabilityQuestion: startQuestion,
        reviewQuestions: clarificationPlan.spokenQuestions,
        now: _currentNow(),
        isFeasibilityAdjustment: isFeasibilityAdjustment,
        hasPendingChanges: hasAdjustmentChanges,
      ),
    );

    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: const MelbelAppBar(
          title: 'Tóm tắt công việc',
          showBack: true,
          showAccountAction: false,
          showTitleRays: false,
        ),
        body: SafeArea(
          top: false,
          child: ListView(
            padding: MelbelLayout.pageInsets(context,
                top: MelbelMetrics.pageTop, bottom: 18),
            children: [
              const PlanningStageHeader(
                step: 2,
                label: 'Kiểm tra thông tin',
                showMascot: true,
              ),
              if (usedFallback) ...[
                const SizedBox(height: 10),
                MelbelCard(
                  tone: MelbelCardTone.amber,
                  elevated: false,
                  flatSpecShadow: false,
                  borderRadius: 18,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  child: Row(
                    children: [
                      MelbelPackIcon(
                        'info',
                        size: 20,
                        color: palette.onAmberSoft,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Chỉnh tay',
                          style: textTheme.bodySmall?.copyWith(
                            color: palette.onAmberSoft,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),

              // Unified iOS grouped form container (Title, Scope, Availability, Deadline)
              MelbelCard(
                color: MelbelCalmSurface.warmCard(isDark),
                elevated: false,
                flatSpecShadow: false,
                borderRadius: MelbelMetrics.cardRadius,
                padding: EdgeInsets.zero,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // 1. Task Title with inline edit toggle
                    Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Material(
                            type: MaterialType.transparency,
                            borderRadius: BorderRadius.circular(12),
                            clipBehavior: Clip.antiAlias,
                            child: InkWell(
                              borderRadius: BorderRadius.circular(12),
                              onTap: _isSubmitting || task.isApiBusy
                                  ? null
                                  : () => setState(
                                      () => _editingTitle = !_editingTitle),
                              child: Padding(
                                padding:
                                    const EdgeInsets.symmetric(vertical: 2),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.center,
                                  children: [
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              MelbelPackIcon(
                                                'document',
                                                size: 18,
                                                color: palette.accentInk,
                                              ),
                                              const SizedBox(width: 6),
                                              Flexible(
                                                child: Text(
                                                  'Tên công việc',
                                                  style: textTheme.labelMedium
                                                      ?.copyWith(
                                                    color: palette
                                                        .onSurfaceVariant,
                                                    fontWeight: FontWeight.w800,
                                                    letterSpacing: 0.4,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                          const SizedBox(height: 6),
                                          Text(
                                            displayTitle.isEmpty
                                                ? 'Chưa có tên'
                                                : displayTitle,
                                            style:
                                                textTheme.titleMedium?.copyWith(
                                              color: palette.onSurface,
                                              fontWeight: FontWeight.w800,
                                              height: 1.3,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                    IconButton(
                                      tooltip: 'Sửa tên công việc',
                                      constraints: const BoxConstraints(
                                        minWidth: 48,
                                        minHeight: 48,
                                      ),
                                      padding: EdgeInsets.zero,
                                      onPressed: _isSubmitting || task.isApiBusy
                                          ? null
                                          : () => setState(() =>
                                              _editingTitle = !_editingTitle),
                                      icon: MelbelPackIcon(
                                        _editingTitle ? 'check' : 'edit',
                                        size: 18,
                                        color: palette.accentInk,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                          if (_editingTitle) ...[
                            const SizedBox(height: 10),
                            TextFormField(
                              key: ValueKey(
                                'summary_title_rev_${task.draft?.summaryRevision ?? 0}',
                              ),
                              initialValue: title,
                              decoration: const InputDecoration(
                                hintText: 'Nhập tên công việc',
                              ),
                              onChanged: task.setSummaryTitle,
                            ),
                          ],
                          if (clarificationPlan
                                  .missingHintsByField['description']
                              case final List<String> hints
                              when hints.isNotEmpty)
                            _SummaryFieldHintList(
                              key: const ValueKey(
                                  'summary-field-hint-description'),
                              hints: hints,
                            ),
                        ],
                      ),
                    ),
                    const MelbelFlatDivider(indent: 14, endIndent: 14),

                    // 2. Scope / Desired Outcome
                    Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              const MelbelArtwork(
                                asset: MelbelAssets.summaryTargetChecklist,
                                width: 42,
                                height: 38,
                                interactive: false,
                                semanticLabel: 'Phạm vi công việc',
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  'Phạm vi',
                                  style: textTheme.titleMedium?.copyWith(
                                    fontWeight: FontWeight.w800,
                                    color: palette.onSurface,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          GestureDetector(
                            onTap: () => _scopeFocusNode.requestFocus(),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 10,
                              ),
                              decoration: BoxDecoration(
                                color: isDark
                                    ? MelbelFinchColors.wall(true)
                                        .withValues(alpha: 0.72)
                                    : palette.mutedSurface
                                        .withValues(alpha: 0.65),
                                borderRadius: BorderRadius.circular(12),
                                border: highContrast
                                    ? Border.all(
                                        color: palette.controlOutline,
                                        width: 1.5,
                                      )
                                    : null,
                              ),
                              child: TextField(
                                controller: _scopeController,
                                focusNode: _scopeFocusNode,
                                minLines: 1,
                                maxLines: null,
                                keyboardType: TextInputType.multiline,
                                style: textTheme.bodyMedium?.copyWith(
                                  color: palette.onSurface,
                                ),
                                decoration: InputDecoration(
                                  hintText: 'VD: 5 trang Word',
                                  hintStyle: textTheme.bodySmall?.copyWith(
                                    color: palette.onSurfaceVariant,
                                  ),
                                  border: InputBorder.none,
                                  enabledBorder: InputBorder.none,
                                  focusedBorder: InputBorder.none,
                                  filled: false,
                                  isDense: true,
                                  contentPadding: EdgeInsets.zero,
                                ),
                                onChanged: (value) {
                                  task.setScope(value);
                                  setState(() {});
                                },
                              ),
                            ),
                          ),
                          if (clarificationPlan.missingHintsByField['scope']
                              case final List<String> hints
                              when hints.isNotEmpty)
                            _SummaryFieldHintList(
                              key: const ValueKey('summary-field-hint-scope'),
                              hints: hints,
                            ),
                        ],
                      ),
                    ),
                    const MelbelFlatDivider(indent: 14, endIndent: 14),

                    // 3. Availability
                    Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Material(
                            type: MaterialType.transparency,
                            borderRadius: BorderRadius.circular(14),
                            clipBehavior: Clip.antiAlias,
                            child: InkWell(
                              borderRadius: BorderRadius.circular(14),
                              onTap: _isSubmitting || task.isApiBusy
                                  ? null
                                  : () => _pickAvailability(task),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.center,
                                children: [
                                  const MelbelArtwork(
                                    asset: MelbelAssets.sharedCalendar,
                                    width: 44,
                                    height: 38,
                                    interactive: false,
                                    semanticLabel: 'Lịch giờ rảnh',
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Wrap(
                                          spacing: 8,
                                          runSpacing: 4,
                                          crossAxisAlignment:
                                              WrapCrossAlignment.center,
                                          children: [
                                            Text(
                                              'Giờ rảnh',
                                              style: textTheme.titleMedium
                                                  ?.copyWith(
                                                fontWeight: FontWeight.w800,
                                                color: palette.onSurface,
                                              ),
                                            ),
                                            if (editableSlots.isNotEmpty)
                                              MelbelStatusPill(
                                                label:
                                                    '${editableSlots.length} khung giờ',
                                                tone: MelbelCardTone.sage,
                                              ),
                                          ],
                                        ),
                                        if (editableSlots.isEmpty) ...[
                                          const SizedBox(height: 2),
                                          Text(
                                            startQuestion ?? task.availabilitySummary,
                                            style:
                                                textTheme.bodySmall?.copyWith(
                                              color: palette.onSurfaceVariant,
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          if (editableSlots.isNotEmpty) ...[
                            const SizedBox(height: 6),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: [
                                for (var i = 0; i < editableSlots.length; i++)
                                  InputChip(
                                    key: ValueKey('availability-slot-chip-$i'),
                                    avatar: task.hasCalendarConflict(
                                            editableSlots[i])
                                        ? const Icon(Icons.event_busy_rounded,
                                            size: 18)
                                        : editableSlots[i].selection != null
                                            ? const Icon(
                                                Icons.calendar_month_outlined,
                                                size: 18)
                                            : null,
                                    tooltip: task.calendarWarningFor(
                                            editableSlots[i]) ??
                                        'Chạm để sửa khung giờ',
                                    label: Text(task.hasCalendarConflict(
                                            editableSlots[i])
                                        ? 'Trùng lịch · ${editableSlots[i].label}'
                                        : editableSlots[i].label),
                                    onPressed: _isSubmitting || task.isApiBusy
                                        ? null
                                        : () => _editAvailability(
                                              task,
                                              i,
                                              editableSlots[i],
                                            ),
                                    onDeleted: _isSubmitting || task.isApiBusy
                                        ? null
                                        : () {
                                            final removed = editableSlots[i];
                                            task.removeAvailabilitySlotAt(i);
                                            if (!MelbelSnackBarGuard
                                                .hasActiveUndo) {
                                              _pendingRemovedSlots.clear();
                                            }
                                            _pendingRemovedSlots.add(removed);
                                            final snapshot =
                                                List<AvailabilitySlot>.from(
                                              _pendingRemovedSlots,
                                            );
                                            final count = snapshot.length;
                                            showMelbelUndoSnackBar(
                                              context,
                                              owner: this,
                                              message: count == 1
                                                  ? 'Đã xóa khung ${removed.label}'
                                                  : 'Đã xóa $count khung giờ',
                                              onUndo: () {
                                                for (final slot in snapshot) {
                                                  task.addAvailabilitySlot(
                                                    slot,
                                                  );
                                                }
                                                _pendingRemovedSlots.clear();
                                              },
                                            );
                                          },
                                  ),
                              ],
                            ),
                            for (var i = 0; i < editableSlots.length; i++)
                              if (task.calendarWarningFor(editableSlots[i])
                                  case final warning?)
                                TextButton.icon(
                                  key: ValueKey('calendar-review-$i'),
                                  icon: const Icon(Icons.event_busy_outlined),
                                  label: Text(warning),
                                  onPressed: _isSubmitting || task.isApiBusy
                                      ? null
                                      : () => _editAvailability(
                                            task,
                                            i,
                                            editableSlots[i],
                                          ),
                                ),
                            const SizedBox(height: 6),
                            Row(
                              children: [
                                Icon(
                                  Icons.edit_outlined,
                                  size: 13,
                                  color: palette.onSurfaceVariant,
                                ),
                                const SizedBox(width: 4),
                                Expanded(
                                  child: Text(
                                    'Chạm vào khung giờ để sửa',
                                    style: textTheme.labelSmall?.copyWith(
                                      color: palette.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            for (var i = 0; i < editableSlots.length; i++)
                              if (findOverlappingScheduledSessions(
                                editableSlots[i].start,
                                editableSlots[i].end,
                                _scheduledSessions,
                              )
                                  case final conflicts
                                  when conflicts.isNotEmpty) ...[
                                const SizedBox(height: 6),
                                Row(
                                  key: ValueKey('availability-conflict-$i'),
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Padding(
                                      padding: const EdgeInsets.only(top: 2),
                                      child: Icon(
                                        Icons.info_outline_rounded,
                                        size: 15,
                                        color: palette.amberInk,
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Expanded(
                                      child: Text(
                                        formatScheduledConflictNotice(
                                          conflicts,
                                        ),
                                        style: textTheme.bodySmall?.copyWith(
                                          color: palette.amberInk,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                          ],
                          if (clarificationPlan
                                  .missingHintsByField['availability']
                              case final List<String> hints
                              when hints.isNotEmpty && startQuestion == null)
                            _SummaryFieldHintList(
                              key: const ValueKey(
                                  'summary-field-hint-availability'),
                              hints: hints,
                            ),
                          const SizedBox(height: 8),
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              backgroundColor: MelbelCalmSurface.lilacBand(
                                isDark,
                              ),
                              foregroundColor: palette.accentInk,
                              elevation: 0,
                              minimumSize: const Size(double.infinity, 44),
                              shape: const StadiumBorder(),
                              side: highContrast
                                  ? BorderSide(
                                      color: palette.controlOutline,
                                      width: 1.5,
                                    )
                                  : BorderSide.none,
                            ),
                            onPressed: _isSubmitting || task.isApiBusy
                                ? null
                                : () => _pickAvailability(task),
                            icon: MelbelPackIcon(
                              'plus',
                              size: 16,
                              color: palette.accentInk,
                            ),
                            label: const Text('Thêm khung giờ'),
                          ),
                          Builder(
                            builder: (context) {
                              final now = _currentNow();
                              final resolvedSuggestions =
                                  <ResolvedCalendarSuggestion>[];
                              for (final sug in _calendarSuggestions) {
                                final resolved = resolveValidCalendarSuggestion(
                                  sug,
                                  now: now,
                                  deadline: task.deadline,
                                );
                                if (resolved == null) {
                                  continue;
                                }
                                final alreadyAdded = editableSlots.any(
                                  (s) =>
                                      !s.start.isAfter(resolved.start) &&
                                      !s.end.isBefore(resolved.end),
                                );
                                if (!alreadyAdded) {
                                  resolvedSuggestions.add(resolved);
                                }
                              }
                              final hasExpiredSuggestions =
                                  _calendarSuggestions.any((sug) =>
                                      !sug.end.toUtc().isAfter(now.toUtc()));
                              if (_calendarNeedsReconnect &&
                                  resolvedSuggestions.isEmpty) {
                                return Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    const SizedBox(height: 10),
                                    MelbelCard(
                                      key: const ValueKey(
                                        'summary-calendar-reconnect-card',
                                      ),
                                      tone: MelbelCardTone.amber,
                                      elevated: false,
                                      borderRadius: 14,
                                      padding: const EdgeInsets.all(12),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            _calendarSuggestionMessage ??
                                                'Google Calendar cần kết nối lại để đọc gợi ý khung rảnh.',
                                            style: textTheme.bodySmall?.copyWith(
                                              color: palette.onSurface,
                                            ),
                                          ),
                                          const SizedBox(height: 6),
                                          FilledButton.tonalIcon(
                                            key: const ValueKey(
                                              'summary-calendar-reconnect',
                                            ),
                                            onPressed: () async {
                                              await Navigator.of(context).push(
                                                MaterialPageRoute<void>(
                                                  builder: (_) =>
                                                      const CalendarConnectScreen(),
                                                ),
                                              );
                                              if (mounted) {
                                                unawaited(
                                                  _loadCalendarSuggestions(),
                                                );
                                              }
                                            },
                                            icon: const Icon(
                                              Icons.link_rounded,
                                              size: 16,
                                            ),
                                            label: const Text('Kết nối lại'),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                );
                              }
                              if (resolvedSuggestions.isNotEmpty) {
                                return Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    const SizedBox(height: 10),
                                    Container(
                                      key: const ValueKey(
                                        'calendar-suggestions-box',
                                      ),
                                      padding: const EdgeInsets.all(12),
                                      decoration: BoxDecoration(
                                        color:
                                            MelbelCalmSurface.goldWash(isDark),
                                        borderRadius: BorderRadius.circular(14),
                                        border: Border.all(
                                          color: highContrast
                                              ? palette.controlOutline
                                              : palette.amber.withValues(
                                                  alpha: isDark ? 0.45 : 0.6,
                                                ),
                                          width: highContrast ? 1.5 : 1.2,
                                        ),
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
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
                                                  style: textTheme.labelLarge
                                                      ?.copyWith(
                                                    fontWeight: FontWeight.w800,
                                                    color: palette.onSurface,
                                                  ),
                                                ),
                                              ),
                                              IconButton(
                                                key: const ValueKey(
                                                  'calendar-suggestions-refresh',
                                                ),
                                                tooltip: 'Tải lại gợi ý mới',
                                                visualDensity:
                                                    VisualDensity.compact,
                                                constraints:
                                                    const BoxConstraints(
                                                  minWidth: 36,
                                                  minHeight: 36,
                                                ),
                                                padding: EdgeInsets.zero,
                                                onPressed: _isSubmitting ||
                                                        task.isApiBusy ||
                                                        _loadingCalendarSuggestions
                                                    ? null
                                                    : () =>
                                                        _loadCalendarSuggestions(
                                                          userInitiated: true,
                                                        ),
                                                icon: Icon(
                                                  Icons.refresh_rounded,
                                                  size: 18,
                                                  color: palette.amberInk,
                                                ),
                                              ),
                                              const SizedBox(width: 4),
                                              const MelbelStatusPill(
                                                label: 'Gợi ý',
                                                tone: MelbelCardTone.amber,
                                              ),
                                            ],
                                          ),
                                          const SizedBox(height: 4),
                                          Text(
                                            'Chưa áp dụng — chạm để thêm vào giờ rảnh của bạn',
                                            style:
                                                textTheme.bodySmall?.copyWith(
                                              color: palette.onSurfaceVariant,
                                            ),
                                          ),
                                          const SizedBox(height: 8),
                                          Wrap(
                                            spacing: 6,
                                            runSpacing: 6,
                                            children: [
                                              for (var i = 0;
                                                  i <
                                                      resolvedSuggestions
                                                          .length;
                                                  i++)
                                                ActionChip(
                                                  key: ValueKey(
                                                    'calendar-suggestion-chip-$i',
                                                  ),
                                                  avatar: Icon(
                                                    Icons.add_rounded,
                                                    size: 16,
                                                    color: palette.amberInk,
                                                  ),
                                                  label: Text(
                                                    AvailabilitySlot(
                                                      start:
                                                          resolvedSuggestions[i]
                                                              .start,
                                                      end:
                                                          resolvedSuggestions[i]
                                                              .end,
                                                    ).label,
                                                  ),
                                                  onPressed: _isSubmitting ||
                                                          task.isApiBusy
                                                      ? null
                                                      : () {
                                                          final picked =
                                                              resolvedSuggestions[
                                                                  i];
                                                          final fresh =
                                                              resolveValidCalendarSuggestion(
                                                            picked.original,
                                                            now: _currentNow(),
                                                            deadline:
                                                                task.deadline,
                                                          );
                                                          if (fresh == null) {
                                                            setState(() {});
                                                            showMelbelSnackBar(
                                                              context,
                                                              'Khung giờ gợi ý này đã hết hạn. Hãy tải lại gợi ý mới.',
                                                            );
                                                            if (widget.calendarApi !=
                                                                    null ||
                                                                ApiSession
                                                                        .current !=
                                                                    null) {
                                                              unawaited(
                                                                _loadCalendarSuggestions(),
                                                              );
                                                            }
                                                            return;
                                                          }
                                                          task.addAvailabilitySlot(
                                                              fresh.toSlot());
                                                          showMelbelSnackBar(
                                                            context,
                                                            fresh.wasClipped
                                                                ? 'Đã thêm phần thời gian còn lại.'
                                                                : 'Đã thêm khung giờ gợi ý vào giờ rảnh.',
                                                          );
                                                        },
                                                ),
                                            ],
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                );
                              }
                              if (hasExpiredSuggestions) {
                                return Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    const SizedBox(height: 10),
                                    Container(
                                      key: const ValueKey(
                                        'calendar-suggestions-expired-box',
                                      ),
                                      padding: const EdgeInsets.all(12),
                                      decoration: BoxDecoration(
                                        color:
                                            MelbelCalmSurface.goldWash(isDark),
                                        borderRadius: BorderRadius.circular(14),
                                        border: Border.all(
                                          color: highContrast
                                              ? palette.controlOutline
                                              : palette.amber.withValues(
                                                  alpha: isDark ? 0.45 : 0.6,
                                                ),
                                          width: highContrast ? 1.5 : 1.2,
                                        ),
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            'Các gợi ý Google Calendar trước đó đã hết hạn.',
                                            style:
                                                textTheme.bodySmall?.copyWith(
                                              color: palette.onSurfaceVariant,
                                            ),
                                          ),
                                          const SizedBox(height: 4),
                                          TextButton.icon(
                                            key: const ValueKey(
                                              'calendar-suggestions-refresh',
                                            ),
                                            onPressed: _isSubmitting ||
                                                    task.isApiBusy ||
                                                    _loadingCalendarSuggestions
                                                ? null
                                                : () =>
                                                    _loadCalendarSuggestions(
                                                      userInitiated: true,
                                                    ),
                                            icon: const Icon(
                                              Icons.refresh_rounded,
                                              size: 18,
                                            ),
                                            label:
                                                const Text('Tải lại gợi ý mới'),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                );
                              }
                              return const SizedBox.shrink();
                            },
                          ),
                          if (task.hasAvailability ||
                              canUseQuickDefaults ||
                              (canKeepCurrentAvailability && !hasAnyReview))
                            Wrap(
                              spacing: 6,
                              runSpacing: 4,
                              alignment: WrapAlignment.center,
                              children: [
                                if (canKeepCurrentAvailability && !hasAnyReview)
                                  TextButton.icon(
                                    onPressed: _isSubmitting || task.isApiBusy
                                        ? null
                                        : () => _confirmKeepCurrent(
                                              task,
                                              availabilityOnly: true,
                                            ),
                                    icon: const Icon(Icons.check_rounded,
                                        size: 18),
                                    label: const Text('Giữ giờ rảnh hiện tại'),
                                  ),
                                if (task.hasAvailability)
                                  TextButton.icon(
                                    onPressed: _isSubmitting || task.isApiBusy
                                        ? null
                                        : () {
                                            final previous =
                                                task.clearAvailability();
                                            if (previous == null &&
                                                !task.availabilityCleared) {
                                              return;
                                            }
                                            showMelbelUndoSnackBar(
                                              context,
                                              owner: this,
                                              message:
                                                  'Đã xóa giờ rảnh khỏi bản nháp.',
                                              onUndo: () =>
                                                  task.undoClearAvailability(
                                                previous,
                                              ),
                                            );
                                          },
                                    icon: const Icon(Icons.delete_outline,
                                        size: 18),
                                    label: const Text('Xóa tất cả giờ rảnh'),
                                  ),
                                if (canUseQuickDefaults)
                                  TextButton.icon(
                                    style: TextButton.styleFrom(
                                      minimumSize: const Size(48, 40),
                                    ),
                                    icon: Icon(
                                      Icons.schedule_rounded,
                                      size: 17,
                                      color: palette.amberInk,
                                    ),
                                    label: Text(
                                      'Mặc định',
                                      style: textTheme.labelLarge?.copyWith(
                                        color: palette.amberInk,
                                      ),
                                    ),
                                    onPressed: _isSubmitting || task.isApiBusy
                                        ? null
                                        : () => _skipWithDefaults(task),
                                  ),
                              ],
                            ),
                        ],
                      ),
                    ),
                    const MelbelFlatDivider(indent: 14, endIndent: 14),

                    // 4. Deadline with alarm clock artwork & picker button
                    Material(
                      type: MaterialType.transparency,
                      borderRadius: const BorderRadius.vertical(
                        bottom: Radius.circular(MelbelMetrics.cardRadius),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        borderRadius: const BorderRadius.vertical(
                          bottom: Radius.circular(MelbelMetrics.cardRadius),
                        ),
                        onTap: _isSubmitting || task.isApiBusy
                            ? null
                            : () => _pickSummaryDeadline(task),
                        child: Padding(
                          padding: const EdgeInsets.all(14),
                          child: LayoutBuilder(builder: (context, constraints) {
                            final compact = constraints.maxWidth < 280;
                            final pickDateBtn = OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                minimumSize: const Size(48, 42),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 8,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(14),
                                ),
                                backgroundColor: MelbelCalmSurface.lilacBand(
                                  isDark,
                                ),
                                side: highContrast
                                    ? BorderSide(
                                        color: palette.controlOutline,
                                        width: 1.5,
                                      )
                                    : BorderSide.none,
                              ),
                              onPressed: _isSubmitting || task.isApiBusy
                                  ? null
                                  : () => _pickSummaryDeadline(task),
                              icon: MelbelPackIcon(
                                'calendar',
                                size: 16,
                                color: palette.accentInk,
                              ),
                              label: const Text('Chọn ngày'),
                            );
                            final infoRow = Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                const MelbelArtwork(
                                  asset: MelbelAssets.sharedAlarmClock,
                                  width: 38,
                                  height: 44,
                                  interactive: false,
                                  semanticLabel: 'Đồng hồ hạn chót',
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        'Hạn chót',
                                        style: textTheme.titleMedium?.copyWith(
                                          fontWeight: FontWeight.w800,
                                          color: palette.onSurface,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        task.formatDeadline(task.deadline),
                                        style: task.deadline == null
                                            ? textTheme.bodySmall?.copyWith(
                                                color: palette.amberInk,
                                                fontWeight: FontWeight.w600,
                                              )
                                            : textTheme.bodySmall?.copyWith(
                                                color: palette.onSurface,
                                                fontWeight: FontWeight.w600,
                                              ),
                                      ),
                                    ],
                                  ),
                                ),
                                if (!compact) ...[
                                  const SizedBox(width: 8),
                                  pickDateBtn,
                                ],
                              ],
                            );
                            final deadlineHints = clarificationPlan
                                    .missingHintsByField['time_constraint'] ??
                                const <String>[];
                            if (!compact && deadlineHints.isEmpty) {
                              return infoRow;
                            }
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                infoRow,
                                if (compact) ...[
                                  const SizedBox(height: 10),
                                  pickDateBtn,
                                ],
                                if (deadlineHints.isNotEmpty)
                                  _SummaryFieldHintList(
                                    key: const ValueKey(
                                        'summary-field-hint-time_constraint'),
                                    hints: deadlineHints,
                                  ),
                              ],
                            );
                          }),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              if (hasBlockingConflict) ...[
                if (clarificationPlan.conflictQuestions.isNotEmpty) ...[
                  MelbelCard(
                    key: const ValueKey('summary-conflict-card'),
                    tone: MelbelCardTone.amber,
                    elevated: false,
                    flatSpecShadow: false,
                    borderRadius: MelbelMetrics.cardRadius,
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (var i = 0;
                            i < clarificationPlan.conflictQuestions.length;
                            i++)
                          Padding(
                            padding: EdgeInsets.only(
                              bottom: i ==
                                      clarificationPlan
                                              .conflictQuestions.length -
                                          1
                                  ? 0
                                  : 6,
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Padding(
                                  padding: const EdgeInsets.only(top: 2),
                                  child: Icon(
                                    Icons.schedule_rounded,
                                    size: 16,
                                    color: palette.onAmberSoft,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    clarificationPlan.conflictQuestions[i],
                                    style: textTheme.bodySmall?.copyWith(
                                      color: palette.onAmberSoft,
                                      fontWeight: FontWeight.w600,
                                      height: 1.38,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                ],
                SecondaryCta(
                  label: 'Điều chỉnh thời gian',
                  icon: Icons.schedule_rounded,
                  onPressed: _isSubmitting || task.isApiBusy
                      ? null
                      : () async {
                          _pauseVoiceForOverlay();
                          final editAvailability = await Navigator.push<bool>(
                            context,
                            MaterialPageRoute<bool>(
                              builder: (_) => const TimeConflictScreen(),
                            ),
                          );
                          if (mounted && editAvailability == true) {
                            await _pickAvailability(task);
                          }
                        },
                ),
                const SizedBox(height: 10),
              ],
              if (task.draft != null &&
                  !task.canPlan &&
                  (reviewQuestions.isNotEmpty ||
                      clarificationPlan.otherQuestions.isNotEmpty)) ...[
                MelbelCard(
                  color: MelbelCalmSurface.warmCard(isDark),
                  elevated: false,
                  flatSpecShadow: false,
                  borderRadius: MelbelMetrics.cardRadius,
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      MelbelStatusPill(
                        label: reviewQuestions.isNotEmpty
                            ? 'Cần xác nhận'
                            : 'Cần làm rõ',
                        icon: Icons.help_outline_rounded,
                        tone: MelbelCardTone.amber,
                      ),
                      const SizedBox(height: 8),
                      for (final question in [
                        ...reviewQuestions,
                        ...clarificationPlan.otherQuestions,
                      ])
                        Padding(
                          padding: const EdgeInsets.only(bottom: 7),
                          child: Text(
                            question,
                            style: textTheme.bodyMedium?.copyWith(
                              color: palette.onSurface,
                              height: 1.42,
                            ),
                          ),
                        ),
                      if (canKeepCurrentAvailability || hasAnyReview) ...[
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            if (hasNonFallbackReview)
                              Semantics(
                                selected: isDefaultProposedSelected,
                                child: isDefaultProposedSelected
                                    ? FilledButton.tonalIcon(
                                        key: const ValueKey(
                                          'review-use-proposed-button',
                                        ),
                                        style: FilledButton.styleFrom(
                                          backgroundColor: palette.sageSoft,
                                          foregroundColor: palette.onSageSoft,
                                          shape: const StadiumBorder(),
                                          minimumSize: const Size(48, 44),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 14,
                                            vertical: 10,
                                          ),
                                        ),
                                        onPressed: _isSubmitting || task.isApiBusy
                                            ? null
                                            : () => _submitQuickClarification(
                                                  task,
                                                  'đồng ý dùng đề xuất',
                                                ),
                                        icon: const Icon(
                                          Icons.check_rounded,
                                          size: 18,
                                        ),
                                        label: const Text('Dùng đề xuất mới'),
                                      )
                                    : OutlinedButton.icon(
                                        key: const ValueKey(
                                          'review-use-proposed-button',
                                        ),
                                        style: OutlinedButton.styleFrom(
                                          shape: const StadiumBorder(),
                                          minimumSize: const Size(48, 44),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 14,
                                            vertical: 10,
                                          ),
                                        ),
                                        onPressed: _isSubmitting || task.isApiBusy
                                            ? null
                                            : () => _submitQuickClarification(
                                                  task,
                                                  'đồng ý dùng đề xuất',
                                                ),
                                        icon: const Icon(
                                          Icons.auto_awesome_outlined,
                                          size: 18,
                                        ),
                                        label: const Text('Dùng đề xuất mới'),
                                      ),
                              ),
                            if (canKeepCurrentAvailability &&
                                !hasTimeReview &&
                                !hasFieldReview &&
                                !hasFallbackReview)
                              Semantics(
                                selected: false,
                                child: OutlinedButton.icon(
                                  key: const ValueKey(
                                    'review-keep-current-button',
                                  ),
                                  style: OutlinedButton.styleFrom(
                                    shape: const StadiumBorder(),
                                    minimumSize: const Size(48, 44),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 14,
                                      vertical: 10,
                                    ),
                                  ),
                                  onPressed: _isSubmitting || task.isApiBusy
                                      ? null
                                      : () => _confirmKeepCurrent(
                                            task,
                                            availabilityOnly: true,
                                          ),
                                  icon: const Icon(
                                    Icons.history_rounded,
                                    size: 18,
                                  ),
                                  label: const Text('Giữ giờ rảnh hiện tại'),
                                ),
                              )
                            else if (hasAnyReview)
                              Semantics(
                                selected: false,
                                child: OutlinedButton.icon(
                                  key: const ValueKey(
                                    'review-keep-current-button',
                                  ),
                                  style: OutlinedButton.styleFrom(
                                    shape: const StadiumBorder(),
                                    minimumSize: const Size(48, 44),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 14,
                                      vertical: 10,
                                    ),
                                  ),
                                  onPressed: _isSubmitting || task.isApiBusy
                                      ? null
                                      : () => _confirmKeepCurrent(
                                            task,
                                            availabilityOnly: false,
                                            keepAll: reviewFieldRoots.length > 1,
                                          ),
                                  icon: const Icon(
                                    Icons.history_rounded,
                                    size: 18,
                                  ),
                                  label: const Text('Giữ hiện tại'),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 10),
                      ],
                      TextField(
                        controller: _clarificationController,
                        minLines: 1,
                        maxLines: 3,
                        style: textTheme.bodyMedium?.copyWith(
                          color: palette.onSurface,
                        ),
                        decoration: InputDecoration(
                          filled: true,
                          fillColor: isDark
                              ? palette.background
                              : palette.mutedSurface,
                          labelText: reviewQuestions.isNotEmpty
                              ? 'Hoặc nhập giờ/giá trị mới'
                              : 'Trả lời ngắn gọn tại đây',
                          labelStyle: textTheme.bodyMedium?.copyWith(
                            color: palette.onSurfaceVariant,
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(
                              MelbelMetrics.inputRadius,
                            ),
                            borderSide: highContrast
                                ? BorderSide(
                                    color: palette.controlOutline,
                                    width: 1.5,
                                  )
                                : BorderSide.none,
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(
                              MelbelMetrics.inputRadius,
                            ),
                            borderSide: BorderSide(
                              color: palette.sage,
                              width: 1.8,
                            ),
                          ),
                          errorText: _clarificationError,
                          errorMaxLines: 2,
                        ),
                        onChanged: (value) {
                          _saveClarificationCache(task, value);
                          final hasText = value.trim().isNotEmpty;
                          if (_clarificationError != null ||
                              _hasTypedClarification != hasText) {
                            setState(() {
                              _hasTypedClarification = hasText;
                              _clarificationError = null;
                            });
                          }
                        },
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),
              if (task.canPlan) ...[
                Theme(
                  data: Theme.of(context).copyWith(
                    dividerColor: Colors.transparent,
                  ),
                  child: ExpansionTile(
                    tilePadding: EdgeInsets.zero,
                    title: const Text('Yêu cầu thêm (không bắt buộc)'),
                    children: [
                      TextField(
                        controller: _clarificationController,
                        minLines: 1,
                        maxLines: 3,
                        onChanged: (value) =>
                            _saveClarificationCache(task, value),
                        decoration:
                            const InputDecoration(labelText: 'Yêu cầu của bạn'),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
              ],

              // Actions
              if (_isSubmitting || task.isApiBusy)
                const Padding(
                  padding: EdgeInsets.only(bottom: 8),
                  child: LinearProgressIndicator(semanticsLabel: 'Đang xử lý'),
                ),
              LayoutBuilder(builder: (context, constraints) {
                final saveDraftBtn = OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    backgroundColor: MelbelCalmSurface.lilacBand(isDark),
                    foregroundColor: palette.onSurface,
                    minimumSize: const Size(48, 50),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(
                        MelbelMetrics.buttonRadius,
                      ),
                    ),
                    side: highContrast
                        ? BorderSide(
                            color: palette.controlOutline,
                            width: 1.5,
                          )
                        : BorderSide.none,
                  ),
                  onPressed:
                      _isSubmitting || task.isApiBusy ? null : _saveDraft,
                  icon: const Icon(Icons.drafts_outlined, size: 18),
                  label: const Text('Lưu nháp'),
                );
                final hasNonReviewClarification =
                    missingRequiredQuestions.isNotEmpty ||
                        clarificationPlan.conflictQuestions.isNotEmpty ||
                        clarificationPlan.otherQuestions.isNotEmpty;
                final canSubmitCreate = task.canPlan ||
                    locallyReadyToPlan ||
                    (reviewQuestions.isEmpty && hasNonReviewClarification);
                final primaryAction = _isSubmitting || task.isApiBusy
                    ? null
                    : ({bool fromVoice = false}) => conflictIndex >= 0
                        ? _editAvailability(
                            task, conflictIndex, editableSlots[conflictIndex])
                        : _continue(
                            createCandidate: canSubmitCreate,
                            fromVoice: fromVoice,
                          );
                _primaryAction = primaryAction;
                final primaryBtn = PrimaryCta(
                  height: 50,
                  label: conflictIndex >= 0
                      ? 'Sửa giờ trùng lịch'
                      : canSubmitCreate
                          ? (_isSubmitting ? 'Đang xử lý…' : 'Tạo phương án')
                          : reviewQuestions.isNotEmpty
                              ? 'Gửi xác nhận'
                              : 'Thử lại',
                  icon: conflictIndex >= 0
                      ? Icons.edit_calendar_outlined
                      : canSubmitCreate
                          ? Icons.arrow_forward
                          : null,
                  onPressed:
                      primaryAction == null ? null : () => primaryAction(),
                );
                final voiceBtn = SecondaryCta(
                  key: const ValueKey('summary-voice-command'),
                  height: 50,
                  label: _listening
                      ? (_listenerInstance?.isProcessing == true
                          ? 'Đang xử lý…'
                          : _startingMicNative ? 'Đang mở mic…' : 'Đang nghe…')
                      : _voiceBusy
                          ? 'Đang sửa…'
                          : 'Chỉnh sửa',
                  icon: _listening
                      ? Icons.graphic_eq_rounded
                      : Icons.mic_none_rounded,
                  onPressed: _voiceBusy ||
                          (_listenerInstance?.isProcessing == true) ||
                          (!_listening && (_isSubmitting || task.isApiBusy))
                      ? null
                      : () => unawaited(_toggleListening()),
                );
                final heardLine = _listening || _heard.isNotEmpty
                    ? Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text(
                          (_listenerInstance?.statusNotice?.value != null)
                              ? _listenerInstance!.statusNotice!.value!
                              : _startingMicNative
                                  ? 'Đang mở micro… chờ một chút nhé'
                                  : _heard.isEmpty
                                      ? 'Đang nghe… nói xong bấm nút để dừng'
                                      : 'Bạn nói: “$_heard”',
                          key: const ValueKey('summary-voice-heard'),
                          textAlign: TextAlign.center,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.bodySmall?.copyWith(
                            color: palette.onSurfaceVariant,
                          ),
                        ),
                      )
                    : const SizedBox.shrink();
                if (constraints.maxWidth < 300) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      heardLine,
                      primaryBtn,
                      const SizedBox(height: 8),
                      voiceBtn,
                      const SizedBox(height: 8),
                      saveDraftBtn,
                    ],
                  );
                }
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    heardLine,
                    primaryBtn,
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(child: voiceBtn),
                        const SizedBox(width: 10),
                        Expanded(child: saveDraftBtn),
                      ],
                    ),
                  ],
                );
              }),
            ],
          ),
        ),
      ),
    );
  }
}

// -------------------------------------------------------------
// D-18 Unclear or Conflicting Info Screen (TimeConflictScreen)
// -------------------------------------------------------------
@visibleForTesting
class SummaryClarificationPlan {
  const SummaryClarificationPlan({
    required this.missingHintsByField,
    required this.missingQuestions,
    required this.reviewQuestions,
    required this.conflictQuestions,
    required this.otherQuestions,
    required this.spokenQuestions,
  });

  final Map<String, List<String>> missingHintsByField;
  final List<String> missingQuestions;
  final List<String> reviewQuestions;
  final List<String> conflictQuestions;
  final List<String> otherQuestions;
  final List<String> spokenQuestions;

  Map<String, String> get missingByField => {
        for (final entry in missingHintsByField.entries)
          if (entry.value.isNotEmpty) entry.key: entry.value.first,
      };

  bool get hasAnyBlockingQuestions =>
      missingQuestions.isNotEmpty ||
      reviewQuestions.isNotEmpty ||
      conflictQuestions.isNotEmpty ||
      otherQuestions.isNotEmpty;
}

class _SummaryFieldHintList extends StatelessWidget {
  const _SummaryFieldHintList({
    super.key,
    required this.hints,
  });

  final List<String> hints;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final hint in hints) _SummaryFieldHint(text: hint),
      ],
    );
  }
}

class _SummaryFieldHint extends StatelessWidget {
  const _SummaryFieldHint({
    required this.text,
  });

  final String text;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(
              Icons.info_outline_rounded,
              size: 15,
              color: palette.amberInk,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              style: textTheme.bodySmall?.copyWith(
                color: palette.amberInk,
                fontWeight: FontWeight.w600,
                height: 1.35,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

String _normalizeClarificationKey(String text) => text
    .toLowerCase()
    .replaceAll(RegExp(r'[^\p{L}\p{N}\s]+', unicode: true), ' ')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

String _cleanClarificationText(String raw) {
  final collapsed = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (collapsed.isEmpty) return '';
  final sentences = collapsed
      .split(RegExp(r'(?<=[.?!])\s+'))
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toList(growable: false);
  if (sentences.length <= 1) return collapsed;
  final seen = <String>{};
  final unique = <String>[];
  for (final s in sentences) {
    final key = _normalizeClarificationKey(s);
    if (key.isEmpty || !seen.add(key)) continue;
    unique.add(s);
  }
  return unique.join(' ');
}

Set<String> _detectMentionedFieldGroups(String text) {
  final lower = text.toLowerCase();
  final groups = <String>{};
  if (const [
    'khung giờ',
    'khi nào bạn rảnh',
    'lúc nào bạn rảnh',
    'rảnh ngày nào',
    'bạn rảnh ngày',
    'bạn rảnh từ mấy giờ',
    'giờ rảnh',
    'thời gian rảnh',
    'rảnh vào',
    'rảnh lúc',
    'rảnh từ',
    'free time',
    'availability',
  ].any(lower.contains)) {
    groups.add('availability');
  }
  if (const [
    'hạn chót',
    'deadline',
    'thời hạn',
    'khi nào cần xong',
    'xong trước',
    'hoàn thành trước',
    'nộp trước',
    'khi nào bạn muốn bắt đầu',
    'mấy giờ hết hạn',
  ].any(lower.contains)) {
    groups.add('time_constraint');
  }
  if (const [
    'phạm vi',
    'bao nhiêu chương',
    'bao nhiêu trang',
    'đầu ra',
    'kết quả mong muốn',
    'kết quả hoặc sản phẩm',
    'đạt kết quả gì',
    'kết quả gì',
    'mức độ hoàn thành',
    'cụ thể phần nào',
    'scope',
  ].any(lower.contains)) {
    groups.add('scope');
  }
  if (const [
    'tên công việc',
    'nội dung công việc',
    'bạn muốn làm việc gì',
    'công việc cụ thể là gì',
  ].any(lower.contains)) {
    groups.add('description');
  }
  return groups;
}

bool _isConflictClarificationCode(String upperCode) {
  final base = upperCode.startsWith('AI_') ? upperCode.substring(3) : upperCode;
  return const {
        'INVALID_TIME_ORDER',
        'END_TIME_PASSED',
        'DEADLINE_PASSED',
        'PAST_DEADLINE',
        'AVAILABILITY_OUTSIDE_TIME_CONSTRAINT',
        'AVAILABILITY_AFTER_DEADLINE',
        'CONFLICTS_WITH_BUSY_EVENT',
        'CALENDAR_CONFLICT',
        'AVAILABILITY_CONFLICTS_WITH_BUSY_EVENT',
      }.contains(base) ||
      upperCode.contains('CONFLICT');
}

bool _isConflictClarificationSentence(String sentence) {
  final lower = sentence.toLowerCase();
  return const [
    'trùng',
    'xung đột',
    'vượt',
    'quá hạn',
    'đã qua',
    'sau hạn chót',
    'mâu thuẫn',
    'dời hạn',
    'nằm ngoài',
    'không kịp',
    'lịch bận',
  ].any(lower.contains);
}

bool _isDisambiguationClarificationSentence(String sentence) {
  final lower = sentence.toLowerCase().replaceAll('kết quả hoặc sản phẩm', '');
  return const [
    'hay ',
    'hoặc',
    'chọn',
    'giữ',
    'đề xuất',
    'cụ thể hơn',
    'làm rõ',
    'sửa thành',
    'cập nhật',
  ].any(lower.contains);
}

String _normalizedFieldPath(JsonMap issue) {
  final path = ((issue['field_path'] as String?) ?? '').trim().toLowerCase();
  return path.startsWith('summary.') ? path.substring(8) : path;
}

String _explicitFieldGroupForIssue(JsonMap issue, {bool includeCode = true}) {
  final field = _normalizedFieldPath(issue);
  final root = field.split(RegExp(r'[.\[]')).first;
  if (const {
    'availability',
    'availability_ref',
    'availability_slots',
    'free_time',
    'free_time_slots',
    'structured_free_windows',
  }.contains(root)) {
    return 'availability';
  }
  if (const {
    'time_constraint',
    'deadline',
    'deadline_at',
    'finish_by_at',
    'start_at',
    'due_at',
  }.contains(root)) {
    return 'time_constraint';
  }
  if (const {'scope', 'expected_output', 'deliverable'}.contains(root)) {
    return 'scope';
  }
  if (const {'title', 'description', 'content', 'goal', 'task'}
      .contains(root)) {
    return 'description';
  }
  if (!includeCode) return '';
  final code = ((issue['code'] as String?) ?? '').trim().toUpperCase();
  if (isAvailabilityClarificationIssue(issue)) return 'availability';
  if (!_isConflictClarificationCode(code) &&
      (code.contains('TIME') || code.contains('DEADLINE'))) {
    return 'time_constraint';
  }
  if (code.contains('SCOPE') || code.contains('EXPECTED_OUTPUT')) {
    return 'scope';
  }
  if (code.contains('TITLE') || code.contains('DESCRIPTION')) {
    return 'description';
  }
  return '';
}

@visibleForTesting
SummaryClarificationPlan buildSummaryClarificationPlan(
  List<JsonMap> issues, {
  bool hasTitle = true,
  bool hasTitleEdited = false,
  bool hasScope = false,
  bool hasScopeEdited = false,
  bool hasAvailability = false,
  bool hasAvailabilityEdited = false,
  bool hasDeadline = false,
  bool hasDeadlineEdited = false,
}) {
  bool isFieldFilled(String group) {
    switch (group) {
      case 'description':
        return hasTitle;
      case 'scope':
        return hasScope;
      case 'availability':
        return hasAvailability;
      case 'time_constraint':
        return hasDeadline;
      default:
        return false;
    }
  }

  bool isFieldEditedAndFilled(String group) {
    switch (group) {
      case 'description':
        return hasTitle && hasTitleEdited;
      case 'scope':
        return hasScope && hasScopeEdited;
      case 'availability':
        return hasAvailability && hasAvailabilityEdited;
      case 'time_constraint':
        return hasDeadline && hasDeadlineEdited;
      default:
        return false;
    }
  }

  const catchAllCodes = {
    'AI_CLARIFICATION',
    'AI_CLARIFICATION_REQUIRED',
    'CLARIFICATION_REQUIRED',
    '',
  };
  const choiceOrConfirmCodes = {
    'AI_SCOPE_CHOICE_REQUIRED',
    'AI_DEADLINE_CONFIRMATION_NEEDED',
    'AI_TITLE_CONFIRMATION_NEEDED',
  };

  final blockingIssues = issues
      .where((issue) => issue['blocking'] == true)
      .toList(growable: false);

  final structuredCandidates = <({
    int index,
    int priority,
    String code,
    String fieldPath,
    String group,
    String text,
    bool isReview,
    bool isConflict,
    bool isPureMissing,
    bool requiresTextInput,
  })>[];
  final catchAllCandidates = <({
    int index,
    String explicitGroup,
    String text,
  })>[];

  for (var i = 0; i < blockingIssues.length; i++) {
    final issue = blockingIssues[i];
    final code = ((issue['code'] as String?) ?? '').trim().toUpperCase();
    final fieldPath = _normalizedFieldPath(issue);
    final rawText = (issue['question'] ?? issue['message'])?.toString() ?? '';
    final cleaned = _cleanClarificationText(rawText);
    final text = cleaned.isEmpty
        ? 'Cần bổ sung thông tin bắt buộc để lập kế hoạch.'
        : cleaned;

    final isReview = isReviewRequiredIssue(issue);
    final isConflict = _isConflictClarificationCode(code);
    final isChoice = choiceOrConfirmCodes.contains(code);
    final isCatchAll = !isReview && !isConflict && catchAllCodes.contains(code);
    final isIncompleteOrAmbiguous =
        code.contains('INCOMPLETE') || code.contains('AMBIGUOUS');

    if (isCatchAll) {
      catchAllCandidates.add((
        index: i,
        explicitGroup: _explicitFieldGroupForIssue(issue, includeCode: false),
        text: text,
      ));
      continue;
    }

    var group = _explicitFieldGroupForIssue(issue);
    if (group.isEmpty && !isConflict) {
      final mentioned = _detectMentionedFieldGroups(text);
      if (mentioned.length == 1) group = mentioned.single;
    }

    final baseCode = code.startsWith('AI_') ? code.substring(3) : code;
    final isStartTimeBoundary = baseCode == 'MISSING_START_TIME' ||
        fieldPath == 'time_constraint.start_at';
    final isEndTimeBoundary = baseCode == 'MISSING_END_TIME' ||
        fieldPath == 'time_constraint.deadline_at' ||
        fieldPath == 'time_constraint.finish_by_at';
    final isTimezoneIssue =
        baseCode == 'INVALID_TIMEZONE' || baseCode == 'TIMEZONE_OFFSET_MISSING';
    final requiresTextInput = isStartTimeBoundary || isTimezoneIssue;

    // Kiểm tra đã xử lý trực tiếp trên form chưa (không bỏ qua start_at/timezone khi chỉ mới có deadline).
    if (!isReview && !isConflict && !requiresTextInput) {
      if (isChoice || isIncompleteOrAmbiguous) {
        if (group.isNotEmpty && isFieldEditedAndFilled(group)) continue;
      } else {
        final isMissingStyle = code.contains('MISSING') ||
            code.contains('REQUIRED') ||
            code.contains('EMPTY');
        if (isMissingStyle && group.isNotEmpty && isFieldFilled(group)) {
          continue;
        }
      }
    }

    final int priority;
    if (isReview) {
      priority = 0;
    } else if (isConflict) {
      priority = 1;
    } else if (isChoice) {
      priority = 2;
    } else if (isIncompleteOrAmbiguous) {
      priority = 3;
    } else if (isStartTimeBoundary || isEndTimeBoundary) {
      priority = 4;
    } else {
      priority = 5;
    }

    structuredCandidates.add((
      index: i,
      priority: priority,
      code: code,
      fieldPath: fieldPath,
      group: group,
      text: text,
      isReview: isReview,
      isConflict: isConflict,
      isPureMissing:
          !isReview && !isConflict && !isChoice && !isIncompleteOrAmbiguous,
      requiresTextInput: requiresTextInput,
    ));
  }

  structuredCandidates.sort((a, b) {
    final byPrio = a.priority.compareTo(b.priority);
    return byPrio != 0 ? byPrio : a.index.compareTo(b.index);
  });

  final seenNormalizedTexts = <String>{};
  final seenReviewGroups = <String>{};
  final coveredByReviewGroups = <String>{};
  final coveredBySpecificGroups = <String>{};
  final coveredFieldGroups = <String>{};
  final seenMissingSubSlots = <String>{};

  final reviewItems = <({int index, String text})>[];
  final conflictItems = <({int index, String text})>[];
  final missingItems = <({
    int index,
    String group,
    String text,
    bool isPureMissing,
    bool requiresTextInput,
  })>[];
  final otherItems = <({int index, String text})>[];

  for (final item in structuredCandidates) {
    final norm = _normalizeClarificationKey(item.text);
    if (norm.isEmpty || seenNormalizedTexts.contains(norm)) continue;

    if (item.isReview) {
      if (item.group.isNotEmpty && !seenReviewGroups.add(item.group)) continue;
      seenNormalizedTexts.add(norm);
      if (item.group.isNotEmpty) {
        coveredByReviewGroups.add(item.group);
        coveredFieldGroups.add(item.group);
      }
      reviewItems.add((index: item.index, text: item.text));
      continue;
    }

    if (item.isConflict) {
      seenNormalizedTexts.add(norm);
      conflictItems.add((index: item.index, text: item.text));
      continue;
    }

    if (item.isPureMissing && item.group.isNotEmpty) {
      if (coveredByReviewGroups.contains(item.group) ||
          coveredBySpecificGroups.contains(item.group)) {
        continue;
      }
      final baseCode =
          item.code.startsWith('AI_') ? item.code.substring(3) : item.code;
      final isStartBoundary = baseCode == 'MISSING_START_TIME' ||
          item.fieldPath == 'time_constraint.start_at';
      final isEndBoundary = baseCode == 'MISSING_END_TIME' ||
          item.fieldPath == 'time_constraint.deadline_at' ||
          item.fieldPath == 'time_constraint.finish_by_at';
      final subSlot = isStartBoundary
          ? 'time_constraint:start'
          : isEndBoundary
              ? 'time_constraint:end'
              : item.group;
      if (subSlot == item.group &&
          (seenMissingSubSlots.contains('time_constraint:start') ||
              seenMissingSubSlots.contains('time_constraint:end')) &&
          item.group == 'time_constraint') {
        continue;
      }
      if (!seenMissingSubSlots.add(subSlot)) continue;
    } else if (!item.isPureMissing && item.group.isNotEmpty) {
      coveredBySpecificGroups.add(item.group);
    }

    seenNormalizedTexts.add(norm);
    if (item.group.isNotEmpty) coveredFieldGroups.add(item.group);
    missingItems.add((
      index: item.index,
      group: item.group,
      text: item.text,
      isPureMissing: item.isPureMissing,
      requiresTextInput: item.requiresTextInput,
    ));
    if (item.requiresTextInput) {
      otherItems.add((index: item.index, text: item.text));
    }
  }

  final filledGroups = <String>{
    if (hasTitle) 'description',
    if (hasScope) 'scope',
    if (hasAvailability) 'availability',
    if (hasDeadline) 'time_constraint',
  };

  for (final catchAll in catchAllCandidates) {
    final sentences = catchAll.text
        .split(RegExp(r'(?<=[.?!])\s+'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    for (final sentence in sentences) {
      final norm = _normalizeClarificationKey(sentence);
      if (norm.isEmpty || seenNormalizedTexts.contains(norm)) continue;

      if (_isConflictClarificationSentence(sentence)) {
        seenNormalizedTexts.add(norm);
        conflictItems.add((index: catchAll.index, text: sentence));
        continue;
      }
      if (_isDisambiguationClarificationSentence(sentence)) {
        seenNormalizedTexts.add(norm);
        otherItems.add((index: catchAll.index, text: sentence));
        continue;
      }

      var mentioned = _detectMentionedFieldGroups(sentence);
      if (mentioned.isEmpty && catchAll.explicitGroup.isNotEmpty) {
        mentioned = {catchAll.explicitGroup};
      }
      if (mentioned.isNotEmpty &&
          mentioned.every(
            (g) => coveredFieldGroups.contains(g) || filledGroups.contains(g),
          )) {
        continue;
      }
      final uncovered = mentioned
          .where(
            (g) => !coveredFieldGroups.contains(g) && !filledGroups.contains(g),
          )
          .toList(growable: false);
      seenNormalizedTexts.add(norm);
      if (uncovered.length == 1) {
        final g = uncovered.single;
        coveredFieldGroups.add(g);
        missingItems.add((
          index: catchAll.index,
          group: g,
          text: sentence,
          isPureMissing: true,
          requiresTextInput: false,
        ));
      } else {
        otherItems.add((index: catchAll.index, text: sentence));
      }
    }
  }

  reviewItems.sort((a, b) => a.index.compareTo(b.index));
  conflictItems.sort((a, b) => a.index.compareTo(b.index));
  missingItems.sort((a, b) => a.index.compareTo(b.index));
  otherItems.sort((a, b) => a.index.compareTo(b.index));

  final missingHintsByField = <String, List<String>>{};
  final missingQuestions = <String>[];
  for (final item in missingItems) {
    missingQuestions.add(item.text);
    if (item.group.isNotEmpty && !item.requiresTextInput) {
      missingHintsByField.putIfAbsent(item.group, () => []).add(item.text);
    }
  }
  final frozenHintsByField = <String, List<String>>{
    for (final entry in missingHintsByField.entries)
      entry.key: List<String>.unmodifiable(entry.value),
  };

  final reviewQuestions = [for (final item in reviewItems) item.text];
  final conflictQuestions = [for (final item in conflictItems) item.text];
  final otherQuestions = [for (final item in otherItems) item.text];

  // Các câu hỏi đọc to bằng giọng nói: không lặp lại các trường đã nằm trong
  // câu "Bạn còn thiếu phạm vi, giờ rảnh và hạn chót." của draftRecap.
  final voiceMissingFields = <String>{
    if (!hasScope) 'scope',
    if (!hasAvailability) 'availability',
    if (!hasDeadline) 'time_constraint',
  };
  final spokenSeen = <String>{};
  final spokenQuestions = <String>[];
  void addSpoken(String text) {
    final key = _normalizeClarificationKey(text);
    if (key.isEmpty || !spokenSeen.add(key)) return;
    spokenQuestions.add(text);
  }

  for (final q in reviewQuestions) {
    addSpoken(q);
  }
  for (final q in conflictQuestions) {
    addSpoken(q);
  }
  for (final item in missingItems) {
    if (item.isPureMissing &&
        !item.requiresTextInput &&
        voiceMissingFields.contains(item.group)) {
      continue;
    }
    addSpoken(item.text);
  }
  for (final q in otherQuestions) {
    addSpoken(q);
  }

  return SummaryClarificationPlan(
    missingHintsByField: Map.unmodifiable(frozenHintsByField),
    missingQuestions: List.unmodifiable(missingQuestions),
    reviewQuestions: List.unmodifiable(reviewQuestions),
    conflictQuestions: List.unmodifiable(conflictQuestions),
    otherQuestions: List.unmodifiable(otherQuestions),
    spokenQuestions: List.unmodifiable(spokenQuestions),
  );
}

class TimeConflictScreen extends StatefulWidget {
  const TimeConflictScreen({super.key});

  @override
  State<TimeConflictScreen> createState() => _TimeConflictScreenState();
}

class _TimeConflictScreenState extends State<TimeConflictScreen> {
  int _selectedOption = -1;

  Future<void> _resolve(TaskProvider task) async {
    if (_selectedOption == 0) {
      final newDeadline = await showMelbelExtendDeadlineSheet(
        context,
        currentDeadline: task.deadline,
        suggestedDeadline: task.suggestedDeadline,
        verifiedSuggestion: task.suggestedDeadline != null,
        warningFor: task.deadlineWarningFor,
        onEditAvailability: () {
          if (mounted) Navigator.pop(context, true);
        },
        formatDeadline: task.formatDeadline,
      );
      if (newDeadline == null || !mounted) return;
      task.setDeadline(newDeadline);
      Navigator.pop(context);
      return;
    }
    if (_selectedOption == 1) {
      Navigator.pop(context, true);
      return;
    }
    if (_selectedOption == 2) {
      task.saveDraft();
      await Navigator.push(
        context,
        MaterialPageRoute<void>(builder: (_) => const DraftSavedScreen()),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final task = context.watch<TaskProvider>();
    final conflictPlan = buildSummaryClarificationPlan(
      task.draft?.clarificationIssues ?? const <JsonMap>[],
      hasTitle: task.title.trim().isNotEmpty,
      hasScope: task.scope.trim().isNotEmpty,
      hasAvailability: task.hasAvailability,
      hasDeadline: task.deadline != null,
    );
    final conflictItems = conflictPlan.conflictQuestions.isNotEmpty
        ? conflictPlan.conflictQuestions
        : [
            ...conflictPlan.reviewQuestions,
            ...conflictPlan.missingQuestions,
            ...conflictPlan.otherQuestions,
          ];
    final issueText = conflictItems.join('\n');

    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);

    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: const MelbelAppBar(
          title: 'Điều chỉnh thời gian',
          showBack: true,
          showTitleRays: false,
        ),
        body: SafeArea(
          top: false,
          child: ListView(
            padding: MelbelLayout.pageInsets(context,
                top: MelbelMetrics.pageTop, bottom: 32),
            children: [
              MelbelEntrance(
                child: MelbelCard(
                  color: MelbelCalmSurface.warmCard(isDark),
                  elevated: false,
                  flatSpecShadow: false,
                  borderRadius: MelbelMetrics.cardRadius,
                  padding: EdgeInsets.zero,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                const Eyebrow('Thông tin đã lưu'),
                                Icon(
                                  Icons.lock_outline_rounded,
                                  size: 16,
                                  color: palette.onSurfaceVariant,
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Text(
                              task.title.isEmpty
                                  ? 'Chưa có nội dung công việc'
                                  : task.title,
                              style: textTheme.titleLarge?.copyWith(
                                color: palette.onSurface,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Row(
                              children: [
                                Icon(
                                  Icons.schedule_rounded,
                                  size: 15,
                                  color: palette.onSurfaceVariant,
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    'Hạn: ${task.formatDeadline(task.deadline)}',
                                    style: textTheme.bodySmall?.copyWith(
                                      color: palette.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const MelbelFlatDivider(indent: 14, endIndent: 14),
                      ListTile(
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 4,
                        ),
                        leading: Icon(
                          Icons.event_available_outlined,
                          color: palette.accentInk,
                        ),
                        title: const Text('Giờ rảnh đã khai báo'),
                        subtitle: Text(task.availabilitySummary),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              MelbelCard(
                tone: MelbelCardTone.amber,
                elevated: false,
                flatSpecShadow: false,
                borderRadius: MelbelMetrics.cardRadius,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: palette.amber.withValues(alpha: 0.14),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Icons.info_outline_rounded,
                        size: 20,
                        color: palette.amberInk,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Cần điều chỉnh',
                            style: textTheme.titleSmall?.copyWith(
                              color: palette.onAmberSoft,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            issueText.isEmpty
                                ? task.conflictMessage
                                : issueText,
                            style: textTheme.bodyMedium?.copyWith(
                              color: palette.onAmberSoft,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 18),
              Text(
                'Chọn cách điều chỉnh',
                style: textTheme.titleMedium?.copyWith(
                  color: palette.onSurface,
                ),
              ),
              const SizedBox(height: 10),
              Container(
                decoration: BoxDecoration(
                  color: MelbelCalmSurface.warmCard(isDark),
                  borderRadius: BorderRadius.circular(MelbelMetrics.cardRadius),
                  border: highContrast
                      ? Border.all(color: palette.controlOutline, width: 1.5)
                      : null,
                ),
                clipBehavior: Clip.antiAlias,
                child: Column(
                  children: [
                    _ConflictResolutionOption(
                      label: 'Đổi hạn chót',
                      isSelected: _selectedOption == 0,
                      onTap: () => setState(() => _selectedOption = 0),
                    ),
                    const MelbelFlatDivider(indent: 48),
                    _ConflictResolutionOption(
                      label: 'Sửa giờ rảnh',
                      isSelected: _selectedOption == 1,
                      onTap: () => setState(() => _selectedOption = 1),
                    ),
                    const MelbelFlatDivider(indent: 48),
                    _ConflictResolutionOption(
                      label: 'Lưu nháp',
                      isSelected: _selectedOption == 2,
                      onTap: () => setState(() => _selectedOption = 2),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 22),
              PrimaryCta(
                label: 'Áp dụng lựa chọn',
                icon: Icons.check_rounded,
                onPressed: _selectedOption < 0 ? null : () => _resolve(task),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ConflictResolutionOption extends StatelessWidget {
  const _ConflictResolutionOption({
    required this.label,
    required this.isSelected,
    required this.onTap,
  });

  final String label;
  final bool isSelected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Semantics(
      selected: isSelected,
      button: true,
      label: label,
      child: Material(
        color: isSelected
            ? MelbelCalmSurface.lilacBand(isDark)
            : Colors.transparent,
        child: InkWell(
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 54),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
              child: Row(
                children: [
                  Container(
                    width: 22,
                    height: 22,
                    decoration: BoxDecoration(
                      color: isSelected ? palette.sage : palette.surface,
                      shape: BoxShape.circle,
                      border: Border.all(
                        color:
                            isSelected ? palette.sage : palette.controlOutline,
                        width: 1.5,
                      ),
                    ),
                    child: isSelected
                        ? Icon(Icons.check_rounded,
                            size: 14, color: palette.onSage)
                        : null,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      label,
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                            color: isSelected
                                ? palette.onSageSoft
                                : palette.onSurface,
                          ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
