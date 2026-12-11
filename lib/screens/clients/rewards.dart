import 'package:bsat/components/selection_app_bar.dart';
import 'package:bsat/screens/online_management/lan/lan_management.dart';
import 'package:bsat/services/lan/lan_peer_store.dart';
import 'package:bsat/services/rewards_service.dart';
import 'package:bsat/services/rewards_sync.dart';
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
  final _search = TextEditingController();

  RewardsSettings? _settings;
  List<RewardsCustomer> _customers = [];
  List<Map<String, Object?>> _referrals = [];
  List<Map<String, Object?>> _redemptions = [];
  List<Map<String, Object?>> _activity = [];
  ({int outstanding, int bundlesGiven, int referralsCredited})? _summary;
  List<String> _pairedPhones = [];
  DateTime? _lastSync;
  bool _syncing = false;
  bool _loading = true;
  String _query = '';

  /// Selected customers (by number) on the Customers tab, or referrals (by
  /// id) on the Referrals tab.
  final Set<int> _selected = {};

  @override
  void initState() {
    super.initState();
    _load().then((_) => _sync(quiet: true));
  }

  @override
  void dispose() {
    _tabs.dispose();
    _search.dispose();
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
    List<String> paired = [];
    try {
      paired = [
        for (final p in await LanPeerStore().all())
          if (p.isTrusted) p.deviceName,
      ];
    } catch (_) {}
    final lastSync = await RewardsSync.lastSyncAt();
    if (!mounted) return;
    setState(() {
      _settings = settings;
      _customers = customers;
      _referrals = referrals;
      _redemptions = redemptions;
      _activity = activity;
      _summary = summary;
      _pairedPhones = paired;
      _lastSync = lastSync;
      _loading = false;
      _selected.clear();
    });
  }

  /// Brings in points and codes from the phones paired over LAN.
  Future<void> _sync({bool quiet = false}) async {
    if (_syncing || !(_settings?.enabled ?? false) || _pairedPhones.isEmpty) {
      return;
    }
    setState(() => _syncing = true);
    final results = await RewardsSync.syncAll();
    if (!mounted) return;
    setState(() => _syncing = false);
    await _load();
    if (quiet || !mounted) return;
    final failed = results.where((r) => !r.ok).toList();
    final added = results.fold<int>(0, (sum, r) => sum + r.added);
    final text = results.isEmpty
        ? 'Nothing to sync.'
        : failed.isEmpty
            ? added == 0
                ? 'Up to date with ${_phones(results.length)}.'
                : 'Synced: $added new from ${_phones(results.length)}.'
            : failed.map((r) => r.error).join('\n');
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  static String _phones(int n) => n == 1 ? '1 phone' : '$n phones';

  bool get _selecting => _selected.isNotEmpty;
  bool get _onCustomers => _tabs.index == 0;

  List<RewardsCustomer> get _shownCustomers {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return _customers;
    final digits = q.replaceAll(RegExp(r'\D'), '');
    return _customers.where((c) {
      if ((c.name ?? '').toLowerCase().contains(q)) return true;
      if ((c.code ?? '').toLowerCase().contains(q)) return true;
      return digits.isNotEmpty &&
          '0${c.number}'.contains(digits.replaceFirst(RegExp(r'^254'), '0'));
    }).toList();
  }

  int get _selectableCount =>
      _onCustomers ? _shownCustomers.length : _referrals.length;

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

  Future<void> _openPairing() async {
    await Navigator.of(context).push(appRoute(const LanManagementScreen()));
    await _load();
  }

  // ------------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    final selectable = _tabs.index <= 1;
    final enabled = _settings?.enabled ?? false;
    return Scaffold(
      appBar: _selecting && selectable
          ? SelectionAppBar(
              selectedCount: _selected.length,
              totalCount: _selectableCount,
              onClose: () => setState(_selected.clear),
              onSelectAll: () => setState(() => _selected.addAll(_onCustomers
                  ? _shownCustomers.map((c) => c.number)
                  : _referrals.map((r) => r['id'] as int))),
              onDeselectAll: () => setState(_selected.clear),
              onDelete: _deleteSelected,
            )
          : AppBar(
              title: const Text('Customer rewards'),
              actions: [
                if (enabled && _pairedPhones.isNotEmpty)
                  IconButton(
                    tooltip: 'Sync with paired phones',
                    onPressed: _syncing ? null : _sync,
                    icon: _syncing
                        ? const SizedBox.square(
                            dimension: 20,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.sync_rounded),
                  ),
                IconButton(
                  tooltip: 'Rewards settings',
                  onPressed: _openSettings,
                  icon: const Icon(Icons.tune_rounded),
                ),
              ],
            ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : !enabled
              ? _offView()
              : NestedScrollView(
                  headerSliverBuilder: (context, _) => [
                    SliverToBoxAdapter(child: _hero()),
                    SliverToBoxAdapter(child: _syncStrip()),
                    SliverPersistentHeader(
                      pinned: true,
                      delegate: _TabsHeader(
                          _tabBar(), Theme.of(context).scaffoldBackgroundColor),
                    ),
                  ],
                  body: TabBarView(
                    controller: _tabs,
                    children: [
                      _refreshable(_customersList()),
                      _refreshable(_referralsList()),
                      _refreshable(_redemptionsList()),
                      _refreshable(_activityList()),
                    ],
                  ),
                ),
    );
  }

  Widget _refreshable(Widget list) => RefreshIndicator(
        onRefresh: () async {
          await _load(settle: true);
          await _sync(quiet: true);
        },
        child: list,
      );

  TabBar _tabBar() {
    final scheme = Theme.of(context).colorScheme;
    return TabBar(
      controller: _tabs,
      isScrollable: true,
      tabAlignment: TabAlignment.start,
      dividerColor: Colors.transparent,
      indicatorSize: TabBarIndicatorSize.tab,
      indicator: BoxDecoration(
        color: kPrimaryColor,
        borderRadius: BorderRadius.circular(30),
      ),
      labelColor: Colors.white,
      unselectedLabelColor: scheme.onSurfaceVariant,
      labelStyle: const TextStyle(fontWeight: FontWeight.w700),
      padding: const EdgeInsets.symmetric(horizontal: kPagePadding - 4),
      labelPadding: const EdgeInsets.symmetric(horizontal: 16),
      splashBorderRadius: BorderRadius.circular(30),
      tabs: [
        Tab(height: 38, text: 'Customers · ${_customers.length}'),
        const Tab(height: 38, text: 'Referrals'),
        const Tab(height: 38, text: 'Free bundles'),
        const Tab(height: 38, text: 'Activity'),
      ],
    );
  }

  /// The big card: points held, and what the programme has given.
  Widget _hero() {
    final s = _summary;
    final threshold = _settings?.redeemThreshold ?? 0;
    final ready = threshold <= 0
        ? 0
        : _customers.where((c) => c.points >= threshold).length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(kPagePadding, 12, kPagePadding, 0),
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(kBorderRadius + 4),
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFF0F7A37), kPrimaryColor, Color(0xFF22C55E)],
          ),
          boxShadow: [
            BoxShadow(
              color: kPrimaryColor.withValues(alpha: 0.28),
              blurRadius: 24,
              offset: const Offset(0, 10),
            ),
          ],
        ),
        child: Stack(
          children: [
            Positioned(
              right: -18,
              top: -18,
              child: Icon(Icons.card_giftcard_rounded,
                  size: 130, color: Colors.white.withValues(alpha: 0.10)),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Points held by customers',
                      style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.85),
                          fontWeight: FontWeight.w600)),
                  const SizedBox(height: 4),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(_formatInt(s?.outstanding ?? 0),
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 36,
                              height: 1.1,
                              fontWeight: FontWeight.w800)),
                      const SizedBox(width: 6),
                      Padding(
                        padding: const EdgeInsets.only(bottom: 5),
                        child: Text('pts',
                            style: TextStyle(
                                color: Colors.white.withValues(alpha: 0.85),
                                fontWeight: FontWeight.w700)),
                      ),
                      const Spacer(),
                      if (ready > 0)
                        _pill(
                          '$ready ready to redeem',
                          Colors.white,
                          background: Colors.white.withValues(alpha: 0.18),
                          icon: Icons.redeem_rounded,
                        ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Container(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Row(
                      children: [
                        _heroStat(Icons.people_alt_rounded, _customers.length,
                            'Customers'),
                        _heroDivider(),
                        _heroStat(Icons.group_add_rounded,
                            s?.referralsCredited ?? 0, 'Friends brought'),
                        _heroDivider(),
                        _heroStat(Icons.redeem_rounded, s?.bundlesGiven ?? 0,
                            'Bundles given'),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _heroDivider() => Container(
      width: 1, height: 30, color: Colors.white.withValues(alpha: 0.2));

  Widget _heroStat(IconData icon, int value, String label) => Expanded(
        child: Column(
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 15, color: Colors.white70),
                const SizedBox(width: 4),
                Text(_formatInt(value),
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w800)),
              ],
            ),
            const SizedBox(height: 2),
            Text(label,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70, fontSize: 11.5)),
          ],
        ),
      );

  /// Whether points are shared with paired phones, and when they last were.
  Widget _syncStrip() {
    final scheme = Theme.of(context).colorScheme;
    final shared = _pairedPhones.isNotEmpty;
    final last = _lastSync;
    final subtitle = !shared
        ? 'Pair a phone over LAN to share points and codes with it.'
        : _syncing
            ? 'Syncing…'
            : last == null
                ? 'Not synced yet'
                : 'Synced ${_ago(last)}';
    return Padding(
      padding: const EdgeInsets.fromLTRB(kPagePadding, 12, kPagePadding, 8),
      child: Material(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: shared ? (_syncing ? null : _sync) : _openPairing,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: Row(
              children: [
                Icon(
                  shared ? Icons.devices_rounded : Icons.phone_android_rounded,
                  color: shared ? kPrimaryColor : scheme.onSurfaceVariant,
                  size: 22,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        shared
                            ? 'Shared with ${_pairedPhones.join(', ')}'
                            : 'Points are on this phone only',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                      Text(subtitle,
                          style: TextStyle(
                              fontSize: 12, color: scheme.onSurfaceVariant)),
                    ],
                  ),
                ),
                if (shared)
                  _syncing
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : Text('Sync',
                          style: TextStyle(
                              color: kPrimaryColor,
                              fontWeight: FontWeight.w700))
                else
                  Icon(Icons.chevron_right_rounded,
                      color: scheme.onSurfaceVariant),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Rewards are off: what they do, and the way to turn them on.
  Widget _offView() {
    final scheme = Theme.of(context).colorScheme;
    Widget step(IconData icon, String title, String text) => Padding(
          padding: const EdgeInsets.only(bottom: 14),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _iconBubble(icon, kPrimaryColor),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title,
                        style: const TextStyle(fontWeight: FontWeight.w700)),
                    const SizedBox(height: 2),
                    Text(text,
                        style: TextStyle(
                            color: scheme.onSurfaceVariant, fontSize: 13)),
                  ],
                ),
              ),
            ],
          ),
        );
    return ListView(
      padding: const EdgeInsets.all(kPagePadding),
      children: [
        const SizedBox(height: 12),
        Center(
          child: Container(
            width: 96,
            height: 96,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: const LinearGradient(
                colors: [Color(0xFF0F7A37), Color(0xFF22C55E)],
              ),
              boxShadow: [
                BoxShadow(
                    color: kPrimaryColor.withValues(alpha: 0.3),
                    blurRadius: 24,
                    offset: const Offset(0, 8)),
              ],
            ),
            child: const Icon(Icons.card_giftcard_rounded,
                color: Colors.white, size: 46),
          ),
        ),
        const SizedBox(height: 20),
        const Text('Reward your loyal customers',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800)),
        const SizedBox(height: 6),
        Text(
          'Customers earn points when they buy and when they bring friends, '
          'then get a free bundle.',
          textAlign: TextAlign.center,
          style: TextStyle(color: scheme.onSurfaceVariant),
        ),
        const SizedBox(height: 28),
        step(Icons.shopping_bag_rounded, 'Points for every purchase',
            'Each purchase Safaricom pays commission on earns points.'),
        step(Icons.group_add_rounded, 'Points for bringing friends',
            'A new customer texts a friend\'s code (like BS4821).'),
        step(Icons.redeem_rounded, 'A free bundle',
            'With enough points the customer texts REDEEM.'),
        step(Icons.devices_rounded, 'One balance on all your phones',
            'Phones paired over LAN share points and codes.'),
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: _openSettings,
          icon: const Icon(Icons.auto_awesome_rounded),
          label: const Text('Set up rewards'),
          style: FilledButton.styleFrom(
            backgroundColor: kPrimaryColor,
            padding: const EdgeInsets.symmetric(vertical: 16),
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(kBorderRadius)),
          ),
        ),
      ],
    );
  }

  // ------------------------------------------------------------- customers

  Widget _empty(IconData icon, String title, String text) => ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(40),
        children: [
          Icon(icon,
              size: 56,
              color: Theme.of(context)
                  .colorScheme
                  .onSurfaceVariant
                  .withValues(alpha: 0.5)),
          const SizedBox(height: 12),
          Text(title,
              textAlign: TextAlign.center,
              style:
                  const TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
          const SizedBox(height: 6),
          Text(text,
              textAlign: TextAlign.center,
              style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant)),
        ],
      );

  Widget _customersList() {
    if (_customers.isEmpty) {
      return _empty(
          Icons.people_outline_rounded,
          'No customers yet',
          'Codes are made when a customer buys, or texts POINTS. Points '
              'follow their purchases.');
    }
    final shown = _shownCustomers;
    final threshold = _settings?.redeemThreshold ?? 0;
    return ListView.builder(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(kPagePadding, 4, kPagePadding, 24),
      itemCount: shown.length + 1,
      itemBuilder: (context, i) {
        if (i == 0) return _searchField();
        final c = shown[i - 1];
        // The list is sorted by points: medals for the top three overall.
        final rank = _query.trim().isEmpty ? i - 1 : _customers.indexOf(c);
        return _customerCard(c, threshold, rank: rank);
      },
    );
  }

  Widget _searchField() => Padding(
        padding: const EdgeInsets.only(bottom: 10, top: 4),
        child: TextField(
          controller: _search,
          onChanged: (v) => setState(() => _query = v),
          decoration: InputDecoration(
            hintText: 'Search name, number or code',
            prefixIcon: const Icon(Icons.search_rounded),
            suffixIcon: _query.isEmpty
                ? null
                : IconButton(
                    onPressed: () => setState(() {
                      _search.clear();
                      _query = '';
                    }),
                    icon: const Icon(Icons.close_rounded),
                  ),
            isDense: true,
            filled: true,
            fillColor: Theme.of(context)
                .colorScheme
                .surfaceContainerHighest
                .withValues(alpha: 0.6),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(30),
              borderSide: BorderSide.none,
            ),
          ),
        ),
      );

  Widget _customerCard(RewardsCustomer c, int threshold, {required int rank}) {
    final scheme = Theme.of(context).colorScheme;
    final selected = _selected.contains(c.number);
    final hasName = _hasName(c);
    final canRedeem = threshold > 0 && c.points >= threshold;
    final progress =
        threshold <= 0 ? 0.0 : (c.points / threshold).clamp(0.0, 1.0);
    final medal = rank < 3 && c.points > 0
        ? const [Color(0xFFF5B301), Color(0xFF9CA3AF), Color(0xFFCD7F32)][rank]
        : null;

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: selected
            ? kPrimaryColor.withValues(alpha: 0.12)
            : Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(18),
        child: InkWell(
          borderRadius: BorderRadius.circular(18),
          onLongPress: () => _toggle(c.number),
          onTap: _selecting ? () => _toggle(c.number) : () => _showCustomer(c),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 14, 12),
            child: Row(
              children: [
                _selecting
                    ? SizedBox(
                        width: 46,
                        child: Checkbox(
                            value: selected,
                            onChanged: (_) => _toggle(c.number)),
                      )
                    : _avatar(c, medal),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(hasName ? c.name! : '0${c.number}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontWeight: FontWeight.w700, fontSize: 15)),
                      const SizedBox(height: 3),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (hasName)
                            Text('0${c.number}',
                                style: TextStyle(
                                    fontSize: 12,
                                    color: scheme.onSurfaceVariant)),
                          if (c.code != null)
                            _pill(c.code!, kIndigoColor,
                                icon: Icons.confirmation_number_outlined),
                          if (c.referrals > 0)
                            _pill(
                                '${c.referrals} friend${c.referrals == 1 ? '' : 's'}',
                                kWarningColor,
                                icon: Icons.group_add_rounded),
                        ],
                      ),
                      if (threshold > 0) ...[
                        const SizedBox(height: 8),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: LinearProgressIndicator(
                            value: progress,
                            minHeight: 6,
                            color: canRedeem ? kWarningColor : kPrimaryColor,
                            backgroundColor:
                                scheme.onSurface.withValues(alpha: 0.08),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(_formatInt(c.points),
                        style: TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w800,
                            color: c.points > 0
                                ? kPrimaryColor
                                : scheme.onSurfaceVariant)),
                    Text(
                      canRedeem
                          ? 'Can redeem'
                          : threshold > 0
                              ? '${threshold - c.points} to go'
                              : 'points',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight:
                            canRedeem ? FontWeight.w700 : FontWeight.w500,
                        color:
                            canRedeem ? kWarningColor : scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                if (!_selecting)
                  IconButton(
                    tooltip: 'Copy number',
                    visualDensity: VisualDensity.compact,
                    icon: Icon(Icons.copy_rounded,
                        size: 18, color: scheme.onSurfaceVariant),
                    onPressed: () => _copyNumber(c),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _copyNumber(RewardsCustomer c) {
    Clipboard.setData(ClipboardData(text: '0${c.number}'));
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('0${c.number} copied')));
  }

  /// Whether [c] has a real name: a contact saved as a phone number has none.
  static bool _hasName(RewardsCustomer c) =>
      RegExp(r'\p{L}', unicode: true).hasMatch(c.name ?? '');

  Widget _avatar(RewardsCustomer c, Color? medal) {
    final name = c.name?.trim() ?? '';
    // Initials of words that start with a letter; a "name" that is a phone
    // number gives none.
    final words = name.split(RegExp(r'\s+')).where(
        (w) => w.isNotEmpty && RegExp(r'^\p{L}', unicode: true).hasMatch(w));
    final initials = words.isEmpty
        ? '${c.number % 100}'.padLeft(2, '0')
        : words.take(2).map((w) => w[0].toUpperCase()).join();
    final hue = (c.number % 360).toDouble();
    final color = HSLColor.fromAHSL(1, hue, 0.55, 0.45).toColor();
    return Stack(
      clipBehavior: Clip.none,
      children: [
        CircleAvatar(
          radius: 23,
          backgroundColor: color.withValues(alpha: 0.15),
          child: Text(initials,
              style: TextStyle(color: color, fontWeight: FontWeight.w800)),
        ),
        if (medal != null)
          Positioned(
            right: -3,
            bottom: -3,
            child: Container(
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(
                color: medal,
                shape: BoxShape.circle,
                border:
                    Border.all(color: Theme.of(context).cardColor, width: 2),
              ),
              child: const Icon(Icons.emoji_events_rounded,
                  size: 11, color: Colors.white),
            ),
          ),
      ],
    );
  }

  /// A customer's balance, code and history, with a way to change points.
  Future<void> _showCustomer(RewardsCustomer c) async {
    final history = await _service.activity(number: c.number);
    if (!mounted) return;
    final threshold = _settings?.redeemThreshold ?? 0;
    final hasName = _hasName(c);
    final changed = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) {
        final scheme = Theme.of(context).colorScheme;
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.6,
          maxChildSize: 0.92,
          builder: (context, controller) => ListView(
            controller: controller,
            padding:
                const EdgeInsets.fromLTRB(kPagePadding, 0, kPagePadding, 24),
            children: [
              Row(
                children: [
                  _avatar(c, null),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(hasName ? c.name! : '0${c.number}',
                            style: const TextStyle(
                                fontSize: 18, fontWeight: FontWeight.w800)),
                        if (hasName)
                          Text('0${c.number}',
                              style: TextStyle(color: scheme.onSurfaceVariant)),
                      ],
                    ),
                  ),
                  IconButton.filledTonal(
                    tooltip: 'Copy number',
                    icon: const Icon(Icons.copy_rounded),
                    onPressed: () => _copyNumber(c),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  _sheetStat('${c.points}', 'Points', kPrimaryColor),
                  const SizedBox(width: 10),
                  _sheetStat('${c.referrals}', 'Friends', kWarningColor),
                  const SizedBox(width: 10),
                  _sheetStat(
                      threshold <= 0
                          ? '–'
                          : c.points >= threshold
                              ? 'Ready'
                              : '${threshold - c.points}',
                      threshold > 0 && c.points >= threshold
                          ? 'Can redeem'
                          : 'To free bundle',
                      kIndigoColor),
                ],
              ),
              if (c.code != null) ...[
                const SizedBox(height: 12),
                Material(
                  color: kIndigoColor.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(14),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(14),
                    onTap: () {
                      Clipboard.setData(ClipboardData(text: c.code!));
                      ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text('${c.code} copied')));
                    },
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Row(
                        children: [
                          const Icon(Icons.confirmation_number_outlined,
                              color: kIndigoColor),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text('Referral code  ${c.code}',
                                style: const TextStyle(
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 0.5)),
                          ),
                          const Icon(Icons.copy_rounded,
                              size: 18, color: kIndigoColor),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () async {
                        if (await _adjust(c, add: false) && context.mounted) {
                          Navigator.pop(context, true);
                        }
                      },
                      icon: const Icon(Icons.remove_rounded),
                      label: const Text('Take away'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(
                          backgroundColor: kPrimaryColor),
                      onPressed: () async {
                        if (await _adjust(c, add: true) && context.mounted) {
                          Navigator.pop(context, true);
                        }
                      },
                      icon: const Icon(Icons.add_rounded),
                      label: const Text('Add points'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 20),
              const Text('History',
                  style: TextStyle(fontWeight: FontWeight.w800, fontSize: 15)),
              const SizedBox(height: 6),
              if (history.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  child: Text('No points yet.',
                      style: TextStyle(color: scheme.onSurfaceVariant)),
                ),
              for (final a in history) _activityTile(a, showNumber: false),
            ],
          ),
        );
      },
    );
    if (changed == true) await _load();
  }

  Widget _sheetStat(String value, String label, Color color) => Expanded(
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 12),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.10),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            children: [
              Text(value,
                  style: TextStyle(
                      color: color, fontSize: 20, fontWeight: FontWeight.w800)),
              const SizedBox(height: 2),
              Text(label,
                  style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.onSurfaceVariant)),
            ],
          ),
        ),
      );

  /// Returns whether points were changed.
  Future<bool> _adjust(RewardsCustomer customer, {required bool add}) async {
    final points = TextEditingController();
    final note = TextEditingController();
    var adding = add;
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
                selected: {adding},
                onSelectionChanged: (v) =>
                    setDialogState(() => adding = v.first),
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
                Navigator.pop(context, adding ? value : -value);
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    if (result == null || result == 0) return false;
    await _service.adjust(customer.number, result, note: note.text);
    return true;
  }

  // -------------------------------------------------------------- referrals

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

  static Color _statusColor(String? status) => switch (status) {
        RewardsService.credited || RewardsService.given => kPrimaryColor,
        RewardsService.pending ||
        RewardsService.waiting ||
        RewardsService.dialing =>
          kWarningColor,
        RewardsService.cancelled || RewardsService.expired => kGrayColor,
        _ => kErrorColor,
      };

  static String _when(Object? ms) {
    final value = int.tryParse(ms?.toString() ?? '');
    if (value == null) return '';
    final time = DateTime.fromMillisecondsSinceEpoch(value);
    return '${getNormalDate(time)} ${getNormalTime(time)}';
  }

  Widget _listCard({
    required Widget leading,
    required String title,
    required List<Widget> details,
    Widget? trailing,
    bool selected = false,
    VoidCallback? onTap,
    VoidCallback? onLongPress,
  }) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Material(
          color: selected
              ? kPrimaryColor.withValues(alpha: 0.12)
              : Theme.of(context).cardColor,
          borderRadius: BorderRadius.circular(18),
          child: InkWell(
            borderRadius: BorderRadius.circular(18),
            onTap: onTap,
            onLongPress: onLongPress,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 8, 12),
              child: Row(
                children: [
                  leading,
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(title,
                            style: const TextStyle(
                                fontWeight: FontWeight.w700, fontSize: 14.5)),
                        const SizedBox(height: 5),
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: details,
                        ),
                      ],
                    ),
                  ),
                  if (trailing != null) trailing,
                ],
              ),
            ),
          ),
        ),
      );

  Widget _muted(String text) => Text(text,
      style: TextStyle(
          fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant));

  Widget _referralsList() {
    if (_referrals.isEmpty) {
      return _empty(
          Icons.group_add_outlined,
          'No referrals yet',
          'A new customer texts a friend\'s code (like BS4821) to this '
              'phone.');
    }
    return ListView.builder(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(kPagePadding, 8, kPagePadding, 24),
      itemCount: _referrals.length,
      itemBuilder: (context, i) {
        final r = _referrals[i];
        final id = r['id'] as int;
        final selected = _selected.contains(id);
        final note = r['note']?.toString();
        final status = r['status']?.toString();
        return _listCard(
          selected: selected,
          leading: _selecting
              ? Checkbox(value: selected, onChanged: (_) => _toggle(id))
              : _iconBubble(Icons.group_add_rounded, _statusColor(status)),
          title: '0${r['referrer']}  →  0${r['referee']}',
          details: [
            _pill(_statusLabels[status] ?? '$status', _statusColor(status)),
            if (note != null && note.isNotEmpty) _muted(note),
            _muted(_when(r['createdAt'])),
          ],
          onLongPress: () => _toggle(id),
          onTap: _selecting ? () => _toggle(id) : null,
        );
      },
    );
  }

  // ----------------------------------------------------------- free bundles

  Widget _redemptionsList() {
    if (_redemptions.isEmpty) {
      return _empty(Icons.redeem_outlined, 'No free bundles yet',
          'A customer with enough points texts REDEEM to this phone.');
    }
    return ListView.builder(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(kPagePadding, 8, kPagePadding, 24),
      itemCount: _redemptions.length,
      itemBuilder: (context, i) {
        final r = _redemptions[i];
        final status = r['status']?.toString();
        final open = status == RewardsService.waiting ||
            status == RewardsService.dialing;
        final due = int.tryParse(r['dueAt']?.toString() ?? '');
        final note = r['note']?.toString();
        return _listCard(
          leading: _iconBubble(
            status == RewardsService.given
                ? Icons.check_rounded
                : open
                    ? Icons.schedule_rounded
                    : Icons.undo_rounded,
            _statusColor(status),
          ),
          title: '0${r['number']} · ${r['points']} points',
          details: [
            _pill(_statusLabels[status] ?? '$status', _statusColor(status)),
            if (status == RewardsService.waiting &&
                due != null &&
                due > DateTime.now().millisecondsSinceEpoch)
              _muted('next try ${_when(due)}'),
            if (note != null && note.isNotEmpty) _muted(note),
            _muted(_when(r['createdAt'])),
          ],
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

  // --------------------------------------------------------------- activity

  static const _kindLabels = {
    'purchase': 'Purchase',
    'referral': 'Friend brought',
    'redeem': 'Free bundle',
    'refund': 'Points returned',
    'expire': 'Expired',
    'adjust': 'Changed by hand',
  };

  static const _kindIcons = {
    'purchase': Icons.shopping_bag_rounded,
    'referral': Icons.group_add_rounded,
    'redeem': Icons.redeem_rounded,
    'refund': Icons.undo_rounded,
    'expire': Icons.hourglass_bottom_rounded,
    'adjust': Icons.edit_rounded,
  };

  Widget _activityList() {
    if (_activity.isEmpty) {
      return _empty(Icons.receipt_long_outlined, 'No activity yet',
          'Points given and used show here.');
    }
    return ListView.builder(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(kPagePadding, 8, kPagePadding, 24),
      itemCount: _activity.length,
      itemBuilder: (context, i) => _activityTile(_activity[i]),
    );
  }

  Widget _activityTile(Map<String, Object?> a, {bool showNumber = true}) {
    final points = a['points'] as int;
    final note = a['note']?.toString();
    final kind = a['kind']?.toString();
    final from = a['fromDevice']?.toString();
    final color = points > 0 ? kPrimaryColor : kErrorColor;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          _iconBubble(_kindIcons[kind] ?? Icons.star_rounded, color, size: 38),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                    showNumber
                        ? '0${a['number']} · ${_kindLabels[kind] ?? kind}'
                        : _kindLabels[kind] ?? '$kind',
                    style: const TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 2),
                Wrap(
                  spacing: 6,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (from != null && from.isNotEmpty)
                      _pill(from, kLightBlueColor, icon: Icons.devices_rounded),
                    if (note != null && note.isNotEmpty) _muted(note),
                    _muted(_when(a['createdAt'])),
                  ],
                ),
              ],
            ),
          ),
          Text(
            points > 0 ? '+$points' : '$points',
            style: TextStyle(
                fontWeight: FontWeight.w800, fontSize: 16, color: color),
          ),
        ],
      ),
    );
  }

  // ----------------------------------------------------------------- pieces

  Widget _iconBubble(IconData icon, Color color, {double size = 44}) =>
      Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(size * 0.32),
        ),
        child: Icon(icon, color: color, size: size * 0.5),
      );

  Widget _pill(String text, Color color, {Color? background, IconData? icon}) =>
      Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: background ?? color.withValues(alpha: 0.13),
          borderRadius: BorderRadius.circular(30),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 12, color: color),
              const SizedBox(width: 4),
            ],
            Text(text,
                style: TextStyle(
                    color: color, fontSize: 11.5, fontWeight: FontWeight.w700)),
          ],
        ),
      );

  static String _formatInt(int value) {
    final digits = value.abs().toString();
    final out = StringBuffer(value < 0 ? '-' : '');
    for (var i = 0; i < digits.length; i++) {
      if (i > 0 && (digits.length - i) % 3 == 0) out.write(',');
      out.write(digits[i]);
    }
    return out.toString();
  }

  static String _ago(DateTime time) {
    final d = DateTime.now().difference(time);
    if (d.inMinutes < 1) return 'just now';
    if (d.inMinutes < 60) return '${d.inMinutes} min ago';
    if (d.inHours < 24) return '${d.inHours} h ago';
    return 'on ${getNormalDate(time)}';
  }
}

