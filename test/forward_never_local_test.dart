// An amount with a forwarding rule is never dialed on the phone that got the
// payment (Phone A): it goes to the paired phone, or waits. Synthetic data.
import 'package:bsat/controllers/transaction_controller.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/stage0_harness.dart';

const _amount = 100;
const _number = 712345678;
const _receipt = 'SJK1ABCD99';
const _body = '$_receipt Confirmed. Ksh$_amount.00 received from JOHN DOE '
    '0712345678 on 28/10/26 at 3:41 PM.';

void main() {
  final h = Stage0Harness();
  setUpAll(Stage0Harness.setUpAllOnce);
  tearDownAll(Stage0Harness.tearDownAllOnce);
  setUp(() => h.setUp(prefs: {'user_device_name': 'Phone A'}));
  tearDown(h.tearDown);

  TransactionController controller() =>
      TransactionController(sqliteService: SQLiteService());

  test('a paused SMS forwarding rule keeps the payment Paused, not dialed',
      () async {
    await (await h.db).insert('forwarded', {
      'numberToReceive': 722000111,
      'amounts': '[$_amount]',
      'paused': 1,
    });
    final result = await controller().forwardIfNeeded(
        _amount, _body, _body, _receipt, _number, 'JOHN DOE', false);
    expect(result.state, ForwardingAttemptState.configuredButPaused);
  });

  test('no rule at all: this phone dials it, as before', () async {
    final result = await controller().forwardIfNeeded(
        _amount, _body, _body, _receipt, _number, 'JOHN DOE', false);
    expect(result.state, ForwardingAttemptState.noConfiguration);
  });

  test('a Paused payment this phone forwarded goes back to its paired phone',
      () async {
    final db = await h.db;
    final offerId = await db.insert('ussdCodes', {
      'amount': _amount,
      'fromSim': -1,
      'dialSim': 0,
      'canRetry': 1,
      'isAdvanced': 0,
      'enabled': 1,
      'offerName': '1GB',
    });
    // Phone B is paused, so nothing is sent: the payment must wait.
    await db.insert('forwardingDevices', {
      'device_name': 'Phone B',
      'device_id': 'device-b',
      'owner_email': 'owner@example.test',
      'amounts_to_forward': '[$_amount]',
      'paused': 1,
    });
    final id = await db.insert('transactions', {
      'transactionId': _receipt,
      'initialMessage': _body,
      'amount': _amount,
      'number': _number,
      'source': 'JOHN DOE',
      'status': TransactionStatuses.paused,
      'targetOfferId': offerId,
      'ussdReply': 'Offer is outside its configured execution time.',
      'ussdDialed': '*180*5*2*0$_number*1*1#',
      'simSubId': 0,
      'canRetry': 1,
      'date': '2099-01-01',
      'timeStamp': DateTime.now().millisecondsSinceEpoch,
      'forwardingJobId': 'fwd_${_receipt}_1',
      'forwardingSenderDeviceName': 'Phone A',
      'forwardingRecipientDeviceName': 'Phone B',
      'forwardingTransport': 'lan',
    });

    await controller()
        .redoTransaction(id, '*180*5*2*0$_number*1*1#', 0, 1, '');

    final row = (await db.query('transactions',
            where: 'transactionId = ?', whereArgs: [_receipt]))
        .single;
    expect(row['status'], TransactionStatuses.paused);
    expect(row['ussdReply'], contains('Paired device forwarding'),
        reason: 'waiting for Phone B, not dialed on Phone A');
  });
}
