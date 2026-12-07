import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// Hides the + buttons ([AutoHideFab]) while the user scrolls a list down,
/// so they never cover the items under them, and brings them back when the
/// user scrolls up. Placed once, around every screen (MaterialApp.builder):
/// scroll notifications of any page bubble up to it.
class FabScrollScope extends StatefulWidget {
  const FabScrollScope({super.key, required this.child});

  final Widget child;

  /// Whether the + buttons are shown now.
  static final ValueNotifier<bool> visible = ValueNotifier(true);

  @override
  State<FabScrollScope> createState() => _FabScrollScopeState();
}

class _FabScrollScopeState extends State<FabScrollScope> {
  bool _onScroll(UserScrollNotification notification) {
    // Up and down only: a sideways list (chips, tabs) changes nothing.
    if (notification.metrics.axis != Axis.vertical) return false;
    switch (notification.direction) {
      case ScrollDirection.reverse:
        // Not for a list that is barely longer than the screen.
        if (notification.metrics.maxScrollExtent > 0) {
          FabScrollScope.visible.value = false;
        }
      case ScrollDirection.forward:
        FabScrollScope.visible.value = true;
      case ScrollDirection.idle:
        // Back at the top: shown.
        if (notification.metrics.pixels <=
            notification.metrics.minScrollExtent) {
          FabScrollScope.visible.value = true;
        }
    }
    return false;
  }

  @override
  Widget build(BuildContext context) =>
      NotificationListener<UserScrollNotification>(
        onNotification: _onScroll,
        child: widget.child,
      );
}

/// A floating + button that slides away while its screen's list is
/// scrolled down (see [FabScrollScope]). It shows again when the user
/// scrolls up, and is shown whenever its screen opens.
class AutoHideFab extends StatefulWidget {
  const AutoHideFab({super.key, required this.child});

  /// The FloatingActionButton.
  final Widget child;

  @override
  State<AutoHideFab> createState() => _AutoHideFabState();
}

class _AutoHideFabState extends State<AutoHideFab> {
  @override
  void initState() {
    super.initState();
    // A new screen starts with its button shown, whatever the last one did.
    FabScrollScope.visible.value = true;
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
        valueListenable: FabScrollScope.visible,
        builder: (context, visible, child) => IgnorePointer(
          ignoring: !visible,
          child: AnimatedSlide(
            offset: visible ? Offset.zero : const Offset(0, 2),
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOut,
            child: AnimatedOpacity(
              opacity: visible ? 1 : 0,
              duration: const Duration(milliseconds: 200),
              child: child,
            ),
          ),
        ),
        child: widget.child,
      );
}
