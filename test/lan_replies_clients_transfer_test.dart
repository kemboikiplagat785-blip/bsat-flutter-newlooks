// Downloading My Replies and Clients from a paired phone over a real,
// authenticated LAN session on 127.0.0.1. Synthetic data only.
import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:math';

import 'package:bsat/services/lan/lan_data_transfer.dart';
import 'package:bsat/services/lan/lan_messages.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/lan_test_support.dart';

void main() {
  group('downloading replies and clients over LAN', () {
    late LanTestPhone source;
    late LanTestPhone receiver;
    late _FakeTransfer exported;
    late _FakeTransfer imports;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      exported = _FakeTransfer();
      imports = _FakeTransfer();
      source = await LanTestPhone.create(
        'Phone A',
        inboundHandler: (message, peer, reply) =>
            serveLanDataRequest(message, reply, transferService: exported),
      );
      receiver = await LanTestPhone.create('Phone B');
      await source.service.loadIdentity(createIfAbsent: true);
      await receiver.service.loadIdentity(createIfAbsent: true);
      await source.service.startListening();
      await receiver.service.startListening();
      await pairPhones(source, receiver);
    });

    tearDown(() async {
      await source.dispose();
      await receiver.dispose();
    });

    Future<LanDataImportResult> download(String dataset) => downloadDataOverLan(
          client: receiver.service,
          ownDeviceName: 'Phone B',
          deviceName: 'Phone A',
          dataset: dataset,
          transferService: imports,
        );

    test('brings all the clients, even more than fit one message', () async {
      exported.json = jsonEncode([
        for (var i = 0; i < 400; i++)
          {
            'firstName': 'Client',
            'lastName': '$i',
            'phoneNumber': '0712${i.toString().padLeft(6, '0')}',
          },
      ]);

      final result = await download(LanDataSets.clients);
      expect(result.received, 400);
      expect(imports.receivedDataset, LanDataSets.clients);
      expect(imports.receivedJson, exported.json);
      expect(exported.exportedDataset, LanDataSets.clients);
    });

    test('brings the replies', () async {
      exported.json = jsonEncode([
        {'condition': 6, 'reply': 'Paused, we will serve you shortly'},
      ]);

      final result = await download(LanDataSets.replies);
      expect(result.received, 1);
      expect(exported.exportedDataset, LanDataSets.replies);
      expect(imports.receivedJson, exported.json);
    });

    test('brings thousands of clients without asking the other phone',
        () async {
      // Sharing was never turned on: a LAN pairing is the permission.
      exported.json = jsonEncode([
        for (var i = 0; i < 6000; i++)
          {
            'firstName': 'Client',
            'lastName': '$i',
            'phoneNumber': '0712${i.toString().padLeft(6, '0')}',
            'alternativePhoneNumber': null,
            'createdAt': 1700000000000 + i,
            'lastBought': 1700000000000 + i,
            'noOfPurchases': i % 17,
          },
      ]);

      final result = await download(LanDataSets.clients);
      expect(result.received, 6000);
      expect(imports.receivedJson, exported.json);
    });

    test('brings a client list larger than the offers chunk limit', () async {
      // Real names/numbers barely compress; random ones model that. This
      // needs more than [maxLanOffersChunks] chunks, which once made the
      // sending phone fail with "Too much data to send over LAN".
      final random = Random(7);
      String digits(int n) =>
          List.generate(n, (_) => random.nextInt(10)).join();
      String letters(int n) => String.fromCharCodes(
          List.generate(n, (_) => 97 + random.nextInt(26)));
      exported.json = jsonEncode([
        for (var i = 0; i < 40000; i++)
          {
            'firstName': letters(8),
            'lastName': letters(10),
            'phoneNumber': '07${digits(8)}',
            'alternativePhoneNumber': '01${digits(8)}',
            'createdAt': 1700000000000 + random.nextInt(1 << 30),
            'lastBought': 1700000000000 + random.nextInt(1 << 30),
            'noOfPurchases': random.nextInt(500),
          },
      ]);
      final encodedChars =
          base64Encode(gzip.encode(utf8.encode(exported.json))).length;
      expect(encodedChars, greaterThan(maxLanOffersChunks * maxLanOffersChunkChars));

      final result = await download(LanDataSets.clients);
      expect(result.received, 40000);
      expect(imports.receivedJson, exported.json);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('reports every part received, then the import, then the result',
        () async {
      final random = Random(3);
      String digits(int n) =>
          List.generate(n, (_) => random.nextInt(10)).join();
      exported.json = jsonEncode([
        for (var i = 0; i < 6000; i++)
          {
            'firstName': 'Client',
            'lastName': '$i',
            'phoneNumber': '07${digits(8)}',
          },
      ]);

      final seen = <DataTransferProgress>[];
      final result = await downloadDataOverLan(
        client: receiver.service,
        ownDeviceName: 'Phone B',
        deviceName: 'Phone A',
        dataset: LanDataSets.clients,
        transferService: imports,
        onProgress: seen.add,
      );

      expect(seen.first.stage, DataTransferStage.requesting);
      final parts =
          seen.where((p) => p.stage == DataTransferStage.receiving).toList();
      expect(parts, isNotEmpty);
      final total = parts.first.total;
      expect(total, greaterThan(1), reason: 'needs several parts');
      expect(parts.map((p) => p.done), [for (var i = 1; i <= total; i++) i]);
      expect(parts.last.fraction, 1);
      expect(parts.last.caption, contains('part $total of $total'));

      final adding =
          seen.where((p) => p.stage == DataTransferStage.adding).toList();
      expect(adding.last.done, 6000);
      expect(adding.last.caption, contains('6000 of 6000'));

      expect(seen.last.stage, DataTransferStage.done);
      expect(seen.last.added, result.added);
      expect(seen.last.caption, contains('Added 6000 clients from Phone A'));
    });

    test('an unknown data set is refused', () {
      expect(
        () => validateLanForwardingData(
          {
            'type': lanDataRequestType,
            'dataset': 'transactions',
            'forwardingJobId': 'data_1234',
            'senderDeviceName': 'Phone B',
            'recipientDeviceName': 'Phone A',
          },
          allowed: lanRequestKinds,
          authenticatedPeerDeviceName: 'Phone B',
          ownDeviceName: 'Phone A',
        ),
        throwsA(isA<LanMessageException>()),
      );
    });
  });
}

class _FakeTransfer extends LanDataTransferService {
  String json = '[]';
  String? exportedDataset;
  String? receivedDataset;
  String? receivedJson;

  @override
  Future<String> exportJson(String dataset) async {
    exportedDataset = dataset;
    return json;
  }

  @override
  Future<LanDataImportResult> importJson(
    String dataset,
    String json, {
    ImportProgressCallback? onProgress,
  }) async {
    receivedDataset = dataset;
    receivedJson = json;
    final count = (jsonDecode(json) as List).length;
    onProgress?.call(0, count);
    onProgress?.call(count, count);
    return LanDataImportResult(received: count, added: count);
  }
}
