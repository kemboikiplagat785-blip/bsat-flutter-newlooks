import 'package:flutter/material.dart';

import '../utils/ui.dart';

class QuickAction extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color color;
  final Function() onTap;
  final BuildContext context;

  const QuickAction(
      {super.key,
      required this.icon,
      required this.label,
      required this.color,
      required this.onTap,
      required this.context});

  @override
  Widget build(BuildContext context) {
    return AppCard(
      onTap: onTap,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
      radius: 18,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          IconBadge(icon: icon, color: color, size: 42),
          const SizedBox(height: 9),
          Flexible(
            child: Text(
              label,
              maxLines: 2,
              textAlign: TextAlign.center,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                height: 1.2,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
