import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable, visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../core/api_client.dart';
import '../core/responsive_layout.dart';
import '../core/theme.dart';
import '../providers/task_provider.dart';
import '../providers/focus_provider.dart';
import '../providers/streak_provider.dart';
import '../providers/theme_provider.dart';
import '../models/focus_session_model.dart';
import '../services/candidate_timing.dart';
import '../services/schedule_service.dart';
import 'focus_review_screens.dart';
import 'focus_screen.dart';
import '../widgets/melbel_artwork.dart';
import '../widgets/melbel_ui.dart';
import '../widgets/streak_widgets.dart';
import '../widgets/task_delete_sheet.dart';
import 'support_screens.dart';
import 'task_entry_screen.dart';

class CalendarScreen extends StatefulWidget {
  const CalendarScreen({
    super.key,
    this.client,
    this.embeddedInShell = false,
    this.refreshSignal,
    this.onDataChanged,
  });

  final ApiClient? client;
  final bool embeddedInShell;
  final ValueListenable<int>? refreshSignal;
  final VoidCallback? onDataChanged;

  /// Picks a sensible prefilled deadline when creating a task for [day],
  /// falling back to 23:30 on the same day if it is already past 18:00.
  static DateTime? defaultDeadlineForDay(DateTime day, {DateTime? now}) {
    final ref = now ?? DateTime.now();
    final defaultEnd = DateTime(day.year, day.month, day.day, 18);
    if (defaultEnd.isAfter(ref)) return defaultEnd;
    if (DateUtils.isSameDay(day, ref)) {
      final lateEnd = DateTime(day.year, day.month, day.day, 23, 30);
      if (lateEnd.isAfter(ref)) return lateEnd;
    }
    return null;
  }

  /// Stable identifier for a timeline session used to match the single global
  /// active/next upcoming session highlight across days.
  @visibleForTesting
  static String sessionHighlightKey(Map<String, dynamic> session) {
    final id = session['session_id']?.toString().trim();
    if (id != null && id.isNotEmpty) return id;
    return '${session['task_id'] ?? ''}|${session['scheduled_start'] ?? ''}|${session['scheduled_end'] ?? ''}';
  }

  /// Returns the [sessionHighlightKey] for the single active (`in_progress` /
  /// `active`) or earliest upcoming `scheduled` session (`scheduled_end > now`)
  /// in [sessions], or `null` when viewing a non-current month or when no
  /// session is active/upcoming.
  @visibleForTesting
  static String? upcomingHighlightSessionKey(
    List<Map<String, dynamic>> sessions, {
    DateTime? now,
    DateTime? displayedMonth,
  }) {
    final current = now ?? DateTime.now();

    DateTime? parseLocal(Object? raw) =>
        raw is String ? DateTime.tryParse(raw)?.toLocal() : null;

    int compareStart(Map<String, dynamic> a, Map<String, dynamic> b) {
      final aStart = parseLocal(a['scheduled_start']);
      final bStart = parseLocal(b['scheduled_start']);
      if (aStart == null && bStart == null) return 0;
      if (aStart == null) return 1;
      if (bStart == null) return -1;
      return aStart.compareTo(bStart);
    }

    Map<String, dynamic>? activeMatch;
    for (final session in sessions) {
      final status = session['status']?.toString().trim().toLowerCase();
      if (status == 'in_progress' || status == 'active') {
        if (activeMatch == null || compareStart(session, activeMatch) < 0) {
          activeMatch = session;
        }
      }
    }
    if (activeMatch != null) return sessionHighlightKey(activeMatch);

    if (displayedMonth != null &&
        (displayedMonth.year != current.year ||
            displayedMonth.month != current.month)) {
      return null;
    }

    Map<String, dynamic>? upcomingMatch;
    for (final session in sessions) {
      final status = session['status']?.toString().trim().toLowerCase();
      if (status != 'scheduled') continue;
      final end = parseLocal(session['scheduled_end']);
      if (end != null && !end.isAfter(current)) continue;
      if (upcomingMatch == null || compareStart(session, upcomingMatch) < 0) {
        upcomingMatch = session;
      }
    }
    return upcomingMatch != null ? sessionHighlightKey(upcomingMatch) : null;
  }

  @override
  State<CalendarScreen> createState() => _CalendarScreenState();
}

class _CalendarScreenState extends State<CalendarScreen> {
  late DateTime _month;
  late DateTime _selectedDay;
  DateTime? _hoveredDay;
  DateTime? _focusedDay;
  late final ApiClient _api;
  List<Map<String, dynamic>> _sessions = [];
  Map<int, List<Map<String, dynamic>>> _sessionsByDay = const {};
  bool _loading = true;
  bool _cached = false;
  String? _error;
  int _request = 0;
  final Set<String> _pendingDeleteTaskIds = {};

  List<Map<String, dynamic>> get _visibleSessions =>
      _pendingDeleteTaskIds.isEmpty
          ? _sessions
          : _sessions
              .where((s) => !_pendingDeleteTaskIds.contains(s['task_id']))
              .toList(growable: false);

