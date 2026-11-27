// A customer who paid 20 and is asked to top up to 22 sends the top-up in
// parts (1, then 1): the parts add up, and 22 is dialed once they reach it.
// Synthetic data only.
import 'package:bsat/controllers/transaction_controller.dart';
import 'package:bsat/services/payments.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/utils/constants.dart';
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

  @override
  Future<void> processReply(
    int number,
    String transactionStatus,
    String firstName,
    String lastName,
    int amount, {
    String? transactionKey,
  }) async {}
}

String _paid(String code, int ksh) => '$code Confirmed. Ksh$ksh.00 received '
    'from JOHN DOE 0712345678 on 1/1/26 at 10:00 AM. SYNTHETIC TEST MESSAGE.';

void main() {
  final h = Stage0Harness();

  setUpAll(Stage0Harness.setUpAllOnce);
  tearDownAll(Stage0Harness.tearDownAllOnce);
  tearDown(h.tearDown);

  late TransactionController controller;
  final dials = <int>[];

  setUp(() async {
    dials.clear();
    await h.setUp(prefs: {'offers_might_have_changed': false});
    controller = _NoCustomerSmsController();
    final db = await h.db;
    final offer22 = await db.insert('ussdCodes', {
      'amount': 22,
      'offerName': 'Ksh 22',
      'fromSim': -1,
      'dialSim': 0,
      'canRetry': 1,
      'isAdvanced': 0,
      'enabled': 1,
    });
    await db.insert('ussdCodeVariants', {
      'ussdCodeId': offer22,
      'code': '*180*5*2*n*22*1#',
    });
  });

  Future<int> seedOriginal(Map<String, Object?> values) async =>
      (await h.db).insert('transactions', {
        'transactionId': 'SJK1ORIG20',
        'initialMessage': _paid('SJK1ORIG20', 20),
        'amount': 20,
        'number': 712345678,
        'source': 'JOHN DOE',
        'canRetry': 0,
        'timeStamp': DateTime.now().millisecondsSinceEpoch,
        ...values,
      });

  // Dialing goes through the real USSD plugin, which stops at its SIM list
  // off Android: reaching it is the dial. The offer looked up last before it
  // is the amount dialed.
  Future<void> pay(String code, int ksh) async {
    final logs = <String>[];
    final original = debugPrint;
    debugPrint = (message, {wrapWidth}) => logs.add(message ?? '');
    try {
      await h.capture(
          () => controller.makeTransactionGivenSmsBody(_paid(code, ksh)));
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

  List<int> dialed22() => dials.where((a) => a == 22).toList();

  test('asked to top up 2 to reach 22: 1 then 1 dials 22 once', () async {
    await seedOriginal({
      'status': TransactionStatuses.secondAttempt,
      'awaitingTopUp': 1,
      'requiredTopUp': 2,
      'targetAmount': 22,
    });

    await pay('SJK1PART01', 1);
    expect(dialed22(), isEmpty, reason: '21 is not yet 22');

    await pay('SJK1PART02', 1);
    expect(dials, [22]);
  });

  test('the same part SMS seen twice counts once', () async {
    final id = await seedOriginal({
      'status': TransactionStatuses.secondAttempt,
      'awaitingTopUp': 1,
      'requiredTopUp': 2,
      'targetAmount': 22,
    });

    await pay('SJK1PART01', 1);
    await pay('SJK1PART01', 1);
    expect(dials, isEmpty);
    final row = (await (await h.db)
            .query('transactions', where: 'id = ?', whereArgs: [id]))
        .single;
    expect(row['amount'], 21);
    expect(row['requiredTopUp'], 1);

    await pay('SJK1PART02', 1);
    expect(dials, [22]);
  });

  test('three parts: owing 2, paid 1 then... 1 dials 22, an extra 1 does '
      'not dial again', () async {
    await seedOriginal({
      'status': TransactionStatuses.unavailableOffer,
      'amount': 19,
      'awaitingTopUp': 1,
      'requiredTopUp': 3,
      'targetAmount': 22,
    });

    await pay('SJK1PART01', 1);
    await pay('SJK1PART02', 1);
    expect(dials, isEmpty, reason: '21 is not yet 22');
    await pay('SJK1PART03', 1);
    expect(dials, [22]);
  });

  test('no top-up asked for: 20, 1 and 1 still add up to 22', () async {
    await seedOriginal({'status': TransactionStatuses.unavailableOffer});

    await pay('SJK1PART01', 1);
    expect(dialed22(), isEmpty);

    await pay('SJK1PART02', 1);
    expect(dialed22(), hasLength(1));
  });

  test('the exact top-up of 2 dials 22', () async {
    await seedOriginal({
      'status': TransactionStatuses.secondAttempt,
      'awaitingTopUp': 1,
      'requiredTopUp': 2,
      'targetAmount': 22,
    });

    await pay('SJK1TOPUP2', 2);
    expect(dialed22(), hasLength(1));
  });
}
