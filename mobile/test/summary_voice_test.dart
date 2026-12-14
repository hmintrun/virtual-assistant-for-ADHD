import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/services/plan_voice_summary.dart';
import 'package:proplan_va/widgets/undo_snackbar.dart';

/// Bản tóm tắt UF1 giả: [submitClarification] mô phỏng AI điền hạn chót.
class _VoiceSummaryTask extends TaskProvider {
  _VoiceSummaryTask();

  bool withDeadline = false;
  String? rawInput;
  String? pendingAvailability;

  @override
  String get inputText => rawInput ?? super.inputText;
  bool readyToPlan = false;
  int revision = 1;
  int confirms = 0;
  int generations = 0;
  final List<String> messages = [];
  Completer<void>? clarificationResponse;
  Completer<void>? generationResponse;

  @override
  String get title => 'Ôn bài';

  @override
  String get scope => 'Chương 1 và 2';

  @override
  DateTime? get deadline => withDeadline ? DateTime(2026, 12, 12, 21) : null;

  @override
  List<AvailabilitySlot> get editableAvailabilitySlots => const [];

  @override
  bool get hasAvailability => readyToPlan;

  @override
  PlanningDraftModel? get draft => PlanningDraftModel(
        draftId: 'draft-voice',
        stage: 'summary',
        summary: {
          'title': 'Ôn bài',
          'scope': 'Chương 1 và 2',
          'can_plan': readyToPlan,
          'clarification_issues': [
            if (pendingAvailability != null)
              {'code': 'AI_AVAILABILITY_INCOMPLETE', 'field_path': 'availability',
               'blocking': true, 'question': pendingAvailability},
          ],
        },
        summaryRevision: revision,
        planningInputRevision: revision,
        inputSource: 'text',
      );

  @override
  bool get canPlan => readyToPlan;

  @override
  bool get isApiBusy => false;

  @override
  Future<void> submitClarification(String message) async {
    messages.add(message);
    await clarificationResponse?.future;
    withDeadline = true;
    revision++;
    notifyListeners();
  }

  @override
  Future<void> confirmDraftSummaryOnBackend() async => confirms++;

  @override
  Future<void> generateCandidateOnBackend({
    String? stepProposal,
    bool useManualAvailability = false,
  }) async {
    generations++;
    await generationResponse?.future;
  }
}

class _FakeSpeaker implements PlanSpeaker {
  final List<String> spoken = [];
  int stops = 0;

  @override
  Future<void> speak(String text) async => spoken.add(text);

  @override
  Future<void> prefetch(String text) async {}

  @override
  Future<void> stop() async => stops++;
}

class _FakeListener extends PlanCommandListener {
  final sessions = <void Function(String words, bool isFinal)>[];
  late void Function() endWithoutFinal;
  int stops = 0;

  void say(String words) {
    if (sessions.isNotEmpty) sessions.last(words, true);
  }

  @override
  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
  }) async {
    sessions.add(onWords);
    endWithoutFinal = onDone;
    return true;
  }

  @override
  Future<void> stop() async => stops++;

  @override
  Future<void> dispose() async {}
}

class _CancelTrackingListener extends _FakeListener {
  int cancels = 0;

  @override
  Future<void> cancel() async => cancels++;
}

Future<void> _open(WidgetTester tester, TaskProvider task, PlanSpeaker speaker,
    PlanCommandListener listener,
    {bool observeNavigation = false, bool usePageRouteBuilder = false}) async {
  tester.view.physicalSize = const Size(900, 2000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(task.dispose);
  TaskSummaryScreen.debugResetRecap();
  final screen = TaskSummaryScreen(speaker: speaker, listener: listener);
  await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
    value: task,
    child: MaterialApp(
      navigatorObservers: [
        if (observeNavigation) MelbelSnackBarDismissObserver(),
      ],
      home: usePageRouteBuilder ? null : screen,
      onGenerateRoute: usePageRouteBuilder
          ? (_) => PageRouteBuilder<void>(pageBuilder: (_, __, ___) => screen)
          : null,
    ),
  ));
  await tester.pumpAndSettle();
}

Future<void> _startSummaryMic(WidgetTester tester) async {
  final mic = find.byKey(const ValueKey('summary-voice-command'));
  await tester.ensureVisible(mic);
  await tester.tap(mic);
  await tester.pump();
}

