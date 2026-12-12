import 'package:flutter/material.dart';

/// Bảo vệ SnackBar Hoàn tác 5 giây đang hoạt động để không bị các toast thông
/// thường hoặc `clearSnackBars()` vô tình xóa mất cơ chế Hoàn tác duy nhất.
abstract final class MelbelSnackBarGuard {
  static int _activeUndoToken = 0;
  static DateTime? _activeUndoExpiresAt;
  static Object? _activeUndoOwner;

  static bool get hasActiveUndo {
    final expiresAt = _activeUndoExpiresAt;
    if (expiresAt == null) return false;
    if (!DateTime.now().isBefore(expiresAt)) {
      _activeUndoExpiresAt = null;
      _activeUndoOwner = null;
      return false;
    }
    return true;
  }

  static int markUndoStarted(Duration duration, {Object? owner}) {
    _activeUndoToken++;
    _activeUndoExpiresAt = DateTime.now().add(duration);
    _activeUndoOwner = owner;
    return _activeUndoToken;
  }

  static bool isUndoValid(int token, {Object? owner}) =>
      hasActiveUndo &&
      token == _activeUndoToken &&
      (owner == null || identical(_activeUndoOwner, owner));

  static void clearUndo([int? token]) {
    if (token == null || token == _activeUndoToken) {
      _activeUndoExpiresAt = null;
      _activeUndoOwner = null;
    }
  }

  static void invalidateOwner(
    Object owner, {
    ScaffoldMessengerState? messenger,
  }) {
    if (identical(_activeUndoOwner, owner)) {
      _activeUndoExpiresAt = null;
      _activeUndoOwner = null;
      messenger?.removeCurrentSnackBar();
    }
  }

  @visibleForTesting
  static void resetForTest() {
    _activeUndoToken = 0;
    _activeUndoExpiresAt = null;
    _activeUndoOwner = null;
  }
}

/// Chặn spam phản hồi khi người dùng bấm liên tục vào thẻ bị khóa hoặc
/// thao tác bị chặn; không áp dụng cho luồng Hoàn tác 5 giây.
abstract final class MelbelTapDebounce {
  static DateTime? _lastAt;
  static const _window = Duration(milliseconds: 350);

  static bool allow([DateTime? now]) {
    final current = now ?? DateTime.now();
    final last = _lastAt;
    if (last != null && current.difference(last) < _window) {
      return false;
    }
    _lastAt = current;
    return true;
  }

  @visibleForTesting
  static void resetForTest() => _lastAt = null;
}

/// Ẩn ngay mọi thông báo SnackBar đang hiển thị hoặc chờ trong hàng đợi
/// để tránh dồn ứ khi người dùng chuyển thao tác nhanh (tôn trọng Undo 5s).
void clearMelbelSnackBars(BuildContext context, {bool force = false}) {
  if (!force && MelbelSnackBarGuard.hasActiveUndo) return;
  ScaffoldMessenger.maybeOf(context)
    ?..removeCurrentSnackBar()
    ..clearSnackBars();
}

