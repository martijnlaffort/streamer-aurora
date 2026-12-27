/// Walks the real app on an emulator, as a phone or as a television.
///
/// The app is the real one, playing real video. What is on the other side of
/// the Wi-Fi, the phone for the TV and the TV for the phone, is a second
/// device in the same process with its own database, talking to the app over
/// the network like any other.
///
/// Keys and screenshots go through marker lines that
/// `tool/device_check/watch.sh` acts on with adb. The key presses are therefore
/// real ones, delivered by Android the way a remote's are, and the screenshots
/// include the video surface.
///
/// Run by `.github/workflows/device-check.yml` against `tool/mock_xtream.php`.
library;

import 'dart:async';
import 'dart:io' show File, Platform;

import 'package:dawnplayer/app.dart';
import 'package:dawnplayer/core/router/app_router.dart';
import 'package:dawnplayer/data/cloud/cloud_providers.dart';
import 'package:dawnplayer/data/link/link_providers.dart';
import 'package:dawnplayer/data/link/link_store.dart';
import 'package:dawnplayer/data/link/remote_playback.dart';
import 'package:dawnplayer/data/providers.dart';
import 'package:dawnplayer/data/sync/lan_pairing.dart';
import 'package:dawnplayer/data/sync/pairing_payload.dart';
import 'package:dawnplayer/data/sync/sync_config.dart';
import 'package:dawnplayer/data/sync/sync_providers.dart';
import 'package:dawnplayer/domain/models/models.dart';
import 'package:dawnplayer/features/home/home_providers.dart';
import 'package:dawnplayer/features/player/player_request.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:media_kit/media_kit.dart';

import '../test/helpers/fake_cloud.dart';
import '../test/helpers/fake_device.dart';
import '../test/helpers/test_support.dart';

const _server = String.fromEnvironment('DAWN_CHECK_SERVER',
    defaultValue: 'http://10.0.2.2:8082');
const _tv = bool.fromEnvironment('DAWN_FORCE_TV');

/// Lets the app run for [seconds] of real time. Not `tester.pump`, which waits
/// for a frame and so forever once the app is behind a system dialog.
Future<void> wait(num seconds) =>
    Future<void>.delayed(Duration(milliseconds: (seconds * 1000).round()));

void _marker(String text) {
  // ignore: avoid_print
  print('DAWN_$text');
}

/// Where the pictures end up, when the app can look there itself: a simulator
/// shares its disk with the machine it runs on.
const _shots = String.fromEnvironment('DAWN_SHOTS');

Future<void> shot(String name) async {
  _marker('SHOT:$name');
  // A simulator's picture can take longer than the steps after it, and then
  // shows one of those.
  if (_shots.isNotEmpty) {
    for (var i = 0; i < 120 && !File('$_shots/$name.done').existsSync(); i++) {
      await wait(0.5);
    }
    return;
  }
  await wait(3);
}

/// Presses remote keys (Android KEYCODE_ names, without the prefix).
Future<void> press(List<String> keys, {num settle = 1.2}) async {
  for (final key in keys) {
    if (Platform.isAndroid) {
      _marker('KEY:$key');
    } else if (key == 'BACK') {
      _marker('LOG:back');
      await WidgetsBinding.instance.handlePopRoute();
    } else {
      _marker('LOG:key $key');
      await simulateKeyDownEvent(_desktopKeys[key]!);
      await simulateKeyUpEvent(_desktopKeys[key]!);
    }
    await wait(settle);
  }
}

/// A desktop has no remote; these are the same keys to the app.
final _desktopKeys = {
  'DPAD_UP': LogicalKeyboardKey.arrowUp,
  'DPAD_DOWN': LogicalKeyboardKey.arrowDown,
  'DPAD_LEFT': LogicalKeyboardKey.arrowLeft,
  'DPAD_RIGHT': LogicalKeyboardKey.arrowRight,
  'DPAD_CENTER': LogicalKeyboardKey.enter,
  // Linux has no subtitle key; the menu key does the same.
  'CAPTIONS': LogicalKeyboardKey.contextMenu,
};

/// Runs one step, and says which one it was when it does not come back.
Future<T> step<T>(String name, Future<T> Function() run,
    {int seconds = 90}) async {
  _marker('LOG:$name');
  return run().timeout(Duration(seconds: seconds), onTimeout: () async {
    await shot('stuck-${name.replaceAll(' ', '-')}');
    fail('"$name" did not finish in $seconds seconds');
  });
}

