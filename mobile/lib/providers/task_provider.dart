import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../core/api_client.dart';
import '../models/planning_models.dart';
import '../models/task_model.dart';
import '../services/calendar_api.dart';
import '../services/planning_api.dart';

bool isReviewRequiredIssue(JsonMap issue) {
  final code = issue['code'];
  return code is String && code.endsWith('_REVIEW_REQUIRED');
}

bool isAvailabilityClarificationIssue(JsonMap issue) {
  final rawCode = (issue['code'] as String?)?.trim() ?? '';
  final rawPath = (issue['field_path'] as String?)?.trim().toLowerCase() ?? '';
  final isAvailFieldPath = const {
        'availability',
        'availability_ref',
        'summary.availability',
        'structured_free_windows',
        'free_time_slots',
      }.contains(rawPath) ||
      rawPath.startsWith('availability.') ||
      rawPath.startsWith('availability[') ||
      rawPath.startsWith('summary.availability.') ||
      rawPath.startsWith('summary.availability[') ||
      rawPath.startsWith('structured_free_windows.') ||
      rawPath.startsWith('structured_free_windows[') ||
      rawPath.startsWith('free_time_slots.') ||
      rawPath.startsWith('free_time_slots[');
  if (isAvailFieldPath) return true;
  if (const {
    'AI_AVAILABILITY_REVIEW_REQUIRED',
    'AI_AVAILABILITY_INCOMPLETE',
    'MISSING_AVAILABILITY',
    'AI_MISSING_AVAILABILITY',
    'AI_MISSING_FREE_TIME',
    'AI_AMBIGUOUS_FREE_TIME',
    'AI_AMBIGUOUS_AVAILABILITY',
    'AI_EMPTY_AVAILABILITY',
    'AI_MISSING_TIME_WINDOW',
    'AI_AMBIGUOUS_TIME_WINDOW',
    'AI_INCOMPLETE_TIME_WINDOW',
  }.contains(rawCode)) {
    return true;
  }
  if (rawCode == 'AI_AMBIGUOUS_TIME' &&
      rawPath != 'time_constraint' &&
      !rawPath.startsWith('time_constraint.')) {
    final text =
        '${issue['message'] ?? ''} ${issue['question'] ?? ''}'.toLowerCase();
    return text.contains('giờ rảnh') ||
        text.contains('thời gian rảnh') ||
        text.contains('khung giờ') ||
        text.contains('rảnh');
  }
  return false;
}

final RegExp _keepCurrentAvailabilityPattern = RegExp(
  r'(?:^|[\s,;.(])(?:'
  r'giữ\s+(?:nguyên|như\s+cũ|hiện\s+tại|(?:cái|giờ|lịch|khung)\s+cũ'
  r'|lại(?:\s+(?:cái|giá\s+trị|mức|bản))?(?:\s+(?:cũ|hiện\s+tại)|(?=$|[\s.!?,;\n)]))'
  r'|giá\s+trị\s+(?:cũ|hiện\s+tại)'
  r'|(?:lại\s+)?(?:giờ\s+rảnh|thời\s+gian\s+rảnh|lịch\s+rảnh|khung\s+giờ)(?:\s+(?:cũ|hiện\s+tại))?)'
  r'|để\s+(?:nguyên|như\s+cũ)'
  r'|(?:không|khỏi|thôi|đừng)\s+(?:(?:cần|muốn)\s+)?(?:đổi|sửa|chỉnh|cập\s+nhật|thay(?:\s+đổi)?)(?:\s+(?:nữa|lại|thêm))?'
  r')(?=$|[\s.!?,;\n)])',
  caseSensitive: false,
);

final RegExp _explicitClockTimeHintPattern = RegExp(
  r'\d{1,2}\s*(?::\d{2}|h|giờ)',
  caseSensitive: false,
);

final RegExp _unrelatedReviewFieldPattern = RegExp(
  r'(?:^|[\s,;.(])(?:tiêu\s+đề|nội\s+dung|mô\s+tả|mục\s+tiêu|phạm\s+vi|đầu\s+ra|thời\s+gian(?!\s+rảnh)|hạn(?:\s+chót)?|deadline|title|scope)(?=$|[\s.!?,;\n)])',
  caseSensitive: false,
);

bool isKeepCurrentAvailabilityAnswer(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return false;
  if (_explicitClockTimeHintPattern.hasMatch(trimmed)) return false;
  if (_unrelatedReviewFieldPattern.hasMatch(trimmed)) return false;
  return _keepCurrentAvailabilityPattern.hasMatch(trimmed);
}

class AvailabilitySlot {
  const AvailabilitySlot(
      {required this.start, required this.end, this.selection});
  final CalendarSelection? selection;

  final DateTime start;
  final DateTime end;

  String get label {
    final localStart = _inVietnam(start);
    final localEnd = _inVietnam(end);
    if (localStart.year != localEnd.year ||
        localStart.month != localEnd.month ||
        localStart.day != localEnd.day) {
      return '${_dayLabel(localStart)}, ${_time(localStart)} – ${_dayLabel(localEnd)}, ${_time(localEnd)}';
    }
    return '${_dayLabel(localStart)}, ${_time(localStart)}–${_time(localEnd)}';
  }

  static DateTime _inVietnam(DateTime value) =>
      value.toUtc().add(const Duration(hours: 7));

  static String _dayLabel(DateTime value) {
    final today = _inVietnam(DateTime.now());
    final date = DateTime(value.year, value.month, value.day);
    final todayDate = DateTime(today.year, today.month, today.day);
    if (date == todayDate) return 'Hôm nay';
    if (date == todayDate.add(const Duration(days: 1))) return 'Ngày mai';
    return value.day.toString().padLeft(2, '0') +
        '/' +
        value.month.toString().padLeft(2, '0');
  }

  static String _time(DateTime value) =>
      value.hour.toString().padLeft(2, '0') +
      ':' +
      value.minute.toString().padLeft(2, '0');
}

class DeadlineOption {
  const DeadlineOption({required this.label, required this.value});

  final String label;
  final DateTime value;
}

class TaskProvider extends ChangeNotifier {
  final String _storageKey;
  static const _storage = FlutterSecureStorage();

  TaskProvider(
      {PlanningApi? planningApi, String? ownerId, CalendarApi? calendarApi})
      : _storageKey = ownerId == null
            ? 'proplan.uf1.current_draft.v1'
            : 'proplan.uf1.current_draft.v1.$ownerId',
        _planningApi = planningApi ?? PlanningApi(ownerId: ownerId),
        _calendarApi = calendarApi ?? CalendarApi();

  final PlanningApi _planningApi;
  final CalendarApi _calendarApi;

  String _title = '';
  String _rawInputText = '';
  String _entrySource = 'text';
  bool _isVoiceLowConfidence = false;
  String _scope = '';
  DateTime? _deadline;
  DateTime? _preferredDay;
  List<AvailabilitySlot> _availabilitySlots = const [];
  List<AvailabilitySlot> _previousClearedSlots = const [];
  bool _draftSaved = false;
  bool _confirmed = false;
  bool _availabilityCleared = false;
  String _voiceQuestion = '';
  String? _decompositionChoice;
  bool _planLocked = false;
  bool _planSavedForLater = false;
  PlanningDraftModel? _draft;
  PlanCandidateModel? _candidate;
  TaskModel? _confirmedTask;
  bool _needsFeasibilityRecheck = false;
  String? _calendarSyncState;
  int? _confirmedScheduleRevision;
  bool get canRefreshCalendarSync =>
      _confirmedScheduleRevision != null &&
      (_confirmedTask?.sessions.isNotEmpty ?? false) &&
      _calendarSyncState == 'pending';
  String? get calendarSyncState => _calendarSyncState;
  bool _isApiBusy = false;
  String? _apiError;
  String? _clientDraftId;
  String? _clientDraftFingerprint;
  int _editRevision = 0;
  int _operationSerial = 0;
  int? _activeOperation;
  bool _disposed = false;
  Future<void> _storageTail = Future.value();

  String get title => _title;
  String get inputText => _rawInputText.isEmpty ? _title : _rawInputText;
  bool get isVoiceLowConfidence => _isVoiceLowConfidence;
  String get scope => _scope;
  DateTime? get deadline => _deadline;
  DateTime? get preferredDay => _preferredDay;
  AvailabilitySlot? get availability =>
      _availabilitySlots.isEmpty ? null : _availabilitySlots.first;
  List<AvailabilitySlot> get availabilitySlots =>
      List.unmodifiable(_availabilitySlots);

  /// Khung giờ rảnh hiện có thể chỉnh/xóa (ưu tiên local slots, nếu rỗng thì hydrate từ `date_overrides` trên draft).
  List<AvailabilitySlot> get editableAvailabilitySlots {
    if (_availabilityCleared) return const [];
    if (_availabilitySlots.isNotEmpty) {
      return List.unmodifiable(_availabilitySlots);
    }
    return _readAvailability(
      _draft?.summary['availability'] as JsonMap?,
      _draft?.calendarSelections ?? const [],
    );
  }

  static List<AvailabilitySlot> _readAvailability(
    JsonMap? availability,
    List<CalendarSelection> selections,
  ) {
    if (availability == null) return const [];
    final timezone = availability['timezone'];
    if (timezone != null && timezone != PlanningApi.defaultTimezone) {
      return const [];
    }
    final overrides = availability['date_overrides'] as List? ?? const [];
    final parsed = <AvailabilitySlot>[];
    for (final day in overrides.whereType<JsonMap>()) {
      final dateStr = day['date'] as String?;
      if (dateStr == null) continue;
      final date = DateTime.tryParse(dateStr);
      if (date == null) continue;
      final vnDay = DateTime.utc(date.year, date.month, date.day);
      final intervals = day['intervals'] as List? ?? const [];
      for (final interval in intervals.whereType<JsonMap>()) {
        final start = _localInstant(vnDay, interval['start_local'] as String?);
        final end = _localInstant(vnDay, interval['end_local'] as String?);
        if (start != null && end != null && end.isAfter(start)) {
          final source = selections
              .where((s) => s.start == start && s.end == end)
              .firstOrNull;
          parsed
              .add(AvailabilitySlot(start: start, end: end, selection: source));
        }
      }
    }
    return List.unmodifiable(normalizeAvailabilitySlots(parsed));
  }

  static DateTime? _localInstant(DateTime day, String? value) {
    final hm = _parseHm(value);
    if (hm == null) return null;
    final date = day.toIso8601String().split('T').first;
    final time = value!.trim().replaceFirst(RegExp(r'^(\d):'), '0${hm.$1}:');
    return DateTime.tryParse('${date}T$time+07:00');
  }

  static (int, int)? _parseHm(String? value) {
    final m = RegExp(r'^(\d{1,2}):(\d{2})').firstMatch(value?.trim() ?? '');
    if (m == null) return null;
    final h = int.tryParse(m[1]!);
    final min = int.tryParse(m[2]!);
    if (h == null || min == null || h > 23 || min > 59) return null;
    return (h, min);
  }

  /// Bản sao `availability` thủ công đang có trên draft server (trả null nếu chưa có hoặc rỗng).
  JsonMap? get manualDraftAvailability {
    final raw = draft?.summary['availability'];
    if (raw is! Map) return null;
    final tz = raw['timezone'];
    if (tz is! String || tz.trim().isEmpty) return null;
    final weekly = raw['weekly_rules'];
    final overrides = raw['date_overrides'];
    final hasWeekly = weekly is List && weekly.isNotEmpty;
    final hasOverrides = overrides is List &&
        overrides.any(
          (item) =>
              item is Map &&
              item['intervals'] is List &&
              (item['intervals'] as List).isNotEmpty,
        );
    if (!hasWeekly && !hasOverrides) return null;
    return Map<String, dynamic>.from(jsonDecode(jsonEncode(raw)) as Map);
  }

  bool get _hasDraftAvailability {
    final summary = draft?.summary;
    if (summary == null) return false;
    if (summary['availability_ref'] != null) return true;
    if (manualDraftAvailability != null) return true;
    final raw = summary['availability'];
    if (raw is! Map) return false;
    final rules = raw['rules'];
    final weekly = raw['weekly_rules'];
    final overrides = raw['date_overrides'];
    return (rules is List && rules.isNotEmpty) ||
        (weekly is List && weekly.isNotEmpty) ||
        (overrides is List &&
            overrides.any(
              (item) =>
                  item is Map &&
                  item['intervals'] is List &&
                  (item['intervals'] as List).isNotEmpty,
            ));
  }

  bool get availabilityCleared => _availabilityCleared;
  bool get hasAvailability =>
      !_availabilityCleared &&
      (_availabilitySlots.isNotEmpty || _hasDraftAvailability);
  bool get draftSaved => _draftSaved;
  bool get draftPersisted =>
      _title.trim().isNotEmpty && _savedEditRevision == _editRevision;
  int? _savedEditRevision;
  bool get confirmed => _confirmed;
  String get voiceQuestion => _voiceQuestion;
  String? get decompositionChoice => _decompositionChoice;
  bool get planLocked => _planLocked;
  bool get planSavedForLater => _planSavedForLater;
  bool get needsFeasibilityRecheck => _needsFeasibilityRecheck;
  PlanningDraftModel? get draft => _draft;
  PlanCandidateModel? get candidate => _candidate;

  /// Phương án vừa được AI tạo / tính lại trong lần chạy app này mà Melbel
  /// chưa đọc to. Mở lại màn Kế hoạch từ Trang chủ (khôi phục) không đọc lại.
  String? _unannouncedCandidateKey;

  static String candidateAnnouncementKey(PlanCandidateModel candidate) =>
      '${candidate.candidateId}:${candidate.reviewRevision}';

  /// Trả true đúng 1 lần cho mỗi phương án mới → màn Kế hoạch tự đọc to.
  bool takeCandidateAnnouncement(PlanCandidateModel candidate) {
    final key = candidateAnnouncementKey(candidate);
    if (_unannouncedCandidateKey != key) return false;
    _unannouncedCandidateKey = null;
    return true;
  }

  void _markCandidateFresh() {
    final candidate = _candidate;
    _unannouncedCandidateKey =
        candidate == null ? null : candidateAnnouncementKey(candidate);
  }

