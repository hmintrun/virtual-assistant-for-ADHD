import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';

class _Speaker implements PlanSpeaker {
  @override
  Future<void> prefetch(String text) async {}
  @override
  Future<void> speak(String text) async {}
  @override
  Future<void> stop() async {}
}

class _ReviewTask extends TaskProvider {
  _ReviewTask(this.candidate, this.deadline);
  @override
  final PlanCandidateModel candidate;
  @override
  final DateTime deadline;
  @override
  String get title => 'Đọc tài liệu';
}

void main() {
  final now = DateTime.now();
  final day = DateTime(now.year, now.month, now.day + 2);
  String date(DateTime value) =>
      '${value.day.toString().padLeft(2, '0')}/${value.month.toString().padLeft(2, '0')}';

  Map<String, dynamic> part(int h, int m, int work, {bool hasEnd = true}) {
    final start = day.add(Duration(hours: h, minutes: m));
    return {
      'client_step_key': 'a',
      'scheduled_start': start.toUtc().toIso8601String(),
      if (hasEnd)
        'scheduled_end':
            start.add(Duration(minutes: work)).toUtc().toIso8601String(),
      'work_seconds': work * 60,
      'rest_seconds': 0,
    };
  }

  Future<void> render(WidgetTester tester, List<Map<String, dynamic>> sessions,
      {bool narrow = false}) async {
    tester.view.physicalSize = Size(narrow ? 320 : 430, 2600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final task = _ReviewTask(
        PlanCandidateModel.fromJson({
          'candidate_id': 'candidate-150',
          'draft_id': 'draft-150',
          'review_revision': 1,
          'source_summary_revision': 1,
          'source_planning_input_revision': 1,
          'stale': false,
          'feasibility': const {
            'status': 'infeasible',
            'deficit_seconds': 2100,
            'unscheduled_step_keys': ['b'],
          },
          'steps': [
            for (final key in ['a', 'b'])
              {
                'client_step_key': key,
                'title': key == 'a' ? 'Đọc chương một' : 'Đọc chương hai',
                'estimated_base_seconds': 1800,
                'buffered_work_seconds': 2100,
              },
          ],
          'sessions': sessions,
        }),
        day.add(const Duration(days: 2)));
    addTearDown(task.dispose);
    await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
      value: task,
      child: MaterialApp(
        theme: MelbelTheme.themeFor(isDark: narrow),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(narrow ? 2 : 1)),
          child: child!,
        ),
        home: CandidateReviewScreen(speaker: _Speaker()),
      ),
    ));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  }

  testWidgets('split sessions retain their paired times in chronological order',
      (tester) async {
    await render(tester, [part(18, 55, 15), part(17, 25, 20)]);
    expect(
        find.text(
            '2 phiên\n${date(day)} 17:25 – 17:45\n${date(day)} 18:55 – 19:10'),
        findsOneWidget);
    expect(find.textContaining('17:25 – 19:10'), findsNothing);
  });

  testWidgets(
      'partial plan distinguishes scheduled work from all estimated steps',
      (tester) async {
    await render(tester, [part(17, 25, 35)]);
    expect(find.text('1 phiên · 35 phút'), findsOneWidget);
    expect(find.text('Đã xếp 35 phút trong tổng số 70 phút dự kiến.'),
        findsOneWidget);
    expect(find.text('Còn thiếu khoảng 35 phút trước hạn chót.'), findsOneWidget);
    expect(find.textContaining('nghỉ giữa chặng'), findsNothing);
    expect(find.textContaining('Ước lượng toàn kế hoạch · 70 phút'),
        findsOneWidget);
    expect(find.text('Chưa xếp giờ'), findsOneWidget);
    expect(find.text('${date(day)} 17:25 – 18:00'), findsOneWidget);
  });

  testWidgets(
      'missing end never borrows another slot end, dates cross midnight at 320dp/2x',
      (tester) async {
    await render(tester, [part(18, 30, 15, hasEnd: false), part(23, 50, 20)],
        narrow: true);
    expect(
        find.text(
            '2 phiên\n${date(day)} 18:30\n${date(day)} 23:50 – ${date(day.add(const Duration(days: 1)))} 00:10'),
        findsOneWidget);
    expect(find.textContaining('Ước lượng toàn kế hoạch · 70 phút'),
        findsOneWidget);
    final scheduled = tester.widget<Text>(find.text('2 phiên · 35 phút'));
    expect(scheduled.maxLines, isNull);
  });

  testWidgets('QA B3 · long session accounts for a break only once',
      (tester) async {
    await render(tester, [
      {...part(17, 0, 40), 'work_seconds': 2100, 'rest_seconds': 300},
    ]);
    expect(find.textContaining('nghỉ giữa chặng'), findsOneWidget);
    expect(find.text('1 phiên · 40 phút'), findsOneWidget);
    expect(find.text('Đã xếp 40 phút trong tổng số 75 phút dự kiến.'),
        findsOneWidget);
  });
}
