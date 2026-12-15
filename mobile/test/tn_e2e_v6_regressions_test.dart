import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/api_session.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/models/proposal_blockers.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/streak_provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/repositories/local_outbox_repository.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/repositories/local_thought_repository.dart';
import 'package:proplan_va/screens/calendar_screen.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/screens/uf2_screens.dart';
import 'package:proplan_va/services/adaptation_api.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:proplan_va/services/voice_two_tier_service.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speech_to_text/speech_to_text.dart';

class _SuccessRecorder extends Fake implements AudioRecorder {
  _SuccessRecorder({this.permission = true, this.failStart = false});

  final bool permission;
  final bool failStart;
  bool _recording = false;
  String? lastPath;
  final _ampController = StreamController<Amplitude>.broadcast();

  @override
  Future<bool> hasPermission({bool request = true}) async => permission;

  @override
  Future<void> start(RecordConfig config, {required String path}) async {
    if (failStart) throw StateError('recorder_start_failed');
    lastPath = path;
    await File(path).writeAsBytes(const [1, 2, 3, 4, 5, 6]);
    _recording = true;
  }

  @override
  Future<bool> isRecording() async => _recording;

  @override
  Stream<RecordState> onStateChanged() => const Stream.empty();

  @override
  Stream<Amplitude> onAmplitudeChanged(Duration interval) =>
      _ampController.stream;

  @override
  Future<String?> stop() async {
    _recording = false;
    return lastPath;
  }

  @override
  Future<void> cancel() async {
    _recording = false;
  }

  @override
  Future<void> dispose() async {
    await _ampController.close();
  }
}

class _FakeFallbackSpeech extends Fake implements SpeechToText {
  int listenCalls = 0;

  @override
  bool get isListening => false;

  @override
  Future<bool> get hasPermission async => true;

  @override
  Future<bool> initialize({
    SpeechErrorListener? onError,
    SpeechStatusListener? onStatus,
    debugLogging = false,
    Duration finalTimeout = SpeechToText.defaultFinalTimeout,
    List<SpeechConfigOption>? options,
  }) async =>
      true;

  @override
  Future<List<LocaleName>> locales() async => [LocaleName('vi-VN', 'Tieng Viet')];

  @override
  Future listen({
    SpeechResultListener? onResult,
    Duration? listenFor,
    Duration? pauseFor,
    String? localeId,
    SpeechSoundLevelChange? onSoundLevelChange,
    cancelOnError = false,
    partialResults = true,
    onDevice = false,
    ListenMode listenMode = ListenMode.confirmation,
    sampleRate = 0,
    SpeechListenOptions? listenOptions,
  }) async {
    listenCalls++;
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> cancel() async {}
}

class _SilentSpeaker implements PlanSpeaker {
  @override
  Future<void> speak(String text) async {}

  @override
  Future<void> prefetch(String text) async {}

  @override
  Future<void> stop() async {}
}

class _ControlledListener extends PlanCommandListener {
  final ValueNotifier<String?> _notice = ValueNotifier<String?>(null);
  final Completer<bool> startGate = Completer<bool>();
  bool _processing = false;
  void Function(String words, bool isFinal)? _onWords;

  @override
  ValueListenable<String?> get statusNotice => _notice;

  @override
  bool get isProcessing => _processing;

  void beginProcessing(String text) {
    _processing = true;
    _notice.value = text;
  }

  void completeWithWords(String text) {
    _processing = false;
    _notice.value = null;
    _onWords?.call(text, true);
  }

  @override
  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
  }) {
    _onWords = onWords;
    return startGate.future;
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {
    _notice.dispose();
  }
}

class _BusyCandidateTask extends TaskProvider {
  _BusyCandidateTask() : super();

  @override
  bool get isApiBusy => true;

  @override
  PlanCandidateModel? get candidate => null;

  @override
  bool takeCandidateAnnouncement(PlanCandidateModel candidate) => false;
}

class _SimpleSummaryTask extends TaskProvider {
  final List<String> clarifications = [];

  @override
  String get title => 'Ôn bài chương 5';

  @override
  String get scope => 'Ôn tập chương 5';

  @override
  PlanningDraftModel? get draft => const PlanningDraftModel(
        draftId: 'draft-tn05',
        stage: 'summary',
        summary: {
          'title': 'Ôn bài chương 5',
          'scope': 'Ôn tập chương 5',
          'can_plan': true,
          'clarification_issues': [],
        },
        summaryRevision: 1,
        planningInputRevision: 1,
        inputSource: 'text',
      );

