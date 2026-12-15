// Màn hình kết nối Google Calendar: cấp quyền → chọn lịch đọc giờ bận → xem giờ bận 7 ngày tới.
// Giờ bận chỉ là dữ liệu đầu vào cho thuật toán Python xếp lịch (AGENTS.md mục 3.4);
// màn hình này KHÔNG tự tạo/dời phiên nào.
import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/api_client.dart';
import '../core/responsive_layout.dart';
import '../core/theme.dart';
import '../providers/task_provider.dart';
import '../services/auth_service.dart';
import '../services/calendar_api.dart';
import '../services/lock_screen_service.dart';
import '../widgets/melbel_ui.dart';
import '../widgets/melbel_context_scene.dart';
import '../widgets/shimmer_loading.dart';

class CalendarConnectScreen extends StatefulWidget {
  const CalendarConnectScreen({super.key, this.api});

  /// Cho phép test truyền API giả vào.
  final CalendarApi? api;

  @override
  State<CalendarConnectScreen> createState() => _CalendarConnectScreenState();
}

class _CalendarConnectScreenState extends State<CalendarConnectScreen>
    with WidgetsBindingObserver {
  static const Duration _busyWindow = Duration(days: 7);

  late final CalendarApi _api = widget.api ?? CalendarApi();
  final AppLinks _appLinks = AppLinks();
  StreamSubscription<Uri>? _linkSub;

  bool _loading = true;
  bool _working = false;
  bool _waitingForBrowser = false;
  bool _needsReconnect = false;
  String? _error;

  static bool _looksLikeReconnectError(String? message) {
    final lower = (message ?? '').toLowerCase();
    return lower.contains('kết nối lại') ||
        lower.contains('hết hạn') ||
        lower.contains('cấp lại quyền') ||
        lower.contains('reconnect');
  }
  CalendarConnection? _connection;
  List<CalendarItem> _calendars = const [];
  Set<String> _selectedReadIds = {};
  List<CalendarBusyEvent> _busyEvents = const [];
  final Set<String> _autoProvisionedWriteConnections = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Nhận proplan://calendar/connected?connection_id=... khi trình duyệt trả về app.
    _linkSub = _appLinks.uriLinkStream.listen(_onDeepLink);
    _refresh();
  }

  @override
  void dispose() {
    MelbelSnackBarGuard.invalidateOwner(this);
    WidgetsBinding.instance.removeObserver(this);
    _linkSub?.cancel();
    super.dispose();
  }

  /// Dự phòng: user tự bấm Back từ trình duyệt (không có deep link) → vẫn
  /// kiểm tra lại xem kết nối đã được tạo chưa.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _waitingForBrowser) {
      _waitingForBrowser = false;
      _refresh();
    }
  }

  void _onDeepLink(Uri uri) {
    if (uri.scheme != 'proplan' || uri.host != 'calendar') return;
    _waitingForBrowser = false;
    _refresh(preferredConnectionId: uri.queryParameters['connection_id']);
  }

  Future<void> _refresh({String? preferredConnectionId}) async {
    setState(() {
      _loading = true;
      _error = null;
      _needsReconnect = false;
    });
    try {
      // Kết nối đã ngắt thì coi như chưa kết nối; needs_reconnect (quyền bị
      // thu hồi/hết hạn) vẫn hiện để user biết tình trạng và kết nối lại.
      final connections = (await _api.listConnections())
          .where((c) => c.state != 'disconnected')
          .toList();
      CalendarConnection? connection;
      if (connections.isNotEmpty) {
        connection = connections.firstWhere(
          (c) => c.connectionId == preferredConnectionId,
          orElse: () => connections.firstWhere(
            (c) => c.state == 'connected',
            orElse: () => connections.last,
          ),
        );
      }
      var calendars = const <CalendarItem>[];
      if (connection != null && connection.state == 'connected') {
        calendars = await _api.listCalendars(connection.connectionId);
        if (calendars.isNotEmpty &&
            connection.writeCalendarId == null &&
            _autoProvisionedWriteConnections.add(connection.connectionId)) {
          connection = await _autoEnableTwoWaySync(connection, calendars);
        }
      }
      if (!mounted) return;
      final writeId = connection?.writeCalendarId;
      final dedicatedIds = calendars
          .where(
              (c) => isDedicatedFocusWriteCalendar(c, writeCalendarId: writeId))
          .map((c) => c.id)
          .toSet();
      setState(() {
        _connection = connection;
        _calendars = calendars;
        _selectedReadIds = {
          ...?connection?.readCalendarIds
              .where((id) => !dedicatedIds.contains(id)),
        };
      });
      await _loadBusyEvents();
    } on ApiException catch (e) {
      if (mounted) {
        setState(() {
          _error = e.message;
          _needsReconnect = e.requiresCalendarReconnect;
        });
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _connect() async {
    setState(() {
      _working = true;
      _error = null;
      _needsReconnect = false;
    });
    unawaited(LockScreenService.instance.stopFocusPinning());
    try {
      final authUrl = await _api.startAuthorization();
      _waitingForBrowser = true;
      final opened =
          await launchUrl(authUrl, mode: LaunchMode.externalApplication);
      if (!opened && mounted) {
        _waitingForBrowser = false;
        setState(() => _error = 'Chưa mở được trình duyệt. Thử lại nhé.');
      }
    } on ApiException catch (e) {
      if (mounted) {
        setState(() {
          _error = e.message;
          _needsReconnect = e.requiresCalendarReconnect;
        });
      }
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _saveSelection() async {
    final connection = _connection;
    if (connection == null) return;
    setState(() {
      _working = true;
      _error = null;
      _needsReconnect = false;
    });
    try {
      final writeId = _pickWriteCalendarId();
      final dedicatedIds = _calendars
          .where(
              (c) => isDedicatedFocusWriteCalendar(c, writeCalendarId: writeId))
          .map((c) => c.id)
          .toSet();
      final filteredReadIds =
          _selectedReadIds.where((id) => !dedicatedIds.contains(id)).toList();
      final updated = await _api.saveSelection(
        connectionId: connection.connectionId,
        readCalendarIds: filteredReadIds,
        writeCalendarId: writeId,
      );
      if (!mounted) return;
      setState(() => _connection = updated);
      final before = connection.readCalendarIds.toSet();
      final after = updated.readCalendarIds.toSet();
      final readChanged =
          before.length != after.length || !before.containsAll(after);
      final task = readChanged ? context.read<TaskProvider?>() : null;
      try {
        await _loadBusyEvents();
        if (mounted && _connection == updated) {
          task?.reviewChangedCalendar(updated.connectionId, _busyEvents);
        }
      } finally {
        if (mounted && task != null) await task.refreshCalendarReviews();
      }
      if (mounted) {
        showMelbelSnackBar(
          context,
          'Đã lưu cấu hình đọc lịch bận & tự đẩy phiên lên Google Calendar.',
        );
      }
    } on ApiException catch (e) {
      if (mounted) {
        setState(() {
          _error = e.message;
          _needsReconnect = e.requiresCalendarReconnect;
        });
      }
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _syncNow() async {
    final connection = _connection;
    if (connection == null) return;
    setState(() {
      _working = true;
      _error = null;
      _needsReconnect = false;
    });
    try {
      final result = await _api.refreshConnection(connection.connectionId);
      if (!mounted) return;
      final refreshed = (await _api.listConnections())
          .where((c) => c.connectionId == connection.connectionId)
          .firstOrNull;
      if (!mounted) return;
      if (refreshed != null) {
        setState(() => _connection = refreshed);
      }
      await _loadBusyEvents();
      if (mounted) {
        showMelbelSnackBar(
          context,
          formatCalendarSyncSuccessMessage(result),
        );
      }
    } on ApiException catch (e) {
      if (mounted) {
        setState(() {
          _error = e.message;
          _needsReconnect = e.requiresCalendarReconnect;
        });
      }
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  /// Ngắt ngay, không hỏi lại (AGENTS.md mục 4: không dùng hộp thoại xác nhận).
  /// Lựa chọn lịch vẫn được Backend giữ, kết nối lại là dùng tiếp.
  Future<void> _disconnect() async {
    final connection = _connection;
    if (connection == null) return;
    setState(() {
      _working = true;
      _error = null;
      _needsReconnect = false;
    });
    try {
      await _api.disconnect(connection.connectionId);
      if (!mounted) return;
      setState(() {
        _connection = null;
        _calendars = const [];
        _busyEvents = const [];
      });
      showMelbelUndoSnackBar(
        context,
        owner: this,
        message:
            'Đã ngắt Google Calendar. Hoàn tác sẽ mở Google để cấp lại quyền.',
        onUndo: _undoDisconnect,
      );
    } on ApiException catch (e) {
      if (mounted) {
        setState(() {
          _error = e.message;
          _needsReconnect = e.requiresCalendarReconnect;
        });
      }
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  void _undoDisconnect() {
    if (!mounted) return;
    unawaited(_connect());
  }

  Future<CalendarConnection> _autoEnableTwoWaySync(
    CalendarConnection connection,
    List<CalendarItem> calendars,
  ) async {
    final autoWriteId = _pickWriteCalendarId(calendars: calendars);
    if (autoWriteId == null) return connection;
    final dedicatedIds = calendars
        .where((c) =>
            isDedicatedFocusWriteCalendar(c, writeCalendarId: autoWriteId))
        .map((c) => c.id)
        .toSet();
    var readIds = connection.readCalendarIds
        .where((id) => !dedicatedIds.contains(id))
        .toList(growable: false);
    if (readIds.isEmpty) {
      readIds = calendars
          .where((c) => c.primary && !dedicatedIds.contains(c.id))
          .map((c) => c.id)
          .toList(growable: false);
    }
    try {
      return await _api.saveSelection(
        connectionId: connection.connectionId,
        readCalendarIds: readIds,
        writeCalendarId: autoWriteId,
      );
    } catch (_) {
      return connection;
    }
  }

  /// Lịch ghi phiên Focus sau khi duyệt: giữ lựa chọn cũ nếu có, không thì
  /// lịch riêng ProPlan hoặc lịch chính (primary) có quyền ghi.
  String? _pickWriteCalendarId({List<CalendarItem>? calendars}) {
    final current = _connection?.writeCalendarId;
    if (current != null) return current;
    final list = calendars ?? _calendars;
    final writable = list.where((c) => c.canWrite).toList();
    if (writable.isEmpty) return null;
    final dedicated =
        writable.where((c) => isDedicatedFocusWriteCalendar(c)).firstOrNull;
    if (dedicated != null) return dedicated.id;
    return writable
        .firstWhere((c) => c.primary, orElse: () => writable.first)
        .id;
  }

  String? _safeFallbackEmail(BuildContext context) {
    try {
      return Provider.of<AuthService>(context, listen: false).user?['email']
          as String?;
    } on ProviderNotFoundException {
      return null;
    }
  }

  Future<void> _loadBusyEvents() async {
    final connection = _connection;
    if (connection == null ||
        connection.state != 'connected' ||
        connection.readCalendarIds.isEmpty) {
      if (mounted) setState(() => _busyEvents = const []);
      return;
    }
    final dedicatedIds = _calendars
        .where((c) => isDedicatedFocusWriteCalendar(
              c,
              writeCalendarId: connection.writeCalendarId,
            ))
        .map((c) => c.id)
        .toSet();
    final readIds = connection.readCalendarIds
        .where((id) => !dedicatedIds.contains(id))
        .toList(growable: false);
    if (readIds.isEmpty) {
      if (mounted) setState(() => _busyEvents = const []);
      return;
    }
    final from = DateTime.now();
    final to = from.add(_busyWindow);
    final all = <CalendarBusyEvent>[];
    for (final calendarId in readIds) {
      all.addAll(await _api.listBusyEvents(
        connectionId: connection.connectionId,
        googleCalendarId: calendarId,
        from: from,
        to: to,
      ));
    }
    all.sort((a, b) => a.startAt.compareTo(b.startAt));
    if (mounted) setState(() => _busyEvents = all);
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: const MelbelAppBar(
          title: 'Google Calendar',
          showBack: true,
          showGlobalActions: false,
          showTitleRays: false,
        ),
        body: _loading
            ? Padding(
                padding: MelbelLayout.pageInsets(context,
                    top: MelbelMetrics.pageTop, bottom: 24),
                child: const MelbelLoadingSkeleton(
                  cardCount: 2,
                  caption: 'Đang kiểm tra kết nối Google Calendar...',
                ),
              )
            : ListView(
                padding: MelbelLayout.pageInsets(context,
                    top: MelbelMetrics.pageTop, bottom: 28),
                children: [
                  if (_connection != null) ...[
                    const Center(
                        child: MelbelContextScene(
                            art: MelbelContextArt.calendar,
                            width: 180,
                            height: 112)),
                    const SizedBox(height: 12),
                  ],
                  if (_error != null) ...[
                    MelbelCard(
                      borderRadius: MelbelMetrics.cardRadius,
                      tone: MelbelCardTone.amber,
                      elevated: false,
                      flatSpecShadow: false,
                      child: Row(
                        children: [
                          Icon(Icons.cloud_off_outlined,
                              color: palette.amberInk),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              _error!,
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.copyWith(color: palette.onAmberSoft),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      children: [
                        if (_needsReconnect ||
                            _looksLikeReconnectError(_error))
                          TextButton.icon(
                            icon: const Icon(Icons.link_rounded),
                            onPressed: _working ? null : _connect,
                            label: const Text('Kết nối lại Google Calendar'),
                          ),
                        TextButton.icon(
                          icon: const Icon(Icons.refresh_rounded),
                          onPressed: _working ? null : _refresh,
                          label: const Text('Tải lại kết nối'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                  ],
                  if (_connection == null)
                    ..._buildNotConnected(context)
                  else
                    ..._buildConnected(context, _connection!),
                ],
              ),
      ),
    );
  }

  List<Widget> _buildNotConnected(BuildContext context) {
    final palette = context.melbel;
    return [
      const Center(
          child: MelbelStatusPill(
              label: 'Chưa kết nối',
              icon: Icons.radio_button_unchecked_rounded)),
      const SizedBox(height: 16),
      const Center(
          child: MelbelContextScene(
              art: MelbelContextArt.calendar,
              width: MelbelMetrics.sceneWidth,
              height: MelbelMetrics.sceneHeight)),
      const SizedBox(height: 16),
      Text('Lịch của bạn, cùng một nơi',
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.headlineSmall),
      const SizedBox(height: 8),
      Text('Xem giờ bận và đồng bộ phiên đã chốt.',
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodyMedium),
      const SizedBox(height: MelbelMetrics.sectionGap),
      MelbelCard(
        color: MelbelCalmSurface.warmCard(
          Theme.of(context).brightness == Brightness.dark,
        ),
        elevated: false,
        flatSpecShadow: false,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        child: const Column(children: [
          MelbelFlatRow(
              icon: Icons.calendar_today_outlined,
              title: 'Xem thời gian bận',
              showChevron: false),
          MelbelFlatDivider(indent: 36),
          MelbelFlatRow(
              icon: Icons.sync_rounded,
              title: 'Đồng bộ phiên đã chốt',
              showChevron: false),
          MelbelFlatDivider(indent: 36),
          MelbelFlatRow(
              icon: Icons.link_off_rounded,
              title: 'Chủ động ngắt kết nối',
              showChevron: false),
        ]),
      ),
      const SizedBox(height: 12),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Icon(
                Icons.info_outline_rounded,
                size: 16,
                color: palette.onSurfaceVariant,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Nếu Google hiện "Ứng dụng chưa được xác minh", chọn "Nâng cao" → "Đi tới ProPlan VA" khi dùng bản thử nghiệm.',
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: palette.onSurfaceVariant),
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: MelbelMetrics.sectionGap),
      PrimaryCta(
        label: 'Liên kết Google Calendar',
        onPressed: _working ? null : _connect,
      ),
      const SizedBox(height: 8),
      TextButton(
          onPressed: _working ? null : _refresh,
          child: const Text('Tải lại kết nối')),
    ];
  }

  List<Widget> _buildConnected(
    BuildContext context,
    CalendarConnection connection,
  ) {
    final textTheme = Theme.of(context).textTheme;
    final palette = context.melbel;
    final accountLabel = formatCalendarAccountLabel(
      connection.accountRef,
      fallbackEmail: _safeFallbackEmail(context),
    );
    if (connection.state != 'connected') {
      return [
        MelbelCard(
          tone: MelbelCardTone.amber,
          elevated: false,
          flatSpecShadow: false,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Mất quyền đọc lịch: $accountLabel',
                style: textTheme.titleMedium?.copyWith(
                  color: palette.onAmberSoft,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                'Chưa đọc được giờ bận · bạn vẫn có thể nhập giờ rảnh tay.',
                style: textTheme.bodySmall?.copyWith(
                  color: palette.onAmberSoft,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: MelbelMetrics.sectionGap),
        PrimaryCta(
          label: 'Kết nối lại Google Calendar',
          icon: Icons.refresh_rounded,
          onPressed: _working ? null : _connect,
        ),
        const SizedBox(height: 6),
        Center(
          child: TextButton(
            onPressed: _working ? null : _disconnect,
            child: const Text('Ngắt kết nối'),
          ),
        ),
      ];
    }
    final syncError = _syncError(connection);
    final readCalendars = _calendars
        .where((c) => !isDedicatedFocusWriteCalendar(
              c,
              writeCalendarId: connection.writeCalendarId,
            ))
        .toList(growable: false);
    final writeCalendars = _calendars
        .where((c) => isDedicatedFocusWriteCalendar(
              c,
              writeCalendarId: connection.writeCalendarId,
            ))
        .toList(growable: false);
    return [
      MelbelCard(
        tone: MelbelCardTone.sage,
        elevated: false,
        flatSpecShadow: false,
        child: Row(
          children: [
            Icon(Icons.check_circle_outline_rounded, color: palette.accentInk),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Đã kết nối: $accountLabel',
                style: textTheme.titleSmall?.copyWith(
                  color: palette.onSageSoft,
                ),
              ),
            ),
          ],
        ),
      ),
      const MelbelFlatDivider(),
      const MelbelSectionHeader('Đọc giờ bận từ lịch nào?'),
      for (final calendar in readCalendars) ...[
        CheckboxListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 4),
          value: _selectedReadIds.contains(calendar.id),
          title: Text(calendar.summary),
          subtitle: calendar.primary ? const Text('Lịch chính') : null,
          onChanged: _working
              ? null
              : (checked) => setState(() {
                    checked == true
                        ? _selectedReadIds.add(calendar.id)
                        : _selectedReadIds.remove(calendar.id);
                  }),
        ),
        const MelbelFlatDivider(),
      ],
      if (writeCalendars.isNotEmpty) ...[
        const SizedBox(height: 10),
        MelbelFlatRow(
          icon: Icons.event_available_outlined,
          title:
              'Tự đẩy phiên lên: ${writeCalendars.map((c) => c.summary).join(', ')}',
          subtitle: syncError ?? _syncSubtitle(connection),
          showChevron: false,
        ),
        const MelbelFlatDivider(),
      ] else if (connection.writeCalendarId != null) ...[
        const SizedBox(height: 10),
        MelbelFlatRow(
          icon: Icons.event_available_outlined,
          title: 'Đã bật đồng bộ 2 chiều sang Google Calendar',
          subtitle: syncError ?? _syncSubtitle(connection),
          showChevron: false,
        ),
        const MelbelFlatDivider(),
      ] else if (syncError != null)
        Text(syncError),
      if (syncError != null &&
          !_needsReconnect &&
          !_looksLikeReconnectError(_error))
        TextButton.icon(
          icon: const Icon(Icons.link_rounded),
          onPressed: _working ? null : _connect,
          label: const Text('Kết nối lại Google Calendar'),
        ),
      const SizedBox(height: 14),
      PrimaryCta(
        label: 'Lưu lịch đọc giờ bận',
        icon: Icons.check_rounded,
        onPressed: _working ? null : _saveSelection,
      ),
      const SizedBox(height: 8),
      SecondaryCta(
        key: const ValueKey('calendar-sync-now'),
        label: 'Đồng bộ ngay',
        icon: Icons.sync_rounded,
        onPressed: _working ? null : _syncNow,
      ),
      const SizedBox(height: MelbelMetrics.sectionGap),
      Text('Giờ bận 7 ngày tới', style: textTheme.titleSmall),
      const SizedBox(height: 8),
      if (connection.readCalendarIds.isEmpty)
        Text(
          'Chọn ít nhất 1 lịch rồi bấm Lưu để xem giờ bận.',
          style: textTheme.bodySmall?.copyWith(color: palette.onSurfaceVariant),
        )
      else if (_error != null)
        const Text('Chưa cập nhật được giờ bận.')
      else if (_busyEvents.isEmpty)
        Text(
          'Không có giờ bận nào trong 7 ngày tới.',
          style: textTheme.bodySmall?.copyWith(color: palette.onSurfaceVariant),
        )
      else
        for (final event in _busyEvents) _BusyEventRow(event: event),
      const SizedBox(height: MelbelMetrics.sectionGap),
      Center(
        child: TextButton.icon(
          onPressed: _working ? null : _disconnect,
          icon: const Icon(Icons.link_off_rounded),
          label: const Text('Ngắt kết nối Google Calendar'),
        ),
      ),
    ];
  }

  String? _syncError(CalendarConnection connection) {
    final health = connection.syncHealth;
    final failed = (health?['failed_jobs'] as num?)?.toInt() ?? 0;
    final lastError = (health?['last_error_code'] as String?)?.trim();
    if (failed <= 0 && (lastError == null || lastError.isEmpty)) return null;
    final detail = failed > 0 ? ' ($failed tác vụ chưa gửi được)' : '';
    return 'Đồng bộ gặp lỗi$detail. Hãy thử đồng bộ ngay hoặc kết nối lại.';
  }

  String _syncSubtitle(CalendarConnection connection) {
    final health = connection.syncHealth;
    if (health == null) {
      return 'Các phiên tập trung đã chốt tự động đồng bộ sang lịch này và không tính vào giờ bận.';
    }
    final queued = (health['queued_jobs'] as num?)?.toInt() ?? 0;
    final synced = (health['synced_links'] as num?)?.toInt() ?? 0;
    if (queued > 0) {
      return 'Đã đồng bộ $synced phiên · Còn $queued phiên chờ đẩy.';
    }
    return 'Đã đồng bộ $synced phiên · Không tính vào giờ bận.';
  }
}

class _BusyEventRow extends StatelessWidget {
  const _BusyEventRow({required this.event});

  final CalendarBusyEvent event;

  @override
  Widget build(BuildContext context) {
    // Không dùng locale 'vi' của intl vì app chưa initializeDateFormatting.
    const weekdays = ['T2', 'T3', 'T4', 'T5', 'T6', 'T7', 'CN'];
    String dayOf(DateTime t) =>
        '${weekdays[t.weekday - 1]} ${DateFormat('dd/MM').format(t)}';
    final day = dayOf(event.startAt);
    final sameDay = DateUtils.isSameDay(event.startAt, event.endAt);
    // Sự kiện qua ngày hôm sau: ghi rõ ngày kết thúc, tránh "03:30–02:30".
    final time = sameDay
        ? '${DateFormat.Hm().format(event.startAt)}–'
            '${DateFormat.Hm().format(event.endAt)}'
        : '${DateFormat.Hm().format(event.startAt)} → '
            '${DateFormat.Hm().format(event.endAt)} ${dayOf(event.endAt)}';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          SizedBox(
            width: 110,
            child: Text('$day\n$time',
                style: Theme.of(context).textTheme.bodySmall),
          ),
          Expanded(child: Text(event.title ?? 'Bận')),
        ],
      ),
    );
  }
}
