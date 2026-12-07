import 'dart:convert';

import '../../utils/constants.dart' show TransactionStatuses;

enum AlarmTone { alarm, ringtone }

/// How messages reach the admin.
enum AdminChannel { sms, whatsapp, both }

/// Which SIM(s) the airtime monitor dials *144# on.
enum AirtimeSims { sim1, sim2, both }

/// What the App Alert Notifications screen sets. Stored as one JSON value so
/// the background service, the SMS handler and the screen read the same thing.
class AppAlertSettings {
  static const prefsKey = 'app_alert_settings';

  static const defaultAlreadyRecommendedMessage = 'BSAT alert: @name @phone '
      'was already recommended @offer (Ksh @amount) at @time.';

  /// The default before `@name`: a saved copy of it becomes the new default.
  static const _previousDefaultMessage =
      'BSAT alert: @phone was already recommended @offer (Ksh @amount) at @time.';

  // Admin communications
  bool notifyAlreadyRecommended;
  String alreadyRecommendedMessage;
  String adminPhone;

  /// Master switch for every message to the admin (SMS or WhatsApp).
  bool smsEnabled;

  /// 0 = SIM 1, 1 = SIM 2.
  int smsSimSlot;

  /// SMS, WhatsApp, or both. A WhatsApp message that cannot be sent goes by
  /// SMS instead.
  AdminChannel adminChannel;

  /// A paired phone (LAN or Online) that sends this phone's admin messages,
  /// for a SIM that cannot send SMS (a notification line). Empty: this phone
  /// sends them itself. If the paired phone cannot be reached, this phone
  /// tries itself.
  String relayDeviceName;

  /// My Replies categories ([TransactionStatuses] values) that also notify
  /// the admin when their reply is sent to a customer. Second Attempt has
  /// its own switch, [notifyAlreadyRecommended].
  Set<String> replyAlertStatuses;

  // Network
  bool networkPopup;
  int networkIntervalMinutes;

  // Alert limits
  /// Failed categories ([failedCategories]) that ring when they happen
  /// [failedMax] times in a row.
  Set<String> failedOn;

  /// How many in a row before the alarm, per failed category.
  Map<String, int> failedMax;
  bool disconnectAlarm;
  bool monitorAirtime;
  AirtimeSims airtimeSims;
  int minAirtimeKsh;
  int airtimeIntervalMinutes;
  bool monitorUnits;
  int minTokens;
  double minHours;

  /// A quiet notice (no alarm) before the tokens reach the minimum, at
  /// [warnTokens] tokens with no plan.
  bool warnAlmostEnding;
  int warnTokens;

  /// Ring [planEndLeadMinutes] before the subscription ends.
  bool remindPlanEnd;
  int planEndLeadMinutes;

  /// Ring when a LAN-paired phone stops answering, checked every
  /// [lanIntervalMinutes].
  bool lanDisconnectAlarm;
  int lanIntervalMinutes;

  // Alarm actions
  bool playTone;
  AlarmTone tone;

  /// 0.0 to 1.0.
  double volume;
  bool vibrate;
  bool wakeScreen;
  bool callAdmin;

  AppAlertSettings({
    this.notifyAlreadyRecommended = false,
    this.alreadyRecommendedMessage = defaultAlreadyRecommendedMessage,
    this.adminPhone = '',
    this.smsEnabled = true,
    this.smsSimSlot = 0,
    this.adminChannel = AdminChannel.sms,
    this.relayDeviceName = '',
    Set<String>? replyAlertStatuses,
    this.networkPopup = false,
    this.networkIntervalMinutes = 30,
    Set<String>? failedOn,
    Map<String, int>? failedMax,
    this.disconnectAlarm = false,
    this.monitorAirtime = false,
    this.airtimeSims = AirtimeSims.sim1,
    this.minAirtimeKsh = 50,
    this.airtimeIntervalMinutes = 30,
    this.monitorUnits = false,
    this.minTokens = 10,
    this.minHours = 6,
    this.warnAlmostEnding = true,
    this.warnTokens = 30,
    this.remindPlanEnd = false,
    this.planEndLeadMinutes = 30,
    this.lanDisconnectAlarm = false,
    this.lanIntervalMinutes = 2,
    this.playTone = true,
    this.tone = AlarmTone.alarm,
    this.volume = 0.8,
    this.vibrate = true,
    this.wakeScreen = true,
    this.callAdmin = false,
  })  : replyAlertStatuses = replyAlertStatuses ?? {},
        failedOn = failedOn ?? {},
        failedMax = failedMax ?? {};

  static const defaultFailedMax = 5;

