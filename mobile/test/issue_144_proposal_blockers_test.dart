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
  expect(tester.takeException(), isNull);
}

void main() {
  for (final seconds in [1, 59, 300]) {
    testWidgets('real deficit of $seconds seconds', (tester) async {
      await _show(tester, {
        'deficit_seconds': seconds,
        'required_seconds': 2100 + seconds,
        'breakdown': {'net_available_seconds': 2100}
      });
      expect(find.text(seconds < 60 ? 'Thiếu dưới 1 phút' : 'Thiếu 5 phút'),
          findsOneWidget);
    });
  }
  testWidgets('fragmented slots and earliest time retain context',
      (tester) async {
    await _show(tester, {
      'deficit_seconds': 0,
      'required_seconds': 2100,
      'blocking_reasons': [
        {
          'code': 'FRAGMENTED_FREE_SLOTS',
          'message': 'Hai khung không liền nhau.'
        }
      ],
      'blocking_details': [
        {
          'code': 'FRAGMENTED_FREE_SLOTS',
          'earliest_start': '2026-12-12T18:30:00',
          'required_slot_seconds': 2100,
          'longest_slot_seconds': 1200
        }
      ],
      'breakdown': {'net_available_seconds': 2400}
    });
    expect(find.text('Chưa có khung giờ đủ dài'), findsOneWidget);
    expect(find.textContaining('18:30'), findsOneWidget);
    expect(find.textContaining('cần 35 phút liên tục'), findsOneWidget);
    expect(find.textContaining('khung dài nhất 20 phút'), findsOneWidget);
    expect(find.textContaining('Hai khung không liền nhau.'), findsOneWidget);
  });
  testWidgets('show each structured reason once without the raw ISO deadline',
      (tester) async {
    await _show(tester, {
      'required_seconds': 1800,
      'deficit_seconds': 1800,
      'blocking_reasons': [
        {
          'code': 'DEADLINE_EXCEEDED',
          'message':
              'Không đủ thời gian trước hạn chót (2026-12-16T20:00:00+07:00).'
        },
        {
          'code': 'FRAGMENTED_FREE_SLOTS',
          'message':
              'Phiên cần một khe liên tục 35 phút, khe dài nhất hiện có là 15 phút.'
        },
      ],
      'blocking_details': [
        {
          'code': 'FRAGMENTED_FREE_SLOTS',
          'earliest_start': '2026-12-16T19:55:00',
          'deadline': '2026-12-16T20:00:00',
          'required_slot_seconds': 2100,
          'longest_slot_seconds': 900
        }
      ],
    });
    expect(find.textContaining('2026-12-16T'), findsNothing);
    expect(find.textContaining('Phiên cần một khe'), findsNothing);
    expect(find.textContaining('16/12/2026'), findsOneWidget);
    expect(find.textContaining('cần 35 phút liên tục'), findsOneWidget);
  });

  testWidgets('old one-second sentinel with surplus is not a minute',
      (tester) async {
    await _show(tester, {
      'deficit_seconds': 1,
      'required_seconds': 19320,
      'available_seconds': 26700
    });
    expect(find.text('Chưa thể xếp lại lịch'), findsOneWidget);
    expect(find.textContaining('Thiếu'), findsNothing);
  });
  testWidgets('an explicit gap blocks approval despite stale flag',
      (tester) async {
    await _show(tester, {
      'confirmable': true,
      'blocking_reasons': [
        {'code': 'INTER_SESSION_GAP', 'message': 'Cần nghỉ 15 phút.'}
      ]
    });
    expect(find.textContaining('Chưa đủ khoảng nghỉ'), findsOneWidget);
    expect(find.text('Cần nghỉ 15 phút.'), findsOneWidget);
  });
  testWidgets('feasible proposal remains usable', (tester) async {
    await _show(tester, {
      'status': 'feasible',
      'confirmable': true,
      'deficit_seconds': 0
    }, changes: {
      'sessions_to_add': [
        {
          'after': {
            'start':
                DateTime.now().add(const Duration(days: 1)).toIso8601String()
          }
        }
      ]
    });
    expect(find.text('1 thay đổi lịch'), findsOneWidget);
  });

  testWidgets(
      'legacy generic insufficient code with one-second sentinel is ambiguous',
      (tester) async {
    await _show(tester, {
      'deficit_seconds': 1,
      'blocking_reasons': [
        {
          'code': 'INSUFFICIENT_AVAILABILITY',
          'message': 'Chưa tìm được khung phù hợp.'
        }
      ],
      'breakdown': {
        'net_available_seconds': 26700,
        'summary_lines': ['Tổng khối lượng cần xếp là 322 phút.'],
      },
    });
    expect(find.text('Chưa có khung giờ phù hợp'), findsOneWidget);
    expect(find.textContaining('Thiếu'), findsNothing);
  });

  testWidgets(
      'blocked work with both a genuine deficit and fragmented slots keeps both facts',
      (tester) async {
    await _show(tester, {
      'deficit_seconds': 1800,
      'required_seconds': 4200,
      'blocking_details': [
        {
          'code': 'FRAGMENTED_FREE_SLOTS',
          'required_slot_seconds': 2100,
          'longest_slot_seconds': 1200
        },
      ],
      'breakdown': {'net_available_seconds': 2400}
    });
    expect(find.text('Thiếu 30 phút'), findsOneWidget);
    expect(find.textContaining('khung dài nhất 20 phút'), findsOneWidget);
  });

  testWidgets('legacy one second without a verified budget is not a duration',
      (tester) async {
    await _show(tester, {
      'deficit_seconds': 1,
      'breakdown': {
        'net_available_seconds': 26700,
        'summary_lines': ['Tổng khối lượng cần xếp là 322 phút.'],
      },
    });
    expect(find.text('Chưa thể xếp lại lịch'), findsOneWidget);
    expect(find.textContaining('Thiếu'), findsNothing);
  });

  testWidgets('a real per-task shortage survives a larger shared budget',
      (tester) async {
    await _show(tester, {
      'deficit_seconds': 1,
      'required_seconds': 2101,
      'breakdown': {'net_available_seconds': 4200},
      'blocking_details': [
        {'code': 'DEADLINE_EXCEEDED', 'deadline': '2026-12-12T20:30:00'}
      ],
    });
    expect(find.text('Thiếu dưới 1 phút'), findsOneWidget);
    expect(find.textContaining('20:30'), findsOneWidget);
    expect(find.textContaining('trước hạn chót'), findsOneWidget);
  });

  testWidgets('overlap explains what to change without claiming lost time',
      (tester) async {
    await _show(tester, {
      'blocking_reasons': [
        {'code': 'OVERLAPS_BUSY', 'message': 'Vướng lịch họp lúc 15:00.'},
      ],
    });
    expect(find.text('Khung giờ bị trùng lịch'), findsOneWidget);
    expect(find.textContaining('ngoài các phiên'), findsOneWidget);
    expect(find.textContaining('15:00'), findsOneWidget);
  });
}
