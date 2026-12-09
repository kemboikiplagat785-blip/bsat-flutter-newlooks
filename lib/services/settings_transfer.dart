import 'package:shared_preferences/shared_preferences.dart';

import 'app_alerts/app_alert_settings.dart';
import 'lan/lan_local_identity.dart';
import 'sqlite_service.dart';

/// Copies one phone's settings to another (Share / Download → Settings), so
/// a second phone is set up in a minute instead of screen by screen.
///
/// Only settings a user chooses travel: the Settings page, App Alert
/// Notifications, transaction strings, sort orders, theme, and Custom
/// Statuses. Never this phone's identity, login, subscription, tokens,
/// pairings, SIM ids or running state.
class SettingsTransfer {
  /// Preference keys that are settings, and nothing else.
  static const keys = {
    'auto_save_contacts',
    'postfix_contact_name',
    'retry_minutes',
    'stale_pending_retry_minutes',
    'stale_pending_retry_enabled',
    'auto_delete_after_number_of_days',
    'can_auto_switch',
    'use_signature',
    'forward_unavailable_limit',
    'forward_masked_messages',
    'auto_retry_unprocessed_sms',
    'auto_retry_unprocessed_sms_minutes',
    'auto_schedule_failed',
    'download_offers',
    'can_auto_retry_sms',
    'can_auto_retry_data',
    'transaction_error_strings',
    'transaction_success_strings',
    'transaction_failed_strings',
    'transaction_timed_out_strings',
    'sms_buy_for_another_enabled',
    'share_replies_clients_lan',
    'cost-aware',
    'theme_mode',
    'offers_sort',
    'replies_sort_order',
    AppAlertSettings.prefsKey,
  };

  static const _customStatusTable = '"custom codes"';

  /// This phone's settings, as items of a data set.
  static Future<List<Map<String, Object?>>> export() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final items = <Map<String, Object?>>[];
    for (final key in keys) {
      final value = prefs.get(key);
      final type = switch (value) {
        bool() => 'bool',
        int() => 'int',
        double() => 'double',
        String() => 'string',
        List() => 'list',
        _ => null,
      };
      if (type == null) continue;
      items.add({'key': key, 'type': type, 'value': value});
    }
    try {
      final rows = await SQLiteService().rawQueryInput(
          'SELECT pattern, transactionStatus, isCaseSensitive '
          'FROM $_customStatusTable',
          const []);
      for (final row in rows) {
        items.add({
          'customStatus': {
            'pattern': row['pattern'],
            'transactionStatus': row['transactionStatus'],
            'isCaseSensitive': row['isCaseSensitive'],
          },
        });
      }
    } catch (_) {}
    return items;
  }

  /// Applies [items] from another phone: its settings replace this phone's
  /// (only the keys in [keys]); its Custom Statuses are added when this
  /// phone does not have them. Returns how many were applied.
  static Future<int> import(
    List<Map> items, {
    void Function(int done, int total)? onProgress,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final own = (await forwardingDeviceName() ?? '').trim();
    var existing = <String>{};
    try {
      final rows = await SQLiteService().rawQueryInput(
          'SELECT pattern, transactionStatus FROM $_customStatusTable',
          const []);
      existing = {
        for (final r in rows) '${r['pattern']}|${r['transactionStatus']}',
      };
    } catch (_) {}

    var applied = 0;
    for (var i = 0; i < items.length; i++) {
      onProgress?.call(i, items.length);
      final item = items[i];
      final status = item['customStatus'];
      if (status is Map) {
        final pattern = status['pattern']?.toString() ?? '';
        final mapped = status['transactionStatus']?.toString() ?? '';
        if (pattern.trim().isEmpty || mapped.isEmpty) continue;
        if (!existing.add('$pattern|$mapped')) continue;
        await SQLiteService().insertCustomCode(
          pattern: pattern,
          transactionStatus: mapped,
          isCaseSensitive: '${status['isCaseSensitive']}' == '1',
        );
        applied++;
        continue;
      }
      final key = item['key']?.toString() ?? '';
      if (!keys.contains(key)) continue;
      var value = item['value'];
      if (key == AppAlertSettings.prefsKey && value is String) {
        value = _alertsForThisPhone(value, own);
      }
      final ok = switch (item['type']) {
        'bool' when value is bool => await prefs.setBool(key, value),
        'int' when value is num => await prefs.setInt(key, value.toInt()),
        'double' when value is num =>
          await prefs.setDouble(key, value.toDouble()),
        'string' when value is String => await prefs.setString(key, value),
        'list' when value is List =>
          await prefs.setStringList(key, [for (final v in value) v.toString()]),
        _ => false,
      };
      if (ok) applied++;
    }
    onProgress?.call(items.length, items.length);
    return applied;
  }

  /// A phone never relays its admin messages to itself.
  static String _alertsForThisPhone(String raw, String ownDeviceName) {
    final settings = AppAlertSettings.decode(raw);
    if (settings.relayDeviceName.trim() == ownDeviceName) {
      settings.relayDeviceName = '';
    }
    return settings.encode();
  }
}
