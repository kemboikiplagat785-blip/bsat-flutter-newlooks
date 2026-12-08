import 'package:bsat/components/selection_app_bar.dart';
import 'package:bsat/services/rewards_service.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/date_ops.dart';
import 'package:bsat/utils/ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Customer rewards: points for referrals and purchases, and free bundles.
class RewardsPage extends StatefulWidget {
  const RewardsPage({super.key});

  @override
  State<RewardsPage> createState() => _RewardsPageState();
}

class _RewardsPageState extends State<RewardsPage>
    with SingleTickerProviderStateMixin {
  final _service = RewardsService();
  late final TabController _tabs = TabController(length: 4, vsync: this)
    ..addListener(() {
      if (!_tabs.indexIsChanging) setState(_selected.clear);
    });

  RewardsSettings? _settings;
  List<RewardsCustomer> _customers = [];
  List<Map<String, Object?>> _referrals = [];
  List<Map<String, Object?>> _redemptions = [];
  List<Map<String, Object?>> _activity = [];
  ({int outstanding, int bundlesGiven, int referralsCredited})? _summary;
  bool _loading = true;

  /// Selected customers (by number) on the Customers tab, or referrals (by
  /// id) on the Referrals tab.
  final Set<int> _selected = {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  Future<void> _load({bool settle = false}) async {
    final settings = await _service.settings();
    if (settle && settings.enabled) {
      // Pull to refresh credits what is due; free bundles are left to the
      // background service, which dials them.
      await _service.settlePurchases(settings);
      await _service.settleReferrals(settings);
    }
    final customers = await _service.customers();
    final referrals = await _service.referrals();
    final redemptions = await _service.redemptions();
    final activity = await _service.activity();
    final summary = await _service.summary();
    if (!mounted) return;
    setState(() {
      _settings = settings;
      _customers = customers;
      _referrals = referrals;
      _redemptions = redemptions;
      _activity = activity;
      _summary = summary;
      _loading = false;
      _selected.clear();
    });
  }

  bool get _selecting => _selected.isNotEmpty;
  bool get _onCustomers => _tabs.index == 0;

  int get _selectableCount =>
      _onCustomers ? _customers.length : _referrals.length;

  Future<void> _deleteSelected() async {
    final what = _onCustomers ? 'customers' : 'referrals';
    if (!await confirmDeleteSelected(context,
        count: _selected.length, what: what)) {
      return;
    }
    if (_onCustomers) {
      await _service.deleteCustomers(_selected);
    } else {
      await _service.deleteReferrals(_selected);
    }
    await _load();
  }

  void _toggle(int key) => setState(() {
        if (!_selected.remove(key)) _selected.add(key);
      });

  Future<void> _openSettings() async {
    await Navigator.of(context).push(appRoute(const RewardsSettingsPage()));
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final selectable = _tabs.index <= 1;
    return Scaffold(
      appBar: _selecting && selectable
          ? SelectionAppBar(
              selectedCount: _selected.length,
              totalCount: _selectableCount,
              onClose: () => setState(_selected.clear),
              onSelectAll: () => setState(() => _selected.addAll(_onCustomers
                  ? _customers.map((c) => c.number)
                  : _referrals.map((r) => r['id'] as int))),
              onDeselectAll: () => setState(_selected.clear),
              onDelete: _deleteSelected,
            )
          : AppBar(
              title: const Text('Customer rewards'),
              actions: [
                IconButton(
                  tooltip: 'Rewards settings',
                  onPressed: _openSettings,
                  icon: const Icon(Icons.tune_rounded),
                ),
              ],
              bottom: TabBar(
                controller: _tabs,
                isScrollable: true,
                tabs: const [
                  Tab(text: 'Customers'),
                  Tab(text: 'Referrals'),
                  Tab(text: 'Free bundles'),
                  Tab(text: 'Activity'),
                ],
              ),
            ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: [
                if (!(_settings?.enabled ?? false)) _offBanner(),
                if (_settings?.enabled ?? false) _summaryRow(),
                Expanded(
                  child: TabBarView(
                    controller: _tabs,
                    children: [
                      _refreshable(_customersList()),
                      _refreshable(_referralsList()),
                      _refreshable(_redemptionsList()),
                      _refreshable(_activityList()),
                    ],
                  ),
                ),
              ],
            ),
    );
  }

  Widget _refreshable(Widget list) => RefreshIndicator(
        onRefresh: () => _load(settle: true),
        child: list,
      );

  Widget _offBanner() => Card(
        margin: const EdgeInsets.fromLTRB(kPagePadding, 12, kPagePadding, 4),
        child: ListTile(
          leading: const Icon(Icons.card_giftcard_rounded),
          title: const Text('Rewards are off'),
          subtitle: const Text(
              'Turn them on to give customers points for purchases and for '
              'bringing friends.'),
          trailing: FilledButton(
            onPressed: _openSettings,
            child: const Text('Set up'),
          ),
        ),
      );

  Widget _summaryRow() {
    final s = _summary;
    Widget stat(String label, int value) => Expanded(
          child: Column(
            children: [
              Text('$value',
                  style: const TextStyle(
                      fontSize: 18, fontWeight: FontWeight.w800)),
              const SizedBox(height: 2),
              Text(label,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall),
            ],
          ),
        );
    return Padding(
      padding: const EdgeInsets.fromLTRB(kPagePadding, 12, kPagePadding, 4),
      child: Row(
        children: [
          stat('Points held', s?.outstanding ?? 0),
          stat('Free bundles given', s?.bundlesGiven ?? 0),
          stat('Friends brought', s?.referralsCredited ?? 0),
        ],
      ),
    );
  }

  Widget _empty(String text) => ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        children: [
          Padding(
            padding: const EdgeInsets.all(32),
            child: Text(text, textAlign: TextAlign.center),
          ),
        ],
      );

  Widget _customersList() {
    if (_customers.isEmpty) {
      return _empty('No customer has points or a code yet. Codes are made '
          'when a customer buys, or texts POINTS.');
    }
    final threshold = _settings?.redeemThreshold ?? 0;
    return ListView.builder(
      physics: const AlwaysScrollableScrollPhysics(),
      itemCount: _customers.length,
      itemBuilder: (context, i) {
        final c = _customers[i];
        final selected = _selected.contains(c.number);
        return ListTile(
          selected: selected,
          leading: _selecting
              ? Checkbox(value: selected, onChanged: (_) => _toggle(c.number))
              : CircleAvatar(child: Text('${c.points}')),
          title: Text(c.name?.isNotEmpty ?? false ? c.name! : '0${c.number}'),
          subtitle: Text([
            if (c.name?.isNotEmpty ?? false) '0${c.number}',
            if (c.code != null) c.code!,
            if (c.referrals > 0) '${c.referrals} friends',
          ].join(' · ')),
          trailing: threshold > 0 && c.points >= threshold
              ? const Chip(label: Text('Can redeem'))
              : null,
          onLongPress: () => _toggle(c.number),
          onTap: _selecting ? () => _toggle(c.number) : () => _adjust(c),
        );
      },
    );
  }

  Future<void> _adjust(RewardsCustomer customer) async {
    final points = TextEditingController();
    final note = TextEditingController();
    var add = true;
    final result = await showDialog<int>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text('${customer.points} points · 0${customer.number}'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: true, label: Text('Add')),
                  ButtonSegment(value: false, label: Text('Take away')),
                ],
                selected: {add},
                onSelectionChanged: (v) => setDialogState(() => add = v.first),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: points,
                autofocus: true,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: const InputDecoration(labelText: 'Points'),
              ),
              TextField(
                controller: note,
                decoration:
                    const InputDecoration(labelText: 'Reason (optional)'),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () {
                final value = int.tryParse(points.text) ?? 0;
                Navigator.pop(context, add ? value : -value);
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    if (result == null || result == 0) return;
    await _service.adjust(customer.number, result, note: note.text);
    await _load();
  }

  static const _statusLabels = {
    RewardsService.pending: 'Waiting for first purchase',
    RewardsService.credited: 'Points given',
    RewardsService.rejected: 'Not counted',
    RewardsService.expired: 'Expired',
    RewardsService.waiting: 'Waiting',
    RewardsService.dialing: 'Dialing',
    RewardsService.given: 'Sent',
    RewardsService.failed: 'Not sent, points returned',
    RewardsService.cancelled: 'Cancelled, points returned',
  };

  static String _when(Object? ms) {
    final value = int.tryParse(ms?.toString() ?? '');
    if (value == null) return '';
    final time = DateTime.fromMillisecondsSinceEpoch(value);
    return '${getNormalDate(time)} ${getNormalTime(time)}';
  }

  Widget _referralsList() {
    if (_referrals.isEmpty) {
      return _empty('No referrals yet. A new customer texts a friend\'s '
          'code (like BS4821) to this phone.');
    }
    return ListView.builder(
      physics: const AlwaysScrollableScrollPhysics(),
      itemCount: _referrals.length,
      itemBuilder: (context, i) {
        final r = _referrals[i];
        final id = r['id'] as int;
        final selected = _selected.contains(id);
        final note = r['note']?.toString();
        return ListTile(
          selected: selected,
          leading: _selecting
              ? Checkbox(value: selected, onChanged: (_) => _toggle(id))
              : const Icon(Icons.group_add_rounded),
          title: Text('0${r['referrer']} brought 0${r['referee']}'),
          subtitle: Text([
            _statusLabels[r['status']] ?? '${r['status']}',
            if (note != null && note.isNotEmpty) note,
            _when(r['createdAt']),
          ].join(' · ')),
          onLongPress: () => _toggle(id),
          onTap: _selecting ? () => _toggle(id) : null,
        );
      },
    );
  }

  Widget _redemptionsList() {
    if (_redemptions.isEmpty) {
      return _empty('No free bundles yet. A customer with enough points '
          'texts REDEEM to this phone.');
    }
    return ListView.builder(
      physics: const AlwaysScrollableScrollPhysics(),
      itemCount: _redemptions.length,
      itemBuilder: (context, i) {
        final r = _redemptions[i];
        final status = r['status']?.toString();
        final open = status == RewardsService.waiting ||
            status == RewardsService.dialing;
        final due = int.tryParse(r['dueAt']?.toString() ?? '');
        final note = r['note']?.toString();
        return ListTile(
          leading: Icon(
            status == RewardsService.given
                ? Icons.check_circle_rounded
                : open
                    ? Icons.schedule_rounded
                    : Icons.undo_rounded,
            color: status == RewardsService.given
                ? kPrimaryColor
                : open
                    ? kWarningColor
                    : kErrorColor,
          ),
          title: Text('0${r['number']} · ${r['points']} points'),
          subtitle: Text([
            _statusLabels[status] ?? '$status',
            if (status == RewardsService.waiting &&
                due != null &&
                due > DateTime.now().millisecondsSinceEpoch)
              'next try ${_when(due)}',
            if (note != null && note.isNotEmpty) note,
            _when(r['createdAt']),
          ].join(' · ')),
          trailing: open
              ? PopupMenuButton<bool>(
                  tooltip: 'Settle by hand',
                  onSelected: (sent) async {
                    await _service.settleRedemptionByHand(r['id'] as int,
                        sent: sent);
                    await _load();
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: true, child: Text('Mark as sent')),
                    PopupMenuItem(
                        value: false, child: Text('Cancel and return points')),
                  ],
                )
              : null,
        );
      },
    );
  }

  static const _kindLabels = {
    'purchase': 'Purchase',
    'referral': 'Friend brought',
    'redeem': 'Free bundle',
    'refund': 'Points returned',
    'expire': 'Expired',
    'adjust': 'Changed by hand',
  };

  Widget _activityList() {
    if (_activity.isEmpty) return _empty('No points given or used yet.');
    return ListView.builder(
      physics: const AlwaysScrollableScrollPhysics(),
      itemCount: _activity.length,
      itemBuilder: (context, i) {
        final a = _activity[i];
        final points = a['points'] as int;
        final note = a['note']?.toString();
        return ListTile(
          dense: true,
          title: Text('0${a['number']} · '
              '${_kindLabels[a['kind']] ?? a['kind']}'),
          subtitle: Text([
            if (note != null && note.isNotEmpty) note,
            _when(a['createdAt']),
          ].join(' · ')),
          trailing: Text(
            points > 0 ? '+$points' : '$points',
            style: TextStyle(
              fontWeight: FontWeight.w800,
              color: points > 0 ? kPrimaryColor : kErrorColor,
            ),
          ),
        );
      },
    );
  }
}

