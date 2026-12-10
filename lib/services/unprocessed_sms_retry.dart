import 'package:another_telephony/telephony.dart';
import 'package:flutter/foundation.dart';

import '../controllers/transaction_controller.dart';
import '../models/transaction_message.dart';
import '../utils/constants.dart';
import 'shared_preferences_service.dart';
import 'sms_sevice.dart';
import 'sqlite_service.dart';

/// A received payment SMS and the transaction it produced, if any.
class UnprocessedSmsItem {
  final SmsMessage sms;
  final String code;
  final Map<String, dynamic>? transaction;

  /// The record of this message's transaction when the user deleted it from
  /// History (and it was not processed again since).
  final Map<String, dynamic>? deletedTransaction;

  /// How long this message stays unprocessed before its automatic retry
  /// (the user's setting when the list was loaded).
  final Duration autoRetryAfter;

  /// The full number (07XXXXXXXX) of the client in My clients whose number
  /// and name fit the masked SMS; null when none does.
  final String? numberFromClients;

  UnprocessedSmsItem({
    required this.sms,
    required this.code,
    required this.transaction,
    this.deletedTransaction,
    this.autoRetryAfter = UnprocessedSmsRetry.defaultAutoRetryAfter,
    this.numberFromClients,
  });

  /// Statuses History lists as successful.
  static const _successfulStatuses = {
    TransactionStatuses.doneConfirmed,
    TransactionStatuses.successfulPending,
    TransactionStatuses.done,
    TransactionStatuses.forwardedConfirmed,
    TransactionStatuses.pataMore,
    TransactionStatuses.pataTwice,
  };

  static bool _hasMaskedNumber(String text) => text.contains('***');

  /// The message was processed, then its transaction was deleted from
  /// History. It is not unprocessed: it is never retried (which would buy it
  /// again).
  bool get deleted => transaction == null && deletedTransaction != null;

  /// Not processed: no transaction, and none deleted from History.
  bool get unmatched => transaction == null && deletedTransaction == null;

  /// The payment was combined with another of the customer's payments into
  /// one purchase (19 + 4 sold as 23), and that purchase has not gone
  /// through (then the card is green): its own transaction was folded into
  /// the purchase, or it waits for or added to another payment. Not an
  /// error, and never retried (the yellow cards).
  bool get combined {
    if (deleted) {
      return deletedTransaction!['status'] ==
          SQLiteService.combinedTransactionStatus;
    }
    final tx = transaction;
    if (tx == null || successful) return false;
    final topUp = (tx['topUpTransactionId'] ?? '').toString().trim();
    final reply = (tx['ussdReply'] ?? '').toString().toUpperCase();
    return topUp.isNotEmpty || reply.contains('TOP-UP PART');
  }

  /// When the transaction was deleted from History, if it was.
  DateTime? get deletedAt {
    if (!deleted) return null;
    final at = int.tryParse(deletedTransaction!['deletedAt']?.toString() ?? '');
    return at == null ? null : DateTime.fromMillisecondsSinceEpoch(at);
  }

  /// The matched transaction succeeded (the green cards).
  bool get successful =>
      _successfulStatuses.contains(transaction?['status']?.toString());

  /// The SMS hides part of the customer's number (07XX***XXX).
  bool get smsIsMasked => _hasMaskedNumber(sms.body ?? '');

  /// The transaction's copy of the message once the number was unmasked:
  /// the same message with the full number. Null when the SMS is not masked
  /// or the transaction still holds the masked text.
  String? get _unmaskedMessage {
    if (!smsIsMasked) return null;
    final stored = transaction?['initialMessage']?.toString() ?? '';
    if (stored.isEmpty || _hasMaskedNumber(stored)) return null;
    if (code.isNotEmpty && !stored.toUpperCase().contains(code)) return null;
    return stored;
  }

  /// True while the customer's number is still hidden: a masked SMS whose
  /// transaction has not been unmasked (or does not exist yet).
  bool get numberIsMasked => smsIsMasked && _unmaskedMessage == null;

