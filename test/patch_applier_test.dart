import 'dart:io';

import 'package:test/test.dart';
import 'package:seforim_library_updater/src/models/delta_manifest.dart';
import 'package:seforim_library_updater/src/models/patch_table_spec.dart';
import 'package:seforim_library_updater/src/services/logical_content_hasher.dart';
import 'package:seforim_library_updater/src/services/patch_applier.dart';
import 'package:seforim_library_updater/src/sqlite/sqlite3_api.dart' as api;
import 'package:sqlite3/sqlite3.dart' as sqlite3;

const _hasher = LogicalContentHasher();
const _applier = PatchApplier();

/// ה-fixtures בונים DB ו-patch של סכמה-2, ולכן ה-hash הצפוי חייב להיחשב
/// בסדר הקפוא של סכמה-2 — לא בברירת המחדל, שמאז סכמה-3 כוללת טבלה נוספת.
String _hashWithOrder(String dbPath, List<String> order,
    [Map<String, List<String>>? rowOrder]) {
  final db = sqlite3.sqlite3.open(dbPath, mode: sqlite3.OpenMode.readOnly);
  try {
    return _hasher.compute(db, tableOrder: order, rowOrder: rowOrder);
  } finally {
    db.close();
  }
}

/// ה-hash לכל טבלה בסדר סכמה-2 — הצורה שבה המניפסט נושא את המפות.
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

String _hashOf(String dbPath) {
  final db = sqlite3.sqlite3.open(dbPath, mode: sqlite3.OpenMode.readOnly);
  try {
    return _hasher.compute(db,
        tableOrder: kHashTableOrderSchema2, rowOrder: null);
  } finally {
    db.close();
  }
}

