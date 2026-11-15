import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../utils/constants.dart';
import '../utils/ui.dart';

/// A menu row: icon badge, the destination's name ([subtitle]) and a line
/// describing it ([title]).
Widget buttonDescriptive(
  BuildContext context, {
  required String title,
  required String subtitle,
  required Function() onTap,
  required Icon icon,
}) {
  final theme = Theme.of(context);
  return AppCard(
    onTap: onTap,
    margin: const EdgeInsets.only(
      top: 12,
      left: kPagePadding,
      right: kPagePadding,
    ),
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
    child: Row(
      children: [
        IconBadge.fromIcon(context, icon, size: 46),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                subtitle,
                style: const TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.1,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                title,
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.35,
                  color: theme.hintColor,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        Icon(
          CupertinoIcons.chevron_right,
          size: 16,
          color: theme.hintColor.withValues(alpha: 0.5),
        ),
      ],
    ),
  );
}
