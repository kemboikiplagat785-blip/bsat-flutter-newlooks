import 'package:bsat/components/auto_hide_fab.dart';
import 'package:bsat/components/selection_app_bar.dart';
import 'package:flutter/material.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/utils/constants.dart';

class CustomStatusesPage extends StatefulWidget {
  const CustomStatusesPage({super.key});

  @override
  State<CustomStatusesPage> createState() => _CustomStatusesPageState();
}

class _CustomStatusesPageState extends State<CustomStatusesPage> {
  final SQLiteService _sqliteService = SQLiteService();

  List<Map<String, dynamic>> _codes = [];
  bool _loading = true;

  late final List<String> _statusOptions;

  @override
  void initState() {
    super.initState();
    _statusOptions = TransactionStatuses.statuses.values
        // Offer Changed is set by the app itself, never by a USSD reply's
        // wording. Pata More and Pata Twice can be: a custom code can
        // name the reply Safaricom sends for them.
        .where((status) => status != TransactionStatuses.offerChanged)
        .toSet()
        .map((e) => e.toString())
        .toList()
      ..sort();
    _loadCodes();
  }

  Future<void> _loadCodes() async {
    final data = await _sqliteService.getCustomCodes();
    if (!mounted) return;
    setState(() {
      _codes = data;
      _loading = false;
    });
  }

  Future<void> _showEditor({Map<String, dynamic>? item}) async {
    final TextEditingController patternController =
        TextEditingController(text: (item?['pattern'] ?? '').toString());
    String selectedStatus = (item?['transactionStatus'] ?? '').toString();
    bool isCaseSensitive = (item?['isCaseSensitive'] ?? 0) == 1;

    if (selectedStatus.isEmpty && _statusOptions.isNotEmpty) {
      selectedStatus = _statusOptions.first;
    }

    await showDialog(
      context: context,
      builder: (context) {
        return StatefulBuilder(builder: (context, setDialogState) {
          return AlertDialog(
            title: Text(item == null ? 'Add Custom Code' : 'Edit Custom Code'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: patternController,
                    decoration: const InputDecoration(
                      labelText: 'Words to watch out for match',
                      hintText: 'e.g. successfully recommended',
                    ),
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String>(
                    initialValue:
                        selectedStatus.isEmpty ? null : selectedStatus,
                    items: _statusOptions
                        .map(
                          (s) => DropdownMenuItem<String>(
                            value: s,
                            child: Text(s),
                          ),
                        )
                        .toList(),
                    onChanged: (v) {
                      setDialogState(() {
                        selectedStatus = v ?? '';
                      });
                    },
                    decoration:
                        const InputDecoration(labelText: 'Transaction status'),
                  ),
                  const SizedBox(height: 8),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Case sensitive'),
                    value: isCaseSensitive,
                    onChanged: (v) {
                      setDialogState(() {
                        isCaseSensitive = v;
                      });
                    },
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
              ElevatedButton(
                onPressed: () async {
                  final pattern = patternController.text.trim();
                  if (pattern.isEmpty || selectedStatus.isEmpty) return;

                  if (item == null) {
                    await _sqliteService.insertCustomCode(
                      pattern: pattern,
                      transactionStatus: selectedStatus,
                      isCaseSensitive: isCaseSensitive,
                    );
                  } else {
                    await _sqliteService.updateCustomCode(
                      item['id'] as int,
                      pattern: pattern,
                      transactionStatus: selectedStatus,
                      isCaseSensitive: isCaseSensitive,
                    );
                  }

                  if (!context.mounted) return;
                  Navigator.pop(context);
                  await _loadCodes();
                },
                child: const Text('Save'),
              ),
            ],
          );
        });
      },
    );
  }

  Future<void> _deleteCode(int id) async {
    await _sqliteService.deleteCustomCode(id);
    await _loadCodes();
  }

  /// Selection mode: long-press a code, then Select all and Delete.
  bool _selecting = false;
  final Set<int> _selected = {};

  void _toggle(int id) => setState(() {
        _selecting = true;
        if (!_selected.remove(id)) _selected.add(id);
      });

  void _stopSelecting() => setState(() {
        _selecting = false;
        _selected.clear();
      });

  Future<void> _deleteSelected() async {
    final ids = _selected.toList();
    if (!await confirmDeleteSelected(context,
        count: ids.length, what: 'custom codes')) {
      return;
    }
    for (final id in ids) {
      await _sqliteService.deleteCustomCode(id);
    }
    _stopSelecting();
    await _loadCodes();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // Back leaves selection mode first.
      canPop: !_selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _selecting) _stopSelecting();
      },
      child: _buildPage(context),
    );
  }

  Widget _buildPage(BuildContext context) {
    return Scaffold(
      appBar: _selecting
          ? SelectionAppBar(
              selectedCount: _selected.length,
              totalCount: _codes.length,
              onClose: _stopSelecting,
              onSelectAll: () => setState(() {
                _selected.addAll(_codes.map((c) => c['id']).whereType<int>());
              }),
              onDeselectAll: () => setState(_selected.clear),
              onDelete: _deleteSelected,
            )
          : AppBar(
              title: const Text('Custom Codes'),
              actions: [
                IconButton(
                  onPressed: () => _showEditor(),
                  icon: const Icon(Icons.add),
                  tooltip: 'Add',
                ),
              ],
            ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _codes.isEmpty
              ? const Center(child: Text('No custom codes yet'))
              : RefreshIndicator(
                  onRefresh: _loadCodes,
                  child: ListView.separated(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: const EdgeInsets.only(bottom: kPagePadding * 5),
                    itemCount: _codes.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (context, index) {
                      final item = _codes[index];
                      final id = item['id'] as int;
                      return ListTile(
                        onLongPress: () => _toggle(id),
                        onTap: _selecting ? () => _toggle(id) : null,
                        leading: _selecting
                            ? Checkbox(
                                value: _selected.contains(id),
                                onChanged: (_) => _toggle(id),
                              )
                            : null,
                        title: Text((item['pattern'] ?? '').toString()),
                        subtitle: Text(
                          'Status: ${(item['transactionStatus'] ?? '').toString()}'
                          ' • ${((item['isCaseSensitive'] ?? 0) == 1) ? "Case-sensitive" : "Case-insensitive"}',
                        ),
                        trailing: _selecting
                            ? null
                            : Wrap(
                                spacing: 6,
                                children: [
                                  IconButton(
                                    icon: const Icon(Icons.edit),
                                    onPressed: () => _showEditor(item: item),
                                  ),
                                  IconButton(
                                    icon: const Icon(Icons.delete),
                                    onPressed: () =>
                                        _deleteCode(item['id'] as int),
                                  ),
                                ],
                              ),
                      );
                    },
                  ),
                ),
      floatingActionButton: _selecting
          ? null
          : AutoHideFab(
              child: FloatingActionButton(
                onPressed: () => _showEditor(),
                child: const Icon(Icons.add),
              ),
            ),
    );
  }
}
