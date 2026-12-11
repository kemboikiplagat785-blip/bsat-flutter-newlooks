// A free reward bundle follows the forwarding rules like any payment of its
// amount: forwarded with the amount, name and number, never dialed on the
// phone that has the rule. Synthetic data.
import 'package:bsat/controllers/transaction_controller.dart';
import 'package:bsat/services/sms_sevice.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/reward_message.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/stage0_harness.dart';

const _number = 712345678;

void main() {
  test('the job message reads like a payment, and is marked', () {
    final at = DateTime(2026, 12, 11, 14, 5);
    final code = rewardBundleCode(at);
    final body = rewardBundleMessage(
        code: code, amount: 20, name: 'HABIBA MWANGENE', number: _number, at: at);
    expect(code, matches(RegExp(r'^RW\d{8}$')));
    expect(getMpesaCode(body), code);
    expect(getAmount(body), 20);
    expect(extract9DigitNumber(body), _number);
    expect(getName(body).trim(), 'HABIBA MWANGENE');
    expect(isRewardBundleMessage(body), isTrue);
    expect(isRewardBundleMessage('$code Confirmed. Ksh20.00 received'), isFalse);
  });

  group('dialReward', () {
    final h = Stage0Harness();
    setUpAll(Stage0Harness.setUpAllOnce);
    tearDownAll(Stage0Harness.tearDownAllOnce);
    setUp(() => h.setUp(prefs: {'user_device_name': 'Phone A'}));
    tearDown(h.tearDown);

    test('an amount forwarded to Phone B is forwarded, not dialed here',
        () async {
      final db = await h.db;
      final offerId = await db.insert('ussdCodes', {
        'amount': 20,
        'fromSim': -1,
        'dialSim': 0,
        'canRetry': 1,
        'isAdvanced': 0,
        'enabled': 1,
        'offerName': '1GB 1hr',
      });
      await db.insert('clients', {
        'firstName': 'HABIBA',
        'lastName': 'MWANGENE',
        'phoneNumber': '0$_number',
        'createdAt': DateTime.now().millisecondsSinceEpoch,
      });
      // Phone B is paused: nothing is sent, the free bundle waits for it.
      await db.insert('forwardingDevices', {
        'device_name': 'Phone B',
        'device_id': 'device-b',
        'owner_email': 'owner@example.test',
        'amounts_to_forward': '[20]',
        'paused': 1,
      });

      final result = await TransactionController(sqliteService: SQLiteService())
          .dialReward(_number, offerId);

      expect(result.status, TransactionStatuses.forwardedPending);
      final row = (await db.query('transactions',
              where: 'id = ?', whereArgs: [result.transactionId]))
          .single;
      expect(row['source'], 'reward');
      expect(row['amount'], 20);
      expect(row['number'], _number);
      expect(row['status'], TransactionStatuses.paused);
      expect(row['initialMessage'], contains('HABIBA MWANGENE'));
      expect(isRewardBundleMessage(row['initialMessage'] as String), isTrue);
      expect(row['ussdDialed'] ?? '', isNot(contains('*180*')),
          reason: 'never dialed on Phone A');
    });
  });
}
