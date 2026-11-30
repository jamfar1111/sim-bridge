// Signalling timeouts (finding P2): a hung Worker must never stall
// the handshake or the poll loop forever. Against a local HTTP
// server (loopback) that never answers, never the real Worker.
import 'dart:async';
import 'dart:convert' show jsonEncode;
import 'dart:io' show ContentType, HttpServer, InternetAddress;

import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bridge/src/link/link.dart';

/// A server that answers GETs with an empty poll result but never
/// answers POSTs: the request just hangs.
Future<HttpServer> _hangingPostServer() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    if (request.method == 'POST') {
      // Never respond: the POST must time out client-side.
      return;
    }
    request.response
      ..headers.contentType = ContentType.json
      ..write(jsonEncode({'messages': [], 'cursor': 0}));
    await request.response.close();
  });
  return server;
}

void main() {
  group('HttpSignalling timeouts (P2)', () {
    test('defaults are a 10 s POST budget and a 35 s poll budget',
        () async {
      final server = await _hangingPostServer();
      final signalling = HttpSignalling(
        Uri.parse('http://127.0.0.1:${server.port}'),
        room: 'r',
        pollInterval: const Duration(seconds: 30),
      );
      expect(signalling.postTimeout, const Duration(seconds: 10));
      expect(signalling.pollTimeout, const Duration(seconds: 35));
      await signalling.close();
      await server.close(force: true);
    });

    test('a hung POST fails with a TimeoutException instead of '
        'hanging the handshake', () async {
      final server = await _hangingPostServer();
      final signalling = HttpSignalling(
        Uri.parse('http://127.0.0.1:${server.port}'),
        room: 'r',
        pollInterval: const Duration(seconds: 30),
        postTimeout: const Duration(milliseconds: 200),
      );
      final stopwatch = Stopwatch()..start();
      await expectLater(
        signalling.send({'type': 'offer', 'sdp': 's'}),
        throwsA(isA<TimeoutException>()),
      );
      // Fails on the timeout budget, not after some long default.
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 5)));
      await signalling.close();
      await server.close(force: true);
    });

    test('a hung GET is "no new messages", not an error, and the '
        'next poll still delivers', () async {
      var gets = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        if (request.method == 'POST') {
          request.response
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'ok': true}));
          await request.response.close();
          return;
        }
        gets++;
        if (gets <= 2) {
          // First two polls hang: the client must time them out
          // and keep polling, not surface an error.
          return;
        }
        request.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'messages': [
              {'type': 'offer', 'sdp': 's'},
            ],
            'cursor': 1,
          }));
        await request.response.close();
      });
      final signalling = HttpSignalling(
        Uri.parse('http://127.0.0.1:${server.port}'),
        room: 'r',
        pollInterval: const Duration(milliseconds: 100),
        pollTimeout: const Duration(milliseconds: 150),
      );
      final received = <Map<String, dynamic>>[];
      final errors = <Object>[];
      final sub = signalling.messages.listen(
        received.add,
        onError: errors.add,
      );
      // The offer arrives once a poll finally gets an answer,
      // despite the two hung polls before it.
      final deadline =
          DateTime.now().add(const Duration(seconds: 2));
      while (received.isEmpty && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(received, [
        {'type': 'offer', 'sdp': 's'}
      ]);
      expect(errors, isEmpty);
      await sub.cancel();
      await signalling.close();
      await server.close(force: true);
    });
  });

  group('CloudflareTurn.fetch timeout (P2)', () {
    test('a hung API fails with a TimeoutException instead of '
        'stalling the Link tab', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      // Never answer any request.
      server.listen((_) {});
      final stopwatch = Stopwatch()..start();
      await expectLater(
        CloudflareTurn.fetch(
          apiToken: 't',
          keyId: 'k',
          baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
          timeout: const Duration(milliseconds: 200),
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 5)));
      await server.close(force: true);
    });
  });
}
