// A USSD session that hangs is cancelled natively; the app dials it again at
// once only when the input that buys was never sent. Synthetic replies only:
// the USSD channel is answered here, nothing is dialed.
import 'package:bsat/services/phone_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/stage0_harness.dart';

void main() {
  final h = Stage0Harness();

  setUpAll(Stage0Harness.setUpAllOnce);
  tearDownAll(Stage0Harness.tearDownAllOnce);
  tearDown(h.tearDown);

  /// What the native runner answers, one per dial, in order.
  late List<Object> replies;
  late List<MethodCall> dials;

  setUp(() async {
    await h.setUp();
    replies = [];
    dials = [];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(ussdChannel, (call) async {
      dials.add(call);
      final reply = replies.removeAt(0);
      if (reply is PlatformException) throw reply;
      return reply;
    });
  });

  Map<String, Object?> hung({required bool mayHaveCompleted, int steps = 2}) =>
      {
        'lastresponse': '',
        'conversation': <Object?>[],
        'signatureComplete': false,
        'offerChanged': false,
        'timeout': true,
        'cancelled': true,
        'mayHaveCompleted': mayHaveCompleted,
        'stepsSent': steps,
      };

  const bought = {
    'lastresponse': 'SYNTHETIC You have bought 1GB for 24hrs.',
    'conversation': <Object?>[],
    'signatureComplete': false,
    'offerChanged': false,
  };

  const code = '*180*5*2*0700000000*2*1#';

  /// One request as the app sends it: a session, redialed while it hangs
  /// before the step that buys.
  Future<List<Map<String, dynamic>>> request(String code) =>
      PhoneService.sendWithHangRedial(
          () => PhoneService.sendUssdSequence(code, 1),
          label: code);

  test('a hang before the step that buys is dialed again at once', () async {
    replies = [hung(mayHaveCompleted: false), bought];

    final response = await request(code);

    expect(dials, hasLength(2));
    expect(dials.every((d) => d.arguments['sequence'] == code), isTrue);
    expect(response.single['lastresponse'], bought['lastresponse']);
  });

  test('a hang after the step that buys is never dialed again', () async {
    replies = [hung(mayHaveCompleted: true, steps: 6)];

    final response = await request(code);

    expect(dials, hasLength(1),
        reason: 'the bundle may have been bought: only Safaricom can tell');
    expect(response.single['timeout'], isTrue);
  });

  test('an answer without the hang details is not dialed again', () async {
    // An older native side: no mayHaveCompleted, so nothing proves it safe.
    replies = [
      {'lastresponse': '', 'timeout': true, 'cancelled': true}
    ];

    await request(code);

    expect(dials, hasLength(1));
  });

  test('redials stop after two; the hang is then returned as before', () async {
    replies = [
      hung(mayHaveCompleted: false),
      hung(mayHaveCompleted: false),
      hung(mayHaveCompleted: false),
    ];

    final response = await request(code);

    expect(dials, hasLength(1 + PhoneService.maxHangRedials));
    expect(response.single['timeout'], isTrue);
  });

  test('a request queued behind a hung one dials only after its redial',
      () async {
    replies = [hung(mayHaveCompleted: false), bought, bought];
    const other = '*180*5*2*0711111111*2*1#';
    final queue = UssdExecutionQueue();

    await Future.wait([
      queue.run(() => request(code)),
      queue.run(() => request(other)),
    ]);

    expect(dials.map((d) => d.arguments['sequence']), [code, code, other]);
  });

  test('accessibility service off fails at once, without a redial', () async {
    replies = [
      PlatformException(
        code: 'ACCESSIBILITY_OFF',
        message: "BSAT's accessibility service is off.",
      ),
    ];

    await expectLater(
        request(code),
        throwsA(isA<PlatformException>()
            .having((e) => e.code, 'code', 'ACCESSIBILITY_OFF')));
    expect(dials, hasLength(1));
  });

  group('isSafeToRedial', () {
    test('only a hang that sent nothing that buys', () {
      expect(
          PhoneService.isSafeToRedial([hung(mayHaveCompleted: false)]), isTrue);
      expect(
          PhoneService.isSafeToRedial([hung(mayHaveCompleted: true)]), isFalse);
      expect(PhoneService.isSafeToRedial([bought]), isFalse);
      expect(PhoneService.isSafeToRedial([]), isFalse);
      expect(
          PhoneService.isSafeToRedial([
            {...hung(mayHaveCompleted: false), 'offerChanged': true}
          ]),
          isFalse);
      expect(
          PhoneService.isSafeToRedial([
            {...hung(mayHaveCompleted: false), 'lastresponse': 'Some reply'}
          ]),
          isFalse);
    });
  });
}
