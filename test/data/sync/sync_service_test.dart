import 'package:dawnplayer/data/db/app_database.dart';
import 'package:dawnplayer/data/repositories/account_repository.dart';
import 'package:dawnplayer/data/repositories/favorites_repository.dart';
import 'package:dawnplayer/data/repositories/preferences_repository.dart';
import 'package:dawnplayer/data/repositories/sync_backend.dart';
import 'package:dawnplayer/data/repositories/watch_progress_repository.dart';
import 'package:dawnplayer/data/sync/sync_config.dart' show SyncStateStore;
import 'package:dawnplayer/data/sync/sync_service.dart';
import 'package:dawnplayer/domain/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/test_support.dart';

class _FakeProgress implements ProgressSyncBackend {
  List<WatchProgress> remote = [];
  final asked = <DateTime?>[];
  final pushed = <WatchProgress>[];
  @override
  Future<void> push(List<WatchProgress> e) async => pushed.addAll(e);
  @override
  Future<List<WatchProgress>> pullSince(DateTime? since) async {
    asked.add(since);
    return remote;
  }
}

class _FakePrefs implements PreferencesSyncBackend {
  (Preferences, DateTime)? pushed;
  ({Preferences prefs, DateTime updatedAt})? winner;
  @override
  Future<void> push(Preferences p, DateTime at) async => pushed = (p, at);
  @override
  Future<({Preferences prefs, DateTime updatedAt})?> pull() async => winner;
}

class _FakeFavs implements FavoritesSyncBackend {
  List<FavoriteRecord> remote = [];
  final pushed = <FavoriteRecord>[];
  @override
  Future<void> push(List<FavoriteRecord> records) async =>
      pushed.addAll(records);
  @override
  Future<List<FavoriteRecord>> pull() async => remote;
}

class _FakeAccounts implements AccountSyncBackend {
  List<AccountRecord> remote = [];
  final pushed = <AccountRecord>[];
  @override
  Future<void> push(List<AccountRecord> records) async =>
      pushed.addAll(records);
  @override
  Future<List<AccountRecord>> pull() async => remote;
}

class _MemState implements SyncStateStore {
  DateTime? last;
  DateTime? prefs;
  @override
  Future<DateTime?> lastSyncAt() async => last;
  @override
  Future<void> setLastSyncAt(DateTime at) async => last = at;
  @override
  Future<DateTime?> preferencesChangedAt() async => prefs;
  @override
  Future<void> setPreferencesChangedAt(DateTime at) async => prefs = at;
}