  TaskModel? get confirmedTask => _confirmedTask;
  bool get isApiBusy => _isApiBusy;
  String? get apiError => _apiError;
  bool get canPlan => _draft?.canPlan ?? false;
  String get availabilitySummary {
    if (_availabilityCleared) {
      return 'Chưa chọn khung giờ rảnh cho công việc này.';
    }
    if (_availabilitySlots.isNotEmpty) {
      return _availabilitySlots.map((slot) => slot.label).join(' · ');
    }
    final summary = _draft?.summary;
    final availability = summary?['availability'] as JsonMap?;
    if (availability != null) {
      final weekly = (availability['weekly_rules'] as List?) ??
          (availability['rules'] as List?)
              ?.whereType<JsonMap>()
              .where((rule) => rule['kind'] == 'weekly_rule')
              .toList() ??
          const [];
      final overrides = (availability['date_overrides'] as List?) ?? const [];
      final labels = [
        for (final rule in weekly.whereType<JsonMap>())
          '${_weekdayLabel(rule['weekday'])} ${_intervalLabel(rule)}',
        for (final day in overrides.whereType<JsonMap>())
          for (final interval
              in (day['intervals'] as List).whereType<JsonMap>())
            '${_availabilityDayLabel(day['date'], availability['timezone'])} ${_intervalLabel(interval)}',
      ];
      if (labels.isNotEmpty) return labels.join(' · ');
    }
    if (summary?['availability_ref'] != null) {
      return 'Dùng lịch rảnh đã lưu.';
    }
    return 'Chưa chọn khung giờ rảnh cho công việc này.';
  }

  static String _weekdayLabel(Object? weekday) =>
      weekday == 7 ? 'Chủ nhật' : 'Thứ ${(weekday as int) + 1}';

  static String _intervalLabel(JsonMap interval) {
    String shortTime(Object? value) =>
        value is String ? value.split(':').take(2).join(':') : '—';
    return '${shortTime(interval['start_local'])}–${shortTime(interval['end_local'])}';
  }

  static String _availabilityDayLabel(Object? date, Object? timezone) {
    if (date is! String) return '';
    if (timezone != PlanningApi.defaultTimezone) return date;
    final day = DateTime.tryParse(date);
    return day == null ? date : AvailabilitySlot._dayLabel(day);
  }

  // Send only exact intervals that survived normalization and weekly overrides.
  // [] explicitly removes provenance when editing the last adopted suggestion.
  List<JsonMap>? _pendingSelections(JsonMap? availability) {
    final selected =
        _availabilitySlots.map((s) => s.selection).nonNulls.toList();
    final hadSelections = _draft?.calendarSelections.isNotEmpty ?? false;
    if (selected.isEmpty && !hadSelections) return null;
    if (availability == null && !_availabilityCleared) return null;
    return [
      for (final slot in _readAvailability(availability, selected))
        if (slot.selection case final source?) source.toJson(),
    ];
  }

  String? _reviewDraftId;
  Map<CalendarSelection, String> _reviewStatuses = const {};
  int _reviewRequest = 0;
  // An older detail response may omit reviews even after a read-source change.
  // Only remember exact imported slots overlapped by the freshly read events.
  final Set<CalendarSelection> _busyOnChangedSource = {};

  void reviewChangedCalendar(
      String connectionId, List<CalendarBusyEvent> events) {
    _busyOnChangedSource.removeWhere((s) => s.connectionId == connectionId);
    for (final slot in editableAvailabilitySlots) {
      final source = slot.selection;
      if (source != null &&
          source.connectionId == connectionId &&
          events.any((e) =>
              e.startAt.isBefore(slot.end) && e.endAt.isAfter(slot.start))) {
        _busyOnChangedSource.add(source);
      }
    }
    notifyListeners();
  }

  // Khi mở lại cùng một bản nháp, kết quả cũ đang tải cũng phải bị bỏ qua.
  void _resetCalendarReviews() {
    _reviewRequest++;
    _reviewDraftId = null;
    _reviewStatuses = const {};
    _busyOnChangedSource.clear();
  }

  Future<void> refreshCalendarReviews() async {
    final current = _draft;
    if (current == null || current.calendarSelections.isEmpty) return;
    final request = ++_reviewRequest;
    Map<CalendarSelection, String> statuses;
    try {
      final detail = await _planningApi.getDraft(current.draftId);
      if (detail.draftId != current.draftId ||
          detail.summaryRevision < current.summaryRevision ||
          detail.planningInputRevision < current.planningInputRevision) {
        return;
      }
      statuses = detail.availabilityReviews;
    } on ApiException {
      statuses = {for (final s in current.calendarSelections) s: 'unverified'};
    }
    // Chỉ cập nhật cảnh báo, giữ nguyên mọi chỉnh sửa cục bộ.
    if (_disposed || request != _reviewRequest || !identical(current, _draft)) {
      return;
    }
    _reviewDraftId = current.draftId;
    _busyOnChangedSource.removeWhere((s) => statuses[s] == 'valid');
    _reviewStatuses = statuses;
    notifyListeners();
  }

  String? _calendarStatus(AvailabilitySlot slot) {
    final source = slot.selection;
    if (source == null) return null;
    final reviews = _draft?.draftId == _reviewDraftId
        ? _reviewStatuses
        : _draft?.availabilityReviews;
    if (_busyOnChangedSource.contains(source)) return 'conflict';
    return reviews?[source];
  }

  bool hasCalendarConflict(AvailabilitySlot slot) =>
      _calendarStatus(slot) == 'conflict';

  String? calendarWarningFor(AvailabilitySlot slot) {
    return switch (_calendarStatus(slot)) {
      'conflict' => '${slot.label} trùng lịch Google. Chạm để chọn lại.',
      'unverified' =>
        'Chưa kiểm tra được ${slot.label} trên Google Calendar. Chạm để xem lại.',
      _ => null,
    };
  }

  JsonMap? get _pendingAvailability {
    if (_availabilitySlots.isEmpty) return null;
    String two(int value) => value.toString().padLeft(2, '0');
    String dateKey(DateTime vn) => '${vn.year}-${two(vn.month)}-${two(vn.day)}';
    // A suggestion starting "now" can have fractional seconds. The backend
    // validates source and override as exact instants, not the displayed HH:mm.
    const minute = Duration.microsecondsPerMinute;
    const lastMinute = (23 * 60 + 59) * minute;
    final grouped = <String, List<({int startUs, int endUs})>>{};
    final sourceBoundaries = <String, Set<int>>{};
    void addInterval(DateTime vnDate, int startUs, int endUs) {
      if (endUs <= startUs) return;
      grouped.putIfAbsent(dateKey(vnDate), () => []).add((
        startUs: startUs,
        endUs: endUs,
      ));
    }

    for (final slot in _availabilitySlots) {
      final start = AvailabilitySlot._inVietnam(slot.start);
      final end = AvailabilitySlot._inVietnam(slot.end);
      if (!end.isAfter(start)) continue;
      final startDay = DateTime.utc(start.year, start.month, start.day);
      final endDay = DateTime.utc(end.year, end.month, end.day);
      if (startDay == endDay) {
        final startUs = start.difference(startDay).inMicroseconds;
        final endUs = end.difference(endDay).inMicroseconds;
        if (slot.selection != null) {
          sourceBoundaries
              .putIfAbsent(dateKey(start), () => <int>{})
              .addAll([startUs, endUs]);
        }
        addInterval(start, startUs, endUs);
      } else {
        addInterval(
            start, start.difference(startDay).inMicroseconds, lastMinute);
        var cursor = startDay.add(const Duration(days: 1));
        while (cursor.isBefore(endDay)) {
          addInterval(cursor, 0, lastMinute);
          cursor = cursor.add(const Duration(days: 1));
        }
        addInterval(end, 0, end.difference(endDay).inMicroseconds);
      }
    }
    if (grouped.isEmpty) return null;

    // Bảo toàn `weekly_rules` hiện có và gộp thêm khung giờ cùng thứ cho các ngày
    // chưa có `date_overrides`, tránh nới giờ trên 1 ngày làm mất lịch rảnh gốc.
    final existingRaw = _availabilityCleared
        ? null
        : _draft?.summary['availability'] as JsonMap?;
    final existingTz = existingRaw?['timezone'];
    final canReuseExisting = existingRaw != null &&
        (existingTz == null || existingTz == PlanningApi.defaultTimezone);
    final existingWeeklyRules = canReuseExisting
        ? [
            for (final rule
                in (existingRaw['weekly_rules'] as List? ?? const []))
              if (rule is Map)
                Map<String, dynamic>.from(
                  jsonDecode(jsonEncode(rule)) as Map,
                ),
          ]
        : const <Map<String, dynamic>>[];
    if (canReuseExisting) {
      final existingOverrideDates = <String>{};
      for (final item in existingRaw['date_overrides'] as List? ?? const []) {
        if (item is! Map || item['date'] is! String) continue;
        final date = item['date'] as String;
        existingOverrideDates.add(date);
        final intervals = item['intervals'];
        if (intervals is List && intervals.isEmpty) {
          grouped.putIfAbsent(date, () => []);
        }
      }
      for (final key in grouped.keys.toList()) {
        if (existingOverrideDates.contains(key)) continue;
        final day = DateTime.tryParse(key);
        if (day == null) continue;
        for (final rule in existingWeeklyRules) {
          if (rule['weekday'] != day.weekday) continue;
          final s = _parseHm(rule['start_local'] as String?);
          final e = _parseHm(rule['end_local'] as String?);
          if (s == null || e == null) continue;
          final startUs = (s.$1 * 60 + s.$2) * minute;
          final endUs = (e.$1 * 60 + e.$2) * minute;
          if (endUs > startUs) {
            grouped[key]!.add((startUs: startUs, endUs: endUs));
          }
        }
      }
    }

    final sortedDates = grouped.keys.toList()..sort();
    String localTime(int us) {
      final mins = us ~/ minute;
      final hm = '${two(mins ~/ 60)}:${two(mins % 60)}';
      if (us % minute == 0) return hm;
      final seconds = two(us ~/ Duration.microsecondsPerSecond % 60);
      final fraction = us % Duration.microsecondsPerSecond;
      if (fraction == 0) return '$hm:$seconds';
      return '$hm:$seconds.${fraction.toString().padLeft(6, '0')}';
    }

    return {
      'timezone': PlanningApi.defaultTimezone,
      if (existingWeeklyRules.isNotEmpty) 'weekly_rules': existingWeeklyRules,
      'date_overrides': [
        for (final key in sortedDates)
          {
            'date': key,
            'intervals': [
              for (final iv
                  in _mergeDayIntervals(grouped[key]!, sourceBoundaries[key]))
                {
                  'start_local': localTime(iv.startUs),
                  'end_local': localTime(iv.endUs),
                },
            ],
          },
      ],
    };
  }

  static List<({int startUs, int endUs})> _mergeDayIntervals(
    List<({int startUs, int endUs})> raw,
    Set<int>? sourceBoundaries,
  ) {
    final sorted = List<({int startUs, int endUs})>.of(raw)
      ..sort((a, b) => a.startUs != b.startUs
          ? a.startUs.compareTo(b.startUs)
          : a.endUs.compareTo(b.endUs));
    final merged = <({int startUs, int endUs})>[];
    for (final item in sorted) {
      if (merged.isEmpty ||
          item.startUs > merged.last.endUs ||
          (item.startUs == merged.last.endUs &&
              (sourceBoundaries?.contains(item.startUs) ?? false))) {
        merged.add(item);
      } else if (item.endUs > merged.last.endUs) {
        merged[merged.length - 1] = (
          startUs: merged.last.startUs,
          endUs: item.endUs,
        );
      }
    }
    return merged;
  }

  Future<void> restoreCurrentDraft() async {
    final revision = _editRevision;
    try {
      await restoreDraft();
      if (!_disposed && revision == _editRevision) await restoreBackendState();
    } on ApiException catch (error) {
      if (!_disposed && revision == _editRevision) {
        _apiError = error.message;
        notifyListeners();
      }
    }
  }

  Future<void> restoreBackendState() async {
    final revision = _editRevision;
    final stored = await _accept(_storage.read(key: _storageKey), revision);
    if (stored == null) return;
    try {
      final data = jsonDecode(stored) as Map<String, dynamic>;
      final draftId = data['backend_draft_id'] as String? ?? _draft?.draftId;
      final candidateId = data['backend_candidate_id'] as String?;
      if (draftId == null) return;
      _draft = await _accept(_planningApi.getDraft(draftId), revision);
      _resetCalendarReviews();
      _applyDraftSummary();
      final savedTask = data['confirmed_task'] as Map<String, dynamic>?;
      final savedTaskId = savedTask?['task_id'] as String?;
      final resolvedTaskId = savedTaskId ?? _draft?.confirmedTaskId;
      // Local storage is only a cache. Re-read any confirmed Task from the API
      // so a backend restart cannot leave a stale "confirmed" screen behind,
      // while avoiding wiping matching in-memory sessions mid-refresh.
      _candidate = null;
      if (resolvedTaskId == null ||
          resolvedTaskId.isEmpty ||
          _confirmedTask?.taskId != resolvedTaskId) {
        _confirmedTask = null;
        _confirmed = false;
        _planLocked = false;
      }
      if (candidateId != null) {
        try {
          _candidate = await _accept(
            _planningApi.getCandidate(candidateId),
            revision,
          );
        } on ApiException catch (error) {
          if (error.code == 'REQUEST_SUPERSEDED') rethrow;
          // Candidate service is currently in-memory on backend; keep the draft usable.
        }
      }
      var confirmedTaskMissingOnServer = false;
      if (resolvedTaskId != null && resolvedTaskId.isNotEmpty) {
        try {
          _confirmedTask = await _accept(
            _planningApi.getTask(resolvedTaskId),
            revision,
          );
          _confirmed = true;
          _planLocked = true;
        } on ApiException catch (error) {
          if (error.code == 'REQUEST_SUPERSEDED') rethrow;
          if (error.statusCode == 404) {
            confirmedTaskMissingOnServer = true;
            _confirmedTask = null;
            _confirmed = false;
            _planLocked = false;
          }
          // Do not show a cached task as confirmed if the server no longer has it.
        }
      }
      if (_isConfirmedDraft(_draft) &&
          (confirmedTaskMissingOnServer ||
              resolvedTaskId == null ||
              resolvedTaskId.isEmpty)) {
        clearDraft();
        return;
      }
      if (_isConfirmedDraft(_draft)) {
        _planLocked = true;
      }
      await _persist();
      notifyListeners();
    } on ApiException catch (error) {
      if (_disposed || revision != _editRevision) return;
      _apiError = error.message;
      notifyListeners();
    }
  }

