import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_typography.dart';
import '../../../core/widgets/error_view.dart';
import '../../../data/providers.dart';
import '../../../data/sources/playlist_source.dart' show SourceException;
import '../../../data/sync/lan_pairing.dart';
import '../../../data/sync/pairing_service.dart';
import '../../../data/sync/sync_providers.dart';
import '../../home/home_providers.dart';
import 'pair_scan_screen.dart';

/// The receiving side of pairing — normally the TV.
///
/// Shows a short code and a QR, and waits for a phone on the same Wi-Fi to
/// send its playlists (and sync settings, if it uses sync) straight to this
/// device — no server in between and nothing typed on a remote. See
/// [LanPairingHost].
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

  /// Whether the phone's sync settings came along, which decides what the
  /// success screen promises.
  bool _syncOn = false;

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
    try {
      await host.start();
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
      (payload) => _received(host, payload),
      onError: (Object e) {
        if (!identical(_host, host)) return;
        _expiry?.cancel();
        host.close();
        if (mounted) setState(() => _error = e);
      },
    );
  }

  Future<void> _received(LanPairingHost host, PairingPayload payload) async {
    if (!identical(_host, host)) return;
    _expiry?.cancel();
    await host.close();
    try {
      await _apply(payload);
    } on Object catch (e) {
      if (mounted) {
        setState(() => _error = SourceException(
            'Your phone sent its settings, but they could not be saved on '
            'this device. Details: $e',
            e));
      }
    }
  }

  /// Writes the received configuration to this device.
  Future<void> _apply(PairingPayload payload) async {
    final accounts = ref.read(accountRepositoryProvider);
    for (final account in payload.accounts) {
      // saveAccount is an upsert keyed by the derived id, so pairing twice, or
      // pairing a playlist that was already added by hand, changes nothing.
      await accounts.saveAccount(account);
    }
    if (payload.accounts.isNotEmpty) {
      await accounts.setActiveAccount(payload.accounts.first.id);
    }
    // The TMDB key fills in only where this device has none — a key someone
    // already entered here is theirs to keep.
    final tmdbKey = payload.tmdbApiKey?.trim() ?? '';
    if (tmdbKey.isNotEmpty) {
      final prefs = await ref.read(preferencesProvider.future);
      if (prefs.tmdbApiKey == null || prefs.tmdbApiKey!.isEmpty) {
        await ref
            .read(preferencesRepositoryProvider)
            .save(prefs.copyWith(tmdbApiKey: tmdbKey));
        ref.invalidate(preferencesProvider);
      }
    }
    final sync = payload.sync;
    var pulled = false;
    if (sync != null && (sync.token?.isNotEmpty ?? false)) {
      await ref.read(syncConfigStoreProvider).save(sync);
      ref.invalidate(syncConfigProvider);
      ref.invalidate(syncServiceProvider);
      // Pull watch history and favourites now. Pairing brings the account and
      // the sync credentials, but Continue Watching and My List live on the
      // sync backend, NOT in the pairing payload — without this they stay empty
      // until the next launch, and the "watch history is on this device now"
      // message below would simply be false. A backend that is unreachable, or
      // a phone that has not pushed yet, just leaves them empty rather than
      // failing the pairing.
      try {
        final result = await runSync(ref);
        pulled = result?.ok ?? false;
      } on Object {
        // Non-fatal: the account and sync config are saved either way, and the
        // next automatic sync (launch/resume/periodic) will pull the history.
      }
    }
    ref.invalidate(accountsProvider);
    ref.invalidate(activeAccountProvider);
    // The rails are resolved from what was just pulled.
    ref.invalidate(homeDataProvider);
    ref.invalidate(myListProvider);
    if (!mounted) return;
    setState(() {
      _syncOn = sync?.token?.isNotEmpty ?? false;
      final n = payload.accounts.length;
      _done = 'Paired. ${n == 1 ? '1 playlist' : '$n playlists'} added'
          '${sync?.token?.isNotEmpty ?? false ? ', sync switched on' : ''}'
          '${pulled ? '. Watch history and My List synced' : ''}.';
    });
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
            _syncOn
                ? 'Your watch history and My List will fill in automatically '
                    'over the next moment, and stay in sync from now on.'
                : 'Your playlists are on this device now.',
            textAlign: TextAlign.center,
            style: TextStyle(color: AppColors.textSecondary),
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
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('On your phone, open Dawn Player and go to',
            style: TextStyle(color: AppColors.textSecondary)),
        const SizedBox(height: 4),
        Text('Settings → Set up a TV', style: AppTypography.title),
        const SizedBox(height: 28),
        // The QR carries the code AND this device's address on the home
        // network, so a scan pairs in one step with nothing typed on either
        // device. The code stays underneath for a phone with no camera — it
        // carries enough of the address to find this device on its own.
        Container(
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
            ),
            size: 200,
            backgroundColor: Colors.white,
          ),
        ),
        const SizedBox(height: 16),
        Text('Scan this, or enter the code:',
            style: TextStyle(color: AppColors.textSecondary)),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 20),
          decoration: BoxDecoration(
            color: AppColors.surfaceElevated,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Text(
            // Spaced out: this is read across a room and typed on a phone.
            host.code.split('').join(' '),
            style: TextStyle(
              fontSize: 44,
              fontWeight: FontWeight.w700,
              letterSpacing: 2,
              color: AppColors.textPrimary,
            ),
          ),
        ),
        const SizedBox(height: 24),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                    strokeWidth: 2, color: AppColors.accent)),
            SizedBox(width: 10),
            Text('Waiting for your phone…',
                style: TextStyle(color: AppColors.textSecondary)),
          ],
        ),
        const SizedBox(height: 16),
        Text(
            'Your phone must be on the same Wi-Fi as this TV. '
            'The code expires in 10 minutes.',
            textAlign: TextAlign.center,
            style: TextStyle(color: AppColors.textSecondary, fontSize: 12)),
      ],
    );
  }
}
