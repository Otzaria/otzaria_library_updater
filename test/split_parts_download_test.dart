import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:seforim_library_updater/src/models/split_asset.dart';
import 'package:seforim_library_updater/src/services/patch_downloader.dart';
import 'package:test/test.dart';

const _archive = 'seforim-schema7.db.zst';

String _sha(List<int> bytes) => sha256.convert(bytes).toString();

/// ארכיון של 50 בייטים בשלושה חלקים (20+20+10), בצורת split_release_asset.sh.
final Uint8List _full = Uint8List.fromList(List.generate(50, (i) => i * 7));
final List<Uint8List> _parts = [
  Uint8List.sublistView(_full, 0, 20),
  Uint8List.sublistView(_full, 20, 40),
  Uint8List.sublistView(_full, 40),
];

String _partName(int i) => '$_archive.part-${i.toString().padLeft(3, '0')}';

SplitAsset _split() => SplitAsset(
  archive: _archive,
  size: _full.length,
  sha256: _sha(_full),
  manifestName: '$_archive.manifest.json',
  parts: [
    for (var i = 0; i < _parts.length; i++)
      SplitAssetPart(
        name: _partName(i),
        size: _parts[i].length,
        sha256: _sha(_parts[i]),
        downloadUrl: 'https://x/${_partName(i)}',
      ),
  ],
);

