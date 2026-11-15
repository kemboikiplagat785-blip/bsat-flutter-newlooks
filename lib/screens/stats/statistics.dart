import 'package:bsat/screens/stats/daily_value_performance_over_time.dart';
import 'package:flutter/material.dart';
import 'package:bsat/utils/ui.dart';

import './airtime_per_day.dart';
import './commission.dart';
import 'sales_volume_per_offer.dart';
import '../../components/header.dart';
import '../../utils/constants.dart';

class StatisticsPage extends StatefulWidget {
  final bool isDashboard;
  const StatisticsPage({super.key, this.isDashboard = false});

  @override
  State<StatisticsPage> createState() => _StatisticsPageState();
}

class _StatisticsPageState extends State<StatisticsPage> {
  @override
  void initState() {
    super.initState();
    // seperateAmounts();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            header(context, 'Business Insights', hideBack: widget.isDashboard),
            const SizedBox(height: kPagePadding),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: kPagePadding),
              child: Text('Airtime usage (Ksh)',
                  style: Theme.of(context).textTheme.titleSmall),
            ),
            const SizedBox(height: kPagePadding / 4),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: kPagePadding),
              child: Container(
                padding: const EdgeInsets.all(kPagePadding),
                decoration: surfaceDecoration(context),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(0),
                      child: AirtimePerDay(),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: kPagePadding),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: kPagePadding),
              child: Text('Commission (Ksh)',
                  style: Theme.of(context).textTheme.titleSmall),
            ),
            const SizedBox(height: kPagePadding / 4),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: kPagePadding),
              child: Container(
                padding: const EdgeInsets.all(kPagePadding),
                decoration: surfaceDecoration(context),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(0),
                      child: CommissionGraph(),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: kPagePadding),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: kPagePadding),
              child: Text('Daily customers',
                  style: Theme.of(context).textTheme.titleSmall),
            ),
            const SizedBox(height: kPagePadding / 4),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: kPagePadding),
              child: Container(
                padding: const EdgeInsets.all(kPagePadding),
                decoration: surfaceDecoration(context),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    const SizedBox(height: kPagePadding),
                    Padding(
                      padding: const EdgeInsets.all(0),
                      child: ValuePerformanceOverTime(),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: kPagePadding),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: kPagePadding),
              child: Text('Sales (Ksh)',
                  style: Theme.of(context).textTheme.titleSmall),
            ),
            const SizedBox(height: kPagePadding / 4),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: kPagePadding),
              child: Container(
                padding: const EdgeInsets.all(kPagePadding),
                decoration: surfaceDecoration(context),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    const SizedBox(height: kPagePadding),
                    Padding(
                      padding: const EdgeInsets.all(0),
                      child: SalesVolumePerOffer(),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: kPagePadding * 7),
          ],
        ),
      ),
    );
  }
}
