import 'dart:convert';
import 'package:bsat/components/dialogs/confirm_delete_dialog.dart';
import 'package:bsat/components/dialogs/loading_dialog.dart';
import 'package:bsat/components/dialogs/show_error_dialog.dart';
import 'package:bsat/components/dialogs/success_dialog.dart';
import 'package:bsat/services/auth_service.dart';
import 'package:bsat/services/mpesa_service.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../components/header.dart';
import '../../utils/constants.dart';
import 'edit_online_offer.dart';

class MyOnlinePresencePage extends StatefulWidget {
  const MyOnlinePresencePage({super.key});

  @override
  State<MyOnlinePresencePage> createState() => _MyOnlinePresencePageState();
}

class _MyOnlinePresencePageState extends State<MyOnlinePresencePage> {
  final TextEditingController _linkController = TextEditingController();
  final _prefs = SharedPreferencesService();
  String oldlinkExtension = '';
  List<Map<String, dynamic>> offerData = [];

  final _mpesa = MpesaService();
  final _tillController = TextEditingController();
  final _storeController = TextEditingController();
  final _consumerKeyController = TextEditingController();
  final _consumerSecretController = TextEditingController();
  final _passkeyController = TextEditingController();
  bool _hasKeys = false;
  bool _mpesaConfigured = false;
  bool _mpesaEnabled = true;
  bool _mpesaSaving = false;

  // Customer care number shown on the shop page.
  final _careController = TextEditingController();
  String _savedCare = '';
  bool _careCustom = false;
  bool _careSaving = false;
  String? _careError;

  @override
  void initState() {
    super.initState();
    getData();
    _loadMpesaConfig();
    _loadCare();
  }

