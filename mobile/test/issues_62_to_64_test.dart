import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/api_session.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/streak_provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/services/adaptation_api.dart';
import 'package:proplan_va/services/calendar_api.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:proplan_va/services/schedule_service.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';

class _SilentPlanSpeaker implements PlanSpeaker {
  @override
  Future<void> speak(String text) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> prefetch(String text) async {}
}

class _SilentPlanCommandListener extends PlanCommandListener {
  @override
  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
  }) async =>
      false;

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}
}

class _NoopVoicePlaybackService extends VoicePlaybackService {
  final spoken = <String>[];
  bool stoppedAfterFeedback = false;

  @override
  Future<VoicePlaybackResult> speakText(String text, {String? voice}) async {
    spoken.add(text);
    return VoicePlaybackResult(VoicePlaybackSource.device, text: text);
  }

  @override
  bool get isSpeaking => false;

  @override
  Future<CheckInPromptPlayback> speakCheckInPrompt({
    required String fallbackText,
    String kind = 'final',
    bool isFinalSessionOfStep = false,
    String? expectedOutput,
    String? sessionOutcome,
    String? voice,
  }) async =>
      CheckInPromptPlayback(
        prompt: const {},
        playback: VoicePlaybackResult(
          VoicePlaybackSource.textOnly,
          text: fallbackText,
        ),
      );

  @override
  Future<void> stop() async {
    if (spoken.isNotEmpty) stoppedAfterFeedback = true;
  }
}

class _StubScheduleApi extends ApiClient {
  _StubScheduleApi({required this.scheduleItems, required this.taskItems})
      : super(bindSession: false);

  final List<Map<String, dynamic>> scheduleItems;
  final List<Map<String, dynamic>> taskItems;

  @override
  Future<Map<String, dynamic>> getData(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) async {
    if (path == '/schedule') {
      return {'items': scheduleItems, 'next_cursor': null};
    }
    if (path == '/tasks') {
      return {'items': taskItems, 'next_cursor': null};
    }
    return {};
  }
}

class _FakeAdaptationApi extends AdaptationApi {
  _FakeAdaptationApi() : super(ApiClient(bindSession: false));

  final List<({String runId, String reason, String? requestText})>
      createdCalls = [];
  final List<Map<String, dynamic>> cachedProposals = [];

  @override
  Future<Map<String, dynamic>> createProposal(
    String runId,
    String reason, {
    String? requestText,
  }) async {
    createdCalls.add((runId: runId, reason: reason, requestText: requestText));
    return {
      'proposal_id': 'prop_busy_1',
      'status': 'pending',
      'trigger_reason': reason,
      'proposal_revision': 1,
    };
  }

  @override
  Future<void> cacheProposal(Map<String, dynamic>? proposal) async {
    if (proposal != null) {
      cachedProposals.add(proposal);
    }
  }
}

class _FakeEndedCheckInFocusProvider extends FocusProvider {
  _FakeEndedCheckInFocusProvider({
    required FocusStage fixedStage,
    required FocusSessionInfo fixedSession,
    String? serverRunId,
    bool canAnswer = true,
  })  : _fixedStage = fixedStage,
        _fixedSession = fixedSession,
        _serverRunId = serverRunId,
        _canAnswer = canAnswer,
        super(
          api: ApiClient(bindSession: false),
          repository: InMemoryRunRepository(),
          voicePlayback: _NoopVoicePlaybackService(),
          ownerId: 'issues_62_64',
        );

  final FocusStage _fixedStage;
  final FocusSessionInfo _fixedSession;
  final String? _serverRunId;
  bool _canAnswer;

  final List<({String outcome, bool? stepCompleted})> answerCalls = [];

  @override
  FocusStage get stage => _fixedStage;

  @override
  FocusSessionInfo? get session => _fixedSession;

  @override
  String? get serverRunId => _serverRunId;

  @override
  bool get hasOpenCheckIn => _fixedStage == FocusStage.ended && _canAnswer;

  @override
  bool get canAnswerCheckIn => _fixedStage == FocusStage.ended && _canAnswer;

  @override
  bool get isActiveRun => _fixedStage == FocusStage.active;

  @override
  int get remainingSeconds => 1200;

  @override
  double get progress => 0.4;

  @override
  Future<void> answerCheckIn(
    String outcome, {
    String? skipScope,
    String? remainingNote,
    bool? stepCompleted,
    bool preserveFocusMode = false,
  }) async {
    answerCalls.add((outcome: outcome, stepCompleted: stepCompleted));
    _canAnswer = false;
    notifyListeners();
  }
}

