import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/calendar_connect_screen.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/services/calendar_api.dart';
import 'package:proplan_va/services/planning_api.dart';

import 'package:shared_preferences/shared_preferences.dart';

class _ReadCalendars extends CalendarApi {
  _ReadCalendars(this.source);
  final CalendarSelection source;
  List<String> readIds = ['A'];
  CalendarConnection get connection => CalendarConnection(
        connectionId: source.connectionId,
        accountRef: 'test',
        state: 'connected',
        readCalendarIds: readIds,
        writeCalendarId: 'focus',
      );
  @override
  Future<List<CalendarConnection>> listConnections() async => [connection];
  @override
  Future<List<CalendarItem>> listCalendars(String connectionId) async => [
        for (final id in ['A', 'B', 'focus'])
          CalendarItem(
              id: id,
              summary: 'Lịch $id',
              primary: false,
              accessRole: 'owner',
              selectedForRead: readIds.contains(id),
              selectedForWrite: id == 'focus'),
      ];
  @override
  Future<CalendarConnection> saveSelection({
    required String connectionId,
    required List<String> readCalendarIds,
    String? writeCalendarId,
  }) async {
    readIds = readCalendarIds;
    return connection;
  }

  @override
  Future<List<CalendarBusyEvent>> listBusyEvents({
    required String connectionId,
    required String googleCalendarId,
    required DateTime from,
    required DateTime to,
  }) async =>
      [
        if (googleCalendarId == 'B')
          CalendarBusyEvent(
              googleCalendarId: 'B',
              title: null,
              startAt: source.start,
              endAt: source.end),
      ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final now = DateTime.now().toUtc().add(const Duration(hours: 7, days: 1));
  final day = now.toIso8601String().split('T').first;
  final selection = {
    'connection_id': '00112233-4455-6677-8899-aabbccddeeff',
    'read_source_key': 'a' * 64,
    'start_at': '${day}T19:00:00+07:00',
    'end_at': '${day}T20:00:00+07:00',
  };
  final source = parseCalendarSelection(selection)!;
  final draft = <String, dynamic>{
    'draft_id': 'draft-138',
    'stage': 'collecting',
    'raw_input': 'Ôn tập',
    'summary': {
      'title': 'Ôn tập',
      'scope': '2 chương',
      'availability': {
        'timezone': 'Asia/Ho_Chi_Minh',
        'date_overrides': [
          {
            'date': day,
            'intervals': [
              {'start_local': '19:00:00', 'end_local': '20:00:00'},
              {'start_local': '20:00:00', 'end_local': '21:00:00'},
            ]
          }
        ],
      },
    },
    'calendar_selections': [selection],
  };
  final calls = <RequestOptions>[];
  late TaskProvider task;
  late JsonMap response;
  Completer<void>? gate;
  void prepare() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    TaskSummaryScreen.debugResetRecap();
    response = {...draft};
    calls.clear();
    gate = null;
    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio.interceptors
        .add(InterceptorsWrapper(onRequest: (options, handler) async {
      calls.add(options);
      if (gate != null) await gate!.future;
      handler.resolve(Response(
          requestOptions: options, statusCode: 200, data: {'data': response}));
    }));
    task = TaskProvider(
        planningApi: PlanningApi(
            client: ApiClient(dio: dio, bindSession: false),
            ownerId: 'test-138'),
        ownerId: 'test-138');
    addTearDown(task.dispose);
  }

