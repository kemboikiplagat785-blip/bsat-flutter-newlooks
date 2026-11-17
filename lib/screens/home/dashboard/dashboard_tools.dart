import 'package:bsat/components/dialogs/use_another_phone_dialog.dart';
import 'package:bsat/components/quick_action_button.dart';
import 'package:bsat/screens/clients/clients.dart';
import 'package:bsat/screens/dialpad.dart';
import 'package:bsat/screens/messaging/inbox.dart';
import 'package:bsat/screens/offers/offers.dart';
import 'package:bsat/screens/replies/replies.dart';
import 'package:bsat/screens/settings/about.dart';
import 'package:bsat/screens/settings/settings.dart';
import 'package:bsat/screens/settings/subscription.dart';
import 'package:bsat/screens/tasks/tasks.dart';
import 'package:bsat/screens/transactions/confirm_transactions.dart';
import 'package:bsat/screens/transactions/transaction_history.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/ui.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

class _Tool {
  const _Tool(this.label, this.icon, this.color, this.onTap);

  final String label;
  final IconData icon;
  final Color color;
  final VoidCallback onTap;
}

/// The shortcuts on the dashboard: the tools an agent reaches for most. Every
/// tool, these included, also has a permanent place in the Data, Tools or
/// Settings tab.
class DashboardToolsSection extends StatelessWidget {
  const DashboardToolsSection({
    super.key,
    required this.onReload,
  });

  final VoidCallback onReload;

  @override
  Widget build(BuildContext context) {
    // Keep this widget presentation-only; it surfaces navigation shortcuts and
    // calls back into the parent to refresh state after returning from flows.
    final accent = Theme.of(context).colorScheme.secondary;

    void open(Widget page) {
      Navigator.of(context).push(appRoute(page)).then((value) => onReload());
    }

    final tools = [
      _Tool('Offers', CupertinoIcons.tag_fill, kErrorColor,
          () => open(const OffersPage())),
      _Tool('History', CupertinoIcons.clock_fill, kPrimaryColor,
          () => open(const TransactionHistoryPage())),
      _Tool('Check transactions', CupertinoIcons.checkmark_shield_fill,
          kIndigoColor, () => open(const ConfirmTransactionsPage())),
      _Tool('DialPad', Icons.dialpad_rounded, kErrorColor,
          () => open(DialPadScreen())),
      _Tool('Inbox', CupertinoIcons.envelope_fill, kWarningColor,
          () => open(const InboxPage())),
      _Tool('Clients', CupertinoIcons.person_2_fill, kPrimaryColor,
          () => open(const ClientsPage())),
      _Tool('Replies', CupertinoIcons.chat_bubble_text_fill, kIndigoColor,
          () => open(const RepliesPage())),
      _Tool('Scheduler', CupertinoIcons.calendar, kPrimaryColor,
          () => open(const TaskManagerPage())),
      _Tool(
          'Forward SMS (online/offline)',
          CupertinoIcons.arrow_right_arrow_left,
          accent,
          () => showUseAnotherPhoneDialog(context)),
      _Tool('Settings', CupertinoIcons.gear_alt_fill, kWarningColor,
          () => open(const SettingsPage())),
      _Tool('Subscription', CupertinoIcons.creditcard_fill, kPrimaryColor,
          () => open(const SubscriptionPage())),
      _Tool('About BSAT', CupertinoIcons.info_circle_fill, kIndigoColor,
          () => open(const AboutPage())),
    ];

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: kPagePadding),
      child: GridView.builder(
        shrinkWrap: true,
        padding: EdgeInsets.zero,
        physics: const NeverScrollableScrollPhysics(),
        itemCount: tools.length,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 4,
          crossAxisSpacing: 8,
          mainAxisSpacing: 8,
          // Fixed height, so two-line labels and large system fonts fit.
          mainAxisExtent:
              56 + MediaQuery.textScalerOf(context).scale(10.5) * 2.5,
        ),
        itemBuilder: (context, index) {
          final tool = tools[index];
          return QuickAction(
            icon: tool.icon,
            label: tool.label,
            color: tool.color,
            onTap: tool.onTap,
            context: context,
          );
        },
      ),
    );
  }
}