class _StubTaskProvider extends TaskProvider {
  _StubTaskProvider({
    this.stubCandidate,
    this.stubDeadline,
    List<AvailabilitySlot> slots = const [],
  })  : _slots = slots,
        super(
          planningApi: PlanningApi(
            client: ApiClient(bindSession: false),
            ownerId: 'issues_62_64',
          ),
          calendarApi: CalendarApi(client: ApiClient(bindSession: false)),
          ownerId: 'issues_62_64',
        );

  final PlanCandidateModel? stubCandidate;
  final DateTime? stubDeadline;
  final List<AvailabilitySlot> _slots;

  @override
  PlanCandidateModel? get candidate => stubCandidate;

  @override
  DateTime? get deadline => stubDeadline;

  @override
  List<AvailabilitySlot> get editableAvailabilitySlots => _slots;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    MelbelSnackBarGuard.resetForTest();
  });

  tearDown(() {
    MelbelSnackBarGuard.resetForTest();
    ApiSession.current = null;
  });

  group('Issue #62: Cảnh báo trùng phiên đã chốt ở UF1 & UF2', () {
    test('findOverlappingScheduledSessions ignores completed/cancelled rows',
        () {
      final slotStart = DateTime(2026, 12, 10, 23, 0);
      final slotEnd = DateTime(2026, 12, 11, 0, 0);
      final conflicts = findOverlappingScheduledSessions(
        slotStart,
        slotEnd,
        [
          {
            'session_id': 's1',
            'step_title': 'Học chương La Mã',
            'status': 'scheduled',
            'scheduled_start': DateTime(2026, 12, 10, 23, 0).toIso8601String(),
            'scheduled_end': DateTime(2026, 12, 10, 23, 45).toIso8601String(),
          },
          {
            'session_id': 's2',
            'step_title': 'Đã xong trước đó',
            'status': 'completed',
            'scheduled_start': DateTime(2026, 12, 10, 23, 0).toIso8601String(),
            'scheduled_end': DateTime(2026, 12, 10, 23, 30).toIso8601String(),
          },
          {
            'session_id': 's3',
            'step_title': 'Việc khác',
            'status': 'scheduled',
            'scheduled_start': DateTime(2026, 12, 10, 21, 0).toIso8601String(),
            'scheduled_end': DateTime(2026, 12, 10, 22, 0).toIso8601String(),
          },
        ],
      );
      expect(conflicts, hasLength(1));
      expect(conflicts.single.sessionTitle, 'Học chương La Mã');
      final notice = formatScheduledConflictNotice(conflicts);
      expect(notice, contains('Học chương La Mã'));
      expect(notice, contains('23:00–23:45'));
      expect(notice, contains('phần còn trống'));
    });

    testWidgets(
        'TaskSummaryScreen displays inline notice below conflicting availability slot',
        (tester) async {
      final slotStart = DateTime(2026, 12, 10, 23, 0);
      final slotEnd = DateTime(2026, 12, 11, 0, 0);
      final task = _StubTaskProvider(
        stubDeadline: DateTime(2026, 12, 11, 1, 0),
        slots: [AvailabilitySlot(start: slotStart, end: slotEnd)],
      );
      task.setTitle('Dọn nhà');
      task.setScope('Quét và lau sàn');

      await tester.pumpWidget(
        ChangeNotifierProvider<TaskProvider>.value(
          value: task,
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: TaskSummaryScreen(
              speaker: _SilentPlanSpeaker(),
              listener: _SilentPlanCommandListener(),
              scheduledSessions: [
                {
                  'session_id': 'sess_roman',
                  'step_title': 'Học chương La Mã',
                  'status': 'scheduled',
                  'scheduled_start':
                      DateTime(2026, 12, 10, 23, 0).toIso8601String(),
                  'scheduled_end':
                      DateTime(2026, 12, 10, 23, 45).toIso8601String(),
                },
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const ValueKey('availability-conflict-0')),
        findsOneWidget,
      );
      expect(find.textContaining('Học chương La Mã'), findsOneWidget);
      expect(find.textContaining('23:00–23:45'), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets(
        'CandidateReviewScreen shows overlap reason inside Phần chưa có lịch card',
        (tester) async {
      final slotStart = DateTime(2026, 12, 10, 23, 0);
      final slotEnd = DateTime(2026, 12, 11, 0, 0);
      final candidate = PlanCandidateModel.fromJson({
        'candidate_id': 'cand_62',
        'draft_id': 'draft_62',
        'review_revision': 1,
        'source_summary_revision': 1,
        'source_planning_input_revision': 1,
        'stale': false,
        'source_revisions': const {'summary': 1, 'availability': 1},
        'feasibility': {
          'status': 'infeasible',
          'is_feasible': false,
          'deficit_seconds': 1800,
          'required_seconds': 2700,
          'available_seconds': 900,
        },
        'steps': [
          {
            'client_step_key': 'step_1',
            'title': 'Quét nhà',
            'estimated_base_seconds': 1200,
          },
          {
            'client_step_key': 'step_2',
            'title': 'Lau sàn',
            'estimated_base_seconds': 1500,
          },
        ],
        'sessions': [
          {
            'session_id': 'sess_new_1',
            'client_step_key': 'step_1',
            'scheduled_start': DateTime(2026, 12, 10, 23, 45).toIso8601String(),
            'scheduled_end': DateTime(2026, 12, 11, 0, 0).toIso8601String(),
            'work_seconds': 900,
            'rest_seconds': 0,
            'status': 'scheduled',
          },
        ],
      });
      final task = _StubTaskProvider(
        stubCandidate: candidate,
        stubDeadline: DateTime(2026, 12, 11, 1, 0),
        slots: [AvailabilitySlot(start: slotStart, end: slotEnd)],
      );

      await tester.pumpWidget(
        ChangeNotifierProvider<TaskProvider>.value(
          value: task,
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: CandidateReviewScreen(
              speaker: _SilentPlanSpeaker(),
              listener: _SilentPlanCommandListener(),
              scheduledSessions: [
                {
                  'session_id': 'sess_roman',
                  'step_title': 'Học chương La Mã',
                  'status': 'scheduled',
                  'scheduled_start':
                      DateTime(2026, 12, 10, 23, 0).toIso8601String(),
                  'scheduled_end':
                      DateTime(2026, 12, 10, 23, 45).toIso8601String(),
                },
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.scrollUntilVisible(
        find.text('Phần chưa có lịch'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pump();

      expect(find.text('Phần chưa có lịch'), findsOneWidget);
      expect(find.textContaining('Bước chưa xếp đủ:'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('candidate-conflict-reason')),
        findsOneWidget,
      );
      expect(find.textContaining('Học chương La Mã'), findsOneWidget);
    });
  });

  group('Issue #63: Chỉ hỏi "xong cả bước chưa" ở phiên cuối của bước', () {
    test(
        'ScheduleService marks only chronologically last remaining session of step as final',
        () async {
      final t1 = DateTime(2026, 12, 10, 14, 0).toUtc().toIso8601String();
      final t2 = DateTime(2026, 12, 10, 15, 0).toUtc().toIso8601String();
      final api = _StubScheduleApi(
        scheduleItems: [
          {
            'session_id': 'sess_1',
            'step_id': 'step_a',
            'scheduled_start': t1,
            'scheduled_end': t1,
            'status': 'scheduled',
          },
          {
            'session_id': 'sess_2',
            'step_id': 'step_a',
            'scheduled_start': t2,
            'scheduled_end': t2,
            'status': 'scheduled',
          },
        ],
        taskItems: [
          {
            'task_id': 'task_1',
            'title': 'Ôn thi',
            'revision': 1,
            'steps': [
              {
                'step_id': 'step_a',
                'title': 'Đọc tài liệu',
                'expected_output': 'Tóm tắt 3 trang',
              },
            ],
          },
        ],
      );
      final service = ScheduleService(api);
      final sessions = await service.loadSessions(
        DateTime(2026, 12, 10),
        DateTime(2026, 12, 12),
        includeTitles: true,
      );
      expect(sessions[0]['session_id'], 'sess_1');
      expect(sessions[0]['is_last_session_of_step'], isFalse);
      expect(sessions[1]['session_id'], 'sess_2');
      expect(sessions[1]['is_last_session_of_step'], isTrue);
    });

    testWidgets(
        'Non-final session submits Hoàn thành directly without asking step completion',
        (tester) async {
      final session = FocusSessionInfo(
        sessionId: 'sess_mid',
        scheduleRevision: 1,
        isLastSessionOfStep: false,
        taskTitle: 'Ôn thi',
        stepTitle: 'Đọc chương 1',
        scheduledStart: DateTime.now().subtract(const Duration(minutes: 25)),
        scheduledEnd: DateTime.now(),
        workSeconds: 1500,
        restSeconds: 0,
        microTaskText: 'Mở PDF',
        segments: const [],
      );
      final focus = _FakeEndedCheckInFocusProvider(
        fixedStage: FocusStage.ended,
        fixedSession: session,
        serverRunId: 'run_mid',
      );
      final streak = StreakProvider(
        api: ApiClient(bindSession: false),
        ownerId: 'issues_62_64',
      );

      await tester.pumpWidget(
        MultiProvider(
          providers: [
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

      await tester.tap(find.text('Hoàn thành'));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('focus-inline-step-completion')),
        findsNothing,
      );
      expect(find.text('Phiên cuối của bước'), findsNothing);
      expect(focus.answerCalls, [(outcome: 'completed', stepCompleted: null)]);
      expect(find.byType(NextFocusActionScreen), findsOneWidget);
    });

    testWidgets(
        'Final session asks "Xong luôn bước X chưa?" inline on same screen before submitting',
        (tester) async {
      final session = FocusSessionInfo(
        sessionId: 'sess_final',
        scheduleRevision: 1,
        isLastSessionOfStep: true,
        taskTitle: 'Ôn thi',
        stepTitle: 'Đọc chương 2',
        scheduledStart: DateTime.now().subtract(const Duration(minutes: 25)),
        scheduledEnd: DateTime.now(),
        workSeconds: 1500,
        restSeconds: 0,
        microTaskText: 'Mở PDF',
        segments: const [],
      );
      final focus = _FakeEndedCheckInFocusProvider(
        fixedStage: FocusStage.ended,
        fixedSession: session,
        serverRunId: 'run_final',
      );
      final streak = StreakProvider(
        api: ApiClient(bindSession: false),
        ownerId: 'issues_62_64',
      );

      await tester.pumpWidget(
        MultiProvider(
          providers: [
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

      await tester.tap(find.text('Hoàn thành'));
      await tester.pumpAndSettle();

      expect(focus.answerCalls, isEmpty);
      expect(find.text('Phiên cuối của bước'), findsNothing);
      expect(
        find.byKey(const ValueKey('focus-inline-step-completion')),
        findsOneWidget,
      );
      expect(
        find.text("Xong luôn bước 'Đọc chương 2' chưa?"),
        findsOneWidget,
      );

      await tester.tap(find.text('Đã xong bước'));
      await tester.pumpAndSettle();

      expect(focus.answerCalls, [(outcome: 'completed', stepCompleted: true)]);
      expect(find.byType(NextFocusActionScreen), findsOneWidget);
    });
  });

  group('Issue #64: Đột xuất thoát ngay + SnackBar + tạo đề xuất dời lịch',
      () {
    testWidgets(
        'Tapping Đột xuất exits immediately, shows feedback SnackBar, and creates pending_approval proposal',
        (tester) async {
      final session = FocusSessionInfo(
        sessionId: 'sess_busy',
        scheduleRevision: 1,
        taskId: 'task_busy_1',
        taskTitle: 'Làm báo cáo',
        stepTitle: 'Viết mở bài',
        scheduledStart: DateTime.now().subtract(const Duration(minutes: 10)),
        scheduledEnd: DateTime.now().add(const Duration(minutes: 15)),
        workSeconds: 1500,
        restSeconds: 0,
        microTaskText: 'Mở file Word',
        segments: const [],
      );
      final focus = _FakeEndedCheckInFocusProvider(
        fixedStage: FocusStage.ended,
        fixedSession: session,
        serverRunId: 'run_busy_1',
      );
      final fakeAdaptation = _FakeAdaptationApi();
      final streak = StreakProvider(
        api: ApiClient(bindSession: false),
        ownerId: 'issues_62_64',
      );

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<FocusProvider>.value(value: focus),
            ChangeNotifierProvider<StreakProvider>.value(value: streak),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) =>
                              FocusScreen(adaptationApi: fakeAdaptation),
                        ),
                      );
                    },
                    child: const Text('Mở Focus'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Mở Focus'));
      await tester.pumpAndSettle();
      expect(find.byType(FocusScreen), findsOneWidget);

      await tester.tap(find.text('Đột xuất'));
      await tester.pumpAndSettle();

      expect(focus.answerCalls, [(outcome: 'busy', stepCompleted: null)]);
      expect(find.byType(FocusScreen), findsNothing);
      final voice = focus.voicePlayback as _NoopVoicePlaybackService;
      expect(voice.spoken, ['Đã ghi bận đột xuất. Giữ nguyên lịch hiện tại.']);
      expect(voice.stoppedAfterFeedback, isFalse);
      expect(
        find.text('Đã ghi bận đột xuất. Giữ nguyên lịch hiện tại.'),
        findsOneWidget,
      );
      expect(find.text('Xem lịch bù'), findsOneWidget);
      expect(fakeAdaptation.createdCalls, hasLength(1));
      expect(fakeAdaptation.createdCalls.single.runId, 'run_busy_1');
      expect(fakeAdaptation.createdCalls.single.reason, 'checkin_busy');
      expect(fakeAdaptation.cachedProposals, hasLength(1));
    });
  });
}
