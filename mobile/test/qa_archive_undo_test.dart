import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/models/thought_model.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/repositories/local_outbox_repository.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/repositories/local_thought_repository.dart';

class _Api extends ApiClient {
  _Api() : super(bindSession: false);

  @override
  Future<Map<String, dynamic>> getData(String path,
          {Map<String, dynamic>? queryParameters}) async =>
      const {};
}

class _Storage extends InMemoryThoughtRepository {
  Completer<void>? pause;
  @override
  Future<List<LocalThought>> getAllThoughts(String ownerId) async {
    final snapshot = await super.getAllThoughts(ownerId);
    await pause?.future;
    return snapshot;
  }
}

// Tránh Future(() {}) của khóa I/O thật khi tiến đồng hồ ảo sát mốc 5 giây.
class _Runs extends InMemoryRunRepository {
  final saved = <String, ThoughtRecord>{};
  @override
  Future<List<ThoughtRecord>> loadThoughts() async => saved.values.toList();
  @override
  Future<void> queueThought(ThoughtRecord thought) async {
    saved[thought.clientThoughtId] = thought;
  }

  @override
  Future<void> deleteThought(String thoughtId) async {
    saved.remove(thoughtId);
  }
}

void main() {
  final now = DateTime.utc(2026, 12, 14);
  final thought = ThoughtRecord(
    clientThoughtId: 'client',
    serverThoughtId: 'server',
    isPendingSync: false,
    thoughtRevision: 3,
    createdAt: now,
    undoDeadlineAt: now,
    textContent: 'Ghi chú',
  );
  for (final delay in [0, 3000, 4999, 5000, 5001]) {
    for (final refresh in [false, true]) {
      testWidgets('D11 · Hoàn tác sau ${delay}ms, tải lại = $refresh',
          (tester) async {
        final storage = _Storage();
        final outbox = InMemoryOutboxRepository();
        final focus = FocusProvider(
          api: _Api(),
          ownerId: 'qa',
          repository: _Runs(),
          thoughtRepository: storage,
          outboxRepository: outbox,
        );
        addTearDown(focus.dispose);
        await focus.deleteThought(thought);
        await tester.pump(Duration(milliseconds: delay));
        if (refresh) await focus.loadThoughts();
        await focus.undoDeletedThought();
        await tester.pump(const Duration(seconds: 6));
        final queued = await outbox
            .getRecord(ApiClient.stableIdempotencyKey('del_thought', 'client'));
        if (delay < 5000) {
          expect(queued, isNull, reason: 'Hoàn tác phải chặn DELETE');
          expect(focus.thoughts.single.serverThoughtId, 'server');
          expect(await storage.getTombstoneIds('qa'), isEmpty);
        } else {
          expect(focus.thoughts, isEmpty);
          expect(queued?.endpoint, '/thoughts/server');
          expect(queued?.payload['expected_thought_revision'], 3);
        }
      });
    }
  }

  testWidgets('D11 · ảnh chụp SQLite cũ trả về sau khi đã hoàn tác',
      (tester) async {
    final storage = _Storage();
    final outbox = InMemoryOutboxRepository();
    final focus = FocusProvider(
      api: _Api(),
      ownerId: 'qa',
      repository: _Runs(),
      thoughtRepository: storage,
      outboxRepository: outbox,
    );
    addTearDown(focus.dispose);
    await focus.deleteThought(thought);
    storage.pause = Completer<void>();
    final refresh = focus.loadThoughts();
    await tester.pump(const Duration(seconds: 3));
    await focus.undoDeletedThought();
    storage.pause!.complete();
    await refresh;
    await tester.pump(const Duration(seconds: 6));
    expect(
        await outbox
            .getRecord(ApiClient.stableIdempotencyKey('del_thought', 'client')),
        isNull);
    expect(focus.thoughts.single.clientThoughtId, 'client');
  });
}
