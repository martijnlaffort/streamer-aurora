import 'dart:async';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/language/content_language.dart';
import '../core/matching/title_language.dart' show allTitleLanguages;
import '../domain/models/models.dart';
import 'db/app_database.dart';
import 'db/credential_store.dart';
import 'local/local_media_platform.dart';
import 'notifications/reminder_service.dart';
import 'repositories/account_repository.dart';
import 'repositories/artwork_repository.dart';
import 'repositories/catalog_overrides_repository.dart';
import 'repositories/catalog_repository.dart';
import 'repositories/discovery_repository.dart';
import 'repositories/epg_repository.dart';
import 'repositories/favorites_repository.dart';
import 'repositories/outro_hints_repository.dart';
import 'repositories/preferences_repository.dart';
import 'repositories/reminders_repository.dart';
import 'repositories/search_history_repository.dart';
import 'repositories/stream_choice_repository.dart';
import 'repositories/watch_progress_repository.dart';
import 'sources/canon_source.dart';
import 'sources/m3u_source.dart';
import 'sources/playlist_source.dart';
import 'sources/tmdb_source.dart';
import 'sources/xtream_source.dart';
import 'db/account_id_migration.dart';
import 'sync/playback_activity.dart';
import 'sync/server_clock.dart';
import 'sync/sync_trigger.dart';

/// Riverpod wiring for the data layer. The UI depends on these providers and
/// the domain models — never on sources or drift directly (PRD §5).

final appDatabaseProvider = Provider<AppDatabase>((ref) {
  final db = AppDatabase.open();
  ref.onDispose(db.close);
  return db;
});

final credentialStoreProvider =
    Provider<CredentialStore>((ref) => SecureCredentialStore());

/// Builds the right [PlaylistSource] for an account — the single place where
/// account type is dispatched.
final sourceFactoryProvider = Provider<PlaylistSource Function(Account)>((ref) {
  return (account) => switch (account.type) {
        AccountType.xtream => XtreamSource(account: account),
        AccountType.m3u => M3uSource(account: account, epgUrl: account.epgUrl),
      };
});

final accountRepositoryProvider = Provider<AccountRepository>((ref) {
  return AccountRepository(
    db: ref.watch(appDatabaseProvider),
    credentials: ref.watch(credentialStoreProvider),
  );
});

final catalogRepositoryProvider = Provider<CatalogRepository>((ref) {
  return CatalogRepository(
    db: ref.watch(appDatabaseProvider),
    sourceFactory: ref.watch(sourceFactoryProvider),
    // Background refreshes wait while a video plays.
    playback: ref.watch(playbackActivityProvider),
    titleLanguage: () => ref.read(titleLanguageProvider),
  );
});

/// The language films and series are listed in, or null for every version.
///
/// The viewer's choice, else the device's own language. Anything that lists
/// titles watches this as well as the repository, which only reads it.
final titleLanguageProvider = Provider<String?>((ref) {
  final chosen = ref.watch(
      preferencesProvider.select((prefs) => prefs.value?.titleLanguage));
  if (chosen == allTitleLanguages) return null;
  return chosen ?? deviceTitleLanguage();
});

/// The title language that goes with this device's own language.
String deviceTitleLanguage() =>
    contentLanguageOfLocale(PlatformDispatcher.instance.locale.languageCode);

/// Whether the Movies or Series tab also lists the categories in languages the
/// viewer did not choose. Off at every launch: it is a look around, not a
/// setting.
class ShowOtherLanguages extends Notifier<bool> {
  ShowOtherLanguages(this.type);

  final CategoryType type;

  @override
  bool build() {
    // A different source or language starts from its own default.
    ref.watch(activeAccountProvider.select((account) => account.value?.id));
    ref.watch(titleLanguageProvider);
    return false;
  }

  void toggle() => state = !state;
}

final showOtherLanguagesProvider =
    NotifierProvider.family<ShowOtherLanguages, bool, CategoryType>(
        ShowOtherLanguages.new);

