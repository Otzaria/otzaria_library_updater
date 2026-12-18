import 'dart:io';

import 'package:seforim_library_updater/src/models/delta_manifest.dart';
import 'package:seforim_library_updater/src/models/patch_table_spec.dart';
import 'package:seforim_library_updater/src/services/logical_content_hasher.dart';
import 'package:seforim_library_updater/src/services/patch_applier.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite3;
import 'package:test/test.dart';

const _hasher = LogicalContentHasher();
const _applier = PatchApplier();

String _hashOf(String dbPath) {
  final db = sqlite3.sqlite3.open(dbPath, mode: sqlite3.OpenMode.readOnly);
  try {
    return _hasher.compute(
      db,
      tableOrder: kHashTableOrderSchema2,
      rowOrder: null,
    );
  } finally {
    db.close();
  }
}

Map<String, String> _tableHashesOf(String dbPath) {
  final db = sqlite3.sqlite3.open(dbPath, mode: sqlite3.OpenMode.readOnly);
  try {
    return _hasher
        .computeReport(db, tableOrder: kHashTableOrderSchema2, rowOrder: null)
        .tableHashes;
  } finally {
    db.close();
  }
}

/// תוכן ה-DB (schema_meta + source + עמודת extra אם קיימת) כטקסט להשוואה.
String _dump(String dbPath) {
  final db = sqlite3.sqlite3.open(dbPath, mode: sqlite3.OpenMode.readOnly);
  try {
    final buf = StringBuffer();
    for (final t in ['schema_meta', 'source']) {
      buf.writeln(t);
      for (final r in db.select('SELECT * FROM $t ORDER BY 1')) {
        buf.writeln(r.values);
      }
    }
    return buf.toString();
  } finally {
    db.close();
  }
}

