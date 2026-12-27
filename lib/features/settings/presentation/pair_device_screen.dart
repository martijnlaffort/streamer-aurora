import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../../core/platform/television.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_typography.dart';
import '../../../core/widgets/error_view.dart';
import '../../../core/widgets/focus_highlight.dart';
import '../../../data/cloud/cloud_providers.dart';
import '../../../data/link/link_providers.dart';
import '../../../data/providers.dart';
import '../../../data/sources/playlist_source.dart' show SourceException;
import '../../../data/sync/lan_pairing.dart';
import '../../../data/sync/sync_providers.dart';
import '../../../data/sync/sync_trigger.dart';
import 'pair_scan_screen.dart';

/// The receiving side of pairing — normally the TV.
///
/// Shows a short code and a QR, and waits for a phone on the same Wi-Fi to send
/// everything it has straight to this device: no server in between and nothing
/// typed on a remote. From then on the two keep each other up to date. See
/// [LanPairingHost] and LinkService.
class PairDeviceScreen extends ConsumerStatefulWidget {
  const PairDeviceScreen({super.key});

  @override
  ConsumerState<PairDeviceScreen> createState() => _PairDeviceScreenState();
}

class _PairDeviceScreenState extends ConsumerState<PairDeviceScreen> {
  /// How long a code stays valid. Long enough to find the phone and open the
  /// app; short enough that a code left on screen does not stay guessable.
  static const _lifetime = Duration(minutes: 10);

  LanPairingHost? _host;
  Timer? _expiry;
  Object? _error;
  bool _starting = false;
  String? _done;

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void dispose() {
    _expiry?.cancel();
    _host?.close();
    super.dispose();
  }

  Future<void> _start() async {
    _expiry?.cancel();
    await _host?.close();
    _host = null;
    if (!mounted) return;
    setState(() {
      _starting = true;
      _error = null;
      _done = null;
    });
    final host = LanPairingHost();
    final link = ref.read(linkServiceProvider);
    final television = isTelevisionOf(ref);
    try {
      await host.start((
        id: await link.deviceId(),
        name: await thisDeviceName(television: television),
        // Open before the phone is told where to call.
        linkPort: await link.listen(),
      ));
    } on Object catch (e) {
      await host.close();
      if (mounted) setState(() => (_error = e, _starting = false));
      return;
    }
    if (!mounted) {
      await host.close();
      return;
    }
    setState(() {
      _host = host;
      _starting = false;
    });
    _expiry = Timer(_lifetime, () {
      if (!identical(_host, host)) return;
      host.close();
      if (mounted) {
        setState(() => _error = const SourceException(
            'This pairing code has expired. Start again.'));
      }
    });
    // Typed as void so the error handler may return nothing.
    host.received.then<void>(
      (result) => _received(host, result),
      onError: (Object e) {
        if (!identical(_host, host)) return;
        _expiry?.cancel();
        host.close();
        if (mounted) setState(() => _error = e);
      },
    );
  }

  Future<void> _received(LanPairingHost host, PairingResult result) async {
    if (!identical(_host, host)) return;
    _expiry?.cancel();
    await host.close();
    try {
      await _apply(result);
    } on Object catch (e) {
      if (mounted) {
        setState(() => _error = SourceException(
            'Your phone sent its settings, but they could not be saved on '
            'this device. Details: $e',
            e));
      }
    }
  }

