import 'dart:async';

import 'package:bsat/services/unprocessed_sms_retry.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/date_ops.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class ConfirmTransactionsPage extends StatefulWidget {
  const ConfirmTransactionsPage({super.key});

  @override
  State<ConfirmTransactionsPage> createState() =>
      _ConfirmTransactionsPageState();
}

class _ConfirmTransactionsPageState extends State<ConfirmTransactionsPage> {
  DateTime _start = DateTime.now().subtract(const Duration(hours: 6));
  DateTime _end = DateTime.now();

  /// When false, [_end] follows the current time on every reload so new
  /// messages and freshly retried transactions are picked up.
  bool _endPinned = false;
  bool _retryingAll = false;

  /// How far "Retry all unprocessed" has got: done of total.
  int _retryAllDone = 0;
  int _retryAllTotal = 0;

  bool _loading = true;
  String? _error;
  List<UnprocessedSmsItem> _items = [];

  /// Message keys currently being retried, to block double taps.
  final Set<String> _retrying = {};

  /// Selection mode, for deleting several messages at once.
  bool _selecting = false;
  final Set<String> _selected = {};

  final _service = UnprocessedSmsRetry();

  /// When each shown message was auto-retried (by this screen or the
  /// background service). A message still red after its auto-retry is left
  /// for the user, so it is never resent in a loop.
  Map<String, DateTime> _autoRetried = {};
  bool _autoRetryEnabled = true;
  int _autoRetryMinutes = UnprocessedSmsRetry.defaultAutoRetryMinutes;
  bool _autoRetrying = false;
  Timer? _autoRetryTimer;

  @override
  void initState() {
    super.initState();
    _init();
    _autoRetryTimer =
        Timer.periodic(const Duration(minutes: 1), (_) => _onAutoRetryTick());
  }

  @override
  void dispose() {
    _autoRetryTimer?.cancel();
    super.dispose();
  }

  Future<void> _onAutoRetryTick() async {
    if (!mounted || _loading || _retryingAll || _autoRetrying) return;
    await _reload(silent: true);
    await _autoRetryDue();
  }

  /// Processes every shown message that has been red for the user's
  /// auto-retry delay, when auto-retry is on.
  Future<void> _autoRetryDue() async {
    if (!mounted || !_autoRetryEnabled || _retryingAll || _autoRetrying) {
      return;
    }
    final now = DateTime.now();
    final anyDue = _items.any((item) {
      final at = item.autoRetryAt;
      return at != null &&
          !at.isAfter(now) &&
          !_autoRetried.containsKey(item.key);
    });
    if (!anyDue) return;

    setState(() => _autoRetrying = true);
    var result = AutoRetryResult.none;
    try {
      result = await _service.retryDue(
        _items,
        shouldStop: () => !mounted || _retryingAll || !_autoRetryEnabled,
      );
    } catch (e) {
      debugPrint('Auto-retry failed: $e');
    } finally {
      if (mounted) setState(() => _autoRetrying = false);
    }
    if (!mounted) return;
    if (result.sent > 0 || result.failed > 0) {
      _showSnack('Auto-retried ${result.sent} unprocessed message(s)'
          '${result.failed > 0 ? ', ${result.failed} failed' : ''}');
    }
    await _reload(silent: true);
  }

  Future<void> _init() async {
    final enabled = await _service.autoRetryEnabled();
    final minutes = await _service.autoRetryMinutes();
    if (!mounted) return;
    setState(() {
      _autoRetryEnabled = enabled;
      _autoRetryMinutes = minutes;
    });
    await _reload();
    await _autoRetryDue();
  }

  Future<void> _setAutoRetryEnabled(bool enabled) async {
    setState(() => _autoRetryEnabled = enabled);
    await _service.setAutoRetryEnabled(enabled);
    if (enabled) {
      _showSnack('Messages unprocessed for $_autoRetryMinutes minutes will '
          'be processed automatically');
      await _autoRetryDue();
    } else {
      _showSnack('Auto-retry turned off');
    }
  }

