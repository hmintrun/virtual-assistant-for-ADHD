import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/api_client.dart';

enum StreakDayKind { done, freeze, repair }

@immutable
class StreakDayRecord {
  const StreakDayRecord({
    required this.kind,
    this.minutes = 0,
  });

  final StreakDayKind kind;
  final int minutes;

  Map<String, dynamic> toJson() => {
        'kind': kind.name,
        'minutes': minutes,
      };

  static StreakDayRecord? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final kindName = raw['kind'] as String?;
    final kind = StreakDayKind.values.cast<StreakDayKind?>().firstWhere(
          (value) => value?.name == kindName,
          orElse: () => null,
        );
    if (kind == null) return null;
    return StreakDayRecord(
      kind: kind,
      minutes: (raw['minutes'] as num?)?.toInt() ?? 0,
    );
  }
}

@immutable
class StreakTier {
  const StreakTier({
    required this.level,
    required this.minDays,
    required this.nextTarget,
    required this.name,
    required this.description,
    required this.whisper,
  });

  final int level;
  final int minDays;
  final int nextTarget;
  final String name;
  final String description;
  final String whisper;
}

@immutable
class MelbelMonthlyOutfit {
  const MelbelMonthlyOutfit({
    required this.month,
    required this.name,
    required this.description,
  });

  final int month;
  final String name;
  final String description;

  int get requiredDays => month * 30;
  String get shortLabel => 'Th$month';
  String get assetPath =>
      'assets/melbel_outfits/outfit_${month.toString().padLeft(2, '0')}.svg';
}

@immutable
class StreakCelebrationEvent {
  const StreakCelebrationEvent({
    required this.streakDays,
    required this.minutesAdded,
    required this.justUnlocked,
    required this.restoredFromRepair,
    required this.earnedFreeze,
    required this.evolved,
    required this.tier,
  });

  final int streakDays;
  final int minutesAdded;
  final bool justUnlocked;
  final bool restoredFromRepair;
  final bool earnedFreeze;
  final bool evolved;
  final StreakTier tier;
}

/// Manages "Nhịp cùng Melbel" focus streaks with a 3-day unlock threshold
/// and 3-tier ADHD-safe psychological protection (Auto-Freeze, 24h Repair,
/// and non-judgmental Soft Reset keeping month & record stats).
class StreakProvider extends ChangeNotifier {
  StreakProvider({
    required String ownerId,
    ApiClient? api,
    DateTime Function()? now,
  })  : _ownerId = ownerId,
        _api = api,
        _now = now ?? DateTime.now;

  static const int unlockDays = 3;
  static const int minFocusSeconds = 120;
  static const int maxFreeze = 2;
  static const int maxRepairsPerMonth = 2;

  static const List<StreakTier> tiers = [
    StreakTier(
      level: 1,
      minDays: 3,
      nextTarget: 7,
      name: 'Mở chuỗi · Vào guồng',
      description:
          'Mở khóa sau 3 ngày · Kích hoạt Khiên ngủ nướng & Nối lại nhịp 24h',
      whisper:
          'Chuỗi đã sáng rồi! Khiên ngủ nướng và Nối lại nhịp 24h đã sẵn sàng bảo vệ bạn.',
    ),
    StreakTier(
      level: 2,
      minDays: 7,
      nextTarget: 14,
      name: 'Trọn tuần',
      description: 'Vầng lavender + 2 lá mầm xanh · Thưởng +1 Khiên',
      whisper: 'Trọn vẹn cả tuần đồng hành cùng nhau rồi đấy, tự hào quá!',
    ),
    StreakTier(
      level: 3,
      minDays: 14,
      nextTarget: 30,
      name: 'Bền bỉ',
      description: 'Vầng trăng đôi dịu mắt + ánh sao nhỏ',
      whisper: 'Hai tuần đều đặn! Bạn không cần hoàn hảo, chỉ cần quay lại.',
    ),
    StreakTier(
      level: 4,
      minDays: 30,
      nextTarget: 100,
      name: 'Bạn tri kỷ',
      description: 'Hào quang tri kỷ + nơ sao nhỏ (tự do bật/tắt)',
      whisper: '30+ ngày bên nhau — Melbel luôn ở đây dù ngày bận hay rảnh!',
    ),
    StreakTier(
      level: 5,
      minDays: 100,
      nextTarget: 100,
      name: 'Đồng hành bền vững',
      description: 'Vầng sao đêm rực rỡ cùng Melbel',
      whisper: '100+ ngày đồng hành — một thói quen thật dịu dàng và bền bỉ!',
    ),
  ];

