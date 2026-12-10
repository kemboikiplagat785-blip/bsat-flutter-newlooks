import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:bsat/controllers/transaction_controller.dart';
import 'package:bsat/utils/repeat_purchase.dart';
import 'package:bsat/utils/top_up.dart';
import 'package:bsat/main.dart';
import 'package:bsat/screens/online_management/paired_devices.dart';
import 'package:bsat/services/app_alerts/admin_alert_relay.dart';
import 'package:bsat/services/app_alerts/app_alert_service.dart';
import 'package:bsat/services/backend_service.dart';
import 'package:bsat/services/contacts_service.dart';
import 'package:bsat/services/forwarding_transport.dart';
import 'package:bsat/services/internet_forwarding_transport.dart';
import 'package:bsat/services/lan/lan_local_identity.dart';
import 'package:bsat/services/lan/lan_peer_store.dart';
import 'package:bsat/services/offers_transfer_service.dart';
import 'package:bsat/services/online_data_transfer.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/services/sms_sevice.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:battery_plus/battery_plus.dart';
import 'package:bsat/services/phone_service.dart';
import 'package:another_telephony/telephony.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:pub_semver/pub_semver.dart';

import '../utils/constants.dart';
import '../utils/forwarding_identifiers.dart';
import '../utils/logger.dart';
import 'forwarding_health_notice.dart';
import 'payments.dart';
import 'mpesa_service.dart';
import 'subscription_move_service.dart';

@pragma('vm:entry-point')
Future<void> _showNotification(RemoteMessage message) async {
  final FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin =
      FlutterLocalNotificationsPlugin();

  const AndroidInitializationSettings initializationSettingsAndroid =
      AndroidInitializationSettings('@mipmap/launcher_icon');

  const InitializationSettings initializationSettings = InitializationSettings(
    android: initializationSettingsAndroid,
  );

  await flutterLocalNotificationsPlugin.initialize(initializationSettings);

  const AndroidNotificationDetails androidNotificationDetails =
      AndroidNotificationDetails(
    'general_channel',
    'General Notifications',
    importance: Importance.max,
    priority: Priority.high,
  );

  const NotificationDetails notificationDetails = NotificationDetails(
    android: androidNotificationDetails,
  );

  await flutterLocalNotificationsPlugin.show(
    message.hashCode,
    message.notification?.title ?? message.data['title'] ?? 'Notification',
    message.notification?.body ?? message.data['body'] ?? '',
    notificationDetails,
    payload: jsonEncode(message.data),
  );
}

/// Parses a semver core ("4.2.34", also from "4.2.34+12") into a [Version].
Version? _parseAppVersion(String? value) {
  if (value == null) return null;
  final core = RegExp(r'\d+(\.\d+){0,2}').stringMatch(value);
  if (core == null) return null;
  final parts = core.split('.');
  while (parts.length < 3) {
    parts.add('0');
  }
  try {
    return Version.parse(parts.join('.'));
  } catch (_) {
    return null;
  }
}

/// Shows the "new version available" notice, but only when a [latestVersion]
/// in the push is actually newer than the version installed on this phone.
/// When the push carries no version, the notice is always shown.
Future<void> _showNewVersionNotification(RemoteMessage message) async {
  final latest = _parseAppVersion(message.data['latestVersion']?.toString());
  if (latest != null) {
    try {
      final installed =
          _parseAppVersion((await PackageInfo.fromPlatform()).version);
      if (installed != null && installed >= latest) {
        developer.log('NEW_VERSION: already on $installed; not notifying');
        return;
      }
    } catch (_) {
      // Could not read the installed version: fall through and notify.
    }
  }

  final latestLabel = message.data['latestVersion']?.toString();
  await _showNotification(RemoteMessage(
    data: {
      ...message.data,
      'title': message.notification?.title ??
          message.data['title'] ??
          (latestLabel != null && latestLabel.isNotEmpty
              ? 'Update available: v$latestLabel'
              : 'A new version is available'),
      'body': message.notification?.body ??
          message.data['body'] ??
          'A newer version of BSAT is available. Open the app, then '
              'Settings → Check for updates to install it.',
    },
  ));
}

@pragma('vm:entry-point')
Future<void> _firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  // If you're going to use other Firebase services in the background, such as Firestore,
  // make sure you call `initializeApp` before using other Firebase services.
  await Firebase.initializeApp();

  await handleRemoteMessage(message);
}

/// Sends a reply (an Internet-style request body) back over the transport a
/// message arrived on. Only the LAN transport provides one.
typedef ForwardingReplySink = Future<void> Function(
  Map<String, dynamic> postBody,
);

/// Message types the LAN transport may deliver to [handleRemoteMessage].
const Set<String> _lanDeliverableTypes = {
  'forwarded_sms',
  'forwarded_sms_ack',
  'MESSAGE_ACK',
  'process_alt_request',
  'forwarded_alt_result',
  'forwarded_sms_pata_more',
  adminAlertType,
};

/// Requests (not acknowledgements) the LAN transport may deliver.
const Set<String> _lanRequestTypes = {
  'forwarded_sms',
  'process_alt_request',
  'forwarded_alt_result',
  'forwarded_sms_pata_more',
  adminAlertType,
};

