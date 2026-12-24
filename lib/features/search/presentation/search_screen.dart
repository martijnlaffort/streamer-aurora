import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/platform/television.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/widgets/error_view.dart';
import '../../../core/theme/app_typography.dart';
import '../../../data/providers.dart';
import '../../../core/matching/title_label.dart';
import '../../../core/matching/title_language.dart';
import '../../../domain/models/models.dart';
import '../../player/player_request.dart';
import '../../player/presentation/cast_controls.dart';
import '../search_results.dart';

class SearchScreen extends ConsumerStatefulWidget {
  const SearchScreen({super.key});

  @override
  ConsumerState<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends ConsumerState<SearchScreen> {
  final _controller = TextEditingController();
  Timer? _debounce;
  String _query = '';

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.dispose();
    super.dispose();
  }

  void _onChanged(String value) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 250), () {
      if (!mounted) return;
      setState(() {
        _query = value;
        _expanded.clear();
      });
    });
  }

  /// Re-run a tapped recent search.
  void _runQuery(String q) {
    _debounce?.cancel();
    _controller.text = q;
    _controller.selection = TextSelection.collapsed(offset: q.length);
    setState(() {
      _query = q;
      _expanded.clear();
    });
  }

  /// Persist the current query as a recent search (on submit or result tap).
  Future<void> _record() async {
    final q = _query.trim();
    if (q.length < 2) return;
    await ref.read(searchHistoryRepositoryProvider).record(q);
    ref.invalidate(recentSearchesProvider);
  }

  void _playChannel(Channel channel) {
    _record();
    context.push(
      '/player',
      extra: PlayerRequest(
        queue: [
          PlayerItem(
            streamRef: StreamRef(
              accountId: channel.accountId,
              type: StreamType.live,
              streamId: channel.id,
            ),
            title: channel.displayName,
            contentKey: contentKeyFor(
                accountId: channel.accountId,
                type: StreamType.live,
                id: channel.id),
            isLive: true,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final results = ref.watch(searchResultsProvider(_query));
    // On a TV the field needs a visible edge and a ring when the remote is on
    // it; borderless, its only sign of focus was a blinking caret. A phone
    // keeps the clean app-bar field.
    final tv = isTelevisionOf(ref);
    InputBorder outline(Color color, double width) => OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: color, width: width),
        );

    return Scaffold(
      appBar: AppBar(
        title: TextField(
          controller: _controller,
          onChanged: _onChanged,
          onSubmitted: (_) => _record(),
          textInputAction: TextInputAction.search,
          // On a TV the search field is the only landing spot, so seed focus
          // there; on a phone, don't force the keyboard open on arrival.
          autofocus: isTelevisionOf(ref),
          autocorrect: false,
          decoration: InputDecoration(
            hintText: 'Search movies, series, channels…',
            border: tv ? outline(AppColors.surfaceElevated, 1) : InputBorder.none,
            enabledBorder:
                tv ? outline(AppColors.surfaceElevated, 1) : InputBorder.none,
            focusedBorder:
                tv ? outline(AppColors.focusRing, 3) : InputBorder.none,
            isDense: tv,
            contentPadding: tv
                ? const EdgeInsets.symmetric(horizontal: 14, vertical: 12)
                : null,
          ),
        ),
        actions: [
          if (_query.isNotEmpty)
            IconButton(
              icon: const Icon(Icons.clear),
              onPressed: () {
                _controller.clear();
                setState(() => _query = '');
              },
            ),
        ],
      ),
      body: results.when(
        skipLoadingOnReload: true,
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => ErrorView(error: e, onRetry: () => ref.invalidate(searchResultsProvider(_query))),
        data: (data) {
          if (_query.trim().length < 2) {
            return _RecentSearches(
              onTapQuery: _runQuery,
              onRemove: (q) async {
                await ref.read(searchHistoryRepositoryProvider).remove(q);
                ref.invalidate(recentSearchesProvider);
              },
              onClear: () async {
                await ref.read(searchHistoryRepositoryProvider).clear();
                ref.invalidate(recentSearchesProvider);
              },
            );
          }
          if (data.isEmpty) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('Nothing found for “${_query.trim()}”.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: AppColors.textSecondary)),
                    const SizedBox(height: 8),
                    Text(_catalogueScopeHint,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            color: AppColors.textSecondary, fontSize: 13)),
                  ],
                ),
              ),
            );
          }
          return ListView(
            children: [
              // The kind with the best answer comes first: typing a film's name
              // should not mean scrolling past every channel that mentions it.
              for (final section in _sections(data)) ...section,
              // Films and series are searched over what has been cached; a big
              // line fills in over the first hours. When a search turns up
              // channels but no title, that gap is the likely reason, so say so
              // rather than let it read as "not on your line".
              if (data.movies.isEmpty && data.series.isEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
                  child: Text(_catalogueScopeHint,
                      style: TextStyle(
                          color: AppColors.textSecondary, fontSize: 13)),
                ),
              const SizedBox(height: 24),
            ],
          );
        },
      ),
    );
  }

  /// How many of each kind show before "Show all".
  static const _firstFew = 6;

  /// Kinds the viewer has opened up for the current query.
  final _expanded = <String>{};

  /// The result sections, best answer first.
  List<List<Widget>> _sections(SearchResults data) {
    final sections = <(double, List<Widget>)>[
      if (data.movies.isNotEmpty)
        (
          data.movies.first.score,
          _section('Films', data.movies, (hit) {
            final movie = hit.item;
            return _ResultTile(
              title: prettyTitle(movie.name, year: movie.year),
              imageUrl: movie.posterUrl,
              subtitle: _titleDetails(hit, movie.name, movie.year, movie.genre),
              onTap: () {
                _record();
                context.push('/movie/${movie.id}');
              },
            );
          }),
        ),
      if (data.series.isNotEmpty)
        (
          data.series.first.score,
          _section('Series', data.series, (hit) {
            final series = hit.item;
            return _ResultTile(
              title: prettyTitle(series.name, year: series.year),
              imageUrl: series.posterUrl,
              subtitle:
                  _titleDetails(hit, series.name, series.year, series.genre),
              onTap: () {
                _record();
                context.push('/series/${series.id}');
              },
            );
          }),
        ),
      if (data.channels.isNotEmpty)
        (
          data.channels.first.score,
          _section('Channels', data.channels, (hit) {
            final channel = hit.item;
            return _ResultTile(
              title: channel.displayName,
              imageUrl: channel.logoUrl,
              contain: true,
              onTap: () => _playChannel(channel),
              // Cast straight from the result; hides itself where casting is
              // not offered, so non-cast rows show nothing extra.
              trailing: CastButton(
                streamRef: StreamRef(
                  accountId: channel.accountId,
                  type: StreamType.live,
                  streamId: channel.id,
                ),
                title: channel.displayName,
                isLive: true,
              ),
            );
          }),
        ),
    ]..sort((a, b) => b.$1.compareTo(a.$1));
    return [for (final (_, widgets) in sections) widgets];
  }

  List<Widget> _section<T>(
    String title,
    List<SearchHit<T>> hits,
    Widget Function(SearchHit<T>) tile,
  ) {
    final all = _expanded.contains(title) || hits.length <= _firstFew + 1;
    return [
      _SectionHeader(title),
      for (final hit in all ? hits : hits.take(_firstFew)) tile(hit),
      if (!all)
        ListTile(
          leading: SizedBox(
              width: 40,
              child: Icon(Icons.expand_more, color: AppColors.textSecondary)),
          title: Text('Show all ${hits.length}'),
          onTap: () => setState(() => _expanded.add(title)),
        ),
    ];
  }

  /// "2010 · Drama · 4K · German · 9 other versions".
  String _titleDetails(
      SearchHit<Object> hit, String name, int? year, String? genre) {
    final others = hit.otherVersions;
    return [
      if (year != null) '$year',
      if (genre != null && genre.isNotEmpty) genre,
      ?titleQualityLabel(name),
      ?titleLanguageLabel(hit.language),
      if (others > 0) others == 1 ? '1 other version' : '$others other versions',
    ].join(' · ');
  }
}

