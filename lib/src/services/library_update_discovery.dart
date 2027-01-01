import '../models/library_release.dart';
import '../models/library_update_plan.dart';
import '../models/patch_table_spec.dart';
import 'github_library_release_client.dart';

/// תוצאת סריקת ה-releases: הגרסה האחרונה, ה-edges הזמינים, וה-DB המלא
/// ל-fallback.
class LibraryDiscoveryResult {
  final int latestVersion;
  final List<PatchEdge> edges;
  final ReleaseAsset? latestFullDbAsset;
  final String? latestReleaseTag;

  /// Schema of [latestFullDbAsset], or the highest advertised full-DB schema for
  /// [latestVersion] when no compatible asset exists. Null when the latest
  /// release has no recognizable full DB; legacy archives are treated as 5.
  final int? latestDbSchemaVersion;

  const LibraryDiscoveryResult({
    required this.latestVersion,
    required this.edges,
    required this.latestFullDbAsset,
    required this.latestReleaseTag,
    this.latestDbSchemaVersion,
  });
}

/// סורק את ה-releases של GitHub, בונה את גרף ה-patches ומזהה את הגרסה
/// האחרונה. ה-edges וה-DB המלא מוזנים אחר כך ל-[LibraryUpdatePlanner].
class LibraryUpdateDiscovery {
  final GithubLibraryReleaseClient client;

  /// הסכמה הגבוהה ביותר של DB מלא שמותר לבחור כ-fallback; ראו
  /// [kDefaultConsumerDbSchemaVersion].
  final int supportedDbSchemaVersion;

  const LibraryUpdateDiscovery({
    required this.client,
    this.supportedDbSchemaVersion = kDefaultConsumerDbSchemaVersion,
  });

  static final RegExp _manifestVersionPattern =
      RegExp(r'^patch-v(\d+)-v(\d+)\.db\.zst\.manifest\.json$');

  /// מסנן releases לפי הערוץ: תמיד מתעלם מ-draft; prerelease מותר רק כש-
  /// [allowPrerelease] פעיל.
  static List<LibraryRelease> eligibleReleases(
    List<LibraryRelease> releases, {
    required bool allowPrerelease,
  }) {
    return releases
        .where((r) => !r.isDraft && (allowPrerelease || !r.isPrerelease))
        .toList(growable: false);
  }

  /// מחלץ מספר גרסה מ-tag כמו `v20-20260807110905`, `v3` או `3`. מעוגן
  /// לתחילת ה-tag: ב-`lines-snapshot-sha256-<hex>` הספרות הראשונות הן `256`.
  static int? parseVersionFromTag(String tag) {
    final match = RegExp(r'^v?(\d+)').firstMatch(tag);
    if (match == null) return null;
    return int.tryParse(match.group(1)!);
  }