  @override
  bool get canPlan => true;

  @override
  bool get isApiBusy => false;

  @override
  Future<void> submitClarification(String message) async {
    clarifications.add(message);
  }
}

class _SimpleCandidateTask extends TaskProvider {
  _SimpleCandidateTask(this._cand);
  final PlanCandidateModel _cand;
  final List<String> instructions = [];

  @override
  PlanCandidateModel? get candidate => _cand;

  @override
  Future<void> adjustCandidateByInstruction(String instruction) async {
    instructions.add(instruction);
  }

  @override
  bool takeCandidateAnnouncement(PlanCandidateModel candidate) => false;
}

class _FakeAdaptationApi extends AdaptationApi {
  _FakeAdaptationApi(this.payload) : super(ApiClient(bindSession: false));

  final Map<String, dynamic> payload;
  final List<String> actions = [];

  @override
  Future<Map<String, dynamic>> proposal(String id) async => payload;

  @override
  Future<Map<String, dynamic>> updateProposal(
    String action,
    Map<String, dynamic> proposal,
  ) async {
    actions.add(action);
    return {
      ...proposal,
      'status': action == 'approve' ? 'approved' : 'rejected',
    };
  }
}

class _FakeCalendarApi extends ApiClient {
  _FakeCalendarApi(this.items) : super(bindSession: false);
  final List<Map<String, dynamic>> items;

  @override
  Future<Map<String, dynamic>> getData(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) async {
    if (path == '/schedule') {
      return {'items': items};
    }
    return const {'items': <Map<String, dynamic>>[]};
  }
}

class _NoopVoiceSink implements VoiceAudioSink {
  @override
  Future<void> playBytes(Uint8List bytes, {String? mimeType}) async {}

  @override
  Future<void> stop() async {}
}

class _NoopDeviceSpeaker implements DeviceSpeaker {
  @override
  Future<bool> speak(String text) async => false;

  @override
  Future<void> stop() async {}
}

class _EndedCheckInFocusProvider extends FocusProvider {
  _EndedCheckInFocusProvider({
    required FocusSessionInfo session,
    required List<ThoughtRecord> thoughts,
  })  : _fixedSession = session,
        _fixedThoughts = thoughts,
        super(
          api: ApiClient(bindSession: false),
          repository: InMemoryRunRepository(),
          outboxRepository: InMemoryOutboxRepository(),
          thoughtRepository: InMemoryThoughtRepository(),
          voicePlayback: VoicePlaybackService(
            post: (_, __) async => <String, dynamic>{},
            audioSink: _NoopVoiceSink(),
            deviceSpeaker: _NoopDeviceSpeaker(),
            cache: MemoryTtsAudioCache(),
          ),
          nativeRecoveryChecker:
              NativeRecoveryChecker.fromCallback(() async => null),
          ownerId: 'tn08_focus_test',
        );

  final FocusSessionInfo _fixedSession;
  final List<ThoughtRecord> _fixedThoughts;

  @override
  FocusStage get stage => FocusStage.ended;

  @override
  FocusSessionInfo? get session => _fixedSession;

  @override
  bool get hasOpenCheckIn => true;

  @override
  bool get canAnswerCheckIn => true;

  @override
  List<ThoughtRecord> get thoughts => _fixedThoughts;
}

PlanCandidateModel _sampleCandidate() {
  final start = DateTime.now().add(const Duration(hours: 2));
  return PlanCandidateModel.fromJson({
    'candidate_id': 'cand-tn05',
    'review_revision': 1,
    'stale': false,
    'feasibility': {'status': 'feasible', 'deficit_seconds': 0},
    'steps': [
      {
        'client_step_key': 's1',
        'title': 'Đọc lý thuyết',
        'estimated_base_seconds': 1500,
      },
    ],
    'sessions': [
      {
        'session_id': 'sess-tn05',
        'client_step_key': 's1',
        'step_title': 'Đọc lý thuyết',
        'scheduled_start': start.toUtc().toIso8601String(),
        'scheduled_end':
            start.add(const Duration(minutes: 25)).toUtc().toIso8601String(),
        'work_seconds': 1500,
        'rest_seconds': 0,
      },
    ],
  });
}

