import 'dart:async';

import 'package:bsat/services/firebase_messaging_service.dart';
import 'package:bsat/services/lan_forwarding_transport.dart';
import 'package:bsat/services/rewards_sync.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/utils/logger.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/widgets.dart';

import 'lan_discovery.dart';
import 'lan_forwarding_service.dart';
import 'lan_local_identity.dart';
import 'lan_network_locks.dart';
import 'lan_messages.dart';
import 'lan_data_transfer.dart';
import 'lan_offers_transfer.dart';
import 'lan_peer_store.dart';

/// Runs a validated LAN request through the same handler FCM messages use,
/// with replies bound to the LAN session and the sender authenticated by the
/// peer's pinned key.
Future<void> handleLanForwardingRequest(
  LanForwardingData message,
  LanPeer peer,
  LanReplySink reply,
) =>
    switch (message.kind) {
      LanMessageKind.offersRequest => serveLanOffersRequest(message, reply),
      LanMessageKind.dataRequest => serveLanDataRequest(message, reply),
      _ => handleRemoteMessage(
          RemoteMessage(data: message.data),
          replySink: reply,
          authenticatedSenderDeviceName: peer.deviceName,
        ),
    };

/// Runs a validated LAN reply (a receipt ACK, a confirmation receipt, or an
/// alternative request or result receipt) through the existing
/// acknowledgement handlers. Such replies need no reply
/// of their own; nothing is sent anywhere else.
Future<void> handleLanForwardingReply(LanForwardingData reply, LanPeer peer) =>
    handleRemoteMessage(
      RemoteMessage(data: reply.data),
      replySink: (_) async {},
      authenticatedSenderDeviceName: peer.deviceName,
    );

/// Starts LAN forwarding in the main (UI) isolate, which owns the
/// Keystore-protected identity and the listener. Other isolates reach it
/// through [LanServiceRegistry]. Off Android, or when the Keystore is not
/// available, LAN stays unavailable and nothing else changes.
///
/// The listener runs only while this isolate runs and only after a pairing
/// exists. It is refreshed at once when Android reports a network change,
/// when the app resumes, and every 30 seconds. On Android this isolate's
/// engine is cached process-wide (see MainEngine), so it keeps running when
/// the app is in the background or its screen is closed; the foreground
/// background service keeps the process alive. When Android restarts the
/// process (or the phone restarts), the engine is started again without the
/// screen while a pairing exists, so LAN comes back without opening BSAT.
Future<void> startLanForwardingInMainIsolate() async {
  if (LanForwardingService.instance != null) return;
  final LanForwardingService service;
  try {
    service = LanForwardingService(
      peers: LanPeerStore(),
      identityStore: await androidLanIdentityStore(),
      // The Online device name, or this phone's local LAN name when it has
      // no Online registration: LAN needs no Online account.
      ownDeviceName: () async => (await forwardingDeviceName() ?? '').trim(),
      ownDeviceId: () async =>
          (await SharedPreferencesService().getDeviceId() ?? '').trim(),
      inboundHandler: handleLanForwardingRequest,
      replyProcessor: handleLanForwardingReply,
      discovery: LanDiscovery(),
      networkLocks: setLanNetworkLocks,
    );
  } catch (error) {
    debugPrint('LAN FORWARDING: unavailable on this device ($error)');
    return;
  }
  LanForwardingService.instance = service;
  LanServiceRegistry.register(service);
  await refreshLanForwarding();
  WidgetsBinding.instance.addObserver(_LanLifecycleObserver());
  Timer.periodic(const Duration(seconds: 30), (_) => refreshLanForwarding());
  // Customer rewards: points and codes kept the same on paired phones. Does
  // nothing while rewards are off or no phone is paired.
  Timer.periodic(RewardsSync.interval, (_) => unawaited(RewardsSync.syncAll()));
  Timer(const Duration(seconds: 20), () => unawaited(RewardsSync.syncAll()));
  onLanNetworkChanged(() async {
    _log.info('Network changed: rebinding and announcing');
    await refreshLanForwarding();
  });
}

final BsatLogger _log = BsatLogger(tag: 'LAN');

/// Loads the identity and (re)binds the listener when a pairing exists, and
/// announces this phone so paired phones find it after an address change.
/// With no pairing left (and none in progress) the listener, discovery and
/// network locks are released.
///
/// One refresh runs at a time; one asked for meanwhile runs right after it,
/// so a network change during a refresh is never missed.
Future<void> refreshLanForwarding() {
  if (_refreshing != null) {
    _refreshAgain = true;
    return _refreshing!;
  }
  return _refreshing = () async {
    try {
      do {
        _refreshAgain = false;
        await _refreshOnce();
      } while (_refreshAgain);
    } finally {
      _refreshing = null;
    }
  }();
}

Future<void>? _refreshing;
bool _refreshAgain = false;

Future<void> _refreshOnce() async {
  final service = LanForwardingService.instance;
  if (service == null) return;
  try {
    final paired = !await service.peers.isEmpty;
    await setLanAutoStart(paired);
    if (!paired) {
      if (service.isListening && !service.isPairingActive) {
        await service.stopListening(reason: 'no pairings');
      }
      return;
    }
    await service.loadIdentity();
    await service.startListening();
  } catch (error) {
    debugPrint('LAN FORWARDING: refresh failed (${error.runtimeType})');
  }
}

class _LanLifecycleObserver extends WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(refreshLanForwarding());
  }
}
