import 'dart:io';

import 'package:seforim_library_updater/src/models/delta_manifest.dart';
import 'package:seforim_library_updater/src/models/patch_table_spec.dart';
import 'package:seforim_library_updater/src/services/logical_content_hasher.dart';
import 'package:seforim_library_updater/src/services/patch_applier.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

String _hashOf(String path) {
  final db = sqlite3.open(path, mode: OpenMode.readOnly);
  try {
    return const LogicalContentHasher().compute(
      db,
      tableOrder: kHashTableOrderSchema2,
      rowOrder: null,
    );
  } finally {
    db.close();
  }
}

DeltaManifest _manifest({
  int from = 1,
  int to = 2,
  String fromHash = 'unused',
  String toHash = 'unused',
}) => DeltaManifest(
  fromVersion: from,
  toVersion: to,
  fromSchemaVersion: 2,
  toSchemaVersion: 2,
  fromContentHash: fromHash,
  toContentHash: toHash,
  patchFiles: const [],
);

void main() {
  late Directory tmp;
  const applier = PatchApplier();

  setUp(() => tmp = Directory.systemTemp.createTempSync('max_database_bytes'));
  tearDown(() => tmp.deleteSync(recursive: true));

  String database(
    String name, {
    int version = 1,
    int pageSize = 4096,
    String journalMode = 'DELETE',
    List<(int, String)> rows = const [(1, 'a')],
  }) {
    final path = '${tmp.path}/$name.db';
    final db = sqlite3.open(path);
    try {
      db.execute('PRAGMA page_size = $pageSize');
      db.execute('CREATE TABLE schema_meta (key TEXT PRIMARY KEY, value TEXT)');
      db.execute(
        "INSERT INTO schema_meta VALUES "
        "('db_version', '$version'), ('db_schema_version', '2')",
      );
      db.execute('CREATE TABLE source (id INTEGER PRIMARY KEY, name TEXT)');
      for (final (id, name) in rows) {
        db.execute('INSERT INTO source VALUES (?, ?)', [id, name]);
      }
      expect(db.select('PRAGMA page_size').single.values.single, pageSize);
      db.execute('PRAGMA journal_mode = $journalMode');
    } finally {
      db.close();
    }
    return path;
  }

  String patch(int from, int to, {required List<(int, String)> rows}) {
    final path = '${tmp.path}/patch_$from-$to.db';
    final db = sqlite3.open(path);
    try {
      db.execute('CREATE TABLE patch_meta (key TEXT PRIMARY KEY, value TEXT)');
      db.execute(
        "INSERT INTO patch_meta VALUES ('schema_version', '1'), "
        "('from_version', '$from'), ('to_version', '$to')",
      );
      db.execute(
        'CREATE TABLE migrations (version INTEGER PRIMARY KEY, sql TEXT)',
      );
      db.execute(
        'CREATE TABLE upsert_schema_meta (key TEXT PRIMARY KEY, value TEXT)',
      );
      db.execute("INSERT INTO upsert_schema_meta VALUES ('db_version', '$to')");
      db.execute(
        'CREATE TABLE upsert_source (id INTEGER PRIMARY KEY, name TEXT)',
      );
      for (final (id, name) in rows) {
        db.execute('INSERT INTO upsert_source VALUES (?, ?)', [id, name]);
      }
    } finally {
      db.close();
    }
    return path;
  }

  Matcher invalidLimit(int limit) => throwsA(
    isA<ArgumentError>()
        .having((e) => e.name, 'name', 'maxDatabaseBytes')
        .having((e) => e.invalidValue, 'invalidValue', limit),
  );
  final full = throwsA(
    isA<SqliteException>().having((e) => e.resultCode, 'resultCode', 13),
  );

  group('maxDatabaseBytes invalid arguments', () {
    for (final chain in [false, true]) {
      for (final limit in [-0x7fffffffffffffff, -4096, -1, 0]) {
        test(
          '${chain ? 'applyChain' : 'apply'} rejects $limit before opening DB',
          () {
            final dbPath = '${tmp.path}/missing.db';
            final patchPath = '${tmp.path}/missing_patch.db';
            var stageReached = false;
            expect(
              () => chain
                  ? applier.applyChain(
                      dbPath: dbPath,
                      steps: [(patchPath: patchPath, manifest: _manifest())],
                      maxDatabaseBytes: limit,
                      onStage: (_) => stageReached = true,
                    )
                  : applier.apply(
                      dbPath: dbPath,
                      patchPath: patchPath,
                      manifest: _manifest(),
                      maxDatabaseBytes: limit,
                      onStage: (_) => stageReached = true,
                    ),
              invalidLimit(limit),
            );
            expect(stageReached, isFalse);
            expect(File(dbPath).existsSync(), isFalse);
            expect(File(patchPath).existsSync(), isFalse);
          },
        );
      }
    }

    for (final pageSize in [512, 4096, 16384, 65536]) {
      for (final limit in [1, pageSize - 1]) {
        test('rejects $limit before preflight with $pageSize-byte pages', () {
          final base = database('base', pageSize: pageSize);
          final before = File(base).readAsBytesSync();
          var stageReached = false;
          expect(
            () => applier.apply(
              dbPath: base,
              patchPath: '${tmp.path}/missing_patch.db',
              manifest: _manifest(),
              maxDatabaseBytes: limit,
              onStage: (_) => stageReached = true,
            ),
            invalidLimit(limit),
          );
          expect(stageReached, isFalse);
          expect(File(base).readAsBytesSync(), before);
          expect(File('$base-journal').existsSync(), isFalse);
        });
      }
    }
  });

  for (final journalMode in ['DELETE', 'WAL']) {
    group('maxDatabaseBytes $journalMode', () {
      for (final pageSize in [512, 4096, 16384, 65536]) {
        test(
          'rounds down and accepts an exact $pageSize-byte page boundary',
          () {
            final base = database(
              'base',
              pageSize: pageSize,
              journalMode: journalMode,
            );
            final payload = 'x' * (3 * pageSize);
            final expected = database(
              'expected',
              version: 2,
              pageSize: pageSize,
              rows: [(1, 'a'), (2, payload)],
            );
            final patchPath = patch(1, 2, rows: [(2, payload)]);
            final beforeHash = _hashOf(base);
            final beforeSize = File(base).lengthSync();
            final targetSize = File(expected).lengthSync();
            final manifest = _manifest(
              fromHash: beforeHash,
              toHash: _hashOf(expected),
            );
            expect(targetSize, greaterThan(beforeSize));

            expect(
              () => applier.apply(
                dbPath: base,
                patchPath: patchPath,
                manifest: manifest,
                maxDatabaseBytes: targetSize - 1,
              ),
              full,
            );
            expect(_hashOf(base), beforeHash);
            expect(File(base).lengthSync(), beforeSize);
            expect(File('$base-journal').existsSync(), isFalse);

            final result = applier.apply(
              dbPath: base,
              patchPath: patchPath,
              manifest: manifest,
              maxDatabaseBytes: targetSize,
            );
            expect(result.resultHash, manifest.toContentHash);
            expect(File(base).lengthSync(), targetSize);
            final check = sqlite3.open(base);
            try {
              expect(
                check.select('PRAGMA quick_check').single.values.single,
                'ok',
              );
            } finally {
              check.close();
            }
          },
        );
      }

      test(
        'a limit below current size allows no-growth updates and blocks growth',
        () {
          final base = database('base', journalMode: journalMode);
          final expected = database('expected', version: 2, rows: [(1, 'b')]);
          final patchPath = patch(1, 2, rows: [(1, 'b')]);
          final beforeSize = File(base).lengthSync();
          expect(beforeSize, greaterThan(4096));
          applier.apply(
            dbPath: base,
            patchPath: patchPath,
            manifest: _manifest(
              fromHash: _hashOf(base),
              toHash: _hashOf(expected),
            ),
            maxDatabaseBytes: 4096,
          );
          final afterHash = _hashOf(base);
          final grow = patch(2, 3, rows: [(2, 'x' * 65536)]);
          expect(
            () => applier.apply(
              dbPath: base,
              patchPath: grow,
              manifest: _manifest(from: 2, to: 3, fromHash: afterHash),
              maxDatabaseBytes: 4096,
            ),
            full,
          );
          expect(_hashOf(base), afterHash);
          expect(File(base).lengthSync(), beforeSize);
        },
      );

      test(
        'second-step failure rolls back the chain; a later call can grow',
        () {
          final base = database('base', journalMode: journalMode);
          final middle = database('middle', version: 2, rows: [(1, 'b')]);
          final payload = 'x' * 65536;
          final expected = database(
            'expected',
            version: 3,
            rows: [(1, 'b'), (2, payload)],
          );
          final first = patch(1, 2, rows: [(1, 'b')]);
          final second = patch(2, 3, rows: [(2, payload)]);
          final beforeHash = _hashOf(base);
          final beforeSize = File(base).lengthSync();
          final middleHash = _hashOf(middle);
          final targetHash = _hashOf(expected);
          final steps = [
            (
              patchPath: first,
              manifest: _manifest(fromHash: beforeHash, toHash: middleHash),
            ),
            (
              patchPath: second,
              manifest: _manifest(
                from: 2,
                to: 3,
                fromHash: middleHash,
                toHash: targetHash,
              ),
            ),
          ];
          var lastStep = -1;
          const deferred = PatchApplier(deferWalCheckpoint: true);
          expect(
            () => deferred.applyChain(
              dbPath: base,
              steps: steps,
              maxDatabaseBytes: beforeSize + 8192,
              onStepStart: (i) => lastStep = i,
            ),
            full,
          );
          expect(lastStep, 1);
          expect(_hashOf(base), beforeHash);
          expect(File(base).lengthSync(), beforeSize);
          expect(File('$base-journal').existsSync(), isFalse);
          final result = applier.applyChain(dbPath: base, steps: steps);
          expect(result.resultHash, targetHash);
          expect(File(base).lengthSync(), greaterThan(beforeSize));
        },
      );
    });
  }
}
