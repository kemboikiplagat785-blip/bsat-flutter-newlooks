import 'dart:convert';

enum AlarmTone { alarm, ringtone }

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

  /// Master switch for every SMS to the admin.
  bool smsEnabled;

  /// 0 = SIM 1, 1 = SIM 2.
  int smsSimSlot;

  // Network
  bool networkPopup;
  int networkIntervalMinutes;

  // Alert limits
  bool monitorFailed;
  int maxFailedBeforeAlarm;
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
    this.networkPopup = false,
    this.networkIntervalMinutes = 30,
    this.monitorFailed = false,
    this.maxFailedBeforeAlarm = 5,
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
  });

  bool get hasAdminPhone => adminPhone.trim().isNotEmpty;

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
        'networkPopup': networkPopup,
        'networkIntervalMinutes': networkIntervalMinutes,
        'monitorFailed': monitorFailed,
        'maxFailedBeforeAlarm': maxFailedBeforeAlarm,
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
      networkPopup: b('networkPopup', d.networkPopup),
      networkIntervalMinutes:
          i('networkIntervalMinutes', d.networkIntervalMinutes, min: 1),
      monitorFailed: b('monitorFailed', d.monitorFailed),
      maxFailedBeforeAlarm:
          i('maxFailedBeforeAlarm', d.maxFailedBeforeAlarm, min: 1),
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
      planEndLeadMinutes:
          i('planEndLeadMinutes', d.planEndLeadMinutes, min: 1),
      lanDisconnectAlarm: b('lanDisconnectAlarm', d.lanDisconnectAlarm),
      lanIntervalMinutes:
          i('lanIntervalMinutes', d.lanIntervalMinutes, min: 1),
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
