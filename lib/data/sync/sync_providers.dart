import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models/models.dart';
import '../cloud/cloud_providers.dart';
import '../link/link_providers.dart';
import '../providers.dart';
import 'http_sync_backends.dart';
import 'playback_activity.dart';
import 'sync_config.dart';
import 'sync_service.dart';
import 'sync_trigger.dart';

final syncConfigStoreProvider =
    Provider<SyncConfigStore>((ref) => SyncConfigStore());

/// Current sync config. Invalidate after saving.
final syncConfigProvider = FutureProvider<SyncConfig>(
    (ref) => ref.watch(syncConfigStoreProvider).read());

/// A [SyncService] wired to the configured backend, or null when sync is off
/// or unconfigured.
final syncServiceProvider = FutureProvider<SyncService?>((ref) async {
  final config = await ref.watch(syncConfigProvider.future);
  if (!config.isConfigured) return null;

  final baseUrl = config.baseUrl!;
  final token = config.token!;
  final catalog = ref.watch(catalogRepositoryProvider);
  // One clock for the whole reconcile: every backend feeds it the server's own
  // time, and every LWW stamp is written against the correction it learns.
  final clock = ref.watch(serverClockProvider);
  return SyncService(
    progressRepo: ref.watch(watchProgressRepositoryProvider),
    preferencesRepo: ref.watch(preferencesRepositoryProvider),
    favoritesRepo: ref.watch(favoritesRepositoryProvider),
    progress: HttpProgressSyncBackend(baseUrl: baseUrl, token: token, clock: clock),
    preferences: HttpPreferencesSyncBackend(baseUrl: baseUrl, token: token, clock: clock),
    favorites: HttpFavoritesSyncBackend(baseUrl: baseUrl, token: token, clock: clock),
    accountsRepo: ref.watch(accountRepositoryProvider),
    accounts: HttpAccountSyncBackend(baseUrl: baseUrl, token: token, clock: clock),
    overridesRepo: ref.watch(catalogOverridesRepositoryProvider),
    overrides: HttpOverridesSyncBackend(baseUrl: baseUrl, token: token, clock: clock),
    configStore: ref.watch(syncConfigStoreProvider),
    clock: clock.now,
    // Tag outgoing episode progress with its series id, resolved from the
    // local catalogue (the episode is cached here — it was watched here).
    resolveSeriesId: (episodeId) async {
      final account = await ref.read(activeAccountProvider.future);
      if (account == null) return null;
      final episode = await catalog.episodeById(account, episodeId);
      return episode?.seriesId;
    },
  );
});

/// Saves settings that follow the viewer from device to device.
///
/// Every screen that changes one goes through here: the stamp is what makes the
/// change win on the other devices, and a screen that saved without it saw its
/// change undone by the next sync.
final savePreferencesProvider =
    Provider<Future<void> Function(Preferences)>((ref) => (updated) async {
          await ref.read(preferencesRepositoryProvider).save(updated);
          await ref
              .read(syncConfigStoreProvider)
              .setPreferencesChangedAt(ref.read(serverClockProvider).now());
          ref.invalidate(preferencesProvider);
          ref.read(syncTriggerProvider).ping();
        });

/// Brings this device up to date with everything there is to sync with. Null
/// when there is nothing. The single entry point for every automatic trigger
/// (launch, resume, background, after a change, periodic — see the app-level
/// coordinator, which takes the two halves one at a time).
Future<SyncResult?> runSync(WidgetRef ref) async {
  final away = await syncWithServers(ref);
  final home = await syncWithPaired(ref);
  return away == null ? home : (home == null ? away : away.combine(home));
}

/// The half that works wherever this device is: what paired devices left on the
/// server for each other, and the viewer's own sync server for the few who run
/// one.
Future<SyncResult?> syncWithServers(WidgetRef ref) async {
  final cloud = ref.read(cloudSyncProvider);
  // Devices paired by a version that did not have this yet. The side that
  // calls starts it, and tells the other when they meet.
  if ((await ref.read(linkServiceProvider).peers()).any((p) => p.canCall)) {
    await cloud.ensure();
  }
  var result = await cloud.sync();
  final own = await ref.read(syncServiceProvider.future);
  if (own != null) {
    final reconciled = await own.reconcile();
    result = result == null ? reconciled : result.combine(reconciled);
  }
  return result == null ? null : applySyncResult(ref, result);
}

