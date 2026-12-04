import 'dart:async';

import 'package:another_telephony/telephony.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../components/header.dart';
import '../../components/section_header.dart';
import '../../services/bulk_sms_service.dart';
import '../../utils/constants.dart';
import '../../utils/sms_segments.dart';
import '../../utils/ui.dart';
import 'whatsapp.dart' show whatsappService;
import 'whatsapp_screen.dart';

/// Bulk SMS: BSAT Cloud SMS (coming soon), and sending from the agent's own
/// line to New clients, Old/daily clients or both, in chunks.
///
/// With [whatsapp], Bulk WhatsApp: the same, through the WhatsApp account
/// linked to BSAT instead of the SIM.
class BulkSmsPage extends StatefulWidget {
  const BulkSmsPage({super.key, this.whatsapp = false});

  final bool whatsapp;

  @override
  State<BulkSmsPage> createState() => _BulkSmsPageState();
}

class _BulkSmsPageState extends State<BulkSmsPage> {
  final _service = BulkSmsService();
  final _message = TextEditingController();
  Timer? _refresh;

  AudienceCounts? _counts;
  List<BulkSmsJob> _jobs = [];
  List<SubscriptionInfo> _sims = [];
  String _audience = BulkSmsAudience.newClients;
  late int _chunkSize = _chunkSizes.first;
  int _interval = 10;
  SubscriptionInfo? _sim;
  bool _starting = false;

  bool get _wa => widget.whatsapp;
  String get _channel => _wa ? BulkChannel.whatsapp : BulkChannel.sms;
  List<int> get _chunkSizes =>
      _wa ? kBulkWhatsappChunkSizes : kBulkSmsChunkSizes;

  /// Seconds one message takes, gap included.
  int get _secondsEach => _wa ? 10 : 4;

  @override
  void setState(VoidCallback fn) {
    if (mounted) super.setState(fn);
  }

  @override
  void initState() {
    super.initState();
    _message.addListener(() => setState(() {}));
    _load();
    if (_wa) {
      whatsappService.status.addListener(_onWhatsappStatus);
    } else {
      Telephony.instance.getSubscriptionList().then((sims) {
        setState(() {
          _sims = sims.where((s) => s.subscriptionId != null).toList();
          _sim = _sims.isEmpty ? null : _sims.first;
        });
      }).catchError((_) {});
    }
    // The background service sends too; this keeps a send moving (and the
    // progress fresh) while the screen is open.
    _refresh = Timer.periodic(const Duration(seconds: 5), (_) {
      _service.tick();
      _loadJobs();
    });
  }

  @override
  void dispose() {
    whatsappService.status.removeListener(_onWhatsappStatus);
    _refresh?.cancel();
    _message.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final counts = await _service.audienceCounts();
    setState(() => _counts = counts);
    await _loadJobs();
  }

  Future<void> _loadJobs() async {
    final jobs = await _service.jobs(channel: _channel);
    setState(() => _jobs = jobs);
  }

  void _onWhatsappStatus() => setState(() {});

  // ------------------------------------------------------------- helpers

  String get _text =>
      _wa ? _message.text.trim() : plainSmsText(_message.text).trim();
  int get _recipients => _counts?.of(_audience) ?? 0;
  bool get _hasActiveJob => _jobs.any((j) => j.active);

  /// Rough time to finish: chunks x (interval + time to send a chunk).
  String _estimate(int recipients) {
    if (recipients == 0) return '';
    final chunks = (recipients / _chunkSize).ceil();
    // Chunks wait the interval after each other; each message takes a few
    // seconds.
    final minutes =
        (chunks - 1) * _interval + (recipients * _secondsEach / 60).ceil();
    final time = minutes < 60
        ? '$minutes min'
        : '${minutes ~/ 60} h ${minutes % 60} min';
    return '$chunks chunk${chunks == 1 ? '' : 's'} of up to $_chunkSize, '
        'about $time';
  }

  // Two SIMs often have the same name ("Safaricom"): show the slot too.
  static String _simName(SubscriptionInfo s) {
    final slot = 'SIM ${(s.simSlotIndex ?? 0) + 1}';
    final name = s.displayName?.trim() ?? '';
    return name.isEmpty ? slot : '$slot · $name';
  }

