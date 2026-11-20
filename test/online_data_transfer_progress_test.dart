import 'dart:convert';

import 'package:bsat/services/lan/lan_data_transfer.dart';
import 'package:bsat/services/lan/lan_messages.dart';
import 'package:bsat/services/online_data_transfer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    OnlineDataTransfer.progress.value = null;
  });

  Map<String, Object> pendingFrom(String deviceName, {int? at}) => {
        'online_data_set_requests': jsonEncode({
          LanDataSets.clients: {
            'at': at ?? DateTime.now().millisecondsSinceEpoch,
            'deviceName': deviceName,
          },
        }),
      };

  test('an online import reports adding x of y, then the result', () async {
    SharedPreferences.setMockInitialValues(pendingFrom('Phone A'));
    final fake = _CountingTransfer();
    final seen = <DataTransferProgress>[];
    void listener() => seen.add(OnlineDataTransfer.progress.value!);
    OnlineDataTransfer.progress.addListener(listener);
    addTearDown(() => OnlineDataTransfer.progress.removeListener(listener));

    final result = await OnlineDataTransfer(transferService: fake)
        .importEnvelope({
      'bsatDataset': LanDataSets.clients,
      'senderDeviceName': 'Phone A',
      'items': [
        for (var i = 0; i < 250; i++) {'phoneNumber': '07$i'},
      ],
    });

    expect(result!.received, 250);
    final adding =
        seen.where((p) => p.stage == DataTransferStage.adding).toList();
    expect(adding.first.done, 0);
    expect(adding.last.done, 250);
    expect(adding.last.total, 250);
    final last = OnlineDataTransfer.progress.value!;
    expect(last.stage, DataTransferStage.done);
    expect(last.added, 200);
    expect(last.caption, contains('Added 200 clients from Phone A'));
    expect(last.caption, contains('50 already on this phone were kept'));

    // Saved too, for a page whose import ran in the background.
    OnlineDataTransfer.progress.value = null;
    await OnlineDataTransfer.refreshProgress();
    expect(OnlineDataTransfer.progress.value!.stage, DataTransferStage.done);
  });

  test('a data set nobody asked for is not imported nor shown', () async {
    SharedPreferences.setMockInitialValues({});
    final result =
        await OnlineDataTransfer(transferService: _CountingTransfer())
            .importEnvelope({
      'bsatDataset': LanDataSets.clients,
      'items': [
        {'phoneNumber': '0700'},
      ],
    });
    expect(result, isNull);
    expect(OnlineDataTransfer.progress.value, isNull);
  });

  test('a transfer arriving while waiting shows downloading', () async {
    SharedPreferences.setMockInitialValues(pendingFrom('Phone A'));
    await OnlineDataTransfer().transferArriving();
    final p = OnlineDataTransfer.progress.value!;
    expect(p.stage, DataTransferStage.receiving);
    expect(p.fraction, isNull, reason: 'size unknown: indeterminate bar');
    expect(p.caption, 'Downloading Clients from Phone A…');

    await OnlineDataTransfer().transferFailed('boom');
    expect(OnlineDataTransfer.progress.value!.stage, DataTransferStage.failed);
  });

  test('the saved copy only moves the bar forward', () async {
    SharedPreferences.setMockInitialValues({
      'online_data_set_progress': jsonEncode({
        'dataset': LanDataSets.clients,
        'deviceName': 'Phone A',
        'stage': DataTransferStage.adding.name,
        'done': 100,
        'total': 1000,
        'at': DateTime.now().millisecondsSinceEpoch,
      }),
    });
    OnlineDataTransfer.progress.value = const DataTransferProgress(
      dataset: LanDataSets.clients,
      deviceName: 'Phone A',
      stage: DataTransferStage.adding,
      done: 130,
      total: 1000,
    );
    await OnlineDataTransfer.refreshProgress();
    expect(OnlineDataTransfer.progress.value!.done, 130);
  });

  test('a wait that outlived the request shows the phone did not answer',
      () async {
    SharedPreferences.setMockInitialValues({
      'online_data_set_progress': jsonEncode({
        'dataset': LanDataSets.clients,
        'deviceName': 'Phone A',
        'stage': DataTransferStage.waiting.name,
        'at': DateTime.now()
            .subtract(const Duration(hours: 1))
            .millisecondsSinceEpoch,
      }),
    });
    await OnlineDataTransfer.refreshProgress();
    final p = OnlineDataTransfer.progress.value!;
    expect(p.stage, DataTransferStage.failed);
    expect(p.caption, contains('Phone A did not answer'));
  });
}

/// Adds four of every five items, reporting progress as the real one does.
class _CountingTransfer extends LanDataTransferService {
  @override
  Future<LanDataImportResult> importJson(
    String dataset,
    String json, {
    ImportProgressCallback? onProgress,
  }) async {
    final items = jsonDecode(json) as List;
    for (var i = 0; i <= items.length; i += 50) {
      onProgress?.call(i, items.length);
    }
    return LanDataImportResult(
      received: items.length,
      added: items.length * 4 ~/ 5,
    );
  }
}
