import 'dart:convert';

import 'package:bsat/components/dialogs/confirm_delete_dialog.dart';
import 'package:bsat/components/dialogs/loading_dialog.dart';
import 'package:bsat/components/dialogs/show_confirm_dialog.dart';
import 'package:bsat/components/dialogs/show_error_dialog.dart';
import 'package:bsat/components/dialogs/success_dialog.dart';
import 'package:bsat/controllers/transaction_controller.dart';
import 'package:bsat/screens/online_management/edit_forwarder.dart';
import 'package:bsat/screens/online_management/lan/lan_pair_device_page.dart';
import 'package:bsat/screens/online_management/pair_device_page.dart';
import 'package:bsat/services/backend_service.dart';
import 'package:bsat/services/forwarding_transport_selection.dart';
import 'package:bsat/services/lan/lan_forwarding_rules.dart';
import 'package:bsat/services/lan/lan_forwarding_service.dart';
import 'package:bsat/services/lan/lan_peer_store.dart';
import 'package:bsat/services/lan_forwarding_transport.dart';
import 'package:bsat/utils/constants.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/shared_preferences_service.dart';
import '../../services/sqlite_service.dart';

/// How the PAIRED DEVICES list is ordered.
enum _DeviceSort {
  nameAsc('Name (A–Z)'),
  nameDesc('Name (Z–A)'),
  owner('Owner email'),
  newest('Newest device first'),
  oldest('Oldest device first');

  const _DeviceSort(this.label);
  final String label;
}

class PairedDevices extends StatefulWidget {
  const PairedDevices({super.key});

  @override
  State<PairedDevices> createState() => _PairedDevicesState();
}

class _PairedDevicesState extends State<PairedDevices> {
  List<Map<String, dynamic>> pairedDevices = [];
  List<Map<String, dynamic>> forwardingDevices = [];

  List<dynamic> _pendingPairings = [];

  /// LAN pairing record per device name (trusted, revoked or none).
  Map<String, LanPeerLookup> _lanPeers = {};

  /// Every LAN pairing record on this phone, for the LAN section.
  List<LanPeer> _lanPairings = [];

  /// Result of the latest authenticated LAN probe per device name. Absent
  /// while checking: a past pairing alone never shows as reachable.
  final Map<String, LanReachability> _lanReachability = {};

  /// LAN jobs per device name whose receipt has not been confirmed.
  Map<String, int> _lanUnconfirmedJobs = {};

  BackendService backendService = BackendService();

  String myDeviceName = '';

  static const _deviceSortPrefKey = 'paired_devices_sort_order';
  _DeviceSort _deviceSort = _DeviceSort.nameAsc;

  /// Paired devices (by name) picked for bulk unlinking.
  final Set<String> _selectedDevices = {};
  bool _selectingDevices = false;

  Future<void> _unlinkDevice(String targetDeviceName) async {
    bool confirmed = await showConfirmDeleteDialog(context,
            message: "Are you sure you want to unlink this device?") ??
        false;
    if (!confirmed) return;

    if (!mounted) return;
    showLoadingDialog(context, text: "Unlinking Device...");

    final error = await _unlinkOne(targetDeviceName);

    if (mounted) Navigator.of(context).pop();
    await getData();
    if (!mounted) return;
    if (error == null) {
      showSuccessDialog(context, text: "Device unlinked");
    } else {
      showErrorDialog(context, "Error", error);
    }
  }

  /// Unlinks [targetDeviceName] on the server, dropping the local row when
  /// the server no longer has the pairing. Returns null on success, or the
  /// error message. Shows no dialogs.
  Future<String?> _unlinkOne(String targetDeviceName) async {
    try {
      final response = await backendService.post('/api/device/unlink', body: {
        'myDeviceName': myDeviceName,
        'otherDeviceName': targetDeviceName,
      });
      if (response['success'] == true) return null;

      // The server no longer has this pairing (old device, renamed device,
      // or a stale local copy): it is already unlinked there, so drop the
      // local row too. BackendService puts the decoded error body under
      // 'error'.
      if (_isPairingNotFound(response)) {
        await SQLiteService().deleteWhere(
            'whitelistedDevices', 'device_name = ?', [targetDeviceName]);
        return null;
      }
      return response['message']?.toString() ?? "Failed to unlink device.";
    } catch (e) {
      return "Failed to unlink device: $e";
    }
  }

