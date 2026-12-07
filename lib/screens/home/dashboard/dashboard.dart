import 'dart:async';

import 'package:bsat/components/dialogs/confirm_delete_dialog.dart';
import 'package:bsat/components/dialogs/success_dialog.dart';
import 'package:bsat/components/transaction_list_item.dart';
import 'package:bsat/screens/home/dashboard/dashboard_tools.dart';
import 'package:bsat/screens/home/home.dart';
import 'package:bsat/screens/settings/how_to_use.dart';
import 'package:bsat/screens/settings/updater.dart';
import 'package:bsat/screens/stats/statistics.dart';
import 'package:bsat/screens/transactions/transaction_history.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/date_ops.dart';
import 'package:bsat/utils/numbers.dart';
import 'package:bsat/utils/ui.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../../components/app_paused.dart';
import '../../../../components/no_subscription.dart';
import '../../../../components/tool_button.dart';
import 'dashboard_view_model.dart';

/// Main dashboard surface: greets the agent, shows KPIs, and links to tools.
class DashBoardPage extends StatefulWidget {
  final bool isDashboard;

  /// Asks the home shell to show another tab (e.g. "All tools").
  final ValueChanged<HomeTab>? onOpenTab;

  const DashBoardPage({super.key, this.isDashboard = false, this.onOpenTab});

  @override
  State<DashBoardPage> createState() => _DashBoardPageState();
}

