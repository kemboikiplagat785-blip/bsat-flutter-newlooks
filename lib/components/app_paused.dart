import 'package:bsat/screens/settings/settings.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/ui.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

Widget appPausedButton(BuildContext context,
    {String? text, Function()? onTap}) {
  return Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: NoticeBanner(
      text: text ?? 'Some features paused. Resume?',
      color: kWarningColor,
      icon: CupertinoIcons.pause_circle_fill,
      onTap: onTap ??
          () => Navigator.of(context).push(appRoute(const SettingsPage())),
    ),
  );
}
