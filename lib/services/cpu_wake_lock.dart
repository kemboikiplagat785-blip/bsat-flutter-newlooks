import 'package:flutter/services.dart';

const MethodChannel _channel = MethodChannel('com.bsat.app/cpu_wake_lock');

/// Holds or releases Android's partial wake lock, which keeps the CPU (not
/// the screen) running so BSAT goes on retrying, receiving payments and
/// dialing with the screen off. Held while BSAT runs, released while it is
/// paused. Does nothing where the channel is not registered.
Future<void> setCpuWakeLock(bool held) async {
  try {
    await _channel.invokeMethod<void>(held ? 'acquire' : 'release');
  } on MissingPluginException {
    // Not Android, or not the main engine.
  } on PlatformException {
    // The lock could not be taken; the foreground service still runs.
  }
}
