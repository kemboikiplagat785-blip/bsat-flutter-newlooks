import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';

import '../../services/business_stats.dart';
import '../../utils/constants.dart';
import '../../utils/numbers.dart';
import '../../utils/ui.dart';

/// The building blocks of Business insights: a section card, stat tiles, a
/// bar chart (plain or stacked) and a breakdown table.

/// The three parts of profit keep one colour each on every chart and table.
/// Checked for colour-blind separation and contrast in light and dark.
class ProfitColors {
  static bool _dark(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark;

  static Color commission(BuildContext context) =>
      _dark(context) ? const Color(0xFF7C7FF5) : const Color(0xFF6366F1);

  static Color extra(BuildContext context) => const Color(0xFFD97706);

  static Color rate(BuildContext context) =>
      _dark(context) ? const Color(0xFF0FA898) : const Color(0xFF0E9F8E);
}

/// Ksh with thousands separators; [decimals] only below 100.
String ksh(num value, {bool decimals = false}) {
  final negative = value < 0;
  final abs = value.abs();
  String text;
  if (decimals && abs < 100 && abs != abs.roundToDouble()) {
    text = abs.toStringAsFixed(1);
  } else {
    text = Numbers.formatNumber(abs.round());
  }
  return '${negative ? '−' : ''}Ksh $text';
}

/// A titled card holding one part of the page.
class InsightSection extends StatelessWidget {
  const InsightSection({
    super.key,
    required this.title,
    required this.child,
    this.subtitle,
    this.icon,
    this.color,
    this.trailing,
  });

  final String title;
  final String? subtitle;
  final IconData? icon;
  final Color? color;
  final Widget? trailing;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = color ?? kPrimaryColor;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
          kPagePadding, 0, kPagePadding, kPagePadding),
      child: Container(
        padding: const EdgeInsets.all(kPagePadding * 0.8),
        decoration: surfaceDecoration(context),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (icon != null) ...[
                  Container(
                    padding: const EdgeInsets.all(7),
                    decoration: BoxDecoration(
                      color: tintOf(context, accent),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(icon,
                        size: 18, color: readableOn(context, accent)),
                  ),
                  const SizedBox(width: 10),
                ],
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title,
                          style: theme.textTheme.titleSmall
                              ?.copyWith(fontWeight: FontWeight.w700)),
                      if (subtitle != null)
                        Text(subtitle!,
                            style: theme.textTheme.bodySmall
                                ?.copyWith(color: theme.hintColor)),
                    ],
                  ),
                ),
                if (trailing != null) trailing!,
              ],
            ),
            const SizedBox(height: 14),
            child,
          ],
        ),
      ),
    );
  }
}

/// One number with its label, in a row of [StatRow].
class Stat {
  const Stat(this.label, this.value, {this.color, this.hint});
  final String label;
  final String value;

  /// A dot beside the label, naming the series the number belongs to.
  final Color? color;
  final String? hint;
}

