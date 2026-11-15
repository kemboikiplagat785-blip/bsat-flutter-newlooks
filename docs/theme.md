# The App's Look

Everything visual comes from three files. Change the look there, not in
individual screens.

| File | What it holds |
| --- | --- |
| [lib/utils/theme.dart](../lib/utils/theme.dart) | The seven themes and every Material component style (buttons, inputs, dialogs, cards, switches, system bars). |
| [lib/utils/constants.dart](../lib/utils/constants.dart) | Brand colours (`kPrimaryColor`, `kIndigoColor`, `kWarningColor`, `kErrorColor`), spacing and the corner radius. |
| [lib/utils/ui.dart](../lib/utils/ui.dart) | Building blocks screens compose: `AppCard`, `IconBadge`, `StatusPill`, `NoticeBanner`, `EmptyState`, `appRoute`. |

## How themes work

- All themes are built by one function, `_buildTheme`, from a background, a
  card colour and an optional accent. They share shapes, type and component
  styles; only colours differ.
- `ThemeProvider` ([lib/providers/theme_provider.dart](../lib/providers/theme_provider.dart))
  holds the current theme, saves the choice, and feeds it to `MaterialApp`.
  The chooser is in Settings > Appearance.
- The typeface is Plus Jakarta Sans, bundled in `assets/fonts/` and declared
  in `pubspec.yaml`, so text never depends on the network.

## Adding a theme

1. In `theme.dart`, add a background constant and a `_buildTheme(...)` call.
2. In `ThemeProvider`, add a setter and a branch in `_loadTheme`.
3. In `settings.dart`, add an entry to the list in `_buildThemeSelector`.

## Rules that keep screens readable on every theme

- Take colours from the theme: `Theme.of(context).colorScheme.onSurface` for
  text, `hintColor` for secondary text, `cardColor` for surfaces. Fixed
  `Colors.white` / `Colors.black` / `Colors.grey` text breaks on some themes.
- Brand colours are fixed for all themes. For text or icons in one, pass it
  through `readableOn(context, color)`; for a soft background of one, use
  `tintOf(context, color)`. `IconBadge` and `StatusPill` do both.
- Use `AppCard` or `surfaceDecoration(context)` for a card.
- Start a page with `header(context, 'Title')`
  ([lib/components/header.dart](../lib/components/header.dart)), or an
  `AppBar`. Both keep clear of the status bar.
- Push pages with `Navigator.of(context).push(appRoute(const SomePage()))`.

## Legacy theme fields

Older screens read these `ThemeData` fields; `_buildTheme` keeps them
meaningful:

| Field | Meaning |
| --- | --- |
| `cardColor` | The solid surface cards sit on |
| `primaryColor` | Strong text/icon colour on the page (not the brand green) |
| `hintColor` | Secondary, quieter text |
| `indicatorColor` | The theme's secondary accent, used for utility icons |

The brand green is `colorScheme.primary` (or `kPrimaryColor`).