  /// The message to show and copy: the transaction's unmasked message when
  /// the SMS was masked and has been unmasked; otherwise the SMS, with the
  /// number from My clients in place of the masked one when there is one.
  String get message {
    final unmasked = _unmaskedMessage;
    if (unmasked != null) return unmasked;
    final body = sms.body ?? '';
    final fromClients = numberFromClients;
    if (smsIsMasked && fromClients != null && fromClients.isNotEmpty) {
      return unmaskNumberInMessage(fromClients, body) ?? body;
    }
    return body;
  }

  /// Identifies the message for retry tracking; the M-PESA code when it has
  /// one, so every isolate derives the same key.
  String get key =>
      code.isNotEmpty ? code : '${sms.address}|${sms.date}|${sms.body}';

  /// The customer's number (07XXXXXXXX), from the unmasked message when
  /// there is one; empty while the number is masked or the message has none.
  String get phoneNumber {
    if (numberIsMasked) return numberFromClients ?? '';
    final number = extract9DigitNumber(message);
    return number > 0 ? '0$number' : '';
  }

  /// When the message becomes due for its automatic retry, or null when it
  /// never is: processed, or without an M-PESA code (then the database
  /// cannot tell whether it was processed, so it could be resent).
  DateTime? get autoRetryAt {
    if (!unmatched || code.isEmpty) return null;
    final date = sms.date;
    if (date == null) return null;
    return DateTime.fromMillisecondsSinceEpoch(date).add(autoRetryAfter);
  }
}

class AutoRetryResult {
  final int sent;
  final int failed;
  const AutoRetryResult(this.sent, this.failed);
  static const none = AutoRetryResult(0, 0);
}

/// Finds received payment SMS with no transaction (the red cards in Check
/// transactions) and processes them. Used by the Check transactions screen
/// and by the background service, which retries messages left unprocessed
/// for the user's auto-retry delay ([autoRetryAfter]).
class UnprocessedSmsRetry {
  /// How long a message stays unprocessed before it is auto-retried,
  /// counted from when the SMS arrived, when the user set no value.
  static const int defaultAutoRetryMinutes = 20;
  static const Duration defaultAutoRetryAfter =
      Duration(minutes: defaultAutoRetryMinutes);

  /// Bounds for the user's delay. The minimum gives the normal SMS handler
  /// time to finish so the two never race; the maximum keeps a due message
  /// inside [backgroundLookback].
  static const int minAutoRetryMinutes = 5;
  static const int maxAutoRetryMinutes = 300;

  /// How far back the background service looks for unprocessed messages.
  static const Duration backgroundLookback = Duration(hours: 6);

  /// A manual retry waits this long after an automatic one of the same
  /// message, which may still be dialing.
  static const Duration autoRetryInFlight = Duration(minutes: 2);

  static const int _sqlChunkSize = 500;

  final SQLiteService _db = SQLiteService();
  final SharedPreferencesService _prefs = SharedPreferencesService();

  static bool _isReceivedMessage(String body) =>
      body.toLowerCase().contains('received');

  Future<Set<String>> _senderTargets() async {
    final processRows = await _db.queryAll(
      'processText',
      columns: ['number'],
    );

    final senderTargets = <String>{'MPESA'};
    for (final row in processRows) {
      final raw = (row['number'] ?? '').toString().trim();
      final digits = raw.replaceAll(RegExp(r'\D'), '');
      if (digits.isEmpty) continue;

      if (digits.startsWith('254') && digits.length >= 12) {
        senderTargets.add(digits);
        senderTargets.add('+$digits');
        senderTargets.add('0${digits.substring(3)}');
      } else if (digits.startsWith('0') && digits.length >= 10) {
        senderTargets.add('254${digits.substring(1)}');
        senderTargets.add('+254${digits.substring(1)}');
        senderTargets.add(digits);
      } else if (digits.length == 9) {
        senderTargets.add('254$digits');
        senderTargets.add('+254$digits');
        senderTargets.add('0$digits');
      } else {
        senderTargets.add(digits);
      }
    }
    return senderTargets;
  }

