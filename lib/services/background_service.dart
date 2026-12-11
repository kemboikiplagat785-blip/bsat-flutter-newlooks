import 'dart:async';
import 'dart:ui';

// import 'package:bsat/services/skills.dart';
// import 'package:bsat/services/socket_service.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/utils/logger.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:phone_state/phone_state.dart';

import './app_alerts/app_alert_service.dart';
import './bulk_sms_service.dart';
import './incoming_sms_queue.dart';
import './shop_order_service.dart';
import './sms_sevice.dart';
import './mpesa_service.dart';
import './rewards_online.dart';
import './rewards_service.dart';
import './whatsapp_bot/sms_bot_service.dart';
import './unprocessed_sms_retry.dart';
import '../controllers/transaction_controller.dart';

const notificationChannelId = 'meister_foreground';

Future<void> initializeBackgroundService() async {
  final flutterBackgroundService = FlutterBackgroundService();

  initMessagesPlatformState();

  await flutterBackgroundService.configure(
    iosConfiguration: IosConfiguration(),
    androidConfiguration: AndroidConfiguration(
      onStart: onStart,
      isForegroundMode: true,
      foregroundServiceNotificationId: 888,
    ),
  );

  await flutterBackgroundService.startService();
}

class _TransactionControllerService {
  static final _TransactionControllerService _instance =
      _TransactionControllerService._internal();
  late TransactionController transactionController;

  _TransactionControllerService._internal();

  factory _TransactionControllerService() {
    return _instance;
  }
}

