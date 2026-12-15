import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../core/api_client.dart';
import '../core/api_session.dart';
import '../models/focus_session_model.dart';
import '../models/outbox_record.dart';
import '../models/task_model.dart';
import '../models/planning_models.dart';
import '../models/thought_model.dart';
import '../repositories/local_database_manager.dart';
import '../repositories/local_outbox_repository.dart';
import '../repositories/local_run_repository.dart';
import '../repositories/local_schedule_repository.dart';
import '../repositories/local_thought_repository.dart';
import '../services/audio_recorder_service.dart';
import '../services/alarm_service.dart';
import '../services/clock_sync_service.dart';
import '../services/device_telemetry_service.dart';
import '../services/dnd_service.dart';
import '../services/focus_native_controller.dart';
import '../services/outbox_replay_worker.dart';
import '../services/pre_session_reminder_sync.dart';
import '../services/reminder_api.dart';
import '../services/timer_service.dart';
import '../services/voice_playback_service.dart';
import '../services/voice_service.dart';
import '../services/voice_two_tier_service.dart';

/// Interface cho phép kiểm tra và khôi phục trạng thái native khi mở lại app.
abstract class NativeRecoveryChecker {
  Future<FocusRecovery?> recoverOnAppStart();

  factory NativeRecoveryChecker.fromCallback(
    Future<FocusRecovery?> Function() callback,
  ) = _CallbackNativeRecoveryChecker;
}

class _CallbackNativeRecoveryChecker implements NativeRecoveryChecker {
  const _CallbackNativeRecoveryChecker(this._callback);
  final Future<FocusRecovery?> Function() _callback;

  @override
  Future<FocusRecovery?> recoverOnAppStart() => _callback();
}

enum FocusStage {
  reminder,
  lockPreview,
  microTask,
  ready,
  lateStart,
  active,
  breakTime,
  recovery,

  /// Giữ lại chỉ để đọc snapshot cũ đã lưu trên máy; không còn được đặt mới.
  /// Cất suy nghĩ giờ giữ nguyên màn tập trung và báo bằng SnackBar (#87).
  thoughtSaved,
  saveFailed,
  textFallback,
  ended,
}

/// Trạng thái nút ghi âm trực tiếp trong Hộp suy nghĩ (#92, ngoài phiên).
///
/// `starting`: đang chờ micro khởi động (xin quyền, mở phần cứng) — chặn bấm
/// đúp và cho phép hủy trước khi thu thật. `cancelling`: đang hủy — chặn Dừng
/// hoặc hết giờ im lặng chạy chồng lên.
enum InboxRecordingState { idle, starting, recording, saving, cancelling }

class ThoughtRecord {
  const ThoughtRecord({
    required this.clientThoughtId,
    required this.createdAt,
    required this.undoDeadlineAt,
    this.sourceRunId,
    this.serverRunId,
    this.inputType = 'text',
    this.textContent,
    this.localAudioPath,
    this.attemptCount = 1,
    this.captureState = 'saved',
    this.isPendingSync = true,
    this.serverThoughtId,
    this.thoughtRevision = 1,
    this.linkedDraftId,
  });

  // Kháº£ nÄƒng tÆ°Æ¡ng thÃ­ch ngÆ°á»£c cho cÃ¡c getter cÅ© (F3 & UI binding)
  String get id => clientThoughtId;
  String? get text => textContent;
  String? get audioPath => localAudioPath;

  bool get isAudio => inputType == 'audio';

  /// Có bằng chứng server đã nhận bản ghi: hết cờ chờ và đã có ID server.
  bool get isSyncedToAccount => !isPendingSync && serverThoughtId != null;

  /// Đồng bộ ghi chú không gửi tệp ghi âm. Chỉ gửi khi người dùng chọn STT.
  String get storageLabel {
    if (isAudio) return 'Ghi âm đã được lưu vào máy';
    return isSyncedToAccount ? 'Đã đồng bộ' : 'Đang chờ đồng bộ';
  }

  final String clientThoughtId;
  final DateTime createdAt;
  final DateTime undoDeadlineAt;
  final String? sourceRunId;
  final String? serverRunId;
  final String inputType;
  final String? textContent;
  final String? localAudioPath;
  final int attemptCount;
  final String captureState;
  final bool isPendingSync;
  final String? serverThoughtId;
  final int thoughtRevision;
  final String? linkedDraftId;

  Map<String, dynamic> toJson() => {
        'client_thought_id': clientThoughtId,
        'created_at': createdAt.toIso8601String(),
        'undo_deadline_at': undoDeadlineAt.toIso8601String(),
        if (sourceRunId != null) 'source_run_id': sourceRunId,
        if (serverRunId != null) 'server_run_id': serverRunId,
        'input_type': inputType,
        if (textContent != null) 'text_content': textContent,
        if (localAudioPath != null) 'local_audio_path': localAudioPath,
        'attempt_count': attemptCount,
        'capture_state': captureState,
        'pending_sync': isPendingSync,
        if (serverThoughtId != null) 'server_thought_id': serverThoughtId,
        'thought_revision': thoughtRevision,
        if (linkedDraftId != null) 'linked_draft_id': linkedDraftId,
      };

  factory ThoughtRecord.fromJson(Map<String, dynamic> json) {
    final created = DateTime.parse(json['created_at'] as String);
    final deadline = json['undo_deadline_at'] != null
        ? DateTime.parse(json['undo_deadline_at'] as String)
        : created.add(const Duration(seconds: 5));
    final rawType = json['input_type'] as String?;
    final normalizedType = (rawType == 'raw_audio' ||
            (rawType == null &&
                (json['local_audio_path'] != null ||
                    json['audio_path'] != null)))
        ? 'audio'
        : (rawType ?? 'text');
    final rawState = json['capture_state'] as String?;
    final normalizedState =
        rawState == 'raw_saved' ? 'saved' : (rawState ?? 'saved');
    return ThoughtRecord(
      clientThoughtId: (json['client_thought_id'] ?? json['id']) as String,
      createdAt: created,
      undoDeadlineAt: deadline,
      sourceRunId: json['source_run_id'] as String?,
      serverRunId: json['server_run_id'] as String?,
      inputType: normalizedType,
      textContent: (json['text_content'] ?? json['text']) as String?,
      localAudioPath:
          (json['local_audio_path'] ?? json['audio_path']) as String?,
      attemptCount: json['attempt_count'] as int? ?? 1,
      captureState: normalizedState,
      isPendingSync: json['pending_sync'] as bool? ?? true,
      serverThoughtId: json['server_thought_id'] as String?,
      thoughtRevision: (json['thought_revision'] as num?)?.toInt() ?? 1,
      linkedDraftId: json['linked_draft_id'] as String?,
    );
  }

  ThoughtRecord copyWith({
    bool? isPendingSync,
    String? serverThoughtId,
    String? serverRunId,
    int? attemptCount,
    String? captureState,
    String? textContent,
    String? localAudioPath,
    bool clearLocalAudioPath = false,
    int? thoughtRevision,
    String? linkedDraftId,
  }) =>
      ThoughtRecord(
        clientThoughtId: clientThoughtId,
        createdAt: createdAt,
        undoDeadlineAt: undoDeadlineAt,
        sourceRunId: sourceRunId,
        serverRunId: serverRunId ?? this.serverRunId,
        inputType: inputType,
        textContent: textContent ?? this.textContent,
        localAudioPath:
            clearLocalAudioPath ? null : (localAudioPath ?? this.localAudioPath),
        attemptCount: attemptCount ?? this.attemptCount,
        captureState: captureState ?? this.captureState,
        isPendingSync: isPendingSync ?? this.isPendingSync,
        serverThoughtId: serverThoughtId ?? this.serverThoughtId,
        thoughtRevision: thoughtRevision ?? this.thoughtRevision,
        linkedDraftId: linkedDraftId ?? this.linkedDraftId,
      );
}

class FocusProvider extends ChangeNotifier {
  FocusProvider({
    FocusTimerService? timer,
    FocusTimerService? microTaskTimer,
    AudioRecorderService? recorder,
    DndService? dnd,
    ApiClient? api,
    LocalRunRepository? repository,
    Clock? clock,
    FlutterSecureStorage? storage,
    LocalOutboxRepository? outboxRepository,
    LocalScheduleRepository? scheduleRepository,
    LocalThoughtRepository? thoughtRepository,
    OutboxReplayWorker? outboxWorker,
    ClockSyncService? clockSync,
    NativeRecoveryChecker? nativeRecoveryChecker,
    ReminderApi? reminderApi,
    DeviceTelemetryService? telemetryService,
    VoicePlaybackService? voicePlayback,
    this.autoStopOnSilence = false,
    String? ownerId,
    ValueChanged<int>? onFocusRecorded,
    VoidCallback? onStreakInvalidated,
  })  : _clock = clock ?? const SystemClock(),
        timer = timer ?? FocusTimerService(clock: clock),
        microTaskTimer = microTaskTimer ?? FocusTimerService(clock: clock),
        recorder = recorder ?? AudioRecorderService.instance,
        dnd = dnd ?? DndService.instance,
        _api = api ?? ApiClient(),
        _repository = repository ??
            (storage != null
                ? SecureStorageRunRepository(storage: storage)
                : SecureStorageRunRepository()),
        _outboxRepository = outboxRepository,
        _scheduleRepository = scheduleRepository,
        _thoughtRepository = thoughtRepository,
        _outboxWorker = outboxWorker,
        _clockSync = clockSync,
        _nativeRecoveryChecker = nativeRecoveryChecker,
        _voicePlayback = voicePlayback,
        _onFocusRecorded = onFocusRecorded,
        _onStreakInvalidated = onStreakInvalidated,
        _ownerId = ownerId ?? ApiSession.current?.ownerId ?? 'default' {
    _reminderApi = reminderApi ?? ReminderApi(_api);
    _telemetryService = telemetryService ?? DeviceTelemetryService(_api);
    this.timer.onElapsed = _onSegmentElapsed;
    this.timer.addListener(_onTimerChanged);
    this.microTaskTimer.onElapsed = _onMicroTaskElapsed;
    this.microTaskTimer.addListener(_onTimerChanged);
    _recordingStopped = (recording) {
      if (_inboxRecordingState != InboxRecordingState.idle) {
        return;
      }
      unawaited(_onAutoRecordingSaved(recording));
    };
    _recordingFailedCallback = (error) {
      if (_inboxRecordingState != InboxRecordingState.idle) {
        return;
      }
      _isRecording = false;
      _lastError = error.message;
      _lastRecorderErrorCode = error.errorCode;
      if (error.countsAsFailure) {
        unawaited(_recordingFailed());
      } else {
        _notify();
      }
    };
    this.recorder.onAutoStopped = _recordingStopped;
    this.recorder.onAutoStopFailed = _recordingFailedCallback;
  }

  /// Factory DI khởi tạo FocusProvider kết nối đầy đủ các thành phần ngoại tuyến và SQLite.
  static Future<FocusProvider> createOfflineAware({
    required String ownerId,
    required ApiClient apiClient,
    NativeRecoveryChecker? nativeRecoveryChecker,
    DeviceTelemetryService? telemetryService,
    VoicePlaybackService? voicePlayback,
    ValueChanged<int>? onFocusRecorded,
    VoidCallback? onStreakInvalidated,
  }) async {
    final dbManager = LocalDatabaseManager.instance;
    final db = await dbManager.openUserDatabase(ownerId);
    final outboxRepo = SqliteOutboxRepository(db: db);
    final scheduleRepo = SqliteScheduleRepository(db: db);
    final thoughtRepo = SqliteThoughtRepository(db: db);
    final clockSync = ClockSyncService.instance;
    void Function(OutboxRecord)? onSyncedCallback;
    final worker = OutboxReplayWorker(
      repository: outboxRepo,
      apiClient: apiClient,
      thoughtRepository: thoughtRepo,
      onRecordSynced: (record) => onSyncedCallback?.call(record),
    );

    final provider = FocusProvider(
      ownerId: ownerId,
      api: apiClient,
      outboxRepository: outboxRepo,
      scheduleRepository: scheduleRepo,
      thoughtRepository: thoughtRepo,
      outboxWorker: worker,
      clockSync: clockSync,
      nativeRecoveryChecker: nativeRecoveryChecker,
      telemetryService: telemetryService,
      voicePlayback: voicePlayback,
      onFocusRecorded: onFocusRecorded,
      onStreakInvalidated: onStreakInvalidated,
    );
    onSyncedCallback = (record) {
      if (record.eventType == OutboxEventType.runEventBatch ||
          record.eventType == OutboxEventType.checkinResponse) {
        provider.markScheduleSynced();
      }
      if (record.eventType == OutboxEventType.checkinResponse) {
        provider._onStreakInvalidated?.call();
      }
    };
    worker.startListening();
    unawaited(() async {
      try {
        await outboxRepo.pruneSynced();
        await scheduleRepo.pruneStaleUpcomingContexts();
        await dbManager.runMaintenanceVacuum();
        await provider._repository.compactForStorage();
      } catch (_) {
        // Không làm ảnh hưởng tới luồng khởi tạo khi bảo trì nền thất bại.
      }
    }());
    return provider;
  }

  late final void Function(ThoughtRecording) _recordingStopped;
  late final void Function(RecorderException) _recordingFailedCallback;
  final String _ownerId;
  final ValueChanged<int>? _onFocusRecorded;
  final VoidCallback? _onStreakInvalidated;
  final Clock _clock;
  final FocusTimerService timer;
  final FocusTimerService microTaskTimer;
  final AudioRecorderService recorder;
  final DndService dnd;
  final ApiClient _api;
  final LocalRunRepository _repository;
  final LocalOutboxRepository? _outboxRepository;
  final LocalScheduleRepository? _scheduleRepository;
  final LocalThoughtRepository? _thoughtRepository;
  final OutboxReplayWorker? _outboxWorker;
  final ClockSyncService? _clockSync;
  final NativeRecoveryChecker? _nativeRecoveryChecker;
  final bool autoStopOnSilence;
  VoicePlaybackService? _voicePlayback;
  late final ReminderApi _reminderApi;
  late final DeviceTelemetryService _telemetryService;
  final List<ThoughtRecord> _thoughts = [];
  List<Map<String, dynamic>> _upcomingReminders = const [];
  final Set<String> _sentReminderReceiptKeys = <String>{};
  final Set<String> _inFlightReminderReceiptKeys = <String>{};

  String get _pendingReminderReceiptsKey =>
      'proplan.uf3.pending_reminder_receipts.v1.$_ownerId';

  bool get hasVoicePlayback => _voicePlayback != null;
  VoicePlaybackService get voicePlayback => _voicePlayback ??= VoicePlaybackService(
        api: _api,
        cache: kIsWeb ? MemoryTtsAudioCache() : null,
      );

  Future<void> stopVoicePlayback() async {
    final voice = _voicePlayback;
    if (voice != null) await voice.stop();
  }

  String get ownerId => _ownerId;
  List<Map<String, dynamic>> get upcomingReminders =>
      List.unmodifiable(_upcomingReminders);
  LocalOutboxRepository? get outboxRepository => _outboxRepository;
  LocalScheduleRepository? get scheduleRepository => _scheduleRepository;
  LocalThoughtRepository? get thoughtRepository => _thoughtRepository;
  OutboxReplayWorker? get outboxWorker => _outboxWorker;
  ClockSyncService? get clockSync => _clockSync;
  NativeRecoveryChecker? get nativeRecoveryChecker => _nativeRecoveryChecker;

  bool _awaitingCheckIn = false;
  bool _checkInExpired = false;
  int _scheduleSyncRevision = 0;

  bool get awaitingCheckIn => _awaitingCheckIn;
  bool get checkInExpired => _checkInExpired;
  int get scheduleSyncRevision => _scheduleSyncRevision;

  void markScheduleSynced() {
    if (_disposed) return;
    _scheduleSyncRevision++;
    _notify();
  }

  void clearCheckInExpiredBanner() {
    _checkInExpired = false;
    _notify();
  }

  FocusSessionInfo? _session;
  DateTime? _runEndsAt;
  DateTime? _lastRunEndsAt;
  String? _handoffFromRunId;
  Map<String, dynamic>? _serverRun;
  Map<String, dynamic>? _pendingEnd;
  Map<String, dynamic>? _pendingResponse;
  DateTime? _skipUndoUntil;
  Timer? _skipSendTimer;

  bool get canUndoSkip =>
      _skipUndoUntil?.isAfter(_clock.now()) == true &&
      _pendingResponse != null &&
      !_runCommandBusy;

  Future<void> queueSkippedCheckIn(String scope) async {
    final checkIn = _checkIn;
    if (checkIn == null ||
        !canAnswerCheckIn ||
        _pendingResponse != null ||
        _runCommandBusy) return;
    _skipUndoUntil = _clock.now().add(const Duration(seconds: 5));
    _runCommandBusy = true;
    _pendingResponse = {
      'expected_response_revision': checkIn['response_revision'],
      'responded_at': _clock.now().toUtc().toIso8601String(),
      'session_outcome': 'skipped',
      'skip_scope': scope,
    };
    try {
      await _persistRun();
      _scheduleSkippedCheckIn();
    } catch (_) {
      _skipUndoUntil = null;
      _pendingResponse = null;
      _runError = 'Chưa lưu được lựa chọn. Hãy thử lại.';
      _runErrorCode = 'CHECKIN_SAVE_FAILED';
    } finally {
      _runCommandBusy = false;
      _notify();
    }
  }

  Future<void> undoSkippedCheckIn() async {
    if (!canUndoSkip) return;
    final pending = _pendingResponse;
    final deadline = _skipUndoUntil;
    _skipSendTimer?.cancel();
    _runCommandBusy = true;
    _pendingResponse = null;
    _skipUndoUntil = null;
    try {
      await _persistRun();
    } catch (_) {
      _pendingResponse = pending;
      _skipUndoUntil = deadline;
      _scheduleSkippedCheckIn();
    } finally {
      _runCommandBusy = false;
      _notify();
    }
  }

  void _scheduleSkippedCheckIn() {
    final deadline = _skipUndoUntil;
    if (_disposed || deadline == null || _pendingResponse == null) return;
    _skipSendTimer?.cancel();
    _skipSendTimer = Timer(deadline.difference(_clock.now()), () async {
      await retryCheckInResponse();
    });
  }

  Map<String, dynamic>? _startRequest;
  Map<String, dynamic>? _blockingActiveRun;
  bool _runCommandBusy = false;
  String? _runError;
  String? _runErrorCode;

  bool get runCommandBusy => _runCommandBusy;
  String? get runError => _runError;
  String? get runErrorCode => _runErrorCode;
  bool get hasBlockingActiveRun => _blockingActiveRun != null;
  String? get blockingActiveRunTitle {
    final snapshot = _blockingActiveRun?['settings_snapshot'];
    final snapSession = snapshot is Map ? snapshot['session'] : null;
    final title =
        snapSession is Map ? (snapSession['title'] as String?)?.trim() : null;
    return (title != null && title.isNotEmpty) ? title : null;
  }

  bool get startRequiresReplan => _runError != null && _startRequiresReplan;
  bool _startRequiresReplan = false;

  void clearRunError({bool notify = true}) {
    if (_runError == null && _runErrorCode == null && !_startRequiresReplan) {
      return;
    }
    _clearRunError();
    if (notify) _notify();
  }

