import 'package:flutter/services.dart';

/// One SIM's signal, as Android reports it.
class SimSignal {
  /// 0 for SIM 1, 1 for SIM 2.
  final int slot;
  final int subscriptionId;
  final String carrier;

  /// 0 (no signal) to 4 (great); -1 when Android does not say.
  final int level;

  const SimSignal({
    required this.slot,
    required this.subscriptionId,
    required this.carrier,
    required this.level,
  });
}

/// BSAT's alarm: tone, vibration, screen wake and admin call, from any
/// Flutter engine in the app (screen, background service, SMS handler).
class BsatAlarm {
  static const MethodChannel _channel = MethodChannel('com.bsat.app/alarm');

  /// Rings an alert. With [loud] false it is only a pop-up notification:
  /// no tone, vibration or screen wake.
  static Future<void> ring({
    required String title,
    required String body,
    bool loud = true,
    bool playTone = true,
    String tone = 'alarm',
    double volume = 0.8,
    bool vibrate = true,
    bool wakeScreen = true,
  }) {
    return _channel.invokeMethod('ring', {
      'title': title,
      'body': body,
      'loud': loud,
      'playTone': playTone,
      'tone': tone,
      'volume': volume,
      'vibrate': vibrate,
      'wakeScreen': wakeScreen,
    });
  }

  /// Stops the tone and vibration and clears the alarm notification.
  static Future<void> stop() => _channel.invokeMethod('stop');

  static Future<bool> isRinging() async =>
      await _channel.invokeMethod<bool>('isRinging') ?? false;

  /// Whether Android lets BSAT open over the lock screen (Android 14+ asks).
  static Future<bool> canUseFullScreen() async =>
      await _channel.invokeMethod<bool>('canUseFullScreen') ?? false;

  static Future<void> openFullScreenSettings() =>
      _channel.invokeMethod('openFullScreenSettings');

  /// Whether one of BSAT's accessibility services is switched on.
  static Future<bool> isAccessibilityEnabled() async =>
      await _channel.invokeMethod<bool>('isAccessibilityEnabled') ?? false;

  static Future<List<SimSignal>> signalLevels() async {
    final raw = await _channel.invokeMethod<List>('signalLevels') ?? const [];
    return [
      for (final item in raw.whereType<Map>())
        SimSignal(
          slot: (item['slot'] as num?)?.toInt() ?? 0,
          subscriptionId: (item['subscriptionId'] as num?)?.toInt() ?? -1,
          carrier: item['carrier']?.toString() ?? '',
          level: (item['level'] as num?)?.toInt() ?? -1,
        ),
    ];
  }

  /// Calls [number] at once, without the dialer. False without permission.
  static Future<bool> placeCall(String number) async =>
      await _channel.invokeMethod<bool>('placeCall', {'number': number}) ??
      false;
}
