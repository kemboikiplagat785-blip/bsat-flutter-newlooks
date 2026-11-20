import 'package:bsat/services/lan/lan_data_transfer.dart';
import 'package:bsat/utils/constants.dart';
import 'package:flutter/material.dart';

/// A progress bar with its caption for a My Replies / Clients download:
/// determinate while parts or items are counted, indeterminate while the
/// size is not known yet.
class DataTransferProgressView extends StatelessWidget {
  final DataTransferProgress progress;

  const DataTransferProgressView({super.key, required this.progress});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final failed = progress.stage == DataTransferStage.failed;
    final done = progress.stage == DataTransferStage.done;
    final color = failed
        ? kErrorColor
        : done
            ? Colors.green
            : kPrimaryColor;
    final fraction = progress.fraction;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Icon(
              failed
                  ? Icons.error_outline_rounded
                  : done
                      ? Icons.check_circle_rounded
                      : Icons.downloading_rounded,
              size: 18,
              color: color,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(progress.caption, style: theme.textTheme.bodyMedium),
            ),
            if (fraction != null && !failed)
              Padding(
                padding: const EdgeInsets.only(left: 8),
                child: Text(
                  '${progress.percent}%',
                  style: theme.textTheme.labelLarge?.copyWith(color: color),
                ),
              ),
          ],
        ),
        if (!failed) ...[
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: fraction,
              minHeight: 6,
              color: color,
              backgroundColor: color.withValues(alpha: 0.15),
            ),
          ),
        ],
      ],
    );
  }
}

/// A dialog that follows [progress] until the caller closes it.
Future<void> showDataTransferProgressDialog(
  BuildContext context,
  ValueNotifier<DataTransferProgress?> progress,
) =>
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => PopScope(
        canPop: false,
        child: AlertDialog(
          content: ValueListenableBuilder<DataTransferProgress?>(
            valueListenable: progress,
            builder: (context, value, _) => value == null
                ? const LinearProgressIndicator()
                : DataTransferProgressView(progress: value),
          ),
        ),
      ),
    );