/// Why a film or series a user knows they have might not show: catalogue search
/// only covers what is cached, and a big line is cached a category at a time
/// (see CatalogRepository.fillInBackground).
const _catalogueScopeHint =
    'A new playlist is still being read in the background, which can take a '
    'while. Opening a category adds it to search straight away.';

/// Empty-box state (PRD §8.6): recent searches, tap to re-run, swipe/× to
/// remove, or clear all. Falls back to a hint when there's no history.
class _RecentSearches extends ConsumerWidget {
  const _RecentSearches({
    required this.onTapQuery,
    required this.onRemove,
    required this.onClear,
  });

  final void Function(String) onTapQuery;
  final Future<void> Function(String) onRemove;
  final Future<void> Function() onClear;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final recent = ref.watch(recentSearchesProvider);
    return recent.maybeWhen(
      orElse: () => const SizedBox.shrink(),
      data: (queries) {
        if (queries.isEmpty) {
          return Center(
            child: Text('Search movies, series, and channels.',
                style: TextStyle(color: AppColors.textSecondary)),
          );
        }
        return ListView(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text('Recent searches', style: AppTypography.title),
                  TextButton(onPressed: onClear, child: const Text('Clear all')),
                ],
              ),
            ),
            for (final q in queries)
              ListTile(
                leading: Icon(Icons.history, color: AppColors.textSecondary),
                title: Text(q),
                trailing: IconButton(
                  icon: const Icon(Icons.close, size: 18),
                  color: AppColors.textSecondary,
                  onPressed: () => onRemove(q),
                ),
                onTap: () => onTapQuery(q),
              ),
          ],
        );
      },
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader(this.title);

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
      child: Text(title, style: AppTypography.title),
    );
  }
}