/// The film or series categories whose name says they are in a language the
/// viewer did not choose, and that are therefore folded away.
///
/// Empty for live TV, when every version is wanted, when the viewer has set
/// their own list of languages, and when folding would leave nothing: a line
/// without a single category in the viewer's language should not look empty.
List<Category> otherLanguageCategories(
  List<Category> categories, {
  required CategoryType type,
  required String? titleLanguage,
  required bool languagesChosen,
}) {
  if (type == CategoryType.live || titleLanguage == null || languagesChosen) {
    return const [];
  }
  String codeOf(Category c) => detectContentLanguage(c.name).code;
  if (!categories.any((c) => codeOf(c) == titleLanguage)) return const [];
  return [
    for (final c in categories)
      if (codeOf(c) != titleLanguage && codeOf(c) != ContentLanguage.other.code)
        c,
  ];
}

/// How many categories [otherLanguageCategories] folds away right now.
final otherLanguageCountProvider =
    FutureProvider.family<int, CategoryType>((ref, type) async {
  final account = await ref.watch(activeAccountProvider.future);
  if (account == null) return 0;
  final all =
      await ref.watch(catalogRepositoryProvider).categories(account, type);
  final overrides = await ref.watch(catalogOverridesProvider.future);
  return otherLanguageCategories(
    [
      for (final c in all)
        if (!overrides.hiddenCategories.contains(c.id)) c,
    ],
    type: type,
    titleLanguage: ref.watch(titleLanguageProvider),
    languagesChosen: await ref.watch(contentLanguageFilterProvider.future) != null,
  ).length;
});

final epgRepositoryProvider = Provider<EpgRepository>((ref) {
  return EpgRepository(
    db: ref.watch(appDatabaseProvider),
    sourceFactory: ref.watch(sourceFactoryProvider),
    // The full guide download waits while a video plays.
    playback: ref.watch(playbackActivityProvider),
  );
});

// --- Discovery (PRD §8.2 "Popular") -----------------------------------------

final canonSourceProvider = Provider<CanonSource>((ref) => CanonSource());

/// The region used for "popular/new *here*" — the user's explicit choice, else
/// the device locale's country, else NL.
String _resolveRegion(String? configured) {
  if (configured != null && configured.length == 2) return configured;
  final locale = PlatformDispatcher.instance.locale;
  final country = locale.countryCode;
  if (country != null && country.length == 2) return country.toUpperCase();
  return 'NL';
}

/// The resolved discovery region, exposed so the UI can name it ("Top 10 in NL").
final discoveryRegionProvider = Provider<String>((ref) =>
    _resolveRegion(ref.watch(preferencesProvider).value?.discoveryRegion));

final discoveryRepositoryProvider = Provider<DiscoveryRepository>((ref) {
  // Watched, not read: saving a key in Settings must rebuild this so the TMDB
  // rails light up without a restart.
  final prefs = ref.watch(preferencesProvider).value;
  return DiscoveryRepository(
    db: ref.watch(appDatabaseProvider),
    canon: ref.watch(canonSourceProvider),
    tmdbFactory: () {
      final key = prefs?.tmdbApiKey;
      if (key == null || key.isEmpty) return null;
      return TmdbSource(
          apiKey: key, region: _resolveRegion(prefs?.discoveryRegion));
    },
    titleLanguage: () => ref.read(titleLanguageProvider),
  );
});

/// Artwork for titles the panel has no image for. Shares the TMDB key with the
/// discovery rails; with no key configured it simply never finds anything.
final artworkRepositoryProvider = Provider<ArtworkRepository>((ref) {
  final prefs = ref.watch(preferencesProvider).value;
  return ArtworkRepository(
    ref.watch(appDatabaseProvider),
    () {
      final key = prefs?.tmdbApiKey;
      if (key == null || key.isEmpty) return null;
      return TmdbSource(
          apiKey: key, region: _resolveRegion(prefs?.discoveryRegion));
    },
  );
});

/// Poster for a title the panel gave us none for, or null. Resolved lazily by
/// the card that needs it, so nothing is fetched for titles never scrolled to.
final artworkProvider = FutureProvider.autoDispose
    .family<String?, ArtworkQuery>((ref, query) async {
  // Keep a resolved poster around briefly so scrolling a rail back and forth
  // does not re-read for every rebuild.
  final link = ref.keepAlive();
  Timer(const Duration(minutes: 5), link.close);
  return ref.watch(artworkRepositoryProvider).posterFor(
        name: query.name,
        year: query.year,
        isSeries: query.isSeries,
      );
});

