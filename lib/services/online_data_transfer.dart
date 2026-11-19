import 'dart:convert';

import 'package:bsat/services/backend_service.dart';
import 'package:bsat/services/contacts_service.dart';
import 'package:bsat/services/lan/lan_data_transfer.dart';
import 'package:bsat/services/lan/lan_messages.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// FCM type: a paired (whitelisted) phone asks this one for a data set.
const String dataSetRequestType = 'DATA_SET_REQUEST';

/// Downloads My Replies or Clients from a paired phone over the Internet.
///
/// 1. This phone sends [dataSetRequestType] to the other phone.
/// 2. The other phone exports the data set and uploads it through the
///    backend's transfer store (the one contacts use), wrapped in an envelope
///    `{"bsatDataset": ..., "items": [...]}` so it is never taken for
///    contacts. No backend change is needed.
/// 3. This phone gets CONTACTS_TRANSFER_READY, downloads the payload, and
///    adds what it does not have yet, only if it asked for that data set in
///    the last [_requestValidity].
class OnlineDataTransfer {
  OnlineDataTransfer({LanDataTransferService? transferService})
      : _transfer = transferService ?? LanDataTransferService();

  final LanDataTransferService _transfer;

  static const Duration _requestValidity = Duration(minutes: 30);
  static const String _pendingKey = 'online_data_set_requests';

  static bool isEnvelope(Object? decoded) =>
      decoded is Map &&
      LanDataSets.all.contains(decoded['bsatDataset']) &&
      decoded['items'] is List;

  /// Asks [deviceName] for [dataset]. The data arrives later, in the
  /// background; a notification says what was added.
  Future<Map<String, dynamic>> request(
      String deviceName, String dataset) async {
    final myDeviceName = await SharedPreferencesService().getDeviceName() ?? '';
    if (myDeviceName.trim().isEmpty) {
      return {
        'success': false,
        'message': 'Register this phone for Online first.',
      };
    }
    final requestId = DateTime.now().millisecondsSinceEpoch.toString();
    await _rememberRequest(dataset, deviceName);
    return BackendService().post(
      '/api/fcm/send-secure',
      body: {
        'title': 'BSAT ${lanDataSetLabel(dataset)} Request',
        'body': 'Requesting ${lanDataSetLabel(dataset)} from $deviceName',
        'senderDeviceName': myDeviceName,
        'recipientDeviceName': deviceName,
        'data': {
          'type': dataSetRequestType,
          'dataset': dataset,
          'requesterDeviceName': myDeviceName,
          'requestId': requestId,
        },
      },
    );
  }

  /// The phone being downloaded from: uploads the asked data set to the
  /// phone that asked. Being paired Online is the permission.
  Future<void> serve(Map<String, dynamic> data) async {
    final dataset = data['dataset']?.toString() ?? '';
    // Not trimmed: the backend matches device names exactly, and a name may
    // end in a space ("Need your help ").
    final requester = data['requesterDeviceName']?.toString() ?? '';
    if (!LanDataSets.all.contains(dataset) || requester.trim().isEmpty) {
      debugPrint('ONLINE DATA: ignored request (dataset=$dataset, '
          'requester="$requester")');
      return;
    }
    try {
      final items = jsonDecode(await _transfer.exportJson(dataset)) as List;
      final sender = await SharedPreferencesService().getDeviceName() ?? '';
      final envelope = jsonEncode({
        'bsatDataset': dataset,
        'senderDeviceName': sender,
        'items': items,
      });
      debugPrint('ONLINE DATA: sending ${items.length} $dataset to '
          '"$requester"');
      final transferId = await ContactsService()
          .uploadTransfer(requester, envelope, itemCount: items.length);
      debugPrint(transferId == null
          ? 'ONLINE DATA: could not upload $dataset to "$requester"'
          : 'ONLINE DATA: uploaded $dataset to "$requester" '
              '(transfer $transferId)');
    } catch (error) {
      debugPrint('ONLINE DATA: serving $dataset failed: $error');
    }
  }

  /// This phone: adds the data set in [envelope] if it asked for it.
  Future<LanDataImportResult?> importEnvelope(Map envelope) async {
    final dataset = envelope['bsatDataset'] as String;
    final from = envelope['senderDeviceName']?.toString() ?? 'a paired phone';
    if (!await _takeRequest(dataset)) {
      debugPrint('Ignored $dataset this phone did not ask for');
      return null;
    }
    final result =
        await _transfer.importJson(dataset, jsonEncode(envelope['items']));
    final label = lanDataSetLabel(dataset);
    final skipped = result.received - result.added;
    await _notify(
      '$label downloaded',
      'Added ${result.added} ${label.toLowerCase()} from $from.'
          '${skipped > 0 ? ' $skipped already on this phone were kept.' : ''}',
    );
    return result;
  }

  Future<Map<String, dynamic>> _pending(SharedPreferences prefs) async {
    await prefs.reload();
    try {
      final raw = prefs.getString(_pendingKey);
      return raw == null ? {} : Map<String, dynamic>.from(jsonDecode(raw));
    } catch (_) {
      return {};
    }
  }

  Future<void> _rememberRequest(String dataset, String deviceName) async {
    final prefs = await SharedPreferences.getInstance();
    final pending = await _pending(prefs);
    pending[dataset] = DateTime.now().millisecondsSinceEpoch;
    await prefs.setString(_pendingKey, jsonEncode(pending));
  }

  /// True (and forgets the request) when [dataset] was asked for recently.
  Future<bool> _takeRequest(String dataset) async {
    final prefs = await SharedPreferences.getInstance();
    final pending = await _pending(prefs);
    final askedAt = int.tryParse(pending.remove(dataset)?.toString() ?? '');
    await prefs.setString(_pendingKey, jsonEncode(pending));
    if (askedAt == null) return false;
    final age =
        DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(askedAt));
    return age <= _requestValidity;
  }

  Future<void> _notify(String title, String body) async {
    try {
      final plugin = FlutterLocalNotificationsPlugin();
      await plugin.initialize(const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/launcher_icon'),
      ));
      await plugin.show(
        title.hashCode,
        title,
        body,
        const NotificationDetails(
          android: AndroidNotificationDetails(
            'general_channel',
            'General Notifications',
            importance: Importance.max,
            priority: Priority.high,
          ),
        ),
      );
    } catch (_) {}
  }
}
