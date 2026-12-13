import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/services/calendar_api.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

PlanningDraftModel _draftWithDeadline(DateTime deadline) => PlanningDraftModel(
      draftId: 'draft-161',
      stage: 'collecting',
      summary: {
        'title': 'Ôn tập chương 5',
        'scope': '1 chương',
        'time_constraint': {
          'kind': 'deadline',
          'deadline_at': deadline.toUtc().toIso8601String(),
        },
      },
      summaryRevision: 1,
      planningInputRevision: 1,
      inputSource: 'text',
      rawInput: 'Ôn tập chương 5',
    );

void _simulateBackgroundAndResume(WidgetTester tester) {
  final binding = tester.binding;
  for (final state in const [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ]) {
    binding.handleAppLifecycleStateChanged(state);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    TaskSummaryScreen.debugResetRecap();
  });

  testWidgets('tap after start keeps the Calendar source on the remaining interval',
      (tester) async {
    tester.view.physicalSize = const Size(390, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final start = DateTime.utc(2026, 12, 14, 12);
    final end = start.add(const Duration(hours: 1));
    var clock = start.subtract(const Duration(minutes: 5));
    final source = (
      connectionId: '00112233-4455-6677-8899-aabbccddeeff',
      sourceKey: 'a' * 64,
      start: start,
      end: end,
    );
    final calls = <RequestOptions>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio.interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
      calls.add(options);
      final changes = options.data['changes'] as Map;
      handler.resolve(Response(requestOptions: options, statusCode: 200, data: {
        'data': {
          'draft_id': 'draft-161',
          'stage': 'collecting',
          'raw_input': 'Ôn tập chương 5',
          'summary': changes['summary'],
          'calendar_selections': changes['calendar_selections'],
        },
      }));
    }));
    final task = TaskProvider(
      planningApi: PlanningApi(
        client: ApiClient(dio: dio, bindSession: false),
        ownerId: 'test-161',
      ),
      ownerId: 'test-161',
    );
    addTearDown(task.dispose);
    await task.openServerDraft(_draftWithDeadline(end.add(const Duration(days: 1))));
    await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
      value: task,
      child: MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: TaskSummaryScreen(
          nowProvider: () => clock,
          calendarSuggestions: [
            CalendarFreeSlotSuggestion(start: start, end: end, selection: source),
          ],
        ),
      ),
    ));
    await tester.pumpAndSettle();
    final chip = find.byKey(const ValueKey('calendar-suggestion-chip-0'));
    await tester.ensureVisible(chip);
    clock = start.add(const Duration(minutes: 4, seconds: 10));
    await tester.tap(chip);
    await tester.pumpAndSettle();
    final savedStart = start.add(const Duration(minutes: 5));
    final saved = (
      connectionId: source.connectionId,
      sourceKey: source.sourceKey,
      start: savedStart,
      end: end,
    );
    final slot = task.editableAvailabilitySlots.single;
    expect(slot.start, savedStart);
    expect(slot.end, end);
    expect(slot.selection, saved);
    final saving = task.updateDraftOnBackend();
    await tester.pumpAndSettle();
    await saving;
    final patch = calls.single;
    expect(patch.method, 'PATCH');
    final changes = patch.data['changes'];
    expect(changes['calendar_selections'], [saved.toJson()]);
    expect(task.editableAvailabilitySlots.single.selection, saved);
  });

  group('resolveValidCalendarSuggestion boundaries (#161)', () {
    test('rejects slots ending at or before now, clips ongoing, keeps future', () {
      // 00:28 VN on 2026-12-13 == 17:28Z on 2026-12-12.
      final now = DateTime.utc(2026, 12, 12, 17, 28);
      final deadline = now.add(const Duration(days: 2));

      // Expired strictly before now.
      expect(
        resolveValidCalendarSuggestion(
          CalendarFreeSlotSuggestion(
            start: now.subtract(const Duration(minutes: 60)),
            end: now.subtract(const Duration(minutes: 15)),
          ),
          now: now,
          deadline: deadline,
        ),
        isNull,
      );

      // Boundary: end == now.
      expect(
        resolveValidCalendarSuggestion(
          CalendarFreeSlotSuggestion(
            start: now.subtract(const Duration(minutes: 30)),
            end: now,
          ),
          now: now,
          deadline: deadline,
        ),
        isNull,
      );

      // Ongoing slot crossing midnight VN (23:28 -> 01:58 when now is 00:28):
      // only 00:28 -> 01:58 (future portion) is kept.
      final clipped = resolveValidCalendarSuggestion(
        CalendarFreeSlotSuggestion(
          start: now.subtract(const Duration(minutes: 60)),
          end: now.add(const Duration(minutes: 90)),
        ),
        now: now,
        deadline: deadline,
      );
      expect(clipped, isNotNull);
      expect(clipped!.wasClipped, isTrue);
      expect(clipped.start, now);
      expect(clipped.end, now.add(const Duration(minutes: 90)));

      // Fractional-second current clock: ceilToMinuteUtc rounds up to next minute.
      final midMinute = DateTime.utc(2026, 12, 12, 17, 28, 20);
      expect(
        resolveValidCalendarSuggestion(
          CalendarFreeSlotSuggestion(
            start: now.subtract(const Duration(minutes: 10)),
            end: DateTime.utc(2026, 12, 12, 17, 29),
          ),
          now: midMinute,
          deadline: deadline,
        ),
        isNull,
      );
      final ongoingLeft = resolveValidCalendarSuggestion(
        CalendarFreeSlotSuggestion(
          start: now.subtract(const Duration(minutes: 10)),
          end: DateTime.utc(2026, 12, 12, 17, 30),
        ),
        now: midMinute,
        deadline: deadline,
      );
      expect(ongoingLeft, isNotNull);
      expect(ongoingLeft!.start, DateTime.utc(2026, 12, 12, 17, 29));

      // Future slot crossing midnight (23:30 VN -> 01:00 VN next day).
      final nightNow = DateTime.utc(2026, 12, 12, 15, 0); // 22:00 VN
      final nightStart = DateTime.utc(2026, 12, 12, 16, 30); // 23:30 VN
      final nightEnd = DateTime.utc(2026, 12, 12, 18, 0); // 01:00 VN
      final nightFuture = resolveValidCalendarSuggestion(
        CalendarFreeSlotSuggestion(start: nightStart, end: nightEnd),
        now: nightNow,
        deadline: deadline,
      );
      expect(nightFuture, isNotNull);
      expect(nightFuture!.wasClipped, isFalse);
      expect(nightFuture.start, nightStart);
      expect(nightFuture.end, nightEnd);

      // Deadline boundary: end == deadline is allowed, end > deadline is hidden.
      final exactDeadline = resolveValidCalendarSuggestion(
        CalendarFreeSlotSuggestion(
          start: now.add(const Duration(minutes: 30)),
          end: deadline,
        ),
        now: now,
        deadline: deadline,
      );
      expect(exactDeadline, isNotNull);
      expect(
        resolveValidCalendarSuggestion(
          CalendarFreeSlotSuggestion(
            start: now.add(const Duration(minutes: 30)),
            end: deadline.add(const Duration(minutes: 1)),
          ),
          now: now,
          deadline: deadline,
        ),
        isNull,
      );
    });
  });

  testWidgets(
      'hides -60..-15 expired slot after resume and shows reload control',
      (tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    var clock = DateTime.utc(2026, 12, 12, 16, 28); // 23:28 VN
    final task = TaskProvider();
    addTearDown(task.dispose);
    await task.openServerDraft(
      _draftWithDeadline(clock.add(const Duration(days: 2))),
    );

    final slotStart = clock.add(const Duration(minutes: 15));
    final slotEnd = clock.add(const Duration(minutes: 60));

    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: TaskSummaryScreen(
            nowProvider: () => clock,
            calendarSuggestions: [
              CalendarFreeSlotSuggestion(start: slotStart, end: slotEnd),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('calendar-suggestion-chip-0')),
        findsOneWidget);

    // Move clock forward so suggestion becomes -60..-15 relative to now.
    clock = slotEnd.add(const Duration(minutes: 15));
    _simulateBackgroundAndResume(tester);
    await tester.pumpAndSettle();

    expect(
        find.byKey(const ValueKey('calendar-suggestion-chip-0')), findsNothing);
    expect(find.byKey(const ValueKey('calendar-suggestions-expired-box')),
        findsOneWidget);
    expect(find.byKey(const ValueKey('calendar-suggestions-refresh')),
        findsOneWidget);
    expect(task.editableAvailabilitySlots, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'ongoing -60..+90 slot across midnight adds only future portion, +30..+90 stays intact',
      (tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    // Start at 23:00 VN (16:00Z); resume at 00:28 VN (17:28Z).
    var clock = DateTime.utc(2026, 12, 12, 16, 0);
    final task = TaskProvider();
    addTearDown(task.dispose);
    await task.openServerDraft(
      _draftWithDeadline(clock.add(const Duration(days: 2))),
    );

    final ongoingStart = DateTime.utc(2026, 12, 12, 16, 28); // 23:28 VN
    final ongoingEnd = DateTime.utc(2026, 12, 12, 18, 58); // 01:58 VN
    final futureStart = DateTime.utc(2026, 12, 12, 17, 58); // 00:58 VN
    final futureEnd = DateTime.utc(2026, 12, 12, 18, 58); // 01:58 VN

    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: TaskSummaryScreen(
            nowProvider: () => clock,
            calendarSuggestions: [
              CalendarFreeSlotSuggestion(start: ongoingStart, end: ongoingEnd),
              CalendarFreeSlotSuggestion(start: futureStart, end: futureEnd),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    clock = DateTime.utc(2026, 12, 12, 17, 28); // 00:28 VN
    _simulateBackgroundAndResume(tester);
    await tester.pumpAndSettle();

    // First chip now shows only 00:28-01:58 (future portion).
    final firstChip =
        find.byKey(const ValueKey('calendar-suggestion-chip-0'));
    expect(firstChip, findsOneWidget);
    await tester.ensureVisible(firstChip);
    await tester.tap(firstChip);
    await tester.pumpAndSettle();

    expect(task.editableAvailabilitySlots, hasLength(1));
    expect(task.editableAvailabilitySlots.single.start, clock);
    expect(task.editableAvailabilitySlots.single.end, ongoingEnd);
    expect(
      task.editableAvailabilitySlots.single.start.isBefore(clock),
      isFalse,
    );
  });

  testWidgets(
      'tapping a suggestion that expired without lifecycle resume rejects it and refresh loads new slots',
      (tester) async {
    tester.view.physicalSize = const Size(390, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    var clock = DateTime.utc(2026, 12, 13, 3, 0);
    final initialStart = clock.add(const Duration(minutes: 10));
    final initialEnd = clock.add(const Duration(minutes: 40));
    var fetchCount = 0;

    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.path == '/calendar/connections') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': [
                    {
                      'connection_id': 'conn-161',
                      'account_ref': 'user@example.com',
                      'connection_state': 'connected',
                      'read_calendar_ids': ['primary'],
                    },
                  ],
                },
              ),
            );
            return;
          }
          if (options.path ==
              '/calendar/connections/conn-161/free-slot-suggestions') {
            fetchCount++;
            final slots = fetchCount == 1
                ? [
                    {
                      'start_at': initialStart.toIso8601String(),
                      'end_at': initialEnd.toIso8601String(),
                      'duration_minutes': 30,
                      'binding': false,
                    },
                  ]
                : [
                    {
                      'start_at':
                          clock.add(const Duration(minutes: 30)).toIso8601String(),
                      'end_at':
                          clock.add(const Duration(minutes: 90)).toIso8601String(),
                      'duration_minutes': 60,
                      'binding': false,
                    },
                  ];
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'connection_id': 'conn-161',
                    'timezone': 'Asia/Ho_Chi_Minh',
                    'binding': false,
                    'slots': slots,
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

    final task = TaskProvider();
    addTearDown(task.dispose);
    await task.openServerDraft(
      _draftWithDeadline(clock.add(const Duration(days: 2))),
    );
    final preConfirmedStart = clock.subtract(const Duration(minutes: 30));
    final preConfirmedEnd = clock.add(const Duration(minutes: 5));
    task.addAvailabilitySlot(
      AvailabilitySlot(start: preConfirmedStart, end: preConfirmedEnd),
    );

    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: TaskSummaryScreen(
            nowProvider: () => clock,
            calendarApi:
                CalendarApi(client: ApiClient(dio: dio, bindSession: false)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(fetchCount, 1);
    final chip = find.byKey(const ValueKey('calendar-suggestion-chip-0'));
    expect(chip, findsOneWidget);

    // Advance time past initialEnd without triggering lifecycle events.
    clock = initialEnd.add(const Duration(minutes: 5));
    await tester.ensureVisible(chip);
    await tester.tap(chip);
    await tester.pumpAndSettle();

    // Expired tap must NOT add the stale suggestion and MUST keep the pre-confirmed slot untouched.
    expect(task.editableAvailabilitySlots, hasLength(1));
    expect(task.editableAvailabilitySlots.single.start, preConfirmedStart);
    expect(task.editableAvailabilitySlots.single.end, preConfirmedEnd);
    expect(fetchCount, greaterThanOrEqualTo(2));
    expect(find.byKey(const ValueKey('calendar-suggestion-chip-0')),
        findsOneWidget);
    expect(tester.takeException(), isNull);

    // Manual refresh works cleanly too.
    final prevFetch = fetchCount;
    final refreshBtn =
        find.byKey(const ValueKey('calendar-suggestions-refresh'));
    await tester.ensureVisible(refreshBtn);
    await tester.tap(refreshBtn);
    await tester.pumpAndSettle();
    expect(fetchCount, greaterThan(prevFetch));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'narrow 320x640 viewport at 1.3x textScale renders suggestions and expired notice without overflow',
      (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    var clock = DateTime.utc(2026, 12, 13, 3, 0);
    final initialStart = clock.add(const Duration(minutes: 10));
    final initialEnd = clock.add(const Duration(minutes: 40));

    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.path == '/calendar/connections') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': [
                    {
                      'connection_id': 'conn-161',
                      'account_ref': 'user@example.com',
                      'connection_state': 'connected',
                      'read_calendar_ids': ['primary'],
                    },
                  ],
                },
              ),
            );
            return;
          }
          if (options.path ==
              '/calendar/connections/conn-161/free-slot-suggestions') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'connection_id': 'conn-161',
                    'timezone': 'Asia/Ho_Chi_Minh',
                    'binding': false,
                    'slots': [
                      {
                        'start_at': initialStart.toIso8601String(),
                        'end_at': initialEnd.toIso8601String(),
                        'duration_minutes': 30,
                        'binding': false,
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
              data: const {'data': <String, dynamic>{}},
            ),
          );
        },
      ),
    );

    final task = TaskProvider();
    addTearDown(task.dispose);
    await task.openServerDraft(
      _draftWithDeadline(clock.add(const Duration(days: 2))),
    );

    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(1.3)),
            child: child!,
          ),
          home: TaskSummaryScreen(
            nowProvider: () => clock,
            calendarApi:
                CalendarApi(client: ApiClient(dio: dio, bindSession: false)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('calendar-suggestions-box')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);

    clock = initialEnd.add(const Duration(minutes: 5));
    _simulateBackgroundAndResume(tester);
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('calendar-suggestions-expired-box')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });
}
