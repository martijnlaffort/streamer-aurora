import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'link_crypto.dart';

/// A device this one is paired with.
@immutable
class LinkPeer {
  const LinkPeer({
    required this.id,
    required this.name,
    required this.key,
    this.host,
    this.port,
    this.lastSyncAt,
  });

  final String id;
  final String name;

  /// The secret agreed while pairing (see [LinkCrypto.agree]).
  final List<int> key;

  /// Where it answers on the home network, last we knew. Set on the side that
  /// does the asking, normally the phone; null on the side that is asked.
  final String? host;
  final int? port;

  /// The last time the two exchanged anything. UTC.
  final DateTime? lastSyncAt;

  /// Whether this device can reach out to the other, rather than only answer.
  /// The television listens and the phone calls: a phone's app is not running
  /// most of the time, and iOS would not let it listen if it were.
  bool get canCall => port != null;

  LinkPeer copyWith({String? name, String? host, int? port, DateTime? lastSyncAt}) =>
      LinkPeer(
        id: id,
        name: name ?? this.name,
        key: key,
        host: host ?? this.host,
        port: port ?? this.port,
        lastSyncAt: lastSyncAt ?? this.lastSyncAt,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'key': base64Encode(key),
        if (host != null) 'host': host,
        if (port != null) 'port': port,
        if (lastSyncAt != null)
          'last_sync': lastSyncAt!.toUtc().millisecondsSinceEpoch,
      };

  static LinkPeer? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'], name = json['name'], key = json['key'];
    if (id is! String || name is! String || key is! String) return null;
    final synced = json['last_sync'];
    return LinkPeer(
      id: id,
      name: name,
      key: base64Decode(key),
      host: json['host'] as String?,
      port: json['port'] as int?,
      lastSyncAt: synced is int
          ? DateTime.fromMillisecondsSinceEpoch(synced, isUtc: true)
          : null,
    );
  }
}

/// This device's own id and its paired devices.
abstract interface class LinkStore {
  Future<String> deviceId();
  Future<List<LinkPeer>> peers();
  Future<void> savePeer(LinkPeer peer);
  Future<void> removePeer(String id);
}

/// Kept in secure storage: a pairing's key opens the playlists' passwords.
class SecureLinkStore implements LinkStore {
  SecureLinkStore([FlutterSecureStorage? storage])
      : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  static const _kDevice = 'link_device_id';
  static const _kPeers = 'link_peers';

  /// Writes go one after another. Two at once would each write back the list
  /// as it was before the other.
  Future<void> _tail = Future<void>.value();

  Future<T> _exclusive<T>(Future<T> Function() job) {
    final run = _tail.then((_) => job());
    _tail = run.then<void>((_) {}, onError: (Object _) {});
    return run;
  }

  @override
  Future<String> deviceId() => _exclusive(() async {
        final existing = await _storage.read(key: _kDevice);
        if (existing != null && existing.isNotEmpty) return existing;
        final id = LinkCrypto.randomId();
        await _storage.write(key: _kDevice, value: id);
        return id;
      });

  Future<List<LinkPeer>> _read() async {
    final raw = await _storage.read(key: _kPeers);
    if (raw == null) return [];
    try {
      final list = jsonDecode(raw);
      if (list is! List) return [];
      return [for (final entry in list) ?LinkPeer.fromJson(entry)];
    } on FormatException {
      return []; // Unreadable: pairing again is the way out, not a crash.
    }
  }

  Future<void> _write(List<LinkPeer> peers) => _storage.write(
      key: _kPeers, value: jsonEncode([for (final p in peers) p.toJson()]));

  @override
  Future<List<LinkPeer>> peers() => _exclusive(_read);

  @override
  Future<void> savePeer(LinkPeer peer) => _exclusive(() async {
        final peers = await _read();
        final at = peers.indexWhere((p) => p.id == peer.id);
        at < 0 ? peers.add(peer) : peers[at] = peer;
        await _write(peers);
      });

  @override
  Future<void> removePeer(String id) => _exclusive(() async {
        await _write([
          for (final p in await _read())
            if (p.id != id) p,
        ]);
      });
}