void main() {
  late AppDatabase db;
  late DateTime now;
  late WatchProgressRepository progressRepo;
  late PreferencesRepository prefsRepo;
  late FavoritesRepository favRepo;
  late _FakeProgress progress;
  late _FakePrefs prefs;
  late _FakeFavs favs;
  late _MemState state;

  setUp(() {
    now = DateTime.utc(2026, 2, 1, 12);
    db = createTestDb();
    progressRepo = WatchProgressRepository(db: db, clock: () => now);
    prefsRepo = PreferencesRepository(db: db);
    favRepo = FavoritesRepository(db: db, clock: () => now);
    progress = _FakeProgress();
    prefs = _FakePrefs();
    favs = _FakeFavs();
    state = _MemState();
  });

  tearDown(() => db.close());

  SyncService service() => SyncService(
        progressRepo: progressRepo,
        preferencesRepo: prefsRepo,
        favoritesRepo: favRepo,
        progress: progress,
        preferences: prefs,
        favorites: favs,
        configStore: state,
        clock: () => now,
      );

  WatchProgress remoteProgress(String key, int pos, DateTime at) => WatchProgress(
        contentKey: key,
        positionSeconds: pos,
        durationSeconds: 1000,
        updatedAt: at,
        completed: false,
      );

  test('progress last-write-wins: newer remote applied, older ignored, dirty '
      'pushed', () async {
    // Local A edited now (12:00), still dirty.
    await progressRepo.savePosition(
        contentKey: 'acc:movie:A', positionSeconds: 100, durationSeconds: 1000);

    progress.remote = [
      remoteProgress('acc:movie:A', 50, DateTime.utc(2026, 2, 1, 11)), // older
      remoteProgress('acc:movie:B', 200, DateTime.utc(2026, 2, 1, 13)), // newer
    ];

    final result = await service().reconcile();
    expect(result.ok, isTrue);

    // A keeps the newer local value; B is applied from remote.
    expect((await progressRepo.get('acc:movie:A'))!.positionSeconds, 100);
    expect((await progressRepo.get('acc:movie:B'))!.positionSeconds, 200);

    // Only the locally-dirty A is pushed; the freshly-applied B is not.
    expect(progress.pushed.map((e) => e.contentKey), ['acc:movie:A']);
    expect(result.pulledProgress, 1);
    expect(result.pushedProgress, 1);
    expect(state.last, now); // watermark advanced
  });

  test('asks the server for more than what is strictly new', () async {
    // The server filters on when an edit was made. One that arrives late, from
    // a phone that was offline, is older than the last sync here.
    state.last = DateTime.utc(2026, 2, 1, 11);
    final sync = service();
    await sync.reconcile();
    now = now.add(const Duration(minutes: 1));
    await sync.reconcile();
    now = now.add(const Duration(hours: 1));
    await sync.reconcile();
    expect(progress.asked[0], isNull, reason: 'everything, once per launch');
    expect(progress.asked[1], DateTime.utc(2026, 2, 1, 11, 50));
    expect(progress.asked[2], isNull, reason: 'and once an hour');
  });

  test('progress for device files from a not-yet-updated device is ignored',
      () async {
    progress.remote = [
      remoteProgress('local:movie:f1', 300, DateTime.utc(2026, 2, 1, 13)),
      remoteProgress('acc:movie:B', 200, DateTime.utc(2026, 2, 1, 13)),
    ];

    final result = await service().reconcile();
    expect(result.ok, isTrue);
    expect(result.pulledProgress, 1);
    expect(await progressRepo.get('local:movie:f1'), isNull);
    expect((await progressRepo.get('acc:movie:B'))!.positionSeconds, 200);
  });

  test('progress on files from this device stays on this device', () async {
    await progressRepo.savePosition(
        contentKey: 'acc:movie:A', positionSeconds: 100, durationSeconds: 1000);
    await progressRepo.savePosition(
        contentKey: 'local:movie:f1', positionSeconds: 300, durationSeconds: 1000);

    final result = await service().reconcile();
    expect(result.ok, isTrue);
    expect(progress.pushed.map((e) => e.contentKey), ['acc:movie:A']);
    expect(result.pushedProgress, 1);
    // Not left dirty to be re-read on every run.
    expect((await progressRepo.unsyncedEntries()).map((e) => e.contentKey),
        isNot(contains('local:movie:f1')));
    // And its resume point is untouched.
    expect((await progressRepo.get('local:movie:f1'))!.positionSeconds, 300);
  });

  test('preferences: local pushed with its changed-at; server winner applied',
      () async {
    await prefsRepo.save(const Preferences(preferredAudioLang: 'eng'));
    await state.setPreferencesChangedAt(DateTime.utc(2026, 2, 1, 10));
    prefs.winner = (
      prefs: const Preferences(preferredAudioLang: 'nld'),
      updatedAt: DateTime.utc(2026, 2, 1, 14),
    );

    await service().reconcile();

    // Pushed the local prefs with the local changed-at.
    expect(prefs.pushed!.$1.preferredAudioLang, 'eng');
    expect(prefs.pushed!.$2, DateTime.utc(2026, 2, 1, 10));
    // The server's winner is applied and its timestamp recorded.
    expect((await prefsRepo.get()).preferredAudioLang, 'nld');
    expect(state.prefs, DateTime.utc(2026, 2, 1, 14));
  });

  test('favorites LWW: remote add applied, remote tombstone removes local',
      () async {
    await favRepo.toggle('acc:movie:X'); // local add at `now`
    await favRepo.toggle('acc:movie:Z'); // local add at `now`
    favs.remote = [
      // A remote add of Y.
      (contentKey: 'acc:movie:Y', removed: false, addedAt: now, updatedAt: now),
      // A remote removal of Z, newer than the local add — must win.
      (
        contentKey: 'acc:movie:Z',
        removed: true,
        addedAt: now,
        updatedAt: now.add(const Duration(minutes: 1)),
      ),
    ];

    await service().reconcile();

    final local = (await favRepo.all()).map((e) => e.$1).toSet();
    expect(local, contains('acc:movie:X'));
    expect(local, contains('acc:movie:Y'));
    expect(local, isNot(contains('acc:movie:Z'))); // tombstoned away
    // The full local set is pushed for the server to arbitrate LWW.
    expect(favs.pushed.map((r) => r.contentKey), contains('acc:movie:X'));
  });

  test('a playlist deleted here is not adopted back from the server',
      () async {
    final accountsRepo =
        AccountRepository(db: db, credentials: InMemoryCredentialStore());
    final accounts = _FakeAccounts();
    AccountRecord record(String id) => (
          accountId: id,
          type: 'xtream',
          name: 'Playlist $id',
          serverUrl: 'http://panel.example.com',
          username: 'user',
          password: 'pw',
          epgUrl: null,
          updatedAt: now,
        );
    accounts.remote = [record('kept'), record('gone')];
    SyncService withAccounts() => SyncService(
          progressRepo: progressRepo,
          preferencesRepo: prefsRepo,
          favoritesRepo: favRepo,
          progress: progress,
          preferences: prefs,
          favorites: favs,
          configStore: state,
          accountsRepo: accountsRepo,
          accounts: accounts,
          clock: () => now,
        );

    await withAccounts().reconcile();
    expect((await accountsRepo.getAccounts()).map((a) => a.id),
        unorderedEquals(['kept', 'gone']));

    await accountsRepo.deleteAccount('gone');
    await withAccounts().reconcile();
    expect((await accountsRepo.getAccounts()).map((a) => a.id), ['kept']);
  });

  test('reconcile surfaces a backend error instead of throwing', () async {
    final failing = SyncService(
      progressRepo: progressRepo,
      preferencesRepo: prefsRepo,
      favoritesRepo: favRepo,
      progress: _ThrowingProgress(),
      preferences: prefs,
      favorites: favs,
      configStore: state,
      clock: () => now,
    );
    final result = await failing.reconcile();
    expect(result.ok, isFalse);
    expect(result.error, isNotNull);
  });
}

class _ThrowingProgress implements ProgressSyncBackend {
  @override
  Future<void> push(List<WatchProgress> e) async => throw Exception('boom');
  @override
  Future<List<WatchProgress>> pullSince(DateTime? since) async =>
      throw Exception('boom');
}