  Future<T> _accept<T>(Future<T> request, int revision) async {
    final result = await request;
    if (_disposed || revision != _editRevision) {
      throw const ApiException(
        'Nội dung đã thay đổi. Kết quả cũ được bỏ qua.',
        code: 'REQUEST_SUPERSEDED',
      );
    }
    return result;
  }

  Future<void> prepareDraftAndAnalyze() async {
    if (_title.trim().isEmpty)
      throw const ApiException('Hãy nhập nội dung công việc trước.');
    await _runApi((revision) async {
      final enteredScope = _scope.trim();
      var current = await _saveInput(revision);
      current = await _accept(_planningApi.analyzeDraft(current), revision);
      _draft = current;
      _applyDraftSummary();
      if (enteredScope.isNotEmpty && _scope.trim().isEmpty) {
        _scope = enteredScope;
        current = await _accept(
          _planningApi.updateSummary(
            draft: current,
            title: _title.trim(),
            scope: enteredScope,
            deadline: _deadline,
          ),
          revision,
        );
        _draft = current;
        _applyDraftSummary();
      }
      await _persist();
    });
  }

  bool _isConfirmedDraft(PlanningDraftModel? d) =>
      d != null &&
      (d.stage == 'confirmed' ||
          (d.confirmedTaskId != null && d.confirmedTaskId!.isNotEmpty));

  bool get hasUnconfirmedDraft =>
      !_planLocked &&
      !_isConfirmedDraft(_draft) &&
      (_draft != null || _title.trim().isNotEmpty);

  Future<void> analyzeThoughtDraft(PlanningDraftModel draft) async {
    if (draft.stage == 'confirmed') {
      throw const ApiException('Suy nghĩ này đã được tạo thành công việc.');
    }
    if (hasUnconfirmedDraft) {
      throw const ApiException('Hãy lưu hoặc hoàn tất bản nháp đang mở.');
    }
    await _runApi((revision) async {
      _draft = draft;
      _rawInputText = draft.rawInput ?? draft.title;
      _entrySource = 'text';
      _isVoiceLowConfidence = false;
      _clientDraftId = draft.clientDraftId;
      _clientDraftFingerprint = null;
      _title = draft.title.isEmpty ? _rawInputText : draft.title;
      _draftSaved = true;
      _scope = '';
      _deadline = null;
      _preferredDay = null;
      _availabilitySlots = const [];
      _previousClearedSlots = const [];
      _confirmedTask = null;
      _calendarSyncState = null;
      _confirmedScheduleRevision = null;
      _candidate = null;
      _confirmed = false;
      _planLocked = false;
      _planSavedForLater = false;
      _applyDraftSummary();
      await _persist();
      _draft = await _accept(_planningApi.analyzeDraft(draft), revision);
      _applyDraftSummary();
      await _persist();
    });
  }

  Future<void> submitClarification(String message) async {
    final answer = message.trim();
    if (answer.isEmpty) {
      throw const ApiException('Nhập câu trả lời trước khi gửi.');
    }
    await _runApi((revision) async {
      final current = await _saveInput(revision);
      final analyzed = await _accept(
        _planningApi.analyzeDraft(current, message: answer),
        revision,
      );
      _draft = analyzed;
      _applyDraftSummary();
      await _persist();
    });
  }

  Future<PlanningDraftModel> _saveInput(int revision) async {
    final title = _title.trim(), scope = _scope.trim();
    final input = inputText.trim();
    final deadline = _deadline;
    final existing = _draft;
    final availability = _pendingAvailability;
    PlanningDraftModel current;
    if (existing == null || existing.rawInput != input) {
      if (existing != null) {
        _clientDraftId = null;
        _clientDraftFingerprint = null;
      }
      _ensureClientDraftId();
      await _persist();
      if (revision != _editRevision)
        throw const ApiException(
          'Nội dung đã thay đổi.',
          code: 'REQUEST_SUPERSEDED',
        );
      current = await _accept(
        _planningApi.createDraft(
          clientDraftId: _clientDraftId!,
          rawInput: input,
          inputSource: _entrySource,
          title: title,
          scope: scope,
          deadline: deadline,
          availability: availability,
          calendarSelections: _pendingSelections(availability),
        ),
        revision,
      );
    } else {
      current = await _accept(
        _planningApi.updateSummary(
          draft: existing,
          title: title,
          scope: scope,
          deadline: deadline,
          availability: availability,
          calendarSelections: _pendingSelections(availability),
          clearAvailability: _availabilityCleared,
        ),
        revision,
      );
    }
    _draft = current;
    _applyDraftSummary();
    _availabilitySlots = const [];
    _previousClearedSlots = const [];
    _availabilityCleared = false;
    _candidate = null;
    await _persist();
    return current;
  }

  Future<void> saveDraftToBackend() async {
    if (_title.trim().isEmpty)
      throw const ApiException('Nhập nội dung công việc để lưu nháp.');
    await _runApi((revision) async {
      await _saveInput(revision);
    });
  }

  Future<void> updateDraftOnBackend({String? extraRequirement}) async {
    final draft = _draft;
    final availability = _pendingAvailability;
    final clearAvailability = _availabilityCleared;
    if (draft == null)
      throw const ApiException('Chưa có bản nháp trên máy chủ.');
    final extras = (draft.summary['extra_requirements'] as List? ?? const [])
        .whereType<String>()
        .toSet();
    final extra = extraRequirement?.trim() ?? '';
    final extraRequirements =
        extra.isNotEmpty && extras.add(extra) ? extras.toList() : null;
    await _runApi((revision) async {
      final current = await _accept(
        _planningApi.updateSummary(
          draft: draft,
          title: _title.trim(),
          scope: _scope.trim(),
          deadline: _deadline,
          availability: availability,
          calendarSelections: _pendingSelections(availability),
          clearAvailability: clearAvailability,
          extraRequirements: extraRequirements,
        ),
        revision,
      );
      _draft = current;
      _availabilitySlots = const [];
      _previousClearedSlots = const [];
      _availabilityCleared = false;
      _applyDraftSummary();
      _candidate = null;
      await _persist();
    });
  }

  /// Xác nhận giữ nguyên giờ rảnh hiện tại: ưu tiên PATCH đúng 1 trường `availability`
  /// để backend chốt `user_confirmed` ngay không qua LLM, chỉ fallback `/analyze` nếu cần.
  Future<void> confirmKeepCurrentAvailabilityOnBackend({
    String fallbackMessage = 'giữ nguyên giờ rảnh hiện tại',
  }) async {
    final draft = _draft;
    if (draft == null) {
      throw const ApiException('Chưa có bản nháp trên máy chủ.');
    }
    final existingManual = manualDraftAvailability;
    if (existingManual != null) {
      await _runApi((revision) async {
        final current = await _accept(
          _planningApi.updateSummary(
            draft: draft,
            title: draft.title,
            scope: draft.scope,
            deadline: null,
            availability: existingManual,
          ),
          revision,
        );
        _draft = current;
        _availabilitySlots = const [];
        _previousClearedSlots = const [];
        _availabilityCleared = false;
        _applyDraftSummary();
        _candidate = null;
        await _persist();
      });
      final stillBlockedOnAvailability = _draft?.clarificationIssues.any(
            (issue) =>
                issue['blocking'] == true &&
                isAvailabilityClarificationIssue(issue),
          ) ??
          false;
      if (!stillBlockedOnAvailability) return;
    }
    await submitClarification(fallbackMessage);
  }

  Future<PlanningDraftModel> _confirmDraftSummaryInApi(
    PlanningDraftModel draft,
    int revision,
  ) async {
    await _accept(_planningApi.confirmSummary(draft), revision);
    final confirmed = PlanningDraftModel(
      draftId: draft.draftId,
      clientDraftId: draft.clientDraftId,
      stage: 'summary_confirmed',
      summary: draft.summary,
      summaryRevision: draft.summaryRevision,
      planningInputRevision: draft.planningInputRevision,
      inputSource: draft.inputSource,
      rawInput: draft.rawInput,
      summaryConfirmedRevision: draft.summaryRevision,
      userStepProposal: draft.userStepProposal,
      candidateRef: draft.candidateRef,
      sourceThoughtId: draft.sourceThoughtId,
      confirmedTaskId: draft.confirmedTaskId,
      calendarSelections: draft.calendarSelections,
      availabilityReviews: draft.availabilityReviews,
    );
    _draft = confirmed;
    await _persist();
    return confirmed;
  }

  Future<void> confirmDraftSummaryOnBackend() async {
    final draft = _draft;
    if (draft == null)
      throw const ApiException(
        'Cần lưu và kiểm tra bản nháp trên máy chủ trước.',
      );
    if (!draft.canPlan) {
      final seen = <String>{};
      final questions = <String>[];
      for (final issue in draft.clarificationIssues) {
        if (issue['blocking'] != true) continue;
        final text = (issue['question'] ?? issue['message'])?.toString().trim();
        if (text == null || text.isEmpty) continue;
        final key = text
            .toLowerCase()
            .replaceAll(RegExp(r'[^\p{L}\p{N}\s]+', unicode: true), ' ')
            .replaceAll(RegExp(r'\s+'), ' ')
            .trim();
        if (seen.add(key)) questions.add(text);
      }
      throw ApiException(
        questions.isEmpty
            ? 'Bổ sung các thông tin còn thiếu trước khi lập kế hoạch.'
            : questions.join('\n'),
      );
    }
    await _runApi((revision) async {
      await _confirmDraftSummaryInApi(draft, revision);
    });
  }

  /// [useManualAvailability]: user đã thấy lỗi đọc Google Calendar và chủ động
  /// chọn xếp theo giờ rảnh nhập tay (W3-15: thu hồi quyền vẫn lập được lịch).
  Future<void> generateCandidateOnBackend({
    String? stepProposal,
    bool useManualAvailability = false,
  }) async {
    final source = _draft;
    if (source == null ||
        (!source.canPlan &&
            source.summaryConfirmedRevision != source.summaryRevision)) {
      throw const ApiException('Hãy xác nhận thông tin công việc trước.');
    }
    await _runApi((revision) async {
      var current = source;
      if (current.canPlan &&
          current.summaryConfirmedRevision != current.summaryRevision) {
        current = await _confirmDraftSummaryInApi(current, revision);
      }
      final carried = stepProposal == null
          ? _takeCarriedStepProposal(current.draftId)
          : null;
      final proposal = (stepProposal ?? carried)?.trim();
      if (proposal != null && proposal.isNotEmpty) {
        current = await _accept(
          _planningApi.updateStepProposal(draft: current, proposal: proposal),
          revision,
        );
        _draft = current;
        await _persist();
        if (current.canPlan &&
            current.summaryConfirmedRevision != current.summaryRevision) {
          current = await _confirmDraftSummaryInApi(current, revision);
        }
      }
      // Chụp lịch bận Google (nếu user đã chọn lịch đọc) để thuật toán xếp
      // phiên né giờ bận. Không có lịch nào → null, xếp theo giờ rảnh như cũ.
      final calendarContextRef = await _createCalendarContext(
        current,
        useManualAvailability: useManualAvailability,
      );
      final generated = await _accept(
        _planningApi.createCandidate(
          current,
          calendarContextRef: calendarContextRef,
        ),
        revision,
      );
      _candidate = generated;
      _needsFeasibilityRecheck = false;
      // Chỉ bỏ bản bước mang theo khi đã tạo phương án thành công (lỗi/thử lại
      // vẫn giữ được các bước người dùng đã duyệt).
      if (carried != null) _carriedStepProposal = null;
      _markCandidateFresh();
      await _persist();
    });
  }

  /// Khoảng chụp lịch bận = [start_at, hạn chót] của Draft: luôn phủ trọn
  /// phạm vi Backend xếp lịch, và giữ cố định giữa các lần xếp lại (Backend
  /// không cho bản chụp mới hẹp hơn bản cũ).
  Future<Map<String, dynamic>?> _createCalendarContext(
    PlanningDraftModel draft, {
    bool useManualAvailability = false,
  }) async {
    final constraint = draft.summary['time_constraint'];
    if (constraint is! Map) return null;
    DateTime? read(String key) =>
        DateTime.tryParse(constraint[key] as String? ?? '');
    final end = read('deadline_at') ?? read('finish_by_at');
    if (end == null) return null;
    final start = read('start_at') ?? DateTime.now();
    if (!start.isBefore(end)) return null;
    return _calendarApi.createPlanningContextForDraft(
      draftId: draft.draftId,
      summaryRevision: draft.summaryRevision,
      from: start,
      to: end,
      useManualAvailability: useManualAvailability,
    );
  }

  Future<void> refreshCandidateFromBackend() async {
    final current = _candidate;
    if (current == null) return;
    await _runApi((revision) async {
      _candidate = await _accept(
        _planningApi.getCandidate(current.candidateId),
        revision,
      );
      await _persist();
    });
  }

  Future<void> editCandidateStep({
    required String clientStepKey,
    required String title,
    required String expectedOutput,
    required int estimatedBaseSeconds,
  }) async {
    final current = _candidate;
    if (current == null) throw const ApiException('Chưa có phương án để sửa.');
    await _runApi((revision) async {
      _candidate = await _accept(
        _planningApi.updateCandidateStep(
          candidate: current,
          clientStepKey: clientStepKey,
          title: title,
          expectedOutput: expectedOutput,
          estimatedBaseSeconds: estimatedBaseSeconds,
        ),
        revision,
      );
      _markCandidateFresh();
      await _persist();
    });
  }

  /// UF2: sửa phương án theo câu người dùng nói/gõ ("dời bước 2 sang tối mai").
  Future<void> adjustCandidateByInstruction(String instruction) async {
    final current = _candidate;
    if (current == null) throw const ApiException('Chưa có phương án để sửa.');
    final cleaned = instruction.trim();
    if (cleaned.isEmpty) {
      throw const ApiException('Cần nội dung yêu cầu điều chỉnh.');
    }
    await _runApi((revision) async {
      _candidate = await _accept(
        _planningApi.updateCandidateByInstruction(
          candidate: current,
          instruction: cleaned,
        ),
        revision,
      );
      _markCandidateFresh();
      await _persist();
    });
  }

