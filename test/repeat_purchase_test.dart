// Bingwa repeat purchases: Safaricom pays commission only on a customer's
// first recommendation of the day, so a Bingwa (*180*) offer with a repeat
// fee holds a second same-day purchase of that offer as Second Attempt until
// the customer adds the fee, or until midnight. Synthetic data only.
import 'package:bsat/controllers/transaction_controller.dart';
import 'package:bsat/services/payments.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/repeat_purchase.dart';
import 'package:bsat/utils/transaction_execution_safety.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/stage0_harness.dart';

class _PaidPaymentOps extends PaymentOps {
  @override
  Future<bool> hasActiveSubscription() async => true;
}

/// The customer's reply needs Android's SMS API.
class _NoCustomerSmsController extends TransactionController {
  _NoCustomerSmsController()
      : super(
          paymentOps: _PaidPaymentOps(),
          sharedPreferencesService: SharedPreferencesService(),
          startConfirmationTimer: false,
        );

  final replies = <String>[];

  @override
  Future<void> processReply(
    int number,
    String transactionStatus,
    String firstName,
    String lastName,
    int amount, {
    String? transactionKey,
  }) async {
    replies.add(transactionStatus);
  }
}

String _paid(String code, int ksh) => '$code Confirmed. Ksh$ksh.00 received '
    'from JOHN DOE 0712345678 on 1/1/26 at 10:00 AM. SYNTHETIC TEST MESSAGE.';

const _number = 712345678;
const _bingwaCode = '*180*5*2*n*2*1#';

