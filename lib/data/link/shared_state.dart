import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../domain/models/models.dart';
import '../db/app_database.dart' show CatalogOverrideRow;
import '../local/playlist_files.dart' show isAppFile;
import '../repositories/account_repository.dart';
import '../repositories/catalog_overrides_repository.dart';
import '../repositories/favorites_repository.dart';
import '../repositories/preferences_repository.dart';
import '../repositories/watch_progress_repository.dart';
import '../sync/sync_config.dart' show SyncStateStore;
import '../sync/sync_service.dart' show SyncResult;

/// Whether [account]'s playlist means anything on another device. One imported
/// from a file on this device does not: the file is not there.
bool isShareable(Account account) => !isAppFile(account.serverUrl);

Map<String, dynamic> accountToJson(Account a) => {
      'id': a.id,
      'type': a.type.name,
      'name': a.name,
      'server_url': a.serverUrl,
      'username': a.username,
      'password': a.password,
      'created': a.createdAt.toUtc().millisecondsSinceEpoch,
      if (a.epgUrl != null) 'epg_url': a.epgUrl,
      if (a.userAgent != null) 'user_agent': a.userAgent,
      if (a.altHosts.isNotEmpty) 'alt_hosts': a.altHosts,
    };

Account? accountFromJson(Object? json) {
  if (json is! Map) return null;
  final id = json['id'], server = json['server_url'];
  if (id is! String || server is! String) return null;
  final created = json['created'];
  return Account(
    id: id,
    type: AccountType.values.asNameMap()[json['type']] ?? AccountType.xtream,
    name: json['name'] as String? ?? 'My playlist',
    serverUrl: server,
    username: json['username'] as String? ?? '',
    password: json['password'] as String? ?? '',
    createdAt: DateTime.fromMillisecondsSinceEpoch(
        created is int ? created : 0,
        isUtc: true),
    epgUrl: json['epg_url'] as String?,
    userAgent: json['user_agent'] as String?,
    altHosts: [
      for (final host in (json['alt_hosts'] as List? ?? const []))
        if (host is String) host,
    ],
  );
}

/// Everything two paired devices keep the same: playlists, watch progress, My
/// List, hidden and renamed categories, and the settings that are about the
/// viewer rather than the screen.
///
/// Both sides produce it in the same form, merge what the other has by "the
/// newest edit wins", and so end up with the same content. That sameness is
/// also the protocol: devices compare a digest per section and only send the
/// sections that differ. There is no "since the last sync" to get wrong. An
/// edit made offline last week is simply a difference.
class SharedState {
  SharedState({
    required this._accounts,
    required this._progress,
    required this._favorites,
    required this._overrides,
    required this._preferences,
    required this._stamps,
    this._seriesOf,
  });

  final AccountRepository _accounts;
  final WatchProgressRepository _progress;
  final FavoritesRepository _favorites;
  final CatalogOverridesRepository _overrides;
  final PreferencesRepository _preferences;
  final SyncStateStore _stamps;

  /// Which series an episode belongs to, from this device's catalogue. The
  /// other device cannot resolve an episode it has never seen without it.
  final Future<String?> Function(String episodeId)? _seriesOf;

  static const sections = [
    'accounts',
    'progress',
    'favorites',
    'overrides',
    'preferences',
  ];

  /// The most recent positions, far more than any rail shows. Bounds what a
  /// device that has been in use for years has to send.
  static const _maxProgress = 3000;

