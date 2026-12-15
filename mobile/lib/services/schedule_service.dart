import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../core/api_client.dart';

class ScheduleService {
  ScheduleService(this._api);

  final ApiClient _api;
  static const _storage = FlutterSecureStorage();
  bool usedCache = false;

  // GET /schedule vẫn giữ lịch sử sau khi xóa việc. Chỉ ẩn các phiên
  // đã xác định thuộc việc vừa được server xác nhận xóa trên máy này.
  static String _removedKey(String owner) => 'proplan.calendar.removed.$owner';

  static Future<Set<String>> _removed(String owner) async {
    final value = await _storage.read(key: _removedKey(owner));
    if (value == null) return {};
    return (jsonDecode(value) as List).whereType<String>().toSet();
  }

  static Future<void> recordDeletedSessions(
      String? owner, Iterable<String> sessionIds) async {
    if (owner == null || sessionIds.isEmpty) return;
    try {
      final ids = await _removed(owner);
      ids.addAll(sessionIds.where((id) => id.isNotEmpty));
      await _storage.write(key: _removedKey(owner), value: jsonEncode(ids.toList()));
    } catch (_) {
      // Không báo xóa thất bại khi chỉ có bộ nhớ cục bộ không sẵn sàng.
    }
  }

  Future<List<Map<String, dynamic>>> loadCalendarMonth(
      DateTime from, DateTime to) async {
    usedCache = false;
    final owner = _api.ownerId;
    final key = 'proplan.calendar.$owner.${from.year}.${from.month}';
    var hidden = <String>{};
    if (owner != null) {
      try {
        hidden = await _removed(owner);
      } catch (_) {}
    }
    try {
      final items = await loadSessions(from, to, includeTitles: true);
      items.removeWhere((row) => hidden.contains(row['session_id']));
      if (owner != null && owner == _api.ownerId) {
        try {
          await _storage.write(key: key, value: jsonEncode(items));
        } catch (_) {}
      }
      return items;
    } on ApiException catch (error) {
      if (owner == null || owner != _api.ownerId || error.statusCode != null)
        rethrow;
      final cached = await _storage.read(key: key);
      if (cached == null || owner != _api.ownerId) rethrow;
      usedCache = true;
      return (jsonDecode(cached) as List)
          .whereType<Map<String, dynamic>>()
          .where((row) => !hidden.contains(row['session_id']))
          .toList();
    }
  }

  Future<List<Map<String, dynamic>>> loadSessions(
    DateTime from,
    DateTime to, {
    bool includeTitles = false,
  }) async {
    final sessions = await _loadPages('/schedule', {
      'from': from.toUtc().toIso8601String(),
      'to': to.toUtc().toIso8601String(),
    });
    if (!includeTitles || sessions.isEmpty) return sessions;

    final steps = <String, Map<String, dynamic>>{};
    final lastSessionIds = <Object?>{};
    const activeStatuses = {'scheduled', 'in_progress'};
    try {
      for (final task in await _loadPages('/tasks', const {})) {
        for (final step in (task['steps'] as List? ?? const [])
            .whereType<Map<String, dynamic>>()) {
          final stepId = step['step_id'] as String?;
          if (stepId == null) continue;
          final time = task['time_constraint'] as Map?;
          final hasUnscheduledWork = step['has_unscheduled_work'] == true;
          final rawTaskSessions = (task['sessions'] as List? ?? const [])
              .whereType<Map<String, dynamic>>()
              .where((session) =>
                  session['step_id'] == stepId &&
                  activeStatuses.contains(session['status']))
              .toList()
            ..sort((a, b) => DateTime.parse(a['scheduled_start'] as String)
                .compareTo(DateTime.parse(b['scheduled_start'] as String)));
          final remaining = rawTaskSessions.isNotEmpty
              ? rawTaskSessions
              : (sessions
                      .where((session) =>
                          session['step_id'] == stepId &&
                          activeStatuses.contains(session['status']))
                      .toList()
                    ..sort((a, b) =>
                        DateTime.parse(a['scheduled_start'] as String).compareTo(
                            DateTime.parse(b['scheduled_start'] as String))));
          if (remaining.isNotEmpty && !hasUnscheduledWork) {
            lastSessionIds.add(remaining.last['session_id']);
          }
          steps[stepId] = {
            'task_id': task['task_id'],
            'task_revision': task['revision'],
            if (task['source_revisions'] is Map)
              'source_revisions': task['source_revisions'],
            'step_title': step['title'],
            'task_title': task['title'],
            'expected_output': step['expected_output'],
            'deadline': time?['deadline_at'] ?? time?['finish_by_at'],
          };
        }
      }
    } on ApiException {
      // The calendar is usable even if titles cannot be loaded.
    }
    return [
      for (final session in sessions)
        {
          ...?steps[session['step_id']],
          ...session,
          'is_last_session_of_step': session['is_last_session_of_step'] is bool
              ? session['is_last_session_of_step']
              : lastSessionIds.contains(session['session_id']),
        },
    ];
  }

