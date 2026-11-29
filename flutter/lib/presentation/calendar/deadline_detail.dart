import 'package:flutter/material.dart';

import '../../app/theme.dart';
import '../../core/time/user_time.dart';
import '../../data/local/entities_snapshot.dart';
import '../../data/local/view_models.dart';
import '../../domain/todo.dart';
import '../../state/event_projection.dart';
import '../adaptive/adaptive.dart';

/// Task detail for a deadline marker: the exact due instant, how many time
/// blocks the task has and which of them are completed.
///
/// Shared by the 课表 grid and the 周 timeline so both show the same sheet when
/// a marker is tapped.
Future<void> showDeadlineDetail(
  BuildContext context, {
  required UiEvent event,
  required UserTime userTime,
  EntitiesSnapshot? snapshot,
}) async {
  final blocks = <TodoBlock>[
    if (snapshot != null)
      ...liveBlocks(snapshot, todoId: event.sourceId).map((l) => l.value),
  ]..sort((a, b) => a.startAt.compareTo(b.startAt));
  final done = blocks.where((b) => b.status == BlockStatus.completed).length;
  final local = userTime.localFromUtc(event.startUtc);

  await showAppDialog<void>(
    context: context,
    title: event.title,
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            const Icon(Icons.flag, size: 16, color: AppTheme.deadlineColor),
            const SizedBox(width: 6),
            Text('${event.reminder ? '提醒' : '截止'} ${_dateTime(local)}',
                style: const TextStyle(
                    color: AppTheme.deadlineColor,
                    fontWeight: FontWeight.w600)),
          ]),
          const SizedBox(height: 10),
          Text('时间块 $done/${blocks.length} 已完成',
              style: const TextStyle(fontSize: 13)),
          if (blocks.isEmpty)
            const Padding(
              padding: EdgeInsets.only(top: 6),
              child: Text('尚未安排时间块',
                  style: TextStyle(fontSize: 12, color: Colors.grey)),
            )
          else
            for (final b in blocks) _blockRow(userTime, b),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context, rootNavigator: true).pop(),
        child: const Text('关闭'),
      ),
    ],
  );
}

Widget _blockRow(UserTime userTime, TodoBlock b) {
  final s = userTime.localFromUtc(b.startAt);
  final e = userTime.localFromUtc(b.endAt);
  final completed = b.status == BlockStatus.completed;
  return Padding(
    padding: const EdgeInsets.only(top: 6),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(
          completed ? Icons.check_circle : Icons.radio_button_unchecked,
          size: 15,
          color: completed ? Colors.green : Colors.grey,
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                  '${s.month}月${s.day}日 ${_hhmm(s.hour * 60 + s.minute)}'
                  ' – ${e.month}月${e.day}日 ${_hhmm(e.hour * 60 + e.minute)}'
                  ' · ${_blockStatusLabel(b.status)}',
                  style: const TextStyle(fontSize: 12)),
              if (b.blockNote != null && b.blockNote!.isNotEmpty)
                Text(b.blockNote!,
                    style: const TextStyle(fontSize: 11, color: Colors.grey)),
            ],
          ),
        ),
      ],
    ),
  );
}

String _blockStatusLabel(BlockStatus s) => switch (s) {
      BlockStatus.scheduled => '已安排',
      BlockStatus.inProgress => '进行中',
      BlockStatus.completed => '已完成',
      BlockStatus.skipped => '已跳过',
    };

String _dateTime(DateTime local) =>
    '${local.year}-${local.month.toString().padLeft(2, '0')}-${local.day.toString().padLeft(2, '0')} '
    '${_hhmm(local.hour * 60 + local.minute)}';

String _hhmm(int minute) =>
    '${(minute ~/ 60).toString().padLeft(2, '0')}:${(minute % 60).toString().padLeft(2, '0')}';