/// Handles one forwarding message.
///
/// FCM calls this with the message only. The LAN transport also passes
/// [replySink], which then carries every reply (receipt ACKs, confirmation
/// receipt, alternative request and result receipts) instead of the
/// Internet, and [authenticatedSenderDeviceName], the
/// paired device whose pinned key authenticated the session. Everything
/// else (validation, durable claims, purchase, confirmation rules) is the
/// same for both transports.
@pragma('vm:entry-point')
Future<void> handleRemoteMessage(
  RemoteMessage message, {
  ForwardingReplySink? replySink,
  String? authenticatedSenderDeviceName,
}) async {
  // if (kDebugMode) {
  // }

  // Use 'type' from data payload to distinguish message types
  String? type = message.data['type'];
  final receivedOverLan = replySink != null;
  if (receivedOverLan &&
      (!_lanDeliverableTypes.contains(type) ||
          authenticatedSenderDeviceName == null ||
          authenticatedSenderDeviceName.trim().isEmpty)) {
    debugPrint('LAN message refused: type is not deliverable over LAN.');
    return;
  }

  // Check if it's a forwarded SMS based on title if type is missing (backend might not pass data)
  if (type == null) {
    String? title = message.data['title'] ?? message.notification?.title;
    if (title == "BSAT Online Forwarding") {
      type = 'forwarded_sms';
    }
  }
  if ((type ?? '').toLowerCase() == 'forwarded_sms') {
    type = 'forwarded_sms';
  }

  developer.log('Hello fcm');

  developer.log(
      "Received FCM message with type: $type, data: ${message.data}, notification: ${message.notification}");

  if (await _processIncomingAcknowledgement(
    message,
    type,
    authenticatedSenderDeviceName: authenticatedSenderDeviceName,
    replySink: replySink,
  )) {
    return;
  }
  if (receivedOverLan && !_lanRequestTypes.contains(type)) return;

  // return acknowledgement first
  developer.log(
      "Received FCM message with type: $type, data: ${message.data}, notification: ${message.notification}");

  // CHECK_UPDATE is a one-way app update notification, not a paired-device
  // forwarding request. Replying through the forwarding ACK path can lack the
  // sender/recipient fields that endpoint requires.
  if ((type ?? '').toUpperCase() != 'CHECK_UPDATE' &&
      (type ?? '').toUpperCase() != 'NEW_VERSION' &&
      (type ?? '').toUpperCase() != 'PROCESS_ALT_REQUEST' &&
      (type ?? '').toUpperCase() != 'FORWARDED_ALT_RESULT' &&
      (type ?? '').toUpperCase() != 'FORWARDED_SMS_PATA_MORE' &&
      type != adminAlertType &&
      !_portalCommandTypes.contains(type) &&
      (type ?? '').toLowerCase() != 'forwarded_sms') {
    await _sendImmediateAck(message, originalType: type);
  }

  switch (type) {
    case adminAlertType:
      // Phone B cannot send SMS: this phone messages the admin for it.
      final from = message.data['senderDeviceName']?.toString() ?? '';
      final trustedSender = receivedOverLan
          ? authenticatedSenderDeviceName!.trim()
          : from.trim();
      final adminPhone = relayAdminNumber(message.data['adminPhone']);
      if (adminPhone == null ||
          !await mayRelayFor(trustedSender, overLan: receivedOverLan)) {
        debugPrint('ADMIN ALERT: refused from "$from" (not paired, or not '
            'a mobile number)');
        break;
      }
      // The receipt first: it tells Phone B this phone has it, so Phone B
      // does not wait (WhatsApp may take a minute to reconnect) or send it
      // again from a SIM that cannot.
      await _sendImmediateAck(
        message,
        originalType: adminAlertType,
        ackKind: 'admin_alert_received',
        replySink: replySink,
      );
      final sent = await AppAlertService.instance.sendForPairedPhone(
        from: trustedSender,
        adminPhone: adminPhone,
        message: message.data['body']?.toString() ?? '',
      );
      debugPrint('ADMIN ALERT: for $trustedSender '
          '${sent ? 'sent' : 'NOT sent'}');
      break;

    case 'process_alt_request':
      String ussdCode = message.data['ussdCode'] ?? '';
      int amount = getAmount(message.data['smsMessage'] ?? '');
      int number = extract9DigitNumber(message.data['smsMessage'] ?? '');
      final dynamic isAdvancedRaw = message.data['isAdvanced'];
      final bool isAdvanced = isAdvancedRaw == true ||
          isAdvancedRaw == 1 ||
          isAdvancedRaw?.toString().toLowerCase() == 'true';
      final forwardingJobId = message.data['forwardingJobId']?.toString();
      final forwardingSenderDeviceName =
          message.data['senderDeviceName']?.toString();
      final transactionId = message.data['transactionId']?.toString() ?? '';
      final forwardingRecipientDeviceName =
          message.data['recipientDeviceName']?.toString() ?? '';
      final smsMessage = message.data['smsMessage']?.toString() ?? '';
      debugPrint(
        'ALT REQUEST: received jobId=${forwardingJobId ?? ''}, '
        'sender=${forwardingSenderDeviceName ?? ''}, '
        'localTransactionId=${message.data['transactionId'] ?? ''}, '
        'forwardingTransactionId=${message.data['transactionId'] ?? ''}, '
        'recipient=${message.data['recipientDeviceName'] ?? ''}',
      );

      // Over LAN the request must come from the authenticated paired device,
      // and that pairing must still be trusted. No Online account is used.
      if (receivedOverLan &&
          (authenticatedSenderDeviceName!.trim() !=
                  (forwardingSenderDeviceName ?? '').trim() ||
              (await LanPeerStore().lookupDevice(authenticatedSenderDeviceName))
                      .state !=
                  LanPeerLookupState.trusted)) {
        debugPrint('ALT REQUEST REJECTED: LAN sender is not trusted.');
        break;
      }

      final controller = TransactionController();
      if (forwardingJobId == null ||
          forwardingJobId.isEmpty ||
          forwardingSenderDeviceName == null ||
          forwardingSenderDeviceName.isEmpty ||
          transactionId.isEmpty ||
          ussdCode.isEmpty) {
        if (receivedOverLan) {
          debugPrint('ALT REQUEST REJECTED: incomplete LAN request.');
          break;
        }
        debugPrint(
          'ALT DELIVERY: legacy/incomplete request; using direct execution',
        );
        if (!(await subscribedToOnline("Online")) &&
            !(await PaymentOps().deductSingleToken())) {
          return;
        }
        final simSubId = await PhoneService().mostCommonDialSim();
        await _sendImmediateAck(
          message,
          originalType: type,
          ackKind: 'received',
          status: 'received',
        );
        await controller.transactGivenUssdAndDialSim(
          ussdCode,
          simSubId,
          amount,
          isAdvanced,
          number,
          message: smsMessage,
          forwardingJobId: forwardingJobId,
          forwardingTransactionId: transactionId,
          forwardingSenderDeviceName: forwardingSenderDeviceName,
          forwardingRecipientDeviceName: forwardingRecipientDeviceName,
        );
        break;
      }

      var existingJob = await controller.getAlternativeRequest(forwardingJobId);
      if (existingJob != null) {
        if (existingJob['state'] == 'eligibility_pending') {
          debugPrint(
            'ALT DELIVERY: job=$forwardingJobId is still checking eligibility',
          );
          return;
        }
        await _sendImmediateAck(
          message,
          originalType: type,
          ackKind: 'alternative_received',
          status: 'alternative-received',
          replySink: replySink,
        );
        await controller.processReservedAlternativeRequest(forwardingJobId);
        break;
      }

      final reserved = await controller.reserveAlternativeRequest(
        forwardingJobId: forwardingJobId,
        transactionId: transactionId,
        ussdCode: ussdCode,
        isAdvanced: isAdvanced,
        smsMessage: smsMessage,
        senderDeviceName: forwardingSenderDeviceName,
        recipientDeviceName: forwardingRecipientDeviceName,
        transport: receivedOverLan ? 'lan' : null,
      );
      if (!reserved) {
        existingJob = await controller.getAlternativeRequest(forwardingJobId);
        if (existingJob == null ||
            existingJob['state'] == 'eligibility_pending') {
          debugPrint(
            'ALT DELIVERY: unable to claim job=$forwardingJobId yet',
          );
          return;
        }
        await _sendImmediateAck(
          message,
          originalType: type,
          ackKind: 'alternative_received',
          status: 'alternative-received',
          replySink: replySink,
        );
        await controller.processReservedAlternativeRequest(forwardingJobId);
        break;
      }

      if (!(await subscribedToOnline("Online")) &&
          !(await PaymentOps().deductSingleToken())) {
        await controller.discardIneligibleAlternativeRequest(forwardingJobId);
        debugPrint(
          'ALT DELIVERY: eligibility failed for new job=$forwardingJobId',
        );
        return;
      }
      if (!await controller.activateAlternativeRequest(forwardingJobId)) {
        debugPrint(
          'ALT DELIVERY: job=$forwardingJobId was claimed by another handler',
        );
        return;
      }

      await _sendImmediateAck(
        message,
        originalType: type,
        ackKind: 'alternative_received',
        status: 'alternative-received',
        replySink: replySink,
      );
      await controller.processReservedAlternativeRequest(forwardingJobId);
      break;

    case 'forwarded_alt_result':
      await _handleForwardedAltResult(
        message,
        replySink: replySink,
        authenticatedSenderDeviceName: authenticatedSenderDeviceName,
      );
      break;

    case 'forwarded_sms_pata_more':
      // Phone B: Phone A completed this Second Attempt after a top-up.
      final pataMoreSender = message.data['senderDeviceName']?.toString() ?? '';
      if (receivedOverLan &&
          (await LanPeerStore().lookupDevice(authenticatedSenderDeviceName!))
                  .state !=
              LanPeerLookupState.trusted) {
        debugPrint('PATA MORE REJECTED: LAN sender is not trusted.');
        break;
      }
      final applied = await TransactionController().applyPataMoreNotice(
        forwardingJobId: message.data['forwardingJobId']?.toString() ?? '',
        senderDeviceName: pataMoreSender,
        recipientDeviceName:
            message.data['recipientDeviceName']?.toString() ?? '',
        transactionId: message.data['transactionId']?.toString() ?? '',
        status: message.data['status']?.toString(),
        lanSenderDeviceName:
            receivedOverLan ? authenticatedSenderDeviceName : null,
      );
      if (applied) {
        await _sendImmediateAck(
          message,
          originalType: 'forwarded_sms_pata_more',
          ackKind: 'pata_more_received',
          status: 'pata-more-received',
          replySink: replySink,
        );
      }
      break;

    case 'forwarded_sms':
      // Handle the forwarded SMS case
      String body = message.data['body'] ?? message.notification?.body ?? "";
      final String? forwardingJobId =
          message.data['forwardingJobId']?.toString();
      final String? forwardingSenderDeviceName =
          message.data['senderDeviceName']?.toString();
      final isForwardedSmsRequest =
          (type ?? '').toLowerCase() == 'forwarded_sms';
      if (isForwardedSmsRequest) {
        final forwardingRecipientDeviceName =
            message.data['recipientDeviceName']?.toString().trim() ?? '';
        final senderName = forwardingSenderDeviceName?.trim() ?? '';
        final sourceTransactionId =
            int.tryParse(message.data['transactionId']?.toString() ?? '');
        final ownDeviceName = (await forwardingDeviceName() ?? '').trim();
        // Over LAN the sender must also be the authenticated paired device.
        final authenticatedSenderMismatch = receivedOverLan &&
            authenticatedSenderDeviceName!.trim() != senderName;
        // Online, the sender must be a whitelisted (backend-paired) device.
        // Over LAN, the local LAN pairing is the authorization instead: the
        // sender's pinned key authenticated the session, and its pairing
        // must still be trusted now. No Online account is involved.
        final bool senderAuthorized;
        if (senderName.isEmpty) {
          senderAuthorized = false;
        } else if (receivedOverLan) {
          senderAuthorized =
              (await LanPeerStore().lookupDevice(senderName)).state ==
                  LanPeerLookupState.trusted;
        } else {
          final registeredSender = await SQLiteService().queryCustom(
            'whitelistedDevices',
            'device_name = ?',
            [senderName],
            columns: ['device_id'],
            limit: 2,
          );
          senderAuthorized = registeredSender.length == 1 &&
              registeredSender.single['device_id']
                      ?.toString()
                      .trim()
                      .isNotEmpty ==
                  true;
        }
        if (body.isEmpty ||
            authenticatedSenderMismatch ||
            forwardingJobId == null ||
            forwardingJobId.trim().isEmpty ||
            sourceTransactionId == null ||
            sourceTransactionId <= 0 ||
            senderName.isEmpty ||
            forwardingRecipientDeviceName.isEmpty ||
            ownDeviceName.isEmpty ||
            forwardingRecipientDeviceName != ownDeviceName ||
            !senderAuthorized) {
          debugPrint(
            'FORWARDED SMS REJECTED before receipt ACK: '
            'missing or invalid job, transaction, sender, or recipient.',
          );
          break;
        }
      }
      debugPrint(
        'FORWARDED SMS RECEIVE: '
        'incomingTransactionId=${message.data['transactionId'] ?? ''}, '
        'forwardingJobId=${forwardingJobId ?? ''}, '
        'sender=${forwardingSenderDeviceName ?? ''}, '
        'recipient=${message.data['recipientDeviceName'] ?? ''}',
      );
      final transactionController = TransactionController();
      Map<String, dynamic>? forwardingJobClaim;
      if (body.isNotEmpty &&
          forwardingJobId != null &&
          forwardingJobId.trim().isNotEmpty) {
        forwardingJobClaim = await transactionController.claimForwardedSmsJob(
          forwardingJobId: forwardingJobId.trim(),
          sourceTransactionId: message.data['transactionId']?.toString(),
          transport: receivedOverLan ? 'lan' : 'online',
        );
        final claimIdentifierMismatch =
            forwardingJobClaim['state'] == 'identifier_mismatch';
        if (isForwardedSmsRequest && !claimIdentifierMismatch) {
          // Receipt means the job is now durably claimed on Phone B. Do not
          // acknowledge merely because the FCM handler started running.
          await _sendImmediateAck(
            message,
            originalType: type,
            ackKind: 'received',
            status: 'received',
            replySink: replySink,
          );
        }
        if (forwardingJobClaim['claimed'] != true) {
          if (!claimIdentifierMismatch) {
            await transactionController.acknowledgeDuplicateForwardedSmsJob(
              forwardingJobId.trim(),
              localTransactionId: int.tryParse(
                forwardingJobClaim['localTransactionId']?.toString() ?? '',
              ),
            );
          } else {
            debugPrint(
              'FORWARDED SMS REJECTED: job ID is already bound to a '
              'different source transaction.',
            );
          }
          return;
        }
      }
      if (!await subscribedToOnline("Online")) {
        // If not subscribed to Online,
        if (!(await PaymentOps().deductSingleToken())) {
          final transactionId =
              await transactionController.recordForwardedSmsWithoutSubscription(
            body,
            forwardingJobId: forwardingJobId,
            forwardingSenderDeviceName: forwardingSenderDeviceName,
          );
          if (forwardingJobClaim != null && forwardingJobId != null) {
            await SQLiteService().completeForwardedSmsJob(
              forwardingJobId.trim(),
              localTransactionId: transactionId,
            );
          }
          return;
        }
      }
      if (body.isNotEmpty) {
        await transactionController.makeTransactionGivenSmsBody(
          body,
          forwardingJobId: forwardingJobId,
          forwardingSenderDeviceName: forwardingSenderDeviceName,
          forwardingSourceTransactionId:
              message.data['transactionId']?.toString(),
          forwardingJobClaimed: forwardingJobClaim != null,
        );
      }
      break;

    // Used to carry an encoded number to send airtime to. That is removed:
    // the message is ignored so a phone on this version never acts on it.
    case 'CHECK_UPDATE':
      break;

    // A one-way notice that a newer app version is available. It carries its
    // own title/body and is only shown to phones actually running an older
    // version, so an up-to-date phone is not nagged.
    case 'NEW_VERSION':
      await _showNewVersionNotification(message);
      break;

    case 'pairing_request':
      await _showNotification(message);
      break;

    case 'ping':
      await _showNotification(message);

      String? callbackUrl = message.data['callbackUrl'];
      final ackPayload = {
        'type': 'PING_RESPONSE',
        'messageId': message.messageId,
        'status': 'alive',
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      };

      if (callbackUrl != null && callbackUrl.isNotEmpty) {
        try {
          if (callbackUrl.startsWith('http')) {
            await http.post(
              Uri.parse(callbackUrl),
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode(ackPayload),
            );
          } else {
            final resp =
                await BackendService().post(callbackUrl, body: ackPayload);
            if (kDebugMode && resp['success'] == false) {}
          }
        } catch (e) {
          if (kDebugMode) print('Failed to send ping acknowledgement: $e');
        }
      }
      break;

    case 'DATA_REQUEST':
      if (!(await subscribedToOnline("Online +"))) {
        if (!(await PaymentOps().deductSingleToken())) {
          // If not subscribed to Online, return an error response if callbackUrl is provided
          String callbackUrl =
              message.data['callbackUrl'] ?? '/api/fcm/receive-data';
          // print(
          // "User not subscribed to Online + tier, callbackUrl: $callbackUrl");
          if (callbackUrl.isNotEmpty) {
            final errorPayload = {
              'type': 'DATA_RESPONSE',
              'requestId': message.data['requestId'],
              'dataType': message.data['tableName'] ?? 'unknown',
              'data': null,
              'messageId': message.messageId,
              'error': 'User not subscribed to Online + tier',
            };

            try {
              if (callbackUrl.startsWith('http')) {
                await http.post(
                  Uri.parse(callbackUrl),
                  headers: {'Content-Type': 'application/json'},
                  body: jsonEncode(errorPayload),
                );
              } else {
                final resp = await BackendService()
                    .post(callbackUrl, body: errorPayload);
                if (kDebugMode && resp['success'] == false) {}
              }
            } catch (e) {
              if (kDebugMode) {
                print('Failed to send subscription error response: $e');
              }
            }
          }
          return; // Don't proceed with data request handling
        }
      }
      await _handleGetMyDBData(message);
      break;

    case 'GENERIC_DATA_REQUEST':
      // Free: no Online + subscription or token needed.
      await _handleGenericDataRequest(message);
      break;

    case 'DEVICE_SETTINGS_REQUEST':
      if (!(await subscribedToOnline("Online +"))) {
        if (!(await PaymentOps().deductSingleToken())) {
          String callbackUrl =
              message.data['callbackUrl'] ?? '/api/fcm/receive-data';
          if (callbackUrl.isNotEmpty) {
            final errorPayload = {
              'type': 'SETTINGS_RESPONSE',
              'requestId': message.data['requestId'],
              'data': null,
              'messageId': message.messageId,
              'error': 'User not subscribed to Online + tier',
            };

            try {
              if (callbackUrl.startsWith('http')) {
                await http.post(
                  Uri.parse(callbackUrl),
                  headers: {'Content-Type': 'application/json'},
                  body: jsonEncode(errorPayload),
                );
              } else {
                final resp = await BackendService()
                    .post(callbackUrl, body: errorPayload);
                if (kDebugMode && resp['success'] == false) {}
              }
            } catch (e) {
              if (kDebugMode) {
                print('Failed to send subscription error response: $e');
              }
            }
          }
          return;
        }
      }
      await _handleSettingsRequest(message);
      break;

    case 'SETTINGS_RESPONSE':
      await _handleSettingsResponse(message);
      break;

    case 'CONTACTS_TRANSFER_READY':
      final transferId = message.data['transferId'];
      if (transferId != null) {
        await ContactsService().handleTransferReady(transferId);
      }
      break;

    case dataSetRequestType:
      // A paired phone asks for My Replies or Clients; it gets them through
      // the backend transfer store (CONTACTS_TRANSFER_READY on its side).
      await OnlineDataTransfer().serve(message.data);
      break;

    case 'OFFERS_REQUEST':
      final bool canDownloadOffers =
          await SharedPreferencesService().getDownloadOffers() ?? true;
      if (!canDownloadOffers) {
        break;
      }

      final String requesterDeviceName =
          message.data['requesterDeviceName']?.toString() ?? '';
      final String? requestId = message.data['requestId']?.toString();

      if (requesterDeviceName.isEmpty) {
        break;
      }

      await OffersTransferService().sendOffersToDevice(
        requesterDeviceName,
        requestId: requestId,
      );
      break;

    case 'OFFERS_RESPONSE':
      final bool canDownloadOffers =
          await SharedPreferencesService().getDownloadOffers() ?? true;
      if (!canDownloadOffers) {
        break;
      }

      final dynamic rawOffers = message.data['offers'];
      await OffersTransferService().importOffersFromPayload(rawOffers);
      break;

    case 'subscription_gift':
      // Another paired phone bought a plan or token pack for this one.
      await MpesaService().applyPaidSubscriptions();
      break;

    case 'subscription_moved':
      // This phone's plans and tokens were moved to a new phone.
      await SubscriptionMoveService().sync();
      break;

    case 'renew_subscription':
      // Same as running out mid-sale: M-Pesa PIN prompt for the last plan,
      // only if the plan has actually expired.
      await PaymentOps().autoRenewSubscription();
      break;

    case 'update_offers':
      if (!(await subscribedToOnline("Online +"))) {
        if (!(await PaymentOps().deductSingleToken())) {
          // If not subscribed to Online, return an error response if callbackUrl is provided
          String callbackUrl =
              message.data['callbackUrl'] ?? '/api/fcm/receive-data';
          if (callbackUrl.isNotEmpty) {
            final errorPayload = {
              'type': 'UPDATE_OFFERS_RESPONSE',
              'messageId': message.messageId,
              'status': 'error',
              'error': 'User not subscribed to Online + tier',
            };

            try {
              if (callbackUrl.startsWith('http')) {
                await http.post(
                  Uri.parse(callbackUrl),
                  headers: {'Content-Type': 'application/json'},
                  body: jsonEncode(errorPayload),
                );
              } else {
                final resp = await BackendService()
                    .post(callbackUrl, body: errorPayload);
                if (kDebugMode && resp['success'] == false) {}
              }
            } catch (e) {
              if (kDebugMode) {
                print('Failed to send subscription error response: $e');
              }
            }
          }
          return; // Don't proceed with offer update handling
        }
      }
      await _handleEditOffer(message);
      break;

    case 'retry_transaction':
      if (!(await subscribedToOnline("Online +"))) {
        // If not subscribed to Online, return an error response if callbackUrl is provided
        if (!(await PaymentOps().deductSingleToken())) {
          String callbackUrl =
              message.data['callbackUrl'] ?? '/api/fcm/receive-data';
          if (callbackUrl.isNotEmpty) {
            final errorPayload = {
              'type': 'RETRY_TRANSACTION_RESPONSE',
              'messageId': message.messageId,
              'status': 'error',
              'error': 'User not subscribed to Online + tier',
            };

            try {
              if (callbackUrl.startsWith('http')) {
                await http.post(
                  Uri.parse(callbackUrl),
                  headers: {'Content-Type': 'application/json'},
                  body: jsonEncode(errorPayload),
                );
              } else {
                final resp = await BackendService()
                    .post(callbackUrl, body: errorPayload);
                if (kDebugMode && resp['success'] == false) {}
              }
            } catch (e) {
              if (kDebugMode) {
                print('Failed to send subscription error response: $e');
              }
            }
          }
          return; // Don't proceed with retry transaction handling
        }
      }
      await _handleRetryTransaction(message);
      break;

    // Commands from the web portal. Each one replies to the portal's
    // waiting request through /api/fcm/receive-data.
    case 'RUN_USSD_CODE':
    case 'DELETE_TRANSACTION':
    case 'RETRY_TRANSACTION_REQUEST':
      // Free: no Online + subscription or token needed.
      if (type == 'RUN_USSD_CODE') {
        await _handlePortalRunCode(message);
      } else if (type == 'DELETE_TRANSACTION') {
        await _handlePortalDeleteTransaction(message);
      } else {
        await _handlePortalRetryTransaction(message);
      }
      break;

default:
      // Show notification for other types
      await _showNotification(message);
      break;
  }
}

