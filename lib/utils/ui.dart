import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import 'constants.dart';

/// Shared building blocks of the look: surfaces, icon badges, pills and page
/// transitions. Screens compose these instead of hand-rolling decorations, so
/// the whole app changes in one place.

/// The hairline that separates a surface from the page.
Color hairlineColor(BuildContext context) =>
    Theme.of(context).colorScheme.outlineVariant;

/// A soft wash of [color], readable behind an icon or label of that colour in
/// both light and dark themes.
Color tintOf(BuildContext context, Color color) => color.withValues(
    alpha: Theme.of(context).brightness == Brightness.dark ? 0.18 : 0.12);

/// Accent colours are chosen once for every theme; a few are too dark (or too
/// pale) to read on some backgrounds. Returns a readable version of [color]
/// for text and icons on the current page.
Color readableOn(BuildContext context, Color color) {
  final theme = Theme.of(context);
  final isDark = theme.brightness == Brightness.dark;
  if (color.a < 0.9) return theme.hintColor;
  final luminance = color.computeLuminance();
  if (isDark && luminance < 0.12) {
    return Color.lerp(color, Colors.white, 0.55)!;
  }
  if (!isDark && luminance > 0.70) {
    return Color.lerp(color, Colors.black, 0.45)!;
  }
  return color;
}

/// The standard card surface.
BoxDecoration surfaceDecoration(
  BuildContext context, {
  Color? color,
  double radius = kBorderRadius,
  Color? borderColor,
}) {
  final theme = Theme.of(context);
  return BoxDecoration(
    color: color ?? theme.cardColor,
    borderRadius: BorderRadius.circular(radius),
    border: Border.all(color: borderColor ?? hairlineColor(context)),
    boxShadow: theme.brightness == Brightness.light
        ? [
            BoxShadow(
              color: const Color(0xFF1B2140).withValues(alpha: 0.05),
              blurRadius: 18,
              offset: const Offset(0, 6),
            ),
          ]
        : null,
  );
}

/// A card that can be tapped, with the ripple clipped to its rounded shape.
class AppCard extends StatelessWidget {
  const AppCard({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.padding = const EdgeInsets.all(16),
    this.margin = EdgeInsets.zero,
    this.color,
    this.borderColor,
    this.radius = kBorderRadius,
  });

  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry margin;
  final Color? color;
  final Color? borderColor;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final shape = BorderRadius.circular(radius);
    return Padding(
      padding: margin,
      child: DecoratedBox(
        decoration: surfaceDecoration(
          context,
          color: color,
          radius: radius,
          borderColor: borderColor,
        ),
        child: Material(
          type: MaterialType.transparency,
          borderRadius: shape,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            onLongPress: onLongPress,
            child: Padding(padding: padding, child: child),
          ),
        ),
      ),
    );
  }
}

/// An icon on a soft rounded square of its own colour.
class IconBadge extends StatelessWidget {
  const IconBadge({
    super.key,
    required this.icon,
    required this.color,
    this.size = 44,
    this.iconSize,
    this.radius,
  });

  /// Builds the badge from an existing [Icon], keeping its glyph and colour.
  factory IconBadge.fromIcon(
    BuildContext context,
    Icon icon, {
    double size = 44,
    double? iconSize,
  }) {
    return IconBadge(
      icon: icon.icon ?? Icons.circle_outlined,
      color: icon.color ?? Theme.of(context).colorScheme.primary,
      size: size,
      iconSize: iconSize,
    );
  }

  final IconData icon;
  final Color color;
  final double size;
  final double? iconSize;
  final double? radius;

  @override
  Widget build(BuildContext context) {
    final ink = readableOn(context, color);
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: tintOf(context, ink),
        borderRadius: BorderRadius.circular(radius ?? size * 0.32),
      ),
      child: Icon(icon, color: ink, size: iconSize ?? size * 0.48),
    );
  }
}

/// A small rounded label, e.g. a transaction status.
class StatusPill extends StatelessWidget {
  const StatusPill({
    super.key,
    required this.label,
    required this.color,
    this.icon,
  });

  final String label;
  final Color color;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final ink = readableOn(context, color);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(
        color: tintOf(context, ink),
        borderRadius: BorderRadius.circular(100),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 12, color: ink),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: ink,
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                height: 1.2,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// A full-width notice that asks the agent to act (renew, resume, ...).
class NoticeBanner extends StatelessWidget {
  const NoticeBanner({
    super.key,
    required this.text,
    required this.onTap,
    this.color = kErrorColor,
    this.icon = CupertinoIcons.exclamationmark_circle_fill,
  });

  final String text;
  final VoidCallback onTap;
  final Color color;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final ink = readableOn(context, color);
    return AppCard(
      onTap: onTap,
      color: Color.alphaBlend(
          tintOf(context, ink), Theme.of(context).scaffoldBackgroundColor),
      borderColor: ink.withValues(alpha: 0.35),
      radius: 16,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Row(
        children: [
          Icon(icon, color: ink, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                color: ink,
                fontWeight: FontWeight.w700,
                fontSize: 13.5,
              ),
            ),
          ),
          Icon(CupertinoIcons.chevron_right, color: ink, size: 14),
        ],
      ),
    );
  }
}

/// Shown where a list has nothing in it yet.
class EmptyState extends StatelessWidget {
  const EmptyState({
    super.key,
    required this.message,
    this.icon = CupertinoIcons.tray,
    this.padding = const EdgeInsets.symmetric(vertical: 28, horizontal: 20),
  });

  final String message;
  final IconData icon;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(context).hintColor;
    return Padding(
      padding: padding,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 30, color: muted.withValues(alpha: 0.45)),
          const SizedBox(height: 10),
          Text(
            message,
            textAlign: TextAlign.center,
            style: TextStyle(color: muted, fontSize: 13.5),
          ),
        ],
      ),
    );
  }
}

/// The standard push transition.
Route<T> appRoute<T>(Widget page) {
  return PageRouteBuilder<T>(
    pageBuilder: (context, animation, secondaryAnimation) => page,
    transitionsBuilder: (context, animation, secondaryAnimation, child) {
      return CupertinoPageTransition(
        primaryRouteAnimation: animation,
        secondaryRouteAnimation: secondaryAnimation,
        linearTransition: true,
        child: child,
      );
    },
  );
}
