import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/language/content_language.dart';
import '../../core/matching/search_rank.dart';
import '../../core/matching/title_label.dart';
import '../../core/matching/title_language.dart';
import '../../core/matching/title_match.dart';
import '../../data/providers.dart';
import '../../data/repositories/catalog_repository.dart' show TitleVersion;
import '../../domain/models/models.dart';

/// One row of search results: a title, or one of its versions.
class SearchHit<T> {
  const SearchHit({
    required this.item,
    required this.score,
    this.language,
    this.otherVersions = 0,
  });

  final T item;
  final double score;

  /// Set when the entry is NOT in the viewer's language, so the row can say
  /// what it is instead of passing for something it is not.
  final String? language;

  /// How many versions of the same title are not listed.
  final int otherVersions;
}

class SearchResults {
  const SearchResults({
    this.movies = const [],
    this.series = const [],
    this.channels = const [],
  });

  final List<SearchHit<Movie>> movies;
  final List<SearchHit<Series>> series;
  final List<SearchHit<Channel>> channels;

  bool get isEmpty => movies.isEmpty && series.isEmpty && channels.isEmpty;
}

/// How well known titles are, looked up by name.
class PopularityIndex {
  PopularityIndex(Iterable<(TitleKey, Popularity)> entries) {
    for (final (key, popularity) in entries) {
      if (key.normalized.isEmpty) continue;
      (_byName[key.normalized] ??= []).add((key, popularity));
    }
  }

  static final empty = PopularityIndex(const []);

  final _byName = <String, List<(TitleKey, Popularity)>>{};

  Popularity of(TitleKey title) {
    var result = const Popularity();
    final sameName =
        _byName[title.normalized] ?? const <(TitleKey, Popularity)>[];
    for (final (key, popularity) in sameName) {
      if (key.matches(title)) result = result.merge(popularity);
    }
    return result;
  }
}

/// A group of versions of one title.
class _Title<T> {
  _Title(this.key);

  final TitleKey key;
  final versions = <TitleVersion<T>>[];
  double score = 0;
}

/// Turns raw matches into the list a viewer expects: best answer first, and one
/// entry per title in their own language ([primary]).
///
/// Several entries in that language (an HD and a 4K copy) all stay. A title
/// that does not exist in it is still listed once, labelled with the language
/// it is in: finding it is what search is for. With no [primary] every version
/// is listed.
List<SearchHit<T>> rankTitles<T>({
  required String query,
  required List<TitleVersion<T>> matches,
  required String Function(T) nameOf,
  required int? Function(T) yearOf,
  required double? Function(T) ratingOf,
  required String? Function(T) castOf,
  required String? primary,
  required PopularityIndex popularity,
  required int thisYear,
}) {
  final groups = <String, List<_Title<T>>>{};
  final titles = <_Title<T>>[];
  for (final match in matches) {
    final stored = match.titleKey ??
        titleGroupKey(nameOf(match.item), year: yearOf(match.item));
    final bar = stored.lastIndexOf('|');
    final raw = stored.startsWith('raw:') || bar < 0;
    final key = TitleKey(raw ? stored : stored.substring(0, bar),
        raw ? null : int.tryParse(stored.substring(bar + 1)));
    final sameName = groups[key.normalized] ??= [];
    // Tolerant of a year that is missing or one off, which the stored key
    // cannot be.
    var title = sameName.where((t) => t.key.matches(key)).firstOrNull;
    if (title == null) {
      title = _Title<T>(key);
      sameName.add(title);
      titles.add(title);
    }
    title.versions.add(match);
  }

  final folded = foldTitle(query);
  for (final title in titles) {
    final known = popularity.of(title.key);
    for (final version in title.versions) {
      final item = version.item;
      final score = searchScore(
        query: query,
        title: prettyTitle(nameOf(item), year: yearOf(item)),
        castMatches: foldTitle(castOf(item) ?? '').contains(folded),
        popularity: known,
        rating: ratingOf(item),
        year: yearOf(item) ?? title.key.year,
        thisYear: thisYear,
      );
      if (score > title.score) title.score = score;
    }
  }

  final hits = <SearchHit<T>>[];
  titles
    ..removeWhere((t) => t.score <= 0)
    ..sort((a, b) {
      final byScore = b.score.compareTo(a.score);
      return byScore != 0
          ? byScore
          : a.key.normalized.compareTo(b.key.normalized);
    });
  for (final title in titles) {
    if (primary == null) {
      hits.addAll([
        for (final v in title.versions)
          SearchHit(item: v.item, score: title.score, language: v.language),
      ]);
      continue;
    }
    final own = [
      for (final v in title.versions)
        if (v.language == primary) v,
    ];
    if (own.isNotEmpty) {
      final hidden = title.versions.length - own.length;
      hits.addAll([
        for (final v in own)
          SearchHit(item: v.item, score: title.score, otherVersions: hidden),
      ]);
      continue;
    }
    final best = title.versions.reduce((a, b) =>
        titleLanguageRank(b.language, primary) >
                titleLanguageRank(a.language, primary)
            ? b
            : a);
    hits.add(SearchHit(
      item: best.item,
      score: title.score,
      language: best.language,
      otherVersions: title.versions.length - 1,
    ));
  }
  return hits;
}

