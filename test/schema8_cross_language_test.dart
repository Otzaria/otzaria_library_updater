import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:seforim_library_updater/seforim_library_updater.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

DeltaManifest _manifest(Map<String, dynamic> metadata) => DeltaManifest(
  fromVersion: metadata['fromVersion'] as int,
  toVersion: metadata['toVersion'] as int,
  fromSchemaVersion: metadata['fromSchemaVersion'] as int,
  toSchemaVersion: metadata['toSchemaVersion'] as int,
  fromContentHash: metadata['fromContentHash'] as String,
  toContentHash: metadata['toContentHash'] as String,
  patchFormatVersion: 4,
  patchFiles: const [],
);

void _expectFontSnapshots(Database db, String target) {
  final expected = sqlite3.open(target, mode: OpenMode.readOnly);
  try {
    for (final table in ['fixed_page_font', 'fixed_page_font_data']) {
      expect(
        db
            .select('SELECT * FROM $table ORDER BY 1')
            .map((r) => r.values.toList()),
        expected
            .select('SELECT * FROM $table ORDER BY 1')
            .map((r) => r.values.toList()),
      );
    }
  } finally {
    expected.close();
  }
}

void main() {
  for (final name in ['6to8', '7to8', '8to8']) {
    test('Kotlin producer to Dart applier: $name', () {
      final directory = Platform.environment['SCHEMA8_CROSS_OUTPUT'];
      if (directory == null) {
        markTestSkipped(
          'Run SchemaEightPatchTest with SCHEMA8_CROSS_OUTPUT first',
        );
        return;
      }
      final metadata =
          jsonDecode(File('$directory/$name.json').readAsStringSync())
              as Map<String, dynamic>;
      final manifest = _manifest(metadata);
      final temporary = Directory.systemTemp.createTempSync('schema8-cross');
      addTearDown(() => temporary.deleteSync(recursive: true));
      final source = 'v${metadata['fromSchemaVersion']}.db';
      final path = '${temporary.path}/seforim.db';
      File('$directory/$source').copySync(path);
      final result = const PatchApplier().apply(
        dbPath: path,
        patchPath: '$directory/$name.patch.db',
        manifest: manifest,
      );
      expect(result.resultHash, manifest.toContentHash);
      final db = sqlite3.open(path, mode: OpenMode.readOnly);
      addTearDown(db.close);
      _expectFontSnapshots(
        db,
        '$directory/${name == '8to8' ? 'v8b' : 'v8'}.db',
      );
      expect(db.select('SELECT * FROM fixed_page_edition'), hasLength(2));
      expect(db.select('SELECT * FROM fixed_page_dependency'), hasLength(2));
      expect(db.select('SELECT * FROM fixed_page_page'), hasLength(3));
      final pageColumns = [
        for (final row in db.select('PRAGMA table_info(fixed_page_page)'))
          row['name'] as String,
      ];
      expect(
        pageColumns.indexOf('coverageJson'),
        lessThan(pageColumns.indexOf('payload')),
      );
      // ה-BLOB אחרון: קריאת שאר העמודות לא עוברת בדפי ה-overflow שלו.
      expect(pageColumns.last, 'payload');
      expect(
        db.select(
          "SELECT 1 FROM sqlite_master WHERE name='fixed_page_source_book'",
        ),
        hasLength(1),
      );
      if (name == '8to8') {
        expect(
          db
              .select('SELECT builtInputHash FROM fixed_page_edition')
              .map((row) => row['builtInputHash']),
          everyElement(isNull),
        );
        // פורמט 2: העמוד שהוחלף נשמר כמסגרת zstd (BLOB), לא כטקסט.
        expect(
          db
              .select(
                "SELECT formatVersion FROM fixed_page_edition WHERE id='rambam'",
              )
              .single['formatVersion'],
          2,
        );
        expect(
          db
              .select("SELECT payload FROM fixed_page_page WHERE page='א'")
              .single['payload'],
          isA<Uint8List>(),
        );
      }
    });
  }
  for (final first in ['6to8', '7to8']) {
    test('Kotlin producer to Dart chain: $first then 8to8', () {
      final directory = Platform.environment['SCHEMA8_CROSS_OUTPUT'];
      if (directory == null) {
        markTestSkipped(
          'Run SchemaEightPatchTest with SCHEMA8_CROSS_OUTPUT first',
        );
        return;
      }
      final steps = [
        for (final name in [first, '8to8'])
          (
            patchPath: '$directory/$name.patch.db',
            manifest: _manifest(
              jsonDecode(File('$directory/$name.json').readAsStringSync())
                  as Map<String, dynamic>,
            ),
          ),
      ];
      final tmp = Directory.systemTemp.createTempSync('schema8-chain');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final path = '${tmp.path}/seforim.db';
      File(
        '$directory/v${steps.first.manifest.fromSchemaVersion}.db',
      ).copySync(path);
      final result = const PatchApplier().applyChain(
        dbPath: path,
        steps: steps,
      );
      expect(result.resultHash, steps.last.manifest.toContentHash);
      // Schema 6 gains the fixture's indexed footnote; 7 already carries it.
      expect(result.booksTouched, first == '6to8' ? {10} : isEmpty);
      final db = sqlite3.open(path, mode: OpenMode.readOnly);
      addTearDown(db.close);
      _expectFontSnapshots(db, '$directory/v8b.db');
    });
  }
}
