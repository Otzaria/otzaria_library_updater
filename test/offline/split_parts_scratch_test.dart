import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';
import 'package:test/test.dart';

const _archive = 'seforim.db.zst';
String _partName(int i) => '$_archive.part-${i.toString().padLeft(3, '0')}';
String _hex(List<int> bytes) => sha256.convert(bytes).toString();

Uint8List _bytes(int length, int seed) => Uint8List.fromList(
  List.generate(length, (i) => (i * 31 + (i >> 7) + seed) & 0xff),
);

/// One release per tag, each holding a split full DB of its own.
class _Server {
  _Server({
    Map<String, List<int>> splits = const {
      'v5': [3000, 1200],
    },
    this.freeBytes,
    this.sameVolume,
  }) {
    var seed = 1;
    final releases = <Map<String, dynamic>>[];
    final bodies = <String, Uint8List>{};
    for (final (index, entry) in splits.entries.indexed) {
      final parts = [for (final n in entry.value) _bytes(n, seed++)];
      this.parts[entry.key] = parts;
      wholes[entry.key] = Uint8List.fromList([for (final x in parts) ...x]);
      final manifest = Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'schemaVersion': 1,
            'archive': _archive,
            'size': wholes[entry.key]!.length,
            'sha256': _hex(wholes[entry.key]!),
            'parts': [
              for (final (i, x) in parts.indexed)
                {'name': _partName(i), 'size': x.length, 'sha256': _hex(x)},
            ],
          }),
        ),
      );
      final named = {
        for (final (i, x) in parts.indexed) _partName(i): x,
        '$_archive.manifest.json': manifest,
      };
      for (final e in named.entries) {
        bodies['${entry.key}/${e.key}'] = e.value;
      }
      releases.add({
        'tag_name': entry.key,
        'prerelease': false,
        'draft': false,
        'published_at': '2026-0${9 - index}-01T00:00:00Z',
        'assets': [
          for (final e in named.entries)
            {
              'name': e.key,
              'browser_download_url':
                  'https://example.test/${entry.key}/${e.key}',
              'size': e.value.length,
              'digest': 'sha256:${_hex(e.value)}',
            },
        ],
      });
    }
    client = MockClient.streaming((request, _) async {
      if (request.url.host == 'api.github.com') {
        final body = utf8.encode(
          jsonEncode(
            request.url.queryParameters['page'] == '1' ? releases : [],
          ),
        );
        return http.StreamedResponse(Stream.value(body), 200);
      }
      final segments = request.url.pathSegments;
      final key = '${segments[segments.length - 2]}/${segments.last}';
      fetched.add(key);
      final body = bodies[key]!;
      return http.StreamedResponse(
        Stream.value(body),
        200,
        contentLength: body.length,
      );
    });
  }

  final parts = <String, List<Uint8List>>{};
  final wholes = <String, Uint8List>{};
  final int? Function(String path)? freeBytes;
  final bool? Function(String first, String second)? sameVolume;
  late final http.Client client;
  final fetched = <String>[];

  List<String> get fetchedParts =>
      fetched.where((n) => n.contains('.part-')).toList();

  LibraryMirrorExporter exporter() => LibraryMirrorExporter(
    supportedDbSchemaVersion: kSupportedDbSchemaVersion,
    client: GithubLibraryReleaseClient(httpClient: client),
    httpClient: client,
    freeBytesFor: freeBytes ?? (_) => null,
    sameVolume: sameVolume ?? (_, _) => false,
  );
}

