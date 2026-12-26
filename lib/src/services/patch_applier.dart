import 'dart:io';

import 'package:seforim_library_updater/src/sqlite/sqlite3_api.dart' as sqlite3;

import '../messages/library_updater_messages.dart';
import '../models/delta_manifest.dart';
import '../models/patch_table_spec.dart';
import 'logical_content_hasher.dart';

/// הטבלאות ששינוי בהן ממופה למזהי ספרים ב-[PatchApplyResult.booksTouched].
/// חייב להישאר תואם ל-queries ב-`PatchApplier._collectBooksTouched`.
///
/// `line_ref` ו-`line_dh` (סכמה 4) מוחרגות במכוון: הן אינדקסים נגזרים
/// (הפניה→שורה, דיבור-המתחיל→שורה) ולא תוכן שנכנס לאינדקס החיפוש, ושינוי
/// בהן לבדן לא צריך לגרור רענון אינדקס לספר — שינוי תוכן אמיתי מגיע תמיד
/// דרך `line` / `line_content` שכבר מכוסות. `line_note` (סכמה 7) מכוסה: גוף
/// הערת השוליים היה חלק מתוכן השורה.
const Set<String> kBooksTouchedTables = {
  'book',
  'line',
  'line_content',
  'line_note',
  'tocEntry',
  'line_toc',
  'tocText',
  'alt_toc_structure',
  'alt_toc_entry',
  'line_alt_toc',
  'book_author',
  'book_base_text',
  'book_topic',
  'book_acronym',
};

/// עמודות book שמשפיעות על תצוגת העץ ולא על תוכן האינדקס: ספר ששורת ה-upsert שלו
/// שונה רק בהן אינו נכנס ל-[PatchApplyResult.booksTouched] (אחרת ייאונדקס מחדש).
/// `unlisted` = 2 מוציא ספר מהחיפוש; האפליקציה משווה זאת מול הקטלוג אחרי כל עדכון.
const Set<String> kBookDisplayOnlyColumns = {
  'orderIndex',
  'leadsShelf',
  'unlisted',
};

/// גודל מנת ה-upsert/delete בשורות. ראו [PatchApplier.applyChunkSize].
const int kDefaultApplyChunkSize = 50000;

/// תקרת ה-page cache בשלב ה-upserts/deletes, ב-KiB. ראו [PatchApplier.cacheSizeKib].
const int kDefaultApplyCacheSizeKib = 256 * 1024;

/// cache_size בזמן חישוב ה-hash, ב-KiB. ראו [PatchApplier.hashCacheSizeKib].
const int kDefaultHashCacheSizeKib = 64 * 1024;

/// שם הטבלה ב-patch שנושאת את `sqlite_stat1` של ה-DB היעד.
const String kPatchStat1SnapshotTable = 'stat1_snapshot';

/// מספר ה-patches המרבי בשרשרת אחת של [PatchApplier.applyChain]. ברירת המחדל
/// של SQLite מאפשרת 10 מסדים מצורפים.
const int kMaxPatchesPerTransaction = 8;

/// ברירת המחדל של SQLITE_MAX_ATTACHED כשה-build אינו מצהיר עליה.
const int _sqliteDefaultMaxAttached = 10;

/// `SQLITE_CONSTRAINT` — קוד התוצאה הבסיסי של כל הפרת אילוץ.
const int _sqliteConstraint = 19;

/// SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE; אין לו קבוע בחבילת sqlite3.
const int _sqliteDbConfigNoCheckpointOnClose = 1006;

/// URI של SQLite לפתיחת [path] לקריאה בלבד. `file:////host/share` שומר על
/// נתיב UNC; רק `%`, `?` ו-`#` מקודדים, והיתר עובר כ-UTF-8 כפי שהוא.
String readOnlyFileUri(String path) {
  var p = File(path).absolute.path;
  // מחוץ ל-Windows לוכסן הפוך הוא תו רגיל בשם קובץ.
  if (Platform.isWindows) p = p.replaceAll('\\', '/');
  if (!p.startsWith('/')) p = '/$p';
  p = p.replaceAll('%', '%25').replaceAll('?', '%3F').replaceAll('#', '%23');
  return 'file://$p?mode=ro';
}

/// מנות ה-rowid של טבלת patch אחת. [ranges] null — אין rowid, statement יחיד.
class _ChunkPlan {
  final int rows;
  final List<({int lo, int hi, int rows})>? ranges;

  const _ChunkPlan(this.rows, this.ranges);
}

/// מונה שורות ה-patch שהוחלו, משותף לשלבי ה-upserts וה-deletes ולכל צעדי השרשרת.
class _ApplyProgress {
  final void Function(int rowsDone, int rowsTotal)? _callback;
  final int total;
  int _done = 0;

  _ApplyProgress(Iterable<Map<String, _ChunkPlan>> plans, this._callback)
    : total = plans.fold<int>(
        0,
        (a, m) => m.values.fold<int>(a, (b, p) => b + p.rows),
      );

  void advance(int rows) {
    _done += rows;
    emit();
  }

  void emit() => _callback?.call(_done, total);
}

/// תוצאת החלת patch מוצלחת.
class PatchApplyResult {
  final int migrations;

  /// שורות שנוספו או השתנו בפועל, לכל טבלה. שורת patch זהה לקיימת לא נספרת.
  final Map<String, int> upserts;
  final Map<String, int> deletes;

  /// ה-hash הכולל של ה-DB אחרי ה-apply. באימות חלקי לא חושב בפועל — זה
  /// `toContentHash` שבמניפסט; null כש-`verifyToHash` היה כבוי.
  final String? resultHash;

  /// מזהי הספרים שתוכן האינדקס שלהם הושפע מה-patch — שינויים בטבלאות
  /// [kBooksTouchedTables] בלבד (book/line/TOC כולל tocText ו-alt-TOC,
  /// ושיוכי מחבר/נושא/ראשי-תיבות). מאפשר רענון אינדקס לספרים שהשתנו בלבד.
  ///
  /// זו לא רשימת "כל מה שמשפיע על חיפוש": שינוי בטבלה שאינה מכוסה (למשל
  /// שינוי שם ב-author/topic/category) לא ממופה לספרים, ו-[upserts]/[deletes]
  /// נותנים ספירות בלבד — אי אפשר לגזור מהם מזהים. צרכן שהאינדקס שלו תלוי
  /// בטבלאות כאלה צריך להתייחס ל-[hasChangesOutsideBooksTouched] כ-trigger
  /// לרענון מלא.
  final Set<int> booksTouched;

  /// הטבלאות שאומתו בפועל מול `toTableContentHashes`. באימות DB מלא — ריק.
  final List<String> verifiedTables;

  /// הטבלאות שדולגו כי ה-patch לא נגע בהן וה-hash שלהן זהה ב-from וב-to.
  /// הצרכן יכול לאמת אותן אחרי ה-commit (ראו [PatchApplier.verifyTableHashes]).
  final List<String> deferredTables;

  /// מספר הבתים שהוזרמו ל-SHA לכל טבלה שאומתה — רמז התקדמות לריצה הבאה.
  final Map<String, int> verifyTableBytes;

