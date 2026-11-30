import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../services/mpesa_service.dart';
import '../../utils/constants.dart';

/// Pay for a subscription plan ([planId]) or a token pack ([tokenPackId])
/// with M-Pesa (STK push to BSAT's Till). Give exactly one of the two.
/// Returns true once M-Pesa confirmed the payment and it was applied.
/// It can also be bought for one of this phone's paired phones, which then
/// applies it itself; the dialog returns false for those.
Future<bool> showMpesaPayDialog(
  BuildContext context, {
  int? planId,
  int? tokenPackId,
  required int amount,
  required String planLabel,
  MpesaService? service,
}) async {
  assert((planId == null) != (tokenPackId == null));
  final paid = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _MpesaPayDialog(
      planId: planId,
      tokenPackId: tokenPackId,
      amount: amount,
      planLabel: planLabel,
      service: service ?? MpesaService(),
    ),
  );
  return paid ?? false;
}

enum _Stage { input, sending, waiting, done }

class _MpesaPayDialog extends StatefulWidget {
  final int? planId;
  final int? tokenPackId;
  final int amount;
  final String planLabel;
  final MpesaService service;

  const _MpesaPayDialog({
    required this.planId,
    required this.tokenPackId,
    required this.amount,
    required this.planLabel,
    required this.service,
  });

  @override
  State<_MpesaPayDialog> createState() => _MpesaPayDialogState();
}

class _MpesaPayDialogState extends State<_MpesaPayDialog> {
  final _phone = TextEditingController();
  _Stage _stage = _Stage.input;
  String? _error;
  MpesaPaymentResult? _result;
  bool _closed = false;

  /// Paired phones it can be bought for; empty until loaded.
  List<PayablePhone> _phones = const [];

  /// Null: for this phone.
  PayablePhone? _for;

  @override
  void initState() {
    super.initState();
    widget.service.lastUsedPhone().then((p) {
      if (p != null && mounted && _phone.text.isEmpty) {
        setState(() => _phone.text = p);
      }
    });
    widget.service.payablePhones().then((phones) {
      if (mounted) setState(() => _phones = phones);
    });
  }

  @override
  void dispose() {
    _closed = true;
    _phone.dispose();
    super.dispose();
  }

  bool get _phoneValid => MpesaService.normalizePhone(_phone.text) != null;

  bool get _isTokens => widget.tokenPackId != null;

