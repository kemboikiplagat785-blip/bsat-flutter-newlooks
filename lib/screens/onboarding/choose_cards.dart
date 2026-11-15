import 'package:bsat/components/dialogs/check_offers_dialog.dart';
import 'package:bsat/screens/home/home.dart';
import 'package:bsat/screens/offers/offers.dart';
import 'package:flutter/material.dart';
import 'package:another_telephony/telephony.dart';

import '../../components/dialogs/must_use_both_sims_dialog.dart';
import '../../components/dialogs/show_error_dialog.dart';
import '../../components/onboarding_shell.dart';
import '../../services/shared_preferences_service.dart';
import '../../services/sqlite_service.dart';
import '../../utils/constants.dart';
import '../../utils/ui.dart';

class ChooseCardPage extends StatefulWidget {
  const ChooseCardPage({super.key});

  @override
  State<ChooseCardPage> createState() => _ChooseCardPageState();
}

class _ChooseCardPageState extends State<ChooseCardPage> {
  List<SubscriptionInfo> sims = [];
  bool _simsLoaded = false;

  bool error = false;

  final _sharedPreferencesService = SharedPreferencesService();
  int _fromSim = -1;
  int _dialSim = -1;

  bool _fromBothSims = true;

  /// True from the first tap on Next until the starter offers are saved, so a
  /// second tap cannot save them twice.
  bool _finishing = false;

  final _sqliteService = SQLiteService();

  @override
  void initState() {
    super.initState();

    getAndProcessCards();
    _sharedPreferencesService.setRunningStatus(true);
  }

  void getAndProcessCards() {
    Telephony.instance.getSubscriptionList().then((value) {
      if (!mounted) return;
      setState(() {
        sims = value;
        _simsLoaded = true;
      });
    }).catchError((Object e) {
      debugPrint("Could not read SIM cards: $e");
      if (mounted) setState(() => _simsLoaded = true);
    });
  }

  Future<void> addAllCodesToDatabase() async {
    for (var i in kInitialCodes) {
      int id = await _sqliteService.insertStuff(
        {
          'amount': i["amount"],
          'fromSim': -1,
          'dialSim': _dialSim,
          'canRetry': 1,
          'enabled': 1,
        },
        'ussdCodes',
      );
      try {
        await _sqliteService.insertStuff({
          'ussdCodeId': id,
          'code': i["code"],
        }, 'ussdCodeVariants');
      } catch (e) {
        debugPrint("Could not save offer variant: $e");
      }
    }

    for (var i in kNoAutoretryCodes) {
      int id = await _sqliteService.insertStuff(
        {
          'amount': i["amount"],
          'fromSim': -1,
          'dialSim': _dialSim,
          // 'canRetry': 0,
          'canRetry': 1,
          'enabled': 1,
        },
        'ussdCodes',
      );
      try {
        await _sqliteService.insertStuff({
          'ussdCodeId': id,
          'code': i["code"],
        }, 'ussdCodeVariants');
      } catch (e) {
        debugPrint("Could not save offer variant: $e");
      }
    }

    await _sharedPreferencesService.setSmsRunning(true);
    await _sharedPreferencesService.setDataRunning(true);
    await _sharedPreferencesService.setCanAutoRetryData(true);
    await _sharedPreferencesService.setRetryMinutes(3);
  }

  Future<void> _finish() async {
    if (_finishing) return;
    if (_dialSim < 0) {
      showErrorDialog(
        context,
        'No dial sim selected',
        'Please select a sim card to recommend offers.',
      );
      return;
    }
    setState(() => _finishing = true);
    await checkOffersDialog(context);
    await addAllCodesToDatabase();
    if (!mounted) return;
    final navigator = Navigator.of(context);
    await navigator.push(appRoute(const OffersPage()));
    // Onboarding is over: Home is left as the first screen, as it is
    // whenever the app is opened from now on.
    navigator.pushAndRemoveUntil(
      appRoute(const HomePage()),
      (route) => false,
    );
  }

  /// A SIM the agent can pick, highlighted when [selected].
  Widget _simChoice({
    required String label,
    required bool selected,
    required VoidCallback onTap,
    IconData icon = Icons.sim_card_rounded,
  }) {
    final theme = Theme.of(context);
    final primary = theme.colorScheme.primary;
    return AppCard(
      onTap: onTap,
      radius: 16,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 14),
      color: selected
          ? Color.alphaBlend(tintOf(context, primary), theme.cardColor)
          : theme.colorScheme.onSurface.withValues(alpha: 0.04),
      borderColor: selected ? primary : null,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon,
              size: 30,
              color: selected
                  ? primary
                  : theme.hintColor.withValues(alpha: 0.55)),
          const SizedBox(height: 8),
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              color: selected ? primary : null,
            ),
          ),
        ],
      ),
    );
  }

  Widget _choices(List<Widget> choices) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < choices.length; i++) ...[
          if (i > 0) const SizedBox(width: 10),
          Expanded(child: choices[i]),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    const question = TextStyle(fontWeight: FontWeight.w700, fontSize: 14.5);

    return OnboardingShell(
      step: 4,
      buttonLabel: 'Next',
      busy: _finishing,
      onPressed: _finish,
      child: Container(
        padding: const EdgeInsets.all(16),
        decoration: surfaceDecoration(context),
        child: !_simsLoaded
            ? const Padding(
                padding: EdgeInsets.all(24),
                child: Center(child: CircularProgressIndicator()),
              )
            : sims.isEmpty
                ? Column(
                    children: [
                      const EmptyState(
                        icon: Icons.sim_card_alert_outlined,
                        message:
                            'No SIM card found. Insert a SIM card, then try again.',
                        padding: EdgeInsets.symmetric(vertical: 12),
                      ),
                      TextButton(
                        onPressed: () {
                          setState(() => _simsLoaded = false);
                          getAndProcessCards();
                        },
                        child: const Text('Try again'),
                      ),
                    ],
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Automate money received from',
                          style: question),
                      Text('Can switch later',
                          style:
                              TextStyle(fontSize: 12, color: theme.hintColor)),
                      const SizedBox(height: 12),
                      _choices([
                        for (final s in sims)
                          _simChoice(
                            label: s.displayName ?? 'SIM',
                            selected: s.subscriptionId == _fromSim,
                            onTap: () {
                              setState(() {
                                _fromBothSims = true;
                                _fromSim = -1;
                              });
                              mustUseBothSimsDialog(context);
                            },
                          ),
                        _simChoice(
                          label: 'Both',
                          icon: Icons.sim_card_download_rounded,
                          selected: _fromBothSims,
                          onTap: () {
                            setState(() {
                              _fromBothSims = true;
                              _fromSim = -1;
                            });
                          },
                        ),
                      ]),
                      const SizedBox(height: 22),
                      const Text('Recommend using', style: question),
                      Text('Can switch later',
                          style:
                              TextStyle(fontSize: 12, color: theme.hintColor)),
                      const SizedBox(height: 12),
                      _choices([
                        for (final s in sims)
                          _simChoice(
                            label: s.displayName ?? 'SIM',
                            selected: s.subscriptionId == _dialSim,
                            onTap: () {
                              setState(() {
                                _dialSim = s.subscriptionId ?? -1;
                              });
                            },
                          ),
                      ]),
                    ],
                  ),
      ),
    );
  }
}
