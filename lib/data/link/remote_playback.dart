import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// What the player on a device is doing, as a paired phone sees it.
@immutable
class RemoteStatus {
  const RemoteStatus({
    required this.title,
    required this.contentKey,
    required this.playing,
    this.subtitle,
    this.buffering = false,
    this.live = false,
    this.positionSeconds = 0,
    this.durationSeconds = 0,
  });

  final String title;
  final String? subtitle;

  /// What is playing. It can move on (the next episode) without the phone.
  final String contentKey;
  final bool playing;
  final bool buffering;
  final bool live;
  final int positionSeconds;
  final int durationSeconds;

  Map<String, dynamic> toJson() => {
        'title': title,
        'subtitle': ?subtitle,
        'key': contentKey,
        'playing': playing,
        'buffering': buffering,
        'live': live,
        'position': positionSeconds,
        'duration': durationSeconds,
      };

  static RemoteStatus? fromJson(Object? json) {
    if (json is! Map) return null;
    final title = json['title'], key = json['key'];
    if (title is! String || key is! String) return null;
    return RemoteStatus(
      title: title,
      subtitle: json['subtitle'] as String?,
      contentKey: key,
      playing: json['playing'] == true,
      buffering: json['buffering'] == true,
      live: json['live'] == true,
      positionSeconds: json['position'] as int? ?? 0,
      durationSeconds: json['duration'] as int? ?? 0,
    );
  }
}

/// The player on screen, for as long as it is.
abstract interface class RemotePlayer {
  RemoteStatus get remoteStatus;
  void remotePlay();
  void remotePause();
  void remoteSeek(Duration position);

  /// Leaves the player, whatever is open on top of it.
  void remoteStop();
}

/// Where the player on screen makes itself known, so that a paired phone can
/// follow and control it. Nothing is registered while nothing plays.
class RemotePlayback {
  RemotePlayer? _player;

  RemotePlayer? get player => _player;

  void attach(RemotePlayer player) => _player = player;

  /// Only if it is still the current one: the next player attaches before the
  /// previous one is disposed.
  void detach(RemotePlayer player) {
    if (identical(_player, player)) _player = null;
  }

  RemoteStatus? status() => _player?.remoteStatus;

  Future<bool> control(String command, {int? position}) async {
    final player = _player;
    if (player == null) return false;
    switch (command) {
      case 'play':
        player.remotePlay();
      case 'pause':
        player.remotePause();
      case 'seek' when position != null:
        player.remoteSeek(Duration(seconds: position));
      case 'stop':
        player.remoteStop();
      default:
        return false;
    }
    return true;
  }
}

final remotePlaybackProvider =
    Provider<RemotePlayback>((ref) => RemotePlayback());
