import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/business_stats.dart';
import '../../utils/constants.dart';
import '../../utils/ui.dart';
import 'insight_widgets.dart';

/// Asks what the user paid for their airtime (e.g. Ksh 90 for Ksh 100) and
/// from which day. Completes when the sheet closes.
Future<void> showAirtimeRateSheet(
  BuildContext context, {
  required List<AirtimeRate> rates,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => _AirtimeRateSheet(rates: rates),
  );
}

class _AirtimeRateSheet extends StatefulWidget {
  const _AirtimeRateSheet({required this.rates});
  final List<AirtimeRate> rates;

  @override
  State<_AirtimeRateSheet> createState() => _AirtimeRateSheetState();
}

class _AirtimeRateSheetState extends State<_AirtimeRateSheet> {
  late final TextEditingController _paid;
  final _received = TextEditingController(text: '100');
  DateTime _from = DateTime.now();
  late List<AirtimeRate> _rates = [...widget.rates];
  String? _error;

  @override
  void initState() {
    super.initState();
    final current = BusinessStats.costPer100On(_rates, DateTime.now());
    _paid = TextEditingController(text: current == 100 ? '' : _trim(current));
  }

  @override
  void dispose() {
    _paid.dispose();
    _received.dispose();
    super.dispose();
  }

  static String _trim(double v) =>
      v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(2);

  static String _day(DateTime d) =>
      '${d.day} ${Period.months[d.month - 1]} ${d.year}';

  /// Ksh per Ksh 100 of airtime from the two fields, or null when invalid.
  double? get _costPer100 {
    final paid = double.tryParse(_paid.text.trim());
    final received = double.tryParse(_received.text.trim());
    if (paid == null || received == null || paid <= 0 || received <= 0) {
      return null;
    }
    return paid / received * 100;
  }

  Future<void> _save() async {
    final cost = _costPer100;
    if (cost == null) {
      setState(() => _error = 'Enter what you paid and the airtime you got');
      return;
    }
    if (cost > 200) {
      setState(() => _error = 'You paid more than twice the airtime value');
      return;
    }
    await BusinessStats.setPurchaseRate(cost, from: _from);
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  Future<void> _delete(AirtimeRate rate) async {
    await BusinessStats.deletePurchaseRate(rate.from);
    final rates = await BusinessStats.purchaseRates();
    setState(() => _rates = rates);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cost = _costPer100;
    final color = ProfitColors.rate(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(kPagePadding, 0, kPagePadding,
          MediaQuery.viewInsetsOf(context).bottom + kPagePadding),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Airtime purchase rate',
                style: theme.textTheme.titleMedium
                    ?.copyWith(fontWeight: FontWeight.w800)),
            const SizedBox(height: 4),
            Text(
              'What you paid for your airtime. The discount is profit on '
              'every shilling of airtime your sales use.',
              style:
                  theme.textTheme.bodySmall?.copyWith(color: theme.hintColor),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                    child: _field(_paid, 'You paid (Ksh)', autofocus: true)),
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 10),
                  child: Text('for'),
                ),
                Expanded(child: _field(_received, 'Airtime (Ksh)')),
              ],
            ),
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: tintOf(context, color),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                cost == null
                    ? 'e.g. you paid Ksh 9,000 for Ksh 10,000 airtime: a 10% discount.'
                    : cost <= 100
                        ? 'Ksh ${_trim(cost)} per Ksh 100 airtime · '
                            '${_trim(100 - cost)}% discount.\n'
                            'Ksh 1,000 of airtime sold earns you '
                            '${ksh(1000 - cost * 10)}.'
                        : 'Ksh ${_trim(cost)} per Ksh 100 airtime: above face '
                            'value, a loss of ${ksh(cost * 10 - 1000)} per '
                            'Ksh 1,000 sold.',
                style: theme.textTheme.bodySmall
                    ?.copyWith(fontWeight: FontWeight.w600),
              ),
            ),
            const SizedBox(height: 4),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.event),
              title: const Text('Applies from'),
              subtitle: Text('${_day(_from)} until you set a new rate'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () async {
                final picked = await showDatePicker(
                  context: context,
                  initialDate: _from,
                  firstDate: DateTime(2020),
                  lastDate: DateTime.now(),
                );
                if (picked != null) setState(() => _from = picked);
              },
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(_error!,
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: kErrorColor)),
              ),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _save,
                child: const Text('Save rate'),
              ),
            ),
            if (_rates.isNotEmpty) ...[
              const SizedBox(height: 20),
              Text('Rates set',
                  style: theme.textTheme.labelLarge
                      ?.copyWith(color: theme.hintColor)),
              for (final rate in _rates.reversed)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: Text('Ksh ${_trim(rate.costPer100)} per Ksh 100 · '
                      '${_trim(rate.discountPercent)}% discount'),
                  subtitle: Text('From ${_day(rate.from)}'),
                  trailing: IconButton(
                    tooltip: 'Remove',
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () => _delete(rate),
                  ),
                ),
              Text(
                'Before the first rate, airtime is counted at face value.',
                style: theme.textTheme.labelSmall
                    ?.copyWith(color: theme.hintColor),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _field(TextEditingController controller, String label,
      {bool autofocus = false}) {
    return TextField(
      controller: controller,
      autofocus: autofocus,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
      onChanged: (_) => setState(() => _error = null),
      decoration: InputDecoration(
        labelText: label,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
        ),
      ),
    );
  }
}
