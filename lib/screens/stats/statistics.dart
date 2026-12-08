import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../components/header.dart';
import '../../services/business_stats.dart';
import '../../utils/constants.dart';
import '../../utils/numbers.dart';
import '../../utils/ui.dart';
import '../transactions/transaction_history.dart';
import 'airtime_rate_sheet.dart';
import 'insight_widgets.dart';
import 'sim_balances.dart';

/// Business insights: profit and where it comes from (commission, selling
/// above the bundle price, buying airtime below face value), airtime used,
/// customers and sales per offer, for one day, 7 days, 30 days or a year.
class StatisticsPage extends StatefulWidget {
  final bool isDashboard;
  const StatisticsPage({super.key, this.isDashboard = false});

  @override
  State<StatisticsPage> createState() => _StatisticsPageState();
}

class _StatisticsPageState extends State<StatisticsPage> {
  Period _period = Period.current(Timeframe.day);
  List<Sale> _sales = const [];
  List<Sale> _previous = const [];
  List<AirtimeRate> _rates = const [];
  List<NewClient> _newClients = const [];
  int _previousNewClients = 0;
  bool _loading = true;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final request = ++_request;
    final period = _period;
    setState(() => _loading = true);
    final sales = await BusinessStats.salesOf(period);
    final rates = await BusinessStats.purchaseRates();
    final newClients = await BusinessStats.newClientsOf(period);
    // A newer period was picked while this one loaded.
    if (!mounted || request != _request) return;
    setState(() {
      _sales = sales.current;
      _previous = sales.previous;
      _rates = rates;
      _newClients = newClients.current;
      _previousNewClients = newClients.previous;
      _loading = false;
    });
  }

  void _show(Period period) {
    if (period == _period) return;
    _period = period;
    _load();
  }

  Future<void> _editRate() async {
    await showAirtimeRateSheet(context, rates: _rates);
    if (mounted) _load();
  }

  @override
  Widget build(BuildContext context) {
    final period = _period;
    final buckets = BusinessStats.perBucket(_sales, period);
    final totals = SalesTotals.sum(buckets);
    final previous = SalesTotals.of(_previous);

    return Scaffold(
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.zero,
          children: [
            header(context, 'Business Insights', hideBack: widget.isDashboard),
            const SizedBox(height: kPagePadding / 2),
            _PeriodPicker(period: period, onChanged: _show),
            SizedBox(
              height: 3,
              child: _loading ? const LinearProgressIndicator() : null,
            ),
            const SizedBox(height: kPagePadding / 2),
            _ProfitHero(
              period: period,
              totals: totals,
              previous: previous,
              rateSet: _rates.isNotEmpty,
              onSetRate: _editRate,
            ),
            _AirtimeSection(
              period: period,
              buckets: buckets,
              totals: totals,
              rates: _rates,
              onEditRate: _editRate,
            ),
            _CommissionSection(
                period: period, buckets: buckets, totals: totals),
            _PataTwiceSection(period: period, sales: _sales),
            _ExtraSection(period: period, buckets: buckets, totals: totals),
            _ProfitSection(
              period: period,
              buckets: buckets,
              totals: totals,
              showRate: _rates.isNotEmpty || totals.rateProfit != 0,
            ),
            _CustomersSection(period: period, buckets: buckets, totals: totals),
            _NewClientsSection(
              period: period,
              clients: _newClients,
              previous: _previousNewClients,
            ),
            _OffersSection(sales: _sales, totals: totals),
            const SizedBox(height: kPagePadding * 6),
          ],
        ),
      ),
    );
  }
}

/// Daily / Week / Month / Year, and the arrows that step through them.
class _PeriodPicker extends StatelessWidget {
  const _PeriodPicker({required this.period, required this.onChanged});

  final Period period;
  final ValueChanged<Period> onChanged;