  /// Makes this device the same as the phone, and remembers the phone.
  Future<void> _apply(PairingResult result) async {
    final (:payload, :phone) = result;
    final merged =
        await ref.read(sharedStateProvider).merge(payload.state, pairing: true);
    // The phone's playlist is the one to show, also on a device that already
    // had one.
    final first = (payload.state['accounts'] as List?)?.firstOrNull;
    if (first is Map && first['id'] is String) {
      await ref
          .read(accountRepositoryProvider)
          .setActiveAccount(first['id'] as String);
    }
    await ref
        .read(linkServiceProvider)
        .addPeer(phone.copyWith(lastSyncAt: DateTime.now().toUtc()));
    await ref.read(cloudSyncProvider).adopt(payload.cloud);
    final sync = payload.sync;
    if (sync != null && (sync.token?.isNotEmpty ?? false)) {
      await ref.read(syncConfigStoreProvider).save(sync);
      ref.invalidate(syncConfigProvider);
      ref.invalidate(syncServiceProvider);
    }
    if (!mounted) return;
    ref.invalidate(preferencesProvider);
    ref.invalidate(accountsProvider);
    ref.invalidate(activeAccountProvider);
    ref.invalidate(catalogOverridesProvider);
    setState(() {
      final n = payload.playlistCount;
      _done = 'Paired with ${phone.name}. '
          '${n == 1 ? '1 playlist' : '$n playlists'} added.';
    });
    // Fetches the films and series the phone's history is about, so Continue
    // Watching has something to show. Left to the app: it can take a moment,
    // and this screen may be closed before it is done.
    ref.read(linkServiceProvider).announce(merged);
    ref.read(syncTriggerProvider).ping();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Pair with your phone')),
      body: Padding(
        padding: const EdgeInsets.all(24),
        child: Center(child: _body()),
      ),
    );
  }

  Widget _body() {
    if (_done != null) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.check_circle_outline,
              color: AppColors.accentAlt, size: 48),
          const SizedBox(height: 16),
          Text(_done!, textAlign: TextAlign.center, style: AppTypography.title),
          const SizedBox(height: 8),
          Text(
            'Your watch history and My List will fill in over the next moment, '
            'and stay the same on both from now on.',
            textAlign: TextAlign.center,
            style: TextStyle(color: AppColors.textSecondary),
          ),
          const SizedBox(height: 24),
          FocusHighlight(
            borderRadius: 20,
            child: FilledButton(
              autofocus: true,
              onPressed: () => context.go('/'),
              child: const Text('Start watching'),
            ),
          ),
        ],
      );
    }
    if (_error != null) {
      return ErrorView(error: _error!, onRetry: _start);
    }
    final host = _host;
    if (_starting || host == null) {
      return CircularProgressIndicator(color: AppColors.accent);
    }
    // The QR carries the code AND this device's address on the home network,
    // so a scan pairs in one step with nothing typed on either device. The code
    // is there for a phone with no camera — it carries enough of the address to
    // find this device on its own.
    final scan = Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
      ),
      child: QrImageView(
        data: PairScanScreen.uriFor(
          code: host.code,
          host: host.address.address,
          port: host.port,
          key: host.publicKey,
        ),
        size: 220,
        backgroundColor: Colors.white,
      ),
    );
    final details = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('On your phone, open Dawn Player and go to',
            textAlign: TextAlign.center,
            style: TextStyle(color: AppColors.textSecondary)),
        const SizedBox(height: 4),
        Text('Settings → Devices & sync → Set up a TV',
            textAlign: TextAlign.center, style: AppTypography.title),
        const SizedBox(height: 20),
        Text('Scan the square, or enter this code:',
            style: TextStyle(color: AppColors.textSecondary)),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 14),
          decoration: BoxDecoration(
            color: AppColors.surfaceElevated,
            borderRadius: BorderRadius.circular(14),
          ),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              // Spaced out: this is read across a room and typed on a phone.
              host.code.split('').join(' '),
              maxLines: 1,
              style: TextStyle(
                fontSize: 40,
                fontWeight: FontWeight.w700,
                letterSpacing: 2,
                color: AppColors.textPrimary,
              ),
            ),
          ),
        ),
        const SizedBox(height: 20),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                    strokeWidth: 2, color: AppColors.accent)),
            const SizedBox(width: 10),
            Text('Waiting for your phone…',
                style: TextStyle(color: AppColors.textSecondary)),
          ],
        ),
        const SizedBox(height: 12),
        Text(
            'Your phone must be on the same Wi-Fi. '
            'The code expires in 10 minutes.',
            textAlign: TextAlign.center,
            style: TextStyle(color: AppColors.textSecondary, fontSize: 12)),
      ],
    );
    // Side by side where there is width for it. Stacked, a television is not
    // tall enough: the code, the one thing to be read, was below the screen.
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        child: constraints.maxWidth >= 640
            ? Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  scan,
                  const SizedBox(width: 40),
                  Flexible(child: details),
                ],
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                children: [scan, const SizedBox(height: 24), details],
              ),
      ),
    );
  }
}
