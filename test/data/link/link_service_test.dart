import 'dart:convert';
import 'dart:io';

import 'package:dawnplayer/data/db/app_database.dart';
import 'package:dawnplayer/data/link/link_crypto.dart';
import 'package:dawnplayer/data/link/link_service.dart';
import 'package:dawnplayer/data/link/link_store.dart';
import 'package:dawnplayer/data/link/play_request.dart';
import 'package:dawnplayer/data/link/remote_playback.dart';
import 'package:dawnplayer/data/link/shared_state.dart';
import 'package:dawnplayer/data/repositories/account_repository.dart';
import 'package:dawnplayer/data/repositories/catalog_overrides_repository.dart';
import 'package:dawnplayer/data/repositories/favorites_repository.dart';
import 'package:dawnplayer/data/repositories/preferences_repository.dart';
import 'package:dawnplayer/data/repositories/watch_progress_repository.dart';
import 'package:dawnplayer/data/sync/sync_config.dart' show SyncStateStore;
import 'package:dawnplayer/data/sync/sync_service.dart' show SyncResult;
import 'package:dawnplayer/domain/models/models.dart';
import 'package:dawnplayer/features/player/player_request.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/test_support.dart';

class _MemoryLinkStore implements LinkStore {
  _MemoryLinkStore(this.id);

  final String id;
  final stored = <String, LinkPeer>{};

  @override
  Future<String> deviceId() async => id;
  @override
  Future<List<LinkPeer>> peers() async => stored.values.toList();
  @override
  Future<void> savePeer(LinkPeer peer) async => stored[peer.id] = peer;
  @override
  Future<void> removePeer(String id) async => stored.remove(id);
}

class _MemoryStamps implements SyncStateStore {
  DateTime? preferences;

  @override
  Future<DateTime?> lastSyncAt() async => null;
  @override
  Future<void> setLastSyncAt(DateTime at) async {}
  @override
  Future<DateTime?> preferencesChangedAt() async => preferences;
  @override
  Future<void> setPreferencesChangedAt(DateTime at) async => preferences = at;
}

class _FakePlayer implements RemotePlayer {
  final commands = <String>[];

  @override
  RemoteStatus get remoteStatus => const RemoteStatus(
      title: 'Sintel',
      contentKey: 'acc:movie:1',
      playing: true,
      positionSeconds: 61,
      durationSeconds: 888);
  @override
  void remotePlay() => commands.add('play');
  @override
  void remotePause() => commands.add('pause');
  @override
  void remoteSeek(Duration position) => commands.add('seek ${position.inSeconds}');
  @override
  void remoteStop() => commands.add('stop');
}

/// A whole device: its own database, settings, clock and link.
class _Device {
  _Device(String id, {this.clockError = Duration.zero})
      : store = _MemoryLinkStore(id);

  final _MemoryLinkStore store;
  final Duration clockError;
  final db = createTestDb();
  final stamps = _MemoryStamps();
  final playback = RemotePlayback();
  static DateTime realTime = DateTime.utc(2026, 12, 24, 20);

  DateTime now() => realTime.add(clockError);

  late final accounts =
      AccountRepository(db: db, credentials: InMemoryCredentialStore());
  late final progress = WatchProgressRepository(db: db, clock: now);
  late final favorites = FavoritesRepository(db: db, clock: now);
  late final overrides = CatalogOverridesRepository(db: db, clock: now);
  late final preferences = PreferencesRepository(db: db);
  late final state = SharedState(
    accounts: accounts,
    progress: progress,
    favorites: favorites,
    overrides: overrides,
    preferences: preferences,
    stamps: stamps,
  );
  late final link = LinkService(
    store: store,
    state: state,
    playback: playback,
    clock: now,
    localPrefixes: () async => [],
  );

  Future<void> setPreferences(Preferences value) async {
    await preferences.save(value);
    stamps.preferences = now();
  }

  Future<void> dispose() async {
    await link.dispose();
    await db.close();
  }
}

Account _account(String id, {String server = 'http://panel.example'}) => Account(
      id: id,
      type: AccountType.xtream,
      name: 'Line $id',
      serverUrl: server,
      username: 'user',
      password: 'pw-$id',
      createdAt: DateTime.utc(2026),
      userAgent: 'VLC',
      altHosts: const ['backup.example'],
    );

