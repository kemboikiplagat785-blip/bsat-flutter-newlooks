import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../utils/constants.dart';

/// The bundled typeface (see `fonts:` in pubspec.yaml). Bundled, never fetched,
/// so the app looks the same with no internet.
const kFontFamily = 'PlusJakartaSans';

/// Builds one complete app theme from a small palette, so every variant
/// (light, dark, purple, ...) shares the same shapes, type and components and
/// only the colours differ.
///
/// The legacy fields older screens read are kept meaningful:
///  * `cardColor`       - the solid surface cards sit on
///  * `primaryColor`    - the strong "ink" colour (text/icons on the page)
///  * `hintColor`       - secondary, quieter ink
///  * `indicatorColor`  - the secondary accent used for utility icons
ThemeData _buildTheme({
  required Brightness brightness,
  required Color background,
  required Color card,
  Color? accent,
}) {
  final isDark = brightness == Brightness.dark;
  final ink = isDark ? const Color(0xFFF4F2F8) : const Color(0xFF14161C);
  final inkMuted = ink.withValues(alpha: isDark ? 0.64 : 0.60);
  final primary = isDark ? kPrimaryColor : const Color(0xFF0E8A3E);
  final secondary =
      accent ?? (isDark ? const Color(0xFF8B93FF) : const Color(0xFF4F46E5));
  final outline = ink.withValues(alpha: isDark ? 0.12 : 0.10);
  // A surface one step above the card, for dialogs, menus and sheets.
  final raised = Color.alphaBlend(ink.withValues(alpha: 0.05), card);

  final scheme = ColorScheme.fromSeed(
    seedColor: kPrimaryColor,
    brightness: brightness,
  ).copyWith(
    primary: primary,
    onPrimary: Colors.white,
    primaryContainer: Color.alphaBlend(primary.withValues(alpha: 0.18), card),
    onPrimaryContainer:
        isDark ? const Color(0xFFB9F5CF) : const Color(0xFF07431F),
    secondary: secondary,
    onSecondary: Colors.white,
    secondaryContainer:
        Color.alphaBlend(secondary.withValues(alpha: 0.18), card),
    onSecondaryContainer: ink,
    tertiary: kWarningColor,
    error: kErrorColor,
    onError: Colors.white,
    surface: background,
    onSurface: ink,
    onSurfaceVariant: inkMuted,
    surfaceContainerLowest: background,
    surfaceContainerLow: card,
    surfaceContainer: card,
    surfaceContainerHigh: raised,
    surfaceContainerHighest:
        Color.alphaBlend(ink.withValues(alpha: 0.09), card),
    surfaceTint: Colors.transparent,
    outline: ink.withValues(alpha: 0.28),
    outlineVariant: outline,
    inverseSurface: isDark ? const Color(0xFFF4F2F8) : const Color(0xFF22252D),
    onInverseSurface:
        isDark ? const Color(0xFF14161C) : const Color(0xFFF4F2F8),
    shadow: Colors.black,
    scrim: Colors.black,
  );

  final baseText = (isDark
          ? Typography.material2021().white
          : Typography.material2021().black)
      .apply(fontFamily: kFontFamily, bodyColor: ink, displayColor: ink);
  final textTheme = baseText.copyWith(
    headlineMedium: baseText.headlineMedium
        ?.copyWith(fontWeight: FontWeight.w800, letterSpacing: -0.6),
    headlineSmall: baseText.headlineSmall
        ?.copyWith(fontWeight: FontWeight.w800, letterSpacing: -0.4),
    titleLarge: baseText.titleLarge
        ?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.3),
    titleMedium: baseText.titleMedium?.copyWith(fontWeight: FontWeight.w700),
    titleSmall: baseText.titleSmall?.copyWith(fontWeight: FontWeight.w700),
    bodyLarge: baseText.bodyLarge?.copyWith(height: 1.4),
    bodyMedium: baseText.bodyMedium?.copyWith(height: 1.4),
    labelLarge: baseText.labelLarge?.copyWith(fontWeight: FontWeight.w700),
  );

  const buttonShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.all(Radius.circular(14)),
  );
  const buttonPadding = EdgeInsets.symmetric(horizontal: 20, vertical: 12);
  const buttonText = TextStyle(
    fontFamily: kFontFamily,
    fontWeight: FontWeight.w700,
    fontSize: 14,
    letterSpacing: 0.1,
  );

  OutlineInputBorder inputBorder(Color color, [double width = 1]) =>
      OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(color: color, width: width),
      );

  // One status/navigation bar style for every page, with or without an
  // AppBar: bars the colour of the page, icons that contrast with it.
  final overlayStyle = SystemUiOverlayStyle(
    statusBarColor: background,
    statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
    statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
    systemNavigationBarColor: background,
    systemNavigationBarIconBrightness:
        isDark ? Brightness.light : Brightness.dark,
    systemNavigationBarDividerColor: Colors.transparent,
  );

  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: scheme,
    fontFamily: kFontFamily,
    textTheme: textTheme,
    scaffoldBackgroundColor: background,
    canvasColor: background,
    cardColor: card,
    primaryColor: ink,
    hintColor: inkMuted,
    // ignore: deprecated_member_use
    indicatorColor: secondary,
    dividerColor: outline,
    visualDensity: VisualDensity.standard,
    appBarTheme: AppBarTheme(
      backgroundColor: background,
      foregroundColor: ink,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
      surfaceTintColor: Colors.transparent,
      systemOverlayStyle: overlayStyle,
      titleTextStyle: TextStyle(
        fontFamily: kFontFamily,
        color: ink,
        fontSize: 20,
        fontWeight: FontWeight.w700,
        letterSpacing: -0.3,
      ),
      iconTheme: IconThemeData(color: ink, size: 22),
    ),
    iconTheme: IconThemeData(color: ink),
    cardTheme: CardThemeData(
      color: card,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kBorderRadius),
        side: BorderSide(color: outline),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: raised,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      titleTextStyle: TextStyle(
        fontFamily: kFontFamily,
        color: ink,
        fontSize: 19,
        fontWeight: FontWeight.w700,
        letterSpacing: -0.2,
      ),
      contentTextStyle: TextStyle(
        fontFamily: kFontFamily,
        color: inkMuted,
        fontSize: 14.5,
        height: 1.45,
      ),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: raised,
      modalBackgroundColor: raised,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: raised,
      surfaceTintColor: Colors.transparent,
      elevation: 6,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: outline),
      ),
      textStyle: TextStyle(fontFamily: kFontFamily, color: ink, fontSize: 14),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: ink.withValues(alpha: isDark ? 0.06 : 0.04),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      hintStyle: TextStyle(color: ink.withValues(alpha: 0.38)),
      labelStyle: TextStyle(color: inkMuted),
      floatingLabelStyle:
          TextStyle(color: primary, fontWeight: FontWeight.w600),
      prefixIconColor: inkMuted,
      suffixIconColor: inkMuted,
      border: inputBorder(outline),
      enabledBorder: inputBorder(outline),
      disabledBorder: inputBorder(ink.withValues(alpha: 0.05)),
      focusedBorder: inputBorder(primary, 1.6),
      errorBorder: inputBorder(kErrorColor),
      focusedErrorBorder: inputBorder(kErrorColor, 1.6),
    ),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: primary,
      selectionColor: primary.withValues(alpha: 0.28),
      selectionHandleColor: primary,
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ElevatedButton.styleFrom(
        backgroundColor: primary,
        foregroundColor: Colors.white,
        disabledBackgroundColor: ink.withValues(alpha: 0.10),
        disabledForegroundColor: ink.withValues(alpha: 0.38),
        elevation: 0,
        shadowColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        padding: buttonPadding,
        minimumSize: const Size(48, 46),
        shape: buttonShape,
        textStyle: buttonText,
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: primary,
        foregroundColor: Colors.white,
        padding: buttonPadding,
        minimumSize: const Size(48, 46),
        shape: buttonShape,
        textStyle: buttonText,
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: ink,
        side: BorderSide(color: ink.withValues(alpha: 0.22)),
        padding: buttonPadding,
        minimumSize: const Size(48, 46),
        shape: buttonShape,
        textStyle: buttonText,
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: primary,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        shape: buttonShape,
        textStyle: buttonText,
      ),
    ),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: primary,
      foregroundColor: Colors.white,
      elevation: 3,
      focusElevation: 3,
      hoverElevation: 3,
      highlightElevation: 4,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      extendedTextStyle: buttonText,
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected)
            ? Colors.white
            : ink.withValues(alpha: 0.7),
      ),
      trackColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected)
            ? primary
            : ink.withValues(alpha: 0.12),
      ),
      trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
    ),
    checkboxTheme: CheckboxThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
      side: BorderSide(color: ink.withValues(alpha: 0.45), width: 1.6),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: ink.withValues(alpha: 0.06),
      selectedColor: primary.withValues(alpha: 0.20),
      side: BorderSide(color: outline),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      labelStyle: TextStyle(
        fontFamily: kFontFamily,
        color: ink,
        fontSize: 13,
        fontWeight: FontWeight.w600,
      ),
    ),
    listTileTheme: ListTileThemeData(
      iconColor: inkMuted,
      textColor: ink,
    ),
    dividerTheme: DividerThemeData(color: outline, thickness: 1),
    tabBarTheme: TabBarThemeData(
      indicatorColor: primary,
      labelColor: ink,
      unselectedLabelColor: inkMuted,
      dividerColor: Colors.transparent,
      labelStyle: buttonText,
      unselectedLabelStyle: buttonText.copyWith(fontWeight: FontWeight.w500),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: primary,
      linearTrackColor: ink.withValues(alpha: 0.10),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: scheme.inverseSurface,
      contentTextStyle: TextStyle(
        fontFamily: kFontFamily,
        color: scheme.onInverseSurface,
        fontSize: 14,
        fontWeight: FontWeight.w500,
      ),
      actionTextColor: isDark ? const Color(0xFF0E8A3E) : kPrimaryColor,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      elevation: 4,
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: scheme.inverseSurface,
        borderRadius: BorderRadius.circular(10),
      ),
      textStyle: TextStyle(
        fontFamily: kFontFamily,
        color: scheme.onInverseSurface,
        fontSize: 12,
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: card,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      height: 68,
      indicatorColor: primary.withValues(alpha: 0.16),
      labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
      labelTextStyle: WidgetStateProperty.resolveWith(
        (states) => TextStyle(
          fontFamily: kFontFamily,
          fontSize: 11.5,
          fontWeight: states.contains(WidgetState.selected)
              ? FontWeight.w700
              : FontWeight.w500,
          color: states.contains(WidgetState.selected) ? ink : inkMuted,
        ),
      ),
      iconTheme: WidgetStateProperty.resolveWith(
        (states) => IconThemeData(
          size: 23,
          color: states.contains(WidgetState.selected) ? primary : inkMuted,
        ),
      ),
    ),
  );
}