/// בונה manifest סינתטי. ה-hashes מחושבים מהקבצים בפועל אחרי בנייתם.
/// [fromSchema]/[toSchema] ברירת מחדל 2 → סדר ה-hash הנוכחי (34), תואם ל-
/// [_hashOf] (שמשתמש בברירת המחדל של ה-hasher). בדיקות v14/v15 מעבירות 1.
DeltaManifest _manifest({
  required int from,
  required int to,
  required String fromHash,
  required String toHash,
  int fromSchema = 2,
  int toSchema = 2,
  int? patchFormat,
  bool omitPatchFormat = false,
  Map<String, String>? fromTables,
  Map<String, String>? toTables,
}) =>
    DeltaManifest(
      fromVersion: from,
      toVersion: to,
      fromSchemaVersion: fromSchema,
      toSchemaVersion: toSchema,
      patchFormatVersion:
          omitPatchFormat ? null : (patchFormat ?? (toSchema >= 4 ? 4 : null)),
      fromContentHash: fromHash,
      toContentHash: toHash,
      fromTableContentHashes: fromTables,
      toTableContentHashes: toTables,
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

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('patch_applier_test');
  });
  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  // בונה DB מקומי מינימלי עם schema_meta + source.
  String buildBaseDb({required int version, required List<List> sourceRows}) {
    final path = '${tmp.path}/base_$version.db';
    final db = sqlite3.sqlite3.open(path);
    db.execute('CREATE TABLE schema_meta (key TEXT PRIMARY KEY, value TEXT)');
    db.execute("INSERT INTO schema_meta VALUES ('db_version','$version'),"
        "('db_schema_version','2')");
    db.execute('CREATE TABLE source (id INTEGER PRIMARY KEY, name TEXT)');
    for (final r in sourceRows) {
      db.execute('INSERT INTO source VALUES (?,?)', [r[0], r[1]]);
    }
    db.close();
    return path;
  }

  // בונה patch DB עם patch_meta, migrations, upsert/delete.
  String buildPatchDb({
    required int from,
    required int to,
    int schemaVersion = 1,
    List<String> migrations = const [],
    List<List>? upsertSource,
    List<int>? deleteSource,
  }) {
    final path = '${tmp.path}/patch_$from-$to.db';
    final db = sqlite3.sqlite3.open(path);
    db.execute('CREATE TABLE patch_meta (key TEXT PRIMARY KEY, value TEXT)');
    db.execute("INSERT INTO patch_meta VALUES "
        "('schema_version','$schemaVersion'),"
        "('from_version','$from'),('to_version','$to')");
    db.execute(
        'CREATE TABLE migrations (version INTEGER PRIMARY KEY, sql TEXT)');
    var v = 0;
    for (final m in migrations) {
      db.execute('INSERT INTO migrations VALUES (?,?)', [++v, m]);
    }
    // schema_meta תמיד מתעדכן (db_version מ-from ל-to)
    db.execute(
        'CREATE TABLE upsert_schema_meta (key TEXT PRIMARY KEY, value TEXT)');
    db.execute("INSERT INTO upsert_schema_meta VALUES ('db_version','$to')");
    if (upsertSource != null) {
      db.execute(
          'CREATE TABLE upsert_source (id INTEGER PRIMARY KEY, name TEXT)');
      for (final r in upsertSource) {
        db.execute('INSERT INTO upsert_source VALUES (?,?)', [r[0], r[1]]);
      }
    }
    if (deleteSource != null) {
      db.execute('CREATE TABLE delete_source (id INTEGER PRIMARY KEY)');
      for (final id in deleteSource) {
        db.execute('INSERT INTO delete_source VALUES (?)', [id]);
      }
    }
    db.close();
    return path;
  }

  group('PatchApplier unit', () {
    test('upsert (חדש+עדכון) ו-delete מצליחים ומאמתים hash', () {
      final base = buildBaseDb(version: 1, sourceRows: [
        [1, 'aleph'],
        [2, 'bet'],
      ]);
      final patch = buildPatchDb(
        from: 1,
        to: 2,
        upsertSource: [
          [1, 'ALEPH'], // עדכון
          [3, 'gimel'], // חדש
        ],
        deleteSource: [2], // מחיקה
      );

      // הצפוי אחרי apply: source(1,ALEPH),(3,gimel); db_version=2
      final expected = buildBaseDb(version: 2, sourceRows: [
        [1, 'ALEPH'],
        [3, 'gimel'],
      ]);

      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: _hashOf(base),
        toHash: _hashOf(expected),
      );

      final result = _applier.apply(
        dbPath: base,
        patchPath: patch,
        manifest: manifest,
      );

      expect(result.resultHash, manifest.toContentHash);
      expect(_hashOf(base), manifest.toContentHash);
    });

    test('migration רצה לפני upsert', () {
      final base = buildBaseDb(version: 1, sourceRows: [
        [1, 'a'],
      ]);
      // migration מוסיף עמודה; ה-upsert משתמש בה
      final patch = buildPatchDb(
        from: 1,
        to: 2,
        migrations: ['ALTER TABLE source ADD COLUMN extra TEXT'],
        upsertSource: null,
      );
      // צריך לבנות upsert_source עם העמודה החדשה ידנית
      final pdb = sqlite3.sqlite3.open(patch);
      pdb.execute(
          'CREATE TABLE upsert_source (id INTEGER PRIMARY KEY, name TEXT, extra TEXT)');
      pdb.execute("INSERT INTO upsert_source VALUES (1,'a','X')");
      pdb.close();

      final expected = buildBaseDb(version: 2, sourceRows: []);
      final edb = sqlite3.sqlite3.open(expected);
      edb.execute('ALTER TABLE source ADD COLUMN extra TEXT');
      edb.execute("INSERT INTO source VALUES (1,'a','X')");
      edb.close();

      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: _hashOf(base),
        toHash: _hashOf(expected),
      );
      final result =
          _applier.apply(dbPath: base, patchPath: patch, manifest: manifest);
      expect(result.migrations, 1);
      expect(_hashOf(base), manifest.toContentHash);
    });

    test('schema_version חדש מדי → נכשל ולא משנה את ה-DB', () {
      final base = buildBaseDb(version: 1, sourceRows: [
        [1, 'a'],
      ]);
      final beforeHash = _hashOf(base);
      final patch = buildPatchDb(from: 1, to: 2, schemaVersion: 99);
      final manifest =
          _manifest(from: 1, to: 2, fromHash: beforeHash, toHash: 'whatever');

      expect(
        () =>
            _applier.apply(dbPath: base, patchPath: patch, manifest: manifest),
        throwsA(isA<PatchApplyException>()),
      );
      expect(_hashOf(base), beforeHash); // לא השתנה
    });

    test('גרסה מקומית לא תואמת → נכשל לפני כתיבה', () {
      final base = buildBaseDb(version: 5, sourceRows: [
        [1, 'a'],
      ]);
      final beforeHash = _hashOf(base);
      final patch = buildPatchDb(from: 1, to: 2, upsertSource: [
        [2, 'b'],
      ]);
      final manifest = _manifest(
          from: 1, to: 2, fromHash: 'irrelevant', toHash: 'irrelevant');

      expect(
        () =>
            _applier.apply(dbPath: base, patchPath: patch, manifest: manifest),
        throwsA(isA<PatchApplyException>()
            .having((e) => e.isContentMismatch, 'isContentMismatch', isFalse)),
      );
      expect(_hashOf(base), beforeHash);
    });

    test('fromContentHash לא תואם → isContentMismatch וה-DB לא משתנה', () {
      final base = buildBaseDb(version: 1, sourceRows: [
        [1, 'a'],
      ]);
      final beforeHash = _hashOf(base);
      final patch = buildPatchDb(from: 1, to: 2, upsertSource: [
        [2, 'b'],
      ]);
      final manifest =
          _manifest(from: 1, to: 2, fromHash: 'diverged', toHash: 'irrelevant');

      expect(
        () =>
            _applier.apply(dbPath: base, patchPath: patch, manifest: manifest),
        throwsA(isA<PatchApplyException>()
            .having((e) => e.isContentMismatch, 'isContentMismatch', isTrue)
            .having(
              (e) => e.hashMismatchStage,
              'hashMismatchStage',
              PatchHashMismatchStage.fromContentHash,
            )),
      );
      expect(_hashOf(base), beforeHash);
    });

    test('toContentHash שגוי → rollback וה-DB לא משתנה', () {
      final base = buildBaseDb(version: 1, sourceRows: [
        [1, 'a'],
      ]);
      final beforeHash = _hashOf(base);
      final patch = buildPatchDb(from: 1, to: 2, upsertSource: [
        [2, 'b'],
      ]);
      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: beforeHash,
        toHash: 'deadbeef', // שגוי בכוונה
      );

      expect(
        () =>
            _applier.apply(dbPath: base, patchPath: patch, manifest: manifest),
        throwsA(isA<PatchApplyException>()
            .having((e) => e.isContentMismatch, 'isContentMismatch', isTrue)
            .having(
              (e) => e.hashMismatchStage,
              'hashMismatchStage',
              PatchHashMismatchStage.toContentHash,
            )),
      );
      expect(_hashOf(base), beforeHash); // rollback שמר על המקור
    });

    for (final journalMode in ['WAL', 'DELETE']) {
      test('maxDatabaseBytes: חריגה → SQLITE_FULL וה-DB לא משתנה '
          '($journalMode)', () {
        final base = buildBaseDb(version: 1, sourceRows: [
          [1, 'a'],
        ]);
        final setup = sqlite3.sqlite3.open(base);
        setup.execute('PRAGMA journal_mode = $journalMode');
        final pageSize =
            setup.select('PRAGMA page_size').first.values.first as int;
        final pages = setup.select('PRAGMA page_count').first.values.first as int;
        setup.close();
        final beforeHash = _hashOf(base);
        final beforeSize = File(base).lengthSync();
        final patch = buildPatchDb(from: 1, to: 2, upsertSource: [
          for (var i = 2; i < 500; i++) [i, 'x' * 1000],
        ]);
        final manifest = _manifest(
          from: 1,
          to: 2,
          fromHash: beforeHash,
          toHash: 'unused',
        );

        expect(
          () => _applier.apply(
            dbPath: base,
            patchPath: patch,
            manifest: manifest,
            maxDatabaseBytes: (pages + 2) * pageSize,
          ),
          throwsA(isA<sqlite3.SqliteException>()
              .having((e) => e.resultCode, 'resultCode', 13)),
        );
        expect(_hashOf(base), beforeHash);
        expect(File(base).lengthSync(), beforeSize);
        expect(File('$base-journal').existsSync(), isFalse);
      });
    }

    test('maxDatabaseBytes שמספיק אינו משנה את ההחלה', () {
      final base = buildBaseDb(version: 1, sourceRows: [
        [1, 'a'],
      ]);
      final patch = buildPatchDb(from: 1, to: 2, upsertSource: [
        [2, 'b'],
      ]);
      final expected = buildBaseDb(version: 2, sourceRows: [
        [1, 'a'],
        [2, 'b'],
      ]);
      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: _hashOf(base),
        toHash: _hashOf(expected),
      );

      final result = _applier.apply(
        dbPath: base,
        patchPath: patch,
        manifest: manifest,
        maxDatabaseBytes: 0xFFFFFFFF,
      );

      expect(result.resultHash, manifest.toContentHash);
    });

    test('booksTouched נאסף מ-upserts ומ-deletes של book/line', () {
      final base = buildBaseDb(version: 1, sourceRows: []);
      final bdb = sqlite3.sqlite3.open(base);
      bdb.execute('CREATE TABLE book (id INTEGER PRIMARY KEY, title TEXT)');
      bdb.execute(
          'CREATE TABLE line (id INTEGER PRIMARY KEY, bookId INTEGER, content TEXT)');
      bdb.execute("INSERT INTO book VALUES (1,'א'),(2,'ב'),(3,'ג')");
      bdb.execute("INSERT INTO line VALUES (10,1,'x'),(20,2,'y'),(30,3,'z')");
      bdb.close();

      final patch = buildPatchDb(from: 1, to: 2);
      final pdb = sqlite3.sqlite3.open(patch);
      pdb.execute(
          'CREATE TABLE upsert_line (id INTEGER PRIMARY KEY, bookId INTEGER, content TEXT)');
      pdb.execute("INSERT INTO upsert_line VALUES (10,1,'X2')"); // תוכן ספר 1
      pdb.execute('CREATE TABLE delete_line (id INTEGER PRIMARY KEY)');
      pdb.execute('INSERT INTO delete_line VALUES (20)'); // שורה של ספר 2
      pdb.execute(
          'CREATE TABLE upsert_book (id INTEGER PRIMARY KEY, title TEXT)');
      pdb.execute("INSERT INTO upsert_book VALUES (3,'ג-חדש')"); // כותרת ספר 3
      pdb.close();

      final expected = buildBaseDb(version: 2, sourceRows: []);
      final edb = sqlite3.sqlite3.open(expected);
      edb.execute('CREATE TABLE book (id INTEGER PRIMARY KEY, title TEXT)');
      edb.execute(
          'CREATE TABLE line (id INTEGER PRIMARY KEY, bookId INTEGER, content TEXT)');
      edb.execute("INSERT INTO book VALUES (1,'א'),(2,'ב'),(3,'ג-חדש')");
      edb.execute("INSERT INTO line VALUES (10,1,'X2'),(30,3,'z')");
      edb.close();

      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: _hashOf(base),
        toHash: _hashOf(expected),
      );
      final result =
          _applier.apply(dbPath: base, patchPath: patch, manifest: manifest);
      expect(result.booksTouched, {1, 2, 3});
    });

    test('booksTouched נאסף גם מ-patch חלקי בלי עמודת bookId', () {
      final base = buildBaseDb(version: 1, sourceRows: []);
      final bdb = sqlite3.sqlite3.open(base);
      bdb.execute('CREATE TABLE book (id INTEGER PRIMARY KEY, title TEXT)');
      bdb.execute(
          'CREATE TABLE line (id INTEGER PRIMARY KEY, bookId INTEGER, content TEXT)');
      bdb.execute("INSERT INTO book VALUES (1,'א')");
      bdb.execute("INSERT INTO line VALUES (10,1,'x')");
      bdb.close();

      // upsert_line מעדכן רק content — בלי bookId; המיפוי חייב לעבור דרך main
      final patch = buildPatchDb(from: 1, to: 2);
      final pdb = sqlite3.sqlite3.open(patch);
      pdb.execute(
          'CREATE TABLE upsert_line (id INTEGER PRIMARY KEY, content TEXT)');
      pdb.execute("INSERT INTO upsert_line VALUES (10,'X2')");
      pdb.close();

      final expected = buildBaseDb(version: 2, sourceRows: []);
      final edb = sqlite3.sqlite3.open(expected);
      edb.execute('CREATE TABLE book (id INTEGER PRIMARY KEY, title TEXT)');
      edb.execute(
          'CREATE TABLE line (id INTEGER PRIMARY KEY, bookId INTEGER, content TEXT)');
      edb.execute("INSERT INTO book VALUES (1,'א')");
      edb.execute("INSERT INTO line VALUES (10,1,'X2')");
      edb.close();

      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: _hashOf(base),
        toHash: _hashOf(expected),
      );
      final result =
          _applier.apply(dbPath: base, patchPath: patch, manifest: manifest);
      expect(result.booksTouched, {1});
      // רק line (מכוסה) ו-schema_meta השתנו — אין צורך ברענון מלא
      expect(result.hasChangesOutsideBooksTouched, isFalse);
    });

    test('booksTouched מתעלם משינוי שמוגבל לעמודות תצוגה של book', () {
      final base = buildBaseDb(version: 1, sourceRows: []);
      final bdb = sqlite3.sqlite3.open(base);
      bdb.execute('CREATE TABLE book (id INTEGER PRIMARY KEY, title TEXT, '
          'orderIndex INTEGER NOT NULL DEFAULT 999, '
          'leadsShelf INTEGER NOT NULL DEFAULT 0)');
      bdb.execute("INSERT INTO book VALUES (1,'א',999,0),(2,'ב',999,0),"
          "(3,'ג',999,0),(5,'ה',999,0)");
      bdb.close();

      final patch = buildPatchDb(from: 1, to: 2);
      final pdb = sqlite3.sqlite3.open(patch);
      pdb.execute('CREATE TABLE upsert_book (id INTEGER PRIMARY KEY, '
          'title TEXT, orderIndex INTEGER, leadsShelf INTEGER)');
      // 1: leadsShelf בלבד; 2: orderIndex בלבד; 3: גם כותרת; 4: ספר חדש;
      // 5: שורה זהה (ה-upsert לא כותב אותה).
      pdb.execute("INSERT INTO upsert_book VALUES (1,'א',999,1),(2,'ב',5,0),"
          "(3,'ג-חדש',999,1),(4,'ד',999,0),(5,'ה',999,0)");
      pdb.close();

      final expected = buildBaseDb(version: 2, sourceRows: []);
      final edb = sqlite3.sqlite3.open(expected);
      edb.execute('CREATE TABLE book (id INTEGER PRIMARY KEY, title TEXT, '
          'orderIndex INTEGER NOT NULL DEFAULT 999, '
          'leadsShelf INTEGER NOT NULL DEFAULT 0)');
      edb.execute("INSERT INTO book VALUES (1,'א',999,1),(2,'ב',5,0),"
          "(3,'ג-חדש',999,1),(4,'ד',999,0),(5,'ה',999,0)");
      edb.close();

      final result = _applier.apply(
        dbPath: base,
        patchPath: patch,
        manifest: _manifest(
          from: 1,
          to: 2,
          fromHash: _hashOf(base),
          toHash: _hashOf(expected),
        ),
      );
      expect(result.upserts['book'], 4);
      expect(result.booksTouched, {3, 4});
      expect(result.hasChangesOutsideBooksTouched, isFalse);
    });

    for (final column in const ['leadsShelf', 'unlisted']) {
      test('booksTouched: ADD COLUMN של $column (סכמה 8) אינו מאנדקס מחדש', () {
        final base = buildBaseDb(version: 1, sourceRows: []);
        final bdb = sqlite3.sqlite3.open(base);
        bdb.execute('CREATE TABLE book (id INTEGER PRIMARY KEY, title TEXT)');
        bdb.execute("INSERT INTO book VALUES (1,'א'),(2,'ב')");
        bdb.close();

        final patch = buildPatchDb(from: 1, to: 2, migrations: [
          'ALTER TABLE "book" ADD COLUMN "$column" INTEGER NOT NULL DEFAULT 0',
        ]);
        final pdb = sqlite3.sqlite3.open(patch);
        pdb.execute('CREATE TABLE upsert_book (id INTEGER PRIMARY KEY, '
            'title TEXT, $column INTEGER)');
        pdb.execute("INSERT INTO upsert_book VALUES (1,'א',1)");
        pdb.close();

        final expected = buildBaseDb(version: 2, sourceRows: []);
        final edb = sqlite3.sqlite3.open(expected);
        edb.execute('CREATE TABLE book (id INTEGER PRIMARY KEY, title TEXT, '
            '$column INTEGER NOT NULL DEFAULT 0)');
        edb.execute("INSERT INTO book VALUES (1,'א',1),(2,'ב',0)");
        edb.close();

        final result = _applier.apply(
          dbPath: base,
          patchPath: patch,
          manifest: _manifest(
            from: 1,
            to: 2,
            fromHash: _hashOf(base),
            toHash: _hashOf(expected),
          ),
        );
        expect(result.migrations, 1);
        expect(result.booksTouched, isEmpty);
      });
    }

    test('booksTouched ממפה שינוי תוכן בלבד ב-line_content (סכמה 6)', () {
      void createTables(sqlite3.Database db) {
        db.execute('CREATE TABLE book (id INTEGER PRIMARY KEY, title TEXT)');
        db.execute(
            'CREATE TABLE line (id INTEGER PRIMARY KEY, bookId INTEGER, heRef TEXT)');
        db.execute(
            'CREATE TABLE line_content (id INTEGER PRIMARY KEY, content TEXT NOT NULL)');
        db.execute("INSERT INTO book VALUES (1,'א'),(2,'ב')");
        db.execute("INSERT INTO line VALUES (10,1,'א א'),(20,2,'ב א')");
      }

      final base = buildBaseDb(version: 1, sourceRows: []);
      final bdb = sqlite3.sqlite3.open(base);
      createTables(bdb);
      bdb.execute("INSERT INTO line_content VALUES (10,'x'),(20,'y')");
      bdb.close();

      final patch = buildPatchDb(from: 1, to: 2);
      final pdb = sqlite3.sqlite3.open(patch);
      pdb.execute(
          'CREATE TABLE upsert_line_content (id INTEGER PRIMARY KEY, content TEXT NOT NULL)');
      pdb.execute("INSERT INTO upsert_line_content VALUES (20,'Y2')");
      pdb.close();

      final expected = buildBaseDb(version: 2, sourceRows: []);
      final edb = sqlite3.sqlite3.open(expected);
      createTables(edb);
      edb.execute("INSERT INTO line_content VALUES (10,'x'),(20,'Y2')");
      edb.close();

      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: _hashOf(base),
        toHash: _hashOf(expected),
      );
      final result =
          _applier.apply(dbPath: base, patchPath: patch, manifest: manifest);
      expect(result.booksTouched, {2});
      expect(result.hasChangesOutsideBooksTouched, isFalse);
    });

    test('דלתא 6→6: עדכון line לא מוחק את line_content, ומחיקה מתגלגלת', () {
      void createTables(sqlite3.Database db) {
        db.execute("UPDATE schema_meta SET value = '6' "
            "WHERE key = 'db_schema_version'");
        db.execute('CREATE TABLE line (id INTEGER PRIMARY KEY, '
            'bookId INTEGER NOT NULL, lineIndex INTEGER NOT NULL, heRef TEXT)');
        db.execute('CREATE TABLE line_content (id INTEGER PRIMARY KEY, '
            'content TEXT NOT NULL, '
            'FOREIGN KEY (id) REFERENCES line(id) ON DELETE CASCADE)');
        db.execute('CREATE TABLE version_line (versionId INTEGER NOT NULL, '
            'lineId INTEGER NOT NULL, content TEXT, '
            'charCount INTEGER NOT NULL DEFAULT 0, '
            'PRIMARY KEY (versionId, lineId), '
            'FOREIGN KEY (lineId) REFERENCES line(id) ON DELETE CASCADE)');
      }

      final base = buildBaseDb(version: 1, sourceRows: []);
      final bdb = sqlite3.sqlite3.open(base);
      createTables(bdb);
      bdb.execute("INSERT INTO line VALUES (10,1,0,'a'),(20,1,1,'b')");
      bdb.execute("INSERT INTO line_content VALUES (10,'x'),(20,'y')");
      bdb.execute("INSERT INTO version_line VALUES (1,10,NULL,1),(1,20,'v',1)");
      bdb.close();

      final patch = buildPatchDb(from: 1, to: 2, schemaVersion: 4);
      final pdb = sqlite3.sqlite3.open(patch);
      pdb.execute('CREATE TABLE upsert_line (id INTEGER PRIMARY KEY, '
          'bookId INTEGER, lineIndex INTEGER, heRef TEXT)');
      pdb.execute("INSERT INTO upsert_line VALUES (10,1,0,'a2'),(30,1,1,'c')");
      pdb.execute('CREATE TABLE upsert_line_content '
          '(id INTEGER PRIMARY KEY, content TEXT NOT NULL)');
      pdb.execute("INSERT INTO upsert_line_content VALUES (30,'z')");
      pdb.execute('CREATE TABLE upsert_version_line (versionId INTEGER, '
          'lineId INTEGER, content TEXT, charCount INTEGER, '
          'PRIMARY KEY (versionId, lineId))');
      pdb.execute('INSERT INTO upsert_version_line VALUES (1,30,NULL,1)');
      pdb.execute('CREATE TABLE delete_line (id INTEGER PRIMARY KEY)');
      pdb.execute('INSERT INTO delete_line VALUES (20)');
      pdb.close();

      final expected = buildBaseDb(version: 2, sourceRows: []);
      final edb = sqlite3.sqlite3.open(expected);
      createTables(edb);
      edb.execute("INSERT INTO line VALUES (10,1,0,'a2'),(30,1,1,'c')");
      edb.execute("INSERT INTO line_content VALUES (10,'x'),(30,'z')");
      edb.execute(
          'INSERT INTO version_line VALUES (1,10,NULL,1),(1,30,NULL,1)');
      edb.close();

      final manifest = _manifest(
        from: 1,
        to: 2,
        fromSchema: 6,
        toSchema: 6,
        fromHash: _hashWithOrder(base, kHashTableOrderSchema6),
        toHash: _hashWithOrder(expected, kHashTableOrderSchema6),
      );
      // אין delete_line_content ואין delete_version_line: ה-cascade מוחק אותן.
      final result =
          _applier.apply(dbPath: base, patchPath: patch, manifest: manifest);
      expect(result.resultHash, manifest.toContentHash);
      final db = sqlite3.sqlite3.open(base, mode: sqlite3.OpenMode.readOnly);
      try {
        expect(
            db
                .select('SELECT id FROM line_content ORDER BY id')
                .map((r) => r['id']),
            [10, 30]);
        expect(
            db
                .select(
                    'SELECT lineId, content FROM version_line ORDER BY lineId')
                .map((r) => (r['lineId'], r['content'])),
            [(10, null), (30, null)]);
      } finally {
        db.close();
      }
    });

    test('booksTouched ממפה tocText משותף ו-junction של מטא-דאטה לספרים', () {
      final base = buildBaseDb(version: 1, sourceRows: []);
      final bdb = sqlite3.sqlite3.open(base);
      bdb.execute('CREATE TABLE book (id INTEGER PRIMARY KEY, title TEXT)');
      bdb.execute('CREATE TABLE tocText (id INTEGER PRIMARY KEY, text TEXT)');
      bdb.execute('CREATE TABLE tocEntry '
          '(id INTEGER PRIMARY KEY, bookId INTEGER, textId INTEGER)');
      bdb.execute('CREATE TABLE book_author '
          '(bookId INTEGER, authorId INTEGER, PRIMARY KEY (bookId, authorId))');
      bdb.execute("INSERT INTO book VALUES (1,'א'),(2,'ב'),(3,'ג')");
      bdb.execute("INSERT INTO tocText VALUES (100,'פרק')");
      // ספרים 1 ו-2 חולקים את אותו tocText
      bdb.execute('INSERT INTO tocEntry VALUES (7,1,100),(8,2,100)');
      bdb.execute('INSERT INTO book_author VALUES (3,50)');
      bdb.close();

      final patch = buildPatchDb(from: 1, to: 2);
      final pdb = sqlite3.sqlite3.open(patch);
      pdb.execute(
          'CREATE TABLE upsert_tocText (id INTEGER PRIMARY KEY, text TEXT)');
      pdb.execute("INSERT INTO upsert_tocText VALUES (100,'פרק-חדש')");
      pdb.execute('CREATE TABLE delete_book_author '
          '(bookId INTEGER, authorId INTEGER, PRIMARY KEY (bookId, authorId))');
      pdb.execute('INSERT INTO delete_book_author VALUES (3,50)');
      pdb.close();

      final expected = buildBaseDb(version: 2, sourceRows: []);
      final edb = sqlite3.sqlite3.open(expected);
      edb.execute('CREATE TABLE book (id INTEGER PRIMARY KEY, title TEXT)');
      edb.execute('CREATE TABLE tocText (id INTEGER PRIMARY KEY, text TEXT)');
      edb.execute('CREATE TABLE tocEntry '
          '(id INTEGER PRIMARY KEY, bookId INTEGER, textId INTEGER)');
      edb.execute('CREATE TABLE book_author '
          '(bookId INTEGER, authorId INTEGER, PRIMARY KEY (bookId, authorId))');
      edb.execute("INSERT INTO book VALUES (1,'א'),(2,'ב'),(3,'ג')");
      edb.execute("INSERT INTO tocText VALUES (100,'פרק-חדש')");
      edb.execute('INSERT INTO tocEntry VALUES (7,1,100),(8,2,100)');
      edb.close();

      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: _hashOf(base),
        toHash: _hashOf(expected),
      );
      final result =
          _applier.apply(dbPath: base, patchPath: patch, manifest: manifest);
      // 1+2 דרך ה-tocText המשותף, 3 דרך מחיקת book_author
      expect(result.booksTouched, {1, 2, 3});
    });

    test('booksTouched ריק כשה-patch לא נוגע בטבלאות ספרים', () {
      final base = buildBaseDb(version: 1, sourceRows: [
        [1, 'a'],
      ]);
      final patch = buildPatchDb(from: 1, to: 2, upsertSource: [
        [2, 'b'],
      ]);
      final expected = buildBaseDb(version: 2, sourceRows: [
        [1, 'a'],
        [2, 'b'],
      ]);
      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: _hashOf(base),
        toHash: _hashOf(expected),
      );
      final result =
          _applier.apply(dbPath: base, patchPath: patch, manifest: manifest);
      expect(result.booksTouched, isEmpty);
      // source אינה מכוסה ב-booksTouched — הצרכן צריך trigger לרענון מלא
      expect(result.hasChangesOutsideBooksTouched, isTrue);
    });

    test('verifyFromHash מזהה DB מקומי ששונה', () {
      final base = buildBaseDb(version: 1, sourceRows: [
        [1, 'a'],
      ]);
      final patch = buildPatchDb(from: 1, to: 2, upsertSource: [
        [2, 'b'],
      ]);
      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: 'not-the-real-hash',
        toHash: 'whatever',
      );
      expect(
        () =>
            _applier.apply(dbPath: base, patchPath: patch, manifest: manifest),
        throwsA(isA<PatchApplyException>()),
      );
    });

    test('toSchemaVersion לא מוכר + verifyFromHash=false → זריקה לפני כל כתיבה',
        () {
      final base = buildBaseDb(version: 1, sourceRows: [
        [1, 'a'],
      ]);
      final patch = buildPatchDb(from: 1, to: 2, upsertSource: [
        [2, 'b'],
      ]);
      final bytesBefore = File(base).readAsBytesSync();
      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: 'irrelevant',
        toHash: 'irrelevant',
        toSchema: 99,
      );
      expect(
        () => _applier.apply(
          dbPath: base,
          patchPath: patch,
          manifest: manifest,
          verifyFromHash: false,
        ),
        throwsA(isA<PatchApplyException>()),
      );
      // ה-preflight רץ לפני פתיחת ה-DB — הקובץ זהה בתים למצב ההתחלתי
      expect(File(base).readAsBytesSync(), bytesBefore);
    });

    test(
        'fromSchemaVersion לא מוכר + verifyFromHash=false → זריקה לפני כל כתיבה',
        () {
      final base = buildBaseDb(version: 1, sourceRows: [
        [1, 'a'],
      ]);
      final patch = buildPatchDb(from: 1, to: 2, upsertSource: [
        [2, 'b'],
      ]);
      final bytesBefore = File(base).readAsBytesSync();
      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: 'irrelevant',
        toHash: 'irrelevant',
        fromSchema: 0,
      );
      expect(
        () => _applier.apply(
          dbPath: base,
          patchPath: patch,
          manifest: manifest,
          verifyFromHash: false,
        ),
        throwsA(isA<PatchApplyException>()),
      );
      expect(File(base).readAsBytesSync(), bytesBefore);
    });
  });

  group('שדרוג סכמה 2→3 (link_suppressed_side)', () {
    // המסלול האמיתי של שלב 2: ה-DB המקומי בסכמה 2, ה-patch מביא CREATE TABLE
    // כמיגרציה ומאכלס אותה. ה-from-hash חייב להיחשב בסדר סכמה-2 וה-to-hash
    // בסדר סכמה-3, אחרת ה-apply נדחה על DB תקין לחלוטין.
    String buildSchema3Db({
      required int version,
      required List<List> rows,
      int reasonMask = 4,
      String name = 'expected',
    }) {
      final path = '${tmp.path}/${name}_s3_$version.db';
      final db = sqlite3.sqlite3.open(path);
      db.execute('CREATE TABLE schema_meta (key TEXT PRIMARY KEY, value TEXT)');
      db.execute("INSERT INTO schema_meta VALUES ('db_version','$version'),"
          "('db_schema_version','3')");
      db.execute('CREATE TABLE source (id INTEGER PRIMARY KEY, name TEXT)');
      for (final r in rows) {
        db.execute('INSERT INTO source VALUES (?,?)', [r[0], r[1]]);
      }
      db.execute('CREATE TABLE link_suppressed_side (linkId INTEGER NOT NULL, '
          'side INTEGER NOT NULL, reasonMask INTEGER NOT NULL, '
          'PRIMARY KEY (linkId, side))');
      db.execute(
        'INSERT INTO link_suppressed_side VALUES (7,0,?)',
        [reasonMask],
      );
      db.close();
      return path;
    }

    test('CREATE TABLE + אכלוס, ושתי גרסאות ה-hash נבחרות נכון', () {
      final base = buildBaseDb(version: 1, sourceRows: [
        [1, 'aleph'],
      ]);
      final patch = buildPatchDb(
        from: 1,
        to: 2,
        migrations: [
          'CREATE TABLE link_suppressed_side (linkId INTEGER NOT NULL, '
              'side INTEGER NOT NULL, reasonMask INTEGER NOT NULL, '
              'PRIMARY KEY (linkId, side))',
        ],
      );
      final pdb = sqlite3.sqlite3.open(patch);
      pdb.execute('CREATE TABLE upsert_link_suppressed_side (linkId INTEGER, '
          'side INTEGER, reasonMask INTEGER, PRIMARY KEY (linkId, side))');
      pdb.execute('INSERT INTO upsert_link_suppressed_side VALUES (7,0,4)');
      pdb.execute(
        "UPDATE upsert_schema_meta SET value='2' WHERE key='db_version'",
      );
      pdb.execute(
        "INSERT INTO upsert_schema_meta VALUES ('db_schema_version','3')",
      );
      pdb.close();

      final expected = buildSchema3Db(version: 2, rows: [
        [1, 'aleph'],
      ]);

      final manifest = _manifest(
        from: 1,
        to: 2,
        fromSchema: 2,
        toSchema: 3,
        // ה-from נמדד בסדר סכמה-2, ה-to בסדר סכמה-3 — כמו שהאפליר עושה.
        fromHash: _hashOf(base),
        toHash: _hashWithOrder(expected, kHashTableOrderSchema3),
      );

      final result = _applier.apply(
        dbPath: base,
        patchPath: patch,
        manifest: manifest,
      );

      expect(result.resultHash, manifest.toContentHash);
      final db = sqlite3.sqlite3.open(base, mode: sqlite3.OpenMode.readOnly);
      expect(
        db
            .select('SELECT linkId, side, reasonMask FROM link_suppressed_side')
            .map((r) => r.values.toList()),
        [
          [7, 0, 4]
        ],
      );
      expect(
        db
            .select(
                "SELECT value FROM schema_meta WHERE key='db_schema_version'")
            .first
            .values
            .first,
        '3',
      );
      db.close();
    });

    test('סכמה 3→3 מעדכנת reasonMask על מפתח קיים', () {
      final base = buildSchema3Db(
        version: 2,
        rows: [
          [1, 'aleph'],
        ],
        name: 'base',
      );
      final patch = buildPatchDb(from: 2, to: 3, schemaVersion: 3);
      final pdb = sqlite3.sqlite3.open(patch);
      pdb.execute(
        'CREATE TABLE upsert_link_suppressed_side (linkId INTEGER, '
        'side INTEGER, reasonMask INTEGER, PRIMARY KEY (linkId, side))',
      );
      pdb.execute('INSERT INTO upsert_link_suppressed_side VALUES (7,0,5)');
      pdb.close();

      final expected = buildSchema3Db(
        version: 3,
        rows: [
          [1, 'aleph'],
        ],
        reasonMask: 5,
      );
      final manifest = _manifest(
        from: 2,
        to: 3,
        fromSchema: 3,
        toSchema: 3,
        fromHash: _hashWithOrder(base, kHashTableOrderSchema3),
        toHash: _hashWithOrder(expected, kHashTableOrderSchema3),
      );

      final result = _applier.apply(
        dbPath: base,
        patchPath: patch,
        manifest: manifest,
      );

      expect(result.resultHash, manifest.toContentHash);
      final db = sqlite3.sqlite3.open(base, mode: sqlite3.OpenMode.readOnly);
      expect(
        db
            .select(
              'SELECT reasonMask FROM link_suppressed_side '
              'WHERE linkId=7 AND side=0',
            )
            .single
            .values
            .single,
        5,
      );
      db.close();
    });

    test('לקוח ישן דוחה patch של סכמה 3 לפני שהוא נוגע ב-DB', () {
      // supportedPatchFormatVersion=2 מדמה גרסת אפליקציה שלא עודכנה.
      const oldClient = PatchApplier(supportedPatchFormatVersion: 2);
      final base = buildBaseDb(version: 1, sourceRows: [
        [1, 'aleph'],
      ]);
      final before = _hashOf(base);
      final patch = buildPatchDb(from: 1, to: 2, schemaVersion: 3);
      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: before,
        toHash: before,
      );

      expect(
        () =>
            oldClient.apply(dbPath: base, patchPath: patch, manifest: manifest),
        throwsA(isA<PatchApplyException>()),
      );
      // fail-closed: ה-DB לא נגוע.
      expect(_hashOf(base), before);
    });

    test('גרסת פורמט patch לא חיובית נדחית לפני שינוי ה-DB', () {
      for (final schemaVersion in [0, -1]) {
        final base = buildBaseDb(version: 1, sourceRows: [
          [1, 'aleph'],
        ]);
        final before = _hashOf(base);
        final patch = buildPatchDb(
          from: 1,
          to: 2,
          schemaVersion: schemaVersion,
        );
        final manifest = _manifest(
          from: 1,
          to: 2,
          fromHash: before,
          toHash: before,
        );

        expect(
          () => _applier.apply(
            dbPath: base,
            patchPath: patch,
            manifest: manifest,
          ),
          throwsA(isA<PatchApplyException>()),
        );
        expect(_hashOf(base), before);
        File(patch).deleteSync();
        File(base).deleteSync();
      }
    });

    test('גרסת פורמט במניפסט חייבת להתאים ל-patch_meta', () {
      final base = buildBaseDb(version: 1, sourceRows: [
        [1, 'aleph'],
      ]);
      final before = _hashOf(base);
      final patch = buildPatchDb(from: 1, to: 2, schemaVersion: 3);
      final manifest = _manifest(
        from: 1,
        to: 2,
        patchFormat: 4,
        fromHash: before,
        toHash: before,
      );

      expect(
        () => _applier.apply(
          dbPath: base,
          patchPath: patch,
          manifest: manifest,
        ),
        throwsA(isA<PatchApplyException>()),
      );
      expect(_hashOf(base), before);
    });
  });

  group('שדרוג סכמה 3→4 (line_ref + line_dh)', () {
    // המסלול האמיתי של שדרוג הסכמה: ה-DB המקומי בסכמה 3, ה-patch מביא
    // CREATE TABLE כמיגרציה ומאכלס אותה. ה-from-hash נחשב בסדר סכמה-3
    // וה-to-hash בסדר סכמה-4, אחרת ה-apply נדחה על DB תקין לחלוטין.
    String buildSchema3Db({
      required int version,
      required List<List> rows,
      String name = 'expected',
      bool withUnsignedIndexes = false,
    }) {
      final path = '${tmp.path}/${name}_s3_$version.db';
      final db = sqlite3.sqlite3.open(path);
      db.execute('CREATE TABLE schema_meta (key TEXT PRIMARY KEY, value TEXT)');
      db.execute("INSERT INTO schema_meta VALUES ('db_version','$version'),"
          "('db_schema_version','3')");
      db.execute('CREATE TABLE source (id INTEGER PRIMARY KEY, name TEXT)');
      for (final r in rows) {
        db.execute('INSERT INTO source VALUES (?,?)', [r[0], r[1]]);
      }
      if (withUnsignedIndexes) {
        db.execute('CREATE TABLE line_ref (bookId INTEGER NOT NULL, '
            'refKeyHash INTEGER NOT NULL, lineIndex INTEGER NOT NULL, '
            'PRIMARY KEY (bookId, refKeyHash, lineIndex)) WITHOUT ROWID');
        db.execute('INSERT INTO line_ref VALUES (12,777,3),(12,999,9)');
        db.execute('CREATE TABLE line_dh (bookId INTEGER NOT NULL, '
            'dhText TEXT NOT NULL, lineIndex INTEGER NOT NULL, '
            'PRIMARY KEY (bookId, dhText, lineIndex)) WITHOUT ROWID');
        db.execute("INSERT INTO line_dh VALUES (12,'מאימתי קורין',3),"
            "(12,'רשומה ישנה',9)");
      }
      db.close();
      return path;
    }

    String buildSchema4Db({
      required int version,
      required List<List> rows,
      required List<List> lineRefRows,
      String name = 'expected',
    }) {
      final path = '${tmp.path}/${name}_s4_$version.db';
      final db = sqlite3.sqlite3.open(path);
      db.execute('CREATE TABLE schema_meta (key TEXT PRIMARY KEY, value TEXT)');
      db.execute("INSERT INTO schema_meta VALUES ('db_version','$version'),"
          "('db_schema_version','4')");
      db.execute('CREATE TABLE source (id INTEGER PRIMARY KEY, name TEXT)');
      for (final r in rows) {
        db.execute('INSERT INTO source VALUES (?,?)', [r[0], r[1]]);
      }
      db.execute('CREATE TABLE line_ref (bookId INTEGER NOT NULL, '
          'refKeyHash INTEGER NOT NULL, lineIndex INTEGER NOT NULL, '
          'PRIMARY KEY (bookId, refKeyHash, lineIndex)) WITHOUT ROWID');
      for (final r in lineRefRows) {
        db.execute('INSERT INTO line_ref VALUES (?,?,?)', [r[0], r[1], r[2]]);
      }
      db.execute('CREATE TABLE line_dh (bookId INTEGER NOT NULL, '
          'dhText TEXT NOT NULL, lineIndex INTEGER NOT NULL, '
          'PRIMARY KEY (bookId, dhText, lineIndex)) WITHOUT ROWID');
      db.execute("INSERT INTO line_dh VALUES (12,'מאימתי קורין',3),"
          "(12,'עד סוף האשמורה',4)");
      db.close();
      return path;
    }

    test('manifest ידני של schema 4 ללא patchFormatVersion נדחה ללא שינוי', () {
      final base = buildSchema3Db(
        version: 3,
        rows: [
          [1, 'aleph'],
        ],
        name: 'missing_format_base',
      );
      final before = _hashWithOrder(base, kHashTableOrderSchema3);
      final patch = buildPatchDb(from: 3, to: 4, schemaVersion: 4);
      final manifest = _manifest(
        from: 3,
        to: 4,
        fromSchema: 3,
        toSchema: 4,
        omitPatchFormat: true,
        fromHash: before,
        toHash: before,
      );

      expect(
        () => _applier.apply(
          dbPath: base,
          patchPath: patch,
          manifest: manifest,
        ),
        throwsA(isA<PatchApplyException>()),
      );
      expect(_hashWithOrder(base, kHashTableOrderSchema3), before);
    });

    test('CREATE TABLE + אכלוס, ושתי גרסאות ה-hash נבחרות נכון', () {
      final base = buildSchema3Db(
          version: 3,
          rows: [
            [1, 'aleph'],
          ],
          name: 'base',
          withUnsignedIndexes: true);
      final deltaClientBase = buildSchema3Db(
          version: 3,
          rows: [
            [1, 'aleph'],
          ],
          name: 'delta_client_without_indexes');
      final patch = buildPatchDb(
        from: 3,
        to: 4,
        schemaVersion: 4,
        migrations: [
          'DROP TABLE IF EXISTS "line_ref"',
          'CREATE TABLE line_ref (bookId INTEGER NOT NULL, '
              'refKeyHash INTEGER NOT NULL, lineIndex INTEGER NOT NULL, '
              'PRIMARY KEY (bookId, refKeyHash, lineIndex)) WITHOUT ROWID',
          'DROP TABLE IF EXISTS "line_dh"',
          'CREATE TABLE line_dh (bookId INTEGER NOT NULL, '
              'dhText TEXT NOT NULL, lineIndex INTEGER NOT NULL, '
              'PRIMARY KEY (bookId, dhText, lineIndex)) WITHOUT ROWID',
        ],
      );
      final pdb = sqlite3.sqlite3.open(patch);
      pdb.execute('CREATE TABLE upsert_line_ref (bookId INTEGER, '
          'refKeyHash INTEGER, lineIndex INTEGER, '
          'PRIMARY KEY (bookId, refKeyHash, lineIndex))');
      pdb.execute('INSERT INTO upsert_line_ref VALUES (12,777,3),(12,778,4)');
      pdb.execute('CREATE TABLE upsert_line_dh (bookId INTEGER, '
          'dhText TEXT, lineIndex INTEGER, '
          'PRIMARY KEY (bookId, dhText, lineIndex))');
      pdb.execute("INSERT INTO upsert_line_dh VALUES (12,'מאימתי קורין',3),"
          "(12,'עד סוף האשמורה',4)");
      pdb.execute(
        "UPDATE upsert_schema_meta SET value='4' WHERE key='db_version'",
      );
      pdb.execute(
        "INSERT INTO upsert_schema_meta VALUES ('db_schema_version','4')",
      );
      pdb.close();

      final expected = buildSchema4Db(version: 4, rows: [
        [1, 'aleph'],
      ], lineRefRows: [
        [12, 777, 3],
        [12, 778, 4],
      ]);

      final manifest = _manifest(
        from: 3,
        to: 4,
        fromSchema: 3,
        toSchema: 4,
        fromHash: _hashWithOrder(base, kHashTableOrderSchema3),
        toHash: _hashWithOrder(expected, kHashTableOrderSchema4),
      );

      final result = _applier.apply(
        dbPath: base,
        patchPath: patch,
        manifest: manifest,
      );

      expect(result.resultHash, manifest.toContentHash);
      final deltaClientResult = _applier.apply(
        dbPath: deltaClientBase,
        patchPath: patch,
        manifest: manifest,
      );
      expect(deltaClientResult.resultHash, manifest.toContentHash);
      // line_ref/line_dh הם אינדקסים נגזרים — לא שינוי שדורש רענון אינדקס חיפוש.
      expect(result.booksTouched, isEmpty);
      expect(result.hasChangesOutsideBooksTouched, isFalse);
      final db = sqlite3.sqlite3.open(base, mode: sqlite3.OpenMode.readOnly);
      expect(
        db
            .select('SELECT bookId, refKeyHash, lineIndex FROM line_ref '
                'ORDER BY refKeyHash')
            .map((r) => r.values.toList()),
        [
          [12, 777, 3],
          [12, 778, 4],
        ],
      );
      expect(
        db
            .select('SELECT dhText FROM line_dh ORDER BY lineIndex')
            .map((r) => r.values.first),
        ['מאימתי קורין', 'עד סוף האשמורה'],
      );
      expect(
        db
            .select(
                "SELECT value FROM schema_meta WHERE key='db_schema_version'")
            .first
            .values
            .first,
        '4',
      );
      db.close();
    });

    test('לקוח בסכמה-3 דוחה patch של סכמה 4 לפני שהוא נוגע ב-DB', () {
      // supportedPatchFormatVersion=3 מדמה גרסת אפליקציה שלא עודכנה.
      const oldClient = PatchApplier(supportedPatchFormatVersion: 3);
      final base = buildSchema3Db(
          version: 3,
          rows: [
            [1, 'aleph'],
          ],
          name: 'base');
      final before = _hashWithOrder(base, kHashTableOrderSchema3);
      final patch = buildPatchDb(from: 3, to: 4, schemaVersion: 4);
      final manifest = _manifest(
        from: 3,
        to: 4,
        fromSchema: 3,
        toSchema: 3,
        fromHash: before,
        toHash: before,
      );

      expect(
        () =>
            oldClient.apply(dbPath: base, patchPath: patch, manifest: manifest),
        throwsA(isA<PatchApplyException>()),
      );
      // fail-closed: ה-DB לא נגוע.
      expect(_hashWithOrder(base, kHashTableOrderSchema3), before);
    });

    test('כשל toContentHash מחזיר DROP+CREATE ואת נתוני האינדקס הישנים', () {
      final base = buildSchema3Db(
        version: 3,
        rows: [
          [1, 'aleph'],
        ],
        name: 'rollback_base',
        withUnsignedIndexes: true,
      );
      final before = _hashWithOrder(base, kHashTableOrderSchema3);
      final patch = buildPatchDb(
        from: 3,
        to: 4,
        schemaVersion: 4,
        migrations: [
          'DROP TABLE IF EXISTS "line_ref"',
          'CREATE TABLE line_ref (bookId INTEGER NOT NULL, '
              'refKeyHash INTEGER NOT NULL, lineIndex INTEGER NOT NULL, '
              'PRIMARY KEY (bookId, refKeyHash, lineIndex)) WITHOUT ROWID',
          'DROP TABLE IF EXISTS "line_dh"',
          'CREATE TABLE line_dh (bookId INTEGER NOT NULL, '
              'dhText TEXT NOT NULL, lineIndex INTEGER NOT NULL, '
              'PRIMARY KEY (bookId, dhText, lineIndex)) WITHOUT ROWID',
        ],
      );
      final pdb = sqlite3.sqlite3.open(patch);
      pdb.execute('CREATE TABLE upsert_line_ref (bookId INTEGER, '
          'refKeyHash INTEGER, lineIndex INTEGER, '
          'PRIMARY KEY (bookId, refKeyHash, lineIndex))');
      pdb.execute('INSERT INTO upsert_line_ref VALUES (12,777,3),(12,778,4)');
      pdb.execute('CREATE TABLE upsert_line_dh (bookId INTEGER, '
          'dhText TEXT, lineIndex INTEGER, '
          'PRIMARY KEY (bookId, dhText, lineIndex))');
      pdb.execute("INSERT INTO upsert_line_dh VALUES (12,'חדש',3)");
      pdb.execute(
        "UPDATE upsert_schema_meta SET value='4' WHERE key='db_version'",
      );
      pdb.execute(
        "INSERT INTO upsert_schema_meta VALUES ('db_schema_version','4')",
      );
      pdb.close();

      final manifest = _manifest(
        from: 3,
        to: 4,
        fromSchema: 3,
        toSchema: 4,
        patchFormat: 4,
        fromHash: before,
        toHash: List.filled(64, '0').join(),
      );
      expect(
        () => _applier.apply(
          dbPath: base,
          patchPath: patch,
          manifest: manifest,
        ),
        throwsA(
          isA<PatchApplyException>().having(
            (e) => e.hashMismatchStage,
            'hashMismatchStage',
            PatchHashMismatchStage.toContentHash,
          ),
        ),
      );

      expect(_hashWithOrder(base, kHashTableOrderSchema3), before);
      final db = sqlite3.sqlite3.open(base, mode: sqlite3.OpenMode.readOnly);
      expect(
        db
            .select('SELECT refKeyHash FROM line_ref ORDER BY lineIndex')
            .map((row) => row.values.first),
        [777, 999],
      );
      expect(
        db
            .select('SELECT dhText FROM line_dh ORDER BY lineIndex')
            .map((row) => row.values.first),
        ['מאימתי קורין', 'רשומה ישנה'],
      );
      expect(
        db
            .select(
              "SELECT value FROM schema_meta WHERE key='db_schema_version'",
            )
            .single
            .values
            .first,
        '3',
      );
      db.close();
    });
  });

  group('שדרוג סכמה 4→5 (line_dh.dhDisplay)', () {
    test('המיגרציה רצה לפני snapshot מלא ומעדכנת שורות עם PK קיים', () {
      final base = '${tmp.path}/schema4_v26.db';
      final baseDb = sqlite3.sqlite3.open(base);
      baseDb.execute(
          'CREATE TABLE schema_meta (key TEXT PRIMARY KEY, value TEXT)');
      baseDb.execute("INSERT INTO schema_meta VALUES "
          "('db_version','26'),('db_schema_version','4')");
      baseDb.execute('CREATE TABLE line_dh ('
          'bookId INTEGER NOT NULL, dhText TEXT NOT NULL, '
          'lineIndex INTEGER NOT NULL, '
          'PRIMARY KEY (bookId, dhText, lineIndex)) WITHOUT ROWID');
      baseDb.execute("INSERT INTO line_dh VALUES "
          "(1,'מאימתי קורין',0),(1,'משעה',1)");
      baseDb.close();

      final expected = '${tmp.path}/schema5_v27.db';
      final expectedDb = sqlite3.sqlite3.open(expected);
      expectedDb.execute(
          'CREATE TABLE schema_meta (key TEXT PRIMARY KEY, value TEXT)');
      expectedDb.execute("INSERT INTO schema_meta VALUES "
          "('db_version','27'),('db_schema_version','5')");
      expectedDb.execute('CREATE TABLE line_dh ('
          'bookId INTEGER NOT NULL, dhText TEXT NOT NULL, '
          'lineIndex INTEGER NOT NULL, dhDisplay TEXT NOT NULL, '
          'PRIMARY KEY (bookId, dhText, lineIndex)) WITHOUT ROWID');
      expectedDb.execute("INSERT INTO line_dh VALUES "
          "(1,'מאימתי קורין',0,'מאימתי קורין'),"
          "(1,'משעה',1,'משעה שהכהנים')");
      expectedDb.close();

      final patch = '${tmp.path}/schema4-5.db';
      final patchDb = sqlite3.sqlite3.open(patch);
      patchDb.execute(
          'CREATE TABLE patch_meta (key TEXT PRIMARY KEY, value TEXT)');
      patchDb.execute("INSERT INTO patch_meta VALUES "
          "('schema_version','4'),('from_version','26'),('to_version','27')");
      patchDb.execute(
          'CREATE TABLE migrations (version INTEGER PRIMARY KEY, sql TEXT)');
      patchDb.execute('INSERT INTO migrations VALUES (1, ?)', [
        "ALTER TABLE \"line_dh\" ADD COLUMN \"dhDisplay\" TEXT NOT NULL DEFAULT ''"
      ]);
      patchDb.execute(
          'CREATE TABLE upsert_schema_meta (key TEXT PRIMARY KEY, value TEXT)');
      patchDb.execute("INSERT INTO upsert_schema_meta VALUES "
          "('db_version','27'),('db_schema_version','5')");
      patchDb.execute('CREATE TABLE upsert_line_dh ('
          'bookId INTEGER NOT NULL, dhText TEXT NOT NULL, '
          'lineIndex INTEGER NOT NULL, dhDisplay TEXT NOT NULL, '
          'PRIMARY KEY (bookId, dhText, lineIndex)) WITHOUT ROWID');
      patchDb.execute("INSERT INTO upsert_line_dh VALUES "
          "(1,'מאימתי קורין',0,'מאימתי קורין'),"
          "(1,'משעה',1,'משעה שהכהנים')");
      patchDb.close();

      final manifest = _manifest(
        from: 26,
        to: 27,
        fromSchema: 4,
        toSchema: 5,
        patchFormat: 4,
        fromHash: _hashWithOrder(base, kHashTableOrderSchema4),
        toHash: _hashWithOrder(expected, kHashTableOrderSchema5),
      );
      final result =
          _applier.apply(dbPath: base, patchPath: patch, manifest: manifest);

      expect(result.migrations, 1);
      expect(result.upserts['line_dh'], 2);
      expect(result.resultHash, manifest.toContentHash);
      final applied = sqlite3.sqlite3.open(base);
      expect(
        applied
            .select('SELECT dhDisplay FROM line_dh ORDER BY lineIndex')
            .map((row) => row['dhDisplay'])
            .toList(),
        ['מאימתי קורין', 'משעה שהכהנים'],
      );
      applied.close();
    });
  });

  group('אימות חלקי לפי טבלאות', () {
    // כל ה-DB-ים כאן בסכמה-2, כדי שהמפות במניפסט יתאימו למפתחות
    // [kHashTableOrderSchema2] — התנאי לבחירת המסלול החלקי.
    String buildDb(
      String name, {
      required int version,
      List<List> sourceRows = const [],
      List<List>? bookRows,
    }) {
      final path = '${tmp.path}/$name.db';
      final db = sqlite3.sqlite3.open(path);
      db.execute('CREATE TABLE schema_meta (key TEXT PRIMARY KEY, value TEXT)');
      db.execute("INSERT INTO schema_meta VALUES ('db_version','$version'),"
          "('db_schema_version','2')");
      db.execute('CREATE TABLE source (id INTEGER PRIMARY KEY, name TEXT)');
      for (final r in sourceRows) {
        db.execute('INSERT INTO source VALUES (?,?)', [r[0], r[1]]);
      }
      if (bookRows != null) {
        db.execute('CREATE TABLE book (id INTEGER PRIMARY KEY, title TEXT)');
        for (final r in bookRows) {
          db.execute('INSERT INTO book VALUES (?,?)', [r[0], r[1]]);
        }
      }
      db.close();
      return path;
    }

    test('מפות hash אינן משנות את אימות ברירת המחדל המלא', () {
      final local = buildDb('default_full_local', version: 1, sourceRows: [
        [1, 'aleph'],
      ], bookRows: [
        [1, 'סטה'],
      ]);
      final canonFrom = buildDb('default_full_from', version: 1, sourceRows: [
        [1, 'aleph'],
      ], bookRows: [
        [1, 'קנוני'],
      ]);
      final canonTo = buildDb('default_full_to', version: 2, sourceRows: [
        [1, 'aleph'],
        [2, 'bet'],
      ], bookRows: [
        [1, 'קנוני'],
      ]);
      final before = _hashOf(local);
      final patch = buildPatchDb(from: 1, to: 2, upsertSource: [
        [2, 'bet'],
      ]);
      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: _hashOf(canonFrom),
        toHash: _hashOf(canonTo),
        fromTables: _tableHashesOf(canonFrom),
        toTables: _tableHashesOf(canonTo),
      );

      expect(
        () => _applier.apply(
          dbPath: local,
          patchPath: patch,
          manifest: manifest,
          verifyFromHash: false,
        ),
        throwsA(isA<PatchApplyException>()
            .having((e) => e.mismatchedTables, 'mismatchedTables', isNull)),
      );
      expect(_hashOf(local), before);
    });

    test('מאמת רק את הטבלאות שהשתנו ומדווח על השאר כדחויות', () {
      final base = buildDb('partial_base', version: 1, sourceRows: [
        [1, 'aleph'],
        [2, 'bet'],
      ]);
      final expected = buildDb('partial_expected', version: 2, sourceRows: [
        [1, 'ALEPH'],
        [2, 'bet'],
      ]);
      final patch = buildPatchDb(from: 1, to: 2, upsertSource: [
        [1, 'ALEPH'],
      ]);
      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: _hashOf(base),
        toHash: _hashOf(expected),
        fromTables: _tableHashesOf(base),
        toTables: _tableHashesOf(expected),
      );

      final result = _applier.apply(
        dbPath: base,
        patchPath: patch,
        manifest: manifest,
        enablePartialTableVerification: true,
      );

      // source השתנתה (וגם נגע בה ה-patch), schema_meta תמיד באימות.
      expect(result.verifiedTables, ['source', 'schema_meta']);
      expect(result.verifyTableBytes.keys, ['source', 'schema_meta']);
      expect(result.deferredTables, isNot(contains('source')));
      expect(result.deferredTables, contains('book'));
      expect(
        result.verifiedTables.length + result.deferredTables.length,
        kHashTableOrderSchema2.length,
      );
      expect(result.resultHash, manifest.toContentHash);
      expect(_hashOf(base), manifest.toContentHash);
    });

    test('טבלה שה-patch נגע בה בלי לשנות את ה-hash שלה עדיין מאומתת', () {
      final base = buildDb('touched_same_base', version: 1, sourceRows: [
        [1, 'aleph'],
      ]);
      final expected =
          buildDb('touched_same_expected', version: 2, sourceRows: [
        [1, 'aleph'],
      ]);
      // upsert של שורה זהה: from[source] == to[source], אך יש שורות ב-patch.
      final patch = buildPatchDb(from: 1, to: 2, upsertSource: [
        [1, 'aleph'],
      ]);
      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: _hashOf(base),
        toHash: _hashOf(expected),
        fromTables: _tableHashesOf(base),
        toTables: _tableHashesOf(expected),
      );

      final result = _applier.apply(
        dbPath: base,
        patchPath: patch,
        manifest: manifest,
        enablePartialTableVerification: true,
      );

      expect(result.verifiedTables, contains('source'));
      expect(result.deferredTables, isNot(contains('source')));
    });

    test('טבלה שה-hash שלה שונה במניפסט מאומתת גם בלי שורות ב-patch', () {
      final base = buildDb('hash_only_base', version: 1, bookRows: [
        [1, 'בראשית'],
      ]);
      final expected = buildDb('hash_only_expected', version: 2, bookRows: [
        [1, 'בראשית'],
      ]);
      final patch = buildPatchDb(from: 1, to: 2);
      // from[book] "אחר" מדמה שינוי שהגיע ממיגרציה ולא משורות patch.
      final fromTables = Map.of(_tableHashesOf(base))..['book'] = 'stale';
      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: _hashOf(base),
        toHash: _hashOf(expected),
        fromTables: fromTables,
        toTables: _tableHashesOf(expected),
      );

      final result = _applier.apply(
        dbPath: base,
        patchPath: patch,
        manifest: manifest,
        enablePartialTableVerification: true,
      );

      expect(result.verifiedTables, contains('book'));
      expect(result.deferredTables, isNot(contains('book')));
    });

    test('רמז הבתים לכל טבלה קובע את ה-total של מד ההתקדמות', () {
      final base = buildDb('hint_base', version: 1, sourceRows: [
        [1, 'aleph'],
      ]);
      final expected = buildDb('hint_expected', version: 2, sourceRows: [
        [1, 'aleph'],
        [2, 'bet'],
      ]);
      final patch = buildPatchDb(from: 1, to: 2, upsertSource: [
        [2, 'bet'],
      ]);
      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: _hashOf(base),
        toHash: _hashOf(expected),
        fromTables: _tableHashesOf(base),
        toTables: _tableHashesOf(expected),
      );

      var lastTotal = -1;
      _applier.apply(
        dbPath: base,
        patchPath: patch,
        manifest: manifest,
        verifyFromHash: false,
        enablePartialTableVerification: true,
        onVerifyProgress: (_, total) => lastTotal = total,
        verifyTableBytesHint: const {
          'source': 100,
          'schema_meta': 50,
          'book': 999999,
        },
      );
      expect(lastTotal, 150);
    });

    test('אי-התאמה בטבלה שה-patch נגע בה מדווחת בשמה ומגלגלת לאחור', () {
      final base = buildDb('mismatch_base', version: 1, sourceRows: [
        [1, 'aleph'],
      ]);
      final expected = buildDb('mismatch_expected', version: 2, sourceRows: [
        [1, 'aleph'],
        [2, 'bet'],
      ]);
      final before = _hashOf(base);
      final patch = buildPatchDb(from: 1, to: 2, upsertSource: [
        [2, 'bet'],
      ]);
      final toTables = _tableHashesOf(expected)
        ..['source'] = List.filled(64, '0').join();
      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: before,
        toHash: _hashOf(expected),
        fromTables: _tableHashesOf(base),
        toTables: toTables,
      );

      expect(
        () => _applier.apply(
          dbPath: base,
          patchPath: patch,
          manifest: manifest,
          enablePartialTableVerification: true,
        ),
        throwsA(isA<PatchApplyException>()
            .having(
          (e) => e.hashMismatchStage,
          'hashMismatchStage',
          PatchHashMismatchStage.toContentHash,
        )
            .having((e) => e.mismatchedTables, 'mismatchedTables', ['source'])),
      );
      expect(_hashOf(base), before);
    });

    test('סחיפה בטבלה שלא נגעו בה אינה מפילה את ה-apply ונשארת דחויה', () {
      final local = buildDb('drift_local', version: 1, sourceRows: [
        [1, 'aleph'],
      ], bookRows: [
        [1, 'סטה'],
      ]);
      final canonFrom = buildDb('drift_canon_from', version: 1, sourceRows: [
        [1, 'aleph'],
      ], bookRows: [
        [1, 'קנוני'],
      ]);
      final canonTo = buildDb('drift_canon_to', version: 2, sourceRows: [
        [1, 'aleph'],
        [2, 'bet'],
      ], bookRows: [
        [1, 'קנוני'],
      ]);
      final patch = buildPatchDb(from: 1, to: 2, upsertSource: [
        [2, 'bet'],
      ]);
      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: _hashOf(canonFrom),
        toHash: _hashOf(canonTo),
        fromTables: _tableHashesOf(canonFrom),
        toTables: _tableHashesOf(canonTo),
      );

      final result = _applier.apply(
        dbPath: local,
        patchPath: patch,
        manifest: manifest,
        verifyFromHash: false,
        enablePartialTableVerification: true,
      );
      expect(result.deferredTables, contains('book'));

      final drifted = _applier.verifyTableHashes(
        dbPath: local,
        schemaVersion: 2,
        expected: manifest.toTableContentHashes!,
        tables: result.deferredTables,
      );
      expect(drifted, ['book']);
      expect(
        _applier.verifyTableHashes(
          dbPath: local,
          schemaVersion: 2,
          expected: manifest.toTableContentHashes!,
          tables: result.verifiedTables,
        ),
        isEmpty,
      );
    });

    test('מניפסט ישן ללא מפות → אימות מלא תופס את אותה סחיפה', () {
      final local = buildDb('old_local', version: 1, sourceRows: [
        [1, 'aleph'],
      ], bookRows: [
        [1, 'סטה'],
      ]);
      final canonTo = buildDb('old_canon_to', version: 2, sourceRows: [
        [1, 'aleph'],
        [2, 'bet'],
      ], bookRows: [
        [1, 'קנוני'],
      ]);
      final before = _hashOf(local);
      final patch = buildPatchDb(from: 1, to: 2, upsertSource: [
        [2, 'bet'],
      ]);
      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: before,
        toHash: _hashOf(canonTo),
      );

      expect(
        () => _applier.apply(
          dbPath: local,
          patchPath: patch,
          manifest: manifest,
          verifyFromHash: false,
        ),
        throwsA(isA<PatchApplyException>()
            .having(
              (e) => e.hashMismatchStage,
              'hashMismatchStage',
              PatchHashMismatchStage.toContentHash,
            )
            .having((e) => e.mismatchedTables, 'mismatchedTables', isNull)),
      );
      expect(_hashOf(local), before);
    });

    test('מפות לא עקביות → אימות מלא תופס את הסחיפה', () {
      final local = buildDb('bad_maps_local', version: 1, sourceRows: [
        [1, 'aleph'],
      ], bookRows: [
        [1, 'סטה'],
      ]);
      final canonTo = buildDb('bad_maps_canon_to', version: 2, sourceRows: [
        [1, 'aleph'],
        [2, 'bet'],
      ], bookRows: [
        [1, 'קנוני'],
      ]);
      final full = _tableHashesOf(canonTo);
      final patch = buildPatchDb(from: 1, to: 2, upsertSource: [
        [2, 'bet'],
      ]);
      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: _hashOf(local),
        toHash: _hashOf(canonTo),
        // חלקיות במפתחות — לא סדר ה-hash המלא, ולכן חוזרים לאימות מלא.
        fromTables: {'source': full['source']!},
        toTables: {'source': full['source']!},
      );

      expect(
        () => _applier.apply(
          dbPath: local,
          patchPath: patch,
          manifest: manifest,
          verifyFromHash: false,
        ),
        throwsA(isA<PatchApplyException>()
            .having((e) => e.mismatchedTables, 'mismatchedTables', isNull)),
      );
    });

    test('מפות לא עקביות על DB תקין → עובר בלי טבלאות דחויות', () {
      final base = buildDb('bad_maps_ok_base', version: 1, sourceRows: [
        [1, 'aleph'],
      ]);
      final expected = buildDb('bad_maps_ok_expected', version: 2, sourceRows: [
        [1, 'aleph'],
        [2, 'bet'],
      ]);
      final patch = buildPatchDb(from: 1, to: 2, upsertSource: [
        [2, 'bet'],
      ]);
      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: _hashOf(base),
        toHash: _hashOf(expected),
        fromTables: const {'source': 'aa'},
        toTables: const {'source': 'aa'},
      );

      final result =
          _applier.apply(dbPath: base, patchPath: patch, manifest: manifest);
      expect(result.resultHash, manifest.toContentHash);
      expect(result.deferredTables, isEmpty);
      expect(result.verifiedTables, isEmpty);
      expect(result.verifyTableBytes, isEmpty);
    });
  });

  group('שדרוג סכמה 6→7 (line_note וטבלאות התצוגה)', () {
    // אות-באות כמו בחוזה של SeforimLibrary — אלה שורות ה-migrations של 6→7.
    const schema7Ddl = [
      'CREATE TABLE IF NOT EXISTS banner (\n'
          '    id INTEGER PRIMARY KEY NOT NULL,\n'
          '    text TEXT NOT NULL\n'
          ')',
      'CREATE TABLE IF NOT EXISTS book_banner (\n'
          '    bookId INTEGER PRIMARY KEY NOT NULL REFERENCES book(id) '
          'ON DELETE CASCADE,\n'
          '    bannerId INTEGER NOT NULL REFERENCES banner(id)\n'
          ')',
      'CREATE TABLE IF NOT EXISTS book_protection (\n'
          '    bookId INTEGER PRIMARY KEY NOT NULL REFERENCES book(id) '
          'ON DELETE CASCADE,\n'
          '    level INTEGER NOT NULL CHECK (level >= 1)\n'
          ')',
      'CREATE TABLE IF NOT EXISTS line_divine_name (\n'
          '    lineId INTEGER NOT NULL REFERENCES line(id) ON DELETE CASCADE,\n'
          '    charStart INTEGER NOT NULL,\n'
          '    span INTEGER NOT NULL,\n'
          '    PRIMARY KEY (lineId, charStart)\n'
          ') WITHOUT ROWID',
      'CREATE TABLE IF NOT EXISTS line_note (\n'
          '    lineId INTEGER NOT NULL REFERENCES line(id) ON DELETE CASCADE,\n'
          '    noteIndex INTEGER NOT NULL,\n'
          '    charPos INTEGER NOT NULL,\n'
          '    hasMarker INTEGER NOT NULL,\n'
          '    body TEXT NOT NULL,\n'
          '    PRIMARY KEY (lineId, noteIndex)\n'
          ') WITHOUT ROWID',
      'CREATE TABLE IF NOT EXISTS line_note_divine_name (\n'
          '    lineId INTEGER NOT NULL,\n'
          '    noteIndex INTEGER NOT NULL,\n'
          '    charStart INTEGER NOT NULL,\n'
          '    span INTEGER NOT NULL,\n'
          '    PRIMARY KEY (lineId, noteIndex, charStart),\n'
          '    FOREIGN KEY (lineId, noteIndex) REFERENCES line_note(lineId, '
          'noteIndex) ON DELETE CASCADE\n'
          ') WITHOUT ROWID',
    ];
    // כפי שה-producer של SeforimLibrary מוסיף עמודה לטבלה קיימת.
    const bookContentHashDdl = 'ALTER TABLE "book" ADD COLUMN "contentHash" '
        'INTEGER NOT NULL DEFAULT 0';
    const newTables = [
      'banner',
      'book_banner',
      'book_protection',
      'line_divine_name',
      'line_note',
      'line_note_divine_name',
    ];
    const lineWithNotes = 'פסוק<sup class="footnote-marker">1</sup> וסוף';
    const bannerTexts = [
      [4, 'באדיבות המו"ל [ויקי](https://w.org/{title})'],
    ];
    const banners = [
      [1, 4],
    ];
    const protections = [
      [2, 1],
    ];
    // span = אורך << 7 | מקור << 4 | סוג.
    const divineNames = [
      [10, 0, 529],
    ];
    // charPos: מיקום גלוי בשורה המופשטת — אחרי ה-sup המעוגן, או בסוף השורה.
    const notes = [
      [10, 0, 5, 1, 'גוף <i>ההערה</i>'],
      [10, 1, 10, 0, 'הערה בלי סימן'],
      [30, 0, 0, 1, 'בספר השני'],
    ];
    const noteDivineNames = [
      [10, 0, 4, 657],
      [30, 0, 0, 549],
    ];

    Map<String, List<List<Object?>>> newRows() => {
          'banner': bannerTexts,
          'book_banner': banners,
          'book_protection': protections,
          'line_divine_name': divineNames,
          'line_note': notes,
          'line_note_divine_name': noteDivineNames,
        };

    void insertRows(sqlite3.Database db, String prefix,
        Map<String, List<List<Object?>>> rows) {
      rows.forEach((table, list) {
        for (final r in list) {
          final marks = List.filled(r.length, '?').join(',');
          db.execute('INSERT INTO "$prefix$table" VALUES ($marks)', r);
        }
      });
    }

    String buildDb(String name,
        {required int version,
        required int schema,
        List<int> lines = const [10, 20, 30],
        List<int> books = const [1, 2],
        String line10 = lineWithNotes,
        Map<String, List<List<Object?>>> rows = const {},
        Map<int, int>? contentHashes}) {
      final path = '${tmp.path}/$name.db';
      final db = sqlite3.sqlite3.open(path);
      db.execute('CREATE TABLE schema_meta (key TEXT PRIMARY KEY, value TEXT)');
      db.execute("INSERT INTO schema_meta VALUES ('db_version','$version'),"
          "('db_schema_version','$schema')");
      db.execute('CREATE TABLE book (id INTEGER PRIMARY KEY, title TEXT)');
      for (final id in books) {
        db.execute('INSERT INTO book VALUES (?, ?)', [id, 'ספר $id']);
      }
      db.execute('CREATE TABLE line (id INTEGER PRIMARY KEY, '
          'bookId INTEGER NOT NULL, lineIndex INTEGER NOT NULL)');
      db.execute('CREATE TABLE line_content (id INTEGER PRIMARY KEY, '
          'content TEXT NOT NULL, '
          'FOREIGN KEY (id) REFERENCES line(id) ON DELETE CASCADE)');
      for (final id in lines) {
        db.execute('INSERT INTO line VALUES (?, ?, ?)',
            [id, id == 30 ? 2 : 1, id ~/ 10]);
        db.execute('INSERT INTO line_content VALUES (?, ?)',
            [id, id == 10 ? line10 : 'שורה $id']);
      }
      if (schema >= 7) {
        for (final ddl in schema7Ddl) {
          db.execute(ddl);
        }
        insertRows(db, '', rows);
      }
      if (contentHashes != null) {
        db.execute(bookContentHashDdl);
        contentHashes.forEach((id, hash) => db.execute(
            'UPDATE book SET contentHash = ? WHERE id = ?', [hash, id]));
      }
      db.close();
      return path;
    }

    String buildSchema6Base(String name) => buildDb(name,
        version: 1,
        schema: 6,
        line10: 'פסוק<sup class="footnote-marker">1</sup>'
            '<i class="footnote">גוף <i>ההערה</i></i> וסוף');

    String buildExpected7(String name) =>
        buildDb(name, version: 2, schema: 7, rows: newRows());

    /// patch 6→7 בפורמט 4: ה-DDL כ-migrations, ואז upserts בלבד — הטבלאות
    /// חדשות אצל הלקוח, ו-line_content מאבדת את גוף ההערה.
    String buildPatch6to7(String name,
        {Map<String, List<List<Object?>>>? rows, Map<int, int>? bookHashes}) {
      final path = '${tmp.path}/$name.db';
      final db = sqlite3.sqlite3.open(path);
      db.execute('CREATE TABLE patch_meta (key TEXT PRIMARY KEY, value TEXT)');
      db.execute("INSERT INTO patch_meta VALUES ('schema_version','4'),"
          "('from_version','1'),('to_version','2')");
      db.execute(
          'CREATE TABLE migrations (version INTEGER PRIMARY KEY, sql TEXT)');
      for (var i = 0; i < schema7Ddl.length; i++) {
        db.execute(
            'INSERT INTO migrations VALUES (?, ?)', [i + 1, schema7Ddl[i]]);
      }
      if (bookHashes != null) {
        db.execute('INSERT INTO migrations VALUES (?, ?)',
            [schema7Ddl.length + 1, bookContentHashDdl]);
        db.execute('CREATE TABLE upsert_book (id INTEGER PRIMARY KEY, '
            'title TEXT, contentHash INTEGER NOT NULL)');
        bookHashes.forEach((id, hash) => db.execute(
            'INSERT INTO upsert_book VALUES (?, ?, ?)', [id, 'ספר $id', hash]));
      }
      db.execute(
          'CREATE TABLE upsert_schema_meta (key TEXT PRIMARY KEY, value TEXT)');
      db.execute("INSERT INTO upsert_schema_meta VALUES ('db_version','2'),"
          "('db_schema_version','7')");
      db.execute('CREATE TABLE upsert_line_content '
          '(id INTEGER PRIMARY KEY, content TEXT NOT NULL)');
      db.execute(
          'INSERT INTO upsert_line_content VALUES (10, ?)', [lineWithNotes]);
      db.execute('CREATE TABLE upsert_banner (id INTEGER PRIMARY KEY, '
          'text TEXT NOT NULL)');
      db.execute('CREATE TABLE upsert_book_banner (bookId INTEGER PRIMARY KEY, '
          'bannerId INTEGER NOT NULL)');
      db.execute('CREATE TABLE upsert_book_protection '
          '(bookId INTEGER PRIMARY KEY, level INTEGER NOT NULL)');
      db.execute('CREATE TABLE upsert_line_divine_name (lineId INTEGER, '
          'charStart INTEGER, span INTEGER, '
          'PRIMARY KEY (lineId, charStart))');
      db.execute('CREATE TABLE upsert_line_note (lineId INTEGER, '
          'noteIndex INTEGER, charPos INTEGER, hasMarker INTEGER, body TEXT, '
          'PRIMARY KEY (lineId, noteIndex))');
      db.execute('CREATE TABLE upsert_line_note_divine_name (lineId INTEGER, '
          'noteIndex INTEGER, charStart INTEGER, span INTEGER, '
          'PRIMARY KEY (lineId, noteIndex, charStart))');
      insertRows(db, 'upsert_', rows ?? newRows());
      db.close();
      return path;
    }

    Map<String, String> tableHashes(String dbPath, List<String> order) {
      final db = sqlite3.sqlite3.open(dbPath, mode: sqlite3.OpenMode.readOnly);
      try {
        return _hasher
            .computeReport(db, tableOrder: order, rowOrder: kHashRowOrder)
            .tableHashes;
      } finally {
        db.close();
      }
    }

    List<List<Object?>> rowsOf(String dbPath, String table) {
      final db = sqlite3.sqlite3.open(dbPath, mode: sqlite3.OpenMode.readOnly);
      try {
        final pk = kPatchTablesInFkOrder
            .firstWhere((t) => t.name == table)
            .primaryKey
            .map((c) => '"$c"')
            .join(',');
        return db
            .select('SELECT * FROM "$table" ORDER BY $pk')
            .map((r) => r.values)
            .toList();
      } finally {
        db.close();
      }
    }

    bool hasTable(String dbPath, String table) {
      final db = sqlite3.sqlite3.open(dbPath, mode: sqlite3.OpenMode.readOnly);
      try {
        return db.select(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
            [table]).isNotEmpty;
      } finally {
        db.close();
      }
    }

    DeltaManifest manifest6to7(String base, String expected,
            {bool perTable = false}) =>
        _manifest(
          from: 1,
          to: 2,
          fromSchema: 6,
          toSchema: 7,
          patchFormat: 4,
          fromHash: _hashWithOrder(base, kHashTableOrderSchema6),
          toHash: _hashWithOrder(
              expected, kHashTableOrderSchema7, kHashRowOrderSchema7),
          fromTables:
              perTable ? tableHashes(base, kHashTableOrderSchema6) : null,
          toTables:
              perTable ? tableHashes(expected, kHashTableOrderSchema7) : null,
        );

    test('אימות מלא: migrations יוצרות את שש הטבלאות וה-upserts ממלאים', () {
      final base = buildSchema6Base('s7_full_base');
      final expected = buildExpected7('s7_full_expected');
      final patch = buildPatch6to7('s7_full_patch');
      // אותו DB נותן hash אחר בסדר סכמה 7 — אסור לחשב את ה-from בסדר היעד.
      expect(_hashWithOrder(base, kHashTableOrderSchema7, kHashRowOrderSchema7),
          isNot(_hashWithOrder(base, kHashTableOrderSchema6)));

      final r = _applier.apply(
          dbPath: base,
          patchPath: patch,
          manifest: manifest6to7(base, expected));

      expect(r.migrations, 6);
      expect(
          r.resultHash,
          _hashWithOrder(
              expected, kHashTableOrderSchema7, kHashRowOrderSchema7));
      expect(r.upserts, containsPair('line_content', 1));
      expect(r.upserts, containsPair('banner', 1));
      expect(r.upserts, containsPair('book_banner', 1));
      expect(r.upserts, containsPair('book_protection', 1));
      expect(r.upserts, containsPair('line_divine_name', 1));
      expect(r.upserts, containsPair('line_note', 3));
      expect(r.upserts, containsPair('line_note_divine_name', 2));
      // line_note ממופה לספרים דרך line; טבלאות שמות הקודש והמו"ל אינן תוכן חיפוש.
      expect(r.booksTouched, {1, 2});
      expect(r.hasChangesOutsideBooksTouched, isFalse);
      for (final t in newTables) {
        expect(rowsOf(base, t), rowsOf(expected, t), reason: t);
      }
      expect(tableHashes(base, kHashTableOrderSchema7),
          tableHashes(expected, kHashTableOrderSchema7));
    });

    test('book.contentHash נוספת ב-ADD COLUMN ומגיעה לכל ספר', () {
      // ערכי int64 בקצוות: שלילי, ומעל 2^53.
      const hashes = {1: -3371204337321344343, 2: 9007199254740993};
      final base = buildSchema6Base('s7_bookhash_base');
      final expected = buildDb('s7_bookhash_expected',
          version: 2, schema: 7, rows: newRows(), contentHashes: hashes);
      final patch = buildPatch6to7('s7_bookhash_patch', bookHashes: hashes);

      final r = _applier.apply(
          dbPath: base,
          patchPath: patch,
          manifest: manifest6to7(base, expected, perTable: true),
          enablePartialTableVerification: true);

      expect(r.migrations, 7);
      expect(r.upserts, containsPair('book', 2));
      expect(r.booksTouched, {1, 2});
      expect(r.hasChangesOutsideBooksTouched, isFalse);
      expect(r.verifiedTables, contains('book'));
      expect(rowsOf(base, 'book'), [
        [1, 'ספר 1', -3371204337321344343],
        [2, 'ספר 2', 9007199254740993],
      ]);
      expect(
          _hashWithOrder(base, kHashTableOrderSchema7, kHashRowOrderSchema7),
          _hashWithOrder(
              expected, kHashTableOrderSchema7, kHashRowOrderSchema7));
    });

    test('שינוי contentHash בלבד מסמן רק את הספר שלו', () {
      final base = buildDb('s7_hashonly_base',
          version: 1,
          schema: 7,
          rows: newRows(),
          contentHashes: const {1: 11, 2: 22});
      final expected = buildDb('s7_hashonly_expected',
          version: 2,
          schema: 7,
          rows: newRows(),
          contentHashes: const {1: 11, 2: 5});
      final patch = buildPatchDb(from: 1, to: 2, schemaVersion: 4);
      final pdb = sqlite3.sqlite3.open(patch);
      pdb.execute('CREATE TABLE upsert_book (id INTEGER PRIMARY KEY, '
          'title TEXT, contentHash INTEGER NOT NULL)');
      pdb.execute("INSERT INTO upsert_book VALUES (2, 'ספר 2', 5)");
      pdb.close();

      final r = _applier.apply(
        dbPath: base,
        patchPath: patch,
        manifest: _manifest(
          from: 1,
          to: 2,
          fromSchema: 7,
          toSchema: 7,
          fromHash: _hashWithOrder(
              base, kHashTableOrderSchema7, kHashRowOrderSchema7),
          toHash: _hashWithOrder(
              expected, kHashTableOrderSchema7, kHashRowOrderSchema7),
        ),
      );

      expect(r.booksTouched, {2});
      expect(r.hasChangesOutsideBooksTouched, isFalse);
      expect(rowsOf(base, 'book'), rowsOf(expected, 'book'));
    });

    test('אימות חלקי: from בסדר 6, to בסדר 7, והטבלאות החדשות מאומתות', () {
      final base = buildSchema6Base('s7_partial_base');
      final expected = buildExpected7('s7_partial_expected');
      final patch = buildPatch6to7('s7_partial_patch');
      final manifest = manifest6to7(base, expected, perTable: true);

      final r = _applier.apply(
        dbPath: base,
        patchPath: patch,
        manifest: manifest,
        enablePartialTableVerification: true,
      );

      expect(r.verifiedTables, ['line_content', ...newTables, 'schema_meta']);
      expect(r.deferredTables, [
        for (final t in kHashTableOrderSchema7)
          if (!r.verifiedTables.contains(t)) t,
      ]);
      expect(
        _applier.verifyTableHashes(
          dbPath: base,
          schemaVersion: 7,
          expected: manifest.toTableContentHashes!,
          tables: r.deferredTables,
        ),
        isEmpty,
      );
      expect(_hashWithOrder(base, kHashTableOrderSchema7, kHashRowOrderSchema7),
          r.resultHash);
    });

    test('hash שגוי של line_note מגלגל לאחור גם את ה-migrations', () {
      final base = buildSchema6Base('s7_bad_base');
      final expected = buildExpected7('s7_bad_expected');
      final patch = buildPatch6to7('s7_bad_patch', rows: {
        ...newRows(),
        'line_note': [
          [10, 0, 5, 1, 'גוף אחר'],
          [10, 1, 10, 0, 'הערה בלי סימן'],
          [30, 0, 0, 1, 'בספר השני'],
        ],
      });
      final before = _hashWithOrder(base, kHashTableOrderSchema6);

      expect(
        () => _applier.apply(
          dbPath: base,
          patchPath: patch,
          manifest: manifest6to7(base, expected, perTable: true),
          enablePartialTableVerification: true,
        ),
        throwsA(isA<PatchApplyException>()
            .having((e) => e.hashMismatchStage, 'stage',
                PatchHashMismatchStage.toContentHash)
            .having((e) => e.mismatchedTables, 'tables', ['line_note'])),
      );
      expect(_hashWithOrder(base, kHashTableOrderSchema6), before);
      for (final t in newTables) {
        expect(hasTable(base, t), isFalse, reason: t);
      }
    });

    test('from-hash בסדר סכמה 7 על DB בסכמה 6 נדחה', () {
      final base = buildSchema6Base('s7_wrongorder_base');
      final expected = buildExpected7('s7_wrongorder_expected');
      final patch = buildPatch6to7('s7_wrongorder_patch');
      final m = manifest6to7(base, expected);

      expect(
        () => _applier.apply(
          dbPath: base,
          patchPath: patch,
          manifest: _manifest(
            from: 1,
            to: 2,
            fromSchema: 6,
            toSchema: 7,
            fromHash: _hashWithOrder(
                base, kHashTableOrderSchema7, kHashRowOrderSchema7),
            toHash: m.toContentHash,
          ),
        ),
        throwsA(isA<PatchApplyException>().having((e) => e.hashMismatchStage,
            'stage', PatchHashMismatchStage.fromContentHash)),
      );
    });

    test('מחיקת שורה וספר בסכמה 7 מתגלגלת לכל הטבלאות החדשות', () {
      final base =
          buildDb('s7_cascade_base', version: 1, schema: 7, rows: newRows());
      final expected = buildDb('s7_cascade_expected',
          version: 2,
          schema: 7,
          lines: const [20],
          books: const [1],
          rows: {'banner': bannerTexts, 'book_banner': banners});
      final patch = buildPatchDb(from: 1, to: 2, schemaVersion: 4);
      final pdb = sqlite3.sqlite3.open(patch);
      pdb.execute('CREATE TABLE delete_line (id INTEGER PRIMARY KEY)');
      pdb.execute('INSERT INTO delete_line VALUES (10),(30)');
      pdb.execute('CREATE TABLE delete_book (id INTEGER PRIMARY KEY)');
      pdb.execute('INSERT INTO delete_book VALUES (2)');
      pdb.close();

      // אין delete_* לטבלאות החדשות: ה-CASCADE מוחק אותן, וה-FK נשאר נקי.
      final r = _applier.apply(
        dbPath: base,
        patchPath: patch,
        manifest: _manifest(
          from: 1,
          to: 2,
          fromSchema: 7,
          toSchema: 7,
          fromHash: _hashWithOrder(
              base, kHashTableOrderSchema7, kHashRowOrderSchema7),
          toHash: _hashWithOrder(
              expected, kHashTableOrderSchema7, kHashRowOrderSchema7),
        ),
      );

      expect(r.deletes['line'], 2);
      expect(r.deletes['book'], 1);
      expect(rowsOf(base, 'line_note'), isEmpty);
      expect(rowsOf(base, 'line_note_divine_name'), isEmpty);
      expect(rowsOf(base, 'line_divine_name'), isEmpty);
      expect(rowsOf(base, 'book_protection'), isEmpty);
      expect(rowsOf(base, 'banner'), bannerTexts);
      expect(rowsOf(base, 'book_banner'), banners);
    });

    test('מחיקת הערה מתגלגלת לשמות הקודש שבגופה בלבד', () {
      final base = buildDb('s7_notecascade_base',
          version: 1, schema: 7, rows: newRows());
      final expected =
          buildDb('s7_notecascade_expected', version: 2, schema: 7, rows: {
        ...newRows(),
        'line_note': [notes[1], notes[2]],
        'line_note_divine_name': [noteDivineNames[1]],
      });
      final patch = buildPatchDb(from: 1, to: 2, schemaVersion: 4);
      final pdb = sqlite3.sqlite3.open(patch);
      pdb.execute('CREATE TABLE delete_line_note (lineId INTEGER, '
          'noteIndex INTEGER, PRIMARY KEY (lineId, noteIndex))');
      pdb.execute('INSERT INTO delete_line_note VALUES (10, 0)');
      pdb.close();

      // אין delete_line_note_divine_name: ה-CASCADE מה-FK המורכב מוחק אותה.
      final r = _applier.apply(
        dbPath: base,
        patchPath: patch,
        manifest: _manifest(
          from: 1,
          to: 2,
          fromSchema: 7,
          toSchema: 7,
          fromHash: _hashWithOrder(
              base, kHashTableOrderSchema7, kHashRowOrderSchema7),
          toHash: _hashWithOrder(
              expected, kHashTableOrderSchema7, kHashRowOrderSchema7),
        ),
      );

      expect(r.deletes['line_note'], 1);
      expect(r.booksTouched, {1});
      expect(rowsOf(base, 'line_note'), [notes[1], notes[2]]);
      expect(rowsOf(base, 'line_note_divine_name'), [noteDivineNames[1]]);
      expect(rowsOf(base, 'line_divine_name'), divineNames);
    });

    test('שינוי שמות קודש בגוף הערה לבדו אינו נוגע לספרים ולאינדקס', () {
      final base =
          buildDb('s7_ndn_only_base', version: 1, schema: 7, rows: newRows());
      final changed = [
        [10, 0, 4, 657],
        [30, 0, 0, 565],
      ];
      final expected = buildDb('s7_ndn_only_expected',
          version: 2,
          schema: 7,
          rows: {...newRows(), 'line_note_divine_name': changed});
      final patch = buildPatchDb(from: 1, to: 2, schemaVersion: 4);
      final pdb = sqlite3.sqlite3.open(patch);
      pdb.execute('CREATE TABLE upsert_line_note_divine_name (lineId INTEGER, '
          'noteIndex INTEGER, charStart INTEGER, span INTEGER, '
          'PRIMARY KEY (lineId, noteIndex, charStart))');
      pdb.execute('INSERT INTO upsert_line_note_divine_name VALUES '
          '(30, 0, 0, 565)');
      pdb.close();

      final r = _applier.apply(
        dbPath: base,
        patchPath: patch,
        manifest: _manifest(
          from: 1,
          to: 2,
          fromSchema: 7,
          toSchema: 7,
          fromHash: _hashWithOrder(
              base, kHashTableOrderSchema7, kHashRowOrderSchema7),
          toHash: _hashWithOrder(
              expected, kHashTableOrderSchema7, kHashRowOrderSchema7),
        ),
      );

      expect(r.upserts, containsPair('line_note_divine_name', 1));
      expect(r.booksTouched, isEmpty);
      expect(r.hasChangesOutsideBooksTouched, isFalse);
      expect(rowsOf(base, 'line_note_divine_name'), changed);
    });

    // golden משותף עם SeforimLibrary: אותן שורות (בכל סדר הכנסה) חייבות לתת
    // אותו hex בשני הצדדים — זה ה-hash לכל טבלה שב-toTableContentHashes.
    test('golden: hash לכל אחת מטבלאות סכמה 7, מלאה וריקה', () {
      final path = '${tmp.path}/s7_golden.db';
      final db = sqlite3.sqlite3.open(path);
      db.execute('CREATE TABLE book (id INTEGER PRIMARY KEY)');
      db.execute('INSERT INTO book VALUES (1),(2)');
      db.execute('CREATE TABLE line (id INTEGER PRIMARY KEY)');
      db.execute('INSERT INTO line VALUES (1),(2),(3)');
      for (final ddl in schema7Ddl) {
        db.execute(ddl);
      }
      db.close();
      expect(tableHashes(path, newTables), {
        'banner':
            '0c43cad9ba168dad63f91972f3687622f971e8f75b15db32f829ef74ffd13833',
        'book_banner':
            'a5eaa7ed08b7e7271d2d09eba8b0e2e90fca6c00fd909c2c95a1cea2793bf2a3',
        'book_protection':
            '260da62f074581043b5bf203c9790203a9ea052f9d1e14e27ecc780f66790a81',
        'line_divine_name':
            '239a3a2f98562426e3b5a8830f4f3c8749ef55315b6a9a0c49e3337c81f55007',
        'line_note':
            '1424aefc886962c989c6ba346334c848597e391523ab4a2562b35f4621be946f',
        'line_note_divine_name':
            'c79ab180b41eb063b7754e8000ff73748940002a1617ea31e40d6f74f3cb650c',
      });

      final w = sqlite3.sqlite3.open(path);
      insertRows(w, '', {
        'banner': [
          [
            7,
            'ספר זה באדיבות המו"ל\n'
                '[לאתר המו"ל](https://example.com/wiki/{title})',
          ],
          [3, 'שורה ראשונה\nשורה שנייה'],
        ],
        'book_banner': [
          [2, 7],
          [1, 7],
          [3, 3],
        ],
        'book_protection': [
          [1, 1],
          [2, 2],
        ],
        // (charEnd, kind, source): (24, 3, 4), (4, 1, 1), (6, 7, 3), (17, 5, 2).
        'line_divine_name': [
          [2, 20, 579],
          [1, 0, 529],
          [2, 3, 439],
          [1, 12, 677],
        ],
        // אותן שורות כמו GOLDEN_NOTES ו-GOLDEN_NOTE_NAMES ב-SchemaSevenPatchTest.
        'line_note': [
          [2, 0, 5, 1, 'הערה <i>פנימית</i> א'],
          [1, 1, 12, 0, 'נספח בסוף השורה'],
          [1, 0, 3, 1, 'גוף "ב"\nשורה שנייה'],
          [2, 1, 9, 1, '<b>ב</b> &amp; ג'],
        ],
        // (charEnd, kind, source): (4, 1, 1), (11, 5, 2), (6, 7, 3), (14, 3, 4).
        'line_note_divine_name': [
          [2, 0, 0, 529],
          [1, 1, 6, 677],
          [1, 0, 3, 439],
          [2, 0, 10, 579],
        ],
      });
      w.close();
      expect(tableHashes(path, newTables), {
        'banner':
            'aea9be7ae48f7214bafb8b438c4445c4007d3e1e7b7c0d309ce94eab9be04689',
        'book_banner':
            '5b85390ed44d6cb3cd83b9a0c15a39dd1a66a39244f614699c9537abae98e553',
        'book_protection':
            '015c3c2291e1ebac6c68a6f33c8c01b42af0ce46dc3840d7e0a12ae370ae1319',
        'line_divine_name':
            '5ed480458a0ab23dfaaa765fc98696a9d06300c5951085ebb8666925fce92840',
        'line_note':
            '8c5772a1b7560b4c29abafe619d7e3ba35882aed9d1e933eb8ce1f2c0ea00284',
        'line_note_divine_name':
            '6e85bbf63c7ad1dbcefdc54ff74edca27957d4310bf65e2f2e486a8effb64507',
      });
    });

    test('golden חוצה-ריפו: book.contentHash בקצוות int64', () {
      final path = '${tmp.path}/s7_book_golden.db';
      final db = sqlite3.sqlite3.open(path);
      db.execute('CREATE TABLE book (id INTEGER PRIMARY KEY NOT NULL, '
          'contentHash INTEGER NOT NULL DEFAULT 0)');
      db.execute('INSERT INTO book VALUES (1, -3371204337321344343), (2, 0), '
          '(3, 9223372036854775807), (4, -9223372036854775808)');
      db.close();
      // אותו ערך ב-SchemaSevenPatchTest של SeforimLibrary.
      expect(tableHashes(path, const ['book']), {
        'book':
            'eb5db532be575315bed061263dc4fce8edf21bc4edf27556f8aa689a3c29eb43',
      });
    });
  });

  group('hashTableOrderForSchemaVersion', () {
    test('סכמה-1 → סדר 33 הישן (ללא book_base_text)', () {
      expect(hashTableOrderForSchemaVersion(1), same(kHashTableOrderSchema1));
      expect(kHashTableOrderSchema1.length, 33);
      expect(kHashTableOrderSchema1, isNot(contains('book_base_text')));
    });
    test('סכמה-2 → סדר 34 הקפוא (כולל book_base_text)', () {
      expect(hashTableOrderForSchemaVersion(2), same(kHashTableOrderSchema2));
      expect(kHashTableOrderSchema2.length, 34);
      expect(kHashTableOrderSchema2, contains('book_base_text'));
      expect(kHashTableOrderSchema2, isNot(contains('link_suppressed_side')));
    });
    test('סכמה-3 → סדר 35 הקפוא (כולל link_suppressed_side, ללא line_ref)', () {
      expect(hashTableOrderForSchemaVersion(3), same(kHashTableOrderSchema3));
      expect(kHashTableOrderSchema3.length, 35);
      expect(kHashTableOrderSchema3, contains('link_suppressed_side'));
      expect(kHashTableOrderSchema3, isNot(contains('line_ref')));
      expect(kHashTableOrderSchema3, isNot(contains('line_dh')));
      // מיד אחרי link_coverage — אותו מיקום כמו בצד הקוטליני.
      expect(kHashTableOrderSchema3.indexOf('link_suppressed_side'),
          kHashTableOrderSchema3.indexOf('link_coverage') + 1);
    });
    test('סכמה-4 → סדר 37 הקפוא (כולל line_ref + line_dh)', () {
      expect(hashTableOrderForSchemaVersion(4), same(kHashTableOrderSchema4));
      expect(kHashTableOrderSchema4.length, 37);
      // מיד אחרי line_toc — אותו מיקום כמו בצד הקוטליני.
      expect(kHashTableOrderSchema4.indexOf('line_ref'),
          kHashTableOrderSchema4.indexOf('line_toc') + 1);
      expect(kHashTableOrderSchema4.indexOf('line_dh'),
          kHashTableOrderSchema4.indexOf('line_ref') + 1);
    });
    test('סכמה-5 → אותו סדר טבלאות, עם חוזה העמודות החדש', () {
      expect(hashTableOrderForSchemaVersion(5), same(kHashTableOrderSchema5));
      expect(kHashTableOrderSchema5, same(kHashTableOrderSchema4));
    });
    test('סכמה-6 → סדר 39 הקפוא, line_content ו-zstd_dict אחרי line', () {
      expect(hashTableOrderForSchemaVersion(6), same(kHashTableOrderSchema6));
      expect(kHashTableOrderSchema6.length, 39);
      expect(kHashTableOrderSchema6.indexOf('line_content'),
          kHashTableOrderSchema6.indexOf('line') + 1);
      expect(kHashTableOrderSchema6.indexOf('zstd_dict'),
          kHashTableOrderSchema6.indexOf('line_content') + 1);
      expect(
          [...kHashTableOrderSchema6]
            ..remove('line_content')
            ..remove('zstd_dict'),
          kHashTableOrderSchema5);
    });
    test('סכמה-7 → סדר 45 קפוא, שש הטבלאות לפני schema_meta', () {
      const added = [
        'banner',
        'book_banner',
        'book_protection',
        'line_divine_name',
        'line_note',
        'line_note_divine_name',
      ];
      expect(hashTableOrderForSchemaVersion(7), same(kHashTableOrderSchema7));
      expect(kHashTableOrderSchema7, hasLength(45));
      expect(kHashTableOrderSchema7, [
        ...kHashTableOrderSchema6.take(kHashTableOrderSchema6.length - 1),
        ...added,
        'schema_meta',
      ]);
      final fk = kPatchTablesInFkOrder
          .where((t) => kHashTableOrderSchema7.contains(t.name))
          .map((t) => t.name).toList();
      expect(fk.sublist(fk.length - 7), [...added, 'schema_meta']);
      expect(fk.toSet(), kHashTableOrderSchema7.toSet());
      expect({
        for (final t in kPatchTablesInFkOrder)
          if (added.contains(t.name))
            t.name: '${t.primaryKey.join(',')} ${t.updatable}'
      }, {
        'banner': 'id true',
        'book_banner': 'bookId true',
        'book_protection': 'bookId true',
        'line_divine_name': 'lineId,charStart true',
        'line_note': 'lineId,noteIndex true',
        'line_note_divine_name': 'lineId,noteIndex,charStart true',
      });
    });
    test('גרסת סכמה לא מוכרת → זורק PatchApplyException', () {
      expect(() => hashTableOrderForSchemaVersion(0),
          throwsA(isA<PatchApplyException>()));
      expect(() => hashTableOrderForSchemaVersion(9),
          throwsA(isA<PatchApplyException>()));
    });
  });

  // אימות מול הקבצים האמיתיים — ה-acceptance criteria 1+2.
  group('PatchApplier against real DBs', () {
    final dir =
        Platform.environment['SEFORIM_LIBRARY_RELEASES_DIR'] ?? '/nonexistent';

    String? cloneDb(String src) {
      if (!File(src).existsSync()) return null;
      final dst = '${tmp.path}/seforim.db';
      // cp -c = clonefile על APFS (מיידי, ללא מקום נוסף)
      final r = Process.runSync('cp', ['-c', src, dst]);
      if (r.exitCode != 0) {
        Process.runSync('cp', [src, dst]); // fallback ל-copy רגיל
      }
      return dst;
    }

    // manifest של סכמה-1 (from/to schema=1) → סדר ה-hash הישן (33) →
    // ה-hashes ההיסטוריים תואמים שוב, ודלתאות סכמה-1 נשארות קבילות.
    test('apply v14→v15 (סכמה-1) מצליח ומגיע ל-db_version=15 ול-toContentHash',
        () {
      final dbPath = cloneDb('$dir/v14/seforim.db');
      final patchPath = '$dir/v15/patch-v14-v15.db';
      if (dbPath == null || !File(patchPath).existsSync()) {
        markTestSkipped('קבצי v14/v15 לא זמינים');
        return;
      }
      final manifest = _manifest(
        from: 14,
        to: 15,
        fromSchema: 1,
        toSchema: 1,
        fromHash:
            '153ba2e803e5334e8e0bcaaf681d7853f14085f482ca87e70dcdd9f861f01319',
        toHash:
            '5ed1d2a7b01606c77996ec26fcccaf9d173f346b1c0ec64280b915185fbfc81d',
      );
      final result = _applier.apply(
          dbPath: dbPath, patchPath: patchPath, manifest: manifest);
      expect(result.resultHash, manifest.toContentHash);

      final db = sqlite3.sqlite3.open(dbPath, mode: sqlite3.OpenMode.readOnly);
      final version = db
          .select("SELECT value FROM schema_meta WHERE key='db_version'")
          .first['value'];
      db.close();
      expect(version, '15');
    }, timeout: const Timeout(Duration(minutes: 10)));

    // דרישת הסוקר: verifyFromHash=false גם הוא מגיע ל-toContentHash.
    test('apply v14→v15 (סכמה-1) עם verifyFromHash=false מצליח', () {
      final dbPath = cloneDb('$dir/v14/seforim.db');
      final patchPath = '$dir/v15/patch-v14-v15.db';
      if (dbPath == null || !File(patchPath).existsSync()) {
        markTestSkipped('קבצי v14/v15 לא זמינים');
        return;
      }
      final manifest = _manifest(
        from: 14,
        to: 15,
        fromSchema: 1,
        toSchema: 1,
        fromHash:
            '153ba2e803e5334e8e0bcaaf681d7853f14085f482ca87e70dcdd9f861f01319',
        toHash:
            '5ed1d2a7b01606c77996ec26fcccaf9d173f346b1c0ec64280b915185fbfc81d',
      );
      final result = _applier.apply(
        dbPath: dbPath,
        patchPath: patchPath,
        manifest: manifest,
        verifyFromHash: false,
      );
      expect(result.resultHash, manifest.toContentHash);
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('apply v14→v15r (patch חלופי, סכמה-1) מצליח ומגיע ל-toContentHash',
        () {
      final dbPath = cloneDb('$dir/v14/seforim.db');
      final patchPath = '$dir/v15/patch-v14-v15r.db';
      if (dbPath == null || !File(patchPath).existsSync()) {
        markTestSkipped('קבצי v14/v15r לא זמינים');
        return;
      }
      final manifest = _manifest(
        from: 14,
        to: 15,
        fromSchema: 1,
        toSchema: 1,
        fromHash:
            '153ba2e803e5334e8e0bcaaf681d7853f14085f482ca87e70dcdd9f861f01319',
        toHash:
            '623302b075bceb4dc823131e0e37c2ebba781f1c0215c1dddcc8b1825727ea7f',
      );
      final result = _applier.apply(
          dbPath: dbPath, patchPath: patchPath, manifest: manifest);
      expect(result.resultHash, manifest.toContentHash);
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('patch על גרסה שגויה (v14→v15 על DB v15) נכשל לפני כתיבה', () {
      final dbPath = cloneDb('$dir/v15/seforim.db');
      final patchPath = '$dir/v15/patch-v14-v15.db';
      if (dbPath == null || !File(patchPath).existsSync()) {
        markTestSkipped('קבצים לא זמינים');
        return;
      }
      final manifest = _manifest(
        from: 14,
        to: 15,
        fromHash:
            '153ba2e803e5334e8e0bcaaf681d7853f14085f482ca87e70dcdd9f861f01319',
        toHash:
            '5ed1d2a7b01606c77996ec26fcccaf9d173f346b1c0ec64280b915185fbfc81d',
      );
      // נכשל מיד על version mismatch (local=15, manifest.from=14) — לפני hash יקר
      expect(
        () => _applier.apply(
            dbPath: dbPath, patchPath: patchPath, manifest: manifest),
        throwsA(isA<PatchApplyException>()),
      );
    }, timeout: const Timeout(Duration(minutes: 2)));
  });

  group('החלה במנות (chunking)', () {
    // fixture עם מספיק שורות כדי שמנה קטנה תפצל לכמה statements.
    ({String base, String patch, DeltaManifest manifest}) buildFixture() {
      final base = buildBaseDb(
        version: 1,
        sourceRows: [
          for (var i = 1; i <= 200; i++) [i, 'name$i']
        ],
      );
      final patch = buildPatchDb(
        from: 1,
        to: 2,
        upsertSource: [
          for (var i = 1; i <= 120; i++) [i, 'NAME$i'], // עדכון
          for (var i = 201; i <= 350; i++) [i, 'new$i'], // הוספה
        ],
        deleteSource: [for (var i = 150; i <= 200; i++) i],
      );
      final expected = buildBaseDb(version: 2, sourceRows: [
        for (var i = 1; i <= 120; i++) [i, 'NAME$i'],
        for (var i = 121; i <= 149; i++) [i, 'name$i'],
        for (var i = 201; i <= 350; i++) [i, 'new$i'],
      ]);
      return (
        base: base,
        patch: patch,
        manifest: _manifest(
          from: 1,
          to: 2,
          fromHash: _hashOf(base),
          toHash: _hashOf(expected),
        ),
      );
    }

    test('מנות קטנות ו-statement יחיד מגיעים לאותו hash ולאותן ספירות', () {
      final f = buildFixture();
      final wholeBase = '${tmp.path}/whole_base.db';
      File(f.base).copySync(wholeBase);

      final a = const PatchApplier(applyChunkSize: 7)
          .apply(dbPath: f.base, patchPath: f.patch, manifest: f.manifest);
      final b = const PatchApplier(applyChunkSize: 1000000)
          .apply(dbPath: wholeBase, patchPath: f.patch, manifest: f.manifest);

      expect(_hashOf(f.base), _hashOf(wholeBase));
      expect(_hashOf(f.base), f.manifest.toContentHash);
      expect(a.resultHash, b.resultHash);
      expect(a.upserts, b.upserts);
      expect(a.deletes, b.deletes);
    });

    test('onApplyProgress עולה מ-0 עד rowsTotal של כל שורות ה-patch', () {
      final f = buildFixture();
      final seen = <(int, int)>[];
      const PatchApplier(applyChunkSize: 7).apply(
        dbPath: f.base,
        patchPath: f.patch,
        manifest: f.manifest,
        onApplyProgress: (done, total) => seen.add((done, total)),
      );

      // 270 upsert_source + 1 upsert_schema_meta + 51 delete_source
      const expectedTotal = 322;
      expect(seen.first, (0, expectedTotal));
      expect(seen.last, (expectedTotal, expectedTotal));
      expect(seen.length, greaterThan(10), reason: 'מנות, לא קפיצה אחת');
      for (var i = 1; i < seen.length; i++) {
        expect(seen[i].$1, greaterThanOrEqualTo(seen[i - 1].$1));
        expect(seen[i].$2, expectedTotal);
      }
    });

    test('טבלת patch ללא rowid (WITHOUT ROWID) נופלת ל-statement יחיד', () {
      final base = buildBaseDb(version: 1, sourceRows: [
        [1, 'a'],
        [2, 'b'],
      ]);
      final path = '${tmp.path}/patch_norowid.db';
      final pdb = sqlite3.sqlite3.open(path);
      pdb.execute('CREATE TABLE patch_meta (key TEXT PRIMARY KEY, value TEXT)');
      pdb.execute("INSERT INTO patch_meta VALUES ('schema_version','1'),"
          "('from_version','1'),('to_version','2')");
      pdb.execute(
          'CREATE TABLE migrations (version INTEGER PRIMARY KEY, sql TEXT)');
      pdb.execute('CREATE TABLE upsert_schema_meta '
          '(key TEXT PRIMARY KEY, value TEXT) WITHOUT ROWID');
      pdb.execute("INSERT INTO upsert_schema_meta VALUES ('db_version','2')");
      pdb.execute('CREATE TABLE upsert_source '
          '(id INTEGER PRIMARY KEY, name TEXT) WITHOUT ROWID');
      pdb.execute("INSERT INTO upsert_source VALUES (1,'A'),(3,'C')");
      pdb.close();

      final expected = buildBaseDb(version: 2, sourceRows: [
        [1, 'A'],
        [2, 'b'],
        [3, 'C'],
      ]);
      final manifest = _manifest(
        from: 1,
        to: 2,
        fromHash: _hashOf(base),
        toHash: _hashOf(expected),
      );
      final seen = <(int, int)>[];
      final r = const PatchApplier(applyChunkSize: 1).apply(
        dbPath: base,
        patchPath: path,
        manifest: manifest,
        onApplyProgress: (d, t) => seen.add((d, t)),
      );
      expect(r.resultHash, manifest.toContentHash);
      expect(seen.last, (3, 3));
    });
  });

  group('upsert ללא שינוי', () {
    // source עם NOCASE ועמודה בלי affinity: שני המקרים ש-IS NOT לבדו מחמיץ.
    String buildTypedDb(String name, int version, List<List> rows) {
      final path = '${tmp.path}/$name.db';
      final db = sqlite3.sqlite3.open(path);
      db.execute('CREATE TABLE schema_meta (key TEXT PRIMARY KEY, value TEXT)');
      db.execute("INSERT INTO schema_meta VALUES ('db_version','$version'),"
          "('db_schema_version','2')");
      db.execute('CREATE TABLE source '
          '(id INTEGER PRIMARY KEY, name TEXT COLLATE NOCASE, weight)');
      for (final r in rows) {
        db.execute('INSERT INTO source VALUES (?,?,?)', r);
      }
      // מחוץ לסדר ה-hash — סופר עדכונים שבוצעו בפועל.
      db.execute('CREATE TABLE update_log (id INTEGER)');
      db.execute('CREATE TRIGGER source_upd AFTER UPDATE ON source '
          'BEGIN INSERT INTO update_log VALUES (new.id); END');
      db.close();
      return path;
    }

    test('שורה זהה לא מתעדכנת, ושינוי רישיות או 2→2.0 כן', () {
      final base = buildTypedDb('noop_base', 1, [
        [1, 'abc', 1],
        [2, 'same', 5],
        [3, 'null', null],
        [5, 'w', 2],
      ]);
      final expected = buildTypedDb('noop_expected', 2, [
        [1, 'ABC', 1],
        [2, 'same', 5],
        [3, 'null', null],
        [4, 'new', 1],
        [5, 'w', 2.0],
      ]);
      final patch = '${tmp.path}/noop_patch.db';
      final p = sqlite3.sqlite3.open(patch);
      p.execute('CREATE TABLE patch_meta (key TEXT PRIMARY KEY, value TEXT)');
      p.execute("INSERT INTO patch_meta VALUES ('schema_version','1'),"
          "('from_version','1'),('to_version','2')");
      p.execute(
          'CREATE TABLE migrations (version INTEGER PRIMARY KEY, sql TEXT)');
      p.execute(
          'CREATE TABLE upsert_schema_meta (key TEXT PRIMARY KEY, value TEXT)');
      p.execute("INSERT INTO upsert_schema_meta VALUES ('db_version','2')");
      p.execute('CREATE TABLE upsert_source '
          '(id INTEGER PRIMARY KEY, name TEXT, weight)');
      for (final r in [
        [1, 'ABC', 1],
        [2, 'same', 5],
        [3, 'null', null],
        [4, 'new', 1],
        [5, 'w', 2.0],
      ]) {
        p.execute('INSERT INTO upsert_source VALUES (?,?,?)', r);
      }
      p.close();

      final result = _applier.apply(
        dbPath: base,
        patchPath: patch,
        manifest: _manifest(
          from: 1,
          to: 2,
          fromHash: _hashOf(base),
          toHash: _hashOf(expected),
        ),
      );

      expect(result.resultHash, _hashOf(expected));
      expect(result.upserts['source'], 3, reason: 'שני עדכונים + הוספה');
      final db = sqlite3.sqlite3.open(base, mode: sqlite3.OpenMode.readOnly);
      try {
        final updated = db
            .select('SELECT id FROM update_log ORDER BY id')
            .map((r) => r['id'])
            .toList();
        expect(updated, [1, 5]);
      } finally {
        db.close();
      }
    });
  });

  group('חיבור ה-apply', () {
    test('ה-patch מוצמד לקריאה בלבד גם בנתיב עם רווח, # ו-%', () {
      final base = buildBaseDb(version: 1, sourceRows: [
        [1, 'a'],
      ]);
      final built = buildPatchDb(from: 1, to: 2, upsertSource: [
        [1, 'b'],
      ]);
      final dir = Directory('${tmp.path}/dir #1 %20')..createSync();
      final patch = File(built).renameSync('${dir.path}/p #2.db').path;
      final before = File(patch).readAsBytesSync();
      final expected = buildBaseDb(version: 2, sourceRows: [
        [1, 'b'],
      ]);

      final r = _applier.apply(
        dbPath: base,
        patchPath: patch,
        manifest: _manifest(
          from: 1,
          to: 2,
          fromHash: _hashOf(base),
          toHash: _hashOf(expected),
        ),
      );

      expect(r.resultHash, _hashOf(expected));
      expect(File(patch).readAsBytesSync(), before);
      expect(readOnlyFileUri(patch), endsWith('p %232.db?mode=ro'));
    });

    // הצרכן מציע הורדה מלאה רק על PatchApplyException.
    void expectOpenFailure(String patchPath) {
      final base = buildBaseDb(version: 1, sourceRows: [
        [1, 'a'],
      ]);
      final before = _hashOf(base);
      expect(
        () => _applier.apply(
          dbPath: base,
          patchPath: patchPath,
          manifest: _manifest(from: 1, to: 2, fromHash: before, toHash: 'x'),
        ),
        throwsA(isA<PatchApplyException>()
            .having((e) => e.cause, 'cause', isA<sqlite3.SqliteException>())
            .having((e) => e.message, 'message', contains(patchPath))),
      );
      expect(_hashOf(base), before);
    }

    test('נתיב patch שלא קיים נזרק כ-PatchApplyException ולא נוצר', () {
      final missing = '${tmp.path}/missing.db';
      expectOpenFailure(missing);
      expect(File(missing).existsSync(), isFalse);
    });

    test('קובץ patch שאינו SQLite נזרק כ-PatchApplyException', () {
      final garbage = File('${tmp.path}/garbage.db')
        ..writeAsBytesSync(List.filled(8192, 0x5A));
      expectOpenFailure(garbage.path);
    });

    test('נתיב UNC נשמר כ-file:////host/share', () {
      expect(readOnlyFileUri(r'\\server\share\dir\p.db'),
          'file:////server/share/dir/p.db?mode=ro');
    }, testOn: 'windows');

    test('מחוץ ל-Windows לוכסן הפוך נשאר חלק משם הקובץ', () {
      expect(readOnlyFileUri(r'/data/a\b.db'), 'file:///data/a\\b.db?mode=ro');
    }, testOn: '!windows');

    group('WAL checkpoint', () {
      const deferred = PatchApplier(deferWalCheckpoint: true);

      ({String base, String patch, DeltaManifest manifest}) walFixture(
          List<List> rows) {
        final base = buildBaseDb(version: 1, sourceRows: [
          [1, 'a'],
        ]);
        final expected = buildBaseDb(version: 2, sourceRows: rows);
        final patch = buildPatchDb(from: 1, to: 2, upsertSource: rows);
        final manifest = _manifest(
          from: 1,
          to: 2,
          fromHash: _hashOf(base),
          toHash: _hashOf(expected),
        );
        final setup = sqlite3.sqlite3.open(base);
        try {
          // A fixed page size keeps the large update above 1,000 WAL frames.
          setup.execute('PRAGMA page_size = 4096');
          setup.execute('VACUUM');
          expect(setup.select('PRAGMA journal_mode = WAL').single.values.single,
              'wal');
        } finally {
          setup.close();
        }
        return (base: base, patch: patch, manifest: manifest);
      }

      test('דחייה עם קורא פתוח ומעל סף ה-checkpoint האוטומטי', () {
        final big = 'x' * 60000;
        final f = walFixture([
          for (var i = 1; i <= 80; i++) [i, '$big$i'],
        ]);
        final reader =
            sqlite3.sqlite3.open(f.base, mode: sqlite3.OpenMode.readOnly);
        try {
          int rowCount() =>
              reader.select('SELECT count(*) FROM source').single.values.single
                  as int;
          expect(rowCount(), 1);
          final before = File(f.base).readAsBytesSync();
          final result = deferred.apply(
            dbPath: f.base,
            patchPath: f.patch,
            manifest: f.manifest,
          );
          expect(result.resultHash, f.manifest.toContentHash);
          expect(File(f.base).readAsBytesSync(), before);
          // Each WAL frame has a 24-byte header; the WAL header is 32 bytes.
          expect(File('${f.base}-wal').lengthSync(),
              greaterThanOrEqualTo(32 + 1000 * (24 + 4096)));
          expect(rowCount(), 80);
        } finally {
          reader.close();
        }
        final writer = sqlite3.sqlite3.open(f.base);
        try {
          final checkpoint =
              writer.select('PRAGMA wal_checkpoint(TRUNCATE)').single;
          expect(checkpoint['busy'], 0);
          expect(File('${f.base}-wal').lengthSync(), 0);
          final copy = File(f.base).copySync('${tmp.path}/checkpointed.db');
          expect(_hashOf(copy.path), f.manifest.toContentHash);
        } finally {
          writer.close();
        }
      });

      test('דחייה משאירה את ה-WAL גם כשחיבור ה-apply נסגר אחרון', () {
        final f = walFixture([
          [1, 'b'],
        ]);
        final before = File(f.base).readAsBytesSync();
        deferred.apply(
          dbPath: f.base,
          patchPath: f.patch,
          manifest: f.manifest,
        );
        expect(File(f.base).readAsBytesSync(), before);
        expect(File('${f.base}-wal').lengthSync(), greaterThan(0));
        expect(_hashOf(f.base), f.manifest.toContentHash);
      });

      test('ברירת המחדל שומרת על checkpoint בסגירת החיבור האחרון', () {
        final f = walFixture([
          [1, 'b'],
        ]);
        _applier.apply(dbPath: f.base, patchPath: f.patch, manifest: f.manifest);
        final copy = File(f.base).copySync('${tmp.path}/standalone.db');
        expect(_hashOf(copy.path), f.manifest.toContentHash);
      });
    });

    test('ה-hash רץ עם temp_store=FILE ו-cache_size של שלב ה-hash', () {
      final base = buildBaseDb(version: 1, sourceRows: [
        [1, 'a'],
      ]);
      final patch = buildPatchDb(from: 1, to: 2, upsertSource: [
        [1, 'b'],
      ]);
      final expected = buildBaseDb(version: 2, sourceRows: [
        [1, 'b'],
      ]);
      final probe = _PragmaProbeHasher();
      final r = PatchApplier(
              hasher: probe, cacheSizeKib: 8192, hashCacheSizeKib: 4096)
          .apply(
        dbPath: base,
        patchPath: patch,
        manifest: _manifest(
          from: 1,
          to: 2,
          fromHash: _hashOf(base),
          toHash: _hashOf(expected),
        ),
      );
      expect(r.resultHash, _hashOf(expected));
      // 1 = FILE; cache_size שלילי = KiB.
      expect(probe.seen, everyElement((tempStore: 1, cacheSize: -4096)));
      expect(probe.seen, hasLength(2), reason: 'from ו-to');
    });
  });

  group('סטטיסטיקות מתכנן (stat1_snapshot)', () {
    String buildIndexedDb(String name, int version, {bool withStats = false}) {
      final path = buildBaseDb(version: version, sourceRows: [
        for (var i = 1; i <= 20; i++) [i, 'n${i % 3}']
      ]);
      final target = '${tmp.path}/$name.db';
      File(path).renameSync(target);
      final db = sqlite3.sqlite3.open(target);
      db.execute('CREATE INDEX idx_source_name ON source(name)');
      if (withStats) {
        db.execute('ANALYZE');
        db.execute("UPDATE sqlite_stat1 SET stat = '999 1'");
      }
      db.close();
      return target;
    }

    String buildStatPatch(String name, {List<List>? stats}) {
      final path = buildPatchDb(from: 1, to: 2, upsertSource: [
        [1, 'x'],
      ]);
      final target = '${tmp.path}/$name.db';
      File(path).renameSync(target);
      if (stats != null) {
        final db = sqlite3.sqlite3.open(target);
        db.execute('CREATE TABLE $kPatchStat1SnapshotTable '
            '(tbl TEXT NOT NULL, idx TEXT, stat TEXT NOT NULL)');
        for (final s in stats) {
          db.execute('INSERT INTO $kPatchStat1SnapshotTable VALUES (?,?,?)', s);
        }
        db.close();
      }
      return target;
    }

    List<List<Object?>> statsOf(String dbPath) {
      final db = sqlite3.sqlite3.open(dbPath, mode: sqlite3.OpenMode.readOnly);
      try {
        final exists = db.select("SELECT 1 FROM sqlite_master "
            "WHERE name = 'sqlite_stat1'");
        if (exists.isEmpty) return const [];
        return db
            .select('SELECT tbl, idx, stat FROM sqlite_stat1 ORDER BY tbl, idx')
            .map((r) => r.values)
            .toList();
      } finally {
        db.close();
      }
    }

    const snapshot = [
      ['source', 'idx_source_name', '20 7'],
      ['schema_meta', 'sqlite_autoindex_schema_meta_1', '2 1'],
    ];

    DeltaManifest manifestFor(String base, String expected) => _manifest(
          from: 1,
          to: 2,
          fromHash: _hashOf(base),
          toHash: _hashOf(expected),
        );

    String expectedDb() {
      final e = buildIndexedDb('stat_expected', 2);
      final db = sqlite3.sqlite3.open(e);
      db.execute("UPDATE source SET name = 'x' WHERE id = 1");
      db.close();
      return e;
    }

    test('DB בלי sqlite_stat1 מקבל את ה-snapshot, וה-hash לא משתנה', () {
      final base = buildIndexedDb('stat_base', 1);
      final expected = expectedDb();
      final patch = buildStatPatch('stat_patch', stats: snapshot);

      final r = _applier.apply(
          dbPath: base,
          patchPath: patch,
          manifest: manifestFor(base, expected));

      expect(r.resultHash, _hashOf(expected));
      expect(statsOf(base), [
        ['schema_meta', 'sqlite_autoindex_schema_meta_1', '2 1'],
        ['source', 'idx_source_name', '20 7'],
      ]);
    });

    test('snapshot מחליף סטטיסטיקות קיימות', () {
      final base = buildIndexedDb('stat_base_old', 1, withStats: true);
      final expected = expectedDb();
      final patch = buildStatPatch('stat_patch2', stats: [snapshot.first]);

      _applier.apply(
          dbPath: base,
          patchPath: patch,
          manifest: manifestFor(base, expected));

      expect(statsOf(base), [
        ['source', 'idx_source_name', '20 7'],
      ]);
    });

    test('patch בלי snapshot משאיר את הסטטיסטיקות הקיימות', () {
      final base = buildIndexedDb('stat_base_keep', 1, withStats: true);
      final before = statsOf(base);
      final expected = expectedDb();
      final patch = buildStatPatch('stat_patch3');

      _applier.apply(
          dbPath: base,
          patchPath: patch,
          manifest: manifestFor(base, expected));

      expect(before, isNotEmpty);
      expect(statsOf(base), before);
    });

    test('כשל toContentHash מגלגל לאחור גם את הסטטיסטיקות', () {
      final base = buildIndexedDb('stat_base_rb', 1, withStats: true);
      final before = statsOf(base);
      final patch = buildStatPatch('stat_patch4', stats: snapshot);

      expect(
        () => _applier.apply(
          dbPath: base,
          patchPath: patch,
          manifest: _manifest(
              from: 1, to: 2, fromHash: _hashOf(base), toHash: 'wrong'),
        ),
        throwsA(isA<PatchApplyException>()),
      );
      expect(statsOf(base), before);
    });
  });
}

/// רושם את הגדרות החיבור בכל חישוב hash, ומאציל לחישוב האמיתי.
class _PragmaProbeHasher extends LogicalContentHasher {
  final seen = <({int tempStore, int cacheSize})>[];

  void _record(api.Database db) => seen.add((
        tempStore: db.select('PRAGMA temp_store').first.values.first as int,
        cacheSize: db.select('PRAGMA cache_size').first.values.first as int,
      ));

  @override
  String compute(api.Database db,
      {required List<String> tableOrder,
      required Map<String, List<String>>? rowOrder,
      void Function(int bytesHashed)? onProgress}) {
    _record(db);
    return super.compute(db,
        tableOrder: tableOrder, rowOrder: rowOrder, onProgress: onProgress);
  }
}
