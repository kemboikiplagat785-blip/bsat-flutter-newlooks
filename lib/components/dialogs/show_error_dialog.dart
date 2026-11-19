import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../utils/constants.dart';
import 'ai_explain_dialog.dart';

Future<void> showErrorDialog(
  BuildContext context,
  String title,
  String message,
) {
  return showDialog<void>(
    context: context,
    builder: (BuildContext dialogContext) {
      return AlertDialog(
        title: Text(title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              CupertinoIcons.clear_circled,
              size: 40,
              color: kErrorColor,
            ),
            const SizedBox(height: kPagePadding),
            Text(message),
          ],
        ),
        actions: [
          if (kAiEnabled)
            TextButton.icon(
              onPressed: () {
                Navigator.of(dialogContext).pop();
                if (context.mounted) {
                  showAiExplainDialog(context, title, message);
                }
              },
              icon: const Icon(CupertinoIcons.sparkles, size: 18),
              label: const Text('Explain with AI'),
            ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('OK'),
          ),
        ],
      );
    },
  );
}
