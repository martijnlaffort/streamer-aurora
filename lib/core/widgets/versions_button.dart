import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/providers.dart';
import '../../data/repositories/catalog_repository.dart' show TitleVersion;
import '../../domain/models/models.dart';
import '../matching/title_language.dart';
import '../theme/app_colors.dart';
import 'focus_highlight.dart';

/// Every version of a film on the line, for its detail page.
final movieVersionsProvider = FutureProvider.autoDispose
    .family<List<TitleVersion<Movie>>, String>((ref, movieId) async {
  final account = await ref.watch(activeAccountProvider.future);
  if (account == null) return const [];
  ref.watch(titleLanguageProvider);
  return ref.watch(catalogRepositoryProvider).movieVersions(account, movieId);
});

/// As [movieVersionsProvider], for a series.
final seriesVersionsProvider = FutureProvider.autoDispose
    .family<List<TitleVersion<Series>>, String>((ref, seriesId) async {
  final account = await ref.watch(activeAccountProvider.future);
  if (account == null) return const [];
  ref.watch(titleLanguageProvider);
  return ref.watch(catalogRepositoryProvider).seriesVersions(account, seriesId);
});

/// One line of the version list: "Dutch", "English · 4K".
String versionLabel(String name, String? language) => [
      titleLanguageLabel(language) ?? 'Language not stated',
      ?titleQualityLabel(name),
    ].join(' · ');

/// The way to the versions of a title that lists leave out: names the version
/// on screen, and opens the rest. Not there when there is only one.
class VersionsButton<T> extends StatelessWidget {
  const VersionsButton({
    super.key,
    required this.versions,
    required this.currentId,
    required this.idOf,
    required this.nameOf,
    required this.onPicked,
  });

  final List<TitleVersion<T>> versions;
  final String currentId;
  final String Function(T) idOf;
  final String Function(T) nameOf;
  final ValueChanged<String> onPicked;

  @override
  Widget build(BuildContext context) {
    if (versions.length < 2) return const SizedBox.shrink();
    final current =
        versions.where((v) => idOf(v.item) == currentId).firstOrNull;
    return FocusHighlight(
      borderRadius: 20,
      child: TextButton.icon(
        onPressed: () => _pick(context),
        icon: const Icon(Icons.translate, size: 18),
        label: Text(current == null
            ? 'Other versions (${versions.length})'
            : '${versionLabel(nameOf(current.item), current.language)} · '
                '${versions.length - 1} other '
                '${versions.length == 2 ? 'version' : 'versions'}'),
      ),
    );
  }

  Future<void> _pick(BuildContext context) async {
    final picked = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        backgroundColor: AppColors.surface,
        title: const Text('Versions'),
        children: [
          for (final v in versions)
            ListTile(
              autofocus: idOf(v.item) == currentId,
              leading: Icon(
                  idOf(v.item) == currentId ? Icons.check : null,
                  color: AppColors.accent),
              title: Text(versionLabel(nameOf(v.item), v.language)),
              onTap: () => Navigator.pop(context, idOf(v.item)),
            ),
        ],
      ),
    );
    if (picked != null && picked != currentId) onPicked(picked);
  }
}
