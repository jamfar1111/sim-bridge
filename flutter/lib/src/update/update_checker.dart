/// In-app update check (EasyCall §2-6, adapted to our distribution).
///
/// EasyCall checks GitHub Releases (`api.github.com/.../releases`)
/// and downloads + SHA-256-verifies the APK in-app. We distribute
/// through Google Drive links, not GitHub Releases, so the source of
/// truth is a static manifest committed to this public repo:
///
///   https://raw.githubusercontent.com/jamfar1111/sim-bridge/main/flutter/version.json
///
/// No new hosting, no new credentials, no server to run: the file is
/// pushed with the tree, and the app fetches it with plain
/// [HttpClient] (the same pattern as [CloudflareTurn.fetch]).
///
/// The manifest carries the SHA-256 + size of each build, and the
/// dialog shows them so the download can be verified by hand. Full
/// EasyCall parity (in-app download + verify + install) is NOT
/// possible with Drive distribution: the Drive direct-download
/// endpoint answers a 78 MB APK with an HTML virus-scan interstitial
/// instead of the file, and the app has no install flow
/// (REQUEST_INSTALL_PACKAGES / FileProvider). Getting that parity
/// would mean moving distribution to GitHub Releases — a product
/// decision, not a code change.
library;

import 'dart:convert' show jsonDecode, utf8;
import 'dart:io' show HttpClient, HttpException;

import 'package:flutter/foundation.dart' show TargetPlatform;

/// App version, for the first log line (kept in sync with
/// pubspec.yaml). Lives here (not main.dart) so the Link tab can
/// show the real version without a circular import.
const String kAppVersion = '1.0.1+2';

/// The version manifest: `flutter/version.json` in the public repo,
/// served by raw.githubusercontent.com. Updated as part of each
/// release push (APK fields when the APK is built, IPA fields once
/// the CI IPA is downloaded and uploaded to Drive).
const String kUpdateManifestUrl =
    'https://raw.githubusercontent.com/jamfar1111/sim-bridge/main/flutter/version.json';

/// One platform's download: the Drive share link plus the hash and
/// size the dialog shows for manual verification.
class PlatformDownload {
  const PlatformDownload({
    required this.url,
    required this.sha256,
    required this.size,
  });

  factory PlatformDownload.fromJson(Map<String, dynamic> json) {
    final url = json['url'];
    final sha256 = json['sha256'];
    final size = json['size'];
    if (url is! String || url.isEmpty) {
      throw const FormatException('update manifest: missing download url');
    }
    if (sha256 is! String || sha256.isEmpty) {
      throw const FormatException('update manifest: missing sha256');
    }
    if (size is! int) {
      throw const FormatException('update manifest: missing size');
    }
    return PlatformDownload(url: url, sha256: sha256, size: size);
  }

  /// Drive share link for this build.
  final String url;

  /// Lowercase hex SHA-256 of the file, for manual verification.
  final String sha256;

  /// File size in bytes.
  final int size;
}

/// A newer release described by the manifest.
class UpdateInfo {
  const UpdateInfo({
    required this.version,
    this.build,
    this.notesFa,
    this.releasedAt,
    this.apk,
    this.ipa,
  });

  factory UpdateInfo.fromJson(Map<String, dynamic> json) {
    final version = json['version'];
    if (version is! String || version.isEmpty) {
      throw const FormatException('update manifest: missing version');
    }
    return UpdateInfo(
      version: version,
      build: json['build'] is int ? json['build'] as int : null,
      notesFa:
          json['notes_fa'] is String ? json['notes_fa'] as String : null,
      releasedAt: json['released_at'] is String
          ? json['released_at'] as String
          : null,
      apk: json['apk'] is Map<String, dynamic>
          ? PlatformDownload.fromJson(
              json['apk'] as Map<String, dynamic>)
          : null,
      ipa: json['ipa'] is Map<String, dynamic>
          ? PlatformDownload.fromJson(
              json['ipa'] as Map<String, dynamic>)
          : null,
    );
  }

  /// Latest version, e.g. `1.0.1` (build number is separate).
  final String version;

  /// Build number (+N in pubspec), if the manifest carries it.
  final int? build;

  /// Persian release notes, if the manifest carries them.
  final String? notesFa;

  /// Release date, e.g. `2026-12-04`, if the manifest carries it.
  final String? releasedAt;

  /// Android build, if published yet.
  final PlatformDownload? apk;

  /// iOS build, if published yet.
  final PlatformDownload? ipa;

  /// The download for [platform], or null when this platform's
  /// build is not published in the manifest yet.
  PlatformDownload? downloadFor(TargetPlatform platform) {
    return switch (platform) {
      TargetPlatform.android => apk,
      TargetPlatform.iOS => ipa,
      _ => apk ?? ipa,
    };
  }
}

/// Fetches the manifest and reports a newer release, or null when
/// the app is already on the latest version.
abstract final class UpdateChecker {
  static Future<UpdateInfo?> check({
    required String currentVersion,
    Uri? manifestUri, // tests only: point at a local stub server
    HttpClient? client,
    // A hung manifest fetch fails with a TimeoutException instead
    // of stalling the caller forever (same budget as the TURN
    // fetch in webrtc_settings.dart).
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final uri = manifestUri ?? Uri.parse(kUpdateManifestUrl);
    final http = client ?? HttpClient();
    try {
      final (statusCode, text) =
          await _get(http, uri).timeout(timeout);
      if (statusCode >= 400) {
        throw HttpException('update manifest $statusCode: $text');
      }
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('update manifest: not an object');
      }
      final info = UpdateInfo.fromJson(decoded);
      return isNewer(info.version, currentVersion) ? info : null;
    } finally {
      if (client == null) http.close();
    }
  }

  /// True when [latest] is a strictly newer `x.y.z` core than
  /// [current] (build numbers after `+` are ignored).
  static bool isNewer(String latest, String current) {
    final a = _core(latest);
    final b = _core(current);
    for (var i = 0; i < 3; i++) {
      if (a[i] != b[i]) return a[i] > b[i];
    }
    return false;
  }

  static List<int> _core(String version) {
    final core = version.split('+').first.split('.');
    return List<int>.generate(
        3, (i) => i < core.length ? int.tryParse(core[i]) ?? 0 : 0);
  }

  static Future<(int, String)> _get(HttpClient http, Uri uri) async {
    final request = await http.getUrl(uri);
    final response = await request.close();
    final text = await response.transform(utf8.decoder).join();
    return (response.statusCode, text);
  }
}