class _DashBoardPageState extends State<DashBoardPage>
    with WidgetsBindingObserver {
  late final DashboardViewModel _viewModel;

  @override
  void initState() {
    super.initState();
    // Set up the shared view model and start background data loading.
    _viewModel = DashboardViewModel();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_viewModel.initialize());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        unawaited(_viewModel.setAppActive(true));
        break;
      case AppLifecycleState.inactive:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
      case AppLifecycleState.hidden:
        unawaited(_viewModel.setAppActive(false));
        break;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _viewModel.dispose();
    super.dispose();
  }

  void _openHistory(DashboardViewModel vm, {String? query}) {
    Navigator.of(context)
        .push(appRoute(query == null
            ? const TransactionHistoryPage()
            : TransactionHistoryPage(query: query)))
        .then((value) => vm.reload());
  }

  /// "21:04", or "Mon 21:04" when it was not today.
  static String _pausedSince(DateTime at) {
    final now = DateTime.now();
    final hm = '${at.hour.toString().padLeft(2, '0')}:'
        '${at.minute.toString().padLeft(2, '0')}';
    final today =
        at.year == now.year && at.month == now.month && at.day == now.day;
    if (today) return hm;
    const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    return '${days[at.weekday - 1]} ${at.day}/${at.month} $hm';
  }

  Future<void> _togglePause(DashboardViewModel vm) async {
    if (vm.bsatPaused) {
      final retrying = await vm.setBsatPaused(false);
      if (!mounted) return;
      showSuccessDialog(context,
          text: switch (retrying) {
            0 => 'BSAT resumed.',
            1 => 'BSAT resumed. The payment kept as Paused is being retried.',
            _ => 'BSAT resumed. The $retrying payments kept as Paused are '
                'being retried, oldest first.',
          });
      return;
    }
    final confirmed = await showConfirmDeleteDialog(
      context,
      title: 'Pause BSAT on this phone?',
      message: 'Until you resume:\n'
          '- Nothing is dialed: new payments, retries, jobs from paired '
          'phones and payments already waiting to dial. They are kept in '
          'History as Paused and the customer gets your Paused reply. '
          'They are dialed by themselves when you resume.\n'
          '- Auto-retry, scheduled tasks and alarms stop.\n'
          '- A code you dial yourself from the dial pad still goes.\n\n'
          'Other phones are not affected.',
      btnText: 'Pause',
    );
    if (confirmed != true) return;
    await vm.setBsatPaused(true);
  }

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider<DashboardViewModel>.value(
      value: _viewModel,
      child: Consumer<DashboardViewModel>(
        builder: (context, vm, child) {
          final theme = Theme.of(context);
          return Scaffold(
            body: RefreshIndicator(
              onRefresh: vm.reload,
              child: SingleChildScrollView(
                physics: const AlwaysScrollableScrollPhysics(),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                          kPagePadding, 22, kPagePadding, 18),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  getGreeting(withEmoji: true),
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    color: theme.hintColor,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  vm.userName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.headlineMedium
                                      ?.copyWith(fontSize: 26),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 12),
                          IconButton(
                            tooltip:
                                vm.bsatPaused ? 'Resume BSAT' : 'Pause BSAT',
                            onPressed: () => _togglePause(vm),
                            style: IconButton.styleFrom(
                              backgroundColor: vm.bsatPaused
                                  ? kWarningColor
                                  : theme.cardColor,
                              foregroundColor: vm.bsatPaused
                                  ? Colors.white
                                  : theme.colorScheme.primary,
                              minimumSize: const Size(44, 44),
                              side: BorderSide(color: hairlineColor(context)),
                            ),
                            icon: Icon(
                                vm.bsatPaused
                                    ? CupertinoIcons.play_fill
                                    : CupertinoIcons.pause_fill,
                                size: 22),
                          ),
                          const SizedBox(width: 8),
                          IconButton(
                            tooltip: 'How to use BSAT',
                            onPressed: () => Navigator.of(context)
                                .push(appRoute(const HowToUsePage())),
                            style: IconButton.styleFrom(
                              backgroundColor: theme.cardColor,
                              foregroundColor: theme.colorScheme.primary,
                              minimumSize: const Size(44, 44),
                              side: BorderSide(color: hairlineColor(context)),
                            ),
                            icon: const Icon(
                                CupertinoIcons.question_circle_fill,
                                size: 24),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            width: 50,
                            height: 50,
                            padding: const EdgeInsets.all(7),
                            decoration: surfaceDecoration(context, radius: 16),
                            child: Image.asset('assets/icons/icon.png'),
                          ),
                        ],
                      ),
                    ),
                    Padding(
                      padding:
                          const EdgeInsets.symmetric(horizontal: kPagePadding),
                      child: _BalanceCard(vm: vm),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                          kPagePadding, 18, kPagePadding, 0),
                      child: Column(
                        children: [
                          if (vm.pendingUpdate != null)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 12),
                              child: NoticeBanner(
                                text: 'Version ${vm.pendingUpdate!.latest} is '
                                    "ready. See what's new",
                                color: kPrimaryColor,
                                icon: CupertinoIcons.arrow_down_circle_fill,
                                onTap: () async {
                                  await Navigator.of(context).push(
                                      appRoute(const ApkDownloaderPage()));
                                  vm.reload();
                                },
                              ),
                            ),
                          if (vm.bsatPaused)
                            appPausedButton(
                              context,
                              text: vm.bsatPausedAt == null
                                  ? 'BSAT is paused. Tap to resume'
                                  : 'BSAT paused since '
                                      '${_pausedSince(vm.bsatPausedAt!)}. '
                                      'Tap to resume',
                              onTap: () => _togglePause(vm),
                            ),
                          if (!vm.hasActiveSubscription)
                            noBalanceButton(context),
                          if (vm.offersMightHaveChanged)
                            appPausedButton(
                              context,
                              text:
                                  'Offers might have changed. Click to resume',
                              onTap: () async {
                                if ((await showConfirmDeleteDialog(
                                      context,
                                      title: 'Warning',
                                      message:
                                          'Make sure you have checked the offers and they are correct before resuming.',
                                    )) ??
                                    false) {
                                  await vm.acknowledgeOffersChecked();
                                  if (context.mounted) {
                                    showSuccessDialog(context, text: 'Resumed');
                                  }
                                }
                                vm.reload();
                              },
                            ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                          kPagePadding, 8, kPagePadding, 12),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text("History",
                                style: theme.textTheme.titleMedium
                                    ?.copyWith(fontSize: 17)),
                          ),
                          toolButton(
                            () => _openHistory(vm),
                            const Icon(CupertinoIcons.eye, size: 0),
                            "All (${vm.transactionToday}) >",
                            context,
                            withBorder: true,
                          ),
                        ],
                      ),
                    ),
                    Padding(
                      padding:
                          const EdgeInsets.symmetric(horizontal: kPagePadding),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _statusChips(context, vm),
                          vm.recentTransactions.isNotEmpty
                              ? _recentTransaction(context, vm)
                              : DecoratedBox(
                                  decoration:
                                      surfaceDecoration(context, radius: 18),
                                  child: const EmptyState(
                                    message: "No transactions today",
                                    icon: CupertinoIcons.clock,
                                  ),
                                ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                          kPagePadding, 14, kPagePadding, 4),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text("My tools",
                                style: theme.textTheme.titleMedium
                                    ?.copyWith(fontSize: 17)),
                          ),
                          if (widget.onOpenTab != null)
                            toolButton(
                              () => widget.onOpenTab!(HomeTab.tools),
                              const Icon(CupertinoIcons.eye, size: 0),
                              "All tools >",
                              context,
                              withBorder: true,
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 8),
                    if (vm.showToolsSection)
                      DashboardToolsSection(onReload: vm.reload),
                    const SizedBox(height: kHomeNavClearance),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// One pill per status that has transactions today; tapping opens History
  /// filtered to that status.
  Widget _statusChips(BuildContext context, DashboardViewModel vm) {
    final accent = Theme.of(context).colorScheme.secondary;
    const orange = Color(0xFFFFA500);
    const mint = Color(0xFF12B76A);
    final filters = <(int, IconData, String, String, Color)>[
      (
        vm.successfulConfirmedCount,
        CupertinoIcons.checkmark_seal_fill,
        TransactionStatuses.doneConfirmed,
        'successful(confirmed)',
        kPrimaryColor
      ),
      (
        vm.errorCount,
        CupertinoIcons.xmark_circle_fill,
        TransactionStatuses.error,
        'errors',
        kErrorColor
      ),
      (
        vm.successfulCount,
        CupertinoIcons.checkmark_alt,
        TransactionStatuses.successfulPending,
        'successful(pending)',
        kWarningColor
      ),
      (
        vm.advancedCount,
        CupertinoIcons.phone_circle_fill,
        TransactionStatuses.advancedUssd,
        'advanced',
        kPrimaryColor
      ),
      (
        vm.forwardedCount,
        CupertinoIcons.paperplane_fill,
        TransactionStatuses.forwarded,
        'Forwarded',
        kPrimaryColor
      ),
      (
        vm.forwardedPendingCount,
        CupertinoIcons.clock,
        TransactionStatuses.forwardedPending,
        'Forwarded (Pending)',
        orange
      ),
      (
        vm.forwardedConfirmedCount,
        CupertinoIcons.checkmark_circle_fill,
        TransactionStatuses.forwardedConfirmed,
        'Forwarded (Successful)',
        mint
      ),
      (
        vm.failedCount,
        CupertinoIcons.arrow_2_circlepath,
        TransactionStatuses.secondAttempt,
        'second attempt',
        kWarningColor
      ),
      (
        vm.pataMoreCount,
        Icons.add_card,
        TransactionStatuses.pataMore,
        'Pata More',
        kPrimaryColor
      ),
      (
        vm.pataTwiceCount,
        Icons.repeat_on_rounded,
        TransactionStatuses.pataTwice,
        'Pata Twice',
        kIndigoColor
      ),
      (
        vm.pausedCount,
        CupertinoIcons.pause_circle_fill,
        TransactionStatuses.paused,
        'paused',
        kWarningColor
      ),
      (
        vm.offerChangedCount,
        CupertinoIcons.shield_lefthalf_fill,
        TransactionStatuses.offerChanged,
        'offer changed',
        kWarningColor
      ),
      (
        vm.okoaCount,
        Icons.sailing_rounded,
        TransactionStatuses.hasOkoa,
        'okoa',
        accent
      ),
      (
        vm.unavailableCount,
        CupertinoIcons.exclamationmark_triangle,
        TransactionStatuses.unavailableOffer,
        'unavailable offers',
        accent
      ),
      (
        vm.blacklistedCount,
        Icons.person_off_outlined,
        'blacklist',
        'blacklisted',
        kErrorColor
      ),
      (
        vm.maskedCount,
        Icons.masks,
        TransactionStatuses.masked,
        'masked',
        kErrorColor
      ),
    ].where((filter) => filter.$1 > 0).toList();

    if (filters.isEmpty) return const SizedBox.shrink();

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Wrap(
        alignment: WrapAlignment.center,
        runAlignment: WrapAlignment.center,
        runSpacing: 8,
        spacing: 8,
        children: [
          for (final (count, icon, query, label, color) in filters)
            toolButton(
              () => _openHistory(vm, query: query),
              Icon(icon, color: color, size: 15),
              count.toString(),
              otherText: vm.verboseMode ? label : null,
              context,
              accentColor: color,
            ),
        ],
      ),
    );
  }

  Widget _recentTransaction(BuildContext context, DashboardViewModel vm) {
    final recent = vm.recentTransactions[0];
    final status = recent['status'];
    final isForwarded = status == TransactionStatuses.forwarded ||
        status == TransactionStatuses.forwardedPending ||
        status == TransactionStatuses.forwardedConfirmed ||
        status == TransactionStatuses.forwardedOnline;
    return transactionListItem(
      context,
      recent['number'],
      recent['amount'],
      status,
      recent['ussdReply'],
      recent['date'],
      recent['time'],
      recent['id'],
      recent['ussdDialed'],
      isForwarded ? 'Forwarded' : recent['source'],
      recent['simSubId'],
      recent['canRetry'] ?? 0,
      lineLimit: 1,
      recent["ussdReply"],
      destinationDeviceName:
          recent['forwardingRecipientDeviceName']?.toString(),
      transactionId: recent['transactionId']?.toString(),
    );
  }
}