/// Rewards settings: on/off, points, the free bundle and the rules.
class RewardsSettingsPage extends StatefulWidget {
  const RewardsSettingsPage({super.key});

  @override
  State<RewardsSettingsPage> createState() => _RewardsSettingsPageState();
}

class _RewardsSettingsPageState extends State<RewardsSettingsPage> {
  final _service = RewardsService();
  RewardsSettings? _settings;
  List<Map<String, dynamic>> _offers = [];

  final _perReferral = TextEditingController();
  final _perPurchase = TextEditingController();
  final _threshold = TextEditingController();
  final _expiry = TextEditingController();
  final _cap = TextEditingController();
  final _minAmount = TextEditingController();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final c in [
      _perReferral,
      _perPurchase,
      _threshold,
      _expiry,
      _cap,
      _minAmount,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    final settings = await _service.settings();
    // The offers this phone has, each with its USSD code, as on the Offers
    // page. Turned-off offers are left out.
    final offers = await SQLiteService().rawQueryInput(
      '''
      SELECT u.id AS id, u.amount AS amount, u.offerName AS offerName,
             MIN(v.code) AS code
      FROM ussdCodes u
      LEFT JOIN ussdCodeVariants v ON v.ussdCodeId = u.id
      WHERE COALESCE(u.enabled, 1) != 0
      GROUP BY u.id
      ORDER BY u.amount ASC, u.id ASC
      ''',
      [],
    );
    if (!mounted) return;
    setState(() {
      _settings = settings;
      _offers = offers;
      _perReferral.text = '${settings.pointsPerReferral}';
      _perPurchase.text = '${settings.pointsPerPurchase}';
      _threshold.text = '${settings.redeemThreshold}';
      _expiry.text = '${settings.expiryDays}';
      _cap.text = '${settings.dailyReferralCap}';
      _minAmount.text = '${settings.minReferralAmount}';
    });
  }

