import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/services/planning_api.dart';

class _SilentSpeaker implements PlanSpeaker {
  @override
  Future<void> speak(String text) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> prefetch(String text) async {}
}

class _EditableCandidateTask extends TaskProvider {
  _EditableCandidateTask(this._cand);

  PlanCandidateModel _cand;
  int editCalls = 0;
  int? lastEstimatedSeconds;

  @override
  PlanCandidateModel? get candidate => _cand;

  @override
  Future<void> editCandidateStep({
    required String clientStepKey,
    required String title,
    required String expectedOutput,
    required int estimatedBaseSeconds,
  }) async {
    editCalls++;
    lastEstimatedSeconds = estimatedBaseSeconds;
    final updatedSteps = _cand.steps
        .map((s) => s['client_step_key'] == clientStepKey
            ? {
                ...s,
                'title': title,
                'expected_output': expectedOutput,
                'estimated_base_seconds': estimatedBaseSeconds,
              }
            : s)
        .toList();
    _cand = PlanCandidateModel.fromJson({
      'candidate_id': _cand.candidateId,
      'review_revision': _cand.reviewRevision + 1,
      'stale': false,
      'feasibility': const {'status': 'feasible', 'confirmable': true},
      'steps': updatedSteps,
      'sessions': _cand.sessions,
    });
    notifyListeners();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  testWidgets(
      'P0: CandidateReviewScreen step edit submits and disposes without controller error',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final task = _EditableCandidateTask(PlanCandidateModel.fromJson({
      'candidate_id': 'cand-p0',
      'review_revision': 1,
      'stale': false,
      'feasibility': const {'status': 'feasible', 'confirmable': true},
      'steps': const [
        {
          'client_step_key': 'step-1',
          'title': 'Ôn chương 3',
          'expected_output': 'Tóm tắt 2 trang',
          'estimated_base_seconds': 1800,
        },
      ],
      'sessions': const [],
    }));
    addTearDown(task.dispose);

    await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
      value: task,
      child: MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: CandidateReviewScreen(
          speaker: _SilentSpeaker(),
          scheduledSessions: const [],
        ),
      ),
    ));
    await tester.pumpAndSettle();

    await tester.drag(find.byType(ListView).first, const Offset(0, -900));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('plan-step-edit-0')));
    await tester.pumpAndSettle();

    await tester.tap(find.text('25p'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Gửi thay đổi'));
    await tester.tap(find.text('Gửi thay đổi'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(task.editCalls, 1);
    expect(task.lastEstimatedSeconds, 1500);
  });

  test(
      'P1: ApiClient.deleteData includes Idempotency-Key whenever provided and omits when absent',
      () async {
    final recordedHeaders = <Map<String, dynamic>>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          recordedHeaders.add(Map<String, dynamic>.from(options.headers));
          handler.resolve(
            Response<Map<String, dynamic>>(
              requestOptions: options,
              statusCode: 200,
              data: <String, dynamic>{'data': <String, dynamic>{'deleted': true}},
            ),
          );
        },
      ),
    );
    final api = ApiClient(dio: dio, bindSession: false);

    await api.deleteData('/thoughts/th-1', idempotencyKey: 'del_thought_key');
    expect(recordedHeaders.last['Idempotency-Key'], 'del_thought_key');

    await api.deleteData('/drafts/draft-1');
    expect(recordedHeaders.last.containsKey('Idempotency-Key'), isFalse);
  });

  group('P1: Confirmed/deleted task never leaves zombie draft card on Home', () {
    test(
        'clearConfirmedTaskIfMatches and deleteCurrentDraft(409) clear confirmed draft state',
        () async {
      final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            if (options.method == 'POST' &&
                options.path == '/drafts/draft-z1/confirm-summary') {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 200,
                  data: <String, dynamic>{
                    'data': <String, dynamic>{
                      'draft_id': 'draft-z1',
                      'stage': 'planning',
                      'can_plan': true,
                      'summary': <String, dynamic>{
                        'title': 'Học 10 từ vựng',
                        'scope': '10 từ',
                        'can_plan': true,
                      },
                      'summary_revision': 1,
                      'summary_confirmed_revision': 1,
                      'planning_input_revision': 1,
                      'input_source': 'text',
                    },
                  },
                ),
              );
              return;
            }
            if (options.method == 'POST' &&
                options.path == '/drafts/draft-z1/candidates') {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 201,
                  data: <String, dynamic>{
                    'data': <String, dynamic>{
                      'candidate_id': 'cand-z1',
                      'draft_id': 'draft-z1',
                      'review_revision': 1,
                      'source_summary_revision': 1,
                      'source_planning_input_revision': 1,
                      'stale': false,
                      'feasibility': <String, dynamic>{
                        'status': 'feasible',
                        'confirmable': true,
                      },
                      'source_revisions': <String, dynamic>{
                        'summary_revision': 1,
                        'planning_input_revision': 1,
                      },
                      'steps': [
                        {'client_step_key': 's1', 'title': 'Bản nháp'},
                      ],
                      'sessions': [
                        {
                          'client_step_key': 's1',
                          'scheduled_start': '2099-06-01T10:00:00+07:00',
                          'scheduled_end': '2099-06-01T10:25:00+07:00',
                        },
                      ],
                    },
                  },
                ),
              );
              return;
            }
            if (options.method == 'POST' &&
                options.path == '/candidates/cand-z1/confirm') {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 201,
                  data: <String, dynamic>{
                    'data': <String, dynamic>{
                      'task': <String, dynamic>{
                        'task_id': 'task-z1',
                        'title': 'Học 10 từ vựng',
                        'scope': '10 từ',
                        'status': 'scheduled',
                        'revision': 1,
                        'sessions': <dynamic>[],
                      },
                      'schedule_version': <String, dynamic>{'version_number': 2},
                    },
                  },
                ),
              );
              return;
            }
            if (options.method == 'DELETE' &&
                options.path == '/drafts/draft-z1') {
              handler.reject(
                DioException(
                  requestOptions: options,
                  type: DioExceptionType.badResponse,
                  response: Response<Map<String, dynamic>>(
                    requestOptions: options,
                    statusCode: 409,
                    data: <String, dynamic>{
                      'error': <String, dynamic>{
                        'code': 'INVALID_STATE_TRANSITION',
                        'message': 'Bản nháp đã chốt thành công việc.',
                        'next_action': 'reload_and_review',
                      },
                    },
                  ),
                ),
              );
              return;
            }
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: <String, dynamic>{'data': <String, dynamic>{}},
              ),
            );
          },
        ),
      );

      final planningApi = PlanningApi(
        client: ApiClient(dio: dio, bindSession: false),
        ownerId: 'zombie-test',
      );
      final task = TaskProvider(
        planningApi: planningApi,
        ownerId: 'zombie-test',
      );
      addTearDown(task.dispose);

      await task.openServerDraft(
        const PlanningDraftModel(
          draftId: 'draft-z1',
          stage: 'collecting',
          summary: {
            'title': 'Học 10 từ vựng',
            'scope': '10 từ',
            'can_plan': true,
          },
          summaryRevision: 1,
          summaryConfirmedRevision: 1,
          planningInputRevision: 1,
          inputSource: 'text',
          rawInput: 'Học 10 từ vựng',
        ),
      );
      await task.generateCandidateOnBackend();
      await task.confirmCandidateOnBackend();
      expect(task.hasUnconfirmedDraft, isFalse);

      task.clearConfirmedTaskIfMatches('task-z1');
      expect(task.draft, isNull);
      expect(task.candidate, isNull);
      expect(task.hasUnconfirmedDraft, isFalse);

      await task.openServerDraft(
        const PlanningDraftModel(
          draftId: 'draft-z1',
          stage: 'planning',
          summary: {'title': 'Học 10 từ vựng', 'scope': '10 từ'},
          summaryRevision: 1,
          planningInputRevision: 1,
          inputSource: 'text',
          rawInput: 'Học 10 từ vựng',
        ),
      );
      await task.deleteCurrentDraft();
      expect(task.draft, isNull);
      expect(task.hasUnconfirmedDraft, isFalse);
    });

    test('restoreBackendState clears confirmed draft whose server task returns 404',
        () async {
      final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            if (options.method == 'POST' &&
                options.path == '/drafts/draft-z2/candidates') {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 201,
                  data: <String, dynamic>{
                    'data': <String, dynamic>{
                      'candidate_id': 'cand-z2',
                      'draft_id': 'draft-z2',
                      'review_revision': 1,
                      'source_summary_revision': 1,
                      'source_planning_input_revision': 1,
                      'stale': false,
                      'feasibility': <String, dynamic>{
                        'status': 'feasible',
                        'confirmable': true,
                      },
                      'source_revisions': <String, dynamic>{
                        'summary_revision': 1,
                        'planning_input_revision': 1,
                      },
                      'steps': [
                        {'client_step_key': 's1', 'title': 'Bản nháp'},
                      ],
                      'sessions': [
                        {
                          'client_step_key': 's1',
                          'scheduled_start': '2099-06-01T10:00:00+07:00',
                          'scheduled_end': '2099-06-01T10:25:00+07:00',
                        },
                      ],
                    },
                  },
                ),
              );
              return;
            }
            if (options.method == 'POST' &&
                options.path == '/candidates/cand-z2/confirm') {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 201,
                  data: <String, dynamic>{
                    'data': <String, dynamic>{
                      'task': <String, dynamic>{
                        'task_id': 'task-z2',
                        'title': 'Việc đã xóa',
                        'scope': '1 phần',
                        'status': 'scheduled',
                        'revision': 1,
                        'sessions': <dynamic>[],
                      },
                      'schedule_version': <String, dynamic>{'version_number': 2},
                    },
                  },
                ),
              );
              return;
            }
            if (options.method == 'GET' &&
                options.path == '/candidates/cand-z2') {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 200,
                  data: <String, dynamic>{
                    'data': <String, dynamic>{
                      'candidate_id': 'cand-z2',
                      'draft_id': 'draft-z2',
                      'review_revision': 1,
                      'source_summary_revision': 1,
                      'source_planning_input_revision': 1,
                      'stale': false,
                      'feasibility': <String, dynamic>{
                        'status': 'feasible',
                        'confirmable': true,
                      },
                      'source_revisions': <String, dynamic>{
                        'summary_revision': 1,
                        'planning_input_revision': 1,
                      },
                      'steps': [
                        {'client_step_key': 's1', 'title': 'Bản nháp'},
                      ],
                      'sessions': [
                        {
                          'client_step_key': 's1',
                          'scheduled_start': '2099-06-01T10:00:00+07:00',
                          'scheduled_end': '2099-06-01T10:25:00+07:00',
                        },
                      ],
                    },
                  },
                ),
              );
              return;
            }
            if (options.method == 'GET' &&
                options.path == '/drafts/draft-z2') {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 200,
                  data: <String, dynamic>{
                    'data': <String, dynamic>{
                      'draft_id': 'draft-z2',
                      'stage': 'confirmed',
                      'confirmed_task_id': 'task-z2',
                      'summary': <String, dynamic>{
                        'title': 'Việc đã xóa',
                        'scope': '1 phần',
                      },
                      'summary_revision': 2,
                      'planning_input_revision': 2,
                      'input_source': 'text',
                    },
                  },
                ),
              );
              return;
            }
            if (options.method == 'GET' && options.path == '/tasks/task-z2') {
              handler.reject(
                DioException(
                  requestOptions: options,
                  type: DioExceptionType.badResponse,
                  response: Response<Map<String, dynamic>>(
                    requestOptions: options,
                    statusCode: 404,
                    data: <String, dynamic>{
                      'error': <String, dynamic>{
                        'code': 'RESOURCE_NOT_FOUND',
                        'message': 'Không tìm thấy công việc.',
                      },
                    },
                  ),
                ),
              );
              return;
            }
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: <String, dynamic>{'data': <String, dynamic>{}},
              ),
            );
          },
        ),
      );

      final planningApi = PlanningApi(
        client: ApiClient(dio: dio, bindSession: false),
        ownerId: 'zombie-restore',
      );
      final task = TaskProvider(
        planningApi: planningApi,
        ownerId: 'zombie-restore',
      );
      addTearDown(task.dispose);

      await task.openServerDraft(
        const PlanningDraftModel(
          draftId: 'draft-z2',
          stage: 'planning',
          summary: {
            'title': 'Việc đã xóa',
            'scope': '1 phần',
            'can_plan': true,
          },
          summaryRevision: 1,
          summaryConfirmedRevision: 1,
          planningInputRevision: 1,
          inputSource: 'text',
        ),
      );
      await task.generateCandidateOnBackend();
      await task.confirmCandidateOnBackend();
      await task.restoreBackendState();

      expect(task.draft, isNull);
      expect(task.hasUnconfirmedDraft, isFalse);
    });
  });

  testWidgets(
      'P2: Material DatePicker renders cleanly at 390x844 under MelbelTheme',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () {
                  showDatePicker(
                    context: context,
                    initialDate: DateTime(2026, 12, 12),
                    firstDate: DateTime(2026, 12, 11),
                    lastDate: DateTime(2027, 12, 31),
                    helpText: 'Chọn hạn chót',
                  );
                },
                child: const Text('Mở lịch'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Mở lịch'));
    await tester.pumpAndSettle();

    expect(find.byType(DatePickerDialog), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
