import 'package:bsat/utils/constants.dart';
import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import '../../services/business_stats.dart';
import 'package:bsat/utils/date_ops.dart';

import '../../utils/numbers.dart';

class CommissionGraph extends StatefulWidget {
  const CommissionGraph({super.key});

  @override
  State<CommissionGraph> createState() => _CommissionGraphState();
}

class _CommissionGraphState extends State<CommissionGraph> {
  List<Color> gradientColors = [
    kIndigoColor,
    kPrimaryColor,
  ];

  bool showAvg = false;
  List<Map<String, dynamic>> commissionPerDay = [];
  // int days = 7; // or any number of days you want to show
  double highestCommission = 0;
  double avgCommission = 0;
  double commissionToday = 0;
  double commissionYesterday = 0;
  double commissionWeek = 0;
  double commissionMonth = 0;

  /// The two parts of the profit over the chosen timeframe.
  double timeframeCommission = 0;
  double timeframeExtra = 0;

  String _selectedTimeframe = 'week';

  int get days {
    switch (_selectedTimeframe) {
      case 'month':
        return 30;
      case 'year':
        return 365;
      case 'week':
      default:
        return 7;
    }
  }

  @override
  void initState() {
    super.initState();
    loadCommissionData();
  }

  Future<void> loadCommissionData() async {
    final data = await getCommissionPerDay(days);
    if (!mounted) return;
    setState(() {
      commissionPerDay = data;
    });
  }

