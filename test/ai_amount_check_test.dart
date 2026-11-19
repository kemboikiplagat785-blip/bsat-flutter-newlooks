// The AI may only supply an amount that is written in the SMS itself.
import 'package:bsat/services/ai_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const sms = 'TKJ3ABC12X Confirmed. Ksh1,500.00 received from JOHN DOE '
      '0712345678 on 19/11/26. New M-PESA balance is Ksh12,340.00';

  test('accepts the amount as written, with or without commas', () {
    expect(amountAppearsIn(sms, 1500), isTrue);
    expect(amountAppearsIn('You received KES 55 from 0712', 55), isTrue);
    expect(amountAppearsIn('received 55.00 shs', 55), isTrue);
  });

  test('refuses an amount that is only part of a bigger number', () {
    expect(amountAppearsIn(sms, 150), isFalse);
    expect(amountAppearsIn(sms, 500), isFalse);
    expect(amountAppearsIn(sms, 2340), isFalse);
  });

  test('refuses zero, negative and absent amounts', () {
    expect(amountAppearsIn(sms, 0), isFalse);
    expect(amountAppearsIn(sms, -5), isFalse);
    expect(amountAppearsIn(sms, 99), isFalse);
  });
}