Future<void> _sendImmediateAck(
  RemoteMessage message, {
  String? originalType,
  String ackKind = 'received',
  String status = 'received',
  ForwardingReplySink? replySink,
}) async {
  // Build a safe acknowledgement payload and ensure required fields (title, body,
  // senderDeviceName, recipientDeviceName) are provided to the backend.
  String? callbackUrl = message.data['callbackUrl']?.toString();
  if (callbackUrl == null || callbackUrl.isEmpty) {
    callbackUrl = '/api/fcm/send-secure';
  }

  // Prefer the locally configured device name for the sender; fall back to any
  // names included in the incoming message data.
  String senderDeviceName = (await forwardingDeviceName()) ?? '';
  if (senderDeviceName.isEmpty) {
    senderDeviceName = message.data['recipientDeviceName']?.toString() ?? '';
  }

  String recipientDeviceName =
      message.data['senderDeviceName']?.toString() ?? '';

  final payload = {
    'type': 'MESSAGE_ACK',
    'ackKind': ackKind,
    'messageId': message.messageId?.toString() ?? '',
    'requestId': message.data['requestId']?.toString() ?? '',
    'transactionId': message.data['transactionId']?.toString() ?? '',
    'forwardingJobId': message.data['forwardingJobId']?.toString() ?? '',
    'originalType': originalType ?? '',
    'status': status,
    if (originalType == 'forwarded_alt_result')
      'resultStatus': message.data['status']?.toString() ?? '',
    'receivedAt': DateTime.now().millisecondsSinceEpoch.toString(),
    'senderDeviceName': senderDeviceName,
    'recipientDeviceName': recipientDeviceName,
    'body': 'received',
    'title': 'received',
  };

  // The backend expects 'title' and 'body' to be strings. Spread the payload
  // into 'data' to ensure all fields are primitives (strings/numbers), avoiding
  // the [object Object] serialization issue caused by nested maps.
  final postBody = {
    'title': 'BSAT Online Forwarding',
    'body': jsonEncode(payload),
    'senderDeviceName': senderDeviceName,
    'recipientDeviceName': recipientDeviceName,
    'data': {
      ...payload,
      'type': 'MESSAGE_ACK',
      'title': 'Ack receive',
      'body': jsonEncode(payload),
    }
  };

  if (replySink != null) {
    // A LAN message is acknowledged over its own authenticated session.
    await replySink(postBody);
    return;
  }

  try {
    final result = await InternetForwardingTransport(endpoint: callbackUrl)
        .submit(ForwardingSubmission(postBody));
    if (result.accepted) {
      debugPrint(
        'MESSAGE ACK accepted by backend: '
        'type=${originalType ?? ''}, '
        'job=${message.data['forwardingJobId'] ?? ''}',
      );
    } else {
      debugPrint(
        'MESSAGE ACK POST failed: '
        'type=${originalType ?? ''}, '
        'job=${message.data['forwardingJobId'] ?? ''}, '
        'status=${result.details['statusCode'] ?? 'unknown'}',
      );
    }
  } catch (e) {
    debugPrint(
      'MESSAGE ACK POST exception: '
      'type=${originalType ?? ''}, '
      'job=${message.data['forwardingJobId'] ?? ''}, '
      'error=$e',
    );
  }
}

Future<bool> _processIncomingAcknowledgement(
  RemoteMessage message,
  String? type, {
  String? authenticatedSenderDeviceName,
  ForwardingReplySink? replySink,
}) async {
  if (!_isAckLikeMessage(message, type)) {
    return false;
  }
  if (replySink != null) {
    // Over LAN only forwarded-SMS receipts, confirmations and confirmation
    // receipts, and alternative request and result receipts, are
    // acknowledgements; every other kind is refused.
    final originalType =
        message.data['originalType']?.toString().toUpperCase() ?? '';
    final normalized = (type ?? '').toUpperCase();
    final isForwardedSms = normalized == 'FORWARDED_SMS_ACK' ||
        (normalized == 'MESSAGE_ACK' && originalType == 'FORWARDED_SMS');
    if (isForwardedSms) {
      await handleForwardedSmsAcknowledgement(
        message,
        authenticatedSenderDeviceName: authenticatedSenderDeviceName,
        replySink: replySink,
      );
    } else if (normalized == 'MESSAGE_ACK' &&
        originalType == 'PROCESS_ALT_REQUEST' &&
        authenticatedSenderDeviceName != null) {
      await _handleProcessAltRequestAck(
        message,
        lanSenderDeviceName: authenticatedSenderDeviceName,
      );
    } else if (normalized == 'MESSAGE_ACK' &&
        originalType == 'FORWARDED_ALT_RESULT' &&
        authenticatedSenderDeviceName != null) {
      await _handleForwardedAltResultAck(
        message,
        lanSenderDeviceName: authenticatedSenderDeviceName,
      );
    } else if (normalized == 'MESSAGE_ACK' &&
        originalType == 'FORWARDED_SMS_PATA_MORE' &&
        authenticatedSenderDeviceName != null) {
      await _handlePataMoreAck(
        message,
        lanSenderDeviceName: authenticatedSenderDeviceName,
      );
    }
    return true;
  }

  var data = message.data;

  debugPrint("${data['body']}");

  debugPrint("Received ack from backend ${data['body']}");

  final String normalizedType = (type ?? '').toUpperCase();
  final String originalType =
      message.data['originalType']?.toString().toUpperCase() ?? '';

  if (originalType == 'CHECK_UPDATE') {
    debugPrint('Ignoring generic ACK for CHECK_UPDATE.');
    return true;
  }

  if (normalizedType == 'PING_RESPONSE') {
    await _handlePingAck(message);
    return true;
  }

  if (normalizedType == 'MESSAGE_ACK') {
    debugPrint(
      'MESSAGE_ACK DEBUG: '
      'originalType=${message.data['originalType']}, '
      'forwardingJobId=${message.data['forwardingJobId']}, '
      'transactionId=${message.data['transactionId']}, '
      'status=${message.data['status']}, '
      'data=${message.data}',
    );

    await _handleGenericMessageAck(message);

    switch (originalType) {
      case 'PROCESS_ALT_REQUEST':
        await _handleProcessAltRequestAck(message);
        break;
      case 'FORWARDED_ALT_RESULT':
        await _handleForwardedAltResultAck(message);
        break;
      case 'FORWARDED_SMS_PATA_MORE':
        await _handlePataMoreAck(message);
        break;

      case 'FORWARDED_SMS':
        await _handleForwardedSmsAck(message);
        break;
      case 'FORWARDED_SMS_ACK':
        await _handleForwardedSmsAck(message);
        break;
      case 'REQUEST_CONTACTS_FROM_DEVICE':
        await _handleForwardedSmsAck(message);
        break;
      case 'DATA_REQUEST':
        await _handleDataRequestAck(message);
        break;
      case 'GENERIC_DATA_REQUEST':
        await _handleGenericDataRequestAck(message);
        break;
      case 'DEVICE_SETTINGS_REQUEST':
        await _handleDeviceSettingsRequestAck(message);
        break;
      case 'OFFERS_REQUEST':
        await _handleOffersRequestAck(message);
        break;
      case 'OFFERS_RESPONSE':
        await _handleOffersResponseAck(message);
        break;
      case 'UPDATE_OFFERS':
        await _handleUpdateOffersAck(message);
        break;
      case 'RETRY_TRANSACTION':
        await _handleRetryTransactionAck(message);
        break;
      case 'CONTACTS_TRANSFER_READY':
        await _handleContactsTransferReadyAck(message);
        break;
      case 'RENEW_SUBSCRIPTION':
        await _handleRenewSubscriptionAck(message);
        break;
      default:
        await _handleUnknownAck(message);
        break;
    }

    return true;
  }

  switch (normalizedType) {
    case 'DATA_REQUEST_ACK':
      await _handleDataRequestAck(message);
      break;
    case 'GENERIC_DATA_REQUEST_ACK':
      await _handleGenericDataRequestAck(message);
      break;
    case 'DEVICE_SETTINGS_REQUEST_ACK':
      await _handleDeviceSettingsRequestAck(message);
      break;
    case 'OFFERS_REQUEST_ACK':
      await _handleOffersRequestAck(message);
      break;
    case 'OFFERS_RESPONSE_ACK':
      await _handleOffersResponseAck(message);
      break;
    case 'UPDATE_OFFERS_ACK':
      await _handleUpdateOffersAck(message);
      break;
    case 'RETRY_TRANSACTION_ACK':
      await _handleRetryTransactionAck(message);
      break;
    case 'PROCESS_ALT_REQUEST_ACK':
      await _handleProcessAltRequestAck(message);
      break;
    case 'FORWARDED_SMS_ACK':
    case 'REQUEST_CONTACTS_FROM_DEVICE_ACK':
      await _handleForwardedSmsAck(message);
      break;
    case 'CONTACTS_TRANSFER_READY_ACK':
      await _handleContactsTransferReadyAck(message);
      break;
    case 'RENEW_SUBSCRIPTION_ACK':
      await _handleRenewSubscriptionAck(message);
      break;
    default:
      await _handleUnknownAck(message);
      break;
  }

  await _persistAckState(message, ackScope: normalizedType.toLowerCase());
  return true;
}

