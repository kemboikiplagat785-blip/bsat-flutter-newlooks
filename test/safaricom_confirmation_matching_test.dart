import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/transaction_execution_safety.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _row(
  int id, {
  String status = TransactionStatuses.done,
  String code = '',
  int number = 712345678,
  int amount = 20,
  int timeStamp = 0,
  int? retryStartedAt,
  String reply = 'USSD reply',
  int simSubId = 1,
  String? retryState,
}) =>
    {
      'id': id,
      'status': status,
      'transactionId': code,
      'number': number,
      'amount': amount,
      'timeStamp': timeStamp,
      'retryStartedAt': retryStartedAt,
      'ussdReply': reply,
      'simSubId': simSubId,
      'retryState': retryState,
    };

const _purchased =
    'Thank you for choosing Safaricom. You have purchased 1GB for 0712345678';
const _submitted = 'Recommendation for 0712345678 submitted successfully';
const _recommended = 'You have successfully recommended offer to 0712345678';
const _ack =
    'Thank you for choosing Safaricom. Kindly wait as we process your request';

void main() {
  const t = 1700000000000;

  test('one candidate is picked', () {
    final row = _row(1, timeStamp: t);
    expect(
      pickSafaricomTransactionCandidate([row],
          message: _purchased, smsTimestamp: t + 3000),
      same(row),
    );
  });

  test('a burst of confirmations for one customer is served in dial order',
      () {
    final first = _row(1, code: 'AAA1111111', timeStamp: t);
    final second = _row(2, code: 'BBB2222222', timeStamp: t + 1000);
    final third = _row(3, code: 'CCC3333333', timeStamp: t + 2000);
    final rows = [third, first, second];

    final pick1 = pickSafaricomTransactionCandidate(rows,
        message: _purchased, smsTimestamp: t + 2001);
    expect(pick1!['id'], 1);

    // The first one now holds its SMS: the next SMS goes to the next dial.
    first['ussdReply'] = '$_purchased\n•\nUSSD reply';
    first['status'] = TransactionStatuses.doneConfirmed;
    final pick2 = pickSafaricomTransactionCandidate(rows,
        message: _purchased, smsTimestamp: t + 2002);
    expect(pick2!['id'], 2);

    second['ussdReply'] = '$_purchased\n•\nUSSD reply';
    final pick3 = pickSafaricomTransactionCandidate(rows,
        message: _purchased, smsTimestamp: t + 2003);
    expect(pick3!['id'], 3);
  });

  test('identical text for two dials of one bundle goes to the other dial', () {
    final confirmed = _row(1,
        status: TransactionStatuses.doneConfirmed,
        timeStamp: t,
        reply: '$_purchased\n•\nUSSD reply');
    final waiting = _row(2, timeStamp: t + 1000);
    expect(
      pickSafaricomTransactionCandidate([confirmed, waiting],
          message: _purchased, smsTimestamp: t + 2000)!['id'],
      2,
    );
  });

  test('a later SMS of the same kind via the gift path counts too', () {
    final gifted = _row(1,
        status: TransactionStatuses.doneConfirmed,
        timeStamp: t,
        reply: 'You have gifted 1GB to 0712***678. Thank you for caring\n'
            '· USSD reply');
    final waiting = _row(2, timeStamp: t + 1000);
    expect(
      pickSafaricomTransactionCandidate([gifted, waiting],
          message: 'You have gifted 1GB to 0712***678. Thank you for caring',
          smsTimestamp: t + 2000)!['id'],
      2,
    );
  });

  test('the midnight redo and its original count as one payment, the original',
      () {
    // The original (Second Attempt, being redone) and the redo's new row.
    final original = _row(1,
        status: TransactionStatuses.secondAttempt,
        code: 'QWE1234567',
        timeStamp: t - 86400000,
        retryStartedAt: t,
        retryState: 'dispatching');
    final redo = _row(9, code: 'QWE1234567', timeStamp: t + 500);
    expect(
      pickSafaricomTransactionCandidate([redo, original],
          message: _purchased, smsTimestamp: t + 4000)!['id'],
      1,
    );
  });

  test('a dial that looked failed comes after one waiting for Safaricom', () {
    final failed = _row(1, status: TransactionStatuses.error, timeStamp: t);
    final waiting =
        _row(2, status: TransactionStatuses.successfulPending, timeStamp: t + 1);
    expect(
      pickSafaricomTransactionCandidate([failed, waiting],
          message: _purchased, smsTimestamp: t + 3000)!['id'],
      2,
    );
  });

  test('a dial sent after the SMS is not picked over one sent before', () {
    final before = _row(1, timeStamp: t + 2000);
    final after = _row(2, timeStamp: t + 60000);
    expect(
      pickSafaricomTransactionCandidate([after, before],
          message: _purchased, smsTimestamp: t + 3000)!['id'],
      1,
    );
  });

  test('submitted then confirmed SMSes of one dial both go to it', () {
    final first = _row(1, timeStamp: t);
    final second = _row(2, timeStamp: t + 1000);
    final rows = [first, second];

    expect(
      pickSafaricomTransactionCandidate(rows,
          message: _submitted, smsTimestamp: t + 1500)!['id'],
      1,
    );
    first['status'] = TransactionStatuses.successfulPending;
    first['ussdReply'] = '$_submitted\n•\nUSSD reply';

    // The next "submitted" is the second dial's.
    expect(
      pickSafaricomTransactionCandidate(rows,
          message: _submitted, smsTimestamp: t + 2500)!['id'],
      2,
    );
    second['status'] = TransactionStatuses.successfulPending;
    second['ussdReply'] = '$_submitted\n•\nUSSD reply';

    // The first "recommended" confirms the first dial, then the second.
    expect(
      pickSafaricomTransactionCandidate(rows,
          message: _recommended, smsTimestamp: t + 3500)!['id'],
      1,
    );
    first['status'] = TransactionStatuses.doneConfirmed;
    first['ussdReply'] = '$_recommended\n•\n${first['ussdReply']}';
    expect(
      pickSafaricomTransactionCandidate(rows,
          message: _recommended, smsTimestamp: t + 4500)!['id'],
      2,
    );
  });

  test('a USSD "have purchased" answer still expects its SMS', () {
    // Confirmed by its own USSD answer, not by an SMS yet.
    final confirmedByUssd = _row(1,
        status: TransactionStatuses.doneConfirmed,
        timeStamp: t,
        reply: 'You have purchased 1GB');
    final pending = _row(2, timeStamp: t + 1000);
    expect(
      pickSafaricomTransactionCandidate([pending, confirmedByUssd],
          message: _purchased, smsTimestamp: t + 1500)!['id'],
      1,
    );
  });

  test('an SMS only already-confirmed rows match waits for its own row', () {
    final done = _row(1,
        status: TransactionStatuses.doneConfirmed,
        timeStamp: t,
        reply: '$_purchased\n•\nUSSD reply');
    // Another SMS of the same kind: most likely for a dial whose row is not
    // stored yet.
    expect(
      pickSafaricomTransactionCandidate([done],
          message: _purchased, smsTimestamp: t + 1000),
      isNull,
    );
    expect(
      pickSafaricomTransactionCandidate([done],
          message: _purchased,
          smsTimestamp: t + 1000,
          allowConfirmedFallback: true)!['id'],
      1,
    );
  });

  test('acknowledgements with no number are given out one per dial in order',
      () {
    final rows = [
      for (var i = 0; i < 3; i++)
        _row(i + 1,
            status: TransactionStatuses.advancedUssd,
            number: 700000000 + i,
            timeStamp: t + i * 800),
    ];
    // Narrowed to advanced dials of the SIM first, as the controller does.
    final candidates = advancedTransactionsForAcknowledgement(rows,
        smsTimestamp: t + 2500, simSubId: 1);
    expect(candidates, hasLength(3));
    expect(
      pickSafaricomTransactionCandidate(candidates,
          message: _ack, smsTimestamp: t + 2500)!['id'],
      1,
    );
    rows[0]['status'] = TransactionStatuses.doneConfirmed;
    final next = advancedTransactionsForAcknowledgement(rows,
        smsTimestamp: t + 2600, simSubId: 1);
    expect(
      pickSafaricomTransactionCandidate(next,
          message: _ack, smsTimestamp: t + 2600)!['id'],
      2,
    );
  });

  test('the SIM that received the SMS is preferred', () {
    final otherSim = _row(1, timeStamp: t, simSubId: 2);
    final sameSim = _row(2, timeStamp: t + 1000, simSubId: 1);
    expect(
      pickSafaricomTransactionCandidate([otherSim, sameSim],
          message: _purchased, smsTimestamp: t + 2000, simSubId: 1)!['id'],
      2,
    );
  });

  test('message kinds', () {
    expect(safaricomMessageKindOf(_submitted), 'recommendationSubmitted');
    expect(safaricomMessageKindOf(_recommended), 'recommendationConfirmed');
    expect(safaricomMessageKindOf(_ack), 'purchaseAcknowledged');
    expect(safaricomMessageKindOf('Recommendation failed'), 'failed');
    expect(safaricomMessageKindOf('Hello'), isNull);
  });

  group('a later sale\'s "no commission" SMS', () {
    const confirmed = 'You have successfully recommended offer to 0712345678. '
        'Total commission earned today is Ksh 2.';
    const noCommission = 'You have successfully recommended Sh20=250MB,24hr '
        'to 0712345678. You will not earn commission for this recommendation '
        'as the number has already been recommended today.';

    test('never turns the confirmed first sale into Pata Twice', () {
      expect(safaricomMessageKindOf(confirmed),
          SafaricomTransactionMessageKind.recommendationConfirmed.name);
      final first = _row(1,
          code: 'AAA1111111',
          status: TransactionStatuses.doneConfirmed,
          timeStamp: t,
          reply: '$confirmed\n•\nUSSD reply');
      final second = _row(2, code: 'BBB2222222', timeStamp: t + 600000);
      expect(
        pickSafaricomTransactionCandidate([first, second],
            message: noCommission, smsTimestamp: t + 601000)!['id'],
        2,
      );
      // The second sale's SMS before its row is stored: kept for later,
      // never given to the first.
      expect(
        pickSafaricomTransactionCandidate([first],
            message: noCommission,
            smsTimestamp: t + 601000,
            allowConfirmedFallback: true),
        isNull,
      );
    });

    test('goes to the later dial while both still wait', () {
      final first = _row(1, code: 'AAA1111111', timeStamp: t);
      final second = _row(2, code: 'BBB2222222', timeStamp: t + 600000);
      expect(
        pickSafaricomTransactionCandidate([first, second],
            message: noCommission, smsTimestamp: t + 601000)!['id'],
        2,
      );
      // ...and the first sale's commission SMS still finds the first.
      expect(
        pickSafaricomTransactionCandidate([first, second],
            message: confirmed, smsTimestamp: t + 602000)!['id'],
        1,
      );
    });
  });
}
