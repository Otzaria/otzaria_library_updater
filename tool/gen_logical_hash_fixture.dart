// מחולל את test/logical_hash_contract.json (סכמה 6, קפוא) ואת
// test/logical_hash_contract_schema_7.json — ה-oracle המשותף ל-Dart ול-Kotlin
// עבור hash-לפי-טבלה. הריצו מחדש רק כששינוי בחוזה ה-hash מכוון.
import 'dart:convert';
import 'dart:io';

import 'package:seforim_library_updater/src/services/patch_applier.dart';
import 'package:seforim_library_updater/src/services/logical_content_hasher.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite3;

const setupSql = <String>[
  'CREATE TABLE schema_meta (key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL)',
  "INSERT INTO schema_meta VALUES ('db_version','7'),('db_schema_version','6')",
  'CREATE TABLE source (id INTEGER PRIMARY KEY, name TEXT)',
  "INSERT INTO source VALUES (2,'ספריא'),(1,'אוצריא')",
  'CREATE TABLE book (id INTEGER PRIMARY KEY, title TEXT NOT NULL, sourceId INTEGER, order_idx REAL, notes TEXT)',
  "INSERT INTO book VALUES (10,'בְּרֵאשִׁית',1,1.5,NULL),(3,'﻿שמות',2,2.0,''),(7,'ויקרא — פירוש \"רש\"\"י\"',1,-3.25,'multi\nline\ttext')",
  'CREATE TABLE line (id INTEGER PRIMARY KEY, bookId INTEGER NOT NULL, lineIndex INTEGER NOT NULL, heRef TEXT, charCount INTEGER NOT NULL DEFAULT 0)',
  "INSERT INTO line VALUES (1,10,0,'בראשית א:א',9),(2,10,1,NULL,5),(3,3,0,'שמות א:א',9),(9007199254740993,7,0,NULL,6)",
  'CREATE TABLE line_content (id INTEGER PRIMARY KEY, content TEXT NOT NULL)',
  "INSERT INTO line_content VALUES (9007199254740993,'big id'),(3,'ואלה שמות'),(1,'<b>בראשית</b> ברא'),(2,'אלקים')",
  'CREATE TABLE version_line (versionId INTEGER NOT NULL, lineId INTEGER NOT NULL, content TEXT, charCount INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (versionId, lineId))',
  "INSERT INTO version_line VALUES (1,2,NULL,5),(1,1,'בראשית ברא',9)",
  'CREATE TABLE book_author (bookId INTEGER NOT NULL, authorId INTEGER NOT NULL, PRIMARY KEY (bookId, authorId))',
  'INSERT INTO book_author VALUES (10,2),(3,1),(10,1)',
  'CREATE TABLE link (id INTEGER PRIMARY KEY, sourceLineId INTEGER, targetLineId INTEGER, payload BLOB)',
  "INSERT INTO link VALUES (1,1,3,X'00FF1F02'),(2,2,NULL,X''),(3,3,1,NULL)",
  'CREATE TABLE generation (id INTEGER PRIMARY KEY, name TEXT)',
];

