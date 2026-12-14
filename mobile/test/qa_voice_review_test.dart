import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/services/calendar_api.dart';
import 'package:proplan_va/services/plan_voice_summary.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _question = 'Bạn muốn giữ giờ rảnh hiện tại hay sửa thành 14:30–19:00?';
const _edit = 'Đổi giờ rảnh thành 14 giờ 30 đến 19 giờ';
final _deadline = DateTime.now().add(const Duration(days: 3)).toUtc();

PlanningDraftModel _draft({bool review = false}) => PlanningDraftModel(
      draftId: 'qa-c1',
      stage: 'collecting',
      inputSource: 'voice',
      rawInput: 'Ôn bài',
      summaryRevision: 1,
      planningInputRevision: 1,
      summary: {
        'title': 'Ôn bài',
        'scope': '10 bài',
        'availability_ref': {'availability_id': 'a', 'revision': 1},
        'time_constraint': {
          'kind': 'deadline',
          'deadline_at': _deadline.toIso8601String(),
        },
        'can_plan': !review,
        'clarification_issues': [
          if (review)
            {
              'field_path': 'availability',
              'blocking': true,
              'code': 'AI_AVAILABILITY_REVIEW_REQUIRED',
              'question': _question,
            }
        ],
      },
    );

class _Calendar extends Fake implements CalendarApi {
  @override
  Future<JsonMap?> createPlanningContextForDraft({
    required String draftId,
    required int summaryRevision,
    required DateTime from,
    required DateTime to,
    bool useManualAvailability = false,
  }) async =>
      null;
}

class _Api extends Fake implements PlanningApi {
  final messages = <String?>[];
  int updates = 0;
  @override
  Future<JsonMap> confirmSummary(PlanningDraftModel draft) async => {};
  @override
  Future<PlanCandidateModel> createCandidate(PlanningDraftModel draft,
          {JsonMap? calendarContextRef}) async =>
      PlanCandidateModel.fromJson({
        'candidate_id': 'candidate-c1',
        'review_revision': 1,
        'stale': false,
        'feasibility': {'status': 'feasible', 'deficit_seconds': 0},
        'steps': [
          {
            'client_step_key': 's1',
            'title': 'Ôn bài',
            'estimated_base_seconds': 1500
          }
        ],
        'sessions': [
          {
            'client_step_key': 's1',
            'scheduled_start':
                _deadline.subtract(const Duration(hours: 1)).toIso8601String(),
            'scheduled_end': _deadline
                .subtract(const Duration(minutes: 35))
                .toIso8601String(),
            'work_seconds': 1500,
            'rest_seconds': 0,
          }
        ],
      });
  @override
  Future<PlanningDraftModel> updateSummary({
    required PlanningDraftModel draft,
    required String title,
    required String scope,
    required DateTime? deadline,
    JsonMap? availability,
    List<JsonMap>? calendarSelections,
    bool clearAvailability = false,
    List<String>? extraRequirements,
  }) async {
    updates++;
    return draft;
  }

  @override
  Future<PlanningDraftModel> analyzeDraft(PlanningDraftModel draft,
      {String? message}) async {
    messages.add(message);
    return _draft(review: message == _edit);
  }
}

class _Mic extends PlanCommandListener {
  late void Function(String, bool) send;
  @override
  Future<bool> start({
    required void Function(String, bool) onWords,
    required void Function(String) onError,
    required void Function() onDone,
  }) async {
    send = onWords;
    return true;
  }

  @override
  Future<void> stop() async {}
  @override
  Future<void> dispose() async {}
}

class _Speaker implements PlanSpeaker {
  _Speaker([this.service]);
  final VoicePlaybackService? service;
  final texts = <String>[];
  String? audible;
  @override
  Future<void> speak(String text) async {
    texts.add(text);
    audible = text;
    await service?.speakText(text);
  }

  @override
  Future<void> stop() async {
    audible = null;
    await service?.stop();
  }

  @override
  Future<void> prefetch(String text) async {}
}

class _Device implements DeviceSpeaker, VoiceAudioSink {
  final spoken = <String>[];
  @override
  Future<bool> speak(String text) async {
    spoken.add(text);
    return true;
  }

