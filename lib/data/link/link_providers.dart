import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../cloud/cloud_providers.dart';
import '../providers.dart';
import '../sync/sync_providers.dart' show syncConfigStoreProvider;
import 'link_service.dart';
import 'link_store.dart';
import 'remote_playback.dart';
import 'shared_state.dart';

final linkStoreProvider = Provider<LinkStore>((ref) => SecureLinkStore());

final sharedStateProvider = Provider<SharedState>((ref) => SharedState(
      accounts: ref.watch(accountRepositoryProvider),
      progress: ref.watch(watchProgressRepositoryProvider),
      favorites: ref.watch(favoritesRepositoryProvider),
      overrides: ref.watch(catalogOverridesRepositoryProvider),
      preferences: ref.watch(preferencesRepositoryProvider),
      stamps: ref.watch(syncConfigStoreProvider),
      seriesOf: (episodeId) async {
        final account = await ref.read(activeAccountProvider.future);
        if (account == null) return null;
        final episode = await ref
            .read(catalogRepositoryProvider)
            .episodeById(account, episodeId);
        return episode?.seriesId;
      },
    ));

final linkServiceProvider = Provider<LinkService>((ref) {
  final service = LinkService(
    store: ref.watch(linkStoreProvider),
    state: ref.watch(sharedStateProvider),
    playback: ref.watch(remotePlaybackProvider),
    cloud: ref.watch(cloudSyncProvider),
    // The clock the edits are stamped with. "How far apart are our clocks" has
    // to be about the same one.
    clock: ref.watch(serverClockProvider).now,
  );
  ref.onDispose(service.dispose);
  return service;
});

/// The devices this one is paired with, kept current.
final linkPeersProvider = StreamProvider<List<LinkPeer>>((ref) async* {
  final service = ref.watch(linkServiceProvider);
  yield await service.peers();
  await for (final _ in service.peersChanged) {
    yield await service.peers();
  }
});

/// What to call this device on the other one: "Living Room TV", "Pixel 9".
Future<String> thisDeviceName({required bool television}) async {
  final fallback = television
      ? 'TV'
      : Platform.isIOS
          ? 'iPhone'
          : Platform.isAndroid
              ? 'Phone'
              : 'Computer';
  if (Platform.isAndroid) {
    try {
      final name = await const MethodChannel('dawnplayer/platform')
          .invokeMethod<String>('deviceName');
      if (name != null && name.trim().isNotEmpty) return name.trim();
    } on Object {
      // An older native side.
    }
    return fallback;
  }
  // iOS answers "localhost" unless the app has an entitlement for the name.
  final host = Platform.localHostname.split('.').first;
  return host.isEmpty || host == 'localhost' ? fallback : host;
}
