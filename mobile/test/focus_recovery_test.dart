import 'dart:async';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/api_session.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/models/outbox_record.dart';
import 'package:proplan_va/models/task_model.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/repositories/local_database_manager.dart';
import 'package:proplan_va/repositories/local_outbox_repository.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/services/focus_native_controller.dart';
import 'package:proplan_va/services/lock_screen_service.dart';
import 'package:proplan_va/services/outbox_replay_worker.dart';
import 'package:proplan_va/services/timer_service.dart';
import 'package:proplan_va/services/voice_playback_service.dart';

class _NoopVoiceSink implements VoiceAudioSink {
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

VoicePlaybackService _noopVoicePlayback() => VoicePlaybackService(
      post: (_, __) async => <String, dynamic>{},
      audioSink: _NoopVoiceSink(),
      deviceSpeaker: _NoopDeviceSpeaker(),
      cache: MemoryTtsAudioCache(),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ApiSession.current = ApiSession('test_owner', token: 'valid_test_token');
  });

  tearDown(() {
    ApiSession.current = null;
  });

  group('Test Case 1: UTC Timestamp Invariant (TD-B2)', () {
    test('OutboxRecord and SQLite map enforce ISO-8601 UTC with trailing Z', () async {
      final localTime = DateTime(2026, 11, 18, 14, 30, 0); // Local time
      final record = OutboxRecord(
        clientEventId: 'evt_utc_test_1',
        eventType: OutboxEventType.checkinResponse,
        endpoint: '/test-utc',
        httpMethod: 'POST',
        payload: {'key': 'val'},
        occurredAt: localTime,
        holdUntil: localTime,
      );

      // Verify Dart fields are in UTC
      expect(record.occurredAt.isUtc, isTrue);
      expect(record.holdUntil.isUtc, isTrue);

      // Verify serialization to Map contains trailing 'Z'
      final map = record.toMap();
      expect(map['occurred_at'], endsWith('Z'));
      expect(map['hold_until'], endsWith('Z'));
      expect(map['created_at'], endsWith('Z'));

      // Verify deserialization from Map preserves UTC
      final restored = OutboxRecord.fromMap(map);
      expect(restored.occurredAt.isUtc, isTrue);
      expect(restored.holdUntil.isUtc, isTrue);
      expect(restored.occurredAt.toIso8601String(), endsWith('Z'));
      expect(restored.holdUntil.toIso8601String(), endsWith('Z'));
    });

    test('LocalOutboxRepository enqueues and queries with UTC boundary', () async {
      final repo = InMemoryOutboxRepository();
      final nowUtc = DateTime.now().toUtc();
      final record = OutboxRecord(
        clientEventId: 'evt_repo_utc_1',
        eventType: OutboxEventType.checkinResponse,
        endpoint: '/checkin/1',
        httpMethod: 'PUT',
        payload: {'status': 'done'},
        occurredAt: nowUtc.subtract(const Duration(seconds: 10)),
        holdUntil: nowUtc.subtract(const Duration(seconds: 5)),
      );

      await repo.enqueueOutboxRecord(record);

      final batch = await repo.fetchPendingBatch(asOf: nowUtc);
      expect(batch.length, 1);
      expect(batch.first.clientEventId, 'evt_repo_utc_1');
      expect(batch.first.holdUntil.isUtc, isTrue);
    });
  });

  group('Test Case 2: Outbox Error Classification & No Swallowing (TD-B3)', () {
    test('Classifies 422 as failed_terminal (dead-letter, no retry)', () async {
      final repo = InMemoryOutboxRepository();
      final now = DateTime.now().toUtc();
      await repo.enqueueOutboxRecord(OutboxRecord(
        clientEventId: 'evt_422',
        eventType: OutboxEventType.checkinResponse,
        endpoint: '/fail-422',
        httpMethod: 'POST',
        payload: {'bad': 'data'},
        occurredAt: now,
        holdUntil: now,
      ));

      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
          handler.reject(DioException(
            requestOptions: options,
            response: Response(
              requestOptions: options,
              statusCode: 422,
              data: {'detail': 'Validation error'},
            ),
          ));
        }));

      final worker = OutboxReplayWorker(
        repository: repo,
        apiClient: ApiClient(dio: dio),
      );

      final report = await worker.triggerReplay(asOf: now);
      expect(report.terminalFailedIds, contains('evt_422'));

      final updated = await repo.getRecord('evt_422');
      expect(updated?.status, OutboxStatus.failedTerminal);
      expect(updated?.lastError, contains('422'));
    });

    test('Classifies 409 as conflict_needs_rebase (does not block queue)', () async {
      final repo = InMemoryOutboxRepository();
      final now = DateTime.now().toUtc();
      await repo.enqueueOutboxRecord(OutboxRecord(
        clientEventId: 'evt_409',
        eventType: OutboxEventType.checkinResponse,
        endpoint: '/fail-409',
        httpMethod: 'POST',
        payload: {'revision': 1},
        occurredAt: now,
        holdUntil: now,
      ));

      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
          handler.reject(DioException(
            requestOptions: options,
            response: Response(
              requestOptions: options,
              statusCode: 409,
              data: {'detail': 'Conflict: revision mismatch'},
            ),
          ));
        }));

      final worker = OutboxReplayWorker(
        repository: repo,
        apiClient: ApiClient(dio: dio),
      );

      final report = await worker.triggerReplay(asOf: now);
      expect(report.conflictIds, contains('evt_409'));

      final updated = await repo.getRecord('evt_409');
      expect(updated?.status, OutboxStatus.conflictNeedsRebase);
      expect(updated?.lastError, contains('409'));
    });

    test('Classifies 401 as paused auth and triggers token renewal', () async {
      final repo = InMemoryOutboxRepository();
      final now = DateTime.now().toUtc();
      await repo.enqueueOutboxRecord(OutboxRecord(
        clientEventId: 'evt_401',
        eventType: OutboxEventType.checkinResponse,
        endpoint: '/fail-401',
        httpMethod: 'POST',
        payload: {},
        occurredAt: now,
        holdUntil: now,
      ));

      var renewCalled = false;
      final session = ApiSession('test_owner', token: 'expired_token');
      session.renew = () async {
        renewCalled = true;
        return true;
      };
      ApiSession.current = session;

      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
          handler.reject(DioException(
            requestOptions: options,
            response: Response(
              requestOptions: options,
              statusCode: 401,
              data: {'detail': 'Unauthorized'},
            ),
          ));
        }));

      final worker = OutboxReplayWorker(
        repository: repo,
        apiClient: ApiClient(dio: dio),
      );

      final report = await worker.triggerReplay(asOf: now);
      expect(report.isPausedAuth, isTrue);
      expect(renewCalled, isTrue);

      final record = await repo.getRecord('evt_401');
      // 401 does not increase retry count or mark terminal
      expect(record?.retryCount, 0);
      expect(record?.status, OutboxStatus.pending);
    });

    test('Connection error applies exponential backoff and never dead-letters', () async {
      final repo = InMemoryOutboxRepository();
      final now = DateTime.now().toUtc();
      await repo.enqueueOutboxRecord(OutboxRecord(
        clientEventId: 'evt_offline',
        eventType: OutboxEventType.checkinResponse,
        endpoint: '/fail-conn',
        httpMethod: 'POST',
        payload: {},
        occurredAt: now,
        holdUntil: now,
        retryCount: 1,
      ));

      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
          handler.reject(DioException(
            requestOptions: options,
            type: DioExceptionType.connectionTimeout,
            message: 'Connection timed out',
          ));
        }));

      final worker = OutboxReplayWorker(
        repository: repo,
        apiClient: ApiClient(dio: dio),
      );

      final report = await worker.triggerReplay(asOf: now);
      expect(report.transientFailedIds, contains('evt_offline'));

      final updated = await repo.getRecord('evt_offline');
      expect(updated?.status, OutboxStatus.failed);
      expect(updated?.retryCount, 2);
      expect(updated?.holdUntil.isAfter(now), isTrue);
    });

    test('Server 500 retries up to 5 times then transitions to failed_terminal', () async {
      final repo = InMemoryOutboxRepository();
      final now = DateTime.now().toUtc();
      await repo.enqueueOutboxRecord(OutboxRecord(
        clientEventId: 'evt_500',
        eventType: OutboxEventType.checkinResponse,
        endpoint: '/fail-500',
        httpMethod: 'POST',
        payload: {},
        occurredAt: now,
        holdUntil: now,
        retryCount: 4, // 5th attempt
      ));

      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
          handler.reject(DioException(
            requestOptions: options,
            response: Response(
              requestOptions: options,
              statusCode: 500,
              data: {'detail': 'Internal Server Error'},
            ),
          ));
        }));

      final worker = OutboxReplayWorker(
        repository: repo,
        apiClient: ApiClient(dio: dio),
      );

      final report = await worker.triggerReplay(asOf: now);
      expect(report.terminalFailedIds, contains('evt_500'));

      final updated = await repo.getRecord('evt_500');
      expect(updated?.status, OutboxStatus.failedTerminal);
      expect(updated?.lastError, contains('Exceeded max server retries (5)'));
    });

    test('HTTP 408 Request Timeout is treated as transient (not dead-lettered)', () async {
      final repo = InMemoryOutboxRepository();
      final now = DateTime.now().toUtc();
      await repo.enqueueOutboxRecord(OutboxRecord(
        clientEventId: 'evt_408',
        eventType: OutboxEventType.checkinResponse,
        endpoint: '/fail-408',
        httpMethod: 'POST',
        payload: {},
        occurredAt: now,
        holdUntil: now,
        retryCount: 0,
      ));

      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
          handler.reject(DioException(
            requestOptions: options,
            response: Response(
              requestOptions: options,
              statusCode: 408,
              data: {'detail': 'Request Timeout'},
            ),
          ));
        }));

      final worker = OutboxReplayWorker(
        repository: repo,
        apiClient: ApiClient(dio: dio),
      );

      final report = await worker.triggerReplay(asOf: now);
      expect(report.transientFailedIds, contains('evt_408'));
      expect(report.terminalFailedIds, isEmpty);

      final updated = await repo.getRecord('evt_408');
      expect(updated?.status, OutboxStatus.failed);
      expect(updated?.retryCount, 1);
    });

    test('OutboxReplayWorker pauses replay when ApiSession.current is null (DEFECT-W4-06)', () async {
      ApiSession.current = null;
      final repo = InMemoryOutboxRepository();
      final now = DateTime.now().toUtc();
      await repo.enqueueOutboxRecord(OutboxRecord(
        clientEventId: 'evt_null_session',
        eventType: OutboxEventType.checkinResponse,
        endpoint: '/test-null-auth',
        httpMethod: 'POST',
        payload: {},
        occurredAt: now,
        holdUntil: now,
      ));

      final dio = Dio();
      final worker = OutboxReplayWorker(
        repository: repo,
        apiClient: ApiClient(dio: dio, bindSession: false),
      );

      final report = await worker.triggerReplay(asOf: now);
      expect(report.isPausedAuth, isTrue);
      expect(report.totalProcessed, 0);

      final record = await repo.getRecord('evt_null_session');
      expect(record?.status, OutboxStatus.pending);
    });
  });

  group('Test Case 3: Crash Recovery Sequence (TD-B4)', () {
    for (final entry in [
      (age: 301, native: FocusRecoveryState.running, expired: true),
      (age: 120, native: FocusRecoveryState.running, expired: false),
      (age: 120, native: FocusRecoveryState.checkInExpired, expired: false),
      (age: 301, native: FocusRecoveryState.awaitingCheckIn, expired: true),
    ]) {
      test('Ignore ${entry.native.name} snapshot from another run at +${entry.age}s', () async {
        final now = DateTime.now().toUtc();
        final end = now.subtract(Duration(seconds: entry.age));
        final nativeEnd = switch (entry.native) {
          FocusRecoveryState.running => now.add(const Duration(minutes: 25)),
          FocusRecoveryState.checkInExpired => now.subtract(const Duration(minutes: 8)),
          _ => now.subtract(const Duration(minutes: 1)),
        };
        final repository = InMemoryRunRepository();
        final session = FocusSessionInfo(
          sessionId: 'current-session',
          scheduleRevision: 1,
          taskTitle: 'Việc hiện tại',
          stepTitle: 'Đọc tài liệu',
          scheduledStart: end.subtract(const Duration(minutes: 25)),
          scheduledEnd: end,
          workSeconds: 1500,
          restSeconds: 0,
          microTaskText: 'Mở tài liệu',
          segments: const [],
        );
        await repository.saveActiveRun({
          'session': session.toJson(),
          'server_run': {
            'run_id': 'current-run',
            'device_id': 'device',
            'run_revision': 1,
          },
          'run_ends_at': end.toIso8601String(),
          'stage': 'active',
        });
        final provider = FocusProvider(
          repository: repository,
          nativeRecoveryChecker: NativeRecoveryChecker.fromCallback(
            () async => FocusRecovery(
              entry.native,
              runId: 'other-run',
              endsAt: nativeEnd,
            ),
          ),
        );
        addTearDown(provider.dispose);
        await provider.restore();
        expect(provider.checkInExpired, entry.expired);
        expect(provider.awaitingCheckIn, !entry.expired);
      });
    }

    test('Restore checks checkInExpired (>= 300s) BEFORE runEndedWhileClosed', () async {
      final now = DateTime.now();
      final runEndedAt = now.subtract(const Duration(seconds: 301)); // 301s ago (> 300s)

      final repository = InMemoryRunRepository();
      await repository.saveActiveRun({
        'session': {
          'session_id': 'session_rec_1',
          'task_id': 'task_1',
          'step_id': 'step_1',
          'schedule_revision': 1,
          'task_title': 'Công việc 1',
          'step_title': 'Bước 1',
          'scheduled_start': runEndedAt.subtract(const Duration(minutes: 25)).toIso8601String(),
          'scheduled_end': runEndedAt.toIso8601String(),
          'work_seconds': 1500,
          'rest_seconds': 300,
          'micro_task_text': 'Khởi động',
          'segments': [
            {'kind': 'work', 'duration_seconds': 1500},
          ],
        },
        'server_run': {
          'run_id': 'run_rec_1',
          'device_id': 'device_1',
          'run_revision': 1,
        },
        'run_ends_at': runEndedAt.toIso8601String(),
        'timer_deadline': runEndedAt.toIso8601String(),
        'timer_duration': 1500,
        'stage': 'active',
      });

      final outboxRepo = InMemoryOutboxRepository();
      final provider = FocusProvider(
        repository: repository,
        outboxRepository: outboxRepo,
      );
      addTearDown(provider.dispose);

      await provider.restore();

      // Expired: >= 300s
      expect(provider.checkInExpired, isTrue);
      expect(provider.awaitingCheckIn, isFalse);

      // Active run must be cleared from storage
      final activeRun = await repository.loadActiveRun();
      expect(activeRun, isNull);

      // Must enqueue end request to /runs/run_rec_1/end with POST (not a fake 404 endpoint)
      final outboxRecords = await outboxRepo.fetchPendingBatch();
      expect(outboxRecords.isNotEmpty, isTrue);
      final endRecord = outboxRecords.first;
      expect(endRecord.endpoint, '/runs/run_rec_1/end');
      expect(endRecord.httpMethod, 'POST');
      expect(endRecord.payload['end_reason'], 'timer_elapsed');

      // Banner can be cleared
      provider.clearCheckInExpiredBanner();
      expect(provider.checkInExpired, isFalse);
    });

    test('Restore sets awaitingCheckIn == true when within 5m window (< 300s)', () async {
      final now = DateTime.now();
      final runEndedAt = now.subtract(const Duration(seconds: 120)); // 120s ago (< 300s)

      final repository = InMemoryRunRepository();
      await repository.saveActiveRun({
        'session': {
          'session_id': 'session_rec_2',
          'task_id': 'task_2',
          'step_id': 'step_2',
          'schedule_revision': 1,
          'task_title': 'Công việc 2',
          'step_title': 'Bước 2',
          'scheduled_start': runEndedAt.subtract(const Duration(minutes: 25)).toIso8601String(),
          'scheduled_end': runEndedAt.toIso8601String(),
          'work_seconds': 1500,
          'rest_seconds': 300,
          'micro_task_text': 'Khởi động',
          'segments': [
            {'kind': 'work', 'duration_seconds': 1500},
          ],
        },
        'server_run': {
          'run_id': 'run_rec_2',
          'device_id': 'device_2',
          'run_revision': 1,
        },
        'run_ends_at': runEndedAt.toIso8601String(),
        'timer_deadline': runEndedAt.toIso8601String(),
        'timer_duration': 1500,
        'stage': 'active',
      });

      final provider = FocusProvider(
        repository: repository,
      );
      addTearDown(provider.dispose);

      await provider.restore();

      // Within 5 min window: awaitingCheckIn == true, checkInExpired == false
      expect(provider.awaitingCheckIn, isTrue);
      expect(provider.checkInExpired, isFalse);
    });

    test('NativeRecoveryChecker triggers checkInExpired correctly', () async {
      final repository = InMemoryRunRepository();
      final checker = NativeRecoveryChecker.fromCallback(() async {
        return const FocusRecovery(FocusRecoveryState.checkInExpired, runId: 'native_run_1');
      });

      final provider = FocusProvider(
        repository: repository,
        nativeRecoveryChecker: checker,
      );
      addTearDown(provider.dispose);

      await provider.restore();

      expect(provider.checkInExpired, isTrue);
      expect(provider.awaitingCheckIn, isFalse);
    });
  });

  group('Test Case 4: Offline Start Guard (TD-B5)', () {
    test('Throws ApiException when offline and no prior server receipt exists', () async {
      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
          handler.reject(DioException(
            requestOptions: options,
            type: DioExceptionType.connectionError,
            message: 'No internet connection',
          ));
        }));

      final repository = InMemoryRunRepository();
      final provider = FocusProvider(
        api: ApiClient(dio: dio),
        repository: repository,
      );
      addTearDown(provider.dispose);

      final now = DateTime.now();
      await provider.startSession(FocusSessionInfo(
        sessionId: 'session_guard_1',
        scheduleRevision: 1,
        taskTitle: 'Công việc thử',
        stepTitle: 'Bước thử',
        scheduledStart: now,
        scheduledEnd: now.add(const Duration(minutes: 25)),
        workSeconds: 1500,
        restSeconds: 300,
        microTaskText: 'Khởi động',
        segments: const [],
      ));

      // Attempt startRun without network connection
      await provider.startRun();

      // Verify fake timer did not start and error was recorded
      expect(provider.isActiveRun, isFalse);
      expect(provider.runError, contains('Cần có kết nối mạng để bắt đầu phiên tập trung.'));
    });

    test('Adopts active run when start returns 409 ACTIVE_RUN_EXISTS (DEFECT-W4-03)', () async {
      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
          if (options.path.contains('/start')) {
            handler.reject(DioException(
              requestOptions: options,
              response: Response(
                requestOptions: options,
                statusCode: 409,
                data: {
                  'error': {
                    'code': 'ACTIVE_RUN_EXISTS',
                    'message': 'Active run already exists',
                  }
                },
              ),
            ));
          } else if (options.path == '/runs/active') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'run_id': 'run_adopted_409',
                  'session_id': 'session_adopt_409',
                  'planned_ends_at': DateTime.now().toUtc().add(const Duration(minutes: 25)).toIso8601String(),
                }
              },
            ));
          } else {
            handler.next(options);
          }
        }));

      final repository = InMemoryRunRepository();
      final provider = FocusProvider(
        api: ApiClient(dio: dio),
        repository: repository,
      );
      addTearDown(provider.dispose);

      final now = DateTime.now();
      await provider.startSession(FocusSessionInfo(
        sessionId: 'session_adopt_409',
        scheduleRevision: 1,
        taskTitle: 'Công việc 409',
        stepTitle: 'Bước 409',
        scheduledStart: now,
        scheduledEnd: now.add(const Duration(minutes: 25)),
        workSeconds: 1500,
        restSeconds: 300,
        microTaskText: 'Khởi động',
        segments: const [],
      ));

      await provider.startRun();

      expect(provider.isActiveRun, isTrue);
      expect(provider.runError, isNull);
      expect(provider.serverRunId, 'run_adopted_409');
    });
  });

  group('Test Case 5: Multi-Account Isolation & DB Lifecycle (TD-B1)', () {
    test('Sanitizes ownerId and produces distinct database file names', () {
      expect(
        LocalDatabaseManager.sanitizeOwnerId('user@domain.com:123'),
        'user_domain_com_123',
      );
      expect(
        LocalDatabaseManager.databaseFileName('user_A'),
        'proplan_user_A.db',
      );
      expect(
        LocalDatabaseManager.databaseFileName('user_B'),
        'proplan_user_B.db',
      );
    });

    test('closeCurrentDatabase cleans up instance and handles concurrent calls', () async {
      final manager = LocalDatabaseManager(customDatabasesPath: '/tmp/db_test');
      expect(manager.currentDatabase, isNull);
      expect(manager.currentOwnerId, isNull);

      // Calling close when already closed should complete cleanly without error
      await expectLater(manager.closeCurrentDatabase(), completes);
      expect(manager.currentDatabase, isNull);
      expect(manager.currentOwnerId, isNull);
    });
  });

  group('Test Case 6: Reinstall Device Recovery & Focus Error Titles', () {
    test(
        'restore() recovers server active run and adopts old device_id after reinstall',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      SharedPreferences.setMockInitialValues({
        'focus_device_id': 'fresh-reinstalled-device',
      });
      String? endedDeviceId;
      final now = DateTime.now().toUtc();
      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
          if (options.path == '/runs/active') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'run_id': 'run_reinstalled_1',
                  'session_id': 'session_reinstalled_1',
                  'device_id': 'old-device-id',
                  'run_revision': 3,
                  'run_state': 'running',
                  'active_phase': 'work',
                  'segment_index': 0,
                  'work_elapsed_seconds': 0,
                  'rest_elapsed_seconds': 0,
                  'started_at': now.subtract(const Duration(minutes: 2)).toIso8601String(),
                  'planned_ends_at': now.add(const Duration(minutes: 23)).toIso8601String(),
                  'settings_snapshot': {
                    'session': {
                      'session_id': 'session_reinstalled_1',
                      'title': 'Ôn thi sau khi cài lại',
                      'scheduled_start': now.subtract(const Duration(minutes: 2)).toIso8601String(),
                      'scheduled_end': now.add(const Duration(minutes: 23)).toIso8601String(),
                      'work_seconds': 1500,
                      'rest_seconds': 0,
                      'micro_task_text': 'Mở đề',
                      'segments': [
                        {'kind': 'work', 'duration_seconds': 1500, 'order_index': 0},
                      ],
                    },
                  },
                },
              },
            ));
          } else if (options.path == '/runs/run_reinstalled_1/end') {
            final body = Map<String, dynamic>.from(options.data as Map);
            endedDeviceId = body['device_id'] as String?;
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'run_id': 'run_reinstalled_1',
                  'session_id': 'session_reinstalled_1',
                  'device_id': 'old-device-id',
                  'run_revision': 4,
                  'run_state': 'ended',
                  'check_in': {
                    'checkin_id': 'chk_1',
                    'response_state': 'open',
                    'response_revision': 0,
                  },
                },
              },
            ));
          } else {
            handler.reject(DioException(
              requestOptions: options,
              type: DioExceptionType.badResponse,
              response: Response(requestOptions: options, statusCode: 404),
            ));
          }
        }));

      final provider = FocusProvider(
        api: ApiClient(dio: dio),
        repository: InMemoryRunRepository(),
      );
      addTearDown(provider.dispose);

      await provider.restore(recoverRemoteActiveRun: true);
      expect(provider.isActiveRun, isTrue);
      expect(provider.serverRunId, 'run_reinstalled_1');
      expect(provider.session?.stepTitle, 'Ôn thi sau khi cài lại');

      await provider.endEarly();
      expect(endedDeviceId, 'old-device-id');
      expect(provider.runError, isNull);
    });

    test(
        '409 ACTIVE_RUN_EXISTS on different session exposes blocking run and ends with server device_id',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      SharedPreferences.setMockInitialValues({
        'focus_device_id': 'new-device-id',
      });
      String? endedDeviceId;
      final now = DateTime.now().toUtc();
      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
          if (options.path == '/sessions/session_b/start') {
            handler.reject(DioException(
              requestOptions: options,
              response: Response(
                requestOptions: options,
                statusCode: 409,
                data: {
                  'error': {
                    'code': 'ACTIVE_RUN_EXISTS',
                    'message': 'Đang có phiên chính khác chạy. Hãy mở lại phiên đó hoặc kết thúc hợp lệ trước.',
                  }
                },
              ),
            ));
          } else if (options.path == '/runs/active') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'run_id': 'run_old_a',
                  'session_id': 'session_a',
                  'device_id': 'old-device-id',
                  'run_revision': 2,
                  'run_state': 'running',
                  'work_elapsed_seconds': 30,
                  'rest_elapsed_seconds': 0,
                  'started_at': now.subtract(const Duration(minutes: 1)).toIso8601String(),
                  'planned_ends_at': now.add(const Duration(minutes: 24)).toIso8601String(),
                },
              },
            ));
          } else if (options.path == '/runs/run_old_a/end') {
            final body = Map<String, dynamic>.from(options.data as Map);
            endedDeviceId = body['device_id'] as String?;
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'run_id': 'run_old_a',
                  'session_id': 'session_a',
                  'device_id': 'old-device-id',
                  'run_revision': 3,
                  'run_state': 'ended',
                },
              },
            ));
          } else {
            handler.reject(DioException(
              requestOptions: options,
              type: DioExceptionType.badResponse,
              response: Response(requestOptions: options, statusCode: 404),
            ));
          }
        }));

      final provider = FocusProvider(
        api: ApiClient(dio: dio),
        repository: InMemoryRunRepository(),
      );
      addTearDown(provider.dispose);

      await provider.startSession(FocusSessionInfo(
        sessionId: 'session_b',
        scheduleRevision: 1,
        taskTitle: 'Công việc B',
        stepTitle: 'Bước B',
        scheduledStart: DateTime.now(),
        scheduledEnd: DateTime.now().add(const Duration(minutes: 25)),
        workSeconds: 1500,
        restSeconds: 0,
        microTaskText: 'Mở tài liệu',
        segments: const [],
      ));

      await provider.startRun();
      expect(provider.isActiveRun, isFalse);
      expect(provider.runErrorCode, 'ACTIVE_RUN_EXISTS');
      expect(provider.hasBlockingActiveRun, isTrue);

      final ended = await provider.endBlockingActiveRun();
      expect(ended, isTrue);
      expect(endedDeviceId, 'old-device-id');
      expect(provider.hasBlockingActiveRun, isFalse);
      expect(provider.runError, isNull);
    });

    testWidgets(
        'FocusScreen maps START_REQUIRES_REPLAN and ACTIVE_RUN_EXISTS titles instead of Lưu ý đồng bộ',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      var failWith = 'START_REQUIRES_REPLAN';
      final now = DateTime.now().toUtc();
      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
          if (options.path.contains('/start')) {
            handler.reject(DioException(
              requestOptions: options,
              response: Response(
                requestOptions: options,
                statusCode: 409,
                data: {
                  'error': {
                    'code': failWith,
                    'message': failWith == 'START_REQUIRES_REPLAN'
                        ? 'Vi phạm khoảng nghỉ 15 phút với phiên kế tiếp.'
                        : 'Đang có phiên khác đang chạy.',
                  }
                },
              ),
            ));
          } else if (options.path == '/runs/active') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'run_id': 'run_other',
                  'session_id': 'session_other',
                  'device_id': 'old-device',
                  'run_revision': 1,
                  'run_state': 'running',
                  'started_at': now.toIso8601String(),
                  'planned_ends_at': now.add(const Duration(minutes: 25)).toIso8601String(),
                },
              },
            ));
          } else {
            handler.reject(DioException(
              requestOptions: options,
              type: DioExceptionType.badResponse,
              response: Response(requestOptions: options, statusCode: 404),
            ));
          }
        }));

      final task = TaskProvider();
      final provider = FocusProvider(
        api: ApiClient(dio: dio),
        repository: InMemoryRunRepository(),
      );
      addTearDown(task.dispose);
      addTearDown(provider.dispose);

      await tester.runAsync(
        () => provider.startSession(
          FocusSessionInfo(
            sessionId: 'session_screen_err',
            scheduleRevision: 1,
            taskTitle: 'Ôn thi',
            stepTitle: 'Làm bài tập',
            scheduledStart: DateTime.now(),
            scheduledEnd: DateTime.now().add(const Duration(minutes: 25)),
            workSeconds: 1500,
            restSeconds: 0,
            microTaskText: 'Mở vở',
            segments: const [],
          ),
          skipReminder: true,
        ),
      );

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<TaskProvider>.value(value: task),
            ChangeNotifierProvider<FocusProvider>.value(value: provider),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: const FocusScreen(),
          ),
        ),
      );

      await tester.runAsync(() => provider.startRun());
      await tester.pump();
      expect(find.text('Chưa thể bắt đầu ngay'), findsOneWidget);
      expect(find.text('Lưu ý đồng bộ'), findsNothing);
      expect(find.text('Mở đề xuất xếp lại lịch'), findsOneWidget);

      failWith = 'ACTIVE_RUN_EXISTS';
      await tester.runAsync(() => provider.startRun());
      await tester.pump();
      expect(find.text('Đang có phiên khác hoạt động'), findsOneWidget);
      expect(find.text('Lưu ý đồng bộ'), findsNothing);
      expect(find.text('Mở phiên đang chạy'), findsOneWidget);
      expect(find.text('Kết thúc phiên cũ'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });

  group('Issue #36 & #38 regression tests', () {
    test(
        'FC-07: flushThoughtsBeforeSignOut flushes all >20 pending thoughts across batches',
        () async {
      final repo = InMemoryOutboxRepository();
      final base = DateTime.now().toUtc();
      for (var i = 0; i < 25; i++) {
        await repo.enqueueOutboxRecord(
          OutboxRecord(
            clientEventId: 'thought_fc07_$i',
            eventType: OutboxEventType.thoughtCapture,
            endpoint: '/thoughts',
            httpMethod: 'POST',
            payload: {
              'client_thought_id': 'thought_fc07_$i',
              'input_type': 'text',
              'text_content': 'Note $i',
              'attempt_count': 1,
              'capture_state': 'captured_only',
            },
            occurredAt: base.add(Duration(seconds: i)),
            holdUntil: base.add(const Duration(seconds: 10)),
          ),
        );
      }

      var posted = 0;
      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
          if (options.path == '/thoughts') {
            posted++;
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'thought_id': 'srv_thought_$posted',
                  'thought_revision': 1,
                },
              },
            ));
          } else {
            handler.reject(DioException(
              requestOptions: options,
              type: DioExceptionType.badResponse,
              response: Response(requestOptions: options, statusCode: 404),
            ));
          }
        }));

      final worker = OutboxReplayWorker(
        repository: repo,
        apiClient: ApiClient(dio: dio),
      );
      addTearDown(worker.stopListening);

      expect(await repo.getPendingThoughtCaptureCount(), 25);
      final remaining = await worker.flushThoughtsBeforeSignOut(
        timeout: const Duration(seconds: 5),
      );
      expect(remaining, 0);
      expect(posted, 25);
      expect(await repo.getPendingThoughtCaptureCount(), 0);
    });

    test(
        'FC-01: syncRunEnd resolves 409 DEVICE_CONFLICT via optional /runs/active + /runs/{id} when already ended',
        () async {
      SharedPreferences.setMockInitialValues({});
      final fakeClock = FakeClock(DateTime.utc(2026, 12, 9, 10, 0, 0));
      final nowUtc = fakeClock.now().toUtc();
      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
          if (options.path == '/capabilities') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {'data': {}},
            ));
          } else if (options.path == '/sessions/sess_fc01/start') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'run_id': 'run_fc01',
                  'session_id': 'sess_fc01',
                  'device_id': 'dev_1',
                  'run_revision': 1,
                  'run_state': 'running',
                  'started_at': nowUtc.toIso8601String(),
                  'planned_ends_at':
                      nowUtc.add(const Duration(minutes: 25)).toIso8601String(),
                },
              },
            ));
          } else if (options.path == '/runs/run_fc01/end') {
            handler.reject(DioException(
              requestOptions: options,
              response: Response(
                requestOptions: options,
                statusCode: 409,
                data: {
                  'error': {
                    'code': 'DEVICE_CONFLICT',
                    'message': 'Phiên đã kết thúc trên thiết bị khác.',
                  },
                },
              ),
            ));
          } else if (options.path == '/runs/active') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {'data': null},
            ));
          } else if (options.path == '/runs/run_fc01' ||
              options.path == '/runs/run_fc01/check-in') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'run_id': 'run_fc01',
                  'session_id': 'sess_fc01',
                  'device_id': 'dev_1',
                  'run_revision': 2,
                  'run_state': 'ended',
                  'check_in': {
                    'checkin_id': 'ci_fc01',
                    'response_state': 'open',
                    'response_revision': 1,
                  },
                },
              },
            ));
          } else {
            handler.reject(DioException(
              requestOptions: options,
              type: DioExceptionType.badResponse,
              response: Response(requestOptions: options, statusCode: 404),
            ));
          }
        }));

      final provider = FocusProvider(
        api: ApiClient(dio: dio),
        repository: InMemoryRunRepository(),
        clock: fakeClock,
        voicePlayback: _noopVoicePlayback(),
      );
      addTearDown(provider.dispose);

      await provider.startSession(
        FocusSessionInfo(
          sessionId: 'sess_fc01',
          scheduleRevision: 1,
          taskTitle: 'Task FC01',
          stepTitle: 'Step FC01',
          scheduledStart: nowUtc,
          scheduledEnd: nowUtc.add(const Duration(minutes: 25)),
          workSeconds: 1500,
          restSeconds: 0,
          microTaskText: 'Mở tài liệu',
          segments: const [
            SessionSegmentModel(
              kind: 'work',
              durationSeconds: 1500,
              orderIndex: 0,
            ),
          ],
        ),
        skipReminder: true,
      );
      await provider.startRun();
      expect(provider.isActiveRun, isTrue);

      await provider.endEarly();
      expect(provider.needsEndSync, isFalse);
      expect(provider.isOffline, isFalse);
      expect(provider.runError, isNull);
      expect(provider.hasOpenCheckIn, isTrue);
    });

    test(
        'FC-02: _adoptActiveRunData preserves segment_index and avoids double-counting work_elapsed_seconds',
        () async {
      SharedPreferences.setMockInitialValues({});
      final fakeClock = FakeClock(DateTime.utc(2026, 12, 9, 11, 0, 0));
      final nowUtc = fakeClock.now().toUtc();
      int? submittedWorkSeconds;
      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
          if (options.path == '/capabilities') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {'data': {}},
            ));
          } else if (options.path == '/runs/active') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'run_id': 'run_fc02',
                  'session_id': 'sess_fc02',
                  'device_id': 'dev_fc02',
                  'run_revision': 1,
                  'run_state': 'running',
                  'segment_index': 1,
                  'work_elapsed_seconds': 800,
                  'started_at': nowUtc
                      .subtract(const Duration(seconds: 800))
                      .toIso8601String(),
                  'planned_ends_at':
                      nowUtc.add(const Duration(seconds: 400)).toIso8601String(),
                  'segments': const [
                    {'kind': 'work', 'duration_seconds': 600, 'order_index': 0},
                    {'kind': 'work', 'duration_seconds': 600, 'order_index': 1},
                  ],
                },
              },
            ));
          } else if (options.path == '/runs/run_fc02/end') {
            final body = options.data as Map<String, dynamic>;
            submittedWorkSeconds =
                (body['work_elapsed_seconds'] as num?)?.toInt();
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'run_id': 'run_fc02',
                  'session_id': 'sess_fc02',
                  'device_id': 'dev_fc02',
                  'run_revision': 2,
                  'run_state': 'ended',
                },
              },
            ));
          } else {
            handler.reject(DioException(
              requestOptions: options,
              type: DioExceptionType.badResponse,
              response: Response(requestOptions: options, statusCode: 404),
            ));
          }
        }));

      final provider = FocusProvider(
        api: ApiClient(dio: dio),
        repository: InMemoryRunRepository(),
        clock: fakeClock,
        voicePlayback: _noopVoicePlayback(),
      );
      addTearDown(provider.dispose);

      await provider.restore(recoverRemoteActiveRun: true);
      expect(provider.segmentIndex, 1);
      expect(provider.actualWorkSeconds, 800);

      await provider.endEarly();
      expect(provider.actualWorkSeconds, 800);
      expect(submittedWorkSeconds, 800);
    });

    test(
        'FC-08: restore on expired ended run skips duplicate /end outbox and flushes _pendingResponse skip',
        () async {
      SharedPreferences.setMockInitialValues({});
      final fakeClock = FakeClock(DateTime.utc(2026, 12, 9, 12, 0, 0));
      final nowUtc = fakeClock.now().toUtc();
      final runRepo = InMemoryRunRepository();
      final outboxRepo = InMemoryOutboxRepository();
      final session = FocusSessionInfo(
        sessionId: 'sess_fc08',
        scheduleRevision: 1,
        taskTitle: 'Task FC08',
        stepTitle: 'Step FC08',
        scheduledStart: nowUtc.subtract(const Duration(minutes: 40)),
        scheduledEnd: nowUtc.subtract(const Duration(minutes: 15)),
        workSeconds: 1500,
        restSeconds: 0,
        microTaskText: 'Mở app',
        segments: const [
          SessionSegmentModel(
            kind: 'work',
            durationSeconds: 1500,
            orderIndex: 0,
          ),
        ],
      );
      await runRepo.saveActiveRun({
        'session': session.toJson(),
        'server_run': {
          'run_id': 'run_fc08',
          'session_id': 'sess_fc08',
          'device_id': 'dev_fc08',
          'run_revision': 2,
          'run_state': 'ended',
          'check_in': {
            'checkin_id': 'ci_fc08',
            'response_state': 'open',
            'response_revision': 1,
          },
        },
        'pending_response': {
          'expected_response_revision': 1,
          'responded_at':
              nowUtc.subtract(const Duration(minutes: 10)).toIso8601String(),
          'session_outcome': 'skipped',
          'skip_scope': 'this_session',
        },
        'run_ends_at':
            nowUtc.subtract(const Duration(minutes: 10)).toIso8601String(),
        'segments': session.effectiveSegments.map((s) => s.toJson()).toList(),
        'segment_index': 1,
        'actual_work_seconds': 1500,
        'stage': FocusStage.ended.name,
      });

      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
          handler.reject(DioException(
            requestOptions: options,
            type: DioExceptionType.connectionError,
          ));
        }));

      final provider = FocusProvider(
        api: ApiClient(dio: dio),
        repository: runRepo,
        outboxRepository: outboxRepo,
        clock: fakeClock,
      );
      addTearDown(provider.dispose);

      await provider.restore();
      final pending = await outboxRepo.fetchPendingBatch(asOf: nowUtc);
      expect(
        pending.where((r) => r.eventType == OutboxEventType.runEventBatch),
        isEmpty,
      );
      final checkins = pending
          .where((r) => r.eventType == OutboxEventType.checkinResponse)
          .toList();
      expect(checkins.length, 1);
      expect(checkins.first.endpoint, '/check-ins/ci_fc08/response');
      expect(await runRepo.loadActiveRun(), isNull);
    });
  });

  group('Issue #55 & #57 regression tests', () {
    test(
        'FC-02: FocusSessionInfo.fromSessionSnapshot hydrates task_id, task_title and is_last_session_of_step',
        () {
      final info = FocusSessionInfo.fromSessionSnapshot({
        'session_id': 'sess_snap_fc02',
        'task_id': 'task_snap_fc02',
        'task_title': 'Viết luận văn',
        'title': 'Chương 1',
        'scheduled_start': '2026-12-09T10:00:00Z',
        'scheduled_end': '2026-12-09T10:25:00Z',
        'work_seconds': 1500,
        'rest_seconds': 0,
        'is_last_session_of_step': true,
      });
      expect(info.taskId, 'task_snap_fc02');
      expect(info.taskTitle, 'Viết luận văn');
      expect(info.isLastSessionOfStep, isTrue);
    });

    test(
        'FC-03: slow restore does not overwrite newly started session and endBlockingActiveRun preserves local device_id',
        () async {
      SharedPreferences.setMockInitialValues({'focus_device_id': 'my-device-1'});
      final fakeClock = FakeClock(DateTime.utc(2026, 12, 9, 13, 0, 0));
      final nowUtc = fakeClock.now().toUtc();
      final activeRunGate = Completer<void>();
      var blockingEndCalls = 0;

      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(onRequest: (options, handler) async {
          if (options.path == '/capabilities') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {'data': {}},
            ));
          } else if (options.path == '/runs/active') {
            if (!activeRunGate.isCompleted) {
              await activeRunGate.future;
            }
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'run_id': 'run_old_remote',
                  'session_id': 'sess_old_remote',
                  'device_id': 'other-device-9',
                  'run_revision': 2,
                  'run_state': 'running',
                  'started_at': nowUtc.toIso8601String(),
                  'planned_ends_at':
                      nowUtc.add(const Duration(minutes: 25)).toIso8601String(),
                },
              },
            ));
          } else if (options.path == '/sessions/sess_user_new/start') {
            handler.reject(DioException(
              requestOptions: options,
              response: Response(
                requestOptions: options,
                statusCode: 409,
                data: {
                  'error': {
                    'code': 'ACTIVE_RUN_EXISTS',
                    'message': 'Đang có phiên khác đang chạy.',
                  },
                },
              ),
            ));
          } else if (options.path == '/runs/run_old_remote/end') {
            blockingEndCalls++;
            if (blockingEndCalls == 1) {
              handler.reject(DioException(
                requestOptions: options,
                response: Response(
                  requestOptions: options,
                  statusCode: 409,
                  data: {
                    'error': {
                      'code': 'REVISION_CONFLICT',
                      'message': 'Phiên đã thay đổi revision.',
                    },
                  },
                ),
              ));
            } else {
              handler.resolve(Response(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'run_id': 'run_old_remote',
                    'run_state': 'ended',
                    'run_revision': 3,
                  },
                },
              ));
            }
          } else {
            handler.reject(DioException(
              requestOptions: options,
              type: DioExceptionType.badResponse,
              response: Response(requestOptions: options, statusCode: 404),
            ));
          }
        }));

      final provider = FocusProvider(
        api: ApiClient(dio: dio),
        repository: InMemoryRunRepository(),
        clock: fakeClock,
        voicePlayback: _noopVoicePlayback(),
      );
      addTearDown(provider.dispose);

      final restoreFuture = provider.restore(recoverRemoteActiveRun: true);
      await provider.startSession(
        FocusSessionInfo(
          sessionId: 'sess_user_new',
          scheduleRevision: 1,
          taskTitle: 'User Task',
          stepTitle: 'User Step',
          scheduledStart: nowUtc,
          scheduledEnd: nowUtc.add(const Duration(minutes: 25)),
          workSeconds: 1500,
          restSeconds: 0,
          microTaskText: 'Mở app',
          segments: const [],
        ),
        skipReminder: true,
      );
      activeRunGate.complete();
      await restoreFuture;
      expect(provider.session?.sessionId, 'sess_user_new');

      await provider.startRun();
      expect(provider.hasBlockingActiveRun, isTrue);

      final ended = await provider.endBlockingActiveRun();
      expect(ended, isTrue);
      expect(blockingEndCalls, 2);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('focus_device_id'), 'my-device-1');
    });

    test(
        'FC-07: flushThoughtsBeforeSignOut renews token on 401 and finishes batch',
        () async {
      var renewCalled = 0;
      ApiSession.current = ApiSession(
        'owner_401',
        token: 'expired_token',
      )..renew = () async {
          renewCalled++;
          ApiSession.current = ApiSession(
            'owner_401',
            token: 'fresh_token',
          );
          return true;
        };
      final repo = InMemoryOutboxRepository();
      final now = DateTime.now().toUtc();
      await repo.enqueueOutboxRecord(
        OutboxRecord(
          clientEventId: 'th_401_1',
          eventType: OutboxEventType.thoughtCapture,
          endpoint: '/thoughts',
          httpMethod: 'POST',
          payload: {
            'client_thought_id': 'th_401_1',
            'input_type': 'text',
            'text_content': 'Ghi chú trước khi đăng xuất',
            'attempt_count': 1,
            'capture_state': 'captured_only',
          },
          occurredAt: now,
          holdUntil: now.add(const Duration(seconds: 5)),
        ),
      );

      var attempt = 0;
      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
          attempt++;
          if (attempt == 1) {
            handler.reject(DioException(
              requestOptions: options,
              response: Response(requestOptions: options, statusCode: 401),
            ));
          } else {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {'thought_id': 'srv_401_1', 'thought_revision': 1},
              },
            ));
          }
        }));

      final worker = OutboxReplayWorker(
        repository: repo,
        apiClient: ApiClient(dio: dio),
      );
      addTearDown(worker.stopListening);

      final remaining = await worker.flushThoughtsBeforeSignOut(
        timeout: const Duration(seconds: 5),
      );
      expect(renewCalled, 1);
      expect(remaining, 0);
      expect(await repo.getPendingThoughtCaptureCount(), 0);
    });

    test(
        'FC-09: LockScreenService pinning defaults to false and recoverOnAppStart stops pinning when awaitingCheckIn',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      const channel = MethodChannel('proplan/device_state');
      var stopLockTaskCalls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'stopFocusLockTask') {
          stopLockTaskCalls++;
          return true;
        }
        return null;
      });
      try {
        final nowUtc = DateTime.now().toUtc();
        SharedPreferences.setMockInitialValues({
          'focus_active_run':
              '{"run_id":"run_wait_ci","ends_at":"${nowUtc.subtract(const Duration(seconds: 10)).toIso8601String()}","step_title":"Test","phases":[]}',
        });
        expect(await LockScreenService.instance.isPinningEnabled(), isFalse);
        final recovery =
            await FocusNativeController.instance.recoverOnAppStart();
        expect(recovery.state, FocusRecoveryState.awaitingCheckIn);
        expect(stopLockTaskCalls, 1);
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        debugDefaultTargetPlatformOverride = null;
      }
    });

    test(
        'FC-06a: restAfterCheckIn releases focus mode even after continuation handoff sets stage to reminder',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      const channel = MethodChannel('proplan/device_state');
      const notifChannel =
          MethodChannel('dexterous.com/flutter/local_notifications');
      var stopLockTaskCalls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'stopFocusLockTask') {
          stopLockTaskCalls++;
          return true;
        }
        return null;
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(notifChannel, (call) async => null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMessageHandler(
        'dev.fluttercommunity.plus/android_alarm_manager',
        (_) async => const JSONMethodCodec().encodeSuccessEnvelope(true),
      );
      FocusProvider? provider;
      try {
        final nowUtc = DateTime.now().toUtc();
        final endedAt = nowUtc.subtract(const Duration(minutes: 1));
        final session = FocusSessionInfo(
          sessionId: 'sess_fc06_back',
          scheduleRevision: 1,
          taskTitle: 'Task FC06',
          stepTitle: 'Step FC06',
          scheduledStart: endedAt.subtract(const Duration(minutes: 25)),
          scheduledEnd: endedAt,
          workSeconds: 1500,
          restSeconds: 0,
          microTaskText: 'Mở vở',
          segments: const [],
        );
        final activeRunJson =
            '{"run_id":"run_fc06_prev","ends_at":"${endedAt.toIso8601String()}","step_title":"Step FC06","phases":[]}';
        SharedPreferences.setMockInitialValues({
          'focus_active_run': activeRunJson,
        });
        final runRepo = InMemoryRunRepository();
        await runRepo.saveActiveRun({
          'session': session.toJson(),
          'server_run': {
            'run_id': 'run_fc06_prev',
            'session_id': 'sess_fc06_back',
            'device_id': 'dev_fc06',
            'run_revision': 2,
            'run_state': 'ended',
          },
          'run_ends_at': endedAt.toIso8601String(),
          'segments': session.effectiveSegments.map((s) => s.toJson()).toList(),
          'segment_index': 1,
          'actual_work_seconds': 1500,
          'stage': FocusStage.ended.name,
        });
        provider = FocusProvider(
          api: ApiClient(bindSession: false),
          repository: runRepo,
          voicePlayback: _noopVoicePlayback(),
        );
        await provider.restore();
        expect(provider.stage, FocusStage.ended);

        await provider.restAfterCheckIn();
        expect(stopLockTaskCalls, greaterThanOrEqualTo(1));
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('focus_active_run'), isNull);

        // Failed continuation handoff also releases previous run lock/DND.
        await prefs.setString('focus_active_run', activeRunJson);
        final callsBeforeHandoff = stopLockTaskCalls;
        await provider.startSession(
          FocusSessionInfo(
            sessionId: 'sess_fc06_next',
            scheduleRevision: 1,
            taskTitle: 'Task Next',
            stepTitle: 'Step Next',
            scheduledStart: DateTime.now(),
            scheduledEnd: DateTime.now().add(const Duration(minutes: 25)),
            workSeconds: 1500,
            restSeconds: 0,
            microTaskText: 'Mở vở',
            segments: const [],
          ),
          continueImmediately: true,
        );
        expect(provider.stage, FocusStage.reminder);
        await provider.restAfterCheckIn();
        expect(stopLockTaskCalls, greaterThan(callsBeforeHandoff));
        expect(prefs.getString('focus_active_run'), isNull);
        expect(provider.stage, FocusStage.ended);
      } finally {
        provider?.dispose();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMessageHandler(
          'dev.fluttercommunity.plus/android_alarm_manager',
          null,
        );
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(notifChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets(
        'FC-06b: popping NextFocusActionScreen invokes restAfterCheckIn when Back pressed',
        (tester) async {
      final spyProvider = _SpyRestFocusProvider();
      final session = FocusSessionInfo(
        sessionId: 'sess_fc06_widget',
        scheduleRevision: 1,
        taskTitle: 'Task FC06 Widget',
        stepTitle: 'Step FC06 Widget',
        scheduledStart: DateTime.now().subtract(const Duration(minutes: 25)),
        scheduledEnd: DateTime.now(),
        workSeconds: 1500,
        restSeconds: 0,
        microTaskText: 'Mở vở',
        segments: const [],
      );
      try {
        await tester.pumpWidget(
          ChangeNotifierProvider<FocusProvider>.value(
            value: spyProvider,
            child: MaterialApp(
              theme: MelbelTheme.themeFor(isDark: false),
              home: Builder(
                builder: (context) => Scaffold(
                  body: ElevatedButton(
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) =>
                              NextFocusActionScreen(session: session),
                        ),
                      );
                    },
                    child: const Text('Push Next'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Push Next'));
        await tester.pumpAndSettle();
        expect(find.byType(NextFocusActionScreen), findsOneWidget);

        Navigator.of(
          tester.element(find.byType(NextFocusActionScreen)),
        ).pop();
        await tester.pumpAndSettle();
        expect(find.byType(NextFocusActionScreen), findsNothing);
        expect(spyProvider.restAfterCheckInCalls, 1);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        spyProvider.dispose();
      }
    });
  });
}

class _SpyRestFocusProvider extends FocusProvider {
  _SpyRestFocusProvider()
      : super(
          api: ApiClient(bindSession: false),
          repository: InMemoryRunRepository(),
          voicePlayback: _noopVoicePlayback(),
        );

  int restAfterCheckInCalls = 0;

  @override
  bool get isActiveRun => false;

  @override
  Future<void> restAfterCheckIn() async {
    restAfterCheckInCalls++;
  }
}
