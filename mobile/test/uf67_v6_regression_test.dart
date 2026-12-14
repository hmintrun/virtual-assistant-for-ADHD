import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/models/proposal_blockers.dart';
import 'package:proplan_va/screens/calendar_connect_screen.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/services/adaptation_api.dart';
import 'package:proplan_va/services/calendar_api.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';

class _SettingsProposal extends AdaptationApi {
  _SettingsProposal() : super(ApiClient(bindSession: false));

  @override
  Future<Map<String, dynamic>> proposal(String id) async => {
        'proposal_id': id,
        'status': 'pending',
        'trigger_reason': 'settings_change',
        'target_task_id': 'task',
        'feasibility': {
          'status': 'infeasible',
          'confirmable': false,
          'blocking_details': [
            {
              'code': 'DEADLINE_EXCEEDED',
              'earliest_start': '2020-05-02T11:00:00',
              'deadline': '2020-05-01T10:00:00',
              'required_slot_seconds': 1500,
            }
          ],
        },
      };
}

class _Calendar extends CalendarApi {
  _Calendar(this.health) : super(client: ApiClient(bindSession: false));
  final Map<String, dynamic> health;
  int attempts = 0;

  @override
  Future<List<CalendarConnection>> listConnections() async => [
        CalendarConnection(
          connectionId: 'connection',
          accountRef: 'test',
          state: 'connected',
          readCalendarIds: const [],
          writeCalendarId: 'focus',
          syncHealth: health,
        ),
      ];

  @override
  Future<List<CalendarItem>> listCalendars(String connectionId) async => [];

  @override
  Future<Uri> startAuthorization() async {
    attempts++;
    throw const ApiException('Chưa thể mở trình duyệt.');
  }
}

Future<void> _show(WidgetTester tester, Widget screen) async {
  tester.view.physicalSize = const Size(390, 1500);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(MaterialApp(
    theme: MelbelTheme.themeFor(isDark: false),
    home: screen,
  ));
  await tester.pumpAndSettle();
}

FocusSessionInfo _session(DateTime start) => FocusSessionInfo(
      sessionId: 'session',
      taskId: 'task',
      taskTitle: 'Đọc sách',
      stepTitle: 'Chương một',
      scheduledStart: start,
      scheduledEnd: start.add(const Duration(minutes: 25)),
      workSeconds: 1500,
      restSeconds: 0,
      microTaskText: '',
      segments: const [],
    );

void main() {
  testWidgets('early start requires an explicit earlier time', (tester) async {
    await _show(
      tester,
      ScheduleChangeReasonScreen(
        session: _session(DateTime.now().add(const Duration(hours: 1))),
        initialReason: 'missed_start',
      ),
    );
    expect(find.byType(TextField), findsNothing);
    expect(find.text('Xem thay đổi'), findsNothing);
    final cta = find.widgetWithText(PrimaryCta, 'Xem lịch sau khi đổi');
    expect(tester.widget<PrimaryCta>(cta).onPressed, isNull);
    await tester.tap(find.text('Sau 5 phút'));
    await tester.pumpAndSettle();
    expect(tester.widget<PrimaryCta>(cta).onPressed, isNotNull);
    expect(find.byType(ScheduleComparisonScreen), findsNothing);
  });

  testWidgets('late starts still allow an optional note', (tester) async {
    await _show(
      tester,
      ScheduleChangeReasonScreen(
        session: _session(DateTime.now().subtract(const Duration(hours: 1))),
        initialReason: 'missed_start',
      ),
    );
    expect(find.text('Bắt đầu trễ'), findsOneWidget);
    expect(find.byType(TextField), findsOneWidget);
    expect(find.text('Xem thay đổi'), findsOneWidget);
  });

  testWidgets('expired settings window gives a usable action', (tester) async {
    await _show(
      tester,
      ScheduleComparisonScreen(
        reason: 'Thay đổi cài đặt',
        proposalId: 'proposal',
        api: _SettingsProposal(),
      ),
    );
    expect(find.textContaining('Đã qua hạn chót'), findsOneWidget);
    expect(find.textContaining('11:00'), findsNothing);
    expect(find.textContaining('cần 25 phút liên tục'), findsOneWidget);
    expect(find.textContaining('Cài đặt trợ lý'), findsOneWidget);
    expect(find.text('Giữ lịch hiện tại'), findsOneWidget);
    expect(find.text('Mở thêm giờ rảnh'), findsNothing);
    expect(find.text('Lùi hạn chót'), findsNothing);
  });

  test('a zero-length slot is never a valid time range', () {
    final blockers = ProposalBlockers({
      'confirmable': true,
      'blocking_details': [
        {
          'earliest_start': '2030-01-01T11:00:00+07:00',
          'deadline': '2030-01-01T04:00:00Z',
        },
      ],
    });
    expect(blockers.canConfirm, isFalse);
    expect(blockers.describe(formatTime: (date) => 'time'),
        isNot(contains('Từ ')));
  });

  testWidgets('failed sync on connected calendar can reconnect',
      (tester) async {
    final api = _Calendar({'failed_jobs': 2});
    await _show(tester, CalendarConnectScreen(api: api));
    expect(find.text('Đồng bộ ngay'), findsOneWidget);
    await tester.tap(find.text('Kết nối lại Google Calendar'));
    await tester.pumpAndSettle();
    expect(api.attempts, 1);
    expect(find.text('Chưa thể mở trình duyệt.'), findsOneWidget);
  });

  testWidgets('healthy sync does not ask to reconnect', (tester) async {
    final api = _Calendar({'failed_jobs': 0, 'queued_jobs': 1});
    await _show(tester, CalendarConnectScreen(api: api));
    expect(find.text('Kết nối lại Google Calendar'), findsNothing);
    expect(find.text('Đồng bộ ngay'), findsOneWidget);
  });
}
