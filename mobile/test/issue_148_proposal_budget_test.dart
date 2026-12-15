import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/services/adaptation_api.dart';

class _ProposalApi extends AdaptationApi {
  _ProposalApi(this.feasibility, this.changes)
      : super(ApiClient(bindSession: false));
  final Map<String, dynamic> feasibility;
  final Map<String, dynamic> changes;
  @override
  Future<Map<String, dynamic>> proposal(String id) async => {
        'proposal_id': id,
        'status': 'pending',
        'target_task_id': 'task',
        'feasibility': feasibility,
        'proposed_changes': changes,
      };
}

Future<void> _show(WidgetTester tester, Map<String, dynamic> input,
    {Map<String, dynamic> changes = const {}}) async {
  tester.view.physicalSize = const Size(360, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(MaterialApp(
    theme: MelbelTheme.themeFor(isDark: true),
    home: ScheduleComparisonScreen(
        reason: 'Xem lại lịch',
        proposalId: 'prop',
        api: _ProposalApi(
            {'status': 'infeasible', 'confirmable': false, ...input}, changes)),
  ));
  await tester.pumpAndSettle();
  final toggle = find.byKey(const ValueKey('comparison-budget-info-toggle'));
  if (toggle.evaluate().isNotEmpty) {
    await tester.tap(toggle);
    await tester.pumpAndSettle();
  }
  expect(tester.takeException(), isNull);
}

void main() {
  for (final hasRequired in [true, false]) {
    testWidgets('empty proposal shows budget, required field = $hasRequired',
        (tester) async {
      await _show(tester, {
        'deficit_seconds': 9660,
        if (hasRequired) 'required_seconds': 26460,
        'breakdown': {
          'raw_free_seconds': 16800,
          'net_available_seconds': 16800,
          'summary_lines': ['Phạm vi gồm hai ngày.']
        }
      });
      expect(find.textContaining('Chưa xếp được phiên mới'), findsOneWidget);
      expect(find.text('441p'), findsOneWidget);
      expect(find.text('Phạm vi gồm hai ngày.'), findsOneWidget);
    });
  }
  for (final longest in [0, 900]) {
    testWidgets(
        'the requested window is distinct from the 165 minute plan ($longest)',
        (tester) async {
      await _show(tester, {
        'required_seconds': 1800,
        'deficit_seconds': longest == 0 ? 1800 : 0,
        'blocking_details': [
          {
            'code':
                longest == 0 ? 'DEADLINE_EXCEEDED' : 'FRAGMENTED_FREE_SLOTS',
            'earliest_start': longest == 0
                ? '2026-12-16T19:55:00+07:00'
                : '2026-12-16T09:00:00+07:00',
            'deadline': '2026-12-16T20:00:00+07:00',
            'required_slot_seconds': 2100,
            'longest_slot_seconds': longest,
          }
        ],
        'breakdown': {
          'raw_free_seconds': 9900,
          'net_available_seconds': 9900,
          'summary_lines': [
            'Tổng khối lượng cần xếp là 30 phút.',
            'Quỹ giờ rảnh thực tế khả dụng là 165 phút.',
          ],
        },
      });
      expect(find.text('165p'), findsOneWidget);
      expect(find.text('Khung dài nhất theo yêu cầu'), findsOneWidget);
      expect(find.text('${longest ~/ 60}p'), findsOneWidget);
      expect(find.text('30p'), findsOneWidget);
      expect(find.text('Còn dùng được'), findsNothing);
      expect(find.textContaining('thực tế khả dụng là 165'), findsNothing);
      expect(find.textContaining('Tổng khối lượng'), findsOneWidget);
    });
  }

  testWidgets('authoritative required time wins over extrapolation',
      (tester) async {
    await _show(tester, {
      'required_seconds': 2100,
      'deficit_seconds': 0,
      'breakdown': {'net_available_seconds': 2400}
    });
    expect(find.text('35p'), findsOneWidget);
    expect(find.text('40p'), findsOneWidget);
  });
  testWidgets('legacy summary visible with bars and no made-up total',
      (tester) async {
    await _show(tester, {
      'deficit_seconds': 1,
      'breakdown': {
        'net_available_seconds': 26700,
        'summary_lines': ['Tổng khối lượng cần xếp là 322 phút.']
      }
    });
    expect(find.textContaining('322 phút'), findsOneWidget);
    expect(find.text('446p'), findsNothing);
  });
  testWidgets('feasible with empty diff has neutral copy', (tester) async {
    await _show(tester, {'status': 'feasible', 'confirmable': true});
    expect(find.textContaining('Không có phiên nào thay đổi'), findsOneWidget);
    expect(find.textContaining('Chưa xếp được'), findsNothing);
  });
  testWidgets('required alone remains visible', (tester) async {
    await _show(tester, {'required_seconds': 26460});
    expect(find.textContaining('441 phút'), findsOneWidget);
  });

  testWidgets('flat legacy net and deficit still show the total',
      (tester) async {
    await _show(tester, {'available_seconds': 16800, 'deficit_seconds': 9660});
    expect(find.text('441p'), findsOneWidget);
    expect(find.text('280p'), findsOneWidget);
  });
  testWidgets('empty nested summary does not hide the legacy workload',
      (tester) async {
    await _show(tester, {
      'deficit_seconds': 1,
      'summary_lines': ['Tổng khối lượng cần xếp là 322 phút.'],
      'breakdown': {'net_available_seconds': 26700, 'summary_lines': []}
    });
    expect(find.textContaining('322 phút'), findsOneWidget);
    expect(find.text('446p'), findsNothing);
  });

  for (final seconds in [1, 59]) {
    testWidgets('summary respects a real deficit of $seconds seconds',
        (tester) async {
      await _show(tester, {
        'required_seconds': 1800 + seconds,
        'deficit_seconds': seconds,
        'breakdown': {
          'net_available_seconds': 1800,
          'summary_lines': ['Còn thiếu ít nhất 1 phút trước hạn chót.']
        },
      });
      expect(find.textContaining('Còn thiếu ít nhất $seconds giây'),
          findsOneWidget);
      expect(find.textContaining('Còn thiếu ít nhất 1 phút'), findsNothing);
    });
  }

  testWidgets(
      'legacy placeholder does not reintroduce a misleading one-minute shortage in summary',
      (tester) async {
    await _show(tester, {
      'deficit_seconds': 1,
      'blocking_reasons': [
        {'code': 'INSUFFICIENT_AVAILABILITY'}
      ],
      'breakdown': {
        'net_available_seconds': 26700,
        'summary_lines': [
          'Tổng khối lượng cần xếp là 322 phút.',
          'Còn thiếu ít nhất 1 phút trước hạn chót.'
        ]
      },
    });
    expect(find.textContaining('322 phút'), findsOneWidget);
    expect(find.textContaining('Còn thiếu ít nhất 1 phút'), findsNothing);
  });

  testWidgets('flat budget keeps both amounts alongside the explanation',
      (tester) async {
    await _show(tester, {
      'required_seconds': 26460,
      'available_seconds': 16800,
      'deficit_seconds': 9660,
      'summary_lines': ['Khung rảnh gồm hai ngày.'],
    });
    expect(find.text('441p'), findsOneWidget);
    expect(find.text('280p'), findsOneWidget);
    expect(find.text('Khung rảnh gồm hai ngày.'), findsOneWidget);
  });

  testWidgets('no amount or explanation does not assert a budget shortage',
      (tester) async {
    await _show(tester, {'breakdown': {}, 'summary_lines': []});
    expect(find.textContaining('Chưa xếp được phiên mới'), findsOneWidget);
    expect(find.text('Vì sao cần điều chỉnh?'), findsNothing);
    expect(find.textContaining('Giờ rảnh trước hạn chưa đủ'), findsNothing);
  });

  testWidgets('a non-empty diff does not show an empty state', (tester) async {
    await _show(tester, {
      'status': 'feasible',
      'confirmable': true
    }, changes: {
      'sessions_to_add': [
        {
          'after': {
            'start':
                DateTime.now().add(const Duration(days: 1)).toIso8601String()
          }
        },
      ]
    });
    expect(
        find.byKey(const ValueKey('comparison-empty-changes')), findsNothing);
    expect(find.text('1 thay đổi lịch'), findsOneWidget);
  });
}