void main() {
  late _Device phone;
  late _Device tv;

  Future<void> pair() async {
    final key = List<int>.generate(32, (i) => i);
    final port = await tv.link.listen();
    await phone.link.addPeer(LinkPeer(
        id: 'tv', name: 'TV', key: key, host: '127.0.0.1', port: port));
    await tv.link.addPeer(LinkPeer(id: 'phone', name: 'Phone', key: key));
  }

  void later([Duration by = const Duration(minutes: 1)]) =>
      _Device.realTime = _Device.realTime.add(by);

  setUp(() {
    _Device.realTime = DateTime.utc(2026, 12, 24, 20);
    phone = _Device('phone');
    tv = _Device('tv');
  });

  tearDown(() async {
    await phone.dispose();
    await tv.dispose();
  });

  Future<void> watch(_Device device, String key, int position) =>
      device.progress.savePosition(
          contentKey: key, positionSeconds: position, durationSeconds: 1000);

  Future<int?> positionOn(_Device device, String key) async =>
      (await device.progress.get(key))?.positionSeconds;

  Future<void> expectTheSame() async => expect(
      SharedState.digest(await phone.state.collect()),
      SharedState.digest(await tv.state.collect()));

  test('after one sync both devices have what either had', () async {
    await pair();
    await phone.accounts.saveAccount(_account('a'));
    await watch(phone, 'a:movie:1', 100);
    await phone.favorites.toggle('a:movie:1');
    await phone.setPreferences(const Preferences(
        titleLanguage: 'EN', preferredSubtitleLang: 'nl', autoplayNext: false));
    await tv.accounts.saveAccount(_account('b'));
    await watch(tv, 'b:movie:2', 200);

    final result = await phone.link.syncAll();
    expect(result.accountsChanged, isTrue);
    expect(result.pulledProgress, 1);

    final accounts = await tv.accounts.getAccounts();
    expect(accounts.map((a) => a.id), unorderedEquals(['a', 'b']));
    final copied = accounts.firstWhere((a) => a.id == 'a');
    expect(copied.password, 'pw-a');
    expect(copied.userAgent, 'VLC');
    expect(copied.altHosts, ['backup.example']);
    expect(await positionOn(tv, 'a:movie:1'), 100);
    expect(await tv.favorites.isFavorite('a:movie:1'), isTrue);
    final prefs = await tv.preferences.get();
    expect(prefs.titleLanguage, 'EN');
    expect(prefs.preferredSubtitleLang, 'nl');
    expect(prefs.autoplayNext, isFalse);
    expect(await positionOn(phone, 'b:movie:2'), 200);
    await expectTheSame();
  });

  test('the newest edit wins, whichever device made it', () async {
    await pair();
    await phone.accounts.saveAccount(_account('a'));
    await watch(phone, 'a:movie:1', 100);
    await phone.favorites.toggle('a:movie:1');
    await phone.link.syncAll();
    later();
    await watch(tv, 'a:movie:1', 500);
    await tv.favorites.toggle('a:movie:1'); // Taken off My List on the TV.
    await phone.link.syncAll();
    expect(await positionOn(phone, 'a:movie:1'), 500);
    expect(await phone.favorites.isFavorite('a:movie:1'), isFalse);
    later();
    await watch(phone, 'a:movie:1', 700);
    await phone.link.syncAll();
    expect(await positionOn(tv, 'a:movie:1'), 700);
    await expectTheSame();
  });

  test('what was watched away from home arrives, however old', () async {
    await pair();
    await phone.accounts.saveAccount(_account('a'));
    await phone.link.syncAll();
    later();
    await watch(phone, 'a:movie:9', 300); // On the train.
    later(const Duration(hours: 3));
    await watch(tv, 'a:movie:8', 50); // Meanwhile, at home.
    await phone.link.syncAll();
    expect(await positionOn(tv, 'a:movie:9'), 300);
    expect(await positionOn(phone, 'a:movie:8'), 50);
  });

  test('nothing to do is nothing changed', () async {
    await pair();
    await phone.accounts.saveAccount(_account('a'));
    await watch(phone, 'a:movie:1', 100);
    await phone.link.syncAll();
    final changes = <SyncResult>[];
    tv.link.changes.listen(changes.add);
    final again = await phone.link.syncAll();
    expect(again.changedLocally, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(changes, isEmpty);
  });

  test('a TV with a wrong clock neither wins nor loses everything', () async {
    await tv.dispose();
    tv = _Device('tv', clockError: const Duration(days: 400));
    await pair();
    await phone.accounts.saveAccount(_account('a'));
    await watch(tv, 'a:movie:1', 100);
    later();
    await watch(phone, 'a:movie:1', 600);
    await phone.link.syncAll();
    expect(await positionOn(tv, 'a:movie:1'), 600);
    later();
    await watch(tv, 'a:movie:1', 800);
    await phone.link.syncAll();
    expect(await positionOn(phone, 'a:movie:1'), 800);
  });

  test('settings about the screen stay on the screen', () async {
    await pair();
    await tv.preferences.save(const Preferences(
        uiScale: 1.3, audioDelayMs: 80, themeMode: AppThemeMode.light));
    await phone.setPreferences(const Preferences(preferredAudioLang: 'en'));
    await phone.link.syncAll();
    final prefs = await tv.preferences.get();
    expect(prefs.preferredAudioLang, 'en');
    expect(prefs.uiScale, 1.3);
    expect(prefs.audioDelayMs, 80);
    expect(prefs.themeMode, AppThemeMode.light);
  });

  test('a playlist deleted on one device does not come back to it', () async {
    await pair();
    await phone.accounts.saveAccount(_account('a'));
    await phone.link.syncAll();
    await phone.accounts.deleteAccount('a');
    await phone.link.syncAll();
    expect(await phone.accounts.getAccounts(), isEmpty);
  });

  test('a playlist from a file on this device is not sent', () async {
    await pair();
    await phone.accounts
        .saveAccount(_account('f', server: 'dawn-file:playlists/x.m3u'));
    await phone.link.syncAll();
    expect(await tv.accounts.getAccounts(), isEmpty);
  });

  test('a TV that is off is not an error, and is found when it is back',
      () async {
    await pair();
    await phone.accounts.saveAccount(_account('a'));
    await tv.link.stopListening();
    expect((await phone.link.syncAll()).changedLocally, isFalse);
    expect(phone.store.stored, contains('tv'));
    await tv.link.listen();
    await phone.link.syncAll();
    expect(await tv.accounts.getAccounts(), hasLength(1));
  });

  test('a pairing removed on the TV ends on the phone as well', () async {
    await pair();
    await tv.link.removePeer('phone');
    await phone.link.syncAll();
    expect(phone.store.stored, isEmpty);
  });

  test('a stranger gets nothing, and a recorded message works only once',
      () async {
    await pair();
    final port = tv.link.port!;
    Future<(int, Object?)> post(Object body) async {
      final client = HttpClient();
      final request = await client.postUrl(
          Uri.parse('http://127.0.0.1:$port/dawnplayer/link'));
      request.write(jsonEncode(body));
      final response = await request.close();
      final text = await utf8.decodeStream(response);
      client.close();
      return (response.statusCode, text.isEmpty ? null : jsonDecode(text));
    }

    Future<Map<String, dynamic>> message(List<int> key) async => {
          'from': 'phone',
          'box': await LinkCrypto.seal({'do': 'compare', 'id': 'one'}, key,
              'dawnplayer link|phone|tv|ask'),
        };
    expect((await post({'from': 'nobody', 'box': 'x'})).$1, 403);
    expect((await post(await message(List.filled(32, 9)))).$1, 403);
    final real = await message(phone.store.stored['tv']!.key);
    expect((await post(real)).$1, 200);
    expect((await post(real)).$1, 403);
  });

  group('playing on the TV', () {
    PlayerItem episode(int n) => PlayerItem(
          streamRef: StreamRef(
              accountId: 'a',
              type: StreamType.episode,
              streamId: '$n',
              containerExt: 'mkv'),
          title: 'Silent Bay',
          subtitle: 'S1 · E$n',
          contentKey: 'a:episode:$n',
          seriesId: 's',
          season: 1,
          episode: n,
          durationSeconds: 1500,
        );

    test('sends the queue, the place and the playlist it needs', () async {
      await pair();
      await phone.accounts.saveAccount(_account('a'));
      PlayerRequest? received;
      tv.link.onPlay = (request) async => received = request;
      final peer = phone.store.stored['tv']!;
      await phone.link.play(
          peer,
          PlayerRequest(
              queue: [for (var n = 1; n <= 400; n++) episode(n)],
              startIndex: 99,
              resumeFromSeconds: 321));
      expect(await tv.accounts.getAccount('a'), isNotNull);
      expect(received!.startItem.contentKey, 'a:episode:100');
      expect(received!.startItem.streamRef, episode(100).streamRef);
      expect(received!.startItem.episode, 100);
      expect(received!.resumeFromSeconds, 321);
      expect(received!.queue.length, greaterThan(200));
    });

    test('follows and controls the player', () async {
      await pair();
      final peer = phone.store.stored['tv']!;
      expect(await phone.link.status(peer), isNull);
      final player = _FakePlayer();
      tv.playback.attach(player);
      final status = (await phone.link.status(peer))!;
      expect(status.title, 'Sintel');
      expect(status.positionSeconds, 61);
      await phone.link.control(peer, 'pause');
      await phone.link.control(peer, 'seek', position: 90);
      await phone.link.control(peer, 'stop');
      expect(player.commands, ['pause', 'seek 90', 'stop']);
      tv.playback.detach(player);
      await expectLater(
          phone.link.control(peer, 'play'),
          throwsA(isA<LinkException>()
              .having((e) => e.failure, 'failure', LinkFailure.refused)));
    });

    test('says so when the TV cannot be reached', () async {
      await pair();
      await tv.link.stopListening();
      await expectLater(
          phone.link.play(phone.store.stored['tv']!,
              PlayerRequest(queue: [episode(1)])),
          throwsA(isA<LinkException>()
              .having((e) => e.failure, 'failure', LinkFailure.unreachable)));
    });

    test('a request survives the trip unchanged', () {
      final live = PlayerItem(
        streamRef: StreamRef(
            accountId: 'a',
            type: StreamType.live,
            streamId: '5',
            catchupStart: DateTime.utc(2026, 12, 24, 18),
            catchupMinutes: 60),
        title: 'News',
        contentKey: 'a:live:5',
        isLive: true,
        pinnedStream: true,
      );
      final back = playerRequestFromJson(jsonDecode(
          jsonEncode(playerRequestToJson(PlayerRequest(queue: [live])))))!;
      expect(back.startItem.streamRef, live.streamRef);
      expect(back.startItem.isLive, isTrue);
      expect(back.startItem.pinnedStream, isTrue);
      expect(playerRequestFromJson({'queue': []}), isNull);
      expect(playerRequestFromJson('nonsense'), isNull);
    });
  });
}
