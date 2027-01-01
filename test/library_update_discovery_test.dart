import 'dart:convert';

import 'package:test/test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:seforim_library_updater/src/models/library_release.dart';
import 'package:seforim_library_updater/src/models/library_update_plan.dart';
import 'package:seforim_library_updater/src/services/github_library_release_client.dart';
import 'package:seforim_library_updater/src/services/library_update_discovery.dart';
import 'package:seforim_library_updater/src/services/library_update_planner.dart';

LibraryRelease _release({
  required String tag,
  bool prerelease = false,
  bool draft = false,
  List<String> assetNames = const [],
}) {
  return LibraryRelease(
    tag: tag,
    isPrerelease: prerelease,
    isDraft: draft,
    publishedAt: null,
    assets: assetNames
        .map((n) =>
            ReleaseAsset(name: n, downloadUrl: 'https://x/$tag/$n', size: 100))
        .toList(),
  );
}

/// בונה manifest JSON עבור patch from→to.
String _manifestJson(int from, int to) => jsonEncode({
      'fromVersion': from,
      'toVersion': to,
      'fromSchemaVersion': 1,
      'toSchemaVersion': 1,
      'fromContentHash': 'hash$from',
      'toContentHash': 'hash$to',
      'patchFiles': [
        {
          'file': 'patch-v$from-v$to.db.zst',
          'compression': 'zstd',
          'sha256': 'c',
          'size': (to - from) * 1000,
          'uncompressedSha256': 'u',
          'uncompressedSize': (to - from) * 2000,
        }
      ],
    });