  Future<void> show(WidgetTester tester, JsonMap initial,
      {List<CalendarFreeSlotSuggestion> suggestions = const []}) async {
    tester.view.physicalSize = const Size(390, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await task.openServerDraft(PlanningDraftModel.fromJson(initial));
    await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: TaskSummaryScreen(calendarSuggestions: suggestions))));
    await tester.pumpAndSettle();
  }

  testWidgets(
      'read source changed: mark just the adopted interval and preserve adjacent manual time',
      (tester) async {
    prepare();
    response['availability_reviews'] = [
      {
        'selection': source.toJson(),
        'status': 'conflict',
        'reason': 'CALENDAR_BUSY'
      }
    ];
    await show(tester, draft);
    expect(calls.single.method, 'GET');
    expect(calls.single.path, '/drafts/draft-138');
    expect(
        find.textContaining('19:00–20:00 trùng lịch Google'), findsOneWidget);
    expect(find.byKey(const ValueKey('calendar-review-1')), findsNothing);
    expect(task.editableAvailabilitySlots, hasLength(2));
    expect(task.editableAvailabilitySlots.last.selection, isNull);
    task.updateAvailabilitySlotAt(
        0,
        AvailabilitySlot(
            start: source.start,
            end: source.end.subtract(const Duration(minutes: 10))));
    await tester.pumpAndSettle();
    expect(find.textContaining('trùng lịch Google'), findsNothing);
    final saving = task.updateDraftOnBackend();
    await tester.pumpAndSettle();
    await saving;
    expect(calls.last.method, 'PATCH');
    expect(calls.last.data['changes']['calendar_selections'], isEmpty);
  });

  testWidgets('write-only change: fresh detail supersedes an old warning',
      (tester) async {
    prepare();
    response['availability_reviews'] = [];
    await show(tester, {
      ...draft,
      'availability_reviews': [
        {'selection': selection, 'status': 'conflict'}
      ]
    });
    expect(calls, hasLength(1));
    expect(find.textContaining('trùng lịch Google'), findsNothing);
    expect(task.editableAvailabilitySlots.first.selection, source);
  });

  testWidgets(
      'legacy draft: no source inferred, even for overlapping Calendar data',
      (tester) async {
    prepare();
    await show(tester, {...draft}..remove('calendar_selections'));
    expect(calls, isEmpty);
    expect(find.textContaining('trùng lịch Google'), findsNothing);
    expect(task.editableAvailabilitySlots.every((s) => s.selection == null),
        isTrue);
  });

  testWidgets(
      'an unavailable calendar is distinct from a conflict and does not delete availability',
      (tester) async {
    prepare();
    response['availability_reviews'] = [
      {'selection': selection, 'status': 'unverified'}
    ];
    await show(tester, draft);
    expect(find.textContaining('Chưa kiểm tra được'), findsOneWidget);
    expect(find.textContaining('trùng lịch Google'), findsNothing);
    expect(task.editableAvailabilitySlots, hasLength(2));
  });

  testWidgets(
      'tapping one suggestion sends source beside PATCH summary, keeps adjacent manual time',
      (tester) async {
    prepare();
    final sug = CalendarFreeSlotSuggestion.fromJson({
      ...selection,
      'selection': {...selection, 'extra': 'ignored'}
    });
    await show(tester, {
      ...draft,
      'summary': {'title': 'Ôn tập', 'scope': '2 chương'},
      'calendar_selections': []
    }, suggestions: [
      sug
    ]);
    expect(task.editableAvailabilitySlots, isEmpty);
    final chip = find.byKey(const ValueKey('calendar-suggestion-chip-0'));
    await tester.ensureVisible(chip);
    await tester.tap(chip);
    await tester.pumpAndSettle();
    task.addAvailabilitySlot(AvailabilitySlot(
        start: source.end, end: source.end.add(const Duration(hours: 1))));
    final saving = task.updateDraftOnBackend();
    await tester.pumpAndSettle();
    await saving;
    final changes = calls.single.data['changes'];
    expect(changes['calendar_selections'], [source.toJson()]);
    expect(changes['summary'].containsKey('calendar_selections'), isFalse);
    expect(changes['summary']['availability']['date_overrides'][0]['intervals'],
        hasLength(2));
  });

  test('POST uses explicit source and unrelated edits do not clear it',
      () async {
    prepare();
    task.setTitle('Ôn tập');
    task.addAvailabilitySlot(AvailabilitySlot(
        start: source.start, end: source.end, selection: source));
    await task.saveDraftToBackend();
    expect(calls.single.method, 'POST');
    expect(calls.single.data['calendar_selections'], [source.toJson()]);
    task.setScope('3 chương');
    await task.updateDraftOnBackend();
    expect(
        calls.last.data['changes'].containsKey('calendar_selections'), isFalse);
    task.clearAvailability();
    await task.updateDraftOnBackend();
    expect(calls.last.data['changes']['calendar_selections'], isEmpty);
  });

  test(
      'late response cannot overwrite manual corrections or match another source',
      () async {
    prepare();
    await task.openServerDraft(PlanningDraftModel.fromJson(draft));
    response['availability_reviews'] = [
      {
        'selection': {...selection, 'read_source_key': 'b' * 64},
        'status': 'conflict'
      },
      {'selection': selection, 'status': 'valid'},
    ];
    gate = Completer<void>();
    final loading = task.refreshCalendarReviews();
    task.updateAvailabilitySlotAt(
        1,
        AvailabilitySlot(
            start: source.end,
            end: source.end.add(const Duration(minutes: 35))));
    gate!.complete();
    await loading;
    expect(task.editableAvailabilitySlots.last.end,
        source.end.add(const Duration(minutes: 35)));
    expect(
        task.calendarWarningFor(task.editableAvailabilitySlots.first), isNull);
  });

  test(
      'a suggestion starting now keeps seconds on save, reload and unmodified edit',
      () async {
    prepare();
    final precise = (
      connectionId: source.connectionId,
      sourceKey: source.sourceKey,
      start:
          source.start.add(const Duration(seconds: 13, microseconds: 123456)),
      end: source.end.add(const Duration(seconds: 3))
    );
    task.setTitle('Ôn tập');
    task.addAvailabilitySlot(AvailabilitySlot(
        start: precise.start, end: precise.end, selection: precise));
    await task.saveDraftToBackend();
    final body = calls.single.data;
    final interval =
        body['summary']['availability']['date_overrides'][0]['intervals'][0];
    expect(
        interval, {'start_local': '19:00:13.123456', 'end_local': '20:00:03'});
    expect(body['calendar_selections'], [precise.toJson()]);
    await task
        .openServerDraft(PlanningDraftModel.fromJson({...draft, ...body}));
    task.updateAvailabilitySlotAt(
        0, AvailabilitySlot(start: precise.start, end: precise.end));
    expect(task.editableAvailabilitySlots.single.selection, precise);
  });

  testWidgets(
      'warning edits the right slot and adjacent manual slot stays editable',
      (tester) async {
    prepare();
    response['availability_reviews'] = [
      {'selection': selection, 'status': 'conflict'}
    ];
    await show(tester, draft);
    final warning = find.byKey(const ValueKey('calendar-review-0'));
    await tester.ensureVisible(warning);
    await tester.tap(warning);
    await tester.pumpAndSettle();
    expect(find.text('Sửa khung giờ rảnh'), findsOneWidget);
    expect(find.text('19:00'), findsOneWidget);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    final manual = find.byKey(const ValueKey('availability-slot-chip-1'));
    await tester.ensureVisible(manual);
    await tester.tap(manual);
    await tester.pumpAndSettle();
    expect(find.text('21:00'), findsOneWidget);
    await tester.tap(find.text('+1 giờ'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Lưu thay đổi'));
    await tester.pumpAndSettle();
    expect(task.editableAvailabilitySlots.last.end,
        source.end.add(const Duration(hours: 2)));
    expect(task.editableAvailabilitySlots.last.selection, isNull);
    expect(task.editableAvailabilitySlots.first.selection, source);
    expect(warning, findsOneWidget);
  });

  test('opening the same draft again invalidates a late Calendar response',
      () async {
    prepare();
    final sameDraft = PlanningDraftModel.fromJson(draft);
    await task.openServerDraft(sameDraft);
    response['availability_reviews'] = [
      {'selection': selection, 'status': 'conflict'}
    ];
    gate = Completer<void>();
    final loading = task.refreshCalendarReviews();
    await task.openServerDraft(sameDraft);
    gate!.complete();
    await loading;
    expect(
        task.calendarWarningFor(task.editableAvailabilitySlots.first), isNull);
  });

  testWidgets('read B overlaps imported 19–20 even if detail omits reviews',
      (tester) async {
    prepare();
    await show(tester, draft);
    CalendarBusyEvent event(DateTime a, DateTime b) => CalendarBusyEvent(
          googleCalendarId: 'B',
          title: null,
          startAt: a,
          endAt: b,
        );
    task.reviewChangedCalendar(source.connectionId, [
      event(source.start, source.end.add(const Duration(minutes: 20))),
    ]);
    final refreshing = task.refreshCalendarReviews();
    await tester.pumpAndSettle();
    await refreshing;
    expect(find.text('Sửa giờ trùng lịch'), findsOneWidget);
    expect(find.textContaining('Trùng lịch ·'), findsOneWidget);
    expect(
        task.hasCalendarConflict(task.editableAvailabilitySlots.first), isTrue);
    expect(
        task.hasCalendarConflict(task.editableAvailabilitySlots.last), isFalse);
    expect(calls.every((c) => c.method == 'GET'), isTrue);
    final edit = find.text('Sửa giờ trùng lịch');
    await tester.ensureVisible(edit);
    await tester.tap(edit);
    await tester.pumpAndSettle();
    expect(find.text('Sửa khung giờ rảnh'), findsOneWidget);
    expect(find.text('19:00'), findsOneWidget);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    task.reviewChangedCalendar(source.connectionId, [
      event(source.start.subtract(const Duration(minutes: 10)), source.start),
      event(source.end, source.end.add(const Duration(minutes: 10))),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('Sửa giờ trùng lịch'), findsNothing);
    expect(task.editableAvailabilitySlots, hasLength(2));
  });

  test('another connection and a later valid review cannot leave a false alarm',
      () async {
    prepare();
    await task.openServerDraft(PlanningDraftModel.fromJson(draft));
    final busy = CalendarBusyEvent(
        googleCalendarId: 'B',
        title: null,
        startAt: source.start,
        endAt: source.end);
    task.reviewChangedCalendar('other', [busy]);
    expect(
        task.editableAvailabilitySlots.any(task.hasCalendarConflict), isFalse);
    task.reviewChangedCalendar(source.connectionId, [busy]);
    expect(
        task.editableAvailabilitySlots.any(task.hasCalendarConflict), isTrue);
    response['availability_reviews'] = [
      {'selection': selection, 'status': 'valid'}
    ];
    await task.refreshCalendarReviews();
    expect(
        task.editableAvailabilitySlots.any(task.hasCalendarConflict), isFalse);
  });

  testWidgets(
      'switch A to B from Calendar settings, return to draft and fix only 19–20',
      (tester) async {
    prepare();
    tester.view.physicalSize = const Size(360, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final api = _ReadCalendars(source);
    await task.openServerDraft(PlanningDraftModel.fromJson(draft));
    Future<void> mount(Widget screen) async {
      await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
          value: task,
          child: MaterialApp(
              key: UniqueKey(),
              theme: MelbelTheme.themeFor(isDark: false),
              home: screen)));
      await tester.pumpAndSettle();
    }

    await mount(CalendarConnectScreen(api: api));
    for (final label in ['Lịch A', 'Lịch B', 'Lưu lịch đọc giờ bận']) {
      await tester.ensureVisible(find.text(label));
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }
    expect(api.readIds, ['B']);
    await mount(const TaskSummaryScreen(calendarSuggestions: []));
    expect(
        find.textContaining('19:00–20:00 trùng lịch Google'), findsOneWidget);
    expect(find.text('Sửa giờ trùng lịch'), findsOneWidget);
    expect(task.editableAvailabilitySlots, hasLength(2));
    expect(task.editableAvailabilitySlots.last.selection, isNull);
    expect(calls.where((c) => c.path == '/drafts/draft-138'), hasLength(2));
    expect(calls.every((c) => c.method == 'GET'), isTrue);
    expect(tester.takeException(), isNull);
  });

  test('a stale server revision cannot clear a newer conflict', () async {
    prepare();
    await task.openServerDraft(PlanningDraftModel.fromJson({
      ...draft,
      'summary_revision': 3,
      'availability_reviews': [
        {'selection': selection, 'status': 'conflict'}
      ],
    }));
    response['summary_revision'] = 2;
    response['availability_reviews'] = [];
    await task.refreshCalendarReviews();
    expect(task.calendarWarningFor(task.editableAvailabilitySlots.first),
        contains('trùng lịch Google'));
  });
}
