// Bingwa repeat purchases: Safaricom pays commission only on a customer's
// first recommendation of the day, so a Bingwa (*180*) offer with a repeat
// fee holds a second same-day purchase of that offer as Second Attempt until
// the customer adds the fee, or until midnight. Synthetic data only.
import 'package:bsat/controllers/transaction_controller.dart';
import 'package:bsat/models/transaction_message.dart';
import 'package:bsat/services/payments.dart';
import 'package:bsat/services/sms_sevice.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/services/sqlite_service.dart';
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

  group('forwarded from Phone A (this is Phone B)', () {
    Future<void> receive(String code, int ksh, {bool feePaid = false}) => run(
          () => controller.makeTransactionGivenSmsBody(
            feePaid ? markRepeatFeePaid(_paid(code, ksh)) : _paid(code, ksh),
            forwardingJobId: 'job-$code${feePaid ? '-paid' : ''}',
            forwardingSenderDeviceName: 'Phone A',
          ),
        );

    test('a repeat is held, and Phone A is told the fee to ask for', () async {
      await seedSale();

      await receive('SJK1REPT20', 20);

      expect(dials, isEmpty, reason: 'not dialed');
      final row = await rowFor('SJK1REPT20');
      expect(row['status'], TransactionStatuses.secondAttempt);
      expect(isRepeatPurchaseHold(row['ussdReply']?.toString()), isTrue);
      expect(row['forwardingJobId'], 'job-SJK1REPT20');
      expect(controller.replies, isEmpty,
          reason: 'Phone A replies to the customer');
      final report = (await (await h.db).query('forwardingConfirmations'))
          .single;
      expect(report['forwardingJobId'], 'job-SJK1REPT20');
      expect(report['recipientDeviceName'], 'Phone A');
      expect(report['resultStatus'], TransactionStatuses.secondAttempt);
      expect(report['requiredTopUp'], 1);
      expect(report['targetAmount'], 21);
    });

    test('the payment sent back with its fee paid is dialed', () async {
      await seedSale();
      await receive('SJK1REPT20', 20);

      await receive('SJK1REPT20', 20, feePaid: true);

      expect(dials, [20]);
    });

    test('a repeat of an offer without a fee is dialed', () async {
      await (await h.db).update('ussdCodes', {'repeatFee': null},
          where: 'id = ?', whereArgs: [offer20]);
      await seedSale();

      await receive('SJK1REPT20', 20);

      expect(dials, [20]);
    });
  });

  group('held by Phone B (this is Phone A)', () {
    Future<int> seedForwardedHold({int hoursAgo = 0}) async =>
        (await h.db).insert('transactions', {
          'transactionId': 'SJK1REPT20',
          'initialMessage': _paid('SJK1REPT20', 20),
          'amount': 20,
          'number': _number,
          'source': 'JOHN DOE',
          'canRetry': 0,
          'status': TransactionStatuses.secondAttempt,
          'ussdReply': repeatPurchaseHoldReply(amount: 20, fee: 1),
          'awaitingTopUp': 1,
          'requiredTopUp': 1,
          'targetAmount': 21,
          'forwardingJobId': 'job-old',
          'forwardingSenderDeviceName': 'Phone A',
          'forwardingRecipientDeviceName': 'Phone B',
          'timeStamp': DateTime.now()
              .subtract(Duration(hours: hoursAgo))
              .millisecondsSinceEpoch,
        });

    test('the fee sends the payment back to Phone B, marked paid', () async {
      await seedForwardedHold();

      await pay('SJK1FEE001', 1);

      expect(dials, isEmpty, reason: 'Phone B sells it');
      final row = await rowFor('SJK1REPT20');
      expect(isRepeatFeePaidMessage(row['initialMessage']?.toString()), isTrue);
      expect(repeatFeeOfMessage(row['initialMessage']?.toString()), 1,
          reason: 'Phone B records the fee with its sale');
      expect(row['repeatFeePaid'], 1);
      expect(row['awaitingTopUp'], 0);
      expect(row['forwardingRecipientDeviceName'], 'Phone B');
      expect(row['forwardingJobId'], isNot('job-old'),
          reason: 'a new job: Phone B completed the old one');
      expect(row['status'], isNot(TransactionStatuses.pataTwice),
          reason: 'Pata Twice is the selling phone\'s category');
    });

    test('at midnight it goes back to Phone B, not dialed here', () async {
      await seedForwardedHold(hoursAgo: 1);

      await run(() => controller.autoScheduleFailedRecommendations(
            repeatPurchasesOnly: true,
          ));

      expect(dials, isEmpty);
      final row = await rowFor('SJK1REPT20');
      expect(row['initialMessage'].toString(),
          startsWith("Yesterday's transaction redone: "));
      expect(row['repeatFeePaid'], isNot(1));
    });

    test("Phone B leaves its forwarded hold to Phone A at midnight", () async {
      final id = await seedForwardedHold(hoursAgo: 1);
      await (await h.db).update(
          'transactions', {'forwardingRecipientDeviceName': null},
          where: 'id = ?', whereArgs: [id]);

      await run(() => controller.autoScheduleFailedRecommendations(
            repeatPurchasesOnly: true,
          ));

      expect(dials, isEmpty);
      expect((await rowFor('SJK1REPT20'))['status'],
          TransactionStatuses.secondAttempt);
    });
  });

  test('a payment combined with the next one is recorded as combined',
      () async {
    await pay('SJK1PART05', 5);
    expect(dials, isEmpty, reason: 'no offer for 5');

    await pay('SJK1PART15', 15);

    expect(dials, [20], reason: '5 + 15 sold as 20');
    final db = await h.db;
    expect(
        await db.query('transactions',
            where: 'transactionId = ?', whereArgs: ['SJK1PART05']),
        isEmpty);
    final record = (await db.query('deletedTransactions',
            where: 'transactionId = ?', whereArgs: ['SJK1PART05']))
        .single;
    expect(record['status'], SQLiteService.combinedTransactionStatus);
  });

  group('fee-paid mark', () {
    test('carries the fee, and the payment still reads as before', () {
      final marked = markRepeatFeePaid(_paid('SJK1REPT20', 20), fee: 2);
      expect(isRepeatFeePaidMessage(marked), isTrue);
      expect(repeatFeeOfMessage(marked), 2);
      expect(markRepeatFeePaid(marked, fee: 2), marked);
      expect(getAmount(marked), 20);
      expect(getMpesaCode(marked), 'SJK1REPT20');
      expect(extract9DigitNumber(marked), _number);
    });

    test('a mark without a fee is still a paid repeat', () {
      final marked = markRepeatFeePaid(_paid('SJK1REPT20', 20));
      expect(isRepeatFeePaidMessage(marked), isTrue);
      expect(repeatFeeOfMessage(marked), isNull);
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

  group('one payment, one row', () {
    // Safaricom's answer to the sale of a repeat purchase.
    const noCommission = 'You have successfully recommended Sh20=250MB,24hr '
        'to 0712345678. You will not earn commission for this recommendation '
        'as the number has already been recommended today.';
    final holdReply = repeatPurchaseHoldReply(amount: 20, fee: 1);

    Future<int> insertRow(Map<String, Object?> values) async =>
        (await h.db).insert('transactions', {
          'transactionId': 'SJK1REPT20',
          'amount': 20,
          'number': _number,
          'source': 'JOHN DOE',
          'canRetry': 0,
          'simSubId': 0,
          'smsDate': '1/1/26',
          'smsTime': '10:00 AM',
          'ussdDialed': '',
          'ussdReply': '',
          'targetOfferId': offer20,
          'timeStamp': DateTime.now().millisecondsSinceEpoch,
          ...values,
        });

    // The held row after the race: it took the confirmation of its sale.
    Future<int> heldThatTookTheConfirmation() => insertRow({
          'initialMessage': _paid('SJK1REPT20', 20),
          'status': TransactionStatuses.pataTwice,
          'ussdReply': '$noCommission\n•\n$holdReply',
          'repeatFeePaid': 1,
          'awaitingTopUp': 1,
        });

    // The redo that sold it.
    Future<int> sale({String status = TransactionStatuses.pataTwice}) =>
        insertRow({
          'initialMessage': markRepeatFeePaid(_paid('SJK1REPT20', 20), fee: 1),
          'status': status,
          'ussdReply': 'You have successfully recommended',
          'ussdDialed': '*180*5*2*0712345678*2*1#',
        });

    Future<List<Map<String, Object?>>> rows() async => (await h.db).query(
        'transactions',
        where: 'transactionId = ?',
        whereArgs: ['SJK1REPT20']);

    test("Safaricom's confirmation never lands on the held row", () async {
      await seedSale();
      await pay('SJK1REPT20', 20);
      final held = await rowFor('SJK1REPT20');
      // The redo selling it, still waiting for Safaricom.
      await sale(status: TransactionStatuses.successfulPending);

      await h.capture(() => controller.updateWithMessage(
            TransactionMessage(
              body: noCommission,
              date: DateTime.now().millisecondsSinceEpoch,
            ),
            notifyReplies: false,
          ));

      final after = (await h.db).query('transactions',
          where: 'id = ?', whereArgs: [held['id']]);
      final heldAfter = (await after).single;
      expect(heldAfter['status'], TransactionStatuses.secondAttempt);
      expect(heldAfter['ussdReply'], held['ussdReply']);
    });

    test('a held row that took the confirmation is still replaced by its sale',
        () async {
      final heldId = await heldThatTookTheConfirmation();
      final saleId = await sale(status: TransactionStatuses.successfulPending);

      await controller.purgeAndMerge(saleId, heldId);

      final left = await rows();
      expect(left, hasLength(1));
      expect(left.single['id'], heldId);
      expect(left.single['status'], TransactionStatuses.pataTwice,
          reason: "the confirmation it took is the sale's");
      final reply = left.single['ussdReply'].toString();
      expect(reply, contains('You will not earn commission'));
      expect(reply, isNot(contains('Not dialed')));
    });

    test('two rows left by earlier versions are merged into one', () async {
      final heldId = await heldThatTookTheConfirmation();
      await sale();

      expect(await controller.mergeSplitRepeatPurchases(), 1);

      final left = await rows();
      expect(left, hasLength(1));
      expect(left.single['id'], heldId);
      expect(left.single['status'], TransactionStatuses.pataTwice);
      expect(left.single['repeatFeePaid'], 1);
      expect(left.single['awaitingTopUp'], 0);
      expect(left.single['repeatFeeAmount'], 1);
      expect(await controller.mergeSplitRepeatPurchases(), 0,
          reason: 'nothing left to merge');
    });

    test('a held repeat purchase still waiting is left alone', () async {
      await insertRow({
        'initialMessage': _paid('SJK1REPT20', 20),
        'status': TransactionStatuses.secondAttempt,
        'ussdReply': holdReply,
        'awaitingTopUp': 1,
      });

      expect(await controller.mergeSplitRepeatPurchases(), 0);
      expect(await rows(), hasLength(1));
    });

    test('the sale keeps only real replies', () {
      expect(
        soldRepeatPurchaseReply('Sold', '$noCommission\n•\n$holdReply'),
        'Sold\n•\n$noCommission',
      );
      expect(isUndialedRepeatHold(holdReply), isTrue);
      expect(
        isUndialedRepeatHold(
            'Repeat purchase sold at midnight: forwarding to Phone B'),
        isFalse,
      );
    });
  });
}