// Palettes. The swatch each theme shows in Settings is its background.
const kThemeLightBackground = Color(0xFFF4F5F9);
const kThemeDarkBackground = Color(0xFF0F1115);
const kThemeBrownBackground = Color(0xFF1E130C);
const kThemeIndigoBackground = Color(0xFF10143A);
const kThemePurpleBackground = Color(0xFF130D21);
const kThemePinkBackground = Color(0xFF2A0F1F);
const kThemeOledBackground = Color(0xFF000000);

final lightTheme = _buildTheme(
  brightness: Brightness.light,
  background: kThemeLightBackground,
  card: Colors.white,
);

final darkTheme = _buildTheme(
  brightness: Brightness.dark,
  background: kThemeDarkBackground,
  card: const Color(0xFF1A1D24),
);

final brownTheme = _buildTheme(
  brightness: Brightness.dark,
  background: kThemeBrownBackground,
  card: const Color(0xFF2D1E14),
  accent: const Color(0xFFE5B27A),
);

final indigoTheme = _buildTheme(
  brightness: Brightness.dark,
  background: kThemeIndigoBackground,
  card: const Color(0xFF1B2152),
);

final darkPurpleTheme = _buildTheme(
  brightness: Brightness.dark,
  background: kThemePurpleBackground,
  card: const Color(0xFF1F1732),
  accent: const Color(0xFFA594FF),
);

final pinkTheme = _buildTheme(
  brightness: Brightness.dark,
  background: kThemePinkBackground,
  card: const Color(0xFF3A1A2C),
  accent: const Color(0xFFFF8FC1),
);

// Pure black for OLED screens.
final blackAndWhiteTheme = _buildTheme(
  brightness: Brightness.dark,
  background: kThemeOledBackground,
  card: const Color(0xFF121212),
  accent: const Color(0xFFE6E6E6),
);