void main() {
  late Directory tmp;
  late String dest;
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('split_parts_test');
    dest = '${tmp.path}/seforim.db.zst';
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  PatchDownloader server(
    List<int> requestedParts, {
    Map<int, Uint8List> bodies = const {},
  }) => PatchDownloader(
    decompress: (c) async => c,
    networkRetryDelays: const [],
    httpClient: MockClient.streaming((request, _) async {
      final index = int.parse(request.url.path.split('part-').last);
      requestedParts.add(index);
      final body = bodies[index] ?? _parts[index];
      return http.StreamedResponse(
        Stream.value(body),
        200,
        contentLength: body.length,
        headers: {'etag': '"p$index"'},
      );
    }),
  );

  List<int> concat(List<String> paths) => [
    for (final path in paths) ...File(path).readAsBytesSync(),
  ];

  List<String> names() =>
      tmp.listSync().map((e) => e.uri.pathSegments.last).toList()..sort();

  group('PatchDownloader.downloadSplitParts', () {
    test('מחזיר את החלקים המאומתים לפי הסדר, בלי ארכיון מחובר', () async {
      final requested = <int>[];
      final progress = <int>[];
      final paths = await server(requested).downloadSplitParts(
        split: _split(),
        destPath: dest,
        resumeToken: 'v44',
        onProgress: (downloaded, total) {
          expect(total, 50);
          progress.add(downloaded);
        },
      );
      expect(paths, [
        for (var i = 0; i < 3; i++) PatchDownloader.splitPartPath(dest, i),
      ]);
      expect(concat(paths), _full);
      expect(requested, [0, 1, 2]);
      expect(progress.last, 50);
      expect(File(dest).existsSync(), isFalse);
      expect(File('$dest.joining').existsSync(), isFalse);
    });

    test('ריצה שנייה מאמצת את החלקים המאומתים בלי רשת', () async {
      await server(
        [],
      ).downloadSplitParts(split: _split(), destPath: dest, resumeToken: 'v44');
      final requested = <int>[];
      final paths = await server(
        requested,
      ).downloadSplitParts(split: _split(), destPath: dest, resumeToken: 'v44');
      expect(requested, isEmpty);
      expect(concat(paths), _full);
    });

    test('ארכיון מחובר מגרסה קודמת מאומץ ומוחזר לבדו', () async {
      await server([]).downloadSplitToFile(
        split: _split(),
        destPath: dest,
        resumeToken: 'v44',
      );
      final requested = <int>[];
      final paths = await server(
        requested,
      ).downloadSplitParts(split: _split(), destPath: dest, resumeToken: 'v44');
      expect(requested, isEmpty);
      expect(paths, [dest]);
      expect(File(dest).readAsBytesSync(), _full);
    });

    test('ארכיון מחובר שאינו מאומת נמחק והחלקים יורדים', () async {
      File(dest).writeAsBytesSync(List.filled(50, 1));
      File('$dest.resume').writeAsStringSync('v44|joined:${_sha(_full)}');
      final requested = <int>[];
      final paths = await server(
        requested,
      ).downloadSplitParts(split: _split(), destPath: dest, resumeToken: 'v44');
      expect(requested, [0, 1, 2]);
      expect(concat(paths), _full);
      expect(File(dest).existsSync(), isFalse);
      expect(File('$dest.resume').existsSync(), isFalse);
    });

    test('חלק פגום → נכשל, החלק נמחק והתקין נשמר', () async {
      await expectLater(
        server(
          [],
          bodies: {1: Uint8List.fromList(List.filled(20, 9))},
        ).downloadSplitParts(
          split: _split(),
          destPath: dest,
          resumeToken: 'v44',
        ),
        throwsA(isA<PatchDownloadException>()),
      );
      expect(
        File(PatchDownloader.splitPartPath(dest, 1)).existsSync(),
        isFalse,
      );
      expect(File(PatchDownloader.splitPartPath(dest, 0)).existsSync(), isTrue);
    });

    test('ביטול באמצע → PatchDownloadCancelled, החלקים שירדו נשמרים', () async {
      final requested = <int>[];
      await expectLater(
        server(requested).downloadSplitParts(
          split: _split(),
          destPath: dest,
          resumeToken: 'v44',
          isCancelled: () => requested.length >= 2,
        ),
        throwsA(isA<PatchDownloadCancelled>()),
      );
      expect(
        File(PatchDownloader.splitPartPath(dest, 0)).readAsBytesSync(),
        _parts[0],
      );
      final again = <int>[];
      final paths = await server(
        again,
      ).downloadSplitParts(split: _split(), destPath: dest, resumeToken: 'v44');
      expect(again, isNot(contains(0)));
      expect(concat(paths), _full);
    });
  });

  group('PatchDownloader.invalidateSplitParts', () {
    test('שומר את הבתים, מוחק את הסימונים; רק חלק שהשתנה יורד שוב', () async {
      final paths = await server(
        [],
      ).downloadSplitParts(split: _split(), destPath: dest, resumeToken: 'v44');
      // שינוי בדיסק באותו גודל: סימון האימות עלול עדיין להתאים (זמן גס).
      File(paths[1]).writeAsBytesSync(List.filled(20, 5));
      await PatchDownloader.invalidateSplitParts(dest);
      for (final path in paths) {
        expect(File(path).existsSync(), isTrue);
        expect(
          File(PatchDownloader.resumeSidecarPath(path)).existsSync(),
          isFalse,
        );
      }
      final requested = <int>[];
      final again = await server(
        requested,
      ).downloadSplitParts(split: _split(), destPath: dest, resumeToken: 'v44');
      expect(requested, [1]);
      expect(concat(again), _full);
    });

    test('ארכיון מחובר שאומץ נמחק עם ה-sidecar שלו', () async {
      await server([]).downloadSplitToFile(
        split: _split(),
        destPath: dest,
        resumeToken: 'v44',
      );
      await PatchDownloader.invalidateSplitParts(dest);
      expect(File(dest).existsSync(), isFalse);
      expect(File('$dest.resume').existsSync(), isFalse);
    });
  });

  test('deleteSplitDownload משאיר רק את קובצי הנעילה', () async {
    await server(
      [],
    ).downloadSplitParts(split: _split(), destPath: dest, resumeToken: 'v44');
    File('$dest.joining').writeAsBytesSync([1]);
    await PatchDownloader.deleteSplitDownload(dest);
    expect(names().where((n) => !n.endsWith('.lock')), isEmpty);
  });

  for (final cleanup in {
    'invalidateSplitParts': PatchDownloader.invalidateSplitParts,
    'deleteSplitDownload': PatchDownloader.deleteSplitDownload,
  }.entries) {
    for (final joined in [false, true]) {
      test('${cleanup.key} rejects an active ${joined ? 'joined' : 'parts'} '
          'download without changing its files', () async {
        final secondPartStarted = Completer<void>();
        final finishSecondPart = Completer<void>();
        final downloader = PatchDownloader(
          decompress: (c) async => c,
          networkRetryDelays: const [],
          httpClient: MockClient.streaming((request, _) async {
            final index = int.parse(request.url.path.split('part-').last);
            if (index == 1) {
              secondPartStarted.complete();
              await finishSecondPart.future;
            }
            return http.StreamedResponse(
              Stream.value(_parts[index]),
              200,
              contentLength: _parts[index].length,
              headers: {'etag': '"p$index"'},
            );
          }),
        );
        final operation = joined
            ? downloader.downloadSplitToFile(
                split: _split(),
                destPath: dest,
                resumeToken: 'v44',
              )
            : downloader.downloadSplitParts(
                split: _split(),
                destPath: dest,
                resumeToken: 'v44',
              );
        // Attach an error handler immediately, including on assertion failure.
        final finished = operation.then<Object?>((value) => value);
        await secondPartStarted.future;
        final before = {
          for (final entity in tmp.listSync().whereType<File>())
            entity.path: entity.readAsBytesSync(),
        };
        try {
          await expectLater(
            cleanup.value(dest),
            throwsA(isA<PatchDownloadException>()),
          );
          for (final entry in before.entries) {
            expect(File(entry.key).readAsBytesSync(), entry.value);
          }
        } finally {
          finishSecondPart.complete();
          await finished;
          downloader.dispose();
        }
        expect(
          joined
              ? File(dest).readAsBytesSync()
              : concat([
                  for (var i = 0; i < 3; i++)
                    PatchDownloader.splitPartPath(dest, i),
                ]),
          _full,
        );
        // The cleanup call releases its lock, too.
        await cleanup.value(dest);
      });
    }

    test(
      '${cleanup.key} is harmless after the download directory is gone',
      () async {
        await cleanup.value('${tmp.path}/missing/archive.zst');
        expect(Directory('${tmp.path}/missing').existsSync(), isFalse);
      },
    );
  }

  test('deleteSplitDownload removes orphaned segmented parts, retaining locks '
      'and unrelated files', () async {
    final orphan = PatchDownloader.splitPartPath(dest, 7);
    for (final suffix in [
      '.resume',
      '.segments',
      '.segments.tmp',
      '.seg-1',
      '.seg-2',
      '.lock',
    ]) {
      File('$orphan$suffix').writeAsStringSync('leftover');
    }
    final other = File('$dest.other.part-007.seg-1')..writeAsStringSync('keep');
    await PatchDownloader.deleteSplitDownload(dest);
    expect(
      names(),
      containsAll([
        '${orphan.split('/').last}.lock',
        other.uri.pathSegments.last,
      ]),
    );
    expect(names().where((n) => !n.endsWith('.lock')), [
      other.uri.pathSegments.last,
    ]);
  });

  test('invalidateSplitParts removes orphaned verification sidecars', () async {
    final orphan = PatchDownloader.splitPartPath(dest, 7);
    File('$orphan.resume').writeAsStringSync('old verification marker');
    await PatchDownloader.invalidateSplitParts(dest);
    expect(File('$orphan.resume').existsSync(), isFalse);
  });
}