  static const _names = {
    Timeframe.day: 'Daily',
    Timeframe.week: 'Week',
    Timeframe.month: 'Month',
    Timeframe.year: 'Year',
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final next = period.next;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: kPagePadding),
      child: Column(
        children: [
          SizedBox(
            width: double.infinity,
            child: SegmentedButton<Timeframe>(
              showSelectedIcon: false,
              segments: [
                for (final t in Timeframe.values)
                  ButtonSegment(value: t, label: Text(_names[t]!)),
              ],
              selected: {period.timeframe},
              // Keep the day being looked at: switching from yesterday to
              // Week shows the 7 days ending yesterday.
              onSelectionChanged: (s) => onChanged(Period(s.first, period.end)),
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              IconButton(
                tooltip: 'Before',
                icon: const Icon(Icons.chevron_left),
                onPressed: () => onChanged(period.previous),
              ),
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: () async {
                    final picked = await showDatePicker(
                      context: context,
                      initialDate: period.end,
                      firstDate: DateTime(2020),
                      lastDate: DateTime.now(),
                      helpText: period.timeframe == Timeframe.day
                          ? 'Pick a day'
                          : 'Pick the last day to show',
                    );
                    if (picked != null) {
                      onChanged(Period(period.timeframe, picked));
                    }
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.calendar_today_outlined,
                            size: 15, color: theme.hintColor),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            period.title,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleSmall
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              if (!period.isCurrent)
                TextButton(
                  onPressed: () => onChanged(Period.current(period.timeframe)),
                  child: const Text('Today'),
                ),
              IconButton(
                tooltip: 'After',
                icon: const Icon(Icons.chevron_right),
                onPressed: next == null ? null : () => onChanged(next),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// The headline: profit of the period, its change, and what it is made of.
class _ProfitHero extends StatelessWidget {
  const _ProfitHero({
    required this.period,
    required this.totals,
    required this.previous,
    required this.rateSet,
    required this.onSetRate,
  });

  final Period period;
  final SalesTotals totals;
  final SalesTotals previous;
  final bool rateSet;
  final VoidCallback onSetRate;

  static const _onCard = Colors.white;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(24);
    final muted = _onCard.withValues(alpha: 0.82);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
          kPagePadding, 0, kPagePadding, kPagePadding),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: radius,
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFF0B7A3B), Color(0xFF16A34A), Color(0xFF0E9F8E)],
            stops: [0.0, 0.55, 1.0],
          ),
          boxShadow: [
            BoxShadow(
              color: const Color(0xFF16A34A).withValues(alpha: 0.28),
              blurRadius: 22,
              offset: const Offset(0, 10),
            ),
          ],
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Profit · ${period.title}',
                  style: TextStyle(
                      color: muted, fontSize: 13, fontWeight: FontWeight.w600)),
              const SizedBox(height: 2),
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Text(
                  ksh(totals.profit).replaceFirst('Ksh', 'KES'),
                  style: const TextStyle(
                    color: _onCard,
                    fontSize: 34,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.8,
                  ),
                ),
              ),
              const SizedBox(height: 6),
              _change(),
              const SizedBox(height: 14),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  _part('Commission', totals.commission),
                  _plus(),
                  _part('Sold above price', totals.extra),
                  _plus(),
                  if (totals.repeatFees > 0) ...[
                    _part('Repeat fees', totals.repeatFees),
                    _plus(),
                  ],
                  if (rateSet)
                    _part('Airtime rate', totals.rateProfit)
                  else
                    _Pill(
                      onTap: onSetRate,
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.add, size: 14, color: _onCard),
                          SizedBox(width: 4),
                          Text('Set airtime rate',
                              style: TextStyle(
                                  color: _onCard,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700)),
                        ],
                      ),
                    ),
                  // Free bundles given for rewards points cost their price.
                  if (totals.rewards > 0) ...[
                    _minus(),
                    _part('Free bundles (${totals.rewards})',
                        totals.rewardsCost),
                  ],
                ],
              ),
              const SizedBox(height: 14),
              Container(height: 1, color: _onCard.withValues(alpha: 0.18)),
              const SizedBox(height: 10),
              Text(
                '${Numbers.formatNumber(totals.count)} sales · '
                '${ksh(totals.airtime)} airtime used · '
                '${totals.margin.toStringAsFixed(1)}% margin',
                style: TextStyle(
                    color: muted, fontSize: 12, fontWeight: FontWeight.w600),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _change() {
    final now = totals.profit, before = previous.profit;
    String text;
    IconData? icon;
    if (before == 0 && now == 0) {
      text =
          'No profit ${period.timeframe == Timeframe.day ? 'on this day' : 'in this period'} yet';
    } else if (before <= 0) {
      text = 'Nothing earned in ${period.previousName}';
    } else {
      final change = (now - before) / before * 100;
      icon = change >= 0 ? Icons.arrow_upward : Icons.arrow_downward;
      text = '${change.abs().toStringAsFixed(0)}% vs ${period.previousName} '
          '(${ksh(before)})';
    }
    return _Pill(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 13, color: _onCard),
            const SizedBox(width: 3),
          ],
          Flexible(
            child: Text(text,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    color: _onCard, fontSize: 12, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
  }

  Widget _part(String label, double value) => _Pill(
        child: Text.rich(
          TextSpan(children: [
            TextSpan(
                text: '$label ',
                style: TextStyle(color: _onCard.withValues(alpha: 0.85))),
            TextSpan(
                text: ksh(value),
                style: const TextStyle(fontWeight: FontWeight.w800)),
          ]),
          style: const TextStyle(color: _onCard, fontSize: 12),
        ),
      );

  Widget _plus() => Text('+',
      style: TextStyle(
          color: _onCard.withValues(alpha: 0.8), fontWeight: FontWeight.w800));

  Widget _minus() => Text('−',
      style: TextStyle(
          color: _onCard.withValues(alpha: 0.8), fontWeight: FontWeight.w800));
}

class _Pill extends StatelessWidget {
  const _Pill({required this.child, this.onTap});
  final Widget child;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.white.withValues(alpha: 0.16),
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          child: child,
        ),
      ),
    );
  }
}