  /// Unlinks every selected paired device, one request each, then reports
  /// which ones (if any) failed.
  Future<void> _unlinkSelectedDevices() async {
    final names = _selectedDevices.toList();
    if (names.isEmpty) return;
    final confirmed = await showConfirmDeleteDialog(
          context,
          message: names.length == 1
              ? "Are you sure you want to unlink ${names.first}?"
              : "Are you sure you want to unlink these ${names.length} devices?",
          btnText: 'Unlink',
        ) ??
        false;
    if (!confirmed || !mounted) return;

    showLoadingDialog(context, text: "Unlinking ${names.length} device(s)...");
    final failures = <String, String>{};
    for (final name in names) {
      final error = await _unlinkOne(name);
      if (error != null) failures[name] = error;
    }
    if (mounted) Navigator.of(context).pop();

    _exitDeviceSelection();
    await getData();
    if (!mounted) return;
    if (failures.isEmpty) {
      showSuccessDialog(context,
          text: names.length == 1
              ? "Device unlinked"
              : "${names.length} devices unlinked");
    } else {
      showErrorDialog(
        context,
        "Some devices were not unlinked",
        failures.entries.map((e) => '${e.key}: ${e.value}').join('\n'),
      );
    }
  }

  List<Map<String, dynamic>> get _sortedPairedDevices {
    String name(Map<String, dynamic> d) =>
        (d['device_name']?.toString() ?? '').toLowerCase();
    String owner(Map<String, dynamic> d) =>
        (d['owner_email']?.toString() ?? '').toLowerCase();
    int id(Map<String, dynamic> d) => int.tryParse('${d['id']}') ?? 0;

    final list = List<Map<String, dynamic>>.of(pairedDevices);
    switch (_deviceSort) {
      case _DeviceSort.nameAsc:
        list.sort((a, b) => name(a).compareTo(name(b)));
      case _DeviceSort.nameDesc:
        list.sort((a, b) => name(b).compareTo(name(a)));
      case _DeviceSort.owner:
        list.sort((a, b) {
          final c = owner(a).compareTo(owner(b));
          return c != 0 ? c : name(a).compareTo(name(b));
        });
      case _DeviceSort.newest:
        list.sort((a, b) => id(b).compareTo(id(a)));
      case _DeviceSort.oldest:
        list.sort((a, b) => id(a).compareTo(id(b)));
    }
    return list;
  }

