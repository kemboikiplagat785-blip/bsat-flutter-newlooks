// Phone B's final confirmations to Phone A: retries stop for jobs too old to
// matter, a queued confirmation is sent by one worker at a time, and a
// permanent Internet refusal (Phone A unknown or not paired online, as for
// phones paired only over LAN) is not repeated every minute.
import 'package:bsat/controllers/transaction_controller.dart';
import 'package:bsat/services/forwarding_transport.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/utils/forwarding_job_id.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/stage0_harness.dart';
import 'support/stage1_fakes.dart';

const _receipt = 'SJK1ABCD23';

String _jobAged(Duration age) =>
    'fwd_${_receipt}_${DateTime.now().subtract(age).millisecondsSinceEpoch}';

ForwardingSubmissionResult _failed(int? status) => ForwardingSubmissionResult(
      accepted: false,
      statusCode: status,
      details: {'success': false, 'statusCode': status},
    );

void main() {
  final h = Stage0Harness();

  setUpAll(Stage0Harness.setUpAllOnce);
  tearDownAll(Stage0Harness.tearDownAllOnce);
  tearDown(h.tearDown);

  setUp(() => h.setUp(prefs: {
        'user_device_name': 'Phone B',
        'jwt_token': 'test-jwt',
      }));

  Future<void> queueDue(String jobId, {int attempt = 3, String? lan}) async {
    final db = await h.db;
    await db.insert('forwardingConfirmations', {
      'forwardingJobId': jobId,
      'recipientDeviceName': 'Phone A',
      'transactionId': _receipt,
      'attempt': attempt,
      'nextAttemptAt': 0,
    });
    if (lan != null) {
      final now = DateTime.now().millisecondsSinceEpoch;
      await db.insert('forwardedSmsJobs', {
        'forwardingJobId': jobId,
        'state': 'completed',
        'createdAt': now,
        'updatedAt': now,
        'transport': lan,
      });
    }
  }

  Future<Map<String, Object?>> row(String jobId) async =>
      (await (await h.db).query('forwardingConfirmations',
              where: 'forwardingJobId = ?', whereArgs: [jobId]))
          .single;

  Future<void> runRetry({
    required RecordingForwardingTransport online,
    RecordingForwardingTransport? lan,
  }) =>
      h.capture(() => TransactionController(
            sqliteService: SQLiteService(),
            forwardingTransport: online,
            lanForwardingTransport: lan,
          ).retryPendingForwardingConfirmations());

  test('the job id gives its creation time', () {
    expect(forwardingJobCreatedAt('fwd_UL7QX5GO6O_1796668317906'),
        1796668317906);
    expect(forwardingJobCreatedAt('job-1'), isNull);
  });

  test('a confirmation for a job over 48 hours old is given up, not sent',
      () async {
    final jobId = _jobAged(const Duration(days: 3));
    await queueDue(jobId);
    final online = RecordingForwardingTransport();

    await runRetry(online: online);

    expect(online.submissions, isEmpty);
    expect((await row(jobId))['abandonedAt'], isNotNull,
        reason: 'kept, so the health check does not queue it again');
    expect(
      await SQLiteService()
          .dueForwardingConfirmations(DateTime.now().millisecondsSinceEpoch),
      isEmpty,
    );
  });

  test('a recent confirmation is still retried', () async {
    final jobId = _jobAged(const Duration(hours: 2));
    await queueDue(jobId);
    final online = RecordingForwardingTransport();

    await runRetry(online: online);

    expect(online.submissions, hasLength(1));
    final queued = await row(jobId);
    expect(queued['attempt'], 4);
    expect(queued['claimedUntil'], isNull, reason: 'claim released');
  });

  test('a confirmation another worker holds is not sent again', () async {
    final jobId = _jobAged(const Duration(hours: 2));
    await queueDue(jobId);
    expect(
      await SQLiteService().claimForwardingConfirmation(
          jobId, DateTime.now().millisecondsSinceEpoch),
      isTrue,
    );
    final online = RecordingForwardingTransport();

    await runRetry(online: online);

    expect(online.submissions, isEmpty);
    expect(
      await SQLiteService().claimForwardingConfirmation(
          jobId, DateTime.now().millisecondsSinceEpoch),
      isFalse,
      reason: 'one claim at a time',
    );
  });

  for (final status in [403, 404]) {
    test('an Internet refusal ($status) waits 30 minutes before the next try',
        () async {
      final jobId = _jobAged(const Duration(hours: 2));
      await queueDue(jobId);
      final online = RecordingForwardingTransport()..result = _failed(status);
      final before = DateTime.now().millisecondsSinceEpoch;

      await runRetry(online: online);

      final queued = await row(jobId);
      expect(queued['onlineRejectedAt'], isNotNull);
      expect(
        queued['nextAttemptAt'] as int,
        greaterThanOrEqualTo(before +
            TransactionController
                .forwardingConfirmationOnlineRejectedPause.inMilliseconds),
      );
    });
  }

  test('a passing failure (503) keeps the short retry', () async {
    final jobId = _jobAged(const Duration(hours: 2));
    await queueDue(jobId);
    final online = RecordingForwardingTransport()..result = _failed(503);

    await runRetry(online: online);

    final queued = await row(jobId);
    expect(queued['onlineRejectedAt'], isNull);
    expect(
      queued['nextAttemptAt'] as int,
      lessThan(DateTime.now().millisecondsSinceEpoch + 2 * 60 * 1000),
    );
  });

  group('a job that came over LAN, with the LAN unreachable', () {
    test('falls back to the Internet, and records a refusal there', () async {
      final jobId = _jobAged(const Duration(hours: 2));
      await queueDue(jobId, lan: 'lan');
      final lan = RecordingForwardingTransport()..result = _failed(null);
      final online = RecordingForwardingTransport()..result = _failed(403);

      await runRetry(online: online, lan: lan);

      expect(lan.submissions, hasLength(1));
      expect(online.submissions, hasLength(1));
      final queued = await row(jobId);
      expect(queued['onlineRejectedAt'], isNotNull);
      expect(
        queued['nextAttemptAt'] as int,
        lessThan(DateTime.now().millisecondsSinceEpoch + 2 * 60 * 1000),
        reason: 'the LAN is still tried at the normal pace',
      );
    });

    test('skips the Internet while its refusal is recent', () async {
      final jobId = _jobAged(const Duration(hours: 2));
      await queueDue(jobId, lan: 'lan');
      await SQLiteService().markForwardingConfirmationOnlineRejected(
          jobId, DateTime.now().millisecondsSinceEpoch);
      final lan = RecordingForwardingTransport()..result = _failed(null);
      final online = RecordingForwardingTransport();

      await runRetry(online: online, lan: lan);

      expect(lan.submissions, hasLength(1));
      expect(online.submissions, isEmpty);
    });
  });
}
