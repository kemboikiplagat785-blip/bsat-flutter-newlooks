import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../utils/constants.dart';
import '../../utils/ui.dart';

Future<void> showSuccessDialog(BuildContext context, {required String text}) {
  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (BuildContext context) {
      return AlertDialog(
        contentPadding: const EdgeInsets.fromLTRB(24, 32, 24, 28),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const IconBadge(
              icon: CupertinoIcons.checkmark_alt,
              color: kPrimaryColor,
              size: 64,
              radius: 32,
            ),
            const SizedBox(height: 20),
            Text(
              text,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.w600,
                color: Theme.of(context).colorScheme.onSurface,
              ),
            ),
          ],
        ),
      );
    },
  );
}
