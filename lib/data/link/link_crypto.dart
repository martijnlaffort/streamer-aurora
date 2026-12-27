import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// The cryptography between paired devices.
///
/// Everything a phone and a television exchange crosses the home network, where
/// any other device can listen, and it includes the playlists' passwords. So
/// pairing agrees on a secret without ever sending it (X25519), and every
/// message after that is encrypted and authenticated with it
/// (ChaCha20-Poly1305). All from `package:cryptography`; nothing here is a
/// scheme of our own beyond which values go in.
abstract final class LinkCrypto {
  static final _exchange = X25519();
  static final _cipher = Chacha20.poly1305Aead();
  static const _nonceLength = 12;
  static const _macLength = 16;

  static Future<SimpleKeyPair> newKeyPair() => _exchange.newKeyPair();

  static Future<String> publicKeyOf(SimpleKeyPair pair) async =>
      base64Encode((await pair.extractPublicKey()).bytes);

  /// The keys both sides derive from their own private and the other's public
  /// key: one for the pairing message, one for everything after.
  ///
  /// The code shown on the television goes into both. A phone that was given
  /// the wrong code derives different keys, so the television can tell from the
  /// first message, and someone who only listened to the exchange has neither
  /// private key and derives nothing.
  static Future<({List<int> pairing, List<int> link})> agree({
    required SimpleKeyPair own,
    required String otherPublicKey,
    required String code,
  }) async {
    final bytes = base64Decode(otherPublicKey);
    if (bytes.length != 32) {
      throw const FormatException('not an X25519 public key');
    }
    final shared = await _exchange.sharedSecretKey(
      keyPair: own,
      remotePublicKey: SimplePublicKey(bytes, type: KeyPairType.x25519),
    );
    Future<List<int>> derive(String purpose) async {
      final key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
        secretKey: shared,
        nonce: utf8.encode(code),
        info: utf8.encode('dawnplayer $purpose v1'),
      );
      return key.extractBytes();
    }

    return (pairing: await derive('pairing'), link: await derive('link'));
  }

  /// Encrypts [message] as JSON. [context] is not secret and not sent; opening
  /// needs the same one, which is what keeps a recorded message from being
  /// replayed as something else (an answer as a request, say).
  static Future<String> seal(Object? message, List<int> key, String context) =>
      _seal(utf8.encode(jsonEncode(message)), key, context);

  /// [seal] for something large that is kept rather than sent once: a watch
  /// history is mostly the same few words, and packs to a fraction.
  static Future<String> sealPacked(
          Object? message, List<int> key, String context) =>
      _seal(gzip.encode(utf8.encode(jsonEncode(message))), key, context);

  static Future<String> _seal(
      List<int> bytes, List<int> key, String context) async {
    final box = await _cipher.encrypt(
      bytes,
      secretKey: SecretKey(key),
      aad: utf8.encode(context),
    );
    return base64Encode(box.concatenation());
  }

  /// The reverse of [seal]; null when the message was not made with this key
  /// and context, or was altered.
  static Future<Object?> open(
      String sealed, List<int> key, String context) async {
    final clear = await _open(sealed, key, context);
    try {
      return clear == null ? null : jsonDecode(utf8.decode(clear));
    } on FormatException {
      return null;
    }
  }

  /// The reverse of [sealPacked].
  static Future<Object?> openPacked(
      String sealed, List<int> key, String context) async {
    final packed = await _open(sealed, key, context);
    try {
      return packed == null
          ? null
          : jsonDecode(utf8.decode(gzip.decode(packed)));
    } on FormatException {
      return null;
    }
  }

  static Future<List<int>?> _open(
      String sealed, List<int> key, String context) async {
    try {
      final box = SecretBox.fromConcatenation(
        base64Decode(sealed),
        nonceLength: _nonceLength,
        macLength: _macLength,
      );
      return await _cipher.decrypt(
        box,
        secretKey: SecretKey(key),
        aad: utf8.encode(context),
      );
    } on SecretBoxAuthenticationError {
      return null;
    } on FormatException {
      return null;
    } on ArgumentError {
      return null; // Shorter than a nonce and a checksum.
    }
  }

  /// A random identifier, for devices and for single messages.
  static String randomId([int bytes = 12]) {
    final random = Random.secure();
    return base64UrlEncode(Uint8List.fromList(
        [for (var i = 0; i < bytes; i++) random.nextInt(256)]));
  }
}
