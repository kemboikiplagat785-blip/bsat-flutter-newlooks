import '../../components/dialogs/progress_dialog.dart';
import 'dart:async';
import 'package:bsat/components/dialogs/confirm_delete_dialog.dart';
import 'package:bsat/components/dialogs/forward_text.dart';
import 'package:bsat/components/transaction_list_item.dart';
import 'package:bsat/controllers/transaction_controller.dart';
import 'package:bsat/screens/online_management/search_device.dart';
import 'package:bsat/services/backend_service.dart';
import 'package:bsat/services/forwarding_transport_selection.dart';
import 'package:bsat/services/lan/lan_local_identity.dart';
import 'package:bsat/services/lan/lan_peer_store.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/services/sms_sevice.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/utils/date_ops.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:bsat/utils/ui.dart';
import 'package:infinite_scroll_pagination/infinite_scroll_pagination.dart';
import 'package:bsat/components/dialogs/change_category_dialog.dart';
import '../../components/dialogs/confirmation_dialog.dart';
import '../../components/dialogs/loading_dialog.dart';
import '../../components/tool_button.dart';
import '../../components/dialogs/till_done_dialogue.dart';
import '../../utils/constants.dart';
import '../../utils/forwarding_job_id.dart';
import '../../utils/forwarding_mode.dart';
import '../../utils/transaction_categories.dart';

enum _SelectionMenuAction {
  retry,
  delete,
  schedule,
  changeCategory,
  range,
  toggleSelectAll,
  forwardAllOnline,
  forwardAllOffline,
  forwardAllLan,
}

class TransactionHistoryPage extends StatefulWidget {
  final String? query;
  final bool isDashboard;

  const TransactionHistoryPage(
      {super.key, this.query, this.isDashboard = false});

  @override
  State<TransactionHistoryPage> createState() => _TransactionHistoryPageState();
}

class _TransactionHistoryPageState extends State<TransactionHistoryPage> {
  static const int _pageSize = 12;
  String date = getNormalDate(DateTime.now());

  Set<int> _selectedTransactionIds = {};
  bool _selectionMode = false;
  bool _isRangeSelectMode = false;
  int? _lastSelectedVisibleIndex;

  // Performance Fix: Removed redundant _transactionList to save RAM
  int _successfulConfirmedCount = 0,
      _successfulPendingCount = 0,
      _failedCount = 0,
      _secondAttemptCount = 0,
      _blacklistedCount = 0,
      _forwardedCount = 0,
      _forwardedPendingCount = 0,
      _forwardedConfirmedCount = 0,
      _unavailableOfferCount = 0,
      _pausedCount = 0,
      _offerChangedCount = 0,
      _advancedCount = 0,
      _okoaCount = 0,
      _maskedCount = 0,
      _pataMoreCount = 0,
      _pataTwiceCount = 0;

  /// The sub categories of Pata More or Pata Twice (whichever is shown):
  /// their amounts on the selected date, and the one chosen (null for all).
  List<({int amount, int count})> _pataMoreAmounts = [];
  int? _pataMoreAmount;

  final _pagingController = PagingController<int, dynamic>(firstPageKey: 0);
  final _searchBarController = TextEditingController();
  final ScrollController _scrollController = ScrollController();

  var selectedDate = DateTime.now();
  String query = "";
  String? _statusFilter;
  Timer? _debounce; // Performance Fix: For search
  var databaseHelper = SQLiteService();

  @override
  void initState() {
    super.initState();
    query = widget.query ?? "";
    final category = TransactionCategory.forQuery(query);
    if (category != null) {
      query = category.key;
      _statusFilter = category.key;
    }
    _searchBarController.text = query;
    _pagingController.addPageRequestListener((pageKey) => _fetchPage(pageKey));
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _scrollController.dispose();
    _pagingController.dispose();
    _searchBarController.dispose();
    super.dispose();
  }

  // Performance Fix: Use Future.wait to run all 10 count queries in parallel
  // rather than one-after-another. This is much faster on low-end devices.
  Future<void> _getCounts() async {
    final dateStr = getNormalDate(selectedDate);
    Future<int> count(TransactionCategory category) =>
        databaseHelper.getCount('transactions',
            appendQuery: 'WHERE ${category.onDate(dateStr)}');
    final results = await Future.wait([
      count(TransactionCategory.confirmed),
      count(TransactionCategory.successfulPending),
      count(TransactionCategory.error),
      count(TransactionCategory.secondAttempt),
      count(TransactionCategory.blacklisted),
      count(TransactionCategory.forwarded),
      count(TransactionCategory.forwardedPending),
      count(TransactionCategory.forwardedConfirmed),
      count(TransactionCategory.unavailableOffer),
      count(TransactionCategory.paused),
      count(TransactionCategory.okoa),
      count(TransactionCategory.advanced),
      count(TransactionCategory.masked),
      count(TransactionCategory.pataMore),
      count(TransactionCategory.offerChanged),
      count(TransactionCategory.pataTwice),
    ]);
    final subCategory = _subCategory;
    final pataMoreAmounts = subCategory == null
        ? <({int amount, int count})>[]
        : await databaseHelper.categoryAmounts(subCategory, dateStr);

    if (!mounted) return;
    final chosenAmountIsGone = _pataMoreAmount != null &&
        pataMoreAmounts.every((entry) => entry.amount != _pataMoreAmount);
    setState(() {
      _pataMoreAmounts = pataMoreAmounts;
      if (chosenAmountIsGone) _pataMoreAmount = null;
      _successfulConfirmedCount = results[0];
      _successfulPendingCount = results[1];
      _failedCount = results[2];
      _secondAttemptCount = results[3];
      _blacklistedCount = results[4];
      _forwardedCount = results[5];
      _forwardedPendingCount = results[6];
      _forwardedConfirmedCount = results[7];
      _unavailableOfferCount = results[8];
      _pausedCount = results[9];
      _okoaCount = results[10];
      _advancedCount = results[11];
      _maskedCount = results[12];
      _pataMoreCount = results[13];
      _offerChangedCount = results[14];
      _pataTwiceCount = results[15];
    });
    if (chosenAmountIsGone) _pagingController.refresh();
  }

