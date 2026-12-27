import 'dart:convert';
import 'dart:io';

import 'package:dawnplayer/data/cloud/cloud_store.dart';

/// The vault endpoints of the sync server, in memory. Behaves like
/// `VaultController` in aurora-sync, which has its own tests.
class FakeCloud {
  FakeCloud._(this._server) {
    _server.listen(_handle);
  }

  static Future<FakeCloud> start() async =>
      FakeCloud._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  final HttpServer _server;
  String get url => 'http://127.0.0.1:${_server.port}';

  /// Vault id to its token and sections; null once closed.
  final vaults = <String, ({String token, Map<String, (int, String)> sections})?>{};

  /// "PUT recent", in the order they came.
  final requests = <String>[];

  /// The answer to everything, for a server that is having trouble.
  int? failWith;

  /// Runs before the next write is handled, once.
  Future<void> Function()? beforeNextWrite;

  Map<String, (int, String)> get onlySections => vaults.values.nonNulls.single.sections;

  Iterable<String> get writes => requests.where((r) => r.startsWith('PUT '));

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final response = request.response..headers.contentType = ContentType.json;
    final body = await utf8.decodeStream(request);
    final path = request.uri.pathSegments; // api, vaults, id, section?
    final id = path.length > 2 ? path[2] : '';
    final section = path.length > 3 ? path[3] : null;
    requests.add('${request.method} ${section ?? 'vault'}');
    final before = beforeNextWrite;
    if (section != null && request.method == 'PUT' && before != null) {
      beforeNextWrite = null;
      await before();
    }
    final (code, answer) = _answer(
        request.method,
        id,
        section,
        request.headers.value('authorization') ?? '',
        body.isEmpty ? const {} : jsonDecode(body) as Map);
    response.statusCode = code;
    response.write(jsonEncode(answer));
    await response.close();
  }

  (int, Object) _answer(String method, String id, String? section, String token,
      Map<dynamic, dynamic> data) {
    if (failWith != null) return (failWith!, {'message': 'no'});
    if (method == 'PUT' && section == null && !vaults.containsKey(id)) {
      vaults[id] = (token: token, sections: {});
      return (201, {'ok': true});
    }
    if (!vaults.containsKey(id)) return (404, {'message': ''});
    final vault = vaults[id];
    if (vault == null) return (410, {'message': 'Turned off.'});
    if (vault.token != token) return (404, {'message': ''});
    final stored = vault.sections[section];
    final now = {'version': stored?.$1 ?? 0, 'body': stored?.$2};
    switch ((method, section)) {
      case ('GET', null):
        return (200, {
          'sections': {
            for (final e in vault.sections.entries) e.key: e.value.$1,
          },
        });
      case ('DELETE', null):
        vaults[id] = null;
        return (200, {'ok': true});
      case ('PUT', null):
        return (200, {'ok': true});
      case ('GET', _):
        return (200, now);
      default:
        final base = data['base'] as int;
        if (base != (stored?.$1 ?? 0)) return (409, now);
        vault.sections[section!] = (base + 1, data['body'] as String);
        return (200, {'version': base + 1});
    }
  }
}

class MemoryCloudStore implements CloudStore {
  CloudState state = const CloudState();

  @override
  Future<CloudState> read() async => state;
  @override
  Future<void> write(CloudState state) async => this.state = state;
}
