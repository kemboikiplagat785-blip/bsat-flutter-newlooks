// Phone B handing its admin alerts to Phone A over a real, authenticated LAN
// session on 127.0.0.1, and copying settings between phones. Synthetic data
// only.
import 'package:bsat/services/app_alerts/admin_alert_relay.dart';
import 'package:bsat/services/app_alerts/app_alert_settings.dart';
import 'package:bsat/services/forwarding_transport.dart';
import 'package:bsat/services/lan/lan_data_transfer.dart';
import 'package:bsat/services/lan/lan_messages.dart';
import 'package:bsat/services/lan_forwarding_transport.dart';
import 'package:bsat/services/settings_transfer.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/lan_test_support.dart';
import 'support/stage0_harness.dart';

Map<String, dynamic> _alertRequest(String body) => {
      'title': 'BSAT admin alert',
      'body': 'Admin alert from Phone B',
      'senderDeviceName': 'Phone B',
      'recipientDeviceName': 'Phone A',
      'data': {
        'type': adminAlertType,
        'forwardingJobId': 'alert_${newLanRequestId()}',
        'senderDeviceName': 'Phone B',
        'recipientDeviceName': 'Phone A',
        'adminPhone': '0711000000',
        'body': body,
      },
    };

void main() {
  group('admin alert over LAN', () {
    late LanTestPhone a;
    late LanTestPhone b;
    final received = <Map<String, String>>[];

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      received.clear();
      a = await LanTestPhone.create(
        'Phone A',
        inboundHandler: (message, peer, reply) async {
          received.add(message.data);
          await reply({
            'data': {
              'type': 'MESSAGE_ACK',
              'ackKind': 'admin_alert_received',
              'status': 'received',
              'originalType': adminAlertType,
              'forwardingJobId': message.forwardingJobId,
              'senderDeviceName': 'Phone A',
              'recipientDeviceName': 'Phone B',
            },
          });
        },
      );
      b = await LanTestPhone.create('Phone B');
      await a.service.loadIdentity(createIfAbsent: true);
      await b.service.loadIdentity(createIfAbsent: true);
      await a.service.startListening();
      await b.service.startListening();
      await pairPhones(a, b);
    });

    tearDown(() async {
      await a.dispose();
      await b.dispose();
    });

    test('Phone A gets the message and its receipt completes the send',
        () async {
      final result = await LanForwardingTransport(client: b.service)
          .submit(ForwardingSubmission(_alertRequest('BSAT B: alert')));
      expect(result.accepted, isTrue);
      expect(received.single['body'], 'BSAT B: alert');
      expect(received.single['adminPhone'], '0711000000');
    });
  });

  group('admin alert validation', () {
    LanForwardingData validate(Map<String, Object?> data) =>
        validateLanForwardingData(
          data,
          allowed: lanRequestKinds,
          authenticatedPeerDeviceName: 'Phone B',
          ownDeviceName: 'Phone A',
        );

    test('a well-formed alert is accepted; an empty one is not', () {
      final data = Map<String, Object?>.from(
          _alertRequest('hello')['data'] as Map);
      expect(validate(data).kind, LanMessageKind.adminAlert);
      expect(lanReplyKindsFor(LanMessageKind.adminAlert),
          {LanMessageKind.adminAlertReceipt});
      expect(() => validate({...data, 'body': ' '}),
          throwsA(isA<LanMessageException>()));
      expect(() => validate({...data, 'senderDeviceName': 'Phone X'}),
          throwsA(isA<LanMessageException>()));
    });

    test('only a mobile number may be texted for a paired phone', () {
      expect(relayAdminNumber(''), '');
      expect(relayAdminNumber('254711000000'), '0711000000');
      expect(relayAdminNumber('0711000000'), '0711000000');
      expect(relayAdminNumber('100'), isNull);
    });
  });

  group('settings transfer', () {
    final h = Stage0Harness();
    setUpAll(Stage0Harness.setUpAllOnce);
    tearDownAll(Stage0Harness.tearDownAllOnce);
    setUp(() => h.setUp());
    tearDown(h.tearDown);

    test('copies chosen settings and custom statuses, never identity',
        () async {
      SharedPreferences.setMockInitialValues({
        'retry_minutes': 9,
        'forward_masked_messages': true,
        'transaction_error_strings': 'oops',
        'theme_mode': 'dark',
        'user_device_name': 'Phone A',
        'jwt_token': 'secret',
        'delivery_tokens': 40,
        AppAlertSettings.prefsKey: AppAlertSettings(
          adminPhone: '0711000000',
          relayDeviceName: 'Phone C',
          failedOn: {'transaction-error'},
        ).encode(),
      });
      final db = await h.db;
      await SQLiteService().insertCustomCode(
          pattern: 'try later', transactionStatus: 'transaction-error');
      Future<List<Map<String, Object?>>> customStatuses() =>
          db.rawQuery('SELECT pattern FROM "custom codes"');
      final json =
          await LanDataTransferService().exportJson(LanDataSets.settings);
      expect(json, isNot(contains('secret')));
      expect(json, isNot(contains('user_device_name')));
      expect(json, isNot(contains('delivery_tokens')));

      // The phone downloading them: Phone C itself.
      SharedPreferences.setMockInitialValues({
        'retry_minutes': 2,
        'user_device_name': 'Phone C',
        'jwt_token': 'mine',
      });
      await db.rawDelete('DELETE FROM "custom codes"');
      final result = await LanDataTransferService()
          .importJson(LanDataSets.settings, json);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getInt('retry_minutes'), 9);
      expect(prefs.getBool('forward_masked_messages'), isTrue);
      expect(prefs.getString('theme_mode'), 'dark');
      expect(prefs.getString('jwt_token'), 'mine');
      expect(prefs.getString('user_device_name'), 'Phone C');
      final alerts = AppAlertSettings.decode(
          prefs.getString(AppAlertSettings.prefsKey));
      expect(alerts.adminPhone, '0711000000');
      expect(alerts.failedOn, {'transaction-error'});
      expect(alerts.relayDeviceName, '',
          reason: 'a phone never relays to itself');
      expect((await customStatuses()).single['pattern'], 'try later');
      expect(result.added, greaterThanOrEqualTo(5));

      // Again: custom statuses are not doubled.
      await LanDataTransferService().importJson(LanDataSets.settings, json);
      expect(await customStatuses(), hasLength(1));
      expect(SettingsTransfer.keys, isNot(contains('jwt_token')));
    });
  });
}