  /// Lets the user choose how long a message stays unprocessed before its
  /// automatic retry.
  Future<void> _editAutoRetryMinutes() async {
    const min = UnprocessedSmsRetry.minAutoRetryMinutes;
    const max = UnprocessedSmsRetry.maxAutoRetryMinutes;
    const fallback = UnprocessedSmsRetry.defaultAutoRetryMinutes;
    final controller = TextEditingController(text: '$_autoRetryMinutes');
    String? error;

    final picked = await showDialog<int>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) {
          void submit() {
            final value = int.tryParse(controller.text.trim());
            if (value == null || value < min || value > max) {
              setDialogState(() => error = 'Enter a number from $min to $max');
              return;
            }
            Navigator.of(context).pop(value);
          }

          return AlertDialog(
            title: const Text('Auto-retry after'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'How long a message stays unprocessed before it is '
                  'processed automatically.',
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: controller,
                  autofocus: true,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  decoration: InputDecoration(
                    labelText: 'Minutes',
                    helperText: '$min to $max. Default: $fallback',
                    errorText: error,
                  ),
                  onSubmitted: (_) => submit(),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(fallback),
                child: const Text('Use default ($fallback)'),
              ),
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('Cancel'),
              ),
              FilledButton(onPressed: submit, child: const Text('Save')),
            ],
          );
        },
      ),
    );
    if (picked == null || !mounted) return;

    final saved = await _service.setAutoRetryMinutes(picked);
    if (!mounted) return;
    setState(() => _autoRetryMinutes = saved);
    _showSnack('Auto-retry set to $saved minutes');
    // Reload so every card shows its new auto-retry time.
    await _reload(silent: true);
    await _autoRetryDue();
  }

  /// [silent] keeps the current list on screen (no spinner, errors only
  /// logged); used by the periodic auto-retry check.
  Future<void> _reload({bool silent = false}) async {
    setState(() {
      if (!silent) {
        _loading = true;
        _error = null;
      }
      if (!_endPinned) _end = DateTime.now();
    });

    try {
      final mapped = await _service.load(_start, _end);
      final autoRetried = await _service.autoRetryTimes(mapped);

      if (!mounted) return;
      setState(() {
        _items = mapped;
        // Drop selections for messages no longer shown.
        final keys = mapped.map((e) => e.key).toSet();
        _selected.removeWhere((k) => !keys.contains(k));
        _autoRetried = autoRetried;
        _error = null;
        _loading = false;
      });
    } catch (e, st) {
      debugPrint('Check transactions reload failed: $e\n$st');
      if (!mounted || silent) return;
      setState(() {
        _loading = false;
        _error = 'Could not load messages: $e';
      });
    }
  }

  /// Returns true if the message was dispatched, false if it was skipped.
  Future<bool> _dispatch(UnprocessedSmsItem item) async {
    if (!_retrying.add(item.key)) return false;
    try {
      return await _service.dispatch(item);
    } finally {
      _retrying.remove(item.key);
    }
  }

  void _showSnack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  /// Deletes [item] from this list after asking. Undo is offered.
  Future<void> _deleteOne(UnprocessedSmsItem item) => _deleteItems([item]);

  void _startSelecting([UnprocessedSmsItem? first]) {
    setState(() {
      _selecting = true;
      if (first != null) _selected.add(first.key);
    });
  }

  void _stopSelecting() {
    setState(() {
      _selecting = false;
      _selected.clear();
    });
  }

  void _toggleSelected(UnprocessedSmsItem item) {
    setState(() {
      if (!_selected.remove(item.key)) _selected.add(item.key);
    });
  }

  bool get _allSelected =>
      _items.isNotEmpty && _items.every((e) => _selected.contains(e.key));

  void _toggleSelectAll() {
    setState(() {
      if (_allSelected) {
        _selected.clear();
      } else {
        _selected.addAll(_items.map((e) => e.key));
      }
    });
  }

  Future<void> _deleteSelected() async {
    // Messages being processed right now are left alone.
    final items = _items
        .where((e) => _selected.contains(e.key) && !_retrying.contains(e.key))
        .toList();
    if (items.isEmpty) return;
    final deleted = await _deleteItems(items);
    if (deleted && mounted) _stopSelecting();
  }

  /// Deletes [items] from this list after asking. Undo is offered. Returns
  /// true if they were deleted.
  Future<bool> _deleteItems(List<UnprocessedSmsItem> items) async {
    final single = items.length == 1;
    final anyUnmatched = items.any((e) => e.unmatched);
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(single
            ? 'Delete this message?'
            : 'Delete ${items.length} messages?'),
        content: Text(
          '${anyUnmatched ? (single ? 'It will not be processed or auto-retried. ' : 'Unprocessed ones will not be processed or auto-retried. ') : ''}'
          '${single ? 'It is' : 'They are'} removed from Check transactions '
          'only: the SMS stay${single ? 's' : ''} in your inbox and History '
          'is not changed.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete', style: TextStyle(color: kErrorColor)),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return false;
    await _service.dismiss(items);
    if (!mounted) return true;
    final keys = items.map((e) => e.key).toSet();
    setState(() {
      _items.removeWhere((e) => keys.contains(e.key));
      _selected.removeAll(keys);
    });
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(
            single ? 'Message deleted' : '${items.length} messages deleted'),
        // A SnackBar with an action persists by default; let it time out.
        persist: false,
        duration: const Duration(seconds: 5),
        action: SnackBarAction(
          label: 'Undo',
          onPressed: () async {
            await _service.restore(items);
            if (mounted) await _reload(silent: true);
          },
        ),
      ));
    return true;
  }

  Future<void> _retryOne(UnprocessedSmsItem item) async {
    if (_retrying.contains(item.key) || _retryingAll) return;
    setState(() {}); // show the item as busy
    try {
      final sent = await _dispatch(item);
      _showSnack(sent
          ? 'Message processed'
          : 'Already processed or being auto-retried, not sent again');
    } catch (e) {
      _showSnack('Retry failed: $e');
    }
    if (mounted) await _reload();
  }

  Future<void> _retryAllUnprocessed() async {
    final unprocessed = _items.where((e) => e.unmatched).toList();
    if (unprocessed.isEmpty || _retryingAll) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Process unprocessed messages?'),
        content: Text(
          'This will process ${unprocessed.length} message(s) now and send '
          'the purchases to the customers.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Process'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _retryingAll = true;
      _retryAllDone = 0;
      _retryAllTotal = unprocessed.length;
    });
    var sent = 0;
    var skipped = 0;
    var failed = 0;
    try {
      for (final item in unprocessed) {
        if (mounted) setState(() => _retryAllDone++);
        try {
          if (await _dispatch(item)) {
            sent++;
          } else {
            skipped++;
          }
        } catch (e) {
          failed++;
          debugPrint('Retry failed for ${item.code}: $e');
        }
      }
      _showSnack(
        'Processed $sent'
        '${skipped > 0 ? ', skipped $skipped already processed' : ''}'
        '${failed > 0 ? ', $failed failed' : ''}',
      );
    } finally {
      if (mounted) setState(() => _retryingAll = false);
    }
    if (mounted) await _reload();
  }

  Future<void> _pickDateTime({
    required bool isStart,
  }) async {
    final current = isStart ? _start : _end;
    final pickedDate = await showDatePicker(
      context: context,
      initialDate: current,
      firstDate: DateTime(2015, 1),
      lastDate: DateTime(2101, 1),
    );
    if (pickedDate == null || !mounted) return;

    final pickedTime = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(current),
    );
    if (pickedTime == null || !mounted) return;

    final combined = DateTime(
      pickedDate.year,
      pickedDate.month,
      pickedDate.day,
      pickedTime.hour,
      pickedTime.minute,
    );

    setState(() {
      if (isStart) {
        _start = combined;
        if (_start.isAfter(_end)) {
          _end = _start.add(const Duration(minutes: 1));
          _endPinned = true;
        }
      } else {
        _end = combined;
        _endPinned = true;
        if (_end.isBefore(_start)) {
          _start = _end.subtract(const Duration(minutes: 1));
        }
      }
    });

    await _reload();
  }

  void _unpinEnd() {
    setState(() => _endPinned = false);
    _reload();
  }

  /// What a deleted message's card says: that its transaction was deleted
  /// from History, when, and what it was.
  static String _deletedNote(UnprocessedSmsItem item) {
    final record = item.deletedTransaction!;
    if (item.combined) {
      final amount = record['amount']?.toString() ?? '';
      return 'Combined with the customer\'s next payment into one purchase'
          '${amount.isEmpty ? '' : ' (this payment: Ksh $amount)'}. '
          'Not an error; not retried.';
    }
    final at = item.deletedAt;
    final when =
        at == null ? '' : ' on ${getNormalDate(at)} ${getNormalTime(at)}';
    final status = record['status']?.toString() ?? '';
    final amount = record['amount']?.toString() ?? '';
    return 'Transaction deleted from History$when'
        ' (was tx #${record['transactionRowId']}'
        '${status.isEmpty ? '' : ' | $status'}'
        '${amount.isEmpty ? '' : ' | Ksh $amount'}). Not retried.';
  }

  String? _autoRetryNote(UnprocessedSmsItem item) {
    if (!item.unmatched) return null;
    if (_autoRetried.containsKey(item.key)) {
      return 'Auto-retried at ${getNormalTime(_autoRetried[item.key]!)}; '
          'still unprocessed. Retry manually if needed.';
    }
    if (!_autoRetryEnabled) return null;
    final at = item.autoRetryAt;
    if (at == null) return null;
    if (!at.isAfter(DateTime.now())) return 'Auto-retrying...';
    return 'Auto-retries at ${getNormalTime(at)}';
  }

  @override
  Widget build(BuildContext context) {
    final unprocessedCount = _items.where((e) => e.unmatched).length;

    final canSelect = !_loading && _items.isNotEmpty;

    return PopScope(
      // Back leaves selection mode first.
      canPop: !_selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _selecting) _stopSelecting();
      },
      child: Scaffold(
        appBar: _selecting
            ? AppBar(
                leading: IconButton(
                  tooltip: 'Cancel selection',
                  onPressed: _stopSelecting,
                  icon: const Icon(Icons.close),
                ),
                title: Text('${_selected.length} selected'),
                actions: [
                  IconButton(
                    tooltip: _allSelected ? 'Deselect all' : 'Select all',
                    onPressed: _items.isEmpty ? null : _toggleSelectAll,
                    icon:
                        Icon(_allSelected ? Icons.deselect : Icons.select_all),
                  ),
                  IconButton(
                    tooltip: 'Delete selected',
                    onPressed: _selected.isEmpty || _retryingAll
                        ? null
                        : _deleteSelected,
                    icon: const Icon(CupertinoIcons.delete, color: kErrorColor),
                  ),
                ],
              )
            : AppBar(
                title: const Text('Check transactions'),
                actions: [
                  IconButton(
                    tooltip: 'Select messages',
                    onPressed: canSelect ? () => _startSelecting() : null,
                    icon: const Icon(Icons.checklist),
                  ),
                ],
              ),
        body: Column(
          children: [
            Padding(
              padding: kPagePaddingInsets,
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  OutlinedButton(
                    onPressed: () => _pickDateTime(isStart: true),
                    child: Text(
                        'From: ${getNormalDate(_start)} ${getNormalTime(_start)}'),
                  ),
                  OutlinedButton(
                    onPressed: () => _pickDateTime(isStart: false),
                    child: Text(_endPinned
                        ? 'To: ${getNormalDate(_end)} ${getNormalTime(_end)}'
                        : 'To: Now'),
                  ),
                  if (_endPinned)
                    IconButton(
                      tooltip: 'Set end time to now',
                      onPressed: _loading ? null : _unpinEnd,
                      icon: const Icon(Icons.close),
                    ),
                  FilledButton.icon(
                    onPressed: (_loading ||
                            _retryingAll ||
                            _autoRetrying ||
                            unprocessedCount == 0)
                        ? null
                        : _retryAllUnprocessed,
                    icon: _retryingAll
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.refresh),
                    label: Text(_retryingAll
                        ? 'Retrying $_retryAllDone of $_retryAllTotal'
                        : 'Retry all unprocessed ($unprocessedCount)'),
                  ),
                  FilledButton(
                    onPressed: (_loading || _retryingAll) ? null : _reload,
                    child: const Text('Refresh'),
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Switch(
                        value: _autoRetryEnabled,
                        onChanged: _setAutoRetryEnabled,
                      ),
                      TextButton.icon(
                        onPressed: _editAutoRetryMinutes,
                        icon: const Icon(Icons.edit, size: 16),
                        label: Text('Auto-retry after $_autoRetryMinutes min'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            if (_loading)
              const Expanded(child: Center(child: CircularProgressIndicator()))
            else if (_error != null)
              Expanded(
                child: Center(
                  child: Padding(
                    padding: kPagePaddingInsets,
                    child: Text(
                      _error!,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.red),
                    ),
                  ),
                ),
              )
            else if (_items.isEmpty)
              const Expanded(
                child: Center(
                  child: Text('No received messages in this period'),
                ),
              )
            else
              Expanded(
                child: RefreshIndicator(
                  onRefresh: () => _reload(silent: true),
                  child: ListView.separated(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: kPagePaddingInsets,
                    itemCount: _items.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 8),
                    itemBuilder: (context, i) {
                      final item = _items[i];
                      final unmatched = item.unmatched;
                      final busy = _retrying.contains(item.key);
                      // Red: not processed. Green: processed successfully.
                      // Yellow: combined with another payment of the
                      // customer's (not an error). Purple: processed, then
                      // deleted from History. No border: processed with any
                      // other outcome.
                      final borderColor = unmatched
                          ? Colors.red
                          : item.combined
                              ? kCombinedTransactionColor
                              : item.deleted
                                  ? kDeletedTransactionColor
                                  : item.successful
                                      ? Colors.green
                                      : Colors.transparent;
                      final message = item.message;
                      final selected = _selected.contains(item.key);

                      return GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: _selecting ? () => _toggleSelected(item) : null,
                        onLongPress:
                            _selecting ? null : () => _startSelecting(item),
                        child: Container(
                          decoration: BoxDecoration(
                            color: Theme.of(context).cardColor,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: borderColor,
                              width:
                                  borderColor == Colors.transparent ? 0 : 1.8,
                            ),
                          ),
                          padding: const EdgeInsets.all(12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  if (_selecting)
                                    Checkbox(
                                      value: selected,
                                      onChanged: (_) => _toggleSelected(item),
                                    ),
                                  Expanded(
                                    child: Text(
                                        'Code: ${item.code.isEmpty ? "N/A" : item.code}',
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                            fontWeight: FontWeight.bold)),
                                  ),
                                  Row(
                                    children: [
                                      // Only unprocessed messages can be retried;
                                      // retrying a processed one would resend it.
                                      if (unmatched)
                                        busy
                                            ? const Padding(
                                                padding: EdgeInsets.all(12),
                                                child: SizedBox(
                                                  width: 20,
                                                  height: 20,
                                                  child:
                                                      CircularProgressIndicator(
                                                          strokeWidth: 2),
                                                ),
                                              )
                                            : IconButton(
                                                tooltip: 'Process this message',
                                                onPressed: _retryingAll
                                                    ? null
                                                    : () => _retryOne(item),
                                                icon: const Icon(
                                                    CupertinoIcons.refresh),
                                              ),
                                      if (item.phoneNumber.isNotEmpty)
                                        IconButton(
                                          tooltip: 'Copy number',
                                          onPressed: () {
                                            Clipboard.setData(ClipboardData(
                                                text: item.phoneNumber));
                                            _showSnack(
                                                'Copied ${item.phoneNumber} to clipboard');
                                          },
                                          icon:
                                              const Icon(CupertinoIcons.phone),
                                        ),
                                      IconButton(
                                        tooltip: 'Copy message',
                                        onPressed: () {
                                          if (message.isEmpty) return;
                                          Clipboard.setData(
                                              ClipboardData(text: message));
                                          _showSnack(
                                              'Copied message to clipboard');
                                        },
                                        icon: const Icon(CupertinoIcons.doc),
                                      ),
                                      IconButton(
                                        tooltip: 'Delete message',
                                        onPressed: busy || _retryingAll
                                            ? null
                                            : () => _deleteOne(item),
                                        icon: const Icon(CupertinoIcons.delete,
                                            color: kErrorColor),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                              if (item.phoneNumber.isNotEmpty)
                                Text('Number: ${item.phoneNumber}'
                                    '${item.numberIsMasked ? ' (from My clients)' : ''}')
                              else if (item.numberIsMasked)
                                Text(
                                  'Number: masked (not unmasked yet)',
                                  style: TextStyle(
                                      color: Theme.of(context).hintColor),
                                ),
                              const SizedBox(height: 4),
                              // The unmasked message once the number is known.
                              Text(message),
                              const SizedBox(height: 8),
                              if (item.deleted)
                                Text(
                                  _deletedNote(item),
                                  style: TextStyle(
                                    color: item.combined
                                        ? kCombinedTransactionTextColor
                                        : kDeletedTransactionColor,
                                    fontWeight: FontWeight.w600,
                                  ),
                                )
                              else if (item.combined)
                                Text(
                                  'Combined with another payment of this '
                                  'customer\'s: tx #${item.transaction!['id']} | '
                                  '${item.transaction!['status']} | Ksh '
                                  '${item.transaction!['amount']}. Not an error; '
                                  'not retried.',
                                  style: const TextStyle(
                                    color: kCombinedTransactionTextColor,
                                    fontWeight: FontWeight.w600,
                                  ),
                                )
                              else
                                Text(
                                  item.transaction == null
                                      ? 'No coupled transaction'
                                      : 'Matched tx #${item.transaction!['id']} | ${item.transaction!['status']} | Ksh ${item.transaction!['amount']}',
                                ),
                              if (_autoRetryNote(item) case final note?)
                                Padding(
                                  padding: const EdgeInsets.only(top: 4),
                                  child: Text(
                                    note,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: Theme.of(context).hintColor,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
