import 'constants.dart';

enum SafaricomTransactionMessageKind {
  recommendationSubmitted,
  recommendationConfirmed,

  /// Recommended, but the customer was already recommended today, so no
  /// commission: Pata Twice.
  recommendationNoCommission,
  giftBundlePurchased,
  purchaseAcknowledged,
}

class SafaricomTransactionEvidence {
  final SafaricomTransactionMessageKind kind;
  final String recipientNumber;
  final int? amount;
  final String? transactionCode;

  const SafaricomTransactionEvidence({
    required this.kind,
    required this.recipientNumber,
    this.amount,
    this.transactionCode,
  });

  String get targetStatus => switch (kind) {
        SafaricomTransactionMessageKind.recommendationNoCommission =>
          TransactionStatuses.pataTwice,
        SafaricomTransactionMessageKind.recommendationSubmitted =>
          TransactionStatuses.successfulPending,
        SafaricomTransactionMessageKind.recommendationConfirmed ||
        SafaricomTransactionMessageKind.giftBundlePurchased ||
        SafaricomTransactionMessageKind.purchaseAcknowledged =>
          TransactionStatuses.doneConfirmed,
      };

  static SafaricomTransactionEvidence? parse(String body) {
    final kind = isNoCommissionRecommendation(body)
        ? SafaricomTransactionMessageKind.recommendationNoCommission
        : RegExp(
      r'thank\s+you\s+for\s+choosing\s+safaricom.*?'
      r'you\s+have\s+purchased\s+.+?for\s+\d+',
      caseSensitive: false,
      dotAll: true,
    ).hasMatch(body)
        ? SafaricomTransactionMessageKind.giftBundlePurchased
        : isSafaricomPurchaseAcknowledgement(body)
            ? SafaricomTransactionMessageKind.purchaseAcknowledged
            : RegExp(
                r'you\s+have\s+successfully\s+recommended\s+offer',
                caseSensitive: false,
              ).hasMatch(body)
                ? SafaricomTransactionMessageKind.recommendationConfirmed
                : RegExp(
                    r'recommendation\s+for\s+\d+\s+submitted\s+successfully',
                    caseSensitive: false,
                  ).hasMatch(body)
                    ? SafaricomTransactionMessageKind.recommendationSubmitted
                    : null;
    if (kind == null) return null;

    final recipientMatch = RegExp(
      r'\b(?:to|for)\s+((?:\+?254|0)?[\d][\d\s().-]{7,15})',
      caseSensitive: false,
    ).firstMatch(body);
    final digits =
        recipientMatch?.group(1)?.replaceAll(RegExp(r'\D'), '') ?? '';
    if (digits.length < 9 || digits.length > 12) return null;
    final normalized = normalizeSafaricomRecipient(digits);
    if (normalized.isEmpty) return null;
    final amountMatch = RegExp(
      r'(?:offer|bundle|purchase|purchased)[^\n]{0,35}?(?:kshs?|kes)\s*([\d,]+)'
      r'|(?:kshs?|kes)\s*([\d,]+)[^\n]{0,25}?(?:offer|bundle|purchase)',
      caseSensitive: false,
    ).firstMatch(body);
    final amount = int.tryParse(
          (amountMatch?.group(1) ?? amountMatch?.group(2) ?? '')
              .replaceAll(',', ''),
        ) ??
        noCommissionRecommendationAmount(body);
    final codeMatch = RegExp(
      r'\b(?=[A-Z0-9]*[A-Z])(?=[A-Z0-9]*[0-9])[A-Z0-9]{10}\b',
      caseSensitive: false,
    ).firstMatch(body);
    return SafaricomTransactionEvidence(
      kind: kind,
      recipientNumber: normalized,
      amount: amount,
      transactionCode: codeMatch?.group(0),
    );
  }
}

/// "You have successfully recommended Sh20=250MB,24hr to 0701135362. You will
/// not earn commision for this recommendation as the number has already
/// been..." (Safaricom's spelling varies): the recommendation went through,
/// but the customer was already recommended today, so it earns nothing.
bool isNoCommissionRecommendation(String text) => RegExp(
      r'successfully\s+recommended[\s\S]*?not\s+(?:earn|get|receive)\s+'
      r'(?:any\s+)?commi',
      caseSensitive: false,
    ).hasMatch(text);

/// The price in a [isNoCommissionRecommendation] message ("recommended
/// Sh20=250MB": 20), or null.
int? noCommissionRecommendationAmount(String text) {
  if (!isNoCommissionRecommendation(text)) return null;
  final match = RegExp(
    r'recommended\s+(?:offer\s+)?(?:kshs?|kes|sh)\.?\s*([\d,]+)',
    caseSensitive: false,
  ).firstMatch(text);
  return int.tryParse(match?.group(1)?.replaceAll(',', '') ?? '');
}