/// Words for a bucket of [period]: hour, day or month.
String _unit(Period period) => switch (period.timeframe) {
      Timeframe.day => 'hour',
      Timeframe.year => 'month',
      _ => 'day',
    };

/// The average of [values] over the buckets with sales.
double _activeAverage(
    List<SalesTotals> buckets, double Function(SalesTotals) value) {
  final active = buckets.where((b) => b.count > 0).toList();
  if (active.isEmpty) return 0;
  return active.fold<double>(0, (s, b) => s + value(b)) / active.length;
}

/// The bucket where [value] is highest, as a stat.
Stat _best(Period period, List<SalesTotals> buckets,
    double Function(SalesTotals) value, String Function(num) format) {
  var best = -1;
  for (var i = 0; i < buckets.length; i++) {
    if (buckets[i].count == 0) continue;
    if (best < 0 || value(buckets[i]) > value(buckets[best])) best = i;
  }
  final label = 'Best ${_unit(period)}';
  if (best < 0) return Stat(label, '—');
  return Stat(label, format(value(buckets[best])),
      hint: period.bucketTitle(best));
}

class _AirtimeSection extends StatelessWidget {
  const _AirtimeSection({
    required this.period,
    required this.buckets,
    required this.totals,
    required this.rates,
    required this.onEditRate,
  });

  final Period period;
  final List<SalesTotals> buckets;
  final SalesTotals totals;
  final List<AirtimeRate> rates;
  final VoidCallback onEditRate;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final rateColor = ProfitColors.rate(context);
    final cost = BusinessStats.costPer100On(rates, period.end);
    final hasRate = rates.any((r) => !r.from.isAfter(period.end));
    final changedInPeriod = rates.any(
        (r) => r.from.isAfter(period.start) && !r.from.isAfter(period.end));
    String trim(double v) =>
        v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(1);

