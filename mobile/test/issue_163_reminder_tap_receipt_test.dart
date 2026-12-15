import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/api_session.dart';
import 'package:proplan_va/main.dart';
import 'package:proplan_va/models/outbox_record.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/theme_provider.dart';
import 'package:proplan_va/repositories/local_outbox_repository.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/services/alarm_service.dart';
import 'package:proplan_va/services/outbox_replay_worker.dart';
import 'package:proplan_va/services/pre_session_reminder_sync.dart';
import 'package:proplan_va/services/reminder_api.dart';
import 'package:proplan_va/services/schedule_service.dart';
import 'package:proplan_va/services/timer_service.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestClock implements Clock {
  _TestClock(this.nowTime);

  DateTime nowTime;

  @override
  DateTime now() => nowTime;
}

class _NoopVoiceAudioSink implements VoiceAudioSink {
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

VoicePlaybackService _quietVoice(ApiClient api) => VoicePlaybackService(
      api: api,
      audioSink: _NoopVoiceAudioSink(),
      deviceSpeaker: _NoopDeviceSpeaker(),
      cache: MemoryTtsAudioCache(),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const dndChannel = MethodChannel('flutter_dnd');

  setUp(() {
    SharedPreferences.setMockInitialValues({'focus_device_id': 'dev-163'});
    FlutterSecureStorage.setMockInitialValues({});
    ApiSession.current = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(dndChannel, (_) async => false);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(dndChannel, null);
    ApiSession.current = null;
  });

  test(
      '15m/10m/5m reminders build distinct metadata payloads and parse legacy payloads',
      () {
    final start = DateTime.utc(2026, 12, 13, 10, 0);
    final session = ReminderSession(
      sessionId: 'sess-163-offsets',
      scheduledStart: start,
      stepTitle: 'Ôn tập chương 3',
      plannedMinutes: 25,
    );

    final payloads = [
      for (final item in const [
        (id: 'rem-15', offset: 900, rev: 4),
        (id: 'rem-10', offset: 600, rev: 4),
        (id: 'rem-5', offset: 300, rev: 4),
      ])
        AlarmService.preSessionPayload(
          PreSessionReminder(
            notificationId: AlarmService.preSessionIdBase,
            session: session,
            offsetSeconds: item.offset,
            fireAt: start.subtract(Duration(seconds: item.offset)),
            reminderId: item.id,
            scheduleRevision: item.rev,
          ),
        ),
    ];

    expect(payloads.toSet(), hasLength(3));

    final parsed15 = AlarmService.parsePreSessionPayload(payloads[0]);
    expect(parsed15, isNotNull);
    expect(parsed15!.sessionId, 'sess-163-offsets');
    expect(parsed15.reminderId, 'rem-15');
    expect(parsed15.scheduleRevision, 4);
    expect(parsed15.offsetSeconds, 900);

    final parsed5 = AlarmService.parsePreSessionPayload(payloads[2]);
    expect(parsed5!.reminderId, 'rem-5');
    expect(parsed5.offsetSeconds, 300);

    final legacy =
        AlarmService.parsePreSessionPayload('pre_session:legacy-sess-9');
    expect(legacy, isNotNull);
    expect(legacy!.sessionId, 'legacy-sess-9');
    expect(legacy.reminderId, isNull);
    expect(legacy.scheduleRevision, isNull);

    expect(AlarmService.parsePreSessionPayload('pre_session:   '), isNull);
    expect(AlarmService.parsePreSessionPayload('focus_end:run-1'), isNull);
  });

  test(
      'sync sends 0 receipts and skips acknowledged/dismissed; tap posts acknowledged + start_session',
      () async {
    final now = DateTime.now().toUtc();
    final sessionStart = now.add(const Duration(minutes: 25));
    final requests = <RequestOptions>[];
    var scheduledPlan = <PreSessionReminder>[];

    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'))
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            requests.add(options);
            if (options.path == '/reminders') {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 200,
                  data: {
                    'data': {
                      'items': [
                        {
                          'reminder_id': 'rem-ack-skip',
                          'session_id': 'sess-163-sync',
                          'schedule_revision': 5,
                          'fire_at': now
                              .add(const Duration(minutes: 5))
                              .toIso8601String(),
                          'dedupe_key': 'k-ack',
                          'delivery_state': 'acknowledged',
                        },
                        {
                          'reminder_id': 'rem-dis-skip',
                          'session_id': 'sess-163-sync',
                          'schedule_revision': 5,
                          'fire_at': now
                              .add(const Duration(minutes: 10))
                              .toIso8601String(),
                          'dedupe_key': 'k-dis',
                          'delivery_state': 'dismissed',
                        },
                        {
                          'reminder_id': 'rem-active-1',
                          'session_id': 'sess-163-sync',
                          'schedule_revision': 5,
                          'fire_at': now
                              .add(const Duration(minutes: 15))
                              .toIso8601String(),
                          'dedupe_key': 'k-active',
                          'delivery_state': 'scheduled',
                        },
                      ],
                    },
                  },
                ),
              );
              return;
            }
            if (options.path == '/reminders/rem-active-1/receipt') {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 200,
                  data: {
                    'data': {
                      'reminder_id': 'rem-active-1',
                      'delivery_state': 'acknowledged',
                      'user_action': 'start_session',
                    },
                  },
                ),
              );
              return;
            }
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: const {'data': <String, dynamic>{}},
              ),
            );
          },
        ),
      );
    final api = ApiClient(dio: dio, bindSession: false);
    final sync = PreSessionReminderSync(
      isAndroid: () => true,
      scheduleExplicit: (plan) async {
        scheduledPlan = plan;
        return plan.length;
      },
      schedule: ({required sessions, offsetsSeconds, now}) async => 0,
    );

    final scheduledCount = await sync.sync(
      api: api,
      sessions: [
        {
          'session_id': 'sess-163-sync',
          'scheduled_start': sessionStart.toIso8601String(),
          'scheduled_end':
              sessionStart.add(const Duration(minutes: 25)).toIso8601String(),
          'step_title': 'Làm đề chương 3',
          'planned_minutes': 25,
          'status': 'scheduled',
        },
      ],
      scheduleRevision: 5,
    );

    expect(scheduledCount, 1);
    expect(scheduledPlan, hasLength(1));
    expect(scheduledPlan.single.reminderId, 'rem-active-1');
    expect(scheduledPlan.single.scheduleRevision, 5);
    expect(
      requests.where((r) => r.path.contains('/receipt')),
      isEmpty,
    );

    final tapClock = _TestClock(now.add(const Duration(seconds: 30)));
    final focus = FocusProvider(
      ownerId: 'u_163_sync',
      clock: tapClock,
      api: api,
      repository: InMemoryRunRepository(),
      voicePlayback: _quietVoice(api),
    );
    addTearDown(focus.dispose);

    final encodedPayload = AlarmService.preSessionPayload(scheduledPlan.single);
    final parsedTap = AlarmService.parsePreSessionPayload(encodedPayload)!;
    final ok = await focus.acknowledgeReminderTap(parsedTap);

    expect(ok, isTrue);
    final receiptRequests =
        requests.where((r) => r.path == '/reminders/rem-active-1/receipt').toList();
    expect(receiptRequests, hasLength(1));
    final req = receiptRequests.single;
    final body = req.data as Map<String, dynamic>;
    expect(body['device_id'], 'dev-163');
    expect(body['schedule_revision'], 5);
    expect(body['delivery_state'], 'acknowledged');
    expect(body['user_action'], 'start_session');
    expect(body['occurred_at'], tapClock.now().toUtc().toIso8601String());
    expect(
      req.headers['Idempotency-Key'],
      ReminderApi.receiptIdempotencyKey(
        reminderId: 'rem-active-1',
        deviceId: 'dev-163',
        scheduleRevision: 5,
        deliveryState: 'acknowledged',
        userAction: 'start_session',
      ),
    );
  });

  testWidgets(
      'cold-start launchPayload acknowledges tap once, dedupes tap stream, and opens Focus destination',
      (tester) async {
    final now = DateTime.now().toUtc();
    final requests = <RequestOptions>[];
    final tapStreamController = StreamController<String>.broadcast();
    addTearDown(tapStreamController.close);

    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'))
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            requests.add(options);
            if (options.path == '/schedule') {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 200,
                  data: {
                    'data': {
                      'items': [
                        {
                          'session_id': 'sess-163-cold',
                          'task_id': 'task-163-cold',
                          'task_title': 'Ôn thi cuối kỳ',
                          'step_title': 'Giải bài mẫu',
                          'scheduled_start': now
                              .add(const Duration(minutes: 10))
                              .toIso8601String(),
                          'scheduled_end': now
                              .add(const Duration(minutes: 35))
                              .toIso8601String(),
                          'planned_minutes': 25,
                          'schedule_revision': 7,
                          'status': 'scheduled',
                          'segments': const <Map<String, dynamic>>[],
                        },
                      ],
                      'next_cursor': null,
                    },
                  },
                ),
              );
              return;
            }
            if (options.path == '/reminders/rem-cold-1/receipt') {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 200,
                  data: {
                    'data': {
                      'reminder_id': 'rem-cold-1',
                      'delivery_state': 'acknowledged',
                    },
                  },
                ),
              );
              return;
            }
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: const {'data': <String, dynamic>{}},
              ),
            );
          },
        ),
      );

    final api = ApiClient(dio: dio, bindSession: false);
    final focus = FocusProvider(
      ownerId: 'u_163_cold',
      clock: _TestClock(now),
      api: api,
      repository: InMemoryRunRepository(),
      voicePlayback: _quietVoice(api),
    );
    addTearDown(focus.dispose);
    final theme = ThemeProvider();

    final launchPayload = AlarmService.preSessionPayload(
      PreSessionReminder(
        notificationId: AlarmService.preSessionIdBase,
        session: ReminderSession(
          sessionId: 'sess-163-cold',
          scheduledStart: now.add(const Duration(minutes: 10)),
          stepTitle: 'Giải bài mẫu',
          plannedMinutes: 25,
        ),
        offsetSeconds: 600,
        fireAt: now,
        reminderId: 'rem-cold-1',
        scheduleRevision: 7,
      ),
    );

    var focusPushBuilds = 0;
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ThemeProvider>.value(value: theme),
          ChangeNotifierProvider<FocusProvider>.value(value: focus),
        ],
        child: ProPlanApp(
          signedIn: true,
          enableNotificationHandling: true,
          scheduleService: ScheduleService(api),
          notificationTapStream: tapStreamController.stream,
          launchPayloadLoader: () async => launchPayload,
          homeBuilder: (_) => const Scaffold(body: Text('Home Screen 163')),
          focusScreenBuilder: (_) {
            focusPushBuilds++;
            return const Scaffold(body: Text('Focus Destination 163'));
          },
        ),
      ),
    );
    await tester.pump();
    await tester.pumpAndSettle();

    expect(
      requests.where((r) => r.path == '/reminders/rem-cold-1/receipt'),
      hasLength(1),
    );
    expect(focus.session?.sessionId, 'sess-163-cold');
    expect(find.text('Focus Destination 163'), findsOneWidget);
    expect(focusPushBuilds, 1);

    // Duplicate emission of the same launch payload on notificationTapStream must be ignored.
    tapStreamController.add(launchPayload);
    await tester.pump();
    await tester.pumpAndSettle();

    expect(focusPushBuilds, 1);
    expect(
      requests.where((r) => r.path == '/reminders/rem-cold-1/receipt'),
      hasLength(1),
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    theme.dispose();
  });

  test('duplicate tap dedupe sends only one POST /reminders/{id}/receipt',
      () async {
    final now = DateTime.utc(2026, 12, 13, 12, 0);
    var receiptPosts = 0;

    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'))
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            if (options.path == '/reminders/rem-dup-1/receipt') {
              receiptPosts++;
            }
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'reminder_id': 'rem-dup-1',
                    'delivery_state': 'acknowledged',
                  },
                },
              ),
            );
          },
        ),
      );
    final api = ApiClient(dio: dio, bindSession: false);
    final focus = FocusProvider(
      ownerId: 'u_163_dup',
      clock: _TestClock(now),
      api: api,
      repository: InMemoryRunRepository(),
      voicePlayback: _quietVoice(api),
    );
    addTearDown(focus.dispose);

    const tap = PreSessionNotificationPayload(
      sessionId: 'sess-dup',
      reminderId: 'rem-dup-1',
      scheduleRevision: 3,
      offsetSeconds: 300,
    );

    final first = await focus.acknowledgeReminderTap(tap);
    final second = await focus.acknowledgeReminderTap(tap);
    expect(first, isTrue);
    expect(second, isTrue);
    expect(receiptPosts, 1);
  });

  testWidgets(
      'offline tap enqueues OutboxRecord without blocking navigation and replays with identical Idempotency-Key',
      (tester) async {
    final now = DateTime.now().toUtc();
    var offline = true;
    final receiptHeaders = <String>[];
    final tapStreamController = StreamController<String>.broadcast();
    addTearDown(tapStreamController.close);

    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'))
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            if (options.path == '/schedule') {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 200,
                  data: {
                    'data': {
                      'items': [
                        {
                          'session_id': 'sess-163-offline',
                          'task_id': 'task-163-off',
                          'task_title': 'Việc offline',
                          'step_title': 'Mở app ngay',
                          'scheduled_start': now
                              .add(const Duration(minutes: 5))
                              .toIso8601String(),
                          'scheduled_end': now
                              .add(const Duration(minutes: 30))
                              .toIso8601String(),
                          'planned_minutes': 25,
                          'schedule_revision': 2,
                          'status': 'scheduled',
                          'segments': const <Map<String, dynamic>>[],
                        },
                      ],
                      'next_cursor': null,
                    },
                  },
                ),
              );
              return;
            }
            if (options.path == '/reminders/rem-off-1/receipt') {
              final idem = options.headers['Idempotency-Key']?.toString() ?? '';
              receiptHeaders.add(idem);
              if (offline) {
                handler.reject(
                  DioException(
                    requestOptions: options,
                    type: DioExceptionType.connectionError,
                    message: 'Offline',
                  ),
                );
                return;
              }
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 200,
                  data: {
                    'data': {
                      'reminder_id': 'rem-off-1',
                      'delivery_state': 'acknowledged',
                    },
                  },
                ),
              );
              return;
            }
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: const {'data': <String, dynamic>{}},
              ),
            );
          },
        ),
      );

    final outboxRepo = InMemoryOutboxRepository();
    final api = ApiClient(dio: dio, bindSession: false);
    final worker = OutboxReplayWorker(
      repository: outboxRepo,
      apiClient: api,
    );
    final focus = FocusProvider(
      ownerId: 'u_163_off',
      clock: _TestClock(now),
      api: api,
      repository: InMemoryRunRepository(),
      outboxRepository: outboxRepo,
      outboxWorker: worker,
      voicePlayback: _quietVoice(api),
    );
    addTearDown(focus.dispose);
    final theme = ThemeProvider();

    final payload = AlarmService.preSessionPayload(
      PreSessionReminder(
        notificationId: AlarmService.preSessionIdBase,
        session: ReminderSession(
          sessionId: 'sess-163-offline',
          scheduledStart: now.add(const Duration(minutes: 5)),
          stepTitle: 'Mở app ngay',
          plannedMinutes: 25,
        ),
        offsetSeconds: 300,
        fireAt: now,
        reminderId: 'rem-off-1',
        scheduleRevision: 2,
      ),
    );

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ThemeProvider>.value(value: theme),
          ChangeNotifierProvider<FocusProvider>.value(value: focus),
        ],
        child: ProPlanApp(
          signedIn: true,
          enableNotificationHandling: true,
          scheduleService: ScheduleService(api),
          notificationTapStream: tapStreamController.stream,
          launchPayloadLoader: () async => null,
          homeBuilder: (_) => const Scaffold(body: Text('Home Offline 163')),
          focusScreenBuilder: (_) =>
              const Scaffold(body: Text('Focus Destination Offline')),
        ),
      ),
    );
    await tester.pumpAndSettle();

    tapStreamController.add(payload);
    await tester.pump();
    await tester.pumpAndSettle();

    // Navigation must NOT block when receipt fails offline.
    expect(find.text('Focus Destination Offline'), findsOneWidget);

    final pending = await outboxRepo.fetchPendingBatch(
      asOf: now.add(const Duration(seconds: 5)),
    );
    expect(pending, hasLength(1));
    final queued = pending.single;
    expect(queued.eventType, OutboxEventType.reminderReceipt);
    expect(queued.targetResourceId, 'rem-off-1');
    expect(queued.httpMethod, 'POST');
    expect(queued.endpoint, '/reminders/rem-off-1/receipt');
    final expectedKey = ReminderApi.receiptIdempotencyKey(
      reminderId: 'rem-off-1',
      deviceId: 'dev-163',
      scheduleRevision: 2,
      deliveryState: 'acknowledged',
      userAction: 'start_session',
    );
    expect(queued.clientEventId, expectedKey);

    // Network recovers: OutboxReplayWorker replays with identical Idempotency-Key.
    offline = false;
    ApiSession.current = ApiSession('u_163_off', token: 'tok-163')
      ..renew = (() async => true)
      ..onUnauthorized = () {};
    final report = await tester.runAsync(
      () => worker.triggerReplay(
        asOf: now.add(const Duration(seconds: 10)),
      ),
    );
    expect(report, isNotNull);
    expect(report!.syncedIds, [expectedKey]);
    expect(receiptHeaders, [expectedKey, expectedKey]);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    theme.dispose();
  });

  test(
      'fresh install creates and persists focus_device_id reused across sync and tap receipt',
      () async {
    SharedPreferences.setMockInitialValues({});
    final now = DateTime.now().toUtc();
    String? queriedDeviceId;
    String? receiptDeviceId;

    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'))
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            if (options.path == '/reminders') {
              queriedDeviceId = options.queryParameters['device_id']?.toString();
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 200,
                  data: {
                    'data': {
                      'items': [
                        {
                          'reminder_id': 'rem-fresh-1',
                          'session_id': 'sess-fresh',
                          'schedule_revision': 1,
                          'fire_at': now
                              .add(const Duration(minutes: 5))
                              .toIso8601String(),
                          'dedupe_key': 'k-fresh',
                          'delivery_state': 'scheduled',
                        },
                      ],
                    },
                  },
                ),
              );
              return;
            }
            if (options.path == '/reminders/rem-fresh-1/receipt') {
              receiptDeviceId =
                  (options.data as Map<String, dynamic>)['device_id']
                      ?.toString();
            }
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: const {'data': <String, dynamic>{}},
              ),
            );
          },
        ),
      );
    final api = ApiClient(dio: dio, bindSession: false);
    var scheduled = <PreSessionReminder>[];
    final sync = PreSessionReminderSync(
      isAndroid: () => true,
      scheduleExplicit: (plan) async {
        scheduled = plan;
        return plan.length;
      },
      schedule: ({required sessions, offsetsSeconds, now}) async => 0,
    );

    await sync.sync(
      api: api,
      sessions: [
        {
          'session_id': 'sess-fresh',
          'scheduled_start':
              now.add(const Duration(minutes: 15)).toIso8601String(),
          'scheduled_end':
              now.add(const Duration(minutes: 40)).toIso8601String(),
          'step_title': 'Việc máy mới',
          'status': 'scheduled',
        },
      ],
    );

    final prefs = await SharedPreferences.getInstance();
    final persistedDeviceId = prefs.getString('focus_device_id');
    expect(persistedDeviceId, isNotNull);
    expect(persistedDeviceId, isNotEmpty);
    expect(queriedDeviceId, persistedDeviceId);

    final focus = FocusProvider(
      ownerId: 'u_163_fresh',
      clock: _TestClock(now),
      api: api,
      repository: InMemoryRunRepository(),
      voicePlayback: _quietVoice(api),
    );
    addTearDown(focus.dispose);

    final payload = AlarmService.preSessionPayload(scheduled.single);
    final ok = await focus.acknowledgeReminderTap(
      AlarmService.parsePreSessionPayload(payload)!,
    );
    expect(ok, isTrue);
    expect(receiptDeviceId, persistedDeviceId);
  });
}
