import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/platform/television.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_typography.dart';
import '../../../data/providers.dart';
import '../../../data/sources/playlist_source.dart' show SourceException;
import '../../../data/sync/lan_pairing.dart';
import '../../../data/sync/pairing_service.dart';
import '../../../data/sync/sync_providers.dart';
import 'pair_scan_screen.dart';

/// The sending side of pairing — the phone that is already set up.
///
/// Takes the code shown on the TV and pushes this device's playlists and sync
/// settings to it.
class PairTvScreen extends ConsumerStatefulWidget {
  const PairTvScreen({super.key});

  @override
  ConsumerState<PairTvScreen> createState() => _PairTvScreenState();
}

class _PairTvScreenState extends ConsumerState<PairTvScreen> {
  final _code = TextEditingController();
  bool _sending = false;
  String? _error;
  String? _done;

  @override
  void initState() {
    super.initState();
    // On an iPhone, have iOS ask for local-network access now, while the user
    // walks to the TV, instead of in the middle of the first send.
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
      LanPairingClient.primeLocalNetworkAccess();
    }
  }

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }

  /// [host] and [port] are where the television is listening, when a scan
  /// told us. Without them the TV is found from the code itself, which carries
  /// its address on the home network.
  ///
  /// Nothing has to be set up on this phone first: the playlists go straight
  /// to the TV over the local network. Sync settings travel along only when
  /// this phone has sync switched on, so a TV paired from a synced phone
  /// syncs too.
  Future<void> _send({String? host, int? port}) async {
    setState(() {
      _sending = true;
      _error = null;
      _done = null;
    });
    try {
      // getAccounts resolves each password from the keychain, which is what
      // makes the TV need no typing at all.
      final accounts = await ref.read(accountRepositoryProvider).getAccounts();
      if (accounts.isEmpty) {
        setState(() {
          _error = 'There are no playlists on this phone to send.';
          _sending = false;
        });
        return;
      }
      final config = await ref.read(syncConfigProvider.future);
      final prefs = await ref.read(preferencesProvider.future);
      await LanPairingClient().send(
        code: _code.text,
        host: host,
        port: port,
        payload: PairingPayload(
          accounts: accounts,
          sync: config.isConfigured ? config : null,
          tmdbApiKey: prefs.tmdbApiKey,
        ),
      );
      if (!mounted) return;
      final playlists = accounts.length == 1
          ? '1 playlist'
          : '${accounts.length} playlists';
      setState(() {
        _done = config.isConfigured
            ? 'Sent $playlists and your sync settings.'
            : 'Sent $playlists.';
        _sending = false;
      });
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _error = e is SourceException
              ? e.message
              : 'Could not send to your TV. Details: $e';
          _sending = false;
        });
      }
    }
  }

  /// Camera path: reads the code and the TV's address off its QR and sends
  /// straight away — nothing to type, nothing to confirm.
  Future<void> _scan() async {
    final result = await Navigator.of(context).push<PairScan>(
        MaterialPageRoute(builder: (_) => const PairScanScreen()));
    if (result == null || !mounted) return;
    setState(() => _code.text = result.code);
    await _send(host: result.host, port: result.port);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Set up a TV')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          if (_done != null) ...[
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: AppColors.surfaceElevated,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  Icon(Icons.check_circle_outline,
                      color: AppColors.accentAlt),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(_done!, style: AppTypography.body),
                        const SizedBox(height: 4),
                        Text('Your TV should be ready now.',
                            style: TextStyle(
                                color: AppColors.textSecondary, fontSize: 12)),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 20),
          ],
          Text(
            'On your TV, open Dawn Player and go to Settings → Pair with your '
            'phone. Enter the code it shows here, or scan the square beside it.',
            style: TextStyle(color: AppColors.textSecondary, height: 1.4),
          ),
          const SizedBox(height: 20),
          TextField(
            controller: _code,
            autofocus: true,
            textCapitalization: TextCapitalization.characters,
            autocorrect: false,
            maxLength: 6,
            style: const TextStyle(
                fontSize: 28, letterSpacing: 8, fontWeight: FontWeight.w700),
            textAlign: TextAlign.center,
            inputFormatters: [
              // The alphabet the TV draws from — letters and digits only, and
              // always upper case, so a lower-case entry still matches.
              FilteringTextInputFormatter.allow(RegExp('[A-Za-z0-9]')),
              TextInputFormatter.withFunction((old, next) =>
                  next.copyWith(text: next.text.toUpperCase())),
            ],
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              labelText: 'Code from your TV',
              counterText: '',
            ),
            // The Send button below reads the length; without this it would
            // only wake up on submit.
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _send(),
          ),
          // Phones only: a television has no camera to point, and the desktop
          // build has no scanner. The typed code stays for both.
          if (!isTelevisionOf(ref) &&
              (defaultTargetPlatform == TargetPlatform.android ||
                  defaultTargetPlatform == TargetPlatform.iOS)) ...[
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: _sending ? null : _scan,
              icon: const Icon(Icons.qr_code_scanner),
              label: const Text('Scan the code on the TV instead'),
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(_error!, style: TextStyle(color: AppColors.error)),
          ],
          const SizedBox(height: 20),
          FilledButton.icon(
            onPressed: _sending || _code.text.length < 6 ? null : _send,
            icon: _sending
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.cast),
            label: Text(_sending ? 'Connecting to your TV…' : 'Send to TV'),
          ),
          const SizedBox(height: 24),
          Text(
            'Your phone and TV need to be on the same Wi-Fi. This sends your '
            'playlists — including their passwords — straight to the TV over '
            'your home network, so nothing has to be typed on it. Nothing goes '
            'through the internet. If you use sync, its settings go along too.',
            style: TextStyle(
                color: AppColors.textSecondary, fontSize: 12, height: 1.4),
          ),
        ],
      ),
    );
  }
}
