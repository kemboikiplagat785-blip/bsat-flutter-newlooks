import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:pub_semver/pub_semver.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// What the server says about the newest version, compared to this phone.
class UpdateInfo {
  final String installed;
  final String latest;
  final bool available;

  /// "What's new" lines from the server's release_notes.
  final List<String> notes;

  const UpdateInfo({
    required this.installed,
    required this.latest,
    required this.available,
    required this.notes,
  });
}

/// The server's app-config carries "latest_version" and "release_notes".
/// Whoever fetches app-config (the kill switch check on the dashboard, the
/// update screen) passes it to [saveFromConfig], so the Home notice needs no
/// request of its own.
class UpdateService {
  static const _latestKey = 'update_latest_version';
  static const _notesKey = 'update_release_notes';

  /// The version whose Home notice the user has already opened.
  static const _seenKey = 'update_seen_version';

  static const _channel = MethodChannel('bsat_app_update');

  /// Parses "4.2.34", also "4.2.34+12" or "v4.2", into a [Version].
  static Version? parseVersion(String? value) {
    if (value == null) return null;
    final core = RegExp(r'\d+(\.\d+){0,2}').stringMatch(value);
    if (core == null) return null;
    final parts = core.split('.');
    while (parts.length < 3) {
      parts.add('0');
    }
    try {
      return Version.parse(parts.join('.'));
    } catch (_) {
      return null;
    }
  }

  /// release_notes may be a list of lines or one string with line breaks.
  static List<String> parseNotes(dynamic raw) {
    final lines = raw is List
        ? raw.map((e) => e.toString())
        : raw is String
            ? raw.split('\n')
            : const <String>[];
    return lines
        .map((l) => l.trim().replaceFirst(RegExp(r'^[-•*]\s*'), ''))
        .where((l) => l.isNotEmpty)
        .toList();
  }

  /// Remembers the latest version and its notes from an app-config answer.
  static Future<void> saveFromConfig(Map config) async {
    final latest = config['latest_version']?.toString();
    if (latest == null || latest.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_latestKey, latest);
    await prefs.setStringList(_notesKey, parseNotes(config['release_notes']));
  }

  /// Compares [latest] with the version installed on this phone.
  static Future<UpdateInfo?> compare(String? latest, List<String> notes) async {
    final latestV = parseVersion(latest);
    if (latest == null || latestV == null) return null;
    final installed = (await PackageInfo.fromPlatform()).version;
    final installedV = parseVersion(installed);
    return UpdateInfo(
      installed: installed,
      latest: latest,
      available: installedV != null && latestV > installedV,
      notes: notes,
    );
  }

  /// The last saved answer, compared with the installed version now (the
  /// app may have been updated since it was saved).
  static Future<UpdateInfo?> cached() async {
    final prefs = await SharedPreferences.getInstance();
    return compare(
      prefs.getString(_latestKey),
      prefs.getStringList(_notesKey) ?? const [],
    );
  }

  /// A newer version whose notice the user has not opened yet, for Home.
  static Future<UpdateInfo?> pendingNotice() async {
    final info = await cached();
    if (info == null || !info.available) return null;
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_seenKey) == info.latest ? null : info;
  }

  /// Hides the Home notice for [version]; a newer one shows it again.
  static Future<void> markSeen(String version) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_seenKey, version);
  }

  /// Whether Android lets BSAT install the APK it downloaded.
  static Future<bool> canInstallPackages() async {
    try {
      return await _channel.invokeMethod<bool>('canInstallPackages') ?? true;
    } catch (_) {
      return true; // unknown: let the installer ask
    }
  }

  /// Opens BSAT's "Allow from this source" switch in Android settings.
  static Future<void> openInstallPermission() async {
    try {
      await _channel.invokeMethod('openInstallPermission');
    } catch (_) {}
  }
}
