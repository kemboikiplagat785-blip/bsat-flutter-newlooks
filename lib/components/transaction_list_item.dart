import 'package:bsat/controllers/transaction_controller.dart';
import 'package:bsat/screens/transactions/single_transacton.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/forwarding_display.dart';
import 'package:bsat/utils/ui.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// The icon and colour that summarise a transaction's status at a glance.
({IconData icon, Color color}) transactionStatusLook(String status) {
  switch (status) {
    case TransactionStatuses.error:
    case TransactionStatuses.alternativeFailed:
      return (icon: CupertinoIcons.xmark, color: kErrorColor);
    case TransactionStatuses.blacklisted:
      return (icon: Icons.person_off_rounded, color: kErrorColor);
    case TransactionStatuses.masked:
      return (icon: Icons.masks, color: kErrorColor);
    case TransactionStatuses.doneConfirmed:
      return (icon: CupertinoIcons.checkmark_seal_fill, color: kPrimaryColor);
    case TransactionStatuses.secondAttempt:
      return (icon: CupertinoIcons.arrow_2_circlepath, color: kWarningColor);
    case TransactionStatuses.done:
    case TransactionStatuses.successfulPending:
      return (icon: CupertinoIcons.checkmark, color: kWarningColor);
    case TransactionStatuses.paused:
      return (icon: CupertinoIcons.pause_fill, color: kWarningColor);
    case TransactionStatuses.offerChanged:
      return (icon: CupertinoIcons.shield_lefthalf_fill, color: kWarningColor);
    case TransactionStatuses.unavailableOffer:
    case TransactionStatuses.timedOut:
    case TransactionStatuses.alternativeAmbiguous:
      return (
        icon: CupertinoIcons.exclamationmark_triangle,
        color: kWarningColor
      );
    case TransactionStatuses.forwardedPending:
    case TransactionStatuses.alternativeExecuting:
    case TransactionStatuses.alternativeDeliveryPending:
      return (icon: CupertinoIcons.clock, color: const Color(0xFFFFA500));
    case TransactionStatuses.forwarded:
    case TransactionStatuses.forwardedConfirmed:
    case TransactionStatuses.forwardedOnline:
      return (icon: CupertinoIcons.paperplane_fill, color: kPrimaryColor);
    case TransactionStatuses.advancedUssd:
    case TransactionStatuses.advancedQueue:
      return (icon: CupertinoIcons.phone_fill, color: kPrimaryColor);
    case TransactionStatuses.hasOkoa:
      return (icon: Icons.sailing_rounded, color: kIndigoColor);
    case TransactionStatuses.pataMore:
      return (icon: Icons.add_card, color: kPrimaryColor);
    case TransactionStatuses.pataTwice:
      return (icon: Icons.repeat_on_rounded, color: kIndigoColor);
    default:
      return (icon: CupertinoIcons.checkmark, color: kPrimaryColor);
  }
}

/// The name a status is shown under.
String transactionStatusLabel(String status) {
  return switch (status) {
    TransactionStatuses.done ||
    TransactionStatuses.successfulPending =>
      'Successful (pending)',
    TransactionStatuses.doneConfirmed => 'Successful (confirmed)',
    TransactionStatuses.error => 'Error',
    TransactionStatuses.secondAttempt => 'Second Attempt',
    TransactionStatuses.unavailableOffer => 'Unavailable',
    TransactionStatuses.timedOut => 'Timed out',
    TransactionStatuses.blacklisted => 'Blacklisted',
    TransactionStatuses.paused => 'Paused',
    TransactionStatuses.advancedUssd => 'Advanced',
    TransactionStatuses.advancedQueue => 'Advanced (queued)',
    TransactionStatuses.hasOkoa => 'Okoa',
    TransactionStatuses.forwarded => 'Forwarded',
    TransactionStatuses.forwardedOnline => 'Forwarded (online)',
    TransactionStatuses.forwardedPending => 'Forwarded (Pending)',
    TransactionStatuses.forwardedConfirmed => 'Forwarded (Successful)',
    TransactionStatuses.masked => 'Masked',
    TransactionStatuses.alternativeExecuting => 'Alternative running',
    TransactionStatuses.alternativeFailed => 'Alternative failed',
    TransactionStatuses.alternativeAmbiguous => 'Alternative unclear',
    TransactionStatuses.alternativeDeliveryPending =>
      'Alternative (delivery pending)',
    TransactionStatuses.pataMore => 'Pata More',
    TransactionStatuses.pataTwice => 'Pata Twice',
    TransactionStatuses.offerChanged => 'Offer Changed',
    // Anything not listed: show the stored value rather than hide it.
    _ => status,
  };
}

