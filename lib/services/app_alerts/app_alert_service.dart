import 'dart:async';
import 'dart:convert';

import 'package:another_telephony/telephony.dart';
import 'package:bsat_alarm/bsat_alarm.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../screens/messaging/whatsapp.dart'
    show WhatsappSendResult, whatsappService;
import '../../utils/constants.dart';
import '../../utils/forwarding_mode.dart' show normalizeKenyanMobileNumber;
import '../lan/lan_forwarding_service.dart' show LanReachability;
import '../lan/lan_peer_store.dart';
import '../lan_forwarding_transport.dart';
import '../payments.dart';
import '../phone_service.dart';
import '../shared_preferences_service.dart';
import '../sqlite_service.dart';
import 'admin_alert_relay.dart';
import 'app_alert_settings.dart';

export 'app_alert_settings.dart';

/// One alert raised to the operator.
class AppAlert {
  final String kind;
  final String title;
  final String body;
  final int atMs;

  const AppAlert({
    required this.kind,
    required this.title,
    required this.body,
    required this.atMs,
  });

  Map<String, dynamic> toJson() =>
      {'kind': kind, 'title': title, 'body': body, 'atMs': atMs};

  static AppAlert? decode(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final j = jsonDecode(raw);
      if (j is! Map) return null;
      return AppAlert(
        kind: '${j['kind'] ?? ''}',
        title: '${j['title'] ?? ''}',
        body: '${j['body'] ?? ''}',
        atMs: (j['atMs'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      return null;
    }
  }
}

/// A SIM as the alert checks see it.
class AlertSim {
  final int slot;
  final int subscriptionId;
  const AlertSim(this.slot, this.subscriptionId);
}

/// Everything the alerts touch outside Dart, so the rules can be tested.
abstract class AppAlertDevice {
  Future<void> ring(AppAlert alert, AppAlertSettings settings,
      {required bool loud});
  Future<void> stopRinging();
  Future<bool> isAccessibilityEnabled();
  Future<List<SimSignal>> signalLevels();
  Future<List<AlertSim>> sims();

  /// The raw *144# reply on [subscriptionId], or null if the dial failed.
  Future<String?> dialAirtimeBalance(int subscriptionId);

  /// No USSD session running and no transaction in the last two minutes.
  Future<bool> isPhoneIdle();
  Future<bool> sendSms(String to, String message, int simSlot);

  /// Sends [message] to [to] (07...) with BSAT's WhatsApp; true once sent.
  Future<bool> sendWhatsapp(String to, String message);

  /// Hands [message] to the paired phone [deviceName], which sends it to
  /// [adminPhone] (empty: its own admin). True once it was accepted.
  Future<bool> relayToDevice(
      String deviceName, String adminPhone, String message);
  Future<bool> placeCall(String number);
  Future<int> deliveryTokens();

  /// When the current subscription ends (ms since epoch); 0 without one.
  Future<int> subscriptionEndsAtMs();
  Future<String?> offerName(int offerId);
  Future<String> deviceName();

  /// Names of the trusted LAN-paired phones.
  Future<List<String>> lanPeers();

  /// Whether [deviceName] answers over the LAN; null when it cannot be told
  /// (LAN not set up on this phone, or the app's LAN service not running).
  Future<bool?> canReachLanPeer(String deviceName);
}

/// BSAT's app alerts (Settings → App Alert Notifications):
/// - texts the admin when a customer was already recommended,
/// - rings when transactions keep failing, the accessibility service is
///   switched off, SIM airtime or delivery units run low,
/// - pops up when a SIM's signal is weak or fair.
///
/// Transaction results come from [reportTransactionResult]; the timed checks
/// run from [tick], which the background service calls every 20 seconds.
/// Nothing here ever throws into its caller: an alert must not break a
/// transaction or the background service.
class AppAlertService {
  AppAlertService({AppAlertDevice? device, DateTime Function()? clock})
      : _device = device ?? PlatformAppAlertDevice(),
        _now = clock ?? DateTime.now;

  static final AppAlertService instance = AppAlertService();

  final AppAlertDevice _device;
  final DateTime Function() _now;

  /// One alarm of a kind at most this often, however often its cause repeats.
  static const cooldown = Duration(minutes: 10);
  static const _unitsCheckEvery = Duration(minutes: 5);
  static const _planEndCheckEvery = Duration(minutes: 1);

  static const kFailed = 'failed';
  static const kDisconnected = 'disconnected';
  static const kAirtime = 'airtime';
  static const kTokens = 'tokens';
  static const kTime = 'time';
  static const kPlanEnd = 'plan_end';
  static const kTokensSoon = 'tokens_soon';
  static const kLanPrefix = 'lan_down:';
  static const kNetwork = 'network';
  static const kTest = 'test';

  static const _failedStreakKey = 'app_alert_failed_streak';
  static const _ringingKindKey = 'app_alert_ringing_kind';

  /// While a LAN-paired phone is down, how often it is checked, so its alarm
  /// stops soon after it is back.
  static const _lanCheckWhileDown = Duration(seconds: 30);
  static const _latchedKey = 'app_alert_latched';
  static const _lastRaisedPrefix = 'app_alert_last_raised_';
  static const _lastNetworkCheckKey = 'app_alert_last_network_check';
  static const _lastAirtimeCheckKey = 'app_alert_last_airtime_check';
  static const _lastUnitsCheckKey = 'app_alert_last_units_check';
  static const _lastPlanEndCheckKey = 'app_alert_last_plan_end_check';
  static const _lastLanCheckKey = 'app_alert_last_lan_check';
  static const _lanMissesPrefix = 'app_alert_lan_misses_';

  /// Missed checks in a row before a phone counts as disconnected: one miss
  /// may be Wi-Fi napping.
  static const lanMissesBeforeAlarm = 2;
  static const _airtimeReadingPrefix = 'app_alert_airtime_';
  static const activeAlertKey = 'app_alert_active';

  /// Results that count towards "failed in a row".
  static const failureStatuses = {
    TransactionStatuses.error,
    TransactionStatuses.timedOut,
    TransactionStatuses.hasOkoa,
    TransactionStatuses.offerChanged,
  };

  /// Results that end a failing run.
  static const successStatuses = {
    TransactionStatuses.done,
    TransactionStatuses.doneConfirmed,
    TransactionStatuses.successfulPending,
  };

  // --- Settings ----------------------------------------------------------

  static Future<SharedPreferences> _prefs() async {
    final prefs = await SharedPreferences.getInstance();
    // Other isolates (background service, SMS handler) write these too.
    await prefs.reload();
    return prefs;
  }

  static Future<AppAlertSettings> loadSettings() async {
    final prefs = await _prefs();
    return AppAlertSettings.decode(prefs.getString(AppAlertSettings.prefsKey));
  }

  static Future<void> saveSettings(AppAlertSettings settings) async {
    final prefs = await _prefs();
    await prefs.setString(AppAlertSettings.prefsKey, settings.encode());
  }

  // --- Pure rules (tested directly) ----------------------------------------

  /// Fills `@name`, `@phone`, `@offer`, `@amount` and `@time` in an admin
  /// message. Without a name, `@name` is dropped with its space.
  static String fillTemplate(
    String template, {
    String name = '',
    required String phone,
    required String offer,
    required int amount,
    required DateTime time,
  }) {
    final hh = time.hour.toString().padLeft(2, '0');
    final mm = time.minute.toString().padLeft(2, '0');
    final who = name.trim();
    var filled = template;
    if (who.isEmpty) {
      filled = filled
          .replaceAll(RegExp(r' ?@name ?'), ' ')
          .replaceAll(RegExp(r'^ | $'), '');
    }
    return filled
        .replaceAll('@name', who)
        .replaceAll('@phone', phone)
        .replaceAll('@offer', offer)
        .replaceAll('@amount', '$amount')
        .replaceAll('@time', '$hh:$mm');
  }

  /// The customer's name from a transaction's `source`, which holds the name
  /// from the M-PESA SMS, or how the sale started ("manual", "scheduled").
  static String customerName(String? source) {
    final s = (source ?? '').trim();
    const notNames = {'manual', 'scheduled', 'unknown', 'null'};
    return notNames.contains(s.toLowerCase()) ? '' : s;
  }

  /// The failing-run count after [status], and whether it reached [max].
  /// Results that are neither failure nor success leave the count alone.
  static ({int streak, bool alarm}) nextFailedStreak(
      int current, String status, int max) {
    if (successStatuses.contains(status)) return (streak: 0, alarm: false);
    if (!failureStatuses.contains(status)) {
      return (streak: current, alarm: false);
    }
    final next = current + 1;
    return next >= max
        ? (streak: 0, alarm: true)
        : (streak: next, alarm: false);
  }

  /// The airtime in a *144# reply, in whole shillings; null if none is found.
  static int? parseAirtime(String reply) {
    final match = RegExp(
      r'(?:ksh\.?\s*([\d,]+(?:\.\d+)?))|(?:([\d,]+(?:\.\d+)?)\s*ksh)',
      caseSensitive: false,
    ).firstMatch(reply);
    final value = match?.group(1) ?? match?.group(2);
    if (value == null) return null;
    return double.tryParse(value.replaceAll(',', ''))?.truncate();
  }

  /// "Weak" or "Fair" for signal bars that deserve a pop-up, else null.
  static String? weakSignalLabel(int level) => switch (level) {
        0 => 'No signal',
        1 => 'Weak',
        2 => 'Fair',
        _ => null,
      };

  static bool isDue(int? lastMs, Duration every, int nowMs) =>
      lastMs == null || nowMs - lastMs >= every.inMilliseconds;

  static String formatHours(double hours) {
    final totalMinutes = (hours * 60).round();
    final h = totalMinutes ~/ 60;
    final m = totalMinutes % 60;
    if (h == 0) return '${m}m';
    return m == 0 ? '${h}h' : '${h}h ${m}m';
  }

  // --- Transaction results -------------------------------------------------

  /// Called once a USSD attempt has its result. Not awaited by callers.
  Future<void> reportTransactionResult({
    required String? status,
    required int number,
    required int amount,
    int? offerId,
    String? offerName,
    String? customerName,
    bool alertAdmin = true,
  }) async {
    if (status == null) return;
    try {
      final settings = await loadSettings();

      if (alertAdmin &&
          status == TransactionStatuses.secondAttempt &&
          settings.notifyAlreadyRecommended) {
        var offer = (offerName ?? '').trim();
        if (offer.isEmpty && offerId != null) {
          offer = (await _device.offerName(offerId) ?? '').trim();
        }
        if (offer.isEmpty) offer = 'the Ksh $amount offer';
        await _smsAdmin(
          settings,
          fillTemplate(
            settings.alreadyRecommendedMessage,
            name: AppAlertService.customerName(customerName),
            phone: '0$number',
            offer: offer,
            amount: amount,
            time: _now(),
          ),
        );
      }

      // Each failed category counts on its own; any success ends them all.
      if (settings.monitorFailed) {
        final prefs = await _prefs();
        if (successStatuses.contains(status)) {
          for (final category in failureStatuses) {
            await prefs.remove(_failedStreakKeyFor(category));
          }
        } else if (settings.failedOn.contains(status)) {
          final key = _failedStreakKeyFor(status);
          final max = settings.maxFor(status);
          final next = nextFailedStreak(prefs.getInt(key) ?? 0, status, max);
          await prefs.setInt(key, next.streak);
          if (next.alarm) {
            final label = AppAlertSettings.failedCategories[status] ?? status;
            await _raise(
              settings,
              AppAlert(
                kind: failedKind(status),
                title: 'Transactions failing: $label',
                body: '$max transactions in a row ${_statusLabel(status)}. '
                    'Last: Ksh $amount to 0$number.',
                atMs: _now().millisecondsSinceEpoch,
              ),
            );
          }
        }
      }
    } catch (e, st) {
      debugPrint('AppAlert: transaction result not checked: $e\n$st');
    }
  }

  static String _statusLabel(String status) => switch (status) {
        TransactionStatuses.timedOut => 'timed out',
        TransactionStatuses.hasOkoa => 'had Okoa or a bundle failure',
        TransactionStatuses.offerChanged => 'found the USSD menu changed',
        _ => 'ended in an error',
      };

  /// The alarm kind for a failed category: each has its own cooldown.
  static String failedKind(String status) => '$kFailed:$status';

  static String _failedStreakKeyFor(String status) =>
      '$_failedStreakKey:$status';

  /// Called once a My Replies reply was sent to a customer: texts the admin
  /// when [status]'s category is switched on. Not awaited by callers.
  Future<void> reportCustomerReply({
    required String status,
    required int number,
    required int amount,
    String name = '',
    required String reply,
  }) async {
    try {
      final settings = await loadSettings();
      if (!settings.replyAlertStatuses.contains(status)) return;
      final label = AppAlertSettings.replyCategories[status] ?? status;
      final time = _now();
      final hh = time.hour.toString().padLeft(2, '0');
      final mm = time.minute.toString().padLeft(2, '0');
      final who = [customerName(name), '0$number']
          .where((part) => part.trim().isNotEmpty)
          .join(' ');
      final text = reply.trim();
      final shortReply =
          text.length > 120 ? '${text.substring(0, 117)}...' : text;
      final device = (await _device.deviceName()).trim();
      await _smsAdmin(
        settings,
        '${device.isEmpty ? 'BSAT' : 'BSAT $device'}: $label - $who, '
        'Ksh $amount at $hh:$mm. Reply sent: "$shortReply"',
      );
    } catch (e, st) {
      debugPrint('AppAlert: customer reply not reported: $e\n$st');
    }
  }

  /// Phone A: a paired phone ([from]) asked this one to send [message] to
  /// the admin [adminPhone] (empty: this phone's admin). Sent the way this
  /// phone sends its own admin messages, never relayed again.
  Future<bool> sendForPairedPhone({
    required String from,
    required String adminPhone,
    required String message,
  }) async {
    try {
      final settings = await loadSettings();
      final to = adminPhone.trim().isNotEmpty
          ? adminPhone.trim()
          : settings.adminPhone.trim();
      if (to.isEmpty || message.trim().isEmpty) {
        debugPrint('AppAlert: $from asked to message the admin, but there is '
            'no admin number');
        return false;
      }
      debugPrint('AppAlert: sending an admin message for $from');
      return await _deliver(settings, to, message, allowRelay: false);
    } catch (e) {
      debugPrint('AppAlert: admin message for $from failed: $e');
      return false;
    }
  }

  // --- Timed checks --------------------------------------------------------

  /// Runs the checks that are due. Called by the background service.
  Future<void> tick() async {
    try {
      final settings = await loadSettings();
      if (!settings.anyMonitorOn) return;
      final prefs = await _prefs();
      final nowMs = _now().millisecondsSinceEpoch;

      if (settings.disconnectAlarm) await _checkDisconnect(settings, prefs);

      if (settings.monitorUnits &&
          isDue(prefs.getInt(_lastUnitsCheckKey), _unitsCheckEvery, nowMs)) {
        await prefs.setInt(_lastUnitsCheckKey, nowMs);
        await _checkUnits(settings, prefs);
      }

      // Every minute, so a reminder 10 minutes before the end is on time.
      if (settings.remindPlanEnd &&
          isDue(
              prefs.getInt(_lastPlanEndCheckKey), _planEndCheckEvery, nowMs)) {
        await prefs.setInt(_lastPlanEndCheckKey, nowMs);
        await _checkPlanEnd(settings, prefs);
      }

      // A phone that does not answer takes up to a minute to give up on, so
      // this runs on its own and the tick goes on.
      final anyLanDown = (prefs.getStringList(_latchedKey) ?? const [])
          .any((k) => k.startsWith(kLanPrefix));
      if (settings.lanDisconnectAlarm &&
          !_lanCheckRunning &&
          isDue(
              prefs.getInt(_lastLanCheckKey),
              anyLanDown
                  ? _lanCheckWhileDown
                  : Duration(minutes: settings.lanIntervalMinutes),
              nowMs)) {
        await prefs.setInt(_lastLanCheckKey, nowMs);
        _lanCheck = _checkLan(settings, prefs);
      }

      if (settings.networkPopup &&
          isDue(prefs.getInt(_lastNetworkCheckKey),
              Duration(minutes: settings.networkIntervalMinutes), nowMs)) {
        await prefs.setInt(_lastNetworkCheckKey, nowMs);
        await _checkNetwork(settings);
      }

      if (settings.monitorAirtime &&
          isDue(prefs.getInt(_lastAirtimeCheckKey),
              Duration(minutes: settings.airtimeIntervalMinutes), nowMs) &&
          await _device.isPhoneIdle()) {
        await prefs.setInt(_lastAirtimeCheckKey, nowMs);
        await _checkAirtime(settings, prefs);
      }
    } catch (e, st) {
      debugPrint('AppAlert: checks failed: $e\n$st');
    }
  }

  bool _lanCheckRunning = false;
  Future<void>? _lanCheck;

  /// The LAN check [tick] started last, for tests.
  @visibleForTesting
  Future<void> get lanCheckDone => _lanCheck ?? Future.value();

  Future<void> _checkLan(
      AppAlertSettings settings, SharedPreferences prefs) async {
    _lanCheckRunning = true;
    try {
      final own = (await _device.deviceName()).trim();
      final from = own.isEmpty ? 'This phone' : own;
      for (final peer in await _device.lanPeers()) {
        final reached = await _device.canReachLanPeer(peer);
        if (reached == null) {
          debugPrint('AppAlert: LAN to $peer cannot be checked now');
          continue;
        }
        final missesKey = '$_lanMissesPrefix$peer';
        final misses = reached ? 0 : (prefs.getInt(missesKey) ?? 0) + 1;
        await prefs.setInt(missesKey, misses);
        debugPrint(
            'AppAlert: LAN to $peer ${reached ? 'ok' : 'missed $misses'}');
        final key = '$kLanPrefix$peer';
        final wasDown = _isLatched(prefs, key);
        await _latched(
          prefs,
          key,
          problem: misses >= lanMissesBeforeAlarm,
          onProblem: () => _raise(
            settings,
            AppAlert(
              kind: key,
              title: 'LAN disconnected from $peer',
              body: '$from cannot reach $peer over the LAN. Transactions '
                  'forwarded over LAN will not go through. Check that both '
                  'phones are on the same Wi-Fi and BSAT is open on $peer.',
              atMs: _now().millisecondsSinceEpoch,
            ),
            ignoreCooldown: true,
          ),
        );
        if (wasDown && reached) {
          // Back: its alarm is no longer needed.
          await _stopAlarmOf(prefs, key);
          await _notify(
            settings,
            AppAlert(
              kind: '${key}_back',
              title: 'LAN back with $peer',
              body: '$from can reach $peer over the LAN again.',
              atMs: _now().millisecondsSinceEpoch,
            ),
          );
        }
      }
    } catch (e, st) {
      debugPrint('AppAlert: LAN check failed: $e\n$st');
    } finally {
      _lanCheckRunning = false;
    }
  }

  /// Stops the alarm and closes its pulse dialog if [kind] is what rings.
  Future<void> _stopAlarmOf(SharedPreferences prefs, String kind) async {
    final ringing = prefs.getString(_ringingKindKey);
    final active = AppAlert.decode(prefs.getString(activeAlertKey));
    if (ringing != kind && active?.kind != kind) return;
    debugPrint('AppAlert: $kind cleared, stopping its alarm');
    if (ringing == kind) {
      await _safely('stop', _device.stopRinging);
      await prefs.remove(_ringingKindKey);
    }
    if (active?.kind == kind) await prefs.remove(activeAlertKey);
  }

  bool _isLatched(SharedPreferences prefs, String key) =>
      (prefs.getStringList(_latchedKey) ?? const []).contains(key);

  Future<void> _checkDisconnect(
      AppAlertSettings settings, SharedPreferences prefs) async {
    final on = await _device.isAccessibilityEnabled();
    await _latched(
      prefs,
      kDisconnected,
      problem: !on,
      onProblem: () => _raise(
        settings,
        AppAlert(
          kind: kDisconnected,
          title: 'BSAT accessibility is off',
          body: 'Android switched off BSAT\'s accessibility service. Advanced '
              'USSD offers cannot run until you switch it back on.',
          atMs: _now().millisecondsSinceEpoch,
        ),
      ),
    );
  }

  Future<void> _checkUnits(
      AppAlertSettings settings, SharedPreferences prefs) async {
    final now = _now();
    final endsAt = await _device.subscriptionEndsAtMs();
    final hoursLeft = (endsAt - now.millisecondsSinceEpoch) / 3600000;
    final subscribed = hoursLeft > 0;
    final tokens = await _device.deliveryTokens();
    final tokensLow = tokens <= 0 || tokens < settings.minTokens;

    // An ending subscription matters only if the tokens cannot carry on.
    await _latched(
      prefs,
      kTime,
      problem: subscribed && hoursLeft < settings.minHours && tokensLow,
      onProblem: () {
        final end = DateTime.fromMillisecondsSinceEpoch(endsAt);
        final at = '${end.hour.toString().padLeft(2, '0')}:'
            '${end.minute.toString().padLeft(2, '0')}';
        return _raise(
          settings,
          AppAlert(
            kind: kTime,
            title: 'Subscription ending soon',
            body: 'Your BSAT subscription ends in ${formatHours(hoursLeft)} '
                '(at $at). Renew it or buy tokens to keep transactions going.',
            atMs: now.millisecondsSinceEpoch,
          ),
        );
      },
    );

    if (settings.warnAlmostEnding) {
      await _checkAlmostEnding(settings, prefs,
          subscribed: subscribed, tokens: tokens);
    }

    // Tokens are only spent without a subscription, so only then are they low.
    await _latched(
      prefs,
      kTokens,
      problem: !subscribed && tokensLow,
      onProblem: () => _raise(
        settings,
        AppAlert(
          kind: kTokens,
          title: tokens <= 0 ? 'Out of delivery tokens' : 'Tokens running low',
          body: tokens <= 0
              ? 'BSAT has no subscription and no delivery tokens left. '
                  'Transactions will not run until you top up.'
              : 'Only $tokens delivery tokens left and no active '
                  'subscription. Top up before they run out.',
          atMs: now.millisecondsSinceEpoch,
        ),
      ),
    );
  }

  /// Ring [AppAlertSettings.planEndLeadMinutes] before the daily, 5-day or
  /// monthly plan ends, at the time of day it was bought. Once per plan: a
  /// renewal moves the end out of range, which re-arms it.
  Future<void> _checkPlanEnd(
      AppAlertSettings settings, SharedPreferences prefs) async {
    final now = _now();
    final endsAt = await _device.subscriptionEndsAtMs();
    final msLeft = endsAt - now.millisecondsSinceEpoch;
    final lead = Duration(minutes: settings.planEndLeadMinutes);
    await _latched(
      prefs,
      kPlanEnd,
      problem: msLeft > 0 && msLeft <= lead.inMilliseconds,
      onProblem: () {
        final end = DateTime.fromMillisecondsSinceEpoch(endsAt);
        final at = '${end.hour.toString().padLeft(2, '0')}:'
            '${end.minute.toString().padLeft(2, '0')}';
        return _raise(
          settings,
          AppAlert(
            kind: kPlanEnd,
            title: 'Subscription ends in ${formatHours(msLeft / 3600000)}',
            body: 'Your BSAT subscription ends at $at. Renew it now to keep '
                'transactions going.',
            atMs: now.millisecondsSinceEpoch,
          ),
          ignoreCooldown: true,
        );
      },
    );
  }

  /// The quiet notice before the tokens alarm: no plan and fewer than
  /// [AppAlertSettings.warnTokens] tokens. Once the minimum is reached the
  /// alarm takes over.
  Future<void> _checkAlmostEnding(
    AppAlertSettings settings,
    SharedPreferences prefs, {
    required bool subscribed,
    required int tokens,
  }) async {
    final now = _now();
    final fewTokens = tokens < settings.warnTokens;
    final tokensSoon =
        !subscribed && fewTokens && tokens > 0 && tokens >= settings.minTokens;
    await _latched(
      prefs,
      kTokensSoon,
      problem: tokensSoon,
      onProblem: () => _notify(
        settings,
        AppAlert(
          kind: kTokensSoon,
          title: 'Tokens almost finished',
          body: '$tokens delivery tokens left and no active plan. Buy tokens '
              'or a plan before they run out.',
          atMs: now.millisecondsSinceEpoch,
        ),
      ),
    );
  }

  /// A notice, not an alarm: shown quietly and texted to the admin.
  Future<void> _notify(AppAlertSettings settings, AppAlert alert) async {
    debugPrint('AppAlert: notice ${alert.kind}: ${alert.title}');
    await _safely('notice', () => _device.ring(alert, settings, loud: false));
    final device = (await _device.deviceName()).trim();
    await _smsAdmin(
      settings,
      '${device.isEmpty ? 'BSAT' : 'BSAT $device'}: ${alert.title}. '
      '${alert.body}',
    );
  }

  Future<void> _checkNetwork(AppAlertSettings settings) async {
    final levels = await _device.signalLevels();
    debugPrint('AppAlert: signal ${[
      for (final sim in levels) 'SIM ${sim.slot + 1}=${sim.level}/4'
    ].join(', ')}');
    final weak = [
      for (final sim in levels)
        if (weakSignalLabel(sim.level) != null) sim,
    ];
    if (weak.isEmpty) return;
    final lines = [
      for (final sim in weak)
        'SIM ${sim.slot + 1}${sim.carrier.isEmpty ? '' : ' (${sim.carrier})'}: '
            '${weakSignalLabel(sim.level)}',
    ];
    await _device.ring(
      AppAlert(
        kind: kNetwork,
        title: weak.length == 1
            ? '${weakSignalLabel(weak.first.level)} network on SIM ${weak.first.slot + 1}'
            : 'Weak network',
        body: '${lines.join(', ')}. Transactions may fail or time out.',
        atMs: _now().millisecondsSinceEpoch,
      ),
      settings,
      loud: false,
    );
  }

  Future<void> _checkAirtime(
      AppAlertSettings settings, SharedPreferences prefs) async {
    final sims = await _device.sims();
    for (final slot in settings.airtimeSlots) {
      final sim = sims.where((s) => s.slot == slot).firstOrNull;
      if (sim == null) continue;
      final reply = await _device.dialAirtimeBalance(sim.subscriptionId);
      final ksh = reply == null ? null : parseAirtime(reply);
      // A failed dial or an unreadable reply says nothing about the balance.
      if (ksh == null) continue;
      await prefs.setString(
        '$_airtimeReadingPrefix$slot',
        jsonEncode({'ksh': ksh, 'atMs': _now().millisecondsSinceEpoch}),
      );
      await _latched(
        prefs,
        '${kAirtime}_$slot',
        problem: ksh < settings.minAirtimeKsh,
        onProblem: () => _raise(
          settings,
          AppAlert(
            kind: '${kAirtime}_$slot',
            title: 'Low airtime on SIM ${slot + 1}',
            body: 'SIM ${slot + 1} has Ksh $ksh airtime, below your '
                'Ksh ${settings.minAirtimeKsh} minimum. Offers that use '
                'airtime will fail.',
            atMs: _now().millisecondsSinceEpoch,
          ),
        ),
      );
    }
  }

  /// The last airtime reading on SIM [slot], for the settings screen.
  static Future<({int ksh, DateTime at})?> lastAirtimeReading(int slot) async {
    final prefs = await _prefs();
    final raw = prefs.getString('$_airtimeReadingPrefix$slot');
    if (raw == null) return null;
    try {
      final j = jsonDecode(raw) as Map;
      return (
        ksh: (j['ksh'] as num).toInt(),
        at: DateTime.fromMillisecondsSinceEpoch((j['atMs'] as num).toInt()),
      );
    } catch (_) {
      return null;
    }
  }

  /// Raises once when [problem] starts, and again only after it has cleared.
  Future<void> _latched(
    SharedPreferences prefs,
    String key, {
    required bool problem,
    required Future<void> Function() onProblem,
  }) async {
    final latched = (prefs.getStringList(_latchedKey) ?? const []).toSet();
    if (problem == latched.contains(key)) return;
    if (problem) {
      await onProblem();
      latched.add(key);
    } else {
      latched.remove(key);
    }
    await prefs.setStringList(_latchedKey, latched.toList());
  }

  // --- Raising -------------------------------------------------------------

  Future<void> _raise(AppAlertSettings settings, AppAlert alert,
      {bool ignoreCooldown = false}) async {
    final prefs = await _prefs();
    final key = '$_lastRaisedPrefix${alert.kind}';
    if (!ignoreCooldown && !isDue(prefs.getInt(key), cooldown, alert.atMs)) {
      debugPrint('AppAlert: ${alert.kind} in cooldown, not raised again');
      return;
    }
    await prefs.setInt(key, alert.atMs);
    debugPrint('AppAlert: raising ${alert.kind}: ${alert.title}');

    if (settings.wakeScreen) {
      await prefs.setString(activeAlertKey, jsonEncode(alert.toJson()));
    }
    await prefs.setString(_ringingKindKey, alert.kind);
    await _safely('ring', () => _device.ring(alert, settings, loud: true));

    if (alert.kind != kTest) {
      final device = (await _device.deviceName()).trim();
      await _smsAdmin(
        settings,
        '${device.isEmpty ? 'BSAT' : 'BSAT $device'}: ${alert.title}. '
        '${alert.body}',
      );
      if (settings.callAdmin && settings.hasAdminPhone) {
        await _safely(
            'call', () => _device.placeCall(settings.adminPhone.trim()));
      }
    }
  }

  /// Every message to the admin goes through here: the master switch, then
  /// [_deliver]. With a relay phone set the admin number may be left empty:
  /// the relay phone uses its own.
  Future<void> _smsAdmin(AppAlertSettings settings, String message) async {
    if (!settings.smsEnabled) return;
    if (!settings.hasAdminPhone && !settings.relays) return;
    await _deliver(settings, settings.adminPhone.trim(), message);
  }

  /// Through the relay phone if one is set (and takes it), else with this
  /// phone's WhatsApp and/or SMS. A WhatsApp message that cannot be sent goes
  /// by SMS. True once one way worked.
  Future<bool> _deliver(
    AppAlertSettings settings,
    String to,
    String message, {
    bool allowRelay = true,
  }) async {
    if (allowRelay && settings.relays) {
      final relayed = await _attempt(
          'relay',
          () => _device.relayToDevice(
              settings.relayDeviceName.trim(), to, message));
      if (relayed) return true;
      debugPrint('AppAlert: ${settings.relayDeviceName} did not take the '
          'admin message; sending it from this phone');
    }
    if (to.isEmpty) return false;
    var sent = false;
    if (settings.usesWhatsapp) {
      sent =
          await _attempt('whatsapp', () => _device.sendWhatsapp(to, message));
      if (sent && !settings.usesSms) return true;
    }
    if (settings.usesSms || !sent) {
      final bySms = await _attempt(
          'sms', () => _device.sendSms(to, message, settings.smsSimSlot));
      sent = sent || bySms;
    }
    return sent;
  }

  Future<bool> _attempt(String what, Future<bool> Function() action) async {
    try {
      return await action();
    } catch (e) {
      debugPrint('AppAlert: $what failed: $e');
      return false;
    }
  }

  Future<void> _safely(String what, Future<Object?> Function() action) async {
    try {
      await action();
    } catch (e) {
      debugPrint('AppAlert: $what failed: $e');
    }
  }

  /// Rings with the current settings, without texting or calling the admin.
  Future<void> test(AppAlertSettings settings) => _raise(
        settings,
        AppAlert(
          kind: kTest,
          title: 'BSAT test alarm',
          body: 'This is how BSAT will alert you. Tap Stop alarm to end it.',
          atMs: _now().millisecondsSinceEpoch,
        ),
        ignoreCooldown: true,
      );

  // --- The pulse dialog ----------------------------------------------------

  /// The alarm waiting for the operator to see it, if any.
  static Future<AppAlert?> activeAlert() async {
    final prefs = await _prefs();
    return AppAlert.decode(prefs.getString(activeAlertKey));
  }

  /// Stops the ringing and clears the waiting alarm.
  Future<void> dismissActive() async {
    await _safely('stop', _device.stopRinging);
    final prefs = await _prefs();
    await prefs.remove(activeAlertKey);
    await prefs.remove(_ringingKindKey);
  }
}

/// The real phone: the bsat_alarm plugin, Telephony, SQLite and preferences.
class PlatformAppAlertDevice implements AppAlertDevice {
  @override
  Future<void> ring(AppAlert alert, AppAlertSettings settings,
          {required bool loud}) =>
      BsatAlarm.ring(
        title: alert.title,
        body: alert.body,
        loud: loud,
        playTone: settings.playTone,
        tone: settings.tone.name,
        volume: settings.volume,
        vibrate: settings.vibrate,
        wakeScreen: settings.wakeScreen,
      );

