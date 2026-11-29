import 'package:course_planner/core/time/user_time.dart';
import 'package:course_planner/data/local/entities_snapshot.dart';
import 'package:course_planner/data/local/sync_store.dart';
import 'package:course_planner/domain/entities.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/week_page_harness.dart';

/// The 周 timeline used to draw deadlines as a bare red rule. It now mirrors the
/// 课表 grid: a pill with the todo title and the due time, tappable for the task
/// detail (due instant + its time blocks).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('timeline deadlines show a labelled pill and open the detail',
      (tester) async {
    final ut = UserTime.tryCreate('Asia/Shanghai')!;
    final today = ut.localFromUtc(DateTime.now().toUtc());
    final due = ut.fromLocalParts(today.year, today.month, today.day, 18, 0);

    final snapshot = EntitiesSnapshot(
      rows: [
        EntityRow(
          entityType: EntityTypes.calendar,
          entityId: 'cal1',
          revision: 1,
          payload: {
            'id': 'cal1',
            'name': '2026秋',
            'firstDay': ut.localDateString(ut.addLocalDays(due, -7)),
            'totalWeeks': 16,
            'revision': 1,
          },
        ),
        EntityRow(
          entityType: EntityTypes.period,
          entityId: 'p1',
          revision: 1,
          payload: {
            'id': 'p1',
            'calendarId': 'cal1',
            'periodNo': 1,
            'startLocal': '08:00',
            'endLocal': '08:45',
            'revision': 1,
          },
        ),
        EntityRow(
          entityType: EntityTypes.todo,
          entityId: 't1',
          revision: 1,
          payload: {
            'id': 't1',
            'title': '交实验报告',
            'status': 'todo',
            'type': 'project',
            'deadlineAt': due.toUtc().toIso8601String(),
            'revision': 1,
          },
        ),
      ],
      pendingOps: const [],
      conflicts: const [],
    );

    await pumpWeekPage(tester, snapshot);
    await tester.pumpAndSettle();

    // The marker carries the title and the due time, like the 课表 pill.
    final marker = find.text('交实验报告 · 18:00');
    expect(marker, findsOneWidget);

    await tester.ensureVisible(marker);
    await tester.pumpAndSettle();
    await tester.tap(marker);
    await tester.pumpAndSettle();

    // Same detail sheet as the grid: due instant, block progress, and the
    // block list (empty here).
    expect(find.textContaining('截止 '), findsOneWidget);
    expect(find.text('时间块 0/0 已完成'), findsOneWidget);
    expect(find.text('尚未安排时间块'), findsOneWidget);

    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.text('时间块 0/0 已完成'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
