import 'dart:async';
import 'dart:ui' show PathMetric;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/api_client.dart';
import '../core/responsive_layout.dart';
import '../core/theme.dart';
import '../models/planning_models.dart';
import '../providers/streak_provider.dart';
import '../providers/task_provider.dart';
import '../widgets/calendar_fallback.dart';
import '../widgets/melbel_artwork.dart';
import '../widgets/melbel_ui.dart';
import 'candidate_review_screen.dart';
import 'drafts_screen.dart';
import 'uf2_screens.dart';

class TaskSummaryScreen extends StatefulWidget {
  const TaskSummaryScreen({super.key, this.returnToReview = false});

  final bool returnToReview;

  @override
  State<TaskSummaryScreen> createState() => _TaskSummaryScreenState();
}

class _TaskSummaryScreenState extends State<TaskSummaryScreen> {
  late final TextEditingController _scopeController;
  late final TextEditingController _clarificationController;
  late final FocusNode _scopeFocusNode;
  bool _isSubmitting = false;
  bool _editingTitle = false;
  String? _clarificationError;

  DateTime? _initialDeadline;

  @override
  void initState() {
    super.initState();
    _initialDeadline = context.read<TaskProvider>().deadline;
    _scopeController =
        TextEditingController(text: context.read<TaskProvider>().scope);
    _clarificationController = TextEditingController();
    _scopeFocusNode = FocusNode();
  }

  @override
  void dispose() {
    _scopeController.dispose();
    _clarificationController.dispose();
    _scopeFocusNode.dispose();
    super.dispose();
  }