  /// האם ה-patch שינה טבלאות שאינן ב-[booksTouched] ואינן פטורות (תצוגה, צורת הדף);
  /// כש-true, צרכן שהאינדקס שלו תלוי בהן צריך רענון מלא.
  bool get hasChangesOutsideBooksTouched {
    const ignored = {
      'schema_meta',
      'line_ref',
      'line_dh',
      'banner',
      'book_banner',
      'book_protection',
      'line_divine_name',
      'line_note_divine_name',
    };
    // עמודי צורת הדף אינם תוכן חיפוש: בנייה מחדש של מהדורה לא מאנדקסת הכול.
    bool changed(MapEntry<String, int> e) =>
        e.value > 0 &&
        !ignored.contains(e.key) &&
        !e.key.startsWith('fixed_page_') &&
        !kBooksTouchedTables.contains(e.key);
    return upserts.entries.any(changed) || deletes.entries.any(changed);
  }

  const PatchApplyResult({
    required this.migrations,
    required this.upserts,
    required this.deletes,
    required this.resultHash,
    this.booksTouched = const {},
    this.verifiedTables = const [],
    this.deferredTables = const [],
    this.verifyTableBytes = const {},
  });
}

/// השלב שבו hash לוגי לא תאם לערך שב-manifest.
enum PatchHashMismatchStage {
  /// ה-DB לפני apply לא תאם ל-fromContentHash.
  fromContentHash,

  /// התוצאה לפני commit לא תאמה ל-toContentHash.
  toContentHash,
}

/// נזרק כאשר preflight או אימות נכשלים — ה-DB לא שונה (לא בוצע commit).
class PatchApplyException implements Exception {
  final String message;

  /// true כשה-hash הלוגי אינו תואם (from או to), ולכן אין לסמוך על מסלול
  /// הדלתא ויש להציע fallback להורדה מלאה.
  ///
  /// אי-התאמת toContentHash אינה מוכיחה לבדה שהמקור המקומי סטה: היא עשויה
  /// להעיד גם על patch/manifest לא עקביים או על באג ב-applier. ראו
  /// [hashMismatchStage] לאבחון מדויק.
  final bool isContentMismatch;

  /// null בכשל שאינו hash; אחרת מציין איזה אימות hash נכשל.
  final PatchHashMismatchStage? hashMismatchStage;

  /// שמות הטבלאות שה-hash שלהן לא תאם, כשהאימות היה לפי טבלאות. null אחרת.
  final List<String>? mismatchedTables;

  /// השגיאה המקורית, כשהכשל עטוף (למשל פתיחת קובץ ה-patch).
  final Object? cause;

  const PatchApplyException(
    this.message, {
    bool isContentMismatch = false,
    this.hashMismatchStage,
    this.mismatchedTables,
    this.cause,
  }) : isContentMismatch = isContentMismatch || hashMismatchStage != null;
  @override
  String toString() => message;
}

/// בוחר את סדר ה-hash לפי גרסת הסכמה, מתוך [kHashTableOrderBySchemaVersion].
/// סכמה שאין לה סדר → זריקה (fail loudly).
List<String> hashTableOrderForSchemaVersion(int schemaVersion) {
  final order = kHashTableOrderBySchemaVersion[schemaVersion];
  if (order == null) {
    throw PatchApplyException(
      LibraryUpdaterMessages.current.unsupportedSchemaForHashOrder(
        schemaVersion,
      ),
    );
  }
  return order;
}

/// בוחר את סדר השורות ב-hash לפי גרסת הסכמה, מתוך [kHashRowOrderBySchemaVersion].
/// null = הכלל הקפוא של סכמה ≤6. סכמה בלי סדר טבלאות, או סכמה ≥7 בלי סדר
/// שורות → זריקה.
Map<String, List<String>>? hashRowOrderForSchemaVersion(int schemaVersion) {
  hashTableOrderForSchemaVersion(schemaVersion);
  if (schemaVersion < kPkRowOrderSchemaVersion) return null;
  final rows = kHashRowOrderBySchemaVersion[schemaVersion];
  if (rows == null) {
    throw PatchApplyException(
      LibraryUpdaterMessages.current.unsupportedSchemaForHashOrder(
        schemaVersion,
      ),
    );
  }
  return rows;
}

/// מחיל patch DB דלתאי על `seforim.db` בצורה אטומית, ומשכפל את
/// `PatchApplier.kt` בצד הייצור.
///
/// הזרימה: preflight (גרסה/סכמה/hash) → ATTACH → migrations → upserts (סדר FK)
/// → deletes (סדר FK הפוך) → foreign_key_check → אימות `toContentHash` →
/// COMMIT. כל כשל גורם ל-ROLLBACK וזריקה, וה-DB נשאר ללא שינוי.
///
/// המתודה סינכרונית וחוסמת — יש להריצה ב-Isolate או אחרי
/// `closeForExternalWrite`.
class PatchApplier {
  final LogicalContentHasher hasher;

  /// גרסת פורמט patch.db הגבוהה ביותר שהאפליקציה יודעת להחיל.
  final int supportedPatchFormatVersion;

  /// מספר שורות ה-patch שמוחלות בכל statement. הפיצול קיים כדי שדיווח
  /// ההתקדמות יהיה רציף — patch של מיליוני שורות אינו קופץ מ-0 ל-100.
  final int applyChunkSize;

  /// תקרת ה-page cache בשלב ה-upserts/deletes (KiB). ב-2MB של ברירת המחדל
  /// עדכון אינדקסים אקראי ב-link מפנה ומשפיך דפים שוב ושוב.
  final int cacheSizeKib;

  /// cache_size בזמן ה-hash (KiB). הסריקה רציפה, אבל SQLite קובע לפיו גם את
  /// זיכרון המיון של טבלה בלי id — ערך גדול מנפח זיכרון בלי להאיץ.
  final int hashCacheSizeKib;

  /// ב-WAL, דוחה את ה-checkpoint האוטומטי של החיבור ב-commit ובסגירה.
  /// מיועד לצרכן שמנהל בעצמו את ה-checkpoint אחרי סגירת הקוראים.
  final bool deferWalCheckpoint;

  const PatchApplier({
    this.hasher = const LogicalContentHasher(),
    this.supportedPatchFormatVersion = kSupportedPatchFormatVersion,
    this.applyChunkSize = kDefaultApplyChunkSize,
    this.cacheSizeKib = kDefaultApplyCacheSizeKib,
    this.hashCacheSizeKib = kDefaultHashCacheSizeKib,
    this.deferWalCheckpoint = false,
  }) : assert(supportedPatchFormatVersion >= 1),
       assert(applyChunkSize > 0),
       assert(cacheSizeKib > 0),
       assert(hashCacheSizeKib > 0);