  /// How many transactions each category has on the selected date.
  Map<TransactionCategory, int> get _categoryCounts => {
        TransactionCategory.confirmed: _successfulConfirmedCount,
        TransactionCategory.advanced: _advancedCount,
        TransactionCategory.successfulPending: _successfulPendingCount,
        TransactionCategory.forwarded: _forwardedCount,
        TransactionCategory.forwardedPending: _forwardedPendingCount,
        TransactionCategory.forwardedConfirmed: _forwardedConfirmedCount,
        TransactionCategory.okoa: _okoaCount,
        TransactionCategory.unavailableOffer: _unavailableOfferCount,
        TransactionCategory.secondAttempt: _secondAttemptCount,
        TransactionCategory.pataMore: _pataMoreCount,
        TransactionCategory.pataTwice: _pataTwiceCount,
        TransactionCategory.paused: _pausedCount,
        TransactionCategory.offerChanged: _offerChangedCount,
        TransactionCategory.blacklisted: _blacklistedCount,
        TransactionCategory.error: _failedCount,
        TransactionCategory.masked: _maskedCount,
      };

  int _countOf(Iterable<TransactionCategory> categories) => categories.fold(
      0, (total, category) => total + (_categoryCounts[category] ?? 0));

  /// One checkbox per History category, for the Retry and Delete options.
  List<Widget> _categoryCheckboxes(
    Set<TransactionCategory> selected,
    StateSetter setState,
  ) {
    return [
      for (final category in TransactionCategory.all)
        CheckboxListTile(
          value: selected.contains(category),
          onChanged: (bool? value) => setState(() {
            if (value == true) {
              selected.add(category);
            } else {
              selected.remove(category);
            }
          }),
          title: Text('${category.label} (${_categoryCounts[category] ?? 0})'),
        ),
    ];
  }

  /// The category History is filtered to when it has sub categories by
  /// amount (Pata More, Pata Twice); null otherwise.
  TransactionCategory? get _subCategory => switch (_statusFilter) {
        TransactionStatuses.pataMore => TransactionCategory.pataMore,
        TransactionStatuses.pataTwice => TransactionCategory.pataTwice,
        _ => null,
      };

