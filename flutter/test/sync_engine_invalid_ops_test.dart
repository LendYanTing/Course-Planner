import 'package:course_planner/data/api/sync_api.dart';
import 'package:course_planner/data/db/app_database.dart';
import 'package:course_planner/data/local/sync_store.dart';
import 'package:course_planner/domain/entities.dart';
import 'package:course_planner/domain/sync.dart';
import 'package:course_planner/sync/sync_engine.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/host_sqlite.dart';

/// The push endpoint validates `entityId` as a UUID. One leftover op with an
/// empty id (created by tapping a tombstone row) used to fail the whole batch
/// with 422, so a perfectly valid edit behind it never synced.
class _FakeSyncApi implements SyncApi {
  int cursor = 0;
  List<PendingOperation>? pushed;

  @override
  Future<int> serverCursor() async => cursor;

  @override
  Future<SyncChangesPage> changes({required int after, int limit = 500}) async =>
      SyncChangesPage(changes: const [], nextCursor: after, hasMore: false);

  @override
  Future<SyncPushResult> push({
    required int baseCursor,
    required List<PendingOperation> operations,
  }) async {
    pushed = operations;
    cursor = baseCursor + operations.length;
    return SyncPushResult(
      accepted: [for (final o in operations) o.operationId],
      merged: const [],
      conflicts: const [],
      serverCursor: cursor,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  configureHostSqlite();

  test('syncOnce discards invalid ops and still pushes the valid ones', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final store = SyncStore(db);
    final api = _FakeSyncApi();
    final engine = SyncEngine(db: db, store: store, api: api);

    const todoId = '83e2c5d8-3372-47f2-8c52-3d7f10a60b45';
    await store.upsertEntityRow(const EntityRow(
      entityType: EntityTypes.todo,
      entityId: todoId,
      revision: 1,
      payload: {'id': todoId, 'title': '挂学习通', 'status': 'todo'},
    ));

    final now = DateTime.now().toUtc();
    for (final op in [
      PendingOperation(
        operationId: 'bad-delete',
        entityType: EntityTypes.todo,
        entityId: '',
        operation: SyncOperations.delete,
        baseRevision: 0,
        changes: const {},
        createdAt: now,
      ),
      PendingOperation(
        operationId: 'bad-update',
        entityType: EntityTypes.todo,
        entityId: '',
        operation: SyncOperations.update,
        baseRevision: 0,
        changes: const {'status': 'completed'},
        createdAt: now,
      ),
      PendingOperation(
        operationId: 'good',
        entityType: EntityTypes.todo,
        entityId: todoId,
        operation: SyncOperations.update,
        baseRevision: 1,
        changes: const {'status': 'completed'},
        createdAt: now,
      ),
    ]) {
      await store.enqueueOp(op);
    }

    final result = await engine.syncOnce();

    expect(result.error, isNull);
    expect(result.pushed, 1);
    expect(api.pushed!.map((o) => o.operationId), ['good']);
    expect(await store.pendingOps(), isEmpty);
  });
}
