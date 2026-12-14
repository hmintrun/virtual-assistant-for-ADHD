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
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/screens/uf2_screens.dart';
import 'package:proplan_va/services/audio_recorder_service.dart';
import 'package:proplan_va/services/availability_start_hint.dart';
import 'package:proplan_va/services/plan_voice_summary.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:proplan_va/services/voice_two_tier_service.dart';

class _SilentSpeaker implements PlanSpeaker {
  @override
  Future<void> prefetch(String text) async {}

  @override
  Future<void> speak(String text) async {}

  @override
  Future<void> stop() async {}
}

class _SilentVoicePlayback extends Fake implements VoicePlaybackService {
  @override
  bool get isSpeaking => false;

  @override
  Future<VoicePlaybackResult> speakText(String text, {String? voice}) async =>
      VoicePlaybackResult(VoicePlaybackSource.textOnly, text: text);

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}
}

class _StubPlanTask extends TaskProvider {
  _StubPlanTask(this._candidate, {DateTime? deadline})
      : _deadlineOverride = deadline;

  final PlanCandidateModel _candidate;
  final DateTime? _deadlineOverride;

  @override
  PlanCandidateModel? get candidate => _candidate;

  @override
  String get title => 'Kế hoạch mẫu';

  @override
  DateTime? get deadline => _deadlineOverride;
}

class _SummaryClarificationTask extends TaskProvider {
  _SummaryClarificationTask({
    required PlanningDraftModel initialDraft,
    required this.rawInputText,
    required DateTime initialDeadline,
  })  : _currentDraft = initialDraft,
        _initialDeadline = initialDeadline,
        super(planningApi: PlanningApi(client: ApiClient(bindSession: false)));

  final PlanningDraftModel _currentDraft;
  final String rawInputText;
  final DateTime _initialDeadline;
  final List<String> submittedClarifications = <String>[];

  @override
  PlanningDraftModel? get draft => _currentDraft;

  @override
  String get inputText => rawInputText;

  @override
  String get title => _currentDraft.title;

  @override
  String get scope => _currentDraft.scope;

  @override
  DateTime? get deadline => _initialDeadline;

  @override
  bool get canPlan => false;

  @override
  Future<void> refreshCalendarReviews() async {}

  @override
  Future<void> submitClarification(String message) async {
    submittedClarifications.add(message);
  }
}

class _FakeCommandListener implements PlanCommandListener {
  void Function(String words, bool isFinal)? _onWords;

  @override
  ValueListenable<String?>? get statusNotice => null;

  @override
  bool get isProcessing => false;

  @override
  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
  }) async {
    _onWords = onWords;
    return true;
  }

  void emitFinal(String words) {
    _onWords?.call(words, true);
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> cancel() async {}

  @override
  Future<void> dispose() async {}
}

class _CheckInFocus extends FocusProvider {
  _CheckInFocus()
      : super(
          api: ApiClient(bindSession: false),
          repository: InMemoryRunRepository(),
          voicePlayback: _SilentVoicePlayback(),
          ownerId: 'issue-206-focus',
        );

  final List<(String outcome, String? remainingNote, bool? stepCompleted)>
      answers = [];

  @override
  bool get canAnswerCheckIn => true;

  @override
  FocusStage get stage => FocusStage.ended;

  @override
  String? get serverRunId => 'run-206';

  @override
  final FocusSessionInfo session = FocusSessionInfo(
    sessionId: 'sess-206',
    taskTitle: 'Viết báo cáo',
    stepTitle: 'Tổng hợp kết quả',
    scheduledStart: DateTime(2026, 12, 14, 14, 0),
    scheduledEnd: DateTime(2026, 12, 14, 14, 30),
    workSeconds: 1800,
    restSeconds: 0,
    microTaskText: 'Mở file',
    segments: const [],
  );

  @override
  Future<void> answerCheckIn(
    String outcome, {
    String? skipScope,
    String? remainingNote,
    bool? stepCompleted,
  }) async {
    answers.add((outcome, remainingNote, stepCompleted));
  }
}

class _FakeCheckInRecorder extends Fake implements Uf1VoiceRecorderService {
  bool _recording = false;

