// Synthetic numbers only.
import 'package:bsat/utils/reply_number_audit.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const hour = 60 * 60 * 1000;
  const t0 = 1800000000000;

  Map<String, dynamic> row(int id, int number, String reply, int at) => {
        'id': id,
        'transactionId': 'CODE$id',
        'number': number,
        'amount': 55,
        'timeStamp': at,
        'status': 'transaction-pata-twice',
        'date': '2026-12-09',
        'time': '10:34',
        'ussdReply': reply,
      };

  test('a named number with its own payment is explained, one without is not',
      () {
    final audit = auditReplyNumbers([
      row(1, 722000111, 'Recommendation for 0722000111 submitted', t0 - hour),
      row(2, 712345678,
          'Recommendation for 0722000111 submitted ---------- '
              'Recommendation for 0733000222 submitted',
          t0),
    ]);

    expect(audit.items, hasLength(1));
    final item = audit.items.single;
    expect(item.rowId, 2);
    expect(item.paidElsewhere, [722000111]);
    expect(item.unexplained, [733000222]);
    expect(audit.estimatedLoss, 55);
    expect(audit.report(), contains('NO PAYMENT FOUND: 0733000222'));
  });

  test('a payment outside the window does not explain a number', () {
    final audit = auditReplyNumbers([
      row(1, 722000111, '', t0 - 30 * hour),
      row(2, 712345678, 'Recommendation for 0722000111 submitted', t0),
    ]);
    expect(audit.items.single.unexplained, [722000111]);
  });

  test("a reply naming only the row's own number is not listed", () {
    final audit = auditReplyNumbers([
      row(1, 712345678, 'Recommendation for 0712345678 submitted', t0),
    ]);
    expect(audit.items, isEmpty);
  });
}
