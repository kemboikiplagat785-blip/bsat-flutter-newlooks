// Bingwa repeat purchases. Safaricom now accepts more than one recommendation
// per customer per day, but pays commission only on the first successful one
// (across all agents). A Bingwa offer with a repeat fee therefore does not
// sell the same offer to the same customer twice in a day at its normal
// amount: the second payment is held as Second Attempt until the customer
// adds the fee, or until midnight, when it is sold as the new day's first.

/// Written in the reply of a held repeat purchase; the midnight redo and the
/// fee payment find it by this text.
const repeatPurchaseHoldMark = 'Repeat purchase';

/// Whether [code] (raw or with the number filled in) recommends a Bingwa
/// bundle: *180*...#.
bool isBingwaCode(String? code) => (code ?? '').trim().startsWith('*180*');

/// The repeat fee of [offer] (a ussdCodes row) when it dials [dialCode];
/// 0 when it has none or the code is not a Bingwa code.
int repeatFeeFor(Map<String, dynamic>? offer, String? dialCode) {
  if (offer == null || !isBingwaCode(dialCode)) return 0;
  final fee = int.tryParse(offer['repeatFee']?.toString() ?? '') ?? 0;
  return fee > 0 ? fee : 0;
}

/// Whether a transaction's reply marks it as a held repeat purchase.
bool isRepeatPurchaseHold(String? ussdReply) =>
    (ussdReply ?? '').contains(repeatPurchaseHoldMark);

/// The reply stored on a held repeat purchase.
String repeatPurchaseHoldReply({required int amount, required int fee}) =>
    '$repeatPurchaseHoldMark: this customer already bought the KSh $amount '
    'offer today, and Safaricom pays commission only on the first. Not '
    'dialed. Awaiting KSh $fee (KSh ${amount + fee} in all), or sold at '
    'midnight.';
