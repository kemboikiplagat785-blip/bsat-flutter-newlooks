// Finds transactions whose Safaricom reply names other customers' numbers,
// and, for each such number, whether it has a payment of its own. A number
// named with no payment of its own near that time may have received a bundle
// paid by someone else.

import 'transaction_execution_safety.dart';

/// One transaction whose reply names numbers other than its own.
class ReplyNumberAuditItem {
  final int rowId;
  final String mpesaCode;
  final int ownNumber;
  final int amount;
  final String status;
  final String date;
  final String time;

  /// Other numbers named that have their own transaction near this one.
  final List<int> paidElsewhere;

  /// Other numbers named that have no transaction of their own near this one.
  final List<int> unexplained;

  const ReplyNumberAuditItem({
    required this.rowId,
    required this.mpesaCode,
    required this.ownNumber,
    required this.amount,
    required this.status,
    required this.date,
    required this.time,
    required this.paidElsewhere,
    required this.unexplained,
  });
}

class ReplyNumberAudit {
  final List<ReplyNumberAuditItem> items;
  const ReplyNumberAudit(this.items);

  /// Numbers named with no payment of their own (counted once per
  /// transaction that names them).
  int get unexplainedCount =>
      items.fold(0, (sum, item) => sum + item.unexplained.length);

  /// The most these could have cost: each unexplained number at the price of
  /// the transaction that named it.
  int get estimatedLoss => items.fold(
      0, (sum, item) => sum + item.unexplained.length * item.amount);

  /// A plain-text report, to read or send.
  String report() {
    String phone(int n) => '0$n';
    final lines = <String>[
      'Replies naming other numbers: ${items.length} transaction(s)',
      'Numbers with no payment of their own: $unexplainedCount '
          '(at most KSh $estimatedLoss)',
      '',
    ];
    for (final item in items) {
      lines.add('${item.date} ${item.time}  KSh ${item.amount}  '
          '${phone(item.ownNumber)}  ${item.mpesaCode}  [${item.status}]');
      if (item.unexplained.isNotEmpty) {
        lines.add('  NO PAYMENT FOUND: '
            '${item.unexplained.map(phone).join(', ')}');
      }
      if (item.paidElsewhere.isNotEmpty) {
        lines.add('  paid themselves: '
            '${item.paidElsewhere.map(phone).join(', ')}');
      }
    }
    return lines.join('\n');
  }
}

/// Audits [rows] (transactions rows with id, transactionId, number, amount,
/// timeStamp, status, date, time and ussdReply). A named number counts as
/// paid when any transaction of that number is within [window] of the row.
ReplyNumberAudit auditReplyNumbers(
  Iterable<Map<String, dynamic>> rows, {
  Duration window = const Duration(hours: 24),
}) {
  int asInt(Object? value) => int.tryParse(value?.toString() ?? '') ?? 0;

  final list = rows.toList();
  final timesByNumber = <int, List<int>>{};
  for (final row in list) {
    final number = asInt(row['number']) % 1000000000;
    if (number <= 0) continue;
    timesByNumber.putIfAbsent(number, () => []).add(asInt(row['timeStamp']));
  }

  bool paidNear(int number, int at) => (timesByNumber[number] ?? const [])
      .any((t) => (t - at).abs() <= window.inMilliseconds);

  final items = <ReplyNumberAuditItem>[];
  for (final row in list) {
    final own = asInt(row['number']) % 1000000000;
    final others = mobileNumbersIn(row['ussdReply']?.toString() ?? '')
        .where((n) => n != own)
        .toList()
      ..sort();
    if (others.isEmpty) continue;
    final at = asInt(row['timeStamp']);
    items.add(ReplyNumberAuditItem(
      rowId: asInt(row['id']),
      mpesaCode: row['transactionId']?.toString() ?? '',
      ownNumber: own,
      amount: asInt(row['amount']),
      status: row['status']?.toString() ?? '',
      date: row['date']?.toString() ?? '',
      time: row['time']?.toString() ?? '',
      paidElsewhere: [for (final n in others) if (paidNear(n, at)) n],
      unexplained: [for (final n in others) if (!paidNear(n, at)) n],
    ));
  }
  items.sort((a, b) => b.rowId.compareTo(a.rowId));
  return ReplyNumberAudit(items);
}