  @override
  bool get isRecording => _recording;

  @override
  bool get isFinalizing => false;

  @override
  bool get isStarting => false;

  @override
  void Function(ThoughtRecording recording)? onAutoStopped;

  @override
  void Function(RecorderException error)? onAutoStopFailed;

  @override
  void Function(double db, bool hasSpeech)? onAmplitudeLevel;

  @override
  Future<void> start({Duration maxDuration = const Duration(seconds: 45)}) async {
    _recording = true;
  }

  @override
  Future<ThoughtRecording> stopAndFinalize() async {
    _recording = false;
    return const ThoughtRecording(
      path: 'fake_checkin.m4a',
      duration: Duration(seconds: 2),
      sizeBytes: 2048,
    );
  }

  @override
  Future<void> deleteRecording(String path) async {}

  @override
  Future<void> cancel() async {
    _recording = false;
  }

  @override
  Future<void> dispose() async {}
}

class _FakeCheckInStt extends TwoTierSttService {
  _FakeCheckInStt(this.result)
      : super(
          backend: (_, {required recordingId, thoughtId}) async => result,
        );

  final TwoTierTranscript result;

  @override
  Future<TwoTierTranscript> transcribeTwoTier(
    String path, {
    required String recordingId,
    String? thoughtId,
  }) async =>
      result;
}