/// Identity of an artwork lookup — value equality so the family caches.
class ArtworkQuery {
  const ArtworkQuery(
      {required this.name, required this.isSeries, this.year});

  final String name;
  final int? year;
  final bool isSeries;

  @override
  bool operator ==(Object other) =>
      other is ArtworkQuery &&
      other.name == name &&
      other.year == year &&
      other.isSeries == isSeries;

  @override
  int get hashCode => Object.hash(name, year, isSeries);
}

final watchProgressRepositoryProvider = Provider<WatchProgressRepository>(
    (ref) => WatchProgressRepository(
          db: ref.watch(appDatabaseProvider),
          clock: ref.watch(serverClockProvider).now,
          onChanged: () => ref.read(syncTriggerProvider).ping(),
        ));

/// Playlist and subtitle pickers, and playlists opened in Dawn Player from
/// elsewhere.
final localMediaPlatformProvider =
    Provider<LocalMediaPlatform>((ref) => MethodChannelLocalMedia());

/// Whether the active source carries live streams at all.
///
/// The Live tab (and its guide) only appears when it does: a library of films
/// and files has nothing to put there, and an empty Live tab reads as the app
/// being for something the user never added.
final activeHasLiveProvider = FutureProvider<bool>((ref) async {
  final account = await ref.watch(activeAccountProvider.future);
  if (account == null) return false;
  final catalog = ref.watch(catalogRepositoryProvider);
  try {
    if ((await catalog.cacheStats(account)).channels > 0) return true;
    return (await catalog.categories(account, CategoryType.live)).isNotEmpty;
  } on Object {
    // Offline with nothing cached: no evidence of live streams, so no tab. It
    // appears as soon as a fetch finds some.
    return false;
  }
});

/// Whether the active source carries series at all — the Series tab's
/// counterpart to [activeHasLiveProvider]. A playlist of films has no
/// episodes, and a Series tab that is always empty is a dead end.
final activeHasSeriesProvider = FutureProvider<bool>((ref) async {
  final account = await ref.watch(activeAccountProvider.future);
  if (account == null) return false;
  final catalog = ref.watch(catalogRepositoryProvider);
  try {
    if ((await catalog.cacheStats(account)).series > 0) return true;
    return (await catalog.categories(account, CategoryType.series)).isNotEmpty;
  } on Object {
    return false;
  }
});

final preferencesRepositoryProvider = Provider<PreferencesRepository>(
    (ref) => PreferencesRepository(db: ref.watch(appDatabaseProvider)));

final favoritesRepositoryProvider = Provider<FavoritesRepository>(
    (ref) => FavoritesRepository(
          db: ref.watch(appDatabaseProvider),
          clock: ref.watch(serverClockProvider).now,
          onChanged: () => ref.read(syncTriggerProvider).ping(),
        ));

/// The user's size multiplier. Text scales through MediaQuery in [DawnPlayerApp];
/// posters and rails are laid out in logical pixels, so they read this instead.
final uiScaleProvider = Provider<double>(
    (ref) => ref.watch(preferencesProvider).value?.uiScale ?? 1.0);

/// Whether the Live list collapses a line's per-quality duplicates.
///
/// Read from one place because the channel list, the channel COUNT and zapping
/// must all agree: if the list is collapsed and zapping is not, channel-up
/// steps through rows the user cannot see.
final groupChannelVariantsProvider = Provider<bool>((ref) =>
    ref.watch(preferencesProvider).value?.groupChannelVariants ?? true);

final streamChoiceRepositoryProvider = Provider<StreamChoiceRepository>(
    (ref) => StreamChoiceRepository(db: ref.watch(appDatabaseProvider)));

final outroHintsRepositoryProvider = Provider<OutroHintsRepository>(
    (ref) => OutroHintsRepository(db: ref.watch(appDatabaseProvider)));

final remindersRepositoryProvider = Provider<RemindersRepository>(
    (ref) => RemindersRepository(db: ref.watch(appDatabaseProvider)));