  void _rebuildSessionIndex() {
    _sessionsByDay = _indexSessionsByDay(_visibleSessions);
  }

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _month = DateTime(now.year, now.month);
    _selectedDay = DateUtils.dateOnly(now);
    _api = widget.client ?? ApiClient();
    widget.refreshSignal?.addListener(_onShellRefresh);
    _load();
  }

  @override
  void didUpdateWidget(covariant CalendarScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.refreshSignal, widget.refreshSignal)) {
      oldWidget.refreshSignal?.removeListener(_onShellRefresh);
      widget.refreshSignal?.addListener(_onShellRefresh);
    }
  }

  void _onShellRefresh() {
    if (!mounted) return;
    unawaited(_load());
  }

  @override
  void dispose() {
    widget.refreshSignal?.removeListener(_onShellRefresh);
    super.dispose();
  }

  Future<void> _load() async {
    final request = ++_request, month = _month;
    setState(() {
      _loading = true;
      _error = null;
      _sessions = [];
      _sessionsByDay = const {};
    });
    try {
      final service = ScheduleService(_api);
      final sessions = await service.loadCalendarMonth(
        month,
        DateTime(month.year, month.month + 1),
      );
      if (mounted && request == _request) {
        setState(() {
          _sessions = sessions;
          _rebuildSessionIndex();
          _cached = service.usedCache;
        });
        final streak = StreakProvider.maybeOf(context, listen: false);
        if (streak != null) {
          unawaited(streak.ingestCompletedSessions(sessions));
        }
      }
    } catch (error) {
      if (mounted && request == _request) {
        setState(() => _error = error.toString());
      }
    } finally {
      if (mounted && request == _request) setState(() => _loading = false);
    }
  }

  static int _dayKey(DateTime d) => d.year * 10000 + d.month * 100 + d.day;

  static Map<int, List<Map<String, dynamic>>> _indexSessionsByDay(
    List<Map<String, dynamic>> sessions,
  ) {
    final map = <int, List<Map<String, dynamic>>>{};
    for (final s in sessions) {
      final start =
          DateTime.tryParse(s['scheduled_start'] as String? ?? '')?.toLocal();
      final end =
          DateTime.tryParse(s['scheduled_end'] as String? ?? '')?.toLocal();
      if (start == null || end == null) continue;
      var cursor = DateTime(start.year, start.month, start.day);
      while (cursor.isBefore(end)) {
        final nextDay = DateTime(cursor.year, cursor.month, cursor.day + 1);
        if (start.isBefore(nextDay) && end.isAfter(cursor)) {
          map.putIfAbsent(_dayKey(cursor), () => []).add(s);
        }
        cursor = nextDay;
      }
    }
    return map;
  }

  List<Map<String, dynamic>> _onDate(DateTime day) =>
      _sessionsByDay[_dayKey(day)] ?? const [];

  String _formatFullVietnameseDate(DateTime date) {
    const weekdays = <int, String>{
      DateTime.monday: 'Thứ Hai',
      DateTime.tuesday: 'Thứ Ba',
      DateTime.wednesday: 'Thứ Tư',
      DateTime.thursday: 'Thứ Năm',
      DateTime.friday: 'Thứ Sáu',
      DateTime.saturday: 'Thứ Bảy',
      DateTime.sunday: 'Chủ Nhật',
    };
    final weekday = weekdays[date.weekday] ?? '';
    return '$weekday, ${date.day} tháng ${date.month}, ${date.year}';
  }

  static String _shortDate(DateTime date) =>
      '${date.day.toString().padLeft(2, '0')}/${date.month.toString().padLeft(2, '0')}';

  static DateTime? _parseLocalDate(Object? raw) =>
      raw is String ? DateTime.tryParse(raw)?.toLocal() : null;

  String _timeRange(Map<String, dynamic> session) {
    final start = _parseLocalDate(session['scheduled_start']);
    final end = _parseLocalDate(session['scheduled_end']);
    if (start != null && end != null && !DateUtils.isSameDay(start, end)) {
      return '${_shortDate(start)} ${_time(session['scheduled_start'])} – '
          '${_shortDate(end)} ${_time(session['scheduled_end'])}';
    }
    return '${_time(session['scheduled_start'])} – ${_time(session['scheduled_end'])}';
  }

  static ({String label, _CalendarBadgeKind kind})? _sessionStatusBadge(
    Object? rawStatus, {
    bool isPast = false,
    bool isUpcoming = false,
  }) {
    final status = rawStatus?.toString().trim().toLowerCase();
    return switch (status) {
      'completed' => (label: 'Đã hoàn thành', kind: _CalendarBadgeKind.sage),
      'incomplete' => (label: 'Chưa xong', kind: _CalendarBadgeKind.amber),
      'interrupted' || 'stopped' || 'busy' => (
        label: 'Đã dừng',
        kind: _CalendarBadgeKind.amber,
      ),
      'skipped' || 'cancelled' => (
        label: 'Đã bỏ qua',
        kind: _CalendarBadgeKind.neutral,
      ),
      'in_progress' || 'active' => (
        label: 'Đang diễn ra',
        kind: _CalendarBadgeKind.sage,
      ),
      'scheduled' when isPast => (
        label: 'Đã qua giờ',
        kind: _CalendarBadgeKind.amber,
      ),
      'scheduled' when isUpcoming => (
        label: 'Sắp tới',
        kind: _CalendarBadgeKind.upcoming,
      ),
      _ => null,
    };
  }

  String _titleOf(Map<String, dynamic> session) {
    for (final key in ['step_title', 'title', 'task_title', 'session_goal']) {
      final value = session[key];
      if (value is String && value.trim().isNotEmpty) return value.trim();
    }
    return 'Phiên lúc ${_time(session['scheduled_start'])}';
  }

  static bool _isSessionPastOrFinished(
    Map<String, dynamic> session,
    DateTime now,
  ) {
    final status = session['status']?.toString().trim().toLowerCase();
    if (const {
      'completed',
      'incomplete',
      'interrupted',
      'stopped',
      'busy',
      'skipped',
      'cancelled',
    }.contains(status)) {
      return true;
    }
    if (status == 'in_progress' || status == 'active') {
      return false;
    }
    final end = _parseLocalDate(session['scheduled_end']);
    return end != null && !end.isAfter(now);
  }

  bool _canStart(Map<String, dynamic> session) {
    final end = _parseLocalDate(session['scheduled_end']);
    return !_cached && session['status'] == 'scheduled' &&
        (end == null || end.isAfter(DateTime.now()));
  }

  Widget _buildTimelineSessionRow({
    required _CalendarSurfaceTokens surface,
    required ThemeData theme,
    required Map<String, dynamic> session,
    required int index,
    required int totalCount,
    required bool isHighlighted,
    required bool isPastOrFinished,
    bool nextIsHighlighted = false,
    required bool showTaskTitle,
    required bool showLeadPlayIcon,
    required bool isInteractive,
    required VoidCallback? onTap,
  }) {
    final isFirst = index == 0;
    final isLast = index == totalCount - 1;
    final dotColor = isHighlighted
        ? surface.accent
        : isPastOrFinished
            ? surface.mutedInk.withValues(alpha: 0.45)
            : surface.goldInk;
    final timing = CandidateTiming.session(session);
    final stepTitle = _titleOf(session);
    final taskTitle = session['task_title'] as String?;
    final statusBadge = _sessionStatusBadge(
      session['status'],
      isPast: isPastOrFinished,
      isUpcoming: isHighlighted,
    );

    final content = Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        if (showLeadPlayIcon) ...[
          Icon(
            Icons.play_circle_outline_rounded,
            size: 22,
            color: surface.accent,
          ),
          const SizedBox(width: 10),
        ],
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  if (!showLeadPlayIcon) ...[
                    Icon(
                      Icons.schedule_rounded,
                      size: 15,
                      color:
                          isPastOrFinished ? surface.mutedInk : surface.goldInk,
                    ),
                    const SizedBox(width: 6),
                  ],
                  Expanded(
                    child: Text(
                      _timeRange(session),
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: isHighlighted
                            ? surface.accent
                            : isPastOrFinished
                                ? surface.mutedInk
                                : surface.futureTimeInk,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (statusBadge != null) ...[
                    const SizedBox(width: 6),
                    Builder(builder: (context) {
                      final p = context.melbel;
                      final (bg, fg) = switch (statusBadge.kind) {
                        _CalendarBadgeKind.upcoming => (
                          surface.accent.withValues(
                            alpha:
                                theme.brightness == Brightness.dark ? 0.24 : 0.14,
                          ),
                          surface.accent,
                        ),
                        _CalendarBadgeKind.amber => (p.amberSoft, p.onAmberSoft),
                        _CalendarBadgeKind.sage => (p.sageSoft, p.onSageSoft),
                        _CalendarBadgeKind.neutral => (
                          surface.hairline.withValues(alpha: 0.45),
                          surface.mutedInk,
                        ),
                      };
                      return Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: bg,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          statusBadge.label,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: fg,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      );
                    }),
                  ],
                ],
              ),
              const SizedBox(height: 3),
              Text(
                stepTitle,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleSmall?.copyWith(
                  color: surface.ink,
                  fontWeight: FontWeight.w800,
                  fontSize: 15,
                  height: 1.25,
                ),
              ),
              if (timing.seconds > 0) ...[
                const SizedBox(height: 2),
                Text(
                  timing.duration,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: surface.mutedInk,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
              if (showTaskTitle &&
                  taskTitle != null &&
                  taskTitle.trim().isNotEmpty && taskTitle.trim() != stepTitle) ...[
                const SizedBox(height: 2),
                Text(
                  taskTitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: surface.mutedInk,
                  ),
                ),
              ],
            ],
          ),
        ),
        if (isInteractive && onTap != null) ...[
          const SizedBox(width: 8),
          Icon(
            session['status'] == 'scheduled'
                ? Icons.chevron_right_rounded
                : Icons.info_outline_rounded,
            size: 20,
            color: surface.mutedInk,
          ),
        ],
      ],
    );

    final topGap = isHighlighted && !isFirst ? 8.0 : 0.0;
    final bottomGap = isHighlighted && !isLast ? 8.0 : 0.0;
    final dotTop = isHighlighted ? (topGap + 16.0) : 14.0;
    final dotCenter = dotTop + 6.0;

    final rowCard = Material(
      color: isHighlighted ? surface.highlightCardBg : Colors.transparent,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: Container(
          padding: isHighlighted
              ? const EdgeInsets.all(14)
              : const EdgeInsets.symmetric(horizontal: 6, vertical: 12),
          decoration: isHighlighted
              ? BoxDecoration(
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: surface.accent.withValues(alpha: 0.32),
                    width: 1.2,
                  ),
                )
              : !isLast && !nextIsHighlighted
                  ? BoxDecoration(
                      border: Border(
                        bottom: BorderSide(color: surface.hairline, width: 1),
                      ),
                    )
                  : null,
          child: content,
        ),
      ),
    );

    return Stack(
      children: [
        Positioned(
          left: 0,
          top: 0,
          bottom: 0,
          width: 24,
          child: Stack(
            alignment: Alignment.topCenter,
            children: [
              if (totalCount > 1)
                Positioned(
                  top: isFirst ? dotCenter : 0,
                  bottom: isLast ? null : 0,
                  height: isLast ? dotCenter : null,
                  child: Container(
                    width: 1.5,
                    color: surface.hairline,
                  ),
                ),
              Positioned(
                top: dotTop,
                child: Container(
                  width: 12,
                  height: 12,
                  decoration: isHighlighted
                      ? BoxDecoration(
                          color: surface.accent,
                          shape: BoxShape.circle,
                          boxShadow: [
                            BoxShadow(
                              color: surface.accent.withValues(alpha: 0.28),
                              spreadRadius: 2.5,
                            ),
                          ],
                        )
                      : BoxDecoration(
                          color: surface.canvasBg,
                          shape: BoxShape.circle,
                          border: Border.all(color: dotColor, width: 3),
                        ),
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: EdgeInsets.only(
            left: 32,
            top: topGap,
            bottom: bottomGap,
          ),
          child: rowCard,
        ),
      ],
    );
  }

  Future<void> _openDay(DateTime day) async {
    if (_loading) return;
    final cleanDay = DateUtils.dateOnly(day);
    if (mounted && !DateUtils.isSameDay(_selectedDay, cleanDay)) {
      setState(() => _selectedDay = cleanDay);
    }
    final streak = StreakProvider.maybeOf(context, listen: false);
    final streakStatus = streak?.dayStatus(day);
    final streakMinutes = streak?.dayMinutes(day) ?? 0;
    final sessions = _onDate(day);
    final now = DateTime.now();
    final highlightKey = CalendarScreen.upcomingHighlightSessionKey(
      _visibleSessions,
      now: now,
      displayedMonth: _month,
    );
    final past = cleanDay.isBefore(DateUtils.dateOnly(now));
    final dayLabel = _formatFullVietnameseDate(day);
    final surface = _CalendarSurfaceTokens.of(context);
    final selected = await showModalBottomSheet<Object>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        backgroundColor: surface.canvasBg,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(25)),
        ),
        builder: (context) => SafeArea(
            child: SizedBox(
                height: MediaQuery.sizeOf(context).height * .65,
                child: Column(children: [
                  Expanded(
                      child: ListView(
                          padding: const EdgeInsets.fromLTRB(18, 4, 18, 18),
                          children: [
                        Row(
                          children: [
                            Stack(
                              clipBehavior: Clip.none,
                              children: [
                                Container(
                                  width: 38,
                                  height: 38,
                                  decoration: BoxDecoration(
                                    color: surface.goldWash,
                                    shape: BoxShape.circle,
                                  ),
                                  alignment: Alignment.center,
                                  child: Icon(
                                    Icons.calendar_today_rounded,
                                    size: 16,
                                    color: surface.goldInk,
                                  ),
                                ),
                                Positioned(
                                  top: -5,
                                  right: -6,
                                  child: IgnorePointer(
                                    child: MelbelDoodleRays(
                                      size: 13,
                                      color: surface.accent,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Semantics(
                                header: true,
                                child: Text(
                                  dayLabel,
                                  style: Theme.of(context)
                                      .textTheme
                                      .titleLarge
                                      ?.copyWith(
                                        fontSize: 18,
                                        fontWeight: FontWeight.w800,
                                        color: surface.ink,
                                      ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),
                        if (streakStatus != null) ...[
                          Container(
                            decoration: BoxDecoration(
                              color: streakStatus == StreakDayKind.repair
                                  ? surface.goldWash
                                  : surface.highlightCardBg,
                              borderRadius: BorderRadius.circular(14),
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 10,
                            ),
                            child: Text(
                              switch (streakStatus) {
                                StreakDayKind.done => '$streakMinutes phút',
                                StreakDayKind.freeze => 'Đã dùng khiên',
                                StreakDayKind.repair => 'Nối chuỗi · ≥2p',
                              },
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.copyWith(
                                    color: surface.ink,
                                    fontWeight: FontWeight.w700,
                                  ),
                            ),
                          ),
                          const SizedBox(height: 12),
                        ],
                        if (_error != null)
                          Text(
                            'Chưa tải được các phiên của ngày này.',
                            style: TextStyle(color: surface.ink),
                          )
                        else if (sessions.isEmpty)
                          Container(
                            decoration: BoxDecoration(
                              color: surface.highlightCardBg,
                              borderRadius: BorderRadius.circular(
                                MelbelMetrics.miniCardRadius,
                              ),
                            ),
                            padding: const EdgeInsets.all(14),
                            child: Row(
                              children: [
                                const MelbelArtwork(
                                  asset: MelbelAssets.sharedCalendar,
                                  width: 56,
                                  height: 46,
                                  interactive: false,
                                  semanticLabel: 'Ngày chưa có phiên',
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    'Ngày này chưa có phiên đã chốt.',
                                    style: TextStyle(
                                      color: surface.ink,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        for (var i = 0; i < sessions.length; i++)
                          Builder(builder: (context) {
                            final rowSession = sessions[i];
                            final isHighlighted = highlightKey != null &&
                                CalendarScreen.sessionHighlightKey(
                                        rowSession) ==
                                    highlightKey;
                            final nextIsHighlighted = i + 1 < sessions.length &&
                                highlightKey != null &&
                                CalendarScreen.sessionHighlightKey(
                                        sessions[i + 1]) ==
                                    highlightKey;
                            return _buildTimelineSessionRow(
                              surface: surface,
                              theme: Theme.of(context),
                              session: rowSession,
                              index: i,
                              totalCount: sessions.length,
                              isHighlighted: isHighlighted,
                              isPastOrFinished: _isSessionPastOrFinished(
                                rowSession,
                                now,
                              ),
                              nextIsHighlighted: nextIsHighlighted,
                              showTaskTitle: true,
                              showLeadPlayIcon:
                                  isHighlighted && _canStart(rowSession),
                              isInteractive: true,
                            onTap: () async {
                              final session = sessions[i];
                              final hasTaskId =
                                  session['task_id'] is String &&
                                      (session['task_id'] as String)
                                          .isNotEmpty;
                              final action = await _openSessionSheet(
                                context,
                                session: session,
                                hasTaskId: hasTaskId && !_cached,
                              );
                              if (action == null || !context.mounted) {
                                return;
                              }
                              switch (action) {
                                case _CalendarSessionAction.start:
                                  Navigator.pop(
                                    context,
                                    FocusSessionInfo.fromJson(session),
                                  );
                                case _CalendarSessionAction.reschedule:
                                  Navigator.pop(
                                    context,
                                    _CalendarManageSessionRequest(
                                      session: FocusSessionInfo.fromJson(
                                        session,
                                      ),
                                    ),
                                  );
                                case _CalendarSessionAction.delete:
                                  Navigator.pop(
                                    context,
                                    _CalendarDeleteTaskRequest(
                                      taskId:
                                          session['task_id'] as String,
                                      taskTitle:
                                          (session['task_title']
                                                  as String?) ??
                                              (session['step_title']
                                                  as String?) ??
                                              'Công việc',
                                      taskRevision:
                                          (session['task_revision']
                                                  as num?)
                                              ?.toInt(),
                                    ),
                                  );
                              }
                            },
                          );
                          }),
                      ])),
                  if (!past)
                    Padding(
                    padding: const EdgeInsets.fromLTRB(18, 6, 18, 16),
                    child: PrimaryCta(
                      label: 'Thêm việc ngày này',
                      icon: Icons.add_circle_outline_rounded,
                      height: 52,
                      onPressed: () => Navigator.pop(context, true),
                    ),
                  ),
                ]))));
    if (!mounted) return;
    if (selected is _CalendarManageSessionRequest) {
      final changed = await showMelbelSessionManageSheet(
        context,
        session: selected.session,
        api: _api,
      );
      if (changed && mounted) {
        widget.onDataChanged?.call();
        await _load();
      }
      return;
    }
    if (selected is _CalendarDeleteTaskRequest) {
      final owner = _api.ownerId;
      final sessionIds = _sessions
          .where((s) => s['task_id'] == selected.taskId)
          .map((s) => s['session_id'])
          .whereType<String>()
          .toList();
      scheduleTaskDeleteWithUndo(
        context,
        taskId: selected.taskId,
        taskTitle: selected.taskTitle,
        taskRevision: selected.taskRevision,
        api: _api,
        onOptimisticHide: () {
          if (!mounted) return;
          setState(() {
            _pendingDeleteTaskIds.add(selected.taskId);
            _rebuildSessionIndex();
          });
        },
        onRestore: () {
          if (!mounted) return;
          setState(() {
            _pendingDeleteTaskIds.remove(selected.taskId);
            _rebuildSessionIndex();
          });
        },
        onCommitted: () async {
          await ScheduleService.recordDeletedSessions(owner, sessionIds);
          if (!mounted || owner != _api.ownerId) return;
          setState(() {
            _pendingDeleteTaskIds.remove(selected.taskId);
            _sessions.removeWhere((s) => s['task_id'] == selected.taskId);
            _rebuildSessionIndex();
          });
          widget.onDataChanged?.call();
          unawaited(_load());
        },
      );
      return;
    }
    if (selected is FocusSessionInfo) {
      final focus = context.read<FocusProvider>();
      if (!focus.isActiveRun && !focus.hasUnfinishedServerRun) {
        await focus.previewSession(selected);
      }
      await focus.refreshRunCheckIn();
      if (!mounted) return;
      await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => const FocusScreen(),
      ));
      if (mounted) {
        widget.onDataChanged?.call();
        await _load();
      }
      return;
    }
    if (selected != true) return;
    await _addTaskForDay(day);
  }

  Future<_CalendarSessionAction?> _openSessionSheet(
    BuildContext context, {
    required Map<String, dynamic> session,
    required bool hasTaskId,
  }) {
    final surface = _CalendarSurfaceTokens.of(context);
    final palette = context.melbel;
    final theme = Theme.of(context);
    final destructiveColor =
        theme.brightness == Brightness.dark
            ? palette.softError
            : const Color(0xFFD94D56);
    final canStart = _canStart(session);
    final isPast = _isSessionPastOrFinished(session, DateTime.now());
    final canReschedule = !_cached &&
        hasTaskId &&
        session['status']?.toString().trim().toLowerCase() == 'scheduled';
    final badge = _sessionStatusBadge(session['status'], isPast: isPast);
    final taskTitle = (session['task_title'] as String?)?.trim();
    return showModalBottomSheet<_CalendarSessionAction>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: surface.canvasBg,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(25)),
      ),
      builder: (sheetContext) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(18, 4, 18, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(_titleOf(session), style: theme.textTheme.titleMedium),
              if (taskTitle != null && taskTitle.isNotEmpty && taskTitle != _titleOf(session))
                Text(taskTitle),
              Text([_timeRange(session), CandidateTiming.session(session).duration,
                if (badge != null) badge.label else if (!canStart && !_cached) 'Đã qua giờ',
              ].join(' · ')),
              if (_cached)
                const Text('Bạn đang xem bản lưu. Hãy kết nối mạng để cập nhật lịch.')
              else if (!hasTaskId)
                const Text('Không tìm thấy công việc gốc để xóa.'),
              const SizedBox(height: 12),
              if (canStart) PrimaryCta(
                label: 'Bắt đầu phiên này',
                icon: Icons.play_circle_outline_rounded,
                height: 52,
                onPressed: () =>
                    Navigator.pop(sheetContext, _CalendarSessionAction.start),
              ),
              if (canReschedule) ...[
                const SizedBox(height: 8),
                Material(
                  type: MaterialType.transparency,
                  borderRadius: BorderRadius.circular(14),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(14),
                    onTap: () => Navigator.pop(
                      sheetContext,
                      _CalendarSessionAction.reschedule,
                    ),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 52),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        child: Row(
                          children: [
                            Icon(
                              Icons.edit_calendar_outlined,
                              size: 22,
                              color: surface.accent,
                            ),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Text(
                                'Chỉnh giờ hoặc lùi hạn',
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontSize: 15.5,
                                  fontWeight: FontWeight.w700,
                                  color: surface.ink,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
              if (hasTaskId) ...[
                if (!canStart) const Text('Xóa công việc sẽ ảnh hưởng đến tất cả phiên của việc này.'),
                Divider(height: 1, thickness: 1, color: surface.hairline),
                Material(
                  type: MaterialType.transparency,
                  borderRadius: BorderRadius.circular(14),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(14),
                    onTap: () => Navigator.pop(
                      sheetContext,
                      _CalendarSessionAction.delete,
                    ),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 52),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        child: Row(
                          children: [
                            Icon(
                              Icons.delete_outline_rounded,
                              size: 22,
                              color: destructiveColor,
                            ),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Text(
                                'Xóa công việc',
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontSize: 15.5,
                                  fontWeight: FontWeight.w700,
                                  color: destructiveColor,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _addTaskForDay(DateTime day) async {
    if (DateUtils.dateOnly(day).isBefore(DateUtils.dateOnly(DateTime.now()))) return;
    try {
      final task = context.read<TaskProvider>();
      await task.startNewDraft();
      if (!mounted) return;
      final end = CalendarScreen.defaultDeadlineForDay(day);
      if (end != null) {
        task.setDeadline(end);
        task.setPreferredDay(day);
      }
      await Navigator.push(context,
          MaterialPageRoute<void>(builder: (_) => const TaskEntryScreen()));
      if (mounted) {
        widget.onDataChanged?.call();
        await _load();
      }
    } catch (error) {
      if (mounted) {
        showMelbelSnackBar(context, error.toString());
      }
    }
  }

  String _time(Object? raw) {
    final date = DateTime.tryParse(raw as String? ?? '')?.toLocal();
    if (date == null) return 'Chưa có giờ';
    return '${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';
  }

  Future<void> _showToday() async {
    final today = DateUtils.dateOnly(DateTime.now());
    setState(() => _selectedDay = today);
    if (!DateUtils.isSameMonth(_month, today)) {
      setState(() {
        _month = DateTime(today.year, today.month);
        _hoveredDay = null;
        _focusedDay = null;
      });
      await _load();
      if (!mounted || !DateUtils.isSameMonth(_month, today)) return;
    }
    await _openDay(today);
  }

  void _changeMonth(int amount) {
    setState(() {
      _month = DateTime(_month.year, _month.month + amount);
      final lastDay = DateUtils.getDaysInMonth(_month.year, _month.month);
      _selectedDay = DateTime(
        _month.year,
        _month.month,
        _selectedDay.day.clamp(1, lastDay),
      );
      _hoveredDay = null;
      _focusedDay = null;
    });
    _load();
  }

  Future<void> _chooseYear() async {
    final selectedYear = await showDialog<int>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Chọn năm'),
        content: SizedBox(
          width: 320,
          height: 300,
          child: YearPicker(
            firstDate: DateTime(1900),
            lastDate: DateTime(2100, 12, 31),
            selectedDate: _month,
            onChanged: (date) => Navigator.pop(dialogContext, date.year),
          ),
        ),
      ),
    );
    if (!mounted || selectedYear == null || selectedYear == _month.year) return;
    setState(() {
      _month = DateTime(selectedYear, _month.month);
      final lastDay = DateUtils.getDaysInMonth(selectedYear, _month.month);
      _selectedDay = DateTime(selectedYear, _month.month,
          _selectedDay.day.clamp(1, lastDay));
      _hoveredDay = null;
      _focusedDay = null;
    });
    await _load();
  }

  Widget _quickHeaderPill({
    required IconData icon,
    required String tooltip,
    required Color bg,
    required Color fg,
    required VoidCallback? onPressed,
  }) =>
      Semantics(
        label: tooltip,
        button: true,
        child: Tooltip(
          message: tooltip,
          child: Material(
            color: bg,
            shape: CircleBorder(
              side: MediaQuery.highContrastOf(context)
                  ? BorderSide(
                      color: context.melbel.controlOutline,
                      width: 1.5,
                    )
                  : BorderSide.none,
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onPressed,
              customBorder: const CircleBorder(),
              child: SizedBox(
                width: 32,
                height: 32,
                child: Center(
                  child: Icon(icon, size: 17, color: fg),
                ),
              ),
            ),
          ),
        ),
      );

  Widget _buildHeader(_CalendarSurfaceTokens surface, ThemeData theme, bool isDark) {
    final canPop = !widget.embeddedInShell && Navigator.of(context).canPop();
    final headerInk = MelbelCalmSurface.ink(isDark);
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: isDark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
      child: ColoredBox(
        color: MelbelCalmSurface.canvas(isDark),
        child: SafeArea(
          bottom: false,
          child: Container(
            height: MelbelMetrics.headerHeight,
            padding: EdgeInsets.only(left: canPop ? 8 : 16, right: 12),
            child: Row(
              children: [
                if (canPop) ...[
                  IconButton(
                    tooltip: MaterialLocalizations.of(context).backButtonTooltip,
                    constraints:
                        const BoxConstraints(minWidth: 48, minHeight: 48),
                    padding: EdgeInsets.zero,
                    onPressed: () => Navigator.of(context).maybePop(),
                    icon: Icon(
                      Icons.arrow_back_rounded,
                      color: headerInk,
                      size: 24,
                    ),
                  ),
                  const SizedBox(width: 4),
                ],
                Expanded(
                  child: Text(
                    'Lịch',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.headlineSmall?.copyWith(
                      fontSize: MelbelMetrics.pageTitleSize,
                      height: 1.2,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.35,
                      color: headerInk,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                MelbelThemeTogglePill(
                  isDark: isDark,
                  onToggle: () {
                    try {
                      context.read<ThemeProvider>().setAppearance(
                            isDark ? 'light' : 'dark',
                          );
                    } on ProviderNotFoundException {
                      MelbelColors.isDark = !isDark;
                    }
                  },
                ),
                const SizedBox(width: 4),
                IconButton(
                  tooltip: 'Trợ giúp & Hướng dẫn',
                  constraints:
                      const BoxConstraints(minWidth: 48, minHeight: 48),
                  padding: EdgeInsets.zero,
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(builder: (_) => const HelpScreen()),
                  ),
                  icon: Icon(
                    Icons.help_outline_rounded,
                    size: 23,
                    color: headerInk,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildUtilitiesStrip(
    _CalendarSurfaceTokens surface,
    ThemeData theme,
  ) {
    return Container(
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: surface.hairline, width: 1),
          bottom: BorderSide(color: surface.hairline, width: 1),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: Material(
              type: MaterialType.transparency,
              borderRadius: BorderRadius.circular(12),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => Navigator.of(context).pushNamed('/google-calendar'),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 13),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Container(
                        width: 38,
                        height: 38,
                        decoration: BoxDecoration(
                          color: surface.highlightCardBg,
                          shape: BoxShape.circle,
                        ),
                        alignment: Alignment.center,
                        child: Icon(
                          Icons.event_available_rounded,
                          size: 18,
                          color: surface.accent,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Flexible(
                        child: Text(
                          'Google Calendar',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall?.copyWith(
                            color: surface.ink,
                            fontSize: 14.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          Container(width: 1, height: 22, color: surface.hairline),
          Expanded(
            child: Material(
              type: MaterialType.transparency,
              borderRadius: BorderRadius.circular(12),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () async {
                  final changed =
                      await Navigator.of(context).pushNamed('/schedule-change');
                  if (mounted && changed == true) await _load();
                },
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 13),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Container(
                        width: 38,
                        height: 38,
                        decoration: BoxDecoration(
                          color: surface.goldWash,
                          shape: BoxShape.circle,
                        ),
                        alignment: Alignment.center,
                        child: Icon(
                          Icons.swap_horiz_rounded,
                          size: 19,
                          color: surface.goldInk,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Flexible(
                        child: Text(
                          'Đổi lịch',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall?.copyWith(
                            color: surface.ink,
                            fontSize: 14.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSelectedDayPreview(
    _CalendarSurfaceTokens surface,
    ThemeData theme,
  ) {
    final previewItems = _onDate(_selectedDay).take(2).toList();
    final now = DateTime.now();
    final highlightKey = CalendarScreen.upcomingHighlightSessionKey(
      _visibleSessions,
      now: now,
      displayedMonth: _month,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Material(
          type: MaterialType.transparency,
          borderRadius: BorderRadius.circular(14),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: _loading ? null : () => _openDay(_selectedDay),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: surface.goldWash,
                      shape: BoxShape.circle,
                    ),
                    alignment: Alignment.center,
                    child: Icon(
                      Icons.calendar_today_rounded,
                      size: 16,
                      color: surface.goldInk,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      _formatFullVietnameseDate(_selectedDay),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium?.copyWith(
                        color: surface.ink,
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  MelbelDoodleRays(size: 16, color: surface.accent),
                ],
              ),
            ),
          ),
        ),
        if (previewItems.isNotEmpty) ...[
          const SizedBox(height: 10),
          for (var i = 0; i < previewItems.length; i++)
            Builder(builder: (context) {
              final rowSession = previewItems[i];
              final isHighlighted = highlightKey != null &&
                  CalendarScreen.sessionHighlightKey(rowSession) ==
                      highlightKey;
              final nextIsHighlighted = i + 1 < previewItems.length &&
                  highlightKey != null &&
                  CalendarScreen.sessionHighlightKey(previewItems[i + 1]) ==
                      highlightKey;
              return _buildTimelineSessionRow(
                surface: surface,
                theme: theme,
                session: rowSession,
                index: i,
                totalCount: previewItems.length,
                isHighlighted: isHighlighted,
                isPastOrFinished: _isSessionPastOrFinished(rowSession, now),
                nextIsHighlighted: nextIsHighlighted,
                showTaskTitle: false,
                showLeadPlayIcon: false,
                isInteractive: true,
                onTap: _loading ? null : () => _openDay(_selectedDay),
              );
            }),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final palette = context.melbel;
    final isDark = theme.brightness == Brightness.dark;
    final surface = _CalendarSurfaceTokens.of(context);
    final streak = StreakProvider.maybeOf(context);
    final today = DateTime.now();
    final todayDate = DateUtils.dateOnly(today);
    final weekStart =
        todayDate.subtract(Duration(days: todayDate.weekday - 1));
    final weekEnd = weekStart.add(const Duration(days: 6));
    final offset = _month.weekday - 1;
    final days = DateTime(_month.year, _month.month + 1, 0).day;
    final activeTint = palette.accentInk;

    return Scaffold(
      backgroundColor: surface.canvasBg,
      appBar: PreferredSize(
        preferredSize: const Size.fromHeight(MelbelMetrics.headerHeight),
        child: _buildHeader(surface, theme, isDark),
      ),
      body: SafeArea(
        top: false,
        bottom: false,
        child: ListView(
          padding: const EdgeInsets.only(bottom: MelbelMetrics.pageBottom),
          children: [
            MelbelEntrance(
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    height: 82,
                    child: ColoredBox(
                      color: surface.skyBandBg,
                      child: Center(
                        child: SizedBox(
                          width: 260,
                          height: 82,
                          child: Stack(
                            clipBehavior: Clip.none,
                            alignment: Alignment.topCenter,
                            children: [
                              Positioned.fill(
                                child: RepaintBoundary(
                                  child: CustomPaint(
                                    painter: _CalendarPeekerBackdropPainter(
                                      isDark: isDark,
                                    ),
                                  ),
                                ),
                              ),
                              const Positioned(
                                top: 6,
                                child: MelbelMascot(
                                  width: 112,
                                  height: 102,
                                  showBackdrop: false,
                                ),
                              ),
                              Positioned(
                                top: 8,
                                right: 34,
                                child: IgnorePointer(
                                  child: Transform.rotate(
                                    angle: 0.35,
                                    child: MelbelDoodleRays(
                                      size: 19,
                                      color: surface.accent,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(top: 56),
                    child: Container(
                      decoration: BoxDecoration(
                        color: surface.canvasBg,
                        borderRadius: const BorderRadius.vertical(
                          top: Radius.circular(24),
                        ),
                      ),
                      padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: TextButton(
                                  onPressed: _chooseYear,
                                  style: TextButton.styleFrom(
                                    alignment: Alignment.centerLeft,
                                    padding: EdgeInsets.zero,
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Flexible(
                                        child: Text(
                                          'Tháng ${_month.month}, ${_month.year}',
                                          style: theme.textTheme.headlineSmall?.copyWith(
                                            fontSize: 21,
                                            fontWeight: FontWeight.w800,
                                            color: surface.ink,
                                          ),
                                        ),
                                      ),
                                      Icon(Icons.arrow_drop_down, color: surface.ink),
                                    ],
                                  ),
                                ),
                              ),
                              IconButton(
                                tooltip: 'Tháng trước',
                                constraints: const BoxConstraints(
                                  minWidth: 44,
                                  minHeight: 44,
                                ),
                                padding: EdgeInsets.zero,
                                onPressed: () => _changeMonth(-1),
                                icon: Icon(
                                  Icons.chevron_left_rounded,
                                  color: surface.accent,
                                ),
                              ),
                              IconButton(
                                tooltip: 'Tháng sau',
                                constraints: const BoxConstraints(
                                  minWidth: 44,
                                  minHeight: 44,
                                ),
                                padding: EdgeInsets.zero,
                                onPressed: () => _changeMonth(1),
                                icon: Icon(
                                  Icons.chevron_right_rounded,
                                  color: surface.accent,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              _quickHeaderPill(
                                icon: Icons.today_rounded,
                                tooltip: 'Xem hôm nay',
                                bg: surface.highlightCardBg,
                                fg: surface.accent,
                                onPressed: _loading ? null : _showToday,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Align(
                                  alignment: Alignment.centerRight,
                                  child: SingleChildScrollView(
                                    scrollDirection: Axis.horizontal,
                                    reverse: true,
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment:
                                          CrossAxisAlignment.center,
                                      children: [
                                        if (streak != null)
                                          SizedBox(
                                            height: 32,
                                            child: Material(
                                              type: MaterialType.transparency,
                                              borderRadius:
                                                  BorderRadius.circular(999),
                                              clipBehavior: Clip.antiAlias,
                                              child: InkWell(
                                                borderRadius:
                                                    BorderRadius.circular(999),
                                                onTap: () =>
                                                    showMelbelStreakSheet(
                                                        context, streak),
                                                child: MelbelStatusPill(
                                                  label: streak.repairPending
                                                      ? 'Nối ${streak.effectiveDisplayStreak} ngày'
                                                      : !streak.isUnlocked
                                                          ? '${streak.effectiveDisplayStreak}/${StreakProvider.unlockDays}'
                                                          : '${streak.effectiveDisplayStreak} ngày',
                                                  icon: streak.isUnlocked
                                                      ? Icons
                                                          .local_fire_department_outlined
                                                      : Icons.eco_outlined,
                                                  tone: streak.repairPending ||
                                                          !streak.isUnlocked
                                                      ? MelbelCardTone.amber
                                                      : MelbelCardTone.sage,
                                                ),
                                              ),
                                            ),
                                          ),
                                        if (streak != null &&
                                            !_loading &&
                                            _error == null &&
                                            _visibleSessions.isNotEmpty)
                                          const SizedBox(width: 6),
                                        if (!_loading &&
                                            _error == null &&
                                            _visibleSessions.isNotEmpty)
                                          SizedBox(
                                            height: 32,
                                            child: MelbelStatusPill(
                                              label:
                                                  '${_visibleSessions.length} phiên',
                                              icon: Icons.event_note_outlined,
                                              tone: MelbelCardTone.sage,
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          Row(
                            children: [
                              for (final day in [
                                'T2',
                                'T3',
                                'T4',
                                'T5',
                                'T6',
                                'T7',
                                'CN'
                              ])
                                Expanded(
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 4,
                                    ),
                                    child: Text(
                                      day,
                                      textAlign: TextAlign.center,
                                      style:
                                          theme.textTheme.labelMedium?.copyWith(
                                        color: surface.mutedInk,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          RepaintBoundary(
                            child: GridView.builder(
                              shrinkWrap: true,
                              physics: const NeverScrollableScrollPhysics(),
                              gridDelegate:
                                  const SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: 7,
                                mainAxisExtent: 44,
                              ),
                              itemCount: offset + days,
                              itemBuilder: (context, index) {
                              if (index < offset) {
                                return const SizedBox.shrink();
                              }
                              final date = DateTime(
                                _month.year,
                                _month.month,
                                index - offset + 1,
                              );
                              final isToday = DateUtils.isSameDay(date, today);
                              final inCurrentWeek = !date.isBefore(weekStart) &&
                                  !date.isAfter(weekEnd);
                              final count = _onDate(date).length;
                              final hasSessions = count > 0;
                              final streakKind = streak?.dayStatus(date);
                              final isDoneDay =
                                  streakKind == StreakDayKind.done;
                              final isFreezeDay =
                                  streakKind == StreakDayKind.freeze;
                              final isRepairDay =
                                  streakKind == StreakDayKind.repair;
                              final inRibbon =
                                  streak?.isInUnlockedRibbon(date) ?? false;
                              final col = index % 7;
                              final isFirstOfWeekOrMonth =
                                  col == 0 || date.day == 1;
                              final isLastOfWeekOrMonth =
                                  col == 6 || date.day == days;
                              final ribbonPrev = inRibbon &&
                                  col > 0 &&
                                  date.day > 1 &&
                                  (streak?.hasRibbonPrev(date) ?? false);
                              final ribbonNext = inRibbon &&
                                  col < 6 &&
                                  date.day < days &&
                                  (streak?.hasRibbonNext(date) ?? false);
                              final openDay =
                                  _loading ? null : () => _openDay(date);
                              final isInteractiveHighlight = openDay != null &&
                                  (date == _hoveredDay || date == _focusedDay);
                              final showPaw = isToday ||
                                  isDoneDay ||
                                  isFreezeDay ||
                                  isRepairDay ||
                                  hasSessions ||
                                  isInteractiveHighlight;
                              final Color pawFill;
                              Color? pawStroke;
                              if (isDoneDay) {
                                pawFill = colors.primary;
                              } else if (isFreezeDay) {
                                pawFill = palette.surface;
                                pawStroke = colors.primary;
                              } else if (isRepairDay) {
                                pawFill = palette.amberSoft;
                                pawStroke = palette.amber;
                              } else if (isToday) {
                                if (streak != null) {
                                  pawFill = palette.amberSoft;
                                  pawStroke = palette.amber;
                                } else {
                                  pawFill = colors.primary;
                                }
                              } else {
                                pawFill = isDark
                                    ? palette.selectedSurface
                                    : const Color(0xFFE7DDF9);
                              }
                              final Color textColor = isDoneDay ||
                                      (isToday && streak == null)
                                  ? colors.onPrimary
                                  : isRepairDay || (isToday && streak != null)
                                      ? palette.amberInk
                                      : isFreezeDay
                                          ? activeTint
                                          : surface.ink;

                              return Semantics(
                                button: true,
                                enabled: openDay != null,
                                onTap: openDay,
                                label: '${date.day}/${date.month}/${date.year}'
                                    '${isToday ? ', hôm nay' : ''}'
                                    '${isDoneDay ? ', giữ chuỗi' : ''}'
                                    '${isFreezeDay ? ', khiên ngủ nướng' : ''}'
                                    '${hasSessions ? ', $count phiên' : ''}',
                                excludeSemantics: true,
                                child: Stack(
                                  alignment: Alignment.center,
                                  children: [
                                    if (inCurrentWeek)
                                      Positioned(
                                        top: 2,
                                        bottom: 2,
                                        left: 0,
                                        right: 0,
                                        child: DecoratedBox(
                                          decoration: BoxDecoration(
                                            color: surface.weekWashBg,
                                            borderRadius:
                                                BorderRadius.horizontal(
                                              left: isFirstOfWeekOrMonth
                                                  ? const Radius.circular(18)
                                                  : Radius.zero,
                                              right: isLastOfWeekOrMonth
                                                  ? const Radius.circular(18)
                                                  : Radius.zero,
                                            ),
                                          ),
                                        ),
                                      ),
                                    if (inRibbon && (ribbonPrev || ribbonNext))
                                      Positioned(
                                        top: 11,
                                        bottom: 4,
                                        left: ribbonPrev ? 0 : 4,
                                        right: ribbonNext ? 0 : 4,
                                        child: DecoratedBox(
                                          decoration: BoxDecoration(
                                            color: palette.sageSoft,
                                            borderRadius:
                                                BorderRadius.horizontal(
                                              left: ribbonPrev
                                                  ? Radius.zero
                                                  : const Radius.circular(999),
                                              right: ribbonNext
                                                  ? Radius.zero
                                                  : const Radius.circular(999),
                                            ),
                                          ),
                                        ),
                                      ),
                                    Padding(
                                      padding: const EdgeInsets.all(1),
                                      child: Material(
                                        type: MaterialType.transparency,
                                        borderRadius: BorderRadius.circular(12),
                                        clipBehavior: Clip.antiAlias,
                                        child: InkWell(
                                          borderRadius:
                                              BorderRadius.circular(12),
                                          onTap: openDay,
                                          hoverColor: Colors.transparent,
                                          focusColor: Colors.transparent,
                                          onHover: (hovering) {
                                            if (!hovering &&
                                                _hoveredDay != date) {
                                              return;
                                            }
                                            setState(() => _hoveredDay =
                                                hovering ? date : null);
                                          },
                                          onFocusChange: (focused) {
                                            if (!focused &&
                                                _focusedDay != date) {
                                              return;
                                            }
                                            setState(() => _focusedDay =
                                                focused ? date : null);
                                          },
                                          child: Stack(
                                            alignment: Alignment.center,
                                            children: [
                                              if (showPaw)
                                                CustomPaint(
                                                  size: const Size(38, 38),
                                                  painter: MelbelPawPainter(
                                                    fillColor: pawFill,
                                                    strokeColor: pawStroke,
                                                    strokeWidth:
                                                        pawStroke != null
                                                            ? 2.0
                                                            : 0,
                                                    dashed: isRepairDay,
                                                  ),
                                                ),
                                              Transform.translate(
                                                offset: Offset(
                                                  0,
                                                  showPaw ? 5.5 : 0,
                                                ),
                                                child: Text(
                                                  '${date.day}',
                                                  style: theme
                                                      .textTheme.titleMedium
                                                      ?.copyWith(
                                                    fontSize: 15.5,
                                                    color: textColor,
                                                    fontWeight: isToday ||
                                                            isDoneDay ||
                                                            isFreezeDay ||
                                                            hasSessions
                                                        ? FontWeight.w700
                                                        : FontWeight.w500,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                );
                              },
                            ),
                          ),
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 16,
                            runSpacing: 4,
                            children: [
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CustomPaint(
                                      painter: MelbelPawPainter(
                                        fillColor: streak != null
                                            ? palette.amberSoft
                                            : colors.primary,
                                        strokeColor: streak != null
                                            ? palette.amber
                                            : null,
                                        strokeWidth: streak != null ? 2.2 : 0,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    'Hôm nay',
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: surface.mutedInk,
                                    ),
                                  ),
                                ],
                              ),
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CustomPaint(
                                      painter: MelbelPawPainter(
                                        fillColor: colors.primary,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    streak != null
                                        ? 'Giữ nhịp'
                                        : 'Ngày có phiên',
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: surface.mutedInk,
                                    ),
                                  ),
                                ],
                              ),
                              if (streak != null)
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CustomPaint(
                                        painter: MelbelPawPainter(
                                          fillColor: palette.surface,
                                          strokeColor: colors.primary,
                                          strokeWidth: 2.2,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      'Khiên ngủ nướng',
                                      style:
                                          theme.textTheme.labelSmall?.copyWith(
                                        color: surface.mutedInk,
                                      ),
                                    ),
                                  ],
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                  Positioned(
                    top: 47,
                    left: 0,
                    right: 0,
                    child: IgnorePointer(
                      child: Center(
                        child: RepaintBoundary(
                          child: CustomPaint(
                            size: const Size(150, 28),
                            painter: _CalendarPeekingPawsPainter(
                              isDark: isDark,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_loading) ...[
                    const SizedBox(height: 10),
                    const ClipRRect(
                      borderRadius: BorderRadius.all(Radius.circular(999)),
                      child: LinearProgressIndicator(minHeight: 4),
                    ),
                  ],
                  if (_cached && !_loading && _error == null) ...[
                    const SizedBox(height: 6),
                    Center(
                      child: TextButton(
                        onPressed: _load,
                        child: const Text('Lịch đã lưu · Tải lại'),
                      ),
                    ),
                  ],
                  if (_error != null) ...[
                    const SizedBox(height: 10),
                    Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Container(
                          decoration: BoxDecoration(
                            color: surface.highlightCardBg,
                            borderRadius: BorderRadius.circular(
                              MelbelMetrics.miniCardRadius,
                            ),
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 8,
                          ),
                          child: Row(
                            children: [
                              Icon(
                                Icons.cloud_off_outlined,
                                color: surface.goldInk,
                                size: 20,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  'Chưa tải được lịch.',
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    fontSize: 14.5,
                                    fontWeight: FontWeight.w600,
                                    color: surface.ink,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              MelbelIconObjectButton(
                                icon: Icons.refresh_rounded,
                                tooltip: 'Thử tải lại',
                                size: 48,
                                tone: MelbelCardTone.neutral,
                                onPressed: _load,
                              ),
                            ],
                          ),
                        ),
                        Positioned(
                          top: -9,
                          left: 6,
                          child: IgnorePointer(
                            child: Transform.rotate(
                              angle: -0.55,
                              child: MelbelDoodleRays(
                                size: 16,
                                color: palette.amber,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                  if (!_loading &&
                      _error == null &&
                      _visibleSessions.isEmpty) ...[
                    const SizedBox(height: 10),
                    Container(
                      decoration: BoxDecoration(
                        color: surface.highlightCardBg,
                        borderRadius: BorderRadius.circular(
                          MelbelMetrics.miniCardRadius,
                        ),
                      ),
                      padding: const EdgeInsets.fromLTRB(12, 8, 10, 8),
                      child: Row(
                        children: [
                          const MelbelArtwork(
                            asset: MelbelAssets.sharedCalendar,
                            width: 42,
                            height: 34,
                            interactive: false,
                            semanticLabel: 'Lịch tháng trống',
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'Tháng này chưa có phiên.',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontSize: 15,
                                color: surface.ink,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          IconButton(
                            tooltip: 'Thêm việc vào hôm nay',
                            constraints: const BoxConstraints(
                              minWidth: 40,
                              minHeight: 40,
                            ),
                            padding: EdgeInsets.zero,
                            onPressed: () =>
                                _addTaskForDay(DateUtils.dateOnly(today)),
                            icon: Container(
                              width: 38,
                              height: 38,
                              decoration: BoxDecoration(
                                color: surface.goldWash,
                                borderRadius: BorderRadius.circular(11),
                              ),
                              alignment: Alignment.center,
                              child: MelbelPackIcon(
                                'plus',
                                size: 15,
                                color: surface.goldInk,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  _buildUtilitiesStrip(surface, theme),
                  const SizedBox(height: 14),
                  _buildSelectedDayPreview(surface, theme),
                  if (!widget.embeddedInShell) ...[
                    const SizedBox(height: 14),
                    Stack(
                      clipBehavior: Clip.none,
                      children: [
                        PrimaryCta(
                          label: 'Thêm việc',
                          icon: Icons.add_rounded,
                          height: 52,
                          onPressed: () =>
                              _addTaskForDay(DateUtils.dateOnly(today)),
                        ),
                        Positioned(
                          top: 8,
                          right: 20,
                          child: IgnorePointer(
                            child: Transform.rotate(
                              angle: 0.45,
                              child: MelbelDoodleRays(
                                size: 18,
                                color: Colors.white.withValues(alpha: 0.85),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

enum _CalendarBadgeKind { upcoming, sage, amber, neutral }

class _CalendarSurfaceTokens {
  const _CalendarSurfaceTokens({
    required this.canvasBg,
    required this.skyBandBg,
    required this.highlightCardBg,
    required this.weekWashBg,
    required this.hairline,
    required this.ink,
    required this.mutedInk,
    required this.accent,
    required this.goldWash,
    required this.goldInk,
    required this.futureTimeInk,
  });

  factory _CalendarSurfaceTokens.of(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    if (isDark) {
      return const _CalendarSurfaceTokens(
        canvasBg: Color(0xFF2B2139),
        skyBandBg: Color(0xFF352845),
        highlightCardBg: Color(0xFF423452),
        weekWashBg: Color(0xFF3E3328),
        hairline: Color(0xFF695672),
        ink: Color(0xFFFAF5FF),
        mutedInk: Color(0xFFD5C4DF),
        accent: Color(0xFFD2AEF6),
        goldWash: Color(0xFF46392C),
        goldInk: Color(0xFFF0C652),
        futureTimeInk: Color(0xFFF0C652),
      );
    }
    return const _CalendarSurfaceTokens(
      canvasBg: Color(0xFFFEFAF7),
      skyBandBg: Color(0xFFF3E9FF),
      highlightCardBg: Color(0xFFF3E9FF),
      weekWashBg: Color(0xFFFFF5DF),
      hairline: Color(0xFFEBDDF5),
      ink: Color(0xFF351844),
      mutedInk: Color(0xFF6C5B7B),
      accent: Color(0xFF6A3AB2),
      goldWash: Color(0xFFFDF2D8),
      goldInk: Color(0xFFC98B2B),
      futureTimeInk: Color(0xFF8A5A10),
    );
  }

  final Color canvasBg;
  final Color skyBandBg;
  final Color highlightCardBg;
  final Color weekWashBg;
  final Color hairline;
  final Color ink;
  final Color mutedInk;
  final Color accent;
  final Color goldWash;
  final Color goldInk;
  final Color futureTimeInk;
}

class _CalendarPeekerBackdropPainter extends CustomPainter {
  const _CalendarPeekerBackdropPainter({required this.isDark});

  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;

    // 1. Warm moon halo behind Melbel's ears
    final moonPaint = Paint()
      ..color = isDark ? const Color(0xFFA797C4) : const Color(0xFFFFF7E0);
    canvas.drawCircle(Offset(w * 0.50, 50), 44, moonPaint);

    // 2. Soft pastel lavender cloud puffs flanking left and right along card rim
    final backCloud = Paint()
      ..color = isDark ? const Color(0xFF3D3252) : const Color(0xFFE4D8F8);
    final frontCloud = Paint()
      ..color = isDark ? const Color(0xFF4B3E66) : const Color(0xFFD6C7F4);

    canvas.drawCircle(Offset(w * 0.16, 66), 15, backCloud);
    canvas.drawCircle(Offset(w * 0.27, 58), 18, frontCloud);
    canvas.drawCircle(Offset(w * 0.84, 66), 15, backCloud);
    canvas.drawCircle(Offset(w * 0.73, 58), 18, frontCloud);

    // 3. Two curved Purple & Gold leaves peeking cleanly from the left cloud
    final darkLeaf = Paint()
      ..color = isDark ? const Color(0xFF7D62B8) : const Color(0xFF9E84DB);
    final lightLeaf = Paint()
      ..color = isDark ? const Color(0xFFD6AE48) : const Color(0xFFF0C652);
    final veinPaint = Paint()
      ..color = isDark ? const Color(0xFF5D4691) : const Color(0xFF7D62B8)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2
      ..strokeCap = StrokeCap.round;

    void drawLeaf(
      Offset base,
      double angle,
      double len,
      double halfWidth,
      Paint fill,
    ) {
      canvas.save();
      canvas.translate(base.dx, base.dy);
      canvas.rotate(angle);
      final path = Path()
        ..moveTo(0, 0)
        ..quadraticBezierTo(-halfWidth, -len * 0.48, 0, -len)
        ..quadraticBezierTo(halfWidth, -len * 0.48, 0, 0)
        ..close();
      canvas.drawPath(path, fill);
      canvas.drawLine(
          Offset(0, -len * 0.08), Offset(0, -len * 0.78), veinPaint);
      canvas.restore();
    }

    drawLeaf(Offset(w * 0.34, 60), -0.45, 32, 7.8, darkLeaf);
    drawLeaf(Offset(w * 0.30, 63), -0.92, 25, 6.4, lightLeaf);
  }

  @override
  bool shouldRepaint(_CalendarPeekerBackdropPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

class _CalendarPeekingPawsPainter extends CustomPainter {
  const _CalendarPeekingPawsPainter({required this.isDark});

  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final shadowPaint = Paint()
      ..color = Colors.black.withValues(alpha: isDark ? 0.35 : 0.14);
    final pawFill = Paint()..color = const Color(0xFF18181B);
    final creasePaint = Paint()
      ..color = const Color(0xFF3E3E46)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4
      ..strokeCap = StrokeCap.round;

    void drawPaw(double cx) {
      // Soft contact shadow onto the top border of the calendar card
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(center: Offset(cx, 16.5), width: 28, height: 22),
          const Radius.circular(11),
        ),
        shadowPaint,
      );

      final pawRect = Rect.fromCenter(
        center: Offset(cx, 13.5),
        width: 26,
        height: 21,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(pawRect, const Radius.circular(10.5)),
        pawFill,
      );

      // Subtle toe dividers for chubby paw feel
      canvas.drawLine(
        Offset(cx - 4.5, 19.5),
        Offset(cx - 4.5, 22.8),
        creasePaint,
      );
      canvas.drawLine(
        Offset(cx + 4.5, 19.5),
        Offset(cx + 4.5, 22.8),
        creasePaint,
      );
    }

    drawPaw(35);
    drawPaw(size.width - 35);
  }

  @override
  bool shouldRepaint(_CalendarPeekingPawsPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

enum _CalendarSessionAction { start, reschedule, delete }

class _CalendarManageSessionRequest {
  const _CalendarManageSessionRequest({required this.session});

  final FocusSessionInfo session;
}

class _CalendarDeleteTaskRequest {
  const _CalendarDeleteTaskRequest({
    required this.taskId,
    required this.taskTitle,
    this.taskRevision,
  });

  final String taskId;
  final String taskTitle;
  final int? taskRevision;
}
