import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/theme.dart';
import '../core/responsive_layout.dart';
import '../core/api_client.dart';
import '../providers/theme_provider.dart';
import '../services/alarm_service.dart';
import '../services/auth_service.dart';
import '../services/pre_session_reminder_sync.dart';
import '../widgets/google_login_button.dart';
import '../services/dnd_service.dart';
import '../widgets/melbel_ui.dart';

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  static const String _whisper = 'Chia nhỏ công việc và bắt đầu từng bước.';

  @override
  Widget build(BuildContext context) {
    final auth = context.watch<AuthService>();
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;

    return MelbelPageBackdrop(
      showTopCloud: true,
      showBottomClouds: true,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          child: CustomScrollView(
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(28, 24, 28, 28),
                sliver: SliverFillRemaining(
                  hasScrollBody: false,
                  child: Column(
                    children: [
                      Align(
                        alignment: Alignment.topRight,
                        child: MelbelThemeTogglePill(
                          isDark:
                              Theme.of(context).brightness == Brightness.dark,
                          onToggle: () {
                            final isDark =
                                Theme.of(context).brightness == Brightness.dark;
                            try {
                              context.read<ThemeProvider>().setAppearance(
                                    isDark ? 'light' : 'dark',
                                  );
                            } on ProviderNotFoundException {
                              MelbelColors.isDark = !isDark;
                            }
                          },
                        ),
                      ),
                      const Spacer(),
                      const MelbelEntrance(
                        child: MelbelMascot(
                          width: 108,
                          height: 96,
                          showBackdrop: false,
                        ),
                      ),
                      const SizedBox(height: 12),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 320),
                        child: const MelbelChatBubble(
                          tail: MelbelBubbleTail.top,
                          centered: true,
                          senderLabel: 'Melbel',
                          badge: 'Trợ lý VA',
                          message: _whisper,
                          tone: MelbelCardTone.amber,
                        ),
                      ),
                      const SizedBox(height: 22),
                      Text(
                        'ProPlan VA',
                        style: textTheme.headlineMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.5,
                          color: palette.onSurface,
                        ),
                      ),
                      const Spacer(flex: 2),
                      const GoogleLoginButton(),
                      if (auth.error != null) ...[
                        const SizedBox(height: 12),
                        MelbelCard(
                          tone: MelbelCardTone.amber,
                          elevated: false,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 10,
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                Icons.info_outline_rounded,
                                size: 18,
                                color: palette.amberInk,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  auth.error!,
                                  textAlign: TextAlign.start,
                                  style: textTheme.bodySmall?.copyWith(
                                    color: palette.amberInk,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// D-04–D-10. Nhịp làm việc và mốc nhắc được lưu qua change request.
class SetupFlowScreen extends StatefulWidget {
  const SetupFlowScreen({super.key});

  @override
  State<SetupFlowScreen> createState() => _SetupFlowScreenState();
}

class _SetupFlowScreenState extends State<SetupFlowScreen>
    with WidgetsBindingObserver {
  int _step = 0;
  String _appearance = 'light';
  int _focusMinutes = 25;
  int _breakMinutes = 5;
  String _reminderFrequency = 'Vừa';
  String _reminderStyle = 'Nhẹ nhàng';
  bool _microTask = true;
  bool _voiceReadout = true;
  bool _breakReminder = true;
  bool _requestingPermission = false;
  bool _savingPreferences = false;
  bool _loadingPreferences = true;
  bool _preferencesLoaded = false;
  String? _preferencesError;
  Map<String, dynamic>? _serverPreferences;
  final _api = ApiClient();
  bool _waitingForDndSettings = false;
  bool _saveFailedOnce = false;

  bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _appearance = context.read<ThemeProvider>().appearance;
    unawaited(_restoreSetup());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !_waitingForDndSettings) return;
    _waitingForDndSettings = false;
    if (_step == 4) _handlePermission(checkDndOnly: true);
  }

  /// Báo thức chính xác là bắt buộc để qua bước; quyền hiện toàn màn hình khi
  /// máy khóa (Android 14+) là phụ — thiếu thì chuông vẫn kêu dạng heads-up.
  Future<bool> _requestAlarmPermissions() async {
    final exactOk = await AlarmService.instance.requestExactAlarmPermission();
    if (exactOk) {
      try {
        await AlarmService.instance.requestFullScreenIntentPermission();
      } catch (_) {}
    }
    return exactOk;
  }

  Future<void> _handlePermission({bool checkDndOnly = false}) async {
    final step = _step;
    if (step == 3 && !_isAndroid) {
      _openHome();
      return;
    }
    if (step < 4 || !_isAndroid) {
      _next();
      return;
    }
    if (_requestingPermission) return;

    setState(() => _requestingPermission = true);
    try {
      final granted = switch (step) {
        4 => await DndService.instance.hasPermission,
        5 => await _requestAlarmPermissions(),
        _ => await AlarmService.instance.requestNotificationPermission(),
      };
      if (!mounted || _step != step) return;
      if (granted) {
        _next();
      } else if (step == 4 && !checkDndOnly) {
        _waitingForDndSettings = true;
        DndService.instance.openPermissionSettings();
      } else {
        _showPermissionMessage('Chưa cấp quyền. Bạn có thể chọn Để sau.');
      }
    } catch (_) {
      if (mounted && _step == step) {
        _showPermissionMessage('Chưa mở được quyền. Bạn có thể chọn Để sau.');
      }
    } finally {
      if (mounted) setState(() => _requestingPermission = false);
    }
  }

  void _showPermissionMessage(String message) {
    showMelbelSnackBar(context, message);
  }

  Future<void> _selectAppearance(String value) async {
    setState(() => _appearance = value);
    await context.read<ThemeProvider>().setAppearance(value);
    _persistProgress();
  }

  AuthService? _maybeAuth() {
    try {
      return Provider.of<AuthService>(context, listen: false);
    } catch (_) {
      return null;
    }
  }

  Future<void> _restoreSetup() async {
    final auth = _maybeAuth();
    if (auth == null) {
      if (mounted) setState(() => _loadingPreferences = false);
      return;
    }
    final savedProgress = await auth.loadOnboardingProgress();
    try {
      final preferences = await _api.getData('/preferences');
      if (!mounted) return;
      _serverPreferences = preferences;
      if (savedProgress == null) {
        final work = preferences['work_interval_seconds'];
        final rest = preferences['rest_interval_seconds'];
        if (work is num && work > 0) _focusMinutes = (work / 60).round();
        if (rest is num && rest >= 0) _breakMinutes = (rest / 60).round();
        final offsets = preferences['reminder_offsets'];
        if (offsets is List) {
          _reminderFrequency = offsets.length <= 1
              ? 'Ít'
              : offsets.length >= 3
                  ? 'Nhiều'
                  : 'Vừa';
        }
        final microTask = preferences['micro_task_seconds'];
        if (microTask is num) _microTask = microTask > 0;
        if (preferences['reminder_style'] == 'encouraging') {
          _reminderStyle = 'Khích lệ';
        } else if (preferences['reminder_style'] == 'upbeat') {
          _reminderStyle = 'Tươi vui';
        } else if (preferences['reminder_style'] == 'gentle') {
          _reminderStyle = 'Nhẹ nhàng';
        }
      }
      _preferencesLoaded = true;
      _preferencesError = null;
    } on ApiException catch (error) {
      _preferencesError = error.message;
    } catch (_) {
      _preferencesError = 'Chưa tải được cài đặt đã lưu.';
    }

    if (!mounted) return;
    if (savedProgress != null) {
      final step = savedProgress['step'];
      final focus = savedProgress['focus_minutes'];
      final rest = savedProgress['break_minutes'];
      if (step is num) _step = step.toInt().clamp(0, 6).toInt();
      if (focus is num) _focusMinutes = focus.toInt();
      if (rest is num) _breakMinutes = rest.toInt();
      if (savedProgress['appearance'] is String) {
        _appearance = savedProgress['appearance'] as String;
      }
      if (savedProgress['reminder_frequency'] is String) {
        _reminderFrequency = savedProgress['reminder_frequency'] as String;
      }
      if (savedProgress['reminder_style'] is String) {
        final rawStyle = savedProgress['reminder_style'] as String;
        _reminderStyle = switch (rawStyle) {
          'Khích lệ' || 'Nhắc khích lệ' || 'encouraging' => 'Khích lệ',
          'Tươi vui' || 'upbeat' => 'Tươi vui',
          _ => 'Nhẹ nhàng',
        };
      }
      _microTask = savedProgress['micro_task'] as bool? ?? _microTask;
      _voiceReadout = savedProgress['voice_readout'] as bool? ?? _voiceReadout;
      _breakReminder =
          savedProgress['break_reminder'] as bool? ?? _breakReminder;
      if (_appearance != context.read<ThemeProvider>().appearance) {
        await context.read<ThemeProvider>().setAppearance(_appearance);
      }
    }
    if (!mounted) return;
    setState(() => _loadingPreferences = false);
  }

  void _persistProgress() {
    final auth = _maybeAuth();
    if (auth == null) return;
    unawaited(auth.saveOnboardingProgress({
      'step': _step,
      'appearance': _appearance,
      'focus_minutes': _focusMinutes,
      'break_minutes': _breakMinutes,
      'reminder_frequency': _reminderFrequency,
      'reminder_style': _reminderStyle,
      'micro_task': _microTask,
      'voice_readout': _voiceReadout,
      'break_reminder': _breakReminder,
    }));
  }

  static const _permissionTitles = [
    'Không làm phiền',
    'Báo thức chính xác',
    'Thông báo nhắc nhở',
  ];
  static const _permissionSubtitles = [
    'Ẩn thông báo khi làm việc.',
    'Báo giờ khi hết phiên.',
    'Nhắc việc theo lịch của bạn.',
  ];
  static const _permissionIcons = [
    Icons.nightlight_outlined,
    Icons.alarm_outlined,
    Icons.notifications_none_outlined,
  ];

  void _next() {
    if (_step < 6) {
      setState(() => _step++);
      _persistProgress();
    } else {
      unawaited(_openHome());
    }
  }

  void _back() {
    if (_step == 0) {
      Navigator.maybePop(context);
    } else {
      setState(() => _step--);
      _persistProgress();
    }
  }

  Future<void> _openHome() async {
    if (_savingPreferences || _loadingPreferences) return;
    final auth = _maybeAuth();
    setState(() => _savingPreferences = true);
    try {
      if (!_preferencesLoaded || _serverPreferences == null) {
        await _restoreSetup();
      }
      if (!mounted || !_preferencesLoaded || _serverPreferences == null) {
        if (mounted) {
          setState(() => _saveFailedOnce = true);
          _showPermissionMessage(
              'Chưa tải được cài đặt đã lưu. Hãy thử tải lại hoặc vào trang chủ trước.');
        }
        return;
      }
      final preferences = _serverPreferences!;
      final revision =
          preferences['effective_revision'] ?? preferences['revision'];
      final offsets = switch (_reminderFrequency) {
        'Ít' => [300],
        'Nhiều' => [900, 600, 300],
        _ => [600, 300],
      };
      final preferenceChanges = <String, dynamic>{};
      if (preferences['work_interval_seconds'] != _focusMinutes * 60) {
        preferenceChanges['work_interval_seconds'] = _focusMinutes * 60;
      }
      if (preferences['rest_interval_seconds'] != _breakMinutes * 60) {
        preferenceChanges['rest_interval_seconds'] = _breakMinutes * 60;
      }
      final currentOffsets = preferences['reminder_offsets'];
      if (currentOffsets is! List || !listEquals(currentOffsets, offsets)) {
        preferenceChanges['reminder_offsets'] = offsets;
      }
      final desiredStyle = switch (_reminderStyle) {
        'Khích lệ' || 'Nhắc khích lệ' => 'encouraging',
        'Tươi vui' => 'upbeat',
        _ => 'gentle',
      };
      if (preferences['reminder_style'] != desiredStyle) {
        preferenceChanges['reminder_style'] = desiredStyle;
      }
      if (preferenceChanges.isNotEmpty) {
        final payload = {
          'expected_preferences_revision': revision,
          'changes': {'preferences': preferenceChanges},
        };
        await _api.postData(
          '/settings/change-requests',
          data: payload,
          idempotencyKey: ApiClient.newIdempotencyKey('onboarding_preferences'),
        );
      }
      await auth?.completeOnboarding();
      unawaited(
        PreSessionReminderSync.instance.sync(
          api: _api,
          offsetsSeconds: offsets,
        ),
      );
    } on ApiException catch (error) {
      if (error.code == 'REVISION_CONFLICT') unawaited(_restoreSetup());
      if (mounted) {
        setState(() => _saveFailedOnce = true);
        _showPermissionMessage(
            'Chưa lưu thiết lập (${error.message}). Bạn vẫn có thể vào trang chủ trước.');
      }
      return;
    } finally {
      if (mounted) setState(() => _savingPreferences = false);
    }
    if (!mounted) return;
    Navigator.of(context).pushNamedAndRemoveUntil('/home', (_) => false);
  }

  Future<void> _skipSaveAndEnterHome() async {
    if (_savingPreferences) return;
    setState(() => _savingPreferences = true);
    try {
      await _maybeAuth()?.completeOnboarding();
    } finally {
      if (mounted) setState(() => _savingPreferences = false);
    }
    if (!mounted) return;
    Navigator.of(context).pushNamedAndRemoveUntil('/home', (_) => false);
  }

  String get _title => switch (_step) {
        0 => 'Giao diện',
        1 => 'Nhịp làm việc',
        2 => 'Nhắc nhở',
        3 => 'Hướng dẫn lần đầu',
        4 => 'Không làm phiền',
        5 => 'Báo thức chính xác',
        _ => 'Thông báo nhắc nhở',
      };

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final totalBars = _step < 4 ? 4 : 3;
    final activeBars = _step < 4 ? _step + 1 : _step - 3;

    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: MelbelAppBar(
          title: _title,
          showBack: true,
          showThemePill: _step != 0,
          showGlobalActions: false,
          showTitleRays: false,
          onBack: _requestingPermission ? () {} : _back,
          trailingAction: _step < 4
              ? TextButton(
                  onPressed: _savingPreferences || _loadingPreferences
                      ? null
                      : _openHome,
                  child: const Text('Dùng mặc định'),
                )
              : null,
        ),
        body: Column(
          children: [
            if (_loadingPreferences)
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: const LinearProgressIndicator(minHeight: 5),
                ),
              ),
            if (!_loadingPreferences && !_preferencesLoaded)
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 10, 24, 0),
                child: MelbelCard(
                  borderRadius: MelbelMetrics.cardRadius,
                  tone: MelbelCardTone.amber,
                  elevated: false,
                  flatSpecShadow: false,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 4,
                  ),
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      Icons.cloud_off_outlined,
                      color: palette.amberInk,
                    ),
                    title: const Text('Chưa tải được cài đặt đã lưu'),
                    subtitle: Text(
                      _preferencesError ??
                          'Tải lại để giữ nguyên thiết lập tài khoản.',
                    ),
                    trailing: TextButton(
                      onPressed: _savingPreferences
                          ? null
                          : () => unawaited(_restoreSetup()),
                      child: const Text('Thử lại'),
                    ),
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: Theme.of(context).brightness == Brightness.dark
                          ? const Color(0xFF4C3566)
                          : const Color(0xFFE3D0FA),
                      borderRadius: BorderRadius.circular(999),
                      border: MediaQuery.highContrastOf(context)
                          ? Border.all(
                              color: palette.controlOutline,
                              width: 1.5,
                            )
                          : null,
                    ),
                    child: Text(
                      _step < 4
                          ? 'Thiết lập · Bước ${_step + 1}/4'
                          : 'Quyền Android · Bước ${_step - 3}/3',
                      style: theme.textTheme.labelLarge?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: palette.accentInk,
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  MelbelStepProgressBar(
                    totalSteps: totalBars,
                    currentStep: activeBars,
                  ),
                ],
              ),
            ),
            Expanded(
              child: AnimatedSwitcher(
                duration: reducedMotion
                    ? Duration.zero
                    : const Duration(milliseconds: 140),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInExpo,
                layoutBuilder: (currentChild, previousChildren) => Stack(
                  alignment: Alignment.topCenter,
                  children: [
                    ...previousChildren,
                    if (currentChild != null) currentChild,
                  ],
                ),
                transitionBuilder: (child, animation) {
                  if (reducedMotion) return child;
                  return FadeTransition(
                    opacity: animation,
                    child: SlideTransition(
                      position: Tween<Offset>(
                        begin: const Offset(0.03, 0),
                        end: Offset.zero,
                      ).animate(animation),
                      child: child,
                    ),
                  );
                },
                child: SingleChildScrollView(
                  key: ValueKey(_step),
                  padding: const EdgeInsets.fromLTRB(24, 20, 24, 20),
                  child: switch (_step) {
                    0 => _appearanceStep(context),
                    1 => _durationStep(context),
                    2 => _reminderStep(context),
                    3 => _guideStep(context),
                    _ => _permissionStep(context, _step - 4),
                  },
                ),
              ),
            ),
            SafeArea(
              top: false,
              minimum: const EdgeInsets.fromLTRB(24, 0, 24, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  PrimaryCta(
                    label: switch (_step) {
                      0 => 'Chọn nhịp làm việc',
                      1 => 'Chọn cách nhắc',
                      2 => 'Xem hướng dẫn',
                      3 => _isAndroid ? 'Thiết lập quyền' : 'Vào trang chủ',
                      4 => 'Cho phép Không làm phiền',
                      5 => 'Cho phép báo thức',
                      _ => 'Cho phép thông báo',
                    },
                    onPressed: _requestingPermission || _savingPreferences
                        ? null
                        : () => _handlePermission(),
                  ),
                  if (_step == 0) ...[
                    const SizedBox(height: 6),
                    Text(
                      'Bạn có thể đổi sau.',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: palette.onSurfaceVariant,
                      ),
                    ),
                  ],
                  if ((_step == 3 && _isAndroid) || _step >= 4)
                    TextButton(
                      onPressed: _requestingPermission || _savingPreferences
                          ? null
                          : _step == 3
                              ? _openHome
                              : _next,
                      child: Text(_step == 3 ? 'Vào trang chủ' : 'Để sau'),
                    ),
                  if (_saveFailedOnce && (_step == 3 || _step >= 6))
                    TextButton(
                      onPressed:
                          _savingPreferences ? null : _skipSaveAndEnterHome,
                      child: const Text('Vào trang chủ không cần lưu'),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _appearanceStep(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);

    Widget buildOptionRow({
      required IconData icon,
      required String title,
      String? subtitle,
      required bool selected,
      required VoidCallback onTap,
    }) =>
        Semantics(
          checked: selected,
          inMutuallyExclusiveGroup: true,
          child: Material(
            color: selected
                ? (isDark ? palette.selectedSurface : palette.sageSoft)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(14),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              borderRadius: BorderRadius.circular(14),
              onTap: onTap,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 14,
                ),
                child: Row(
                  children: [
                    Icon(
                      icon,
                      size: 21,
                      color: selected
                          ? palette.accentInk
                          : palette.onSurfaceVariant,
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                              color: palette.onSurface,
                            ),
                          ),
                          if (subtitle != null) ...[
                            const SizedBox(height: 1),
                            Text(
                              subtitle,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: palette.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      width: 22,
                      height: 22,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                          color:
                              selected ? palette.sage : palette.controlOutline,
                          width: selected ? 2 : 1.5,
                        ),
                      ),
                      alignment: Alignment.center,
                      child: selected
                          ? Container(
                              width: 11,
                              height: 11,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: palette.sage,
                              ),
                            )
                          : null,
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

    return Column(
      children: [
        RepaintBoundary(
          child: AspectRatio(
            aspectRatio: 630 / 333,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final mascotWidth =
                    (constraints.maxWidth * 0.40).clamp(112.0, 160.0);
                return Center(
                  child: MelbelCushionAvatar(
                    width: mascotWidth,
                    height: mascotWidth * 0.90,
                  ),
                );
              },
            ),
          ),
        ),
        const SizedBox(height: 16),
        Text(
          'Chọn không gian của bạn',
          textAlign: TextAlign.center,
          style: theme.textTheme.headlineSmall?.copyWith(
            fontSize: 22,
            fontWeight: FontWeight.w700,
            color: palette.onSurface,
          ),
        ),
        const SizedBox(height: 16),
        MelbelCard(
          elevated: false,
          flatSpecShadow: false,
          color: MelbelCalmSurface.warmCard(isDark),
          borderRadius: MelbelMetrics.cardRadius,
          padding: EdgeInsets.zero,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(20),
            child: Container(
              decoration: BoxDecoration(
                border: highContrast
                    ? Border.all(color: palette.controlOutline, width: 1.5)
                    : null,
              ),
              child: Column(
                children: [
                  buildOptionRow(
                    icon: Icons.light_mode_outlined,
                    title: 'Sáng',
                    selected: _appearance == 'light',
                    onTap: () => _selectAppearance('light'),
                  ),
                  const MelbelFlatDivider(indent: 48),
                  buildOptionRow(
                    icon: Icons.dark_mode_outlined,
                    title: 'Tối',
                    selected: _appearance == 'dark',
                    onTap: () => _selectAppearance('dark'),
                  ),
                  const MelbelFlatDivider(indent: 48),
                  buildOptionRow(
                    icon: Icons.schedule_outlined,
                    title: 'Tự động',
                    subtitle: 'Chuyển tối từ 18:00 đến 06:00.',
                    selected: _appearance == 'system',
                    onTap: () => _selectAppearance('system'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _durationStep(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          MelbelCard(
            color: MelbelCalmSurface.warmCard(isDark),
            elevated: false,
            flatSpecShadow: false,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                    '$_focusMinutes phút tập trung · $_breakMinutes phút nghỉ'),
                const SizedBox(height: 12),
                MelbelAnimatedProgressBar(
                  value: _focusMinutes / (_focusMinutes + _breakMinutes),
                  height: 8,
                  semanticsLabel: 'Tỷ lệ tập trung và nghỉ',
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),
          Text('Thời lượng mỗi phiên tập trung',
              style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            children: [15, 25, 40]
                .map((minutes) => ChoiceChip(
                      label: Text('$minutes phút'),
                      selected: _focusMinutes == minutes,
                      onSelected: (_) {
                        setState(() => _focusMinutes = minutes);
                        _persistProgress();
                      },
                    ))
                .toList(),
          ),
          const SizedBox(height: 24),
          Text('Thời lượng nghỉ ngắn',
              style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            children: [5, 10]
                .map((minutes) => ChoiceChip(
                      label: Text('$minutes phút'),
                      selected: _breakMinutes == minutes,
                      onSelected: (_) {
                        setState(() => _breakMinutes = minutes);
                        _persistProgress();
                      },
                    ))
                .toList(),
          ),
        ],
      );
  }

  Widget _reminderStep(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Nhắc trước phiên',
              style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: ['Ít', 'Vừa', 'Nhiều']
                .map((label) => ChoiceChip(
                      label: Text(switch (label) {
                        'Ít' => '5 phút',
                        'Vừa' => '10 và 5 phút',
                        _ => '15, 10 và 5 phút',
                      }),
                      selected: _reminderFrequency == label,
                      onSelected: (_) {
                        setState(() => _reminderFrequency = label);
                        _persistProgress();
                      },
                    ))
                .toList(),
          ),
          const SizedBox(height: 22),
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            title: const Text('Tùy chọn bổ sung'),
            children: [
              Align(
                  alignment: Alignment.centerLeft,
                  child: Text('Kiểu nhắc',
                      style: Theme.of(context).textTheme.titleMedium)),
              Wrap(
                spacing: 8,
                children: ['Nhẹ nhàng', 'Tươi vui', 'Khích lệ']
                    .map((style) => ChoiceChip(
                          label: Text(style),
                          selected: _reminderStyle == style,
                          onSelected: (_) {
                            setState(() => _reminderStyle = style);
                            _persistProgress();
                          },
                        ))
                    .toList(),
              ),
              const SizedBox(height: 12),
              SwitchListTile(
                value: _microTask,
                onChanged: (value) {
                  setState(() => _microTask = value);
                  _persistProgress();
                },
                title: const Text('Khởi động 2 phút'),
              ),
              SwitchListTile(
                value: _voiceReadout,
                onChanged: (value) {
                  setState(() => _voiceReadout = value);
                  _persistProgress();
                },
                title: const Text('Đọc bằng giọng nói'),
              ),
              SwitchListTile(
                value: _breakReminder,
                onChanged: (value) {
                  setState(() => _breakReminder = value);
                  _persistProgress();
                },
                title: const Text('Nhắc nghỉ giải lao'),
              ),
            ],
          ),
        ],
      );

  Widget _guideStep(BuildContext context) => Column(
        children: [
          const MelbelCushionAvatar(width: 112, height: 98),
          const SizedBox(height: 12),
          Text('Melbel luôn đồng hành cùng bạn',
              style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 20),
          const _GuideTile(
              number: '1',
              title: 'Nói việc cần làm',
              detail: 'Nói hoặc gõ nhanh.'),
          const _GuideTile(
              number: '2',
              title: 'Xem và chốt lịch',
              detail: 'Chia nhỏ vừa sức.'),
          const _GuideTile(
              number: '3',
              title: 'Bắt đầu phiên',
              detail: 'Tập trung một việc.'),
          const _GuideTile(
              number: '4',
              title: 'Giữ nhịp 3 ngày mở Streak',
              detail: 'Mỗi ngày hoàn thành một phiên từ 2 phút.'),
        ],
      );

  Widget _permissionStep(BuildContext context, int index) {
    final palette = context.melbel;
    return Column(
      children: [
        const SizedBox(height: 16),
        Container(
          width: 136,
          height: 136,
          decoration: BoxDecoration(
            color: palette.sageSoft,
            shape: BoxShape.circle,
          ),
          child: Icon(_permissionIcons[index], size: 60, color: palette.sage),
        ),
        const SizedBox(height: 28),
        SizedBox(
          width: double.infinity,
          child: Text(
            _permissionTitles[index],
            textAlign: TextAlign.start,
            style: Theme.of(context).textTheme.headlineSmall,
          ),
        ),
        const SizedBox(height: 8),
        SizedBox(
          width: double.infinity,
          child: Text(
            _permissionSubtitles[index],
            textAlign: TextAlign.start,
            style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                  color: palette.onSurfaceVariant,
                ),
          ),
        ),
        const SizedBox(height: 32),
        _NoticeCard(
          icon: _permissionIcons[index],
          title: 'Quyền trên thiết bị',
          message: !_isAndroid
              ? 'Quyền này dùng trên ứng dụng Android.'
              : switch (index) {
                  0 => 'Bật quyền cho ProPlan VA trong màn hình hệ thống.',
                  1 =>
                    'Android có thể yêu cầu cho phép đặt báo thức và hiện chuông trên màn khóa.',
                  _ => 'Cho phép ProPlan VA gửi lời nhắc.',
                },
        ),
      ],
    );
  }
}

class _GuideTile extends StatelessWidget {
  const _GuideTile({
    required this.number,
    required this.title,
    required this.detail,
  });

  final String number;
  final String title;
  final String detail;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final useHoney = number == '2';
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 12),
          child: Row(
            children: [
              SizedBox(
                width: 28,
                child: Text(
                  number,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: useHoney ? palette.amberInk : palette.accentInk,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      detail,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: palette.onSurfaceVariant,
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const MelbelFlatDivider(indent: 40),
      ],
    );
  }
}

class _NoticeCard extends StatelessWidget {
  const _NoticeCard({
    required this.icon,
    required this.title,
    required this.message,
  });

  final IconData icon;
  final String title;
  final String message;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    return MelbelCard(
      tone: MelbelCardTone.amber,
      elevated: false,
      flatSpecShadow: false,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: palette.amberInk),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        color: palette.onAmberSoft,
                      ),
                ),
                const SizedBox(height: 4),
                Text(
                  message,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: palette.onAmberSoft,
                      ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
