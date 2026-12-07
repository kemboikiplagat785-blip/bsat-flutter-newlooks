import 'package:bsat/utils/permission_request.dart';
import 'dart:async';

import 'package:bsat/controllers/transaction_controller.dart';
import 'package:bsat/services/app_alerts/app_alert_service.dart';
import 'package:bsat/services/background_service.dart';
import 'package:bsat/services/payments.dart';
import 'package:bsat/services/phone_service.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/date_ops.dart';
import 'package:bsat/utils/transaction_categories.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../../../services/cpu_wake_lock.dart';

import '../../../services/admin_management_service.dart';
import '../../../services/update_service.dart';

class DashboardViewModel extends ChangeNotifier {
  final _sqliteService = SQLiteService();
  final _phoneService = PhoneService();
  final _sharedPreferencesService = SharedPreferencesService();

  Timer? _reloadTimer;

  bool isLightMode = true;

  // UI state
  bool showToolsSection = true;
  bool verboseMode = true;
  bool hideBalance = true;
  bool hideCommission = true;

  // Flags and metadata
  String userName = 'Bingwa';
  bool hasActiveSubscription = true;
  bool autoRetry = true;
  bool offersMightHaveChanged = false;

  /// When BSAT was paused on this phone; null while it runs.
  DateTime? bsatPausedAt;
  bool bsatPaused = false;

  // Financials
  String airtimeBalance = '...';
  double estimatedCommission = 0.0;

  // Counts
  int transactionToday = 0;
  int successfulCount = 0;
  int successfulConfirmedCount = 0;
  int errorCount = 0;
  int failedCount = 0;
  int timedOutCount = 0;
  int forwardedPendingCount = 0;
  int forwardedCount = 0;
  int forwardedConfirmedCount = 0;
  int unavailableCount = 0;
  int pausedCount = 0;
  int advancedCount = 0;
  int okoaCount = 0;
  int offerChangedCount = 0;
  int blacklistedCount = 0;
  int maskedCount = 0;
  int pataMoreCount = 0;
  int pataTwiceCount = 0;

  KillswitchConfig? killswitchConfig;

  /// A newer version the user has not looked at yet (Home notice).
  UpdateInfo? pendingUpdate;

  List<Map<String, dynamic>> recentTransactions = [];

  bool _isDisposed = false;

  Future<void> initialize() async {
    // housekeeping
    initializeBackgroundService();
    FlutterBackgroundService().invoke('setAsForeground');
    await keepScreenOn();
    _sqliteService.addColumnIfNotExists(
      'ussdCodes',
      'enabled',
      'INTEGER',
      defaultValue: 1,
    );

    await reload();
    await refreshBalances();

    _reloadTimer = Timer.periodic(const Duration(seconds: 3), (_) => reload());
  }

  void setPrefs() async {
    if (await _sharedPreferencesService.getCanAutoSwitch() == null) {
      await _sharedPreferencesService.setCanAutoSwitch(true);
    }
    if (await _sharedPreferencesService.getUseSignature() == null) {
      await _sharedPreferencesService.setUseSignature(true);
    }
  }