  /// מחיל את ה-patch שב-[patchPath] על ה-DB שב-[dbPath] לפי [manifest].
  ///
  /// [verifyFromHash] — אם פעיל, מחשב את ה-hash המקומי לפני apply ומשווה ל-
  /// `fromContentHash` (יקר אך מזהה DB ששונה ידנית/corruption).
  /// [checkForeignKeys] — אם פעיל, מוודא ש-`foreign_key_check` לא גדל.
  /// [verifyToHash] — כיבויו מדלג על אימות התוצאה ומתאים רק לקורא שמאמת בעצמו
  /// בסוף שרשרת patches; אז `resultHash` הוא null.
  /// [onApplyProgress] — מדווח `(rowsDone, rowsTotal)` לאורך שלבי ה-upserts
  /// וה-deletes. `rowsTotal` הוא סך שורות טבלאות ה-patch שיעובדו בפועל,
  /// ונמדד פעם אחת לפני ה-transaction. הקריאה הראשונה היא `(0, rowsTotal)`
  /// בתחילת ה-upserts; אחריה קריאה אחרי כל מנה. ויסות הוא באחריות הקורא.
  /// [verifyTableBytesHint] — בתים לכל טבלה מריצה קודמת, למד התקדמות מדויק
  /// כשהמניפסט מאפשר אימות חלקי (ראו [PatchApplyResult.deferredTables]).
  /// [enablePartialTableVerification] — מאפשר להחליף את אימות ה-DB המלא
  /// באימות הטבלאות שהשתנו ובדחיית היתר. ברירת המחדל היא false כדי לשמר את
  /// חוזה [apply] עבור צרכנים קיימים: חזרה מוצלחת פירושה שה-DB כולו אומת
  /// לפני ה-commit. צרכן שמפעיל זאת חייב להריץ [verifyTableHashes] על
  /// [PatchApplyResult.deferredTables] אחרי ה-commit.
  ///
  /// [deferWalCheckpoint] — ב-WAL, דוחה את ה-checkpoint האוטומטי של החיבור
  /// ב-commit ובסגירה. מתאים לצרכן שממשיך לקרוא בזמן העדכון. אחרי סגירת
  /// הקוראים עליו להריץ `PRAGMA wal_checkpoint(TRUNCATE)` בחיבור כתיבה
  /// ולוודא שעמודת `busy` היא 0 לפני העתקת קובץ ה-DB לבדו.
  /// ברירת המחדל משאירה את מדיניות ה-checkpoint הרגילה של SQLite.
  ///
  /// [maxDatabaseBytes] — תקרת גודל קובץ ה-DB (למשל מגבלת קובץ של FAT32).
  /// חייב להיות חיובי ולפחות בגודל דף אחד של ה-DB, אחרת נזרק [ArgumentError].
  /// התקרה מעוגלת מטה לדפים שלמים. אם ה-DB כבר גדול ממנה, SQLite מאפשר
  /// עדכון ללא גידול אך חוסם גידול נוסף; הוא אינו מקטין מסד קיים.
  /// ההגבלה חלה רק בחיבור הזה, ואינה מגבילה את קובץ ה-WAL.
  /// החלה שחורגת ממנה נכשלת בתוך ה-transaction ב-SQLITE_FULL ומתגלגלת.
  PatchApplyResult apply({
    required String dbPath,
    required String patchPath,
    required DeltaManifest manifest,
    bool verifyFromHash = true,
    bool checkForeignKeys = true,
    bool verifyToHash = true,
    void Function(String stage)? onStage,
    void Function(int hashedBytes, int totalBytes)? onVerifyProgress,
    void Function(int rowsDone, int rowsTotal)? onApplyProgress,
    int? verifyTotalBytesHint,
    Map<String, int>? verifyTableBytesHint,
    bool enablePartialTableVerification = false,
    int? maxDatabaseBytes,
  }) => applyChain(
    dbPath: dbPath,
    steps: [(patchPath: patchPath, manifest: manifest)],
    verifyFromHash: verifyFromHash,
    checkForeignKeys: checkForeignKeys,
    verifyToHash: verifyToHash,
    onStage: onStage,
    onVerifyProgress: onVerifyProgress,
    onApplyProgress: onApplyProgress,
    verifyTotalBytesHint: verifyTotalBytesHint,
    verifyTableBytesHint: verifyTableBytesHint,
    enablePartialTableVerification: enablePartialTableVerification,
    maxDatabaseBytes: maxDatabaseBytes,
  );