void main() {
  group('eligibleReleases', () {
    test('מתעלם מ-draft תמיד', () {
      final result = LibraryUpdateDiscovery.eligibleReleases(
        [
          _release(tag: 'v3'),
          _release(tag: 'v4', draft: true),
        ],
        allowPrerelease: true,
      );
      expect(result.map((r) => r.tag), ['v3']);
    });

    test('ערוץ יציב לא בוחר prerelease', () {
      final result = LibraryUpdateDiscovery.eligibleReleases(
        [
          _release(tag: 'v3'),
          _release(tag: 'v4', prerelease: true),
        ],
        allowPrerelease: false,
      );
      expect(result.map((r) => r.tag), ['v3']);
    });

    test('ערוץ dev כן בוחר prerelease', () {
      final result = LibraryUpdateDiscovery.eligibleReleases(
        [
          _release(tag: 'v3'),
          _release(tag: 'v4', prerelease: true),
        ],
        allowPrerelease: true,
      );
      expect(result.map((r) => r.tag), ['v3', 'v4']);
    });
  });

  group('parseVersionFromTag', () {
    test('מחלץ מ-v3', () {
      expect(LibraryUpdateDiscovery.parseVersionFromTag('v3'), 3);
    });
    test('מחלץ מ-3', () {
      expect(LibraryUpdateDiscovery.parseVersionFromTag('3'), 3);
    });
    test('null אם אין מספר', () {
      expect(LibraryUpdateDiscovery.parseVersionFromTag('latest'), isNull);
    });
    test('מעוגן לתחילת ה-tag: ספרות באמצע אינן גרסה', () {
      expect(
          LibraryUpdateDiscovery.parseVersionFromTag(
              'lines-snapshot-sha256-0123abcd'),
          isNull);
      expect(
          LibraryUpdateDiscovery.parseVersionFromTag('v20-20260807110905'), 20);
    });
  });

  group('discover (mock client)', () {
    // releases: v3 (1→3, 2→3), v2 (1→2), v1 (אין patches)
    final releasesJson = jsonEncode([
      {
        'tag_name': 'v3',
        'prerelease': false,
        'draft': false,
        'published_at': '2026-06-27T21:00:00Z',
        'assets': [
          {
            'name': 'seforim.db.zst',
            'browser_download_url': 'https://x/v3/seforim.db.zst',
            'size': 1197000000
          },
          {
            'name': 'patch-v1-v3.db.zst',
            'browser_download_url': 'https://x/v3/patch-v1-v3.db.zst',
            'size': 2836082
          },
          {
            'name': 'patch-v1-v3.db.zst.manifest.json',
            'browser_download_url':
                'https://x/v3/patch-v1-v3.db.zst.manifest.json',
            'size': 605
          },
          {
            'name': 'patch-v2-v3.db.zst',
            'browser_download_url': 'https://x/v3/patch-v2-v3.db.zst',
            'size': 1870859
          },
          {
            'name': 'patch-v2-v3.db.zst.manifest.json',
            'browser_download_url':
                'https://x/v3/patch-v2-v3.db.zst.manifest.json',
            'size': 605
          },
        ],
      },
      {
        'tag_name': 'v2',
        'prerelease': false,
        'draft': false,
        'published_at': '2026-06-26T11:00:00Z',
        'assets': [
          {
            'name': 'seforim.db.zst',
            'browser_download_url': 'https://x/v2/seforim.db.zst',
            'size': 1195000000
          },
          {
            'name': 'patch-v1-v2.db.zst',
            'browser_download_url': 'https://x/v2/patch-v1-v2.db.zst',
            'size': 1040075
          },
          {
            'name': 'patch-v1-v2.db.zst.manifest.json',
            'browser_download_url':
                'https://x/v2/patch-v1-v2.db.zst.manifest.json',
            'size': 604
          },
        ],
      },
    ]);

    GithubLibraryReleaseClient buildClient({List<String>? requests}) {
      final mock = MockClient((request) async {
        final url = request.url.toString();
        requests?.add(url);
        if (url.contains('/releases?') || url.endsWith('/releases')) {
          return http.Response(releasesJson, 200);
        }
        if (url.endsWith('patch-v1-v3.db.zst.manifest.json')) {
          return http.Response(_manifestJson(1, 3), 200);
        }
        if (url.endsWith('patch-v2-v3.db.zst.manifest.json')) {
          return http.Response(_manifestJson(2, 3), 200);
        }
        if (url.endsWith('patch-v1-v2.db.zst.manifest.json')) {
          return http.Response(_manifestJson(1, 2), 200);
        }
        return http.Response('not found', 404);
      });
      return GithubLibraryReleaseClient(httpClient: mock);
    }

    test('בונה edges, מזהה latest=3 ו-full asset', () async {
      final discovery = LibraryUpdateDiscovery(client: buildClient());
      final result = await discovery.discover(allowPrerelease: false);

      expect(result.latestVersion, 3);
      expect(result.edges, hasLength(3)); // 1→3, 2→3, 1→2
      final pairs =
          result.edges.map((e) => '${e.fromVersion}-${e.toVersion}').toSet();
      expect(pairs, {'1-3', '2-3', '1-2'});

      // ה-edge 1→3 צריך להכיל URL להורדת ה-patch
      final direct = result.edges
          .firstWhere((e) => e.fromVersion == 1 && e.toVersion == 3);
      expect(direct.patchFileUrls['patch-v1-v3.db.zst'],
          'https://x/v3/patch-v1-v3.db.zst');

      expect(
          result.latestFullDbAsset?.downloadUrl, 'https://x/v3/seforim.db.zst');
      expect(result.latestReleaseTag, 'v3');
    });

    for (final (local, expected) in [
      (1, [(1, 2), (1, 3), (2, 3)]),
      (2, [(2, 3)]),
      (3, <(int, int)>[]),
    ]) {
      test(
        'גרסה מקומית $local: יורדים רק ה-manifests שמתחילים ממנה והלאה',
        () async {
          final requests = <String>[];
          final client = buildClient(requests: requests);
          final result = await LibraryUpdateDiscovery(
            client: client,
          ).discover(allowPrerelease: false, localVersion: local);

          expect(
            requests
                .where((u) => u.endsWith('.manifest.json'))
                .map((u) => Uri.parse(u).pathSegments.last),
            unorderedEquals([
              for (final (from, to) in expected)
                'patch-v$from-v$to.db.zst.manifest.json',
            ]),
          );
          expect(
            result.edges.map((e) => (e.fromVersion, e.toVersion)),
            unorderedEquals(expected),
          );

          final full = await LibraryUpdateDiscovery(
            client: buildClient(),
          ).discover(allowPrerelease: false);
          LibraryUpdatePlan planOf(LibraryDiscoveryResult r) =>
              const LibraryUpdatePlanner().plan(
                localVersion: local,
                localSchemaVersion: 1,
                hasLocalVersionMeta: true,
                latestVersion: r.latestVersion,
                latestDbSchemaVersion: r.latestDbSchemaVersion,
                edges: r.edges,
                latestFullDbAsset: r.latestFullDbAsset,
                latestReleaseTag: r.latestReleaseTag,
              );
          final plan = planOf(result);
          expect(plan.targetVersion, 3);
          expect(plan, planOf(full));
        },
      );
    }

    for (final (label, owner, manifestName) in [
      ('שם חלופי', 'Otzaria', 'patch-legacy.db.zst.manifest.json'),
      ('אפס מוביל', 'Otzaria', 'patch-v01-v3.db.zst.manifest.json'),
      (
        'גרסת מקור מחוץ לטווח',
        'Otzaria',
        'patch-v999999999999999999999-v3.db.zst.manifest.json',
      ),
      (
        'גרסת יעד מחוץ לטווח',
        'Otzaria',
        'patch-v1-v999999999999999999999.db.zst.manifest.json',
      ),
      ('מאגר חלופי', 'OtherOwner', 'patch-v1-v3.db.zst.manifest.json'),
    ]) {
      test('$label: גרסת הדלתא נקראת מהמניפסט', () async {
        final releases = jsonEncode([
          {
            'tag_name': 'v3',
            'assets': [
              for (final name in [manifestName, 'patch-v2-v3.db.zst'])
                {
                  'name': name,
                  'browser_download_url': 'https://x/v3/$name',
                  'size': 100,
                },
            ],
          },
        ]);
        final mock = MockClient((request) async {
          if (request.url.host == 'api.github.com') {
            return http.Response(releases, 200);
          }
          if (request.url.pathSegments.last == manifestName) {
            return http.Response(_manifestJson(2, 3), 200);
          }
          return http.Response('not found', 404);
        });
        final discovery = LibraryUpdateDiscovery(
          client: GithubLibraryReleaseClient(owner: owner, httpClient: mock),
        );

        final result = await discovery.discover(
          allowPrerelease: false,
          localVersion: 2,
        );

        expect(result.latestVersion, 3);
        expect(result.edges.single.fromVersion, 2);
        expect(result.edges.single.toVersion, 3);
      });
    }

    test('release חדש עם DB מלא בלבד (ללא patches) נחשב latest', () async {
      // v4 יצא עם seforim.db.zst בלבד; latestVersion חייב להיות 4, לא 3.
      final releasesJsonV4 = jsonEncode([
        {
          'tag_name': 'v4',
          'prerelease': false,
          'draft': false,
          'assets': [
            {
              'name': 'seforim.db.zst',
              'browser_download_url': 'https://x/v4/seforim.db.zst',
              'size': 1200000000
            },
          ],
        },
        {
          'tag_name': 'v3',
          'prerelease': false,
          'draft': false,
          'assets': [
            {
              'name': 'patch-v2-v3.db.zst',
              'browser_download_url': 'https://x/v3/patch-v2-v3.db.zst',
              'size': 1870859
            },
            {
              'name': 'patch-v2-v3.db.zst.manifest.json',
              'browser_download_url':
                  'https://x/v3/patch-v2-v3.db.zst.manifest.json',
              'size': 605
            },
          ],
        },
      ]);
      final mock = MockClient((request) async {
        final url = request.url.toString();
        if (url.contains('/releases?') || url.endsWith('/releases')) {
          return http.Response(releasesJsonV4, 200);
        }
        if (url.endsWith('patch-v2-v3.db.zst.manifest.json')) {
          return http.Response(_manifestJson(2, 3), 200);
        }
        return http.Response('not found', 404);
      });
      final discovery = LibraryUpdateDiscovery(
          client: GithubLibraryReleaseClient(httpClient: mock));
      final result = await discovery.discover(allowPrerelease: false);

      expect(result.latestVersion, 4); // מה-full DB, גבוה מ-edge המקסימלי (3)
      expect(
          result.latestFullDbAsset?.downloadUrl, 'https://x/v4/seforim.db.zst');
      expect(result.latestReleaseTag, 'v4');
    });

    test('DB מלא ישן מ-latest אינו מוצע כ-fallback', () async {
      final releasesJsonWithStaleFull = jsonEncode([
        {
          'tag_name': 'v4',
          'prerelease': false,
          'draft': false,
          'assets': [
            {
              'name': 'patch-v3-v4.db.zst',
              'browser_download_url': 'https://x/v4/patch-v3-v4.db.zst',
              'size': 1000
            },
            {
              'name': 'patch-v3-v4.db.zst.manifest.json',
              'browser_download_url':
                  'https://x/v4/patch-v3-v4.db.zst.manifest.json',
              'size': 600
            },
          ],
        },
        {
          'tag_name': 'v3',
          'prerelease': false,
          'draft': false,
          'assets': [
            {
              'name': 'seforim.db.zst',
              'browser_download_url': 'https://x/v3/seforim.db.zst',
              'size': 1197000000
            },
          ],
        },
      ]);
      final mock = MockClient((request) async {
        final url = request.url.toString();
        if (url.contains('/releases?') || url.endsWith('/releases')) {
          return http.Response(releasesJsonWithStaleFull, 200);
        }
        if (url.endsWith('patch-v3-v4.db.zst.manifest.json')) {
          return http.Response(_manifestJson(3, 4), 200);
        }
        return http.Response('not found', 404);
      });
      final discovery = LibraryUpdateDiscovery(
        client: GithubLibraryReleaseClient(httpClient: mock),
      );
      final result = await discovery.discover(allowPrerelease: false);

      expect(result.latestVersion, 4);
      expect(result.edges, hasLength(1));
      expect(result.latestFullDbAsset, isNull);
      expect(result.latestReleaseTag, isNull);
    });
  });

  group('discover — DB מלא לפי סכמה', () {
    // v29 בסכמה 6: DB מלא בשם החדש בלבד + מחסום מ-v28. v28 בסכמה 5.
    final releasesJson = jsonEncode([
      {
        'tag_name': 'v29',
        'prerelease': false,
        'draft': false,
        'assets': [
          for (final n in [
            'seforim-schema6.db.zst',
            'patch-v28-v29.db.zst',
            'patch-v28-v29.db.zst.manifest.json',
          ])
            {'name': n, 'browser_download_url': 'https://x/v29/$n', 'size': 9},
        ],
      },
      {
        'tag_name': 'v28',
        'prerelease': false,
        'draft': false,
        'assets': [
          {
            'name': 'seforim.db.zst',
            'browser_download_url': 'https://x/v28/seforim.db.zst',
            'size': 9
          },
        ],
      },
    ]);
    final barrierJson = jsonEncode({
      'fromVersion': 28,
      'toVersion': 29,
      'fromSchemaVersion': 5,
      'toSchemaVersion': 6,
      'patchFormatVersion': 999,
      'fullRebase': true,
      'fromContentHash': 'full-rebase',
      'toContentHash': 'full-rebase',
      'patchFiles': [
        {
          'file': 'patch-v28-v29.db.zst',
          'compression': 'zstd',
          'sha256': 'c',
          'size': 9,
          'uncompressedSha256': 'u',
          'uncompressedSize': 9,
        }
      ],
    });

    LibraryUpdateDiscovery build({
      int? supportedDbSchemaVersion,
      bool fullOnly = false,
      int manifestStatus = 200,
      List<String>? latestAssetNames,
      bool schemaSixDelta = false,
    }) {
      final releaseData = jsonDecode(releasesJson) as List;
      if (latestAssetNames != null) {
        releaseData.first['assets'] = [
          for (final name in latestAssetNames)
            {
              'name': name,
              'browser_download_url': 'https://x/v29/$name',
              'size': 9
            },
        ];
      }
      if (fullOnly) {
        (releaseData.first['assets'] as List)
            .removeWhere((a) => (a['name'] as String).startsWith('patch-'));
      }
      final manifestData = jsonDecode(barrierJson);
      if (schemaSixDelta) {
        manifestData['fromSchemaVersion'] = 6;
        manifestData['patchFormatVersion'] = 4;
        manifestData['fullRebase'] = false;
      }
      final mock = MockClient((request) async {
        final url = request.url.toString();
        if (url.contains('/releases?') || url.endsWith('/releases')) {
          return http.Response(jsonEncode(releaseData), 200);
        }
        if (url.endsWith('patch-v28-v29.db.zst.manifest.json')) {
          return http.Response(jsonEncode(manifestData), manifestStatus);
        }
        return http.Response('not found', 404);
      });
      final client = GithubLibraryReleaseClient(httpClient: mock);
      return supportedDbSchemaVersion == null
          ? LibraryUpdateDiscovery(client: client)
          : LibraryUpdateDiscovery(
              client: client,
              supportedDbSchemaVersion: supportedDbSchemaVersion,
            );
    }

    test('לקוח סכמה 6 מקבל את seforim-schema6.db.zst של latest', () async {
      final result = await build(supportedDbSchemaVersion: 6)
          .discover(allowPrerelease: false);
      expect(result.latestVersion, 29);
      expect(result.edges.single.manifest.fullRebase, isTrue);
      expect(result.latestFullDbAsset?.name, 'seforim-schema6.db.zst');
      expect(result.latestReleaseTag, 'v29');
    });

    // build של אפליקציה ישנה מול ref: main צף אינו מצהיר על סכמה.
    test('צרכן שאינו מצהיר נשאר בסכמה 5 — אין fallback מלא לסכמה 6', () async {
      final result = await build().discover(allowPrerelease: false);
      expect(result.latestVersion, 29);
      expect(result.latestFullDbAsset, isNull);
    });

    test('לקוח סכמה 5 — אין fallback מלא (latest לא נתמך, v28 ישן)', () async {
      final result = await build(supportedDbSchemaVersion: 5)
          .discover(allowPrerelease: false);
      expect(result.latestVersion, 29);
      expect(result.latestFullDbAsset, isNull);
      expect(result.latestReleaseTag, isNull);
    });

    for (final fullOnly in [false, true]) {
      test(
          fullOnly
              ? 'full-only schema 6 remains visible to schema 5'
              : 'manifest failure cannot hide a schema 6 release', () async {
        final result = await build(fullOnly: fullOnly, manifestStatus: 503)
            .discover(allowPrerelease: false);
        expect(result.latestVersion, 29);
        expect(result.latestDbSchemaVersion, 6);
        expect(result.edges, isEmpty);
        expect(result.latestFullDbAsset, isNull);
        expect(result.latestReleaseTag, isNull);

        for (final localVersion in [27, 28]) {
          final plan = const LibraryUpdatePlanner().plan(
            localVersion: localVersion,
            localSchemaVersion: 5,
            hasLocalVersionMeta: true,
            latestVersion: result.latestVersion,
            latestDbSchemaVersion: result.latestDbSchemaVersion,
            edges: result.edges,
            latestFullDbAsset: result.latestFullDbAsset,
            latestReleaseTag: result.latestReleaseTag,
          );
          expect(plan.kind, LibraryUpdatePlanKind.blocked);
          expect(plan.targetVersion, 29);
          expect(plan.reason, contains('עדכון אפליקציה'));
          expect(plan.fullDbAsset, isNull);
        }
      });
    }

    test('supported schema 6 uses the latest full DB after manifest failure',
        () async {
      final result =
          await build(supportedDbSchemaVersion: 6, manifestStatus: 503)
              .discover(allowPrerelease: false);
      final plan = const LibraryUpdatePlanner(supportedDbSchemaVersion: 6).plan(
        localVersion: 28,
        localSchemaVersion: 5,
        hasLocalVersionMeta: true,
        latestVersion: result.latestVersion,
        latestDbSchemaVersion: result.latestDbSchemaVersion,
        edges: result.edges,
        latestFullDbAsset: result.latestFullDbAsset,
        latestReleaseTag: result.latestReleaseTag,
      );
      expect(plan.kind, LibraryUpdatePlanKind.fullDownload);
      expect(plan.targetVersion, 29);
      expect(plan.fullDbAsset?.name, 'seforim-schema6.db.zst');
    });

    for (final delta in [false, true]) {
      test(
          'schema 7 variant does not block a compatible schema 6 '
          '${delta ? 'delta' : 'full download'}', () async {
        final result = await build(
          supportedDbSchemaVersion: 6,
          schemaSixDelta: delta,
          latestAssetNames: [
            'seforim-schema7.db.zst',
            'seforim-schema6.db.zst',
            if (delta) ...[
              'patch-v28-v29.db.zst',
              'patch-v28-v29.db.zst.manifest.json',
            ],
          ],
        ).discover(allowPrerelease: false);
        expect(result.latestVersion, 29);
        expect(result.latestDbSchemaVersion, 6);
        final plan =
            const LibraryUpdatePlanner(supportedDbSchemaVersion: 6).plan(
          localVersion: 28,
          localSchemaVersion: 6,
          hasLocalVersionMeta: true,
          latestVersion: result.latestVersion,
          latestDbSchemaVersion: result.latestDbSchemaVersion,
          edges: result.edges,
          latestFullDbAsset: result.latestFullDbAsset,
          latestReleaseTag: result.latestReleaseTag,
        );
        expect(
            plan.kind,
            delta
                ? LibraryUpdatePlanKind.delta
                : LibraryUpdatePlanKind.fullDownload);
        expect(plan.fullDbAsset?.name, 'seforim-schema6.db.zst');
      });
    }

    test('a release with only pipeline artifacts does not become latest',
        () async {
      final result = await build(latestAssetNames: [
        'catalog.pb',
        'release-info.json',
        'lucene-index.tar.zst',
        'patch-index.db.zst.manifest.json',
      ]).discover(allowPrerelease: false);
      expect(result.latestVersion, 28);
      expect(result.latestReleaseTag, 'v28');
      expect(result.latestDbSchemaVersion, 5);
      expect(result.latestFullDbAsset?.name, 'seforim.db.zst');
    });
  });
  group('discover — מעבר סכמה 6→7', () {
    // v31 בסכמה 7: DB מלא seforim-schema7.db.zst ודלתא רגילה 6→7 מ-v30.
    List<Map<String, Object>> assets(String tag, List<String> names) => [
          for (final n in names)
            {'name': n, 'browser_download_url': 'https://x/$tag/$n', 'size': 9},
        ];
    final releasesJson = jsonEncode([
      {
        'tag_name': 'v31',
        'prerelease': false,
        'draft': false,
        'assets': assets('v31', [
          'seforim-schema7.db.zst',
          'patch-v30-v31.db.zst',
          'patch-v30-v31.db.zst.manifest.json',
        ]),
      },
      {
        'tag_name': 'v30',
        'prerelease': false,
        'draft': false,
        'assets': assets('v30', ['seforim-schema6.db.zst']),
      },
    ]);
    final manifestJson = jsonEncode({
      'fromVersion': 30,
      'toVersion': 31,
      'fromSchemaVersion': 6,
      'toSchemaVersion': 7,
      'patchFormatVersion': 4,
      'fromContentHash': 'h30',
      'toContentHash': 'h31',
      'patchFiles': [
        {
          'file': 'patch-v30-v31.db.zst',
          'compression': 'zstd',
          'sha256': 'c',
          'size': 9,
          'uncompressedSha256': 'u',
          'uncompressedSize': 9,
        }
      ],
    });

    Future<LibraryUpdatePlan> discoverAndPlan(int supported) async {
      final mock = MockClient((request) async {
        final url = request.url.toString();
        if (url.contains('/releases')) {
          return http.Response(releasesJson, 200);
        }
        if (url.endsWith('patch-v30-v31.db.zst.manifest.json')) {
          return http.Response(manifestJson, 200);
        }
        return http.Response('not found', 404);
      });
      final result = await LibraryUpdateDiscovery(
        client: GithubLibraryReleaseClient(httpClient: mock),
        supportedDbSchemaVersion: supported,
      ).discover(allowPrerelease: false);
      expect(result.latestVersion, 31);
      expect(result.latestDbSchemaVersion, 7);
      expect(result.edges.single.manifest.toSchemaVersion, 7);
      return LibraryUpdatePlanner(supportedDbSchemaVersion: supported).plan(
        localVersion: 30,
        localSchemaVersion: 6,
        hasLocalVersionMeta: true,
        latestVersion: result.latestVersion,
        latestDbSchemaVersion: result.latestDbSchemaVersion,
        edges: result.edges,
        latestFullDbAsset: result.latestFullDbAsset,
        latestReleaseTag: result.latestReleaseTag,
      );
    }

    test('לקוח סכמה 7: דלתא 6→7 ו-fallback מלא seforim-schema7.db.zst',
        () async {
      final plan = await discoverAndPlan(7);
      expect(plan.kind, LibraryUpdatePlanKind.delta);
      expect(plan.deltaSteps.single.manifest.fromSchemaVersion, 6);
      expect(plan.fullDbAsset?.name, 'seforim-schema7.db.zst');
    });

    test('לקוח סכמה 6: חסום עם סיבת עדכון אפליקציה, בלי DB מלא ישן', () async {
      final plan = await discoverAndPlan(6);
      expect(plan.kind, LibraryUpdatePlanKind.blocked);
      expect(plan.fullDbAsset, isNull);
      expect(plan.reason, contains('נדרש עדכון אפליקציה'));
    });
  });
}
