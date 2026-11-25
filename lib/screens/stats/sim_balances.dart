import 'package:another_telephony/telephony.dart';
import 'package:flutter/material.dart';

import '../../services/phone_service.dart';
import '../../services/sms_sevice.dart';
import '../../utils/constants.dart';
import '../../utils/numbers.dart';

/// The airtime balance and number of each SIM, asked over USSD only when the
/// user reveals them.
class SimBalances extends StatefulWidget {
  const SimBalances({super.key});

  @override
  State<SimBalances> createState() => _SimBalancesState();
}

class _SimBalancesState extends State<SimBalances> {
  // Balances come back from USSD after seconds; the user may have left by
  // then, and setState on a disposed state is a null-check crash in release.
  @override
  void setState(VoidCallback fn) {
    if (mounted) super.setState(fn);
  }

  int defaultSimSubId = -1;
  List<SubscriptionInfo> simCards = [];
  List<int> balances = [];
  List<int> numbers = [];
  bool _show = false;

  @override
  void initState() {
    super.initState();
    Telephony.instance.getSubscriptionList().then((value) async {
      final dialSims = (await PhoneService().getAllDialSims()).whereType<int>();
      defaultSimSubId = dialSims.isEmpty ? -1 : dialSims.first;
      setState(() => simCards = value);
    });
  }

  Future<void> _getBalances() async {
    setState(() {
      balances.clear();
      numbers.clear();
    });
    for (final sim in simCards) {
      final id = sim.subscriptionId ?? defaultSimSubId;
      final balance =
          await PhoneService().getAirtimeBalance(subscriptionId: id);
      final number = extract9DigitNumber(
          (await PhoneService().makeMyRequest("*100*4*1#", id)).first ?? "");
      if (!mounted || !_show) return;
      setState(() {
        balances.add(balance);
        numbers.add(number);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text('SIM balances',
                  style: theme.textTheme.labelMedium
                      ?.copyWith(color: theme.hintColor)),
            ),
            TextButton.icon(
              style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8)),
              icon: Icon(_show ? Icons.visibility_off : Icons.visibility,
                  size: 16),
              label: Text(_show ? 'Hide' : 'Check'),
              onPressed: () {
                setState(() => _show = !_show);
                if (_show) {
                  _getBalances();
                } else {
                  setState(() => balances.clear());
                }
              },
            ),
          ],
        ),
        if (_show && simCards.isNotEmpty) ...[
          const SizedBox(height: 6),
          Row(
            children: [
              for (final entry in simCards.asMap().entries) ...[
                if (entry.key > 0) const SizedBox(width: 8),
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color:
                          theme.colorScheme.onSurface.withValues(alpha: 0.04),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${entry.value.displayName} '
                          '${(entry.value.simSlotIndex ?? 0) + 1}'
                          '${entry.value.subscriptionId == defaultSimSubId ? ' · Default' : ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall
                              ?.copyWith(color: theme.hintColor),
                        ),
                        Text(
                          entry.key < balances.length
                              ? 'Ksh ${Numbers.formatNumber(balances[entry.key])}'
                              : '…',
                          style: theme.textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w800,
                              color: kPrimaryColor),
                        ),
                        Text(
                          entry.key < numbers.length
                              ? '${numbers[entry.key]}'
                              : '',
                          style: theme.textTheme.labelSmall,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ],
      ],
    );
  }
}
