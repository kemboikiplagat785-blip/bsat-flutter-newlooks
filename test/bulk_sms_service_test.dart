// Bulk SMS from the agent's own line: audiences, chunks, pause/cancel, stop
// list, and never texting anyone twice. Synthetic data only; SMS are captured,
// not sent.
import 'package:bsat/services/bulk_sms_service.dart';
import 'package:bsat/utils/sms_segments.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/stage0_harness.dart';

void main() {
  final h = Stage0Harness();

  setUpAll(Stage0Harness.setUpAllOnce);
  tearDownAll(Stage0Harness.tearDownAllOnce);
  setUp(() => h.setUp());
  tearDown(h.tearDown);

  // 10:00 on a fixed day, inside sending hours.
  var clock = DateTime(2026, 12, 3, 10);
  final sent = <String>[];

  BulkSmsService service({Future<void> Function(String)? fail}) =>
      BulkSmsService(
        now: () => clock,
        gap: Duration.zero,
        sender: (to, message, sub) async {
          if (fail != null) await fail(to);
          sent.add('$to|$message|$sub');
        },
      );

  Future<void> client(String first, String phone,
      {required int daysAgo, int purchases = 1}) async {
    await (await h.db).insert('clients', {
      'firstName': first,
      'lastName': '',
      'phoneNumber': phone,
      'createdAt':
          clock.subtract(Duration(days: daysAgo)).millisecondsSinceEpoch,
      'noOfPurchases': purchases,
    });
  }

  setUp(() {
    clock = DateTime(2026, 12, 3, 10);
    sent.clear();
  });

  Future<void> sixClients() async {
    await client('ann', '0711000001', daysAgo: 2); // new
    await client('Ben', '0711000002', daysAgo: 10); // new
    await client('Cy', '254711000003', daysAgo: 29); // new
    await client('Dee', '0711000004', daysAgo: 45); // old
    await client('Eve', '0711000005', daysAgo: 400); // old
    await client('Ann again', '+254711000001',
        daysAgo: 300); // same number as Ann
    await client('Bad', '12345', daysAgo: 50); // not a mobile number
  }

  test('old/daily = 2+ purchases or older than 30 days; one per number',
      () async {
    await sixClients();
    await client('Fay', '0711000006', daysAgo: 3, purchases: 5); // daily buyer
    final s = service();
    final counts = await s.audienceCounts();
    // Ann has an old record too, so she is old/daily.
    expect(counts.newClients, 2);
    expect(counts.oldClients, 4);
    expect(counts.all, 6);
    expect((await s.recipientsFor(BulkSmsAudience.both)).length, 6);
    expect(
      (await s.recipientsFor(BulkSmsAudience.newClients)).map((r) => r.phone),
      unorderedEquals(['0711000002', '0711000003']),
    );
    expect(
      (await s.recipientsFor(BulkSmsAudience.oldClients)).map((r) => r.phone),
      unorderedEquals(['0711000001', '0711000004', '0711000005', '0711000006']),
    );
  });

  test('sends in chunks, waiting the interval between them', () async {
    await sixClients();
    final s = service();
    final id = await s.createJob(
      message: 'Hi {name}, 1GB now KES 99',
      audience: BulkSmsAudience.both,
      subscriptionId: 7,
      chunkSize: 2,
      intervalMinutes: 10,
    );
    expect(await s.runDueChunk(), isTrue);
    expect(sent.length, 2);
    expect(sent.first, '0711000001|Hi Ann, 1GB now KES 99|7');

    // Not due yet.
    expect(await s.runDueChunk(), isFalse);
    clock = clock.add(const Duration(minutes: 9));
    expect(await s.runDueChunk(), isFalse);
    clock = clock.add(const Duration(minutes: 1));
    expect(await s.runDueChunk(), isTrue);
    expect(sent.length, 4);

    clock = clock.add(const Duration(minutes: 10));
    expect(await s.runDueChunk(), isTrue);
    expect(sent.length, 5);
    final job = (await s.jobs()).firstWhere((j) => j.id == id);
    expect(job.status, BulkSmsStatus.done);
    expect(job.sent, 5);
    expect(job.remaining, 0);
    // Nobody twice.
    expect(sent.map((x) => x.split('|').first).toSet().length, 5);
  });

  test('nothing is sent outside sending hours', () async {
    await sixClients();
    final s = service();
    await s.createJob(
        message: 'Hi',
        audience: BulkSmsAudience.both,
        subscriptionId: 1,
        chunkSize: 50,
        intervalMinutes: 5);
    clock = DateTime(2026, 12, 3, 21);
    expect(await s.runDueChunk(), isFalse);
    clock = DateTime(2026, 12, 4, 7, 59);
    expect(await s.runDueChunk(), isFalse);
    clock = DateTime(2026, 12, 4, 8);
    expect(await s.runDueChunk(), isTrue);
    expect(sent.length, 5);
  });

  test('pause, resume and cancel', () async {
    await sixClients();
    final s = service();
    final id = await s.createJob(
        message: 'Hi',
        audience: BulkSmsAudience.both,
        subscriptionId: 1,
        chunkSize: 2,
        intervalMinutes: 5);
    await s.pause(id);
    expect(await s.runDueChunk(), isFalse);
    await s.resume(id);
    expect(await s.runDueChunk(), isTrue);
    expect(sent.length, 2);
    await s.cancel(id);
    clock = clock.add(const Duration(hours: 1));
    expect(await s.runDueChunk(), isFalse);
    final job = (await s.jobs()).single;
    expect(job.status, BulkSmsStatus.cancelled);
    expect(job.sent, 2);
  });

  test('stop list numbers are skipped, also in a send already going', () async {
    await sixClients();
    final s = service();
    expect(await s.addToStopList('0711000005'), isTrue);
    expect(await s.addToStopList('hello'), isFalse);
    expect((await s.audienceCounts()).oldClients, 2); // Dee and Ann
    await s.createJob(
        message: 'Hi',
        audience: BulkSmsAudience.both,
        subscriptionId: 1,
        chunkSize: 1,
        intervalMinutes: 5);
    await s.addToStopList('+254711000004');
    for (var i = 0; i < 6; i++) {
      await s.runDueChunk();
      clock = clock.add(const Duration(minutes: 5));
    }
    expect(sent.map((x) => x.split('|').first),
        isNot(anyOf(contains('0711000004'), contains('0711000005'))));
    expect(sent.length, 3);
  });

  test('a failed SMS is counted and the rest still go', () async {
    await sixClients();
    final s = service(fail: (to) async {
      if (to == '0711000002') throw Exception('Radio off');
    });
    await s.createJob(
        message: 'Hi',
        audience: BulkSmsAudience.newClients,
        subscriptionId: 1,
        chunkSize: 50,
        intervalMinutes: 5);
    await s.runDueChunk();
    final job = (await s.jobs()).single;
    expect(job.sent, 1);
    expect(job.failed, 1);
    expect(job.status, BulkSmsStatus.done);
  });

  test('two callers at once send each chunk once', () async {
    await sixClients();
    final s = service();
    await s.createJob(
        message: 'Hi',
        audience: BulkSmsAudience.both,
        subscriptionId: 1,
        chunkSize: 5,
        intervalMinutes: 5);
    // Another isolate would use its own service object and flag; the claim in
    // the database is what stops it.
    final other = BulkSmsService(
        now: () => clock,
        gap: Duration.zero,
        sender: (to, m, sub) async => sent.add('$to|$m|$sub'));
    await Future.wait([s.runDueChunk(), other.runDueChunk()]);
    expect(sent.length, 5);
  });

  test('SMS counting', () {
    expect(countSms('a' * 160).parts, 1);
    expect(countSms('a' * 161).parts, 2);
    expect(countSms(plainSmsText('It’s ready — call')).unicode, isFalse);
    expect(countSms('Hi \u{1F600}').unicode, isTrue);
    expect(
        countSms('{}' * 40).parts, 1); // extended characters count double: 160
    expect(countSms('{}' * 41).parts, 2); // 164
    expect(BulkSmsService.personalize('Hi {name}!', 'jOHN doe'), 'Hi John!');
    expect(BulkSmsService.personalize('Hi {name}!', ''), 'Hi Customer!');
  });
}
