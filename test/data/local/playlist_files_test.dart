import 'dart:io';

import 'package:dawnplayer/data/local/local_media_platform.dart';
import 'package:dawnplayer/data/local/playlist_files.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('dawn_playlist_files_');
  });

  tearDown(() => dir.delete(recursive: true));

  test('are copied in and addressed relative to app storage', () async {
    final source = File('${dir.path}/picked.m3u')..writeAsStringSync('#EXTM3U\n');
    final location = await importPlaylistFile(
      LocalMediaPick(name: 'My list.m3u', path: source.path, sizeBytes: 8),
      base: () async => dir,
    );

    expect(isAppFile(location), isTrue);
    expect(location, isNot(contains(dir.path)));
    expect(playlistDisplayName(location), 'My list.m3u');
    final copy = await appFileFor(location, base: () async => dir);
    expect(await copy.readAsString(), '#EXTM3U\n');
  });

  test('the same file imported twice lands on the same name', () async {
    final a = File('${dir.path}/a.m3u')..writeAsStringSync('#EXTM3U\n');
    final b = File('${dir.path}/b.m3u')..writeAsStringSync('#EXTM3U\n');
    final first = await importPlaylistFile(
        LocalMediaPick(name: 'My list.m3u', path: a.path, sizeBytes: 8),
        base: () async => dir);
    final second = await importPlaylistFile(
        LocalMediaPick(name: 'My list.m3u', path: b.path, sizeBytes: 8),
        base: () async => dir);
    expect(second, first);
  });

  test('file identity is unchanged, so existing playlist accounts keep their id',
      () {
    // sha256("<name>|<size>"), first 20 hex characters. Changing this would
    // give every imported playlist a new file name and so a new account.
    expect(pickedFileId(name: 'My list.m3u', sizeBytes: 8),
        '2be1334c4401e1026f27');
    expect(pickedFileId(name: 'Holiday.mkv', sizeBytes: 42),
        '8b18ba670b35ee740604');
    expect(pickedFileId(name: 'My list.m3u', sizeBytes: 9),
        isNot('2be1334c4401e1026f27'));
  });

  test('a link is shown as itself', () {
    expect(playlistDisplayName('https://example.com/a.m3u'),
        'https://example.com/a.m3u');
  });
}
