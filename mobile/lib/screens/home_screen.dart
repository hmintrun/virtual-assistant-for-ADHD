import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../core/api_client.dart';
import '../core/responsive_layout.dart';
import '../core/theme.dart';
import '../models/focus_session_model.dart';
import '../providers/focus_provider.dart';
import '../providers/streak_provider.dart';
import '../providers/task_provider.dart';
import '../providers/theme_provider.dart';
import '../services/adaptation_api.dart';
import '../services/pre_session_reminder_sync.dart';
import '../services/schedule_service.dart';
import '../widgets/melbel_artwork.dart';
import '../widgets/melbel_habitat_banner.dart';
import '../widgets/melbel_ui.dart';
import '../widgets/shimmer_loading.dart';
import '../widgets/streak_widgets.dart';
import '../widgets/task_delete_sheet.dart';
import 'focus_review_screens.dart';
import 'focus_screen.dart';
import 'candidate_review_screen.dart';
import 'support_screens.dart';
import 'task_entry_screen.dart';
import 'task_summary_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    this.api,
    this.embeddedInShell = false,
    this.refreshSignal,
    this.onSwitchTab,
    super.key,
  });

  final ApiClient? api;
  final bool embeddedInShell;
  final ValueListenable<int>? refreshSignal;
  final ValueChanged<int>? onSwitchTab;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  late final _api = widget.api ?? ApiClient();
  late final _schedule = ScheduleService(_api);
  late final _adaptation = AdaptationApi(_api);
  bool _showPendingProposal = false;
  bool _showSuggestion = false;
  Future<List<Map<String, dynamic>>>? _sessions;
  Object? _confirmedTask;
  String? _scheduleStatusLine;
  bool _showLaterToday = true;
  FocusProvider? _observedFocus;
  int _lastHandledSyncRevision = 0;
  bool _openingRecoveredCheckIn = false;
  String? _expiredNoticeRunId;
  bool _showingStreakCelebration = false;
  final Set<String> _pendingDeleteTaskIds = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.refreshSignal?.addListener(_onShellRefresh);
    _refreshAdaptation();
  }

  @override
  void didUpdateWidget(covariant HomeScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.refreshSignal, widget.refreshSignal)) {
      oldWidget.refreshSignal?.removeListener(_onShellRefresh);
      widget.refreshSignal?.addListener(_onShellRefresh);
    }
  }

  void _onShellRefresh() {
    if (!mounted) return;
    unawaited(_refreshAll());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final focus = context.read<FocusProvider>();
    if (!identical(_observedFocus, focus)) {
      _observedFocus?.removeListener(_onFocusChanged);
      _lastHandledSyncRevision = focus.scheduleSyncRevision;
      _observedFocus = focus..addListener(_onFocusChanged);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _handleRecoveredCheckIn(focus);
      });
    }
  }

  @override
  void dispose() {
    widget.refreshSignal?.removeListener(_onShellRefresh);
    WidgetsBinding.instance.removeObserver(this);
    _observedFocus?.removeListener(_onFocusChanged);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refreshAdaptation();
      final focus = _observedFocus;
      if (focus != null) unawaited(_refreshCheckInAfterResume(focus));
    }
  }

  void _onFocusChanged() {
    final focus = _observedFocus;
    if (focus == null) return;
    final syncChanged = focus.scheduleSyncRevision != _lastHandledSyncRevision;
    if (syncChanged) {
      _lastHandledSyncRevision = focus.scheduleSyncRevision;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _handleRecoveredCheckIn(focus);
      if (syncChanged) {
        unawaited(_refreshAll());
      }
    });
  }

  Future<void> _refreshCheckInAfterResume(FocusProvider focus) async {
    if (focus.stage == FocusStage.ended && focus.serverRunId != null) {
      await focus.refreshRunCheckIn();
    }
    if (mounted) _handleRecoveredCheckIn(focus);
  }

  void _handleRecoveredCheckIn(FocusProvider focus) {
    final noticeRunId = focus.serverRunId ?? focus.session?.sessionId;
    if (focus.checkInExpired &&
        noticeRunId != null &&
        _expiredNoticeRunId != noticeRunId) {
      _expiredNoticeRunId = noticeRunId;
      showMelbelSnackBar(
        context,
        'Phiên check-in đã hết hạn. Lịch hiện tại vẫn được giữ nguyên.',
        duration: const Duration(seconds: 5),
      );
      focus.clearCheckInExpiredBanner();
      return;
    }
    if (!focus.awaitingCheckIn || _openingRecoveredCheckIn) return;
    _openingRecoveredCheckIn = true;
    unawaited(Navigator.of(context)
        .push(MaterialPageRoute<void>(
      builder: (_) => const FocusScreen(),
    ))
        .whenComplete(() {
      _openingRecoveredCheckIn = false;
      if (mounted) {
        _refreshAdaptation();
        _refreshSchedule();
      }
    }));
  }

  Future<bool> _hasPendingProposal() async {
    try {
      return await _adaptation.currentProposal() != null;
    } on ApiException {
      final cached = await _adaptation.cachedProposal();
      return cached?['status'] == 'pending';
    }
  }

  Future<bool> _hasCurrent(
    Future<Map<String, dynamic>?> Function() load,
  ) async {
    try {
      return await load() != null;
    } on ApiException {
      return false;
    }
  }

  Future<void> _refreshAdaptation() async {
    final current = await Future.wait([
      _hasPendingProposal(),
      _hasCurrent(_adaptation.suggestion),
    ]);
    if (!mounted) return;
    setState(() {
      _showPendingProposal = current[0];
      _showSuggestion = current[1];
    });
  }

  Future<void> _openAdaptation(String route) async {
    await Navigator.of(context).pushNamed(route);
    if (!mounted) return;
    _refreshAdaptation();
    _refreshSchedule();
  }

  void _loadWhenTaskChanges() {
    final confirmed = context.watch<TaskProvider>().confirmedTask;
    if (_sessions == null || !identical(_confirmedTask, confirmed)) {
      _confirmedTask = confirmed;
      _sessions = _loadSessions();
    }
  }

  Future<List<Map<String, dynamic>>> _loadSessions() async {
    final now = DateTime.now();
    final streak = StreakProvider.maybeOf(context, listen: false);
    final items = await _schedule.loadSessions(
      DateUtils.dateOnly(now),
      DateTime(now.year, now.month, now.day + 30),
      includeTitles: true,
    );
    if (streak != null) {
      unawaited(streak.ingestCompletedSessions(items));
      unawaited(streak.syncFromBackend());
    }
    if (mounted) {
      final upcoming = items
          .where((row) => row['status'] == 'scheduled')
          .map(FocusSessionInfo.fromJson)
          .where((s) => s.scheduledEnd.isAfter(now))
          .toList()
        ..sort((a, b) => a.scheduledStart.compareTo(b.scheduledStart));
      final todayCount = upcoming
          .where((s) => DateUtils.isSameDay(s.scheduledStart.toLocal(), now))
          .length;
      String statusLine;
      if (upcoming.isEmpty) {
        statusLine = 'Chưa có phiên đã chốt';
      } else {
        final next = upcoming.first;
        final t = next.scheduledStart.toLocal();
        final hh = t.hour.toString().padLeft(2, '0');
        final mm = t.minute.toString().padLeft(2, '0');
        statusLine = todayCount > 0
            ? 'Hôm nay $todayCount phiên · Tiếp theo $hh:$mm'
            : 'Phiên tiếp lúc $hh:$mm (${t.day}/${t.month})';
      }
      if (_scheduleStatusLine != statusLine) {
        setState(() => _scheduleStatusLine = statusLine);
      }
    }
    unawaited(PreSessionReminderSync.instance.sync(api: _api, sessions: items));
    return items;
  }

  void _maybeShowStreakCelebration(StreakProvider? streak) {
    if (_showingStreakCelebration || streak == null) return;
    if (streak.pendingCelebration == null) return;
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return;
    _showingStreakCelebration = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        if (!mounted) return;
        final event = streak.consumePendingCelebration();
        if (event == null) return;
        await showMelbelStreakCelebration(context, event);
      } finally {
        _showingStreakCelebration = false;
      }
    });
  }

  Future<void> _refreshAll() async {
    await _refreshAdaptation();
    if (!mounted) return;
    final next = _loadSessions();
    setState(() {
      _sessions = next;
    });
    try {
      await next;
    } catch (_) {}
  }

  void _refreshSchedule() {
    if (!mounted) return;
    setState(() {
      _sessions = _loadSessions();
    });
  }

  String get _greetingText {
    final hour = DateTime.now().hour;
    if (hour < 5) return 'Chào bạn!';
    if (hour < 12) return 'Chào buổi sáng!';
    if (hour < 18) return 'Chào buổi chiều!';
    return 'Chào buổi tối!';
  }

  Future<void> _openNewTask() async {
    try {
      await context.read<TaskProvider>().startNewDraft();
      if (!mounted) return;
      await Navigator.push(
        context,
        MaterialPageRoute<void>(builder: (_) => const TaskEntryScreen()),
      );
    } catch (error) {
      if (mounted) {
        showMelbelSnackBar(context, 'Chưa mở việc mới: $error');
      }
    }
  }

  Future<void> _resumeDraft() async {
    final task = context.read<TaskProvider>();
    if (!task.hasUnconfirmedDraft || task.isApiBusy) return;
    final draft = task.draft;
    final Widget screen;
    if (task.candidate != null) {
      screen = const CandidateReviewScreen();
    } else if (draft != null &&
        (draft.stage != 'collecting' ||
            draft.calendarSelections.isNotEmpty ||
            draft.clarificationIssues.isNotEmpty)) {
      screen = const TaskSummaryScreen();
    } else {
      screen = const TaskEntryScreen();
    }
    await Navigator.push(
        context, MaterialPageRoute<void>(builder: (_) => screen));
    _refreshSchedule();
  }

  String _draftStatusHint(TaskProvider task) {
    if (task.candidate != null) {
      return 'Sẵn sàng chốt';
    }
    final missing = <String>[
      if (task.scope.trim().isEmpty) 'Phạm vi',
      if (!task.hasAvailability) 'Giờ rảnh',
      if (task.deadline == null) 'Hạn chót',
    ];
    if (missing.isEmpty) {
      return 'Đủ thông tin';
    }
    return 'Thiếu: ${missing.join(' · ')}';
  }

  Future<void> _openFocus(FocusSessionInfo focusSession) async {
    final focus = context.read<FocusProvider>();
    if (focus.isActiveRun || focus.hasUnfinishedServerRun) {
      await _reopenFocus(focus);
      return;
    }
    final imminent = !focusSession.scheduledStart
        .isAfter(DateTime.now().add(const Duration(minutes: 15)));
    await focus.startSession(focusSession, skipReminder: imminent);
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute<void>(builder: (_) => const FocusScreen()),
    );
    _refreshAdaptation();
    _refreshSchedule();
  }

  Future<void> _reopenFocus(FocusProvider focus) async {
    if (focus.session == null ||
        (!focus.isActiveRun &&
            !focus.hasUnfinishedServerRun &&
            !focus.missedCheckIn)) {
      return;
    }
    await focus.refreshRunCheckIn();
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute<void>(builder: (_) => const FocusScreen()),
    );
    _refreshAdaptation();
    _refreshSchedule();
  }

  Future<void> _onTabSelected(int index) async {
    HapticFeedback.selectionClick();
    if (widget.onSwitchTab != null) {
      widget.onSwitchTab!(index);
      return;
    }
    if (index == 1) {
      await Navigator.of(context).pushNamed('/calendar');
      _refreshSchedule();
    } else if (index == 2) {
      await _openNewTask();
      _refreshSchedule();
    } else if (index == 3) {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const MelbelJournalTab()),
      );
    } else if (index == 4) {
      await Navigator.of(context).pushNamed('/account');
    }
  }

  @override
  Widget build(BuildContext context) {
    _loadWhenTaskChanges();
    final theme = Theme.of(context);
    final palette = context.melbel;
    final isDark = theme.brightness == Brightness.dark;
    final streak = StreakProvider.maybeOf(context);
    _maybeShowStreakCelebration(streak);

    final hasDraft =
        context.select<TaskProvider, bool>((task) => task.hasUnconfirmedDraft);
    final isActiveRun =
        context.select<FocusProvider, bool>((focus) => focus.isActiveRun);
    final resumeRun = context.select<FocusProvider, bool>((focus) =>
        focus.session != null &&
        (focus.isActiveRun ||
            focus.hasUnfinishedServerRun ||
            focus.missedCheckIn));
    final upcoming = _upcomingSessions(theme, palette,
        hasDraft: hasDraft, resumeRun: resumeRun);
    final now = DateTime.now();
    final compactDate =
        '${now.day.toString().padLeft(2, '0')}/${now.month.toString().padLeft(2, '0')}/${now.year}';
    final horizontalPad =
        MelbelLayout.pageInsets(context, top: 0, bottom: 0).horizontal / 2;

    return Scaffold(
      backgroundColor: Colors.transparent,
      bottomNavigationBar: widget.embeddedInShell
          ? null
          : MelbelFloatingNavBar(
              selectedIndex: 0,
              onSelected: _onTabSelected,
            ),
      body: ColoredBox(
        color: isDark ? const Color(0xFF2B2139) : const Color(0xFFFEFAF7),
        child: SafeArea(
          top: false,
          child: RefreshIndicator(
            color: palette.sage,
            backgroundColor: palette.surface,
            onRefresh: _refreshAll,
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: EdgeInsets.zero,
              children: [
                Consumer<FocusProvider>(
                  builder: (context, focus, _) {
                    if (focus.session == null ||
                        (!focus.isActiveRun &&
                            !focus.hasUnfinishedServerRun &&
                            !focus.missedCheckIn)) {
                      return const SizedBox.shrink();
                    }
                    return Padding(
                      padding: EdgeInsets.fromLTRB(
                        horizontalPad,
                        MediaQuery.paddingOf(context).top + 12,
                        horizontalPad,
                        12,
                      ),
                      child: MelbelEntrance(
                        child: MelbelCard(
                          flatSpecShadow: true,
                          color: MelbelFinchColors.surface(isDark),
                          borderRadius: MelbelMetrics.cardRadius,
                          padding:
                              const EdgeInsets.all(MelbelMetrics.cardPadding),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              MelbelStatusPill(
                                label: focus.isActiveRun
                                    ? 'Phiên đang chạy'
                                    : 'Chờ xác nhận kết quả',
                                icon: focus.isActiveRun
                                    ? Icons.timelapse_rounded
                                    : Icons.timer_outlined,
                                tone: MelbelCardTone.sage,
                              ),
                              const SizedBox(height: 10),
                              Text(
                                focus.session!.stepTitle,
                                style: theme.textTheme.titleMedium?.copyWith(
                                  color: MelbelFinchColors.text(isDark),
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(height: 14),
                              PrimaryCta(
                                label: focus.hasUnfinishedServerRun ||
                                        focus.missedCheckIn
                                    ? 'Xem kết quả phiên'
                                    : focus.stage == FocusStage.recovery
                                        ? 'Khôi phục phiên'
                                        : 'Quay lại phiên',
                                icon: Icons.play_arrow_rounded,
                                height: 40,
                                minHitHeight: 44,
                                borderRadius: MelbelMetrics.buttonRadius,
                                flatSpecStyle: true,
                                backgroundColor:
                                    MelbelFinchColors.primary(isDark),
                                foregroundColor:
                                    MelbelFinchColors.onPrimary(isDark),
                                onPressed: () => _reopenFocus(focus),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
                MelbelHabitatBanner(
                  fullBleed: true,
                  includeSafeTop: !resumeRun,
                  compact: false,
                  greeting: _greetingText,
                  compactDate: compactDate,
                  whisper: isActiveRun
                      ? 'Phiên đang chạy'
                      : (_scheduleStatusLine ?? 'Sẵn sàng hôm nay'),
                  streak: streak,
                  outfitMonth: streak?.equippedOutfitMonth,
                  expression: streak?.todayDone == true
                      ? CatExpression.happy
                      : streak?.repairPending == true
                          ? CatExpression.sleepy
                          : CatExpression.neutral,
                  topOverlay: Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Hôm nay',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.headlineSmall?.copyWith(
                            fontSize: MelbelMetrics.pageTitleSize,
                            height: 1.2,
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.35,
                            color: MelbelCalmSurface.ink(isDark),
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
                        constraints: const BoxConstraints(
                          minWidth: 48,
                          minHeight: 48,
                        ),
                        padding: EdgeInsets.zero,
                        onPressed: () =>
                            Navigator.of(context).pushNamed('/help'),
                        icon: Icon(
                          Icons.help_outline_rounded,
                          size: 23,
                          color: MelbelCalmSurface.ink(isDark),
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    horizontalPad,
                    12,
                    horizontalPad,
                    MelbelMetrics.pageBottom,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (resumeRun)
                        MelbelCard(
                          flatSpecShadow: true,
                          color: MelbelFinchColors.surface(isDark),
                          borderRadius: MelbelMetrics.cardRadius,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 6,
                          ),
                          child: MelbelDisclosure(
                            boxed: false,
                            title: 'Xem lịch tiếp theo',
                            icon: Icons.today_outlined,
                            children: [upcoming],
                          ),
                        )
                      else
                        upcoming,
                      if (hasDraft) ...[
                        const SizedBox(height: 8),
                        MelbelCard(
                          flatSpecShadow: true,
                          color: palette.surface,
                          borderRadius: MelbelMetrics.cardRadius,
                          padding: EdgeInsets.zero,
                          child: Stack(
                            children: [
                              Positioned(
                                left: 0,
                                top: 0,
                                bottom: 0,
                                width: 4.5,
                                child: ColoredBox(color: palette.amber),
                              ),
                              Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  18.5,
                                  12,
                                  12,
                                  12,
                                ),
                                child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.stretch,
                                      children: [
                                        Row(
                                          mainAxisAlignment:
                                              MainAxisAlignment.spaceBetween,
                                          children: [
                                            Flexible(
                                              child: Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                  horizontal: 10,
                                                  vertical: 4,
                                                ),
                                                decoration: BoxDecoration(
                                                  color: palette.amberSoft,
                                                  borderRadius:
                                                      BorderRadius.circular(
                                                          999),
                                                ),
                                                child: Row(
                                                  mainAxisSize:
                                                      MainAxisSize.min,
                                                  children: [
                                                    MelbelPackIcon(
                                                      'edit',
                                                      size: 15,
                                                      color: palette.onAmberSoft,
                                                    ),
                                                    const SizedBox(width: 5),
                                                    Flexible(
                                                      child: Text(
                                                        'Bản nháp',
                                                        maxLines: 1,
                                                        overflow: TextOverflow
                                                            .ellipsis,
                                                        style: theme.textTheme
                                                            .labelMedium
                                                            ?.copyWith(
                                                          fontSize: 13.5,
                                                          color: palette
                                                              .onAmberSoft,
                                                          fontWeight:
                                                              FontWeight.w800,
                                                        ),
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 6),
                                            IconButton(
                                              tooltip: 'Ẩn bản nháp',
                                              constraints: const BoxConstraints(
                                                minWidth: 44,
                                                minHeight: 44,
                                              ),
                                              padding: EdgeInsets.zero,
                                              onPressed: context
                                                      .read<TaskProvider>()
                                                      .isApiBusy
                                                  ? null
                                                  : () async {
                                                      final task = context.read<
                                                          TaskProvider>();
                                                      try {
                                                        await task
                                                            .deleteCurrentDraft();
                                                      } catch (_) {
                                                        task.clearDraft();
                                                      }
                                                    },
                                              icon: Icon(
                                                Icons.close_rounded,
                                                size: 20,
                                                color: palette.onSurfaceVariant,
                                              ),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(height: 6),
                                        Row(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.center,
                                          children: [
                                            Expanded(
                                              child: Column(
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.start,
                                                children: [
                                                  Text(
                                                    context
                                                        .read<TaskProvider>()
                                                        .title,
                                                    maxLines: 2,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: theme
                                                        .textTheme.titleMedium
                                                        ?.copyWith(
                                                      fontSize: 18,
                                                      height: 1.3,
                                                      fontWeight:
                                                          FontWeight.w800,
                                                      color: palette.onSurface,
                                                    ),
                                                  ),
                                                  const SizedBox(height: 4),
                                                  Text(
                                                    _draftStatusHint(
                                                      context
                                                          .read<TaskProvider>(),
                                                    ),
                                                    maxLines: 2,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: theme
                                                        .textTheme.bodySmall
                                                        ?.copyWith(
                                                      color: palette
                                                          .onSurfaceVariant,
                                                      fontWeight:
                                                          FontWeight.w600,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                            const SizedBox(width: 10),
                                            const MelbelArtwork(
                                              asset: MelbelAssets
                                                  .summaryColorSwatches,
                                              width: 52,
                                              height: 56,
                                              semanticLabel:
                                                  'Bản nháp công việc',
                                            ),
                                          ],
                                        ),
                                        const SizedBox(height: 12),
                                        PrimaryCta(
                                          label: 'Làm tiếp bản nháp',
                                          icon: Icons.play_arrow_rounded,
                                          height: 44,
                                          minHitHeight: 44,
                                          borderRadius:
                                              MelbelMetrics.buttonRadius,
                                          flatSpecStyle: true,
                                          backgroundColor: palette.sage,
                                          foregroundColor: palette.onSage,
                                          onPressed: context
                                                  .read<TaskProvider>()
                                                  .isApiBusy
                                              ? null
                                              : _resumeDraft,
                                        ),
                                      ],
                                    ),
                              ),
                            ],
                          ),
                        ),
                      ],
                      if (_showPendingProposal) ...[
                        const SizedBox(height: 8),
                        _AdaptationBanner(
                          eyebrow: 'Lịch chờ duyệt',
                          message: '',
                          icon: Icons.event_repeat_rounded,
                          isDark: isDark,
                          onTap: () => _openAdaptation('/schedule-change'),
                        ),
                      ],
                      if (_showSuggestion) ...[
                        const SizedBox(height: 8),
                        _AdaptationBanner(
                          eyebrow: 'Gợi ý nhịp học',
                          message: '',
                          icon: Icons.auto_awesome_outlined,
                          isDark: isDark,
                          onTap: () => _openAdaptation('/settings'),
                        ),
                      ],
                      const SizedBox(height: 8),
                      FutureBuilder<List<Map<String, dynamic>>>(
                        future: _sessions,
                        builder: (context, snapshot) {
                          final hasScheduledSessions = snapshot.data?.any(
                                (row) => row['status'] == 'scheduled',
                              ) ??
                              false;
                          return _HomeQuickDockCard(
                            palette: palette,
                            isDark: isDark,
                            compact:
                                hasDraft || resumeRun || hasScheduledSessions,
                            onAskSchedule: () => Navigator.of(context).push(
                              MaterialPageRoute<void>(
                                builder: (_) =>
                                    const CalendarVoiceQuestionScreen(),
                              ),
                            ),
                            onOpenThoughts: () =>
                                Navigator.of(context).pushNamed('/thoughts'),
                          );
                        },
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _upcomingSessions(ThemeData theme, MelbelPalette palette,
      {required bool hasDraft, required bool resumeRun}) {
    return FutureBuilder<List<Map<String, dynamic>>>(
      future: _sessions,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          final isDark = theme.brightness == Brightness.dark;
          return MelbelCard(
            flatSpecShadow: true,
            color: MelbelFinchColors.surface(isDark),
            borderRadius: MelbelMetrics.cardRadius,
            padding: const EdgeInsets.all(MelbelMetrics.cardPadding),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    MelbelStickerBadge(
                      icon: Icons.event_note_rounded,
                      backgroundColor: MelbelFinchColors.stickerPair(
                        1,
                        isDark: isDark,
                      ).$1,
                      iconColor: MelbelFinchColors.stickerPair(
                        1,
                        isDark: isDark,
                      ).$2,
                      size: 40,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        'Chưa tải được lịch',
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontSize: 16,
                          height: 24 / 16,
                          fontWeight: FontWeight.w700,
                          color: MelbelFinchColors.text(isDark),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                if (widget.embeddedInShell)
                  PrimaryCta(
                    label: 'Thử tải lại',
                    icon: Icons.refresh_rounded,
                    height: 44,
                    minHitHeight: 48,
                    borderRadius: MelbelMetrics.buttonRadius,
                    flatSpecStyle: true,
                    backgroundColor: MelbelFinchColors.primary(isDark),
                    foregroundColor: MelbelFinchColors.onPrimary(isDark),
                    onPressed: _refreshSchedule,
                  )
                else
                  Row(
                    children: [
                      MelbelIconObjectButton(
                        icon: Icons.refresh_rounded,
                        tooltip: 'Thử tải lại',
                        size: 48,
                        tone: MelbelCardTone.neutral,
                        onPressed: _refreshSchedule,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: PrimaryCta(
                          label: 'Thêm việc',
                          icon: Icons.add_rounded,
                          height: 44,
                          minHitHeight: 48,
                          borderRadius: MelbelMetrics.buttonRadius,
                          flatSpecStyle: true,
                          backgroundColor: MelbelFinchColors.primary(isDark),
                          foregroundColor: MelbelFinchColors.onPrimary(isDark),
                          onPressed: _openNewTask,
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          );
        }
        if (!snapshot.hasData) {
          return const MelbelLoadingSkeleton(
            cardCount: 2,
            caption: 'Đang tải lịch trình hôm nay...',
          );
        }
        final focus = context.watch<FocusProvider>();
        final isDark = theme.brightness == Brightness.dark;
        final now = DateTime.now();
        final sessions = snapshot.data!
            .where((row) => row['status'] == 'scheduled')
            .map(FocusSessionInfo.fromJson)
            .where((session) =>
                session.scheduledEnd.isAfter(now) &&
                !(focus.stage == FocusStage.ended &&
                    session.sessionId == focus.session?.sessionId) &&
                !(focus.isActiveRun &&
                    session.sessionId == focus.session?.sessionId) &&
                !(session.taskId != null &&
                    _pendingDeleteTaskIds.contains(session.taskId)))
            .toList()
          ..sort(
            (a, b) => a.scheduledStart.compareTo(b.scheduledStart),
          );
        if (sessions.isEmpty && resumeRun) {
          return const Text('Chưa có phiên nào sau phiên này.');
        }
        if (sessions.isEmpty && hasDraft) return const SizedBox.shrink();
        if (resumeRun) {
          final next = sessions.first;
          return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(next.stepTitle, style: theme.textTheme.titleMedium),
                Text(MaterialLocalizations.of(context)
                    .formatFullDate(next.scheduledStart.toLocal())),
                TextButton(
                    onPressed: () => _onTabSelected(1),
                    child: const Text('Mở lịch')),
              ]);
        }
        final todayTotal = sessions
            .where((session) => DateUtils.isSameDay(
                  session.scheduledStart.toLocal(),
                  now,
                ))
            .length;
        final today = sessions
            .skip(1)
            .where((session) => DateUtils.isSameDay(
                  session.scheduledStart.toLocal(),
                  now,
                ))
            .toList();

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (sessions.isNotEmpty) ...[
              _FinchHomeGoalHeader(
                label: todayTotal > 0 ? 'Phiên hôm nay' : 'Phiên tiếp theo',
                icon: todayTotal > 0
                    ? Icons.calendar_today_outlined
                    : Icons.spa_outlined,
                isDark: isDark,
                onAdd: widget.embeddedInShell ? null : _openNewTask,
              ),
              const SizedBox(height: 8),
            ] else
              const SizedBox(height: 2),
            if (sessions.isEmpty)
              MelbelCard(
                flatSpecShadow: true,
                color: palette.surface,
                borderRadius: MelbelMetrics.cardRadius,
                padding: const EdgeInsets.all(MelbelMetrics.cardPadding),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          child: Text(
                            'Chưa có phiên',
                            style: theme.textTheme.titleLarge?.copyWith(
                              fontSize: 18,
                              fontWeight: FontWeight.w800,
                              color: palette.onSurface,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        const MelbelArtwork(
                          asset: MelbelAssets.summaryCatChecklist,
                          width: 68,
                          height: 48,
                          semanticLabel: 'Melbel sẵn sàng lên lịch',
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: _HomeLoopStepChip(
                            icon: Icons.mic_none_rounded,
                            label: 'Nói/Gõ',
                            badgeIndex: 0,
                            isDark: isDark,
                            palette: palette,
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: Icon(
                            Icons.arrow_forward_rounded,
                            size: 16,
                            color: palette.onSurfaceVariant,
                          ),
                        ),
                        Expanded(
                          child: _HomeLoopStepChip(
                            icon: Icons.auto_awesome_rounded,
                            label: 'Chia nhỏ',
                            badgeIndex: 1,
                            isDark: isDark,
                            palette: palette,
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: Icon(
                            Icons.arrow_forward_rounded,
                            size: 16,
                            color: palette.onSurfaceVariant,
                          ),
                        ),
                        Expanded(
                          child: _HomeLoopStepChip(
                            icon: Icons.play_arrow_rounded,
                            label: 'Tập trung',
                            badgeIndex: 2,
                            isDark: isDark,
                            palette: palette,
                          ),
                        ),
                      ],
                    ),
                    if (!widget.embeddedInShell) ...[
                      const SizedBox(height: 14),
                      PrimaryCta(
                        label: 'Thêm việc',
                        icon: Icons.add_rounded,
                        height: 46,
                        minHitHeight: 48,
                        borderRadius: MelbelMetrics.buttonRadius,
                        flatSpecStyle: true,
                        backgroundColor: palette.sage,
                        foregroundColor: palette.onSage,
                        onPressed: _openNewTask,
                      ),
                    ],
                  ],
                ),
              )
            else
              _sessionTile(sessions.first, isNextHero: true, badgeIndex: 0),
            if (today.isNotEmpty) ...[
              const SizedBox(height: 12),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: Material(
                  type: MaterialType.transparency,
                  borderRadius: BorderRadius.circular(12),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () {
                      HapticFeedback.selectionClick();
                      setState(() => _showLaterToday = !_showLaterToday);
                    },
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 42),
                    child: LayoutBuilder(
                      builder: (context, rowConstraints) {
                        final headingFg = isDark
                            ? const Color(0xFFFAF5FF)
                            : const Color(0xFF352044);
                        final accentCountColor = isDark
                            ? const Color(0xFFD2AEF6)
                            : const Color(0xFF895EC7);
                        final chevronColor = isDark
                            ? const Color(0xFFC1AFD1)
                            : const Color(0xFF857197);
                        final maxLabelWidth =
                            (rowConstraints.maxWidth - 76).clamp(80.0, 600.0);
                        return Row(
                          children: [
                            ConstrainedBox(
                              constraints: BoxConstraints(
                                maxWidth: maxLabelWidth,
                              ),
                              child: Text(
                                'Còn lại hôm nay',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontSize: 15.5,
                                  height: 1.3,
                                  color: headingFg,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              '${today.length}',
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontSize: 15.5,
                                color: accentCountColor,
                                fontWeight: FontWeight.w700,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                            const Spacer(),
                            Icon(
                              _showLaterToday
                                  ? Icons.keyboard_arrow_up_rounded
                                  : Icons.keyboard_arrow_down_rounded,
                              size: 20,
                              color: chevronColor,
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
              ),
              ),
              Container(
                height: 1,
                color: isDark
                    ? const Color(0xFF695672)
                    : const Color(0xFFE4D7ED),
              ),
              AnimatedSize(
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 200),
                curve: Curves.easeOutCubic,
                alignment: Alignment.topCenter,
                child: _showLaterToday
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (var i = 0; i < today.length; i++)
                            _sessionTile(
                              today[i],
                              badgeIndex: i + 1,
                              isLastUpcoming: i == today.length - 1,
                            ),
                        ],
                      )
                    : const SizedBox.shrink(),
              ),
            ],
          ],
        );
      },
    );
  }

  Future<void> _manageSessionSchedule(FocusSessionInfo session) async {
    final changed = await showMelbelSessionManageSheet(
      context,
      session: session,
      api: _api,
    );
    if (changed && mounted) {
      await _refreshAll();
    }
  }

  Future<void> _confirmDeleteSessionTask(FocusSessionInfo session) async {
    final taskId = session.taskId;
    if (taskId == null || taskId.isEmpty) return;
    final title = session.taskTitle != 'Phiên tập trung'
        ? session.taskTitle
        : session.stepTitle;
    scheduleTaskDeleteWithUndo(
      context,
      taskId: taskId,
      taskTitle: title,
      taskRevision: session.taskRevision,
      api: _api,
      onOptimisticHide: () {
        if (!mounted) return;
        setState(() => _pendingDeleteTaskIds.add(taskId));
      },
      onRestore: () {
        if (!mounted) return;
        setState(() => _pendingDeleteTaskIds.remove(taskId));
      },
      onCommitted: () {
        if (!mounted) return;
        setState(() => _pendingDeleteTaskIds.remove(taskId));
        unawaited(_refreshAll());
      },
    );
  }

  Widget _sessionTile(
    FocusSessionInfo session, {
    bool isNextHero = false,
    int badgeIndex = 0,
    bool isLastUpcoming = false,
  }) {
    final now = DateTime.now();
    final start = session.scheduledStart.toLocal();
    final end = session.scheduledEnd.toLocal();
    final localizations = MaterialLocalizations.of(context);
    String clock(DateTime date) => localizations.formatTimeOfDay(
          TimeOfDay.fromDateTime(date),
          alwaysUse24HourFormat: true,
        );

    final date = isNextHero && !DateUtils.isSameDay(start, now)
        ? '${start.day}/${start.month} · '
        : '';
    final durationMinutes = (session.plannedDurationSeconds / 60).ceil();
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final canDelete = session.taskId != null && session.taskId!.isNotEmpty;

    final heroCardBg =
        isDark ? const Color(0xFF423452) : const Color(0xFFF7EEFE);
    final heroTimeColor =
        isDark ? const Color(0xFFD2AEF6) : const Color(0xFF895EC7);
    final primaryTextColor =
        isDark ? const Color(0xFFFAF5FF) : const Color(0xFF352044);
    final secondaryTextColor =
        isDark ? const Color(0xFFC1AFD1) : const Color(0xFF857197);
    final ctaBg = isDark ? const Color(0xFFD2AEF6) : const Color(0xFF895EC7);
    final ctaFg = isDark ? const Color(0xFF382345) : Colors.white;
    final hairlineColor =
        isDark ? const Color(0xFF695672) : const Color(0xFFE4D7ED);

    if (isNextHero) {
      return MelbelCard(
        elevated: false,
        flatSpecShadow: false,
        color: heroCardBg,
        borderRadius: 18,
        padding: const EdgeInsets.fromLTRB(14, 14, 12, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Icon(
                  Icons.play_circle_outline_rounded,
                  size: 28,
                  color: heroTimeColor,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '$date${clock(start)} – ${clock(end)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: text.labelLarge?.copyWith(
                          fontSize: 15.5,
                          height: 1.25,
                          color: heroTimeColor,
                          fontWeight: FontWeight.w700,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        session.stepTitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: text.titleMedium?.copyWith(
                          fontSize: 18,
                          height: 1.28,
                          color: primaryTextColor,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      if (session.taskTitle != session.stepTitle &&
                          session.taskTitle != 'Phiên tập trung') ...[
                        const SizedBox(height: 2),
                        Text(
                          session.taskTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: text.bodySmall?.copyWith(
                            fontSize: 14.5,
                            height: 1.35,
                            color: secondaryTextColor,
                            fontWeight: FontWeight.w400,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (canDelete)
                  PopupMenuButton<String>(
                    tooltip: 'Tùy chọn',
                    constraints: const BoxConstraints(
                      minWidth: 44,
                      minHeight: 44,
                    ),
                    padding: EdgeInsets.zero,
                    icon: Icon(
                      Icons.more_horiz_rounded,
                      color: secondaryTextColor,
                    ),
                    onSelected: (value) {
                      if (value == 'reschedule') {
                        unawaited(_manageSessionSchedule(session));
                      } else if (value == 'delete') {
                        _confirmDeleteSessionTask(session);
                      }
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem<String>(
                        value: 'reschedule',
                        child: Row(
                          children: [
                            Icon(
                              Icons.edit_calendar_outlined,
                              size: 18,
                            ),
                            SizedBox(width: 8),
                            Text('Đổi giờ / Đổi lịch'),
                          ],
                        ),
                      ),
                      PopupMenuItem<String>(
                        value: 'delete',
                        child: Row(
                          children: [
                            Icon(
                              Icons.delete_outline_rounded,
                              size: 18,
                            ),
                            SizedBox(width: 8),
                            Text('Xóa công việc'),
                          ],
                        ),
                      ),
                    ],
                  ),
              ],
            ),
            const SizedBox(height: 12),
            PrimaryCta(
              label: durationMinutes > 0
                  ? 'Bắt đầu · ${durationMinutes}p'
                  : 'Bắt đầu',
              icon: Icons.play_arrow_rounded,
              height: 46,
              minHitHeight: 48,
              borderRadius: 14,
              flatSpecStyle: true,
              backgroundColor: ctaBg,
              foregroundColor: ctaFg,
              onPressed: () => _openFocus(session),
            ),
          ],
        ),
      );
    }

    final clockCircleBg =
        isDark ? const Color(0xFF665038) : const Color(0xFFFFF3D6);
    final clockIconColor =
        isDark ? const Color(0xFFF4D68E) : const Color(0xFF806216);
    final playChipBg =
        isDark ? const Color(0xFFD2AEF6) : const Color(0xFFEEE4FF);
    final playChipFg =
        isDark ? const Color(0xFF382345) : const Color(0xFF895EC7);

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Material(
          type: MaterialType.transparency,
          borderRadius: BorderRadius.circular(14),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: () => _openFocus(session),
            onLongPress:
                canDelete ? () => _confirmDeleteSessionTask(session) : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 12),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 44),
                child: Row(
                  children: [
                    Container(
                      width: 38,
                      height: 38,
                      decoration: BoxDecoration(
                        color: clockCircleBg,
                        shape: BoxShape.circle,
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        Icons.schedule_rounded,
                        size: 20,
                        color: clockIconColor,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            session.stepTitle,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: text.titleSmall?.copyWith(
                              fontSize: 16,
                              height: 1.3,
                              color: primaryTextColor,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Row(
                            children: [
                              Icon(
                                Icons.schedule_rounded,
                                size: 14,
                                color: secondaryTextColor,
                              ),
                              const SizedBox(width: 4),
                              Flexible(
                                child: Text(
                                  '$date${clock(start)} · ${durationMinutes}p',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: text.labelMedium?.copyWith(
                                    fontSize: 14.5,
                                    height: 1.25,
                                    color: secondaryTextColor,
                                    fontWeight: FontWeight.w500,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 4),
                    if (canDelete)
                      PopupMenuButton<String>(
                        tooltip: 'Tùy chọn phiên',
                        constraints: const BoxConstraints(
                          minWidth: 44,
                          minHeight: 44,
                        ),
                        padding: EdgeInsets.zero,
                        icon: Icon(
                          Icons.more_horiz_rounded,
                          size: 20,
                          color: secondaryTextColor,
                        ),
                        onSelected: (value) {
                          if (value == 'reschedule') {
                            unawaited(_manageSessionSchedule(session));
                          } else if (value == 'delete') {
                            _confirmDeleteSessionTask(session);
                          }
                        },
                        itemBuilder: (_) => const [
                          PopupMenuItem<String>(
                            value: 'reschedule',
                            child: Row(
                              children: [
                                Icon(
                                  Icons.edit_calendar_outlined,
                                  size: 18,
                                ),
                                SizedBox(width: 8),
                                Text('Đổi giờ / Đổi lịch'),
                              ],
                            ),
                          ),
                          PopupMenuItem<String>(
                            value: 'delete',
                            child: Row(
                              children: [
                                Icon(
                                  Icons.delete_outline_rounded,
                                  size: 18,
                                ),
                                SizedBox(width: 8),
                                Text('Xóa công việc'),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ExcludeSemantics(
                      child: SizedBox(
                        width: 44,
                        height: 44,
                        child: Center(
                          child: Container(
                            width: 40,
                            height: 34,
                            decoration: BoxDecoration(
                              color: playChipBg,
                              borderRadius: BorderRadius.circular(10),
                              border: highContrast
                                  ? Border.all(
                                      color: palette.controlOutline,
                                      width: 1.5,
                                    )
                                  : null,
                            ),
                            alignment: Alignment.center,
                            child: Icon(
                              Icons.play_arrow_rounded,
                              size: 20,
                              color: playChipFg,
                            ),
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
        Container(height: 1, color: hairlineColor),
      ],
    );
  }
}

class _FinchHomeGoalHeader extends StatelessWidget {
  const _FinchHomeGoalHeader({
    required this.label,
    required this.icon,
    required this.isDark,
    this.onAdd,
  });

  final String label;
  final IconData icon;
  final bool isDark;
  final VoidCallback? onAdd;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final palette = context.melbel;
    final highContrast = MediaQuery.highContrastOf(context);
    final ink = palette.onSurface;

    Widget quickBtn({
      required IconData iconData,
      required String tooltip,
      required VoidCallback onPressed,
    }) =>
        Tooltip(
          message: tooltip,
          child: Semantics(
            button: true,
            label: tooltip,
            excludeSemantics: true,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onPressed,
              child: SizedBox(
                width: 44,
                height: 44,
                child: Center(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      boxShadow: MelbelFinchColors.specShadow(
                        highContrast: highContrast,
                      ),
                    ),
                    child: Material(
                      color: palette.surface,
                      shape: CircleBorder(
                        side: highContrast
                            ? BorderSide(
                                color: palette.controlOutline,
                                width: 1.5,
                              )
                            : BorderSide.none,
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        customBorder: const CircleBorder(),
                        onTap: onPressed,
                        child: SizedBox(
                          width: 40,
                          height: 40,
                          child: Center(
                            child: Icon(iconData, size: 20, color: ink),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

    return Semantics(
      header: true,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 44),
        child: Row(
          children: [
            Icon(icon, size: 20, color: ink),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                label,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: textTheme.titleMedium?.copyWith(
                  fontSize: MelbelMetrics.sectionTitleSize,
                  height: 1.3,
                  color: ink,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            if (onAdd case final addCallback?) ...[
              const SizedBox(width: 4),
              quickBtn(
                iconData: Icons.add_rounded,
                tooltip: 'Thêm việc',
                onPressed: addCallback,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _AdaptationBanner extends StatelessWidget {
  const _AdaptationBanner({
    required this.eyebrow,
    required this.message,
    required this.icon,
    required this.isDark,
    required this.onTap,
  });

  final String eyebrow;
  final String message;
  final IconData icon;
  final bool isDark;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    return MelbelCard(
      tone: MelbelCardTone.amber,
      elevated: false,
      flatSpecShadow: false,
      color: isDark ? const Color(0xFF59463E) : const Color(0xFFFEF2D8),
      borderRadius: 14,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      onTap: onTap,
      child: Row(
        children: [
          const MelbelArtwork(
            asset: MelbelAssets.sharedAlarmClock,
            width: 42,
            height: 48,
            semanticLabel: 'Gợi ý điều chỉnh',
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  eyebrow,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: text.titleSmall?.copyWith(
                    fontSize: 16.5,
                    color: palette.onAmberSoft,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                if (message.trim().isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    message,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: text.bodySmall?.copyWith(
                      fontSize: 14,
                      height: 1.32,
                      color: palette.amberInk,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ],
            ),
          ),
          MelbelPackIcon('chevron', size: 17, color: palette.amberInk),
        ],
      ),
    );
  }
}

class _HomeLoopStepChip extends StatelessWidget {
  const _HomeLoopStepChip({
    required this.icon,
    required this.label,
    required this.badgeIndex,
    required this.isDark,
    required this.palette,
  });

  final IconData icon;
  final String label;
  final int badgeIndex;
  final bool isDark;
  final MelbelPalette palette;

  @override
  Widget build(BuildContext context) {
    final (bg, fg) = MelbelFinchColors.stickerPair(badgeIndex, isDark: isDark);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        MelbelStickerBadge(
          icon: icon,
          backgroundColor: bg,
          iconColor: fg,
          size: 44,
        ),
        const SizedBox(height: 6),
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.labelMedium?.copyWith(
                fontSize: 13.5,
                color: palette.onSurface,
                fontWeight: FontWeight.w700,
              ),
        ),
      ],
    );
  }
}

class _HomeQuickDockCard extends StatelessWidget {
  const _HomeQuickDockCard({
    required this.palette,
    required this.isDark,
    required this.onAskSchedule,
    required this.onOpenThoughts,
    this.compact = false,
  });

  final MelbelPalette palette;
  final bool isDark;
  final bool compact;
  final VoidCallback onAskSchedule;
  final VoidCallback onOpenThoughts;

  @override
  Widget build(BuildContext context) {
    final highContrast = MediaQuery.highContrastOf(context);
    final hairlineColor =
        isDark ? const Color(0xFF695672) : const Color(0xFFE4D7ED);
    final linkColor =
        isDark ? const Color(0xFFFAF5FF) : const Color(0xFF895EC7);

    Widget buildAction({
      required IconData icon,
      required String label,
      required VoidCallback onTap,
    }) {
      return Semantics(
        label: label,
        button: true,
        child: Tooltip(
          message: label,
          child: Material(
            type: MaterialType.transparency,
            borderRadius: BorderRadius.circular(12),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () {
                HapticFeedback.selectionClick();
                onTap();
              },
              child: Container(
                constraints: const BoxConstraints(minHeight: 48),
                padding: EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: compact ? 10 : 12,
                ),
                decoration: highContrast
                    ? BoxDecoration(
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: palette.controlOutline,
                          width: 1.5,
                        ),
                      )
                    : null,
                alignment: Alignment.center,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(icon, size: 20, color: linkColor),
                    const SizedBox(width: 7),
                    Flexible(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style:
                            Theme.of(context).textTheme.labelLarge?.copyWith(
                                  color: linkColor,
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
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 6),
        Container(height: 1, color: hairlineColor),
        const SizedBox(height: 2),
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: buildAction(
                icon: Icons.mic_none_rounded,
                label: 'Hỏi lịch',
                onTap: onAskSchedule,
              ),
            ),
            Container(width: 1, height: 24, color: hairlineColor),
            Expanded(
              child: buildAction(
                icon: Icons.inbox_outlined,
                label: 'Kho lưu trữ',
                onTap: onOpenThoughts,
              ),
            ),
          ],
        ),
      ],
    );
  }
}
