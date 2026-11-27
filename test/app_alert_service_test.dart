import 'package:bsat/services/app_alerts/app_alert_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat_alarm/bsat_alarm.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class FakeDevice implements AppAlertDevice {
  final rings = <({AppAlert alert, bool loud})>[];
  final sms = <({String to, String message, int slot})>[];
  final calls = <String>[];
  bool accessibilityOn = true;
  List<SimSignal> signals = [];
  List<AlertSim> simList = const [AlertSim(0, 11), AlertSim(1, 22)];
  Map<int, String?> airtimeReplies = {};
  bool idle = true;
  int tokens = 100;
  int subscriptionEnds = 0;
  int stops = 0;

  @override
  Future<void> ring(AppAlert alert, AppAlertSettings settings,
      {required bool loud}) async {
    rings.add((alert: alert, loud: loud));
  }

  @override
  Future<void> stopRinging() async => stops++;
  @override
  Future<bool> isAccessibilityEnabled() async => accessibilityOn;
  @override
  Future<List<SimSignal>> signalLevels() async => signals;
  @override
  Future<List<AlertSim>> sims() async => simList;
  @override
  Future<String?> dialAirtimeBalance(int subscriptionId) async =>
      airtimeReplies[subscriptionId];
  @override
  Future<bool> isPhoneIdle() async => idle;
  @override
  Future<bool> sendSms(String to, String message, int simSlot) async {
    sms.add((to: to, message: message, slot: simSlot));
    return true;
  }

  @override
  Future<bool> placeCall(String number) async {
    calls.add(number);
    return true;
  }

  @override
  Future<int> deliveryTokens() async => tokens;
  @override
  Future<int> subscriptionEndsAtMs() async => subscriptionEnds;
  @override
  Future<String?> offerName(int offerId) async => 'Offer #$offerId';
  @override
  Future<String> deviceName() async => 'Shop A';

  List<String> peers = const [];

  /// Per phone: true reached, false not, missing = cannot be told.
  Map<String, bool> reach = {};
  @override
  Future<List<String>> lanPeers() async => peers;
  @override
  Future<bool?> canReachLanPeer(String deviceName) async => reach[deviceName];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeDevice device;
  late DateTime now;
  late AppAlertService service;

  Future<void> save(AppAlertSettings s) => AppAlertService.saveSettings(s);

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    device = FakeDevice();
    now = DateTime(2026, 11, 26, 10, 30);
    service = AppAlertService(device: device, clock: () => now);
  });

  group('pure rules', () {
    test('fills the admin message', () {
      expect(
        AppAlertService.fillTemplate(
          'Alert: @phone already got @offer (Ksh @amount) at @time',
          phone: '0712345678',
          offer: '1GB 1hr',
          amount: 19,
          time: DateTime(2026, 1, 1, 7, 5),
        ),
        'Alert: 0712345678 already got 1GB 1hr (Ksh 19) at 07:05',
      );
    });

    test('@name is the customer, and is dropped when unknown', () {
      String fill(String name) => AppAlertService.fillTemplate(
            AppAlertSettings.defaultAlreadyRecommendedMessage,
            name: AppAlertService.customerName(name),
            phone: '0115452664',
            offer: '1GB 1hr',
            amount: 19,
            time: DateTime(2026, 1, 1, 7, 5),
          );
      expect(fill('JOHN DOE'),
          'BSAT alert: JOHN DOE 0115452664 was already recommended 1GB 1hr '
          '(Ksh 19) at 07:05.');
      expect(fill('manual'),
          'BSAT alert: 0115452664 was already recommended 1GB 1hr '
          '(Ksh 19) at 07:05.');
    });

    test('a saved copy of the old default message gets @name', () {
      final old = AppAlertSettings(
        alreadyRecommendedMessage: 'BSAT alert: @phone was already '
            'recommended @offer (Ksh @amount) at @time.',
      );
      expect(AppAlertSettings.decode(old.encode()).alreadyRecommendedMessage,
          AppAlertSettings.defaultAlreadyRecommendedMessage);
      final own = AppAlertSettings(alreadyRecommendedMessage: 'Call @phone');
      expect(AppAlertSettings.decode(own.encode()).alreadyRecommendedMessage,
          'Call @phone');
    });

    test('failed streak counts failures, resets on success, ignores others',
        () {
      var r = AppAlertService.nextFailedStreak(
          0, TransactionStatuses.error, 3);
      expect(r, (streak: 1, alarm: false));
      r = AppAlertService.nextFailedStreak(
          r.streak, TransactionStatuses.secondAttempt, 3);
      expect(r, (streak: 1, alarm: false));
      r = AppAlertService.nextFailedStreak(
          r.streak, TransactionStatuses.done, 3);
      expect(r, (streak: 0, alarm: false));
      r = AppAlertService.nextFailedStreak(
          2, TransactionStatuses.timedOut, 3);
      expect(r, (streak: 0, alarm: true));
    });

    test('reads airtime from *144# replies, null when there is none', () {
      expect(AppAlertService.parseAirtime('Bal:23.50KSH. Bonga: 12'), 23);
      expect(AppAlertService.parseAirtime('Your balance is Ksh 1,204.00'),
          1204);
      expect(AppAlertService.parseAirtime('Connection problem or invalid MMI'),
          isNull);
    });

    test('signal labels and hours', () {
      expect(AppAlertService.weakSignalLabel(1), 'Weak');
      expect(AppAlertService.weakSignalLabel(2), 'Fair');
      expect(AppAlertService.weakSignalLabel(3), isNull);
      expect(AppAlertService.weakSignalLabel(-1), isNull);
      expect(AppAlertService.formatHours(3.5), '3h 30m');
      expect(AppAlertService.formatHours(0.25), '15m');
    });

    test('settings survive a round trip and damaged values fall back', () {
      final s = AppAlertSettings(
        adminPhone: '0700000000',
        airtimeSims: AirtimeSims.both,
        tone: AlarmTone.ringtone,
        volume: 0.36,
        minHours: 1.5,
      );
      final back = AppAlertSettings.decode(s.encode());
      expect(back.toJson(), s.toJson());

      final broken = AppAlertSettings.decode(
          '{"maxFailedBeforeAlarm":0,"volume":"loud","tone":"x"}');
      expect(broken.maxFailedBeforeAlarm, 5);
      expect(broken.volume, 0.8);
      expect(broken.tone, AlarmTone.alarm);
      expect(AppAlertSettings.decode('not json').smsEnabled, isTrue);
    });
  });

  group('transaction results', () {
    test('already recommended texts the admin from the chosen SIM', () async {
      await save(AppAlertSettings(
        notifyAlreadyRecommended: true,
        adminPhone: '0711000000',
        smsSimSlot: 1,
        alreadyRecommendedMessage: '@phone had @offer',
      ));
      await service.reportTransactionResult(
        status: TransactionStatuses.secondAttempt,
        number: 712345678,
        amount: 20,
        offerId: 4,
      );
      expect(device.sms.single.to, '0711000000');
      expect(device.sms.single.slot, 1);
      expect(device.sms.single.message, '0712345678 had Offer #4');
      expect(device.rings, isEmpty);
    });

    test('no SMS when the master switch is off', () async {
      await save(AppAlertSettings(
        notifyAlreadyRecommended: true,
        adminPhone: '0711000000',
        smsEnabled: false,
      ));
      await service.reportTransactionResult(
        status: TransactionStatuses.secondAttempt,
        number: 712345678,
        amount: 20,
      );
      expect(device.sms, isEmpty);
    });

    test('alarm after N failures in a row, then texts and calls admin',
        () async {
      await save(AppAlertSettings(
        monitorFailed: true,
        maxFailedBeforeAlarm: 3,
        adminPhone: '0711000000',
        callAdmin: true,
      ));
      for (final status in [
        TransactionStatuses.error,
        TransactionStatuses.error,
        TransactionStatuses.done, // resets
        TransactionStatuses.error,
        TransactionStatuses.timedOut,
      ]) {
        await service.reportTransactionResult(
            status: status, number: 712345678, amount: 20);
      }
      expect(device.rings, isEmpty);

      await service.reportTransactionResult(
          status: TransactionStatuses.hasOkoa, number: 712345678, amount: 20);
      expect(device.rings.single.alert.kind, AppAlertService.kFailed);
      expect(device.rings.single.loud, isTrue);
      expect(device.sms.single.message, startsWith('BSAT Shop A: '));
      expect(device.calls, ['0711000000']);
      expect((await AppAlertService.activeAlert())?.kind,
          AppAlertService.kFailed);
    });

    test('the same alarm is not raised again within the cooldown', () async {
      await save(AppAlertSettings(monitorFailed: true, maxFailedBeforeAlarm: 1));
      await service.reportTransactionResult(
          status: TransactionStatuses.error, number: 1, amount: 1);
      now = now.add(const Duration(minutes: 5));
      await service.reportTransactionResult(
          status: TransactionStatuses.error, number: 1, amount: 1);
      expect(device.rings, hasLength(1));
      now = now.add(AppAlertService.cooldown);
      await service.reportTransactionResult(
          status: TransactionStatuses.error, number: 1, amount: 1);
      expect(device.rings, hasLength(2));
    });
  });

  group('timed checks', () {
    test('accessibility off rings once until it is back on', () async {
      await save(AppAlertSettings(disconnectAlarm: true));
      device.accessibilityOn = false;
      await service.tick();
      now = now.add(const Duration(hours: 1));
      await service.tick();
      expect(device.rings, hasLength(1));

      device.accessibilityOn = true;
      await service.tick();
      device.accessibilityOn = false;
      now = now.add(const Duration(hours: 1));
      await service.tick();
      expect(device.rings, hasLength(2));
    });

    test('airtime: dials only when due and idle, alarms below minimum',
        () async {
      await save(AppAlertSettings(
        monitorAirtime: true,
        airtimeSims: AirtimeSims.both,
        minAirtimeKsh: 50,
        airtimeIntervalMinutes: 30,
      ));
      device.airtimeReplies = {11: 'Bal:120.00KSH', 22: 'Bal:12.40KSH'};

      device.idle = false;
      await service.tick();
      expect(await AppAlertService.lastAirtimeReading(1), isNull);

      device.idle = true;
      await service.tick();
      expect(device.rings.single.alert.title, 'Low airtime on SIM 2');
      expect((await AppAlertService.lastAirtimeReading(0))?.ksh, 120);

      // Not due again for 30 minutes.
      device.airtimeReplies = {11: 'Bal:1.00KSH', 22: 'Bal:12.40KSH'};
      now = now.add(const Duration(minutes: 10));
      await service.tick();
      expect(device.rings, hasLength(1));
    });

    test('an unreadable airtime reply raises nothing', () async {
      await save(AppAlertSettings(monitorAirtime: true));
      device.airtimeReplies = {11: 'Connection problem or invalid MMI code'};
      await service.tick();
      expect(device.rings, isEmpty);
    });

    test('units: low tokens without a subscription; ending subscription',
        () async {
      await save(AppAlertSettings(monitorUnits: true, minTokens: 10, minHours: 6));
      device.tokens = 3;
      device.subscriptionEnds = 0;
      await service.tick();
      expect(device.rings.single.alert.kind, AppAlertService.kTokens);

      // Subscribed with 2h left and few tokens: the time alarm.
      device.subscriptionEnds =
          now.add(const Duration(hours: 2)).millisecondsSinceEpoch;
      now = now.add(const Duration(minutes: 6));
      device.subscriptionEnds =
          now.add(const Duration(hours: 2)).millisecondsSinceEpoch;
      await service.tick();
      expect(device.rings.last.alert.kind, AppAlertService.kTime);
      expect(device.rings.last.alert.body, contains('2h'));
    });

    test('ending subscription is quiet when tokens can carry on', () async {
      await save(AppAlertSettings(monitorUnits: true, minTokens: 10, minHours: 6));
      device.tokens = 500;
      device.subscriptionEnds =
          now.add(const Duration(hours: 1)).millisecondsSinceEpoch;
      await service.tick();
      expect(device.rings, isEmpty);
    });

    test('subscription end reminder rings at the chosen time before the end',
        () async {
      await save(AppAlertSettings(
        remindPlanEnd: true,
        planEndLeadMinutes: 30,
        adminPhone: '0712345678',
      ));
      device.tokens = 500;
      device.subscriptionEnds =
          now.add(const Duration(minutes: 45)).millisecondsSinceEpoch;
      await service.tick();
      expect(device.rings, isEmpty, reason: '45 min left, reminder at 30');

      now = now.add(const Duration(minutes: 16));
      await service.tick();
      expect(device.rings.single.alert.kind, AppAlertService.kPlanEnd);
      expect(device.rings.single.loud, isTrue);
      expect(device.rings.single.alert.title, 'Subscription ends in 29m');
      expect(device.sms.single.to, '0712345678');

      // Still ending: once per plan.
      now = now.add(const Duration(minutes: 1));
      await service.tick();
      expect(device.rings, hasLength(1));

      // Renewed for another day: the next end rings again.
      device.subscriptionEnds = now
          .add(const Duration(days: 1, minutes: 40))
          .millisecondsSinceEpoch;
      now = now.add(const Duration(minutes: 1));
      await service.tick();
      expect(device.rings, hasLength(1));
      now = now.add(const Duration(days: 1, minutes: 15));
      await service.tick();
      expect(device.rings, hasLength(2));
    });

    test('subscription end reminder: 10 minutes, off, or no plan', () async {
      await save(AppAlertSettings(remindPlanEnd: true, planEndLeadMinutes: 10));
      device.subscriptionEnds =
          now.add(const Duration(minutes: 20)).millisecondsSinceEpoch;
      await service.tick();
      expect(device.rings, isEmpty);
      now = now.add(const Duration(minutes: 11));
      await service.tick();
      expect(device.rings.single.alert.title, 'Subscription ends in 9m');

      device.rings.clear();
      await save(AppAlertSettings(remindPlanEnd: false));
      device.subscriptionEnds =
          now.add(const Duration(minutes: 5)).millisecondsSinceEpoch;
      now = now.add(const Duration(minutes: 2));
      await service.tick();
      expect(device.rings, isEmpty);

      await save(AppAlertSettings(remindPlanEnd: true));
      device.subscriptionEnds = 0;
      now = now.add(const Duration(minutes: 2));
      await service.tick();
      expect(device.rings, isEmpty);
    });

    group('LAN disconnect alarm', () {
      Future<void> check() async {
        await service.tick();
        await service.lanCheckDone;
      }

      setUp(() async {
        await save(AppAlertSettings(
          lanDisconnectAlarm: true,
          lanIntervalMinutes: 2,
          adminPhone: '0712345678',
        ));
        device.peers = const ['Shop B', 'Shop C'];
        device.reach = {'Shop B': true, 'Shop C': true};
      });

      test('rings after two missed checks, once, then a notice when back',
          () async {
        await check();
        expect(device.rings, isEmpty);

        device.reach['Shop B'] = false;
        now = now.add(const Duration(minutes: 2));
        await check();
        expect(device.rings, isEmpty, reason: 'one miss may be Wi-Fi napping');

        now = now.add(const Duration(minutes: 2));
        await check();
        final ring = device.rings.single;
        expect(ring.loud, isTrue);
        expect(ring.alert.title, 'LAN disconnected from Shop B');
        expect(ring.alert.body, contains('Shop A cannot reach Shop B'));
        expect(device.sms.single.to, '0712345678');

        now = now.add(const Duration(minutes: 2));
        await check();
        expect(device.rings, hasLength(1), reason: 'still down: once');

        device.reach['Shop B'] = true;
        now = now.add(const Duration(minutes: 2));
        await check();
        expect(device.rings, hasLength(2));
        expect(device.rings.last.loud, isFalse);
        expect(device.rings.last.alert.title, 'LAN back with Shop B');
      });

      test('a reached check in between starts the count again', () async {
        device.reach['Shop C'] = false;
        await check();
        device.reach['Shop C'] = true;
        now = now.add(const Duration(minutes: 2));
        await check();
        device.reach['Shop C'] = false;
        now = now.add(const Duration(minutes: 2));
        await check();
        expect(device.rings, isEmpty);
      });

      test('not checked before the interval, nor when it cannot be told',
          () async {
        device.reach = {};
        await check();
        now = now.add(const Duration(minutes: 2));
        await check();
        expect(device.rings, isEmpty);

        device.reach = {'Shop B': false, 'Shop C': true};
        now = now.add(const Duration(minutes: 2));
        await check();
        now = now.add(const Duration(minutes: 1));
        await check();
        expect(device.rings, isEmpty, reason: 'second check not due yet');
      });

      test('off: never checked', () async {
        await save(AppAlertSettings(lanDisconnectAlarm: false));
        device.reach = {'Shop B': false};
        for (var i = 0; i < 3; i++) {
          now = now.add(const Duration(minutes: 2));
          await check();
        }
        expect(device.rings, isEmpty);
      });
    });

    test('tokens almost finished without a plan: a quiet notice', () async {
      await save(AppAlertSettings(
          monitorUnits: true, minTokens: 10, warnTokens: 30));
      device.tokens = 20;
      device.subscriptionEnds = 0;
      await service.tick();
      expect(device.rings.single.alert.kind, AppAlertService.kTokensSoon);
      expect(device.rings.single.loud, isFalse);
    });

    test('no notice when switched off, or with enough tokens', () async {
      await save(AppAlertSettings(
          monitorUnits: true, minTokens: 10, warnAlmostEnding: false));
      device.tokens = 20;
      device.subscriptionEnds = 0;
      await service.tick();
      expect(device.rings, isEmpty);

      await save(AppAlertSettings(monitorUnits: true, warnTokens: 30));
      device.tokens = 500;
      device.subscriptionEnds = 0;
      now = now.add(const Duration(minutes: 6));
      await service.tick();
      expect(device.rings, isEmpty);
    });

    test('network pop-up is quiet and repeats each interval while weak',
        () async {
      await save(AppAlertSettings(networkPopup: true, networkIntervalMinutes: 30));
      device.signals = const [
        SimSignal(slot: 0, subscriptionId: 11, carrier: 'Safaricom', level: 1),
        SimSignal(slot: 1, subscriptionId: 22, carrier: 'Airtel', level: 4),
      ];
      await service.tick();
      expect(device.rings.single.loud, isFalse);
      expect(device.rings.single.alert.title, 'Weak network on SIM 1');
      expect(device.sms, isEmpty);

      now = now.add(const Duration(minutes: 31));
      await service.tick();
      expect(device.rings, hasLength(2));
    });

    test('nothing runs when every monitor is off', () async {
      device.accessibilityOn = false;
      await service.tick();
      expect(device.rings, isEmpty);
    });
  });

  test('dismissing stops the ringing and clears the waiting alarm', () async {
    await service.test(AppAlertSettings());
    expect(await AppAlertService.activeAlert(), isNotNull);
    expect(device.sms, isEmpty, reason: 'a test never texts the admin');
    await service.dismissActive();
    expect(device.stops, 1);
    expect(await AppAlertService.activeAlert(), isNull);
  });
}
