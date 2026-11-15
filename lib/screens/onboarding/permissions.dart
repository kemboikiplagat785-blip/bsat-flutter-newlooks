import 'package:bsat/utils/permission_request.dart';
import 'package:another_telephony/telephony.dart';
import 'package:bsat/services/background_service.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../components/onboarding_shell.dart';
import '../../utils/constants.dart';
import '../../utils/ui.dart';
import './choose_cards.dart';

class PermissionsPage extends StatefulWidget {
  const PermissionsPage({super.key});

  @override
  State<PermissionsPage> createState() => _PermissionsPageState();
}

class _PermissionsPageState extends State<PermissionsPage> {
  final telephony = Telephony.instance;

  final _sharedPreferencesService = SharedPreferencesService();

  bool _busy = false;

  Future<bool> _requestPhoneAndSmsPermissions() async {
    try {
      return await telephony.requestPhoneAndSmsPermissions ?? false;
    } catch (e) {
      // The permission plugin throws instead of resolving to false when the
      // user denies the SMS/phone permission dialog. Treat that the same as
      // a denial rather than letting it crash the app.
      debugPrint("SMS/phone permission request failed: $e");
      return false;
    }
  }

  Future<void> askForDefaultSms() async {
    bool isRequestGranted = await _requestPhoneAndSmsPermissions();

    if (isRequestGranted) {
      debugPrint("App is now the default SMS app!");
    } else {
      debugPrint("User denied the request.");
    }
  }

  Future<void> checkAndProceed(BuildContext context) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await Permission.notification.requestSafely();
      final granted = (await _requestPhoneAndSmsPermissions()) &&
          (await Permission.notification.isGranted);
      if (!context.mounted) return;

      if (!granted) {
        // Say why nothing happened, and offer the way out when Android will
        // no longer show its own prompt.
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: const Text(
                  'SMS, Phone and Notifications permissions are all needed to continue.'),
              action: SnackBarAction(
                label: 'Settings',
                onPressed: openAppSettings,
              ),
            ),
          );
        return;
      }

      await askForDefaultSms();
      initializeBackgroundService();

      _sharedPreferencesService.setRunningStatus(true);
      if (!context.mounted) return;
      Navigator.of(context).push(appRoute(const ChooseCardPage()));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return OnboardingShell(
      step: 3,
      buttonLabel: 'Grant Permissions',
      busy: _busy,
      onPressed: () => checkAndProceed(context),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'The following permissions are required for the app to work. Please enable them.',
            style: TextStyle(
              fontSize: 13.5,
              height: 1.4,
              color: Theme.of(context).hintColor,
            ),
          ),
          const SizedBox(height: 10),
          const OnboardingFeature(
            icon: CupertinoIcons.captions_bubble_fill,
            color: kPrimaryColor,
            title: 'SMS',
            text: 'To automate reading incoming Bingwa requests.',
          ),
          const OnboardingFeature(
            icon: CupertinoIcons.phone_fill_arrow_up_right,
            color: kIndigoColor,
            title: 'Phone',
            text: 'To automatically recommend Bingwa requests.',
          ),
          const OnboardingFeature(
            icon: CupertinoIcons.bell_fill,
            color: kWarningColor,
            title: 'Notifications',
            text: 'To keep the app active in the background.',
          ),
        ],
      ),
    );
  }
}
