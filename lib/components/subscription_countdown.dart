import 'dart:async';

import 'package:flutter/material.dart';

import '../utils/constants.dart';

/// "3d 04h 12m 09s": the time left in [left], at least zero. Days are left
/// out when there are none.
String formatTimeLeft(Duration left) {
  if (left.isNegative) left = Duration.zero;
  String two(int v) => v.toString().padLeft(2, '0');
  final days = left.inDays;
  final hours = left.inHours % 24;
  final minutes = left.inMinutes % 60;
  final seconds = left.inSeconds % 60;
  final time = '${two(hours)}h ${two(minutes)}m ${two(seconds)}s';
  return days > 0 ? '${days}d $time' : time;
}

/// Counts down to [until] (ms since epoch), the end of the plan, every
/// second. Amber in the last day, red once it has run out.
class SubscriptionCountdown extends StatefulWidget {
  const SubscriptionCountdown({super.key, required this.until, this.style});

  final int until;
  final TextStyle? style;

  @override
  State<SubscriptionCountdown> createState() => _SubscriptionCountdownState();
}

class _SubscriptionCountdownState extends State<SubscriptionCountdown> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final left = DateTime.fromMillisecondsSinceEpoch(widget.until)
        .difference(DateTime.now());
    final color = left <= Duration.zero
        ? kErrorColor
        : left < const Duration(days: 1)
            ? kWarningColor
            : kPrimaryColor;
    return Text(
      left <= Duration.zero ? 'Ended' : formatTimeLeft(left),
      style: (widget.style ?? const TextStyle(fontWeight: FontWeight.w700))
          .copyWith(
        color: color,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
  }
}
