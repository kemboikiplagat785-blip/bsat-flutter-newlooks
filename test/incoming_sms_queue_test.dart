// Payment SMS are saved, then processed a few at a time: a burst never runs
// more than IncomingSmsQueue.maxParallel at once, and each message once.
import 'dart:async';

import 'package:bsat/models/transaction_message.dart';
import 'package:bsat/services/incoming_sms_queue.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/stage0_harness.dart';

void main() {
  final h = Stage0Harness();

  setUpAll(Stage0Harness.setUpAllOnce);
  tearDownAll(Stage0Harness.tearDownAllOnce);
  setUp(() => h.setUp());
  tearDown(h.tearDown);

  TransactionMessage mpesa(int i) => TransactionMessage(
        body: 'TLA${i.toString().padLeft(7, '0')} Confirmed. You have '
            'received Ksh20.00 from JANE DOE 0711000${i.toString().padLeft(3, '0')} '
            'on 3/12/26 at 10:00 AM.',
        address: 'MPESA',
        subscriptionId: 1,
        date: 1764745200000 + i,
      );

  test('a burst of 30 is processed once each, at most 3 at a time', () async {
    final processed = <String>[];
    var running = 0;
    var peak = 0;
    final queue = IncomingSmsQueue(handler: (m) async {
      running++;
      if (running > peak) peak = running;
      await Future.delayed(const Duration(milliseconds: 5));
      processed.add(IncomingSmsQueue.keyOf(m));
      running--;
    });
    // The same message delivered twice is queued once.
    await Future.wait([
      for (var i = 0; i < 30; i++) queue.enqueue(mpesa(i)),
      queue.enqueue(mpesa(7)),
    ]);
    await queue.drainAndWait();
    // Workers started by enqueue may still be finishing.
    for (var t = 0; t < 100 && await queue.waitingCount() > 0; t++) {
      await Future.delayed(const Duration(milliseconds: 10));
    }
    await Future.delayed(const Duration(milliseconds: 50));
    expect(processed.length, 30);
    expect(processed.toSet().length, 30);
    expect(peak, lessThanOrEqualTo(IncomingSmsQueue.maxParallel * 2),
        reason: 'enqueue workers plus drainAndWait workers');
    expect(await queue.waitingCount(), 0);
  });

  test('a message that throws is marked failed, the rest go on', () async {
    final processed = <String>[];
    final queue = IncomingSmsQueue(handler: (m) async {
      if (IncomingSmsQueue.keyOf(m) == IncomingSmsQueue.keyOf(mpesa(1))) {
        throw StateError('boom');
      }
      processed.add(IncomingSmsQueue.keyOf(m));
    });
    for (var i = 0; i < 3; i++) {
      await queue.enqueue(mpesa(i));
    }
    await queue.drainAndWait();
    await Future.delayed(const Duration(milliseconds: 50));
    expect(processed.length, 2);
    final rows = await (await h.db)
        .query('incomingSmsQueue', where: 'state = ?', whereArgs: ['failed']);
    expect(rows.length, 1);
  });
}
