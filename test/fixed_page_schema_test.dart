import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:seforim_library_updater/src/services/logical_content_hasher.dart';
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
        "INSERT INTO fixed_page_page VALUES ('e','v','א',0,?,'h','[]')",
        [frame],
      );
      db.execute(
        "INSERT INTO fixed_page_page VALUES ('e','v','ב',1,'{}','h','[]')",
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
          "INSERT INTO fixed_page_page VALUES ('e','v','א',0,?,'h','[]')",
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
}
