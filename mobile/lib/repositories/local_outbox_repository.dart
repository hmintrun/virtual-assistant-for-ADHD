import 'dart:async';
import 'package:sqflite/sqflite.dart';

import '../models/outbox_record.dart';
import 'local_database_manager.dart';

/// Interface cho hàng đợi Outbox cục bộ lưu trữ các thao tác cần gửi lên máy chủ.
abstract class LocalOutboxRepository {
  const LocalOutboxRepository();

  Future<String> enqueueOutboxRecord(
    OutboxRecord record, {
    Duration holdDuration = Duration.zero,
  });

  Future<bool> cancelOutboxRecord(String clientEventId, {DateTime? asOf, bool force = false});

  Future<List<OutboxRecord>> fetchPendingBatch({
    int limit = 20,
    DateTime? asOf,
  });

  /// Tải riêng các ghi chú Hộp suy nghĩ (`thoughtCapture`) chưa gửi mà KHÔNG
  /// lọc theo `hold_until` — chỉ dùng khi người dùng chủ động Đăng xuất để
  /// tránh đẩy nhầm Check-in đang giữ Hoàn tác 5 giây.
  Future<List<OutboxRecord>> fetchPendingThoughtCaptures({int limit = 20});

  Future<void> markSynced(String clientEventId);

  Future<void> markConflict(String clientEventId, {String? reason});

  Future<void> markFailedTerminal(String clientEventId, String reason);

  Future<void> scheduleRetry(
    String clientEventId, {
    required int nextRetrySeconds,
    String? error,
    DateTime? asOf,
  });

  Future<OutboxRecord?> getRecord(String clientEventId);

  Future<int> getPendingCount({DateTime? asOf});

  Future<int> getPendingThoughtCaptureCount();

  Future<int> pruneSynced({
    Duration olderThan = const Duration(days: 7),
    DateTime? asOf,
  }) async =>
      0;

  Future<void> deleteRecord(String clientEventId);

  Future<void> clearAll();
}

/// Triển khai LocalOutboxRepository lưu trữ bền vững trên SQLite theo từng tài khoản.
class SqliteOutboxRepository extends LocalOutboxRepository {
  SqliteOutboxRepository({LocalDatabaseManager? dbManager, Database? db})
      : _dbManager = dbManager ?? LocalDatabaseManager.instance,
        _explicitDb = db;

  final LocalDatabaseManager _dbManager;
  final Database? _explicitDb;

  Future<Database> _getDb() async => _explicitDb ?? await _dbManager.getDatabase();

