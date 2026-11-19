import 'package:bsat/services/ai_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

/// Lets the agent ask AI for reply drafts for [condition] (a
/// TransactionStatuses value). Returns the draft they picked, or null.
Future<String?> showAiReplySheet(
  BuildContext context, {
  required String condition,
  String currentReply = '',
}) {
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    builder: (context) => Padding(
      padding:
          EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: _AiReplySheet(condition: condition, currentReply: currentReply),
    ),
  );
}

class _AiReplySheet extends StatefulWidget {
  final String condition;
  final String currentReply;

  const _AiReplySheet({required this.condition, required this.currentReply});

  @override
  State<_AiReplySheet> createState() => _AiReplySheetState();
}

class _AiReplySheetState extends State<_AiReplySheet> {
  final _instruction = TextEditingController();
  String _language = 'english';
  bool _busy = false;
  String? _error;
  List<String> _drafts = [];

  @override
  void dispose() {
    _instruction.dispose();
    super.dispose();
  }

  Future<void> _generate() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final drafts = await AiService().draftReplies(
        condition: widget.condition,
        instruction: _instruction.text.trim(),
        currentReply: widget.currentReply,
        language: _language,
      );
      if (!mounted) return;
      setState(() => _drafts = drafts);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final hint = TextStyle(color: Theme.of(context).hintColor, fontSize: 12);
    return SafeArea(
      child: SingleChildScrollView(
        padding: kPagePaddingInsets,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Row(
              children: [
                Icon(CupertinoIcons.sparkles, color: kPrimaryColor),
                SizedBox(width: 8),
                Text('Write with AI',
                    style:
                        TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              ],
            ),
            const SizedBox(height: kPagePadding),
            TextField(
              controller: _instruction,
              maxLength: 300,
              decoration: const InputDecoration(
                labelText: 'What should it say? (optional)',
                hintText: 'e.g. mention we refund within 1 hour',
                border: OutlineInputBorder(),
              ),
            ),
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(value: 'english', label: Text('English')),
                ButtonSegment(value: 'swahili', label: Text('Swahili')),
                ButtonSegment(value: 'sheng', label: Text('Sheng')),
              ],
              selected: {_language},
              onSelectionChanged: (v) => setState(() => _language = v.first),
            ),
            const SizedBox(height: kPagePadding),
            ElevatedButton.icon(
              onPressed: _busy ? null : _generate,
              icon: _busy
                  ? const CupertinoActivityIndicator()
                  : const Icon(CupertinoIcons.sparkles),
              label: Text(_drafts.isEmpty ? 'Write replies' : 'Write again'),
              style: ElevatedButton.styleFrom(
                backgroundColor: kPrimaryColor,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 14),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: kPagePadding),
              Text(_error!, style: const TextStyle(color: kErrorColor)),
            ],
            if (_drafts.isNotEmpty) ...[
              const SizedBox(height: kPagePadding),
              Text('Tap one to use it. You can still edit it.', style: hint),
              for (final draft in _drafts)
                Card(
                  child: ListTile(
                    title: Text(draft),
                    subtitle: Text('${draft.length}/160', style: hint),
                    onTap: () => Navigator.of(context).pop(draft),
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }
}