bool _isAckLikeMessage(RemoteMessage message, String? type) {
  final normalizedType = (type ?? '').toUpperCase();
  return normalizedType == 'MESSAGE_ACK' ||
      normalizedType == 'PING_RESPONSE' ||
      normalizedType.endsWith('_ACK') ||
      message.data['ackKind'] != null;
}

Future<void> _persistAckState(
  RemoteMessage message, {
  required String ackScope,
}) async {
  final requestId = message.data['requestId']?.toString();
  final status = message.data['status']?.toString();

  final settings = <String, dynamic>{
    'fcm_ack_${ackScope}_at': DateTime.now().millisecondsSinceEpoch,
    'fcm_ack_${ackScope}_message_id': message.messageId ?? '',
  };

  if (requestId != null && requestId.isNotEmpty) {
    settings['fcm_ack_${ackScope}_request_id'] = requestId;
  }
  if (status != null && status.isNotEmpty) {
    settings['fcm_ack_${ackScope}_status'] = status;
  }

  await SharedPreferencesService().setAll(settings);
}

/// Phone A: Phone B received a Pata More notice. [lanSenderDeviceName] is
/// the authenticated peer when the receipt arrived over LAN.
Future<void> _handlePataMoreAck(
  RemoteMessage message, {
  String? lanSenderDeviceName,
}) async {
  if (message.data['ackKind']?.toString().toLowerCase() !=
      'pata_more_received') {
    return;
  }
  await TransactionController().markPataMoreDelivered(
    forwardingJobId: message.data['forwardingJobId']?.toString() ?? '',
    ackSenderDeviceName: message.data['senderDeviceName']?.toString() ?? '',
    ackRecipientDeviceName:
        message.data['recipientDeviceName']?.toString() ?? '',
    lanSenderDeviceName: lanSenderDeviceName,
  );
}

Future<void> _handleGenericMessageAck(RemoteMessage message) async {
  await _persistAckState(message, ackScope: 'message');
}

Future<void> _handlePingAck(RemoteMessage message) async {
  await _persistAckState(message, ackScope: 'ping');
}

/// [lanSenderDeviceName] is the authenticated peer when the receipt arrived
/// over LAN; it must then be the device the alternative was sent to, over LAN.
Future<void> _handleProcessAltRequestAck(
  RemoteMessage message, {
  String? lanSenderDeviceName,
}) async {
  final transactionId = message.data['transactionId']?.toString() ?? '';

  final forwardingJobId = message.data['forwardingJobId']?.toString() ?? '';
  final ackKind = message.data['ackKind']?.toString().toLowerCase() ?? '';
  final status = message.data['status']?.toString().toLowerCase() ?? '';

  debugPrint(
    'PROCESS_ALT_REQUEST ACK received: '
    'transactionId=$transactionId, '
    'forwardingJobId=$forwardingJobId, ackKind=$ackKind, status=$status',
  );

  if (ackKind != 'alternative_received' ||
      status != 'alternative-received' ||
      forwardingJobId.isEmpty ||
      transactionId.isEmpty) {
    debugPrint(
      'PROCESS_ALT_REQUEST ACK ignored: missing durable alternative receipt',
    );
    return;
  }

  final overLan = lanSenderDeviceName != null;
  final updatedRows = await SQLiteService().updateStuff(
    {
      'status': TransactionStatuses.forwardedPending,
      'alternativeDeliveryNextAttemptAt': null,
      'ussdReply': 'Alternative request durably received by target. '
          'Waiting for execution result.',
    },
    overLan
        ? 'forwardingJobId = ? AND id = ? AND status = ? AND '
            'forwardingTransport = ? AND '
            'TRIM(forwardingRecipientDeviceName) = ?'
        : 'forwardingJobId = ? AND id = ? AND status = ?',
    [
      forwardingJobId,
      int.tryParse(transactionId) ?? -1,
      TransactionStatuses.alternativeDeliveryPending,
      if (overLan) 'lan',
      if (overLan) lanSenderDeviceName.trim(),
    ],
    'transactions',
  );
  debugPrint(
    'ALT DELIVERY RECEIVED: job=$forwardingJobId, '
    'transaction=$transactionId, updatedRows=$updatedRows',
  );

  await _persistAckState(
    message,
    ackScope: 'process_alt_request',
  );
}

/// [lanSenderDeviceName] is the authenticated peer when the receipt arrived
/// over LAN; the job must then have arrived from that device over LAN.
Future<void> _handleForwardedAltResultAck(
  RemoteMessage message, {
  String? lanSenderDeviceName,
}) async {
  final forwardingJobId = message.data['forwardingJobId']?.toString() ?? '';
  final ackKind = message.data['ackKind']?.toString().toLowerCase() ?? '';
  final status = message.data['status']?.toString().toLowerCase() ?? '';
  final resultStatus = message.data['resultStatus']?.toString() ?? '';
  if (forwardingJobId.isEmpty ||
      ackKind != 'alternative_result_received' ||
      status != 'alternative-result-received' ||
      resultStatus.isEmpty) {
    debugPrint(
      'ALT RESULT ACK ignored: missing application-level receipt fields',
    );
    return;
  }

  final job = await SQLiteService().getAlternativeJob(forwardingJobId);
  if (job == null || job['resultStatus'] != resultStatus) {
    debugPrint(
      'ALT RESULT ACK ignored: stale result receipt '
      'job=$forwardingJobId resultStatus=$resultStatus',
    );
    return;
  }
  // Device names are compared trimmed: an Online device name may carry stray
  // whitespace, while LAN peers and this device's own name are trimmed.
  final expectedSender = job['senderDeviceName']?.toString().trim() ?? '';
  final expectedRecipient =
      job['recipientDeviceName']?.toString().trim() ?? '';
  final ackSender = message.data['senderDeviceName']?.toString().trim() ?? '';
  final ackRecipient =
      message.data['recipientDeviceName']?.toString().trim() ?? '';
  final transactionId = message.data['transactionId']?.toString() ?? '';
  final localDeviceName = (await forwardingDeviceName() ?? '').trim();
  // The receipt comes from the device that requested the alternative and is
  // addressed to this device, over the transport the request arrived on.
  // Over LAN the sender is also the authenticated peer.
  final devicesMismatch = (lanSenderDeviceName != null
          ? job['transport'] != 'lan' ||
              lanSenderDeviceName.trim() != expectedSender
          : job['transport'] == 'lan') ||
      (expectedSender.isNotEmpty && ackSender != expectedSender) ||
      (expectedRecipient.isNotEmpty && ackRecipient != expectedRecipient);
  if (transactionId != job['transactionId']?.toString() ||
      devicesMismatch ||
      (localDeviceName.isNotEmpty && expectedRecipient != localDeviceName)) {
    debugPrint(
      'ALT RESULT ACK ignored: job/device/transaction mismatch '
      'job=$forwardingJobId transaction=$transactionId',
    );
    return;
  }

  final updated = await SQLiteService().updateAlternativeJob(
    forwardingJobId,
    {
      'resultDeliveryState': 'delivered',
      'resultNextAttemptAt': 0,
      'updatedAt': DateTime.now().millisecondsSinceEpoch,
    },
  );
  debugPrint(
    'ALT RESULT ACK: job=$forwardingJobId marked delivered; rows=$updated',
  );
  await TransactionController()
      .completeForwardedAlternativeResultAcknowledgement(forwardingJobId);
  await _persistAckState(message, ackScope: 'forwarded_alt_result');
}

