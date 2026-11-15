import 'package:flutter/material.dart';

import '../utils/ui.dart';

/// A compact pill button: an icon, a label and an optional quieter
/// [otherText]. With an [accentColor] the pill is washed in that colour, which
/// is how the dashboard shows its per-status counts.
Widget toolButton(
  Function onTap,
  Icon icon,
  String text,
  BuildContext context, {
  bool withBorder = false,
  Color? accentColor,
  String? otherText,
  int? otherTextSize,
  int? textSize,
  Color? backgroundColor,
  Color? borderColor,
}) {
  final theme = Theme.of(context);
  final ink = theme.colorScheme.onSurface;
  final accent = accentColor == null ? null : readableOn(context, accentColor);
  final fill = backgroundColor ??
      (accent != null ? tintOf(context, accent) : ink.withValues(alpha: 0.06));
  final showIcon = (icon.size ?? 24) > 0;

  return Material(
    color: fill,
    shape: StadiumBorder(
      side: !withBorder
          ? BorderSide.none
          : borderColor != null
              ? BorderSide(color: readableOn(context, borderColor), width: 1.4)
              : BorderSide(color: hairlineColor(context)),
    ),
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: () => onTap(),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (showIcon)
              Icon(
                icon.icon,
                size: icon.size ?? 18,
                color: readableOn(context, icon.color ?? ink),
              ),
            if (showIcon && text.isNotEmpty) const SizedBox(width: 7),
            if (text.isNotEmpty)
              Flexible(
                child: Text(
                  text,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: textSize?.toDouble() ?? 13.5,
                    color: ink,
                  ),
                ),
              ),
            if (otherText != null && otherText.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(left: 6),
                child: Text(
                  otherText,
                  style: TextStyle(
                    fontSize: otherTextSize?.toDouble() ?? 12.5,
                    fontWeight: FontWeight.w500,
                    color: accent ?? theme.hintColor,
                  ),
                ),
              ),
          ],
        ),
      ),
    ),
  );
}