  /// מחיל שרשרת [steps] רציפה של patches בטרנזקציה אחת: אימות `fromContentHash`
  /// של הצעד הראשון, החלת כל הצעדים לפי הסדר, ואימות `toContentHash` של האחרון
  /// רק פעם אחת לפני ה-COMMIT. כל כשל באמצע מחזיר את ה-DB כולו למצבו המקורי.
  ///
  /// פרמטרי האימות, [maxDatabaseBytes] וה-callbacks כמו ב-[apply]; הם
  /// מתייחסים לשרשרת כולה ([onApplyProgress] מדווח על סך השורות של כל
  /// הצעדים). [onStepStart] נקרא
  /// עם אינדקס הצעד לפני החלתו. באימות חלקי, הטבלאות לאימות הן איחוד הטבלאות
  /// שנגע בהן כל צעד, והציפיות הן אלה של המניפסט האחרון.
  ///
  /// אורך השרשרת מוגבל ל-[kMaxPatchesPerTransaction] (ובפועל גם למגבלת
  /// ה-ATTACH של ספריית ה-SQLite): כל patch מצורף בשם נפרד עד ה-COMMIT.
  PatchApplyResult applyChain({
    required String dbPath,
    required List<({String patchPath, DeltaManifest manifest})> steps,
    bool verifyFromHash = true,
    bool checkForeignKeys = true,
    bool verifyToHash = true,
    void Function(String stage)? onStage,
    void Function(int hashedBytes, int totalBytes)? onVerifyProgress,
    void Function(int rowsDone, int rowsTotal)? onApplyProgress,
    void Function(int stepIndex)? onStepStart,
    int? verifyTotalBytesHint,
    Map<String, int>? verifyTableBytesHint,
    bool enablePartialTableVerification = false,
    int? maxDatabaseBytes,
  }) {
    if (steps.isEmpty) {
      throw ArgumentError.value(steps, 'steps', 'must not be empty');
    }
    if (maxDatabaseBytes != null && maxDatabaseBytes <= 0) {
      throw ArgumentError.value(
        maxDatabaseBytes,
        'maxDatabaseBytes',
        'must be greater than zero',
      );
    }
    if (steps.length > kMaxPatchesPerTransaction) {
      throw PatchApplyException(
        LibraryUpdaterMessages.current.patchChainMessages.chainTooLong(
          steps.length,
          kMaxPatchesPerTransaction,
        ),
      );
    }
    for (var i = 1; i < steps.length; i++) {
      final previous = steps[i - 1].manifest;
      final next = steps[i].manifest;
      if (previous.toVersion != next.fromVersion ||
          previous.toSchemaVersion != next.fromSchemaVersion ||
          previous.toContentHash != next.fromContentHash) {
        throw PatchApplyException(
          LibraryUpdaterMessages.current.patchChainMessages.chainDiscontinuous(
            i,
          ),
        );
      }
    }
    final first = steps.first.manifest;
    final last = steps.last.manifest;
    // ── preflight: סדרי ה-hash נפתרים לפני כל פתיחה/כתיבה — גרסת סכמה
    // לא מוכרת בכל צעד זורקת כאן, גם כש-verifyFromHash כבוי.
    for (final s in steps) {
      hashTableOrderForSchemaVersion(s.manifest.fromSchemaVersion);
      hashTableOrderForSchemaVersion(s.manifest.toSchemaVersion);
    }
    final fromOrder = hashTableOrderForSchemaVersion(first.fromSchemaVersion);
    final toOrder = hashTableOrderForSchemaVersion(last.toSchemaVersion);
    final fromRows = hashRowOrderForSchemaVersion(first.fromSchemaVersion);
    final toRows = hashRowOrderForSchemaVersion(last.toSchemaVersion);

    // סך הבתים למד: ה-hint מריצה קודמת, או גודל הקובץ (הערכת-יתר) שנמדד
    // מחדש לפני כל אימות.
    var totalBytes = 0;
    int refreshTotal() =>
        totalBytes = verifyTotalBytesHint ?? File(dbPath).lengthSync();
    final void Function(int)? verifyProgress = onVerifyProgress == null
        ? null
        : (bytes) => onVerifyProgress(bytes, totalBytes);

    // uri: true — רק כדי ש-ATTACH יכבד mode=ro; נתיב ה-DB עצמו אינו URI.
    final db = sqlite3.sqlite3.open(dbPath, uri: true);
    final schemas = [
      for (var i = 0; i < steps.length; i++) i == 0 ? 'patch' : 'patch$i',
    ];
    var attachedCount = 0;
    var inTransaction = false;
    try {
      db.execute('PRAGMA busy_timeout = 5000');
      if (maxDatabaseBytes != null) {
        final pageSize =
            db.select('PRAGMA main.page_size').single.values.single as int;
        if (maxDatabaseBytes < pageSize) {
          throw ArgumentError.value(
            maxDatabaseBytes,
            'maxDatabaseBytes',
            'must be at least one database page ($pageSize bytes)',
          );
        }
        // 0 כאן רק קורא את התקרה הקיימת ואינו מגביל גידול. אימות הקלט
        // קודם גם ל-preflight, שעלול לסרוק מסד גדול לצורך אימות hash.
        db.execute(
          'PRAGMA main.max_page_count = ${maxDatabaseBytes ~/ pageSize}',
        );
      }
      // אכיפת FK פעילה (כמו צד הייצור). מחוץ ל-transaction — לא ניתן לשינוי
      // בתוך transaction. בתוך ה-transaction מוסיפים defer_foreign_keys.
      db.execute('PRAGMA foreign_keys = ON');
      // ב-WAL, checkpoint שוטף את קובץ ה-DB, ו-Windows חוסם בינתיים קוראים
      // פתוחים. לא ב-COMMIT ולא בסגירה: הצרכן מריץ אותו כשהקוראים סגורים.
      if (deferWalCheckpoint) {
        db.execute('PRAGMA wal_autocheckpoint = 0');
        db.config.setIntConfig(_sqliteDbConfigNoCheckpointOnClose, 1);
      }
      _tuneConnection(db, cacheSizeKib);

      final attachLimit = _maxAttachedDatabases(db);
      if (steps.length > attachLimit) {
        throw PatchApplyException(
          LibraryUpdaterMessages.current.patchChainMessages.chainTooLong(
            steps.length,
            attachLimit,
          ),
        );
      }

      // ── preflight: גרסה וסכמה מקומיות (מול הצעד הראשון) ──
      onStage?.call('preflight');
      final messages = LibraryUpdaterMessages.current;
      void checkLocalState(DeltaManifest m) {
        final localVersion = _readSchemaMetaInt(
          db,
          'db_version',
          schema: 'main',
        );
        final localSchema = _readSchemaMetaInt(
          db,
          'db_schema_version',
          schema: 'main',
        );
        if (localVersion != m.fromVersion) {
          throw PatchApplyException(
            messages.localVersionMismatch(localVersion, m.fromVersion),
          );
        }
        if (localSchema != null && localSchema != m.fromSchemaVersion) {
          throw PatchApplyException(
            messages.localSchemaMismatch(localSchema, m.fromSchemaVersion),
          );
        }
      }

      checkLocalState(first);

      // ── preflight: hash מקומי מול fromContentHash ──
      if (verifyFromHash) {
        onStage?.call('verifyFromHash');
        if (verifyProgress != null) refreshTotal();
        _setCacheSize(db, hashCacheSizeKib);
        // ה-DB *לפני* apply הוא בסכמת המקור — הסדר נבחר לפי fromSchemaVersion.
        final localHash = hasher.compute(
          db,
          tableOrder: fromOrder,
          rowOrder: fromRows,
          onProgress: verifyProgress,
        );
        _setCacheSize(db, cacheSizeKib);
        if (localHash != first.fromContentHash) {
          throw PatchApplyException(
            messages.contentHashMismatchNeedsFullDownload,
            hashMismatchStage: PatchHashMismatchStage.fromContentHash,
          );
        }
      }

      // ── ATTACH (חייב להיות מחוץ ל-transaction): שם נפרד לכל patch, כי
      // DETACH בתוך transaction נכשל על patch שכבר נקרא ──
      onStage?.call('attach');
      for (var i = 0; i < steps.length; i++) {
        _attachPatch(db, schemas[i], steps[i].patchPath);
        attachedCount++;
        _assertPatchCompatible(db, schemas[i], steps[i].manifest);
      }

      final preFk = checkForeignKeys ? _countFkViolations(db) : 0;

      final plans = [for (final s in schemas) _planPatchChunks(db, s)];
      final progress = _ApplyProgress(plans, onApplyProgress);

      // ── transaction ──
      db.execute('BEGIN');
      inTransaction = true;
      db.execute('PRAGMA defer_foreign_keys = ON');

      var migrations = 0;
      final upserts = <String, int>{};
      final deletes = <String, int>{};
      final booksTouched = <int>{};
      void addCounts(Map<String, int> into, Map<String, int> from) {
        from.forEach((k, v) => into[k] = (into[k] ?? 0) + v);
      }

      for (var i = 0; i < steps.length; i++) {
        final s = schemas[i];
        onStepStart?.call(i);
        // הצעד הראשון כבר נבדק ב-preflight; כאן נבדק שהצעד הקודם הביא את ה-DB
        // בדיוק לגרסה ולסכמה שהצעד הבא מצפה להן.
        if (i > 0) checkLocalState(steps[i].manifest);

        onStage?.call('migrations');
        migrations += _runMigrations(db, s);
        final booksIndexChanged = _collectBookRowsIndexChanged(db, s);

        onStage?.call('upserts');
        progress.emit();
        addCounts(upserts, _runUpserts(db, s, plans[i], progress));

        // חייב לרוץ אחרי ה-upserts (שורות חדשות כבר ב-main עבור ה-JOINs)
        // ולפני ה-deletes (שורות שיימחקו עדיין קיימות למיפוי bookId).
        booksTouched.addAll(_collectBooksTouched(db, s, booksIndexChanged));

        onStage?.call('deletes');
        addCounts(deletes, _runDeletes(db, s, plans[i], progress));

        _applyStat1Snapshot(db, s);
      }

      if (checkForeignKeys) {
        onStage?.call('foreignKeyCheck');
        final postFk = _countFkViolations(db);
        if (postFk > preFk) {
          throw PatchApplyException(
            messages.foreignKeyViolationsGrew(preFk, postFk),
          );
        }
      }

      String? resultHash;
      var verifiedTables = const <String>[];
      var deferredTables = const <String>[];
      var verifyTableBytes = const <String, int>{};
      if (verifyToHash) {
        onStage?.call('verifyToHash');
        // מקטין רק דפים נקיים; הדפים המלוכלכים של ה-transaction נשארים.
        _setCacheSize(db, hashCacheSizeKib);
        // ה-DB *אחרי* apply הוא בסכמת היעד — הסדר נבחר לפי toSchemaVersion.
        final toTables = enablePartialTableVerification
            ? _chainTablesToVerify(db, schemas, steps, toOrder)
            : null;
        if (toTables == null) {
          if (verifyProgress != null) refreshTotal();
          final actual = hasher.compute(
            db,
            tableOrder: toOrder,
            rowOrder: toRows,
            onProgress: verifyProgress,
          );
          if (actual != last.toContentHash) {
            throw PatchApplyException(
              messages.resultHashMismatch(actual, last.toContentHash),
              hashMismatchStage: PatchHashMismatchStage.toContentHash,
            );
          }
          resultHash = actual;
        } else {
          final expected = last.toTableContentHashes!;
          if (verifyProgress != null) {
            totalBytes = _hintedTotal(verifyTableBytesHint, toTables);
            if (totalBytes == 0) refreshTotal();
          }
          final report = hasher.computeReport(
            db,
            tableOrder: toOrder,
            rowOrder: toRows,
            only: toTables.toSet(),
            onProgress: verifyProgress,
          );
          final mismatched = [
            for (final t in toTables)
              if (report.tableHashes[t] != expected[t]) t,
          ];
          if (mismatched.isNotEmpty) {
            throw PatchApplyException(
              messages.tableHashMismatch(mismatched.join(', ')),
              hashMismatchStage: PatchHashMismatchStage.toContentHash,
              mismatchedTables: mismatched,
            );
          }
          verifiedTables = toTables;
          deferredTables = [
            for (final t in toOrder)
              if (!report.tableHashes.containsKey(t)) t,
          ];
          verifyTableBytes = report.tableBytes;
          // אומת לפי טבלאות; ה-hash הכולל הצפוי הוא זה שבמניפסט.
          resultHash = last.toContentHash;
        }
      }

      onStage?.call('commit');
      db.execute('COMMIT');
      inTransaction = false;

      while (attachedCount > 0) {
        db.execute('DETACH DATABASE ${schemas[attachedCount - 1]}');
        attachedCount--;
      }

      return PatchApplyResult(
        migrations: migrations,
        upserts: upserts,
        deletes: deletes,
        resultHash: resultHash,
        booksTouched: booksTouched,
        verifiedTables: verifiedTables,
        deferredTables: deferredTables,
        verifyTableBytes: verifyTableBytes,
      );
    } catch (_) {
      if (inTransaction) {
        try {
          db.execute('ROLLBACK');
        } catch (_) {}
      }
      for (var i = 0; i < attachedCount; i++) {
        try {
          db.execute('DETACH DATABASE ${schemas[i]}');
        } catch (_) {}
      }
      rethrow;
    } finally {
      db.close();
    }
  }

