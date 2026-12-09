import 'dart:async';
import 'dart:math';
import 'package:dio/dio.dart';

import '../core/api_client.dart';
import '../core/api_session.dart';
import '../models/outbox_record.dart';
import '../repositories/local_outbox_repository.dart';
import '../repositories/local_thought_repository.dart';

/// Báo cáo tổng kết sau một đợt replay hàng đợi outbox ngoại tuyến.
class ReplayReport {
  const ReplayReport({
    required this.totalProcessed,
    this.syncedIds = const [],
    this.conflictIds = const [],
    this.terminalFailedIds = const [],
    this.transientFailedIds = const [],
    this.isPausedAuth = false,
  });

  final int totalProcessed;
  final List<String> syncedIds;
  final List<String> conflictIds;
  final List<String> terminalFailedIds;
  final List<String> transientFailedIds;
  final bool isPausedAuth;

  @override
  String toString() =>
      'ReplayReport(processed: $totalProcessed, synced: ${syncedIds.length}, '
      'conflicts: ${conflictIds.length}, terminal: ${terminalFailedIds.length}, '
      'transient: ${transientFailedIds.length}, pausedAuth: $isPausedAuth)';
}

/// Worker xử lý phát lại (replay) tuần tự FIFO các yêu cầu ngoại tuyến khi có mạng.
///
/// Tuân thủ nghiêm ngặt các nguyên tắc:
/// - Đính kèm header `Idempotency-Key` bảo đảm tính lũy đẳng (Zero Duplicate Execution).
/// - Xử lý lỗi 422/404/400 (Terminal) đưa vào dead-letter để không làm tắc nghẽn hàng đợi (No Head-of-Line Blocking).
/// - Tạm dừng khi gặp 401 chờ renew token của session hiện hành.
/// - Áp dụng Exponential Backoff ($2^n \times 2$ giây, tối đa 60s) cho lỗi mạng và 5xx.
class OutboxReplayWorker {
  OutboxReplayWorker({
    required LocalOutboxRepository repository,
    required ApiClient apiClient,
    LocalThoughtRepository? thoughtRepository,
    void Function(OutboxRecord record)? onRecordSynced,
  })  : _repository = repository,
        _apiClient = apiClient,
        _thoughtRepository = thoughtRepository,
        _onRecordSynced = onRecordSynced;

  final LocalOutboxRepository _repository;
  final ApiClient _apiClient;
  final LocalThoughtRepository? _thoughtRepository;
  final void Function(OutboxRecord record)? _onRecordSynced;

  bool _isReplaying = false;
  bool _isPausedAuth = false;
  Timer? _periodicTimer;

  bool get isReplaying => _isReplaying;
  bool get isPausedAuth => _isPausedAuth;

  /// Bắt đầu lắng nghe và kiểm tra định kỳ hàng đợi outbox (mỗi 15 giây).
  void startListening({Duration interval = const Duration(seconds: 15)}) {
    _periodicTimer?.cancel();
    _periodicTimer = Timer.periodic(interval, (_) => triggerReplay());
  }

  /// Dừng kiểm tra định kỳ.
  void stopListening() {
    _periodicTimer?.cancel();
    _periodicTimer = null;
  }

  /// Bỏ cờ tạm dừng xác thực khi người dùng vừa đăng nhập lại hoặc gia hạn token thành công.
  void resumeAuth() {
    _isPausedAuth = false;
  }

