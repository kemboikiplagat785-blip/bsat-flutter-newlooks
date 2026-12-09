// Auto-retry of long pending transactions: on/off apart from the minutes,
// which the user picks from 0 to 30; values saved by earlier versions.
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final prefs = SharedPreferencesService();

  test('off with 20 minutes when never set', () async {
    SharedPreferences.setMockInitialValues({});
    expect(await prefs.getStalePendingRetryEnabled(), isFalse);
    expect(await prefs.getStalePendingRetryMinutes(),
        kStalePendingRetryDefaultMinutes);
  });

  test('0 minutes is a choice, not off', () async {
    SharedPreferences.setMockInitialValues({});
    await prefs.setStalePendingRetryEnabled(true);
    await prefs.setStalePendingRetryMinutes(0);
    expect(await prefs.getStalePendingRetryEnabled(), isTrue);
    expect(await prefs.getStalePendingRetryMinutes(), 0);
    await prefs.setStalePendingRetryMinutes(45);
    expect(await prefs.getStalePendingRetryMinutes(), 30);
  });

  test('earlier versions: minutes, 0 for off', () async {
    SharedPreferences.setMockInitialValues({'stale_pending_retry_minutes': 30});
    expect(await prefs.getStalePendingRetryEnabled(), isTrue);
    expect(await prefs.getStalePendingRetryMinutes(), 30);

    SharedPreferences.setMockInitialValues({'stale_pending_retry_minutes': 40});
    expect(await prefs.getStalePendingRetryMinutes(), 30);

    SharedPreferences.setMockInitialValues({'stale_pending_retry_minutes': 0});
    expect(await prefs.getStalePendingRetryEnabled(), isFalse);
    expect(await prefs.getStalePendingRetryMinutes(),
        kStalePendingRetryDefaultMinutes);
  });
}
