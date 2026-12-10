import 'dart:convert';
import 'dart:io' show gzip;

import 'package:another_telephony/telephony.dart';
import 'package:bsat/services/rewards_sync.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:sqflite/sqflite.dart';

import '../settings_transfer.dart';

import 'lan_forwarding_service.dart';
import 'lan_messages.dart';

/// Why a data set could not be downloaded, in words for the user.
class LanDataDownloadException implements Exception {
  final String message;

  const LanDataDownloadException(this.message);

  @override
  String toString() => message;
}

/// What a download added to this phone.
class LanDataImportResult {
  final int received;
  final int added;

  const LanDataImportResult({required this.received, required this.added});
}

String lanDataSetLabel(String dataset) => switch (dataset) {
      LanDataSets.replies => 'My Replies',
      LanDataSets.settings => 'Settings',
      LanDataSets.rewards => 'Rewards',
      _ => 'Clients',
    };

/// Where a download of My Replies or Clients is.
enum DataTransferStage {
  /// Asking the other phone.
  requesting,

  /// Online: the request was sent; the other phone has not answered yet.
  waiting,

  /// The data is arriving ([DataTransferProgress.done] of
  /// [DataTransferProgress.total] parts over LAN; unknown size Online).
  receiving,

  /// Adding the received items to this phone.
  adding,

  /// Finished; [DataTransferProgress.added] were added.
  done,

  /// Stopped; [DataTransferProgress.error] says why.
  failed,
}

/// Progress of one download, for a progress bar and its caption.
class DataTransferProgress {
  final String dataset;
  final String deviceName;
  final DataTransferStage stage;

  /// Parts received or items added so far, of [total]; 0 when unknown.
  final int done;
  final int total;

  /// Set when [stage] is [DataTransferStage.done].
  final int added;
  final String? error;

  const DataTransferProgress({
    required this.dataset,
    required this.deviceName,
    required this.stage,
    this.done = 0,
    this.total = 0,
    this.added = 0,
    this.error,
  });

  bool get isFinished =>
      stage == DataTransferStage.done || stage == DataTransferStage.failed;

  /// 0..1, or null while the size is unknown (an indeterminate bar).
  double? get fraction => switch (stage) {
        DataTransferStage.done => 1,
        DataTransferStage.receiving ||
        DataTransferStage.adding when total > 0 =>
          (done / total).clamp(0.0, 1.0),
        _ => null,
      };

  int get percent => ((fraction ?? 0) * 100).round();

  String get caption {
    final label = lanDataSetLabel(dataset);
    final items = label.toLowerCase();
    return switch (stage) {
      DataTransferStage.requesting => 'Asking $deviceName for $label…',
      DataTransferStage.waiting =>
        'Request sent. Waiting for $deviceName to send $label…',
      DataTransferStage.receiving => total > 0
          ? 'Receiving $label from $deviceName: part $done of $total'
          : 'Downloading $label from $deviceName…',
      DataTransferStage.adding =>
        total > 0 ? 'Adding $items: $done of $total' : 'Adding $items…',
      DataTransferStage.done when dataset == LanDataSets.settings =>
        'Applied $added settings from $deviceName. Restart BSAT if a screen '
            'still shows the old ones.',
      DataTransferStage.done => total > added
          ? 'Added $added $items from $deviceName. '
              '${total - added} already on this phone were kept.'
          : 'Added $added $items from $deviceName.',
      DataTransferStage.failed => error ?? 'The download did not finish.',
    };
  }

  DataTransferProgress copyWith({
    DataTransferStage? stage,
    int? done,
    int? total,
    int? added,
    String? error,
  }) =>
      DataTransferProgress(
        dataset: dataset,
        deviceName: deviceName,
        stage: stage ?? this.stage,
        done: done ?? this.done,
        total: total ?? this.total,
        added: added ?? this.added,
        error: error ?? this.error,
      );
}

typedef DataTransferProgressCallback = void Function(
  DataTransferProgress progress,
);

/// Reports [done] of [total] items added while importing.
typedef ImportProgressCallback = void Function(int done, int total);

/// How often (in items) an import reports progress; a large import still
/// reports at least about a hundred times.
int _progressStep(int total) => total <= 100 ? 1 : (total / 100).ceil();

