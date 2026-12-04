// A masked M-PESA number (0712***678) is replaced by the full number of the
// client in My clients whose number and name fit it, whatever format the
// client's number was saved in. Synthetic data only.
import 'package:bsat/controllers/transaction_controller.dart';
import 'package:bsat/models/transaction_message.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/services/sms_sevice.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/stage0_harness.dart';
import 'support/stage1_fakes.dart';

void main() {
  final h = Stage0Harness();
  setUpAll(Stage0Harness.setUpAllOnce);
  tearDownAll(Stage0Harness.tearDownAllOnce);
  setUp(() => h.setUp());
  tearDown(h.tearDown);

  Future<void> client(String first, String last, String phone) async {
    await (await h.db).insert('clients', {
      'firstName': first,
      'lastName': last,
      'phoneNumber': phone,
      'createdAt': DateTime(2026, 12, 1).millisecondsSinceEpoch,
      'noOfPurchases': 1,
    });
  }

  TransactionMessage masked(String number, String name) => TransactionMessage(
        body: 'TLA0000001 Confirmed. You have received Ksh20.00 from $name '
            '$number on 4/12/26 at 10:00 AM. SYNTHETIC TEST MESSAGE ONLY.',
        address: 'MPESA',
      );

  for (final saved in ['0712345678', '254712345678', '+254712345678',
    '712345678']) {
    test('finds a client saved as $saved', () async {
      await client('Jane', 'Doe', saved);
      final found =
          await getMaskedPhoneNumber(masked('0712***678', 'JANE DOE'));
      expect(found?.formattedPhone, '0712345678');
      expect(found?.phoneNumber, '0712345678');
    });
  }

  test('a masked number needs the name to agree', () async {
    await client('Jane', 'Doe', '0712345678');
    expect(await getMaskedPhoneNumber(masked('0712***678', 'PETER OTIENO')),
        isNull);
  });

  test('two clients fit the mask: the one with the same name is used',
      () async {
    await client('Peter', 'Otieno', '0712999678');
    await client('Jane', 'Doe', '0712345678');
    final found = await getMaskedPhoneNumber(masked('0712***678', 'JANE DOE'));
    expect(found?.formattedPhone, '0712345678');
  });

  test('the unmasked message carries the full number', () {
    final body = masked('0712***678', 'JANE DOE').body!;
    final unmasked = unmaskNumberInMessage('0712345678', body);
    expect(unmasked, contains('0712345678'));
    expect(unmasked, isNot(contains('***')));
    expect(extract9DigitNumber(unmasked!), 712345678);
  });

  test('while BSAT is paused, a masked payment is kept with the full number',
      () async {
    await client('Jane', 'Doe', '254712345678');
    await SharedPreferencesService().setBsatPaused(true);
    final controller = TransactionController(
      sqliteService: SQLiteService(),
      forwardingTransport: RecordingForwardingTransport(),
      startConfirmationTimer: false,
    );
    await h.capture(() => controller.makeTransactionGivenSmsBody(
        masked('0712***678', 'JANE DOE').body!,
        address: 'MPESA'));
    final rows = await (await h.db).query('transactions');
    expect(rows.length, 1);
    expect(rows.single['status'], TransactionStatuses.paused);
    expect(rows.single['number'], 712345678);
    expect(rows.single['initialMessage'].toString(), contains('0712345678'));
    expect(rows.single['initialMessage'].toString(), isNot(contains('***')));
  });
}