  int _read(TextEditingController c, int fallback) =>
      int.tryParse(c.text.trim()) ?? fallback;

  Future<void> _save() async {
    final s = _settings!;
    final updated = s.copyWith(
      pointsPerReferral: _read(_perReferral, s.pointsPerReferral),
      pointsPerPurchase: _read(_perPurchase, s.pointsPerPurchase),
      redeemThreshold: _read(_threshold, s.redeemThreshold),
      expiryDays: _read(_expiry, s.expiryDays),
      dailyReferralCap: _read(_cap, s.dailyReferralCap),
      minReferralAmount: _read(_minAmount, s.minReferralAmount),
    );
    if (updated.enabled && _offerById(updated.rewardOfferId) == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Choose the free bundle before turning rewards on.')));
      return;
    }
    await _service.saveSettings(updated);
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('Rewards settings saved')));
    Navigator.pop(context);
  }

  String _offerLabel(Map<String, dynamic> offer) {
    final name = offer['offerName']?.toString().trim() ?? '';
    return 'KSh ${offer['amount']}${name.isEmpty ? '' : ' · $name'}';
  }

  Map<String, dynamic>? _offerById(int? id) {
    for (final offer in _offers) {
      if (offer['id'] == id) return offer;
    }
    return null;
  }

  /// The chosen free bundle; tap to pick it from the offers this phone has.
  Widget _freeBundleTile(RewardsSettings s) {
    final chosen = _offerById(s.rewardOfferId);
    final code = chosen?['code']?.toString() ?? '';
    return InkWell(
      borderRadius: BorderRadius.circular(kBorderRadius),
      onTap: _pickFreeBundle,
      child: InputDecorator(
        decoration: InputDecoration(
          labelText: 'Free bundle',
          helperText: 'Dialed on this phone when a customer texts REDEEM.',
          helperMaxLines: 2,
          border: const OutlineInputBorder(),
          suffixIcon: const Icon(Icons.arrow_drop_down_rounded),
          errorText:
              s.enabled && chosen == null ? 'Choose one of your offers' : null,
        ),
        child: chosen == null
            ? Text('Tap to choose from your offers',
                style: TextStyle(color: Theme.of(context).hintColor))
            : Text(
                code.isEmpty
                    ? _offerLabel(chosen)
                    : '${_offerLabel(chosen)}  ($code)',
                overflow: TextOverflow.ellipsis),
      ),
    );
  }

  Future<void> _pickFreeBundle() async {
    final current = _settings?.rewardOfferId;
    final picked = await showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
              maxHeight: MediaQuery.of(context).size.height * 0.7),
          child: _offers.isEmpty
              ? const Padding(
                  padding: EdgeInsets.all(kPagePadding),
                  child: Text(
                    'You have no offers yet. Add offers on the Offers page, '
                    'then come back to choose the free bundle.',
                    textAlign: TextAlign.center,
                  ),
                )
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Padding(
                      padding:
                          EdgeInsets.fromLTRB(kPagePadding, 0, kPagePadding, 8),
                      child: Text('Choose the free bundle',
                          style: TextStyle(
                              fontSize: 16, fontWeight: FontWeight.w600)),
                    ),
                    Flexible(
                      child: ListView(
                        shrinkWrap: true,
                        children: [
                          for (final offer in _offers)
                            ListTile(
                              leading: Icon(
                                offer['id'] == current
                                    ? Icons.radio_button_checked
                                    : Icons.radio_button_unchecked,
                                color: offer['id'] == current
                                    ? kPrimaryColor
                                    : null,
                              ),
                              title: Text(_offerLabel(offer)),
                              subtitle:
                                  (offer['code']?.toString() ?? '').isEmpty
                                      ? null
                                      : Text(offer['code'].toString()),
                              onTap: () =>
                                  Navigator.of(context).pop(offer['id'] as int),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );
    if (picked == null || !mounted) return;
    setState(() => _settings = _settings!.copyWith(rewardOfferId: picked));
  }

  Widget _number(TextEditingController c, String label, String help) => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: TextField(
          controller: c,
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          decoration: InputDecoration(
            labelText: label,
            helperText: help,
            helperMaxLines: 3,
            border: const OutlineInputBorder(),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final s = _settings;
    return Scaffold(
      appBar: AppBar(title: const Text('Rewards settings')),
      body: s == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(kPagePadding),
              children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Customer rewards'),
                  subtitle: const Text(
                      'Points for purchases and for bringing new customers. '
                      'Turn on only on the phone that receives the payments.'),
                  value: s.enabled,
                  onChanged: (v) =>
                      setState(() => _settings = s.copyWith(enabled: v)),
                ),
                const SizedBox(height: 8),
                _freeBundleTile(s),
                const SizedBox(height: 16),
                _number(_threshold, 'Points for a free bundle',
                    'The customer texts REDEEM once they have this many.'),
                _number(
                    _perPurchase,
                    'Points per purchase',
                    'For each purchase Safaricom pays commission on (not Pata '
                        'Twice).'),
                _number(_perReferral, 'Points per new friend',
                    'Given when the friend\'s first purchase goes through.'),
                _number(_minAmount, 'Smallest first purchase (KSh)',
                    'The friend\'s first purchase must be at least this.'),
                _number(_cap, 'Friends per customer per day',
                    'Stops one person using many SIM cards.'),
                _number(_expiry, 'Points expire after (days)',
                    'Days without earning any points. 0: never.'),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Share the code in replies'),
                  subtitle: const Text(
                      'Adds the customer\'s code to their Successful reply, at '
                      'most once a week.'),
                  value: s.shareInReplies,
                  onChanged: (v) =>
                      setState(() => _settings = s.copyWith(shareInReplies: v)),
                ),
                const SizedBox(height: 8),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(
                      'Customers text this phone:\n'
                      '•  a friend\'s code (like BS4821), when new\n'
                      '•  POINTS, for their balance and code\n'
                      '•  REDEEM, for the free bundle\n\n'
                      'In Replies, refc? is the customer\'s code and pnts? '
                      'their points.\n\n'
                      'A free bundle for a customer who already bought that '
                      'bundle today is sent after midnight, so it earns '
                      'commission. Free bundles show in Business Insights as '
                      'a cost.',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                FilledButton(onPressed: _save, child: const Text('Save')),
              ],
            ),
    );
  }
}
