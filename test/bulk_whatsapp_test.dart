// Bulk WhatsApp: the Bulk SMS job engine, sent through BSAT's WhatsApp.
// Synthetic data only; messages are captured, not sent.
import 'package:bsat/services/bulk_sms_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/stage0_harness.dart';

void main() {
  final h = Stage0Harness();

  setUpAll(Stage0Harness.setUpAllOnce);
  tearDownAll(Stage0Harness.tearDownAllOnce);
  setUp(() => h.setUp());
  tearDown(h.tearDown);

  final clock = DateTime(2026, 12, 3, 10);
  final smsSent = <String>[];
  final waSent = <String>[];
  // What WhatsApp answers for each number; sent when not listed.
  final answers = <String, List<BulkSendOutcome>>{};

  BulkSmsService service() => BulkSmsService(
        now: () => clock,
        gap: Duration.zero,
        whatsappGap: Duration.zero,
        sender: (to, message, sub) async => smsSent.add(to),
        whatsappSender: (to, message) async {
          final queue = answers[to];
          final outcome = queue == null || queue.isEmpty
              ? BulkSendOutcome.sent
              : queue.removeAt(0);
          if (outcome == BulkSendOutcome.sent) waSent.add('$to|$message');
          return outcome;
        },
      );

  setUp(() {
    smsSent.clear();
    waSent.clear();
    answers.clear();
  });

  Future<void> clients(int n) async {
    final db = await h.db;
    for (var i = 1; i <= n; i++) {
      await db.insert('clients', {
        'firstName': 'client$i',
        'lastName': '',
        'phoneNumber': '07110000${i.toString().padLeft(2, '0')}',
        'createdAt': clock.millisecondsSinceEpoch,
        'noOfPurchases': 1,
      });
    }
  }

  test('a WhatsApp job sends by WhatsApp, never by SMS, and keeps emoji',
      () async {
    await clients(3);
    final s = service();
    await s.createJob(
      message: 'Hi {name} 🎉 “offer”',
      audience: BulkSmsAudience.both,
      subscriptionId: -1,
      chunkSize: 20,
      intervalMinutes: 10,
      channel: BulkChannel.whatsapp,
    );
    expect(await s.runDueChunk(), isTrue);
    expect(smsSent, isEmpty);
    expect(waSent.length, 3);
    expect(waSent.first, contains('🎉 “offer”'));
    final job = (await s.jobs(channel: BulkChannel.whatsapp)).single;
    expect(job.isWhatsapp, isTrue);
    expect(job.sent, 3);
    expect(job.status, BulkSmsStatus.done);
    expect(await s.jobs(channel: BulkChannel.sms), isEmpty);
  });

  test('not on WhatsApp fails at once; a send that did not go is retried',
      () async {
    await clients(3);
    answers['0711000001'] = [BulkSendOutcome.notOnWhatsapp];
    answers['0711000002'] = [BulkSendOutcome.retryLater];
    final s = service();
    await s.createJob(
      message: 'Hi',
      audience: BulkSmsAudience.both,
      subscriptionId: -1,
      chunkSize: 20,
      intervalMinutes: 0,
      channel: BulkChannel.whatsapp,
    );
    await s.runDueChunk();
    var job = (await s.jobs()).single;
    expect(job.sent, 1);
    expect(job.failed, 1);
    expect(job.status, BulkSmsStatus.running);
    // The next chunk sends the one that did not go.
    await s.runDueChunk();
    job = (await s.jobs()).single;
    expect(job.sent, 2);
    expect(job.failed, 1);
    expect(job.status, BulkSmsStatus.done);
  });

  test('three misses in a row end the chunk; a message fails after 3 tries',
      () async {
    await clients(5);
    for (var i = 1; i <= 5; i++) {
      answers['07110000${i.toString().padLeft(2, '0')}'] = [
        for (var t = 0; t < kBulkWhatsappMaxAttempts; t++)
          BulkSendOutcome.retryLater,
      ];
    }
    final s = service();
    await s.createJob(
      message: 'Hi',
      audience: BulkSmsAudience.both,
      subscriptionId: -1,
      chunkSize: 20,
      intervalMinutes: 0,
      channel: BulkChannel.whatsapp,
    );
    await s.runDueChunk();
    final db = await h.db;
    final tried = await db.query('bulkSmsRecipients',
        where: 'attempts > 0', columns: ['attempts']);
    expect(tried.length, 3, reason: 'the chunk stops after 3 misses');
    for (var t = 0; t < kBulkWhatsappMaxAttempts * 2; t++) {
      await s.runDueChunk();
    }
    final job = (await s.jobs()).single;
    expect(job.failed, 5);
    expect(job.status, BulkSmsStatus.done);
    expect(waSent, isEmpty);
  });
}