void main() {
  final h = Stage0Harness();

  setUpAll(Stage0Harness.setUpAllOnce);
  tearDownAll(Stage0Harness.tearDownAllOnce);
  tearDown(h.tearDown);

  late _NoCustomerSmsController controller;
  late int offer20;
  late int offer25;
  final dials = <int>[];
  final logs = <String>[];

  Future<int> addOffer(int amount,
      {int? repeatFee, String code = _bingwaCode}) async {
    final db = await h.db;
    final id = await db.insert('ussdCodes', {
      'amount': amount,
      'offerName': 'Ksh $amount',
      'fromSim': -1,
      'dialSim': 0,
      'canRetry': 1,
      'isAdvanced': 0,
      'enabled': 1,
      'repeatFee': repeatFee,
    });
    await db.insert('ussdCodeVariants', {
      'ussdCodeId': id,
      'code': code,
    });
    return id;
  }

  setUp(() async {
    dials.clear();
    logs.clear();
    await h.setUp(prefs: {'offers_might_have_changed': false});
    controller = _NoCustomerSmsController();
    offer20 = await addOffer(20, repeatFee: 1);
    // Another bundle: its own code.
    offer25 = await addOffer(25, code: '*180*5*2*n*3*1#');
  });

  Future<int> seedSale({
    int? offerId,
    int amount = 20,
    String status = TransactionStatuses.doneConfirmed,
    DateTime? at,
    String dialed = '*180*5*2*0712345678*2*1#',
  }) async =>
      (await h.db).insert('transactions', {
        'transactionId': 'SJK1FIRST${amount.toString().padLeft(1, '0')}',
        'initialMessage': _paid('SJK1FIRST0', amount),
        'amount': amount,
        'number': _number,
        'source': 'JOHN DOE',
        'canRetry': 0,
        'status': status,
        'targetOfferId': offerId ?? offer20,
        'ussdDialed': dialed,
        'timeStamp': (at ?? DateTime.now()).millisecondsSinceEpoch,
      });

  Future<Map<String, Object?>> rowFor(String mpesaCode) async => (await (await h
              .db)
          .query('transactions',
              where: 'transactionId = ?', whereArgs: [mpesaCode]))
      .single;

  // Dialing goes through the real USSD plugin, which stops at its SIM list
  // off Android: reaching it is the dial. The offer looked up last before it
  // is the amount dialed.
  Future<void> run(Future<void> Function() body) async {
    final original = debugPrint;
    debugPrint = (message, {wrapWidth}) => logs.add(message ?? '');
    try {
      await h.capture(body);
    } on AssertionError catch (e, st) {
      if (!'$st'.contains('getSubscriptionList')) rethrow;
      final looked = logs
          .map((l) => RegExp(r'Matching ussdCodes: \[\{id: \d+, amount: (\d+)')
              .firstMatch(l))
          .whereType<RegExpMatch>()
          .last;
      dials.add(int.parse(looked.group(1)!));
    } finally {
      debugPrint = original;
    }
  }

  Future<void> pay(String code, int ksh) =>
      run(() => controller.makeTransactionGivenSmsBody(_paid(code, ksh)));

  test('a second purchase of the same Bingwa offer today is held for its fee',
      () async {
    await seedSale();

    await pay('SJK1REPT20', 20);

    expect(dials, isEmpty, reason: 'not dialed');
    final row = await rowFor('SJK1REPT20');
    expect(row['status'], TransactionStatuses.secondAttempt);
    expect(row['awaitingTopUp'], 1);
    expect(row['requiredTopUp'], 1);
    expect(row['targetAmount'], 21);
    expect(row['targetOfferId'], offer20);
    expect(isRepeatPurchaseHold(row['ussdReply']?.toString()), isTrue);
    expect(controller.replies, [TransactionStatuses.secondAttempt]);
  });

  test('paying the fee dials the offer itself, not offer plus fee', () async {
    await seedSale();
    await pay('SJK1REPT20', 20);

    await pay('SJK1FEE001', 1);

    expect(dials, [20]);
  });

  test('a fee paid in parts dials the offer once it is complete', () async {
    await (await h.db).update('ussdCodes', {'repeatFee': 2},
        where: 'id = ?', whereArgs: [offer20]);
    await seedSale();
    await pay('SJK1REPT20', 20);

    await pay('SJK1FEE001', 1);
    expect(dials, isEmpty);
    await pay('SJK1FEE002', 1);

    expect(dials, [20]);
  });

  test('paying offer plus fee at once dials the offer', () async {
    await seedSale();

    await pay('SJK1REPT21', 21);

    expect(dials, [20]);
  });

  test('offer plus fee from a customer with no sale today is not the offer',
      () async {
    await pay('SJK1REPT21', 21);

    expect(dials, isEmpty);
    expect((await rowFor('SJK1REPT21'))['status'],
        TransactionStatuses.unavailableOffer);
  });

  test("the day's first purchase is sold", () async {
    await pay('SJK1FRST20', 20);

    expect(dials, [20]);
  });

  test("yesterday's purchase does not count", () async {
    await seedSale(at: DateTime.now().subtract(const Duration(days: 1)));

    await pay('SJK1REPT20', 20);

    expect(dials, [20]);
  });

  test('another offer bought today does not count', () async {
    await seedSale(
        offerId: offer25, amount: 25, dialed: '*180*5*2*0712345678*3*1#');

    await pay('SJK1REPT20', 20);

    expect(dials, [20]);
  });

  test('a failed earlier attempt does not count', () async {
    await seedSale(status: TransactionStatuses.error);

    await pay('SJK1REPT20', 20);

    expect(dials, [20]);
  });

  test('an offer without a repeat fee is dialed, as Pata Twice', () async {
    await (await h.db).update('ussdCodes', {'repeatFee': null},
        where: 'id = ?', whereArgs: [offer20]);
    await seedSale();

    await pay('SJK1REPT20', 20);

    expect(dials, [20]);
    expect(logs.any((l) => l.contains('SJK1REPT20 KSh 20 sold as Pata Twice')),
        isTrue);
  });

  test("a first purchase of the day without a fee is not Pata Twice",
      () async {
    await (await h.db).update('ussdCodes', {'repeatFee': null},
        where: 'id = ?', whereArgs: [offer20]);

    await pay('SJK1FRST20', 20);

    expect(dials, [20]);
    expect(logs.any((l) => l.contains('sold as Pata Twice')), isFalse);
  });

  test('a fee on any *180* offer holds its repeat', () async {
    const otherCode = '*180*5*2*n*6*1#';
    final offer55 = await addOffer(55, repeatFee: 2, code: otherCode);
    await seedSale(
        offerId: offer55, amount: 55, dialed: '*180*5*2*0712345678*6*1#');

    await pay('SJK1REPT55', 55);

    expect(dials, isEmpty);
    final row = await rowFor('SJK1REPT55');
    expect(row['status'], TransactionStatuses.secondAttempt);
    expect(row['requiredTopUp'], 2);
  });

  test('a code that is not Bingwa is sold as usual', () async {
    await (await h.db).update('ussdCodeVariants', {'code': '*544*2*n#'},
        where: 'ussdCodeId = ?', whereArgs: [offer20]);
    await seedSale();

    await pay('SJK1REPT20', 20);

    expect(dials, [20]);
  });

  group('offers sharing one code are one Safaricom bundle', () {
    test('a sibling bought today makes this one a repeat', () async {
      // 55 then 58 on one code: Safaricom sees the same bundle twice.
      final offer22 = await addOffer(22, repeatFee: 2);
      await seedSale();

      await pay('SJK1REPT22', 22);

      expect(dials, isEmpty);
      final row = await rowFor('SJK1REPT22');
      expect(row['status'], TransactionStatuses.secondAttempt);
      expect(row['requiredTopUp'], 2);
      expect(row['targetAmount'], 24);
      expect(row['targetOfferId'], offer22);
    });

    test('a sale recorded without its offer still counts by amount', () async {
      final id = await seedSale();
      await (await h.db).update('transactions', {'targetOfferId': null},
          where: 'id = ?', whereArgs: [id]);

      await pay('SJK1REPT20', 20);

      expect(dials, isEmpty);
    });
  });

  group('Pata Twice', () {
    const noCommission = 'You have successfully recommended Sh20=250MB,24hr '
        'to 0712345678. You will not earn commision for this recommendation '
        'as the number has already been recommended today.';

    test("Safaricom's no-commission SMS is Pata Twice", () {
      final evidence = SafaricomTransactionEvidence.parse(noCommission);
      expect(evidence?.targetStatus, TransactionStatuses.pataTwice);
      expect(evidence?.amount, 20);
    });

    test('the same text as a USSD reply is Pata Twice, not Second Attempt',
        () async {
      expect(
        await controller.transactionStatus(
            [noCommission, TransactionStatuses.done]),
        TransactionStatuses.pataTwice,
      );
    });

    test('paying the fee marks the held row to sell as Pata Twice', () async {
      await seedSale();
      await pay('SJK1REPT20', 20);

      await pay('SJK1FEE001', 1);

      final row = await rowFor('SJK1REPT20');
      expect(row['repeatFeePaid'], 1);
      // Once sold, it settles to Pata Twice and stays there.
      await (await h.db).update('transactions',
          {'status': TransactionStatuses.doneConfirmed},
          where: 'id = ?', whereArgs: [row['id']]);
      await controller.settlePaidRepeatPurchases();
      expect((await rowFor('SJK1REPT20'))['status'],
          TransactionStatuses.pataTwice);
    });
  });

  group('at midnight', () {
    Future<int> seedHeld({required bool repeatPurchase}) async =>
        (await h.db).insert('transactions', {
          'transactionId': 'SJK1HELD20',
          'initialMessage': _paid('SJK1HELD20', 20),
          'amount': 20,
          'number': _number,
          'source': 'JOHN DOE',
          'canRetry': 0,
          'status': TransactionStatuses.secondAttempt,
          'ussdReply': repeatPurchase
              ? repeatPurchaseHoldReply(amount: 20, fee: 1)
              : 'Recommendation failed.',
          'awaitingTopUp': repeatPurchase ? 1 : 0,
          'targetOfferId': offer20,
          'timeStamp': DateTime.now()
              .subtract(const Duration(hours: 1))
              .millisecondsSinceEpoch,
        });

    test('a held repeat purchase is sold even with the setting off', () async {
      await seedHeld(repeatPurchase: true);

      await run(() => controller.autoScheduleFailedRecommendations(
            repeatPurchasesOnly: true,
          ));

      expect(dials, [20]);
    });

    test('other Second Attempts wait for the setting', () async {
      await seedHeld(repeatPurchase: false);

      await run(() => controller.autoScheduleFailedRecommendations(
            repeatPurchasesOnly: true,
          ));

      expect(dials, isEmpty);
    });
  });

  group('repeatFeeFor', () {
    test('only Bingwa codes have a repeat fee', () {
      expect(repeatFeeFor({'repeatFee': 1}, '*180*5*2*0712345678*2*1#'), 1);
      expect(repeatFeeFor({'repeatFee': 1}, '*544*2*0712345678#'), 0);
      expect(repeatFeeFor({'repeatFee': null}, '*180*5#'), 0);
      expect(repeatFeeFor({'repeatFee': 0}, '*180*5#'), 0);
      expect(repeatFeeFor(null, '*180*5#'), 0);
    });
  });
}