/// Over LAN, [replySink] carries the receipt and
/// [authenticatedSenderDeviceName] must be the device the alternative was
/// sent to over LAN.
Future<void> _handleForwardedAltResult(
  RemoteMessage message, {
  ForwardingReplySink? replySink,
  String? authenticatedSenderDeviceName,
}) async {
  final forwardingJobId = message.data['forwardingJobId']?.toString() ?? '';

  final transactionId = message.data['transactionId']?.toString() ?? '';

  final status = message.data['status']?.toString() ?? '';

  final ussdReply = message.data['ussdReply']?.toString() ?? '';

  debugPrint(
    'FORWARDED_ALT_RESULT received: '
    'transactionId=$transactionId, '
    'forwardingJobId=$forwardingJobId, '
    'status=$status',
  );

  if (forwardingJobId.isEmpty) {
    debugPrint(
      'FORWARDED_ALT_RESULT ignored: missing forwardingJobId',
    );
    return;
  }

  final matchingTransactions = await SQLiteService().queryCustom(
    'transactions',
    'forwardingJobId = ? AND id = ?',
    [forwardingJobId, int.tryParse(transactionId) ?? -1],
  );
  if (matchingTransactions.length != 1) {
    final jobRows = await SQLiteService().queryCustom(
      'transactions',
      'forwardingJobId = ?',
      [forwardingJobId],
      columns: ['id'],
    );
    if (jobRows.isEmpty) {
      // The transaction is gone from this phone (deleted from History).
      // Nothing here can change, so tell Phone C to stop resending it.
      debugPrint(
        'FORWARDED_ALT_RESULT: job=$forwardingJobId is no longer on this '
        'phone; acknowledging so Phone C stops resending',
      );
      await _sendImmediateAck(
        message,
        originalType: 'forwarded_alt_result',
        ackKind: 'alternative_result_received',
        status: 'alternative-result-received',
        replySink: replySink,
      );
      return;
    }
    debugPrint(
      'FORWARDED_ALT_RESULT ignored: transaction/job mismatch '
      'job=$forwardingJobId transaction=$transactionId',
    );
    return;
  }
  final matchedTransaction = matchingTransactions.first;
  final expectedSender =
      matchedTransaction['forwardingRecipientDeviceName']?.toString() ?? '';
  final expectedRecipient =
      matchedTransaction['alternativeRequestSenderDeviceName']?.toString() ??
          await forwardingDeviceName() ??
          '';
  if (replySink != null &&
      (matchedTransaction['forwardingTransport'] != 'lan' ||
          authenticatedSenderDeviceName?.trim() != expectedSender.trim())) {
    debugPrint(
      'FORWARDED_ALT_RESULT ignored: LAN result from an unexpected device '
      'job=$forwardingJobId',
    );
    return;
  }
  final resultSender = message.data['senderDeviceName']?.toString() ?? '';
  final resultRecipient = message.data['recipientDeviceName']?.toString() ?? '';
  if ((expectedSender.isNotEmpty && resultSender != expectedSender) ||
      (expectedRecipient.isNotEmpty && resultRecipient != expectedRecipient)) {
    debugPrint(
      'FORWARDED_ALT_RESULT ignored: device mismatch '
      'job=$forwardingJobId from=$resultSender to=$resultRecipient',
    );
    return;
  }

  // Every alternative is the Second Attempt of this transaction, so its
  // final success is Pata More; rows finished before that was the case stay
  // Successful(Confirmed).
  bool isFinal(Object? status) =>
      status == TransactionStatuses.doneConfirmed ||
      status == TransactionStatuses.pataMore;

  Future<void> acknowledgeResult() async {
    await _sendImmediateAck(
      message,
      originalType: 'forwarded_alt_result',
      ackKind: 'alternative_result_received',
      status: 'alternative-result-received',
      replySink: replySink,
    );
    await _persistAckState(
      message,
      ackScope: 'forwarded_alt_result',
    );
  }

  if (status == TransactionStatuses.alternativeAmbiguous) {
    final updatedRows = await SQLiteService().updateStuff(
      {
        'status': TransactionStatuses.alternativeAmbiguous,
        'canRetry': 0,
        'ussdReply': ussdReply,
        'timeStamp': DateTime.now().millisecondsSinceEpoch,
      },
      'forwardingJobId = ? AND id = ? AND status NOT IN (?, ?)',
      [
        forwardingJobId,
        matchedTransaction['id'],
        TransactionStatuses.doneConfirmed,
        TransactionStatuses.pataMore,
      ],
      'transactions',
    );
    final rows = await SQLiteService().queryCustom(
      'transactions',
      'forwardingJobId = ? AND id = ?',
      [forwardingJobId, matchedTransaction['id']],
      columns: ['status'],
    );
    final durablyHandled = rows.any(
      (row) =>
          row['status'] == TransactionStatuses.alternativeAmbiguous ||
          isFinal(row['status']),
    );
    debugPrint(
      'ALT RESULT AMBIGUOUS: job=$forwardingJobId, '
      'updatedRows=$updatedRows, durablyHandled=$durablyHandled',
    );
    if (durablyHandled) {
      await acknowledgeResult();
    }
    return;
  }

  if (status == TransactionStatuses.advancedUssd) {
    debugPrint(
      'ALT RESULT: advancedUssd is intermediate for jobId=$forwardingJobId; '
      'leaving pending',
    );
    return;
  }

  // A failed attempt stays on Phone C, which keeps retrying: this row stays
  // Forwarded (Pending) and the queue to Phone C moves on. A plain error comes
  // from a Phone C that has not been updated yet.
  if (status == TransactionStatuses.alternativeRetrying ||
      status == TransactionStatuses.error) {
    final updatedRows = await SQLiteService().updateStuff(
      {
        'status': TransactionStatuses.forwardedPending,
        'alternativeQueueState': 'released',
        'alternativeDeliveryNextAttemptAt': null,
        'canRetry': 0,
      },
      'forwardingJobId = ? AND id = ? AND alternativeQueueState = ? '
          'AND status IN (?, ?)',
      [
        forwardingJobId,
        matchedTransaction['id'],
        'active',
        TransactionStatuses.alternativeDeliveryPending,
        TransactionStatuses.forwardedPending,
      ],
      'transactions',
    );
    debugPrint(
      'ALT RESULT: job=$forwardingJobId still retrying on $expectedSender; '
      'updatedRows=$updatedRows',
    );
    if (updatedRows == 1 && expectedSender.isNotEmpty) {
      await TransactionController()
          .dispatchNextAlternativeDelivery(expectedSender);
    }
    await acknowledgeResult();
    return;
  }

  // Okoa: the customer's line is inactive. Phone A's copy moves too.
  if (status == TransactionStatuses.hasOkoa) {
    final updatedRows = await SQLiteService().updateStuff(
      {
        'status': TransactionStatuses.hasOkoa,
        'alternativeQueueState': 'released',
        'alternativeDeliveryNextAttemptAt': null,
        'canRetry': 0,
        'ussdReply': ussdReply,
        'timeStamp': DateTime.now().millisecondsSinceEpoch,
      },
      'forwardingJobId = ? AND id = ? AND status NOT IN (?, ?)',
      [
        forwardingJobId,
        matchedTransaction['id'],
        TransactionStatuses.doneConfirmed,
        TransactionStatuses.pataMore,
      ],
      'transactions',
    );
    final origin =
        matchedTransaction['forwardingSenderDeviceName']?.toString() ?? '';
    if (updatedRows == 1 && origin.isNotEmpty) {
      await TransactionController().sendForwardingConfirmation(
        forwardingJobId: forwardingJobId,
        recipientDeviceName: origin,
        transactionId: matchedTransaction['id'].toString(),
        resultStatus: TransactionStatuses.hasOkoa,
      );
    }
    if (updatedRows == 1 &&
        matchedTransaction['alternativeQueueState'] == 'active' &&
        expectedSender.isNotEmpty) {
      await TransactionController()
          .dispatchNextAlternativeDelivery(expectedSender);
    }
    await acknowledgeResult();
    return;
  }

  if (status == TransactionStatuses.successfulPending) {
    final updatedRows = await SQLiteService().updateStuff(
      {
        'status': TransactionStatuses.successfulPending,
        'alternativeQueueState': 'released',
        'alternativeDeliveryNextAttemptAt': null,
        'canRetry': 0,
        'ussdReply': ussdReply,
        'timeStamp': DateTime.now().millisecondsSinceEpoch,
      },
      // The slot may be released already: an earlier attempt failed on Phone C
      // and this is its retry.
      'forwardingJobId = ? AND id = ? AND alternativeQueueState IN (?, ?) '
          'AND status IN (?, ?, ?, ?)',
      [
        forwardingJobId,
        matchedTransaction['id'],
        'active',
        'released',
        TransactionStatuses.alternativeDeliveryPending,
        TransactionStatuses.forwardedPending,
        TransactionStatuses.alternativeFailed,
        TransactionStatuses.hasOkoa,
      ],
      'transactions',
    );
    if (updatedRows == 1) {
      debugPrint(
        'ALT_QUEUE: T${matchedTransaction['id']} Successful(Pending)',
      );
      debugPrint(
        'ALT_QUEUE: recipient=$expectedSender released '
        'T${matchedTransaction['id']}',
      );
    }
    final currentRows = await SQLiteService().queryCustom(
      'transactions',
      'forwardingJobId = ? AND id = ?',
      [forwardingJobId, matchedTransaction['id']],
      columns: ['status', 'alternativeQueueState'],
    );
    final current = currentRows.firstOrNull;
    if (current?['status'] == TransactionStatuses.successfulPending &&
        current?['alternativeQueueState'] == 'released' &&
        expectedSender.isNotEmpty) {
      await TransactionController()
          .dispatchNextAlternativeDelivery(expectedSender);
    }
    if (currentRows.any((row) =>
        row['status'] == TransactionStatuses.successfulPending ||
        isFinal(row['status']))) {
      await acknowledgeResult();
    }
    return;
  }

  if (status != TransactionStatuses.doneConfirmed) {
    debugPrint(
      'FORWARDED_ALT_RESULT: storing non-success alternative result '
      'for job=$forwardingJobId status=$status',
    );
    final updatedRows = await SQLiteService().updateStuff(
      {
        'status': TransactionStatuses.alternativeFailed,
        'alternativeQueueState': 'released',
        'canRetry': 0,
        'ussdReply': ussdReply,
        'timeStamp': DateTime.now().millisecondsSinceEpoch,
      },
      'forwardingJobId = ? AND id = ? AND alternativeQueueState = ? '
          'AND status NOT IN (?, ?)',
      [
        forwardingJobId,
        matchedTransaction['id'],
        'active',
        TransactionStatuses.doneConfirmed,
        TransactionStatuses.pataMore,
      ],
      'transactions',
    );
    final rows = await SQLiteService().queryCustom(
      'transactions',
      'forwardingJobId = ? AND id = ?',
      [forwardingJobId, matchedTransaction['id']],
      columns: ['status'],
    );
    if (rows
        .any((row) => row['status'] == TransactionStatuses.alternativeFailed)) {
      if (updatedRows == 1 && expectedSender.isNotEmpty) {
        await TransactionController()
            .dispatchNextAlternativeDelivery(expectedSender);
      }
      await acknowledgeResult();
    }
    return;
  }

  final updatedRows = await SQLiteService().updateStuff(
    {
      'status': TransactionStatuses.pataMore,
      if (matchedTransaction['alternativeQueueState'] == 'active')
        'alternativeQueueState': 'released',
      'canRetry': 0,
      'ussdReply': ussdReply,
      'timeStamp': DateTime.now().millisecondsSinceEpoch,
    },
    'forwardingJobId = ? AND id = ? AND status NOT IN (?, ?)',
    [
      forwardingJobId,
      matchedTransaction['id'],
      TransactionStatuses.doneConfirmed,
      TransactionStatuses.pataMore,
    ],
    'transactions',
  );

  debugPrint(
    'FORWARDED_ALT_RESULT UPDATE: '
    'forwardingJobId=$forwardingJobId, '
    'updatedRows=$updatedRows',
  );

  if (updatedRows > 0) {
    debugPrint(
      'ALT RESULT: updated local transaction by jobId=$forwardingJobId',
    );
    debugPrint(
      'ALT_QUEUE: T${matchedTransaction['id']} final confirmation',
    );
    if (matchedTransaction['alternativeQueueState'] == 'active' &&
        expectedSender.isNotEmpty) {
      await TransactionController()
          .dispatchNextAlternativeDelivery(expectedSender);
    }
  } else {
    final existingRows = await SQLiteService().queryCustom(
      'transactions',
      'forwardingJobId = ? AND id = ?',
      [forwardingJobId, matchedTransaction['id']],
      columns: ['status'],
    );
    if (existingRows.isNotEmpty &&
        existingRows.every((row) => isFinal(row['status']))) {
      debugPrint('ALT RESULT: duplicate final result ignored');
    } else {
      debugPrint(
        'ALT RESULT: no unconfirmed transaction found for jobId=$forwardingJobId',
      );
    }
  }

  final tx = await SQLiteService().queryCustom(
    'transactions',
    'forwardingJobId = ? AND id = ? AND status IN (?, ?)',
    [
      forwardingJobId,
      matchedTransaction['id'],
      TransactionStatuses.doneConfirmed,
      TransactionStatuses.pataMore,
    ],
    limit: 1,
  );
  if (tx.isNotEmpty) {
    final forwardingSenderDeviceName =
        tx.first['forwardingSenderDeviceName']?.toString() ?? '';
    final confirmationDelivered =
        tx.first['alternativeConfirmationDelivered'] == 1;
    // No Phone A (this phone received the payment itself): there is no
    // B-to-A confirmation to wait for, so the result can be acknowledged.
    var confirmationDurablyRecorded =
        forwardingSenderDeviceName.isEmpty || confirmationDelivered;
    if (!confirmationDurablyRecorded) {
      final confirmation =
          await SQLiteService().getForwardingConfirmation(forwardingJobId);
      confirmationDurablyRecorded = confirmation != null;
      // Phone A was told Okoa; this confirmation upgrades its copy.
      if (confirmation?['resultStatus'] == TransactionStatuses.hasOkoa &&
          forwardingSenderDeviceName.isNotEmpty) {
        await TransactionController().sendForwardingConfirmation(
          forwardingJobId: forwardingJobId,
          recipientDeviceName: forwardingSenderDeviceName,
          transactionId: tx.first['id']?.toString() ?? '',
        );
      }
      if (confirmation == null && forwardingSenderDeviceName.isNotEmpty) {
        await TransactionController().ensureForwardingConfirmation(
          forwardingJobId: forwardingJobId,
          recipientDeviceName: forwardingSenderDeviceName,
          transactionId: tx.first['id']?.toString() ?? '',
        );
        confirmationDurablyRecorded =
            await SQLiteService().getForwardingConfirmation(forwardingJobId) !=
                null;
      }
    }
    if (!confirmationDurablyRecorded) {
      debugPrint(
        'ALT RESULT: not acknowledging job=$forwardingJobId; '
        'B-to-A confirmation is not durably recorded',
      );
      return;
    }
    if (forwardingSenderDeviceName.isNotEmpty && !confirmationDelivered) {
      debugPrint(
        'ALT RESULT: B-to-A confirmation outbox is durable '
        'for jobId=$forwardingJobId',
      );
    }
  }

  final handledRows = await SQLiteService().queryCustom(
    'transactions',
    'forwardingJobId = ? AND id = ?',
    [forwardingJobId, matchedTransaction['id']],
    columns: ['status'],
  );
  if (handledRows.any((row) => isFinal(row['status']))) {
    await acknowledgeResult();
  }
}

