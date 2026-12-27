import 'dart:async';
import 'dart:math' show max;

import 'package:flutter/foundation.dart';

import '../link/link_crypto.dart';
import '../link/shared_state.dart';
import '../sync/sync_service.dart' show SyncResult;
import 'cloud_api.dart';
import 'cloud_store.dart';

/// Keeps paired devices the same when they are not both on: a television leaves
/// how far a film got on the server, and the phone that is opened an hour later
/// picks it up.
///
/// It starts by itself with the first pairing, and there is nothing to fill in:
/// the vault's secret travels with the pairing (see [CloudVault]). The contents
/// are those of [SharedState], one encrypted body per section.
///
/// The server cannot combine two devices' changes, since it cannot read them.
/// So every device does the same: take what is there, add what is newer here,
/// and store the result if nobody else did in the meantime. What is newer is
/// decided per film and per setting, so neither device undoes the other.
class CloudSync {
  CloudSync({
    required this._store,
    required this._api,
    required this._state,
    required this._isPlaying,
    DateTime Function()? clock,
  }) : _clock = clock ?? (() => DateTime.now().toUtc());

  final CloudStore _store;
  final CloudApi _api;
  final SharedState _state;
  final bool Function() _isPlaying;
  final DateTime Function() _clock;

  /// The last few things watched, apart from the whole history. It is what
  /// changes every few seconds during a film, and it is a hundredth the size.
  static const recent = 'recent';
  static const _recentCount = 25;

  /// [recent] first: it is what someone opening the app is waiting for.
  static const _sections = [recent, ...SharedState.sections];

  /// Each section as it is on the server, as far as this device has seen.
  /// Not kept between launches; the first sync fetches every section once.
  final _seen = <String, ({int version, Object? content, String digest})>{};

  final _changes = StreamController<CloudState>.broadcast();

  Stream<CloudState> get changes => _changes.stream;

  Future<CloudState> state() => _store.read();

  Future<void> _save(CloudState next) async {
    final before = await _store.read();
    if (before.vault?.id != next.vault?.id) _seen.clear();
    await _store.write(next);
    if (!_changes.isClosed) _changes.add(next);
  }

  Future<void> dispose() => _changes.close();

  // --- Which vault ------------------------------------------------------------

  /// When a decision after [state] is made. Always later than the one before
  /// it, also on a device whose clock is behind: the last decision counts.
  int _after(CloudState state) =>
      max(_clock().millisecondsSinceEpoch, state.changed + 1);

  /// Makes sure there is a vault, unless this was turned off. Called when a
  /// device is paired; a device on its own has no use for one.
  Future<void> ensure() async {
    final state = await _store.read();
    if (state.vault != null || state.declined || state.closed) return;
    await _save(CloudState(vault: CloudVault.create(), changed: _after(state)));
  }

  Future<void> turnOn() async => _save(CloudState(
      vault: CloudVault.create(), changed: _after(await _store.read())));

  /// Turns it off for all the paired devices and erases what is on the server.
  Future<void> turnOff() async => _leave(
      CloudState(declined: true, changed: _after(await _store.read())));

  /// For when a device is unpaired. It knows the secret, so the others move to
  /// a new vault. With no [others] left there is nothing to sync with.
  Future<void> forget({required bool others}) async {
    final state = await _store.read();
    if (state.declined) return;
    await _leave(CloudState(
        vault: others ? CloudVault.create() : null, changed: _after(state)));
  }

  Future<void> _leave(CloudState next) async {
    final old = (await _store.read()).vault;
    await _save(next);
    if (old == null) return;
    try {
      await _api.close(old);
    } on Object catch (e) {
      // Offline. Without its secret the contents are noise, and the server
      // clears out what nobody uses.
      debugPrint('[dawn] could not erase the old vault: $e');
    }
  }

  /// What to tell a paired device on the home network.
  Future<Map<String, dynamic>> share() async => (await _store.read()).toShare();

  /// Takes over what a paired device said, if it was decided on later.
  Future<void> adopt(Object? json) async {
    final theirs = CloudState.fromJson(json);
    if (theirs == null) return; // An older version, which has none of this.
    final ours = await _store.read();
    if (theirs.changed > ours.changed) {
      await _save(theirs);
    } else if (ours.closed && theirs.vault == null && !theirs.declined) {
      // Neither knows of another vault, so whoever ended it is gone.
      await _save(CloudState(changed: ours.changed));
    }
  }

