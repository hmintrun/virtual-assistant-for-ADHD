import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/models/outbox_record.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/streak_provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/providers/theme_provider.dart';
import 'package:proplan_va/repositories/local_outbox_repository.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/screens/home_screen.dart';
import 'package:proplan_va/services/calendar_api.dart';
import 'package:proplan_va/services/focus_native_controller.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _NoopAudioSink implements VoiceAudioSink {
  @override
  Future<void> playBytes(Uint8List bytes, {String? mimeType}) async {}

  @override
  Future<void> stop() async {}
}

class _NoopDeviceSpeaker implements DeviceSpeaker {
  @override
  Future<bool> speak(String text) async => false;

  @override
  Future<void> stop() async {}
}

class _SilentVoicePlaybackService extends VoicePlaybackService {
  _SilentVoicePlaybackService()
      : super(
          audioSink: _NoopAudioSink(),
          deviceSpeaker: _NoopDeviceSpeaker(),
          cache: MemoryTtsAudioCache(),
        );

  @override
  bool get isSpeaking => false;

  @override
  Future<CheckInPromptPlayback> speakCheckInPrompt({
    required String fallbackText,
    String kind = 'final',
    bool isFinalSessionOfStep = false,
    String? expectedOutput,
    String? sessionOutcome,
    String? voice,
  }) async =>
      CheckInPromptPlayback(
        prompt: const {},
        playback: VoicePlaybackResult(
          VoicePlaybackSource.textOnly,
          text: fallbackText,
        ),
      );

  @override
  Future<void> stop() async {}
}

class _InMemoryOutboxRepo extends LocalOutboxRepository {
  final List<OutboxRecord> records = [];

  @override
  Future<String> enqueueOutboxRecord(
    OutboxRecord record, {
    Duration holdDuration = Duration.zero,
  }) async {
    records.add(record);
    return record.clientEventId;
  }

  @override
  Future<bool> cancelOutboxRecord(String clientEventId,
          {DateTime? asOf, bool force = false}) async =>
      true;

  @override
  Future<void> clearAll() async => records.clear();

  @override
  Future<void> deleteRecord(String clientEventId) async {
    records.removeWhere((r) => r.clientEventId == clientEventId);
  }

  @override
  Future<List<OutboxRecord>> fetchPendingBatch({
    int limit = 20,
    DateTime? asOf,
  }) async =>
      List.unmodifiable(records);

  @override
  Future<List<OutboxRecord>> fetchPendingThoughtCaptures(
          {int limit = 20}) async =>
      const [];

  @override
  Future<int> getPendingCount({DateTime? asOf}) async => records.length;

  @override
  Future<int> getPendingThoughtCaptureCount() async => 0;

  @override
  Future<OutboxRecord?> getRecord(String clientEventId) async => null;

  @override
  Future<void> markConflict(String clientEventId, {String? reason}) async {}

  @override
  Future<void> markFailedTerminal(String clientEventId, String reason) async {}

  @override
  Future<void> markSynced(String clientEventId) async {}

  @override
  Future<void> scheduleRetry(
    String clientEventId, {
    required int nextRetrySeconds,
    String? error,
    DateTime? asOf,
  }) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final proofLogPath = Platform.environment['PROOF_LOG_PATH']?.trim();
  final proofEntries = <String>[];

  void logProof(String message) {
    if (proofLogPath == null || proofLogPath.isEmpty) return;
    proofEntries.add(message);
  }

  setUpAll(() {
    if (proofLogPath != null && proofLogPath.isNotEmpty) {
      final now = DateTime.now().toIso8601String();
      proofEntries.add(
        '========================================================================\n'
        'ISSUE #89 — MOBILE UF5/HOME CLEAR PENDING CHECK-IN BANNER PROOF LOG\n'
        'Branch: fix/issue-89-clear-pending-checkin-banner\n'
        'Generated: $now\n'
        '========================================================================\n',
      );
    }
  });

