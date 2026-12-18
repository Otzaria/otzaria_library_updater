import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:seforim_library_updater/seforim_library_updater.dart';
import 'package:seforim_library_updater/src/models/patch_table_spec.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

/// ה-DDL של טבלאות צורת הדף, כפי שהספרייה יוצרת אותן בסכמה 8.
List<String> _ddl(String path) => [
  for (final table
      in (jsonDecode(File(path).readAsStringSync())
              as Map<String, dynamic>)['tables']
          as List)
    (table as Map<String, dynamic>)['ddl'] as String,
];

Database _open() {
  final db = sqlite3.openInMemory();
  db.execute('CREATE TABLE book (id INTEGER PRIMARY KEY, title TEXT)');
  _ddl('fixed-page-schema.json').forEach(db.execute);
  return db;
}

void main() {
  group('צורת הדף: פורמט 1 ופורמט 2', () {
    test('formatVersion מקבל 1 ו-2 בלבד', () {
      final db = _open();
      addTearDown(db.close);
      for (final version in [1, 2]) {
        db.execute(
          "INSERT INTO fixed_page_edition VALUES (?,'t',?,'{}','i',NULL)",
          ['e$version', version],
        );
      }
      expect(
        () => db.execute(
          "INSERT INTO fixed_page_edition VALUES ('e3','t',3,'{}','i',NULL)",
        ),
        throwsA(isA<SqliteException>()),
      );
    });

    test('payload מוצהר BLOB ושומר טקסט (פורמט 1) ומסגרת (פורמט 2)', () {
      final db = _open();
      addTearDown(db.close);
      final columns = {
        for (final row in db.select('PRAGMA table_info(fixed_page_page)'))
          row['name'] as String: row['type'] as String,
      };
      expect(columns['payload'], 'BLOB');
      db.execute(
        "INSERT INTO fixed_page_edition VALUES ('e','t',2,'{}','i','i')",
      );
      final frame = Uint8List.fromList([0x28, 0xB5, 0x2F, 0xFD, 0x00, 0xFF]);
      db.execute(
        "INSERT INTO fixed_page_page VALUES ('e','v','א',0,'[]','h',?)",
        [frame],
      );
      db.execute(
        "INSERT INTO fixed_page_page VALUES ('e','v','ב',1,'[]','h','{}')",
      );
      expect(
        db
            .select(
              'SELECT typeof(payload) t FROM fixed_page_page ORDER BY ordinal',
            )
            .map((r) => r['t']),
        ['blob', 'text'],
      );
    });

    // אותם בתים כ-BLOB וכ-TEXT הם ערכים שונים בחתימה הלוגית.
    test('החתימה הלוגית מבחינה בין מסגרת לטקסט באותם בתים', () {
      String hashOf(Object payload) {
        final db = _open();
        addTearDown(db.close);
        db.execute(
          "INSERT INTO fixed_page_edition VALUES ('e','t',2,'{}','i','i')",
        );
        db.execute(
          "INSERT INTO fixed_page_page VALUES ('e','v','א',0,'[]','h',?)",
          [payload],
        );
        return const LogicalContentHasher().compute(
          db,
          tableOrder: const ['fixed_page_page'],
          rowOrder: null,
        );
      }

      expect(
        hashOf(Uint8List.fromList(utf8.encode('{}'))),
        isNot(hashOf('{}')),
      );
    });

    test('ה-fixture של החתימה בונה את אותו DDL', () {
      final fixture =
          jsonDecode(
                File(
                  'test/logical_hash_contract_schema_8.json',
                ).readAsStringSync(),
              )
              as Map<String, dynamic>;
      final setup = (fixture['setupSql'] as List).cast<String>();
      for (final ddl in _ddl('fixed-page-schema.json')) {
        expect(setup, contains(ddl));
      }
    });

    test('ה-DDL זהה לזה של Otzaria/SeforimLibrary', () {
      final repo = Platform.environment['SEFORIM_LIBRARY_REPO'];
      if (repo == null || repo.isEmpty) {
        markTestSkipped('הגדר SEFORIM_LIBRARY_REPO להשוואה מול צד ה-Kotlin');
        return;
      }
      final remote = '$repo/fixed-page-schema.json';
      if (!File(remote).existsSync()) {
        markTestSkipped('fixed-page-schema.json לא נמצא ב-$repo');
        return;
      }
      expect(_ddl('fixed-page-schema.json'), _ddl(remote));
    });
  });
  group('צורת הדף: סדר עמודות ו-fixed_page_source_book', () {
    test(
      'coverageJson לפני payload ו-payload אחרון, וטבלת ספרי המקור WITHOUT ROWID',
      () {
        final db = _open();
        addTearDown(db.close);
        final columns = [
          for (final row in db.select('PRAGMA table_info(fixed_page_page)'))
            row['name'] as String,
        ];
        expect(
          columns.indexOf('coverageJson'),
          lessThan(columns.indexOf('payload')),
        );
        // ה-BLOB אחרון: קריאת שאר העמודות לא עוברת בדפי ה-overflow שלו.
        expect(columns.last, 'payload');
        final sql =
            db
                    .select(
                      "SELECT sql FROM sqlite_master WHERE name='fixed_page_source_book'",
                    )
                    .single['sql']
                as String;
        expect(sql, endsWith('WITHOUT ROWID'));
      },
    );

    // סכמה 8 → 8: עמודים מוחלפים, ספרי מקור נוספים ונמחקים, בלי אינדוקס מחדש.
    test('patch של צורת הדף בלבד מוחל ואינו מסמן אינדוקס מחדש', () {
      final tmp = Directory.systemTemp.createTempSync('fixed_page_apply');
      addTearDown(() => tmp.deleteSync(recursive: true));
      String hashOf(String path) {
        final db = sqlite3.open(path, mode: OpenMode.readOnly);
        try {
          return const LogicalContentHasher().compute(
            db,
            tableOrder: kHashTableOrderSchema8,
            rowOrder: kHashRowOrderSchema8,
          );
        } finally {
          db.close();
        }
      }

      String build(String name, int version, List<String> rows) {
        final path = '${tmp.path}/$name.db';
        final db = sqlite3.open(path);
        db.execute(
          'CREATE TABLE schema_meta (key TEXT PRIMARY KEY, value TEXT)',
        );
        db.execute(
          "INSERT INTO schema_meta VALUES ('db_version','$version'),"
          "('db_schema_version','8')",
        );
        db.execute('CREATE TABLE book (id INTEGER PRIMARY KEY, title TEXT)');
        db.execute("INSERT INTO book VALUES (1,'א'),(2,'ב'),(3,'ג')");
        _ddl('fixed-page-schema.json').forEach(db.execute);
        db.execute(
          "INSERT INTO fixed_page_edition VALUES ('e','t',2,'{}','i','i')",
        );
        rows.forEach(db.execute);
        db.close();
        return path;
      }

      final base = build('base', 1, [
        "INSERT INTO fixed_page_source_book VALUES ('e',1),('e',2)",
        "INSERT INTO fixed_page_page VALUES ('e','v','א',0,'[]','h1',X'01')",
      ]);
      final expected = build('expected', 2, [
        "INSERT INTO fixed_page_source_book VALUES ('e',1),('e',3)",
        "INSERT INTO fixed_page_page VALUES ('e','v','א',0,'[1]','h2',X'0102')",
      ]);

      final patch = '${tmp.path}/patch.db';
      final pdb = sqlite3.open(patch);
      pdb.execute('CREATE TABLE patch_meta (key TEXT PRIMARY KEY, value TEXT)');
      pdb.execute(
        "INSERT INTO patch_meta VALUES ('schema_version','4'),"
        "('from_version','1'),('to_version','2')",
      );
      pdb.execute(
        'CREATE TABLE migrations (version INTEGER PRIMARY KEY, sql TEXT)',
      );
      pdb.execute(
        'CREATE TABLE upsert_schema_meta (key TEXT PRIMARY KEY, value TEXT)',
      );
      pdb.execute("INSERT INTO upsert_schema_meta VALUES ('db_version','2')");
      pdb.execute(
        'CREATE TABLE upsert_fixed_page_source_book (editionId TEXT, '
        'bookId INTEGER, PRIMARY KEY(editionId,bookId))',
      );
      pdb.execute("INSERT INTO upsert_fixed_page_source_book VALUES ('e',3)");
      pdb.execute(
        'CREATE TABLE delete_fixed_page_source_book (editionId TEXT, '
        'bookId INTEGER, PRIMARY KEY(editionId,bookId))',
      );
      pdb.execute("INSERT INTO delete_fixed_page_source_book VALUES ('e',2)");
      pdb.execute(
        'CREATE TABLE upsert_fixed_page_page (editionId TEXT, volume TEXT, '
        'page TEXT, ordinal INTEGER, coverageJson TEXT, payloadSha256 TEXT, '
        'payload BLOB, PRIMARY KEY(editionId,volume,page))',
      );
      pdb.execute(
        "INSERT INTO upsert_fixed_page_page VALUES "
        "('e','v','א',0,'[1]','h2',X'0102')",
      );
      pdb.close();

      final result = const PatchApplier().apply(
        dbPath: base,
        patchPath: patch,
        manifest: DeltaManifest(
          fromVersion: 1,
          toVersion: 2,
          fromSchemaVersion: 8,
          toSchemaVersion: 8,
          patchFormatVersion: 4,
          fromContentHash: hashOf(base),
          toContentHash: hashOf(expected),
          patchFiles: const [],
        ),
      );
      expect(result.resultHash, hashOf(expected));
      expect(result.upserts['fixed_page_source_book'], 1);
      expect(result.deletes['fixed_page_source_book'], 1);
      expect(result.upserts['fixed_page_page'], 1);
      expect(result.booksTouched, isEmpty);
      expect(result.hasChangesOutsideBooksTouched, isFalse);
    });
  });
}
