// Downloading My Replies and Clients from a paired phone over a real,
// authenticated LAN session on 127.0.0.1. Synthetic data only.
import 'dart:convert';

import 'package:bsat/services/lan/lan_data_transfer.dart';
import 'package:bsat/services/lan/lan_messages.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/lan_test_support.dart';

void main() {
  group('downloading replies and clients over LAN', () {
    late LanTestPhone source;
    late LanTestPhone receiver;
    late _FakeTransfer exported;
    late _FakeTransfer imports;
    var sourceShares = true;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      sourceShares = true;
      exported = _FakeTransfer();
      imports = _FakeTransfer();
      source = await LanTestPhone.create(
        'Phone A',
        inboundHandler: (message, peer, reply) async {
          await SharedPreferencesService()
              .setShareRepliesClientsOverLan(sourceShares);
          await serveLanDataRequest(message, reply, transferService: exported);
        },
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

    test('says so when the other phone is not sharing', () async {
      sourceShares = false;
      exported.json = '[{"condition":6,"reply":"x"}]';

      await expectLater(
        download(LanDataSets.replies),
        throwsA(isA<LanDataDownloadException>().having(
          (error) => error.message,
          'message',
          contains('not sharing'),
        )),
      );
      expect(imports.receivedJson, isNull);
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
  Future<LanDataImportResult> importJson(String dataset, String json) async {
    receivedDataset = dataset;
    receivedJson = json;
    final count = (jsonDecode(json) as List).length;
    return LanDataImportResult(received: count, added: count);
  }
}