  /// The content of [only] these sections, or of all of them.
  Future<Map<String, dynamic>> collect({Set<String>? only}) async {
    bool wanted(String section) => only == null || only.contains(section);
    final accounts = await _accounts.getAccounts();
    return {
      if (wanted('accounts'))
        'accounts': [
          for (final a in [...accounts]..sort((a, b) => a.id.compareTo(b.id)))
            if (isShareable(a)) accountToJson(a),
        ],
      if (wanted('progress')) 'progress': await collectProgress(),
      if (wanted('favorites'))
        'favorites': [
          for (final f in [...await _favorites.allRecords()]
            ..sort((a, b) => a.contentKey.compareTo(b.contentKey)))
            if (!isLegacyLocalContentKey(f.contentKey))
              [
                f.contentKey,
                f.removed ? 1 : 0,
                f.addedAt.millisecondsSinceEpoch,
                f.updatedAt.millisecondsSinceEpoch,
              ],
        ],
      if (wanted('overrides'))
        'overrides': [
          for (final a in [...accounts]..sort((a, b) => a.id.compareTo(b.id)))
            for (final o in [...await _overrides.records(a.id)]..sort((a, b) =>
                '${a.scope}/${a.targetId}'.compareTo('${b.scope}/${b.targetId}')))
              [
                o.accountId,
                o.scope,
                o.targetId,
                o.hidden ? 1 : 0,
                o.customName,
                o.sortIndex,
                o.updatedAtMillisUtc ?? 0,
              ],
        ],
      if (wanted('preferences')) 'preferences': await _collectPreferences(),
    };
  }

  /// The positions of the [limit] titles watched last.
  Future<List<List<Object?>>> collectProgress(
      {int limit = _maxProgress}) async {
    final rows = await _progress.recentlyWatched(limit: limit);
    final out = <List<Object?>>[];
    for (final p in rows) {
      final key = parseContentKey(p.contentKey);
      if (key == null || isLegacyLocalContentKey(p.contentKey)) continue;
      var series = p.seriesId;
      if (series == null && key.type == StreamType.episode.name) {
        series = await _seriesOf?.call(key.id);
        // Kept, so it is looked up once rather than at every sync.
        if (series != null) {
          await _progress.rememberSeries(p.contentKey, series);
        }
      }
      out.add([
        p.contentKey,
        p.positionSeconds,
        p.durationSeconds,
        p.completed ? 1 : 0,
        p.updatedAt.millisecondsSinceEpoch,
        series,
      ]);
    }
    return out..sort((a, b) => (a[0]! as String).compareTo(b[0]! as String));
  }

  /// Not the theme, the text size or the audio offset: those describe the
  /// screen in front of someone, and a phone's do not suit a television.
  Future<Map<String, dynamic>> _collectPreferences() async {
    final p = await _preferences.get();
    final changedAt = await _stamps.preferencesChangedAt();
    return {
      'changed': changedAt?.millisecondsSinceEpoch ?? 0,
      'audio': p.preferredAudioLang,
      'subtitles': p.preferredSubtitleLang,
      'autoplay': p.autoplayNext,
      'background': p.backgroundPlayback,
      'content_languages':
          p.contentLanguages == null ? null : ([...p.contentLanguages!]..sort()),
      'title_language': p.titleLanguage,
      'merge_channels': p.groupChannelVariants,
      'tmdb_key': p.tmdbApiKey,
      'region': p.discoveryRegion,
    };
  }

  /// One fingerprint per section, equal on both devices when the content is.
  static Map<String, String> digest(Map<String, dynamic> state) => {
        for (final entry in state.entries)
          entry.key:
              sha256.convert(utf8.encode(jsonEncode(entry.value))).toString(),
      };

  /// The fingerprint of one section's content. Nothing and an empty list are
  /// the same thing here: there is no use in storing either.
  static String digestOf(Object? content) =>
      content == null || (content is List && content.isEmpty)
          ? ''
          : sha256.convert(utf8.encode(jsonEncode(content))).toString();

