import 'package:bsat/components/dialogs/confirm_delete_dialog.dart';
import 'package:bsat/utils/constants.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

/// The app bar of a list in selection mode: how many are selected, Select
/// all / Deselect all, and Delete. Long-press an item to start selecting.
class SelectionAppBar extends StatelessWidget implements PreferredSizeWidget {
  const SelectionAppBar({
    super.key,
    required this.selectedCount,
    required this.totalCount,
    required this.onClose,
    required this.onSelectAll,
    required this.onDeselectAll,
    required this.onDelete,
  });

  final int selectedCount;
  final int totalCount;
  final VoidCallback onClose;
  final VoidCallback onSelectAll;
  final VoidCallback onDeselectAll;

  /// Called with the selection when the user confirms the delete.
  final VoidCallback onDelete;

  bool get _allSelected => totalCount > 0 && selectedCount >= totalCount;

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  Widget build(BuildContext context) => AppBar(
        leading: IconButton(
          tooltip: 'Cancel selection',
          onPressed: onClose,
          icon: const Icon(Icons.close),
        ),
        title: Text('$selectedCount selected'),
        actions: [
          IconButton(
            tooltip: _allSelected ? 'Deselect all' : 'Select all',
            onPressed: totalCount == 0
                ? null
                : (_allSelected ? onDeselectAll : onSelectAll),
            icon: Icon(_allSelected ? Icons.deselect : Icons.select_all),
          ),
          IconButton(
            tooltip: 'Delete selected',
            onPressed: selectedCount == 0 ? null : onDelete,
            icon: const Icon(CupertinoIcons.delete, color: kErrorColor),
          ),
        ],
      );
}

/// Asks before deleting [count] [what] (plural, e.g. "numbers").
Future<bool> confirmDeleteSelected(
  BuildContext context, {
  required int count,
  required String what,
}) async =>
    await showConfirmDeleteDialog(
      context,
      title: 'Delete $count $what',
      message: 'Delete the $count selected $what? This cannot be undone.',
      btnText: 'Delete',
    ) ??
    false;
