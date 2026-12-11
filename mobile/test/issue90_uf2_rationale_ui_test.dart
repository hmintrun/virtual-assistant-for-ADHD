import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';

class _SilentPlanSpeaker implements PlanSpeaker {
  @override
  Future<void> prefetch(String text) async {}

  @override
  Future<void> speak(String text) async {}

  @override
  Future<void> stop() async {}
}

class _Issue90TaskProvider extends TaskProvider {
  _Issue90TaskProvider(this._candidate, {DateTime? deadline})
      : _deadline = deadline;

  final PlanCandidateModel _candidate;

  final DateTime? _deadline;

  @override
  PlanCandidateModel? get candidate => _candidate;

  @override
  String get title => 'Lập báo cáo tổng kết quý';

  @override
  DateTime? get deadline => _deadline;

  @override
  bool get isApiBusy => false;
}

Widget _wrapReview(
  TaskProvider task, {
  bool isDark = false,
  Size size = const Size(430, 932),
  double textScale = 1.0,
}) {
  return MediaQuery(
    data: MediaQueryData(
      size: size,
      textScaler: TextScaler.linear(textScale),
    ),
    child: ChangeNotifierProvider<TaskProvider>.value(
      value: task,
      child: MaterialApp(
        theme: MelbelTheme.themeFor(isDark: isDark),
        home: CandidateReviewScreen(speaker: _SilentPlanSpeaker()),
      ),
    ),
  );
}

