// Gọi API Google Calendar của Backend: kết nối, chọn lịch, đọc giờ bận.
// App KHÔNG giữ token Google — token nằm ở Backend, app chỉ dùng connection_id.
import 'dart:math' as math;

import 'package:dio/dio.dart';

import '../core/api_client.dart';
import '../models/planning_models.dart'
    show CalendarSelection, parseCalendarSelection;
import 'google_calendar_api.dart';

export 'google_calendar_api.dart'
    show CalendarSyncRetryResult, CalendarSyncRetryStatus;

/// Returns true when [calendar] is the dedicated non-primary `ProPlan VA Focus`
/// calendar used solely for writing scheduled focus sessions (should never be
/// included as a busy read source).
bool isDedicatedFocusWriteCalendar(
  CalendarItem calendar, {
  String? writeCalendarId,
}) {
  if (calendar.primary) return false;
  if (writeCalendarId != null &&
      writeCalendarId.isNotEmpty &&
      calendar.id == writeCalendarId) {
    return true;
  }
  final normalized = calendar.summary.trim().toLowerCase();
  return normalized == 'proplan va focus' || normalized == 'proplan focus';
}

/// Formats a connected Google account label cleanly, hiding the backend
/// placeholder `'google_calendar_user'` behind [fallbackEmail] or friendly text.
String formatCalendarAccountLabel(
  String? accountRef, {
  String? fallbackEmail,
}) {
  final trimmed = accountRef?.trim() ?? '';
  if (trimmed.isNotEmpty && trimmed.toLowerCase() != 'google_calendar_user') {
    return trimmed;
  }
  final email = fallbackEmail?.trim() ?? '';
  if (email.isNotEmpty) return email;
  return 'Tài khoản Google đã liên kết';
}

/// Formats the backend `/calendar/connections/{id}/refresh` payload into a
/// concise user-facing feedback sentence.
String formatCalendarSyncSuccessMessage(Map<String, dynamic> result) {
  int? parseInt(Object? raw) {
    if (raw is num) return raw.toInt();
    if (raw is String) return int.tryParse(raw.trim());
    return null;
  }

  int? readInt(String key) {
    final direct = parseInt(result[key]);
    if (direct != null) return direct;
    final health = result['sync_health'];
    if (health is Map) {
      return parseInt(health[key]);
    }
    return null;
  }

  String? readStr(String key) {
    final direct = result[key];
    if (direct is String && direct.trim().isNotEmpty) return direct.trim();
    final health = result['sync_health'];
    if (health is Map &&
        health[key] is String &&
        (health[key] as String).trim().isNotEmpty) {
      return (health[key] as String).trim();
    }
    return null;
  }

  final status = readStr('status')?.toLowerCase();
  final lastError = readStr('last_error_code');
  final failed = readInt('failed_jobs');
  final hasBadStatus = status != null &&
      status != 'refreshed' &&
      status != 'ok' &&
      status != 'synced';
  if ((lastError != null && lastError.isNotEmpty) ||
      (failed != null && failed > 0) ||
      hasBadStatus) {
    if (failed != null && failed > 0) {
      return 'Đồng bộ Google Calendar gặp lỗi ($failed tác vụ chưa đẩy được).';
    }
    return 'Đồng bộ Google Calendar chưa hoàn tất — vui lòng kiểm tra lại kết nối.';
  }

  final linksDiverged = readInt('links_diverged');
  final linksDeletedExternally = readInt('links_deleted_externally');
  final issues = (linksDiverged ?? 0) + (linksDeletedExternally ?? 0);
  if (issues > 0) {
    return 'Đã kiểm tra lịch Google (phát hiện $issues phiên bị thay đổi hoặc xóa ngoài lịch).';
  }

  final enqueued = readInt('links_enqueued') ??
      readInt('enqueued_jobs') ??
      readInt('queued_jobs');
  if (enqueued != null && enqueued > 0) {
    return 'Đã gửi đồng bộ ($enqueued phiên đang chờ đẩy).';
  }

  final jobsProcessed = readInt('jobs_processed');
  if (jobsProcessed != null && jobsProcessed > 0) {
    return 'Đã đồng bộ Google Calendar ($jobsProcessed phiên).';
  }

  final synced = readInt('synced_links');
  if (synced != null && synced > 0) {
    return 'Đã đồng bộ Google Calendar ($synced phiên).';
  }

  final linksChecked = readInt('links_checked');
  if (linksChecked != null && linksChecked > 0) {
    return 'Đã kiểm tra $linksChecked phiên trên Google Calendar (không có thay đổi).';
  }

  if (jobsProcessed == 0 && (linksChecked == null || linksChecked == 0)) {
    return 'Lịch Google đã ở trạng thái mới nhất (không có phiên chờ đồng bộ).';
  }

  return 'Đã làm mới kết nối Google Calendar.';
}