  Future<void> reload() async {
    killswitchConfig = await AdminManagementService.evaluateKillswitch();
    pendingUpdate = await UpdateService.pendingNotice();

    userName = await _sharedPreferencesService.getUserName() ?? 'Bingwa';

    isLightMode = await _sharedPreferencesService.getThemeMode() == 'light';

    // final expiry = await _sharedPreferencesService.getUsableUntil() ?? 0;
    final tokenBal = await _sharedPreferencesService.getDeliveryTokens() ?? 0;
    offersMightHaveChanged =
        await _sharedPreferencesService.getOffersMightHaveChanged() ?? false;
    bsatPaused = await _sharedPreferencesService.isBsatPaused();
    bsatPausedAt = await _sharedPreferencesService.bsatPausedAt();
    // The CPU stays awake with the screen off while BSAT runs.
    await setCpuWakeLock(!bsatPaused);

    autoRetry = (await _sharedPreferencesService.canAutoRetrySms() ?? true) ||
        (await _sharedPreferencesService.canAutoRetryData() ?? false);

    int expiry = (await Payment.getHighestTierPayment()).till;

    hasActiveSubscription =
        (expiry > DateTime.now().millisecondsSinceEpoch) || tokenBal > 0;

    if (DateTime.now().millisecondsSinceEpoch < 1772097346000 &&
        !hasActiveSubscription) {
      // print(
      //     "Subscription expiry: ${DateTime.fromMillisecondsSinceEpoch(expiry)}, hasActiveSubscription: $hasActiveSubscription");

      PaymentOps.start1DayOnlinePlusFreeTrial();
    }

    final today = getNormalDate(DateTime.now());
    // The same categories History counts and lists.
    Future<int> count(TransactionCategory category) => _sqliteService
        .getCount('transactions', appendQuery: 'WHERE ${category.onDate(today)}');

    successfulCount = await count(TransactionCategory.successfulPending);
    successfulConfirmedCount = await count(TransactionCategory.confirmed);
    errorCount = await count(TransactionCategory.error);
    failedCount = await count(TransactionCategory.secondAttempt);

    timedOutCount = await _sqliteService.getCount(
      'transactions',
      appendQuery:
          "WHERE status = '${TransactionStatuses.timedOut}' AND date = '$today'",
    );

    unavailableCount = await count(TransactionCategory.unavailableOffer);
    forwardedCount = await count(TransactionCategory.forwarded);
    forwardedPendingCount = await count(TransactionCategory.forwardedPending);
    forwardedConfirmedCount =
        await count(TransactionCategory.forwardedConfirmed);
    pausedCount = await count(TransactionCategory.paused);
    advancedCount = await count(TransactionCategory.advanced);
    okoaCount = await count(TransactionCategory.okoa);
    offerChangedCount = await count(TransactionCategory.offerChanged);
    blacklistedCount = await count(TransactionCategory.blacklisted);
    maskedCount = await count(TransactionCategory.masked);
    pataMoreCount = await count(TransactionCategory.pataMore);
    pataTwiceCount = await count(TransactionCategory.pataTwice);

    final todays = await _sqliteService.queryDay(
      'transactions',
      getNormalDate(DateTime.now()),
      limit: 1,
    );
    recentTransactions = todays;

    transactionToday = await _sqliteService.getCount(
      'transactions',
      args: [getNormalDate(DateTime.now())],
      appendQuery: 'WHERE date = ?',
    );

    notifyListeners();
  }

  Future<void> refreshBalances() async {
    if (!hideBalance) {
      airtimeBalance = '...';
      // Show the placeholder now, not the previous balance, while USSD runs.
      notifyListeners();
      final bal = await _phoneService.getAirtimeBalance();
      airtimeBalance = bal.toString();
      SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setInt('airtimeBalance', bal);
    }

    if (!hideCommission) {
      estimatedCommission =
          await TransactionController().getThisWeekCommision();
    }
    notifyListeners();
  }

  void toggleHideBalance() {
    hideBalance = !hideBalance;
    refreshBalances();
  }

  void toggleHideCommission() {
    hideCommission = !hideCommission;
    refreshBalances();
  }

  void toggleVerbose() {
    verboseMode = !verboseMode;
    notifyListeners();
  }

  void toggleToolsSection() {
    showToolsSection = !showToolsSection;
    notifyListeners();
  }

  Future<void> acknowledgeOffersChecked() async {
    await _sharedPreferencesService.setOffersMightHaveChanged(false);
    offersMightHaveChanged = false;
    notifyListeners();
  }

  /// Pauses or resumes BSAT on this phone only. Pausing also stops an alarm
  /// that is ringing: nothing should ring while BSAT is off.
  /// Pauses or resumes BSAT. On resume, the payments kept as Paused during
  /// the pause are retried in the background; returns how many (0 on pause).
  Future<int> setBsatPaused(bool paused) async {
    final pausedAt = await _sharedPreferencesService.bsatPausedAt();
    await _sharedPreferencesService.setBsatPaused(paused);
    if (paused) await AppAlertService.instance.dismissActive();
    final retrying = paused
        ? 0
        : await TransactionController()
            .retryBsatPausedTransactions(pausedAt: pausedAt);
    await reload();
    return retrying;
  }

  /// The screen stays on while BSAT is on it. Asked again on every return to
  /// the screen: a new window does not keep an earlier request.
  static Future<void> keepScreenOn() async {
    try {
      await WakelockPlus.enable();
    } catch (_) {
      // No activity yet; MainActivity sets the flag itself.
    }
  }

  Future<void> setAppActive(bool isActive) async {
    if (isActive) await keepScreenOn();
    await _sharedPreferencesService.setAppIsActiveState(isActive);
    // Battery optimisation can stop the service that dials in the background.
    if (isActive) await Permission.ignoreBatteryOptimizations.requestSafely();
  }

  @override
  void dispose() {
    _reloadTimer?.cancel();
    _isDisposed = true;
    super.dispose();
  }

  @override
  void notifyListeners() {
    if (!_isDisposed) {
      super.notifyListeners();
    }
  }
}
