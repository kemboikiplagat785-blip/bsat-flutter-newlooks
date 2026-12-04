// Home screen → Resume: payments kept as Paused while BSAT was paused on this
// phone are retried. Synthetic data only; the retries themselves are refused
// by the harness (no USSD is answered), so these tests check which payments
// are picked.
import 'package:bsat/controllers/transaction_controller.dart';
import 'package:bsat/services/phone_service.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/stage0_harness.dart';
import 'support/stage1_fakes.dart';

const _kept = 'BSAT was paused on this phone. It is retried when you resume.';
const _keptBefore =
    'BSAT was paused on this phone. Retry it from History when you resume.';
const _minute = 60 * 1000;

void main() {
  final h = Stage0Harness();
  setUpAll(Stage0Harness.setUpAllOnce);
  tearDownAll(Stage0Harness.tearDownAllOnce);
  tearDown(h.tearDown);

  late TransactionController controller;

  setUp(() async {
    await h.setUp(prefs: {'user_device_name': 'Phone A'});
    controller = TransactionController(
      sqliteService: SQLiteService(),
      forwardingTransport: RecordingForwardingTransport(),
      startConfirmationTimer: false,
    );
  });

  Future<int> payment({
    required int at,
    String status = TransactionStatuses.paused,
    String reply = _kept,
    int? targetOfferId,
    String code = 'SJK1PAUSE1',
  }) async =>
      (await h.db).insert('transactions', {
        'initialMessage': '$code Confirmed. Ksh50.00 received from JOHN DOE '
            '0712345678. SYNTHETIC TEST MESSAGE ONLY.',
        'transactionId': code,
        'number': 712345678,
        'amount': 50,
        'date': 'today',
        'time': '12:00',
        'smsDate': 'today',
        'smsTime': '12:00',
        'ussdDialed': '',
        'ussdReply': reply,
        'simSubId': -1,
        'source': 'JOHN DOE',
        'status': status,
        'canRetry': 0,
        'timeStamp': at,
        if (targetOfferId != null) 'targetOfferId': targetOfferId,
      });

  test('retries only the payments kept by this pause, including ones saved '
      'by the previous app version', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final pausedAt = now - 30 * _minute;
    await payment(at: pausedAt + _minute, code: 'SJK1PAUSE1');
    await payment(at: pausedAt + 2 * _minute,
        reply: _keptBefore, code: 'SJK1PAUSE2');
    // Kept by an earlier pause, before this one began.
    await payment(at: pausedAt - 60 * _minute, code: 'SJK1PAUSE3');
    // Paused for another reason: its offer is paused.
    await payment(at: pausedAt + 3 * _minute,
        reply: 'Offer is paused', targetOfferId: 4, code: 'SJK1PAUSE4');
    // Not paused at all.
    await payment(at: pausedAt + 4 * _minute,
        status: TransactionStatuses.error, code: 'SJK1PAUSE5');

    final retrying = await h.capture(() => controller
        .retryBsatPausedTransactions(
            pausedAt: DateTime.fromMillisecondsSinceEpoch(pausedAt)));

    expect(retrying, 2);
  });

  test('nothing is retried while BSAT is still paused', () async {
    await SharedPreferencesService().setBsatPaused(true);
    final now = DateTime.now().millisecondsSinceEpoch;
    await payment(at: now - _minute);

    expect(
        await controller.retryBsatPausedTransactions(
            pausedAt: DateTime.fromMillisecondsSinceEpoch(now - 10 * _minute)),
        0);
    h.expectNoExternalEffects();
  });

  test('with no pause time saved, only the last 24 hours are retried',
      () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await payment(at: now - 2 * 60 * _minute, code: 'SJK1PAUSE1');
    await payment(at: now - 30 * 60 * _minute, code: 'SJK1PAUSE2');

    expect(
        await h.capture(() => controller.retryBsatPausedTransactions()), 1);
  });

  test('an older payment whose retry the pause stopped is retried on resume',
      () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final pausedAt = now - 30 * _minute;
    // Came in yesterday; its retry was stopped by this pause.
    final id = await payment(at: now - 26 * 60 * _minute, code: 'SJK1PAUSE6');
    await (await h.db).update('transactions', {'retryStartedAt': now - _minute},
        where: 'id = ?', whereArgs: [id]);

    expect(
        await h.capture(() => controller.retryBsatPausedTransactions(
            pausedAt: DateTime.fromMillisecondsSinceEpoch(pausedAt))),
        1);
  });

  test('while paused, a customer dial is not made, whichever way it dials',
      () async {
    await SharedPreferencesService().setBsatPaused(true);
    final phone = PhoneService();

    final stopped =
        await phone.makeMyRequest('*180*5*2*0712345678*1*1#', 1,
            stopIfPaused: true);
    expect(PhoneService.isPausedResult(stopped), isTrue);
    expect(stopped[1], TransactionStatuses.paused);
    expect(await controller.transactionStatus(stopped),
        TransactionStatuses.paused);

    final advanced = await phone.makeAdvancedRequest(
        '*180*5*2*0712345678*1*1#', 1,
        stopIfPaused: true);
    expect(PhoneService.isPausedResult(advanced), isTrue);

    final oneCall = await phone.makeOneCallRequest(
        '*180*5*2*0712345678*1*1#', 1,
        stopIfPaused: true);
    expect(PhoneService.isPausedResult(oneCall), isTrue);
    h.expectNoExternalEffects();
  });
}