Future<void> _handleForwardedSmsAck(RemoteMessage message) =>
    handleForwardedSmsAcknowledgement(message);

/// Handles forwarded-SMS acknowledgements (receipt, final confirmation and
/// confirmation receipt).
///
/// [authenticatedSenderDeviceName] is the paired device a transport has
/// authenticated as this message's sender. The Internet (FCM) path cannot
/// establish that and leaves it null, so the device names in the message are
/// only claims. It is checked for final confirmations.
Future<void> handleForwardedSmsAcknowledgement(
  RemoteMessage message, {
  String? authenticatedSenderDeviceName,
  ForwardingReplySink? replySink,
}) async {
  final forwardingJobId = message.data['forwardingJobId']?.toString() ?? '';

  final ackKind = message.data['ackKind']?.toString().toLowerCase() ?? '';

  final status = message.data['status']?.toString().toLowerCase() ?? '';

  debugPrint(
    'FORWARDED_SMS ACK: '
    'ackKind=$ackKind, '
    'status=$status, '
    'forwardingJobId=$forwardingJobId',
  );

  // Receipt of this message means Phone A has durably handled the final ACK.
  // Remove Phone B's retry record only for this explicit receipt kind.
  if (ackKind == 'confirmation_received') {
    if (forwardingJobId.isNotEmpty) {
      await SQLiteService().acknowledgeForwardingConfirmation(forwardingJobId);
      await SQLiteService().updateStuff(
        {'awaitingTopUp': 0},
        'forwardingJobId = ?',
        [forwardingJobId],
        'transactions',
      );
    }
    await _persistAckState(message, ackScope: 'forwarded_sms_confirmation');
    return;
  }

  if (forwardingJobId.isEmpty) {
    debugPrint(
      'FORWARDED_SMS ACK received without forwardingJobId',
    );

    await _persistAckState(
      message,
      ackScope: 'forwarded_sms',
    );

    return;
  }

  // A normal "received" ACK only means Phone B received
  // the forwarded SMS. It MUST NOT confirm Phone A.
  if (ackKind == 'received' || status == 'received') {
    if (!isForwardingReceiptAcknowledgement(
      ackKind: ackKind,
      status: status,
    )) {
      debugPrint(
        'FORWARDED_SMS: malformed receipt ACK; ignoring. '
        'ackKind=$ackKind status=$status job=$forwardingJobId',
      );
      return;
    }
    final transactionId = message.data['transactionId']?.toString() ?? '';
    final receivedBy = message.data['senderDeviceName']?.toString() ?? '';
    final receivedFor = message.data['recipientDeviceName']?.toString() ?? '';
    final localSender = await forwardingDeviceName() ?? '';
    final acknowledged =
        await SQLiteService().acknowledgeForwardingDeliveryIfMatches(
      forwardingJobId: forwardingJobId,
      transactionRowId: transactionId,
      receivedSenderDeviceName: receivedBy,
      receivedRecipientDeviceName: receivedFor,
      localDeviceName: localSender,
    );
    if (!acknowledged) {
      debugPrint(
        'FORWARDED_SMS: received ACK correlation mismatch; ignoring. '
        'job=$forwardingJobId transaction=$transactionId '
        'from=$receivedBy to=$receivedFor',
      );
      return;
    }
    debugPrint(
      'FORWARDED_SMS: received ACK only. '
      'Keeping transaction forwarded-pending.',
    );

    await _persistAckState(
      message,
      ackScope: 'forwarded_sms',
    );

    return;
  }

  // Only an explicit transaction confirmation is allowed
  // to change Phone A to forwarded-confirmed.
  if (!isFinalForwardedSmsConfirmation(
    ackKind: ackKind,
    status: status,
  )) {
    debugPrint(
      'FORWARDED_SMS: non-confirmation ACK. '
      'Keeping transaction forwarded-pending.',
    );

    await _persistAckState(
      message,
      ackScope: 'forwarded_sms',
    );

    return;
  }

  final jobRows = await SQLiteService().queryCustom(
    'transactions',
    'forwardingJobId = ?',
    [forwardingJobId],
  );

  debugPrint(
    'FORWARDED_SMS CONFIRMATION LOOKUP: '
    'forwardingJobId=$forwardingJobId, '
    'rowIds=${jobRows.map((row) => row['id']).toList()}',
  );

  if (jobRows.isEmpty) {
    debugPrint(
      'FORWARDED_SMS CONFIRMATION: '
      'No transaction found for forwardingJobId=$forwardingJobId',
    );
    _confirmationLog.warn('Confirmation not receipted: job unknown here', {
      'jobId': forwardingJobId,
      'from': message.data['senderDeviceName']?.toString() ?? '',
    });

    await _persistAckState(
      message,
      ackScope: 'forwarded_sms',
    );
    // No receipt: an unknown job is not answered. Phone B tells its user
    // when its result keeps going unreceipted.

    return;
  }

  // Apply the confirmation only to rows it correlates with: the device the
  // job was forwarded to, addressed to this device, for this job's receipt.
  final localDeviceName = await forwardingDeviceName() ?? '';
  final rejections = <ForwardingConfirmationRejection>{};
  final beforeAckRows = <Map<String, dynamic>>[];
  for (final row in jobRows) {
    final rejection = forwardingConfirmationRejection(
      expectedRecipientDeviceName:
          row['forwardingRecipientDeviceName']?.toString() ?? '',
      expectedSenderDeviceName:
          row['forwardingSenderDeviceName']?.toString() ?? '',
      localDeviceName: localDeviceName,
      expectedReceiptCode: row['transactionId']?.toString() ?? '',
      receivedSenderDeviceName:
          message.data['senderDeviceName']?.toString() ?? '',
      receivedRecipientDeviceName:
          message.data['recipientDeviceName']?.toString() ?? '',
      receivedTransactionId: message.data['transactionId']?.toString() ?? '',
      authenticatedSenderDeviceName: authenticatedSenderDeviceName,
    );
    if (rejection == null) {
      beforeAckRows.add(row);
    } else {
      rejections.add(rejection);
    }
  }

  if (beforeAckRows.isEmpty) {
    // Diagnostic only: identifiers and reason codes, no message contents.
    debugPrint(
      'FORWARDED_SMS CONFIRMATION REJECTED: '
      'forwardingJobId=$forwardingJobId, '
      'reasons=${rejections.map((reason) => reason.name).join(',')}, '
      'authenticatedSender=${authenticatedSenderDeviceName != null}',
    );
    _confirmationLog.warn('Confirmation not receipted: rejected', {
      'jobId': forwardingJobId,
      'from': message.data['senderDeviceName']?.toString() ?? '',
      'reasons': rejections.map((reason) => reason.name).join(','),
    });

    await _persistAckState(
      message,
      ackScope: 'forwarded_sms',
    );
    await _reportRejectedConfirmation(message, jobRows);

    return;
  }

  final resultStatus = message.data['resultStatus']?.toString() ?? '';
  // Phone B stayed on Second Attempt (no alternative code): this job is not
  // confirmed; Phone A replies to the customer and may wait for a top-up.
  final isSecondAttempt = resultStatus == TransactionStatuses.secondAttempt;
  // Phone B holds it as a repeat purchase (the customer already bought this
  // bundle today): it sent the repeat fee to ask for. This phone asks the
  // customer, and once the fee is paid sends the payment back to Phone B to
  // be sold (Pata Twice there, Forwarded (Successful) here).
  final repeatFee =
      int.tryParse(message.data['requiredTopUp']?.toString() ?? '');
  final repeatTarget =
      int.tryParse(message.data['targetAmount']?.toString() ?? '');
  final isRepeatHold = isSecondAttempt &&
      repeatFee != null &&
      repeatFee > 0 &&
      repeatTarget != null &&
      repeatTarget > repeatFee;
  // Phone B sold it without commission (Pata Twice on Phone B): on this
  // phone it is Forwarded (Successful), like any job Phone B sold.
  var awaitingTopUp = false;
  int? requiredTopUp;
  int? targetAmount;
  int? unavailableNumber;
  String unavailableFirstName = '';
  String unavailableLastName = '';
  int unavailableAmount = 0;
  int? resolvedTargetOfferId;
  final sourceTransaction = beforeAckRows.first;
  if (resultStatus != TransactionStatuses.hasOkoa &&
      resultStatus != TransactionStatuses.unavailableOffer &&
      !isSecondAttempt) {
    final source = sourceTransaction['source']?.toString().trim() ?? '';
    final sourceParts = source.split(RegExp(r'\s+'));
    unavailableNumber =
        int.tryParse(sourceTransaction['number']?.toString() ?? '') ?? 0;
    unavailableFirstName = sourceParts.first;
    unavailableLastName = sourceParts.skip(1).join(' ');
    unavailableAmount =
        int.tryParse(sourceTransaction['amount']?.toString() ?? '') ?? 0;
  }
  if (resultStatus == TransactionStatuses.unavailableOffer || isSecondAttempt) {
    // The origin transaction carries the configured target offer association.
    final amount =
        int.tryParse(sourceTransaction['amount']?.toString() ?? '') ?? 0;
    unavailableAmount = amount;
    final controller = TransactionController();
    if (isRepeatHold) {
      // The fee Phone B asked for, not a configured top-up target.
      awaitingTopUp = true;
      requiredTopUp = repeatFee;
      targetAmount = repeatTarget;
    } else {
      // A Second Attempt target comes only from its own reply.
      final storedTargetOfferId = isSecondAttempt
          ? null
          : int.tryParse(sourceTransaction['targetOfferId']?.toString() ?? '');
      final configuredTarget = storedTargetOfferId != null
          ? (
              id: storedTargetOfferId,
              amount: await controller.getOfferAmountById(storedTargetOfferId),
            )
          : await controller.findConfiguredTopUpTarget(resultStatus, amount);
      resolvedTargetOfferId = configuredTarget?.id ?? storedTargetOfferId;
      final resolvedTargetAmount = configuredTarget?.amount;
      final requiredAmount =
          calculateRequiredTopUp(amount, resolvedTargetAmount);
      final hasReply = await controller.hasConfiguredReplyFor(
        resultStatus,
        amount,
      );
      if (requiredAmount != null && hasReply) {
        awaitingTopUp = true;
        targetAmount = resolvedTargetAmount;
        requiredTopUp = requiredAmount;
      } else if (isSecondAttempt) {
        // No target offer: the customer adds whatever the operator asked
        // for, and the sum is forwarded as a new amount.
        awaitingTopUp = true;
      }
    }

    unavailableNumber =
        int.tryParse(sourceTransaction['number']?.toString() ?? '') ?? 0;
    final source = sourceTransaction['source']?.toString().trim() ?? '';
    final sourceParts = source.split(RegExp(r'\s+'));
    unavailableFirstName = sourceParts.isEmpty ? '' : sourceParts.first;
    unavailableLastName =
        sourceParts.length < 2 ? '' : sourceParts.skip(1).join(' ');
  }

  final updatedRows = await SQLiteService().updateStuff(
    {
      // Okoa: Phone B's purchase failed because the customer's line is
      // inactive. A later confirmation from Phone B still upgrades it.
      'status': resultStatus == TransactionStatuses.hasOkoa
          ? TransactionStatuses.hasOkoa
          : isSecondAttempt
              ? TransactionStatuses.secondAttempt
              : awaitingTopUp
                  ? TransactionStatuses.forwardedPending
                  : TransactionStatuses.forwardedConfirmed,
      'canRetry': 0,
      'awaitingTopUp': awaitingTopUp ? 1 : 0,
      'requiredTopUp': requiredTopUp,
      'targetAmount': targetAmount,
      if (resolvedTargetOfferId != null) 'targetOfferId': resolvedTargetOfferId,
      // Found by the fee payment, which sends the payment back to Phone B.
      if (isRepeatHold)
        'ussdReply': repeatPurchaseHoldReply(
          amount: unavailableAmount,
          fee: repeatFee,
        ),
      // The top-up is forwarded as a new job; remember this one so Phone B
      // can be told when the combined amount completes.
      if (isSecondAttempt && !isRepeatHold) ...{
        'pataMoreJobId': forwardingJobId,
        'pataMoreDeviceName':
            sourceTransaction['forwardingRecipientDeviceName'],
        'pataMoreTransport': sourceTransaction['forwardingTransport'],
      },
    },
    // Only correlated rows; a row already forwarded-confirmed (or Pata Twice,
    // from an earlier version) is terminal and is not changed by a late or
    // repeated confirmation. A Second Attempt report applies once, to a job
    // still pending.
    'forwardingJobId = ? AND id IN '
        '(${List.filled(beforeAckRows.length, '?').join(', ')}) '
        '${isSecondAttempt ? 'AND status IN (?, ?, ?)' : 'AND status NOT IN (?, ?)'}',
    [
      forwardingJobId,
      ...beforeAckRows.map((row) => row['id']),
      if (isSecondAttempt) ...[
        TransactionStatuses.forwardedPending,
        TransactionStatuses.forwardedOnline,
        TransactionStatuses.forwarded,
      ] else ...[
        TransactionStatuses.forwardedConfirmed,
        TransactionStatuses.pataTwice,
      ],
    ],
    'transactions',
  );

  debugPrint(
    'FORWARDED_SMS CONFIRMATION UPDATE: '
    'forwardingJobId=$forwardingJobId, '
    'updatedRows=$updatedRows',
  );

  await _persistAckState(
    message,
    ackScope: 'forwarded_sms',
  );

  // Phone B found the customer already recommended and this phone now holds
  // the job as Second Attempt: this phone alerts the admin (Phone B may have
  // a SIM that cannot send SMS). Once, when the row changed.
  if (updatedRows > 0 && isSecondAttempt) {
    // The offer bought, not the Second Attempt reply's top-up target.
    final offerRows = await SQLiteService().queryCustom(
      'ussdCodes',
      'amount = ?',
      [unavailableAmount],
      columns: ['offerName'],
      limit: 1,
    );
    unawaited(AppAlertService.instance.reportTransactionResult(
      status: TransactionStatuses.secondAttempt,
      number: int.tryParse(sourceTransaction['number']?.toString() ?? '') ?? 0,
      amount: unavailableAmount,
      offerName:
          offerRows.isEmpty ? null : offerRows.first['offerName']?.toString(),
      customerName: sourceTransaction['source']?.toString(),
    ));
  }

  const successReplyStatus = TransactionStatuses.forwardedConfirmed;
  if (updatedRows > 0 &&
      unavailableNumber != null &&
      (resultStatus == TransactionStatuses.unavailableOffer ||
          isSecondAttempt ||
          await TransactionController().hasConfiguredReplyFor(
            successReplyStatus,
            unavailableAmount,
          ))) {
    await TransactionController().processReply(
      unavailableNumber,
      resultStatus == TransactionStatuses.unavailableOffer || isSecondAttempt
          ? resultStatus
          : successReplyStatus,
      unavailableFirstName,
      unavailableLastName,
      unavailableAmount,
      transactionKey: sourceTransaction['transactionId']?.toString(),
    );
  }

  // A confirmed combined (topped-up) amount completes the forwarded Second
  // Attempt it replaced. Also run for a repeated confirmation, in case the
  // first one was interrupted; it is idempotent.
  if (resultStatus != TransactionStatuses.hasOkoa &&
      resultStatus != TransactionStatuses.unavailableOffer &&
      !isSecondAttempt) {
    final controller = TransactionController();
    for (final row in beforeAckRows) {
      await controller.completePataMoreFor(row, forwardingJobId);
    }
  }

  // Send a receipt after the update (including idempotent duplicate delivery).
  // Phone B retries the final confirmation until this receipt arrives.
  await _sendForwardingConfirmationReceipt(message, forwardingJobId, replySink);
}