  tearDownAll(() async {
    if (proofLogPath != null && proofLogPath.isNotEmpty) {
      final file = File(proofLogPath);
      await file.parent.create(recursive: true);
      await file.writeAsString(proofEntries.join('\n'), flush: true);
    }
  });

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({'focus_device_id': 'test-device'});
    MelbelSnackBarGuard.resetForTest();
  });

  FocusSessionInfo buildSession() => FocusSessionInfo(
        sessionId: 'sess-89',
        scheduleRevision: 4,
        taskId: 'task-89',
        isLastSessionOfStep: true,
        taskTitle: 'Ôn thi cuối kỳ',
        stepTitle: 'Làm bài tập chương 5',
        scheduledStart: DateTime.now().subtract(const Duration(minutes: 25)),
        scheduledEnd: DateTime.now(),
        workSeconds: 1500,
        restSeconds: 0,
        microTaskText: 'Mở bài tập 1',
        segments: const [],
      );

  InMemoryRunRepository buildRepo(
    FocusSessionInfo session, {
    required String runId,
    required String checkInId,
    Map<String, dynamic>? pendingResponse,
  }) =>
      InMemoryRunRepository()
        ..saveActiveRun({
          'session': session.toJson(),
          'stage': FocusStage.ended.name,
          'resume_stage': FocusStage.active.name,
          'segment_index': 0,
          'actual_work_seconds': 1500,
          'work_seconds_in_segment': 1500,
          if (pendingResponse != null) 'pending_response': pendingResponse,
          'server_run': {
            'run_id': runId,
            'run_revision': 2,
            'check_in': {
              'checkin_id': checkInId,
              'response_revision': 1,
              'response_state': 'open',
            },
          },
          'owner_id': 'user-89',
        });

  Dio buildMockDio({
    required String scenarioLabel,
    String checkInId = 'ck-89',
    String runId = 'run-89',
    String refreshState = 'open',
  }) {
    final dio = Dio();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          late Response<dynamic> response;
          var shouldLog = true;
          if (options.method == 'PUT' &&
              options.path == '/check-ins/$checkInId/response') {
            final body = options.data is Map
                ? Map<String, dynamic>.from(options.data as Map)
                : <String, dynamic>{};
            response = Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'checkin_id': checkInId,
                  'response_revision': 2,
                  'response_state': 'answered',
                  'session_outcome': body['session_outcome'],
                  'step_completed': body['step_completed'],
                },
              },
            );
          } else if (options.method == 'GET' &&
              options.path == '/runs/$runId/check-ins') {
            response = Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'items': [
                    {
                      'checkin_id': checkInId,
                      'response_revision': 1,
                      'response_state': refreshState,
                    },
                  ],
                },
              },
            );
          } else if (options.method == 'GET' &&
              (options.path == '/schedule' ||
                  options.path == '/calendar/connections')) {
            shouldLog = false;
            response = Response(
              requestOptions: options,
              statusCode: 200,
              data: {'data': {'items': const []}},
            );
          } else if (options.method == 'GET' &&
              (options.path == '/proposals/current' ||
                  options.path == '/suggestions/current' ||
                  options.path == '/runs/active')) {
            shouldLog = false;
            response = Response(requestOptions: options, statusCode: 404);
          } else {
            response = Response(requestOptions: options, statusCode: 404);
          }

          if (shouldLog) {
            logProof(
              '[$scenarioLabel] --> ${options.method} ${options.path}\n'
              '  Headers: ${jsonEncode(Map<String, dynamic>.from(options.headers))}\n'
              '  Body: ${jsonEncode(options.data)}\n'
              '[$scenarioLabel] <-- HTTP ${response.statusCode}\n'
              '  Response: ${jsonEncode(response.data)}',
            );
          }

          if ((response.statusCode ?? 500) >= 400) {
            return handler.reject(
              DioException(
                requestOptions: options,
                response: response,
                type: DioExceptionType.badResponse,
              ),
            );
          }
          return handler.resolve(response);
        },
      ),
    );
    return dio;
  }

  for (final nativeOnly in [false, true]) {
    for (final answered in [false, true]) {
      test('Cold start revalidates final check-in (nativeOnly=$nativeOnly, answered=$answered)',
          () async {
        const runId = 'run-89-restart';
        const checkInId = 'ck-89-restart';
        final repo = nativeOnly
            ? InMemoryRunRepository()
            : buildRepo(buildSession(), runId: runId, checkInId: checkInId);
        final dio = buildMockDio(
          scenarioLabel: 'CASE_89_COLD_START',
          checkInId: checkInId,
          runId: runId,
          refreshState: answered ? 'answered' : 'open',
        );
        final requestedRuns = <String>[];
        dio.interceptors.insert(
          0,
          InterceptorsWrapper(
            onRequest: (options, handler) {
              if (options.path.endsWith('/check-ins')) {
                requestedRuns.add(options.path);
                expect(options.queryParameters['kind'], 'final');
              }
              handler.next(options);
            },
          ),
        );
        final focus = FocusProvider(
          api: ApiClient(dio: dio, bindSession: false),
          repository: repo,
          nativeRecoveryChecker: NativeRecoveryChecker.fromCallback(
            () async => const FocusRecovery(
              FocusRecoveryState.awaitingCheckIn,
              runId: runId,
            ),
          ),
          outboxRepository: _InMemoryOutboxRepo(),
          voicePlayback: _SilentVoicePlaybackService(),
          ownerId: 'user-89',
        );
        addTearDown(focus.dispose);
        final visibleStates = <bool>[];
        focus.addListener(() => visibleStates.add(focus.awaitingCheckIn));

        await focus.restore(recoverRemoteActiveRun: true);

        expect(requestedRuns, ['/runs/$runId/check-ins']);
        expect(focus.awaitingCheckIn, !answered);
        if (answered) {
          expect(visibleStates, isNot(contains(true)));
          expect(await repo.loadActiveRun(), isNull);
        }
      });
    }
  }

  group('Issue #89 — Clear Home pending check-in banner after submission', () {
    testWidgets(
        '1 & 2. Answering check-in clears Home banner immediately and stale refreshRunCheckIn never resurrects it',
        (tester) async {
      final dio = buildMockDio(
        scenarioLabel: 'CASE_1_2_CLEAR_AND_NO_RESURRECT',
        checkInId: 'ck-89',
        runId: 'run-89',
        refreshState: 'open',
      );
      final api = ApiClient(dio: dio, bindSession: false);
      final focus = FocusProvider(
        api: api,
        repository: buildRepo(
          buildSession(),
          runId: 'run-89',
          checkInId: 'ck-89',
          // Simulate returning to Home before check-in finished syncing so Home renders the pending banner.
          pendingResponse: {
            'expected_response_revision': 1,
            'session_outcome': 'completed',
          },
        ),
        outboxRepository: _InMemoryOutboxRepo(),
        voicePlayback: _SilentVoicePlaybackService(),
        ownerId: 'user-89',
      );
      await tester.runAsync(() => focus.restore());
      final task = TaskProvider(
        planningApi: PlanningApi(client: api),
        calendarApi: CalendarApi(client: api),
      );
      final streak = StreakProvider(api: api, ownerId: 'user-89');
      final theme = ThemeProvider();
      addTearDown(focus.dispose);
      addTearDown(task.dispose);
      addTearDown(streak.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ThemeProvider>.value(value: theme),
            ChangeNotifierProvider<TaskProvider>.value(value: task),
            ChangeNotifierProvider<FocusProvider>.value(value: focus),
            ChangeNotifierProvider<StreakProvider>.value(value: streak),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: HomeScreen(api: api, embeddedInShell: true),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 120));

      expect(find.text('Chờ xác nhận kết quả'), findsOneWidget);
      expect(find.text('Xem kết quả phiên'), findsOneWidget);

      await tester.runAsync(() async {
        await focus.answerCheckIn('completed', stepCompleted: true);
      });
      await tester.pump(const Duration(milliseconds: 120));

      expect(focus.hasOpenCheckIn, isFalse);
      expect(focus.hasUnfinishedServerRun, isFalse);
      expect(focus.awaitingCheckIn, isFalse);
      expect(find.text('Chờ xác nhận kết quả'), findsNothing);
      expect(find.text('Xem kết quả phiên'), findsNothing);

      // Simulate stale GET /runs/run-89/check-ins still returning response_state='open'.
      await tester.runAsync(() => focus.refreshRunCheckIn());
      await tester.pump(const Duration(milliseconds: 120));

      expect(focus.hasOpenCheckIn, isFalse);
      expect(focus.hasUnfinishedServerRun, isFalse);
      expect(find.text('Chờ xác nhận kết quả'), findsNothing);
      expect(find.text('Xem kết quả phiên'), findsNothing);

      logProof(
        '[CASE_1_2_CLEAR_AND_NO_RESURRECT] Verified banner cleared after PUT /check-ins/ck-89/response '
        'and remained hidden after stale GET /runs/run-89/check-ins\n',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      theme.dispose();
    });

    testWidgets(
        '3. Another genuinely unanswered check-in still displays pending banner on Home',
        (tester) async {
      final dio = buildMockDio(
        scenarioLabel: 'CASE_3_OTHER_UNANSWERED_STAYS_VISIBLE',
        checkInId: 'ck-89-other',
        runId: 'run-89-other',
      );
      final api = ApiClient(dio: dio, bindSession: false);
      final focus = FocusProvider(
        api: api,
        repository: buildRepo(
          buildSession(),
          runId: 'run-89-other',
          checkInId: 'ck-89-other',
          pendingResponse: {
            'expected_response_revision': 1,
            'session_outcome': 'completed',
          },
        ),
        outboxRepository: _InMemoryOutboxRepo(),
        voicePlayback: _SilentVoicePlaybackService(),
        ownerId: 'user-89',
      );
      await tester.runAsync(() => focus.restore());
      final task = TaskProvider(
        planningApi: PlanningApi(client: api),
        calendarApi: CalendarApi(client: api),
      );
      final streak = StreakProvider(api: api, ownerId: 'user-89');
      final theme = ThemeProvider();
      addTearDown(focus.dispose);
      addTearDown(task.dispose);
      addTearDown(streak.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ThemeProvider>.value(value: theme),
            ChangeNotifierProvider<TaskProvider>.value(value: task),
            ChangeNotifierProvider<FocusProvider>.value(value: focus),
            ChangeNotifierProvider<StreakProvider>.value(value: streak),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: HomeScreen(api: api, embeddedInShell: true),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 120));

      expect(focus.hasOpenCheckIn, isTrue);
      expect(find.text('Chờ xác nhận kết quả'), findsOneWidget);
      expect(find.text('Xem kết quả phiên'), findsOneWidget);

      logProof(
        '[CASE_3_OTHER_UNANSWERED_STAYS_VISIBLE] Verified unrelated unanswered check-in ck-89-other stays visible\n',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      theme.dispose();
    });
  });
}