  /// מגבלת ה-ATTACH בפועל של ספריית ה-SQLite: `MAX_ATTACHED` מ-compile_options,
  /// או ברירת המחדל של SQLite (10) כשאינה מוצהרת.
  int _maxAttachedDatabases(sqlite3.Database db) {
    for (final row in db.select('PRAGMA compile_options')) {
      final m = RegExp(
        r'^MAX_ATTACHED=(\d+)$',
      ).firstMatch(row.values.first.toString());
      if (m != null) return int.parse(m.group(1)!);
    }
    return _sqliteDefaultMaxAttached;
  }

  /// איחוד הטבלאות לאימות חלקי על פני כל צעדי השרשרת, בסדר [toOrder]; null
  /// כשאחד המניפסטים אינו נושא מפות עקביות (אז מאמתים את ה-DB כולו).
  List<String>? _chainTablesToVerify(
    sqlite3.Database db,
    List<String> schemas,
    List<({String patchPath, DeltaManifest manifest})> steps,
    List<String> toOrder,
  ) {
    final union = <String>{};
    for (var i = 0; i < steps.length; i++) {
      final m = steps[i].manifest;
      final tables = _tablesToVerify(
        db,
        schemas[i],
        m,
        hashTableOrderForSchemaVersion(m.fromSchemaVersion),
        hashTableOrderForSchemaVersion(m.toSchemaVersion),
      );
      if (tables == null) return null;
      if (i > 0) {
        final previous = steps[i - 1].manifest.toTableContentHashes!;
        if (previous.entries.any(
          (e) => m.fromTableContentHashes![e.key] != e.value,
        )) {
          return null;
        }
      }
      union.addAll(tables);
    }
    return [
      for (final t in toOrder)
        if (union.contains(t)) t,
    ];
  }

  /// מאמת את [tables] ב-DB שב-[dbPath] (חיבור קריאה-בלבד) מול [expected],
  /// ומחזיר את שמות הטבלאות שלא תאמו (ריק = הכול תואם).
  List<String> verifyTableHashes({
    required String dbPath,
    required int schemaVersion,
    required Map<String, String> expected,
    required List<String> tables,
    void Function(int hashedBytes, int totalBytes)? onProgress,
    Map<String, int>? tableBytesHint,
  }) {
    final order = hashTableOrderForSchemaVersion(schemaVersion);
    final rows = hashRowOrderForSchemaVersion(schemaVersion);
    final only = tables.toSet();
    var totalBytes = _hintedTotal(tableBytesHint, tables);
    if (totalBytes == 0) totalBytes = File(dbPath).lengthSync();
    final db = sqlite3.sqlite3.open(dbPath, mode: sqlite3.OpenMode.readOnly);
    try {
      _tuneConnection(db, hashCacheSizeKib);
      final report = hasher.computeReport(
        db,
        tableOrder: order,
        rowOrder: rows,
        only: only,
        onProgress: onProgress == null
            ? null
            : (bytes) => onProgress(bytes, totalBytes),
      );
      return [
        for (final t in order)
          if (report.tableHashes.containsKey(t) &&
              report.tableHashes[t] != expected[t])
            t,
      ];
    } finally {
      db.close();
    }
  }

  /// סכום רמזי הבתים עבור [tables]; 0 כשאין רמז שימושי.
  int _hintedTotal(Map<String, int>? hint, List<String> tables) {
    if (hint == null) return 0;
    var sum = 0;
    for (final t in tables) {
      sum += hint[t] ?? 0;
    }
    return sum;
  }

  /// רשימת הטבלאות לאימות לפי כלל האימות החלקי, או null כשהמניפסט אינו נושא
  /// מפות עקביות — ואז מאמתים את ה-DB כולו כמו קודם.
  List<String>? _tablesToVerify(
    sqlite3.Database db,
    String s,
    DeltaManifest manifest,
    List<String> fromOrder,
    List<String> toOrder,
  ) {
    final from = manifest.fromTableContentHashes;
    final to = manifest.toTableContentHashes;
    if (from == null || to == null) return null;
    if (!_sameKeys(from.keys, fromOrder) || !_sameKeys(to.keys, toOrder)) {
      return null;
    }
    return [
      for (final t in toOrder)
        if (t == 'schema_meta' ||
            from[t] != to[t] ||
            _patchHasRows(db, s, 'upsert_$t') ||
            _patchHasRows(db, s, 'delete_$t'))
          t,
    ];
  }

  bool _sameKeys(Iterable<String> keys, List<String> order) =>
      keys.length == order.length && keys.toSet().containsAll(order);

  /// האם ל-patch יש טבלת [name] עם שורה אחת לפחות.
  bool _patchHasRows(sqlite3.Database db, String s, String name) {
    if (!_hasTable(db, s, name)) return false;
    return db.select('SELECT 1 FROM $s."$name" LIMIT 1').isNotEmpty;
  }