    return InsightSection(
      title: 'Airtime',
      subtitle: 'Airtime your sales used, and what it cost you',
      icon: Icons.sim_card_outlined,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SimBalances(),
          const SizedBox(height: 10),
          Material(
            color: tintOf(context, rateColor),
            borderRadius: BorderRadius.circular(14),
            child: InkWell(
              borderRadius: BorderRadius.circular(14),
              onTap: onEditRate,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
                child: Row(
                  children: [
                    Icon(Icons.sell_outlined,
                        color: readableOn(context, rateColor), size: 20),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            hasRate
                                ? 'Ksh ${trim(cost)} buys Ksh 100 airtime'
                                : 'Set the rate you buy airtime at',
                            style: theme.textTheme.bodyMedium
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                          Text(
                            hasRate
                                ? '${trim(100 - cost)}% discount'
                                    '${changedInPeriod ? ' · rate changed in this period, each day uses its own' : ''}'
                                : 'e.g. Ksh 90 for Ksh 100: the 10% you save is profit',
                            style: theme.textTheme.bodySmall
                                ?.copyWith(color: theme.hintColor),
                          ),
                        ],
                      ),
                    ),
                    TextButton(
                      onPressed: onEditRate,
                      child: Text(hasRate ? 'Edit' : 'Set rate'),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),
          StatRow([
            Stat('Airtime used', ksh(totals.airtime),
                hint: '${Numbers.formatNumber(totals.count)} sales'),
            Stat('It cost you', ksh(totals.airtimeCost)),
            Stat('Rate profit', ksh(totals.rateProfit, decimals: true),
                color: rateColor),
          ]),
          const SizedBox(height: 16),
          PeriodBarChart(
            period: period,
            series: [
              BarSeries('Airtime used', kPrimaryColor,
                  [for (final b in buckets) b.airtime]),
            ],
            average: _activeAverage(buckets, (b) => b.airtime),
          ),
        ],
      ),
    );
  }
}

class _CommissionSection extends StatelessWidget {
  const _CommissionSection(
      {required this.period, required this.buckets, required this.totals});

  final Period period;
  final List<SalesTotals> buckets;
  final SalesTotals totals;

  @override
  Widget build(BuildContext context) {
    final color = ProfitColors.commission(context);
    double value(SalesTotals b) => b.commission;
    String money(num v) => ksh(v, decimals: true);
    return InsightSection(
      title: 'Commission',
      subtitle: '10% of the bundle price on Bingwa (*180*) bundles',
      icon: Icons.percent,
      color: color,
      child: Column(
        children: [
          StatRow([
            Stat('Commission', money(totals.commission), color: color),
            Stat('Avg / ${_unit(period)}',
                money(_activeAverage(buckets, value))),
            _best(period, buckets, value, money),
          ]),
          const SizedBox(height: 16),
          PeriodBarChart(
            period: period,
            format: money,
            series: [
              BarSeries(
                  'Commission', color, [for (final b in buckets) value(b)])
            ],
            average: _activeAverage(buckets, value),
          ),
          BreakdownTable(
            period: period,
            buckets: buckets,
            columns: [
              BreakdownColumn('Sales', (t) => t.count.toDouble()),
              BreakdownColumn('Airtime', (t) => t.airtime),
              BreakdownColumn('Commission', value, color: color, bold: true),
            ],
          ),
        ],
      ),
    );
  }
}

/// Pata Twice: bundles sold again to customers Safaricom had already
/// recommended that day. The airtime goes out, the commission does not come
/// in, and the customer may have paid a repeat fee. For the period picked
/// above, per bundle price (20, 55, ...), with the total.
class _PataTwiceSection extends StatelessWidget {
  const _PataTwiceSection({required this.period, required this.sales});

