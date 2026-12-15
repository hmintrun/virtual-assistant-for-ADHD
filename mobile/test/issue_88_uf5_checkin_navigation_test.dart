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
import 'package:proplan_va/repositories/local_outbox_repository.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/screens/focus_screen.dart';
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
        'ISSUE #88 — MOBILE UF5 CHECK-IN NAVIGATION & ANSWER STATE PROOF LOG\n'
        'Branch: fix/issue-88-uf5-checkin-navigation\n'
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

  FocusSessionInfo buildSession({bool isLastStep = false}) => FocusSessionInfo(
        sessionId: 'sess-88',
        scheduleRevision: 4,
        taskId: 'task-88',
        isLastSessionOfStep: isLastStep,
        taskTitle: 'Ôn tập chương 4',
        stepTitle: 'Đọc slide & ghi chú',
        scheduledStart: DateTime.now().subtract(const Duration(minutes: 25)),
        scheduledEnd: DateTime.now(),
        workSeconds: 1500,
        restSeconds: 0,
        microTaskText: 'Mở slide bài 4',
        segments: const [],
      );

  InMemoryRunRepository buildRepo(FocusSessionInfo session) =>
      InMemoryRunRepository()
        ..saveActiveRun({
          'session': session.toJson(),
          'stage': FocusStage.ended.name,
          'resume_stage': FocusStage.active.name,
          'segment_index': 0,
          'actual_work_seconds': 1500,
          'work_seconds_in_segment': 1500,
          'server_run': {
            'run_id': 'run-88',
            'run_revision': 2,
            'check_in': {
              'checkin_id': 'ck-88',
              'response_revision': 1,
              'response_state': 'open',
            },
          },
          'owner_id': 'user-88',
        });

  Dio buildMockDio({
    required String scenarioLabel,
    required String mode, // 'ok' | 'offline' | 'http500'
    required List<({String method, String path, Map<String, dynamic>? data})>
        calls,
  }) {
    final dio = Dio();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          final body = options.data is Map
              ? Map<String, dynamic>.from(options.data as Map)
              : null;
          calls.add((method: options.method, path: options.path, data: body));

          if (mode == 'offline' &&
              options.path == '/check-ins/ck-88/response') {
            logProof(
              '[$scenarioLabel] --> ${options.method} ${options.path}\n'
              '  Body: ${jsonEncode(options.data)}\n'
              '[$scenarioLabel] <-- OFFLINE connectionError',
            );
            return handler.reject(
              DioException(
                requestOptions: options,
                type: DioExceptionType.connectionError,
              ),
            );
          }

          late Response<dynamic> response;
          if (options.method == 'PUT' &&
              options.path == '/check-ins/ck-88/response') {
            if (mode == 'http500') {
              response = Response(
                requestOptions: options,
                statusCode: 500,
                data: {
                  'error': {
                    'code': 'SERVER_ERROR',
                    'message': 'Máy chủ đang bận, thử lưu lại nhé.',
                  },
                },
              );
            } else {
              response = Response(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'checkin_id': 'ck-88',
                    'response_revision': 2,
                    'response_state': 'answered',
                    'session_outcome': body?['session_outcome'],
                  },
                },
              );
            }
          } else if (options.method == 'GET' &&
              options.path == '/runs/run-88/check-ins') {
            response = Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'items': [
                    {
                      'checkin_id': 'ck-88',
                      'response_revision': 1,
                      'response_state': 'open',
                    },
                  ],
                },
              },
            );
          } else {
            response = Response(requestOptions: options, statusCode: 404);
          }

          logProof(
            '[$scenarioLabel] --> ${options.method} ${options.path}\n'
            '  Headers: ${jsonEncode(Map<String, dynamic>.from(options.headers))}\n'
            '  Body: ${jsonEncode(options.data)}\n'
            '[$scenarioLabel] <-- HTTP ${response.statusCode}\n'
            '  Response: ${jsonEncode(response.data)}',
          );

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

  group('Issue #88 — UF5 check-in submission routing & retry guards', () {
    testWidgets(
        '1. Completed check-in with outboxRepo marks answered and replaces FocusScreen with NextFocusActionScreen',
        (tester) async {
      final calls = <({String method, String path, Map<String, dynamic>? data})>[];
      final dio = buildMockDio(
        scenarioLabel: 'CASE_1_COMPLETED_WITH_OUTBOX_ONLINE',
        mode: 'ok',
        calls: calls,
      );
      final outbox = _InMemoryOutboxRepo();
      final focus = FocusProvider(
        api: ApiClient(dio: dio, bindSession: false),
        repository: buildRepo(buildSession()),
        outboxRepository: outbox,
        voicePlayback: _SilentVoicePlaybackService(),
        ownerId: 'user-88',
      );
      await tester.runAsync(() => focus.restore());
      final streak = StreakProvider(
        api: ApiClient(bindSession: false),
        ownerId: 'user-88',
      );
      addTearDown(focus.dispose);
      addTearDown(streak.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<FocusProvider>.value(value: focus),
            ChangeNotifierProvider<StreakProvider>.value(value: streak),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const FocusScreen(),
                      ),
                    );
                  },
                  child: const Text('HomeStub'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('HomeStub'));
      await tester.pumpAndSettle();
      expect(find.byType(FocusScreen), findsOneWidget);

      await tester.tap(find.text('Hoàn thành'));
      await tester.pumpAndSettle();

      expect(calls.single.method, 'PUT');
      expect(calls.single.path, '/check-ins/ck-88/response');
      expect(calls.single.data?['session_outcome'], 'completed');
      expect(focus.canAnswerCheckIn, isFalse);
      expect(outbox.records, isEmpty);
      expect(find.byType(NextFocusActionScreen), findsOneWidget);
      expect(find.byType(FocusScreen), findsNothing);

      // Back from NextFocusActionScreen goes to HomeStub, NOT back to FocusScreen.
      final nextEl = tester.element(find.byType(NextFocusActionScreen));
      await Navigator.of(nextEl).maybePop();
      await tester.pumpAndSettle();
      expect(find.text('HomeStub'), findsOneWidget);
      expect(find.byType(FocusScreen), findsNothing);

      logProof(
        '[CASE_1_COMPLETED_WITH_OUTBOX_ONLINE] Replaced FocusScreen with NextFocusActionScreen; '
        'Back returned to HomeStub\n',
      );
    });

    testWidgets(
        '2. Incomplete outcome navigates via UF6 (ScheduleChangeReasonScreen) and removes answered FocusScreen',
        (tester) async {
      final calls = <({String method, String path, Map<String, dynamic>? data})>[];
      final dio = buildMockDio(
        scenarioLabel: 'CASE_2_INCOMPLETE_TO_UF6',
        mode: 'ok',
        calls: calls,
      );
      final focus = FocusProvider(
        api: ApiClient(dio: dio, bindSession: false),
        repository: buildRepo(buildSession()),
        outboxRepository: _InMemoryOutboxRepo(),
        voicePlayback: _SilentVoicePlaybackService(),
        ownerId: 'user-88',
      );
      await tester.runAsync(() => focus.restore());
      final streak = StreakProvider(
        api: ApiClient(bindSession: false),
        ownerId: 'user-88',
      );
      addTearDown(focus.dispose);
      addTearDown(streak.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<FocusProvider>.value(value: focus),
            ChangeNotifierProvider<StreakProvider>.value(value: streak),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const FocusScreen(),
                      ),
                    );
                  },
                  child: const Text('HomeStub'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('HomeStub'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Chưa xong'));
      await tester.pumpAndSettle();
      expect(find.byType(UnfinishedReviewScreen), findsOneWidget);

      await tester.tap(find.text('Ghi nhận tiến độ'));
      await tester.pumpAndSettle();

      expect(calls.single.method, 'PUT');
      expect(calls.single.path, '/check-ins/ck-88/response');
      expect(calls.single.data?['session_outcome'], 'incomplete');
      expect(focus.canAnswerCheckIn, isFalse);
      expect(find.byType(ScheduleChangeReasonScreen), findsOneWidget);
      expect(find.byType(FocusScreen), findsNothing);

      logProof('[CASE_2_INCOMPLETE_TO_UF6] Replaced FocusScreen with ScheduleChangeReasonScreen\n');
    });

    testWidgets(
        '3. Offline failure with outboxRepo queues response immediately, marks answered, and routes to NextFocusActionScreen',
        (tester) async {
      final calls = <({String method, String path, Map<String, dynamic>? data})>[];
      final dio = buildMockDio(
        scenarioLabel: 'CASE_3_OFFLINE_OUTBOX_FALLBACK',
        mode: 'offline',
        calls: calls,
      );
      final outbox = _InMemoryOutboxRepo();
      final focus = FocusProvider(
        api: ApiClient(dio: dio, bindSession: false),
        repository: buildRepo(buildSession()),
        outboxRepository: outbox,
        voicePlayback: _SilentVoicePlaybackService(),
        ownerId: 'user-88',
      );
      await tester.runAsync(() => focus.restore());
      final streak = StreakProvider(
        api: ApiClient(bindSession: false),
        ownerId: 'user-88',
      );
      addTearDown(focus.dispose);
      addTearDown(streak.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<FocusProvider>.value(value: focus),
            ChangeNotifierProvider<StreakProvider>.value(value: streak),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const FocusScreen(),
                      ),
                    );
                  },
                  child: const Text('HomeStub'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('HomeStub'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Hoàn thành'));
      await tester.pumpAndSettle();

      expect(outbox.records, hasLength(1));
      expect(outbox.records.single.eventType, OutboxEventType.checkinResponse);
      expect(outbox.records.single.endpoint, '/check-ins/ck-88/response');
      expect(focus.canAnswerCheckIn, isFalse);
      expect(focus.runError, isNull);
      expect(find.byType(NextFocusActionScreen), findsOneWidget);

      logProof('[CASE_3_OFFLINE_OUTBOX_FALLBACK] Enqueued checkinResponse & routed cleanly\n');
    });

    testWidgets(
        '4. HTTP 500 server error keeps FocusScreen open with SnackBar so user can retry without silent failure',
        (tester) async {
      final calls = <({String method, String path, Map<String, dynamic>? data})>[];
      final dio = buildMockDio(
        scenarioLabel: 'CASE_4_HTTP_500_RETRY_ALLOWED',
        mode: 'http500',
        calls: calls,
      );
      final focus = FocusProvider(
        api: ApiClient(dio: dio, bindSession: false),
        repository: buildRepo(buildSession()),
        outboxRepository: _InMemoryOutboxRepo(),
        voicePlayback: _SilentVoicePlaybackService(),
        ownerId: 'user-88',
      );
      await tester.runAsync(() => focus.restore());
      final streak = StreakProvider(
        api: ApiClient(bindSession: false),
        ownerId: 'user-88',
      );
      addTearDown(streak.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<FocusProvider>.value(value: focus),
            ChangeNotifierProvider<StreakProvider>.value(value: streak),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const FocusScreen(),
                      ),
                    );
                  },
                  child: const Text('HomeStub'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('HomeStub'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Hoàn thành'));
      await tester.pumpAndSettle();

      expect(find.byType(FocusScreen), findsOneWidget);
      expect(find.byType(NextFocusActionScreen), findsNothing);
      expect(focus.canAnswerCheckIn, isTrue);
      expect(
        find.descendant(
          of: find.byType(SnackBar),
          matching: find.text('Máy chủ đang bận, thử lưu lại nhé.'),
        ),
        findsOneWidget,
      );

      logProof('[CASE_4_HTTP_500_RETRY_ALLOWED] Kept FocusScreen open & surfaced SnackBar\n');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      focus.dispose();
    });
  });
}
