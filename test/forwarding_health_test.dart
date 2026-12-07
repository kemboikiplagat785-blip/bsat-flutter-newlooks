// Forwarded results that do not get through between paired phones: Phone B
// sends a result it never sent, and both phones tell the user when the
// phones themselves keep a result from getting through. Synthetic data only.
import 'package:bsat/controllers/transaction_controller.dart';
import 'package:bsat/services/payments.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/stage0_harness.dart';

class _Paid extends PaymentOps {
  @override
  Future<bool> hasActiveSubscription() async => true;
}

void main() {
  final h = Stage0Harness();

  setUpAll(Stage0Harness.setUpAllOnce);
  tearDownAll(Stage0Harness.tearDownAllOnce);
  tearDown(h.tearDown);

  late TransactionController controller;

  Future<void> setUpAs(String device) async {
    await h.setUp(prefs: {'user_device_name': device});
    controller = TransactionController(
      paymentOps: _Paid(),
      sharedPreferencesService: SharedPreferencesService(),
      startConfirmationTimer: false,
    );
  }

  Future<int> insertRow({
    required String status,
    String jobId = 'job-1',
    String? sender,
    String? recipient,
    Duration age = Duration.zero,
    int awaitingTopUp = 0,
  }) async =>
      (await h.db).insert('transactions', {
        'transactionId': 'SJK1HLTH01',
        'initialMessage': 'SYNTHETIC TEST MESSAGE',
        'amount': 50,
        'number': 712345678,
        'source': 'JOHN DOE',
        'canRetry': 0,
        'status': status,
        'awaitingTopUp': awaitingTopUp,
        'forwardingJobId': jobId,
        'forwardingSenderDeviceName': sender,
        'forwardingRecipientDeviceName': recipient,
        'timeStamp': DateTime.now().subtract(age).millisecondsSinceEpoch,
      });

  Future<List<Map<String, Object?>>> queued() async =>
      (await h.db).query('forwardingConfirmations');

  Future<void> check() =>
      h.capture(() => controller.checkForwardingHealth(force: true));

  group('Phone B', () {
    setUp(() => setUpAs('Phone B'));

    test('a sold job whose result never went to Phone A is sent', () async {
      await insertRow(
          status: TransactionStatuses.doneConfirmed, sender: 'Phone A');

      await check();

      final rows = await queued();
      expect(rows.single['forwardingJobId'], 'job-1');
      expect(rows.single['recipientDeviceName'], 'Phone A');
      expect(rows.single['resultStatus'], TransactionStatuses.doneConfirmed);
    });

    test('a Pata Twice result goes as Pata Twice', () async {
      await insertRow(status: TransactionStatuses.pataTwice, sender: 'Phone A');

      await check();

      expect((await queued()).single['resultStatus'],
          TransactionStatuses.pataTwice);
    });

    test('a result Phone A receipted is not sent again', () async {
      await insertRow(
          status: TransactionStatuses.doneConfirmed, sender: 'Phone A');
      await SQLiteService().queueForwardingConfirmation(
        forwardingJobId: 'job-1',
        recipientDeviceName: 'Phone A',
      );
      await SQLiteService().acknowledgeForwardingConfirmation('job-1');

      await check();

      expect(await queued(), isEmpty);
    });

    test('a job not yet sold, or from yesterday, is left alone', () async {
      await insertRow(status: TransactionStatuses.error, sender: 'Phone A');
      await insertRow(
        status: TransactionStatuses.doneConfirmed,
        jobId: 'job-2',
        sender: 'Phone A',
        age: const Duration(hours: 25),
      );

      await check();

      expect(await queued(), isEmpty);
    });

    test('a result Phone A has not receipted for long is reported once',
        () async {
      final id = await insertRow(
          status: TransactionStatuses.doneConfirmed, sender: 'Phone A');
      await SQLiteService().queueForwardingConfirmation(
        forwardingJobId: 'job-1',
        recipientDeviceName: 'Phone A',
      );
      await SQLiteService().scheduleForwardingConfirmationRetry(
        'job-1',
        attempt: TransactionController.forwardingConfirmationAlertAttempts,
        nextAttemptAt: DateTime.now()
            .add(const Duration(minutes: 5))
            .millisecondsSinceEpoch,
      );

      await check();

      final row = (await (await h.db)
              .query('transactions', where: 'id = ?', whereArgs: [id]))
          .single;
      expect(row['forwardingProblemNotifiedAt'], isNotNull);
    });
  });

  group('Phone A', () {
    setUp(() => setUpAs('Phone A'));

    Future<Object?> notifiedAt(int id) async => (await (await h.db)
            .query('transactions', where: 'id = ?', whereArgs: [id]))
        .single['forwardingProblemNotifiedAt'];

    test('a job Phone B has not confirmed after 15 minutes is reported',
        () async {
      final stuck = await insertRow(
        status: TransactionStatuses.forwardedPending,
        sender: 'Phone A',
        recipient: 'Phone B',
        age: const Duration(minutes: 20),
      );
      final recent = await insertRow(
        status: TransactionStatuses.forwardedPending,
        jobId: 'job-2',
        sender: 'Phone A',
        recipient: 'Phone B',
        age: const Duration(minutes: 5),
      );
      final waitingForTopUp = await insertRow(
        status: TransactionStatuses.forwardedPending,
        jobId: 'job-3',
        sender: 'Phone A',
        recipient: 'Phone B',
        age: const Duration(minutes: 20),
        awaitingTopUp: 1,
      );

      await check();

      expect(await notifiedAt(stuck), isNotNull);
      expect(await notifiedAt(recent), isNull);
      expect(await notifiedAt(waitingForTopUp), isNull);
    });

    test("its own confirmed row is never sent to itself", () async {
      await insertRow(
        status: TransactionStatuses.doneConfirmed,
        sender: 'Phone A',
        recipient: 'Phone B',
      );

      await check();

      expect(await queued(), isEmpty);
    });
  });
}
