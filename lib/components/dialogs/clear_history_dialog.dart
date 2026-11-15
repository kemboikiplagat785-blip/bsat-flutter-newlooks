import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/ui.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import 'loading_dialog.dart';
import 'success_dialog.dart';

class ClearHistoryDialog extends StatefulWidget {
  const ClearHistoryDialog({super.key});

  @override
  State<ClearHistoryDialog> createState() => _ClearHistoryDialogState();
}

class _ClearHistoryDialogState extends State<ClearHistoryDialog> {
  DateTime startDate = DateTime.now();
  DateTime endDate = DateTime.now();

  Future<void> _pick({required bool isStart}) async {
    final picked = await showDatePicker(
      context: context,
      initialDate: isStart ? startDate : endDate,
      firstDate: DateTime(2020),
      lastDate: DateTime.now(),
    );
    if (picked == null) return;
    setState(() {
      if (isStart) {
        startDate = picked;
        if (endDate.isBefore(startDate)) endDate = startDate;
      } else {
        endDate = picked;
        if (startDate.isAfter(endDate)) startDate = endDate;
      }
    });
  }

  Future<void> _clear() async {
    final navigator = Navigator.of(context);
    showLoadingDialog(context);
    // Both days are inclusive: from the first moment of the start day to the
    // last moment of the end day. (Comparing the raw picked dates cleared
    // nothing when both were the same day.)
    final from = DateTime(startDate.year, startDate.month, startDate.day);
    final to = DateTime(endDate.year, endDate.month, endDate.day)
        .add(const Duration(days: 1));
    await SQLiteService().deleteTransactionsWhere(
      'timeStamp >= ? AND timeStamp < ?',
      [from.millisecondsSinceEpoch, to.millisecondsSinceEpoch],
    );
    navigator.pop(); // loading
    final pageContext = navigator.overlay!.context;
    navigator.pop(); // this dialog
    if (pageContext.mounted) {
      showSuccessDialog(pageContext, text: 'History cleared successfully');
    }
  }

  Widget _dateField(String label, DateTime date, VoidCallback onTap) {
    return Expanded(
      child: AppCard(
        onTap: onTap,
        radius: 14,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              style:
                  TextStyle(fontSize: 12, color: Theme.of(context).hintColor),
            ),
            const SizedBox(height: 2),
            Row(
              children: [
                Icon(CupertinoIcons.calendar,
                    size: 15, color: Theme.of(context).colorScheme.primary),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    "${date.day}/${date.month}/${date.year}",
                    style: TextStyle(
                      fontWeight: FontWeight.w700,
                      color: Theme.of(context).colorScheme.onSurface,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Clear history'),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text(
              'Transactions between these dates (inclusive) are deleted for good.'),
          const SizedBox(height: 16),
          Row(
            children: [
              _dateField('From', startDate, () => _pick(isStart: true)),
              const SizedBox(width: 10),
              _dateField('To', endDate, () => _pick(isStart: false)),
            ],
          )
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          style: TextButton.styleFrom(
              foregroundColor: Theme.of(context).hintColor),
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          onPressed: _clear,
          style: ElevatedButton.styleFrom(
            backgroundColor: kErrorColor,
            foregroundColor: Colors.white,
          ),
          child: const Text('Clear History'),
        ),
      ],
    );
  }
}
