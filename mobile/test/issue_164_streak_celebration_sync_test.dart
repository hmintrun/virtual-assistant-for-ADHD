import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/streak_provider.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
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

FocusSessionInfo _sampleSession(DateTime start) => FocusSessionInfo(
      sessionId: 'sess-164',
      taskTitle: 'Ôn tập chương 6',
      stepTitle: 'Đọc lướt khái niệm',
      scheduledStart: start,
      scheduledEnd: start.add(const Duration(minutes: 25)),
      workSeconds: 1500,
      restSeconds: 300,
      microTaskText: 'Mở tài liệu sẵn sàng',
      segments: const [],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({'focus_device_id': 'dev-164'});
    FlutterSecureStorage.setMockInitialValues({});
  });

  test('warmup micro-task alone does not record streak or queue celebration',
      () async {
    final now = DateTime.utc(2026, 12, 13, 9, 0);
    final clock = _TestClock(now);
    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'))
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'current_streak_days': 0,
                    'effective_display_streak': 0,
                    'longest_streak_days': 0,
                    'streak_freeze_tokens': 1,
                    'repairs_used_this_month': 0,
                    'repair_pending': false,
                    'streak_frozen': false,
                    'last_streak_date': null,
                    'today_completed': false,
                    'today_focus_minutes': 0,
                    'day_records': const <Map<String, dynamic>>[],
                  },
                },
              ),
            );
          },
        ),
      );
    final api = ApiClient(dio: dio, bindSession: false);
    final streak = StreakProvider(
      ownerId: 'u_164_warmup',
      api: api,
      now: () => clock.now().toLocal(),
    );
    addTearDown(streak.dispose);
    await streak.restore();

    final recordedSeconds = <int>[];
    final focus = FocusProvider(
      ownerId: 'u_164_warmup',
      clock: clock,
      api: api,
      repository: InMemoryRunRepository(),
      voicePlayback: _quietVoice(api),
      onFocusRecorded: (seconds) {
        recordedSeconds.add(seconds);
        unawaited(streak.recordFocusActivityFromSession(seconds: seconds));
      },
      onStreakInvalidated: () => unawaited(streak.syncFromBackend()),
    );
    addTearDown(focus.dispose);

    await focus.startSession(_sampleSession(now));
    focus.showMicroTask();
    focus.continueFromMicroTask();
    expect(focus.stage, FocusStage.microTask);

    focus.microTaskTimer.onElapsed?.call();
    await pumpEventQueue();

    expect(focus.stage, FocusStage.ready);
    expect(recordedSeconds, isEmpty);
    expect(streak.effectiveDisplayStreak, 0);
    expect(streak.todayDone, isFalse);
    expect(streak.pendingCelebration, isNull);
  });

  test(
      '#164 repro: warmup + 72s run + expired check-in stays at 0/3 with no celebration',
      () async {
    var now = DateTime.utc(2026, 12, 13, 9, 0);
    final clock = _TestClock(now);
    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'))
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            if (options.path == '/sessions/sess-164/start') {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 200,
                  data: {
                    'data': {
                      'run_id': 'run-164-short',
                      'device_id': 'dev-164',
                      'run_revision': 1,
                    },
                  },
                ),
              );
              return;
            }
            if (options.path == '/runs/run-164-short/end') {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 200,
                  data: {
                    'data': {
                      'run_id': 'run-164-short',
                      'device_id': 'dev-164',
                      'run_revision': 2,
                      'checkin_timeout_at':
                          now.add(const Duration(minutes: 5)).toIso8601String(),
                      'check_in': {
                        'checkin_id': 'ci-164-short',
                        'response_revision': 0,
                        'response_state': 'open',
                      },
                    },
                  },
                ),
              );
              return;
            }
            if (options.path == '/runs/run-164-short/check-ins') {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 200,
                  data: {
                    'data': {
                      'items': [
                        {
                          'checkin_id': 'ci-164-short',
                          'response_revision': 0,
                          'response_state': 'no_respond',
                          'status': 'no_response',
                        },
                      ],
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
                data: {
                  'data': {
                    'current_streak_days': 0,
                    'effective_display_streak': 0,
                    'longest_streak_days': 0,
                    'streak_freeze_tokens': 1,
                    'repairs_used_this_month': 0,
                    'repair_pending': false,
                    'streak_frozen': false,
                    'last_streak_date': null,
                    'today_completed': false,
                    'today_focus_minutes': 0,
                    'day_records': const <Map<String, dynamic>>[],
                  },
                },
              ),
            );
          },
        ),
      );
    final api = ApiClient(dio: dio, bindSession: false);
    final streak = StreakProvider(
      ownerId: 'u_164_repro',
      api: api,
      now: () => clock.now().toLocal(),
    );
    addTearDown(streak.dispose);
    await streak.restore();

    final focus = FocusProvider(
      ownerId: 'u_164_repro',
      clock: clock,
      api: api,
      repository: InMemoryRunRepository(),
      voicePlayback: _quietVoice(api),
      onFocusRecorded: (seconds) => unawaited(
        streak.recordFocusActivityFromSession(seconds: seconds),
      ),
      onStreakInvalidated: () => unawaited(streak.syncFromBackend()),
    );
    addTearDown(focus.dispose);

    await focus.startSession(_sampleSession(now));
    focus.showMicroTask();
    focus.continueFromMicroTask();
    focus.microTaskTimer.onElapsed?.call();

    await focus.startRun();
    // Simulate 72 seconds of focused work (< 120s minimum threshold).
    clock.nowTime = clock.nowTime.add(const Duration(seconds: 72));
    now = clock.nowTime;
    await focus.endEarly();
    expect(focus.actualWorkSeconds, lessThan(120));

    // Expire check-in window.
    clock.nowTime = clock.nowTime.add(const Duration(minutes: 10));
    now = clock.nowTime;
    final expired = await focus.checkCheckInExpiry();
    expect(expired, isTrue);
    expect(focus.checkInExpired, isTrue);

    await streak.syncFromBackend();
    expect(streak.effectiveDisplayStreak, 0);
    expect(streak.todayDone, isFalse);
    expect(streak.pendingCelebration, isNull);
    expect(streak.consumePendingCelebration(), isNull);
  });

  test(
      'completed >= 120s session coalesces invalidation + forceFresh sync to show 1/3',
      () async {
    final now = DateTime.utc(2026, 12, 13, 10, 0);
    final clock = _TestClock(now);
    var completedOnServer = false;
    var streakFetches = 0;
    final firstStreakGate = Completer<void>();

    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'))
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) async {
            if (options.path == '/check-ins/ci-164-ok/response') {
              completedOnServer = true;
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 200,
                  data: {
                    'data': {
                      'checkin_id': 'ci-164-ok',
                      'response_revision': 1,
                      'response_state': 'answered',
                      'session_outcome': 'completed',
                    },
                  },
                ),
              );
              return;
            }
            if (options.path == '/streak') {
              streakFetches++;
              if (streakFetches == 1) {
                // Hold the first invalidation sync briefly to prove coalescing
                // does not drop forceFresh from recordFocusActivityFromSession.
                await firstStreakGate.future;
                handler.resolve(
                  Response<Map<String, dynamic>>(
                    requestOptions: options,
                    statusCode: 200,
                    data: {
                      'data': {
                        'current_streak_days': 0,
                        'effective_display_streak': 0,
                        'longest_streak_days': 0,
                        'streak_freeze_tokens': 1,
                        'repairs_used_this_month': 0,
                        'repair_pending': false,
                        'streak_frozen': false,
                        'last_streak_date': null,
                        'today_completed': false,
                        'today_focus_minutes': 0,
                        'day_records': const <Map<String, dynamic>>[],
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
                  data: {
                    'data': {
                      'current_streak_days': completedOnServer ? 1 : 0,
                      'effective_display_streak': completedOnServer ? 1 : 0,
                      'longest_streak_days': completedOnServer ? 1 : 0,
                      'streak_freeze_tokens': 1,
                      'repairs_used_this_month': 0,
                      'repair_pending': false,
                      'streak_frozen': false,
                      'last_streak_date':
                          completedOnServer ? '2026-12-13' : null,
                      'today_completed': completedOnServer,
                      'today_focus_minutes': completedOnServer ? 3 : 0,
                      'day_records': completedOnServer
                          ? [
                              {'date': '2026-12-13', 'kind': 'done', 'minutes': 3},
                            ]
                          : const <Map<String, dynamic>>[],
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
    final streak = StreakProvider(
      ownerId: 'u_164_complete',
      api: api,
      now: () => clock.now().toLocal(),
    );
    addTearDown(streak.dispose);
    await streak.restore();

    final runRepo = InMemoryRunRepository();
    await runRepo.saveActiveRun({
      'stage': 'ended',
      'session': _sampleSession(now).toJson(),
      'actual_work_seconds': 150,
      'server_run': {
        'run_id': 'run-164-ok',
        'device_id': 'dev-164',
        'run_revision': 2,
        'check_in': {
          'checkin_id': 'ci-164-ok',
          'response_revision': 0,
          'response_state': 'open',
        },
      },
      'run_ends_at': now.toIso8601String(),
    });

    Future<StreakCelebrationEvent?>? recordedFuture;
    final focus = FocusProvider(
      ownerId: 'u_164_complete',
      clock: clock,
      api: api,
      repository: runRepo,
      voicePlayback: _quietVoice(api),
      onFocusRecorded: (seconds) {
        recordedFuture = streak.recordFocusActivityFromSession(seconds: seconds);
      },
      onStreakInvalidated: () => unawaited(streak.syncFromBackend()),
    );
    addTearDown(focus.dispose);
    await focus.restore();

    final answerFuture = focus.answerCheckIn('completed');
    await pumpEventQueue();
    if (!firstStreakGate.isCompleted) {
      firstStreakGate.complete();
    }
    await answerFuture;
    final event = await recordedFuture;

    expect(streakFetches, greaterThanOrEqualTo(2));
    expect(streak.effectiveDisplayStreak, 1);
    expect(streak.todayDone, isTrue);
    expect(event, isNotNull);
    expect(event!.streakDays, 1);
    expect(streak.pendingCelebration?.streakDays, 1);
  });

  test(
      'late backend sync clears invalid queued celebration and reconciles valid count',
      () async {
    final now = DateTime(2026, 12, 13, 14, 0);
    var serverResponse = <String, dynamic>{
      'current_streak_days': 0,
      'effective_display_streak': 0,
      'longest_streak_days': 0,
      'streak_freeze_tokens': 1,
      'repairs_used_this_month': 0,
      'repair_pending': false,
      'streak_frozen': false,
      'last_streak_date': null,
      'today_completed': false,
      'today_focus_minutes': 0,
      'day_records': const <Map<String, dynamic>>[],
    };

    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'))
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {'data': serverResponse},
              ),
            );
          },
        ),
      );
    final api = ApiClient(dio: dio, bindSession: false);
    final streak = StreakProvider(
      ownerId: 'u_164_reconcile',
      api: api,
      now: () => now,
    );
    addTearDown(streak.dispose);
    await streak.restore();

    // 1. Offline fallback queues local celebration (1/3); backend rejects today.
    await streak.recordFocusActivity(seconds: 180);
    expect(streak.pendingCelebration?.streakDays, 1);
    expect(await streak.syncFromBackend(), isTrue);
    expect(streak.pendingCelebration, isNull);
    expect(streak.todayDone, isFalse);

    // 2. Subsequent valid completion queues local 1/3, and backend upgrades to 3/3.
    await streak.recordFocusActivity(seconds: 300);
    expect(streak.pendingCelebration?.streakDays, 1);

    serverResponse = {
      'current_streak_days': 3,
      'effective_display_streak': 3,
      'longest_streak_days': 3,
      'streak_freeze_tokens': 1,
      'repairs_used_this_month': 0,
      'repair_pending': false,
      'streak_frozen': false,
      'last_streak_date': '2026-12-13',
      'today_completed': true,
      'today_focus_minutes': 5,
      'day_records': [
        {'date': '2026-12-11', 'kind': 'done', 'minutes': 4},
        {'date': '2026-12-12', 'kind': 'done', 'minutes': 4},
        {'date': '2026-12-13', 'kind': 'done', 'minutes': 5},
      ],
    };
    expect(await streak.syncFromBackend(), isTrue);
    expect(streak.pendingCelebration, isNotNull);
    expect(streak.pendingCelebration!.streakDays, 3);
    expect(streak.pendingCelebration!.minutesAdded, 5);
    expect(streak.pendingCelebration!.justUnlocked, isTrue);
  });

  test('consumed celebration is not replayed across restart or repeat sessions',
      () async {
    final now = DateTime(2026, 12, 13, 18, 0);
    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'))
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'current_streak_days': 1,
                    'effective_display_streak': 1,
                    'longest_streak_days': 1,
                    'streak_freeze_tokens': 1,
                    'repairs_used_this_month': 0,
                    'repair_pending': false,
                    'streak_frozen': false,
                    'last_streak_date': '2026-12-13',
                    'today_completed': true,
                    'today_focus_minutes': 4,
                    'day_records': [
                      {'date': '2026-12-13', 'kind': 'done', 'minutes': 4},
                    ],
                  },
                },
              ),
            );
          },
        ),
      );
    final api = ApiClient(dio: dio, bindSession: false);

    final first = StreakProvider(
      ownerId: 'u_164_restart',
      api: api,
      now: () => now,
    );
    addTearDown(first.dispose);
    await first.restore();

    final queued = await first.recordFocusActivityFromSession(seconds: 240);
    expect(queued?.streakDays, 1);
    final consumed = first.consumePendingCelebration();
    expect(consumed?.streakDays, 1);
    await pumpEventQueue();

    // App restart with same owner + backend state must not replay today's toast.
    final restarted = StreakProvider(
      ownerId: 'u_164_restart',
      api: api,
      now: () => now,
    );
    addTearDown(restarted.dispose);
    await restarted.restore();
    expect(await restarted.syncFromBackend(), isTrue);
    expect(restarted.pendingCelebration, isNull);
    expect(restarted.consumePendingCelebration(), isNull);

    // Repeating another session on the same day for the same streak day does not replay.
    final secondSession =
        await restarted.recordFocusActivityFromSession(seconds: 300);
    expect(secondSession, isNull);
    expect(restarted.pendingCelebration, isNull);
  });
}
