// A USSD reply naming another customer's number never decides this
// customer's transaction. Synthetic numbers only.
import 'package:bsat/controllers/transaction_controller.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/transaction_execution_safety.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/stage0_harness.dart';

void main() {
  group('replyIsForAnotherNumber', () {
    test('the dialed number in any written form is this reply', () {
      for (final reply in [
        'Recommendation for 0712345678 submitted successfully',
        'Recommendation for 254712345678 submitted successfully',
        'Recommendation for +254712345678 submitted successfully',
        'Recommendation for 0712 345 678 submitted successfully',
      ]) {
        expect(replyIsForAnotherNumber(reply, 712345678), isFalse,
            reason: reply);
      }
    });

    test('a reply for another number is caught', () {
      expect(
        replyIsForAnotherNumber(
            'Recommendation for 0722000111 submitted successfully', 712345678),
        isTrue,
      );
      expect(
        replyIsForAnotherNumber(
            'Recommendation for 0110000111 submitted successfully', 712345678),
        isTrue,
      );
    });

    test('a reply naming no number, or a reference, is not', () {
      expect(replyIsForAnotherNumber('Request submitted', 712345678), isFalse);
      expect(
        replyIsForAnotherNumber(
            'Ref 712000111 submitted successfully', 712345678),
        isFalse,
        reason: 'no 0 or 254 in front: not a phone number',
      );
      expect(
        replyIsForAnotherNumber(
            'Recommendation for 0722000111 submitted successfully', 0),
        isFalse,
        reason: 'no number in the dialed code',
      );
    });

    test('both numbers named, one of them this one: this reply', () {
      expect(
        replyIsForAnotherNumber(
            'Recommendation for 0712345678 by agent 0722000111 submitted',
            712345678),
        isFalse,
      );
    });
  });

  group('transactionStatus', () {
    final h = Stage0Harness();
    setUpAll(Stage0Harness.setUpAllOnce);
    tearDownAll(Stage0Harness.tearDownAllOnce);
    setUp(() => h.setUp());
    tearDown(h.tearDown);

    TransactionController controller() => TransactionController(
          sharedPreferencesService: SharedPreferencesService(),
          startConfirmationTimer: false,
        );

    test("another customer's success is not this customer's", () async {
      final response = [
        'Recommendation for 0722000111 submitted successfully',
        TransactionStatuses.done,
      ];
      final status = await controller()
          .transactionStatus(response, dialedNumber: 712345678);

      expect(status, TransactionStatuses.error);
      expect(response[0], startsWith('No reply for this number (0712345678)'));
      expect(response[0], contains('0722000111'));
      expect(
        isAmbiguousTransactionOutcome(
            status: status, reply: response[0].toString()),
        isTrue,
        reason: 'unknown outcome, like no reply',
      );
    });

    test("this customer's success still counts", () async {
      final status = await controller().transactionStatus(
        ['Recommendation for 0712345678 submitted successfully', ''],
        dialedNumber: 712345678,
      );
      expect(status, TransactionStatuses.successfulPending);
    });
  });
}