  /// Profit per day: 10% commission on Bingwa bundles plus whatever the
  /// customer paid above the bundle price. The tiles always cover today,
  /// yesterday, the last 7 and the last 30 days, whatever the timeframe.
  Future<List<Map<String, dynamic>>> getCommissionPerDay(int days) async {
    final sales = await BusinessStats.sales(days < 30 ? 30 : days);
    double profit(Sale s) => s.profit;

    final perDay = BusinessStats.perDay(sales, days, profit);
    final totals = perDay.map((e) => (e['total'] as num).toDouble()).toList();
    highestCommission =
        totals.isEmpty ? 0 : totals.reduce((a, b) => a > b ? a : b);
    final soldDays = totals.where((t) => t != 0).toList();
    avgCommission = soldDays.isEmpty
        ? 0
        : soldDays.reduce((a, b) => a + b) / soldDays.length;

    commissionToday = BusinessStats.total(sales, 1, profit).toDouble();
    commissionYesterday = BusinessStats.yesterday(sales, profit).toDouble();
    commissionWeek = BusinessStats.total(sales, 7, profit).toDouble();
    commissionMonth = BusinessStats.total(sales, 30, profit).toDouble();
    timeframeCommission =
        BusinessStats.total(sales, days, (s) => s.commission).toDouble();
    timeframeExtra =
        BusinessStats.total(sales, days, (s) => s.extra).toDouble();
    return perDay;
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Container(
          padding: const EdgeInsets.symmetric(vertical: kPagePadding),
          decoration: BoxDecoration(
            color: Theme.of(context).cardColor,
            borderRadius: BorderRadius.circular(kBorderRadius),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Column(
                children: [
                  const Text('Today'),
                  const SizedBox(height: kPagePadding / 3),
                  Text(
                    Numbers.formatNumber(commissionToday.round()),
                    style: TextStyle(
                      // fontSize: 20,
                      fontWeight: FontWeight.bold,
                      color: Theme.of(context).indicatorColor,
                    ),
                  ),
                ],
              ),
              const SizedBox(width: kPagePadding),
              Column(
                children: [
                  const Text('Yesterday'),
                  const SizedBox(height: kPagePadding / 3),
                  Text(
                    Numbers.formatNumber(commissionYesterday.round()),
                    style: TextStyle(
                      // fontSize: 20,
                      fontWeight: FontWeight.bold,
                      color: Theme.of(context).indicatorColor,
                    ),
                  ),
                ],
              ),
              const SizedBox(width: kPagePadding),
              Column(
                children: [
                  const Text('Week'),
                  const SizedBox(height: kPagePadding / 3),
                  Text(
                    Numbers.formatNumber(commissionWeek.round()),
                    style: const TextStyle(
                      // fontSize: 20,
                      fontWeight: FontWeight.bold,
                      color: kErrorColor,
                    ),
                  ),
                ],
              ),
              const SizedBox(width: kPagePadding),
              Column(
                children: [
                  const Text('Month'),
                  const SizedBox(height: kPagePadding / 3),
                  Text(
                    Numbers.formatNumber(commissionMonth.round()),
                    style: const TextStyle(
                      // fontSize: 20,
                      fontWeight: FontWeight.bold,
                      color: kDarkerGreen,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: kPagePadding / 2),
        Text(
          'Commission Ksh ${Numbers.formatNumber(timeframeCommission.round())}'
          ' + sold above bundle price Ksh '
          '${Numbers.formatNumber(timeframeExtra.round())} '
          '(${_selectedTimeframe == 'week' ? 'last 7 days' : _selectedTimeframe == 'month' ? 'last 30 days' : 'last year'})',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8.0),
          child: DropdownButtonFormField<String>(
            initialValue: _selectedTimeframe,
            items: const [
              DropdownMenuItem(value: 'week', child: Text('Week')),
              DropdownMenuItem(value: 'month', child: Text('Month')),
              DropdownMenuItem(value: 'year', child: Text('Year')),
            ],
            onChanged: (value) async {
              if (value == null) return;
              setState(() {
                _selectedTimeframe = value;
              });
              await loadCommissionData();
            },
            decoration: InputDecoration(
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(kBorderRadius),
              ),
              labelText: 'Timeframe',
            ),
          ),
        ),
        const SizedBox(height: kPagePadding * 2),
        AspectRatio(
          aspectRatio: 1.70,
          child: Padding(
            padding: const EdgeInsets.only(
              right: 18,
              left: 12,
              top: 24,
              bottom: 12,
            ),
            child: LineChart(
              mainData(),
            ),
          ),
        ),
      ],
    );
  }

  Widget bottomTitleWidgets(double value, TitleMeta meta) {
    const style = TextStyle(
      fontWeight: FontWeight.bold,
      fontSize: 12,
    );
    Widget text;
    // Show date labels from commissionPerDay
    if (commissionPerDay.isNotEmpty &&
        value.toInt() < commissionPerDay.length) {
      if (_selectedTimeframe == 'month' || _selectedTimeframe == 'year') {
        // Show dd/MM
        text = Text(
          (commissionPerDay[value.toInt()]['date'] as String?)
                  ?.substring(0, 5) ??
              '',
          style: style,
        );
      } else {
        text = Text(
          // (commissionPerDay[value.toInt()]['date'] as String?)?.substring(0, 2) ??
          getDayOfWeek(
            toDateTime(
              commissionPerDay[value.toInt()]['date'],
              "00:00:00",
              delim: '/',
            ),
          ).substring(0, 3),
          // '',
          style: style,
        );
      }
    } else {
      text = const Text('', style: style);
    }

    return SideTitleWidget(
      meta: meta,
      child: text,
    );
  }

  Widget topTitleWidgets(double value, TitleMeta meta) {
    const style = TextStyle(
      fontWeight: FontWeight.bold,
      // fontSize: 16,
    );
    Widget text;
    // Show date labels from commissionPerDay
    if (commissionPerDay.isNotEmpty &&
        value.toInt() < commissionPerDay.length) {
      text = Text(
        Numbers.formatNumber(
            (commissionPerDay[value.toInt()]['total'] as num).toInt(),
            leastK: 1000),
        style: style,
      );
    } else {
      text = const Text('', style: style);
    }

    return SideTitleWidget(
      meta: meta,
      child: text,
    );
  }

  Widget leftTitleWidgets(double value, TitleMeta meta) {
    const style = TextStyle(
        // fontWeight: FontWeight.bold,
        // fontSize: 15,
        );
    String text =
        value == 0 ? '' : Numbers.formatNumber(value.toInt(), leastK: 1000);
    return Text(text, style: style, textAlign: TextAlign.left);
  }

  LineChartData mainData() {
    return LineChartData(
      lineTouchData: LineTouchData(
        touchTooltipData: LineTouchTooltipData(
          getTooltipItems: (List<LineBarSpot> touchedSpots) {
            return touchedSpots.map((spot) {
              return LineTooltipItem(
                '${commissionPerDay[spot.x.toInt()]['date']}:\n',
                const TextStyle(
                  color: kLightColor,
                  fontWeight: FontWeight.w100,
                ),
                children: [
                  TextSpan(
                    text: (spot.y as num?)?.toStringAsFixed(2) ?? '0.00',
                    style: const TextStyle(
                        color: Colors.yellow, fontWeight: FontWeight.bold),
                  ),
                ],
              );
            }).toList();
          },
        ),
      ),
      extraLinesData: ExtraLinesData(
        // showHorizontalLines: true,
        horizontalLines: [
          HorizontalLine(
            y: highestCommission > 0 ? highestCommission : 1,
            color: Colors.red.withValues(alpha: 0.5),
            strokeWidth: 1,
            dashArray: [5, 5],
          ),
          HorizontalLine(
            y: avgCommission > 0 ? avgCommission : 1,
            color: Colors.green.withValues(alpha: 0.5),
            strokeWidth: 1,
            dashArray: [5, 5],
          ),
        ],
      ),
      titlesData: FlTitlesData(
        show: true,
        rightTitles: const AxisTitles(
          sideTitles: SideTitles(showTitles: false),
        ),
        topTitles: AxisTitles(
          sideTitles: SideTitles(
            showTitles: true,
            reservedSize: 30,
            // interval: 1,
            getTitlesWidget: topTitleWidgets,
          ),
        ),
        bottomTitles: AxisTitles(
          sideTitles: SideTitles(
            showTitles: true,
            reservedSize: 30,
            // interval: 1,
            getTitlesWidget: bottomTitleWidgets,
          ),
        ),
        leftTitles: AxisTitles(
          sideTitles: SideTitles(
            showTitles: true,
            interval: highestCommission > 0 ? highestCommission / 5 : 1,
            getTitlesWidget: leftTitleWidgets,
            reservedSize: 42,
          ),
        ),
      ),
      borderData: FlBorderData(
        show: false,
      ),
      minX: 0,
      maxX: (commissionPerDay.isNotEmpty ? commissionPerDay.length - 1 : 6)
          .toDouble(),
      minY: 0,
      maxY: commissionPerDay.isNotEmpty
          ? (commissionPerDay
                  .map((e) => (e['total'] as num?) ?? 0)
                  .reduce((a, b) => a > b ? a : b) *
              1.2)
          : 6,
      lineBarsData: [
        LineChartBarData(
          spots: commissionPerDay.isNotEmpty
              ? List.generate(
                  commissionPerDay.length,
                  (i) => FlSpot(
                    i.toDouble(),
                    (commissionPerDay[i]['total'] as num?)?.toDouble() ?? 0,
                  ),
                )
              : const [
                  FlSpot(0, 0),
                ],
          isCurved: true,
          gradient: LinearGradient(
            colors: gradientColors,
          ),
          barWidth: 5,
          isStrokeCapRound: true,
          dotData: const FlDotData(
            show: false,
          ),
          belowBarData: BarAreaData(
            show: true,
            gradient: LinearGradient(
              colors: gradientColors
                  .map((color) => color.withValues(alpha: 0.3))
                  .toList(),
            ),
          ),
        ),
      ],
    );
  }
}
