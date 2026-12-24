import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data' show BytesBuilder;

import 'package:cryptography/cryptography.dart' show SimpleKeyPair;

import '../sources/playlist_source.dart' show SourceException;
import '../link/link_crypto.dart';
import '../link/link_store.dart' show LinkPeer;
import 'pairing_payload.dart';

/// Pairing over the home network, with no server in between.
///
/// The device being set up (normally the TV) opens a small HTTP listener on
/// the local network and shows a six-character code plus a QR. The phone sends
/// its [PairingPayload] straight to that listener, encrypted, and the two keep
/// the key they agreed on for everything after (see LinkService): pairing is
/// done once, and they stay in sync from then on. Nothing leaves the house,
/// nothing has to be configured first, and no server of ours is in the data
/// path — which is what the privacy policy promises, and what the earlier
/// server-relayed pairing could only offer to people running their own sync
/// server.
///
/// The code is not just a password: it also says where the TV is. It packs
/// the last octet of the TV's IPv4 address and which of [portSlots] ports it
/// listens on, so a phone on the same /24 network (nearly every home router)
/// can find the TV from the code alone. The QR carries the full address, so a
/// scan also works on networks the code cannot describe.
abstract final class LanPairingCode {
  /// Crockford-style: no 0/O or 1/I, since this is read across a room.
  static const alphabet = '23456789ABCDEFGHJKLMNPQRSTUVWXYZ';
  static const length = 6;

  /// The TV listens on the first free port from [basePort].
  static const basePort = 47470;
  static const portSlots = 8;

  /// 6 characters × 5 bits = 30 bits: 8 for the host octet, 3 for the port
  /// slot, 19 random. With [LanPairingHost.maxWrongAttempts] guesses before the
  /// TV closes the session, a guess succeeds about 1 time in 100,000.
  static const secretBits = 19;
  static const _secretMask = (1 << secretBits) - 1;

  static String encode({
    required int hostOctet,
    required int portSlot,
    required int secret,
  }) {
    if (hostOctet < 0 || hostOctet > 255) {
      throw ArgumentError.value(hostOctet, 'hostOctet');
    }
    if (portSlot < 0 || portSlot >= portSlots) {
      throw ArgumentError.value(portSlot, 'portSlot');
    }
    var value = (hostOctet << 22) | (portSlot << secretBits) |
        (secret & _secretMask);
    final chars = List<String>.filled(length, '');
    for (var i = length - 1; i >= 0; i--) {
      chars[i] = alphabet[value & 31];
      value >>= 5;
    }
    return chars.join();
  }

  /// Upper-cases and drops spaces and dashes, so "ab3 k7q" matches "AB3K7Q".
  static String normalize(String raw) =>
      raw.trim().toUpperCase().replaceAll(RegExp(r'[\s-]'), '');

  static ({int hostOctet, int portSlot, int secret})? decode(String raw) {
    final code = normalize(raw);
    if (code.length != length) return null;
    var value = 0;
    for (final ch in code.split('')) {
      final index = alphabet.indexOf(ch);
      if (index < 0) return null;
      value = (value << 5) | index;
    }
    return (
      hostOctet: (value >> 22) & 0xFF,
      portSlot: (value >> secretBits) & (portSlots - 1),
      secret: value & _secretMask,
    );
  }
}

/// This device's usable IPv4 addresses, best first.
///
/// Private (RFC 1918) addresses only. Ranked so the home network comes before
/// a VPN tunnel: a phone running a VPN still has its Wi-Fi address, and that
/// is the one the TV shares.
Future<List<InternetAddress>> localNetworkAddresses() async {
  final List<NetworkInterface> interfaces;
  try {
    interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
      includeLinkLocal: false,
    );
  } on Object {
    return const [];
  }
  final scored = <(int, InternetAddress)>[];
  for (final iface in interfaces) {
    final name = iface.name.toLowerCase();
    for (final address in iface.addresses) {
      if (!isPrivateIPv4(address)) continue;
      var score = 0;
      if (RegExp(r'wlan|wifi|wi-fi|^en\d|^eth').hasMatch(name)) score += 2;
      if (RegExp(r'tun|tap|ppp|wg|nord|vpn|ipsec|rmnet|pdp').hasMatch(name)) {
        score -= 3;
      }
      if (address.rawAddress[0] == 192) score += 1;
      scored.add((score, address));
    }
  }
  scored.sort((a, b) => b.$1.compareTo(a.$1));
  return [for (final (_, address) in scored) address];
}

