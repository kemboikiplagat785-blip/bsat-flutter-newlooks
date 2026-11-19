import 'package:bsat/services/ai_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

/// Explains an error in plain words, with steps to fix it.
Future<void> showAiExplainDialog(
  BuildContext context,
  String title,
  String message,
) {
  return showDialog<void>(
    context: context,
    builder: (context) => _AiExplainDialog(title: title, message: message),
  );
}

class _AiExplainDialog extends StatefulWidget {
  final String title;
  final String message;

  const _AiExplainDialog({required this.title, required this.message});

  @override
  State<_AiExplainDialog> createState() => _AiExplainDialogState();
}

class _AiExplainDialogState extends State<_AiExplainDialog> {
  late Future<AiErrorExplanation> _explanation = _ask();

  Future<AiErrorExplanation> _ask() =>
      AiService().explainError(widget.title, widget.message);

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Row(
        children: [
          Icon(CupertinoIcons.sparkles, color: kPrimaryColor),
          SizedBox(width: 8),
          Expanded(child: Text('What went wrong')),
        ],
      ),
      content: FutureBuilder<AiErrorExplanation>(
        future: _explanation,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                CupertinoActivityIndicator(),
                SizedBox(height: kPagePadding),
                Text('Reading the error and recent logs...'),
              ],
            );
          }
          if (snapshot.hasError) {
            return Text(snapshot.error.toString());
          }
          final result = snapshot.data!;
          return SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(result.summary),
                if (result.steps.isNotEmpty) ...[
                  const SizedBox(height: kPagePadding),
                  const Text('Try this:',
                      style: TextStyle(fontWeight: FontWeight.bold)),
                  const SizedBox(height: 4),
                  for (var i = 0; i < result.steps.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text('${i + 1}. ${result.steps[i]}'),
                    ),
                ],
                const SizedBox(height: kPagePadding),
                Text(
                  'Written by AI from the error and this phone\'s recent '
                  'logs. It can be wrong.',
                  style: TextStyle(
                      fontSize: 12, color: Theme.of(context).hintColor),
                ),
              ],
            ),
          );
        },
      ),
      actions: [
        FutureBuilder<AiErrorExplanation>(
          future: _explanation,
          builder: (context, snapshot) => snapshot.hasError
              ? TextButton(
                  onPressed: () => setState(() => _explanation = _ask()),
                  child: const Text('Try again'),
                )
              : const SizedBox.shrink(),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
      ],
    );
  }
}