// Then update the onStart function:
@pragma('vm:entry-point')
void onStart(ServiceInstance serviceInstance) async {
  DartPluginRegistrant.ensureInitialized();

  final log = BsatLogger(tag: 'BackgroundService');
  const int retryAfter = 20;
  bool isTickRunning = false;
  bool hasRunMidnightBatchUpload = false;
  DateTime? lastUnprocessedSmsCheck;
  StreamSubscription<PhoneState>? phoneStateSubscription;

  // Initialize the singleton
  final transactionService = _TransactionControllerService();
  transactionService.transactionController = TransactionController();
  final transactionController = transactionService.transactionController;

  final SharedPreferencesService sharedPreferencesService =
      SharedPreferencesService();

  DartPluginRegistrant.ensureInitialized();

  if (serviceInstance is AndroidServiceInstance) {
    serviceInstance.on('setAsForeground').listen((event) {
      serviceInstance.setAsForegroundService();
    });

    serviceInstance.on('setAsBackground').listen((event) {
      serviceInstance.setAsBackgroundService();
    });
  }

  serviceInstance.on('stopService').listen((event) async {
    await phoneStateSubscription?.cancel();
    serviceInstance.stopSelf();
  });

  initMessagesPlatformState();

  if (serviceInstance is AndroidServiceInstance) {
    phoneStateSubscription = PhoneState.stream.listen((state) async {
      if (state.status == PhoneStateStatus.CALL_INCOMING) {
        // Check if permission is already granted
        // Note: Permission requests cannot be made from background service (no Activity context)
        // Permission must be requested in the main app when in foreground
        if ((await Permission.phone.status).isGranted) {
          log.info('Incoming call detected; attempting to unmask');
          transactionController.unmaskFromCall(state.number ?? "");
        } else {
          log.warn('Phone permission not granted; skipping call unmask');
        }
      }
    });
  }

  // Rewards on the shop page: a customer's free bundle or friend's code is
  // done within seconds, not on the next round. The server holds each ask
  // until a request comes (up to 20 s); the work waits for the round below
  // to finish, so two USSD jobs never overlap.
  () async {
    while (true) {
      final started = DateTime.now();
      if (serviceInstance is AndroidServiceInstance &&
          await serviceInstance.isForegroundService() &&
          !await sharedPreferencesService.isBsatPaused()) {
        await RewardsOnline().listenOnce(run: (work) async {
          while (isTickRunning) {
            await Future.delayed(const Duration(milliseconds: 300));
          }
          isTickRunning = true;
          try {
            await work();
          } finally {
            isTickRunning = false;
          }
        });
      }
      // Nothing waited (rewards off, an older server, or no network).
      if (DateTime.now().difference(started) < const Duration(seconds: 5)) {
        await Future.delayed(const Duration(seconds: 5));
      }
    }
  }();

  Timer.periodic(Duration(seconds: retryAfter), (timer) async {
    if (isTickRunning) return;
    isTickRunning = true;

    try {
      if (serviceInstance is AndroidServiceInstance) {
        initMessagesPlatformState();

        if (await serviceInstance.isForegroundService()) {
          initMessagesPlatformState();

          // Check for midnight ±50 minutes for client batch upload
          final now = DateTime.now();
          final midnight = DateTime(now.year, now.month, now.day);
          final minutesFromMidnight = now.difference(midnight).inMinutes;

          if ((minutesFromMidnight >= 0 && minutesFromMidnight <= 50) ||
              (minutesFromMidnight >= 1410 && minutesFromMidnight < 1440)) {
            if (!hasRunMidnightBatchUpload) {
              hasRunMidnightBatchUpload = true;
              await transactionController.uploadClientsToBatchServer();
            }
          } else {
            // Reset flag when we're outside the midnight window
            if (minutesFromMidnight > 100 && minutesFromMidnight < 1400) {
              hasRunMidnightBatchUpload = false;
            }
          }

          // Paused on this phone (Home → Pause BSAT): nothing that dials or
          // rings runs by itself. Uploads, shop reports and gifts still run.
          final paused = await sharedPreferencesService.isBsatPaused();

          // check if time between midnight and midnight + retryAfter (seconds)
          if (!paused &&
              DateTime.now().hour == 0 &&
              DateTime.now().minute == 0 &&
              DateTime.now().second <= retryAfter) {
            // Held Bingwa repeat purchases are always sold at midnight (their
            // customer was told so); other Second Attempts only when the
            // setting is on.
            final autoSchedule =
                await sharedPreferencesService.getAutoScheduleFailed() ?? false;
            await transactionController.autoScheduleFailedRecommendations(
              repeatPurchasesOnly: !autoSchedule,
            );
          }

          // Payment SMS saved but not processed yet (a burst, or the app
          // stopped before it got to them). Not waited for.
          IncomingSmsQueue().drain();

          await TransactionController().retryAll(true);

          // Payment SMS still unprocessed after the user's auto-retry delay
          // (20 minutes by default; red in Check transactions); checked once
          // a minute.
          if (!paused &&
              (lastUnprocessedSmsCheck == null ||
                  now.difference(lastUnprocessedSmsCheck!) >=
                      const Duration(minutes: 1))) {
            lastUnprocessedSmsCheck = now;
            try {
              final result = await UnprocessedSmsRetry().runInBackground();
              if (result.sent > 0 || result.failed > 0) {
                log.info('Auto-retried unprocessed SMS: sent ${result.sent}, '
                    'failed ${result.failed}');
              }
            } catch (e) {
              log.warn('Unprocessed SMS auto-retry failed: $e');
            }
          }
          // SMS bot: ends sessions whose time is up, texts purchase results
          // and sends replies still waiting. Nothing while it is off.
          try {
            await SmsBotService().tick();
          } catch (e) {
            log.warn('SMS bot tick failed: $e');
          }
          // Tell online-shop customers whether their bundle was sent.
          try {
            await ShopOrderService().reportPending();
          } catch (e) {
            log.warn('Shop order reporting failed: $e');
          }
          if (!paused) {
            // A failure here must not stop the rewards and alerts below.
            try {
              await transactionController.checkSkipped();
              await transactionController.runScheduled();
            } catch (e) {
              log.warn('Skipped/scheduled check failed: $e');
            }

            // Rewards: points for settled sales and referrals, expiry, and
            // free bundles that are due. Nothing while rewards are off.
            try {
              await RewardsService().tick();
            } catch (e) {
              log.warn('Rewards tick failed: $e');
            }
            // Rewards on the shop page: balances up, customers' requests
            // (free bundle, friend's code) down. Never throws.
            await RewardsOnline().tick();

            // App alerts: accessibility, units, network and airtime checks
            // that are due (Settings → App Alert Notifications). Never throws.
            await AppAlertService.instance.tick();
          }

          // A plan or token pack another paired phone bought for this one.
          await MpesaService().applyGiftsIfDue();

          // Bulk SMS from this line (Tools → Bulk SMS): starts the next due
          // chunk without waiting for it, so the tick is not held up.
          BulkSmsService().tick();

          serviceInstance.setForegroundNotificationInfo(
            title: paused ? 'BSAT Paused' : 'BSAT Active',
            content: paused
                ? 'Payments are kept as Paused. Open BSAT to resume.'
                : 'Working in the background',
          );
        }
      }
    } finally {
      isTickRunning = false;
    }
  });
}
