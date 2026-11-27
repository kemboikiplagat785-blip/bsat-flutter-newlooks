import 'dart:async';

import 'package:bsat_alarm/bsat_alarm.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/app_alerts/app_alert_service.dart';
import '../../utils/constants.dart';
import '../../utils/forwarding_mode.dart' show normalizeKenyanMobileNumber;
import '../../utils/ui.dart';

/// Settings → App Alert Notifications: what BSAT watches, and how it gets
/// the operator's (or the admin's) attention when something goes wrong.
class AppAlertNotificationsPage extends StatefulWidget {
  const AppAlertNotificationsPage({super.key});

  @override
  State<AppAlertNotificationsPage> createState() =>
      _AppAlertNotificationsPageState();
}

class _AppAlertNotificationsPageState extends State<AppAlertNotificationsPage>
    with WidgetsBindingObserver {
  AppAlertSettings? _s;
  Timer? _saveDebounce;
  bool _canFullScreen = true;
  final Map<int, ({int ksh, DateTime at})?> _airtime = {};

  late final TextEditingController _adminPhone;
  late final TextEditingController _message;
  late final TextEditingController _networkEvery;
  late final TextEditingController _maxFailed;
  late final TextEditingController _minAirtime;
  late final TextEditingController _airtimeEvery;
  late final TextEditingController _minTokens;
  late final TextEditingController _minHours;
  late final TextEditingController _warnTokens;
  late final TextEditingController _lanEvery;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Back from Android's full-screen permission page.
    if (state == AppLifecycleState.resumed) _checkFullScreen();
  }

  Future<void> _load() async {
    final s = await AppAlertService.loadSettings();
    _adminPhone = TextEditingController(text: s.adminPhone);
    _message = TextEditingController(text: s.alreadyRecommendedMessage);
    _networkEvery = TextEditingController(text: '${s.networkIntervalMinutes}');
    _maxFailed = TextEditingController(text: '${s.maxFailedBeforeAlarm}');
    _minAirtime = TextEditingController(text: '${s.minAirtimeKsh}');
    _airtimeEvery = TextEditingController(text: '${s.airtimeIntervalMinutes}');
    _minTokens = TextEditingController(text: '${s.minTokens}');
    _minHours = TextEditingController(text: _hoursText(s.minHours));
    _warnTokens = TextEditingController(text: '${s.warnTokens}');
    _lanEvery = TextEditingController(text: '${s.lanIntervalMinutes}');
    await _loadAirtimeReadings();
    if (!mounted) return;
    setState(() => _s = s);
    _checkFullScreen();
    // The background service checks airtime; show its readings as they come.
    _readingsTimer = Timer.periodic(const Duration(seconds: 5), (_) async {
      if (_s?.monitorAirtime != true) return;
      await _loadAirtimeReadings();
      if (mounted) setState(() {});
    });
  }

  Timer? _readingsTimer;

  Future<void> _loadAirtimeReadings() async {
    for (final slot in const [0, 1]) {
      _airtime[slot] = await AppAlertService.lastAirtimeReading(slot);
    }
  }

  Future<void> _checkFullScreen() async {
    try {
      final ok = await BsatAlarm.canUseFullScreen();
      if (mounted) setState(() => _canFullScreen = ok);
    } catch (_) {}
  }

  static const _leadOptions = {
    10: '10 min',
    30: '30 min',
    60: '1 hr',
    120: '2 hr',
  };

  static String _hoursText(double h) =>
      h == h.roundToDouble() ? h.toStringAsFixed(0) : '$h';

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _saveDebounce?.cancel();
    _readingsTimer?.cancel();
    if (_s != null) {
      // Typing then leaving at once still saves.
      AppAlertService.saveSettings(_s!);
      for (final c in [
        _adminPhone,
        _message,
        _networkEvery,
        _maxFailed,
        _minAirtime,
        _airtimeEvery,
        _minTokens,
        _minHours,
        _warnTokens,
        _lanEvery,
      ]) {
        c.dispose();
      }
    }
    super.dispose();
  }

  /// Labels of the boxes shown in red this build: Save refuses while any are.
  final _invalid = <String>[];
  bool _saving = false;

  /// The Save button: changes are already saved as they are made, this
  /// saves anything still waiting and says so.
  Future<void> _saveNow() async {
    final s = _s;
    if (s == null || _saving) return;
    final messenger = ScaffoldMessenger.of(context);
    if (_invalid.isNotEmpty) {
      messenger.showSnackBar(SnackBar(
        content: Text('Fix ${_invalid.join(', ')} first: the box in red '
            'is not saved.'),
      ));
      return;
    }
    _saveDebounce?.cancel();
    setState(() => _saving = true);
    try {
      await AppAlertService.saveSettings(s);
      messenger.showSnackBar(const SnackBar(
        content: Text('Settings saved'),
        duration: Duration(seconds: 2),
      ));
    } catch (_) {
      messenger.showSnackBar(
          const SnackBar(content: Text('Could not save. Try again.')));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// Applies [change] and saves: toggles at once, typing after a pause.
  void _update(void Function(AppAlertSettings s) change,
      {bool debounce = false}) {
    final s = _s;
    if (s == null) return;
    setState(() => change(s));
    _saveDebounce?.cancel();
    if (debounce) {
      _saveDebounce = Timer(const Duration(milliseconds: 600),
          () => AppAlertService.saveSettings(s));
    } else {
      AppAlertService.saveSettings(s);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = _s;
    _invalid.clear();
    return Scaffold(
      appBar: AppBar(title: const Text('App Alert Notifications')),
      bottomNavigationBar: s == null
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
                child: FilledButton.icon(
                  onPressed: _saving ? null : _saveNow,
                  icon: _saving
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.save_outlined),
                  label: const Text('Save'),
                  style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(48)),
                ),
              ),
            ),
      body: s == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 32),
              children: [
                _sectionTitle('Admin communications', Icons.forum_outlined),
                _group([
                  _adminPhoneField(s),
                  _toggle(
                    label: 'Notify if already recommended',
                    hint: 'Text the admin when Safaricom says a customer '
                        'already got an offer today.',
                    value: s.notifyAlreadyRecommended,
                    onChanged: (v) =>
                        _update((s) => s.notifyAlreadyRecommended = v),
                  ),
                  if (s.notifyAlreadyRecommended) ...[
                    _field(
                      controller: _message,
                      label: 'Already recommended message',
                      helper: 'Use @name, @phone, @offer, @amount and @time.',
                      maxLines: 3,
                      errorText: s.smsEnabled
                          ? null
                          : 'SMS is off below, so this is not sent',
                      onChanged: (v) => _update(
                          (s) => s.alreadyRecommendedMessage = v,
                          debounce: true),
                      trailing: IconButton(
                        tooltip: 'Use the default message',
                        icon: const Icon(Icons.restart_alt, size: 20),
                        onPressed: () {
                          _message.text = AppAlertSettings
                              .defaultAlreadyRecommendedMessage;
                          _update((s) => s.alreadyRecommendedMessage =
                              AppAlertSettings
                                  .defaultAlreadyRecommendedMessage);
                        },
                      ),
                    ),
                  ],
                  const Divider(),
                  _toggle(
                    label: 'SMS',
                    hint: 'Master switch for every SMS to the admin. Alarms '
                        'are texted too.',
                    value: s.smsEnabled,
                    onChanged: (v) => _update((s) => s.smsEnabled = v),
                  ),
                  if (s.smsEnabled)
                    _choiceRow<int>(
                      label: 'Send from',
                      value: s.smsSimSlot,
                      options: const {0: 'SIM 1', 1: 'SIM 2'},
                      onChanged: (v) => _update((s) => s.smsSimSlot = v),
                    ),
                ]),
                _sectionTitle('Network notification', Icons.signal_cellular_alt),
                _group([
                  _toggle(
                    label: 'Network pop-up',
                    hint: 'Pops up when a SIM\'s signal is Weak or Fair. '
                        'No sound.',
                    value: s.networkPopup,
                    onChanged: (v) => _update((s) => s.networkPopup = v),
                  ),
                  if (s.networkPopup)
                    _numberField(
                      controller: _networkEvery,
                      label: 'Check every (minutes)',
                      min: 1,
                      onValid: (n) => s.networkIntervalMinutes = n,
                    ),
                ]),
                _sectionTitle('Alert limits', Icons.notifications_active_outlined),
                _group([
                  _toggle(
                    label: 'Monitor failed transactions',
                    hint: 'Alarm when transactions fail several times in a '
                        'row (error, timed out, Okoa, menu changed). A '
                        'success starts the count again.',
                    value: s.monitorFailed,
                    onChanged: (v) => _update((s) => s.monitorFailed = v),
                  ),
                  if (s.monitorFailed)
                    _numberField(
                      controller: _maxFailed,
                      label: 'Failed in a row before alarm',
                      min: 1,
                      onValid: (n) => s.maxFailedBeforeAlarm = n,
                    ),
                  const Divider(),
                  _toggle(
                    label: 'App disconnect alarm',
                    hint: 'Rings if Android switches off BSAT\'s '
                        'accessibility service, which Advanced USSD needs.',
                    value: s.disconnectAlarm,
                    onChanged: (v) => _update((s) => s.disconnectAlarm = v),
                  ),
                  const Divider(),
                  _toggle(
                    label: 'LAN disconnect alarm',
                    hint: 'Rings, and texts the admin, when this phone cannot '
                        'reach a LAN-paired phone (Wi-Fi down, a different '
                        'network, or BSAT closed there). It must miss twice '
                        'in a row before it rings.',
                    value: s.lanDisconnectAlarm,
                    onChanged: (v) => _update((s) => s.lanDisconnectAlarm = v),
                  ),
                  if (s.lanDisconnectAlarm)
                    _numberField(
                      controller: _lanEvery,
                      label: 'Check every (minutes)',
                      min: 1,
                      onValid: (n) => s.lanIntervalMinutes = n,
                    ),
                  const Divider(),
                  _toggle(
                    label: 'Monitor airtime',
                    hint: 'Dials *144# when no transaction is running and '
                        'alarms when a SIM\'s airtime falls low.',
                    value: s.monitorAirtime,
                    onChanged: (v) => _update((s) => s.monitorAirtime = v),
                  ),
                  if (s.monitorAirtime) ...[
                    _choiceRow<AirtimeSims>(
                      label: 'SIM to check',
                      value: s.airtimeSims,
                      options: const {
                        AirtimeSims.sim1: 'SIM 1',
                        AirtimeSims.sim2: 'SIM 2',
                        AirtimeSims.both: 'Both',
                      },
                      onChanged: (v) => _update((s) => s.airtimeSims = v),
                    ),
                    _pair(
                      _numberField(
                        controller: _minAirtime,
                        label: 'Min airtime (Ksh)',
                        min: 0,
                        padded: false,
                        onValid: (n) => s.minAirtimeKsh = n,
                      ),
                      _numberField(
                        controller: _airtimeEvery,
                        label: 'Check every (min)',
                        min: 5,
                        padded: false,
                        onValid: (n) => s.airtimeIntervalMinutes = n,
                      ),
                    ),
                    _airtimeReadings(s),
                  ],
                  const Divider(),
                  _toggle(
                    label: 'Subscription end reminder',
                    hint: 'Rings, and texts the admin, before your daily, '
                        '5-day or monthly plan ends (at the time you bought '
                        'it).',
                    value: s.remindPlanEnd,
                    onChanged: (v) => _update((s) => s.remindPlanEnd = v),
                  ),
                  if (s.remindPlanEnd)
                    _choiceRow<int>(
                      label: 'Remind me before the end',
                      value: _leadOptions.containsKey(s.planEndLeadMinutes)
                          ? s.planEndLeadMinutes
                          : 30,
                      options: _leadOptions,
                      onChanged: (v) =>
                          _update((s) => s.planEndLeadMinutes = v),
                    ),
                  const Divider(),
                  _toggle(
                    label: 'Monitor tokens and time',
                    hint: 'Alarms when your daily, weekly or monthly plan has '
                        'less than the min time left and your tokens are '
                        'below the min, or when there is no plan and tokens '
                        'run low.',
                    value: s.monitorUnits,
                    onChanged: (v) => _update((s) => s.monitorUnits = v),
                  ),
                  if (s.monitorUnits)
                    _pair(
                      _numberField(
                        controller: _minTokens,
                        label: 'Min tokens',
                        min: 0,
                        padded: false,
                        onValid: (n) => s.minTokens = n,
                      ),
                      _decimalField(
                        controller: _minHours,
                        label: 'Min time (hours)',
                        onValid: (h) => s.minHours = h,
                      ),
                    ),
                  if (s.monitorUnits)
                    _toggle(
                      label: 'Warn when almost ending',
                      hint: 'A quiet notice, and an SMS to the admin, before '
                          'the alarm: when there is no plan and the tokens '
                          'reach this level.',
                      value: s.warnAlmostEnding,
                      onChanged: (v) =>
                          _update((s) => s.warnAlmostEnding = v),
                    ),
                  if (s.monitorUnits && s.warnAlmostEnding)
                    _numberField(
                      controller: _warnTokens,
                      label: 'Warn at tokens',
                      min: 0,
                      onValid: (n) => s.warnTokens = n,
                    ),
                ]),
                _sectionTitle('Alarm actions', Icons.alarm),
                _group([
                  _toggle(
                    label: 'Play tone',
                    value: s.playTone,
                    onChanged: (v) => _update((s) => s.playTone = v),
                  ),
                  if (s.playTone) ...[
                    _choiceRow<AlarmTone>(
                      label: 'Sound',
                      value: s.tone,
                      options: const {
                        AlarmTone.alarm: 'Alarm tone',
                        AlarmTone.ringtone: 'Ringtone',
                      },
                      onChanged: (v) => _update((s) => s.tone = v),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                      child: Text(
                        'Alarm volume: ${(s.volume * 100).round()}%',
                        style: Theme.of(context).textTheme.labelMedium,
                      ),
                    ),
                    Slider(
                      value: s.volume,
                      divisions: 20,
                      label: '${(s.volume * 100).round()}%',
                      onChanged: (v) =>
                          _update((s) => s.volume = v, debounce: true),
                    ),
                  ],
                  const Divider(),
                  _toggle(
                    label: 'Vibrate',
                    value: s.vibrate,
                    onChanged: (v) => _update((s) => s.vibrate = v),
                  ),
                  const Divider(),
                  _toggle(
                    label: 'Wake screen & show pulse dialog',
                    hint: 'Turns the screen on and opens BSAT with the '
                        'alarm, even on the lock screen.',
                    value: s.wakeScreen,
                    onChanged: (v) => _update((s) => s.wakeScreen = v),
                  ),
                  if (s.wakeScreen && !_canFullScreen)
                    _warning(
                      'Android has not allowed BSAT to open over the lock '
                      'screen. The screen still turns on.',
                      action: 'Allow',
                      onAction: BsatAlarm.openFullScreenSettings,
                    ),
                  const Divider(),
                  _toggle(
                    label: 'Call admin phone',
                    hint: 'Calls the admin when an alarm rings. USSD waits '
                        'while the call lasts.',
                    value: s.callAdmin,
                    onChanged: (v) => _update((s) => s.callAdmin = v),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                    child: SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        icon: const Icon(Icons.notifications_active_outlined),
                        label: const Text('Test alarm'),
                        onPressed: () async {
                          await AppAlertService.saveSettings(s);
                          await AppAlertService.instance.test(s);
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text(
                                  'Ringing with these settings. The admin is '
                                  'not texted or called for a test.'),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ]),
              ],
            ),
    );
  }

  /// The admin number is saved only with its Save button (or the keyboard's
  /// done key), after it is checked: alarms text and call this number.
  Widget _adminPhoneField(AppAlertSettings s) {
    final typed = _adminPhone.text.trim();
    final dirty = typed != s.adminPhone;
    final String? error;
    if (_adminPhoneError != null) {
      error = _adminPhoneError;
    } else if (!dirty && _needsAdminPhone(s)) {
      error = 'Needed for the SMS and call alerts you switched on';
    } else {
      error = null;
    }
    return _field(
      controller: _adminPhone,
      label: 'Admin phone number',
      hint: 'e.g. 0712345678',
      keyboardType: TextInputType.phone,
      helper: dirty
          ? 'Not saved yet: tap ✓ to save'
          : (s.hasAdminPhone ? 'Saved' : null),
      errorText: error,
      onChanged: (_) => setState(() => _adminPhoneError = null),
      onSubmitted: (_) => _saveAdminPhone(),
      trailing: IconButton(
        tooltip: 'Save number',
        icon: Icon(
          dirty ? Icons.check_circle : Icons.check_circle_outline,
          color: dirty ? kPrimaryColor : Theme.of(context).hintColor,
        ),
        onPressed: dirty ? _saveAdminPhone : null,
      ),
    );
  }

  String? _adminPhoneError;

  Future<void> _saveAdminPhone() async {
    final typed = _adminPhone.text.trim();
    String saved = '';
    if (typed.isNotEmpty) {
      final nine = normalizeKenyanMobileNumber(typed);
      if (nine == null) {
        setState(() => _adminPhoneError =
            'Enter a Kenyan mobile number, e.g. 0712345678');
        return;
      }
      saved = '0$nine';
    }
    _adminPhone.text = saved;
    _adminPhoneError = null;
    _update((s) => s.adminPhone = saved);
    FocusScope.of(context).unfocus();
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(saved.isEmpty
          ? 'Admin number removed'
          : 'Admin number $saved saved'),
    ));
  }

  bool _needsAdminPhone(AppAlertSettings s) =>
      !s.hasAdminPhone &&
      ((s.smsEnabled && (s.notifyAlreadyRecommended || s.anyMonitorOn)) ||
          s.callAdmin);

  Widget _airtimeReadings(AppAlertSettings s) {
    final lines = [
      for (final slot in s.airtimeSlots)
        if (_airtime[slot] case final r?)
          'SIM ${slot + 1}: Ksh ${r.ksh} at '
              '${r.at.hour.toString().padLeft(2, '0')}:'
              '${r.at.minute.toString().padLeft(2, '0')}',
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: Text(
        lines.isEmpty ? 'Not checked yet' : 'Last check: ${lines.join(' · ')}',
        style: TextStyle(fontSize: 12, color: Theme.of(context).hintColor),
      ),
    );
  }

  // --- Building blocks, in the style of the main Settings page ---------

  Widget _sectionTitle(String title, IconData icon) {
    final color = Theme.of(context).hintColor;
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 8, top: 24),
      child: Row(
        children: [
          Icon(icon, size: 15, color: color),
          const SizedBox(width: 6),
          Text(
            title.toUpperCase(),
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w800,
              letterSpacing: 1.1,
              color: color,
            ),
          ),
        ],
      ),
    );
  }

  Widget _group(List<Widget> children) {
    return Container(
      decoration: surfaceDecoration(context),
      clipBehavior: Clip.antiAlias,
      child: Material(
        type: MaterialType.transparency,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
    );
  }

  Widget _toggle({
    required String label,
    required bool value,
    required ValueChanged<bool> onChanged,
    String? hint,
  }) {
    return ListTile(
      title: Text(label,
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
      subtitle: hint == null
          ? null
          : Text(hint,
              style:
                  TextStyle(fontSize: 12, color: Theme.of(context).hintColor)),
      onTap: () => onChanged(!value),
      trailing: Switch(value: value, onChanged: onChanged),
    );
  }

  Widget _choiceRow<T>({
    required String label,
    required T value,
    required Map<T, String> options,
    required ValueChanged<T> onChanged,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label,
              style: TextStyle(
                  fontSize: 12, color: Theme.of(context).hintColor)),
          const SizedBox(height: 6),
          SizedBox(
            width: double.infinity,
            child: SegmentedButton<T>(
              showSelectedIcon: false,
              segments: [
                for (final e in options.entries)
                  ButtonSegment(value: e.key, label: Text(e.value)),
              ],
              selected: {value},
              onSelectionChanged: (set) => onChanged(set.first),
            ),
          ),
        ],
      ),
    );
  }

  Widget _field({
    required TextEditingController controller,
    required String label,
    required ValueChanged<String> onChanged,
    ValueChanged<String>? onSubmitted,
    String? hint,
    String? helper,
    String? errorText,
    int maxLines = 1,
    TextInputType? keyboardType,
    List<TextInputFormatter>? inputFormatters,
    Widget? trailing,
    bool padded = true,
  }) {
    final field = TextField(
      controller: controller,
      keyboardType: keyboardType,
      inputFormatters: inputFormatters,
      maxLines: maxLines,
      onChanged: onChanged,
      onSubmitted: onSubmitted,
      textInputAction: onSubmitted == null ? null : TextInputAction.done,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        helperText: helper,
        helperMaxLines: 2,
        errorText: errorText,
        errorMaxLines: 2,
        border: const OutlineInputBorder(),
        isDense: true,
        suffixIcon: trailing,
      ),
    );
    return padded
        ? Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8), child: field)
        : field;
  }

  Widget _numberField({
    required TextEditingController controller,
    required String label,
    required int min,
    required void Function(int) onValid,
    bool padded = true,
  }) {
    final n = int.tryParse(controller.text.trim());
    if (n == null || n < min) _invalid.add('"$label"');
    return _field(
      controller: controller,
      label: label,
      padded: padded,
      keyboardType: TextInputType.number,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      errorText: n == null || n < min ? 'At least $min' : null,
      onChanged: (v) {
        final n = int.tryParse(v.trim());
        if (n == null || n < min) {
          setState(() {}); // show the error; keep the saved value
          return;
        }
        _update((_) => onValid(n), debounce: true);
      },
    );
  }

  Widget _decimalField({
    required TextEditingController controller,
    required String label,
    required void Function(double) onValid,
  }) {
    final h = double.tryParse(controller.text.trim());
    if (h == null) _invalid.add('"$label"');
    return _field(
      controller: controller,
      label: label,
      padded: false,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      inputFormatters: [
        FilteringTextInputFormatter.allow(RegExp(r'^\d*\.?\d*')),
      ],
      errorText: h == null ? 'A number of hours' : null,
      onChanged: (v) {
        final h = double.tryParse(v.trim());
        if (h == null) {
          setState(() {});
          return;
        }
        _update((_) => onValid(h), debounce: true);
      },
    );
  }

  Widget _pair(Widget a, Widget b) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(child: a),
          const SizedBox(width: 12),
          Expanded(child: b),
        ],
      ),
    );
  }

  Widget _warning(String text,
      {required String action, required VoidCallback onAction}) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: Row(
        children: [
          const Icon(Icons.info_outline, size: 18, color: kWarningColor),
          const SizedBox(width: 8),
          Expanded(
              child: Text(text,
                  style: const TextStyle(fontSize: 12, color: kWarningColor))),
          TextButton(onPressed: onAction, child: Text(action)),
        ],
      ),
    );
  }
}