/// The headline card: airtime balance and estimated commission, each hidden
/// until revealed. Tapping the card opens Business insights.
class _BalanceCard extends StatelessWidget {
  const _BalanceCard({required this.vm});

  final DashboardViewModel vm;

  static const _onCard = Colors.white;

  String get _balanceText {
    if (vm.hideBalance) return '••••';
    final balance = int.tryParse(vm.airtimeBalance);
    return balance == null ? '…' : Numbers.formatNumber(balance);
  }

  String get _commissionText {
    if (vm.hideCommission) return 'KES •••';
    final commission = vm.estimatedCommission;
    return 'KES ${Numbers.formatNumber(commission.isFinite ? commission.round() : 0)}';
  }

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(26);
    return DecoratedBox(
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
            color: const Color(0xFF16A34A).withValues(alpha: 0.30),
            blurRadius: 26,
            offset: const Offset(0, 12),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: Stack(
          children: [
            Positioned.fill(
              child: Image.asset(
                'assets/images/mesh_distorted.png',
                fit: BoxFit.cover,
                opacity: const AlwaysStoppedAnimation(0.16),
                color: Colors.white,
                colorBlendMode: BlendMode.srcIn,
              ),
            ),
            Material(
              type: MaterialType.transparency,
              child: InkWell(
                onTap: () => Navigator.of(context)
                    .push(appRoute(const StatisticsPage())),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 18, 14, 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              "Airtime Balance",
                              style: TextStyle(
                                color: _onCard.withValues(alpha: 0.82),
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          _CardButton(
                            tooltip: vm.hideBalance
                                ? 'Show balance'
                                : 'Hide balance',
                            icon: vm.hideBalance
                                ? CupertinoIcons.eye
                                : CupertinoIcons.eye_slash,
                            onTap: vm.toggleHideBalance,
                          ),
                        ],
                      ),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.baseline,
                        textBaseline: TextBaseline.alphabetic,
                        children: [
                          Text(
                            'KES',
                            style: TextStyle(
                              color: _onCard.withValues(alpha: 0.82),
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              _balanceText,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: _onCard,
                                fontSize: vm.hideBalance ? 24 : 34,
                                height: vm.hideBalance ? 1.63 : 1.15,
                                fontWeight: FontWeight.w800,
                                letterSpacing: vm.hideBalance ? 3 : -0.8,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      Container(
                        height: 1,
                        margin: const EdgeInsets.only(right: 6),
                        color: _onCard.withValues(alpha: 0.18),
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  "Est. Commission",
                                  style: TextStyle(
                                    color: _onCard.withValues(alpha: 0.82),
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  _commissionText,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: _onCard,
                                    fontSize: 16,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          _CardButton(
                            tooltip: vm.hideCommission
                                ? 'Show commission'
                                : 'Hide commission',
                            icon: vm.hideCommission
                                ? CupertinoIcons.eye
                                : CupertinoIcons.eye_slash,
                            onTap: vm.toggleHideCommission,
                          ),
                          _CardButton(
                            tooltip: 'Refresh',
                            icon: CupertinoIcons.refresh,
                            onTap: () {
                              vm.reload();
                              vm.refreshBalances();
                            },
                          ),
                          _CardButton(
                            tooltip: 'Business insights',
                            icon: CupertinoIcons.chart_bar_alt_fill,
                            onTap: () => Navigator.of(context)
                                .push(appRoute(const StatisticsPage())),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A round translucent button that sits on the balance card.
class _CardButton extends StatelessWidget {
  const _CardButton({
    required this.icon,
    required this.onTap,
    required this.tooltip,
  });

  final IconData icon;
  final VoidCallback onTap;
  final String tooltip;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: IconButton(
        tooltip: tooltip,
        onPressed: onTap,
        style: IconButton.styleFrom(
          backgroundColor: Colors.white.withValues(alpha: 0.16),
          foregroundColor: Colors.white,
          minimumSize: const Size(40, 40),
        ),
        icon: Icon(icon, size: 17),
      ),
    );
  }
}