/// Owns the OS alarms behind programme reminders.
final reminderServiceProvider = Provider<ReminderService>((ref) {
  final service =
      ReminderService(repository: ref.watch(remindersRepositoryProvider));
  ref.onDispose(service.dispose);
  return service;
});

/// Reminders still ahead of now, for the Reminders screen.
final upcomingRemindersProvider = FutureProvider<List<Reminder>>((ref) =>
    ref.watch(remindersRepositoryProvider).upcoming(DateTime.now().toUtc()));

/// Whether a specific programme already has a reminder — drives the guide's
/// set/cancel toggle.
final hasReminderProvider =
    FutureProvider.family<bool, String>((ref, id) async {
  // Depend on the list so setting one updates every open sheet.
  ref.watch(upcomingRemindersProvider);
  return ref.watch(remindersRepositoryProvider).exists(id);
});

/// The clock every cross-device timestamp is written against.
///
/// One instance for the whole app: the correction is learned once per sync and
/// has to apply to every repository that stamps something another device will
/// compare, or the devices disagree among themselves.
final serverClockProvider = Provider<ServerClock>((ref) => ServerClock());

final catalogOverridesRepositoryProvider =
    Provider<CatalogOverridesRepository>((ref) => CatalogOverridesRepository(
          db: ref.watch(appDatabaseProvider),
          clock: ref.watch(serverClockProvider).now,
          // Pings the sync coordinator only. Invalidating the overrides
          // provider from here is what created a top-level provider cycle
          // before; call sites still do that themselves.
          onChanged: () => ref.read(syncTriggerProvider).ping(),
        ));

/// The active account's hidden / renamed / reordered categories and channels.
final catalogOverridesProvider = FutureProvider<CatalogOverrides>((ref) async {
  final account = await ref.watch(activeAccountProvider.future);
  if (account == null) return CatalogOverrides.empty;
  return ref.watch(catalogOverridesRepositoryProvider).forAccount(account.id);
});

/// Categories for one slice as the user wants to see them: the content-language
/// filter applied, then their own hiding, renaming and ordering.
///
/// Shared by the Live, Movies and Series tabs so the three cannot drift apart.
Future<List<Category>> visibleCategories(Ref ref, CategoryType type) async {
  final account = await ref.watch(activeAccountProvider.future);
  if (account == null) return const [];
  final all = await ref.watch(catalogRepositoryProvider).categories(account, type);
  final enabled = await ref.watch(contentLanguageFilterProvider.future);
  final byLanguage = enabled == null
      ? all
      : [
          for (final c in all)
            if (enabled.contains(detectContentLanguage(c.name).code)) c,
        ];
  final overrides = await ref.watch(catalogOverridesProvider.future);
  // The viewer's own language first; the others are one button away at the
  // end of the list, and in search.
  final others = otherLanguageCategories(
    byLanguage,
    type: type,
    titleLanguage: ref.watch(titleLanguageProvider),
    languagesChosen: enabled != null,
  ).toSet();
  final showOthers = others.isNotEmpty &&
      ref.watch(showOtherLanguagesProvider(type));
  final listed = others.isEmpty
      ? byLanguage
      : [
          for (final c in byLanguage)
            if (!others.contains(c)) c,
          if (showOthers) ...others,
        ];
  if (overrides.isEmpty) return listed;
  final visible =
      overrides.applyToCategories(listed, idOf: (Category c) => c.id);
  return [
    for (final c in visible)
      Category(
        id: c.id,
        accountId: c.accountId,
        type: c.type,
        name: overrides.categoryName(c.id, c.name),
        sortOrder: c.sortOrder,
      ),
  ];
}

final searchHistoryRepositoryProvider = Provider<SearchHistoryRepository>(
    (ref) => SearchHistoryRepository(db: ref.watch(appDatabaseProvider)));

/// Recent search terms, newest first. Invalidate after recording/clearing.
final recentSearchesProvider = FutureProvider<List<String>>(
    (ref) => ref.watch(searchHistoryRepositoryProvider).recent());

