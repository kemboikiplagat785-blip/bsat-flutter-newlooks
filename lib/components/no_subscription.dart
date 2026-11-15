import 'package:bsat/screens/settings/subscription.dart';
import 'package:bsat/utils/ui.dart';
import 'package:flutter/material.dart';

Widget noBalanceButton(BuildContext context) {
  return Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: NoticeBanner(
      text: 'Subscription expired. Click to renew',
      onTap: () =>
          Navigator.of(context).push(appRoute(const SubscriptionPage())),
    ),
  );
}