Future<void> _coverSummary(WidgetTester tester, {required bool sheet}) async {
  final context = tester.element(find.byType(TaskSummaryScreen));
  const content = Text('External overlay');
  if (sheet) {
    unawaited(showModalBottomSheet<void>(
      context: context,
      builder: (_) => content,
    ));
  } else {
    unawaited(Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => const Scaffold(body: content),
    )));
  }
  await tester.pump();
}

Future<void> _closeExternalOverlay(WidgetTester tester) async {
  Navigator.of(tester.element(find.text('External overlay'))).pop();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

enum _InstantOverlay { page, pageWithSecondaryAnimation, sheet, dialog }

void _pushAndPopSummaryOverlay(WidgetTester tester, _InstantOverlay overlay) {
  final context = tester.element(find.byType(TaskSummaryScreen));
  final navigator = Navigator.of(context);
  const content = Text('Instant external overlay');
  switch (overlay) {
    case _InstantOverlay.page:
    case _InstantOverlay.pageWithSecondaryAnimation:
      unawaited(navigator.push(PageRouteBuilder<void>(
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
        pageBuilder: (_, __, ___) => const Scaffold(body: content),
      )));
    case _InstantOverlay.sheet:
      unawaited(showModalBottomSheet<void>(
        context: context,
        builder: (_) => content,
      ));
    case _InstantOverlay.dialog:
      unawaited(showDialog<void>(
        context: context,
        builder: (_) => const Dialog(child: content),
      ));
  }
  navigator.pop();
}

void main() {
  group('PlanVoiceSummary.draftRecap', () {
    final now = DateTime(2026, 12, 9, 20);

    test('đọc lại thông tin + nói rõ còn thiếu gì + nhắc sửa tay/giọng', () {
      final text = PlanVoiceSummary.draftRecap(
        title: 'Ôn bài',
        scope: 'Chương 1 và 2',
        now: now,
      );
      expect(
        text,
        'Mình ghi nhận được như này nè. Việc Ôn bài. Phạm vi, Chương 1 và 2. '
        'Bạn còn thiếu giờ rảnh và hạn chót. '
        'Bạn sửa tay ở trên, hoặc chạm Chỉnh sửa rồi nói với mình nhé.',
      );
    });

    test('đủ thông tin → mời Tạo phương án', () {
      final text = PlanVoiceSummary.draftRecap(
        title: 'Ôn bài',
        scope: 'Chương 1',
        deadline: DateTime(2026, 12, 10, 21),
        slots: [
          (start: DateTime(2026, 12, 10, 9), end: DateTime(2026, 12, 10, 11)),
        ],
        now: now,
      );
      expect(text, contains('Hạn chót 21 giờ ngày mai.'));
      expect(text, contains('Giờ rảnh 9 giờ đến 11 giờ ngày mai.'));
      expect(text, isNot(contains('còn thiếu')));
      expect(text, endsWith('chạm Chỉnh sửa rồi nói thêm với mình nhé.'));
    });
  });

  group('PlanVoiceSummary.draftRecap — red-team UI-13', () {
    final now = DateTime(2026, 12, 9, 20);
    test(
        'có lịch rảnh hằng tuần (không có khung sửa tay) → không báo thiếu giờ rảnh',
        () {
      final text = PlanVoiceSummary.draftRecap(
        title: 'Ôn bài',
        scope: 'Chương 1',
        deadline: DateTime(2026, 12, 12, 21),
        hasAvailability: true,
        now: now,
      );
      expect(text, contains('Giờ rảnh lấy theo lịch rảnh của bạn.'));
      expect(text, isNot(contains('còn thiếu')));
    });

    test('nhiều câu hỏi chặn → đọc đủ (tối đa 3), không lặp', () {
      final text = PlanVoiceSummary.draftRecap(
        title: 'Ôn bài',
        scope: 'Chương 1',
        deadline: DateTime(2026, 12, 12, 21),
        hasAvailability: true,
        reviewQuestions: const [
          'Câu A?',
          'Câu B?',
          'Câu A?',
          'Câu C?',
          'Câu D?'
        ],
        now: now,
      );
      expect(text, contains('Câu A? Câu B? Câu C?'));
      expect(text, isNot(contains('Câu D?')));
    });
  });

  group('TaskSummaryScreen — giọng Melbel', () {
    for (final question in [
      'Bạn rảnh từ 09:10 đến mấy giờ?',
      'Tối nay bạn rảnh từ mấy giờ đến mấy giờ?',
    ]) {
      testWidgets('#206 chỉ hỏi phần thiếu · $question', (tester) async {
        final task = _VoiceSummaryTask()
          ..rawInput = question.startsWith('Tối') ? 'Mình rảnh tối nay' : '10 phút nữa mình rảnh'
          ..pendingAvailability = question;
        final speaker = _FakeSpeaker();
        await _open(tester, task, speaker, _FakeListener());
        final recap = speaker.spoken.single;
        expect(recap.split(question).length, 2, reason: recap);
        expect(recap, isNot(contains('thiếu giờ rảnh')));
        expect(recap, isNot(contains('Đã đủ thông tin')));
        expect(find.textContaining(question), findsWidgets);
        expect(task.availabilitySlots, isEmpty);
      });
    }
    testWidgets('#206 mở picker từ câu hỏi neo giờ tự điền sẵn 09:10',
        (tester) async {
      final task = _VoiceSummaryTask()
        ..rawInput = '10 phút nữa mình rảnh'
        ..pendingAvailability = 'Bạn rảnh từ 09:10 đến mấy giờ?';
      final speaker = _FakeSpeaker();
      await _open(tester, task, speaker, _FakeListener());
      expect(speaker.spoken.single, contains('Bạn rảnh từ 09:10 đến mấy giờ?'));
      await tester.tap(find.text('Thêm khung giờ'));
      await tester.pumpAndSettle();
      expect(find.text('09:10'), findsOneWidget);
      expect(find.text('––:––'), findsOneWidget);
      Navigator.pop(tester.element(find.text('09:10')));
      await tester.pumpAndSettle();
    });
    testWidgets('#206 cho phép trả lời giọng nói ngắn "tối nay" khi còn thiếu thông tin',
        (tester) async {
      final task = _VoiceSummaryTask()
        ..pendingAvailability = 'Bạn rảnh ngày nào, từ mấy giờ đến mấy giờ?';
      final listener = _FakeListener();
      await _open(tester, task, _FakeSpeaker(), listener);
      await _startSummaryMic(tester);
      listener.say('tối nay');
      await tester.pumpAndSettle();
      expect(task.messages, ['tối nay']);
    });
    testWidgets('TN-06 chỉ gợi ý giờ bắt đầu, đợi chọn giờ kết thúc',
        (tester) async {
      final task = _VoiceSummaryTask()
        ..rawInput = 'Ngày mai tôi muốn học lúc 22h30, khoảng một tiếng.';
      final speaker = _FakeSpeaker();
      await _open(tester, task, speaker, _FakeListener());
      expect(speaker.spoken.single, contains('22 giờ 30 ngày mai'));
      expect(speaker.spoken.single, contains('Bạn rảnh đến mấy giờ?'));
      expect(speaker.spoken.single, isNot(contains('23 giờ 30')));
      expect(find.textContaining('Bạn rảnh đến mấy giờ?'), findsOneWidget);
      await tester.tap(find.text('Thêm khung giờ'));
      await tester.pumpAndSettle();
      expect(find.text('22:30'), findsOneWidget);
      expect(find.text('––:––'), findsOneWidget);
      expect(find.text('Chọn giờ kết thúc để thêm khung giờ.'), findsOneWidget);
      expect(task.availabilitySlots, isEmpty);
      await tester.tap(find.byKey(const ValueKey('availability-step-plus-1h')));
      await tester.pumpAndSettle();
      expect(find.text('23:30'), findsOneWidget);
      expect(task.availabilitySlots, isEmpty);
      Navigator.pop(tester.element(find.text('23:30')));
      await tester.pumpAndSettle();
      expect(task.availabilitySlots, isEmpty);
    });
    for (final words in ['Tạo phương án', 'Dời hạn sang ngày mai']) {
      testWidgets('Bỏ câu nói khi bản nháp đã đổi phiên bản: $words',
          (tester) async {
        final task = _VoiceSummaryTask()
          ..readyToPlan = true
          ..withDeadline = true;
        final listener = _FakeListener();
        await _open(tester, task, _FakeSpeaker(), listener);
        await _startSummaryMic(tester);
        task.revision++;
        listener.say(words);
        await tester.pump();
        expect(task.messages, isEmpty);
        expect(task.confirms, 0);
        expect(task.generations, 0);
        expect(find.text('Đang nghe…'), findsNothing);
      });
    }
    testWidgets('Summary stops on a mic tap and cancels an abandoned turn',
        (tester) async {
      final task = _VoiceSummaryTask();
      final listener = _CancelTrackingListener();
      await _open(tester, task, _FakeSpeaker(), listener);

      await _startSummaryMic(tester);
      const command = 'hạn chót 9 giờ tối thứ bảy';
      listener.sessions.single(command, false);
      await tester.pump();
      await _startSummaryMic(tester);
      expect(listener.stops, 1);
      expect(listener.cancels, 0);
      expect(task.messages, [command]);

      await _startSummaryMic(tester);
      await _coverSummary(tester, sheet: true);
      expect(listener.cancels, 1);
      expect(listener.stops, 1);
      await tester.pumpAndSettle();
      await _closeExternalOverlay(tester);

      await _startSummaryMic(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      expect(listener.cancels, 2);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      listener.say('sửa hạn chót');
      await tester.pumpAndSettle();
      expect(task.messages, [command]);
      expect(listener.stops, 1);
    });

    testWidgets('UF1 dừng giữa câu hỏi không được tạo phương án',
        (tester) async {
      final listener = _FakeListener();
      final task = _VoiceSummaryTask()
        ..readyToPlan = true
        ..withDeadline = true;
      await _open(tester, task, _FakeSpeaker(), listener);
      await _startSummaryMic(tester);
      listener.sessions.single('tạo phương án', false);
      await tester.pump();
      await _startSummaryMic(tester);
      listener.say('tạo phương án được chưa');
      await tester.pumpAndSettle();
      expect(task.confirms, 0);
      expect(task.generations, 0);
      expect(task.messages, isEmpty);
    });

    testWidgets('Không tạo phương án nếu mic chỉ trả lời tạm', (tester) async {
      final listener = _FakeListener();
      final task = _VoiceSummaryTask()
        ..readyToPlan = true
        ..withDeadline = true;
      await _open(tester, task, _FakeSpeaker(), listener);
      await _startSummaryMic(tester);
      listener.sessions.last('tạo phương án', false);
      listener.endWithoutFinal();
      await tester.pump();
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(task.confirms, 0);
      expect(task.generations, 0);
    });

    for (final sheet in [false, true]) {
      final overlay = sheet ? 'sheet' : 'route';
      testWidgets('external $overlay stops the Summary mic and drops stale STT',
          (tester) async {
        final task = _VoiceSummaryTask()..readyToPlan = true;
        final listener = _FakeListener();
        await _open(tester, task, _FakeSpeaker(), listener);
        await _startSummaryMic(tester);
        expect(find.text('Đang nghe…'), findsOneWidget);

        await _coverSummary(tester, sheet: sheet);
        expect(listener.stops, 1, reason: 'no STT callback has fired');
        await tester.pumpAndSettle();
        await _closeExternalOverlay(tester);
        listener.say('ok');
        await tester.pumpAndSettle();
        expect(task.confirms, 0);
        expect(task.messages, isEmpty);
        expect(find.text('Đang nghe…'), findsNothing);
      });
    }

    for (final overlay in _InstantOverlay.values) {
      testWidgets(
          'same-frame external ${overlay.name} drops stale Summary '
          'commands and a fresh confirmation works', (tester) async {
        final response = Completer<void>();
        final task = _VoiceSummaryTask()
          ..readyToPlan = true
          ..withDeadline = true
          ..generationResponse = response;
        final listener = _FakeListener();
        final useSecondaryAnimation =
            overlay == _InstantOverlay.pageWithSecondaryAnimation;
        await _open(
          tester,
          task,
          _FakeSpeaker(),
          listener,
          observeNavigation: !useSecondaryAnimation,
          usePageRouteBuilder: useSecondaryAnimation,
        );

        for (var turn = 0; turn < 2; turn++) {
          await _startSummaryMic(tester);
          _pushAndPopSummaryOverlay(tester, overlay);
          expect(listener.stops, turn + 1);
          await tester.pumpAndSettle();
        }
        await _startSummaryMic(tester);
        expect(listener.sessions, hasLength(3));
        for (final staleSession in listener.sessions.take(2)) {
          staleSession('chốt kế hoạch', true);
        }
        await tester.pump();
        expect(task.confirms, 0);
        expect(task.generations, 0);
        expect(task.messages, isEmpty);

        listener.say('chốt kế hoạch');
        await tester.pump();
        expect(task.confirms, 1);
        expect(task.generations, 1);
        response.completeError(const ApiException('test cleanup'));
        await tester.pumpAndSettle();
        expect(task.confirms, 1);
      });
    }

    testWidgets(
        'late Summary adjustment failure is silent over an external sheet',
        (tester) async {
      final response = Completer<void>();
      final task = _VoiceSummaryTask()..clarificationResponse = response;
      final speaker = _FakeSpeaker();
      final listener = _FakeListener();
      await _open(tester, task, speaker, listener);
      await _startSummaryMic(tester);
      listener.say('hạn chót 9 giờ tối thứ bảy');
      await tester.pump();
      expect(task.messages, ['hạn chót 9 giờ tối thứ bảy']);

      await _coverSummary(tester, sheet: true);
      response.completeError(StateError('transient failure'));
      await tester.pumpAndSettle();
      expect(find.text('External overlay'), findsOneWidget);
      expect(speaker.spoken, hasLength(1));
    });

    testWidgets('late Summary adjustment success after pop does not speak',
        (tester) async {
      final response = Completer<void>();
      final task = _VoiceSummaryTask()..clarificationResponse = response;
      final speaker = _FakeSpeaker();
      final listener = _FakeListener();
      await _open(tester, task, speaker, listener);
      await _startSummaryMic(tester);
      listener.say('hạn chót 9 giờ tối thứ bảy');
      await tester.pump();
      expect(task.messages, ['hạn chót 9 giờ tối thứ bảy']);

      await _coverSummary(tester, sheet: false);
      await tester.pumpAndSettle();
      await _closeExternalOverlay(tester);
      response.complete();
      await tester.pumpAndSettle();
      expect(task.withDeadline, isTrue);
      expect(speaker.spoken, hasLength(1));
      expect(find.text('Đang sửa…'), findsNothing);
    });

    testWidgets(
        'late voice-confirmed generation does not navigate from Summary',
        (tester) async {
      final response = Completer<void>();
      final task = _VoiceSummaryTask()
        ..readyToPlan = true
        ..withDeadline = true
        ..generationResponse = response;
      final listener = _FakeListener();
      await _open(tester, task, _FakeSpeaker(), listener);
      await _startSummaryMic(tester);
      listener.say('ok');
      await tester.pump();
      expect(task.confirms, 1);
      expect(task.generations, 1);

      await _coverSummary(tester, sheet: true);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('External overlay'), findsOneWidget);
      await _closeExternalOverlay(tester);
      response.complete();
      await tester.pumpAndSettle();
      expect(find.byType(TaskSummaryScreen), findsOneWidget);
      expect(find.byType(CandidateReviewScreen), findsNothing);
    });

    testWidgets('mở màn → Melbel đọc lại 1 lần, nêu phần còn thiếu',
        (tester) async {
      final task = _VoiceSummaryTask();
      final speaker = _FakeSpeaker();
      await _open(tester, task, speaker, _FakeListener());

      expect(speaker.spoken, hasLength(1));
      expect(speaker.spoken.single,
          contains('Bạn còn thiếu giờ rảnh và hạn chót.'));
      expect(find.text('Chỉnh sửa'), findsOneWidget);
      expect(find.byIcon(Icons.mic_none_rounded), findsOneWidget);
    });

    testWidgets('chạm Chỉnh sửa, nói hạn chót → gửi AI, đọc lại bản mới',
        (tester) async {
      final task = _VoiceSummaryTask();
      final speaker = _FakeSpeaker();
      final listener = _FakeListener();
      await _open(tester, task, speaker, listener);

      await tester
          .ensureVisible(find.byKey(const ValueKey('summary-voice-command')));
      await tester.tap(find.byKey(const ValueKey('summary-voice-command')));
      await tester.pump();
      expect(find.text('Đang nghe…'), findsOneWidget);
      listener.say('hạn chót 9 giờ tối thứ bảy');
      await tester.pumpAndSettle();

      expect(task.messages, ['hạn chót 9 giờ tối thứ bảy']);
      expect(speaker.spoken, hasLength(2));
      expect(speaker.spoken.last, contains('Hạn chót 21 giờ'));
      expect(speaker.spoken.last, contains('Bạn còn thiếu giờ rảnh.'));
    });

    testWidgets('nói "không" chưa rõ ý → hỏi lại, không gọi AI',
        (tester) async {
      final task = _VoiceSummaryTask();
      final speaker = _FakeSpeaker();
      final listener = _FakeListener();
      await _open(tester, task, speaker, listener);

      await tester
          .ensureVisible(find.byKey(const ValueKey('summary-voice-command')));
      await tester.tap(find.byKey(const ValueKey('summary-voice-command')));
      await tester.pump();
      listener.say('không');
      await tester.pumpAndSettle();
      expect(task.messages, isEmpty);
      expect(speaker.spoken.last, PlanVoiceSummary.draftNeedsDetailPrompt);
    });
  });
}
