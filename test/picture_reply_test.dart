// Replies → Picture for customers: once per number, within the limits.
// Synthetic data only.
import 'dart:io';

import 'package:bsat/screens/messaging/whatsapp.dart' show WhatsappSendResult;
import 'package:bsat/services/picture_reply_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/stage0_harness.dart';

void main() {
  final h = Stage0Harness();
  setUpAll(Stage0Harness.setUpAllOnce);
  tearDownAll(Stage0Harness.tearDownAllOnce);

  late List<String> sent;
  late Map<String, WhatsappSendResult> results;
  late DateTime now;
  late PictureReplyService service;
  late File picture;

  setUp(() async {
    await h.setUp();
    SharedPreferences.setMockInitialValues({});
    sent = [];
    results = {};
    now = DateTime(2026, 11, 30, 9);
    picture = File('${Directory.systemTemp.createTempSync().path}/p.jpg')
      ..writeAsBytesSync([0xff, 0xd8, 0xff]);
    service = PictureReplyService(
      clock: () => now,
      minGap: Duration.zero,
      send: (to, caption, path) async {
        final r = results[to] ?? WhatsappSendResult.sent;
        if (r == WhatsappSendResult.sent) sent.add(to);
        return r;
      },
    );
  });
  tearDown(h.tearDown);

  Future<void> save({
    int perDay = 20,
    int total = 0,
    String id = 'pic1',
    Set<String>? statuses,
  }) =>
      PictureReplyService.saveSettings(PictureReplySettings(
        enabled: true,
        imagePath: picture.path,
        pictureId: id,
        perDay: perDay,
        total: total,
        statuses: statuses,
      ));

  Future<void> buy(int number,
      [String status = TransactionStatuses.doneConfirmed]) async {
    service.onTransactionStatus(status, number);
    await service.idle;
  }

  test('one picture per number, however many purchases', () async {
    await save();
    await buy(712345678);
    await buy(712345678);
    await buy(712345678, TransactionStatuses.doneConfirmed);
    expect(sent, ['254712345678']);
  });

  test('only the chosen statuses', () async {
    await save(statuses: {TransactionStatuses.doneConfirmed});
    await buy(711111111, TransactionStatuses.error);
    await buy(711111111, TransactionStatuses.secondAttempt);
    expect(sent, isEmpty);
    await buy(711111111);
    expect(sent, hasLength(1));
  });

  test('daily limit, then the next day goes on', () async {
    await save(perDay: 2);
    await buy(711111111);
    await buy(722222222);
    await buy(733333333);
    expect(sent, hasLength(2));
    now = now.add(const Duration(days: 1));
    await buy(733333333);
    expect(sent, hasLength(3));
  });

  test('total for the picture; a new picture starts again', () async {
    await save(total: 1);
    await buy(711111111);
    now = now.add(const Duration(days: 1));
    await buy(722222222);
    expect(sent, ['254711111111']);

    await save(total: 1, id: 'pic2');
    await buy(711111111);
    expect(sent, ['254711111111', '254711111111']);
  });

  test('no WhatsApp: never again and not counted; failed: tried again',
      () async {
    await save(perDay: 1);
    results['254711111111'] = WhatsappSendResult.notOnWhatsapp;
    results['254722222222'] = WhatsappSendResult.failed;
    await buy(711111111);
    await buy(722222222);
    expect(sent, isEmpty);

    results.clear();
    await buy(711111111);
    expect(sent, isEmpty, reason: 'no WhatsApp: not tried again');
    await buy(722222222);
    expect(sent, ['254722222222'], reason: 'failed: next purchase retries');
    final counts =
        await service.counts(await PictureReplyService.loadSettings());
    expect(counts.today, 1);
  });

  test('off, or no picture: nothing is sent', () async {
    await PictureReplyService.saveSettings(PictureReplySettings(
        enabled: false, imagePath: picture.path, pictureId: 'x'));
    await buy(711111111);
    await PictureReplyService.saveSettings(PictureReplySettings(enabled: true));
    await buy(711111111);
    expect(sent, isEmpty);
  });

  test('settings fall back safely', () {
    final s = PictureReplySettings.decode('{"perDay": 99999, "total": -3}');
    expect(s.perDay, PictureReplySettings.maxPerDay);
    expect(s.total, 0);
    expect(PictureReplySettings.decode('junk').statuses,
        {TransactionStatuses.doneConfirmed});
  });
}