  Future<void> _loadDeviceSort() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_deviceSortPrefKey);
    final sort = _DeviceSort.values.firstWhere(
      (s) => s.name == saved,
      orElse: () => _DeviceSort.nameAsc,
    );
    if (mounted) setState(() => _deviceSort = sort);
  }

  Future<void> _setDeviceSort(_DeviceSort sort) async {
    setState(() => _deviceSort = sort);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_deviceSortPrefKey, sort.name);
  }

  void _toggleDeviceSelected(String name) {
    if (name.isEmpty) return;
    setState(() {
      if (!_selectedDevices.remove(name)) _selectedDevices.add(name);
    });
  }

  void _exitDeviceSelection() {
    if (!mounted) return;
    setState(() {
      _selectingDevices = false;
      _selectedDevices.clear();
    });
  }

  static bool _isPairingNotFound(Map<String, dynamic> response) {
    final body = response['error'];
    // Only a JSON 404 from the API, not an HTML 404 page.
    if (response['statusCode'] == 404 && body is Map) return true;
    final text = [
      if (body is Map) body['error'],
      if (body is Map) body['message'],
      response['message'],
    ].whereType<String>().join(' ').toLowerCase();
    return text.contains('pairing not found');
  }

  void _editForwarder(dynamic id) async {
    await Navigator.of(context).push(
      CupertinoPageRoute(
        builder: (context) => EditForwarder(dbId: id),
      ),
    );
    await getData();
  }

  /// Toggles the 'paused' state of a forwarding rule in the local database
  Future<void> _togglePause(Map<String, dynamic> device) async {
    bool isPaused = (device['paused'] ?? 0) == 1;
    final newStatus = isPaused ? 0 : 1;

    await SQLiteService().updateStuff(
      {'paused': newStatus},
      'id = ?',
      [device['id']],
      'forwardingDevices',
    );

    if (newStatus == 0) {
      try {
        await TransactionController().resumePausedForwardingTransactions(
          device['device_name']?.toString() ?? '',
        );
      } catch (e) {
        debugPrint('Error resuming paused forwarding transactions: $e');
        rethrow;
      }
    }

    // Refresh data and show a snackbar with modern styling
    await getData();

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content:
              Text(newStatus == 1 ? "Forwarding Paused" : "Forwarding Resumed"),
          behavior: SnackBarBehavior.floating,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          margin: const EdgeInsets.all(kPagePadding),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  /// Removes a forwarding rule after user confirmation
  Future<void> _deleteForwarder(dynamic id) async {
    bool confirmed = await showConfirmDeleteDialog(
          context,
          message: "Are you sure you want to remove this forwarding rule?",
        ) ??
        false;

    if (!confirmed) return;
    if (!mounted) return;

    showLoadingDialog(context, text: "Removing rule...");

    try {
      await SQLiteService().deleteWhere(
        'forwardingDevices',
        'id = ?',
        [id],
      );

      if (mounted) Navigator.pop(context); // Close loading dialog
      await getData(); // Refresh UI
    } catch (e) {
      if (mounted) {
        Navigator.pop(context);
        showErrorDialog(context, "Error", "Could not delete: $e");
      }
    }
  }

  Future<void> getData() async {
    // get data from endpoint /whitelisted
    // then update whitelistedDevices with the new data
    await _loadPendingPairings();
    if (!mounted) return;
    showLoadingDialog(context, text: "Fetching paired devices...");
    pairedDevices = await backendService
        .get('/api/device/whitelisted')
        .then((response) async {
      if (response['success']) {
        final data = response['data'];
        final refreshed = await SQLiteService().refreshWhitelistedDevices(data);
        return refreshed ??
            await SQLiteService().queryAll('whitelistedDevices');
      } else {
        return await SQLiteService().queryAll('whitelistedDevices');
      }
    });

    // Rules created in LAN management have no Online device; they are
    // managed there (Forward SMS -> LAN) and not listed here.
    forwardingDevices = (await SQLiteService().queryAll('forwardingDevices'))
        .where((device) => !isLanOnlyForwardingRow(device))
        .toList();
    await _loadLanState();
    _selectedDevices.retainAll({
      for (final d in pairedDevices) d['device_name']?.toString() ?? '',
    });
    if (pairedDevices.isEmpty) _selectingDevices = false;

    if (!mounted) return;
    Navigator.of(context).pop(); // Hide loading

    setState(() {});
    _probeLanDevices();
  }

  Future<void> _loadLanState() async {
    final store = LanPeerStore();
    _lanPairings = await store.all();
    final names = <String>{
      for (final device in forwardingDevices)
        device['device_name']?.toString() ?? '',
      for (final device in pairedDevices)
        device['device_name']?.toString() ?? '',
      for (final peer in _lanPairings) peer.deviceName,
    }..remove('');
    _lanPeers = {
      for (final name in names) name: await store.lookupDevice(name),
    };
    final rows = await SQLiteService().queryCustom(
      'transactions',
      "forwardingTransport = 'lan' AND status IN (?, ?) AND "
          'NOT EXISTS (SELECT 1 FROM forwardingDeliveryRetries r '
          'WHERE r.forwardingJobId = transactions.forwardingJobId '
          'AND r.acknowledged = 1)',
      [TransactionStatuses.error, TransactionStatuses.forwardedPending],
      columns: ['forwardingRecipientDeviceName'],
    );
    final counts = <String, int>{};
    for (final row in rows) {
      final name = row['forwardingRecipientDeviceName']?.toString() ?? '';
      if (name.isNotEmpty) counts[name] = (counts[name] ?? 0) + 1;
    }
    _lanUnconfirmedJobs = counts;
  }

  /// Checks every paired LAN forwarding destination with an authenticated
  /// probe. Results arrive one by one; until then the device shows
  /// "checking".
  void _probeLanDevices() {
    for (final peer in _lanPairings) {
      final name = peer.deviceName;
      if (_lanPeers[name]?.state != LanPeerLookupState.trusted) continue;
      _lanReachability.remove(name);
      LanServiceRegistry.probe(name).then((result) {
        if (!mounted) return;
        setState(() => _lanReachability[name] = result);
      });
    }
    if (mounted) setState(() {});
  }

  /// Changes the transport for *new* jobs to [device]. Jobs that already
  /// exist keep the transport they were created with.
  Future<void> _changeTransport(
    Map<String, dynamic> device,
    ForwardingTransportKind kind,
  ) async {
    final name = device['device_name']?.toString() ?? 'this device';
    final paired = _lanPeers[name]?.state == LanPeerLookupState.trusted;
    final confirmed = await showConfirmDialog(
      context,
      title: kind == ForwardingTransportKind.lan
          ? 'Forward to $name over LAN?'
          : 'Forward to $name online?',
      message: kind == ForwardingTransportKind.lan
          ? 'New forwarding jobs for $name will be sent only over the local '
              'network, never online.'
              '${paired ? '' : ' $name is not paired yet: it will not receive new jobs until you pair it.'}'
              ' Jobs already sent keep their current transport.'
          : 'New forwarding jobs for $name will be sent online, as before. '
              'Jobs already sent keep their current transport.',
      btnText: 'Change',
    );
    if (confirmed != true) return;
    try {
      await SQLiteForwardingTransportPreferences().save(
        ForwardingDestination.fromDeviceRow(device),
        kind,
      );
    } catch (e) {
      if (mounted) {
        showErrorDialog(context, 'Error', 'Could not save the transport: $e');
      }
      return;
    }
    await getData();
  }

  /// Opens "Pair Device over LAN" (the LAN counterpart of "Pair New
  /// Device"), optionally with [deviceName] preselected.
  Future<void> _openLanPairing([String? deviceName]) async {
    if (LanForwardingService.instance == null) {
      showErrorDialog(context, 'LAN unavailable',
          'LAN forwarding is not available on this device.');
      return;
    }
    await Navigator.of(context).push(
      CupertinoPageRoute(
        builder: (_) => LanPairDevicePage(initialDeviceName: deviceName),
      ),
    );
    await getData();
  }

  /// Revoke keeps the record (shown as revoked) and refuses that phone's
  /// key from now on; remove deletes the record. Both need a new pairing to
  /// trust the phone again. Neither changes the backend pairing.
  Future<void> _unpairLan(String name, {required bool revoke}) async {
    final peer = _lanPeers[name]?.peer;
    final service = LanForwardingService.instance;
    if (peer == null) return;
    final confirmed = await showConfirmDialog(
      context,
      title: revoke ? 'Revoke LAN pairing?' : 'Remove LAN pairing?',
      message: revoke
          ? '$name\'s key will be refused over LAN from now on. Pair again '
              'to restore LAN forwarding.'
          : 'The LAN pairing with $name will be deleted. Pair again to '
              'restore LAN forwarding.',
      btnText: revoke ? 'Revoke' : 'Remove',
    );
    if (confirmed != true) return;
    try {
      if (service != null) {
        revoke
            ? await service.revoke(peer.fingerprint)
            : await service.remove(peer.fingerprint);
      } else {
        final store = LanPeerStore();
        revoke
            ? await store.revoke(peer.fingerprint)
            : await store.remove(peer.fingerprint);
      }
    } catch (e) {
      if (mounted) showErrorDialog(context, 'Error', 'Could not update: $e');
      return;
    }
    await getData();
  }

  Future<void> _respondToPairing(String requestId, bool accept) async {
    showLoadingDialog(context, text: accept ? "Accepting..." : "Rejecting...");

    try {
      final backendService = BackendService();
      final response = await backendService.post(
        '/api/device/respond-pairing',
        body: {
          'id': requestId,
          'accept': accept,
        },
      );

      // Hide loading dialog
      if (mounted) Navigator.pop(context);

      if (response['success']) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(accept ? "Pairing Accepted" : "Pairing Rejected"),
            ),
          );
          // Refresh the list
          _loadPendingPairings();
          await getData();
        }
      } else {
        if (mounted) {
          showErrorDialog(context, "Error",
              response['message'] ?? "Failed to update pairing status.");
        }
      }
    } catch (e) {
      if (mounted) {
        Navigator.pop(context); // Hide loading
        showErrorDialog(context, "Error", "An error occurred: $e");
      }
    }
  }

  Future<void> _loadPendingPairings() async {
    myDeviceName =
        await SharedPreferencesService().getDeviceName() ?? "Unknown";
    if (myDeviceName == "Loading..." || myDeviceName == "Unknown") return;
    if (!mounted) return;

    showLoadingDialog(context, text: "Loading pending pairings...");

    try {
      final backendService = BackendService();
      final response = await backendService
          .get('/api/device/pending-pairings?myDeviceName=$myDeviceName');
      if (response['success'] && mounted) {
        setState(() {
          _pendingPairings = response['data']['requests'] ?? [];
        });
      }
    } catch (e) {
      debugPrint("Error loading pending pairings: $e");
    }

    if (!mounted) return;
    Navigator.of(context).pop(); // Hide loading
    setState(() {}); // Refresh UI with new pending pairings
  }

  @override
  void initState() {
    super.initState();
    _loadDeviceSort();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      getData();
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return PopScope(
      canPop: !_selectingDevices,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _selectingDevices) _exitDeviceSelection();
      },
      child: Scaffold(
        body: RefreshIndicator(
          onRefresh: getData,
          child: CustomScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            slivers: [
              // Modern Header
              SliverAppBar(
                expandedHeight: 120,
                floating: true,
                pinned: true,
                elevation: 0,
                backgroundColor: theme.colorScheme.surface,
                flexibleSpace: FlexibleSpaceBar(
                  titlePadding:
                      const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
                  title: Text(
                    "Paired Devices & Forwarding",
                    style: TextStyle(
                      color: theme.colorScheme.onSurface,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.5,
                    ),
                  ),
                ),
              ),

              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SizedBox(height: kPagePadding),
                      _buildSectionHeader("Pending Requests",
                          Icons.notification_important_rounded),
                      if (_pendingPairings.isEmpty)
                        _buildEmptyState(
                            "No pending requests", Icons.auto_awesome_rounded)
                      else
                        ..._pendingPairings
                            .map((pairing) => _buildModernPendingItem(pairing)),
                      const SizedBox(height: kPagePadding),
                      _buildPairedDevicesHeader(),
                      Text(
                        "Phones which you trust to forward to you MPESA messages",
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: Colors.grey),
                      ),
                      const SizedBox(height: kPagePadding / 2),
                      if (pairedDevices.isEmpty)
                        _buildEmptyState(
                            "No paired devices", Icons.phonelink_off_rounded)
                      else
                        ..._sortedPairedDevices
                            .map((device) => _buildModernDeviceCard(device)),
                      if (_selectingDevices)
                        _buildDeviceSelectionBar()
                      else
                        _buildAddButton(() => _navigateToPairPage()),
                      const SizedBox(height: kPagePadding),
                      _buildSectionHeader(
                          "LAN Paired Devices", Icons.wifi_rounded),
                      Text(
                        "Phones paired for forwarding over the local network "
                        "(same Wi-Fi or hotspot). Tap + on both phones.",
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: Colors.grey),
                      ),
                      const SizedBox(height: kPagePadding / 2),
                      if (_lanPairings.isEmpty)
                        _buildEmptyState(
                            "No LAN paired devices", Icons.wifi_off_rounded)
                      else
                        ..._lanPairings.map(_buildLanPairingCard),
                      _buildAddButton(() => _openLanPairing()),
                      const SizedBox(height: kPagePadding),
                      _buildSectionHeader("Forwarding Rules", Icons.shortcut),
                      Text(
                        "Forward certain amounts from MPESA ",
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: Colors.grey),
                      ),
                      const SizedBox(height: kPagePadding / 2),
                      if (forwardingDevices.isEmpty)
                        _buildEmptyState(
                            "No forwarding rules", Icons.rule_rounded)
                      else
                        ...forwardingDevices
                            .map((device) => _buildModernForwarderCard(device)),
                      _buildAddButton(() => _navigateToEditForwarder()),
                      const SizedBox(height: kPagePadding),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSectionHeader(String title, IconData icon) {
    return Row(
      children: [
        Icon(icon, size: 20, color: kPrimaryColor),
        const SizedBox(width: 8),
        Text(
          title.toUpperCase(),
          style: const TextStyle(
            fontWeight: FontWeight.w900,
            fontSize: 13,
            letterSpacing: 1.2,
            color: kPrimaryColor,
          ),
        ),
      ],
    );
  }

  Widget _buildPairedDevicesHeader() {
    final allSelected = pairedDevices.isNotEmpty &&
        _selectedDevices.length == pairedDevices.length;
    return Row(
      children: [
        Expanded(
          child: _buildSectionHeader(
              "Paired Devices", Icons.devices_other_rounded),
        ),
        if (_selectingDevices) ...[
          TextButton(
            onPressed: () => setState(() {
              if (allSelected) {
                _selectedDevices.clear();
              } else {
                _selectedDevices.addAll(pairedDevices
                    .map((d) => d['device_name']?.toString() ?? '')
                    .where((n) => n.isNotEmpty));
              }
            }),
            child: Text(allSelected ? 'Clear' : 'Select all'),
          ),
          IconButton(
            tooltip: 'Done',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.close, size: 20),
            onPressed: _exitDeviceSelection,
          ),
        ] else ...[
          PopupMenuButton<_DeviceSort>(
            tooltip: 'Sort devices',
            icon: const Icon(Icons.sort, size: 20, color: kPrimaryColor),
            initialValue: _deviceSort,
            onSelected: _setDeviceSort,
            itemBuilder: (context) => [
              for (final sort in _DeviceSort.values)
                CheckedPopupMenuItem(
                  value: sort,
                  checked: sort == _deviceSort,
                  child: Text(sort.label),
                ),
            ],
          ),
          if (pairedDevices.isNotEmpty)
            IconButton(
              tooltip: 'Select devices',
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.checklist, size: 20, color: kPrimaryColor),
              onPressed: () => setState(() => _selectingDevices = true),
            ),
        ],
      ],
    );
  }

  Widget _buildDeviceSelectionBar() {
    final count = _selectedDevices.length;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Row(
        children: [
          Expanded(
            child: Text('$count selected',
                style: const TextStyle(fontWeight: FontWeight.w600)),
          ),
          FilledButton.icon(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: count == 0 ? null : _unlinkSelectedDevices,
            icon: const Icon(CupertinoIcons.minus_circle, size: 18),
            label: Text(count > 1 ? 'Unlink $count' : 'Unlink'),
          ),
        ],
      ),
    );
  }

  Widget _buildModernDeviceCard(Map<String, dynamic> device) {
    final name = device['device_name']?.toString() ?? '';
    final selected = _selectedDevices.contains(name);
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      decoration: BoxDecoration(
        color: selected
            ? kPrimaryColor.withValues(alpha: 0.12)
            : Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(kBorderRadius),
        border: Border.all(
            color: selected
                ? kPrimaryColor.withValues(alpha: 0.5)
                : Colors.grey.withValues(alpha: 0.1)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.03),
            blurRadius: 10,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: ListTile(
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(kBorderRadius)),
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        onTap: _selectingDevices ? () => _toggleDeviceSelected(name) : null,
        onLongPress: () {
          if (!_selectingDevices) setState(() => _selectingDevices = true);
          _toggleDeviceSelected(name);
        },
        leading: _selectingDevices
            ? Checkbox(
                value: selected,
                onChanged: (_) => _toggleDeviceSelected(name),
              )
            : CircleAvatar(
                backgroundColor: kPrimaryColor.withValues(alpha: 0.1),
                child:
                    const Icon(Icons.smartphone_rounded, color: kPrimaryColor),
              ),
        title: Text(name, style: const TextStyle(fontWeight: FontWeight.bold)),
        subtitle: Text(device['owner_email']?.toString() ?? '',
            style: const TextStyle(fontSize: 12)),
        trailing: _selectingDevices
            ? null
            : IconButton(
                icon: const Icon(CupertinoIcons.minus_circle,
                    color: Colors.redAccent),
                onPressed: () => _unlinkDevice(name),
              ),
      ),
    );
  }

  Widget _buildModernForwarderCard(Map<String, dynamic> device) {
    bool isPaused = (device['paused'] ?? 0) == 1;
    List amounts = device["amounts_to_forward"] != null
        ? (jsonDecode(device["amounts_to_forward"]) as List)
            .map((e) => e.toString())
            .toList()
        : [];

    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(kBorderRadius),
        border: Border.all(
          color: isPaused
              ? Colors.orange.withValues(alpha: 0.3)
              : Colors.grey.withValues(alpha: 0.1),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(device['device_name'] ?? 'Unknown',
                        style: const TextStyle(
                            fontWeight: FontWeight.bold, fontSize: 17)),
                    Text(device['owner_email'] ?? '',
                        style:
                            const TextStyle(fontSize: 12, color: Colors.grey)),
                  ],
                ),
              ),
              if (isPaused)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: Colors.orange.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Text("PAUSED",
                      style: TextStyle(
                          color: Colors.orange,
                          fontSize: 10,
                          fontWeight: FontWeight.bold)),
                ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 6,
            children: amounts.map((amt) => _buildAmountTag(amt)).toList(),
          ),
          const SizedBox(height: 12),
          _buildTransportSection(device),
          const Divider(height: 32, thickness: 0.5),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              _buildIconButton(Icons.edit_outlined, kPrimaryColor,
                  () => _editForwarder(device['id'])),
              const SizedBox(width: 8),
              _buildIconButton(
                isPaused ? Icons.play_arrow_rounded : Icons.pause_rounded,
                isPaused ? Colors.green : Colors.orange,
                () => _togglePause(device),
              ),
              const SizedBox(width: 8),
              _buildIconButton(Icons.delete_outline_rounded, Colors.redAccent,
                  () => _deleteForwarder(device['id'])),
            ],
          )
        ],
      ),
    );
  }

  Widget _buildTransportSection(Map<String, dynamic> device) {
    final name = device['device_name']?.toString() ?? '';
    final kind = parseForwardingTransportPreference(
      device['forwarding_transport'],
    );
    final lookup = _lanPeers[name];
    final unconfirmed = _lanUnconfirmedJobs[name] ?? 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text('Transport',
                style: TextStyle(fontSize: 12, color: Colors.grey)),
            const Spacer(),
            SegmentedButton<ForwardingTransportKind>(
              segments: const [
                ButtonSegment(
                  value: ForwardingTransportKind.online,
                  label: Text('Online'),
                  icon: Icon(Icons.cloud_outlined, size: 16),
                ),
                ButtonSegment(
                  value: ForwardingTransportKind.lan,
                  label: Text('LAN'),
                  icon: Icon(Icons.wifi_rounded, size: 16),
                ),
              ],
              selected: {kind},
              showSelectedIcon: false,
              onSelectionChanged: (selection) {
                if (selection.first != kind) {
                  _changeTransport(device, selection.first);
                }
              },
            ),
          ],
        ),
        if (kind == ForwardingTransportKind.lan) ...[
          const SizedBox(height: 8),
          _buildLanStatus(name, lookup),
          if (unconfirmed > 0)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '$unconfirmed LAN job(s) not yet received by $name; they will '
                'be retried over LAN.',
                style: const TextStyle(fontSize: 12, color: Colors.orange),
              ),
            ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              OutlinedButton.icon(
                onPressed: () => _openLanPairing(name),
                icon: const Icon(Icons.qr_code_scanner_rounded, size: 16),
                label: Text(lookup?.state == LanPeerLookupState.trusted
                    ? 'Pair again'
                    : 'Pair over LAN'),
              ),
              if (lookup?.state == LanPeerLookupState.trusted) ...[
                OutlinedButton(
                  onPressed: _probeLanDevices,
                  child: const Text('Check'),
                ),
                OutlinedButton(
                  onPressed: () => _unpairLan(name, revoke: true),
                  child: const Text('Revoke'),
                ),
              ],
              if (lookup?.peer != null)
                OutlinedButton(
                  onPressed: () => _unpairLan(name, revoke: false),
                  child: const Text('Remove pairing'),
                ),
            ],
          ),
        ],
      ],
    );
  }

  /// One LAN pairing: the BSAT device, its key fingerprint, its state and
  /// Check / Pair again / Revoke / Remove. Shown on both phones.
  Widget _buildLanPairingCard(LanPeer peer) {
    final name = peer.deviceName;
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(kBorderRadius),
        border: Border.all(color: Colors.grey.withValues(alpha: 0.1)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              CircleAvatar(
                backgroundColor: kPrimaryColor.withValues(alpha: 0.1),
                child: const Icon(Icons.wifi_rounded, color: kPrimaryColor),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(name,
                        style: const TextStyle(fontWeight: FontWeight.bold)),
                    Text('Key ${peer.displayId.substring(0, 19)}',
                        style:
                            const TextStyle(fontSize: 11, color: Colors.grey)),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          _buildLanStatus(name, _lanPeers[name]),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              if (peer.isTrusted)
                OutlinedButton(
                  onPressed: _probeLanDevices,
                  child: const Text('Check'),
                ),
              OutlinedButton(
                onPressed: () => _openLanPairing(name),
                child: const Text('Pair again'),
              ),
              if (peer.isTrusted)
                OutlinedButton(
                  onPressed: () => _unpairLan(name, revoke: true),
                  child: const Text('Revoke'),
                ),
              OutlinedButton(
                onPressed: () => _unpairLan(name, revoke: false),
                child: const Text('Remove'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildLanStatus(String name, LanPeerLookup? lookup) {
    final (IconData icon, Color color, String text) = switch (lookup?.state) {
      LanPeerLookupState.trusted => switch (_lanReachability[name]) {
          null => (
              Icons.sync_rounded,
              Colors.grey,
              'Paired · checking the local network…'
            ),
          LanReachability.reachable => (
              Icons.check_circle_rounded,
              Colors.green,
              'Paired and authenticated · reachable on this network'
            ),
          LanReachability.authenticationFailed => (
              Icons.gpp_bad_rounded,
              Colors.redAccent,
              'Paired, but authentication failed · pair again'
            ),
          LanReachability.notConfigured => (
              Icons.error_outline_rounded,
              Colors.redAccent,
              'LAN is not running on this phone · reopen the app'
            ),
          _ => (
              Icons.wifi_off_rounded,
              Colors.orange,
              'Paired · not reachable now (other network, or BSAT closed on '
                  '$name). Jobs wait for retry; they are never sent online.'
            ),
        },
      LanPeerLookupState.revoked => (
          Icons.block_rounded,
          Colors.redAccent,
          'Pairing revoked · pair again to use LAN'
        ),
      LanPeerLookupState.unavailable => (
          Icons.error_outline_rounded,
          Colors.redAccent,
          'Pairing record unreadable · remove it and pair again'
        ),
      _ => (
          Icons.link_off_rounded,
          Colors.orange,
          'Not paired · $name gets no new jobs until it is paired'
        ),
    };
    return Row(
      children: [
        Icon(icon, size: 16, color: color),
        const SizedBox(width: 6),
        Expanded(
          child: Text(text, style: TextStyle(fontSize: 12, color: color)),
        ),
      ],
    );
  }

  Widget _buildAmountTag(String text) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: kPrimaryColor.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(
        "KES $text",
        style: const TextStyle(
            color: kPrimaryColor, fontSize: 11, fontWeight: FontWeight.w600),
      ),
    );
  }

  Widget _buildIconButton(IconData icon, Color color, VoidCallback onPressed) {
    return Material(
      color: color.withValues(alpha: 0.1),
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onPressed,
        child: Padding(
          padding: const EdgeInsets.all(8.0),
          child: Icon(icon, size: 20, color: color),
        ),
      ),
    );
  }

  Widget _buildAddButton(VoidCallback onTap) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(15),
          child: Container(
            width: 50,
            height: 50,
            decoration: BoxDecoration(
              color: kPrimaryColor.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(15),
            ),
            child:
                const Icon(Icons.add_rounded, color: kPrimaryColor, size: 30),
          ),
        ),
      ),
    );
  }

  Widget _buildEmptyState(String message, IconData icon) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          children: [
            Icon(icon, color: Colors.grey.withValues(alpha: 0.3), size: 40),
            const SizedBox(height: 8),
            Text(message,
                style: const TextStyle(color: Colors.grey, fontSize: 13)),
          ],
        ),
      ),
    );
  }

  Widget _buildModernPendingItem(Map<String, dynamic> pairing) {
    final status = pairing['status'] ?? 'Pending';
    final requesterName = pairing['requester_name'] ?? 'Unknown';
    final targetName = pairing['recipient_name'] ?? 'Unknown';
    final isSentByMe = requesterName == myDeviceName;

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: kPrimaryColor.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: kPrimaryColor.withValues(alpha: 0.1)),
      ),
      child: Row(
        children: [
          Icon(
            isSentByMe ? Icons.outbox_rounded : Icons.move_to_inbox_rounded,
            color: kPrimaryColor,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  isSentByMe ? "To: $targetName" : "From: $requesterName",
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                Text(
                  "Status: $status",
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
              ],
            ),
          ),
          Row(
            children: [
              if (!isSentByMe)
                _buildIconButton(Icons.check_rounded, Colors.green, () {
                  _respondToPairing(pairing['id'].toString(), true);
                }),
              const SizedBox(width: 8),
              _buildIconButton(Icons.close_rounded, Colors.redAccent, () {
                _respondToPairing(pairing['id'].toString(), false);
              }),
            ],
          ),
        ],
      ),
    );
  }

  // Navigation Wrappers for cleaner code
  void _navigateToPairPage() async {
    await Navigator.of(context)
        .push(CupertinoPageRoute(builder: (_) => const PairDevicePage()));
    getData();
  }

  void _navigateToEditForwarder() async {
    await Navigator.of(context)
        .push(CupertinoPageRoute(builder: (_) => const EditForwarder()));
    getData();
  }
}
