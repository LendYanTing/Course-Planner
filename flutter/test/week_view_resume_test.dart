import 'package:course_planner/core/time/user_time.dart';
import 'package:course_planner/data/local/entities_snapshot.dart';
import 'package:course_planner/data/local/sync_store.dart';
import 'package:course_planner/domain/entities.dart';
import 'package:course_planner/presentation/calendar/week_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/week_page_harness.dart';

/// Windows reports a focus change as `inactive`/`resumed`. Returning to the
/// window used to re-anchor the page on "this week", throwing away the week the
/// user had browsed to. Only a real week rollover may move the page.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a focus return keeps the week the user browsed to',
      (tester) async {
    final ut = UserTime.tryCreate('Asia/Shanghai')!;
    final today = ut.localFromUtc(DateTime.now().toUtc());

    final snapshot = EntitiesSnapshot(
      rows: [
        EntityRow(
          entityType: EntityTypes.calendar,
          entityId: 'cal1',
          revision: 1,
          payload: {
            'id': 'cal1',
            'name': '2026秋',
            'firstDay': ut.localDateString(ut.addLocalDays(
              ut.fromLocalParts(today.year, today.month, today.day, 0, 0),
              -(ut.isoWeekday(today) - 1),
            )),
            'totalWeeks': 16,
            'revision': 1,
          },
        ),
      ],
      pendingOps: const [],
      conflicts: const [],
    );

    await pumpWeekPage(tester, snapshot);
    await tester.pumpAndSettle();
    expect(find.textContaining('本周'), findsOneWidget);

    // Swipe to next week.
    await tester.fling(find.byType(WeekPage), const Offset(-420, 0), 1200);
    await tester.pumpAndSettle();
    expect(find.textContaining('1 周后'), findsOneWidget);

    // Alt-tab away and back: inactive -> resumed.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();

    expect(find.textContaining('1 周后'), findsOneWidget,
        reason: 'coming back must not jump to this week');
    expect(find.textContaining('本周'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
