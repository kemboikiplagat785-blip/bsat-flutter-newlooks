// LAN pairing by typing the inviter's 8-digit code instead of scanning its
// QR: the joiner finds the inviter from its invitation announcements.
import 'dart:io';

import 'package:bsat/services/lan/lan_discovery.dart';
import 'package:bsat/services/lan/lan_pairing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/lan_test_support.dart';

void main() {
  sqfliteFfiInit();

  group('short code', () {
    test('typed forms are read, anything else is not', () {
      expect(PairingInvitation.parseShortCode('1234 5678'), '12345678');
      expect(PairingInvitation.parseShortCode(' 1234-5678 '), '12345678');
      expect(PairingInvitation.parseShortCode('1234567'), isNull);
      expect(PairingInvitation.parseShortCode('123456789'), isNull);
      expect(PairingInvitation.parseShortCode('ABCD-EFGH'), isNull);
    });

    test('each invitation gets its own 8 digits, and the QR carries its token',
        () {
      final host = InvitationHost();
      final first = host.create(
        host: InternetAddress('192.168.1.5'),
        port: 47321,
        ownFingerprint: 'ab' * 32,
      );
      expect(first.shortCode, matches(RegExp(r'^\d{8}$')));
      expect(first.shortCodeDisplay, matches(RegExp(r'^\d{4} \d{4}$')));
      expect(first.token,
          PairingInvitation.tokenForShortCode(first.shortCode!));
      // The QR / long code still parses to the same token.
      expect(PairingInvitation.parse(first.code).token, first.token);

      final codes = {
        for (var i = 0; i < 20; i++)
          host
              .create(
                host: InternetAddress('192.168.1.5'),
                port: 47321,
                ownFingerprint: 'ab' * 32,
              )
              .shortCode,
      };
      expect(codes.length, greaterThan(15));
    });

    test('five wrong codes lock the invitation', () {
      final host = InvitationHost();
      final invitation = host.create(
        host: InternetAddress('192.168.1.5'),
        port: 47321,
        ownFingerprint: 'ab' * 32,
      );
      final wrong = invitation.shortCode == '00000000' ? '00000001' : '00000000';
      for (var i = 0; i < maxInvitationFailures; i++) {
        host.redeem(PairingInvitation.tokenForShortCode(wrong));
      }
      expect(host.redeem(invitation.token), InvitationRejection.locked);
    });

    test('an inviting announcement says so; older ones do not', () {
      final lan = InternetAddress('192.168.1.20');
      final inviting = decodeLanAnnouncement(
          encodeLanAnnouncement('ab' * 32, 47331, inviting: true), lan);
      expect(inviting?.inviting, isTrue);
      final plain = decodeLanAnnouncement(
          encodeLanAnnouncement('ab' * 32, 47331), lan);
      expect(plain?.inviting, isFalse);
    });
  });

  group('pairing by short code', () {
    late LanTestPhone a;
    late LanTestPhone b;
    const udpA = 47921;
    const udpB = 47922;

    List<InternetAddress> loopback(List<InternetAddress> _) =>
        [InternetAddress.loopbackIPv4];

    setUp(() async {
      a = await LanTestPhone.create(
        'Phone A',
        discovery:
            LanDiscovery(port: udpA, announcePort: udpB, targets: loopback),
      );
      b = await LanTestPhone.create(
        'Phone B',
        discovery:
            LanDiscovery(port: udpB, announcePort: udpA, targets: loopback),
      );
    });

    tearDown(() async {
      await a.dispose();
      await b.dispose();
    });

    test('the joiner finds the inviter and both confirm the same code',
        () async {
      final invitation = await a.service.createInvitation(
        expectedDeviceName: b.name,
        expectedDeviceId: b.id,
      );
      await b.service.joinWithShortCode(
        invitation.shortCodeDisplay!,
        expectedDeviceName: a.name,
        expectedDeviceId: a.id,
      );
      expect(b.service.pairingError, isNull);
      await waitFor(
        () =>
            a.service.pairing?.peerAccepted == true &&
            b.service.pairing?.peerAccepted == true,
        reason: 'both identities exchanged',
      );
      expect(a.service.pairing!.sas, b.service.pairing!.sas);
      await a.service.pairing!.confirm();
      await b.service.pairing!.confirm();
      await waitFor(
        () =>
            a.service.pairing?.phase == PairingPhase.completed &&
            b.service.pairing?.phase == PairingPhase.completed,
        reason: 'pairing completed on both phones',
      );
      final aOnB = await b.peers.byFingerprint(a.service.identity!.fingerprint);
      expect(aOnB?.isTrusted, isTrue);
    });

    test('a wrong code pairs nothing', () async {
      final invitation = await a.service.createInvitation(
        expectedDeviceName: b.name,
        expectedDeviceId: b.id,
      );
      final wrong =
          invitation.shortCode == '11111111' ? '22222222' : '11111111';
      await b.service.joinWithShortCode(
        wrong,
        expectedDeviceName: a.name,
        expectedDeviceId: a.id,
      );
      expect(b.service.pairing, isNull);
      expect(b.service.pairingError, contains('does not match'));
      expect(
          await b.peers.byFingerprint(a.service.identity!.fingerprint), isNull);
    });

    test('nobody inviting: says so instead of waiting forever', () async {
      await b.service.joinWithShortCode(
        '12345678',
        expectedDeviceName: a.name,
        expectedDeviceId: a.id,
      );
      expect(b.service.pairingError, contains('No phone showing'));
    }, timeout: const Timeout(Duration(seconds: 30)));
  });
}