/// Waits for [condition], and takes a picture when it does not come true.
Future<void> until(String name, FutureOr<bool> Function() condition,
        {int seconds = 60}) =>
    step(name, () async {
      while (!await condition()) {
        await wait(0.5);
      }
    }, seconds: seconds);

/// Records what is wrong without stopping: one bad screen should not hide the
/// ones after it.
final _problems = <String>[];

void check(bool ok, String what) {
  _marker('${ok ? 'OK' : 'PROBLEM'}:$what');
  if (!ok) _problems.add(what);
}

final _account = Account(
  id: stableAccountId(
      type: AccountType.xtream, serverUrl: _server, username: 'demo'),
  type: AccountType.xtream,
  name: 'Test line',
  serverUrl: _server,
  username: 'demo',
  password: 'demo',
  createdAt: DateTime.now().toUtc(),
);

/// `EN - Big Buck Bunny (2008)` and its neighbours on the mock line.
String _film(int n) => contentKeyFor(
    accountId: _account.id, type: StreamType.movie, id: '$n');

PlayerRequest _filmRequest(int n, String title, {int? resume}) => PlayerRequest(
      queue: [
        PlayerItem(
          streamRef: StreamRef(
              accountId: _account.id,
              type: StreamType.movie,
              streamId: '$n',
              containerExt: 'mkv'),
          title: title,
          contentKey: _film(n),
        ),
      ],
      resumeFromSeconds: resume,
    );

/// Text on screen, so a check can say what it found.
bool shows(String text) => find.textContaining(text).evaluate().isNotEmpty;

class _MemorySyncConfig extends SyncConfigStore {
  var _config = const SyncConfig();
  final _times = <String, DateTime>{};

  @override
  Future<SyncConfig> read() async => _config;
  @override
  Future<void> save(SyncConfig config) async => _config = config;
  @override
  Future<DateTime?> lastSyncAt() async => _times['sync'];
  @override
  Future<void> setLastSyncAt(DateTime at) async => _times['sync'] = at;
  @override
  Future<DateTime?> preferencesChangedAt() async => _times['preferences'];
  @override
  Future<void> setPreferencesChangedAt(DateTime at) async =>
      _times['preferences'] = at;
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('walk', (tester) async {
    // A failed poster download is not what this run is about.
    final previous = FlutterError.onError;
    FlutterError.onError = (details) {
      final text = details.exceptionAsString();
      if (text.contains('HttpException') || text.contains('SocketException')) {
        return;
      }
      // Riverpod, when a screen that was covered comes back and something it
      // shows has changed meanwhile. An assertion of debug builds only: in a
      // release build the refresh it asks for simply happens.
      if (text.contains('during build') &&
          text.contains('UncontrolledProviderScope')) {
        _marker('LOG:note: refresh asked for during a build');
        return;
      }
      check(false, 'framework error: ${text.split('\n').first}');
      for (final line in text.split('\n').skip(1).take(25)) {
        _marker('MORE:$line');
      }
    };

    MediaKit.ensureInitialized();
    // The sync server: the real one when asked to, otherwise a stand-in.
    const real = String.fromEnvironment('DAWN_CLOUD_URL');
    final cloud = real.isEmpty ? await FakeCloud.start() : null;
    addTearDown(() => cloud?.close());
    final cloudUrl = cloud?.url ?? real;
    final container = ProviderContainer(overrides: [
      // There is no keyring on a build machine's desktop.
      if (Platform.isLinux) ...[
        credentialStoreProvider.overrideWithValue(InMemoryCredentialStore()),
        linkStoreProvider.overrideWithValue(MemoryLinkStore('this-device')),
        syncConfigStoreProvider.overrideWithValue(_MemorySyncConfig()),
        cloudStoreProvider.overrideWithValue(MemoryCloudStore()),
      ],
      cloudUrlProvider.overrideWithValue(cloudUrl),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container, child: const DawnPlayerApp()));
    await wait(5);
    await shot('01-first-run');

    final other = FakeDevice(_tv ? 'the-phone' : 'the-tv',
        clock: () => DateTime.now().toUtc(), cloudUrl: cloudUrl);
    addTearDown(other.dispose);
    if (real.isNotEmpty) {
      _marker('LOG:using the sync server at $real');
      // Leaves nothing behind there. Runs before the dispose above.
      addTearDown(() => other.cloud!.turnOff());
    }
    try {
      await (_tv
          ? _walkTv(tester, container, other)
          : _walkPhone(tester, container, other));
    } on Object catch (e) {
      check(false, 'the walk stopped: $e');
      await shot('zz-stopped');
    } finally {
      // Before the test ends, or its own errors cannot be reported.
      FlutterError.onError = previous;
    }

    _marker('LOG:${_problems.length} problems');
    _marker('DONE');
    expect(_problems, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 14)));
}