  static const List<MelbelMonthlyOutfit> monthlyOutfits = [
    MelbelMonthlyOutfit(
      month: 1,
      name: 'Khăn Len Khởi Đầu',
      description: 'Mũ len tím ấm áp kèm khăn choàng sọc mật ong.',
    ),
    MelbelMonthlyOutfit(
      month: 2,
      name: 'Mũ Nồi & Nơ Tím',
      description: 'Mũ nồi nghệ sĩ cùng chiếc nơ vàng tinh nghịch.',
    ),
    MelbelMonthlyOutfit(
      month: 3,
      name: 'Hoa Chuông Vàng',
      description: 'Hoa cúc vàng nở rộ cùng chuông nhỏ leng keng.',
    ),
    MelbelMonthlyOutfit(
      month: 4,
      name: 'Ô Mây Nhỏ',
      description: 'Áo mưa bơ vàng và chiếc dù tím che nắng mưa.',
    ),
    MelbelMonthlyOutfit(
      month: 5,
      name: 'Mũ Cói Nắng Hạ',
      description: 'Mũ cói rộng vành thắt nơ tím đón nắng đầu hè.',
    ),
    MelbelMonthlyOutfit(
      month: 6,
      name: 'Mũ Cử Nhân Melbel',
      description: 'Mũ tốt nghiệp tua vàng và cuộn bằng khen nhỏ.',
    ),
    MelbelMonthlyOutfit(
      month: 7,
      name: 'Phi Hành Gia Trăng',
      description: 'Mũ du hành trắng với ăng-ten vàng khám phá sao.',
    ),
    MelbelMonthlyOutfit(
      month: 8,
      name: 'Đèn Lồng Trung Thu',
      description: 'Cài trăng khuyết vàng và đèn ông sao tỏa sáng.',
    ),
    MelbelMonthlyOutfit(
      month: 9,
      name: 'Áo Choàng Học Giả',
      description: 'Kính tròn vàng dịu dàng bên cuốn sách mở.',
    ),
    MelbelMonthlyOutfit(
      month: 10,
      name: 'Phù Thủy Nhỏ',
      description: 'Mũ chóp tím đêm thu cùng đũa phép ánh sao.',
    ),
    MelbelMonthlyOutfit(
      month: 11,
      name: 'Bịt Tai Hoàng Hôn',
      description: 'Bịt tai bông kem ấm và áo choàng tím hoàng gia.',
    ),
    MelbelMonthlyOutfit(
      month: 12,
      name: 'Vương Miện Ngân Hà',
      description: 'Vương miện vàng rực rỡ và đôi cánh thiên thần.',
    ),
  ];

  static StreakProvider? maybeOf(
    BuildContext context, {
    bool listen = true,
  }) {
    try {
      return Provider.of<StreakProvider>(context, listen: listen);
    } on ProviderNotFoundException {
      return null;
    }
  }

  final String _ownerId;
  final ApiClient? _api;
  final DateTime Function() _now;

  bool _disposed = false;
  int _currentStreak = 0;
  int _longestStreak = 0;
  int _freezeCount = 1;
  int _repairsUsedThisMonth = 0;
  String? _repairMonthKey;
  String? _lastActiveDateKey;
  bool _repairPending = false;
  int _repairPreviousStreak = 0;
  String? _repairPendingDateKey;
  DateTime? _repairWindowEndsAt;
  bool _streakFrozen = false;
  bool _usedFreezeNotice = false;
  bool _warmupMissedNotice = false;
  bool _softResetNotice = false;
  bool _crownEnabled = true;
  bool _introDismissed = false;
  int? _equippedOutfitMonth;
  bool _restored = false;
  bool _syncing = false;
  Future<bool>? _inFlightSync;
  bool _resyncRequested = false;
  bool _repairing = false;
  bool _syncedFromBackend = false;
  String? _lastCelebratedDateKey;
  int? _lastCelebratedStreakDays;
  StreakCelebrationEvent? _pendingCelebration;
  final Map<String, StreakDayRecord> _dayRecords = {};

  String get _storageKey => 'proplan.streak.v1.$_ownerId';

  bool get isRestored => _restored;
  bool get isSyncing => _syncing;
  bool get isRepairing => _repairing;
  bool get syncedFromBackend => _syncedFromBackend;
  DateTime? get repairWindowEndsAt => _repairWindowEndsAt;
  bool get streakFrozen => _streakFrozen;
  bool get canRepairNow =>
      _repairPending && repairsLeftThisMonth > 0 && _api != null;
  int get currentStreak => _currentStreak;
  int get effectiveDisplayStreak =>
      _repairPending ? _repairPreviousStreak : _currentStreak;
  bool get isUnlocked => effectiveDisplayStreak >= unlockDays;
  int get longestStreak => _longestStreak;
  int get freezeCount => _freezeCount;
  int get repairsUsedThisMonth => _repairsUsedThisMonth;
  int get repairsLeftThisMonth =>
      math.max(0, maxRepairsPerMonth - _repairsUsedThisMonth);
  bool get repairPending => _repairPending;
  int get repairPreviousStreak => _repairPreviousStreak;
  bool get usedFreezeNotice => _usedFreezeNotice;
  bool get warmupMissedNotice => _warmupMissedNotice;
  bool get softResetNotice => _softResetNotice;
  bool get crownEnabled => _crownEnabled;
  bool get introDismissed => _introDismissed;
  StreakCelebrationEvent? get pendingCelebration => _pendingCelebration;
  int? get equippedOutfitMonth =>
      (_equippedOutfitMonth != null && isOutfitUnlocked(_equippedOutfitMonth!))
          ? _equippedOutfitMonth
          : null;

