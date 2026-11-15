// Deleting transactions from History remembers their M-PESA codes (so
// Check transactions shows them as deleted, never as unprocessed), and
// masked M-PESA messages are shown unmasked once BSAT knows the number.
// Real SQLite (ffi); synthetic data.
import 'dart:io';

import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/services/unmasked_sms.dart';
import 'package:bsat/utils/constants.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _masked = 'SJK1ABC234 Confirmed. You have received Ksh50.00 from '
    'JOHN DOE 0712***678 on 14/11/26 at 9:15 AM';
const _unmasked = 'SJK1ABC234 Confirmed. You have received Ksh50.00 from '
    'JOHN DOE 0712345678 on 14/11/26 at 9:15 AM';
const _other = 'TKL2DEF567 Confirmed. You have received Ksh20.00 from '
    'JANE ROE 0722***111 on 14/11/26 at 9:20 AM';

void main() {
  late Directory directory;
  late Database db;
  late SQLiteService sqlite;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('bsat_deleted_tx_');
    db = await databaseFactoryFfiNoIsolate.openDatabase(
      '${directory.path}/bsat.db',
      options: OpenDatabaseOptions(
        version: 22,
        singleInstance: false,
        onCreate: (db, version) =>
            SQLiteService(databaseOverride: db).onCreate(db, version),
      ),
    );
    sqlite = SQLiteService(databaseOverride: db);
    await sqlite.ensureCriticalSchema(db);
  });

  tearDown(() async {
    await db.close();
    try {
      await directory.delete(recursive: true);
    } catch (_) {}
  });

  Future<int> insertTx(String code, String message, {String? status}) =>
      sqlite.insertStuff({
        'transactionId': code,
        'initialMessage': message,
        'number': 712345678,
        'amount': 50,
        'status': status ?? TransactionStatuses.doneConfirmed,
        'timeStamp': DateTime(2026, 11, 14, 9, 15).millisecondsSinceEpoch,
      }, 'transactions');

  group('deleting from History', () {
    test('records the deleted M-PESA code with what the transaction was',
        () async {
      final id = await insertTx('sjk1abc234 ', _unmasked);

      expect(await sqlite.deleteTransaction(id), 1);

      expect(await sqlite.queryAll('transactions'), isEmpty);
      final deleted =
          await sqlite.deletedTransactionsByCode(['SJK1ABC234', 'NOPE000000']);
      expect(deleted.keys, ['SJK1ABC234']);
      final record = deleted['SJK1ABC234']!;
      expect(record['transactionRowId'], id);
      expect(record['status'], TransactionStatuses.doneConfirmed);
      expect(record['amount'], '50');
      expect(record['deletedAt'], isA<int>());
    });

    test('bulk deletes record every code; rows without a code are deleted '
        'too', () async {
      await insertTx('SJK1ABC234', _unmasked);
      await insertTx('TKL2DEF567', _other);
      await insertTx('', 'no code');

      expect(await sqlite.deleteTransactionsWhere('1 = 1', []), 3);

      final deleted = await sqlite
          .deletedTransactionsByCode(['SJK1ABC234', 'TKL2DEF567']);
      expect(deleted.keys.toSet(), {'SJK1ABC234', 'TKL2DEF567'});
    });

    test('only the rows matching the condition are deleted', () async {
      await insertTx('SJK1ABC234', _unmasked);
      final keep = await insertTx('TKL2DEF567', _other);

      await sqlite.deleteTransactionsWhere(
          'transactionId = ?', ['SJK1ABC234']);

      final rows = await sqlite.queryAll('transactions');
      expect(rows.single['id'], keep);
      expect(
          (await sqlite.deletedTransactionsByCode(['TKL2DEF567'])), isEmpty);
    });
  });

  group('unmasked M-PESA messages', () {
    test('a masked SMS is shown with the unmasked transaction message',
        () async {
      await insertTx('SJK1ABC234', _unmasked);

      final unmasked = await UnmaskedSms(sqliteService: sqlite)
          .unmaskedByCode([_masked, _other]);

      expect(UnmaskedSms.display(_masked, unmasked), _unmasked);
      // No unmasked transaction for this one: it stays as it is.
      expect(UnmaskedSms.display(_other, unmasked), _other);
    });

    test('a transaction that is still masked unmasks nothing', () async {
      await insertTx('SJK1ABC234', _masked, status: TransactionStatuses.masked);

      final unmasked =
          await UnmaskedSms(sqliteService: sqlite).unmaskedByCode([_masked]);

      expect(unmasked, isEmpty);
      expect(UnmaskedSms.display(_masked, unmasked), _masked);
    });

    test('messages that are not masked are never replaced', () async {
      await insertTx('SJK1ABC234', 'SJK1ABC234 something else entirely');

      final unmasked =
          await UnmaskedSms(sqliteService: sqlite).unmaskedByCode([_unmasked]);

      expect(unmasked, isEmpty);
      expect(UnmaskedSms.display(_unmasked, unmasked), _unmasked);
    });
  });
}
