import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/screens/calendar_screen.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/screens/uf2_screens.dart';
import 'package:proplan_va/services/adaptation_api.dart';
import 'package:proplan_va/services/candidate_timing.dart';
import 'package:proplan_va/services/schedule_service.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:proplan_va/services/voice_two_tier_service.dart';

class _Api extends ApiClient {
  _Api({this.linked = true, this.status = 'completed'})
      : super(bindSession: false);
  @override
  String? get ownerId => activeOwner;
  String? activeOwner;
  String requestedState = 'preferences_applied';
  final bool linked;
  final String status;
  final sent = <(String, Object?)>[];
  @override
  Future<Map<String, dynamic>> getData(String path,
      {Map<String, dynamic>? queryParameters}) async {
    final now = DateTime.now();
    final past = DateTime(now.year, now.month - 1, 12, 14);
    if (path == '/schedule') {
      return {
        'items': [
          {
            'session_id': 'a',
            'step_id': 's',
            'title': 'Bài tập lịch sử',
            'status': status,
            'scheduled_start': past.toIso8601String(),
            'scheduled_end':
                past.add(const Duration(minutes: 25)).toIso8601String()
          },
        ]
      };
    }
    if (path == '/tasks') {
      return {
        'items': [
          if (linked)
            {
              'task_id': 't',
              'revision': 7,
              'title': 'Ôn bài QA',
              'steps': [
                {'step_id': 's', 'title': 'Đọc chương hai'}
              ]
            },
        ]
      };
    }
    if (path.startsWith('/proposals/')) {
      return {
        'proposal_id': 'p',
        'trigger_reason': 'settings_change',
        'status': 'pending',
        'proposal_revision': 3,
        'stale': false,
        'feasibility': {
          'status': 'feasible',
          'confirmable': true,
          'deficit_seconds': 0
        },
        'proposed_changes': <String, dynamic>{},
      };
    }
    throw StateError(path);
  }

  @override
  Future<Map<String, dynamic>> postData(String path,
      {Object? data,
      String? idempotencyKey,
      bool idempotent = true,
      Duration? receiveTimeout,
      Duration? sendTimeout,
      CancelToken? cancelToken}) async {
    sent.add((path, data));
    return {'status': 'rejected', 'requested_state': requestedState};
  }
}

class _Voice extends VoiceTranscriptionService {
  _Voice(this.low) : super.forCheckIn(api: _Api());
  final bool low;
  @override
  Future<VoiceTranscriptionResult> transcribeM4aWithMetadata(String path,
          {required String recordingId,
          String? thoughtId,
          CancelToken? cancelToken}) async =>
      VoiceTranscriptionResult.fromJson({
        'text': 'Mình làm được một nửa rồi.',
        'low_confidence': low,
        'checkin_hint': {
          'session_outcome': 'partial',
          'completed_percent': 50,
          'remaining_percent': 50,
          'remaining_note': 'Còn 50% công việc.'
        }
      });
}

Widget _app(Widget child) =>
    MaterialApp(theme: MelbelTheme.themeFor(isDark: false), home: child);
