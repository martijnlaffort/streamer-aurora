import 'dart:async';
import 'dart:io' show FileSystemException;
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/platform/television.dart';
import 'core/router/app_router.dart';
import 'data/cloud/cloud_providers.dart';
import 'data/account_warmup.dart';
import 'data/local/local_media_platform.dart';
import 'data/local/playlist_files.dart';
import 'data/notifications/reminder_service.dart';
import 'features/player/player_request.dart';
import 'core/theme/app_colors.dart';
import 'core/theme/app_theme.dart';
import 'data/providers.dart';
import 'data/link/link_providers.dart';
import 'data/link/link_service.dart';
import 'data/link/remote_playback.dart';
import 'data/sources/playlist_source.dart' show SourceException;
import 'data/sync/sync_providers.dart';
import 'data/sync/sync_service.dart' show SyncResult;
import 'domain/models/models.dart'
    show Account, AppThemeMode, Preferences, StreamRef, StreamType, contentKeyFor;
import 'data/sync/sync_trigger.dart';
import 'features/home/home_providers.dart';
import 'features/live/live_providers.dart' show favoriteChannelsProvider;
import 'l10n/app_localizations.dart';
import 'features/movies/movies_providers.dart'
    show isFavoriteProvider, progressProvider;
import 'features/series/series_providers.dart' show seriesProgressProvider;

class DawnPlayerApp extends ConsumerStatefulWidget {
  const DawnPlayerApp({super.key});

  @override
  ConsumerState<DawnPlayerApp> createState() => _DawnPlayerAppState();
}

