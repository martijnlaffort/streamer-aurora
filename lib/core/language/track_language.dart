/// Audio and subtitle languages, whatever the file calls them.
///
/// The same Dutch track arrives tagged `nl`, `nld` or `dut` depending on who
/// made the file: Matroska stores the old bibliographic codes (`dut`, `ger`,
/// `fre`), MP4 the terminological ones (`nld`, `deu`, `fra`), and HLS the
/// two-letter ones. Comparing them as text, even by prefix, made a viewer who
/// asked for Dutch get no subtitles on every file that said `dut`.
library;

/// Code, English name, and every other spelling seen on tracks.
const _languages = <(String, String, List<String>)>[
  ('en', 'English', ['eng', 'english']),
  ('nl', 'Dutch', ['nld', 'dut', 'dutch', 'nederlands', 'vlaams', 'flemish']),
  ('de', 'German', ['deu', 'ger', 'german', 'deutsch']),
  ('fr', 'French', ['fra', 'fre', 'french', 'francais', 'français']),
  ('es', 'Spanish', ['spa', 'esp', 'spanish', 'espanol', 'español']),
  ('it', 'Italian', ['ita', 'italian', 'italiano']),
  ('pt', 'Portuguese', ['por', 'pob', 'portuguese', 'portugues', 'português']),
  ('tr', 'Turkish', ['tur', 'turkish', 'turkce', 'türkçe']),
  ('ar', 'Arabic', ['ara', 'arabic']),
  ('pl', 'Polish', ['pol', 'polish', 'polski']),
  ('ru', 'Russian', ['rus', 'russian']),
  ('uk', 'Ukrainian', ['ukr', 'ukrainian']),
  ('sv', 'Swedish', ['swe', 'swedish', 'svenska']),
  ('no', 'Norwegian', ['nor', 'nob', 'nno', 'nb', 'nn', 'norwegian', 'norsk']),
  ('da', 'Danish', ['dan', 'danish', 'dansk']),
  ('fi', 'Finnish', ['fin', 'finnish', 'suomi']),
  ('is', 'Icelandic', ['isl', 'ice', 'icelandic']),
  ('el', 'Greek', ['ell', 'gre', 'greek']),
  ('ro', 'Romanian', ['ron', 'rum', 'romanian', 'romana', 'română']),
  ('hu', 'Hungarian', ['hun', 'hungarian', 'magyar']),
  ('cs', 'Czech', ['ces', 'cze', 'czech']),
  ('sk', 'Slovak', ['slk', 'slo', 'slovak']),
  ('sl', 'Slovenian', ['slv', 'slovenian']),
  ('hr', 'Croatian', ['hrv', 'scr', 'croatian', 'hrvatski']),
  ('sr', 'Serbian', ['srp', 'scc', 'serbian', 'srpski']),
  ('bs', 'Bosnian', ['bos', 'bosnian']),
  ('mk', 'Macedonian', ['mkd', 'mac', 'macedonian']),
  ('sq', 'Albanian', ['sqi', 'alb', 'albanian', 'shqip']),
  ('bg', 'Bulgarian', ['bul', 'bulgarian']),
  ('et', 'Estonian', ['est', 'estonian']),
  ('lv', 'Latvian', ['lav', 'latvian']),
  ('lt', 'Lithuanian', ['lit', 'lithuanian']),
  ('he', 'Hebrew', ['heb', 'iw', 'hebrew']),
  ('fa', 'Persian', ['fas', 'per', 'persian', 'farsi']),
  ('ku', 'Kurdish', ['kur', 'kurdish']),
  ('hi', 'Hindi', ['hin', 'hindi']),
  ('ur', 'Urdu', ['urd', 'urdu']),
  ('ta', 'Tamil', ['tam', 'tamil']),
  ('te', 'Telugu', ['tel', 'telugu']),
  ('bn', 'Bengali', ['ben', 'bengali']),
  ('pa', 'Punjabi', ['pan', 'punjabi']),
  ('ja', 'Japanese', ['jpn', 'jp', 'japanese']),
  ('ko', 'Korean', ['kor', 'korean']),
  ('zh', 'Chinese', ['zho', 'chi', 'cmn', 'yue', 'chinese', 'mandarin']),
  ('vi', 'Vietnamese', ['vie', 'vietnamese']),
  ('th', 'Thai', ['tha', 'thai']),
  ('id', 'Indonesian', ['ind', 'indonesian']),
  ('ms', 'Malay', ['msa', 'may', 'malay']),
  ('ca', 'Catalan', ['cat', 'catalan']),
  ('eu', 'Basque', ['eus', 'baq', 'basque']),
  ('gl', 'Galician', ['glg', 'galician']),
  ('cy', 'Welsh', ['cym', 'wel', 'welsh']),
  ('ga', 'Irish', ['gle', 'irish']),
  ('af', 'Afrikaans', ['afr', 'afrikaans']),
  ('sw', 'Swahili', ['swa', 'swahili']),
  ('la', 'Latin', ['lat', 'latin']),
];