bool isPrivateIPv4(InternetAddress address) {
  if (address.type != InternetAddressType.IPv4) return false;
  final b = address.rawAddress;
  return b[0] == 10 ||
      (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
      (b[0] == 192 && b[1] == 168);
}

const _pairPath = '/dawnplayer/pair';
const _maxBodyBytes = 16 * 1024 * 1024;

/// Version 1 sent the setup unencrypted, once, and was never released.
const _pairVersion = 2;

const _askContext = 'dawnplayer pairing|ask';
const _answerContext = 'dawnplayer pairing|answer';

/// How the device being set up introduces itself to the phone.
typedef PairingIdentity = ({
  /// This device's id and name; see LinkStore.
  String id,
  String name,

  /// Where it will answer the phone from now on; see LinkService.
  int linkPort,
});

/// What the receiving side ends up with: the phone's setup, and the phone.
typedef PairingResult = ({PairingPayload payload, LinkPeer phone});

/// The receiving side: listens on the local network for one payload.
class LanPairingHost {
  LanPairingHost({Random? random}) : _random = random ?? Random.secure();

  /// Wrong codes accepted before the session closes, so the 19-bit secret
  /// cannot be guessed by trying them all.
  static const maxWrongAttempts = 5;

  final Random _random;
  final _received = Completer<PairingResult>();
  HttpServer? _server;
  int _wrongAttempts = 0;
  late final SimpleKeyPair _keys;
  late final PairingIdentity _identity;

  late final String code;
  late final InternetAddress address;
  late final int port;

  /// This session's public key. In the QR, so that a phone that scans it can
  /// tell it is talking to the screen in front of it.
  late final String publicKey;

  /// Completes with the phone's setup, or with a [SourceException] when too
  /// many wrong codes were tried.
  Future<PairingResult> get received => _received.future;

  /// Opens the listener. [advertise] overrides the address the code describes
  /// (tests use loopback); normally it is this device's home-network address.
  Future<void> start(PairingIdentity identity,
      {InternetAddress? advertise}) async {
    final InternetAddress target;
    if (advertise != null) {
      target = advertise;
    } else {
      final candidates = await localNetworkAddresses();
      if (candidates.isEmpty) {
        throw const SourceException(
            'This device is not connected to a network. Connect it to your '
            'home Wi-Fi and try again.');
      }
      target = candidates.first;
    }
    _identity = identity;
    _keys = await LinkCrypto.newKeyPair();
    publicKey = await LinkCrypto.publicKeyOf(_keys);

    HttpServer? server;
    var slot = 0;
    for (; slot < LanPairingCode.portSlots; slot++) {
      try {
        server = await HttpServer.bind(
            InternetAddress.anyIPv4, LanPairingCode.basePort + slot);
        break;
      } on SocketException {
        continue;
      }
    }
    if (server == null) {
      throw const SourceException(
          'Could not open pairing on this device. Restart the app and try '
          'again.');
    }

    _server = server;
    address = target;
    port = server.port;
    code = LanPairingCode.encode(
      hostOctet: target.rawAddress[3],
      portSlot: slot,
      secret: _random.nextInt(1 << LanPairingCode.secretBits),
    );
    server.listen(_handle, onError: (Object _) {});
  }

  Future<void> close() async {
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    response.headers.contentType = ContentType.json;
    try {
      if (request.uri.path != _pairPath) {
        return _reply(response, HttpStatus.notFound, 'Not found');
      }
      if (request.method == 'GET') {
        // Lets a phone confirm it found a Dawn Player and not something else
        // that happens to listen on this port, and start the key exchange.
        response.statusCode = HttpStatus.ok;
        response.write(jsonEncode(
            {'app': 'dawnplayer', 'v': _pairVersion, 'key': publicKey}));
        return;
      }
      if (request.method != 'POST') {
        return _reply(response, HttpStatus.methodNotAllowed, 'Use POST');
      }
      if (_received.isCompleted) {
        return _reply(response, HttpStatus.gone,
            'Pairing on the TV has already finished.');
      }

      final bytes = BytesBuilder(copy: false);
      await for (final chunk in request) {
        bytes.add(chunk);
        if (bytes.length > _maxBodyBytes) {
          return _reply(
              response, HttpStatus.requestEntityTooLarge, 'Too large');
        }
      }
      final body = jsonDecode(utf8.decode(bytes.takeBytes()));
      if (body is! Map) {
        return _reply(response, HttpStatus.badRequest, 'Bad request');
      }
      final phoneKey = body['key'], box = body['box'];
      if (phoneKey is! String || box is! String) {
        return _reply(response, HttpStatus.forbidden,
            'Update Dawn Player on your phone, then pair again.');
      }

      // The code went into the keys, so a message that opens proves the phone
      // was given the right one. The code itself is never sent.
      final keys = await LinkCrypto.agree(
          own: _keys, otherPublicKey: phoneKey, code: code);
      final message = await LinkCrypto.open(box, keys.pairing, _askContext);
      if (message is! Map<String, dynamic>) {
        _wrongAttempts++;
        await _reply(response, HttpStatus.forbidden,
            'That code does not match the one on your TV.');
        if (_wrongAttempts >= maxWrongAttempts && !_received.isCompleted) {
          _received.completeError(const SourceException(
              'Too many wrong codes were tried. Start pairing again.'));
        }
        return;
      }
      final payload = PairingPayload.fromJson(message);
      if (payload == null) {
        return _reply(response, HttpStatus.badRequest, 'Missing payload');
      }

      // Answer first, so the phone sees success before this side tears the
      // listener down.
      response.statusCode = HttpStatus.ok;
      response.write(jsonEncode({
        'box': await LinkCrypto.seal({
          'id': _identity.id,
          'name': _identity.name,
          'port': _identity.linkPort,
        }, keys.pairing, _answerContext),
      }));
      await response.close();
      if (!_received.isCompleted) {
        _received.complete((
          payload: payload,
          phone: LinkPeer(
              id: payload.deviceId, name: payload.deviceName, key: keys.link),
        ));
      }
      return;
    } on FormatException {
      return _reply(response, HttpStatus.badRequest, 'Bad request');
    } on Object {
      return _reply(response, HttpStatus.internalServerError, 'Failed');
    } finally {
      try {
        await response.close();
      } on Object {
        // Already closed above, or the phone hung up.
      }
    }
  }

  Future<void> _reply(HttpResponse response, int status, String message) async {
    response.statusCode = status;
    response.write(jsonEncode({'message': message}));
  }
}

/// The sending side: delivers a payload to a TV on the same network.
class LanPairingClient {
  LanPairingClient({
    Future<List<String>> Function()? localPrefixes,
    this.connectTimeout = const Duration(seconds: 4),
    this.retryFor = const Duration(seconds: 15),
    this.retryInterval = const Duration(seconds: 2),
  }) : _localPrefixes = localPrefixes ?? _defaultPrefixes;

  final Future<List<String>> Function() _localPrefixes;
  final Duration connectTimeout;

  /// How long to keep trying while the TV cannot be reached.
  ///
  /// iOS blocks the very first local-network connection while it asks the
  /// user for permission, and does not retry it once they tap Allow. Without
  /// this, the first pairing attempt on an iPhone always failed, even after
  /// allowing. Retrying for a few seconds lets the attempt that follows the
  /// tap go through, so the user sees one success instead of an error.
  final Duration retryFor;
  final Duration retryInterval;

  /// Makes iOS ask for local-network access now, rather than on the first
  /// pairing attempt.
  ///
  /// iOS shows its prompt the first time an app connects to anything on the
  /// local network. Calling this when the pairing screen opens means the user
  /// has usually answered it before they scan the TV's code. Harmless where
  /// no prompt exists: the connection attempts just fail quietly.
  static Future<void> primeLocalNetworkAccess() async {
    try {
      final addresses = await localNetworkAddresses();
      await Future.wait([
        for (final a in addresses.take(2))
          Socket.connect(
            '${a.address.substring(0, a.address.lastIndexOf('.'))}.1',
            LanPairingCode.basePort,
            timeout: const Duration(seconds: 1),
          ).then((socket) => socket.destroy(), onError: (Object _) {}),
      ]);
    } on Object {
      // Nothing to do: this only exists to trigger the system prompt.
    }
  }

  static Future<List<String>> _defaultPrefixes() async {
    final addresses = await localNetworkAddresses();
    return {
      for (final a in addresses)
        a.address.substring(0, a.address.lastIndexOf('.')),
    }.toList();
  }

  /// Sends [payload] to the TV showing [code], and returns the TV: what this
  /// phone needs to reach it from now on.
  ///
  /// [host], [port] and [key] come from a scanned QR; without them the TV is
  /// found from the code and this device's own network prefix.
  Future<LinkPeer> send({
    required String code,
    required PairingPayload payload,
    String? host,
    int? port,
    String? key,
  }) async {
    final normalized = LanPairingCode.normalize(code);
    final targets = <(String, int)>[];
    if (host != null && host.isNotEmpty && port != null) {
      targets.add((host, port));
    }
    final decoded = LanPairingCode.decode(normalized);
    if (decoded == null && targets.isEmpty) {
      throw const SourceException(
          'That code does not look right. Check the code on your TV.');
    }
    if (decoded != null) {
      final targetPort = LanPairingCode.basePort + decoded.portSlot;
      for (final prefix in await _localPrefixes()) {
        final candidate = ('$prefix.${decoded.hostOctet}', targetPort);
        if (!targets.contains(candidate)) targets.add(candidate);
      }
    }
    if (targets.isEmpty) {
      throw const SourceException(
          'This phone is not connected to Wi-Fi. Connect it to the same '
          'network as your TV and try again.');
    }

    final deadline = DateTime.now().add(retryFor);
    while (true) {
      for (final (targetHost, targetPort) in targets) {
        final result =
            await _pair(targetHost, targetPort, normalized, payload, key);
        switch (result) {
          case _Sent(:final tv):
            return tv;
          case _Rejected(:final message):
            // We reached a TV and it said no; another address will not help.
            throw SourceException(message);
          case _Unreachable():
            continue;
        }
      }
      if (!DateTime.now().isBefore(deadline)) break;
      await Future<void>.delayed(retryInterval);
    }
    throw const SourceException(
        'Could not reach your TV. Check that it still shows the pairing code '
        'and that both devices are on the same Wi-Fi. If your phone asked '
        'about finding devices on your local network, allow it and try '
        'again.');
  }

  Future<_PostResult> _pair(String host, int port, String code,
      PairingPayload payload, String? scannedKey) async {
    final client = HttpClient()..connectionTimeout = connectTimeout;
    Future<(int, Map<String, dynamic>)> call(String method,
        [Object? body]) async {
      final request = await client.openUrl(
          method, Uri(scheme: 'http', host: host, port: port, path: _pairPath));
      if (body != null) {
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(body));
      }
      final response =
          await request.close().timeout(const Duration(seconds: 15));
      final json = jsonDecode(await utf8.decodeStream(response));
      return (
        response.statusCode,
        json is Map<String, dynamic> ? json : const <String, dynamic>{},
      );
    }

    try {
      final (_, hello) = await call('GET');
      if (hello['app'] != 'dawnplayer') return const _Unreachable();
      final tvKey = hello['key'];
      if (tvKey is! String) {
        return const _Rejected(
            'Update Dawn Player on your TV, then pair again.');
      }
      // The code on its own cannot rule out another device pretending to be
      // the TV; the key in the QR can.
      if (scannedKey != null && scannedKey != tvKey) {
        return const _Rejected(
            'That is not the TV you scanned. Start pairing again on your TV '
            'and scan the new code.');
      }
      final own = await LinkCrypto.newKeyPair();
      final keys = await LinkCrypto.agree(
          own: own, otherPublicKey: tvKey, code: code);
      final (status, reply) = await call('POST', {
        'v': _pairVersion,
        'key': await LinkCrypto.publicKeyOf(own),
        'box':
            await LinkCrypto.seal(payload.toJson(), keys.pairing, _askContext),
      });
      final message = reply['message'] as String?;
      switch (status) {
        case HttpStatus.ok:
          final box = reply['box'];
          final tv = box is String
              ? await LinkCrypto.open(box, keys.pairing, _answerContext)
              : null;
          if (tv is! Map ||
              tv['id'] is! String ||
              tv['port'] is! int) {
            return const _Unreachable();
          }
          return _Sent(LinkPeer(
            id: tv['id'] as String,
            name: tv['name'] as String? ?? 'TV',
            key: keys.link,
            host: host,
            port: tv['port'] as int,
          ));
        case HttpStatus.forbidden:
          return _Rejected(
              message ?? 'That code does not match the one on your TV.');
        case HttpStatus.gone:
          return _Rejected(message ??
              'Pairing on the TV has closed. Start again on your TV.');
        default:
          // Something else answered on this address and port.
          return const _Unreachable();
      }
    } on Object {
      return const _Unreachable();
    } finally {
      client.close(force: true);
    }
  }
}

sealed class _PostResult {
  const _PostResult();
}

class _Sent extends _PostResult {
  const _Sent(this.tv);
  final LinkPeer tv;
}

class _Rejected extends _PostResult {
  const _Rejected(this.message);
  final String message;
}

class _Unreachable extends _PostResult {
  const _Unreachable();
}