  @override
  void dispose() {
    for (final c in [
      _linkController,
      _tillController,
      _storeController,
      _consumerKeyController,
      _consumerSecretController,
      _passkeyController,
      _careController,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  // ... [Logic: getData, _loadLinkExtension remain identical to your source] ...
  Future<void> getData() async {
    await _loadLinkExtension();
    final offersResult =
        await AuthService().getOffers(linkExtension: oldlinkExtension);
    if (offersResult['success']) {
      offerData =
          List<Map<String, dynamic>>.from(offersResult['data']['offers']);
    }
    if (mounted) setState(() {});
  }

  Future<void> _loadLinkExtension() async {
    String? link = await _prefs.getLinkExtension();
    if (link != null) {
      _linkController.text = link;
      oldlinkExtension = link;
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Scaffold(
      body: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            header(context, 'Online Presence'),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const SizedBox(height: kPagePadding),
                  _buildSectionLabel('Public Identity'),
                  _buildLinkSection(theme),
                  const SizedBox(height: 16),
                  _buildCareSection(theme),
                  const SizedBox(height: 32),
                  _buildSectionLabel('Payment Configuration'),
                  _buildPaymentMethodCard(theme),
                  const SizedBox(height: 32),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      _buildSectionLabel('Active Offers'),
                      _buildAddButton(context),
                    ],
                  ),
                  const SizedBox(height: 12),
                  if (offerData.isEmpty)
                    _buildEmptyState()
                  else
                    ...offerData
                        .map((offer) => _buildModernOfferCard(context, offer)),
                  const SizedBox(height: 40),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // --- Modernist UI Components ---

  Widget _buildSectionLabel(String label) {
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 10),
      child: Text(
        label.toUpperCase(),
        style: const TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w800,
          letterSpacing: 1.2,
          // color: kGrayColor,
        ),
      ),
    );
  }

  Widget _buildLinkSection(ThemeData theme) {
    bool isChanged = _linkController.text != oldlinkExtension;

    return Container(
      decoration: BoxDecoration(
        color: theme.cardColor,
        borderRadius: BorderRadius.circular(kBorderRadius),
        border: Border.all(color: theme.dividerColor.withValues(alpha: 0.05)),
      ),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                const Icon(CupertinoIcons.link, size: 18, color: kPrimaryColor),
                const SizedBox(width: 12),
                const Text('bingwa.$kBaseAppUrl/',
                    style: TextStyle(fontSize: 14)),
                Expanded(
                  child: TextField(
                    controller: _linkController,
                    style: const TextStyle(
                        fontWeight: FontWeight.bold, fontSize: 14),
                    decoration: const InputDecoration(
                      isDense: true,
                      contentPadding: EdgeInsets.zero,
                      border: InputBorder.none,
                      hintText: 'username',
                    ),
                    onChanged: (v) => setState(() {}),
                  ),
                ),
              ],
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            decoration: BoxDecoration(
              color: theme.dividerColor.withValues(alpha: 0.03),
              borderRadius:
                  const BorderRadius.vertical(bottom: Radius.circular(20)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: TextButton.icon(
                    onPressed: () {
                      Clipboard.setData(ClipboardData(
                          text:
                              'https://bingwa.$kBaseAppUrl/${_linkController.text}'));
                      ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Link copied')));
                    },
                    icon: const Icon(CupertinoIcons.doc_on_doc, size: 16),
                    label: const Text('Copy'),
                    style: TextButton.styleFrom(foregroundColor: kGrayColor),
                  ),
                ),
                const VerticalDivider(),
                Expanded(
                  child: TextButton.icon(
                    onPressed:
                        !isChanged ? null : () async => _handleUpdateLink(),
                    icon: const Icon(CupertinoIcons.cloud_upload, size: 16),
                    label: const Text('Update'),
                    style: TextButton.styleFrom(
                      foregroundColor: isChanged
                          ? kPrimaryColor
                          : kGrayColor.withValues(alpha: 0.4),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _loadCare() async {
    final r = await _mpesa.getShopProfile();
    if (!mounted || r['success'] != true) return;
    setState(() {
      _savedCare = r['careNumber']?.toString() ?? '';
      _careCustom = r['custom'] == true;
      _careController.text = _savedCare;
    });
  }

  Future<void> _saveCare() async {
    setState(() {
      _careSaving = true;
      _careError = null;
    });
    final r = await _mpesa.saveShopProfile(_careController.text);
    if (!mounted) return;
    setState(() {
      _careSaving = false;
      if (r['success'] == true) {
        _savedCare = r['careNumber']?.toString() ?? '';
        _careCustom = r['custom'] == true;
        _careController.text = _savedCare;
      } else {
        _careError = r['message']?.toString();
      }
    });
    if (r['success'] == true) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Customer care number saved')));
    }
  }

  /// The number customers call from the shop page if they don't get their
  /// bundle (there are no reversals from the page).
  Widget _buildCareSection(ThemeData theme) {
    final changed = _careController.text.trim() != _savedCare;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: theme.cardColor,
        borderRadius: BorderRadius.circular(kBorderRadius),
        border: Border.all(color: theme.dividerColor.withValues(alpha: 0.05)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(CupertinoIcons.phone, size: 18, color: kPrimaryColor),
              const SizedBox(width: 12),
              const Expanded(
                child: Text('Customer care number',
                    style: TextStyle(fontWeight: FontWeight.w700)),
              ),
              TextButton(
                onPressed: !changed || _careSaving ? null : _saveCare,
                child: Text(_careSaving ? 'Saving…' : 'Save'),
              ),
            ],
          ),
          TextField(
            controller: _careController,
            keyboardType: TextInputType.phone,
            decoration: InputDecoration(
              isDense: true,
              hintText: '07XX XXX XXX',
              errorText: _careError,
            ),
            onChanged: (_) => setState(() => _careError = null),
          ),
          const SizedBox(height: 8),
          Text(
            _careCustom || _savedCare.isEmpty
                ? 'Shown on your shop link. Customers who do not get their '
                    'bundle call you on this number.'
                : 'Shown on your shop link: the number you signed up with. '
                    'Customers who do not get their bundle call you on it.',
            style: const TextStyle(fontSize: 12, color: kGrayColor),
          ),
        ],
      ),
    );
  }

  Widget _mpesaField(
    ThemeData theme,
    TextEditingController controller,
    String label, {
    String? hint,
    bool secret = false,
    bool digits = false,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: TextField(
        controller: controller,
        obscureText: secret,
        enableSuggestions: !secret,
        autocorrect: false,
        keyboardType: digits ? TextInputType.number : TextInputType.text,
        decoration: InputDecoration(
          isDense: true,
          filled: true,
          fillColor: theme.scaffoldBackgroundColor,
          labelText: label,
          hintText: hint,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(kBorderRadius),
            borderSide: BorderSide.none,
          ),
        ),
      ),
    );
  }