  void _toast(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  // --------------------------------------------------------------- start

  Future<void> _start() async {
    final text = _text;
    if (text.isEmpty) return _toast('Type a message first.');
    if (_recipients == 0) return _toast('No clients in this group.');
    final count = countSms(text);
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => _ConfirmDialog(
        recipients: _recipients,
        audience: BulkSmsAudience.label(_audience),
        smsEach: count.parts,
        plan: _estimate(_recipients),
        whatsapp: _wa,
      ),
    );
    if (ok != true) return;
    setState(() => _starting = true);
    try {
      if (!_wa) {
        final granted =
            await Telephony.instance.requestPhoneAndSmsPermissions ?? false;
        if (!granted) {
          _toast('Allow BSAT to send SMS first.');
          return;
        }
      }
      await _service.createJob(
        message: text,
        audience: _audience,
        subscriptionId: _wa ? -1 : _sim?.subscriptionId ?? -1,
        simLabel: _wa || _sim == null ? '' : _simName(_sim!),
        chunkSize: _chunkSize,
        intervalMinutes: _interval,
        channel: _channel,
      );
      _message.clear();
      _service.tick();
      await _loadJobs();
      _toast(_service.withinSendingHours()
          ? 'Sending started.'
          : 'Saved. Sending starts at $kBulkSmsStartHour:00.');
    } catch (e) {
      _toast(e is ArgumentError || e is StateError
          ? '${(e as dynamic).message}'
          : 'Could not start: $e');
    } finally {
      setState(() => _starting = false);
    }
  }

