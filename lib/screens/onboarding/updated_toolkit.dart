import 'package:bsat/screens/onboarding/permissions.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../components/onboarding_shell.dart';
import '../../utils/constants.dart';
import '../../utils/ui.dart';

class UpdatedToolkitPageSplash extends StatefulWidget {
  const UpdatedToolkitPageSplash({super.key});

  @override
  State<UpdatedToolkitPageSplash> createState() =>
      UpdatedToolkitPageSplashState();
}

class UpdatedToolkitPageSplashState extends State<UpdatedToolkitPageSplash> {
  static const _tools = <(IconData, String, Color)>[
    (CupertinoIcons.clock_fill, 'History', kPrimaryColor),
    (CupertinoIcons.chart_bar_alt_fill, 'Business Stats', kIndigoColor),
    (Icons.dialpad_rounded, 'DialPad', kErrorColor),
    (CupertinoIcons.envelope_fill, 'Inbox', kWarningColor),
    (Icons.person_off_rounded, 'Blacklist', kErrorColor),
    (CupertinoIcons.refresh, 'Redial', kPrimaryColor),
    (CupertinoIcons.calendar, 'Automate Task', kIndigoColor),
    (Icons.copy_rounded, 'Copy Number', kPrimaryColor),
    (CupertinoIcons.delete, 'Delete', kErrorColor),
  ];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return OnboardingShell(
      step: 2,
      buttonLabel: 'Next',
      onPressed: () =>
          Navigator.of(context).push(appRoute(const PermissionsPage())),
      child: Column(
        children: [
          Text(
            'Professional suite of tools',
            textAlign: TextAlign.center,
            style: theme.textTheme.titleLarge,
          ),
          const SizedBox(height: 4),
          Text(
            'For Bingwa Agents',
            style: TextStyle(color: theme.hintColor, fontSize: 13.5),
          ),
          const SizedBox(height: 18),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final (icon, label, color) in _tools)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  decoration: surfaceDecoration(context, radius: 14),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(icon, size: 16, color: readableOn(context, color)),
                      const SizedBox(width: 7),
                      Text(
                        label,
                        style: const TextStyle(
                            fontSize: 13, fontWeight: FontWeight.w600),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
