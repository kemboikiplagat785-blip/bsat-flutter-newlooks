// Check transactions cards: which are green, what message and number they
// show for masked SMS, and when they auto-retry.
import 'package:another_telephony/telephony.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/services/unprocessed_sms_retry.dart';
import 'package:bsat/utils/constants.dart';
import 'package:flutter_test/flutter_test.dart';

const _plain = 'SJK1ABC234 Confirmed. You have received Ksh50.00 from '
    'JOHN DOE 0712345678 on 14/11/26 at 9:15 AM';
const _masked = 'SJK1ABC234 Confirmed. You have received Ksh50.00 from '
    'JOHN DOE 0712***678 on 14/11/26 at 9:15 AM';
const _unmasked = 'SJK1ABC234 Confirmed. You have received Ksh50.00 from '
    'JOHN DOE 0712345678 on 14/11/26 at 9:15 AM';

final _arrived = DateTime(2026, 11, 14, 9, 15);

UnprocessedSmsItem _item(
  String body, {
  Map<String, dynamic>? transaction,
  Duration? autoRetryAfter,
}) {
  final sms = SmsMessage.fromMap(
    {
      'address': 'MPESA',
      'body': body,
      'date': '${_arrived.millisecondsSinceEpoch}',
    },
    [SmsColumn.ADDRESS, SmsColumn.BODY, SmsColumn.DATE],
  );
  return autoRetryAfter == null
      ? UnprocessedSmsItem(sms: sms, code: 'SJK1ABC234', transaction: transaction)
      : UnprocessedSmsItem(
          sms: sms,
          code: 'SJK1ABC234',
          transaction: transaction,
          autoRetryAfter: autoRetryAfter,
        );
}

Map<String, dynamic> _tx(String status, String initialMessage) => {
      'id': 7,
      'transactionId': 'SJK1ABC234',
      'number': 712345678,
      'amount': 50,
      'status': status,
      'initialMessage': initialMessage,
    };