  // ------------------------------------------------------------- widgets

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      body: SafeArea(
        child: RefreshIndicator(
          onRefresh: _load,
          child: ListView(
            padding: const EdgeInsets.only(bottom: 40),
            children: [
              header(context, _wa ? 'Bulk WhatsApp' : 'Bulk SMS',
                  trailing: IconButton(
                    tooltip: 'Stop list',
                    icon: const Icon(CupertinoIcons.hand_raised),
                    onPressed: () => Navigator.of(context)
                        .push(appRoute(const _StopListPage()))
                        .then((_) => _load()),
                  )),
              const SizedBox(height: 8),
              if (_wa)
                _whatsappCard(theme)
              else ...[
                _cloudCard(theme),
                const SizedBox(height: 24),
                sectionHeader('Send from your line'),
              ],
              _warningCard(),
              _composeCard(theme),
              if (_jobs.isNotEmpty) ...[
                const SizedBox(height: 24),
                sectionHeader('Sends'),
                for (final j in _jobs)
                  _JobCard(job: j, service: _service, onChanged: _loadJobs),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _cloudCard(ThemeData theme) {
    return AppCard(
      margin: const EdgeInsets.symmetric(horizontal: kPagePadding),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const IconBadge(
              icon: CupertinoIcons.cloud_upload_fill, color: kIndigoColor),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Flexible(
                      child: Text('BSAT Cloud SMS',
                          style: TextStyle(
                              fontWeight: FontWeight.w800, fontSize: 16)),
                    ),
                    const SizedBox(width: 8),
                    const StatusPill(label: 'Coming soon', color: kIndigoColor),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  'Send to thousands of clients from a BSAT sender name, without '
                  'using your line and with no risk of it being blocked. We are '
                  'finishing registration with the networks.',
                  style: TextStyle(color: theme.hintColor, fontSize: 13.5),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Whether BSAT's WhatsApp is linked, with a way to link it.
  Widget _whatsappCard(ThemeData theme) {
    final connected = whatsappService.isConnected;
    return AppCard(
      margin: const EdgeInsets.symmetric(horizontal: kPagePadding),
      child: Row(
        children: [
          IconBadge(
            icon: connected
                ? CupertinoIcons.checkmark_seal_fill
                : CupertinoIcons.link,
            color: connected ? kPrimaryColor : kWarningColor,
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  connected ? 'WhatsApp is linked' : 'WhatsApp is not linked',
                  style: const TextStyle(
                      fontWeight: FontWeight.w800, fontSize: 16),
                ),
                const SizedBox(height: 4),
                Text(
                  connected
                      ? 'Messages go from the WhatsApp account linked to BSAT.'
                      : 'Link your WhatsApp to BSAT first. A send started now '
                          'waits until WhatsApp is linked.',
                  style: TextStyle(color: theme.hintColor, fontSize: 13.5),
                ),
              ],
            ),
          ),
          if (!connected)
            TextButton(
              onPressed: () => Navigator.of(context)
                  .push(appRoute(const WhatsappScreen()))
                  .then((_) => setState(() {})),
              child: const Text('Link'),
            ),
        ],
      ),
    );
  }

  Widget _warningCard() {
    final ink = readableOn(context, kWarningColor);
    return AppCard(
      margin: const EdgeInsets.fromLTRB(kPagePadding, 12, kPagePadding, 0),
      color: Color.alphaBlend(
          tintOf(context, ink), Theme.of(context).scaffoldBackgroundColor),
      borderColor: ink.withValues(alpha: 0.35),
      radius: 16,
      padding: const EdgeInsets.all(14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(CupertinoIcons.exclamationmark_triangle_fill,
              color: ink, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              _wa
                  ? 'WhatsApp can ban your number. Messaging many people, '
                      'especially ones who have not saved your number, can get '
                      'it reported and banned, and BSAT cannot undo that. Send '
                      'in small chunks, message only clients who know you, and '
                      'stop if WhatsApp warns you. Uses your internet data.'
                  : 'Your line can be blocked by Safaricom. Sending many SMS '
                      'from a personal line can get it flagged as spam and '
                      'blocked, and BSAT cannot unblock it. Send in small '
                      'chunks, text only clients who know you, and stop if '
                      'you get a warning. Normal SMS charges apply.',
              style: TextStyle(
                  color: ink, fontWeight: FontWeight.w600, fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }

  Widget _composeCard(ThemeData theme) {
    final count = countSms(_text);
    final hasName = _message.text.contains(kBulkSmsNameTag);
    final muted = TextStyle(color: theme.hintColor, fontSize: 12.5);
    return AppCard(
      margin: const EdgeInsets.fromLTRB(kPagePadding, 12, kPagePadding, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Send to', style: TextStyle(fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final a in [
                BulkSmsAudience.newClients,
                BulkSmsAudience.oldClients,
                BulkSmsAudience.both,
              ])
                ChoiceChip(
                  label: Text(_counts == null
                      ? BulkSmsAudience.label(a)
                      : '${BulkSmsAudience.label(a)} (${_counts!.of(a)})'),
                  selected: _audience == a,
                  onSelected: (_) => setState(() => _audience = a),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'New: bought once, in the last $kNewClientDays days. '
            'Old/daily: bought 2 or more times, or first bought before that. '
            'Numbers on your stop list are left out.',
            style: muted,
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _message,
            minLines: 3,
            maxLines: 8,
            maxLength: _wa ? 1000 : 459, // 3 SMS
            textCapitalization: TextCapitalization.sentences,
            decoration: InputDecoration(
              hintText:
                  'e.g. Hi {name}, 1GB for 24 hrs is now KES 99. Pay to till 123456.',
              border:
                  OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
              counterText: '',
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: Text(
                  count.parts == 0
                      ? 'Type {name} to put in each client\'s first name.'
                      : _wa
                          ? '${_message.text.trim().length} characters'
                          : '${count.length} characters · ${count.parts} SMS per client'
                              '${count.unicode ? ' (emoji: 70 per SMS)' : ''}'
                              '${hasName ? ' · names make it longer' : ''}',
                  style: muted,
                ),
              ),
              TextButton(
                onPressed: () {
                  final t = _message;
                  final at =
                      t.selection.isValid ? t.selection.start : t.text.length;
                  t.text = t.text.replaceRange(at, at, kBulkSmsNameTag);
                  t.selection = TextSelection.collapsed(
                      offset: at + kBulkSmsNameTag.length);
                },
                child: const Text('+ {name}'),
              ),
            ],
          ),
          const SizedBox(height: 12),
          const Text('Send in chunks',
              style: TextStyle(fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final n in _chunkSizes)
                ChoiceChip(
                  label: Text('$n'),
                  selected: _chunkSize == n,
                  onSelected: (_) => setState(() => _chunkSize = n),
                ),
              Text('every', style: muted),
              for (final m in kBulkSmsIntervalMinutes)
                ChoiceChip(
                  label: Text('$m min'),
                  selected: _interval == m,
                  onSelected: (_) => setState(() => _interval = m),
                ),
            ],
          ),
          if (!_wa && _sims.length > 1) ...[
            const SizedBox(height: 12),
            const Text('Send from',
                style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                for (final s in _sims)
                  ChoiceChip(
                    avatar: const Icon(Icons.sim_card, size: 16),
                    label: Text(_simName(s)),
                    selected: _sim?.subscriptionId == s.subscriptionId,
                    onSelected: (_) => setState(() => _sim = s),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 14),
          Text(
            _recipients == 0
                ? 'No clients in this group yet.'
                : '$_recipients clients: ${_estimate(_recipients)}. '
                    'Sends only between $kBulkSmsStartHour:00 and $kBulkSmsEndHour:00, '
                    'and carries on when BSAT is in the background.',
            style: muted,
          ),
          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _starting || _hasActiveJob ? null : _start,
              icon: _starting
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(CupertinoIcons.paperplane_fill),
              label: Text(_hasActiveJob
                  ? 'Finish or cancel the current send first'
                  : 'Send to $_recipients clients'),
              style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(48)),
            ),
          ),
        ],
      ),
    );
  }
}

/// Asks the agent to confirm the send and accept the risk to their line.
class _ConfirmDialog extends StatefulWidget {
  const _ConfirmDialog({
    required this.recipients,
    required this.audience,
    required this.smsEach,
    required this.plan,
    this.whatsapp = false,
  });

  final int recipients;
  final String audience;
  final int smsEach;
  final String plan;
  final bool whatsapp;

  @override
  State<_ConfirmDialog> createState() => _ConfirmDialogState();
}

class _ConfirmDialogState extends State<_ConfirmDialog> {
  bool _accepted = false;

  @override
  Widget build(BuildContext context) {
    final total = widget.recipients * widget.smsEach;
    final wa = widget.whatsapp;
    return AlertDialog(
      title: Text(wa ? 'Send by WhatsApp?' : 'Send from your line?'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(wa
              ? '${widget.audience}: ${widget.recipients} clients, one '
                  'WhatsApp message each.'
              : '${widget.audience}: ${widget.recipients} clients, '
                  '${widget.smsEach} SMS each ($total SMS in all).'),
          const SizedBox(height: 6),
          Text(widget.plan),
          const SizedBox(height: 12),
          CheckboxListTile(
            value: _accepted,
            onChanged: (v) => setState(() => _accepted = v ?? false),
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            title: Text(
              wa
                  ? 'I understand WhatsApp may ban my number for bulk messages, '
                      'and these clients agreed to hear from me.'
                  : 'I understand Safaricom may block my line for bulk SMS, '
                      'normal SMS charges apply, and these clients agreed to '
                      'hear from me.',
              style: const TextStyle(fontSize: 13),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _accepted ? () => Navigator.pop(context, true) : null,
          child: const Text('Send'),
        ),
      ],
    );
  }
}

class _JobCard extends StatelessWidget {
  const _JobCard(
      {required this.job, required this.service, required this.onChanged});

  final BulkSmsJob job;
  final BulkSmsService service;
  final Future<void> Function() onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final done = job.sent + job.failed;
    final (label, color) = switch (job.status) {
      BulkSmsStatus.running => ('Sending', kPrimaryColor),
      BulkSmsStatus.paused => ('Paused', kWarningColor),
      BulkSmsStatus.done => ('Done', kPrimaryColor),
      _ => ('Cancelled', kGrayColor),
    };
    final now = DateTime.now();
    String next() {
      if (job.status != BulkSmsStatus.running) return '';
      if (!service.withinSendingHours()) {
        return ' · next chunk at $kBulkSmsStartHour:00';
      }
      final wait = job.nextChunkAt.difference(now);
      // A chunk in progress holds the job 45 min ahead (more than any interval).
      if (wait.inMinutes > job.intervalMinutes) return ' · sending a chunk';
      return wait.isNegative
          ? ' · starting'
          : ' · next chunk in ${wait.inMinutes + 1} min';
    }

    return AppCard(
      margin: const EdgeInsets.fromLTRB(kPagePadding, 12, kPagePadding, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '${BulkSmsAudience.label(job.audience)} · ${job.total} clients',
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
              StatusPill(label: label, color: color),
            ],
          ),
          const SizedBox(height: 6),
          Text(job.message,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: theme.hintColor, fontSize: 13)),
          const SizedBox(height: 10),
          LinearProgressIndicator(
            value: job.total == 0 ? 0 : done / job.total,
            borderRadius: BorderRadius.circular(4),
            minHeight: 6,
          ),
          const SizedBox(height: 6),
          Text(
            '${job.sent} sent'
            '${job.failed > 0 ? ' · ${job.failed} failed' : ''}'
            '${job.active ? ' · ${job.remaining} left' : ''}'
            ' · ${job.chunkSize} every ${job.intervalMinutes} min${next()}',
            style: TextStyle(color: theme.hintColor, fontSize: 12.5),
          ),
          if (job.active ||
              job.status == BulkSmsStatus.done ||
              job.status == BulkSmsStatus.cancelled)
            Align(
              alignment: Alignment.centerRight,
              child: Wrap(
                spacing: 4,
                children: [
                  if (job.status == BulkSmsStatus.running)
                    TextButton(
                      onPressed: () async {
                        await service.pause(job.id);
                        await onChanged();
                      },
                      child: const Text('Pause'),
                    ),
                  if (job.status == BulkSmsStatus.paused)
                    TextButton(
                      onPressed: () async {
                        await service.resume(job.id);
                        service.tick();
                        await onChanged();
                      },
                      child: const Text('Resume'),
                    ),
                  if (job.active)
                    TextButton(
                      style: TextButton.styleFrom(foregroundColor: kErrorColor),
                      onPressed: () async {
                        final ok = await showDialog<bool>(
                          context: context,
                          builder: (c) => AlertDialog(
                            title: const Text('Cancel this send?'),
                            content: Text(
                                '${job.remaining} clients will not get it.'),
                            actions: [
                              TextButton(
                                  onPressed: () => Navigator.pop(c, false),
                                  child: const Text('Keep sending')),
                              FilledButton(
                                  onPressed: () => Navigator.pop(c, true),
                                  child: const Text('Cancel send')),
                            ],
                          ),
                        );
                        if (ok != true) return;
                        await service.cancel(job.id);
                        await onChanged();
                      },
                      child: const Text('Cancel'),
                    ),
                  if (!job.active)
                    TextButton(
                      onPressed: () async {
                        await service.delete(job.id);
                        await onChanged();
                      },
                      child: const Text('Remove'),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// Numbers that asked not to get bulk SMS.
class _StopListPage extends StatefulWidget {
  const _StopListPage();

  @override
  State<_StopListPage> createState() => _StopListPageState();
}

class _StopListPageState extends State<_StopListPage> {
  final _service = BulkSmsService();
  final _input = TextEditingController();
  List<String> _numbers = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final n = await _service.stopList();
    if (mounted) setState(() => _numbers = n);
  }

  Future<void> _add() async {
    final ok = await _service.addToStopList(_input.text);
    if (!mounted) return;
    if (!ok) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Enter a valid phone number, e.g. 0712 345 678.')));
      return;
    }
    _input.clear();
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: ListView(
          children: [
            header(context, 'Stop list'),
            Padding(
              padding:
                  const EdgeInsets.fromLTRB(kPagePadding, 8, kPagePadding, 0),
              child: Text(
                'Clients who asked you to stop sending them messages. They are '
                'left out of every bulk SMS and bulk WhatsApp.',
                style: TextStyle(color: Theme.of(context).hintColor),
              ),
            ),
            Padding(
              padding:
                  const EdgeInsets.fromLTRB(kPagePadding, 16, kPagePadding, 8),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _input,
                      keyboardType: TextInputType.phone,
                      decoration: InputDecoration(
                        hintText: '0712 345 678',
                        border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(14)),
                      ),
                      onSubmitted: (_) => _add(),
                    ),
                  ),
                  const SizedBox(width: 10),
                  FilledButton(onPressed: _add, child: const Text('Add')),
                ],
              ),
            ),
            if (_numbers.isEmpty)
              const EmptyState(message: 'Nobody on the stop list.')
            else
              for (final n in _numbers)
                ListTile(
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: kPagePadding),
                  leading: const Icon(CupertinoIcons.hand_raised),
                  title: Text(n),
                  trailing: IconButton(
                    tooltip: 'Remove',
                    icon: const Icon(CupertinoIcons.delete),
                    onPressed: () async {
                      await _service.removeFromStopList(n);
                      await _load();
                    },
                  ),
                ),
          ],
        ),
      ),
    );
  }
}
