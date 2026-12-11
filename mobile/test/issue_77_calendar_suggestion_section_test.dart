import 'dart:io';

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
import 'package:proplan_va/widgets/melbel_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const defineProofPath = String.fromEnvironment('PROOF_LOG_PATH');
  final proofLogPath = (defineProofPath.isNotEmpty
          ? defineProofPath
          : (Platform.environment['PROOF_LOG_PATH'] ?? ''))
      .trim();
  final proofEntries = <String>[];

  void logProof(String message) {
    if (proofLogPath.isEmpty) return;
    proofEntries.add(message);
  }

  tearDownAll(() async {
    if (proofLogPath.isEmpty || proofEntries.isEmpty) return;
    final file = File(proofLogPath);
    await file.parent.create(recursive: true);
    await file.writeAsString('${proofEntries.join('\n')}\n');
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  test(
      'CalendarApi.loadFreeSlotSuggestions uses /free-slot-suggestions when 200 and falls back cleanly on 404 to busy-event subtraction',
      () async {
    // Case A: 200 OK from Backend #98 /free-slot-suggestions
    Map<String, dynamic>? capturedQuery;
    final dio200 = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio200.interceptors.add(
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
                      'connection_id': 'conn-1',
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
          if (options.path == '/calendar/connections/conn-1/free-slot-suggestions') {
            capturedQuery = Map<String, dynamic>.from(options.queryParameters);
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'connection_id': 'conn-1',
                    'timezone': 'Asia/Ho_Chi_Minh',
                    'window_start': '2026-12-12T01:00:00Z',
                    'window_end': '2026-12-12T15:00:00Z',
                    'effective_window_start': '2026-12-12T01:00:00Z',
                    'min_slot_minutes': 30,
                    'active_start_local': '07:00',
                    'active_end_local': '23:00',
                    'calendar_ids_checked': ['primary'],
                    'binding': false,
                    'source': 'google_calendar_suggestion',
                    'slots': [
                      {
                        'start_at': '2026-12-12T02:00:00Z',
                        'end_at': '2026-12-12T04:00:00Z',
                        'duration_minutes': 120,
                        'binding': false,
                        'source': 'google_calendar_suggestion',
                      },
                    ],
                  },
                },
              ),
            );
            return;
          }
          handler.reject(
            DioException(requestOptions: options, type: DioExceptionType.unknown),
          );
        },
      ),
    );
    final api200 = CalendarApi(client: ApiClient(dio: dio200, bindSession: false));
    final direct = await api200.loadFreeSlotSuggestions(
      windowStart: DateTime.utc(2026, 12, 12, 1),
      windowEnd: DateTime.utc(2026, 12, 12, 15),
    );
    expect(capturedQuery?['window_start'], '2026-12-12T01:00:00.000Z');
    expect(capturedQuery?['window_end'], '2026-12-12T15:00:00.000Z');
    expect(capturedQuery?['min_slot_minutes'], 30);
    expect(capturedQuery?['timezone'], 'Asia/Ho_Chi_Minh');
    expect(direct, hasLength(1));
    expect(direct.first.binding, isFalse);
    expect(direct.first.start, DateTime.utc(2026, 12, 12, 2));

    // Clamp >30d window to avoid Backend 422 (_MAX_FREE_SLOT_WINDOW_DAYS=31)
    await api200.loadFreeSlotSuggestions(
      windowStart: DateTime.utc(2026, 12, 12, 1),
      windowEnd: DateTime.utc(2027, 2, 15, 1),
    );
    expect(
      DateTime.parse(capturedQuery!['window_end'] as String)
          .difference(DateTime.utc(2026, 12, 12, 1)),
      const Duration(days: 30),
    );

    // Case B: 404 on /free-slot-suggestions -> falls back to /events subtraction
    final now = DateTime.now();
    final tomorrow = DateTime(now.year, now.month, now.day)
        .add(const Duration(days: 1));
    final dio404 = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio404.interceptors.add(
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
                      'connection_id': 'conn-1',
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
          if (options.path == '/calendar/connections/conn-1/free-slot-suggestions') {
            handler.reject(
              DioException(
                requestOptions: options,
                type: DioExceptionType.badResponse,
                response: Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 404,
                ),
              ),
            );
            return;
          }
          if (options.path == '/calendar/connections/conn-1/events') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': [
                    {
                      'google_calendar_id': 'primary',
                      'title': 'Họp nhóm',
                      'start_at':
                          tomorrow.add(const Duration(hours: 10)).toUtc().toIso8601String(),
                      'end_at':
                          tomorrow.add(const Duration(hours: 14)).toUtc().toIso8601String(),
                    },
                  ],
                },
              ),
            );
            return;
          }
          handler.resolve(
            Response<Map<String, dynamic>>(
              requestOptions: options,
              statusCode: 200,
              data: const {'data': []},
            ),
          );
        },
      ),
    );
    final api404 = CalendarApi(client: ApiClient(dio: dio404, bindSession: false));
    final fallback = await api404.loadFreeSlotSuggestions(
      windowStart: tomorrow.add(const Duration(hours: 8)),
      windowEnd: tomorrow.add(const Duration(hours: 18)),
    );
    expect(fallback, hasLength(2));
    expect(fallback[0].start.toLocal().hour, 8);
    expect(fallback[0].end.toLocal().hour, 10);
    expect(fallback[1].start.toLocal().hour, 14);
    expect(fallback[1].end.toLocal().hour, 18);
    expect(fallback.every((s) => !s.binding), isTrue);

    logProof(
      '[api] /free-slot-suggestions 200 -> 1 non-binding slot; 404 fallback -> /events subtracted 10:00-14:00 into 08:00-10:00 & 14:00-18:00 PASS',
    );
  });

  testWidgets(
      'TaskSummaryScreen frames Google Calendar suggestions separately, keeps them non-binding unless tapped, and lets user adopt individually',
      (tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final task = TaskProvider();
    addTearDown(task.dispose);
    final now = DateTime.now();
    final tomorrow = DateTime(now.year, now.month, now.day)
        .add(const Duration(days: 1));
    await task.openServerDraft(
      const PlanningDraftModel(
        draftId: 'draft-77-ui',
        stage: 'collecting',
        summary: {'title': 'Soạn slide thuyết trình', 'scope': '10 slide'},
        summaryRevision: 1,
        planningInputRevision: 1,
        inputSource: 'text',
        rawInput: 'Soạn slide thuyết trình',
      ),
    );
    task.setDeadline(tomorrow.add(const Duration(days: 3)));

    final suggestions = [
      CalendarFreeSlotSuggestion(
        start:
            DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 8, 30).toUtc(),
        end: DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 10, 0).toUtc(),
      ),
      CalendarFreeSlotSuggestion(
        start: DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 15, 0)
            .toUtc(),
        end: DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 17, 0).toUtc(),
      ),
    ];

    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: TaskSummaryScreen(calendarSuggestions: suggestions),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final boxFinder = find.byKey(const ValueKey('calendar-suggestions-box'));
    expect(boxFinder, findsOneWidget);
    expect(find.text('Gợi ý từ Google Calendar'), findsOneWidget);
    expect(
      find.descendant(of: boxFinder, matching: find.text('Gợi ý')),
      findsOneWidget,
    );
    expect(
      find.text('Chưa áp dụng — chạm để thêm vào giờ rảnh của bạn'),
      findsOneWidget,
    );

    // Non-binding guarantee: before tapping, zero availability slots or InputChips exist.
    expect(task.hasAvailability, isFalse);
    expect(task.editableAvailabilitySlots, isEmpty);
    expect(find.byType(InputChip), findsNothing);
    expect(find.byType(ActionChip), findsNWidgets(2));

    // Tap first suggestion chip -> moves ONLY that slot into confirmed availability.
    final firstChip =
        find.byKey(const ValueKey('calendar-suggestion-chip-0'));
    await tester.ensureVisible(firstChip);
    await tester.tap(firstChip);
    await tester.pumpAndSettle();

    expect(task.hasAvailability, isTrue);
    expect(task.editableAvailabilitySlots, hasLength(1));
    expect(task.editableAvailabilitySlots.first.start.toLocal().hour, 8);
    expect(task.editableAvailabilitySlots.first.start.toLocal().minute, 30);
    expect(find.byType(InputChip), findsOneWidget);
    expect(find.text('1 khung giờ'), findsOneWidget);
    expect(find.text('Đã thêm khung giờ gợi ý vào giờ rảnh.'), findsOneWidget);
    // Second suggestion remains non-binding inside suggestion box.
    expect(boxFinder, findsOneWidget);
    expect(find.byType(ActionChip), findsOneWidget);
    expect(tester.takeException(), isNull);
    logProof(
      '[widget] Suggestion box rendered with "Gợi ý" pill; 0 InputChips before tap (non-binding); tap chip 0 -> 1 InputChip, chip 1 stayed non-binding PASS',
    );
  });

  testWidgets(
      'showMelbelAvailabilityRangeSheet frames quick presets inside Gợi ý nhanh box',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () => showMelbelAvailabilityRangeSheet(
                context: context,
                hasExistingSlots: false,
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('availability-quick-presets-box')),
      findsOneWidget,
    );
    expect(find.text('Gợi ý nhanh'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test(
      'Ignoring suggestions omits availability in PATCH /drafts/draft-77; opting into 1 suggestion serializes only that slot',
      () async {
    final sentBodies = <Map<String, dynamic>>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.method == 'PATCH' && options.path == '/drafts/draft-77') {
            final body = Map<String, dynamic>.from(options.data as Map);
            sentBodies.add(body);
            final rawSummary = (body['changes'] as Map?)?['summary'] as Map?;
            final summary = rawSummary == null
                ? const <String, dynamic>{}
                : Map<String, dynamic>.from(rawSummary);
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: <String, dynamic>{
                  'data': <String, dynamic>{
                    'draft_id': 'draft-77',
                    'stage': 'collecting',
                    'summary': <String, dynamic>{
                      'title': 'Soạn slide thuyết trình',
                      'scope': '10 slide',
                      ...summary,
                    },
                    'summary_revision': sentBodies.length + 1,
                    'planning_input_revision': sentBodies.length + 1,
                    'input_source': 'text',
                    'raw_input': 'Soạn slide thuyết trình',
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
              data: const {'data': {}},
            ),
          );
        },
      ),
    );

    final planningApi = PlanningApi(
      client: ApiClient(dio: dio, bindSession: false),
      ownerId: 'test-77-api',
    );
    final task = TaskProvider(planningApi: planningApi, ownerId: 'test-77-api');
    addTearDown(task.dispose);
    await task.openServerDraft(
      const PlanningDraftModel(
        draftId: 'draft-77',
        stage: 'collecting',
        summary: {'title': 'Soạn slide thuyết trình', 'scope': '10 slide'},
        summaryRevision: 1,
        planningInputRevision: 1,
        inputSource: 'text',
        rawInput: 'Soạn slide thuyết trình',
      ),
    );

    // 1. User ignores suggestions and only sets scope -> no availability sent.
    task.setScope('12 slide');
    await task.updateDraftOnBackend();
    final firstSummary =
        (sentBodies.first['changes'] as Map)['summary'] as Map;
    expect(firstSummary.containsKey('availability'), isFalse);

    // 2. User explicitly taps suggestion -> only tapped slot sent.
    task.addAvailabilitySlot(
      AvailabilitySlot(
        start: DateTime.utc(2026, 12, 12, 1, 30),
        end: DateTime.utc(2026, 12, 12, 3, 0),
      ),
    );
    await task.updateDraftOnBackend();
    final secondSummary =
        (sentBodies.last['changes'] as Map)['summary'] as Map;
    expect(secondSummary['availability'], {
      'timezone': 'Asia/Ho_Chi_Minh',
      'date_overrides': [
        {
          'date': '2026-12-12',
          'intervals': [
            {'start_local': '08:30', 'end_local': '10:00'},
          ],
        },
      ],
    });
    logProof(
      '[api] Untapped suggestions omitted availability in PATCH #1; opted-in 08:30-10:00 serialized in PATCH #2 PASS',
    );
  });

  testWidgets(
      'TaskSummaryScreen hides suggestions ending after deadline & loads via didChangeDependencies using deadline',
      (tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final now = DateTime.now();
    final tomorrow = DateTime(now.year, now.month, now.day)
        .add(const Duration(days: 1));
    final deadline = DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 12, 0);

    Map<String, dynamic>? requestedQuery;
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
                      'connection_id': 'conn-dl',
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
          if (options.path == '/calendar/connections/conn-dl/free-slot-suggestions') {
            requestedQuery = Map<String, dynamic>.from(options.queryParameters);
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'connection_id': 'conn-dl',
                    'timezone': 'Asia/Ho_Chi_Minh',
                    'binding': false,
                    'source': 'google_calendar_suggestion',
                    'slots': [
                      {
                        'start_at': DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 8, 30)
                            .toUtc()
                            .toIso8601String(),
                        'end_at': DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 10, 0)
                            .toUtc()
                            .toIso8601String(),
                        'duration_minutes': 90,
                        'binding': false,
                      },
                      {
                        'start_at': DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 15, 0)
                            .toUtc()
                            .toIso8601String(),
                        'end_at': DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 17, 0)
                            .toUtc()
                            .toIso8601String(),
                        'duration_minutes': 120,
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
      const PlanningDraftModel(
        draftId: 'draft-77-dl',
        stage: 'collecting',
        summary: {'title': 'Hạn trưa mai', 'scope': '1 phần'},
        summaryRevision: 1,
        planningInputRevision: 1,
        inputSource: 'text',
      ),
    );
    task.setDeadline(deadline);

    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: TaskSummaryScreen(
            calendarApi: CalendarApi(client: ApiClient(dio: dio, bindSession: false)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(requestedQuery?['window_end'], deadline.toUtc().toIso8601String());
    expect(find.byType(ActionChip), findsOneWidget);
    expect(find.textContaining('08:30–10:00'), findsOneWidget);
    expect(find.textContaining('15:00–17:00'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
