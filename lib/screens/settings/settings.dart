import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/utils/reply_number_audit.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:bsat/utils/logger.dart';
import 'package:bsat/services/backend_service.dart';
import 'package:bsat/services/auth_service.dart';
import 'package:bsat/screens/online_management/login.dart';

// Assuming these imports remain the same
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/services/sms_buy_for_another.dart';
import '../../providers/theme_provider.dart';
import '../../components/dialogs/clear_history_dialog.dart';
import '../../utils/constants.dart';
import '../../utils/theme.dart';
import '../../utils/ui.dart';
import '../offers/download_offers_page.dart';
import '../online_management/lan/lan_data_share_page.dart';
import '../../services/lan/lan_messages.dart' show LanDataSets;
import 'app_alert_notifications.dart';
import 'custom_statuses.dart';
import 'updater.dart';

class SettingsPage extends StatefulWidget {
  final bool isDashboard;
  const SettingsPage({super.key, this.isDashboard = false});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  final sharedPreferencesService = SharedPreferencesService();
  final TextEditingController _postfixController = TextEditingController();
  final TextEditingController _retryController = TextEditingController();
  final TextEditingController _bingwaRetryController = TextEditingController();
  final TextEditingController _deleteDurationController =
      TextEditingController();

  final TextEditingController _forwardUnavailableLimitController =
      TextEditingController();

  int unavailableLimit = 0;

  bool autoSaveContacts = false;

  bool useSignature = false;
  bool autoSwitch = false;
  bool forwardMaskedMessages = false;
  bool autoScheduleFailed = false;
  bool smsBuyForAnother = false;
  bool downloadOffers = true;
  bool stalePendingRetry = false;
  int stalePendingRetryMinutes = kStalePendingRetryDefaultMinutes;
  bool bingwaAutoRetry = false;

  @override
  void initState() {
    super.initState();
    _loadSettings();
  }

