import 'package:bsat/screens/home/dashboard/dashboard.dart';
import 'package:bsat/screens/home/settings_page.dart';
import 'package:bsat/screens/home/tools_page.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../utils/ui.dart';
import 'data_page.dart';

/// Space a tab's scrolling content leaves at its end so the last row can be
/// scrolled clear of the floating navigation bar.
const kHomeNavClearance = 110.0;

/// The tabs of the home shell, in bar order.
enum HomeTab { home, data, tools, settings }

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int _selectedIndex = 0;

  late final List<Widget> _pages = [
    DashBoardPage(
      isDashboard: true,
      onOpenTab: (tab) => setState(() => _selectedIndex = tab.index),
    ),
    const DataPage(),
    const ToolsPage(),
    const HomeSettingsPage(),
  ];

  static const _destinations = <(IconData, IconData, String)>[
    (CupertinoIcons.house, CupertinoIcons.house_fill, 'Home'),
    (
      CupertinoIcons.chart_bar_square,
      CupertinoIcons.chart_bar_square_fill,
      'Data'
    ),
    (CupertinoIcons.wrench, CupertinoIcons.wrench_fill, 'Tools'),
    (CupertinoIcons.gear_alt, CupertinoIcons.gear_alt_fill, 'Settings'),
  ];

  @override
  void initState() {
    super.initState();
    _requestPermissions();
  }

  Future<void> _requestPermissions() async {
    // Request Phone permission for call state monitoring in background service
    // This must be requested in the foreground with an Activity context
    try {
      await Permission.phone.request();
    } catch (e) {
      // permission_handler only supports one in-flight request at a time and
      // throws (instead of queuing) if another request is already running,
      // e.g. one still resolving from the onboarding permissions screen.
      debugPrint("Phone permission request failed: $e");
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return PopScope(
      // Back from another tab returns to Home first instead of leaving the app.
      canPop: _selectedIndex == 0,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) setState(() => _selectedIndex = 0);
      },
      child: Scaffold(
        extendBody: true,
        body: SafeArea(
          bottom: false,
          child: IndexedStack(
            index: _selectedIndex,
            children: _pages,
          ),
        ),
        bottomNavigationBar: SafeArea(
          minimum: const EdgeInsets.fromLTRB(16, 0, 16, 14),
          child: Container(
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              color: theme.cardColor,
              borderRadius: BorderRadius.circular(26),
              border: Border.all(color: hairlineColor(context)),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: isDark ? 0.45 : 0.10),
                  blurRadius: 24,
                  offset: const Offset(0, 10),
                ),
              ],
            ),
            child: Row(
              children: [
                for (var i = 0; i < _destinations.length; i++)
                  Expanded(
                    child: _NavItem(
                      icon: _destinations[i].$1,
                      selectedIcon: _destinations[i].$2,
                      label: _destinations[i].$3,
                      selected: i == _selectedIndex,
                      onTap: () => setState(() => _selectedIndex = i),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _NavItem extends StatelessWidget {
  const _NavItem({
    required this.icon,
    required this.selectedIcon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final IconData selectedIcon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final primary = theme.colorScheme.primary;
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      excludeSemantics: true,
      child: Material(
        type: MaterialType.transparency,
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOut,
            padding: const EdgeInsets.symmetric(vertical: 9),
            decoration: BoxDecoration(
              color: selected ? tintOf(context, primary) : Colors.transparent,
              borderRadius: BorderRadius.circular(20),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  selected ? selectedIcon : icon,
                  size: 22,
                  color: selected ? primary : theme.hintColor,
                ),
                const SizedBox(height: 4),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: selected
                        ? theme.colorScheme.onSurface
                        : theme.hintColor,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