  /// Two devices' content of one section as one: everything either has, and of
  /// what both have, the newest. [a] wins a tie.
  ///
  /// The same rules as [merge], but on the content itself, for a place that
  /// only stores it. It never leaves anything out that is in [a], so devices
  /// that take turns end up with the same content and then stop, also when one
  /// of them will not take over something the other keeps (a playlist deleted
  /// on it, say).
  static Object? union(String section, Object? a, Object? b, {int? limit}) {
    if (section == 'preferences') return _unionPreferences(a, b);
    final (
      Object? Function(Object?) key,
      int Function(Object?) stamp,
      int width
    ) = switch (section) {
      // A playlist has no edit time: the first one stays, as in [merge].
      'accounts' => (
          (row) => row is Map ? row['id'] : null,
          (row) => 0,
          0
        ),
      'progress' => (_first, _stampAt(4), 6),
      'favorites' => (_first, _stampAt(3), 4),
      'overrides' => (
          (row) => row is List && row.length > 2
              ? '${row[0]}/${row[1]}/${row[2]}'
              : null,
          _stampAt(6),
          7
        ),
      _ => throw ArgumentError.value(section, 'section'),
    };
    final rows = <String, Object?>{};
    for (final list in [a, b]) {
      if (list is! List) continue;
      for (final row in list) {
        final id = key(row);
        if (id is! String || (row is List && row.length < width)) continue;
        final other = rows[id];
        if (other == null || stamp(row) > stamp(other)) {
          rows[id] = section == 'progress' ? _keepSeries(row, other) : row;
        } else if (section == 'progress') {
          rows[id] = _keepSeries(other, row);
        }
      }
    }
    var out = rows.entries.toList();
    final most = section == 'progress' ? limit ?? _maxProgress : null;
    if (most != null && out.length > most) {
      out.sort((x, y) {
        final newest = stamp(y.value).compareTo(stamp(x.value));
        return newest != 0 ? newest : x.key.compareTo(y.key);
      });
      out = out.sublist(0, most);
    }
    out.sort((x, y) => x.key.compareTo(y.key));
    return [for (final row in out) row.value];
  }

  static Object? _first(Object? row) =>
      row is List && row.isNotEmpty ? row[0] : null;

  static int Function(Object?) _stampAt(int index) => (row) {
        final at = row is List && row.length > index ? row[index] : null;
        return at is int ? at : 0;
      };

  /// An episode's series is a fact, not an edit: known on one side, it is kept
  /// whichever position is newer.
  static Object? _keepSeries(Object? row, Object? other) {
    if (row is! List || other is! List) return row;
    if (row[5] != null || other[5] == null) return row;
    return [...row.take(5), other[5], ...row.skip(6)];
  }

  static Object? _unionPreferences(Object? a, Object? b) {
    if (a is! Map) return b;
    if (b is! Map) return a;
    int changed(Map<dynamic, dynamic> p) =>
        p['changed'] is int ? p['changed'] as int : 0;
    final (newest, other) = changed(b) > changed(a) ? (b, a) : (a, b);
    return newest['tmdb_key'] == null && other['tmdb_key'] != null
        ? {...newest, 'tmdb_key': other['tmdb_key']}
        : newest;
  }

  /// Takes over everything in [incoming] that is newer than what is here.
  ///
  /// [clockDifference] is this device's clock minus the sender's. "Newest wins"
  /// needs one clock, and a television that thinks it is last year would lose
  /// every comparison, or a phone set ahead win them all. A small difference is
  /// left alone: correcting it would change stamps for no reason.
  ///
  /// [pairing] takes the sender's settings regardless of age: someone setting
  /// up a new television wants the phone's, not the defaults it came with.
  Future<SyncResult> merge(
    Map<String, dynamic> incoming, {
    Duration clockDifference = Duration.zero,
    bool pairing = false,
  }) async {
    final shift = clockDifference.abs() < const Duration(seconds: 30)
        ? 0
        : clockDifference.inMilliseconds;
    DateTime at(Object? millis) => DateTime.fromMillisecondsSinceEpoch(
        (millis is int ? millis : 0) + (millis is int && millis > 0 ? shift : 0),
        isUtc: true);

    // Playlists first, so what follows has something to belong to.
    final accountsChanged = await _mergeAccounts(incoming['accounts']);

    var progress = 0;
    final series = <String>{};
    for (final row in _rows(incoming['progress'], 6)) {
      final [key, position, duration, completed, updated, seriesId] = row;
      if (key is! String || position is! int || duration is! int) continue;
      if (parseContentKey(key) == null || isLegacyLocalContentKey(key)) {
        continue;
      }
      final remote = WatchProgress(
        contentKey: key,
        positionSeconds: position,
        durationSeconds: duration,
        completed: completed == 1,
        updatedAt: at(updated),
        seriesId: seriesId as String?,
      );
      final local = await _progress.get(key);
      if (local == null || remote.updatedAt.isAfter(local.updatedAt)) {
        await _progress.applyRemote(remote);
        if (remote.seriesId != null) series.add(remote.seriesId!);
        progress++;
      } else if (local.seriesId == null && remote.seriesId != null) {
        await _progress.rememberSeries(key, remote.seriesId!);
      }
    }

    var favorites = false;
    for (final row in _rows(incoming['favorites'], 4)) {
      final [key, removed, added, updated] = row;
      if (key is! String || isLegacyLocalContentKey(key)) continue;
      final applied = await _favorites.applyRemote((
        contentKey: key,
        removed: removed == 1,
        addedAt: at(added),
        updatedAt: at(updated),
      ));
      favorites = favorites || applied;
    }

    var overrides = false;
    for (final row in _rows(incoming['overrides'], 7)) {
      final [account, scope, target, hidden, name, sort, updated] = row;
      if (account is! String || scope is! String || target is! String) continue;
      final applied = await _overrides.applyRemote(CatalogOverrideRow(
        accountId: account,
        scope: scope,
        targetId: target,
        hidden: hidden == 1,
        customName: name as String?,
        sortIndex: sort as int?,
        updatedAtMillisUtc: at(updated).millisecondsSinceEpoch,
      ));
      overrides = overrides || applied;
    }

    return SyncResult(
      pulledProgress: progress,
      pulledSeriesIds: series,
      accountsChanged: accountsChanged,
      favoritesChanged: favorites,
      overridesChanged: overrides,
      preferencesChanged:
          await _mergePreferences(incoming['preferences'], at, pairing),
    );
  }