  Widget _buildPataMoreAmounts() {
    Widget chip(String label, int? amount) => Padding(
          padding: const EdgeInsets.only(right: kPagePadding / 2),
          child: ChoiceChip(
            label: Text(label),
            selected: _pataMoreAmount == amount,
            onSelected: (_) {
              setState(() => _pataMoreAmount = amount);
              reloadForNewDate();
            },
          ),
        );
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.only(
        left: kPagePadding,
        top: kPagePadding / 2,
        right: kPagePadding,
      ),
      child: Row(
        children: [
          chip('All (${_categoryCounts[_subCategory] ?? 0})', null),
          for (final entry in _pataMoreAmounts)
            chip('Ksh ${entry.amount} (${entry.count})', entry.amount),
        ],
      ),
    );
  }

  Future<void> _fetchPage(int pageKey) async {
    try {
      List<dynamic> newItems;
      final category = TransactionCategory.forQuery(_statusFilter);
      if (category != null) {
        // The transactions the category's count covers: its statuses, on
        // the selected date.
        final pataMoreAmount =
            category == _subCategory ? _pataMoreAmount : null;
        newItems = await databaseHelper.queryCustom(
          'transactions',
          '(${category.where}) AND date = ?'
              '${pataMoreAmount == null ? '' : ' AND amount = ?'}',
          [
            getNormalDate(selectedDate),
            if (pataMoreAmount != null) pataMoreAmount,
          ],
          limit: _pageSize,
          offset: pageKey,
          orderBy: 'timeStamp DESC',
        );
      } else if (query.isNotEmpty) {
        newItems = await databaseHelper.querySearch('transactions', query,
            limit: _pageSize, offset: pageKey, orderBy: 'timeStamp DESC');
      } else {
        newItems = await databaseHelper.queryDay(
            'transactions', getNormalDate(selectedDate),
            limit: _pageSize, offset: pageKey, orderBy: 'timeStamp DESC');
      }

      if (pageKey == 0) _getCounts();

      final isLastPage = newItems.length < _pageSize;
      if (isLastPage) {
        _pagingController.appendLastPage(newItems);
      } else {
        final nextPageKey = pageKey + newItems.length;
        _pagingController.appendPage(newItems, nextPageKey);
      }
    } catch (error) {
      _pagingController.error = error;
    }
  }

  // Performance Fix: Use refresh() instead of manual list clearing
  void reloadForNewDate() {
    _resetSelectionState();
    _pagingController.refresh();
  }

  void _clearSelectionState() {
    _selectionMode = false;
    _isRangeSelectMode = false;
    _lastSelectedVisibleIndex = null;
    _selectedTransactionIds.clear();
  }

  void _resetSelectionState() {
    if (!mounted) return;
    setState(_clearSelectionState);
  }

  void _selectRangeByVisibleIndex(int currentIndex) {
    final anchor = _lastSelectedVisibleIndex;
    final items = _pagingController.itemList;
    if (anchor == null || items == null || items.isEmpty) return;

    final start = anchor < currentIndex ? anchor : currentIndex;
    final end = anchor > currentIndex ? anchor : currentIndex;

    for (int i = start; i <= end; i++) {
      if (i >= 0 && i < items.length) {
        _selectedTransactionIds.add(items[i]['id'] as int);
      }
    }

    _isRangeSelectMode = false;
    _lastSelectedVisibleIndex = currentIndex;
  }

  Future<void> _selectDate(BuildContext context) async {
    final DateTime? picked = await showDatePicker(
        context: context,
        initialDate: selectedDate,
        firstDate: DateTime(2015, 8),
        lastDate: DateTime(2101));
    if (picked != null) {
      setState(() {
        selectedDate = picked;
        date = getNormalDate(selectedDate);
        _pataMoreAmount = null;
      });
      reloadForNewDate();
    }
  }

  @override
  Widget build(BuildContext context) {
    var textTheme = Theme.of(context).textTheme;
    return WillPopScope(
      onWillPop: () async {
        if (_selectionMode) {
          _resetSelectionState();
          return false;
        }
        return true;
      },
      child: Scaffold(
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Header
            Padding(
              padding: EdgeInsets.fromLTRB(
                  12, MediaQuery.paddingOf(context).top + 10, 12, 2),
              child: Row(
                children: [
                  if (!widget.isDashboard || _selectionMode) ...[
                    Material(
                      color: Theme.of(context)
                          .colorScheme
                          .onSurface
                          .withValues(alpha: 0.07),
                      shape: const CircleBorder(),
                      clipBehavior: Clip.antiAlias,
                      child: IconButton(
                        tooltip: _selectionMode ? 'Cancel selection' : 'Back',
                        onPressed: _selectionMode
                            ? _resetSelectionState
                            : () => Navigator.of(context).pop(),
                        icon: Icon(
                            _selectionMode
                                ? CupertinoIcons.xmark
                                : CupertinoIcons.back,
                            size: 20),
                      ),
                    ),
                    const SizedBox(width: 12),
                  ] else
                    const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                        _selectionMode
                            ? (_isRangeSelectMode
                                ? 'Select range: tap another item'
                                : '${_selectedTransactionIds.length} selected')
                            : 'History',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.titleLarge
                            ?.copyWith(fontSize: _selectionMode ? 15.5 : 21)),
                  ),
                  if (_selectionMode)
                    Row(
                      children: [
                        IconButton(
                          icon: const Icon(CupertinoIcons.arrow_2_circlepath),
                          tooltip: 'Retry',
                          onPressed: _handleRetrySelected,
                        ),
                        IconButton(
                          icon: const Icon(CupertinoIcons.trash),
                          tooltip: 'Delete',
                          onPressed: _handleDeleteSelected,
                        ),
                        // select all
                        IconButton(
                          icon: const Icon(Icons.select_all),
                          tooltip: 'Select all visible',
                          onPressed: () {
                            setState(() {
                              final allVisibleSelected =
                                  _selectedTransactionIds.length ==
                                      (_pagingController.itemList?.length ?? 0);
                              if (allVisibleSelected) {
                                _clearSelectionState();
                              } else {
                                _selectedTransactionIds =
                                    (_pagingController.itemList ?? [])
                                        .map((e) => e['id'] as int)
                                        .toSet();
                                _selectionMode =
                                    _selectedTransactionIds.isNotEmpty;
                                _isRangeSelectMode = false;
                                _lastSelectedVisibleIndex =
                                    _selectedTransactionIds.isNotEmpty
                                        ? 0
                                        : null;
                              }
                            });
                          },
                        ),
                        _buildSelectionActions()
                      ],
                    )
                  else
                    _buildDateButton(textTheme),
                ],
              ),
            ),
            // Search Bar with Debounce
            Padding(
              padding:
                  const EdgeInsets.fromLTRB(kPagePadding, 12, kPagePadding, 14),
              child: TextField(
                controller: _searchBarController,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  hintText: 'Search messages, numbers, ...',
                  prefixIcon: const Icon(CupertinoIcons.search, size: 19),
                  suffixIcon: IconButton(
                      tooltip: 'Clear search and filters',
                      icon: const Icon(CupertinoIcons.xmark_circle_fill,
                          size: 19),
                      onPressed: () {
                        _searchBarController.clear();
                        setState(() {
                          query = "";
                          _statusFilter = null;
                          _pataMoreAmount = null;
                        });
                        reloadForNewDate();
                      }),
                ),
                onChanged: (value) {
                  if (_debounce?.isActive ?? false) _debounce!.cancel();
                  _debounce = Timer(const Duration(milliseconds: 500), () {
                    setState(() {
                      query = value;
                      _statusFilter = null;
                      _pataMoreAmount = null;
                    });
                    reloadForNewDate();
                  });
                },
              ),
            ),
            // Tool Buttons (Exact original UI)
            _buildToolButtons(),
            if (_subCategory != null) _buildPataMoreAmounts(),
            // Action Text Buttons
            _buildOptionLinks(),
            // The List (Optimized)
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(right: 4),
                child: RefreshIndicator(
                  onRefresh: () async {
                    await _getCounts();
                    _pagingController.refresh();
                  },
                  child: RawScrollbar(
                    controller: _scrollController,
                    thumbVisibility: true,
                    interactive: true,
                    thickness: 6,
                    radius: const Radius.circular(12),
                    thumbColor: kPrimaryColor.withValues(alpha: 0.7),
                    child: PagedListView<int, dynamic>.separated(
                      pagingController: _pagingController,
                      scrollController: _scrollController,
                      padding: const EdgeInsets.fromLTRB(
                          kPagePadding, 4, kPagePadding - 4, 32),
                      separatorBuilder: (_, index) => const SizedBox.shrink(),
                      builderDelegate: PagedChildBuilderDelegate<dynamic>(
                        itemBuilder: (context, transaction, index) {
                          final id = transaction['id'] as int;
                          final isSelected =
                              _selectedTransactionIds.contains(id);
                          return RepaintBoundary(
                            // Performance Fix: Stops unnecessary UI repainting
                            child: GestureDetector(
                              onLongPress: () => setState(() {
                                _selectionMode = true;
                                _selectedTransactionIds.add(id);
                                _isRangeSelectMode = false;
                                _lastSelectedVisibleIndex = index;
                              }),
                              onTap: () {
                                if (_selectionMode) {
                                  setState(() {
                                    if (_isRangeSelectMode) {
                                      _selectRangeByVisibleIndex(index);
                                    } else {
                                      isSelected
                                          ? _selectedTransactionIds.remove(id)
                                          : _selectedTransactionIds.add(id);
                                      _lastSelectedVisibleIndex = index;
                                    }
                                    if (_selectedTransactionIds.isEmpty) {
                                      _clearSelectionState();
                                    }
                                  });
                                }
                              },
                              child: Container(
                                decoration: BoxDecoration(
                                  color: isSelected
                                      ? kIndigoColor.withValues(alpha: 0.16)
                                      : null,
                                  borderRadius: BorderRadius.circular(18),
                                ),
                                child: Row(
                                  children: [
                                    if (_selectionMode)
                                      Checkbox(
                                          value: isSelected,
                                          onChanged: (checked) {
                                            setState(() {
                                              checked == true
                                                  ? _selectedTransactionIds
                                                      .add(id)
                                                  : _selectedTransactionIds
                                                      .remove(id);
                                              if (checked == true) {
                                                _lastSelectedVisibleIndex =
                                                    index;
                                              }
                                              if (_selectedTransactionIds
                                                  .isEmpty) {
                                                _clearSelectionState();
                                              }
                                            });
                                          }),
                                    Expanded(
                                      child: transactionListItem(
                                          context,
                                          transaction['number'],
                                          transaction['amount'],
                                          transaction['status'],
                                          transaction['ussdReply'],
                                          transaction['date'],
                                          transaction['time'],
                                          transaction['id'],
                                          transaction['ussdDialed'],
                                          transaction['source'],
                                          transaction['simSubId'],
                                          transaction['canRetry'] ?? 0,
                                          selectionMode: _selectionMode,
                                          transaction["ussdReply"],
                                          destinationDeviceName: transaction[
                                                  'forwardingRecipientDeviceName']
                                              ?.toString(),
                                          transactionId:
                                              transaction['transactionId']
                                                  ?.toString()),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // --- Helper Methods to keep build() clean without losing original UI ---

  Widget _buildSelectionActions() {
    final allVisibleSelected = _selectedTransactionIds.length ==
        (_pagingController.itemList?.length ?? 0);

    return PopupMenuButton<_SelectionMenuAction>(
      icon: const Icon(Icons.menu),
      onSelected: (action) async {
        switch (action) {
          case _SelectionMenuAction.retry:
            await _handleRetrySelected();
            break;
          case _SelectionMenuAction.delete:
            await _handleDeleteSelected();
            break;
          case _SelectionMenuAction.schedule:
            await _handleScheduleSelected();
            break;
          case _SelectionMenuAction.changeCategory:
            await _handleChangeCategorySelected();
            break;
          case _SelectionMenuAction.forwardAllOnline:
            await _handleForwardAllOnlineSelected();
            break;
          case _SelectionMenuAction.forwardAllOffline:
            await _handleForwardAllOfflineSelected();
            break;
          case _SelectionMenuAction.forwardAllLan:
            await _handleForwardAllLanSelected();
            break;
          case _SelectionMenuAction.range:
            setState(() {
              _isRangeSelectMode = true;
            });
            break;
          case _SelectionMenuAction.toggleSelectAll:
            setState(() {
              if (allVisibleSelected) {
                _clearSelectionState();
              } else {
                _selectedTransactionIds = (_pagingController.itemList ?? [])
                    .map((e) => e['id'] as int)
                    .toSet();
                _selectionMode = _selectedTransactionIds.isNotEmpty;
                _isRangeSelectMode = false;
                _lastSelectedVisibleIndex =
                    _selectedTransactionIds.isNotEmpty ? 0 : null;
              }
            });
            break;
        }
      },
      itemBuilder: (context) => [
        PopupMenuItem(
          value: _SelectionMenuAction.range,
          enabled: _selectedTransactionIds.isNotEmpty,
          child: const Text('Range'),
        ),
        const PopupMenuItem(
          value: _SelectionMenuAction.schedule,
          child: Text('Schedule selected'),
        ),
        const PopupMenuItem(
          value: _SelectionMenuAction.changeCategory,
          child: Text('Change category'),
        ),
        const PopupMenuItem(
          value: _SelectionMenuAction.forwardAllOnline,
          child: Text('Forward all online'),
        ),
        const PopupMenuItem(
          value: _SelectionMenuAction.forwardAllOffline,
          child: Text('Forward all offline'),
        ),
        const PopupMenuItem(
          value: _SelectionMenuAction.forwardAllLan,
          child: Text('Forward all LAN'),
        ),
        PopupMenuItem(
          value: _SelectionMenuAction.toggleSelectAll,
          child: Text(allVisibleSelected
              ? 'Clear selected visible'
              : 'Select all visible'),
        ),
      ],
    );
  }

  Future<List<Map<String, dynamic>>> _getSelectedTransactions() async {
    final selectedIds = _selectedTransactionIds.toList()..sort();
    if (selectedIds.isEmpty) return [];

    final placeholders = List.filled(selectedIds.length, '?').join(', ');
    return databaseHelper.queryCustom(
      'transactions',
      'id IN ($placeholders)',
      selectedIds,
      orderBy: 'id ASC',
    );
  }

  int? _toInt(dynamic value) {
    if (value == null) return null;
    if (value is int) return value;
    return int.tryParse(value.toString());
  }

  // Future<int?> _resolveOfflineForwardNumber(int amount) async {
  //   final matches = await databaseHelper.queryCustom(
  //     'forwarded',
  //     '(amounts LIKE ? OR amounts LIKE ? OR amounts LIKE ? OR amounts LIKE ?)',
  //     [
  //       '[$amount,%',
  //       '%,$amount,%',
  //       '%,$amount]',
  //       '[$amount]',
  //     ],
  //     limit: 1,
  //   );
  //
  //   if (matches.isEmpty) return null;
  //   return _toInt(matches.first['numberToReceive']);
  // }

  Future<void> _handleForwardAllOfflineSelected() async {
    if (_selectedTransactionIds.isEmpty) return;

    final confirm = await confirmationDialog(
      context,
      'Forward ${_selectedTransactionIds.length} selected transaction(s) offline?',
    );
    if (confirm != true || !mounted) return;

    // Ask for the number before anything is sent; cancelling sends nothing.
    final entered = await showForwardTextDialog(context, 0);
    if (entered == null || !mounted) return;
    final number = normalizeKenyanMobileNumber(entered);
    if (number == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text('"$entered" is not a valid phone number. '
                'Nothing was sent.')),
      );
      return;
    }

    showLoadingDialog(context, text: 'Forwarding offline...');

    int forwarded = 0;
    int skipped = 0;
    int failed = 0;

    try {
      final transactions = await _getSelectedTransactions();

      for (final transaction in transactions) {
        final message = (transaction['initialMessage'] ?? '').toString().trim();
        if (message.isEmpty) {
          skipped++;
          continue;
        }

        final amount = _toInt(transaction['amount']) ?? 0;
        final trimmedMessage = message.substring(
          0,
          message.length > 160 ? 160 : message.length,
        );

        final handoffResult = await sendEvenInBackground(
          '254$number',
          trimmedMessage,
        );
        final status = offlineForwardingStatusForHandoff(handoffResult);
        if (status == null) {
          failed++;
          continue;
        }

        await TransactionController().dontProcess(
          message,
          (transaction['transactionId'] ?? '').toString(),
          _toInt(transaction['number']) ?? 0,
          (transaction['ussdDialed'] ?? '').toString(),
          amount,
          _toInt(transaction['simSubId']) ?? 0,
          status: status,
          source: (transaction['source'] ?? 'bingwa').toString(),
          canRetry: (transaction['canRetry'] ?? 0) == 1,
          id: _toInt(transaction['id']),
          reply: 'Forwarded to 0$number',
        );

        forwarded++;
      }
    } finally {
      if (mounted && Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
    }

    if (!mounted) return;
    _resetSelectionState();
    reloadForNewDate();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
          content: Text('Forwarded $forwarded transaction(s). '
              'Failed $failed. Skipped $skipped.')),
    );
  }

  Future<void> _handleForwardAllOnlineSelected() async {
    if (_selectedTransactionIds.isEmpty) return;

    final device = await Navigator.of(context).push<Map<String, dynamic>>(
      MaterialPageRoute(builder: (context) => const SearchDevicePage()),
    );
    if (device == null || !mounted) return;

    final recipientDeviceName = (device['device_name'] ?? '').toString().trim();
    if (recipientDeviceName.isEmpty) return;

    final confirmed = await confirmationDialog(
      context,
      'Forward ${_selectedTransactionIds.length} selected transaction(s) to $recipientDeviceName?',
    );
    if (confirmed != true) return;

    final senderDeviceName =
        await SharedPreferencesService().getDeviceName() ?? 'Unknown Device';

    // The destination's transport decides how these jobs are sent; a LAN
    // destination is never sent online.
    final manualTransport = await resolveManualForwardingTransport(
      sqliteService: SQLiteService(),
      deviceId: device['device_id']?.toString() ?? '',
      deviceName: recipientDeviceName,
    );
    if (!mounted) return;
    if (manualTransport == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text('Could not determine how to reach '
                '$recipientDeviceName. Nothing was sent.')),
      );
      return;
    }
    if (manualTransport == ForwardingTransportKind.lan) {
      await _forwardSelectedOverLan(recipientDeviceName, senderDeviceName);
      return;
    }

    showLoadingDialog(context, text: 'Forwarding online...');

    int forwarded = 0;
    int failed = 0;
    int alreadyReceived = 0;
    final reforwardGuard = TransactionController();

    try {
      final transactions = await _getSelectedTransactions();

      for (final transaction in transactions) {
        final message = (transaction['initialMessage'] ?? '').toString().trim();
        final rowId = _toInt(transaction['id']);
        // A job its destination already received is never sent again as a
        // new job.
        if (rowId != null &&
            await reforwardGuard.manualReforwardRefusal(rowId) != null) {
          alreadyReceived++;
          continue;
        }

        final forwardingJobId = ForwardingJobId.generate(
          mpesaCode: (transaction['transactionId'] ?? '').toString(),
        );
        debugPrint(
          'FORWARDED SMS JOB CREATED: '
          'transactionId=${transaction['transactionId'] ?? ''}, '
          'forwardingJobId=$forwardingJobId',
        );

        if (message.isEmpty) {
          failed++;
          continue;
        }

        try {
          int? txId = await TransactionController().dontProcess(
            message,
            (transaction['transactionId'] ?? '').toString(),
            _toInt(transaction['number']) ?? 0,
            (transaction['ussdDialed'] ?? '').toString(),
            _toInt(transaction['amount']) ?? 0,
            _toInt(transaction['simSubId']) ?? 0,
            status: TransactionStatuses.forwardedPending,
            source: (transaction['source'] ?? 'bingwa').toString(),
            canRetry: (transaction['canRetry'] ?? 0) == 1,
            id: _toInt(transaction['id']),
            reply: 'Forwarded to $recipientDeviceName',
            forwardingJobId: forwardingJobId,
            forwardingTransport: ForwardingTransportKind.online.name,
          );
          final storedRows = txId == null
              ? <Map<String, dynamic>>[]
              : await SQLiteService().queryCustom(
                  'transactions',
                  'id = ?',
                  [txId],
                  columns: ['id', 'forwardingJobId'],
                );
          debugPrint(
            'FORWARDED SMS STORED: '
            'localTransactionId=$txId, row=$storedRows',
          );

          debugPrint(
            'FORWARDED SMS SEND: '
            'transactionId=$txId, forwardingJobId=$forwardingJobId, '
            'sender=$senderDeviceName, recipient=$recipientDeviceName',
          );
          final result = await BackendService().post(
            '/api/fcm/send-secure',
            body: {
              'title': 'BSAT Online Forwarding',
              'body': message,
              'senderDeviceName': senderDeviceName,
              'recipientDeviceName': recipientDeviceName,
              'data': {
                'type': 'forwarded_sms',
                'body': message,
                'title': 'Forwarded Message',
                'transactionId': txId,
                'forwardingJobId': forwardingJobId,
                'forwardingStatus': ForwardingJobStatuses.pending,
                'senderDeviceName': senderDeviceName,
                'recipientDeviceName': recipientDeviceName,
              },
            },
          );

          if (result['success'] != true) {
            failed++;
            continue;
          }

          forwarded++;
        } catch (_) {
          failed++;
        }
      }
    } finally {
      if (mounted && Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
    }

    if (!mounted) return;
    _resetSelectionState();
    reloadForNewDate();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
          content: Text('Forwarded $forwarded transaction(s). Failed $failed.'
              '${alreadyReceived == 0 ? '' : ' Not sent (already received): $alreadyReceived.'}')),
    );
  }

  /// Bulk forward to a trusted LAN device the user picks. Needs no Online
  /// account: the sender is this phone's forwarding name (its Online name,
  /// else its local LAN name), and the jobs go over LAN only.
  Future<void> _handleForwardAllLanSelected() async {
    if (_selectedTransactionIds.isEmpty) return;

    List<LanPeer> peers = const [];
    try {
      peers = await LanPeerStore().all();
    } catch (_) {}
    final names = <String>{
      for (final peer in peers)
        if (peer.isTrusted && peer.deviceName.trim().isNotEmpty)
          peer.deviceName.trim(),
    }.toList()
      ..sort();
    if (!mounted) return;
    if (names.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('No paired LAN device. Pair one in Forward SMS → '
                'LAN first. Nothing was sent.')),
      );
      return;
    }

    final recipientDeviceName = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('Forward over LAN to'),
        children: [
          for (final name in names)
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop(name),
              child: Row(
                children: [
                  const Icon(Icons.wifi, size: 18),
                  const SizedBox(width: kPagePadding / 2),
                  Expanded(child: Text(name)),
                ],
              ),
            ),
        ],
      ),
    );
    if (recipientDeviceName == null || !mounted) return;

    final confirmed = await confirmationDialog(
      context,
      'Forward ${_selectedTransactionIds.length} selected transaction(s) to '
      '$recipientDeviceName over LAN?',
    );
    if (confirmed != true || !mounted) return;

    final senderDeviceName = (await forwardingDeviceName() ?? '').trim();
    if (!mounted) return;
    if (senderDeviceName.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('Name this phone in Forward SMS → LAN first. '
                'Nothing was sent.')),
      );
      return;
    }
    await _forwardSelectedOverLan(recipientDeviceName, senderDeviceName);
  }

  /// Bulk forward to a LAN destination: the same jobs as the Online bulk
  /// forward, sent only over LAN. A job counts as forwarded only when the
  /// destination durably acknowledged receipt.
  Future<void> _forwardSelectedOverLan(
    String recipientDeviceName,
    String senderDeviceName,
  ) async {
    showLoadingDialog(context, text: 'Forwarding over LAN...');
    int forwarded = 0;
    int failed = 0;
    int alreadyReceived = 0;
    try {
      final controller = TransactionController();
      final transactions = await _getSelectedTransactions();
      for (final transaction in transactions) {
        final message = (transaction['initialMessage'] ?? '').toString().trim();
        if (message.isEmpty) {
          failed++;
          continue;
        }
        final rowId = _toInt(transaction['id']);
        if (rowId != null &&
            await controller.manualReforwardRefusal(rowId) != null) {
          alreadyReceived++;
          continue;
        }
        final forwardingJobId = ForwardingJobId.generate(
          mpesaCode: (transaction['transactionId'] ?? '').toString(),
        );
        try {
          final txId = await controller.dontProcess(
            message,
            (transaction['transactionId'] ?? '').toString(),
            _toInt(transaction['number']) ?? 0,
            (transaction['ussdDialed'] ?? '').toString(),
            _toInt(transaction['amount']) ?? 0,
            _toInt(transaction['simSubId']) ?? 0,
            status: TransactionStatuses.forwardedPending,
            source: (transaction['source'] ?? 'bingwa').toString(),
            canRetry: (transaction['canRetry'] ?? 0) == 1,
            id: _toInt(transaction['id']),
            reply: 'Forwarding to $recipientDeviceName over LAN',
            forwardingJobId: forwardingJobId,
            forwardingSenderDeviceName: senderDeviceName,
            forwardingRecipientDeviceName: recipientDeviceName,
            forwardingTransport: ForwardingTransportKind.lan.name,
          );
          final delivered = txId != null &&
              await controller.submitManualLanForwardingJob(
                transactionId: txId,
                forwardingJobId: forwardingJobId,
                message: message,
                messageId: (transaction['transactionId'] ?? '').toString(),
                senderDeviceName: senderDeviceName,
                recipientDeviceName: recipientDeviceName,
              );
          delivered ? forwarded++ : failed++;
        } catch (_) {
          failed++;
        }
      }
    } finally {
      if (mounted && Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
    }

    if (!mounted) return;
    _resetSelectionState();
    reloadForNewDate();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
          content: Text('$recipientDeviceName acknowledged $forwarded '
              'transaction(s) over LAN. Not confirmed: $failed '
              '(kept for retry).'
              '${alreadyReceived == 0 ? '' : ' Not sent (already received): $alreadyReceived.'}')),
    );
  }

  Widget _buildDateButton(TextTheme textTheme) {
    final primary = Theme.of(context).colorScheme.primary;
    return Material(
      color: primary.withValues(alpha: 0.14),
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _selectDate(context),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(CupertinoIcons.calendar, color: primary, size: 15),
              const SizedBox(width: 6),
              Text(date,
                  style: textTheme.labelMedium
                      ?.copyWith(fontWeight: FontWeight.w700)),
              const SizedBox(width: 4),
              Icon(CupertinoIcons.chevron_down, color: primary, size: 12),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildToolButtons() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: kPagePadding),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          _tool(
              TransactionStatuses.doneConfirmed,
              const Icon(CupertinoIcons.checkmark_seal_fill,
                  color: kPrimaryColor, size: 14),
              _successfulConfirmedCount,
              kPrimaryColor,
              'Successful(Confirmed)'),
          _tool(
              TransactionStatuses.advancedUssd,
              const Icon(CupertinoIcons.phone, color: kPrimaryColor, size: 14),
              _advancedCount,
              kPrimaryColor,
              'Advanced'),
          _tool(
              TransactionStatuses.successfulPending,
              const Icon(CupertinoIcons.checkmark,
                  color: kWarningColor, size: 14),
              _successfulPendingCount,
              kPrimaryColor,
              'Successful(Pending)',
              bColor: kWarningColor),
          _tool(
              TransactionStatuses.forwarded,
              const Icon(Icons.fork_right, color: kPrimaryColor, size: 14),
              _forwardedCount,
              kPrimaryColor,
              'Forwarded'),
          _tool(
              TransactionStatuses.forwardedPending,
              const Icon(Icons.fork_right, color: kWarningColor, size: 14),
              _forwardedPendingCount,
              kWarningColor,
              'Forwarded (Pending)'),
          _tool(
              TransactionStatuses.forwardedConfirmed,
              const Icon(Icons.fork_right, color: kPrimaryColor, size: 14),
              _forwardedConfirmedCount,
              kPrimaryColor,
              'Forwarded (Successful)'),
          _tool(
              TransactionStatuses.hasOkoa,
              Icon(Icons.sailing_rounded,
                  color: Theme.of(context).indicatorColor, size: 14),
              _okoaCount,
              Theme.of(context).indicatorColor,
              'Okoa'),
          _tool(
              TransactionStatuses.unavailableOffer,
              Icon(CupertinoIcons.exclamationmark_triangle,
                  color: Theme.of(context).indicatorColor, size: 14),
              _unavailableOfferCount,
              Theme.of(context).indicatorColor,
              'Unavailable Offer'),
          _tool(
              TransactionStatuses.secondAttempt,
              const Icon(CupertinoIcons.arrow_2_circlepath,
                  color: kWarningColor, size: 14),
              _secondAttemptCount,
              kWarningColor,
              'Second Attempt'),
          _tool(
              TransactionStatuses.pataMore,
              const Icon(Icons.add_card, color: kPrimaryColor, size: 14),
              _pataMoreCount,
              kPrimaryColor,
              'Pata More'),
          _tool(
              TransactionStatuses.pataTwice,
              const Icon(Icons.repeat_on_rounded,
                  color: kIndigoColor, size: 14),
              _pataTwiceCount,
              kIndigoColor,
              'Pata Twice'),
          _tool(
              TransactionStatuses.paused,
              const Icon(CupertinoIcons.pause_circle,
                  color: kWarningColor, size: 14),
              _pausedCount,
              kWarningColor,
              'Paused'),
          _tool(
              TransactionStatuses.offerChanged,
              const Icon(CupertinoIcons.shield_lefthalf_fill,
                  color: kWarningColor, size: 14),
              _offerChangedCount,
              kWarningColor,
              'Offer Changed'),
          _tool(
              TransactionStatuses.blacklisted,
              const Icon(Icons.person_off_outlined,
                  color: kErrorColor, size: 14),
              _blacklistedCount,
              kErrorColor,
              'Blacklisted'),
          _tool(
              TransactionStatuses.error,
              const Icon(CupertinoIcons.xmark, color: kErrorColor, size: 14),
              _failedCount,
              kErrorColor,
              'Error'),
          _tool(
              TransactionStatuses.masked,
              const Icon(Icons.masks, color: kErrorColor, size: 14),
              _maskedCount,
              kErrorColor,
              'Masked'),
        ],
      ),
    );
  }

  Widget _tool(String q, Icon icon, int count, Color accent, String label,
      {Color? bColor}) {
    return toolButton(() {
      setState(() {
        query = q;
        _statusFilter = q;
        _pataMoreAmount = null;
      });
      reloadForNewDate();
    }, icon, count.toString(), context,
        // The outline marks the status History is filtered to.
        withBorder: query == q,
        accentColor: accent,
        otherText:
            (query == q) || (query == '' && count > 0) || (query == 'all')
                ? label
                : '',
        borderColor: bColor ?? accent);
  }

  Widget _buildOptionLinks() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          TextButton.icon(
            onPressed: () => showRetrySheet(context),
            icon: const Icon(CupertinoIcons.arrow_2_circlepath, size: 16),
            label: const Text('Retry options'),
          ),
          TextButton.icon(
            onPressed: () => _showDeleteSheet(context),
            style: TextButton.styleFrom(
                foregroundColor: readableOn(context, kErrorColor)),
            icon: const Icon(CupertinoIcons.trash, size: 16),
            label: const Text('Delete options'),
          ),
        ],
      ),
    );
  }

  // --- Actions ---

  Future<void> _handleRetrySelected() async {
    bool? val = await showConfirmDeleteDialog(context,
        title: 'Retry Transactions',
        message: 'Retry these ${_selectedTransactionIds.length} transactions?');
    if (val == true && mounted) {
      final selectedCount = _selectedTransactionIds.length;
      // Captured before the retries run: they dial USSD and can outlast the
      // page, after which [context] can no longer find them.
      final navigator = Navigator.of(context);
      final messenger = ScaffoldMessenger.of(context);
      showLoadingDialog(context);
      final result = await TransactionController()
          .retryTransactionsGivenIds(_selectedTransactionIds.toList());
      navigator.pop();
      if (!mounted) return;
      _resetSelectionState();
      reloadForNewDate();
      messenger.showSnackBar(
        SnackBar(
          content: Text('Execution retries dispatched: ${result.dispatched}; '
              'ambiguous outcomes: ${result.ambiguous}; forwarding requests '
              'dispatched: ${result.forwarded}; not started/failed: '
              '${result.failed}; of $selectedCount selected.'),
        ),
      );
    }
  }

  Future<void> _handleDeleteSelected() async {
    bool? val = await showConfirmDeleteDialog(context,
        message:
            'Delete these ${_selectedTransactionIds.length} transactions?');
    if (val == true && mounted) {
      final navigator = Navigator.of(context);
      showLoadingDialog(context);
      await databaseHelper.deleteTransactionsWhere(
          'id IN (${_selectedTransactionIds.join(',')})', []);
      navigator.pop();
      if (!mounted) return;
      _resetSelectionState();
      reloadForNewDate();
    }
  }

  Future<void> _handleScheduleSelected() async {
    bool? val = await showConfirmDeleteDialog(context,
        title: 'Schedule',
        message: 'Add ${_selectedTransactionIds.length} to automated?',
        btnText: 'Add');
    if (val == true && mounted) {
      final navigator = Navigator.of(context);
      showLoadingDialog(context);
      await TransactionController()
          .addAllToAutomated(_selectedTransactionIds.toList());
      navigator.pop();
      if (!mounted) return;
      reloadForNewDate();
    }
  }

  Future<void> _handleChangeCategorySelected() async {
    final selectedIds = _selectedTransactionIds.toList();
    if (selectedIds.isEmpty) return;

    final selectedStatus = await showChangeCategoryDialog(context,
        transactionCount: selectedIds.length);
    if (selectedStatus == null || selectedStatus.isEmpty) return;
    if (!mounted) return;

    await runWithProgressDialog<void>(
      context,
      title: 'Changing category',
      action: (report) => TransactionController().changeCategory(
        selectedIds,
        selectedStatus,
        onProgress: report,
      ),
    );

    if (!mounted) return;
    _resetSelectionState();
    reloadForNewDate();
  }

  Future<dynamic> showRetrySheet(BuildContext context) {
    final selected = <TransactionCategory>{TransactionCategory.error};

    DateTime startDate =
        DateTime.fromMillisecondsSinceEpoch(getTodayMidnightMillis());
    DateTime endDate = DateTime.now();

    return showModalBottomSheet(
        context: context,
        showDragHandle: true,
        builder: (BuildContext context) {
          return StatefulBuilder(
              builder: (BuildContext context, StateSetter setState) {
            return Padding(
              padding: kPagePaddingInsets,
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Retry'),
                    const SizedBox(height: kPagePadding),
                    CheckboxListTile(
                      value: selected.length == TransactionCategory.all.length,
                      onChanged: (bool? value) {
                        setState(() {
                          selected.clear();
                          if (value == true) {
                            selected.addAll(TransactionCategory.all);
                          }
                        });
                      },
                      title: Text('All (${_countOf(TransactionCategory.all)})'),
                    ),
                    ..._categoryCheckboxes(selected, setState),
                    const SizedBox(height: kPagePadding),
                    const Text('From:'),
                    const SizedBox(height: kPagePadding / 2),
                    Row(
                      children: [
                        GestureDetector(
                          onTap: () async {
                            await showDatePicker(
                              context: context,
                              initialDate: startDate,
                              firstDate: DateTime(2015, 8),
                              lastDate: DateTime(2101),
                            ).then((value) {
                              setState(() {
                                startDate = value!;
                              });
                            });
                          },
                          child: _dateTimeBox(getNormalDate(startDate)),
                        ),
                        const SizedBox(width: kPagePadding),
                        GestureDetector(
                          onTap: () async {
                            await showTimePicker(
                              context: context,
                              initialTime: TimeOfDay.fromDateTime(startDate),
                            ).then((value) {
                              setState(() {
                                startDate = DateTime(
                                  startDate.year,
                                  startDate.month,
                                  startDate.day,
                                  value!.hour,
                                  value.minute,
                                );
                              });
                            });
                          },
                          child: _dateTimeBox(getRoughTime(startDate)),
                        ),
                      ],
                    ),
                    const SizedBox(height: kPagePadding),
                    const Text('To:'),
                    const SizedBox(height: kPagePadding / 2),
                    Row(
                      children: [
                        GestureDetector(
                          onTap: () async {
                            await showDatePicker(
                              context: context,
                              initialDate: endDate,
                              firstDate: DateTime(2015, 8),
                              lastDate: DateTime(2101),
                            ).then((value) {
                              setState(() {
                                endDate = value!;
                              });
                            });
                          },
                          child: _dateTimeBox(getNormalDate(endDate)),
                        ),
                        const SizedBox(width: kPagePadding),
                        GestureDetector(
                          onTap: () async {
                            await showTimePicker(
                              context: context,
                              initialTime: TimeOfDay.fromDateTime(endDate),
                            ).then((value) {
                              setState(() {
                                endDate = DateTime(
                                  endDate.year,
                                  endDate.month,
                                  endDate.day,
                                  value!.hour,
                                  value.minute,
                                );
                              });
                            });
                          },
                          child: _dateTimeBox(getRoughTime(endDate)),
                        ),
                      ],
                    ),
                    const SizedBox(height: kPagePadding),
                    Row(
                      children: [
                        Expanded(
                          child: ElevatedButton(
                            onPressed: () async {
                              Navigator.of(context).pop();
                            },
                            child: const Text('Cancel'),
                          ),
                        ),
                        Expanded(
                          child: ElevatedButton(
                            onPressed: () async {
                              if (selected.isEmpty) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                      content: Text(
                                          'Please select at least one category to retry.')),
                                );
                                return;
                              }
                              // Successful or forwarded rows are dialed or
                              // forwarded again.
                              final retry = await confirmationDialog(
                                context,
                                'Retry ${_countOf(selected)} items? Each one '
                                'runs again, even if it already succeeded.',
                              );
                              if (!retry || !context.mounted) return;
                              tillDoneDialogue(
                                context,
                                const Padding(
                                  padding: kPagePaddingInsets,
                                  child: Text("Redialing"),
                                ),
                                () async {
                                  await TransactionController().retrySpecific(
                                    selected,
                                    startDate.millisecondsSinceEpoch,
                                    endDate.millisecondsSinceEpoch,
                                  );
                                },
                              );
                              Navigator.of(context).pop();
                            },
                            child: const Text('Retry'),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          });
        });
  }

  Future<dynamic> _showDeleteSheet(BuildContext context) {
    final selectedStatuses = <TransactionCategory>{};

    DateTime startDate =
        DateTime.fromMillisecondsSinceEpoch(getTodayMidnightMillis());
    DateTime endDate = DateTime.now();

    return showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (BuildContext context) {
        return StatefulBuilder(
          builder: (BuildContext context, StateSetter setState) {
            return Padding(
              padding: kPagePaddingInsets,
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Delete Tasks',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: kPagePadding),

                    ..._categoryCheckboxes(selectedStatuses, setState),

                    const SizedBox(height: kPagePadding),

                    // Date selection
                    Text('From:',
                        style: Theme.of(context).textTheme.bodyMedium),
                    const SizedBox(height: kPagePadding / 2),
                    _buildDateTimeSelector(context, startDate, (newDate) {
                      setState(() {
                        startDate = newDate;
                      });
                    }),

                    const SizedBox(height: kPagePadding),
                    Text('To:', style: Theme.of(context).textTheme.bodyMedium),
                    const SizedBox(height: kPagePadding / 2),
                    _buildDateTimeSelector(context, endDate, (newDate) {
                      setState(() {
                        endDate = newDate;
                      });
                    }),

                    const SizedBox(height: kPagePadding),

                    // Buttons
                    Row(
                      children: [
                        Expanded(
                          child: ElevatedButton(
                            onPressed: () {
                              Navigator.of(context).pop();
                            },
                            child: const Text('Cancel'),
                          ),
                        ),
                        const SizedBox(width: kPagePadding),
                        Expanded(
                          child: ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: kErrorColor,
                            ),
                            onPressed: () async {
                              final numberOfItems = _countOf(selectedStatuses);

// 2. CRITICAL FIX: Prevent accidental deletion of ALL items if nothing is selected
                              if (selectedStatuses.isEmpty) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                      content: Text(
                                          'Please select at least one status to delete.')),
                                );
                                return;
                              }

                              bool delete = await confirmationDialog(
                                context,
                                'Delete $numberOfItems items?',
                              );

                              if (!delete || !context.mounted) return;

// Build parameterized WHERE clause pieces and args
                              final List<String> whereParts = [];
                              final List<dynamic> whereArgs = [];

                              whereParts.add('timeStamp >= ?');
                              whereArgs.add(startDate.millisecondsSinceEpoch);
                              whereParts.add('timeStamp <= ?');
                              whereArgs.add(endDate.millisecondsSinceEpoch);

// 3. The selected categories, as History lists them.
                              final categories = selectedStatuses
                                  .map((category) => '(${category.where})')
                                  .join(' OR ');
                              whereParts.add('($categories)');

                              final String whereClause =
                                  whereParts.join(' AND ');

                              showLoadingDialog(context,
                                  text: 'Deleting $numberOfItems items');

// 4. ERROR HANDLING: Ensure the loading dialog closes even if DB fails
                              try {
                                await databaseHelper.deleteTransactionsWhere(
                                    whereClause, whereArgs);
                              } catch (e) {
                                print('Error deleting transactions: $e');
                                // Optionally show an error SnackBar here
                              } finally {
                                // This guarantees the loading dialog is dismissed
                                if (context.mounted) {
                                  Navigator.of(context).pop();

                                  // Close bottom sheet and update UI
                                  Navigator.of(context).pop();
                                  reloadForNewDate();
                                }
                              }
                            },
                            child: const Text('Delete'),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  // Helper widget for date and time selection
  Widget _buildDateTimeSelector(
      BuildContext context, DateTime date, Function(DateTime) onDateChanged) {
    return Row(
      children: [
        GestureDetector(
          onTap: () async {
            DateTime? picked = await showDatePicker(
              context: context,
              initialDate: date,
              firstDate: DateTime(2015, 8),
              lastDate: DateTime(2101),
            );
            if (picked != null) onDateChanged(picked);
          },
          child: _dateTimeBox(getNormalDate(date)),
        ),
        const SizedBox(width: kPagePadding),
        GestureDetector(
          onTap: () async {
            TimeOfDay? picked = await showTimePicker(
              context: context,
              initialTime: TimeOfDay.fromDateTime(date),
            );
            if (picked != null) {
              onDateChanged(DateTime(
                  date.year, date.month, date.day, picked.hour, picked.minute));
            }
          },
          child: _dateTimeBox(getRoughTime(date)),
        ),
      ],
    );
  }

  Widget _dateTimeBox(String text) {
    return Container(
      padding: const EdgeInsets.all(kPagePadding / 8),
      decoration: BoxDecoration(
        color: kPrimaryColorLight,
        borderRadius: BorderRadius.circular(kBorderRadius),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(text, style: const TextStyle(fontSize: 14)),
          const SizedBox(width: 3),
          const Icon(CupertinoIcons.chevron_compact_down,
              color: kPrimaryColor, size: 14),
        ],
      ),
    );
  }
  // NOTE: Keep your showRetrySheet, _showDeleteSheet, and _buildDateTimeSelector methods exactly as they were here...
  // (I am omitting them for brevity, but they should remain unchanged in your final file)
}