/// "Thank you for choosing Safaricom. Kindly wait as we process your request":
/// confirms the purchase, without waiting for the later "You have purchased"
/// message.
bool isSafaricomPurchaseAcknowledgement(String body) => RegExp(
      r'thank\s+you\s+for\s+choosing\s+safaricom.*?'
      r'kindly\s+wait\s+as\s+we\s+process',
      caseSensitive: false,
      dotAll: true,
    ).hasMatch(body);

const safaricomAcknowledgementWindow = Duration(minutes: 2);

/// The Advanced transactions an acknowledgement naming no recipient can belong
/// to: dialed within [safaricomAcknowledgementWindow] of the SMS, on the SIM
/// that received it when both SIMs are known.
List<Map<String, dynamic>> advancedTransactionsForAcknowledgement(
  Iterable<Map<String, dynamic>> transactions, {
  required int smsTimestamp,
  int? simSubId,
}) {
  int? knownSim(Object? value) {
    final sim = int.tryParse(value?.toString() ?? '');
    return sim != null && sim >= 0 ? sim : null;
  }

  final smsSim = knownSim(simSubId);
  return transactions.where((row) {
    if (row['status'] != TransactionStatuses.advancedUssd) return false;
    final dialedAt = [
      int.tryParse(row['timeStamp']?.toString() ?? '') ?? 0,
      int.tryParse(row['retryStartedAt']?.toString() ?? '') ?? 0,
    ].reduce((a, b) => a > b ? a : b);
    if ((dialedAt - smsTimestamp).abs() >
        safaricomAcknowledgementWindow.inMilliseconds) {
      return false;
    }
    final rowSim = knownSim(row['simSubId']);
    return smsSim == null || rowSim == null || rowSim == smsSim;
  }).toList();
}

String normalizeSafaricomRecipient(String digits) {
  final normalized = digits.startsWith('254') && digits.length == 12
      ? digits.substring(3)
      : digits.startsWith('254') && digits.length == 11
          ? digits.substring(3)
          : digits.startsWith('0') && digits.length == 10
              ? digits.substring(1)
              : digits;
  return normalized.length == 9 ? '0$normalized' : '';
}

/// The Kenyan mobile numbers [text] names, as 9 digits (712345678). Only
/// numbers written with 0 or 254 in front count, so a reference or amount
/// is never taken for a number.
Set<int> mobileNumbersIn(String text) => {
      for (final match in RegExp(r'(?<!\d)(?:\+?254|0)([17]\d{8})(?!\d)')
          .allMatches(text.replaceAll(RegExp(r'(?<=\d)[\s-](?=\d)'), '')))
        int.parse(match.group(1)!),
    };

/// True when [reply] names one or more mobile numbers and none of them is
/// [dialedNumber] (9 digits): the reply belongs to another customer's
/// transaction (a screen left from another session) and says nothing about
/// this one. False when the reply names no number, or [dialedNumber] is 0.
bool replyIsForAnotherNumber(String reply, int dialedNumber) {
  if (dialedNumber <= 0) return false;
  final named = mobileNumbersIn(reply);
  return named.isNotEmpty && !named.contains(dialedNumber % 1000000000);
}

/// Starts the stored reply of a dial whose screen named only other numbers
/// (see [replyIsForAnotherNumber]). Such a row is never retried by itself.
const replyForOtherNumbersMark = 'No reply for this number';

/// Whether [ussdReply] is the reply of a dial whose screen named only other
/// customers' numbers: Safaricom showed its notices for earlier sales instead
/// of this dial's result, so whether this dial went through is unknown.
bool isReplyForOtherNumbers(String? ussdReply) =>
    (ussdReply ?? '').contains('$replyForOtherNumbersMark (');

/// Safaricom sometimes shows several notices on one screen, each for one
/// earlier sale, separated by a line of dashes ("Recommendation for
/// 0712345678 submitted successfully. ... ---------- Recommendation for
/// 0722000111 ..."). The parts of [reply] that are about [dialedNumber] (9
/// digits): those naming it, and those naming no number. Empty when every
/// part names only other numbers. [reply] itself when it has one part.
String replyPartsForNumber(String reply, int dialedNumber) {
  final parts = reply.split(RegExp(r'-{4,}'));
  if (parts.length < 2 || dialedNumber <= 0) return reply;
  final own = dialedNumber % 1000000000;
  return parts
      .where((part) {
        final named = mobileNumbersIn(part);
        return named.isEmpty || named.contains(own);
      })
      .map((part) => part.trim())
      .where((part) => part.isNotEmpty)
      .join(' ---------- ');
}

