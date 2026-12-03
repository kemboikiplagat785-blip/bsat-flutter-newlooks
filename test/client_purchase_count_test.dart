// A client's purchase count goes up once per purchase. The transaction flow
// passes the 9-digit number (712345678) while clients are saved as 0712345678;
// the lookup used to miss, so the count stayed at 1 forever (and Bulk SMS saw
// nobody as an old/daily client). Synthetic data only.
import 'package:bsat/controllers/transaction_controller.dart';
import 'package:bsat/models/client.dart';
import 'package:bsat/services/client_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/stage0_harness.dart';

void main() {
  final h = Stage0Harness();

  setUpAll(Stage0Harness.setUpAllOnce);
  tearDownAll(Stage0Harness.tearDownAllOnce);
  setUp(() => h.setUp());
  tearDown(h.tearDown);

  Future<int?> purchases(String phone) async =>
      (await ClientService().getClientByPhone(phone))?.noOfPurchases;

  test('lookup finds a client by any form of the number', () async {
    await ClientService().insertClient(Client(
      firstName: 'Ann',
      lastName: 'B',
      phoneNumber: '0712345678',
      createdAt: DateTime.now(),
    ));
    for (final form in [
      '0712345678',
      '712345678',
      '254712345678',
      '+254 712 345 678'
    ]) {
      expect(await ClientService().getClientByPhone(form), isNotNull,
          reason: form);
    }
  });

  test('first purchase counts 1, each later purchase adds 1', () async {
    final controller = TransactionController();
    // What the payment-SMS step saves: the client, with no purchase yet.
    await ClientService().insertClient(Client(
      firstName: 'Ann',
      lastName: 'B',
      phoneNumber: '0712345678',
      createdAt: DateTime.now(),
    ));
    expect(await purchases('0712345678'), 0);

    // What the dial step records, with the 9-digit number.
    await controller.recordClientPurchase('712345678', 'Ann B');
    expect(await purchases('0712345678'), 1);

    // Next payment from the same client: saving again keeps the count.
    await ClientService().insertClient(Client(
      firstName: 'Ann',
      lastName: 'B',
      phoneNumber: '0712345678',
      createdAt: DateTime.now(),
      noOfPurchases: 0,
    ));
    await controller.recordClientPurchase('712345678', 'Ann B');
    await controller.recordClientPurchase('712345678', 'Ann B');
    expect(await purchases('712345678'), 3);
  });

  test('a client never seen before is created with 1 purchase', () async {
    await TransactionController().recordClientPurchase('798765432', 'Ben C');
    expect(await purchases('0798765432'), 1);
  });
}