  /// The failed results that can each be monitored, with their labels.
  static const failedCategories = {
    TransactionStatuses.error: 'Errors',
    TransactionStatuses.timedOut: 'Timed out',
    TransactionStatuses.hasOkoa: 'Okoa',
    TransactionStatuses.offerChanged: 'Menu changed',
  };

  /// My Replies categories that can notify the admin, in My Replies' order,
  /// with their labels. Second Attempt is [notifyAlreadyRecommended].
  static const replyCategories = {
    TransactionStatuses.doneConfirmed: 'Successful (confirmed)',
    TransactionStatuses.successfulPending: 'Successful (pending)',
    TransactionStatuses.done: 'Pending purchase',
    TransactionStatuses.error: 'Safaricom system error',
    TransactionStatuses.unavailableOffer: 'Unavailable offer',
    TransactionStatuses.blacklisted: 'Blacklisted number',
    TransactionStatuses.paused: 'Paused',
    TransactionStatuses.offerChanged: 'Offer changed',
    TransactionStatuses.advancedUssd: 'Advanced',
    TransactionStatuses.hasOkoa: 'Has Okoa',
    TransactionStatuses.timedOut: 'Timed out',
    TransactionStatuses.advancedQueue: 'In queue (Advanced USSD)',
    TransactionStatuses.forwarded: 'Forwarded',
    TransactionStatuses.forwardedPending: 'Forwarded (pending)',
    TransactionStatuses.forwardedConfirmed: 'Forwarded (successful)',
    TransactionStatuses.pataMore: 'Pata More',
    TransactionStatuses.pataTwice: 'Pata Twice',
  };

  bool get monitorFailed => failedOn.isNotEmpty;

  int maxFor(String status) => failedMax[status] ?? defaultFailedMax;

  bool get hasAdminPhone => adminPhone.trim().isNotEmpty;

  bool get relays => relayDeviceName.trim().isNotEmpty;

  bool get usesWhatsapp => adminChannel != AdminChannel.sms;

  bool get usesSms => adminChannel != AdminChannel.whatsapp;

  /// Whether any alarm (not the already-recommended SMS) is switched on.
  bool get anyMonitorOn =>
      networkPopup ||
      monitorFailed ||
      disconnectAlarm ||
      monitorAirtime ||
      monitorUnits ||
      remindPlanEnd ||
      lanDisconnectAlarm;

  /// SIM slots (0, 1) the airtime monitor checks.
  List<int> get airtimeSlots => switch (airtimeSims) {
        AirtimeSims.sim1 => const [0],
        AirtimeSims.sim2 => const [1],
        AirtimeSims.both => const [0, 1],
      };

  Map<String, dynamic> toJson() => {
        'notifyAlreadyRecommended': notifyAlreadyRecommended,
        'alreadyRecommendedMessage': alreadyRecommendedMessage,
        'adminPhone': adminPhone,
        'smsEnabled': smsEnabled,
        'smsSimSlot': smsSimSlot,
        'adminChannel': adminChannel.name,
        'relayDeviceName': relayDeviceName,
        'replyAlertStatuses': replyAlertStatuses.toList(),
        'networkPopup': networkPopup,
        'networkIntervalMinutes': networkIntervalMinutes,
        'failedOn': failedOn.toList(),
        'failedMax': failedMax,
        'disconnectAlarm': disconnectAlarm,
        'monitorAirtime': monitorAirtime,
        'airtimeSims': airtimeSims.name,
        'minAirtimeKsh': minAirtimeKsh,
        'airtimeIntervalMinutes': airtimeIntervalMinutes,
        'monitorUnits': monitorUnits,
        'minTokens': minTokens,
        'minHours': minHours,
        'warnAlmostEnding': warnAlmostEnding,
        'warnTokens': warnTokens,
        'remindPlanEnd': remindPlanEnd,
        'planEndLeadMinutes': planEndLeadMinutes,
        'lanDisconnectAlarm': lanDisconnectAlarm,
        'lanIntervalMinutes': lanIntervalMinutes,
        'playTone': playTone,
        'tone': tone.name,
        'volume': volume,
        'vibrate': vibrate,
        'wakeScreen': wakeScreen,
        'callAdmin': callAdmin,
      };

  String encode() => jsonEncode(toJson());