  Future<List<Map<String, dynamic>>> _loadPages(
    String path,
    Map<String, dynamic> query,
  ) async {
    final items = <Map<String, dynamic>>[];
    final visited = <String>{};
    String? cursor;
    do {
      final page = await _api.getData(path, queryParameters: {
        ...query,
        'limit': 100,
        if (cursor != null) 'cursor': cursor,
      });
      items.addAll((page['items'] as List? ?? const [])
          .whereType<Map<String, dynamic>>());
      cursor = page['next_cursor'] as String?;
      if (cursor != null && !visited.add(cursor)) {
        throw const ApiException('Máy chủ trả con trỏ bị lặp.');
      }
    } while (cursor != null);
    return items;
  }
}

/// Thông tin một phiên đã chốt bị trùng với khung giờ rảnh vừa chọn (Issue #62).
class ScheduledSlotConflict {
  const ScheduledSlotConflict({
    required this.sessionId,
    required this.sessionTitle,
    required this.start,
    required this.end,
  });

  final String sessionId;
  final String sessionTitle;
  final DateTime start;
  final DateTime end;
}

String _hhmmConflict(DateTime dt) {
  final local = dt.toLocal();
  final h = local.hour.toString().padLeft(2, '0');
  final m = local.minute.toString().padLeft(2, '0');
  return '$h:$m';
}

/// Tìm các phiên đã chốt đang trùng khoảng thời gian [slotStart, slotEnd].
List<ScheduledSlotConflict> findOverlappingScheduledSessions(
  DateTime slotStart,
  DateTime slotEnd,
  Iterable<Map<String, dynamic>> sessions, {
  Set<String> excludeSessionIds = const {},
  String? excludeTaskId,
}) {
  final sStart = slotStart.toLocal();
  final sEnd = slotEnd.toLocal();
  if (!sEnd.isAfter(sStart)) return const [];
  const activeStatuses = {'scheduled', 'active', 'in_progress'};
  final seen = <String>{};
  final conflicts = <ScheduledSlotConflict>[];
  for (final row in sessions) {
    final status = (row['status'] as String? ?? 'scheduled').toLowerCase();
    if (!activeStatuses.contains(status)) continue;
    final taskId = row['task_id']?.toString();
    if (excludeTaskId != null && taskId == excludeTaskId) continue;
    final sessionId = row['session_id']?.toString() ?? '';
    if (sessionId.isNotEmpty && excludeSessionIds.contains(sessionId)) continue;
    final start =
        DateTime.tryParse(row['scheduled_start'] as String? ?? '')?.toLocal();
    final end =
        DateTime.tryParse(row['scheduled_end'] as String? ?? '')?.toLocal();
    if (start == null || end == null || !end.isAfter(start)) continue;
    if (!(start.isBefore(sEnd) && end.isAfter(sStart))) continue;
    final rawTitle = (row['step_title'] ?? row['task_title'])?.toString().trim();
    final title = (rawTitle != null && rawTitle.isNotEmpty)
        ? rawTitle
        : 'Phiên đã chốt';
    final dedupeKey = sessionId.isNotEmpty
        ? sessionId
        : '$title|${start.toIso8601String()}|${end.toIso8601String()}';
    if (!seen.add(dedupeKey)) continue;
    conflicts.add(
      ScheduledSlotConflict(
        sessionId: dedupeKey,
        sessionTitle: title,
        start: start,
        end: end,
      ),
    );
  }
  conflicts.sort((a, b) => a.start.compareTo(b.start));
  return conflicts;
}

/// Dòng cảnh báo nhỏ gọn dưới khung giờ rảnh bị trùng (không pop-up).
String formatScheduledConflictNotice(List<ScheduledSlotConflict> conflicts) {
  if (conflicts.isEmpty) return '';
  final first = conflicts.first;
  final range = '${_hhmmConflict(first.start)}–${_hhmmConflict(first.end)}';
  if (conflicts.length == 1) {
    return "Khung này trùng phiên '${first.sessionTitle}' $range — Melbel chỉ xếp vào phần còn trống.";
  }
  return "Khung này trùng ${conflicts.length} phiên (vd. '${first.sessionTitle}' $range) — Melbel chỉ xếp vào phần còn trống.";
}

/// Giải thích ở card "Phần chưa có lịch" khi bước chưa xếp đủ do trùng phiên cũ.
String formatCandidateConflictReason(List<ScheduledSlotConflict> conflicts) {
  if (conflicts.isEmpty) return '';
  final seen = <String>{};
  final unique = <ScheduledSlotConflict>[];
  for (final c in conflicts) {
    if (seen.add(c.sessionId)) unique.add(c);
  }
  final preview = unique
      .take(2)
      .map((c) => "'${c.sessionTitle}' (${_hhmmConflict(c.start)}–${_hhmmConflict(c.end)})")
      .join(', ');
  final extra = unique.length > 2 ? ' và ${unique.length - 2} phiên khác' : '';
  return 'Lý do: khung giờ rảnh trùng phiên $preview$extra đã chốt — Melbel giữ nguyên việc cũ và chỉ xếp vào phần trống.';
}
