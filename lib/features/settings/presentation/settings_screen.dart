import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/language/content_language.dart';
import '../../../core/matching/title_language.dart';
import '../../../core/platform/television.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/widgets/error_view.dart';
import '../../../core/widgets/tv_initial_focus.dart';
import '../../../data/cloud/cloud_providers.dart';
import '../../../data/cloud/cloud_store.dart' show CloudState;
import '../../../data/db/app_database.dart' show CatalogKind;
import '../../../data/link/link_providers.dart';
import '../../../data/link/link_store.dart';
import '../../../data/notifications/reminder_service.dart';
import '../../../data/providers.dart';
import '../../../data/sources/playlist_source.dart' show SourceException;
import '../../../data/sources/tmdb_source.dart';
import '../../../data/sync/sync_providers.dart';
import '../../../data/sync/sync_trigger.dart';
import '../../../data/updates/update_service.dart';
import '../../../domain/models/models.dart';
import '../../home/home_providers.dart';
import 'update_notice.dart';

/// Cache row counts for the active account.
final cacheStatsProvider = FutureProvider<
    ({int channels, int movies, int series, int episodes})?>((ref) async {
  final account = await ref.watch(activeAccountProvider.future);
  if (account == null) return null;
  return ref.watch(catalogRepositoryProvider).cacheStats(account);
});

/// (code, display name) — the short list that covers real IPTV playlists.
/// null code = no preference; [Preferences.subsOff] = explicit off (subs).
const _languages = <(String?, String)>[
  (null, 'Stream default'),
  ('en', 'English'),
  ('nl', 'Dutch'),
  ('de', 'German'),
  ('fr', 'French'),
  ('es', 'Spanish'),
  ('it', 'Italian'),
  ('tr', 'Turkish'),
  ('ar', 'Arabic'),
  ('pl', 'Polish'),
  ('pt', 'Portuguese'),
];

/// The pages Settings is split into.
///
/// Settings used to be one list of about thirty rows — with Sync, About and
/// Update filed under "Library", and Audio sync under "Appearance". The
/// top level is now a short list of subjects, each opening its own page, and
/// everything a normal viewer never needs lives under [advanced].
enum SettingsSection {
  playback('Playback', Icons.play_circle_outline),
  audio('Languages & subtitles', Icons.subtitles_outlined),
  channels('Channels & guide', Icons.live_tv_outlined),
  appearance('Appearance', Icons.palette_outlined),
  devices('Devices & sync', Icons.devices_outlined),
  advanced('Advanced', Icons.tune);

  const SettingsSection(this.title, this.icon);

  final String title;
  final IconData icon;

  static SettingsSection? byName(String? name) =>
      values.where((s) => s.name == name).firstOrNull;
}

/// Saves a preference change the way every row does: write it, stamp it so
/// sync's last-write-wins favours this edit (§9), and refresh the readers.
Future<void> Function(Preferences) _prefsSaver(WidgetRef ref) =>
    ref.read(savePreferencesProvider);

Preferences _prefsOf(WidgetRef ref) =>
    ref.watch(preferencesProvider).value ?? const Preferences.defaults();

TextStyle get _secondary => TextStyle(color: AppColors.textSecondary);

