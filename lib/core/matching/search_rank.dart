/// Orders search results the way a viewer means them.
///
/// Search used to return the first thirty matches by raw name. On a line that
/// tags every name with a language, that is thirty Albanian and Arabic entries,
/// and the film someone typed in full never appeared.
library;

import 'dart:math' as math;

import 'title_match.dart';

/// What is known about a title beyond its name.
class Popularity {
  const Popularity({this.votes = 0, this.rank});

  /// How many people voted on it (TMDB). A film everybody knows has thousands;
  /// one nobody does has four.
  final int votes;

  /// Position in a list that is already ordered by popularity, 0 being first.
  final int? rank;

  /// 0 for unknown to 1 for a title everybody has seen.
  double get score {
    final byVotes = votes <= 0 ? 0.0 : math.log(votes + 1) / math.ln10 / 4.5;
    final byRank = rank == null ? 0.0 : 0.9 - rank!.clamp(0, 40) * 0.015;
    return math.max(byVotes, byRank).clamp(0.0, 1.0);
  }

  Popularity merge(Popularity other) => Popularity(
        votes: math.max(votes, other.votes),
        rank: rank == null
            ? other.rank
            : other.rank == null
                ? rank
                : math.min(rank!, other.rank!),
      );
}

const _articles = {'the', 'a', 'an', 'de', 'het', 'een', 'le', 'la', 'les',
  'el', 'il', 'der', 'die', 'das'};

String _withoutArticle(String text) {
  final space = text.indexOf(' ');
  if (space < 1 || !_articles.contains(text.substring(0, space))) return text;
  return text.substring(space + 1);
}

/// How well [title] answers [query]; higher is better, 0 is no match.
///
/// How the words match decides the coarse order and popularity decides within
/// it, with room to overtake one step: typing "bunny" should put the famous
/// film above a forgotten one that merely starts with the word, but typing a
/// title in full always puts that title first.
double searchScore({
  required String query,
  required String title,
  bool castMatches = false,
  Popularity popularity = const Popularity(),
  double? rating,
  int? year,
  int? thisYear,
}) {
  final q = foldTitle(query);
  final t = foldTitle(title);
  if (q.isEmpty) return 0;
  final match = _matchScore(q, t);
  if (match == 0 && !castMatches) return 0;
  final base = math.max(match, castMatches ? 12.0 : 0.0);
  final age = year == null || thisYear == null ? null : thisYear - year;
  final recency = age == null
      ? 0.0
      : age <= 2
          ? 4.0
          : age <= 10
              ? 2.0
              : 0.0;
  return base +
      popularity.score * 30 +
      // The panel's own rating has no vote count behind it, so it only breaks
      // ties; see DiscoveryRepository for what happens when it does more.
      (rating ?? 0).clamp(0, 10) * 0.4 +
      recency +
      // Of two titles that contain the words, the one with less else in it.
      (t.isEmpty ? 0 : q.length / math.max(q.length, t.length)) * 8;
}

double _matchScore(String q, String t) {
  if (t.isEmpty) return 0;
  if (t == q || _withoutArticle(t) == _withoutArticle(q)) return 130;
  final compactQ = q.replaceAll(' ', '');
  final compactT = t.replaceAll(' ', '');
  // `spiderman` for `Spider-Man`.
  if (compactQ == compactT) return 125;
  final bare = _withoutArticle(t);
  if (t.startsWith('$q ') || bare.startsWith('$q ')) return 70;
  if (t.contains(' $q ') || t.endsWith(' $q')) return 58;
  if (t.startsWith(q) || bare.startsWith(q)) return 54;
  if (t.contains(' $q')) return 46;
  final words = q.split(' ');
  if (words.length > 1) {
    final titleWords = t.split(' ');
    if (words.every((w) => titleWords.any((x) => x.startsWith(w)))) return 44;
  }
  if (compactT.startsWith(compactQ)) return 40;
  if (t.contains(q)) return 24;
  if (compactQ.length >= 4 && compactT.contains(compactQ)) return 20;
  return 0;
}