/// Exports and imports My Replies and Clients as JSON, for LAN transfer.
class LanDataTransferService {
  LanDataTransferService({SQLiteService? sqliteService})
      : _sqlite = sqliteService ?? SQLiteService();

  final SQLiteService _sqlite;

  Future<void> _ensureReplyColumns() async {
    await _sqlite.addColumnIfNotExists('replies', 'amounts', 'TEXT');
    await _sqlite.addColumnIfNotExists('replies', 'targetOfferId', 'INTEGER');
  }

  Future<String> exportJson(String dataset) async {
    if (dataset == LanDataSets.rewards) {
      throw ArgumentError.value(dataset, 'dataset', 'synced by RewardsSync');
    }
    if (dataset == LanDataSets.settings) {
      return jsonEncode(await SettingsTransfer.export());
    }
    if (dataset == LanDataSets.replies) {
      await _ensureReplyColumns();
      final offers = await _sqlite.queryAll('ussdCodes');
      final amountByOfferId = {
        for (final offer in offers)
          int.tryParse(offer['id']?.toString() ?? ''): offer['amount'],
      };
      final rows = await _sqlite.queryAll('replies');
      return jsonEncode([
        for (final row in rows)
          {
            'condition': row['condition'],
            'conditionAmount': row['conditionAmount'],
            'reply': row['reply'],
            'amounts': row['amounts'],
            // Offer ids differ between phones; the amount finds the same
            // offer on the phone that downloads it.
            'targetOfferAmount': amountByOfferId[
                int.tryParse(row['targetOfferId']?.toString() ?? '')],
          },
      ]);
    }
    final rows = await _sqlite.queryAll('clients');
    return jsonEncode([
      for (final row in rows)
        {
          'firstName': row['firstName'],
          'lastName': row['lastName'],
          'phoneNumber': row['phoneNumber'],
          'alternativePhoneNumber': row['alternativePhoneNumber'],
          'createdAt': row['createdAt'],
          'lastBought': row['lastBought'],
          'noOfPurchases': row['noOfPurchases'],
        },
    ]);
  }

  /// Adds what this phone does not have yet. Nothing is overwritten or
  /// deleted: an identical reply, or a client with the same phone number,
  /// is kept as it is.
  Future<LanDataImportResult> importJson(
    String dataset,
    String json, {
    ImportProgressCallback? onProgress,
  }) async {
    final decoded = jsonDecode(json);
    if (decoded is! List) {
      throw const FormatException('not a list');
    }
    final items = decoded.whereType<Map>().toList();
    onProgress?.call(0, items.length);
    final result = switch (dataset) {
      LanDataSets.settings => LanDataImportResult(
          received: items.length,
          added: await SettingsTransfer.import(items, onProgress: onProgress),
        ),
      LanDataSets.replies => await _importReplies(items, onProgress),
      LanDataSets.clients => await _importClients(items, onProgress),
      _ => throw ArgumentError.value(dataset, 'dataset', 'not importable'),
    };
    onProgress?.call(items.length, items.length);
    return result;
  }

  Future<LanDataImportResult> _importReplies(
    List<Map> items,
    ImportProgressCallback? onProgress,
  ) async {
    await _ensureReplyColumns();
    final existing = await _sqlite.queryAll('replies');
    final seen = {
      for (final row in existing) '${row['condition']}|${row['reply']}',
    };
    final offers = await _sqlite.queryAll('ussdCodes');
    final offerIdByAmount = <int, int>{};
    for (final offer in offers) {
      final amount = int.tryParse(offer['amount']?.toString() ?? '');
      final id = int.tryParse(offer['id']?.toString() ?? '');
      if (amount != null && id != null) {
        offerIdByAmount.putIfAbsent(amount, () => id);
      }
    }
    // SIM ids are per phone: replies are sent from this phone's first SIM.
    var sim = -1;
    try {
      final sims = await Telephony.instance.getSubscriptionList();
      sim =
          sims.map((s) => s.subscriptionId).whereType<int>().firstOrNull ?? -1;
    } catch (_) {}

    var added = 0;
    final step = _progressStep(items.length);
    for (var i = 0; i < items.length; i++) {
      if (i % step == 0) onProgress?.call(i, items.length);
      final item = items[i];
      final condition = int.tryParse(item['condition']?.toString() ?? '');
      final reply = item['reply']?.toString() ?? '';
      if (condition == null || reply.trim().isEmpty) continue;
      if (!seen.add('$condition|$reply')) continue;
      final targetAmount =
          int.tryParse(item['targetOfferAmount']?.toString() ?? '');
      await _sqlite.insertStuff({
        'condition': condition,
        'conditionAmount':
            int.tryParse(item['conditionAmount']?.toString() ?? '') ?? 1,
        'dialSim': sim,
        'reply': reply,
        'amounts': item['amounts']?.toString() ?? '[]',
        'targetOfferId':
            targetAmount == null ? null : offerIdByAmount[targetAmount],
      }, 'replies');
      added++;
    }
    return LanDataImportResult(received: items.length, added: added);
  }

