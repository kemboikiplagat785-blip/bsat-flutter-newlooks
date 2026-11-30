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

  final whatsapp = <({String to, String message})>[];
  bool whatsappWorks = true;
  @override
  Future<bool> sendWhatsapp(String to, String message) async {
    if (!whatsappWorks) return false;
    whatsapp.add((to: to, message: message));
    return true;
  }

  final relayed = <({String device, String adminPhone, String message})>[];
  bool relayWorks = true;
  @override
  Future<bool> relayToDevice(
      String deviceName, String adminPhone, String message) async {
    if (!relayWorks) return false;
    relayed.add((device: deviceName, adminPhone: adminPhone, message: message));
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
      expect(
          fill('JOHN DOE'),
          'BSAT alert: JOHN DOE 0115452664 was already recommended 1GB 1hr '
          '(Ksh 19) at 07:05.');
      expect(
          fill('manual'),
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
      var r = AppAlertService.nextFailedStreak(0, TransactionStatuses.error, 3);
      expect(r, (streak: 1, alarm: false));
      r = AppAlertService.nextFailedStreak(
          r.streak, TransactionStatuses.secondAttempt, 3);
      expect(r, (streak: 1, alarm: false));
      r = AppAlertService.nextFailedStreak(
          r.streak, TransactionStatuses.done, 3);
      expect(r, (streak: 0, alarm: false));
      r = AppAlertService.nextFailedStreak(2, TransactionStatuses.timedOut, 3);
      expect(r, (streak: 0, alarm: true));
    });

    test('reads airtime from *144# replies, null when there is none', () {
      expect(AppAlertService.parseAirtime('Bal:23.50KSH. Bonga: 12'), 23);
      expect(
          AppAlertService.parseAirtime('Your balance is Ksh 1,204.00'), 1204);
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
      expect(broken.maxFor(TransactionStatuses.error), 5);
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
        failedOn: {TransactionStatuses.error, TransactionStatuses.timedOut},
        failedMax: {TransactionStatuses.error: 3},
        adminPhone: '0711000000',
        callAdmin: true,
      ));
      for (final status in [
        TransactionStatuses.error,
        TransactionStatuses.error,
        TransactionStatuses.done, // resets
        TransactionStatuses.error,
        TransactionStatuses.timedOut, // its own count
        TransactionStatuses.hasOkoa, // not monitored
        TransactionStatuses.error,
      ]) {
        await service.reportTransactionResult(
            status: status, number: 712345678, amount: 20);
      }
      expect(device.rings, isEmpty);

      await service.reportTransactionResult(
          status: TransactionStatuses.error, number: 712345678, amount: 20);
      final kind = AppAlertService.failedKind(TransactionStatuses.error);
      expect(device.rings.single.alert.kind, kind);
      expect(device.rings.single.alert.title, 'Transactions failing: Errors');
      expect(device.rings.single.loud, isTrue);
      expect(device.sms.single.message, startsWith('BSAT Shop A: '));
      expect(device.calls, ['0711000000']);
      expect((await AppAlertService.activeAlert())?.kind, kind);
    });

    test('each failed category rings at its own count', () async {
      await save(AppAlertSettings(
        failedOn: {TransactionStatuses.timedOut, TransactionStatuses.hasOkoa},
        failedMax: {
          TransactionStatuses.timedOut: 2,
          TransactionStatuses.hasOkoa: 1,
        },
      ));
      await service.reportTransactionResult(
          status: TransactionStatuses.timedOut, number: 1, amount: 1);
      await service.reportTransactionResult(
          status: TransactionStatuses.hasOkoa, number: 1, amount: 1);
      expect(device.rings.single.alert.kind,
          AppAlertService.failedKind(TransactionStatuses.hasOkoa));
      await service.reportTransactionResult(
          status: TransactionStatuses.timedOut, number: 1, amount: 1);
      expect(device.rings.last.alert.kind,
          AppAlertService.failedKind(TransactionStatuses.timedOut));
      expect(device.rings, hasLength(2));
    });

    test('the old single failed switch turns every category on', () {
      final old = AppAlertSettings.decode(
          '{"monitorFailed":true,"maxFailedBeforeAlarm":4}');
      expect(old.failedOn, AppAlertSettings.failedCategories.keys.toSet());
      expect(old.maxFor(TransactionStatuses.offerChanged), 4);
      expect(AppAlertSettings.decode('{}').monitorFailed, isFalse);
    });

    test('a forwarded Second Attempt left to Phone A is not texted here',
        () async {
      await save(AppAlertSettings(
          notifyAlreadyRecommended: true, adminPhone: '0711000000'));
      await service.reportTransactionResult(
        status: TransactionStatuses.secondAttempt,
        number: 712345678,
        amount: 20,
        alertAdmin: false,
      );
      expect(device.sms, isEmpty);
    });

    test('the same alarm is not raised again within the cooldown', () async {
      await save(AppAlertSettings(
          failedOn: {TransactionStatuses.error},
          failedMax: {TransactionStatuses.error: 1}));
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
      await save(
          AppAlertSettings(monitorUnits: true, minTokens: 10, minHours: 6));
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
      await save(
          AppAlertSettings(monitorUnits: true, minTokens: 10, minHours: 6));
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
      device.subscriptionEnds =
          now.add(const Duration(days: 1, minutes: 40)).millisecondsSinceEpoch;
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
        expect(device.stops, 0);
        await check();
        expect(device.rings, hasLength(2));
        expect(device.rings.last.loud, isFalse);
        expect(device.rings.last.alert.title, 'LAN back with Shop B');
        expect(device.stops, 1, reason: 'back: the alarm stops by itself');
        expect(await AppAlertService.activeAlert(), isNull);
      });

      test('while down it is checked every 30 seconds', () async {
        device.reach['Shop B'] = false;
        await check();
        now = now.add(const Duration(minutes: 2));
        await check();
        expect(device.rings, hasLength(1));
        device.reach['Shop B'] = true;
        now = now.add(const Duration(seconds: 30));
        await check();
        expect(device.rings.last.alert.title, 'LAN back with Shop B');
        expect(device.stops, 1);
      });

      test('another alarm still ringing is not stopped', () async {
        device.reach['Shop B'] = false;
        await check();
        now = now.add(const Duration(minutes: 2));
        await check();
        await service.test(AppAlertSettings());
        device.reach['Shop B'] = true;
        now = now.add(const Duration(minutes: 2));
        await check();
        expect(device.stops, 0);
        expect(
            (await AppAlertService.activeAlert())?.kind, AppAlertService.kTest);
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
      await save(
          AppAlertSettings(monitorUnits: true, minTokens: 10, warnTokens: 30));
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
      await save(
          AppAlertSettings(networkPopup: true, networkIntervalMinutes: 30));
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

  group('admin messages', () {
    test('a reply in a watched My Replies category texts the admin', () async {
      await save(AppAlertSettings(
        adminPhone: '0711000000',
        replyAlertStatuses: {TransactionStatuses.unavailableOffer},
      ));
      await service.reportCustomerReply(
        status: TransactionStatuses.timedOut,
        number: 712345678,
        amount: 20,
        reply: 'Try again later',
      );
      expect(device.sms, isEmpty, reason: 'category not picked');
      await service.reportCustomerReply(
        status: TransactionStatuses.unavailableOffer,
        number: 712345678,
        amount: 20,
        name: 'JOHN DOE',
        reply: 'Add Ksh 5 for the 1GB offer',
      );
      expect(
          device.sms.single.message,
          'BSAT Shop A: Unavailable offer - JOHN DOE 0712345678, Ksh 20 at '
          '10:30. Reply sent: "Add Ksh 5 for the 1GB offer"');
    });

    test('WhatsApp, both, and SMS when WhatsApp cannot send', () async {
      await save(AppAlertSettings(
        notifyAlreadyRecommended: true,
        adminPhone: '0711000000',
        adminChannel: AdminChannel.whatsapp,
      ));
      Future<void> report() => service.reportTransactionResult(
          status: TransactionStatuses.secondAttempt, number: 1, amount: 1);
      await report();
      expect(device.whatsapp.single.to, '0711000000');
      expect(device.sms, isEmpty);

      await save(AppAlertSettings(
        notifyAlreadyRecommended: true,
        adminPhone: '0711000000',
        adminChannel: AdminChannel.both,
      ));
      await report();
      expect(device.whatsapp, hasLength(2));
      expect(device.sms, hasLength(1));

      await save(AppAlertSettings(
        notifyAlreadyRecommended: true,
        adminPhone: '0711000000',
        adminChannel: AdminChannel.whatsapp,
      ));
      device.whatsappWorks = false;
      await report();
      expect(device.sms, hasLength(2), reason: 'WhatsApp failed: SMS');
    });

    test('a relay phone sends it; this phone only if it cannot', () async {
      await save(AppAlertSettings(
        notifyAlreadyRecommended: true,
        relayDeviceName: 'Shop A main',
      ));
      Future<void> report() => service.reportTransactionResult(
          status: TransactionStatuses.secondAttempt, number: 1, amount: 1);
      await report();
      expect(device.relayed.single.device, 'Shop A main');
      expect(device.relayed.single.adminPhone, '',
          reason: 'no number here: the relay phone uses its own');
      expect(device.sms, isEmpty);

      await save(AppAlertSettings(
        notifyAlreadyRecommended: true,
        relayDeviceName: 'Shop A main',
        adminPhone: '0711000000',
      ));
      device.relayWorks = false;
      await report();
      expect(device.sms.single.to, '0711000000');
    });

    test('for a paired phone: sent here, never relayed again', () async {
      await save(AppAlertSettings(
        adminPhone: '0722000000',
        relayDeviceName: 'Elsewhere',
        smsEnabled: false,
      ));
      expect(
          await service.sendForPairedPhone(
              from: 'Shop B', adminPhone: '', message: 'hello'),
          isTrue);
      expect(device.relayed, isEmpty);
      expect(device.sms.single.to, '0722000000');
      await service.sendForPairedPhone(
          from: 'Shop B', adminPhone: '0733000000', message: 'hi');
      expect(device.sms.last.to, '0733000000');
    });
  });
}