/// Sheet for the TMDB key + region behind the discovery rails.
///
/// The key is optional by design: with none, the bundled Award Winners rails
/// still work. Nothing about the user's playlist is sent to TMDB — only requests
/// for TMDB's own public lists — which is worth saying on screen, because
/// "paste an API key" otherwise reads as "upload my library".
Future<void> _editDiscovery(
  BuildContext context,
  WidgetRef ref,
  Preferences prefs,
  Future<void> Function(Preferences) savePrefs,
) async {
  final keyController = TextEditingController(text: prefs.tmdbApiKey ?? '');
  final regionController =
      TextEditingController(text: prefs.discoveryRegion ?? '');
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: AppColors.surface,
    builder: (sheetContext) => Padding(
      padding: EdgeInsets.fromLTRB(
          20, 20, 20, 20 + MediaQuery.of(sheetContext).viewInsets.bottom),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Discovery rails',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          Text(
            'Trending, Popular and Recently Released come from TMDB\'s public '
            'lists, filtered to what your playlist actually carries. Your '
            'playlist is never uploaded. A free key takes a minute: '
            'themoviedb.org → Settings → API.',
            style: TextStyle(color: AppColors.textSecondary, fontSize: 13),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: keyController,
            autofocus: true,
            autocorrect: false,
            enableSuggestions: false,
            decoration: const InputDecoration(
              labelText: 'TMDB API key (v3)',
              hintText: 'Leave empty to use award rails only',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: regionController,
            autocorrect: false,
            textCapitalization: TextCapitalization.characters,
            maxLength: 2,
            decoration: const InputDecoration(
              labelText: 'Region (2-letter country)',
              hintText: 'Empty = your device region',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 4),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton(
              onPressed: () async {
                final key = keyController.text.trim();
                final region = regionController.text.trim().toUpperCase();
                // Check the key before saving. Pasting a key and being told
                // nothing is the worst part of this screen — a wrong key just
                // meant the rails silently never appeared.
                if (key.isNotEmpty) {
                  try {
                    await TmdbSource(apiKey: key).verifyKey();
                  } on SourceException catch (e) {
                    if (sheetContext.mounted) {
                      ScaffoldMessenger.of(sheetContext).showSnackBar(
                          SnackBar(content: Text(e.message)));
                    }
                    return;
                  }
                }
                // An emptied region field goes back to the device region.
                // Passing null to copyWith meant "keep the old one", so a
                // region, once set, could never be cleared.
                await savePrefs(prefs.copyWith(
                  tmdbApiKey: key.isEmpty ? null : key,
                  clearTmdbApiKey: key.isEmpty,
                  discoveryRegion: region.isEmpty ? null : region,
                  clearDiscoveryRegion: region.isEmpty,
                ));
                // New key/region → refetch the lists and re-resolve.
                ref.invalidate(discoveryRailsProvider);
                if (sheetContext.mounted) {
                  ScaffoldMessenger.of(sheetContext).showSnackBar(SnackBar(
                      content: Text(key.isEmpty
                          ? 'Discovery rails limited to award winners.'
                          : 'TMDB key verified — discovery rails are on.')));
                  Navigator.of(sheetContext).pop();
                }
              },
              child: const Text('Save'),
            ),
          ),
        ],
      ),
    ),
  );
  keyController.dispose();
  regionController.dispose();
}

/// Fine-tune for the part of an A/V offset the app cannot see.
///
/// The player already compensates for its own video latency automatically.
/// What is left is the screen's: a television's picture processing, a soundbar
/// over ARC. That differs per display and cannot be measured from inside the
/// app, so it is a control — steps rather than a slider, because a slider is
/// miserable with a remote. 20 ms a step: at 10 it took thirty presses to
/// reach the end of the range, and 20 ms is about the smallest shift anyone
/// can hear.
Future<void> _editAudioDelay(
  BuildContext context,
  Preferences prefs,
  Future<void> Function(Preferences) savePrefs,
) async {
  const step = 20, limit = 300;
  var value = prefs.audioDelayMs;
  await showDialog<void>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: const Text('Audio sync'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'If the sound runs ahead of the picture, delay it. If it lags '
              'behind, bring it forward. Applies to this screen only.',
              style: TextStyle(color: AppColors.textSecondary, fontSize: 13),
            ),
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton.filledTonal(
                  tooltip: 'Sound earlier',
                  onPressed: value > -limit
                      ? () => setState(() => value -= step)
                      : null,
                  icon: const Icon(Icons.remove),
                ),
                SizedBox(
                  width: 120,
                  child: Text(
                    value == 0
                        ? 'Automatic'
                        : '${value > 0 ? '+' : '−'}${value.abs()} ms',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        fontSize: 18, fontWeight: FontWeight.w600),
                  ),
                ),
                IconButton.filledTonal(
                  tooltip: 'Sound later',
                  onPressed: value < limit
                      ? () => setState(() => value += step)
                      : null,
                  icon: const Icon(Icons.add),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              _audioDelayLabel(value) ??
                  'Only the app\'s own latency is corrected',
              style: TextStyle(color: AppColors.textSecondary, fontSize: 12),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          // Always there, just disabled at zero: appearing and disappearing
          // moved the other buttons under the remote's cursor.
          TextButton(
            onPressed: value == 0 ? null : () => setState(() => value = 0),
            child: const Text('Reset'),
          ),
          FilledButton(
            autofocus: true,
            onPressed: () async {
              await savePrefs(prefs.copyWith(audioDelayMs: value));
              if (context.mounted) Navigator.pop(context);
            },
            child: const Text('Save'),
          ),
        ],
      ),
    ),
  );
}

