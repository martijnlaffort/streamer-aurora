import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_typography.dart';
import '../../../data/cast/cast_service.dart';
import '../../../data/link/link_providers.dart';
import '../../../data/link/link_store.dart';

enum CastKind { dawnTv, chromecast, airPlay }

/// What was chosen in the picker.
class CastPick {
  /// A Chromecast is connecting; the caller loads the stream on it.
  const CastPick.chromecast()
      : kind = CastKind.chromecast,
        tv = null;

  /// AirPlay (iPhone): the caller hands the stream to [CastService.airPlay],
  /// which opens Apple's own device list.
  const CastPick.airPlay()
      : kind = CastKind.airPlay,
        tv = null;

  /// Dawn Player on a paired television plays it itself.
  const CastPick.dawnTv(LinkPeer this.tv) : kind = CastKind.dawnTv;

  final CastKind kind;
  final LinkPeer? tv;
}

/// Device chooser for casting.
///
/// Built here rather than using the Cast SDK's own dialog: that one is a
/// phone-shaped Material view that cannot be driven with a D-pad, so it would be
/// unusable on the television build and look foreign everywhere else. On an
/// iPhone it also carries an AirPlay row, since AirPlay devices cannot be
/// listed — Apple's own list opens from there.
///
/// Paired televisions come first: they play every format, with subtitles and
/// languages, where the others play some. [chromecastRefusal] and
/// [airPlayRefusal] say why this particular stream cannot go there, and turn
/// those rows off.
///
/// Returns what was picked, or null when the user backed out.
Future<CastPick?> showCastPicker(
  BuildContext context, {
  String? chromecastRefusal,
  String? airPlayRefusal,
}) {
  return showModalBottomSheet<CastPick>(
    context: context,
    backgroundColor: AppColors.surface,
    builder: (context) => SafeArea(
      child: SingleChildScrollView(
        child: _CastPicker(
          chromecastRefusal: chromecastRefusal,
          airPlayRefusal: airPlayRefusal,
        ),
      ),
    ),
  );
}

class _CastPicker extends ConsumerWidget {
  const _CastPicker({this.chromecastRefusal, this.airPlayRefusal});

  final String? chromecastRefusal;
  final String? airPlayRefusal;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final devices = ref.watch(castDevicesProvider);
    final status = ref.watch(castStatusProvider).value ?? const CastStatus();
    final airPlay = ref.read(castServiceProvider).offersAirPlay;
    final televisions = [
      for (final peer
          in ref.watch(linkPeersProvider).value ?? const <LinkPeer>[])
        if (peer.canCall) peer,
    ];

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
          child: Row(
            children: [
              Text('Play on', style: AppTypography.title),
              const Spacer(),
              if (status.isCasting)
                TextButton(
                  onPressed: () async {
                    await ref.read(castServiceProvider).disconnect();
                    if (context.mounted) Navigator.pop(context);
                  },
                  child: const Text('Stop'),
                ),
            ],
          ),
        ),
        for (final (i, tv) in televisions.indexed)
          ListTile(
            autofocus: i == 0,
            leading: Icon(Icons.tv, color: AppColors.accent),
            title: Text(tv.name),
            subtitle: Text('Dawn Player. Has to be open on the TV',
                style: TextStyle(color: AppColors.textSecondary)),
            onTap: () => Navigator.pop(context, CastPick.dawnTv(tv)),
          ),
        if (televisions.isEmpty)
          ListTile(
            leading: Icon(Icons.add_to_queue, color: AppColors.textSecondary),
            title: const Text('Connect a TV with Dawn Player'),
            subtitle: Text('Plays every film, with subtitles, over your Wi-Fi',
                style: TextStyle(color: AppColors.textSecondary)),
            onTap: () {
              final router = GoRouter.of(context);
              Navigator.pop(context);
              router.push('/pair/send');
            },
          ),
        if (airPlay)
          ListTile(
            enabled: airPlayRefusal == null,
            leading: Icon(Icons.airplay, color: AppColors.textSecondary),
            title: const Text('AirPlay'),
            subtitle: Text(airPlayRefusal ?? 'Apple TV and AirPlay TVs',
                style: TextStyle(color: AppColors.textSecondary)),
            onTap: () => Navigator.pop(context, const CastPick.airPlay()),
          ),
        devices.when(
          loading: () => Padding(
            padding: EdgeInsets.all(28),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2)),
                SizedBox(width: 12),
                Text('Looking for devices…',
                    style: TextStyle(color: AppColors.textSecondary)),
              ],
            ),
          ),
          error: (e, _) => Padding(
            padding: const EdgeInsets.all(24),
            child: Text('$e',
                style: TextStyle(color: AppColors.error)),
          ),
          data: (list) {
            if (list.isEmpty) {
              return Padding(
                padding: EdgeInsets.fromLTRB(24, 12, 24, 28),
                child: Text(
                  'No Chromecasts found on this Wi-Fi.',
                  style: TextStyle(color: AppColors.textSecondary),
                ),
              );
            }
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final (i, device) in list.indexed)
                  ListTile(
                    enabled: chromecastRefusal == null,
                    autofocus: i == 0 && televisions.isEmpty,
                    leading: Icon(
                      device.connected ? Icons.cast_connected : Icons.cast,
                      color: device.connected
                          ? AppColors.accent
                          : AppColors.textSecondary,
                    ),
                    title: Text(device.name),
                    subtitle: chromecastRefusal != null
                        ? Text(chromecastRefusal!)
                        : device.description == null
                            ? null
                            : Text(device.description!,
                                maxLines: 1, overflow: TextOverflow.ellipsis),
                    onTap: () async {
                      await ref.read(castServiceProvider).connect(device.id);
                      if (context.mounted) {
                        Navigator.pop(context, const CastPick.chromecast());
                      }
                    },
                  ),
                const SizedBox(height: 12),
              ],
            );
          },
        ),
      ],
    );
  }
}
