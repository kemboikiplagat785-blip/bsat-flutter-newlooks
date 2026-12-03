import 'package:flutter/material.dart';

import '../../services/subscription_move_service.dart';

/// Subscription screen → "Move from my old phone": lists the account's other
/// phones that hold a plan or tokens and moves the chosen one's to this
/// phone. Returns true when something was moved.
Future<bool> showMoveSubscriptionDialog(BuildContext context) async =>
    await showDialog<bool>(
      context: context,
      builder: (_) => const _MoveSubscriptionDialog(),
    ) ??
    false;

class _MoveSubscriptionDialog extends StatefulWidget {
  const _MoveSubscriptionDialog();

  @override
  State<_MoveSubscriptionDialog> createState() =>
      _MoveSubscriptionDialogState();
}

class _MoveSubscriptionDialogState extends State<_MoveSubscriptionDialog> {
  final _service = SubscriptionMoveService();
  List<MovablePhone>? _phones;
  DateTime? _nextMoveAt;
  String? _error;
  String? _moving;
  bool _done = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _phones = null;
      _error = null;
    });
    try {
      final result = await _service.movablePhones();
      if (!mounted) return;
      setState(() {
        _phones = result.phones;
        _nextMoveAt = result.nextMoveAt;
      });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  Future<void> _move(MovablePhone phone) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Move from ${phone.deviceName}?'),
        content: Text(
          '${_summary(phone)} will move to this phone and be removed from '
          '${phone.deviceName} the next time it goes online. You can move a '
          'subscription once every 30 days.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Move'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _moving = phone.deviceName;
      _error = null;
    });
    try {
      await _service.move(phone.deviceName);
      if (mounted) setState(() => _done = true);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _moving = null);
    }
  }

  static String _summary(MovablePhone phone) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final parts = [
      for (final plan in phone.plans)
        '${plan.tier} (${_daysLeft(plan.till - now)})',
      if (phone.tokens > 0) '${phone.tokens} tokens',
    ];
    return parts.join(', ');
  }

  static String _daysLeft(int ms) {
    final hours = (ms / Duration.millisecondsPerHour).floor();
    if (hours < 24) return '$hours h left';
    final days = (hours / 24).floor();
    return '$days ${days == 1 ? 'day' : 'days'} left';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    Widget body;
    if (_done) {
      body = const Text(
          'Done. The subscription is now on this phone.');
    } else if (_phones == null && _error == null) {
      body = const Padding(
        padding: EdgeInsets.all(24),
        child: Center(child: CircularProgressIndicator()),
      );
    } else {
      final phones = _phones ?? const <MovablePhone>[];
      body = Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'Got a new phone? Move the plan and tokens from your old phone '
            'to this one. Both must be registered under Online Management '
            'with the same account.',
          ),
          if (_nextMoveAt != null) ...[
            const SizedBox(height: 12),
            Text(
              'You moved a subscription recently. Next move: '
              '${_nextMoveAt!.toLocal().toString().substring(0, 10)}.',
              style: TextStyle(color: theme.colorScheme.error),
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
          ],
          const SizedBox(height: 8),
          if (_phones != null && phones.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: Text(
                'None of your other phones has a running plan or tokens. '
                'If your old phone still works, open BSAT on it while online '
                'and try again.',
              ),
            ),
          for (final phone in phones)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(phone.deviceName),
              subtitle: Text([
                if (phone.model.isNotEmpty) phone.model,
                _summary(phone),
              ].join('\n')),
              trailing: _moving == phone.deviceName
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : TextButton(
                      onPressed: _moving == null && _nextMoveAt == null
                          ? () => _move(phone)
                          : null,
                      child: const Text('Move here'),
                    ),
            ),
        ],
      );
    }
    return AlertDialog(
      title: const Text('Move from my old phone'),
      content: SingleChildScrollView(child: body),
      actions: [
        if (!_done && _error != null && _phones == null)
          TextButton(onPressed: _load, child: const Text('Try again')),
        TextButton(
          onPressed: () => Navigator.pop(context, _done),
          child: Text(_done ? 'Close' : 'Cancel'),
        ),
      ],
    );
  }
}
