import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';

import '../../features/player/player_request.dart';
import '../cloud/cloud_sync.dart';
import '../sources/playlist_source.dart' show SourceException;
import '../sync/lan_pairing.dart' show localNetworkAddresses;
import '../sync/sync_service.dart' show SyncResult;
import 'link_crypto.dart';
import 'link_store.dart';
import 'play_request.dart';
import 'remote_playback.dart';
import 'shared_state.dart';

const _linkPath = '/dawnplayer/link';
const _maxBody = 16 * 1024 * 1024;

/// The ports a television answers on. The first free one is used; pairing has
/// its own (see LanPairingCode.basePort).
const _basePort = 47480;
const _portSlots = 8;

/// Why a paired device could not be asked something.
enum LinkFailure {
  /// Not on this network, or Dawn Player is not open there.
  unreachable,

  /// It no longer knows this device: the pairing was removed over there.
  unpaired,

  /// It answered, but could not do what was asked.
  refused,
}

class LinkException implements Exception {
  const LinkException(this.failure, [this.message]);

  final LinkFailure failure;
  final String? message;

  @override
  String toString() => switch (failure) {
        LinkFailure.unreachable =>
          'Can’t reach the TV. Open Dawn Player on it, and check that both '
              'devices are on the same Wi-Fi.',
        LinkFailure.unpaired =>
          'The TV is no longer paired with this device. Pair them again in '
              'Settings → Devices & sync.',
        LinkFailure.refused => message ?? 'The TV could not do that.',
      };
}

/// The connection between paired devices, straight over the home network.
///
/// The device that showed the pairing code (the television) listens; the one
/// that sent its setup (the phone) calls. Every call is one encrypted request
/// and one encrypted answer (see [LinkCrypto]), so there is no connection to
/// keep alive or to lose, and nothing works without having been paired.
///
/// Only while Dawn Player is running on both, on the same network. For the rest
/// of the time there is [CloudSync], whose secret the two tell each other here.
class LinkService {
  LinkService({
    required this._store,
    required this._state,
    required this._playback,
    this.onPlay,
    this._cloud,
    DateTime Function()? clock,
    Future<List<String>> Function()? localPrefixes,
    this.connectTimeout = const Duration(milliseconds: 1500),
    this.answerTimeout = const Duration(seconds: 25),
  })  : _clock = clock ?? (() => DateTime.now().toUtc()),
        _localPrefixes = localPrefixes ?? _networkPrefixes;

  final LinkStore _store;
  final SharedState _state;
  final RemotePlayback _playback;
  final CloudSync? _cloud;

  /// Opens the player with what a phone sent. Null on a device that cannot.
  Future<void> Function(PlayerRequest request)? onPlay;

  final DateTime Function() _clock;
  final Future<List<String>> Function() _localPrefixes;
  final Duration connectTimeout;
  final Duration answerTimeout;

  final _changes = StreamController<SyncResult>.broadcast();

  /// What a paired device changed here, whenever one did.
  Stream<SyncResult> get changes => _changes.stream;

  /// For what arrived with the pairing itself, which does not come through
  /// this service's own server.
  void announce(SyncResult change) => _changes.add(change);

  final _peersChanged = StreamController<void>.broadcast();

  /// Fires when a device was paired, removed or synced with.
  Stream<void> get peersChanged => _peersChanged.stream;

  Future<List<LinkPeer>> peers() => _store.peers();

  Future<String> deviceId() => _store.deviceId();

  Future<void> addPeer(LinkPeer peer) async {
    await _store.savePeer(peer);
    _peersChanged.add(null);
  }

  /// Ends a pairing. The other device can then no longer reach this one, nor
  /// what the remaining devices leave on the server.
  Future<void> removePeer(String id) async {
    await _store.removePeer(id);
    _peersChanged.add(null);
    await _cloud?.forget(others: (await _store.peers()).isNotEmpty);
  }

  Future<void> dispose() async {
    await stopListening();
    await _changes.close();
    await _peersChanged.close();
  }

  // --- Answering (the television) --------------------------------------------

  HttpServer? _server;
  Future<int>? _opening;

  /// The port this device answers on, or null while it is not listening.
  int? get port => _server?.port;

