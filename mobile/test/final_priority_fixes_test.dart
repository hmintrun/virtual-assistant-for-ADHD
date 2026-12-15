import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/streak_provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/repositories/local_outbox_repository.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/screens/home_screen.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/services/adaptation_api.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:proplan_va/services/voice_playback_service.dart';

class _FakePlanSpeaker implements PlanSpeaker {
  final List<String> spoken = <String>[];
  int stops = 0;

  @override
  Future<void> prefetch(String text) async {}

  @override
  Future<void> speak(String text) async => spoken.add(text);

  @override
  Future<void> stop() async => stops++;
}

class _FakeDeviceSpeaker implements DeviceSpeaker {
  final List<String> spoken = <String>[];
  int stops = 0;

  @override
  Future<bool> speak(String text) async {
    spoken.add(text);
    return true;
  }

  @override
  Future<void> stop() async => stops++;
}

class _SilentAudioSink implements VoiceAudioSink {
  @override
  Future<void> playBytes(Uint8List bytes, {String? mimeType}) async {}

  @override
  Future<void> stop() async {}
}

VoicePlaybackService _deviceVoice(_FakeDeviceSpeaker device) =>
    VoicePlaybackService(
      post: (_, __) async => throw const ApiException('offline'),
      audioSink: _SilentAudioSink(),
      deviceSpeaker: device,
      cache: MemoryTtsAudioCache(),
    );

class _CheckInEndedFocus extends FocusProvider {
  _CheckInEndedFocus({
    required FocusSessionInfo session,
    bool endedNaturally = false,
    super.voicePlayback,
    this.requiresReplan = false,
    String? customRunError,
    FocusStage fixedStage = FocusStage.ended,
  })  : _fixedSession = session,
        _fixedStage = fixedStage,
        _customRunError = customRunError,
        super(
          api: ApiClient(bindSession: false),
          repository: InMemoryRunRepository(),
          outboxRepository: InMemoryOutboxRepository(),
          ownerId: 'final-test',
        );

  final FocusSessionInfo _fixedSession;
  final FocusStage _fixedStage;
  final bool requiresReplan;
  final String? _customRunError;
  bool answered = false;

  @override
  FocusStage get stage => _fixedStage;

  @override
  FocusSessionInfo? get session => _fixedSession;

  @override
  String? get serverRunId =>
      _fixedStage == FocusStage.ended ? 'run-final-1' : null;

  @override
  bool get hasOpenCheckIn => _fixedStage == FocusStage.ended && !answered;

  @override
  bool get canAnswerCheckIn => _fixedStage == FocusStage.ended && !answered;

  @override
  bool get startRequiresReplan => requiresReplan;

  @override
  String? get runErrorCode => requiresReplan ? 'START_REQUIRES_REPLAN' : null;

  @override
  String? get runError => _customRunError;

  @override
  Future<void> answerCheckIn(
    String outcome, {
    String? skipScope,
    String? remainingNote,
    bool? stepCompleted,
  }) async {
    answered = true;
    notifyListeners();
  }
}

class _ProposalApiStub extends AdaptationApi {
  _ProposalApiStub(this._proposal) : super(ApiClient(bindSession: false));
  final Map<String, dynamic> _proposal;

  @override
  Future<Map<String, dynamic>> proposal(String id) async => _proposal;

  @override
  Future<Map<String, dynamic>> createProposal(
    String runId,
    String reason, {
    String? requestText,
  }) async =>
      _proposal;

  @override
  Future<Map<String, dynamic>> createProposalForTask({
    required String taskId,
    required String reason,
    Map<String, int>? sourceRevisions,
    List<String>? allowedTaskIds,
    String? requestText,
    Map<String, dynamic>? manualEdits,
  }) async =>
      _proposal;
}

