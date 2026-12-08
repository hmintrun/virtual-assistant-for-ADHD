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
import 'focus_screen.dart';
import 'candidate_review_screen.dart';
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
  String? _melbelWhisper;
  bool _showLaterToday = true;
  FocusProvider? _observedFocus;
  int _lastHandledSyncRevision = 0;
  bool _openingRecoveredCheckIn = false;
  String? _expiredNoticeRunId;
  bool _showingStreakCelebration = false;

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
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text(
          'Phiên check-in đã hết hạn. Lịch hiện tại vẫn được giữ nguyên.',
        ),
        duration: Duration(seconds: 5),
      ));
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
      if (mounted) _refreshSchedule();
    }));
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
      _hasCurrent(_adaptation.currentProposal),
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
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Chưa mở việc mới: $error')),
        );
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
        (draft.stage != 'collecting' || draft.clarificationIssues.isNotEmpty)) {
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
    final imminent =
        focusSession.scheduledStart.difference(DateTime.now()).inMinutes <= 15;
    await focus.startSession(focusSession, skipReminder: imminent);
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute<void>(builder: (_) => const FocusScreen()),
    );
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
    final highContrast = MediaQuery.highContrastOf(context);
    final streak = StreakProvider.maybeOf(context);
    _maybeShowStreakCelebration(streak);

    final hasDraft =
        context.select<TaskProvider, bool>((task) => task.hasUnconfirmedDraft);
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
        color: palette.background,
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
                                icon: Icons.bolt_rounded,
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
                  compact: hasDraft || resumeRun,
                  greeting: _greetingText,
                  compactDate: compactDate,
                  whisper: _melbelWhisper,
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
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.headlineSmall?.copyWith(
                            fontSize: MelbelMetrics.pageTitleSize,
                            height: 1.25,
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.35,
                            color: MelbelColors.kOnBrandLavender,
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
                      const SizedBox(width: 6),
                      IconButton(
                        tooltip: 'Trợ giúp & Hướng dẫn',
                        constraints: const BoxConstraints(
                          minWidth: 44,
                          minHeight: 48,
                        ),
                        padding: EdgeInsets.zero,
                        onPressed: () =>
                            Navigator.of(context).pushNamed('/help'),
                        icon: Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: palette.surface,
                            shape: BoxShape.circle,
                            border: highContrast
                                ? Border.all(
                                    color: palette.controlOutline,
                                    width: 1.5,
                                  )
                                : null,
                            boxShadow: MelbelFinchColors.specShadow(
                              highContrast: highContrast,
                            ),
                          ),
                          alignment: Alignment.center,
                          child: Icon(
                            Icons.help_outline_rounded,
                            size: 20,
                            color: palette.onSurface,
                          ),
                        ),
                      ),
                    ],
                  ),
                  onPetted: (whisper) =>
                      setState(() => _melbelWhisper = whisper),
                  onTapStreak: streak == null
                      ? null
                      : widget.onSwitchTab != null
                          ? () => widget.onSwitchTab!(3)
                          : () => showMelbelStreakSheet(context, streak),
                ),
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    horizontalPad,
                    8,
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
                          child: IntrinsicHeight(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Container(
                                  width: 4.5,
                                  color: palette.amber,
                                ),
                                Expanded(
                                  child: Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      14,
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
                                ),
                              ],
                            ),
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
                            onOpenCalendar: () {
                              if (widget.onSwitchTab != null) {
                                widget.onSwitchTab!(1);
                              } else {
                                unawaited(_onTabSelected(1));
                              }
                            },
                            onOpenThoughts: () =>
                                Navigator.of(context).pushNamed('/thoughts'),
                            onOpenJournal: () {
                              if (widget.onSwitchTab != null) {
                                widget.onSwitchTab!(3);
                              } else {
                                unawaited(_onTabSelected(3));
                              }
                            },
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
                    session.sessionId == focus.session?.sessionId))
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
                onThoughts: () => Navigator.of(context).pushNamed('/thoughts'),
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
              const SizedBox(height: 10),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: () {
                    HapticFeedback.selectionClick();
                    setState(() => _showLaterToday = !_showLaterToday);
                  },
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 44),
                    child: LayoutBuilder(
                      builder: (context, rowConstraints) {
                        final maxLabelWidth =
                            (rowConstraints.maxWidth - 96).clamp(80.0, 600.0);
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
                                style: theme.textTheme.labelMedium?.copyWith(
                                  fontSize: 15,
                                  height: 1.3,
                                  color: palette.onSurfaceVariant,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: 0.4,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 1.5,
                              ),
                              decoration: BoxDecoration(
                                color: palette.sageSoft,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                '${today.length}',
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: palette.accentInk,
                                  fontWeight: FontWeight.w800,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Container(
                                height: 1,
                                color: palette.hairline,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Icon(
                              _showLaterToday
                                  ? Icons.keyboard_arrow_up_rounded
                                  : Icons.keyboard_arrow_down_rounded,
                              size: 18,
                              color: palette.onSurfaceVariant,
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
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
                          const SizedBox(height: 8),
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

  Future<void> _confirmDeleteSessionTask(FocusSessionInfo session) async {
    final taskId = session.taskId;
    if (taskId == null || taskId.isEmpty) return;
    final title = session.taskTitle != 'Phiên tập trung'
        ? session.taskTitle
        : session.stepTitle;
    final deleted = await confirmAndDeleteTask(
      context,
      taskId: taskId,
      taskTitle: title,
      taskRevision: session.taskRevision,
      api: _api,
    );
    if (deleted && mounted) {
      await _refreshAll();
    }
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
    final durationMinutes = (session.workSeconds / 60).ceil();
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final (stickerBg, stickerFg) = MelbelFinchColors.stickerPair(
      badgeIndex,
      isDark: isDark,
    );
    final stickerIcon = switch (session.sessionId.hashCode.abs() % 4) {
      0 => Icons.auto_awesome_rounded,
      1 => Icons.menu_book_rounded,
      2 => Icons.bolt_rounded,
      _ => Icons.lightbulb_outline_rounded,
    };
    final canDelete = session.taskId != null && session.taskId!.isNotEmpty;

    if (isNextHero) {
      return MelbelCard(
        flatSpecShadow: true,
        color: palette.surface,
        borderRadius: MelbelMetrics.cardRadius,
        padding: EdgeInsets.zero,
        child: IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                width: 4.5,
                color: palette.sage,
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 11, 12, 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          MelbelStickerBadge(
                            icon: stickerIcon,
                            backgroundColor: stickerBg,
                            iconColor: stickerFg,
                            size: 44,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 9,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: palette.sageSoft,
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(
                                    '$date${clock(start)} – ${clock(end)}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: text.labelMedium?.copyWith(
                                      fontSize: 14.5,
                                      height: 1.25,
                                      color: palette.accentInk,
                                      fontWeight: FontWeight.w700,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 5),
                                Text(
                                  session.stepTitle,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: text.titleMedium?.copyWith(
                                    fontSize: 18.5,
                                    height: 1.28,
                                    color: palette.onSurface,
                                    fontWeight: FontWeight.w800,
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
                                      color: palette.onSurfaceVariant,
                                      fontWeight: FontWeight.w500,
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
                                color: palette.onSurfaceVariant,
                              ),
                              onSelected: (value) {
                                if (value == 'delete') {
                                  _confirmDeleteSessionTask(session);
                                }
                              },
                              itemBuilder: (_) => const [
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
                      const SizedBox(height: 9),
                      PrimaryCta(
                        label: durationMinutes > 0
                            ? 'Bắt đầu · ${durationMinutes}p'
                            : 'Bắt đầu',
                        icon: Icons.play_arrow_rounded,
                        height: 46,
                        minHitHeight: 48,
                        borderRadius: MelbelMetrics.buttonRadius,
                        flatSpecStyle: true,
                        backgroundColor: palette.sage,
                        foregroundColor: palette.onSage,
                        onPressed: () => _openFocus(session),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Padding(
      padding: EdgeInsets.only(bottom: isLastUpcoming ? 0 : 10),
      child: GestureDetector(
        onLongPress:
            canDelete ? () => _confirmDeleteSessionTask(session) : null,
        child: MelbelCard(
          flatSpecShadow: true,
          color: palette.surface,
          borderRadius: 18,
          padding: EdgeInsets.zero,
          onTap: () => _openFocus(session),
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(
                  width: 4,
                  color: stickerFg.withValues(alpha: 0.72),
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 44),
                      child: Row(
                        children: [
                          MelbelStickerBadge(
                            icon: stickerIcon,
                            backgroundColor: stickerBg,
                            iconColor: stickerFg,
                            size: 42,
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
                                    fontSize: 16.5,
                                    height: 1.3,
                                    color: palette.onSurface,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Row(
                                  children: [
                                    Icon(
                                      Icons.schedule_rounded,
                                      size: 15,
                                      color: palette.onSurfaceVariant,
                                    ),
                                    const SizedBox(width: 4),
                                    Flexible(
                                      child: Text(
                                        '$date${clock(start)} · ${durationMinutes}p',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: text.labelMedium?.copyWith(
                                          fontSize: 15,
                                          height: 1.25,
                                          color: palette.onSurfaceVariant,
                                          fontWeight: FontWeight.w600,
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
                          const SizedBox(width: 8),
                          ExcludeSemantics(
                            child: SizedBox(
                              width: 44,
                              height: 44,
                              child: Center(
                                child: Container(
                                  width: 40,
                                  height: 40,
                                  decoration: BoxDecoration(
                                    color: palette.sageSoft,
                                    borderRadius: BorderRadius.circular(14),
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
                                    size: 21,
                                    color: palette.accentInk,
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
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _FinchHomeGoalHeader extends StatelessWidget {
  const _FinchHomeGoalHeader({
    required this.label,
    required this.icon,
    required this.isDark,
    required this.onThoughts,
    this.onAdd,
  });

  final String label;
  final IconData icon;
  final bool isDark;
  final VoidCallback onThoughts;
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
        IconButton(
          tooltip: tooltip,
          constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
          padding: EdgeInsets.zero,
          onPressed: onPressed,
          icon: Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: palette.surface,
              shape: BoxShape.circle,
              border: highContrast
                  ? Border.all(color: palette.controlOutline, width: 1.5)
                  : null,
              boxShadow:
                  MelbelFinchColors.specShadow(highContrast: highContrast),
            ),
            alignment: Alignment.center,
            child: Icon(iconData, size: 20, color: ink),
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
            const SizedBox(width: 4),
            quickBtn(
              iconData: Icons.lightbulb_outline_rounded,
              tooltip: 'Hộp suy nghĩ',
              onPressed: onThoughts,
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
      lipColor: MelbelFinchColors.homeCardLip(isDark),
      borderRadius: MelbelMetrics.cardRadius,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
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
    required this.onOpenCalendar,
    required this.onOpenThoughts,
    required this.onOpenJournal,
    this.compact = false,
  });

  final MelbelPalette palette;
  final bool isDark;
  final bool compact;
  final VoidCallback onOpenCalendar;
  final VoidCallback onOpenThoughts;
  final VoidCallback onOpenJournal;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    Widget tile({
      required MelbelAssetSpec asset,
      required IconData compactIcon,
      required String label,
      required Color bg,
      required Color iconColor,
      required VoidCallback onTap,
    }) =>
        Expanded(
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: () {
              HapticFeedback.selectionClick();
              onTap();
            },
            child: Container(
              constraints: compact ? const BoxConstraints(minHeight: 42) : null,
              padding: EdgeInsets.symmetric(
                horizontal: 6,
                vertical: compact ? 8 : 10,
              ),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: palette.hairline),
              ),
              child: compact
                  ? Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(compactIcon, size: 17, color: iconColor),
                        const SizedBox(width: 5),
                        Flexible(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              label,
                              maxLines: 1,
                              softWrap: false,
                              style: textTheme.labelMedium?.copyWith(
                                fontSize: 13.5,
                                color: palette.onSurface,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ),
                      ],
                    )
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        MelbelArtwork(
                          asset: asset,
                          width: 44,
                          height: 36,
                          semanticLabel: label,
                        ),
                        const SizedBox(height: 5),
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            label,
                            maxLines: 1,
                            softWrap: false,
                            style: textTheme.labelMedium?.copyWith(
                              fontSize: 13.5,
                              color: palette.onSurface,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ),
            ),
          ),
        );

    return MelbelCard(
      flatSpecShadow: true,
      color: palette.surface,
      borderRadius: MelbelMetrics.cardRadius,
      padding: EdgeInsets.fromLTRB(10, compact ? 8 : 12, 10, compact ? 8 : 12),
      child: Row(
        children: [
          tile(
            asset: MelbelAssets.sharedCalendar,
            compactIcon: Icons.calendar_today_outlined,
            label: 'Lịch tuần',
            bg: palette.sageSoft.withValues(alpha: isDark ? 0.52 : 0.68),
            iconColor: palette.accentInk,
            onTap: onOpenCalendar,
          ),
          const SizedBox(width: 8),
          tile(
            asset: MelbelAssets.summaryTargetChecklist,
            compactIcon: Icons.lightbulb_outline_rounded,
            label: 'Suy nghĩ',
            bg: palette.amberSoft.withValues(alpha: isDark ? 0.72 : 0.85),
            iconColor: palette.amberInk,
            onTap: onOpenThoughts,
          ),
          const SizedBox(width: 8),
          tile(
            asset: MelbelAssets.diaryCatPodium,
            compactIcon: Icons.auto_stories_outlined,
            label: 'Sổ nhịp',
            bg: palette.heroSurface.withValues(alpha: isDark ? 0.55 : 0.65),
            iconColor: palette.accentInk,
            onTap: onOpenJournal,
          ),
        ],
      ),
    );
  }
}
