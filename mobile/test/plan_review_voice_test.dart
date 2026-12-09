import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/services/plan_voice_summary.dart';

/// Phương án vừa tạo: [fresh] = true → màn duyệt được phép tự đọc 1 lần.
class _FreshTask extends TaskProvider {
  _FreshTask(this.candidate, {this.fresh = true});

  @override
  final PlanCandidateModel candidate;
  bool fresh;

  @override
  bool takeCandidateAnnouncement(PlanCandidateModel candidate) {
    final result = fresh;
    fresh = false;
    return result;
  }
}

class _FakeSpeaker implements PlanSpeaker {
  final List<String> spoken = [];
  int stops = 0;

  @override
  Future<void> speak(String text) async => spoken.add(text);

  final List<String> prefetched = [];

  @override
  Future<void> stop() async => stops++;

  @override
  Future<void> prefetch(String text) async => prefetched.add(text);
}

PlanCandidateModel _candidate({bool feasible = true, int deficit = 0}) {
  final start = DateTime.now().add(const Duration(hours: 2));
  return PlanCandidateModel.fromJson({
    'candidate_id': 'cand-voice',
    'review_revision': 1,
    'stale': false,
    'feasibility': {
      'status': feasible ? 'feasible' : 'infeasible',
      'deficit_seconds': deficit,
    },
    'steps': [
      {
        'client_step_key': 's1',
        'title': 'Đọc đề',
        'estimated_base_seconds': 1500,
      },
      {
        'client_step_key': 's2',
        'title': 'Làm bài',
        'estimated_base_seconds': 1500,
      },
    ],
    'sessions': [
      {
        'client_step_key': 's1',
        'scheduled_start': start.toIso8601String(),
        'scheduled_end':
            start.add(const Duration(minutes: 25)).toIso8601String(),
        'work_seconds': 1500,
        'rest_seconds': 300,
        'micro_task_text': 'Mở vở',
      },
    ],
  });
}

Future<void> _pump(
    WidgetTester tester, TaskProvider task, PlanSpeaker speaker) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  return tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
    value: task,
    child: MaterialApp(home: CandidateReviewScreen(speaker: speaker)),
  ));
}

