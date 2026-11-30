import 'dart:async';

import 'package:bsat/components/data_transfer_progress.dart';
import 'package:bsat/components/dialogs/loading_dialog.dart';
import 'package:bsat/components/dialogs/show_error_dialog.dart';
import 'package:bsat/components/dialogs/success_dialog.dart';
import 'package:bsat/components/header.dart';
import 'package:bsat/screens/online_management/lan/lan_management.dart';
import 'package:bsat/screens/online_management/pair_device_page.dart';
import 'package:bsat/services/backend_service.dart';
import 'package:bsat/services/lan/lan_data_transfer.dart';
import 'package:bsat/services/lan/lan_forwarding_bootstrap.dart';
import 'package:bsat/services/lan/lan_forwarding_service.dart';
import 'package:bsat/services/lan/lan_local_identity.dart';
import 'package:bsat/services/lan/lan_messages.dart';
import 'package:bsat/services/lan/lan_peer_store.dart';
import 'package:bsat/services/online_data_transfer.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

/// Downloads My Replies and Clients from a paired phone, Online (through the
/// Internet, phones paired Online) or over LAN (same network, no Internet).
/// Paired phones may always download from this one; nothing is asked.
class LanDataSharePage extends StatefulWidget {
  /// The data set selected when the page opens ([LanDataSets]).
  final String initialDataset;

  const LanDataSharePage({
    super.key,
    this.initialDataset = LanDataSets.replies,
  });

  @override
  State<LanDataSharePage> createState() => _LanDataSharePageState();
}

class _LanDataSharePageState extends State<LanDataSharePage> {
  late String _dataset = widget.initialDataset;
  bool _overLan = false;
  List<Map<String, dynamic>> _onlineDevices = [];
  String? _selectedOnline;
  bool _loadingOnline = true;
  List<LanPeer> _peers = [];
  String? _selectedPeer;
  bool _loading = true;
  bool _busy = false;

  /// The LAN download running now, for its progress dialog.
  final ValueNotifier<DataTransferProgress?> _lanProgress =
      ValueNotifier(null);

  /// While an Online download waits or runs, re-reads its saved progress:
  /// the data may be added in the background, outside this page.
  Timer? _onlinePoll;

  @override
  void initState() {
    super.initState();
    _load();
    _loadOnline();
    OnlineDataTransfer.progress.addListener(_onOnlineProgress);
    OnlineDataTransfer.refreshProgress();
    _onOnlineProgress();
  }

  @override
  void dispose() {
    OnlineDataTransfer.progress.removeListener(_onOnlineProgress);
    _onlinePoll?.cancel();
    _lanProgress.dispose();
    super.dispose();
  }

  void _onOnlineProgress() {
    final active = OnlineDataTransfer.progress.value?.isFinished == false;
    if (active && _onlinePoll == null) {
      _onlinePoll = Timer.periodic(
        const Duration(seconds: 2),
        (_) => OnlineDataTransfer.refreshProgress(),
      );
    } else if (!active) {
      _onlinePoll?.cancel();
      _onlinePoll = null;
    }
    if (mounted) setState(() {});
  }

  Future<void> _loadOnline() async {
    if (mounted) setState(() => _loadingOnline = true);
    List<Map<String, dynamic>> devices;
    try {
      final response = await BackendService().get('/api/device/whitelisted');
      final refreshed = response['success'] == true
          ? await SQLiteService().refreshWhitelistedDevices(response['data'])
          : null;
      devices =
          refreshed ?? await SQLiteService().queryAll('whitelistedDevices');
    } catch (_) {
      devices = await SQLiteService().queryAll('whitelistedDevices');
    }
    if (!mounted) return;
    setState(() {
      _onlineDevices = devices;
      final names = devices.map((d) => d['device_name']?.toString()).toSet();
      if (!names.contains(_selectedOnline)) {
        _selectedOnline = devices.length == 1
            ? devices.first['device_name']?.toString()
            : null;
      }
      _loadingOnline = false;
    });
  }

  Future<void> _openOnlinePairing() async {
    await Navigator.of(context).push(
      CupertinoPageRoute(builder: (context) => const PairDevicePage()),
    );
    await _loadOnline();
  }

