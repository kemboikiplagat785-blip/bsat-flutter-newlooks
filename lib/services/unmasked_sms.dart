import 'sms_sevice.dart';
import 'sqlite_service.dart';

/// Shows M-PESA messages with the customer's full number once it is known.
///
/// M-PESA sometimes hides part of the number (`0712***678`). When BSAT
/// unmasks it (from a call or an SMS from the customer), the transaction
/// keeps the same message with the full number as its `initialMessage`; the
/// SMS in the phone's inbox never changes. This looks those messages up by
/// M-PESA code so every screen can show the unmasked one.
class UnmaskedSms {
  final SQLiteService _db;

  UnmaskedSms({SQLiteService? sqliteService})
      : _db = sqliteService ?? SQLiteService();

  static const int _sqlChunkSize = 500;

  /// The SMS hides part of the customer's number.
  static bool isMasked(String body) => body.contains('***');

  static String _codeOf(String body) => getMpesaCode(body).trim().toUpperCase();

  /// The unmasked message for each masked message of [bodies] whose
  /// transaction has been unmasked, by upper-case M-PESA code.
  Future<Map<String, String>> unmaskedByCode(Iterable<String> bodies) async {
    final codes = {
      for (final body in bodies)
        if (isMasked(body)) _codeOf(body),
    }..remove('');
    final result = <String, String>{};
    if (codes.isEmpty) return result;

    final list = codes.toList();
    for (var i = 0; i < list.length; i += _sqlChunkSize) {
      final chunk = list.sublist(
          i, i + _sqlChunkSize < list.length ? i + _sqlChunkSize : list.length);
      final rows = await _db.queryCustom(
        'transactions',
        'UPPER(TRIM(transactionId)) IN '
            '(${List.filled(chunk.length, '?').join(',')})',
        chunk,
        columns: ['transactionId', 'initialMessage'],
      );
      for (final row in rows) {
        final code = (row['transactionId'] ?? '').toString().trim().toUpperCase();
        final message = row['initialMessage']?.toString() ?? '';
        // Only the same message (same code) with the number filled in.
        if (message.isEmpty ||
            isMasked(message) ||
            !message.toUpperCase().contains(code)) {
          continue;
        }
        result[code] = message;
      }
    }
    return result;
  }

  /// [body], or its unmasked copy from [unmasked] (see [unmaskedByCode]).
  static String display(String body, Map<String, String> unmasked) {
    if (!isMasked(body) || unmasked.isEmpty) return body;
    return unmasked[_codeOf(body)] ?? body;
  }
}
