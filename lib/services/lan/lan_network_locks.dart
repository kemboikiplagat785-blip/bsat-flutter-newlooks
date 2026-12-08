import 'package:flutter/services.dart';

const MethodChannel _channel = MethodChannel('com.bsat.app/lan_network');

/// Holds or releases the Android Wi-Fi lock (keeps Wi-Fi out of power-save so
/// incoming LAN connections are not delayed or dropped with the screen off)
/// and the multicast lock (lets discovery announcements through the Wi-Fi
/// packet filter). Held only while the LAN listener runs with a pairing.
/// Does nothing where the channel is not registered.
Future<void> setLanNetworkLocks(bool held) async {
  try {
    await _channel.invokeMethod<void>(held ? 'acquire' : 'release');
  } on MissingPluginException {
    // Not Android, or not the main engine.
  }
}

bool? _autoStartSent;

/// Tells Android whether this phone has a LAN pairing, so BSAT starts LAN
/// without its screen after a restart. Sent only when it changes.
Future<void> setLanAutoStart(bool wanted) async {
  if (_autoStartSent == wanted) return;
  try {
    await _channel.invokeMethod<void>('setAutoStart', wanted);
    _autoStartSent = wanted;
  } on MissingPluginException {
    // Not Android, or not the main engine.
  }
}

/// Runs [handler] when Android reports a Wi-Fi, wired or hotspot network
/// change (several changes close together arrive as one).
void onLanNetworkChanged(Future<void> Function() handler) {
  _channel.setMethodCallHandler((call) async {
    if (call.method == 'networkChanged') await handler();
  });
}