/// Owns automatic sync. There is no "Sync now" button by design — the whole
/// point is that watching something or editing My List on any device shows up
/// on the others without the user thinking about it. Four triggers, all funnel
/// through one guarded [_sync]:
///
///  - **launch** and **resume**: pull changes made on other devices;
///  - **background**: push what changed this session before foreground is lost
///    (so stopping an episode and picking up another device Just Works, also
///    when this one is off by then);
///  - **on local change** (debounced): the responsive path — a saved position
///    or a toggled favourite reaches the other devices within seconds;
///  - **periodic** while foregrounded: a safety net for long sessions and for
///    changes arriving from another device mid-session.
class _DawnPlayerAppState extends ConsumerState<DawnPlayerApp>
    with WidgetsBindingObserver {
  Timer? _debounce;
  Timer? _periodic;
  bool _syncing = false;

  /// A change came in while a sync was running, which may have missed it.
  bool _syncAgain = false;

  /// When the oldest change that has not been synced was made.
  DateTime? _changedSince;

  /// Both grabbed once: `ref` can no longer be used in [dispose].
  late final SyncTrigger _trigger = ref.read(syncTriggerProvider);
  late final LinkService _link = ref.read(linkServiceProvider);
  StreamSubscription<SyncResult>? _linkChanges;
  StreamSubscription<String>? _reminderTaps;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _trigger.addListener(_onLocalChange);
      _sync();
      _periodic = Timer.periodic(const Duration(minutes: 1), (_) => _sync());
      // For the device that paired phones call: start answering again, show
      // what they change, and play what they send.
      _link.onPlay = _playFromPhone;
      _linkChanges = _link.changes.listen(_onLinkChange);
      unawaited(_link.resume().catchError((Object e) {
        debugPrint('[dawn] cannot answer paired devices: $e');
      }));
      unawaited(_startReminders());
      _openedFiles = ref
          .read(localMediaPlatformProvider)
          .openedPlaylists
          .listen(_onOpenedPlaylist);
    });
  }

  StreamSubscription<LocalMediaPick>? _openedFiles;

  /// A playlist file opened in Dawn Player from elsewhere — Files, "Open
  /// with" — including the one that launched the app. Opens the add-playlist
  /// form with it filled in.
  Future<void> _onOpenedPlaylist(LocalMediaPick pick) async {
    if (!mounted) return;
    final String location;
    try {
      location = await importPlaylistFile(pick);
    } on FileSystemException catch (e) {
      debugPrint('[dawn] could not import an opened playlist: $e');
      return;
    }
    if (!mounted) return;
    await ref.read(appRouterProvider).push('/accounts/add', extra: location);
  }

  /// Re-arms pending reminders and listens for taps on the ones that fire.
  ///
  /// Restoring at every launch is not belt-and-braces: Android clears scheduled
  /// alarms on reboot and on some app updates, so the stored rows — not the OS
  /// — are the source of truth for what is still due.
  Future<void> _startReminders() async {
    final service = ref.read(reminderServiceProvider);
    if (!ReminderService.isSupported) return;
    await service.restoreAll();
    _reminderTaps = service.taps.listen(_openReminderChannel);
    // A reminder tapped while the app was not running: the stream above only
    // carries taps that arrive with it already listening.
    final launch = await service.launchPayload();
    if (launch != null) await _openReminderChannel(launch);
  }

  Future<void> _openReminderChannel(String channelId) async {
    final account = await ref.read(activeAccountProvider.future);
    if (account == null || !mounted) return;
    final channel =
        await ref.read(catalogRepositoryProvider).channelById(account, channelId);
    if (channel == null || !mounted) return;
    ref.read(appRouterProvider).push(
          '/player',
          extra: PlayerRequest(queue: [
            PlayerItem(
              streamRef: StreamRef(
                accountId: channel.accountId,
                type: StreamType.live,
                streamId: channel.id,
              ),
              title: channel.displayName,
              contentKey: contentKeyFor(
                accountId: channel.accountId,
                type: StreamType.live,
                id: channel.id,
              ),
              isLive: true,
            ),
          ]),
        );
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _periodic?.cancel();
    _reminderTaps?.cancel();
    _openedFiles?.cancel();
    _linkChanges?.cancel();
    _link.onPlay = null;
    _trigger.removeListener(_onLocalChange);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  static const _quiet = Duration(seconds: 6);
  static const _longestWait = Duration(seconds: 20);

  /// A local write happened. The player saves a position every few seconds, so
  /// collapse a burst into one push rather than syncing on every tick.
  ///
  /// But not for ever. The timer used to start over at every change, and the
  /// player saves every five seconds, so during a film it never ran out: the
  /// other device only heard about it from the periodic sync.
  void _onLocalChange() {
    final now = DateTime.now();
    final since = _changedSince ??= now;
    final left = _longestWait - now.difference(since);
    _debounce?.cancel();
    _debounce = Timer(
        left < _quiet ? (left.isNegative ? Duration.zero : left) : _quiet,
        _sync);
  }

  /// A paired phone sent something. Shown the same way as a sync of our own.
  Future<void> _onLinkChange(SyncResult change) async {
    try {
      final result = await applySyncResult(ref, change);
      if (mounted) _showChanges(result);
    } on Object catch (e) {
      debugPrint('[dawn] could not show a synced change: $e');
    }
  }

  /// Plays what a paired phone sent, replacing whatever is playing.
  Future<void> _playFromPhone(PlayerRequest request) async {
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      throw const SourceException('Open Dawn Player on the TV first.');
    }
    final accounts = ref.read(accountRepositoryProvider);
    final wanted = request.startItem.streamRef.accountId;
    if (await accounts.getAccount(wanted) == null) {
      throw const SourceException(
          'The TV does not have this playlist. Open Dawn Player on both for a '
          'moment and try again.');
    }
    // The player builds its address from the active playlist.
    if ((await accounts.getActiveAccount())?.id != wanted) {
      await accounts.setActiveAccount(wanted);
      ref.invalidate(accountsProvider);
      ref.invalidate(activeAccountProvider);
    }
    final current = ref.read(remotePlaybackProvider).player;
    if (current != null) {
      current.remoteStop();
      // Let it save its position and release the decoder: most TVs have one.
      await Future<void>.delayed(const Duration(milliseconds: 600));
    }
    if (!mounted) return;
    unawaited(ref
        .read(appRouterProvider)
        .push('/player', extra: request)
        .then((_) {
      // Opened from no screen that would do this when it comes back: the film
      // belongs in Continue Watching here as well.
      if (!mounted) return;
      ref.invalidate(progressProvider);
      ref.invalidate(seriesProgressProvider);
      ref.invalidate(homeDataProvider);
    }));
  }

  Future<void> _sync() async {
    if (_syncing) {
      _syncAgain = true;
      return; // never let two syncs overlap
    }
    _syncing = true;
    _debounce?.cancel();
    _changedSince = null;
    try {
      // The server first, and shown at once: it answers right away, while a
      // television that is off has to be looked for before giving up.
      for (final step in [syncWithServers, syncWithPaired]) {
        if (!mounted) return;
        try {
          final result = await step(ref);
          // Only rebuild the rails when the reconcile actually changed
          // something. Doing it every cycle is what made the screen visibly
          // refresh itself every couple of minutes; a sync that found nothing
          // new must be completely invisible.
          if (result != null && result.changedLocally && mounted) {
            _showChanges(result);
          }
        } on Object catch (e) {
          debugPrint('[dawn] sync failed: $e');
        }
      }
    } finally {
      _syncing = false;
      if (_syncAgain && mounted) {
        _syncAgain = false;
        _onLocalChange();
      }
    }
  }

  void _showChanges(SyncResult result) {
    ref.invalidate(homeDataProvider);
    ref.invalidate(myListProvider);
    if (result.pulledProgress > 0) {
      ref.invalidate(progressProvider);
      ref.invalidate(seriesProgressProvider);
    }
    // A favourite added or removed on another device also changes the Live
    // tab's Favourites row and every heart/My List icon, which read their
    // own providers. Invalidating the family clears all its keys.
    if (result.favoritesChanged) {
      ref.invalidate(favoriteChannelsProvider);
      ref.invalidate(isFavoriteProvider);
    }
    // Curation from another device changes which categories and channels
    // exist at all, so every list that filters by it has to be rebuilt.
    if (result.overridesChanged) ref.invalidate(catalogOverridesProvider);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed ||
        state == AppLifecycleState.paused) {
      // Leaving, there may be only a moment before the system stops the app.
      // A sync that is busy looking for the other device must not use it up.
      if (state == AppLifecycleState.paused && _syncing) {
        unawaited(ref.read(cloudSyncProvider).sync());
      }
      _sync();
    }
  }

  /// iOS warns shortly before it kills a memory-heavy app. Decoded poster
  /// bitmaps are the biggest reclaimable block — dropping them here is the
  /// difference between a brief stutter and the app disappearing.
  @override
  void didHaveMemoryPressure() {
    // Release the decoded images we are NOT showing. That is where the bulk of
    // reclaimable memory sits after scrolling a large catalogue, and dropping it
    // is invisible to the user.
    PaintingBinding.instance.imageCache.clear();
    // Deliberately NOT clearLiveImages(). That evicts the images currently on
    // screen, so every visible poster and backdrop had to re-decode and each one
    // flashed back through its placeholder — which read as the whole app
    // reloading itself, and fired exactly when the user was scrolling or opening
    // a detail page (peak decode) but never while watching a video (no posters
    // being decoded). Posters are decode-capped at their on-screen size, so the
    // live set is small; the eviction cost far outweighed what it freed.
  }

  /// The system palette changed under a `system` theme setting.
  @override
  void didChangePlatformBrightness() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final prefs =
        ref.watch(preferencesProvider).value ?? const Preferences.defaults();

    // Warm a newly-active account the moment it changes — on first launch, on
    // an account switch, and right after pairing (all of which resolve a new
    // active account here). Without this, a freshly paired or first-time
    // account shows empty screens until the user opens each tab and triggers
    // its first fetch; warming downloads the catalogue and pulls history in the
    // background so the content is usually there before they look. Guarded on
    // the id so a plain rebuild, or the account merely re-resolving to the same
    // value, does not re-warm.
    ref.listen<AsyncValue<Account?>>(activeAccountProvider, (prev, next) {
      final account = next.value;
      if (account == null || prev?.value?.id == account.id) return;
      unawaited(warmAccount(ref, account));
    });

    // Material draws a widget's focus highlight only while the focus manager
    // is in `traditional` mode, and on Android it starts in `touch` mode and
    // only leaves it when a key event arrives from a real input device. A
    // television has no touch screen, so `touch` is never the right mode there
    // — and until the first qualifying key press every stock ListTile, button
    // and text field is focusable but shows nothing, which is exactly the "I
    // can't tell where my cursor is" complaint. Pinning the strategy drops the
    // dependency on what the last interaction happened to be.
    //
    // It also makes the Android TV emulator faithful: `adb shell input
    // keyevent` injects with deviceId -1 (the virtual keyboard), which Flutter
    // deliberately ignores for this purpose, so focus moved invisibly there and
    // every scripted D-pad test looked broken when it was not.
    final tv = isTelevisionOf(ref);
    if (tv) {
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.alwaysTraditional;
    }

    // Read from the dispatcher rather than MediaQuery: this widget sits ABOVE
    // MaterialApp, so there is no MediaQuery ancestor to ask. Changes arrive
    // through didChangePlatformBrightness above.
    final systemDark = PlatformDispatcher.instance.platformBrightness ==
        Brightness.dark;
    final dark = switch (prefs.themeMode) {
      AppThemeMode.dark => true,
      AppThemeMode.light => false,
      AppThemeMode.system => systemDark,
    };
    // The ~250 colour references in the app read this rather than a
    // ThemeExtension, so it has to be set before the tree below builds. Doing it
    // here is exactly that: a parent builds before its descendants.
    AppColors.palette = dark ? DawnPalette.dark : DawnPalette.light;

    return MaterialApp.router(
      title: 'Dawn Player',
      // English only for now; strings live in lib/l10n/app_en.arb.
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      // On a TV every button and chip also carries the remote's cursor.
      theme: AppTheme.lightFor(tv: tv),
      darkTheme: AppTheme.darkFor(tv: tv),
      themeMode: switch (prefs.themeMode) {
        AppThemeMode.dark => ThemeMode.dark,
        AppThemeMode.light => ThemeMode.light,
        AppThemeMode.system => ThemeMode.system,
      },
      routerConfig: ref.watch(appRouterProvider),
      debugShowCheckedModeBanner: false,
      builder: (context, child) {
        // Composed with the device's own text scale rather than replacing it:
        // someone who has made system text larger for a reason should not have
        // that undone by choosing a size here.
        final system = MediaQuery.textScalerOf(context).scale(1);
        return MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(system * prefs.uiScale),
          ),
          child: child ?? const SizedBox.shrink(),
        );
      },
    );
  }
}