  Widget _buildPaymentMethodCard(ThemeData theme) {
    final keysHint = _hasKeys ? 'Saved • leave blank to keep' : null;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: theme.cardColor,
        borderRadius: BorderRadius.circular(kBorderRadius),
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
                    const Text('M-Pesa Till (Buy Goods)',
                        style: TextStyle(fontWeight: FontWeight.w700)),
                    const SizedBox(height: 2),
                    Text(
                      _mpesaConfigured
                          ? (_mpesaEnabled
                              ? 'Customers pay into your own Till from your link.'
                              : 'Online payments are switched off.')
                          : 'Add your Till and Daraja keys to accept M-Pesa on your link.',
                      style: const TextStyle(fontSize: 12, color: kGrayColor),
                    ),
                  ],
                ),
              ),
              if (_mpesaConfigured)
                CupertinoSwitch(
                  value: _mpesaEnabled,
                  activeTrackColor: kPrimaryColor,
                  onChanged: _mpesaSaving
                      ? null
                      : (v) {
                          setState(() => _mpesaEnabled = v);
                          _saveMpesaConfig();
                        },
                ),
            ],
          ),
          if (_mpesaConfigured) ...[
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: (_mpesaEnabled ? kPrimaryColor : kGrayColor)
                    .withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(kBorderRadius),
              ),
              child: Row(
                children: [
                  Icon(
                    _mpesaEnabled
                        ? CupertinoIcons.checkmark_seal_fill
                        : CupertinoIcons.pause_circle,
                    size: 18,
                    color: _mpesaEnabled ? kPrimaryColor : kGrayColor,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _mpesaEnabled
                          ? 'Connected: Till ${_tillController.text}. Keys saved securely. '
                              'Fill the key fields only to change them.'
                          : 'Till ${_tillController.text} saved, but payments are off.',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                  child: _mpesaField(theme, _tillController, 'Till number',
                      digits: true)),
              const SizedBox(width: 10),
              Expanded(
                  child: _mpesaField(theme, _storeController, 'Store number',
                      digits: true)),
            ],
          ),
          _mpesaField(theme, _consumerKeyController, _hasKeys ? 'Consumer Key (saved)' : 'Consumer Key',
              hint: keysHint, secret: true),
          _mpesaField(theme, _consumerSecretController, _hasKeys ? 'Consumer Secret (saved)' : 'Consumer Secret',
              hint: keysHint, secret: true),
          _mpesaField(theme, _passkeyController, _hasKeys ? 'Passkey (saved)' : 'Passkey',
              hint: keysHint, secret: true),
          const Text(
            'Get these from your app on developer.safaricom.co.ke (Go-Live). '
            'They are encrypted on the server and never shown again.',
            style: TextStyle(fontSize: 11, color: kGrayColor),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _mpesaSaving ? null : _saveMpesaConfig,
              icon: _mpesaSaving
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: Colors.white))
                  : const Icon(CupertinoIcons.checkmark_shield, size: 18),
              label: Text(_mpesaSaving ? 'Checking with Safaricom…' : 'Save'),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _loadMpesaConfig() async {
    final cfg = await _mpesa.getAgentConfig();
    if (!mounted || cfg['success'] != true) return;
    setState(() {
      _hasKeys = cfg['hasKeys'] == true;
      // Old servers report a BSAT-Till setup (no own keys) as configured.
      _mpesaConfigured = cfg['configured'] == true && _hasKeys;
      _mpesaEnabled = cfg['enabled'] != false;
      _tillController.text = cfg['tillNumber']?.toString() ?? '';
      _storeController.text = cfg['storeNumber']?.toString() ?? '';
    });
  }

  Future<void> _saveMpesaConfig() async {
    FocusScope.of(context).unfocus();
    setState(() => _mpesaSaving = true);
    final res = await _mpesa.saveAgentConfig(
      tillNumber: _tillController.text,
      storeNumber: _storeController.text,
      consumerKey: _consumerKeyController.text,
      consumerSecret: _consumerSecretController.text,
      passkey: _passkeyController.text,
      enabled: _mpesaEnabled,
    );
    if (!mounted) return;
    setState(() => _mpesaSaving = false);
    if (res['success'] == true) {
      _consumerKeyController.clear();
      _consumerSecretController.clear();
      _passkeyController.clear();
      setState(() {
        _mpesaConfigured = true;
        _mpesaEnabled = res['enabled'] != false;
        _hasKeys = true;
      });
      showSuccessDialog(context,
          text: _mpesaEnabled
              ? 'M-Pesa payments are on for your link.'
              : 'Online payments switched off.');
    } else {
      showErrorDialog(
          context, 'M-Pesa settings', res['message'] ?? 'Could not save.');
      _loadMpesaConfig();
    }
  }

  /// The API returns `offer_data` from a MySQL JSON column, which arrives
  /// already decoded as an object. Older responses sent it as a string.
  static Map<String, dynamic> _parseOfferData(dynamic raw) {
    if (raw is Map) return Map<String, dynamic>.from(raw);
    if (raw is String && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      } catch (_) {}
    }
    return <String, dynamic>{};
  }

  Widget _buildModernOfferCard(
      BuildContext context, Map<String, dynamic> offer) {
    final offerData = _parseOfferData(offer['offer_data']);
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(kBorderRadius),
        border: Border.all(color: kPrimaryColor.withValues(alpha: 0.05)),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: kPrimaryColor.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(kBorderRadius),
            ),
            child: const Icon(CupertinoIcons.cart_fill, color: kPrimaryColor),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'KSH ${offerData['amount']}',
                  style: const TextStyle(
                      fontWeight: FontWeight.w900, fontSize: 18),
                ),
                Text(
                  '${offerData['bundleQuantity']} ${offerData['bundleQuantityUnit']} • ${offerData['duration']} ${offerData['durationUnit']}',
                  style: const TextStyle(color: kPrimaryColor, fontSize: 14),
                ),
              ],
            ),
          ),
          IconButton(
            onPressed: () => _editOffer(offer),
            icon:
                const Icon(CupertinoIcons.pencil_circle, color: kPrimaryColor),
          ),
          IconButton(
            onPressed: () => _deleteOffer(offer['id']),
            icon: const Icon(CupertinoIcons.trash_circle, color: kErrorColor),
          ),
        ],
      ),
    );
  }

  Widget _buildAddButton(BuildContext context) {
    return GestureDetector(
      onTap: () => _editOffer(null),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: kPrimaryColor,
          borderRadius: BorderRadius.circular(kBorderRadius),
        ),
        child: const Row(
          children: [
            Icon(Icons.add, color: Colors.white, size: 16),
            SizedBox(width: 4),
            Text('ADD',
                style: TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                    fontSize: 12)),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyState() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(40),
        child: Text('No active offers found.',
            style: TextStyle(color: kGrayColor.withValues(alpha: 0.5))),
      ),
    );
  }

  // --- Action Handlers ---

  Future<void> _handleUpdateLink() async {
    HapticFeedback.mediumImpact();
    showLoadingDialog(context, text: "Updating Link...");
    final result = await AuthService()
        .updateLinkExtension(newLinkExtension: _linkController.text);
    if (!mounted) return;
    Navigator.pop(context); // close loading
    if (result['success']) {
      final saved = result['linkExtension'] as String? ?? _linkController.text;
      await _prefs.setLinkExtension(saved);
      _linkController.text = saved;
      oldlinkExtension = saved;
      if (!mounted) return;
      showSuccessDialog(context, text: "Identity updated.");
      setState(() {});
    } else {
      showErrorDialog(context, "Error", result['message']);
    }
  }

  void _editOffer(Map<String, dynamic>? offer) async {
    await Navigator.of(context).push(CupertinoPageRoute(
      builder: (_) => EditOnlineOffer(
        index: offer?['id'],
        existingData:
            offer != null ? _parseOfferData(offer['offer_data']) : null,
      ),
    ));
    getData();
  }

  void _deleteOffer(int id) async {
    final confirmed = await showConfirmDeleteDialog(context) ?? false;
    if (confirmed && mounted) {
      showLoadingDialog(context, text: "Removing...");
      final response = await AuthService().deleteOnlineOffer(id);
      if (!mounted) return;
      Navigator.pop(context);
      if (response['success']) {
        showSuccessDialog(context, text: "Offer removed.");
        getData();
      }
    }
  }
}
