import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path_provider/path_provider.dart';

/// Removes what earlier versions kept for video files opened on the device.
///
/// They kept a list of those files in `local_files.json` (Application
/// Support), plus a private copy of any subtitle file attached to one, under
/// `imports/`. Dawn Player no longer plays local files, so both go. The
/// database rows are removed by the v22 migration; this is the part that
/// lives outside the database.
///
/// Only the subtitle copies the list points at are deleted. `imports/` also
/// holds subtitles picked for playlist streams and playlists being added, and
/// those are left alone. Safe to call on every launch: once the list is gone
/// it does nothing.
Future<void> removeLegacyLocalFiles({
  Future<Directory> Function() supportDirectory = getApplicationSupportDirectory,
}) async {
  try {
    final support = await supportDirectory();
    final list = File('${support.path}/local_files.json');
    final tmp = File('${list.path}.tmp');
    if (!await list.exists() && !await tmp.exists()) return;

    final imports = '${support.path}/imports';
    for (final path in await _subtitlePaths(list)) {
      final file = File(path);
      // Never outside imports/, whatever the list says.
      if (!_isInside(file.absolute.path, imports)) continue;
      if (await file.exists()) await file.delete();
    }
    for (final f in [list, tmp]) {
      if (await f.exists()) await f.delete();
    }
  } on Object catch (e) {
    // Leftover files cost a little storage and nothing else; never block
    // start-up on them. The next launch tries again.
    debugPrint('[dawn] could not remove old local-file data: $e');
  }
}

Future<List<String>> _subtitlePaths(File list) async {
  if (!await list.exists()) return const [];
  try {
    final decoded = jsonDecode(await list.readAsString());
    if (decoded is! List) return const [];
    return [
      for (final entry in decoded)
        if (entry is Map && entry['subtitlePath'] is String)
          entry['subtitlePath'] as String,
    ];
  } on FormatException {
    return const []; // A corrupt list still gets deleted.
  }
}

/// Whether [path] is inside [directory], after resolving `.` and `..`, so a
/// list entry like `imports/../local_files.json` cannot reach outside it.
bool _isInside(String path, String directory) {
  String normalize(String p) =>
      File(p).absolute.uri.normalizePath().toFilePath();
  final dir = normalize(directory);
  final prefix = dir.endsWith(Platform.pathSeparator)
      ? dir
      : '$dir${Platform.pathSeparator}';
  return normalize(path).startsWith(prefix);
}
