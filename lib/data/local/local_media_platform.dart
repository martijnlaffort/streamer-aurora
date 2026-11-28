import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';

/// A small file the system handed over: a playlist or subtitle picked in the
/// document picker, or a playlist opened in Dawn Player from Files or
/// "Open with". Always a private copy in the app's own storage.
class LocalMediaPick {
  const LocalMediaPick({
    required this.name,
    required this.path,
    this.sizeBytes,
  });

  /// The file name as the system reports it, e.g. `My playlist.m3u`.
  final String name;

  /// The private copy, readable for as long as the app keeps it.
  final String path;

  final int? sizeBytes;

  static LocalMediaPick? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final name = raw['name'];
    final path = raw['path'];
    if (name is! String || path is! String) return null;
    final size = raw['size'];
    return LocalMediaPick(
      name: name,
      path: path,
      sizeBytes: size is int ? size : null,
    );
  }
}

/// The document picker for playlist and subtitle files, and playlists opened
/// in the app from elsewhere.
///
/// Native on both sides (`AppDelegate.swift`'s `LocalMediaBridge`, and
/// `LocalMediaBridge.kt`). Dawn Player does not play video files from the
/// device, so there is no video picker and nothing to reopen later.
abstract class LocalMediaPlatform {
  /// Whether this device has the pickers at all. False on desktop builds,
  /// which have no bridge.
  bool get isSupported;

  /// The document picker, for one subtitle file (`.srt`, `.ass`, `.ssa`,
  /// `.vtt`). [LocalMediaPick.path] is a private copy, so it outlives the
  /// picker's access.
  Future<LocalMediaPick?> pickSubtitle();

  /// The document picker, for one `.m3u` / `.m3u8` playlist file, copied into
  /// the app's own storage (the playlist is re-read on every refresh).
  Future<LocalMediaPick?> pickPlaylist();

  /// Playlists opened in Dawn Player from outside, including the one that
  /// launched it.
  Stream<LocalMediaPick> get openedPlaylists;
}

class MethodChannelLocalMedia implements LocalMediaPlatform {
  MethodChannelLocalMedia();

  static const _methods = MethodChannel('dawnplayer/local_media');
  static const _events = EventChannel('dawnplayer/local_media/opened');

  @override
  bool get isSupported => Platform.isIOS || Platform.isAndroid;

  Future<LocalMediaPick?> _pick(String kind) async {
    if (!isSupported) return null;
    try {
      return LocalMediaPick.fromMap(
          await _methods.invokeMethod<Object?>('pick', {'kind': kind}));
    } on PlatformException catch (e) {
      debugPrint('[dawn] file picker failed: ${e.code} ${e.message}');
      return null;
    }
  }

  @override
  Future<LocalMediaPick?> pickSubtitle() => _pick('subtitle');

  @override
  Future<LocalMediaPick?> pickPlaylist() => _pick('playlist');

  @override
  late final Stream<LocalMediaPick> openedPlaylists = !isSupported
      ? const Stream.empty()
      : _events.receiveBroadcastStream().handleError((Object e) {
          debugPrint('[dawn] opened-file stream error: $e');
        }).expand<LocalMediaPick>((raw) {
          // The bridges only ever send playlists; anything else is ignored.
          if (raw is! Map || raw['kind'] != 'playlist') return const [];
          final pick = LocalMediaPick.fromMap(raw);
          return pick == null ? const [] : [pick];
        });
}
