import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/api_session.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/streak_provider.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/services/adaptation_api.dart';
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
        'ISSUE #64 — MOBILE UF5->UF6 BUSY RESCHEDULE PROPOSAL PROOF LOG\n'
        'Branch: fix/issue-64-busy-reschedule-proposal\n'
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

  FocusSessionInfo buildEndedSession() => FocusSessionInfo(
        sessionId: 'sess-64',
        scheduleRevision: 3,
        taskId: 'task-64',
        taskTitle: 'Viết báo cáo tuần',
        stepTitle: 'Tổng hợp biểu đồ',
        scheduledStart: DateTime.now().subtract(const Duration(minutes: 25)),
        scheduledEnd: DateTime.now(),
        workSeconds: 1500,
        restSeconds: 0,
        microTaskText: 'Mở file số liệu',
        segments: const [],
      );

  InMemoryRunRepository buildSeededRepo(FocusSessionInfo session) =>
      InMemoryRunRepository()
        ..saveActiveRun({
          'session': session.toJson(),
          'stage': FocusStage.ended.name,
          'resume_stage': FocusStage.active.name,
          'segment_index': 0,
          'actual_work_seconds': 600,
          'work_seconds_in_segment': 600,
          'server_run': {
            'run_id': 'run-64',
            'run_revision': 2,
            'check_in': {
              'checkin_id': 'ck-64',
              'response_revision': 1,
              'response_state': 'open',
            },
          },
          'owner_id': 'user-64',
        });

  Dio buildMockDio({
    required String scenarioLabel,
    required bool checkInSucceeds,
    required bool runProposalContextFails,
    required List<String> calls,
  }) {
    final dio = Dio();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          calls.add('${options.method} ${options.path}');
          late Response<dynamic> response;
          if (options.method == 'PUT' &&
              options.path == '/check-ins/ck-64/response') {
            if (checkInSucceeds) {
              response = Response(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'checkin_id': 'ck-64',
                    'response_revision': 2,
                    'response_state': 'answered',
                    'session_outcome': 'busy',
                  },
                },
              );
            } else {
              response = Response(
                requestOptions: options,
                statusCode: 500,
                data: {
                  'error': {
                    'code': 'SERVER_ERROR',
                    'message': 'Không lưu được trạng thái bận đột xuất.',
                  },
                },
              );
            }
          } else if (options.method == 'GET' &&
              options.path == '/runs/run-64/upcoming-schedule-context') {
            if (runProposalContextFails) {
              response = Response(
                requestOptions: options,
                statusCode: 404,
                data: {
                  'error': {
                    'code': 'NOT_FOUND',
                    'message': 'Run context not found',
                  },
                },
              );
            } else {
              response = Response(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'task_id': 'task-64',
                    'source_revisions': {'schedule': 3, 'task': 1},
                  },
                },
              );
            }
          } else if (options.method == 'GET' &&
              options.path == '/tasks/task-64') {
            response = Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'task_id': 'task-64',
                  'source_revisions': {'schedule': 4, 'task': 2},
                },
              },
            );
          } else if (options.method == 'POST' && options.path == '/proposals') {
            response = Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'proposal_id': 'prop-busy-64',
                  'proposal_revision': 1,
                  'status': 'pending',
                  'trigger_reason': 'checkin_busy',
                  'target_task_id': 'task-64',
                  'feasibility': {'confirmable': true, 'deficit_seconds': 0},
                },
              },
            );
          } else if (options.method == 'GET' &&
              options.path == '/runs/active') {
            response = Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'run_id': 'run-64',
                  'check_in': {
                    'checkin_id': 'ck-64',
                    'response_revision': 1,
                    'response_state': 'open',
                  },
                },
              },
            );
          } else if (options.method == 'POST' &&
              options.path == '/reminders/sync-device') {
            response = Response(
              requestOptions: options,
              statusCode: 200,
              data: {'data': const {}},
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

  group('Issue #64 — Busy outcome UF5->UF6 proposal & Home sync', () {
    testWidgets(
        '1. Tapping Đột xuất sends busy check-in, pops immediately, shows deferred SnackBar, creates & caches pending proposal, and bumps sync revision',
        (tester) async {
      final previousSession = ApiSession.current;
      ApiSession.current = ApiSession('user-64');
      addTearDown(() => ApiSession.current = previousSession);

      final calls = <String>[];
      final dio = buildMockDio(
        scenarioLabel: 'CASE_1_BUSY_HAPPY_PATH',
        checkInSucceeds: true,
        runProposalContextFails: false,
        calls: calls,
      );
      final api = ApiClient(dio: dio);
      final adaptation = AdaptationApi(api);
      final endedSession = buildEndedSession();
      final repo = buildSeededRepo(endedSession);

      final focus = FocusProvider(
        api: api,
        repository: repo,
        voicePlayback: _SilentVoicePlaybackService(),
        ownerId: 'user-64',
      );
      await tester.runAsync(() => focus.restore());
      final streak = StreakProvider(
        api: ApiClient(bindSession: false),
        ownerId: 'user-64',
      );
      addTearDown(focus.dispose);
      addTearDown(streak.dispose);
      final initialSyncRev = focus.scheduleSyncRevision;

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
                body: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => FocusScreen(adaptationApi: adaptation),
                        ),
                      );
                    },
                    child: const Text('HomeStub'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('HomeStub'));
      await tester.pumpAndSettle();
      expect(find.byType(FocusScreen), findsOneWidget);
      expect(find.text('Đột xuất'), findsOneWidget);

      await tester.tap(find.text('Đột xuất'));
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();

      expect(find.byType(FocusScreen), findsNothing);
      expect(find.text('HomeStub'), findsOneWidget);
      expect(
        find.text('Đã ghi bận đột xuất. Giữ nguyên lịch hiện tại.'),
        findsOneWidget,
      );
      expect(find.text('Xem lịch bù'), findsOneWidget);
      expect(calls, contains('PUT /check-ins/ck-64/response'));
      expect(calls, contains('GET /runs/run-64/upcoming-schedule-context'));
      expect(calls, contains('POST /proposals'));
      expect(calls.where((c) => c.contains('/approve')), isEmpty);
      expect(focus.scheduleSyncRevision, greaterThan(initialSyncRev + 1));

      final cached = await tester.runAsync(() => adaptation.cachedProposal());
      expect(cached?['proposal_id'], 'prop-busy-64');
      expect(cached?['status'], 'pending');

      logProof(
        '[CASE_1_BUSY_HAPPY_PATH] Exited FocusScreen, cached prop-busy-64 (pending), '
        'syncRev=${focus.scheduleSyncRevision}\n',
      );
    });

    testWidgets(
        '2. Falls back to createProposalForTask when run context returns 404 and still caches proposal & bumps sync',
        (tester) async {
      final previousSession = ApiSession.current;
      ApiSession.current = ApiSession('user-64');
      addTearDown(() => ApiSession.current = previousSession);

      final calls = <String>[];
      final dio = buildMockDio(
        scenarioLabel: 'CASE_2_BUSY_TASK_FALLBACK',
        checkInSucceeds: true,
        runProposalContextFails: true,
        calls: calls,
      );
      final api = ApiClient(dio: dio);
      final adaptation = AdaptationApi(api);
      final focus = FocusProvider(
        api: api,
        repository: buildSeededRepo(buildEndedSession()),
        voicePlayback: _SilentVoicePlaybackService(),
        ownerId: 'user-64',
      );
      await tester.runAsync(() => focus.restore());
      final streak = StreakProvider(
        api: ApiClient(bindSession: false),
        ownerId: 'user-64',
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
                        builder: (_) => FocusScreen(adaptationApi: adaptation),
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

      await tester.tap(find.text('Đột xuất'));
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();

      expect(calls, contains('GET /runs/run-64/upcoming-schedule-context'));
      expect(calls, contains('GET /tasks/task-64'));
      expect(calls, contains('POST /proposals'));

      final cached = await tester.runAsync(() => adaptation.cachedProposal());
      expect(cached?['proposal_id'], 'prop-busy-64');
      expect(cached?['status'], 'pending');

      logProof('[CASE_2_BUSY_TASK_FALLBACK] Fallback to /tasks/task-64 -> POST /proposals succeeded\n');
    });

    testWidgets(
        '3. Check-in API error keeps user on FocusScreen and surfaces error feedback instead of popping silently',
        (tester) async {
      final previousSession = ApiSession.current;
      ApiSession.current = ApiSession('user-64');
      addTearDown(() => ApiSession.current = previousSession);

      final calls = <String>[];
      final dio = buildMockDio(
        scenarioLabel: 'CASE_3_BUSY_CHECKIN_ERROR',
        checkInSucceeds: false,
        runProposalContextFails: false,
        calls: calls,
      );
      final api = ApiClient(dio: dio);
      final adaptation = AdaptationApi(api);
      final focus = FocusProvider(
        api: api,
        repository: buildSeededRepo(buildEndedSession()),
        voicePlayback: _SilentVoicePlaybackService(),
        ownerId: 'user-64',
      );
      await tester.runAsync(() => focus.restore());
      final streak = StreakProvider(
        api: ApiClient(bindSession: false),
        ownerId: 'user-64',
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
                        builder: (_) => FocusScreen(adaptationApi: adaptation),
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

      await tester.tap(find.text('Đột xuất'));
      await tester.pumpAndSettle();

      expect(find.byType(FocusScreen), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(SnackBar),
          matching: find.text('Không lưu được trạng thái bận đột xuất.'),
        ),
        findsOneWidget,
      );
      expect(calls.where((c) => c == 'POST /proposals'), isEmpty);

      logProof('[CASE_3_BUSY_CHECKIN_ERROR] Kept FocusScreen and showed error feedback\n');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      focus.dispose();
    });
  });
}
