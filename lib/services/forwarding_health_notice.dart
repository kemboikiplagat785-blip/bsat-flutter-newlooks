import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// Shows a notification about a forwarding problem between paired phones:
/// one that the phones (connection, settings) cause, not BSAT. [key] names
/// the problem; a notice with the same key replaces the earlier one.
Future<void> showForwardingProblemNotice({
  required String key,
  required String title,
  required String body,
}) async {
  try {
    final plugin = FlutterLocalNotificationsPlugin();
    await plugin.initialize(const InitializationSettings(
      android: AndroidInitializationSettings('@mipmap/launcher_icon'),
    ));
    await plugin.show(
      'forwarding_problem_$key'.hashCode & 0x7fffffff,
      title,
      body,
      NotificationDetails(
        android: AndroidNotificationDetails(
          'forwarding_problems',
          'Forwarding problems',
          channelDescription:
              'A paired phone is not confirming forwarded payments',
          importance: Importance.high,
          priority: Priority.high,
          styleInformation: BigTextStyleInformation(body),
        ),
      ),
    );
  } catch (_) {
    // No notifications here (tests, or not Android).
  }
}