  Future<void> _pay() async {
    setState(() {
      _stage = _Stage.sending;
      _error = null;
    });
    final start = _isTokens
        ? await widget.service.startTokens(
            packId: widget.tokenPackId!,
            phone: _phone.text,
            forDeviceName: _for?.name)
        : await widget.service.startSubscription(
            planId: widget.planId!,
            phone: _phone.text,
            forDeviceName: _for?.name);
    if (_closed) return;
    if (start['success'] != true) {
      setState(() {
        _stage = _Stage.input;
        _error = start['message'];
      });
      return;
    }
    setState(() => _stage = _Stage.waiting);
    final result = await widget.service.waitForPayment(start['paymentId']);
    if (_closed) return;
    setState(() {
      _result = result;
      _stage = _Stage.done;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: kPrimaryColor.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(10),
            ),
            child: const Icon(CupertinoIcons.device_phone_portrait,
                color: kPrimaryColor, size: 20),
          ),
          const SizedBox(width: 12),
          const Expanded(child: Text('Pay with M-Pesa')),
        ],
      ),
      content: AnimatedSize(
        duration: const Duration(milliseconds: 200),
        child: _content(theme),
      ),
      actions: _actions(),
    );
  }

  Widget _summary(ThemeData theme) => Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: theme.dividerColor.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(kBorderRadius),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(widget.planLabel,
                  style: const TextStyle(fontWeight: FontWeight.w600)),
            ),
            Text('KSh ${widget.amount}',
                style: const TextStyle(
                    fontWeight: FontWeight.w900,
                    fontSize: 18,
                    color: kPrimaryColor)),
          ],
        ),
      );

  Widget _content(ThemeData theme) {
    switch (_stage) {
      case _Stage.input:
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _summary(theme),
            if (_phones.isNotEmpty) ...[
              const SizedBox(height: 16),
              DropdownButtonFormField<String>(
                initialValue: _for?.name ?? '',
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: 'Buy for',
                  prefixIcon:
                      const Icon(CupertinoIcons.device_phone_portrait, size: 18),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(kBorderRadius),
                  ),
                ),
                items: [
                  const DropdownMenuItem(value: '', child: Text('This phone')),
                  for (final phone in _phones)
                    DropdownMenuItem(
                      value: phone.name,
                      child: Text(
                        '${phone.name} (${phone.lan ? 'LAN' : 'Online'})',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: (name) => setState(() {
                  _for = _phones
                      .where((phone) => phone.name == name)
                      .firstOrNull;
                }),
              ),
            ],
            const SizedBox(height: 16),
            TextField(
              controller: _phone,
              keyboardType: TextInputType.phone,
              autofocus: _phone.text.isEmpty,
              onChanged: (_) => setState(() => _error = null),
              decoration: InputDecoration(
                labelText: 'M-Pesa number',
                hintText: '07XX XXX XXX',
                prefixIcon: const Icon(CupertinoIcons.phone, size: 18),
                errorText: _error,
                errorMaxLines: 3,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(kBorderRadius),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(
                'You will get a prompt on this phone to enter your M-Pesa PIN.',
                style: TextStyle(fontSize: 12, color: kGrayColor)),
          ],
        );
      case _Stage.sending:
      case _Stage.waiting:
        final waiting = _stage == _Stage.waiting;
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _summary(theme),
            const SizedBox(height: 24),
            const CircularProgressIndicator(),
            const SizedBox(height: 20),
            Text(
              waiting
                  ? 'Check your phone and enter your M-Pesa PIN.'
                  : 'Sending M-Pesa prompt…',
              textAlign: TextAlign.center,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            if (waiting) ...[
              const SizedBox(height: 6),
              Text('Waiting for confirmation from M-Pesa…',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12, color: kGrayColor)),
            ],
          ],
        );
      case _Stage.done:
        final r = _result!;
        final paid = r.state == MpesaPaymentState.paid;
        final (IconData icon, Color color, String title, String body) =
            switch (r.state) {
          MpesaPaymentState.paid when _for != null => (
              CupertinoIcons.check_mark_circled_solid,
              kPrimaryColor,
              'Payment received',
              '${widget.planLabel} is for ${_for!.name}. It is added there '
                  'when that phone is online, within 30 minutes. See '
                  '"Bought for other phones" to know when it arrived.'
                  '${r.receipt != null ? '\nM-Pesa receipt: ${r.receipt}' : ''}',
            ),
          MpesaPaymentState.paid => (
              CupertinoIcons.check_mark_circled_solid,
              kPrimaryColor,
              'Payment received',
              '${_isTokens ? '${widget.planLabel} added to your balance.' : 'Your ${widget.planLabel} plan is now active.'}'
                  '${r.receipt != null ? '\nM-Pesa receipt: ${r.receipt}' : ''}',
            ),
          MpesaPaymentState.cancelled => (
              CupertinoIcons.xmark_circle_fill,
              kErrorColor,
              'Payment cancelled',
              'The M-Pesa prompt was cancelled. No money was taken.',
            ),
          MpesaPaymentState.timeout => (
              CupertinoIcons.clock_fill,
              kWarningColor,
              'Still waiting',
              _for != null
                  ? 'M-Pesa has not confirmed yet. If you entered your PIN, '
                      '${_for!.name} gets it automatically once M-Pesa confirms.'
                  : 'M-Pesa has not confirmed yet. If you entered your PIN, your '
                      '${_isTokens ? 'tokens will be added' : 'plan will activate'} '
                      'automatically the next time you open Payments & subscriptions.',
            ),
          _ => (
              CupertinoIcons.exclamationmark_circle_fill,
              kErrorColor,
              'Payment failed',
              r.message?.isNotEmpty == true
                  ? r.message!
                  : 'The payment did not go through. Please try again.',
            ),
        };
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: color, size: 56),
            const SizedBox(height: 12),
            Text(title,
                style: TextStyle(
                    fontWeight: FontWeight.w800, fontSize: 18, color: color)),
            const SizedBox(height: 8),
            Text(body, textAlign: TextAlign.center),
            if (!paid) const SizedBox(height: 4),
          ],
        );
    }
  }

  List<Widget> _actions() {
    switch (_stage) {
      case _Stage.input:
        return [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel', style: TextStyle(color: kErrorColor)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: kPrimaryColor),
            onPressed: _phoneValid ? _pay : null,
            child: Text('Pay KSh ${widget.amount}'),
          ),
        ];
      case _Stage.sending:
      case _Stage.waiting:
        return [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ];
      case _Stage.done:
        final paid = _result!.state == MpesaPaymentState.paid;
        return [
          if (!paid)
            TextButton(
              onPressed: () => setState(() => _stage = _Stage.input),
              child: const Text('Try again'),
            ),
          FilledButton(
            // A plan for another phone changed nothing on this one.
            onPressed: () => Navigator.pop(context, paid && _for == null),
            child: const Text('Done'),
          ),
        ];
    }
  }
}
