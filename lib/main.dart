// import 'dart:ui';

import 'package:bsat/components/auto_hide_fab.dart';
import 'package:bsat/firebase_options.dart';
import 'package:bsat/controllers/transaction_controller.dart';
import 'package:bsat/screens/home/home.dart';
import 'package:bsat/screens/messaging/whatsapp.dart';
import 'package:bsat/screens/onboarding/main_page.dart';
import 'package:bsat/services/firebase_messaging_service.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart';
import 'package:provider/provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:bsat/utils/logger.dart';

import 'components/app_alert_pulse.dart';
import 'providers/theme_provider.dart';
import 'screens/settings/kill_switch.dart';
import 'services/admin_management_service.dart';
import 'services/lan/lan_forwarding_bootstrap.dart';
import 'services/whatsapp_bot/whatsapp_bot_service.dart';

final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // As early as before: the background service's WhatsApp replies need it.
  whatsappService.registerAsOwner();
  await _startServices();
  _startUi();
}

/// Started by Android without BSAT's screen (phone restarted, the process
/// restarted after Android killed it, or an SMS or FCM message started it)
/// while this phone has a LAN pairing; see MainEngine.kt. Runs the services,
/// LAN forwarding included, so paired phones reach this one without BSAT
/// being opened. The screens start when BSAT's screen attaches.
@pragma('vm:entry-point')
Future<void> lanHeadlessMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  const engine = MethodChannel('com.bsat.app/main_engine');
  engine.setMethodCallHandler((call) async {
    if (call.method == 'startUi') _startUi();
  });
  await _startServices();
  try {
    if (await engine.invokeMethod<bool>('headlessReady') ?? false) _startUi();
  } on MissingPluginException {
    // Not started by MainEngine (no native side): nothing waits for the UI.
  }
}

/// Everything BSAT runs in this isolate apart from its screens.
Future<void> _startServices() async {
  WidgetsFlutterBinding.ensureInitialized();
  // BsatLogger.captureLogs();

  // BsatLogger.runZonedWithLogs(() async {
  await BsatLogger.initFileLogging();

  var databasesPath = await getDatabasesPath();
  String path = join(databasesPath, 'bsat_app.db');

  SQLiteService sqLiteService = SQLiteService();

  await openDatabase(
    path,
    version: 1,
    onCreate: sqLiteService.onCreate,
  );

  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);

  // Construct once at startup so persisted forwarding delivery retries are
  // recovered even when no transaction screen has been opened yet.
  TransactionController();

  // LAN forwarding (opt-in per destination) is owned by this isolate. It
  // does nothing until a device is paired. Not awaited: startup never waits
  // for the network.
  startLanForwardingInMainIsolate();

  // WhatsApp sales bot (Tools → WhatsApp Bot): answers the WhatsApp messages
  // its notification listener reads. Idle while the bot is off.
  WhatsappBotService.instance.start();

  // Firebase crashlytics is already partly integrated via captureLogs, but we can keep these
  // or let logger.dart handle it if we want to forward it there instead.
  // We'll leave them as is for now.
  // Debug runs report assert-only framework checks (e.g. "Zone mismatch")
  // that cannot happen in release; keep them out of the production dashboard.
  await FirebaseCrashlytics.instance
      .setCrashlyticsCollectionEnabled(!kDebugMode);

  FlutterError.onError = FirebaseCrashlytics.instance.recordFlutterFatalError;

  PlatformDispatcher.instance.onError = (error, stack) {
    FirebaseCrashlytics.instance.recordError(error, stack, fatal: true);
    return true;
  };
}

bool _uiStarted = false;

/// BSAT's screens, and what needs them: started once, with the screen.
void _startUi() {
  if (_uiStarted) return;
  _uiStarted = true;

  // WhatsApp Web runs in this isolate only; the background service sends
  // its WhatsApp replies through it (one session per account).
  whatsappService.registerAsOwner();

  // Initialize Firebase Messaging (Don't await to prevent blocking startup).
  // It asks for the notification permission, which needs the screen.
  FirebaseMessagingService().initNotifications();

  runApp(
    ChangeNotifierProvider(
      create: (_) => ThemeProvider(),
      child: MyApp(),
    ),
  );
  // });
}

class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> {
  KillswitchConfig? _config;
  bool _skippedKillswitch = false;

  @override
  void initState() {
    super.initState();
    _checkKillswitch();
  }

  Future<void> _checkKillswitch() async {
    setState(() => _config = null); // Shows loading spinner
    // Always fresh at app start; the dashboard then checks every 15 min.
    final config = await AdminManagementService.evaluateKillswitch(force: true);
    if (!mounted) return;
    setState(() => _config = config);
  }

  Widget _getAppRoot() {
    // 1. Loading State
    if (_config == null) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      );
    }

    // 2. Killswitch Enforcements (If not skipped)
    if (!_skippedKillswitch) {
      switch (_config!.enforcement) {
        case KillswitchEnforcement.hardKill:
          return KillswitchScreen(config: _config!, isDismissible: false);

        case KillswitchEnforcement.softKill:
          return KillswitchScreen(
            config: _config!,
            isDismissible: true,
            onSkip: () => setState(() => _skippedKillswitch = true),
          );

        case KillswitchEnforcement.offlineLockout:
          return KillswitchScreen(
            config: _config!,
            isDismissible: false,
            onRetry: _checkKillswitch,
          );

        case KillswitchEnforcement.safe:
          break; // App is safe, proceed to main flow
      }
    }

    // 3. Normal App Flow (Original FutureBuilder logic)
    return FutureBuilder<bool?>(
      future: SharedPreferencesService().getRunningStatus(),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Scaffold(
              body: Center(child: CircularProgressIndicator()));
        } else if (snapshot.hasError) {
          return const Scaffold(body: Center(child: Text('Error loading app')));
        } else {
          bool? isRunning = snapshot.data;
          return isRunning ?? false ? const HomePage() : const OnboardingPage();
        }
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<ThemeProvider>(
      builder: (context, themeProvider, child) {
        return MaterialApp(
          navigatorKey: navigatorKey,
          title: 'BSAT',
          theme: themeProvider.currentTheme,
          // Paints the page colour behind every screen, so pages that keep
          // clear of the status bar do not leave a black strip there.
          builder: (context, child) => AnnotatedRegion<SystemUiOverlayStyle>(
            // Pages without an AppBar get the same system-bar style as pages
            // with one, instead of inheriting whatever the last page set.
            value: Theme.of(context).appBarTheme.systemOverlayStyle ??
                SystemUiOverlayStyle.light,
            child: ColoredBox(
              color: Theme.of(context).scaffoldBackgroundColor,
              // Every screen, dialog and bottom sheet keeps clear of the
              // phone's navigation keys (and gesture bar): nothing is drawn
              // behind them. The status bar is left to each page's AppBar.
              child: SafeArea(
                top: false,
                // Scrolling down hides the + buttons of long lists
                // (AutoHideFab), so they never cover the last items.
                child: FabScrollScope(
                  // A ringing app alert shows over every screen.
                  child: AppAlertPulseHost(child: child ?? const SizedBox()),
                ),
              ),
            ),
          ),
          home:
              _getAppRoot(), // Routes intelligently based on killswitch & auth
        );
      },
    );
  }
}
