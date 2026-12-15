import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/reschedule_day.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/services/adaptation_api.dart';

class _RetryApi extends AdaptationApi {
  _RetryApi() : super(ApiClient(bindSession: false));
  final requests = <String?>[];
  int currentCalls = 0;
  @override
  Future<Map<String, dynamic>?> currentProposal() async {
    currentCalls++;
    return null;
  }

  @override
  Future<Map<String, dynamic>> createProposalForTask({
    required String taskId,
    required String reason,
    Map<String, int>? sourceRevisions,
    List<String>? allowedTaskIds,
    String? requestText,
    Map<String, dynamic>? manualEdits,
  }) async {
    requests.add(requestText);
    expect(taskId, 't');
    if (requests.length == 1) {
      throw const ApiException(
          'Lịch đã ở đúng thời gian yêu cầu. Không có thay đổi cần áp dụng.',
          statusCode: 409,
          code: 'INVALID_STATE_TRANSITION');
    }
    return {
      'proposal_id': 'p',
      'status': 'pending',
      'target_task_id': taskId,
      'feasibility': {'status': 'feasible', 'confirmable': true},
      'proposed_changes': {
        'sessions_to_move': [
          {
            'session_id': 's',
            'after': {
              'start':
                  DateTime.now().add(const Duration(days: 3)).toIso8601String()
            }
          }
        ]
      }
    };
  }
}

void main() {
  test(
      'dates in Vietnamese speech and text are guarded without counting clock ranges',
      () {
    final now = DateTime(2026, 12, 13);
    final deadline = DateTime(2026, 12, 16, 20);
    RescheduleDay read(String text) =>
        RescheduleDay.parse(text, now: now, deadline: deadline);
    expect(
        read('giờ sang ngày 16 tháng 12 năm 2006').error, contains('đã qua'));
    expect(read('Dời sang 16/12/2036').error, contains('16/12/2026'));
    expect(read('Dời 31/02/2027').error, isNotNull);
    expect(
        read('Dời sang ngày 16 tháng 12 năm 2026').day, DateTime(2026, 12, 16));
    expect(read('Dời sang 19:55 ngày 16/12/2026').error, isNull);
    expect(read('Dời sang ngày mai').day, DateTime(2026, 12, 14));
    expect(read('Dời sang 18:30-19:45').day, isNull);
    expect(read('Dời từ 15/12 đến 16/12').day, isNull);
  });

  testWidgets(
      'retry reuses task and text, refuses wrong day instead of loading current',
      (tester) async {
    final api = _RetryApi();
    await tester.pumpWidget(MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: ScheduleComparisonScreen(
            reason: 'Đổi lịch',
            taskId: 't',
            trigger: 'user_reschedule',
            requestText: 'Dời sang ngày mai',
            api: api)));
    await tester.pumpAndSettle();
    expect(find.textContaining('Chưa có thay đổi cho ngày'), findsOneWidget);
    await tester.tap(find.text('Thử lại'));
    await tester.pumpAndSettle();
    expect(api.requests, ['Dời sang ngày mai', 'Dời sang ngày mai']);
    expect(api.currentCalls, 0);
    expect(find.textContaining('Phương án chưa khớp yêu cầu'), findsOneWidget);
    expect(find.text('Áp dụng lịch mới'), findsNothing);
  });
}
