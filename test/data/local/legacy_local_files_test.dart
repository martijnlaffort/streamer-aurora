import 'dart:convert';
import 'dart:io';

import 'package:dawnplayer/data/local/legacy_local_files.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory support;
  late Directory imports;

  setUp(() async {
    support = await Directory.systemTemp.createTemp('dawn_legacy_files_');
    imports = await Directory('${support.path}/imports').create();
  });

  tearDown(() => support.delete(recursive: true));

  File put(String path, [String body = 'x']) =>
      File(path)..writeAsStringSync(body);

  Future<void> run() => removeLegacyLocalFiles(supportDirectory: () async => support);

  test('the file list and the subtitles it points at are removed', () async {
    final localSub = put('${imports.path}/aaa-film.srt');
    final streamSub = put('${imports.path}/bbb-episode.srt'); // a stream's
    final playlist = put('${imports.path}/ccc-list.m3u');
    final list = put('${support.path}/local_files.json', jsonEncode([
      {'id': 'f1', 'name': 'Film.mkv', 'subtitlePath': localSub.path},
      {'id': 'f2', 'name': 'Other.mp4', 'subtitlePath': null},
    ]));
    final tmp = put('${list.path}.tmp', '[]');

    await run();

    expect(list.existsSync(), isFalse);
    expect(tmp.existsSync(), isFalse);
    expect(localSub.existsSync(), isFalse);
    expect(streamSub.existsSync(), isTrue);
    expect(playlist.existsSync(), isTrue);
  });

  test('never deletes anything outside imports/', () async {
    final database = put('${support.path}/aurora.sqlite');
    final outside = put('${support.path}/../dawn_outside_${support.hashCode}');
    addTearDown(() => outside.existsSync() ? outside.deleteSync() : null);
    put('${support.path}/local_files.json', jsonEncode([
      {'id': 'f1', 'name': 'a', 'subtitlePath': database.path},
      {'id': 'f2', 'name': 'b', 'subtitlePath': '${imports.path}/../aurora.sqlite'},
      {'id': 'f3', 'name': 'c', 'subtitlePath': outside.path},
    ]));

    await run();

    expect(database.existsSync(), isTrue);
    expect(outside.existsSync(), isTrue);
  });

  test('a corrupt list is still removed', () async {
    final list = put('${support.path}/local_files.json', '{not json');
    await run();
    expect(list.existsSync(), isFalse);
  });

  test('nothing to do is fine, and so is a second run', () async {
    await run();
    await run();
    expect(support.existsSync(), isTrue);
  });
}
