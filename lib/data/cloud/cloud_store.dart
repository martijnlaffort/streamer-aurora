import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Where one set of paired devices leaves things for each other.
///
/// The devices make up both values. The server gets the [id] and a token made
/// from the [secret]; the key that opens the contents is made from the secret
/// as well, and stays on the devices. One cannot be worked out from the other,
/// so whoever holds the database, us included, cannot read any of it.
@immutable
class CloudVault {
  const CloudVault({required this.id, required this.secret});

  factory CloudVault.create() {
    final random = Random.secure();
    List<int> bytes(int count) =>
        [for (var i = 0; i < count; i++) random.nextInt(256)];
    return CloudVault(id: _hex(bytes(16)), secret: bytes(32));
  }

  final String id;
  final List<int> secret;

  Future<String> token() async => _hex(await _derive('token'));

  Future<List<int>> contentsKey() => _derive('contents');

  Future<List<int>> _derive(String purpose) async =>
      (await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
        secretKey: SecretKey(secret),
        nonce: utf8.encode(id),
        info: utf8.encode('dawnplayer cloud $purpose v1'),
      ))
          .extractBytes();

  static String _hex(List<int> bytes) =>
      [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')].join();

  Map<String, dynamic> toJson() => {'id': id, 'secret': base64Encode(secret)};

  static CloudVault? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'], secret = json['secret'];
    if (id is! String || secret is! String) return null;
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) return null;
    try {
      final bytes = base64Decode(secret);
      return bytes.length == 32 ? CloudVault(id: id, secret: bytes) : null;
    } on FormatException {
      return null;
    }
  }
}

/// What this device knows about syncing through the server.
///
/// Paired devices tell each other whenever they meet on the home network, and
/// the state that was [changed] last is the one they both keep.
@immutable
class CloudState {
  const CloudState({
    this.vault,
    this.changed = 0,
    this.declined = false,
    this.closed = false,
    this.lastSyncAt,
  });

  /// Null while there is nothing to sync with.
  final CloudVault? vault;

  /// When [vault] or [declined] was last decided on. UTC, in milliseconds.
  final int changed;

  /// Someone turned this off. Holds for all the paired devices.
  final bool declined;

  /// The server said another device ended this vault. Whether that was to turn
  /// it off or to move to a new one, that device will tell; until then this
  /// one does not start a vault of its own. Only about this device.
  final bool closed;

  /// UTC. Only about this device.
  final DateTime? lastSyncAt;

  CloudState syncedAt(DateTime at) => CloudState(
      vault: vault, changed: changed, declined: declined, lastSyncAt: at);

  /// What the other device needs to know.
  Map<String, dynamic> toShare() => {
        'changed': changed,
        if (declined) 'declined': true,
        if (vault != null) 'vault': vault!.toJson(),
      };

  Map<String, dynamic> toJson() => {
        ...toShare(),
        if (closed) 'closed': true,
        if (lastSyncAt != null)
          'last_sync': lastSyncAt!.toUtc().millisecondsSinceEpoch,
      };

  static CloudState? fromJson(Object? json) {
    if (json is! Map) return null;
    final changed = json['changed'], synced = json['last_sync'];
    return CloudState(
      vault: CloudVault.fromJson(json['vault']),
      changed: changed is int ? changed : 0,
      declined: json['declined'] == true,
      closed: json['closed'] == true,
      lastSyncAt: synced is int
          ? DateTime.fromMillisecondsSinceEpoch(synced, isUtc: true)
          : null,
    );
  }
}

abstract interface class CloudStore {
  Future<CloudState> read();
  Future<void> write(CloudState state);
}

/// Kept in secure storage: the secret opens the playlists' passwords.
class SecureCloudStore implements CloudStore {
  SecureCloudStore([FlutterSecureStorage? storage])
      : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  static const _key = 'cloud_state';

  @override
  Future<CloudState> read() async {
    final raw = await _storage.read(key: _key);
    if (raw == null) return const CloudState();
    try {
      return CloudState.fromJson(jsonDecode(raw)) ?? const CloudState();
    } on FormatException {
      return const CloudState();
    }
  }

  @override
  Future<void> write(CloudState state) =>
      _storage.write(key: _key, value: jsonEncode(state.toJson()));
}