void main() {
  group('successful', () {
    test('is true for the statuses History lists as successful', () {
      for (final status in [
        TransactionStatuses.doneConfirmed,
        TransactionStatuses.successfulPending,
        TransactionStatuses.done,
        TransactionStatuses.forwardedConfirmed,
        TransactionStatuses.pataMore,
      ]) {
        expect(_item(_plain, transaction: _tx(status, _plain)).successful,
            isTrue,
            reason: status);
      }
    });

    test('is false for failures, pending forwards and unprocessed', () {
      for (final status in [
        TransactionStatuses.error,
        TransactionStatuses.secondAttempt,
        TransactionStatuses.timedOut,
        TransactionStatuses.masked,
        TransactionStatuses.forwardedPending,
      ]) {
        expect(_item(_plain, transaction: _tx(status, _plain)).successful,
            isFalse,
            reason: status);
      }
      expect(_item(_plain).successful, isFalse);
    });
  });

  group('masked numbers', () {
    test('an unmasked SMS shows itself and its number', () {
      final item = _item(_plain);
      expect(item.numberIsMasked, isFalse);
      expect(item.message, _plain);
      expect(item.phoneNumber, '0712345678');
    });

    test('a masked SMS with no transaction has no number to copy', () {
      final item = _item(_masked);
      expect(item.numberIsMasked, isTrue);
      expect(item.message, _masked);
      expect(item.phoneNumber, isEmpty);
    });

    test('a transaction that is still masked changes nothing', () {
      final item = _item(
        _masked,
        transaction: _tx(TransactionStatuses.masked, _masked),
      );
      expect(item.numberIsMasked, isTrue);
      expect(item.message, _masked);
      expect(item.phoneNumber, isEmpty);
    });

    test('once unmasked, the transaction message and number are used', () {
      final item = _item(
        _masked,
        transaction: _tx(TransactionStatuses.doneConfirmed, _unmasked),
      );
      expect(item.numberIsMasked, isFalse);
      expect(item.message, _unmasked);
      expect(item.phoneNumber, '0712345678');
    });

    test('a stored message for another code is not shown', () {
      final other = _unmasked.replaceFirst('SJK1ABC234', 'ZZZ9ZZZ999');
      final item = _item(
        _masked,
        transaction: _tx(TransactionStatuses.doneConfirmed, other),
      );
      expect(item.numberIsMasked, isTrue);
      expect(item.message, _masked);
    });
  });

  group('number from My clients', () {
    UnprocessedSmsItem withClient() => UnprocessedSmsItem(
          sms: SmsMessage.fromMap(
            {
              'address': 'MPESA',
              'body': _masked,
              'date': '${_arrived.millisecondsSinceEpoch}',
            },
            [SmsColumn.ADDRESS, SmsColumn.BODY, SmsColumn.DATE],
          ),
          code: 'SJK1ABC234',
          transaction: null,
          numberFromClients: '0712345678',
        );

    test('replaces the masked number in the message shown', () {
      final item = withClient();
      expect(item.message, _unmasked);
      expect(item.phoneNumber, '0712345678');
      // Still processed from the SMS itself, as it arrived.
      expect(item.sms.body, _masked);
    });
  });

  group('deleted from History', () {
    final record = {
      'transactionId': 'SJK1ABC234',
      'transactionRowId': 7,
      'status': TransactionStatuses.doneConfirmed,
      'amount': '50',
      'deletedAt': DateTime(2026, 11, 15, 10, 30).millisecondsSinceEpoch,
    };

    UnprocessedSmsItem deletedItem({Map<String, dynamic>? transaction}) {
      final sms = SmsMessage.fromMap(
        {
          'address': 'MPESA',
          'body': _plain,
          'date': '${_arrived.millisecondsSinceEpoch}',
        },
        [SmsColumn.ADDRESS, SmsColumn.BODY, SmsColumn.DATE],
      );
      return UnprocessedSmsItem(
        sms: sms,
        code: 'SJK1ABC234',
        transaction: transaction,
        deletedTransaction: record,
      );
    }

    test('is deleted, not unprocessed, and never auto-retries', () {
      final item = deletedItem();
      expect(item.deleted, isTrue);
      expect(item.unmatched, isFalse);
      expect(item.autoRetryAt, isNull);
      expect(item.deletedAt, DateTime(2026, 11, 15, 10, 30));
    });

    test('processed again since: the new transaction wins', () {
      final item = deletedItem(
          transaction: _tx(TransactionStatuses.doneConfirmed, _plain));
      expect(item.deleted, isFalse);
      expect(item.unmatched, isFalse);
      expect(item.successful, isTrue);
    });
  });

  group('combined with another payment', () {
    UnprocessedSmsItem withRecord(String status) => UnprocessedSmsItem(
          sms: SmsMessage.fromMap(
            {
              'address': 'MPESA',
              'body': _plain,
              'date': '${_arrived.millisecondsSinceEpoch}',
            },
            [SmsColumn.ADDRESS, SmsColumn.BODY, SmsColumn.DATE],
          ),
          code: 'SJK1ABC234',
          transaction: null,
          deletedTransaction: {
            'transactionId': 'SJK1ABC234',
            'transactionRowId': 7,
            'status': status,
            'amount': '19',
            'deletedAt': DateTime(2026, 11, 15).millisecondsSinceEpoch,
          },
        );

    test('folded into the combined sale: combined, never auto-retried', () {
      final item = withRecord(SQLiteService.combinedTransactionStatus);
      expect(item.combined, isTrue);
      expect(item.unmatched, isFalse);
      expect(item.autoRetryAt, isNull);
    });

    test('deleted by the user is not combined', () {
      expect(withRecord(TransactionStatuses.error).combined, isFalse);
    });

    test('a waiting payment that was topped up is combined', () {
      final tx = {
        ..._tx(TransactionStatuses.unavailableOffer, _plain),
        'topUpTransactionId': 'SJK1TOPUP4',
      };
      final item = _item(_plain, transaction: tx);
      expect(item.combined, isTrue);
      expect(item.autoRetryAt, isNull);
    });

    test('a part of a top-up is combined', () {
      final tx = {
        ..._tx(TransactionStatuses.unavailableOffer, _plain),
        'ussdReply': 'Top-up part SJK1ABC234: Ksh 2 added',
      };
      expect(_item(_plain, transaction: tx).combined, isTrue);
    });

    test('once the combined purchase succeeds it is green, not yellow', () {
      final tx = {
        ..._tx(TransactionStatuses.doneConfirmed, _plain),
        'topUpTransactionId': 'SJK1TOPUP4',
      };
      final item = _item(_plain, transaction: tx);
      expect(item.combined, isFalse);
      expect(item.successful, isTrue);
    });

    test('a plain failure is not combined', () {
      expect(
          _item(_plain, transaction: _tx(TransactionStatuses.error, _plain))
              .combined,
          isFalse);
    });
  });

  group('auto-retry delay', () {
    test('defaults to 20 minutes after the SMS arrived', () {
      expect(UnprocessedSmsRetry.defaultAutoRetryMinutes, 20);
      expect(
        _item(_plain).autoRetryAt,
        _arrived.add(const Duration(minutes: 20)),
      );
    });

    test('uses the chosen delay', () {
      expect(
        _item(_plain, autoRetryAfter: const Duration(minutes: 45)).autoRetryAt,
        _arrived.add(const Duration(minutes: 45)),
      );
    });

    test('a processed message never auto-retries', () {
      final item = _item(
        _plain,
        transaction: _tx(TransactionStatuses.error, _plain),
      );
      expect(item.autoRetryAt, isNull);
    });

    test('the chosen delay is kept inside the allowed range', () {
      expect(UnprocessedSmsRetry.clampAutoRetryMinutes(1),
          UnprocessedSmsRetry.minAutoRetryMinutes);
      expect(UnprocessedSmsRetry.clampAutoRetryMinutes(100000),
          UnprocessedSmsRetry.maxAutoRetryMinutes);
      expect(UnprocessedSmsRetry.clampAutoRetryMinutes(45), 45);
    });
  });
}
