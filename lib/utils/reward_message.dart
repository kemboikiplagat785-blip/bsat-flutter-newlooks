/// A free reward bundle sent to a paired phone, written like an M-PESA payment
/// so the paired phone reads its amount, name and number as for any job, and
/// marked so it sells it as a gift: never held as a repeat purchase (the
/// customer was promised it), and never counted as a sale for points.
///
/// The parsers read past the mark (no "Ksh", no 10-character word).
const rewardBundlePrefix = 'Reward free bundle';

final _rewardMark = RegExp(r'^\s*Reward free bundle: ');

/// Whether [body] is a free reward bundle's job.
bool isRewardBundleMessage(String? body) => _rewardMark.hasMatch(body ?? '');

/// The job message for a free bundle of [amount] for [number] ([name]).
/// [code] stands in for the M-PESA code: RW and 8 digits.
String rewardBundleMessage({
  required String code,
  required int amount,
  required String name,
  required int number,
  required DateTime at,
}) {
  String two(int v) => v.toString().padLeft(2, '0');
  final hour = at.hour % 12 == 0 ? 12 : at.hour % 12;
  final half = at.hour < 12 ? 'AM' : 'PM';
  return '$rewardBundlePrefix: $code Confirmed. Ksh$amount.00 received from '
      '$name 0$number on ${at.day}/${at.month}/${two(at.year % 100)} at '
      '$hour:${two(at.minute)} $half.';
}

/// A code for a free bundle's job: RW and 8 digits from [at].
String rewardBundleCode(DateTime at) =>
    'RW${(at.millisecondsSinceEpoch % 100000000).toString().padLeft(8, '0')}';
