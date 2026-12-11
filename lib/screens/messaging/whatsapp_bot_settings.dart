import 'package:bsat/components/selection_app_bar.dart';
import 'package:bsat/services/whatsapp_bot/bot_analysis.dart';
import 'package:bsat/services/whatsapp_bot/bot_engine.dart';
import 'package:bsat/services/whatsapp_bot/bot_settings.dart';
import 'package:bsat/services/whatsapp_bot/whatsapp_bot_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/date_ops.dart';
import 'package:bsat/utils/ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// WhatsApp Bot Settings: the bot's switch, triggers, menu offers, till and
/// messages, with the notification access it needs. With [sms], the SMS
/// bot's (Tools → SMS Bot), which needs no access but has a daily limit.
class WhatsappBotSettingsPage extends StatefulWidget {
  const WhatsappBotSettingsPage({super.key, this.sms = false});

  final bool sms;

  @override
  State<WhatsappBotSettingsPage> createState() =>
      _WhatsappBotSettingsPageState();
}

class _WhatsappBotSettingsPageState extends State<WhatsappBotSettingsPage>
    with WidgetsBindingObserver {
  final _store = WhatsappBotStore();

  WhatsappBotSettings? _settings;
  List<BotOffer> _offers = [];

  /// Offers turned off on this phone's Offers page (still sold by the bot).
  final Set<int> _offIds = {};
  final Set<int> _selected = {};
  bool _offersExpanded = false;
  Map<String, dynamic> _status = const {};
  WhatsappBotStats _stats = const WhatsappBotStats();
  BotPeriod _period = BotPeriod.today;
  bool _saving = false;

  final _triggers = TextEditingController();
  final _till = TextEditingController();
  final _account = TextEditingController();
  BotPayMethod _payMethod = BotPayMethod.till;
  final _window = TextEditingController();
  final _inactivity = TextEditingController();
  final _instructions = TextEditingController();
  final _received = TextEditingController();
  final _success = TextEditingController();
  final _failure = TextEditingController();
  final _limit = TextEditingController();
  final _pushSent = TextEditingController();
  bool _enabled = false;
  bool _usePush = true;

  bool get _sms => widget.sms;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    for (final c in [
      _triggers,
      _till,
      _account,
      _window,
      _inactivity,
      _instructions,
      _received,
      _success,
      _failure,
      _limit,
      _pushSent,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  /// Back from Android's settings (Grant): check the access again.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refreshStatus();
  }

  Future<void> _load() async {
    final settings = await WhatsappBotSettings.load(sms: _sms);
    final rows = await _store.allOffers();
    final offers = rows.map(WhatsappBotStore.offerOf).toList();
    final stats = await _store.stats(sms: _sms, period: _period);
    if (!mounted) return;
    setState(() {
      _settings = settings;
      _offers = offers;
      _offIds
        ..clear()
        ..addAll([
          for (final r in rows)
            if (r['enabled'] == 0) r['id'] as int,
        ]);
      _stats = stats;
      _selected
        ..clear()
        ..addAll(settings.offerIds);
      _enabled = settings.enabled;
      _triggers.text = settings.triggers;
      _till.text = settings.till;
      _account.text = settings.account;
      _payMethod = settings.payMethod;
      _window.text = '${settings.paymentWindowMinutes}';
      _inactivity.text = '${settings.inactivityMinutes}';
      // Saved before the method changed the message: show it as sent.
      _instructions.text = settings.payMethod == BotPayMethod.till
          ? settings.paymentInstructions
          : WhatsappBotSettings.switchPayLine(
                  settings.paymentInstructions, settings.payMethod) ??
              settings.paymentInstructions;
      _received.text = settings.paymentReceived;
      _success.text = settings.finalSuccess;
      _failure.text = settings.finalFailure;
      _limit.text = '${settings.dailySessionLimit}';
      _usePush = settings.useMpesaPush;
      _pushSent.text = settings.pushSent;
    });
    await _refreshStatus();
  }

  Future<void> _refreshStatus() async {
    final status = _sms
        ? const <String, dynamic>{}
        : await WhatsappBotService.listenerStatus();
    final stats = await _store.stats(sms: _sms, period: _period);
    if (!mounted) return;
    setState(() {
      _status = status;
      _stats = stats;
    });
  }

  bool get _hasPermission => _status['permission'] == true;
  List<String> get _installed =>
      [for (final p in (_status['installed'] as List? ?? const [])) '$p'];

  Future<void> _save() async {
    final till = _till.text.trim();
    if (_enabled && till.isEmpty) {
      _snack(
          'Enter your ${_payLabel.toLowerCase()} before turning the bot on.');
      return;
    }
    if (_enabled && _selected.isEmpty) {
      _snack('Select at least one offer for the bot menu.');
      return;
    }
    if (_enabled && _triggers.text.split(',').every((t) => t.trim().isEmpty)) {
      _snack('Enter at least one trigger.');
      return;
    }
    setState(() => _saving = true);
    final settings = _settings!.copyWith(
      enabled: _enabled,
      triggers: _triggers.text.trim(),
      // In the menu's order.
      offerIds: [
        for (final o in _offers)
          if (_selected.contains(o.id)) o.id,
      ],
      till: till,
      payMethod: _payMethod,
      account: _account.text.trim(),
      paymentWindowMinutes: int.tryParse(_window.text.trim()) ?? 3,
      inactivityMinutes: int.tryParse(_inactivity.text.trim()) ?? 10,
      paymentInstructions: _instructions.text,
      paymentReceived: _received.text,
      finalSuccess: _success.text,
      finalFailure: _failure.text,
      dailySessionLimit: int.tryParse(_limit.text.trim()) ?? 5,
      useMpesaPush: _usePush,
      pushSent: _pushSent.text,
    );
    if (_sms) {
      await settings.save(sms: true);
    } else {
      await WhatsappBotService.instance.saveSettings(settings);
    }
    if (!mounted) return;
    setState(() {
      _settings = settings;
      _saving = false;
    });
    _snack(_sms
        ? 'SMS bot settings saved'
        : settings.enabled && !_hasPermission
            ? 'Saved. Grant notification access so the bot can read WhatsApp.'
            : 'WhatsApp bot settings saved');
  }

  void _snack(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(_sms ? 'SMS Bot Settings' : 'WhatsApp Bot Settings'),
        actions: [
          IconButton(
            tooltip: 'Bot sessions',
            icon: const Icon(Icons.forum_rounded),
            onPressed: () => Navigator.of(context)
                .push(appRoute(WhatsappBotSessionsPage(sms: _sms)))
                .then((_) => _refreshStatus()),
          ),
        ],
      ),
      body: _settings == null
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: _refreshStatus,
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.all(kPagePadding),
                children: [
                  if (!_sms && !_hasPermission) _permissionBanner(),
                  if (!_sms && _hasPermission) ..._whatsappWarnings(),
                  _statsCard(),
                  const SizedBox(height: 12),
                  _card(
                    child: SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                          _sms
                              ? 'Enable SMS Processing'
                              : 'Enable WhatsApp Processing',
                          style: const TextStyle(fontWeight: FontWeight.w700)),
                      subtitle: Text(_sms
                          ? 'Answer customers\' SMS and sell them offers. '
                              'Every reply is an SMS from this phone.'
                          : 'Answer customers in WhatsApp and sell them '
                              'offers'),
                      value: _enabled,
                      onChanged: (v) => setState(() => _enabled = v),
                    ),
                  ),
                  _section('Triggers'),
                  _field(
                    _triggers,
                    hint: _sms
                        ? WhatsappBotSettings.defaultSmsTriggers
                        : WhatsappBotSettings.defaultTriggers,
                    help: 'Comma-separated. A message exactly equal to one of '
                        'them (as typed, capitals matter) starts a session.',
                  ),
                  if (_sms)
                    _field(
                      _limit,
                      label: 'Sessions per customer per day',
                      help: 'Triggers past this are ignored, so nobody can '
                          'run up your SMS bill.',
                      keyboard: TextInputType.number,
                      digitsOnly: true,
                    ),
                  _section('Payment'),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: SegmentedButton<BotPayMethod>(
                      segments: const [
                        ButtonSegment(
                            value: BotPayMethod.till, label: Text('Till')),
                        ButtonSegment(
                            value: BotPayMethod.phone,
                            label: Text('Phone number')),
                        ButtonSegment(
                            value: BotPayMethod.paybill,
                            label: Text('PayBill')),
                      ],
                      selected: {_payMethod},
                      onSelectionChanged: (v) => _pickPayMethod(v.first),
                    ),
                  ),
                  _field(
                    _till,
                    label: _payLabel,
                    help: 'How customers pay when there is no M-Pesa push. '
                        'Shown as {pay} (for example '
                        '"${_payExample()}"); the number alone is {till}.',
                    keyboard: TextInputType.number,
                  ),
                  if (_payMethod == BotPayMethod.paybill)
                    _field(
                      _account,
                      label: 'PayBill account number',
                      help: 'Shown as {account}. Leave empty if any account '
                          'works.',
                    ),
                  Row(
                    children: [
                      Expanded(
                        child: _field(_window,
                            label: 'Minutes to pay',
                            keyboard: TextInputType.number,
                            digitsOnly: true),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: _field(_inactivity,
                            label: 'Ends after (minutes idle)',
                            keyboard: TextInputType.number,
                            digitsOnly: true),
                      ),
                    ],
                  ),
                  _card(
                    child: SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('M-Pesa push (PIN prompt)'),
                      subtitle: const Text(
                          'After Confirm, the customer gets an M-Pesa PIN '
                          'prompt to the Till set up online (My Link → '
                          'M-Pesa Till). If that is not set up, or the prompt '
                          'fails, the Payment Instructions are sent instead.'),
                      value: _usePush,
                      onChanged: (v) => setState(() => _usePush = v),
                    ),
                  ),
                  _section('Select Offers for Bot Menu'),
                  _offersCard(),
                  _section('Messages'),
                  _field(_instructions,
                      label: 'Payment Instructions', multiline: true),
                  if (_usePush)
                    _field(_pushSent,
                        label: 'Payment Prompt Sent (M-Pesa push)',
                        multiline: true),
                  _field(_received,
                      label: _sms
                          ? 'Payment Received (optional, an extra SMS)'
                          : 'Payment Received (Immediate)',
                      multiline: true),
                  _field(_success, label: 'Final Success', multiline: true),
                  _field(_failure, label: 'Final Failure', multiline: true),
                  Text(
                    'Placeholders: {number} the number bought for, {offer}, '
                    '{price}, {pay} how to pay (Buy goods / Send money / '
                    'Paybill), {till} the number alone, {account}, {payer} '
                    'the paying number, {minutes} '
                    'the minutes to pay.',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 20),
                  FilledButton.icon(
                    onPressed: _saving ? null : _save,
                    icon: const Icon(Icons.save_rounded),
                    label: const Text('Save Settings'),
                    style: FilledButton.styleFrom(
                        minimumSize: const Size.fromHeight(48)),
                  ),
                  const SizedBox(height: 24),
                ],
              ),
            ),
    );
  }

  Widget _card({required Widget child, Color? color}) => Card(
        color: color,
        margin: const EdgeInsets.only(bottom: 4),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
          child: child,
        ),
      );

  Widget _section(String title) => Padding(
        padding: const EdgeInsets.only(top: 20, bottom: 8),
        child: Text(title,
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
      );

  /// A new way to pay: the Payment Instructions say so at once.
  void _pickPayMethod(BotPayMethod method) {
    final updated =
        WhatsappBotSettings.switchPayLine(_instructions.text, method);
    setState(() {
      _payMethod = method;
      if (updated != null) _instructions.text = updated;
    });
    if (updated == null) {
      _snack('Update the Payment Instructions below to tell customers how '
          'to pay. {pay} fills in "${_payExample()}".');
    }
  }

  String get _payLabel => switch (_payMethod) {
        BotPayMethod.till => 'Buy Goods till number',
        BotPayMethod.phone => 'M-Pesa phone number (Send Money)',
        BotPayMethod.paybill => 'PayBill number',
      };

  String _payExample() => WhatsappBotSettings(
        till: _till.text.trim().isEmpty ? '123456' : _till.text.trim(),
        payMethod: _payMethod,
        account: _account.text,
      ).payText;

  Widget _field(
    TextEditingController controller, {
    String? label,
    String? hint,
    String? help,
    bool multiline = false,
    TextInputType? keyboard,
    bool digitsOnly = false,
  }) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: TextField(
          controller: controller,
          minLines: multiline ? 2 : 1,
          maxLines: multiline ? 6 : 1,
          keyboardType: multiline ? TextInputType.multiline : keyboard,
          inputFormatters:
              digitsOnly ? [FilteringTextInputFormatter.digitsOnly] : null,
          decoration: InputDecoration(
            labelText: label,
            hintText: hint,
            helperText: help,
            helperMaxLines: 3,
            border: const OutlineInputBorder(),
          ),
        ),
      );

  Widget _permissionBanner() => _card(
        color: kErrorColor.withValues(alpha: 0.15),
        child: ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.lock_outline_rounded, color: kErrorColor),
          title: const Text('Permission Required',
              style: TextStyle(fontWeight: FontWeight.w800)),
          subtitle: const Text('Allow BSAT notification access so the bot '
              'can read and answer WhatsApp messages.'),
          trailing: FilledButton(
            onPressed: WhatsappBotService.openPermission,
            child: const Text('Grant'),
          ),
        ),
      );

  List<Widget> _whatsappWarnings() {
    final installed = _installed;
    if (installed.isEmpty) {
      return [
        _card(
          color: kWarningColor.withValues(alpha: 0.15),
          child: const ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.warning_amber_rounded, color: kWarningColor),
            title: Text('WhatsApp is not installed on this phone'),
            subtitle: Text('Install WhatsApp or WhatsApp Business and log in '
                'with the number customers message.'),
          ),
        ),
      ];
    }
    final lastSeen = int.tryParse(_status['lastSeen']?.toString() ?? '') ?? 0;
    final quiet = lastSeen == 0 ||
        DateTime.now().millisecondsSinceEpoch - lastSeen >
            const Duration(hours: 24).inMilliseconds;
    if (!quiet) return const [];
    return [
      _card(
        color: kWarningColor.withValues(alpha: 0.15),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.notifications_off_rounded,
                  color: kWarningColor),
              title: Text(lastSeen == 0
                  ? 'No WhatsApp notification seen yet'
                  : 'No WhatsApp notification since '
                      '${_when(lastSeen)}'),
              subtitle: const Text(
                  'The bot reads and answers chats through WhatsApp\'s '
                  'notifications. Keep them on, and do not mute customer '
                  'chats.'),
            ),
            Wrap(
              spacing: 8,
              children: [
                for (final pkg in installed)
                  OutlinedButton(
                    onPressed: () =>
                        WhatsappBotService.openWhatsappNotifications(pkg),
                    child: Text(pkg.endsWith('w4b')
                        ? 'WhatsApp Business notifications'
                        : 'WhatsApp notifications'),
                  ),
              ],
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    ];
  }

  Future<void> _pickPeriod(BotPeriod period) async {
    setState(() => _period = period);
    final stats = await _store.stats(sms: _sms, period: period);
    if (!mounted || _period != period) return;
    setState(() => _stats = stats);
  }

  /// The bot's numbers for the chosen period: money received and success
  /// rate up top, then sessions, completed and failed.
  Widget _statsCard() {
    final theme = Theme.of(context);
    final rate = _stats.successRate;
    final accent = _sms ? kPrimaryColor : const Color(0xFF25D366);
    return Container(
      margin: const EdgeInsets.only(bottom: 4),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(18),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            accent.withValues(alpha: 0.22),
            theme.cardColor,
          ],
        ),
        border: Border.all(color: accent.withValues(alpha: 0.35)),
      ),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final p in BotPeriod.values)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: ChoiceChip(
                      label: Text(p.label),
                      selected: _period == p,
                      showCheckmark: false,
                      selectedColor: accent,
                      labelStyle: TextStyle(
                        fontWeight: FontWeight.w600,
                        color: _period == p ? Colors.white : null,
                      ),
                      onSelected: (_) => _pickPeriod(p),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Money received',
                        style: theme.textTheme.bodySmall
                            ?.copyWith(fontWeight: FontWeight.w600)),
                    const SizedBox(height: 2),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(
                        'Ksh ${_thousands(_stats.receivedToday)}',
                        style: const TextStyle(
                            fontSize: 28, fontWeight: FontWeight.w800),
                      ),
                    ),
                  ],
                ),
              ),
              SizedBox(
                width: 64,
                height: 64,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    SizedBox.expand(
                      child: CircularProgressIndicator(
                        value: rate ?? 0,
                        strokeWidth: 6,
                        backgroundColor: accent.withValues(alpha: 0.15),
                        color: accent,
                      ),
                    ),
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          rate == null ? '–' : '${(rate * 100).round()}%',
                          style: const TextStyle(
                              fontSize: 15, fontWeight: FontWeight.w800),
                        ),
                        Text('success',
                            style: theme.textTheme.bodySmall
                                ?.copyWith(fontSize: 9)),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              _statTile(Icons.forum_rounded, 'Sessions', _stats.sessions,
                  kWarningColor),
              const SizedBox(width: 8),
              _statTile(Icons.check_circle_rounded, 'Completed',
                  _stats.completed, kPrimaryColor),
              const SizedBox(width: 8),
              _statTile(
                  Icons.cancel_rounded, 'Failed', _stats.failed, kErrorColor),
            ],
          ),
        ],
      ),
    );
  }

  Widget _statTile(IconData icon, String label, int value, Color color) =>
      Expanded(
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            children: [
              Icon(icon, size: 18, color: color),
              const SizedBox(width: 6),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('$value',
                        style: const TextStyle(
                            fontSize: 17, fontWeight: FontWeight.w800)),
                    Text(label,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context)
                            .textTheme
                            .bodySmall
                            ?.copyWith(fontSize: 11)),
                  ],
                ),
              ),
            ],
          ),
        ),
      );

  static String _thousands(int n) => n
      .toString()
      .replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ',');

  Widget _offersCard() {
    if (_offers.isEmpty) {
      return _card(
        child: const ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text('No offers yet'),
          subtitle: Text('Add offers first (Tools → Offers).'),
        ),
      );
    }
    final shown = _offersExpanded
        ? _offers
        : _offers.where((o) => _selected.contains(o.id)).toList();
    final hidden = _offers.length - shown.length;
    return _card(
      child: Column(
        children: [
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text('${_selected.length} selected'
                '${_offersExpanded ? '' : ' · $hidden more hidden'}'),
            subtitle: Text(_offersExpanded
                ? 'Every checked offer appears in the bot menu'
                : 'Expand to see all offers'),
            trailing: Icon(_offersExpanded
                ? Icons.expand_less_rounded
                : Icons.expand_more_rounded),
            onTap: () => setState(() => _offersExpanded = !_offersExpanded),
          ),
          if (_offersExpanded)
            Row(
              children: [
                TextButton(
                  onPressed: () => setState(
                      () => _selected.addAll(_offers.map((o) => o.id))),
                  child: const Text('Select all'),
                ),
                TextButton(
                  onPressed: () => setState(_selected.clear),
                  child: const Text('Clear'),
                ),
              ],
            ),
          for (final o in shown)
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              value: _selected.contains(o.id),
              title: Text(o.name),
              subtitle: Text(_offIds.contains(o.id)
                  ? '${WhatsappBotEngine.ksh(o.price)} · off on this phone '
                      '(still sold)'
                  : WhatsappBotEngine.ksh(o.price)),
              onChanged: (v) => setState(() {
                if (v == true) {
                  _selected.add(o.id);
                } else {
                  _selected.remove(o.id);
                }
              }),
            ),
        ],
      ),
    );
  }
}

