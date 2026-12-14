import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:record/record.dart';

import '../core/api_client.dart';
import '../core/theme.dart';
import '../core/responsive_layout.dart';
import '../providers/streak_provider.dart';
import '../services/adaptation_api.dart';
import '../services/alarm_service.dart';
import '../services/dnd_service.dart';
import '../services/lock_screen_service.dart';
import '../services/pre_session_reminder_sync.dart';
import '../services/voice_service.dart';
import '../widgets/melbel_artwork.dart';
import '../widgets/melbel_ui.dart';
import '../widgets/shimmer_loading.dart';
import 'focus_review_screens.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({this.api, this.adaptation, super.key});

  final ApiClient? api;
  final AdaptationApi? adaptation;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen>
    with WidgetsBindingObserver {
  late final _api = widget.api ?? ApiClient();
  late final _adaptation = widget.adaptation ?? AdaptationApi(_api);
  Map<String, dynamic>? _suggestion;
  String? _suggestionError;
  Map<String, dynamic>? _preferences;
  Map<String, dynamic>? _pendingChange;
  int? get _effectiveRevision =>
      (_preferences?['effective_revision'] ?? _preferences?['revision'])
          as int?;
  int? _work;
  int? _rest;
  double? _bufferMultiplier;
  List<int>? _reminders;
  String? _reminderStyle;
  bool _busy = false;
  String? _error;

  bool? _micGranted;
  bool? _notifGranted;
  bool? _dndGranted;
  bool? _exactAlarmGranted;
  bool? _fullScreenGranted;
  bool _focusPinningEnabled = false;

  bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
    if (_isAndroid) {
      unawaited(_loadDevicePermissions());
      unawaited(LockScreenService.instance.isPinningEnabled().then((enabled) {
        if (mounted && _focusPinningEnabled != enabled) {
          setState(() => _focusPinningEnabled = enabled);
        }
      }));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _isAndroid) {
      unawaited(_loadDevicePermissions());
    }
  }

  Future<void> _loadDevicePermissions() async {
    bool? mic;
    bool? notif;
    bool? dnd;
    bool? exact;
    bool? fullScreen;
    try {
      mic = await OnDeviceSpeechService().hasMicPermission();
    } catch (_) {}
    try {
      notif = await AlarmService.instance.canSendNotifications();
    } catch (_) {}
    try {
      dnd = await DndService.instance.hasPermission;
    } catch (_) {}
    try {
      exact = await AlarmService.instance.canScheduleExactAlarms();
    } catch (_) {}
    try {
      fullScreen = await LockScreenService.instance.canUseFullScreenIntent();
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _micGranted = mic;
      _notifGranted = notif;
      _dndGranted = dnd;
      _exactAlarmGranted = exact;
      _fullScreenGranted = fullScreen;
    });
  }

  Future<void> _requestDevicePermission(
      Future<void> Function() action) async {
    try {
      await action();
    } catch (_) {}
    if (_isAndroid) {
      await _loadDevicePermissions();
    }
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final data = await _api.getData('/preferences');
      if (!mounted) return;
      setState(() {
        _preferences = data;
        _work = data['work_interval_seconds'] as int?;
        _rest = data['rest_interval_seconds'] as int?;
        _bufferMultiplier = (data['buffer_multiplier'] as num?)?.toDouble();
        _reminders = (data['reminder_offsets'] as List?)?.cast<int>();
        _reminderStyle = data['reminder_style'] as String?;
      });
      await _loadSuggestion();
    } on ApiException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _loadSuggestion() async {
    try {
      final value = await _adaptation.suggestion();
      if (mounted)
        setState(() {
          _suggestion = value;
          _suggestionError = null;
        });
    } on ApiException catch (error) {
      if (mounted)
        setState(() {
          _suggestion = null;
          _suggestionError = error.message;
        });
    }
  }

  Future<void> _respond(
    String action, {
    Object? editedValue,
    String? annoyanceFeedback,
  }) async {
    final suggestion = _suggestion;
    final revision = _effectiveRevision;
    if (_busy || suggestion == null || revision == null) return;
    setState(() => _busy = true);
    try {
      final result = await _adaptation.respond(
        suggestion,
        revision,
        action,
        editedValue: editedValue,
        annoyanceFeedback: annoyanceFeedback,
      );
      if (!mounted) return;
      if (result['application_state'] == 'pending_review') {
        _pendingChange = result;
      }
      await _load();
      if (!mounted) return;
      if (result['pending_proposal_id'] case final String proposalId
          when proposalId.isNotEmpty) {
        await _reviewProposal(proposalId);
        return;
      }
      if (result['application_state'] == 'effective_from_next_session') {
        unawaited(PreSessionReminderSync.instance.sync(api: _api));
      }
      if (action == 'accept' || action == 'edit') {
        showMelbelSnackBar(
          context,
          result['application_state'] == 'pending_review'
              ? 'Đã tạo yêu cầu thay đổi chờ duyệt lịch.'
              : 'Đã áp dụng gợi ý cho phiên sau.',
        );
      }
    } on ApiException catch (error) {
      if (mounted) await _handleCommandError(error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _rejectSuggestion() async {
    if (_busy || _suggestion == null || _effectiveRevision == null) return;
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    const options = [
      (
        value: '',
        label: 'Chỉ bỏ qua lần này',
        subtitle: 'Tạm ẩn gợi ý trong 7 ngày',
        icon: Icons.schedule_rounded,
      ),
      (
        value: 'too_frequent',
        label: 'Gợi ý quá thường xuyên',
        subtitle: 'Tạm ẩn gợi ý trong 14 ngày',
        icon: Icons.notifications_paused_outlined,
      ),
      (
        value: 'not_helpful',
        label: 'Gợi ý chưa hữu ích',
        subtitle: 'Tạm ẩn gợi ý trong 14 ngày',
        icon: Icons.thumb_down_off_alt_rounded,
      ),
      (
        value: 'interrupted_me',
        label: 'Đang làm phiền tôi',
        subtitle: 'Tạm ẩn gợi ý trong 14 ngày',
        icon: Icons.do_not_disturb_on_outlined,
      ),
    ];

    final selected = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      backgroundColor: palette.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (sheetContext) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Text(
                  'Bỏ qua gợi ý này?',
                  style: textTheme.titleMedium?.copyWith(
                    color: palette.onSurface,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(height: 6),
              for (final option in options)
                ListTile(
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(18),
                  ),
                  leading: Icon(option.icon, color: palette.accentInk),
                  title: Text(option.label),
                  subtitle: Text(
                    option.subtitle,
                    style: textTheme.bodySmall?.copyWith(
                      color: palette.onSurfaceVariant,
                    ),
                  ),
                  onTap: () => Navigator.of(sheetContext).pop(option.value),
                ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || selected == null) return;
    if (selected.isEmpty) {
      await _respond('reject');
    } else {
      await _respond('reject', annoyanceFeedback: selected);
    }
  }

  Future<void> _reviewProposal(String id) async {
    await Navigator.of(context).push<bool>(MaterialPageRoute(
      builder: (_) => ScheduleComparisonScreen(
        reason: 'Thay đổi cài đặt',
        trigger: 'settings_change',
        proposalId: id,
        api: _adaptation,
      ),
    ));
    if (mounted) await _load();
  }

  Future<String?> _showPreferenceEditor(Object value) async {
    final isList = value is List;
    final controller = TextEditingController(
      text: isList
          ? value.whereType<int>().map((s) => s ~/ 60).join(', ')
          : '$value',
    );
    const reminderPresets = [
      ('15 & 5 phút', '15, 5'),
      ('10 & 5 phút', '10, 5'),
      ('5 phút', '5'),
    ];
    const bufferPresets = [
      ('×1.0', '1.0'),
      ('×1.2', '1.2'),
      ('×1.4', '1.4'),
      ('×1.6', '1.6'),
    ];

    bool isValidValue(String raw) {
      final text = raw.trim();
      if (text.isEmpty) return false;
      if (isList) {
        return _parseReminderOffsetsSeconds(text) != null;
      }
      return _parseBuffer(text) != null;
    }

    final result = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheet) => StatefulBuilder(
        builder: (sheet, setSheetState) {
          final palette = sheet.melbel;
          final textTheme = Theme.of(sheet).textTheme;
          final currentText = controller.text.trim();
          final valid = isValidValue(currentText);
          final presets = isList ? reminderPresets : bufferPresets;

          return SafeArea(
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(
                20,
                4,
                20,
                20 + MediaQuery.viewInsetsOf(sheet).bottom,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    isList ? 'Nhắc trước phiên' : 'Hệ số đệm thời gian',
                    style: textTheme.titleLarge?.copyWith(
                      color: palette.onSurface,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final (label, presetVal) in presets)
                        ChoiceChip(
                          label: Text(label),
                          selected: currentText == presetVal,
                          onSelected: (_) {
                            controller.text = presetVal;
                            setSheetState(() {});
                          },
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: controller,
                    keyboardType: TextInputType.text,
                    onChanged: (_) => setSheetState(() {}),
                    decoration: InputDecoration(
                      labelText: isList
                          ? 'Phút, cách nhau bằng dấu phẩy'
                          : 'Hệ số đệm',
                      errorText: !valid
                          ? (isList
                              ? 'Nhập 1–3 mốc giảm dần (vd: 15, 10, 5).'
                              : 'Nhập hệ số đệm từ 1,0 đến 2,0.')
                          : null,
                    ),
                  ),
                  const SizedBox(height: 14),
                  PrimaryCta(
                    label: 'Áp dụng',
                    onPressed:
                        valid ? () => Navigator.pop(sheet, currentText) : null,
                  ),
                  const SizedBox(height: 4),
                  TextButton(
                    onPressed: () => Navigator.pop(sheet),
                    child: const Text('Hủy'),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => controller.dispose());
    return result;
  }

  List<int>? _parseReminderOffsetsSeconds(String raw) {
    final parts = raw
        .split(',')
        .map((v) => int.tryParse(v.trim()))
        .toList(growable: false);
    if (parts.isEmpty ||
        parts.length > 3 ||
        parts.any((v) => v == null || v < 0)) {
      return null;
    }
    final minutes = parts.cast<int>();
    for (var i = 0; i < minutes.length - 1; i++) {
      if (minutes[i] <= minutes[i + 1]) return null;
    }
    return minutes.map((v) => v * 60).toList(growable: false);
  }

  double? _parseBuffer(String text) {
    final value = double.tryParse(text.replaceAll(',', '.'));
    return value != null && value >= 1 && value <= 2 ? value : null;
  }

  Future<void> _editBuffer(double current) async {
    final result = await _showPreferenceEditor(current);
    if (!mounted || result == null) return;
    final value = _parseBuffer(result);
    setState(() {
      _error = value == null ? 'Nhập hệ số đệm từ 1,0 đến 2,0.' : null;
      if (value != null) _bufferMultiplier = value;
    });
  }

  Future<void> _editSuggestion(Object value) async {
    final result = await _showPreferenceEditor(value);
    if (!mounted || result == null) return;
    Object? parsed;
    if (value is List) {
      parsed = _parseReminderOffsetsSeconds(result);
    } else {
      parsed = _parseBuffer(result);
    }
    if (parsed == null) {
      setState(() => _suggestionError = 'Giá trị chưa hợp lệ.');
      return;
    }
    await _respond('edit', editedValue: parsed);
  }

  Map<String, dynamic> get _changes {
    final current = _preferences;
    if (current == null) return const {};
    return {
      if (_work != null && _work != current['work_interval_seconds'])
        'work_interval_seconds': _work,
      if (_rest != null && _rest != current['rest_interval_seconds'])
        'rest_interval_seconds': _rest,
      if (_bufferMultiplier != null &&
          _bufferMultiplier != current['buffer_multiplier'])
        'buffer_multiplier': _bufferMultiplier,
      if (_reminders != null &&
          _reminders!.join(',') !=
              (current['reminder_offsets'] as List?)?.join(','))
        'reminder_offsets': _reminders,
      if (_reminderStyle != null && _reminderStyle != current['reminder_style'])
        'reminder_style': _reminderStyle,
    };
  }

  Future<void> _askBeforeLeaving() async {
    if (_busy || ModalRoute.of(context)?.isCurrent != true) return;
    final save = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Bạn chưa lưu cài đặt'),
        content: const Text('Bạn muốn lưu thay đổi nhịp làm việc?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('Tiếp tục chỉnh'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Bỏ thay đổi'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Lưu'),
          ),
        ],
      ),
    );
    if (!mounted || _busy || save == null) return;
    if (save) {
      await _save();
    } else if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  Future<void> _save() async {
    final changes = _changes;
    if (_busy || changes.isEmpty) return;
    final revision = _effectiveRevision;
    if (revision == null) return;
    final payload = {
      'expected_preferences_revision': revision,
      'changes': {'preferences': changes},
    };
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await _api.postData(
        '/settings/change-requests',
        data: payload,
        idempotencyKey: ApiClient.newIdempotencyKey('settings_change'),
      );
      if (!mounted) return;
      _pendingChange = result;
      if (result['pending_proposal_id'] == null &&
          result['application_state'] != 'pending_review') {
        unawaited(
          PreSessionReminderSync.instance.sync(
            api: _api,
            offsetsSeconds: _reminders,
          ),
        );
      }
      await _load();
      if (!mounted) return;
      if (result['pending_proposal_id'] case final String proposalId) {
        await _reviewProposal(proposalId);
        return;
      }
      await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (context) => FocusReviewPage(
          title: 'Đã lưu cài đặt',
          children: [
            ReviewHeader(
              result['pending_proposal_id'] == null
                  ? 'Áp dụng từ phiên sau'
                  : 'Thay đổi đang chờ duyệt',
              'Phiên đang chạy tiếp tục theo cấu hình lúc bắt đầu.',
              expression: CatExpression.happy,
            ),
            PrimaryCta(
                label: 'Về cài đặt', onPressed: () => Navigator.pop(context)),
          ],
        ),
      ));
    } on ApiException catch (error) {
      if (mounted) await _handleCommandError(error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _handleCommandError(ApiException error) async {
    if (error.isActiveRunExists) {
      await _load();
      if (!mounted) return;
      setState(() {
        _error =
            'Đang có phiên tập trung hoạt động. Hãy hoàn tất check-in trước khi đổi lịch.';
      });
      return;
    }
    if (error.statusCode == 409) {
      _pendingChange = null;
      await _load();
      if (!mounted) return;
      setState(() {
        _error ??= 'Cài đặt đã thay đổi. Hãy kiểm tra lại trước khi lưu.';
      });
      return;
    }
    setState(() => _error = error.message);
  }

  Future<void> _cancelChange(String id, int revision) async {
    if (_busy) return;
    setState(() => _busy = true);
    final path = '/settings/change-requests/${Uri.encodeComponent(id)}/cancel';
    try {
      await _api.postData(
        path,
        data: {'expected_request_revision': revision},
        idempotencyKey: ApiClient.newIdempotencyKey('settings_cancel'),
      );
      _pendingChange = null;
      if (mounted) await _load();
    } on ApiException catch (error) {
      if (mounted) await _handleCommandError(error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _duration(int seconds) =>
      seconds % 60 == 0 ? '${seconds ~/ 60} phút' : '$seconds giây';

  Widget _stepperRow({
    required String label,
    required int seconds,
    required int minMinutes,
    required int maxMinutes,
    required int stepMinutes,
    required ValueChanged<int> onChanged,
  }) {
    final palette = context.melbel;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final textTheme = Theme.of(context).textTheme;
    final stepSeconds = stepMinutes * 60;
    final canDec = !_busy && seconds - stepSeconds >= minMinutes * 60;
    final canInc = !_busy && seconds + stepSeconds <= maxMinutes * 60;

    final pillBg =
        isDark ? const Color(0xFF4A3862) : const Color(0xFFE8D6FC);
    final activeStepFg =
        isDark ? palette.accentInk : const Color(0xFF8754C6);

    Widget stepBtn({
      required IconData icon,
      required String tooltip,
      required VoidCallback? onTap,
    }) =>
        Tooltip(
          message: tooltip,
          child: Semantics(
            button: true,
            label: tooltip,
            excludeSemantics: true,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onTap,
              child: SizedBox(
                width: 44,
                height: 44,
                child: Center(
                  child: Material(
                    type: MaterialType.transparency,
                    shape: const CircleBorder(),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      customBorder: const CircleBorder(),
                      onTap: onTap,
                      child: SizedBox(
                        width: 36,
                        height: 36,
                        child: Center(
                          child: Icon(
                            icon,
                            size: 19,
                            color: onTap == null
                                ? palette.onSurfaceVariant.withValues(alpha: 0.4)
                                : activeStepFg,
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

    final controls = DecoratedBox(
      decoration: BoxDecoration(
        color: pillBg,
        borderRadius: BorderRadius.circular(25),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 43),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            stepBtn(
              icon: Icons.remove_rounded,
              tooltip: 'Giảm $label',
              onTap: canDec ? () => onChanged(seconds - stepSeconds) : null,
            ),
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 68),
              child: Text(
                _duration(seconds),
                textAlign: TextAlign.center,
                style: textTheme.titleSmall?.copyWith(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: palette.onSurface,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
            stepBtn(
              icon: Icons.add_rounded,
              tooltip: 'Tăng $label',
              onTap: canInc ? () => onChanged(seconds + stepSeconds) : null,
            ),
          ],
        ),
      ),
    );
    final title = Text(
      label,
      style: textTheme.titleMedium?.copyWith(
        fontSize: 18,
        fontWeight: FontWeight.w700,
        color: palette.onSurface,
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 7),
      child: LayoutBuilder(builder: (context, constraints) {
        if (constraints.maxWidth < 270 ||
            MediaQuery.textScalerOf(context).scale(16) > 22) {
          return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                title,
                const SizedBox(height: 8),
                controls,
              ]);
        }
        return Row(children: [
          Expanded(child: title),
          const SizedBox(width: 8),
          controls,
        ]);
      }),
    );
  }

  String _suggestionTitle(Object? kind) => switch (kind) {
        'buffer_multiplier' => 'Thêm thời gian dự phòng',
        'reminder_offset' || 'reminder_offsets' => 'Điều chỉnh mốc nhắc',
        _ => 'Gợi ý nhịp học',
      };

  String _suggestionValue(Object? value) {
    if (value is List) {
      return value
          .whereType<int>()
          .map((seconds) => '${seconds ~/ 60} phút')
          .join(', ');
    }
    if (value is num) {
      final pct = ((value - 1) * 100).round();
      if (pct >= 0 && value >= 1 && value <= 2.5) {
        return '$pct%';
      }
    }
    return '×$value';
  }

  @override
  Widget build(BuildContext context) {
    final streak = StreakProvider.maybeOf(context);
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final pendingProposalId = _preferences?['pending_proposal_id'] as String?;
    final inMemoryChange = pendingProposalId != null &&
            pendingProposalId == _pendingChange?['pending_proposal_id']
        ? _pendingChange
        : null;
    final pendingRequestId =
        (_preferences?['pending_change_request_id'] as String?) ??
            inMemoryChange?['change_request_id'] as String?;
    final pendingRequestRevision =
        (_preferences?['pending_change_request_revision'] as num?)?.toInt() ??
            (inMemoryChange?['request_revision'] as num?)?.toInt();
    final hasPendingBanner =
        pendingProposalId != null || pendingRequestId != null;

    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 2.0;
    final bodyInsets = MelbelLayout.pageInsets(context, top: 8, bottom: 32);
    final dirty = _preferences != null && _changes.isNotEmpty;
    final page = MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: const MelbelAppBar(
          title: 'Cài đặt',
          showBack: true,
          showAccountAction: false,
          showTitleRays: false,
        ),
        bottomNavigationBar: dirty
            ? SafeArea(
                top: false,
                child: Padding(
                  padding: MelbelLayout.pageInsets(context, top: 8, bottom: 10),
                  child: PrimaryCta(
                    label: 'Lưu cài đặt',
                    icon: Icons.check_rounded,
                    onPressed: _busy ? null : _save,
                  ),
                ),
              )
            : null,
        body: SafeArea(
          child: ListView(
            padding: EdgeInsets.zero,
            children: [
              MelbelWaveHeroBand(
                height: 108,
                showSparkles: true,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(
                        child: Semantics(
                          header: true,
                          child: Text(
                            'Nhịp làm việc',
                            style: textTheme.headlineSmall?.copyWith(
                              fontSize: 25,
                              height: 1.15,
                              fontWeight: FontWeight.w700,
                              color: MelbelCalmSurface.ink(isDark),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      SizedBox(
                        width: 139,
                        height: 84,
                        child: ExcludeSemantics(
                          child: Image.asset(
                            MelbelAssets.clockAndCat,
                            fit: BoxFit.contain,
                            filterQuality: FilterQuality.medium,
                            gaplessPlayback: true,
                            cacheWidth: (139 * dpr).round().clamp(160, 720),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: bodyInsets,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
        if (_busy && _preferences == null) ...[
          const MelbelLoadingSkeleton(
            cardCount: 3,
            caption: 'Đang tải cài đặt của bạn...',
          ),
          const SizedBox(height: 10),
        ] else if (_busy) ...[
          const ClipRRect(
            borderRadius: BorderRadius.all(Radius.circular(99)),
            child: LinearProgressIndicator(minHeight: 4),
          ),
          const SizedBox(height: 10),
        ],
        if (_error != null) ...[
          MelbelCard(
            tone: MelbelCardTone.amber,
            elevated: false,
            flatSpecShadow: false,
            borderRadius: MelbelMetrics.miniCardRadius,
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                Icon(Icons.info_outline_rounded,
                    size: 18, color: palette.amberInk),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _error!,
                    style: textTheme.bodySmall?.copyWith(
                      color: palette.onAmberSoft,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
        ],
        if (_preferences == null && !_busy) ...[
          SecondaryCta(
            label: 'Tải lại cài đặt',
            icon: Icons.refresh_rounded,
            onPressed: _load,
          ),
          const SizedBox(height: 10),
        ],
        if (_preferences != null) ...[
          if (hasPendingBanner) ...[
            MelbelCard(
              tone: MelbelCardTone.amber,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Eyebrow('Bạn đang có thay đổi lịch chờ duyệt',
                      color: palette.amberInk),
                  const SizedBox(height: 6),
                  Text(
                    'Ảnh hưởng tới lịch tương lai.',
                    style: textTheme.bodySmall?.copyWith(
                      color: palette.onAmberSoft,
                    ),
                  ),
                  if (pendingProposalId != null) ...[
                    const SizedBox(height: 8),
                    SecondaryCta(
                      label: 'Xem thay đổi chờ duyệt',
                      icon: Icons.event_repeat_rounded,
                      onPressed: _busy
                          ? null
                          : () => _reviewProposal(pendingProposalId),
                    ),
                  ],
                  if (pendingRequestId != null &&
                      pendingRequestRevision != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: TextButton(
                        onPressed: _busy
                            ? null
                            : () => _cancelChange(
                                pendingRequestId, pendingRequestRevision),
                        child: const Text('Hủy yêu cầu đổi cài đặt'),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 10),
          ],
          if (_suggestionError != null) ...[
            MelbelCard(
              tone: MelbelCardTone.muted,
              elevated: false,
              flatSpecShadow: false,
              borderRadius: MelbelMetrics.miniCardRadius,
              padding: const EdgeInsets.all(12),
              child: Text(
                _suggestionError!,
                style: textTheme.bodySmall?.copyWith(
                  color: palette.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(height: 10),
          ],
          if (_suggestion case final suggestion?) ...[
            Stack(
              clipBehavior: Clip.none,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 20),
                  child: MelbelCard(
                    tone: MelbelCardTone.amber,
                    elevated: false,
                    flatSpecShadow: false,
                    borderRadius: 20,
                    padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const MelbelStatusPill(
                          label: 'Gợi ý cho phiên sau',
                          icon: Icons.auto_awesome_outlined,
                          tone: MelbelCardTone.neutral,
                        ),
                        const SizedBox(height: 6),
                        Text(
                          _suggestionTitle(suggestion['kind']),
                          style: textTheme.titleMedium?.copyWith(
                            color: palette.onAmberSoft,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'Đề xuất: ${_suggestionValue(suggestion['current_value'])} → ${_suggestionValue(suggestion['suggested_value'])}',
                          style: textTheme.titleSmall?.copyWith(
                            color: palette.amberInk,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        if (suggestion['reason'] case final String reason) ...[
                          const SizedBox(height: 4),
                          Text(
                            reason,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.bodySmall?.copyWith(
                              color:
                                  palette.onAmberSoft.withValues(alpha: 0.88),
                            ),
                          ),
                        ],
                        if (pendingProposalId != null &&
                            suggestion['status'] == 'pending') ...[
                          const SizedBox(height: 6),
                          Text(
                            'Đang chờ duyệt lịch ở mục trên.',
                            style: textTheme.bodySmall?.copyWith(
                              color:
                                  palette.onAmberSoft.withValues(alpha: 0.85),
                            ),
                          ),
                        ],
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            FilledButton.icon(
                              onPressed:
                                  _busy ? null : () => _respond('accept'),
                              icon: const Icon(Icons.play_arrow_rounded,
                                  size: 16),
                              label: const Text('Áp dụng'),
                            ),
                            if (suggestion['suggested_value']
                                case final Object value)
                              OutlinedButton(
                                style: OutlinedButton.styleFrom(
                                  backgroundColor:
                                      isDark ? palette.surface : Colors.white,
                                ),
                                onPressed:
                                    _busy ? null : () => _editSuggestion(value),
                                child: const Text('Tùy chỉnh'),
                              ),
                            TextButton(
                              onPressed: _busy ? null : _rejectSuggestion,
                              child: const Text('Bỏ qua'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
                const Positioned(
                  top: 0,
                  right: 16,
                  child: MelbelMascot(
                    pose: MelbelPose.peeking,
                    width: 68,
                    height: 46,
                    showBackdrop: false,
                    interactive: false,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
          ],
          MelbelSectionHeader(
            'Nhịp phiên',
            leading: Icon(
              Icons.timer_outlined,
              size: 22,
              color: isDark ? palette.amberInk : const Color(0xFF8A650A),
            ),
            padding: const EdgeInsets.fromLTRB(4, 2, 4, 8),
          ),
          const MelbelFlatDivider(),
          _stepperRow(
            label: 'Tập trung',
            seconds: _work ?? 1500,
            minMinutes: 10,
            maxMinutes: 60,
            stepMinutes: 5,
            onChanged: (value) => setState(() => _work = value),
          ),
          const MelbelFlatDivider(),
          _stepperRow(
            label: 'Nghỉ ngắn',
            seconds: _rest ?? 300,
            minMinutes: 0,
            maxMinutes: 20,
            stepMinutes: 5,
            onChanged: (value) => setState(() => _rest = value),
          ),
          const MelbelFlatDivider(),
          MelbelDisclosure(
            title: 'Nhắc nhở',
            icon: Icons.notifications_none_rounded,
            boxed: false,
            initiallyExpanded: false,
            summary: _reminders == null || _reminders!.isEmpty
                ? null
                : _reminders!.map((seconds) => _duration(seconds)).join(' · '),
            children: [
              Text('Giọng nhắc', style: textTheme.titleSmall),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final entry in const {
                    'gentle': 'Nhẹ nhàng',
                    'upbeat': 'Tươi vui',
                    'encouraging': 'Khích lệ',
                  }.entries)
                    ChoiceChip(
                      label: Text(entry.value),
                      selected: _reminderStyle == entry.key,
                      onSelected: _busy
                          ? null
                          : (_) => setState(() => _reminderStyle = entry.key),
                    ),
                ],
              ),
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Divider(),
              ),
              Text('Nhắc trước', style: textTheme.titleSmall),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final entry in const {
                    '5 phút': [300],
                    '10 và 5 phút': [600, 300],
                    '15, 10 và 5 phút': [900, 600, 300],
                  }.entries)
                    ChoiceChip(
                      label: Text(entry.key),
                      selected: _reminders?.join(',') == entry.value.join(','),
                      onSelected: _busy
                          ? null
                          : (_) => setState(() => _reminders = entry.value),
                    ),
                ],
              ),
            ],
          ),
          if (_bufferMultiplier case final buffer?) ...[
            const MelbelFlatDivider(),
            Material(
              type: MaterialType.transparency,
              borderRadius: BorderRadius.circular(14),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                borderRadius: BorderRadius.circular(14),
                onTap: _busy ? null : () => _editBuffer(buffer),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 14,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.schedule_outlined,
                        size: 22,
                        color: isDark
                            ? palette.accentInk
                            : const Color(0xFF8754C6),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          'Thời gian đệm',
                          style: textTheme.titleSmall?.copyWith(
                            fontSize: 17.5,
                            fontWeight: FontWeight.w700,
                            color: palette.onSurface,
                          ),
                        ),
                      ),
                      Text(
                        '${((buffer - 1) * 100).round()}%',
                        style: textTheme.titleSmall?.copyWith(
                          fontSize: 17.5,
                          fontWeight: FontWeight.w700,
                          color: palette.onSurface,
                          fontFeatures: const [
                            FontFeature.tabularFigures(),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Icon(
                        Icons.chevron_right_rounded,
                        color: palette.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
          const MelbelFlatDivider(),
        ],
        if (streak != null) ...[
          SwitchListTile.adaptive(
            contentPadding: const EdgeInsets.symmetric(horizontal: 4),
            activeThumbColor: Colors.white,
            activeTrackColor:
                isDark ? palette.sage : const Color(0xFF8754C6),
            title: Text(
              'Thẻ nhịp tập trung ở Trang chủ',
              style: textTheme.titleSmall?.copyWith(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: palette.onSurface,
              ),
            ),
            subtitle: Text(
              streak.isUnlocked
                  ? 'Hiện chuỗi ${streak.effectiveDisplayStreak} ngày trên Trang chủ'
                  : 'Hiện tiến độ ${streak.effectiveDisplayStreak.clamp(0, StreakProvider.unlockDays - 1)}/${StreakProvider.unlockDays} ngày trên Trang chủ',
              style: textTheme.bodySmall?.copyWith(
                color: palette.onSurfaceVariant,
              ),
            ),
            value: !streak.introDismissed,
            onChanged: (show) =>
                show ? streak.restoreIntro() : streak.dismissIntro(),
          ),
          const MelbelFlatDivider(),
        ],
        const SizedBox(height: 6),
        _buildPermissionsSection(palette, textTheme),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    return PopScope(
      canPop: !dirty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && dirty) unawaited(_askBeforeLeaving());
      },
      child: page,
    );
  }

  Future<void> _requestMicPermission() async {
    final recorder = AudioRecorder();
    try {
      final granted = await recorder.hasPermission();
      if (!granted) {
        await OnDeviceSpeechService().requestAndroidPermission();
      }
    } finally {
      try {
        await recorder.dispose();
      } catch (_) {}
    }
  }

  Widget _buildPermissionsSection(
    MelbelPalette palette,
    TextTheme textTheme,
  ) {
    final rows = [
      (
        icon: Icons.mic_none_rounded,
        title: 'Micro',
        subtitle: 'Ghi âm nhập việc',
        granted: _micGranted,
        onTap: () => _requestDevicePermission(_requestMicPermission),
      ),
      (
        icon: Icons.notifications_active_outlined,
        title: 'Thông báo',
        subtitle: 'Nhắc trước phiên',
        granted: _notifGranted,
        onTap: () => _requestDevicePermission(
          AlarmService.instance.requestNotificationPermission,
        ),
      ),
      (
        icon: Icons.do_not_disturb_on_outlined,
        title: 'Không làm phiền',
        subtitle: 'Ẩn thông báo khi học',
        granted: _dndGranted,
        onTap: () => _requestDevicePermission(() async {
          DndService.instance.openPermissionSettings();
        }),
      ),
      (
        icon: Icons.alarm_on_outlined,
        title: 'Báo thức chính xác',
        subtitle: 'Báo đúng giờ hết phiên',
        granted: _exactAlarmGranted,
        onTap: () => _requestDevicePermission(
          AlarmService.instance.requestExactAlarmPermission,
        ),
      ),
      (
        icon: Icons.phonelink_lock_outlined,
        title: 'Màn hình khóa',
        subtitle: 'Hiện đếm giờ màn khóa',
        granted: _fullScreenGranted,
        onTap: () => _requestDevicePermission(
          AlarmService.instance.requestFullScreenIntentPermission,
        ),
      ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const MelbelSectionHeader(
          'Quyền thiết bị',
          icon: Icons.verified_user_outlined,
          padding: EdgeInsets.fromLTRB(2, 0, 2, 8),
        ),
        Container(
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(
                color: MelbelCalmSurface.hairline(
                  Theme.of(context).brightness == Brightness.dark,
                ),
                width: 1,
              ),
              bottom: BorderSide(
                color: MelbelCalmSurface.hairline(
                  Theme.of(context).brightness == Brightness.dark,
                ),
                width: 1,
              ),
            ),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
          child: kIsWeb || !_isAndroid
              ? Row(
                  children: [
                    Icon(
                      Icons.phone_android_rounded,
                      size: 18,
                      color: palette.accentInk,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'Chỉ dùng trên ứng dụng Android.',
                        style: textTheme.bodySmall?.copyWith(
                          color: palette.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                )
              : Column(
                  children: [
                    for (var i = 0; i < rows.length; i++) ...[
                      if (i > 0) const MelbelFlatDivider(indent: 32),
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: Row(
                          children: [
                            Icon(
                              rows[i].icon,
                              size: 20,
                              color: palette.accentInk,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    rows[i].title,
                                    style: textTheme.titleSmall?.copyWith(
                                      fontWeight: FontWeight.w700,
                                      color: palette.onSurface,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    rows[i].subtitle,
                                    style: textTheme.bodySmall?.copyWith(
                                      color: palette.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            MelbelStatusPill(
                              label: rows[i].granted == true
                                  ? 'Đã bật'
                                  : 'Chưa bật',
                              tone: rows[i].granted == true
                                  ? MelbelCardTone.sage
                                  : MelbelCardTone.amber,
                            ),
                            if (rows[i].granted != true) ...[
                              const SizedBox(width: 6),
                              TextButton(
                                style: TextButton.styleFrom(
                                  minimumSize: const Size(48, 38),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                  ),
                                ),
                                onPressed: rows[i].onTap,
                                child: const Text('Bật'),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                    const MelbelFlatDivider(indent: 32),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        'Khóa chặt màn hình trong phiên (Ghim ứng dụng)',
                        style: textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: palette.onSurface,
                        ),
                      ),
                      subtitle: Text(
                        'Giữ bạn trong app khi phiên đang chạy. Android sẽ hỏi "Ghim ứng dụng?" ở lần đầu. Bạn luôn thoát được bằng cách giữ Back + Overview.',
                        style: textTheme.bodySmall?.copyWith(
                          color: palette.onSurfaceVariant,
                        ),
                      ),
                      value: _focusPinningEnabled,
                      onChanged: (enabled) async {
                        setState(() => _focusPinningEnabled = enabled);
                        await LockScreenService.instance
                            .setPinningEnabled(enabled);
                      },
                    ),
                  ],
                ),
        ),
      ],
    );
  }
}