  /// Starts answering paired devices, and returns the port. Does nothing when
  /// it already is.
  Future<int> listen() {
    final server = _server;
    if (server != null) return Future.value(server.port);
    return _opening ??= _open().whenComplete(() {
      _opening = null;
    });
  }

  Future<int> _open() async {
    for (var slot = 0; slot < _portSlots; slot++) {
      try {
        final server =
            await HttpServer.bind(InternetAddress.anyIPv4, _basePort + slot);
        _server = server;
        server.listen(_handle, onError: (Object _) {});
        return server.port;
      } on SocketException {
        continue;
      }
    }
    throw const SourceException(
        'Could not open the connection for paired devices. Restart the app '
        'and try again.');
  }

  Future<void> stopListening() async {
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }

  /// Listens if any device was paired that will call this one. For launch.
  Future<void> resume() async {
    final peers = await _store.peers();
    if (peers.any((p) => !p.canCall)) await listen();
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    response.headers.contentType = ContentType.json;
    try {
      if (request.uri.path != _linkPath) {
        response.statusCode = HttpStatus.notFound;
        return;
      }
      if (request.method == 'GET') {
        // For a phone looking for the television it knows after the router
        // handed out a new address. The id means nothing to anyone else.
        response.write(
            jsonEncode({'app': 'dawnplayer', 'id': await _store.deviceId()}));
        return;
      }
      final body = jsonDecode(await _readBody(request));
      final from = body is Map ? body['from'] : null;
      final box = body is Map ? body['box'] : null;
      final peer = (await _store.peers()).where((p) => p.id == from).firstOrNull;
      if (peer == null || box is! String) {
        response.statusCode = HttpStatus.forbidden;
        response.write(jsonEncode({'unknown': true}));
        return;
      }
      final message = await LinkCrypto.open(
          box, peer.key, _context(peer.id, await _store.deviceId(), 'ask'));
      if (message is! Map<String, dynamic> || !_isFresh(message)) {
        response.statusCode = HttpStatus.forbidden;
        response.write(jsonEncode({'unknown': true}));
        return;
      }
      Map<String, dynamic> answer;
      try {
        answer = {'ok': true, ...await _answer(peer, message)};
      } on Object catch (e) {
        debugPrint('[dawn] link: ${message['do']} failed: $e');
        answer = {
          'ok': false,
          'message': e is SourceException ? e.message : null,
        };
      }
      // Tied to the question, so an old answer cannot be passed off as new.
      response.write(jsonEncode({
        'box': await LinkCrypto.seal(
            answer,
            peer.key,
            _context(await _store.deviceId(), peer.id,
                'answer ${message['id']}')),
      }));
    } on FormatException {
      response.statusCode = HttpStatus.badRequest;
    } on Object catch (e) {
      debugPrint('[dawn] link request failed: $e');
      response.statusCode = HttpStatus.internalServerError;
    } finally {
      try {
        await response.close();
      } on Object {
        // The other side hung up.
      }
    }
  }

