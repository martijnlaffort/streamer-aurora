import 'dart:async';
import 'dart:io' show FileSystemException;
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/platform/television.dart';
import 'core/router/app_router.dart';
import 'data/account_warmup.dart';
import 'data/local/local_media_platform.dart';
import 'data/local/playlist_files.dart';
import 'features/local/local_playback.dart';
import 'data/notifications/reminder_service.dart';
import 'features/player/player_request.dart';
import 'core/theme/app_colors.dart';
import 'core/theme/app_theme.dart';
import 'data/providers.dart';
import 'data/sync/sync_providers.dart';
import 'domain/models/models.dart'
    show Account, AppThemeMode, Preferences, StreamRef, StreamType, contentKeyFor;
import 'data/sync/sync_trigger.dart';
import 'features/home/home_providers.dart';
import 'features/live/live_providers.dart' show favoriteChannelsProvider;
import 'l10n/app_localizations.dart';
import 'features/movies/movies_providers.dart' show isFavoriteProvider;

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
///    (so stopping an episode and picking up another device Just Works);
///  - **on local change** (debounced): the responsive path — a saved position
///    or a toggled favourite reaches the server within seconds;
///  - **periodic** while foregrounded: a safety net for long sessions and for
///    changes arriving from another device mid-session.
class _DawnPlayerAppState extends ConsumerState<DawnPlayerApp>
    with WidgetsBindingObserver {
  Timer? _debounce;
  Timer? _periodic;
  bool _syncing = false;
  StreamSubscription<String>? _reminderTaps;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ref.read(syncTriggerProvider).addListener(_onLocalChange);
      _sync();
      _periodic = Timer.periodic(const Duration(minutes: 2), (_) => _sync());
      unawaited(_startReminders());
      _openedFiles =
          ref.read(localMediaPlatformProvider).opened.listen(_onOpenedFile);
    });
  }

  StreamSubscription<OpenedFile>? _openedFiles;

  /// A file opened in Dawn Player from elsewhere — Files, a share sheet,
  /// "Open with" — including the one that launched the app. A video plays
  /// straight away; a playlist opens the add-playlist form with it filled in.
  Future<void> _onOpenedFile(OpenedFile opened) async {
    if (!mounted) return;
    if (opened.kind == OpenedKind.video) {
      await playLocalPick(context, ref, opened.pick);
      return;
    }
    final String location;
    try {
      location = await importPlaylistFile(opened.pick);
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
    ref.read(syncTriggerProvider).removeListener(_onLocalChange);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// A local write happened. The player saves a position every few seconds, so
  /// collapse a burst into one push rather than syncing on every tick.
  void _onLocalChange() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(seconds: 8), _sync);
  }

  Future<void> _sync() async {
    if (_syncing) return; // never let two syncs overlap
    _syncing = true;
    try {
      final result = await runSync(ref);
      // Only rebuild the rails when the reconcile actually changed something.
      // Doing it every cycle is what made the screen visibly refresh itself
      // every couple of minutes; a sync that found nothing new must be
      // completely invisible.
      if (result != null && result.ok && result.changedLocally && mounted) {
        ref.invalidate(homeDataProvider);
        ref.invalidate(myListProvider);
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
    } finally {
      _syncing = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed ||
        state == AppLifecycleState.paused) {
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
