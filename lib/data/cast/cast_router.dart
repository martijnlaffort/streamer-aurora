import 'dart:async';
import 'dart:io' show Platform;

import '../../features/player/player_request.dart';
import '../link/link_service.dart';
import '../link/link_store.dart';
import '../link/remote_playback.dart';
import 'cast_service.dart';

/// Everything that can play what this phone shows, behind one interface: a
/// paired television running Dawn Player, a Chromecast, or AirPlay.
///
/// The mini bar, the remote and the player's casting view only know
/// [CastService], and so work the same for all three.
///
/// It also shares the native status between its listeners. Each call to the
/// platform's status stream replaces the previous listener, so the mini bar
/// went quiet for good once the player had been open.
class CastRouter implements CastService {
  CastRouter({required this._native, required this._link});

  final CastService _native;
  final LinkService _link;

  final _status = StreamController<CastStatus>.broadcast();
  CastStatus _nativeStatus = const CastStatus();
  CastStatus _tvStatus = const CastStatus();
  StreamSubscription<CastStatus>? _nativeSubscription;

  LinkPeer? _tv;
  Timer? _poll;
  bool _asking = false;
  bool _seenPlaying = false;
  int _misses = 0;
  DateTime _startedAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// The paired television that is playing for this phone, if any.
  LinkPeer? get tv => _tv;

  static bool get _hasNative => Platform.isAndroid || Platform.isIOS;

  @override
  Stream<CastStatus> get status => Stream.multi((controller) {
        if (_hasNative) {
          _nativeSubscription ??= _native.status.listen((s) {
            _nativeStatus = s;
            if (_tv == null) _status.add(s);
          }, onError: (Object _) {});
        }
        controller.add(_tv == null ? _nativeStatus : _tvStatus);
        final subscription = _status.stream.listen(controller.add);
        controller.onCancel = subscription.cancel;
      });

  void dispose() {
    _poll?.cancel();
    _nativeSubscription?.cancel();
    _status.close();
  }

  // --- A paired television ---------------------------------------------------

  /// Plays [request] on [tv] and follows it from there. Throws a
  /// [LinkException] with a readable message when that does not work.
  Future<void> playOn(LinkPeer tv, PlayerRequest request) async {
    await _link.play(tv, request);
    final item = request.startItem;
    _tv = tv;
    _seenPlaying = false;
    _misses = 0;
    _startedAt = DateTime.now();
    _report(CastStatus(
      state: CastState.buffering,
      deviceName: tv.name,
      positionSeconds: request.resumeFromSeconds ?? 0,
      viaDawn: true,
      title: item.title,
      subtitle: item.subtitle,
      contentKey: item.contentKey,
    ));
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(seconds: 1), (_) => _ask());
  }

  void _report(CastStatus status) {
    _tvStatus = status;
    if (!_status.isClosed) _status.add(status);
  }

  Future<void> _ask() async {
    final tv = _tv;
    if (tv == null || _asking) return;
    _asking = true;
    try {
      final status = await _link.status(tv);
      if (_tv != tv) return;
      _misses = 0;
      if (status == null) {
        // Closed on the television, or not open yet just after starting.
        final starting = !_seenPlaying &&
            DateTime.now().difference(_startedAt) < const Duration(seconds: 15);
        if (!starting) _letGo();
        return;
      }
      _seenPlaying = true;
      _report(_statusOf(tv, status));
    } on LinkException {
      // Wi-Fi hiccups; the television keeps playing without us either way.
      if (_tv == tv && ++_misses >= 6) _letGo();
    } finally {
      _asking = false;
    }
  }

  CastStatus _statusOf(LinkPeer tv, RemoteStatus s) => CastStatus(
        state: s.buffering
            ? CastState.buffering
            : s.playing
                ? CastState.playing
                : CastState.paused,
        deviceName: tv.name,
        positionSeconds: s.live ? 0 : s.positionSeconds,
        durationSeconds: s.live ? 0 : s.durationSeconds,
        viaDawn: true,
        title: s.title,
        subtitle: s.subtitle,
        contentKey: s.contentKey,
      );

  void _letGo() {
    _poll?.cancel();
    _tv = null;
    _tvStatus = const CastStatus();
    if (!_status.isClosed) _status.add(_nativeStatus);
  }

  Future<void> _control(String command, {int? position}) async {
    final tv = _tv;
    if (tv == null) return;
    try {
      await _link.control(tv, command, position: position);
    } on LinkException {
      // The next status says what is really going on.
    }
    unawaited(_ask());
  }

  // --- Whichever is playing --------------------------------------------------

  @override
  Future<void> play() => _tv == null ? _native.play() : _control('play');

  @override
  Future<void> pause() => _tv == null ? _native.pause() : _control('pause');

  @override
  Future<void> seek(int positionSeconds) => _tv == null
      ? _native.seek(positionSeconds)
      : _control('seek', position: positionSeconds);

  @override
  Future<void> stop() => _tv == null ? _native.stop() : disconnect();

  @override
  Future<void> disconnect() async {
    if (_tv == null) return _native.disconnect();
    final stopping = _control('stop');
    _letGo();
    await stopping;
  }

  // --- Chromecast and AirPlay ------------------------------------------------

  @override
  bool get offersAirPlay => _hasNative && _native.offersAirPlay;

  @override
  Future<bool> isAvailable() => _native.isAvailable();

  @override
  Stream<List<CastDevice>> get devices =>
      _hasNative ? _native.devices : Stream.value(const []);

  @override
  Future<void> startDiscovery() => _native.startDiscovery();

  @override
  Future<void> stopDiscovery() => _native.stopDiscovery();

  @override
  Future<void> connect(String deviceId) => _native.connect(deviceId);

  @override
  Future<bool> airPlay({
    required String url,
    required bool isLive,
    required String title,
    String? subtitle,
    int positionSeconds = 0,
  }) =>
      _native.airPlay(
        url: url,
        isLive: isLive,
        title: title,
        subtitle: subtitle,
        positionSeconds: positionSeconds,
      );

  @override
  Future<void> load({
    required String url,
    required String contentType,
    required bool isLive,
    required String title,
    String? subtitle,
    int positionSeconds = 0,
  }) =>
      _native.load(
        url: url,
        contentType: contentType,
        isLive: isLive,
        title: title,
        subtitle: subtitle,
        positionSeconds: positionSeconds,
      );
}
