// Phone B can answer a forwarded job (a repeat purchase held for its fee)
// before Phone A has recorded that the job was sent. Recording the send must
// not erase that answer: the fee payment finds the held purchase by it.
// Synthetic numbers only.
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/repeat_purchase.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/stage0_harness.dart';

void main() {
  group('markForwardingSubmittedUnlessAnswered', () {
    final h = Stage0Harness();
    setUpAll(Stage0Harness.setUpAllOnce);
    tearDownAll(Stage0Harness.tearDownAllOnce);
    setUp(() => h.setUp());
    tearDown(h.tearDown);

    const jobId = 'fwd_TESTCODE01_1';
    final sent = {
      'status': TransactionStatuses.forwardedPending,
      'ussdReply': 'Forwarded to Phone B over LAN. Receipt acknowledged; '
          'waiting for confirmation.',
    };

    Future<int> insert(Map<String, Object?> values) async =>
        (await h.db).insert('transactions', {
          'transactionId': 'TESTCODE01',
          'amount': 20,
          'number': 712345678,
          'date': '2099-01-01',
          'timeStamp': DateTime.now().millisecondsSinceEpoch,
          'canRetry': 0,
          'forwardingJobId': jobId,
          ...values,
        });

    Future<Map<String, Object?>> row(int id) async =>
        (await (await h.db).query('transactions',
                where: 'id = ?', whereArgs: [id]))
            .single;

    test('a repeat purchase held by Phone B keeps its hold', () async {
      final hold = repeatPurchaseHoldReply(amount: 20, fee: 1);
      final id = await insert({
        'status': TransactionStatuses.secondAttempt,
        'awaitingTopUp': 1,
        'requiredTopUp': 1,
        'targetAmount': 21,
        'ussdReply': hold,
      });

      final changed = await SQLiteService()
          .markForwardingSubmittedUnlessAnswered(id, jobId, sent);

      expect(changed, 0);
      final after = await row(id);
      expect(after['status'], TransactionStatuses.secondAttempt);
      expect(after['ussdReply'], hold);
      expect(isRepeatPurchaseHold(after['ussdReply'] as String?), isTrue);
      expect(after['awaitingTopUp'], 1);
    });

    test('an unavailable offer or Okoa answer is kept', () async {
      for (final status in [
        TransactionStatuses.unavailableOffer,
        TransactionStatuses.hasOkoa,
        TransactionStatuses.forwardedConfirmed,
      ]) {
        final id = await insert({'status': status, 'ussdReply': 'answer'});
        expect(
          await SQLiteService()
              .markForwardingSubmittedUnlessAnswered(id, jobId, sent),
          0,
          reason: status,
        );
        expect((await row(id))['status'], status, reason: status);
      }
    });

    test('an unanswered failed send is recorded as sent', () async {
      final id = await insert({
        'status': TransactionStatuses.error,
        'ussdReply': 'LAN forwarding failed. Will retry later.',
      });

      expect(
        await SQLiteService()
            .markForwardingSubmittedUnlessAnswered(id, jobId, sent),
        1,
      );
      expect((await row(id))['status'], TransactionStatuses.forwardedPending);
    });

    test('another job of the same row is not touched', () async {
      final id = await insert({'status': TransactionStatuses.error});
      expect(
        await SQLiteService()
            .markForwardingSubmittedUnlessAnswered(id, 'fwd_OTHER_2', sent),
        0,
      );
    });
  });
}