void main() {
  test('#198 tải lại sau khi xóa, chỉ lọc phiên đã xóa của đúng tài khoản',
      () async {
    FlutterSecureStorage.setMockInitialValues({});
    final api = _Api(linked: false)..activeOwner = 'qa-a';
    Future<List<Map<String, dynamic>>> load() => ScheduleService(api)
        .loadCalendarMonth(DateTime(2026, 12), DateTime(2027, 1));
    expect((await load()).single['session_id'], 'a');
    await ScheduleService.recordDeletedSessions('qa-a', ['b']);
    expect((await load()).single['session_id'], 'a');
    await ScheduleService.recordDeletedSessions('qa-a', ['a']);
    expect(await load(), isEmpty);
    api.activeOwner = 'qa-b';
    expect((await load()).single['session_id'], 'a');
  });

  test('#193 169 + 24 = 193 phút, không cộng đệm hai lần', () {
    final timing = CandidateTiming.scheduled([
      for (final m in [42, 42, 42, 43])
        {
          'work_seconds': m * 60,
          'rest_seconds': 360,
          'duration_seconds': (m + 6) * 60
        }
    ]);
    const budget =
        CandidateBudget({'fully_scheduled': true, 'required_seconds': 11580});
    expect(timing.restSeconds, 1440);
    expect(CandidateTiming.label(budget.total(timing, 0)), '193 phút');
    expect(budget.reason, isNull);
    expect(CandidateTiming.label(1082), '18 phút 2 giây');
  });
  test('#193 không chốt khi còn 180 giây chưa xếp', () {
    const candidate = PlanCandidateModel(raw: {
      'stale': false,
      'feasibility': {'status': 'feasible', 'unscheduled_seconds': 180},
      'sessions': [
        {'client_step_key': 's'}
      ]
    });
    expect(candidate.isFeasible, isFalse);
    expect(CandidateBudget(candidate.feasibility).reason, contains('3 phút'));
  });
  testWidgets('#193 phần chưa xếp khác thiếu giờ, đọc nguyên nhân của API',
      (tester) async {
    const message =
        'Còn 3 phút làm việc chưa xếp được. Giữa các phiên cần 15 phút chuyển tiếp.';
    const budget = CandidateBudget({
      'deficit_seconds': 0,
      'unscheduled_seconds': 180,
      'blocking_reasons': [
        {'code': 'FRAGMENTED_FREE_SLOTS', 'message': message}
      ]
    });
    await tester.pumpWidget(_app(FeasibilityScreen(
        availableSeconds: 1800,
        deficitSeconds: 0,
        constraintReason: budget.reason)));
    await tester.pumpAndSettle();
    expect(find.text(message), findsOneWidget);
    expect(find.textContaining('Thiếu 15 phút'), findsNothing);
  });
  testWidgets('#193 không làm tròn cả 2 giây thành một phút', (tester) async {
    await tester.pumpWidget(_app(const FeasibilityScreen(
        requiredSeconds: 1082, availableSeconds: 1080, deficitSeconds: 2)));
    await tester.pumpAndSettle();
    expect(find.text('Cần 18 phút 2 giây · Rảnh 18 phút · Thiếu 2 giây'),
        findsOneWidget);
    expect(find.textContaining('Thiếu 1 phút'), findsNothing);
  });
  for (final status in [
    'completed',
    'skipped',
    'scheduled',
    'incomplete',
    'orphan'
  ]) {
    testWidgets('#198 xem lịch tháng trước $status, không bắt đầu lại',
        (tester) async {
      tester.view.physicalSize = const Size(390, 845);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final linked = status != 'orphan';
      final api = _Api(linked: linked, status: linked ? status : 'completed');
      await tester.pumpWidget(_app(CalendarScreen(client: api)));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Tháng trước'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('12').first);
      await tester.pumpAndSettle();
      expect(find.text('Thêm việc ngày này'), findsNothing);
      final title = linked ? 'Đọc chương hai' : 'Bài tập lịch sử';
      await tester.tap(find
          .descendant(of: find.byType(BottomSheet), matching: find.text(title))
          .first);
      await tester.pumpAndSettle();
      expect(find.text(title).hitTestable(), findsOneWidget);
      expect(find.text('Bắt đầu phiên này'), findsNothing);
      expect(
          find.text('Xóa công việc'), linked ? findsOneWidget : findsNothing);
      if (!linked) {
        expect(find.textContaining('Không tìm thấy công việc gốc'),
            findsOneWidget);
      }
      expect(api.sent, isEmpty);
    });
  }
  for (final saved in [true, false]) {
  testWidgets('#195 giữ lịch kiểm tra server xác nhận lưu cài đặt, saved=$saved', (tester) async {
    final api = _Api()..requestedState = saved ? 'preferences_applied' : 'unchanged';
    await tester.pumpWidget(_app(ScheduleComparisonScreen(
        reason: 'Thay đổi cài đặt',
        trigger: 'settings_change',
        proposalId: 'p',
        api: AdaptationApi(api))));
    await tester.pumpAndSettle();
    expect(find.textContaining('sẽ lưu cài đặt mới'), findsOneWidget);
    final keep = find.text('Giữ lịch hiện tại');
    await tester.ensureVisible(keep);
    await tester.tap(keep);
    await tester.pumpAndSettle();
    expect(api.sent.single.$1, '/proposals/p/reject');
    expect(api.sent.single.$2,
        {'expected_proposal_revision': 3, 'save_preferences': true});
    expect(find.textContaining('Chưa xác nhận được việc lưu cài đặt'),
        saved ? findsNothing : findsOneWidget);
    if (!saved) {
      expect(find.textContaining('Đã lưu cài đặt và giữ lịch hiện tại.'), findsNothing);
    }
  });
  }
  test('#195 giữ lịch UF6 thường không lưu cài đặt', () async {
    final api = _Api();
    await AdaptationApi(api)
        .updateProposal('reject', {'proposal_id': 'p', 'proposal_revision': 3});
    expect(api.sent.single.$2, {'expected_proposal_revision': 3});
  });
  for (final low in [false, true]) {
    test('#206 gợi ý từ server qua STT, low=$low', () async {
      final service = TwoTierSttService.fromVoiceService(_Voice(low));
      final result =
          await service.transcribeTwoTier('fake.m4a', recordingId: 'qa-206');
      expect(result.halfComplete, !low);
      expect(result.lowConfidence, low);
    });
  }
  test('#206 không dùng gợi ý sai dữ liệu', () {
    final r = VoiceTranscriptionResult.fromJson({
      'text': 'Chưa rõ',
      'checkin_hint': {
        'session_outcome': 'partial',
        'completed_percent': 50,
        'remaining_percent': 70
      }
    });
    expect(r.halfComplete, isFalse);
  });
  for (final phrase in [
    'Mình chưa làm được một nửa',
    'Mình làm được một nửa chưa?',
    'Còn nửa giờ',
    'Tôi hoàn thành 50% hay 70%'
  ]) {
    test('#206 không ghi 50% từ "$phrase"',
        () => expect(isExplicitHalfProgress(phrase), isFalse));
  }
}