  static Future<String> _readBody(HttpRequest request) async {
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in request) {
      bytes.add(chunk);
      if (bytes.length > _maxBody) throw const FormatException('too large');
    }
    return utf8.decode(bytes.takeBytes());
  }

  static String _context(String from, String to, String kind) =>
      'dawnplayer link|$from|$to|$kind';

  /// Message ids already answered. A recorded "play" must not start the film
  /// again when someone sends it a second time.
  final _answered = <String>{};

  bool _isFresh(Map<String, dynamic> message) {
    final id = message['id'];
    if (id is! String || !_answered.add(id)) return false;
    if (_answered.length > 2000) {
      _answered.remove(_answered.first);
    }
    return true;
  }

  Future<Map<String, dynamic>> _answer(
      LinkPeer peer, Map<String, dynamic> message) async {
    switch (message['do']) {
      case 'compare':
        await _cloud?.adopt(message['cloud']);
        return {
          'now': _clock().millisecondsSinceEpoch,
          'digest': SharedState.digest(await _state.collect()),
          'cloud': ?await _cloud?.share(),
        };
      case 'sync':
        final incoming = (message['state'] as Map).cast<String, dynamic>();
        final result = await _state.merge(incoming,
            clockDifference: _differenceTo(message['now']));
        if (result.changedLocally) _changes.add(result);
        await addPeer(peer.copyWith(lastSyncAt: _clock()));
        return {
          'now': _clock().millisecondsSinceEpoch,
          // The merged state, so the phone gets what was newer here.
          'state': await _state.collect(only: incoming.keys.toSet()),
        };
      case 'play':
        final play = onPlay;
        final request = playerRequestFromJson(message['request']);
        if (play == null || request == null) {
          throw const SourceException('This device can’t play that.');
        }
        await play(request);
        return const {};
      case 'status':
        return {'playback': _playback.status()?.toJson()};
      case 'control':
        final handled = await _playback.control(
            message['command'] as String? ?? '',
            position: message['position'] as int?);
        if (!handled) throw const SourceException('Nothing is playing.');
        return const {};
      default:
        throw const SourceException(
            'Update Dawn Player on this device to do that.');
    }
  }

  Duration _differenceTo(Object? theirNow) => theirNow is int
      ? Duration(milliseconds: _clock().millisecondsSinceEpoch - theirNow)
      : Duration.zero;

  // --- Asking (the phone) ----------------------------------------------------

  /// Brings this device and every paired one it can reach up to date with each
  /// other. Returns what changed here; a device that is off is not an error.
  Future<SyncResult> syncAll() async {
    var total = const SyncResult();
    for (final peer in await _store.peers()) {
      if (!peer.canCall) continue;
      try {
        total = total.combine(await syncWith(peer));
      } on LinkException catch (e) {
        if (e.failure == LinkFailure.unpaired) await removePeer(peer.id);
      }
    }
    return total;
  }

  Future<SyncResult> syncWith(LinkPeer peer) async {
    final compared = await ask(peer, {
      'do': 'compare',
      'cloud': ?await _cloud?.share(),
    });
    await _cloud?.adopt(compared['cloud']);
    final theirs = (compared['digest'] as Map?) ?? const {};
    final state = await _state.collect();
    final ours = SharedState.digest(state);
    state.removeWhere((section, _) => ours[section] == theirs[section]);
    var result = const SyncResult();
    if (state.isNotEmpty) {
      final answer = await ask(peer, {
        'do': 'sync',
        'now': _clock().millisecondsSinceEpoch,
        'state': state,
      });
      result = await _state.merge(
        (answer['state'] as Map).cast<String, dynamic>(),
        clockDifference: _differenceTo(answer['now']),
      );
    }
    final current =
        (await _store.peers()).where((p) => p.id == peer.id).firstOrNull;
    // Removed on this device while the two were talking: leave it removed.
    if (current != null) {
      await addPeer(current.copyWith(lastSyncAt: _clock()));
    }
    return result;
  }

  /// Plays [request] on [peer].
  Future<void> play(LinkPeer peer, PlayerRequest request) async {
    // Sync first, so the television knows a playlist that was added since, and
    // resumes from where this phone is. Failing is fine: playing may not need it.
    try {
      await syncWith(peer);
    } on LinkException catch (e) {
      if (e.failure != LinkFailure.refused) rethrow;
    }
    await ask(peer, {'do': 'play', 'request': playerRequestToJson(request)});
  }

  Future<RemoteStatus?> status(LinkPeer peer) async => RemoteStatus.fromJson(
      (await ask(peer, {'do': 'status'}))['playback']);

  Future<void> control(LinkPeer peer, String command, {int? position}) =>
      ask(peer, {
        'do': 'control',
        'command': command,
        'position': ?position,
      });

  /// Sends one message and returns the answer. Finds the device again if its
  /// address changed.
  Future<Map<String, dynamic>> ask(
      LinkPeer peer, Map<String, dynamic> message) async {
    final known =
        (await _store.peers()).where((p) => p.id == peer.id).firstOrNull ??
            peer;
    final host = known.host, port = known.port;
    if (host != null && port != null) {
      try {
        return await _post(known, host, port, message);
      } on LinkException catch (e) {
        if (e.failure != LinkFailure.unreachable) rethrow;
      }
    }
    final found = await _find(known);
    if (found == null) throw const LinkException(LinkFailure.unreachable);
    final moved = known.copyWith(host: found.$1, port: found.$2);
    await _store.savePeer(moved);
    return _post(moved, found.$1, found.$2, message);
  }

  Future<Map<String, dynamic>> _post(LinkPeer peer, String host, int port,
      Map<String, dynamic> message) async {
    final own = await _store.deviceId();
    // Every attempt is a new message: a repeat of the same one is refused.
    final id = LinkCrypto.randomId();
    final body = jsonEncode({
      'from': own,
      'box': await LinkCrypto.seal(
          {...message, 'id': id}, peer.key, _context(own, peer.id, 'ask')),
    });
    final client = HttpClient()..connectionTimeout = connectTimeout;
    final String text;
    final int code;
    try {
      final request = await client.postUrl(
          Uri(scheme: 'http', host: host, port: port, path: _linkPath));
      request.headers.contentType = ContentType.json;
      request.write(body);
      final response = await request.close().timeout(answerTimeout);
      code = response.statusCode;
      text = await utf8.decodeStream(response).timeout(answerTimeout);
    } on Object {
      throw const LinkException(LinkFailure.unreachable);
    } finally {
      client.close(force: true);
    }
    Object? json;
    try {
      json = jsonDecode(text);
    } on FormatException {
      // Something else lives at this address now.
      throw const LinkException(LinkFailure.unreachable);
    }
    if (code == HttpStatus.forbidden && json is Map && json['unknown'] == true) {
      // Another Dawn Player may have been given the old address; only the
      // device itself can say it does not know us.
      final who = await _identify(host, port);
      throw LinkException(who == peer.id
          ? LinkFailure.unpaired
          : LinkFailure.unreachable);
    }
    final box = json is Map ? json['box'] : null;
    final answer = box is String
        ? await LinkCrypto.open(
            box, peer.key, _context(peer.id, own, 'answer $id'))
        : null;
    if (answer is! Map<String, dynamic>) {
      throw const LinkException(LinkFailure.unreachable);
    }
    if (answer['ok'] != true) {
      throw LinkException(LinkFailure.refused, answer['message'] as String?);
    }
    return answer;
  }

  static Future<List<String>> _networkPrefixes() async => {
        for (final a in await localNetworkAddresses())
          a.address.substring(0, a.address.lastIndexOf('.')),
      }.toList();

  /// The id of the Dawn Player at an address, or null when there is none.
  Future<String?> _identify(String host, int port) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 700);
    try {
      final request = await client
          .getUrl(Uri(scheme: 'http', host: host, port: port, path: _linkPath));
      final response =
          await request.close().timeout(const Duration(seconds: 2));
      final json = jsonDecode(await utf8.decodeStream(response));
      return json is Map && json['app'] == 'dawnplayer'
          ? json['id'] as String?
          : null;
    } on Object {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  final _lastSearch = <String, DateTime>{};
  Future<(String, int)?>? _searching;

  /// Looks for [peer] on the whole home network. Routers hand out a new
  /// address now and then, typically after a power cut.
  ///
  /// At most once a minute per device, since a television that is simply off
  /// would otherwise be searched for at every sync.
  Future<(String, int)?> _find(LinkPeer peer) async {
    final last = _lastSearch[peer.id];
    final now = DateTime.now();
    if (last != null && now.difference(last) < const Duration(minutes: 1)) {
      return null;
    }
    _lastSearch[peer.id] = now;
    // One search at a time; a second would double hundreds of connections.
    while (_searching != null) {
      await _searching;
    }
    final search = _search(peer);
    _searching = search;
    try {
      return await search;
    } finally {
      _searching = null;
    }
  }

  Future<(String, int)?> _search(LinkPeer peer) async {
    final hosts = [
      for (final prefix in await _localPrefixes())
        for (var i = 1; i < 255; i++) '$prefix.$i',
    ];
    final port = peer.port ?? _basePort;
    var next = 0;
    (String, int)? found;
    Future<void> worker() async {
      while (found == null && next < hosts.length) {
        final host = hosts[next++];
        if (await _identify(host, port) == peer.id) found = (host, port);
      }
    }

    await Future.wait([for (var i = 0; i < 32; i++) worker()]);
    return found;
  }
}
