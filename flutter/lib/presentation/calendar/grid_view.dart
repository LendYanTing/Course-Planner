import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../app/theme.dart';
import '../../core/time/user_time.dart';
import '../../data/local/entities_snapshot.dart';
import '../../data/local/view_models.dart';
import '../../domain/calendar.dart';
import '../../domain/calendar_event.dart';
import '../../domain/todo.dart';
import '../../state/calendar_controller.dart';
import '../../state/prefs.dart';
import '../../state/event_projection.dart';
import '../../state/sync_controller.dart';
import '../adaptive/adaptive.dart';
import 'month_page.dart' show weekGutterLabel;

/// Grid (纯课表) view — spec docs/grid-view-web.md.
///
/// Rows = the active semester's period templates (sorted by start time,
/// deduplicated on equal starts); 7 weekday columns, no continuous time axis.
/// Events are clipped/merged onto the rows they touch (≥45-min gaps split a
/// tile), morning/afternoon are separated with a divider, weekend columns are
/// tinted, and deadline markers are pinned to row boundaries. The current-time
/// line belongs to the continuous timeline (周) only, not to 课表.
///
/// Todo blocks are always draggable/resizable; course & recurring-schedule
/// tiles only when the toolbar switch is on (single occurrence edits pushed
/// through the parent commit callback — server series apply).
class GridViewContent extends ConsumerStatefulWidget {
  const GridViewContent({
    super.key,
    required this.userTime,
    required this.days,
    required this.events,
    required this.snapshot,
    required this.nowUtc,
    required this.onCommitMove,
    this.courseEditable = false,
    this.noonBoundaryMinutes = NoonBoundaryController.defaultMinutes,
    this.onEmptySlotTap,
    this.rowHeight = defaultRowHeight,
    this.cardStyle,
    this.hasBackground = false,
  });

  final UserTime userTime;

  /// The seven displayed local days (Monday-first).
  final List<tz.TZDateTime> days;
  final List<UiEvent> events;
  final EntitiesSnapshot? snapshot;

  /// Estimated server "now", used only for the day-header 「today」 circle.
  /// The current-time line does not use this snapshot: it watches the clock
  /// provider itself so a sync always redraws it (see `_GridNowLine`).
  final DateTime? nowUtc;

  /// Whether course/recurring tiles can be moved. Owned by the surrounding
  /// week view (its switch sits in the navigation row, together with the
  /// semester choice that lives in Settings).
  final bool courseEditable;

  /// Minute-of-day that starts the afternoon band (local preference; the
  /// server has no such setting). Defaults to 12:00.
  final int noonBoundaryMinutes;

  /// Commits a move/resize of a single event (block local-first; course /
  /// recurring occurrence via server series apply).
  final void Function(UiEvent event, DateTime startUtc, DateTime endUtc) onCommitMove;

  /// Optional quick-create hook: called when an empty period cell is tapped,
  /// with the day, the row's local start/end minutes and its period number.
  /// Null keeps the grid tap-inert outside its tiles.
  final void Function(tz.TZDateTime day, int startMinute, int endMinute, int periodNo)? onEmptySlotTap;

  /// Height of one period row (dp). Defaults to [defaultRowHeight]; the week
  /// page passes the user's `CourseCardStyle.rowHeight`.
  final double rowHeight;

  /// Tile visuals (opacity, corner radius, gap, text scale). Null falls back to
  /// the stock [CourseCardStyle], so embedders that do not care keep a sensible
  /// look.
  final CourseCardStyle? cardStyle;

  /// Whether a wallpaper is painted behind the grid. The 上午/下午 row tints and
  /// the weekend veil then turn translucent so the wallpaper reads through.
  final bool hasBackground;

  static const double defaultRowHeight = 54;
  static const double leftWidth = 64;
  static const int splitGapMinutes = 45;

  @override
  ConsumerState<GridViewContent> createState() => _GridViewContentState();
}

class _PeriodRow {
  const _PeriodRow({required this.periodNo, required this.start, required this.end});
  final int periodNo;
  final int start;
  final int end;
  int get duration => end - start;
}

/// One clip segment of an event over the row area.
class _EventRun {
  const _EventRun({required this.top, required this.bottom, required this.day});
  final double top;
  final double bottom;
  final int day;
  double get height => bottom - top;
}

class _GridLayout {
  _GridLayout(this.rows, this.rowHeight) {
    _tops = [for (var i = 0; i < rows.length; i++) i * rowHeight];
    starts = rows.map((r) => r.start).toSet().toList()..sort();
    ends = rows.map((r) => r.end).toSet().toList()..sort();
  }

  final List<_PeriodRow> rows;

  /// Height of one period row (dp); user-adjustable, see
  /// [GridViewContent.defaultRowHeight] for the stock value.
  final double rowHeight;

  late final List<double> _tops;
  late final List<int> starts;
  late final List<int> ends;

  int get count => rows.length;
  double get height => rows.length * rowHeight;

  double yForMinute(int minute) {
    if (rows.isEmpty) return 0;
    if (minute < rows.first.start) return 0;
    if (minute >= rows.last.end) return height;
    for (var i = 0; i < rows.length; i++) {
      final r = rows[i];
      if (minute < r.start) return _tops[i];
      if (minute < r.end) {
        return _tops[i] + (minute - r.start) / r.duration * rowHeight;
      }
    }
    return height;
  }

