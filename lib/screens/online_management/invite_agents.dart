import 'package:bsat/components/header.dart';
import 'package:bsat/services/backend_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/ui.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

/// The agent's invite code and what it earned. An agent who joins BSAT with
/// the code and pays for their first plan earns this agent tokens, and the
/// new agent a welcome bonus (amounts set in BSAT Admin).
class InviteAgentsPage extends StatefulWidget {
  const InviteAgentsPage({super.key});

  @override
  State<InviteAgentsPage> createState() => _InviteAgentsPageState();
}

class _InviteAgentsPageState extends State<InviteAgentsPage> {
  final _backend = BackendService();
  final _codeController = TextEditingController();
  Map<String, dynamic>? _info;
  String? _error;
  bool _loading = true;
  bool _applying = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _codeController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final result = await _backend.get('/api/referrals/me');
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (result['success'] == true && result['data'] is Map) {
        _info = Map<String, dynamic>.from(result['data'] as Map);
      } else {
        _error = result['message']?.toString() ??
            'Could not load your invites. Check your internet and try again.';
      }
    });
  }

  int _int(String key) => int.tryParse('${_info?[key] ?? 0}') ?? 0;

  String get _code => (_info?['code'] ?? '').toString();

  String get _message =>
      'I sell data, SMS and minutes automatically with BSAT: it buys the '
      'bundle the moment a customer pays. Get it at https://$kBaseAppUrl/ '
      'and sign up with my agent code $_code to get '
      '${_int('refereeTokens')} free tokens when you start your plan.';

  Future<void> _open(Uri uri) async {
    final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No app on this phone can open it.')));
    }
  }

  Future<void> _copy(String text, String what) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('$what copied')));
  }

  Future<void> _apply() async {
    final code = _codeController.text.trim();
    if (code.isEmpty) return;
    setState(() => _applying = true);
    final result =
        await _backend.post('/api/referrals/apply', body: {'code': code});
    if (!mounted) return;
    setState(() => _applying = false);
    if (result['success'] == true && result['data'] is Map) {
      setState(() => _info = Map<String, dynamic>.from(result['data'] as Map));
      _codeController.clear();
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Code added. You get ${_int('refereeTokens')} tokens '
              'when your first plan is paid.')));
    } else {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(result['message']?.toString() ??
              'Could not add the code. Try again.')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            header(context, 'Invite agents'),
            Expanded(
              child: RefreshIndicator(
                onRefresh: _load,
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(
                      kPagePadding, 0, kPagePadding, 32),
                  children: _loading
                      ? const [
                          Padding(
                            padding: EdgeInsets.all(48),
                            child: Center(child: CircularProgressIndicator()),
                          ),
                        ]
                      : _error != null
                          ? [_errorCard()]
                          : _info?['enabled'] == false
                              ? const [
                                  EmptyState(
                                    message:
                                        'Agent invites are turned off for now.',
                                    icon: CupertinoIcons.person_add,
                                  ),
                                ]
                              : [
                                  _codeCard(),
                                  const SizedBox(height: 12),
                                  _statsCard(),
                                  const SizedBox(height: 12),
                                  _howCard(),
                                  if (_info?['canApply'] == true ||
                                      _info?['usedCode'] != null) ...[
                                    const SizedBox(height: 12),
                                    _joinedWithCard(),
                                  ],
                                ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _errorCard() => AppCard(
        child: Column(
          children: [
            Text(_error!, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            FilledButton(onPressed: _load, child: const Text('Try again')),
          ],
        ),
      );

  Widget _codeCard() {
    final theme = Theme.of(context);
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Your agent code',
              style: TextStyle(color: theme.hintColor, fontSize: 13)),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: SelectableText(
                    _code,
                    style: const TextStyle(
                        fontSize: 32,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 2),
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Copy code',
                onPressed: () => _copy(_code, 'Code'),
                icon: const Icon(CupertinoIcons.doc_on_doc),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            'Earn ${_int('referrerTokens')} tokens for every agent who joins '
            'BSAT with your code and pays for their first plan. They get '
            '${_int('refereeTokens')} tokens too.',
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.icon(
                onPressed: () => _open(Uri.parse(
                    'https://wa.me/?text=${Uri.encodeComponent(_message)}')),
                icon: const Icon(CupertinoIcons.chat_bubble_2_fill, size: 18),
                label: const Text('WhatsApp'),
              ),
              OutlinedButton.icon(
                onPressed: () =>
                    _open(Uri(scheme: 'sms', queryParameters: {'body': _message})),
                icon: const Icon(CupertinoIcons.envelope, size: 18),
                label: const Text('SMS'),
              ),
              OutlinedButton.icon(
                onPressed: () => _copy(_message, 'Invite message'),
                icon: const Icon(CupertinoIcons.doc_on_clipboard, size: 18),
                label: const Text('Copy message'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _statsCard() {
    Widget stat(String label, String value) => Expanded(
          child: Column(
            children: [
              Text(value,
                  style: const TextStyle(
                      fontSize: 22, fontWeight: FontWeight.w800)),
              const SizedBox(height: 2),
              Text(label,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                      color: Theme.of(context).hintColor, fontSize: 12)),
            ],
          ),
        );
    return AppCard(
      child: Row(
        children: [
          stat('Joined', '${_int('joined')}'),
          stat('Waiting for\nfirst plan', '${_int('waiting')}'),
          stat('Paid', '${_int('awarded')}'),
          stat('Tokens earned', '${_int('tokensEarned')}'),
        ],
      ),
    );
  }

  Widget _howCard() => const AppCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('How it works', style: TextStyle(fontWeight: FontWeight.w700)),
            SizedBox(height: 8),
            Text(
              '• Share your code with other agents.\n'
              '• They type it when they sign up for BSAT Online, or within 7 '
              'days on this page.\n'
              '• When they pay for their first plan, the tokens arrive on '
              'your phone by themselves (open Subscription if they do not).\n'
              '• Your own accounts and phones do not count.',
            ),
          ],
        ),
      );

  Widget _joinedWithCard() {
    final used = _info?['usedCode'];
    if (used != null) {
      return AppCard(
        child: Text('You joined with agent code $used. You get '
            '${_int('refereeTokens')} tokens when your first plan is paid.'),
      );
    }
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('Were you invited by an agent?',
              style: TextStyle(fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          Text('Add their code before your first plan is paid, and get '
              '${_int('refereeTokens')} tokens.'),
          const SizedBox(height: 10),
          TextField(
            controller: _codeController,
            textCapitalization: TextCapitalization.characters,
            decoration: const InputDecoration(
              labelText: 'Agent code',
              hintText: 'e.g. BSK7M2Q',
              border: OutlineInputBorder(),
            ),
            onSubmitted: (_) => _apply(),
          ),
          const SizedBox(height: 10),
          FilledButton(
            onPressed: _applying ? null : _apply,
            child: Text(_applying ? 'Adding…' : 'Add code'),
          ),
        ],
      ),
    );
  }
}
