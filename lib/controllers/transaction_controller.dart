import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:another_telephony/telephony.dart';
import 'package:bsat/models/transaction.dart';
import 'package:bsat/services/ai_service.dart';
import 'package:bsat/services/auth_service.dart';
import 'package:bsat/services/backend_service.dart';
import 'package:bsat/services/contacts_service.dart';
import 'package:bsat/services/forwarding_transport.dart';
import 'package:bsat/services/forwarding_transport_selection.dart';
import 'package:bsat/services/internet_forwarding_transport.dart';
import 'package:bsat/services/lan/lan_forwarding_service.dart';
import 'package:bsat/services/lan/lan_local_identity.dart';
import 'package:bsat/services/lan/lan_peer_store.dart';
import 'package:bsat/services/lan_forwarding_transport.dart';
import 'package:bsat/services/payments.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/services/picture_reply_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/date_ops.dart';
import 'package:bsat/utils/forwarding_mode.dart';
import 'package:bsat/utils/offer_time_window.dart';
import 'package:flutter/foundation.dart';

import '../models/client.dart';
import '../models/code_signature.dart';
import '../services/rewards_service.dart';
import '../services/whatsapp_bot/sms_bot_service.dart';
import '../services/whatsapp_bot/whatsapp_bot_service.dart';
import '../services/sms_buy_for_another.dart';
import '../models/transaction_message.dart';
import '../models/ussd_code.dart';
import '../services/app_alerts/app_alert_service.dart';
import '../services/forwarding_health_notice.dart';
import '../services/client_service.dart';
import '../services/shared_preferences_service.dart';
import '../utils/forwarding_job_id.dart';
import '../utils/logger.dart';
import '../utils/forwarding_delivery_retry.dart';
import '../utils/top_up.dart';
import '../utils/repeat_purchase.dart';
import '../utils/reward_message.dart';
import '../utils/inactive_line_failure.dart';
import '../utils/transaction_categories.dart';
import '../utils/transaction_execution_safety.dart';
import '../utils/safaricom_retry_failure.dart';
import '../utils/transaction_reply.dart';

// import '../services/skills.dart';
import '../services/skills.dart';
import '../services/sms_sevice.dart';
import '../services/phone_service.dart';
import '../services/shop_order_service.dart';
import '../screens/messaging/whatsapp.dart';

enum ForwardingAttemptState {
  noConfiguration,
  configuredButUnavailable,
  configuredButPaused,
  forwardedSuccessfully,
}

enum ManualRetryResult {
  executionDispatched,
  executionAmbiguous,
  forwardingDispatched,
  forwardingFailed,
  rejected,
}

class ForwardingAttemptResult {
  final ForwardingAttemptState state;
  final int? transactionId;

  const ForwardingAttemptResult(this.state, {this.transactionId});
}

/// Orchestrates the full M-PESA → offer → USSD → transaction lifecycle.
/// Entry point is [makeTransaction], which parses inbound SMS, applies
/// business rules (blacklist, forwarding, subscription/tokens, offer state),
/// dials the mapped USSD (advanced or normal), records outcomes to SQLite,
/// and emits replies/side effects (auto-save contacts, send confirmations).
class TransactionController {
  static Timer? _forwardingConfirmationTimer;

  /// A tick of [_forwardingConfirmationTimer] is still running: the next one
  /// is skipped rather than overlapping it and sending the same work twice.
  static bool _forwardingTickRunning = false;

  /// [mergeSplitRepeatPurchases] has run in this isolate.
  static bool _splitRepeatPurchasesMerged = false;

  static final BsatLogger _forwardingLog = BsatLogger(tag: 'Forwarding');
  static final BsatLogger _replyCheckLog = BsatLogger(tag: 'ReplyCheck');

  /// A final confirmation is given up once its job is this old: Phone A has
  /// long stopped waiting for it, or the phone is gone, renamed or unpaired.
  static const Duration forwardingConfirmationMaxAge = Duration(hours: 48);

  /// After the backend refuses a confirmation for good (404 Phone A unknown
  /// online, 403 the phones not paired online), the Internet is not tried
  /// again for it for this long.
  static const Duration forwardingConfirmationOnlineRejectedPause =
      Duration(minutes: 30);
  static final Set<String> _activeTopUpTransactionCodes = <String>{};
  static final Set<int> _activePausedOfferResumes = <int>{};
  static final Set<int> _activePausedForwardingResumes = <int>{};
  static final Set<int> _activeManualRetries = <int>{};
  static const String _pausedOfferResumeClaimPrefix =
      '__BSAT_PAUSED_OFFER_RESUME__:';
  static const String _pausedOfferLocalExecutionClaim =
      '__BSAT_PAUSED_OFFER_LOCAL_EXECUTION__';
  static const String _pausedForwardingReply =
      'Paired device forwarding is configured but currently on pause. '
      'Will retry after initiation play';
  static const String _bsatPausedReply = kBsatPausedReply;

  /// [_bsatPausedReply] as rows saved by earlier versions have it.
  static const String _bsatPausedReplyBefore =
      'BSAT was paused on this phone. Retry it from History when you resume.';

  /// How far before the pause began a kept payment still counts as kept by
  /// it (clock drift, the pause tapped while a payment was being saved).
  static const Duration _bsatPauseSlack = Duration(minutes: 1);

  /// With no pause time saved, only payments this recent are retried.
  static const Duration _bsatPauseFallbackWindow = Duration(hours: 24);
  static const Duration _pausedOfferResumeClaimLease = Duration(seconds: 60);
  static const Duration _forwardingSubmissionClaimLease = Duration(minutes: 2);
  final PhoneService _phoneService;
  final SQLiteService _sqliteService;
  final PaymentOps _paymentOps;
  final SharedPreferencesService _sharedPreferencesService;

  /// Submits forwarded-SMS requests, their retries and final confirmations.
  final ForwardingTransport _forwardingTransport;

  /// Submits forwarding jobs whose persisted transport is `lan`, and the
  /// replies for jobs received over LAN. Never used for any other job.
  final ForwardingTransport _lanForwardingTransport;

  /// Whether a LAN destination is paired and answering now. Used only to
  /// pick destinations for *new* jobs, like the Internet presence ping.
  final Future<LanReachability> Function(String deviceName) _lanReachability;

  /// Decides the transport of *new* forwarding jobs from the destination's
  /// preference. Existing jobs use their persisted transport and are never
  /// re-resolved.
  final ForwardingTransportResolver _forwardingTransportResolver;

  TransactionController({
    PhoneService? phoneService,
    SQLiteService? sqliteService,
    PaymentOps? paymentOps,
    SharedPreferencesService? sharedPreferencesService,
    ForwardingTransport? forwardingTransport,
    ForwardingTransportPreferences? forwardingTransportPreferences,
    ForwardingTransport? lanForwardingTransport,
    Future<LanReachability> Function(String deviceName)? lanReachability,
    bool startConfirmationTimer = true,
  })  : _phoneService = phoneService ?? PhoneService(),
        _sqliteService = sqliteService ?? SQLiteService(),
        _paymentOps = paymentOps ?? PaymentOps(),
        _sharedPreferencesService =
            sharedPreferencesService ?? SharedPreferencesService(),
        _forwardingTransport =
            forwardingTransport ?? InternetForwardingTransport(),
        _lanForwardingTransport =
            lanForwardingTransport ?? LanForwardingTransport(),
        _lanReachability = lanReachability ?? LanServiceRegistry.probe,
        _forwardingTransportResolver = ForwardingTransportResolver(
          forwardingTransportPreferences ??
              SQLiteForwardingTransportPreferences(sqliteService),
        ) {
    if (startConfirmationTimer) {
      _forwardingConfirmationTimer ??= Timer.periodic(
        const Duration(seconds: 15),
        (_) async {
          if (_forwardingTickRunning) return;
          _forwardingTickRunning = true;
          try {
            if (!_splitRepeatPurchasesMerged) {
              _splitRepeatPurchasesMerged = true;
              await mergeSplitRepeatPurchases();
            }
            await _retryPendingForwardingConfirmations();
            await checkForwardingHealth();
            await _retryPendingForwardingDeliveries();
            await _retryPendingPataMoreNotices();
            await resolveInactiveLineFailures();
            await resolveSafaricomRetryFailures();
          } finally {
            _forwardingTickRunning = false;
          }
        },
      );
      _retryPendingForwardingDeliveries();
    }
  }

  Future<void> _retryPendingForwardingDeliveries() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final due = await _sqliteService.dueForwardingDeliveryRetries(now);
    for (final row in due) {
      final jobId = row['forwardingJobId']?.toString() ?? '';
      final transactionId =
          int.tryParse(row['transactionRowId']?.toString() ?? '');
      final recipient = row['forwardingRecipientDeviceName']?.toString() ?? '';
      final message = row['initialMessage']?.toString() ?? '';
      final sender = row['forwardingSenderDeviceName']?.toString() ?? '';
      if (jobId.isEmpty ||
          transactionId == null ||
          recipient.isEmpty ||
          message.isEmpty ||
          sender.isEmpty) {
        continue;
      }
      // A retry uses the job's persisted transport; the destination's current
      // preference is not consulted. A job without one is never sent.
      final jobTransport = row['forwardingTransport'];
      final transport = _transportForJob(jobTransport);
      if (transport == null) {
        final attempt =
            (int.tryParse(row['attempt']?.toString() ?? '') ?? 0) + 1;
        final delay = forwardingDeliveryRetryDelayAfterAttempt(attempt);
        debugPrint(
          'Forwarding retry not sent: job=$jobId has no usable transport '
          '(${jobTransport ?? 'none'})',
        );
        await _sqliteService.scheduleForwardingDeliveryRetry(
          jobId,
          attempt: attempt,
          nextAttemptAt: delay == null
              ? 0
              : DateTime.now().add(delay).millisecondsSinceEpoch,
          lastFailure: 'Forwarding transport unavailable for this job',
        );
        continue;
      }
      final claimToken = _newForwardingSubmissionClaimToken(jobId);
      final claimed = await _sqliteService.claimForwardingSubmission(
        jobId,
        now: now,
        leaseExpiresAt: now + _forwardingSubmissionClaimLease.inMilliseconds,
        claimToken: claimToken,
      );
      if (!claimed) continue;
      var renewalInProgress = false;
      final claimRenewalTimer =
          Timer.periodic(const Duration(seconds: 30), (_) async {
        if (renewalInProgress) return;
        renewalInProgress = true;
        try {
          final renewed = await _sqliteService.renewForwardingSubmission(
            jobId,
            claimToken: claimToken,
            leaseExpiresAt: DateTime.now()
                .add(_forwardingSubmissionClaimLease)
                .millisecondsSinceEpoch,
          );
          if (!renewed) {
            debugPrint(
              'Forwarding retry claim was lost before submission completed: '
              'job=$jobId',
            );
          }
        } catch (error, stackTrace) {
          debugPrint(
            'Failed to renew forwarding retry claim: '
            'job=$jobId error=$error stackTrace=$stackTrace',
          );
        } finally {
          renewalInProgress = false;
        }
      });
      try {
        final result = await transport.submit(
          ForwardingSubmission(buildForwardedSmsRequestPayload(
            message: message,
            messageId: row['transactionId']?.toString() ?? '',
            transactionRowId: transactionId,
            forwardingJobId: jobId,
            senderDeviceName: sender,
            recipientDeviceName: recipient,
          )),
        );
        final attempt =
            (int.tryParse(row['attempt']?.toString() ?? '') ?? 0) + 1;
        final delay = forwardingDeliveryRetryDelayAfterAttempt(attempt);
        await _sqliteService.scheduleForwardingDeliveryRetry(
          jobId,
          attempt: attempt,
          nextAttemptAt: delay == null
              ? 0
              : DateTime.now().add(delay).millisecondsSinceEpoch,
          lastFailure: result.accepted
              ? null
              : jobTransport == 'lan'
                  ? 'LAN submission failed (${result.details['lanOutcome'] ?? 'unknown'})'
                  : 'HTTP/API submission failed (${result.details['statusCode'] ?? 'unknown'})',
        );
      } finally {
        claimRenewalTimer.cancel();
        await _sqliteService.releaseForwardingSubmission(
          jobId,
          claimToken: claimToken,
        );
      }
    }
  }

  /// The transport for a job whose persisted `forwardingTransport` is
  /// [persisted]. Only the exact values `online` and `lan` have one; NULL,
  /// empty or unknown values have none, and such a job is never sent.
  ForwardingTransport? _transportForJob(Object? persisted) =>
      switch (persisted) {
        'online' => _forwardingTransport,
        'lan' => _lanForwardingTransport,
        _ => null,
      };

  /// The transport for replies (receipt ACKs, final confirmations) to a job
  /// this device received: LAN when the job arrived over LAN, the Internet
  /// when it arrived over FCM or was claimed before claims recorded a
  /// transport (no claim, or a claim without one: every claim made by this
  /// version records it, a LAN claim always as `lan`). Null for any other
  /// recorded value: such a reply is not sent.
  Future<ForwardingTransport?> _replyTransportForInboundJob(
    String forwardingJobId,
  ) async {
    final inbound =
        await _sqliteService.getInboundForwardingTransport(forwardingJobId);
    return switch (inbound) {
      null || '' || 'online' => _forwardingTransport,
      'lan' => _lanForwardingTransport,
      _ => null,
    };
  }

  Future<bool> _isLanDestinationReachable(String deviceName) async {
    try {
      return await _lanReachability(deviceName) == LanReachability.reachable;
    } catch (_) {
      return false;
    }
  }

  static String _newForwardingSubmissionClaimToken(String jobId) =>
      '$jobId:${DateTime.now().microsecondsSinceEpoch}:'
      '${Random.secure().nextInt(1 << 32)}';

  @visibleForTesting
  Future<void> retryPendingForwardingConfirmations() =>
      _retryPendingForwardingConfirmations();

  Future<void> _retryPendingForwardingConfirmations() async {
    final due = await _sqliteService
        .dueForwardingConfirmations(DateTime.now().millisecondsSinceEpoch);

    for (final row in due) {
      final forwardingJobId = (row['forwardingJobId'] ?? '').toString();
      final recipientDeviceName = (row['recipientDeviceName'] ?? '').toString();
      final transactionId = row['transactionId']?.toString();
      final attempt = int.tryParse(row['attempt']?.toString() ?? '') ?? 1;

      if (forwardingJobId.isEmpty || recipientDeviceName.isEmpty) {
        continue;
      }

      final now = DateTime.now().millisecondsSinceEpoch;
      final createdAt = forwardingJobCreatedAt(forwardingJobId);
      if (createdAt != null &&
          now - createdAt > forwardingConfirmationMaxAge.inMilliseconds) {
        await _sqliteService.abandonForwardingConfirmation(
            forwardingJobId, now);
        _forwardingLog.warn(
          'Confirmation given up: job older than '
          '${forwardingConfirmationMaxAge.inHours}h',
          {
            'jobId': forwardingJobId,
            'to': recipientDeviceName,
            'attempts': attempt,
          },
        );
        continue;
      }

      // Another isolate's worker may be sending it right now.
      if (!await _sqliteService.claimForwardingConfirmation(
          forwardingJobId, now)) {
        continue;
      }

      await _deliverForwardingConfirmation(
        forwardingJobId: forwardingJobId,
        recipientDeviceName: recipientDeviceName,
        transactionId: transactionId,
        // Each retry waits longer, up to a minute.
        attempt: attempt + 1,
        resultStatus: row['resultStatus']?.toString() ??
            TransactionStatuses.doneConfirmed,
        requiredTopUp: int.tryParse(row['requiredTopUp']?.toString() ?? ''),
        targetAmount: int.tryParse(row['targetAmount']?.toString() ?? ''),
      );
    }
  }

  /// Process a single payment SMS into a transaction.
  /// Steps (in order):
  /// 1) Housekeeping: optional auto-delete old transactions, trim SMS body.
  /// 2) Parse primitives: id, number, amount, name; blacklist check.
  /// 3) Forwarding: reroute if forwarding rules match (returns early).
  /// 4) Offer safety: pause if offers flagged as changed; reject invalid numbers/Airtel.
  /// 5) Resolve offer: pick USSD + SIM + retry/advanced flags; check subscription/token/auto-renew.
  /// 6) Compound amounts: attempt to combine smaller offers if exact match missing.
  /// 7) Guardrails: pause inactive offers; enqueue advanced calls if app inactive.
  /// 8) Execute USSD: advanced or standard dial; derive transaction status.
  /// 9) Persist result to SQLite, emit replies, and auto-save contact when enabled.
  ///
  Future<void> _sendForwardingConfirmation({
    required String forwardingJobId,
    required String recipientDeviceName,
    String? transactionId,
    String resultStatus = TransactionStatuses.doneConfirmed,
    int? requiredTopUp,
    int? targetAmount,
  }) async {
    await _sqliteService.queueForwardingConfirmation(
      forwardingJobId: forwardingJobId,
      recipientDeviceName: recipientDeviceName,
      transactionId: transactionId,
      resultStatus: resultStatus,
      requiredTopUp: requiredTopUp,
      targetAmount: targetAmount,
    );
    await _deliverForwardingConfirmation(
      forwardingJobId: forwardingJobId,
      recipientDeviceName: recipientDeviceName,
      transactionId: transactionId,
      attempt: 1,
      resultStatus: resultStatus,
      requiredTopUp: requiredTopUp,
      targetAmount: targetAmount,
    );
  }

  Future<void> _deliverForwardingConfirmation({
    required String forwardingJobId,
    required String recipientDeviceName,
    String? transactionId,
    required int attempt,
    required String resultStatus,
    int? requiredTopUp,
    int? targetAmount,
  }) async {
    final senderDeviceName = await forwardingDeviceName() ?? '';

    if (senderDeviceName.isEmpty || recipientDeviceName.isEmpty) {
      debugPrint(
        'FORWARDED_SMS CONFIRMATION: '
        'Missing sender/recipient device name. '
        'sender=$senderDeviceName, recipient=$recipientDeviceName',
      );
      await _sqliteService.scheduleForwardingConfirmationRetry(
        forwardingJobId,
        attempt: attempt,
        nextAttemptAt: DateTime.now()
            .add(const Duration(minutes: 5))
            .millisecondsSinceEpoch,
      );
      return;
    }

    // The confirmation goes back over the transport the job arrived on.
    final replyTransport = await _replyTransportForInboundJob(forwardingJobId);
    Duration? retryAfter;
    try {
      if (replyTransport == null) {
        throw StateError('no usable reply transport for this job');
      }
      final submission = ForwardingSubmission({
        'title': 'BSAT Online Forwarding',
        'body': 'Forwarded transaction confirmed',
        'senderDeviceName': senderDeviceName,
        'recipientDeviceName': recipientDeviceName,
        'data': {
          'type': 'forwarded_sms_ack',
          'ackKind': 'confirmed',
          'status': TransactionStatuses.doneConfirmed,
          'resultStatus': resultStatus,
          if (requiredTopUp != null) 'requiredTopUp': requiredTopUp,
          if (targetAmount != null) 'targetAmount': targetAmount,
          'forwardingJobId': forwardingJobId,
          'transactionId': transactionId ?? '',
          'senderDeviceName': senderDeviceName,
          'recipientDeviceName': recipientDeviceName,
        },
      });
      final viaLan = identical(replyTransport, _lanForwardingTransport);
      var result = await replyTransport.submit(submission);
      if (!result.accepted) {
        _forwardingLog.warn('Confirmation not delivered', {
          'jobId': forwardingJobId,
          'to': recipientDeviceName,
          'attempt': attempt,
          'transport': viaLan ? 'lan' : 'online',
          if (viaLan) 'lanOutcome': result.details['lanOutcome'],
          if (viaLan && result.details['lanReason'] != null)
            'lanReason': result.details['lanReason'],
          if (!viaLan) 'statusCode': result.statusCode,
        });
      }
      var onlineRejected = !viaLan && _isOnlineRejection(result);
      // The job came over LAN and Phone A cannot be reached there (Wi-Fi
      // asleep or changed): from the second try, the result also goes over
      // the Internet, so Phone A is not left Forwarded (Pending) until the
      // LAN comes back. Phone A applies a result once, however it arrives.
      // Not while the backend has just refused it for good: phones paired
      // only over LAN are not known to it, and asking again only repeats
      // the refusal.
      if (!result.accepted &&
          attempt >= 2 &&
          viaLan &&
          !await _onlineRecentlyRejected(forwardingJobId)) {
        debugPrint('FORWARDED_SMS CONFIRMATION: LAN failed for '
            'jobId=$forwardingJobId; trying the Internet');
        try {
          result = await _forwardingTransport.submit(submission);
          onlineRejected = _isOnlineRejection(result);
          if (!result.accepted) {
            _forwardingLog.warn('Confirmation Internet fallback failed', {
              'jobId': forwardingJobId,
              'to': recipientDeviceName,
              'statusCode': result.statusCode,
            });
          }
        } catch (e) {
          debugPrint('FORWARDED_SMS CONFIRMATION: Internet failed too: $e');
        }
      }
      if (onlineRejected) {
        await _sqliteService.markForwardingConfirmationOnlineRejected(
          forwardingJobId,
          DateTime.now().millisecondsSinceEpoch,
        );
        // Sent only over the Internet: wait as long as the refusal holds.
        if (!viaLan) retryAfter = forwardingConfirmationOnlineRejectedPause;
      }

      debugPrint(
        'FORWARDED_SMS CONFIRMATION SENT: '
        'jobId=$forwardingJobId, '
        'from=$senderDeviceName, '
        'to=$recipientDeviceName, '
        'result=${result.details}',
      );
    } catch (e) {
      debugPrint(
        'FORWARDED_SMS CONFIRMATION FAILED: $e',
      );
    }

    // Short gaps: Phone A shows Forwarded (Pending) until one gets through.
    // Once the user has been told Phone A is not receipting it (Phone A does
    // not know the job, or refuses it), every 10 minutes: each try is a LAN
    // connection, and dozens of such jobs a minute flood both phones.
    const retrySeconds = [5, 10, 15, 30, 60];
    final delaySeconds = attempt >= forwardingConfirmationAlertAttempts
        ? 600
        : retrySeconds[(attempt - 1).clamp(0, retrySeconds.length - 1).toInt()];
    await _sqliteService.scheduleForwardingConfirmationRetry(
      forwardingJobId,
      attempt: attempt,
      nextAttemptAt: DateTime.now()
          .add(retryAfter ?? Duration(seconds: delaySeconds))
          .millisecondsSinceEpoch,
    );
  }

  /// The backend's answer for a recipient it will not deliver to whatever
  /// the retry: 404 Phone A not registered online, 403 not paired online.
  static bool _isOnlineRejection(ForwardingSubmissionResult result) =>
      !result.accepted &&
      (result.statusCode == 404 || result.statusCode == 403);

  Future<bool> _onlineRecentlyRejected(String forwardingJobId) async {
    final row = await _sqliteService.getForwardingConfirmation(forwardingJobId);
    final at = int.tryParse(row?['onlineRejectedAt']?.toString() ?? '');
    return at != null &&
        DateTime.now().millisecondsSinceEpoch - at <
            forwardingConfirmationOnlineRejectedPause.inMilliseconds;
  }

// ADD THIS NEW PUBLIC METHOD HERE
  Future<void> sendForwardingConfirmation({
    required String forwardingJobId,
    required String recipientDeviceName,
    String? transactionId,
    String resultStatus = TransactionStatuses.doneConfirmed,
    int? requiredTopUp,
    int? targetAmount,
  }) async {
    await _sendForwardingConfirmation(
      forwardingJobId: forwardingJobId,
      recipientDeviceName: recipientDeviceName,
      transactionId: transactionId,
      resultStatus: resultStatus,
      requiredTopUp: requiredTopUp,
      targetAmount: targetAmount,
    );
  }

  Future<void> ensureForwardingConfirmation({
    required String forwardingJobId,
    required String recipientDeviceName,
    String? transactionId,
    String? resultStatus,
  }) async {
    // The row's own result: Pata Twice must not reach Phone A as Successful.
    final status = resultStatus ??
        await _forwardedResultStatus(forwardingJobId) ??
        TransactionStatuses.doneConfirmed;
    final inserted = await _sqliteService.queueForwardingConfirmationIfAbsent(
      forwardingJobId: forwardingJobId,
      recipientDeviceName: recipientDeviceName,
      transactionId: transactionId,
      resultStatus: status,
    );
    if (!inserted) return;
    await _deliverForwardingConfirmation(
      forwardingJobId: forwardingJobId,
      recipientDeviceName: recipientDeviceName,
      transactionId: transactionId,
      attempt: 1,
      resultStatus: status,
    );
  }

  Future<String?> _forwardedResultStatus(String forwardingJobId) async {
    final rows = await _sqliteService.queryCustom(
      'transactions',
      'forwardingJobId = ? AND status = ?',
      [forwardingJobId, TransactionStatuses.pataTwice],
      columns: ['status'],
      limit: 1,
    );
    return rows.isEmpty ? null : TransactionStatuses.pataTwice;
  }

  static int _lastForwardingHealthCheck = 0;

  /// Tries a confirmation this many times (about 15 minutes, a try a minute
  /// after the first few) before telling the user Phone A is not receipting it.
  static const forwardingConfirmationAlertAttempts = 18;

  /// Phone A waits this long for Phone B's result before telling the user.
  static const forwardedResultAlertAfter = Duration(minutes: 15);

  /// Keeps forwarded results flowing between paired phones, at most once a
  /// minute:
  /// - Phone B: a forwarded job sold here whose result never went to Phone
  ///   A (sold by a path that does not send one) is sent now.
  /// - Phone B: a result Phone A has not receipted after many tries, and
  ///   Phone A: a job Phone B has not confirmed after 15 minutes, are shown
  ///   in a notification: the phones' connection or settings are the cause.
  Future<void> checkForwardingHealth({bool force = false}) async {
    final now = DateTime.now();
    if (!force &&
        now.millisecondsSinceEpoch - _lastForwardingHealthCheck < 60000) {
      return;
    }
    _lastForwardingHealthCheck = now.millisecondsSinceEpoch;
    try {
      final localDevice = await forwardingDeviceName() ?? '';
      final dayAgo =
          now.subtract(const Duration(hours: 24)).millisecondsSinceEpoch;

      for (final row in await _sqliteService.unsentForwardedResults(dayAgo)) {
        final sender = row['forwardingSenderDeviceName']?.toString() ?? '';
        // Phone A's own row names itself as the sender.
        if (sender.isEmpty || sender == localDevice) continue;
        debugPrint('FORWARDING HEALTH: result of job '
            '${row['forwardingJobId']} never sent to $sender; sending');
        await ensureForwardingConfirmation(
          forwardingJobId: row['forwardingJobId'].toString(),
          recipientDeviceName: sender,
          transactionId: row['transactionId']?.toString(),
          resultStatus: row['status']?.toString(),
        );
      }

      final unreceipted =
          await _sqliteService.unreceiptedForwardingConfirmations(
        forwardingConfirmationAlertAttempts,
      );
      for (final entry
          in _groupByDevice(unreceipted, 'recipientDeviceName').entries) {
        final device = entry.key;
        final rows = entry.value;
        await showForwardingProblemNotice(
          key: 'unreceipted_$device',
          title: '$device is not receiving results',
          body: '${_describeJobs(rows)} succeeded on this phone, but $device '
              'has not received the result for over 15 minutes, so it may '
              'still show Forwarded (Pending). BSAT keeps sending it. On '
              '$device, check that BSAT is open, its internet or Wi-Fi is on, '
              'and battery saving is off for BSAT.',
        );
        await _markNotifiedJobs(rows);
      }

      final stuck = await _sqliteService.unconfirmedForwardedJobs(
        since: dayAgo,
        before: now.subtract(forwardedResultAlertAfter).millisecondsSinceEpoch,
      );
      for (final entry
          in _groupByDevice(stuck, 'forwardingRecipientDeviceName').entries) {
        final device = entry.key;
        final rows = entry.value;
        final one = rows.length == 1;
        await showForwardingProblemNotice(
          key: 'unconfirmed_$device',
          title: 'No result from $device',
          body: '${_describeJobs(rows)} forwarded to $device '
              '${one ? 'is' : 'are'} still Forwarded (Pending) after 15 '
              'minutes. If $device shows ${one ? 'it' : 'them'} as '
              'successful, its result is not reaching this phone: check that '
              'both phones have internet or the same Wi-Fi, BSAT is open on '
              '$device, and battery saving is off for BSAT on both.',
        );
        await _sqliteService
            .markForwardingProblemNotified(rows.map((r) => r['id']).toList());
      }
    } catch (e) {
      debugPrint('FORWARDING HEALTH: check failed: $e');
    }
  }

  static Map<String, List<Map<String, dynamic>>> _groupByDevice(
    List<Map<String, dynamic>> rows,
    String column,
  ) {
    final byDevice = <String, List<Map<String, dynamic>>>{};
    for (final row in rows) {
      final device = row[column]?.toString() ?? '';
      if (device.isEmpty) continue;
      byDevice.putIfAbsent(device, () => []).add(row);
    }
    return byDevice;
  }

  static String _describeJobs(List<Map<String, dynamic>> rows) {
    if (rows.length != 1) return '${rows.length} payments';
    final number = rows.single['number']?.toString() ?? '';
    return 'KSh ${rows.single['amount']} for '
        '${number.isEmpty ? 'a customer' : '0$number'}';
  }

  Future<void> _markNotifiedJobs(List<Map<String, dynamic>> rows) async {
    for (final row in rows) {
      await _sqliteService.updateStuff(
        {'forwardingProblemNotifiedAt': DateTime.now().millisecondsSinceEpoch},
        'forwardingJobId = ?',
        [row['forwardingJobId']],
        'transactions',
      );
    }
  }

  /// Phone A: [confirmedRow] was just confirmed by forwarding job
  /// [confirmingJobId]. When it is the combined (topped-up) transaction of a
  /// forwarded Second Attempt, that original moves to Pata More here and the
  /// device that reported the Second Attempt is told to do the same.
  /// Idempotent: a repeated confirmation queues nothing new.
  Future<void> completePataMoreFor(
    Map<String, dynamic> confirmedRow,
    String confirmingJobId,
  ) async {
    final confirmedId = int.tryParse(confirmedRow['id']?.toString() ?? '');
    if (confirmedId == null) return;
    final current = await _sqliteService.queryCustom(
      'transactions',
      'id = ?',
      [confirmedId],
      columns: ['status', 'parentTransactionId'],
      limit: 1,
    );
    final confirmedStatus = current.firstOrNull?['status'];
    if (confirmedStatus != TransactionStatuses.forwardedConfirmed &&
        confirmedStatus != TransactionStatuses.pataTwice) {
      return;
    }
    // The combined amount was sold without commission: the customer's
    // original is Pata Twice, not Pata More.
    final completedStatus = confirmedStatus == TransactionStatuses.pataTwice
        ? TransactionStatuses.pataTwice
        : TransactionStatuses.pataMore;
    final parentId =
        int.tryParse(current.first['parentTransactionId']?.toString() ?? '');
    final candidateIds = {confirmedId, if (parentId != null) parentId};
    // A confirmation of the Second Attempt job itself (Phone B succeeded
    // after all) is not a Pata More.
    final originals = await _sqliteService.queryCustom(
      'transactions',
      'id IN (${candidateIds.join(',')}) AND '
          "COALESCE(pataMoreJobId, '') NOT IN ('', ?) AND pataMoreState IS NULL",
      [confirmingJobId],
      columns: ['id', 'number', 'amount', 'source'],
    );
    for (final original in originals) {
      final claimed = await _sqliteService.updateStuff(
        {
          'status': completedStatus,
          'awaitingTopUp': 0,
          'canRetry': 0,
          'pataMoreState': 'pending',
          'pataMoreAttempt': 0,
          'pataMoreNextAttemptAt': 0,
        },
        'id = ? AND pataMoreState IS NULL',
        [original['id']],
        'transactions',
      );
      debugPrint(
        'PATA MORE: original=${original['id']} completed by '
        'job=$confirmingJobId, claimed=$claimed',
      );
      final amount = int.tryParse(original['amount']?.toString() ?? '') ?? 0;
      if (claimed == 1 &&
          await hasConfiguredReplyFor(completedStatus, amount)) {
        final source = original['source']?.toString().trim() ?? '';
        final sourceParts = source.split(RegExp(r'\s+'));
        await processReply(
          int.tryParse(original['number']?.toString() ?? '') ?? 0,
          completedStatus,
          sourceParts.first,
          sourceParts.skip(1).join(' '),
          amount,
          transactionKey: original['transactionId']?.toString(),
        );
      }
    }
    if (originals.isNotEmpty) await _retryPendingPataMoreNotices();
  }

  static const _pataMoreRetrySeconds = [5, 15, 30, 60, 120, 300];
  static const _pataMoreMaxAttempts = 24;

  Future<void> _retryPendingPataMoreNotices() async {
    final due = await _sqliteService.queryCustom(
      'transactions',
      "pataMoreState = 'pending' AND COALESCE(pataMoreNextAttemptAt, 0) <= ?",
      [DateTime.now().millisecondsSinceEpoch],
      columns: [
        'id',
        'transactionId',
        'pataMoreJobId',
        'pataMoreDeviceName',
        'pataMoreTransport',
        'pataMoreAttempt',
        'pataMoreNoticeStatus',
      ],
    );
    for (final row in due) {
      await _deliverPataMoreNotice(row);
    }
  }

  /// Changes the category of [ids] to [status] for good, as the user chose
  /// in History or on a transaction. Nothing redoes the row afterwards
  /// unless [status] itself is retried (Error, Second Attempt and the like).
  ///
  /// A row whose job went to a paired phone also changes there: that phone
  /// keeps its own copy and would otherwise redo it (a Second Attempt at
  /// midnight). It is told over the job's transport until it receipts.
  ///
  /// [onProgress] is told how many of the rows are done, as they are.
  Future<void> changeCategory(
    List<int> ids,
    String status, {
    void Function(int done, int total)? onProgress,
  }) async {
    if (ids.isEmpty || status.isEmpty) return;
    final keepsTopUp = status == TransactionStatuses.secondAttempt ||
        status == TransactionStatuses.unavailableOffer;
    final rows = await _sqliteService.queryCustom(
      'transactions',
      'id IN (${ids.toSet().join(',')})',
      [],
      columns: [
        'id',
        'pataMoreJobId',
        'pataMoreDeviceName',
        'pataMoreTransport',
        'forwardingJobId',
        'forwardingRecipientDeviceName',
        'forwardingTransport',
      ],
    );
    final total = rows.length;
    var done = 0;
    onProgress?.call(0, total);
    // Rows with no paired phone to tell get one UPDATE per chunk, so
    // thousands of them change in seconds.
    bool hasPairedJob(Map<String, dynamic> row) {
      String text(String key) => row[key]?.toString().trim() ?? '';
      final reported = text('pataMoreJobId').isNotEmpty;
      final jobId = reported ? text('pataMoreJobId') : text('forwardingJobId');
      final device = reported
          ? text('pataMoreDeviceName')
          : text('forwardingRecipientDeviceName');
      return jobId.isNotEmpty && device.isNotEmpty;
    }

    final local = [
      for (final row in rows)
        if (!hasPairedJob(row)) row['id'] as int,
    ];
    const chunkSize = 200;
    for (var i = 0; i < local.length; i += chunkSize) {
      final chunk = local.sublist(
          i, i + chunkSize > local.length ? local.length : i + chunkSize);
      await _sqliteService.updateStuff(
        {
          'status': status,
          if (!keepsTopUp) 'awaitingTopUp': 0,
          if (!keepsTopUp) 'alternativeExecuteAt': -1,
          // The user's choice wins over a paid repeat purchase's Pata Twice.
          if (status != TransactionStatuses.pataTwice) 'repeatFeePaid': 0,
        },
        'id IN (${chunk.join(',')})',
        [],
        'transactions',
      );
      done += chunk.length;
      onProgress?.call(done, total);
      debugPrint('CATEGORY CHANGED: ${chunk.length} transactions to=$status');
    }

    for (final row in rows) {
      if (!hasPairedJob(row)) continue;
      String text(String key) => row[key]?.toString().trim() ?? '';
      // The paired phone holding this job: the one that reported its Second
      // Attempt, else the one it was forwarded to.
      final reported = text('pataMoreJobId').isNotEmpty;
      final jobId = reported ? text('pataMoreJobId') : text('forwardingJobId');
      final device = reported
          ? text('pataMoreDeviceName')
          : text('forwardingRecipientDeviceName');
      final transport =
          reported ? row['pataMoreTransport'] : row['forwardingTransport'];
      final tellPairedPhone = jobId.isNotEmpty && device.isNotEmpty;
      await _sqliteService.updateStuff(
        {
          'status': status,
          if (!keepsTopUp) 'awaitingTopUp': 0,
          if (!keepsTopUp) 'alternativeExecuteAt': -1,
          if (status != TransactionStatuses.pataTwice) 'repeatFeePaid': 0,
          if (tellPairedPhone) ...{
            'pataMoreJobId': jobId,
            'pataMoreDeviceName': device,
            'pataMoreTransport': transport,
            'pataMoreNoticeStatus': status,
            'pataMoreState': 'pending',
            'pataMoreAttempt': 0,
            'pataMoreNextAttemptAt': 0,
          },
        },
        'id = ?',
        [row['id']],
        'transactions',
      );
      debugPrint('CATEGORY CHANGED: transaction=${row['id']} to=$status'
          '${tellPairedPhone ? ' paired=$device job=$jobId' : ''}');
      onProgress?.call(++done, total);
    }
    await _retryPendingPataMoreNotices();
  }

  /// Statuses a paired phone may set on this phone's copy of its job: the
  /// categories the user can choose.
  static const _pairedCategoryStatuses = {
    TransactionStatuses.doneConfirmed,
    TransactionStatuses.advancedUssd,
    TransactionStatuses.done,
    TransactionStatuses.forwarded,
    TransactionStatuses.forwardedPending,
    TransactionStatuses.forwardedConfirmed,
    TransactionStatuses.hasOkoa,
    TransactionStatuses.unavailableOffer,
    TransactionStatuses.secondAttempt,
    TransactionStatuses.pataMore,
    TransactionStatuses.pataTwice,
    TransactionStatuses.paused,
    TransactionStatuses.offerChanged,
    TransactionStatuses.blacklisted,
    TransactionStatuses.error,
    TransactionStatuses.masked,
  };

  /// Sends one Pata More notice over the transport of the Second Attempt job
  /// it is about, then schedules the next attempt until a receipt arrives.
  Future<void> _deliverPataMoreNotice(Map<String, dynamic> row) async {
    final jobId = row['pataMoreJobId']?.toString() ?? '';
    final recipient = row['pataMoreDeviceName']?.toString() ?? '';
    final sender = await forwardingDeviceName() ?? '';
    // A job stored before transports were recorded is Online.
    final transport = _transportForJob(row['pataMoreTransport'] ?? 'online');
    // Set when the user changed the category; otherwise a Pata More.
    final noticeStatus = row['pataMoreNoticeStatus']?.toString() ?? '';
    final status =
        noticeStatus.isEmpty ? TransactionStatuses.pataMore : noticeStatus;
    if (jobId.isNotEmpty &&
        recipient.isNotEmpty &&
        sender.isNotEmpty &&
        transport != null) {
      try {
        final result = await transport.submit(ForwardingSubmission({
          'title': 'BSAT Online Forwarding',
          'body': status == TransactionStatuses.pataMore
              ? 'Second Attempt completed after top-up'
              : 'Category changed on $sender',
          'senderDeviceName': sender,
          'recipientDeviceName': recipient,
          'data': {
            'type': 'forwarded_sms_pata_more',
            'status': status,
            'forwardingJobId': jobId,
            'transactionId': row['transactionId']?.toString() ?? '',
            'senderDeviceName': sender,
            'recipientDeviceName': recipient,
          },
        }));
        debugPrint(
          'PATA MORE NOTICE SENT: job=$jobId to=$recipient '
          'result=${result.details}',
        );
      } catch (e) {
        debugPrint('PATA MORE NOTICE FAILED: job=$jobId error=$e');
      }
    }
    final attempt =
        (int.tryParse(row['pataMoreAttempt']?.toString() ?? '') ?? 0) + 1;
    final delay = _pataMoreRetrySeconds[
        (attempt - 1).clamp(0, _pataMoreRetrySeconds.length - 1).toInt()];
    await _sqliteService.updateStuff(
      {
        'pataMoreAttempt': attempt,
        'pataMoreNextAttemptAt':
            DateTime.now().add(Duration(seconds: delay)).millisecondsSinceEpoch,
        if (attempt >= _pataMoreMaxAttempts) 'pataMoreState': 'failed',
      },
      "id = ? AND pataMoreState = 'pending'",
      [row['id']],
      'transactions',
    );
  }

  /// Phone A: Phone B received the Pata More notice for [forwardingJobId].
  /// [lanSenderDeviceName] is the authenticated peer when it came over LAN.
  Future<void> markPataMoreDelivered({
    required String forwardingJobId,
    required String ackSenderDeviceName,
    required String ackRecipientDeviceName,
    String? lanSenderDeviceName,
  }) async {
    // Device names are compared trimmed: an Online device name may carry
    // stray whitespace, while LAN peers and this device's own name are not.
    final localDeviceName = (await forwardingDeviceName() ?? '').trim();
    final ackSender = ackSenderDeviceName.trim();
    if (forwardingJobId.isEmpty ||
        (localDeviceName.isNotEmpty &&
            ackRecipientDeviceName.trim() != localDeviceName) ||
        (lanSenderDeviceName != null &&
            lanSenderDeviceName.trim() != ackSender)) {
      debugPrint('PATA MORE RECEIPT ignored: job=$forwardingJobId');
      return;
    }
    final transportCondition = lanSenderDeviceName != null
        ? "pataMoreTransport = 'lan'"
        : "COALESCE(pataMoreTransport, 'online') != 'lan'";
    final updated = await _sqliteService.updateStuff(
      {'pataMoreState': 'delivered', 'pataMoreNextAttemptAt': 0},
      'pataMoreJobId = ? AND TRIM(pataMoreDeviceName) = ? AND '
          "pataMoreState IN ('pending', 'failed') AND $transportCondition",
      [forwardingJobId, ackSender],
      'transactions',
    );
    debugPrint('PATA MORE RECEIPT: job=$forwardingJobId rows=$updated');
  }

  /// Phone B: the origin device says the Second Attempt of
  /// [forwardingJobId] was completed elsewhere after the customer topped up.
  /// Moves the row to Pata More. Returns whether the notice matched a job
  /// this device received from [senderDeviceName]; a matched notice is
  /// receipted, also when repeated. [lanSenderDeviceName] is the
  /// authenticated peer when it came over LAN.
  Future<bool> applyPataMoreNotice({
    required String forwardingJobId,
    required String senderDeviceName,
    required String recipientDeviceName,
    required String transactionId,
    String? status,
    String? lanSenderDeviceName,
  }) async {
    // A category the user chose on the origin phone, or a Pata More.
    final categoryChange = status != null &&
        status != TransactionStatuses.pataMore &&
        _pairedCategoryStatuses.contains(status);
    final localDeviceName = (await forwardingDeviceName() ?? '').trim();
    if (forwardingJobId.isEmpty ||
        senderDeviceName.trim().isEmpty ||
        (localDeviceName.isNotEmpty &&
            recipientDeviceName.trim() != localDeviceName)) {
      return false;
    }
    // The notice comes over the transport the job arrived on.
    final inbound =
        await _sqliteService.getInboundForwardingTransport(forwardingJobId);
    if (lanSenderDeviceName != null
        ? inbound != 'lan' ||
            lanSenderDeviceName.trim() != senderDeviceName.trim()
        : inbound == 'lan') {
      debugPrint('PATA MORE ignored: transport mismatch job=$forwardingJobId');
      return false;
    }
    final rows = await _sqliteService.queryCustom(
      'transactions',
      'forwardingJobId = ? AND TRIM(forwardingSenderDeviceName) = ?',
      [forwardingJobId, senderDeviceName.trim()],
      columns: ['id', 'transactionId'],
    );
    final isLocalRowId = RegExp(r'^[1-9]\d*$').hasMatch(transactionId);
    if (rows.isEmpty ||
        (transactionId.isNotEmpty &&
            !isLocalRowId &&
            !rows.any((row) => row['transactionId'] == transactionId))) {
      debugPrint('PATA MORE ignored: no matching job=$forwardingJobId');
      return false;
    }
    if (categoryChange) {
      // Whatever state this copy is in, except while it is being dialed: the
      // notice is then not receipted and comes again.
      final keepsTopUp = status == TransactionStatuses.secondAttempt ||
          status == TransactionStatuses.unavailableOffer;
      final busy = await _sqliteService.queryCustom(
        'transactions',
        'forwardingJobId = ? AND TRIM(forwardingSenderDeviceName) = ? AND '
            "(COALESCE(retryState, 'ready') IN ('claimed', 'dispatching') OR "
            'status = ?)',
        [
          forwardingJobId,
          senderDeviceName.trim(),
          TransactionStatuses.alternativeExecuting,
        ],
        columns: ['id'],
        limit: 1,
      );
      if (busy.isNotEmpty) {
        debugPrint('CATEGORY NOTICE deferred: job=$forwardingJobId is busy');
        return false;
      }
      final changed = await _sqliteService.updateStuff(
        {
          'status': status,
          if (!keepsTopUp) 'awaitingTopUp': 0,
          if (!keepsTopUp) 'alternativeExecuteAt': -1,
        },
        'forwardingJobId = ? AND TRIM(forwardingSenderDeviceName) = ?',
        [forwardingJobId, senderDeviceName.trim()],
        'transactions',
      );
      debugPrint('CATEGORY NOTICE applied: job=$forwardingJobId '
          'status=$status rows=$changed');
      return true;
    }
    final updated = await _sqliteService.updateStuff(
      {
        'status': TransactionStatuses.pataMore,
        'canRetry': 0,
        'timeStamp': DateTime.now().millisecondsSinceEpoch,
      },
      'forwardingJobId = ? AND TRIM(forwardingSenderDeviceName) = ? AND '
          'status = ?',
      [
        forwardingJobId,
        senderDeviceName.trim(),
        TransactionStatuses.secondAttempt,
      ],
      'transactions',
    );
    debugPrint('PATA MORE applied: job=$forwardingJobId rows=$updated');
    return true;
  }

  /// Sends the result of an alternative request back over the transport the
  /// request arrived on ([transport] `lan`); every other value, including a
  /// job from before LAN alternatives (NULL), is Online.
  Future<void> _sendForwardedAlternativeResult({
    required String forwardingJobId,
    required String recipientDeviceName,
    required String transactionId,
    required String status,
    required String ussdReply,
    Object? transport,
  }) async {
    final senderDeviceName = await forwardingDeviceName() ?? '';
    if (senderDeviceName.isEmpty || recipientDeviceName.isEmpty) {
      debugPrint(
        'ALT RESULT: cannot send jobId=$forwardingJobId; '
        'sender or recipient device name is missing',
      );
      return;
    }

    debugPrint(
      'ALT RESULT: sending status=$status jobId=$forwardingJobId '
      'transactionId=$transactionId to $recipientDeviceName'
      '${transport == 'lan' ? ' over LAN' : ''}',
    );
    final body = {
      'title': 'BSAT Online Forwarding',
      'body': 'Alternative USSD result',
      'senderDeviceName': senderDeviceName,
      'recipientDeviceName': recipientDeviceName,
      'data': {
        'type': 'forwarded_alt_result',
        'transactionId': transactionId,
        'forwardingJobId': forwardingJobId,
        'status': status,
        // Phone C's failure stays on Phone C.
        'ussdReply':
            status == TransactionStatuses.alternativeRetrying ? '' : ussdReply,
        'senderDeviceName': senderDeviceName,
        'recipientDeviceName': recipientDeviceName,
      },
    };
    try {
      // The result's receipt is processed by the existing handler; until
      // then the job stays pending and is retried on its own schedule.
      final result = transport == 'lan'
          ? (await _lanForwardingTransport.submit(ForwardingSubmission(body)))
              .details
          : await BackendService().post('/api/fcm/send-secure', body: body);
      debugPrint(
        'ALT RESULT: sent jobId=$forwardingJobId '
        'transactionId=$transactionId result=$result',
      );
    } catch (e) {
      debugPrint('ALT RESULT: failed jobId=$forwardingJobId: $e');
    }
  }

  Future<void> _queueForwardedAlternativeResult({
    required String forwardingJobId,
    required String state,
    required String status,
    required String transactionId,
    required String ussdReply,
    bool replaceDeliveredResult = false,
  }) async {
    final job = await _sqliteService.getAlternativeJob(forwardingJobId);
    if (job == null) return;
    // "Still retrying" only released the queue; the outcome replaces it.
    if (job['resultDeliveryState'] == 'delivered' &&
        !replaceDeliveredResult &&
        job['resultStatus'] != TransactionStatuses.alternativeRetrying) {
      return;
    }

    await _sqliteService.updateAlternativeJob(
      forwardingJobId,
      {
        'state': state,
        'localTransactionId': int.tryParse(transactionId),
        'resultStatus': status,
        'ussdReply': ussdReply,
        'resultDeliveryState': 'pending',
        'resultNextAttemptAt': 0,
        'updatedAt': DateTime.now().millisecondsSinceEpoch,
      },
    );
    await _retryPendingForwardedAlternativeResults(
      forwardingJobId: forwardingJobId,
    );
  }

  Future<void> _retryPendingForwardedAlternativeResults({
    String? forwardingJobId,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final rows = await _sqliteService.queryCustom(
      'alternativeJobs',
      '${forwardingJobId == null ? '' : 'forwardingJobId = ? AND '}'
          'resultDeliveryState = ? AND resultNextAttemptAt <= ?',
      [
        if (forwardingJobId != null) forwardingJobId,
        'pending',
        now,
      ],
    );

    for (final job in rows) {
      final jobId = job['forwardingJobId']?.toString() ?? '';
      if (jobId.isEmpty) continue;
      final attempt =
          (int.tryParse(job['resultAttempt']?.toString() ?? '') ?? 0) + 1;
      final claimed = await _sqliteService.claimAlternativeResultDelivery(
        forwardingJobId: jobId,
        now: now,
        nextAttemptAt: now + const Duration(seconds: 20).inMilliseconds,
        attempt: attempt,
      );
      if (claimed != 1) continue;

      await _sendForwardedAlternativeResult(
        forwardingJobId: jobId,
        recipientDeviceName: job['senderDeviceName']?.toString() ?? '',
        transactionId: job['transactionId']?.toString() ?? '',
        status: job['resultStatus']?.toString() ?? '',
        ussdReply: job['ussdReply']?.toString() ?? '',
        transport: job['transport'],
      );
    }
  }

  Future<bool> _completeForwardedAlternativeJobFromConfirmation({
    required String forwardingJobId,
    required String transactionId,
    required String ussdReply,
  }) async {
    final job = await _sqliteService.getAlternativeJob(forwardingJobId);
    if (job == null) return false;

    final resolvedAmbiguity = job['state'] == 'ambiguous' ||
        job['resultStatus'] == TransactionStatuses.alternativeAmbiguous;
    final replacesPendingResult =
        job['resultStatus'] == TransactionStatuses.successfulPending;
    final firstResultAwaitingAck =
        replacesPendingResult && job['resultDeliveryState'] != 'delivered';
    final alreadyConfirmed =
        job['resultStatus'] == TransactionStatuses.doneConfirmed;
    final updated = await _sqliteService.updateAlternativeJob(
      forwardingJobId,
      {
        'state': 'completed',
        'localTransactionId': int.tryParse(transactionId),
        if (!firstResultAwaitingAck)
          'resultStatus': TransactionStatuses.doneConfirmed,
        if (!firstResultAwaitingAck) 'ussdReply': ussdReply,
        'updatedAt': DateTime.now().millisecondsSinceEpoch,
      },
      expectedState: resolvedAmbiguity ? 'ambiguous' : null,
    );
    if (updated != 1) return false;
    if (firstResultAwaitingAck) {
      debugPrint(
        'ALT_QUEUE: final confirmation recorded for $forwardingJobId; '
        'waiting for first-success result receipt before sending final result',
      );
      return true;
    }
    await _queueForwardedAlternativeResult(
      forwardingJobId: forwardingJobId,
      state: 'completed',
      status: TransactionStatuses.doneConfirmed,
      transactionId: transactionId,
      ussdReply: ussdReply,
      // Anything Phone B has so far (such as Okoa) gives way to a confirmation.
      replaceDeliveredResult: !alreadyConfirmed,
    );
    debugPrint(
      'ALT DELIVERY RESULT: job=$forwardingJobId, transaction=$transactionId',
    );
    return true;
  }

  Future<void> completeForwardedAlternativeResultAcknowledgement(
    String forwardingJobId,
  ) async {
    final job = await _sqliteService.getAlternativeJob(forwardingJobId);
    if (job == null ||
        job['state'] != 'completed' ||
        job['resultStatus'] != TransactionStatuses.successfulPending) {
      return;
    }
    final localTransactionId =
        int.tryParse(job['localTransactionId']?.toString() ?? '');
    if (localTransactionId == null) return;
    final transactionRows = await _sqliteService.queryCustom(
      'transactions',
      'id = ? AND forwardingJobId = ? AND status = ?',
      [
        localTransactionId,
        forwardingJobId,
        TransactionStatuses.doneConfirmed,
      ],
      columns: ['ussdReply'],
      limit: 1,
    );
    if (transactionRows.isEmpty) return;
    await _queueForwardedAlternativeResult(
      forwardingJobId: forwardingJobId,
      state: 'completed',
      status: TransactionStatuses.doneConfirmed,
      transactionId: localTransactionId.toString(),
      ussdReply: transactionRows.first['ussdReply']?.toString() ?? '',
      replaceDeliveredResult: true,
    );
  }

  Future<void> _reportForwardedAlternativeFirstSuccess({
    required String forwardingJobId,
    required String transactionId,
    required String ussdReply,
  }) async {
    final job = await _sqliteService.getAlternativeJob(forwardingJobId);
    if (job == null) {
      return;
    }
    if (job['state'] == 'completed') {
      if (job['resultStatus'] == TransactionStatuses.successfulPending) {
        await _retryPendingForwardedAlternativeResults(
          forwardingJobId: forwardingJobId,
        );
      }
      return;
    }
    if (job['resultStatus'] == TransactionStatuses.doneConfirmed) return;
    debugPrint(
      'ALT_QUEUE: $forwardingJobId first-success detected; '
      'transaction=$transactionId',
    );
    await _queueForwardedAlternativeResult(
      forwardingJobId: forwardingJobId,
      state: 'awaiting_confirmation',
      status: TransactionStatuses.successfulPending,
      transactionId: transactionId,
      ussdReply: ussdReply,
    );
  }

  Future<void> _recoverSuccessfulPendingAlternativeResults() async {
    final rows = await _sqliteService.queryCustom(
      'transactions',
      'status = ? AND source = ? AND forwardingJobId IS NOT NULL '
          'AND forwardingJobId != ?',
      [
        TransactionStatuses.successfulPending,
        'manual',
        '',
      ],
      columns: ['id', 'forwardingJobId', 'ussdReply'],
    );
    for (final row in rows) {
      final forwardingJobId = row['forwardingJobId']?.toString() ?? '';
      final job = await _sqliteService.getAlternativeJob(forwardingJobId);
      if (job == null ||
          job['resultStatus'] == TransactionStatuses.doneConfirmed) {
        continue;
      }
      if (job['resultStatus'] != TransactionStatuses.successfulPending) {
        await _reportForwardedAlternativeFirstSuccess(
          forwardingJobId: forwardingJobId,
          transactionId: row['id']?.toString() ?? '',
          ussdReply: row['ussdReply']?.toString() ?? '',
        );
      }
    }
  }

  Future<bool> _completeAmbiguousAlternativeFromConfirmation({
    required String recipientNumber,
    required int? confirmationAmount,
    required int smsTimestamp,
    required String confirmationBody,
  }) async {
    if (!RegExp(r'^0\d{9}$').hasMatch(recipientNumber) ||
        confirmationAmount == null) {
      return false;
    }

    final jobs = await _sqliteService.getAlternativeJobsByState('ambiguous');
    final candidates = <Map<String, dynamic>>[];
    for (final job in jobs) {
      if (job['resultStatus'] != TransactionStatuses.alternativeAmbiguous) {
        continue;
      }
      final executionStartedAt =
          int.tryParse(job['executionStartedAt']?.toString() ?? '');
      if (executionStartedAt == null ||
          (executionStartedAt - smsTimestamp).abs() > 20 * 60 * 1000) {
        continue;
      }
      final expectedAmount = getAmount(job['smsMessage']?.toString() ?? '');
      if (expectedAmount != confirmationAmount) continue;

      final expectedNumber =
          extract9DigitNumber(job['smsMessage']?.toString() ?? '');
      if (expectedNumber <= 0) continue;
      var normalizedExpected = normalizeIncomingCallNumber(
        expectedNumber.toString().padLeft(9, '0'),
      );
      if (normalizedExpected.length == 9) {
        normalizedExpected = '0$normalizedExpected';
      }
      if (normalizedExpected != recipientNumber) continue;
      candidates.add(job);
    }

    if (candidates.length != 1) {
      debugPrint(
        'AMBIGUOUS ALT CONFIRMATION: exact recipient/amount/time match '
        'count=${candidates.length}; leaving unresolved',
      );
      return false;
    }

    final job = candidates.single;
    final forwardingJobId = job['forwardingJobId']?.toString() ?? '';
    if (forwardingJobId.isEmpty) return false;
    final completed = await _completeForwardedAlternativeJobFromConfirmation(
      forwardingJobId: forwardingJobId,
      transactionId: job['transactionId']?.toString() ?? '',
      ussdReply: confirmationBody,
    );
    if (completed) {
      debugPrint(
        'AMBIGUOUS ALT CONFIRMATION matched safely: '
        'job=$forwardingJobId, recipient=$recipientNumber, '
        'amount=$confirmationAmount',
      );
    }
    return completed;
  }

// YOUR EXISTING METHOD STAYS EXACTLY THE SAME
  Future<int?> makeTransactionGivenSmsBody(
    String smsBody, {
    String? address,
    String? forwardingJobId,
    String? forwardingSenderDeviceName,
    int? parentTransactionId,
    String? forwardingSourceTransactionId,
    bool forwardingJobClaimed = false,
    int? retryTransactionId,
  }) async {
    debugPrint(
      'makeTransactionGivenSmsBody called with forwardingJobId=$forwardingJobId, '
      'forwardingJobClaimed=$forwardingJobClaimed, '
      'forwardingSourceTransactionId=$forwardingSourceTransactionId, '
      'parentTransactionId=$parentTransactionId, '
      'retryTransactionId=$retryTransactionId',
    );
    final jobId = forwardingJobId?.trim() ?? '';
    if (jobId.isNotEmpty) {
      Map<String, dynamic>? claim;
      if (!forwardingJobClaimed) {
        claim = await _sqliteService.claimForwardedSmsJob(
          forwardingJobId: jobId,
          sourceTransactionId: forwardingSourceTransactionId,
        );
        if (claim['claimed'] != true) {
          return _handleDuplicateForwardedSmsJob(
            jobId,
            int.tryParse(claim['localTransactionId']?.toString() ?? ''),
          );
        }
      }

      var localTransactionId = await _makeTransactionFromSmsBody(
        smsBody,
        address: address,
        forwardingJobId: forwardingJobId,
        forwardingSenderDeviceName: forwardingSenderDeviceName,
        parentTransactionId: parentTransactionId,
        retryTransactionId: retryTransactionId,
      );
      localTransactionId = await _foldIntoHeldRepeatPurchase(
        localTransactionId,
        smsBody: smsBody,
        forwardingJobId: jobId,
        senderDeviceName: forwardingSenderDeviceName,
      );
      await _sqliteService.completeForwardedSmsJob(
        jobId,
        localTransactionId: localTransactionId,
      );
      debugPrint(
        'Forwarded SMS job $jobId completed with localTransactionId=$localTransactionId',
      );
      return localTransactionId;
    }

    debugPrint(
      'makeTransactionGivenSmsBody: no forwardingJobId provided, proceeding with normal transaction creation. with address=$address, parentTransactionId=$parentTransactionId, retryTransactionId=$retryTransactionId, smsBody = $smsBody, forwardingSenderDeviceName = $forwardingSenderDeviceName, forwardingJobId = $forwardingJobId',
    );
    return _makeTransactionFromSmsBody(
      smsBody,
      address: address,
      forwardingJobId: forwardingJobId,
      forwardingSenderDeviceName: forwardingSenderDeviceName,
      parentTransactionId: parentTransactionId,
      retryTransactionId: retryTransactionId,
    );
  }

  Future<Map<String, dynamic>> claimForwardedSmsJob({
    required String forwardingJobId,
    String? sourceTransactionId,
    String transport = 'online',
  }) {
    return _sqliteService.claimForwardedSmsJob(
      forwardingJobId: forwardingJobId,
      sourceTransactionId: sourceTransactionId,
      transport: transport,
    );
  }

  Future<int?> acknowledgeDuplicateForwardedSmsJob(
    String forwardingJobId, {
    int? localTransactionId,
  }) {
    return _handleDuplicateForwardedSmsJob(
      forwardingJobId,
      localTransactionId,
    );
  }

  Future<int?> _handleDuplicateForwardedSmsJob(
    String forwardingJobId,
    int? localTransactionId,
  ) async {
    var existing = await _sqliteService.queryCustom(
      'transactions',
      'forwardingJobId = ?',
      [forwardingJobId],
      limit: 1,
    );
    if (existing.isEmpty && localTransactionId != null) {
      existing = await _sqliteService.queryCustom(
        'transactions',
        'id = ?',
        [localTransactionId],
        limit: 1,
      );
    }
    if (existing.isEmpty) return localTransactionId;

    final transaction = existing.first;
    if (isFinalSaleStatus(transaction['status']?.toString())) {
      final sender =
          transaction['forwardingSenderDeviceName']?.toString() ?? '';
      if (sender.isNotEmpty) {
        await sendForwardingConfirmation(
          forwardingJobId: forwardingJobId,
          recipientDeviceName: sender,
          transactionId: transaction['id']?.toString(),
          resultStatus: transaction['status'].toString(),
        );
      }
    }
    return int.tryParse(transaction['id']?.toString() ?? '');
  }

  Future<int?> _makeTransactionFromSmsBody(
    String smsBody, {
    String? address,
    String? forwardingJobId,
    String? forwardingSenderDeviceName,
    int? parentTransactionId,
    int? retryTransactionId,
  }) async {
    TransactionMessage fakeMessage = TransactionMessage(
      body: smsBody,
      date: DateTime.now().millisecondsSinceEpoch,
      address: address,
    );

    return await makeTransaction(
      fakeMessage,
      forwardingJobId: forwardingJobId,
      forwardingSenderDeviceName: forwardingSenderDeviceName,
      parentTransactionId: parentTransactionId,
      retryTransactionId: retryTransactionId,
    );
  }

  Future<int?> makeTransaction(
    TransactionMessage smsMessage, {
    String? forwardingJobId,
    String? forwardingSenderDeviceName,
    int? parentTransactionId,
    int? retryTransactionId,
  }) async {
    final receiptCode =
        getMpesaCode(smsMessage.body ?? '').trim().toUpperCase();
    final isIncomingMpesaReceipt = forwardingJobId == null &&
        parentTransactionId == null &&
        (smsMessage.address?.trim().toUpperCase() == 'MPESA') &&
        receiptCode.isNotEmpty;

    if (!isIncomingMpesaReceipt) {
      return _makeTransaction(
        smsMessage,
        forwardingJobId: forwardingJobId,
        forwardingSenderDeviceName: forwardingSenderDeviceName,
        parentTransactionId: parentTransactionId,
        retryTransactionId: retryTransactionId,
      );
    }

    final claim = await _sqliteService.claimIncomingMpesaReceipt(receiptCode);
    if (claim['claimed'] != true) {
      return int.tryParse(claim['localTransactionId']?.toString() ?? '');
    }

    // WhatsApp bot: the payment of a customer's bot order buys the offer
    // they chose, for the number they chose.
    var shopMatched = false;
    try {
      final bot =
          await WhatsappBotPayments().claim(smsMessage.body ?? '', receiptCode);
      if (bot != null) {
        shopMatched = true;
        smsMessage = TransactionMessage(
          body: WhatsappBotPayments.bodyFor(smsMessage.body ?? '', bot),
          subscriptionId: smsMessage.subscriptionId,
          date: smsMessage.date,
          address: smsMessage.address,
        );
      }
    } catch (e) {
      debugPrint('WhatsApp bot payment check failed for $receiptCode: $e');
    }

    // Online shop "Buy for another number": the SMS shows the payer, so send
    // the bundle to the number the customer chose instead.
    if (!shopMatched) {
      try {
        final shop = await ShopOrderService()
            .matchIncoming(smsMessage.body ?? '', receiptCode);
        shopMatched = shop != null;
        if (shop != null && shop.body != smsMessage.body) {
          smsMessage = TransactionMessage(
            body: shop.body,
            subscriptionId: smsMessage.subscriptionId,
            date: smsMessage.date,
            address: smsMessage.address,
          );
        }
      } catch (e) {
        debugPrint('Shop order check failed for $receiptCode: $e');
      }
    }

    // The data-free way: the payer texted the number it is for first.
    if (!shopMatched) {
      try {
        final request = await SmsBuyForAnother().applyTo(smsMessage.body ?? '');
        if (request != null) {
          debugPrint('SMS BUY FOR ANOTHER: receipt=$receiptCode '
              'payer=${request.payer} recipient=${request.recipient}');
          smsMessage = TransactionMessage(
            body: request.body,
            subscriptionId: smsMessage.subscriptionId,
            date: smsMessage.date,
            address: smsMessage.address,
          );
        }
      } catch (e) {
        debugPrint('SMS buy-for-another check failed for $receiptCode: $e');
      }
    }

    final localTransactionId = await _makeTransaction(
      smsMessage,
      forwardingJobId: forwardingJobId,
      forwardingSenderDeviceName: forwardingSenderDeviceName,
      parentTransactionId: parentTransactionId,
      retryTransactionId: retryTransactionId,
    );
    await _sqliteService.completeIncomingMpesaReceipt(
      receiptCode,
      localTransactionId: localTransactionId,
    );
    return localTransactionId;
  }

  Future<int?> _makeTransaction(
    TransactionMessage smsMessage, {
    String? forwardingJobId,
    String? forwardingSenderDeviceName,
    int? parentTransactionId,
    int? retryTransactionId,
  }) async {
    // if (DateTime.now().millisecondsSinceEpoch > 1772303182000) return;

    bool autoSaveContacts =
        await _sharedPreferencesService.getAutoSaveContacts() ?? false;

    var contactService = ContactsService();

    int lastValidTimestampForDeletion =
        (await _sharedPreferencesService.getAutoDeleteAfterNumberOfDays() ??
                0) *
            86400000;

    if (lastValidTimestampForDeletion > 0) {
      int threshold =
          DateTime.now().millisecondsSinceEpoch - lastValidTimestampForDeletion;
      await _sqliteService
          .deleteWhere('transactions', 'timeStamp < ?', [threshold]);
    }

    bool isUsingToken = false;

    String mpesaCode = getMpesaCode(smsMessage.body ?? "");
    int number = extract9DigitNumber(smsMessage.body ?? "");
    int amount = getAmount(smsMessage.body);
    String name = getName(smsMessage.body ?? "");

    // An M-Pesa payment in a format the patterns above do not know: let the
    // AI read it. Only an amount written in the SMS itself is accepted.
    if (kAiEnabled &&
        amount == 0 &&
        smsMessage.address == "MPESA" &&
        (smsMessage.body ?? '').trim().isNotEmpty) {
      final reading = await AiService().readSms(smsMessage.body!);
      if (reading != null && reading.isPaymentReceived && reading.amount > 0) {
        amount = reading.amount;
        if (mpesaCode.isEmpty) mpesaCode = reading.transactionCode;
        if (name.trim().isEmpty) {
          name = '${reading.firstName} ${reading.lastName}'.trim();
        }
        debugPrint(
            'AI SMS: read Ksh $amount (code ${mpesaCode.isEmpty ? '-' : mpesaCode})');
      }
    }

    // A masked number (0712***678) is replaced by the full one from My
    // clients before anything else, so a payment kept as Paused, forwarded
    // or queued in a burst carries the full number too.
    if (number == 0 ||
        Client.fromMpesaMessage(smsMessage.body ?? '').formattedPhone.length <
            9) {
      final known = await getMaskedPhoneNumber(smsMessage);
      final fullNumber = int.tryParse(known?.formattedPhone ?? '') ?? 0;
      if (fullNumber > 0) {
        number = fullNumber;
        smsMessage = TransactionMessage(
          body: unmaskNumberInMessage(
                  known!.formattedPhone, smsMessage.body ?? '') ??
              smsMessage.body,
          subscriptionId: smsMessage.subscriptionId,
          date: smsMessage.date,
          address: smsMessage.address,
        );
        debugPrint('UNMASKED from My clients: $mpesaCode -> 0$number');
      }
    }

    // BSAT paused on this phone (Home → Pause BSAT): keep the payment as
    // Paused, without dialing or forwarding it. Jobs from a paired phone,
    // retries and top-up parts are stopped when they come to dial
    // (PhoneService's stopIfPaused) and kept as Paused too.
    if (forwardingJobId == null &&
        retryTransactionId == null &&
        parentTransactionId == null &&
        await _sharedPreferencesService.isBsatPaused()) {
      debugPrint('BSAT PAUSED: kept $mpesaCode (Ksh $amount) as Paused');
      if (number >= 100000000) {
        await _sendPausedReply(number, name, amount, mpesaCode);
      }
      return dontProcess(
        smsMessage.body ?? '',
        mpesaCode,
        number,
        '',
        amount,
        -1,
        status: TransactionStatuses.paused,
        reply: _bsatPausedReply,
        canRetry: false,
        source: name,
      );
    }

    Client client = Client.fromMpesaMessage(smsMessage.body ?? "");

    // print(number);

    String trimmedBody = smsMessage.body!.length > 160
        ? smsMessage.body!.substring(0, 160)
        : smsMessage.body!;

    if (number == 0 || client.formattedPhone.length < 9) {
      var client1 = await getMaskedPhoneNumber(smsMessage);
      // print(
      // "Client from masked number: ${client?.fullName}, ${client?.formattedPhone}");
      // print(client?.formattedPhone == null);
      if (client1?.formattedPhone != null) {
        number = int.parse(client1?.formattedPhone ?? "0");
        smsMessage = TransactionMessage(
          body: unmaskNumberInMessage(
                  client1?.formattedPhone ?? "0", smsMessage.body ?? "") ??
              smsMessage.body,
          subscriptionId: smsMessage.subscriptionId,
          date: smsMessage.date,
          address: smsMessage.address,
        );

        client = client1!;
      } else {
        if ((await _sharedPreferencesService.getForwardMaskedMessages() ??
                false) &&
            smsMessage.body != null) {
          final forwardingResult = await forwardIfNeeded(
            amount,
            trimmedBody,
            smsMessage.body ?? "",
            mpesaCode,
            number,
            name,
            autoSaveContacts,
            status: TransactionStatuses.forwarded,
          );
          if (forwardingResult.state ==
                  ForwardingAttemptState.configuredButUnavailable ||
              forwardingResult.state ==
                  ForwardingAttemptState.configuredButPaused) {
            return _persistUnavailableForwardingTransaction(
              transactionId: forwardingResult.transactionId,
              initialMessage: smsMessage.body ?? '',
              transactionCode: mpesaCode,
              number: number,
              amount: amount,
              source: name,
              destinationPaused: forwardingResult.state ==
                  ForwardingAttemptState.configuredButPaused,
            );
          }
          return forwardingResult.transactionId;
        } else {
          if (smsMessage.address == "MPESA" &&
              smsMessage.body!.contains("***")) {
            sendEvenInBackground('334', smsMessage.body ?? "",
                sendFirstPartOnly: true);
          }

          return await dontProcess(
            smsMessage.body ?? "",
            mpesaCode,
            number,
            '',
            amount,
            -1,
            status: TransactionStatuses.masked,
            reply: 'Could not extract a valid phone number from the message.',
            canRetry: false,
            source: name,
          );
        }
      }
    }

    // Saved (or renamed) here; the purchase itself is counted once by
    // recordClientPurchase after the bundle is dialed, so a new client starts
    // at 0, not 1 (else every first purchase counted twice).
    await ClientService().insertClient(client.copyWith(noOfPurchases: 0));

    UssdCode ussdCodeItem = await getUssdCodeForAmount(amount);

    bool blacklistExists = await numberIsBlacklisted(number);

    if (blacklistExists) {
      processReply(
        number,
        TransactionStatuses.blacklisted,
        name.split(' ')[0],
        name.trim().split(RegExp(r'\s+')).length > 1
            ? name.trim().split(RegExp(r'\s+'))[1]
            : '',
        amount,
        transactionKey: mpesaCode,
      );

      if (autoSaveContacts) {
        await contactService.addNewContact(
          name,
          '0$number',
        );
      }

      return await dontProcess(
        smsMessage.body ?? "",
        mpesaCode,
        number,
        '',
        amount,
        -1,
        status: TransactionStatuses.blacklisted,
        reply: 'Number is blacklisted',
        canRetry: false,
        source: name,
      );
    }

    // A redo (retryTransactionId: the midnight Second Attempt retry and the
    // like) is the same payment sent again, not a new payment: it is never a
    // top-up of, nor compounded with, another row, least of all itself.
    final isNewPayment =
        parentTransactionId == null && retryTransactionId == null;

    if (isNewPayment) {
      // The same M-PESA SMS seen again after it was added as a top-up part.
      if (mpesaCode.trim().isNotEmpty &&
          (await _sqliteService.queryCustom(
            'transactions',
            'number = ? AND ussdReply LIKE ?',
            [number, '%${_topUpPartMark(mpesaCode)}%'],
            columns: ['id'],
            limit: 1,
          ))
              .isNotEmpty) {
        debugPrint('TOP-UP PART: $mpesaCode was added already; ignored');
        return null;
      }
      await _fixOpenSecondAttemptTopUp(number, amount);
    }

    // Match only by customer, exact required amount, and persisted awaiting
    // state. If two rows qualify, leave this payment to the normal pipeline.
    final topUpCandidates = isNewPayment
        ? await _sqliteService.queryCustom(
            'transactions',
            'number = ? AND requiredTopUp = ? AND awaitingTopUp = 1 AND '
                'status IN (?, ?, ?)',
            [
              number,
              amount,
              TransactionStatuses.unavailableOffer,
              TransactionStatuses.forwardedPending,
              TransactionStatuses.secondAttempt,
            ],
          )
        : <Map<String, dynamic>>[];
    final matchingTopUpCandidates = topUpCandidates.where((candidate) {
      final candidateNumber =
          int.tryParse(candidate['number']?.toString() ?? '');
      final candidateRequiredTopUp =
          int.tryParse(candidate['requiredTopUp']?.toString() ?? '');
      return candidateNumber != null &&
          candidateRequiredTopUp != null &&
          matchesTopUpPayment(
            expectedCustomerNumber: candidateNumber,
            paymentCustomerNumber: number,
            requiredTopUp: candidateRequiredTopUp,
            paymentAmount: amount,
          );
    }).toList();
    if (isNewPayment) {
      final claimedTopUpRows = await _sqliteService.queryCustom(
        'transactions',
        'number = ? AND topUpTransactionId = ?',
        [number, mpesaCode],
        columns: ['id'],
        limit: 1,
      );
      if (claimedTopUpRows.isNotEmpty) {
        final claimedParentId =
            int.tryParse(claimedTopUpRows.first['id']?.toString() ?? '');
        if (claimedParentId != null) {
          final claimedChild = await _sqliteService.queryCustom(
            'transactions',
            'parentTransactionId = ?',
            [claimedParentId],
            columns: ['id'],
            limit: 1,
          );
          if (claimedChild.isNotEmpty) {
            return int.tryParse(claimedChild.first['id']?.toString() ?? '');
          }
          if (_activeTopUpTransactionCodes.contains(mpesaCode)) return null;
          final parentRows = await _sqliteService.queryCustom(
            'transactions',
            'id = ?',
            [claimedParentId],
            columns: ['targetAmount'],
            limit: 1,
          );
          final claimedTarget = parentRows.isEmpty
              ? null
              : int.tryParse(
                  parentRows.first['targetAmount']?.toString() ?? '');
          if (claimedTarget != null) {
            _activeTopUpTransactionCodes.add(mpesaCode);
            try {
              return await makeTransactionGivenSmsBody(
                alterMpesaMessage(smsMessage.body ?? '', claimedTarget),
                address: smsMessage.address,
                parentTransactionId: claimedParentId,
              );
            } finally {
              _activeTopUpTransactionCodes.remove(mpesaCode);
            }
          }
          return null;
        }
      }
    }
    if (isNewPayment &&
        matchingTopUpCandidates.isEmpty &&
        await _applyPartialTopUp(
          number: number,
          amount: amount,
          mpesaCode: mpesaCode,
          simSubId: smsMessage.subscriptionId ?? 0,
        )) {
      return null;
    }
    if (matchingTopUpCandidates.length == 1) {
      final original = matchingTopUpCandidates.single;
      final originalId = int.tryParse(original['id'].toString());
      final targetAmount =
          int.tryParse(original['targetAmount']?.toString() ?? '');
      if (originalId != null &&
          targetAmount != null &&
          targetAmount ==
              combinedTransactionAmount(
                int.tryParse(original['amount']?.toString() ?? '') ?? 0,
                amount,
              )) {
        final claimed = await _sqliteService.updateStuff(
          {'awaitingTopUp': 0, 'topUpTransactionId': mpesaCode},
          'id = ? AND awaitingTopUp = 1',
          [originalId],
          'transactions',
        );
        if (claimed == 1) {
          if (_activeTopUpTransactionCodes.contains(mpesaCode)) return null;
          _activeTopUpTransactionCodes.add(mpesaCode);
          final existingCombined = await _sqliteService.queryCustom(
            'transactions',
            'parentTransactionId = ?',
            [originalId],
            columns: ['id'],
            limit: 1,
          );
          if (existingCombined.isNotEmpty) {
            _activeTopUpTransactionCodes.remove(mpesaCode);
            return int.tryParse(existingCombined.first['id'].toString());
          }

          // A held repeat purchase: the fee is paid, so the held payment
          // itself is sold (the offer, 20, not 21), in place: it moves from
          // Second Attempt to Pata Twice.
          if (isRepeatPurchaseHold(original['ussdReply']?.toString())) {
            try {
              return await _sellPaidRepeatPurchase(
                original,
                address: smsMessage.address,
              );
            } finally {
              _activeTopUpTransactionCodes.remove(mpesaCode);
            }
          }
          final combinedSms = alterMpesaMessage(
            smsMessage.body ?? '',
            combinedTransactionAmount(
              int.tryParse(original['amount']?.toString() ?? '') ?? 0,
              amount,
            ),
          );
          try {
            int? combinedId = await makeTransactionGivenSmsBody(
              combinedSms,
              address: smsMessage.address,
              parentTransactionId: originalId,
            );
            if (combinedId == null) {
              final forwardedRows = await _sqliteService.queryCustom(
                'transactions',
                'parentTransactionId = ?',
                [originalId],
                columns: ['id'],
                orderBy: 'id DESC',
                limit: 1,
              );
              if (forwardedRows.isNotEmpty) {
                combinedId =
                    int.tryParse(forwardedRows.first['id']?.toString() ?? '');
              }
            }
            if (combinedId == null) {
              await _sqliteService.updateStuff(
                {'awaitingTopUp': 1, 'topUpTransactionId': null},
                'id = ? AND forwardingJobId IS NULL',
                [originalId],
                'transactions',
              );
              return null;
            }

            final combinedRows = await _sqliteService.queryCustom(
              'transactions',
              'id = ?',
              [combinedId],
              columns: [
                'forwardingJobId',
                'forwardingSenderDeviceName',
                'forwardingRecipientDeviceName',
                'forwardingTransport',
                'status',
              ],
              limit: 1,
            );
            if (combinedRows.isNotEmpty &&
                (combinedRows.first['forwardingJobId']?.toString().isNotEmpty ??
                    false)) {
              await _sqliteService.updateStuff(
                {
                  'forwardingJobId': combinedRows.first['forwardingJobId'],
                  'forwardingSenderDeviceName':
                      combinedRows.first['forwardingSenderDeviceName'],
                  'forwardingRecipientDeviceName':
                      combinedRows.first['forwardingRecipientDeviceName'],
                  // The job's transport travels with its identity.
                  'forwardingTransport':
                      combinedRows.first['forwardingTransport'],
                },
                'id = ?',
                [originalId],
                'transactions',
              );
            }
            return combinedId;
          } catch (_) {
            await _sqliteService.updateStuff(
              {'awaitingTopUp': 1, 'topUpTransactionId': null},
              'id = ? AND forwardingJobId IS NULL',
              [originalId],
              'transactions',
            );
            rethrow;
          } finally {
            _activeTopUpTransactionCodes.remove(mpesaCode);
          }
        }
      }
    }

    List<dynamic>? historicalCompound;
    if (retryTransactionId == null &&
        number >= 100000000 &&
        !(smsMessage.body ?? '')
            .contains(RegExp('airtel money', caseSensitive: false))) {
      historicalCompound = await unavailableAmountCanCompound(amount, number);
      if (historicalCompound[3] &&
          historicalCompound.length > 7 &&
          historicalCompound[7] == true) {
        final finalAmount = int.tryParse(historicalCompound[6].toString());
        if (finalAmount != null) {
          final previousAmount = finalAmount - amount;
          debugPrint(
            'COMPOUND FORWARDING: currentAmount=$amount '
            'previousAmount=$previousAmount finalAmount=$finalAmount',
          );

          final compoundMessage = alterMpesaMessage(
            smsMessage.body ?? '',
            finalAmount,
          );
          final configuredDevices =
              (await _sqliteService.queryAll('forwardingDevices')).where(
            (device) {
              final amounts = (device['amounts_to_forward']?.toString() ?? '')
                  .replaceAll(RegExp(r'[\[\]"]'), '')
                  .split(',')
                  .map((value) => value.trim());
              return amounts.contains('$finalAmount');
            },
          );
          final deviceNames = configuredDevices
              .map((device) => device['device_name']?.toString() ?? '')
              .where((deviceName) => deviceName.isNotEmpty)
              .join(',');

          final compoundForwardingResult = await forwardIfNeeded(
            finalAmount,
            compoundMessage.length > 160
                ? compoundMessage.substring(0, 160)
                : compoundMessage,
            compoundMessage,
            mpesaCode,
            number,
            name,
            autoSaveContacts,
            parentTransactionId: parentTransactionId,
          );
          debugPrint(
            'COMPOUND FORWARDING ROUTE: amount=$finalAmount '
            'configured=${compoundForwardingResult.state != ForwardingAttemptState.noConfiguration} '
            'device=${deviceNames.isEmpty ? 'none' : deviceNames}',
          );

          if (compoundForwardingResult.state ==
              ForwardingAttemptState.forwardedSuccessfully) {
            debugPrint(
              'COMPOUND FORWARDING: second SMS edited from $amount to '
              '$finalAmount and forwarded directly',
            );
            return compoundForwardingResult.transactionId;
          }
          if (compoundForwardingResult.state ==
                  ForwardingAttemptState.configuredButUnavailable ||
              compoundForwardingResult.state ==
                  ForwardingAttemptState.configuredButPaused) {
            return _persistUnavailableForwardingTransaction(
              transactionId: compoundForwardingResult.transactionId,
              initialMessage: compoundMessage,
              transactionCode: mpesaCode,
              number: number,
              amount: finalAmount,
              source: name,
              parentTransactionId: parentTransactionId,
              destinationPaused: compoundForwardingResult.state ==
                  ForwardingAttemptState.configuredButPaused,
            );
          }
        }
      }

      final matchingOffer = await _findMatchingUssdCode(
        amount,
        smsMessage.subscriptionId ?? 0,
      );
      final offerId = int.tryParse(matchingOffer?['id']?.toString() ?? '');
      final offerEnabled = matchingOffer == null ||
          matchingOffer['enabled'] == null ||
          matchingOffer['enabled'] == 1;
      if (offerId != null && !offerEnabled) {
        processReply(
          number,
          TransactionStatuses.paused,
          name.split(' ')[0],
          name.trim().split(RegExp(r'\s+')).length > 1
              ? name.trim().split(RegExp(r'\s+'))[1]
              : '',
          amount,
          transactionKey: mpesaCode,
        );

        final pausedCode = await selectBongaUssdCode(offerId);
        return await dontProcess(
          smsMessage.body ?? '',
          mpesaCode,
          number,
          pausedCode.replaceAll(RegExp(r'n'), '0$number'),
          amount,
          int.tryParse(matchingOffer['dialSim']?.toString() ?? '') ?? -1,
          status: TransactionStatuses.paused,
          reply: 'Offer paused. Please check/retry.',
          canRetry: false,
          source: name,
          forwardingJobId: forwardingJobId,
          forwardingSenderDeviceName: forwardingSenderDeviceName,
          targetOfferId: offerId,
          parentTransactionId: parentTransactionId,
        );
      }
    }

    // Bingwa repeat purchase: the customer already bought this bundle today.
    // Checked before forwarding, so an amount another phone sells is held
    // here too: this phone has the customer's payment and replies to them.
    // A forwarded job is checked too (Phone B): Phone A may not have the
    // offer, or may not know the first sale; Phone B then holds the job and
    // tells Phone A, which asks the customer for the fee.
    final historicallyCompounded = historicalCompound != null &&
        historicalCompound[3] == true &&
        historicalCompound.length > 7 &&
        historicalCompound[7] == true;
    // A repeat purchase of an offer with no repeat fee, or one whose fee
    // Phone A collected: sold as usual, and it is Pata Twice (Safaricom pays
    // commission only on the first).
    var repeatWithoutFee = false;
    // The repeat fee the customer paid for this sale, recorded with it.
    int? repeatFeeCollected;
    if (isNewPayment &&
        !historicallyCompounded &&
        !(smsMessage.body ?? '')
            .contains(RegExp('airtel money', caseSensitive: false))) {
      if (forwardingJobId != null && isRewardBundleMessage(smsMessage.body)) {
        // A free reward bundle the paired phone promised the customer:
        // sold now, never held for a repeat fee.
        debugPrint('REWARDS: $mpesaCode free bundle of KSh $amount from '
            '$forwardingSenderDeviceName; sold as a gift');
      } else if (forwardingJobId != null &&
          isRepeatFeePaidMessage(smsMessage.body)) {
        debugPrint('REPEAT PURCHASE: $mpesaCode KSh $amount forwarded with '
            'its repeat fee paid; sold as Pata Twice');
        repeatWithoutFee = true;
        repeatFeeCollected = repeatFeeOfMessage(smsMessage.body);
      } else {
        final repeat = await _holdRepeatPurchaseIfNeeded(
          body: smsMessage.body ?? '',
          mpesaCode: mpesaCode,
          number: number,
          amount: amount,
          name: name,
          simSubId: smsMessage.subscriptionId ?? 0,
          autoSaveContacts: autoSaveContacts,
          forwardingJobId: forwardingJobId,
          forwardingSenderDeviceName: forwardingSenderDeviceName,
        );
        if (repeat.heldId != null) return repeat.heldId;
        repeatWithoutFee = repeat.isRepeat;
      }
    }

    final forwardingResult = await forwardIfNeeded(
      amount,
      trimmedBody,
      smsMessage.body ?? "",
      mpesaCode,
      number,
      name,
      autoSaveContacts,
      parentTransactionId: parentTransactionId,
    );

    if (forwardingResult.state ==
        ForwardingAttemptState.forwardedSuccessfully) {
      return forwardingResult.transactionId;
    }
    if (forwardingResult.state ==
            ForwardingAttemptState.configuredButUnavailable ||
        forwardingResult.state == ForwardingAttemptState.configuredButPaused) {
      return _persistUnavailableForwardingTransaction(
        transactionId: forwardingResult.transactionId,
        initialMessage: smsMessage.body ?? '',
        transactionCode: mpesaCode,
        number: number,
        amount: amount,
        source: name,
        parentTransactionId: parentTransactionId,
        destinationPaused: forwardingResult.state ==
            ForwardingAttemptState.configuredButPaused,
      );
    }

    bool offersMightHaveChanged =
        await _sharedPreferencesService.getOffersMightHaveChanged() ?? false;

    if (offersMightHaveChanged) {
      processReply(
        number,
        TransactionStatuses.paused,
        name.split(' ')[0],
        name.trim().split(RegExp(r'\s+')).length > 1
            ? name.trim().split(RegExp(r'\s+'))[1]
            : '',
        amount,
        transactionKey: mpesaCode,
      );

      return await dontProcess(
        smsMessage.body ?? "",
        getMpesaCode(smsMessage.body ?? ""),
        extract9DigitNumber(smsMessage.body ?? ""),
        '',
        getAmount(smsMessage.body),
        -1,
        status: TransactionStatuses.paused,
        reply: 'Offers might have changed. Please check/retry.',
        canRetry: false,
        source: getName(smsMessage.body ?? ""),
        parentTransactionId: parentTransactionId,
      );
    }

    if ((number / 100000000 < 1) ||
        smsMessage.body!.contains(
          RegExp('airtel money', caseSensitive: false),
        )) {
      if (forwardingJobId == null) {
        processReply(
          number,
          TransactionStatuses.unavailableOffer,
          name.split(' ')[0],
          name.trim().split(RegExp(r'\s+')).length > 1
              ? name.trim().split(RegExp(r'\s+'))[1]
              : '',
          amount,
          transactionKey: mpesaCode,
        );
      }

      return await dontProcess(
        smsMessage.body ?? "",
        mpesaCode,
        number,
        '',
        amount,
        -1,
        status: TransactionStatuses.unavailableOffer,
        reply: 'Invalid number',
        canRetry: false,
        source: name,
        forwardingJobId: forwardingJobId,
        forwardingSenderDeviceName: forwardingSenderDeviceName,
      );
    }

    List<dynamic> ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive =
        await get0USSDToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive(
      amount,
      number,
      smsMessage.subscriptionId ?? 0,
    );

    final canCompound = historicalCompound ??
        (retryTransactionId == null
            ? await unavailableAmountCanCompound(amount, number)
            : null);

    if (canCompound != null && canCompound[3]) {
      ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive = canCompound;
      amount = canCompound[6];
    }
    // Open rows were added to this payment: the customer is topping up.
    final compounded = canCompound != null &&
        canCompound[3] == true &&
        canCompound.length > 7 &&
        canCompound[7] == true;

    // No offer for this amount, but it is a Bingwa offer the customer already
    // bought today plus its repeat fee (21 for 20): the fee was paid up front.
    var paidWithRepeatFee = false;
    if (ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[0]
            .toString()
            .isEmpty &&
        forwardingJobId == null &&
        isNewPayment &&
        !compounded) {
      final repeatOffer = await _repeatOfferPaidWithFee(amount, number);
      final repeatAmount =
          int.tryParse(repeatOffer?['amount']?.toString() ?? '');
      if (repeatAmount != null) {
        final lookup =
            await get0USSDToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive(
          repeatAmount,
          number,
          smsMessage.subscriptionId ?? 0,
        );
        if (lookup[0].toString().isNotEmpty) {
          debugPrint('REPEAT PURCHASE: KSh $amount is KSh $repeatAmount plus '
              'its repeat fee; dialing KSh $repeatAmount');
          ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive = lookup;
          repeatFeeCollected = amount - repeatAmount;
          amount = repeatAmount;
          paidWithRepeatFee = true;
        }
      }
    }

    if (ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[0]
        .toString()
        .isEmpty) {
      if (ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive.length > 6) {
        final compoundedSmsBody = alterMpesaMessage(
          smsMessage.body ?? "",
          ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[6],
        );
        final compoundedForwarding = await forwardIfNeeded(
          ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[6],
          trimmedBody,
          compoundedSmsBody,
          mpesaCode,
          number,
          name,
          autoSaveContacts,
          parentTransactionId: parentTransactionId,
        );
        if (compoundedForwarding.state ==
            ForwardingAttemptState.forwardedSuccessfully) {
          return compoundedForwarding.transactionId;
        }
        if (compoundedForwarding.state ==
                ForwardingAttemptState.configuredButUnavailable ||
            compoundedForwarding.state ==
                ForwardingAttemptState.configuredButPaused) {
          return _persistUnavailableForwardingTransaction(
            transactionId: compoundedForwarding.transactionId,
            initialMessage: compoundedSmsBody,
            transactionCode: mpesaCode,
            number: number,
            amount: ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[6],
            source: name,
            parentTransactionId: parentTransactionId,
            destinationPaused: compoundedForwarding.state ==
                ForwardingAttemptState.configuredButPaused,
          );
        }
      }

      if (ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[0]
          .toString()
          .isEmpty) {
        final configuredTarget = await findConfiguredUnavailableTarget(amount);
        final targetOfferId = configuredTarget?.id;
        final targetAmount = configuredTarget?.amount;
        final requiredTopUp = calculateRequiredTopUp(amount, targetAmount);
        final shouldAwaitTopUp = requiredTopUp != null &&
            (forwardingJobId != null ||
                await hasConfiguredReplyFor(
                  TransactionStatuses.unavailableOffer,
                  amount,
                ));

        int forwardingLimit =
            await _sharedPreferencesService.getForwardUnavailableLimit() ?? 0;

        // The legacy all-avenues fan-out can return before the unavailable
        // transaction is persisted. When this payment qualifies for top-up,
        // leave it to the persisted Unavailable Offer path below; any
        // subsequent combined transaction uses normal amount-based forwarding.
        if (!shouldAwaitTopUp &&
            forwardingLimit > 0 &&
            amount < forwardingLimit) {
          bool forwarded = await forwardToAllAvenues(
            smsMessage.body ?? "",
            parentTransactionId: parentTransactionId,
          );
          if (forwarded) return null;
        }

        if (autoSaveContacts) {
          await contactService.addNewContact(
            name,
            '0$number',
          );
        }

        final unavailableTransactionId = await dontProcess(
          smsMessage.body ?? "",
          mpesaCode,
          number,
          '',
          amount,
          -1,
          status: TransactionStatuses.unavailableOffer,
          reply: shouldAwaitTopUp
              ? 'No offer found for this amount. Awaiting KSh '
                  '$requiredTopUp to reach KSh $targetAmount.'
              : 'No offer found for this amount. Attempted forwarding to all paired devices, but no devices available to forward to.',
          canRetry: false,
          source: name,
          forwardingJobId: forwardingJobId,
          forwardingSenderDeviceName: forwardingSenderDeviceName,
          parentTransactionId: parentTransactionId,
          awaitingTopUp: shouldAwaitTopUp,
          requiredTopUp: shouldAwaitTopUp ? requiredTopUp : null,
          targetAmount: shouldAwaitTopUp ? targetAmount : null,
          targetOfferId: targetOfferId,
        );
        if (forwardingJobId == null) {
          await processReply(
            number,
            TransactionStatuses.unavailableOffer,
            name.split(' ')[0],
            name.trim().split(RegExp(r'\s+')).length > 1
                ? name.trim().split(RegExp(r'\s+'))[1]
                : '',
            amount,
            transactionKey: mpesaCode,
          );
        }
        return unavailableTransactionId;
      }

      amount = ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[6];
    }

    if (!ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[5]) {
      processReply(
        number,
        TransactionStatuses.paused,
        name.split(' ')[0],
        name.trim().split(RegExp(r'\s+')).length > 1
            ? name.trim().split(RegExp(r'\s+'))[1]
            : '',
        amount,
        transactionKey: mpesaCode,
      );

      if (autoSaveContacts) {
        await contactService.addNewContact(
          name,
          '0$number',
        );
      }

      return await dontProcess(
        smsMessage.body ?? "",
        mpesaCode,
        number,
        ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[0],
        amount,
        ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[1],
        status: TransactionStatuses.paused,
        reply: 'Offer paused. Please check/retry.',
        canRetry: false,
        source: name,
        parentTransactionId: parentTransactionId,
        targetOfferId: int.tryParse(
          (await _findMatchingUssdCode(
                amount,
                smsMessage.subscriptionId ?? 0,
              ))?['id']
                  ?.toString() ??
              '',
        ),
      );
    }

    final matchedOffer = await _findMatchingUssdCode(
      amount,
      smsMessage.subscriptionId ?? 0,
    );
    final matchedOfferId = int.tryParse(matchedOffer?['id']?.toString() ?? '');
    if (matchedOfferId != null &&
        !await _isOfferWindowOpen(offerId: matchedOfferId)) {
      if (forwardingJobId == null) {
        await _sendPausedReply(number, name, amount, mpesaCode);
      }
      return dontProcess(
        smsMessage.body ?? '',
        mpesaCode,
        number,
        ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[0],
        amount,
        ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[1],
        status: TransactionStatuses.paused,
        reply: 'Offer is outside its configured execution time.',
        canRetry: false,
        source: name,
        forwardingJobId: forwardingJobId,
        forwardingSenderDeviceName: forwardingSenderDeviceName,
        targetOfferId: matchedOfferId,
        parentTransactionId: parentTransactionId,
      );
    }

    // A repeat purchase (the fee paid with it, paid later and now redone in
    // place, or no fee set on the offer) is sold as Pata Twice, never
    // Successful (Confirmed).
    var sellsAsPataTwice = paidWithRepeatFee || repeatWithoutFee;
    if (retryTransactionId != null) {
      final retried = (await _sqliteService.queryCustom(
        'transactions',
        'id = ?',
        [retryTransactionId],
        columns: ['ussdReply', 'topUpTransactionId', 'repeatFeePaid'],
        limit: 1,
      ))
          .firstOrNull;
      sellsAsPataTwice = retried != null &&
          (retried['repeatFeePaid'] == 1 ||
              (isRepeatPurchaseHold(retried['ussdReply']?.toString()) &&
                  (retried['topUpTransactionId']?.toString() ?? '')
                      .isNotEmpty));
    }

    bool hasPaid = await _paymentOps.hasActiveSubscription();

    if (!hasPaid) {
      bool canRenew = await _sharedPreferencesService.getAutoRenew() ?? false;
      int tokenBalance =
          await _sharedPreferencesService.getDeliveryTokens() ?? 0;

      if (tokenBalance > 0) {
        isUsingToken = true;
      } else if (canRenew) {
        // get last entry from payments table
        List<String> reply = await _paymentOps.autoRenewSubscription();

        if (reply[1] != TransactionStatuses.done) {
          return await dontProcess(
            smsMessage.body ?? "",
            mpesaCode,
            number,
            '',
            amount,
            -1,
            status: TransactionStatuses.error,
            reply: 'Auto-renewal failed: ${reply[0]}',
            canRetry: true,
            source: name,
            parentTransactionId: parentTransactionId,
          );
        }
      } else {
        if (autoSaveContacts) {
          await contactService.addNewContact(
            name,
            '0$number',
          );
        }

        return await dontProcess(
          smsMessage.body ?? "",
          mpesaCode,
          number,
          ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[0],
          amount,
          ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[1],
          source: name,
          canRetry: true,
          parentTransactionId: parentTransactionId,
        );
      }
    }

    if (matchedOfferId != null &&
        !await _isOfferWindowOpen(offerId: matchedOfferId)) {
      if (forwardingJobId == null) {
        await _sendPausedReply(number, name, amount, mpesaCode);
      }
      return dontProcess(
        smsMessage.body ?? '',
        mpesaCode,
        number,
        ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[0],
        amount,
        ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[1],
        status: TransactionStatuses.paused,
        reply: 'Offer is outside its configured execution time.',
        canRetry: false,
        source: name,
        forwardingJobId: forwardingJobId,
        forwardingSenderDeviceName: forwardingSenderDeviceName,
        targetOfferId: matchedOfferId,
        parentTransactionId: parentTransactionId,
      );
    }

    var transactionExecutionStartedAt = 0;
    List requestResponse = [];

    if (ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[4]) {
      debugPrint('advanced starting');

      final signature = await _sqliteService.codeSignatureFor(
        ussdCodeItem.id ?? -1,
        ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[0],
      );

      if (retryTransactionId != null &&
          await _sqliteService.claimTransactionRetry(retryTransactionId) != 1) {
        debugPrint(
          'Skipping stale midnight recovery for transaction '
          '$retryTransactionId before dispatch.',
        );
        return null;
      }
      if (retryTransactionId != null &&
          await _sqliteService.beginTransactionRetryDispatch(
                retryTransactionId,
              ) !=
              1) {
        await _sqliteService.releaseUndispatchedTransactionRetryClaim(
          retryTransactionId,
        );
        return null;
      }
      transactionExecutionStartedAt = DateTime.now().millisecondsSinceEpoch;
      requestResponse = await PhoneService().makeAdvancedRequest(
        ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[0],
        ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[1],
        codeSignature: signature,
        stopIfPaused: true,
      );

      requestResponse[1] = await transactionStatus(
        requestResponse,
        dialedNumber: getNumberFromCode(
            ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[0]),
      );

      if (requestResponse[1] == TransactionStatuses.error) {
        ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[2] = true;
      }
    } else {
      if (retryTransactionId != null &&
          await _sqliteService.claimTransactionRetry(retryTransactionId) != 1) {
        debugPrint(
          'Skipping stale midnight recovery for transaction '
          '$retryTransactionId before dispatch.',
        );
        return null;
      }
      if (retryTransactionId != null &&
          await _sqliteService.beginTransactionRetryDispatch(
                retryTransactionId,
              ) !=
              1) {
        await _sqliteService.releaseUndispatchedTransactionRetryClaim(
          retryTransactionId,
        );
        return null;
      }
      transactionExecutionStartedAt = DateTime.now().millisecondsSinceEpoch;
      requestResponse = await _dialPlainCode(
        PhoneService(),
        ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[0],
        ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[1],
        amount,
      );
      requestResponse[1] = await transactionStatus(
        requestResponse,
        dialedNumber: getNumberFromCode(
            ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[0]),
      );
    }

    debugPrint("Rechecking status after USSD execution: ${requestResponse[1]}");

    if (sellsAsPataTwice && _isSaleResult(requestResponse[1])) {
      debugPrint('REPEAT PURCHASE: fee paid; ${requestResponse[1]} is Pata '
          'Twice');
      requestResponse[1] = TransactionStatuses.pataTwice;
    }

    // BSAT was paused while this payment waited to dial: nothing was dialed.
    // Kept as Paused, without a token or a purchase counted, for Resume.
    if (PhoneService.isPausedResult(requestResponse)) {
      debugPrint('BSAT PAUSED: $mpesaCode (Ksh $amount) not dialed; '
          'kept as Paused');
      if (retryTransactionId != null) {
        await _keepRetryAsBsatPaused(retryTransactionId);
        return retryTransactionId;
      }
      if (forwardingJobId == null && number >= 100000000) {
        await _sendPausedReply(number, name, amount, mpesaCode);
      }
      return dontProcess(
        smsMessage.body ?? '',
        mpesaCode,
        number,
        ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[0],
        amount,
        ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[1],
        status: TransactionStatuses.paused,
        reply: _bsatPausedReply,
        canRetry: false,
        source: name,
        forwardingJobId: forwardingJobId,
        forwardingSenderDeviceName: forwardingSenderDeviceName,
        parentTransactionId: parentTransactionId,
        targetOfferId: matchedOfferId,
      );
    }

    if (retryTransactionId != null) {
      final recoveryReply = requestResponse.isNotEmpty
          ? requestResponse[0]?.toString() ?? ''
          : '';
      await _sqliteService.finishTransactionRetryClaim(
        retryTransactionId,
        ambiguousOutcome: requestResponse[1] != TransactionStatuses.error &&
            isAmbiguousTransactionOutcome(
              status:
                  requestResponse[1]?.toString() ?? TransactionStatuses.error,
              reply: recoveryReply,
            ),
        retryableOutcome: requestResponse[1] == TransactionStatuses.error,
      );
    }

    if (requestResponse[1] == TransactionStatuses.hasOkoa) {
      // This early return skips the alert below, so Okoa would never count
      // towards App Alerts → "failed in a row".
      unawaited(AppAlertService.instance.reportTransactionResult(
        status: TransactionStatuses.hasOkoa,
        number: number,
        amount: amount,
        offerId: matchedOfferId,
        offerName: matchedOffer?['offerName']?.toString(),
        customerName: name,
      ));
      processReply(
        number,
        TransactionStatuses.hasOkoa,
        name.split(' ')[0],
        name.trim().split(RegExp(r'\s+')).length > 1
            ? name.trim().split(RegExp(r'\s+'))[1]
            : '',
        amount,
        transactionKey: mpesaCode,
      );
      return await dontProcess(
        smsMessage.body ?? "",
        mpesaCode,
        number,
        ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[0],
        amount,
        ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[1],
        status: TransactionStatuses.hasOkoa,
        reply: requestResponse[0],
        canRetry: false,
        source: name,
        forwardingJobId: forwardingJobId,
        forwardingSenderDeviceName: forwardingSenderDeviceName,
        parentTransactionId: parentTransactionId,
      );
    }

    if (isUsingToken) {
      await _paymentOps.deductSingleToken();
    }

    await recordClientPurchase(number.toString(), name);

    final firstFailedTimeStamp =
        requestResponse[1] == TransactionStatuses.secondAttempt
            ? DateTime.now().millisecondsSinceEpoch
            : null;
    final transactionID = await _sqliteService.insertStuff(
      {
        'initialMessage': smsMessage.body,
        'transactionId': mpesaCode,
        'forwardingJobId': forwardingJobId,
        'forwardingSenderDeviceName': forwardingSenderDeviceName,
        'parentTransactionId': parentTransactionId,
        'targetOfferId': matchedOfferId,
        'number': number,
        'date': getNormalDate(DateTime.now()),
        'time': getNormalTime(DateTime.now()),
        'ussdDialed': ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[0],
        'ussdReply': requestResponse[0],
        'amount': amount,
        'smsDate': getNormalDate(
          DateTime.fromMillisecondsSinceEpoch(smsMessage.date ?? 0),
        ),
        'smsTime': getNormalTime(
          DateTime.fromMillisecondsSinceEpoch(smsMessage.date ?? 0),
        ),
        'status': requestResponse[1] == "" ? "No reply" : requestResponse[1],
        if (sellsAsPataTwice) 'repeatFeePaid': 1,
        if (sellsAsPataTwice && (repeatFeeCollected ?? 0) > 0)
          'repeatFeeAmount': repeatFeeCollected,
        if (firstFailedTimeStamp != null)
          'firstFailedTimeStamp': firstFailedTimeStamp,
        'simSubId': ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[1],
        'source': name,
        'timeStamp': transactionExecutionStartedAt,
        'canRetry':
            ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[2] ? 1 : 0,
      },
      'transactions',
    );
    await _retryUnresolvedSafaricomMessages();
    final reconciledTransaction = await _sqliteService.queryCustom(
      'transactions',
      'id = ?',
      [transactionID],
      columns: ['status', 'ussdReply'],
      limit: 1,
    );
    if (reconciledTransaction.isNotEmpty &&
        (reconciledTransaction.first['status'] ==
                TransactionStatuses.successfulPending ||
            isFinalSaleStatus(
                reconciledTransaction.first['status']?.toString()))) {
      requestResponse[1] = reconciledTransaction.first['status'];
      requestResponse[0] = reconciledTransaction.first['ussdReply'] ?? '';
    }
    // A forwarded Second Attempt reported back to the origin phone is
    // alerted by the origin phone (this one's SIM may not send SMS).
    final secondAttemptGoesToOrigin =
        requestResponse[1] == TransactionStatuses.secondAttempt &&
            await _shouldReportForwardedSecondAttempt(
              forwardingJobId: forwardingJobId,
              forwardingSenderDeviceName: forwardingSenderDeviceName,
              amount: amount,
            );
    unawaited(AppAlertService.instance.reportTransactionResult(
      status: requestResponse[1]?.toString(),
      number: number,
      amount: amount,
      offerId: matchedOfferId,
      offerName: matchedOffer?['offerName']?.toString(),
      customerName: name,
      alertAdmin: !secondAttemptGoesToOrigin,
    ));
    debugPrint(
      'FORWARDED SMS STORED: '
      'localTransactionId=$transactionID, '
      'forwardingJobId=${forwardingJobId ?? ''}',
    );
    debugPrint('[ALT FIX] transaction=$transactionID');
    debugPrint(
      '[ALT FIX] status=${requestResponse[1] == "" ? "No reply" : requestResponse[1]}',
    );
    if (firstFailedTimeStamp != null) {
      debugPrint('[ALT FIX] firstFailedTimeStamp=$firstFailedTimeStamp');
    }

    if (autoSaveContacts) {
      await contactService.addNewContact(
        name,
        '0$number',
      );
    }

    // if (TransactionStatuses.secondAttempt == requestResponse[1]) {
    //   // USSDToDial1Sim2CanRetry3DoesExist4IsAdvanced5isActive = await unavailableAmountCanCompound(amount, number);
    //   return;
    // }

    // A forwarded Second Attempt with no alternative code stays here and is
    // reported to the origin device, which replies to the customer and
    // waits for the top-up.
    final reportSecondAttemptToOrigin = secondAttemptGoesToOrigin;

    if ((requestResponse[1] != TransactionStatuses.unavailableOffer ||
            forwardingJobId == null) &&
        !reportSecondAttemptToOrigin) {
      await processReply(
        number,
        requestResponse[1],
        name.split(' ')[0],
        name.trim().split(RegExp(r'\s+')).length > 1
            ? name.trim().split(RegExp(r'\s+'))[1]
            : '',
        amount,
        transactionKey: mpesaCode,
      );
    }

// ONLINE FORWARDING: notify Phone A only after Phone B confirms the transaction.
    if (isFinalSaleStatus(requestResponse[1]?.toString()) &&
        forwardingJobId != null &&
        forwardingJobId.isNotEmpty &&
        forwardingSenderDeviceName != null &&
        forwardingSenderDeviceName.isNotEmpty) {
      await _sendForwardingConfirmation(
        forwardingJobId: forwardingJobId,
        recipientDeviceName: forwardingSenderDeviceName,
        transactionId: mpesaCode,
        resultStatus: requestResponse[1].toString(),
      );
    }

    // Unavailable Offer is terminal for this forwarded attempt too. Report it
    // to the origin device so its job does not remain pending indefinitely.
    if (requestResponse[1] == TransactionStatuses.unavailableOffer &&
        forwardingJobId != null &&
        forwardingJobId.isNotEmpty &&
        forwardingSenderDeviceName != null &&
        forwardingSenderDeviceName.isNotEmpty) {
      await _sendForwardingConfirmation(
        forwardingJobId: forwardingJobId,
        recipientDeviceName: forwardingSenderDeviceName,
        transactionId: mpesaCode,
        resultStatus: TransactionStatuses.unavailableOffer,
      );
    }

    if (reportSecondAttemptToOrigin) {
      await _sendForwardingConfirmation(
        forwardingJobId: forwardingJobId!,
        recipientDeviceName: forwardingSenderDeviceName!,
        transactionId: mpesaCode,
        resultStatus: TransactionStatuses.secondAttempt,
      );
    }

    retryAll(true);
    return transactionID;
  }

  Future<ForwardingAttemptResult> forwardIfNeeded(
    int amount,
    String trimmedBody,
    String smsMessageBody,
    String mpesaCode,
    int number,
    String sourceName,
    bool autoSaveContacts, {
    String? status,
    int? txId,
    String? forwardingRecipientDeviceName,
    int? parentTransactionId,
    bool pairedDeviceOnly = false,
  }) async {
    var pairedConfigurationExists = false;
    // An existing job (a row that already has a recipient) keeps its
    // persisted transport. A job that is not an Online job is sent only over
    // its own transport: never by SMS, never over the Internet, and never
    // reported as "no configuration" (which would allow local USSD).
    Object? existingJobTransport;
    var existingJobHasRoute = false;
    if (txId != null) {
      final rows = await _sqliteService.queryCustom(
        'transactions',
        'id = ?',
        [txId],
        limit: 1,
      );
      if (rows.isNotEmpty) {
        final savedRecipient = forwardingRecipientDeviceName ??
            rows.first['forwardingRecipientDeviceName']?.toString() ??
            '';
        existingJobHasRoute = savedRecipient.isNotEmpty;
        existingJobTransport = rows.first['forwardingTransport'];
      }
    }
    final existingJobIsNotOnline =
        existingJobHasRoute && existingJobTransport != 'online';
    if (existingJobIsNotOnline) pairedConfigurationExists = true;
    List toForward = await _sqliteService.queryCustom(
      "forwarded",
      "(amounts LIKE ? OR amounts LIKE ? OR amounts LIKE ? OR amounts LIKE ?)",
      [
        '[$amount,%',
        '%,$amount,%',
        '%,$amount]',
        '[$amount]',
      ],
    );

    String name = sourceName.isEmpty ? getName(smsMessageBody) : sourceName;

    String message = (smsMessageBody).substring(
      0,
      (smsMessageBody).length > 160 ? 160 : (smsMessageBody).length,
    );

    // An SMS forwarding rule for this amount that is paused: the payment
    // waits as Paused, it is never dialed here instead.
    final offlineRulePaused = !pairedDeviceOnly &&
        !existingJobIsNotOnline &&
        toForward.isNotEmpty &&
        toForward[0]["paused"] == 1;
    if (!pairedDeviceOnly && !existingJobIsNotOnline && toForward.isNotEmpty) {
      if (toForward[0]["paused"] != 1) {
        // debugPrint(
        //     "Forwarding is paused for device ${toForward[0]["numberToReceive"]}. Skipping forwarding.");

        String reply = await sendEvenInBackground(
          '254${toForward[0]["numberToReceive"]}',
          message,
          checkIfSimilar: false,
        );

        final offlineStatus = offlineForwardingStatusForHandoff(reply);
        if (offlineStatus == null) {
          final transactionId = await dontProcess(
            smsMessageBody,
            mpesaCode,
            number,
            '',
            amount,
            -1,
            status: TransactionStatuses.error,
            reply: 'Offline forwarding failed to hand off SMS to '
                '${toForward[0]["numberToReceive"]}: $reply',
            canRetry: true,
            source: name,
            id: txId,
            parentTransactionId: parentTransactionId,
          );
          return ForwardingAttemptResult(
            ForwardingAttemptState.configuredButUnavailable,
            transactionId: transactionId,
          );
        }

        processReply(
          number,
          TransactionStatuses.forwarded,
          name.split(' ')[0],
          name.trim().split(RegExp(r'\s+')).length > 1
              ? name.trim().split(RegExp(r'\s+'))[1]
              : '',
          amount,
          transactionKey: mpesaCode,
        );

        if (autoSaveContacts) {
          ClientService().insertClient(
            Client.fromMpesaMessage(message),
          );
          await ContactsService().addNewContact(
            name,
            '0$number',
          );
        }

        final transactionId = await dontProcess(
          smsMessageBody,
          mpesaCode,
          number,
          '',
          amount,
          -1,
          status: offlineStatus,
          reply: 'Forwarding to ${toForward[0]["numberToReceive"]}: $reply',
          canRetry: false,
          source: name,
          id: txId,
          parentTransactionId: parentTransactionId,
        );
        return ForwardingAttemptResult(
          ForwardingAttemptState.forwardedSuccessfully,
          transactionId: transactionId,
        );
      }
    }
    try {
      if (amount > 0) {
        List<Map<String, dynamic>> forwardingDevices =
            await _sqliteService.queryAll('forwardingDevices');

        if (forwardingDevices.isNotEmpty || existingJobIsNotOnline) {
          final senderDeviceName = await forwardingDeviceName() ??
              "Unknown Device ${DateTime.now().millisecondsSinceEpoch}";
          var stableSenderDeviceName = senderDeviceName;

          // ------------------------------------------------------------
          // STEP 1: Build the list of devices that are allowed to
          // forward this amount AND are currently online.
          // ------------------------------------------------------------
          final List<Map<String, dynamic>> configuredDevices = [];
          final List<Map<String, dynamic>> eligibleDevices = [];
          final routeKindByDeviceName = <String, ForwardingTransportKind>{};

          for (final device in forwardingDevices) {
            final recipientDeviceName = device['device_name']?.toString() ??
                "Unknown Device ${DateTime.now().millisecondsSinceEpoch}";

            String amountsString =
                device['amounts_to_forward']?.toString() ?? "";

            amountsString = amountsString.replaceAll(RegExp(r'[\[\]"]'), '');

            final List<String> amounts = amountsString.isEmpty
                ? []
                : amountsString.split(',').map((e) => e.trim()).toList();

            if (!amounts.contains(amount.toString())) {
              continue;
            }

            configuredDevices.add(device);
            pairedConfigurationExists = true;
            // An existing non-Online job is sent only over its own transport
            // below; new-job eligibility (and its presence checks) is unused.
            if (existingJobIsNotOnline) continue;
            // The destination's preference decides the transport of a new
            // job. An unreadable preference is not eligible; a LAN
            // destination is never sent over the Internet.
            final route = await _forwardingTransportResolver
                .resolve(ForwardingDestination.fromDeviceRow(device));
            final routeKind = route.selected;
            if (routeKind == null) {
              debugPrint(
                'ONLINE FORWARDING ROUTE: amount=$amount '
                'device=$recipientDeviceName transport=${route.label} '
                'not available; device not eligible for new jobs',
              );
              continue;
            }
            final isPaused = (device['paused'] ?? 0) == 1;
            // A LAN destination is eligible only while it answers an
            // authenticated probe; a past pairing alone is not enough.
            final isOnline = routeKind == ForwardingTransportKind.lan
                ? !isPaused &&
                    await _isLanDestinationReachable(recipientDeviceName)
                : await AuthService().pingDevice(recipientDeviceName);
            debugPrint(
              'ONLINE FORWARDING ROUTE: amount=$amount '
              'device=$recipientDeviceName paused=$isPaused online=$isOnline',
            );

            if (isPaused || !isOnline) {
              if (!isPaused) {
                debugPrint(
                  'ONLINE FORWARDING: '
                  '$recipientDeviceName is offline for amount $amount',
                );
              }
              continue;
            }

            routeKindByDeviceName[recipientDeviceName] = routeKind;
            eligibleDevices.add(device);
          }
          debugPrint(
            'ONLINE FORWARDING ROUTES: amount=$amount '
            'configured=${configuredDevices.isNotEmpty} '
            'devices=${configuredDevices.map((device) => device['device_name']).join(',')}',
          );

          // ------------------------------------------------------------
          // STEP 2: Load the existing transaction, if this is a retry.
          // ------------------------------------------------------------
          Map<String, dynamic>? existingTransaction;

          if (txId != null) {
            final existingRows = await _sqliteService.queryCustom(
              'transactions',
              'id = ?',
              [txId],
            );

            if (existingRows.isNotEmpty) {
              existingTransaction = existingRows.first;
            }
          }

          final savedRecipientDeviceName = forwardingRecipientDeviceName ??
              existingTransaction?['forwardingRecipientDeviceName']?.toString();

          final savedForwardingJobId =
              existingTransaction?['forwardingJobId']?.toString();

          // ------------------------------------------------------------
          // STEP 3: Select the recipient.
          //
          // RETRY:
          //   Always reuse the saved recipient.
          //
          // NEW TRANSACTION:
          //   Use round-robin for this specific amount.
          // ------------------------------------------------------------
          Map<String, dynamic>? selectedDevice;
          String? recipientDeviceName;
          int? selectedIndex;
          bool isRetryWithSavedRecipient = savedRecipientDeviceName != null &&
              savedRecipientDeviceName.isNotEmpty;

          if (isRetryWithSavedRecipient) {
            // ----------------------------------------------------------
            // RETRY PATH
            //
            // Do NOT rotate. Do NOT choose another phone.
            // ----------------------------------------------------------
            recipientDeviceName = savedRecipientDeviceName;

            for (final device in forwardingDevices) {
              final deviceName = device['device_name']?.toString();

              if (deviceName == recipientDeviceName) {
                selectedDevice = device;
                break;
              }
            }

            debugPrint(
              'ONLINE FORWARDING RETRY: '
              'Reusing recipient=$recipientDeviceName '
              'for transactionId=$txId',
            );

            if ((selectedDevice?['paused'] ?? 0) == 1) {
              debugPrint(
                'ONLINE FORWARDING FINAL: amount=$amount '
                'state=configuredButPaused',
              );
              return const ForwardingAttemptResult(
                ForwardingAttemptState.configuredButPaused,
              );
            }

            // Important:
            // If the original recipient is currently offline, do not
            // silently redirect this transaction to another phone.
            // A LAN job is not checked over the Internet: its own LAN
            // submission below reports whether the destination answered.
            final recipientOnline = existingJobTransport == 'lan' ||
                (existingJobTransport == 'online' &&
                    await AuthService().pingDevice(recipientDeviceName));

            if (!recipientOnline) {
              debugPrint(
                'ONLINE FORWARDING RETRY: '
                'Original recipient $recipientDeviceName is offline. '
                'Will NOT rotate to another device.',
              );

              if (txId != null) {
                await _sqliteService.updateStuff(
                  {
                    'status': TransactionStatuses.error,
                    'ussdReply': existingJobTransport == 'online'
                        ? 'Forwarding failed: original forwarding device '
                            '$recipientDeviceName is offline. Will retry later.'
                        : 'Forwarding not sent: this job has no usable '
                            'forwarding transport.',
                  },
                  'id = ?',
                  [txId],
                  'transactions',
                );
              }

              debugPrint(
                'ONLINE FORWARDING FINAL: amount=$amount '
                'state=configuredButUnavailable',
              );
              return const ForwardingAttemptResult(
                ForwardingAttemptState.configuredButUnavailable,
              );
            }
          } else {
            // ----------------------------------------------------------
            // NEW TRANSACTION PATH
            //
            // Round-robin index is stored separately for each amount.
            // ----------------------------------------------------------
            if (eligibleDevices.isEmpty || existingJobIsNotOnline) {
              debugPrint(
                'ONLINE FORWARDING: '
                'No online forwarding device available for amount $amount',
              );
              final allConfiguredDevicesPaused = configuredDevices.isNotEmpty &&
                  configuredDevices
                      .every((device) => (device['paused'] ?? 0) == 1);
              final state = configuredDevices.isEmpty && !existingJobIsNotOnline
                  ? (offlineRulePaused
                      ? ForwardingAttemptState.configuredButPaused
                      : ForwardingAttemptState.noConfiguration)
                  : allConfiguredDevicesPaused
                      ? ForwardingAttemptState.configuredButPaused
                      : ForwardingAttemptState.configuredButUnavailable;
              debugPrint(
                'ONLINE FORWARDING FINAL: amount=$amount state=$state',
              );
              return ForwardingAttemptResult(state);
            }

            final storedIndex = await SharedPreferencesService()
                    .getOnlineForwardingIndex(amount) ??
                0;

            selectedIndex = storedIndex % eligibleDevices.length;

            selectedDevice = eligibleDevices[selectedIndex];

            recipientDeviceName = selectedDevice['device_name']?.toString() ??
                "Unknown Device ${DateTime.now().millisecondsSinceEpoch}";

            debugPrint(
              'ONLINE FORWARDING ROUND-ROBIN: '
              'amount=$amount '
              'eligible=${eligibleDevices.length} '
              'storedIndex=$storedIndex '
              'selectedIndex=$selectedIndex '
              'recipient=$recipientDeviceName',
            );
          }

          // ------------------------------------------------------------
          // STEP 4: Reuse or create the forwarding job ID.
          // ------------------------------------------------------------
          String? forwardingJobId = savedForwardingJobId;

          if (forwardingJobId != null && forwardingJobId.isNotEmpty) {
            debugPrint(
              'ONLINE FORWARDING RETRY: '
              'Reusing existing forwardingJobId=$forwardingJobId '
              'for transactionId=$txId',
            );
          }

          if (forwardingJobId == null || forwardingJobId.isEmpty) {
            forwardingJobId = ForwardingJobId.generate(mpesaCode: mpesaCode);
          }
          debugPrint(
            'FORWARDED SMS JOB CREATED: '
            'transactionId=$mpesaCode, forwardingJobId=$forwardingJobId',
          );

          // ------------------------------------------------------------
          // STEP 5: Create/update the local transaction.
          // Save the selected recipient permanently so retries know
          // exactly which phone originally received the transaction.
          // ------------------------------------------------------------
          int? transactionId = txId;
          // The transport of this job: chosen now for a new route, otherwise
          // the persisted one (read back from the row below).
          Object? jobTransport = isRetryWithSavedRecipient
              ? existingJobTransport
              : routeKindByDeviceName[recipientDeviceName]?.name;

          if (transactionId == null) {
            final unavailableTarget =
                await findConfiguredUnavailableTarget(amount);
            transactionId = await dontProcess(
              smsMessageBody,
              mpesaCode,
              number,
              '',
              amount,
              -1,
              status: TransactionStatuses.forwardedPending,
              reply: 'Forwarding to device',
              canRetry: true,
              source: name,
              forwardingJobId: forwardingJobId,
              forwardingSenderDeviceName: senderDeviceName,
              forwardingRecipientDeviceName: recipientDeviceName,
              forwardingTransport: jobTransport?.toString(),
              parentTransactionId: parentTransactionId,
              targetOfferId: unavailableTarget?.id,
            );
          } else {
            final candidateRecipient = recipientDeviceName;
            final candidateJobId = forwardingJobId;
            if (candidateRecipient.isEmpty || candidateJobId.isEmpty) {
              throw StateError(
                'Forwarding recipient and job ID are required for retry',
              );
            }
            final forwardingIdentity =
                await _sqliteService.ensureForwardingIdentity(
              transactionId: transactionId,
              candidateForwardingJobId: candidateJobId,
              candidateRecipientDeviceName: candidateRecipient,
              candidateSenderDeviceName: senderDeviceName,
              candidateForwardingTransport:
                  isRetryWithSavedRecipient ? null : jobTransport?.toString(),
            );
            // The persisted transport is authoritative for this job.
            jobTransport = forwardingIdentity['forwardingTransport'];
            if (_transportForJob(jobTransport) == null) {
              debugPrint(
                'ONLINE FORWARDING: transactionId=$transactionId has no usable '
                'forwarding transport (${jobTransport ?? 'none'}); not sent',
              );
              await _sqliteService.updateTransactionUnlessSafaricomSuccess(
                transactionId,
                {
                  'status': TransactionStatuses.error,
                  'canRetry': 1,
                  'ussdReply': 'Forwarding not sent: this job has no usable '
                      'forwarding transport.',
                },
              );
              return ForwardingAttemptResult(
                ForwardingAttemptState.configuredButUnavailable,
                transactionId: transactionId,
              );
            }
            stableSenderDeviceName =
                forwardingIdentity['forwardingSenderDeviceName']?.toString() ??
                    '';
            if (stableSenderDeviceName.isEmpty) {
              throw StateError(
                'Persisted forwarding sender identity is incomplete',
              );
            }
            forwardingJobId = forwardingIdentity['forwardingJobId']?.toString();
            recipientDeviceName =
                forwardingIdentity['forwardingRecipientDeviceName']?.toString();
            for (final device in forwardingDevices) {
              if (device['device_name']?.toString() == recipientDeviceName) {
                selectedDevice = device;
                break;
              }
            }
            final stableJobId = forwardingJobId;
            final stableRecipient = recipientDeviceName;
            if (stableJobId == null ||
                stableJobId.isEmpty ||
                stableRecipient == null ||
                stableRecipient.isEmpty) {
              throw StateError(
                'Persisted forwarding identity is incomplete',
              );
            }
            final Map<String, dynamic> updateData = {
              'forwardingJobId': stableJobId,
              'status': TransactionStatuses.forwardedPending,
              'canRetry': 1,
              'ussdReply': 'Forwarding to device',
              'forwardingRecipientDeviceName': stableRecipient,
              'forwardingSenderDeviceName':
                  forwardingIdentity['forwardingSenderDeviceName'],
            };

            await _sqliteService.updateTransactionUnlessSafaricomSuccess(
              transactionId,
              updateData,
            );

            debugPrint(
              'ONLINE FORWARDING RETRY: '
              'transactionId=$transactionId, '
              'forwardingJobId=$forwardingJobId, '
              'recipient=$recipientDeviceName',
            );
          }

          debugPrint(
            'FORWARDING DEBUG AFTER CREATE: '
            'transactionId=$transactionId, '
            'forwardingJobId=$forwardingJobId, '
            'recipient=$recipientDeviceName',
          );

          if (transactionId != null) {
            final debugRows = await _sqliteService.queryCustom(
              'transactions',
              'id = ?',
              [transactionId],
              columns: ['id', 'forwardingJobId'],
            );

            debugPrint(
              'FORWARDED SMS STORED: '
              'localTransactionId=$transactionId, row=$debugRows',
            );
          }

          // ------------------------------------------------------------
          // STEP 6: Send the forwarding message.
          // ------------------------------------------------------------
          debugPrint(
            'FORWARDED SMS SEND: '
            'transactionId=$transactionId, '
            'forwardingJobId=$forwardingJobId, '
            'sender=$senderDeviceName, '
            'recipient=$recipientDeviceName',
          );
          final stableForwardingJobId = forwardingJobId;
          if (stableForwardingJobId == null || stableForwardingJobId.isEmpty) {
            throw StateError(
              'Forwarding job ID must be persisted before submission',
            );
          }
          if (transactionId == null) {
            throw StateError(
              'Forwarding transaction row must be persisted before submission',
            );
          }
          final stableRecipientDeviceName = recipientDeviceName;
          if (stableRecipientDeviceName == null ||
              stableRecipientDeviceName.isEmpty) {
            throw StateError(
              'Forwarding recipient must be persisted before submission',
            );
          }
          final submissionNow = DateTime.now().millisecondsSinceEpoch;
          final submissionClaimToken =
              _newForwardingSubmissionClaimToken(stableForwardingJobId);
          final submissionClaimed =
              await _sqliteService.claimForwardingSubmission(
            stableForwardingJobId,
            now: submissionNow,
            leaseExpiresAt:
                submissionNow + _forwardingSubmissionClaimLease.inMilliseconds,
            claimToken: submissionClaimToken,
          );
          if (!submissionClaimed) {
            return ForwardingAttemptResult(
              ForwardingAttemptState.configuredButUnavailable,
              transactionId: transactionId,
            );
          }

          final jobSubmissionTransport = _transportForJob(jobTransport);
          if (jobSubmissionTransport == null) {
            await _sqliteService.releaseForwardingSubmission(
              stableForwardingJobId,
              claimToken: submissionClaimToken,
            );
            await _sqliteService.markForwardingSubmissionFailedIfUnacknowledged(
              transactionId: transactionId,
              forwardingJobId: stableForwardingJobId,
              reply: 'Forwarding not sent: this job has no usable '
                  'forwarding transport.',
            );
            return ForwardingAttemptResult(
              ForwardingAttemptState.configuredButUnavailable,
              transactionId: transactionId,
            );
          }
          final isLanJob = jobTransport == 'lan';

          try {
            final result = await jobSubmissionTransport.submit(
              ForwardingSubmission(buildForwardedSmsRequestPayload(
                message: smsMessageBody,
                messageId: mpesaCode,
                transactionRowId: transactionId,
                forwardingJobId: stableForwardingJobId,
                senderDeviceName: stableSenderDeviceName,
                recipientDeviceName: stableRecipientDeviceName,
              )),
            );

            final String messageId = result.details['messageId'] ?? "";

            debugPrint("MessageID: $messageId");

            // ------------------------------------------------------------
            // STEP 7: Backend send failed.
            //
            // Do NOT advance the round-robin index.
            // ------------------------------------------------------------
            if (!result.accepted) {
              final failedUpdate = await _sqliteService
                  .markForwardingSubmissionFailedIfUnacknowledged(
                transactionId: transactionId,
                forwardingJobId: stableForwardingJobId,
                reply: isLanJob
                    ? 'LAN forwarding failed: $stableRecipientDeviceName did '
                        'not confirm receipt over the local network. '
                        'Will retry later.'
                    : 'Forwarding failed: Phone offline or server not reachable. Will retry later.',
              );
              if (failedUpdate == 0) {
                debugPrint(
                  'FORWARDED SMS POST failed after receipt acknowledgement '
                  'or a later state transition; preserving transaction state. '
                  'job=$stableForwardingJobId',
                );
              }

              return ForwardingAttemptResult(
                ForwardingAttemptState.configuredButUnavailable,
                transactionId: transactionId,
              );
            }

            // ------------------------------------------------------------
            // STEP 8: Backend send succeeded.
            //
            // Only NEW transactions advance the per-amount index.
            // Retries NEVER rotate.
            // ------------------------------------------------------------
            if (!isRetryWithSavedRecipient &&
                selectedIndex != null &&
                eligibleDevices.isNotEmpty) {
              final nextIndex = (selectedIndex + 1) % eligibleDevices.length;

              await SharedPreferencesService()
                  .setOnlineForwardingIndex(amount, nextIndex);

              debugPrint(
                'ONLINE FORWARDING ROUND-ROBIN: '
                'amount=$amount '
                'selected=$recipientDeviceName '
                'nextIndex=$nextIndex',
              );
            }

            // Phone B may already have answered (a repeat purchase held for
            // its fee comes back within a second): keep that answer.
            await _sqliteService.markForwardingSubmittedUnlessAnswered(
              transactionId,
              stableForwardingJobId,
              {
                'status': TransactionStatuses.forwardedPending,
                'forwardingRecipientDeviceName': stableRecipientDeviceName,
                'ussdReply': isLanJob
                    ? 'Forwarded to $stableRecipientDeviceName over LAN'
                        '${selectedDevice != null && selectedDevice['device_id'] != null ? ' (ID: ${selectedDevice['device_id']})' : ''}'
                        '. Receipt acknowledged; waiting for confirmation.'
                    : 'Forwarded to $stableRecipientDeviceName'
                        '${selectedDevice != null && selectedDevice['device_id'] != null ? ' (ID: ${selectedDevice['device_id']})' : ''}',
              },
            );
            await _sqliteService.scheduleForwardingDeliveryRetry(
              stableForwardingJobId,
              attempt: 0,
              nextAttemptAt: DateTime.now()
                  .add(Duration(
                    seconds: initialForwardingDeliveryRetryDelaySeconds,
                  ))
                  .millisecondsSinceEpoch,
            );

            // Preserve the existing online-forwarding flow.
            await processReply(
              number,
              TransactionStatuses.forwardedOnline,
              name.split(' ')[0],
              name.trim().split(RegExp(r'\s+')).length > 1
                  ? name.trim().split(RegExp(r'\s+'))[1]
                  : '',
              amount,
              transactionKey: mpesaCode,
            );

            debugPrint(
              'ONLINE FORWARDING FINAL: amount=$amount '
              'state=forwardedSuccessfully',
            );
            return ForwardingAttemptResult(
              ForwardingAttemptState.forwardedSuccessfully,
              transactionId: transactionId,
            );
          } finally {
            await _sqliteService.releaseForwardingSubmission(
              stableForwardingJobId,
              claimToken: submissionClaimToken,
            );
          }
        }
      }
    } catch (e) {
      debugPrint("Error checking forwarding devices: $e");
      // The check failed part way: an amount with a forwarding rule must
      // still never be dialed here.
      if (!pairedConfigurationExists) {
        try {
          pairedConfigurationExists =
              await _hasPairedDeviceRouteForAmount(amount);
        } catch (_) {
          // Not even the rules can be read: not dialed here either.
          pairedConfigurationExists = true;
        }
      }
    }

    final state = pairedConfigurationExists
        ? ForwardingAttemptState.configuredButUnavailable
        : offlineRulePaused
            ? ForwardingAttemptState.configuredButPaused
            : ForwardingAttemptState.noConfiguration;
    debugPrint(
      'ONLINE FORWARDING FINAL: amount=$amount '
      'configured=$pairedConfigurationExists state=$state',
    );
    return ForwardingAttemptResult(state);
  }

  Future<int?> _persistUnavailableForwardingTransaction({
    int? transactionId,
    required String initialMessage,
    required String transactionCode,
    required int number,
    required int amount,
    required String source,
    int? parentTransactionId,
    bool destinationPaused = false,
  }) async {
    final status = destinationPaused
        ? TransactionStatuses.paused
        : TransactionStatuses.error;
    if (destinationPaused) {
      // Forwarding to the paired phone (LAN or Online) is paused: the
      // customer gets the Paused reply, like any other paused transaction.
      // processReply sends it once per transaction code.
      await _sendPausedReply(number, source, amount, transactionCode);
    }
    final reply = destinationPaused
        ? _pausedForwardingReply
        : 'Paired-device forwarding is configured but currently unavailable. '
            'Will retry forwarding later.';
    if (transactionId != null) {
      await _sqliteService.updateTransactionUnlessSafaricomSuccess(
        transactionId,
        {
          'status': status,
          'canRetry': destinationPaused ? 0 : 1,
          'ussdReply': reply,
        },
      );
      return transactionId;
    }
    return dontProcess(
      initialMessage,
      transactionCode,
      number,
      '',
      amount,
      -1,
      status: status,
      reply: reply,
      canRetry: !destinationPaused,
      source: source,
      parentTransactionId: parentTransactionId,
    );
  }

  Future<void> _sendPausedReply(
    int number,
    String name,
    int amount,
    String transactionCode,
  ) async {
    final parts = name.trim().split(RegExp(r'\s+'));
    try {
      await processReply(
        number,
        TransactionStatuses.paused,
        parts.isNotEmpty ? parts[0] : '',
        parts.length > 1 ? parts[1] : '',
        amount,
        transactionKey: transactionCode,
      );
    } catch (e) {
      debugPrint('Paused reply failed for $transactionCode: $e');
    }
  }

  Future<void> resumePausedForwardingTransactions(String deviceName) async {
    final devices = await _sqliteService.queryCustom(
      'forwardingDevices',
      'device_name = ? AND paused = 0',
      [deviceName],
      limit: 1,
    );
    if (devices.isEmpty) return;

    final amountList = (devices.first['amounts_to_forward']?.toString() ?? '')
        .replaceAll(RegExp(r'[\[\]"]'), '')
        .split(',')
        .map((value) => int.tryParse(value.trim()))
        .whereType<int>()
        .toSet();
    if (amountList.isEmpty) return;

    final transactions = await _sqliteService.queryCustom(
      'transactions',
      'status = ? AND (ussdReply = ? OR ussdReply LIKE ?)',
      [
        TransactionStatuses.paused,
        _pausedForwardingReply,
        '$_pausedOfferResumeClaimPrefix%',
      ],
      orderBy: 'timeStamp ASC',
    );

    for (final transaction in transactions) {
      final amount = int.tryParse(transaction['amount']?.toString() ?? '');
      final transactionId = int.tryParse(transaction['id']?.toString() ?? '');
      if (amount == null ||
          transactionId == null ||
          !amountList.contains(amount)) {
        continue;
      }
      await _resumePausedForwardingTransaction(transactionId);
    }
  }

  Future<void> _resumePausedForwardingTransaction(int transactionId) async {
    if (!_activePausedForwardingResumes.add(transactionId)) return;
    try {
      await _resumeClaimedPausedForwardingTransaction(transactionId);
    } finally {
      _activePausedForwardingResumes.remove(transactionId);
    }
  }

  Future<void> _resumeClaimedPausedForwardingTransaction(
    int transactionId,
  ) async {
    final rows = await _sqliteService.queryCustom(
      'transactions',
      'id = ? AND status = ?',
      [transactionId, TransactionStatuses.paused],
      limit: 1,
    );
    if (rows.isEmpty) return;

    final transaction = rows.first;
    final currentReply = transaction['ussdReply']?.toString() ?? '';
    if (currentReply != _pausedForwardingReply) {
      if (!currentReply.startsWith(_pausedOfferResumeClaimPrefix)) return;
      final claimedAt = int.tryParse(
        currentReply.substring(_pausedOfferResumeClaimPrefix.length),
      );
      final claimAge = DateTime.now().millisecondsSinceEpoch - (claimedAt ?? 0);
      if (claimAge < _pausedOfferResumeClaimLease.inMilliseconds) return;
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    final claimReply = '$_pausedOfferResumeClaimPrefix$now';
    final claimed = await _sqliteService.updateStuff(
      {'ussdReply': claimReply},
      'id = ? AND status = ? AND ussdReply = ?',
      [transactionId, TransactionStatuses.paused, currentReply],
      'transactions',
    );
    if (claimed != 1) return;

    final initialMessage = transaction['initialMessage']?.toString() ?? '';
    final amount = int.tryParse(transaction['amount']?.toString() ?? '') ?? 0;
    final result = await forwardIfNeeded(
      amount,
      initialMessage.length > 160
          ? initialMessage.substring(0, 160)
          : initialMessage,
      initialMessage,
      transaction['transactionId']?.toString() ?? '',
      int.tryParse(transaction['number']?.toString() ?? '') ?? 0,
      transaction['source']?.toString() ?? '',
      true,
      txId: transactionId,
      parentTransactionId:
          int.tryParse(transaction['parentTransactionId']?.toString() ?? ''),
      pairedDeviceOnly: true,
    );

    if (result.state == ForwardingAttemptState.forwardedSuccessfully) return;

    await _persistUnavailableForwardingTransaction(
      transactionId: transactionId,
      initialMessage: initialMessage,
      transactionCode: transaction['transactionId']?.toString() ?? '',
      number: int.tryParse(transaction['number']?.toString() ?? '') ?? 0,
      amount: amount,
      source: transaction['source']?.toString() ?? '',
      parentTransactionId:
          int.tryParse(transaction['parentTransactionId']?.toString() ?? ''),
      destinationPaused:
          result.state == ForwardingAttemptState.configuredButPaused,
    );
  }

  Future<bool> forwardToAllAvenues(
    String message, {
    int? parentTransactionId,
  }) async {
    Map<String, dynamic> similarTransaction = await _sqliteService.queryCustom(
      'transactions',
      'initialMessage = ? AND status = ?',
      [message, TransactionStatuses.forwarded],
    ).then((value) => value.isNotEmpty ? value.first : {});

    if (similarTransaction.isNotEmpty) {
      debugPrint(
          "Message has already been forwarded before. Skipping forwarding to all avenues to avoid duplicates.");
      return false;
    }
    List<Map<String, dynamic>> devices =
        await _sqliteService.queryAll('forwardingDevices');

    String name = getName(message);
    int amount = getAmount(message);
    int number = extract9DigitNumber(message);

    for (var device in devices) {
      if ((device['paused'] ?? 0) != 1) {
        final route = await _forwardingTransportResolver
            .resolve(ForwardingDestination.fromDeviceRow(device));
        if (route.selected == ForwardingTransportKind.lan) {
          await _forwardToLanAvenue(
            device,
            message,
            name: name,
            amount: amount,
            number: number,
            parentTransactionId: parentTransactionId,
          );
          continue;
        }
        if (!route.deliverable) {
          debugPrint(
            'FORWARD TO ALL: device=${device['device_name']} '
            'transport=${route.label} not available; skipped',
          );
          continue;
        }
        String recipientDeviceName = device['device_name'] ?? "Unknown Device";
        String senderDeviceName =
            await SharedPreferencesService().getDeviceName() ??
                "Unknown Device ${DateTime.now().millisecondsSinceEpoch}";

        if (await AuthService().pingDevice(recipientDeviceName)) {
        } else {
          continue;
        }

        final forwardingJobId =
            ForwardingJobId.generate(mpesaCode: getMpesaCode(message));
        debugPrint(
          'FORWARDED SMS JOB CREATED: '
          'transactionId=${getMpesaCode(message)}, '
          'forwardingJobId=$forwardingJobId',
        );
        final transactionId = await dontProcess(
          message,
          getMpesaCode(message),
          number,
          '',
          amount,
          -1,
          status: TransactionStatuses.forwardedPending,
          reply:
              'Forwarded unavailable amount(Ksh $amount) to all paired devices',
          canRetry: false,
          source: name,
          forwardingJobId: forwardingJobId,
          forwardingSenderDeviceName: senderDeviceName,
          forwardingRecipientDeviceName: recipientDeviceName,
          forwardingTransport: ForwardingTransportKind.online.name,
          parentTransactionId: parentTransactionId,
        );
        final storedRows = transactionId == null
            ? <Map<String, dynamic>>[]
            : await _sqliteService.queryCustom(
                'transactions',
                'id = ?',
                [transactionId],
                columns: ['id', 'forwardingJobId'],
              );

        debugPrint(
          'FORWARDED SMS STORED: '
          'localTransactionId=$transactionId, '
          'forwardingJobId=$forwardingJobId, row=$storedRows',
        );
        debugPrint(
          'FORWARDED SMS SEND: '
          'transactionId=$transactionId, '
          'forwardingJobId=$forwardingJobId, '
          'sender=$senderDeviceName, '
          'recipient=$recipientDeviceName',
        );

        final result = await BackendService().post(
          '/api/fcm/send-secure',
          body: {
            'title': "BSAT Online Forwarding",
            'body': message,
            'senderDeviceName': senderDeviceName,
            'recipientDeviceName': recipientDeviceName,
            'data': {
              'type': 'forwarded_sms',
              'body': message,
              'title': "Forwarded Message",
              'messageId': getMpesaCode(message),
              'transactionId': transactionId,
              'forwardingJobId': forwardingJobId,
              'forwardingStatus': ForwardingJobStatuses.pending,
              'senderDeviceName': senderDeviceName,
              'recipientDeviceName': recipientDeviceName,
            }
          },
        );
        debugPrint(
          'FORWARDED SMS SEND RESULT: '
          'transactionId=$transactionId, '
          'forwardingJobId=$forwardingJobId, '
          'success=${result['success']}',
        );
        if (result['success'] != true && transactionId != null) {
          await _sqliteService.updateStuff(
            {
              'status': TransactionStatuses.error,
              'canRetry': 1,
              'ussdReply':
                  'Online forwarding request failed. Will retry later.',
            },
            'id = ?',
            [transactionId],
            'transactions',
          );
        }
      }
    }

    if (devices.isNotEmpty) {
      return true;
    }

    // debugPrint("No forwarding devices found to forward the message.");
    return false;
  }

  /// Why a manual forward must not create a new forwarding job for
  /// transaction [transactionId], or null when it may.
  ///
  /// Refused only when the transaction already has a job that its
  /// destination durably received (receipt acknowledged) or confirmed. The
  /// destination deduplicates by job ID, so a new job ID for the same M-PESA
  /// payment would be processed as a second, independent purchase request,
  /// over the Internet and over LAN alike. Existing jobs keep their own
  /// retries. Jobs without such evidence are not refused here: whether a
  /// user may redirect them is a product decision (MANUAL_REFORWARD_SAFETY.md).
  Future<String?> manualReforwardRefusal(int transactionId) async {
    final rows = await _sqliteService.queryCustom(
      'transactions',
      'id = ?',
      [transactionId],
      columns: [
        'status',
        'forwardingJobId',
        'forwardingRecipientDeviceName',
        'ussdReply',
      ],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    final jobId = row['forwardingJobId']?.toString().trim() ?? '';
    if (jobId.isEmpty) return null;
    final received = row['status'] == TransactionStatuses.forwardedConfirmed ||
        (row['ussdReply']?.toString() ?? '')
            .contains('Receipt acknowledged by destination device') ||
        await _sqliteService.isForwardingDeliveryAcknowledged(jobId);
    if (!received) return null;
    final recipient = row['forwardingRecipientDeviceName']?.toString().trim();
    return '${recipient == null || recipient.isEmpty ? 'The destination' : recipient} '
        'already received this transaction. Forwarding it again would send a '
        'second purchase request for the same payment, so nothing was sent.';
  }

  /// Submits a forwarding job a screen created manually for a LAN
  /// destination (row already persisted with transport `lan`). Uses the same
  /// submission claim and payload as automatic forwarding. Returns true only
  /// when the destination durably acknowledged receipt; otherwise the row is
  /// left in error for retry. It is never sent over the Internet.
  Future<bool> submitManualLanForwardingJob({
    required int transactionId,
    required String forwardingJobId,
    required String message,
    required String messageId,
    required String senderDeviceName,
    required String recipientDeviceName,
  }) async {
    final rows = await _sqliteService.queryCustom(
      'transactions',
      'id = ? AND forwardingJobId = ?',
      [transactionId, forwardingJobId],
      columns: ['forwardingTransport'],
      limit: 1,
    );
    if (rows.isEmpty || rows.single['forwardingTransport'] != 'lan') {
      return false;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final claimToken = _newForwardingSubmissionClaimToken(forwardingJobId);
    if (!await _sqliteService.claimForwardingSubmission(
      forwardingJobId,
      now: now,
      leaseExpiresAt: now + _forwardingSubmissionClaimLease.inMilliseconds,
      claimToken: claimToken,
    )) {
      return false;
    }
    try {
      final result = await _lanForwardingTransport.submit(
        ForwardingSubmission(buildForwardedSmsRequestPayload(
          message: message,
          messageId: messageId,
          transactionRowId: transactionId,
          forwardingJobId: forwardingJobId,
          senderDeviceName: senderDeviceName,
          recipientDeviceName: recipientDeviceName,
        )),
      );
      if (!result.accepted) {
        await _sqliteService.markForwardingSubmissionFailedIfUnacknowledged(
          transactionId: transactionId,
          forwardingJobId: forwardingJobId,
          reply: 'LAN forwarding failed: $recipientDeviceName did not confirm '
              'receipt over the local network. Will retry later.',
        );
      }
      return result.accepted;
    } finally {
      await _sqliteService.releaseForwardingSubmission(
        forwardingJobId,
        claimToken: claimToken,
      );
    }
  }

  /// [forwardToAllAvenues] for a destination with a LAN preference: the same
  /// job and payload, sent only over LAN. An unreachable or unconfirmed LAN
  /// destination is left for retry; it is never sent over the Internet.
  Future<void> _forwardToLanAvenue(
    Map<String, dynamic> device,
    String message, {
    required String name,
    required int amount,
    required int number,
    int? parentTransactionId,
  }) async {
    final recipientDeviceName = device['device_name']?.toString() ?? '';
    if (recipientDeviceName.isEmpty ||
        !await _isLanDestinationReachable(recipientDeviceName)) {
      debugPrint(
        'FORWARD TO ALL: device=$recipientDeviceName transport=lan '
        'not reachable; skipped',
      );
      return;
    }
    final senderDeviceName = await forwardingDeviceName() ??
        "Unknown Device ${DateTime.now().millisecondsSinceEpoch}";
    final forwardingJobId =
        ForwardingJobId.generate(mpesaCode: getMpesaCode(message));
    final transactionId = await dontProcess(
      message,
      getMpesaCode(message),
      number,
      '',
      amount,
      -1,
      status: TransactionStatuses.forwardedPending,
      reply: 'Forwarded unavailable amount(Ksh $amount) to all paired devices',
      canRetry: false,
      source: name,
      forwardingJobId: forwardingJobId,
      forwardingSenderDeviceName: senderDeviceName,
      forwardingRecipientDeviceName: recipientDeviceName,
      forwardingTransport: ForwardingTransportKind.lan.name,
      parentTransactionId: parentTransactionId,
    );
    if (transactionId == null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final claimToken = _newForwardingSubmissionClaimToken(forwardingJobId);
    if (!await _sqliteService.claimForwardingSubmission(
      forwardingJobId,
      now: now,
      leaseExpiresAt: now + _forwardingSubmissionClaimLease.inMilliseconds,
      claimToken: claimToken,
    )) {
      return;
    }
    try {
      final result = await _lanForwardingTransport.submit(
        ForwardingSubmission(buildForwardedSmsRequestPayload(
          message: message,
          messageId: getMpesaCode(message),
          transactionRowId: transactionId,
          forwardingJobId: forwardingJobId,
          senderDeviceName: senderDeviceName,
          recipientDeviceName: recipientDeviceName,
        )),
      );
      debugPrint(
        'FORWARDED SMS SEND RESULT: transactionId=$transactionId, '
        'forwardingJobId=$forwardingJobId, transport=lan, '
        'accepted=${result.accepted}',
      );
      if (!result.accepted) {
        await _sqliteService.updateStuff(
          {
            'status': TransactionStatuses.error,
            'canRetry': 1,
            'ussdReply':
                'LAN forwarding request was not confirmed. Will retry later.',
          },
          'id = ? AND status = ? AND NOT EXISTS ('
              'SELECT 1 FROM forwardingDeliveryRetries '
              'WHERE forwardingJobId = ? AND acknowledged = 1)',
          [
            transactionId,
            TransactionStatuses.forwardedPending,
            forwardingJobId
          ],
          'transactions',
        );
      }
    } finally {
      await _sqliteService.releaseForwardingSubmission(
        forwardingJobId,
        claimToken: claimToken,
      );
    }
  }

  /// Whether a forwarding rule (SMS or paired device) takes [amount].
  Future<bool> _amountHasForwardingRule(int amount) async {
    final args = ['[$amount,%', '%,$amount,%', '%,$amount]', '[$amount]'];
    final bySms = await _sqliteService.getCount(
      'forwarded',
      args: args,
      appendQuery:
          'WHERE (amounts LIKE ? OR amounts LIKE ? OR amounts LIKE ? OR amounts LIKE ?)',
    );
    if (bySms > 0) return true;
    final byDevice = await _sqliteService.getCount(
      'forwardingDevices',
      args: args,
      appendQuery:
          'WHERE (amounts_to_forward LIKE ? OR amounts_to_forward LIKE ? OR amounts_to_forward LIKE ? OR amounts_to_forward LIKE ?)',
    );
    return byDevice > 0;
  }

  /// A payment of [amount] from [number] adds to that customer's open
  /// Second Attempt / Unavailable Offer rows of today and yesterday (the
  /// customer was asked to add a little: 20, then 1, is treated as 21).
  ///
  /// Tried in order, the first that has an offer or a forwarding rule wins:
  /// every open row plus this payment (several small payments), then each
  /// open row on its own plus this payment, newest first (the reply asked
  /// to top up one transaction). The rows used are removed; the payment
  /// then continues as the sum, locally or wherever forwarding sends it.
  ///
  /// Returns the offer lookup for the amount used, then that amount (index
  /// 6) and whether open rows were combined (index 7). Index 3 is true when
  /// the amount can be served.
  Future<List<dynamic>> unavailableAmountCanCompound(
    int amount,
    int number,
  ) async {
    final paid = amount;
    final yesterdayMidnight = getTodayMidnightMillis() - 86400000;
    final rawStuff = await _sqliteService.queryCustom(
      'transactions',
      'status IN (?, ?) AND number = ? AND timeStamp >= ? AND '
          'COALESCE(awaitingTopUp, 0) != 1 AND '
          "COALESCE(pataMoreJobId, '') = '' AND "
          // Not while it is being redone (midnight retry), and not a job
          // another phone forwarded here: its customer pays that phone.
          "COALESCE(retryState, 'ready') NOT IN ('claimed', 'dispatching') AND "
          "COALESCE(forwardingSenderDeviceName, '') = ''",
      [
        TransactionStatuses.secondAttempt,
        TransactionStatuses.unavailableOffer,
        number,
        yesterdayMidnight
      ],
      columns: ['id', 'amount', 'simSubId', 'canRetry', 'status'],
      orderBy: 'timeStamp DESC, id DESC',
    );

    int amountOf(Map<String, dynamic> row) =>
        int.tryParse(row['amount']?.toString() ?? '') ?? 0;

    if (rawStuff.isEmpty) {
      final reply =
          await get0USSDToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive(
        paid,
        number,
        0,
      );
      return [...reply, paid, false];
    }

    final options = <List<Map<String, dynamic>>>[
      rawStuff,
      if (rawStuff.length > 1)
        for (final row in rawStuff) [row],
    ];
    List<dynamic>? firstAttempt;
    for (final rows in options) {
      final total = rows.fold<int>(paid, (sum, row) => sum + amountOf(row));
      final fromSim =
          int.tryParse(rows.first['simSubId']?.toString() ?? '') ?? 0;
      final reply =
          await get0USSDToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive(
        total,
        number,
        fromSim,
      );
      firstAttempt ??= [...reply, total, true];
      if (reply[3] || await _amountHasForwardingRule(total)) {
        reply[3] = true;
        // Recorded as combined: Check transactions shows their payments as
        // combined (not unprocessed) and never buys them again.
        await _sqliteService.deleteTransactionsWhere(
          'id IN (${List.filled(rows.length, '?').join(',')})',
          rows.map((row) => row['id']).toList(),
          recordStatus: SQLiteService.combinedTransactionStatus,
        );
        debugPrint(
          'COMPOUND: payment=$paid + rows=${rows.map((r) => '${r['id']}:'
              '${r['status']}:${amountOf(r)}').join(',')} -> $total',
        );
        return [...reply, total, true];
      }
    }
    // Nothing combines: report the full sum as not servable.
    firstAttempt![3] = false;
    return firstAttempt;
  }

  /// Phone A: a forwarded Second Attempt with no target offer accepts a
  /// top-up of any amount smaller than the original, from the same customer
  /// within a day. The first such payment fixes the target at the sum, so
  /// the exact top-up match then combines and forwards it.
  Future<void> _fixOpenSecondAttemptTopUp(int number, int amount) async {
    if (number <= 0 || amount <= 0) return;
    final open = await _sqliteService.queryCustom(
      'transactions',
      'number = ? AND awaitingTopUp = 1 AND status = ? AND '
          'requiredTopUp IS NULL AND amount > ? AND timeStamp >= ? AND '
          "COALESCE(pataMoreJobId, '') != ''",
      [
        number,
        TransactionStatuses.secondAttempt,
        amount,
        DateTime.now().millisecondsSinceEpoch -
            const Duration(days: 1).inMilliseconds,
      ],
      columns: ['id', 'amount'],
      // Several open: the customer answers the latest reply.
      orderBy: 'timeStamp DESC, id DESC',
      limit: 1,
    );
    if (open.isEmpty) return;
    final original = int.tryParse(open.first['amount']?.toString() ?? '');
    if (original == null) return;
    final fixed = await _sqliteService.updateStuff(
      {
        'requiredTopUp': amount,
        'targetAmount': combinedTransactionAmount(original, amount),
      },
      'id = ? AND awaitingTopUp = 1 AND requiredTopUp IS NULL',
      [open.first['id']],
      'transactions',
    );
    debugPrint(
      'SECOND ATTEMPT TOP-UP: original=${open.first['id']} '
      'topUp=$amount target=${original + amount} fixed=$fixed',
    );
  }

  /// Written in the waiting transaction's reply for each part added to it.
  static String _topUpPartMark(String mpesaCode) =>
      'Top-up part ${mpesaCode.trim()}';

  /// A top-up paid in parts: the customer owes 2 to turn 20 into 22 and pays
  /// 1. The part is added to the waiting transaction (now 21, owing 1), so
  /// the next part completes it the way an exact top-up does. Only a payment
  /// smaller than what is owed, with no offer of its own, from the customer
  /// of exactly one waiting transaction counts. Returns whether it was used.
  Future<bool> _applyPartialTopUp({
    required int number,
    required int amount,
    required String mpesaCode,
    required int simSubId,
  }) async {
    if (number <= 0 || amount <= 0 || mpesaCode.trim().isEmpty) return false;
    final waiting = await _sqliteService.queryCustom(
      'transactions',
      'number = ? AND awaitingTopUp = 1 AND requiredTopUp > ? AND '
          'targetAmount IS NOT NULL AND status IN (?, ?, ?) AND timeStamp >= ?',
      [
        number,
        amount,
        TransactionStatuses.unavailableOffer,
        TransactionStatuses.forwardedPending,
        TransactionStatuses.secondAttempt,
        DateTime.now().millisecondsSinceEpoch -
            const Duration(days: 1).inMilliseconds,
      ],
      columns: ['id', 'amount', 'requiredTopUp', 'targetAmount', 'ussdReply'],
    );
    if (waiting.length != 1) return false;
    final row = waiting.single;
    final reply = row['ussdReply']?.toString() ?? '';
    final mark = _topUpPartMark(mpesaCode);
    if (await _findMatchingUssdCode(amount, simSubId) != null ||
        await _amountHasForwardingRule(amount)) {
      return false;
    }
    final original = int.tryParse(row['amount']?.toString() ?? '');
    final owed = int.tryParse(row['requiredTopUp']?.toString() ?? '');
    if (original == null || owed == null) return false;
    final updated = await _sqliteService.updateStuff(
      {
        'amount': original + amount,
        'requiredTopUp': owed - amount,
        'ussdReply': [
          '$mark: Ksh $amount added, Ksh ${owed - amount} still to pay for '
              'Ksh ${row['targetAmount']}',
          if (reply.isNotEmpty) reply,
        ].join('\n•\n'),
      },
      'id = ? AND awaitingTopUp = 1 AND requiredTopUp = ?',
      [row['id'], owed],
      'transactions',
    );
    debugPrint(
      'TOP-UP PART: transaction=${row['id']} paid=$amount '
      'now=${original + amount} owed=${owed - amount} '
      'target=${row['targetAmount']} applied=${updated == 1}',
    );
    return updated == 1;
  }

  /// Sales that count as the customer having bought a bundle today. Plain
  /// pending forwards are not: Phone B may still fail them, and the customer
  /// would then be asked for a fee for a bundle they never got.
  static const _soldStatuses = [
    TransactionStatuses.done,
    TransactionStatuses.advancedUssd,
    TransactionStatuses.doneConfirmed,
    TransactionStatuses.successfulPending,
    TransactionStatuses.forwardedConfirmed,
    TransactionStatuses.pataMore,
    TransactionStatuses.pataTwice,
  ];

  /// A dial result that means the bundle went (or is going) to the customer.
  static bool _isSaleResult(Object? status) =>
      status == TransactionStatuses.done ||
      status == TransactionStatuses.successfulPending ||
      status == TransactionStatuses.doneConfirmed ||
      status == TransactionStatuses.advancedUssd;

  /// The offers that sell the same bundle as [offerId]: those dialing any of
  /// its codes (Ksh 55, 58 and 60 on *180*5*2*n*6*1# are one bundle for
  /// Safaricom), with their amounts. Always includes [offerId] itself.
  Future<({List<int> ids, List<int> amounts})> _sameBundleOffers(
    int offerId,
  ) async {
    final rows = await _sqliteService.rawQueryInput(
      '''
      SELECT DISTINCT u.id AS id, u.amount AS amount
      FROM ussdCodes u
      WHERE u.id = ?
         OR u.id IN (
           SELECT v2.ussdCodeId
           FROM ussdCodeVariants v1
           JOIN ussdCodeVariants v2 ON TRIM(v2.code) = TRIM(v1.code)
           WHERE v1.ussdCodeId = ? AND COALESCE(TRIM(v1.code), '') != ''
         )
      ''',
      [offerId, offerId],
    );
    final ids = <int>{offerId};
    final amounts = <int>{};
    for (final row in rows) {
      final id = int.tryParse(row['id']?.toString() ?? '');
      final amount = int.tryParse(row['amount']?.toString() ?? '');
      if (id != null) ids.add(id);
      if (amount != null) amounts.add(amount);
    }
    return (ids: ids.toList(), amounts: amounts.toList());
  }

  /// Whether [number] bought the bundle of offer [offerId] since midnight:
  /// that offer, another amount on the same code, or the same code dialed
  /// to the same number ([dialed]). Rows from before offers were recorded on
  /// transactions match by amount.
  Future<bool> _boughtOfferToday(
    int number,
    int offerId,
    int amount, {
    String? dialed,
  }) async {
    final bundle = await _sameBundleOffers(offerId);
    final amounts = {...bundle.amounts, amount}.toList();
    String marks(int n) => List.filled(n, '?').join(', ');
    final dial = dialed?.trim() ?? '';
    final rows = await _sqliteService.queryCustom(
      'transactions',
      'number = ? AND timeStamp >= ? AND '
          'status IN (${marks(_soldStatuses.length)}) AND ('
          'targetOfferId IN (${marks(bundle.ids.length)}) OR '
          '(targetOfferId IS NULL AND amount IN (${marks(amounts.length)}))'
          '${dial.isEmpty ? '' : ' OR ussdDialed = ?'})',
      [
        number,
        getTodayMidnightMillis(),
        ..._soldStatuses,
        ...bundle.ids,
        ...amounts,
        if (dial.isNotEmpty) dial,
      ],
      columns: ['id'],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// Whether [offer] sells a Bingwa (*180*) bundle: by the code it dials now
  /// ([dialCode]) or any of its codes (a Bonga fallback can dial another).
  Future<bool> _isBingwaOffer(
    Map<String, dynamic> offer,
    String? dialCode,
  ) async {
    if (isBingwaCode(dialCode)) return true;
    final id = int.tryParse(offer['id']?.toString() ?? '');
    if (id == null) return false;
    final codes = await _sqliteService.queryCustom(
      'ussdCodeVariants',
      'ussdCodeId = ?',
      [id],
      columns: ['code'],
    );
    return codes.any((row) => isBingwaCode(row['code']?.toString()));
  }

  /// The repeat fee for selling [offer] (KSh [amount]): its own, else one set
  /// on another offer of the same amount (an offer per SIM keeps the fee on
  /// one of them). 0 when the offer is not a Bingwa offer or has none.
  Future<int> _repeatFeeForOffer(
    Map<String, dynamic> offer,
    int amount,
    String? dialCode,
  ) async {
    if (!await _isBingwaOffer(offer, dialCode)) return 0;
    final own = int.tryParse(offer['repeatFee']?.toString() ?? '') ?? 0;
    if (own > 0) return own;
    final others = await _sqliteService.queryCustom(
      'ussdCodes',
      'amount = ? AND repeatFee > 0',
      [amount],
      columns: ['repeatFee'],
      orderBy: 'id ASC',
      limit: 1,
    );
    return int.tryParse(others.firstOrNull?['repeatFee']?.toString() ?? '') ??
        0;
  }

  /// A Bingwa offer that [number] already bought today and whose amount plus
  /// repeat fee is [paid] (21 for the 20 offer with a fee of 1), or null.
  Future<Map<String, dynamic>?> _repeatOfferPaidWithFee(
    int paid,
    int number,
  ) async {
    final offers = await _sqliteService.queryCustom(
      'ussdCodes',
      'repeatFee > 0 AND amount + repeatFee = ?',
      [paid],
      orderBy: 'id ASC',
    );
    for (final offer in offers) {
      final id = int.tryParse(offer['id']?.toString() ?? '');
      final amount = int.tryParse(offer['amount']?.toString() ?? '');
      if (id == null || amount == null) continue;
      if (!await _isBingwaOffer(offer, await selectBongaUssdCode(id))) {
        continue;
      }
      if (await _boughtOfferToday(number, id, amount)) return offer;
    }
    return null;
  }

  /// Bingwa repeat purchase: [number] already bought this bundle today, and
  /// Safaricom pays commission only on the first. When the offer for
  /// [amount] has a repeat fee, the payment is not dialed or forwarded: it is
  /// kept as Second Attempt until the customer adds the fee, or midnight,
  /// and the held transaction's ID is returned. With no fee set it is sold
  /// as usual; [isRepeat] then says it is a repeat (sold as Pata Twice).
  ///
  /// A job forwarded from Phone A ([forwardingJobId]) is held the same way,
  /// but Phone B does not reply to the customer: it reports the Second
  /// Attempt and the fee to Phone A, which has the customer's payment, asks
  /// them for the fee, and forwards the payment again once it is paid.
  Future<({int? heldId, bool isRepeat})> _holdRepeatPurchaseIfNeeded({
    required String body,
    required String mpesaCode,
    required int number,
    required int amount,
    required String name,
    required int simSubId,
    required bool autoSaveContacts,
    String? forwardingJobId,
    String? forwardingSenderDeviceName,
  }) async {
    final forwarded = (forwardingJobId?.isNotEmpty ?? false) &&
        (forwardingSenderDeviceName?.trim().isNotEmpty ?? false);
    const notRepeat = (heldId: null, isRepeat: false);
    if (number < 100000000 || amount <= 0) return notRepeat;
    // A payment this phone forwards: the paired phone that dials it decides
    // whether it is a repeat purchase, from its own sales.
    if (!forwarded && await _hasPairedDeviceRouteForAmount(amount)) {
      return notRepeat;
    }
    final offer = await _findMatchingUssdCode(amount, simSubId);
    final offerId = int.tryParse(offer?['id']?.toString() ?? '');
    if (offer == null || offerId == null) return notRepeat;
    final rawCode = await selectBongaUssdCode(offerId);
    if (!await _isBingwaOffer(offer, rawCode)) return notRepeat;
    final dialed = rawCode.replaceAll(RegExp(r'n'), '0$number');
    if (!await _boughtOfferToday(number, offerId, amount, dialed: dialed)) {
      return notRepeat;
    }
    final fee = await _repeatFeeForOffer(offer, amount, rawCode);
    if (fee <= 0) {
      debugPrint('REPEAT PURCHASE: $mpesaCode KSh $amount sold as Pata Twice '
          '(no repeat fee; bundle of offer $offerId already sold to $number '
          'today)');
      return (heldId: null, isRepeat: true);
    }
    debugPrint('REPEAT PURCHASE: $mpesaCode KSh $amount held for KSh $fee '
        '(bundle of offer $offerId already sold to $number today)'
        '${forwarded ? '; reported to $forwardingSenderDeviceName' : ''}');
    if (autoSaveContacts && !forwarded) {
      await ContactsService().addNewContact(name, '0$number');
    }
    // A forwarded job's Second Attempt goes to Phone A from dontProcess,
    // with the fee to ask for.
    final heldId = await dontProcess(
      body,
      mpesaCode,
      number,
      dialed,
      amount,
      int.tryParse(offer['dialSim']?.toString() ?? '') ?? -1,
      status: TransactionStatuses.secondAttempt,
      reply: repeatPurchaseHoldReply(amount: amount, fee: fee),
      canRetry: false,
      source: name,
      awaitingTopUp: true,
      requiredTopUp: fee,
      targetAmount: amount + fee,
      targetOfferId: offerId,
      forwardingJobId: forwarded ? forwardingJobId : null,
      forwardingSenderDeviceName: forwarded ? forwardingSenderDeviceName : null,
    );
    if (forwarded) return (heldId: heldId, isRepeat: true);
    final names = name.trim().split(RegExp(r'\s+'));
    await processReply(
      number,
      TransactionStatuses.secondAttempt,
      names.first,
      names.length > 1 ? names[1] : '',
      amount,
      transactionKey: mpesaCode,
    );
    return (heldId: heldId, isRepeat: true);
  }

  /// The customer paid the repeat fee for held repeat purchase [original]:
  /// its payment is sold now, as a redo of the same row (dialed here or
  /// forwarded, as any payment of its amount), and the row becomes Pata
  /// Twice once sold. Returns the row's ID.
  Future<int?> _sellPaidRepeatPurchase(
    Map<String, dynamic> original, {
    String? address,
  }) async {
    final originalId = int.tryParse(original['id']?.toString() ?? '');
    if (originalId == null) return null;
    final offerAmount = await getOfferAmountById(
          int.tryParse(original['targetOfferId']?.toString() ?? '') ?? -1,
        ) ??
        getAmount(original['initialMessage']?.toString());
    // The fee paid: the held target less the offer (requiredTopUp shrinks
    // as a fee comes in parts).
    final target = int.tryParse(original['targetAmount']?.toString() ?? '');
    final fee = target != null && target > offerAmount
        ? target - offerAmount
        : int.tryParse(original['requiredTopUp']?.toString() ?? '');
    // Marked as paid: a paired phone it is forwarded to sells it instead of
    // holding it again, and records the fee.
    final paidBody = markRepeatFeePaid(
      alterMpesaMessage(
        original['initialMessage']?.toString() ?? '',
        offerAmount,
      ),
      fee: fee,
    );
    // Held by the paired phone it was forwarded to (Phone B): sent back to
    // that phone, which sells it.
    if ((original['forwardingRecipientDeviceName']?.toString().trim() ?? '')
        .isNotEmpty) {
      debugPrint('REPEAT PURCHASE: fee paid for forwarded '
          'transaction=$originalId; ${original['forwardingRecipientDeviceName']} '
          'sells KSh $offerAmount as Pata Twice');
      return _reforwardHeldRepeatPurchase(
        original,
        body: paidBody,
        amount: offerAmount,
        feePaid: true,
      );
    }
    // Marked first: the redo reads it and sells as Pata Twice, and the fee
    // SMS seen again finds no target left to complete.
    await _sqliteService.updateStuff(
      {'repeatFeePaid': 1, 'targetAmount': null, 'requiredTopUp': null},
      'id = ?',
      [originalId],
      'transactions',
    );
    debugPrint('REPEAT PURCHASE: fee paid for transaction=$originalId; '
        'selling KSh $offerAmount as Pata Twice');
    // No address: from "MPESA", the redo would be taken for the payment SMS
    // seen again (its code is already recorded) and nothing would be sold.
    final redoId = await makeTransactionGivenSmsBody(
      paidBody,
      retryTransactionId: originalId,
    );
    if (redoId != null && redoId != originalId) {
      await purgeAndMerge(redoId, originalId);
    }
    // The merge rebuilds the row; the mark goes back on it.
    await _sqliteService.updateStuff(
      {
        'repeatFeePaid': 1,
        'awaitingTopUp': 0,
        if ((fee ?? 0) > 0) 'repeatFeeAmount': fee,
      },
      'id = ?',
      [originalId],
      'transactions',
    );
    await settlePaidRepeatPurchases();
    return originalId;
  }

  /// Phone A: a repeat purchase that the paired phone it was forwarded to
  /// (Phone B) holds as Second Attempt is sent to that phone again, as a new
  /// job of the same payment: [body] marked as fee paid ([feePaid]; Phone B
  /// sells it as Pata Twice), or redone at midnight. Phone B replaces its
  /// held row with the sale. Here the row waits as Forwarded (Pending) for
  /// Phone B's result, then shows Forwarded (Successful). If Phone B cannot
  /// be reached now, the row is retried like any forwarded job. Returns the
  /// row's ID.
  Future<int?> _reforwardHeldRepeatPurchase(
    Map<String, dynamic> original, {
    required String body,
    required int amount,
    required bool feePaid,
  }) async {
    final id = int.tryParse(original['id']?.toString() ?? '');
    final recipient =
        original['forwardingRecipientDeviceName']?.toString().trim() ?? '';
    if (id == null || recipient.isEmpty) return id;
    // A new job ID: Phone B already completed the held job's ID. The message
    // is kept on the row, so a retry sends the same (marked) payment.
    await _sqliteService.updateStuff(
      {
        'initialMessage': body,
        'forwardingJobId': null,
        'status': TransactionStatuses.forwardedPending,
        'canRetry': 1,
        'awaitingTopUp': 0,
        'requiredTopUp': null,
        'targetAmount': null,
        if (feePaid) 'repeatFeePaid': 1,
        'ussdReply': feePaid
            ? 'Repeat fee paid: forwarding to $recipient to sell it'
            : 'Repeat purchase sold at midnight: forwarding to $recipient',
      },
      'id = ?',
      [id],
      'transactions',
    );
    final result = await forwardIfNeeded(
      amount,
      body.length > 160 ? body.substring(0, 160) : body,
      body,
      original['transactionId']?.toString() ?? getMpesaCode(body),
      int.tryParse(original['number']?.toString() ?? '') ??
          extract9DigitNumber(body),
      original['source']?.toString() ?? getName(body),
      false,
      txId: id,
      forwardingRecipientDeviceName: recipient,
    );
    debugPrint('REPEAT PURCHASE: transaction=$id forwarded again to '
        '$recipient (${feePaid ? 'fee paid' : 'midnight'}): ${result.state}');
    return id;
  }

  /// Phone B: the payment of a repeat purchase held here came back from
  /// Phone A as a new job (fee paid, or redone at midnight) and was sold as
  /// [saleId]. The sale replaces the held row, so the Second Attempt moves
  /// to Pata Twice (or the day's sale) instead of staying beside it. Returns
  /// the row that now holds the sale.
  Future<int?> _foldIntoHeldRepeatPurchase(
    int? saleId, {
    required String smsBody,
    required String forwardingJobId,
    required String? senderDeviceName,
  }) async {
    final sender = senderDeviceName?.trim() ?? '';
    final code = getMpesaCode(smsBody).trim();
    if (saleId == null || sender.isEmpty || code.isEmpty) return saleId;
    final held = await _sqliteService.queryCustom(
      'transactions',
      'transactionId = ? AND TRIM(forwardingSenderDeviceName) = ? AND '
          "status = ? AND ussdReply LIKE ? AND id != ? AND "
          "COALESCE(forwardingJobId, '') != ?",
      [
        code,
        sender,
        TransactionStatuses.secondAttempt,
        '%$repeatPurchaseHoldMark%',
        saleId,
        forwardingJobId,
      ],
      columns: ['id'],
      orderBy: 'id DESC',
      limit: 1,
    );
    final heldId = int.tryParse(held.firstOrNull?['id']?.toString() ?? '');
    if (heldId == null) return saleId;
    final feePaid = isRepeatFeePaidMessage(smsBody);
    await purgeAndMerge(saleId, heldId);
    // The merge keeps the held job's ID; the sale's result belongs to the
    // new job, the one Phone A waits on.
    await _sqliteService.updateStuff(
      {
        'forwardingJobId': forwardingJobId,
        'awaitingTopUp': 0,
        'requiredTopUp': null,
        'targetAmount': null,
        if (feePaid) 'repeatFeePaid': 1,
        if ((repeatFeeOfMessage(smsBody) ?? 0) > 0)
          'repeatFeeAmount': repeatFeeOfMessage(smsBody),
      },
      'id = ?',
      [heldId],
      'transactions',
    );
    if (feePaid) await settlePaidRepeatPurchases();
    debugPrint('REPEAT PURCHASE: forwarded sale=$saleId replaced held '
        'transaction=$heldId (job $forwardingJobId)');
    return heldId;
  }

  /// One payment shown as two Pata Twice rows: the held repeat purchase took
  /// the Safaricom confirmation of the redo that sold it (earlier versions),
  /// so the redo could not be merged into it. The sale is merged back into
  /// the held row now, as it would have been. Returns how many were merged.
  Future<int> mergeSplitRepeatPurchases() async {
    var merged = 0;
    try {
      final pairs = await _sqliteService.splitRepeatPurchasePairs();
      final done = <int>{};
      for (final pair in pairs) {
        final heldId = int.tryParse(pair['heldId']?.toString() ?? '');
        final saleId = int.tryParse(pair['saleId']?.toString() ?? '');
        if (heldId == null || saleId == null) continue;
        if (done.contains(heldId) || done.contains(saleId)) continue;
        done
          ..add(heldId)
          ..add(saleId);
        final saleMessage = pair['saleMessage']?.toString();
        final saleJobId = pair['saleJobId']?.toString() ?? '';
        final heldSender = pair['heldSender']?.toString().trim() ?? '';
        await purgeAndMerge(saleId, heldId);
        if ((await _sqliteService.queryOne('transactions', saleId))
            .isNotEmpty) {
          continue; // Not merged.
        }
        final fee = repeatFeeOfMessage(saleMessage);
        await _sqliteService.updateStuff(
          {
            'repeatFeePaid': 1,
            'awaitingTopUp': 0,
            'requiredTopUp': null,
            'targetAmount': null,
            if ((fee ?? 0) > 0) 'repeatFeeAmount': fee,
            // Phone B: the sale's result belongs to the job Phone A waits on.
            if (heldSender.isNotEmpty && saleJobId.isNotEmpty)
              'forwardingJobId': saleJobId,
          },
          'id = ?',
          [heldId],
          'transactions',
        );
        merged++;
      }
      if (merged > 0) {
        await settlePaidRepeatPurchases();
        debugPrint('REPEAT PURCHASE: merged $merged split Pata Twice '
            'payment(s) back into one row each');
      }
    } catch (e) {
      debugPrint('REPEAT PURCHASE: merging split rows failed: $e');
    }
    return merged;
  }

  /// A paid repeat purchase dialed here is Pata Twice once it is sold
  /// (Successful, Confirmed or Advanced), never Successful (Confirmed). One
  /// forwarded to a paired phone stays Forwarded (Successful) here: Pata
  /// Twice is the dialing phone's category. Run after each result, and on
  /// every background tick so a late confirmation is caught.
  Future<int> settlePaidRepeatPurchases() => _sqliteService.updateStuff(
        {'status': TransactionStatuses.pataTwice, 'canRetry': 0},
        "repeatFeePaid = 1 AND status IN (?, ?, ?, ?, ?)",
        [
          TransactionStatuses.done,
          TransactionStatuses.successfulPending,
          TransactionStatuses.doneConfirmed,
          TransactionStatuses.advancedUssd,
          TransactionStatuses.pataMore,
        ],
        'transactions',
      );

  /// Whether the active variant of the offer for [amount] has an alternative
  /// code, which then owns a Second Attempt.
  Future<bool> _hasAlternativeCodeFor(int amount) async {
    final offerRows = await _sqliteService.queryCustom(
      'ussdCodes',
      'amount = ?',
      [amount],
      limit: 1,
    );
    if (offerRows.isEmpty) return false;
    final variant = await _getActiveVariantWithLegacyFallback(
      offerRows.first['id'] ?? -1,
    );
    final alternative = variant?['alternativeUssdCode']?.toString();
    return alternative != null && alternative.trim().isNotEmpty;
  }

  /// Phone B: a Second Attempt on a forwarded job is reported to the origin
  /// device (Phone A) unless an alternative code will run for it.
  Future<bool> _shouldReportForwardedSecondAttempt({
    required String? forwardingJobId,
    required String? forwardingSenderDeviceName,
    required int amount,
  }) async =>
      (forwardingJobId?.isNotEmpty ?? false) &&
      (forwardingSenderDeviceName?.isNotEmpty ?? false) &&
      !await _hasAlternativeCodeFor(amount);

  Future<bool> hasConfiguredReplyFor(String status, int amount) async {
    final condition = TransactionStatuses.statuses.entries
        .where((entry) => entry.value == status)
        .map((entry) => entry.key)
        .firstOrNull;
    if (condition == null) return false;
    final rows = await _sqliteService.queryCustom(
      'replies',
      'condition = ? AND conditionAmount = 1',
      [condition],
      columns: ['reply', 'amounts'],
    );
    for (final row in rows) {
      if ((row['reply']?.toString().trim().isEmpty ?? true)) continue;
      final rawAmounts = row['amounts']?.toString() ?? '';
      if (rawAmounts.isEmpty || rawAmounts == '[]' || rawAmounts == '""') {
        return true;
      }
      try {
        final amounts = (jsonDecode(rawAmounts) as List)
            .map((value) => int.tryParse(value.toString()))
            .whereType<int>();
        if (amounts.contains(amount)) return true;
      } catch (_) {}
    }
    return false;
  }

  Future<({int id, int? amount})?> findConfiguredUnavailableTarget(
    int amount,
  ) =>
      findConfiguredTopUpTarget(TransactionStatuses.unavailableOffer, amount);

  /// The target offer the [status] reply for [amount] asks the customer to
  /// top up to (Unavailable Offer or Second Attempt), or null.
  Future<({int id, int? amount})?> findConfiguredTopUpTarget(
    String status,
    int amount,
  ) async {
    final reply = await _findReplyFor(status, amount);
    final offerId = int.tryParse(reply?['targetOfferId']?.toString() ?? '');
    if (offerId == null) return null;
    return (
      id: offerId,
      amount: await getOfferAmountById(offerId),
    );
  }

  Future<int?> getOfferAmountById(int offerId) async {
    final rows = await _sqliteService.queryCustom(
      'ussdCodes',
      'id = ?',
      [offerId],
      columns: ['amount'],
      limit: 1,
    );
    return rows.isEmpty
        ? null
        : int.tryParse(rows.first['amount']?.toString() ?? '');
  }

  Future<Map<String, dynamic>?> _findReplyFor(
    String transactionStatus,
    int amount,
  ) async {
    final condition = TransactionStatuses.statuses.entries
        .where((entry) => entry.value == transactionStatus)
        .map((entry) => entry.key)
        .firstOrNull;
    if (condition == null) return null;

    final replies = await _sqliteService.queryCustom(
      'replies',
      '''conditionAmount = 1 AND condition = ? AND (
        amounts LIKE ? OR
        amounts LIKE ? OR
        amounts LIKE ? OR
        amounts LIKE ? OR
        amounts = '[]' OR amounts = ''
      )''',
      [
        condition,
        '[$amount,%',
        '%,$amount,%',
        '%,$amount]',
        '[$amount]',
      ],
      orderBy:
          "CASE WHEN amounts IS NULL OR amounts = '' THEN 1 ELSE 0 END, CAST(amounts AS INTEGER) ASC",
    );
    if (replies.isEmpty) return null;

    final matchingReplies = replies.where((reply) {
      final rawAmounts = reply['amounts']?.toString();
      if (rawAmounts == null || rawAmounts.isEmpty) return true;
      try {
        return (jsonDecode(rawAmounts) as List).contains(amount);
      } catch (error) {
        debugPrint('Error parsing amounts JSON: $error');
        return false;
      }
    }).toList();
    return (matchingReplies.isEmpty ? replies : matchingReplies).first;
  }

  Future<int?> findNextSupportedAmount(int amount) async {
    final candidates = <int>{};
    final offers = await _sqliteService.queryCustom(
      'ussdCodes',
      'enabled = 1 AND amount > ?',
      [amount],
      columns: ['amount'],
    );
    for (final row in offers) {
      final value = int.tryParse(row['amount']?.toString() ?? '');
      if (value != null && value > amount) candidates.add(value);
    }

    for (final device in await _sqliteService.queryAll('forwardingDevices')) {
      if ((device['paused'] ?? 0) == 1) continue;
      final raw = device['amounts_to_forward']?.toString() ?? '';
      for (final token in raw.replaceAll(RegExp(r'[\[\]"]'), '').split(',')) {
        final value = int.tryParse(token.trim());
        if (value != null && value > amount) candidates.add(value);
      }
    }
    for (final device in await _sqliteService.queryAll('forwarded')) {
      if ((device['paused'] ?? 0) == 1) continue;
      final raw = device['amounts']?.toString() ?? '';
      for (final token in raw.replaceAll(RegExp(r'[\[\]"]'), '').split(',')) {
        final value = int.tryParse(token.trim());
        if (value != null && value > amount) candidates.add(value);
      }
    }
    if (candidates.isEmpty) return null;
    final sorted = candidates.toList()..sort();
    return sorted.first;
  }

  Future<void> runScheduled() async {
    // Paused on this phone: scheduled tasks wait for Resume.
    if (await _sharedPreferencesService.isBsatPaused()) return;
    bool isUsingToken = false;

    int currentTime = DateTime.now().millisecondsSinceEpoch;

    List tasks = await _sqliteService.queryCustom(
      'tasks',
      'startDate <= ? AND (startDate + duration * 86400000) >= ? AND nextTaskDate <= ?',
      [currentTime, currentTime, currentTime],
    );

    for (var task in tasks) {
      var taskOfferId = int.tryParse(task['offerId']?.toString() ?? '');
      final taskVariantId =
          int.tryParse(task['offerVariantId']?.toString() ?? '');
      if (taskOfferId == null && task['amount'] != null) {
        taskOfferId = await _resolveOfferIdByCode(
          int.tryParse(task['amount'].toString()) ?? 0,
          task['offer']?.toString() ?? task['code']?.toString() ?? '',
        );
      }
      if (!await _isOfferWindowOpen(
        offerId: taskOfferId,
        variantId: int.tryParse(task['offerVariantId']?.toString() ?? ''),
        amount: int.tryParse(task['amount']?.toString() ?? ''),
      )) {
        // Keep nextTaskDate due. The normal background tick will reconsider
        // this task when the saved offer window opens.
        continue;
      }

      int number = getNumberFromCode(task['code']);
      var scheduledCode = task['code']?.toString() ?? '';
      if (taskVariantId != null) {
        final variants = await _sqliteService.queryCustom(
          'ussdCodeVariants',
          'id = ?',
          [taskVariantId],
          limit: 1,
        );
        if (variants.isEmpty) continue;
        scheduledCode = replaceNWithNumber(
          variants.first['code']?.toString() ?? '',
          number,
        );
      } else if (taskOfferId != null) {
        final activeVariant = await _getActiveVariantRow(taskOfferId);
        final activeCode = activeVariant?['code']?.toString() ?? '';
        if (activeCode.isEmpty) continue;
        scheduledCode = replaceNWithNumber(activeCode, number);
      }

      bool hasPaid = await _paymentOps.hasActiveSubscription();

      if (!hasPaid) {
        bool canRenew = await _sharedPreferencesService.getAutoRenew() ?? false;
        int tokenBalance =
            await _sharedPreferencesService.getDeliveryTokens() ?? 0;

        if (tokenBalance > 0) {
          isUsingToken = true;
        } else if (canRenew) {
          // get last entry from payments table
          List<String> reply = await _paymentOps.autoRenewSubscription();

          if (reply[1] != TransactionStatuses.done) {
            return;
          }
        } else {
          await dontProcess(
            'Scheduled',
            '',
            number,
            scheduledCode,
            0,
            task['dialSim'],
          );

          continue;
        }
      }

      if (!await _isOfferWindowOpen(
        offerId: taskOfferId,
        variantId: taskVariantId,
      )) {
        continue;
      }

      List value = await _phoneService.makeMyRequest(
        scheduledCode,
        task['dialSim'],
      );

      await _sqliteService.updateStuff(
        {"nextTaskDate": task['nextTaskDate'] + 86400000},
        'id = ?',
        [task['id']],
        'tasks',
      );

      value[1] = await transactionStatus(
        value,
        dialedNumber: getNumberFromCode(scheduledCode),
      );

      if (value[1] == TransactionStatuses.done) {
        if (isUsingToken) {
          await _paymentOps.deductSingleToken();
        }
      }

      await _sqliteService.insertStuff(
        {
          'initialMessage': 'Scheduled',
          'transactionId': '',
          'number': number,
          'date': getNormalDate(DateTime.now()),
          'time': getNormalTime(DateTime.now()),
          'ussdDialed': scheduledCode,
          'ussdReply': value[0],
          'amount': task['amount'],
          'smsDate': getNormalDate(DateTime.now()),
          'smsTime': getNormalTime(DateTime.now()),
          'simSubId': task['dialSim'],
          // 'smsSubId': task['dialSim'],
          'status': value[1],
          'timeStamp': DateTime.now().millisecondsSinceEpoch,
          'canRetry': 1,
          'source': 'scheduled',
          'targetOfferId': taskOfferId,
        },
        "transactions",
      );
      unawaited(AppAlertService.instance.reportTransactionResult(
        status: value[1]?.toString(),
        number: number,
        amount: int.tryParse(task['amount']?.toString() ?? '') ?? 0,
        offerId: taskOfferId,
      ));

      debugPrint("start ${task['startDate'] - currentTime}");
      debugPrint("next ${task['nextTaskDate'] - currentTime}");
      debugPrint("deleteAfterRunning ${task['deleteAfterRunning']}");

      if (task['deleteAfterRunning'] == 1 &&
          (task['startDate'] + (task['duration'] - 1) * 86400000) <
              currentTime) {
        await _sqliteService.deleteStuff(
          task['id'],
          'tasks',
        );
      }
    }
  }

  Future<void> addAllToAutomated(List<int> ids) async {
    await _sqliteService.addColumnIfNotExists('tasks', 'offer', 'TEXT');
    await _sqliteService.addColumnIfNotExists('tasks', 'number', 'INTEGER');
    await _sqliteService.addColumnIfNotExists('tasks', 'amount', 'INTEGER');
    await _sqliteService.addColumnIfNotExists(
        'tasks', 'deleteAfterRunning', 'INTEGER');

    if (ids.isEmpty) return;

    List<Map<String, dynamic>> rawStuff = await _sqliteService.queryCustom(
      'transactions',
      'id IN (${ids.join(',')})',
      [],
      columns: [
        'id',
        'ussdDialed',
        'simSubId',
        'canRetry',
        'number',
        'amount',
      ],
    );

    debugPrint("Adding ${rawStuff.length} tasks to automated");

    for (var stuff in rawStuff) {
      await _sqliteService.insertStuff(
        {
          'code': stuff['ussdDialed'],
          'dialSim': stuff['simSubId'],
          'duration': 1,
          'startDate': getTodayMidnightMillis() + 86400000,
          'timeOfDay': getNormalTime(
            DateTime.fromMillisecondsSinceEpoch(
              getTodayMidnightMillis() + 86400000,
            ),
          ),
          'nextTaskDate': getTodayMidnightMillis() + 86400000,
          'offer': getCodeFromUssd(stuff['ussdDialed']),
          'amount': stuff['amount'],
          'number': stuff['number'],
          'deleteAfterRunning': 1,
        },
        'tasks',
      );
    }
  }

  Future<void> redoTransaction(
      int id, String ussdCode, int simSubId, int canRetry, String reply,
      {String? mpesaMessage,
      CodeSignature? codeSignature,
      bool offerResumeClaimed = false,
      bool skipForwardingCheck = false}) async {
    debugPrint(
        "Retrying transaction $id with code $ussdCode on sim $simSubId. Can retry: $canRetry. Previous reply: $reply");
    int retryTimes = await _sharedPreferencesService.getRetryMinutes() ?? 6;

    List<Map<String, dynamic>> tx = await _sqliteService.queryCustom(
      'transactions',
      'id = ?',
      [id],
      limit: 1,
    );

    if (tx.isEmpty) {
      debugPrint("Transaction with id $id not found for retry.");
      return;
    }

    final isPausedOfferTransaction =
        tx.first['status'] == TransactionStatuses.paused &&
            int.tryParse(tx.first['targetOfferId']?.toString() ?? '') != null;
    if (isPausedOfferTransaction && !offerResumeClaimed) {
      await _resumePausedOfferTransaction(id);
      return;
    }
    if (isPausedOfferTransaction &&
        (offerResumeClaimed
            ? !(tx.first['ussdReply']
                    ?.toString()
                    .startsWith(_pausedOfferResumeClaimPrefix) ??
                false)
            : tx.first['ussdReply']?.toString() ==
                _pausedOfferLocalExecutionClaim)) {
      debugPrint(
        'Skipping paused offer transaction $id; resume claim is not valid.',
      );
      return;
    }
    final pausedOfferResumeClaim =
        offerResumeClaimed ? tx.first['ussdReply']?.toString() ?? '' : '';
    final pausedOfferId = offerResumeClaimed
        ? int.tryParse(tx.first['targetOfferId']?.toString() ?? '')
        : null;

    var currentOfferId =
        int.tryParse(tx.first['targetOfferId']?.toString() ?? '');
    if (currentOfferId == null) {
      currentOfferId = await _resolveOfferIdByCode(
        int.tryParse(tx.first['amount']?.toString() ?? '') ?? 0,
        tx.first['ussdDialed']?.toString() ?? ussdCode,
      );
      if (currentOfferId == null) {
        final offer = await _findMatchingUssdCode(
          int.tryParse(tx.first['amount']?.toString() ?? '') ?? 0,
          int.tryParse(tx.first['simSubId']?.toString() ?? '') ?? simSubId,
        );
        currentOfferId = int.tryParse(offer?['id']?.toString() ?? '');
      }
    }
    // This phone's offer hours apply to what it dials; an amount it forwards
    // goes to the paired phone whatever they are.
    if (currentOfferId != null &&
        !skipForwardingCheck &&
        !_isJobFromPairedPhone(tx.first) &&
        await _hasPairedDeviceRouteForAmount(
            int.tryParse(tx.first['amount']?.toString() ?? '') ?? 0)) {
      currentOfferId = null;
    }
    if (currentOfferId != null &&
        !await _isOfferWindowOpen(offerId: currentOfferId)) {
      await _sqliteService.updateRetryTransactionIfEligible(
        id,
        {
          'status': TransactionStatuses.paused,
          'targetOfferId': currentOfferId,
          'ussdReply': 'Offer is outside its configured execution time.',
        },
      );
      return;
    }

    int firstFailedTimeStamp = (tx.first['firstFailedTimeStamp'] as int?) ??
        DateTime.now().millisecondsSinceEpoch;

    if (tx.first['firstFailedTimeStamp'] == null) {
      await _sqliteService.updateStuff(
        {'firstFailedTimeStamp': firstFailedTimeStamp},
        'id = ?',
        [id],
        'transactions',
      );
    }

    MyTransaction transaction = MyTransaction.fromMap(tx.first);

    if (tx.first['status'] == TransactionStatuses.alternativeFailed ||
        tx.first['status'] == TransactionStatuses.alternativeExecuting) {
      debugPrint(
        'Skipping primary retry for alternative terminal/in-progress '
        'transaction $id (${tx.first['status']}).',
      );
      return;
    }

    // An alternative run for another device is dialed again by its job, with
    // its alternative code, never the primary one.
    if (tx.first['status'] == TransactionStatuses.error &&
        await _alternativeJobOf(tx.first) != null) {
      return;
    }

    // A configured recommendation-failure alternative owns this transaction
    // after the delay. Never let a manual or scheduled retry dial the primary
    // code while that alternative is pending.
    if (tx.first['status'] == TransactionStatuses.secondAttempt) {
      final offerRows = await _sqliteService.queryCustom(
        'ussdCodes',
        'amount = ?',
        [transaction.amount],
        limit: 1,
      );
      if (offerRows.isNotEmpty) {
        final variant = await _getActiveVariantWithLegacyFallback(
          offerRows.first['id'] ?? -1,
        );
        final alternative = variant?['alternativeUssdCode']?.toString();
        if (alternative != null && alternative.trim().isNotEmpty) {
          await _checkDelayedAlternativeForwards();
          return;
        }
      }
    }

    final forwardingJobId = tx.first['forwardingJobId']?.toString();

    final forwardingSenderDeviceName =
        tx.first['forwardingSenderDeviceName']?.toString();

    final forwardingRecipientDeviceName =
        tx.first['forwardingRecipientDeviceName']?.toString();

    String trimmedBody = transaction.initialMessage.length > 160
        ? transaction.initialMessage.substring(0, 160)
        : transaction.initialMessage;

    ForwardingAttemptResult? forwardingResult;
    if (!skipForwardingCheck) {
      forwardingResult = await forwardIfNeeded(
        transaction.amount,
        trimmedBody,
        transaction.initialMessage,
        transaction.transactionId,
        transaction.number,
        transaction.source,
        true,
        txId: id,
        forwardingRecipientDeviceName: forwardingRecipientDeviceName,
      );
    }

    if (forwardingResult?.state ==
        ForwardingAttemptState.forwardedSuccessfully) {
      await purgeAndMerge(forwardingResult!.transactionId!, id);
      return;
    }
    if (forwardingResult?.state ==
            ForwardingAttemptState.configuredButUnavailable ||
        forwardingResult?.state == ForwardingAttemptState.configuredButPaused) {
      await _persistUnavailableForwardingTransaction(
        transactionId: id,
        initialMessage: transaction.initialMessage,
        transactionCode: transaction.transactionId,
        number: transaction.number,
        amount: transaction.amount,
        source: transaction.source,
        parentTransactionId: transaction.parentTransactionId,
        destinationPaused: forwardingResult?.state ==
            ForwardingAttemptState.configuredButPaused,
      );
      return;
    }

    // Map<String, dynamic> transaction = tx.first;

    // if (transaction.isEmpty) {
    //   return;
    // }

    bool hasPaid = await _paymentOps.hasActiveSubscription();

    bool isUsingToken = false;

    if (!hasPaid) {
      bool canRenew = await _sharedPreferencesService.getAutoRenew() ?? false;

      int tokenBalance =
          await _sharedPreferencesService.getDeliveryTokens() ?? 0;

      if (tokenBalance > 0) {
        isUsingToken = true;
      } else if (canRenew) {
        // get last entry from payments table
        List<String> reply = await _paymentOps.autoRenewSubscription();

        if (reply[1] != TransactionStatuses.done) {
          return;
        }
      } else {
        return;
      }
    }

    int number = getNumberFromCode(ussdCode);
    int amount = getAmount(transaction.initialMessage);

    if (ussdCode.isEmpty) {
      number = extract9DigitNumber(transaction.initialMessage);
    }

    if (number == 0) {
      number = transaction.number;
    }

    if (amount <= 0) {
      amount = transaction.amount;
    }

    // if (compoundedAmount > 0) {
    //   amount = compoundedAmount;
    // }

    //print("New number: $number, amount: $amount, ussdCode: $ussdCode");

    List<Map<String, dynamic>> lecodes = (await _sqliteService.queryCustom(
      'ussdCodes',
      'amount = ?',
      [amount],
    ));

    if (lecodes.isEmpty) {
      final forwardingResult = await forwardIfNeeded(
        amount,
        trimmedBody,
        transaction.initialMessage,
        transaction.transactionId,
        number,
        transaction.source,
        false,
        status: TransactionStatuses.unavailableOffer,
        txId: id,
      );

      if (forwardingResult.state ==
          ForwardingAttemptState.forwardedSuccessfully) {
        await purgeAndMerge(forwardingResult.transactionId!, id);
        return;
      }
      if (forwardingResult.state ==
              ForwardingAttemptState.configuredButUnavailable ||
          forwardingResult.state ==
              ForwardingAttemptState.configuredButPaused) {
        await _persistUnavailableForwardingTransaction(
          transactionId: id,
          initialMessage: transaction.initialMessage,
          transactionCode: transaction.transactionId,
          number: number,
          amount: amount,
          source: transaction.source,
          parentTransactionId: transaction.parentTransactionId,
          destinationPaused: forwardingResult.state ==
              ForwardingAttemptState.configuredButPaused,
        );
        return;
      }
      if (ussdCode.isNotEmpty && simSubId > -1) {
        final claim = await _sqliteService.claimTransactionRetryWithReason(id);
        if (claim['claimed'] != 1) {
          debugPrint('Skipping retry for transaction $id before dispatch: '
              '${claim['reason']}.');
          return;
        }
        int? transactionId;
        transactionId = await transactGivenUssdAndDialSim(
          ussdCode,
          simSubId,
          amount,
          true,
          extract9DigitNumber(ussdCode),
          message: mpesaMessage,
          retryTransactionId: id,
        );

        if (transactionId == null) {
          await _sqliteService.releaseUndispatchedTransactionRetryClaim(id);
          return;
        }
        final fallbackRows = await _sqliteService.queryCustom(
          'transactions',
          'id = ?',
          [transactionId],
          columns: ['status', 'ussdReply'],
          limit: 1,
        );
        if (fallbackRows.isNotEmpty) {
          final fallbackStatus = fallbackRows.first['status']?.toString() ??
              TransactionStatuses.error;
          final fallbackReply =
              fallbackRows.first['ussdReply']?.toString() ?? '';
          if (fallbackStatus == TransactionStatuses.successfulPending ||
              fallbackStatus == TransactionStatuses.doneConfirmed) {
            await _sqliteService.reconcileSafaricomTransaction(
              transactionId: id,
              targetStatus: fallbackStatus,
              message: fallbackReply,
            );
          }
          await _sqliteService.completeTransactionRetry(
            transactionId: id,
            resultStatus: fallbackStatus,
            reply: fallbackReply,
            ambiguousOutcome: isAmbiguousTransactionOutcome(
              status: fallbackStatus,
              reply: fallbackReply,
            ),
            fields: {
              'canRetry': canRetry + 2,
              'ussdDialed': ussdCode,
              'date': getNormalDate(DateTime.now()),
              'time': getNormalTime(DateTime.now()),
              'initialMessage': transaction.initialMessage,
            },
          );
        }
        // The dial's own row, folded into this one. Kept when it is this
        // row (a retry kept as Paused returns the row itself).
        if (transactionId != id) {
          await _sqliteService.deleteStuff(transactionId, 'transactions');
        }
        await _retryUnresolvedSafaricomMessages();
        return;
      }
    }

    //print("Redoing transaction $id with code $ussdCode on sim $simSubId");

    List<dynamic> ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive =
        await get0USSDToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive(
      amount,
      number,
      simSubId,
    );
    if (offerResumeClaimed) {
      final offerId = int.tryParse(tx.first['targetOfferId']?.toString() ?? '');
      final exactOfferRows = offerId == null
          ? <Map<String, dynamic>>[]
          : await _sqliteService.queryCustom(
              'ussdCodes',
              'id = ? AND enabled = 1',
              [offerId],
              limit: 1,
            );
      if (exactOfferRows.isEmpty) {
        await _sqliteService.updateRetryTransactionIfEligible(
          id,
          {
            'status': TransactionStatuses.paused,
            'ussdReply': 'Offer paused. Please check/retry.',
          },
        );
        return;
      }
      final exactOffer = exactOfferRows.first;
      final exactCode = await selectBongaUssdCode(offerId!);
      ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive = [
        exactCode.replaceAll(RegExp(r'n'), '0$number'),
        int.tryParse(exactOffer['dialSim']?.toString() ?? '') ?? -1,
        exactOffer['canRetry'] == 1,
        true,
        exactOffer['isAdvanced'] == 1,
        true,
      ];
    }

    if (kDebugMode) {
      debugPrint(
          "Fetched USSD and sim info for retry: $ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive");
    }

    ussdCode = ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[0];
    simSubId = ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[1];

    if (currentOfferId != null &&
        !await _isOfferWindowOpen(offerId: currentOfferId)) {
      await _sqliteService.updateRetryTransactionIfEligible(
        id,
        {
          'status': TransactionStatuses.paused,
          'targetOfferId': currentOfferId,
          'ussdReply': 'Offer is outside its configured execution time.',
        },
      );
      return;
    }

    List<dynamic> response = [];

    // //print("Is Adv 0: ${await isAdvanced(ussdCode)}");
    // //print("is adv ${ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[4]}");

    if (ussdToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive[4]) {
      Map<String, dynamic> thisCode = {};
      final variantMatches = await _sqliteService.queryCustom(
        'ussdCodeVariants',
        'code = ?',
        [getCodeFromUssd(ussdCode)],
        limit: 1,
      );

      // Note: `ussdCodes` has no `code` column (it only lives on
      // `ussdCodeVariants`), so there is no legacy table to fall back to.
      if (variantMatches.isNotEmpty) {
        thisCode = variantMatches.first;
      }

      // The offer's active code may differ from the one last dialed, and a
      // signature for another code would leave this dial unprotected.
      if (codeSignature == null || !codeSignature.matchesCode(ussdCode)) {
        codeSignature = await _sqliteService.codeSignatureFor(
          thisCode['ussdCodeId'] ?? thisCode['id'] ?? -1,
          ussdCode,
        );
      }

      if (kDebugMode) {
        debugPrint("so far so good");
      }

      if (offerResumeClaimed &&
          (pausedOfferId == null ||
              !await _markPausedOfferLocalExecutionStarted(
                id,
                pausedOfferId,
                pausedOfferResumeClaim,
              ))) {
        return;
      }
      final claim = await _sqliteService.claimTransactionRetryWithReason(id);
      if (claim['claimed'] != 1) {
        debugPrint('Skipping retry for transaction $id before dispatch: '
            '${claim['reason']}.');
        return;
      }
      if (await _sqliteService.beginTransactionRetryDispatch(id) != 1) {
        await _sqliteService.releaseUndispatchedTransactionRetryClaim(id);
        debugPrint('Retry dispatch blocked for transaction $id: state or '
            'Safaricom evidence changed after the claim.');
        return;
      }
      response = await _phoneService.makeAdvancedRequest(
        ussdCode,
        simSubId,
        codeSignature: codeSignature,
        stopIfPaused: true,
      );

      response[1] = await transactionStatus(
        response,
        dialedNumber: getNumberFromCode(ussdCode),
      );

      if ((response[0]).toString().contains("MissingPluginException")) {
        if (kDebugMode) {
          debugPrint("MissingPluginException yoo");
        }
        if (await _sqliteService.resetKnownUndispatchedTransactionRetry(id) !=
            1) {
          debugPrint(
            'Skipping advanced fallback for transaction $id because its '
            'dispatch state or Safaricom evidence changed.',
          );
          return;
        }
        int? newTxId = await transactGivenUssdAndDialSim(
          ussdCode,
          simSubId,
          amount,
          true,
          extract9DigitNumber(ussdCode),
          retryTransactionId: id,
        );

        if (newTxId == null) {
          await _sqliteService.releaseUndispatchedTransactionRetryClaim(id);
          return;
        }
        final fallbackResult = await _sqliteService.queryCustom(
          'transactions',
          'id = ?',
          [newTxId],
          columns: ['status', 'ussdReply'],
          limit: 1,
        );
        if (fallbackResult.isNotEmpty) {
          final fallbackStatus = fallbackResult.first['status']?.toString() ??
              TransactionStatuses.error;
          final fallbackReply =
              fallbackResult.first['ussdReply']?.toString() ?? '';
          response[0] = fallbackReply;
          response[1] = fallbackStatus;
          if (fallbackStatus == TransactionStatuses.successfulPending ||
              fallbackStatus == TransactionStatuses.doneConfirmed) {
            await _sqliteService.reconcileSafaricomTransaction(
              transactionId: id,
              targetStatus: fallbackStatus,
              message: fallbackReply,
            );
          }
        }
        // Kept when the dial returned this row itself (kept as Paused).
        if (newTxId != id) {
          await _sqliteService.deleteStuff(newTxId, 'transactions');
        }
        await _retryUnresolvedSafaricomMessages();
        final latestRetry = await _sqliteService.queryCustom(
          'transactions',
          'id = ?',
          [id],
          columns: ['status', 'ussdReply'],
          limit: 1,
        );
        if (latestRetry.isNotEmpty &&
            (latestRetry.first['status'] ==
                    TransactionStatuses.successfulPending ||
                latestRetry.first['status'] ==
                    TransactionStatuses.doneConfirmed)) {
          response[0] = latestRetry.first['ussdReply']?.toString() ?? '';
          response[1] = latestRetry.first['status'];
        }
      }
    } else {
      if (offerResumeClaimed &&
          (pausedOfferId == null ||
              !await _markPausedOfferLocalExecutionStarted(
                id,
                pausedOfferId,
                pausedOfferResumeClaim,
              ))) {
        return;
      }
      final claim = await _sqliteService.claimTransactionRetryWithReason(id);
      if (claim['claimed'] != 1) {
        debugPrint('Skipping retry for transaction $id before dispatch: '
            '${claim['reason']}.');
        return;
      }
      if (await _sqliteService.beginTransactionRetryDispatch(id) != 1) {
        await _sqliteService.releaseUndispatchedTransactionRetryClaim(id);
        debugPrint('Retry dispatch blocked for transaction $id: state or '
            'Safaricom evidence changed after the claim.');
        return;
      }
      response = await _dialPlainCode(
        _phoneService,
        ussdCode,
        simSubId,
        transaction.amount,
      );
      response[1] = await transactionStatus(
        response,
        dialedNumber: getNumberFromCode(ussdCode),
      );
    }

    // BSAT was paused while this retry waited to dial: nothing was dialed.
    if (PhoneService.isPausedResult(response)) {
      await _keepRetryAsBsatPaused(id);
      return;
    }

    final stateAfterDispatch = await _sqliteService.queryCustom(
      'transactions',
      'id = ?',
      [id],
      columns: ['status', 'ussdReply'],
      limit: 1,
    );
    final latestRetryStatus =
        stateAfterDispatch.firstOrNull?['status']?.toString();
    final safaricomOutcomeArrived =
        latestRetryStatus == TransactionStatuses.successfulPending ||
            latestRetryStatus == TransactionStatuses.doneConfirmed;
    if (safaricomOutcomeArrived) {
      response[1] = latestRetryStatus;
      response[0] = stateAfterDispatch.first['ussdReply']?.toString() ?? '';
    }

    if (response[1] == TransactionStatuses.done ||
        response[1] == TransactionStatuses.advancedUssd) {
      if (isUsingToken) {
        await _paymentOps.deductSingleToken();
      }
    }

    if (response[1] == TransactionStatuses.secondAttempt &&
        !safaricomOutcomeArrived) {
      String bsatMessage = "(Number Altered by BSAT): ";
      canRetry = 20;
      if (kDebugMode) {
        debugPrint("second attempt");

        debugPrint(
          'ALT DEBUG 1: secondAttempt reached '
          'transactionId=$id, canRetry=$canRetry',
        );
      }
      Client? dbClient = await ClientService().getClientByPhone('0$number');
      if (dbClient != null &&
          dbClient.alternativePhoneNumber != null &&
          dbClient.alternativePhoneNumber!.trim().isNotEmpty) {
        int altNumber = extract9DigitNumber(dbClient.alternativePhoneNumber!);
        if (!transaction.initialMessage.contains(bsatMessage)) {
          String altMessage = replaceNumberInMessage(
            "0$number",
            dbClient.alternativePhoneNumber ?? "",
            transaction.initialMessage,
            bsatMessage,
          );
          if (altNumber != number && altNumber > 0) {
            int? newTransactionId =
                await makeTransactionGivenSmsBody(altMessage);
            if (kDebugMode) {
              debugPrint("new transaction id: $newTransactionId");
            }
            if (newTransactionId != null) {
              await purgeAndMerge(newTransactionId, id);
              // get transactionstatus of transactionId
              List<Map<String, dynamic>> txs =
                  (await _sqliteService.queryCustom(
                'transactions',
                'id = ?',
                [id],
                limit: 1,
              ));

              if (kDebugMode) {
                debugPrint(txs.toString());
              }
              if (txs.isNotEmpty) {
                if (txs.first['status'] != TransactionStatuses.secondAttempt) {
                  return;
                }
              }
            }
          }
        }
      }
    }

    canRetry = canRetry + 2;

    //print("Response: $response, canRetry: $canRetry");

    final updateFirstFailedTimeStamp =
        response[1] == TransactionStatuses.secondAttempt;
    final retryReply = response.isNotEmpty ? response[0]?.toString() ?? '' : '';
    final retryStatus = response.length > 1
        ? response[1]?.toString() ?? TransactionStatuses.error
        : TransactionStatuses.error;
    final retryCompletion = await _sqliteService.completeTransactionRetry(
      transactionId: id,
      resultStatus: retryStatus,
      reply: transactionReplyOrFallback(retryReply, retryStatus),
      ambiguousOutcome: isAmbiguousTransactionOutcome(
        status: retryStatus,
        reply: retryReply,
      ),
      fields: {
        'ussdDialed': ussdCode,
        'date': getNormalDate(DateTime.now()),
        'time': getNormalTime(DateTime.now()),
        'canRetry': canRetry,
        'initialMessage': transaction.initialMessage,
        if (updateFirstFailedTimeStamp)
          'firstFailedTimeStamp': firstFailedTimeStamp,
      },
    );
    if (retryCompletion?['updated'] != true) {
      debugPrint(
        'Retry result for transaction $id was not persisted because newer '
        'state already exists.',
      );
      return;
    }
    response[1] = retryCompletion?['status'] ?? retryStatus;
    if (updateFirstFailedTimeStamp) {
      debugPrint('[ALT FIX] transaction=$id');
      debugPrint('[ALT FIX] status=${response[1]}');
      debugPrint('[ALT FIX] firstFailedTimeStamp=$firstFailedTimeStamp');
    }
    if (isFinalSaleStatus(response[1]?.toString()) &&
        forwardingJobId != null &&
        forwardingJobId.isNotEmpty &&
        forwardingSenderDeviceName != null &&
        forwardingSenderDeviceName.isNotEmpty) {
      debugPrint(
        'FORWARDED_SMS RETRY CONFIRMED: '
        'jobId=$forwardingJobId, '
        'senderDevice=$forwardingSenderDeviceName',
      );

      await _sendForwardingConfirmation(
        forwardingJobId: forwardingJobId,
        recipientDeviceName: forwardingSenderDeviceName,
        transactionId: id.toString(),
        resultStatus: response[1].toString(),
      );
    }
    if (response[1] == TransactionStatuses.hasOkoa &&
        forwardingJobId != null &&
        forwardingJobId.isNotEmpty &&
        forwardingSenderDeviceName != null &&
        forwardingSenderDeviceName.isNotEmpty) {
      await _sendForwardingConfirmation(
        forwardingJobId: forwardingJobId,
        recipientDeviceName: forwardingSenderDeviceName,
        transactionId: id.toString(),
        resultStatus: TransactionStatuses.hasOkoa,
      );
    }
    if (response[1] == TransactionStatuses.secondAttempt &&
        await _shouldReportForwardedSecondAttempt(
          forwardingJobId: forwardingJobId,
          forwardingSenderDeviceName: forwardingSenderDeviceName,
          amount: transaction.amount,
        )) {
      // The origin device replies to the customer and waits for a top-up.
      await _sendForwardingConfirmation(
        forwardingJobId: forwardingJobId!,
        recipientDeviceName: forwardingSenderDeviceName!,
        transactionId: transaction.transactionId,
        resultStatus: TransactionStatuses.secondAttempt,
      );
      return;
    }
    if (response[1] == TransactionStatuses.error ||
        (canRetry < retryTimes &&
            response[1] == TransactionStatuses.secondAttempt)) {
      return;
    }

    amount = amount > 0
        ? amount
        : (await _sqliteService.queryCustom(
              'transactions',
              'id = ?',
              [id],
              columns: ['amount'],
            ))
                .first['amount'] ??
            '';

    number = number < 100000000
        ? extract9DigitNumber(transaction.initialMessage)
        : number;
    debugPrint(getName(transaction.initialMessage));
    debugPrint(amount.toString());
    debugPrint(number.toString());

    await processReply(
      number,
      response[1],
      getName(transaction.initialMessage).split(' ')[0],
      getName(transaction.initialMessage).trim().split(RegExp(r'\s+')).length >
              1
          ? getName(transaction.initialMessage).trim().split(RegExp(r'\s+'))[1]
          : '',
      amount,
      transactionKey: transaction.transactionId,
    );
  }

  Future<List<dynamic>>
      get0USSDToDial1Sim2CanRetry3DoesExist4IsAdvanced5IsActive(
    int amount,
    int number,
    int fromId,
  ) async {
    String rawUSSD = "";
    String ussdToDial = "";
    int sim = -1;
    bool canRetry = false;
    bool doesExist = false;
    bool isAdvanced = false;
    bool enabled = true;

    final matchingOffer = await _findMatchingUssdCode(amount, fromId);
    final List<Map<String, dynamic>> ussdCodes =
        matchingOffer == null ? [] : [matchingOffer];

    debugPrint(
      'USSD DEBUG: Looking for ussdCodes amount=$amount, fromId=$fromId',
    );

    debugPrint(
      'USSD DEBUG: Matching ussdCodes: $ussdCodes',
    );

    if (ussdCodes.isNotEmpty) {
      doesExist = true;
      rawUSSD = await selectBongaUssdCode(ussdCodes.first['id']);
      sim = ussdCodes.first['dialSim'];
      ussdToDial = rawUSSD.replaceAll(RegExp(r'n'), '0$number');
      canRetry = ussdCodes.first['canRetry'] == 1;
      isAdvanced = (ussdCodes.first['isAdvanced'] != null)
          ? ussdCodes.first['isAdvanced'] == 1
          : false;
      enabled = (ussdCodes.first['enabled'] == null ||
          ussdCodes.first['enabled'] == 1);
    }

    if (sim < 0) {
      final dialSims = await _phoneService.getAllDialSims();
      sim = dialSims.isNotEmpty ? dialSims.first : -1;
    }

    return [
      ussdToDial,
      sim,
      canRetry,
      doesExist,
      isAdvanced,
      enabled,
    ];
  }

  Future<Map<String, dynamic>?> _findMatchingUssdCode(
    int amount,
    int fromId,
  ) async {
    final ussdCodes = await _sqliteService.queryCustom(
      'ussdCodes',
      'amount = ? AND (fromSim = ? OR fromSim < 0)',
      [amount, fromId],
      limit: 1,
    );
    return ussdCodes.firstOrNull;
  }

  Future<int?> _resolveOfferIdByCode(int amount, String code) async {
    final rawCode = getCodeFromUssd(code);
    if (rawCode.isEmpty) return null;
    final rows = await _sqliteService.rawQueryInput(
      '''
      SELECT u.id AS id
      FROM ussdCodes u
      JOIN ussdCodeVariants v ON v.ussdCodeId = u.id
      WHERE u.amount = ? AND v.code = ?
      ORDER BY u.id
      LIMIT 1
      ''',
      [amount, rawCode],
    );
    return int.tryParse(rows.firstOrNull?['id']?.toString() ?? '');
  }

  Future<bool> _isOfferWindowOpen({
    int? offerId,
    int? variantId,
    int? amount,
    int? fromSim,
    DateTime? now,
  }) async {
    if (offerId == null && variantId != null) {
      final variantRows = await _sqliteService.queryCustom(
        'ussdCodeVariants',
        'id = ?',
        [variantId],
        columns: ['ussdCodeId'],
        limit: 1,
      );
      offerId = int.tryParse(
          variantRows.firstOrNull?['ussdCodeId']?.toString() ?? '');
    }
    Map<String, dynamic>? offer;
    if (offerId != null) {
      final rows = await _sqliteService.queryCustom(
        'ussdCodes',
        'id = ?',
        [offerId],
        limit: 1,
      );
      offer = rows.firstOrNull;
    } else if (amount != null) {
      if (fromSim == null || fromSim < 0) {
        final rows = await _sqliteService.queryCustom(
          'ussdCodes',
          'amount = ?',
          [amount],
          limit: 1,
        );
        offer = rows.firstOrNull;
      } else {
        offer = await _findMatchingUssdCode(amount, fromSim);
      }
    }
    if (offer == null) return true; // Preserve legacy transactions.
    final id = int.tryParse(offer['id']?.toString() ?? '');
    if (id == null) return true;

    if (variantId != null) {
      final rows = await _sqliteService.queryCustom(
        'ussdCodeVariants',
        'id = ? AND ussdCodeId = ?',
        [variantId, id],
        limit: 1,
      );
      if (rows.isEmpty) return false;
      return isOfferWindowOpen(rows, now: now);
    }

    final variants = await _sqliteService.queryCustom(
      'ussdCodeVariants',
      'ussdCodeId = ?',
      [id],
    );
    if (variants.isNotEmpty) return isOfferWindowOpen(variants, now: now);

    // Some pre-variant databases kept a single window on the offer row.
    return isOfferWindowOpen([
      {
        'startTime': offer['startTime'],
        'endTime': offer['endTime'],
      },
    ], now: now);
  }

  Future<void> resumePausedTransactionsForOffer(int offerId) async {
    final transactions = await _sqliteService.queryCustom(
      'transactions',
      'status = ? AND targetOfferId = ?',
      [TransactionStatuses.paused, offerId],
      orderBy: 'timeStamp ASC',
    );
    for (final transaction in transactions) {
      final id = int.tryParse(transaction['id']?.toString() ?? '');
      if (id != null) await _resumePausedOfferTransaction(id);
    }
  }

  Future<void> _resumeEligiblePausedOfferTransactions() async {
    final transactions = await _sqliteService.queryCustom(
      'transactions',
      'status = ? AND targetOfferId IS NOT NULL',
      [TransactionStatuses.paused],
      orderBy: 'timeStamp ASC',
    );
    for (final transaction in transactions) {
      final id = int.tryParse(transaction['id']?.toString() ?? '');
      final offerId =
          int.tryParse(transaction['targetOfferId']?.toString() ?? '');
      if (id == null || offerId == null) continue;
      await _resumePausedOfferTransaction(id, expectedOfferId: offerId);
    }
  }

  Future<void> _resumePausedOfferTransaction(
    int transactionId, {
    int? expectedOfferId,
  }) async {
    if (!_activePausedOfferResumes.add(transactionId)) return;
    try {
      await _resumeClaimedPausedOfferTransaction(
        transactionId,
        expectedOfferId: expectedOfferId,
      );
    } finally {
      _activePausedOfferResumes.remove(transactionId);
    }
  }

  Future<void> _resumeClaimedPausedOfferTransaction(
    int transactionId, {
    int? expectedOfferId,
  }) async {
    final rows = await _sqliteService.queryCustom(
      'transactions',
      'id = ? AND status = ?',
      [transactionId, TransactionStatuses.paused],
      limit: 1,
    );
    if (rows.isEmpty) return;
    final transaction = rows.first;
    final offerId =
        int.tryParse(transaction['targetOfferId']?.toString() ?? '');
    if (offerId == null ||
        (expectedOfferId != null && offerId != expectedOfferId)) {
      return;
    }

    final offerRows = await _sqliteService.queryCustom(
      'ussdCodes',
      'id = ? AND enabled = 1',
      [offerId],
      limit: 1,
    );
    if (offerRows.isEmpty) return;

    if (!await _isOfferWindowOpen(offerId: offerId)) return;

    final currentReply = transaction['ussdReply']?.toString() ?? '';
    if (currentReply == _pausedForwardingReply) return;
    if (currentReply == _pausedOfferLocalExecutionClaim) return;

    final now = DateTime.now().millisecondsSinceEpoch;
    if (currentReply.startsWith(_pausedOfferResumeClaimPrefix)) {
      final claimedAt = int.tryParse(
        currentReply.substring(_pausedOfferResumeClaimPrefix.length),
      );
      if (claimedAt == null ||
          now - claimedAt < _pausedOfferResumeClaimLease.inMilliseconds) {
        return;
      }
    }
    final claimReply = '$_pausedOfferResumeClaimPrefix$now';
    final where = transaction['ussdReply'] == null
        ? 'id = ? AND status = ? AND targetOfferId = ? AND ussdReply IS NULL'
        : 'id = ? AND status = ? AND targetOfferId = ? AND ussdReply = ?';
    final whereArgs = transaction['ussdReply'] == null
        ? <Object?>[
            transactionId,
            TransactionStatuses.paused,
            offerId,
          ]
        : <Object?>[
            transactionId,
            TransactionStatuses.paused,
            offerId,
            currentReply,
          ];
    final claimed = await _sqliteService.updateStuff(
      {'ussdReply': claimReply},
      where,
      whereArgs,
      'transactions',
    );
    if (claimed != 1) return;

    final amount = int.tryParse(transaction['amount']?.toString() ?? '') ?? 0;
    final forwardingJobId =
        transaction['forwardingJobId']?.toString().trim() ?? '';
    // Not a job a paired phone sent here (that one is dialed here): a
    // payment this phone got, forwarded before or not, goes to its paired
    // phone again, never dialed here.
    if (!_isJobFromPairedPhone(transaction) &&
        (forwardingJobId.isNotEmpty ||
            await _hasPairedDeviceRouteForAmount(amount))) {
      final initialMessage = transaction['initialMessage']?.toString() ?? '';
      final forwardingResult = await forwardIfNeeded(
        amount,
        initialMessage.length > 160
            ? initialMessage.substring(0, 160)
            : initialMessage,
        initialMessage,
        transaction['transactionId']?.toString() ?? '',
        int.tryParse(transaction['number']?.toString() ?? '') ?? 0,
        transaction['source']?.toString() ?? '',
        true,
        txId: transactionId,
        forwardingRecipientDeviceName:
            transaction['forwardingRecipientDeviceName']?.toString(),
        parentTransactionId:
            int.tryParse(transaction['parentTransactionId']?.toString() ?? ''),
        pairedDeviceOnly: true,
      );
      if (forwardingResult.state ==
          ForwardingAttemptState.forwardedSuccessfully) {
        return;
      }

      if (forwardingResult.state ==
              ForwardingAttemptState.configuredButUnavailable ||
          forwardingResult.state ==
              ForwardingAttemptState.configuredButPaused) {
        await _persistUnavailableForwardingTransaction(
          transactionId: transactionId,
          initialMessage: transaction['initialMessage']?.toString() ?? '',
          transactionCode: transaction['transactionId']?.toString() ?? '',
          number: int.tryParse(transaction['number']?.toString() ?? '') ?? 0,
          amount: amount,
          source: transaction['source']?.toString() ?? '',
          parentTransactionId: int.tryParse(
              transaction['parentTransactionId']?.toString() ?? ''),
          destinationPaused: forwardingResult.state ==
              ForwardingAttemptState.configuredButPaused,
        );
        return;
      }

      await _sqliteService.updateStuff(
        {'ussdReply': currentReply},
        'id = ? AND status = ? AND ussdReply = ?',
        [transactionId, TransactionStatuses.paused, claimReply],
        'transactions',
      );
      return;
    }

    await redoTransaction(
      transactionId,
      transaction['ussdDialed']?.toString() ?? '',
      int.tryParse(transaction['simSubId']?.toString() ?? '') ?? -1,
      int.tryParse(transaction['canRetry']?.toString() ?? '') ?? 0,
      claimReply,
      offerResumeClaimed: true,
      skipForwardingCheck: true,
    );
  }

  Future<bool> _markPausedOfferLocalExecutionStarted(
    int transactionId,
    int offerId,
    String claimReply,
  ) async {
    final offerRows = await _sqliteService.queryCustom(
      'ussdCodes',
      'id = ? AND enabled = 1',
      [offerId],
      limit: 1,
    );
    if (offerRows.isEmpty) {
      await _sqliteService.updateStuff(
        {'ussdReply': 'Offer paused. Please check/retry.'},
        'id = ? AND status = ? AND targetOfferId = ? AND ussdReply = ?',
        [
          transactionId,
          TransactionStatuses.paused,
          offerId,
          claimReply,
        ],
        'transactions',
      );
      return false;
    }
    return await _sqliteService.updateStuff(
          {'ussdReply': _pausedOfferLocalExecutionClaim},
          'id = ? AND status = ? AND targetOfferId = ? AND ussdReply = ?',
          [
            transactionId,
            TransactionStatuses.paused,
            offerId,
            claimReply,
          ],
          'transactions',
        ) ==
        1;
  }

  /// A job another phone forwarded here: it names its sender, and no
  /// recipient (a job this phone forwarded names the phone it went to).
  static bool _isJobFromPairedPhone(Map<String, dynamic> row) {
    String text(String key) => row[key]?.toString().trim() ?? '';
    return text('forwardingJobId').isNotEmpty &&
        text('forwardingSenderDeviceName').isNotEmpty &&
        text('forwardingRecipientDeviceName').isEmpty;
  }

  Future<bool> _hasPairedDeviceRouteForAmount(int amount) async {
    final devices = await _sqliteService.queryAll('forwardingDevices');
    for (final device in devices) {
      final amounts =
          (device['amounts_to_forward']?.toString() ?? '').replaceAll(
        RegExp(r'[\[\]"]'),
        '',
      );
      if (amounts.split(',').any((value) => value.trim() == '$amount')) {
        return true;
      }
    }
    return false;
  }

  int getNumberFromCode(String code) {
    RegExp amountRegex = RegExp(r'\d{10}');
    RegExpMatch? amountMatch = amountRegex.firstMatch(code);
    return amountMatch?.group(0) != null
        ? double.parse(amountMatch!.group(0)!).truncate()
        : 0;
  }

  Future<bool> changeBlackListStatus(int number) async {
    if (await _sqliteService.getCount('blacklist',
            args: [number], appendQuery: 'WHERE number = ?') >
        0) {
      await _sqliteService.deleteWhere('blacklist', 'number = ?', [number]);
      return false;
    }
    await _sqliteService.insertStuff({'number': number}, 'blacklist');
    return true;
  }

  Future<void> checkSkipped() async {
    // print("Checking skipped transactions");

    int lastCheckSkippedTime =
        await _sharedPreferencesService.getLastCheckSkippedTime() ?? 0;
    //
    if (lastCheckSkippedTime == 0) {
      // print("No last check skipped time found. Returning.");
      await _sharedPreferencesService.setLastCheckSkippedTime(
        DateTime.now().millisecondsSinceEpoch,
      );
      return;
    }

    List<SmsMessage> smss = await getAllSince(
        DateTime.now().millisecondsSinceEpoch + 24 * 60 * 60 * 1000);

    List<Map<String, dynamic>> rawStuff = await _sqliteService.queryCustom(
      'transactions',
      'timeStamp > ? AND status = ?',
      [lastCheckSkippedTime, TransactionStatuses.error],
      columns: ['number'],
    );

    Set errorNumbers = rawStuff.toSet();

    for (var sms in smss) {
      int number = extract9DigitNumber(sms.body ?? "");
      if (errorNumbers.contains(number)) {
        onMessageReceive(sms);
      }
    }

    await _sharedPreferencesService.setLastCheckSkippedTime(
      DateTime.now().millisecondsSinceEpoch,
    );
  }

  Future<int?> dontProcess(
    String initialMessage,
    String transactionId,
    int number,
    String ussdDialed,
    int amount,
    int simSubId, {
    String? reply,
    String? status,
    String? source,
    bool? canRetry,
    int? id,
    String? forwardingJobId,
    String? forwardingSenderDeviceName,
    String? forwardingRecipientDeviceName,
    String? forwardingTransport,
    int? parentTransactionId,
    bool awaitingTopUp = false,
    int? requiredTopUp,
    int? targetAmount,
    int? targetOfferId,
  }) async {
    List<Map<String, dynamic>> transactions = await _sqliteService.queryCustom(
      'transactions',
      'id = ?',
      [id ?? -1],
    );

    // Replacing a row keeps its job transport only together with its job ID.
    if (forwardingTransport == null &&
        transactions.isNotEmpty &&
        forwardingJobId != null &&
        forwardingJobId.isNotEmpty &&
        transactions.first['forwardingJobId']?.toString() == forwardingJobId) {
      forwardingTransport =
          transactions.first['forwardingTransport']?.toString();
    }

    if (transactions.isNotEmpty && id != null) {
      await _sqliteService.deleteStuff(id, 'transactions');
    }

    final insertedId = await _sqliteService.insertStuff(
      {
        'id': id,
        'initialMessage': initialMessage,
        'transactionId': transactionId,
        'forwardingJobId': forwardingJobId,
        'forwardingSenderDeviceName': forwardingSenderDeviceName,
        'forwardingRecipientDeviceName': forwardingRecipientDeviceName,
        if (forwardingTransport != null)
          'forwardingTransport': forwardingTransport,
        'parentTransactionId': parentTransactionId,
        'awaitingTopUp': awaitingTopUp ? 1 : 0,
        'requiredTopUp': requiredTopUp,
        'targetAmount': targetAmount,
        'targetOfferId': targetOfferId,
        'number': number,
        'date': getNormalDate(DateTime.now()),
        'time': getNormalTime(DateTime.now()),
        'ussdDialed': ussdDialed,
        'ussdReply': reply ??
            'Error processing. Your subscription has expired. Please recharge and retry.',
        'amount': amount,
        'smsDate': getNormalDate(
          DateTime.now(),
        ),
        'smsTime': getNormalTime(
          DateTime.now(),
        ),
        'status': status ?? TransactionStatuses.error,
        'simSubId': simSubId,
        'source': source ?? 'bingwa',
        'timeStamp': DateTime.now().millisecondsSinceEpoch,
        'canRetry': canRetry ?? false ? 1 : 0,
      },
      'transactions',
    );

    // Early terminal paths bypass the normal post-USSD result handling.
    if (forwardingJobId != null &&
        forwardingJobId.isNotEmpty &&
        forwardingSenderDeviceName != null &&
        forwardingSenderDeviceName.isNotEmpty &&
        (status == TransactionStatuses.unavailableOffer ||
            status == TransactionStatuses.hasOkoa ||
            // A held repeat purchase: Phone A asks the customer for the fee.
            (status == TransactionStatuses.secondAttempt &&
                awaitingTopUp &&
                requiredTopUp != null) ||
            isFinalSaleStatus(status))) {
      await _sendForwardingConfirmation(
        forwardingJobId: forwardingJobId,
        recipientDeviceName: forwardingSenderDeviceName,
        transactionId: transactionId,
        resultStatus: status ?? TransactionStatuses.doneConfirmed,
        requiredTopUp: requiredTopUp,
        targetAmount: targetAmount,
      );
    }
    return insertedId;
  }

  /// Whether a purchase may be dialed: an active subscription, a delivery
  /// token (spent by the caller if the dial goes through), or a successful
  /// auto-renewal.
  Future<({bool allowed, bool usingToken})> _purchaseAllowance() async {
    if (await _paymentOps.hasActiveSubscription()) {
      return (allowed: true, usingToken: false);
    }
    if ((await _sharedPreferencesService.getDeliveryTokens() ?? 0) > 0) {
      return (allowed: true, usingToken: true);
    }
    if (await _sharedPreferencesService.getAutoRenew() ?? false) {
      final reply = await _paymentOps.autoRenewSubscription();
      return (allowed: reply[1] == TransactionStatuses.done, usingToken: false);
    }
    return (allowed: false, usingToken: false);
  }

  /// Keeps a forwarded payment this phone may not run, with the customer's
  /// name, number and amount, so the owner can see it and retry it after
  /// subscribing.
  Future<int?> recordForwardedSmsWithoutSubscription(
    String body, {
    String? forwardingJobId,
    String? forwardingSenderDeviceName,
  }) {
    final code = getMpesaCode(body);
    final name = getName(body).trim();
    return dontProcess(
      body,
      code.isEmpty ? '00' : code,
      extract9DigitNumber(body),
      '',
      getAmount(body),
      -1,
      reply: 'You received a forwarded message but it seems you are not '
          'subscribed to the Online tier. Please subscribe to Online to '
          'process forwarded messages.',
      status: TransactionStatuses.paused,
      source: name.isEmpty ? null : name,
      forwardingJobId: forwardingJobId,
      forwardingSenderDeviceName: forwardingSenderDeviceName,
    );
  }

  Future<void> _checkDelayedAlternativeForwards() async {
    final pending = await _sqliteService.queryCustom(
      'transactions',
      'status IN (?, ?)',
      [
        TransactionStatuses.secondAttempt,
        TransactionStatuses.alternativeDeliveryPending,
      ],
      columns: [
        'id',
        'status',
        'amount',
        'number',
        'simSubId',
        'initialMessage',
        'firstFailedTimeStamp',
        'forwardingJobId',
        'forwardingSenderDeviceName',
        'forwardingRecipientDeviceName',
        'alternativeRequestSenderDeviceName',
        'alternativeExecuteAt',
        'alternativeRequestCode',
        'alternativeRequestIsAdvanced',
        'alternativeDeliveryNextAttemptAt',
      ],
      orderBy: 'COALESCE(firstFailedTimeStamp, timeStamp) ASC, id ASC',
    );

    for (final tx in pending) {
      if (tx['status'] == TransactionStatuses.alternativeDeliveryPending) {
        final target = tx['forwardingRecipientDeviceName']?.toString() ?? '';
        if (target.isNotEmpty) {
          await dispatchNextAlternativeDelivery(target);
        }
        continue;
      }

      debugPrint(
        '[ALT DEBUG] found secondAttempt transaction=${tx['id']}',
      );
      final failedAt =
          int.tryParse(tx['firstFailedTimeStamp']?.toString() ?? '');
      debugPrint('[ALT DEBUG] failedAt=$failedAt');
      if (failedAt == null) continue;

      final codeRows = await _sqliteService.queryCustom(
        'ussdCodes',
        'amount = ?',
        [tx['amount']],
        limit: 1,
      );
      if (codeRows.isEmpty) continue;
      final variant = await _getActiveVariantWithLegacyFallback(
        codeRows.first['id'] ?? -1,
      );
      if (!await _isOfferWindowOpen(
        offerId: int.tryParse(codeRows.first['id']?.toString() ?? ''),
      )) {
        continue;
      }
      final altCode = variant?['alternativeUssdCode']?.toString();
      final target = variant?['runAltOn']?.toString();
      final delaySeconds = readAlternativeDelaySeconds(
        variant?['altDelaySeconds'],
        variant?['altDelayMinutes'],
      );
      if (altCode == null || altCode.trim().isEmpty) continue;
      final executeAt = int.tryParse(
            tx['alternativeExecuteAt']?.toString() ?? '',
          ) ??
          alternativeDelayDeadlineMs(failedAt, delaySeconds);
      if (tx['alternativeExecuteAt'] == null) {
        await _sqliteService.updateStuff(
          {'alternativeExecuteAt': executeAt},
          'id = ?',
          [tx['id']],
          'transactions',
        );
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      final due = now >= executeAt;
      debugPrint(
        '[ALT DEBUG] altDelaySeconds=$delaySeconds',
      );
      debugPrint('[ALT DEBUG] executeAt=$executeAt');
      debugPrint('[ALT DEBUG] now=$now');
      debugPrint('[ALT DEBUG] due=$due');

      if (!due) continue;

      final number = int.tryParse(tx['number']?.toString() ?? '') ?? 0;
      final transactionId = int.tryParse(tx['id'].toString());
      if (number <= 0 || transactionId == null) continue;
      final processedCode = replaceNWithNumber(altCode, number);
      final isAdvanced = (variant?['altIsAdvanced'] ?? 0) == 1;
      debugPrint(
        '[ALT DEBUG] executing alternative for transaction=$transactionId',
      );
      debugPrint('[ALT DEBUG] alternativeCode=$altCode');
      debugPrint(
        '[ALT DEBUG] altIsAdvanced=${variant?['altIsAdvanced'] ?? 0}',
      );

      if (target == null || target.trim().isEmpty) {
        // Left in its state, so it runs once there is a subscription.
        final allowance = await _purchaseAllowance();
        if (!allowance.allowed) continue;
        // Paused: left as Second Attempt, and run after Resume.
        if (await _sharedPreferencesService.isBsatPaused()) continue;
        // Leave the retryable state before dialing to avoid duplicate runs.
        final alternativeClaimed = await _sqliteService.updateStuff(
          {
            'status': TransactionStatuses.alternativeExecuting,
            'alternativeExecuteAt': -1,
          },
          'id = ? AND status = ?',
          [transactionId, TransactionStatuses.secondAttempt],
          'transactions',
        );
        if (alternativeClaimed != 1) continue;
        final simSubId = int.tryParse(tx['simSubId']?.toString() ?? '') ?? -1;
        final signature = isAdvanced
            ? await _sqliteService.codeSignatureFor(
                variant?['ussdCodeId'] ?? codeRows.first['id'] ?? -1,
                processedCode,
              )
            : null;
        final currentAlternativeRows = await _sqliteService.queryCustom(
          'transactions',
          'id = ? AND status = ?',
          [transactionId, TransactionStatuses.alternativeExecuting],
          columns: ['id'],
          limit: 1,
        );
        if (currentAlternativeRows.isEmpty) continue;
        final List<dynamic> altResponse = isAdvanced
            ? await PhoneService().makeAdvancedRequest(
                processedCode,
                simSubId,
                codeSignature: signature,
                stopIfPaused: true,
              )
            : await PhoneService()
                .makeMyRequest(processedCode, simSubId, stopIfPaused: true);
        // Paused while it waited to dial: back to Second Attempt, due at
        // once, so it runs after Resume.
        if (PhoneService.isPausedResult(altResponse)) {
          await _sqliteService.updateStuff(
            {
              'status': TransactionStatuses.secondAttempt,
              'alternativeExecuteAt': DateTime.now().millisecondsSinceEpoch,
            },
            'id = ? AND status = ?',
            [transactionId, TransactionStatuses.alternativeExecuting],
            'transactions',
          );
          continue;
        }
        final executionStatus = altResponse.length > 1
            ? altResponse[1]?.toString()
            : TransactionStatuses.error;
        if (allowance.usingToken &&
            (executionStatus == TransactionStatuses.done ||
                executionStatus == TransactionStatuses.advancedUssd)) {
          await _paymentOps.deductSingleToken();
        }
        final classifiedStatus = await transactionStatus(
          altResponse,
          dialedNumber: getNumberFromCode(processedCode),
        );
        if (classifiedStatus == TransactionStatuses.hasOkoa) {
          altResponse[1] = TransactionStatuses.hasOkoa;
        } else if (executionStatus == 'alternative-failed' ||
            executionStatus == TransactionStatuses.error ||
            executionStatus == TransactionStatuses.secondAttempt) {
          altResponse[1] = TransactionStatuses.alternativeFailed;
        } else {
          altResponse[1] = classifiedStatus;
          if (altResponse[1] == TransactionStatuses.error ||
              altResponse[1] == TransactionStatuses.secondAttempt) {
            altResponse[1] = TransactionStatuses.alternativeFailed;
          }
        }
        final latestRows = await _sqliteService.queryCustom(
          'transactions',
          'id = ?',
          [transactionId],
          columns: ['status', 'ussdReply'],
          limit: 1,
        );
        final latestStatus = latestRows.firstOrNull?['status']?.toString();
        final bool smsAlreadyConfirmed =
            latestStatus == TransactionStatuses.doneConfirmed;
        final bool smsAlreadyPending =
            latestStatus == TransactionStatuses.successfulPending;
        final bool smsAlreadyFailed =
            latestStatus == TransactionStatuses.alternativeFailed;
        final bool safaricomEvidenceAlreadyRecorded =
            smsAlreadyConfirmed || smsAlreadyPending;
        final finalAlternativeStatus =
            safaricomEvidenceAlreadyRecorded || smsAlreadyFailed
                ? latestStatus
                : altResponse[1];

        final alternativeUpdateRows = await _sqliteService.updateStuff(
          {
            'ussdDialed': processedCode,
            'ussdReply': safaricomEvidenceAlreadyRecorded || smsAlreadyFailed
                ? latestRows.first['ussdReply']?.toString() ?? ''
                : altResponse[0]?.toString() ?? '',
            'status': finalAlternativeStatus,
            'timeStamp': DateTime.now().millisecondsSinceEpoch,
          },
          'id = ? AND (status IS NULL OR status NOT IN (?, ?))',
          [
            transactionId,
            TransactionStatuses.doneConfirmed,
            TransactionStatuses.successfulPending,
          ],
          'transactions',
        );
        final transactionRows = await _sqliteService.queryCustom(
          'transactions',
          'id = ?',
          [transactionId],
          limit: 1,
        );
        final forwardingJobId =
            transactionRows.firstOrNull?['forwardingJobId']?.toString();
        final senderDevice = transactionRows
            .firstOrNull?['forwardingSenderDeviceName']
            ?.toString();
        final alternativeSucceeded =
            finalAlternativeStatus == TransactionStatuses.doneConfirmed;

        if (alternativeUpdateRows == 1 &&
            finalAlternativeStatus == TransactionStatuses.hasOkoa &&
            forwardingJobId != null &&
            forwardingJobId.isNotEmpty &&
            senderDevice != null &&
            senderDevice.isNotEmpty) {
          await _sendForwardingConfirmation(
            forwardingJobId: forwardingJobId,
            recipientDeviceName: senderDevice,
            transactionId: transactionId.toString(),
            resultStatus: TransactionStatuses.hasOkoa,
          );
        }

        if (alternativeUpdateRows == 1 &&
            alternativeSucceeded &&
            forwardingJobId != null &&
            forwardingJobId.isNotEmpty &&
            senderDevice != null &&
            senderDevice.isNotEmpty) {
          debugPrint(
            'LOCAL ALTERNATIVE CONFIRMED: '
            'transactionId=$transactionId, '
            'forwardingJobId=$forwardingJobId, '
            'status=$finalAlternativeStatus, '
            'sending confirmation to=$senderDevice',
          );

          await _sendForwardingConfirmation(
            forwardingJobId: forwardingJobId,
            recipientDeviceName: senderDevice,
            transactionId: transactionId.toString(),
          );
        }
        continue;
      }

      final alternativeTransport =
          await _resolveAlternativeTargetTransport(target);
      // Not queued for a destination that is unknown or whose transport
      // cannot be resolved; the row stays secondAttempt and is re-evaluated
      // later.
      if (alternativeTransport == null) {
        debugPrint(
          'ALT FORWARD DISPATCH: target=$target '
          'transport not available; not queued',
        );
        continue;
      }

      var remoteForwardingJobId = tx['forwardingJobId']?.toString() ?? '';
      final alternativeRequestSenderDeviceName =
          await forwardingDeviceName() ?? 'Unknown Device';
      final previousSenderDeviceName =
          tx['forwardingSenderDeviceName']?.toString() ?? '';

      if (remoteForwardingJobId.isEmpty) {
        if (previousSenderDeviceName.isNotEmpty) {
          debugPrint(
            'ALT FORWARD DISPATCH: transaction=$transactionId came from '
            '$previousSenderDeviceName but has no forwardingJobId; '
            'not generating a replacement ID',
          );
          continue;
        }

        // This node is originating the remote alternative job. Assign its
        // first job ID here and persist it before sending; never replace an
        // ID supplied by an upstream forwarding node.
        final createdJobId = ForwardingJobId.generate(
          mpesaCode: getMpesaCode(tx['initialMessage']?.toString() ?? ''),
        );
        await _sqliteService.updateStuff(
          {'forwardingJobId': createdJobId},
          'id = ? AND (forwardingJobId IS NULL OR forwardingJobId = ?)',
          [transactionId, ''],
          'transactions',
        );
        final storedJobRows = await _sqliteService.queryCustom(
          'transactions',
          'id = ?',
          [transactionId],
          columns: ['id', 'forwardingJobId'],
          limit: 1,
        );
        remoteForwardingJobId =
            storedJobRows.firstOrNull?['forwardingJobId']?.toString() ?? '';
        if (remoteForwardingJobId.isEmpty) {
          debugPrint(
            'ALT FORWARD DISPATCH: could not persist an originating '
            'forwardingJobId for transaction=$transactionId',
          );
          continue;
        }
        debugPrint(
          'ALT FORWARD JOB CREATED: '
          'localTransactionId=$transactionId, '
          'forwardingJobId=$remoteForwardingJobId',
        );
      }

      final persistedRows = await _sqliteService.updateStuff(
        {
          'status': TransactionStatuses.alternativeDeliveryPending,
          'forwardingJobId': remoteForwardingJobId,
          'forwardingRecipientDeviceName': target,
          // Retries use this transport; the target's preference is not
          // consulted again for this request.
          'forwardingTransport': alternativeTransport.name,
          'alternativeRequestSenderDeviceName':
              alternativeRequestSenderDeviceName,
          'alternativeQueueState': 'waiting',
          'alternativeRequestCode': processedCode,
          'alternativeRequestIsAdvanced': isAdvanced ? 1 : 0,
          'alternativeExecuteAt': -1,
          'alternativeDeliveryNextAttemptAt': null,
          'ussdReply': 'Alternative request queued for $target.',
        },
        'id = ? AND status = ?',
        [transactionId, TransactionStatuses.secondAttempt],
        'transactions',
      );
      if (persistedRows == 1) {
        debugPrint(
          'ALT_QUEUE: recipient=$target waiting=T$transactionId',
        );
        await dispatchNextAlternativeDelivery(target);
      }
    }
  }

  /// Transport for a new alternative request to [target]: its forwarding
  /// rule's preference; Online for an Online paired device without a rule;
  /// LAN for a trusted LAN pairing without either (no Online account
  /// needed). Null when the target is unknown or cannot be resolved.
  Future<ForwardingTransportKind?> _resolveAlternativeTargetTransport(
    String target,
  ) async {
    // A Phone C paired over LAN always gets alternatives over LAN: it arrives
    // at once, while Online depends on Phone C's Google push connection,
    // which can stall for tens of seconds (e.g. after a Wi-Fi change).
    try {
      final lookup = await LanPeerStore(_sqliteService).lookupDevice(target);
      if (lookup.state == LanPeerLookupState.trusted) {
        return ForwardingTransportKind.lan;
      }
    } catch (_) {}
    final forwardingRows = await _sqliteService.queryCustom(
      'forwardingDevices',
      'device_name = ?',
      [target],
    );
    if (forwardingRows.isNotEmpty) {
      return (await _forwardingTransportResolver.resolve(
              ForwardingDestination.fromDeviceRow(forwardingRows.first)))
          .selected;
    }
    final whitelistedRows = await _sqliteService.queryCustom(
      'whitelistedDevices',
      'device_name = ?',
      [target],
    );
    if (whitelistedRows.isNotEmpty) {
      final route = await _forwardingTransportResolver.resolve(
        ForwardingDestination.fromWhitelistedDeviceRow(whitelistedRows.first),
      );
      return route.selected;
    }
    return null;
  }

  Future<void> dispatchNextAlternativeDelivery(
    String recipientDeviceName,
  ) async {
    if (recipientDeviceName.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final active = await _sqliteService.claimNextAlternativeDelivery(
      recipientDeviceName: recipientDeviceName,
      now: now,
      nextAttemptAt: now + const Duration(seconds: 20).inMilliseconds,
    );
    if (active == null) {
      final activeRows = await _sqliteService.queryCustom(
        'transactions',
        'forwardingRecipientDeviceName = ? AND '
            'alternativeRequestCode IS NOT NULL AND '
            'alternativeQueueState = ? AND status IN (?, ?, ?)',
        [
          recipientDeviceName,
          'active',
          TransactionStatuses.alternativeDeliveryPending,
          TransactionStatuses.forwardedPending,
          TransactionStatuses.alternativeAmbiguous,
        ],
        columns: ['id'],
        orderBy: 'COALESCE(firstFailedTimeStamp, timeStamp) ASC, id ASC',
        limit: 1,
      );
      if (activeRows.isNotEmpty) {
        debugPrint(
          'ALT_QUEUE: recipient=$recipientDeviceName '
          'blocked by active=T${activeRows.first['id']}',
        );
      }
      return;
    }

    debugPrint(
      'ALT_QUEUE: recipient=$recipientDeviceName active=T${active['id']}',
    );
    debugPrint(
      'ALT_QUEUE: recipient=$recipientDeviceName '
      'dispatching T${active['id']}',
    );
    await _sendPendingAlternativeDelivery(active);
  }

  Future<void> _sendPendingAlternativeDelivery(
    Map<String, dynamic> tx,
  ) async {
    final transactionId = int.tryParse(tx['id']?.toString() ?? '');
    final jobId = tx['forwardingJobId']?.toString() ?? '';
    final target = tx['forwardingRecipientDeviceName']?.toString() ?? '';
    final code = tx['alternativeRequestCode']?.toString() ?? '';
    if (transactionId == null ||
        jobId.isEmpty ||
        target.isEmpty ||
        code.isEmpty) {
      debugPrint(
        'ALT DELIVERY PENDING: required persisted fields missing '
        'transaction=${tx['id']}, job=$jobId, target=$target',
      );
      return;
    }

    // Sent only over the request's persisted transport (Online or LAN);
    // anything else is never sent, and LAN never falls back to Online.
    final jobTransport = tx['forwardingTransport'];
    if (jobTransport != ForwardingTransportKind.online.name &&
        jobTransport != ForwardingTransportKind.lan.name) {
      debugPrint(
        'ALT DELIVERY PENDING: job=$jobId has no usable transport '
        '(${jobTransport ?? 'none'}); not sent',
      );
      return;
    }
    final sender = tx['alternativeRequestSenderDeviceName']?.toString() ??
        await forwardingDeviceName() ??
        'Unknown Device';
    debugPrint(
      'ALT DELIVERY SEND: job=$jobId, target=$target, '
      'transaction=$transactionId, transport=$jobTransport',
    );
    final body = {
      'title': 'BSAT Online Forwarding',
      'body': 'Forwarded alternative USSD request',
      'senderDeviceName': sender,
      'recipientDeviceName': target,
      'data': {
        'type': 'process_alt_request',
        'transactionId': transactionId.toString(),
        'forwardingJobId': jobId,
        'senderDeviceName': sender,
        'recipientDeviceName': target,
        'ussdCode': code,
        'isAdvanced':
            tx['alternativeRequestIsAdvanced'] == 1 ? 'true' : 'false',
        'smsMessage': tx['initialMessage']?.toString() ?? '',
        'body': 'Forwarded alternative USSD request',
        'title': 'Forwarded Code',
      },
    };
    // Over LAN, acceptance means the target's durable receipt arrived and
    // was processed; otherwise the claim's next attempt retries it.
    final result = jobTransport == ForwardingTransportKind.lan.name
        ? (await _lanForwardingTransport.submit(ForwardingSubmission(body)))
            .details
        : await BackendService().post('/api/fcm/send-secure', body: body);
    debugPrint(
      'ALT DELIVERY ${result['success'] == true ? 'ACCEPTED' : 'RETRY'}: '
      'job=$jobId, target=$target, '
      'awaiting C receipt; result=$result',
    );
  }

  Future<void> retryAll(bool isAutoRetrying) async {
    await settlePaidRepeatPurchases();
    await _recoverStaleAlternativeRequests();
    await _resumeReservedAlternativeRequests();
    await _recoverSuccessfulPendingAlternativeResults();
    await _retryPendingForwardedAlternativeResults();
    // A paused offer coming back on must not dial while BSAT is paused.
    if (!isAutoRetrying || !await _sharedPreferencesService.isBsatPaused()) {
      await _resumeEligiblePausedOfferTransactions();
    }

    // Alternative routing has its own delay and must not be blocked by normal
    // retry settings or the offer-change guard.
    await _checkDelayedAlternativeForwards();

    bool mightHaveChanged =
        await _sharedPreferencesService.getOffersMightHaveChanged() ?? false;

    // Paused: deliveries already handed to a paired phone (above) finish,
    // but nothing new is dialed by itself.
    if (isAutoRetrying &&
        (mightHaveChanged || await _sharedPreferencesService.isBsatPaused())) {
      return;
    }

    if (isAutoRetrying) {
      await _moveStalePendingTransactionsToRetry();
    }

    int retryTimes = await _sharedPreferencesService.getRetryMinutes() ?? 6;

    retryTimes *= 2;

    // A failed Bingwa (*180*) sale is retried by itself only when the user
    // turned that on, and only this long after its last attempt.
    final bingwaRetryEnabled =
        await _sharedPreferencesService.getBingwaAutoRetryEnabled();
    final bingwaRetryMinutes =
        await _sharedPreferencesService.getBingwaAutoRetryDelayMinutes();
    final bingwaRetryBefore = DateTime.now()
        .subtract(Duration(minutes: bingwaRetryMinutes))
        .millisecondsSinceEpoch;

    // print("Retrying. all: ${await _sqliteService.queryAll('transactions')}");

    final rawStuff = [
      ...await _sqliteService.getAutomaticRetryCandidates(
        isAutoRetrying: isAutoRetrying,
        retryLimit: retryTimes,
        today: getNormalDate(DateTime.now()),
      ),
      ...await _autoSwitchOfferChangedRetries(),
    ];

    //print('Retrying all: ${rawStuff.length}');

    // debugPrint('Retrying all transactions: ${rawStuff}');

    for (var stuff in rawStuff) {
      // A Bingwa (*180*) sale that failed is retried only by the user: one
      // that went through after all would be sold again, without commission.
      // Settings can let it retry by itself, a while after its last attempt.
      // Offer Changed stopped before buying anything, so it still retries.
      if (isAutoRetrying &&
          stuff['status'] != TransactionStatuses.offerChanged &&
          isBingwaCode(stuff['ussdDialed']?.toString())) {
        if (!bingwaRetryEnabled) continue;
        int at(String key) => int.tryParse(stuff[key]?.toString() ?? '') ?? 0;
        final lastAttempt = at('timeStamp') > at('retryStartedAt')
            ? at('timeStamp')
            : at('retryStartedAt');
        if (lastAttempt > bingwaRetryBefore) continue;
      }
      List<Map<String, dynamic>> codeMap = await _sqliteService.queryCustom(
        'ussdCodes',
        'amount = ?',
        [stuff['amount']],
        limit: 1,
      );

      CodeSignature? signature;
      if (codeMap.isNotEmpty) {
        signature = await _sqliteService.codeSignatureFor(
          codeMap.first['id'] ?? -1,
          stuff['ussdDialed']?.toString() ?? '',
        );

        Map<String, dynamic> code = codeMap.first;

        if (code.isNotEmpty) {
          if (code['enabled'] != 1) {
            continue;
          }
        }
      }

      debugPrint(' retrytimes $retryTimes, canRetry ${stuff['canRetry']}');
      await redoTransaction(
        stuff['id'],
        stuff['ussdDialed'],
        stuff['simSubId'],
        stuff['canRetry'] ?? 0,
        stuff["ussdReply"],
        codeSignature: signature,
      );
    }
  }

  static const _offerChangedMaxRetries = 6;

  /// Offer Changed transactions whose signature may switch to the package's
  /// new position. The signature stopped them before the last step, so nothing
  /// was bought, and the retry still buys only the recorded package.
  /// Retried [_offerChangedMaxRetries] times, whatever the retry setting.
  Future<List<Map<String, dynamic>>> _autoSwitchOfferChangedRetries() async {
    if (!(await _sharedPreferencesService.getCanAutoSwitch() ?? true)) {
      return [];
    }
    final candidates = await _sqliteService.getOfferChangedRetryCandidates(
      // Each retry adds 2 to canRetry.
      retryLimit: _offerChangedMaxRetries * 2,
      today: getNormalDate(DateTime.now()),
    );
    final retries = <Map<String, dynamic>>[];
    for (final row in candidates) {
      final dialed = row['ussdDialed']?.toString() ?? '';
      final offerId = int.tryParse(row['targetOfferId']?.toString() ?? '') ??
          await _resolveOfferIdByCode(
            int.tryParse(row['amount']?.toString() ?? '') ?? 0,
            dialed,
          );
      if (offerId == null) continue;
      final signature = await _sqliteService.codeSignatureFor(offerId, dialed);
      if (signature?.autoSwitch == true && signature?.isActive == true) {
        retries.add(row);
      }
    }
    return retries;
  }

  /// When the setting is on, a transaction Safaricom never answered is moved
  /// from Successful(Pending) to Error for the automatic retry. One last dialed
  /// over a day ago is left alone.
  Future<void> _moveStalePendingTransactionsToRetry() async {
    if (!await _sharedPreferencesService.getStalePendingRetryEnabled()) {
      return;
    }
    final minutes =
        await _sharedPreferencesService.getStalePendingRetryMinutes();

    final now = DateTime.now();
    final staleBefore =
        now.subtract(Duration(minutes: minutes)).millisecondsSinceEpoch;
    final stale = await _sqliteService.getStalePendingRetryCandidates(
      staleBefore: staleBefore,
      notBefore: now.subtract(const Duration(days: 1)).millisecondsSinceEpoch,
    );
    for (final row in stale) {
      // A Bingwa (*180*) sale is never redone by itself (see retryAll), so
      // it stays Successful (Pending) for the user to check.
      if (isBingwaCode(row['ussdDialed']?.toString())) continue;
      final codes = await _sqliteService.queryCustom(
        'ussdCodes',
        'amount = ?',
        [row['amount']],
        columns: ['enabled'],
        limit: 1,
      );
      if (codes.isNotEmpty && codes.first['enabled'] != 1) continue;
      final id = row['id'] as int;
      if (await _sqliteService.moveStalePendingToRetry(
        id,
        staleBefore: staleBefore,
      )) {
        debugPrint('STALE PENDING: transaction=$id moved to retry after '
            '$minutes minutes without a Safaricom reply');
      }
    }
  }

  Future<
      ({
        int dispatched,
        int ambiguous,
        int forwarded,
        int failed,
      })> retryTransactionsGivenIds(
    List<int> ids,
  ) async {
    if (ids.isEmpty) {
      return (
        dispatched: 0,
        ambiguous: 0,
        forwarded: 0,
        failed: 0,
      );
    }
    final rows = await _sqliteService.queryCustom(
      'transactions',
      'id IN (${ids.toSet().join(',')})',
      [],
      columns: ['id'],
      orderBy: 'id ASC',
    );
    var dispatched = 0;
    var ambiguous = 0;
    var forwarded = 0;
    var failed = 0;
    for (final row in rows) {
      final result = await manuallyRetryTransaction(row['id'] as int);
      if (result == ManualRetryResult.executionDispatched) {
        dispatched++;
      } else if (result == ManualRetryResult.executionAmbiguous) {
        ambiguous++;
      } else if (result == ManualRetryResult.forwardingDispatched) {
        forwarded++;
      } else {
        failed++;
      }
    }
    return (
      dispatched: dispatched,
      ambiguous: ambiguous,
      forwarded: forwarded,
      failed: failed,
    );
  }

  /// Runs an explicit retry through the same durable claim and dispatch path
  /// used by automatic retries. The user decides: any transaction can be
  /// retried manually, including one already successful, confirmed,
  /// forwarded or with an unknown outcome, and the user is responsible for a
  /// second purchase. Only a retry of the same transaction already running
  /// on this phone is refused.
  Future<ManualRetryResult> manuallyRetryTransaction(int id) async {
    if (!_activeManualRetries.add(id)) {
      debugPrint('Manual retry rejected: transaction $id is already retrying.');
      return ManualRetryResult.rejected;
    }
    try {
      return await _manuallyRetryTransaction(id);
    } finally {
      _activeManualRetries.remove(id);
    }
  }

  Future<ManualRetryResult> _manuallyRetryTransaction(int id) async {
    final jobRows = await _sqliteService.queryCustom(
      'transactions',
      'id = ?',
      [id],
      columns: ['forwardingJobId'],
      limit: 1,
    );
    final alternativeJob =
        jobRows.isEmpty ? null : await _alternativeJobOf(jobRows.first);
    if (alternativeJob != null) {
      return _manuallyRetryAlternative(id, alternativeJob);
    }

    if (!await _sqliteService.unlockTransactionForManualRetry(id)) {
      debugPrint('Manual retry rejected: transaction $id not found or being '
          'dialed now.');
      return ManualRetryResult.rejected;
    }
    final before = await _sqliteService.queryCustom(
      'transactions',
      'id = ?',
      [id],
      limit: 1,
    );
    if (before.isEmpty) {
      debugPrint('Manual retry rejected: transaction $id not found.');
      return ManualRetryResult.rejected;
    }
    final row = before.first;
    final initialReply = row['ussdReply']?.toString() ?? '';
    final initialRetryStartedAt =
        int.tryParse(row['retryStartedAt']?.toString() ?? '');

    await redoTransaction(
      id,
      row['ussdDialed']?.toString() ?? '',
      int.tryParse(row['simSubId']?.toString() ?? '') ?? -1,
      int.tryParse(row['canRetry']?.toString() ?? '') ?? 0,
      initialReply,
    );

    final after = await _sqliteService.queryCustom(
      'transactions',
      'id = ?',
      [id],
      columns: ['status', 'ussdReply', 'retryState', 'retryStartedAt'],
      limit: 1,
    );
    if (after.isEmpty) {
      debugPrint('Manual retry rejected: transaction $id not found.');
      return ManualRetryResult.rejected;
    }
    final updatedRetryStartedAt =
        int.tryParse(after.first['retryStartedAt']?.toString() ?? '');
    if (updatedRetryStartedAt != null &&
        updatedRetryStartedAt != initialRetryStartedAt) {
      return ManualRetryResult.executionDispatched;
    }
    if (after.first['status'] == TransactionStatuses.forwardedPending ||
        after.first['status'] == TransactionStatuses.forwardedConfirmed) {
      return ManualRetryResult.forwardingDispatched;
    }
    final updatedReply = after.first['ussdReply']?.toString() ?? '';
    final lowerReply = updatedReply.toLowerCase();
    if (after.first['status'] == TransactionStatuses.error &&
        lowerReply.contains('forward') &&
        lowerReply.contains('fail')) {
      debugPrint("Manual retry failed: transaction $id forwarding failed.");
      return ManualRetryResult.forwardingFailed;
    }
    debugPrint('Manual retry not started: transaction $id '
        '(status ${after.first['status']}).');
    return ManualRetryResult.rejected;
  }

  Future<bool> reserveAlternativeRequest({
    required String forwardingJobId,
    required String transactionId,
    required String ussdCode,
    required bool isAdvanced,
    required String smsMessage,
    required String senderDeviceName,
    required String recipientDeviceName,
    String? transport,
  }) async {
    if (forwardingJobId.isEmpty || transactionId.isEmpty || ussdCode.isEmpty) {
      return false;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final inserted = await _sqliteService.reserveAlternativeJob({
      'forwardingJobId': forwardingJobId,
      'transactionId': transactionId,
      'state': 'eligibility_pending',
      'ussdCode': ussdCode,
      'isAdvanced': isAdvanced ? 1 : 0,
      'smsMessage': smsMessage,
      'senderDeviceName': senderDeviceName,
      'recipientDeviceName': recipientDeviceName,
      if (transport != null) 'transport': transport,
      'createdAt': now,
      'updatedAt': now,
    });
    debugPrint(
      'ALT DELIVERY ${inserted ? 'PERSIST' : 'DUPLICATE'}: '
      'job=$forwardingJobId, target=$recipientDeviceName',
    );
    return inserted;
  }

  Future<Map<String, dynamic>?> getAlternativeRequest(
    String forwardingJobId,
  ) {
    return _sqliteService.getAlternativeJob(forwardingJobId);
  }

  Future<bool> activateAlternativeRequest(String forwardingJobId) async {
    return await _sqliteService.updateAlternativeJob(
          forwardingJobId,
          {
            'state': 'reserved',
            'updatedAt': DateTime.now().millisecondsSinceEpoch,
          },
          expectedState: 'eligibility_pending',
        ) ==
        1;
  }

  Future<void> discardIneligibleAlternativeRequest(
    String forwardingJobId,
  ) async {
    await _sqliteService.deleteAlternativeJob(
      forwardingJobId,
      expectedState: 'eligibility_pending',
    );
  }

  Future<void> processReservedAlternativeRequest(
    String forwardingJobId,
  ) async {
    final job = await _sqliteService.getAlternativeJob(forwardingJobId);
    if (job == null) return;

    final state = job['state']?.toString();
    if (state == 'executing') {
      await _reconcileExecutingAlternativeRequest(job);
      return;
    }
    if (state == 'completed' || state == 'ambiguous') {
      final resultStatus = job['resultStatus']?.toString() ?? '';
      if (resultStatus.isNotEmpty &&
          resultStatus != TransactionStatuses.successfulPending &&
          resultStatus != TransactionStatuses.advancedUssd) {
        await _queueForwardedAlternativeResult(
          forwardingJobId: forwardingJobId,
          state: state!,
          status: resultStatus,
          transactionId: job['localTransactionId']?.toString() ??
              job['transactionId']?.toString() ??
              '',
          ussdReply: job['ussdReply']?.toString() ?? '',
        );
      }
      return;
    }
    if (state != 'reserved') return;
    final retryAt = int.tryParse(job['retryAt']?.toString() ?? '');
    if (retryAt != null && retryAt > DateTime.now().millisecondsSinceEpoch) {
      return;
    }

    final jobMessage = job['smsMessage']?.toString() ?? '';
    final jobAmount = getAmount(jobMessage);
    final alternativeCode = job['ussdCode']?.toString() ?? '';
    final normalizedAlternativeCode = getCodeFromUssd(alternativeCode);
    final matchingAlternativeRows = jobAmount > 0
        ? await _sqliteService.rawQueryInput(
            '''
            SELECT u.id AS offerId, v.id AS variantId
            FROM ussdCodes u
            JOIN ussdCodeVariants v ON v.ussdCodeId = u.id
            WHERE u.amount = ? AND
              (v.alternativeUssdCode = ? OR v.alternativeUssdCode = ?)
            ORDER BY u.id, v.id
            LIMIT 1
            ''',
            [jobAmount, alternativeCode, normalizedAlternativeCode],
          )
        : <Map<String, dynamic>>[];
    var matchedOfferId = int.tryParse(
      matchingAlternativeRows.firstOrNull?['offerId']?.toString() ?? '',
    );
    final variantId = int.tryParse(
      matchingAlternativeRows.firstOrNull?['variantId']?.toString() ?? '',
    );
    if (matchedOfferId == null && jobAmount > 0) {
      final matchedOfferRows = await _sqliteService.queryCustom(
        'ussdCodes',
        'amount = ?',
        [jobAmount],
        limit: 1,
      );
      matchedOfferId =
          int.tryParse(matchedOfferRows.firstOrNull?['id']?.toString() ?? '');
    }
    if (matchedOfferId != null) {
      if (!await _isOfferWindowOpen(
        offerId: matchedOfferId,
        variantId: variantId,
      )) {
        return;
      }
    }

    final executionStartedAt = DateTime.now().millisecondsSinceEpoch;
    final claimed = await _sqliteService.updateAlternativeJob(
      forwardingJobId,
      {
        'state': 'executing',
        'executionStartedAt': executionStartedAt,
        'updatedAt': executionStartedAt,
      },
      expectedState: 'reserved',
    );
    if (claimed != 1) return;

    // Keep the durable claim before dialing; a crash afterward leaves an
    // ambiguous carrier outcome, so this job must not be executed again.
    final ussdCode = job['ussdCode']?.toString() ?? '';
    final smsMessage = job['smsMessage']?.toString() ?? '';
    if (ussdCode.isEmpty) return;

    final simSubId = await PhoneService().mostCommonDialSim();
    final amount = getAmount(smsMessage);
    final number = extract9DigitNumber(smsMessage);
    final insertedId = await transactGivenUssdAndDialSim(
      ussdCode,
      simSubId,
      amount,
      job['isAdvanced'] == 1,
      number,
      message: smsMessage,
      forwardingJobId: forwardingJobId,
      forwardingTransactionId: getMpesaCode(smsMessage),
      forwardingSenderDeviceName: job['senderDeviceName']?.toString(),
      forwardingRecipientDeviceName: job['recipientDeviceName']?.toString(),
      forwardingTransport: job['transport'] == 'lan'
          ? ForwardingTransportKind.lan.name
          : ForwardingTransportKind.online.name,
    );

    final transactionRows = insertedId == null
        ? <Map<String, dynamic>>[]
        : await _sqliteService.queryCustom(
            'transactions',
            'id = ?',
            [insertedId],
            columns: ['status', 'ussdReply'],
            limit: 1,
          );
    final hasRecordedTransaction = transactionRows.isNotEmpty;
    final resultStatus = hasRecordedTransaction
        ? transactionRows.first['status']?.toString() ?? 'unknown'
        : TransactionStatuses.alternativeAmbiguous;
    final resultReply = hasRecordedTransaction
        ? transactionRows.first['ussdReply']?.toString() ?? ''
        : 'Alternative execution returned without a durable transaction '
            'outcome; it was not automatically dialed again.';
    if (insertedId != null) {
      await _removePreviousAlternativeAttempt(job, insertedId);
    }
    if (insertedId != null &&
        await _scheduleAlternativeRetry(
          job: job,
          localTransactionId: insertedId,
          status: resultStatus,
          ussdReply: resultReply,
        )) {
      return;
    }
    final resultState = resultStatus == TransactionStatuses.alternativeAmbiguous
        ? 'ambiguous'
        : resultStatus == TransactionStatuses.successfulPending ||
                resultStatus == TransactionStatuses.advancedUssd
            ? 'awaiting_confirmation'
            : 'completed';
    await _sqliteService.updateAlternativeJob(
      forwardingJobId,
      {
        'localTransactionId': insertedId,
        'state': resultState,
        'resultStatus': resultStatus,
        if (resultStatus == TransactionStatuses.successfulPending)
          'resultDeliveryState': 'pending',
        'ussdReply': resultReply,
        'updatedAt': DateTime.now().millisecondsSinceEpoch,
      },
      expectedState: 'executing',
    );
    if (resultStatus == TransactionStatuses.successfulPending) {
      await _reportForwardedAlternativeFirstSuccess(
        forwardingJobId: forwardingJobId,
        transactionId:
            insertedId?.toString() ?? job['transactionId']?.toString() ?? '',
        ussdReply: resultReply,
      );
    } else if (resultStatus.isNotEmpty &&
        resultStatus != TransactionStatuses.successfulPending &&
        resultStatus != TransactionStatuses.advancedUssd) {
      await _queueForwardedAlternativeResult(
        forwardingJobId: forwardingJobId,
        state: 'completed',
        status: resultStatus,
        transactionId:
            insertedId?.toString() ?? job['transactionId']?.toString() ?? '',
        ussdReply: resultReply,
        replaceDeliveredResult:
            job['resultStatus'] == TransactionStatuses.alternativeRetrying,
      );
    }
  }

  Future<void> _reconcileExecutingAlternativeRequest(
    Map<String, dynamic> job,
  ) async {
    final forwardingJobId = job['forwardingJobId']?.toString() ?? '';
    if (forwardingJobId.isEmpty) return;
    // Only a row of this attempt counts: an earlier failed attempt's row is
    // no evidence of what the interrupted dial did.
    final executionStartedAt =
        int.tryParse(job['executionStartedAt']?.toString() ?? '') ?? 0;
    final existingTransactions = await _sqliteService.queryCustom(
      'transactions',
      'forwardingJobId = ? AND timeStamp >= ?',
      [forwardingJobId, executionStartedAt],
      orderBy: 'timeStamp DESC',
      limit: 1,
    );
    if (existingTransactions.isNotEmpty) {
      final transaction = existingTransactions.first;
      final status = transaction['status']?.toString() ?? '';
      final localTransactionId =
          int.tryParse(transaction['id']?.toString() ?? '');
      if (localTransactionId != null) {
        await _removePreviousAlternativeAttempt(job, localTransactionId);
      }
      if (localTransactionId != null &&
          await _scheduleAlternativeRetry(
            job: job,
            localTransactionId: localTransactionId,
            status: status,
            ussdReply: transaction['ussdReply']?.toString() ?? '',
          )) {
        return;
      }
      final awaitingConfirmation =
          status == TransactionStatuses.successfulPending ||
              status == TransactionStatuses.advancedUssd;
      final firstSuccess = status == TransactionStatuses.successfulPending;
      final nextState =
          awaitingConfirmation ? 'awaiting_confirmation' : 'completed';
      await _sqliteService.updateAlternativeJob(
        forwardingJobId,
        {
          'localTransactionId': transaction['id'],
          'state': nextState,
          'resultStatus': status,
          'ussdReply': transaction['ussdReply']?.toString() ?? '',
          'updatedAt': DateTime.now().millisecondsSinceEpoch,
        },
        expectedState: 'executing',
      );
      if (firstSuccess) {
        await _reportForwardedAlternativeFirstSuccess(
          forwardingJobId: forwardingJobId,
          transactionId: transaction['id']?.toString() ?? '',
          ussdReply: transaction['ussdReply']?.toString() ?? '',
        );
        return;
      }
      if (status.isNotEmpty && !awaitingConfirmation && status != 'unknown') {
        await _queueForwardedAlternativeResult(
          forwardingJobId: forwardingJobId,
          state: 'completed',
          status: status,
          transactionId: transaction['id'].toString(),
          ussdReply: transaction['ussdReply']?.toString() ?? '',
          replaceDeliveredResult:
              job['resultStatus'] == TransactionStatuses.alternativeRetrying,
        );
      }
      return;
    }

    final updatedAt = int.tryParse(job['updatedAt']?.toString() ?? '') ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (updatedAt == 0 ||
        now - updatedAt < const Duration(minutes: 5).inMilliseconds) {
      return;
    }

    const ambiguousReply =
        'Alternative USSD outcome is unknown after interruption. '
        'It was not automatically dialed again.';
    final updated = await _sqliteService.updateAlternativeJob(
      forwardingJobId,
      {
        'state': 'ambiguous',
        'resultStatus': TransactionStatuses.alternativeAmbiguous,
        'ussdReply': ambiguousReply,
        'updatedAt': now,
      },
      expectedState: 'executing',
    );
    if (updated == 1) {
      await _queueForwardedAlternativeResult(
        forwardingJobId: forwardingJobId,
        state: 'ambiguous',
        status: TransactionStatuses.alternativeAmbiguous,
        transactionId: job['transactionId']?.toString() ?? '',
        ussdReply: ambiguousReply,
      );
    }
  }

  /// Seconds before each automatic retry of a failed alternative. Once they
  /// are used up the job waits for a manual retry on this phone.
  static const _alternativeRetrySeconds = [30, 60, 120, 240, 480, 900];

  /// A failed alternative that used up its automatic retries.
  static const _alternativeManualRetryState = 'manual_retry';

  /// A dialed alternative that did not go through (error, timeout, Second
  /// Attempt or the like) and can be dialed again. Successes, attempts
  /// awaiting confirmation, unknown outcomes and Okoa (the customer's line is
  /// inactive; dialing again cannot help) are not.
  bool _isRetryableAlternativeFailure(String status) =>
      status.isNotEmpty &&
      status != 'unknown' &&
      status != TransactionStatuses.successfulPending &&
      status != TransactionStatuses.advancedUssd &&
      !isFinalSaleStatus(status) &&
      status != TransactionStatuses.done &&
      status != TransactionStatuses.hasOkoa &&
      status != TransactionStatuses.alternativeAmbiguous;

  /// Phone C: a failed alternative stays on this phone. The job goes back to
  /// `reserved` and is dialed again after the next delay; once the automatic
  /// retries are used up it waits for a manual retry. Its row shows as an
  /// error, and the requester's row stays Forwarded (Pending). The requester
  /// is only told that its queue to this phone can move on.
  Future<bool> _scheduleAlternativeRetry({
    required Map<String, dynamic> job,
    required int localTransactionId,
    required String status,
    required String ussdReply,
  }) async {
    if (!_isRetryableAlternativeFailure(status)) return false;
    final forwardingJobId = job['forwardingJobId']?.toString() ?? '';
    if (forwardingJobId.isEmpty) return false;
    final retryAttempt =
        int.tryParse(job['retryAttempt']?.toString() ?? '') ?? 0;
    final canAutoRetry = retryAttempt < _alternativeRetrySeconds.length;
    // Nothing reached the carrier (no USSD channel here), so no retry is used.
    final dialed = !ussdReply.contains('MissingPluginException');
    final now = DateTime.now().millisecondsSinceEpoch;
    final updated = await _sqliteService.updateAlternativeJob(
      forwardingJobId,
      {
        'state': canAutoRetry ? 'reserved' : _alternativeManualRetryState,
        'localTransactionId': localTransactionId,
        if (canAutoRetry && dialed) 'retryAttempt': retryAttempt + 1,
        'retryAt': canAutoRetry
            ? now +
                _alternativeRetrySeconds[retryAttempt] *
                    Duration.millisecondsPerSecond
            : null,
        'ussdReply': ussdReply,
        'updatedAt': now,
      },
      expectedState: 'executing',
    );
    if (updated != 1) return false;
    // Error, not Second Attempt or the like, so no other retry or
    // alternative logic picks the row up.
    await _sqliteService.updateStuff(
      {'status': TransactionStatuses.error, 'canRetry': 0},
      'id = ? AND status = ?',
      [localTransactionId, status],
      'transactions',
    );
    debugPrint(
      'ALT RETRY: job=$forwardingJobId status=$status not reported; '
      '${canAutoRetry ? 'attempt ${retryAttempt + 1} of '
          '${_alternativeRetrySeconds.length} due in '
          '${_alternativeRetrySeconds[retryAttempt]}s' : 'waiting for a manual retry'}',
    );
    if ((job['resultStatus']?.toString() ?? '').isEmpty) {
      await _sqliteService.updateAlternativeJob(
        forwardingJobId,
        {
          'resultStatus': TransactionStatuses.alternativeRetrying,
          'resultDeliveryState': 'pending',
          'resultNextAttemptAt': 0,
        },
      );
      await _retryPendingForwardedAlternativeResults(
        forwardingJobId: forwardingJobId,
      );
    }
    return true;
  }

  /// Phone C: once a retry of an alternative is recorded, the error row of
  /// the attempt before it is removed, so the job shows as one transaction.
  Future<void> _removePreviousAlternativeAttempt(
    Map<String, dynamic> job,
    int localTransactionId,
  ) async {
    final previousId =
        int.tryParse(job['localTransactionId']?.toString() ?? '');
    if (previousId == null || previousId == localTransactionId) return;
    await _sqliteService.deleteWhere(
      'transactions',
      'id = ? AND forwardingJobId = ? AND status = ?',
      [previousId, job['forwardingJobId'], TransactionStatuses.error],
    );
  }

  /// The alternative job [row] was run for on this phone, if any.
  Future<Map<String, dynamic>?> _alternativeJobOf(
    Map<String, dynamic> row,
  ) async {
    final forwardingJobId = row['forwardingJobId']?.toString() ?? '';
    if (forwardingJobId.isEmpty) return null;
    return _sqliteService.getAlternativeJob(forwardingJobId);
  }

  /// Phone C: a manual retry of an alternative dials its alternative code now,
  /// whatever became of the job so far, unless it is being dialed right now.
  Future<ManualRetryResult> _manuallyRetryAlternative(
    int id,
    Map<String, dynamic> job,
  ) async {
    final forwardingJobId = job['forwardingJobId'].toString();
    final state = job['state']?.toString();
    if (state == 'executing' || state == 'eligibility_pending') {
      debugPrint('Manual retry rejected: alternative job $forwardingJobId is '
          '$state.');
      return ManualRetryResult.rejected;
    }
    if (!await _sqliteService.unlockTransactionForManualRetry(id)) {
      return ManualRetryResult.rejected;
    }
    final previousResult = job['resultStatus']?.toString() ?? '';
    final armed = await _sqliteService.updateAlternativeJob(
      forwardingJobId,
      {
        'state': 'reserved',
        'retryAt': 0,
        'localTransactionId': id,
        // The outcome of this dial replaces what the requester has so far.
        if (previousResult.isNotEmpty)
          'resultStatus': TransactionStatuses.alternativeRetrying,
        'updatedAt': DateTime.now().millisecondsSinceEpoch,
      },
      expectedState: state,
    );
    if (armed != 1) return ManualRetryResult.rejected;
    await processReservedAlternativeRequest(forwardingJobId);
    final after = await _sqliteService.getAlternativeJob(forwardingJobId);
    return after?['executionStartedAt'] != job['executionStartedAt']
        ? ManualRetryResult.executionDispatched
        : ManualRetryResult.rejected;
  }

  Future<void> _resumeReservedAlternativeRequests() async {
    final reserved = await _sqliteService.getAlternativeJobsByState('reserved');
    for (final job in reserved) {
      await processReservedAlternativeRequest(
        job['forwardingJobId']?.toString() ?? '',
      );
    }
  }

  Future<void> _recoverStaleAlternativeRequests() async {
    final eligibilityPending =
        await _sqliteService.getAlternativeJobsByState('eligibility_pending');
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final job in eligibilityPending) {
      final updatedAt = int.tryParse(job['updatedAt']?.toString() ?? '') ?? 0;
      if (updatedAt == 0 ||
          now - updatedAt < const Duration(minutes: 5).inMilliseconds) {
        continue;
      }
      final forwardingJobId = job['forwardingJobId']?.toString() ?? '';
      if (forwardingJobId.isEmpty) continue;
      const reply = 'Alternative eligibility processing was interrupted '
          'before USSD execution; it was not automatically dialed.';
      final updated = await _sqliteService.updateAlternativeJob(
        forwardingJobId,
        {
          'state': 'completed',
          'resultStatus': TransactionStatuses.alternativeFailed,
          'ussdReply': reply,
          'updatedAt': now,
        },
        expectedState: 'eligibility_pending',
      );
      if (updated == 1) {
        await _queueForwardedAlternativeResult(
          forwardingJobId: forwardingJobId,
          state: 'completed',
          status: TransactionStatuses.alternativeFailed,
          transactionId: job['transactionId']?.toString() ?? '',
          ussdReply: reply,
        );
      }
    }

    final executing =
        await _sqliteService.getAlternativeJobsByState('executing');
    for (final job in executing) {
      await _reconcileExecutingAlternativeRequest(job);
    }
  }

  /// Retry options: manually retries every transaction in [categories]
  /// between [startTime] and [endTime].
  /// Home screen → Resume: the payments kept as Paused because BSAT was
  /// paused on this phone (since [pausedAt]) are retried one by one, oldest
  /// first, in the background. Returns how many. Paused for another reason
  /// (an offer, its hours, a paired phone) is left to its own resume.
  /// Stops if BSAT is paused again meanwhile.
  Future<int> retryBsatPausedTransactions({DateTime? pausedAt}) async {
    if (await _sharedPreferencesService.isBsatPaused()) return 0;
    final since = pausedAt?.subtract(_bsatPauseSlack) ??
        DateTime.now().subtract(_bsatPauseFallbackWindow);
    final rows = await _sqliteService.queryCustom(
      'transactions',
      // Kept during this pause: the payment came in, or its retry was
      // stopped before dialing (retryStartedAt), after the pause began.
      'status = ? AND ussdReply IN (?, ?) '
          'AND MAX(COALESCE(timeStamp, 0), COALESCE(retryStartedAt, 0)) >= ?',
      [
        TransactionStatuses.paused,
        _bsatPausedReply,
        _bsatPausedReplyBefore,
        since.millisecondsSinceEpoch,
      ],
      columns: ['id'],
      orderBy: 'timeStamp ASC',
    );
    final ids = [
      for (final row in rows)
        if (int.tryParse(row['id']?.toString() ?? '') case final id?) id,
    ];
    if (ids.isEmpty) return 0;
    debugPrint('BSAT RESUMED: retrying ${ids.length} payment(s) kept as '
        'Paused: $ids');
    unawaited(() async {
      for (final id in ids) {
        if (await _sharedPreferencesService.isBsatPaused()) {
          debugPrint('BSAT PAUSED AGAIN: stopped retrying kept payments');
          return;
        }
        try {
          await manuallyRetryTransaction(id);
        } catch (e, st) {
          debugPrint('BSAT RESUMED: retry of $id failed: $e\n$st');
        }
      }
    }());
    return ids.length;
  }

  Future<void> retrySpecific(
    Iterable<TransactionCategory> categories,
    int startTime,
    int endTime,
  ) async {
    if (categories.isEmpty) return;

    final rows = await _sqliteService.queryCustom(
      'transactions',
      '(${categories.map((category) => '(${category.where})').join(' OR ')}) '
          'AND timeStamp >= ? AND timeStamp <= ?',
      [startTime, endTime],
      columns: ['id'],
      orderBy: 'timeStamp ASC',
    );

    for (final row in rows) {
      final id = int.tryParse(row['id']?.toString() ?? '');
      if (id != null) await manuallyRetryTransaction(id);
    }
  }

  Future<bool> numberIsBlacklisted(int number) async {
    int blacklistExists = await _sqliteService
        .getCount('blacklist', appendQuery: 'WHERE number = ?', args: [number]);

    return blacklistExists > 0;
  }

  Future<void> processReply(
    int number,
    String transactionStatus,
    String firstName,
    String lastName,
    int amount, {
    String? transactionKey,
  }) async {
    // Replies → Picture for customers: decided on its own (once per number),
    // whether or not this status has a text reply. Never waits.
    PictureReplyService.instance.onTransactionStatus(transactionStatus, number);

    // A stopped offer is waiting on the owner, so without a reply of its own
    // the customer gets the Paused reply.
    final reply = await _findReplyFor(transactionStatus, amount) ??
        (transactionStatus == TransactionStatuses.offerChanged
            ? await _findReplyFor(TransactionStatuses.paused, amount)
            : null);
    var message = '';
    // A payment that showed only the number: the name saved in My clients.
    if (!ClientService.hasName(firstName, lastName)) {
      try {
        final saved = await ClientService().savedNameOf(number);
        if (saved != null) {
          firstName = saved.firstName;
          lastName = saved.lastName;
        }
      } catch (e) {
        debugPrint('REPLY: saved name of 0$number not read: $e');
      }
    }
    // The customer's rewards code is told once ever: a reply that claims it
    // and is then not sent gives it back.
    int? codeClaim;
    Future<void> giveBackCode() async {
      final at = codeClaim;
      if (at == null) return;
      codeClaim = null;
      try {
        await RewardsService().unclaimCodeShare(number, at);
      } catch (e) {
        debugPrint('REWARDS: code share not given back: $e');
      }
    }

    if (reply != null) {
      // Rewards placeholders: refc? (the customer's code), pnts? (points).
      final filled = await _fillRewardsPlaceholders(
          reply['reply']?.toString() ?? '', number);
      codeClaim = filled.claimedAt;
      final template = filled.text;
      message = fillReplyTemplate(
        template,
        number: number,
        firstName: firstName,
        lastName: lastName,
        amount: amount,
        topUp: template.contains('topu?')
            ? await _awaitedTopUp(number, transactionKey)
            : null,
      );
    }

    if (message.trim().isEmpty) return giveBackCode();

    final viaWhatsapp =
        int.tryParse(reply?['dialSim']?.toString() ?? '') == kReplyViaWhatsapp;

    // Each category's reply is sent once per transaction. Matching identical
    // text instead (as before) dropped the reply to a customer's second
    // same-amount purchase of the day.
    final key = transactionKey?.trim() ?? '';
    if (key.isNotEmpty && key != '00' && key != 'null') {
      final replyKey = '$key|$transactionStatus|$number';
      if (!await _sqliteService.claimCustomerReply(replyKey)) {
        return giveBackCode();
      }
      final shared =
          await _withRewardsShareLine(message, transactionStatus, number);
      message = shared.message;
      codeClaim ??= shared.claimedAt;
      final result =
          await _sendCustomerReply(number, message, viaWhatsapp: viaWhatsapp);
      if (result == 'Failed') {
        await _sqliteService.releaseCustomerReply(replyKey);
        await giveBackCode();
      } else {
        _reportReplyToAdmin(
            transactionStatus, number, amount, '$firstName $lastName', message);
      }
      return;
    }

    // No transaction to tie it to: only an identical reply sent moments ago
    // (the same event handled twice) is skipped.
    final similar = await searchSentSms(
      '254$number',
      message.substring(
        0,
        message.length > 160 ? 160 : message.length,
      ),
      DateTime.now()
          .subtract(_untrackedReplyDedupeWindow)
          .millisecondsSinceEpoch,
    );
    if (similar.isNotEmpty) return giveBackCode();

    final shared =
        await _withRewardsShareLine(message, transactionStatus, number);
    message = shared.message;
    codeClaim ??= shared.claimedAt;
    final result =
        await _sendCustomerReply(number, message, viaWhatsapp: viaWhatsapp);
    if (result == 'Failed') {
      await giveBackCode();
    } else {
      _reportReplyToAdmin(
          transactionStatus, number, amount, '$firstName $lastName', message);
    }
  }

  /// Successful purchases whose reply may carry the customer's rewards code.
  static const _rewardsShareStatuses = {
    TransactionStatuses.done,
    TransactionStatuses.successfulPending,
    TransactionStatuses.doneConfirmed,
    TransactionStatuses.forwardedConfirmed,
    TransactionStatuses.pataMore,
  };

  Future<({String text, int? claimedAt})> _fillRewardsPlaceholders(
      String template, int number) async {
    try {
      return await RewardsService().fillPlaceholders(template, number);
    } catch (e) {
      debugPrint('REWARDS: placeholders not filled: $e');
      return (
        text: RewardsService.withoutCodeSentences(template)
            .replaceAll('pnts?', ''),
        claimedAt: null,
      );
    }
  }

  /// [message] with the customer's rewards code added (Rewards → Share code
  /// in replies), once ever, unless the reply already shows it; with the
  /// claim's time when it was added.
  Future<({String message, int? claimedAt})> _withRewardsShareLine(
      String message, String status, int number) async {
    if (!_rewardsShareStatuses.contains(status)) {
      return (message: message, claimedAt: null);
    }
    try {
      final code = await RewardsService().codeIfEnabled(number);
      if (code != null && message.contains(code)) {
        return (message: message, claimedAt: null);
      }
      final share = await RewardsService().shareLineFor(number);
      return share == null
          ? (message: message, claimedAt: null)
          : (message: '$message\n${share.line}', claimedAt: share.claimedAt);
    } catch (e) {
      debugPrint('REWARDS: share line not added: $e');
      return (message: message, claimedAt: null);
    }
  }

  /// App Alert Notifications: a reply in a category the admin watches was
  /// sent to the customer. Second Attempt has its own alert.
  void _reportReplyToAdmin(
    String status,
    int number,
    int amount,
    String name,
    String reply,
  ) {
    if (status == TransactionStatuses.secondAttempt) return;
    unawaited(AppAlertService.instance.reportCustomerReply(
      status: status,
      number: number,
      amount: amount,
      name: name,
      reply: reply,
    ));
  }

  /// Sends a customer reply the way the reply is set to (Edit Reply → Using):
  /// with WhatsApp, or by SMS. A WhatsApp reply goes by SMS only when
  /// WhatsApp's server says the customer's number has no WhatsApp account;
  /// never because WhatsApp is not connected or a send failed. Returns 'Sent'
  /// or 'Failed'.
  Future<String> _sendCustomerReply(
    int number,
    String message, {
    required bool viaWhatsapp,
  }) async {
    if (viaWhatsapp) {
      var result = WhatsappSendResult.failed;
      try {
        result = await whatsappService.sendReply('254$number', message);
      } catch (e) {
        debugPrint('WhatsApp reply to 0$number failed: $e');
      }
      if (result == WhatsappSendResult.sent) return 'Sent';
      if (result != WhatsappSendResult.notOnWhatsapp) {
        debugPrint('WhatsApp reply to 0$number NOT sent (no SMS: WhatsApp '
            'was not connected or the send failed)');
        return 'Failed';
      }
      debugPrint('WhatsApp reply: 0$number has no WhatsApp account; '
          'sending the reply by SMS');
    }
    return sendEvenInBackground('254$number', message, checkIfSimilar: false);
  }

  static const _untrackedReplyDedupeWindow = Duration(minutes: 10);

  /// [dialedNumber] is the customer number in the dialed code: a reply that
  /// names only other numbers is another transaction's reply, so it never
  /// decides this one.
  Future<String> transactionStatus(List response, {int? dialedNumber}) async {
    debugPrint("Response: ${response[0]}");

    final String fullReply =
        response.isNotEmpty ? response[0].toString() : '';

    // The reply quotes the USSD screen, so its text must not decide this one.
    if (response.length > 1 &&
        response[1] == TransactionStatuses.offerChanged) {
      return TransactionStatuses.offerChanged;
    }

    // Not dialed: BSAT was paused before its turn came.
    if (PhoneService.isPausedResult(response)) {
      return TransactionStatuses.paused;
    }

    // A screen naming several customers is Safaricom's notices for earlier
    // sales shown together. Flagged, so such replies can be found in the logs.
    final namedNumbers = mobileNumbersIn(fullReply);
    if (namedNumbers.length > 1) {
      _replyCheckLog.warn('Reply names ${namedNumbers.length} numbers', {
        'dialed': dialedNumber == null ? null : '0$dialedNumber',
        'named': namedNumbers.map((n) => '0$n').join(', '),
      });
    }

    // Another customer's reply (a screen left from another session, or
    // Safaricom's notices for earlier sales): this dial's outcome is unknown,
    // as with no reply. Never a success, never retried by itself (it may have
    // gone through: a retry would sell it twice), and the reply is kept,
    // marked, so it is not read as this customer's. Nothing is dialed for the
    // numbers it names.
    if (dialedNumber != null &&
        replyIsForAnotherNumber(fullReply, dialedNumber)) {
      final named = namedNumbers.map((n) => '0$n').join(', ');
      debugPrint('REPLY FOR ANOTHER NUMBER: dialed 0$dialedNumber, '
          'reply names $named; not used for this transaction');
      if (response.isNotEmpty) {
        response[0] = '$replyForOtherNumbersMark (0$dialedNumber): the reply '
            'received was for $named. Not retried by itself: check this '
            'number before retrying. $fullReply';
      }
      return TransactionStatuses.error;
    }

    // Only the parts of the screen about this customer decide the result:
    // the notices for other customers' earlier sales say nothing about it.
    final String responseText = dialedNumber == null
        ? fullReply
        : replyPartsForNumber(fullReply, dialedNumber);

    // The operator says the customer's line is inactive. A broad custom code
    // (such as "Sorry") must not hide it.
    if (RegExp(r'pool state', caseSensitive: false).hasMatch(responseText)) {
      return TransactionStatuses.hasOkoa;
    }

    // "You have successfully recommended ... You will not earn commission
    // ... the number has already been ...": sold, without commission. Before
    // the custom codes and the "already" (Second Attempt) rule below, which
    // this wording would otherwise match.
    if (isNoCommissionRecommendation(responseText)) {
      return TransactionStatuses.pataTwice;
    }

    // 1) Check custom codes first
    final List<Map<String, dynamic>> customCodes =
        await _sqliteService.getCustomCodes();

    for (final row in customCodes) {
      final String pattern = (row['pattern'] ?? '').toString().trim();
      final String mappedStatus = (row['transactionStatus'] ?? '').toString();
      final bool isCaseSensitive = (row['isCaseSensitive'] ?? 0) == 1;

      if (pattern.isEmpty || mappedStatus.isEmpty) continue;

      final bool matches = isCaseSensitive
          ? responseText.contains(pattern)
          : responseText.toLowerCase().contains(pattern.toLowerCase());

      if (matches) {
        return mappedStatus;
      }
    }

    if (responseText
        .contains(RegExp(r'Invalid choice', caseSensitive: false))) {
      return TransactionStatuses.paused;
    }

    if (responseText == "Success") {
      return TransactionStatuses.error;
    }

    // Successful (Confirmed):
    // A purchase confirmation is final. Recommendation success/commission
    // wording remains pending here because the later Safaricom SMS is the
    // confirmation source for recommendations.
    if (isSafaricomPurchaseAcknowledgement(responseText) ||
        RegExp(
          r'successfully purchased|continue connecting|have purchased',
          caseSensitive: false,
        ).hasMatch(responseText)) {
      debugPrint(
        "TRANSACTION STATUS DEBUG: confirmed success response matched "
        "-> doneConfirmed",
      );
      return TransactionStatuses.doneConfirmed;
    }

    // Successful (Pending):
// The recommendation has been submitted successfully, but the final
// confirmation message has not yet been received.
    if (RegExp(
      r'submitted successfully|successfully recommended offer|total commission',
      caseSensitive: false,
    ).hasMatch(responseText)) {
      debugPrint(
        "TRANSACTION STATUS DEBUG: submitted success response matched "
        "-> successfulPending",
      );
      return TransactionStatuses.successfulPending;
    }

    if (RegExp(
            r'bundle activation request has failed|okoa|pool state|Authentication failure',
            caseSensitive: false)
        .hasMatch(responseText)) {
      return TransactionStatuses.hasOkoa;
    }

    if (RegExp(
      r'USSD session already in progress',
      caseSensitive: false,
    ).hasMatch(responseText)) {
      return TransactionStatuses.advancedQueue;
    }

    if (RegExp(r'max number of menu|error from application23',
            caseSensitive: false)
        .hasMatch(responseText)) {
      return TransactionStatuses.error;
    }

    if (RegExp(r'connection code error|one minute', caseSensitive: false)
        .hasMatch(responseText)) {
      return TransactionStatuses.timedOut;
    }

    if (RegExp(r'queue', caseSensitive: false).hasMatch(responseText)) {
      return TransactionStatuses.advancedQueue;
    }

    if (RegExp(
      r'error|duplicate|not available|unavailable|max number|try again|apologize|invalid|sorry|mmi complete|timed out',
      caseSensitive: false,
    ).hasMatch(responseText)) {
      return TransactionStatuses.error;
    }

    if (RegExp(r'already', caseSensitive: false).hasMatch(responseText)) {
      return TransactionStatuses.secondAttempt;
    }

    debugPrint(
      "TRANSACTION STATUS DEBUG: no success pattern matched. "
      "response=[$responseText], existingStatus=[${response[1]}]",
    );

    return response[1];
  }

  Future<int?> transactGivenUssdAndDialSim(
    String ussdCode,
    int simSubId,
    int amount,
    bool isAdvanced,
    int number, {
    String? message,
    String? forwardingJobId,
    String? forwardingTransactionId,
    String? forwardingSenderDeviceName,
    String? forwardingRecipientDeviceName,
    String? forwardingTransport,
    int? retryTransactionId,
    CodeSignature? codeSignature,
    // False only for the user dialing from the dial pad.
    bool stopIfPaused = true,
  }) async {
    bool hasPaid = await _paymentOps.hasActiveSubscription();

    bool isUsingToken = false;

    // bool hasPaid = await _paymentOps.hasActiveSubscription();

    if (!hasPaid) {
      bool canRenew = await _sharedPreferencesService.getAutoRenew() ?? false;
      int tokenBalance =
          await _sharedPreferencesService.getDeliveryTokens() ?? 0;

      if (tokenBalance > 0) {
        isUsingToken = true;
      } else if (canRenew) {
        // get last entry from payments table
        List<String> reply = await _paymentOps.autoRenewSubscription();

        if (reply[1] != TransactionStatuses.done) {
          return await dontProcess(
            message ?? "",
            "00",
            number,
            ussdCode,
            amount,
            simSubId,
            source: "manual",
            reply: 'No subscription found. Please renew.',
          );
        }
      } else {
        return dontProcess(
          message ?? "",
          "00",
          number,
          ussdCode,
          amount,
          simSubId,
          source: "manual",
        );
      }
    }

    List<dynamic> response = [];

    if (retryTransactionId != null &&
        await _sqliteService.beginTransactionRetryDispatch(
              retryTransactionId,
            ) !=
            1) {
      await _sqliteService.releaseUndispatchedTransactionRetryClaim(
        retryTransactionId,
      );
      debugPrint('Retry dispatch blocked for transaction $retryTransactionId: '
          'state or Safaricom evidence changed after the claim.');
      return null;
    }

    if (isAdvanced) {
      if (forwardingJobId != null && forwardingJobId.isNotEmpty) {
        debugPrint(
          'ALT USSD: advanced request started jobId=$forwardingJobId',
        );
      }
      // With the offer's signature the menu is checked step by step and,
      // when auto-switch is on, a package that moved is followed.
      response = await _phoneService.makeAdvancedRequest(
        ussdCode,
        simSubId,
        codeSignature: codeSignature,
        stopIfPaused: stopIfPaused,
      );
    } else {
      response = await _dialPlainCode(
        _phoneService,
        ussdCode,
        simSubId,
        amount,
        stopIfPaused: stopIfPaused,
      );
    }

    // Paused while a retry waited to dial: the retried row stays as Paused.
    if (retryTransactionId != null && PhoneService.isPausedResult(response)) {
      await _keepRetryAsBsatPaused(retryTransactionId);
      return retryTransactionId;
    }

    if (isUsingToken &&
        (response[1] == TransactionStatuses.done ||
            response[1] == TransactionStatuses.advancedUssd)) {
      await _paymentOps.deductSingleToken();
    }

    response[1] = await transactionStatus(
      response,
      dialedNumber: getNumberFromCode(ussdCode),
    );

    final insertedId = await _sqliteService.insertStuff(
      {
        'initialMessage': message ?? 'Manual',
        'transactionId': forwardingTransactionId ?? '',
        'number': number,
        'date': getNormalDate(DateTime.now()),
        'time': getNormalTime(DateTime.now()),
        'ussdDialed': ussdCode,
        'ussdReply': response[0],
        'amount': amount,
        'smsDate': getNormalDate(DateTime.now()),
        'smsTime': getNormalTime(DateTime.now()),
        'simSubId': simSubId,
        'status': response[1],
        'timeStamp': DateTime.now().millisecondsSinceEpoch,
        'canRetry': 1,
        'forwardingJobId': forwardingJobId ?? '',
        'forwardingSenderDeviceName': forwardingSenderDeviceName ?? '',
        'forwardingRecipientDeviceName': forwardingRecipientDeviceName ?? '',
        // The transport the alternative request arrived on (Online unless
        // the caller says LAN). Ordinary transactions (no job) are not
        // marked as forwarding jobs.
        if ((forwardingJobId ?? '').isNotEmpty)
          'forwardingTransport':
              forwardingTransport ?? ForwardingTransportKind.online.name,
        'source': 'manual',
      },
      'transactions',
    );
    await _retryUnresolvedSafaricomMessages();
    final reconciledTransaction = await _sqliteService.queryCustom(
      'transactions',
      'id = ?',
      [insertedId],
      columns: ['status', 'ussdReply'],
      limit: 1,
    );
    if (reconciledTransaction.isNotEmpty &&
        (reconciledTransaction.first['status'] ==
                TransactionStatuses.successfulPending ||
            isFinalSaleStatus(
                reconciledTransaction.first['status']?.toString()))) {
      response[1] = reconciledTransaction.first['status'];
      response[0] = reconciledTransaction.first['ussdReply'] ?? '';
    }
    unawaited(AppAlertService.instance.reportTransactionResult(
      status: response[1]?.toString(),
      number: number,
      amount: amount,
    ));
    debugPrint(
      'ALT USSD STORED: localTransactionId=$insertedId, '
      'forwardingTransactionId=${forwardingTransactionId ?? ''}, '
      'forwardingJobId=${forwardingJobId ?? ''}, '
      'sender=${forwardingSenderDeviceName ?? ''}, '
      'recipient=${forwardingRecipientDeviceName ?? ''}',
    );

    if (forwardingJobId != null &&
        forwardingJobId.isNotEmpty &&
        forwardingSenderDeviceName != null &&
        forwardingSenderDeviceName.isNotEmpty) {
      if (response[1] != TransactionStatuses.doneConfirmed) {
        debugPrint(
          'ALT USSD: status=${response[1]} is not final; '
          'waiting for doneConfirmed jobId=$forwardingJobId, '
          'localTransactionId=$insertedId',
        );
        return insertedId;
      }

      debugPrint(
        'ALT FORWARD RESULT: '
        'localTransactionId=$insertedId, '
        'forwardingTransactionId=$forwardingTransactionId, '
        'forwardingJobId=$forwardingJobId, '
        'status=${response[1]}, '
        'senderDevice=$forwardingSenderDeviceName',
      );

      final durableAlternative =
          await _sqliteService.getAlternativeJob(forwardingJobId);
      if (durableAlternative == null) {
        final senderDeviceName =
            (await _sharedPreferencesService.getDeviceName()) ?? '';

        final result = await BackendService().post(
          '/api/fcm/send-secure',
          body: {
            'title': 'BSAT Online Forwarding',
            'body': 'Alternative USSD execution result',
            'senderDeviceName': senderDeviceName,
            'recipientDeviceName': forwardingSenderDeviceName,
            'data': {
              'type': 'forwarded_alt_result',
              'transactionId': insertedId.toString(),
              'forwardingJobId': forwardingJobId,
              'status': response[1],
              'ussdReply': response[0]?.toString() ?? '',
              'senderDeviceName': senderDeviceName,
              'recipientDeviceName': forwardingSenderDeviceName,
            },
          },
        );
        debugPrint(
          'ALT RESULT: legacy direct result sent '
          'jobId=$forwardingJobId, status=${response[1]}, result=$result',
        );
      }
    }

    return insertedId;
  }

  String replaceNWithNumber(String ussdCode, int number) {
    return ussdCode.replaceAll(RegExp(r'n'), '0$number');
  }

  Future<double> getThisWeekCommision() async {
    List sales = await _sqliteService.queryCustom(
      'transactions',
      'timeStamp >= ? AND ussdDialed LIKE "%*180*%"',
      [getLastSundayMidnightMillis()],
    );

    double totalAmount =
        sales.fold(0, (sum, sale) => sum + (sale['amount'] ?? 0));
    return (totalAmount * 0.1);
  }

  /// Dials an offer's code that is not Advanced: in one call either way,
  /// through the phone's USSD dialog when the offer asks for that.
  /// With [stopIfPaused] (the default: a customer's transaction) it is not
  /// dialed if BSAT is paused by then (see PhoneService).
  Future<List> _dialPlainCode(
    PhoneService phoneService,
    String code,
    int simSubId,
    int amount, {
    bool stopIfPaused = true,
  }) async =>
      await _sqliteService.isOneCallCode(amount, getCodeFromUssd(code))
          ? phoneService.makeOneCallRequest(code, simSubId,
              stopIfPaused: stopIfPaused)
          : phoneService.makeMyRequest(code, simSubId,
              stopIfPaused: stopIfPaused);

  /// A retry of [id] that BSAT's pause stopped before it dialed: its retry
  /// claim is let go and it is kept as Paused, for Resume to retry.
  Future<void> _keepRetryAsBsatPaused(int id) async {
    await _sqliteService.resetKnownUndispatchedTransactionRetry(id);
    await _sqliteService.releaseUndispatchedTransactionRetryClaim(id);
    await _sqliteService.updateStuff(
      {
        'status': TransactionStatuses.paused,
        'ussdReply': _bsatPausedReply,
      },
      'id = ?',
      [id],
      'transactions',
    );
    debugPrint('BSAT PAUSED: retry of transaction $id not dialed; '
        'kept as Paused');
  }

  Future<bool> isAdvanced(String code) async {
    String ussdRaw = getCodeFromUssd(code);

    // Note: `ussdCodes` has no `code` column (it only lives on
    // `ussdCodeVariants`), so there is no legacy table to fall back to.
    List offers = await _sqliteService.queryCustom(
      'ussdCodeVariants',
      'code = ?',
      [ussdRaw],
      columns: ['isAdvanced'],
    );

    return offers.isNotEmpty && offers.first['isAdvanced'] == 1;
  }

  String getCodeFromUssd(String code) {
    // Extract the 10-digit number from the USSD code
    RegExp amountRegex = RegExp(r'\d{10}');
    RegExpMatch? amountMatch = amountRegex.firstMatch(code);

    if (amountMatch != null) {
      // Get the matched amount
      String amount = amountMatch.group(0)!;

      // Replace the amount with 'n'
      String modifiedCode = code.replaceFirst(amount, 'n');

      return modifiedCode;
    }

    // Return original code if no match is found
    return code;
  }

  /// Tail of the queue that runs Safaricom SMS matching one message at a
  /// time, so confirmations arriving milliseconds apart cannot both pick the
  /// same transaction before either one is saved.
  static Future<void> _safaricomMatchingTail = Future.value();
  static final Object _safaricomMatchingZoneKey = Object();

  /// Runs [action] after every Safaricom SMS before it has been matched.
  /// Re-entrant: matching that itself matches (a retry of unresolved
  /// messages) runs straight away.
  Future<void> _serializedSafaricomMatching(Future<void> Function() action) {
    if (Zone.current[_safaricomMatchingZoneKey] == true) return action();
    final previous = _safaricomMatchingTail;
    final done = Completer<void>();
    _safaricomMatchingTail = done.future;
    return previous
        .then((_) => runZoned(
              action,
              zoneValues: {_safaricomMatchingZoneKey: true},
            ))
        .whenComplete(done.complete);
  }

  Future<void> updateWithMessage(
    TransactionMessage smsMessage, {
    bool retryUnresolvedMessages = true,
    bool notifyReplies = true,
  }) =>
      _serializedSafaricomMatching(() => _updateWithMessage(
            smsMessage,
            retryUnresolvedMessages: retryUnresolvedMessages,
            notifyReplies: notifyReplies,
          ));

  Future<void> _updateWithMessage(
    TransactionMessage smsMessage, {
    required bool retryUnresolvedMessages,
    required bool notifyReplies,
  }) async {
    final confirmationBody = smsMessage.body ?? '';
    if (isInactiveLineFailureMessage(confirmationBody)) {
      final smsTimestamp = smsMessage.date;
      if (smsTimestamp == null || smsTimestamp <= 0) {
        debugPrint('INACTIVE LINE FAILURE: missing SMS timestamp; ignored');
        return;
      }
      await _sqliteService.recordInactiveLineFailure(
        body: confirmationBody.trim(),
        smsTimestamp: smsTimestamp,
        simSubId: smsMessage.subscriptionId,
      );
      await resolveInactiveLineFailures();
      return;
    }
    if (isSafaricomRetryFailureMessage(confirmationBody)) {
      final smsTimestamp = smsMessage.date;
      if (smsTimestamp == null || smsTimestamp <= 0) {
        debugPrint('SAFARICOM RETRY FAILURE: missing SMS timestamp; ignored');
        return;
      }
      await _sqliteService.recordSafaricomRetryFailure(
        body: confirmationBody.trim(),
        smsTimestamp: smsTimestamp,
        simSubId: smsMessage.subscriptionId,
      );
      return;
    }
    final isGiftConfirmation = RegExp(
      r'you\s+have\s+gifted',
      caseSensitive: false,
    ).hasMatch(confirmationBody);
    final hasCaringPhrase = RegExp(
      r'thank\s+you\s+for\s+caring',
      caseSensitive: false,
    ).hasMatch(confirmationBody);

    if (isGiftConfirmation && hasCaringPhrase) {
      debugPrint('SAFARICOM CONFIRMATION: confirmation SMS detected');

      // This confirmation SMS carries the offer price, while its recipient
      // phone number may be masked. Use the amount to locate the original
      // advanced transaction; proceed only when the match is unambiguous.
      final amountMatch = RegExp(
        r'\b(?:kshs?|kes)\s*([\d,]+)(?:\.\d+)?',
        caseSensitive: false,
      ).firstMatch(confirmationBody);
      final amount = int.tryParse(
        amountMatch?.group(1)?.replaceAll(',', '') ?? '',
      );
      debugPrint(
        'SAFARICOM CONFIRMATION: Safaricom amount=${amount ?? 'unknown'}',
      );

      final recipientMatch = RegExp(
        r'\bto\s+([+\d\s().-]*\*{2,})(\d*)',
        caseSensitive: false,
      ).firstMatch(confirmationBody);
      final maskedRecipient = recipientMatch?.group(1) ?? '';
      // Digits shown after the mask (0712***678): the number must end so.
      final visibleRecipientSuffix = recipientMatch?.group(2) ?? '';
      var visibleRecipientPrefix = normalizeIncomingCallNumber(
        maskedRecipient.replaceAll('*', ''),
      );
      if (!visibleRecipientPrefix.startsWith('0') &&
          visibleRecipientPrefix.length >= 7 &&
          visibleRecipientPrefix.length <= 9) {
        visibleRecipientPrefix = '0$visibleRecipientPrefix';
      }
      if (visibleRecipientPrefix.isEmpty) {
        debugPrint(
          'SAFARICOM CONFIRMATION: could not extract masked recipient prefix',
        );
        return;
      }

      debugPrint(
        'SAFARICOM CONFIRMATION: amount=$amount, '
        'maskedRecipientPrefix=$visibleRecipientPrefix',
      );

      final smsTimestamp = smsMessage.date;
      if (smsTimestamp == null || smsTimestamp <= 0) {
        debugPrint(
          'SAFARICOM CONFIRMATION: missing SMS timestamp; leaving unresolved',
        );
        return;
      }
      if (await _sqliteService.isSafaricomMessageResolved(
        body: confirmationBody,
        smsTimestamp: smsTimestamp,
      )) {
        debugPrint('SAFARICOM CONFIRMATION: SMS already applied; ignored');
        return;
      }

      final recipientDigits =
          visibleRecipientPrefix.replaceAll(RegExp(r'\D'), '');
      final nationalPrefix = recipientDigits.startsWith('0')
          ? recipientDigits.substring(1)
          : recipientDigits;
      final diagnosticRows = await _sqliteService.queryCustom(
        'transactions',
        'amount = ? OR CAST(number AS TEXT) LIKE ? OR '
            'CAST(number AS TEXT) LIKE ?',
        [amount ?? -1, '$nationalPrefix%', '254$nationalPrefix%'],
        columns: ['id', 'number', 'amount', 'status', 'timeStamp'],
        orderBy: 'timeStamp DESC',
      );

      for (final row in diagnosticRows) {
        final transactionId = row['id'];
        final rawNumber = row['number']?.toString() ?? '';
        final rawNumberDigits = rawNumber.replaceAll(RegExp(r'\D'), '');
        var normalizedNumber = normalizeIncomingCallNumber(rawNumber);
        if (normalizedNumber.length == 9 &&
            !rawNumberDigits.startsWith('254')) {
          normalizedNumber = '0$normalizedNumber';
        }
        final transactionAmount = int.tryParse(row['amount']?.toString() ?? '');
        final transactionTimestamp =
            int.tryParse(row['timeStamp']?.toString() ?? '');
        final transactionStatus = row['status']?.toString() ?? '';
        final amountMatched = transactionAmount == amount;
        final recipientPrefixMatched =
            normalizedNumber.startsWith(visibleRecipientPrefix);
        const timestampCorrelationWindowMs = 2 * 60 * 1000;
        final timestampMatched = transactionTimestamp != null &&
            (transactionTimestamp - smsTimestamp).abs() <=
                timestampCorrelationWindowMs;
        final statusMatched =
            transactionStatus == TransactionStatuses.advancedUssd ||
                transactionStatus == TransactionStatuses.successfulPending ||
                transactionStatus == TransactionStatuses.hasOkoa;

        if (!amountMatched ||
            !recipientPrefixMatched ||
            !timestampMatched ||
            !statusMatched) {
          debugPrint(
            'SAFARICOM CONFIRMATION DIAGNOSTIC: '
            'id=$transactionId, number=$rawNumber, '
            'amount=${row['amount']}, status=$transactionStatus, '
            'transactionTimestamp=${row['timeStamp']}, '
            'smsTimestamp=$smsTimestamp, '
            'normalizedNumber=$normalizedNumber, '
            'normalizedSmsPrefix=$visibleRecipientPrefix, '
            'amountMatched=$amountMatched, '
            'recipientPrefixMatched=$recipientPrefixMatched, '
            'timestampMatched=$timestampMatched, '
            'statusMatched=$statusMatched',
          );
        }
      }

      final amountAndStatusMatches = await _sqliteService.queryCustom(
        'transactions',
        'status IN (?, ?, ?)',
        [
          TransactionStatuses.advancedUssd,
          TransactionStatuses.successfulPending,
          TransactionStatuses.hasOkoa,
        ],
        orderBy: 'timeStamp DESC',
      );

      final candidates = <Map<String, dynamic>>[];
      for (final transaction in amountAndStatusMatches) {
        // The latest dial: a redo counts from when it was sent again.
        final transactionTimestamp = safaricomDispatchTimeOf(transaction);
        const timestampCorrelationWindowMs = 2 * 60 * 1000;
        if (transactionTimestamp <= 0 ||
            (transactionTimestamp - smsTimestamp).abs() >
                timestampCorrelationWindowMs) {
          debugPrint(
            'SAFARICOM CONFIRMATION: rejecting candidate '
            'id=${transaction['id']} due to timestamp outside '
            '${timestampCorrelationWindowMs}ms correlation window',
          );
          continue;
        }

        final rawNumber = transaction['number']?.toString() ?? '';
        final rawNumberDigits = rawNumber.replaceAll(RegExp(r'\D'), '');
        var normalizedNumber = normalizeIncomingCallNumber(rawNumber);
        if (normalizedNumber.length == 9 &&
            !rawNumberDigits.startsWith('254')) {
          normalizedNumber = '0$normalizedNumber';
        }

        if (!normalizedNumber.startsWith(visibleRecipientPrefix) ||
            (visibleRecipientSuffix.isNotEmpty &&
                !normalizedNumber.endsWith(visibleRecipientSuffix))) {
          debugPrint(
            'SAFARICOM CONFIRMATION: rejecting candidate '
            'id=${transaction['id']} due to recipient prefix/suffix',
          );
          continue;
        }
        // The SMS states the offer price: a different amount is another
        // transaction.
        if (amount != null &&
            int.tryParse(transaction['amount']?.toString() ?? '') != amount) {
          debugPrint(
            'SAFARICOM CONFIRMATION: rejecting candidate '
            'id=${transaction['id']} due to amount',
          );
          continue;
        }
        candidates.add(transaction);
      }

      debugPrint(
        'SAFARICOM CONFIRMATION: eligible candidates=${candidates.length}',
      );

      // Several rows can match a masked number in a burst; serve them in
      // dial order, one SMS each (see pickSafaricomTransactionCandidate).
      final picked = pickSafaricomTransactionCandidate(
        candidates,
        message: confirmationBody,
        smsTimestamp: smsTimestamp,
        simSubId: smsMessage.subscriptionId,
      );
      if (picked == null) {
        debugPrint(
          candidates.isEmpty
              ? 'SAFARICOM CONFIRMATION: zero candidates; leaving unresolved'
              : 'SAFARICOM CONFIRMATION: every candidate already has its '
                  'confirmation; leaving unresolved',
        );
        return;
      }

      final candidate = picked;
      final transactionId = candidate['id'];
      final previousStatus = candidate['status']?.toString() ?? '';
      debugPrint(
        'SAFARICOM CONFIRMATION: transaction=$transactionId '
        'statusBefore=$previousStatus amount=$amount',
      );

      final updatedRows = await _sqliteService.updateStuff(
        {
          'status': TransactionStatuses.doneConfirmed,
          'ussdReply': '${confirmationBody.trim()}\n$interpunct '
              '${candidate['ussdReply'] ?? ''}',
          'timeStamp': DateTime.now().millisecondsSinceEpoch,
          'canRetry': 0,
        },
        'id = ? AND status IN (?, ?, ?)',
        [
          transactionId,
          TransactionStatuses.advancedUssd,
          TransactionStatuses.successfulPending,
          TransactionStatuses.hasOkoa,
        ],
        'transactions',
      );

      final updated = await _sqliteService.queryCustom(
        'transactions',
        'id = ?',
        [transactionId],
        limit: 1,
      );
      final updatedStatus = updated.firstOrNull?['status']?.toString();
      debugPrint(
        'SAFARICOM CONFIRMATION: transaction=$transactionId '
        'statusAfter=$updatedStatus',
      );

      if (updatedRows == 1 &&
          updatedStatus == TransactionStatuses.doneConfirmed) {
        debugPrint(
          'SAFARICOM CONFIRMATION: confirmed transaction=$transactionId',
        );
        await _sqliteService.resolveSafaricomMessage(
          body: confirmationBody,
          smsTimestamp: smsTimestamp,
        );
        await _releaseInactiveLineFailureOf(transactionId);
        final forwardingJobId = candidate['forwardingJobId']?.toString() ?? '';
        final forwardingSender =
            candidate['forwardingSenderDeviceName']?.toString() ?? '';
        if (forwardingJobId.isNotEmpty && forwardingSender.isNotEmpty) {
          final finalReply = updated.firstOrNull?['ussdReply']?.toString() ??
              confirmationBody.trim();
          final isAlternativeResult =
              candidate['source']?.toString() == 'manual' &&
                  await _completeForwardedAlternativeJobFromConfirmation(
                    forwardingJobId: forwardingJobId,
                    transactionId: transactionId.toString(),
                    ussdReply: finalReply,
                  );
          if (isAlternativeResult) {
            debugPrint(
              'ALT CONFIRMED: Safaricom confirmation matched '
              'jobId=$forwardingJobId, localTransactionId=$transactionId',
            );
          } else {
            debugPrint(
              'SAFARICOM CONFIRMATION: sending forwarding ACK '
              'for transaction=$transactionId',
            );
            await _sendForwardingConfirmation(
              forwardingJobId: forwardingJobId,
              recipientDeviceName: forwardingSender,
              transactionId: transactionId.toString(),
            );
          }
        }
      }
      return;
    }

    final body = smsMessage.body ?? '';
    final safaricomEvidence = SafaricomTransactionEvidence.parse(body);
    final purchaseConfirmed = safaricomEvidence?.kind ==
            SafaricomTransactionMessageKind.giftBundlePurchased ||
        safaricomEvidence?.kind ==
            SafaricomTransactionMessageKind.purchaseAcknowledged;
    final acknowledgedWithoutRecipient =
        safaricomEvidence == null && isSafaricomPurchaseAcknowledgement(body);
    final recommendationSubmitted = safaricomEvidence?.kind ==
        SafaricomTransactionMessageKind.recommendationSubmitted;
    final recommendationSuccessful = safaricomEvidence?.kind ==
        SafaricomTransactionMessageKind.recommendationConfirmed;
    final noCommission = safaricomEvidence?.kind ==
            SafaricomTransactionMessageKind.recommendationNoCommission ||
        isNoCommissionRecommendation(body);
    final hasTotalCommission = RegExp(
      r'total\s+commission',
      caseSensitive: false,
    ).hasMatch(body);
    final recommendationFailed = RegExp(
      r'recommendation\s+failed',
      caseSensitive: false,
    ).hasMatch(body);

    if (!purchaseConfirmed &&
        !acknowledgedWithoutRecipient &&
        !recommendationSubmitted &&
        !recommendationSuccessful &&
        !noCommission &&
        !hasTotalCommission &&
        !recommendationFailed) {
      return;
    }

    final confirmed = purchaseConfirmed ||
        acknowledgedWithoutRecipient ||
        recommendationSuccessful ||
        hasTotalCommission;
    final targetStatus = noCommission
        ? TransactionStatuses.pataTwice
        : recommendationFailed
            ? TransactionStatuses.secondAttempt
            : safaricomEvidence?.targetStatus ??
                (confirmed
                    ? TransactionStatuses.doneConfirmed
                    : TransactionStatuses.successfulPending);

    // Safaricom confirmations can omit the M-PESA code and offer amount. Only
    // use amount when the SMS ties a currency value directly to the offer or
    // bundle; weekly Total Commission is not the purchase amount.
    // A recipient can itself be ten digits, so only treat a ten-character
    // token containing both a letter and a digit as an M-PESA code here.
    final codeMatch = RegExp(
      r'\b(?=[A-Z0-9]*[A-Z])(?=[A-Z0-9]*[0-9])[A-Z0-9]{10}\b',
      caseSensitive: false,
    ).firstMatch(body);
    final code = codeMatch?.group(0) ?? '';
    // "... to 0712345678", "for 0712345678", and "Recommendation failed. The
    // customer 0115452664 has already been recommended."
    final recipientMatch = RegExp(
      r'\b(?:to|for|customer)\s+((?:\+?254|0)?[\d][\d\s().-]{7,15})',
      caseSensitive: false,
    ).firstMatch(body);
    final recipientDigits =
        recipientMatch?.group(1)?.replaceAll(RegExp(r'\D'), '') ?? '';
    final normalizedRecipientNumber =
        recipientDigits.length >= 9 && recipientDigits.length <= 12
            ? normalizeIncomingCallNumber(recipientDigits)
            : '';
    final recipientNumber = safaricomEvidence?.recipientNumber ??
        (normalizedRecipientNumber.length == 9
            ? '0$normalizedRecipientNumber'
            : normalizedRecipientNumber);
    final amountMatch = RegExp(
      r'(?:offer|bundle|purchase|purchased)[^\n]{0,35}?(?:kshs?|kes)\s*([\d,]+)'
      r'|(?:kshs?|kes)\s*([\d,]+)[^\n]{0,25}?(?:offer|bundle|purchase)',
      caseSensitive: false,
    ).firstMatch(body);
    final confirmationAmount = int.tryParse(
          (amountMatch?.group(1) ?? amountMatch?.group(2) ?? '')
              .replaceAll(',', ''),
        ) ??
        noCommissionRecommendationAmount(body);
    final smsTimestamp = smsMessage.date;

    if (code.isEmpty &&
        recipientNumber.isEmpty &&
        !acknowledgedWithoutRecipient) {
      debugPrint(
        'SAFARICOM CONFIRMATION: no transaction code or recipient; '
        'leaving unresolved',
      );
      return;
    }
    if (smsTimestamp == null || smsTimestamp <= 0) {
      debugPrint(
        'SAFARICOM CONFIRMATION: missing SMS timestamp; leaving unresolved',
      );
      return;
    }
    // The same SMS seen again (same timestamp and text) was applied already;
    // applying it again would confirm a second transaction with it.
    if (await _sqliteService.isSafaricomMessageResolved(
      body: body,
      smsTimestamp: smsTimestamp,
    )) {
      debugPrint('SAFARICOM CONFIRMATION: SMS already applied; ignored');
      return;
    }

    const confirmationWindowMs = 20 * 60 * 1000;
    final eligibleStatuses = [
      TransactionStatuses.successfulPending,
      TransactionStatuses.advancedUssd,
      TransactionStatuses.alternativeExecuting,
      TransactionStatuses.error,
      TransactionStatuses.secondAttempt,
      TransactionStatuses.timedOut,
      TransactionStatuses.done,
      TransactionStatuses.advancedQueue,
      // A failed recommendation is never an earlier confirmed sale to the
      // same customer.
      if (!recommendationFailed) TransactionStatuses.doneConfirmed,
      // A confirmation proves the purchase went through, even after Okoa.
      if (targetStatus == TransactionStatuses.doneConfirmed ||
          targetStatus == TransactionStatuses.pataTwice)
        TransactionStatuses.hasOkoa,
      // Pata Twice is final: only its own message finds it again.
      if (targetStatus == TransactionStatuses.pataTwice)
        TransactionStatuses.pataTwice,
    ];
    final eligibleRows = await _sqliteService.queryCustom(
      'transactions',
      'status IN (${List.filled(eligibleStatuses.length, '?').join(', ')}) '
          'AND (timeStamp BETWEEN ? AND ? OR retryStartedAt BETWEEN ? AND ?)',
      // Include the latest retry's durable dispatch time while retaining the
      // original execution timestamp. Both timestamps are correlation evidence;
      // the window itself remains unchanged.
      [
        ...eligibleStatuses,
        smsTimestamp - confirmationWindowMs,
        smsTimestamp + confirmationWindowMs,
        smsTimestamp - confirmationWindowMs,
        smsTimestamp + confirmationWindowMs,
      ],
      columns: [
        'id',
        'transactionId',
        'number',
        'amount',
        'timeStamp',
        'status',
        'ussdReply',
        'retryStartedAt',
        'simSubId',
        'source',
        'forwardingJobId',
        'forwardingSenderDeviceName',
        'firstFailedTimeStamp',
        'retryState',
        'targetOfferId',
      ],
    );
    // A held repeat purchase is never dialed, so no Safaricom message is
    // its own: the one that matches it (same payment, number and amount)
    // belongs to the redo selling it, which may be dialing right now.
    final eligibleTransactions = [
      for (final row in eligibleRows)
        if (!(row['status'] == TransactionStatuses.secondAttempt &&
            isUndialedRepeatHold(row['ussdReply']?.toString())))
          row,
    ];

    var candidates = acknowledgedWithoutRecipient
        ? advancedTransactionsForAcknowledgement(
            eligibleTransactions,
            smsTimestamp: smsTimestamp,
            simSubId: smsMessage.subscriptionId,
          )
        : eligibleTransactions;
    if (code.isNotEmpty) {
      candidates = candidates
          .where((row) => row['transactionId']?.toString() == code)
          .toList();
    }
    if (recipientNumber.isNotEmpty) {
      candidates = candidates.where((row) {
        final storedNumber = normalizeIncomingCallNumber(
          row['number']?.toString() ?? '',
        );
        final rawStoredDigits =
            (row['number']?.toString() ?? '').replaceAll(RegExp(r'\D'), '');
        final normalizedStoredNumber =
            storedNumber.length == 9 && !rawStoredDigits.startsWith('254')
                ? '0$storedNumber'
                : storedNumber;
        return normalizedStoredNumber == recipientNumber;
      }).toList();
    }
    if (confirmationAmount != null) {
      candidates = candidates
          .where((row) =>
              int.tryParse(row['amount']?.toString() ?? '') ==
              confirmationAmount)
          .toList();
    }

    // Every candidate matches what the SMS says; when several do (a burst
    // of confirmations, a redo next to its original, a customer served
    // twice) pick the one this SMS belongs to instead of leaving them all
    // pending. Once the window for a not-yet-stored dial has passed, an SMS
    // only an already-confirmed row matches is given to it so it stops
    // being retried.
    final uniqueCandidate = pickSafaricomTransactionCandidate(
      candidates,
      message: body,
      smsTimestamp: smsTimestamp,
      simSubId: smsMessage.subscriptionId,
      allowConfirmedFallback:
          DateTime.now().millisecondsSinceEpoch - smsTimestamp >
              confirmationWindowMs,
    );
    debugPrint(
      'SAFARICOM CONFIRMATION: candidates=${candidates.length} '
      'picked=${uniqueCandidate?['id']} code=$code '
      'recipient=$recipientNumber amount=$confirmationAmount',
    );
    if (uniqueCandidate == null) {
      if (candidates.isEmpty &&
          !acknowledgedWithoutRecipient &&
          targetStatus == TransactionStatuses.doneConfirmed) {
        final resolvedAmbiguous =
            await _completeAmbiguousAlternativeFromConfirmation(
          recipientNumber: recipientNumber,
          confirmationAmount: confirmationAmount,
          smsTimestamp: smsTimestamp,
          confirmationBody: body,
        );
        if (resolvedAmbiguous) return;
      }
      if (retryUnresolvedMessages) {
        await _sqliteService.recordUnresolvedSafaricomMessage(
          body: body,
          smsTimestamp: smsTimestamp,
        );
        // Close the race where the transaction row is inserted between the
        // first lookup and recording this message as unresolved.
        await updateWithMessage(
          smsMessage,
          retryUnresolvedMessages: false,
          notifyReplies: notifyReplies,
        );
        return;
      }
      debugPrint(
        'SAFARICOM CONFIRMATION: ${candidates.isEmpty ? 'no' : 'ambiguous'} '
        'eligible match; candidates=${candidates.length}, code=$code, '
        'recipient=$recipientNumber, amount=$confirmationAmount. '
        'Leaving transactions unchanged.',
      );
      return;
    }

    final candidate = uniqueCandidate;
    final transactionId = candidate['id'];
    final currentStatus = candidate['status']?.toString() ?? '';
    final status = recommendationFailed
        ? (currentStatus == TransactionStatuses.alternativeExecuting
            ? TransactionStatuses.alternativeFailed
            : TransactionStatuses.secondAttempt)
        : targetStatus;
    final updatedRows = await _sqliteService.reconcileSafaricomTransaction(
      transactionId: int.tryParse(transactionId.toString()) ?? -1,
      targetStatus: status,
      message: body,
    );
    if (updatedRows != 1) {
      final latest = await _sqliteService.queryCustom(
        'transactions',
        'id = ?',
        [transactionId],
        columns: ['status'],
        limit: 1,
      );
      if (isFinalSaleStatus(latest.firstOrNull?['status']?.toString())) {
        await _sqliteService.resolveSafaricomMessage(
          body: body,
          smsTimestamp: smsTimestamp,
        );
      }
      debugPrint(
        'SAFARICOM CONFIRMATION: transaction=$transactionId was not updated '
        '(row count=$updatedRows); leaving state unchanged',
      );
      return;
    }
    await _sqliteService.resolveSafaricomMessage(
      body: body,
      smsTimestamp: smsTimestamp,
    );

    final number = int.tryParse(candidate['number']?.toString() ?? '') ?? 0;
    final amount = int.tryParse(candidate['amount']?.toString() ?? '') ?? 0;
    debugPrint(
      'SAFARICOM CONFIRMATION: updated transaction=$transactionId '
      'from=$currentStatus to=$status',
    );
    if (isFinalSaleStatus(status)) {
      await _releaseInactiveLineFailureOf(transactionId);
    }
    // Safaricom said by SMS, not in the USSD reply, that the customer was
    // already recommended: the admin alert has not gone out yet.
    if (status == TransactionStatuses.secondAttempt &&
        currentStatus != TransactionStatuses.secondAttempt) {
      unawaited(AppAlertService.instance.reportTransactionResult(
        status: status,
        number: number,
        amount: amount,
        offerId: int.tryParse(candidate['targetOfferId']?.toString() ?? ''),
        customerName: candidate['source']?.toString(),
      ));
    }

    if (status == TransactionStatuses.successfulPending &&
        candidate['source']?.toString() == 'manual') {
      final forwardingJobId = candidate['forwardingJobId']?.toString() ?? '';
      if (forwardingJobId.isNotEmpty) {
        debugPrint(
          'ALT_QUEUE: T$transactionId Successful(Pending)',
        );
        await _reportForwardedAlternativeFirstSuccess(
          forwardingJobId: forwardingJobId,
          transactionId: transactionId.toString(),
          ussdReply: body,
        );
      }
    }

    if (isFinalSaleStatus(status)) {
      final forwardingJobId = candidate['forwardingJobId']?.toString() ?? '';
      final forwardingSender =
          candidate['forwardingSenderDeviceName']?.toString() ?? '';
      if (forwardingJobId.isNotEmpty && forwardingSender.isNotEmpty) {
        final isAlternativeResult =
            candidate['source']?.toString() == 'manual' &&
                await _completeForwardedAlternativeJobFromConfirmation(
                  forwardingJobId: forwardingJobId,
                  transactionId: transactionId.toString(),
                  ussdReply: body,
                );
        if (!isAlternativeResult) {
          await _sendForwardingConfirmation(
            forwardingJobId: forwardingJobId,
            recipientDeviceName: forwardingSender,
            transactionId: transactionId.toString(),
            resultStatus: status,
          );
        }
      }
    }

    // The acknowledgement already replied; the later "You have purchased"
    // message for the same transaction must not reply again.
    // Nor does Pata Twice news about a sale the customer was already told
    // went through.
    final alreadyConfirmed = isFinalSaleStatus(currentStatus);
    if (notifyReplies && !alreadyConfirmed) {
      processReply(
        number,
        status,
        (candidate['source'] ?? 'unknown').toString().split(' ').first,
        (candidate['source'] ?? 'unknown').toString().split(' ').length > 1
            ? (candidate['source'] ?? 'unknown').toString().split(' ')[1]
            : '',
        amount,
        transactionKey: candidate['transactionId']?.toString(),
      );
    }
  }

  /// Gives held inactive-line failures (see [isInactiveLineFailureMessage])
  /// to the Successful(Pending) transactions they belong to, by
  /// [matchInactiveLineFailures], and moves those to Okoa. The customer gets
  /// the Has Okoa reply (My Replies) and the admin its alerts, as when Okoa
  /// is the dial's own result. For a job forwarded from another phone, that
  /// phone is told, so its copy moves from Forwarded (Pending) to Okoa too.
  Future<void> resolveInactiveLineFailures() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final failureRows = await _sqliteService.unassignedInactiveLineFailures(
      since: now - inactiveLineFailureExpiry.inMilliseconds,
    );
    if (failureRows.isEmpty) return;
    final failures = [
      for (final row in failureRows)
        InactiveLineFailure(
          id: row['id'] as int,
          smsTimestamp:
              int.tryParse(row['smsTimestamp']?.toString() ?? '') ?? 0,
          simSubId: int.tryParse(row['simSubId']?.toString() ?? ''),
        ),
    ];
    final earliest =
        failures.first.smsTimestamp - inactiveLineFailureWindow.inMilliseconds;
    final pendingRows = await _sqliteService.queryCustom(
      'transactions',
      'status = ? AND (timeStamp >= ? OR retryStartedAt >= ?)',
      [TransactionStatuses.successfulPending, earliest, earliest],
      columns: [
        'id',
        'timeStamp',
        'retryStartedAt',
        'simSubId',
        'source',
        'forwardingJobId',
        'forwardingSenderDeviceName',
        'number',
        'amount',
        'transactionId',
      ],
    );
    final rowsById = {for (final row in pendingRows) row['id'] as int: row};
    final pending = [
      for (final row in pendingRows)
        PendingPurchase(
          id: row['id'] as int,
          // The latest dial: a retry dials again after the first attempt.
          dialedAt: [
            int.tryParse(row['timeStamp']?.toString() ?? '') ?? 0,
            int.tryParse(row['retryStartedAt']?.toString() ?? '') ?? 0,
          ].reduce((a, b) => a > b ? a : b),
          simSubId: switch (int.tryParse(row['simSubId']?.toString() ?? '')) {
            final sim? when sim >= 0 => sim,
            _ => null,
          },
        ),
    ];

    for (final (failureId, transactionId) in matchInactiveLineFailures(
        failures: failures, pending: pending, now: now)) {
      final assigned = await _sqliteService.assignInactiveLineFailure(
        failureId: failureId,
        transactionId: transactionId,
      );
      debugPrint(
        'INACTIVE LINE FAILURE: failure=$failureId '
        '${assigned ? 'moved' : 'could not move'} transaction=$transactionId '
        'to Okoa',
      );
      if (!assigned) continue;
      final row = rowsById[transactionId]!;
      final forwardingJobId = row['forwardingJobId']?.toString() ?? '';
      final forwardingSender =
          row['forwardingSenderDeviceName']?.toString() ?? '';
      // An alternative run for another phone reports through its own result
      // channel; only a forwarded SMS job is reported here.
      final isAlternative = row['source']?.toString() == 'manual';
      if (forwardingJobId.isNotEmpty &&
          forwardingSender.isNotEmpty &&
          !isAlternative) {
        await _sendForwardingConfirmation(
          forwardingJobId: forwardingJobId,
          recipientDeviceName: forwardingSender,
          transactionId: transactionId.toString(),
          resultStatus: TransactionStatuses.hasOkoa,
        );
      }
      // An alternative run belongs to another phone's customer: that phone
      // replies to them.
      if (isAlternative) continue;
      final number = int.tryParse(row['number']?.toString() ?? '') ?? 0;
      final amount = int.tryParse(row['amount']?.toString() ?? '') ?? 0;
      final name = row['source']?.toString().trim() ?? '';
      final nameParts = name.split(RegExp(r'\s+'));
      unawaited(AppAlertService.instance.reportTransactionResult(
        status: TransactionStatuses.hasOkoa,
        number: number,
        amount: amount,
        customerName: name,
      ));
      if (number <= 0) continue;
      await processReply(
        number,
        TransactionStatuses.hasOkoa,
        nameParts.first,
        nameParts.length > 1 ? nameParts[1] : '',
        amount,
        transactionKey: row['transactionId']?.toString(),
      );
    }
  }

  /// Gives held temporary failures (see [isSafaricomRetryFailureMessage]),
  /// once they have waited [safaricomRetryFailureWait] for a confirmation, to
  /// the Successful(Pending) transactions they belong to, by
  /// [matchInactiveLineFailures], and moves those to Error for auto retry. The
  /// customer gets no SMS. An alternative run for another phone stays pending
  /// with the SMS in its reply: that phone already has its first result.
  Future<void> resolveSafaricomRetryFailures() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final failureRows = await _sqliteService.unassignedSafaricomRetryFailures(
      since: now - inactiveLineFailureExpiry.inMilliseconds,
      until: now - safaricomRetryFailureWait.inMilliseconds,
    );
    if (failureRows.isEmpty) return;
    final failures = [
      for (final row in failureRows)
        InactiveLineFailure(
          id: row['id'] as int,
          smsTimestamp:
              int.tryParse(row['smsTimestamp']?.toString() ?? '') ?? 0,
          simSubId: int.tryParse(row['simSubId']?.toString() ?? ''),
        ),
    ];
    final earliest =
        failures.first.smsTimestamp - inactiveLineFailureWindow.inMilliseconds;
    final pendingRows = await _sqliteService.queryCustom(
      'transactions',
      'status = ? AND (timeStamp >= ? OR retryStartedAt >= ?)',
      [TransactionStatuses.successfulPending, earliest, earliest],
      columns: [
        'id',
        'timeStamp',
        'retryStartedAt',
        'simSubId',
        'forwardingJobId'
      ],
    );
    final rowsById = {for (final row in pendingRows) row['id'] as int: row};
    final pending = [
      for (final row in pendingRows)
        PendingPurchase(
          id: row['id'] as int,
          // The latest dial: a retry dials again after the first attempt.
          dialedAt: [
            int.tryParse(row['timeStamp']?.toString() ?? '') ?? 0,
            int.tryParse(row['retryStartedAt']?.toString() ?? '') ?? 0,
          ].reduce((a, b) => a > b ? a : b),
          simSubId: switch (int.tryParse(row['simSubId']?.toString() ?? '')) {
            final sim? when sim >= 0 => sim,
            _ => null,
          },
        ),
    ];

    for (final (failureId, transactionId) in matchInactiveLineFailures(
        failures: failures,
        pending: pending,
        now: now,
        wait: safaricomRetryFailureWait)) {
      final forwardingJobId =
          rowsById[transactionId]!['forwardingJobId']?.toString() ?? '';
      final isAlternative = forwardingJobId.isNotEmpty &&
          await _sqliteService.getAlternativeJob(forwardingJobId) != null;
      final assigned = await _sqliteService.assignSafaricomRetryFailure(
        failureId: failureId,
        transactionId: transactionId,
        moveToError: !isAlternative,
      );
      debugPrint(
        'SAFARICOM RETRY FAILURE: failure=$failureId '
        '${assigned ? 'given to' : 'could not be given to'} '
        'transaction=$transactionId, alternative=$isAlternative',
      );
    }
  }

  /// After [transactionId] was confirmed: it was not the purchase that
  /// failed, so a failure given to it is freed, and held failures are
  /// matched again with one purchase fewer to choose from.
  Future<void> _releaseInactiveLineFailureOf(Object? transactionId) async {
    final id = int.tryParse(transactionId?.toString() ?? '');
    if (id == null) return;
    if (await _sqliteService.releaseInactiveLineFailureOf(id) > 0) {
      debugPrint(
        'INACTIVE LINE FAILURE: transaction=$id was confirmed; its failure '
        'is matched again',
      );
    }
    await resolveInactiveLineFailures();
  }

  Future<void> _retryUnresolvedSafaricomMessages() async {
    final messages = await _sqliteService.getUnresolvedSafaricomMessages();
    for (final message in messages) {
      await updateWithMessage(
        TransactionMessage(
          body: message['body']?.toString() ?? '',
          date: int.tryParse(message['smsTimestamp']?.toString() ?? ''),
        ),
        retryUnresolvedMessages: false,
        notifyReplies: false,
      );
    }
  }

  String alterMpesaMessage(String smsMessage, int amount) {
    return smsMessage.replaceFirst(
      RegExp(
        r'(?:(((K?)sh(s?)[\s:]?)|kes[\s:]?)(\d{1,6}(?:,\d{3})*(?:\.\d+)?))|(\d{1,6}(?:,\d{3})*(?:\.\d+)?)[\s:]?((K?)sh(s?)|kes)',
        caseSensitive: false,
      ),
      'Ksh$amount.00',
    );
  }

  /// What the customer's waiting transaction [transactionKey] still needs
  /// (a top-up or a repeat fee), for the topu? placeholder.
  Future<int?> _awaitedTopUp(int number, String? transactionKey) async {
    final key = transactionKey?.trim() ?? '';
    if (key.isEmpty) return null;
    final rows = await _sqliteService.queryCustom(
      'transactions',
      'number = ? AND transactionId = ? AND awaitingTopUp = 1',
      [number, key],
      columns: ['requiredTopUp'],
      orderBy: 'id DESC',
      limit: 1,
    );
    return int.tryParse(rows.firstOrNull?['requiredTopUp']?.toString() ?? '');
  }

  String fillReplyTemplate(
    String template, {
    required int number,
    String? firstName,
    String? lastName,
    int? amount,
    int? topUp,
  }) {
    return template
        .replaceAll('topu?', topUp?.toString() ?? '')
        .replaceAll('grti?', getGreeting(withEmoji: false))
        .replaceAll('numb?', number.toString())
        .replaceAll('fnam?', firstName ?? '')
        .replaceAll('lnam?', lastName ?? '')
        .replaceAll('amnt?', amount?.toString() ?? '')
        .replaceAll('time?', getNormalTime(DateTime.now()))
        .replaceAll('date?', getNormalDate(DateTime.now()))
        .replaceAll('dayw?', getDayOfWeek(DateTime.now()));
  }

  Future<void> recordClientPurchase(
      String phoneNumber, String senderName) async {
    final clientService = ClientService();

    // Check if client exists
    Client? existingClient = await clientService.getClientByPhone(phoneNumber);

    if (existingClient != null) {
      // Update existing client
      final updatedClient = existingClient.copyWith(
        lastBought: DateTime.now(),
        noOfPurchases: existingClient.noOfPurchases + 1,
      );
      await clientService.updateClient(updatedClient);
    } else {
      // Create new client
      final nameParts = senderName.trim().split(' ');
      final firstName = nameParts.isNotEmpty ? nameParts.first : 'Unknown';
      final lastName =
          nameParts.length > 1 ? nameParts.skip(1).join(' ') : 'Client';

      final newClient = Client(
        firstName: firstName,
        lastName: lastName,
        phoneNumber: phoneNumber,
        createdAt: DateTime.now(),
        lastBought: DateTime.now(),
        noOfPurchases: 1,
      );

      await clientService.insertClient(newClient);
    }
  }

  /// Rewards: dials offer [offerId]'s bundle to [number] on this phone, as a
  /// free bundle the customer's points paid for. The row is marked source
  /// 'reward': it is never retried by itself (RewardsService retries it),
  /// earns no points, and costs its bundle price in Business Insights.
  Future<RewardDial> dialReward(int number, int offerId) async {
    const notDialed = (transactionId: null, status: null);
    final offers = await _sqliteService.queryCustom(
      'ussdCodes',
      'id = ?',
      [offerId],
      limit: 1,
    );
    if (offers.isEmpty) return notDialed;
    final offer = offers.first;
    // An amount the forwarding rules send to a paired phone: the free bundle
    // goes there too, like any payment of that amount.
    final rewardAmount = int.tryParse(offer['amount']?.toString() ?? '') ?? 0;
    if (rewardAmount > 0 &&
        await _hasPairedDeviceRouteForAmount(rewardAmount)) {
      return _forwardReward(number, offerId, rewardAmount);
    }
    final code = await selectBongaUssdCode(offerId);
    if (code.trim().isEmpty) return notDialed;
    final id = await transactGivenUssdAndDialSim(
      replaceNWithNumber(code, number),
      int.tryParse(offer['dialSim']?.toString() ?? '') ?? -1,
      int.tryParse(offer['amount']?.toString() ?? '') ?? 0,
      offer['isAdvanced'] == 1,
      number,
      message: 'Reward: free bundle for 0$number',
    );
    if (id == null) return notDialed;
    await _sqliteService.updateStuff(
      {'source': 'reward', 'canRetry': 0, 'targetOfferId': offerId},
      'id = ?',
      [id],
      'transactions',
    );
    final rows = await _sqliteService.queryCustom(
      'transactions',
      'id = ?',
      [id],
      columns: ['status'],
      limit: 1,
    );
    return (
      transactionId: id,
      status: rows.firstOrNull?['status']?.toString(),
    );
  }

  /// A free bundle of [amount] for [number] sent to the paired phone the
  /// forwarding rules name, with the customer's name from My clients. Once
  /// a row is saved it is the job's: a paired phone that cannot take it now
  /// gets it from the usual forwarding retries, so it is reported as handed
  /// over (Forwarded pending), never dialed again by the rewards.
  Future<RewardDial> _forwardReward(int number, int offerId, int amount) async {
    const notDialed = (transactionId: null, status: null);
    final saved = await ClientService().savedNameOf(number);
    final name = saved == null
        ? 'REWARD CUSTOMER'
        : '${saved.firstName} ${saved.lastName}'.trim().toUpperCase();
    final now = DateTime.now();
    final code = rewardBundleCode(now);
    final body = rewardBundleMessage(
        code: code, amount: amount, name: name, number: number, at: now);
    final result = await forwardIfNeeded(
      amount,
      body.length > 160 ? body.substring(0, 160) : body,
      body,
      code,
      number,
      name,
      false,
    );
    var id = result.transactionId;
    if (result.state == ForwardingAttemptState.configuredButUnavailable ||
        result.state == ForwardingAttemptState.configuredButPaused) {
      id = await _persistUnavailableForwardingTransaction(
        transactionId: id,
        initialMessage: body,
        transactionCode: code,
        number: number,
        amount: amount,
        source: name,
        destinationPaused:
            result.state == ForwardingAttemptState.configuredButPaused,
      );
    } else if (result.state != ForwardingAttemptState.forwardedSuccessfully) {
      return notDialed;
    }
    if (id == null) return notDialed;
    // A free bundle: a cost in Business Insights, never a sale for points.
    await _sqliteService.updateStuff(
      {'source': 'reward', 'targetOfferId': offerId},
      'id = ?',
      [id],
      'transactions',
    );
    debugPrint('REWARDS: free bundle for 0$number (KSh $amount) forwarded; '
        'state=${result.state.name}');
    return (transactionId: id, status: TransactionStatuses.forwardedPending);
  }

  /// Rewards: whether a free bundle of offer [offerId] for [number] now would
  /// be a Bingwa repeat purchase (no commission), so it waits for midnight.
  Future<bool> rewardWouldRepeat(int number, int offerId) async {
    final offers = await _sqliteService.queryCustom(
      'ussdCodes',
      'id = ?',
      [offerId],
      limit: 1,
    );
    if (offers.isEmpty) return false;
    final offer = offers.first;
    if (!await _isBingwaOffer(offer, await selectBongaUssdCode(offerId))) {
      return false;
    }
    return _boughtOfferToday(
      number,
      offerId,
      int.tryParse(offer['amount']?.toString() ?? '') ?? 0,
    );
  }

  Future<String> selectBongaUssdCode(int id) async {
    // Load the ussdCodes row
    List<Map<String, dynamic>> ussdCodeItem = await _sqliteService.queryCustom(
      'ussdCodes',
      'id = ?',
      [id],
    );

    if (ussdCodeItem.isEmpty) return '';

    final row = ussdCodeItem.first;

    debugPrint('USSD DEBUG: ussdCodes row for id=$id: $row');

    final variants = await _sqliteService.queryCustom(
      'ussdCodeVariants',
      'ussdCodeId = ?',
      [id],
    );

    debugPrint('USSD DEBUG: variants for id=$id: $variants');

// choose active variant code for this ussdCode id
    String activeCode = await _getActiveVariantCode(row['id']);

    debugPrint('USSD DEBUG: activeCode for id=$id: "$activeCode"');

    if (row['usesBongaPoints'] == null || row['usesBongaPoints'] == 0) {
      return activeCode;
    }

    List<dynamic> reply = await _phoneService.makeMyRequest(
      row['balanceCheckCode'],
      row['dialSim'],
    );

    int bongaBalance = await getBongaBalance(reply[0]);

    if (bongaBalance > (row['bongaPointsPerTransaction'] ?? 0)) {
      return activeCode;
    }

    return row['fallbackCode'] ?? activeCode;
  }

  Future<String> _getActiveVariantCode(int ussdCodeId) async {
    try {
      final variant = await _getActiveVariantRow(ussdCodeId);

      if (variant == null) {
        return '';
      }

      return variant['code']?.toString() ?? '';
    } catch (e) {
      return '';
    }
  }

  Future<Map<String, dynamic>?> _getActiveVariantRow(int ussdCodeId) async {
    final variants = await _sqliteService.queryCustom(
      'ussdCodeVariants',
      'ussdCodeId = ?',
      [ussdCodeId],
    );

    if (variants.isEmpty) {
      return null;
    }

    final now = DateTime.now();
    final curMin = now.hour * 60 + now.minute;

    Map<String, dynamic>? fallback;
    for (final variant in variants) {
      fallback ??= variant;
      final s = variant['startTime']?.toString() ?? '';
      final e = variant['endTime']?.toString() ?? '';
      if (s.isEmpty && e.isEmpty) return variant;
      if (s.isEmpty || e.isEmpty) return variant;

      try {
        final sParts = s.split(':');
        final eParts = e.split(':');
        final sMin = int.parse(sParts[0]) * 60 + int.parse(sParts[1]);
        final eMin = int.parse(eParts[0]) * 60 + int.parse(eParts[1]);
        if (sMin <= eMin) {
          if (curMin >= sMin && curMin < eMin) return variant;
        } else {
          if (curMin >= sMin || curMin < eMin) return variant;
        }
      } catch (_) {
        return variant;
      }
    }

    return fallback;
  }

  Future<Map<String, dynamic>?> _getActiveVariantWithLegacyFallback(
    int ussdCodeId,
  ) async {
    final variantRow = await _getActiveVariantRow(ussdCodeId);
    final legacyRows = await _sqliteService.queryCustom(
      'ussdCodes',
      'id = ?',
      [ussdCodeId],
      limit: 1,
    );

    if (variantRow == null) {
      return legacyRows.isNotEmpty
          ? Map<String, dynamic>.from(legacyRows.first)
          : null;
    }

    // Query rows from sqflite are read-only; copy before mutating below.
    final variant = Map<String, dynamic>.from(variantRow);

    if (legacyRows.isNotEmpty) {
      final legacy = legacyRows.first;
      variant['alternativeUssdCode'] ??= legacy['alternativeUssdCode'];
      variant['runAltOn'] ??= legacy['runAltOn'];
      variant['altIsAdvanced'] ??= legacy['altIsAdvanced'];
      variant['altDelayMinutes'] ??= legacy['altDelayMinutes'];
    }

    return variant;
  }

  Future<Map<String, dynamic>> getOfferSignature(
      String code, int number, int simSubId) async {
    code = replaceNWithNumber(code, number);
    PhoneService phoneService = PhoneService();
    return (await phoneService.makeMyRequest(
      code,
      simSubId,
    ))[2];
  }

  Future<void> unmaskFromCall(String number) async {
    number = normalizeIncomingCallNumber(number);

    if (number.isEmpty) {
      return;
    }

    // llok for transactions with status masked which can
    // fit the number in the initialMessage

    List<Map<String, dynamic>> transactions = await _sqliteService.queryCustom(
      'transactions',
      'status = ?',
      [TransactionStatuses.masked],
    );

    for (var transaction in transactions) {
      String initialMessage = transaction['initialMessage'] ?? '';
      String? unmaskedReply = unmaskNumberInMessage(number, initialMessage);

      if (unmaskedReply != null) {
        int? newTxId = await makeTransactionGivenSmsBody(unmaskedReply);
        if (newTxId != null) {
          await purgeAndMerge(newTxId, transaction['id']);
        }
        return;
      }
    }

    // unmaskNumberInMessage(number, message)
  }

  Future<UssdCode> getUssdCodeForAmount(int amount) async {
    List response = await _sqliteService.queryCustom(
      'ussdCodes',
      'amount = ?',
      [amount],
    );

    if (response.isEmpty) {
      // Return a default UssdCode
      return UssdCode(
        id: -1,
        code: '',
        amount: 0,
        fromSim: -1,
        canRetry: false,
        isAdvanced: false,
        enabled: false,
      );
    }

    final ussdId = response.first['id'];
    final variantCode = await _getActiveVariantCode(ussdId);

    return UssdCode(
      id: response.first['id'],
      code: variantCode,
      amount: response.first['amount'] ?? 0,
      fromSim: response.first['fromSim'],
      canRetry: response.first['canRetry'] != 0,
      isAdvanced: response.first['isAdvanced'] != 0,
      enabled: response.first['enabled'] != 0,
    );
  }

  // check if sms message has "please call" and if it does,
  // extract the number from the address and look for a transaction
  // that is TransactionStatuses.paused with that hashed number in the message
  // and unmask the message and return it
  Future<String?> sortClientText(SmsMessage message) async {
    if (message.body != null
        // &&
        //     RegExp(r'please call|tried to|tried calling', caseSensitive: false)
        //         .hasMatch(message.body!)
        ) {
      int number = extract9DigitNumber(message.address ?? "");
      int numberInText = extract9DigitNumber(message.body ?? "");

      // remove leading 254 if present
      if (number.toString().startsWith('254')) {
        number = int.parse(number.toString().substring(3));
      }

      // SMS bot: a trigger (BUY) or an answer in the sender's open session
      // is the bot's, and nothing else is done with it.
      try {
        if (await SmsBotService().handle(
            message.address ?? '', message.body!,
            receivedAt: message.date)) {
          return null;
        }
      } catch (e) {
        debugPrint('SMS BOT: customer text not handled: $e');
      }

      // Rewards: a friend's code (BS4821), POINTS or REDEEM. Such a text has
      // no phone number, so what follows only unmasks a waiting payment of
      // the sender, as for any text from them.
      try {
        await RewardsService()
            .handleCustomerText(message.address ?? '', message.body!);
      } catch (e) {
        debugPrint('REWARDS: customer text not handled: $e');
      }

      // "Buy for another number" by SMS: the one other number in the text.
      final buyFor = await SmsBuyForAnother.isEnabled()
          ? SmsBuyForAnother.recipientIn(message.body!, message.address ?? '')
          : null;

      List<Map<String, dynamic>> pausedTransactions = await _sqliteService
          .queryCustom('transactions', 'status = ? OR status = ?',
              [TransactionStatuses.masked, TransactionStatuses.paused]);

      if (pausedTransactions.isNotEmpty) {
        for (var transaction in pausedTransactions) {
          String initialMessage = transaction['initialMessage'] ?? '';
          String? unmaskedReply =
              unmaskNumberInMessage('0$number', initialMessage);

          if (unmaskedReply != null) {
            // The payer, whose payment is waiting, asks for another number.
            if (buyFor != null) {
              unmaskedReply = ShopOrderService.replacePayerNumber(
                  unmaskedReply, '0$number', buyFor);
              debugPrint('SMS BUY FOR ANOTHER: waiting payment of 0$number '
                  'goes to $buyFor');
            }
            int? newTxId = await makeTransactionGivenSmsBody(unmaskedReply);
            if (newTxId != null) {
              await purgeAndMerge(newTxId, transaction['id']);
            }
            return unmaskedReply;
          }

          unmaskedReply =
              unmaskNumberInMessage('0$numberInText', initialMessage);
          if (unmaskedReply != null) {
            int? newTxId = await makeTransactionGivenSmsBody(unmaskedReply);
            if (newTxId != null) {
              await purgeAndMerge(newTxId, transaction['id']);
            }
            return unmaskedReply;
          }
        }
      }

      // No payment is waiting: the request is for the payer's next one.
      if (buyFor != null) {
        await SmsBuyForAnother().remember(message.address ?? '', message.body!);
        debugPrint('SMS BUY FOR ANOTHER: 0$number asked for $buyFor');
        return null;
      }

      // check message content for a valid phone number(s) using extract9DigitNumber
      sortMessageContent(message);
    }
    return null;
  }

  Future<String?> sortMessageContent(SmsMessage smsMessage) async {
    // reply might contain phone number.
    int number = extract9DigitNumber(smsMessage.body ?? "");

    String mpesaCode = getMpesaCode(smsMessage.body ?? "");

    if (number == 0) return null;

    Map<String, dynamic>? transaction = (await _sqliteService.queryCustom(
      'transactions',
      '(status = ? OR status = ?) AND transactionId = ?',
      [TransactionStatuses.masked, TransactionStatuses.paused, mpesaCode],
    ))
        .firstOrNull;

    if (transaction == null) return null;

    // for (var transaction in transactions) {
    String initialMessage = transaction['initialMessage'] ?? '';
    String? unmaskedReply = unmaskNumberInMessage('0$number', initialMessage);

    if (unmaskedReply != null) {
      // new client
      Client client = Client.fromMpesaMessage(unmaskedReply);

      // Only saves the client: the transaction made below counts the purchase.
      await ClientService().insertClient(client.copyWith(noOfPurchases: 0));

      int? newTxId = await makeTransactionGivenSmsBody(unmaskedReply);
      if (newTxId != null) {
        await purgeAndMerge(newTxId, transaction['id']);
      }
      return unmaskedReply;
    }

    return null;
  }

  String normalizeIncomingCallNumber(String? number) {
    if (number == null || number.trim().isEmpty) {
      return '';
    }

    String normalized = number.replaceAll(RegExp(r'[^0-9+]'), '');

    if (normalized.startsWith('+254')) {
      normalized = '0${normalized.substring(4)}';
    } else if (normalized.startsWith('254')) {
      normalized = '0${normalized.substring(3)}';
    }

    if (normalized.length < 7) {
      return '';
    }

    return normalized;
  }

  // autoScheduleFailedRecommendations
  ///
  /// With [repeatPurchasesOnly] (the setting is off), only held Bingwa repeat
  /// purchases are redone: their customer was told they are sold at midnight.
  Future<void> autoScheduleFailedRecommendations({
    bool repeatPurchasesOnly = false,
  }) async {
    int timestamp24HoursAgo = DateTime.now().millisecondsSinceEpoch -
        Duration(hours: 24).inMilliseconds;

    // Not redone here: a forwarded Second Attempt the destination phone
    // reported back (pataMoreJobId; that phone redoes it itself), and one the
    // customer already topped up (it continued as the combined amount).
    // Oldest first, so the dials and their confirmations keep one order.
    List<Map<String, dynamic>> failedRecommendations =
        await _sqliteService.queryCustom(
      'transactions',
      'status = ? AND timestamp > ? AND '
          "COALESCE(pataMoreJobId, '') = '' AND "
          "COALESCE(topUpTransactionId, '') = '' AND "
          'NOT EXISTS (SELECT 1 FROM transactions child '
          'WHERE child.parentTransactionId = transactions.id)'
          '${repeatPurchasesOnly ? ' AND ussdReply LIKE ?' : ''}',
      [
        TransactionStatuses.secondAttempt,
        timestamp24HoursAgo,
        if (repeatPurchasesOnly) '%$repeatPurchaseHoldMark%',
      ],
      orderBy: 'timeStamp ASC, id ASC',
    );

    for (var recommendation in failedRecommendations) {
      final originalId = int.tryParse(recommendation['id']?.toString() ?? '');
      if (originalId == null) continue;
      String? initialMessage = recommendation['initialMessage'];

      // A repeat purchase held by a paired phone: the phone that forwarded
      // it (Phone A) sends it back to be sold, so it is sold once.
      if (isRepeatPurchaseHold(recommendation['ussdReply']?.toString())) {
        final recipient = recommendation['forwardingRecipientDeviceName']
                ?.toString()
                .trim() ??
            '';
        final sender =
            recommendation['forwardingSenderDeviceName']?.toString().trim() ??
                '';
        if (recipient.isNotEmpty && initialMessage != null) {
          await _reforwardHeldRepeatPurchase(
            recommendation,
            body: "Yesterday's transaction redone: $initialMessage",
            amount: int.tryParse(recommendation['amount']?.toString() ?? '') ??
                getAmount(initialMessage),
            feePaid: false,
          );
          continue;
        }
        if (sender.isNotEmpty) continue;
      }

      if (initialMessage != null) {
        initialMessage = "Yesterday's transaction redone: $initialMessage";

        int? newTxId = await makeTransactionGivenSmsBody(
          initialMessage,
          retryTransactionId: originalId,
        );
        if (newTxId != null) {
          await purgeAndMerge(newTxId, originalId);
        }
      }
    }
  }

  /// Batch upload clients to server at midnight ±50 minutes.
  /// Max 1000 clients per day. Sends 50 clients per request.
  /// Tracks last uploaded client ID to resume from where it left off.
  Future<void> uploadClientsToBatchServer() async {
    try {
      const int maxClientsPerDay = 1000;
      const int clientsPerRequest = 50;
      final BackendService backendService = BackendService();

      // Check if we've already uploaded today
      String? lastUploadDate = await getClientBatchUploadDate();
      String todayDate = DateTime.now().toIso8601String().split('T')[0];

      int uploadedToday = 0;

      // Reset counter if it's a new day
      if (lastUploadDate != todayDate) {
        uploadedToday = 0;
        await setClientBatchUploadDate(todayDate);
        await setClientBatchUploadCount(0);
      } else {
        uploadedToday = await getClientBatchUploadCount();
      }

      // Check if we've exceeded daily limit
      if (uploadedToday >= maxClientsPerDay) {
        debugPrint(
            'Client batch upload: Daily limit ($maxClientsPerDay) reached');
        return;
      }

      // Get the last uploaded client ID
      int? lastUploadedId = await getLastUploadedClientId();
      lastUploadedId ??= 0;

      // Query all clients ordered by ID, starting after the last uploaded ID
      List<Map<String, dynamic>> allClients = await _sqliteService.queryAll(
        'clients',
        where: 'id > ?',
        whereArgs: [lastUploadedId],
        orderBy: 'id ASC',
      );

      if (allClients.isEmpty) {
        debugPrint('Client batch upload: No new clients to upload');
        return;
      }

      // Calculate how many clients we can upload today
      int remainingQuota = maxClientsPerDay - uploadedToday;
      int clientsToUpload = min(allClients.length, remainingQuota);

      // Split into batches of 50
      for (int i = 0; i < clientsToUpload; i += clientsPerRequest) {
        int end = min(i + clientsPerRequest, clientsToUpload);
        List<Map<String, dynamic>> batch = allClients.sublist(i, end);

        // Convert batch to Map<int, Map>
        Map<int, Map<String, dynamic>> batchMap = {};
        int lastIdInBatch = 0;

        for (var client in batch) {
          int clientId = client['id'] as int;
          batchMap[clientId] = client;
          lastIdInBatch = clientId;
        }

        try {
          // Send batch to server
          final response = await backendService.post(
            '/api/clients/batch-upload',
            body: {
              'clients': batchMap,
            },
          );

          if (response['success'] == true) {
            // Update last uploaded client ID
            await setLastUploadedClientId(lastIdInBatch);

            // Increment upload count
            int newCount = await getClientBatchUploadCount();
            await setClientBatchUploadCount(newCount + batch.length);

            debugPrint(
                'Client batch upload: Uploaded ${batch.length} clients (total: ${newCount + batch.length}/$maxClientsPerDay)');
          } else {
            debugPrint(
                'Client batch upload failed: ${response['message'] ?? 'Unknown error'}');
            // Don't break, try next batch
          }
        } catch (e) {
          debugPrint('Client batch upload request error: $e');
          // Don't break, try next batch
        }

        // Check if we've reached daily limit
        int totalUploaded = await getClientBatchUploadCount();
        if (totalUploaded >= maxClientsPerDay) {
          debugPrint(
              'Client batch upload: Reached daily limit ($maxClientsPerDay)');
          break;
        }
      }
    } catch (e) {
      debugPrint('Client batch upload error: $e');
    }
  }

  Future<void> purgeAndMerge(int toPurgeId, int toMergeId) async {
    // The redo kept the row itself (a retry kept as Paused): nothing to
    // merge, and merging would delete and rebuild the row.
    if (toPurgeId == toMergeId) return;
    // Read the original transaction before deleting it.
    final originalTransaction =
        await _sqliteService.queryOne('transactions', toMergeId);
    final purgeRowBefore =
        await _sqliteService.queryOne('transactions', toPurgeId);
    // Either side may already be gone (merged or deleted meanwhile).
    if (originalTransaction.isEmpty || purgeRowBefore.isEmpty) return;

    // Read the newly created transaction.
    final purgeTransaction = MyTransaction.fromMap(purgeRowBefore);

    // The original transaction may contain the forwardingJobId.
    // Preserve it when replacing the original transaction with
    // the newly processed transaction.
    // The original transaction may contain forwarding context.
// Preserve it when replacing the original transaction with
// the newly processed transaction.
    final originalForwardingJobId =
        originalTransaction['forwardingJobId']?.toString();

    final originalForwardingSenderDeviceName =
        originalTransaction['forwardingSenderDeviceName']?.toString();

    if (originalForwardingJobId != null && originalForwardingJobId.isNotEmpty) {
      purgeTransaction.forwardingJobId = originalForwardingJobId;

      debugPrint(
        'PURGE/MERGE: Preserved forwardingJobId=$originalForwardingJobId',
      );
    }

    if (originalForwardingSenderDeviceName != null &&
        originalForwardingSenderDeviceName.isNotEmpty) {
      purgeTransaction.forwardingSenderDeviceName =
          originalForwardingSenderDeviceName;

      debugPrint(
        'PURGE/MERGE: Preserved '
        'forwardingSenderDeviceName=$originalForwardingSenderDeviceName',
      );
    }

    final mergedTransaction = purgeTransaction.toMap();
    // The job transport belongs to the job identity kept above: the original
    // row's when its job ID was preserved, otherwise the new row's.
    final purgeRow = await _sqliteService.queryOne('transactions', toPurgeId);
    final transportSource =
        originalForwardingJobId != null && originalForwardingJobId.isNotEmpty
            ? originalTransaction
            : purgeRow;
    if (transportSource.containsKey('forwardingTransport')) {
      mergedTransaction['forwardingTransport'] =
          transportSource['forwardingTransport'];
    }
    for (final field in const [
      'parentTransactionId',
      'awaitingTopUp',
      'requiredTopUp',
      'targetAmount',
      'targetOfferId',
      'topUpTransactionId',
    ]) {
      if (originalTransaction.containsKey(field)) {
        mergedTransaction[field] = originalTransaction[field];
      }
    }

    purgeTransaction.id = toMergeId;
    mergedTransaction['id'] = toMergeId;

    final merged = await _sqliteService.mergeTransactionUnlessSafaricomSuccess(
      toMergeId,
      toPurgeId,
      mergedTransaction,
    );
    if (!merged) {
      await _sqliteService.foldRedoIntoConfirmedOriginal(
        originalId: toMergeId,
        redoId: toPurgeId,
      );
    }
  }
}