final BsatLogger _confirmationLog = BsatLogger(tag: 'Forwarding');

/// Tells the user once that a paired phone's result for a job this phone
/// forwarded did not match it: the phones' names or pairing are wrong.
Future<void> _reportRejectedConfirmation(
  RemoteMessage message,
  List<Map<String, dynamic>> jobRows,
) async {
  final unreported = jobRows
      .where((row) => row['forwardingProblemNotifiedAt'] == null)
      .toList();
  if (unreported.isEmpty) return;
  final claimedSender = message.data['senderDeviceName']?.toString() ?? '';
  final expected =
      unreported.first['forwardingRecipientDeviceName']?.toString() ?? '';
  await showForwardingProblemNotice(
    key: 'rejected_${message.data['forwardingJobId']}',
    title: 'A forwarded result was not accepted',
    body: '${claimedSender.isEmpty ? 'A paired phone' : claimedSender} sent '
        'a result for KSh ${unreported.first['amount']}, but this phone '
        'forwarded it to ${expected.isEmpty ? 'another phone' : expected}, so '
        'it stays Forwarded (Pending). Check that each phone keeps the device '
        'name it was paired with, then pair them again if a name changed.',
  );
  await SQLiteService().markForwardingProblemNotified(
    unreported.map((row) => row['id']).toList(),
  );
}

Future<void> _sendForwardingConfirmationReceipt(
  RemoteMessage message,
  String forwardingJobId,
  ForwardingReplySink? replySink,
) async {
  final senderDeviceName = await forwardingDeviceName() ?? '';
  final recipientDeviceName =
      message.data['senderDeviceName']?.toString() ?? '';
  if (senderDeviceName.isNotEmpty && recipientDeviceName.isNotEmpty) {
    final receipt = {
      'title': 'BSAT Online Forwarding',
      'body': 'Forwarding confirmation received',
      'senderDeviceName': senderDeviceName,
      'recipientDeviceName': recipientDeviceName,
      'data': {
        'type': 'forwarded_sms_ack',
        'ackKind': 'confirmation_received',
        'status': 'received',
        'forwardingJobId': forwardingJobId,
        'senderDeviceName': senderDeviceName,
        'recipientDeviceName': recipientDeviceName,
      },
    };
    if (replySink != null) {
      // A confirmation that arrived over LAN is receipted over LAN.
      await replySink(receipt);
    } else {
      await InternetForwardingTransport().submit(ForwardingSubmission(receipt));
    }
  }
}

Future<void> _handleDataRequestAck(RemoteMessage message) async {
  await _persistAckState(message, ackScope: 'data_request');
}

Future<void> _handleGenericDataRequestAck(RemoteMessage message) async {
  await _persistAckState(message, ackScope: 'generic_data_request');
}

Future<void> _handleDeviceSettingsRequestAck(RemoteMessage message) async {
  await _persistAckState(message, ackScope: 'device_settings_request');
}

Future<void> _handleOffersRequestAck(RemoteMessage message) async {
  await _persistAckState(message, ackScope: 'offers_request');
}

Future<void> _handleOffersResponseAck(RemoteMessage message) async {
  await _persistAckState(message, ackScope: 'offers_response');
}

Future<void> _handleUpdateOffersAck(RemoteMessage message) async {
  await _persistAckState(message, ackScope: 'update_offers');
}

Future<void> _handleRetryTransactionAck(RemoteMessage message) async {
  await _persistAckState(message, ackScope: 'retry_transaction');
}

Future<void> _handleContactsTransferReadyAck(RemoteMessage message) async {
  await _persistAckState(message, ackScope: 'contacts_transfer_ready');
}

Future<void> _handleRenewSubscriptionAck(RemoteMessage message) async {
  await _persistAckState(message, ackScope: 'renew_subscription');
}

Future<void> _handleUnknownAck(RemoteMessage message) async {
  await _persistAckState(message, ackScope: 'unknown');
}

Future<void> _handleSettingsResponse(RemoteMessage message) async {
  final rawData = message.data['data'];
  Map<String, dynamic> settings = {};

  if (rawData is String) {
    try {
      settings = jsonDecode(rawData);
    } catch (e) {
      if (kDebugMode) print('Failed to parse settings data: $e');
    }
  } else if (rawData is Map) {
    settings = Map<String, dynamic>.from(rawData);
  }

  if (settings.isNotEmpty) {
    await SharedPreferencesService().setAll(settings);
    if (kDebugMode) print('Settings updated from SETTINGS_RESPONSE');
  }
}

Future<void> _handleSettingsRequest(RemoteMessage message) async {
  String? callbackUrl = message.data['callbackUrl'] ?? '/api/fcm/receive-data';
  String? requestId = message.data['requestId'];

  final settings = await SharedPreferencesService().getAll();

  final payload = {
    'type': 'SETTINGS_RESPONSE',
    'requestId': requestId,
    'data': settings,
    'messageId': message.messageId
  };

  await BackendService().post(callbackUrl!, body: payload);
}

Future<void> _handleGetMyDBData(RemoteMessage message) async {
  final db = SQLiteService();

  // Extract parameters from the new message format
  String tableName = message.data['tableName'] ?? 'ussdCodes';
  String? queryParamsString = message.data['queryParams'];
  String? requestId = message.data['requestId'];
  String callbackUrl = message.data['callbackUrl'] ??
      '/api/fcm/receive-data'; // Default callback endpoint

  Map<String, dynamic> queryParams = {};
  if (queryParamsString != null && queryParamsString.isNotEmpty) {
    try {
      queryParams = jsonDecode(queryParamsString);
    } catch (e) {
      if (kDebugMode) print("Error parsing queryParams: $e");
    }
  }

  // Determine query options
  int? limit = queryParams['limit'] != null
      ? int.tryParse(queryParams['limit'].toString())
      : null;
  int? offset = queryParams['offset'] != null
      ? int.tryParse(queryParams['offset'].toString())
      : null;
  String? orderBy = queryParams['orderBy']?.toString();
  String? whereClause = queryParams['where']?.toString();
  List<Object?>? whereArgs = queryParams['whereArgs'] != null
      ? (queryParams['whereArgs'] as List).cast<Object?>()
      : null;

  List<Map<String, dynamic>> results = [];

  try {
    results = await db.queryAll(
      tableName,
      limit: limit,
      offset: offset,
      orderBy: orderBy,
      where: whereClause,
      whereArgs: whereArgs,
    );
  } catch (e) {
    if (kDebugMode) print("Error querying database for $tableName: $e");
  }

  // if (callbackUrl != null) {
  final payload = {
    'type': 'DATA_RESPONSE',
    'requestId': requestId,
    'dataType': tableName,
    'data': results,
    'messageId': message.messageId,
    'error': results.isEmpty ? 'No data found or error occurred' : null,
  };

  try {
    // if (callbackUrl.startsWith('http')) {
    //   await http.post(
    //     Uri.parse(callbackUrl),
    //     headers: {'Content-Type': 'application/json'},
    //     body: jsonEncode(payload),
    //   );
    // } else {
    final resp = await BackendService().post(callbackUrl, body: payload);
    if (kDebugMode && resp['success'] == false) {}
    // }
  } catch (e) {
    if (kDebugMode) print("Error sending data back: $e");
  }
  // }
}

Future<void> _handleEditOffer(RemoteMessage message) async {
  final db = SQLiteService();
  final rawOffer = message.data['offer'];
  Map<String, dynamic> offer = {};
  if (rawOffer == null) {
    offer = {};
  } else if (rawOffer is String) {
    try {
      final parsed = jsonDecode(rawOffer);
      if (parsed is Map) offer = Map<String, dynamic>.from(parsed);
    } catch (e) {
      if (kDebugMode) print('Failed to parse offer string: $e');
      offer = {};
    }
  } else if (rawOffer is Map) {
    offer = Map<String, dynamic>.from(rawOffer);
  }

  int? id = offer['id'] != null ? int.tryParse(offer['id'].toString()) : null;
  Map<String, dynamic> updateData = {};

  if (offer['code'] != null) updateData['code'] = offer['code'];
  if (offer['amount'] != null) {
    updateData['amount'] = int.tryParse(offer['amount'].toString());
  }
  if (offer['fromSim'] != null) {
    updateData['fromSim'] = int.tryParse(offer['fromSim'].toString());
  }
  if (offer['dialSim'] != null) {
    updateData['dialSim'] = int.tryParse(offer['dialSim'].toString());
  }
  if (offer['canRetry'] != null) {
    updateData['canRetry'] = int.tryParse(offer['canRetry'].toString());
  }
  if (offer['isAdvanced'] != null) {
    updateData['isAdvanced'] = int.tryParse(offer['isAdvanced'].toString());
  }

  if (offer['enabled'] != null) {
    updateData['enabled'] = int.tryParse(offer['enabled'].toString());
  }

  if (id != null) {
    await db.updateStuff(updateData, 'id = ?', [id], 'ussdCodes');
  } else {
    await db.insertStuff(updateData, 'ussdCodes');
  }
}

