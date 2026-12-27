import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../link/link_providers.dart';
import '../providers.dart';
import '../sync/playback_activity.dart';
import 'cloud_api.dart';
import 'cloud_store.dart';
import 'cloud_sync.dart';

/// The server paired devices sync through. Not a setting: it cannot read what
/// it stores, so there is nothing to choose.
final cloudUrlProvider = Provider<String>((ref) => const String.fromEnvironment(
    'DAWN_CLOUD_URL',
    defaultValue: 'https://aurora.laffort.nl'));

final cloudStoreProvider = Provider<CloudStore>((ref) => SecureCloudStore());

final cloudSyncProvider = Provider<CloudSync>((ref) {
  final clock = ref.watch(serverClockProvider);
  final sync = CloudSync(
    store: ref.watch(cloudStoreProvider),
    api: CloudApi(baseUrl: ref.watch(cloudUrlProvider), clock: clock),
    state: ref.watch(sharedStateProvider),
    isPlaying: () => ref.read(playbackActivityProvider).isPlaying,
    clock: clock.now,
  );
  ref.onDispose(sync.dispose);
  return sync;
});

/// For the settings screen, kept current.
final cloudStateProvider = StreamProvider<CloudState>((ref) async* {
  final sync = ref.watch(cloudSyncProvider);
  yield await sync.state();
  yield* sync.changes;
});
