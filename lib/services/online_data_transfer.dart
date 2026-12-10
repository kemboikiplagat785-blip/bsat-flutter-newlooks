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
///
/// Progress is shown in a notification (the data can arrive while BSAT is in
/// the background) and published in [progress] for an open page. It is also
/// saved, so a page that was open while the import ran in the background
/// catches up with [refreshProgress].
class OnlineDataTransfer {
  OnlineDataTransfer({LanDataTransferService? transferService})
      : _transfer = transferService ?? LanDataTransferService();

  final LanDataTransferService _transfer;

  static const Duration _requestValidity = Duration(minutes: 30);
  static const String _pendingKey = 'online_data_set_requests';
  static const String _progressKey = 'online_data_set_progress';

  /// The latest download on this phone (null: none yet).
  static final ValueNotifier<DataTransferProgress?> progress =
      ValueNotifier(null);

  static bool isEnvelope(Object? decoded) =>
      decoded is Map &&
      LanDataSets.manual.contains(decoded['bsatDataset']) &&
      decoded['items'] is List;

  /// Asks [deviceName] for [dataset]. The data arrives later, in the
  /// background; progress is shown in a notification and in [progress].
  Future<Map<String, dynamic>> request(
      String deviceName, String dataset) async {
    final myDeviceName = await SharedPreferencesService().getDeviceName() ?? '';
    if (myDeviceName.trim().isEmpty) {
      return {
        'success': false,
        'message': 'Register this phone for Online first.',
      };
    }
    final start = DataTransferProgress(
      dataset: dataset,
      deviceName: deviceName,
      stage: DataTransferStage.requesting,
    );
    await _report(start);
    final requestId = DateTime.now().millisecondsSinceEpoch.toString();
    await _rememberRequest(dataset, deviceName);
    final Map<String, dynamic> response;
    try {
      response = await BackendService().post(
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
    } catch (error) {
      await _report(start.copyWith(
        stage: DataTransferStage.failed,
        error: 'Could not send the request to $deviceName.',
      ));
      rethrow;
    }
    await _report(response['success'] == true
        ? start.copyWith(stage: DataTransferStage.waiting)
        : start.copyWith(
            stage: DataTransferStage.failed,
            error: response['message']?.toString() ??
                'Could not send the request to $deviceName.',
          ));
    return response;
  }

  /// The phone being downloaded from: uploads the asked data set to the
  /// phone that asked. Being paired Online is the permission.
  Future<void> serve(Map<String, dynamic> data) async {
    final dataset = data['dataset']?.toString() ?? '';
    // Not trimmed: the backend matches device names exactly, and a name may
    // end in a space ("Need your help ").
    final requester = data['requesterDeviceName']?.toString() ?? '';
    if (!LanDataSets.manual.contains(dataset) || requester.trim().isEmpty) {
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

  /// A transfer arrived and is about to be downloaded. When this phone is
  /// waiting for a data set, shows that it is downloading. (The transfer may
  /// still turn out to be contacts; [importEnvelope] or [transferFailed]
  /// then settles it.)
  Future<void> transferArriving() async {
    final waiting = await _waitingDownload();
    if (waiting == null) return;
    await _report(waiting.copyWith(
      stage: DataTransferStage.receiving,
      done: 0,
      total: 0,
    ));
  }

  /// The arriving transfer was not the data set this phone waits for
  /// (contacts): back to waiting.
  Future<void> stillWaiting() async {
    final waiting = await _waitingDownload();
    if (waiting != null) await _report(waiting);
  }

  /// The arriving transfer could not be downloaded or read.
  Future<void> transferFailed(Object error) async {
    final waiting = await _waitingDownload();
    if (waiting == null) return;
    await _report(waiting.copyWith(
      stage: DataTransferStage.failed,
      error: 'The download of ${lanDataSetLabel(waiting.dataset)} from '
          '${waiting.deviceName} failed. Please try again.',
    ));
  }

  /// This phone: adds the data set in [envelope] if it asked for it.
  Future<LanDataImportResult?> importEnvelope(Map envelope) async {
    final dataset = envelope['bsatDataset'] as String;
    final from = envelope['senderDeviceName']?.toString() ?? 'a paired phone';
    final askedFrom = await _takeRequest(dataset);
    if (askedFrom == null) {
      debugPrint('Ignored $dataset this phone did not ask for');
      return null;
    }
    final deviceName = askedFrom.isNotEmpty ? askedFrom : from;
    final base = DataTransferProgress(
      dataset: dataset,
      deviceName: deviceName,
      stage: DataTransferStage.adding,
    );
    try {
      final result = await _transfer.importJson(
        dataset,
        jsonEncode(envelope['items']),
        onProgress: (done, total) =>
            _report(base.copyWith(done: done, total: total)),
      );
      await _report(base.copyWith(
        stage: DataTransferStage.done,
        done: result.received,
        total: result.received,
        added: result.added,
      ));
      return result;
    } catch (error) {
      await _report(base.copyWith(
        stage: DataTransferStage.failed,
        error: 'Could not add ${lanDataSetLabel(dataset).toLowerCase()} '
            'from $deviceName: $error',
      ));
      rethrow;
    }
  }

  /// Loads the saved progress into [progress]: the import may have run while
  /// BSAT was in the background, outside this page's reach.
  static Future<void> refreshProgress() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final saved = _decodeProgress(prefs.getString(_progressKey));
    if (saved == null) return;
    final current = progress.value;
    // The saved copy is written every 5%: on this phone's own main isolate
    // it can lag the live value, so it only ever moves the bar forward.
    // Every stage change is saved at once, so a new request is never
    // overtaken by an older finished download.
    final ahead = current == null ||
        saved.stage.index > current.stage.index ||
        (saved.stage == current.stage && saved.done > current.done);
    if (ahead) progress.value = saved;
  }

  /// Forgets a finished download, so the page no longer shows it.
  static Future<void> clearFinished() async {
    if (progress.value?.isFinished != true) return;
    progress.value = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_progressKey);
  }

  // ---- progress reporting -------------------------------------------------

  static DataTransferStage? _lastStage;
  static int _lastPercent = -1;

  Future<void> _report(DataTransferProgress next) async {
    progress.value = next;
    // A notification (and the saved copy) on every stage change and every
    // 5%; the page itself follows every step through [progress].
    final changed = next.stage != _lastStage ||
        (next.percent - _lastPercent).abs() >= 5 ||
        next.isFinished;
    if (!changed) return;
    _lastStage = next.stage;
    _lastPercent = next.percent;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_progressKey, _encodeProgress(next));
    } catch (_) {}
    await _showProgressNotification(next);
  }

  static String _encodeProgress(DataTransferProgress p) => jsonEncode({
        'dataset': p.dataset,
        'deviceName': p.deviceName,
        'stage': p.stage.name,
        'done': p.done,
        'total': p.total,
        'added': p.added,
        'error': p.error,
        'at': DateTime.now().millisecondsSinceEpoch,
      });

  static DataTransferProgress? _decodeProgress(String? raw) {
    if (raw == null) return null;
    try {
      final map = jsonDecode(raw) as Map;
      final stage = DataTransferStage.values
          .where((s) => s.name == map['stage'])
          .firstOrNull;
      if (stage == null) return null;
      var decoded = DataTransferProgress(
        dataset: map['dataset']?.toString() ?? LanDataSets.clients,
        deviceName: map['deviceName']?.toString() ?? '',
        stage: stage,
        done: int.tryParse('${map['done']}') ?? 0,
        total: int.tryParse('${map['total']}') ?? 0,
        added: int.tryParse('${map['added']}') ?? 0,
        error: map['error']?.toString(),
      );
      // A wait that outlived the request: the other phone never answered.
      final at = int.tryParse('${map['at']}') ?? 0;
      final age = DateTime.now().millisecondsSinceEpoch - at;
      if (!decoded.isFinished && age > _requestValidity.inMilliseconds) {
        decoded = decoded.copyWith(
          stage: DataTransferStage.failed,
          error: '${decoded.deviceName} did not answer. Check that it has '
              'Internet and BSAT, then try again.',
        );
      }
      return decoded;
    } catch (_) {
      return null;
    }
  }

  static int _notificationId(String dataset) =>
      'online_data_$dataset'.hashCode & 0x7fffffff;

  static Future<void> _showProgressNotification(DataTransferProgress p) async {
    try {
      final plugin = FlutterLocalNotificationsPlugin();
      await plugin.initialize(const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/launcher_icon'),
      ));
      final label = lanDataSetLabel(p.dataset);
      final title = switch (p.stage) {
        DataTransferStage.done => '$label downloaded',
        DataTransferStage.failed => '$label download failed',
        _ => 'Downloading $label',
      };
      final inProgress = !p.isFinished;
      final fraction = p.fraction;
      await plugin.show(
        _notificationId(p.dataset),
        title,
        p.caption,
        NotificationDetails(
          android: inProgress
              ? AndroidNotificationDetails(
                  'data_transfer_channel',
                  'Data downloads',
                  channelDescription:
                      'Progress of My Replies and Clients downloads',
                  importance: Importance.low,
                  priority: Priority.low,
                  onlyAlertOnce: true,
                  showProgress: true,
                  maxProgress: 100,
                  progress: ((fraction ?? 0) * 100).round(),
                  indeterminate: fraction == null,
                  // Waiting can last until the request expires.
                  ongoing: p.stage != DataTransferStage.waiting,
                  timeoutAfter: _requestValidity.inMilliseconds,
                )
              : const AndroidNotificationDetails(
                  'general_channel',
                  'General Notifications',
                  importance: Importance.max,
                  priority: Priority.high,
                ),
        ),
      );
    } catch (_) {}
  }

  // ---- pending requests ---------------------------------------------------

  Future<Map<String, dynamic>> _pending(SharedPreferences prefs) async {
    await prefs.reload();
    try {
      final raw = prefs.getString(_pendingKey);
      return raw == null ? {} : Map<String, dynamic>.from(jsonDecode(raw));
    } catch (_) {
      return {};
    }
  }

  /// When a pending request was made, and to which phone. Older versions
  /// saved only the time.
  static ({int askedAt, String deviceName})? _entry(Object? value) {
    if (value is Map) {
      final at = int.tryParse('${value['at']}');
      return at == null
          ? null
          : (askedAt: at, deviceName: value['deviceName']?.toString() ?? '');
    }
    final at = int.tryParse(value?.toString() ?? '');
    return at == null ? null : (askedAt: at, deviceName: '');
  }

  static bool _fresh(int askedAt) =>
      DateTime.now()
          .difference(DateTime.fromMillisecondsSinceEpoch(askedAt)) <=
      _requestValidity;

  Future<void> _rememberRequest(String dataset, String deviceName) async {
    final prefs = await SharedPreferences.getInstance();
    final pending = await _pending(prefs);
    pending[dataset] = {
      'at': DateTime.now().millisecondsSinceEpoch,
      'deviceName': deviceName,
    };
    await prefs.setString(_pendingKey, jsonEncode(pending));
  }

  /// The most recent data set this phone is still waiting for, if any.
  Future<DataTransferProgress?> _waitingDownload() async {
    final prefs = await SharedPreferences.getInstance();
    final pending = await _pending(prefs);
    ({int askedAt, String deviceName})? latest;
    String? latestDataset;
    for (final MapEntry(:key, :value) in pending.entries) {
      final entry = _entry(value);
      if (entry == null || !_fresh(entry.askedAt)) continue;
      if (latest == null || entry.askedAt > latest.askedAt) {
        latest = entry;
        latestDataset = key;
      }
    }
    if (latest == null || latestDataset == null) return null;
    return DataTransferProgress(
      dataset: latestDataset,
      deviceName: latest.deviceName,
      stage: DataTransferStage.waiting,
    );
  }

  /// The phone [dataset] was asked from ('' for a request saved by an older
  /// version), forgetting the request; null when it was not asked for
  /// recently.
  Future<String?> _takeRequest(String dataset) async {
    final prefs = await SharedPreferences.getInstance();
    final pending = await _pending(prefs);
    final entry = _entry(pending.remove(dataset));
    await prefs.setString(_pendingKey, jsonEncode(pending));
    if (entry == null || !_fresh(entry.askedAt)) return null;
    return entry.deviceName;
  }
}