  Future<LanDataImportResult> _importClients(
    List<Map> items,
    ImportProgressCallback? onProgress,
  ) async {
    final db = await _sqlite.database;
    var added = 0;
    final step = _progressStep(items.length);
    await db.transaction((txn) async {
      for (var i = 0; i < items.length; i++) {
        if (i % step == 0) onProgress?.call(i, items.length);
        final item = items[i];
        final phone = item['phoneNumber']?.toString().trim() ?? '';
        if (phone.isEmpty) continue;
        final id = await txn.insert(
          'clients',
          {
            'firstName': item['firstName']?.toString() ?? '',
            'lastName': item['lastName']?.toString() ?? '',
            'phoneNumber': phone,
            'alternativePhoneNumber':
                item['alternativePhoneNumber']?.toString(),
            'createdAt': int.tryParse(item['createdAt']?.toString() ?? '') ??
                DateTime.now().millisecondsSinceEpoch,
            'lastBought': int.tryParse(item['lastBought']?.toString() ?? ''),
            'noOfPurchases':
                int.tryParse(item['noOfPurchases']?.toString() ?? '') ?? 0,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
        if (id > 0) added++;
      }
    });
    return LanDataImportResult(received: items.length, added: added);
  }
}

/// The data set as base64 of its gzipped JSON: a phone with thousands of
/// clients still fits in [maxLanDataChunks] chunks.
List<String> splitLanDataPayload(String json) {
  final encoded = base64Encode(gzip.encode(utf8.encode(json)));
  final chunks = <String>[
    for (var start = 0; start < encoded.length; start += maxLanOffersChunkChars)
      encoded.substring(
        start,
        start + maxLanOffersChunkChars < encoded.length
            ? start + maxLanOffersChunkChars
            : encoded.length,
      ),
  ];
  if (chunks.length > maxLanDataChunks) {
    throw StateError('Too much data to send over LAN '
        '(${chunks.length} parts, limit $maxLanDataChunks)');
  }
  return chunks;
}

/// Decodes what [splitLanDataPayload] produced. Plain (not gzipped) JSON, as older
/// versions send it, is still accepted.
String _decodeLanPayload(String base64) {
  final bytes = base64Decode(base64);
  final isGzip = bytes.length >= 2 && bytes[0] == 0x1f && bytes[1] == 0x8b;
  return utf8.decode(isGzip ? gzip.decode(bytes) : bytes);
}

/// The data set [dataset] from all the [replies] of one download, or null
/// when any piece is missing, out of order or damaged.
String? joinLanDataChunks(List<LanForwardingData> replies, String dataset) {
  final chunks = replies.where(
    (r) => r.kind == LanMessageKind.dataChunk && r.data['dataset'] == dataset,
  );
  if (chunks.isEmpty) return null;
  final total = chunks.first.data['totalParts'];
  final buffer = StringBuffer();
  var expected = 0;
  for (final chunk in chunks) {
    if (chunk.data['part'] != expected.toString() ||
        chunk.data['totalParts'] != total) {
      return null;
    }
    buffer.write(chunk.data['chunk']);
    expected++;
  }
  if (expected.toString() != total) return null;
  try {
    return _decodeLanPayload(buffer.toString());
  } on FormatException {
    return null;
  }
}

/// The phone being downloaded from: sends the asked data set back on the
/// session that asked. Any phone paired over LAN may download; pairing is the
/// permission, so nothing is asked on this phone.
Future<void> serveLanDataRequest(
  LanForwardingData request,
  LanReplySink reply, {
  LanDataTransferService? transferService,
  RewardsSync? rewardsSync,
}) async {
  final dataset = request.data['dataset'] ?? '';
  final service = transferService ?? LanDataTransferService();
  final chunks = splitLanDataPayload(dataset == LanDataSets.rewards
      ? await (rewardsSync ?? RewardsSync()).exportSince(request.data['since'])
      : await service.exportJson(dataset));
  for (var part = 0; part < chunks.length; part++) {
    await reply({
      'data': {
        'type': lanDataChunkType,
        'dataset': dataset,
        'forwardingJobId': request.forwardingJobId,
        'senderDeviceName': request.recipientDeviceName,
        'recipientDeviceName': request.senderDeviceName,
        'part': part,
        'totalParts': chunks.length,
        'chunk': chunks[part],
      },
    });
  }
}

/// Downloads [dataset] (My Replies or Clients) from the paired phone
/// [deviceName] and adds what this phone does not have yet.
Future<LanDataImportResult> downloadDataOverLan({
  required LanForwardingClient client,
  required String ownDeviceName,
  required String deviceName,
  required String dataset,
  LanDataTransferService? transferService,
  DataTransferProgressCallback? onProgress,
}) async {
  final label = lanDataSetLabel(dataset);
  var progress = DataTransferProgress(
    dataset: dataset,
    deviceName: deviceName,
    stage: DataTransferStage.requesting,
  );
  void report(DataTransferProgress next) {
    progress = next;
    onProgress?.call(next);
  }

  report(progress);
  final result = await client.exchange(
    recipientDeviceName: deviceName,
    data: {
      'type': lanDataRequestType,
      'dataset': dataset,
      'forwardingJobId': 'data_${newLanRequestId()}',
      'senderDeviceName': ownDeviceName,
      'recipientDeviceName': deviceName,
    },
    isFinalReply: (reply) =>
        reply.kind == LanMessageKind.dataChunk &&
        int.parse(reply.data['part']!) ==
            int.parse(reply.data['totalParts']!) - 1,
    onReply: (reply, _) async {
      if (reply.kind != LanMessageKind.dataChunk) return;
      final part = int.tryParse(reply.data['part'] ?? '');
      final total = int.tryParse(reply.data['totalParts'] ?? '');
      if (part == null || total == null) return;
      report(progress.copyWith(
        stage: DataTransferStage.receiving,
        done: part + 1,
        total: total,
      ));
    },
  );
  if (result.outcome != LanExchangeOutcome.completed) {
    throw LanDataDownloadException(switch (result.outcome) {
      LanExchangeOutcome.noReply =>
        '$deviceName did not send $label. Update BSAT on $deviceName, '
            'then try again.',
      LanExchangeOutcome.refused =>
        result.reason == LanRejectReasons.unsupportedType ||
                result.reason == LanRejectReasons.invalidMessage
            ? 'Update BSAT on $deviceName, then try again.'
            : '$deviceName could not send $label. Update BSAT on both '
                'phones, then try again.',
      LanExchangeOutcome.notConfigured ||
      LanExchangeOutcome.unpaired =>
        'This phone is not paired with $deviceName over LAN.',
      LanExchangeOutcome.revoked =>
        'The LAN pairing with $deviceName was revoked.',
      LanExchangeOutcome.unreachable =>
        'Could not reach $deviceName. Check that both phones are on the same '
            'network and BSAT is open on $deviceName.',
      LanExchangeOutcome.authenticationFailed =>
        'Could not verify $deviceName. Pair the phones again.',
      _ => 'The download from $deviceName did not finish. Please try again.',
    });
  }
  final json = joinLanDataChunks(result.replies, dataset);
  if (json == null) {
    throw LanDataDownloadException(
      '$label from $deviceName arrived incomplete. Please try again.',
    );
  }
  final imported =
      await (transferService ?? LanDataTransferService()).importJson(
    dataset,
    json,
    onProgress: (done, total) => report(progress.copyWith(
      stage: DataTransferStage.adding,
      done: done,
      total: total,
    )),
  );
  report(progress.copyWith(
    stage: DataTransferStage.done,
    done: imported.received,
    total: imported.received,
    added: imported.added,
  ));
  return imported;
}
