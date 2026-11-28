import 'dart:io';

import 'package:dawnplayer/data/db/app_database.dart';
import 'package:drift/drift.dart';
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

/// Every CREATE statement in [db], for comparing two schemas.
Future<Set<String>> schemaOf(GeneratedDatabase db) async {
  final rows = await db
      .customSelect("SELECT sql FROM sqlite_master "
          "WHERE sql IS NOT NULL AND name NOT LIKE 'sqlite_%'")
      .get();
  return {for (final r in rows) r.read<String>('sql')};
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

    test('the migrated schema matches a fresh v22 install', () async {
      final migrated = AppDatabase(NativeDatabase(file));
      addTearDown(migrated.close);
      final fresh = AppDatabase(NativeDatabase.memory());
      addTearDown(fresh.close);

      expect(await schemaOf(migrated), await schemaOf(fresh));
      final version = await migrated
          .customSelect('PRAGMA user_version')
          .map((r) => r.data.values.first)
          .getSingle();
      expect(version, 22);
    });
  });

  test('the v21 fixture is the schema v21 actually created', () async {
    // v22 changed no tables, so a fresh install today must create exactly
    // what the frozen v21 file says. If this fails after a table change,
    // that is expected: freeze a schema_v<new>.sql and keep this one.
    final fresh = AppDatabase(NativeDatabase.memory());
    addTearDown(fresh.close);
    expect(await schemaOf(fresh), fixtureSchema(21).toSet());
  });
}
