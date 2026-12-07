import 'package:bsat/components/dialogs/confirm_delete_dialog.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../utils/constants.dart';
import '../tool_button.dart';

class _CategoryOption {
  /// The status written to the transaction.
  final String status;
  final String label;

  /// Shown in the confirmation: "Change category to [confirmName]?".
  final String confirmName;
  final IconData icon;
  final Color iconColor;
  final Color accentColor;

  const _CategoryOption(
    this.status,
    this.label,
    this.confirmName,
    this.icon,
    this.iconColor,
    this.accentColor,
  );
}

/// One option per History category, in History's order. Each status here
/// is listed under the category with the same label.
const _options = <_CategoryOption>[
  _CategoryOption(
    TransactionStatuses.doneConfirmed,
    'Successful(confirmed)',
    'Successful (confirmed)',
    CupertinoIcons.checkmark_seal_fill,
    kPrimaryColor,
    kPrimaryColor,
  ),
  _CategoryOption(
    TransactionStatuses.advancedUssd,
    'Advanced',
    'Advanced',
    CupertinoIcons.phone_circle_fill,
    kPrimaryColor,
    kPrimaryColor,
  ),
  _CategoryOption(
    TransactionStatuses.done,
    'Successful(pending)',
    'Successful (pending)',
    CupertinoIcons.checkmark,
    kWarningColor,
    kPrimaryColor,
  ),
  _CategoryOption(
    TransactionStatuses.forwarded,
    'Forwarded',
    'Forwarded',
    CupertinoIcons.arrow_up_right,
    Colors.white,
    Colors.white,
  ),
  _CategoryOption(
    TransactionStatuses.forwardedPending,
    'Forwarded (Pending)',
    'Forwarded (Pending)',
    CupertinoIcons.arrow_up_right,
    kWarningColor,
    kWarningColor,
  ),
  _CategoryOption(
    TransactionStatuses.forwardedConfirmed,
    'Forwarded (Successful)',
    'Forwarded (Successful)',
    CupertinoIcons.arrow_up_right,
    kPrimaryColor,
    kPrimaryColor,
  ),
  _CategoryOption(
    TransactionStatuses.hasOkoa,
    'Has Okoa',
    'Has Okoa',
    Icons.sailing_rounded,
    kDullColor,
    Colors.white,
  ),
  _CategoryOption(
    TransactionStatuses.unavailableOffer,
    'Unavailable',
    'Unavailable offer',
    CupertinoIcons.exclamationmark_triangle,
    Colors.white,
    Colors.white,
  ),
  _CategoryOption(
    TransactionStatuses.secondAttempt,
    'Second Attempt',
    'Failed (second attempt)',
    CupertinoIcons.repeat,
    kWarningColor,
    kWarningColor,
  ),
  _CategoryOption(
    TransactionStatuses.pataMore,
    'Pata More',
    'Pata More',
    CupertinoIcons.plus_circle,
    kPrimaryColor,
    kPrimaryColor,
  ),
  _CategoryOption(
    TransactionStatuses.pataTwice,
    'Pata Twice',
    'Pata Twice (no commission)',
    Icons.repeat_on_rounded,
    kIndigoColor,
    kIndigoColor,
  ),
  _CategoryOption(
    TransactionStatuses.paused,
    'Paused',
    'Paused',
    CupertinoIcons.pause_circle_fill,
    kWarningColor,
    kWarningColor,
  ),
  _CategoryOption(
    TransactionStatuses.offerChanged,
    'Offer Changed',
    'Offer Changed',
    CupertinoIcons.arrow_2_squarepath,
    kWarningColor,
    kWarningColor,
  ),
  _CategoryOption(
    TransactionStatuses.blacklisted,
    'Blacklisted',
    'Blacklisted',
    Icons.person_off_outlined,
    kWarningColor,
    kErrorColor,
  ),
  _CategoryOption(
    TransactionStatuses.error,
    'Error',
    'Error',
    CupertinoIcons.xmark,
    kErrorColor,
    kErrorColor,
  ),
  _CategoryOption(
    TransactionStatuses.masked,
    'Masked',
    'Masked',
    CupertinoIcons.eye_slash,
    kIndigoColor,
    kIndigoColor,
  ),
];

Future<String?> showChangeCategoryDialog(BuildContext context,
    {int transactionCount = 1}) {
  return showDialog<String>(
    barrierDismissible: false,
    context: context,
    builder: (BuildContext context) {
      return AlertDialog(
        title: const Text('Change Category'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                  'Change the category of $transactionCount transaction(s) to:'),
              const SizedBox(height: kPagePadding / 2),
              Wrap(
                spacing: 10,
                runSpacing: 5,
                children: [
                  for (final option in _options)
                    toolButton(
                      () async {
                        if ((await showConfirmDeleteDialog(context,
                                message:
                                    'Change category to ${option.confirmName}?')) ??
                            false) {
                          if (!context.mounted) return;
                          Navigator.of(context).pop(option.status);
                        }
                      },
                      Icon(option.icon, color: option.iconColor, size: 14),
                      option.label,
                      context,
                      withBorder: true,
                      textSize: 12,
                      accentColor: option.accentColor,
                    ),
                ],
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
        ],
      );
    },
  );
}