  int minuteAtY(double y) {
    if (rows.isEmpty) return 0;
    final clamped = y.clamp(0.0, height);
    final idx = (clamped / rowHeight).floor().clamp(0, rows.length - 1);
    final r = rows[idx];
    final frac = (clamped - _tops[idx]) / rowHeight;
    return (r.start + frac * r.duration).round();
  }

  List<_EventRun> runsFor(int day, int start, int end) {
    final covered = <int>[];
    for (var i = 0; i < rows.length; i++) {
      final r = rows[i];
      if (start < r.end && end > r.start) covered.add(i);
    }
    if (covered.isEmpty) return const [];
    final runs = <_EventRun>[];
    var run = <int>[covered.first];
    void flush() {
      final first = run.first;
      final last = run.last;
      final r0 = rows[first];
      final r1 = rows[last];
      final top = run.length == 1
          ? (_tops[first] +
              (start - r0.start) / r0.duration * rowHeight)
              .clamp(_tops[first], _tops[first] + rowHeight)
          : (start <= r0.start
              ? _tops[first]
              : _tops[first] +
                  (start - r0.start) / r0.duration * rowHeight);
      final bottom = run.length == 1
          ? (_tops[first] +
              (end - r0.start) / r0.duration * rowHeight)
              .clamp(_tops[first], _tops[first] + rowHeight)
          : (end >= r1.end
              ? _tops[last] + rowHeight
              : _tops[last] + (end - r1.start) / r1.duration * rowHeight);
      runs.add(_EventRun(top: top.toDouble(), bottom: bottom.toDouble(), day: day));
    }

    for (final idx in covered.skip(1)) {
      final gap = rows[idx].start - rows[run.last].end;
      if (idx > run.last + 1 || gap >= GridViewContent.splitGapMinutes) {
        flush();
        run = [idx];
      } else {
        run.add(idx);
      }
    }
    flush();
    return runs;
  }
}

class _GridViewContentState extends ConsumerState<GridViewContent> {

