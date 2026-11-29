import 'package:course_planner/core/time/user_time.dart';
import 'package:course_planner/data/db/app_database.dart';
import 'package:course_planner/data/local/entities_snapshot.dart';
import 'package:course_planner/data/local/sync_store.dart';
import 'package:course_planner/data/repo/entity_repo.dart';
import 'package:course_planner/domain/entities.dart';
import 'package:course_planner/domain/sync.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/host_sqlite.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  configureHostSqlite();

  late AppDatabase db;
  late SyncStore store;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    store = SyncStore(db);
  });

  tearDown(() async {
    await db.close();
  });

  test('entity mirror upsert/list/clear', () async {
    await store.upsertEntityRow(EntityRow(
      entityType: EntityTypes.todo,
      entityId: 't1',
      revision: 2,
      payload: {'id': 't1', 'title': 'hello', 'status': 'todo'},
    ));
    await store.upsertEntityRow(EntityRow(
      entityType: EntityTypes.todo,
      entityId: 't2',
      revision: 1,
      payload: {'id': 't2', 'title': 'world'},
    ));
    final rows = await store.entitiesOfType(EntityTypes.todo);
    expect(rows, hasLength(2));
    expect(rows.firstWhere((r) => r.entityId == 't1').revision, 2);

    // overwrite by key
    await store.upsertEntityRow(EntityRow(
      entityType: EntityTypes.todo,
      entityId: 't1',
      revision: 3,
      payload: {'id': 't1', 'title': 'updated'},
    ));
    expect((await store.entitiesOfType(EntityTypes.todo)).length, 2);
    expect((await store.entityRow(EntityTypes.todo, 't1'))!.revision, 3);

    await store.clearEntities();
    expect(await store.entitiesOfType(EntityTypes.todo), isEmpty);
  });

  test('pending ops round trip FIFO order', () async {
    final now = DateTime.now().toUtc();
    await store.enqueueOp(PendingOperation(
      operationId: 'a',
      entityType: EntityTypes.todo,
      entityId: 't1',
      operation: SyncOperations.create,
      baseRevision: 0,
      changes: {'title': 'A'},
      createdAt: now,
    ));
    await store.enqueueOp(PendingOperation(
      operationId: 'b',
      entityType: EntityTypes.todo,
      entityId: 't1',
      operation: SyncOperations.update,
      baseRevision: 0,
      changes: {'title': 'B'},
      createdAt: now.add(const Duration(seconds: 1)),
    ));
    final ops = await store.pendingOps();
    expect(ops.map((o) => o.operationId), ['a', 'b']);
    expect(ops.last.changes['title'], 'B');

    await store.removeOp('a');
    expect((await store.pendingOps()).single.operationId, 'b');
  });

  test('conflicts stored and cleared', () async {    await store.saveConflict(ConflictRecord(
      operationId: 'op1',
      entityType: EntityTypes.todo,
      entityId: 't1',
      base: {'title': 'base'},
      local: {'title': 'local'},
      server: {'title': 'server'},
      conflictingFields: const ['title'],
      createdAt: DateTime.now().toUtc(),
    ));
    final conflicts = await store.conflicts();
    expect(conflicts, hasLength(1));
    expect(conflicts.single.conflictingFields, ['title']);
    await store.removeConflict('op1');
    expect(await store.conflicts(), isEmpty);
  });

  test('server tombstone payloads are stored as deleted rows', () async {
    // A conflict snapshot after a server-side delete is
    // `{"deleted": true, "revision": N}` — no fields, no deletedAt. Storing it
    // as a live row produced blank todos / name-less tags and empty entity ids.
    for (final marker in ['deleted', 'missing']) {
      final id = 'gone-$marker';
      await store.upsertEntityRow(EntityRow(
        entityType: EntityTypes.todo,
        entityId: id,
        revision: 3,
        payload: {marker: true, 'revision': 3},
      ));
      final row = await store.entityRow(EntityTypes.todo, id);
      expect(row, isNotNull);
      expect(row!.deleted, isTrue, reason: '$marker marker hides the row');
      expect(row.deletedAt, isNotNull, reason: '$marker marker becomes a tombstone');
    }

    // Ordinary payloads keep their live state.
    await store.upsertEntityRow(EntityRow(
      entityType: EntityTypes.todo,
      entityId: 'live',
      revision: 1,
      payload: {'id': 'live', 'title': 'ok'},
    ));
    expect((await store.entityRow(EntityTypes.todo, 'live'))!.deleted, isFalse);
  });

  test('effectiveFor filters legacy tombstone rows with a null deletedAt', () async {
    const tombstone = EntityRow(
      entityType: EntityTypes.todo,
      entityId: 'legacy-gone',
      revision: 2,
      payload: {'deleted': true, 'revision': 2},
    );
    const live = EntityRow(
      entityType: EntityTypes.todo,
      entityId: 'live',
      revision: 1,
      payload: {'id': 'live', 'title': '留下'},
    );
    const snapshot = EntitiesSnapshot(
      rows: [tombstone, live],
      pendingOps: [],
      conflicts: [],
    );
    final effective = effectiveFor(snapshot, EntityTypes.todo);
    expect(effective, hasLength(1));
    expect(effective.single.payload['id'], 'live');
  });

  test('dropInvalidOps removes ops the API would reject', () async {
    final now = DateTime.now().toUtc();
    Future<void> queue(String opId, String entityId) => store.enqueueOp(PendingOperation(
          operationId: opId,
          entityType: EntityTypes.todo,
          entityId: entityId,
          operation: SyncOperations.delete,
          baseRevision: 0,
          changes: const {},
          createdAt: now,
        ));

    await queue('empty', '');
    await queue('malformed', 't1');
    await queue('ok', '83e2c5d8-3372-47f2-8c52-3d7f10a60b45');

    expect(await store.dropInvalidOps(), 2);
    final left = await store.pendingOps();
    expect(left.map((o) => o.operationId), ['ok']);
    expect(await store.dropInvalidOps(), 0);
  });

  test('the repo never queues an op for an empty entity id', () async {
    final repo = EntityRepo(db, store);
    await repo.localDelete(entityType: EntityTypes.todo, entityId: '');
    await repo.localUpdate(
      entityType: EntityTypes.todo,
      entityId: '',
      changes: {'status': 'completed'},
    );
    expect(await store.pendingOps(), isEmpty);
  });

  test('enqueueOp serializes TZDateTime changes as ISO strings', () async {
    // Grid/timeline drags commit `UserTime.fromLocalParts(...)` results, which
    // are TZDateTime (a DateTime subclass). jsonEncode cannot serialize those
    // directly — the store must normalize to RFC3339 strings (like the wire /
    // domain convention), otherwise the local update throws and the block
    // snaps back.
    final ut = UserTime.tryCreate('Asia/Shanghai')!;
    final start = ut.fromLocalParts(2026, 9, 7, 10, 0); // TZDateTime
    final end = ut.fromLocalParts(2026, 9, 7, 10, 45);
    await store.enqueueOp(PendingOperation(
      operationId: 'op-tz',
      entityType: EntityTypes.todoBlock,
      entityId: 'b1',
      operation: SyncOperations.update,
      baseRevision: 0,
      changes: {'startAt': start, 'endAt': end},
      createdAt: DateTime.now().toUtc(),
    ));

    final ops = await store.pendingOps();
    final changes = ops.single.changes;
    expect(changes['startAt'], isA<String>());
    expect(changes['endAt'], isA<String>());
    expect((changes['startAt'] as String).endsWith('Z'), isTrue);
    // Round-trips back to the same instant.
    expect((changes['startAt'] as String), contains('2026-09-07T02:00:00'));
  });

  test('meta persists cursor and profile and resets fully', () async {
    await store.saveMeta(const AppMetaSnapshot(userId: 'u1', timezone: 'Asia/Shanghai'));
    await store.saveMeta(const AppMetaSnapshot(
      userId: 'u1',
      username: 'alice',
      timezone: 'Asia/Shanghai',
      lastServerCursor: 42,
    ));
    final meta = await store.meta();
    expect(meta!.userId, 'u1');
    expect(meta.username, 'alice');
    expect(meta.lastServerCursor, 42);

    await store.upsertEntityRow(EntityRow(
      entityType: EntityTypes.course,
      entityId: 'c1',
      revision: 1,
      payload: {'id': 'c1'},
    ));
    await store.resetForNewUser();
    expect(await store.meta(), isNull);
    expect(await store.entitiesOfType(EntityTypes.course), isEmpty);
    expect(await store.pendingOps(), isEmpty);
  });
}