  Future<void> _requestOnline() async {
    final deviceName = _selectedOnline;
    if (deviceName == null) {
      showErrorDialog(context, 'Error', 'Please select a paired phone first.');
      return;
    }
    if (_busy) return;
    final label = lanDataSetLabel(_dataset);
    setState(() => _busy = true);
    showLoadingDialog(context, text: 'Requesting $label...');
    try {
      final response = await OnlineDataTransfer().request(deviceName, _dataset);
      if (!mounted) return;
      Navigator.of(context).pop();
      if (response['success'] == true) {
        await showSuccessDialog(
          context,
          text: 'Request sent to $deviceName. $label will be added '
              'automatically when it answers. You can follow the progress '
              'here and in the notification, even if you leave this page.',
        );
      } else {
        showErrorDialog(
          context,
          'Error',
          response['message']?.toString() ??
              'Could not send the request to $deviceName.',
        );
      }
    } catch (error) {
      if (!mounted) return;
      Navigator.of(context).pop();
      showErrorDialog(context, 'Error', 'Failed to request $label: $error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _load() async {
    final peers =
        (await LanPeerStore().all()).where((p) => p.isTrusted).toList();
    if (!mounted) return;
    setState(() {
      _peers = peers;
      if (!_peers.any((p) => p.deviceName == _selectedPeer)) {
        _selectedPeer = _peers.length == 1 ? _peers.first.deviceName : null;
      }
      _loading = false;
    });
  }

  Future<void> _openLanPairing() async {
    await Navigator.of(context).push(
      CupertinoPageRoute(builder: (context) => const LanManagementScreen()),
    );
    await _load();
  }

  Future<void> _download() async {
    final deviceName = _selectedPeer;
    if (deviceName == null) {
      showErrorDialog(context, 'Error', 'Please select a paired phone first.');
      return;
    }
    if (_busy) return;
    final service = LanForwardingService.instance;
    if (service == null) {
      showErrorDialog(context, 'Error', 'LAN is not available on this phone.');
      return;
    }
    final label = lanDataSetLabel(_dataset);
    setState(() => _busy = true);
    _lanProgress.value = DataTransferProgress(
      dataset: _dataset,
      deviceName: deviceName,
      stage: DataTransferStage.requesting,
    );
    showDataTransferProgressDialog(context, _lanProgress);
    try {
      await refreshLanForwarding();
      final result = await downloadDataOverLan(
        client: service,
        ownDeviceName: (await forwardingDeviceName() ?? '').trim(),
        deviceName: deviceName,
        dataset: _dataset,
        onProgress: (progress) => _lanProgress.value = progress,
      );
      if (!mounted) return;
      Navigator.of(context).pop();
      final skipped = result.received - result.added;
      await showSuccessDialog(
        context,
        text: _dataset == LanDataSets.settings
            ? 'Applied ${result.added} settings from $deviceName.'
            : 'Added ${result.added} ${label.toLowerCase()} from $deviceName.'
                '${skipped > 0 ? ' $skipped already on this phone were kept as they are.' : ''}',
      );
    } on LanDataDownloadException catch (error) {
      if (!mounted) return;
      Navigator.of(context).pop();
      showErrorDialog(context, 'Error', error.message);
    } catch (error) {
      if (!mounted) return;
      Navigator.of(context).pop();
      showErrorDialog(context, 'Error', 'Failed to download $label: $error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  BoxDecoration _card(BuildContext context) => BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(kBorderRadius),
      );

  ButtonStyle get _buttonStyle => ElevatedButton.styleFrom(
        backgroundColor: kPrimaryColor,
        foregroundColor: Colors.white,
        padding: const EdgeInsets.symmetric(vertical: 14),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(kBorderRadius),
        ),
      );

  Widget _sectionTitle(String title, VoidCallback onPair) => Row(
        children: [
          Expanded(
            child: Text(title,
                style: const TextStyle(fontWeight: FontWeight.bold)),
          ),
          TextButton.icon(
            onPressed: onPair,
            icon: const Icon(CupertinoIcons.link),
            label: const Text('Pair a phone'),
          ),
        ],
      );

  Widget _empty(String text, TextStyle hint) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 24),
        child: Center(child: Text(text, style: hint)),
      );

  static const _spinner = Padding(
    padding: EdgeInsets.symmetric(vertical: 24),
    child: Center(child: CupertinoActivityIndicator()),
  );

  List<Widget> _onlineSection(TextStyle hint) => [
        Text(
          'Through the Internet, from a phone paired Online. The other phone '
          'only needs Internet; BSAT answers in the background.',
          style: hint,
        ),
        const SizedBox(height: 8),
        _sectionTitle('Online paired phones', _openOnlinePairing),
        if (_loadingOnline)
          _spinner
        else if (_onlineDevices.isEmpty)
          _empty('No phones paired Online yet.', hint)
        else
          ..._onlineDevices.map((device) {
            final name = device['device_name']?.toString() ?? 'Unknown';
            final email = device['owner_email']?.toString() ?? '';
            return RadioListTile<String>(
              contentPadding: EdgeInsets.zero,
              value: name,
              groupValue: _selectedOnline,
              onChanged: (value) => setState(() => _selectedOnline = value),
              title: Text(name,
                  style: const TextStyle(fontWeight: FontWeight.bold)),
              subtitle: email.isEmpty ? null : Text(email),
              secondary: const Icon(CupertinoIcons.globe),
            );
          }),
        const SizedBox(height: kPagePadding),
        ElevatedButton.icon(
          onPressed: _busy || _onlineDevices.isEmpty || _onlineActive
              ? null
              : _requestOnline,
          icon: const Icon(CupertinoIcons.cloud_download),
          label: Text('Request ${lanDataSetLabel(_dataset)}'),
          style: _buttonStyle,
        ),
        if (OnlineDataTransfer.progress.value case final progress?) ...[
          const SizedBox(height: kPagePadding),
          Container(
            padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
            decoration: BoxDecoration(
              color: kPrimaryColor.withValues(alpha: 0.06),
              borderRadius: BorderRadius.circular(kBorderRadius),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: DataTransferProgressView(progress: progress)),
                if (progress.isFinished)
                  IconButton(
                    tooltip: 'Dismiss',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: OnlineDataTransfer.clearFinished,
                  )
                else
                  const SizedBox(width: 8),
              ],
            ),
          ),
        ],
      ];

  /// An Online download is still waiting or running: one at a time.
  bool get _onlineActive =>
      OnlineDataTransfer.progress.value?.isFinished == false;

  List<Widget> _lanSection(TextStyle hint) => [
        Text(
          'Directly from a phone paired over LAN, on the same network. No '
          'Internet is needed; BSAT must be running on the other phone.',
          style: hint,
        ),
        const SizedBox(height: 8),
        _sectionTitle('LAN paired phones', _openLanPairing),
        if (_loading)
          _spinner
        else if (_peers.isEmpty)
          _empty('No phones paired over LAN yet.', hint)
        else
          ..._peers.map(
            (peer) => RadioListTile<String>(
              contentPadding: EdgeInsets.zero,
              value: peer.deviceName,
              groupValue: _selectedPeer,
              onChanged: (value) => setState(() => _selectedPeer = value),
              title: Text(peer.deviceName,
                  style: const TextStyle(fontWeight: FontWeight.bold)),
              subtitle: Text(peer.displayId),
              secondary: const Icon(CupertinoIcons.wifi),
            ),
          ),
        const SizedBox(height: kPagePadding),
        ElevatedButton.icon(
          onPressed: _busy || _peers.isEmpty ? null : _download,
          icon: const Icon(CupertinoIcons.arrow_down_circle),
          label: Text('Download ${lanDataSetLabel(_dataset)}'),
          style: _buttonStyle,
        ),
      ];

  @override
  Widget build(BuildContext context) {
    final hint = TextStyle(color: Theme.of(context).hintColor);
    return Scaffold(
      body: ListView(
        padding: EdgeInsets.zero,
        children: [
          header(context, 'Share / Download'),
          Padding(
            padding: kPagePaddingInsets,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(
                  padding: kPagePaddingInsets,
                  decoration: _card(context),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Text(
                        'Download to this phone',
                        style: TextStyle(
                            fontSize: 16, fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        _dataset == LanDataSets.settings
                            ? 'Copies the other phone\'s settings to this '
                                'one: Settings, App Alert Notifications, '
                                'transaction strings and Custom Statuses. They '
                                'replace this phone\'s. Login, subscription, '
                                'pairings and SIMs are not copied.'
                            : 'Paired phones can always download from each '
                                'other; nothing has to be accepted on the '
                                'other phone. Only what this phone does not '
                                'have yet is added; nothing here is '
                                'overwritten.',
                        style: hint,
                      ),
                      const SizedBox(height: kPagePadding),
                      SegmentedButton<String>(
                        segments: const [
                          ButtonSegment(
                            value: LanDataSets.replies,
                            label: Text('My Replies'),
                            icon: Icon(CupertinoIcons.chat_bubble_text),
                          ),
                          ButtonSegment(
                            value: LanDataSets.clients,
                            label: Text('Clients'),
                            icon: Icon(CupertinoIcons.person_2),
                          ),
                          ButtonSegment(
                            value: LanDataSets.settings,
                            label: Text('Settings'),
                            icon: Icon(CupertinoIcons.gear),
                          ),
                        ],
                        selected: {_dataset},
                        onSelectionChanged: (value) =>
                            setState(() => _dataset = value.first),
                      ),
                      const SizedBox(height: 8),
                      SegmentedButton<bool>(
                        segments: const [
                          ButtonSegment(
                            value: false,
                            label: Text('Online'),
                            icon: Icon(CupertinoIcons.globe),
                          ),
                          ButtonSegment(
                            value: true,
                            label: Text('LAN'),
                            icon: Icon(CupertinoIcons.wifi),
                          ),
                        ],
                        selected: {_overLan},
                        onSelectionChanged: (value) =>
                            setState(() => _overLan = value.first),
                      ),
                      const SizedBox(height: kPagePadding),
                      if (_overLan)
                        ..._lanSection(hint)
                      else
                        ..._onlineSection(hint),
                    ],
                  ),
                ),
                const SizedBox(height: kPagePadding * 2),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