  final Period period;

  /// The period's sales (all of them; the Pata Twice ones are picked here).
  final List<Sale> sales;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    const color = kIndigoColor;
    final body = theme.textTheme.bodyMedium;
    final bold = body?.copyWith(fontWeight: FontWeight.w700);
    final head = theme.textTheme.bodySmall?.copyWith(
      color: theme.hintColor,
      fontWeight: FontWeight.w600,
    );
    final rows = BusinessStats.pataTwiceByBundle(sales);
    final total = SalesTotals.sum(rows.map((row) => row.totals));
    Widget cell(String text, TextStyle? style, {bool start = false}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Text(text,
              style: style, textAlign: start ? TextAlign.start : TextAlign.end),
        );
    TableRow line(String label, SalesTotals t, {bool isTotal = false}) =>
        TableRow(
          decoration: isTotal
              ? BoxDecoration(
                  border: Border(top: BorderSide(color: theme.dividerColor)))
              : null,
          children: [
            cell(label, isTotal ? bold : body, start: true),
            cell('${t.count}', isTotal ? bold : body),
            cell(ksh(t.airtime), bold?.copyWith(color: color)),
            cell(
                ksh(t.commissionMissed, decimals: true), isTotal ? bold : body),
            cell(ksh(t.repeatFees),
                (isTotal ? bold : body)?.copyWith(color: Colors.green)),
          ],
        );
    return InsightSection(
      title: 'Pata Twice',
      subtitle: 'Sold again to customers already recommended that day '
          '(${_periodLabel(period)}): the airtime is used, Safaricom pays no '
          'commission, and the customer may pay a repeat fee',
      icon: Icons.repeat_on_rounded,
      color: color,
      child: rows.isEmpty
          ? Text('No Pata Twice sales in this period',
              style: body?.copyWith(color: theme.hintColor))
          : Table(
              columnWidths: const {
                0: FlexColumnWidth(1.1),
                1: FlexColumnWidth(0.8),
                2: FlexColumnWidth(1.2),
                3: FlexColumnWidth(1.3),
                4: FlexColumnWidth(1.2),
              },
              children: [
                TableRow(children: [
                  cell('Bundle', head, start: true),
                  cell('Sales', head),
                  cell('Airtime', head),
                  cell('No comm.', head),
                  cell('Repeat fees', head),
                ]),
                for (final row in rows)
                  line('Ksh ${row.bundlePrice}', row.totals),
                if (rows.length > 1) line('Total', total, isTotal: true),
              ],
            ),
    );
  }
}

/// "today", "these 7 days", ... for the section subtitles.
String _periodLabel(Period period) => switch (period.timeframe) {
      Timeframe.day => period.isCurrent ? 'today' : 'this day',
      Timeframe.week => 'these 7 days',
      Timeframe.month => 'these 30 days',
      Timeframe.year => 'these 12 months',
    };

class _ExtraSection extends StatelessWidget {
  const _ExtraSection(
      {required this.period, required this.buckets, required this.totals});

  final Period period;
  final List<SalesTotals> buckets;
  final SalesTotals totals;

  @override
  Widget build(BuildContext context) {
    final color = ProfitColors.extra(context);
    double value(SalesTotals b) => b.extra;
    final aboveSales = totals.count == 0 ? 0.0 : totals.extra / totals.count;
    return InsightSection(
      title: 'Sold above bundle price',
      subtitle: 'What customers paid above the bundle price, e.g. 1 on a 20 '
          'bundle sold at 21',
      icon: Icons.trending_up,
      color: color,
      child: Column(
        children: [
          StatRow([
            Stat('Above price', ksh(totals.extra), color: color),
            Stat('Per sale', ksh(aboveSales, decimals: true)),
            _best(period, buckets, value, ksh),
          ]),
          const SizedBox(height: 16),
          PeriodBarChart(
            period: period,
            series: [
              BarSeries('Sold above price', color,
                  [for (final b in buckets) value(b)])
            ],
            average: _activeAverage(buckets, value),
          ),
          BreakdownTable(
            period: period,
            buckets: buckets,
            columns: [
              BreakdownColumn('Sales', (t) => t.count.toDouble()),
              BreakdownColumn('Paid', (t) => t.paid),
              BreakdownColumn('Above', value, color: color, bold: true),
            ],
          ),
        ],
      ),
    );
  }
}