  @override
  Widget build(BuildContext context) {
    final snap = widget.snapshot;
    if (snap == null) return const Center(child: CircularProgressIndicator());
    final calendars = liveCalendars(snap).map((e) => e.value).toList();
    final periods = livePeriods(snap).map((e) => e.value).toList();
    final usable =
        calendars.where((c) => periods.any((p) => p.calendarId == c.id)).toList();
    if (usable.isEmpty) {
      return const Center(child: Text('暂无学期节次模板（设置 → 学期管理）'));
    }
    // The active semester is a local preference (设置 → 学期管理); fall back to
    // the first one that actually has periods when it is unset or stale.
    final preferred = ref.watch(activeSemesterProvider);
    final calendarId = usable.any((c) => c.id == preferred)
        ? preferred!
        : usable.first.id;
    final active = usable.firstWhere((c) => c.id == calendarId);
    final rows = _rowsFor(periods.where((p) => p.calendarId == calendarId).toList());
    if (rows.isEmpty) {
      return Center(child: Text('学期「${active.name}」还没有节次'));
    }
    final nowLocal =
        widget.nowUtc == null ? null : widget.userTime.localFromUtc(widget.nowUtc!);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _weekHeader(nowLocal),
        Expanded(
          child: LayoutBuilder(builder: (context, constraints) {
            final dayWidth = (constraints.maxWidth - GridViewContent.leftWidth) / 7;
            final layout = _GridLayout(rows, widget.rowHeight);
            // The grid never leaves a bare strip of page/wallpaper under its
            // last row: the canvas also covers the gesture inset and, on a
            // short timetable, the rest of the viewport — tinted like the last
            // row instead of showing the page (or a dark wallpaper tail).
            final safeBottom = MediaQuery.paddingOf(context).bottom;
            final fillHeight =
                layout.height + safeBottom < constraints.maxHeight
                    ? constraints.maxHeight
                    : layout.height + safeBottom;
            // The scrollable keeps the DEFAULT drag devices: disabling them (an
            // earlier workaround for tiles losing drags to the scroll view)
            // kills touch scrolling outright. Tiles use a vertical-drag
            // recogniser instead, which competes on equal footing and wins
            // because it is hit-tested first.
            return SingleChildScrollView(
              physics: const AlwaysScrollableScrollPhysics(),
              child: SizedBox(
                width: constraints.maxWidth,
                height: fillHeight,
                child: _GridCanvas(
                  userTime: widget.userTime,
                  days: widget.days,
                  events: widget.events,
                  snapshot: widget.snapshot,
                  layout: layout,
                  fillHeight: fillHeight,
                  dayWidth: dayWidth,
                  courseEditable: widget.courseEditable,
                  noonBoundaryMinutes: widget.noonBoundaryMinutes,
                  cardStyle: widget.cardStyle,
                  hasBackground: widget.hasBackground,
                  showPeriodEndTime: ref.watch(showPeriodEndTimeProvider),
                  onCommitMove: widget.onCommitMove,
                  onEmptySlotTap: widget.onEmptySlotTap,
                  onMessage: (m) {
                    if (mounted) {
                      ScaffoldMessenger.of(context)
                          .showSnackBar(SnackBar(content: Text(m)));
                    }
                  },
                ),
              ),
            );
          }),
        ),
      ],
    );
  }

  static List<_PeriodRow> _rowsFor(List<PeriodTemplate> periods) {
    final sorted = [...periods]..sort((a, b) {
        final c = a.startMinute.compareTo(b.startMinute);
        return c != 0 ? c : a.periodNo.compareTo(b.periodNo);
      });
    final seen = <int>{};
    final out = <_PeriodRow>[];
    for (final p in sorted) {
      if (!seen.add(p.startMinute)) continue;
      out.add(_PeriodRow(periodNo: p.periodNo, start: p.startMinute, end: p.endMinute));
    }
    return out;
  }

  Widget _weekHeader(DateTime? nowLocal) {
    const labels = ['一', '二', '三', '四', '五', '六', '日'];
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    // The whole row (month column included) sits on a tonal backdrop: the plain
    // surface container normally, a translucent one over a wallpaper so the
    // artwork still reads while the labels stay legible.
    final headerBg = widget.hasBackground
        ? colors.surfaceContainer.withValues(alpha: isDark ? 0.78 : 0.85)
        : colors.surfaceContainer;
    return ColoredBox(
      color: headerBg,
      child: Row(
        children: [
          // The gutter over the period column carries the month.
          SizedBox(
            width: GridViewContent.leftWidth,
            child: Padding(
              padding: const EdgeInsets.only(right: 6),
              child: Text(
                weekGutterLabel(widget.days),
                textAlign: TextAlign.right,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: colors.primary,
                ),
              ),
            ),
          ),
          for (var i = 0; i < 7; i++)
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Column(
                  children: [
                    Text(
                      '周${labels[i]}',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: _isToday(i, nowLocal)
                            ? colors.primary
                            : colors.onSurface.withValues(alpha: 0.88),
                      ),
                    ),
                    const SizedBox(height: 1),
                    Container(
                      width: 24,
                      height: 24,
                      alignment: Alignment.center,
                      decoration: _isToday(i, nowLocal)
                          ? BoxDecoration(color: colors.primary, shape: BoxShape.circle)
                          : null,
                      child: Text(
                        '${widget.days[i].day}',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: _isToday(i, nowLocal)
                              ? colors.onPrimary
                              : colors.onSurface,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  bool _isToday(int i, DateTime? nowLocal) {
    final d = widget.days[i];
    return nowLocal != null &&
        d.year == nowLocal.year &&
        d.month == nowLocal.month &&
        d.day == nowLocal.day;
  }
}

/// Positioned, lane-resolved tile of one event.
class _Placed {
  _Placed(this.event, this.run, this.day, this.lane, this.laneCount);
  final UiEvent event;
  final _EventRun run;
  final int day;
  final int lane;
  final int laneCount;
}

/// A live drag target shown as a ghost while a tile is being moved/resized.
class _GridDragPreview {
  const _GridDragPreview({
    required this.day,
    required this.startMinute,
    required this.endMinute,
  });
  final int day;
  final int startMinute;
  final int endMinute;
}

class _GridCanvas extends StatefulWidget {
  const _GridCanvas({
    required this.userTime,
    required this.days,
    required this.events,
    required this.snapshot,
    required this.layout,
    required this.dayWidth,
    required this.courseEditable,
    required this.noonBoundaryMinutes,
    required this.onCommitMove,
    required this.onMessage,
    this.cardStyle,
    this.hasBackground = false,
    this.showPeriodEndTime = false,
    this.fillHeight = 0,
    this.onEmptySlotTap,
  });

  final UserTime userTime;
  final List<tz.TZDateTime> days;
  final List<UiEvent> events;

  /// Used to resolve a deadline's todo blocks for its detail sheet.
  final EntitiesSnapshot? snapshot;
  final _GridLayout layout;
  final double dayWidth;
  final bool courseEditable;

  /// Tile visuals; null falls back to the stock [CourseCardStyle].
  final CourseCardStyle? cardStyle;

  /// Whether a wallpaper sits behind the canvas (see
  /// [GridViewContent.hasBackground]).
  final bool hasBackground;

  /// Whether the period gutter prints each row's end time under its start.
  final bool showPeriodEndTime;

  /// Height the canvas must cover; above [layout]'s height the leftover is
  /// tinted like the last period row so no bare background shows under the
  /// timetable. 0 means "exactly the rows".
  final double fillHeight;

  /// Minute-of-day where the afternoon band starts (local preference).
  final int noonBoundaryMinutes;
  final void Function(UiEvent, DateTime, DateTime) onCommitMove;
  final ValueChanged<String> onMessage;

  /// Empty-cell tap hook (see [GridViewContent.onEmptySlotTap]).
  final void Function(tz.TZDateTime day, int startMinute, int endMinute, int periodNo)? onEmptySlotTap;

  @override
  State<_GridCanvas> createState() => _GridCanvasState();
}

class _GridCanvasState extends State<_GridCanvas> {
  final _canvasKey = GlobalKey();
  _GridDragPreview? _preview;

  void _setPreview(_GridDragPreview? p) => setState(() => _preview = p);

  @override
  Widget build(BuildContext context) {
    final layout = widget.layout;
    final rowHeight = layout.rowHeight;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    // 上午/下午 row tints. The default light look keeps the stock pastel pair
    // (tests pin it); dark mode mixes the scheme surfaces with the primary /
    // tertiary accents instead. Over a wallpaper the tint turns translucent so
    // the artwork reads through without losing the grid, and the weekend veil
    // thins out for the same reason.
    Color rowTint({required bool afternoon}) {
      final base = isDark
          ? (afternoon
              ? Color.lerp(colors.surfaceContainer, colors.tertiary, 0.10)!
              : Color.lerp(colors.surfaceContainerLow, colors.primary, 0.10)!)
          : (afternoon ? const Color(0xFFFFF2E4) : const Color(0xFFEDF4FF));
      if (!widget.hasBackground) return base;
      return base.withValues(alpha: isDark ? 0.55 : 0.45);
    }

    final weekendVeil = isDark
        ? Colors.white.withValues(alpha: widget.hasBackground ? 0.01 : 0.015)
        : Colors.black.withValues(alpha: widget.hasBackground ? 0.02 : 0.03);
    var pmStart = -1;
    for (var i = 0; i < layout.rows.length; i++) {
      if (layout.rows[i].start >= widget.noonBoundaryMinutes) {
        pmStart = i;
        break;
      }
    }
    final placed = _place(layout);
    final lastAfternoon =
        pmStart >= 0 && layout.rows.isNotEmpty && layout.rows.length - 1 >= pmStart;

    return Container(
      key: _canvasKey,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // Below the last period the canvas keeps painting the grid's own
          // tint down to the viewport edge instead of exposing the bare page
          // (or the dark tail of a wallpaper), which read as a black band.
          if (widget.fillHeight > layout.height)
            Positioned(
              top: layout.height,
              left: 0,
              right: 0,
              height: widget.fillHeight - layout.height,
              child: DecoratedBox(
                // DecoratedBox rather than ColoredBox: widget tests count the
                // row tints by finding ColoredBoxes, and the filler is not a row.
                decoration: BoxDecoration(
                  color: rowTint(afternoon: lastAfternoon),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Container(
                      width: GridViewContent.leftWidth,
                      decoration: BoxDecoration(
                        border: Border(
                          right: BorderSide(
                            color: colors.outlineVariant.withValues(alpha: 0.7),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          for (var i = 0; i < layout.rows.length; i++)
            Positioned(
              top: i * rowHeight,
              left: 0,
              right: 0,
              height: rowHeight,
              child: Container(
                color: rowTint(afternoon: pmStart >= 0 && i >= pmStart),
              ),
            ),
          for (var d = 5; d < 7; d++)
            Positioned(
              top: 0,
              left: GridViewContent.leftWidth + d * widget.dayWidth,
              width: widget.dayWidth,
              height: layout.height,
              child: Container(color: weekendVeil),
            ),
          // row lines + left period gutter
          for (var i = 0; i < layout.rows.length; i++)
            Positioned(
              top: i * rowHeight,
              left: 0,
              right: 0,
              height: rowHeight,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    width: GridViewContent.leftWidth,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      border: Border(
                        right: BorderSide(color: colors.outlineVariant.withValues(alpha: 0.7)),
                        bottom: BorderSide(color: colors.outlineVariant.withValues(alpha: 0.7)),
                      ),
                    ),
                    // Three lines (number, start, optional end) must survive
                    // big text sizes inside a 46–80 dp row, so the block scales
                    // down instead of overflowing.
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '${layout.rows[i].periodNo}',
                            style: TextStyle(
                              fontSize: 17,
                              height: 1.05,
                              fontWeight: FontWeight.bold,
                              color: pmStart >= 0 && i >= pmStart
                                  ? (isDark ? colors.tertiary : const Color(0xFFE07B39))
                                  : (isDark ? colors.primary : const Color(0xFF3A6FB0)),
                            ),
                          ),
                          Text(
                            _hhmm(layout.rows[i].start),
                            style: TextStyle(
                              fontSize: 10,
                              height: 1.1,
                              fontWeight: FontWeight.w500,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                          if (widget.showPeriodEndTime)
                            Text(
                              '– ${_hhmm(layout.rows[i].end)}',
                              style: TextStyle(
                                fontSize: 9,
                                height: 1.05,
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  for (var d = 0; d < 7; d++)
                    Container(
                      width: widget.dayWidth,
                      decoration: BoxDecoration(
                        border: Border(
                          right: BorderSide(color: colors.outlineVariant.withValues(alpha: 0.7)),
                          bottom: BorderSide(color: colors.outlineVariant.withValues(alpha: 0.7)),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          if (pmStart > 0) _pmDivider(pmStart),
          // Empty-cell tap layer. It must sit ABOVE the tinted rows, the
          // weekend veil, the row grid lines and the period gutter (all of
          // those are opaque hit-test targets that would otherwise swallow the
          // tap), and BELOW every tile and marker (later Stack children win the
          // hit test first), so a tap on a block still belongs to that block.
          if (widget.onEmptySlotTap != null)
            Positioned.fill(
              child: GestureDetector(
                key: const ValueKey('grid-empty-slot-layer'),
                behavior: HitTestBehavior.opaque,
                onTapUp: _onEmptyTap,
              ),
            ),
          // tiles
          for (final p in placed)
            _GridTile(
              key: ValueKey('${p.event.id}:${p.run.top}'),
              event: p.event,
              placed: p,
              editable: _editable(p.event),
              userTime: widget.userTime,
              days: widget.days,
              layout: layout,
              canvasKey: _canvasKey,
              dayWidth: widget.dayWidth,
              style: widget.cardStyle ?? const CourseCardStyle(),
              onCommit: (ev, s, e) => widget.onCommitMove(ev, s, e),
              onPreview: _setPreview,
              onMessage: widget.onMessage,
            ),
          if (_preview != null) _previewGhost(_preview!),
          for (final e in widget.events)
            if (e.type == EventType.deadline) _deadline(e),
          // The current-time rule sits above the tiles but starts after the
          // period gutter, so the 节次 column stays readable. Today's segment is
          // opaque; the other days are dimmed so the current column stands out.
          _GridNowLine(
            userTime: widget.userTime,
            days: widget.days,
            layout: layout,
            dayWidth: widget.dayWidth,
          ),
        ],
      ),
    );
  }

  /// Maps a tap on the empty-slot layer to (day, row). The layer fills the
  /// canvas, so [details.localPosition] is already in canvas coordinates.
  /// Taps on the left period gutter are ignored (they are labels, not slots).
  void _onEmptyTap(TapUpDetails details) {
    final callback = widget.onEmptySlotTap;
    if (callback == null) return;
    if (widget.dayWidth <= 0 ||
        widget.layout.rows.isEmpty ||
        widget.days.isEmpty) {
      return;
    }
    final local = details.localPosition;
    final dx = local.dx - GridViewContent.leftWidth;
    if (dx < 0) return;
    final day = (dx / widget.dayWidth)
        .floor()
        .clamp(0, widget.days.length - 1);
    final rowIndex = (local.dy / widget.layout.rowHeight)
        .floor()
        .clamp(0, widget.layout.rows.length - 1);
    final row = widget.layout.rows[rowIndex];
    callback(widget.days[day], row.start, row.end, row.periodNo);
  }

  bool _editable(UiEvent e) {
    switch (e.type) {
      case EventType.todoBlock:
        return true;
      case EventType.course:
      case EventType.recurringSchedule:
        return widget.courseEditable;
      case EventType.deadline:
        return false;
    }
  }

  /// Places every span event onto its day(s) with simple per-day lane
  /// interval colouring over the row-clipped segments.
  List<_Placed> _place(_GridLayout layout) {
    final placed = <_Placed>[];
    for (var day = 0; day < widget.days.length; day++) {
      final dayDate = widget.days[day];
      final segs = <({UiEvent event, _EventRun run, double top, double bottom})>[];
      for (final e in widget.events) {
        if (e.type == EventType.deadline) continue;
        final ls = widget.userTime.localFromUtc(e.startUtc);
        if (!(ls.year == dayDate.year && ls.month == dayDate.month && ls.day == dayDate.day)) {
          continue;
        }
        final le = widget.userTime.localFromUtc(e.endUtc);
        final runs = layout.runsFor(day, ls.hour * 60 + ls.minute, le.hour * 60 + le.minute);
        for (final run in runs) {
          segs.add((event: e, run: run, top: run.top, bottom: run.bottom));
        }
      }
      segs.sort((a, b) => a.top.compareTo(b.top));
      final laneEnd = <double>[];
      final laneOf = <Object, int>{};
      for (final s in segs) {
        var lane = -1;
        for (var i = 0; i < laneEnd.length; i++) {
          if (laneEnd[i] <= s.top + 0.5) {
            lane = i;
            break;
          }
        }
        if (lane < 0) {
          lane = laneEnd.length;
          laneEnd.add(0);
        }
        laneEnd[lane] = s.bottom;
        laneOf[s] = lane;
      }
      final laneCount = laneEnd.isEmpty ? 1 : laneEnd.length;
      for (final s in segs) {
        placed.add(_Placed(s.event, s.run, day, laneOf[s]!, laneCount));
      }
    }
    placed.sort((a, b) {
      int rank(UiEvent e) => e.type == EventType.todoBlock ? 1 : 0;
      final c = rank(a.event).compareTo(rank(b.event));
      return c != 0 ? c : a.run.top.compareTo(b.run.top);
    });
    return placed;
  }

  /// Ghost at the drag target (docs/grid-view-web.md §4: a live dashed preview
  /// in the pointer's column; the source block stays put and just dims). A
  /// separate overlay avoids re-parenting the dragging tile, which is what
  /// caused the A<->B flicker when the source was repositioned mid-drag.
  Widget _previewGhost(_GridDragPreview p) {
    final top = widget.layout.yForMinute(p.startMinute);
    final bottom = widget.layout.yForMinute(p.endMinute);
    // The ghost honours the same gap as the tiles it previews.
    final margin = (widget.cardStyle ?? const CourseCardStyle()).margin;
    return Positioned(
      left: GridViewContent.leftWidth + p.day * widget.dayWidth + margin,
      top: top,
      width: math.max(widget.dayWidth - 2 * margin, 1.0),
      height: math.max(bottom - top, 14.0),
      child: IgnorePointer(
        key: const ValueKey('grid-drag-ghost'),
        child: Container(
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.10),
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: Colors.black45, width: 1.5),
          ),
        ),
      ),
    );
  }

  Widget _deadline(UiEvent e) {
    final local = widget.userTime.localFromUtc(e.startUtc);
    var day = -1;
    for (var i = 0; i < widget.days.length; i++) {
      final d = widget.days[i];
      if (d.year == local.year && d.month == local.month && d.day == local.day) {
        day = i;
        break;
      }
    }
    if (day < 0) return const SizedBox.shrink();
    final minute = local.hour * 60 + local.minute;
    final y = widget.layout.yForMinute(minute);
    return Positioned(
      top: (y - 9).clamp(0.0, widget.layout.height - 18),
      left: GridViewContent.leftWidth + day * widget.dayWidth + 2,
      width: widget.dayWidth - 4,
      height: 18,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _showDeadlineDetail(e),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          alignment: Alignment.centerLeft,
          decoration: BoxDecoration(
            color: const Color(0xFFFFEBEE),
            border: Border.all(color: AppTheme.deadlineColor),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            '${e.title} · ${_hhmm(minute)}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 8.5,
              fontWeight: FontWeight.w600,
              color: AppTheme.deadlineColor,
            ),
          ),
        ),
      ),
    );
  }

  /// Deadline detail: exact due instant, how many time blocks the task has,
  /// and which of them are completed.
  Future<void> _showDeadlineDetail(UiEvent e) async {
    final snap = widget.snapshot;
    final blocks = <TodoBlock>[
      if (snap != null) ...liveBlocks(snap, todoId: e.sourceId).map((l) => l.value),
    ]..sort((a, b) => a.startAt.compareTo(b.startAt));
    final done = blocks.where((b) => b.status == BlockStatus.completed).length;
    final local = widget.userTime.localFromUtc(e.startUtc);

    await showAppDialog<void>(
      context: context,
      title: e.title,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              const Icon(Icons.flag, size: 16, color: AppTheme.deadlineColor),
              const SizedBox(width: 6),
              Text('${e.reminder ? '提醒' : '截止'} ${_dateTime(local)}',
                  style: const TextStyle(color: AppTheme.deadlineColor, fontWeight: FontWeight.w600)),
            ]),
            const SizedBox(height: 10),
            Text('时间块 $done/${blocks.length} 已完成',
                style: const TextStyle(fontSize: 13)),
            if (blocks.isEmpty)
              const Padding(
                padding: EdgeInsets.only(top: 6),
                child: Text('尚未安排时间块', style: TextStyle(fontSize: 12, color: Colors.grey)),
              )
            else
              for (final b in blocks) _blockRow(b),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(), child: const Text('关闭')),
      ],
    );
  }

  Widget _blockRow(TodoBlock b) {
    final s = widget.userTime.localFromUtc(b.startAt);
    final e = widget.userTime.localFromUtc(b.endAt);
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
                Text('${s.month}月${s.day}日 ${_hhmm(s.hour * 60 + s.minute)}'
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

  /// The 上午/下午 boundary: a solid rule between the two tinted halves. The
  /// capsule label was removed — the background tint change plus this rule
  /// already carry the distinction.
  Widget _pmDivider(int pmStart) {
    final colors = Theme.of(context).colorScheme;
    return Positioned(
      top: pmStart * widget.layout.rowHeight,
      left: GridViewContent.leftWidth,
      width: 7 * widget.dayWidth,
      height: 2,
      child: Container(color: colors.outlineVariant),
    );
  }

  static String _hhmm(int minute) => '${(minute ~/ 60).toString().padLeft(2, '0')}:${(minute % 60).toString().padLeft(2, '0')}';
}

/// One event tile on the grid canvas.
///
/// Drag semantics follow docs/grid-view-web.md §4: todo blocks are always
/// editable; course/recurring tiles only when the course switch is on. Body
/// drag moves the occurrence (can change weekday for todo blocks), top/bottom
/// edge drag resizes and snaps to 上课/下课 times. All local-time arithmetic
/// happens in the user's fixed timezone.
/// Current-time orange rule for the 课表 grid.
///
/// It starts at the right edge of the period gutter: the old design printed
/// 「现在 HH:mm」 over the 节次 column, which hid the period numbers. Today's
/// day segment is fully opaque; the other days are drawn at 50% so the current
/// weekday is obvious without shouting across the whole grid.
class _GridNowLine extends ConsumerWidget {
  const _GridNowLine({
    required this.userTime,
    required this.days,
    required this.layout,
    required this.dayWidth,
  });

  final UserTime userTime;
  final List<tz.TZDateTime> days;
  final _GridLayout layout;
  final double dayWidth;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final now = ref.watch(serverNowProvider).value;
    if (now == null) return const SizedBox.shrink();
    final local = userTime.localFromUtc(now);
    final todayIndex = days.indexWhere(
      (d) => d.year == local.year && d.month == local.month && d.day == local.day,
    );
    // The rule belongs to the week on screen only.
    if (todayIndex < 0) return const SizedBox.shrink();
    final minute = local.hour * 60 + local.minute;
    final y = layout.yForMinute(minute);
    return Positioned(
      top: y - 1,
      left: GridViewContent.leftWidth,
      width: 7 * dayWidth,
      height: 2,
      child: IgnorePointer(
        child: Row(
          children: [
            for (var d = 0; d < 7; d++)
              Expanded(
                child: Container(
                  color: AppTheme.nowLineColor.withValues(
                    alpha: d == todayIndex ? 1.0 : 0.5,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _GridTile extends ConsumerStatefulWidget {
  const _GridTile({
    super.key,
    required this.event,
    required this.placed,
    required this.editable,
    required this.userTime,
    required this.days,
    required this.layout,
    required this.canvasKey,
    required this.dayWidth,
    required this.style,
    required this.onCommit,
    required this.onPreview,
    required this.onMessage,
  });

  final UiEvent event;
  final _Placed placed;
  final bool editable;
  final UserTime userTime;
  final List<tz.TZDateTime> days;
  final _GridLayout layout;
  final GlobalKey canvasKey;
  final double dayWidth;

  /// Opacity / corner radius / gaps / text scale of this tile.
  final CourseCardStyle style;
  final void Function(UiEvent, DateTime, DateTime) onCommit;
  final ValueChanged<_GridDragPreview?> onPreview;
  final ValueChanged<String> onMessage;

  @override
  ConsumerState<_GridTile> createState() => _GridTileState();
}

class _GridTileState extends ConsumerState<_GridTile> {
  bool _dragging = false;
  int _mode = 0; // 0 body, 1 top resize, 2 bottom resize
  late int _origStart;
  late int _origEnd;
  late int _origDay;
  int? _candStart;
  int? _candEnd;
  int? _candDay;
  RenderBox? _canvasBox;

  @override
  Widget build(BuildContext context) {
    final p = widget.placed;
    final style = widget.style;
    final margin = style.margin;
    final laneW = math.max(widget.dayWidth / p.laneCount, 1.0);
    final color = _colorFor(widget.event);
    final conflict = widget.event.conflict;
    // Line budget for the title / location, adjustable in Settings.
    final lines = ref.watch(tileTextLinesProvider);

    // The source tile stays at its clipped slot (dimmed) while dragging; the
    // target slot is shown by the parent's ghost preview. Repositioning the
    // source here made the preview disagree with the row-clipped committed
    // render, which flickered between the two positions.
    //
    // The tile keeps one card gap inside its slot: half a gap per side (the
    // configured margin), so neighbouring tiles and rows read as separate
    // cards. A margin near the clamp's maximum must never produce a
    // non-positive box, hence the 1 dp floor.
    final left = GridViewContent.leftWidth +
        p.day * widget.dayWidth +
        p.lane * laneW +
        margin;

    return Positioned(
      left: left,
      top: p.run.top + margin,
      width: math.max(laneW - 2 * margin, 1.0),
      height: math.max(p.run.height - 2 * margin, 1.0),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _openInfo(),
        // Long-press gating: a plain swipe must scroll the timetable (phones
        // have no wheel), so a block is moved/resized by pressing and holding
        // first. A long press is never claimed by the enclosing scrollable, so
        // the two gestures cannot fight — and the details still carry
        // globalPosition, so cross-day moves keep working.
        onLongPressStart: widget.editable ? _onDragStart : null,
        onLongPressMoveUpdate: widget.editable ? _onDragUpdate : null,
        onLongPressEnd: widget.editable ? (_) => _finish() : null,
        onLongPressCancel: widget.editable ? _finish : null,
        child: Container(
          decoration: BoxDecoration(
            color: _dragging
                ? color.withValues(alpha: 0.35)
                : color.withValues(alpha: style.opacity),
            borderRadius: BorderRadius.circular(style.borderRadius),
            border: Border.all(
              color: _dragging
                  ? color.withValues(alpha: 0.9)
                  : conflict == ConflictState.hard
                      ? Colors.red
                      : conflict == ConflictState.soft
                          ? Colors.orangeAccent
                          : Colors.transparent,
              width: _dragging ? 1.5 : (conflict == ConflictState.none ? 0 : 1.5),
            ),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
          child: Stack(children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Flexible(
                  child: Text(widget.event.title,
                      maxLines: lines.title,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          color: Colors.white,
                          fontSize: 10.5 * style.fontScale,
                          fontWeight: FontWeight.w600)),
                ),
                if (widget.event.location != null && widget.event.location!.isNotEmpty)
                  Flexible(
                    child: Text(widget.event.location!,
                        maxLines: lines.location,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            color: Colors.white70,
                            fontSize: 9 * style.fontScale)),
                  ),
              ],
            ),
            if (widget.editable) ...[
              Positioned(left: 0, right: 0, top: 0, height: 5,
                  child: _handle(color, 1)),
              Positioned(left: 0, right: 0, bottom: 0, height: 5,
                  child: _handle(color, 2)),
            ],
          ]),
        ),
      ),
    );
  }

  Widget _handle(Color base, int mode) => Container(
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.25),
          borderRadius: BorderRadius.circular(2),
        ),
        child: Center(
          child: Container(width: 14, height: 2, color: Colors.white.withValues(alpha: 0.7)),
        ),
      );

  Color _colorFor(UiEvent e) => AppTheme.parseHex(e.color) ??
      switch (e.type) {
        EventType.course => AppTheme.courseColor,
        EventType.recurringSchedule => AppTheme.scheduleColor,
        EventType.todoBlock => AppTheme.blockColor,
        EventType.deadline => AppTheme.deadlineColor,
      };

  /// Full detail for the tapped tile: type, **start and end time**, room,
  /// teacher and note. Todo blocks can also edit their block note here.
  void _openInfo() {
    final e = widget.event;
    final start = widget.userTime.localFromUtc(e.startUtc);
    final end = widget.userTime.localFromUtc(e.endUtc);
    final typeLabel = switch (e.type) {
      EventType.course => '课程',
      EventType.recurringSchedule => '周期安排',
      EventType.todoBlock => '待办时间块',
      EventType.deadline => '截止',
    };
    final rows = <({String label, String value})>[
      (label: '类型', value: typeLabel),
      (label: '开始', value: _stamp(start)),
      (label: '结束', value: _stamp(end)),
      if (e.location != null && e.location!.isNotEmpty)
        (label: '地点', value: e.location!),
      if (e.teacher != null && e.teacher!.isNotEmpty)
        (label: '教师', value: e.teacher!),
      if (e.note != null && e.note!.isNotEmpty) (label: '备注', value: e.note!),
    ];

    showAppDialog<void>(
      context: context,
      title: e.title,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final r in rows)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 44,
                      child: Text(r.label,
                          style: const TextStyle(fontSize: 12, color: Colors.grey)),
                    ),
                    Expanded(child: Text(r.value, style: const TextStyle(fontSize: 13))),
                  ],
                ),
              ),
          ],
        ),
      ),
      actions: [
        if (e.type == EventType.todoBlock)
          TextButton(
            onPressed: () {
              Navigator.of(context, rootNavigator: true).pop();
              _editBlockNote();
            },
            child: const Text('编辑备注'),
          ),
        TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(), child: const Text('关闭')),
      ],
    );
  }

  /// Edits the blockNote of this todo block (local-first: the mirror + queue
  /// update immediately, the sync engine pushes in the background).
  Future<void> _editBlockNote() async {
    final controller = TextEditingController(text: widget.event.note ?? '');
    final text = await showAppDialog<String>(
      context: context,
      title: '编辑备注',
      content: TextField(
        controller: controller,
        autofocus: true,
        maxLines: 3,
        decoration: const InputDecoration(labelText: '备注', hintText: '例如：先做第 3 章习题'),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(), child: const Text('取消')),
        FilledButton(
          onPressed: () => Navigator.of(context, rootNavigator: true).pop(controller.text.trim()),
          child: const Text('保存'),
        ),
      ],
    );
    controller.dispose();
    if (text == null) return; // cancelled
    await ref.read(calendarControllerProvider.notifier).updateBlockNote(
          blockId: widget.event.sourceId,
          note: text,
        );
  }

  /// `M月d日 HH:mm` in the user's fixed timezone.
  String _stamp(DateTime local) =>
      '${local.month}月${local.day}日 '
      '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';

  // ---- drag / resize -------------------------------------------------------

  void _onDragStart(LongPressStartDetails details) {
    final size = context.size;
    if (size == null) return;
    final dyLocal = details.localPosition.dy;
    _mode = dyLocal < 6 ? 1 : (dyLocal > size.height - 6 ? 2 : 0);
    if (_mode != 0 && widget.event.type == EventType.deadline) _mode = 0;

    final ls = widget.userTime.localFromUtc(widget.event.startUtc);
    final le = widget.userTime.localFromUtc(widget.event.endUtc);
    _origStart = ls.hour * 60 + ls.minute;
    _origEnd = le.hour * 60 + le.minute;
    _origDay = ls.weekday - 1;
    _candStart = null;
    _candEnd = null;
    _candDay = null;
    _canvasBox = widget.canvasKey.currentContext?.findRenderObject() as RenderBox?;
    widget.onPreview(null);
    setState(() => _dragging = true);
  }

  void _onDragUpdate(LongPressMoveUpdateDetails details) {
    if (!_dragging) return;
    final box = _canvasBox;
    if (box == null) return;
    final point = box.globalToLocal(details.globalPosition);
    final yMin = widget.layout.minuteAtY(point.dy.clamp(0.0, widget.layout.height));
    final xDay = ((point.dx - GridViewContent.leftWidth) / widget.dayWidth)
        .floor()
        .clamp(0, 6);

    int day;
    int newStart;
    int newEnd;
    if (_mode == 0) {
      // body move: duration preserved, tile start follows the pointer
      day = xDay;
      final dur = _origEnd - _origStart;
      var start = _snap5(yMin);
      var end = start + dur;
      if (end > 24 * 60) {
        end = 24 * 60;
        start = (end - dur).clamp(0, 24 * 60 - 15);
      }
      if (start < 0) {
        start = 0;
        end = dur < 15 ? 15 : dur;
      }
      newStart = start;
      newEnd = end;
    } else {
      day = _origDay;
      if (_mode == 1) {
        final snapped = _snapNearest(yMin, widget.layout.starts);
        newEnd = _origEnd;
        newStart = (snapped).clamp(0, newEnd - 15);
      } else {
        final snapped = _snapNearest(yMin, widget.layout.ends);
        newStart = _origStart;
        newEnd = snapped.clamp(newStart + 15, 24 * 60);
      }
    }
    if (newStart >= newEnd) return;
    setState(() {
      _candStart = newStart;
      _candEnd = newEnd;
      _candDay = day;
    });
    widget.onPreview(_GridDragPreview(day: day, startMinute: newStart, endMinute: newEnd));
  }

  int _snap5(int minute) => _snapStep(minute, 5);

  int _snapStep(int minute, int step) {
    final q = (minute / step).round();
    return (q * step).clamp(0, 24 * 60);
  }

  int _snapNearest(int minute, List<int> targets) {
    if (targets.isEmpty) return minute.clamp(0, 24 * 60);
    var best = targets.first;
    var dist = (best - minute).abs();
    for (final t in targets.skip(1)) {
      final d = (t - minute).abs();
      if (d < dist) {
        best = t;
        dist = d;
      }
    }
    return best;
  }

  void _finish() {
    if (!_dragging) return;
    final start = _candStart;
    final end = _candEnd;
    final day = _candDay ?? _origDay;
    setState(() {
      _dragging = false;
      _candStart = null;
      _candEnd = null;
      _candDay = null;
    });
    _canvasBox = null;
    widget.onPreview(null);
    if (start == null || end == null) return;
    final date = widget.days[day];
    final userTime = widget.userTime;
    final ns = userTime.fromLocalParts(
        date.year, date.month, date.day, start ~/ 60, start % 60);
    final ne = userTime.fromLocalParts(
        date.year, date.month, date.day, end ~/ 60, end % 60);
    if (!userTime.sameLocalDay(ns, ne)) {
      widget.onMessage('时间块不能跨午夜');
      return;
    }
    final origStartUtc = widget.event.startUtc;
    final origEndUtc = widget.event.endUtc;
    if (ns.toUtc().isAtSameMomentAs(origStartUtc) &&
        ne.toUtc().isAtSameMomentAs(origEndUtc)) {
      return;
    }
    widget.onCommit(widget.event, ns.toUtc(), ne.toUtc());
  }
}