import 'sync_config.dart';

/// Everything a new device needs to be the same as the one it is paired with.
///
/// The playlists' passwords travel deliberately: the point of pairing is that
/// nothing has to be typed on a remote. It goes straight from one device to
/// the other, encrypted; see LanPairingHost.
class PairingPayload {
  const PairingPayload({
    required this.deviceId,
    required this.deviceName,
    required this.state,
    this.sync,
    this.cloud,
  });

  /// The sending device, for the pairing that outlives this message.
  final String deviceId;
  final String deviceName;

  /// Playlists, watch progress, My List and settings; see SharedState.
  final Map<String, dynamic> state;

  /// The sender's own sync server, for the few people who run one.
  final SyncConfig? sync;

  /// Where the sender syncs when the two are not both on; see CloudSync.
  final Map<String, dynamic>? cloud;

  int get playlistCount => (state['accounts'] as List?)?.length ?? 0;

  Map<String, dynamic> toJson() => {
        'device': {'id': deviceId, 'name': deviceName},
        'state': state,
        if (sync != null)
          'sync': {'base_url': sync!.baseUrl, 'token': sync!.token},
        'cloud': ?cloud,
      };

  static PairingPayload? fromJson(Map<String, dynamic> json) {
    final device = json['device'], state = json['state'], sync = json['sync'];
    if (device is! Map || state is! Map) return null;
    final id = device['id'], cloud = json['cloud'];
    if (id is! String) return null;
    return PairingPayload(
      deviceId: id,
      deviceName: device['name'] as String? ?? 'Phone',
      state: state.cast<String, dynamic>(),
      sync: sync is Map
          ? SyncConfig(
              baseUrl: sync['base_url'] as String?,
              token: sync['token'] as String?,
              enabled: true,
            )
          : null,
      cloud: cloud is Map ? cloud.cast<String, dynamic>() : null,
    );
  }
}