/// סכמה 7: אותן טבלאות בסכמה 7, ועוד טבלאות שבהן סדר המפתח הראשי שונה מסדר
/// כל העמודות לפי האלף-בית — השורות מוכנסות שלא לפי אף אחד מהם.
final setupSqlSchema7 = <String>[
  for (final sql in setupSql)
    sql.replaceFirst("('db_schema_version','6')", "('db_schema_version','7')"),
  'CREATE TABLE line_dh (bookId INTEGER NOT NULL, dhText TEXT NOT NULL, lineIndex INTEGER NOT NULL, dhDisplay TEXT NOT NULL, PRIMARY KEY (bookId, dhText, lineIndex)) WITHOUT ROWID',
  "INSERT INTO line_dh VALUES (10,'בראשית',1,'א'),(10,'אלה',0,'ב'),(3,'ואלה',0,'ג')",
  'CREATE TABLE link_anchor (linkId INTEGER NOT NULL, side INTEGER NOT NULL DEFAULT 0, charStart INTEGER NOT NULL, charEnd INTEGER, label TEXT, PRIMARY KEY (linkId, side, charStart))',
  "INSERT INTO link_anchor VALUES (2,0,4,5,NULL),(1,1,0,9,'ב'),(1,0,7,1,'א')",
  // הטבלאות של סכמה 7 ב-DDL של SCHEMA_7_TABLE_DDL (PatchTables.kt), בדיוק.
  'CREATE TABLE IF NOT EXISTS banner (id INTEGER PRIMARY KEY NOT NULL, text TEXT NOT NULL)',
  "INSERT INTO banner VALUES (2,'שורה\nשנייה'),(1,'באדיבות')",
  'CREATE TABLE IF NOT EXISTS book_banner (bookId INTEGER PRIMARY KEY NOT NULL REFERENCES book(id) ON DELETE CASCADE, bannerId INTEGER NOT NULL REFERENCES banner(id))',
  'INSERT INTO book_banner VALUES (10,1),(3,2)',
  'CREATE TABLE IF NOT EXISTS book_protection (bookId INTEGER PRIMARY KEY NOT NULL REFERENCES book(id) ON DELETE CASCADE, level INTEGER NOT NULL CHECK (level >= 1))',
  'INSERT INTO book_protection VALUES (10,2),(3,1)',
  'CREATE TABLE IF NOT EXISTS line_divine_name (lineId INTEGER NOT NULL REFERENCES line(id) ON DELETE CASCADE, charStart INTEGER NOT NULL, span INTEGER NOT NULL, PRIMARY KEY (lineId, charStart)) WITHOUT ROWID',
  'INSERT INTO line_divine_name VALUES (2,20,579),(1,0,529),(2,3,439),(1,12,677)',
  'CREATE TABLE IF NOT EXISTS line_note (lineId INTEGER NOT NULL REFERENCES line(id) ON DELETE CASCADE, noteIndex INTEGER NOT NULL, charPos INTEGER NOT NULL, hasMarker INTEGER NOT NULL, body TEXT NOT NULL, PRIMARY KEY (lineId, noteIndex)) WITHOUT ROWID',
  "INSERT INTO line_note VALUES (2,0,5,1,'הערה <i>פנימית</i> א'),(1,1,12,0,'נספח בסוף השורה'),(1,0,3,1,'גוף \"ב\"\nשורה שנייה'),(2,1,9,1,'<b>ב</b> &amp; ג')",
  'CREATE TABLE IF NOT EXISTS line_note_divine_name (lineId INTEGER NOT NULL, noteIndex INTEGER NOT NULL, charStart INTEGER NOT NULL, span INTEGER NOT NULL, PRIMARY KEY (lineId, noteIndex, charStart), FOREIGN KEY (lineId, noteIndex) REFERENCES line_note(lineId, noteIndex) ON DELETE CASCADE) WITHOUT ROWID',
  'INSERT INTO line_note_divine_name VALUES (2,0,0,529),(1,1,6,677),(1,0,3,439),(2,0,10,579)',
];