/// Một lịch trong tài khoản Google (Lịch chính, Lịch học, ...).
class CalendarItem {
  const CalendarItem({
    required this.id,
    required this.summary,
    required this.primary,
    required this.accessRole,
    required this.selectedForRead,
    required this.selectedForWrite,
  });

  final String id;
  final String summary;
  final bool primary;
  final String accessRole;
  final bool selectedForRead;
  final bool selectedForWrite;

  /// Chỉ ghi được vào lịch mình sở hữu hoặc có quyền sửa.
  bool get canWrite => accessRole == 'owner' || accessRole == 'writer';

  factory CalendarItem.fromJson(Map<String, dynamic> json) => CalendarItem(
        id: json['id'] as String,
        summary: json['summary'] as String? ?? '(Không tên)',
        primary: json['primary'] as bool? ?? false,
        accessRole: json['access_role'] as String? ?? 'reader',
        selectedForRead: json['selected_for_read'] as bool? ?? false,
        selectedForWrite: json['selected_for_write'] as bool? ?? false,
      );
}

/// Một tài khoản Google đã kết nối với app.
class CalendarConnection {
  const CalendarConnection({
    required this.connectionId,
    required this.accountRef,
    required this.state,
    required this.readCalendarIds,
    required this.writeCalendarId,
    this.syncHealth,
  });

  final String connectionId;
  final String accountRef;
  final String state;
  final List<String> readCalendarIds;
  final String? writeCalendarId;
  final Map<String, dynamic>? syncHealth;

  factory CalendarConnection.fromJson(Map<String, dynamic> json) =>
      CalendarConnection(
        connectionId: json['connection_id'] as String,
        accountRef: json['account_ref'] as String? ?? '',
        state: json['connection_state'] as String? ?? 'unknown',
        readCalendarIds:
            List<String>.from(json['read_calendar_ids'] as List? ?? const []),
        writeCalendarId: json['write_calendar_id'] as String?,
        syncHealth: json['sync_health'] is Map
            ? Map<String, dynamic>.from(json['sync_health'] as Map)
            : null,
      );
}

/// Một sự kiện bận đọc từ Google (đã được Backend chuẩn hóa).
class CalendarBusyEvent {
  const CalendarBusyEvent({
    required this.googleCalendarId,
    required this.title,
    required this.startAt,
    required this.endAt,
  });

  final String googleCalendarId;
  final String? title;
  final DateTime startAt;
  final DateTime endAt;

  factory CalendarBusyEvent.fromJson(Map<String, dynamic> json) =>
      CalendarBusyEvent(
        googleCalendarId: json['google_calendar_id'] as String,
        title: json['title'] as String?,
        startAt: DateTime.parse(json['start_at'] as String).toLocal(),
        endAt: DateTime.parse(json['end_at'] as String).toLocal(),
      );
}

/// Một khung giờ rảnh gợi ý đọc từ Google Calendar (KHÔNG tự động áp dụng).
class CalendarFreeSlotSuggestion {
  const CalendarFreeSlotSuggestion({
    required this.start,
    required this.end,
    this.selection,
    this.source = 'google_calendar_suggestion',
    this.binding = false,
  });

  final DateTime start;
  final DateTime end;
  final String source;
  final bool binding;
  final CalendarSelection? selection;