class StatRow extends StatelessWidget {
  const StatRow(this.stats, {super.key});
  final List<Stat> stats;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < stats.length; i++) ...[
          if (i > 0) const SizedBox(width: 8),
          Expanded(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
              decoration: BoxDecoration(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.04),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      if (stats[i].color != null) ...[
                        Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                              color: stats[i].color, shape: BoxShape.circle),
                        ),
                        const SizedBox(width: 5),
                      ],
                      Flexible(
                        child: Text(
                          stats[i].label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall
                              ?.copyWith(color: theme.hintColor),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      stats[i].value,
                      style: theme.textTheme.titleSmall
                          ?.copyWith(fontWeight: FontWeight.w800),
                    ),
                  ),
                  if (stats[i].hint != null)
                    Text(
                      stats[i].hint!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall
                          ?.copyWith(color: theme.hintColor),
                    ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// A series of a [PeriodBarChart]: one value per bucket.
class BarSeries {
  const BarSeries(this.name, this.color, this.values);
  final String name;
  final Color color;
  final List<double> values;
}

/// Bars per bucket of [period]; several [series] stack. Negative values go
/// below zero. Touching a bar shows the bucket and each value.
class PeriodBarChart extends StatelessWidget {
  const PeriodBarChart({
    super.key,
    required this.period,
    required this.series,
    this.format = ksh,
    this.average,
  });

  final Period period;
  final List<BarSeries> series;
  final String Function(num value) format;

  /// Drawn as a dashed line, when given and above zero.
  final double? average;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final count = period.bucketCount;
    double maxY = 0, minY = 0;
    for (var i = 0; i < count; i++) {
      var up = 0.0, down = 0.0;
      for (final s in series) {
        final v = s.values[i];
        v >= 0 ? up += v : down += v;
      }
      maxY = math.max(maxY, up);
      minY = math.min(minY, down);
    }
    final empty = maxY == 0 && minY == 0;
    if (empty) maxY = 10;
    final top = _niceCeil(maxY * 1.1);
    final bottom = minY < 0 ? -_niceCeil(-minY * 1.1) : 0.0;
    final interval = _niceCeil((top - bottom) / 4);

    final labelEvery = switch (period.timeframe) {
      Timeframe.day => 4,
      Timeframe.week => 1,
      Timeframe.month => 5,
      Timeframe.year => 2,
    };
    final barWidth = switch (period.timeframe) {
      Timeframe.day => 7.0,
      Timeframe.week => 18.0,
      Timeframe.month => 5.0,
      Timeframe.year => 12.0,
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (series.length > 1)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Wrap(
              spacing: 14,
              runSpacing: 4,
              children: [
                for (final s in series) _LegendDot(s.name, s.color),
              ],
            ),
          ),
        AspectRatio(
          aspectRatio: 1.8,
          child: Stack(
            children: [
              BarChart(
                BarChartData(
                  minY: bottom,
                  maxY: top,
                  alignment: BarChartAlignment.spaceAround,
                  borderData: FlBorderData(show: false),
                  gridData: FlGridData(
                    drawVerticalLine: false,
                    horizontalInterval: interval,
                    getDrawingHorizontalLine: (v) => FlLine(
                      color: v == 0
                          ? theme.hintColor.withValues(alpha: 0.5)
                          : hairlineColor(context).withValues(alpha: 0.6),
                      strokeWidth: 1,
                    ),
                  ),
                  extraLinesData: ExtraLinesData(horizontalLines: [
                    if (!empty && (average ?? 0) > 0)
                      HorizontalLine(
                        y: average!,
                        color: theme.hintColor,
                        strokeWidth: 1,
                        dashArray: [4, 4],
                        label: HorizontalLineLabel(
                          show: true,
                          alignment: Alignment.topRight,
                          style: theme.textTheme.labelSmall
                              ?.copyWith(color: theme.hintColor),
                          labelResolver: (_) => 'avg ${format(average!)}',
                        ),
                      ),
                  ]),
                  titlesData: FlTitlesData(
                    topTitles: const AxisTitles(),
                    rightTitles: const AxisTitles(),
                    leftTitles: AxisTitles(
                      sideTitles: SideTitles(
                        showTitles: true,
                        reservedSize: 40,
                        interval: interval,
                        getTitlesWidget: (v, meta) {
                          if (v == meta.max && v != 0) {
                            return const SizedBox.shrink();
                          }
                          return SideTitleWidget(
                            meta: meta,
                            child: Text(
                              Numbers.formatNumber(v.round(), leastK: 1000)
                                  .replaceFirst(RegExp('^-'), '−'),
                              style: theme.textTheme.labelSmall
                                  ?.copyWith(color: theme.hintColor),
                            ),
                          );
                        },
                      ),
                    ),
                    bottomTitles: AxisTitles(
                      sideTitles: SideTitles(
                        showTitles: true,
                        reservedSize: 24,
                        getTitlesWidget: (v, meta) {
                          final i = v.toInt();
                          if (i % labelEvery != 0 || i >= count) {
                            return const SizedBox.shrink();
                          }
                          return SideTitleWidget(
                            meta: meta,
                            child: Text(
                              period.bucketLabel(i),
                              style: theme.textTheme.labelSmall
                                  ?.copyWith(color: theme.hintColor),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                  barTouchData: BarTouchData(
                    enabled: !empty,
                    touchTooltipData: BarTouchTooltipData(
                      fitInsideHorizontally: true,
                      fitInsideVertically: true,
                      getTooltipColor: (_) => theme.colorScheme.inverseSurface,
                      getTooltipItem: (group, _, __, ___) {
                        final i = group.x;
                        final style = TextStyle(
                            color: theme.colorScheme.onInverseSurface,
                            fontSize: 12);
                        final total = series.fold<double>(
                            0, (sum, s) => sum + s.values[i]);
                        return BarTooltipItem(
                          '${period.bucketTitle(i)}\n',
                          style.copyWith(fontWeight: FontWeight.w700),
                          textAlign: TextAlign.left,
                          children: [
                            if (series.length > 1)
                              for (final s in series)
                                TextSpan(
                                    text: '${s.name}: ${format(s.values[i])}\n',
                                    style: style),
                            TextSpan(
                              text: series.length > 1
                                  ? 'Total ${format(total)}'
                                  : format(total),
                              style:
                                  style.copyWith(fontWeight: FontWeight.w800),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                  barGroups: [
                    for (var i = 0; i < count; i++)
                      BarChartGroupData(x: i, barRods: [_rod(i, barWidth)]),
                  ],
                ),
                duration: const Duration(milliseconds: 250),
              ),
              if (empty)
                Center(
                  child: Text(
                    'No sales ${period.timeframe == Timeframe.day ? 'on this day' : 'in this period'}',
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: theme.hintColor),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  BarChartRodData _rod(int i, double width) {
    var up = 0.0, down = 0.0;
    final stack = <BarChartRodStackItem>[];
    for (final s in series) {
      final v = s.values[i];
      if (v == 0) continue;
      if (v > 0) {
        stack.add(BarChartRodStackItem(up, up + v, s.color));
        up += v;
      } else {
        stack.add(BarChartRodStackItem(down + v, down, s.color));
        down += v;
      }
    }
    final single = series.length == 1;
    return BarChartRodData(
      fromY: down,
      toY: up,
      width: width,
      color: single ? series.first.color : Colors.transparent,
      rodStackItems: single ? const [] : stack,
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(up > 0 ? math.min(4, width / 2) : 0),
        bottom: Radius.circular(down < 0 ? math.min(4, width / 2) : 0),
      ),
    );
  }

  /// 1, 2, 2.5 or 5 times a power of ten, at least [v].
  static double _niceCeil(double v) {
    if (v <= 0) return 1;
    final p = math.pow(10, (math.log(v) / math.ln10).floor()).toDouble();
    for (final m in [1.0, 2.0, 2.5, 5.0, 10.0]) {
      if (m * p >= v) return m * p;
    }
    return 10 * p;
  }
}

class _LegendDot extends StatelessWidget {
  const _LegendDot(this.label, this.color);
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 10,
          height: 10,
          decoration: BoxDecoration(
            color: color,
            borderRadius: BorderRadius.circular(3),
          ),
        ),
        const SizedBox(width: 5),
        Text(label, style: Theme.of(context).textTheme.labelSmall),
      ],
    );
  }
}

/// A column of a [BreakdownTable].
class BreakdownColumn {
  const BreakdownColumn(this.title, this.value,
      {this.color, this.bold = false});
  final String title;
  final double Function(SalesTotals totals) value;

  /// A dot in the heading, naming the series.
  final Color? color;
  final bool bold;
}

/// One row per bucket with sales, newest first, and a totals row. Shows
/// [collapsedRows] until expanded.
class BreakdownTable extends StatefulWidget {
  const BreakdownTable({
    super.key,
    required this.period,
    required this.buckets,
    required this.columns,
    this.collapsedRows = 7,
  });

  final Period period;
  final List<SalesTotals> buckets;
  final List<BreakdownColumn> columns;
  final int collapsedRows;

  @override
  State<BreakdownTable> createState() => _BreakdownTableState();
}

class _BreakdownTableState extends State<BreakdownTable> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final rows = [
      for (var i = widget.buckets.length - 1; i >= 0; i--)
        if (widget.buckets[i].count > 0) i
    ];
    if (rows.isEmpty) return const SizedBox.shrink();
    final shown = _expanded ? rows : rows.take(widget.collapsedRows).toList();
    final total = SalesTotals.sum(widget.buckets);

    final head = theme.textTheme.labelSmall
        ?.copyWith(color: theme.hintColor, fontWeight: FontWeight.w700);
    final body = theme.textTheme.bodySmall;
    final strong = body?.copyWith(fontWeight: FontWeight.w800);

    Widget cell(String text, TextStyle? style, {bool first = false}) =>
        Expanded(
          flex: first ? 5 : 4,
          child: Text(
            text,
            textAlign: first ? TextAlign.left : TextAlign.right,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: style,
          ),
        );

    Widget row(String label, SalesTotals t, {bool isTotal = false}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 7),
          child: Row(children: [
            cell(label, isTotal ? strong : body, first: true),
            for (final c in widget.columns)
              cell(_amount(c.value(t)), isTotal || c.bold ? strong : body),
          ]),
        );

    final divider = Divider(height: 1, color: hairlineColor(context));
    return Column(
      children: [
        const SizedBox(height: 12),
        Row(children: [
          cell(widget.period.timeframe == Timeframe.day ? 'Hour' : 'Date', head,
              first: true),
          for (final c in widget.columns)
            Expanded(
              flex: 4,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (c.color != null) ...[
                    Container(
                      width: 7,
                      height: 7,
                      decoration:
                          BoxDecoration(color: c.color, shape: BoxShape.circle),
                    ),
                    const SizedBox(width: 4),
                  ],
                  Flexible(
                    child: Text(c.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.right,
                        style: head),
                  ),
                ],
              ),
            ),
        ]),
        const SizedBox(height: 4),
        divider,
        for (final i in shown) ...[
          row(_rowLabel(i), widget.buckets[i]),
          divider,
        ],
        row('Total', total, isTotal: true),
        if (rows.length > widget.collapsedRows)
          TextButton(
            onPressed: () => setState(() => _expanded = !_expanded),
            child: Text(_expanded ? 'Show less' : 'Show all ${rows.length}'),
          ),
      ],
    );
  }

  String _rowLabel(int i) => widget.period.bucketTitle(i);

  static String _amount(double v) {
    final rounded = (v * 10).round() / 10;
    final text = rounded == rounded.roundToDouble()
        ? Numbers.formatNumber(rounded.abs().round())
        : rounded.abs().toStringAsFixed(1);
    return rounded < 0 ? '−$text' : text;
  }
}
