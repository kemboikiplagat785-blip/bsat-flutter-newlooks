import 'package:another_telephony/telephony.dart';
import 'package:flutter/material.dart';

import '../../utils/ui.dart';

Future<SubscriptionInfo?> chooseSim(
  BuildContext context,
  List<SubscriptionInfo> sims, {
  bool isBoth = false,
}) {
  return showDialog<SubscriptionInfo>(
    context: context,
    builder: (BuildContext context) {
      final primary = Theme.of(context).colorScheme.primary;

      Widget option(String label, IconData? icon, VoidCallback onTap) {
        return Material(
          color: tintOf(context, primary),
          borderRadius: BorderRadius.circular(14),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (icon != null) ...[
                    Icon(icon, size: 16, color: primary),
                    const SizedBox(width: 6),
                  ],
                  Flexible(
                    child: Text(
                      label,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: primary,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      }

      return AlertDialog(
        title: const Text("Select a sim card to use"),
        // A Wrap, so two long SIM names (plus "Both") never overflow the row.
        content: Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            ...sims.map(
              (s) => option(
                s.displayName ?? 'SIM',
                Icons.sim_card,
                () => Navigator.pop(context, s),
              ),
            ),
            if (isBoth) option('Both', null, () => Navigator.pop(context)),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text("Cancel"),
          )
        ],
      );
    },
  );
}