/// The half that needs the other device to be on, in the same house. Takes a
/// while when it is not: it has to be looked for.
Future<SyncResult?> syncWithPaired(WidgetRef ref) async {
  final link = ref.read(linkServiceProvider);
  if (!(await link.peers()).any((p) => p.canCall)) return null;
  return applySyncResult(ref, await link.syncAll());
}

/// Makes the app show what a sync changed. Refreshes data-layer providers whose
/// contents changed and fetches titles the changes refer to; UI callers
/// invalidate their own view providers (e.g. Home) afterwards.
Future<SyncResult> applySyncResult(WidgetRef ref, SyncResult result) async {
  // Invalidate ONLY what the reconcile actually changed. These providers are
  // dependencies of Home, My List, the Live list and the category filters, so
  // invalidating them on every 2-minute cycle sent all of those into
  // `isReloading` — and `AsyncValue.when` shows its loading branch on a
  // reload, which is exactly the "screen refreshes itself" the user saw.
  if (result.preferencesChanged) ref.invalidate(preferencesProvider);
  if (result.accountsChanged) {
    // A playlist synced in from another device is a new account row; refresh
    // the account providers so it shows up (and so the read below sees any
    // active account the reconcile just adopted on a fresh device).
    ref.invalidate(accountsProvider);
    ref.invalidate(activeAccountProvider);
  }
  // A synced content key only shows in Continue Watching / My List once the
  // title it points at is in the local catalogue. History synced from
  // ANOTHER device references titles this one has never browsed, so pull
  // those in now — off Home's critical path, since sync runs after the first
  // frame. Home renders from cache immediately and is invalidated by the
  // caller once this returns. Best-effort; a title the panel dropped just
  // stays unresolved.
  final account = await ref.read(activeAccountProvider.future);
  // Never behind a playing video. The reconcile above is a few small requests,
  // but this backfill can be dozens of full series/movie detail fetches, and a
  // long-running series is a big response — enough to compete with the stream
  // on the same connection and surface as buffering. It is pure catch-up, so
  // deferring it to the next sync after playback costs nothing.
  final playing = ref.read(playbackActivityProvider).isPlaying;
  if (account == null || playing) return result;
  final catalog = ref.read(catalogRepositoryProvider);
  final progressRepo = ref.read(watchProgressRepositoryProvider);
  final progress = await progressRepo.recentlyWatched();
  final favorites = await ref.read(favoritesRepositoryProvider).all();
  // Series behind episode progress — the piece that lets a part-watched
  // series reappear in Continue Watching on this device.
  //
  // Taken from the STORED rows, not just from what this pull returned, so a
  // series that failed to fetch (offline, timeout, or past the per-run cap)
  // is retried next sync instead of being lost the moment the watermark
  // moved on. Two properties matter and are easy to get wrong:
  //  * BOUNDED — `progress` is `recentlyWatched()`, already capped, so this
  //    can never grow into an unbounded per-cycle fetch list.
  //  * ORDERED BY RECENCY — a LinkedHashSet preserving that order, because
  //    the backfill takes only the first N. Feeding it an unordered set
  //    starves everything past N forever; ordered, the N it fetches are the
  //    N the rail can actually show.
  // Scoped to the active account: a series id belonging to another playlist
  // would be fetched against the wrong panel, and a miss there would count
  // against the id for the account it IS valid on.
  final orderedSeriesIds = <String>{
    for (final p in progress)
      if (parseContentKey(p.contentKey)?.accountId == account.id) ?p.seriesId,
    ...result.pulledSeriesIds,
  };
  final backfilled = await catalog.ensureTitlesCached(
    account,
    [
      ...progress.map((p) => p.contentKey),
      ...favorites.map((f) => f.$1),
    ],
    extraSeriesIds: orderedSeriesIds,
  );
  // Caching a title is itself a reason to rebuild the rails: the common
  // convergence case is a sync that pulled nothing new but finally resolved
  // a series, and without this the card stays invisible until something
  // unrelated changes.
  return backfilled ? result.withBackfill() : result;
}
