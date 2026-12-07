// stateful widget called RepliesPage

import 'package:bsat/components/auto_hide_fab.dart';
import 'package:bsat/utils/permission_request.dart';
import 'dart:convert';

import 'package:bsat/components/dialogs/confirm_delete_dialog.dart';
import 'package:bsat/components/dialogs/loading_dialog.dart';
import 'package:bsat/screens/replies/edit_reply.dart';
import 'package:bsat/screens/replies/picture_reply_page.dart';
import 'package:bsat/screens/online_management/lan/lan_data_share_page.dart';
import 'package:bsat/services/lan/lan_messages.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../components/header.dart';
import '../../services/sqlite_service.dart';
import '../../utils/constants.dart';

/// How the My Replies list is ordered.
enum _ReplySort {
  oldest('Oldest first'),
  newest('Newest first'),
  status('By status'),
  amount('By amount'),
  enabledFirst('Enabled first'),
  disabledFirst('Disabled first');

  const _ReplySort(this.label);
  final String label;
}

class RepliesPage extends StatefulWidget {
  const RepliesPage({super.key});

  @override
  _RepliesPageState createState() => _RepliesPageState();
}

class _RepliesPageState extends State<RepliesPage> {
  static const _sortPrefKey = 'replies_sort_order';

  List<Map<String, dynamic>> items = [];
  _ReplySort _sort = _ReplySort.oldest;

  /// Ids of the replies picked in selection mode.
  final Set<int> _selected = {};
  bool _selecting = false;

  final _sqliteService = SQLiteService();

  Future<void> getData() async {
    final rows = await _sqliteService.queryAll('replies');
    final ids = rows.map((r) => r['id'] as int).toSet();
    items = _sorted(rows);
    _selected.retainAll(ids);
    if (items.isEmpty) _selecting = false;

    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _loadSort().then((_) => getData());

    requestSmsPermission();
  }

  Future<void> _loadSort() async {
    final prefs = await SharedPreferences.getInstance();
    final name = prefs.getString(_sortPrefKey);
    _sort = _ReplySort.values.firstWhere(
      (s) => s.name == name,
      orElse: () => _ReplySort.oldest,
    );
  }