  void _syncScopeFromBackend(String scope) {
    if (_scopeFocusNode.hasFocus || _scopeController.text == scope) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _scopeFocusNode.hasFocus) return;
      final latestScope = context.read<TaskProvider>().scope;
      if (_scopeController.text == latestScope) return;
      _scopeController.value = TextEditingValue(
        text: latestScope,
        selection: TextSelection.collapsed(offset: latestScope.length),
      );
    });
  }

  Future<void> _pickAvailability(TaskProvider task) async {
    final picked = await showMelbelAvailabilityRangeSheet(
      context: context,
      deadline: task.deadline,
      hasExistingSlots: task.editableAvailabilitySlots.isNotEmpty,
    );
    if (picked == null || !mounted) return;
    task.addAvailabilitySlot(
      AvailabilitySlot(start: picked.start, end: picked.end),
    );
  }

  void _showPendingPlanSnackBarIfNeeded(TaskProvider task) {
    if (task.canPlan) return;
    final remainingBlockers = task.draft?.clarificationIssues
            .where((issue) => issue['blocking'] == true)
            .toList() ??
        const <JsonMap>[];
    final onlyReviewRemaining = remainingBlockers.isNotEmpty &&
        remainingBlockers.every(isReviewRequiredIssue);
    final missingLabels = <String>[
      if (task.deadline == null) 'hạn chót',
      if (!task.hasAvailability) 'giờ rảnh',
      if (task.scope.trim().isEmpty &&
          remainingBlockers.any((issue) =>
              issue['field_path'] == 'scope' ||
              issue['field_path'] == 'summary.scope' ||
              issue['code'] == 'MISSING_SCOPE'))
        'phạm vi',
    ];
    final String message;
    if (onlyReviewRemaining) {
      message = 'Cần xác nhận thông tin trước khi tạo phương án.';
    } else if (missingLabels.isNotEmpty) {
      message =
          'Chưa đủ thông tin bắt buộc: còn thiếu ${missingLabels.join(', ')}.';
    } else {
      message = 'Chưa đủ thông tin bắt buộc.';
    }
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _skipWithDefaults(TaskProvider task) async {
    if (_isSubmitting || task.isApiBusy) return;
    final blockers = task.draft?.clarificationIssues
            .where((issue) => issue['blocking'] == true)
            .toList() ??
        const <JsonMap>[];
    final onlyReviewRemaining =
        blockers.isNotEmpty && blockers.every(isReviewRequiredIssue);
    if (onlyReviewRemaining) {
      final onlyAvailReview =
          blockers.every(isAvailabilityClarificationIssue) &&
              task.hasAvailability;
      await _confirmKeepCurrent(
        task,
        availabilityOnly: onlyAvailReview,
        keepAll: blockers.length > 1,
      );
      return;
    }

    setState(() {
      _clarificationError = null;
      _isSubmitting = true;
    });
    try {
      task.applyQuickDefaultsIfMissing(fillScopeFromTitle: true);
      if (task.scope.trim().isNotEmpty &&
          _scopeController.text.trim() != task.scope.trim()) {
        _scopeFocusNode.unfocus();
        _scopeController.text = task.scope;
      }
      if (task.draft != null) {
        await task.updateDraftOnBackend();
        if (!task.canPlan) {
          final remaining = task.draft?.clarificationIssues
                  .where((issue) => issue['blocking'] == true)
                  .toList() ??
              const <JsonMap>[];
          if (remaining.isNotEmpty && remaining.every(isReviewRequiredIssue)) {
            if (remaining.every(isAvailabilityClarificationIssue) &&
                task.hasAvailability) {
              await task.confirmKeepCurrentAvailabilityOnBackend();
            } else {
              await task.submitClarification('giữ nguyên tất cả');
            }
          }
        }
      } else {
        await task.prepareDraftAndAnalyze();
      }
      if (!mounted) return;
      _initialDeadline = task.deadline;
      _clarificationController.clear();
      if (task.canPlan) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(const SnackBar(
            content: Text('Đã điền mặc định · sẵn sàng tạo phương án.'),
          ));
      } else {
        _showPendingPlanSnackBarIfNeeded(task);
      }
      setState(() {});
    } on ApiException catch (error) {
      if (!mounted) return;
      _showDraftErrorSnackBar(task, error);
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  void _showDraftErrorSnackBar(
    TaskProvider task,
    ApiException error, {
    bool creatingCandidate = false,
  }) {
    if (error.isConfirmedDraftTransition) {
      unawaited(task.restoreBackendState());
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(
          content: Text('Bản nháp này đã được chốt thành công việc.'),
        ));
    } else if (isCalendarUnavailable(error)) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      showCalendarFallbackSnackBar(context,
          onUseManualAvailability: _generateWithManualAvailability);
    } else {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(
          content: Text(
            creatingCandidate
                ? 'Đã lưu bản nháp, nhưng chưa tạo được phương án lịch: $error'
                : 'Chưa cập nhật được bản nháp: $error',
          ),
        ));
    }
  }

  Future<void> _confirmKeepCurrent(
    TaskProvider task, {
    required bool availabilityOnly,
    bool keepAll = false,
  }) async {
    if (_isSubmitting || task.isApiBusy) return;
    setState(() {
      _clarificationError = null;
      _isSubmitting = true;
    });
    try {
      if (availabilityOnly) {
        await task.confirmKeepCurrentAvailabilityOnBackend();
      } else {
        await task.submitClarification(
          keepAll ? 'giữ nguyên tất cả' : 'giữ nguyên',
        );
      }
      if (!mounted) return;
      _initialDeadline = task.deadline;
      _clarificationController.clear();
      _showPendingPlanSnackBarIfNeeded(task);
      setState(() {});
    } on ApiException catch (error) {
      if (!mounted) return;
      _showDraftErrorSnackBar(task, error);
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  Future<void> _submitQuickClarification(
    TaskProvider task,
    String message,
  ) async {
    if (_isSubmitting || task.isApiBusy) return;
    setState(() {
      _clarificationError = null;
      _isSubmitting = true;
    });
    try {
      await task.submitClarification(message);
      if (!mounted) return;
      _initialDeadline = task.deadline;
      _clarificationController.clear();
      _showPendingPlanSnackBarIfNeeded(task);
      setState(() {});
    } on ApiException catch (error) {
      if (!mounted) return;
      _showDraftErrorSnackBar(task, error);
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  Future<void> _continue({bool createCandidate = true}) async {
    if (_isSubmitting) return;
    final task = context.read<TaskProvider>();
    if (task.isApiBusy) return;
    final draft = task.draft;
    final answer = _clarificationController.text.trim();
    final optionalRequirement = task.canPlan ? answer : '';

    final blockers = draft?.clarificationIssues
            .where((issue) => issue['blocking'] == true)
            .toList() ??
        const <JsonMap>[];
    final onlyAvailabilityIsBlocked =
        blockers.isNotEmpty && blockers.every(isAvailabilityClarificationIssue);
    final onlyScopeIsMissing = blockers.isNotEmpty &&
        blockers.every((issue) =>
            issue['field_path'] == 'scope' ||
            issue['field_path'] == 'summary.scope' ||
            issue['code'] == 'MISSING_SCOPE') &&
        (draft?.scope.trim().isEmpty ?? false);
    final needsDeadline = blockers.any((issue) {
          final code = (issue['code'] as String? ?? '').toUpperCase();
          final path = (issue['field_path'] as String? ?? '').toLowerCase();
          return path.contains('time_constraint') ||
              code.contains('TIME') ||
              code.contains('DEADLINE');
        }) ||
        task.deadline == null;
    final needsAvailability =
        blockers.any(isAvailabilityClarificationIssue) || !task.hasAvailability;
    final useAnswerAsScope = onlyScopeIsMissing && answer.isNotEmpty;
    final scope = useAnswerAsScope ? answer : _scopeController.text.trim();
    final hasFormChanges = draft != null &&
        (task.title.trim() != draft.title.trim() ||
            scope != draft.scope ||
            task.availability != null ||
            task.availabilityCleared ||
            task.deadline != _initialDeadline);
    if (draft != null &&
        !task.canPlan &&
        blockers.isNotEmpty &&
        answer.isEmpty &&
        !hasFormChanges) {
      setState(() {
        _clarificationError = 'Nhập ngắn gọn hoặc chọn 1 gợi ý ở trên nhé.';
      });
      return;
    }
    task.setScope(scope);
    setState(() {
      _clarificationError = null;
      _isSubmitting = true;
    });
    var creatingCandidate = false;
    try {
      final keepCurrentAvailability = draft != null &&
          !task.canPlan &&
          onlyAvailabilityIsBlocked &&
          task.hasAvailability &&
          answer.isNotEmpty &&
          !hasFormChanges &&
          isKeepCurrentAvailabilityAnswer(answer);
      if (keepCurrentAvailability) {
        await task.confirmKeepCurrentAvailabilityOnBackend(
          fallbackMessage: answer,
        );
        _initialDeadline = task.deadline;
        if (mounted) _clarificationController.clear();
      } else {
        final useAnswerAsAvailability = onlyAvailabilityIsBlocked &&
            answer.isNotEmpty &&
            task.applyExplicitAvailabilityAnswer(answer);
        final appliedLocally = !onlyAvailabilityIsBlocked &&
            !useAnswerAsScope &&
            answer.isNotEmpty &&
            task.applyClarificationAnswerLocally(
              answer,
              needDeadline: needsDeadline,
              needAvailability: needsAvailability,
            );
        if (draft != null &&
            (useAnswerAsAvailability ||
                useAnswerAsScope ||
                appliedLocally ||
                optionalRequirement.isNotEmpty ||
                hasFormChanges)) {
          await task.updateDraftOnBackend(
              extraRequirement: optionalRequirement);
          if (mounted &&
              (optionalRequirement.isNotEmpty ||
                  useAnswerAsAvailability ||
                  task.canPlan)) {
            _clarificationController.clear();
          }
          _initialDeadline = task.deadline;
          if (!task.canPlan && answer.isNotEmpty && !useAnswerAsScope) {
            await task.submitClarification(answer);
            _initialDeadline = task.deadline;
            if (mounted) _clarificationController.clear();
          }
          if (mounted && useAnswerAsScope && task.scope.trim() == answer) {
            _scopeFocusNode.unfocus();
            _scopeController.text = task.scope;
            _clarificationController.clear();
          }
        } else if (draft != null && !task.canPlan && answer.isNotEmpty) {
          await task.submitClarification(answer);
          _initialDeadline = task.deadline;
          if (mounted) _clarificationController.clear();
        } else if (draft == null || !task.canPlan) {
          await task.prepareDraftAndAnalyze();
          _initialDeadline = task.deadline;
        }
      }
      if (!mounted) return;
      if (!task.canPlan) {
        _showPendingPlanSnackBarIfNeeded(task);
        setState(() {});
        return;
      }
      if (!createCandidate) return;
      await task.confirmDraftSummaryOnBackend();
      creatingCandidate = true;
      await task.generateCandidateOnBackend();
      if (!mounted) return;
      CandidateReviewScreen.prefetchVoice(context);
      if (widget.returnToReview) {
        Navigator.pop(context, true);
        return;
      }
      await Navigator.push(
          context,
          MaterialPageRoute<void>(
            builder: (_) => const CandidateReviewScreen(),
          ));
    } on ApiException catch (error) {
      if (!mounted) return;
      _showDraftErrorSnackBar(
        task,
        error,
        creatingCandidate: creatingCandidate,
      );
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  /// User đã thấy lỗi đọc Google Calendar và chọn xếp theo giờ rảnh nhập tay.
  Future<void> _generateWithManualAvailability() async {
    final task = context.read<TaskProvider>();
    if (_isSubmitting || task.isApiBusy) return;
    setState(() => _isSubmitting = true);
    try {
      await task.generateCandidateOnBackend(useManualAvailability: true);
      if (!mounted) return;
      CandidateReviewScreen.prefetchVoice(context);
      await Navigator.push(
          context,
          MaterialPageRoute<void>(
            builder: (_) => const CandidateReviewScreen(),
          ));
    } catch (error) {
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Chưa tạo được phương án: $error')));
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  Future<void> _pickSummaryDeadline(TaskProvider task) async {
    final now = DateTime.now();
    final current = task.deadline;
    final initial = current != null && current.isAfter(now)
        ? current.toLocal()
        : now.add(const Duration(days: 1));
    final day = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateUtils.dateOnly(now),
      lastDate: DateTime(9999, 12, 31),
      helpText: 'Chọn hạn chót',
    );
    if (day == null || !mounted) return;
    final time = await showMelbelTimePicker(
      context: context,
      helpText: 'Giờ hạn chót',
      initialTime: TimeOfDay.fromDateTime(initial),
      initialEntryMode: TimePickerEntryMode.input,
    );
    if (time == null || !mounted) return;
    final deadline =
        DateTime(day.year, day.month, day.day, time.hour, time.minute);
    if (!deadline.isAfter(DateTime.now())) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Chọn hạn chót trong tương lai.')),
      );
      return;
    }
    task.setDeadline(deadline);
  }

  Future<void> _saveDraft() async {
    final task = context.read<TaskProvider>();
    if (_isSubmitting || task.isApiBusy) return;
    setState(() => _isSubmitting = true);
    task.setScope(_scopeController.text.trim());
    task.saveDraft();
    try {
      try {
        await task.saveDraftToBackend();
      } catch (_) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Chưa lưu được bản nháp. Thử lại nhé.'),
        ));
      }
      if (!mounted) return;
      await Navigator.push(context,
          MaterialPageRoute<void>(builder: (_) => const DraftSavedScreen()));
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final task = context.watch<TaskProvider>();
    _syncScopeFromBackend(task.scope);
    final title = task.title.trim();
    final original = task.inputText.trim();
    final firstSentence = original.split(RegExp(r'[.!?](?:\s|$)')).first.trim();
    final displayTitle = title.isNotEmpty &&
            original.startsWith(title) &&
            firstSentence.isNotEmpty &&
            firstSentence.length < title.length
        ? firstSentence
        : title;
    final issues = task.draft?.clarificationIssues ?? const <JsonMap>[];
    final draft = task.draft;
    final scopeText = _scopeController.text.trim();
    final hasBlockingConflict = task.hasConflict ||
        issues.any((issue) =>
            issue['blocking'] == true &&
            const {
              'AI_CONFLICT',
              'INVALID_TIME_ORDER',
              'END_TIME_PASSED',
              'AVAILABILITY_OUTSIDE_TIME_CONSTRAINT',
              'CONFLICTS_WITH_BUSY_EVENT',
            }.contains(issue['code']));
    final hasLocalFormChanges = draft != null &&
        (task.title.trim() != draft.title.trim() ||
            scopeText != draft.scope ||
            task.availability != null ||
            task.availabilityCleared ||
            task.deadline != _initialDeadline);
    final hasScopeEdited = draft != null && scopeText != draft.scope;
    final hasAvailEdited =
        draft != null && (task.availability != null || task.availabilityCleared);
    final hasDeadlineEdited =
        draft != null && task.deadline != _initialDeadline;

    final missingRequiredQuestions = _requiredQuestions(
      issues.where((issue) => !isReviewRequiredIssue(issue)).toList(),
      hasScope: scopeText.isNotEmpty && hasScopeEdited,
      hasAvailability: task.hasAvailability && hasAvailEdited,
      hasDeadline: task.deadline != null && hasDeadlineEdited,
    );
    final reviewQuestions = _requiredQuestions(
      issues.where(isReviewRequiredIssue).toList(),
    );
    final hasQuestions =
        missingRequiredQuestions.isNotEmpty || reviewQuestions.isNotEmpty;
    final locallyReadyToPlan = !task.canPlan &&
        hasLocalFormChanges &&
        title.trim().isNotEmpty &&
        scopeText.isNotEmpty &&
        task.hasAvailability &&
        task.deadline != null &&
        !hasQuestions &&
        !hasBlockingConflict;

    final usedFallback = task.draft?.clarificationIssues.any((issue) =>
            issue['code'] == 'AI_FALLBACK_NOTICE' &&
            issue['blocking'] != true) ??
        false;
    final blockers =
        issues.where((issue) => issue['blocking'] == true).toList();
    final hasAvailReview = blockers.any(
      (issue) => issue['code'] == 'AI_AVAILABILITY_REVIEW_REQUIRED',
    );
    final hasAvailIncomplete = blockers.any(
      (issue) => issue['code'] == 'AI_AVAILABILITY_INCOMPLETE',
    );
    final hasTimeReview = blockers.any(
      (issue) => issue['code'] == 'AI_TIME_REVIEW_REQUIRED',
    );
    final hasFieldReview = blockers.any(
      (issue) => issue['code'] == 'AI_FIELD_REVIEW_REQUIRED',
    );
    final hasFallbackReview = blockers.any(
      (issue) => issue['code'] == 'AI_FALLBACK_REVIEW_REQUIRED',
    );
    final hasNonFallbackReview =
        hasAvailReview || hasTimeReview || hasFieldReview;
    final hasAnyReview = hasNonFallbackReview || hasFallbackReview;
    final reviewFieldRoots = blockers
        .where(isReviewRequiredIssue)
        .map((issue) {
          final path = (issue['field_path'] as String? ?? '').trim();
          final field = path.startsWith('summary.') ? path.substring(8) : path;
          final root = field.split('.').first;
          return root == 'availability_ref' ? 'availability' : root;
        })
        .where((root) => root.isNotEmpty)
        .toSet();
    final canKeepCurrentAvailability =
        (hasAvailReview || hasAvailIncomplete) && task.hasAvailability;
    final anyAvailabilityNeedsInput = blockers.any(
      (issue) =>
          isAvailabilityClarificationIssue(issue) &&
          issue['code'] != 'AI_AVAILABILITY_REVIEW_REQUIRED',
    );
    const defaultAvailabilityQuickOptions = [
      'Tối nay 20:00–22:00',
      'Sáng mai 09:00–11:00',
      'Tối mai 19:30–21:30',
    ];
    final now = DateTime.now();
    final deadline = task.deadline;
    final filteredDefaultQuickOptions = anyAvailabilityNeedsInput
        ? (deadline == null
            ? defaultAvailabilityQuickOptions
            : defaultAvailabilityQuickOptions.where((option) {
                final slot =
                    TaskProvider.tryParseSingleExplicitAvailabilitySlot(
                  option,
                  now: now,
                );
                return slot != null &&
                    slot.end.isAfter(now) &&
                    !slot.end.isAfter(deadline);
              }).toList(growable: false))
        : const <String>[];
    final quickOptions = <String>[
      for (final issue in blockers)
        for (final key in const ['options', 'quick_options'])
          if (issue[key] is List)
            for (final item in issue[key] as List)
              if (item is String && item.trim().isNotEmpty) item.trim(),
      ...filteredDefaultQuickOptions,
    ].toSet().toList(growable: false);

    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final equippedMonth = StreakProvider.maybeOf(context)?.equippedOutfitMonth;
    final editableSlots = task.editableAvailabilitySlots;
    final canUseQuickDefaults =
        !task.canPlan && (task.deadline == null || !task.hasAvailability);

    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: true,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: const MelbelAppBar(
          title: 'Tóm tắt công việc',
          showBack: true,
          showAccountAction: false,
          showTitleRays: false,
        ),
        body: SafeArea(
          top: false,
          child: ListView(
            padding: MelbelLayout.pageInsets(context,
                top: MelbelMetrics.pageTop, bottom: 18),
            children: [
              // Step 2/3 Hero card with folded sticky-note corner + Melbel checklist art
              _SummaryFoldedCard(
                foldColor: palette.amberSoft,
                foldEdgeColor: palette.amber.withValues(alpha: 0.45),
                padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const MelbelStatusPill(
                                label: 'Bước 2/3',
                                tone: MelbelCardTone.sage,
                              ),
                              const SizedBox(height: 5),
                              FittedBox(
                                fit: BoxFit.scaleDown,
                                alignment: Alignment.centerLeft,
                                child: Text(
                                  'Kiểm tra thông tin',
                                  maxLines: 1,
                                  softWrap: false,
                                  style: textTheme.titleLarge?.copyWith(
                                    fontSize: 18.5,
                                    fontWeight: FontWeight.w800,
                                    color: palette.onSurface,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 6),
                              const MelbelStepProgressBar(
                                totalSteps: 3,
                                currentStep: 2,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        if (equippedMonth == null)
                          const MelbelArtwork(
                            asset: MelbelAssets.summaryCatChecklist,
                            width: 92,
                            height: 62,
                            semanticLabel: 'Melbel kiểm tra danh sách',
                          )
                        else
                          MelbelMascot(
                            width: 68,
                            height: 58,
                            showBackdrop: false,
                            outfitMonth: equippedMonth,
                          ),
                      ],
                    ),
                    if (task.canPlan) ...[
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Icon(
                            Icons.check_circle_outline_rounded,
                            size: 18,
                            color: palette.accentInk,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Đủ thông tin để chia việc',
                              style: textTheme.titleSmall?.copyWith(
                                color: palette.onSurface,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              if (usedFallback) ...[
                const SizedBox(height: 10),
                MelbelCard(
                  tone: MelbelCardTone.amber,
                  flatSpecShadow: true,
                  borderRadius: 18,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  child: Row(
                    children: [
                      MelbelPackIcon(
                        'info',
                        size: 20,
                        color: palette.onAmberSoft,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Chỉnh tay',
                          style: textTheme.bodySmall?.copyWith(
                            color: palette.onAmberSoft,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Opacity(
                        opacity: isDark ? 0.45 : 0.35,
                        child: const MelbelPackIcon('paw_done', size: 20),
                      ),
                    ],
                  ),
                ),
              ],
              if (!task.canPlan &&
                  (scopeText.isEmpty ||
                      !task.hasAvailability ||
                      task.deadline == null)) ...[
                const SizedBox(height: 10),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      'Còn thiếu:',
                      style: textTheme.labelLarge?.copyWith(
                        color: palette.amberInk,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    if (scopeText.isEmpty)
                      ActionChip(
                        avatar: Icon(
                          Icons.checklist_outlined,
                          size: 16,
                          color: palette.amberInk,
                        ),
                        label: const Text('Phạm vi'),
                        backgroundColor: palette.amberSoft,
                        side: BorderSide(
                          color: palette.amber.withValues(alpha: 0.45),
                        ),
                        labelStyle: textTheme.labelMedium?.copyWith(
                          color: palette.onAmberSoft,
                          fontWeight: FontWeight.w700,
                        ),
                        onPressed: _isSubmitting || task.isApiBusy
                            ? null
                            : () => _scopeFocusNode.requestFocus(),
                      ),
                    if (!task.hasAvailability)
                      ActionChip(
                        avatar: Icon(
                          Icons.schedule_rounded,
                          size: 16,
                          color: palette.amberInk,
                        ),
                        label: const Text('Giờ rảnh'),
                        backgroundColor: palette.amberSoft,
                        side: BorderSide(
                          color: palette.amber.withValues(alpha: 0.45),
                        ),
                        labelStyle: textTheme.labelMedium?.copyWith(
                          color: palette.onAmberSoft,
                          fontWeight: FontWeight.w700,
                        ),
                        onPressed: _isSubmitting || task.isApiBusy
                            ? null
                            : () => _pickAvailability(task),
                      ),
                    if (task.deadline == null)
                      ActionChip(
                        avatar: Icon(
                          Icons.event_outlined,
                          size: 16,
                          color: palette.amberInk,
                        ),
                        label: const Text('Hạn chót'),
                        backgroundColor: palette.amberSoft,
                        side: BorderSide(
                          color: palette.amber.withValues(alpha: 0.45),
                        ),
                        labelStyle: textTheme.labelMedium?.copyWith(
                          color: palette.onAmberSoft,
                          fontWeight: FontWeight.w700,
                        ),
                        onPressed: _isSubmitting || task.isApiBusy
                            ? null
                            : () => _pickSummaryDeadline(task),
                      ),
                  ],
                ),
              ],
              const SizedBox(height: 7),

              // 1. Task Title Card with color swatches artwork & inline edit toggle
              _SummaryFoldedCard(
                foldColor: palette.sageSoft,
                foldEdgeColor: palette.sage.withValues(alpha: 0.35),
                padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: _isSubmitting || task.isApiBusy
                          ? null
                          : () =>
                              setState(() => _editingTitle = !_editingTitle),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      MelbelPackIcon(
                                        'document',
                                        size: 18,
                                        color: palette.accentInk,
                                      ),
                                      const SizedBox(width: 6),
                                      Flexible(
                                        child: Text(
                                          'Tên công việc',
                                          style: textTheme.labelMedium
                                              ?.copyWith(
                                            color: palette.onSurfaceVariant,
                                            fontWeight: FontWeight.w800,
                                            letterSpacing: 0.4,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    displayTitle.isEmpty
                                        ? 'Chưa có tên'
                                        : displayTitle,
                                    style: textTheme.titleMedium?.copyWith(
                                      color: palette.onSurface,
                                      fontWeight: FontWeight.w800,
                                      height: 1.3,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            const MelbelArtwork(
                              asset: MelbelAssets.summaryColorSwatches,
                              width: 50,
                              height: 54,
                              semanticLabel: 'Bảng màu công việc',
                            ),
                            const SizedBox(width: 4),
                            IconButton(
                              tooltip: 'Sửa tên công việc',
                              constraints: const BoxConstraints(
                                minWidth: 44,
                                minHeight: 44,
                              ),
                              padding: EdgeInsets.zero,
                              onPressed: _isSubmitting || task.isApiBusy
                                  ? null
                                  : () => setState(
                                      () => _editingTitle = !_editingTitle),
                              icon: Container(
                                width: 38,
                                height: 38,
                                decoration: BoxDecoration(
                                  color: palette.mutedSurface,
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: palette.sage.withValues(
                                      alpha: highContrast ? 0.85 : 0.35,
                                    ),
                                  ),
                                ),
                                alignment: Alignment.center,
                                child: MelbelPackIcon(
                                  _editingTitle ? 'check' : 'edit',
                                  size: 18,
                                  color: palette.accentInk,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (_editingTitle) ...[
                      const SizedBox(height: 10),
                      Text(
                        'Sửa tên công việc',
                        style: textTheme.labelMedium?.copyWith(
                          color: palette.onSurfaceVariant,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 6),
                      TextFormField(
                        key: ValueKey(
                          'summary_title_rev_${task.draft?.summaryRevision ?? 0}',
                        ),
                        initialValue: title,
                        decoration: const InputDecoration(
                          hintText: 'Nhập tên công việc',
                        ),
                        onChanged: task.setSummaryTitle,
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 7),

              // 2. Scope / Desired Outcome Card with target checklist + dashed input box
              MelbelCard(
                color: palette.surface,
                flatSpecShadow: true,
                borderRadius: MelbelMetrics.cardRadius,
                padding: const EdgeInsets.all(10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        const MelbelArtwork(
                          asset: MelbelAssets.summaryTargetChecklist,
                          width: 52,
                          height: 46,
                          semanticLabel: 'Phạm vi công việc',
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Phạm vi',
                                style: textTheme.titleMedium?.copyWith(
                                  fontWeight: FontWeight.w800,
                                  color: palette.onSurface,
                                ),
                              ),
                              if (_scopeController.text.trim().isEmpty) ...[
                                const SizedBox(height: 4),
                                const MelbelStatusPill(
                                  label: 'Cần bổ sung',
                                  tone: MelbelCardTone.amber,
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    _SummaryDashedBox(
                      borderColor: palette.sage.withValues(
                        alpha: highContrast
                            ? 0.9
                            : isDark
                                ? 0.55
                                : 0.42,
                      ),
                      fillColor: isDark
                          ? MelbelFinchColors.wall(true).withValues(alpha: 0.72)
                          : palette.mutedSurface.withValues(alpha: 0.65),
                      onTap: () => _scopeFocusNode.requestFocus(),
                      child: TextField(
                        controller: _scopeController,
                        focusNode: _scopeFocusNode,
                        minLines: 1,
                        maxLines: null,
                        keyboardType: TextInputType.multiline,
                        style: textTheme.bodyMedium?.copyWith(
                          color: palette.onSurface,
                        ),
                        decoration: InputDecoration(
                          hintText: 'VD: 5 trang Word',
                          hintStyle: textTheme.bodySmall?.copyWith(
                            color: palette.onSurfaceVariant,
                          ),
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          filled: false,
                          isDense: true,
                          contentPadding: EdgeInsets.zero,
                        ),
                        onChanged: (value) {
                          task.setScope(value);
                          setState(() {});
                        },
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 7),

              // 3. Availability Card with calendar artwork & pill CTA
              MelbelCard(
                color: palette.surface,
                flatSpecShadow: true,
                borderRadius: MelbelMetrics.cardRadius,
                padding: const EdgeInsets.all(10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    InkWell(
                      borderRadius: BorderRadius.circular(14),
                      onTap: _isSubmitting || task.isApiBusy
                          ? null
                          : () => _pickAvailability(task),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          const MelbelArtwork(
                            asset: MelbelAssets.sharedCalendar,
                            width: 52,
                            height: 44,
                            semanticLabel: 'Lịch giờ rảnh',
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 4,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    Text(
                                      'Giờ rảnh',
                                      style: textTheme.titleMedium?.copyWith(
                                        fontWeight: FontWeight.w800,
                                        color: palette.onSurface,
                                      ),
                                    ),
                                    if (editableSlots.isNotEmpty)
                                      MelbelStatusPill(
                                        label:
                                            '${editableSlots.length} khung giờ',
                                        tone: MelbelCardTone.sage,
                                      ),
                                  ],
                                ),
                                if (editableSlots.isEmpty) ...[
                                  const SizedBox(height: 2),
                                  Text(
                                    task.availabilitySummary,
                                    style: textTheme.bodySmall?.copyWith(
                                      color: palette.onSurfaceVariant,
                                    ),
                                  ),
                                  Text(
                                    task.hasAvailability
                                        ? 'Đổi khung giờ'
                                        : 'Chọn khung giờ',
                                    style: textTheme.labelLarge?.copyWith(
                                      color: task.hasAvailability
                                          ? palette.accentInk
                                          : palette.amberInk,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (editableSlots.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          for (var i = 0; i < editableSlots.length; i++)
                            InputChip(
                              label: Text(editableSlots[i].label),
                              onDeleted: _isSubmitting || task.isApiBusy
                                  ? null
                                  : () {
                                      final removed = editableSlots[i];
                                      task.removeAvailabilitySlotAt(i);
                                      ScaffoldMessenger.of(context)
                                        ..hideCurrentSnackBar()
                                        ..showSnackBar(SnackBar(
                                          content: Text(
                                            'Đã xóa khung ${removed.label}',
                                          ),
                                          duration: const Duration(seconds: 5),
                                          action: SnackBarAction(
                                            label: 'Hoàn tác',
                                            onPressed: () => task
                                                .addAvailabilitySlot(removed),
                                          ),
                                        ));
                                    },
                            ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 8),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        backgroundColor: palette.sageSoft.withValues(
                          alpha: isDark ? 0.55 : 0.72,
                        ),
                        foregroundColor: palette.accentInk,
                        minimumSize: const Size(double.infinity, 44),
                        shape: const StadiumBorder(),
                        side: BorderSide(
                          color: palette.sage.withValues(
                            alpha: highContrast ? 0.9 : 0.38,
                          ),
                          width: 1.4,
                        ),
                      ),
                      onPressed: _isSubmitting || task.isApiBusy
                          ? null
                          : () => _pickAvailability(task),
                      icon: MelbelPackIcon(
                        'plus',
                        size: 16,
                        color: palette.accentInk,
                      ),
                      label: const Text('Thêm khung giờ'),
                    ),
                    if (task.hasAvailability || canUseQuickDefaults)
                      Wrap(
                        spacing: 4,
                        runSpacing: 0,
                        alignment: WrapAlignment.center,
                        children: [
                          if (task.hasAvailability)
                            TextButton.icon(
                              onPressed: _isSubmitting || task.isApiBusy
                                  ? null
                                  : () {
                                      final previous = task.clearAvailability();
                                      if (previous == null &&
                                          !task.availabilityCleared) return;
                                      ScaffoldMessenger.of(context)
                                        ..hideCurrentSnackBar()
                                        ..showSnackBar(SnackBar(
                                          content: const Text(
                                            'Đã xóa giờ rảnh khỏi bản nháp.',
                                          ),
                                          duration: const Duration(seconds: 5),
                                          action: SnackBarAction(
                                            label: 'Hoàn tác',
                                            onPressed: () => task
                                                .undoClearAvailability(previous),
                                          ),
                                        ));
                                    },
                              icon: const Icon(Icons.delete_outline, size: 18),
                              label: const Text('Xóa tất cả giờ rảnh'),
                            ),
                          if (canUseQuickDefaults)
                            TextButton.icon(
                              style: TextButton.styleFrom(
                                minimumSize: const Size(48, 40),
                              ),
                              icon: MelbelPackIcon(
                                'bolt',
                                size: 17,
                                color: palette.amberInk,
                              ),
                              label: Text(
                                'Mặc định',
                                style: textTheme.labelLarge?.copyWith(
                                  color: palette.amberInk,
                                ),
                              ),
                              onPressed: _isSubmitting || task.isApiBusy
                                  ? null
                                  : () => _skipWithDefaults(task),
                            ),
                        ],
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 7),

              // 4. Deadline Card with alarm clock artwork & picker button
              MelbelCard(
                color: palette.surface,
                flatSpecShadow: true,
                borderRadius: MelbelMetrics.cardRadius,
                padding: const EdgeInsets.all(10),
                onTap: _isSubmitting || task.isApiBusy
                    ? null
                    : () => _pickSummaryDeadline(task),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    const MelbelArtwork(
                      asset: MelbelAssets.sharedAlarmClock,
                      width: 44,
                      height: 52,
                      semanticLabel: 'Đồng hồ hạn chót',
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Hạn chót',
                            style: textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w800,
                              color: palette.onSurface,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            task.formatDeadline(task.deadline),
                            style: task.deadline == null
                                ? textTheme.bodySmall?.copyWith(
                                    color: palette.amberInk,
                                    fontWeight: FontWeight.w600,
                                  )
                                : textTheme.bodySmall?.copyWith(
                                    color: palette.onSurface,
                                    fontWeight: FontWeight.w600,
                                  ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(48, 44),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                        side: BorderSide(
                          color: palette.sage.withValues(
                            alpha: highContrast ? 0.9 : 0.45,
                          ),
                          width: 1.4,
                        ),
                      ),
                      onPressed: _isSubmitting || task.isApiBusy
                          ? null
                          : () => _pickSummaryDeadline(task),
                      icon: MelbelPackIcon(
                        'calendar',
                        size: 17,
                        color: palette.accentInk,
                      ),
                      label: const Text('Chọn ngày'),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              if (task.hasConflict ||
                  (task.draft?.clarificationIssues.any((issue) =>
                          issue['blocking'] == true &&
                          const {
                            'AI_CONFLICT',
                            'INVALID_TIME_ORDER',
                            'END_TIME_PASSED',
                            'AVAILABILITY_OUTSIDE_TIME_CONSTRAINT',
                            'CONFLICTS_WITH_BUSY_EVENT',
                          }.contains(issue['code'])) ??
                      false)) ...[
                SecondaryCta(
                  label: 'Điều chỉnh thời gian',
                  icon: Icons.schedule_rounded,
                  onPressed: _isSubmitting || task.isApiBusy
                      ? null
                      : () async {
                          final editAvailability = await Navigator.push<bool>(
                            context,
                            MaterialPageRoute<bool>(
                              builder: (_) => const TimeConflictScreen(),
                            ),
                          );
                          if (mounted && editAvailability == true) {
                            await _pickAvailability(task);
                          }
                        },
                ),
                const SizedBox(height: 12),
              ],
              if (task.draft != null && !task.canPlan && hasQuestions) ...[
                const SizedBox(height: 10),
                MelbelCard(
                  color: palette.surface,
                  flatSpecShadow: true,
                  borderRadius: MelbelMetrics.cardRadius,
                  borderColor:
                      palette.amber.withValues(alpha: isDark ? 0.55 : 0.42),
                  borderWidth: 1.2,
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
                            padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 4,
                                  ),
                                  decoration: BoxDecoration(
                                    color: palette.amberSoft,
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.help_outline_rounded,
                                        size: 16,
                                        color: palette.amberInk,
                                      ),
                                      const SizedBox(width: 6),
                                      Flexible(
                                        child: Text(
                                          missingRequiredQuestions.isEmpty
                                              ? 'Cần xác nhận'
                                              : 'Cần bổ sung',
                                          style: textTheme.titleSmall?.copyWith(
                                            fontSize: 15.5,
                                            color: palette.onAmberSoft,
                                            fontWeight: FontWeight.w800,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(height: 10),
                                for (final question in missingRequiredQuestions)
                                  Padding(
                                    padding: const EdgeInsets.only(bottom: 7),
                                    child: Row(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Padding(
                                          padding:
                                              const EdgeInsets.only(top: 9),
                                          child: Container(
                                            width: 6,
                                            height: 6,
                                            decoration: BoxDecoration(
                                              color: palette.amber,
                                              shape: BoxShape.circle,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 9),
                                        Expanded(
                                          child: Text(
                                            question,
                                            style: textTheme.bodyMedium
                                                ?.copyWith(
                                              color: palette.onSurface,
                                              height: 1.42,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                if (missingRequiredQuestions.isNotEmpty &&
                                    reviewQuestions.isNotEmpty)
                                  Padding(
                                    padding: const EdgeInsets.only(bottom: 6),
                                    child: Text(
                                      'Thông tin cần xác nhận',
                                      style: textTheme.titleSmall?.copyWith(
                                        color: palette.amberInk,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                for (final question in reviewQuestions)
                                  Padding(
                                    padding: const EdgeInsets.only(bottom: 7),
                                    child: Row(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Padding(
                                          padding:
                                              const EdgeInsets.only(top: 9),
                                          child: Container(
                                            width: 6,
                                            height: 6,
                                            decoration: BoxDecoration(
                                              color: palette.amber,
                                              shape: BoxShape.circle,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 9),
                                        Expanded(
                                          child: Text(
                                            question,
                                            style: textTheme.bodyMedium
                                                ?.copyWith(
                                              color: palette.onSurface,
                                              height: 1.42,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                if (canKeepCurrentAvailability ||
                                    hasAnyReview) ...[
                                  const SizedBox(height: 2),
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 8,
                                    children: [
                                      if (canKeepCurrentAvailability &&
                                          !hasTimeReview &&
                                          !hasFieldReview &&
                                          !hasFallbackReview)
                                        FilledButton.tonalIcon(
                                          style: FilledButton.styleFrom(
                                            backgroundColor: palette.sageSoft,
                                            foregroundColor: palette.onSageSoft,
                                            shape: const StadiumBorder(),
                                            minimumSize: const Size(48, 44),
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 14,
                                              vertical: 10,
                                            ),
                                          ),
                                          onPressed: _isSubmitting ||
                                                  task.isApiBusy
                                              ? null
                                              : () => _confirmKeepCurrent(
                                                    task,
                                                    availabilityOnly: true,
                                                  ),
                                          icon: const Icon(Icons.check_rounded,
                                              size: 18),
                                          label:
                                              const Text('Giữ giờ rảnh hiện tại'),
                                        )
                                      else if (hasAnyReview)
                                        FilledButton.tonalIcon(
                                          style: FilledButton.styleFrom(
                                            backgroundColor: palette.sageSoft,
                                            foregroundColor: palette.onSageSoft,
                                            shape: const StadiumBorder(),
                                            minimumSize: const Size(48, 44),
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 14,
                                              vertical: 10,
                                            ),
                                          ),
                                          onPressed:
                                              _isSubmitting || task.isApiBusy
                                                  ? null
                                                  : () => _confirmKeepCurrent(
                                                        task,
                                                        availabilityOnly: false,
                                                        keepAll:
                                                            reviewFieldRoots
                                                                    .length >
                                                                1,
                                                      ),
                                          icon: const Icon(Icons.check_rounded,
                                              size: 18),
                                          label: const Text('Giữ hiện tại'),
                                        ),
                                      if (hasNonFallbackReview)
                                        OutlinedButton.icon(
                                          style: OutlinedButton.styleFrom(
                                            minimumSize: const Size(48, 44),
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 14,
                                              vertical: 10,
                                            ),
                                          ),
                                          onPressed:
                                              _isSubmitting || task.isApiBusy
                                                  ? null
                                                  : () =>
                                                      _submitQuickClarification(
                                                        task,
                                                        'đồng ý dùng đề xuất',
                                                      ),
                                          icon: const Icon(
                                            Icons.auto_awesome_outlined,
                                            size: 18,
                                          ),
                                          label:
                                              const Text('Dùng đề xuất mới'),
                                        ),
                                    ],
                                  ),
                                  const SizedBox(height: 10),
                                ],
                                if (quickOptions.isNotEmpty ||
                                    missingRequiredQuestions.isNotEmpty ||
                                    hasAnyReview) ...[
                                  const SizedBox(height: 2),
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 6,
                                    children: [
                                      for (final option in quickOptions)
                                        ActionChip(
                                          backgroundColor: palette.sageSoft,
                                          side: BorderSide(
                                            color: palette.sage.withValues(
                                              alpha: isDark ? 0.55 : 0.30,
                                            ),
                                          ),
                                          labelStyle:
                                              textTheme.labelLarge?.copyWith(
                                            color: palette.onSageSoft,
                                            fontWeight: FontWeight.w700,
                                          ),
                                          label: Text(option),
                                          onPressed: _isSubmitting ||
                                                  task.isApiBusy
                                              ? null
                                              : () {
                                                  final current =
                                                      _clarificationController
                                                          .text
                                                          .trim();
                                                  final next = current.isEmpty
                                                      ? option
                                                      : current.contains(option)
                                                          ? current
                                                          : '$current, $option';
                                                  _clarificationController
                                                          .value =
                                                      TextEditingValue(
                                                    text: next,
                                                    selection:
                                                        TextSelection.collapsed(
                                                      offset: next.length,
                                                    ),
                                                  );
                                                  setState(() =>
                                                      _clarificationError =
                                                          null);
                                                },
                                        ),
                                      ActionChip(
                                        backgroundColor: palette.amberSoft,
                                        side: BorderSide(
                                          color: palette.amber.withValues(
                                            alpha: isDark ? 0.65 : 0.45,
                                          ),
                                        ),
                                        labelStyle:
                                            textTheme.labelLarge?.copyWith(
                                          color: palette.onAmberSoft,
                                          fontWeight: FontWeight.w800,
                                        ),
                                        avatar: Icon(
                                          Icons.bolt_rounded,
                                          size: 17,
                                          color: palette.amberInk,
                                        ),
                                        label: Text(
                                          missingRequiredQuestions.isEmpty
                                              ? 'Bỏ qua · Giữ hiện tại'
                                              : 'Bỏ qua · Dùng mặc định',
                                        ),
                                        onPressed: _isSubmitting ||
                                                task.isApiBusy
                                            ? null
                                            : () => _skipWithDefaults(task),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 10),
                                ],
                                TextField(
                                  controller: _clarificationController,
                                  minLines: 1,
                                  maxLines: 3,
                                  style: textTheme.bodyMedium?.copyWith(
                                    color: palette.onSurface,
                                  ),
                                  decoration: InputDecoration(
                                    filled: true,
                                    fillColor: isDark
                                        ? palette.background
                                        : palette.mutedSurface,
                                    labelText:
                                        missingRequiredQuestions.isEmpty &&
                                                reviewQuestions.isNotEmpty
                                            ? 'Hoặc nhập giờ/giá trị mới'
                                            : 'Nhập thông tin còn thiếu',
                                    labelStyle: textTheme.bodyMedium?.copyWith(
                                      color: palette.onSurfaceVariant,
                                    ),
                                    enabledBorder: OutlineInputBorder(
                                      borderRadius: BorderRadius.circular(
                                        MelbelMetrics.inputRadius,
                                      ),
                                      borderSide: BorderSide(
                                        color: palette.controlOutline
                                            .withValues(
                                          alpha: isDark ? 0.72 : 0.48,
                                        ),
                                        width: 1.2,
                                      ),
                                    ),
                                    focusedBorder: OutlineInputBorder(
                                      borderRadius: BorderRadius.circular(
                                        MelbelMetrics.inputRadius,
                                      ),
                                      borderSide: BorderSide(
                                        color: palette.sage,
                                        width: 1.8,
                                      ),
                                    ),
                                    errorText: _clarificationError,
                                    errorMaxLines: 2,
                                  ),
                                  onChanged: (_) {
                                    if (_clarificationError != null) {
                                      setState(
                                          () => _clarificationError = null);
                                    }
                                  },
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
              if (task.draft != null &&
                  !task.canPlan &&
                  !locallyReadyToPlan &&
                  !hasQuestions) ...[
                const SizedBox(height: 8),
                Text(
                  'Chưa đủ điều kiện lập kế hoạch.',
                  style: textTheme.bodyMedium?.copyWith(
                    color: palette.onSurfaceVariant,
                  ),
                ),
              ],
              const SizedBox(height: 12),
              if (task.canPlan) ...[
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: const Text('Yêu cầu thêm (không bắt buộc)'),
                  children: [
                    TextField(
                      controller: _clarificationController,
                      minLines: 1,
                      maxLines: 3,
                      decoration:
                          const InputDecoration(labelText: 'Yêu cầu của bạn'),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
              ],

              // Actions
              if (_isSubmitting || task.isApiBusy)
                const Padding(
                  padding: EdgeInsets.only(bottom: 8),
                  child: LinearProgressIndicator(semanticsLabel: 'Đang xử lý'),
                ),
              Row(
                children: [
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      backgroundColor: palette.surface,
                      foregroundColor: palette.onSurface,
                      minimumSize: const Size(48, 50),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(
                          MelbelMetrics.buttonRadius,
                        ),
                      ),
                      side: BorderSide(
                        color: palette.controlOutline.withValues(alpha: 0.45),
                      ),
                    ),
                    onPressed:
                        _isSubmitting || task.isApiBusy ? null : _saveDraft,
                    icon: const Icon(Icons.drafts_outlined, size: 18),
                    label: const Text('Lưu nháp'),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: PrimaryCta(
                      height: 50,
                      label: task.canPlan || locallyReadyToPlan
                          ? (_isSubmitting ? 'Đang xử lý…' : 'Tạo phương án')
                          : missingRequiredQuestions.isNotEmpty
                              ? 'Bổ sung thông tin'
                              : reviewQuestions.isNotEmpty
                                  ? 'Gửi xác nhận'
                                  : 'Thử lại',
                      icon: task.canPlan || locallyReadyToPlan
                          ? Icons.arrow_forward
                          : null,
                      onPressed: _isSubmitting || task.isApiBusy
                          ? null
                          : () => _continue(
                                createCandidate:
                                    task.canPlan || locallyReadyToPlan,
                              ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// -------------------------------------------------------------
// D-18 Unclear or Conflicting Info Screen (TimeConflictScreen)
// -------------------------------------------------------------
List<String> _requiredQuestions(
  List<JsonMap> issues, {
  bool hasScope = false,
  bool hasAvailability = false,
  bool hasDeadline = false,
}) {
  const genericCodes = {
    'MISSING_TIME_CONSTRAINT',
    'MISSING_AVAILABILITY',
    'MISSING_SCOPE',
    'MISSING_EXPECTED_OUTPUT',
  };
  const specificCodes = {
    'AI_TIME_REVIEW_REQUIRED',
    'AI_TIME_INCOMPLETE',
    'AI_AVAILABILITY_INCOMPLETE',
    'AI_AVAILABILITY_REVIEW_REQUIRED',
    'AI_SCOPE_INCOMPLETE',
  };
  String fieldGroup(JsonMap issue) {
    final path = ((issue['field_path'] as String?) ?? '').trim().toLowerCase();
    final field = path.startsWith('summary.') ? path.substring(8) : path;
    final root = field.split('.').first;
    if (const {
      'availability',
      'availability_ref',
      'availability_slots',
      'free_time',
    }.contains(root)) {
      return 'availability';
    }
    if (const {
      'time_constraint',
      'deadline',
      'start_at',
      'due_at',
    }.contains(root)) {
      return 'time_constraint';
    }
    if (const {'scope', 'expected_output'}.contains(root)) {
      return 'scope';
    }
    final text = ((issue['question'] ?? issue['message'])?.toString() ?? '')
        .toLowerCase();
    if (text.contains('khung giờ') ||
        text.contains('khi nào bạn rảnh') ||
        text.contains('giờ rảnh')) {
      return 'availability';
    }
    if (text.contains('hạn chót') ||
        text.contains('khi nào bạn muốn bắt đầu')) {
      return 'time_constraint';
    }
    if (text.contains('phạm vi') ||
        text.contains('bao nhiêu chương') ||
        text.contains('đầu ra') ||
        text.contains('kết quả hoặc sản phẩm')) {
      return 'scope';
    }
    return root;
  }

  bool isResolvedLocally(JsonMap issue, String group) {
    final code = ((issue['code'] as String?) ?? '').toUpperCase();
    if (code.contains('REVIEW') ||
        code.contains('CONFLICT') ||
        code == 'INVALID_TIME_ORDER' ||
        code == 'END_TIME_PASSED' ||
        code == 'AVAILABILITY_OUTSIDE_TIME_CONSTRAINT') {
      return false;
    }
    final isMissingStyle = code.isEmpty ||
        code.contains('MISSING') ||
        code.contains('INCOMPLETE') ||
        code.contains('AMBIGUOUS') ||
        code.contains('EMPTY');
    if (!isMissingStyle) return false;
    if (group == 'availability') return hasAvailability;
    if (group == 'time_constraint') return hasDeadline;
    if (group == 'scope') return hasScope;
    return false;
  }

  final blockers = issues
      .where((issue) =>
          issue['blocking'] == true &&
          !isResolvedLocally(issue, fieldGroup(issue)))
      .toList();
  final specificFields = {
    for (final issue in blockers)
      if (specificCodes.contains(issue['code']) &&
          ((issue['question'] ?? issue['message'])
                  ?.toString()
                  .trim()
                  .isNotEmpty ??
              false))
        fieldGroup(issue),
  };
  final questions = <String>{};
  final seenGroups = <String>{};
  for (final issue in blockers) {
    final group = fieldGroup(issue);
    if (genericCodes.contains(issue['code']) &&
        specificFields.contains(group)) {
      continue;
    }
    if (group.isNotEmpty && !seenGroups.add(group)) {
      continue;
    }
    final question = (issue['question'] ?? issue['message'])?.toString().trim();
    questions.add(question == null || question.isEmpty
        ? 'Cần bổ sung thông tin bắt buộc để lập kế hoạch.'
        : question);
  }
  return questions.toList(growable: false);
}

class TimeConflictScreen extends StatefulWidget {
  const TimeConflictScreen({super.key});

  @override
  State<TimeConflictScreen> createState() => _TimeConflictScreenState();
}

class _TimeConflictScreenState extends State<TimeConflictScreen> {
  int _selectedOption = -1;

  Future<void> _resolve(TaskProvider task) async {
    if (_selectedOption == 0) {
      final newDeadline = await showMelbelExtendDeadlineSheet(
        context,
        currentDeadline: task.deadline,
        formatDeadline: task.formatDeadline,
      );
      if (newDeadline == null || !mounted) return;
      task.setDeadline(newDeadline);
      Navigator.pop(context);
      return;
    }
    if (_selectedOption == 1) {
      Navigator.pop(context, true);
      return;
    }
    if (_selectedOption == 2) {
      task.saveDraft();
      await Navigator.push(
        context,
        MaterialPageRoute<void>(builder: (_) => const DraftSavedScreen()),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final task = context.watch<TaskProvider>();
    final issueText = task.draft?.clarificationIssues
            .where((issue) => issue['blocking'] == true)
            .map((issue) => issue['question'] ?? issue['message'])
            .whereType<String>()
            .join('\n') ??
        '';

    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;

    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: true,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: const MelbelAppBar(
          title: 'Điều chỉnh thời gian',
          showBack: true,
          showTitleRays: true,
        ),
        body: SafeArea(
          top: false,
          child: ListView(
            padding: MelbelLayout.pageInsets(context,
                top: MelbelMetrics.pageTop, bottom: 32),
            children: [
              MelbelEntrance(
                child: MelbelCard(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Eyebrow('Thông tin đã lưu'),
                          Icon(
                            Icons.lock_outline_rounded,
                            size: 16,
                            color: palette.onSurfaceVariant,
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        task.title.isEmpty
                            ? 'Chưa có nội dung công việc'
                            : task.title,
                        style: textTheme.titleLarge?.copyWith(
                          color: palette.onSurface,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          Icon(
                            Icons.schedule_rounded,
                            size: 15,
                            color: palette.onSurfaceVariant,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              'Hạn: ${task.formatDeadline(task.deadline)}',
                              style: textTheme.bodySmall?.copyWith(
                                color: palette.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
              MelbelCard(
                tone: MelbelCardTone.amber,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: palette.amber.withValues(alpha: 0.14),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Icons.info_outline_rounded,
                        size: 20,
                        color: palette.amberInk,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Cần điều chỉnh',
                            style: textTheme.titleSmall?.copyWith(
                              color: palette.onAmberSoft,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            issueText.isEmpty
                                ? task.conflictMessage
                                : issueText,
                            style: textTheme.bodyMedium?.copyWith(
                              color: palette.onAmberSoft,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              MelbelCard(
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    Icons.event_available_outlined,
                    color: palette.accentInk,
                  ),
                  title: const Text('Giờ rảnh đã khai báo'),
                  subtitle: Text(task.availabilitySummary),
                ),
              ),
              const SizedBox(height: 18),
              Text(
                'Chọn cách điều chỉnh',
                style: textTheme.titleMedium?.copyWith(
                  color: palette.onSurface,
                ),
              ),
              const SizedBox(height: 12),
              _ConflictResolutionOption(
                label: 'Đổi hạn chót',
                isSelected: _selectedOption == 0,
                onTap: () => setState(() => _selectedOption = 0),
              ),
              const SizedBox(height: 10),
              _ConflictResolutionOption(
                label: 'Sửa giờ rảnh',
                isSelected: _selectedOption == 1,
                onTap: () => setState(() => _selectedOption = 1),
              ),
              const SizedBox(height: 10),
              _ConflictResolutionOption(
                label: 'Lưu nháp',
                isSelected: _selectedOption == 2,
                onTap: () => setState(() => _selectedOption = 2),
              ),
              const SizedBox(height: 22),
              PrimaryCta(
                label: 'Áp dụng lựa chọn',
                icon: Icons.check_rounded,
                onPressed: _selectedOption < 0 ? null : () => _resolve(task),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ConflictResolutionOption extends StatelessWidget {
  const _ConflictResolutionOption({
    required this.label,
    required this.isSelected,
    required this.onTap,
  });

  final String label;
  final bool isSelected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    return Semantics(
      selected: isSelected,
      button: true,
      label: label,
      child: MelbelCard(
        tone: isSelected ? MelbelCardTone.sage : MelbelCardTone.neutral,
        borderColor: isSelected ? palette.sage : palette.hairline,
        borderWidth: isSelected ? 1.5 : 1.0,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        onTap: onTap,
        child: Row(
          children: [
            Container(
              width: 22,
              height: 22,
              decoration: BoxDecoration(
                color: isSelected ? palette.sage : palette.surface,
                shape: BoxShape.circle,
                border: Border.all(
                  color: isSelected ? palette.sage : palette.controlOutline,
                  width: 1.5,
                ),
              ),
              child: isSelected
                  ? Icon(Icons.check_rounded, size: 14, color: palette.onSage)
                  : null,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                label,
                style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      color:
                          isSelected ? palette.onSageSoft : palette.onSurface,
                    ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SummaryFoldedCard extends StatelessWidget {
  const _SummaryFoldedCard({
    required this.foldColor,
    required this.foldEdgeColor,
    required this.padding,
    required this.child,
  });

  final Color foldColor;
  final Color foldEdgeColor;
  final EdgeInsetsGeometry padding;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    return MelbelCard(
      color: palette.surface,
      flatSpecShadow: true,
      borderRadius: MelbelMetrics.cardRadius,
      padding: EdgeInsets.zero,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(MelbelMetrics.cardRadius - 1),
        child: Stack(
          children: [
            Positioned(
              top: 0,
              right: 0,
              child: IgnorePointer(
                child: CustomPaint(
                  size: const Size(26, 26),
                  painter: _FoldedCornerPainter(
                    fillColor: foldColor,
                    edgeColor: foldEdgeColor,
                  ),
                ),
              ),
            ),
            Padding(padding: padding, child: child),
          ],
        ),
      ),
    );
  }
}

class _FoldedCornerPainter extends CustomPainter {
  const _FoldedCornerPainter({
    required this.fillColor,
    required this.edgeColor,
  });

  final Color fillColor;
  final Color edgeColor;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final fold = Path()
      ..moveTo(0, 0)
      ..lineTo(w, 0)
      ..lineTo(w, h)
      ..quadraticBezierTo(w * 0.25, h * 0.78, 0, 0)
      ..close();
    canvas.drawPath(fold, Paint()..color = fillColor);
    canvas.drawLine(
      Offset.zero,
      Offset(w, h),
      Paint()
        ..color = edgeColor
        ..strokeWidth = 1.2,
    );
  }

  @override
  bool shouldRepaint(_FoldedCornerPainter oldDelegate) =>
      oldDelegate.fillColor != fillColor || oldDelegate.edgeColor != edgeColor;
}

class _SummaryDashedBox extends StatelessWidget {
  const _SummaryDashedBox({
    required this.borderColor,
    required this.fillColor,
    required this.onTap,
    required this.child,
  });

  final Color borderColor;
  final Color fillColor;
  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: fillColor,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: CustomPaint(
          painter: _DashedRRectPainter(color: borderColor, radius: 16),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: child,
          ),
        ),
      ),
    );
  }
}

class _DashedRRectPainter extends CustomPainter {
  const _DashedRRectPainter({
    required this.color,
    required this.radius,
  });

  final Color color;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          Offset.zero & size,
          Radius.circular(radius),
        ),
      );
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    for (final PathMetric metric in path.computeMetrics()) {
      var distance = 0.0;
      const dash = 6.0;
      const gap = 4.5;
      while (distance < metric.length) {
        final next = (distance + dash).clamp(0.0, metric.length).toDouble();
        canvas.drawPath(metric.extractPath(distance, next), paint);
        distance += dash + gap;
      }
    }
  }

  @override
  bool shouldRepaint(_DashedRRectPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.radius != radius;
}
