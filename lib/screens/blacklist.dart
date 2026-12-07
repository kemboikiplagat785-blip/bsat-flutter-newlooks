import 'package:bsat/components/auto_hide_fab.dart';
import 'package:bsat/components/dialogs/blacklist_entry.dart';
import 'package:bsat/components/header.dart';
import 'package:bsat/components/selection_app_bar.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class BlacklistPage extends StatefulWidget {
  const BlacklistPage({super.key});

  @override
  _BlacklistPageState createState() => _BlacklistPageState();
}

class _BlacklistPageState extends State<BlacklistPage> {
  // Sample list of maps containing "number" and "id"
  final _sqliteService = SQLiteService();

  List<Map<String, dynamic>> items = [];

  void getData() async {
    items = await _sqliteService.queryAll('blacklist');
    if (!mounted) return;
    setState(() {});
  }

  void searchList(String query) async {
    if (query.isNotEmpty && query[0] == '0') {
      query = query.substring(1);
    }

    items = await _sqliteService
        .queryCustom('blacklist', 'CAST(number AS TEXT) LIKE ?', ['%$query%']);

    // //print(items.length);
    setState(() {});
  }

  @override
  void initState() {
    super.initState();
    getData();
  }

  Future<void> deleteNumber(int id) async {
    await _sqliteService.deleteStuff(id, 'blacklist');
  }

  /// Selection mode: long-press a number, then Select all and Delete.
  bool _selecting = false;
  final Set<int> _selected = {};

  int? _idOf(Map<String, dynamic> item) =>
      int.tryParse(item['id']?.toString() ?? '');

  void _toggle(Map<String, dynamic> item) {
    final id = _idOf(item);
    if (id == null) return;
    setState(() {
      _selecting = true;
      if (!_selected.remove(id)) _selected.add(id);
    });
  }

  void _stopSelecting() => setState(() {
        _selecting = false;
        _selected.clear();
      });

  Future<void> _deleteSelected() async {
    final ids = _selected.toList();
    if (!await confirmDeleteSelected(context,
        count: ids.length, what: 'numbers')) {
      return;
    }
    for (final id in ids) {
      await deleteNumber(id);
    }
    _stopSelecting();
    getData();
  }

  Future<void> _refresh() async => getData();

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // Back leaves selection mode first.
      canPop: !_selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _selecting) _stopSelecting();
      },
      child: Scaffold(
        appBar: _selecting
            ? SelectionAppBar(
                selectedCount: _selected.length,
                totalCount: items.length,
                onClose: _stopSelecting,
                onSelectAll: () => setState(() {
                  _selected.addAll(items.map(_idOf).whereType<int>());
                }),
                onDeselectAll: () => setState(_selected.clear),
                onDelete: _deleteSelected,
              )
            : null,
        body: Column(
          children: [
            if (!_selecting) header(context, 'Blacklist'),
            Padding(
              padding: kPagePaddingInsets,
              child: TextField(
                decoration: InputDecoration(
                  hintText: 'Search numbers...',
                  prefixIcon: const Icon(Icons.search),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(kBorderRadius),
                    borderSide: BorderSide.none,
                  ),
                  filled: true,
                ),
                onChanged: searchList,
              ),
            ),
            Expanded(
              child: RefreshIndicator(
                onRefresh: _refresh,
                child: ListView.builder(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.fromLTRB(
                      kPagePadding, 0, kPagePadding, kPagePadding * 5),
                  itemCount: items.length,
                  itemBuilder: (context, index) {
                    final item = items[index];
                    final selected = _selected.contains(_idOf(item));
                    return ListTile(
                      onLongPress: () => _toggle(item),
                      onTap: _selecting ? () => _toggle(item) : null,
                      leading: _selecting
                          ? Checkbox(
                              value: selected,
                              onChanged: (_) => _toggle(item),
                            )
                          : null,
                      subtitle: Text('0${item['number']}'),
                      trailing: _selecting
                          ? null
                          : Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                IconButton(
                                  icon: Icon(Icons.copy_all,
                                      color: Theme.of(context).indicatorColor),
                                  onPressed: () async {
                                    await Clipboard.setData(
                                      ClipboardData(text: "0${item['number']}"),
                                    );
                                    if (!context.mounted) return;
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(
                                        content: Text(
                                            '0${item['number']} copied to clipboard'),
                                      ),
                                    );
                                  },
                                ),
                                const SizedBox(width: kPagePadding / 2),
                                IconButton(
                                  icon: const Icon(Icons.delete,
                                      color: kErrorColor),
                                  onPressed: () async {
                                    deleteNumber(item['id']).then(
                                      (value) => getData(),
                                    );
                                  },
                                ),
                              ],
                            ),
                    );
                  },
                ),
              ),
            ),
          ],
        ),
        floatingActionButton: _selecting
            ? null
            : AutoHideFab(
                child: FloatingActionButton(
                  onPressed: () {
                    showBlacklistEntryDialog(context)
                        .then((value) => getData());
                  },
                  child: const Icon(Icons.add),
                ),
              ),
      ),
    );
  }
}