  /// Kích hoạt một chu kỳ replay các bản ghi sẵn sàng trong hàng đợi outbox.
  Future<ReplayReport> triggerReplay({int batchLimit = 20, DateTime? asOf}) async {
    if (_isReplaying) {
      return const ReplayReport(totalProcessed: 0);
    }

    if (_isPausedAuth) {
      final session = ApiSession.current;
      if (session != null && session.active) {
        final renewed = await session.renew?.call() ?? false;
        if (renewed) {
          _isPausedAuth = false;
        } else {
          return const ReplayReport(totalProcessed: 0, isPausedAuth: true);
        }
      } else {
        return const ReplayReport(totalProcessed: 0, isPausedAuth: true);
      }
    }

    _isReplaying = true;

    final syncedIds = <String>[];
    final conflictIds = <String>[];
    final terminalFailedIds = <String>[];
    final transientFailedIds = <String>[];

    try {
      final nowUtc = (asOf ?? DateTime.now()).toUtc();
      final batch = await _repository.fetchPendingBatch(
        limit: batchLimit,
        asOf: nowUtc,
      );

      if (batch.isEmpty) {
        return const ReplayReport(totalProcessed: 0);
      }

      for (final record in batch) {
        // Kiểm tra xem session có đổi chủ không
        final session = ApiSession.current;
        if (session == null || !session.active) {
          _isPausedAuth = true;
          break;
        }

        try {
          final response = await _sendRecord(record);
          await _repository.markSynced(record.clientEventId);
          syncedIds.add(record.clientEventId);
          await _handleThoughtLifecycle(record, response);
          try {
            _onRecordSynced?.call(record);
          } catch (_) {}
        } on DioException catch (dioError) {
          final statusCode = dioError.response?.statusCode;
          final errorMessage = dioError.message ?? dioError.toString();
          final isConnectionError = dioError.type == DioExceptionType.connectionTimeout ||
              dioError.type == DioExceptionType.sendTimeout ||
              dioError.type == DioExceptionType.receiveTimeout ||
              dioError.type == DioExceptionType.connectionError;

          if (statusCode == 401) {
            _isPausedAuth = true;
            // Kích hoạt renew token nhưng không tăng retry count của bản ghi
            final currentSession = ApiSession.current;
            final renewed = await currentSession?.renew?.call() ?? false;
            if (!renewed) {
              currentSession?.onUnauthorized?.call();
            }
            break; // Tạm dừng lô hiện tại chờ token mới
          } else if (dioError.type == DioExceptionType.cancel) {
            // Yêu cầu bị hủy do phiên đăng xuất hoặc chuyển tài khoản
            _isPausedAuth = true;
            break;
          } else if (statusCode == 409) {
            final parsedError = ApiException.fromDio(dioError);
            if (await _tryRebaseThoughtDelete(record, parsedError, syncedIds)) {
              continue;
            }
            await _repository.markConflict(
              record.clientEventId,
              reason: 'HTTP 409: $errorMessage',
            );
            conflictIds.add(record.clientEventId);
            // 409 là xung đột logic (revision conflict), không làm nghẽn bản ghi tiếp theo
          } else if (statusCode == 404 &&
              (record.eventType == OutboxEventType.thoughtDelete ||
                  (record.httpMethod.toUpperCase() == 'DELETE' &&
                      record.endpoint.contains('/thoughts/')))) {
            // Khi xóa một thought đã không còn tồn tại trên máy chủ (404 Not Found),
            // mục tiêu xóa coi như đã hoàn tất: đánh dấu synced và purge tombstone cục bộ.
            await _repository.markSynced(record.clientEventId);
            syncedIds.add(record.clientEventId);
            await _handleThoughtLifecycle(record);
          } else if (statusCode != null &&
              statusCode >= 400 &&
              statusCode < 500 &&
              statusCode != 408 &&
              statusCode != 429) {
            // Lỗi client terminal (400, 403, 404, 405, 422...): payload sai contract, không thể thử lại
            await _repository.markFailedTerminal(
              record.clientEventId,
              'HTTP $statusCode: $errorMessage',
            );
            terminalFailedIds.add(record.clientEventId);
          } else if (isConnectionError || statusCode == null || statusCode == 408) {
            // Lỗi mất mạng ngoại tuyến hoặc timeout (kể cả HTTP 408):
            // Tuân thủ Zero Data Loss: KHÔNG bao giờ dead-letter dữ liệu của người dùng khi offline.
            final delaySec = min(60, (pow(2, min(record.retryCount, 4)) * 2).toInt());
            await _repository.scheduleRetry(
              record.clientEventId,
              nextRetrySeconds: delaySec,
              error: 'Network unreachable: $errorMessage',
              asOf: nowUtc,
            );
            transientFailedIds.add(record.clientEventId);
            break; // Mất mạng, tạm ngắt đợt replay hiện tại để chờ kết nối
          } else {
            // Lỗi 5xx hoặc 429 từ phía máy chủ
            final nextRetry = record.retryCount + 1;
            if (nextRetry >= 5) {
              await _repository.markFailedTerminal(
                record.clientEventId,
                'Exceeded max server retries (5): HTTP $statusCode $errorMessage',
              );
              terminalFailedIds.add(record.clientEventId);
            } else {
              final delaySec = min(60, (pow(2, min(record.retryCount, 4)) * 2).toInt());
              await _repository.scheduleRetry(
                record.clientEventId,
                nextRetrySeconds: delaySec,
                error: 'HTTP $statusCode: $errorMessage',
                asOf: nowUtc,
              );
              transientFailedIds.add(record.clientEventId);
            }
            break;
          }
        } on ApiException catch (apiError) {
          final statusCode = apiError.statusCode;
          final errorMessage = apiError.message;
          if (statusCode == 401) {
            _isPausedAuth = true;
            final currentSession = ApiSession.current;
            final renewed = await currentSession?.renew?.call() ?? false;
            if (!renewed) {
              currentSession?.onUnauthorized?.call();
            }
            break;
          } else if (statusCode == 409) {
            if (await _tryRebaseThoughtDelete(record, apiError, syncedIds)) {
              continue;
            }
            await _repository.markConflict(
              record.clientEventId,
              reason: 'HTTP 409: $errorMessage',
            );
            conflictIds.add(record.clientEventId);
          } else if (statusCode == 404 &&
              (record.eventType == OutboxEventType.thoughtDelete ||
                  (record.httpMethod.toUpperCase() == 'DELETE' &&
                      record.endpoint.contains('/thoughts/')))) {
            await _repository.markSynced(record.clientEventId);
            syncedIds.add(record.clientEventId);
            await _handleThoughtLifecycle(record);
          } else if (statusCode != null &&
              statusCode >= 400 &&
              statusCode < 500 &&
              statusCode != 408 &&
              statusCode != 429) {
            await _repository.markFailedTerminal(
              record.clientEventId,
              'HTTP $statusCode: $errorMessage',
            );
            terminalFailedIds.add(record.clientEventId);
          } else if (statusCode == null || statusCode == 408) {
            final delaySec = min(60, (pow(2, min(record.retryCount, 4)) * 2).toInt());
            await _repository.scheduleRetry(
              record.clientEventId,
              nextRetrySeconds: delaySec,
              error: 'Network unreachable: $errorMessage',
              asOf: nowUtc,
            );
            transientFailedIds.add(record.clientEventId);
            break;
          } else {
            final nextRetry = record.retryCount + 1;
            if (nextRetry >= 5) {
              await _repository.markFailedTerminal(
                record.clientEventId,
                'Exceeded max server retries (5): HTTP $statusCode $errorMessage',
              );
              terminalFailedIds.add(record.clientEventId);
            } else {
              final delaySec = min(60, (pow(2, min(record.retryCount, 4)) * 2).toInt());
              await _repository.scheduleRetry(
                record.clientEventId,
                nextRetrySeconds: delaySec,
                error: 'HTTP $statusCode: $errorMessage',
                asOf: nowUtc,
              );
              transientFailedIds.add(record.clientEventId);
            }
            break;
          }
        } catch (otherError) {
          await _repository.markFailedTerminal(
            record.clientEventId,
            'Unexpected error: $otherError',
          );
          terminalFailedIds.add(record.clientEventId);
        }
      }

      return ReplayReport(
        totalProcessed: syncedIds.length +
            conflictIds.length +
            terminalFailedIds.length +
            transientFailedIds.length,
        syncedIds: syncedIds,
        conflictIds: conflictIds,
        terminalFailedIds: terminalFailedIds,
        transientFailedIds: transientFailedIds,
        isPausedAuth: _isPausedAuth,
      );
    } finally {
      _isReplaying = false;
    }
  }

