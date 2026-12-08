import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/api_client.dart';
import '../core/responsive_layout.dart';
import '../core/theme.dart';
import '../providers/task_provider.dart';
import '../services/pre_session_reminder_sync.dart';
import '../widgets/calendar_fallback.dart';
import '../widgets/melbel_ui.dart';
import 'task_summary_screen.dart';
import 'uf2_screens.dart'
    show
        DecompositionChoiceScreen,
        FeasibilityAdjustment,
        FeasibilityScreen,
        PlanLockedScreen,
        UnconfirmedPlanScreen,
        VoiceAssistantModal,
        showMelbelExtendDeadlineSheet;

class CandidateReviewScreen extends StatelessWidget {
  const CandidateReviewScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final task = context.watch<TaskProvider>();
    final candidate = task.candidate;
    if (candidate == null) {
      return MelbelPageBackdrop(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: const MelbelAppBar(title: 'Kế hoạch', showBack: true),
          body: SafeArea(
              child: ListView(
            padding: MelbelLayout.pageInsets(context,
                top: MelbelMetrics.pageTop, bottom: 28),
            children: [
              const Center(
                  child: MelbelMascot(expression: CatExpression.sleepy)),
              const SizedBox(height: MelbelMetrics.sectionGap),
              Text(task.apiError ?? 'Chưa có phương án cho công việc này.',
                  textAlign: TextAlign.center),
              const SizedBox(height: MelbelMetrics.sectionGap),
              SecondaryCta(
                  label: 'Quay lại bản nháp',
                  onPressed: () => Navigator.maybePop(context)),
            ],
          )),
        ),
      );
    }
    final feasibility = candidate.feasibility;
    final deficitSeconds = feasibility['deficit_seconds'] as int?;
    final scheduledKeys =
        candidate.sessions.map((session) => session['client_step_key']).toSet();
    final unscheduledSeconds = feasibility['unscheduled_seconds'] as int? ?? 0;
    final unscheduledKeys =
        (feasibility['unscheduled_step_keys'] as List?)?.toSet() ?? const {};
    final stepsWithoutFullSchedule = candidate.steps
        .where((step) =>
            !scheduledKeys.contains(step['client_step_key']) ||
            unscheduledKeys.contains(step['client_step_key']))
        .map((step) => step['title'])
        .whereType<String>()
        .toList();
    final unexpandedScope = candidate.unexpandedScope?.trim() ?? '';
    final hasRemainder =
        unexpandedScope.isNotEmpty || stepsWithoutFullSchedule.isNotEmpty;
    final hasPastSession = candidate.sessions.any((session) {
      final value =
          DateTime.tryParse(session['scheduled_start'] as String? ?? '');
      return value == null || !value.isAfter(DateTime.now());
    });
    final canConfirmPartial = !candidate.isFeasible &&
        candidate.sessions.isNotEmpty &&
        !hasPastSession &&
        !task.isApiBusy;
    final canConfirm = (candidate.isFeasible || canConfirmPartial) &&
        !hasPastSession &&
        !task.isApiBusy;
    final title = task.title.isEmpty ? 'Công việc' : task.title;

    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final firstMicroTask = candidate.sessions
        .map((session) => session['micro_task_text'])
        .whereType<String>()
        .map((text) => text.trim())
        .where((text) => text.isNotEmpty)
        .firstOrNull;

    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: true,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: const MelbelAppBar(
          title: 'Kế hoạch đề xuất',
          showBack: true,
          showAccountAction: false,
          showTitleRays: false,
        ),
        body: SafeArea(
          child: ListView(
            padding: MelbelLayout.pageInsets(context,
                top: MelbelMetrics.pageTop, bottom: 24),
            children: [
              const PlanningStageHeader(
                step: 3,
                label: 'Xem phương án',
                showMascot: true,
              ),
              const SizedBox(height: 10),
              MelbelEntrance(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: textTheme.headlineSmall?.copyWith(
                        color: palette.onSurface,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        MelbelStatusPill(
                          label:
                              'Hạn chót: ${task.formatDeadline(task.deadline)}',
                          icon: Icons.flag_outlined,
                          tone: MelbelCardTone.muted,
                        ),
                        if (candidate.sessions.isNotEmpty)
                          MelbelStatusPill(
                            label: '${candidate.sessions.length} phiên',
                            icon: Icons.schedule_rounded,
                            tone: MelbelCardTone.sage,
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              MelbelCard(
                padding: const EdgeInsets.all(12),
                tone:
                    candidate.isFeasible && !candidate.stale && !hasPastSession
                        ? MelbelCardTone.sage
                        : MelbelCardTone.amber,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Icon(
                          candidate.isFeasible
                              ? Icons.check_circle_outline_rounded
                              : Icons.info_outline_rounded,
                          color: candidate.isFeasible
                              ? palette.sage
                              : palette.amber,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                candidate.isFeasible && hasRemainder
                                    ? 'Phần có lịch đã xếp được'
                                    : _feasibilityLabel(
                                        candidate.feasibilityStatus),
                                style: textTheme.titleSmall?.copyWith(
                                  color: candidate.isFeasible
                                      ? palette.onSageSoft
                                      : palette.onAmberSoft,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Wrap(
                                spacing: 8,
                                runSpacing: 2,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Text(
                                    'Phiên bản ${candidate.reviewRevision}',
                                    style: textTheme.bodySmall,
                                  ),
                                  if (candidate.reviewRevision > 1)
                                    Text(
                                      'Đã tính lại theo thay đổi mới nhất',
                                      style: textTheme.bodySmall?.copyWith(
                                        color: palette.onSurfaceVariant,
                                      ),
                                    ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        MelbelMascot(
                          width: 52,
                          height: 46,
                          showBackdrop: false,
                          expression: candidate.isFeasible
                              ? CatExpression.happy
                              : CatExpression.neutral,
                        ),
                      ],
                    ),
                    if (!candidate.isFeasible &&
                        deficitSeconds != null &&
                        deficitSeconds > 0) ...[
                      const SizedBox(height: 6),
                      Text(
                        'Thiếu ${_minutes(deficitSeconds)} phút trước hạn.',
                        style: textTheme.bodyMedium?.copyWith(
                          color: palette.onAmberSoft,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                    if (!candidate.isFeasible &&
                        unscheduledSeconds > 0 &&
                        unscheduledSeconds != (deficitSeconds ?? 0)) ...[
                      const SizedBox(height: 6),
                      Text(
                        'Còn ${_minutes(unscheduledSeconds)} phút chưa xếp giờ.',
                        style: textTheme.bodyMedium?.copyWith(
                          color: palette.onAmberSoft,
                        ),
                      ),
                    ],
                    if (candidate.stale) ...[
                      const SizedBox(height: 6),
                      Text(
                        'Dữ liệu đã đổi · Hãy tạo lại.',
                        style: textTheme.bodySmall?.copyWith(
                          color: palette.onAmberSoft,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                    if (hasPastSession) ...[
                      const SizedBox(height: 6),
                      Text(
                        'Có phiên đã qua giờ · Hãy chỉnh lại.',
                        style: textTheme.bodySmall?.copyWith(
                          color: palette.onAmberSoft,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                    if (!candidate.isFeasible) ...[
                      const SizedBox(height: 8),
                      ActionChip(
                        avatar: Icon(
                          Icons.tune_rounded,
                          size: 16,
                          color: palette.amberInk,
                        ),
                        label: const Text('Điều chỉnh'),
                        backgroundColor: palette.surface,
                        onPressed: task.isApiBusy
                            ? null
                            : () => _openFeasibility(context, deficitSeconds),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 10),
              if (firstMicroTask != null && candidate.steps.isEmpty) ...[
                MelbelCard(
                  tone: MelbelCardTone.sage,
                  borderRadius: MelbelMetrics.cardRadius,
                  padding: const EdgeInsets.all(MelbelMetrics.cardPadding),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: palette.sage.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        alignment: Alignment.center,
                        child: Icon(
                          Icons.rocket_launch_outlined,
                          size: 20,
                          color: palette.accentInk,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Eyebrow(
                              'KHỞI ĐỘNG 2 PHÚT ĐẦU TIÊN',
                              color: palette.onSageSoft,
                            ),
                            const SizedBox(height: 4),
                            Text(
                              firstMicroTask,
                              style: textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w700,
                                color: palette.onSageSoft,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
              ],
              if (hasRemainder) ...[
                MelbelCard(
                  padding: const EdgeInsets.all(14),
                  tone: MelbelCardTone.amber,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Phần chưa có lịch',
                        style: textTheme.titleSmall?.copyWith(
                          color: palette.onAmberSoft,
                        ),
                      ),
                      const SizedBox(height: 6),
                      if (unexpandedScope.isNotEmpty)
                        Text(
                          'Chưa chia thành bước: $unexpandedScope',
                          style: textTheme.bodyMedium?.copyWith(
                            color: palette.onAmberSoft,
                          ),
                        ),
                      if (stepsWithoutFullSchedule.isNotEmpty)
                        Text(
                          'Bước chưa xếp đủ: ${stepsWithoutFullSchedule.join(', ')}',
                          style: textTheme.bodyMedium?.copyWith(
                            color: palette.onAmberSoft,
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
              ],
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                alignment: WrapAlignment.spaceBetween,
                children: [
                  if (candidate.steps.isNotEmpty)
                    const Eyebrow('Bước đầu tiên')
                  else
                    const SizedBox.shrink(),
                  ActionChip(
                    avatar: Icon(Icons.tune_rounded,
                        size: 18, color: palette.accentInk),
                    label: const Text('Tùy chỉnh kế hoạch'),
                    backgroundColor: palette.surface,
                    onPressed: task.isApiBusy
                        ? null
                        : () => _openCustomizeSheet(
                              context,
                              hasSteps: candidate.steps.isNotEmpty,
                            ),
                  ),
                ],
              ),
              if (candidate.steps.isNotEmpty) ...[
                const SizedBox(height: 6),
                _stepCard(
                    context,
                    candidate.steps.first,
                    0,
                    candidate.sessions.where((session) =>
                        session['client_step_key'] ==
                        candidate.steps.first['client_step_key'])),
              ],
              if (candidate.steps.length > 1)
                MelbelDisclosure(
                  boxed: false,
                  icon: Icons.format_list_numbered_rounded,
                  title: 'Xem ${candidate.steps.length - 1} bước còn lại',
                  children: [
                    for (var i = 1; i < candidate.steps.length; i++)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: _stepCard(
                            context,
                            candidate.steps[i],
                            i,
                            candidate.sessions.where((session) =>
                                session['client_step_key'] ==
                                candidate.steps[i]['client_step_key'])),
                      ),
                  ],
                ),
              if (candidate.sessions.isNotEmpty)
                MelbelDisclosure(
                  boxed: false,
                  icon: Icons.calendar_today_outlined,
                  title: 'Xem lịch ${candidate.sessions.length} phiên',
                  children: [
                    for (final session in candidate.sessions)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: _sessionCard(
                          context,
                          session,
                          hasBuffer: _stepHasBuffer(
                            candidate.steps,
                            session['client_step_key'],
                            session['work_seconds'] as int? ?? 0,
                          ),
                        ),
                      ),
                  ],
                ),
              if (candidate.isPartiallyDecomposed) ...[
                const SizedBox(height: 4),
                MelbelCard(
                  tone: MelbelCardTone.muted,
                  child: Text(
                    'Phần dư sẽ chia tiếp sau.',
                    style: textTheme.bodySmall?.copyWith(
                      color: palette.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 12),
              if (!candidate.isFeasible) ...[
                SecondaryCta(
                  label:
                      task.isApiBusy ? 'Đang tính lại…' : 'Xem cách điều chỉnh',
                  icon: Icons.edit_calendar_outlined,
                  onPressed: task.isApiBusy
                      ? null
                      : () => _openFeasibility(context, deficitSeconds),
                ),
                const SizedBox(height: 8),
              ],
              PrimaryCta(
                label: task.isApiBusy
                    ? 'Đang xác nhận…'
                    : hasRemainder || canConfirmPartial
                        ? 'Chốt phần đã xếp lịch'
                        : 'Chốt kế hoạch',
                icon: task.isApiBusy
                    ? Icons.hourglass_top_rounded
                    : Icons.check_circle_rounded,
                onPressed: canConfirm
                    ? () => _confirm(
                          context,
                          allowPartial: !candidate.isFeasible,
                        )
                    : null,
              ),
              const SizedBox(height: 8),
              SecondaryCta(
                label: 'Lưu chưa chốt',
                height: 44,
                onPressed: task.isApiBusy
                    ? null
                    : () {
                        task.savePlanForLater();
                        Navigator.push(
                          context,
                          MaterialPageRoute<void>(
                            builder: (_) => const UnconfirmedPlanScreen(),
                          ),
                        );
                      },
              ),
              if (task.apiError != null) ...[
                const SizedBox(height: 12),
                MelbelCard(
                  tone: MelbelCardTone.amber,
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    task.apiError!,
                    style: textTheme.bodySmall?.copyWith(
                      color: palette.onAmberSoft,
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

  static String _feasibilityLabel(String status) => switch (status) {
        'feasible' => 'Đủ giờ trước hạn',
        'infeasible' => 'Thiếu giờ trước hạn',
        'search_inconclusive' => 'Chưa rõ khả năng xếp',
        _ => 'Cần kiểm tra lại khả năng xếp lịch.',
      };

  static int _minutes(int seconds) => (seconds / 60).ceil();

  static bool _stepHasBuffer(
    List<Map<String, dynamic>> steps,
    Object? stepKey,
    int workSeconds,
  ) {
    final match =
        steps.where((s) => s['client_step_key'] == stepKey).firstOrNull;
    if (match == null) return false;
    final multiplier = (match['buffer_multiplier'] as num?)?.toDouble() ?? 1.0;
    final baseSeconds = match['estimated_base_seconds'] as int? ?? 0;
    return multiplier > 1.0 || (baseSeconds > 0 && workSeconds > baseSeconds);
  }

  Widget _stepCard(
    BuildContext context,
    Map<String, dynamic> step,
    int index,
    Iterable<Map<String, dynamic>> sessions,
  ) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final seconds = step['estimated_base_seconds'] as int? ?? 0;
    final bufferMultiplier =
        (step['buffer_multiplier'] as num?)?.toDouble() ?? 1.0;
    final scheduledWorkSeconds = sessions.fold<int>(
      0,
      (sum, s) => sum + ((s['work_seconds'] as int?) ?? 0),
    );
    final hasBuffer = bufferMultiplier > 1.0 ||
        (seconds > 0 && scheduledWorkSeconds > seconds);
    final output = step['expected_output'] as String?;
    final firstSession = sessions.firstOrNull;
    final microTask = firstSession?['micro_task_text'] as String?;

    return MelbelCard(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              CircleAvatar(
                radius: 15,
                backgroundColor: palette.sageSoft,
                foregroundColor: palette.onSageSoft,
                child: Text(
                  '${index + 1}',
                  style: textTheme.labelLarge?.copyWith(
                    color: palette.onSageSoft,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  step['title'] as String? ?? 'Bước chưa có tên',
                  style: textTheme.titleSmall?.copyWith(
                    color: palette.onSurface,
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Chỉnh bước',
                onPressed: () => _editStep(context, step),
                icon: Icon(
                  Icons.edit_outlined,
                  color: palette.onSurfaceVariant,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Icon(
                  Icons.flag_outlined,
                  size: 15,
                  color: palette.accentInk,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  output == null || output.trim().isEmpty
                      ? 'Chưa có kết quả đầu ra'
                      : output,
                  style: textTheme.bodyMedium,
                ),
              ),
            ],
          ),
          if (microTask != null && microTask.trim().isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: palette.sageSoft,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.spa_outlined, size: 17, color: palette.accentInk),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Khởi động 2 phút: $microTask',
                      style: textTheme.bodySmall?.copyWith(
                        color: palette.onSageSoft,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              if (sessions.isNotEmpty)
                MelbelStatusPill(
                  label: '${sessions.length} phiên đề xuất',
                  tone: MelbelCardTone.sage,
                ),
              MelbelStatusPill(
                label: '${_minutes(seconds)} phút',
                tone: MelbelCardTone.muted,
              ),
              if (hasBuffer)
                MelbelStatusPill(
                  label: scheduledWorkSeconds > 0
                      ? 'Xếp ${_minutes(scheduledWorkSeconds)} phút · đã gồm đệm'
                      : 'đã gồm đệm',
                  tone: MelbelCardTone.muted,
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _sessionCard(
    BuildContext context,
    Map<String, dynamic> session, {
    bool hasBuffer = false,
  }) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final start =
        DateTime.tryParse(session['scheduled_start'] as String? ?? '');
    final end = DateTime.tryParse(session['scheduled_end'] as String? ?? '');
    String time(DateTime? value) => value == null
        ? 'Chưa xếp giờ'
        : '${value.toLocal().day.toString().padLeft(2, '0')}/${value.toLocal().month.toString().padLeft(2, '0')} ${value.toLocal().hour.toString().padLeft(2, '0')}:${value.toLocal().minute.toString().padLeft(2, '0')}';

    return MelbelCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('${time(start)} – ${time(end)}', style: textTheme.titleSmall),
          const SizedBox(height: 4),
          Text(
              '${_minutes(session['work_seconds'] as int? ?? 0)}p'
              '${hasBuffer ? ' (gồm đệm)' : ''} · '
              'nghỉ ${_minutes(session['rest_seconds'] as int? ?? 0)}p',
              style: textTheme.bodySmall),
          const SizedBox(height: 6),
          Text(
            'Khởi động 2 phút: ${session['micro_task_text'] ?? 'Chưa có gợi ý'}',
            style: textTheme.bodySmall?.copyWith(
              color: palette.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _editStep(
    BuildContext context,
    Map<String, dynamic> step,
  ) async {
    final task = context.read<TaskProvider>();
    var title = step['title'] as String? ?? '';
    var output = step['expected_output'] as String? ?? '';
    var minutes = ((step['estimated_base_seconds'] as int? ?? 1500) / 60)
        .round()
        .toString();
    final minutesController = TextEditingController(text: minutes);
    final form = GlobalKey<FormState>();
    bool? save;
    try {
      save = await showModalBottomSheet<bool>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (sheetContext) => SafeArea(
          child: StatefulBuilder(
            builder: (sheetContext, setSheetState) {
              final selectedMin = int.tryParse(minutes.trim());
              return SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(
                  20,
                  8,
                  20,
                  MediaQuery.viewInsetsOf(sheetContext).bottom + 20,
                ),
                child: Form(
                  key: form,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Chỉnh bước kế hoạch',
                          style: Theme.of(sheetContext).textTheme.titleLarge),
                      const SizedBox(height: 14),
                      TextFormField(
                        initialValue: title,
                        minLines: 1,
                        maxLines: 3,
                        decoration: const InputDecoration(
                          labelText: 'Tên bước',
                        ),
                        onChanged: (value) => title = value,
                        validator: (value) => (value ?? '').trim().isEmpty
                            ? 'Nhập tên bước.'
                            : null,
                      ),
                      const SizedBox(height: 12),
                      TextFormField(
                        initialValue: output,
                        minLines: 1,
                        maxLines: null,
                        decoration: const InputDecoration(
                          labelText: 'Kết quả mong muốn',
                        ),
                        onChanged: (value) => output = value,
                        validator: (value) => (value ?? '').trim().isEmpty
                            ? 'Nhập kết quả bạn muốn đạt.'
                            : null,
                      ),
                      const SizedBox(height: 12),
                      const MelbelFieldLabel('Thời lượng ước tính (phút)'),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          for (final preset in const [15, 25, 30, 45, 60])
                            ChoiceChip(
                              label: Text('${preset}p'),
                              selected: selectedMin == preset,
                              onSelected: (_) {
                                minutes = '$preset';
                                minutesController.text = minutes;
                                minutesController.selection =
                                    TextSelection.collapsed(
                                        offset: minutes.length);
                                setSheetState(() {});
                              },
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      TextFormField(
                        controller: minutesController,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          hintText: 'Thời lượng ước tính (phút)',
                          floatingLabelBehavior: FloatingLabelBehavior.never,
                        ),
                        onChanged: (value) {
                          minutes = value;
                          setSheetState(() {});
                        },
                        validator: (value) =>
                            (int.tryParse(value?.trim() ?? '') ?? 0) < 1
                                ? 'Nhập số phút từ 1 trở lên.'
                                : null,
                      ),
                      const SizedBox(height: 16),
                      PrimaryCta(
                        label: 'Gửi thay đổi',
                        onPressed: () {
                          if (form.currentState!.validate())
                            Navigator.pop(sheetContext, true);
                        },
                      ),
                      const SizedBox(height: 8),
                      SecondaryCta(
                        label: 'Để sau',
                        onPressed: () => Navigator.pop(sheetContext, false),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      );
    } finally {
      minutesController.dispose();
    }
    if (save != true || !context.mounted) return;
    try {
      await task.editCandidateStep(
        clientStepKey: step['client_step_key'] as String,
        title: title.trim(),
        expectedOutput: output.trim(),
        estimatedBaseSeconds: int.parse(minutes.trim()) * 60,
      );
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Chưa sửa được phương án: $error')),
        );
      }
    }
  }

  Future<void> _openCustomizeSheet(
    BuildContext context, {
    required bool hasSteps,
  }) async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) {
        final palette = sheetContext.melbel;
        final textTheme = Theme.of(sheetContext).textTheme;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  child: Text(
                    'Tùy chỉnh kế hoạch',
                    style: textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: palette.onSurface,
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                ListTile(
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                  leading: Icon(Icons.tune_rounded, color: palette.accentInk),
                  title: const Text('Tùy chỉnh theo ý tôi'),
                  subtitle: Text(
                    'Chọn cách chia bước hoặc thời lượng phiên',
                    style: textTheme.bodySmall?.copyWith(
                      color: palette.onSurfaceVariant,
                    ),
                  ),
                  onTap: () => Navigator.pop(sheetContext, 'manual'),
                ),
                if (hasSteps)
                  ListTile(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                    leading: Icon(Icons.mic_none_rounded,
                        color: palette.accentInk),
                    title: const Text('Tùy chỉnh bằng giọng nói'),
                    subtitle: Text(
                      'Nói yêu cầu để AI xếp lại nhanh',
                      style: textTheme.bodySmall?.copyWith(
                        color: palette.onSurfaceVariant,
                      ),
                    ),
                    onTap: () => Navigator.pop(sheetContext, 'voice'),
                  ),
              ],
            ),
          ),
        );
      },
    );
    if (choice == null || !context.mounted) return;
    if (choice == 'manual') {
      await Navigator.push<void>(
        context,
        MaterialPageRoute<void>(
          builder: (_) => const DecompositionChoiceScreen(
            returnToReview: true,
          ),
        ),
      );
    } else if (choice == 'voice') {
      await _adjustByVoice(context);
    }
  }

  Future<void> _adjustByVoice(BuildContext context) async {
    final task = context.read<TaskProvider>();
    final request = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) => VoiceAssistantModal(
        onApply: (value) => Navigator.pop(sheetContext, value),
      ),
    );
    if (request == null || !context.mounted || task.isApiBusy) return;
    try {
      await task.generateCandidateOnBackend(stepProposal: request);
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Chưa tạo được phương án mới.')),
      );
    }
  }

  Future<void> _confirm(
    BuildContext context, {
    bool allowPartial = false,
  }) async {
    final task = context.read<TaskProvider>();
    try {
      await task.confirmCandidateOnBackend(allowPartial: allowPartial);
      unawaited(PreSessionReminderSync.instance.sync());
      if (!context.mounted) return;
      await Navigator.push(context,
          MaterialPageRoute<void>(builder: (_) => const PlanLockedScreen()));
    } catch (error) {
      if (context.mounted)
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Chưa chốt được kế hoạch: $error')));
    }
  }

  Future<void> _openFeasibility(
      BuildContext context, int? deficitSeconds) async {
    final choice = await Navigator.push<FeasibilityAdjustment>(
      context,
      MaterialPageRoute(
        builder: (_) => FeasibilityScreen(
          deficitMinutes:
              deficitSeconds == null ? null : (deficitSeconds / 60).ceil(),
        ),
      ),
    );
    if (choice == null || !context.mounted) return;
    if (choice == FeasibilityAdjustment.keepCurrent) {
      final task = context.read<TaskProvider>();
      final currentCandidate = task.candidate;
      final hasPastSession = currentCandidate != null &&
          currentCandidate.sessions.any((session) {
            final value =
                DateTime.tryParse(session['scheduled_start'] as String? ?? '');
            return value == null || !value.isAfter(DateTime.now());
          });
      if (currentCandidate != null &&
          currentCandidate.sessions.isNotEmpty &&
          !hasPastSession) {
        await _confirm(
          context,
          allowPartial: !currentCandidate.isFeasible,
        );
        return;
      }
      task.savePlanForLater();
      await Navigator.push<void>(
        context,
        MaterialPageRoute(builder: (_) => const UnconfirmedPlanScreen()),
      );
      return;
    }
    if (choice == FeasibilityAdjustment.deadline) {
      await _reviseDeadline(context);
      return;
    }
    await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => const TaskSummaryScreen(returnToReview: true),
      ),
    );
  }

  Future<void> _reviseDeadline(BuildContext context) async {
    final task = context.read<TaskProvider>();
    final revised = await showMelbelExtendDeadlineSheet(
      context,
      currentDeadline: task.deadline,
      formatDeadline: task.formatDeadline,
    );
    if (revised == null || !context.mounted) return;
    try {
      await task.reviseDeadlineAndRegenerate(revised);
      if (context.mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(
            content: Text('Đã nới hạn chót đến ${task.formatDeadline(revised)}'),
          ));
      }
    } on ApiException catch (error) {
      if (!context.mounted) return;
      if (error.code == 'NEEDS_SUMMARY_REVIEW') {
        await Navigator.push<bool>(
          context,
          MaterialPageRoute(
            builder: (_) => const TaskSummaryScreen(returnToReview: true),
          ),
        );
        return;
      }
      if (isCalendarUnavailable(error)) {
        showCalendarFallbackSnackBar(
          context,
          onUseManualAvailability: () =>
              unawaited(_regenerateManual(context, task)),
        );
        return;
      }
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text('Chưa tính lại được: ${error.message}')),
        );
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(content: Text('Chưa tính lại được: $error')),
          );
      }
    }
  }

  Future<void> _regenerateManual(
    BuildContext context,
    TaskProvider task,
  ) async {
    try {
      await task.generateCandidateOnBackend(useManualAvailability: true);
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(content: Text('Chưa tạo được phương án: $error')),
          );
      }
    }
  }
}
