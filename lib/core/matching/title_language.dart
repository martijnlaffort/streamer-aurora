/// Which language a film or series entry is in, and which entries are the same
/// title.
///
/// A line lists one film once per language: `NL - Sintel (2010)`,
/// `DE - Sintel (2010)`, `| EN | Sintel 4K`. These two answers are what let a
/// list show the viewer's own language and keep the rest one press away.
library;

import '../language/content_language.dart';
import 'name_tags.dart';
import 'title_label.dart';
import 'title_match.dart';

/// The tag for an entry that carries several languages at once.
const multiLanguage = 'MULTI';

/// Stored instead of a language code when the viewer wants every version.
const allTitleLanguages = 'ALL';

const _multiTags = {'MULTI', 'MULTISUB', 'MULTISUBS', 'DUAL', 'LINGO'};

/// Countries whose tag at the END of a name is part of the title: `The Office
/// (US)` is a different show from `The Office (UK)`, not a translation of it.
const _countryVersions = {'US', 'USA', 'UK', 'GB', 'AU', 'CA', 'NZ', 'IE'};

final _bars = RegExp('^(?:${kNameSeparators.pattern}|[\\s\\[(])+');
final _leadingTag = RegExp(
    '^([A-Z]{2,10}(?:-[A-Z]{2})?)(?:\\s*[\\])]|\\s*${kNameSeparators.pattern}|\\s*:\\s|\\s*[-–—]\\s)');
final _trailingTag = RegExp(r'[\[(]\s*([A-Z]{2,10})\s*[\])]\s*$');

/// The language a title's own name declares, as a [ContentLanguage] code or
/// [multiLanguage]; null when the name says nothing.
///
/// Only capitals count. `IT - Notte` is tagged Italian; `It: Chapter Two` is
/// a film called It.
String? titleLanguageOf(String name) {
  final flag = contentLanguageOfFlag(name);
  if (flag != null) return flag;
  // Panels stack tags (`| MULTI | NL | Name`): a language beats "several".
  String? found;
  var rest = name.trim();
  for (var pass = 0; pass < 3; pass++) {
    rest = rest.replaceFirst(_bars, '');
    final match = _leadingTag.firstMatch(rest);
    if (match == null) break;
    final tag = match.group(1)!;
    final language = contentLanguageOfTag(tag);
    if (language != null) return language;
    if (_multiTags.contains(tag)) found = multiLanguage;
    // Anything else in capitals (`VIP |`, `4K |`) is packaging; look past it.
    rest = rest.substring(match.end);
  }
  if (found != null) return found;
  final trailing = _trailingTag.firstMatch(name)?.group(1);
  if (trailing == null || _countryVersions.contains(trailing)) return null;
  if (_multiTags.contains(trailing)) return multiLanguage;
  return contentLanguageOfTag(trailing);
}

/// The same value for every version of one title, for grouping in SQL.
///
/// Never empty: a name the matcher cannot reduce (one in another script, say)
/// is its own group rather than sharing one with everything else like it.
String titleGroupKey(String name, {int? year}) {
  var clean = name;
  final trailing = _trailingTag.firstMatch(clean);
  if (trailing != null) {
    final tag = trailing.group(1)!;
    if (!_countryVersions.contains(tag) &&
        (_multiTags.contains(tag) || contentLanguageOfTag(tag) != null)) {
      clean = clean.substring(0, trailing.start);
    }
  }
  // Behind the tags is where names without a year of their own keep it.
  final resolvedYear = year ?? extractYear(withoutReleaseTags(clean));
  final normalized = normalizeTitle(prettyTitle(clean, year: resolvedYear),
      knownYear: resolvedYear);
  if (normalized.isEmpty) return 'raw:${name.trim().toLowerCase()}';
  return '$normalized|${resolvedYear ?? ''}';
}

/// How well a version suits a viewer whose language is [primary]: their own
/// language first, then an entry with several languages, then one that does
/// not say, then English, then anything else. Mirrored in SQL by
/// `CatalogRepository`; keep the two the same.
int titleLanguageRank(String? language, String primary) {
  if (language == primary) return 4;
  if (language == multiLanguage) return 3;
  if (language == null) return 2;
  if (language == 'EN') return 1;
  return 0;
}

/// "Dutch", "Several languages", or null when the entry does not say.
String? titleLanguageLabel(String? code) =>
    code == multiLanguage ? 'Several languages' : contentLanguageLabel(code);

/// The picture quality a name advertises, for telling two versions in the same
/// language apart. Null when it says nothing beyond ordinary HD.
String? titleQualityLabel(String name) {
  final words = name.toUpperCase().split(RegExp(r'[^A-Z0-9]+')).toSet();
  if (words.contains('4K') || words.contains('UHD') || words.contains('2160P')) {
    return words.contains('HDR') || words.contains('HDR10') ? '4K HDR' : '4K';
  }
  if (words.contains('1080P') || words.contains('FHD')) return '1080p';
  if (words.contains('CAM') || words.contains('HDCAM')) return 'Cinema recording';
  return null;
}