  /// Queries the inbox once per sender. The telephony filter builder joins
  /// conditions without parentheses (and its `inValues` binds the whole list
  /// as one argument), so an OR-chain of senders followed by AND date/body
  /// would only apply the date and body conditions to the last sender.
  Future<List<SmsMessage>> _fetchMessages(
    Set<String> senders,
    DateTime start,
    DateTime end,
  ) async {
    final startMs = start.millisecondsSinceEpoch.toString();
    final endMs = end.millisecondsSinceEpoch.toString();

    final results = await Future.wait(senders.map(
      (sender) => telephony.getInboxSms(
        columns: [SmsColumn.ADDRESS, SmsColumn.BODY, SmsColumn.DATE],
        filter: SmsFilter.where(SmsColumn.ADDRESS)
            .equals(sender)
            .and(SmsColumn.DATE)
            .greaterThanOrEqualTo(startMs)
            .and(SmsColumn.DATE)
            .lessThanOrEqualTo(endMs)
            .and(SmsColumn.BODY)
            .like('%received%'),
        sortOrder: [OrderBy(SmsColumn.DATE, sort: Sort.DESC)],
      ),
    ));

    return results
        .expand((list) => list)
        .where((m) => _isReceivedMessage(m.body ?? ''))
        .toList();
  }

  /// Looks up transactions by M-PESA code regardless of when they were
  /// processed. Filtering transactions by `timeStamp` (processing time) while
  /// filtering SMS by arrival time made processed messages look unprocessed.
  Future<Map<String, Map<String, dynamic>>> _transactionsByCode(
    Iterable<String> codes,
  ) async {
    final unique = codes.where((c) => c.isNotEmpty).toSet().toList();
    final byCode = <String, Map<String, dynamic>>{};

    for (var i = 0; i < unique.length; i += _sqlChunkSize) {
      final end = (i + _sqlChunkSize) < unique.length
          ? i + _sqlChunkSize
          : unique.length;
      final chunk = unique.sublist(i, end);
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await _db.queryCustom(
        'transactions',
        'UPPER(TRIM(transactionId)) IN ($placeholders)',
        chunk,
        columns: [
          'id',
          'transactionId',
          'topUpTransactionId',
          'number',
          'amount',
          'status',
          'initialMessage',
          'ussdReply',
        ],
        orderBy: 'id ASC',
      );
      for (final tx in rows) {
        final id = (tx['transactionId'] ?? '').toString().trim().toUpperCase();
        if (id.isEmpty) continue;
        // The first row wins, unless it is still masked and a later row for
        // the same code is not.
        final current = byCode[id];
        if (current == null ||
            (current['status'] == TransactionStatuses.masked &&
                tx['status'] != TransactionStatuses.masked)) {
          byCode[id] = tx;
        }
      }
    }

    // A payment used as a top-up has no row of its own: it completed (or
    // was added to) the customer's waiting transaction, which shows it.
    final missing = unique.where((code) => !byCode.containsKey(code)).toList();
    const partsPerQuery = 50;
    for (var i = 0; i < missing.length; i += partsPerQuery) {
      final chunk = missing.sublist(
          i,
          (i + partsPerQuery) < missing.length
              ? i + partsPerQuery
              : missing.length);
      final rows = await _db.queryCustom(
        'transactions',
        'UPPER(TRIM(topUpTransactionId)) IN '
            '(${List.filled(chunk.length, '?').join(',')}) OR '
            '${List.filled(chunk.length, 'UPPER(ussdReply) LIKE ?').join(' OR ')}',
        [
          ...chunk,
          for (final code in chunk) '%TOP-UP PART $code%',
        ],
        columns: [
          'id',
          'transactionId',
          'topUpTransactionId',
          'number',
          'amount',
          'status',
          'initialMessage',
          'ussdReply',
        ],
        orderBy: 'id ASC',
      );
      for (final tx in rows) {
        final topUp =
            (tx['topUpTransactionId'] ?? '').toString().trim().toUpperCase();
        final reply = (tx['ussdReply'] ?? '').toString().toUpperCase();
        for (final code in chunk) {
          if (byCode.containsKey(code)) continue;
          if (topUp == code || reply.contains('TOP-UP PART $code')) {
            byCode[code] = tx;
          }
        }
      }
    }
    return byCode;
  }