Future<void> _waitForCatalogue(ProviderContainer container) =>
    until('catalogue', () async {
      final catalog = container.read(catalogRepositoryProvider);
      final stats = await catalog.cacheStats(_account);
      return stats.movies >= 200 && stats.channels > 0;
    }, seconds: 120);

Future<void> _walkTv(
    WidgetTester tester, ProviderContainer container, FakeDevice phone) async {
  final router = container.read(appRouterProvider);

  // A phone that has been in use: a playlist, two films half watched, one on
  // My List, English titles and Dutch subtitles.
  await phone.accounts.saveAccount(_account);
  await phone.progress.savePosition(
      contentKey: _film(1015), positionSeconds: 90, durationSeconds: 240);
  await phone.progress.savePosition(
      contentKey: _film(1025), positionSeconds: 60, durationSeconds: 240);
  await phone.favorites.toggle(_film(1005));
  await phone.setPreferences(const Preferences(
      titleLanguage: 'EN', preferredSubtitleLang: 'nl'));

  await phone.cloud!.ensure();

  // Pairing, from the first screen, with the remote.
  await press(['DPAD_CENTER']);
  await wait(4);
  await shot('02-pairing');
  final code = find
      .byWidgetPredicate((w) =>
          w is Text &&
          RegExp(r'^([2-9A-Z] ){5}[2-9A-Z]$').hasMatch(w.data ?? ''))
      .evaluate()
      .map((e) => (e.widget as Text).data!)
      .firstOrNull;
  check(code != null, 'the first press opens pairing and shows a code');
  if (code == null) return;
  final tv = await step(
      'pair',
      () async => LanPairingClient().send(
            code: code,
            payload: PairingPayload(
              deviceId: 'the-phone',
              deviceName: 'Test phone',
              state: await phone.state.collect(),
              cloud: await phone.cloud!.share(),
            ),
          ));
  await phone.link.addPeer(tv);
  await wait(4);
  await shot('03-paired');
  check(shows('Paired with Test phone'), 'the TV says it is paired');
  await press(['DPAD_CENTER']);
  check(!shows('Paired with Test phone'), 'OK goes on to the app');

  await _waitForCatalogue(container);
  router.go('/');
  await wait(6);
  await shot('04-home');
  check(shows('Sintel'), 'what the phone was watching is on the TV');

  router.go('/movies');
  await wait(5);
  await shot('05-movies');

  router.go('/search');
  await wait(2);
  await tester.enterText(find.byType(TextField).first, 'bunny');
  await wait(4);
  // The on-screen keyboard covers most of the list.
  FocusManager.instance.primaryFocus?.unfocus();
  await wait(1.5);
  await shot('06-search');
  check(shows('Big Buck Bunny'), 'search finds the film');
  check(find.text('Big Buck Bunny').evaluate().length <= 1,
      'search lists it once');

  // A film sent from the phone.
  await step('play from the phone',
      () => phone.link.play(tv, _filmRequest(1005, 'Big Buck Bunny')));
  await until('the TV plays it', () async {
    final status = await phone.link.status(tv);
    return status != null && status.playing && status.positionSeconds >= 3;
  });
  await shot('07-playing');

  // The languages, with the remote only.
  await press(['DPAD_DOWN']);
  await shot('08-controls');
  // Down again: the picture took so long that the controls may have gone.
  await press(['DPAD_DOWN', 'DPAD_RIGHT', 'DPAD_CENTER'], settle: 0.8);
  await shot('09-languages');
  check(shows('Dutch') && shows('English') && shows('French'),
      'the languages have names');
  await press(['DPAD_RIGHT', 'DPAD_DOWN', 'DPAD_DOWN', 'DPAD_DOWN',
      'DPAD_CENTER'], settle: 0.8);
  await shot('10-french-picked');
  await press(['BACK', 'BACK']);
  await wait(7);
  await shot('11-picture-subtitle');

  // The key many remotes have for it.
  await press(['CAPTIONS'], settle: 2);
  await shot('12-captions-key');
  check(shows('Audio sync'), 'the subtitle key opens the panel');
  // Once: it was opened over the picture alone, so that is what is behind it.
  await press(['BACK']);
  check(!shows('Audio sync'), 'and BACK goes back to the film');

  // Followed and controlled from the phone.
  await step('pause', () => phone.link.control(tv, 'pause'));
  await wait(2);
  check((await phone.link.status(tv))?.playing == false, 'the phone can pause');
  await step('seek', () => phone.link.control(tv, 'seek', position: 150));
  await step('play', () => phone.link.control(tv, 'play'));
  await wait(6);
  final status = await phone.link.status(tv);
  check((status?.positionSeconds ?? 0) >= 150, 'the phone can seek');
  await shot('13-after-seek');
  await step('stop', () => phone.link.control(tv, 'stop'));
  await wait(3);
  check(await phone.link.status(tv) == null, 'the phone can stop');

  // And the TV's progress is on the phone, which asks nothing of the TV: this
  // is what the TV left on the server by itself.
  await until('the TV leaves its position on the server', () async {
    await phone.cloud!.sync();
    final progress = await phone.progress.get(_film(1005));
    return (progress?.positionSeconds ?? 0) >= 150;
  }, seconds: 40);
  check(true, 'the phone knows how far the TV got');
  await step('sync at home', phone.link.syncAll);
  router.go('/');
  await wait(4);
  await shot('14-home-again');
  final home = await container.read(homeDataProvider.future);
  check(home?.continueWatching.firstOrNull?.progress.contentKey == _film(1005),
      'the film the phone sent is first in Continue Watching on the TV');

  // Live, and zapping.
  router.go('/live');
  await wait(4);
  await shot('15-live');
}