  /// כשל פתיחה נזרק כ-[PatchApplyException], כדי שהצרכן יציע הורדה מלאה.
  /// ATTACH פותח בעצלות: קובץ שאינו SQLite נכשל רק בקריאה הראשונה.
  void _attachPatch(sqlite3.Database db, String s, String patchPath) {
    try {
      db.execute('ATTACH DATABASE ? AS $s', [readOnlyFileUri(patchPath)]);
      db.select('SELECT 1 FROM $s.sqlite_master LIMIT 1');
    } on sqlite3.SqliteException catch (e) {
      if (_isAttached(db, s)) db.execute('DETACH DATABASE $s');
      throw PatchApplyException(
        LibraryUpdaterMessages.current.patchOpenFailed(patchPath, e.message),
        cause: e,
      );
    }
  }

  static bool _isAttached(sqlite3.Database db, String name) => db.select(
    'SELECT 1 FROM pragma_database_list WHERE name = ?',
    [name],
  ).isNotEmpty;

  void _assertPatchCompatible(
    sqlite3.Database db,
    String s,
    DeltaManifest manifest,
  ) {
    // `patch_meta.schema_version` הוא גרסת **פורמט** ה-patch, לא סכמת ה-DB.
    final schemaVersion = _readPatchMetaInt(db, s, 'schema_version');
    final messages = LibraryUpdaterMessages.current;
    if (schemaVersion == null) {
      throw PatchApplyException(messages.patchMetaSchemaVersionMissing);
    }
    if (schemaVersion < 1 || schemaVersion > supportedPatchFormatVersion) {
      throw PatchApplyException(
        messages.patchFormatTooNew(schemaVersion, supportedPatchFormatVersion),
      );
    }
    final declaredFormat = manifest.patchFormatVersion;
    if (manifest.toSchemaVersion >= 4 && declaredFormat == null) {
      throw PatchApplyException(messages.manifestMissingPatchFormatVersion);
    }
    if (declaredFormat != null && schemaVersion != declaredFormat) {
      throw PatchApplyException(
        messages.patchFormatMismatch(schemaVersion, declaredFormat),
      );
    }
    final from = _readPatchMetaInt(db, s, 'from_version');
    final to = _readPatchMetaInt(db, s, 'to_version');
    if (from != manifest.fromVersion || to != manifest.toVersion) {
      throw PatchApplyException(
        messages.patchVersionRangeMismatch(
          from,
          to,
          manifest.fromVersion,
          manifest.toVersion,
        ),
      );
    }
  }

  // Migrations use the producer's fixed `patch` alias; literals and comments
  // must stay byte-for-byte intact, including snapshot values containing SQL.
  static final _migrationTokens = RegExp(
    r"""'(?:[^']|'')*'|--[^\r\n]*|/\*[\s\S]*?\*/|("(?:[^"]|"")*"|`(?:[^`]|``)*`|\[[^\]]*\]|[a-zA-Z_\u0080-\uFFFF][a-zA-Z_0-9$\u0080-\uFFFF]*)(\s*\.)?""",
  );

  String _migrationSql(String sql, String schema) {
    if (schema == 'patch') return sql;
    return sql.replaceAllMapped(_migrationTokens, (match) {
      final identifier = match[1]?.toLowerCase();
      if (match[2] != null &&
          const {
            'patch',
            '"patch"',
            '`patch`',
            '[patch]',
          }.contains(identifier)) {
        return '$schema${match[2]}';
      }
      return match[0]!;
    });
  }

  int _runMigrations(sqlite3.Database db, String s) {
    final result = db.select(
      'SELECT sql FROM $s.migrations ORDER BY version ASC',
    );
    var count = 0;
    for (final row in result) {
      db.execute(_migrationSql(row['sql'] as String, s));
      count++;
    }
    return count;
  }

  Map<String, int> _runUpserts(
    sqlite3.Database db,
    String s,
    Map<String, _ChunkPlan> plans,
    _ApplyProgress progress,
  ) {
    final counts = <String, int>{};
    for (final table in kPatchTablesInFkOrder) {
      final patchTable = 'upsert_${table.name}';
      if (!_hasTable(db, s, patchTable)) continue;
      final cols = _patchTableColumns(db, s, patchTable);
      if (cols.isEmpty) continue;

      final colsCsv = cols.map((c) => '"$c"').join(',');
      final pkCsv = table.primaryKey.map((c) => '"$c"').join(',');
      final nonPkCols = cols
          .where((c) => !table.primaryKey.contains(c))
          .toList();

      final String conflictClause;
      if (!table.updatable || nonPkCols.isEmpty) {
        conflictClause = 'ON CONFLICT($pkCsv) DO NOTHING';
      } else {
        final assignments = nonPkCols
            .map((c) => '"$c" = excluded."$c"')
            .join(',');
        // שורה זהה לא נכתבת. ההשוואה כמו ב-hash: typeof מבדיל 2 מ-2.0, ו-BINARY
        // עוקף COLLATE NOCASE של העמודה.
        final changed = nonPkCols
            .map(
              (c) =>
                  '"${table.name}"."$c" IS NOT excluded."$c" '
                  'COLLATE BINARY OR typeof("${table.name}"."$c") IS NOT '
                  'typeof(excluded."$c")',
            )
            .join(' OR ');
        conflictClause =
            'ON CONFLICT($pkCsv) DO UPDATE SET $assignments WHERE $changed';
      }

      final head =
          'INSERT INTO "${table.name}" ($colsCsv) '
          'SELECT $colsCsv FROM $s."$patchTable"';
      try {
        counts[table.name] = _runChunked(
          db,
          plan: plans[patchTable],
          progress: progress,
          // תנאי ה-rowid ממלא גם את תפקיד `WHERE true` — בלעדיו ה-parser
          // משייך את ON CONFLICT ל-SELECT ולא ל-INSERT.
          chunkSql: (range) => '$head WHERE $range $conflictClause',
          wholeSql: '$head WHERE true $conflictClause',
        );
      } on sqlite3.SqliteException catch (e) {
        // ה-ON CONFLICT מכוון ל-PK בלבד; ערך UNIQUE שעבר בין id-ים מתפוצץ כאן,
        // כי ה-upserts רצים לפני ה-deletes — ה-patch אינו מתאים למסד הזה.
        if (e.resultCode != _sqliteConstraint) rethrow;
        throw PatchApplyException(
          LibraryUpdaterMessages.current.patchUniqueConflictNeedsFullDownload(
            table.name,
            e.message,
          ),
          cause: e,
        );
      }
    }
    return counts;
  }

  Map<String, int> _runDeletes(
    sqlite3.Database db,
    String s,
    Map<String, _ChunkPlan> plans,
    _ApplyProgress progress,
  ) {
    final counts = <String, int>{};
    for (final table in kPatchTablesInFkOrder.reversed) {
      final patchTable = 'delete_${table.name}';
      if (!_hasTable(db, s, patchTable)) continue;
      if (table.primaryKey.isEmpty) continue;

      final pkCsv = table.primaryKey.map((c) => '"$c"').join(',');
      final keys = table.primaryKey.length == 1
          ? '"${table.primaryKey.first}"'
          : pkCsv;
      final target = table.primaryKey.length == 1 ? keys : '($pkCsv)';
      String sql(String where) =>
          'DELETE FROM "${table.name}" WHERE $target '
          'IN (SELECT $keys FROM $s."$patchTable"$where)';

      counts[table.name] = _runChunked(
        db,
        plan: plans[patchTable],
        progress: progress,
        chunkSql: (range) => sql(' WHERE $range'),
        wholeSql: sql(''),
      );
    }
    return counts;
  }