void main() {
  group('Issue #90 helpers: base vs buffer breakdown & rationale', () {
    test('separates Python base + buffer numbers and keeps semantic rationale', () {
      const step = {
        'client_step_key': 's1',
        'title': 'Tổng hợp số liệu bán hàng',
        'estimated_base_seconds': 2700,
        'buffered_work_seconds': 3240,
        'buffer_extra_seconds': 540,
        'estimation_rationale':
            'Cần đối chiếu 4 bảng doanh thu và kiểm tra chênh lệch trước khi vẽ biểu đồ.',
      };

      final parts = CandidateReviewScreen.stepDurationBreakdown(step);
      expect(parts.baseMinutes, 45);
      expect(parts.extraMinutes, 9);
      expect(parts.workMinutes, 54);
      expect(
        CandidateReviewScreen.formatStepDurationBreakdown(step),
        '54p (45p gốc + 9p đệm)',
      );
      expect(
        CandidateReviewScreen.formatStepRationale(step),
        'Cần đối chiếu 4 bảng doanh thu và kiểm tra chênh lệch trước khi vẽ biểu đồ.',
      );
      expect(
        CandidateReviewScreen.formatStepEstimateLine(step),
        '54p (45p gốc + 9p đệm) · Cần đối chiếu 4 bảng doanh thu và kiểm tra chênh lệch trước khi vẽ biểu đồ.',
      );
    });

    test('omits bogus +0p buffer when buffer_multiplier is 1.0 or extra is 0', () {
      const step = {
        'client_step_key': 's1',
        'title': 'Gửi email xác nhận',
        'estimated_base_seconds': 2700,
        'buffered_work_seconds': 2700,
        'buffer_extra_seconds': 0,
        'buffer_multiplier': 1.0,
        'estimation_rationale': 'Rà soát danh sách người nhận và đính kèm file PDF.',
      };

      final parts = CandidateReviewScreen.stepDurationBreakdown(step);
      expect(parts.baseMinutes, 45);
      expect(parts.extraMinutes, 0);
      expect(parts.workMinutes, 45);
      expect(
        CandidateReviewScreen.formatStepDurationBreakdown(step),
        '45p gốc',
      );
      expect(
        CandidateReviewScreen.formatStepDurationBreakdown(step),
        isNot(contains('đệm')),
      );
    });

    test('supports manual-edit fallback rationale when estimate_source is manual or user_confirmed', () {
      const manualStep = {
        'client_step_key': 's1',
        'title': 'Chỉnh slide',
        'estimated_base_seconds': 1800,
        'buffered_work_seconds': 2160,
        'buffer_extra_seconds': 360,
        'estimate_source': 'manual',
      };

      expect(
        CandidateReviewScreen.formatStepDurationBreakdown(manualStep),
        '36p (30p gốc + 6p đệm)',
      );
      expect(
        CandidateReviewScreen.formatStepRationale(manualStep),
        'Thời lượng do bạn chỉnh sửa.',
      );

      for (final emptyRationale in const [null, '', '   ']) {
        final userConfirmedStep = {
          'client_step_key': 's2',
          'title': 'Chỉnh bảng số liệu',
          'estimated_base_seconds': 1800,
          'buffered_work_seconds': 2160,
          'buffer_extra_seconds': 360,
          'estimate_source': 'user_confirmed',
          'estimation_rationale': emptyRationale,
        };
        expect(
          CandidateReviewScreen.formatStepRationale(userConfirmedStep),
          'Thời lượng do bạn chỉnh sửa.',
        );
      }
    });

    test('maintains baseMinutes + extraMinutes == workMinutes invariant for non-multiple-of-60 base seconds', () {
      // 1510s (25m10s -> ceil 26p) + 30s = 1540s (25m40s -> ceil 26p)
      const sameCeilStep = {
        'client_step_key': 's1',
        'title': 'Bước lẻ giây cùng trần phút',
        'estimated_base_seconds': 1510,
        'buffered_work_seconds': 1540,
        'buffer_extra_seconds': 30,
      };
      final sameParts = CandidateReviewScreen.stepDurationBreakdown(sameCeilStep);
      expect(sameParts.baseMinutes, 26);
      expect(sameParts.workMinutes, 26);
      expect(sameParts.extraMinutes, 0);
      expect(
        CandidateReviewScreen.formatStepDurationBreakdown(sameCeilStep),
        '26p gốc',
      );

      // 1540s (25m40s -> ceil 26p) + 50s = 1590s (26m30s -> ceil 27p)
      const nextCeilStep = {
        'client_step_key': 's2',
        'title': 'Bước lẻ giây qua ngưỡng phút',
        'estimated_base_seconds': 1540,
        'buffered_work_seconds': 1590,
        'buffer_extra_seconds': 50,
      };
      final nextParts = CandidateReviewScreen.stepDurationBreakdown(nextCeilStep);
      expect(nextParts.baseMinutes + nextParts.extraMinutes, nextParts.workMinutes);
      expect(nextParts.baseMinutes, 26);
      expect(nextParts.extraMinutes, 1);
      expect(nextParts.workMinutes, 27);
      expect(
        CandidateReviewScreen.formatStepDurationBreakdown(nextCeilStep),
        '27p (26p gốc + 1p đệm)',
      );
    });
  });

  testWidgets(
      'Complex multi-step plan shows full rationale without 1-line clipping alongside base+buffer on rows, summary card, and edit sheet',
      (tester) async {
    final slot1 = DateTime.now().add(const Duration(hours: 2));
    final slot2 = slot1.add(const Duration(hours: 2));
    const longRationale1 =
        'Cần đọc kỹ 3 báo cáo tài chính quý trước, đối chiếu các khoản chi bất thường và chốt 5 chỉ số chính để đưa vào slide.';
    const longRationale2 =
        'Viết hoàn chỉnh phần phân tích nguyên nhân, đề xuất 2 phương án ngân sách cho quý tới và kiểm tra lỗi chính tả.';

    final candidate = PlanCandidateModel.fromJson({
      'candidate_id': 'cand-i90-complex',
      'draft_id': 'draft-i90',
      'review_revision': 1,
      'source_summary_revision': 1,
      'source_planning_input_revision': 1,
      'stale': false,
      'feasibility': const {'status': 'feasible', 'deficit_seconds': 0},
      'steps': const [
        {
          'client_step_key': 'step-1',
          'title': 'Đối chiếu số liệu quý',
          'expected_output': 'Bảng 5 chỉ số đã kiểm tra',
          'estimated_base_seconds': 2700,
          'buffered_work_seconds': 3240,
          'buffer_extra_seconds': 540,
          'buffer_multiplier': 1.2,
          'estimate_source': 'ai',
          'estimation_rationale': longRationale1,
        },
        {
          'client_step_key': 'step-2',
          'title': 'Soạn phần phân tích & đề xuất',
          'expected_output': 'Bản nháp 3 trang hoàn chỉnh',
          'estimated_base_seconds': 3600,
          'buffered_work_seconds': 4320,
          'buffer_extra_seconds': 720,
          'buffer_multiplier': 1.2,
          'estimate_source': 'ai',
          'estimation_rationale': longRationale2,
        },
      ],
      'sessions': [
        {
          'client_step_key': 'step-1',
          'scheduled_start': slot1.toUtc().toIso8601String(),
          'scheduled_end':
              slot1.add(const Duration(minutes: 54)).toUtc().toIso8601String(),
          'work_seconds': 3240,
          'rest_seconds': 300,
        },
        {
          'client_step_key': 'step-2',
          'scheduled_start': slot2.toUtc().toIso8601String(),
          'scheduled_end':
              slot2.add(const Duration(minutes: 72)).toUtc().toIso8601String(),
          'work_seconds': 4320,
          'rest_seconds': 600,
        },
      ],
      'source_revisions': const {'summary': 1, 'planning_input': 1},
    });
    final task = _Issue90TaskProvider(
      candidate,
      deadline: slot2.add(const Duration(days: 1)),
    );
    addTearDown(task.dispose);

    await tester.pumpWidget(_wrapReview(task));
    await tester.pumpAndSettle();

    // 1. Step rows show BOTH base+buffer breakdown AND full semantic rationale without 1-line truncation.
    expect(find.text('54p (45p gốc + 9p đệm)'), findsOneWidget);
    expect(find.text('72p (60p gốc + 12p đệm)'), findsOneWidget);

    final rationale1Widget = tester.widget<Text>(
      find.byKey(const ValueKey('plan-step-rationale-0')),
    );
    expect(rationale1Widget.data, longRationale1);
    expect(rationale1Widget.maxLines, isNull);
    expect(rationale1Widget.overflow, isNull);

    final rationale2Widget = tester.widget<Text>(
      find.byKey(const ValueKey('plan-step-rationale-1')),
    );
    expect(rationale2Widget.data, longRationale2);
    expect(rationale2Widget.maxLines, isNull);

    // 2. Summary header shows overall base vs ADHD buffer.
    expect(
      find.textContaining('126p (105p gốc, đã cộng +21p đệm ADHD)'),
      findsOneWidget,
    );

    // 3. Expanding plan-estimation-rationale shows overall summary + BOTH duration breakdown and rationale for every step.
    await tester.tap(find.byKey(const ValueKey('plan-estimation-rationale')));
    await tester.pumpAndSettle();

    expect(find.textContaining('Thời gian gốc từng bước: 105p'), findsOneWidget);
    expect(find.textContaining('Thời gian đệm ADHD (+20%): +21p'), findsOneWidget);
    expect(
      find.textContaining(
        '• Đối chiếu số liệu quý: 54p (45p gốc + 9p đệm) — $longRationale1',
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        '• Soạn phần phân tích & đề xuất: 72p (60p gốc + 12p đệm) — $longRationale2',
      ),
      findsOneWidget,
    );

    // 4. Opening edit sheet displays BOTH Python base+buffer breakdown and semantic rationale.
    await tester.dragUntilVisible(
      find.byKey(const ValueKey('plan-step-edit-0')),
      find.byType(ListView),
      const Offset(0, -240),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('plan-step-edit-0')));
    await tester.pumpAndSettle();

    final editorCard = find.byKey(const ValueKey('step-editor-rationale-card'));
    expect(editorCard, findsOneWidget);
    expect(
      find.descendant(
        of: editorCard,
        matching: find.text('Cách tính: 54p (45p gốc + 9p đệm)'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: editorCard,
        matching: find.text(longRationale1),
      ),
      findsOneWidget,
    );
  });

  testWidgets(
      'Step with buffer_multiplier == 1.0 and buffer_extra_seconds == 0 hides bogus +0p buffer',
      (tester) async {
    final slot1 = DateTime.now().add(const Duration(hours: 3));
    final candidate = PlanCandidateModel.fromJson({
      'candidate_id': 'cand-i90-nobuffer',
      'draft_id': 'draft-i90',
      'review_revision': 1,
      'source_summary_revision': 1,
      'source_planning_input_revision': 1,
      'stale': false,
      'feasibility': const {'status': 'feasible', 'deficit_seconds': 0},
      'steps': const [
        {
          'client_step_key': 'step-1',
          'title': 'Hoàn thiện checklist phát hành',
          'expected_output': 'Checklist 10 mục đã tick',
          'estimated_base_seconds': 2700,
          'buffered_work_seconds': 2700,
          'buffer_extra_seconds': 0,
          'buffer_multiplier': 1.0,
          'estimation_rationale': 'Kiểm tra từng mục trên 10 đầu việc cố định.',
        },
      ],
      'sessions': [
        {
          'client_step_key': 'step-1',
          'scheduled_start': slot1.toUtc().toIso8601String(),
          'scheduled_end':
              slot1.add(const Duration(minutes: 45)).toUtc().toIso8601String(),
          'work_seconds': 2700,
          'rest_seconds': 0,
        },
      ],
      'source_revisions': const {'summary': 1, 'planning_input': 1},
    });
    final task = _Issue90TaskProvider(
      candidate,
      deadline: slot1.add(const Duration(days: 1)),
    );
    addTearDown(task.dispose);

    await tester.pumpWidget(_wrapReview(task));
    await tester.pumpAndSettle();

    expect(find.text('45p gốc'), findsOneWidget);
    expect(find.textContaining('+0p'), findsNothing);
    expect(find.textContaining('đệm ADHD'), findsNothing);
    expect(
      find.text('Kiểm tra từng mục trên 10 đầu việc cố định.'),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('plan-estimation-rationale')));
    await tester.pumpAndSettle();
    expect(
      find.textContaining(
        '• Hoàn thiện checklist phát hành: 45p gốc — Kiểm tra từng mục trên 10 đầu việc cố định.',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('+0p'), findsNothing);
  });

  testWidgets(
      'Unscheduled / deficit step with empty sessions still shows base+buffer breakdown and rationale accurately',
      (tester) async {
    final slot1 = DateTime.now().add(const Duration(hours: 2));
    final candidate = PlanCandidateModel.fromJson({
      'candidate_id': 'cand-i90-deficit',
      'draft_id': 'draft-i90',
      'review_revision': 1,
      'source_summary_revision': 1,
      'source_planning_input_revision': 1,
      'stale': false,
      'feasibility': const {
        'status': 'infeasible',
        'deficit_seconds': 4320,
        'unscheduled_step_keys': ['step-2'],
      },
      'steps': const [
        {
          'client_step_key': 'step-1',
          'title': 'Thu thập số liệu nền',
          'expected_output': 'File CSV sạch',
          'estimated_base_seconds': 1800,
          'buffered_work_seconds': 2160,
          'buffer_extra_seconds': 360,
          'estimation_rationale': 'Xuất dữ liệu từ 2 hệ thống và lọc trùng.',
        },
        {
          'client_step_key': 'step-2',
          'title': 'Phân tích chuyên sâu và viết nhận xét',
          'expected_output': '3 biểu đồ và 1 trang nhận xét',
          'estimated_base_seconds': 3600,
          'buffered_work_seconds': 4320,
          'buffer_extra_seconds': 720,
          'estimation_rationale':
              'Cần dựng 3 biểu đồ so sánh theo tháng và viết nhận xét xu hướng.',
        },
      ],
      'sessions': [
        {
          'client_step_key': 'step-1',
          'scheduled_start': slot1.toUtc().toIso8601String(),
          'scheduled_end':
              slot1.add(const Duration(minutes: 36)).toUtc().toIso8601String(),
          'work_seconds': 2160,
          'rest_seconds': 0,
        },
      ],
      'source_revisions': const {'summary': 1, 'planning_input': 1},
    });
    final task = _Issue90TaskProvider(
      candidate,
      deadline: slot1.add(const Duration(hours: 3)),
    );
    addTearDown(task.dispose);

    await tester.pumpWidget(_wrapReview(task));
    await tester.pumpAndSettle();

    // Unscheduled step-2 still shows Chưa xếp giờ, 72p (60p gốc + 12p đệm), and rationale.
    expect(find.text('Chưa xếp giờ'), findsOneWidget);
    expect(find.text('72p (60p gốc + 12p đệm)'), findsOneWidget);
    expect(
      find.text(
        'Cần dựng 3 biểu đồ so sánh theo tháng và viết nhận xét xu hướng.',
      ),
      findsOneWidget,
    );

    // Summary header counts BOTH scheduled and unscheduled steps' base + buffer!
    expect(
      find.textContaining('108p (90p gốc, đã cộng +18p đệm ADHD)'),
      findsOneWidget,
    );
  });

  testWidgets(
      'Manually edited step (#96) displays manual rationale alongside breakdown while preserving AI rationales on untouched steps',
      (tester) async {
    final slot1 = DateTime.now().add(const Duration(hours: 2));
    final slot2 = slot1.add(const Duration(hours: 1));
    final candidate = PlanCandidateModel.fromJson({
      'candidate_id': 'cand-i90-manual-mix',
      'draft_id': 'draft-i90',
      'review_revision': 2,
      'source_summary_revision': 1,
      'source_planning_input_revision': 1,
      'stale': false,
      'feasibility': const {'status': 'feasible', 'deficit_seconds': 0},
      'steps': const [
        {
          'client_step_key': 'step-1',
          'title': 'Vẽ sơ đồ kiến trúc',
          'expected_output': 'Sơ đồ hệ thống',
          'estimated_base_seconds': 1800,
          'buffered_work_seconds': 2160,
          'buffer_extra_seconds': 360,
          'estimate_source': 'manual',
          'estimation_rationale': 'Thời lượng do bạn chỉnh sửa.',
        },
        {
          'client_step_key': 'step-2',
          'title': 'Kiểm tra phụ thuộc API',
          'expected_output': 'Danh sách endpoint',
          'estimated_base_seconds': 2700,
          'buffered_work_seconds': 3240,
          'buffer_extra_seconds': 540,
          'estimate_source': 'ai',
          'estimation_rationale':
              'Rà soát 6 endpoint chính và kiểm tra đầu vào/đầu ra.',
        },
      ],
      'sessions': [
        {
          'client_step_key': 'step-1',
          'scheduled_start': slot1.toUtc().toIso8601String(),
          'scheduled_end':
              slot1.add(const Duration(minutes: 36)).toUtc().toIso8601String(),
          'work_seconds': 2160,
          'rest_seconds': 0,
        },
        {
          'client_step_key': 'step-2',
          'scheduled_start': slot2.toUtc().toIso8601String(),
          'scheduled_end':
              slot2.add(const Duration(minutes: 54)).toUtc().toIso8601String(),
          'work_seconds': 3240,
          'rest_seconds': 300,
        },
      ],
      'source_revisions': const {'summary': 1, 'planning_input': 1},
    });
    final task = _Issue90TaskProvider(
      candidate,
      deadline: slot2.add(const Duration(days: 1)),
    );
    addTearDown(task.dispose);

    await tester.pumpWidget(_wrapReview(task));
    await tester.pumpAndSettle();

    expect(find.text('36p (30p gốc + 6p đệm)'), findsOneWidget);
    expect(find.text('Thời lượng do bạn chỉnh sửa.'), findsOneWidget);
    expect(find.text('54p (45p gốc + 9p đệm)'), findsOneWidget);
    expect(
      find.text('Rà soát 6 endpoint chính và kiểm tra đầu vào/đầu ra.'),
      findsOneWidget,
    );

    await tester.ensureVisible(find.byKey(const ValueKey('plan-step-edit-0')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('plan-step-edit-0')));
    await tester.pumpAndSettle();

    final editorCard = find.byKey(const ValueKey('step-editor-rationale-card'));
    expect(
      find.descendant(
        of: editorCard,
        matching: find.text('Cách tính: 36p (30p gốc + 6p đệm)'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: editorCard,
        matching: find.text('Thời lượng do bạn chỉnh sửa.'),
      ),
      findsOneWidget,
    );
  });

  testWidgets(
      'Renders without overflow at 320x640 with 1.3x and 2.0x text scales in Light & Dark modes',
      (tester) async {
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final slot1 = DateTime.now().add(const Duration(hours: 2));
    final candidate = PlanCandidateModel.fromJson({
      'candidate_id': 'cand-i90-a11y',
      'draft_id': 'draft-i90',
      'review_revision': 1,
      'source_summary_revision': 1,
      'source_planning_input_revision': 1,
      'stale': false,
      'feasibility': const {'status': 'feasible', 'deficit_seconds': 0},
      'steps': const [
        {
          'client_step_key': 'step-1',
          'title': 'Tổng hợp tài liệu kỹ thuật phức tạp',
          'expected_output': 'Tài liệu 4 phần',
          'estimated_base_seconds': 2700,
          'buffered_work_seconds': 3240,
          'buffer_extra_seconds': 540,
          'estimation_rationale':
              'Cần đọc 4 phần đặc tả và ghi chú các điểm cần thống nhất với nhóm.',
        },
      ],
      'sessions': [
        {
          'client_step_key': 'step-1',
          'scheduled_start': slot1.toUtc().toIso8601String(),
          'scheduled_end':
              slot1.add(const Duration(minutes: 54)).toUtc().toIso8601String(),
          'work_seconds': 3240,
          'rest_seconds': 300,
        },
      ],
      'source_revisions': const {'summary': 1, 'planning_input': 1},
    });
    final task = _Issue90TaskProvider(
      candidate,
      deadline: slot1.add(const Duration(days: 1)),
    );
    addTearDown(task.dispose);

    for (final (isDark, scale) in const [(false, 1.3), (true, 2.0)]) {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      await tester.pumpWidget(
        _wrapReview(
          task,
          isDark: isDark,
          size: const Size(320, 640),
          textScale: scale,
        ),
      );
      await tester.pumpAndSettle();
      await tester.dragUntilVisible(
        find.byKey(const ValueKey('plan-step-0')),
        find.byType(ListView),
        const Offset(0, -240),
      );
      await tester.pumpAndSettle();

      expect(find.text('54p (45p gốc + 9p đệm)'), findsOneWidget);
      expect(
        find.text(
          'Cần đọc 4 phần đặc tả và ghi chú các điểm cần thống nhất với nhóm.',
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    }
  });
}