final setupSqlSchema8 = <String>[
  for (final sql in setupSqlSchema7)
    sql.replaceFirst("('db_schema_version','7')", "('db_schema_version','8')"),
  // ה-DDL של fixed-page-schema.json, בדיוק; טבלאות הגופנים מחוץ ל-hash.
  "CREATE TABLE IF NOT EXISTS fixed_page_edition (id TEXT NOT NULL PRIMARY KEY, title TEXT NOT NULL, formatVersion INTEGER NOT NULL CHECK(formatVersion IN (1,2)), recipeJson TEXT NOT NULL, inputHash TEXT NOT NULL, builtInputHash TEXT)",
  "CREATE TABLE IF NOT EXISTS fixed_page_dependency (editionId TEXT NOT NULL REFERENCES fixed_page_edition(id) ON DELETE CASCADE, bookId INTEGER NOT NULL REFERENCES book(id) ON DELETE CASCADE, contentHash TEXT NOT NULL, PRIMARY KEY(editionId,bookId))",
  "CREATE TABLE IF NOT EXISTS fixed_page_source_book (editionId TEXT NOT NULL REFERENCES fixed_page_edition(id) ON DELETE CASCADE, bookId INTEGER NOT NULL REFERENCES book(id) ON DELETE CASCADE, PRIMARY KEY(editionId,bookId)) WITHOUT ROWID",
  "CREATE TABLE IF NOT EXISTS fixed_page_page (editionId TEXT NOT NULL REFERENCES fixed_page_edition(id) ON DELETE CASCADE, volume TEXT NOT NULL, page TEXT NOT NULL, ordinal INTEGER NOT NULL CHECK(ordinal>=0), coverageJson TEXT NOT NULL, payloadSha256 TEXT NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(editionId,volume,page))",
  "CREATE TABLE IF NOT EXISTS fixed_page_font (editionId TEXT NOT NULL, name TEXT NOT NULL, sha256 TEXT NOT NULL CHECK(length(sha256)=64), boldName TEXT CHECK(boldName IS NULL OR boldName<>name), PRIMARY KEY(editionId,name))",
  "CREATE TABLE IF NOT EXISTS fixed_page_font_data (sha256 TEXT NOT NULL PRIMARY KEY CHECK(length(sha256)=64), data BLOB NOT NULL)",
  "INSERT INTO fixed_page_edition VALUES ('rambam','רמב״ם',1,'{\"books\":[10]}','input-a','input-a')",
  "INSERT INTO fixed_page_dependency VALUES ('rambam',10,'1234')",
  "INSERT INTO fixed_page_page VALUES ('rambam','תשובה','א',0,'[]','hash-a','payload-a')",
  "INSERT INTO fixed_page_page VALUES ('rambam','תשובה','ב',1,'[]','hash-b','payload-b')",
  // פורמט 2: עמוד כמסגרת zstd (BLOB) ורשימת מקורות לעמוד.
  "INSERT INTO fixed_page_edition VALUES ('bavli','בבלי',2,'{\"books\":[3]}','input-b','input-b')",
  "INSERT INTO fixed_page_dependency VALUES ('bavli',3,'5678')",
  // מוכנסות שלא לפי ה-PK; ספר מקור שאינו תלות של המהדורה.
  "INSERT INTO fixed_page_source_book VALUES ('rambam',10),('bavli',7),('bavli',3)",
  "INSERT INTO fixed_page_page VALUES ('bavli','ברכות','ב.',0,'[{\"bookId\":3,\"title\":\"שמות\",\"firstLine\":0,\"lastLine\":0,\"contentSha256\":\"sha-c\"}]','hash-c',X'28B52FFD00FF1F02')",
  "INSERT INTO fixed_page_font_data VALUES ('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',X'00')",
];

void main() {
  _write('test/logical_hash_contract.json', 6, setupSql);
  _write('test/logical_hash_contract_schema_7.json', 7, setupSqlSchema7);
  _write('test/logical_hash_contract_schema_8.json', 8, setupSqlSchema8);
}

void _write(String path, int schemaVersion, List<String> setupSql) {
  final db = sqlite3.sqlite3.openInMemory();
  for (final sql in setupSql) {
    db.execute(sql);
  }
  final tableOrder = hashTableOrderForSchemaVersion(schemaVersion);
  final rowOrder = hashRowOrderForSchemaVersion(schemaVersion);
  const hasher = LogicalContentHasher();
  final tableHashes = <String, String>{
    for (final t in tableOrder)
      t: hasher.compute(db, tableOrder: [t], rowOrder: rowOrder),
  };
  final whole = hasher.compute(db, tableOrder: tableOrder, rowOrder: rowOrder);
  final fixture = {
    'contractVersion': 1,
    'description':
        'Shared oracle for the per-table logical content hash. tableHashes[t] = '
            'sha256 of exactly the bytes the whole-DB hasher emits for table t '
            '(" table:<t> " prefix, then cols + rows when the table exists). '
            'wholeHash = sha256 of the concatenation of those per-table streams '
            'in hashTableOrder. Generated by tool/gen_logical_hash_fixture.dart '
            '(Dart hasher, byte-verified against the real v14/v15 chain).'
            '${rowOrder == null ? '' : ' Rows of each table are streamed in its '
                'hashRowOrder (the primary key the patch-table contract declares).'}',
    'schemaVersion': schemaVersion,
    'hashTableOrder': tableOrder,
    // סכמה 6 קפואה בלי השדה: אין בה סדר שורות מוצהר.
    if (rowOrder != null)
      'hashRowOrder': {for (final t in tableOrder) t: rowOrder[t]},
    'setupSql': setupSql,
    'wholeHash': whole,
    'tableHashes': tableHashes,
  };
  final json = const JsonEncoder.withIndent('  ').convert(fixture);
  File(path).writeAsStringSync('$json\n');
  db.close();
  stdout.writeln('$path whole=$whole tables=${tableHashes.length}');
}
