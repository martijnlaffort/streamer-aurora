import 'package:dawnplayer/data/cloud/cloud_api.dart';
import 'package:dawnplayer/data/cloud/cloud_sync.dart';
import 'package:dawnplayer/data/link/link_service.dart';
import 'package:dawnplayer/data/link/link_store.dart';
import 'package:dawnplayer/data/link/remote_playback.dart';
import 'package:dawnplayer/data/link/shared_state.dart';
import 'package:dawnplayer/data/repositories/account_repository.dart';
import 'package:dawnplayer/data/repositories/catalog_overrides_repository.dart';
import 'package:dawnplayer/data/repositories/favorites_repository.dart';
import 'package:dawnplayer/data/repositories/preferences_repository.dart';
import 'package:dawnplayer/data/repositories/watch_progress_repository.dart';
import 'package:dawnplayer/data/sync/sync_config.dart' show SyncStateStore;
import 'package:dawnplayer/domain/models/models.dart';

import 'fake_cloud.dart';
import 'test_support.dart';

/// Paired devices kept in memory instead of the platform's secure storage.
class MemoryLinkStore implements LinkStore {
  MemoryLinkStore(this.id);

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

class MemoryStamps implements SyncStateStore {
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

/// A second device in the same process: its own database, settings, clock and
/// link. What a phone is to a TV under test, or the other way round.
class FakeDevice {
  FakeDevice(String id, {required this.clock, this.cloudUrl})
      : store = MemoryLinkStore(id);

  /// Null for a version of the app that only knows the home network.
  final String? cloudUrl;
  final cloudStore = MemoryCloudStore();
  bool playing = false;
  final MemoryLinkStore store;
  final DateTime Function() clock;
  final db = createTestDb();
  final stamps = MemoryStamps();
  final playback = RemotePlayback();

  late final accounts =
      AccountRepository(db: db, credentials: InMemoryCredentialStore());
  late final progress = WatchProgressRepository(db: db, clock: clock);
  late final favorites = FavoritesRepository(db: db, clock: clock);
  late final overrides = CatalogOverridesRepository(db: db, clock: clock);
  late final preferences = PreferencesRepository(db: db);
  late final state = SharedState(
    accounts: accounts,
    progress: progress,
    favorites: favorites,
    overrides: overrides,
    preferences: preferences,
    stamps: stamps,
  );
  late final CloudSync? cloud = switch (cloudUrl) {
    null => null,
    final url => CloudSync(
        store: cloudStore,
        api: CloudApi(baseUrl: url),
        state: state,
        isPlaying: () => playing,
        clock: clock,
      ),
  };
  late final link = LinkService(
    cloud: cloud,
    store: store,
    state: state,
    playback: playback,
    clock: clock,
    localPrefixes: () async => [],
  );

  Future<void> setPreferences(Preferences value) async {
    await preferences.save(value);
    stamps.preferences = clock();
  }

  Future<void> dispose() async {
    await link.dispose();
    await cloud?.dispose();
    await db.close();
  }
}
