import 'dart:async';

import 'package:flutter/material.dart';

import '../services/app_alerts/app_alert_service.dart';
import '../utils/constants.dart';

/// Shows the waiting alarm (see [AppAlertService]) as a pulsing dialog over
/// every screen, until the operator stops it. Alarms are raised by the
/// background service or the SMS handler, so this looks for one whenever
/// BSAT comes to the front and every few seconds while it is open.
class AppAlertPulseHost extends StatefulWidget {
  final Widget child;
  const AppAlertPulseHost({super.key, required this.child});

  @override
  State<AppAlertPulseHost> createState() => _AppAlertPulseHostState();
}

class _AppAlertPulseHostState extends State<AppAlertPulseHost>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  static const _pollEvery = Duration(seconds: 3);

  /// An alarm older than this is not shown: the operator has long seen it
  /// elsewhere (notification, admin SMS) or it no longer applies.
  static const _showFor = Duration(hours: 1);

  AppAlert? _alert;
  Timer? _poll;
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startPolling();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _startPolling();
    } else if (state == AppLifecycleState.paused) {
      _poll?.cancel();
      _poll = null;
    }
  }

  void _startPolling() {
    _check();
    _poll ??= Timer.periodic(_pollEvery, (_) => _check());
  }

  Future<void> _check() async {
    AppAlert? alert;
    try {
      alert = await AppAlertService.activeAlert();
    } catch (_) {
      return;
    }
    if (alert != null &&
        DateTime.now().millisecondsSinceEpoch - alert.atMs >
            _showFor.inMilliseconds) {
      alert = null;
    }
    if (!mounted || alert?.atMs == _alert?.atMs) return;
    setState(() => _alert = alert);
    if (alert != null) {
      _pulse.repeat();
    } else {
      _pulse.stop();
    }
  }

  Future<void> _dismiss() async {
    setState(() => _alert = null);
    _pulse.stop();
    await AppAlertService.instance.dismissActive();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _poll?.cancel();
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final alert = _alert;
    return Stack(
      children: [
        widget.child,
        if (alert != null) Positioned.fill(child: _overlay(context, alert)),
      ],
    );
  }

  Widget _overlay(BuildContext context, AppAlert alert) {
    final theme = Theme.of(context);
    final at = DateTime.fromMillisecondsSinceEpoch(alert.atMs);
    final time = '${at.hour.toString().padLeft(2, '0')}:'
        '${at.minute.toString().padLeft(2, '0')}';
    return Material(
      color: Colors.black.withValues(alpha: 0.55),
      child: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(28),
            child: Container(
              padding: const EdgeInsets.fromLTRB(24, 28, 24, 20),
              decoration: BoxDecoration(
                color: theme.cardColor,
                borderRadius: BorderRadius.circular(24),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 120,
                    height: 120,
                    child: AnimatedBuilder(
                      animation: _pulse,
                      builder: (context, _) => CustomPaint(
                        painter: _PulsePainter(_pulse.value, kErrorColor),
                        child: const Center(
                          child: CircleAvatar(
                            radius: 30,
                            backgroundColor: kErrorColor,
                            child: Icon(Icons.notifications_active,
                                color: Colors.white, size: 30),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    alert.title,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleLarge
                        ?.copyWith(fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 8),
                  Text(alert.body,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyMedium),
                  const SizedBox(height: 6),
                  Text('At $time',
                      style: theme.textTheme.labelSmall
                          ?.copyWith(color: theme.hintColor)),
                  const SizedBox(height: 20),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: kErrorColor,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 14),
                      ),
                      icon: const Icon(Icons.alarm_off),
                      label: const Text('Stop alarm'),
                      onPressed: _dismiss,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Two rings growing out of the centre and fading, half a beat apart.
class _PulsePainter extends CustomPainter {
  final double t;
  final Color color;
  _PulsePainter(this.t, this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final maxR = size.shortestSide / 2;
    for (final offset in const [0.0, 0.5]) {
      final p = (t + offset) % 1.0;
      canvas.drawCircle(
        center,
        30 + (maxR - 30) * p,
        Paint()..color = color.withValues(alpha: 0.35 * (1 - p)),
      );
    }
  }

  @override
  bool shouldRepaint(_PulsePainter old) => old.t != t;
}