bool isAmbiguousTransactionOutcome({
  required String status,
  required String reply,
}) {
  // The signature stopped before the last step, so nothing was bought.
  if (status == TransactionStatuses.offerChanged) return false;
  if (status == TransactionStatuses.timedOut || reply.trim().isEmpty) {
    return true;
  }
  if (RegExp(
    r'error sending code|time.?out|timed out|no reply|connection code error|'
    r'session already in progress|duplicate sessions',
    caseSensitive: false,
  ).hasMatch(reply)) {
    return true;
  }
  final definitiveRejection = RegExp(
    r'recommendation failed|bundle activation request has failed|'
    r'mobile number is not active|insufficient balance|invalid number|'
    r'offer is unavailable|offer unavailable',
    caseSensitive: false,
  ).hasMatch(reply);
  return status == TransactionStatuses.error && !definitiveRejection;
}

/// What a Safaricom transaction SMS says, for telling apart two messages that
/// belong to one transaction (a submission then a confirmation) from two
/// messages for two transactions.
String? safaricomMessageKindOf(String body) {
  if (RegExp(r'recommendation\s+failed', caseSensitive: false).hasMatch(body)) {
    return 'failed';
  }
  if (RegExp(r'you\s+have\s+gifted', caseSensitive: false).hasMatch(body) &&
      RegExp(r'thank\s+you\s+for\s+caring', caseSensitive: false)
          .hasMatch(body)) {
    return 'gifted';
  }
  final evidence = SafaricomTransactionEvidence.parse(body);
  if (evidence != null) return evidence.kind.name;
  if (isSafaricomPurchaseAcknowledgement(body)) {
    return SafaricomTransactionMessageKind.purchaseAcknowledged.name;
  }
  if (RegExp(r'total\s+commission', caseSensitive: false).hasMatch(body)) {
    return 'commission';
  }
  return null;
}

/// Statuses whose dial is waiting for Safaricom's answer.
const _awaitingSafaricomStatuses = {
  TransactionStatuses.successfulPending,
  TransactionStatuses.done,
  TransactionStatuses.advancedUssd,
  TransactionStatuses.advancedQueue,
  TransactionStatuses.alternativeExecuting,
  TransactionStatuses.timedOut,
};

/// When the row's latest dial went out: its retry when it was redone (the
/// midnight Second Attempt redo), otherwise its first execution.
int safaricomDispatchTimeOf(Map<String, dynamic> row) {
  final executed = int.tryParse(row['timeStamp']?.toString() ?? '') ?? 0;
  final retried = int.tryParse(row['retryStartedAt']?.toString() ?? '') ?? 0;
  return executed > retried ? executed : retried;
}

