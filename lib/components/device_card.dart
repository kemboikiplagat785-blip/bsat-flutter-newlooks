import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/ui.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

Widget deviceCard({
  required BuildContext context,
  required String deviceName,
  String? deviceDetails,
  String? androidVersion,
  String? model,
  int? batteryLevel,
  required IconData iconData,
  Widget? trailing,
  Widget? delete,
  Widget? footer,
}) {
  return Container(
    padding: const EdgeInsets.all(16),
    decoration: surfaceDecoration(context),
    child: Column(
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Expanded, so a long device name wraps instead of overflowing.
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  IconBadge(icon: iconData, color: kPrimaryColor, size: 46),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          deviceName,
                          style: const TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 15.5,
                          ),
                        ),
                        if (deviceDetails != null)
                          Text(
                            deviceDetails,
                            style: TextStyle(
                                // fontSize: 14.0,
                                ),
                          ),
                        if (model != null)
                          Text(
                            "Model: $model",
                            style: TextStyle(
                              fontSize: 12.0,
                            ),
                          ),
                        if (androidVersion != null)
                          Text(
                            "Android: $androidVersion",
                            style: TextStyle(
                              fontSize: 12.0,
                            ),
                          ),
                        if (batteryLevel != null)
                          Row(
                            children: [
                              Icon(
                                CupertinoIcons.battery_charging,
                                size: 14,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                "$batteryLevel%",
                                style: TextStyle(
                                  fontSize: 12.0,
                                ),
                              ),
                            ],
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            if (trailing != null) ...[
              const SizedBox(width: 8.0),
              trailing,
            ],
          ],
        ),
        if (footer != null) footer,
      ],
    ),
  );
}
