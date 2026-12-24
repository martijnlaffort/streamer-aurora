import 'package:dawnplayer/core/language/track_language.dart';
import 'package:dawnplayer/core/matching/search_rank.dart';
import 'package:dawnplayer/core/matching/title_language.dart';
import 'package:dawnplayer/core/matching/title_match.dart';
import 'package:dawnplayer/data/repositories/catalog_repository.dart'
    show TitleVersion;
import 'package:dawnplayer/domain/models/models.dart';
import 'package:dawnplayer/features/search/search_results.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('the language a title declares', () {
    test('tags in the forms lines use', () {
      expect(titleLanguageOf('NL - Sintel (2010)'), 'NL');
      expect(titleLanguageOf('| NL | Sintel 4K'), 'NL');
      expect(titleLanguageOf('NL| Sintel'), 'NL');
      expect(titleLanguageOf('[DE] Sintel'), 'DE');
      expect(titleLanguageOf('Sintel (2010) [FR]'), 'FR');
      expect(titleLanguageOf('ENG: Sintel'), 'EN');
      expect(titleLanguageOf('EX-YU | Sintel'), 'EXYU');
      expect(titleLanguageOf('🇩🇪 Sintel'), 'DE');
    });

    test('several languages, and a language next to that', () {
      expect(titleLanguageOf('| MULTI | Sintel'), multiLanguage);
      expect(titleLanguageOf('| MULTI | NL | Sintel'), 'NL');
      expect(titleLanguageOf('VIP | EN | Sintel'), 'EN');
    });

    test('real titles are not tags', () {
      expect(titleLanguageOf('It: Chapter Two (2019)'), isNull);
      expect(titleLanguageOf('No Country for Old Men'), isNull);
      expect(titleLanguageOf('The Office (US)'), isNull);
      expect(titleLanguageOf('Sintel (2010)'), isNull);
      expect(titleLanguageOf('WALL-E'), isNull);
    });
  });

  group('the same title in every version', () {
    test('language, quality and year decorations do not split it', () {
      final key = titleGroupKey('NL - Sintel (2010)');
      for (final name in [
        'EN - Sintel (2010)',
        '| DE | Sintel 4K (2010)',
        'Sintel 2010 1080p',
        'Sintel (2010) [FR]',
      ]) {
        expect(titleGroupKey(name), key, reason: name);
      }
      expect(titleGroupKey('NL - Sintel', year: 2010), key);
    });

    test('different titles stay apart', () {
      expect(titleGroupKey('The Office (US)'),
          isNot(titleGroupKey('The Office (UK)')));
      expect(titleGroupKey('Dune (1984)'), isNot(titleGroupKey('Dune (2021)')));
      expect(titleGroupKey('Сталкер'), isNot(titleGroupKey('Солярис')));
    });
  });

  group('search', () {
    double score(String query, String title,
            {Popularity popularity = const Popularity(), bool cast = false}) =>
        searchScore(
            query: query,
            title: title,
            popularity: popularity,
            castMatches: cast);

    test('a title typed in full comes first, article or not', () {
      expect(score('batman', 'Batman'), greaterThan(score('batman', 'Batman Begins')));
      expect(score('the batman', 'The Batman'),
          greaterThan(score('the batman', 'The Batman Mystery', popularity: const Popularity(votes: 30000))));
    });

    test('popularity lifts a known title over an obscure one', () {
      expect(
          score('bunny', 'Big Buck Bunny', popularity: const Popularity(votes: 20000)),
          greaterThan(score('bunny', 'Bunny Tales of the Old Forest')));
    });

    test('punctuation and spaces do not matter', () {
      expect(score('spiderman', 'Spider-Man'), greaterThan(100));
      expect(score('schindlers list', "Schindler's List"), greaterThan(100));
      expect(score('amelie', 'Amélie'), greaterThan(100));
    });

    test('cast is the weakest match, and no match is none', () {
      expect(score('hanks', 'Forrest Gump', cast: true), greaterThan(0));
      expect(score('hanks', 'Forrest Gump', cast: true),
          lessThan(score('gump', 'Forrest Gump')));
      expect(score('hanks', 'Forrest Gump'), 0);
    });
  });

  group('ranking a line that lists every title in ten languages', () {
    const tags = ['AL', 'AR', 'DE', 'DK', 'EN', 'ES', 'FR', 'IT', 'NL', 'TR'];
    var id = 0;
    TitleVersion<Movie> version(String name, String? language) => (
          item: Movie(
              id: '${id++}',
              accountId: 'a',
              categoryId: 'c',
              name: name,
              cachedAt: DateTime.utc(2026)),
          language: language,
          titleKey: titleGroupKey(name),
        );

    List<SearchHit<Movie>> rank(List<TitleVersion<Movie>> matches,
            {String? primary = 'EN', String query = 'bunny'}) =>
        rankTitles<Movie>(
          query: query,
          matches: matches,
          nameOf: (m) => m.name,
          yearOf: (m) => m.year,
          ratingOf: (m) => m.rating,
          castOf: (m) => m.cast,
          primary: primary,
          popularity: PopularityIndex([
            (titleKeyFor('Big Buck Bunny', year: 2008), const Popularity(votes: 9000)),
          ]),
          thisYear: 2026,
        );

    final everything = [
      for (final title in ['Bunnyville Nights (2003)', 'Big Buck Bunny (2008)'])
        for (final tag in tags) version('$tag - $title', tag),
    ];

    test('one entry per title, in the viewer\'s language', () {
      final hits = rank(everything);
      expect(hits.map((h) => h.item.name),
          ['EN - Big Buck Bunny (2008)', 'EN - Bunnyville Nights (2003)']);
      expect(hits.first.otherVersions, 9);
      expect(hits.first.language, isNull);
    });

    test('every version in that language stays', () {
      final hits = rank([
        ...everything,
        version('EN - Big Buck Bunny 4K (2008)', 'EN'),
      ]);
      expect(hits.take(2).map((h) => h.item.name), [
        'EN - Big Buck Bunny (2008)',
        'EN - Big Buck Bunny 4K (2008)',
      ]);
    });

    test('a title that is not in the language is shown once, and says so', () {
      final hits = rank([
        version('TR - Bunny (2011)', 'TR'),
        version('DE - Bunny (2011)', 'DE'),
        version('| MULTI | Bunny (2011)', multiLanguage),
      ]);
      expect(hits.single.language, multiLanguage);
      expect(hits.single.otherVersions, 2);
    });

    test('with no language chosen, everything is listed', () {
      expect(rank(everything, primary: null), hasLength(20));
    });
  });

  group('track languages', () {
    test('two and three letter codes are the same language', () {
      expect(sameLanguage('dut', 'nl'), isTrue);
      expect(sameLanguage('nld', 'dut'), isTrue);
      expect(sameLanguage('ger', 'de'), isTrue);
      expect(sameLanguage('pt-BR', 'por'), isTrue);
      expect(sameLanguage('es', 'est'), isFalse, reason: 'Spanish, Estonian');
      expect(sameLanguage('und', 'und'), isFalse);
      expect(sameLanguage(null, 'en'), isFalse);
    });

    String name({String? language, String? title}) => trackName(
        kind: 'Subtitle', number: 2, language: language, title: title);

    test('names a person can read', () {
      expect(name(language: 'dut'), 'Dutch');
      expect(name(language: 'eng', title: 'English'), 'English');
      expect(name(language: 'eng', title: 'SDH'), 'English (SDH)');
      expect(name(language: 'eng', title: 'English (SDH)'), 'English (SDH)');
      expect(name(language: 'dut', title: 'Nederlands'), 'Dutch');
      expect(name(title: 'French'), 'French');
      expect(name(title: 'Commentary'), 'Commentary');
      expect(name(), 'Subtitle 2');
      expect(name(language: 'und'), 'Subtitle 2');
    });

    test('picture subtitles', () {
      expect(isPictureSubtitle('hdmv_pgs_subtitle'), isTrue);
      expect(isPictureSubtitle('dvb_subtitle'), isTrue);
      expect(isPictureSubtitle('subrip'), isFalse);
      expect(isPictureSubtitle(null), isFalse);
    });
  });
}