/// The pinned tabs under the header.
class _TabsHeader extends SliverPersistentHeaderDelegate {
  _TabsHeader(this.tabs, this.background);

  final TabBar tabs;
  final Color background;

  static const _height = 54.0;

  @override
  double get minExtent => _height;
  @override
  double get maxExtent => _height;

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlaps) =>
      Container(
        color: background,
        alignment: Alignment.center,
        child: tabs,
      );

  @override
  bool shouldRebuild(_TabsHeader old) =>
      old.tabs != tabs || old.background != background;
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
          prefixIcon: const Icon(Icons.redeem_rounded),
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

  Widget _number(
          TextEditingController c, IconData icon, String label, String help) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 14),
        child: TextField(
          controller: c,
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          decoration: InputDecoration(
            labelText: label,
            helperText: help,
            helperMaxLines: 3,
            prefixIcon: Icon(icon),
            border: const OutlineInputBorder(),
          ),
        ),
      );

  Widget _section(String title, IconData icon, List<Widget> children) =>
      Container(
        margin: const EdgeInsets.only(bottom: 14),
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
        decoration: BoxDecoration(
          color: Theme.of(context).cardColor,
          borderRadius: BorderRadius.circular(kBorderRadius),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(icon, size: 18, color: kPrimaryColor),
                const SizedBox(width: 8),
                Text(title,
                    style: const TextStyle(
                        fontWeight: FontWeight.w800, fontSize: 15)),
              ],
            ),
            const SizedBox(height: 14),
            ...children,
          ],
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
                Container(
                  margin: const EdgeInsets.only(bottom: 14),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(kBorderRadius),
                    gradient: s.enabled
                        ? const LinearGradient(colors: [
                            Color(0xFF0F7A37),
                            Color(0xFF22C55E),
                          ])
                        : null,
                    color: s.enabled ? null : Theme.of(context).cardColor,
                  ),
                  child: SwitchListTile(
                    contentPadding:
                        const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                    title: Text('Customer rewards',
                        style: TextStyle(
                            fontWeight: FontWeight.w800,
                            color: s.enabled ? Colors.white : null)),
                    subtitle: Text(
                        'Points for purchases and for bringing new customers. '
                        'Turn on on every phone that receives payments: '
                        'phones paired over LAN share points and codes.',
                        style: TextStyle(
                            color: s.enabled ? Colors.white70 : null)),
                    value: s.enabled,
                    activeThumbColor: Colors.white,
                    activeTrackColor: Colors.white24,
                    onChanged: (v) =>
                        setState(() => _settings = s.copyWith(enabled: v)),
                  ),
                ),
                _section('Free bundle', Icons.redeem_rounded, [
                  _freeBundleTile(s),
                  const SizedBox(height: 14),
                  _number(
                      _threshold,
                      Icons.flag_rounded,
                      'Points for a free bundle',
                      'The customer texts REDEEM once they have this many.'),
                ]),
                _section('Earning points', Icons.stars_rounded, [
                  _number(
                      _perPurchase,
                      Icons.shopping_bag_rounded,
                      'Points per purchase',
                      'For each purchase Safaricom pays commission on (not '
                          'Pata Twice).'),
                  _number(
                      _perReferral,
                      Icons.group_add_rounded,
                      'Points per new friend',
                      'Given when the friend\'s first purchase goes through.'),
                ]),
                _section('Rules', Icons.rule_rounded, [
                  _number(
                      _minAmount,
                      Icons.payments_rounded,
                      'Smallest first purchase (KSh)',
                      'The friend\'s first purchase must be at least this.'),
                  _number(
                      _cap,
                      Icons.today_rounded,
                      'Friends per customer per day',
                      'Stops one person using many SIM cards.'),
                  _number(
                      _expiry,
                      Icons.hourglass_bottom_rounded,
                      'Points expire after (days)',
                      'Days without earning any points. 0: never.'),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Share the code in replies'),
                    subtitle: const Text(
                        'Adds the customer\'s code to their first Successful '
                        'reply, once only. After that they get it by texting '
                        'POINTS or on your shop page, so your line never '
                        'repeats it.'),
                    value: s.shareInReplies,
                    onChanged: (v) => setState(
                        () => _settings = s.copyWith(shareInReplies: v)),
                  ),
                ]),
                _section('How it works', Icons.info_outline_rounded, [
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Text(
                      'Customers text this phone:\n'
                      '•  a friend\'s code (like BS4821), when new\n'
                      '•  POINTS, for their balance and code\n'
                      '•  REDEEM, for the free bundle\n\n'
                      'In Replies, refc? is the customer\'s code and pnts? '
                      'their points. The code is sent once per customer: in '
                      'later replies the sentence with refc? is left out.\n\n'
                      'Phones paired over LAN share points and codes every '
                      'few minutes, so a customer has one balance. Use the '
                      'same settings on each of them.\n\n'
                      'A free bundle for a customer who already bought that '
                      'bundle today is sent after midnight, so it earns '
                      'commission. Free bundles show in Business Insights as '
                      'a cost.',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                ]),
                const SizedBox(height: 4),
                FilledButton(
                  onPressed: _save,
                  style: FilledButton.styleFrom(
                    backgroundColor: kPrimaryColor,
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(kBorderRadius)),
                  ),
                  child: const Text('Save'),
                ),
              ],
            ),
    );
  }
}
