import 'package:bsat/controllers/transaction_controller.dart';
import 'package:bsat/screens/black_screen.dart';
import 'package:bsat/screens/home/home.dart';
import 'package:bsat/screens/online_management/online_management.dart';
import 'package:bsat/screens/settings/about.dart';
import 'package:bsat/screens/settings/settings.dart';
import 'package:bsat/screens/settings/subscription.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../components/button_descriptive.dart';
import '../../components/header.dart';
import '../../components/section_header.dart';
import '../../utils/constants.dart';
import '../../utils/ui.dart';

/// The agent's account and the app itself: subscription, preferences, online
/// account, and information about BSAT.
class HomeSettingsPage extends StatefulWidget {
  const HomeSettingsPage({super.key});

  @override
  State<HomeSettingsPage> createState() => _HomeSettingsPageState();
}

class _HomeSettingsPageState extends State<HomeSettingsPage> {
  String appVersion = '';

  @override
  void initState() {
    super.initState();
    getAppVersion().then((value) {
      if (!mounted) return;
      setState(() {
        appVersion = value;
      });
    });
  }

  void _open(Widget page) => Navigator.of(context).push(appRoute(page));

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: SingleChildScrollView(
          child: Column(
            children: [
              header(context, "Settings", hideBack: true),
              const SizedBox(height: 8),
              sectionHeader('Account'),
              buttonDescriptive(
                context,
                title: 'Renew or manage your subscription',
                subtitle: 'Subscription',
                onTap: () => _open(const SubscriptionPage()),
                icon: const Icon(CupertinoIcons.creditcard_fill,
                    color: kPrimaryColor),
              ),
              buttonDescriptive(
                context,
                title: 'Your selling link, paired devices and remote control',
                subtitle: 'Online management',
                onTap: () => _open(const OnlineManagementScreen()),
                icon: const Icon(CupertinoIcons.globe, color: kIndigoColor),
              ),
              const SizedBox(height: 28),
              sectionHeader('App'),
              buttonDescriptive(
                context,
                title:
                    'Manage your account details, preferences, and security settings',
                subtitle: 'Settings',
                onTap: () => _open(const SettingsPage()),
                icon: const Icon(CupertinoIcons.gear_alt_fill,
                    color: kWarningColor),
              ),
              buttonDescriptive(
                context,
                title:
                    'Reduce power consumption when running advanced requests',
                subtitle: 'Black Screen',
                onTap: () => openBlackScreen(context),
                icon: Icon(CupertinoIcons.moon_fill,
                    color: Theme.of(context).colorScheme.secondary),
              ),
              buttonDescriptive(
                context,
                title: 'The project, support contacts and legal',
                subtitle: 'About BSAT',
                onTap: () => _open(const AboutPage()),
                icon: const Icon(CupertinoIcons.info_circle_fill,
                    color: kIndigoColor),
              ),
              if (kDebugMode)
                buttonDescriptive(
                  context,
                  title: 'Debug builds only: process skipped payment SMS now',
                  subtitle: 'Test',
                  onTap: () => TransactionController().checkSkipped(),
                  icon: const Icon(CupertinoIcons.hammer_fill,
                      color: kErrorColor),
                ),
              if (appVersion.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 28),
                  child: Text(
                    'BSAT $appVersion',
                    style: TextStyle(
                      fontSize: 12.5,
                      color: Theme.of(context).hintColor,
                    ),
                  ),
                ),
              const SizedBox(height: kHomeNavClearance),
            ],
          ),
        ),
      ),
    );
  }
}