  /// UF2 bằng giọng: câu đổi HẠN CHÓT / GIỜ RẢNH ("nới hạn thêm 1 ngày",
  /// "thêm giờ rảnh 7 giờ sáng mai") thuộc bản tóm tắt UF1 → gửi cho AI sửa
  /// tóm tắt (Python tính ngày giờ). KHÔNG tự xác nhận tóm tắt hay tạo lại
  /// phương án (Project.md §7.1): màn UF2 đưa người dùng về Tóm tắt để duyệt.
  ///
  /// `changed`: tóm tắt đã đổi → về màn Tóm tắt. Không đổi → giữ phương án cũ,
  /// `question` là câu AI cần hỏi thêm (nếu có).
  Future<({bool changed, String? question})> reviseDraftByInstruction(
      String instruction) async {
    final before = _draft;
    final previous = _candidate;
    if (before == null) throw const ApiException('Chưa có bản nháp để sửa.');
    String fingerprint(PlanningDraftModel? draft) => jsonEncode([
          draft?.title,
          draft?.summary['time_constraint'],
          draft?.summary['availability'],
          draft?.summary['availability_ref'],
          draft?.summary['scope'],
          // Khi cần duyệt, server giữ nguyên giờ cũ và chỉ trả câu hỏi mới.
          // Quay lại UF1 để người dùng chọn, không khôi phục phương án cũ.
          for (final issue in draft?.clarificationIssues ?? const <JsonMap>[])
            if (issue['blocking'] == true && isReviewRequiredIssue(issue))
              [issue['code'], issue['field_path'], issue['question'] ?? issue['message']],
        ]);
    final beforeKey = fingerprint(before);
    try {
      await submitClarification(instruction);
    } catch (_) {
      _restoreCandidate(previous);
      rethrow;
    }
    final after = _draft;
    String? question;
    for (final issue in after?.clarificationIssues ?? const <JsonMap>[]) {
      final text = (issue['question'] ?? issue['message'])?.toString().trim();
      if (text != null && text.isNotEmpty) {
        question = text;
        break;
      }
    }
    final changed = fingerprint(after) != beforeKey;
    if (!changed) {
      _restoreCandidate(previous);
      return (changed: false, question: question);
    }
    _needsFeasibilityRecheck = true;
    // Giữ các bước (kèm thời lượng) người dùng đã duyệt cho lần tạo phương án
    // kế tiếp từ màn Tóm tắt, để sửa hạn không làm mất chỉnh sửa bước.
    final proposal = stepProposalFrom(previous);
    if (proposal != null && after != null) {
      _carriedStepProposal = (draftId: after.draftId, text: proposal);
    }
    return (changed: true, question: question);
  }

  /// Bước của phương án trước, chờ dùng lại khi tạo phương án mới cho đúng
  /// bản nháp này (sau khi sửa hạn/giờ rảnh bằng giọng ở UF2).
  ({String draftId, String text})? _carriedStepProposal;

  @visibleForTesting
  String? get carriedStepProposal => _carriedStepProposal?.text;

  String? _takeCarriedStepProposal(String draftId) {
    final carried = _carriedStepProposal;
    if (carried == null || carried.draftId != draftId) return null;
    return carried.text;
  }

  /// "Bước 1: Đọc chương 1 (khoảng 50 phút) — đầu ra: tóm tắt 1 trang" — gửi
  /// kèm thời lượng gốc (chưa nhân hệ số đệm) và đầu ra để AI giữ đúng các
  /// bước người dùng đã duyệt, kể cả bước chưa được xếp phiên.
  static String? stepProposalFrom(PlanCandidateModel? candidate) {
    if (candidate == null) return null;
    final lines = <String>[];
    for (final step in candidate.steps) {
      final title = (step['title'] as String? ?? '').trim();
      if (title.isEmpty) continue;
      final baseSeconds =
          (step['estimated_base_seconds'] as num?)?.toInt() ?? 0;
      final minutes = (baseSeconds / 60).round();
      final output = (step['expected_output'] as String? ?? '').trim();
      lines.add('Bước ${lines.length + 1}: $title'
          '${minutes > 0 ? ' (khoảng $minutes phút)' : ''}'
          '${output.isNotEmpty ? ' — đầu ra: $output' : ''}');
    }
    return lines.isEmpty ? null : lines.join('\n');
  }

  void _restoreCandidate(PlanCandidateModel? previous) {
    if (_candidate != null || previous == null) return;
    _candidate = previous;
    notifyListeners();
  }

  Future<void> confirmCandidateOnBackend({bool allowPartial = false}) async {
    final candidate = _candidate, draft = _draft;
    if (candidate == null || draft == null)
      throw const ApiException('Chưa có phương án từ máy chủ để xác nhận.');
    final canAcceptPartial =
        allowPartial && !candidate.stale && candidate.sessions.isNotEmpty;
    if (!candidate.isFeasible && !canAcceptPartial)
      throw const ApiException(
        'Phương án chưa khả thi hoặc đã cũ. Hãy tính lại.',
      );
    await _runApi((revision) async {
      final receipt = await _accept(
        _planningApi.confirmCandidate(
          candidate: candidate,
          draft: draft,
          allowPartial: canAcceptPartial,
        ),
        revision,
      );
      var saved = TaskModel.fromJson(receipt['task'] as Map<String, dynamic>);
      if (saved.taskId.isEmpty)
        throw const ApiException('Máy chủ chưa trả công việc đã lưu.');
      if (saved.sessions.isEmpty && candidate.sessions.isNotEmpty) {
          final keyMapping = receipt['key_mapping'] as Map?;
          final stepKeyMap = Map<String, dynamic>.from(
            keyMapping?['steps'] as Map? ?? const {},
          );
          final sessionKeyMap = Map<String, dynamic>.from(
            keyMapping?['sessions'] as Map? ?? const {},
          );
          final scheduleRev =
              (receipt['schedule_version'] as Map?)?['version_number']
                  as int? ??
              1;
          final fallbackSteps = saved.steps.isNotEmpty
              ? saved.steps
              : [
                  for (var i = 0; i < candidate.steps.length; i++)
                    () {
                      final rawStep = candidate.steps[i];
                      final cKey =
                          rawStep['client_step_key'] as String? ?? 'step_$i';
                      final mappedStepId =
                          (stepKeyMap[cKey] as String?) ??
                          (rawStep['step_id'] as String?) ??
                          cKey;
                      return StepModel.fromJson({
                        ...rawStep,
                        'step_id': mappedStepId,
                        'task_id': saved.taskId,
                      });
                    }(),
                ];
          final fallbackSessions = [
            for (var i = 0; i < candidate.sessions.length; i++)
              () {
                final rawSession = candidate.sessions[i];
                final cSessionKey =
                    rawSession['client_session_key'] as String? ??
                    'session_$i';
                final cStepKey =
                    rawSession['client_step_key'] as String? ?? '';
                final mappedSessionId =
                    (sessionKeyMap[cSessionKey] as String?) ??
                    (rawSession['session_id'] as String?) ??
                    cSessionKey;
                final mappedStepId =
                    (stepKeyMap[cStepKey] as String?) ??
                    (rawSession['step_id'] as String?) ??
                    cStepKey;
                return SessionModel.fromJson({
                  ...rawSession,
                  'session_id': mappedSessionId,
                  'step_id': mappedStepId,
                  if (rawSession['schedule_revision'] == null)
                    'schedule_revision': scheduleRev,
                });
              }(),
          ];
          saved = TaskModel(
            taskId: saved.taskId,
            title: saved.title.isNotEmpty ? saved.title : _title,
            description: saved.description,
            scope: saved.scope,
            status: saved.status,
            revision: saved.revision,
            sourceRevisions: saved.sourceRevisions,
            steps: fallbackSteps,
            sessions: fallbackSessions,
            createdAt: saved.createdAt,
          );
      }
      _confirmedTask = saved;
      _calendarSyncState = receipt['calendar_sync_summary'] as String?;
      _confirmedScheduleRevision =
          (receipt['schedule_version'] as Map?)?['version_number'] as int?;
      _planLocked = true;
      _planSavedForLater = false;
      _confirmed = true;
      await _persist();
    });
  }

  Future<void> refreshCalendarSync() async {
    if (!canRefreshCalendarSync) return;
    final sessions = _confirmedTask!.sessions;
    final from = sessions
        .map((item) => item.scheduledStart)
        .reduce((a, b) => a.isBefore(b) ? a : b);
    final to = sessions
        .map((item) => item.scheduledEnd)
        .reduce((a, b) => a.isAfter(b) ? a : b);
    await _runApi((revision) async {
      final state = await _accept(
          _planningApi.refreshCalendarSync(
            scheduleRevision: _confirmedScheduleRevision!,
            from: from,
            to: to,
          ),
          revision);
      if (state != null) {
        _calendarSyncState = state;
        await _persist();
      }
    });
  }

  String? _invalidDeadlineSuggestionKey;

  bool get isDeadlineSuggestionInvalidated =>
      candidate != null &&
      _invalidDeadlineSuggestionKey == candidateAnnouncementKey(candidate!);

  DateTime? get suggestedDeadline {
    final current = candidate;
    if (current == null ||
        current.stale ||
        _invalidDeadlineSuggestionKey == candidateAnnouncementKey(current)) {
      return null;
    }
    final currentDraft = _draft;
    if (currentDraft != null &&
        (current.draftId != currentDraft.draftId ||
            current.sourceSummaryRevision != currentDraft.summaryRevision ||
            current.sourcePlanningInputRevision !=
                currentDraft.planningInputRevision)) {
      return null;
    }
    final result = current.feasibility;
    final reasons = result['blocking_reasons'] as List? ?? const [];
    if (reasons
        .whereType<Map>()
        .any((r) => r['code'] == 'CALENDAR_UNAVAILABLE')) {
      return null;
    }
    final value =
        DateTime.tryParse(result['earliest_feasible_end_at'] as String? ?? '');
    if (value == null ||
        !value.isAfter(DateTime.now()) ||
        (deadline != null && !value.isAfter(deadline!))) {
      return null;
    }
    return value.toLocal();
  }

  /// Ước tính giới hạn trên của thời gian rảnh tăng thêm, chưa trừ lịch bận.
  /// Ngày có ngoại lệ thay cả ngày lặp, kể cả khi không có khung nào.
  String? deadlineWarningFor(DateTime value) {
    final old = deadline;
    if (old == null ||
        !value.isAfter(old) ||
        _availabilityCleared ||
        value.isAtSameMomentAs(suggestedDeadline ?? old)) {
      return null;
    }
    final availability = draft?.summary['availability'] as JsonMap?;
    final timezone = availability?['timezone'];
    if (draft?.summary['availability_ref'] != null ||
        (timezone != null && timezone != PlanningApi.defaultTimezone)) {
      return null;
    }
    final slots = editableAvailabilitySlots.toList();
    final weekly =
        ((availability?['weekly_rules'] ?? availability?['rules']) as List? ??
                const [])
            .whereType<JsonMap>()
            .where((r) => r['weekday'] is int)
            .toList();
    if (weekly.isNotEmpty) {
      DateTime vnDay(DateTime d) {
        final t = d.toUtc().add(const Duration(hours: 7));
        return DateTime.utc(t.year, t.month, t.day);
      }

      final overrides = (availability?['date_overrides'] as List? ?? const [])
          .whereType<JsonMap>()
          .map((d) => d['date'])
          .toSet();
      final last = vnDay(value);
      // Giới hạn dự báo theo khoảng 21 ngày của bộ xếp lịch.
      if (last.difference(vnDay(old)).inDays > 21) return null;
      for (var day = vnDay(old);
          !day.isAfter(last);
          day = day.add(const Duration(days: 1))) {
        if (overrides.contains(day.toIso8601String().split('T').first)) {
          continue;
        }
        for (final rule in weekly.where((r) => r['weekday'] == day.weekday)) {
          final start = _localInstant(day, rule['start_local'] as String?);
          final end = _localInstant(day, rule['end_local'] as String?);
          if (start == null || end == null || !end.isAfter(start)) {
            return null;
          }
          slots.add(AvailabilitySlot(start: start, end: end));
        }
      }
    } else if (slots.isEmpty) {
      return null;
    }
    slots.sort((a, b) => a.start.compareTo(b.start));
    final now = DateTime.now();
    var cursor = old.isBefore(now) ? now : old;
    var extra = 0;
    for (final slot in slots) {
      final from = cursor.isAfter(slot.start) ? cursor : slot.start;
      final to = value.isBefore(slot.end) ? value : slot.end;
      if (to.isAfter(from)) {
        extra += to.difference(from).inSeconds;
        cursor = to;
      }
    }
    if (extra == 0) {
      final fromLocal = cursor.toLocal();
      final toLocal = value.toLocal();
      String hhMm(DateTime d) =>
          '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
      if (toLocal.difference(fromLocal) <= const Duration(hours: 24)) {
        return 'Khung ${hhMm(fromLocal)}–${hhMm(toLocal)} không có thêm giờ rảnh. '
            'Bạn có thể chọn hạn khác hoặc bổ sung giờ rảnh.';
      }
      return 'Khoảng từ ${formatDeadline(fromLocal)} đến ${formatDeadline(toLocal)} '
          'không có thêm giờ rảnh. Bạn có thể chọn hạn khác hoặc bổ sung giờ rảnh.';
    }
    final missing = candidate?.feasibility['deficit_seconds'] as num?;
    if (missing != null && extra < missing) {
      return 'Hạn mới chỉ thêm tối đa ${extra ~/ 60} phút rảnh, trong khi còn thiếu ${(missing / 60).ceil()} phút. Hãy thêm giờ rảnh.';
    }
    return null;
  }