  /// Received messages between [start] and [end] with their transactions;
  /// unprocessed first, then newest first.
  Future<List<UnprocessedSmsItem>> load(DateTime start, DateTime end) async {
    final senders = await _senderTargets();
    final messages = await _fetchMessages(senders, start, end);

    final codes = [
      for (final m in messages) getMpesaCode(m.body ?? '').trim().toUpperCase(),
    ];
    final byCode = await _transactionsByCode(codes);
    final deletedByCode = await _db.deletedTransactionsByCode(
        codes.where((code) => !byCode.containsKey(code)));
    final retryAfter = await autoRetryAfter();

    var mapped = <UnprocessedSmsItem>[
      for (var i = 0; i < messages.length; i++)
        UnprocessedSmsItem(
          sms: messages[i],
          code: codes[i],
          transaction: codes[i].isEmpty ? null : byCode[codes[i]],
          deletedTransaction:
              codes[i].isEmpty ? null : deletedByCode[codes[i]],
          autoRetryAfter: retryAfter,
        ),
    ];

    // Still masked: show the number of the matching client in My clients.
    mapped = [
      for (final item in mapped)
        if (!item.numberIsMasked)
          item
        else
          UnprocessedSmsItem(
            sms: item.sms,
            code: item.code,
            transaction: item.transaction,
            deletedTransaction: item.deletedTransaction,
            autoRetryAfter: item.autoRetryAfter,
            numberFromClients: (await getMaskedPhoneNumber(
                    TransactionMessage(body: item.sms.body)))
                ?.formattedPhone,
          ),
    ];

    // Deleted by the user: not shown, so never auto-retried either.
    final dismissed = await _db.dismissedSmsKeys(mapped.map((e) => e.key));
    mapped.removeWhere((item) => dismissed.contains(item.key));

    mapped.sort((a, b) {
      if (a.unmatched != b.unmatched) return a.unmatched ? -1 : 1;
      return (b.sms.date ?? 0).compareTo(a.sms.date ?? 0);
    });
    return mapped;
  }

  /// Removes [items] from Check transactions for good. Their SMS stay in the
  /// inbox; they are not processed or auto-retried from here.
  Future<void> dismiss(Iterable<UnprocessedSmsItem> items) =>
      _db.dismissSms(items.map((item) => item.key));

  /// Undoes [dismiss].
  Future<void> restore(Iterable<UnprocessedSmsItem> items) =>
      _db.restoreSms(items.map((item) => item.key));

  /// When each of [items] was auto-retried, by [UnprocessedSmsItem.key].
  Future<Map<String, DateTime>> autoRetryTimes(
          Iterable<UnprocessedSmsItem> items) =>
      _db.smsAutoRetryTimes(items.map((item) => item.key));

  Future<bool> autoRetryEnabled() => _prefs.getAutoRetryUnprocessedSms();

  Future<void> setAutoRetryEnabled(bool enabled) =>
      _prefs.setAutoRetryUnprocessedSms(enabled);

  static int clampAutoRetryMinutes(int minutes) =>
      minutes.clamp(minAutoRetryMinutes, maxAutoRetryMinutes);

  /// The user's auto-retry delay in minutes; [defaultAutoRetryMinutes] when
  /// none is set.
  Future<int> autoRetryMinutes() async => clampAutoRetryMinutes(
      await _prefs.getAutoRetryUnprocessedSmsMinutes() ??
          defaultAutoRetryMinutes);