Map<String, dynamic> _sessionJson(int idx, int workSec, int restSec) {
  final start = DateTime(2099, 5, 1 + idx, 9, 0);
  return {
    'session_id': 's-$idx',
    'client_step_key': 'k$idx',
    'scheduled_start': start.toUtc().toIso8601String(),
    'scheduled_end':
        start.add(Duration(seconds: workSec + restSec)).toUtc().toIso8601String(),
    'work_seconds': workSec,
    'rest_seconds': restSec,
    'duration_seconds': workSec + restSec,
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    FlutterSecureStorage.setMockInitialValues(<String, String>{});
  });

  group('#193 — UF2 unified duration, precision & blocking reasons', () {
    testWidgets(
        '4 steps 169m work + 24m rest = single 193 phút total + backend breakdown lines',
        (tester) async {
      final candidate = PlanCandidateModel.fromJson({
        'candidate_id': 'cand-193-1',
        'draft_id': 'draft-193-1',
        'review_revision': 1,
        'source_summary_revision': 1,
        'source_planning_input_revision': 1,
        'feasibility': {
          'status': 'feasible',
          'fully_scheduled': true,
          'required_seconds': 11580,
          'available_seconds': 18000,
          'deficit_seconds': 0,
          'unscheduled_seconds': 0,
          'breakdown': {
            'summary_lines': [
              'Tổng thời lượng các phiên là 193 phút (169 phút làm việc + 24 phút nghỉ trong phiên).',
              'Quỹ giờ rảnh thực tế khả dụng là 300 phút.',
            ],
          },
        },
        'steps': [
          for (var i = 0; i < 4; i++)
            {
              'client_step_key': 'k$i',
              'title': 'Bước ${i + 1}',
              'expected_output': 'Ghi chú',
              'estimated_base_seconds': i == 3 ? 2580 : 2520,
            },
        ],
        'sessions': [
          _sessionJson(0, 2520, 360),
          _sessionJson(1, 2520, 360),
          _sessionJson(2, 2520, 360),
          _sessionJson(3, 2580, 360),
        ],
      });
      final task = _StubPlanTask(candidate);
      addTearDown(task.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider<TaskProvider>.value(
          value: task,
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: CandidateReviewScreen(speaker: _SilentSpeaker()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('4 phiên · 193 phút'), findsOneWidget);
      expect(find.text('Ước lượng toàn kế hoạch · 193 phút'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('plan-estimation-rationale')));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('193 phút (169 phút làm việc + 24 phút nghỉ trong phiên)'),
        findsOneWidget,
      );
    });

    testWidgets('901s * 1.2 = 1082s renders exact 18 phút 2 giây without 1-minute drift',
        (tester) async {
      final candidate = PlanCandidateModel.fromJson({
        'candidate_id': 'cand-193-2',
        'draft_id': 'draft-193-2',
        'review_revision': 1,
        'source_summary_revision': 1,
        'source_planning_input_revision': 1,
        'feasibility': {
          'status': 'feasible',
          'fully_scheduled': true,
          'required_seconds': 1082,
          'available_seconds': 1800,
          'deficit_seconds': 0,
          'unscheduled_seconds': 0,
        },
        'steps': [
          {
            'client_step_key': 'k0',
            'title': 'Đọc nhanh tài liệu',
            'expected_output': 'Ghi chú',
            'estimated_base_seconds': 901,
            'buffered_work_seconds': 1082,
          },
        ],
        'sessions': [
          _sessionJson(0, 1082, 0),
        ],
      });
      final task = _StubPlanTask(candidate);
      addTearDown(task.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider<TaskProvider>.value(
          value: task,
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: CandidateReviewScreen(speaker: _SilentSpeaker()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('1 phiên · 18 phút 2 giây'), findsOneWidget);
      expect(
        find.text('Ước lượng toàn kế hoạch · 18 phút 2 giây'),
        findsOneWidget,
      );
    });

    testWidgets(
        'Two 9-minute steps + 15-minute gap in 30m shows unscheduled 3m + transition cause, NOT "Thiếu 15 phút"',
        (tester) async {
      tester.view.physicalSize = const Size(430, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      const blockingMsg =
          'Còn 3 phút làm việc chưa xếp được. Giữa các phiên cần 15 phút chuyển tiếp nên không xếp đủ trong 30 phút rảnh trước hạn.';
      final candidate = PlanCandidateModel.fromJson({
        'candidate_id': 'cand-193-3',
        'draft_id': 'draft-193-3',
        'review_revision': 1,
        'source_summary_revision': 1,
        'source_planning_input_revision': 1,
        'feasibility': {
          'status': 'search_inconclusive',
          'fully_scheduled': false,
          'required_seconds': null,
          'available_seconds': 1800,
          'deficit_seconds': 0,
          'unscheduled_seconds': 180,
          'unscheduled_step_keys': ['k1'],
          'blocking_reasons': [
            {
              'code': 'FRAGMENTED_FREE_SLOTS',
              'message': blockingMsg,
            },
          ],
        },
        'steps': [
          {
            'client_step_key': 'k0',
            'title': 'Bước 1',
            'expected_output': 'Ghi chú',
            'estimated_base_seconds': 540,
          },
          {
            'client_step_key': 'k1',
            'title': 'Bước 2',
            'expected_output': 'Ghi chú',
            'estimated_base_seconds': 540,
          },
        ],
        'sessions': [
          _sessionJson(0, 900, 0),
        ],
      });
      final task = _StubPlanTask(candidate);
      addTearDown(task.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider<TaskProvider>.value(
          value: task,
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: CandidateReviewScreen(speaker: _SilentSpeaker()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('candidate-deficit-reason')),
        findsOneWidget,
      );
      expect(find.textContaining('Còn 3 phút làm việc chưa xếp được'),
          findsOneWidget);
      expect(find.textContaining('Thiếu 15 phút'), findsNothing);

      await tester.tap(find.text('Nới hạn hoặc thêm giờ rảnh'));
      await tester.pumpAndSettle();

      expect(find.byType(FeasibilityScreen), findsOneWidget);
      expect(find.text('Rảnh 30 phút · Chưa xếp 3 phút'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('feasibility-blocking-reason')),
        findsOneWidget,
      );
      expect(find.textContaining('chuyển tiếp'), findsOneWidget);
      expect(find.textContaining('Thiếu 15 phút'), findsNothing);
    });

    testWidgets(
        '45m work in 30m shows real deficit 15m and exact explanation on CandidateReviewScreen and FeasibilityScreen',
        (tester) async {
      tester.view.physicalSize = const Size(430, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      const deficitMsg =
          'Thiếu ít nhất 15 phút vì cần 45 phút làm việc nhưng chỉ còn 30 phút rảnh trước hạn.';
      final candidate = PlanCandidateModel.fromJson({
        'candidate_id': 'cand-193-4',
        'draft_id': 'draft-193-4',
        'review_revision': 1,
        'source_summary_revision': 1,
        'source_planning_input_revision': 1,
        'feasibility': {
          'status': 'infeasible',
          'fully_scheduled': false,
          'required_seconds': 2700,
          'available_seconds': 1800,
          'deficit_seconds': 900,
          'unscheduled_seconds': 1200,
          'unscheduled_step_keys': ['k0'],
          'blocking_reasons': [
            {
              'code': 'TOTAL_DEFICIT',
              'message': deficitMsg,
            },
          ],
        },
        'steps': [
          {
            'client_step_key': 'k0',
            'title': 'Ôn tập chuyên đề',
            'expected_output': 'Hoàn thành đề',
            'estimated_base_seconds': 2700,
          },
        ],
        'sessions': [
          _sessionJson(0, 1500, 0),
        ],
      });
      final task = _StubPlanTask(candidate);
      addTearDown(task.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider<TaskProvider>.value(
          value: task,
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: CandidateReviewScreen(speaker: _SilentSpeaker()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text(deficitMsg), findsOneWidget);

      await tester.tap(find.text('Nới hạn hoặc thêm giờ rảnh'));
      await tester.pumpAndSettle();

      expect(
        find.text('Cần 45 phút · Rảnh 30 phút · Thiếu 15 phút'),
        findsOneWidget,
      );
      expect(find.text(deficitMsg), findsOneWidget);
    });
  });

  group('#206 — UF5 data.checkin_hint confirmation & UF1 relative availability', () {
    test('VoiceTranscriptionResult parses valid checkin_hint and drops when lowConfidence',
        () {
      final valid = VoiceTranscriptionResult.fromJson({
        'text': 'Tôi hoàn thành 50%.',
        'input_source': 'voice',
        'low_confidence': false,
        'checkin_hint': {
          'session_outcome': 'partial',
          'completed_percent': 50,
          'remaining_percent': 50,
          'remaining_note': 'Còn 50% công việc.',
        },
      });
      expect(valid.checkInHint, isNotNull);
      expect(valid.checkInHint!.sessionOutcome, 'partial');
      expect(valid.checkInHint!.completedPercent, 50);
      expect(valid.checkInHint!.remainingPercent, 50);
      expect(valid.checkInHint!.remainingNote, 'Còn 50% công việc.');

      final lowConf = VoiceTranscriptionResult.fromJson({
        'text': 'Tôi hoàn thành 50%.',
        'input_source': 'voice',
        'low_confidence': true,
        'checkin_hint': {
          'session_outcome': 'partial',
          'completed_percent': 50,
          'remaining_percent': 50,
          'remaining_note': 'Còn 50% công việc.',
        },
      });
      expect(lowConf.checkInHint, isNull);
    });

    testWidgets(
        'UF5 STT checkin_hint opens confirmation screen without auto-saving and sends partial on confirm',
        variant: const TargetPlatformVariant(<TargetPlatform>{
          TargetPlatform.android,
        }),
        (tester) async {

      Future<void> pumpCheckIn(_CheckInFocus focus, TwoTierTranscript transcript) async {
        final recorder = _FakeCheckInRecorder();
        final stt = _FakeCheckInStt(transcript);
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<FocusProvider>.value(value: focus),
              ChangeNotifierProvider<StreakProvider>(
                create: (_) => StreakProvider(
                  api: ApiClient(bindSession: false),
                  ownerId: 's-206',
                ),
              ),
            ],
            child: MaterialApp(
              key: ValueKey(focus),
              theme: MelbelTheme.themeFor(isDark: false),
              home: FocusScreen(
                checkInRecorder: recorder,
                checkInStt: stt,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Nói'));
        await tester.pump();
        await tester.tap(find.text('Dừng'));
        await tester.pumpAndSettle();
      }

      // Case 1: confirm backend 50% hint -> sends partial + remaining_note
      final focusConfirm = _CheckInFocus();
      addTearDown(focusConfirm.dispose);
      await pumpCheckIn(
        focusConfirm,
        const TwoTierTranscript(
          text: 'Tôi hoàn thành 50%.',
          checkInHint: CheckInVoiceHint(
            sessionOutcome: 'partial',
            completedPercent: 50,
            remainingPercent: 50,
            remainingNote: 'Còn 50% công việc.',
          ),
        ),
      );
      expect(find.byType(UnfinishedReviewScreen), findsOneWidget);
      expect(focusConfirm.answers, isEmpty);
      expect(find.text('Đã làm 50%, còn 50%'), findsOneWidget);
      expect(find.text('Còn bao nhiêu việc?'), findsNothing);
      expect(find.text('Còn 50% công việc.'), findsOneWidget);

      await tester.tap(find.text('Ghi nhận tiến độ'));
      await tester.pumpAndSettle();
      expect(
        focusConfirm.answers,
        [('partial', 'Còn 50% công việc.', null)],
      );

      // Case 2: change chip to Còn ít -> sends incomplete + Còn ít
      final focusChange = _CheckInFocus();
      addTearDown(focusChange.dispose);
      await pumpCheckIn(
        focusChange,
        const TwoTierTranscript(
          text: 'Mình làm được một nửa rồi',
          checkInHint: CheckInVoiceHint(
            sessionOutcome: 'partial',
            completedPercent: 50,
            remainingPercent: 50,
            remainingNote: 'Còn 50% công việc.',
          ),
        ),
      );
      await tester.tap(find.widgetWithText(ChoiceChip, 'Còn ít'));
      await tester.pump();
      await tester.tap(find.text('Ghi nhận tiến độ'));
      await tester.pumpAndSettle();
      expect(focusChange.answers, [('incomplete', 'Còn ít', null)]);

      // Case 3: back button -> does not save
      final focusBack = _CheckInFocus();
      addTearDown(focusBack.dispose);
      await pumpCheckIn(
        focusBack,
        const TwoTierTranscript(
          text: 'Tôi hoàn thành 50%.',
          checkInHint: CheckInVoiceHint(
            sessionOutcome: 'partial',
            completedPercent: 50,
            remainingPercent: 50,
            remainingNote: 'Còn 50% công việc.',
          ),
        ),
      );
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(focusBack.answers, isEmpty);

      // Case 4: negation / null hint -> never opens UnfinishedReviewScreen or saves
      final focusNeg = _CheckInFocus();
      addTearDown(focusNeg.dispose);
      await pumpCheckIn(
        focusNeg,
        const TwoTierTranscript(
          text: 'Mình chưa làm được một nửa',
          checkInHint: null,
        ),
      );
      expect(find.byType(UnfinishedReviewScreen), findsNothing);
      expect(focusNeg.answers, isEmpty);

      // Case 5: lowConfidence -> shows retry hint, never opens UnfinishedReviewScreen
      final focusLow = _CheckInFocus();
      addTearDown(focusLow.dispose);
      await pumpCheckIn(
        focusLow,
        const TwoTierTranscript(
          text: 'Tôi hoàn thành 50%.',
          lowConfidence: true,
          checkInHint: CheckInVoiceHint(
            sessionOutcome: 'partial',
            completedPercent: 50,
            remainingPercent: 50,
            remainingNote: 'Còn 50% công việc.',
          ),
        ),
      );
      expect(find.byType(UnfinishedReviewScreen), findsNothing);
      expect(focusLow.answers, isEmpty);
    });

    test('UF1 availabilityStartHintFromQuestion and relative delay match backend #209',
        () {
      final now = DateTime(2026, 11, 18, 9, 0);
      expect(
        availabilityStartHintFromQuestion(
          'Bạn rảnh từ 09:10 đến mấy giờ?',
          now: now,
        ),
        DateTime(2026, 11, 18, 9, 10),
      );
      expect(
        availabilityStartHintFromQuestion(
          'Bạn rảnh từ 00:05 ngày 19/11 đến mấy giờ?',
          now: DateTime(2026, 11, 18, 23, 55),
        ),
        DateTime(2026, 11, 19, 0, 5),
      );

      expect(
        availabilityStartHint('mình rảnh từ 10 phút nữa', now: now),
        DateTime(2026, 11, 18, 9, 10),
      );
      expect(
        availabilityStartHint('10 phút nữa mình rảnh', now: now),
        DateTime(2026, 11, 18, 9, 10),
      );
      expect(
        availabilityStartHint('mình rảnh sau 30 phút', now: now),
        DateTime(2026, 11, 18, 9, 30),
      );
      expect(availabilityStartHint('còn 10 phút nữa hết hạn', now: now), isNull);
      expect(
        availabilityStartHint('mình không rảnh từ 10 phút nữa', now: now),
        isNull,
      );
    });

    test(
        'PlanVoiceSummary.draftRecap preserves specific follow-up without repeating "Bạn còn thiếu giờ rảnh"',
        () {
      final now = DateTime(2026, 12, 14, 9, 0);
      final recap1 = PlanVoiceSummary.draftRecap(
        title: 'Ôn bài chương 5',
        scope: '1 chương',
        deadline: DateTime(2026, 12, 14, 23, 59),
        hasAvailability: false,
        reviewQuestions: const ['Bạn rảnh từ 09:10 đến mấy giờ?'],
        now: now,
      );
      expect(recap1, contains('Bạn rảnh từ 09:10 đến mấy giờ?'));
      expect(recap1, isNot(contains('Bạn còn thiếu giờ rảnh')));

      final recap2 = PlanVoiceSummary.draftRecap(
        title: 'Ôn bài chương 5',
        scope: '1 chương',
        deadline: DateTime(2026, 12, 14, 23, 59),
        hasAvailability: false,
        reviewQuestions: const ['Tối nay bạn rảnh từ mấy giờ đến mấy giờ?'],
        now: now,
      );
      expect(recap2, contains('Tối nay bạn rảnh từ mấy giờ đến mấy giờ?'));
      expect(recap2, isNot(contains('Bạn còn thiếu giờ rảnh')));
    });

    testWidgets(
        'TaskSummaryScreen displays server anchored follow-up once and sends short "tối nay" voice reply to submitClarification',
        (tester) async {
      tester.view.physicalSize = const Size(430, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final listener = _FakeCommandListener();
      final now = DateTime(2026, 12, 14, 9, 0);
      final draft = PlanningDraftModel.fromJson({
        'draft_id': 'draft-206',
        'stage': 'needs_clarification',
        'summary_revision': 1,
        'planning_input_revision': 1,
        'raw_input': 'Ôn bài chương 5, hạn 23h59, mình rảnh từ 10 phút nữa',
        'summary': {
          'title': 'Ôn bài chương 5',
          'scope': '1 chương',
          'can_plan': false,
          'clarification_issues': [
            {
              'code': 'AI_AVAILABILITY_INCOMPLETE',
              'field_path': 'availability',
              'blocking': true,
              'question': 'Bạn rảnh từ 09:10 đến mấy giờ?',
            },
          ],
        },
      });
      final task = _SummaryClarificationTask(
        initialDraft: draft,
        rawInputText: draft.rawInput!,
        initialDeadline: DateTime(2026, 12, 14, 23, 59),
      );
      addTearDown(task.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<TaskProvider>.value(value: task),
            ChangeNotifierProvider<FocusProvider>(
              create: (_) => FocusProvider(
                api: ApiClient(bindSession: false),
                repository: InMemoryRunRepository(),
                ownerId: 's-206-uf1',
              ),
            ),
            ChangeNotifierProvider<StreakProvider>(
              create: (_) => StreakProvider(
                api: ApiClient(bindSession: false),
                ownerId: 's-206-uf1-streak',
              ),
            ),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: TaskSummaryScreen(
              speaker: _SilentSpeaker(),
              listener: listener,
              scheduledSessions: const [],
              calendarSuggestions: const [],
              nowProvider: () => now,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Bạn rảnh từ 09:10 đến mấy giờ?'), findsOneWidget);
      expect(find.textContaining('Bạn muốn bắt đầu lúc'), findsNothing);

      await tester.tap(find.text('Chỉnh sửa'));
      await tester.pump();
      listener.emitFinal('tối nay');
      await tester.pumpAndSettle();

      expect(task.submittedClarifications, ['tối nay']);
    });
  });
}