class _ResultTile extends StatelessWidget {
  const _ResultTile({
    required this.title,
    required this.onTap,
    this.imageUrl,
    this.subtitle,
    this.contain = false,
    this.trailing,
  });

  final String title;
  final String? imageUrl;
  final String? subtitle;
  final VoidCallback onTap;

  /// Channel logos are contained on a square tile; posters cover a 2:3 tile.
  final bool contain;

  /// Optional trailing control (the cast button on channel rows).
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      onTap: onTap,
      leading: contain
          ? Container(
              width: 44,
              height: 44,
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(
                color: AppColors.surfaceElevated,
                borderRadius: BorderRadius.circular(6),
              ),
              clipBehavior: Clip.antiAlias,
              child: imageUrl != null
                  ? CachedNetworkImage(
                      imageUrl: imageUrl!,
                      fit: BoxFit.contain,
                      memCacheWidth: 120,
                      errorWidget: (context, url, error) => Icon(
                          Icons.live_tv, color: AppColors.textSecondary))
                  : Icon(Icons.live_tv, color: AppColors.textSecondary),
            )
          : SizedBox(
              width: 40,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: AspectRatio(
                  aspectRatio: 2 / 3,
                  child: imageUrl != null
                      // Capped decode, like every other poster in the app — an
                      // uncapped one here decoded at full source resolution for
                      // every row of a long result list.
                      ? CachedNetworkImage(
                          imageUrl: imageUrl!,
                          fit: BoxFit.cover,
                          memCacheWidth: 120,
                          errorWidget: (context, url, error) =>
                              ColoredBox(
                                  color: AppColors.surfaceElevated))
                      : ColoredBox(color: AppColors.surfaceElevated),
                ),
              ),
            ),
      title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: subtitle != null && subtitle!.isNotEmpty
          ? Text(subtitle!,
              style: TextStyle(color: AppColors.textSecondary))
          : null,
      trailing: trailing,
    );
  }
}