void main() {
  late Directory root;
  late String destDir;
  late String scratch;

  setUp(() {
    root = Directory.systemTemp.createTempSync('split_scratch');
    destDir = p.join(root.path, 'usb', 'mirror');
    scratch = p.join(root.path, 'fast', 'scratch');
  });
  tearDown(() => root.deleteSync(recursive: true));

  String finalPath([String tag = 'v5']) =>
      p.join(destDir, 'assets', tag, _archive);
  String stageDir([String tag = 'v5']) =>
      LibraryMirrorExporter.splitPartsDir(finalPath(tag));
  File sidecar([String tag = 'v5']) =>
      File(PatchDownloader.resumeSidecarPath(finalPath(tag)));

  /// Files under [dir] other than the empty `.lock` files that stay by design.
  List<String> leftovers(String dir) => [
    if (Directory(dir).existsSync())
      for (final e in Directory(dir).listSync(recursive: true))
        if (e is File && !e.path.endsWith('.lock')) e.path,
  ];

  _Server serve({
    Map<String, List<int>> splits = const {
      'v5': [3000, 1200],
    },
    int? Function(String path)? freeBytes,
    bool? Function(String first, String second)? sameVolume,
  }) {
    final server = _Server(
      splits: splits,
      freeBytes: freeBytes,
      sameVolume: sameVolume,
    );
    addTearDown(server.client.close);
    return server;
  }

  Future<bool> run(
    _Server server, {
    String? scratchDir,
    bool Function()? isCancelled,
    void Function(String)? onStage,
  }) async {
    final exporter = server.exporter();
    try {
      return await exporter.export(
        destDir: destDir,
        partsScratchDir: scratchDir,
        isCancelled: isCancelled,
        onStage: onStage,
      );
    } finally {
      exporter.dispose();
    }
  }

  /// Cancels at the first assembly stage, leaving verified parts behind.
  Future<void> interruptedAtJoin(_Server server, {String? scratchDir}) async {
    var cancelled = false;
    await expectLater(
      run(
        server,
        scratchDir: scratchDir,
        onStage: (s) => cancelled = s.contains('מרכיב') || cancelled,
        isCancelled: () => cancelled,
      ),
      throwsA(isA<StateError>()),
    );
  }

  String releasesJson() => File(
    p.join(destDir, 'releases.json'),
  ).readAsStringSync().replaceAll(RegExp(r'"exportedAt":"[^"]*"'), '');

  test('without the parameter the layout is unchanged', () async {
    final server = serve();
    expect(await run(server), isTrue);

    expect(File(finalPath()).readAsBytesSync(), server.wholes['v5']);
    expect(sidecar().readAsStringSync(), startsWith('split:'));
    expect(leftovers(stageDir()), isEmpty);
    expect(
      Directory(stageDir()).listSync().map((e) => p.basename(e.path)),
      unorderedEquals(['${_partName(0)}.lock', '${_partName(1)}.lock']),
    );
    expect(server.fetchedParts, hasLength(2));
    final mirrored = await LocalMirrorLibraryReleaseClient(
      mirrorDir: destDir,
    ).fetchReleases();
    expect(mirrored.single.assets.map((a) => a.name), [_archive]);
    expect(mirrored.single.fullDbAsset!.split, isNull);
  });

  test(
    'with a scratch the mirror holds the same files and releases.json',
    () async {
      final plain = serve();
      await run(plain);
      final expectedBytes = File(finalPath()).readAsBytesSync();
      final expectedMark = sidecar().readAsStringSync().split('\n').first;
      final expectedReleases = releasesJson();
      root.deleteSync(recursive: true);
      root.createSync(recursive: true);

      final server = serve();
      expect(await run(server, scratchDir: scratch), isTrue);
      expect(File(finalPath()).readAsBytesSync(), expectedBytes);
      expect(sidecar().readAsStringSync().split('\n').first, expectedMark);
      expect(releasesJson(), expectedReleases);
      expect(Directory(stageDir()).existsSync(), isFalse);
      expect(leftovers(scratch), isEmpty);
    },
  );

  test('a scratch without room falls back to the output drive', () async {
    final server = serve(
      freeBytes: (path) => path.startsWith(scratch) ? 100 : null,
    );
    expect(await run(server, scratchDir: scratch), isTrue);
    expect(File(finalPath()).readAsBytesSync(), server.wholes['v5']);
    expect(leftovers(scratch), isEmpty);
  });

  test(
    'a scratch with just enough room uses the actual segment budget',
    () async {
      final probe = serve();
      final room =
          probe.wholes['v5']!.length + DiskSpaceProbe.defaultHeadroomBytes + 1;
      final server = serve(
        freeBytes: (path) => path.startsWith(scratch) ? room : null,
      );
      await interruptedAtJoin(server, scratchDir: scratch);
      expect(leftovers(scratch), hasLength(4));
      expect(File(finalPath()).existsSync(), isFalse);
    },
  );

  test(
    'different volumes with equal free bytes are budgeted separately',
    () async {
      final probe = serve();
      final room =
          probe.wholes['v5']!.length + DiskSpaceProbe.defaultHeadroomBytes + 1;
      final server = serve(freeBytes: (_) => room);
      expect(await run(server, scratchDir: scratch), isTrue);
      expect(File(finalPath()).readAsBytesSync(), server.wholes['v5']);
    },
  );

  test(
    'a scratch on the output volume is charged together with the output',
    () async {
      final probe = serve();
      // Enough for the scratch decision (parts + largest), not parts + output.
      final room =
          probe.wholes['v5']!.length +
          probe.parts['v5']!.first.length +
          DiskSpaceProbe.defaultHeadroomBytes +
          1;
      var calls = 0;
      final server = serve(
        // Background writes can change consecutive readings on one volume.
        freeBytes: (_) => room - calls++,
        sameVolume: (_, _) => true,
      );
      await expectLater(
        run(server, scratchDir: p.join(destDir, '.scratch')),
        throwsA(isA<StateError>()),
      );
      expect(server.fetchedParts, isEmpty);
    },
  );

  test('a scratch that cannot be created or written falls back', () async {
    File(scratch)
      ..createSync(recursive: true)
      ..writeAsStringSync('in the way');
    final server = serve();
    expect(await run(server, scratchDir: scratch), isTrue);
    expect(File(finalPath()).readAsBytesSync(), server.wholes['v5']);
    expect(File(scratch).readAsStringSync(), 'in the way');
  });

  test(
    'an unwritable cached parts directory falls back',
    () async {
      final server = serve();
      await interruptedAtJoin(server, scratchDir: scratch);
      final dir = Directory(scratch).listSync().single.path;
      expect(Process.runSync('chmod', ['555', dir]).exitCode, 0);
      addTearDown(() => Process.runSync('chmod', ['755', dir]));
      server.fetched.clear();
      expect(await run(server, scratchDir: scratch), isTrue);
      expect(File(finalPath()).readAsBytesSync(), server.wholes['v5']);
      expect(server.fetchedParts, hasLength(2));
    },
    skip:
        Platform.isWindows ||
            (Process.runSync('id', ['-u']).stdout as String).trim() == '0'
        ? 'permissions are not enforced here (Windows or root)'
        : null,
  );

  test(
    'a read-only scratch directory falls back',
    () async {
      Directory(scratch).createSync(recursive: true);
      expect(Process.runSync('chmod', ['555', scratch]).exitCode, 0);
      addTearDown(() => Process.runSync('chmod', ['755', scratch]));
      final server = serve();
      expect(await run(server, scratchDir: scratch), isTrue);
      expect(File(finalPath()).readAsBytesSync(), server.wholes['v5']);
      expect(Directory(scratch).listSync(), isEmpty);
    },
    skip:
        Platform.isWindows ||
            (Process.runSync('id', ['-u']).stdout as String).trim() == '0'
        ? 'permissions are not enforced here (Windows or root)'
        : null,
  );

  test('cancelling mid-join leaves no output or staging file, keeps the parts, '
      'and the next run only joins', () async {
    final server = serve(
      splits: {
        'v5': [3000000, 1500000],
      },
    );
    var cancelled = false;
    var stages = 0;
    await expectLater(
      run(
        server,
        scratchDir: scratch,
        onStage: (s) {
          if (s.contains('מרכיב') && ++stages == 5) cancelled = true;
        },
        isCancelled: () => cancelled,
      ),
      throwsA(isA<StateError>()),
    );
    expect(File(finalPath()).existsSync(), isFalse);
    expect(Directory(stageDir()).existsSync(), isFalse);
    // Two parts and their resume files.
    expect(leftovers(scratch), hasLength(4));

    server.fetched.clear();
    expect(await run(server, scratchDir: scratch), isTrue);
    expect(server.fetchedParts, isEmpty);
    expect(File(finalPath()).readAsBytesSync(), server.wholes['v5']);
    expect(leftovers(scratch), isEmpty);
  });

  test(
    'a part damaged in the scratch is removed and only it is fetched again',
    () async {
      final server = serve();
      await interruptedAtJoin(server, scratchDir: scratch);
      final dir = Directory(scratch).listSync().single.path;
      final damaged = File(p.join(dir, _partName(0)));
      final modified = damaged.lastModifiedSync();
      damaged.writeAsBytesSync(Uint8List(damaged.lengthSync())..[3] = 9);
      damaged.setLastModifiedSync(modified);
      server.fetched.clear();

      await expectLater(
        run(server, scratchDir: scratch),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            LibraryUpdaterMessages.current.exportSplitPartCorrupted(
              _archive,
              _partName(0),
            ),
          ),
        ),
      );
      expect(damaged.existsSync(), isFalse);
      expect(File(p.join(dir, _partName(1))).existsSync(), isTrue);
      expect(File(finalPath()).existsSync(), isFalse);
      expect(Directory(stageDir()).existsSync(), isFalse);

      expect(await run(server, scratchDir: scratch), isTrue);
      expect(server.fetchedParts, ['v5/${_partName(0)}']);
      expect(File(finalPath()).readAsBytesSync(), server.wholes['v5']);
    },
  );

  // export() mirrors a single full DB, so two splits never meet in one run;
  // what can meet is a leftover from an earlier release in the same scratch.
  test(
    'a leftover split of another release does not mix with the new one',
    () async {
      final old = serve(
        splits: {
          'v4': [2500, 900],
        },
      );
      await interruptedAtJoin(old, scratchDir: scratch);
      expect(
        Directory(scratch).listSync().whereType<Directory>(),
        hasLength(1),
      );

      final server = serve();
      expect(await run(server, scratchDir: scratch), isTrue);
      expect(File(finalPath()).readAsBytesSync(), server.wholes['v5']);
      expect(server.fetchedParts, hasLength(2));
      expect(File(finalPath('v4')).existsSync(), isFalse);
      // Only the finished release's parts are cleaned; the other stays intact.
      expect(leftovers(scratch), hasLength(4));
    },
  );

  group('scratchKey on Windows paths', () {
    final win = p.Context(style: p.Style.windows, current: r'C:\work');

    test('ignores drive-letter case, separators and letter case', () {
      final key = LibraryMirrorExporter.scratchKey(
        r'C:\Mirror\assets\v5\seforim.db.zst',
        context: win,
      );
      expect(
        LibraryMirrorExporter.scratchKey(
          r'c:\mirror\assets\v5\seforim.db.zst',
          context: win,
        ),
        key,
      );
      expect(
        LibraryMirrorExporter.scratchKey(
          'C:/Mirror/assets/v5/seforim.db.zst',
          context: win,
        ),
        key,
      );
      expect(
        LibraryMirrorExporter.scratchKey(
          r'C:\Mirror\assets\.\v5\seforim.db.zst',
          context: win,
        ),
        key,
      );
    });

    test('distinguishes different outputs and keeps Hebrew paths stable', () {
      final a = LibraryMirrorExporter.scratchKey(
        r'E:\מראה\assets\v5\a.zst',
        context: win,
      );
      expect(a, hasLength(16));
      expect(
        LibraryMirrorExporter.scratchKey(
          r'E:\מראה\assets\v5\a.zst',
          context: win,
        ),
        a,
      );
      expect(
        LibraryMirrorExporter.scratchKey(
          r'E:\מראה\assets\v6\a.zst',
          context: win,
        ),
        isNot(a),
      );
    });

    test('stays case-sensitive on POSIX', () {
      final posix = p.Context(style: p.Style.posix, current: '/work');
      expect(
        LibraryMirrorExporter.scratchKey('/m/A.zst', context: posix),
        isNot(LibraryMirrorExporter.scratchKey('/m/a.zst', context: posix)),
      );
    });
  });
}