  int get bestStreakForUnlocks =>
      math.max(effectiveDisplayStreak, _longestStreak);

  bool isOutfitUnlocked(int month) =>
      month >= 1 && month <= 12 && bestStreakForUnlocks >= month * 30;

  int get unlockedOutfitCount =>
      monthlyOutfits.where((o) => isOutfitUnlocked(o.month)).length;

  bool get todayDone => dayStatus(_now()) == StreakDayKind.done;

  StreakTier get currentTier => tierFor(effectiveDisplayStreak);

  static StreakTier tierFor(int days) {
    if (days < unlockDays) {
      final safeDays = days.clamp(0, unlockDays - 1);
      final whisper = safeDays == 0
          ? 'Bắt đầu ngày đầu tiên để khởi động chuỗi 3 ngày cùng Melbel nhé!'
          : safeDays == 1
              ? 'Tốt lắm! Còn 2 ngày liên tiếp nữa để chính thức mở khóa Chuỗi.'
              : 'Còn 1 ngày nữa thôi là bạn chính thức mở khóa Chuỗi tập trung cùng Melbel!';
      return StreakTier(
        level: 0,
        minDays: 0,
        nextTarget: unlockDays,
        name: 'Khởi động ($safeDays/$unlockDays)',
        description:
            'Cần $unlockDays ngày tập trung liên tiếp để mở khóa chuỗi',
        whisper: whisper,
      );
    }
    var matched = tiers.first;
    for (final tier in tiers) {
      if (days >= tier.minDays) matched = tier;
    }
    return matched;
  }

  static String dateKey(DateTime day) =>
      '${day.year.toString().padLeft(4, '0')}-'
      '${day.month.toString().padLeft(2, '0')}-'
      '${day.day.toString().padLeft(2, '0')}';

  static String monthKey(DateTime day) =>
      '${day.year.toString().padLeft(4, '0')}-'
      '${day.month.toString().padLeft(2, '0')}';

  static DateTime? _parseDateKey(String? raw) {
    if (raw == null || raw.length != 10) return null;
    final parts = raw.split('-');
    if (parts.length != 3) return null;
    final y = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    final d = int.tryParse(parts[2]);
    if (y == null || m == null || d == null) return null;
    return DateTime(y, m, d);
  }

  static int _daysBetween(DateTime from, DateTime to) {
    final a = DateTime.utc(from.year, from.month, from.day);
    final b = DateTime.utc(to.year, to.month, to.day);
    return b.difference(a).inDays;
  }

  StreakDayKind? dayStatus(DateTime day) => _dayRecords[dateKey(day)]?.kind;

  int dayMinutes(DateTime day) => _dayRecords[dateKey(day)]?.minutes ?? 0;

  int activeDaysInMonth([DateTime? month]) {
    final target = month ?? _now();
    final prefix = monthKey(target);
    var count = 0;
    for (final entry in _dayRecords.entries) {
      if (entry.key.startsWith(prefix) &&
          entry.value.kind == StreakDayKind.done) {
        count++;
      }
    }
    return count;
  }

  int contiguousRunLength(DateTime day) {
    final normalized = DateUtils.dateOnly(day);
    if (!_isRibbonKind(dayStatus(normalized))) return 0;

    var start = normalized;
    while (_isRibbonKind(
        dayStatus(DateTime(start.year, start.month, start.day - 1)))) {
      start = DateTime(start.year, start.month, start.day - 1);
    }

    var end = normalized;
    while (_isRibbonKind(
        dayStatus(DateTime(end.year, end.month, end.day + 1)))) {
      end = DateTime(end.year, end.month, end.day + 1);
    }

    return _daysBetween(start, end) + 1;
  }

  bool isInUnlockedRibbon(DateTime day) =>
      contiguousRunLength(day) >= unlockDays;

  bool hasRibbonPrev(DateTime day) {
    if (!isInUnlockedRibbon(day)) return false;
    final prev = DateTime(day.year, day.month, day.day - 1);
    return _isRibbonKind(dayStatus(prev));
  }

  bool hasRibbonNext(DateTime day) {
    if (!isInUnlockedRibbon(day)) return false;
    final next = DateTime(day.year, day.month, day.day + 1);
    return _isRibbonKind(dayStatus(next));
  }