/// A TV that only pretends to play.
class _PretendPlayer implements RemotePlayer {
  _PretendPlayer(this.request);

  final PlayerRequest request;
  var playing = true;
  var position = 65;
  var stopped = false;

  @override
  RemoteStatus get remoteStatus => RemoteStatus(
        title: request.startItem.title,
        contentKey: request.startItem.contentKey,
        playing: playing,
        positionSeconds: position,
        durationSeconds: 240,
      );
  @override
  void remotePlay() => playing = true;
  @override
  void remotePause() => playing = false;
  @override
  void remoteSeek(Duration to) => position = to.inSeconds;
  @override
  void remoteStop() => stopped = true;
}

Future<void> _walkPhone(
    WidgetTester tester, ProviderContainer container, FakeDevice tv) async {
  final router = container.read(appRouterProvider);
  final accounts = container.read(accountRepositoryProvider);
  await step('save the account', () => accounts.saveAccount(_account));
  await step('make it active', () => accounts.setActiveAccount(_account.id));
  container.invalidate(accountsProvider);
  container.invalidate(activeAccountProvider);
  await _waitForCatalogue(container);
  container.invalidate(activeHasLiveProvider);
  container.invalidate(activeHasSeriesProvider);

  router.go('/');
  await wait(4);
  await shot('02-home');
  router.go('/movies');
  await wait(4);
  await shot('03-movies');

  router.go('/search');
  await wait(2);
  await tester.enterText(find.byType(TextField).first, 'bunny');
  await wait(4);
  await shot('04-search');
  check(find.text('Big Buck Bunny').evaluate().length == 1,
      'search lists a film once');
  check(shows('9 other versions'), 'and says there are other versions');

  await tester.tap(find.text('Big Buck Bunny').first);
  await wait(4);
  await shot('05-film');
  check(shows('English'), 'the film page names the version');
  await tester.tap(find.textContaining('9 other versions').first);
  await wait(2);
  await shot('06-versions');
  check(shows('Dutch') && shows('Turkish'), 'the other versions are listed');
  await tester.tapAt(const Offset(10, 60));
  await wait(1);

  // Pair with a TV, by typing its code.
  final host = LanPairingHost();
  await step(
      'open pairing on the TV',
      () async => host.start((
            id: 'the-tv',
            name: 'Living room TV',
            linkPort: await tv.link.listen(),
          )));
  final received = host.received;
  router.push('/pair/send');
  await wait(3);
  await tester.enterText(find.byType(TextField).first, host.code);
  await wait(1);
  await tester.tap(find.text('Send to TV'));
  final result = await step('pair', () => received);
  await tv.state.merge(result.payload.state, pairing: true);
  await tv.cloud!.adopt(result.payload.cloud);
  await tv.link.addPeer(result.phone);
  await host.close();
  await wait(4);
  await shot('07-paired');
  check(shows('Paired with Living room TV'), 'the phone says it is paired');
  check((await tv.accounts.getAccounts()).length == 1,
      'the TV has the playlist');
  await tester.tap(find.text('Done'));
  await wait(2);

  // Play on the TV with the cast button.
  _PretendPlayer? player;
  tv.link.onPlay = (request) async {
    player = _PretendPlayer(request);
    tv.playback.attach(player!);
  };
  await tester.tap(find.byTooltip('Play on a TV').first);
  await wait(4);
  await shot('08-play-on');
  check(shows('Living room TV'), 'the TV is in the list');
  await tester.tap(find.text('Living room TV').first);
  await until('the TV gets the film', () => player != null);
  await wait(4);
  await shot('09-remote');
  check(shows('Playing on Living room TV'), 'the phone is a remote now');
  await tester.tap(find.byTooltip('Pause').last);
  await until('the pause arrives', () => player!.playing == false, seconds: 15);
  await tester.tap(find.text('Stop casting').first);
  await until('the stop arrives', () => player!.stopped, seconds: 15);
  await wait(2);

  // Watch here for a moment; the TV gets the position by itself.
  await tester.tap(find.textContaining('Play').first);
  await wait(12);
  await shot('10-playing');
  // The controls hide by themselves; a tap brings them back.
  Finder languages() => find.byTooltip('Audio & subtitles');
  await tester.tapAt(tester.getCenter(find.byType(Scaffold).last) +
      const Offset(0, 90));
  await wait(1);
  await tester.tap(languages().last, warnIfMissed: false);
  await wait(2);
  await shot('10-languages');
  check(shows('Dutch') && shows('French'), 'the languages have names');
  check(!shows('Reconnecting'), 'the film just plays');
  if (shows('French')) {
    await tester.tap(find.text('French').first);
    await wait(1);
    await WidgetsBinding.instance.handlePopRoute();
    await wait(7);
    await shot('10-picture-subtitle');
  }
  await until('the TV hears about it', () async {
    final progress = await tv.progress.get(_film(1005));
    return (progress?.positionSeconds ?? 0) > 0;
  }, seconds: 60);
  router.pop();
  await wait(3);
  router.push('/settings/page/devices');
  await wait(3);
  await shot('11-devices');
  check(shows('Living room TV'), 'the TV is listed in settings');
  check(shows('Sync when a device is off'), 'and so is the sync server');
  router.pop();
  await wait(1);
  final peers = await container.read(linkStoreProvider).peers();
  check(peers.any((LinkPeer p) => p.lastSyncAt != null), 'it has synced');

  // The phone goes in a pocket. A film is watched on the TV, and the TV is
  // turned off. Then the phone is opened again.
  router.go('/');
  await wait(2);
  final app = WidgetsBinding.instance;
  for (final state in [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
  ]) {
    app.handleAppLifecycleStateChanged(state);
  }
  await tv.progress.savePosition(
      contentKey: _film(1015), positionSeconds: 123, durationSeconds: 240);
  await step('the TV syncs', tv.cloud!.sync);
  await tv.link.stopListening();
  await wait(3);
  for (final state in [
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ]) {
    app.handleAppLifecycleStateChanged(state);
  }
  await until('the phone picks up what the TV played', () async {
    final home = await container.read(homeDataProvider.future);
    final first = home?.continueWatching.firstOrNull?.progress;
    return first?.contentKey == _film(1015) && first?.positionSeconds == 123;
  }, seconds: 40);
  check(true, 'the phone knows, with the TV off');
  await wait(2);
  await shot('12-tv-is-off');
  check(shows('Sintel'), 'and shows it');
}