/// Channels, best match first and the viewer's language before the others, one
/// row per channel when the Live list merges qualities as well.
List<SearchHit<Channel>> rankChannels({
  required String query,
  required List<Channel> matches,
  required Map<String, String> categoryLanguages,
  required String? primary,
  required bool mergeQualities,
}) {
  final hits = <SearchHit<Channel>>[];
  for (final channel in matches) {
    final match = searchScore(query: query, title: channel.displayName);
    // The match is on the raw name, which can hold more than is shown.
    final language = titleLanguageOf(channel.name) ??
        categoryLanguages[channel.categoryId];
    hits.add(SearchHit(
      item: channel,
      score: (match == 0 ? 5 : match) +
          (primary != null && language == primary ? 25 : 0),
    ));
  }
  hits.sort((a, b) {
    final byScore = b.score.compareTo(a.score);
    if (byScore != 0) return byScore;
    // Two copies of one channel: the better picture first.
    return (b.item.qualityRank ?? 0).compareTo(a.item.qualityRank ?? 0);
  });
  if (!mergeQualities) return hits;
  final seen = <String>{};
  return [
    for (final hit in hits)
      if (seen.add(hit.item.variantKey ?? 'id:${hit.item.id}')) hit,
  ];
}

/// What is popular according to the ranked lists Home already keeps.
final _knownPopularityProvider = FutureProvider.autoDispose
    .family<PopularityIndex, DiscoveryKind>((ref, kind) async {
  return PopularityIndex(
      await ref.watch(discoveryRepositoryProvider).popularity(kind));
});

/// How long search waits for TMDB before showing what it has. Results that
/// reorder themselves under a remote's cursor are worse than a slightly less
/// well ordered list, so an answer after this is not used.
const _popularityPatience = Duration(milliseconds: 900);

/// Instant search over the cached catalogue (PRD §8.6).
///
/// The matching is entirely local. TMDB, when the viewer has set a key, is only
/// asked how popular titles with these words are.
final searchResultsProvider = FutureProvider.autoDispose
    .family<SearchResults, String>((ref, rawQuery) async {
  final query = rawQuery.trim();
  final account = await ref.watch(activeAccountProvider.future);
  if (account == null || query.length < 2) return const SearchResults();
  final catalog = ref.watch(catalogRepositoryProvider);
  final primary = ref.watch(titleLanguageProvider);
  final overrides = await ref.watch(catalogOverridesProvider.future);
  final chosen = await ref.watch(contentLanguageFilterProvider.future);

  // What the viewer has hidden stays hidden. What is only folded away because
  // it is in another language does not: that is what search can still reach.
  final languages = <CategoryType, Map<String, String>>{};
  final hidden = <CategoryType, Set<String>>{};
  for (final type in CategoryType.values) {
    final byId = <String, String>{};
    final off = <String>{};
    for (final c in await catalog.categories(account, type)) {
      final code = detectContentLanguage(c.name).code;
      byId[c.id] = code;
      if (overrides.hiddenCategories.contains(c.id) ||
          (chosen != null && !chosen.contains(code))) {
        off.add(c.id);
      }
    }
    languages[type] = byId;
    hidden[type] = off;
  }

  final discovery = ref.watch(discoveryRepositoryProvider);
  Future<PopularityIndex> popularityOf(DiscoveryKind kind) async {
    final known = await ref.watch(_knownPopularityProvider(kind).future);
    final asked = await discovery
        .searchPopularity(query, kind)
        .timeout(_popularityPatience, onTimeout: () => const [])
        .catchError((Object _) => const <(TitleKey, Popularity)>[]);
    if (asked.isEmpty) return known;
    return PopularityIndex([
      ...asked,
      // Carry over what the lists know about the same titles.
      for (final (key, popularity) in asked)
        (key, popularity.merge(known.of(key))),
    ]);
  }

  final (movies, series, channels, moviePopularity, seriesPopularity) = await (
    catalog.searchMovies(account, query),
    catalog.searchSeries(account, query),
    catalog.searchChannels(account, query),
    popularityOf(DiscoveryKind.movie),
    popularityOf(DiscoveryKind.series),
  ).wait;

  final thisYear = DateTime.now().year;
  return SearchResults(
    movies: rankTitles<Movie>(
      query: query,
      matches: [
        for (final m in movies)
          if (!hidden[CategoryType.vod]!.contains(m.item.categoryId)) m,
      ],
      nameOf: (m) => m.name,
      yearOf: (m) => m.year,
      ratingOf: (m) => m.rating,
      castOf: (m) => m.cast,
      primary: primary,
      popularity: moviePopularity,
      thisYear: thisYear,
    ),
    series: rankTitles<Series>(
      query: query,
      matches: [
        for (final s in series)
          if (!hidden[CategoryType.series]!.contains(s.item.categoryId)) s,
      ],
      nameOf: (s) => s.name,
      yearOf: (s) => s.year,
      ratingOf: (s) => s.rating,
      castOf: (s) => s.cast,
      primary: primary,
      popularity: seriesPopularity,
      thisYear: thisYear,
    ),
    channels: rankChannels(
      query: query,
      matches: [
        for (final c in channels)
          if (!hidden[CategoryType.live]!.contains(c.categoryId) &&
              !overrides.hiddenChannels.contains(c.id))
            c,
      ],
      categoryLanguages: languages[CategoryType.live]!,
      primary: primary,
      mergeQualities: ref.watch(groupChannelVariantsProvider),
    ),
  );
});