/// Runs the timestamp-id → stable-id rewrite exactly once per launch.
///
/// Every account read goes through this first. That ordering is the whole
/// point: if anything resolved an account before the rewrite, it would cache
/// the old id and then write content keys under a prefix that is about to stop
/// existing.
final accountIdMigrationProvider = FutureProvider<int>((ref) async {
  return AccountIdMigration(
    db: ref.watch(appDatabaseProvider),
    credentials: ref.watch(credentialStoreProvider),
  ).run();
});

/// All saved accounts. Invalidate after add/delete.
final accountsProvider = FutureProvider<List<Account>>((ref) async {
  await ref.watch(accountIdMigrationProvider.future);
  return ref.watch(accountRepositoryProvider).getAccounts();
});

/// The account the UI is showing. Invalidate after switching.
final activeAccountProvider = FutureProvider<Account?>((ref) async {
  await ref.watch(accountIdMigrationProvider.future);
  return ref.watch(accountRepositoryProvider).getActiveAccount();
});

/// Global playback preferences. Invalidate after saving.
final preferencesProvider = FutureProvider<Preferences>(
    (ref) => ref.watch(preferencesRepositoryProvider).get());

// --- Content-language filter (PRD §8.3) ------------------------------------

/// The set of [ContentLanguage] codes to show, or `null` when the filter is
/// off (unconfigured, or every language enabled) → show everything.
final contentLanguageFilterProvider = FutureProvider<Set<String>?>((ref) async {
  final prefs = await ref.watch(preferencesProvider.future);
  final codes = prefs.contentLanguages;
  if (codes == null || codes.isEmpty) return null;
  return codes.toSet();
});

/// Category IDs of [type] whose detected language is enabled, or `null` when
/// the filter is off (→ no restriction). Drives filtering of the unscoped
/// title lists (Home rails, the "All" grids).
final allowedCategoryIdsProvider =
    FutureProvider.family<Set<String>?, CategoryType>((ref, type) async {
  final enabled = await ref.watch(contentLanguageFilterProvider.future);
  final overrides = await ref.watch(catalogOverridesProvider.future);
  final account = await ref.watch(activeAccountProvider.future);
  if (account == null) return null;
  final cats =
      await ref.watch(catalogRepositoryProvider).categories(account, type);
  final folded = ref.watch(showOtherLanguagesProvider(type))
      ? const <Category>{}
      : otherLanguageCategories(
          cats,
          type: type,
          titleLanguage: ref.watch(titleLanguageProvider),
          languagesChosen: enabled != null,
        ).toSet();
  // Null means "no restriction", which is only true when neither the language
  // filter, nor the viewer's language, nor a hidden category is narrowing
  // things.
  if (enabled == null &&
      folded.isEmpty &&
      overrides.hiddenCategories.isEmpty) {
    return null;
  }
  return {
    for (final c in cats)
      if (!overrides.hiddenCategories.contains(c.id) &&
          !folded.contains(c) &&
          (enabled == null ||
              enabled.contains(detectContentLanguage(c.name).code)))
        c.id,
  };
});

/// Languages present across the active account's categories, with how many
/// categories fall in each — powers the Settings picker. Sorted by size, with
/// "Other" pinned last.
final availableContentLanguagesProvider =
    FutureProvider<List<({ContentLanguage lang, int count})>>((ref) async {
  final account = await ref.watch(activeAccountProvider.future);
  if (account == null) return const [];
  final catalog = ref.watch(catalogRepositoryProvider);
  final counts = <String, int>{};
  final labels = <String, String>{};
  for (final type in CategoryType.values) {
    for (final category in await catalog.categories(account, type)) {
      final lang = detectContentLanguage(category.name);
      counts[lang.code] = (counts[lang.code] ?? 0) + 1;
      labels[lang.code] = lang.label;
    }
  }
  final result = [
    for (final entry in counts.entries)
      (lang: ContentLanguage(entry.key, labels[entry.key]!), count: entry.value)
  ];
  result.sort((a, b) {
    if (a.lang.code == ContentLanguage.other.code) return 1;
    if (b.lang.code == ContentLanguage.other.code) return -1;
    return b.count.compareTo(a.count);
  });
  return result;
});