  Future<void> reviseDeadlineAndRegenerate(DateTime deadline) async {
    final original = _draft;
    final current = _candidate;
    if (original == null ||
        current == null ||
        current.stale ||
        current.draftId != original.draftId ||
        current.sourceSummaryRevision != original.summaryRevision ||
        current.sourcePlanningInputRevision != original.planningInputRevision) {
      throw const ApiException(
          'Phương án đã thay đổi. Hãy xem lại bản tóm tắt.',
          code: 'NEEDS_SUMMARY_REVIEW');
    }
    if (!deadline.isAfter(DateTime.now()) ||
        (_deadline != null && !deadline.isAfter(_deadline!))) {
      throw const ApiException('Hãy chọn mốc sau hạn hiện tại và sau bây giờ.');
    }
    final suggested = suggestedDeadline;
    final useSuggestion =
        suggested != null && deadline.isAtSameMomentAs(suggested);
    await _runApi((revision) async {
      late final PlanCandidateModel updated;
      try {
        updated = await _accept(
          _planningApi.applyCandidateDeadline(
              candidate: current, deadline: useSuggestion ? null : deadline),
          revision,
        );
      } on ApiException catch (error) {
        final shouldInvalidateSuggestion = const {
              'SOURCE_CHANGED',
              'REVISION_CONFLICT',
              'NO_DEADLINE_SUGGESTION',
              'CALENDAR_UNAVAILABLE',
            }.contains(error.code) ||
            (useSuggestion && error.code == 'DEADLINE_INFEASIBLE');
        if (shouldInvalidateSuggestion &&
            revision == _editRevision &&
            identical(current, _candidate)) {
          _invalidDeadlineSuggestionKey = candidateAnnouncementKey(current);
          if (!_disposed) notifyListeners();
        }
        rethrow;
      }
      if (!identical(current, _candidate) ||
          !identical(original, _draft) ||
          (updated.raw['candidate_id'] as String? ?? '').isEmpty ||
          updated.raw['draft_id'] != original.draftId ||
          updated.stale ||
          updated.reviewRevision < 1 ||
          (updated.candidateId == current.candidateId &&
              updated.reviewRevision <= current.reviewRevision) ||
          updated.sourceSummaryRevision != original.summaryRevision + 1 ||
          updated.sourcePlanningInputRevision !=
              original.planningInputRevision) {
        throw const ApiException('Dữ liệu đã thay đổi. Hãy tải lại phương án.',
            code: 'SOURCE_CHANGED');
      }
      final constraint = Map<String, dynamic>.from(
          original.summary['time_constraint'] as Map? ?? {});
      final key = constraint['kind'] == 'deadline' || constraint['kind'] == null
          ? 'deadline_at'
          : 'finish_by_at';
      constraint[key] = deadline.toUtc().toIso8601String();
      _draft = PlanningDraftModel(
        draftId: original.draftId,
        clientDraftId: original.clientDraftId,
        stage: 'candidate_review',
        summary: {...original.summary, 'time_constraint': constraint},
        summaryRevision: updated.sourceSummaryRevision,
        summaryConfirmedRevision: updated.sourceSummaryRevision,
        planningInputRevision: updated.sourcePlanningInputRevision,
        inputSource: original.inputSource,
        rawInput: original.rawInput,
        userStepProposal: original.userStepProposal,
        candidateRef: {
          ...?original.candidateRef,
          'candidate_id': updated.candidateId,
          'review_revision': updated.reviewRevision
        },
        sourceThoughtId: original.sourceThoughtId,
        confirmedTaskId: original.confirmedTaskId,
        calendarSelections: original.calendarSelections,
        availabilityReviews: original.availabilityReviews,
      );
      _candidate = updated;
      _deadline = deadline.toLocal();
      _markCandidateFresh();
      await _persist();
    });
  }

  Future<void> _runApi(Future<void> Function(int revision) action) async {
    if (_isApiBusy)
      throw const ApiException(
        'Đang xử lý yêu cầu trước. Vui lòng chờ.',
        code: 'REQUEST_IN_PROGRESS',
      );
    final operation = ++_operationSerial, revision = _editRevision;
    _activeOperation = operation;
    _isApiBusy = true;
    _apiError = null;
    notifyListeners();
    try {
      await action(revision);
    } on ApiException catch (error) {
      if (!_disposed &&
          revision == _editRevision &&
          _activeOperation == operation) _apiError = error.message;
      rethrow;
    } finally {
      if (!_disposed && _activeOperation == operation) {
        _activeOperation = null;
        _isApiBusy = false;
        notifyListeners();
      }
    }
  }

  Future<void> startNewDraft() async {
    if (_isApiBusy)
      throw const ApiException('Đang xử lý công việc hiện tại. Vui lòng chờ.');
    if (_title.trim().isNotEmpty && !_planLocked) await saveDraftToBackend();
    clearDraft();
  }

  void _ensureClientDraftId() {
    final availability = _pendingAvailability;
    final fingerprint = jsonEncode([
      _title.trim(),
      _scope.trim(),
      _deadline?.toIso8601String(),
      availability,
      _pendingSelections(availability),
    ]);
    if (_clientDraftId == null || _clientDraftFingerprint != fingerprint) {
      _clientDraftId = ApiClient.newIdempotencyKey('draft');
      _clientDraftFingerprint = fingerprint;
    }
  }

  static String conciseDraftTitle(String? candidateTitle, String rawInput) {
    final candidate = candidateTitle?.trim() ?? '';
    final raw = rawInput.trim();
    if (candidate.isNotEmpty &&
        candidate.length <= 60 &&
        (raw.isEmpty || candidate != raw || candidate.length <= 60)) {
      return candidate;
    }
    final source = candidate.isNotEmpty ? candidate : raw;
    if (source.isEmpty) return '';
    if (source.length <= 60) return source;
    final firstSentence =
        source.split(RegExp(r'[.!?\n;]+')).first.trim();
    final compact = firstSentence.isNotEmpty ? firstSentence : source;
    if (compact.length <= 58) return compact;
    final firstClause = compact.split(',').first.trim();
    final target = firstClause.length >= 12 && firstClause.length <= 58
        ? firstClause
        : compact;
    if (target.length <= 58) return target;
    return '${target.substring(0, 57).trimRight()}…';
  }

  void _applyDraftSummary() {
    final summary = _draft?.summary;
    if (summary == null) return;
    _rawInputText = _draft?.rawInput ?? _rawInputText;
    final suggestedTitle =
        summary['title'] ?? summary['goal'] ?? summary['description'];
    final nextTitle = conciseDraftTitle(
      suggestedTitle is String ? suggestedTitle : null,
      _rawInputText,
    );
    if (nextTitle.isNotEmpty) {
      _title = nextTitle;
    }
    if (summary.containsKey('scope')) {
      _scope = (summary['scope'] as String? ?? '').trim();
    }
    final timeConstraint = summary['time_constraint'] as Map<String, dynamic>?;
    final deadline = timeConstraint?['deadline_at'] as String? ??
        timeConstraint?['finish_by_at'] as String? ??
        timeConstraint?['end_at'] as String?;
    if (deadline != null) _deadline = DateTime.tryParse(deadline)?.toLocal();
  }

  void setDecompositionChoice(String value) {
    _decompositionChoice = value;
    _planSavedForLater = false;
    notifyListeners();
  }

  void savePlanForLater() {
    _planSavedForLater = true;
    unawaited(_persist());
    notifyListeners();
  }

  void lockPlan() {
    if (_confirmedTask == null || _confirmedTask!.taskId.isEmpty) {
      throw const ApiException(
        'Chỉ chốt kế hoạch sau khi máy chủ xác nhận đã lưu.',
      );
    }
    _planLocked = true;
    _planSavedForLater = false;
    _confirmed = true;
    unawaited(_persist());
    notifyListeners();
  }

  bool get hasConflict {
    final deadline = _deadline;
    if (deadline == null) return false;
    if (!deadline.isAfter(DateTime.now())) return true;
    return editableAvailabilitySlots.any((slot) => slot.end.isAfter(deadline));
  }

  String get conflictMessage {
    if (_deadline != null && !_deadline!.isAfter(DateTime.now())) {
      return 'Hạn chót đã qua. Hãy chọn một hạn mới.';
    }
    if (_deadline != null &&
        editableAvailabilitySlots.any((slot) => slot.end.isAfter(_deadline!))) {
      return 'Khung giờ rảnh kết thúc sau hạn chót đã chọn.';
    }
    return 'Thông tin thời gian chưa khớp.';
  }

  List<DeadlineOption> get deadlineOptions {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final tomorrow = today.add(const Duration(days: 1));
    final daysToSunday = (DateTime.sunday - today.weekday) % 7;
    final weekend = today.add(Duration(days: daysToSunday));
    return [
      DeadlineOption(
        label: '18:00 hôm nay',
        value: today.add(const Duration(hours: 18)),
      ),
      DeadlineOption(
        label: '18:00 ngày mai',
        value: tomorrow.add(const Duration(hours: 18)),
      ),
      DeadlineOption(
        label: 'Cuối tuần',
        value: weekend.add(const Duration(hours: 18)),
      ),
    ];
  }

  List<AvailabilitySlot> get availabilityOptions {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final tomorrow = today.add(const Duration(days: 1));
    final earlyWindowDay =
        now.isBefore(today.add(const Duration(hours: 14))) ? today : tomorrow;
    final afternoonWindowDay =
        now.isBefore(today.add(const Duration(hours: 15, minutes: 30)))
            ? today
            : tomorrow;
    final eveningWindowDay =
        now.isBefore(today.add(const Duration(hours: 19))) ? today : tomorrow;
    return [
      AvailabilitySlot(
        start: earlyWindowDay.add(const Duration(hours: 14)),
        end: earlyWindowDay.add(const Duration(hours: 15, minutes: 30)),
      ),
      AvailabilitySlot(
        start: afternoonWindowDay.add(const Duration(hours: 15, minutes: 30)),
        end: afternoonWindowDay.add(const Duration(hours: 17)),
      ),
      AvailabilitySlot(
        start: eveningWindowDay.add(const Duration(hours: 19)),
        end: eveningWindowDay.add(const Duration(hours: 20, minutes: 30)),
      ),
    ];
  }

  String formatDeadline(DateTime? value) {
    if (value == null) return 'Chưa đặt hạn chót';
    final today = DateTime.now();
    final localValue = value.toLocal();
    final date = DateTime(localValue.year, localValue.month, localValue.day);
    final todayDate = DateTime(today.year, today.month, today.day);
    final dateLabel = date == todayDate
        ? 'Hôm nay'
        : date == todayDate.add(const Duration(days: 1))
            ? 'Ngày mai'
            : date == todayDate.add(const Duration(days: 2))
                ? 'Ngày kia'
                : date.day.toString().padLeft(2, '0') +
                    '/' +
                    date.month.toString().padLeft(2, '0') +
                    '/' +
                    date.year.toString();
    return dateLabel +
        ', ' +
        localValue.hour.toString().padLeft(2, '0') +
        ':' +
        localValue.minute.toString().padLeft(2, '0');
  }

  static final RegExp _availabilityDisqualifyPattern = RegExp(
    r'(?:^|[\s,;.!?])(?:trừ|bận|không|đừng|chưa|giữ|đồng\s+ý|mặc\s+định|hoặc)(?=$|[\s,;.!?])',
    caseSensitive: false,
  );
  static final RegExp _availabilityClauseSplitPattern = RegExp(
    r'\s*(?:,\s*và\s+|\s+và\s+|[;\n]+|,)\s*',
    caseSensitive: false,
  );
  static final RegExp _leadingAvailabilityCuePattern = RegExp(
    r'^(?:(?:tôi|tui|mình|em)\s+)?(?:(?:đổi|sửa|chỉnh)(?:\s+(?:giờ|thời\s+gian|lịch|khung\s+giờ)(?:\s+rảnh)?)?\s+(?:sang|thành|lại\s+thành)|rảnh)\s+',
    caseSensitive: false,
  );
  static const String _dayClausePattern =
      r'(?:(?:(sáng|trưa|chiều|tối|đêm)\s+(hôm\s+nay|nay|ngày\s+mai|mai|ngày\s+kia|kia|ngày\s+mốt|mốt))'
      r'|(hôm\s+nay|ngày\s+mai|ngày\s+kia|ngày\s+mốt|mai|mốt)'
      r'|(?:(sáng|trưa|chiều|tối|đêm)\s+)?(?:ngày\s+)?(\d{1,2})/(\d{1,2})(?:/(\d{4}))?)';
  static const String _hoursClausePattern =
      r'(?:từ\s+)?(\d{1,2})(?::([0-5]\d)|(?:\s*(?:h|giờ)(?:\s*([0-5]\d))?(?:\s*phút)?))\s*'
      r'(?:đến|tới|[-–—])\s*'
      r'(\d{1,2})(?::([0-5]\d)|(?:\s*(?:h|giờ)(?:\s*([0-5]\d))?(?:\s*phút)?))(?:\s+(sáng|trưa|chiều|tối|đêm))?';
  static final RegExp _dayFirstClausePattern = RegExp(
    '^$_dayClausePattern(?:\\s*:\\s*|\\s+)$_hoursClausePattern\$',
    caseSensitive: false,
  );
  static final RegExp _hoursFirstClausePattern = RegExp(
    '^$_hoursClausePattern\\s+$_dayClausePattern\$',
    caseSensitive: false,
  );

  static final RegExp _hoursOnlyClausePattern = RegExp(
    '^$_hoursClausePattern\$',
    caseSensitive: false,
  );

  static int _disambiguateVietnameseHour(int hour, String? period) {
    if (period == null) return hour;
    switch (period.toLowerCase()) {
      case 'chiều':
        return (hour >= 1 && hour <= 7) ? hour + 12 : hour;
      case 'tối':
      case 'đêm':
        return (hour >= 5 && hour <= 11) ? hour + 12 : hour;
      case 'trưa':
        return (hour >= 1 && hour <= 2) ? hour + 12 : hour;
      case 'sáng':
      default:
        return hour;
    }
  }

  static DateTime? _resolveAvailabilityDate({
    required DateTime vnNow,
    String? periodWithRelDay,
    String? plainRelDay,
    String? dayStr,
    String? monthStr,
    String? yearStr,
  }) {
    final vnToday = DateTime.utc(vnNow.year, vnNow.month, vnNow.day);
    final rel = (periodWithRelDay ?? plainRelDay)?.toLowerCase().replaceAll(
          RegExp(r'\s+'),
          ' ',
        );
    if (rel != null) {
      final offset = switch (rel) {
        'hôm nay' || 'nay' => 0,
        'ngày mai' || 'mai' => 1,
        'ngày kia' || 'kia' || 'ngày mốt' || 'mốt' => 2,
        _ => -1,
      };
      if (offset < 0) return null;
      return vnToday.add(Duration(days: offset));
    }
    if (dayStr != null && monthStr != null) {
      final day = int.tryParse(dayStr);
      final month = int.tryParse(monthStr);
      final explicitYear = yearStr == null ? null : int.tryParse(yearStr);
      if (day == null || month == null || month < 1 || month > 12) {
        return null;
      }
      var year = explicitYear ?? vnNow.year;
      if (year < 1970 || year > 9999) return null;
      var resolved = DateTime.utc(year, month, day);
      if (resolved.year != year ||
          resolved.month != month ||
          resolved.day != day) {
        return null;
      }
      if (explicitYear == null &&
          resolved.isBefore(vnToday) &&
          month < vnNow.month) {
        year += 1;
        resolved = DateTime.utc(year, month, day);
        if (resolved.year != year ||
            resolved.month != month ||
            resolved.day != day) {
          return null;
        }
      }
      return resolved;
    }
    return null;
  }