/// Profit per bucket, stacked by where it came from, with each part's share.
class _ProfitSection extends StatelessWidget {
  const _ProfitSection({
    required this.period,
    required this.buckets,
    required this.totals,
    required this.showRate,
  });

  final Period period;
  final List<SalesTotals> buckets;
  final SalesTotals totals;
  final bool showRate;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final parts = [
      _Part('Commission', 'Comm.', ProfitColors.commission(context),
          (b) => b.commission),
      _Part(
          'Above price', 'Above', ProfitColors.extra(context), (b) => b.extra),
      if (showRate)
        _Part('Airtime rate', 'Rate', ProfitColors.rate(context),
            (b) => b.rateProfit),
    ];
    final positive =
        parts.fold<double>(0, (s, p) => s + math.max(0, p.value(totals)));

    return InsightSection(
      title: 'Profit',
      subtitle: showRate
          ? 'Commission + sold above bundle price + airtime rate'
          : 'Commission + sold above bundle price',
      icon: Icons.account_balance_wallet_outlined,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Each part's share of the profit.
          if (positive > 0) ...[
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: SizedBox(
                height: 12,
                child: Row(
                  children: [
                    for (final p in parts)
                      if (p.value(totals) > 0)
                        Expanded(
                          flex: math.max(
                              1, (p.value(totals) / positive * 1000).round()),
                          child: Container(
                            margin: const EdgeInsets.only(right: 2),
                            color: p.color,
                          ),
                        ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 10),
          ],
          StatRow([
            for (final p in parts)
              Stat(
                p.name,
                ksh(p.value(totals)),
                color: p.color,
                hint: positive > 0 && p.value(totals) > 0
                    ? '${(p.value(totals) / positive * 100).toStringAsFixed(0)}% of profit'
                    : null,
              ),
          ]),
          const SizedBox(height: 16),
          PeriodBarChart(
            period: period,
            series: [
              for (final p in parts)
                BarSeries(
                    p.name, p.color, [for (final b in buckets) p.value(b)]),
            ],
            average: _activeAverage(
                buckets, (b) => showRate ? b.profit : b.salesProfit),
          ),
          BreakdownTable(
            period: period,
            buckets: buckets,
            columns: [
              for (final p in parts)
                BreakdownColumn(p.short, p.value, color: p.color),
              BreakdownColumn(
                  'Profit', (t) => showRate ? t.profit : t.salesProfit,
                  bold: true),
            ],
          ),
          if (totals.count > 0)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                'Customers paid ${ksh(totals.paid)}; the airtime cost you '
                '${ksh(totals.airtimeCost)} and earned '
                '${ksh(totals.commission)} commission.',
                style:
                    theme.textTheme.bodySmall?.copyWith(color: theme.hintColor),
              ),
            ),
        ],
      ),
    );
  }
}

/// A part of profit: its name, short name for tables, colour and value.
class _Part {
  const _Part(this.name, this.short, this.color, this.value);
  final String name;
  final String short;
  final Color color;
  final double Function(SalesTotals totals) value;
}

class _CustomersSection extends StatelessWidget {
  const _CustomersSection(
      {required this.period, required this.buckets, required this.totals});

  final Period period;
  final List<SalesTotals> buckets;
  final SalesTotals totals;

