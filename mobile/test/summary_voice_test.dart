import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/services/plan_voice_summary.dart';

/// Bản tóm tắt UF1 giả: [submitClarification] mô phỏng AI điền hạn chót.
class _VoiceSummaryTask extends TaskProvider {
  _VoiceSummaryTask();

  bool withDeadline = false;
  int revision = 1;
  final List<String> messages = [];

  @override
  String get title => 'Ôn bài';

  @override
  String get scope => 'Chương 1 và 2';

  @override
  DateTime? get deadline => withDeadline ? DateTime(2026, 12, 12, 21) : null;

  @override
  List<AvailabilitySlot> get editableAvailabilitySlots => const [];

  @override
  bool get hasAvailability => false;

  @override
  PlanningDraftModel? get draft => PlanningDraftModel(
        draftId: 'draft-voice',
        stage: 'summary',
        summary: const {
          'title': 'Ôn bài',
          'scope': 'Chương 1 và 2',
          'can_plan': false,
          'clarification_issues': [],
        },
        summaryRevision: revision,
        planningInputRevision: revision,
        inputSource: 'text',
      );

  @override
  bool get canPlan => false;

  @override
  bool get isApiBusy => false;

  @override
  Future<void> submitClarification(String message) async {
    messages.add(message);
    withDeadline = true;
    revision++;
    notifyListeners();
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

class _FakeListener implements PlanCommandListener {
  void Function(String words, bool isFinal)? _onWords;

  void say(String words) => _onWords?.call(words, true);

  @override
  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
  }) async {
    _onWords = onWords;
    return true;
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}
}

Future<void> _open(WidgetTester tester, TaskProvider task, PlanSpeaker speaker,
    PlanCommandListener listener) async {
  tester.view.physicalSize = const Size(900, 2000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(task.dispose);
  TaskSummaryScreen.debugResetRecap();
  await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
    value: task,
    child: MaterialApp(
      home: TaskSummaryScreen(speaker: speaker, listener: listener),
    ),
  ));
  await tester.pumpAndSettle();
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
    test('có lịch rảnh hằng tuần (không có khung sửa tay) → không báo thiếu giờ rảnh',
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
        reviewQuestions: const ['Câu A?', 'Câu B?', 'Câu A?', 'Câu C?', 'Câu D?'],
        now: now,
      );
      expect(text, contains('Câu A? Câu B? Câu C?'));
      expect(text, isNot(contains('Câu D?')));
    });
  });

  group('TaskSummaryScreen — giọng Melbel', () {
    testWidgets('mở màn → Melbel đọc lại 1 lần, nêu phần còn thiếu',
        (tester) async {
      final task = _VoiceSummaryTask();
      final speaker = _FakeSpeaker();
      await _open(tester, task, speaker, _FakeListener());

      expect(speaker.spoken, hasLength(1));
      expect(speaker.spoken.single, contains('Bạn còn thiếu giờ rảnh và hạn chót.'));
      expect(find.text('Chỉnh sửa'), findsOneWidget);
      expect(find.byIcon(Icons.mic_none_rounded), findsOneWidget);
    });

    testWidgets('chạm Chỉnh sửa, nói hạn chót → gửi AI, đọc lại bản mới',
        (tester) async {
      final task = _VoiceSummaryTask();
      final speaker = _FakeSpeaker();
      final listener = _FakeListener();
      await _open(tester, task, speaker, listener);

      await tester.ensureVisible(
          find.byKey(const ValueKey('summary-voice-command')));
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

    testWidgets('nói "không" chưa rõ ý → hỏi lại, không gọi AI', (tester) async {
      final task = _VoiceSummaryTask();
      final speaker = _FakeSpeaker();
      final listener = _FakeListener();
      await _open(tester, task, speaker, listener);

      await tester.ensureVisible(
          find.byKey(const ValueKey('summary-voice-command')));
      await tester.tap(find.byKey(const ValueKey('summary-voice-command')));
      await tester.pump();
      listener.say('không');
      await tester.pumpAndSettle();
      expect(task.messages, isEmpty);
      expect(speaker.spoken.last, PlanVoiceSummary.draftNeedsDetailPrompt);
    });
  });
}
