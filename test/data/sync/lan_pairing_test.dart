import 'dart:io';
import 'dart:math';

import 'package:dawnplayer/data/sources/playlist_source.dart'
    show SourceException;
import 'package:dawnplayer/data/sync/lan_pairing.dart';
import 'package:dawnplayer/data/sync/pairing_payload.dart';
import 'package:dawnplayer/features/settings/presentation/pair_scan_screen.dart';
import 'package:flutter_test/flutter_test.dart';

PairingPayload _payload() => const PairingPayload(
      deviceId: 'phone-1',
      deviceName: 'Test phone',
      state: {
        'accounts': [
          {'id': 'a1', 'server_url': 'http://panel.example', 'password': 'secret'},
        ],
      },
    );

const PairingIdentity _tv = (id: 'tv-1', name: 'Test TV', linkPort: 47480);

void main() {
  group('LanPairingCode', () {
    test('round-trips host octet, port slot and secret', () {
      for (final (octet, slot, secret) in [
        (0, 0, 0),
        (92, 3, 12345),
        (255, 7, (1 << LanPairingCode.secretBits) - 1),
      ]) {
        final code = LanPairingCode.encode(
            hostOctet: octet, portSlot: slot, secret: secret);
        expect(code, hasLength(LanPairingCode.length));
        expect(code.split('').every(LanPairingCode.alphabet.contains), isTrue);
        final decoded = LanPairingCode.decode(code)!;
        expect(decoded.hostOctet, octet);
        expect(decoded.portSlot, slot);
        expect(decoded.secret, secret);
      }
    });

    test('accepts lower case, spaces and dashes', () {
      final code =
          LanPairingCode.encode(hostOctet: 20, portSlot: 1, secret: 777);
      final messy =
          '${code.substring(0, 3).toLowerCase()} - ${code.substring(3)}';
      expect(LanPairingCode.decode(messy)?.hostOctet, 20);
    });

    test('rejects wrong length and characters outside the alphabet', () {
      expect(LanPairingCode.decode('ABC'), isNull);
      expect(LanPairingCode.decode('ABCDE0'), isNull); // 0 is not used
      expect(LanPairingCode.decode('ABCDEI'), isNull); // nor is I
    });
  });

  group('PairScanScreen QR', () {
    test('round-trips code, host, port and key', () {
      final uri = PairScanScreen.uriFor(
          code: 'AB3K7Q', host: '192.168.178.92', port: 47471, key: 'a+b/c=');
      final scan = PairScanScreen.parse(uri)!;
      expect(scan.code, 'AB3K7Q');
      expect(scan.host, '192.168.178.92');
      expect(scan.port, 47471);
      expect(scan.key, 'a+b/c=');
    });

    test('a bare code has no address', () {
      final scan = PairScanScreen.parse('ab3k7q')!;
      expect(scan.code, 'AB3K7Q');
      expect(scan.host, isNull);
      expect(scan.port, isNull);
    });
  });

  group('LAN pairing over loopback', () {
    late LanPairingHost host;

    setUp(() async {
      host = LanPairingHost(random: Random(1));
      await host.start(_tv, advertise: InternetAddress.loopbackIPv4);
    });

    tearDown(() => host.close());

    test('the code alone finds the TV and delivers the payload', () async {
      // The code says ".1"; this "phone" lives on 127.0.0.x.
      final client = LanPairingClient(localPrefixes: () async => ['127.0.0']);
      final tv = await client.send(code: host.code, payload: _payload());

      final (:payload, :phone) = await host.received;
      expect(payload.playlistCount, 1);
      expect((payload.state['accounts'] as List).single['password'], 'secret');
      expect(payload.sync, isNull);

      // Each knows the other, by the same key, and only the phone calls.
      expect(tv.id, 'tv-1');
      expect(tv.name, 'Test TV');
      expect(tv.host, '127.0.0.1');
      expect(tv.port, 47480);
      expect(phone.id, 'phone-1');
      expect(phone.name, 'Test phone');
      expect(phone.canCall, isFalse);
      expect(phone.key, hasLength(32));
      expect(phone.key, tv.key);
    });

    test('nothing readable crosses the network', () async {
      // A listener in between, that passes everything on and keeps a copy.
      final overheard = StringBuffer();
      final tap = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(tap.close);
      tap.listen((phone) async {
        final tv = await Socket.connect('127.0.0.1', host.port);
        phone.listen((data) {
          overheard.write(String.fromCharCodes(data));
          tv.add(data);
        }, onDone: tv.destroy, onError: (Object _) => tv.destroy());
        tv.listen((data) {
          overheard.write(String.fromCharCodes(data));
          phone.add(data);
        }, onDone: phone.destroy, onError: (Object _) => phone.destroy());
      });
      final client = LanPairingClient(localPrefixes: () async => []);
      await client.send(
          code: host.code,
          host: '127.0.0.1',
          port: tap.port,
          payload: _payload());
      expect((await host.received).payload.playlistCount, 1);
      expect(overheard.toString(), contains('dawnplayer'));
      for (final secret in ['secret', 'panel.example', host.code, 'Test phone']) {
        expect(overheard.toString(), isNot(contains(secret)));
      }
    });

    test('a scanned TV is the one that was scanned', () async {
      final client = LanPairingClient(localPrefixes: () async => []);
      await expectLater(
        client.send(
          code: host.code,
          host: '127.0.0.1',
          port: host.port,
          key: 'another key',
          payload: _payload(),
        ),
        throwsA(isA<SourceException>().having(
            (e) => e.message, 'message', contains('not the TV you scanned'))),
      );
    });

    test('a scanned address works without a matching network prefix',
        () async {
      final client = LanPairingClient(localPrefixes: () async => []);
      await client.send(
        code: host.code,
        host: '127.0.0.1',
        port: host.port,
        key: host.publicKey,
        payload: _payload(),
      );
      expect((await host.received).payload.playlistCount, 1);
    });

    test('a wrong code is rejected, and too many close the session',
        () async {
      final client = LanPairingClient(localPrefixes: () async => []);
      final decoded = LanPairingCode.decode(host.code)!;
      final wrong = LanPairingCode.encode(
        hostOctet: decoded.hostOctet,
        portSlot: decoded.portSlot,
        secret: (decoded.secret + 1) % (1 << LanPairingCode.secretBits),
      );

      // Listen before the session can fail, so the error is not unhandled.
      final outcome = host.received
          .then<Object?>((_) => null, onError: (Object e) => e);

      for (var i = 0; i < LanPairingHost.maxWrongAttempts; i++) {
        await expectLater(
          client.send(
            code: wrong,
            host: '127.0.0.1',
            port: host.port,
            payload: _payload(),
          ),
          throwsA(isA<SourceException>().having((e) => e.message, 'message',
              contains('does not match'))),
        );
      }
      expect(await outcome, isA<SourceException>());
    });

    test('keeps trying until the TV becomes reachable', () async {
      // Stands in for iOS blocking the first connection while it asks for
      // local-network permission: the first attempts fail, a later one works.
      final code = host.code;
      final port = host.port;
      await host.close();
      final late = LanPairingHost(random: Random(1));
      final client = LanPairingClient(
        localPrefixes: () async => [],
        connectTimeout: const Duration(milliseconds: 300),
        retryFor: const Duration(seconds: 10),
        retryInterval: const Duration(milliseconds: 200),
      );
      final sending = client.send(
        code: code,
        host: '127.0.0.1',
        port: port,
        payload: _payload(),
      );
      await Future<void>.delayed(const Duration(milliseconds: 800));
      await late.start(_tv, advertise: InternetAddress.loopbackIPv4);
      addTearDown(late.close);
      // Same seed, same port slot: the new host has the code the client sent.
      expect(late.code, code);
      expect(late.port, port);
      await sending;
      expect((await late.received).payload.playlistCount, 1);
    });

    test('an unreachable TV gives a readable error', () async {
      await host.close();
      final client = LanPairingClient(
        localPrefixes: () async => ['127.0.0'],
        connectTimeout: const Duration(seconds: 1),
        retryFor: Duration.zero,
      );
      await expectLater(
        client.send(code: host.code, payload: _payload()),
        throwsA(isA<SourceException>().having(
            (e) => e.message, 'message', contains('Could not reach your TV'))),
      );
    });
  });
}