/// "Sound delayed 40 ms" / "Sound brought forward 40 ms", or null at zero.
/// The old wording read "Sound delayed -40 ms" for the second case.
String? _audioDelayLabel(int ms) => ms > 0
    ? 'Sound delayed $ms ms'
    : ms < 0
        ? 'Sound brought forward ${ms.abs()} ms'
        : null;

String _languageLabel(String? code) {
  if (code == null) return 'Stream default';
  if (code == Preferences.subsOff) return 'Off';
  return _languages
          .where((l) => l.$1 == code)
          .map((l) => l.$2)
          .firstOrNull ??
      code;
}

/// The language to list films and series in. The common ones on lines come
/// from [knownContentLanguages]; "every version" is the way to turn it off.
Future<String?> _pickTitleLanguage(BuildContext context, String current) {
  final options = [
    for (final l in knownContentLanguages) (l.code, l.label),
    (allTitleLanguages, 'Every language (list every version)'),
  ];
  return showDialog<String>(
    context: context,
    builder: (context) => SimpleDialog(
      backgroundColor: AppColors.surface,
      title: const Text('Films and series in'),
      children: [
        for (final (code, label) in options)
          RadioListTile<String>(
            autofocus: code == current,
            value: code,
            // ignore: deprecated_member_use
            groupValue: current,
            // ignore: deprecated_member_use
            onChanged: (_) => Navigator.pop(context, code),
            title: Text(label),
            activeColor: AppColors.accent,
          ),
      ],
    ),
  );
}

Future<void> _pickLanguage(
  BuildContext context, {
  required String title,
  required String? current,
  required bool withOff,
  required Future<void> Function(String?) onPicked,
}) async {
  final options = [
    ..._languages,
    if (withOff) (Preferences.subsOff, 'Off (no subtitles)'),
  ];
  final picked = await showDialog<(String?,)>(
    context: context,
    builder: (context) => SimpleDialog(
      backgroundColor: AppColors.surface,
      title: Text(title),
      children: [
        for (final (code, label) in options)
          RadioListTile<String?>(
            // Seed focus on the current choice so the dialog is operable by
            // remote the moment it opens.
            autofocus: code == current,
            value: code,
            // ignore: deprecated_member_use
            groupValue: current,
            // ignore: deprecated_member_use
            onChanged: (_) => Navigator.pop(context, (code,)),
            title: Text(label),
            activeColor: AppColors.accent,
          ),
      ],
    ),
  );
  if (picked != null) await onPicked(picked.$1);
}

