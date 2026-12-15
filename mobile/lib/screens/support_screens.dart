import 'dart:async';

import 'package:flutter/foundation.dart';
import '../services/google_calendar_api.dart';
import '../services/auth_service.dart';
import '../services/calendar_api.dart';
import '../providers/focus_provider.dart';
import '../providers/streak_provider.dart';
import '../providers/task_provider.dart';
import '../widgets/google_login_button.dart';
import '../core/api_client.dart';
import '../services/audio_recorder_service.dart';
import '../services/schedule_service.dart';
import '../services/voice_playback_service.dart';
import '../services/voice_service.dart';
import '../services/voice_two_tier_service.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/responsive_layout.dart';
import '../core/theme.dart';
import '../widgets/melbel_artwork.dart';
import '../widgets/melbel_ui.dart';
import '../widgets/shimmer_loading.dart';
import '../widgets/streak_widgets.dart';

/// Supporting Help flow attached to the global help icon.
class HelpScreen extends StatefulWidget {
  const HelpScreen({super.key});

  @override
  State<HelpScreen> createState() => _HelpScreenState();
}

class _HelpScreenState extends State<HelpScreen> {
  final TextEditingController _searchController = TextEditingController();
  String _query = '';

  static const _faqEntries = [
    (
      'Chuỗi tập trung (Streak) hoạt động thế nào?',
      'Mỗi ngày, tập trung ít nhất 2 phút trong một phiên rồi chọn “Hoàn thành”. Duy trì 3 ngày liên tiếp để mở chuỗi và Khiên.',
    ),
    (
      'Nếu tôi trễ giờ hẹn thì sao?',
      'Bắt đầu ngay hoặc bấm Đổi lịch.',
    ),
    (
      'Dữ liệu của tôi được lưu ở đâu?',
      'Ghi chú chữ đồng bộ theo tài khoản, ghi âm chỉ lưu trên máy này · Cá nhân → Kho lưu trữ.',
    ),
    (
      'Tôi có thể bỏ qua quyền hệ thống không?',
      'Có, bật lại sau trong Cài đặt.',
    ),
  ];

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final q = _query.trim().toLowerCase();

    final tiles = [
      (
        'Kho lưu trữ',
        Icons.inbox_outlined,
        true,
        () => _showThoughtInboxGuide(context),
      ),
      (
        'Tập trung',
        Icons.nightlight_outlined,
        false,
        () => _showFocusGuide(context),
      ),
      (
        'Chuỗi ngày',
        Icons.pets_rounded,
        false,
        () => showMelbelStreakGuide(
              context,
              streak: StreakProvider.maybeOf(context, listen: false),
              showOpenStreakCta: true,
            ),
      ),
      (
        'Đổi lịch',
        Icons.calendar_month_outlined,
        false,
        () => Navigator.of(context).pushNamed('/schedule-change'),
      ),
    ];

    final filteredTiles = q.isEmpty
        ? tiles
        : tiles.where((t) => t.$1.toLowerCase().contains(q)).toList();
    final visibleTiles =
        filteredTiles.isNotEmpty || q.isEmpty ? filteredTiles : const [];