DeltaManifest _manifest(
  int from,
  int to,
  String fromHash,
  String toHash, {
  Map<String, String>? fromTables,
  Map<String, String>? toTables,
  bool fullRebase = false,
}) => DeltaManifest(
  fromVersion: from,
  toVersion: to,
  fromSchemaVersion: 2,
  toSchemaVersion: 2,
  fromContentHash: fromHash,
  toContentHash: toHash,
  fromTableContentHashes: fromTables,
  toTableContentHashes: toTables,
  fullRebase: fullRebase,
  patchFiles: const [
    PatchFileEntry(
      file: 'p.db.zst',
      compression: 'zstd',
      sha256: 'x',
      size: 1,
      uncompressedSha256: 'y',
      uncompressedSize: 1,
    ),
  ],
);

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('patch_chain_test'));
  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  /// מצב ה-DB בגרסה [version]: שורה 1 מתעדכנת בכל צעד, ושורה חדשה בכל צעד.
  /// [migrateAt] — בגרסה הזו ומעלה יש גם עמודת extra.
  String stateDb(int version, {String name = 'state', int? migrateAt}) {
    final path = '${tmp.path}/${name}_$version.db';
    if (File(path).existsSync()) File(path).deleteSync();
    final db = sqlite3.sqlite3.open(path);
    db.execute('CREATE TABLE schema_meta (key TEXT PRIMARY KEY, value TEXT)');
    db.execute(
      "INSERT INTO schema_meta VALUES ('db_version','$version'),"
      "('db_schema_version','2')",
    );
    final withExtra = migrateAt != null && version >= migrateAt;
    db.execute(
      'CREATE TABLE source (id INTEGER PRIMARY KEY, name TEXT'
      '${withExtra ? ', extra TEXT' : ''})',
    );
    for (var id = 1; id <= version; id++) {
      final n = id == 1 ? (version == 1 ? 'a' : 'v${version - 1}') : 'r$id';
      if (withExtra) {
        db.execute('INSERT INTO source VALUES (?,?,?)', [id, n, 'X$id']);
      } else {
        db.execute('INSERT INTO source VALUES (?,?)', [id, n]);
      }
    }
    db.close();
    return path;
  }

  /// patch מגרסה [from] ל-from+1. עם [migrate] הצעד מוסיף עמודת extra.
  String patchDb(
    int from, {
    bool migrate = false,
    bool withExtra = false,
    String? tag,
  }) {
    final to = from + 1;
    final path = '${tmp.path}/patch_${tag ?? ''}$from-$to.db';
    if (File(path).existsSync()) File(path).deleteSync();
    final db = sqlite3.sqlite3.open(path);
    db.execute('CREATE TABLE patch_meta (key TEXT PRIMARY KEY, value TEXT)');
    db.execute(
      "INSERT INTO patch_meta VALUES ('schema_version','1'),"
      "('from_version','$from'),('to_version','$to')",
    );
    db.execute(
      'CREATE TABLE migrations (version INTEGER PRIMARY KEY, sql TEXT)',
    );
    if (migrate) {
      db.execute('INSERT INTO migrations VALUES (1, ?)', [
        'ALTER TABLE source ADD COLUMN extra TEXT',
      ]);
    }
    db.execute(
      'CREATE TABLE upsert_schema_meta (key TEXT PRIMARY KEY, value TEXT)',
    );
    db.execute("INSERT INTO upsert_schema_meta VALUES ('db_version','$to')");
    if (migrate || withExtra) {
      db.execute(
        'CREATE TABLE upsert_source '
        '(id INTEGER PRIMARY KEY, name TEXT, extra TEXT)',
      );
      // אחרי המיגרציה כל שורה נושאת extra; המיגרציה עצמה ממלאת את כל השורות.
      for (final id in [for (var i = 1; i <= to; i++) i]) {
        if (!migrate && id != 1 && id != to) continue;
        final n = id == 1 ? 'v$from' : 'r$id';
        db.execute('INSERT INTO upsert_source VALUES (?,?,?)', [id, n, 'X$id']);
      }
    } else {
      db.execute(
        'CREATE TABLE upsert_source (id INTEGER PRIMARY KEY, name TEXT)',
      );
      db.execute("INSERT INTO upsert_source VALUES (1,'v$from'),($to,'r$to')");
    }
    db.close();
    return path;
  }

  String copyOf(String src, String name) {
    final dst = '${tmp.path}/$name.db';
    File(src).copySync(dst);
    return dst;
  }

  /// צעדי שרשרת מגרסה 1 עד 1+n. [migrateAt] — הצעד (לפי גרסת המקור) שמריץ migration.
  List<({String patchPath, DeltaManifest manifest})> steps(
    int n, {
    int? migrateAt,
    bool partial = false,
  }) {
    return [
      for (var from = 1; from <= n; from++)
        (
          patchPath: patchDb(
            from,
            migrate: from == migrateAt,
            withExtra: migrateAt != null && from > migrateAt,
          ),
          manifest: _manifest(
            from,
            from + 1,
            _hashOf(
              stateDb(
                from,
                migrateAt: migrateAt == null ? null : migrateAt + 1,
              ),
            ),
            _hashOf(
              stateDb(
                from + 1,
                migrateAt: migrateAt == null ? null : migrateAt + 1,
              ),
            ),
            fromTables: partial
                ? _tableHashesOf(stateDb(from, name: 'pf'))
                : null,
            toTables: partial
                ? _tableHashesOf(stateDb(from + 1, name: 'pf'))
                : null,
            fullRebase: from == migrateAt,
          ),
        ),
    ];
  }

  void expectChainMatchesStepwise(int n, {int? migrateAt}) {
    final s = steps(n, migrateAt: migrateAt);
    final base = stateDb(
      1,
      migrateAt: migrateAt == null ? null : migrateAt + 1,
    );
    final stepwise = copyOf(base, 'stepwise');
    for (final step in s) {
      _applier.apply(
        dbPath: stepwise,
        patchPath: step.patchPath,
        manifest: step.manifest,
      );
    }
    final chained = copyOf(base, 'chained');
    final r = _applier.applyChain(dbPath: chained, steps: s);

    expect(r.resultHash, s.last.manifest.toContentHash);
    expect(_hashOf(chained), _hashOf(stepwise));
    expect(_dump(chained), _dump(stepwise));
    expect(r.upserts['source'], greaterThan(0));
  }

  group('PatchApplier.applyChain', () {
    test('שרשרת של 2 צעדים זהה להחלה צעד-אחר-צעד', () {
      expectChainMatchesStepwise(2);
    });

    test('שרשרת של 3 צעדים זהה להחלה צעד-אחר-צעד', () {
      expectChainMatchesStepwise(3);
    });

    test('התוצאה מאחדת ספירות, migrations ו-callbacks', () {
      final s = steps(3);
      final db = copyOf(stateDb(1), 'agg');
      final started = <int>[];
      final progress = <(int, int)>[];
      final r = _applier.applyChain(
        dbPath: db,
        steps: s,
        onStepStart: started.add,
        onApplyProgress: (d, t) => progress.add((d, t)),
      );
      expect(started, [0, 1, 2]);
      // 2 שורות לכל צעד + שורת schema_meta: סך 3 צעדים * 3 שורות.
      expect(r.upserts['source'], 6);
      expect(r.upserts['schema_meta'], 3);
      expect(progress.last.$1, progress.last.$2);
      expect(progress.first.$1, 0);
    });

    test('migration באמצע השרשרת (וסימון fullRebase) זהה לצעד-אחר-צעד', () {
      expectChainMatchesStepwise(3, migrateAt: 2);
    });

    test('אי-התאמת גרסה בצעד 2 → rollback מלא של צעד 1', () {
      final s = steps(3);
      final bad = [
        s[0],
        (
          patchPath: s[1].patchPath,
          manifest: _manifest(5, 6, 'x', s[1].manifest.toContentHash),
        ),
        s[2],
      ];
      final db = copyOf(stateDb(1), 'badver');
      final before = _dump(db);
      final beforeHash = _hashOf(db);
      expect(
        () => _applier.applyChain(dbPath: db, steps: bad),
        throwsA(isA<PatchApplyException>()),
      );
      expect(_dump(db), before);
      expect(_hashOf(db), beforeHash);
    });

    test('toContentHash שגוי בסוף → rollback מלא', () {
      final s = steps(3);
      final bad = [
        s[0],
        s[1],
        (
          patchPath: s[2].patchPath,
          manifest: _manifest(3, 4, s[2].manifest.fromContentHash, 'deadbeef'),
        ),
      ];
      final db = copyOf(stateDb(1), 'badto');
      final before = _dump(db);
      expect(
        () => _applier.applyChain(dbPath: db, steps: bad),
        throwsA(
          isA<PatchApplyException>().having(
            (e) => e.hashMismatchStage,
            'stage',
            PatchHashMismatchStage.toContentHash,
          ),
        ),
      );
      expect(_dump(db), before);
      // החיבור שוחרר: ניתן להחיל שוב את השרשרת התקינה.
      _applier.applyChain(dbPath: db, steps: s);
      expect(_hashOf(db), s.last.manifest.toContentHash);
    });

    test('fromContentHash של הצעד הראשון נבדק לפני שינוי כלשהו', () {
      final s = steps(2);
      final bad = [
        (
          patchPath: s[0].patchPath,
          manifest: _manifest(1, 2, 'diverged', s[0].manifest.toContentHash),
        ),
        s[1],
      ];
      final db = copyOf(stateDb(1), 'badfrom');
      final before = _dump(db);
      expect(
        () => _applier.applyChain(dbPath: db, steps: bad),
        throwsA(
          isA<PatchApplyException>().having(
            (e) => e.hashMismatchStage,
            'stage',
            PatchHashMismatchStage.fromContentHash,
          ),
        ),
      );
      expect(_dump(db), before);
    });

    test('אימות חלקי על שרשרת: איחוד הטבלאות לפי כל הצעדים', () {
      final s = steps(3, partial: true);
      final db = copyOf(stateDb(1, name: 'pf'), 'partial');
      final r = _applier.applyChain(
        dbPath: db,
        steps: s,
        enablePartialTableVerification: true,
      );
      expect(r.resultHash, s.last.manifest.toContentHash);
      expect(r.verifiedTables, containsAll(['schema_meta', 'source']));
      expect(_hashOf(db), s.last.manifest.toContentHash);
    });

    test('אימות חלקי: טבלה שרק צעד מוקדם נגע בה נכללת באימות הסופי', () {
      String withAuthor(String path, {String? row}) {
        final db = sqlite3.sqlite3.open(path);
        db.execute('CREATE TABLE author (id INTEGER PRIMARY KEY, name TEXT)');
        if (row != null) db.execute("INSERT INTO author VALUES (1,'$row')");
        db.close();
        return path;
      }

      // רק הצעד הראשון נוגע ב-author; ה-patch שלו כותב ערך שונה ממה שהמניפסט מצפה.
      List<({String patchPath, DeltaManifest manifest})> chain(
        String patchedValue,
      ) {
        final s1 = withAuthor(stateDb(1, name: 'au'));
        final s2 = withAuthor(stateDb(2, name: 'au'), row: 'x');
        final s3 = withAuthor(stateDb(3, name: 'au'), row: 'x');
        final p0 = patchDb(1, tag: 'au');
        final pdb = sqlite3.sqlite3.open(p0);
        pdb.execute(
          'CREATE TABLE upsert_author (id INTEGER PRIMARY KEY, name TEXT)',
        );
        pdb.execute("INSERT INTO upsert_author VALUES (1,'$patchedValue')");
        pdb.close();
        return [
          (
            patchPath: p0,
            manifest: _manifest(
              1,
              2,
              _hashOf(s1),
              _hashOf(s2),
              fromTables: _tableHashesOf(s1),
              toTables: _tableHashesOf(s2),
            ),
          ),
          (
            patchPath: patchDb(2, tag: 'au'),
            manifest: _manifest(
              2,
              3,
              _hashOf(s2),
              _hashOf(s3),
              fromTables: _tableHashesOf(s2),
              toTables: _tableHashesOf(s3),
            ),
          ),
        ];
      }

      final ok = copyOf(withAuthor(stateDb(1, name: 'au0')), 'au_ok');
      final r = _applier.applyChain(
        dbPath: ok,
        steps: chain('x'),
        enablePartialTableVerification: true,
      );
      expect(r.verifiedTables, contains('author'));

      final bad = copyOf(withAuthor(stateDb(1, name: 'au1')), 'au_bad');
      expect(
        () => _applier.applyChain(
          dbPath: bad,
          steps: chain('WRONG'),
          enablePartialTableVerification: true,
        ),
        throwsA(isA<PatchApplyException>()),
      );
    });

    test('שרשרת באורך המגבלה עוברת ומעליה זורקת בלי לגעת ב-DB', () {
      final s = steps(kMaxPatchesPerTransaction);
      final ok = copyOf(stateDb(1), 'atlimit');
      _applier.applyChain(dbPath: ok, steps: s);
      expect(_hashOf(ok), s.last.manifest.toContentHash);

      final over = steps(kMaxPatchesPerTransaction + 1);
      final db = copyOf(stateDb(1), 'overlimit');
      final before = _dump(db);
      expect(
        () => _applier.applyChain(dbPath: db, steps: over),
        throwsA(isA<PatchApplyException>()),
      );
      expect(_dump(db), before);
    });

    test('מגבלת ה-ATTACH של ה-build גבוהה מהמגבלה שלנו', () {
      final db = sqlite3.sqlite3.openInMemory();
      var attached = 0;
      try {
        for (; attached < 200; attached++) {
          db.execute("ATTACH DATABASE ':memory:' AS probe$attached");
        }
      } on sqlite3.SqliteException {
        // הגענו למגבלה.
      }
      final options = [
        for (final r in db.select('PRAGMA compile_options'))
          r.values.first.toString(),
      ].where((o) => o.contains('ATTACH')).toList();
      // ignore: avoid_print
      print('measured attach limit=$attached; compile_options=$options');
      db.close();
      expect(attached, greaterThanOrEqualTo(kMaxPatchesPerTransaction));
    });

    test('snapshot migrations read the current patch and preserve SQL data', () {
      final s = steps(2);
      for (var i = 0; i < s.length; i++) {
        final pdb = sqlite3.sqlite3.open(s[i].patchPath);
        pdb.execute('CREATE TABLE snapshot_data (value BLOB, label TEXT)');
        pdb.execute(
          "INSERT INTO snapshot_data VALUES (?, 'patch.snapshot_data')",
          [
            [i + 1, 0, 255],
          ],
        );
        pdb.execute('INSERT INTO migrations VALUES (1, ?)', [
          'DROP TABLE IF EXISTS main.snapshot_data',
        ]);
        pdb.execute('INSERT INTO migrations VALUES (2, ?)', [
          'CREATE TABLE main.snapshot_data (value BLOB, label TEXT)',
        ]);
        final schema = i == 0 ? 'patch' : '"patch"';
        pdb.execute('INSERT INTO migrations VALUES (3, ?)', [
          'INSERT INTO main.snapshot_data SELECT * FROM '
              '$schema.snapshot_data /* patch.snapshot_data */',
        ]);
        pdb.execute('INSERT INTO migrations VALUES (4, ?)', [
          "INSERT INTO main.snapshot_data VALUES (X'03', 'it''s patch.snapshot_data')",
        ]);
        pdb.close();
      }
      final dbPath = copyOf(stateDb(1), 'snapshots');
      _applier.applyChain(dbPath: dbPath, steps: s);
      final db = sqlite3.sqlite3.open(dbPath);
      addTearDown(db.close);
      final rows = db.select('SELECT * FROM snapshot_data');
      expect(rows[0]['value'], [2, 0, 255]);
      expect(rows[0]['label'], 'patch.snapshot_data');
      expect(rows[1]['label'], "it's patch.snapshot_data");
    });

    test('disconnected content hashes are rejected before opening the DB', () {
      final s = steps(2);
      s[1] = (
        patchPath: s[1].patchPath,
        manifest: _manifest(
          2,
          3,
          'different-lineage',
          s[1].manifest.toContentHash,
        ),
      );
      final dbPath = '${tmp.path}/must-not-be-created.db';
      expect(
        () => _applier.applyChain(dbPath: dbPath, steps: s),
        throwsA(isA<PatchApplyException>()),
      );
      expect(File(dbPath).existsSync(), isFalse);
    });

    test('inconsistent boundary table maps fall back to full verification', () {
      final s = steps(2, partial: true);
      final last = s.last.manifest;
      final wrongFrom = {...last.fromTableContentHashes!, 'author': 'wrong'};
      final wrongTo = {...last.toTableContentHashes!, 'author': 'wrong'};
      s[1] = (
        patchPath: s[1].patchPath,
        manifest: _manifest(
          2,
          3,
          last.fromContentHash,
          last.toContentHash,
          fromTables: wrongFrom,
          toTables: wrongTo,
        ),
      );
      final r = _applier.applyChain(
        dbPath: copyOf(stateDb(1), 'map_boundary'),
        steps: s,
        enablePartialTableVerification: true,
      );
      expect(r.deferredTables, isEmpty);
      expect(r.verifiedTables, isEmpty);
      expect(r.resultHash, last.toContentHash);
    });

    test('book index changes are collected against each step input', () {
      final states = [for (var v = 1; v <= 3; v++) stateDb(v, name: 'books')];
      for (var i = 0; i < states.length; i++) {
        final db = sqlite3.sqlite3.open(states[i]);
        db.execute(
          'CREATE TABLE book (id INTEGER PRIMARY KEY, title TEXT, '
          'leadsShelf INTEGER DEFAULT 0)',
        );
        db.execute('INSERT INTO book VALUES (1, ?, ?), (2, ?, ?)', [
          i == 0 ? 'before' : 'after',
          i == 1 ? 1 : 0,
          'display',
          i,
        ]);
        db.close();
      }
      final s = [
        for (var i = 0; i < 2; i++)
          (
            patchPath: patchDb(i + 1, tag: 'books'),
            manifest: _manifest(
              i + 1,
              i + 2,
              _hashOf(states[i]),
              _hashOf(states[i + 1]),
            ),
          ),
      ];
      for (var i = 0; i < s.length; i++) {
        final pdb = sqlite3.sqlite3.open(s[i].patchPath);
        pdb.execute(
          'CREATE TABLE upsert_book (id INTEGER PRIMARY KEY, '
          'title TEXT, leadsShelf INTEGER)',
        );
        pdb.execute('INSERT INTO upsert_book VALUES (1, ?, ?), (2, ?, ?)', [
          'after',
          i == 0 ? 1 : 0,
          'display',
          i + 1,
        ]);
        pdb.close();
      }
      final r = _applier.applyChain(
        dbPath: copyOf(states[0], 'index'),
        steps: s,
      );
      expect(r.booksTouched, {1});
    });

    test('SQL failure in the second migration rolls back rows and DDL', () {
      final s = steps(2, migrateAt: 1);
      final pdb = sqlite3.sqlite3.open(s[1].patchPath);
      pdb.execute('INSERT INTO migrations VALUES (1, ?)', [
        'INSERT INTO missing_table VALUES (1)',
      ]);
      pdb.close();
      final dbPath = copyOf(stateDb(1), 'sql_failure');
      final before = _dump(dbPath);
      expect(
        () => _applier.applyChain(dbPath: dbPath, steps: s),
        throwsA(isA<sqlite3.SqliteException>()),
      );
      expect(_dump(dbPath), before);
    });

    test('foreign key failure rolls back all preceding steps', () {
      final s = steps(2);
      final dbPath = copyOf(stateDb(1), 'fk_failure');
      final db = sqlite3.sqlite3.open(dbPath);
      db.execute(
        'CREATE TABLE source_child (sourceId INTEGER REFERENCES source(id))',
      );
      db.close();
      final pdb = sqlite3.sqlite3.open(s[1].patchPath);
      pdb.execute('INSERT INTO migrations VALUES (1, ?)', [
        'INSERT INTO source_child VALUES (9999)',
      ]);
      pdb.close();
      final before = _dump(dbPath);
      expect(
        () => _applier.applyChain(dbPath: dbPath, steps: s),
        throwsA(isA<PatchApplyException>()),
      );
      expect(_dump(dbPath), before);
      final after = sqlite3.sqlite3.open(dbPath);
      addTearDown(after.close);
      expect(after.select('SELECT * FROM source_child'), isEmpty);
    });

    test('chain hashes only the input and final output', () {
      final stages = <String>[];
      _applier.applyChain(
        dbPath: copyOf(stateDb(1), 'hash_count'),
        steps: steps(3),
        onStage: stages.add,
      );
      expect(stages.where((s) => s == 'verifyFromHash'), hasLength(1));
      expect(stages.where((s) => s == 'verifyToHash'), hasLength(1));
      expect(stages.where((s) => s == 'commit'), hasLength(1));
    });

    test('רשימת צעדים ריקה נדחית', () {
      expect(
        () => _applier.applyChain(dbPath: '${tmp.path}/x.db', steps: const []),
        throwsArgumentError,
      );
    });
  });
}
