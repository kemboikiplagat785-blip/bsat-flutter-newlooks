import 'package:bsat/screens/foward_sms.dart';
import 'package:bsat/screens/online_management/lan/lan_management.dart';
import 'package:bsat/screens/online_management/online_management.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/ui.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

/// "Use Another Phone": Online, Offline (SMS) and LAN forwarding.
///
/// The page builders exist for tests only; by default each option opens its
/// own management page.
Future<void> showUseAnotherPhoneDialog(
  BuildContext context, {
  @visibleForTesting WidgetBuilder? onlinePageBuilder,
  @visibleForTesting WidgetBuilder? offlinePageBuilder,
  @visibleForTesting WidgetBuilder? lanPageBuilder,
}) {
  return showDialog<void>(
    context: context,
    barrierDismissible: false, // User must tap button!
    builder: (BuildContext context) {
      Widget option({
        required String title,
        required String subtitle,
        required IconData icon,
        required Color color,
        required WidgetBuilder pageBuilder,
      }) {
        return AppCard(
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          radius: 16,
          onTap: () {
            Navigator.of(context).pop();
            Navigator.of(context).push(appRoute(Builder(builder: pageBuilder)));
          },
          child: Row(
            children: [
              IconBadge(icon: icon, color: color, size: 42),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w700,
                        color: Theme.of(context).colorScheme.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(subtitle, style: const TextStyle(fontSize: 12.5)),
                  ],
                ),
              ),
              Icon(
                CupertinoIcons.chevron_right,
                size: 15,
                color: Theme.of(context).hintColor.withValues(alpha: 0.5),
              ),
            ],
          ),
        );
      }

      return AlertDialog(
        title: const Text('Use Another Phone'),
        contentPadding: const EdgeInsets.fromLTRB(18, 18, 18, 0),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            option(
              title: "Online",
              subtitle: "Extra costs apply",
              icon: CupertinoIcons.globe,
              color: kIndigoColor,
              pageBuilder: (context) =>
                  onlinePageBuilder?.call(context) ??
                  const OnlineManagementScreen(),
            ),
            option(
              title: "Offline (sms)",
              subtitle: "Carrier costs apply",
              icon: CupertinoIcons.chat_bubble_text_fill,
              color: kWarningColor,
              pageBuilder: (context) =>
                  offlinePageBuilder?.call(context) ?? const ForwardSmsPage(),
            ),
            option(
              title: "LAN",
              subtitle: "Same Wi-Fi or hotspot, no account",
              icon: CupertinoIcons.wifi,
              color: kPrimaryColor,
              pageBuilder: (context) =>
                  lanPageBuilder?.call(context) ?? const LanManagementScreen(),
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(
            child: const Text('Cancel'),
            onPressed: () {
              Navigator.of(context).pop();
            },
          ),
        ],
      );
    },
  );
}
