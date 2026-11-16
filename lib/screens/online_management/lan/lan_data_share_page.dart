import 'package:bsat/components/dialogs/loading_dialog.dart';
import 'package:bsat/components/dialogs/show_error_dialog.dart';
import 'package:bsat/components/dialogs/success_dialog.dart';
import 'package:bsat/components/header.dart';
import 'package:bsat/screens/online_management/lan/lan_management.dart';
import 'package:bsat/services/lan/lan_data_transfer.dart';
import 'package:bsat/services/lan/lan_forwarding_bootstrap.dart';
import 'package:bsat/services/lan/lan_forwarding_service.dart';
import 'package:bsat/services/lan/lan_local_identity.dart';
import 'package:bsat/services/lan/lan_messages.dart';
import 'package:bsat/services/lan/lan_peer_store.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

/// Share (let paired phones download) and download My Replies and Clients
/// over LAN, between phones paired on the same network.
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
  final _preferences = SharedPreferencesService();

  late String _dataset = widget.initialDataset;
  bool _sharing = false;
  List<LanPeer> _peers = [];
  String? _selectedPeer;
  bool _loading = true;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final sharing = await _preferences.getShareRepliesClientsOverLan();
    final peers =
        (await LanPeerStore().all()).where((p) => p.isTrusted).toList();
    if (!mounted) return;
    setState(() {
      _sharing = sharing;
      _peers = peers;
      if (!_peers.any((p) => p.deviceName == _selectedPeer)) {
        _selectedPeer = _peers.length == 1 ? _peers.first.deviceName : null;
      }
      _loading = false;
    });
  }

  Future<void> _setSharing(bool value) async {
    await _preferences.setShareRepliesClientsOverLan(value);
    if (mounted) setState(() => _sharing = value);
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
    showLoadingDialog(context, text: 'Downloading $label...');
    try {
      await refreshLanForwarding();
      final result = await downloadDataOverLan(
        client: service,
        ownDeviceName: (await forwardingDeviceName() ?? '').trim(),
        deviceName: deviceName,
        dataset: _dataset,
      );
      if (!mounted) return;
      Navigator.of(context).pop();
      final skipped = result.received - result.added;
      await showSuccessDialog(
        context,
        text: 'Added ${result.added} ${label.toLowerCase()} from $deviceName.'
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

  @override
  Widget build(BuildContext context) {
    final hint = TextStyle(color: Theme.of(context).hintColor);
    return Scaffold(
      body: ListView(
        padding: EdgeInsets.zero,
        children: [
          header(context, 'Share over LAN'),
          Padding(
            padding: kPagePaddingInsets,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Share: this phone serves its data to paired phones.
                Container(
                  padding: kPagePaddingInsets,
                  decoration: _card(context),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Share from this phone',
                        style: TextStyle(
                            fontSize: 16, fontWeight: FontWeight.bold),
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Let paired phones download'),
                        subtitle: const Text(
                          'Phones paired with this one over LAN can download '
                          'My Replies and Clients from it.',
                        ),
                        value: _sharing,
                        onChanged: _setSharing,
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: kPagePadding),
                // Download: this phone asks a paired phone for its data.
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
                        'Both phones must be on the same network with BSAT '
                        'open, and the other phone must have "Let paired '
                        'phones download" on. Only what this phone does not '
                        'have yet is added; nothing here is overwritten.',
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
                        ],
                        selected: {_dataset},
                        onSelectionChanged: (value) =>
                            setState(() => _dataset = value.first),
                      ),
                      const SizedBox(height: kPagePadding),
                      Row(
                        children: [
                          const Expanded(
                            child: Text(
                              'LAN paired phones',
                              style: TextStyle(fontWeight: FontWeight.bold),
                            ),
                          ),
                          TextButton.icon(
                            onPressed: _openLanPairing,
                            icon: const Icon(CupertinoIcons.link),
                            label: const Text('Pair a phone'),
                          ),
                        ],
                      ),
                      if (_loading)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 24),
                          child: Center(child: CupertinoActivityIndicator()),
                        )
                      else if (_peers.isEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 24),
                          child: Center(
                            child: Text('No phones paired over LAN yet.',
                                style: hint),
                          ),
                        )
                      else
                        ..._peers.map(
                          (peer) => RadioListTile<String>(
                            contentPadding: EdgeInsets.zero,
                            value: peer.deviceName,
                            groupValue: _selectedPeer,
                            onChanged: (value) =>
                                setState(() => _selectedPeer = value),
                            title: Text(peer.deviceName,
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold)),
                            subtitle: Text(peer.displayId),
                            secondary: const Icon(CupertinoIcons.wifi),
                          ),
                        ),
                      const SizedBox(height: kPagePadding),
                      ElevatedButton.icon(
                        onPressed: _busy || _peers.isEmpty ? null : _download,
                        icon: const Icon(CupertinoIcons.arrow_down_circle),
                        label: Text('Download ${lanDataSetLabel(_dataset)}'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: kPrimaryColor,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(kBorderRadius),
                          ),
                        ),
                      ),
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