  @override
  Future<void> playBytes(Uint8List bytes, {String? mimeType}) =>
      throw StateError('No playable audio');
  @override
  Future<void> stop() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    TaskSummaryScreen.debugResetRecap();
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });
  test('C1 review-only changes leave the proposed edit pending in UF1',
      () async {
    final api = _Api();
    final task = TaskProvider(planningApi: api);
    addTearDown(task.dispose);
    await task.openServerDraft(_draft());
    final original = task.draft!.summary['availability_ref'];
    final result = await task.reviseDraftByInstruction(_edit);
    expect(result, (changed: true, question: _question));
    expect(task.draft!.summary['availability_ref'], original);
    expect(task.needsFeasibilityRecheck, isTrue);
    expect(task.canPlan, isFalse);
    expect(api.messages, [_edit]);
  });

  for (final reuse in [false, true]) {
    testWidgets(
        'C1 genuine plan edit returns to UF1, question survives UF2 dispose (existing summary=$reuse)',
        (tester) async {
      tester.view.physicalSize = const Size(900, 2000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final api = _Api();
      final task = TaskProvider(planningApi: api, calendarApi: _Calendar());
      addTearDown(task.dispose);
      final speaker = _Speaker();
      CandidateReviewScreen.debugDefaultSpeaker = speaker;
      addTearDown(() => CandidateReviewScreen.debugDefaultSpeaker = null);
      final mic = _Mic();
      await task.openServerDraft(_draft());
      await task.generateCandidateOnBackend(useManualAvailability: true);
      final plan = CandidateReviewScreen(listener: mic);
      await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(home: reuse ? const TaskSummaryScreen() : plan),
      ));
      await tester.pumpAndSettle();
      if (reuse) {
        final navigator =
            Navigator.of(tester.element(find.byType(TaskSummaryScreen)));
        unawaited(
            navigator.push(MaterialPageRoute<void>(builder: (_) => plan)));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.byKey(const ValueKey('plan-voice-command')));
      await tester.pump();
      mic.send(_edit, true);
      await tester.pumpAndSettle();
      expect(find.byType(TaskSummaryScreen), findsOneWidget);
      expect(task.candidate, isNull);
      expect(task.carriedStepProposal, contains('Ôn bài'));
      expect(api.messages, [_edit]);
      expect(speaker.texts.where((s) => s.contains(_question)), hasLength(1));
      expect(speaker.audible, contains(_question));
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final returning in [false, true]) {
    testWidgets(
        'C1/D5 read a new question once and require a real choice, returnToReview=$returning',
        (tester) async {
      tester.view.physicalSize = const Size(900, 2000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final api = _Api();
      final task = TaskProvider(planningApi: api);
      addTearDown(task.dispose);
      final speaker = _Speaker();
      await task.openServerDraft(_draft());
      if (returning) await task.reviseDraftByInstruction(_edit);
      await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
            home: TaskSummaryScreen(
          speaker: speaker,
          scheduledSessions: const [],
          returnToReview: returning,
        )),
      ));
      await tester.pumpAndSettle();
      if (!returning) {
        await task.reviseDraftByInstruction(_edit);
        await tester.pumpAndSettle();
      }
      expect(speaker.texts.where((text) => text.contains(_question)),
          hasLength(1));
      expect(find.widgetWithText(OutlinedButton, 'Giữ giờ rảnh hiện tại'),
          findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, 'Dùng đề xuất mới'),
          findsOneWidget);
      task.setDeadline(_deadline.add(const Duration(hours: 1)));
      await tester.pumpAndSettle();
      final updates = api.updates;
      await tester.tap(find.text('Gửi xác nhận'));
      await tester.pumpAndSettle();
      expect(api.updates, updates);
      expect(api.messages, [_edit]);
      expect(find.text(_question), findsOneWidget);
      expect(speaker.texts.where((text) => text.contains(_question)),
          hasLength(1));
      await tester.tap(find.text('Dùng đề xuất mới'));
      await tester.pumpAndSettle();
      expect(api.messages, [_edit, 'đồng ý dùng đề xuất']);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  test('C1 long summaries retain the confirmation question', () {
    final text = PlanVoiceSummary.draftRecap(
      title: 'Ôn bài',
      scope: 'Thông tin bổ sung ' * 60,
      hasAvailability: true,
      deadline: _deadline,
      reviewQuestions: const [_question],
    );
    expect(text, contains(_question));
  });

  for (final failure in ['503', 'empty', 'timeout']) {
    test(
        'C1 delayed UF2 disposal cannot mute the UF1 device fallback on $failure',
        () async {
      final device = _Device();
      final started = Completer<void>();
      final response = Completer<JsonMap>();
      final service = VoicePlaybackService(
        audioSink: device,
        deviceSpeaker: device,
        cache: MemoryTtsAudioCache(),
        backendTimeout: const Duration(milliseconds: 120),
        post: (_, __) {
          started.complete();
          return response.future;
        },
      );
      addTearDown(service.dispose);
      final shared = _Speaker(service);
      final candidate = RoutePlanSpeaker(shared);
      final summary = RoutePlanSpeaker(shared);
      await candidate.speak('');
      final reading = summary.speak(_question);
      await started.future.timeout(const Duration(seconds: 1));
      await candidate.stop();
      if (failure == '503') {
        response
            .completeError(const ApiException('EMPTY_AUDIO', statusCode: 503));
      } else if (failure == 'empty') {
        response.complete({'audio_base64': ''});
      }
      await reading;
      if (!response.isCompleted) response.complete({});
      await pumpEventQueue();
      expect(device.spoken, [_question]);
    });
  }
}