FocusSessionInfo _sampleSession({DateTime? start}) {
  final s = start ?? DateTime.now().add(const Duration(minutes: 45));
  return FocusSessionInfo(
    sessionId: 'sess-final-1',
    taskId: 'task-final-1',
    taskTitle: 'Viết báo cáo',
    stepTitle: 'Tổng hợp kết quả',
    scheduledStart: s,
    scheduledEnd: s.add(const Duration(minutes: 25)),
    workSeconds: 1500,
    restSeconds: 0,
    microTaskText: 'Mở file nháp',
    segments: const [],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  group('htan2612 UI/UX batch — #187-#192, #194, #207', () {
    testWidgets(
        'A3 (#189): ScheduleComparisonScreen auto-speak recap & stop on exit',
        (tester) async {
      final speaker = _FakePlanSpeaker();
      final now = DateTime.now().add(const Duration(hours: 2));
      final prop = {
        'proposal_id': 'prop-b2',
        'proposal_revision': 1,
        'status': 'pending',
        'target_task_id': 'task-1',
        'feasibility': {'status': 'feasible', 'confirmable': true},
        'proposed_changes': {
          'sessions_to_add': [
            {
              'after': {
                'start': now.toUtc().toIso8601String(),
                'end': now
                    .add(const Duration(minutes: 25))
                    .toUtc()
                    .toIso8601String(),
              },
            },
          ],
        },
      };
      await tester.pumpWidget(
        MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: ScheduleComparisonScreen(
            reason: 'Xem bù',
            trigger: 'checkin_busy',
            proposalId: 'prop-b2',
            api: _ProposalApiStub(prop),
            speaker: speaker,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(speaker.spoken, hasLength(1));
      expect(speaker.spoken.single, contains('Mình đã xếp'));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(speaker.stops, greaterThanOrEqualTo(1));
    });

    testWidgets('A2 + A4 + A5 + A6: FocusScreen UI/UX polish', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // A5
      final remFocus = _CheckInEndedFocus(
        session: _sampleSession(
          start: DateTime.now().add(const Duration(minutes: 45)),
        ),
        endedNaturally: false,
        fixedStage: FocusStage.reminder,
      );
      addTearDown(remFocus.dispose);
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<FocusProvider>.value(value: remFocus),
            ChangeNotifierProvider<StreakProvider>(
              create: (_) => StreakProvider(
                api: ApiClient(bindSession: false),
                ownerId: 'a5',
              ),
            ),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: const FocusScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Khởi động 2 phút'), findsOneWidget);
      expect(find.text('Bắt đầu phiên chính'), findsOneWidget);
      expect(find.text('Xem màn khóa'), findsNothing);
      expect(find.text('Xem phiên'), findsNothing);

      // A6
      expect(
        humanizeFocusRunError('vi phạm khoảng cách tối thiểu 15 phút'),
        isNot(contains('vi phạm')),
      );
      expect(
        humanizeFocusRunError('Bước trước đó của công việc chưa hoàn thành'),
        contains('Bước trước vẫn đang chờ xử lý'),
      );
      final blockedFocus = _CheckInEndedFocus(
        session: _sampleSession(start: DateTime.now()),
        endedNaturally: false,
        fixedStage: FocusStage.ready,
        requiresReplan: true,
        customRunError: 'vi phạm khoảng cách tối thiểu 15 phút',
      );
      addTearDown(blockedFocus.dispose);
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<FocusProvider>.value(value: blockedFocus),
            ChangeNotifierProvider<StreakProvider>(
              create: (_) => StreakProvider(
                api: ApiClient(bindSession: false),
                ownerId: 'a6',
              ),
            ),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: const FocusScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Mở đề xuất xếp lại lịch'), findsOneWidget);
      expect(find.textContaining('Bắt đầu đếm giờ'), findsNothing);

      // A2 + A4
      final device = _FakeDeviceSpeaker();
      final voice = _deviceVoice(device);
      final endedFocus = _CheckInEndedFocus(
        session: _sampleSession(start: DateTime.now()),
        endedNaturally: false,
        voicePlayback: voice,
      );
      addTearDown(endedFocus.dispose);
      final makeupTime = DateTime(2026, 12, 16, 16, 7);
      final busyApi = _ProposalApiStub({
        'proposal_id': 'prop-busy-a4',
        'proposal_revision': 1,
        'status': 'pending',
        'target_task_id': 'task-final-1',
        'feasibility': {'status': 'feasible', 'confirmable': true},
        'proposed_changes': {
          'sessions_to_add': [
            {
              'after': {
                'start': makeupTime.toUtc().toIso8601String(),
                'end': makeupTime
                    .add(const Duration(minutes: 25))
                    .toUtc()
                    .toIso8601String(),
              },
            },
          ],
        },
      });
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<FocusProvider>.value(value: endedFocus),
            ChangeNotifierProvider<StreakProvider>(
              create: (_) => StreakProvider(
                api: ApiClient(bindSession: false),
                ownerId: 'a4',
              ),
            ),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => FocusScreen(adaptationApi: busyApi),
                      ),
                    ),
                    child: const Text('Go'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Go'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('checkin-primary-mic')), findsOneWidget);
      expect(find.byKey(const ValueKey('checkin-more-menu')), findsOneWidget);
      expect(find.text('Sửa giờ'), findsNothing);

      await tester.tap(find.text('Đột xuất'));
      await tester.pumpAndSettle();
      expect(find.text('Mình đã xếp phần còn lại lúc 16:07.'), findsOneWidget);
      expect(find.text('Xem lịch bù'), findsOneWidget);
      expect(device.spoken.last, 'Mình đã xếp phần còn lại lúc 16:07.');
    });

    testWidgets(
        'A3: ScheduleComparisonScreen hides budget breakdown until info icon tapped',
        (tester) async {
      final speaker = _FakePlanSpeaker();
      final prop = {
        'proposal_id': 'prop-a3',
        'proposal_revision': 1,
        'status': 'pending',
        'target_task_id': 'task-a3',
        'feasibility': {
          'status': 'infeasible',
          'confirmable': false,
          'required_seconds': 2400,
          'available_seconds': 1200,
          'deficit_seconds': 1200,
        },
        'proposed_changes': <String, dynamic>{},
      };
      await tester.pumpWidget(
        MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: ScheduleComparisonScreen(
            reason: 'Thiếu giờ',
            proposalId: 'prop-a3',
            api: _ProposalApiStub(prop),
            speaker: speaker,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('comparison-budget-info-toggle')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('comparison-budget-breakdown')),
          findsNothing);

      await tester
          .tap(find.byKey(const ValueKey('comparison-budget-info-toggle')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('comparison-budget-breakdown')),
          findsOneWidget);
      expect(find.text('Vì sao cần điều chỉnh?'), findsOneWidget);
    });

    testWidgets(
        'A8: Draft resume opens TaskSummaryScreen directly, reads end_at & shortens long title',
        (tester) async {
      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(
          onRequest: (options, handler) => handler.resolve(Response(
            requestOptions: options,
            statusCode: 200,
            data: {'data': {'sessions': <dynamic>[], 'items': <dynamic>[]}},
          )),
        ));
      final task = TaskProvider(
        planningApi: PlanningApi(client: ApiClient(dio: dio)),
        ownerId: 'a8',
      );
      addTearDown(task.dispose);
      const rawLong =
          'Làm báo cáo tổng kết đồ án tốt nghiệp môn trí tuệ nhân tạo cho tuần sau rồi nộp cho giảng viên hướng dẫn trước thứ sáu';
      final endAt =
          DateTime.now().add(const Duration(days: 2)).toUtc().toIso8601String();
      await task.openServerDraft(PlanningDraftModel.fromJson({
        'draft_id': 'd-a8',
        'stage': 'collecting',
        'raw_input': rawLong,
        'summary': {
          'title': rawLong,
          'scope': '20 trang',
          'time_constraint': {'end_at': endAt},
        },
      }));
      expect(task.deadline, isNotNull);
      expect(task.title.length, lessThanOrEqualTo(60));
      expect(task.title, endsWith('…'));

      final speaker = _FakePlanSpeaker();
      CandidateReviewScreen.debugDefaultSpeaker = speaker;
      addTearDown(() => CandidateReviewScreen.debugDefaultSpeaker = null);

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<TaskProvider>.value(value: task),
            ChangeNotifierProvider<FocusProvider>(
              create: (_) => FocusProvider(
                api: ApiClient(dio: dio),
                ownerId: 'a8-focus',
              ),
            ),
            ChangeNotifierProvider<StreakProvider>(
              create: (_) => StreakProvider(
                api: ApiClient(dio: dio),
                ownerId: 'a8-streak',
              ),
            ),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: const HomeScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final resume = find.text('Làm tiếp bản nháp');
      await tester.ensureVisible(resume);
      await tester.tap(resume);
      await tester.pumpAndSettle();
      expect(find.byType(TaskSummaryScreen), findsOneWidget);
    });
  });
}