void main() {
  group('PlanVoiceSummary.callName', () {
    test('tên tiếng Việt → gọi bằng chữ cuối', () {
      expect(PlanVoiceSummary.callName('Lê Quang Khải'), 'Khải');
      expect(PlanVoiceSummary.callName('  an  '), 'An');
    });

    test('tài khoản dev / không tên / có số → null (gọi "bạn")', () {
      expect(PlanVoiceSummary.callName(null), isNull);
      expect(PlanVoiceSummary.callName(''), isNull);
      expect(PlanVoiceSummary.callName('Tài khoản của bạn'), isNull);
      expect(PlanVoiceSummary.callName('User A (Dev/Test)'), isNull);
      expect(PlanVoiceSummary.callName('kai123'), isNull);
    });
  });

  group('PlanVoiceSummary.build', () {
    final now = DateTime(2026, 12, 8, 9, 0);

    test('đủ giờ: chào tên, đọc từng bước kèm giờ tự nhiên, hỏi ổn không', () {
      final text = PlanVoiceSummary.build(
        displayName: 'Lê Quang Khải',
        taskTitle: 'Ôn tập toán',
        steps: [
          (title: 'Đọc đề', start: DateTime(2026, 12, 8, 9, 36)),
          (title: 'Làm bài', start: DateTime(2026, 12, 8, 10, 30)),
          (title: 'Dò lại', start: DateTime(2026, 12, 9, 8, 0)),
        ],
        deadline: DateTime(2026, 12, 9, 23, 0),
        feasible: true,
        now: now,
      );
      expect(
        text,
        'Chào Khải! Mình đã chia Ôn tập toán thành 3 bước nè. '
        'Bước một, Đọc đề, lúc 9 giờ 36 hôm nay. '
        'Bước hai, Làm bài, lúc 10 giờ 30. '
        'Bước ba, Dò lại, lúc 8 giờ ngày mai. '
        'Vẫn kịp trước 23 giờ ngày mai. Bạn thấy ổn không?',
      );
      expect(text, isNot(contains('09:36')));
    });

    test('nhiều hơn 4 bước: đọc 3 bước đầu + "và N bước nữa"', () {
      final text = PlanVoiceSummary.build(
        displayName: null,
        taskTitle: 'Đồ án',
        steps: [
          for (var i = 1; i <= 6; i++) (title: 'Phần $i', start: null),
        ],
        feasible: true,
        now: now,
      );
      expect(text, contains('Bước ba, Phần 3.'));
      expect(text, isNot(contains('Phần 4')));
      expect(text, contains('Và 3 bước nữa ở bên dưới.'));
    });

    test('thiếu giờ: báo số phút thiếu, gợi ý nới hạn — không trách móc', () {
      final text = PlanVoiceSummary.build(
        displayName: null,
        taskTitle: 'Báo cáo',
        steps: [(title: 'Viết', start: DateTime(2026, 12, 9, 8, 0))],
        feasible: false,
        deficitMinutes: 20,
        now: now,
      );
      expect(text, startsWith('Chào bạn!'));
      expect(text, contains('8 giờ ngày mai'));
      expect(text, contains('thiếu khoảng 20 phút'));
      expect(text, isNot(contains('Bạn thấy ổn không?')));
    });
  });

  group('CandidateReviewScreen — giọng Melbel & nút bấm', () {
    testWidgets(
        'phương án mới → tự đọc đúng 1 lần, đọc từng bước, bong bóng chỉ 1 câu',
        (tester) async {
      final task = _FreshTask(_candidate());
      addTearDown(task.dispose);
      final speaker = _FakeSpeaker();
      await _pump(tester, task, speaker);
      await tester.pumpAndSettle();

      expect(speaker.spoken, hasLength(1));
      // Bong bóng chỉ 1 câu ngắn; Melbel đọc chi tiết từng bước.
      expect(find.text('Mình chia xong rồi nè'), findsOneWidget);
      expect(find.text(speaker.spoken.single), findsNothing);
      expect(speaker.spoken.single, contains('2 bước'));
      expect(speaker.spoken.single, contains('Bước một, Đọc đề'));
      expect(speaker.spoken.single, contains('Bước hai, Làm bài'));

      // Rebuild (vd. provider notify) không đọc lại.
      task.notifyListeners();
      await tester.pumpAndSettle();
      expect(speaker.spoken, hasLength(1));
    });

    testWidgets('mở lại từ Trang chủ (không phải phương án mới) → không tự đọc',
        (tester) async {
      final task = _FreshTask(_candidate(), fresh: false);
      addTearDown(task.dispose);
      final speaker = _FakeSpeaker();
      await _pump(tester, task, speaker);
      await tester.pumpAndSettle();
      expect(speaker.spoken, isEmpty);

      // Nút loa vẫn cho nghe lại.
      await tester.tap(find.byKey(const ValueKey('plan-voice-toggle')));
      await tester.pumpAndSettle();
      expect(speaker.spoken, hasLength(1));
    });

    testWidgets('3 nút quyết định ghim đáy, luôn bấm được không cần cuộn',
        (tester) async {
      final task = _FreshTask(_candidate(), fresh: false);
      addTearDown(task.dispose);
      await _pump(tester, task, _FakeSpeaker());
      await tester.pumpAndSettle();

      for (final key in [
        'plan-primary-action',
        'plan-customize',
        'plan-later'
      ]) {
        expect(find.byKey(ValueKey(key)).hitTestable(), findsOneWidget,
            reason: key);
      }
      // Bước 2 chưa có phiên → nhãn nói rõ chỉ chốt phần đã xếp.
      expect(find.text('Ổn rồi, chốt phần đã xếp lịch'), findsOneWidget);
      expect(find.text('Sửa một chút'), findsOneWidget);
      expect(find.text('Để sau'), findsOneWidget);
    });

    testWidgets('bấm "Sửa một chút" → dừng giọng đọc trước khi mở sheet',
        (tester) async {
      final task = _FreshTask(_candidate(), fresh: false);
      addTearDown(task.dispose);
      final speaker = _FakeSpeaker();
      await _pump(tester, task, speaker);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('plan-voice-toggle')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('plan-customize')));
      await tester.pumpAndSettle();
      expect(speaker.stops, greaterThan(0));
      expect(find.text('Tùy chỉnh theo ý tôi'), findsOneWidget);
    });

    testWidgets('thiếu giờ → nút chính đổi thành nới hạn / thêm giờ rảnh',
        (tester) async {
      final task = _FreshTask(_candidate(feasible: false, deficit: 1200));
      addTearDown(task.dispose);
      final speaker = _FakeSpeaker();
      await _pump(tester, task, speaker);
      await tester.pumpAndSettle();

      expect(find.text('Nới hạn hoặc thêm giờ rảnh'), findsOneWidget);
      expect(find.textContaining('Ổn rồi, chốt'), findsNothing);
      expect(speaker.spoken.single, contains('thiếu khoảng 20 phút'));
    });

    testWidgets('màn 320x640 chữ 1.3x: không tràn, nút chốt vẫn thấy',
        (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final task = _FreshTask(_candidate(), fresh: false);
      addTearDown(task.dispose);
      await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(320, 640),
              textScaler: TextScaler.linear(1.3),
            ),
            child: CandidateReviewScreen(speaker: _FakeSpeaker()),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('plan-primary-action')).hitTestable(),
          findsOneWidget);
    });

    testWidgets('tải sẵn audio đúng câu sẽ đọc → mở màn phát ngay từ cache',
        (tester) async {
      final speaker = _FakeSpeaker();
      CandidateReviewScreen.debugDefaultSpeaker = speaker;
      addTearDown(() => CandidateReviewScreen.debugDefaultSpeaker = null);
      final task = _FreshTask(_candidate());
      addTearDown(task.dispose);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late BuildContext launcher;
      await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          home: Builder(builder: (context) {
            launcher = context;
            return const SizedBox();
          }),
        ),
      ));
      // Giống TaskSummaryScreen: AI trả phương án → tải sẵn → chuyển màn.
      CandidateReviewScreen.prefetchVoice(launcher);
      expect(speaker.prefetched, hasLength(1));
      expect(speaker.spoken, isEmpty);

      Navigator.of(launcher).push(MaterialPageRoute<void>(
          builder: (_) => const CandidateReviewScreen()));
      await tester.pumpAndSettle();
      expect(speaker.spoken, [speaker.prefetched.single]);
    });

    testWidgets('dòng bước: 1 dòng giờ "từ – tới", nút bút chì, không mở rộng',
        (tester) async {
      final candidate = _candidate();
      final task = _FreshTask(candidate, fresh: false);
      addTearDown(task.dispose);
      await _pump(tester, task, _FakeSpeaker());
      await tester.pumpAndSettle();

      final session = candidate.sessions.first;
      final now = DateTime.now();
      final startDt =
          DateTime.parse(session['scheduled_start'] as String).toLocal();
      final endDt =
          DateTime.parse(session['scheduled_end'] as String).toLocal();
      String hm(DateTime t) =>
          '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
      String shortSlot(DateTime t) {
        final sameDay =
            t.year == now.year && t.month == now.month && t.day == now.day;
        return sameDay
            ? hm(t)
            : '${t.day.toString().padLeft(2, '0')}/${t.month.toString().padLeft(2, '0')} ${hm(t)}';
      }

      final sameEndDay = endDt.year == startDt.year &&
          endDt.month == startDt.month &&
          endDt.day == startDt.day;
      final range =
          '${shortSlot(startDt)} – ${sameEndDay ? hm(endDt) : shortSlot(endDt)}';
      await tester.dragUntilVisible(
          find.text(range), find.byType(ListView), const Offset(0, -200));
      expect(find.text(range), findsOneWidget);
      expect(find.byIcon(Icons.expand_more_rounded), findsNothing);
      expect(find.textContaining('gồm đệm'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('plan-step-edit-0')));
      await tester.pumpAndSettle();
      expect(find.text('Chỉnh bước kế hoạch'), findsOneWidget);
    });
  });
}