  Future<Duration> autoRetryAfter() async =>
      Duration(minutes: await autoRetryMinutes());

  /// Saves the delay (clamped to the allowed range) and returns what was
  /// saved.
  Future<int> setAutoRetryMinutes(int minutes) async {
    final clamped = clampAutoRetryMinutes(minutes);
    await _prefs.setAutoRetryUnprocessedSmsMinutes(clamped);
    return clamped;
  }

  /// Re-checks the database right before dispatching so a message that was
  /// processed in the meantime is never sent twice. The receipt-claim guard in
  /// TransactionController only covers messages whose sender is "MPESA", not
  /// messages from forwarding numbers.
  Future<bool> _alreadyProcessed(UnprocessedSmsItem item) async {
    if (item.code.isEmpty) return false;
    final existing = await _transactionsByCode([item.code]);
    if (existing.containsKey(item.code)) return true;
    // Deleted from History after it was processed: never bought again.
    final deleted = await _db.deletedTransactionsByCode([item.code]);
    return deleted.containsKey(item.code);
  }

  /// Processes [item]. Returns true if it was dispatched, false if it was
  /// skipped (empty, already processed, or auto-retried moments ago).
  Future<bool> dispatch(UnprocessedSmsItem item) async {
    final body = item.sms.body ?? '';
    if (body.isEmpty) return false;
    if (await _alreadyProcessed(item)) return false;
    if (item.code.isNotEmpty) {
      final autoAt = (await _db.smsAutoRetryTimes([item.key]))[item.key];
      if (autoAt != null &&
          DateTime.now().difference(autoAt) < autoRetryInFlight) {
        return false;
      }
      // Its first run's receipt claim would make this retry do nothing.
      if (!await _db.prepareIncomingReceiptRetry(item.code)) return false;
    }
    debugPrint('Retrying message: ${item.sms.address} | $body');
    await TransactionController().makeTransactionGivenSmsBody(
      body,
      address: item.sms.address,
    );
    return true;
  }

  /// Auto-retries every item of [items] that has been unprocessed for its
  /// auto-retry delay and was never auto-retried, when the setting is on.
  /// Each message gets one automatic retry; one still unprocessed after it
  /// is left for the user.
  Future<AutoRetryResult> retryDue(
    List<UnprocessedSmsItem> items, {
    bool Function()? shouldStop,
  }) async {
    if (!await autoRetryEnabled()) return AutoRetryResult.none;
    final now = DateTime.now();
    var sent = 0;
    var failed = 0;
    for (final item in items) {
      if (shouldStop?.call() ?? false) break;
      final at = item.autoRetryAt;
      if (at == null || at.isAfter(now)) continue;
      // Processed meanwhile, or still being processed by its first run:
      // checked before the one automatic retry is spent, so a message whose
      // first run is still going is retried at a later check, not given up.
      if (await _alreadyProcessed(item)) continue;
      if (!await _db.prepareIncomingReceiptRetry(item.code)) continue;
      if (!await _db.claimSmsAutoRetry(item.key)) continue;
      // The setting may have been turned off while earlier items ran.
      if (!await autoRetryEnabled()) break;
      try {
        if (await _alreadyProcessed(item)) continue;
        debugPrint('Auto-retrying message: ${item.sms.address} | ${item.code}');
        await TransactionController().makeTransactionGivenSmsBody(
          item.sms.body ?? '',
          address: item.sms.address,
        );
        sent++;
      } catch (e, st) {
        failed++;
        debugPrint('Auto-retry failed for ${item.code}: $e\n$st');
      }
    }
    return AutoRetryResult(sent, failed);
  }

  /// Background service entry: scans the last [backgroundLookback] and
  /// auto-retries what is due.
  Future<AutoRetryResult> runInBackground() async {
    if (!await autoRetryEnabled()) return AutoRetryResult.none;
    final now = DateTime.now();
    final items = await load(now.subtract(backgroundLookback), now);
    return retryDue(items);
  }
}