  // --- Syncing ----------------------------------------------------------------

  Future<SyncResult?>? _running;
  bool _again = false;

  /// Brings this device and the vault up to date with each other. Returns what
  /// changed here, or null when there is no vault or the server was not reached.
  ///
  /// One at a time. A call during another makes that one go round again, so
  /// what was just saved is included.
  Future<SyncResult?> sync() {
    if (_running != null) _again = true;
    return _running ??= _syncAll().whenComplete(() => _running = null);
  }

  Future<SyncResult?> _syncAll() async {
    SyncResult? total;
    do {
      _again = false;
      final result = await _syncOnce();
      if (result == null) return total;
      total = total == null ? result : total.combine(result);
    } while (_again);
    return total;
  }

  Future<SyncResult?> _syncOnce() async {
    final vault = (await _store.read()).vault;
    if (vault == null) return null;
    try {
      Map<String, int> versions;
      try {
        versions = await _api.versions(vault);
      } on CloudVaultMissing {
        await _api.open(vault);
        _seen.clear();
        versions = const {};
      }
      final key = await vault.contentsKey();
      var result = const SyncResult();
      for (final section in _sections) {
        // Behind a film, only what the film changes: going through the rest
        // costs a TV stick time it needs for the picture.
        if (_isPlaying() && section != recent) continue;
        result = result
            .combine(await _syncSection(vault, key, section, versions[section] ?? 0));
      }
      final now = await _store.read();
      // Turned off or moved in the meantime: leave that as it is.
      if (now.vault?.id == vault.id && _isWorthNoting(now.lastSyncAt)) {
        await _save(now.syncedAt(_clock()));
      }
      return result;
    } on CloudVaultClosed {
      final now = await _store.read();
      if (now.vault?.id == vault.id) {
        await _save(CloudState(changed: now.changed, closed: true));
      }
      return null;
    } on CloudVaultMissing {
      return null; // The server does not have this yet, or it was just cleared.
    } on CloudUnavailable catch (e) {
      debugPrint('[dawn] sync server: ${e.reason}');
      return null;
    }
  }

  /// For "last synced", which speaks of minutes. Secure storage is slow, and a
  /// film syncs every few seconds.
  bool _isWorthNoting(DateTime? last) =>
      last == null ||
      _clock().difference(last).abs() > const Duration(seconds: 50);

  Future<SyncResult> _syncSection(
      CloudVault vault, List<int> key, String section, int version) async {
    var result = const SyncResult();
    final kind = section == recent ? 'progress' : section;
    final context = 'dawnplayer cloud|${vault.id}|$section';

    Future<({int version, Object? content, String digest})> take(
        CloudSection stored) async {
      final body = stored.body;
      final content =
          body == null ? null : await LinkCrypto.openPacked(body, key, context);
      result = result.combine(await _state.merge({kind: content}));
      return (
        version: stored.version,
        content: content,
        digest: SharedState.digestOf(content),
      );
    }

    final before = _seen[section];
    var seen = before != null && before.version == version
        ? before
        : await take(version == 0
            ? (version: 0, body: null)
            : await _api.section(vault, section));
    // A few rounds: each one lost means another device got in first, and there
    // are only so many devices in a house.
    for (var round = 0; round < 5; round++) {
      final ours = section == recent
          ? await _state.collectProgress(limit: _recentCount)
          : (await _state.collect(only: {section}))[section];
      final both = SharedState.union(kind, seen.content, ours,
          limit: section == recent ? _recentCount : null);
      final digest = SharedState.digestOf(both);
      if (digest == seen.digest) break; // Nothing here that is not there.
      final answer = await _api.store(vault, section,
          base: seen.version,
          body: await LinkCrypto.sealPacked(both, key, context));
      if (answer.stored) {
        seen = (version: answer.now.version, content: both, digest: digest);
        break;
      }
      seen = await take(answer.now);
    }
    _seen[section] = seen;
    return result;
  }
}