  Future<void> _loadSettings() async {
    autoSaveContacts =
        await sharedPreferencesService.getAutoSaveContacts() ?? false;
    _postfixController.text =
        await sharedPreferencesService.getPostfixContactName() ?? '';
    _retryController.text =
        (await sharedPreferencesService.getRetryMinutes() ?? '').toString();
    _deleteDurationController.text =
        (await sharedPreferencesService.getAutoDeleteAfterNumberOfDays() ?? '')
            .toString();
    useSignature = await sharedPreferencesService.getUseSignature() ?? true;
    autoSwitch = await sharedPreferencesService.getCanAutoSwitch() ?? true;
    forwardMaskedMessages =
        await sharedPreferencesService.getForwardMaskedMessages() ?? false;

    unavailableLimit =
        await sharedPreferencesService.getForwardUnavailableLimit() ?? 0;

    _forwardUnavailableLimitController.text = unavailableLimit.toString();
    autoScheduleFailed =
        await sharedPreferencesService.getAutoScheduleFailed() ?? false;
    downloadOffers = await sharedPreferencesService.getDownloadOffers() ?? true;
    smsBuyForAnother = await SmsBuyForAnother.isEnabled();
    stalePendingRetry =
        await sharedPreferencesService.getStalePendingRetryEnabled();
    stalePendingRetryMinutes =
        await sharedPreferencesService.getStalePendingRetryMinutes();
    bingwaAutoRetry =
        await sharedPreferencesService.getBingwaAutoRetryEnabled();
    _bingwaRetryController.text =
        (await sharedPreferencesService.getBingwaAutoRetryDelayMinutes())
            .toString();

    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Scaffold(
      backgroundColor: theme.scaffoldBackgroundColor,
      appBar: AppBar(
        title: const Text('Settings'),
        automaticallyImplyLeading: !widget.isDashboard,
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        children: [
          _buildSectionTitle('General'),
          _buildGroup([
            _buildToggleTile(
              label: 'Auto Save Contacts',
              value: autoSaveContacts,
              onChanged: (val) async {
                setState(() => autoSaveContacts = val);
                await sharedPreferencesService.setAutoSaveContacts(val);
              },
            ),
            if (autoSaveContacts)
              _buildInputTile(
                label: 'Name Prefix',
                controller: _postfixController,
                hint: 'e.g. Customer',
                onSave: () => _saveField('Prefix', _postfixController.text,
                    sharedPreferencesService.setPostfixCOntactName),
              ),
          ]),
          _buildSectionTitle('Forwarding'),
          _buildGroup([
            _buildToggleTile(
              label: 'Forward unavailable amounts',
              hint: 'To help other devices calculate too',
              value: unavailableLimit > 0,
              onChanged: (val) async {
                if (!val) {
                  // If turning off, set limit to 0
                  await sharedPreferencesService.setForwardUnavailableLimit(0);
                  setState(() => unavailableLimit = 0);
                } else {
                  // If turning on, set to a default value if it was previously 0
                  if (unavailableLimit == 0) {
                    unavailableLimit = 400; // Default value when enabling
                    await sharedPreferencesService
                        .setForwardUnavailableLimit(unavailableLimit);
                    _forwardUnavailableLimitController.text =
                        unavailableLimit.toString();
                  }
                  setState(() => unavailableLimit = unavailableLimit);
                }
              },
            ),
            // Divider(height: 1, color: theme.dividerColor.withOpacity(0.1)),
            if (unavailableLimit > 0)
              _buildInputTile(
                label: 'Highest amount to forward (KSH)',
                controller: _forwardUnavailableLimitController,
                hint: 'Highest "unavailable" amount that can be forwarded',
                keyboardType: TextInputType.number,
                onSave: () => _saveNumber(
                  'Forward Limit',
                  _forwardUnavailableLimitController.text,
                  (val) async {
                    await sharedPreferencesService
                        .setForwardUnavailableLimit(val);
                    if (mounted) setState(() => unavailableLimit = val);
                  },
                ),
              ),

            const Divider(),

            _buildToggleTile(
              label: 'Forward Masked Messages',
              hint: 'Forward masked messages the same way as unmasked messages',
              value: forwardMaskedMessages,
              onChanged: (val) async {
                setState(() => forwardMaskedMessages = val);
                await sharedPreferencesService.setForwardMaskedMessages(val);
              },
            ),
          ]),
          _buildSectionTitle('Risk detection and avoidance'),
          _buildGroup(
            [
              // forward unmasked messages

              _buildToggleTile(
                  label: 'Detect code changes',
                  hint: 'Use signatures to detect if USSD code has changed.',
                  value: useSignature,
                  onChanged: (val) async {
                    setState(() => useSignature = val);
                    await sharedPreferencesService.setUseSignature(val);
                  }),

              if (useSignature)
                _buildToggleTile(
                  label: 'Auto-switch when change is detected',
                  hint:
                      'Automatically switch to the new code when changes are detected. experimental',
                  value: autoSwitch,
                  onChanged: (val) async {
                    setState(() => autoSwitch = val);
                    await sharedPreferencesService.setCanAutoSwitch(val);
                  },
                ),
            ],
          ),
          _buildSectionTitle('Automation'),
          _buildGroup([
            // _buildToogleTile(
            //   label: 'Automatically retry failed recommendations',
            //   value: (await sharedPreferencesService.getRetryMinutes() ?? 0) > 0,
            //   onChanged: (val) async {
            //     if (!val) {
            //       await sharedPreferencesService.setRetryMinutes(0);
            //       _retryController.text = '0';
            //     }
            //     setState(() {});
            //   },
            // ),
            _buildInputTile(
              label:
                  'Times to auto-retry failed/error recommendations (minutes). '
                  'Bingwa (*180*) codes: see the setting below',
              controller: _retryController,
              hint: '0',
              keyboardType: TextInputType.number,
              onSave: () => _saveNumber(
                  'Retry',
                  _retryController.text,
                  (val) async =>
                      await sharedPreferencesService.setRetryMinutes(val)),
            ),
            const Divider(),
            _buildToggleTile(
              label: 'Auto-retry Bingwa (*180*) errors',
              hint: 'Off: a Bingwa sale that ends in Error or Timed out waits '
                  'for you to retry it. On: BSAT retries it by itself after '
                  'the time below. A sale that went through after all would '
                  'be sold again, and Safaricom pays no commission on it.',
              value: bingwaAutoRetry,
              onChanged: (val) async {
                setState(() => bingwaAutoRetry = val);
                await sharedPreferencesService.setBingwaAutoRetryEnabled(val);
              },
            ),
            if (bingwaAutoRetry)
              _buildInputTile(
                label: 'Retry Bingwa errors after (minutes, 0 to '
                    '$kBingwaAutoRetryMaxMinutes)',
                controller: _bingwaRetryController,
                hint: '$kBingwaAutoRetryDefaultMinutes',
                keyboardType: TextInputType.number,
                onSave: () {
                  final minutes =
                      int.tryParse(_bingwaRetryController.text.trim());
                  if (minutes == null ||
                      minutes < 0 ||
                      minutes > kBingwaAutoRetryMaxMinutes) {
                    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                      content: Text('Enter minutes from 0 to '
                          '$kBingwaAutoRetryMaxMinutes'),
                    ));
                    return;
                  }
                  _saveNumber(
                    'Bingwa retry delay',
                    _bingwaRetryController.text,
                    (val) async => await sharedPreferencesService
                        .setBingwaAutoRetryDelayMinutes(val),
                  );
                },
              ),
            const Divider(),
            _buildToggleTile(
              label: 'Auto-retry long pending transactions',
              hint:
                  'Retry transactions left in Successful(Pending) with no reply from Safaricom. A retry can buy again if Safaricom completed the first request.',
              value: stalePendingRetry,
              onChanged: (val) async {
                setState(() => stalePendingRetry = val);
                await sharedPreferencesService.setStalePendingRetryEnabled(val);
                await sharedPreferencesService
                    .setStalePendingRetryMinutes(stalePendingRetryMinutes);
              },
            ),
            if (stalePendingRetry)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Expanded(
                          child: Text('Retry after',
                              style: TextStyle(
                                  fontSize: 16, fontWeight: FontWeight.w500)),
                        ),
                        Text(
                          stalePendingRetryMinutes == 0
                              ? 'At once'
                              : '$stalePendingRetryMinutes min',
                          style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                              color: kPrimaryColor),
                        ),
                      ],
                    ),
                    Slider(
                      value: stalePendingRetryMinutes.toDouble(),
                      min: 0,
                      max: kStalePendingRetryMaxMinutes.toDouble(),
                      divisions: kStalePendingRetryMaxMinutes,
                      label: '$stalePendingRetryMinutes min',
                      onChanged: (v) =>
                          setState(() => stalePendingRetryMinutes = v.round()),
                      onChangeEnd: (v) => sharedPreferencesService
                          .setStalePendingRetryMinutes(v.round()),
                    ),
                    if (stalePendingRetryMinutes < 5)
                      const Padding(
                        padding: EdgeInsets.only(bottom: 8),
                        child: Text(
                          'Safaricom often replies within a few minutes. A '
                          'very short time can buy the same bundle twice.',
                          style: TextStyle(fontSize: 12, color: kWarningColor),
                        ),
                      ),
                  ],
                ),
              ),
            const Divider(),
            // automatically schedule "Recommendation failed" clients next midnight
            _buildToggleTile(
              label: 'Auto-schedule failed recommendations',
              hint:
                  'Automatically schedule clients with "Recommendation failed" status for the next day at midnight.',
              value: autoScheduleFailed,
              onChanged: (val) async {
                setState(() => autoScheduleFailed = val);
                await sharedPreferencesService.setAutoScheduleFailed(val);
              },
            ),
            const Divider(),
            ListTile(
              title: const Text('App Alert Notifications',
                  style: TextStyle(fontWeight: FontWeight.w600)),
              subtitle: const Text(
                  'Alarms for failed transactions, low airtime, low units, '
                  'weak network and already-recommended customers.'),
              trailing: const Icon(CupertinoIcons.forward, size: 18),
              onTap: () {
                Navigator.push(
                  context,
                  MaterialPageRoute(
                      builder: (context) => const AppAlertNotificationsPage()),
                );
              },
            ),
            const Divider(),
            _buildToggleTile(
              label: 'Buy for another number by SMS',
              hint: 'No data needed. The customer texts the number the bundle '
                  'is for (e.g. 0712345678) to this phone, then pays. Their '
                  'next payment within 30 minutes goes to that number.',
              value: smsBuyForAnother,
              onChanged: (val) async {
                setState(() => smsBuyForAnother = val);
                await SmsBuyForAnother.setEnabled(val);
              },
            ),
            const Divider(),
            ListTile(
              title: const Text('Custom Statuses',
                  style: TextStyle(fontWeight: FontWeight.w600)),
              subtitle: const Text(
                  'Define custom patterns to match transaction statuses.'),
              trailing: const Icon(CupertinoIcons.forward, size: 18),
              onTap: () {
                Navigator.push(
                  context,
                  MaterialPageRoute(builder: (context) => CustomStatusesPage()),
                );
              },
            ),
          ]),
          _buildSectionTitle('Appearance'),
          _buildThemeSelector(),
          _buildSectionTitle('Data Management'),
          _buildGroup([
            _buildToggleTile(
              label: 'Download offers',
              hint:
                  'Allow this device to send and receive offer updates from paired BSAT phones.',
              value: downloadOffers,
              onChanged: (val) async {
                setState(() => downloadOffers = val);
                await sharedPreferencesService.setDownloadOffers(val);
              },
            ),
            const Divider(),
            ListTile(
              title: const Text('Get offers from another BSAT phone',
                  style: TextStyle(fontWeight: FontWeight.w600)),
              subtitle: const Text(
                  'Request offers from a paired device and replace local offers.'),
              trailing: const Icon(CupertinoIcons.arrow_down_circle,
                  color: kPrimaryColor, size: 20),
              onTap: () {
                Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (context) => const DownloadOffersPage(),
                  ),
                );
              },
            ),
            const Divider(),
            ListTile(
              title: const Text('Copy settings from another BSAT phone',
                  style: TextStyle(fontWeight: FontWeight.w600)),
              subtitle: const Text(
                  'Set this phone up like a paired phone, over LAN or Online: '
                  'Settings, App Alert Notifications and Custom Statuses.'),
              trailing: const Icon(CupertinoIcons.arrow_down_circle,
                  color: kPrimaryColor, size: 20),
              onTap: () async {
                await Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (context) => const LanDataSharePage(
                        initialDataset: LanDataSets.settings),
                  ),
                );
                // Settings may have been replaced while away.
                if (mounted) _loadSettings();
              },
            ),
            Divider(
                height: 1, color: theme.dividerColor.withValues(alpha: 0.1)),
            ListTile(
              title: const Text('Check replies naming other numbers',
                  style: TextStyle(fontWeight: FontWeight.w600)),
              subtitle: const Text(
                  'Finds Safaricom replies that name other customers, and any '
                  'of those numbers with no payment of their own'),
              trailing: const Icon(CupertinoIcons.search,
                  color: kIndigoColor, size: 20),
              onTap: _handleReplyNumberAudit,
            ),
            Divider(
                height: 1, color: theme.dividerColor.withValues(alpha: 0.1)),
            ListTile(
              title: const Text('Send Logs to Developer',
                  style: TextStyle(fontWeight: FontWeight.w600)),
              trailing: const Icon(CupertinoIcons.paperplane,
                  color: kIndigoColor, size: 20),
              onTap: _handleSendLogs,
            ),
            // divider
            Divider(
                height: 1, color: theme.dividerColor.withValues(alpha: 0.1)),
            // clear logs
            ListTile(
              title: const Text('Clear Logs',
                  style: TextStyle(fontWeight: FontWeight.w600)),
              trailing: const Icon(CupertinoIcons.delete,
                  color: kWarningColor, size: 20),
              onTap: () async {
                await BsatLogger.logFile?.writeAsString('');
                if (!context.mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('Logs cleared')),
                );
              },
            ),
            ListTile(
              title: const Text('Clear Transaction History',
                  style: TextStyle(
                      color: kErrorColor, fontWeight: FontWeight.w600)),
              trailing: const Icon(CupertinoIcons.delete,
                  color: kErrorColor, size: 20),
              onTap: _handleDeleteHistory,
            ),
            _buildInputTile(
              label: 'Auto-delete transaction history after (days)',
              controller: _deleteDurationController,
              hint: '0 to disable',
              keyboardType: TextInputType.number,
              onSave: () => _saveNumber(
                  'Duration',
                  _deleteDurationController.text,
                  (val) async => await sharedPreferencesService
                      .setAutoDeleteAfterNumberOfDays(val)),
            ),
          ]),
          _buildSectionTitle('About'),
          _buildGroup([
            ListTile(
              title: const Text('App Version'),
              subtitle: FutureBuilder<PackageInfo>(
                future: PackageInfo.fromPlatform(),
                builder: (context, snapshot) {
                  if (snapshot.connectionState == ConnectionState.waiting) {
                    return const Text('Loading...');
                  } else if (snapshot.hasError) {
                    return const Text('Error loading version');
                  } else {
                    return Text(snapshot.data?.version ?? 'Unknown');
                  }
                },
              ),
            ),
            // check for updates. killswitch page
            ListTile(
              title: const Text('Check for updates'),
              trailing: const Icon(CupertinoIcons.refresh,
                  color: kPrimaryColor, size: 20),
              onTap: () {
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (context) =>
                        // KillswitchScreen(
                        //   config: KillswitchConfig(
                        //     updateUrl: 'https://api.$kBaseUrl/api/general/download-app?arch_type=$arch',
                        //     message: '',
                        //     daysRemaining: 1000,
                        //     enforcement: KillswitchEnforcement.safe,
                        //   ),
                        ApkDownloaderPage(),
                  ),
                );
              },
            ),
          ]),
          const SizedBox(height: 50),
        ],
      ),
    );
  }

  // --- UI Components ---

  Widget _buildSectionTitle(String title) {
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 8, top: 24),
      child: Text(
        title.toUpperCase(),
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w800,
          letterSpacing: 1.1,
          color: Theme.of(context).hintColor,
        ),
      ),
    );
  }

  Widget _buildGroup(List<Widget> children) {
    return Container(
      decoration: surfaceDecoration(context),
      clipBehavior: Clip.antiAlias,
      // Material, so the rows' ink ripples draw on the card, not under it.
      child: Material(
        type: MaterialType.transparency,
        child: Column(children: children),
      ),
    );
  }

  Widget _buildToggleTile({
    required String label,
    required bool value,
    required ValueChanged<bool> onChanged,
    String? hint,
  }) {
    return ListTile(
      title: Text(label,
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
      onTap: () => onChanged(!value),
      trailing: Switch(value: value, onChanged: onChanged),
      subtitle: hint != null
          ? Text(hint,
              style:
                  TextStyle(fontSize: 12, color: Theme.of(context).hintColor))
          : null,
    );
  }

  Widget _buildInputTile({
    required String label,
    required TextEditingController controller,
    required VoidCallback onSave,
    String? hint,
    TextInputType keyboardType = TextInputType.text,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          Expanded(
            flex: 4,
            child: Text(label,
                style:
                    const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
          ),
          Expanded(
            flex: 2,
            child: TextField(
              controller: controller,
              keyboardType: keyboardType,
              textAlign: TextAlign.end,
              style:
                  TextStyle(color: kPrimaryColor, fontWeight: FontWeight.bold),
              decoration: InputDecoration(
                hintText: hint,
                isDense: true,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              ),
            ),
          ),
          IconButton(
            icon: Icon(CupertinoIcons.check_mark_circled, size: 22),
            tooltip: 'Save',
            onPressed: onSave,
            color: kPrimaryColor,
          )
        ],
      ),
    );
  }

  Widget _buildThemeSelector() {
    final themeProvider = Provider.of<ThemeProvider>(context);
    final List<Map<String, dynamic>> themes = [
      {
        'color': kThemeLightBackground,
        'theme': lightTheme,
        'action': themeProvider.setlightTheme,
        'name': 'Light'
      },
      {
        'color': kThemeDarkBackground,
        'theme': darkTheme,
        'action': themeProvider.setDarkTheme,
        'name': 'Dark'
      },
      {
        'color': kThemeBrownBackground,
        'theme': brownTheme,
        'action': themeProvider.setBrownTheme,
        'name': 'Brown'
      },
      {
        'color': kThemePinkBackground,
        'theme': pinkTheme,
        'action': themeProvider.setPinkTheme,
        'name': 'Pink'
      },
      {
        'color': kThemeIndigoBackground,
        'theme': indigoTheme,
        'action': themeProvider.setIndigoColor,
        'name': 'Indigo'
      },
      {
        'color': kThemePurpleBackground,
        'theme': darkPurpleTheme,
        'action': themeProvider.setDarkPurpleTheme,
        'name': 'Purple'
      },
      {
        'color': kThemeOledBackground,
        'theme': blackAndWhiteTheme,
        'action': themeProvider.setBlackAndWhiteTheme,
        'name': 'OLED'
      },
    ];
    final primary = Theme.of(context).colorScheme.primary;

    return _buildGroup([
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 16.0),
        child: SizedBox(
          height: 74,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: themes.length,
            separatorBuilder: (_, __) => const SizedBox(width: 14),
            itemBuilder: (context, index) {
              final selected =
                  identical(themeProvider.currentTheme, themes[index]['theme']);
              return GestureDetector(
                onTap: themes[index]['action'],
                child: Column(
                  children: [
                    Container(
                      width: 46,
                      height: 46,
                      padding: const EdgeInsets.all(3),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                            color: selected ? primary : Colors.transparent,
                            width: 2),
                      ),
                      child: Container(
                        decoration: BoxDecoration(
                          color: themes[index]['color'],
                          shape: BoxShape.circle,
                          border: Border.all(
                              color: Colors.grey.withValues(alpha: 0.4),
                              width: 1),
                        ),
                        child: selected
                            ? Icon(Icons.check_rounded,
                                size: 18,
                                color:
                                    index == 0 ? Colors.black87 : Colors.white)
                            : null,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(themes[index]['name'],
                        style: TextStyle(
                            fontSize: 11,
                            fontWeight:
                                selected ? FontWeight.w700 : FontWeight.w500)),
                  ],
                ),
              );
            },
          ),
        ),
      )
    ]);
  }

  // --- Helpers ---

  Future<void> _saveField(
      String name, String value, Function(String) saveAction) async {
    // Show a small snackbar or haptic feedback instead of a heavy dialog for modernist feel
    await saveAction(value);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('$name updated')),
    );
  }

  /// Saves a whole, non-negative number. Anything else (empty, letters, a
  /// negative) is rejected with a message instead of throwing.
  Future<void> _saveNumber(
      String name, String value, Future<void> Function(int) saveAction) async {
    final number = int.tryParse(value.trim());
    if (number == null || number < 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('$name must be a whole number, 0 or more')),
      );
      return;
    }
    await saveAction(number);
    if (!mounted) return;
    FocusScope.of(context).unfocus();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('$name updated')),
    );
  }

  /// Lists transactions whose Safaricom reply names other customers, and
  /// which of those numbers have no payment of their own.
  Future<void> _handleReplyNumberAudit() async {
    final rows = await SQLiteService().queryAll(
      'transactions',
      columns: [
        'id',
        'transactionId',
        'number',
        'amount',
        'timeStamp',
        'status',
        'date',
        'time',
        'ussdReply',
      ],
    );
    final report = auditReplyNumbers(rows).report();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Replies naming other numbers'),
        content: SingleChildScrollView(child: SelectableText(report)),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: report));
              if (dialogContext.mounted) Navigator.pop(dialogContext);
            },
            child: const Text('Copy'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Future<void> _handleSendLogs() async {
    try {
      final isLoggedIn = await AuthService().isLoggedIn();
      if (!mounted) return;
      if (!isLoggedIn) {
        showDialog(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Login Required'),
            content: const Text(
                'You need to be logged in to send logs to the developer.'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
              TextButton(
                onPressed: () {
                  Navigator.pop(context);
                  Navigator.push(
                    context,
                    MaterialPageRoute(builder: (context) => const LoginPage()),
                  );
                },
                child: const Text('Login'),
              ),
            ],
          ),
        );
        return;
      }

      final hasLogs =
          BsatLogger.logFile != null && await BsatLogger.logFile!.exists();
      if (!mounted) return;
      if (hasLogs) {
        String content = await BsatLogger.logFile!.readAsString();
        if (!mounted) return;
        if (content.isEmpty) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Log file is empty.')),
          );
          return;
        }

        // Limit the payload to the last 90,000 characters (approx 90KB) to prevent Payload Too Large errors
        const int maxLength = 90000;
        if (content.length > maxLength) {
          content = content.substring(content.length - maxLength);
        }

        final deviceName = await sharedPreferencesService.getDeviceName();
        final response = await BackendService().post(
          '/api/devices/logs',
          body: {
            'deviceName': deviceName ?? 'Unknown Device',
            'logs': content,
          },
        );
        if (!mounted) return;

        if (response['success'] == true) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Logs sent successfully!')),
          );
          // clear logs after sending
          await BsatLogger.logFile!.writeAsString('');
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
                content:
                    Text('Failed: ${response['message'] ?? 'Unknown error'}')),
          );
        }

        // Ensure logs are cleared whether it succeeded or failed, as requested.
        await BsatLogger.logFile!.writeAsString('');
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No logs available to send.')),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Error: $e')),
      );
    }
  }

  Future<void> _handleDeleteHistory() async {
    await showDialog<void>(
      context: context,
      builder: (context) => const ClearHistoryDialog(),
    );
  }
}
