import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/picture_reply_service.dart';
import '../../utils/constants.dart';
import '../../utils/ui.dart';
import '../../utils/forwarding_mode.dart' show normalizeKenyanMobileNumber;
import '../messaging/whatsapp.dart' show WhatsappSendResult, whatsappService;

/// Replies → Picture for customers: a picture sent by WhatsApp to customers
/// whose purchase ends in the chosen statuses, once per number, within a
/// daily limit that protects the WhatsApp account.
class PictureReplyPage extends StatefulWidget {
  const PictureReplyPage({super.key});

  @override
  State<PictureReplyPage> createState() => _PictureReplyPageState();
}

class _PictureReplyPageState extends State<PictureReplyPage> {
  PictureReplySettings? _s;
  ({int today, int total})? _counts;
  bool _picking = false;
  Timer? _save;
  final _caption = TextEditingController();
  final _perDay = TextEditingController();
  final _total = TextEditingController();
  final _testNumber = TextEditingController();
  bool _testing = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final s = await PictureReplyService.loadSettings();
    _caption.text = s.caption;
    _perDay.text = '${s.perDay}';
    _total.text = s.total == 0 ? '' : '${s.total}';
    final counts = await PictureReplyService.instance.counts(s);
    if (!mounted) return;
    setState(() {
      _s = s;
      _counts = counts;
    });
  }

  @override
  void dispose() {
    _save?.cancel();
    if (_s != null) PictureReplyService.saveSettings(_s!);
    _caption.dispose();
    _perDay.dispose();
    _total.dispose();
    _testNumber.dispose();
    super.dispose();
  }

  void _update(void Function(PictureReplySettings s) change,
      {bool debounce = false}) {
    final s = _s;
    if (s == null) return;
    setState(() => change(s));
    _save?.cancel();
    _save = Timer(Duration(milliseconds: debounce ? 600 : 0),
        () => PictureReplyService.saveSettings(s));
  }

  Future<void> _pick() async {
    if (_picking) return;
    setState(() => _picking = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final picked = await FilePicker.pickFile(type: FileType.image);
      final path = picked?.path;
      if (path == null) return;
      final bytes = await File(path).readAsBytes();
      final saved = await PictureReplyService.savePicture(bytes);
      _update((s) {
        s.imagePath = saved.path;
        s.pictureId = saved.id;
      });
      final counts = await PictureReplyService.instance.counts(_s!);
      if (mounted) setState(() => _counts = counts);
      messenger.showSnackBar(const SnackBar(
          content: Text('Picture saved. Every customer can get this new '
              'picture once.')));
    } catch (e) {
      messenger.showSnackBar(
          SnackBar(content: Text('Could not use that picture: $e')));
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  /// Sends the picture to one number now: no limits, not recorded.
  Future<void> _sendTest() async {
    final s = _s;
    if (s == null || _testing) return;
    final messenger = ScaffoldMessenger.of(context);
    final nine = normalizeKenyanMobileNumber(_testNumber.text);
    if (!s.hasPicture) {
      messenger
          .showSnackBar(const SnackBar(content: Text('Pick a picture first.')));
      return;
    }
    if (nine == null) {
      messenger.showSnackBar(const SnackBar(
          content: Text('Enter a mobile number, e.g. 0712345678')));
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() => _testing = true);
    messenger.showSnackBar(const SnackBar(
        content: Text('Sending the picture. This can take up to a minute.')));
    final result = await whatsappService.sendReply('254$nine', s.caption.trim(),
        imagePath: s.imagePath);
    if (!mounted) return;
    setState(() => _testing = false);
    messenger.showSnackBar(SnackBar(
      duration: const Duration(seconds: 6),
      content: Text(switch (result) {
        WhatsappSendResult.sent => 'Picture sent to 0$nine.',
        WhatsappSendResult.notOnWhatsapp => '0$nine has no WhatsApp.',
        WhatsappSendResult.failed => 'The picture did not reach WhatsApp. '
            'Check that BSAT\'s WhatsApp is connected and has Internet, '
            'then try again.',
      }),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final s = _s;
    final theme = Theme.of(context);
    final hint = TextStyle(fontSize: 12, color: theme.hintColor);
    return Scaffold(
      appBar: AppBar(title: const Text('Picture for customers')),
      body: s == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 40),
              children: [
                _card([
                  SwitchListTile(
                    title: const Text('Send a picture to customers',
                        style: TextStyle(fontWeight: FontWeight.w600)),
                    subtitle: Text(
                        'By WhatsApp, once per customer number, however '
                        'many bundles or SMS they buy.',
                        style: hint),
                    value: s.enabled,
                    onChanged: (v) {
                      if (v && !s.hasPicture) {
                        ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                                content: Text('Pick a picture first.')));
                        return;
                      }
                      _update((s) => s.enabled = v);
                    },
                  ),
                  if (s.enabled && !whatsappService.isConnected)
                    _warning('BSAT\'s WhatsApp is not connected. Connect it '
                        'in Messaging → WhatsApp, or no picture is sent.'),
                ]),
                const SizedBox(height: 16),
                _card([
                  if (s.hasPicture && File(s.imagePath).existsSync())
                    ClipRRect(
                      borderRadius: BorderRadius.circular(kBorderRadius),
                      child: Image.file(File(s.imagePath),
                          height: 220,
                          fit: BoxFit.contain,
                          key: ValueKey(s.pictureId)),
                    )
                  else
                    Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text('No picture yet', style: hint),
                    ),
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: OutlinedButton.icon(
                      onPressed: _picking ? null : _pick,
                      icon: _picking
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.image_outlined),
                      label: Text(
                          s.hasPicture ? 'Change picture' : 'Pick a picture'),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                    child: Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _testNumber,
                            keyboardType: TextInputType.phone,
                            decoration: const InputDecoration(
                              labelText: 'Send a test to',
                              hintText: 'e.g. 0712345678',
                              border: OutlineInputBorder(),
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton(
                          onPressed: _testing ? null : _sendTest,
                          child: _testing
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child:
                                      CircularProgressIndicator(strokeWidth: 2))
                              : const Text('Send'),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                    child: TextField(
                      controller: _caption,
                      maxLines: 3,
                      minLines: 1,
                      maxLength: 500,
                      decoration: const InputDecoration(
                        labelText: 'Caption (optional)',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                      onChanged: (v) =>
                          _update((s) => s.caption = v, debounce: true),
                    ),
                  ),
                ]),
                const SizedBox(height: 16),
                _title('Send to customers on'),
                _card([
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final e in PictureReplySettings.conditions.entries)
                          FilterChip(
                            label: Text(e.value),
                            selected: s.statuses.contains(e.key),
                            onSelected: (v) => _update((s) => v
                                ? s.statuses.add(e.key)
                                : s.statuses.remove(e.key)),
                          ),
                      ],
                    ),
                  ),
                ]),
                const SizedBox(height: 16),
                _title('Limits'),
                _card([
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: _number(
                            _perDay,
                            'Customers per day',
                            min: 1,
                            max: PictureReplySettings.maxPerDay,
                            onValid: (n) => s.perDay = n,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: _number(
                            _total,
                            'Total limit',
                            min: 0,
                            max: 1000000,
                            empty: 0,
                            helper: 'For this picture. Empty: none',
                            onValid: (n) => s.total = n,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_counts case final c?)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                      child: Text(
                        'Sent today: ${c.today} of ${s.perDay} · this '
                        'picture: ${c.total}'
                        '${s.total > 0 ? ' of ${s.total}' : ''} customers',
                        style: hint,
                      ),
                    ),
                  _note(
                    'Keep the number low. WhatsApp does not publish a limit, '
                    'but it restricts or bans accounts that send the same '
                    'thing to many people who have not saved the number or '
                    'replied, especially when they block or report it. Start '
                    'around ${PictureReplySettings.defaultPerDay} a day. BSAT '
                    'also waits about a minute between pictures.',
                  ),
                ]),
              ],
            ),
    );
  }

  Widget _number(
    TextEditingController controller,
    String label, {
    required int min,
    required int max,
    int? empty,
    String? helper,
    required void Function(int) onValid,
  }) {
    final text = controller.text.trim();
    final n = text.isEmpty ? empty : int.tryParse(text);
    final ok = n != null && n >= min && n <= max;
    return TextField(
      controller: controller,
      keyboardType: TextInputType.number,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      decoration: InputDecoration(
        labelText: label,
        helperText: helper,
        errorText: ok ? null : 'From $min to $max',
        border: const OutlineInputBorder(),
        isDense: true,
      ),
      onChanged: (v) {
        final t = v.trim();
        final n = t.isEmpty ? empty : int.tryParse(t);
        if (n == null || n < min || n > max) {
          setState(() {});
          return;
        }
        _update((_) => onValid(n), debounce: true);
      },
    );
  }

  Widget _card(List<Widget> children) => Container(
        decoration: surfaceDecoration(context),
        clipBehavior: Clip.antiAlias,
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: children,
          ),
        ),
      );

  Widget _title(String text) => Padding(
        padding: const EdgeInsets.only(left: 4, bottom: 8),
        child: Text(text.toUpperCase(),
            style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w800,
                letterSpacing: 1.1,
                color: Theme.of(context).hintColor)),
      );

  Widget _note(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Icon(Icons.shield_outlined, size: 16, color: kWarningColor),
            const SizedBox(width: 8),
            Expanded(
              child: Text(text,
                  style: TextStyle(
                      fontSize: 12, color: Theme.of(context).hintColor)),
            ),
          ],
        ),
      );

  Widget _warning(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: Row(
          children: [
            const Icon(Icons.info_outline, size: 18, color: kWarningColor),
            const SizedBox(width: 8),
            Expanded(
                child: Text(text,
                    style:
                        const TextStyle(fontSize: 12, color: kWarningColor))),
          ],
        ),
      );
}