  void _clearRunError({bool clearBlockingRun = false}) {
    _runError = null;
    _runErrorCode = null;
    _startRequiresReplan = false;
    if (clearBlockingRun) {
      _blockingActiveRun = null;
    }
  }

  String _codeForApiError(ApiException error) =>
      error.code ??
      (error.statusCode == null ? 'OFFLINE_SYNC_PENDING' : 'API_ERROR');

  Future<void> _adoptServerDeviceId(Map<String, dynamic> run) async {
    final serverDeviceId = (run['device_id'] as String?)?.trim();
    if (serverDeviceId == null || serverDeviceId.isEmpty) return;
    _deviceId = Future.value(serverDeviceId);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('focus_device_id', serverDeviceId);
    } catch (_) {}
  }

  FocusSessionInfo _sessionInfoFromActiveRun(Map<String, dynamic> run) {
    final now = _clock.now();
    final sessionId = (run['session_id'] as String?)?.trim() ?? '';
    final settingsSnapshot = run['settings_snapshot'];
    final snapSession =
        settingsSnapshot is Map ? settingsSnapshot['session'] : null;
    if (snapSession is Map) {
      final snapMap = Map<String, dynamic>.from(snapSession);
      if ((snapMap['session_id'] as String?)?.trim().isEmpty ?? true) {
        snapMap['session_id'] = sessionId;
      }
      final startOk = DateTime.tryParse(
            snapMap['scheduled_start'] as String? ?? '',
          ) !=
          null;
      final endOk = DateTime.tryParse(
            snapMap['scheduled_end'] as String? ?? '',
          ) !=
          null;
      if (startOk && endOk) {
        return FocusSessionInfo.fromSessionSnapshot(
          snapMap,
          taskId: snapMap['task_id'] as String?,
          taskTitle: snapMap['task_title'] as String?,
        );
      }
    }

    final startedAt =
        DateTime.tryParse(run['started_at'] as String? ?? '')?.toLocal() ?? now;
    final plannedEndsAt =
        DateTime.tryParse(run['planned_ends_at'] as String? ?? '')?.toLocal() ??
            startedAt.add(const Duration(minutes: 25));
    final segments = (run['segments'] as List<dynamic>? ?? const [])
        .whereType<Map>()
        .map((e) => SessionSegmentModel.fromJson(Map<String, dynamic>.from(e)))
        .toList(growable: false);
    final workSeconds = segments.where((s) => s.kind == 'work').fold<int>(
          0,
          (sum, s) => sum + s.durationSeconds,
        );
    final restSeconds = segments.where((s) => s.kind == 'rest').fold<int>(
          0,
          (sum, s) => sum + s.durationSeconds,
        );
    final totalPlanned = (run['total_planned_seconds'] as num?)?.toInt();
    return FocusSessionInfo(
      sessionId: sessionId,
      taskTitle: 'Phiên tập trung',
      stepTitle: 'Phiên đang chạy',
      scheduledStart: startedAt,
      scheduledEnd: plannedEndsAt,
      workSeconds: workSeconds > 0 ? workSeconds : (totalPlanned ?? 1500),
      restSeconds: restSeconds,
      microTaskText: 'Mở tài liệu cần làm',
      segments: segments,
    );
  }

  Future<bool> _adoptActiveRunData(
    Map<String, dynamic> activeRunData, {
    bool preserveCurrentSession = false,
  }) async {
    await _adoptServerDeviceId(activeRunData);
    _serverRun = activeRunData;
    _startRequest = null;
    _clearRunError(clearBlockingRun: true);
    final activeSessionId = activeRunData['session_id'] as String?;
    if (!preserveCurrentSession ||
        _session == null ||
        (activeSessionId != null && _session!.sessionId != activeSessionId)) {
      _session = _sessionInfoFromActiveRun(activeRunData);
    }
    _applyServerRunMetadata(activeRunData);
    final effective = _session?.effectiveSegments ?? const <SessionSegmentModel>[];
    if (effective.isNotEmpty) {
      _segments = effective
          .where((segment) => segment.durationSeconds > 0)
          .toList(growable: false);
    } else {
      final rawSegments = (activeRunData['segments'] as List<dynamic>? ?? const [])
          .whereType<Map>()
          .map((e) => SessionSegmentModel.fromJson(Map<String, dynamic>.from(e)))
          .where((segment) => segment.durationSeconds > 0)
          .toList(growable: false);
      _segments = rawSegments.isNotEmpty
          ? rawSegments
          : [
              SessionSegmentModel(
                kind: 'work',
                durationSeconds: math.max(60, _session?.workSeconds ?? 1500),
                orderIndex: 0,
              ),
            ];
    }
    final rawIndex = (activeRunData['segment_index'] as num?)?.toInt() ?? 0;
    _segmentIndex = _segments.isEmpty
        ? 0
        : rawIndex.clamp(0, _segments.length - 1);
    _actualWorkSeconds =
        (activeRunData['work_elapsed_seconds'] as num?)?.toInt() ?? 0;
    final completedWorkBeforeCurrent = _segments
        .take(_segmentIndex)
        .where((segment) => segment.kind == 'work')
        .fold<int>(0, (total, segment) => total + segment.durationSeconds);
    final activeSegment = currentSegment;
    final alreadyCounted =
        (activeSegment != null && activeSegment.kind == 'work')
            ? (_actualWorkSeconds - completedWorkBeforeCurrent)
                .clamp(0, activeSegment.durationSeconds)
            : 0;

    final nowUtc = _clockSync?.nowAdjusted() ?? _clock.now().toUtc();
    final runEndUtc = _runEndsAt?.toUtc();
    if (runEndUtc != null && !nowUtc.isBefore(runEndUtc)) {
      final totalWork = _segments
          .where((segment) => segment.kind == 'work')
          .fold<int>(0, (total, segment) => total + segment.durationSeconds);
      _actualWorkSeconds = math.max(_actualWorkSeconds, totalWork);
      _workSecondsCountedInCurrentSegment = 0;
      _segmentIndex = _segments.length;
      final secondsSinceEnd = nowUtc.difference(runEndUtc).inSeconds;
      await _finishLocalRun(
        awaitCheckIn: secondsSinceEnd < 300,
        endedAtOverride: runEndUtc,
        endReasonOverride: 'timer_elapsed',
      );
      return true;
    }

    await _beginLocalRun(
      preserveSegmentIndex: true,
      alreadyCountedWorkSeconds: alreadyCounted,
    );
    return true;
  }

  Future<void> _recoverActiveRunFromServerOnRestore(int generation) async {
    try {
      final activeRunData = await _api.getOptionalData('/runs/active');
      if (_disposed ||
          generation != _restoreGeneration ||
          isActiveRun ||
          _session != null) {
        return;
      }
      if (activeRunData == null) return;
      final runId = activeRunData['run_id'] as String?;
      final sessionId = activeRunData['session_id'] as String?;
      final runState = activeRunData['run_state'] as String?;
      if (runId == null ||
          runId.isEmpty ||
          sessionId == null ||
          sessionId.isEmpty) {
        return;
      }
      if (runState != 'running' && runState != 'paused') {
        return;
      }
      await _adoptActiveRunData(activeRunData);
    } catch (_) {
      // Không có phiên đang chạy hoặc offline: giữ trạng thái rảnh như bình thường.
    }
  }

  Future<bool> adoptBlockingActiveRun() async {
    final activeRunData = _blockingActiveRun;
    if (activeRunData == null || _runCommandBusy) return false;
    _restoreGeneration++;
    _runCommandBusy = true;
    _clearRunError();
    _notify();
    try {
      return await _adoptActiveRunData(activeRunData);
    } on ApiException catch (error) {
      _runError = error.message;
      _runErrorCode = _codeForApiError(error);
      return false;
    } finally {
      _runCommandBusy = false;
      _notify();
    }
  }

  Future<bool> endBlockingActiveRun() async {
    final activeRunData = _blockingActiveRun;
    final runId = activeRunData?['run_id'] as String?;
    if (activeRunData == null ||
        runId == null ||
        runId.isEmpty ||
        _runCommandBusy) {
      return false;
    }
    _restoreGeneration++;
    _runCommandBusy = true;
    _clearRunError();
    _notify();
    try {
      Future<Map<String, dynamic>> buildEndPayload(
        Map<String, dynamic> run,
      ) async {
        final device = (run['device_id'] as String?)?.trim();
        final effectiveDevice = (device != null && device.isNotEmpty)
            ? device
            : await _getDeviceId();
        final revision = (run['run_revision'] as num?)?.toInt() ?? 1;
        final workElapsed =
            (run['work_elapsed_seconds'] as num?)?.toInt() ?? 0;
        final restElapsed =
            (run['rest_elapsed_seconds'] as num?)?.toInt() ?? 0;
        final nowUtc =
            (_clockSync?.nowAdjusted() ?? _clock.now().toUtc()).toUtc();
        final startedAt =
            DateTime.tryParse(run['started_at'] as String? ?? '')?.toUtc();
        final endedUtc = (startedAt != null && nowUtc.isBefore(startedAt))
            ? startedAt
            : nowUtc;
        return {
          'device_id': effectiveDevice,
          'expected_run_revision': revision,
          'event_id': ApiClient.newIdempotencyKey('end'),
          'ended_at': endedUtc.toIso8601String(),
          'end_reason': 'user_stopped',
          'work_elapsed_seconds': workElapsed,
          'rest_elapsed_seconds': restElapsed,
        };
      }

      var payload = await buildEndPayload(activeRunData);
      try {
        await _api.postData(
          '/runs/${Uri.encodeComponent(runId)}/end',
          data: payload,
          idempotencyKey: payload['event_id'] as String,
        );
      } on ApiException catch (error) {
        if (error.code == 'REVISION_CONFLICT' ||
            error.code == 'DEVICE_CONFLICT' ||
            error.code == 'INVALID_RUN_STATE') {
          final latest = await _api.getOptionalData('/runs/active');
          if (latest != null && latest['run_id'] == runId) {
            payload = await buildEndPayload(latest);
            await _api.postData(
              '/runs/${Uri.encodeComponent(runId)}/end',
              data: payload,
              idempotencyKey: payload['event_id'] as String,
            );
          }
        } else {
          rethrow;
        }
      }
      _blockingActiveRun = null;
      _clearRunError();
      _scheduleSyncRevision++;
      return true;
    } on ApiException catch (error) {
      _runError = error.message;
      _runErrorCode = _codeForApiError(error);
      return false;
    } finally {
      _runCommandBusy = false;
      _notify();
    }
  }
  bool get supportsDnd => _usesNativeFocus;
  bool get needsEndSync => _pendingEnd != null;
  String? get serverRunId => _serverRun?['run_id'] as String?;
  Map<String, dynamic>? get _checkIn =>
      _serverRun?['check_in'] as Map<String, dynamic>?;
  String? get _focusOwnerId =>
      _serverRun?['run_id'] as String? ?? _session?.sessionId;
  bool get hasPendingCheckInResponse => _pendingResponse != null;
  bool get hasOpenCheckIn => _checkIn?['response_state'] == 'open';
  bool get missedCheckIn => _checkIn?['response_state'] == 'no_respond';
  bool get canAnswerCheckIn => hasOpenCheckIn || missedCheckIn;
  bool get skippedWholeStep =>
      _pendingResponse?['skip_scope'] == 'skip_step' ||
      (_checkIn?['response_state'] == 'answered' &&
          _checkIn?['skip_scope'] == 'skip_step');
  bool get hasUnfinishedServerRun =>
      needsEndSync || hasOpenCheckIn || hasPendingCheckInResponse;
  final Set<String> _answeredCheckInIds = <String>{};
  FocusStage _stage = FocusStage.ended;
  DateTime? _naturalEndAt;
  FocusStage _resumeStage = FocusStage.active;
  List<SessionSegmentModel> _segments = const [];
  int _segmentIndex = 0;
  int _actualWorkSeconds = 0;
  int _workSecondsCountedInCurrentSegment = 0;
  bool _dndPermission = false;
  bool _dndApplied = false;
  bool? _alarmScheduled;
  bool _isOffline = false;
  bool _isRecording = false;
  bool _startingFocusRecording = false;
  int _focusRecordingGeneration = 0;
  int _recordingAttempts = 0;
  String? _lastError;
  String _lastRecorderErrorCode = 'MIC_WRITE_FAILED';
  Timer? _offlineProbe;
  Timer? _checkInDeadline;
  Timer? _checkInExpiryTicker;
  int _offlineProbeGeneration = 0;
  int _restoreGeneration = 0;
  Timer? _undoExpiry;
  Timer? _deleteUndoExpiry;
  int _thoughtSavedSignal = 0;
  bool _isFlushingOutbox = false;
  bool _isLoadingThoughts = false;
  final Set<String> _undoneThoughtIds = {};
  ThoughtRecord? _pendingDeletedThought;
  bool _disposed = false;
  static const _deviceStateChannel = MethodChannel('proplan/device_state');
  Future<void> _deviceReports = Future<void>.value();
  Future<String>? _deviceId;

  Future<String> _getDeviceId() => _deviceId ??= _loadDeviceId();

  Future<String> _loadDeviceId() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final stored = prefs.getString('focus_device_id');
      if (stored != null) return stored;
      final device = ApiClient.newIdempotencyKey('device');
      await prefs.setString('focus_device_id', device);
      return device;
    } catch (_) {
      return ApiClient.newIdempotencyKey('device');
    }
  }

  bool _appInForeground = true;
  String _dndApplyState = 'not_applied';
  String _dndRestoreState = 'not_needed';

  void reportAppVisibility({required bool foreground}) {
    _appInForeground = foreground;
    _reportDeviceState();
  }

  void _reportDeviceState() {
    if (!_usesNativeFocus || _disposed) return;
    final run = _serverRun;
    final runId = run?['run_id'] as String?;
    final scheduleRevision = _session?.scheduleRevision;
    final apply = _dndApplyState;
    final restore = _dndRestoreState;
    final activeRunId = isActiveRun ? runId : null;
    final ownerRunId = _dndApplied ? runId : null;
    final visibility = _appInForeground ? 'foreground' : 'background';
    _deviceReports = _deviceReports.then((_) async {
      if (_disposed) return;
      try {
        final permissions = await _deviceStateChannel
            .invokeMapMethod<String, String>('readPermissions');
        if (permissions == null || _disposed) return;
        final prefs = await SharedPreferences.getInstance();
        final device = run?['device_id'] as String? ?? await _getDeviceId();
        if (_disposed) return;
        final revisionKey = 'focus_device_report_revision_$device';
        final revision = (prefs.getInt(revisionKey) ?? 0) + 1;
        await prefs.setInt(revisionKey, revision);
        await _api.putData(
          '/devices/${Uri.encodeComponent(device)}/state',
          data: {
            'device_report_revision': revision,
            ...permissions,
            'active_run_id': activeRunId,
            'last_schedule_revision': scheduleRevision,
            'dnd_owner_run_id': ownerRunId,
            'dnd_apply_state': apply,
            'dnd_restore_state': restore,
            'reported_at': _clock.now().toUtc().toIso8601String(),
            'app_visibility': visibility,
          },
        );
      } on ApiException catch (error) {
        // A later report can recover from a revision conflict without blocking Focus.
        final revision = error.currentRevisions['device_report_revision'];
        if (revision != null && !_disposed) {
          try {
            final prefs = await SharedPreferences.getInstance();
            final device = run?['device_id'] as String? ??
                prefs.getString('focus_device_id');
            if (device != null) {
              final key = 'focus_device_report_revision_$device';
              if (revision > (prefs.getInt(key) ?? 0)) {
                await prefs.setInt(key, revision);
              }
            }
          } catch (_) {}
        }
      } catch (_) {
        // Unavailable Android services must not interrupt a focus session.
      }
    });
  }

  FocusSessionInfo? get session => _session;
  FocusStage get stage => _stage;

  /// Mốc phiên gần nhất tự hết giờ (không phải người dùng giữ nút kết thúc).
  /// Màn check-in dùng mốc này để rung chuông hết phiên (#203).
  DateTime? get naturalEndAt => _naturalEndAt;
  DateTime get runClockNow => _clockSync?.nowAdjusted() ?? _clock.now();
  FocusStage get resumeStage => _resumeStage;
  List<ThoughtRecord> get thoughts => List.unmodifiable(_thoughts);

  /// Tăng 1 mỗi lần cất suy nghĩ trong phiên thành công (kể cả khi ghi âm tự
  /// dừng vì hết thời lượng). Màn tập trung theo dõi giá trị này để hiện
  /// SnackBar "Đã cất" kèm Hoàn tác 5 giây mà không đổi màn hình (#87).
  int get thoughtSavedSignal => _thoughtSavedSignal;
  int get remainingSeconds => timer.remainingSeconds;
  int get microTaskRemainingSeconds => microTaskTimer.remainingSeconds;
  double get progress => timer.progress;
  double get microTaskProgress => microTaskTimer.progress;
  bool get isMicroTaskRunning => microTaskTimer.isRunning;
  bool get timerRunning => timer.isRunning;
  bool get dndPermission => _dndPermission;
  bool get dndApplied => _dndApplied;
  bool? get alarmScheduled => _alarmScheduled;
  bool get isOffline => _isOffline;
  bool get isRecording => _isRecording;
  bool get canUndoDeletedThought => _pendingDeletedThought != null;
  bool get _usesNativeFocus =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  Future<FocusRecovery?> _safeNativeRecover() async {
    try {
      return await FocusNativeController.instance.recoverOnAppStart();
    } catch (_) {
      return null;
    }
  }
  bool get canUndoThought {
    if (_thoughts.isEmpty) return false;
    final now = _clock.now();
    final latest = _thoughts.first;
    return latest.isPendingSync &&
        !_undoneThoughtIds.contains(latest.clientThoughtId) &&
        now.isBefore(latest.undoDeadlineAt);
  }

  int get recordingAttempts => _recordingAttempts;
  String? get lastError => _lastError;
  int get segmentIndex => _segmentIndex;
  int get actualWorkSeconds => _actualWorkSeconds;
  List<SessionSegmentModel> get segments => _segments;
  SessionSegmentModel? get currentSegment =>
      _segmentIndex < _segments.length ? _segments[_segmentIndex] : null;

  bool get isActiveRun =>
      _session != null &&
      (_stage == FocusStage.active ||
          _stage == FocusStage.breakTime ||
          _stage == FocusStage.recovery ||
          _stage == FocusStage.saveFailed ||
          _stage == FocusStage.textFallback ||
          _stage == FocusStage.thoughtSaved);

  Future<void> restore({bool recoverRemoteActiveRun = false}) async {
    final generation = ++_restoreGeneration;
    await _loadThoughts();
    if (_disposed || generation != _restoreGeneration) return;
    if (_outboxWorker != null) {
      unawaited(_outboxWorker.triggerReplay());
    }
    unawaited(_flushPendingReminderReceipts());
    final nativeRecovery = _nativeRecoveryChecker != null
        ? await _nativeRecoveryChecker.recoverOnAppStart()
        : (_usesNativeFocus
            ? await _safeNativeRecover()
            : null);
    if (_disposed || generation != _restoreGeneration) return;
    final json = await _repository.loadActiveRun();
    if (_disposed || generation != _restoreGeneration) return;
    _naturalEndAt = null;
    if (json == null) {
      final nativeRunId = nativeRecovery?.runId;
      final nativeCheckInPending =
          nativeRecovery?.state == FocusRecoveryState.awaitingCheckIn ||
          nativeRecovery?.state == FocusRecoveryState.checkInExpired;
      if (recoverRemoteActiveRun && nativeRunId != null && nativeCheckInPending) {
        Map<String, dynamic>? checkIn;
        try {
          checkIn = await _fetchFinalCheckIn(nativeRunId);
        } on ApiException {
          // The native status still supports offline recovery.
        }
        if (_disposed || generation != _restoreGeneration) return;
        if (checkIn?['response_state'] == 'answered') {
          _awaitingCheckIn = false;
          _checkInExpired = false;
          _notify();
          await _recoverActiveRunFromServerOnRestore(generation);
          return;
        }
      }
      if (nativeRecovery?.state == FocusRecoveryState.checkInExpired) {
        _stage = FocusStage.ended;
        _checkInExpired = true;
        _awaitingCheckIn = false;
        _notify();
        return;
      } else if (nativeRecovery?.state == FocusRecoveryState.awaitingCheckIn) {
        final currentCheckInId = _checkIn?['checkin_id'] as String?;
        _stage = FocusStage.ended;
        _awaitingCheckIn = currentCheckInId == null ||
            !_answeredCheckInIds.contains(currentCheckInId);
        _checkInExpired = false;
        _notify();
        return;
      }
      if (_thoughts.any((thought) => thought.isPendingSync)) {
        _ensureOfflineProbe();
      }
      if (recoverRemoteActiveRun) {
        await _recoverActiveRunFromServerOnRestore(generation);
      }
      return;
    }
    try {
      _session = FocusSessionInfo.fromJson(
        Map<String, dynamic>.from(json['session'] as Map),
      );
      _serverRun = json['server_run'] as Map<String, dynamic>?;
      if (_serverRun != null) {
        _applyServerRunMetadata(_serverRun!, applyPlannedEndsAt: false);
      }
      _pendingEnd = json['pending_end'] as Map<String, dynamic>?;
      _pendingResponse = json['pending_response'] as Map<String, dynamic>?;
      _skipUndoUntil =
          DateTime.tryParse(json['skip_undo_until'] as String? ?? '');
      _scheduleSkippedCheckIn();
      if (_skipUndoUntil == null &&
          _pendingResponse?['session_outcome'] == 'skipped') {
        _skipSendTimer = Timer(Duration.zero, retryCheckInResponse);
      }
      _actualWorkSeconds = json['actual_work_seconds'] as int? ?? 0;
      final nowUtc = _clockSync?.nowAdjusted() ?? _clock.now().toUtc();
      // Android và kho cục bộ có thể ghi xong ở hai thời điểm khác nhau.
      // Mốc hết giờ và trạng thái check-in phải cùng thuộc lượt đang khôi phục.
      final currentNative = nativeRecovery?.runId == null ||
              nativeRecovery?.runId == _focusOwnerId
          ? nativeRecovery
          : null;

      if (json['stage'] == FocusStage.ended.name) {
        _stage = FocusStage.ended;
        final runEndsAt = DateTime.tryParse(json['run_ends_at'] as String? ?? '');
        _lastRunEndsAt = runEndsAt;
        if (recoverRemoteActiveRun && (_checkIn == null || canAnswerCheckIn)) {
          await refreshRunCheckIn();
          if (_disposed || generation != _restoreGeneration) return;
        }
        if (_checkIn?['response_state'] == 'answered') {
          await _restoreFocusMode();
          await _repository.clearActiveRun();
          _notify();
          return;
        }
        final isNativeExpired =
            currentNative?.state == FocusRecoveryState.checkInExpired;
        final secondsSinceEnd = runEndsAt != null
            ? nowUtc.difference(runEndsAt.toUtc()).inSeconds
            : null;
        if (isNativeExpired || (secondsSinceEnd != null && secondsSinceEnd >= 300)) {
          _checkInExpired = true;
          _awaitingCheckIn = false;
          await _flushPendingCheckInToOutboxIfAny();
          if (needsEndSync) {
            _enqueueExpiredNoResponseOutbox();
          }
          await _repository.clearActiveRun();
          await _restoreFocusMode();
        } else {
          _awaitingCheckIn = _pendingResponse == null && (_checkIn == null || canAnswerCheckIn);
          _checkInExpired = false;
          _watchCheckInDeadline();
          if (needsEndSync || hasPendingCheckInResponse) _startOfflineProbe();
        }
        _notify();
        return;
      }

      _segments = (json['segments'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(SessionSegmentModel.fromJson)
          .toList(growable: false);
      _segmentIndex = json['segment_index'] as int? ?? 0;
      final completedBefore = _segments
          .take(_segmentIndex)
          .where((segment) => segment.kind == 'work')
          .fold<int>(0, (total, segment) => total + segment.durationSeconds);
      final restoredSegment = currentSegment;
      _workSecondsCountedInCurrentSegment =
          (restoredSegment != null && restoredSegment.kind == 'work')
              ? (_actualWorkSeconds - completedBefore)
                  .clamp(0, restoredSegment.durationSeconds)
              : 0;
      final plannedEndsRaw = _serverRun?['planned_ends_at'] as String?;
      final serverPlannedEndsAt = plannedEndsRaw != null
          ? DateTime.tryParse(plannedEndsRaw)?.toUtc()
          : null;
      _runEndsAt = serverPlannedEndsAt ??
          currentNative?.endsAt ??
          DateTime.tryParse(json['run_ends_at'] as String? ?? '');
      final deadline =
          DateTime.tryParse(json['timer_deadline'] as String? ?? '');
      final duration = json['timer_duration'] as int? ?? 0;
      if (_runEndsAt == null && deadline != null) {
        final secondsAfterCurrent = _segments
            .skip(_segmentIndex + 1)
            .fold<int>(0, (total, segment) => total + segment.durationSeconds);
        _runEndsAt = deadline.add(Duration(seconds: secondsAfterCurrent));
      }

      final runEndUtc = _runEndsAt?.toUtc();
      final isNativeExpired =
          currentNative?.state == FocusRecoveryState.checkInExpired;
      final isNativeAwaiting =
          currentNative?.state == FocusRecoveryState.awaitingCheckIn;

      final bool hasRunEnded = (runEndUtc != null && !nowUtc.isBefore(runEndUtc)) ||
          isNativeExpired ||
          isNativeAwaiting;

      if (hasRunEnded) {
        final secondsSinceEnd = runEndUtc != null
            ? nowUtc.difference(runEndUtc).inSeconds
            : (isNativeExpired ? 301 : 0);

        final bool isExpired = secondsSinceEnd >= 300 || isNativeExpired;

        if (isExpired) {
          // HẾT HẠN 5 PHÚT -> Dọn dẹp phiên, tắt DND & Wakelock, không vào Check-in
          _stage = FocusStage.ended;
          _checkInExpired = true;
          _awaitingCheckIn = false;
          _dndApplied = false;
          await _flushPendingCheckInToOutboxIfAny();
          final runState = _serverRun?['run_state'] as String?;
          final serverStillRunning =
              runState == null || runState == 'running' || runState == 'paused';
          if (needsEndSync || serverStillRunning) {
            _enqueueExpiredNoResponseOutbox();
          }
          await _repository.clearActiveRun();
          await _restoreFocusMode();
          _notify();
          return;
        } else {
          // TRONG CỬA SỔ 5 PHÚT (< 300s) -> Vào Check-in UF5
          _actualWorkSeconds = _segments
              .where((segment) => segment.kind == 'work')
              .fold(0, (total, segment) => total + segment.durationSeconds);
          _segmentIndex = _segments.length;
          _stage = FocusStage.ended;
          _awaitingCheckIn = true;
          _checkInExpired = false;
          await _finishLocalRun(awaitCheckIn: true);
          _notify();
          return;
        }
      }

      _resumeStage = FocusStage.values.firstWhere(
        (stage) => stage.name == json['stage'],
        orElse: () => FocusStage.active,
      );
      if (_resumeStage == FocusStage.thoughtSaved) {
        _resumeStage = FocusStage.active;
      }
      try {
        _dndApplied = supportsDnd && await dnd.isAppliedFor(_focusOwnerId);
      } catch (_) {
        _dndApplied = false;
      }
      _dndApplyState = _dndApplied ? 'applied' : 'not_applied';
      _dndRestoreState = _dndApplied ? 'pending' : 'not_needed';
      _stage = _resumeStage;

      if (deadline != null && duration > 0) {
        final remainingMs = deadline.difference(_clock.now()).inMilliseconds;
        if (remainingMs <= 0) {
          // Segment có thể đã hết khi app đóng nhưng còn segment kế tiếp.
          // Khôi phục theo deadline tuyệt đối để timer tự chuyển tiếp.
          _stage = FocusStage.recovery;
          timer.restore(deadline, duration);
        } else {
          timer.restorePaused(deadline, duration);
          _stage = FocusStage.recovery;
        }
      }
      await _refreshDndPermission();
      _startOfflineProbe();
      _notify();
    } catch (_) {
      await _repository.clearActiveRun();
    }
  }

  Future<void> _flushPendingCheckInToOutboxIfAny() async {
    final pending = _pendingResponse;
    final checkIn = _checkIn;
    final outbox = _outboxRepository;
    if (pending == null || checkIn == null || outbox == null) return;
    final checkInId = checkIn['checkin_id'] as String?;
    if (checkInId == null || checkInId.isEmpty) return;
    _skipSendTimer?.cancel();
    _skipSendTimer = null;
    _skipUndoUntil = null;
    final clientEventId = ApiClient.stableIdempotencyKey(
      'checkin_$checkInId',
      pending.toString(),
    );
    final nowUtc = _clockSync?.nowAdjusted() ?? _clock.now().toUtc();
    await outbox.enqueueOutboxRecord(
      OutboxRecord(
        clientEventId: clientEventId,
        eventType: OutboxEventType.checkinResponse,
        targetResourceId: checkInId,
        endpoint: '/check-ins/$checkInId/response',
        httpMethod: 'PUT',
        payload: pending,
        occurredAt: nowUtc,
        holdUntil: nowUtc,
      ),
    );
    _pendingResponse = null;
    _outboxWorker?.triggerReplay();
  }

  void _enqueueExpiredNoResponseOutbox() {
    final run = _serverRun;
    final repo = _outboxRepository;
    if (run == null || repo == null) return;
    final runId = run['run_id'] as String?;
    if (runId == null) return;

    final nowUtc = _clockSync?.nowAdjusted() ?? _clock.now().toUtc();
    final clientEventId = (_pendingEnd?['event_id'] as String?) ??
        ApiClient.newIdempotencyKey('end');
    final endedAt = _pendingEnd?['ended_at'] as String? ??
        (_runEndsAt?.toUtc() ?? nowUtc).toIso8601String();
    final totalWork = _actualWorkSeconds > 0
        ? _actualWorkSeconds
        : _segments
            .where((segment) => segment.kind == 'work')
            .fold<int>(0, (total, segment) => total + segment.durationSeconds);

    final payload = _pendingEnd ??
        {
          'device_id': run['device_id'] ?? 'device_offline',
          'expected_run_revision': run['run_revision'] ?? 1,
          'event_id': clientEventId,
          'ended_at': endedAt,
          'end_reason': 'timer_elapsed',
          'work_elapsed_seconds': totalWork,
          'rest_elapsed_seconds': 0,
        };

    final record = OutboxRecord(
      clientEventId: clientEventId,
      eventType: OutboxEventType.runEventBatch,
      targetResourceId: runId,
      endpoint: '/runs/$runId/end',
      httpMethod: 'POST',
      payload: payload,
      occurredAt: nowUtc,
      holdUntil: nowUtc,
    );
    unawaited(repo.enqueueOutboxRecord(record));
    _outboxWorker?.triggerReplay();
  }

  /// Đi từ Trang chủ, Lịch và thông báo đều xem cùng một bước chuẩn bị.
  /// Mở màn này chưa bắt đầu tính giờ hay gửi yêu cầu chạy phiên.
  Future<void> previewSession(FocusSessionInfo session) async {
    if (isActiveRun || hasUnfinishedServerRun || _runCommandBusy) return;
    final now = _clock.now();
    final inWindow = !now.isBefore(session.scheduledStart.subtract(warmupLeadTime));
    await startSession(session, skipReminder: inWindow);
    if (_disposed ||
        _session?.sessionId != session.sessionId ||
        _stage != FocusStage.ready ||
        !inWindow) {
      return;
    }
    if (session.microTaskText.trim().isNotEmpty &&
        !now.isAfter(session.scheduledStart.add(warmupLeadTime))) {
      showMicroTask();
    }
  }

  Future<void> startSession(
    FocusSessionInfo session, {
    bool continueImmediately = false,
    bool skipReminder = false,
  }) async {
    if (isActiveRun || hasUnfinishedServerRun || _runCommandBusy) return;
    _restoreGeneration++;
    _handoffFromRunId = continueImmediately ? _focusOwnerId : null;
    _naturalEndAt = null;
    _checkInExpiryTicker?.cancel();
    _checkInExpiryTicker = null;
    _lastRunEndsAt = null;
    unawaited(stopVoicePlayback().catchError((_) {}));
    microTaskTimer.stop();
    _checkInDeadline?.cancel();
    _serverRun = null;
    _startRequest = null;
    _clearRunError(clearBlockingRun: true);
    _awaitingCheckIn = false;
    _checkInExpired = false;
    _session = session;
    _runEndsAt = null;
    _segments = session.effectiveSegments
        .where((segment) => segment.durationSeconds > 0)
        .toList(growable: false);
    _segmentIndex = 0;
    _actualWorkSeconds = 0;
    _workSecondsCountedInCurrentSegment = 0;
    final initialStage = skipReminder ? FocusStage.ready : FocusStage.reminder;
    _stage = initialStage;
    _resumeStage = initialStage;
    _recordingAttempts = 0;
    recorder.resetFailures();
    _lastError = null;
    _alarmScheduled = null;
    if (!continueImmediately) {
      _dndApplyState = 'not_applied';
      _dndRestoreState = 'not_needed';
    }
    await _refreshDndPermission();
    _notify();
  }

  void showLockPreview() => _setStage(FocusStage.lockPreview);
  static const warmupLeadTime = Duration(minutes: 15);

  bool get canStartMicroTask {
    final current = session;
    return current != null &&
        !runCommandBusy &&
        (stage == FocusStage.ready ||
            stage == FocusStage.reminder ||
            stage == FocusStage.microTask) &&
        runErrorCode != 'START_REQUIRES_REPLAN' &&
        !_clock.now().isBefore(current.scheduledStart.subtract(warmupLeadTime));
  }

  void showMicroTask() {
    if (!canStartMicroTask) return;
    _setStage(FocusStage.microTask);
  }

  bool _microTaskElapsedReady = false;

  bool consumeMicroTaskElapsedReady() {
    if (!_microTaskElapsedReady) return false;
    _microTaskElapsedReady = false;
    return true;
  }

  void skipMicroTask() {
    _microTaskElapsedReady = false;
    microTaskTimer.stop();
    _setStage(FocusStage.ready);
  }

  void returnToActive() => _setStage(FocusStage.active);

  void continueFromMicroTask() {
    if (stage != FocusStage.microTask ||
        isMicroTaskRunning ||
        !canStartMicroTask) {
      return;
    }
    _microTaskElapsedReady = false;
    microTaskTimer.start(2 * 60);
    _notify();
  }

  void _onMicroTaskElapsed() {
    if (_stage != FocusStage.microTask) {
      return;
    }
    _stage = FocusStage.ready;
    _microTaskElapsedReady = true;
    _notify();
  }

  /// Báº¯t Ä‘áº§u phiÃªn táº­p trung vá»›i cÆ¡ cháº¿ kiá»ƒm tra Feasibility Grace Window cá»§a A12.1:
  /// Náº¿u Ä‘áº¿n trÆ°á»›c hoáº·c trá»… trong vÃ²ng 15 phÃºt (<= 15m), cho phÃ©p báº¯t Ä‘áº§u phiÃªn bÃ¬nh thÆ°á»ng.
  /// Náº¿u trá»… quÃ¡ 15 phÃºt (> 15m), chuyá»ƒn sang tráº¡ng thÃ¡i lateStart Ä‘á»ƒ ngÆ°á»i dÃ¹ng xÃ¡c nháº­n.
  Future<void> startRun() async {
    _microTaskElapsedReady = false;
    final session = _session;
    if (session == null) return;
    final now = _clock.now();
    final graceDeadline =
        session.scheduledStart.add(const Duration(minutes: 15));
    if (now.isAfter(graceDeadline)) {
      _setStage(FocusStage.lateStart);
      return;
    }
    await _beginRun(now);
  }

  Future<void> startLateRun() async => _beginRun(_clock.now());

  Future<void> _beginRun(DateTime requestedAt) async {
    final session = _session;
    if (session == null || _runCommandBusy || isActiveRun) return;
    _restoreGeneration++;
    _runCommandBusy = true;
    _clearRunError(clearBlockingRun: true);
    _notify();
    try {
      final device = await _getDeviceId();
      final request = _startRequest ??= {
        'device_id': device,
        'expected_schedule_revision': session.scheduleRevision,
        // TN-07: giữ đúng thời điểm chạm, kể cả khi đọc ID thiết bị chậm.
        'requested_start_at': requestedAt.toUtc().toIso8601String(),
      };
      try {
        _serverRun = await _api.postData(
          '/sessions/${session.sessionId}/start',
          data: request,
          idempotencyKey: ApiClient.stableIdempotencyKey(
              'start_${session.sessionId}', request.toString()),
        );
        if (_serverRun != null) {
          _applyServerRunMetadata(_serverRun!);
        }
      } on ApiException catch (error) {
        if (error.code == 'ACTIVE_RUN_EXISTS') {
          try {
            final activeRunData = await _api.getOptionalData('/runs/active');
            if (activeRunData != null) {
              if (activeRunData['session_id'] == session.sessionId) {
                await _adoptActiveRunData(
                  activeRunData,
                  preserveCurrentSession: true,
                );
                return;
              }
              if (activeRunData['run_id'] is String) {
                _blockingActiveRun = activeRunData;
              }
            }
          } catch (_) {
            // Nếu gọi active run thất bại, giữ nguyên xử lý lỗi cũ
          }
        }
        if (error.statusCode != null) {
          _startRequest = null;
          rethrow;
        }
        // Lỗi kết nối ngoại tuyến: Khóa chính sách offline_start_supported = false
        // Kiểm tra xem đã có receipt server_run từ trước hay chưa
        if (_serverRun == null) {
          _isOffline = true;
          throw const ApiException(
            'Cần có kết nối mạng để bắt đầu phiên tập trung.',
            code: 'OFFLINE_START_NOT_SUPPORTED',
          );
        }
        _isOffline = true;
        _runError =
            'Phiên đang chạy trên thiết bị. Chưa xác nhận được với máy chủ.';
        _runErrorCode = 'OFFLINE_SYNC_PENDING';
      }
      await _beginLocalRun();
    } on ApiException catch (error) {
      _startRequiresReplan = error.code == 'START_REQUIRES_REPLAN';
      _runError = error.message;
      _runErrorCode = _codeForApiError(error);
    } finally {
      _runCommandBusy = false;
      _notify();
    }
  }

  void _applyServerRunMetadata(
    Map<String, dynamic> run, {
    bool applyPlannedEndsAt = true,
  }) {
    if (applyPlannedEndsAt && run['planned_ends_at'] is String) {
      final parsed = DateTime.tryParse(run['planned_ends_at'] as String);
      if (parsed != null) {
        _runEndsAt = parsed.toUtc();
      }
    }
    final settingsSnapshot = run['settings_snapshot'];
    final snapSession =
        settingsSnapshot is Map ? settingsSnapshot['session'] : null;
    if (snapSession is Map && _session != null) {
      final title = (snapSession['title'] as String?)?.trim();
      final sessionGoal = (snapSession['session_goal'] as String?)?.trim();
      final expectedOutput =
          (snapSession['expected_output'] as String?)?.trim();
      final microTaskText = (snapSession['micro_task_text'] as String?)?.trim();
      final microTaskSeconds =
          (snapSession['micro_task_seconds'] as num?)?.toInt();
      final scheduleRev = (snapSession['schedule_revision'] as num?)?.toInt();
      _session = _session!.copyWith(
        stepTitle: (_session!.stepTitle == 'Bước hiện tại' &&
                title != null &&
                title.isNotEmpty)
            ? title
            : null,
        sessionGoal:
            (sessionGoal != null && sessionGoal.isNotEmpty) ? sessionGoal : null,
        expectedOutput: (expectedOutput != null && expectedOutput.isNotEmpty)
            ? expectedOutput
            : null,
        microTaskText: (microTaskText != null && microTaskText.isNotEmpty)
            ? microTaskText
            : null,
        microTaskSeconds: microTaskSeconds,
        scheduleRevision: scheduleRev,
      );
    }
  }

  Future<void> _beginLocalRun({
    bool preserveSegmentIndex = false,
    int alreadyCountedWorkSeconds = 0,
  }) async {
    _lastError = null;
    await _refreshDndPermission();
    final startIndex = preserveSegmentIndex ? _segmentIndex : _firstWorkIndex;
    final phases = [
      for (final segment in _segments.skip(startIndex))
        FocusPhase(kind: segment.kind, durationSeconds: segment.durationSeconds),
    ];
    final previousRunId = _handoffFromRunId;
    _handoffFromRunId = null;
    final totalSeconds = _segments
        .skip(startIndex)
        .fold<int>(0, (total, segment) => total + segment.durationSeconds);
    final serverPlannedEndsAt = _runEndsAt;
    Duration computeEffectiveDuration() {
      final remainingFromServer = serverPlannedEndsAt != null
          ? serverPlannedEndsAt.difference(_clock.now())
          : Duration(seconds: totalSeconds);
      return remainingFromServer > Duration.zero
          ? remainingFromServer
          : Duration(seconds: totalSeconds);
    }

    if (_usesNativeFocus && _session != null) {
      unawaited(
        AlarmService.instance
            .cancelPreSessionRemindersFor(_session!.sessionId)
            .catchError((_) {}),
      );
      _runEndsAt ??= _clock.now().add(Duration(seconds: totalSeconds));
      try {
        try {
          await AlarmService.instance.requestPermissions();
        } catch (_) {
          // Timer vẫn chạy nếu alarm permission chưa được cấp.
        }
        final effectiveDuration = computeEffectiveDuration();
        final FocusStartResult result;
        if (previousRunId != null && previousRunId != _focusOwnerId) {
          result = await FocusNativeController.instance.continueToNextRun(
            previousRunId: previousRunId,
            runId: _focusOwnerId!,
            duration: effectiveDuration,
            deadline: serverPlannedEndsAt,
            stepTitle: _session!.stepTitle,
            phases: phases,
          );
        } else {
          result = await FocusNativeController.instance.start(
            runId: _focusOwnerId!,
            duration: effectiveDuration,
            deadline: serverPlannedEndsAt,
            stepTitle: _session!.stepTitle,
            phases: phases,
          );
        }
        _runEndsAt = serverPlannedEndsAt ?? result.endsAt;
        _dndApplied = result.dndApplied;
        _dndApplyState = _dndApplied ? 'applied' : 'not_applied';
        _dndRestoreState = _dndApplied ? 'pending' : 'not_needed';
        _alarmScheduled = result.alarmScheduled;
      } catch (_) {
        _dndApplied = false;
        _dndApplyState = 'failed';
        _alarmScheduled = false;
      }
    } else {
      _runEndsAt = serverPlannedEndsAt ??
          _clock.now().add(Duration(seconds: totalSeconds));
      _dndApplied = false;
      try {
        await WakelockPlus.enable();
      } catch (_) {
        // The timer remains usable if a device does not support wakelock.
      }
    }
    _segmentIndex = preserveSegmentIndex && _segments.isNotEmpty
        ? _segmentIndex.clamp(0, _segments.length - 1)
        : _firstWorkIndex;
    await _startCurrentSegment(
      alreadyCountedWorkSeconds: alreadyCountedWorkSeconds,
    );
    _startOfflineProbe();
    _reportDeviceState();
    await _persistRun();
    if (_serverRun != null &&
        _session != null &&
        (_usesNativeFocus || kIsWeb || _voicePlayback != null)) {
      unawaited(
        voicePlayback
            .prefetchCheckInPrompt(
              kind: 'final',
              isFinalSessionOfStep: _session!.isLastSessionOfStep,
              expectedOutput: _session!.expectedOutput,
            )
            .catchError((_) => false),
      );
    }
    _notify();
  }

  int get _firstWorkIndex {
    final first = _segments.indexWhere((segment) => segment.kind == 'work');
    return first < 0 ? 0 : first;
  }

  Future<void> _startCurrentSegment({
    int alreadyCountedWorkSeconds = 0,
  }) async {
    _workSecondsCountedInCurrentSegment = alreadyCountedWorkSeconds;
    final segment = currentSegment;
    if (segment == null) {
      await _finishLocalRun();
      return;
    }
    _setStage(
        segment.kind == 'rest' ? FocusStage.breakTime : FocusStage.active);
    final secondsAfterCurrent = _segments
        .skip(_segmentIndex + 1)
        .fold<int>(0, (total, item) => total + item.durationSeconds);
    final segmentDeadline = _runEndsAt?.subtract(
      Duration(seconds: secondsAfterCurrent),
    );
    timer.start(segment.durationSeconds, deadline: segmentDeadline);
    await _persistRun();
  }

  void _onSegmentElapsed() {
    unawaited(_advanceSegment());
  }

  Future<void> _advanceSegment() async {
    if (!isActiveRun) return;
    final segment = currentSegment;
    if (segment != null && segment.kind == 'work') {
      // Chá»‰ cá»™ng dá»“n thá»i gian cá»§a cÃ¡c segment loáº¡i work vÃ o actualWorkSeconds
      // Micro-task 2 phÃºt vÃ  thá»i gian nghá»‰ (rest) hoÃ n toÃ n khÃ´ng Ä‘Æ°á»£c tÃ­nh.
      final remainingToAdd = math.max(
        0,
        segment.durationSeconds - _workSecondsCountedInCurrentSegment,
      );
      _actualWorkSeconds += remainingToAdd;
    }
    _workSecondsCountedInCurrentSegment = 0;
    _segmentIndex++;
    if (_segmentIndex >= _segments.length) {
      await _finishLocalRun(awaitCheckIn: true);
      return;
    }
    final nextSegment = currentSegment;
    if (_isRecording && nextSegment?.kind == 'rest') {
      if (_usesNativeFocus) {
        await stopAndSaveThought();
      } else {
        _stopFocusSilenceWatch();
        try {
          await recorder.cancel();
        } catch (_) {}
        _isRecording = false;
      }
      if (!isActiveRun) return;
    }
    await _startCurrentSegment();
  }

  Future<void> _finishLocalRun({
    bool awaitCheckIn = false,
    DateTime? endedAtOverride,
    String? endReasonOverride,
  }) async {
    final restElapsed = _segments
            .take(_segmentIndex)
            .where((segment) => segment.kind == 'rest')
            .fold<int>(0, (total, segment) => total + segment.durationSeconds) +
        (currentSegment?.kind == 'rest' ? timer.elapsedSeconds : 0);
    timer.stop();
    _stopOfflineProbe();
    _cancelPendingFocusStart();
    if (_isRecording) {
      _stopFocusSilenceWatch();
      // Waiting for check-in keeps DND active, but only a timer expiry
      // should finalize an unfinished thought automatically.
      if (awaitCheckIn && endReasonOverride != 'user_stopped' && _usesNativeFocus) {
        try {
          final saved = await recorder.stopAndFinalize();
          await _saveFinalizedRecording(saved);
        } catch (error) {
          _lastError = error.toString();
        } finally {
          _isRecording = false;
        }
      } else {
        try {
          await recorder.cancel();
        } catch (_) {
        } finally {
          _isRecording = false;
        }
      }
    }
    _stage = FocusStage.ended;
    // Khôi phục phiên muộn không tạo ra một lần hết giờ mới. Báo cho
    // màn đang mở ngay, không chờ đồng bộ /end và tải check-in.
    _naturalEndAt = awaitCheckIn && endReasonOverride != 'user_stopped'
        ? endedAtOverride ?? _runEndsAt ?? runClockNow
        : null;
    if (_naturalEndAt != null) _notify();
    var preserveCheckIn = awaitCheckIn;
    if (awaitCheckIn && endReasonOverride == 'user_stopped' && _usesNativeFocus) {
      final owner = _focusOwnerId;
      try {
        preserveCheckIn = owner != null &&
            await FocusNativeController.instance.beginEarlyCheckIn(
              runId: owner,
              endedAt: endedAtOverride ?? _clock.now(),
            );
      } catch (_) {
        preserveCheckIn = false;
      }
    }
    await _restoreFocusMode(preserveCheckIn: preserveCheckIn);
    final nowUtc = (_clockSync?.nowAdjusted() ?? _clock.now().toUtc()).toUtc();
    var endedAt = endedAtOverride ??
        (awaitCheckIn ? _runEndsAt ?? _clock.now() : _clock.now());
    if (endedAt.toUtc().isAfter(nowUtc)) {
      endedAt = nowUtc;
    }
    final startedAt =
        DateTime.tryParse(_serverRun?['started_at'] as String? ?? '')?.toUtc();
    if (startedAt != null && endedAt.toUtc().isBefore(startedAt)) {
      endedAt = startedAt;
    }
    _lastRunEndsAt = awaitCheckIn ? endedAt : null;
    _runEndsAt = null;
    // Káº¿t thÃºc Ä‘áº¿m giá» cá»¥c bá»™ KHÃ”NG tá»± Ä‘á»™ng Ä‘Ã¡nh dáº¥u hoÃ n thÃ nh Session/Step/Task (UF5).
    final run = _serverRun;
    if (run != null) {
      final serverWork = (run['work_elapsed_seconds'] as num?)?.toInt() ?? 0;
      final serverRest = (run['rest_elapsed_seconds'] as num?)?.toInt() ?? 0;
      final device = (run['device_id'] as String?) ?? await _getDeviceId();
      _pendingEnd = {
        'device_id': device,
        'expected_run_revision': (run['run_revision'] as num?)?.toInt() ?? 1,
        'event_id': ApiClient.newIdempotencyKey('end'),
        'ended_at': endedAt.toUtc().toIso8601String(),
        'end_reason':
            endReasonOverride ?? (awaitCheckIn ? 'timer_elapsed' : 'user_stopped'),
        'work_elapsed_seconds': math.max(_actualWorkSeconds, serverWork),
        'rest_elapsed_seconds': math.max(restElapsed, serverRest),
      };
      await _persistRun();
      await syncRunEnd();
    } else if (!(awaitCheckIn && _usesNativeFocus)) {
      await _repository.clearActiveRun();
    }
    if (awaitCheckIn && _pendingResponse == null) {
      _watchCheckInDeadline();
    }
    if (_thoughts.any((thought) => thought.isPendingSync)) {
      _ensureOfflineProbe();
    }
    _reportDeviceState();
    _notify();
  }

  Future<void> syncRunEnd() async {
    final pending = _pendingEnd;
    if (pending == null || _runCommandBusy) return;
    _runCommandBusy = true;
    _clearRunError();
    _notify();
    try {
      final runId = _serverRun!['run_id'] as String;
      try {
        _serverRun = await _api.postData(
          '/runs/$runId/end',
          data: pending,
          idempotencyKey: pending['event_id'] as String,
        );
      } on ApiException catch (error) {
        if (error.code == 'DEVICE_CONFLICT' ||
            error.code == 'REVISION_CONFLICT' ||
            error.code == 'INVALID_RUN_STATE') {
          final activeRunData = await _api.getOptionalData('/runs/active');
          if (activeRunData != null && activeRunData['run_id'] == runId) {
            await _adoptServerDeviceId(activeRunData);
            _serverRun = activeRunData;
            final updatedPending = <String, dynamic>{
              ...pending,
              if (activeRunData['device_id'] is String)
                'device_id': activeRunData['device_id'],
              if (activeRunData['run_revision'] is int)
                'expected_run_revision': activeRunData['run_revision'],
            };
            _pendingEnd = updatedPending;
            _serverRun = await _api.postData(
              '/runs/$runId/end',
              data: updatedPending,
              idempotencyKey: updatedPending['event_id'] as String,
            );
          } else {
            final latestRun = await _api.getOptionalData('/runs/$runId');
            final latestState = latestRun?['run_state'] as String?;
            if (latestRun != null &&
                latestRun['run_id'] == runId &&
                latestState != 'running' &&
                latestState != 'paused') {
              await _adoptServerDeviceId(latestRun);
              _serverRun = latestRun;
            } else {
              rethrow;
            }
          }
        } else {
          rethrow;
        }
      }
      _pendingEnd = null;
      _scheduleSyncRevision++;
      await _persistRun();
      _watchCheckInDeadline();
    } on ApiException catch (error) {
      _runError = error.message;
      _runErrorCode = _codeForApiError(error);
      if (error.statusCode == null) _ensureOfflineProbe();
    } finally {
      _runCommandBusy = false;
      _notify();
    }
    if (!needsEndSync) await refreshRunCheckIn();
  }

  Future<void> restAfterCheckIn() async {
    if ((_stage != FocusStage.ended && _handoffFromRunId == null) ||
        _runCommandBusy) {
      return;
    }
    _stage = FocusStage.ended;
    _checkInDeadline?.cancel();
    _checkInExpiryTicker?.cancel();
    _checkInExpiryTicker = null;
    if (!hasOpenCheckIn &&
        !missedCheckIn &&
        !needsEndSync &&
        !hasPendingCheckInResponse) {
      _awaitingCheckIn = false;
      _checkInExpired = false;
    }
    await _restoreFocusMode();
    _notify();
  }

  DateTime? _effectiveCheckInDeadline() {
    final raw = _serverRun?['checkin_timeout_at'] as String?;
    final serverDeadline = raw == null ? null : DateTime.tryParse(raw)?.toLocal();
    if (serverDeadline != null) return serverDeadline;
    return _lastRunEndsAt?.add(FocusNativeController.checkInDndTimeout);
  }

  void _watchCheckInDeadline() {
    _checkInDeadline?.cancel();
    _checkInExpiryTicker?.cancel();
    _checkInExpiryTicker = null;
    if (_disposed || _stage != FocusStage.ended ||
        (!hasOpenCheckIn && !_awaitingCheckIn && !needsEndSync)) {
      return;
    }
    final deadline = _effectiveCheckInDeadline();
    if (deadline == null) return;
    final remaining = deadline.difference(_clock.now());
    if (remaining <= Duration.zero) {
      unawaited(checkCheckInExpiry());
      return;
    }
    _checkInDeadline = Timer(
      remaining + const Duration(seconds: 1),
      () => unawaited(checkCheckInExpiry()),
    );
    _checkInExpiryTicker = Timer.periodic(
      const Duration(seconds: 15),
      (_) => unawaited(checkCheckInExpiry()),
    );
  }

  /// Kiểm tra quá hạn Check-in (ended_at + 300s) khi app đang mở ở màn Check-in:
  /// giải phóng DND + Wakelock và ghi nhận `no_response` (KHÔNG tự hoàn thành).
  Future<bool> checkCheckInExpiry() async {
    if (_disposed || _stage != FocusStage.ended) return false;
    var expired = false;
    final ownerId = _focusOwnerId;
    if (_usesNativeFocus && ownerId != null) {
      try {
        expired = await FocusNativeController.instance.releaseIfCheckInExpired(
          runId: ownerId,
          now: _clock.now(),
        );
      } catch (_) {}
    }
    final deadline = _effectiveCheckInDeadline();
    if (!expired && deadline != null && !_clock.now().isBefore(deadline)) {
      expired = true;
    }
    if (!expired || _disposed) return false;

    _checkInDeadline?.cancel();
    _checkInExpiryTicker?.cancel();
    _checkInExpiryTicker = null;
    _checkInExpired = true;
    _awaitingCheckIn = false;
    _dndApplied = false;

    if (!needsEndSync && _serverRun != null) {
      await refreshRunCheckIn();
    }
    if (_disposed) return true;

    final run = _serverRun;
    if (run != null && hasOpenCheckIn) {
      final checkIn = Map<String, dynamic>.from(run['check_in'] as Map);
      checkIn['response_state'] = 'no_respond';
      checkIn['status'] = 'no_response';
      _serverRun = {...run, 'check_in': checkIn};
    }
    if (needsEndSync) {
      _enqueueExpiredNoResponseOutbox();
    }
    await _restoreFocusMode();
    await _repository.clearActiveRun();
    _notify();
    return true;
  }

  Future<Map<String, dynamic>?> _fetchFinalCheckIn(String runId) async {
    final result = await _api.getData(
      '/runs/${Uri.encodeComponent(runId)}/check-ins',
      queryParameters: const {'kind': 'final'},
    );
    return (result['items'] as List?)
        ?.whereType<Map<String, dynamic>>()
        .lastOrNull;
  }

  Future<void> refreshRunCheckIn() async {
    final run = _serverRun;
    final id = run?['run_id'] as String?;
    if (id == null ||
        _stage != FocusStage.ended ||
        needsEndSync ||
        _runCommandBusy) return;
    try {
      final checkIn = await _fetchFinalCheckIn(id);
      if (_disposed || !identical(_serverRun, run) || _runCommandBusy) return;
      if (checkIn == null) return;
      final fetchedId = checkIn['checkin_id'] as String?;
      final fetchedState = checkIn['response_state'] as String?;
      if (fetchedId != null &&
          _answeredCheckInIds.contains(fetchedId) &&
          (fetchedState == 'open' || fetchedState == 'no_respond')) {
        return;
      }
      _serverRun = {...run!, 'check_in': checkIn};
      if (!hasOpenCheckIn) _checkInDeadline?.cancel();
      if (canAnswerCheckIn) {
        await _persistRun();
      } else {
        _awaitingCheckIn = false;
        _checkInExpired = false;
        _pendingResponse = null;
        await _restoreFocusMode();
        await _repository.clearActiveRun();
      }
      _notify();
    } on ApiException {
      // Keep the check-in received when ending the run if refresh fails.
    }
  }

  Future<void> retryCheckInResponse() async {
    final pending = _pendingResponse;
    if (pending == null || canUndoSkip) return;
    await answerCheckIn(
      pending['session_outcome'] as String,
      skipScope: pending['skip_scope'] as String?,
      remainingNote: pending['remaining_note'] as String?,
      stepCompleted: pending['step_completed'] as bool?,
    );
  }

  Future<void> answerCheckIn(
    String outcome, {
    String? skipScope,
    String? remainingNote,
    bool? stepCompleted,
  }) async {
    final checkIn = _checkIn;
    if (checkIn == null || !canAnswerCheckIn || _runCommandBusy || canUndoSkip)
      return;
    if (outcome == 'skipped' && (skipScope == null || skipScope.isEmpty)) {
      _runError = 'Hãy chọn phạm vi bỏ qua cho phiên này.';
      _runErrorCode = 'VALIDATION_ERROR';
      _notify();
      return;
    }
    _skipUndoUntil = null;
    _checkInExpiryTicker?.cancel();
    _checkInExpiryTicker = null;
    _runCommandBusy = true;
    _clearRunError();
    _notify();
    final effectiveSkipScope = outcome == 'skipped' ? skipScope : null;
    final respondedAt = _clockSync?.nowAdjustedIso() ??
        _clock.now().toUtc().toIso8601String();
    final pending = _pendingResponse ??= {
      'expected_response_revision': checkIn['response_revision'],
      'responded_at': respondedAt,
      'session_outcome': outcome,
      if (effectiveSkipScope != null) 'skip_scope': effectiveSkipScope,
      if (stepCompleted != null) 'step_completed': stepCompleted,
      if (remainingNote?.trim().isNotEmpty == true)
        'remaining_note': remainingNote!.trim(),
    };
    Future<void> completeAnswered(Map<String, dynamic> checkInState) async {
      if (effectiveSkipScope != null && checkInState['skip_scope'] == null) {
        checkInState = {...checkInState, 'skip_scope': effectiveSkipScope};
      }
      final answeredId = checkIn['checkin_id'] as String?;
      if (answeredId != null && answeredId.isNotEmpty) {
        _answeredCheckInIds.add(answeredId);
      }
      _serverRun = {..._serverRun!, 'check_in': checkInState};
      _checkInDeadline?.cancel();
      _pendingResponse = null;
      _awaitingCheckIn = false;
      _checkInExpired = false;
      _scheduleSyncRevision++;
      await _repository.clearActiveRun();
      _onStreakInvalidated?.call();
      if (effectiveSkipScope == 'skip_step' || stepCompleted == true) {
        unawaited(PreSessionReminderSync.instance.sync(api: _api));
      }
    }

    try {
      // Kết quả cuối phiên đã được xác nhận, kể cả khi chưa chọn việc tiếp theo.
      await Future.wait([_restoreFocusMode(), _persistRun()]);
      final response = await _api.putData(
        '/check-ins/${checkIn['checkin_id']}/response',
        data: pending,
        idempotencyKey: ApiClient.stableIdempotencyKey(
            'checkin_${checkIn['checkin_id']}', pending.toString()),
      );
      final updatedCheckIn = Map<String, dynamic>.from(response);
      updatedCheckIn['response_state'] ??= 'answered';
      updatedCheckIn['session_outcome'] ??= outcome;
      await completeAnswered(updatedCheckIn);
    } on ApiException catch (error) {
      if (error.statusCode == null && _outboxRepository != null) {
        final clientEventId = ApiClient.stableIdempotencyKey(
            'checkin_${checkIn['checkin_id']}', pending.toString());
        await _outboxRepository.enqueueOutboxRecord(
          OutboxRecord(
            clientEventId: clientEventId,
            eventType: OutboxEventType.checkinResponse,
            targetResourceId: checkIn['checkin_id'] as String?,
            endpoint: '/check-ins/${checkIn['checkin_id']}/response',
            httpMethod: 'PUT',
            payload: pending,
            occurredAt: _clock.now(),
            holdUntil: _clock.now(),
          ),
          holdDuration: Duration.zero,
        );
        await completeAnswered({
          ...checkIn,
          'response_state': 'answered',
          'session_outcome': outcome,
        });
        unawaited(_outboxWorker?.triggerReplay());
      } else {
        final status = error.statusCode;
        if (status != null &&
            status >= 400 &&
            status < 500 &&
            status != 401 &&
            status != 408 &&
            status != 429) {
          _pendingResponse = null;
          await _persistRun();
        }
        _runError = error.message;
        _runErrorCode = _codeForApiError(error);
        if (_pendingResponse != null) _ensureOfflineProbe();
      }
    } finally {
      _runCommandBusy = false;
      _notify();
    }
    if (_runError == null &&
        outcome == 'completed' &&
        _actualWorkSeconds >= 120) {
      _onFocusRecorded?.call(_actualWorkSeconds);
    }
    if (_runError != null) await refreshRunCheckIn();
  }

  /// Hiệu chỉnh thời gian làm thực tế cho phiên đã chạy (`POST /runs/{run_id}/actual-corrections`).
  Future<bool> submitActualCorrection({
    required int correctedWorkMinutes,
    required String reason,
  }) async {
    final runId = serverRunId;
    final trimmedReason = reason.trim();
    if (runId == null ||
        correctedWorkMinutes < 0 ||
        trimmedReason.isEmpty ||
        _runCommandBusy) {
      return false;
    }
    _runCommandBusy = true;
    _clearRunError();
    _notify();
    try {
      final initialRevision = (_serverRun?['run_revision'] as int?) ?? 1;
      final selfReportSeconds = correctedWorkMinutes * 60;

      Future<Map<String, dynamic>> sendCorrection(int revision) {
        final payload = {
          'expected_run_revision': revision,
          'self_report_work_seconds': selfReportSeconds,
          'reason': trimmedReason,
          'occurred_at': _clock.now().toUtc().toIso8601String(),
        };
        return _api.postData(
          '/runs/${Uri.encodeComponent(runId)}/actual-corrections',
          data: payload,
          idempotencyKey: ApiClient.stableIdempotencyKey(
            'actual_correction_$runId',
            '$revision:$selfReportSeconds:$trimmedReason',
          ),
        );
      }

      late final Map<String, dynamic> response;
      try {
        response = await sendCorrection(initialRevision);
      } on ApiException catch (error) {
        final serverRev = error.currentRevisions['run_revision'];
        if (error.statusCode == 409 &&
            error.isRevisionConflict &&
            serverRev != null &&
            serverRev != initialRevision) {
          if (_serverRun != null) {
            _serverRun = {..._serverRun!, 'run_revision': serverRev};
          }
          response = await sendCorrection(serverRev);
        } else {
          rethrow;
        }
      }
      _actualWorkSeconds =
          (response['actual_work_seconds'] as int?) ?? selfReportSeconds;
      if (_serverRun != null && response['run_revision'] is int) {
        _serverRun = {
          ..._serverRun!,
          'run_revision': response['run_revision'],
        };
      }
      await _persistRun();
      _onStreakInvalidated?.call();
      return true;
    } on ApiException catch (error) {
      _runError = error.message;
      _runErrorCode = _codeForApiError(error);
      return false;
    } finally {
      _runCommandBusy = false;
      _notify();
    }
  }

  /// Đồng bộ danh sách nhắc nhở phiên sắp tới từ máy chủ (`GET /reminders`).
  Future<void> syncUpcomingReminders({int? scheduleRevision}) async {
    if (_disposed) return;
    try {
      final deviceId = await _getDeviceId();
      final items = await _reminderApi.fetchUpcoming(
        deviceId: deviceId,
        scheduleRevision: scheduleRevision,
      );
      if (_disposed) return;
      _upcomingReminders = items;
      _notify();
    } catch (_) {
      // Bỏ qua khi ngoại tuyến để không làm gián đoạn phiên tập trung.
    }
  }

  /// Ghi nhận trạng thái phát nhắc nhở (`POST /reminders/{id}/receipt`).
  ///
  /// Tự chống gửi trùng trong phiên bằng key idempotency ổn định và đẩy vào
  /// hàng đợi bền vững (Outbox hoặc SharedPreferences fallback) khi ngoại tuyến
  /// hoặc lỗi tạm thời để không chặn điều hướng.
  Future<bool> reportReminderReceipt({
    required String reminderId,
    required int scheduleRevision,
    required String deliveryState,
    DateTime? occurredAt,
    String? userAction,
  }) async {
    final trimmedReminderId = reminderId.trim();
    if (_disposed || trimmedReminderId.isEmpty || scheduleRevision < 1) {
      return false;
    }

    final deviceId = await _getDeviceId();
    if (_disposed) {
      return false;
    }

    final occurred = (occurredAt ?? _clock.now()).toUtc();
    final rawAction = userAction?.trim();
    final normalizedAction =
        (rawAction != null && rawAction.isNotEmpty) ? rawAction : null;
    final idempotencyKey = ReminderApi.receiptIdempotencyKey(
      reminderId: trimmedReminderId,
      deviceId: deviceId,
      scheduleRevision: scheduleRevision,
      deliveryState: deliveryState,
      userAction: normalizedAction,
    );

    if (_sentReminderReceiptKeys.contains(idempotencyKey)) {
      return true;
    }
    if (_inFlightReminderReceiptKeys.contains(idempotencyKey)) {
      return false;
    }

    _inFlightReminderReceiptKeys.add(idempotencyKey);
    try {
      await _reminderApi.reportReceipt(
        reminderId: trimmedReminderId,
        deviceId: deviceId,
        scheduleRevision: scheduleRevision,
        deliveryState: deliveryState,
        occurredAt: occurred,
        userAction: normalizedAction,
      );
      _sentReminderReceiptKeys.add(idempotencyKey);
      await _removePendingReminderReceiptFallback(idempotencyKey);
      return true;
    } on ApiException catch (error) {
      final status = error.statusCode;
      final isTransient = status == null ||
          status == 408 ||
          status == 429 ||
          status >= 500;
      if (isTransient) {
        await _enqueuePendingReminderReceipt(
          idempotencyKey: idempotencyKey,
          reminderId: trimmedReminderId,
          deviceId: deviceId,
          scheduleRevision: scheduleRevision,
          deliveryState: deliveryState,
          occurredAt: occurred,
          userAction: normalizedAction,
        );
        return false;
      }
      if (status == 409 || status == 404) {
        _sentReminderReceiptKeys.add(idempotencyKey);
      }
      return false;
    } catch (_) {
      await _enqueuePendingReminderReceipt(
        idempotencyKey: idempotencyKey,
        reminderId: trimmedReminderId,
        deviceId: deviceId,
        scheduleRevision: scheduleRevision,
        deliveryState: deliveryState,
        occurredAt: occurred,
        userAction: normalizedAction,
      );
      return false;
    } finally {
      _inFlightReminderReceiptKeys.remove(idempotencyKey);
    }
  }

  /// Ghi nhận người dùng đã chạm thông báo nhắc trước phiên để mở phiên tập trung.
  Future<bool> acknowledgeReminderTap(
    PreSessionNotificationPayload tap, {
    DateTime? occurredAt,
  }) async {
    if (_disposed || tap.sessionId.trim().isEmpty) {
      return false;
    }
    var resolvedReminderId = tap.reminderId?.trim();
    var resolvedRevision = tap.scheduleRevision;

    if (resolvedReminderId == null ||
        resolvedReminderId.isEmpty ||
        resolvedRevision == null ||
        resolvedRevision < 1) {
      final resolved = await _resolveReminderMetadataForTap(tap);
      if (resolved != null) {
        resolvedReminderId = resolved.reminderId;
        resolvedRevision = resolved.scheduleRevision;
      }
    }

    if (resolvedReminderId == null ||
        resolvedReminderId.isEmpty ||
        resolvedRevision == null ||
        resolvedRevision < 1) {
      return false;
    }

    return reportReminderReceipt(
      reminderId: resolvedReminderId,
      scheduleRevision: resolvedRevision,
      deliveryState: 'acknowledged',
      occurredAt: occurredAt,
      userAction: 'start_session',
    );
  }

  Future<({String reminderId, int scheduleRevision})?>
      _resolveReminderMetadataForTap(PreSessionNotificationPayload tap) async {
    ({String reminderId, int scheduleRevision})? pickFrom(
      List<Map<String, dynamic>> rows,
    ) {
      Map<String, dynamic>? bestMatch;
      var bestRevision = -1;
      for (final row in rows) {
        if (row['session_id'] != tap.sessionId) {
          continue;
        }
        final state = row['delivery_state'] as String? ?? 'scheduled';
        if (state == 'cancelled' ||
            state == 'acknowledged' ||
            state == 'dismissed' ||
            state == 'superseded') {
          continue;
        }
        final rid = (row['reminder_id'] as String?)?.trim();
        final rev = (row['schedule_revision'] as num?)?.toInt();
        if (rid == null || rid.isEmpty || rev == null || rev < 1) {
          continue;
        }
        final rowOffset = (row['offset_seconds'] as num?)?.toInt();
        final offsetMatches = tap.offsetSeconds != null &&
            rowOffset != null &&
            rowOffset == tap.offsetSeconds;
        if (bestMatch == null || offsetMatches || rev > bestRevision) {
          bestMatch = row;
          bestRevision = rev;
          if (offsetMatches) {
            break;
          }
        }
      }
      if (bestMatch == null) {
        return null;
      }
      return (
        reminderId: (bestMatch['reminder_id'] as String).trim(),
        scheduleRevision: (bestMatch['schedule_revision'] as num).toInt(),
      );
    }

    final local = pickFrom(_upcomingReminders);
    if (local != null) {
      return local;
    }

    try {
      final deviceId = await _getDeviceId();
      final fetched = await _reminderApi.fetchUpcoming(deviceId: deviceId);
      if (!_disposed && fetched.isNotEmpty) {
        _upcomingReminders = fetched;
      }
      return pickFrom(fetched);
    } catch (_) {
      return null;
    }
  }

  Future<void> _enqueuePendingReminderReceipt({
    required String idempotencyKey,
    required String reminderId,
    required String deviceId,
    required int scheduleRevision,
    required String deliveryState,
    required DateTime occurredAt,
    required String? userAction,
  }) async {
    final payload = <String, dynamic>{
      'device_id': deviceId,
      'schedule_revision': scheduleRevision,
      'delivery_state': deliveryState,
      'occurred_at': occurredAt.toIso8601String(),
      if (userAction != null) 'user_action': userAction,
    };

    if (_outboxRepository != null) {
      await _outboxRepository.enqueueOutboxRecord(
        OutboxRecord(
          clientEventId: idempotencyKey,
          eventType: OutboxEventType.reminderReceipt,
          targetResourceId: reminderId,
          endpoint: '/reminders/${Uri.encodeComponent(reminderId)}/receipt',
          httpMethod: 'POST',
          payload: payload,
          occurredAt: occurredAt,
          holdUntil: occurredAt,
        ),
        holdDuration: Duration.zero,
      );
      return;
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_pendingReminderReceiptsKey);
      final items = <Map<String, dynamic>>[];
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final entry in decoded.whereType<Map>()) {
            final map = Map<String, dynamic>.from(entry);
            if (map['idempotency_key'] != idempotencyKey) {
              items.add(map);
            }
          }
        }
      }
      items.add({
        'idempotency_key': idempotencyKey,
        'reminder_id': reminderId,
        'device_id': deviceId,
        'schedule_revision': scheduleRevision,
        'delivery_state': deliveryState,
        'occurred_at': occurredAt.toIso8601String(),
        if (userAction != null) 'user_action': userAction,
      });
      await prefs.setString(_pendingReminderReceiptsKey, jsonEncode(items));
    } catch (_) {
      // Ignore storage persistence errors on restricted environments.
    }
  }

  Future<void> _removePendingReminderReceiptFallback(
    String idempotencyKey,
  ) async {
    if (_outboxRepository != null) {
      return;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_pendingReminderReceiptsKey);
      if (raw == null || raw.isEmpty) {
        return;
      }
      final decoded = jsonDecode(raw);
      if (decoded is! List) {
        return;
      }
      final kept = decoded
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .where((m) => m['idempotency_key'] != idempotencyKey)
          .toList(growable: false);
      if (kept.length == decoded.length) {
        return;
      }
      if (kept.isEmpty) {
        await prefs.remove(_pendingReminderReceiptsKey);
      } else {
        await prefs.setString(_pendingReminderReceiptsKey, jsonEncode(kept));
      }
    } catch (_) {
      // Ignore storage persistence errors on restricted environments.
    }
  }

  Future<void> _flushPendingReminderReceipts() async {
    if (_disposed || _outboxRepository != null) {
      return;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_pendingReminderReceiptsKey);
      if (raw == null || raw.isEmpty) {
        return;
      }
      final decoded = jsonDecode(raw);
      if (decoded is! List) {
        return;
      }
      final remaining = <Map<String, dynamic>>[];
      for (final entry in decoded.whereType<Map>()) {
        if (_disposed) {
          remaining.add(Map<String, dynamic>.from(entry));
          continue;
        }
        final item = Map<String, dynamic>.from(entry);
        final reminderId = item['reminder_id'] as String?;
        final deviceId = item['device_id'] as String?;
        final rev = (item['schedule_revision'] as num?)?.toInt();
        final state = item['delivery_state'] as String?;
        final occurredRaw = item['occurred_at'] as String?;
        final action = item['user_action'] as String?;
        final key = item['idempotency_key'] as String?;
        if (reminderId == null ||
            deviceId == null ||
            rev == null ||
            rev < 1 ||
            state == null) {
          continue;
        }
        try {
          await _reminderApi.reportReceipt(
            reminderId: reminderId,
            deviceId: deviceId,
            scheduleRevision: rev,
            deliveryState: state,
            occurredAt:
                occurredRaw == null ? null : DateTime.tryParse(occurredRaw),
            userAction: action,
          );
          if (key != null && key.isNotEmpty) {
            _sentReminderReceiptKeys.add(key);
          }
        } on ApiException catch (error) {
          final status = error.statusCode;
          final isTransient = status == null ||
              status == 408 ||
              status == 429 ||
              status >= 500;
          if (isTransient) {
            remaining.add(item);
          } else if ((status == 409 || status == 404) &&
              key != null &&
              key.isNotEmpty) {
            _sentReminderReceiptKeys.add(key);
          }
        } catch (_) {
          remaining.add(item);
        }
      }
      if (remaining.isEmpty) {
        await prefs.remove(_pendingReminderReceiptsKey);
      } else {
        await prefs.setString(
          _pendingReminderReceiptsKey,
          jsonEncode(remaining),
        );
      }
    } catch (_) {
      // Ignore storage persistence errors on restricted environments.
    }
  }

  Future<void> endEarly() async {
    if (!isActiveRun || _runCommandBusy || !timer.isRunning) return;
    final segment = currentSegment;
    if (segment != null && segment.kind == 'work') {
      final additionalWork = math.max(
        0,
        timer.elapsedSeconds - _workSecondsCountedInCurrentSegment,
      );
      _actualWorkSeconds += additionalWork;
    }
    _workSecondsCountedInCurrentSegment = 0;
    await _finishLocalRun(
      awaitCheckIn: true,
      endedAtOverride: (_clockSync?.nowAdjusted() ?? _clock.now()).toUtc(),
      endReasonOverride: 'user_stopped',
    );
  }

  Future<void> resumeRecoveredRun() async {
    _stage = _resumeStage;
    if (timer.isPaused) {
      final deadline = timer.endsAt;
      if (deadline != null) {
        timer.restore(deadline, timer.durationSeconds);
      } else {
        timer.resume();
      }
    } else if (!timer.isRunning && currentSegment != null) {
      await _startCurrentSegment();
    }
    _startOfflineProbe();
    _notify();
  }

  /// Tắt màn hình / đổi app rồi mở lại khi phiên đang chạy → vào thẳng màn
  /// tập trung, không chèn màn "Đã khôi phục phiên" (feedback Kai 10/12).
  /// Đồng hồ chạy theo mốc kết thúc nên không cần khôi phục gì thêm; màn
  /// khôi phục chỉ còn dùng khi app bị tắt hẳn rồi mở lại ([restore]).
  Future<void> handleAppResume() async {
    if (!isActiveRun || _stage == FocusStage.recovery) return;
    _notify();
  }

  Future<void> openDndSettings() async {
    if (supportsDnd) dnd.openPermissionSettings();
  }

  Future<void> refreshDndPermission() async {
    await _refreshDndPermission();
    _notify();
  }

  Future<void> _refreshDndPermission() async {
    if (!supportsDnd) {
      _dndPermission = false;
      return;
    }
    try {
      _dndPermission = await dnd.hasPermission;
    } catch (_) {
      _dndPermission = false;
    }
  }

  // Cất suy nghĩ trong phiên cũng tự dừng khi im (#142): đã nói rồi im
  // [kVoiceSilenceTimeout] thì lưu; bấm mà chưa nói gì thì bỏ bản thu.
  StreamSubscription<double>? _focusAmplitudeSub;
  final SilenceEndpointTracker _focusSilence =
      SilenceEndpointTracker(noSpeechTimeout: kVoiceNoSpeechTimeout);

  void _stopFocusSilenceWatch() {
    unawaited(_focusAmplitudeSub?.cancel());
    _focusAmplitudeSub = null;
  }

  bool _savingFocusRecording = false;

  bool get isStartingRecording => _startingFocusRecording;

  void cancelPendingStartRecording() => _cancelPendingFocusStart();

  void _startFocusSilenceWatch() {
    _stopFocusSilenceWatch();
    _focusSilence.reset();
    try {
      _focusAmplitudeSub = recorder.amplitudeDb().listen(
        (db) {
          if (!_isRecording || !_focusSilence.onSample(db, _clock.now())) {
            return;
          }
          _stopFocusSilenceWatch();
          if (_focusSilence.hasDetectedSpeech) {
            unawaited(stopAndSaveThought());
          } else {
            unawaited(_discardSilentRecording());
          }
        },
        onError: (_) {},
      );
    } catch (_) {
      // Không đọc được âm lượng: vẫn thu, người dùng tự dừng hoặc chạm giới hạn.
    }
  }

  Future<void> _discardSilentRecording() async {
    if (!_isRecording) return;
    await cancelRecording();
    _lastError = 'Chưa nghe thấy bạn nói. Bấm mic và nói lại nhé.';
    _notify();
  }

  void _cancelPendingFocusStart() {
    if (!_startingFocusRecording) return;
    _focusRecordingGeneration++;
    unawaited(recorder.cancel().catchError((_) {}));
  }

  Future<void> beginRecording() async {
    if (_disposed ||
        _startingFocusRecording ||
        _isRecording ||
        _inboxRecordingState != InboxRecordingState.idle ||
        !isActiveRun ||
        _stage == FocusStage.breakTime) {
      return;
    }
    // Giữ quyền dùng mic cho tới khi khởi động xong, kể cả lúc chờ cấp quyền.
    _startingFocusRecording = true;
    final generation = ++_focusRecordingGeneration;
    final owner = _focusOwnerId;
    final segment = _segmentIndex;
    bool stale() =>
        _disposed ||
        generation != _focusRecordingGeneration ||
        owner != _focusOwnerId ||
        segment != _segmentIndex ||
        !isActiveRun ||
        _stage == FocusStage.breakTime;
    _lastError = null;
    try {
      await recorder.start();
      if (stale()) {
        // Máy có thể trả về thành công sau khi phiên đã chuyển sang Check-in.
        await recorder.cancel();
        return;
      }
      _isRecording = true;
      if (autoStopOnSilence) {
        _startFocusSilenceWatch();
      }
      _notify();
    } catch (error) {
      if (stale()) return;
      _lastError = error.toString();
      _lastRecorderErrorCode =
          error is RecorderException ? error.errorCode : 'MIC_START_FAILED';
      if (error is! RecorderException || error.countsAsFailure) {
        await _recordingFailed();
      } else {
        _notify();
      }
    } finally {
      _startingFocusRecording = false;
      if (!isActiveRun) _notify();
    }
  }

  Future<void> stopAndSaveThought() async {
    if (!_isRecording || _savingFocusRecording) return;
    _savingFocusRecording = true;
    _stopFocusSilenceWatch();
    try {
      final recording = await recorder.stopAndFinalize();
      _isRecording = false;
      await _saveAudioThought(recording);
      await _persistRun();
      _notify();
    } catch (error) {
      _isRecording = false;
      if (!isActiveRun) {
        _notify();
        return;
      }
      _lastError = error.toString();
      if (error is RecorderException) {
        _lastRecorderErrorCode = error.errorCode;
      } else {
        _lastRecorderErrorCode = 'MIC_WRITE_FAILED';
      }
      if (error is! RecorderException || error.countsAsFailure) {
        await _recordingFailed();
      } else {
        _stage = FocusStage.active;
        _notify();
      }
    } finally {
      _savingFocusRecording = false;
    }
  }

  Future<void> _saveAudioThought(ThoughtRecording recording) async {
    final now = _clock.now();
    final attemptCount = (_recordingAttempts + 1).clamp(1, 3);
    final currentRunId = _serverRun?['run_id'] as String? ?? _focusOwnerId;
    final thought = ThoughtRecord(
      clientThoughtId: now.microsecondsSinceEpoch.toString(),
      createdAt: now,
      undoDeadlineAt: now.add(const Duration(seconds: 5)),
      sourceRunId: currentRunId,
      serverRunId: _serverRun?['run_id'] as String?,
      inputType: 'audio',
      localAudioPath: recording.path,
      attemptCount: attemptCount,
      captureState: 'saved',
      isPendingSync: true,
    );
    await _saveThought(thought);
    unawaited(_confirmAudioSaved());
    _recordingAttempts = 0;
    recorder.resetFailures();
    _markThoughtSavedInSession();
    _scheduleOutboxFlush();
  }

  /// Sau khi cất thành công: ở lại màn tập trung, chỉ phát tín hiệu cho UI hiện
  /// SnackBar. Nếu đang ở màn lỗi thu/nhập chữ dự phòng thì quay lại phiên.
  void _markThoughtSavedInSession() {
    if (_stage == FocusStage.saveFailed ||
        _stage == FocusStage.textFallback ||
        _stage == FocusStage.thoughtSaved) {
      _stage = FocusStage.active;
    }
    _thoughtSavedSignal++;
  }

  Future<void> _onAutoRecordingSaved(ThoughtRecording recording) async {
    if (_savingFocusRecording) return;
    _savingFocusRecording = true;
    _stopFocusSilenceWatch();
    _isRecording = false;
    try {
      await _saveAudioThought(recording);
      await _persistRun();
      _notify();
    } finally {
      _savingFocusRecording = false;
    }
  }

  Future<void> cancelRecording() async {
    _focusRecordingGeneration++;
    _savingFocusRecording = false;
    _stopFocusSilenceWatch();
    await recorder.cancel();
    _isRecording = false;
    _notify();
  }

  // ---------------------------------------------------------------------------
  // #92: Ghi âm trực tiếp trong Hộp suy nghĩ (ngoài phiên tập trung).
  // Bấm 1 lần để thu, tự lưu sau [kVoiceSilenceTimeout] im lặng (sau khi đã
  // nói), bỏ bản thu nếu chưa nói gì sau [kVoiceNoSpeechTimeout], hoặc dừng ở
  // [inboxMaxRecording]; bấm lại để dừng sớm. Chỉ lưu file thô trên máy +
  // metadata qua outbox như UF4; KHÔNG gọi STT/LLM, KHÔNG tạo công việc.
  // ---------------------------------------------------------------------------
  static const Duration inboxMaxRecording = Duration(seconds: 45);
  static const Duration inboxSilenceTimeout = kVoiceSilenceTimeout;

  InboxRecordingState _inboxRecordingState = InboxRecordingState.idle;
  DateTime? _inboxRecordingStartedAt;
  Timer? _inboxMaxTimer;
  Timer? _inboxTicker;
  StreamSubscription<double>? _inboxAmplitudeSub;
  final SilenceEndpointTracker _inboxSilence =
      SilenceEndpointTracker(noSpeechTimeout: kVoiceNoSpeechTimeout);
  bool _inboxCancelRequested = false;

  /// Màn Hộp suy nghĩ đăng ký để hiện SnackBar thành công / thất bại cho cả
  /// trường hợp tự dừng (im lặng, hết thời lượng).
  void Function(ThoughtRecord thought)? onInboxRecordingSaved;
  void Function(String message)? onInboxRecordingFailed;

  InboxRecordingState get inboxRecordingState => _inboxRecordingState;
  bool get isInboxRecording =>
      _inboxRecordingState == InboxRecordingState.recording;
  Duration get inboxRecordingElapsed {
    final started = _inboxRecordingStartedAt;
    if (started == null) return Duration.zero;
    return _clock.now().difference(started);
  }

  /// Chỉ cho thu khi không có phiên đang chạy, để không tranh micro với UF4.
  bool get canRecordInInbox =>
      !kIsWeb &&
      !isActiveRun &&
      !_startingFocusRecording &&
      !_isRecording &&
      _inboxRecordingState == InboxRecordingState.idle;

  Future<void> beginInboxRecording() async {
    if (_inboxRecordingState != InboxRecordingState.idle) return;
    if (!canRecordInInbox) {
      onInboxRecordingFailed?.call(
          'Đang có phiên tập trung. Hãy dùng nút Cất suy nghĩ trong phiên.');
      return;
    }
    // Khóa ngay trước khi await để lần bấm thứ hai bị chặn ở guard phía trên.
    _inboxRecordingState = InboxRecordingState.starting;
    _inboxCancelRequested = false;
    _notify();
    try {
      // Giới hạn của service để dư ra; giới hạn thật do [_inboxMaxTimer] giữ,
      // tránh callback onAutoStopped của UF4 lưu nhầm thành suy nghĩ trong phiên.
      recorder.voiceEnhancement = true;
      try {
        await recorder.start(
          maxDuration: inboxMaxRecording + const Duration(seconds: 15),
        );
      } finally {
        recorder.voiceEnhancement = false;
      }
    } catch (error) {
      recorder.resetFailures();
      _inboxRecordingState = InboxRecordingState.idle;
      _inboxCancelRequested = false;
      if (!_disposed) {
        onInboxRecordingFailed?.call(_inboxErrorMessage(error));
        _notify();
      }
      return;
    }
    if (_inboxCancelRequested || _disposed) {
      // Rời màn / Hủy / provider bị hủy trong lúc micro khởi động: dừng ngay,
      // không để thu ngầm.
      try {
        await recorder.cancel();
      } catch (_) {}
      recorder.resetFailures();
      _inboxRecordingState = InboxRecordingState.idle;
      _inboxCancelRequested = false;
      if (!_disposed) _notify();
      return;
    }
    _inboxRecordingState = InboxRecordingState.recording;
    _inboxRecordingStartedAt = _clock.now();
    _inboxSilence.reset();
    _inboxMaxTimer = Timer(inboxMaxRecording, () {
      unawaited(stopAndSaveInboxRecording());
    });
    _inboxTicker = Timer.periodic(const Duration(seconds: 1), (_) => _notify());
    if (autoStopOnSilence) {
      try {
        _inboxAmplitudeSub = recorder.amplitudeDb().listen(
          (db) {
            if (!_inboxSilence.onSample(db, _clock.now())) return;
            if (_inboxSilence.hasDetectedSpeech) {
              unawaited(stopAndSaveInboxRecording());
            } else {
              unawaited(_discardSilentInboxRecording());
            }
          },
          onError: (_) {},
        );
      } catch (_) {
        // Không đọc được âm lượng: vẫn thu, người dùng bấm dừng hoặc chạm giới hạn.
      }
    }
    _notify();
  }

  Future<void> stopAndSaveInboxRecording() async {
    if (_inboxRecordingState != InboxRecordingState.recording) return;
    _inboxRecordingState = InboxRecordingState.saving;
    _stopInboxTimers();
    _notify();
    try {
      final recording = await recorder.stopAndFinalize();
      final now = _clock.now();
      final thought = ThoughtRecord(
        clientThoughtId: now.microsecondsSinceEpoch.toString(),
        createdAt: now,
        undoDeadlineAt: now.add(const Duration(seconds: 5)),
        inputType: 'audio',
        localAudioPath: recording.path,
        attemptCount: 1,
        captureState: 'saved',
        isPendingSync: true,
      );
      await _saveThought(thought);
      _scheduleOutboxFlush();
      onInboxRecordingSaved?.call(thought);
    } catch (error) {
      onInboxRecordingFailed?.call(_inboxErrorMessage(error));
    } finally {
      recorder.resetFailures();
      _inboxRecordingState = InboxRecordingState.idle;
      _inboxRecordingStartedAt = null;
      _notify();
    }
  }

  Future<void> _discardSilentInboxRecording() async {
    if (_inboxRecordingState != InboxRecordingState.recording) return;
    await cancelInboxRecording();
    if (!_disposed) {
      onInboxRecordingFailed
          ?.call('Chưa nghe thấy bạn nói, chưa lưu. Bấm mic để thử lại.');
    }
  }

  Future<void> cancelInboxRecording() async {
    if (_inboxRecordingState == InboxRecordingState.starting) {
      // beginInboxRecording sẽ hủy ngay khi micro khởi động xong.
      _inboxCancelRequested = true;
      return;
    }
    if (_inboxRecordingState != InboxRecordingState.recording) return;
    // Đổi trạng thái TRƯỚC khi await để Dừng / hết giờ im lặng không lọt vào.
    _inboxRecordingState = InboxRecordingState.cancelling;
    _stopInboxTimers();
    _notify();
    try {
      await recorder.cancel();
    } catch (_) {}
    recorder.resetFailures();
    _inboxRecordingState = InboxRecordingState.idle;
    _inboxRecordingStartedAt = null;
    if (!_disposed) _notify();
  }

  void _stopInboxTimers() {
    _inboxMaxTimer?.cancel();
    _inboxMaxTimer = null;
    _inboxTicker?.cancel();
    _inboxTicker = null;
    unawaited(_inboxAmplitudeSub?.cancel());
    _inboxAmplitudeSub = null;
  }

  String _inboxErrorMessage(Object error) {
    if (error is RecorderException) {
      if (error.errorCode == 'MIC_PERMISSION_DENIED') {
        return 'Chưa có quyền dùng micro. Hãy cấp quyền micro cho app trong Cài đặt.';
      }
      if (error.errorCode == 'MIC_BUSY') {
        return 'Micro đang bận ở thao tác khác. Bạn thử lại sau vài giây nhé.';
      }
      if (!error.countsAsFailure) return 'Bản ghi quá ngắn, chưa lưu.';
      return 'Chưa lưu được ghi âm: ${error.message}';
    }
    return 'Chưa lưu được ghi âm. Bạn thử lại nhé.';
  }

  Future<void> _recordingFailed() async {
    _stopFocusSilenceWatch();
    _isRecording = false;
    if (!isActiveRun) {
      _notify();
      return;
    }
    _recordingAttempts++;
    final fallbackNow = recorder.shouldFallbackToText || _recordingAttempts >= 3;
    if (fallbackNow) {
      final occurredAt = _clockSync?.nowAdjusted() ?? _clock.now().toUtc();
      final errorCode = _lastRecorderErrorCode;
      final attempts = _recordingAttempts.clamp(1, 5);
      final runId = _serverRun?['run_id'] as String?;
      unawaited(
        _dispatchTelemetryFailure(
          eventType: DeviceTelemetryService.uf4AudioCaptureFailed,
          errorCode: errorCode,
          attemptCount: attempts,
          sourceRunId: runId,
          occurredAt: occurredAt,
        ),
      );
      _stage = FocusStage.textFallback;
    } else {
      _stage = FocusStage.saveFailed;
    }
    await _persistRun();
    _notify();
  }

  Future<void> _dispatchTelemetryFailure({
    required String eventType,
    required String errorCode,
    int? attemptCount,
    String? sourceRunId,
    DateTime? occurredAt,
  }) async {
    try {
      final deviceId =
          (_serverRun?['device_id'] as String?) ?? await _getDeviceId();
      if (_disposed) return;
      await _telemetryService.reportBestEffort(
        deviceId: deviceId,
        eventType: eventType,
        errorCode: errorCode,
        attemptCount: attemptCount,
        sourceRunId: sourceRunId,
        occurredAt: occurredAt ?? _clockSync?.nowAdjusted() ?? _clock.now(),
      );
    } catch (_) {
      // Telemetry failures never interrupt the active focus workflow.
    }
  }

  Future<void> retryRecording() async {
    if (recorder.shouldFallbackToText || _recordingAttempts >= 3) {
      _setStage(FocusStage.textFallback);
      return;
    }
    _stage = FocusStage.active;
    await beginRecording();
  }

  ThoughtRecord _createTextThoughtRecord(
    String normalized,
    DateTime now, {
    required DateTime undoDeadlineAt,
    required int attemptCount,
  }) =>
      ThoughtRecord(
        clientThoughtId: now.microsecondsSinceEpoch.toString(),
        createdAt: now,
        undoDeadlineAt: undoDeadlineAt,
        sourceRunId: _serverRun?['run_id'] as String? ?? _focusOwnerId,
        serverRunId: _serverRun?['run_id'] as String?,
        inputType: 'text',
        textContent: normalized,
        attemptCount: attemptCount,
        captureState: 'saved',
        isPendingSync: true,
      );

  Future<void> saveTextThought(String text) async {
    final normalized = text.trim();
    if (normalized.isEmpty) return;
    final now = _clock.now();
    final isAfterAudioFallback =
        _recordingAttempts >= 3 || _stage == FocusStage.textFallback;
    final thought = _createTextThoughtRecord(
      normalized,
      now,
      undoDeadlineAt: now.add(const Duration(seconds: 5)),
      attemptCount: isAfterAudioFallback ? 4 : 1,
    );
    await _saveThought(thought);
    _recordingAttempts = 0;
    recorder.resetFailures();
    _markThoughtSavedInSession();
    _scheduleOutboxFlush();
    await _persistRun();
    _notify();
  }

  /// Lưu nhanh một suy nghĩ ngoài phiên tập trung mà không làm thay đổi FocusStage hiện tại.
  Future<void> saveQuickThought(String text) async {
    final normalized = text.trim();
    if (normalized.isEmpty) return;
    final now = _clock.now();
    final thought = _createTextThoughtRecord(
      normalized,
      now,
      undoDeadlineAt: now,
      attemptCount: 1,
    );
    await _saveThought(thought);
    unawaited(flushOutbox());
    _notify();
  }

  Future<void> undoLastThought() async {
    if (!canUndoThought || _thoughts.isEmpty) return;
    _undoExpiry?.cancel();
    final thought = _thoughts.removeAt(0);
    _undoneThoughtIds.add(thought.clientThoughtId);
    if (thought.localAudioPath != null) {
      try {
        await recorder.deleteRecording(thought.localAudioPath!);
      } catch (_) {}
    }
    await _repository.deleteThought(thought.clientThoughtId);
    if (_thoughtRepository != null) {
      await _thoughtRepository.purgeTombstone(thought.clientThoughtId);
    }
    if (_outboxRepository != null) {
      await _outboxRepository.cancelOutboxRecord(thought.clientThoughtId);
    }
    _scheduleOutboxFlush();
    await _persistRun();
    _notify();
  }

  Future<void> _saveThought(ThoughtRecord thought) async {
    await _repository.queueThought(thought);
    _thoughts.insert(0, thought);

    if (_thoughtRepository != null) {
      final currentRunId = thought.sourceRunId ??
          _serverRun?['run_id'] as String? ??
          _focusOwnerId;
      final localThought = LocalThought(
        id: thought.clientThoughtId,
        ownerId: _ownerId,
        title: thought.textContent,
        audioPath: thought.localAudioPath ?? '',
        sourceRunId: currentRunId,
        state: LocalThoughtState.rawSaved,
        createdAt: thought.createdAt.toUtc(),
        updatedAt: thought.createdAt.toUtc(),
      );
      await _thoughtRepository.insertThought(localThought);
    }

    if (_outboxRepository != null) {
      final isAudio = thought.inputType == 'audio';
      await _outboxRepository.enqueueOutboxRecord(
        OutboxRecord(
          clientEventId: thought.clientThoughtId,
          eventType: OutboxEventType.thoughtCapture,
          targetResourceId: thought.clientThoughtId,
          endpoint: '/thoughts',
          httpMethod: 'POST',
          payload: {
            'client_thought_id': thought.clientThoughtId,
            'input_type': thought.inputType,
            if (!isAudio && thought.textContent != null)
              'text_content': thought.textContent,
            if (thought.serverRunId != null)
              'source_run_id': thought.serverRunId,
            'attempt_count': isAudio
                ? thought.attemptCount.clamp(1, 3)
                : thought.attemptCount.clamp(1, 5),
            'capture_state': thought.captureState,
          },
          occurredAt: thought.createdAt,
          holdUntil: thought.undoDeadlineAt,
        ),
      );
    }
  }

  Future<void> deleteThought(dynamic thoughtOrId) async {
    if (_pendingDeletedThought != null) {
      await _finalizePendingThoughtDeletion();
    }
    ThoughtRecord? target;
    if (thoughtOrId is ThoughtRecord) {
      target = thoughtOrId;
    } else if (thoughtOrId is String) {
      final found = _thoughts.where((item) => item.clientThoughtId == thoughtOrId).toList();
      target = found.isNotEmpty
          ? found.first
          : ThoughtRecord(
              clientThoughtId: thoughtOrId,
              createdAt: _clock.now(),
              undoDeadlineAt: _clock.now().add(const Duration(seconds: 5)),
            );
    }
    if (target == null) return;

    final index = _thoughts.indexWhere(
      (item) => item.clientThoughtId == target!.clientThoughtId,
    );
    final removed = index >= 0 ? _thoughts.removeAt(index) : target;
    _pendingDeletedThought = removed;
    _undoneThoughtIds.add(removed.clientThoughtId);

    // Đánh dấu tombstone ngay trong SQLite để ẩn khỏi UI và lọc khi reconcile
    if (_thoughtRepository != null) {
      await _thoughtRepository.markTombstone(
        removed.clientThoughtId,
        asOf: _clock.now(),
        ownerId: _ownerId,
      );
    }

    _deleteUndoExpiry?.cancel();
    _deleteUndoExpiry = Timer(const Duration(seconds: 5), () {
      unawaited(_finalizePendingThoughtDeletion());
    });
    _scheduleOutboxFlush();
    _notify();
  }

  Future<void> undoDeletedThought() async {
    final thought = _pendingDeletedThought;
    if (thought == null) return;
    _deleteUndoExpiry?.cancel();
    _deleteUndoExpiry = null;
    _pendingDeletedThought = null;

    // Khôi phục trạng thái cũ trong SQLite nếu người dùng bấm Undo trong 5s
    String? restoredServerId = thought.serverThoughtId;
    if (_thoughtRepository != null) {
      final existing = await _thoughtRepository.getThought(thought.clientThoughtId);
      if (existing != null) {
        restoredServerId ??= existing.serverThoughtId;
        await _thoughtRepository.insertThought(
          existing.copyWith(
            state: thought.isPendingSync
                ? LocalThoughtState.rawSaved
                : LocalThoughtState.synced,
            updatedAt: _clock.now().toUtc(),
          ),
        );
      } else {
        await _thoughtRepository.insertThought(
          LocalThought(
            id: thought.clientThoughtId,
            ownerId: _ownerId,
            title: thought.textContent,
            audioPath: thought.localAudioPath ?? '',
            sourceRunId: thought.sourceRunId,
            state: thought.isPendingSync
                ? LocalThoughtState.rawSaved
                : LocalThoughtState.synced,
            serverThoughtId: thought.serverThoughtId,
            createdAt: thought.createdAt.toUtc(),
            updatedAt: _clock.now().toUtc(),
          ),
        );
      }
    }

    final restoredThought = restoredServerId != null && thought.serverThoughtId == null
        ? thought.copyWith(serverThoughtId: restoredServerId)
        : thought;
    _undoneThoughtIds.remove(thought.clientThoughtId);
    _thoughts.insert(0, restoredThought);
    await _repository.queueThought(restoredThought);

    _scheduleOutboxFlush();
    _notify();
  }

  Future<void> _finalizePendingThoughtDeletion() async {
    final thought = _pendingDeletedThought;
    _pendingDeletedThought = null;
    _deleteUndoExpiry?.cancel();
    _deleteUndoExpiry = null;
    if (thought == null) return;
    try {
      await _repository.deleteThought(thought.clientThoughtId);
      if (_outboxRepository != null) {
        // Nếu có yêu cầu POST tạo thought đang chờ trong outbox chưa gửi, hủy nó đi
        await _outboxRepository.cancelOutboxRecord(thought.clientThoughtId, force: true);

        // Đẩy yêu cầu DELETE /api/v1/thoughts/{id} vào hàng đợi Outbox
        // Dòng tombstone trong local_thoughts vẫn ĐƯỢC GIỮ NGUYÊN để chống hiện thẻ ma khi GET /thoughts
        // Cho đến khi OutboxReplayWorker gửi thành công nhận HTTP 200 OK mới purge.
        final delEventId = ApiClient.stableIdempotencyKey(
          'del_thought',
          thought.clientThoughtId,
        );
        var deleteTargetId = thought.serverThoughtId;
        if (deleteTargetId == null && _thoughtRepository != null) {
          final localThought = await _thoughtRepository.getThought(thought.clientThoughtId);
          if (localThought?.serverThoughtId != null && localThought!.serverThoughtId!.isNotEmpty) {
            deleteTargetId = localThought.serverThoughtId;
          }
        }
        deleteTargetId ??= thought.clientThoughtId;
        await _outboxRepository.enqueueOutboxRecord(
          OutboxRecord(
            clientEventId: delEventId,
            eventType: OutboxEventType.thoughtDelete,
            targetResourceId: deleteTargetId,
            endpoint: '/thoughts/$deleteTargetId',
            httpMethod: 'DELETE',
            payload: {'expected_thought_revision': thought.thoughtRevision},
            occurredAt: _clock.now().toUtc(),
            holdUntil: _clock.now().toUtc(),
          ),
        );
        _outboxWorker?.triggerReplay();
      } else if (thought.serverThoughtId != null &&
          thought.serverThoughtId!.isNotEmpty) {
        final delEventId = ApiClient.stableIdempotencyKey(
          'del_thought',
          thought.clientThoughtId,
        );
        await _api.deleteData(
          '/thoughts/${Uri.encodeComponent(thought.serverThoughtId!)}',
          data: {'expected_thought_revision': thought.thoughtRevision},
          idempotencyKey: delEventId,
          idempotent: true,
        );
      }
      if (thought.localAudioPath != null) {
        try {
          await recorder.deleteRecording(thought.localAudioPath!);
        } catch (_) {}
      }
      _scheduleOutboxFlush();
      _notify();
    } catch (_) {
      // Bẫy lỗi an toàn khi database đang đóng hoặc đã đóng trong quá trình logout / dispose
    }
  }

  void _scheduleOutboxFlush() {
    final now = _clock.now();
    final pending = _thoughts
        .where((t) =>
            t.isPendingSync && !_undoneThoughtIds.contains(t.clientThoughtId))
        .toList();
    if (pending.isEmpty) {
      _undoExpiry?.cancel();
      return;
    }

    final nextReady =
        pending.where((t) => t.undoDeadlineAt.isAfter(now)).toList();
    if (nextReady.isEmpty) {
      unawaited(flushOutbox());
      return;
    }

    nextReady.sort((a, b) => a.undoDeadlineAt.compareTo(b.undoDeadlineAt));
    final delay = nextReady.first.undoDeadlineAt.difference(now);

    _undoExpiry?.cancel();
    _undoExpiry = Timer(delay, () {
      _notify();
      unawaited(flushOutbox());
      _scheduleOutboxFlush();
    });
  }

  Future<void> _loadThoughts() async {
    final loaded = await _repository.loadThoughts();
    Set<String> tombstoneIds = const {};
    if (_thoughtRepository != null) {
      tombstoneIds = (await _thoughtRepository.getTombstoneIds(_ownerId)).toSet();
    }
    final pendingDeleteId = _pendingDeletedThought?.clientThoughtId;

    _thoughts
      ..clear()
      ..addAll(loaded.where((t) =>
          !tombstoneIds.contains(t.clientThoughtId) &&
          !_undoneThoughtIds.contains(t.clientThoughtId) &&
          t.clientThoughtId != pendingDeleteId));

    if (_thoughtRepository != null) {
      final activeLocal = await _thoughtRepository.getActiveThoughts(_ownerId);
      for (final lt in activeLocal) {
        if (!_undoneThoughtIds.contains(lt.id) &&
            lt.id != pendingDeleteId &&
            !_thoughts.any((t) => t.clientThoughtId == lt.id)) {
          _thoughts.add(
            ThoughtRecord(
              clientThoughtId: lt.id,
              createdAt: lt.createdAt,
              undoDeadlineAt: lt.createdAt.add(const Duration(seconds: 5)),
              sourceRunId: lt.sourceRunId,
              textContent: lt.title,
              localAudioPath: lt.audioPath.isNotEmpty ? lt.audioPath : null,
              inputType: lt.audioPath.isNotEmpty ? 'audio' : 'text',
              captureState: lt.state == LocalThoughtState.rawSaved ? 'saved' : 'synced',
              isPendingSync: lt.state == LocalThoughtState.rawSaved,
              serverThoughtId: lt.serverThoughtId,
            ),
          );
        }
      }

      // Xử lý ca biên: Đảm bảo các bản ghi tombstone trong SQLite sau sự cố tắt app đột ngột
      // đều đã được đưa vào hàng đợi DELETE của Outbox và hủy lệnh POST tương ứng
      if (_outboxRepository != null) {
        final allThoughts = await _thoughtRepository.getAllThoughts(_ownerId);
        final tombstones = allThoughts.where((t) => t.state == LocalThoughtState.tombstone);
        for (final tb in tombstones) {
          // D11: tải lại kho trong 5 giây cũng thấy tombstone tạm. Chỉ
          // phục hồi lệnh xóa bị bỏ dở, không hủy POST / tạo DELETE khi
          // ghi chú còn được hoàn tác hoặc đang được khôi phục trong SQLite.
          if (tb.id == pendingDeleteId ||
              tb.id == _pendingDeletedThought?.clientThoughtId ||
              _undoneThoughtIds.contains(tb.id)) {
            continue;
          }
          final latest = await _thoughtRepository.getThought(tb.id);
          if (latest?.state != LocalThoughtState.tombstone ||
              _undoneThoughtIds.contains(tb.id)) {
            continue;
          }
          await _outboxRepository.cancelOutboxRecord(tb.id, force: true);
          final delEventId = ApiClient.stableIdempotencyKey('del_thought', tb.id);
          final existing = await _outboxRepository.getRecord(delEventId);
          if (existing != null) continue;
          final deleteTargetId = tb.serverThoughtId ?? tb.id;
          await _outboxRepository.enqueueOutboxRecord(
            OutboxRecord(
              clientEventId: delEventId,
              eventType: OutboxEventType.thoughtDelete,
              targetResourceId: deleteTargetId,
              endpoint: '/thoughts/$deleteTargetId',
              httpMethod: 'DELETE',
              payload: {'expected_thought_revision': 1},
              occurredAt: tb.updatedAt,
              holdUntil: _clock.now().toUtc(),
            ),
          );
        }
      }
    }

    _scheduleOutboxFlush();
  }

  /// Nạp suy nghĩ từ local rồi đồng bộ `GET /thoughts` kèm đối soát Tombstone.
  Future<void> loadThoughts() async {
    if (_disposed || _isLoadingThoughts) return;
    _isLoadingThoughts = true;
    try {
      await _loadThoughts();
      if (_disposed) return;

      final serverItems = <Map<String, dynamic>>[];
      String? cursor;
      var reachedEnd = false;
      for (var page = 0; page < 5; page++) {
        late final Map<String, dynamic> data;
        try {
          data = await _api.getData(
            '/thoughts',
            queryParameters: {
              'limit': 100,
              if (cursor != null) 'cursor': cursor,
            },
          );
        } on ApiException catch (error) {
          if (cursor != null && error.statusCode == 422) {
            break;
          }
          rethrow;
        }
        final items = data['items'];
        if (items is! List) return;
        serverItems.addAll(items.whereType<Map<String, dynamic>>());
        final nextCursor = data['next_cursor'] as String?;
        if (nextCursor == null || nextCursor.isEmpty) {
          reachedEnd = true;
          break;
        }
        cursor = nextCursor;
      }
      if (_disposed) return;

      final rawServerThoughtIds = <String>{};
      final rawServerClientIds = <String>{};
      for (final item in serverItems) {
        final serverId = item['thought_id']?.toString();
        final clientId = item['client_thought_id']?.toString();
        if (serverId != null && serverId.isNotEmpty) {
          rawServerThoughtIds.add(serverId);
        }
        if (clientId != null && clientId.isNotEmpty) {
          rawServerClientIds.add(clientId);
        }
      }

      var reconciled = _thoughtRepository != null
          ? await _thoughtRepository.reconcileWithServer(_ownerId, serverItems)
          : serverItems;
      if (_disposed) return;

      final pendingDeleteClientId = _pendingDeletedThought?.clientThoughtId;
      final pendingDeleteServerId = _pendingDeletedThought?.serverThoughtId;
      reconciled = reconciled.where((item) {
        final serverId = item['thought_id']?.toString();
        final clientId = item['client_thought_id']?.toString();
        if (clientId != null &&
            (_undoneThoughtIds.contains(clientId) ||
                clientId == pendingDeleteClientId)) {
          return false;
        }
        if (serverId != null &&
            (_undoneThoughtIds.contains(serverId) ||
                serverId == pendingDeleteServerId)) {
          return false;
        }
        return true;
      }).toList();

      for (final item in reconciled) {
        final serverId = item['thought_id'] as String?;
        final clientId = (item['client_thought_id'] as String?) ?? serverId;
        if (clientId == null || clientId.isEmpty) continue;

        final rawType = item['input_type'] as String?;
        final normalizedType =
            rawType == 'raw_audio' ? 'audio' : (rawType ?? 'text');
        final rawState = item['capture_state'] as String?;
        final normalizedState =
            rawState == 'raw_saved' ? 'saved' : (rawState ?? 'saved');
        final textContent = item['text_content'] as String?;
        final sourceRunId = item['source_run_id'] as String?;
        final attemptCount = (item['attempt_count'] as int?) ?? 1;
        final thoughtRevision = (item['thought_revision'] as num?)?.toInt() ?? 1;
        final linkedDraftId = item['linked_draft_id'] as String?;
        final createdAt =
            DateTime.tryParse(item['created_at'] as String? ?? '') ??
                _clock.now().toUtc();

        final existingIndex = _thoughts.indexWhere(
          (t) =>
              t.clientThoughtId == clientId ||
              (serverId != null && t.serverThoughtId == serverId),
        );
        if (existingIndex >= 0) {
          final existing = _thoughts[existingIndex];
          final updated = existing.copyWith(
            serverThoughtId: serverId ?? existing.serverThoughtId,
            serverRunId: sourceRunId ?? existing.serverRunId,
            isPendingSync: false,
            textContent: existing.textContent ?? textContent,
            captureState: normalizedState,
            thoughtRevision: thoughtRevision,
            linkedDraftId: linkedDraftId ?? existing.linkedDraftId,
          );
          _thoughts[existingIndex] = updated;
          if (_thoughtRepository != null && serverId != null) {
            await _thoughtRepository.markSynced(
              existing.clientThoughtId,
              serverThoughtId: serverId,
              asOf: _clock.now(),
            );
          }
        } else {
          final record = ThoughtRecord(
            clientThoughtId: clientId,
            createdAt: createdAt,
            undoDeadlineAt: createdAt,
            sourceRunId: sourceRunId,
            serverRunId: sourceRunId,
            inputType: normalizedType,
            textContent: textContent,
            localAudioPath: null,
            attemptCount: attemptCount,
            captureState: normalizedState,
            isPendingSync: false,
            serverThoughtId: serverId,
            thoughtRevision: thoughtRevision,
            linkedDraftId: linkedDraftId,
          );
          _thoughts.add(record);
          if (_thoughtRepository != null) {
            await _thoughtRepository.insertThought(
              LocalThought(
                id: clientId,
                ownerId: _ownerId,
                title: textContent,
                audioPath: '',
                sourceRunId: sourceRunId,
                state: LocalThoughtState.synced,
                serverThoughtId: serverId,
                createdAt: createdAt.toUtc(),
                updatedAt: _clock.now().toUtc(),
              ),
            );
          }
        }
      }

      if (reachedEnd) {
        final toRemove = _thoughts
            .where((t) =>
                !t.isPendingSync &&
                t.serverThoughtId != null &&
                !rawServerThoughtIds.contains(t.serverThoughtId) &&
                !rawServerClientIds.contains(t.clientThoughtId))
            .toList();
        for (final stale in toRemove) {
          _thoughts.remove(stale);
          if (_thoughtRepository != null) {
            await _thoughtRepository.markTombstone(
              stale.clientThoughtId,
              asOf: _clock.now(),
              ownerId: _ownerId,
            );
            await _thoughtRepository.purgeTombstone(stale.clientThoughtId);
          }
        }
      }

      await _repository.saveThoughts(List<ThoughtRecord>.from(_thoughts));
    } catch (_) {
      // Ngoại tuyến hoặc server tạm bận: giữ nguyên dữ liệu local đã nạp.
    } finally {
      _isLoadingThoughts = false;
      if (!_disposed) _notify();
    }
  }

  /// Đồng bộ hàng đợi Outbox lên Backend khi có kết nối mạng:
  /// - Khóa Re-entrancy _isFlushingOutbox chống gửi song song và race condition (BUG-05).
  /// - CHỈ claim và gửi các Thought đã trôi qua hạn Hoàn tác (Undo 5 giây).
  /// - Kiểm tra _undoneThoughtIds để không bao giờ gửi bản ghi đã bấm Hoàn tác (Zombie Upload BUG-07).
  /// - Chuẩn hóa 100% Payload metadata theo đúng Backend Contract (F3, BUG-10, BUG-11, BUG-12).
  Future<void> flushOutbox() async {
    if (_isOffline || _isFlushingOutbox) return;
    _isFlushingOutbox = true;
    try {
      final now = _clock.now();
      final readyToSync = _thoughts
          .where((t) =>
              t.isPendingSync &&
              !_undoneThoughtIds.contains(t.clientThoughtId) &&
              !now.isBefore(t.undoDeadlineAt))
          .toList();
      for (final thought in readyToSync) {
        if (_undoneThoughtIds.contains(thought.clientThoughtId)) continue;
        try {
          // Older entries stored a Session ID; only serverRunId is safe to send.
          final isAudio = thought.inputType == 'audio';
          final payload = {
            'client_thought_id': thought.clientThoughtId,
            if (thought.serverRunId != null)
              'source_run_id': thought.serverRunId,
            'input_type': thought.inputType,
            if (!isAudio && thought.textContent != null)
              'text_content': thought.textContent,
            'attempt_count': isAudio
                ? thought.attemptCount.clamp(1, 3)
                : thought.attemptCount.clamp(1, 5),
            'capture_state': thought.captureState,
          };
          final response = await _api.postData(
            '/thoughts',
            data: payload,
            idempotencyKey: thought.clientThoughtId,
          );
          if (_undoneThoughtIds.contains(thought.clientThoughtId)) continue;
          final serverId = response['thought_id'];
          if (serverId is! String || serverId.isEmpty) continue;
          final serverRev =
              (response['thought_revision'] as num?)?.toInt() ?? 1;
          await _repository.markThoughtSynced(
              thought.clientThoughtId, serverId);
          if (_thoughtRepository != null) {
            await _thoughtRepository.markSynced(thought.clientThoughtId,
                serverThoughtId: serverId);
          }
          if (_outboxRepository != null) {
            await _outboxRepository.markSynced(thought.clientThoughtId);
          }
          final index = _thoughts
              .indexWhere((t) => t.clientThoughtId == thought.clientThoughtId);
          if (index >= 0) {
            _thoughts[index] = _thoughts[index].copyWith(
              isPendingSync: false,
              serverThoughtId: serverId,
              thoughtRevision: serverRev,
            );
          }
        } catch (_) {
          // Mạng gián đoạn hoặc server bận: giữ nguyên isPendingSync để thử lại lần sau.
        }
      }
      _notify();
    } finally {
      _isFlushingOutbox = false;
    }
  }

  /// Đẩy ngay các suy nghĩ text mới ghi trước khi Đăng xuất (không quá [timeout]),
  /// không chạm vào các thao tác Check-in khác. Trả về số ghi chú vẫn chưa sync.
  Future<int> flushThoughtsBeforeSignOut({
    Duration timeout = const Duration(seconds: 3),
  }) async {
    if (_outboxWorker != null) {
      return _outboxWorker.flushThoughtsBeforeSignOut(timeout: timeout);
    }
    if (_isOffline) {
      return _thoughts
          .where((t) =>
              t.isPendingSync &&
              t.inputType == 'text' &&
              !_undoneThoughtIds.contains(t.clientThoughtId))
          .length;
    }
    final deadline = DateTime.now().add(timeout);
    final candidates = _thoughts
        .where((t) =>
            t.isPendingSync &&
            t.inputType == 'text' &&
            !_undoneThoughtIds.contains(t.clientThoughtId))
        .toList();
    for (final thought in candidates) {
      if (DateTime.now().isAfter(deadline)) break;
      try {
        final payload = {
          'client_thought_id': thought.clientThoughtId,
          if (thought.serverRunId != null)
            'source_run_id': thought.serverRunId,
          'input_type': thought.inputType,
          if (thought.textContent != null) 'text_content': thought.textContent,
          'attempt_count': thought.attemptCount.clamp(1, 5),
          'capture_state': thought.captureState,
        };
        final remainingBudget = deadline.difference(DateTime.now());
        if (remainingBudget.isNegative) break;
        final response = await _api
            .postData(
              '/thoughts',
              data: payload,
              idempotencyKey: thought.clientThoughtId,
            )
            .timeout(remainingBudget);
        final serverId = response['thought_id'];
        if (serverId is! String || serverId.isEmpty) continue;
        final serverRev = (response['thought_revision'] as num?)?.toInt() ?? 1;
        await _repository.markThoughtSynced(thought.clientThoughtId, serverId);
        if (_thoughtRepository != null) {
          await _thoughtRepository.markSynced(thought.clientThoughtId,
              serverThoughtId: serverId);
        }
        if (_outboxRepository != null) {
          await _outboxRepository.markSynced(thought.clientThoughtId);
        }
        final index = _thoughts
            .indexWhere((t) => t.clientThoughtId == thought.clientThoughtId);
        if (index >= 0) {
          _thoughts[index] = _thoughts[index].copyWith(
            isPendingSync: false,
            serverThoughtId: serverId,
            thoughtRevision: serverRev,
          );
        }
      } catch (_) {
        break;
      }
    }
    _notify();
    return _thoughts
        .where((t) =>
            t.isPendingSync &&
            t.inputType == 'text' &&
            !_undoneThoughtIds.contains(t.clientThoughtId))
        .length;
  }

  Future<String> transcribeThought(
    ThoughtRecord thought, {
    TwoTierSttService? stt,
  }) async {
    if (isActiveRun ||
        hasUnfinishedServerRun ||
        awaitingCheckIn ||
        isRecording ||
        isStartingRecording ||
        inboxRecordingState != InboxRecordingState.idle ||
        runCommandBusy ||
        needsEndSync) {
      throw const ApiException('Hãy kết thúc phiên trước khi chuyển ghi âm.');
    }
    final path = thought.localAudioPath;
    final id = thought.serverThoughtId;
    if (kIsWeb || path == null || id == null) {
      throw const ApiException(
          'Chưa có ghi âm đã đồng bộ để chuyển thành chữ.');
    }
    final service = stt ??
        TwoTierSttService.fromVoiceService(VoiceTranscriptionService(api: _api));
    final result = await service.transcribeTwoTier(
      path,
      recordingId: thought.clientThoughtId,
      thoughtId: id,
    );
    return result.text;
  }

  Future<PlanningDraftModel> convertThoughtToDraft(
    ThoughtRecord thought,
    String text,
  ) async {
    if (isActiveRun ||
        isRecording ||
        runCommandBusy ||
        needsEndSync ||
        hasUnfinishedServerRun ||
        awaitingCheckIn) {
      throw const ApiException(
        'Phiên tập trung đang diễn ra hoặc chờ check-in. Hãy hoàn tất phiên trước khi tạo việc.',
        code: 'SESSION_STILL_RUNNING',
        nextAction: 'wait_for_session_end',
      );
    }
    final id = thought.serverThoughtId;
    if (id == null) {
      throw const ApiException('Ghi chú chưa đồng bộ. Hãy thử lại sau.');
    }
    final path = '/thoughts/${Uri.encodeComponent(id)}';
    final current = await _api.getData(path);
    final linked = current['linked_draft_id'] as String?;
    final currentRev =
        (current['thought_revision'] as num?)?.toInt() ?? thought.thoughtRevision;
    _updateThoughtRevisionInMemory(thought.clientThoughtId, currentRev,
        linkedDraftId: linked);
    if (linked != null) {
      final draft = PlanningDraftModel.fromJson(
        await _api.getData('/drafts/${Uri.encodeComponent(linked)}'),
      );
      await _cleanupConvertedThoughtAudio(thought);
      return draft;
    }
    final normalizedText = text.trim();
    final payload = {
      'expected_thought_revision': currentRev,
      'text_content': normalizedText,
    };
    try {
      final response = await _api.postData(
        '$path/draft',
        data: payload,
        idempotencyKey: ApiClient.stableIdempotencyKey(
            'thought_draft_$id', payload.toString()),
      );
      final draft = PlanningDraftModel.fromJson(
          response['draft'] as Map<String, dynamic>);
      await _cleanupConvertedThoughtAudio(thought);
      return draft;
    } on ApiException catch (error) {
      if (error.isSessionStillRunning) {
        throw ApiException(
          'Phiên tập trung đang diễn ra hoặc chờ check-in. Hãy kết thúc phiên trước khi chuyển suy nghĩ.',
          code: error.code,
          statusCode: error.statusCode,
          nextAction: error.nextAction,
          currentRevisions: error.currentRevisions,
        );
      }
      if (error.isThoughtAlreadyLinked) {
        final rev = error.currentRevisions['thought_revision'];
        final detail = await _api.getData(path);
        final linkedDraftId = detail['linked_draft_id'] as String?;
        _updateThoughtRevisionInMemory(
          thought.clientThoughtId,
          rev ?? (detail['thought_revision'] as num?)?.toInt(),
          linkedDraftId: linkedDraftId,
        );
        if (linkedDraftId != null && linkedDraftId.isNotEmpty) {
          final draft = PlanningDraftModel.fromJson(
            await _api.getData('/drafts/${Uri.encodeComponent(linkedDraftId)}'),
          );
          await _cleanupConvertedThoughtAudio(thought);
          return draft;
        }
        rethrow;
      }
      if (error.isRevisionConflict) {
        final latestRev = error.currentRevisions['thought_revision'];
        if (latestRev != null) {
          _updateThoughtRevisionInMemory(thought.clientThoughtId, latestRev);
          final retryPayload = {
            'expected_thought_revision': latestRev,
            'text_content': normalizedText,
          };
          final response = await _api.postData(
            '$path/draft',
            data: retryPayload,
            idempotencyKey: ApiClient.newIdempotencyKey('thought_draft_retry'),
          );
          final draft = PlanningDraftModel.fromJson(
              response['draft'] as Map<String, dynamic>);
          await _cleanupConvertedThoughtAudio(thought);
          return draft;
        }
      }
      rethrow;
    }
  }

  Future<void> _cleanupConvertedThoughtAudio(ThoughtRecord thought) async {
    final pathsToDelete = <String>{
      if (thought.localAudioPath != null && thought.localAudioPath!.isNotEmpty)
        thought.localAudioPath!,
    };
    var changed = false;
    for (var i = 0; i < _thoughts.length; i++) {
      final item = _thoughts[i];
      final matches = item.clientThoughtId == thought.clientThoughtId ||
          (thought.serverThoughtId != null &&
              item.serverThoughtId == thought.serverThoughtId);
      if (!matches) continue;
      if (item.localAudioPath != null && item.localAudioPath!.isNotEmpty) {
        pathsToDelete.add(item.localAudioPath!);
      }
      if (item.localAudioPath != null) {
        _thoughts[i] = item.copyWith(clearLocalAudioPath: true);
        changed = true;
      }
    }
    for (final path in pathsToDelete) {
      await Uf1VoiceRecorderService.deleteLocalAudioFile(path);
    }
    try {
      await _repository.clearThoughtAudioPath(thought.clientThoughtId);
      if (thought.serverThoughtId != null &&
          thought.serverThoughtId!.isNotEmpty &&
          thought.serverThoughtId != thought.clientThoughtId) {
        await _repository.clearThoughtAudioPath(thought.serverThoughtId!);
      }
    } catch (_) {}
    if (_thoughtRepository != null) {
      try {
        await _thoughtRepository.clearAudioPath(thought.clientThoughtId);
        if (thought.serverThoughtId != null &&
            thought.serverThoughtId!.isNotEmpty &&
            thought.serverThoughtId != thought.clientThoughtId) {
          await _thoughtRepository.clearAudioPath(thought.serverThoughtId!);
        }
      } catch (_) {}
    }
    if (changed) {
      _notify();
    }
  }

  void _updateThoughtRevisionInMemory(
    String clientThoughtId,
    int? revision, {
    String? linkedDraftId,
  }) {
    final idx =
        _thoughts.indexWhere((t) => t.clientThoughtId == clientThoughtId);
    if (idx < 0) return;
    _thoughts[idx] = _thoughts[idx].copyWith(
      thoughtRevision: revision,
      linkedDraftId: linkedDraftId,
    );
  }

  Future<void> _persistRun() async {
    final session = _session;
    if (session == null ||
        (!isActiveRun && !hasUnfinishedServerRun && _serverRun == null)) return;
    await _repository.saveActiveRun({
      'session': session.toJson(),
      if (_serverRun != null) 'server_run': _serverRun,
      if (_pendingEnd != null) 'pending_end': _pendingEnd,
      if (_pendingResponse != null) 'pending_response': _pendingResponse,
      if (_skipUndoUntil != null)
        'skip_undo_until': _skipUndoUntil!.toUtc().toIso8601String(),
      if (_runEndsAt ?? _lastRunEndsAt case final persistedRunEnd?)
        'run_ends_at': persistedRunEnd.toIso8601String(),
      'segments': _segments.map((segment) => segment.toJson()).toList(),
      'segment_index': _segmentIndex,
      'actual_work_seconds': _actualWorkSeconds,
      'stage': _stage.name,
      'timer_deadline': timer.endsAt?.toIso8601String(),
      'timer_duration': timer.durationSeconds,
    });
  }

  void _startOfflineProbe() {
    _stopOfflineProbe();
    unawaited(_probeBackend(_offlineProbeGeneration));
  }

  void _ensureOfflineProbe() {
    if (_disposed || _offlineProbe != null) return;
    final generation = _offlineProbeGeneration;
    _offlineProbe = Timer(const Duration(seconds: 15), () {
      unawaited(_probeBackend(generation));
    });
  }

  Future<void> _probeBackend(int generation) async {
    bool offline;
    try {
      await _api.dio.get<Map<String, dynamic>>('/capabilities');
      offline = false;
    } catch (_) {
      offline = true;
    }
    if (_disposed || generation != _offlineProbeGeneration) return;
    if (_isOffline != offline) {
      _isOffline = offline;
      _notify();
    }
    if (!offline) {
      if (_outboxWorker != null) {
        unawaited(_outboxWorker.triggerReplay());
      }
      unawaited(_flushPendingReminderReceipts());
      if (_thoughts.any((thought) => thought.isPendingSync)) {
        unawaited(flushOutbox());
      }
      if (_stage == FocusStage.ended) {
        if (needsEndSync) await syncRunEnd();
        if (hasPendingCheckInResponse) await retryCheckInResponse();
      }
    }
    if (_disposed || generation != _offlineProbeGeneration) return;
    if (_stage == FocusStage.ended &&
        !needsEndSync &&
        !hasPendingCheckInResponse &&
        !_thoughts.any((thought) => thought.isPendingSync)) {
      _stopOfflineProbe();
      return;
    }
    _offlineProbe?.cancel();
    _offlineProbe = Timer(Duration(seconds: offline ? 30 : 60), () {
      unawaited(_probeBackend(generation));
    });
  }

  void _stopOfflineProbe() {
    _offlineProbeGeneration++;
    _offlineProbe?.cancel();
    _offlineProbe = null;
  }

  Future<void> _restoreFocusMode({bool preserveCheckIn = false}) async {
    final session = _session;
    if (_usesNativeFocus && session != null) {
      if (preserveCheckIn) return;
      final ownerRunId = _handoffFromRunId ?? _focusOwnerId;
      if (ownerRunId == null) return;
      try {
        final result = await FocusNativeController.instance.stop(
          runId: ownerRunId,
        );
        _handoffFromRunId = null;
        if (result.dndRestoreState != 'not_needed' ||
            _dndRestoreState == 'pending') {
          _dndRestoreState = result.dndRestoreState;
        }
        final saved = result.savedRecording;
        _stopFocusSilenceWatch();
        _isRecording = false;
        if (saved != null) {
          await _saveFinalizedRecording(saved);
        }
      } catch (_) {
        if (_dndApplied) _dndRestoreState = 'failed';
      }
    } else {
      try {
        await WakelockPlus.disable();
      } catch (_) {}
    }
    _dndApplied = false;
    if (_dndRestoreState == 'failed') {
      unawaited(
        _dispatchTelemetryFailure(
          eventType: DeviceTelemetryService.uf5DndRestoreFailed,
          errorCode: 'DND_RESTORE_FAILED',
          sourceRunId: _serverRun?['run_id'] as String?,
        ),
      );
    }
    _reportDeviceState();
  }

  Future<void> _confirmAudioSaved() async {
    if (!_usesNativeFocus) return;
    try {
      await HapticFeedback.lightImpact();
    } on PlatformException {
      // Audio is already saved even if the device cannot provide feedback.
    } on MissingPluginException {
      // Some Android test hosts do not expose haptics.
    }
  }

  Future<void> _saveFinalizedRecording(ThoughtRecording recording) async {
    final now = _clock.now();
    await _saveThought(ThoughtRecord(
      clientThoughtId: now.microsecondsSinceEpoch.toString(),
      createdAt: now,
      undoDeadlineAt: now.add(const Duration(seconds: 5)),
      serverRunId: _serverRun?['run_id'] as String?,
      inputType: 'audio',
      localAudioPath: recording.path,
      attemptCount: (_recordingAttempts + 1).clamp(1, 3),
      captureState: 'saved',
      isPendingSync: true,
    ));
    unawaited(_confirmAudioSaved());
    _scheduleOutboxFlush();
  }

  void _setStage(FocusStage stage) {
    _stage = stage;
    _notify();
  }

  void _onTimerChanged() {
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    if (_pendingDeletedThought != null) {
      try {
        unawaited(_finalizePendingThoughtDeletion().catchError((_) {}));
      } catch (_) {}
    }
    _skipSendTimer?.cancel();
    _outboxWorker?.stopListening();
    _checkInDeadline?.cancel();
    _checkInExpiryTicker?.cancel();
    _stopOfflineProbe();
    _stopInboxTimers();
    _stopFocusSilenceWatch();
    _cancelPendingFocusStart();
    if (_isRecording) {
      _isRecording = false;
      _savingFocusRecording = false;
      try {
        unawaited(recorder.cancel().catchError((_) {}));
      } catch (_) {}
    }
    if (_inboxRecordingState == InboxRecordingState.starting) {
      _inboxCancelRequested = true;
    } else if (_inboxRecordingState == InboxRecordingState.recording) {
      _inboxRecordingState = InboxRecordingState.cancelling;
      try {
        unawaited(recorder.cancel().catchError((_) {}));
      } catch (_) {}
    }
    onInboxRecordingSaved = null;
    onInboxRecordingFailed = null;
    _undoExpiry?.cancel();
    _deleteUndoExpiry?.cancel();
    final voice = _voicePlayback;
    if (voice != null) {
      unawaited(voice.dispose().catchError((_) {}));
    }
    if (identical(recorder.onAutoStopped, _recordingStopped)) {
      recorder.onAutoStopped = null;
      recorder.onAutoStopFailed = null;
    }
    timer.removeListener(_onTimerChanged);
    microTaskTimer.removeListener(_onTimerChanged);
    timer.dispose();
    microTaskTimer.dispose();
    super.dispose();
  }
}