  static bool _isRibbonKind(StreakDayKind? kind) =>
      kind == StreakDayKind.done ||
      kind == StreakDayKind.freeze ||
      kind == StreakDayKind.repair;

  Future<void> restore() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_storageKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          _loadFromMap(decoded);
        }
      }
    } catch (_) {
      // Corrupt or unavailable SharedPreferences must not crash app launch.
    }

    final changed = _reconcileForDate(DateUtils.dateOnly(_now()));
    _restored = true;
    if (changed) {
      await _persist();
    }
    notifyListeners();
  }

  void _loadFromMap(Map<String, dynamic> json) {
    _currentStreak = (json['current_streak'] as num?)?.toInt() ?? 0;
    _longestStreak = (json['longest_streak'] as num?)?.toInt() ?? 0;
    _freezeCount =
        ((json['freeze_count'] as num?)?.toInt() ?? 1).clamp(0, maxFreeze);
    _repairsUsedThisMonth =
        (json['repairs_used_this_month'] as num?)?.toInt() ?? 0;
    _repairMonthKey = json['repair_month_key'] as String?;
    _lastActiveDateKey = json['last_active_date_key'] as String?;
    _repairPending = json['repair_pending'] as bool? ?? false;
    _repairPreviousStreak =
        (json['repair_previous_streak'] as num?)?.toInt() ?? 0;
    _repairPendingDateKey = json['repair_pending_date_key'] as String?;
    _usedFreezeNotice = json['used_freeze_notice'] as bool? ?? false;
    _warmupMissedNotice = json['warmup_missed_notice'] as bool? ?? false;
    _softResetNotice = json['soft_reset_notice'] as bool? ?? false;
    _crownEnabled = json['crown_enabled'] as bool? ?? true;
    _introDismissed = json['intro_dismissed'] as bool? ?? false;
    _lastCelebratedDateKey = json['last_celebrated_date_key'] as String?;
    _lastCelebratedStreakDays =
        (json['last_celebrated_streak_days'] as num?)?.toInt();
    final rawOutfit = (json['equipped_outfit_month'] as num?)?.toInt();
    _equippedOutfitMonth =
        rawOutfit != null && rawOutfit >= 1 && rawOutfit <= 12
            ? rawOutfit
            : null;

    _dayRecords.clear();
    final days = json['day_records'];
    if (days is Map) {
      for (final entry in days.entries) {
        if (entry.key is! String) continue;
        final parsed = StreakDayRecord.fromJson(entry.value);
        if (parsed != null) {
          _dayRecords[entry.key as String] = parsed;
        }
      }
    }
  }

  bool _reconcileForDate(DateTime today) {
    var changed = false;
    final todayKey = dateKey(today);
    final mKey = monthKey(today);
    if (_repairMonthKey != mKey) {
      _repairMonthKey = mKey;
      _repairsUsedThisMonth = 0;
      changed = true;
    }

    if (_repairPending) {
      if (_repairPendingDateKey == todayKey) {
        return changed;
      }
      // 24h repair window has expired without a focus session on the recovery day.
      _currentStreak = 0;
      _repairPending = false;
      _repairPendingDateKey = null;
      _usedFreezeNotice = false;
      _warmupMissedNotice = false;
      _softResetNotice = true;
      return true;
    }

    final last = _parseDateKey(_lastActiveDateKey);
    if (last == null) return changed;

    final gap = _daysBetween(last, today);
    if (gap <= 1) return changed;

    if (gap == 2) {
      final yesterday = DateTime(today.year, today.month, today.day - 1);
      final yesterdayKey = dateKey(yesterday);
      if (_currentStreak < unlockDays) {
        // Warmup (<3 days) missed: reset cleanly without spending a shield.
        _currentStreak = 0;
        _lastActiveDateKey = null;
        _usedFreezeNotice = false;
        _softResetNotice = false;
        _warmupMissedNotice = true;
        return true;
      }
      if (_freezeCount > 0) {
        _freezeCount--;
        _dayRecords[yesterdayKey] =
            const StreakDayRecord(kind: StreakDayKind.freeze, minutes: 0);
        _lastActiveDateKey = yesterdayKey;
        _usedFreezeNotice = true;
        _warmupMissedNotice = false;
        _softResetNotice = false;
        return true;
      }
      if (repairsLeftThisMonth > 0) {
        _repairPending = true;
        _repairPreviousStreak = _currentStreak;
        _repairPendingDateKey = todayKey;
        _dayRecords[yesterdayKey] =
            const StreakDayRecord(kind: StreakDayKind.repair, minutes: 0);
        _usedFreezeNotice = false;
        _warmupMissedNotice = false;
        _softResetNotice = false;
        return true;
      }
      _currentStreak = 0;
      _lastActiveDateKey = null;
      _usedFreezeNotice = false;
      _warmupMissedNotice = false;
      _softResetNotice = true;
      return true;
    }

    // Missed 2+ full days (gap >= 3): soft reset while preserving month total & record.
    if (_currentStreak > 0 || _repairPending) {
      _currentStreak = 0;
      _repairPending = false;
      _repairPendingDateKey = null;
      _lastActiveDateKey = null;
      _usedFreezeNotice = false;
      _warmupMissedNotice = false;
      _softResetNotice = true;
      return true;
    }
    return changed;
  }

  /// Evaluates state for [at] (defaults to now) and persists if reconciled.
  Future<void> reconcileNow([DateTime? at]) async {
    final target = DateUtils.dateOnly(at ?? _now());
    if (_reconcileForDate(target)) {
      await _persist();
      notifyListeners();
    }
  }

  Future<StreakCelebrationEvent?> recordFocusActivity({
    required int seconds,
    DateTime? at,
  }) async {
    if (seconds < minFocusSeconds) return null;

    final day = DateUtils.dateOnly(at ?? _now());
    _reconcileForDate(day);

    final key = dateKey(day);
    final minutes = math.max(1, (seconds / 60).round());
    final existing = _dayRecords[key];
    if (existing?.kind == StreakDayKind.done) {
      _dayRecords[key] = StreakDayRecord(
        kind: StreakDayKind.done,
        minutes: existing!.minutes + minutes,
      );
      _lastActiveDateKey ??= key;
      await _persist();
      notifyListeners();
      return null;
    }

    final oldDays = effectiveDisplayStreak;
    final oldTier = tierFor(oldDays);
    var restoredFromRepair = false;

    if (_repairPending && _repairPendingDateKey == key) {
      final yesterday = DateTime(day.year, day.month, day.day - 1);
      final yKey = dateKey(yesterday);
      _dayRecords[yKey] = StreakDayRecord(
        kind: StreakDayKind.freeze,
        minutes: _dayRecords[yKey]?.minutes ?? 0,
      );
      _currentStreak = _repairPreviousStreak + 1;
      _repairPending = false;
      _repairPendingDateKey = null;
      _repairsUsedThisMonth++;
      restoredFromRepair = true;
    } else {
      final last = _parseDateKey(_lastActiveDateKey);
      if (last != null && _daysBetween(last, day) == 1) {
        _currentStreak += 1;
      } else if (_lastActiveDateKey == null || _currentStreak == 0) {
        _currentStreak = 1;
      } else {
        _currentStreak += 1;
      }
    }

    _dayRecords[key] = StreakDayRecord(
      kind: StreakDayKind.done,
      minutes: minutes,
    );
    _lastActiveDateKey = key;
    _usedFreezeNotice = false;
    _warmupMissedNotice = false;
    _softResetNotice = false;

    final unlockedNow = _currentStreak >= unlockDays;
    final justUnlocked = oldDays < unlockDays && unlockedNow;

    if (unlockedNow) {
      _longestStreak = math.max(_longestStreak, _currentStreak);
    }

    var earnedFreeze = false;
    if (unlockedNow &&
        !justUnlocked &&
        _freezeCount < maxFreeze &&
        (_currentStreak == 7 || _currentStreak % 5 == 0)) {
      _freezeCount++;
      earnedFreeze = true;
    }

    final newTier = tierFor(_currentStreak);
    final event = StreakCelebrationEvent(
      streakDays: _currentStreak,
      minutesAdded: minutes,
      justUnlocked: justUnlocked,
      restoredFromRepair: restoredFromRepair,
      earnedFreeze: earnedFreeze,
      evolved: unlockedNow && newTier.level > oldTier.level,
      tier: newTier,
    );
    if (_alreadyCelebratedToday(day, streakDays: _currentStreak)) {
      await _persist();
      notifyListeners();
      return null;
    }
    _pendingCelebration = event;
    await _persist();
    notifyListeners();
    return event;
  }

  /// Records a completed focus session against backend truth before queuing any
  /// streak celebration. Falls back to [recordFocusActivity] when offline or
  /// running without a backend client.
  Future<StreakCelebrationEvent?> recordFocusActivityFromSession({
    required int seconds,
    DateTime? at,
  }) async {
    if (seconds < minFocusSeconds) {
      return null;
    }
    if (_api == null) {
      return recordFocusActivity(seconds: seconds, at: at);
    }

    final day = DateUtils.dateOnly(at ?? _now());
    _reconcileForDate(day);
    final previousDays = effectiveDisplayStreak;
    final previousFreeze = _freezeCount;

    final synced = await syncFromBackend(forceFresh: true);
    if (_disposed) {
      return null;
    }
    if (!synced) {
      return recordFocusActivity(seconds: seconds, at: at);
    }

    if (!todayDone || effectiveDisplayStreak <= 0) {
      if (_pendingCelebration != null &&
          !_pendingCelebration!.restoredFromRepair) {
        _pendingCelebration = null;
        await _persist();
        _notifySafe();
      }
      return null;
    }

    final currentDays = effectiveDisplayStreak;
    if (_alreadyCelebratedToday(day, streakDays: currentDays)) {
      return null;
    }
    if (_pendingCelebration != null) {
      return _pendingCelebration;
    }

    final recordedMinutes = dayMinutes(day);
    final minutes = math.max(
      1,
      recordedMinutes > 0 ? recordedMinutes : (seconds / 60).round(),
    );
    final preTodayEstimate = (previousDays >= currentDays)
        ? math.max(0, currentDays - 1)
        : previousDays;
    final oldTierEstimate = tierFor(preTodayEstimate);
    final newTier = tierFor(currentDays);
    final unlockedNow = currentDays >= unlockDays;
    final justUnlocked = preTodayEstimate < unlockDays && unlockedNow;
    final earnedFreeze = _freezeCount > previousFreeze ||
        (unlockedNow &&
            !justUnlocked &&
            _freezeCount < maxFreeze &&
            (currentDays == 7 || currentDays % 5 == 0) &&
            preTodayEstimate < currentDays);

    final event = StreakCelebrationEvent(
      streakDays: currentDays,
      minutesAdded: minutes,
      justUnlocked: justUnlocked,
      restoredFromRepair: false,
      earnedFreeze: earnedFreeze,
      evolved: unlockedNow && newTier.level > oldTierEstimate.level,
      tier: newTier,
    );
    _pendingCelebration = event;
    await _persist();
    _notifySafe();
    return event;
  }

  bool _alreadyCelebratedToday(DateTime today, {int? streakDays}) {
    final todayKey = dateKey(DateUtils.dateOnly(today));
    if (_lastCelebratedDateKey != todayKey) {
      return false;
    }
    if (streakDays != null &&
        _lastCelebratedStreakDays != null &&
        streakDays != _lastCelebratedStreakDays) {
      return false;
    }
    return true;
  }

  /// Backfills historical completed sessions fetched from `/schedule` so the
  /// calendar ribbon and month stats stay aligned with server history.
  Future<void> ingestCompletedSessions(
      List<Map<String, dynamic>> sessions) async {
    if (_syncedFromBackend || _syncing) return;
    var changed = false;
    for (final row in sessions) {
      if (row['status'] != 'completed') continue;
      final rawTs =
          (row['ended_at'] ?? row['scheduled_start']) as String?;
      if (rawTs == null) continue;
      final parsed = DateTime.tryParse(rawTs)?.toLocal();
      if (parsed == null) continue;
      final key = dateKey(parsed);
      if (_dayRecords.containsKey(key)) continue;

      final mins =
          (((row['work_seconds'] as num?)?.toInt() ?? 1500) / 60).ceil().clamp(
                1,
                600,
              );
      _dayRecords[key] = StreakDayRecord(
        kind: StreakDayKind.done,
        minutes: mins,
      );
      changed = true;
    }

    if (!changed) return;

    // Re-evaluate trailing active streak anchored at today or yesterday.
    final today = DateUtils.dateOnly(_now());
    final yesterday = DateTime(today.year, today.month, today.day - 1);
    final anchor = dayStatus(today) != null
        ? today
        : (dayStatus(yesterday) != null ? yesterday : null);

    if (anchor != null && !_repairPending) {
      final runLen = contiguousRunLength(anchor);
      if (runLen > _currentStreak) {
        _currentStreak = runLen;
        _lastActiveDateKey = dateKey(anchor);
      }
    }

    // Recompute longest historical streak across all known done/freeze days.
    var bestHistorical = 0;
    for (final key in _dayRecords.keys) {
      final d = _parseDateKey(key);
      if (d == null) continue;
      final len = contiguousRunLength(d);
      if (len >= unlockDays && len > bestHistorical) {
        bestHistorical = len;
      }
    }
    if (bestHistorical > _longestStreak) {
      _longestStreak = bestHistorical;
    }

    await _persist();
    notifyListeners();
  }

  StreakCelebrationEvent? consumePendingCelebration() {
    final event = _pendingCelebration;
    _pendingCelebration = null;
    if (event == null) {
      return null;
    }
    final today = DateUtils.dateOnly(_now());
    if (!event.restoredFromRepair &&
        _alreadyCelebratedToday(today, streakDays: event.streakDays)) {
      return null;
    }
    _lastCelebratedDateKey = dateKey(today);
    _lastCelebratedStreakDays = event.streakDays;
    unawaited(_persist());
    return event;
  }

  Future<void> setCrownEnabled(bool enabled) async {
    if (_crownEnabled == enabled) return;
    _crownEnabled = enabled;
    await _persist();
    notifyListeners();
  }

  Future<void> setIntroDismissed(bool dismissed) async {
    if (_introDismissed == dismissed) return;
    _introDismissed = dismissed;
    await _persist();
    notifyListeners();
  }

  Future<bool> selectOutfit(int? month) async {
    if (month != null && !isOutfitUnlocked(month)) {
      return false;
    }
    if (_equippedOutfitMonth == month) return true;
    _equippedOutfitMonth = month;
    await _persist();
    notifyListeners();
    return true;
  }

  Future<void> dismissIntro() => setIntroDismissed(true);

  Future<void> restoreIntro() => setIntroDismissed(false);

  void _notifySafe() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  /// Fetches live streak status from `GET /api/v1/streak` and caches locally.
  ///
  /// Concurrent calls coalesce onto the in-flight request; passing
  /// `forceFresh: true` schedules one follow-up fetch so invalidation +
  /// session completion events never drop the post-completion state.
  Future<bool> syncFromBackend({bool forceFresh = false}) async {
    final api = _api;
    if (api == null || _disposed) {
      return false;
    }
    if (_inFlightSync != null) {
      if (forceFresh) {
        _resyncRequested = true;
      }
      return _inFlightSync!;
    }

    Future<bool> run() async {
      _syncing = true;
      try {
        var ok = false;
        do {
          _resyncRequested = false;
          try {
            final data = await api.getData('/streak');
            if (_disposed) {
              return false;
            }
            _applyBackendSnapshot(data);
            await _persist();
            _notifySafe();
            ok = true;
          } catch (_) {
            ok = false;
          }
        } while (_resyncRequested && !_disposed);
        return ok;
      } finally {
        _syncing = false;
        _inFlightSync = null;
      }
    }

    final future = run();
    _inFlightSync = future;
    return future;
  }

  /// Exercises a 24h recovery repair via `POST /api/v1/streak/repair`.
  /// Returns null on success, or a calm Vietnamese error message on failure.
  Future<String?> repairWithBackend() async {
    final api = _api;
    if (api == null) return 'Chưa kết nối máy chủ để nối lại nhịp.';
    if (_repairing) return null;
    _repairing = true;
    _notifySafe();
    try {
      final previous = effectiveDisplayStreak;
      final oldTier = tierFor(previous);
      final todayKey = dateKey(DateUtils.dateOnly(_now()));
      final data = await api.postData(
        '/streak/repair',
        data: const <String, dynamic>{},
        idempotencyKey: ApiClient.stableIdempotencyKey(
          'streak_repair_${_ownerId}_$todayKey',
          'repair',
        ),
      );
      if (_disposed) return null;
      _applyBackendSnapshot(data);
      final restoredDays =
          effectiveDisplayStreak > 0 ? effectiveDisplayStreak : previous;
      final newTier = tierFor(restoredDays);
      final todayMinutes = math.max(2, (data['today_focus_minutes'] as num?)?.toInt() ?? 2);
      _pendingCelebration = StreakCelebrationEvent(
        streakDays: restoredDays,
        minutesAdded: todayMinutes,
        justUnlocked: false,
        restoredFromRepair: true,
        earnedFreeze: false,
        evolved: restoredDays >= unlockDays && newTier.level > oldTier.level,
        tier: newTier,
      );
      await _persist();
      _notifySafe();
      return null;
    } on ApiException catch (error) {
      return error.message;
    } catch (_) {
      return 'Chưa nối lại nhịp được. Vui lòng thử lại.';
    } finally {
      _repairing = false;
      _notifySafe();
    }
  }

  void _applyBackendSnapshot(Map<String, dynamic> data) {
    final current = (data['current_streak_days'] as num?)?.toInt();
    final effective = (data['effective_display_streak'] as num?)?.toInt();
    final longest = (data['longest_streak_days'] as num?)?.toInt();
    final freeze = (data['streak_freeze_tokens'] as num?)?.toInt();
    final repairsUsed = (data['repairs_used_this_month'] as num?)?.toInt();
    final repairPending = data['repair_pending'] as bool?;
    final streakFrozen = data['streak_frozen'] as bool?;
    final lastDate = data['last_streak_date'] as String?;
    final repairWindowRaw = data['repair_window_ends_at'] as String?;
    final todayCompleted = data['today_completed'] as bool? ?? false;
    final todayMinutes = (data['today_focus_minutes'] as num?)?.toInt() ?? 0;

    final today = DateUtils.dateOnly(_now());
    final todayKey = dateKey(today);
    final mKey = monthKey(today);
    final previousDisplayStreak = effectiveDisplayStreak;
    final previousTier = tierFor(previousDisplayStreak);
    _repairMonthKey ??= mKey;

    if (repairPending != null) {
      _repairPending = repairPending;
    }
    if (streakFrozen != null) {
      _streakFrozen = streakFrozen;
      _usedFreezeNotice = streakFrozen;
    }
    if (current != null) _currentStreak = current;
    if (_repairPending) {
      _repairPreviousStreak =
          (effective != null && effective > 0) ? effective : _currentStreak;
      _repairPendingDateKey = todayKey;
    } else {
      _repairPreviousStreak = 0;
      _repairPendingDateKey = null;
    }
    if (longest != null) {
      _longestStreak = longest;
    }
    if (freeze != null) {
      _freezeCount = freeze.clamp(0, maxFreeze);
    }
    if (repairsUsed != null) {
      _repairsUsedThisMonth = repairsUsed.clamp(0, maxRepairsPerMonth);
      _repairMonthKey = mKey;
    }
    if (data.containsKey('last_streak_date')) {
      _lastActiveDateKey =
          (lastDate != null && lastDate.isNotEmpty) ? lastDate : null;
    }
    _repairWindowEndsAt = repairWindowRaw != null
        ? DateTime.tryParse(repairWindowRaw)?.toLocal()
        : null;

    final rawRecords = data['day_records'];
    if (rawRecords is List) {
      final windowStart = DateTime(today.year, today.month, today.day - 34);
      final serverDates = <String>{};
      for (final item in rawRecords.whereType<Map>()) {
        final date = item['date'] as String?;
        if (date == null || date.length != 10) continue;
        final parsed = StreakDayRecord.fromJson(item);
        if (parsed != null) {
          serverDates.add(date);
          _dayRecords[date] = parsed;
        }
      }
      _dayRecords.removeWhere((date, _) {
        if (serverDates.contains(date)) return false;
        final d = _parseDateKey(date);
        return d != null && !d.isBefore(windowStart) && !d.isAfter(today);
      });
    }

    if (todayCompleted) {
      final existing = _dayRecords[todayKey];
      final mergedMinutes = math.max(existing?.minutes ?? 0, todayMinutes);
      _dayRecords[todayKey] = StreakDayRecord(
        kind: StreakDayKind.done,
        minutes: mergedMinutes,
      );
      _usedFreezeNotice = false;
      _warmupMissedNotice = false;
      _softResetNotice = false;
    } else if (_dayRecords[todayKey]?.kind == StreakDayKind.done) {
      final serverHasTodayDone = rawRecords is List &&
          rawRecords.whereType<Map>().any(
                (item) =>
                    item['date'] == todayKey && item['kind'] == 'done',
              );
      if (!serverHasTodayDone) {
        _dayRecords.remove(todayKey);
      }
    }
    if (_pendingCelebration != null &&
        !_pendingCelebration!.restoredFromRepair) {
      final serverStreak = effectiveDisplayStreak;
      if (!todayCompleted || serverStreak <= 0) {
        _pendingCelebration = null;
      } else if (_alreadyCelebratedToday(today, streakDays: serverStreak)) {
        _pendingCelebration = null;
      } else {
        final newTier = tierFor(serverStreak);
        final unlockedNow = serverStreak >= unlockDays;
        final reconciledMinutes = todayMinutes > 0
            ? todayMinutes
            : _pendingCelebration!.minutesAdded;
        _pendingCelebration = StreakCelebrationEvent(
          streakDays: serverStreak,
          minutesAdded: math.max(1, reconciledMinutes),
          justUnlocked: _pendingCelebration!.justUnlocked ||
              (previousDisplayStreak < unlockDays && unlockedNow),
          restoredFromRepair: false,
          earnedFreeze: _pendingCelebration!.earnedFreeze,
          evolved: _pendingCelebration!.evolved ||
              (unlockedNow && newTier.level > previousTier.level),
          tier: newTier,
        );
      }
    }
    if (!todayCompleted && _lastCelebratedDateKey == todayKey) {
      _lastCelebratedDateKey = null;
      _lastCelebratedStreakDays = null;
    }
    _syncedFromBackend = true;
  }

  Future<void> _persist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final payload = {
        'current_streak': _currentStreak,
        'longest_streak': _longestStreak,
        'freeze_count': _freezeCount,
        'repairs_used_this_month': _repairsUsedThisMonth,
        'repair_month_key': _repairMonthKey,
        'last_active_date_key': _lastActiveDateKey,
        'repair_pending': _repairPending,
        'repair_previous_streak': _repairPreviousStreak,
        'repair_pending_date_key': _repairPendingDateKey,
        'used_freeze_notice': _usedFreezeNotice,
        'warmup_missed_notice': _warmupMissedNotice,
        'soft_reset_notice': _softResetNotice,
        'crown_enabled': _crownEnabled,
        'intro_dismissed': _introDismissed,
        'equipped_outfit_month': _equippedOutfitMonth,
        'last_celebrated_date_key': _lastCelebratedDateKey,
        'last_celebrated_streak_days': _lastCelebratedStreakDays,
        'day_records': {
          for (final entry in _dayRecords.entries)
            entry.key: entry.value.toJson(),
        },
      };
      await prefs.setString(_storageKey, jsonEncode(payload));
    } catch (_) {
      // Ignore storage persistence errors on restricted environments.
    }
  }
}