String _when(int ms) {
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${getNormalDate(t)} ${getNormalTime(t)}';
}

/// Every WhatsApp bot session (with [sms], SMS bot session), newest first.
class WhatsappBotSessionsPage extends StatefulWidget {
  const WhatsappBotSessionsPage({super.key, this.sms = false});

  final bool sms;

  @override
  State<WhatsappBotSessionsPage> createState() =>
      _WhatsappBotSessionsPageState();
}

class _WhatsappBotSessionsPageState extends State<WhatsappBotSessionsPage> {
  final _store = WhatsappBotStore();
  List<BotSession> _sessions = [];
  BotAnalysis _analysis = BotAnalysis.of(const []);
  final Set<int> _selected = {};
  bool _loading = true;

  /// The period shown; null for every session.
  BotPeriod? _period = BotPeriod.today;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final period = _period;
    final sessions = await _store.sessionsIn(period, sms: widget.sms);
    if (!mounted || period != _period) return;
    setState(() {
      _sessions = sessions;
      _analysis = BotAnalysis.of(sessions);
      _selected.clear();
      _loading = false;
    });
  }

  void _pick(BotPeriod? period) {
    setState(() {
      _period = period;
      _loading = true;
    });
    _load();
  }

  void _toggle(int id) => setState(() {
        if (!_selected.remove(id)) _selected.add(id);
      });

  static const _labels = {
    BotStep.menu: 'Choosing an offer',
    BotStep.target: 'Entering the number',
    BotStep.payer: 'Entering the payer',
    BotStep.confirm: 'Confirming',
    BotStep.awaitingPayment: 'Waiting for payment',
    BotStep.buying: 'Paid, buying',
    BotStep.completed: 'Completed',
    BotStep.failed: 'Failed',
    BotStep.cancelled: 'Cancelled',
    BotStep.expired: 'Expired',
  };

  Color _color(BotStep step) => switch (step) {
        BotStep.completed => kPrimaryColor,
        BotStep.failed => kErrorColor,
        BotStep.cancelled || BotStep.expired => Colors.grey,
        _ => kWarningColor,
      };

  Color get _accent => widget.sms ? kPrimaryColor : const Color(0xFF25D366);

  static String _ksh(int n) =>
      'Ksh ${n.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ',')}';

  static String _percent(double? v) =>
      v == null ? '–' : '${(v * 100).round()}%';

  /// 13 → "1 PM – 2 PM".
  static String _hour(int h) {
    String at(int x) {
      final y = x % 24;
      return '${y % 12 == 0 ? 12 : y % 12} ${y < 12 ? 'AM' : 'PM'}';
    }

    return '${at(h)} – ${at(h + 1)}';
  }

  static const _weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  static const _months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];

  String _dayLabel(DateTime day) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    if (day == today) return 'Today';
    if (day == today.subtract(const Duration(days: 1))) return 'Yesterday';
    return '${_weekdays[day.weekday - 1]} ${day.day} ${_months[day.month - 1]}'
        '${day.year == now.year ? '' : ' ${day.year}'}';
  }

  Widget _periodChips() => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
        child: Row(
          children: [
            for (final p in <BotPeriod?>[...BotPeriod.values, null])
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: ChoiceChip(
                  label: Text(p?.label ?? 'All'),
                  selected: _period == p,
                  showCheckmark: false,
                  selectedColor: _accent,
                  labelStyle: TextStyle(
                    fontWeight: FontWeight.w600,
                    color: _period == p ? Colors.white : null,
                  ),
                  onSelected: (_) => _pick(p),
                ),
              ),
          ],
        ),
      );

  Widget _figure(String value, String label, Color color) => Expanded(
        child: Column(
          children: [
            Text(value,
                style: TextStyle(
                    fontSize: 18, fontWeight: FontWeight.w800, color: color)),
            const SizedBox(height: 2),
            Text(label,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
      );

  /// The period at a glance: money, conversion, results, customers, the
  /// best-selling offers and the busiest hour.
  Widget _analysisCard() {
    final a = _analysis;
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(18),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [_accent.withValues(alpha: 0.20), theme.cardColor],
        ),
        border: Border.all(color: _accent.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Received', style: TextStyle(color: muted)),
                    Text(_ksh(a.revenue),
                        style: const TextStyle(
                            fontSize: 26, fontWeight: FontWeight.w800)),
                  ],
                ),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text('Paid / sessions', style: TextStyle(color: muted)),
                  Text(_percent(a.conversion),
                      style: TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w800,
                          color: _accent)),
                ],
              ),
            ],
          ),
          const SizedBox(height: 14),
          Row(children: [
            _figure('${a.sessions.length}', 'Sessions', _accent),
            _figure('${a.paid}', 'Paid', kIndigoColor),
            _figure('${a.completed}', 'Completed', kPrimaryColor),
            _figure('${a.failed}', 'Failed', kErrorColor),
          ]),
          const SizedBox(height: 10),
          Row(children: [
            _figure('${a.dropped}', 'Left before paying', Colors.grey),
            _figure('${a.open}', 'Still open', kWarningColor),
            _figure('${a.customers}', 'Customers', _accent),
            _figure('${a.repeatCustomers}', 'Came back', kIndigoColor),
          ]),
          const Divider(height: 24),
          _line(
              Icons.verified_rounded, 'Success rate', _percent(a.successRate)),
          _line(Icons.payments_rounded, 'Average sale',
              a.averageSale == null ? '–' : _ksh(a.averageSale!)),
          _line(Icons.schedule_rounded, 'Busiest hour',
              a.busiestHour == null ? '–' : _hour(a.busiestHour!)),
          if (a.offers.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text('Top offers',
                style: theme.textTheme.titleSmall
                    ?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            for (final o in a.offers.take(3))
              _line(Icons.local_offer_rounded, o.name,
                  '${o.sales} sold · ${_ksh(o.revenue)}'),
          ],
        ],
      ),
    );
  }

  Widget _line(IconData icon, String label, String value) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          children: [
            Icon(icon, size: 16, color: _accent),
            const SizedBox(width: 8),
            Expanded(
                child:
                    Text(label, maxLines: 1, overflow: TextOverflow.ellipsis)),
            Text(value, style: const TextStyle(fontWeight: FontWeight.w700)),
          ],
        ),
      );

  Widget _dayHeader(BotDay d) => Container(
        width: double.infinity,
        color: _accent.withValues(alpha: 0.08),
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        margin: const EdgeInsets.only(top: 8),
        child: Row(
          children: [
            Expanded(
              child: Text(_dayLabel(d.day),
                  style: const TextStyle(fontWeight: FontWeight.w800)),
            ),
            Text(
                '${d.sessions.length} session${d.sessions.length == 1 ? '' : 's'}'
                ' · ${d.paid} paid · ${_ksh(d.revenue)}',
                style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
      );

  Widget _tile(BotSession s) {
    final selected = _selected.contains(s.id);
    final t = DateTime.fromMillisecondsSinceEpoch(s.startedAt);
    return ListTile(
      selected: selected,
      leading: _selected.isNotEmpty
          ? Checkbox(value: selected, onChanged: (_) => _toggle(s.id!))
          : Icon(Icons.circle, size: 14, color: _color(s.step)),
      title: Text(
          '${s.name?.isNotEmpty ?? false ? s.name : s.isSms ? s.phone : s.chatKey}'
          '${s.offerName == null ? '' : ' · ${s.offerName}'}'),
      subtitle: Text([
        _labels[s.step] ?? s.step.name,
        if (s.target != null) 'for ${s.target}',
        if (s.payer != null) 'paid by ${s.payer}',
        if (s.amountPaid != null)
          'Ksh${s.amountPaid} ${s.receipt ?? ''}'.trim(),
        getNormalTime(t),
      ].join(' · ')),
      onLongPress: () => _toggle(s.id!),
      onTap: _selected.isNotEmpty ? () => _toggle(s.id!) : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: _selected.isNotEmpty
          ? SelectionAppBar(
              selectedCount: _selected.length,
              totalCount: _sessions.length,
              onClose: () => setState(_selected.clear),
              onSelectAll: () =>
                  setState(() => _selected.addAll(_sessions.map((s) => s.id!))),
              onDeselectAll: () => setState(_selected.clear),
              onDelete: () async {
                if (!await confirmDeleteSelected(context,
                    count: _selected.length, what: 'sessions')) {
                  return;
                }
                await _store.deleteSessions(_selected);
                await _load();
              },
            )
          : AppBar(
              title: Text(
                  widget.sms ? 'SMS bot sessions' : 'WhatsApp bot sessions')),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.only(bottom: 24),
          children: [
            _periodChips(),
            if (_loading)
              const Padding(
                padding: EdgeInsets.all(40),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (_sessions.isEmpty)
              Padding(
                padding: const EdgeInsets.all(32),
                child: Text(
                    _period == null
                        ? 'No sessions yet. A customer starts one by sending '
                            'a trigger ${widget.sms ? 'by SMS' : 'in WhatsApp'}.'
                        : 'No sessions ${_period!.label.toLowerCase()}.',
                    textAlign: TextAlign.center),
              )
            else ...[
              _analysisCard(),
              for (final d in _analysis.days) ...[
                _dayHeader(d),
                for (final s in d.sessions) _tile(s),
              ],
            ],
          ],
        ),
      ),
    );
  }
}