/// Hiển thị SnackBar trực tiếp qua [ScaffoldMessengerState] đã giữ trước khi
/// pop route, bảo vệ Undo 5s đang chạy nếu [ignoreIfUndoActive] là true.
void showMelbelSnackBarWithMessenger(
  ScaffoldMessengerState? messenger,
  String message, {
  Duration duration = const Duration(milliseconds: 2200),
  SnackBarAction? action,
  SnackBarBehavior? behavior,
  bool replaceCurrent = true,
  bool ignoreIfUndoActive = true,
}) {
  if (messenger == null) return;
  if (ignoreIfUndoActive && action == null && MelbelSnackBarGuard.hasActiveUndo) {
    return;
  }
  if (replaceCurrent) {
    messenger
      ..removeCurrentSnackBar()
      ..clearSnackBars();
  }
  messenger.showSnackBar(
    SnackBar(
      duration: duration,
      persist: false,
      actionOverflowThreshold: 0.45,
      behavior: behavior ?? SnackBarBehavior.floating,
      showCloseIcon: action == null,
      content: Text(
        message,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      action: action,
    ),
  );
}

/// Hiển thị thông báo SnackBar ngắn gọn, tự xóa thông báo cũ trước khi hiện
/// thông báo mới (không xếp hàng chồng chất) và luôn có nút đóng nhanh.
void showMelbelSnackBar(
  BuildContext context,
  String message, {
  Duration duration = const Duration(milliseconds: 2200),
  SnackBarAction? action,
  SnackBarBehavior? behavior,
  bool replaceCurrent = true,
  bool ignoreIfUndoActive = true,
}) {
  showMelbelSnackBarWithMessenger(
    ScaffoldMessenger.maybeOf(context),
    message,
    duration: duration,
    action: action,
    behavior: behavior,
    replaceCurrent: replaceCurrent,
    ignoreIfUndoActive: ignoreIfUndoActive,
  );
}

/// W3C COGA 5-second Undo SnackBar replacing cognitive-heavy confirm dialogs.
void showMelbelUndoSnackBar(
  BuildContext context, {
  required String message,
  required VoidCallback onUndo,
  String undoLabel = 'Hoàn tác',
  Duration duration = const Duration(seconds: 5),
  Object? owner,
}) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  final token = MelbelSnackBarGuard.markUndoStarted(duration, owner: owner);
  messenger
    ..removeCurrentSnackBar()
    ..clearSnackBars();
  final controller = messenger.showSnackBar(
    SnackBar(
      duration: duration,
      persist: false,
      actionOverflowThreshold: 0.45,
      behavior: SnackBarBehavior.floating,
      showCloseIcon: true,
      content: Text(
        message,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      action: SnackBarAction(
        label: undoLabel,
        onPressed: () {
          if (!MelbelSnackBarGuard.isUndoValid(token, owner: owner)) return;
          MelbelSnackBarGuard.clearUndo(token);
          if (!context.mounted) return;
          onUndo();
        },
      ),
    ),
  );
  controller.closed.whenComplete(() => MelbelSnackBarGuard.clearUndo(token));
}

/// Báo khi route mất vị trí trên cùng, kể cả khi push và pop cùng khung hình.
class MelbelRouteCoverSubscription {
  MelbelRouteCoverSubscription(this._onCovered);

  final VoidCallback _onCovered;
  ModalRoute<dynamic>? _route;
  bool _covered = false;

  void bind(ModalRoute<dynamic>? route) {
    if (route != _route) {
      dispose();
      _route = route;
      if (route != null) {
        MelbelSnackBarDismissObserver._addRouteListener(route, _sync);
        route.secondaryAnimation
          ?..addListener(_sync)
          ..addStatusListener(_onAnimationStatus);
      }
    }
    _sync();
  }

  void _onAnimationStatus(AnimationStatus _) => _sync();

  void _sync() {
    // Animation phát tín hiệu đồng bộ cho PageRoute. Khi pop, animation
    // vẫn có thể chạy ngược dù màn này đã lấy lại vị trí trên cùng.
    final covered = !(_route?.isCurrent ?? true);
    if (_covered == covered) return;
    _covered = covered;
    if (covered) _onCovered();
  }

  void dispose() {
    final route = _route;
    if (route == null) return;
    MelbelSnackBarDismissObserver._removeRouteListener(route, _sync);
    route.secondaryAnimation
      ?..removeListener(_sync)
      ..removeStatusListener(_onAnimationStatus);
    _route = null;
    _covered = false;
  }
}

/// Tự động ẩn thông báo SnackBar cũ ngay khi người dùng chuyển sang màn khác.
class MelbelSnackBarDismissObserver extends NavigatorObserver {
  MelbelSnackBarDismissObserver({this.scaffoldMessengerKey});

  final GlobalKey<ScaffoldMessengerState>? scaffoldMessengerKey;

  static final _routeListeners = <Route<dynamic>, Set<VoidCallback>>{};

  static void _addRouteListener(Route<dynamic> route, VoidCallback listener) {
    (_routeListeners[route] ??= {}).add(listener);
  }

  static void _removeRouteListener(Route<dynamic> route, VoidCallback listener) {
    final listeners = _routeListeners[route];
    if (listeners == null) return;
    listeners.remove(listener);
    if (listeners.isEmpty) _routeListeners.remove(route);
  }

  static void _notifyRouteListeners(Route<dynamic>? route) {
    final listeners = _routeListeners[route];
    if (listeners == null) return;
    for (final listener in listeners.toList()) {
      listener();
    }
  }

  void _clear(Route<dynamic>? route) {
    if (MelbelSnackBarGuard.hasActiveUndo) return;
    final keyed = scaffoldMessengerKey?.currentState;
    if (keyed != null) {
      keyed
        ..removeCurrentSnackBar()
        ..clearSnackBars();
      return;
    }
    final ctx = route?.navigator?.context;
    if (ctx != null) {
      ScaffoldMessenger.maybeOf(ctx)
        ?..removeCurrentSnackBar()
        ..clearSnackBars();
    }
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    _notifyRouteListeners(previousRoute);
    _clear(route);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPop(route, previousRoute);
    _notifyRouteListeners(previousRoute);
    _clear(previousRoute ?? route);
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    super.didReplace(newRoute: newRoute, oldRoute: oldRoute);
    _notifyRouteListeners(oldRoute);
    _clear(newRoute ?? oldRoute);
  }
}