  Future<void> _setSort(_ReplySort sort) async {
    setState(() {
      _sort = sort;
      items = _sorted(items);
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_sortPrefKey, sort.name);
  }

  static List<int> _amountsOf(Map<String, dynamic> row) {
    try {
      return (jsonDecode(row['amounts']?.toString() ?? '[]') as List)
          .map((v) => int.tryParse(v.toString()))
          .whereType<int>()
          .toList();
    } catch (_) {
      return const [];
    }
  }

  static String _statusLabel(Map<String, dynamic> row) {
    final status = TransactionStatuses.statuses[row['condition']];
    return status == TransactionStatuses.done
        ? 'transaction-pending-confirmation'
        : '$status';
  }

  List<Map<String, dynamic>> _sorted(List<Map<String, dynamic>> rows) {
    final list = List<Map<String, dynamic>>.of(rows);
    int byId(Map<String, dynamic> a, Map<String, dynamic> b) =>
        (a['id'] as int).compareTo(b['id'] as int);
    // "Any amount" replies sort after replies limited to amounts.
    int minAmount(Map<String, dynamic> r) {
      final amounts = _amountsOf(r);
      return amounts.isEmpty
          ? 1 << 30
          : amounts.reduce((a, b) => a < b ? a : b);
    }

    int enabled(Map<String, dynamic> r) => r['conditionAmount'] == 1 ? 1 : 0;

    switch (_sort) {
      case _ReplySort.oldest:
        list.sort(byId);
      case _ReplySort.newest:
        list.sort((a, b) => byId(b, a));
      case _ReplySort.status:
        list.sort((a, b) {
          final c = _statusLabel(a).compareTo(_statusLabel(b));
          return c != 0 ? c : minAmount(a).compareTo(minAmount(b));
        });
      case _ReplySort.amount:
        list.sort((a, b) {
          final c = minAmount(a).compareTo(minAmount(b));
          return c != 0 ? c : byId(a, b);
        });
      case _ReplySort.enabledFirst:
        list.sort((a, b) {
          final c = enabled(b).compareTo(enabled(a));
          return c != 0 ? c : byId(a, b);
        });
      case _ReplySort.disabledFirst:
        list.sort((a, b) {
          final c = enabled(a).compareTo(enabled(b));
          return c != 0 ? c : byId(a, b);
        });
    }
    return list;
  }

  Future<void> requestSmsPermission() async {
    await Permission.sms.requestSafely();
  }

  Future<void> deleteReply(int id) async {
    await _sqliteService.deleteStuff(id, 'replies');

    getData();
  }

  void _openEditor(int replyId) {
    Navigator.push(
      context,
      CupertinoPageRoute(
        builder: (context) => EditReplyPage(replyId: replyId),
      ),
    ).then((_) => getData());
  }

  void _toggleSelected(int id) {
    setState(() {
      if (!_selected.remove(id)) _selected.add(id);
    });
  }

  void _startSelecting([int? id]) {
    setState(() {
      _selecting = true;
      if (id != null) _selected.add(id);
    });
  }

  void _exitSelecting() {
    setState(() {
      _selecting = false;
      _selected.clear();
    });
  }

  String _idPlaceholders(int count) => List.filled(count, '?').join(',');

  Future<void> _setSelectedEnabled(bool enabled) async {
    if (_selected.isEmpty) return;
    final ids = _selected.toList();
    await _sqliteService.updateStuff(
      {'conditionAmount': enabled ? 1 : 0},
      'id IN (${_idPlaceholders(ids.length)})',
      ids,
      'replies',
    );
    _exitSelecting();
    await getData();
  }

  Future<void> _deleteSelected() async {
    if (_selected.isEmpty) return;
    final count = _selected.length;
    final del = await showConfirmDeleteDialog(
          context,
          title: 'Warning',
          message: count == 1
              ? 'Are you sure you want to delete this reply?'
              : 'Are you sure you want to delete these $count replies?',
        ) ??
        false;
    if (!del || !mounted) return;
    showLoadingDialog(context);
    final ids = _selected.toList();
    await _sqliteService.deleteWhere(
      'replies',
      'id IN (${_idPlaceholders(ids.length)})',
      ids,
    );
    if (mounted) Navigator.pop(context);
    _exitSelecting();
    await getData();
  }

  Widget _headerActions() {
    if (_selecting) {
      final allSelected = items.isNotEmpty && _selected.length == items.length;
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: allSelected ? 'Clear selection' : 'Select all',
            icon: Icon(allSelected ? Icons.deselect : Icons.select_all),
            onPressed: () => setState(() {
              if (allSelected) {
                _selected.clear();
              } else {
                _selected.addAll(items.map((r) => r['id'] as int));
              }
            }),
          ),
          IconButton(
            tooltip: 'Done',
            icon: const Icon(Icons.close),
            onPressed: _exitSelecting,
          ),
        ],
      );
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        PopupMenuButton<_ReplySort>(
          tooltip: 'Sort',
          icon: const Icon(Icons.sort),
          initialValue: _sort,
          onSelected: _setSort,
          itemBuilder: (context) => [
            for (final sort in _ReplySort.values)
              CheckedPopupMenuItem(
                value: sort,
                checked: sort == _sort,
                child: Text(sort.label),
              ),
          ],
        ),
        if (items.isNotEmpty)
          IconButton(
            tooltip: 'Select replies',
            icon: const Icon(Icons.checklist),
            onPressed: () => _startSelecting(),
          ),
        IconButton(
          tooltip: 'Picture for customers',
          icon: const Icon(Icons.add_photo_alternate_outlined),
          onPressed: () => Navigator.of(context).push(
            CupertinoPageRoute(builder: (context) => const PictureReplyPage()),
          ),
        ),
        IconButton(
          tooltip: 'Share / Download',
          icon: const Icon(CupertinoIcons.arrow_up_arrow_down_circle),
          onPressed: () => Navigator.of(context).push(
            CupertinoPageRoute(
              builder: (context) =>
                  const LanDataSharePage(initialDataset: LanDataSets.replies),
            ),
          ),
        ),
      ],
    );
  }

  Widget _selectionBar() {
    final none = _selected.isEmpty;
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.symmetric(
            horizontal: kPagePadding / 2, vertical: kPagePadding / 2),
        color: Theme.of(context).cardColor,
        child: Row(
          children: [
            Padding(
              padding: const EdgeInsets.only(left: kPagePadding / 2),
              child: Text(
                '${_selected.length} selected',
                style: Theme.of(context).textTheme.titleSmall,
              ),
            ),
            const Spacer(),
            IconButton(
              tooltip: 'Enable selected',
              onPressed: none ? null : () => _setSelectedEnabled(true),
              icon: const Icon(Icons.toggle_on_outlined),
            ),
            IconButton(
              tooltip: 'Disable selected',
              onPressed: none ? null : () => _setSelectedEnabled(false),
              icon: const Icon(Icons.toggle_off_outlined),
            ),
            TextButton.icon(
              onPressed: none ? null : _deleteSelected,
              style: TextButton.styleFrom(foregroundColor: kErrorColor),
              icon: const Icon(Icons.delete),
              label: const Text('Delete'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _selecting) _exitSelecting();
      },
      child: Scaffold(
        body: RefreshIndicator(
          onRefresh: getData,
          notificationPredicate: (_) => true,
          child: SingleChildScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.start,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                header(
                  context,
                  _selecting ? 'Select Replies' : 'My Replies',
                  trailing: _headerActions(),
                ),
                Container(
                  padding: kPagePaddingInsets,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(kBorderRadius),
                  ),
                  height: MediaQuery.of(context).size.height * 0.8,
                  child: items.isEmpty
                      ? Center(
                          child: Text(
                            'No replies found. Tap the + button to add a new reply.',
                            style:
                                TextStyle(color: Theme.of(context).hintColor),
                          ),
                        )
                      : ListView.separated(
                          itemCount: items.length,
                          separatorBuilder: (context, index) =>
                              const SizedBox(height: kPagePadding / 2),
                          itemBuilder: (context, index) =>
                              _replyTile(items[index]),
                        ),
                ),
                const SizedBox(height: kPagePadding * 2),
              ],
            ),
          ),
        ),
        bottomNavigationBar: _selecting ? _selectionBar() : null,
        floatingActionButton: _selecting
            ? null
            : AutoHideFab(
                child: FloatingActionButton(
                  onPressed: () => _openEditor(-1),
                  child: const Icon(Icons.add),
                ),
              ),
      ),
    );
  }

  Widget _replyTile(Map<String, dynamic> item) {
    final id = item['id'] as int;
    final amounts = _amountsOf(item);
    final isSelected = _selected.contains(id);

    return ListTile(
      tileColor: isSelected
          ? kPrimaryColor.withValues(alpha: 0.15)
          : Theme.of(context).cardColor,
      // Tap anywhere on the reply to edit it; long-press to start selecting.
      onTap: () => _selecting ? _toggleSelected(id) : _openEditor(id),
      onLongPress: () => _selecting ? _toggleSelected(id) : _startSelecting(id),
      leading: _selecting
          ? Checkbox(
              value: isSelected,
              onChanged: (_) => _toggleSelected(id),
            )
          : Switch(
              value: item['conditionAmount'] == 1,
              onChanged: (bool newValue) async {
                await _sqliteService.updateStuff(
                  {'conditionAmount': newValue ? 1 : 0},
                  'id = ?',
                  [id],
                  'replies',
                );
                getData();
              },
            ),
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            _statusLabel(item),
            style: const TextStyle(fontSize: 14),
          ),
          Container(
            padding: kPagePaddingInsets / 4,
            decoration: BoxDecoration(
              color: Theme.of(context).cardColor,
              borderRadius: BorderRadius.circular(4),
            ),
            child: Text(
              amounts.isNotEmpty
                  ? 'Amounts: ${amounts.join(", ")}'
                  : 'Any amount',
              style: const TextStyle(fontSize: 12),
            ),
          ),
          const SizedBox(height: kPagePadding / 2),
        ],
      ),
      subtitle: Text('${item['reply']}'),
      trailing: _selecting
          ? null
          : IconButton(
              tooltip: 'Delete reply',
              icon: const Icon(Icons.delete, color: kErrorColor, size: 18),
              onPressed: () async {
                final del = await showConfirmDeleteDialog(
                      context,
                      title: 'Warning',
                      message: 'Are you sure you want to delete this reply?',
                    ) ??
                    false;
                if (del && mounted) {
                  showLoadingDialog(context);
                  await _sqliteService.deleteStuff(id, 'replies');
                  await getData();
                  if (mounted) Navigator.pop(context);
                }
              },
            ),
    );
  }
}