/// Picks the one transaction a Safaricom SMS ([message]) confirms out of
/// [candidates] that already match every detail the SMS carries (M-PESA
/// code, recipient number, amount, time window).
///
/// Many confirmations can arrive within milliseconds of each other (the
/// midnight redo of every Second Attempt), so "more than one candidate" is
/// normal and is resolved here instead of leaving all of them pending.
/// (A repeat delivery of one SMS is filtered out before this, by its
/// timestamp and text: two purchases of one bundle for one number have the
/// same text, so the text alone does not tell a repeat.)
///  1. Prefer the SIM that received the SMS.
///  2. Rows of one payment (same M-PESA code: the original and its redo)
///     count once, as the original, which is the row that is kept.
///  3. Each transaction takes one SMS of each kind (submitted, confirmed,
///     purchased, acknowledged, failed): a row that already took one of
///     this kind is passed over while another one still waits. Rows waiting
///     for Safaricom come before rows whose dial looked failed.
///  4. The rest are indistinguishable by the SMS, so they are served in
///     dial order (Safaricom answers dials in the order it receives them):
///     the earliest dial sent before the SMS arrived.
///
/// Returns null when no candidate is left, or when every candidate already
/// has its confirmation and [allowConfirmedFallback] is false: the SMS is
/// then most likely for a dial whose row is not stored yet, and is kept for
/// a later attempt rather than given to the wrong transaction.
Map<String, dynamic>? pickSafaricomTransactionCandidate(
  List<Map<String, dynamic>> candidates, {
  required String message,
  required int smsTimestamp,
  int? simSubId,
  bool allowConfirmedFallback = false,
}) {
  if (candidates.isEmpty) return null;
  final trimmed = message.trim();
  int idOf(Map<String, dynamic> row) =>
      int.tryParse(row['id']?.toString() ?? '') ?? 0;

  // Prefer the SIM that received the SMS when both SIMs are known.
  int? knownSim(Object? value) {
    final sim = int.tryParse(value?.toString() ?? '');
    return sim != null && sim >= 0 ? sim : null;
  }

  final smsSim = knownSim(simSubId);
  var pool = candidates;
  if (smsSim != null) {
    final sameSim = pool.where((row) {
      final rowSim = knownSim(row['simSubId']);
      return rowSim == null || rowSim == smsSim;
    }).toList();
    if (sameSim.isNotEmpty) pool = sameSim;
  }

  // "No commission" (Pata Twice) is Safaricom's answer to a later
  // recommendation of a customer already recommended today. A sale that
  // took a commission confirmation was the first one: never this.
  final noCommission = safaricomMessageKindOf(trimmed) ==
      SafaricomTransactionMessageKind.recommendationNoCommission.name;
  if (noCommission) {
    pool = pool.where((row) {
      final parts =
          (row['ussdReply']?.toString() ?? '').split(RegExp(r'\n[•·]'));
      final held = parts
          .take(parts.length - 1)
          .map(safaricomMessageKindOf)
          .whereType<String>()
          .toList();
      if (held.contains(
              SafaricomTransactionMessageKind.recommendationConfirmed.name) ||
          held.contains('commission')) {
        return false;
      }
      // Confirmed by any other Safaricom SMS than "no commission": the
      // commission-earning sale.
      return !(row['status'] == TransactionStatuses.doneConfirmed &&
          held.any((k) =>
              k !=
              SafaricomTransactionMessageKind.recommendationNoCommission.name));
    }).toList();
    if (pool.isEmpty) return null;
  }

  // 2. One payment, one candidate: the original row (lowest id) stands for
  // it, with the most hopeful status and latest dial of the group.
  final groups = <String, List<Map<String, dynamic>>>{};
  for (final row in pool) {
    final code = row['transactionId']?.toString().trim() ?? '';
    groups
        .putIfAbsent(code.isEmpty ? 'row:${idOf(row)}' : 'code:$code', () => [])
        .add(row);
  }

  final kind = safaricomMessageKindOf(trimmed);
  // Safaricom SMSes applied to a row are put in front of its reply; the
  // last part is the dial's own USSD answer, which still expects its SMS
  // (a USSD "have purchased" marks the row Confirmed before the SMS comes).
  bool holdsSameKind(Map<String, dynamic> row) {
    if (kind == null) return false;
    final parts = (row['ussdReply']?.toString() ?? '').split(RegExp(r'\n[•·]'));
    return parts
        .take(parts.length - 1)
        .any((part) => safaricomMessageKindOf(part) == kind);
  }

  int tierOf(Map<String, dynamic> row) {
    if (holdsSameKind(row)) return 2;
    final status = row['status']?.toString() ?? '';
    final redoInFlight = row['retryState'] == 'dispatching';
    return _awaitingSafaricomStatuses.contains(status) ||
            status == TransactionStatuses.doneConfirmed ||
            redoInFlight
        ? 0
        : 1;
  }

  final entries = <({Map<String, dynamic> row, int tier, int dispatchAt})>[];
  for (final group in groups.values) {
    group.sort((a, b) => idOf(a).compareTo(idOf(b)));
    var tier = 2;
    var dispatchAt = 0;
    for (final row in group) {
      final rowTier = tierOf(row);
      if (rowTier < tier) tier = rowTier;
      final at = safaricomDispatchTimeOf(row);
      if (at > dispatchAt) dispatchAt = at;
    }
    // A payment that took this kind of SMS in any of its rows has it.
    if (group.any(holdsSameKind)) tier = 2;
    // The kept row: the original, unless only another row of the payment
    // can still take the SMS.
    final kept = group.firstWhere(
      (row) => tierOf(row) <= tier,
      orElse: () => group.first,
    );
    entries.add((row: kept, tier: tier, dispatchAt: dispatchAt));
  }

  final bestTier = entries.map((e) => e.tier).reduce((a, b) => a < b ? a : b);
  if (bestTier == 2 && !allowConfirmedFallback) return null;
  final best = entries.where((e) => e.tier == bestTier).toList();

  // 4. Dial order. A dial cannot be answered before it is sent; allow a
  // little clock skew between the SMS timestamp and the stored dial time.
  const skewMs = 5000;
  final sentBefore =
      best.where((e) => e.dispatchAt <= smsTimestamp + skewMs).toList();
  final ordered = sentBefore.isNotEmpty ? sentBefore : best;
  ordered.sort((a, b) {
    final byDispatch = a.dispatchAt.compareTo(b.dispatchAt);
    return byDispatch != 0 ? byDispatch : idOf(a.row).compareTo(idOf(b.row));
  });
  // A "no commission" answer is for a later sale of the customer: of the
  // dials still waiting, the latest sent before it, never the first one
  // (which takes the commission confirmation).
  return noCommission ? ordered.last.row : ordered.first.row;
}

Map<String, dynamic>? uniqueSafaricomTransactionCandidate(
  Iterable<Map<String, dynamic>> candidates,
) {
  final iterator = candidates.iterator;
  if (!iterator.moveNext()) return null;
  final candidate = iterator.current;
  if (iterator.moveNext()) return null;
  return candidate;
}
