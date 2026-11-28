# To do

Work that is agreed but deliberately not part of the current release.

## After the 1.0.2 resubmission

### Upgrade drift and drift_dev to 2.35, as its own task

**Why:** `drift_dev` 2.34.0's command-line tool (`make-migrations`, `schema dump`,
`schema generate`) does not compile against drift 2.34.x: it references
`GeneratedDatabase.allSchemaEntities`, which the drift3 preview's `GeneratedDatabase`
lacks. Without it there are no exported schema snapshots and no generated migration test
helpers.

**Stopgap in place:** `test/fixtures/schema_v21.sql` freezes the v21 schema (taken from
`sqlite_master`), and `test/data/db/migration_test.dart` builds a v21 database from it and
migrates it to v22.

**Scope:** `flutter pub add "drift:^2.35.4" "dev:drift_dev:^2.35.3"` also moves
`flutter_riverpod`/`riverpod` 3.3 → 3.5 and about 20 other packages (dry run,
2026-11-28), so it is not a drop-in change.

**Done when:**
- drift and drift_dev are on 2.35.x; `dart run build_runner build` regenerates
  `app_database.g.dart`.
- `build.yaml` has the `databases:` option, and `dart run drift_dev make-migrations` exports
  `drift_schemas/` for the current version and generates the `test/drift/` helpers.
- The hand-made v21 fixture test is either kept or replaced by drift's generated data
  integrity test, and neither loses coverage.
- `flutter analyze --fatal-infos` and `flutter test` are green. On a device, an install
  upgraded from the previous release keeps its history, favourites and accounts.
