import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../link/link_providers.dart';
import 'cast_router.dart';

/// A Chromecast on the network.
class CastDevice {
  const CastDevice({
    required this.id,
    required this.name,
    this.description,
    this.connected = false,
  });

  final String id;
  final String name;
  final String? description;
  final bool connected;
}

enum CastState { unavailable, disconnected, connecting, connected, buffering, playing, paused }

/// What the receiver is doing right now.
class CastStatus {
  const CastStatus({
    this.state = CastState.disconnected,
    this.deviceName,
    this.positionSeconds = 0,
    this.durationSeconds = 0,
    this.viaAirPlay = false,
    this.viaDawn = false,
    this.title,
    this.subtitle,
    this.contentKey,
  });

  final CastState state;
  final String? deviceName;
  final int positionSeconds;
  final int durationSeconds;

  /// Playing on an AirPlay device (iPhone) rather than a Chromecast.
  final bool viaAirPlay;

  /// Playing in Dawn Player on a paired television (see CastRouter). Only then
  /// does the other side say what it is playing, which can be the next episode
  /// by now.
  final bool viaDawn;
  final String? title;
  final String? subtitle;
  final String? contentKey;

  bool get isCasting =>
      state == CastState.connected ||
      state == CastState.buffering ||
      state == CastState.playing ||
      state == CastState.paused;

  bool get isPlaying => state == CastState.playing;
}

/// Thin wrapper over the native bridge: Chromecast on Android (CastBridge.kt);
/// Chromecast and AirPlay on iPhone (CastBridge in AppDelegate.swift). Both
/// speak the same channels, so everything above this — the picker, casting
/// view, mini bar and remote — is shared.
///
/// The one difference is AirPlay. Chromecasts are published as a device list
/// for the Flutter picker; iOS offers no such list for AirPlay, only Apple's
/// own route picker, so the picker shows a single AirPlay row ([offersAirPlay])
/// and [airPlay] prepares the stream and opens Apple's list in one step.
class CastService {
  CastService._();

  static final instance = CastService._();

  /// iPhone/iPad: AirPlay is offered alongside any Chromecasts.
  bool get offersAirPlay => Platform.isIOS;

  /// Opens the AirPlay picker for [url] and answers true once it is playing on
  /// a device, false when the picker was closed without choosing one. When
  /// already on a device, swaps the stream there instead.
  Future<bool> airPlay({
    required String url,
    required bool isLive,
    required String title,
    String? subtitle,
    int positionSeconds = 0,
  }) async {
    try {
      return await _method.invokeMethod<bool>('airplay', {
            'url': url,
            'isLive': isLive,
            'title': title,
            'subtitle': subtitle,
            'positionSeconds': positionSeconds,
          }) ??
          false;
    } on MissingPluginException {
      return false;
    }
  }

  static const _method = MethodChannel('dawnplayer/cast');
  static const _devices = EventChannel('dawnplayer/cast/devices');
  static const _status = EventChannel('dawnplayer/cast/status');

  Future<bool> isAvailable() async {
    try {
      return await _method.invokeMethod<bool>('isAvailable') ?? false;
    } on Object {
      // No implementation registered (iOS, desktop) — treat as unsupported.
      return false;
    }
  }

  Future<void> startDiscovery() => _invoke('startDiscovery');
  Future<void> stopDiscovery() => _invoke('stopDiscovery');
  Future<void> disconnect() => _invoke('disconnect');
  Future<void> play() => _invoke('play');
  Future<void> pause() => _invoke('pause');
  Future<void> stop() => _invoke('stop');

  Future<void> connect(String deviceId) =>
      _invoke('connect', {'id': deviceId});

  Future<void> seek(int positionSeconds) =>
      _invoke('seek', {'positionSeconds': positionSeconds});

  Future<void> load({
    required String url,
    required String contentType,
    required bool isLive,
    required String title,
    String? subtitle,
    int positionSeconds = 0,
  }) =>
      _invoke('load', {
        'url': url,
        'contentType': contentType,
        'isLive': isLive,
        'title': title,
        'subtitle': subtitle,
        'positionSeconds': positionSeconds,
      });

  Stream<List<CastDevice>> get devices =>
      _devices.receiveBroadcastStream().map((event) {
        final list = (event as List?) ?? const [];
        return [
          for (final item in list.cast<Map<Object?, Object?>>())
            CastDevice(
              id: item['id'] as String,
              name: (item['name'] as String?) ?? 'Chromecast',
              description: item['description'] as String?,
              connected: item['connected'] as bool? ?? false,
            ),
        ];
      });

  Stream<CastStatus> get status =>
      _status.receiveBroadcastStream().map((event) {
        final map = (event as Map?)?.cast<Object?, Object?>() ?? const {};
        return CastStatus(
          state: switch (map['state'] as String?) {
            'playing' => CastState.playing,
            'paused' => CastState.paused,
            'buffering' => CastState.buffering,
            'connected' => CastState.connected,
            _ => CastState.disconnected,
          },
          deviceName: map['deviceName'] as String?,
          positionSeconds: (map['positionSeconds'] as num?)?.toInt() ?? 0,
          durationSeconds: (map['durationSeconds'] as num?)?.toInt() ?? 0,
          viaAirPlay: map['kind'] == 'airplay',
        );
      });

  Future<void> _invoke(String method, [Map<String, Object?>? args]) async {
    try {
      await _method.invokeMethod<void>(method, args);
    } on PlatformException {
      rethrow; // The caller shows these; they carry a usable message.
    } on MissingPluginException {
      // Unsupported platform — nothing to do.
    }
  }
}

final castServiceProvider = Provider<CastRouter>((ref) {
  final router = CastRouter(
      native: CastService.instance, link: ref.watch(linkServiceProvider));
  ref.onDispose(router.dispose);
  return router;
});

/// Devices currently visible. Discovery runs only while something is listening,
/// because an active scan is power-hungry.
final castDevicesProvider = StreamProvider.autoDispose<List<CastDevice>>((ref) {
  final service = ref.watch(castServiceProvider);
  service.startDiscovery();
  ref.onDispose(service.stopDiscovery);
  return service.devices;
});

final castStatusProvider = StreamProvider<CastStatus>(
    (ref) => ref.watch(castServiceProvider).status);