  factory CalendarFreeSlotSuggestion.fromJson(Map<String, dynamic> json) {
    final rawStart = (json['start_at'] ?? json['start']) as String;
    final rawEnd = (json['end_at'] ?? json['end']) as String;
    return CalendarFreeSlotSuggestion(
      start: DateTime.parse(rawStart).toUtc(),
      end: DateTime.parse(rawEnd).toUtc(),
      selection: parseCalendarSelection(json['selection']),
      source: json['source'] as String? ?? 'google_calendar_suggestion',
      binding: json['binding'] as bool? ?? false,
    );
  }
}

enum CalendarFreeSlotSuggestionsStatus {
  ready,
  empty,
  notConnected,
  needsReconnect,
  error,
}

class CalendarFreeSlotSuggestionsResult {
  const CalendarFreeSlotSuggestionsResult({
    required this.status,
    this.suggestions = const [],
    this.message,
  });

  final CalendarFreeSlotSuggestionsStatus status;
  final List<CalendarFreeSlotSuggestion> suggestions;
  final String? message;
}

/// Computes non-binding free availability suggestions inside waking hours
/// (`dayStartHour..dayEndHour`) by subtracting [busyEvents] from
/// `[max(windowStart, now), windowEnd]`.
List<CalendarFreeSlotSuggestion> computeCalendarFreeSuggestions({
  required List<CalendarBusyEvent> busyEvents,
  required DateTime windowStart,
  required DateTime windowEnd,
  DateTime? now,
  int minSlotMinutes = 30,
  int dayStartHour = 8,
  int dayEndHour = 22,
  int maxSuggestions = 6,
}) {
  final winStartLocal = windowStart.toLocal();
  final winEndLocal = windowEnd.toLocal();
  final nowLocal = (now ?? DateTime.now()).toLocal();
  final rawEffective =
      winStartLocal.isAfter(nowLocal) ? winStartLocal : nowLocal;
  final baseStart = DateTime(
    rawEffective.year,
    rawEffective.month,
    rawEffective.day,
    rawEffective.hour,
    rawEffective.minute,
  );
  final hasSubMinute = rawEffective.second > 0 ||
      rawEffective.millisecond > 0 ||
      rawEffective.microsecond > 0;
  final rem = baseStart.minute % 5;
  final effectiveStart = (rem == 0 && !hasSubMinute)
      ? baseStart
      : baseStart.add(Duration(minutes: rem == 0 ? 5 : 5 - rem));

  if (!winEndLocal.isAfter(effectiveStart) || maxSuggestions <= 0) {
    return const [];
  }

  final busyLocal = [
    for (final b in busyEvents)
      if (b.endAt.isAfter(b.startAt))
        (start: b.startAt.toLocal(), end: b.endAt.toLocal()),
  ]..sort((a, b) => a.start.compareTo(b.start));

  final results = <CalendarFreeSlotSuggestion>[];
  var day = DateTime(
    effectiveStart.year,
    effectiveStart.month,
    effectiveStart.day,
  );
  final lastDay = DateTime(
    winEndLocal.year,
    winEndLocal.month,
    winEndLocal.day,
  );

  while (!day.isAfter(lastDay) && results.length < maxSuggestions) {
    final dayOpen = DateTime(day.year, day.month, day.day, dayStartHour);
    final dayClose = DateTime(day.year, day.month, day.day, dayEndHour);
    final winStart =
        effectiveStart.isAfter(dayOpen) ? effectiveStart : dayOpen;
    final winEnd = winEndLocal.isBefore(dayClose) ? winEndLocal : dayClose;

    if (winEnd.difference(winStart).inMinutes >= minSlotMinutes) {
      final clippedBusy = <({DateTime start, DateTime end})>[];
      for (final b in busyLocal) {
        if (!b.end.isAfter(winStart) || !b.start.isBefore(winEnd)) continue;
        final cs = b.start.isAfter(winStart) ? b.start : winStart;
        final ce = b.end.isBefore(winEnd) ? b.end : winEnd;
        if (!ce.isAfter(cs)) continue;
        if (clippedBusy.isEmpty || cs.isAfter(clippedBusy.last.end)) {
          clippedBusy.add((start: cs, end: ce));
        } else if (ce.isAfter(clippedBusy.last.end)) {
          clippedBusy[clippedBusy.length - 1] = (
            start: clippedBusy.last.start,
            end: ce,
          );
        }
      }

      var cursor = winStart;
      for (final b in clippedBusy) {
        if (b.start.difference(cursor).inMinutes >= minSlotMinutes) {
          results.add(
            CalendarFreeSlotSuggestion(
              start: cursor.toUtc(),
              end: b.start.toUtc(),
              binding: false,
            ),
          );
          if (results.length >= maxSuggestions) break;
        }
        if (b.end.isAfter(cursor)) cursor = b.end;
      }
      if (results.length < maxSuggestions &&
          winEnd.difference(cursor).inMinutes >= minSlotMinutes) {
        results.add(
          CalendarFreeSlotSuggestion(
            start: cursor.toUtc(),
            end: winEnd.toUtc(),
            binding: false,
          ),
        );
      }
    }
    day = day.add(const Duration(days: 1));
  }

  return List.unmodifiable(results.take(math.max(0, maxSuggestions)));
}