  @override
  Future<void> stopRinging() => BsatAlarm.stop();

  @override
  Future<bool> isAccessibilityEnabled() => BsatAlarm.isAccessibilityEnabled();

  @override
  Future<List<SimSignal>> signalLevels() => BsatAlarm.signalLevels();

  @override
  Future<List<AlertSim>> sims() async {
    final list = await Telephony.instance.getSubscriptionList();
    return [
      for (final sim in list)
        if (sim.subscriptionId != null)
          AlertSim(sim.simSlotIndex ?? 0, sim.subscriptionId!),
    ];
  }

  @override
  Future<String?> dialAirtimeBalance(int subscriptionId) async {
    final res = await PhoneService().makeMyRequest('*144#', subscriptionId);
    if (res.length < 2 || res[1] != TransactionStatuses.done) return null;
    return res[0]?.toString();
  }

  @override
  Future<bool> isPhoneIdle() async {
    if (PhoneService.isRunning) return false;
    // Transactions may run in another isolate, whose USSD this one cannot
    // see: a transaction in the last two minutes means the line may be busy.
    final since = DateTime.now()
        .subtract(const Duration(minutes: 2))
        .millisecondsSinceEpoch;
    final recent = await SQLiteService().queryCustom(
      'transactions',
      'timeStamp > ?',
      [since],
      columns: ['id'],
      limit: 1,
    );
    return recent.isEmpty;
  }