  /// Reads stored settings. Missing or damaged values fall back to defaults,
  /// so an older or broken value never stops alerts from loading.
  factory AppAlertSettings.decode(String? raw) {
    final d = AppAlertSettings();
    if (raw == null || raw.isEmpty) return d;
    Map<String, dynamic> j;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return d;
      j = Map<String, dynamic>.from(decoded);
    } catch (_) {
      return d;
    }
    bool b(String k, bool fallback) => j[k] is bool ? j[k] as bool : fallback;
    int i(String k, int fallback, {int min = 0}) {
      final v = j[k];
      final n = v is num ? v.toInt() : int.tryParse('$v');
      return n == null || n < min ? fallback : n;
    }

    double dbl(String k, double fallback) {
      final v = j[k];
      final n = v is num ? v.toDouble() : double.tryParse('$v');
      return n == null || n < 0 ? fallback : n;
    }

    String s(String k, String fallback) => j[k] is String ? j[k] : fallback;
    Set<String> strings(String k, Iterable<String> allowed) => {
          if (j[k] is List)
            for (final v in j[k] as List)
              if (allowed.contains('$v')) '$v',
        };

    // Before each failed category had its own switch, one switch and one
    // count covered them all.
    final Set<String> failedOn;
    final failedMax = <String, int>{};
    if (j['failedOn'] is List) {
      failedOn = strings('failedOn', failedCategories.keys);
      final raw = j['failedMax'];
      if (raw is Map) {
        for (final e in raw.entries) {
          final n = e.value is num ? (e.value as num).toInt() : null;
          if (failedCategories.containsKey('${e.key}') && n != null && n > 0) {
            failedMax['${e.key}'] = n;
          }
        }
      }
    } else {
      failedOn = b('monitorFailed', false) ? failedCategories.keys.toSet() : {};
      final old = i('maxFailedBeforeAlarm', defaultFailedMax, min: 1);
      for (final k in failedCategories.keys) {
        failedMax[k] = old;
      }
    }

    return AppAlertSettings(
      notifyAlreadyRecommended:
          b('notifyAlreadyRecommended', d.notifyAlreadyRecommended),
      alreadyRecommendedMessage: switch (
          s('alreadyRecommendedMessage', d.alreadyRecommendedMessage)) {
        _previousDefaultMessage => defaultAlreadyRecommendedMessage,
        final message => message,
      },
      adminPhone: s('adminPhone', d.adminPhone),
      smsEnabled: b('smsEnabled', d.smsEnabled),
      smsSimSlot: i('smsSimSlot', d.smsSimSlot).clamp(0, 1),
      adminChannel: AdminChannel.values.firstWhere(
        (v) => v.name == j['adminChannel'],
        orElse: () => d.adminChannel,
      ),
      relayDeviceName: s('relayDeviceName', d.relayDeviceName),
      replyAlertStatuses: strings('replyAlertStatuses', replyCategories.keys),
      networkPopup: b('networkPopup', d.networkPopup),
      networkIntervalMinutes:
          i('networkIntervalMinutes', d.networkIntervalMinutes, min: 1),
      failedOn: failedOn,
      failedMax: failedMax,
      disconnectAlarm: b('disconnectAlarm', d.disconnectAlarm),
      monitorAirtime: b('monitorAirtime', d.monitorAirtime),
      airtimeSims: AirtimeSims.values.firstWhere(
        (v) => v.name == j['airtimeSims'],
        orElse: () => d.airtimeSims,
      ),
      minAirtimeKsh: i('minAirtimeKsh', d.minAirtimeKsh),
      airtimeIntervalMinutes:
          i('airtimeIntervalMinutes', d.airtimeIntervalMinutes, min: 5),
      monitorUnits: b('monitorUnits', d.monitorUnits),
      minTokens: i('minTokens', d.minTokens),
      minHours: dbl('minHours', d.minHours),
      warnAlmostEnding: b('warnAlmostEnding', d.warnAlmostEnding),
      warnTokens: i('warnTokens', d.warnTokens),
      remindPlanEnd: b('remindPlanEnd', d.remindPlanEnd),
      planEndLeadMinutes: i('planEndLeadMinutes', d.planEndLeadMinutes, min: 1),
      lanDisconnectAlarm: b('lanDisconnectAlarm', d.lanDisconnectAlarm),
      lanIntervalMinutes: i('lanIntervalMinutes', d.lanIntervalMinutes, min: 1),
      playTone: b('playTone', d.playTone),
      tone: AlarmTone.values.firstWhere(
        (v) => v.name == j['tone'],
        orElse: () => d.tone,
      ),
      volume: dbl('volume', d.volume).clamp(0.0, 1.0),
      vibrate: b('vibrate', d.vibrate),
      wakeScreen: b('wakeScreen', d.wakeScreen),
      callAdmin: b('callAdmin', d.callAdmin),
    );
  }
}
