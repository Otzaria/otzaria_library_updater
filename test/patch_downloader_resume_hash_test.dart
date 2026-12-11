import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:seforim_library_updater/seforim_library_updater.dart';
import 'package:test/test.dart';

/// Control only reads of the resumable file. HTTP chunks really reach disk.
final class _ReadOverrides extends IOOverrides {
  _ReadOverrides(this.path, this.read);
  final String path;
  final Stream<List<int>> Function(File, int?, int?) read;

  @override
  File createFile(String path) {
    final real = super.createFile(path);
    return path == this.path ? _ReadFile(real, this) : real;
  }
}

class _ReadFile implements File {
  _ReadFile(this.real, this.overrides);
  final File real;
  final _ReadOverrides overrides;

  @override
  String get path => real.path;
  @override
  Future<bool> exists() => real.exists();
  @override
  bool existsSync() => real.existsSync();
  @override
  Future<int> length() => real.length();
  @override
  int lengthSync() => real.lengthSync();
  @override
  FileStat statSync() => real.statSync();
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      real.delete(recursive: recursive);
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) =>
      real.open(mode: mode);
  @override
  Stream<List<int>> openRead([int? start, int? end]) =>
      overrides.read(real, start, end);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  const prefix = [11, 12, 13];
  const tail = [14, 15, 16, 17];
  final full = [...prefix, ...tail];
  late Directory tmp;
  late File dest;
  late StreamController<List<int>> body;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('resume_hash');
    dest = File('${tmp.path}/asset')..writeAsBytesSync(prefix);
    File('${dest.path}.resume').writeAsStringSync('version\n"strong"');
    body = StreamController<List<int>>();
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Future<void> run({
    required Stream<List<int>> Function(File, int?, int?) read,
    void Function(int, int)? onVerify,
    void Function(int, int?)? onDownload,
    bool Function()? isCancelled,
  }) {
    final downloader = PatchDownloader(
      httpClient: MockClient.streaming((request, _) async {
        expect(request.headers['Range'], 'bytes=3-');
        return http.StreamedResponse(
          body.stream,
          206,
          contentLength: tail.length,
          headers: {'content-range': 'bytes 3-6/7'},
        );
      }),
      decompress: (_) async => null,
      networkRetryDelays: const [],
      stallTimeout: const Duration(hours: 1),
    );
    addTearDown(downloader.dispose);
    return IOOverrides.runWithIOOverrides(
      () => downloader.downloadToFile(
        url: 'https://example.test/asset',
        destPath: dest.path,
        expectedSize: full.length,
        expectedSha256: sha256.convert(full).toString(),
        resumeToken: 'version',
        onVerifyProgress: onVerify,
        onProgress: onDownload,
        isCancelled: isCancelled,
      ),
      _ReadOverrides(dest.path, read),
    ).timeout(const Duration(seconds: 5));
  }

  test(
    'hashes only bytes downloaded during prefix verification a second time',
    () async {
      final waitingPrefix = StreamController<List<int>>();
      final reads = <(int?, int?)>[];
      final events = <String>[];
      body.add(tail.sublist(0, 2));
      await run(
        read: (file, start, end) {
          reads.add((start, end));
          if (start == 0) return waitingPrefix.stream;
          body.add(tail.sublist(2));
          unawaited(body.close());
          return file.openRead(start, end);
        },
        onVerify: (done, _) => events.add('verify $done'),
        onDownload: (done, _) {
          events.add('download $done');
          if (done == 5) {
            expect(dest.readAsBytesSync(), full.sublist(0, 5));
            waitingPrefix.add(prefix);
            unawaited(waitingPrefix.close());
          }
        },
      );
      expect(reads, [(0, 3), (3, 5)]);
      expect(events, ['verify 0', 'download 5', 'download 7']);
      expect(dest.readAsBytesSync(), full);
    },
  );

  test(
    'a prefix verified before the first network bytes needs no tail read',
    () async {
      final reads = <(int?, int?)>[];
      await run(
        read: (file, start, end) {
          reads.add((start, end));
          return file.openRead(start, end);
        },
        onVerify: (done, total) {
          if (done == total) {
            body.add(tail);
            unawaited(body.close());
          }
        },
      );
      expect(reads, [(0, 3)]);
      expect(dest.readAsBytesSync(), full);
    },
  );

  test(
    'split part verification remains visible with no download listener',
    () async {
      final hash = sha256.convert(full).toString();
      final part = SplitAssetPart(
        name: 'p0',
        size: full.length,
        sha256: hash,
        downloadUrl: 'https://example.test/p0',
      );
      final split = SplitAsset(
        archive: 'asset',
        size: full.length,
        sha256: hash,
        manifestName: 'split.json',
        parts: [part],
      );
      final path = PatchDownloader.splitPartPath(dest.path, 0);
      final partFile = File(path)..writeAsBytesSync(prefix);
      File('$path.resume').writeAsStringSync('version|p0|$hash\n"strong"');
      final waitingPrefix = StreamController<List<int>>();
      final prefixOpened = Completer<void>();
      final downloader = PatchDownloader(
        httpClient: MockClient.streaming(
          (request, _) async => http.StreamedResponse(
            body.stream,
            206,
            contentLength: tail.length,
            headers: {'content-range': 'bytes 3-6/7'},
          ),
        ),
        decompress: (_) async => null,
      );
      addTearDown(downloader.dispose);
      body.add(tail.sublist(0, 2));
      final reads = _ReadOverrides(path, (file, start, end) {
        if (start == 0) {
          prefixOpened.complete();
          return waitingPrefix.stream;
        }
        return file.openRead(start, end);
      });
      final verified = <int>[];
      final result = IOOverrides.runWithIOOverrides(
        () => downloader.downloadSplitToFile(
          split: split,
          destPath: dest.path,
          resumeToken: 'version',
          onVerifyProgress: (done, total) {
            expect(total, full.length);
            verified.add(done);
            if (done == prefix.length) {
              body.add(tail.sublist(2));
              unawaited(body.close());
            }
          },
        ),
        reads,
      );
      await prefixOpened.future.timeout(const Duration(seconds: 5));
      await (() async {
        while (await partFile.length() < 5) {
          await Future<void>.delayed(Duration.zero);
        }
      })().timeout(const Duration(seconds: 5));
      waitingPrefix.add(prefix);
      unawaited(waitingPrefix.close());
      await result.timeout(const Duration(seconds: 5));
      expect(verified, contains(prefix.length));
      expect(dest.readAsBytesSync(), full);
    },
  );

  for (final cancel in [false, true]) {
    test(
      'stalled network is released on prefix callback failure or cancellation: $cancel',
      () async {
        var cancelled = false;
        final failure = StateError('verification callback');
        await expectLater(
          run(
            read: (file, start, end) => file.openRead(start, end),
            onVerify: (done, _) {
              if (cancel) {
                cancelled = true;
              } else {
                throw failure;
              }
            },
            isCancelled: () => cancelled,
          ),
          throwsA(cancel ? isA<PatchDownloadCancelled>() : same(failure)),
        );
        expect(body.hasListener, isFalse);
        expect(dest.readAsBytesSync(), prefix);
      },
    );
  }

  test(
    'a failed network stream releases the blocked prefix reader immediately',
    () async {
      final waitingPrefix = StreamController<List<int>>();
      final failure = StateError('body failed');
      body.addError(failure);
      await expectLater(
        run(read: (_, _, _) => waitingPrefix.stream),
        throwsA(same(failure)),
      );
      expect(waitingPrefix.hasListener, isFalse);
      expect(body.hasListener, isFalse);
      expect(dest.readAsBytesSync(), prefix);
    },
  );
}
