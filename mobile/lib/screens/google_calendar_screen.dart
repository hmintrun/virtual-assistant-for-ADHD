import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/api_client.dart';
import '../core/responsive_layout.dart';
import '../core/theme.dart';
import '../services/auth_service.dart';
import '../services/calendar_api.dart';
import '../services/google_calendar_api.dart';
import '../services/lock_screen_service.dart';
import '../widgets/melbel_artwork.dart';
import '../widgets/melbel_ui.dart';

class GoogleCalendarScreen extends StatefulWidget {
  const GoogleCalendarScreen({super.key});

  @override
  State<GoogleCalendarScreen> createState() => _GoogleCalendarScreenState();
}

class _GoogleCalendarScreenState extends State<GoogleCalendarScreen>
    with WidgetsBindingObserver {
  final _api = GoogleCalendarApi(ApiClient());
  List<Map<String, dynamic>> _connections = [];
  bool _loading = false;
  bool _pendingConsent = false;
  bool _needsReconnect = false;
  String? _error;

  static bool _looksLikeReconnectError(String? message) {
    final lower = (message ?? '').toLowerCase();
    return lower.contains('kết nối lại') ||
        lower.contains('hết hạn') ||
        lower.contains('cấp lại quyền') ||
        lower.contains('reconnect');
  }
  final Set<String> _autoProvisionedConnections = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _pendingConsent) _load();
  }

  Future<void> _perform(Future<void> Function() operation) async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
      _needsReconnect = false;
    });
    try {
      await operation();
    } on ApiException catch (error) {
      if (mounted) {
        setState(() {
          _error = error.message;
          _needsReconnect = error.requiresCalendarReconnect;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = 'Chưa mở được Google Calendar. Hãy thử lại.';
          _needsReconnect = false;
        });
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _readConnections() async {
    var items = await _api.connections();
    var didAutoProvision = false;
    for (final item in items) {
      final id = item['connection_id'] as String?;
      if (id != null &&
          item['connection_state'] == 'connected' &&
          item['write_calendar_id'] == null &&
          _autoProvisionedConnections.add(id)) {
        if (await _autoConfigureWriteCalendar(item)) {
          didAutoProvision = true;
        }
      }
    }
    if (didAutoProvision) {
      items = await _api.connections();
    }
    if (!mounted) return;
    setState(() {
      _connections = items
          .where((item) => item['connection_state'] != 'disconnected')
          .toList();
      if (_connections.any((item) => item['connection_state'] == 'connected')) {
        _pendingConsent = false;
      }
    });
  }

  Future<bool> _autoConfigureWriteCalendar(
    Map<String, dynamic> connection,
  ) async {
    final id = connection['connection_id'] as String?;
    if (id == null || id.isEmpty) return false;
    try {
      final cals = await _api.calendars(id);
      if (cals.isEmpty) return false;
      final writable = cals
          .where((c) =>
              c['access_role'] == 'owner' || c['access_role'] == 'writer')
          .toList(growable: false);
      final dedicated = writable
          .where((c) => isDedicatedFocusWriteCalendar(CalendarItem.fromJson(c)))
          .firstOrNull;
      final writeId = dedicated?['id'] as String?;
      final dedicatedIds = {
        for (final item in cals)
          if (item['primary'] != true &&
              isDedicatedFocusWriteCalendar(CalendarItem.fromJson(item)))
            item['id'] as String,
      };
      var readIds = [
        for (final rawId in (connection['read_calendar_ids'] as List? ?? []))
          if (rawId is String && !dedicatedIds.contains(rawId)) rawId,
      ];
      if (readIds.isEmpty) {
        readIds = [
          for (final item in cals)
            if (item['primary'] == true &&
                item['id'] is String &&
                !dedicatedIds.contains(item['id']))
              item['id'] as String,
        ];
      }
      final preview = await _api.previewWriteCalendar(
        id,
        readIds,
        writeId,
        createCalendar: writeId == null,
      );
      await _api.confirmPreview(preview);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _load() => _perform(_readConnections);

  Future<void> _connect() => _perform(() async {
        unawaited(LockScreenService.instance.stopFocusPinning());
        final uri = await _api.authorize(
            returnTarget: kIsWeb
                ? Uri.base
                    .replace(query: '', fragment: '/google-calendar')
                    .toString()
                : null);
        if (!mounted) return;
        setState(() => _pendingConsent = true);
        if (!await launchUrl(uri,
            mode: LaunchMode.externalApplication, webOnlyWindowName: '_self')) {
          if (mounted) setState(() => _pendingConsent = false);
          throw const ApiException('Chưa mở được trang cấp quyền Google.');
        }
      });

  Future<void> _open(Map<String, dynamic> connection) async {
    final disconnected = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) =>
            _GoogleCalendarAccount(api: _api, connection: connection),
      ),
    );
    if (!mounted) return;
    await _load();
    if (disconnected == true && mounted) {
      showMelbelUndoSnackBar(
        context,
        message: 'Đã ngắt Google Calendar. Hoàn tác sẽ mở Google để cấp lại quyền.',
        onUndo: () => unawaited(_connect()),
      );
    }
  }

  String _connectionSubtitle(Map<String, dynamic> connection) {
    if (connection['connection_state'] != 'connected') {
      return 'Cần cấp lại quyền';
    }
    final health = connection['sync_health'];
    if (health is Map) {
      final lastError = health['last_error_code'] as String?;
      final failed = (health['failed_jobs'] as num?)?.toInt() ?? 0;
      final queued = (health['queued_jobs'] as num?)?.toInt() ?? 0;
      final synced = (health['synced_links'] as num?)?.toInt() ?? 0;
      if ((lastError != null && lastError.isNotEmpty) || failed > 0) {
        return 'Lỗi quyền đồng bộ — Kết nối lại';
      }
      if (queued > 0) {
        return 'Đã đồng bộ $synced phiên · Còn $queued phiên chờ đẩy';
      }
      return 'Đã đồng bộ $synced phiên với Google Calendar';
    }
    return connection['write_calendar_id'] == null
        ? 'Chưa bật lịch đẩy phiên'
        : 'Tự đẩy phiên lên Google Calendar';
  }

  String? _safeEmail(BuildContext context) {
    try {
      return Provider.of<AuthService>(context, listen: false).user?['email']
          as String?;
    } on ProviderNotFoundException {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 2.0;
    final bodyInsets = MelbelLayout.pageInsets(
      context,
      top: 18,
      bottom: 28,
    );
    final ink = MelbelCalmSurface.ink(isDark);
    final purpleIcon =
        isDark ? palette.accentInk : const Color(0xFF8754C6);
    final goldIcon =
        isDark ? palette.amberInk : const Color(0xFF8A650A);

    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: const MelbelAppBar(
          title: 'Google Calendar',
          showBack: true,
          showAccountAction: false,
          showTitleRays: false,
        ),
        body: Stack(
          children: [
            Positioned.fill(
              child: IgnorePointer(
                child: RepaintBoundary(
                  child: CustomPaint(
                    painter: MelbelBottomWavePainter(isDark: isDark),
                  ),
                ),
              ),
            ),
            SafeArea(
              child: ListView(
                padding: EdgeInsets.zero,
                children: [
                  if (!_loading && _error == null && _connections.isEmpty)
                    MelbelWaveHeroBand(
                      height: (173 * (dpr > 0 ? 1.0 : 1.0)),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(22, 16, 8, 8),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Expanded(
                              child: Text(
                                'Đồng bộ lịch\nGoogle',
                                style: theme.textTheme.headlineMedium?.copyWith(
                                  fontSize: 28,
                                  fontWeight: FontWeight.w700,
                                  height: 1.15,
                                  color: ink,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            const MelbelCalendarHeroArt(
                              width: 184,
                              height: 142,
                              assetPath: MelbelAssets.calendarCat,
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
                        if (_loading)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(999),
                              child: const LinearProgressIndicator(minHeight: 6),
                            ),
                          ),
                        if (_error != null) ...[
                          MelbelCard(
                            borderRadius: MelbelMetrics.cardRadius,
                            tone: MelbelCardTone.amber,
                            elevated: false,
                            flatSpecShadow: false,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(
                                      Icons.cloud_off_outlined,
                                      color: palette.amberInk,
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(child: Text(_error!)),
                                  ],
                                ),
                                if (_needsReconnect ||
                                    _looksLikeReconnectError(_error)) ...[
                                  const SizedBox(height: 8),
                                  TextButton.icon(
                                    onPressed: _loading ? null : _connect,
                                    icon: const Icon(Icons.link_rounded),
                                    label: const Text(
                                        'Kết nối lại Google Calendar'),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(height: 12),
                        ],
                        if (_pendingConsent) ...[
                          const MelbelCard(
                            borderRadius: MelbelMetrics.cardRadius,
                            tone: MelbelCardTone.sage,
                            elevated: false,
                            flatSpecShadow: false,
                            child: Text(
                              'Sau khi cấp quyền trên Google, quay lại và tải lại kết nối.',
                            ),
                          ),
                          const SizedBox(height: 12),
                        ],
                        if (!_loading &&
                            _error == null &&
                            _connections.isEmpty) ...[
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 4,
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Padding(
                                  padding: const EdgeInsets.only(top: 3),
                                  child: Icon(
                                    Icons.event_available_rounded,
                                    size: 24,
                                    color: purpleIcon,
                                  ),
                                ),
                                const SizedBox(width: 16),
                                Expanded(
                                  child: Text(
                                    'Kết nối Google Calendar để xem lịch bận và đồng bộ các phiên đã chốt.',
                                    style: theme.textTheme.bodyLarge?.copyWith(
                                      fontSize: 16.5,
                                      height: 1.38,
                                      color: ink,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 16),
                          const MelbelFlatDivider(),
                          const SizedBox(height: 16),
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 4,
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Padding(
                                  padding: const EdgeInsets.only(top: 3),
                                  child: Icon(
                                    Icons.info_outline_rounded,
                                    size: 24,
                                    color: goldIcon,
                                  ),
                                ),
                                const SizedBox(width: 16),
                                Expanded(
                                  child: Text.rich(
                                    const TextSpan(
                                      children: [
                                        TextSpan(text: 'Nếu Google hiện “'),
                                        TextSpan(
                                          text: 'Ứng dụng chưa được xác minh',
                                          style: TextStyle(
                                              fontWeight: FontWeight.w700),
                                        ),
                                        TextSpan(text: '”, chọn “'),
                                        TextSpan(
                                          text: 'Nâng cao',
                                          style: TextStyle(
                                              fontWeight: FontWeight.w700),
                                        ),
                                        TextSpan(text: '” → “'),
                                        TextSpan(
                                          text: 'Đi tới ProPlan VA',
                                          style: TextStyle(
                                              fontWeight: FontWeight.w700),
                                        ),
                                        TextSpan(
                                            text:
                                                '” khi dùng bản thử nghiệm.'),
                                      ],
                                    ),
                                    style: theme.textTheme.bodyLarge?.copyWith(
                                      fontSize: 16.5,
                                      height: 1.38,
                                      color: ink,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 28),
                        ],
                        for (final connection in _connections)
                          Container(
                            decoration: BoxDecoration(
                              border: Border(
                                bottom: BorderSide(
                                  color: palette.hairline,
                                  width: 1,
                                ),
                              ),
                            ),
                            child: ListTile(
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 4,
                                vertical: 6,
                              ),
                              leading: Container(
                                width: 40,
                                height: 40,
                                decoration: BoxDecoration(
                                  color: palette.sageSoft,
                                  borderRadius: BorderRadius.circular(14),
                                ),
                                child: Icon(
                                  Icons.calendar_month_outlined,
                                  color: palette.accentInk,
                                ),
                              ),
                              title: Text(
                                formatCalendarAccountLabel(
                                  connection['account_ref'] as String?,
                                  fallbackEmail: _safeEmail(context),
                                ),
                                style: Theme.of(context)
                                    .textTheme
                                    .titleSmall
                                    ?.copyWith(fontWeight: FontWeight.w700),
                              ),
                              subtitle: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(_connectionSubtitle(connection)),
                                  if (connection['connection_state'] !=
                                          'connected' ||
                                      _looksLikeReconnectError(
                                          _connectionSubtitle(connection)))
                                    TextButton.icon(
                                      style: TextButton.styleFrom(
                                        padding: EdgeInsets.zero,
                                        minimumSize: const Size(48, 36),
                                      ),
                                      onPressed: _loading ? null : _connect,
                                      icon: const Icon(
                                        Icons.link_rounded,
                                        size: 16,
                                      ),
                                      label: const Text('Kết nối lại'),
                                    ),
                                ],
                              ),
                              trailing: Icon(
                                Icons.chevron_right_rounded,
                                color: palette.onSurfaceVariant,
                              ),
                              onTap: _loading
                                  ? null
                                  : connection['connection_state'] ==
                                          'connected'
                                      ? () => _open(connection)
                                      : _connect,
                            ),
                          ),
                        if (_connections.isNotEmpty) const SizedBox(height: 12),
                        if (_pendingConsent) ...[
                          PrimaryCta(
                            label: 'Kiểm tra quyền đã cấp',
                            borderRadius: 18,
                            height: 50,
                            onPressed: _loading ? null : _load,
                          ),
                          const SizedBox(height: 10),
                          SecondaryCta(
                            label: 'Mở lại trang cấp quyền',
                            borderRadius: 18,
                            height: 50,
                            onPressed: _loading ? null : _connect,
                          ),
                        ] else ...[
                          PrimaryCta(
                            label: _connections.isEmpty
                                ? 'Liên kết Google Calendar'
                                : 'Liên kết thêm tài khoản',
                            borderRadius: 18,
                            height: 50,
                            onPressed: _loading ? null : _connect,
                          ),
                          const SizedBox(height: 10),
                          SecondaryCta(
                            label: 'Tải lại kết nối',
                            borderRadius: 18,
                            height: 50,
                            onPressed: _loading ? null : _load,
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _GoogleCalendarAccount extends StatefulWidget {
  const _GoogleCalendarAccount({required this.api, required this.connection});
  final GoogleCalendarApi api;
  final Map<String, dynamic> connection;

  @override
  State<_GoogleCalendarAccount> createState() => _GoogleCalendarAccountState();
}

class _GoogleCalendarAccountState extends State<_GoogleCalendarAccount> {
  String get _id => widget.connection['connection_id'] as String;
  List<Map<String, dynamic>> _calendars = [];
  List<Map<String, dynamic>> _events = [];
  String? _selected;
  late String? _writeId = widget.connection['write_calendar_id'] as String?;
  String? _error;
  bool _busy = false;
  late bool _needsReconnect =
      widget.connection['connection_state'] != 'connected';
  bool _loadedEvents = false;
  late DateTime _day;

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _day = DateTime(now.year, now.month, now.day);
    _loadCalendars();
  }

  Future<void> _perform(Future<void> Function() operation) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _needsReconnect = false;
    });
    try {
      await operation();
    } on ApiException catch (error) {
      if (mounted) {
        setState(() {
          _error = error.message;
          _needsReconnect = error.requiresCalendarReconnect;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = 'Chưa tải được dữ liệu lịch. Hãy thử lại.';
          _needsReconnect = false;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _reconnect() => _perform(() async {
        final uri = await widget.api.authorize(
          returnTarget: kIsWeb
              ? Uri.base
                  .replace(query: '', fragment: '/google-calendar')
                  .toString()
              : null,
        );
        if (!await launchUrl(
          uri,
          mode: LaunchMode.externalApplication,
          webOnlyWindowName: '_self',
        )) {
          throw const ApiException('Chưa mở được trang cấp quyền Google.');
        }
      });

  Future<void> _loadCalendars() => _perform(_readCalendars);

  Future<void> _readCalendars() async {
    final items = await widget.api.calendars(_id);
    if (!mounted) return;
    setState(() {
      _calendars = items;
      _writeId = items
          .where((item) => item['selected_for_write'] == true)
          .firstOrNull?['id'] as String?;
      if (!items.any((item) => item['id'] == _selected)) {
        _selected = items.firstOrNull?['id'] as String?;
      }
    });
    await _readDay();
  }

  Future<void> _readDay() async {
    final calendarId = _selected;
    if (calendarId == null) return;
    final end = DateTime(_day.year, _day.month, _day.day + 1);
    final events = await widget.api.events(_id, calendarId, _day, end);
    if (mounted)
      setState(() {
        _events = events;
        _loadedEvents = true;
      });
  }

  Future<void> _pickDay() async {
    final day = await showDatePicker(
        context: context,
        initialDate: _day,
        firstDate: DateTime(2000),
        lastDate: DateTime(2100));
    if (mounted && day != null) _showDay(day: day);
  }

  Future<void> _showDay({String? calendarId, DateTime? day}) {
    setState(() {
      _selected = calendarId ?? _selected;
      _day = day ?? _day;
      _loadedEvents = false;
      _events = [];
    });
    return _perform(_readDay);
  }

  Future<void> _chooseWriteCalendar() async {
    final choice = await showModalBottomSheet<(String?, String)>(
      context: context,
      showDragHandle: true,
      builder: (sheet) => SafeArea(
          child: ListView(
        shrinkWrap: true,
        children: [
          const ListTile(title: Text('Chọn lịch ghi phiên')),
          for (final item in _calendars)
            if (item['access_role'] == 'owner' ||
                item['access_role'] == 'writer')
              ListTile(
                title: Text(item['summary'] as String? ?? 'Lịch Google'),
                onTap: () => Navigator.pop(sheet, (
                  item['id'] as String,
                  item['summary'] as String? ?? 'Lịch Google',
                )),
              ),
          ListTile(
            leading: const Icon(Icons.add),
            title: const Text('Lịch riêng ProPlan VA Focus'),
            onTap: () => Navigator.pop(sheet, (null, 'ProPlan VA Focus')),
          ),
        ],
      )),
    );
    if (!mounted || choice == null || choice.$1 == _writeId && _writeId != null)
      return;
    await _perform(() async {
      final dedicatedIds = {
        for (final item in _calendars)
          if (item['primary'] != true &&
              ((choice.$1 != null && item['id'] == choice.$1) ||
                  isDedicatedFocusWriteCalendar(
                    CalendarItem.fromJson(item),
                  )))
            item['id'] as String,
      };
      final readIds = [
        for (final id
            in (widget.connection['read_calendar_ids'] as List? ?? []))
          if (id is String && !dedicatedIds.contains(id)) id,
      ];
      final preview = await widget.api.previewWriteCalendar(
        _id,
        readIds,
        choice.$1,
        createCalendar: choice.$1 == null,
      );
      if (!mounted) return;
      final apply = await showModalBottomSheet<bool>(
        context: context,
        showDragHandle: true,
        isScrollControlled: true,
        builder: (sheet) => SafeArea(
            child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Ghi phiên vào ${choice.$2}',
                  style: Theme.of(sheet).textTheme.titleLarge),
              const SizedBox(height: 8),
              const Text('Các sự kiện đã đồng bộ sẽ ở lại lịch cũ.'),
              const SizedBox(height: 16),
              PrimaryCta(
                  label: 'Xác nhận lịch ghi',
                  onPressed: () => Navigator.pop(sheet, true)),
              TextButton(
                  onPressed: () => Navigator.pop(sheet),
                  child: const Text('Quay lại')),
            ],
          ),
        )),
      );
      if (apply != true || !mounted) return;
      await widget.api.confirmPreview(preview);
      if (!mounted) return;
      showMelbelSnackBar(context, 'Đã cập nhật lịch ghi phiên.');
      await _readCalendars();
    });
  }

  String _when(BuildContext context, Object? value) {
    final time = value is String ? DateTime.tryParse(value)?.toLocal() : null;
    if (time == null) return '—';
    final labels = MaterialLocalizations.of(context);
    return '${labels.formatShortDate(time)} ${labels.formatTimeOfDay(TimeOfDay.fromDateTime(time), alwaysUse24HourFormat: true)}';
  }

  @override
  Widget build(BuildContext context) {
    final write =
        _calendars.where((item) => item['id'] == _writeId).firstOrNull;
    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: const MelbelAppBar(
          title: 'Lịch đã liên kết',
          showBack: true,
          showTitleRays: false,
        ),
        body: SafeArea(
          child: ListView(
            padding: MelbelLayout.pageInsets(context,
                top: MelbelMetrics.pageTop, bottom: 24),
            children: [
              if (_busy)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: const LinearProgressIndicator(minHeight: 6),
                  ),
                ),
              if (_error != null) ...[
                MelbelCard(
                  borderRadius: MelbelMetrics.cardRadius,
                  tone: MelbelCardTone.amber,
                  elevated: false,
                  flatSpecShadow: false,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(_error!),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        children: [
                          if (_needsReconnect ||
                              _GoogleCalendarScreenState
                                  ._looksLikeReconnectError(_error))
                            TextButton.icon(
                              onPressed: _busy ? null : _reconnect,
                              icon: const Icon(Icons.link_rounded),
                              label: const Text('Kết nối lại Google Calendar'),
                            ),
                          TextButton(
                            onPressed: _busy ? null : _loadCalendars,
                            child: const Text('Thử lại'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
              ],
              if (_calendars.isNotEmpty) ...[
                const MelbelSectionBanner(
                  title: 'Sự kiện theo ngày',
                  art: MelbelSectionArt.happyMelbel,
                ),
                const SizedBox(height: 12),
                MelbelCard(
                  borderRadius: MelbelMetrics.cardRadius,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 6,
                  ),
                  child: DropdownButton<String>(
                    isExpanded: true,
                    underline: const SizedBox.shrink(),
                    value: _selected,
                    items: [
                      for (final calendar in _calendars)
                        DropdownMenuItem(
                          value: calendar['id'] as String,
                          child: Text(
                            calendar['summary'] as String? ?? 'Lịch Google',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged:
                        _busy ? null : (value) => _showDay(calendarId: value),
                  ),
                ),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    icon: const Icon(Icons.today_outlined),
                    label: Text(
                      MaterialLocalizations.of(context).formatFullDate(_day),
                    ),
                    onPressed: _busy ? null : _pickDay,
                  ),
                ),
                if (_loadedEvents && _events.isEmpty && _error == null)
                  const MelbelCard(
                    borderRadius: MelbelMetrics.cardRadius,
                    child: Text('Không có sự kiện trong ngày đã chọn.'),
                  ),
                for (final event in _events)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: MelbelCard(
                      borderRadius: MelbelMetrics.cardRadius,
                      padding: EdgeInsets.zero,
                      child: ListTile(
                        title: Text(
                          event['title'] as String? ?? 'Sự kiện không tiêu đề',
                          style: Theme.of(context)
                              .textTheme
                              .titleSmall
                              ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        subtitle: Text(
                          '${_when(context, event['start_at'])} – ${_when(context, event['end_at'])}',
                        ),
                      ),
                    ),
                  ),
              ],
              const SizedBox(height: 16),
              MelbelCard(
                borderRadius: MelbelMetrics.cardRadius,
                tone: MelbelCardTone.sage,
                child: Text(
                  _writeId == null
                      ? 'Chưa chọn lịch ghi phiên'
                      : 'Lịch ghi phiên: ${write?['summary'] ?? _writeId}',
                ),
              ),
              const SizedBox(height: 12),
              SecondaryCta(
                label: 'Chọn lịch ghi',
                onPressed: _busy ? null : _chooseWriteCalendar,
              ),
              const SizedBox(height: 8),
              SecondaryCta(
                label: 'Đồng bộ ngay',
                icon: Icons.sync_rounded,
                onPressed: _busy
                    ? null
                    : () {
                        final messenger = ScaffoldMessenger.of(context);
                        unawaited(_perform(() async {
                          final result = await widget.api.refreshConnection(_id);
                          await _readDay();
                          showMelbelSnackBarWithMessenger(
                            messenger,
                            formatCalendarSyncSuccessMessage(result),
                          );
                        }));
                      },
              ),
              const SizedBox(height: 6),
              TextButton(
                onPressed: _busy
                    ? null
                    : () => _perform(() async {
                          await widget.api.disconnect(_id);
                          if (mounted) Navigator.pop(context, true);
                        }),
                child: const Text('Ngắt kết nối'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