  static AvailabilitySlot? _parseExplicitAvailabilityClause(
    String rawClause,
    DateTime referenceNow,
  ) {
    var clause = rawClause.trim().replaceAll(RegExp(r'[.!]+$'), '').trim();
    clause = clause.replaceFirst(_leadingAvailabilityCuePattern, '').trim();
    if (clause.isEmpty || _availabilityDisqualifyPattern.hasMatch(clause)) {
      return null;
    }
    final dayFirst = _dayFirstClausePattern.firstMatch(clause);
    final hoursFirst =
        dayFirst == null ? _hoursFirstClausePattern.firstMatch(clause) : null;
    final hoursOnly = (dayFirst == null && hoursFirst == null)
        ? _hoursOnlyClausePattern.firstMatch(clause)
        : null;
    final match = dayFirst ?? hoursFirst ?? hoursOnly;
    if (match == null) return null;

    final int hourOffset = dayFirst != null ? 7 : 0;
    final dayPeriod = dayFirst != null
        ? (match[1] ?? match[4])
        : hoursFirst != null
            ? (match[8] ?? match[11])
            : null;
    final hoursPeriod = match[hourOffset + 7];
    final effectivePeriod = dayPeriod ?? hoursPeriod;

    final vn = AvailabilitySlot._inVietnam(referenceNow);
    final vnToday = DateTime.utc(vn.year, vn.month, vn.day);
    final DateTime? explicitDate;
    if (hoursOnly != null) {
      explicitDate = null;
    } else {
      final dayOffset = dayFirst != null ? 0 : 7;
      explicitDate = _resolveAvailabilityDate(
        vnNow: vn,
        periodWithRelDay: match[dayOffset + 2],
        plainRelDay: match[dayOffset + 3],
        dayStr: match[dayOffset + 5],
        monthStr: match[dayOffset + 6],
        yearStr: match[dayOffset + 7],
      );
      if (explicitDate == null) return null;
    }

    final rawStartStr = match[hourOffset + 1] ?? '';
    final rawEndStr = match[hourOffset + 4] ?? '';
    final rawStartHour = int.tryParse(rawStartStr);
    final rawStartMinute = int.tryParse(
          match[hourOffset + 2] ?? match[hourOffset + 3] ?? '0',
        ) ??
        -1;
    final rawEndHour = int.tryParse(rawEndStr);
    final rawEndMinute = int.tryParse(
          match[hourOffset + 5] ?? match[hourOffset + 6] ?? '0',
        ) ??
        -1;
    if (rawStartHour == null ||
        rawEndHour == null ||
        rawStartHour < 0 ||
        rawStartHour > 23 ||
        rawEndHour < 0 ||
        rawEndHour > 23 ||
        rawStartMinute < 0 ||
        rawStartMinute > 59 ||
        rawEndMinute < 0 ||
        rawEndMinute > 59) {
      return null;
    }

    var startHour = _disambiguateVietnameseHour(rawStartHour, effectivePeriod);
    var endHour = _disambiguateVietnameseHour(rawEndHour, effectivePeriod);
    if (effectivePeriod == null) {
      if (!rawStartStr.startsWith('0') && startHour >= 1 && startHour <= 6) {
        startHour += 12;
      } else if ((explicitDate == null || explicitDate == vnToday) &&
          !rawStartStr.startsWith('0') &&
          startHour >= 7 &&
          startHour <= 11) {
        final morningEnd = vnToday.add(Duration(
          hours: endHour - 7,
          minutes: rawEndMinute,
        ));
        if (!morningEnd.isAfter(referenceNow)) {
          startHour += 12;
          if (endHour <= 11) endHour += 12;
        }
      }
      if (endHour <= startHour && rawEndHour >= 1 && rawEndHour <= 11) {
        endHour = rawEndHour + 12;
      }
    }
    if (startHour > 23 || endHour > 23) return null;

    var resolvedDate = explicitDate ?? vnToday;
    var start = resolvedDate.add(Duration(
      hours: startHour - 7,
      minutes: rawStartMinute,
    ));
    var end = resolvedDate.add(Duration(
      hours: endHour - 7,
      minutes: rawEndMinute,
    ));
    if (explicitDate == null &&
        end.isAfter(start) &&
        !end.isAfter(referenceNow)) {
      resolvedDate = vnToday.add(const Duration(days: 1));
      start = resolvedDate.add(Duration(
        hours: startHour - 7,
        minutes: rawStartMinute,
      ));
      end = resolvedDate.add(Duration(
        hours: endHour - 7,
        minutes: rawEndMinute,
      ));
    }
    return AvailabilitySlot(start: start, end: end);
  }