  /// The rows of a section that have the [width] this version expects. A newer
  /// version may add columns at the end; fewer is something else entirely.
  static Iterable<List<Object?>> _rows(Object? section, int width) sync* {
    if (section is! List) return;
    for (final row in section) {
      if (row is List && row.length >= width) yield row.sublist(0, width);
    }
  }

  Future<bool> _mergeAccounts(Object? section) async {
    if (section is! List) return false;
    var changed = false;
    final known = {for (final a in await _accounts.getAccounts()) a.id};
    for (final entry in section) {
      final account = accountFromJson(entry);
      if (account == null || known.contains(account.id)) continue;
      // Deleted here on purpose; the other device still has it.
      if (await _accounts.wasDeleted(account.id)) continue;
      await _accounts.saveAccount(account);
      changed = true;
    }
    if (await _accounts.getActiveAccount() == null) {
      final first = (await _accounts.getAccounts()).firstOrNull;
      if (first != null) {
        await _accounts.setActiveAccount(first.id);
        changed = true;
      }
    }
    return changed;
  }

  Future<bool> _mergePreferences(
      Object? section, DateTime Function(Object?) at, bool pairing) async {
    if (section is! Map) return false;
    final local = await _preferences.get();
    final remoteAt = at(section['changed']);
    final localAt = await _stamps.preferencesChangedAt() ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    // A key filled in on one device is a gap on the other, not a choice.
    final key = section['tmdb_key'] as String? ?? local.tmdbApiKey;
    if (!pairing && !remoteAt.isAfter(localAt)) {
      if (local.tmdbApiKey != null || key == null) return false;
      await _preferences.save(local.copyWith(tmdbApiKey: key));
      return true;
    }
    final languages = section['content_languages'];
    final merged = Preferences(
      preferredAudioLang: section['audio'] as String?,
      preferredSubtitleLang: section['subtitles'] as String?,
      autoplayNext: section['autoplay'] as bool? ?? local.autoplayNext,
      backgroundPlayback:
          section['background'] as bool? ?? local.backgroundPlayback,
      contentLanguages: languages is List ? languages.cast<String>() : null,
      titleLanguage: section['title_language'] as String?,
      groupChannelVariants:
          section['merge_channels'] as bool? ?? local.groupChannelVariants,
      tmdbApiKey: key,
      discoveryRegion: section['region'] as String?,
      // This screen's own; see _collectPreferences.
      themeMode: local.themeMode,
      uiScale: local.uiScale,
      audioDelayMs: local.audioDelayMs,
      showPlaybackStats: local.showPlaybackStats,
    );
    await _stamps.setPreferencesChangedAt(remoteAt);
    if (merged == local) return false;
    await _preferences.save(merged);
    return true;
  }
}