void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({'focus_device_id': 'test-device'});
    MelbelSnackBarGuard.resetForTest();
  });

  group('TN-05: TwoTierPlanCommandListener & Voice Command UX', () {
    test('PlanCommandListener.createDefault selects TwoTier on Android when signed in',
        () {
      final previous = ApiSession.current;
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        ApiSession.current = ApiSession('u-tn05', token: 'tok-tn05');
        expect(
          PlanCommandListener.createDefault(),
          isA<TwoTierPlanCommandListener>(),
        );
        ApiSession.current = null;
        expect(
          PlanCommandListener.createDefault(),
          isA<OnDevicePlanCommandListener>(),
        );
        ApiSession.current = ApiSession('u-tn05', token: 'tok-tn05');
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        expect(
          PlanCommandListener.createDefault(),
          isA<OnDevicePlanCommandListener>(),
        );
      } finally {
        ApiSession.current = previous;
        debugDefaultTargetPlatformOverride = null;
      }
    });

    test('Tier 1 records m4a, transcribes via TwoTierSttService, deletes temp file',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('tn05_t1_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });
      final recorder = Uf1VoiceRecorderService(
        recorder: _SuccessRecorder(),
        tempDirectoryProvider: () async => tempDir,
      );
      String? recordedPath;
      final stt = TwoTierSttService(
        backend: (path, {required recordingId, thoughtId}) async {
          recordedPath = path;
          expect(await File(path).exists(), isTrue);
          return const TwoTierTranscript(text: 'dời sang tối mai');
        },
      );
      final listener = TwoTierPlanCommandListener(
        recorder: recorder,
        stt: stt,
      );
      addTearDown(listener.dispose);

      final events = <String>[];
      final started = await listener.start(
        onWords: (words, isFinal) => events.add('$isFinal:$words'),
        onError: (msg) => events.add('err:$msg'),
        onDone: () => events.add('done'),
      );
      expect(started, isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 650));
      await listener.stop();

      expect(events, ['true:dời sang tối mai']);
      expect(recordedPath, isNotNull);
      expect(await File(recordedPath!).exists(), isFalse);
    });

    test('Tier 1 start failure falls back immediately to Tier 2 OnDeviceSpeechService',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('tn05_fb_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });
      final recorder = Uf1VoiceRecorderService(
        recorder: _SuccessRecorder(failStart: true),
        tempDirectoryProvider: () async => tempDir,
      );
      final fallbackSpeech = _FakeFallbackSpeech();
      final listener = TwoTierPlanCommandListener(
        recorder: recorder,
        stt: TwoTierSttService(
          backend: (_, {required recordingId, thoughtId}) async =>
              const TwoTierTranscript(text: 'unused'),
        ),
        fallbackSpeech: OnDeviceSpeechService(speech: fallbackSpeech),
      );
      addTearDown(listener.dispose);

      final started = await listener.start(
        onWords: (_, __) {},
        onError: (_) {},
        onDone: () {},
      );
      expect(started, isTrue);
      expect(fallbackSpeech.listenCalls, 1);
    });

    test('Tier 1 permission denial returns false without falling back', () async {
      final tempDir = await Directory.systemTemp.createTemp('tn05_perm_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });
      final recorder = Uf1VoiceRecorderService(
        recorder: _SuccessRecorder(permission: false),
        tempDirectoryProvider: () async => tempDir,
      );
      final fallbackSpeech = _FakeFallbackSpeech();
      final listener = TwoTierPlanCommandListener(
        recorder: recorder,
        fallbackSpeech: OnDeviceSpeechService(speech: fallbackSpeech),
      );
      addTearDown(listener.dispose);

      final started = await listener.start(
        onWords: (_, __) {},
        onError: (_) {},
        onDone: () {},
      );
      expect(started, isFalse);
      expect(fallbackSpeech.listenCalls, 0);
    });

    test('SttNeedsOnDeviceFallback reports clear guidance and switches next tap to Tier 2',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('tn05_infra_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });
      final recorder = Uf1VoiceRecorderService(
        recorder: _SuccessRecorder(),
        tempDirectoryProvider: () async => tempDir,
      );
      final fallbackSpeech = _FakeFallbackSpeech();
      final stt = TwoTierSttService(
        backend: (_, {required recordingId, thoughtId}) async {
          throw const ApiException('STT down',
              statusCode: 503, code: 'STT_UNAVAILABLE');
        },
      );
      final listener = TwoTierPlanCommandListener(
        recorder: recorder,
        stt: stt,
        fallbackSpeech: OnDeviceSpeechService(speech: fallbackSpeech),
      );
      addTearDown(listener.dispose);

      String? errorMessage;
      await listener.start(
        onWords: (_, __) {},
        onError: (msg) => errorMessage = msg,
        onDone: () {},
      );
      await Future<void>.delayed(const Duration(milliseconds: 650));
      await listener.stop();

      expect(errorMessage, contains('nhận diện trên máy'));
      expect(fallbackSpeech.listenCalls, 0);

      // Next tap within 60s uses Tier 2 directly.
      final secondStarted = await listener.start(
        onWords: (_, __) {},
        onError: (_) {},
        onDone: () {},
      );
      expect(secondStarted, isTrue);
      expect(fallbackSpeech.listenCalls, 1);
    });

    testWidgets(
        'TaskSummaryScreen shows Đang mở micro… while opening, Đang nghe… after start, and Đang chuyển giọng nói thành chữ… while processing',
        (tester) async {
      tester.view.physicalSize = const Size(390, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final task = _SimpleSummaryTask();
      final listener = _ControlledListener();
      addTearDown(task.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider<TaskProvider>.value(
          value: task,
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: TaskSummaryScreen(
              speaker: _SilentSpeaker(),
              listener: listener,
              scheduledSessions: const [],
              calendarSuggestions: const [],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('summary-voice-command')));
      await tester.pump();

      expect(find.text('Đang mở micro… chờ một chút nhé'), findsOneWidget);
      expect(find.text('Đang mở mic…'), findsOneWidget);
      expect(find.text('Đang nghe…'), findsNothing);

      listener.startGate.complete(true);
      await tester.pump();
      expect(find.text('Đang nghe… nói xong chạm nút hoặc im vài giây'),
          findsOneWidget);

      listener.beginProcessing('Đang chuyển giọng nói thành chữ…');
      await tester.pump();
      expect(find.text('Đang chuyển giọng nói thành chữ…'), findsOneWidget);
      expect(find.text('Đang xử lý…'), findsOneWidget);

      listener.completeWithWords('đổi hạn chót sang 22 giờ');
      await tester.pumpAndSettle();
      expect(task.clarifications, ['đổi hạn chót sang 22 giờ']);
    });

    testWidgets(
        'CandidateReviewScreen shows Đang mở micro… while opening and Đang chuyển giọng nói thành chữ… while processing',
        (tester) async {
      final task = _SimpleCandidateTask(_sampleCandidate());
      final listener = _ControlledListener();
      addTearDown(task.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider<TaskProvider>.value(
          value: task,
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: CandidateReviewScreen(
              speaker: _SilentSpeaker(),
              listener: listener,
              scheduledSessions: const [],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('plan-voice-command')));
      await tester.pump();
      expect(find.text('Đang mở micro… chờ một chút nhé'), findsOneWidget);

      listener.startGate.complete(true);
      await tester.pump();
      expect(find.text('Đang nghe… nói xong chạm nút hoặc im vài giây'),
          findsOneWidget);

      listener.beginProcessing('Đang chuyển giọng nói thành chữ…');
      await tester.pump();
      expect(find.text('Đang chuyển giọng nói thành chữ…'), findsOneWidget);

      listener.completeWithWords('dời bước một sang tối mai');
      await tester.pumpAndSettle();
      expect(task.instructions, ['dời bước một sang tối mai']);
    });
  });

  group('TN-11 + TN-10 + TN-09: UF6 ScheduleComparisonScreen', () {
    testWidgets(
        'TN-11 + TN-10: empty confirmable checkin_busy proposal disables Áp dụng lịch mới and rejects cleanly',
        (tester) async {
      final api = _FakeAdaptationApi({
        'proposal_id': 'prop-noop',
        'status': 'pending',
        'stale': false,
        'trigger_reason': 'checkin_busy',
        'feasibility': {'confirmable': true, 'deficit_seconds': 0},
        'proposed_changes': const <String, dynamic>{},
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) => ScheduleComparisonScreen(
                        reason: 'Bận việc khác',
                        proposalId: 'prop-noop',
                        api: api,
                      ),
                    ),
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(find.text('Không có thay đổi cần áp dụng'), findsOneWidget);
      expect(
        find.textContaining('Chưa có phiên bù mới được đề xuất'),
        findsOneWidget,
      );
      expect(find.text('Áp dụng lịch mới'), findsNothing);
      expect(
        find.widgetWithText(PrimaryCta, 'Giữ lịch hiện tại'),
        findsOneWidget,
      );

      await tester.tap(find.widgetWithText(PrimaryCta, 'Giữ lịch hiện tại'));
      await tester.pumpAndSettle();

      expect(api.actions, ['reject']);
      expect(find.text('Đã giữ lịch hiện tại.'), findsOneWidget);
      expect(find.textContaining('Đã áp dụng lịch mới'), findsNothing);
    });

    testWidgets(
        'settings_change trigger with empty session moves still shows Áp dụng lịch mới',
        (tester) async {
      final api = _FakeAdaptationApi({
        'proposal_id': 'prop-settings',
        'status': 'pending',
        'stale': false,
        'trigger_reason': 'settings_change',
        'feasibility': {'confirmable': true, 'deficit_seconds': 0},
        'proposed_changes': const <String, dynamic>{},
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: ScheduleComparisonScreen(
            reason: 'Thay đổi cài đặt',
            trigger: 'settings_change',
            proposalId: 'prop-settings',
            api: api,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.widgetWithText(PrimaryCta, 'Áp dụng lịch mới'),
        findsOneWidget,
      );
    });

    testWidgets(
        'TN-09: needsAdjustment hides Lùi hạn chót and keeps Mở thêm giờ rảnh + Giữ lịch hiện tại',
        (tester) async {
      final api = _FakeAdaptationApi({
        'proposal_id': 'prop-tn09',
        'status': 'pending',
        'stale': false,
        'target_task_id': 'task-tn09',
        'feasibility': {'confirmable': false, 'deficit_seconds': 600},
        'proposed_changes': const <String, dynamic>{},
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: ScheduleComparisonScreen(
            reason: 'Xem lại lịch',
            proposalId: 'prop-tn09',
            api: api,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Lùi hạn chót'), findsNothing);
      expect(
        find.widgetWithText(PrimaryCta, 'Mở thêm giờ rảnh'),
        findsOneWidget,
      );
      expect(
        find.widgetWithText(SecondaryCta, 'Giữ lịch hiện tại'),
        findsOneWidget,
      );
    });
  });

  group('TN-12 + TN-10: CalendarScreen overnight dates & status badges', () {
    testWidgets(
        'shows explicit dates for overnight sessions on both days and badges for stopped/incomplete/completed sessions',
        (tester) async {
      final now = DateTime.now();
      final day1 = DateTime(now.year, now.month, 13, 23, 52);
      final day2End = DateTime(now.year, now.month, 14, 0, 5);
      final sameDayStart = DateTime(now.year, now.month, 13, 21, 30);
      final sameDayEnd = DateTime(now.year, now.month, 13, 21, 55);
      final stoppedStart = DateTime(now.year, now.month, 13, 18, 0);
      final stoppedEnd = DateTime(now.year, now.month, 13, 18, 25);

      final client = _FakeCalendarApi([
        {
          'session_id': 'overnight-1',
          'task_id': 't1',
          'step_title': 'Phiên xuyên đêm',
          'task_title': 'Ôn bài',
          'status': 'incomplete',
          'scheduled_start': day1.toUtc().toIso8601String(),
          'scheduled_end': day2End.toUtc().toIso8601String(),
        },
        {
          'session_id': 'sameday-1',
          'task_id': 't2',
          'step_title': 'Phiên trong ngày',
          'task_title': 'Đọc sách',
          'status': 'scheduled',
          'scheduled_start': sameDayStart.toUtc().toIso8601String(),
          'scheduled_end': sameDayEnd.toUtc().toIso8601String(),
        },
        {
          'session_id': 'stopped-1',
          'task_id': 't3',
          'step_title': 'Phiên bị đột xuất',
          'task_title': 'Làm đề',
          'status': 'busy',
          'scheduled_start': stoppedStart.toUtc().toIso8601String(),
          'scheduled_end': stoppedEnd.toUtc().toIso8601String(),
        },
      ]);

      await tester.pumpWidget(
        MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: CalendarScreen(client: client),
        ),
      );
      await tester.pumpAndSettle();

      // Open day 14 sheet -> verify overnight start & end dates appear.
      await tester.tap(find.text('14').first);
      await tester.pumpAndSettle();

      final m = now.month.toString().padLeft(2, '0');
      final sheet = find.byType(BottomSheet);
      expect(
        find.descendant(
          of: sheet,
          matching: find.text('13/$m 23:52 – 14/$m 00:05'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: sheet, matching: find.text('Chưa xong')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: sheet,
          matching: find.byIcon(Icons.chevron_right_rounded),
        ),
        findsNothing,
      );

      // Dismiss day 14 sheet and open day 13 sheet.
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();
      await tester.tap(find.text('13').first);
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: sheet,
          matching: find.text('13/$m 23:52 – 14/$m 00:05'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: sheet, matching: find.text('21:30 – 21:55')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: sheet, matching: find.text('Đã dừng')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: sheet, matching: find.text('Chưa xong')),
        findsOneWidget,
      );
      // Only the 1 scheduled session on day 13 shows a chevron.
      expect(
        find.descendant(
          of: sheet,
          matching: find.byIcon(Icons.chevron_right_rounded),
        ),
        findsOneWidget,
      );
    });
  });

  group('TN-08, TN-03, TN-04, TN-01 Mobile Regressions', () {
    testWidgets('TN-08: FocusScreen check-in labels archive button Kho lưu trữ',
        (tester) async {
      final start = DateTime.now().subtract(const Duration(minutes: 25));
      final session = FocusSessionInfo(
        sessionId: 'sess-tn08',
        taskId: 'task-tn08',
        scheduleRevision: 1,
        isLastSessionOfStep: false,
        taskTitle: 'Ôn thi',
        stepTitle: 'Giải đề 1',
        scheduledStart: start,
        scheduledEnd: start.add(const Duration(minutes: 25)),
        workSeconds: 1500,
        restSeconds: 0,
        microTaskText: 'Mở đề số 1',
        segments: const [],
      );
      final focus = _EndedCheckInFocusProvider(
        session: session,
        thoughts: [
          ThoughtRecord(
            clientThoughtId: 'th-1',
            createdAt: DateTime.now(),
            undoDeadlineAt: DateTime.now().add(const Duration(seconds: 5)),
            inputType: 'text',
            textContent: 'Mua vở mới',
          ),
        ],
      );
      final task = TaskProvider();
      final streak = StreakProvider(
        ownerId: 'tn08_u',
        api: ApiClient(bindSession: false),
      );
      addTearDown(focus.dispose);
      addTearDown(task.dispose);
      addTearDown(streak.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<TaskProvider>.value(value: task),
            ChangeNotifierProvider<FocusProvider>.value(value: focus),
            ChangeNotifierProvider<StreakProvider>.value(value: streak),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: const FocusScreen(),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Kho lưu trữ'), findsOneWidget);
      expect(find.text('1'), findsOneWidget);
      expect(find.text('Suy nghĩ'), findsNothing);
    });

    testWidgets(
        'TN-03: FeasibilityScreen displays exact seconds when rounded minutes diverge',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: const FeasibilityScreen(
            requiredMinutes: 14,
            availableMinutes: 7,
            deficitMinutes: 6,
            requiredSeconds: 810,
            availableSeconds: 450,
            deficitSeconds: 360,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.text('Cần 13 phút 30 giây · Rảnh 7 phút 30 giây · Thiếu 6 phút'),
        findsOneWidget,
      );
      expect(find.textContaining('Cần 14 phút'), findsNothing);
    });

    testWidgets(
        'TN-04: CandidateReviewScreen shows loading state when candidate is null and task.isApiBusy is true',
        (tester) async {
      final task = _BusyCandidateTask();
      addTearDown(task.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider<TaskProvider>.value(
          value: task,
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: const CandidateReviewScreen(),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Đang tính lại phương án cho bạn…'), findsOneWidget);
      expect(find.text('Chưa có phương án cho công việc này.'), findsNothing);
      expect(find.text('Quay lại bản nháp'), findsNothing);
    });

    test('TN-01: ProposalBlockers suppresses or rewrites inverted raw date windows',
        () {
      final blockers = ProposalBlockers({
        'confirmable': false,
        'blocking_reasons': [
          {
            'code': 'INSUFFICIENT_AVAILABILITY',
            'message':
                'Từ 2026-12-13T10:00:00+07:00 đến 2026-12-10T23:00:00+07:00 không đủ giờ.',
          },
        ],
      });
      final text = blockers.describe(formatTime: (dt) => '${dt.day}/${dt.month}');
      expect(text, isNot(contains('Từ 10:00 ngày 13/12/2026')));
      expect(text, contains('10/12/2026'));
    });
  });
}
