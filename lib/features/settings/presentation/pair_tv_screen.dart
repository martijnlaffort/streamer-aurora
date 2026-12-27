import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/platform/television.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_typography.dart';
import '../../../data/cloud/cloud_providers.dart';
import '../../../data/link/link_providers.dart';
import '../../../data/providers.dart';
import '../../../data/sources/playlist_source.dart' show SourceException;
import '../../../data/sync/lan_pairing.dart';
import '../../../data/sync/pairing_payload.dart';
import '../../../data/sync/sync_providers.dart';
import '../../../data/sync/sync_trigger.dart';
import 'pair_scan_screen.dart';

/// The sending side of pairing — the phone that is already set up.
///
/// Takes the code shown on the TV and sends it everything this device has. The
/// two stay paired from then on; see LinkService.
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
  /// Nothing has to be set up on this phone first: everything goes straight to
  /// the TV over the local network.
  Future<void> _send({String? host, int? port, String? key}) async {
    setState(() {
      _sending = true;
      _error = null;
      _done = null;
    });
    try {
      final link = ref.read(linkServiceProvider);
      final television = isTelevisionOf(ref);
      final config = await ref.read(syncConfigProvider.future);
      final prefs = await ref.read(preferencesProvider.future);
      if (prefs.titleLanguage == null) {
        // Following this phone's language is a choice too, and the TV may be
        // set to another one.
        await ref.read(savePreferencesProvider)(
            prefs.copyWith(titleLanguage: deviceTitleLanguage()));
      }
      final cloud = ref.read(cloudSyncProvider);
      await cloud.ensure();
      final payload = PairingPayload(
        deviceId: await link.deviceId(),
        deviceName: await thisDeviceName(television: television),
        state: await ref.read(sharedStateProvider).collect(),
        sync: config.isConfigured ? config : null,
        cloud: await cloud.share(),
      );
      if (payload.playlistCount == 0) {
        setState(() {
          _error = 'There is no playlist on this phone that a TV can use. A '
              'playlist opened from a file only works on the device it is on.';
          _sending = false;
        });
        return;
      }
      final tv = await LanPairingClient().send(
        code: _code.text,
        host: host,
        port: port,
        key: key,
        payload: payload,
      );
      await link.addPeer(tv.copyWith(lastSyncAt: DateTime.now().toUtc()));
      ref.read(syncTriggerProvider).ping();
      if (!mounted) return;
      setState(() {
        _done = 'Paired with ${tv.name}.';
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
    await _send(host: result.host, port: result.port, key: result.key);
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
                        Text(
                            'Your playlists, watch progress and My List are on '
                            'it, and stay the same on both from now on. You '
                            'can also send a film to it with the cast button.',
                            style: TextStyle(
                                color: AppColors.textSecondary, fontSize: 12)),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 20),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Done'),
            ),
            const SizedBox(height: 8),
            TextButton(
              onPressed: () => setState(() {
                _done = null;
                _code.clear();
              }),
              child: const Text('Pair another device'),
            ),
          ] else ..._form(),
        ],
      ),
    );
  }

  List<Widget> _form() => [
        Text(
          'On your TV, open Dawn Player and choose Pair with your '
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
          'Your phone and TV need to be on the same Wi-Fi for this. Your '
          'playlists and their passwords go straight to the TV, encrypted, so '
          'nothing has to be typed there. After that the two stay the same, '
          'also when one of them is off.',
          style: TextStyle(
              color: AppColors.textSecondary, fontSize: 12, height: 1.4),
        ),
      ];
}
