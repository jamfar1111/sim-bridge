// Tests for the in-app update check (item 11): the manifest is
// fetched from a local stub server, never the real GitHub URL.
import 'dart:convert' show jsonEncode;
import 'dart:io'
    show ContentType, HttpException, HttpServer, InternetAddress;

import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bridge/src/update/update_checker.dart';

void main() {
  group('UpdateChecker.isNewer', () {
    test('compares the x.y.z core and ignores the build number', () {
      expect(UpdateChecker.isNewer('1.0.1', '1.0.0'), isTrue);
      expect(UpdateChecker.isNewer('1.0.1', '1.0.1'), isFalse);
      expect(UpdateChecker.isNewer('1.0.1+2', '1.0.1+1'), isFalse);
      expect(UpdateChecker.isNewer('1.0.0', '1.0.1'), isFalse);
      expect(UpdateChecker.isNewer('1.1.0', '1.0.9'), isTrue);
      expect(UpdateChecker.isNewer('2.0.0', '1.9.9'), isTrue);
      expect(UpdateChecker.isNewer('1.0', '1.0.0'), isFalse);
    });
  });

  group('UpdateChecker.check', () {
    late HttpServer server;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    });

    tearDown(() async {
      await server.close();
    });

    Uri manifestUri() =>
        Uri.parse('http://127.0.0.1:${server.port}/version.json');

    void serve(String body, {int status = 200}) {
      server.listen((request) async {
        request.response
          ..statusCode = status
          ..headers.contentType = ContentType.json
          ..write(body);
        await request.response.close();
      });
    }

    final manifest = {
      'version': '1.0.1',
      'build': 2,
      'released_at': '2026-12-04',
      'notes_fa': 'تست صدا و صدای LAN',
      'apk': {
        'url': 'https://drive.google.com/file/d/abc/view',
        'sha256': 'a' * 64,
        'size': 78272461,
      },
      'ipa': {
        'url': 'https://drive.google.com/file/d/def/view',
        'sha256': 'b' * 64,
        'size': 14072382,
      },
    };

    test('returns the update when the manifest is newer', () async {
      serve(jsonEncode(manifest));
      final info = await UpdateChecker.check(
        currentVersion: '1.0.0+1',
        manifestUri: manifestUri(),
      );
      expect(info, isNotNull);
      expect(info!.version, '1.0.1');
      expect(info.build, 2);
      expect(info.notesFa, 'تست صدا و صدای LAN');
      expect(info.apk!.url,
          'https://drive.google.com/file/d/abc/view');
      expect(info.apk!.sha256, 'a' * 64);
      expect(info.apk!.size, 78272461);
      expect(info.ipa!.sha256, 'b' * 64);
    });

    test('returns null when the app is already current', () async {
      serve(jsonEncode(manifest));
      expect(
        await UpdateChecker.check(
          currentVersion: '1.0.1+2',
          manifestUri: manifestUri(),
        ),
        isNull,
      );
    });

    test('returns null when the manifest is older', () async {
      serve(jsonEncode(manifest));
      expect(
        await UpdateChecker.check(
          currentVersion: '1.0.2',
          manifestUri: manifestUri(),
        ),
        isNull,
      );
    });

    test('tolerates a missing platform entry', () async {
      final partial = Map<String, dynamic>.of(manifest)..remove('ipa');
      serve(jsonEncode(partial));
      final info = await UpdateChecker.check(
        currentVersion: '1.0.0',
        manifestUri: manifestUri(),
      );
      expect(info, isNotNull);
      expect(info!.ipa, isNull);
      expect(info.apk, isNotNull);
    });

    test('rejects a manifest without a version', () async {
      serve(jsonEncode({'build': 2}));
      expect(
        () => UpdateChecker.check(
          currentVersion: '1.0.0',
          manifestUri: manifestUri(),
        ),
        throwsFormatException,
      );
    });

    test('rejects a non-object manifest', () async {
      serve(jsonEncode(['1.0.1']));
      expect(
        () => UpdateChecker.check(
          currentVersion: '1.0.0',
          manifestUri: manifestUri(),
        ),
        throwsFormatException,
      );
    });

    test('throws on an HTTP error', () async {
      serve('not found', status: 404);
      expect(
        () => UpdateChecker.check(
          currentVersion: '1.0.0',
          manifestUri: manifestUri(),
        ),
        throwsA(isA<HttpException>()),
      );
    });
  });
}