  /// Xả toàn bộ hàng đợi outbox cho đến khi hết bản ghi chờ hoặc gặp lỗi tạm ngắt.
  Future<ReplayReport> flushOutbox({int maxBatches = 10, int batchLimit = 20, DateTime? asOf}) async {
    var totalProcessed = 0;
    final allSynced = <String>[];
    final allConflicts = <String>[];
    final allTerminal = <String>[];
    final allTransient = <String>[];

    for (var i = 0; i < maxBatches; i++) {
      final report = await triggerReplay(batchLimit: batchLimit, asOf: asOf);
      totalProcessed += report.totalProcessed;
      allSynced.addAll(report.syncedIds);
      allConflicts.addAll(report.conflictIds);
      allTerminal.addAll(report.terminalFailedIds);
      allTransient.addAll(report.transientFailedIds);

      if (report.totalProcessed == 0 || report.isPausedAuth || report.transientFailedIds.isNotEmpty) {
        break;
      }
    }

    return ReplayReport(
      totalProcessed: totalProcessed,
      syncedIds: allSynced,
      conflictIds: allConflicts,
      terminalFailedIds: allTerminal,
      transientFailedIds: allTransient,
      isPausedAuth: _isPausedAuth,
    );
  }

  Future<bool> _tryRebaseThoughtDelete(
    OutboxRecord record,
    ApiException error,
    List<String> syncedIds,
  ) async {
    final isThoughtDelete = record.eventType == OutboxEventType.thoughtDelete ||
        (record.httpMethod.toUpperCase() == 'DELETE' &&
            record.endpoint.contains('/thoughts/'));
    if (!isThoughtDelete || !error.isRevisionConflict) return false;
    final latestRevision = error.currentRevisions['thought_revision'];
    if (latestRevision == null ||
        latestRevision == record.payload['expected_thought_revision']) {
      return false;
    }
    final rebasedPayload = {
      ...record.payload,
      'expected_thought_revision': latestRevision,
    };
    try {
      final response = await _apiClient.dio.request<dynamic>(
        record.endpoint,
        data: rebasedPayload,
        options: Options(
          method: 'DELETE',
          headers: {
            'Idempotency-Key': '${record.clientEventId}_rev_$latestRevision',
          },
        ),
      );
      await _repository.markSynced(record.clientEventId);
      syncedIds.add(record.clientEventId);
      await _handleThoughtLifecycle(record, response);
      try {
        _onRecordSynced?.call(record);
      } catch (_) {}
      return true;
    } on DioException catch (retryErr) {
      if (retryErr.response?.statusCode == 404) {
        await _repository.markSynced(record.clientEventId);
        syncedIds.add(record.clientEventId);
        await _handleThoughtLifecycle(record);
        try {
          _onRecordSynced?.call(record);
        } catch (_) {}
        return true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  Future<Response<dynamic>> _sendRecord(OutboxRecord record) {
    final method = record.httpMethod.toUpperCase();
    return _apiClient.dio.request<dynamic>(
      record.endpoint,
      data: record.payload.isNotEmpty ? record.payload : null,
      options: Options(
        method: method,
        headers: {
          'Idempotency-Key': record.clientEventId,
        },
      ),
    );
  }

  /// Xử lý cập nhật trạng thái Thought sau khi replay thành công:
  /// - DELETE 200 OK: Purge vĩnh viễn dòng tombstone khỏi SQLite.
  /// - POST 200/201: Đánh dấu Thought là synced kèm server_thought_id nếu có.
  Future<void> _handleThoughtLifecycle(OutboxRecord record, [Response<dynamic>? response]) async {
    final thoughtRepo = _thoughtRepository;
    if (thoughtRepo == null) return;

    final method = record.httpMethod.toUpperCase();
    final endpoint = record.endpoint;

    if (method == 'DELETE' &&
        (endpoint.contains('/thoughts/') ||
            record.eventType == OutboxEventType.thoughtDelete)) {
      final targetId = record.targetResourceId ??
          _extractIdFromEndpoint(endpoint, '/thoughts/');
      if (targetId != null && targetId.isNotEmpty) {
        await thoughtRepo.purgeTombstone(targetId);
      }
    } else if (method == 'POST' &&
        (endpoint.endsWith('/thoughts') ||
            record.eventType == OutboxEventType.thoughtCapture)) {
      final targetId = record.targetResourceId ?? record.clientEventId;
      if (targetId.isNotEmpty) {
        String? serverThoughtId;
        final resData = response?.data;
        if (resData is Map) {
          final srv = resData['thought_id'] ??
              (resData['data'] is Map ? (resData['data'] as Map)['thought_id'] : null);
          serverThoughtId = srv?.toString();
        }
        await thoughtRepo.markSynced(targetId, serverThoughtId: serverThoughtId);
      }
    }
  }

  static String? _extractIdFromEndpoint(String endpoint, String prefix) {
    final idx = endpoint.indexOf(prefix);
    if (idx < 0) return null;
    final sub = endpoint.substring(idx + prefix.length);
    final slashIdx = sub.indexOf('/');
    return slashIdx >= 0 ? sub.substring(0, slashIdx) : sub;
  }

  /// Đồng bộ khẩn các ghi chú Text Thought còn chờ trước khi Đăng xuất,
  /// bỏ qua ngưỡng `holdUntil` 5 giây riêng cho `thoughtCapture` (không chạm vào
  /// Check-in đang chờ Undo) với thời gian chờ tối đa [timeout] (mặc định 3s).
  /// Trả về số lượng `thoughtCapture` vẫn chưa đồng bộ được.
  Future<int> flushThoughtsBeforeSignOut({
    Duration timeout = const Duration(seconds: 3),
  }) async {
    stopListening();
    final deadline = DateTime.now().add(timeout);
    while (_isReplaying && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    if (_isReplaying) {
      return await _repository.getPendingThoughtCaptureCount();
    }

    _isReplaying = true;
    try {
      Future<bool> sendAndMark(OutboxRecord record) async {
        final response = await _sendRecord(record);
        await _repository.markSynced(record.clientEventId);
        await _handleThoughtLifecycle(record, response);
        try {
          _onRecordSynced?.call(record);
        } catch (_) {}
        return true;
      }

      Future<void> runFlush() async {
        var attemptedRenew = false;
        while (true) {
          if (DateTime.now().isAfter(deadline)) break;
          final session = ApiSession.current;
          if (session == null || !session.active) break;
          final pending = await _repository.fetchPendingThoughtCaptures(limit: 20);
          if (pending.isEmpty) break;
          var progressedInBatch = 0;
          var shouldStop = false;
          for (final record in pending) {
            if (DateTime.now().isAfter(deadline)) {
              shouldStop = true;
              break;
            }
            final activeSession = ApiSession.current;
            if (activeSession == null || !activeSession.active) {
              shouldStop = true;
              break;
            }
            try {
              await sendAndMark(record);
              progressedInBatch++;
            } on DioException catch (dioError) {
              var status = dioError.response?.statusCode;
              var handled = false;
              if (status == 401 &&
                  !attemptedRenew &&
                  activeSession.renew != null) {
                attemptedRenew = true;
                try {
                  final renewed = await activeSession.renew!.call();
                  if (renewed) {
                    await sendAndMark(record);
                    progressedInBatch++;
                    handled = true;
                  }
                } on DioException catch (retryErr) {
                  status = retryErr.response?.statusCode;
                } catch (_) {
                  shouldStop = true;
                  break;
                }
              }
              if (handled) continue;
              if (status != null &&
                  status >= 400 &&
                  status < 500 &&
                  status != 408 &&
                  status != 429 &&
                  status != 401) {
                await _repository.markFailedTerminal(
                  record.clientEventId,
                  'HTTP $status: ${dioError.message ?? dioError.toString()}',
                );
                progressedInBatch++;
              } else {
                shouldStop = true;
                break;
              }
            } catch (_) {
              shouldStop = true;
              break;
            }
          }
          if (shouldStop || progressedInBatch == 0) break;
        }
      }

      final remainingBudget = deadline.difference(DateTime.now());
      if (!remainingBudget.isNegative) {
        await runFlush().timeout(remainingBudget, onTimeout: () {});
      }
    } finally {
      _isReplaying = false;
    }
    return await _repository.getPendingThoughtCaptureCount();
  }
}
