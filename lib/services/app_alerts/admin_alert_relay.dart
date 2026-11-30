import 'package:flutter/foundation.dart';

import '../../utils/forwarding_mode.dart' show normalizeKenyanMobileNumber;
import '../forwarding_transport.dart';
import '../internet_forwarding_transport.dart';
import '../lan/lan_local_identity.dart';
import '../lan/lan_messages.dart';
import '../lan/lan_peer_store.dart';
import '../lan_forwarding_transport.dart';
import '../sqlite_service.dart';

/// Phone B to Phone A: "text this to the admin for me". For a phone whose
/// SIM cannot send SMS (a notification line): a paired phone that can sends
/// the admin message instead.
const String adminAlertType = lanAdminAlertType;

/// Sends [message] for the admin [adminPhone] (empty: the paired phone's own
/// admin) to the paired phone [deviceName]: over LAN when it is paired over
/// LAN, else (or when LAN does not get through) Online. True once one of
/// them accepted it.
Future<bool> relayAdminAlert({
  required String deviceName,
  required String adminPhone,
  required String message,
}) async {
  final sender = (await forwardingDeviceName() ?? '').trim();
  final recipient = deviceName.trim();
  if (sender.isEmpty || recipient.isEmpty) return false;
  final jobId = 'alert_${newLanRequestId()}';
  final request = {
    'title': 'BSAT admin alert',
    'body': 'Admin alert from $sender',
    'senderDeviceName': sender,
    'recipientDeviceName': recipient,
    'data': {
      'type': adminAlertType,
      'forwardingJobId': jobId,
      'senderDeviceName': sender,
      'recipientDeviceName': recipient,
      'adminPhone': adminPhone.trim(),
      'body': message.length > maxLanBodyChars
          ? message.substring(0, maxLanBodyChars)
          : message,
    },
  };

  final lan = await LanPeerStore().lookupDevice(recipient);
  if (lan.state == LanPeerLookupState.trusted) {
    try {
      final result =
          await LanForwardingTransport().submit(ForwardingSubmission(request));
      debugPrint('ADMIN ALERT RELAY: LAN to $recipient '
          '${result.accepted ? 'delivered' : 'failed ${result.details}'}');
      if (result.accepted) return true;
    } catch (e) {
      debugPrint('ADMIN ALERT RELAY: LAN to $recipient failed: $e');
    }
  }
  try {
    final result = await InternetForwardingTransport()
        .submit(ForwardingSubmission(request));
    debugPrint('ADMIN ALERT RELAY: Online to $recipient '
        '${result.accepted ? 'sent' : 'failed ${result.details}'}');
    return result.accepted;
  } catch (e) {
    debugPrint('ADMIN ALERT RELAY: Online to $recipient failed: $e');
    return false;
  }
}

/// Phone A: whether [senderDeviceName] may ask this phone to message the
/// admin. Over LAN the pairing key already proved who it is; Online it must
/// be a phone paired Online with this one.
Future<bool> mayRelayFor(String senderDeviceName,
    {required bool overLan}) async {
  final name = senderDeviceName.trim();
  if (name.isEmpty) return false;
  if (overLan) {
    return (await LanPeerStore().lookupDevice(name)).state ==
        LanPeerLookupState.trusted;
  }
  final rows = await SQLiteService().queryAll('whitelistedDevices');
  return rows.any((r) => r['device_name']?.toString().trim() == name);
}

/// The admin number in a relayed alert, as 07…, or '' (use this phone's own
/// admin). Anything but a Kenyan mobile number is refused (null), so a
/// paired phone cannot make this one text arbitrary numbers.
String? relayAdminNumber(String? raw) {
  final value = (raw ?? '').trim();
  if (value.isEmpty) return '';
  final nine = normalizeKenyanMobileNumber(value);
  return nine == null ? null : '0$nine';
}