  /// Parse thử 1 cụm khung giờ rảnh đơn lẻ (không ném exception) để lọc chip gợi ý.
  static AvailabilitySlot? tryParseSingleExplicitAvailabilitySlot(
    String text, {
    DateTime? now,
  }) {
    final trimmed = text.trim();
    if (trimmed.isEmpty || _availabilityDisqualifyPattern.hasMatch(trimmed)) {
      return null;
    }
    final parts = trimmed
        .split(_availabilityClauseSplitPattern)
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty)
        .toList(growable: false);
    if (parts.length != 1) return null;
    final slot = _parseExplicitAvailabilityClause(
      parts.single,
      now ?? DateTime.now(),
    );
    if (slot == null || !slot.end.isAfter(slot.start)) return null;
    return slot;
  }

  bool applyExplicitAvailabilityAnswer(String answer, {DateTime? now}) {
    final text = answer.trim();
    if (text.isEmpty || _availabilityDisqualifyPattern.hasMatch(text)) {
      return false;
    }
    final clauses = text
        .split(_availabilityClauseSplitPattern)
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty)
        .toList(growable: false);
    if (clauses.isEmpty) return false;
    final referenceNow = now ?? DateTime.now();
    final parsed = <AvailabilitySlot>[];
    for (final clause in clauses) {
      final slot = _parseExplicitAvailabilityClause(clause, referenceNow);
      if (slot == null) return false;
      parsed.add(slot);
    }
    for (final slot in parsed) {
      if (!slot.end.isAfter(slot.start) || !slot.end.isAfter(referenceNow)) {
        throw const ApiException(
            'Chọn khung giờ còn hiệu lực, kết thúc sau giờ bắt đầu.');
      }
      if (_deadline case final deadline? when slot.end.isAfter(deadline)) {
        throw const ApiException('Giờ kết thúc phải trước hoặc bằng hạn chót.');
      }
    }
    setAvailabilitySlots(parsed);
    return true;
  }

  static DateTime defaultQuickDeadline({DateTime? now}) {
    final ref = (now ?? DateTime.now()).toLocal();
    return DateTime(ref.year, ref.month, ref.day + 1, 18, 0);
  }

  static AvailabilitySlot defaultQuickAvailability({
    DateTime? deadline,
    DateTime? now,
    DateTime? preferredDay,
  }) {
    final ref = now ?? DateTime.now();
    final vn = AvailabilitySlot._inVietnam(ref);
    final vnToday = DateTime.utc(vn.year, vn.month, vn.day);
    final deadlineUtc = deadline?.toUtc();

    if (preferredDay != null) {
      final vnPrefDay = DateTime.utc(
        preferredDay.year,
        preferredDay.month,
        preferredDay.day,
      );
      final dlVnDay = deadlineUtc == null
          ? null
          : (() {
              final dlVn = AvailabilitySlot._inVietnam(deadlineUtc);
              return DateTime.utc(dlVn.year, dlVn.month, dlVn.day);
            })();
      final prefBeforeDeadlineDay =
          dlVnDay == null || !vnPrefDay.isAfter(dlVnDay);
      if (!vnPrefDay.isBefore(vnToday) && prefBeforeDeadlineDay) {
        final candidates = vnPrefDay == vnToday
            ? [
                (
                  start: vnPrefDay.add(const Duration(hours: 19 - 7, minutes: 30)),
                  end: vnPrefDay.add(const Duration(hours: 21 - 7, minutes: 30)),
                ),
                (
                  start: vnPrefDay.add(const Duration(hours: 14 - 7)),
                  end: vnPrefDay.add(const Duration(hours: 16 - 7)),
                ),
                (
                  start: vnPrefDay.add(const Duration(hours: 9 - 7)),
                  end: vnPrefDay.add(const Duration(hours: 11 - 7)),
                ),
              ]
            : [
                (
                  start: vnPrefDay.add(const Duration(hours: 9 - 7)),
                  end: vnPrefDay.add(const Duration(hours: 11 - 7)),
                ),
                (
                  start: vnPrefDay.add(const Duration(hours: 14 - 7)),
                  end: vnPrefDay.add(const Duration(hours: 16 - 7)),
                ),
                (
                  start: vnPrefDay.add(const Duration(hours: 19 - 7, minutes: 30)),
                  end: vnPrefDay.add(const Duration(hours: 21 - 7, minutes: 30)),
                ),
              ];
        for (final slot in candidates) {
          if (slot.start.isAfter(ref) &&
              (deadlineUtc == null || !slot.end.isAfter(deadlineUtc))) {
            return AvailabilitySlot(start: slot.start, end: slot.end);
          }
        }
        if (deadlineUtc != null &&
            deadlineUtc.isAfter(ref) &&
            dlVnDay == vnPrefDay) {
          final dayFloor = vnPrefDay == vnToday
              ? ref.toUtc().add(const Duration(minutes: 5))
              : vnPrefDay.subtract(const Duration(hours: 7));
          final desiredStart = deadlineUtc.subtract(const Duration(hours: 2));
          final start =
              desiredStart.isAfter(dayFloor) ? desiredStart : dayFloor;
          if (deadlineUtc.isAfter(start)) {
            return AvailabilitySlot(start: start, end: deadlineUtc);
          }
        }
      }
    }

    final tonightStart =
        vnToday.add(const Duration(hours: 19 - 7, minutes: 30));
    final tonightEnd = tonightStart.add(const Duration(hours: 2));
    if (tonightStart.isAfter(ref) &&
        (deadlineUtc == null || !tonightEnd.isAfter(deadlineUtc))) {
      return AvailabilitySlot(start: tonightStart, end: tonightEnd);
    }

    final tomorrowStart = vnToday.add(const Duration(days: 1, hours: 9 - 7));
    final tomorrowEnd = tomorrowStart.add(const Duration(hours: 2));
    if (tomorrowEnd.isAfter(ref) &&
        (deadlineUtc == null || !tomorrowEnd.isAfter(deadlineUtc))) {
      return AvailabilitySlot(start: tomorrowStart, end: tomorrowEnd);
    }

    if (deadlineUtc != null && deadlineUtc.isAfter(ref)) {
      final minStart = ref.toUtc().add(const Duration(minutes: 5));
      final desiredStart = deadlineUtc.subtract(const Duration(hours: 2));
      final start = desiredStart.isAfter(minStart) ? desiredStart : ref.toUtc();
      if (deadlineUtc.isAfter(start)) {
        return AvailabilitySlot(start: start, end: deadlineUtc);
      }
    }
    return AvailabilitySlot(start: tomorrowStart, end: tomorrowEnd);
  }

  static bool hasDateOrTimeHint(String text) => RegExp(
        r'hạn|trước|deadline|nộp|thứ\s*[2-7]|chủ\s*nhật|\bcn\b|ngày\s*(?:mai|kia|mốt|\d)|hôm\s*nay|(?:sáng|trưa|chiều|tối)\s+(?:nay|mai|kia|mốt)|tuần|\d{1,2}/\d{1,2}',
        caseSensitive: false,
      ).hasMatch(text);

  static bool hasAvailabilityHint(String text) => RegExp(
        r'rảnh|trống|từ\s+\d|buổi\s+(?:sáng|trưa|chiều|tối)',
        caseSensitive: false,
      ).hasMatch(text);

  static final RegExp _rangeTimePattern = RegExp(
    r'\d{1,2}(?::[0-5]\d|\s*(?:h|giờ)(?:\s*[0-5]\d)?)?\s*(?:đến|tới|[-–—])\s*\d{1,2}',
    caseSensitive: false,
  );
  static final RegExp _deadlineCuePattern = RegExp(
    r'\b(?:hạn(?:\s+chót)?|deadline|trước(?:\s+lúc)?|nộp(?:\s+trước)?)\b',
    caseSensitive: false,
  );
  static final RegExp _deadlineTimeFirstPattern = RegExp(
    r'^(?:(?:hạn(?:\s+chót)?|deadline|trước|nộp(?:\s+trước)?)(?:\s+lúc)?\s+)?'
    r'(?:lúc\s+)?(\d{1,2})(?::([0-5]\d)|(?:\s*(?:h|giờ)(?:\s*([0-5]\d))?(?:\s*phút)?))'
    r'(?:\s+(sáng|trưa|chiều|tối|đêm))?'
    r'(?:\s+(?:(hôm\s+nay|nay|ngày\s+mai|mai|ngày\s+kia|kia|ngày\s+mốt|mốt)'
    r'|(?:ngày\s+)?(\d{1,2})/(\d{1,2})(?:/(\d{4}))?))?$',
    caseSensitive: false,
  );
  static final RegExp _deadlineDayFirstPattern = RegExp(
    r'^(?:(?:hạn(?:\s+chót)?|deadline|trước|nộp(?:\s+trước)?)(?:\s+lúc)?\s+)?'
    r'(?:(sáng|trưa|chiều|tối|đêm)\s+)?'
    r'(?:(hôm\s+nay|nay|ngày\s+mai|mai|ngày\s+kia|kia|ngày\s+mốt|mốt)'
    r'|(?:ngày\s+)?(\d{1,2})/(\d{1,2})(?:/(\d{4}))?)'
    r'(?:\s+(?:lúc\s+)?(\d{1,2})(?::([0-5]\d)|(?:\s*(?:h|giờ)(?:\s*([0-5]\d))?(?:\s*phút)?))(?:\s+(sáng|trưa|chiều|tối|đêm))?)?$',
    caseSensitive: false,
  );

  /// Parse thử 1 cụm hạn chót tiếng Việt do người dùng nhập ở màn Tóm tắt
  /// (ví dụ `"18:00 ngày mai"`, `"trước 21h tối nay"`, `"ngày mai"`, `"15/12 18:00"`).
  static DateTime? tryParseExplicitDeadline(
    String text, {
    DateTime? now,
  }) {
    final cleaned = text.trim().replaceAll(RegExp(r'[.!]+$'), '').trim();
    if (cleaned.isEmpty || _rangeTimePattern.hasMatch(cleaned)) return null;
    if (cleaned.toLowerCase().contains('rảnh') &&
        !_deadlineCuePattern.hasMatch(cleaned)) {
      return null;
    }
    final refNow = now ?? DateTime.now();
    final vn = AvailabilitySlot._inVietnam(refNow);
    final vnToday = DateTime.utc(vn.year, vn.month, vn.day);

    final timeFirst = _deadlineTimeFirstPattern.firstMatch(cleaned);
    final dayFirst =
        timeFirst == null ? _deadlineDayFirstPattern.firstMatch(cleaned) : null;
    if (timeFirst == null && dayFirst == null) return null;

    int? rawHour;
    int minute = 0;
    String rawHourStr = '';
    String? period;
    DateTime? explicitDate;

    if (timeFirst != null) {
      rawHourStr = timeFirst[1] ?? '';
      rawHour = int.tryParse(rawHourStr);
      minute = int.tryParse(timeFirst[2] ?? timeFirst[3] ?? '0') ?? 0;
      period = timeFirst[4];
      if (timeFirst[5] != null || timeFirst[6] != null) {
        explicitDate = _resolveAvailabilityDate(
          vnNow: vn,
          plainRelDay: timeFirst[5],
          dayStr: timeFirst[6],
          monthStr: timeFirst[7],
          yearStr: timeFirst[8],
        );
        if (explicitDate == null) return null;
      }
    } else if (dayFirst != null) {
      final leadingPeriod = dayFirst[1];
      explicitDate = _resolveAvailabilityDate(
        vnNow: vn,
        plainRelDay: dayFirst[2],
        dayStr: dayFirst[3],
        monthStr: dayFirst[4],
        yearStr: dayFirst[5],
      );
      if (explicitDate == null) return null;
      if (dayFirst[6] != null) {
        rawHourStr = dayFirst[6] ?? '';
        rawHour = int.tryParse(rawHourStr);
        minute = int.tryParse(dayFirst[7] ?? dayFirst[8] ?? '0') ?? 0;
        period = dayFirst[9] ?? leadingPeriod;
      } else {
        rawHour = switch (leadingPeriod?.toLowerCase()) {
          'sáng' => 11,
          'trưa' => 12,
          'chiều' => 17,
          'tối' || 'đêm' => 21,
          _ => 18,
        };
        rawHourStr = rawHour.toString();
      }
    }

    if (rawHour == null ||
        rawHour < 0 ||
        rawHour > 23 ||
        minute < 0 ||
        minute > 59) {
      return null;
    }
    var hour = _disambiguateVietnameseHour(rawHour, period);
    if (period == null &&
        !rawHourStr.startsWith('0') &&
        hour >= 1 &&
        hour <= 6) {
      hour += 12;
    }
    if (hour > 23) return null;

    var resolvedDate = explicitDate ?? vnToday;
    var candidateUtc = resolvedDate.add(Duration(
      hours: hour - 7,
      minutes: minute,
    ));
    if (explicitDate == null && !candidateUtc.isAfter(refNow)) {
      resolvedDate = vnToday.add(const Duration(days: 1));
      candidateUtc = resolvedDate.add(Duration(
        hours: hour - 7,
        minutes: minute,
      ));
    }
    if (!candidateUtc.isAfter(refNow)) return null;
    return candidateUtc.toLocal();
  }

  /// Áp dụng câu trả lời hỗn hợp từ hộp "Cần bổ sung" (hạn chót và/hoặc giờ rảnh)
  /// thẳng vào bản nháp cục bộ trước khi PATCH, giúp mở khóa `can_plan` ngay.
  bool applyClarificationAnswerLocally(
    String answer, {
    DateTime? now,
    bool needDeadline = false,
    bool needAvailability = false,
  }) {
    final text = answer.trim();
    if (text.isEmpty) return false;
    final refNow = now ?? DateTime.now();
    final clauses = text
        .split(_availabilityClauseSplitPattern)
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty)
        .toList(growable: false);
    if (clauses.isEmpty) return false;

    DateTime? parsedDeadline;
    final parsedSlots = <AvailabilitySlot>[];
    for (final clause in clauses) {
      if (needAvailability &&
          !_availabilityDisqualifyPattern.hasMatch(clause)) {
        final slot = _parseExplicitAvailabilityClause(clause, refNow);
        if (slot != null &&
            slot.end.isAfter(slot.start) &&
            slot.end.isAfter(refNow)) {
          parsedSlots.add(slot);
          continue;
        }
      }
      if (needDeadline && _deadline == null && parsedDeadline == null) {
        final dl = tryParseExplicitDeadline(clause, now: refNow);
        if (dl != null) {
          parsedDeadline = dl;
          continue;
        }
      }
    }
    if (parsedDeadline == null && parsedSlots.isEmpty) return false;

    final effectiveDeadline = parsedDeadline ?? _deadline;
    for (final slot in parsedSlots) {
      if (effectiveDeadline != null && slot.end.isAfter(effectiveDeadline)) {
        throw const ApiException(
          'Giờ kết thúc phải trước hoặc bằng hạn chót.',
        );
      }
    }
    var changed = false;
    if (parsedDeadline != null) {
      setDeadline(parsedDeadline);
      changed = true;
    }
    for (final slot in parsedSlots) {
      addAvailabilitySlot(slot);
      changed = true;
    }
    return changed;
  }

  /// Tự điền hạn & giờ rảnh mặc định khi người dùng chưa nhập (tối ưu cho việc lặp hàng tuần).
  bool applyQuickDefaultsIfMissing({
    DateTime? now,
    bool respectTextHints = false,
    bool fillScopeFromTitle = false,
  }) {
    var changed = false;
    final ref = now ?? DateTime.now();
    if (_deadline == null &&
        (!respectTextHints || !hasDateOrTimeHint(inputText))) {
      final pref = _preferredDay;
      final todayLocal = DateTime(ref.year, ref.month, ref.day);
      DateTime? prefDeadline;
      if (pref != null &&
          !DateTime(pref.year, pref.month, pref.day).isBefore(todayLocal)) {
        final d18 = DateTime(pref.year, pref.month, pref.day, 18, 0);
        if (d18.isAfter(ref)) {
          prefDeadline = d18;
        } else {
          final d2330 = DateTime(pref.year, pref.month, pref.day, 23, 30);
          if (d2330.isAfter(ref)) prefDeadline = d2330;
        }
      }
      setDeadline(prefDeadline ?? defaultQuickDeadline(now: ref));
      changed = true;
    }
    if (!hasAvailability &&
        (!respectTextHints || !hasAvailabilityHint(inputText))) {
      addAvailabilitySlot(
        defaultQuickAvailability(
          deadline: _deadline,
          now: ref,
          preferredDay: _preferredDay,
        ),
      );
      changed = true;
    }
    if (fillScopeFromTitle &&
        _scope.trim().isEmpty &&
        _title.trim().isNotEmpty) {
      setScope(_title.trim());
      changed = true;
    }
    return changed;
  }

  /// Prefill only explicit, single clauses in free text. Other wording still
  /// goes through the normal analysis flow, and existing form values win.
  void fillExplicitPlanningInput({DateTime? now}) {
    final input = inputText;
    final refNow = now ?? DateTime.now();
    final vn = AvailabilitySlot._inVietnam(refNow);
    final day = DateTime.utc(vn.year, vn.month, vn.day);
    const periodWord = r'(sáng|trưa|chiều|tối|đêm)';
    const relativeDay =
        r'(hôm\s+nay|nay|ngày\s+mai|mai|ngày\s+kia|kia|ngày\s+mốt|mốt)';
    const timeToken =
        r'(\d{1,2})(?::([0-5]\d)|(?:\s*(?:h|giờ)(?:\s*([0-5]\d))?(?:\s*phút)?))';
    const clauseStart = r'(?:^|[.!?\n]\s*)';
    const clauseEnd = r'\s*(?:[.!?\n]|$)';

    RegExpMatch? single(String pattern) {
      final matches = RegExp(pattern, caseSensitive: false).allMatches(input);
      final iterator = matches.iterator;
      if (!iterator.moveNext()) return null;
      final match = iterator.current;
      return iterator.moveNext() ? null : match;
    }

    final deadlineMatch = single(
      '$clauseStart(?:Hạn(?:\\s+chót)?|Deadline|Trước)(?:\\s+lúc)?\\s+'
      '$timeToken(?:\\s+$periodWord)?(?:\\s+$relativeDay)?$clauseEnd',
    );
    if (_deadline == null && deadlineMatch != null) {
      final rawHourStr = deadlineMatch[1] ?? '';
      final rawHour = int.tryParse(rawHourStr);
      final minute =
          int.tryParse(deadlineMatch[2] ?? deadlineMatch[3] ?? '0') ?? 0;
      final period = deadlineMatch[4];
      final rel = deadlineMatch[5]?.toLowerCase().replaceAll(
            RegExp(r'\s+'),
            ' ',
          );
      if (rawHour != null && rawHour >= 0 && rawHour <= 23 && minute <= 59) {
        var hour = _disambiguateVietnameseHour(rawHour, period);
        if (period == null &&
            !rawHourStr.startsWith('0') &&
            hour >= 1 &&
            hour <= 6) {
          hour += 12;
        }
        if (hour <= 23) {
          final days = switch (rel) {
            'ngày mai' || 'mai' => 1,
            'ngày kia' || 'kia' || 'ngày mốt' || 'mốt' => 2,
            _ => 0,
          };
          var end = day.add(Duration(
            days: days,
            hours: hour - 7,
            minutes: minute,
          ));
          if (rel == null && !end.isAfter(refNow)) {
            end = end.add(const Duration(days: 1));
          }
          if (end.isAfter(refNow)) setDeadline(end.toLocal());
        }
      }
    }

    final available = single(
      '(?:^|[.!?,;\\n]\\s*)(?:(?:tôi|mình|em|tui)\\s+)?rảnh\\s+([^.!?\\n]+)$clauseEnd',
    );
    if (!hasAvailability && available != null) {
      try {
        applyExplicitAvailabilityAnswer(available[1]!, now: refNow);
      } on ApiException {
        // Leave invalid ranges to the summary review.
      }
    }

    final scope = single(
      r'(?:^|[.!?\n]\s*)Đầu ra\s*(?:là\s+|:\s*)(.+?)(?=[.!?](?:\s|$)|\n|$)',
    );
    if (_scope.trim().isEmpty && scope != null) setScope(scope[1]!.trim());
  }

  void setTitle(
    String value, {
    bool fromVoice = false,
    bool lowConfidence = false,
  }) {
    final nextLowConfidence = fromVoice ? lowConfidence : false;
    if (inputText.trim() == value.trim()) {
      if (fromVoice || _isVoiceLowConfidence != nextLowConfidence) {
        _isVoiceLowConfidence = nextLowConfidence;
        if (fromVoice && value.trim().isNotEmpty) {
          _entrySource = 'voice';
        }
        unawaited(_persist());
        notifyListeners();
      }
      return;
    }
    _isVoiceLowConfidence = nextLowConfidence;
    if (_draft != null) {
      _scope = '';
      _deadline = null;
      _preferredDay = null;
      _availabilitySlots = const [];
      _previousClearedSlots = const [];
      _availabilityCleared = false;
    }
    _entrySource =
        fromVoice || (_entrySource == 'voice' && value.trim().isNotEmpty)
            ? 'voice'
            : 'text';
    if (_title != value) {
      _candidate = null;
      _confirmedTask = null;
      _planLocked = false;
    }
    _title = value;
    _rawInputText = value;
    _confirmed = false;
    _changed();
  }

  void setScope(String value) {
    if (_scope == value) return;
    if (_scope != value) _candidate = null;
    _scope = value;
    _confirmed = false;
    _changed();
  }

  void setSummaryTitle(String value) {
    if (_title == value) return;
    _title = value;
    _candidate = null;
    _confirmed = false;
    _changed();
  }

  void setDeadline(DateTime value) {
    if (_deadline == value) return;
    if (_deadline != value) _candidate = null;
    _deadline = value;
    _confirmed = false;
    _changed();
  }

  void setPreferredDay(DateTime? value) {
    final normalized =
        value == null ? null : DateTime(value.year, value.month, value.day);
    if (_preferredDay == normalized) return;
    _preferredDay = normalized;
    _changed();
  }

  static bool _sameVnDay(DateTime a, DateTime b) {
    final va = AvailabilitySlot._inVietnam(a);
    final vb = AvailabilitySlot._inVietnam(b);
    return va.year == vb.year && va.month == vb.month && va.day == vb.day;
  }

  /// Merge overlaps and adjacent manual slots. Preserve a Calendar boundary
  /// so a neighboring manual slot is never attributed to that calendar.
  static List<AvailabilitySlot> normalizeAvailabilitySlots(
    Iterable<AvailabilitySlot> raw,
  ) {
    final valid = [
      for (final slot in raw)
        if (slot.end.isAfter(slot.start))
          AvailabilitySlot(
            start: slot.start.toUtc(),
            end: slot.end.toUtc(),
            selection: slot.selection?.start == slot.start.toUtc() &&
                    slot.selection?.end == slot.end.toUtc()
                ? slot.selection
                : null,
          ),
    ]..sort((a, b) {
        final byStart = a.start.compareTo(b.start);
        return byStart != 0 ? byStart : a.end.compareTo(b.end);
      });

    final merged = <AvailabilitySlot>[];
    for (final slot in valid) {
      if (merged.isEmpty) {
        merged.add(slot);
        continue;
      }
      final last = merged.last;
      final sameDay = _sameVnDay(last.start, slot.start) &&
          _sameVnDay(last.start, last.end) &&
          _sameVnDay(slot.start, slot.end);
      final adjacentManual = slot.start == last.end &&
          last.selection == null &&
          slot.selection == null;
      if (sameDay && (slot.start.isBefore(last.end) || adjacentManual)) {
        final newEnd = slot.end.isAfter(last.end) ? slot.end : last.end;
        merged[merged.length - 1] = AvailabilitySlot(
          start: last.start,
          end: newEnd,
          selection: (newEnd == last.end ? last.selection : null) ??
              (last.start == slot.start && newEnd == slot.end
                  ? slot.selection
                  : null),
        );
      } else {
        merged.add(slot);
      }
    }
    return merged;
  }

  void setAvailability(AvailabilitySlot value) {
    setAvailabilitySlots([value]);
  }

  void addAvailabilitySlot(AvailabilitySlot value) {
    setAvailabilitySlots([...editableAvailabilitySlots, value]);
  }

  void updateAvailabilitySlotAt(int index, AvailabilitySlot updated) {
    if (!updated.end.isAfter(updated.start)) return;
    final existing = List<AvailabilitySlot>.of(editableAvailabilitySlots);
    if (index < 0 || index >= existing.length) return;
    final original = existing[index];
    if (updated.start.isAtSameMomentAs(original.start) &&
        updated.end.isAtSameMomentAs(original.end)) {
      return;
    }
    existing[index] = updated;
    final deduped = <AvailabilitySlot>[];
    for (final slot in existing) {
      final dup = deduped.any(
        (item) =>
            item.start.isAtSameMomentAs(slot.start) &&
            item.end.isAtSameMomentAs(slot.end),
      );
      if (!dup) deduped.add(slot);
    }
    deduped.sort((a, b) => a.start.compareTo(b.start));
    setAvailabilitySlots(deduped);
  }

  void addAvailabilitySlots(Iterable<AvailabilitySlot> values) {
    final existing = List<AvailabilitySlot>.of(editableAvailabilitySlots);
    var added = false;
    for (final value in values) {
      if (!value.end.isAfter(value.start)) continue;
      final duplicate = existing.any(
        (slot) =>
            slot.start.isAtSameMomentAs(value.start) &&
            slot.end.isAtSameMomentAs(value.end),
      );
      if (!duplicate) {
        existing.add(value);
        added = true;
      }
    }
    if (!added) return;
    existing.sort((a, b) => a.start.compareTo(b.start));
    setAvailabilitySlots(existing);
  }

  void removeAvailabilitySlotAt(int index) {
    final existing = List<AvailabilitySlot>.of(editableAvailabilitySlots);
    if (index < 0 || index >= existing.length) return;
    existing.removeAt(index);
    if (existing.isEmpty) {
      clearAvailability();
    } else {
      setAvailabilitySlots(existing);
    }
  }

  void setAvailabilitySlots(List<AvailabilitySlot> values) {
    _availabilitySlots = List<AvailabilitySlot>.unmodifiable(
      normalizeAvailabilitySlots(values),
    );
    _previousClearedSlots = const [];
    _availabilityCleared = false;
    _candidate = null;
    _confirmed = false;
    _changed();
  }

  AvailabilitySlot? clearAvailability() {
    if (!hasAvailability) return null;
    final previous = availability;
    _previousClearedSlots = List<AvailabilitySlot>.of(_availabilitySlots);
    _availabilitySlots = const [];
    _availabilityCleared = true;
    _candidate = null;
    _confirmed = false;
    _changed();
    return previous;
  }

  void undoClearAvailability(AvailabilitySlot? previous) {
    if (!_availabilityCleared) return;
    _availabilitySlots = _previousClearedSlots.isNotEmpty
        ? List<AvailabilitySlot>.of(_previousClearedSlots)
        : (previous == null ? const [] : [previous]);
    _previousClearedSlots = const [];
    _availabilityCleared = false;
    _candidate = null;
    _confirmed = false;
    _changed();
  }

  void setVoiceQuestion(String value) {
    _voiceQuestion = value;
    notifyListeners();
  }

  void extendDeadlineByOneHour({int hours = 1}) {
    final deadline = _deadline;
    if (deadline == null) return;
    final base = deadline.isAfter(DateTime.now()) ? deadline : DateTime.now();
    setDeadline(base.add(Duration(hours: hours)));
  }

  void saveDraft() {
    if (_title.trim().isEmpty) return;
    _draftSaved = true;
    unawaited(_persist());
    notifyListeners();
  }

  void confirmTask() {
    _confirmed = true;
    _draftSaved = false;
    unawaited(_persist());
    notifyListeners();
  }

  Future<void> restoreDraft() async {
    final revision = _editRevision;
    try {
      final value = await _accept(_storage.read(key: _storageKey), revision);
      if (value == null) return;
      final data = jsonDecode(value) as Map<String, dynamic>;
      _title = data['title'] as String? ?? '';
      _rawInputText = data['raw_input_text'] as String? ?? _title;
      _scope = data['scope'] as String? ?? '';
      final deadline = data['deadline'] as String?;
      _deadline = deadline == null ? null : DateTime.tryParse(deadline);
      final preferredDay = data['preferred_day'] as String?;
      _preferredDay =
          preferredDay == null ? null : DateTime.tryParse(preferredDay);
      final rawSlots = data['availability_slots'];
      if (rawSlots is List && rawSlots.isNotEmpty) {
        _availabilitySlots = List<AvailabilitySlot>.unmodifiable(
          normalizeAvailabilitySlots([
            for (final item in rawSlots.whereType<Map>())
              if (item['start'] is String && item['end'] is String)
                AvailabilitySlot(
                  start: DateTime.parse(item['start'] as String),
                  end: DateTime.parse(item['end'] as String),
                  selection: parseCalendarSelection(item['selection']),
                ),
          ]),
        );
      } else {
        final start = data['availability_start'] as String?;
        final end = data['availability_end'] as String?;
        _availabilitySlots = start == null || end == null
            ? const []
            : List<AvailabilitySlot>.unmodifiable(
                normalizeAvailabilitySlots([
                  AvailabilitySlot(
                    start: DateTime.parse(start),
                    end: DateTime.parse(end),
                  ),
                ]),
              );
      }
      _previousClearedSlots = const [];
      _availabilityCleared = data['availability_cleared'] as bool? ?? false;
      _entrySource = data['entry_source'] == 'voice' ? 'voice' : 'text';
      _isVoiceLowConfidence = false;
      _draftSaved = data['draft_saved'] as bool? ?? true;
      _confirmed = data['confirmed'] as bool? ?? false;
      _decompositionChoice = data['decomposition_choice'] as String?;
      _planLocked = data['plan_locked'] as bool? ?? false;
      _calendarSyncState = data['calendar_sync_state'] as String?;
      _confirmedScheduleRevision = data['confirmed_schedule_revision'] as int?;
      _planSavedForLater = data['plan_saved_for_later'] as bool? ?? false;
      // A cached Task is not proof of a backend confirmation. It is restored
      // only after GET /tasks/{task_id} succeeds in restoreBackendState().
      _confirmedTask = null;
      _confirmed = false;
      _planLocked = false;
      _candidate = null;
      var draftId = data['backend_draft_id'] as String?;
      final candidateId = data['backend_candidate_id'] as String?;
      _clientDraftId = data['client_draft_id'] as String?;
      _clientDraftFingerprint = data['client_draft_fingerprint'] as String?;
      if (draftId == null && _clientDraftId != null) {
        final drafts = await _accept(_planningApi.listDrafts(), revision);
        final match = drafts.where(
          (item) => item.clientDraftId == _clientDraftId,
        );
        if (match.isNotEmpty) {
          _draft = match.first;
          draftId = _draft!.draftId;
        }
      }
      if (draftId != null && _draft?.draftId != draftId) {
        _draft = PlanningDraftModel(
          draftId: draftId,
          clientDraftId: _clientDraftId ?? '',
          stage: data['backend_draft_stage'] as String? ?? 'collecting',
          summary: const {},
          summaryRevision: data['summary_revision'] as int? ?? 0,
          planningInputRevision: data['planning_input_revision'] as int? ?? 0,
          inputSource: 'text',
        );
      }
      if (candidateId != null) {
        // Candidate is reloaded from the API by restoreBackendState().
        _candidate = null;
      }
      notifyListeners();
    } catch (_) {
      // A damaged local draft should not prevent the app from opening.
    }
  }

  Future<void> deleteCurrentDraft() async {
    if (_isApiBusy) return;
    final draft = _draft;
    if (draft != null && !_isConfirmedDraft(draft)) {
      _isApiBusy = true;
      _apiError = null;
      notifyListeners();
      try {
        await _planningApi.deleteDraft(draft.draftId);
      } on ApiException catch (error) {
        if (error.isConfirmedDraftTransition) {
          _isApiBusy = false;
          clearDraft();
          return;
        }
        if (error.statusCode != 404) {
          _isApiBusy = false;
          _apiError = error.message;
          notifyListeners();
          rethrow;
        }
      } finally {
        _isApiBusy = false;
      }
    }
    clearDraft();
  }

  void clearApiError() {
    if (_apiError == null) return;
    _apiError = null;
    notifyListeners();
  }

  void clearConfirmedTaskIfMatches(String taskId) {
    final matchesConfirmed = _confirmedTask?.taskId == taskId;
    final matchesDraft = _draft?.confirmedTaskId == taskId;
    if (!matchesConfirmed && !matchesDraft) return;
    clearDraft();
  }

  Future<List<PlanningDraftModel>> fetchOpenDrafts() async {
    final all = await _planningApi.listDrafts();
    return all
        .where((d) =>
            (d.confirmedTaskId == null || d.confirmedTaskId!.isEmpty) &&
            d.stage != 'confirmed' &&
            d.stage != 'discarded')
        .toList(growable: false);
  }

  Future<void> openServerDraft(PlanningDraftModel draft) async {
    _editRevision++;
    _activeOperation = null;
    _isApiBusy = false;
    _apiError = null;
    _draft = draft;
    _resetCalendarReviews();
    _clientDraftId =
        draft.clientDraftId.isNotEmpty ? draft.clientDraftId : null;
    _clientDraftFingerprint = null;
    _entrySource = draft.inputSource;
    _rawInputText = draft.rawInput ?? '';
    _title = conciseDraftTitle(draft.title, draft.rawInput ?? '');
    _scope = draft.scope;
    _deadline = null;
    _preferredDay = null;
    _availabilitySlots = const [];
    _previousClearedSlots = const [];
    _availabilityCleared = false;
    _applyDraftSummary();
    _candidate = null;
    _confirmedTask = null;
    _calendarSyncState = null;
    _confirmedScheduleRevision = null;
    _needsFeasibilityRecheck = false;
    _planLocked = false;
    _planSavedForLater = false;
    _confirmed = false;
    _draftSaved = true;
    final candidateId = draft.candidateRef?['candidate_id'] as String?;
    if (candidateId != null && candidateId.isNotEmpty) {
      try {
        _candidate = await _planningApi.getCandidate(candidateId);
      } on ApiException {
        // Keep draft usable even if candidate cannot be fetched.
      }
    }
    await _persist();
    notifyListeners();
  }

  Future<void> deleteDraftById(String draftId) async {
    if (_isApiBusy) return;
    _isApiBusy = true;
    _apiError = null;
    notifyListeners();
    try {
      try {
        await _planningApi.deleteDraft(draftId);
      } on ApiException catch (error) {
        if (error.isConfirmedDraftTransition) {
          _apiError = 'Bản nháp này đã được chốt thành công việc.';
          unawaited(restoreBackendState());
          notifyListeners();
          rethrow;
        }
        if (error.statusCode != 404) {
          _apiError = error.message;
          notifyListeners();
          rethrow;
        }
      }
    } finally {
      _isApiBusy = false;
    }
    if (_draft?.draftId == draftId) {
      clearDraft();
    } else {
      notifyListeners();
    }
  }

  void clearDraft() {
    _editRevision++;
    _activeOperation = null;
    _isApiBusy = false;
    _apiError = null;
    _clientDraftId = null;
    _clientDraftFingerprint = null;
    _voiceQuestion = '';
    _decompositionChoice = null;
    _title = '';
    _rawInputText = '';
    _entrySource = 'text';
    _isVoiceLowConfidence = false;
    _scope = '';
    _deadline = null;
    _preferredDay = null;
    _availabilitySlots = const [];
    _previousClearedSlots = const [];
    _availabilityCleared = false;
    _draftSaved = false;
    _confirmed = false;
    _draft = null;
    _resetCalendarReviews();
    _candidate = null;
    _confirmedTask = null;
    _calendarSyncState = null;
    _confirmedScheduleRevision = null;
    _needsFeasibilityRecheck = false;
    _planLocked = false;
    _planSavedForLater = false;
    unawaited(_deleteDraft());
    notifyListeners();
  }

  void _changed() {
    _editRevision++;
    _draftSaved = _title.trim().isNotEmpty;
    unawaited(_persist());
    notifyListeners();
  }

  Future<void> _persist() async {
    if (_title.trim().isEmpty) {
      await _deleteDraft();
      return;
    }
    final revision = _editRevision;
    final data = <String, Object?>{
      'title': _title,
      'raw_input_text': _rawInputText,
      'entry_source': _entrySource,
      'scope': _scope,
      'deadline': _deadline?.toIso8601String(),
      'preferred_day': _preferredDay?.toIso8601String(),
      'availability_start': availability?.start.toIso8601String(),
      'availability_end': availability?.end.toIso8601String(),
      'availability_slots': [
        for (final slot in _availabilitySlots)
          {
            'start': slot.start.toIso8601String(),
            'end': slot.end.toIso8601String(),
            if (slot.selection case final source?) 'selection': source.toJson(),
          },
      ],
      'availability_cleared': _availabilityCleared,
      'draft_saved': _draftSaved,
      'confirmed': _confirmed,
      'decomposition_choice': _decompositionChoice,
      'plan_locked': _planLocked,
      'plan_saved_for_later': _planSavedForLater,
      'confirmed_task': _confirmedTask?.toJson(),
      'calendar_sync_state': _calendarSyncState,
      'confirmed_schedule_revision': _confirmedScheduleRevision,
      'backend_draft_id': _draft?.draftId,
      'client_draft_id': _clientDraftId,
      'client_draft_fingerprint': _clientDraftFingerprint,
      'backend_draft_stage': _draft?.stage,
      'backend_candidate_id': _candidate?.candidateId,
      'summary_revision': _draft?.summaryRevision,
      'planning_input_revision': _draft?.planningInputRevision,
    };
    try {
      final encoded = jsonEncode(data);
      final write = _storageTail.then(
        (_) => _storage.write(key: _storageKey, value: encoded),
      );
      _storageTail = write.catchError((Object _) {});
      await write;
      if (!_disposed &&
          revision == _editRevision &&
          _savedEditRevision != revision) {
        _savedEditRevision = revision;
        notifyListeners();
      }
    } catch (_) {
      // Local storage may be unavailable in an unsupported browser context.
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _editRevision++;
    super.dispose();
  }

  Future<void> _deleteDraft() async {
    try {
      final write = _storageTail.then((_) => _storage.delete(key: _storageKey));
      _storageTail = write.catchError((Object _) {});
      await write;
    } catch (_) {
      // The in-memory flow remains usable if local storage is unavailable.
    }
  }
}