  /// מריץ [chunkSql] על מנות ה-rowid של [plan] ומחזיר את סך `updatedRows`.
  /// נופל ל-[wholeSql] כשלטבלת ה-patch אין rowid.
  int _runChunked(
    sqlite3.Database db, {
    required _ChunkPlan? plan,
    required _ApplyProgress progress,
    required String Function(String rowidRange) chunkSql,
    required String wholeSql,
  }) {
    final ranges = plan?.ranges;
    if (ranges == null) {
      db.execute(wholeSql);
      // נקרא לפני הדיווח — callback שיריץ SQL ידרוס את `updatedRows`.
      final updated = db.updatedRows;
      progress.advance(plan?.rows ?? 0);
      return updated;
    }
    var updated = 0;
    for (final r in ranges) {
      db.execute(chunkSql('rowid > ${r.lo} AND rowid <= ${r.hi}'));
      updated += db.updatedRows;
      progress.advance(r.rows);
    }
    return updated;
  }

  /// מתכנן מראש את מנות כל טבלאות ה-patch שיעובדו — אותם תנאי דילוג כמו
  /// ב-[_runUpserts] וב-[_runDeletes]. סכום השורות הוא `rowsTotal` של המד.
  Map<String, _ChunkPlan> _planPatchChunks(sqlite3.Database db, String s) {
    final plans = <String, _ChunkPlan>{};
    for (final table in kPatchTablesInFkOrder) {
      final upsertTable = 'upsert_${table.name}';
      if (_hasTable(db, s, upsertTable) &&
          _patchTableColumns(db, s, upsertTable).isNotEmpty) {
        plans[upsertTable] = _planChunks(db, s, upsertTable);
      }
      final deleteTable = 'delete_${table.name}';
      if (table.primaryKey.isNotEmpty && _hasTable(db, s, deleteTable)) {
        plans[deleteTable] = _planChunks(db, s, deleteTable);
      }
    }
    return plans;
  }

  /// גבולות המנות ומספר השורות במעבר יחיד על ה-rowid-ים: כל גבול מדלג
  /// [applyChunkSize] שורות, ורק שארית המנה האחרונה נספרת.
  _ChunkPlan _planChunks(sqlite3.Database db, String s, String patchTable) {
    if (!_patchTableHasRowid(db, s, patchTable)) {
      final row = db.select('SELECT count(*) AS c FROM $s."$patchTable"').first;
      return _ChunkPlan(row['c'] as int, null);
    }
    final bounds = db.select(
      'SELECT min(rowid) AS lo, max(rowid) AS hi FROM $s."$patchTable"',
    );
    final maxRowid = bounds.first['hi'];
    if (maxRowid is! int) return const _ChunkPlan(0, []);

    final ranges = <({int lo, int hi, int rows})>[];
    var rows = 0;
    var lo = (bounds.first['lo'] as int) - 1;
    while (true) {
      final boundary = _chunkBoundary(db, s, patchTable, lo);
      if (boundary == null) {
        final tail =
            db.select(
                  'SELECT count(*) AS c FROM $s."$patchTable" WHERE rowid > ?',
                  [lo],
                ).first['c']
                as int;
        if (tail > 0) ranges.add((lo: lo, hi: maxRowid, rows: tail));
        return _ChunkPlan(rows + tail, ranges);
      }
      ranges.add((lo: lo, hi: boundary, rows: applyChunkSize));
      rows += applyChunkSize;
      lo = boundary;
    }
  }

  /// ה-rowid של השורה ה-[applyChunkSize] אחרי [afterRowid], או null כשנותרו
  /// פחות שורות — סימן שזו המנה האחרונה.
  int? _chunkBoundary(
    sqlite3.Database db,
    String s,
    String patchTable,
    int afterRowid,
  ) {
    final rows = db.select(
      'SELECT rowid AS r FROM $s."$patchTable" WHERE rowid > ? ORDER BY rowid '
      'LIMIT 1 OFFSET ${applyChunkSize - 1}',
      [afterRowid],
    );
    return rows.isEmpty ? null : rows.first['r'] as int;
  }

  bool _patchTableHasRowid(sqlite3.Database db, String s, String patchTable) {
    try {
      db.select('SELECT rowid FROM $s."$patchTable" LIMIT 1');
      return true;
    } catch (_) {
      return false;
    }
  }

  /// temp_store=FILE: מיון ה-hash של version_line (בלי id) היה נשמר כולו
  /// בזיכרון, כי ה-build של sqlite3.dart מגדיר TEMP_STORE=2.
  void _tuneConnection(sqlite3.Database db, int cacheKib) {
    _setCacheSize(db, cacheKib);
    if (_sqliteHasTempDir()) db.execute('PRAGMA temp_store = FILE');
  }

  /// ב-Android אין לתהליך תיקיית temp ש-SQLite מוצא בעצמו; בלעדיה FILE נכשל
  /// ב-SQLITE_CANTOPEN בקובץ הזמני הראשון (מיון ה-hash, statement journal).
  static bool _sqliteHasTempDir() {
    if (!Platform.isAndroid || sqlite3.sqlite3.tempDirectory != null) {
      return true;
    }
    final env = Platform.environment;
    return (env['SQLITE_TMPDIR'] ?? env['TMPDIR'] ?? '').isNotEmpty;
  }

  void _setCacheSize(sqlite3.Database db, int kib) =>
      db.execute('PRAGMA cache_size = -$kib');

  /// מעתיק את `stat1_snapshot` של ה-patch ל-`sqlite_stat1`, כדי שלקוח דלתא
  /// יקבל את סטטיסטיקות המתכנן של ה-DB המלא. patch בלעדיה משאיר את הקיימות.
  void _applyStat1Snapshot(sqlite3.Database db, String s) {
    if (!_hasTable(db, s, kPatchStat1SnapshotTable)) return;
    // יוצר את sqlite_stat1 כשחסרה; CREATE TABLE על שם sqlite_* אסור.
    if (!_hasTable(db, 'main', 'sqlite_stat1')) {
      db.execute('ANALYZE main.sqlite_schema');
    }
    db.execute('DELETE FROM main.sqlite_stat1');
    db.execute(
      'INSERT INTO main.sqlite_stat1 (tbl, idx, stat) '
      'SELECT tbl, idx, stat FROM $s."$kPatchStat1SnapshotTable"',
    );
    // stat4 ישנה הייתה סותרת את stat1 שהוחלפה.
    if (_hasTable(db, 'main', 'sqlite_stat4')) {
      db.execute('DELETE FROM main.sqlite_stat4');
    }
  }

