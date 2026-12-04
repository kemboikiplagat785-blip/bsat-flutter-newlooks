import 'package:flutter/material.dart';

/// Reports how far a long job has got: [done] of [total] items.
typedef ProgressReporter = void Function(int done, int total);

/// Runs [action] behind a dialog that cannot be dismissed and shows its
/// progress: a bar and "[done] of [total]", as [action] reports it. The
/// dialog closes when [action] ends, whether it succeeds or throws.
Future<T> runWithProgressDialog<T>(
  BuildContext context, {
  required String title,
  required Future<T> Function(ProgressReporter report) action,
}) async {
  final progress = ValueNotifier<(int, int)>((0, 0));
  // Resolved now, while [context] is mounted (see tillDoneDialogue).
  final navigator = Navigator.of(context, rootNavigator: true);
  final route = DialogRoute<void>(
    context: context,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    barrierDismissible: false,
    builder: (_) => PopScope(
      canPop: false,
      child: AlertDialog(
        title: Text(title),
        content: ValueListenableBuilder<(int, int)>(
          valueListenable: progress,
          builder: (context, value, _) {
            final (done, total) = value;
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                LinearProgressIndicator(
                  value: total == 0 ? null : done / total,
                  minHeight: 6,
                  borderRadius: BorderRadius.circular(4),
                ),
                const SizedBox(height: 12),
                Text(
                  total == 0
                      ? 'Starting…'
                      : '$done of $total  (${(done * 100 / total).floor()}%)',
                  textAlign: TextAlign.center,
                ),
              ],
            );
          },
        ),
      ),
    ),
  );
  navigator.push(route);
  try {
    return await action((done, total) => progress.value = (done, total));
  } finally {
    // [progress] is not disposed: the closing dialog may still listen to it.
    if (route.isActive) navigator.removeRoute(route);
  }
}