class CalendarApi {
  CalendarApi({ApiClient? client}) : _api = client ?? ApiClient();

  final ApiClient _api;

  /// Deep link Backend redirect về sau khi user cấp quyền xong.
  static const String returnTarget = 'proplan://calendar/connected';

  /// Mã lỗi Backend khi không đọc được lịch đã chọn (thu hồi quyền, mất mạng).
  static const String calendarUnavailableCode = 'CALENDAR_UNAVAILABLE';

  static const String manualFallbackReason =
      'Không đọc được Google Calendar; user chọn xếp theo giờ rảnh nhập tay.';

  /// B1: xin URL trang đồng ý của Google. App mở URL này bằng trình duyệt.
  Future<Uri> startAuthorization() async {
    final data = await _api.postData(
      '/calendar/authorizations',
      data: {'device_id': 'android'},
    );
    return Uri.parse(data['auth_url'] as String);
  }

  /// Các tài khoản đã kết nối (rỗng = chưa kết nối).
  Future<List<CalendarConnection>> listConnections() async {
    final items = await _getList('/calendar/connections');
    return items.map(CalendarConnection.fromJson).toList();
  }

  /// B2: danh sách lịch trong tài khoản để user chọn.
  Future<List<CalendarItem>> listCalendars(String connectionId) async {
    final data =
        await _api.getData('/calendar/connections/$connectionId/calendars');
    final items = data['items'] as List? ?? const [];
    return items
        .map((e) => CalendarItem.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// B3: lưu lựa chọn lịch đọc giờ bận + lịch ghi phiên.
  /// Backend bắt 2 bước (xem trước → xác nhận) để không đổi cấu hình nhầm.
  Future<CalendarConnection> saveSelection({
    required String connectionId,
    required List<String> readCalendarIds,
    String? writeCalendarId,
  }) async {
    final preview = await _api.postData(
      '/calendar/connections/$connectionId/configuration-previews',
      data: {
        'read_calendar_ids': readCalendarIds,
        'write_calendar_id': writeCalendarId,
      },
    );
    final confirmed = await _api.postData(
      '/calendar/configuration-previews/${preview['preview_id']}/confirm',
      data: {
        if (preview['preview_revision'] case final int revision)
          'expected_preview_revision': revision,
      },
    );
    return CalendarConnection.fromJson(confirmed);
  }

  /// B4: đọc sự kiện bận của 1 lịch trong khoảng [from, to).
  Future<List<CalendarBusyEvent>> listBusyEvents({
    required String connectionId,
    required String googleCalendarId,
    required DateTime from,
    required DateTime to,
  }) async {
    final items = await _getList(
      '/calendar/connections/$connectionId/events',
      queryParameters: {
        'google_calendar_id': googleCalendarId,
        // Gửi UTC có hậu tố Z để Backend không phải đoán múi giờ.
        'from': from.toUtc().toIso8601String(),
        'to': to.toUtc().toIso8601String(),
      },
    );
    return items.map(CalendarBusyEvent.fromJson).toList();
  }

  /// Tải danh sách khung giờ rảnh GỢI Ý từ Google Calendar (không tự áp dụng).
  /// Ưu tiên endpoint Backend #98 `/free-slot-suggestions`; nếu Backend chưa
  /// hỗ trợ (404/405), fallback tính từ `/events` trong khoảng tối đa 30 ngày.
  Future<List<CalendarFreeSlotSuggestion>> loadFreeSlotSuggestions({
    required DateTime windowStart,
    required DateTime windowEnd,
    int minSlotMinutes = 30,
    int maxSuggestions = 6,
  }) async {
    final maxWindowEnd = windowStart.add(const Duration(days: 30));
    final effectiveEnd =
        windowEnd.isAfter(maxWindowEnd) ? maxWindowEnd : windowEnd;
    if (!effectiveEnd.isAfter(windowStart)) return const [];

    try {
      final connections = await listConnections();
      final active = connections
          .where(
            (c) =>
                c.state != 'disconnected' &&
                c.state != 'needs_reconnect' &&
                c.readCalendarIds.isNotEmpty,
          )
          .toList();
      if (active.isEmpty) return const [];

      final primaryConn = active.first;
      try {
        final response = await _api.dio.get<Map<String, dynamic>>(
          '/calendar/connections/${Uri.encodeComponent(primaryConn.connectionId)}/free-slot-suggestions',
          queryParameters: {
            'window_start': windowStart.toUtc().toIso8601String(),
            'window_end': effectiveEnd.toUtc().toIso8601String(),
            'min_slot_minutes': minSlotMinutes.clamp(5, 720),
            'timezone': 'Asia/Ho_Chi_Minh',
          },
        );
        final rawData = response.data?['data'];
        final rawItems = rawData is List
            ? rawData
            : (rawData is Map
                ? (rawData['slots'] ??
                        rawData['items'] ??
                        rawData['suggestions'])
                    as List?
                : null);
        if (rawItems != null) {
          return rawItems
              .whereType<Map>()
              .map(
                (e) => CalendarFreeSlotSuggestion.fromJson(
                  Map<String, dynamic>.from(e),
                ),
              )
              .take(maxSuggestions)
              .toList(growable: false);
        }
      } on DioException catch (error) {
        final status = error.response?.statusCode;
        if (status != 404 && status != 405) rethrow;
      }

      final busy = <CalendarBusyEvent>[];
      for (final conn in active) {
        for (final calId in conn.readCalendarIds) {
          busy.addAll(
            await listBusyEvents(
              connectionId: conn.connectionId,
              googleCalendarId: calId,
              from: windowStart,
              to: effectiveEnd,
            ),
          );
        }
      }
      return computeCalendarFreeSuggestions(
        busyEvents: busy,
        windowStart: windowStart,
        windowEnd: effectiveEnd,
        minSlotMinutes: minSlotMinutes,
        maxSuggestions: maxSuggestions,
      );
    } catch (_) {
      return const [];
    }
  }

  /// Tải danh sách khung giờ rảnh gợi ý từ Google Calendar kèm trạng thái rõ ràng
  /// (dùng cho màn UF6 Mở thêm giờ rảnh: ready / empty / notConnected / needsReconnect / error).
  /// Không tự động lưu hay áp dụng gợi ý nào.
  Future<CalendarFreeSlotSuggestionsResult> fetchFreeSlotSuggestionsWithStatus({
    required DateTime windowStart,
    required DateTime windowEnd,
    int minSlotMinutes = 30,
    int maxSuggestions = 12,
    List<({DateTime start, DateTime end})> confirmedBusy = const [],
  }) async {
    final maxWindowEnd = windowStart.add(const Duration(days: 30));
    final effectiveEnd =
        windowEnd.isAfter(maxWindowEnd) ? maxWindowEnd : windowEnd;
    if (!effectiveEnd.isAfter(windowStart)) {
      return const CalendarFreeSlotSuggestionsResult(
        status: CalendarFreeSlotSuggestionsStatus.empty,
        message: 'Hạn chót đã qua nên chưa có khung gợi ý mới.',
      );
    }

    bool isAuthError(Object error) {
      if (error is ApiException) {
        return error.statusCode == 401 ||
            error.statusCode == 403 ||
            error.code == calendarUnavailableCode ||
            error.code == 'CALENDAR_AUTH_ERROR' ||
            error.code == 'CALENDAR_RECONNECT_REQUIRED';
      }
      if (error is DioException) {
        final status = error.response?.statusCode;
        final errMap = error.response?.data is Map
            ? (error.response!.data as Map)['error'] as Map?
            : null;
        final code = errMap?['code'] as String?;
        return status == 401 ||
            status == 403 ||
            code == calendarUnavailableCode ||
            code == 'CALENDAR_AUTH_ERROR' ||
            code == 'CALENDAR_RECONNECT_REQUIRED';
      }
      return false;
    }

    final List<CalendarConnection> connections;
    try {
      connections = await listConnections();
    } catch (error) {
      if (isAuthError(error)) {
        return const CalendarFreeSlotSuggestionsResult(
          status: CalendarFreeSlotSuggestionsStatus.needsReconnect,
          message:
              'Google Calendar cần cấp lại quyền đọc lịch. Bạn vẫn có thể nhập giờ rảnh thủ công bên dưới.',
        );
      }
      return const CalendarFreeSlotSuggestionsResult(
        status: CalendarFreeSlotSuggestionsStatus.error,
        message:
            'Không tải được gợi ý Google Calendar lúc này. Bạn vẫn có thể nhập giờ rảnh thủ công bên dưới.',
      );
    }

    final active = connections
        .where(
          (c) =>
              c.state != 'disconnected' &&
              c.state != 'needs_reconnect' &&
              c.readCalendarIds.isNotEmpty,
        )
        .toList();
    if (active.isEmpty) {
      final hasReconnect = connections.any((c) => c.state == 'needs_reconnect');
      if (hasReconnect) {
        return const CalendarFreeSlotSuggestionsResult(
          status: CalendarFreeSlotSuggestionsStatus.needsReconnect,
          message:
              'Google Calendar cần kết nối lại để đọc giờ bận. Bạn vẫn có thể nhập giờ rảnh thủ công bên dưới.',
        );
      }
      return const CalendarFreeSlotSuggestionsResult(
        status: CalendarFreeSlotSuggestionsStatus.notConnected,
        message:
            'Chưa kết nối hoặc chưa chọn lịch Google để đọc giờ bận. Bạn vẫn có thể nhập giờ rảnh thủ công bên dưới.',
      );
    }

    final primaryConn = active.first;
    try {
      final response = await _api.dio.get<Map<String, dynamic>>(
        '/calendar/connections/${Uri.encodeComponent(primaryConn.connectionId)}/free-slot-suggestions',
        queryParameters: {
          'window_start': windowStart.toUtc().toIso8601String(),
          'window_end': effectiveEnd.toUtc().toIso8601String(),
          'min_slot_minutes': minSlotMinutes.clamp(5, 720),
          'timezone': 'Asia/Ho_Chi_Minh',
        },
      );
      final rawData = response.data?['data'];
      final rawItems = rawData is List
          ? rawData
          : (rawData is Map
              ? (rawData['slots'] ??
                      rawData['items'] ??
                      rawData['suggestions'])
                  as List?
              : null);
      if (rawItems != null) {
        final items = rawItems
            .whereType<Map>()
            .map(
              (e) => CalendarFreeSlotSuggestion.fromJson(
                Map<String, dynamic>.from(e),
              ),
            )
            .take(maxSuggestions)
            .toList(growable: false);
        if (items.isEmpty) {
          return const CalendarFreeSlotSuggestionsResult(
            status: CalendarFreeSlotSuggestionsStatus.empty,
            message:
                'Chưa có khe rảnh trống phù hợp trên Google Calendar trước hạn chót. Bạn có thể tự chọn khung giờ bên dưới.',
          );
        }
        return CalendarFreeSlotSuggestionsResult(
          status: CalendarFreeSlotSuggestionsStatus.ready,
          suggestions: items,
        );
      }
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      if (status != 404 && status != 405) {
        if (isAuthError(error)) {
          return const CalendarFreeSlotSuggestionsResult(
            status: CalendarFreeSlotSuggestionsStatus.needsReconnect,
            message:
                'Quyền đọc Google Calendar đã hết hạn hoặc bị từ chối. Kết nối lại hoặc tự chọn giờ rảnh bên dưới.',
          );
        }
        return const CalendarFreeSlotSuggestionsResult(
          status: CalendarFreeSlotSuggestionsStatus.error,
          message:
              'Không tải được gợi ý từ Google Calendar. Thử lại hoặc tự nhập giờ rảnh bên dưới.',
        );
      }
    } catch (error) {
      if (isAuthError(error)) {
        return const CalendarFreeSlotSuggestionsResult(
          status: CalendarFreeSlotSuggestionsStatus.needsReconnect,
          message:
              'Quyền đọc Google Calendar đã hết hạn hoặc bị từ chối. Kết nối lại hoặc tự chọn giờ rảnh bên dưới.',
        );
      }
      return const CalendarFreeSlotSuggestionsResult(
        status: CalendarFreeSlotSuggestionsStatus.error,
        message:
            'Không tải được gợi ý từ Google Calendar. Thử lại hoặc tự nhập giờ rảnh bên dưới.',
      );
    }

    try {
      final busy = <CalendarBusyEvent>[
        for (final item in confirmedBusy)
          CalendarBusyEvent(
            googleCalendarId: 'proplan_confirmed',
            title: 'Phiên đã chốt',
            startAt: item.start.toLocal(),
            endAt: item.end.toLocal(),
          ),
      ];
      for (final conn in active) {
        for (final calId in conn.readCalendarIds) {
          busy.addAll(
            await listBusyEvents(
              connectionId: conn.connectionId,
              googleCalendarId: calId,
              from: windowStart,
              to: effectiveEnd,
            ),
          );
        }
      }
      final items = computeCalendarFreeSuggestions(
        busyEvents: busy,
        windowStart: windowStart,
        windowEnd: effectiveEnd,
        minSlotMinutes: minSlotMinutes,
        maxSuggestions: maxSuggestions,
      );
      if (items.isEmpty) {
        return const CalendarFreeSlotSuggestionsResult(
          status: CalendarFreeSlotSuggestionsStatus.empty,
          message:
              'Chưa có khe rảnh trống phù hợp trên Google Calendar trước hạn chót. Bạn có thể tự chọn khung giờ bên dưới.',
        );
      }
      return CalendarFreeSlotSuggestionsResult(
        status: CalendarFreeSlotSuggestionsStatus.ready,
        suggestions: items,
      );
    } catch (error) {
      if (isAuthError(error)) {
        return const CalendarFreeSlotSuggestionsResult(
          status: CalendarFreeSlotSuggestionsStatus.needsReconnect,
          message:
              'Quyền đọc Google Calendar đã hết hạn hoặc bị từ chối. Kết nối lại hoặc tự chọn giờ rảnh bên dưới.',
        );
      }
      return const CalendarFreeSlotSuggestionsResult(
        status: CalendarFreeSlotSuggestionsStatus.error,
        message:
            'Không tải được gợi ý từ Google Calendar. Thử lại hoặc tự nhập giờ rảnh bên dưới.',
      );
    }
  }

  /// Ngắt kết nối: Backend thôi đọc/ghi lịch của tài khoản này. Kết nối lại
  /// bằng [startAuthorization] như lần đầu.
  Future<void> disconnect(String connectionId) async {
    await _api.postData(
      '/calendar/connections/$connectionId/disconnect',
      data: const {},
    );
  }

  /// Kích hoạt đồng bộ và xử lý sync jobs cho một kết nối lịch.
  Future<Map<String, dynamic>> refreshConnection(
    String connectionId, {
    DateTime? from,
    DateTime? to,
    int? expectedConnectionRevision,
  }) =>
      _api.postData(
        '/calendar/connections/${Uri.encodeComponent(connectionId)}/refresh',
        data: {
          if (from != null) 'from_at': from.toUtc().toIso8601String(),
          if (to != null) 'to_at': to.toUtc().toIso8601String(),
          if (expectedConnectionRevision != null)
            'expected_connection_revision': expectedConnectionRevision,
        },
        idempotent: false,
      );

  Future<Map<String, dynamic>> getSyncJob(String jobId) =>
      _api.getData('/calendar/sync-jobs/${Uri.encodeComponent(jobId)}');

  Future<Map<String, dynamic>> retrySyncJob(
    String jobId, {
    int? expectedJobRevision,
  }) =>
      _api.postData(
        '/calendar/sync-jobs/${Uri.encodeComponent(jobId)}/retry',
        data: {
          if (expectedJobRevision != null)
            'expected_job_revision': expectedJobRevision,
        },
        idempotent: false,
      );

  Future<CalendarSyncRetryResult> retrySyncJobWithHandling(
    String jobId, {
    int? expectedJobRevision,
  }) =>
      executeCalendarSyncRetryWithHandling(
        retryCall: () =>
            retrySyncJob(jobId, expectedJobRevision: expectedJobRevision),
        reloadCall: () => getSyncJob(jobId),
      );

  /// UF2: chụp lịch bận của các lịch đã chọn cho một Draft, để thuật toán
  /// Python loại các khe bận khi xếp phiên.
  ///
  /// Trả về null khi user chưa chọn lịch đọc nào → Backend xếp theo giờ rảnh
  /// nhập tay như cũ. Lỗi đọc lịch ném [ApiException] với code
  /// [calendarUnavailableCode] (KHÔNG coi là "rảnh").
  ///
  /// [useManualAvailability] = true khi user đã bấm "Xếp theo giờ rảnh nhập
  /// tay" sau lỗi đọc lịch: mọi nguồn được gửi kèm trong `excluded_sources`
  /// cùng lý do và thời điểm user xác nhận, Backend xếp theo giờ rảnh đã nhập.
  Future<Map<String, dynamic>?> createPlanningContextForDraft({
    required String draftId,
    required int summaryRevision,
    required DateTime from,
    required DateTime to,
    bool useManualAvailability = false,
  }) async {
    final sources = [
      for (final connection in await listConnections())
        // needs_reconnect (quyền bị thu hồi/hết hạn) vẫn là nguồn đã chọn:
        // gửi lên để Backend báo lỗi rõ thay vì âm thầm coi là rảnh.
        if (connection.state != 'disconnected')
          for (final calendarId in connection.readCalendarIds)
            {
              'connection_id': connection.connectionId,
              'google_calendar_id': calendarId,
            },
    ];
    if (sources.isEmpty) return null;
    final confirmedAt = DateTime.now().toUtc().toIso8601String();
    final context = await _api.postData(
      '/planning-contexts',
      data: {
        'source_draft_id': draftId,
        'expected_summary_revision': summaryRevision,
        'from': from.toUtc().toIso8601String(),
        'to': to.toUtc().toIso8601String(),
        'selected_calendar_sources': sources,
        if (useManualAvailability)
          'excluded_sources': [
            for (final source in sources)
              {
                ...source,
                'reason': manualFallbackReason,
                'user_confirmed_at': confirmedAt,
              },
          ],
      },
    );
    return {
      'context_id': context['context_id'] as String,
      'revision': context['revision'] as int,
    };
  }

  /// ApiClient.getData chỉ nhận `data` là Map; vài endpoint trả `data` là List.
  Future<List<Map<String, dynamic>>> _getList(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) async {
    try {
      final response = await _api.dio.get<Map<String, dynamic>>(
        path,
        queryParameters: queryParameters,
      );
      final data = response.data?['data'];
      if (data is! List) {
        throw const ApiException('Backend trả về dữ liệu không đúng envelope.');
      }
      return data.cast<Map<String, dynamic>>();
    } on DioException catch (error) {
      throw ApiException.fromDio(error);
    }
  }
}