  @override
  Future<String> enqueueOutboxRecord(
    OutboxRecord record, {
    Duration holdDuration = Duration.zero,
  }) async {
    final db = await _getDb();
    final effectiveHoldUntil = holdDuration > Duration.zero
        ? record.occurredAt.toUtc().add(holdDuration)
        : record.holdUntil.toUtc();

    final readyRecord = record.copyWith(
      holdUntil: effectiveHoldUntil,
      createdAt: (record.createdAt ?? record.occurredAt).toUtc(),
    );
    await db.insert(
      'local_outbox',
      readyRecord.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    return readyRecord.clientEventId;
  }

  @override
  Future<bool> cancelOutboxRecord(String clientEventId, {DateTime? asOf, bool force = false}) async {
    final db = await _getDb();
    final results = await db.query(
      'local_outbox',
      where: 'client_event_id = ?',
      whereArgs: [clientEventId],
      limit: 1,
    );

    if (results.isEmpty) return false;
    final record = OutboxRecord.fromMap(results.first);

    if (force || record.isCancellable(asOf: asOf)) {
      await db.delete(
        'local_outbox',
        where: 'client_event_id = ?',
        whereArgs: [clientEventId],
      );
      return true;
    }
    return false;
  }

  @override
  Future<List<OutboxRecord>> fetchPendingBatch({
    int limit = 20,
    DateTime? asOf,
  }) async {
    final db = await _getDb();
    final checkTimeIso = (asOf ?? DateTime.now()).toUtc().toIso8601String();

    final rows = await db.query(
      'local_outbox',
      where: "(status = ? OR status = ?) AND hold_until <= ?",
      whereArgs: [OutboxStatus.pending, OutboxStatus.failed, checkTimeIso],
      orderBy: 'occurred_at ASC',
      limit: limit,
    );

    return rows.map(OutboxRecord.fromMap).toList();
  }

  @override
  Future<List<OutboxRecord>> fetchPendingThoughtCaptures({
    int limit = 20,
  }) async {
    final db = await _getDb();
    final rows = await db.query(
      'local_outbox',
      where: 'event_type = ? AND (status = ? OR status = ?)',
      whereArgs: [
        OutboxEventType.thoughtCapture,
        OutboxStatus.pending,
        OutboxStatus.failed,
      ],
      orderBy: 'occurred_at ASC',
      limit: limit,
    );
    return rows.map(OutboxRecord.fromMap).toList();
  }

  @override
  Future<void> markSynced(String clientEventId) async {
    final db = await _getDb();
    await db.update(
      'local_outbox',
      {
        'status': OutboxStatus.synced,
        'synced_at': DateTime.now().toUtc().toIso8601String(),
        'last_error': null,
      },
      where: 'client_event_id = ?',
      whereArgs: [clientEventId],
    );
  }

  @override
  Future<void> markConflict(String clientEventId, {String? reason}) async {
    final db = await _getDb();
    await db.update(
      'local_outbox',
      {
        'status': OutboxStatus.conflictNeedsRebase,
        'last_error': reason,
      },
      where: 'client_event_id = ?',
      whereArgs: [clientEventId],
    );
  }

  @override
  Future<void> markFailedTerminal(String clientEventId, String reason) async {
    final db = await _getDb();
    await db.update(
      'local_outbox',
      {
        'status': OutboxStatus.failedTerminal,
        'last_error': reason,
      },
      where: 'client_event_id = ?',
      whereArgs: [clientEventId],
    );
  }

  @override
  Future<void> scheduleRetry(
    String clientEventId, {
    required int nextRetrySeconds,
    String? error,
    DateTime? asOf,
  }) async {
    final db = await _getDb();
    final current = await getRecord(clientEventId);
    final nextRetryCount = (current?.retryCount ?? 0) + 1;
    final nextHoldUntil = (asOf ?? DateTime.now()).toUtc().add(Duration(seconds: nextRetrySeconds));

    await db.update(
      'local_outbox',
      {
        'status': OutboxStatus.failed,
        'retry_count': nextRetryCount,
        'hold_until': nextHoldUntil.toIso8601String(),
        'last_error': error,
      },
      where: 'client_event_id = ?',
      whereArgs: [clientEventId],
    );
  }

  @override
  Future<OutboxRecord?> getRecord(String clientEventId) async {
    final db = await _getDb();
    final rows = await db.query(
      'local_outbox',
      where: 'client_event_id = ?',
      whereArgs: [clientEventId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return OutboxRecord.fromMap(rows.first);
  }

  @override
  Future<int> getPendingCount({DateTime? asOf}) async {
    final db = await _getDb();
    final checkTimeIso = (asOf ?? DateTime.now()).toUtc().toIso8601String();
    final result = await db.rawQuery(
      '''
      SELECT COUNT(*) as count FROM local_outbox
      WHERE (status = ? OR status = ?) AND hold_until <= ?
      ''',
      [OutboxStatus.pending, OutboxStatus.failed, checkTimeIso],
    );
    if (result.isNotEmpty && result.first.values.isNotEmpty) {
      final val = result.first.values.first;
      if (val is int) return val;
    }
    return 0;
  }

  @override
  Future<int> getPendingThoughtCaptureCount() async {
    final db = await _getDb();
    final result = await db.rawQuery(
      '''
      SELECT COUNT(*) as count FROM local_outbox
      WHERE event_type = ? AND (status = ? OR status = ?)
      ''',
      [
        OutboxEventType.thoughtCapture,
        OutboxStatus.pending,
        OutboxStatus.failed,
      ],
    );
    if (result.isNotEmpty && result.first.values.isNotEmpty) {
      final val = result.first.values.first;
      if (val is int) return val;
    }
    return 0;
  }

  @override
  Future<void> deleteRecord(String clientEventId) async {
    final db = await _getDb();
    await db.delete(
      'local_outbox',
      where: 'client_event_id = ?',
      whereArgs: [clientEventId],
    );
  }

  @override
  Future<int> pruneSynced({
    Duration olderThan = const Duration(days: 7),
    DateTime? asOf,
  }) async {
    final db = await _getDb();
    final cutoffIso =
        (asOf ?? DateTime.now()).toUtc().subtract(olderThan).toIso8601String();
    return await db.delete(
      'local_outbox',
      where: 'status = ? AND COALESCE(synced_at, occurred_at, created_at) < ?',
      whereArgs: [OutboxStatus.synced, cutoffIso],
    );
  }

  @override
  Future<void> clearAll() async {
    final db = await _getDb();
    await db.delete('local_outbox');
  }
}

/// Triển khai LocalOutboxRepository trên bộ nhớ (In-Memory) phục vụ kiểm thử đơn vị.
class InMemoryOutboxRepository extends LocalOutboxRepository {
  final Map<String, OutboxRecord> _storage = {};

  @override
  Future<String> enqueueOutboxRecord(
    OutboxRecord record, {
    Duration holdDuration = Duration.zero,
  }) async {
    final effectiveHoldUntil = holdDuration > Duration.zero
        ? record.occurredAt.add(holdDuration)
        : record.holdUntil;
    final ready = record.copyWith(holdUntil: effectiveHoldUntil);
    _storage[ready.clientEventId] = ready;
    return ready.clientEventId;
  }

  @override
  Future<bool> cancelOutboxRecord(String clientEventId, {DateTime? asOf, bool force = false}) async {
    final record = _storage[clientEventId];
    if (record == null) return false;
    if (force || record.isCancellable(asOf: asOf)) {
      _storage.remove(clientEventId);
      return true;
    }
    return false;
  }

  @override
  Future<List<OutboxRecord>> fetchPendingBatch({
    int limit = 20,
    DateTime? asOf,
  }) async {
    final checkTime = (asOf ?? DateTime.now()).toUtc();
    final pending = _storage.values
        .where((r) => r.isReadyForReplay(asOf: checkTime))
        .toList()
      ..sort((a, b) => a.occurredAt.compareTo(b.occurredAt));

    return pending.take(limit).toList();
  }

  @override
  Future<List<OutboxRecord>> fetchPendingThoughtCaptures({
    int limit = 20,
  }) async {
    final pending = _storage.values
        .where((r) =>
            r.eventType == OutboxEventType.thoughtCapture &&
            (r.status == OutboxStatus.pending || r.status == OutboxStatus.failed))
        .toList()
      ..sort((a, b) => a.occurredAt.compareTo(b.occurredAt));
    return pending.take(limit).toList();
  }

  @override
  Future<void> markSynced(String clientEventId) async {
    final existing = _storage[clientEventId];
    if (existing != null) {
      _storage[clientEventId] = existing.copyWith(
        status: OutboxStatus.synced,
        syncedAt: DateTime.now().toUtc(),
        clearLastError: true,
      );
    }
  }

  @override
  Future<void> markConflict(String clientEventId, {String? reason}) async {
    final existing = _storage[clientEventId];
    if (existing != null) {
      _storage[clientEventId] = existing.copyWith(
        status: OutboxStatus.conflictNeedsRebase,
        lastError: reason,
      );
    }
  }

  @override
  Future<void> markFailedTerminal(String clientEventId, String reason) async {
    final existing = _storage[clientEventId];
    if (existing != null) {
      _storage[clientEventId] = existing.copyWith(
        status: OutboxStatus.failedTerminal,
        lastError: reason,
      );
    }
  }

  @override
  Future<void> scheduleRetry(
    String clientEventId, {
    required int nextRetrySeconds,
    String? error,
    DateTime? asOf,
  }) async {
    final existing = _storage[clientEventId];
    if (existing != null) {
      final nextHoldUntil = (asOf ?? DateTime.now()).toUtc().add(Duration(seconds: nextRetrySeconds));
      _storage[clientEventId] = existing.copyWith(
        status: OutboxStatus.failed,
        retryCount: existing.retryCount + 1,
        holdUntil: nextHoldUntil,
        lastError: error,
      );
    }
  }

  @override
  Future<OutboxRecord?> getRecord(String clientEventId) async {
    return _storage[clientEventId];
  }

  @override
  Future<int> getPendingCount({DateTime? asOf}) async {
    final checkTime = (asOf ?? DateTime.now()).toUtc();
    return _storage.values.where((r) => r.isReadyForReplay(asOf: checkTime)).length;
  }

  @override
  Future<int> getPendingThoughtCaptureCount() async {
    return _storage.values
        .where((r) =>
            r.eventType == OutboxEventType.thoughtCapture &&
            (r.status == OutboxStatus.pending ||
                r.status == OutboxStatus.failed))
        .length;
  }

  @override
  Future<void> deleteRecord(String clientEventId) async {
    _storage.remove(clientEventId);
  }

  @override
  Future<int> pruneSynced({
    Duration olderThan = const Duration(days: 7),
    DateTime? asOf,
  }) async {
    final cutoff = (asOf ?? DateTime.now()).toUtc().subtract(olderThan);
    final toRemove = <String>[];
    for (final entry in _storage.entries) {
      final rec = entry.value;
      if (rec.status != OutboxStatus.synced) continue;
      final refTime = (rec.syncedAt ?? rec.occurredAt).toUtc();
      if (refTime.isBefore(cutoff)) {
        toRemove.add(entry.key);
      }
    }
    for (final key in toRemove) {
      _storage.remove(key);
    }
    return toRemove.length;
  }

  @override
  Future<void> clearAll() async {
    _storage.clear();
  }
}