  /// סורק את כל ה-releases ומחזיר את ה-edges, הגרסה האחרונה וה-DB המלא.
  ///
  /// [localVersion] — גרסת ה-DB המקומי שתשמש לתכנון. בהפצות של
  /// Otzaria/SeforimLibrary, מניפסטים ששמם הקנוני מציין גרסת מקור ישנה יותר
  /// מושמטים מההורדה ומהגרף, כי מסלול עדכון מתקדם רק קדימה.
  Future<LibraryDiscoveryResult> discover({
    required bool allowPrerelease,
    int? localVersion,
  }) async {
    final releases = eligibleReleases(
      await client.fetchReleases(),
      allowPrerelease: allowPrerelease,
    );
    // The official publisher derives the filename and manifest body from
    // the same version pair. Other repositories may name assets differently.
    final usesCanonicalManifestNames = client.owner.toLowerCase() == 'otzaria' &&
        client.repository.toLowerCase() == 'seforimlibrary';
    final minimumVersion = usesCanonicalManifestNames ? localVersion : null;

    final edges = <PatchEdge>[];
    for (final release in releases) {
      for (final manifestAsset in release.deltaManifestAssets) {
        if (minimumVersion != null &&
            _isManifestBeforeVersion(manifestAsset.name, minimumVersion)) {
          continue;
        }
        final edge = await _buildEdge(release, manifestAsset);
        if (edge != null) edges.add(edge);
      }
    }

    var maxEdgeVersion = 0;
    for (final edge in edges) {
      if (edge.toVersion > maxEdgeVersion) maxEdgeVersion = edge.toVersion;
    }

    // ה-DB המלא ל-fallback: מה-release בעל הגרסה הגבוהה ביותר שיש לו DB מלא
    // בסכמה נתמכת. סכמות חדשות מדי מזוהות כ-latest אך אינן fallback.
    ReleaseAsset? latestFull;
    LibraryRelease? latestFullRelease;
    String? latestTag;
    var bestFullVersion = -1;
    var latestVersion = maxEdgeVersion;
    int? latestDbSchemaVersion;
    for (final release in releases) {
      final advertisedFulls = release.assets
          .where((a) => a.isFullDbArchive || a.isSplitFullDbManifest);
      final hasVersionedManifest = release.deltaManifestAssets
          .any((a) => _manifestVersionPattern.hasMatch(a.name));
      if (advertisedFulls.isEmpty && !hasVersionedManifest) {
        continue;
      }
      final version = releaseVersionOf(release);
      // Release visibility must not depend on consumer capabilities or on a
      // successful manifest download. Unsupported releases still require action.
      if (version > latestVersion) {
        latestVersion = version;
        latestDbSchemaVersion = null;
      }
      if (version == latestVersion) {
        for (final asset in advertisedFulls) {
          final schema = asset.advertisedFullDbSchemaVersion ?? 5;
          if (latestDbSchemaVersion == null || schema > latestDbSchemaVersion) {
            latestDbSchemaVersion = schema;
          }
        }
      }
      final full =
          release.fullDbAssetFor(maxSchemaVersion: supportedDbSchemaVersion);
      if (full == null) continue;
      if (version > bestFullVersion) {
        bestFullVersion = version;
        latestFull = full;
        latestFullRelease = release;
        latestTag = release.tag;
      }
    }

    // DB מפוצל מפוענח רק לבסוף, ל-release הנבחר; מניפסט פגום מבטל את ה-fallback
    // המלא בלבד ואינו חוסם מסלול דלתא.
    if (latestFull != null &&
        latestFull.isSplitFullDbManifest &&
        bestFullVersion == latestVersion) {
      try {
        latestFull =
            await client.resolveSplitAsset(latestFullRelease!, latestFull);
      } catch (_) {
        latestFull = null;
      }
    }

    // DB מלא ישן אינו fallback ל-latest: הגרסה שחולצה נבדקת מול targetVersion,
    // והורדה כזו הייתה נכשלת באימות.
    final fullMatchesLatest =
        latestFull != null && bestFullVersion == latestVersion;

    return LibraryDiscoveryResult(
      latestVersion: latestVersion,
      edges: edges,
      latestFullDbAsset: fullMatchesLatest ? latestFull : null,
      latestReleaseTag: fullMatchesLatest ? latestTag : null,
      latestDbSchemaVersion: fullMatchesLatest
          ? latestFull.fullDbSchemaVersion ?? 5
          : latestDbSchemaVersion,
    );
  }

  /// בונה [PatchEdge] מ-manifest asset. מחזיר null אם ה-manifest פגום או אם
  /// קובץ patch הנדרש חסר ב-release — מתעלמים מ-edge כזה בלי להכשיל הכל.
  Future<PatchEdge?> _buildEdge(
    LibraryRelease release,
    ReleaseAsset manifestAsset,
  ) async {
    try {
      final manifest = await client.fetchManifest(manifestAsset.downloadUrl);
      final urls = <String, String>{};
      for (final patchFile in manifest.patchFiles) {
        final asset = release.assetByName(patchFile.file);
        if (asset == null) return null;
        urls[patchFile.file] = asset.downloadUrl;
      }
      return PatchEdge(
        manifest: manifest,
        patchFileUrls: urls,
        manifestUrl: manifestAsset.downloadUrl,
      );
    } catch (_) {
      return null;
    }
  }

  static bool _isManifestBeforeVersion(String name, int version) {
    final match = _manifestVersionPattern.firstMatch(name);
    if (match == null) return false;
    final from = int.tryParse(match.group(1)!);
    if (from == null || from >= version) return false;
    final to = int.tryParse(match.group(2)!);
    return to != null && name == 'patch-v$from-v$to.db.zst.manifest.json';
  }

  /// גרסת ה-release לפי שמות ה-manifest assets, או לפי ה-tag כ-fallback.
  static int releaseVersionOf(LibraryRelease release) {
    var version = 0;
    for (final asset in release.deltaManifestAssets) {
      final match = _manifestVersionPattern.firstMatch(asset.name);
      if (match != null) {
        final to = int.tryParse(match.group(2)!);
        if (to != null && to > version) version = to;
      }
    }
    if (version == 0) {
      version = parseVersionFromTag(release.tag) ?? 0;
    }
    return version;
  }
}