final Map<String, String> _toCode = {
  for (final (code, _, spellings) in _languages) ...{
    code: code,
    for (final s in spellings) s: code,
  },
};

final Map<String, String> _names = {
  for (final (code, name, _) in _languages) code: name,
};

/// "No idea" and "several", which are answers but not languages.
const _notALanguage = {'und', 'mul', 'mis', 'zxx', 'qaa', 'auto', 'no', ''};

/// The two-letter code for a track's language tag, or the tag itself in lower
/// case when it is one we do not know. Null when the track names no language.
///
/// Region and script are dropped: `pt-BR` and `zh-Hans` are Portuguese and
/// Chinese to someone choosing a language.
String? canonicalLanguage(String? raw) {
  if (raw == null) return null;
  final whole = raw.trim().toLowerCase();
  // `no` is Norwegian as a two-letter tag; only a longer list calls it "none".
  if (whole == 'no') return 'no';
  if (_notALanguage.contains(whole)) return null;
  final known = _toCode[whole];
  if (known != null) return known;
  final base = whole.split(RegExp('[-_]')).first;
  return _toCode[base] ?? (base.isEmpty ? null : base);
}

/// "Dutch" for `nl`, `nld` or `dut`; null for a tag that is not a language.
String? languageName(String? raw) {
  final code = canonicalLanguage(raw);
  if (code == null) return null;
  return _names[code] ?? code.toUpperCase();
}

/// Whether two tags mean the same language.
bool sameLanguage(String? a, String? b) {
  final x = canonicalLanguage(a);
  return x != null && x == canonicalLanguage(b);
}

/// What to call a track in the player: "Dutch", "English (Commentary)", or
/// "Subtitle 3" when the file says nothing about it. Never an empty row.
///
/// [title] is kept only when it adds something. Files often repeat the
/// language there ("Nederlands"), or put release tags in it.
String trackName({
  required String kind,
  required int number,
  String? language,
  String? title,
}) {
  var extra = title?.trim() ?? '';
  final name = languageName(language) ??
      // The language is missing but the title is one ("English").
      (_toCode.containsKey(extra.toLowerCase()) ? languageName(extra) : null);
  if (name == null) return extra.isEmpty ? '$kind $number' : extra;
  if (canonicalLanguage(extra) == canonicalLanguage(name) ||
      _toCode[extra.toLowerCase()] != null) {
    extra = '';
  }
  // "English SDH" under English: say "English (SDH)", not the name twice.
  final repeated = RegExp('^${RegExp.escape(name)}[\\s\\-–:(\\[]*',
      caseSensitive: false);
  extra = extra.replaceFirst(repeated, '').replaceAll(RegExp(r'[)\]]+$'), '').trim();
  return extra.isEmpty ? name : '$name ($extra)';
}

/// Subtitle formats that are pictures rather than text: Blu-ray, DVD and
/// broadcast (DVB) subtitles. Nothing can turn these into text on the way in;
/// the video renderer has to draw them.
const _pictureSubtitles = {
  'hdmv_pgs_subtitle', 'pgssub', 'dvd_subtitle', 'dvdsub', 'dvb_subtitle',
  'dvbsub', 'xsub',
};

bool isPictureSubtitle(String? codec) =>
    codec != null && _pictureSubtitles.contains(codec.trim().toLowerCase());