  @override
  Widget build(BuildContext context) {
    String count(num v) => Numbers.formatNumber(v.round());
    double value(SalesTotals b) => b.count.toDouble();
    return InsightSection(
      title: 'Customers',
      subtitle: 'Sales that went through, per ${_unit(period)}',
      icon: Icons.people_alt_outlined,
      color: kIndigoColor,
      child: Column(
        children: [
          StatRow([
            Stat('Sales', count(totals.count)),
            Stat('Avg sale',
                ksh(totals.count == 0 ? 0 : totals.paid / totals.count)),
            _best(period, buckets, value, (v) => '${count(v)} sales'),
          ]),
          const SizedBox(height: 16),
          PeriodBarChart(
            period: period,
            format: (v) => '${count(v)} sales',
            series: [
              BarSeries(
                  'Sales', kPrimaryColor, [for (final b in buckets) value(b)])
            ],
            average: _activeAverage(buckets, value),
          ),
        ],
      ),
    );
  }
}

/// Customers who bought for the first time in the period, and what they
/// bought: per bundle, per hour/day/month, and one by one.
class _NewClientsSection extends StatefulWidget {
  const _NewClientsSection({
    required this.period,
    required this.clients,
    required this.previous,
  });

  final Period period;
  final List<NewClient> clients;
  final int previous;

  @override
  State<_NewClientsSection> createState() => _NewClientsSectionState();
}

class _NewClientsSectionState extends State<_NewClientsSection> {
  static const _collapsed = 10;
  bool _all = false;

  int? _bucketOf(DateTime t) {
    final p = widget.period;
    if (t.isBefore(p.start) || !t.isBefore(p.endExclusive)) return null;
    return switch (p.timeframe) {
      Timeframe.day => t.hour,
      Timeframe.year => (t.year - p.start.year) * 12 + t.month - p.start.month,
      _ => DateTime.utc(t.year, t.month, t.day)
          .difference(DateTime.utc(p.start.year, p.start.month, p.start.day))
          .inDays,
    };
  }

  String _when(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    final time = '${two(t.hour)}:${two(t.minute)}';
    return widget.period.timeframe == Timeframe.day
        ? time
        : '${t.day} ${Period.months[t.month - 1]} $time';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hint = theme.textTheme.bodySmall?.copyWith(color: theme.hintColor);
    final bold =
        theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w800);
    final period = widget.period;
    final clients = widget.clients;
    String count(num v) => Numbers.formatNumber(v.round());

    final perBucket = List<double>.filled(period.bucketCount, 0);
    for (final c in clients) {
      final i = _bucketOf(c.time);
      if (i != null && i < perBucket.length) perBucket[i]++;
    }
    final byBundle = <int, ({String name, int count})>{};
    for (final c in clients) {
      final had = byBundle[c.amount];
      byBundle[c.amount] = (name: c.offerName, count: (had?.count ?? 0) + 1);
    }
    final bundles = byBundle.entries.toList()
      ..sort((a, b) => b.value.count.compareTo(a.value.count));
    final change = clients.length - widget.previous;
    final sign = change > 0 ? '+' : '';
    final shown =
        _all ? clients : clients.take(_collapsed).toList(growable: false);

