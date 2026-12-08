import 'package:bsat/components/button_descriptive.dart';
import 'package:bsat/components/header.dart';
import 'package:bsat/components/section_header.dart';
import 'package:bsat/screens/home/home.dart';
import 'package:bsat/screens/messaging/inbox.dart';
import 'package:bsat/screens/stats/statistics.dart';
import 'package:bsat/screens/transactions/confirm_transactions.dart';
import 'package:bsat/screens/transactions/transaction_history.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/ui.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../blacklist.dart';
import '../clients/clients.dart';
import '../clients/rewards.dart';
import '../clients/sync_data.dart';

/// Everything the app has recorded: transactions, messages and clients.
class DataPage extends StatefulWidget {
  const DataPage({super.key});

  @override
  State<DataPage> createState() => _DataPageState();
}

class _DataPageState extends State<DataPage> {
  void _open(Widget page) => Navigator.of(context).push(appRoute(page));

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: SingleChildScrollView(
          child: Column(
            children: [
              header(context, "My data", hideBack: true),
              const SizedBox(height: 8),
              sectionHeader("Transactions"),
              buttonDescriptive(
                context,
                title: 'Recent transactions',
                subtitle: 'History',
                onTap: () => _open(const TransactionHistoryPage()),
                icon: const Icon(CupertinoIcons.clock_fill,
                    color: kPrimaryColor),
              ),
              buttonDescriptive(
                context,
                title: 'Find received payments that were not processed, and retry them',
                subtitle: 'Check transactions',
                onTap: () => _open(const ConfirmTransactionsPage()),
                icon: const Icon(CupertinoIcons.checkmark_shield_fill,
                    color: kIndigoColor),
              ),
              buttonDescriptive(
                context,
                title: 'Airtime usage, commission earned, sales volumes, etc',
                subtitle: 'Business insights',
                onTap: () => _open(const StatisticsPage()),
                icon: Icon(CupertinoIcons.chart_bar_alt_fill,
                    color: Theme.of(context).colorScheme.secondary),
              ),
              buttonDescriptive(
                context,
                title: 'View your MPESA and Safaricom inbox',
                subtitle: 'Inbox',
                onTap: () => _open(const InboxPage()),
                icon: const Icon(CupertinoIcons.envelope_fill,
                    color: kWarningColor),
              ),
              const SizedBox(height: 28),
              sectionHeader("Clients"),
              buttonDescriptive(
                context,
                title: 'View and manage your clients',
                subtitle: 'My clients',
                onTap: () => _open(const ClientsPage()),
                icon: const Icon(CupertinoIcons.person_2_fill,
                    color: kPrimaryColor),
              ),
              buttonDescriptive(
                context,
                title: 'Points for purchases and referrals, free bundles',
                subtitle: 'Customer rewards',
                onTap: () => _open(const RewardsPage()),
                icon: const Icon(Icons.card_giftcard_rounded,
                    color: kWarningColor),
              ),
              buttonDescriptive(
                context,
                title: 'View and manage your blacklisted clients',
                subtitle: 'Blacklisted clients',
                onTap: () => _open(BlacklistPage()),
                icon: const Icon(Icons.person_off_rounded, color: kErrorColor),
              ),
              buttonDescriptive(
                context,
                title: 'Get/export all clients and contacts data',
                subtitle: 'Sync client data',
                onTap: () => _open(const SyncDataPage()),
                icon: const Icon(CupertinoIcons.arrow_2_circlepath,
                    color: kIndigoColor),
              ),
              const SizedBox(height: kHomeNavClearance),
            ],
          ),
        ),
      ),
    );
  }
}