  @override
  Future<bool> sendSms(String to, String message, int simSlot) async {
    final sim = (await sims()).where((s) => s.slot == simSlot).firstOrNull;
    await Telephony.instance.sendSms(
      to: to,
      message: message,
      isMultipart: message.length > 160,
      subscriptionId: sim?.subscriptionId ?? -1,
    );
    return true;
  }

  @override
  Future<bool> sendWhatsapp(String to, String message) async {
    final nine = normalizeKenyanMobileNumber(to);
    if (nine == null) return false;
    return await whatsappService.sendReply('254$nine', message) ==
        WhatsappSendResult.sent;
  }

  @override
  Future<bool> relayToDevice(
          String deviceName, String adminPhone, String message) =>
      relayAdminAlert(
          deviceName: deviceName, adminPhone: adminPhone, message: message);

  @override
  Future<bool> placeCall(String number) => BsatAlarm.placeCall(number);

  @override
  Future<int> deliveryTokens() async =>
      await SharedPreferencesService().getDeliveryTokens() ?? 0;

  @override
  Future<int> subscriptionEndsAtMs() async =>
      (await Payment.getHighestTierPayment()).till;

  @override
  Future<String?> offerName(int offerId) async {
    final rows = await SQLiteService().queryCustom(
      'ussdCodes',
      'id = ?',
      [offerId],
      columns: ['offerName'],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first['offerName']?.toString();
  }

  @override
  Future<String> deviceName() async =>
      await SharedPreferencesService().getDeviceName() ?? '';

  @override
  Future<List<String>> lanPeers() async => [
        for (final peer in await LanPeerStore().all())
          if (peer.isTrusted && peer.deviceName.trim().isNotEmpty)
            peer.deviceName,
      ];

  @override
  Future<bool?> canReachLanPeer(String deviceName) async =>
      switch (await LanServiceRegistry.probe(deviceName)) {
        LanReachability.reachable => true,
        LanReachability.unreachable => false,
        _ => null,
      };
}