    return InsightSection(
      title: 'New clients',
      subtitle: 'First purchase on this phone, and the bundle bought',
      icon: Icons.person_add_alt_1_outlined,
      color: kPrimaryColor,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          StatRow([
            Stat('New clients', count(clients.length)),
            Stat(
              'vs ${period.previousName}',
              '$sign${count(change)}',
              color: change > 0
                  ? kPrimaryColor
                  : change < 0
                      ? kErrorColor
                      : null,
            ),
            Stat(
              'Top bundle',
              bundles.isEmpty ? '-' : 'Ksh ${bundles.first.key}',
            ),
          ]),
          if (clients.isEmpty) ...[
            const SizedBox(height: 12),
            Text('No new clients in this period', style: hint),
          ] else ...[
            const SizedBox(height: 16),
            PeriodBarChart(
              period: period,
              format: (v) => '${count(v)} new',
              series: [BarSeries('New clients', kPrimaryColor, perBucket)],
            ),
            const SizedBox(height: 16),
            Text('By bundle', style: bold),
            const SizedBox(height: 6),
            for (final b in bundles)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    Text('Ksh ${b.key}', style: bold),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(b.value.name,
                          overflow: TextOverflow.ellipsis, style: hint),
                    ),
                    const SizedBox(width: 8),
                    Text('${count(b.value.count)} new',
                        style: theme.textTheme.bodySmall
                            ?.copyWith(fontWeight: FontWeight.w700)),
                  ],
                ),
              ),
            const SizedBox(height: 12),
            Text('Clients', style: bold),
            for (final c in shown)
              InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () => Navigator.of(context)
                    .push(appRoute(TransactionHistoryPage(query: c.phone))),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 7),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              c.name.isEmpty
                                  ? c.phone
                                  : '${c.name} - ${c.phone}',
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodyMedium
                                  ?.copyWith(fontWeight: FontWeight.w600),
                            ),
                            Text('${c.offerName} - ${_when(c.time)}',
                                overflow: TextOverflow.ellipsis, style: hint),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text('Ksh ${c.amount}', style: bold),
                    ],
                  ),
                ),
              ),
            if (clients.length > _collapsed)
              TextButton(
                onPressed: () => setState(() => _all = !_all),
                child: Text(_all
                    ? 'Show fewer'
                    : 'Show all ${count(clients.length)} new clients'),
              ),
          ],
        ],
      ),
    );
  }
}

/// Each offer amount's sales, largest first, as a share of the money taken.
class _OffersSection extends StatelessWidget {
  const _OffersSection({required this.sales, required this.totals});

  final List<Sale> sales;
  final SalesTotals totals;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final byAmount = <int, SalesTotals>{};
    for (final sale in sales) {
      byAmount.putIfAbsent(sale.amount, SalesTotals.new).add(sale);
    }
    final offers = byAmount.entries.toList()
      ..sort((a, b) => b.value.paid.compareTo(a.value.paid));
    final top = offers.isEmpty ? 0.0 : offers.first.value.paid;

    return InsightSection(
      title: 'Sales by offer',
      subtitle: 'Tap an offer to see its transactions',
      icon: Icons.local_offer_outlined,
      color: kWarningColor,
      child: offers.isEmpty
          ? Text('No sales in this period',
              style:
                  theme.textTheme.bodySmall?.copyWith(color: theme.hintColor))
          : Column(
              children: [
                for (final offer in offers)
                  InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => Navigator.of(context).push(appRoute(
                        TransactionHistoryPage(query: offer.key.toString()))),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 7),
                      child: Column(
                        children: [
                          Row(
                            children: [
                              Text('Ksh ${offer.key}',
                                  style: theme.textTheme.bodyMedium
                                      ?.copyWith(fontWeight: FontWeight.w800)),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  '${Numbers.formatNumber(offer.value.count)} sales · '
                                  '${ksh(offer.value.profit)} profit',
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodySmall
                                      ?.copyWith(color: theme.hintColor),
                                ),
                              ),
                              Text(
                                '${ksh(offer.value.paid)} · '
                                '${(totals.paid == 0 ? 0 : offer.value.paid / totals.paid * 100).toStringAsFixed(0)}%',
                                style: theme.textTheme.bodySmall
                                    ?.copyWith(fontWeight: FontWeight.w700),
                              ),
                            ],
                          ),
                          const SizedBox(height: 5),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(4),
                            child: LinearProgressIndicator(
                              value: top == 0 ? 0 : offer.value.paid / top,
                              minHeight: 6,
                              color: kPrimaryColor,
                              backgroundColor: theme.colorScheme.onSurface
                                  .withValues(alpha: 0.06),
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
}