Future<void> _handleRetryTransaction(RemoteMessage message) async {
  // String? transactionId = message.data['transactionId'];
  int? id = int.tryParse(message.data['id']?.toString() ?? '');

  if (id != null) {
    // Fetch transaction by ID if needed or just use logic
    final db = SQLiteService();
    var transaction = await db.queryOne('transactions', id);
    // Re-trigger transaction logic
    // Assuming TransactionController has a method for this, otherwise we might need to recreate the request
    // For simplicity, we'll try to re-process if we have the SMS body/context
    // Or if it's a specific USSD:
    if (transaction['ussdDialed'] != null && transaction['simSubId'] != null) {
      // This is simplified; retry usually requires context
      TransactionController().transactGivenUssdAndDialSim(
        transaction['ussdDialed'],
        transaction['simSubId'],
        transaction['amount'],
        false, // IsAdvanced not always stored, might need to fetch from offer or guess
        transaction['number'],
      );
    }
  }
}

/// Portal commands; they reply through [_replyToPortal], not the paired-device
/// MESSAGE_ACK path.
const Set<String> _portalCommandTypes = {
  'RUN_USSD_CODE',
  'DELETE_TRANSACTION',
  'RETRY_TRANSACTION_REQUEST',
};

/// Completes the portal's waiting request (long poll) for [message].
Future<void> _replyToPortal(
  RemoteMessage message, {
  Map<String, dynamic>? data,
  String? error,
}) async {
  final requestId = message.data['requestId']?.toString();
  if (requestId == null || requestId.isEmpty) return;
  try {
    await BackendService().post('/api/fcm/receive-data', body: {
      'type': '${message.data['type']}_RESPONSE',
      'requestId': requestId,
      'messageId': message.messageId,
      'data': data,
      'error': error,
    });
  } catch (e) {
    if (kDebugMode) print('Failed to reply to portal: $e');
  }
}

/// Dials a USSD code sent from the portal, without needing an offer, and
/// records it in History like a code dialed from the Dialpad.
Future<void> _handlePortalRunCode(RemoteMessage message) async {
  final ussdCode = (message.data['ussdCode'] ?? '').toString().trim();
  if (!RegExp(r'^[0-9*#]{2,60}$').hasMatch(ussdCode)) {
    await _replyToPortal(message, error: 'Invalid USSD code');
    return;
  }
  final isAdvancedRaw = message.data['isAdvanced']?.toString().toLowerCase();
  final isAdvanced = isAdvancedRaw == 'true' || isAdvancedRaw == '1';
  final number = int.tryParse(message.data['number']?.toString() ?? '') ?? 0;
  final amount = int.tryParse(message.data['amount']?.toString() ?? '') ?? 0;
  final simSubId = int.tryParse(message.data['simSubId']?.toString() ?? '') ??
      await PhoneService().mostCommonDialSim();

  try {
    final rowId = await TransactionController().transactGivenUssdAndDialSim(
      ussdCode,
      simSubId,
      amount,
      isAdvanced,
      number,
      message: 'Portal',
    );
    Map<String, dynamic> row = {};
    if (rowId != null) {
      try {
        row = Map<String, dynamic>.from(
            await SQLiteService().queryOne('transactions', rowId));
      } catch (_) {}
    }
    await _replyToPortal(message, data: {
      'id': rowId,
      'ussdDialed': ussdCode,
      'simSubId': simSubId,
      'status': row['status'],
      'ussdReply': row['ussdReply'],
    });
  } catch (e) {
    await _replyToPortal(message, error: 'Failed to run code: $e');
  }
}

/// Deletes one History row the portal asked for. Uses the same path as the
/// app's own Delete button, so the M-PESA code is remembered as deleted and
/// never retried.
Future<void> _handlePortalDeleteTransaction(RemoteMessage message) async {
  final id = int.tryParse(message.data['id']?.toString() ?? '');
  if (id == null) {
    await _replyToPortal(message, error: 'Missing transaction id');
    return;
  }
  try {
    final deleted = await SQLiteService().deleteTransaction(id);
    if (deleted == 0) {
      await _replyToPortal(message, error: 'Transaction not found on phone');
    } else {
      await _replyToPortal(message, data: {'id': id, 'deleted': deleted});
    }
  } catch (e) {
    await _replyToPortal(message, error: 'Failed to delete: $e');
  }
}

/// Retries one History row the portal asked for, like the app's Retry button.
Future<void> _handlePortalRetryTransaction(RemoteMessage message) async {
  final id = int.tryParse(message.data['id']?.toString() ?? '');
  if (id == null) {
    await _replyToPortal(message, error: 'Missing transaction id');
    return;
  }
  try {
    final result = await TransactionController().manuallyRetryTransaction(id);
    await _replyToPortal(message, data: {'id': id, 'result': result.name});
  } catch (e) {
    await _replyToPortal(message, error: 'Failed to retry: $e');
  }
}

Future<void> _handleGenericDataRequest(RemoteMessage message) async {
  String? callbackUrl = '/api/fcm/receive-data'; // Default callback endpoint
  String? requestId = message.data['requestId'];

  // Get battery level
  int? batteryLevel;
  try {
    Battery battery = Battery();
    batteryLevel = await battery.batteryLevel;
  } catch (e) {
    if (kDebugMode) print('Failed to get battery level: $e');
  }

  // Get SIM cards and airtime balances
  List<Map<String, dynamic>> sims = [];
  try {
    // Use sim_data to get sim metadata
    final simData = await Telephony.instance.getSubscriptionList();
    for (var card in simData) {
      int? subId = card.subscriptionId;
      String displayName = card.displayName ?? card.carrierName ?? '';
      int balance = 0;
      int number = 0;

      try {
        if (subId != null) {
          balance =
              await PhoneService().getAirtimeBalance(subscriptionId: subId);
          number = extract9DigitNumber(
              (await PhoneService().makeMyRequest("*100*4*1#", subId)).first ??
                  "");
        }
      } catch (e) {
        if (kDebugMode) print('Failed to get balance for sim $subId: $e');
      }
      sims.add({
        'subscriptionId': subId,
        'displayName': displayName,
        'slotIndex': card.simSlotIndex,
        'carrierName': card.carrierName,
        'balance': balance,
        'number': number,
      });
    }
  } catch (e) {
    if (kDebugMode) print('Failed to get SIM data or balances: $e');
  }

  final payload = {
    'type': 'GENERIC_DATA_RESPONSE',
    'requestId': requestId,
    'data': {
      'batteryLevel': batteryLevel,
      'sims': sims,
      'transactonsSinceMidnight': await SQLiteService().getCount('transactions',
          appendQuery: 'where timestamp > ?',
          args: [
            DateTime.now().subtract(Duration(days: 1)).millisecondsSinceEpoch
          ]),
    },
    'messageId': message.messageId
  };

  await BackendService().post(callbackUrl, body: payload);
}

@pragma('vm:entry-point')
void _onDidReceiveNotificationResponse(NotificationResponse response) {
  if (response.payload != null) {
    // Determine context safely
    _handleNotificationPayload(response.payload!);
  }
}

void _handleNotificationPayload(String payload) {
  try {
    final data = jsonDecode(payload);
    if (data['type'] == 'pairing_request') {
      // Small delay to ensure navigator is mounted if coming from cold start
      Future.delayed(const Duration(milliseconds: 500), () {
        navigatorKey.currentState?.push(
          CupertinoPageRoute(
            builder: (context) => const PairedDevices(),
          ),
        );
      });
    }
  } catch (e) {
    if (kDebugMode) {
      print('Error parsing notification payload: $e');
    }
  }
}

Future<bool> subscribedToOnline(String tier) async {
  String paidTier = (await Payment.getHighestTierPayment()).type;

  // "Online" or "Online +"
  return paidTier.contains(tier);
}

class FirebaseMessagingService {
  final _firebaseMessaging = FirebaseMessaging.instance;

  // Initialize Notification Settings
  Future<void> initNotifications() async {
    // Request permission from user (will prompt on iOS)
    NotificationSettings settings = await _firebaseMessaging.requestPermission(
      alert: true,
      announcement: false,
      badge: true,
      carPlay: false,
      criticalAlert: false,
      provisional: false,
      sound: true,
    );

    if (kDebugMode) {
      print('User granted permission: ${settings.authorizationStatus}');
    }

    // Get the token for this device
    await _firebaseMessaging.getToken();

    // Initialize Local Notifications
    final FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin =
        FlutterLocalNotificationsPlugin();

    const AndroidInitializationSettings initializationSettingsAndroid =
        AndroidInitializationSettings('@mipmap/launcher_icon');

    const InitializationSettings initializationSettings =
        InitializationSettings(android: initializationSettingsAndroid);

    // Initialise the plugin. app_icon needs to be a added as a drawable resource to the Android head project
    await flutterLocalNotificationsPlugin.initialize(
      initializationSettings,
      onDidReceiveNotificationResponse: _onDidReceiveNotificationResponse,
    );

    // Check if the app was launched by a notification
    final NotificationAppLaunchDetails? notificationAppLaunchDetails =
        await flutterLocalNotificationsPlugin
            .getNotificationAppLaunchDetails(); // Corrected method name check if needed

    // Note: getNotificationAppLaunchDetails helps for local notifications.
    // For FCM remote notifications that launch the app, getInitialMessage handles it.

    if (notificationAppLaunchDetails?.didNotificationLaunchApp ?? false) {
      if (notificationAppLaunchDetails!.notificationResponse?.payload != null) {
        _handleNotificationPayload(
            notificationAppLaunchDetails.notificationResponse!.payload!);
      }
    }

    // Subscribe to a general topic so we can message all users easily
    // Don't await this so it doesn't block app initialization if network is slow/unavailable
    _firebaseMessaging.subscribeToTopic('general').then((_) {
      if (kDebugMode) {
        print('Subscribed to topic: general');
      }
    }).catchError((e) {
      if (kDebugMode) {
        print('Failed to subscribe to topic: $e');
      }
    });

    // Initialize background settings
    FirebaseMessaging.onBackgroundMessage(_firebaseMessagingBackgroundHandler);

    // Handle initial message (terminated state)
    _firebaseMessaging.getInitialMessage().then((RemoteMessage? message) {
      if (message != null) {
        if (isForwardedSmsNotification(message)) {
          handleRemoteMessage(message);
          return;
        }
        if (message.data['type'] == 'pairing_request') {
          // Provide delayed navigation to ensure context is ready
          Future.delayed(const Duration(milliseconds: 500), () {
            navigatorKey.currentState?.push(
              CupertinoPageRoute(
                builder: (context) => const PairedDevices(),
              ),
            );
          });
        }
      }
    });

    // Handle background message tap (app running in background)
    FirebaseMessaging.onMessageOpenedApp.listen((RemoteMessage message) {
      if (isForwardedSmsNotification(message)) {
        handleRemoteMessage(message);
        return;
      }
      if (message.data['type'] == 'pairing_request') {
        navigatorKey.currentState?.push(
          CupertinoPageRoute(
            builder: (context) => const PairedDevices(),
          ),
        );
      }
    });

    // Handle foreground messages
    FirebaseMessaging.onMessage.listen((RemoteMessage message) {
      if (kDebugMode) {
        print('Got a message whilst in the foreground!');
      }

      handleRemoteMessage(message);

      if (message.notification != null) {
        if (kDebugMode) {
          print(
              'Message also contained a notification: ${message.notification}');
        }
        // You could show a local notification here using flutter_local_notifications
      }
    });
  }
}

bool isForwardedSmsNotification(RemoteMessage message) {
  final type = message.data['type']?.toString().toLowerCase();
  return type == 'forwarded_sms' ||
      (type == null &&
          (message.data['title'] ?? message.notification?.title) ==
              'BSAT Online Forwarding');
}