/// Settings (PRD §8.12): a short list of subjects, each opening its own page.
class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final active = ref.watch(activeAccountProvider);
    final prefs = _prefsOf(ref);
    final syncOn = ref.watch(syncConfigProvider).value?.isConfigured ?? false;
    final update = ref.watch(availableUpdateProvider).value;

    void open(SettingsSection section) =>
        context.push('/settings/page/${section.name}');

    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        children: [
          // Sideloaded builds only: nothing else tells anyone a newer build
          // exists. Absent when this build is current or GitHub was unreachable.
          if (update != null)
            ListTile(
              leading: Icon(Icons.system_update_alt, color: AppColors.accent),
              title: Text('Update available — build ${update.build}'),
              subtitle: Text(
                  isTelevisionOf(ref)
                      ? 'Shows where to get it'
                      : 'Download the new build',
                  style: _secondary),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => openUpdate(context, ref, update),
            ),
          _Entry(
            icon: Icons.switch_account_outlined,
            title: 'Account',
            summary: switch (active) {
              AsyncData(value: final a?) => a.name,
              _ => 'No playlist yet — add one',
            },
            onTap: () => context.push('/accounts'),
          ),
          _Entry(
            icon: Icons.bookmark_border,
            title: 'My List',
            summary: 'Films, series and channels you saved',
            onTap: () => context.push('/favorites'),
          ),
          _Entry(
            icon: SettingsSection.playback.icon,
            title: SettingsSection.playback.title,
            summary: [
              prefs.autoplayNext ? 'Autoplay on' : 'Autoplay off',
              _audioDelayLabel(prefs.audioDelayMs) ?? 'Audio sync automatic',
            ].join(' · '),
            onTap: () => open(SettingsSection.playback),
          ),
          _Entry(
            icon: SettingsSection.audio.icon,
            title: SettingsSection.audio.title,
            summary: 'Audio: ${_languageLabel(prefs.preferredAudioLang)}'
                ' · Subtitles: ${_languageLabel(prefs.preferredSubtitleLang)}',
            onTap: () => open(SettingsSection.audio),
          ),
          _Entry(
            icon: SettingsSection.channels.icon,
            title: SettingsSection.channels.title,
            summary: 'Languages, categories, hidden channels',
            onTap: () => open(SettingsSection.channels),
          ),
          _Entry(
            icon: SettingsSection.appearance.icon,
            title: SettingsSection.appearance.title,
            summary: '${_themeLabel(prefs.themeMode)} · '
                '${UiSize.nearest(prefs.uiScale).label} text',
            onTap: () => open(SettingsSection.appearance),
          ),
          _Entry(
            icon: SettingsSection.devices.icon,
            title: SettingsSection.devices.title,
            summary: syncOn
                ? 'Sync on — across your devices'
                : 'Set up another TV or phone',
            onTap: () => open(SettingsSection.devices),
          ),
          _Entry(
            icon: Icons.info_outline,
            title: 'About & help',
            summary: 'Version, credits and licences',
            onTap: () => context.push('/about'),
          ),
          _Entry(
            icon: SettingsSection.advanced.icon,
            title: SettingsSection.advanced.title,
            summary: 'Discovery rails, storage, diagnostics',
            onTap: () => open(SettingsSection.advanced),
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

String _themeLabel(AppThemeMode mode) => switch (mode) {
      AppThemeMode.dark => 'Dark',
      AppThemeMode.light => 'Light',
      AppThemeMode.system => 'Follows the device',
    };

/// One top-level Settings row: a subject and what it is set to now.
class _Entry extends StatelessWidget {
  const _Entry({
    required this.icon,
    required this.title,
    required this.summary,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String summary;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => ListTile(
        leading: Icon(icon),
        title: Text(title),
        subtitle: Text(summary,
            maxLines: 1, overflow: TextOverflow.ellipsis, style: _secondary),
        trailing: const Icon(Icons.chevron_right),
        onTap: onTap,
      );
}

/// One Settings page: [section]'s rows.
class SettingsSectionScreen extends ConsumerWidget {
  const SettingsSectionScreen({super.key, required this.section});

  final SettingsSection section;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final prefs = _prefsOf(ref);
    final savePrefs = _prefsSaver(ref);
    return Scaffold(
      appBar: AppBar(title: Text(section.title)),
      body: TvInitialFocus(
        child: ListView(
          children: [
            ...switch (section) {
              SettingsSection.playback =>
                _playback(context, ref, prefs, savePrefs),
              SettingsSection.audio => _audio(context, prefs, savePrefs),
              SettingsSection.channels =>
                _channels(context, prefs, savePrefs),
              SettingsSection.appearance =>
                _appearance(context, prefs, savePrefs),
              SettingsSection.devices => _devices(context, ref),
              SettingsSection.advanced =>
                _advanced(context, ref, prefs, savePrefs),
            },
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }

  List<Widget> _playback(BuildContext context, WidgetRef ref,
          Preferences prefs, Future<void> Function(Preferences) savePrefs) =>
      [
        SwitchListTile(
          secondary: const Icon(Icons.skip_next_outlined),
          title: const Text('Autoplay next episode'),
          subtitle: Text('Start the next episode when one finishes',
              style: _secondary),
          value: prefs.autoplayNext,
          activeThumbColor: AppColors.accent,
          onChanged: (v) => savePrefs(prefs.copyWith(autoplayNext: v)),
        ),
        // A television has no "minimised": the row would promise something
        // that cannot happen there.
        if (!isTelevisionOf(ref))
          SwitchListTile(
            secondary: const Icon(Icons.headphones_outlined),
            title: const Text('Continue audio in background'),
            subtitle: Text('Keep playing when the app is minimised',
                style: _secondary),
            value: prefs.backgroundPlayback,
            activeThumbColor: AppColors.accent,
            onChanged: (v) =>
                savePrefs(prefs.copyWith(backgroundPlayback: v)),
          ),
        ListTile(
          leading: const Icon(Icons.speaker_notes_outlined),
          title: const Text('Audio sync'),
          subtitle: Text(
            _audioDelayLabel(prefs.audioDelayMs) == null
                ? 'Automatic — adjust if sound runs ahead of the picture'
                : '${_audioDelayLabel(prefs.audioDelayMs)} on this screen',
            style: _secondary,
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _editAudioDelay(context, prefs, savePrefs),
        ),
      ];

  List<Widget> _audio(BuildContext context, Preferences prefs,
          Future<void> Function(Preferences) savePrefs) =>
      [
        ListTile(
          leading: const Icon(Icons.language),
          title: const Text('Films and series in'),
          subtitle: Text(
            switch (prefs.titleLanguage) {
              null => 'Your device\'s language: '
                  '${contentLanguageLabel(deviceTitleLanguage())}',
              allTitleLanguages => 'Every language, every version listed',
              final code => '${contentLanguageLabel(code) ?? code}. Other '
                  'versions are under "Other versions"',
            },
            style: _secondary,
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () async {
            final picked = await _pickTitleLanguage(
                context, prefs.titleLanguage ?? deviceTitleLanguage());
            if (picked != null) {
              await savePrefs(prefs.copyWith(titleLanguage: picked));
            }
          },
        ),
        ListTile(
          leading: const Icon(Icons.audiotrack_outlined),
          title: const Text('Preferred audio language'),
          subtitle: Text(_languageLabel(prefs.preferredAudioLang),
              style: TextStyle(color: AppColors.accentAlt)),
          onTap: () => _pickLanguage(
            context,
            title: 'Preferred audio language',
            current: prefs.preferredAudioLang,
            withOff: false,
            onPicked: (code) =>
                savePrefs(prefs.copyWith(preferredAudioLang: code)),
          ),
        ),
        ListTile(
          leading: const Icon(Icons.subtitles_outlined),
          title: const Text('Preferred subtitle language'),
          subtitle: Text(_languageLabel(prefs.preferredSubtitleLang),
              style: TextStyle(color: AppColors.accentAlt)),
          onTap: () => _pickLanguage(
            context,
            title: 'Preferred subtitle language',
            current: prefs.preferredSubtitleLang,
            withOff: true,
            onPicked: (code) =>
                savePrefs(prefs.copyWith(preferredSubtitleLang: code)),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Text(
            'Picked automatically when a film or channel offers it. You can '
            'still switch while watching.',
            style: TextStyle(color: AppColors.textSecondary, fontSize: 12),
          ),
        ),
      ];

  List<Widget> _channels(BuildContext context, Preferences prefs,
          Future<void> Function(Preferences) savePrefs) =>
      [
        ListTile(
          leading: const Icon(Icons.translate_outlined),
          title: const Text('Languages to show'),
          subtitle: Text(
            prefs.contentLanguages == null
                ? 'All of them — untick any you never want to see'
                : 'Showing ${prefs.contentLanguages!.length} '
                    '${prefs.contentLanguages!.length == 1 ? 'language' : 'languages'}',
            style: _secondary,
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => context.push('/settings/languages'),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.high_quality_outlined),
          title: const Text('Merge HD/SD versions'),
          subtitle: Text(
              'One row per channel that plays the best of its SD, HD, FHD '
              'and 4K streams',
              style: _secondary),
          value: prefs.groupChannelVariants,
          activeThumbColor: AppColors.accent,
          onChanged: (v) => savePrefs(prefs.copyWith(groupChannelVariants: v)),
        ),
        const _SectionLabel('Categories'),
        // Hiding categories is the blunt instrument that makes a
        // 200-category line usable.
        for (final (type, label) in const [
          ('live', 'Live TV categories'),
          ('vod', 'Movie categories'),
          ('series', 'Series categories'),
        ])
          ListTile(
            leading: const Icon(Icons.view_list_outlined),
            title: Text(label),
            subtitle: Text('Hide, rename and reorder', style: _secondary),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => context.push('/settings/groups/$type'),
          ),
        const _SectionLabel('Channels'),
        // Groups are made from the Live tab's channel menu; this is where they
        // are renamed, emptied and deleted.
        ListTile(
          leading: const Icon(Icons.folder_outlined),
          title: const Text('My channel groups'),
          subtitle: Text('Your own groups of channels, across categories',
              style: _secondary),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => context.push('/settings/custom-groups'),
        ),
        // The way back from hiding a channel, which happens from a menu on
        // the channel itself — without this the action would be one-way.
        ListTile(
          leading: const Icon(Icons.visibility_off_outlined),
          title: const Text('Hidden channels'),
          subtitle: Text('Bring individual channels back', style: _secondary),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => context.push('/settings/hidden-channels'),
        ),
        if (ReminderService.isSupported)
          ListTile(
            leading: const Icon(Icons.notifications_none_outlined),
            title: const Text('Reminders'),
            subtitle: Text('Programmes you asked to be told about',
                style: _secondary),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => context.push('/settings/reminders'),
          ),
      ];

  List<Widget> _appearance(BuildContext context, Preferences prefs,
          Future<void> Function(Preferences) savePrefs) =>
      [
        ListTile(
          leading: Icon(switch (prefs.themeMode) {
            AppThemeMode.dark => Icons.dark_mode_outlined,
            AppThemeMode.light => Icons.light_mode_outlined,
            AppThemeMode.system => Icons.brightness_auto_outlined,
          }),
          title: const Text('Theme'),
          subtitle: Text(
            prefs.themeMode == AppThemeMode.dark
                ? 'Dark — the cinematic default'
                : _themeLabel(prefs.themeMode),
            style: _secondary,
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () async {
            final picked = await showDialog<AppThemeMode>(
              context: context,
              builder: (context) => SimpleDialog(
                backgroundColor: AppColors.surface,
                title: const Text('Theme'),
                children: [
                  for (final mode in AppThemeMode.values)
                    RadioListTile<AppThemeMode>(
                      autofocus: mode == prefs.themeMode,
                      value: mode,
                      // ignore: deprecated_member_use
                      groupValue: prefs.themeMode,
                      // ignore: deprecated_member_use
                      onChanged: (_) => Navigator.pop(context, mode),
                      activeColor: AppColors.accent,
                      title: Text(_themeLabel(mode)),
                    ),
                ],
              ),
            );
            if (picked == null) return;
            await savePrefs(prefs.copyWith(themeMode: picked));
          },
        ),
        ListTile(
          leading: const Icon(Icons.format_size),
          title: const Text('Text size'),
          subtitle: Text(
            // Named rather than a percentage: "Large" is a choice, "115%" is
            // a number to reason about.
            '${UiSize.nearest(prefs.uiScale).label} — text and posters',
            style: _secondary,
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () async {
            final current = UiSize.nearest(prefs.uiScale);
            final picked = await showDialog<UiSize>(
              context: context,
              builder: (context) => SimpleDialog(
                backgroundColor: AppColors.surface,
                title: const Text('Text size'),
                children: [
                  for (final size in UiSize.values)
                    RadioListTile<UiSize>(
                      autofocus: size == current,
                      value: size,
                      // ignore: deprecated_member_use
                      groupValue: current,
                      // ignore: deprecated_member_use
                      onChanged: (_) => Navigator.pop(context, size),
                      activeColor: AppColors.accent,
                      title: Text(size.label),
                    ),
                ],
              ),
            );
            if (picked == null) return;
            await savePrefs(prefs.copyWith(uiScale: picked.scale));
          },
        ),
      ];

  List<Widget> _devices(BuildContext context, WidgetRef ref) {
    final syncOn = ref.watch(syncConfigProvider).value?.isConfigured ?? false;
    final peers = ref.watch(linkPeersProvider).value ?? const <LinkPeer>[];
    final cloud = ref.watch(cloudStateProvider).value;
    return [
      if (peers.isNotEmpty) ...[
        const _SectionLabel('Paired'),
        for (final peer in peers)
          ListTile(
            leading: Icon(peer.canCall ? Icons.tv : Icons.smartphone),
            title: Text(peer.name),
            subtitle: Text(_lastSynced(peer.lastSyncAt), style: _secondary),
            trailing: const Icon(Icons.link_off),
            onTap: () => _unpair(context, ref, peer),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: Text(
            'Playlists, watch progress, My List and languages stay the same '
            'on paired devices.',
            style: TextStyle(color: AppColors.textSecondary, fontSize: 12),
          ),
        ),
        if (cloud != null)
          SwitchListTile(
            secondary: const Icon(Icons.cloud_sync_outlined),
            title: const Text('Sync when a device is off'),
            subtitle: Text(_cloudSummary(cloud), style: _secondary),
            value: !cloud.declined,
            activeThumbColor: AppColors.accent,
            onChanged: (on) async {
              final sync = ref.read(cloudSyncProvider);
              await (on ? sync.turnOn() : sync.turnOff());
              ref.read(syncTriggerProvider).ping();
            },
          ),
        const _SectionLabel('Add a device'),
      ],
      // Both directions exist on every device, but the one that matches what
      // you are holding comes first — a TV is nearly always the device being
      // set up, and a phone the one doing the setting up.
      if (isTelevisionOf(ref))
        ListTile(
          leading: const Icon(Icons.phonelink_ring),
          title: const Text('Pair with your phone'),
          subtitle: Text(
              'Your playlists, history and My List, on this TV too',
              style: _secondary),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => context.push('/pair/receive'),
        )
      else ...[
        ListTile(
          leading: const Icon(Icons.tv),
          title: const Text('Set up a TV'),
          subtitle: Text('One scan, and it stays the same as this phone',
              style: _secondary),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => context.push('/pair/send'),
        ),
        ListTile(
          leading: const Icon(Icons.phonelink_ring),
          title: const Text('Pair with another device'),
          subtitle: Text('Receive playlists and settings from a set-up device',
              style: _secondary),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => context.push('/pair/receive'),
        ),
      ],
      ListTile(
        leading: const Icon(Icons.sync),
        title: const Text('Your own sync server'),
        subtitle: Text(
            syncOn
                ? 'On. Syncs outside your home as well'
                : 'Optional, for people who run one',
            style: _secondary),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => context.push('/settings/sync'),
      ),
    ];
  }

  static String _cloudSummary(CloudState cloud) {
    if (cloud.declined) {
      return 'Off. Paired devices only update each other while Dawn Player is '
          'open on both, on the same Wi-Fi';
    }
    const how = 'Encrypted, so only your own devices can read it';
    // Just paired, or moving to a new place after unpairing a device.
    return cloud.lastSyncAt == null
        ? how
        : '${_lastSynced(cloud.lastSyncAt)}. $how';
  }

  static String _lastSynced(DateTime? at) {
    if (at == null) return 'Not synced yet';
    final ago = DateTime.now().toUtc().difference(at);
    if (ago.inMinutes < 2) return 'Up to date';
    if (ago.inMinutes < 60) return 'Last synced ${ago.inMinutes} minutes ago';
    if (ago.inHours < 24) {
      return 'Last synced ${ago.inHours} '
          '${ago.inHours == 1 ? 'hour' : 'hours'} ago';
    }
    return 'Last synced ${ago.inDays} ${ago.inDays == 1 ? 'day' : 'days'} ago';
  }

  Future<void> _unpair(
      BuildContext context, WidgetRef ref, LinkPeer peer) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: Text('Unpair ${peer.name}?'),
        content: const Text(
            'The two stop updating each other. Everything that is on them now '
            'stays there.'),
        actions: [
          TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Unpair')),
        ],
      ),
    );
    if (confirmed == true) {
      await ref.read(linkServiceProvider).removePeer(peer.id);
    }
  }

  List<Widget> _advanced(BuildContext context, WidgetRef ref,
      Preferences prefs, Future<void> Function(Preferences) savePrefs) {
    final stats = ref.watch(cacheStatsProvider);
    return [
      ListTile(
        leading: const Icon(Icons.local_fire_department_outlined),
        title: const Text('Discovery rails'),
        subtitle: Text(
          prefs.tmdbApiKey == null
              ? 'Award winners only — add a TMDB key for Trending & Popular'
              : 'On — trending, popular and new in '
                  '${prefs.discoveryRegion ?? 'your region'}',
          style: _secondary,
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => _editDiscovery(context, ref, prefs, savePrefs),
      ),
      const _SectionLabel('Storage'),
      ListTile(
        leading: const Icon(Icons.storage_outlined),
        title: const Text('Saved catalogue'),
        subtitle: Text(
          switch (stats) {
            AsyncData(value: final s?) =>
              '${s.channels} channels · ${s.movies} films · '
                  '${s.series} series · ${s.episodes} episodes',
            _ => '—',
          },
          style: _secondary,
        ),
      ),
      ListTile(
        leading: const Icon(Icons.refresh),
        title: const Text('Refresh catalogue now'),
        subtitle: Text('Fetch everything again from your source',
            style: _secondary),
        onTap: () async {
          final account = await ref.read(activeAccountProvider.future);
          if (account == null || !context.mounted) return;
          final messenger = ScaffoldMessenger.of(context);
          messenger.showSnackBar(
              const SnackBar(content: Text('Refreshing the catalogue…')));
          try {
            await ref.read(catalogRepositoryProvider).refreshCatalog(
                account, kinds: CatalogKind.values.toSet());
            messenger.showSnackBar(
                const SnackBar(content: Text('Catalogue refreshed.')));
          } on Exception catch (e) {
            // The human message, not the exception's toString().
            messenger.showSnackBar(SnackBar(
                content: Text(
                    'Couldn’t refresh: ${ErrorView.messageFor(e)}')));
          }
          ref.invalidate(cacheStatsProvider);
          ref.invalidate(homeDataProvider);
        },
      ),
      ListTile(
        leading: const Icon(Icons.delete_sweep_outlined),
        title: const Text('Clear saved catalogue'),
        subtitle:
            Text('Watch progress and My List are kept', style: _secondary),
        onTap: () async {
          final confirmed = await showDialog<bool>(
            context: context,
            builder: (context) => AlertDialog(
              title: const Text('Clear the saved catalogue?'),
              content: const Text(
                  'It will be fetched again from your source the next time '
                  'it is needed. Watch progress and My List are kept.'),
              actions: [
                TextButton(
                    // Focus the safe choice, so an immediate OK on a remote
                    // cancels rather than clears.
                    autofocus: true,
                    onPressed: () => Navigator.pop(context, false),
                    child: const Text('Cancel')),
                FilledButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: const Text('Clear')),
              ],
            ),
          );
          if (confirmed != true) return;
          final account = await ref.read(activeAccountProvider.future);
          if (account == null) return;
          await ref.read(catalogRepositoryProvider).clearCatalogCache(account);
          ref.invalidate(cacheStatsProvider);
          ref.invalidate(homeDataProvider);
        },
      ),
      const _SectionLabel('Diagnostics'),
      SwitchListTile(
        secondary: const Icon(Icons.query_stats_outlined),
        title: const Text('Playback stats'),
        subtitle: Text(
            'Show start-up timing, stream quality and download speed while '
            'playing — for finding the cause of buffering',
            style: _secondary),
        value: prefs.showPlaybackStats,
        activeThumbColor: AppColors.accent,
        onChanged: (v) => savePrefs(prefs.copyWith(showPlaybackStats: v)),
      ),
      if (kDebugMode)
        ListTile(
          leading: const Icon(Icons.bug_report_outlined),
          title: const Text('Source probe'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => context.push('/dev/source-probe'),
        ),
    ];
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
      child: Text(text.toUpperCase(),
          style: TextStyle(
              fontSize: 11,
              letterSpacing: 1.2,
              color: AppColors.textSecondary,
              fontWeight: FontWeight.w600)),
    );
  }
}
