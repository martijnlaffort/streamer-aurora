import 'dart:io';

import 'package:dawnplayer/data/db/app_database.dart';
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// Opens a file as a bare drift database at [version] with no tables of its
/// own, so a fixture schema can be loaded into it as-is.
class _RawDatabase extends GeneratedDatabase {
  _RawDatabase(super.executor, this.version);

  final int version;

  @override
  int get schemaVersion => version;

  @override
  Iterable<TableInfo<Table, Object?>> get allTables => const [];

  @override
  Iterable<DatabaseSchemaEntity> get allSchemaEntities => const [];
}

/// The frozen schema of [version] (`test/fixtures/schema_v<version>.sql`),
/// split into statements.
List<String> fixtureSchema(int version) {
  final text = File('test/fixtures/schema_v$version.sql').readAsStringSync();
  return [
    for (final line in text.split('\n'))
      if (line.trim().isNotEmpty && !line.startsWith('--'))
        line.trim().replaceAll(RegExp(r';$'), ''),
  ];
}

/// What [db] looks like: every table's columns, and every index.
///
/// Columns rather than the CREATE text: a column added by an upgrade is stored
/// after the table's constraints, one in a fresh install before them.
Future<Set<String>> schemaOf(GeneratedDatabase db) async {
  final out = <String>{};
  final entries = await db
      .customSelect("SELECT type, name, sql FROM sqlite_master "
          "WHERE sql IS NOT NULL AND name NOT LIKE 'sqlite_%'")
      .get();
  for (final entry in entries) {
    final name = entry.read<String>('name');
    if (entry.read<String>('type') != 'table') {
      out.add(entry.read<String>('sql'));
      continue;
    }
    final columns = await db.customSelect('PRAGMA table_info("$name")').get();
    for (final c in columns) {
      out.add('$name.${c.data['name']} ${c.data['type']} '
          'notnull=${c.data['notnull']} default=${c.data['dflt_value']} '
          'key=${c.data['pk']}');
    }
  }
  return out;
}

void main() {
  late Directory dir;
  late File file;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('dawn_migration_');
    file = File('${dir.path}/aurora.sqlite');
  });

  tearDown(() => dir.delete(recursive: true));

  /// A database exactly as v[version] left it, with [rows] (raw SQL) in it.
  Future<void> createAt(int version, List<String> rows) async {
    final raw = _RawDatabase(NativeDatabase(file), version);
    for (final statement in [...fixtureSchema(version), ...rows]) {
      await raw.customStatement(statement);
    }
    await raw.close();
  }

  group('v21 -> v22: device files are removed', () {
    const accountKey = 'a1b2c3:movie:42';
    const episodeKey = 'a1b2c3:episode:7';
    const localKey = 'local:movie:5f1e0c9a77d3b2e4a1c0';

    setUp(() async {
      await createAt(21, [
        "INSERT INTO watch_progress (content_key, position_seconds, "
            "duration_seconds, updated_at_millis_utc, completed, series_id) "
            "VALUES ('$accountKey', 600, 6000, 1000, 0, NULL), "
            "('$episodeKey', 300, 2400, 2000, 0, 's9'), "
            "('$localKey', 1200, 5400, 3000, 0, NULL)",
        "INSERT INTO favorites (content_key, added_at_millis_utc, removed, "
            "updated_at_millis_utc) VALUES ('$accountKey', 1, 0, 1), "
            "('$localKey', 2, 0, 2)",
        // A real account whose id merely starts with "local" is not a file.
        "INSERT INTO watch_progress (content_key, position_seconds, "
            "duration_seconds, updated_at_millis_utc) "
            "VALUES ('localhost1:movie:1', 10, 100, 4000)",
      ]);
    });

    test('local rows go, everything else stays as it was', () async {
      final db = AppDatabase(NativeDatabase(file));
      addTearDown(db.close);

      final progress = await db.select(db.watchProgressTable).get();
      expect(
        {for (final r in progress) r.contentKey},
        {accountKey, episodeKey, 'localhost1:movie:1'},
      );
      final movie = progress.firstWhere((r) => r.contentKey == accountKey);
      expect(movie.positionSeconds, 600);
      expect(movie.durationSeconds, 6000);
      expect(movie.updatedAtMillisUtc, 1000);
      final episode = progress.firstWhere((r) => r.contentKey == episodeKey);
      expect(episode.seriesId, 's9');

      final favorites = await db.select(db.favoritesTable).get();
      expect([for (final r in favorites) r.contentKey], [accountKey]);
    });

    test('the migrated schema matches a fresh install', () async {
      final migrated = AppDatabase(NativeDatabase(file));
      addTearDown(migrated.close);
      final fresh = AppDatabase(NativeDatabase.memory());
      addTearDown(fresh.close);

      expect(await schemaOf(migrated), await schemaOf(fresh));
      final version = await migrated
          .customSelect('PRAGMA user_version')
          .map((r) => r.data.values.first)
          .getSingle();
      expect(version, migrated.schemaVersion);
    });
  });

  group('v22 -> v23: titles are grouped', () {
    // v22 changed no tables, so the v21 schema is the v22 one.
    setUp(() async {
      final raw = _RawDatabase(NativeDatabase(file), 22);
      for (final statement in [
        ...fixtureSchema(21),
        "INSERT INTO categories (id, account_id, type, name, sort_order) "
            "VALUES ('c1', 'a', 'vod', 'NL | Films', 0), "
            "('c2', 'a', 'vod', 'Films', 1), "
            "('c1', 'a', 'series', 'DE | Serien', 0)",
        "INSERT INTO movies (id, account_id, category_id, name, year, "
            "cached_at_millis_utc) VALUES "
            "('1', 'a', 'c1', 'Sintel (2010)', NULL, 1), "
            "('2', 'a', 'c2', 'EN - Sintel', 2010, 1), "
            "('3', 'a', 'c2', 'Something Else', NULL, 1)",
        "INSERT INTO series (id, account_id, category_id, name, "
            "cached_at_millis_utc) VALUES ('1', 'a', 'c1', 'Silent Bay', 1)",
      ]) {
        await raw.customStatement(statement);
      }
      await raw.close();
    });

    test('cached films and series get a key and a language', () async {
      final db = AppDatabase(NativeDatabase(file));
      addTearDown(db.close);
      final movies = {
        for (final m in await db.select(db.moviesTable).get()) m.id: m,
      };
      expect(movies['1']!.titleKey, isNotNull);
      expect(movies['1']!.titleKey, movies['2']!.titleKey);
      expect(movies['3']!.titleKey, isNot(movies['1']!.titleKey));
      // From the category, from the name, and from neither.
      expect(movies['1']!.titleLang, 'NL');
      expect(movies['2']!.titleLang, 'EN');
      expect(movies['3']!.titleLang, isNull);
      final series = await db.select(db.seriesTable).getSingle();
      expect(series.titleLang, 'DE');
    });
  });
}