  /// אוסף את מזהי הספרים שתוכן האינדקס שלהם (כותרת/טקסט/הפניות TOC/מטא-דאטה)
  /// הושפע מה-patch.
  ///
  /// רץ אחרי ה-upserts ולפני ה-deletes, כך ששורות חדשות כבר ב-main ושורות
  /// שיימחקו עדיין בו — וכל מיפוי JOIN דרך main רואה את כולן. המיפוי נשען
  /// רק על עמודות ה-PK של טבלת ה-patch: עמודות אחרות (כמו bookId ב-line)
  /// אינן מובטחות ב-patch שמעדכן רק תת-קבוצה של עמודות.
  Set<int> _collectBooksTouched(
    sqlite3.Database db,
    String s,
    Set<int> booksIndexChanged,
  ) {
    final touched = <int>{...booksIndexChanged};
    // [joins] — טבלאות main שה-SQL עושה אליהן JOIN; אם אחת חסרה (סכמה ישנה
    // או DB חלקי בבדיקות) מדלגים במקום להפיל את ה-apply.
    void collect(
      String patchTable,
      String bookIdSql, {
      List<String> joins = const [],
    }) {
      if (!_hasTable(db, s, patchTable)) return;
      if (joins.any((t) => !_hasTable(db, 'main', t))) return;
      for (final row in db.select(bookIdSql)) {
        final id = row.values.first;
        if (id is int) touched.add(id);
      }
    }

    collect('delete_book', 'SELECT DISTINCT id FROM $s.delete_book');

    for (final op in const ['upsert', 'delete']) {
      collect(
        '${op}_line',
        'SELECT DISTINCT l.bookId FROM $s.${op}_line p '
            'JOIN main.line l ON l.id = p.id',
        joins: const ['line'],
      );
      // סכמה 6: תוכן השורה ב-line_content, באותו id של line.
      collect(
        '${op}_line_content',
        'SELECT DISTINCT l.bookId FROM $s.${op}_line_content p '
            'JOIN main.line l ON l.id = p.id',
        joins: const ['line'],
      );
      collect(
        '${op}_tocEntry',
        'SELECT DISTINCT t.bookId FROM $s.${op}_tocEntry p '
            'JOIN main.tocEntry t ON t.id = p.id',
        joins: const ['tocEntry'],
      );
      collect(
        '${op}_line_note',
        'SELECT DISTINCT l.bookId FROM $s.${op}_line_note p '
            'JOIN main.line l ON l.id = p.lineId',
        joins: const ['line'],
      );
      collect(
        '${op}_line_toc',
        'SELECT DISTINCT l.bookId FROM $s.${op}_line_toc p '
            'JOIN main.line l ON l.id = p.lineId',
        joins: const ['line'],
      );
      // טקסט TOC משותף בין ספרים — ממופה לכל מי שמפנה אליו, גם דרך alt-TOC
      collect(
        '${op}_tocText',
        'SELECT DISTINCT t.bookId FROM $s.${op}_tocText p '
            'JOIN main.tocEntry t ON t.textId = p.id',
        joins: const ['tocEntry'],
      );
      collect(
        '${op}_tocText',
        'SELECT DISTINCT s.bookId FROM $s.${op}_tocText p '
            'JOIN main.alt_toc_entry a ON a.textId = p.id '
            'JOIN main.alt_toc_structure s ON s.id = a.structureId',
        joins: const ['alt_toc_entry', 'alt_toc_structure'],
      );
      collect(
        '${op}_alt_toc_structure',
        'SELECT DISTINCT s.bookId FROM $s.${op}_alt_toc_structure p '
            'JOIN main.alt_toc_structure s ON s.id = p.id',
        joins: const ['alt_toc_structure'],
      );
      collect(
        '${op}_alt_toc_entry',
        'SELECT DISTINCT s.bookId FROM $s.${op}_alt_toc_entry p '
            'JOIN main.alt_toc_entry a ON a.id = p.id '
            'JOIN main.alt_toc_structure s ON s.id = a.structureId',
        joins: const ['alt_toc_entry', 'alt_toc_structure'],
      );
      collect(
        '${op}_line_alt_toc',
        'SELECT DISTINCT l.bookId FROM $s.${op}_line_alt_toc p '
            'JOIN main.line l ON l.id = p.lineId',
        joins: const ['line'],
      );
      // כאן bookId הוא חלק מה-PK — מובטח בשורות ה-patch, אפשר לקרוא ישירות
      for (final t in const ['book_author', 'book_topic', 'book_acronym']) {
        collect('${op}_$t', 'SELECT DISTINCT bookId FROM $s.${op}_$t');
      }
      // book_base_text — שני הצדדים (bookId וגם baseBookId) הם מזהי ספרים
      // שחלק מה-PK, ושינוי בכל אחד מהם נוגע לספר המתאים.
      collect(
        '${op}_book_base_text',
        'SELECT DISTINCT bookId FROM $s.${op}_book_base_text',
      );
      collect(
        '${op}_book_base_text',
        'SELECT DISTINCT baseBookId FROM $s.${op}_book_base_text',
      );
    }
    return touched;
  }

  /// ספרי `upsert_book` שהם חדשים או ששורתם משתנה בעמודה שאינה ב-
  /// [kBookDisplayOnlyColumns]; ההשוואה כמו ב-upsert (BINARY ו-typeof).
  Set<int> _collectBookRowsIndexChanged(sqlite3.Database db, String s) {
    if (!_hasTable(db, s, 'upsert_book')) return const {};
    if (!_hasTable(db, 'main', 'book')) {
      return {
        for (final row in db.select('SELECT id FROM $s.upsert_book'))
          if (row.values.first case final int id) id,
      };
    }
    final mainColumns = db
        .select('PRAGMA main.table_info("book")')
        .map((r) => r['name'] as String)
        .toSet();
    final compared = _patchTableColumns(
      db,
      s,
      'upsert_book',
    ).where((c) => c != 'id' && !kBookDisplayOnlyColumns.contains(c)).toList();
    // עמודה שאין ב-main (לא אמור לקרות אחרי ה-migrations) נחשבת שינוי.
    final differs = [
      'b.id IS NULL',
      for (final c in compared)
        if (!mainColumns.contains(c))
          '1'
        else
          'b."$c" IS NOT p."$c" COLLATE BINARY OR '
              'typeof(b."$c") IS NOT typeof(p."$c")',
    ].join(' OR ');
    return {
      for (final row in db.select(
        'SELECT p.id FROM $s.upsert_book p '
        'LEFT JOIN main.book b ON b.id = p.id WHERE $differs',
      ))
        if (row.values.first case final int id) id,
    };
  }

  int _countFkViolations(sqlite3.Database db) {
    return db.select('PRAGMA foreign_key_check').length;
  }

  bool _hasTable(sqlite3.Database db, String schema, String name) {
    final result = db.select(
      "SELECT 1 FROM $schema.sqlite_master WHERE type='table' AND name=? "
      'LIMIT 1',
      [name],
    );
    return result.isNotEmpty;
  }

  List<String> _patchTableColumns(sqlite3.Database db, String s, String name) {
    final result = db.select('PRAGMA $s.table_info("$name")');
    return result.map((r) => r['name'] as String).toList();
  }

  int? _readPatchMetaInt(sqlite3.Database db, String s, String key) {
    try {
      final result = db.select(
        'SELECT value FROM $s.patch_meta WHERE key = ? LIMIT 1',
        [key],
      );
      if (result.isEmpty) return null;
      return int.tryParse(result.first['value']?.toString() ?? '');
    } catch (_) {
      return null;
    }
  }

  int? _readSchemaMetaInt(
    sqlite3.Database db,
    String key, {
    required String schema,
  }) {
    try {
      final result = db.select(
        'SELECT value FROM $schema.schema_meta WHERE key = ? LIMIT 1',
        [key],
      );
      if (result.isEmpty) return null;
      return int.tryParse(result.first['value']?.toString() ?? '');
    } catch (_) {
      return null;
    }
  }
}