Widget transactionListItem(
    BuildContext context,
    int number,
    int amount,
    String status,
    String reply,
    String date,
    String time,
    int id,
    String code,
    String source,
    int simSubId,
    int canRetry,
    String ussdReply,
    {int? lineLimit,
    bool? selectionMode,
    bool? isNewClient,
    String? destinationDeviceName,
    String? transactionId}) {
  final displayReply = forwardingDisplayReply(
    status: status,
    reply: reply,
    destinationDeviceName: destinationDeviceName,
    transactionId: transactionId,
  );
  final displayNum =
      number > 10000000 ? number.toString().substring(0, 4) : '0000';
  final selecting = selectionMode ?? false;
  final theme = Theme.of(context);
  final muted = theme.hintColor;
  final look = transactionStatusLook(status);

  // Every row names its status in words; the icon alone was a guess.
  final statusLabel = transactionStatusLabel(status);

  Future<void> retry() async {
    final result = await TransactionController().manuallyRetryTransaction(id);
    if (!context.mounted) return;
    final message = switch (result) {
      ManualRetryResult.executionDispatched =>
        'Retry execution completed; check the updated transaction status.',
      ManualRetryResult.executionAmbiguous =>
        'Retry was dispatched, but the purchase outcome is ambiguous. Check confirmation before retrying again.',
      ManualRetryResult.forwardingDispatched =>
        'Forwarding request dispatched; awaiting destination receipt.',
      ManualRetryResult.forwardingFailed =>
        'Forwarding retry failed; transaction remains in error.',
      ManualRetryResult.rejected =>
        'Retry was not started: it is already retrying, or it could not be run now (see the reply).',
    };
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Future<void> copyNumber() async {
    await Clipboard.setData(ClipboardData(text: "0$number"));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('0$number copied to clipboard')),
    );
  }

  return Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: AppCard(
      radius: 18,
      padding: const EdgeInsets.fromLTRB(14, 14, 8, 6),
      borderColor: selecting ? kIndigoColor : null,
      onTap: selecting
          ? null
          : () => Navigator.of(context)
              .push(appRoute(SingleTransactionPage(id: id))),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(right: 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                IconBadge(icon: look.icon, color: look.color, size: 40),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              source,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w700,
                                fontSize: 14.5,
                              ),
                            ),
                          ),
                          Text(
                            ' 0$displayNum...',
                            style: TextStyle(color: muted, fontSize: 13.5),
                          ),
                          if (isNewClient == true) ...[
                            const SizedBox(width: 6),
                            const StatusPill(
                                label: 'New', color: kIndigoColor),
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(
                              text: 'KSH',
                              style: TextStyle(
                                color: muted,
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            TextSpan(
                              text: ' $amount',
                              style: const TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w800,
                                letterSpacing: -0.2,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(date, style: TextStyle(color: muted, fontSize: 12)),
                    const SizedBox(height: 3),
                    Text(time, style: TextStyle(color: muted, fontSize: 12)),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          StatusPill(label: statusLabel, color: look.color),
          const SizedBox(height: 8),
          Padding(
            padding: const EdgeInsets.only(right: 6),
            child: Text(
              displayReply,
              maxLines: lineLimit,
              overflow: lineLimit != null
                  ? TextOverflow.ellipsis
                  : TextOverflow.visible,
              style: TextStyle(
                fontSize: 13.5,
                height: 1.4,
                color: theme.colorScheme.onSurface.withValues(alpha: 0.82),
              ),
            ),
          ),
          Row(
            children: [
              if (status == TransactionStatuses.error)
                TextButton.icon(
                  onPressed: selecting ? null : retry,
                  style: TextButton.styleFrom(
                    foregroundColor: readableOn(context, kErrorColor),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    visualDensity: VisualDensity.compact,
                  ),
                  icon: const Icon(CupertinoIcons.refresh, size: 15),
                  label: const Text('Retry'),
                ),
              TextButton.icon(
                onPressed: copyNumber,
                style: TextButton.styleFrom(
                  foregroundColor: muted,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  visualDensity: VisualDensity.compact,
                ),
                icon: const Icon(Icons.copy_rounded, size: 15),
                label: const Text('Copy number'),
              ),
              const Spacer(),
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Icon(
                  CupertinoIcons.chevron_right,
                  size: 14,
                  color: muted.withValues(alpha: 0.5),
                ),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}
