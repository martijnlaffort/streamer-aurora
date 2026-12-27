import 'package:dio/dio.dart';

import '../sync/server_clock.dart';
import 'cloud_store.dart';

/// The server could not be used right now. Nothing is lost by that: everything
/// is on the device, and the next sync sends what this one did not.
class CloudUnavailable implements Exception {
  const CloudUnavailable(this.reason);

  final String reason;

  @override
  String toString() => 'CloudUnavailable: $reason';
}

/// The vault does not exist on the server: new, or cleared out after a year of
/// nobody using it.
class CloudVaultMissing implements Exception {
  const CloudVaultMissing();
}

/// Another device ended the vault.
class CloudVaultClosed implements Exception {
  const CloudVaultClosed();
}

/// A section as stored: the encrypted [body], and which [version] it is.
typedef CloudSection = ({int version, String? body});

/// The vault endpoints of the sync server (aurora-sync, `VaultController`).
class CloudApi {
  CloudApi({required String baseUrl, this._clock, Dio? dio})
      : _dio = dio ??
            Dio(BaseOptions(
              connectTimeout: const Duration(seconds: 8),
              sendTimeout: const Duration(seconds: 20),
              receiveTimeout: const Duration(seconds: 20),
            )),
        _base = '${baseUrl.replaceAll(RegExp(r'/+$'), '')}/api/vaults';

  final Dio _dio;
  final String _base;

  /// Learns the server's time from every answer; see [ServerClock].
  final ServerClock? _clock;

  Future<void> open(CloudVault vault) => _call('PUT', vault);

  /// Which version each section is at.
  Future<Map<String, int>> versions(CloudVault vault) async {
    final sections = (await _call('GET', vault)).$2['sections'];
    return {
      if (sections is Map)
        for (final MapEntry(:key, :value) in sections.entries)
          if (value is int) '$key': value,
    };
  }

  Future<CloudSection> section(CloudVault vault, String name) async =>
      _section((await _call('GET', vault, name)).$2);

  /// Stores [body] if the section is still at [base]. If not, returns what is
  /// there now.
  Future<({bool stored, CloudSection now})> store(
    CloudVault vault,
    String name, {
    required int base,
    required String body,
  }) async {
    final (code, json) =
        await _call('PUT', vault, name, {'base': base, 'body': body});
    final now = _section(json);
    return code == 409
        ? (stored: false, now: now)
        : (stored: true, now: (version: now.version, body: body));
  }

  Future<void> close(CloudVault vault) => _call('DELETE', vault);

  static CloudSection _section(Map<dynamic, dynamic> json) => (
        version: json['version'] is int ? json['version'] as int : 0,
        body: json['body'] as String?,
      );

  Future<(int, Map<dynamic, dynamic>)> _call(String method, CloudVault vault,
      [String? section, Map<String, Object>? data]) async {
    final Response<Object?> response;
    final sent = Stopwatch()..start();
    try {
      response = await _dio.request<Object?>(
        section == null ? '$_base/${vault.id}' : '$_base/${vault.id}/$section',
        data: data,
        options: Options(
          method: method,
          headers: {
            'Authorization': 'Bearer ${await vault.token()}',
            'Accept': 'application/json',
          },
          validateStatus: (_) => true,
        ),
      );
    } on DioException catch (e) {
      throw CloudUnavailable(e.type.name);
    }
    final date = ServerClock.parseHttpDate(response.headers.value('date'));
    if (date != null) _clock?.observe(date, roundTrip: sent.elapsed);
    final code = response.statusCode ?? 0, body = response.data;
    if (code == 404) throw const CloudVaultMissing();
    if (code == 410) throw const CloudVaultClosed();
    if ((code != 200 && code != 201 && code != 409) || body is! Map) {
      throw CloudUnavailable('HTTP $code');
    }
    return (code, body);
  }
}