    final filteredFaqs = q.isEmpty
        ? _faqEntries
        : _faqEntries
            .where((f) =>
                f.$1.toLowerCase().contains(q) ||
                f.$2.toLowerCase().contains(q))
            .toList();

    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: const MelbelAppBar(
          title: 'Trợ giúp',
          showBack: true,
          showGlobalActions: false,
          showTitleRays: false,
        ),
        body: ListView(
          padding: MelbelLayout.pageInsets(context, top: 4, bottom: 20),
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 30),
                  child: MelbelCard(
                    elevated: false,
                    flatSpecShadow: false,
                    color: MelbelCalmSurface.tintedPanel(isDark),
                    borderRadius: 18,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 4,
                    ),
                    child: TextField(
                      controller: _searchController,
                      onChanged: (value) => setState(() => _query = value),
                      decoration: InputDecoration(
                        hintText: 'Bạn cần tìm gì?',
                        prefixIcon: Icon(
                          Icons.search_rounded,
                          color: palette.onSurfaceVariant,
                        ),
                        suffixIcon: _query.isEmpty
                            ? null
                            : IconButton(
                                tooltip: 'Xóa tìm kiếm',
                                onPressed: () {
                                  _searchController.clear();
                                  setState(() => _query = '');
                                },
                                icon: const Icon(Icons.close_rounded, size: 18),
                              ),
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        filled: false,
                      ),
                    ),
                  ),
                ),
                Positioned(
                  top: 0,
                  right: 14,
                  child: SizedBox(
                    width: 96,
                    height: 56,
                    child: Stack(
                      alignment: Alignment.bottomCenter,
                      children: [
                        Positioned(
                          right: 2,
                          top: 0,
                          child: Container(
                            width: 22,
                            height: 22,
                            decoration: BoxDecoration(
                              color: MelbelFinchColors.goldSoft(isDark),
                              shape: BoxShape.circle,
                              border: MediaQuery.highContrastOf(context)
                                  ? Border.all(
                                      color: palette.controlOutline,
                                      width: 1.5,
                                    )
                                  : null,
                            ),
                            alignment: Alignment.center,
                            child: Text(
                              '?',
                              style: theme.textTheme.labelMedium?.copyWith(
                                fontWeight: FontWeight.w700,
                                color: palette.amberInk,
                              ),
                            ),
                          ),
                        ),
                        Positioned(
                          bottom: 8,
                          left: 4,
                          child: IgnorePointer(
                            child: MelbelDoodleRays(
                              size: 12,
                              color: palette.amber,
                            ),
                          ),
                        ),
                        const Positioned(
                          bottom: 0,
                          child: MelbelMascot(
                            pose: MelbelPose.peeking,
                            width: 68,
                            height: 48,
                            showBackdrop: false,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            if (visibleTiles.isNotEmpty) ...[
              const SizedBox(height: 10),
              for (var row = 0; row < visibleTiles.length; row += 2) ...[
                if (row > 0) const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: _HelpQuickCard(
                        title: visibleTiles[row].$1,
                        icon: visibleTiles[row].$2,
                        useHoney: visibleTiles[row].$3,
                        onTap: visibleTiles[row].$4,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: row + 1 < visibleTiles.length
                          ? _HelpQuickCard(
                              title: visibleTiles[row + 1].$1,
                              icon: visibleTiles[row + 1].$2,
                              useHoney: visibleTiles[row + 1].$3,
                              onTap: visibleTiles[row + 1].$4,
                            )
                          : const SizedBox.shrink(),
                    ),
                  ],
                ),
              ],
            ],
            const SizedBox(height: 12),
            MelbelSectionHeader(
              'Câu hỏi thường gặp',
              leading: MelbelPackIcon(
                'document',
                size: 18,
                color: palette.accentInk,
              ),
              padding: const EdgeInsets.fromLTRB(2, 2, 2, 6),
            ),
            if (filteredFaqs.isEmpty)
              MelbelCard(
                elevated: false,
                flatSpecShadow: false,
                borderRadius: MelbelMetrics.miniCardRadius,
                padding: const EdgeInsets.all(MelbelMetrics.cardPadding),
                child: Text(
                  'Chưa tìm thấy mục phù hợp với "$_query".',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: palette.onSurfaceVariant,
                  ),
                ),
              )
            else ...[
              for (var i = 0; i < filteredFaqs.length; i++)
                _Faq(
                  question: filteredFaqs[i].$1,
                  answer: filteredFaqs[i].$2,
                  initiallyExpanded: false,
                  showDivider: i + 1 < filteredFaqs.length,
                ),
            ],
          ],
        ),
      ),
    );
  }

  void _showFocusGuide(BuildContext context) {
    final palette = context.melbel;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheetContext) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Cách bắt đầu tập trung',
                  style: Theme.of(sheetContext).textTheme.titleLarge),
              const SizedBox(height: 8),
              Text(
                'Mở phiên đã lên lịch từ màn Hôm nay, rồi bấm bắt đầu đếm giờ. Màn hình sẽ hiển thị bước đang làm và thời gian còn lại.',
                style: Theme.of(sheetContext).textTheme.bodyMedium?.copyWith(
                      color: palette.onSurfaceVariant,
                      height: 1.4,
                    ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showThoughtInboxGuide(BuildContext context) {
    final palette = context.melbel;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      // Chữ hướng dẫn dài hơn (#91): cho sheet cao theo nội dung và cuộn được
      // để không tràn ở cỡ chữ lớn, giống _showFocusGuide.
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(Icons.inbox_outlined, color: palette.accentInk),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Cách dùng Kho lưu trữ',
                      style: Theme.of(sheetContext).textTheme.titleLarge,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                'Khi đang tập trung, hãy bấm nút mic rồi nói, nói xong bấm lại để lưu hoặc bấm "Gõ nhanh suy nghĩ" để cất ý tưởng chợt nảy ra. Ghi chú chữ được đồng bộ theo tài khoản, còn ghi âm chỉ lưu trên máy này. Hết phiên, chọn “Gửi ghi âm để chuyển thành chữ” để gửi tệp cho máy chủ xử lý hoặc chọn “Tự nhập công việc” trong menu của ghi âm.',
                style: Theme.of(sheetContext).textTheme.bodyMedium?.copyWith(
                      color: palette.onSurfaceVariant,
                      height: 1.4,
                    ),
              ),
              const SizedBox(height: 14),
              SecondaryCta(
                label: 'Mở Kho lưu trữ',
                icon: Icons.inbox_outlined,
                onPressed: () {
                  Navigator.pop(sheetContext);
                  Navigator.of(context).pushNamed('/thoughts');
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Blank profile state for use without the authentication and profile APIs.
class AccountScreen extends StatefulWidget {
  const AccountScreen({
    this.api,
    this.embeddedInShell = false,
    super.key,
  });

  final ApiClient? api;
  final bool embeddedInShell;

  @override
  State<AccountScreen> createState() => _AccountScreenState();
}

class _AccountScreenState extends State<AccountScreen> {
  late final ApiClient _api = widget.api ?? ApiClient();
  late Future<List<Map<String, dynamic>>> _calendarConnections =
      GoogleCalendarApi(_api).connections();

  Future<void> _handleSignOut(AuthService auth) async {
    FocusProvider? focus;
    try {
      focus = context.read<FocusProvider>();
    } on ProviderNotFoundException {
      focus = null;
    }
    var pendingCount = focus != null
        ? await focus.flushThoughtsBeforeSignOut(
            timeout: const Duration(seconds: 3),
          )
        : 0;
    while (pendingCount > 0) {
      if (!mounted) return;
      final decision = await showModalBottomSheet<String>(
        context: context,
        showDragHandle: true,
        builder: (sheetContext) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Còn $pendingCount ghi chú chưa đồng bộ lên máy chủ',
                  style: Theme.of(sheetContext).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                ),
                const SizedBox(height: 6),
                Text(
                  'Dữ liệu vẫn được lưu cục bộ trên máy này theo tài khoản của bạn.',
                  style: Theme.of(sheetContext).textTheme.bodySmall,
                ),
                const SizedBox(height: 14),
                PrimaryCta(
                  label: 'Thử đồng bộ lại',
                  icon: Icons.sync_rounded,
                  onPressed: () => Navigator.pop(sheetContext, 'retry'),
                ),
                const SizedBox(height: 8),
                SecondaryCta(
                  label: 'Vẫn đăng xuất',
                  icon: Icons.logout_rounded,
                  onPressed: () => Navigator.pop(sheetContext, 'signout'),
                ),
              ],
            ),
          ),
        ),
      );
      if (decision == 'retry' && focus != null) {
        pendingCount = await focus.flushThoughtsBeforeSignOut(
          timeout: const Duration(seconds: 3),
        );
        continue;
      }
      if (decision == 'signout') {
        break;
      }
      return;
    }
    if (!mounted) return;
    await auth.signOut();
  }

  Future<void> _openGoogleCalendar() async {
    await Navigator.pushNamed(context, '/google-calendar');
    if (!mounted) return;
    setState(() {
      _calendarConnections = GoogleCalendarApi(_api).connections();
    });
  }

  T? _maybeRead<T>(BuildContext context) {
    try {
      return Provider.of<T>(context, listen: false);
    } on ProviderNotFoundException {
      return null;
    }
  }

  T? _maybeWatch<T>(BuildContext context) {
    try {
      return Provider.of<T>(context);
    } on ProviderNotFoundException {
      return null;
    }
  }

  String _calendarStatus(AsyncSnapshot<List<Map<String, dynamic>>> snapshot) {
    if (snapshot.connectionState != ConnectionState.done)
      return 'Đang kiểm tra…';
    if (snapshot.hasError) return 'Chưa kiểm tra được kết nối';
    final fallbackEmail =
        _maybeRead<AuthService>(context)?.user?['email'] as String?;
    final connections = snapshot.data ?? const [];
    for (final connection in connections) {
      if (connection['connection_state'] == 'connected') {
        final label = formatCalendarAccountLabel(
          connection['account_ref'] as String?,
          fallbackEmail: fallbackEmail,
        );
        return 'Đã liên kết · $label';
      }
    }
    return connections.any((item) => item['connection_state'] != 'disconnected')
        ? 'Cần kết nối lại'
        : 'Chưa liên kết';
  }

  @override
  Widget build(BuildContext context) {
    final auth = _maybeWatch<AuthService>(context);
    final focus = _maybeWatch<FocusProvider>(context);
    final task = _maybeWatch<TaskProvider>(context);
    final canSignOut = !(focus?.isActiveRun ?? false) &&
        !(focus?.isRecording ?? false) &&
        !(focus?.runCommandBusy ?? false) &&
        !(focus?.hasUnfinishedServerRun ?? false) &&
        !(task?.isApiBusy ?? false);
    final palette = context.melbel;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final hPad =
        MelbelLayout.pageInsets(context, top: 0, bottom: 0).horizontal / 2;
    final highContrast = MediaQuery.highContrastOf(context);

    final accountCardBg =
        isDark ? const Color(0xFF40334F) : const Color(0xFFF3E9FF);
    final secondaryInk =
        isDark ? const Color(0xFFCAB7D8) : const Color(0xFF87709B);
    final badgeBg =
        isDark ? const Color(0xFFCDA6EE) : const Color(0xFFE8D7FA);
    final badgeFg =
        isDark ? const Color(0xFF4B2B63) : const Color(0xFF8958CE);

    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: MelbelAppBar(
          title: 'Cá nhân',
          showBack: !widget.embeddedInShell,
          showGlobalActions: true,
          showAccountAction: false,
          showTitleRays: false,
        ),
        body: ListView(
          padding: EdgeInsets.fromLTRB(hPad, 10, hPad, 24),
          children: [
            Container(
              key: const ValueKey('account-card'),
              padding: const EdgeInsets.fromLTRB(16, 14, 10, 14),
              decoration: BoxDecoration(
                color: accountCardBg,
                borderRadius: BorderRadius.circular(18),
                border: highContrast
                    ? Border.all(
                        color: palette.controlOutline,
                        width: 1.5,
                      )
                    : null,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Flexible(
                        child: Text(
                          'Hồ sơ cá nhân',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelMedium?.copyWith(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: secondaryInk,
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Flexible(
                        child: Text(
                          auth?.user?['email'] as String? ??
                              (AuthService.isDev
                                  ? 'Chế độ phát triển'
                                  : 'Đồng bộ đám mây'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelMedium?.copyWith(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: secondaryInk,
                            fontFeatures: const [
                              FontFeature.tabularFigures(),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              auth?.user?['display_name'] as String? ??
                                  'Tài khoản của bạn',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.headlineSmall?.copyWith(
                                fontSize: 21.5,
                                height: 1.18,
                                fontWeight: FontWeight.w700,
                                letterSpacing: -0.35,
                                color: MelbelCalmSurface.ink(isDark),
                              ),
                            ),
                            const SizedBox(height: 10),
                            FutureBuilder<List<Map<String, dynamic>>>(
                              future: _calendarConnections,
                              builder: (context, snapshot) {
                                final connected = (snapshot.data ?? const [])
                                    .any((c) =>
                                        c['connection_state'] == 'connected');
                                final pillText = connected
                                    ? 'Đã liên kết lịch cá nhân'
                                    : (AuthService.isDev && auth?.user == null
                                        ? 'Tài khoản phát triển'
                                        : 'Lưu trữ theo tài khoản');
                                return Align(
                                  alignment: Alignment.centerLeft,
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 11,
                                      vertical: 5,
                                    ),
                                    decoration: BoxDecoration(
                                      color: badgeBg,
                                      borderRadius: BorderRadius.circular(18),
                                    ),
                                    child: Text(
                                      pillText,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style:
                                          theme.textTheme.labelMedium?.copyWith(
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w700,
                                        color: badgeFg,
                                      ),
                                    ),
                                  ),
                                );
                              },
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      MelbelAvatarFrame(
                        photoUrl: auth?.photoUrl,
                        displayName: auth?.user?['display_name'] as String?,
                        size: 114,
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 18),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      'Tiện ích & Cài đặt',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontSize: 19,
                        fontWeight: FontWeight.w700,
                        color: MelbelCalmSurface.ink(isDark),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '4',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontSize: 17.5,
                      fontWeight: FontWeight.w600,
                      color: secondaryInk,
                      fontFeatures: const [
                        FontFeature.tabularFigures(),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            MelbelGroupedListCard(
              flat: true,
              dividerIndent: 0,
              children: [
                MelbelListRow(
                  minimal: true,
                  minimalIconSize: 24,
                  minimalCircleChevron: false,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 14,
                  ),
                  icon: Icons.inbox_outlined,
                  title: 'Kho lưu trữ',
                  subtitle: (focus?.thoughts.isNotEmpty ?? false)
                      ? '${focus!.thoughts.length} ghi chú đã cất'
                      : 'Cất nhanh ý tưởng chợt đến khi tập trung',
                  onTap: () => Navigator.of(context).pushNamed('/thoughts'),
                ),
                FutureBuilder<List<Map<String, dynamic>>>(
                  future: _calendarConnections,
                  builder: (context, snapshot) => MelbelListRow(
                    minimal: true,
                    minimalIconSize: 24,
                    minimalCircleChevron: false,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 14,
                    ),
                    icon: Icons.sync_rounded,
                    title: 'Google Calendar',
                    subtitle: _calendarStatus(snapshot),
                    onTap: _openGoogleCalendar,
                  ),
                ),
                MelbelListRow(
                  minimal: true,
                  minimalIconSize: 24,
                  minimalCircleChevron: false,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 14,
                  ),
                  icon: Icons.tune_rounded,
                  title: 'Cài đặt trợ lý',
                  subtitle: 'Thời lượng phiên, đệm giờ và quyền thiết bị',
                  onTap: () => Navigator.of(context).pushNamed('/settings'),
                ),
                MelbelListRow(
                  minimal: true,
                  minimalIconSize: 24,
                  minimalCircleChevron: false,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 14,
                  ),
                  icon: Icons.help_outline_rounded,
                  title: 'Trợ giúp & Hướng dẫn',
                  subtitle: 'Cách dùng nhanh từng bước trong ứng dụng',
                  onTap: () => Navigator.of(context).pushNamed('/help'),
                ),
              ],
            ),
            if (auth?.needsSignIn ?? false) ...[
              const SizedBox(height: 12),
              const Text(
                'Hãy đăng nhập lại bằng tài khoản hiện tại để đồng bộ.',
              ),
              const SizedBox(height: 8),
              const GoogleLoginButton(),
            ],
            if (auth?.error != null) ...[
              const SizedBox(height: 10),
              Text(auth!.error!),
            ],
            if (!AuthService.isDev) ...[
              const SizedBox(height: 16),
              SecondaryCta(
                label: 'Đăng xuất',
                icon: Icons.logout_rounded,
                onPressed: canSignOut && auth != null && !auth.busy
                    ? () => _handleSignOut(auth)
                    : null,
              ),
              if (!canSignOut) ...[
                const SizedBox(height: 8),
                const Text(
                  'Hãy kết thúc phiên hoặc đợi thao tác hiện tại hoàn tất trước khi đăng xuất.',
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

/// D-14. The screen is navigable without STT or Calendar APIs and shows no
/// fabricated answer data.
class CalendarVoiceQuestionScreen extends StatefulWidget {
  const CalendarVoiceQuestionScreen({
    super.key,
    this.recorder,
    this.client,
    this.speech,
    this.voice,
    this.now,
  });

  final Uf1VoiceRecorderService? recorder;
  final ApiClient? client;
  final OnDeviceSpeechService? speech;
  final VoicePlaybackService? voice;
  final DateTime Function()? now;

  @override
  State<CalendarVoiceQuestionScreen> createState() =>
      _CalendarVoiceQuestionScreenState();
}

class _CalendarVoiceQuestionScreenState
    extends State<CalendarVoiceQuestionScreen> with WidgetsBindingObserver {
  final _controller = TextEditingController();
  late final _speech = widget.speech ?? OnDeviceSpeechService();
  late final _schedule = ScheduleService(widget.client ?? ApiClient());
  late final _stt = TwoTierSttService.fromVoiceService(
    VoiceTranscriptionService(api: widget.client),
  );
  static const _playbackHint =
      'Chưa phát được giọng đọc lúc này. Bạn thử bấm lại hoặc kiểm tra âm lượng nhé.';

  Uf1VoiceRecorderService? _recorder;
  VoicePlaybackService? _voice;
  Future<void>? _pendingStop;
  Future<List<Map<String, dynamic>>>? _result;
  DateTime? _queriedDay;
  bool _listening = false;
  bool _starting = false;
  bool _transcribing = false;
  bool _useOnDevice = false;
  bool _speaking = false;
  bool _heardInCurrentTurn = false;
  String? _hint;
  late final _routeCover = MelbelRouteCoverSubscription(_pauseVoiceForOverlay);

  VoicePlaybackService _ensureVoice() => _voice ??= widget.voice ??
      VoicePlaybackService(
        api: widget.client,
        cache: kIsWeb ? MemoryTtsAudioCache() : null,
      );

  int _micTurn = 0;
  int _speakTurn = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _routeCover.bind(ModalRoute.of(context));
  }

  void _pauseVoiceForOverlay() {
    ++_micTurn;
    _heardInCurrentTurn = false;
    unawaited(_stopPlaybackIfAny());
    _stt.cancel();
    unawaited(_speech.cancel().catchError((_) {}));
    unawaited(_recorder?.cancel().catchError((_) {}));
    if (mounted && (_listening || _transcribing || _starting)) {
      setState(() {
        _starting = false;
        _listening = false;
        _transcribing = false;
        _hint = 'Đã dừng mic. Bạn chạm để nói lại nhé.';
      });
    } else {
      _starting = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.hidden &&
        state != AppLifecycleState.paused &&
        state != AppLifecycleState.detached) {
      return;
    }
    _pauseVoiceForOverlay();
  }

  @override
  void dispose() {
    ++_micTurn;
    WidgetsBinding.instance.removeObserver(this);
    _routeCover.dispose();
    _stt.cancel();
    if (_voice != null) {
      unawaited(_voice!.dispose().catchError((_) {}));
    }
    if (_recorder != null) {
      unawaited(_recorder!.dispose().catchError((_) {}));
    }
    _controller.dispose();
    _speech.dispose();
    super.dispose();
  }

  Future<void> _stopPlaybackIfAny() async {
    _speakTurn++;
    if (mounted && _speaking) {
      setState(() => _speaking = false);
    }
    final stopFuture = _voice?.stop();
    _pendingStop = stopFuture;
    if (stopFuture != null) {
      try {
        await stopFuture;
      } finally {
        if (identical(_pendingStop, stopFuture)) _pendingStop = null;
      }
    }
  }

  Future<void> _toggleMic() async {
    if (_starting || _transcribing) return;
    final turn = _listening ? _micTurn : ++_micTurn;
    bool current() => mounted && turn == _micTurn;
    if (!_listening) {
      setState(() => _starting = true);
      try {
        await _stopPlaybackIfAny();
      } finally {
        if (current()) setState(() => _starting = false);
      }
      if (!current()) return;
    }

    final useNative = !kIsWeb &&
        widget.speech == null &&
        defaultTargetPlatform == TargetPlatform.android &&
        !_useOnDevice;
    if (useNative) {
      final recorder = _recorder ??= widget.recorder ?? Uf1VoiceRecorderService();
      recorder.onAutoStopped = (rec) {
        if (current() && _listening) {
          unawaited(_transcribeRecording(rec));
        } else {
          unawaited(recorder.deleteRecording(rec.path));
        }
      };
      recorder.onAutoStopFailed = (error) {
        if (!current()) return;
        final keepServer = Uf1VoiceRecorderService.shouldKeepServerVoice(error);
        setState(() {
          _listening = false;
          if (!keepServer) _useOnDevice = true;
          _hint = keepServer
              ? error.message
              : 'Chuyển sang nghe trực tiếp trên máy. Chạm mic để nói lại.';
        });
      };
      if (_listening) {
        if (recorder.isFinalizing) return;
        setState(() {
          _starting = true;
          _listening = false;
        });
        try {
          final recording = await recorder.stopAndFinalize();
          if (current()) {
            await _transcribeRecording(recording);
          } else {
            await recorder.deleteRecording(recording.path);
          }
        } on RecorderException catch (error) {
          if (current()) {
            final keepServer =
                Uf1VoiceRecorderService.shouldKeepServerVoice(error);
            setState(() {
              if (!keepServer) _useOnDevice = true;
              _hint = keepServer
                  ? error.message
                  : 'Chưa thu được ghi âm. Bạn có thể chạm mic để nói trên máy hoặc nhập chữ.';
            });
          }
        } catch (_) {
          if (current()) {
            setState(() {
              _useOnDevice = true;
              _hint =
                  'Chưa thu được ghi âm. Bạn có thể chạm mic để nói trên máy hoặc nhập chữ.';
            });
          }
        } finally {
          if (current()) setState(() => _starting = false);
        }
        return;
      }

      setState(() {
        _starting = true;
        _listening = true;
        _hint = null;
      });
      try {
        await recorder.start(maxDuration: const Duration(seconds: 25));
        if (!current()) await recorder.cancel();
      } on RecorderException catch (error) {
        if (current()) {
          final keepServer =
              Uf1VoiceRecorderService.shouldKeepServerVoice(error);
          setState(() {
            _listening = false;
            if (!keepServer) _useOnDevice = true;
            _hint = keepServer
                ? error.message
                : 'Chuyển sang nghe trực tiếp trên máy. Chạm mic để nói.';
          });
        }
      } catch (_) {
        if (current()) {
          setState(() {
            _listening = false;
            _useOnDevice = true;
            _hint = 'Chuyển sang nghe trực tiếp trên máy. Chạm mic để nói.';
          });
        }
      } finally {
        if (current()) setState(() => _starting = false);
      }
      return;
    }

    if (_listening) {
      setState(() {
        _starting = true;
        _listening = false;
      });
      try {
        await _speech.stop();
        if (current() &&
            _heardInCurrentTurn &&
            _controller.text.trim().isNotEmpty) {
          _lookup(spoken: true);
        }
      } catch (_) {
        if (current()) setState(() => _hint = 'Bạn có thể nhập bằng chữ.');
      } finally {
        _heardInCurrentTurn = false;
        if (current()) setState(() => _starting = false);
      }
      return;
    }
    _heardInCurrentTurn = false;
    setState(() {
      _starting = true;
      _listening = false;
      _hint = null;
    });
    // Máy có thể trả kết quả hoặc báo lỗi trước khi start() hoàn tất.
    var ended = false;
    void done([String? hint]) {
      if (ended || !current()) return;
      ended = true;
      _heardInCurrentTurn = false;
      setState(() {
        _listening = false;
        _hint = hint;
      });
    }

    try {
      final started = await _speech.start(
        onWords: (words, isFinal) {
          if (ended || !current() || (!_starting && !_listening)) return;
          if (words.trim().isEmpty) {
            if (isFinal) done('Chưa nghe rõ. Kiểm tra câu hỏi rồi bấm gửi nhé.');
            return;
          }
          _heardInCurrentTurn = true;
          setState(() => _controller.text = words);
          if (isFinal) {
            done();
            _lookup(spoken: true);
          }
        },
        onError: (_) =>
            done('Chưa nhận được giọng nói. Bạn có thể nhập bằng chữ.'),
        onDone: () {
          if (ended || !current() || (!_starting && !_listening)) return;
          if (_heardInCurrentTurn && _controller.text.trim().isNotEmpty) {
            done();
            _lookup(spoken: true);
          } else {
            done('Chưa nghe rõ. Kiểm tra câu hỏi rồi bấm gửi nhé.');
          }
        },
      );
      if (!current() || ended) return;
      if (started) {
        setState(() => _listening = true);
      } else {
        done('Chưa bật được mic. Bạn có thể nhập bằng chữ.');
      }
    } catch (_) {
      done('Chưa bật được mic. Bạn có thể nhập bằng chữ.');
    } finally {
      if (current()) setState(() => _starting = false);
    }
  }

  Future<void> _transcribeRecording(ThoughtRecording recording) async {
    final turn = _micTurn;
    bool current() => mounted && turn == _micTurn;
    final recorder = _recorder;
    setState(() {
      _listening = false;
      _transcribing = true;
      _hint = null;
    });
    try {
      final transcript = await _stt.transcribeTwoTier(
        recording.path,
        recordingId: recording.path,
      );
      if (!current()) return;
      _controller.text = transcript.text;
      if (transcript.lowConfidence) {
        setState(() => _hint = 'Kiểm tra câu hỏi rồi bấm gửi nhé.');
      } else if (transcript.text.trim().isNotEmpty) {
        _lookup(spoken: true);
      }
    } on SttCancelled {
      if (current()) setState(() => _hint = null);
    } on SttNeedsOnDeviceFallback catch (e) {
      if (current()) {
        setState(() {
          _useOnDevice = true;
          _hint = e.userMessage;
        });
      }
    } on ApiException catch (e) {
      if (current()) setState(() => _hint = e.message);
    } catch (_) {
      if (current()) {
        setState(
            () => _hint = 'Chưa chuyển được lời nói. Bạn có thể nhập chữ.');
      }
    } finally {
      if (recorder != null) {
        await recorder.deleteRecording(recording.path);
      }
      if (current()) setState(() => _transcribing = false);
    }
  }

  Future<void> _speakAnswer(String answer) async {
    if (_listening || ModalRoute.of(context)?.isCurrent != true) return;
    if (_speaking || (_voice?.isSpeaking ?? false)) {
      await _stopPlaybackIfAny();
      return;
    }
    final speakTurn = ++_speakTurn;
    setState(() {
      _speaking = true;
      if (_hint == _playbackHint) _hint = null;
    });
    try {
      final pendingStop = _pendingStop;
      if (pendingStop != null) {
        await pendingStop;
        if (!mounted || speakTurn != _speakTurn || _listening) return;
      }
      final result = await _ensureVoice().speakText(answer);
      if (mounted &&
          speakTurn == _speakTurn &&
          !result.spoke &&
          result.source != VoicePlaybackSource.cancelled) {
        setState(() => _hint = _playbackHint);
      }
    } catch (_) {
      // The text and replay button remain available if playback fails.
    } finally {
      if (mounted && speakTurn == _speakTurn) {
        setState(() => _speaking = false);
      }
    }
  }

  DateTime get _now => widget.now?.call() ?? DateTime.now();

  String _answer(DateTime day, List<Map<String, dynamic>> sessions) {
    final today = DateUtils.dateOnly(_now);
    final isToday = day == today;
    final label = isToday
        ? 'Hôm nay'
        : day == DateTime(today.year, today.month, today.day + 1)
            ? 'Ngày mai'
            : 'Ngày ${day.day} tháng ${day.month}';
    final verb = isToday ? 'còn' : 'có';
    if (sessions.isEmpty) return '$label bạn không $verb phiên nào.';
    final count = '$label bạn $verb ${sessions.length} phiên.';
    final first = sessions.first;
    final title = first['step_title']?.toString().trim() ?? '';
    final start = _time(context, first['scheduled_start']);
    return '$count ${title.isEmpty ? 'Phiên đầu tiên' : title} lúc $start.';
  }

  Future<List<Map<String, dynamic>>> _loadDay(DateTime day, int? speechTurn) async {
    final rows = await _schedule.loadSessions(
      day,
      DateTime(day.year, day.month, day.day + 1),
      includeTitles: true,
    );
    if (!mounted) return const [];
    final now = _now;
    final historical = day.isBefore(DateUtils.dateOnly(now));
    final focus = context.read<FocusProvider?>();
    final hiddenId = focus != null &&
            (focus.stage == FocusStage.ended || focus.isActiveRun)
        ? focus.session?.sessionId
        : null;
    DateTime? parse(Object? value) =>
        value is String ? DateTime.tryParse(value)?.toLocal() : null;
    final ids = <String>{};
    final sessions = rows.where((row) {
      final start = parse(row['scheduled_start']);
      final end = parse(row['scheduled_end']);
      if (start == null ||
          end == null ||
          !end.isAfter(start) ||
          !DateUtils.isSameDay(start, day)) {
        return false;
      }
      // As on Home, a replaced or already finished slot isn't upcoming.
      if (historical) {
        if (const {'cancelled', 'canceled', 'skipped'}.contains(row['status'])) {
          return false;
        }
      } else if (row['status'] != 'scheduled' || !end.isAfter(now) ||
          (hiddenId != null && row['session_id'] == hiddenId)) {
        return false;
      }
      final id = row['session_id']?.toString();
      return id == null || id.isEmpty || ids.add(id);
    }).toList()
      ..sort((a, b) => parse(a['scheduled_start'])!
          .compareTo(parse(b['scheduled_start'])!));
    final answer = _answer(day, sessions);
    if (speechTurn == _speakTurn) {
      unawaited(_speakAnswer(answer));
    } else {
      try {
        final pre = _ensureVoice().prefetchText(answer);
        unawaited(pre.catchError((_) => false));
      } catch (_) {
        // Fake test doubles may omit prefetchText.
      }
    }
    return sessions;
  }

  static final RegExp _standaloneMaiRegex =
      RegExp(r'(?:^|[\s,?.!])mai(?=$|[\s,?.!])');
  static final RegExp _standaloneMotRegex =
      RegExp(r'(?:^|[\s,?.!])mốt(?=$|[\s,?.!])');

  void _lookup({bool spoken = false}) {
    unawaited(_stopPlaybackIfAny());
    final query = _controller.text.toLowerCase();
    final now = _now;
    final readAnswer = spoken || query.contains('?') || query.contains('phiên');
    final offset = query.contains('ngày kia') ||
            query.contains('ngày mốt') ||
            _standaloneMotRegex.hasMatch(query)
        ? 2
        : query.contains('ngày mai') || _standaloneMaiRegex.hasMatch(query)
            ? 1
            : query.contains('hôm nay')
                ? 0
                : query.contains('hôm qua')
                    ? -1
                    : null;
    final date =
        RegExp(r'\b(\d{1,2})/(\d{1,2})(?:/(\d{4}))?\b').firstMatch(query);
    final naturalDate = RegExp(
      r'(?:ngày\s+)?(\d{1,2})\s+tháng\s+(\d{1,2})(?:\s+năm\s+(\d{4}))?(?=\s|$|[,.?!])',
    ).firstMatch(query);
    DateTime? day;
    if (date != null) {
      final d = int.parse(date[1]!);
      final m = int.parse(date[2]!);
      final parsed = DateTime(int.tryParse(date[3] ?? '') ?? now.year, m, d);
      if (parsed.day == d && parsed.month == m) day = parsed;
    } else if (naturalDate != null) {
      final d = int.parse(naturalDate[1]!);
      final m = int.parse(naturalDate[2]!);
      final parsed =
          DateTime(int.tryParse(naturalDate[3] ?? '') ?? now.year, m, d);
      if (parsed.day == d && parsed.month == m) day = parsed;
    } else if (offset != null) {
      day = DateTime(now.year, now.month, now.day + offset);
    }
    setState(() {
      _hint = day == null
          ? 'Hãy hỏi hôm nay, ngày mai hoặc nhập ngày dạng DD/MM.'
          : null;
      _queriedDay = day;
      _result = day == null
          ? null
          : _loadDay(day, readAnswer ? _speakTurn : null);
      // A quick second question may replace this future before the next frame.
      _result?.ignore();
    });
  }

  String _dayBadgeText(DateTime day) =>
      'Ngày ${day.day.toString().padLeft(2, '0')}/${day.month.toString().padLeft(2, '0')}/${day.year}';

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: const MelbelAppBar(
          title: 'Hỏi về lịch',
          showBack: true,
          showGlobalActions: false,
          showTitleRays: false,
        ),
        body: ListView(
          padding: MelbelLayout.pageInsets(context,
              top: MelbelMetrics.pageTop, bottom: 36),
          children: [
            MelbelCard(
              color: MelbelCalmSurface.warmCard(isDark),
              elevated: false,
              flatSpecShadow: false,
              borderRadius: MelbelMetrics.cardRadius,
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
              child: Stack(
                alignment: Alignment.topCenter,
                children: [
                  Column(
                    children: [
                      SizedBox.square(
                        dimension: 120,
                        child: Stack(
                          alignment: Alignment.center,
                          clipBehavior: Clip.none,
                          children: [
                            Positioned(
                              top: 4,
                              right: 6,
                              child: IgnorePointer(
                                child: Transform.rotate(
                                  angle: 0.34,
                                  child: MelbelDoodleRays(
                                    size: 17,
                                    color: _listening
                                        ? palette.amber
                                        : (isDark
                                            ? const Color(0xFFB49EE8)
                                            : const Color(0xFF9C84D9)),
                                  ),
                                ),
                              ),
                            ),
                            DecoratedBox(
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: _listening
                                    ? palette.amberSoft
                                    : palette.sageSoft,
                              ),
                              child: const SizedBox.square(dimension: 108),
                            ),
                            DecoratedBox(
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color:
                                    _listening ? palette.amber : palette.sage,
                              ),
                              child: IconButton.filled(
                                tooltip:
                                    _listening ? 'Dừng nghe' : 'Bắt đầu nói',
                                iconSize: 32,
                                style: IconButton.styleFrom(
                                  minimumSize: const Size.square(76),
                                  backgroundColor: Colors.transparent,
                                  foregroundColor: palette.onSage,
                                ),
                                onPressed: _starting || _transcribing
                                    ? null
                                    : _toggleMic,
                                icon: Icon(
                                  _listening
                                      ? Icons.stop_rounded
                                      : Icons.mic_rounded,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        _transcribing
                            ? 'Đang chuyển giọng nói…'
                            : _listening
                                ? 'Đang nghe · bấm nút để dừng'
                                : _starting
                                    ? 'Đang mở micro…'
                                    : 'Chạm để hỏi lịch',
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: palette.onSurface,
                        ),
                      ),
                      if (_transcribing) ...[
                        const SizedBox(height: 6),
                        TextButton(
                          onPressed: _stt.cancel,
                          child: const Text('Hủy'),
                        ),
                      ],
                      const SizedBox(height: 16),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        alignment: WrapAlignment.center,
                        children: [
                          for (final quick in const [
                            'Hôm nay',
                            'Ngày mai',
                            'Ngày kia',
                          ])
                            ActionChip(
                              label: Text(quick),
                              onPressed: _listening || _transcribing || _starting
                                  ? null
                                  : () {
                                      _controller.text = quick;
                                      _lookup();
                                    },
                            ),
                          ActionChip(
                            avatar: const Icon(
                              Icons.calendar_today_outlined,
                              size: 16,
                            ),
                            label: const Text('Chọn ngày'),
                            onPressed: _listening || _transcribing || _starting
                                ? null
                                : () async {
                                    unawaited(_stopPlaybackIfAny());
                                    final now = DateTime.now();
                                    final firstDate = DateUtils.dateOnly(now)
                                        .subtract(const Duration(days: 30));
                                    final lastDate = DateUtils.dateOnly(now)
                                        .add(const Duration(days: 365));
                                    final candidate = DateUtils.dateOnly(
                                      _queriedDay ?? now,
                                    );
                                    final initialDate =
                                        candidate.isBefore(firstDate)
                                            ? firstDate
                                            : (candidate.isAfter(lastDate)
                                                ? lastDate
                                                : candidate);
                                    final picked = await showDatePicker(
                                      context: context,
                                      initialDate: initialDate,
                                      firstDate: firstDate,
                                      lastDate: lastDate,
                                    );
                                    if (picked == null || !mounted) return;
                                    _controller.text =
                                        '${picked.day.toString().padLeft(2, '0')}/${picked.month.toString().padLeft(2, '0')}/${picked.year}';
                                    _lookup();
                                  },
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _controller,
                        enabled: !_listening && !_transcribing && !_starting,
                        decoration: const InputDecoration(
                          labelText: 'Hỏi lịch theo ngày',
                          hintText: 'Ngày mai tôi có lịch lúc mấy giờ?',
                        ),
                        textInputAction: TextInputAction.search,
                        onSubmitted: (_) {
                          if (!_listening &&
                              !_transcribing &&
                              !_starting &&
                              _controller.text.trim().isNotEmpty) {
                            _lookup();
                          }
                        },
                        onChanged: (_) {
                          unawaited(_stopPlaybackIfAny());
                          setState(() {
                            _result = null;
                            _queriedDay = null;
                            _hint = null;
                          });
                        },
                      ),
                      const SizedBox(height: 14),
                      PrimaryCta(
                        label: 'Xem lịch ngày này',
                        onPressed: _listening ||
                                _transcribing ||
                                _starting ||
                                _controller.text.trim().isEmpty
                            ? null
                            : _lookup,
                      ),
                    ],
                  ),
                  Positioned(
                    top: 0,
                    right: 0,
                    child: MelbelMascot(
                      expression: _listening
                          ? CatExpression.neutral
                          : CatExpression.happy,
                      pose: _listening
                          ? MelbelPose.curiousRight
                          : MelbelPose.sitting,
                      width: 52,
                      height: 46,
                    ),
                  ),
                ],
              ),
            ),
            if (_hint != null) ...[
              const SizedBox(height: 12),
              MelbelCard(
                borderRadius: MelbelMetrics.cardRadius,
                tone: MelbelCardTone.amber,
                elevated: false,
                flatSpecShadow: false,
                padding: const EdgeInsets.all(14),
                child: Semantics(
                  liveRegion: true,
                  child: Text(_hint!),
                ),
              ),
            ],
            if (_result != null) ...[
              const SizedBox(height: 14),
              FutureBuilder<List<Map<String, dynamic>>>(
                future: _result,
                builder: (context, snapshot) {
                  if (snapshot.connectionState != ConnectionState.done) {
                    return const Padding(
                      padding: EdgeInsets.only(top: 4),
                      child: MelbelLoadingSkeleton(
                        cardCount: 1,
                        caption: 'Đang tra cứu lịch...',
                      ),
                    );
                  }
                  if (snapshot.hasError) {
                    return const MelbelCard(
                      borderRadius: MelbelMetrics.cardRadius,
                      tone: MelbelCardTone.amber,
                      elevated: false,
                      flatSpecShadow: false,
                      child: Text('Chưa tải được lịch. Hãy thử lại.'),
                    );
                  }
                  final sessions = snapshot.data ?? const [];
                  final queriedDay = _queriedDay;
                  if (queriedDay == null) return const SizedBox.shrink();
                  final answer = _answer(queriedDay, sessions);
                  return MelbelCard(
                    color: MelbelCalmSurface.warmCard(isDark),
                    elevated: false,
                    flatSpecShadow: false,
                    borderRadius: MelbelMetrics.cardRadius,
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
                          child: MelbelStatusPill(
                            label: _dayBadgeText(queriedDay),
                            icon: Icons.calendar_today_rounded,
                            tone: MelbelCardTone.sage,
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                          child: Text(answer, style: theme.textTheme.titleMedium),
                        ),
                        for (final session in sessions)
                          ListTile(
                            leading: Container(
                              width: 38,
                              height: 38,
                              decoration: BoxDecoration(
                                color: palette.sageSoft,
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Icon(
                                Icons.schedule_rounded,
                                size: 20,
                                color: palette.sage,
                              ),
                            ),
                            title: Text(
                              session['step_title'] as String? ??
                                  'Phiên làm việc',
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            subtitle: Text(
                              '${_time(context, session['scheduled_start'])} – ${_time(context, session['scheduled_end'])}',
                            ),
                          ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: TextButton.icon(
                              onPressed: _starting || _listening || _transcribing
                                  ? null
                                  : () => _speakAnswer(answer),
                              icon: Icon(
                                _speaking
                                    ? Icons.volume_off_rounded
                                    : Icons.volume_up_rounded,
                              ),
                              label: Text(
                                _speaking ? 'Dừng đọc' : 'Nghe Melbel đọc lịch',
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ],
          ],
        ),
      ),
    );
  }

  String _time(BuildContext context, Object? value) {
    final date = DateTime.tryParse(value as String? ?? '')?.toLocal();
    if (date == null) return '—';
    return MaterialLocalizations.of(context).formatTimeOfDay(
        TimeOfDay.fromDateTime(date),
        alwaysUse24HourFormat: true);
  }
}

class _HelpQuickCard extends StatelessWidget {
  const _HelpQuickCard({
    required this.title,
    required this.icon,
    required this.useHoney,
    required this.onTap,
  });

  final String title;
  final IconData icon;
  final bool useHoney;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final iconColor = useHoney
        ? (isDark ? const Color(0xFFF0C652) : const Color(0xFFC99B30))
        : palette.accentInk;

    return MelbelCard(
      elevated: false,
      flatSpecShadow: false,
      color: useHoney
          ? MelbelCalmSurface.goldWash(isDark)
          : MelbelCalmSurface.tintedPanel(isDark),
      borderRadius: 18,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          MelbelStickerBadge(
            icon: icon,
            backgroundColor: useHoney
                ? MelbelFinchColors.goldSoft(isDark)
                : MelbelFinchColors.soft(isDark),
            iconColor: iconColor,
            size: 38,
          ),
          const SizedBox(height: 8),
          Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w700,
              color: palette.onSurface,
            ),
          ),
        ],
      ),
    );
  }
}

class _Faq extends StatelessWidget {
  const _Faq({
    required this.question,
    required this.answer,
    this.initiallyExpanded = false,
    this.showDivider = true,
  });

  final String question;
  final String answer;
  final bool initiallyExpanded;
  final bool showDivider;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = context.melbel;
    return Column(
      children: [
        Theme(
          data: theme.copyWith(dividerColor: Colors.transparent),
          child: ExpansionTile(
            initiallyExpanded: initiallyExpanded,
            dense: true,
            visualDensity: VisualDensity.compact,
            minTileHeight: 46,
            tilePadding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
            title: Text(
              question,
              style: theme.textTheme.titleSmall?.copyWith(
                fontSize: 14.5,
                fontWeight: FontWeight.w700,
                color: palette.onSurface,
              ),
            ),
            childrenPadding: const EdgeInsets.fromLTRB(2, 0, 2, 12),
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  answer,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: palette.onSurfaceVariant,
                    height: 1.38,
                  ),
                ),
              ),
            ],
          ),
        ),
        if (showDivider) const MelbelFlatDivider(),
      ],
    );
  }
}
