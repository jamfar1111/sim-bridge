// Tests for LAN audio (near mode): the offer exchange, the
// capability flag, event parsing, and the Dart-side link over a mock
// method channel + injected event stream. The native UDP engine
// itself is not exercised here — no sockets on the Dart VM test
// target — but every Dart decision (route tracking, fallback on a
// failed send, missing-plugin degradation) is.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bridge/src/link/lan_audio.dart';

import 'link_test.dart' show waitFor;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  group('LanAudioOffer', () {
    test('JSON round-trips the offer, key included', () {
      const offer = LanAudioOffer(
        port: 54321,
        hosts: ['192.168.1.2', '192.168.1.3'],
        key: [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32],
      );
      final parsed = LanAudioOffer.fromJson(offer.toJson());
      expect(parsed, isNotNull);
      expect(parsed!.port, 54321);
      expect(parsed.hosts, ['192.168.1.2', '192.168.1.3']);
      expect(parsed.key, offer.key);
    });

    test('newKey generates 32 random bytes', () {
      final a = LanAudioOffer.newKey();
      final b = LanAudioOffer.newKey();
      expect(a.length, 32);
      expect(a, isNot(b));
    });

    test('fromJson rejects bad offers', () {
      // Port out of range.
      expect(
          LanAudioOffer.fromJson({
            'port': 80,
            'hosts': ['192.168.1.2'],
            'key': LanAudioOffer(
              port: 54321,
              hosts: const ['192.168.1.2'],
              key: List<int>.filled(32, 1),
            ).toJson()['key'],
          }),
          isNull);
      // No hosts.
      expect(
          LanAudioOffer.fromJson({
            'port': 54321,
            'hosts': [],
            'key': LanAudioOffer(
              port: 54321,
              hosts: const ['192.168.1.2'],
              key: List<int>.filled(32, 1),
            ).toJson()['key'],
          }),
          isNull);
      // Short key.
      expect(
          LanAudioOffer.fromJson({
            'port': 54321,
            'hosts': ['192.168.1.2'],
            'key': 'AAEC',
          }),
          isNull);
      // Garbage key.
      expect(
          LanAudioOffer.fromJson({
            'port': 54321,
            'hosts': ['192.168.1.2'],
            'key': 'not-base64!!!',
          }),
          isNull);
    });
  });

  group('LanAudioCapability', () {
    test('announces lan_audio=1 like EasyCall', () {
      expect(LanAudioCapability.key, 'lan_audio');
      expect(LanAudioCapability.value, '1');
      expect(LanAudioMessage.offer, 'lan.offer');
      expect(LanAudioMessage.answer, 'lan.answer');
    });
  });

  group('LanAudioEvent.parse', () {
    test('parses route and audio events, rejects the rest', () {
      expect(
        LanAudioEvent.parse({'t': 'route', 'route': 'lan'})?.kind,
        'route',
      );
      expect(
        LanAudioEvent.parse({'t': 'route', 'route': 'ble'})?.route,
        'ble',
      );
      expect(LanAudioEvent.parse({'t': 'route', 'route': 'wifi'}),
          isNull);
      final audio = LanAudioEvent.parse(
          {'t': 'audio', 'bytes': Uint8List.fromList([1, 0, 0, 0xaa])});
      expect(audio?.kind, 'audio');
      expect(audio?.bytes, [1, 0, 0, 0xaa]);
      expect(LanAudioEvent.parse({'t': 'audio'}), isNull);
      expect(LanAudioEvent.parse({'t': 'other'}), isNull);
      expect(LanAudioEvent.parse('junk'), isNull);
    });
  });

  group('LanAudioLink', () {
    late List<MethodCall> methodCalls;
    late StreamController<LanAudioEvent> injected;
    late LanAudioLink link;

    setUp(() {
      methodCalls = <MethodCall>[];
      injected = StreamController<LanAudioEvent>.broadcast();
      messenger.setMockMethodCallHandler(
        const MethodChannel('com.simbridge/lan_audio'),
        (call) async {
          methodCalls.add(call);
          return switch (call.method) {
            'listen' => {'port': 54321, 'hosts': ['192.168.1.2']},
            'connect' => true,
            'sendAudio' => true,
            'stop' => null,
            _ => null,
          };
        },
      );
      link = LanAudioLink(events: injected.stream);
    });

    tearDown(() async {
      await link.dispose();
      await injected.close();
      messenger.setMockMethodCallHandler(
        const MethodChannel('com.simbridge/lan_audio'),
        null,
      );
    });

    test('starts on BLE and follows route events', () async {
      expect(link.route, 'ble');
      expect(link.isUp, isFalse);
      final seen = <LanAudioEvent>[];
      final sub = link.events.listen(seen.add);
      injected.add(const LanAudioEvent.route('lan'));
      await waitFor(() => link.isUp);
      expect(link.route, 'lan');
      injected.add(const LanAudioEvent.route('ble'));
      await waitFor(() => !link.isUp);
      expect(seen.map((e) => e.kind), ['route', 'route']);
      await sub.cancel();
    });

    test('listen returns the offer with a fresh key', () async {
      final offer = await link.listen();
      expect(offer, isNotNull);
      expect(offer!.port, 54321);
      expect(offer.hosts, ['192.168.1.2']);
      expect(offer.key.length, 32);
      expect(methodCalls.single.method, 'listen');
      final keyArg = (methodCalls.single.arguments
          as Map)['key'] as Uint8List;
      expect(keyArg.toList(), offer.key);
    });

    test('connect passes the offer through', () async {
      final offer = LanAudioOffer(
        port: 54321,
        hosts: const ['192.168.1.2'],
        key: List<int>.filled(32, 7),
      );
      expect(await link.connect(offer), isTrue);
      final call = methodCalls.single;
      expect(call.method, 'connect');
      final args = call.arguments as Map;
      expect(args['port'], 54321);
      expect(args['hosts'], ['192.168.1.2']);
      expect((args['key'] as Uint8List).toList(), offer.key);
    });

    test('sendAudio is false without a route, true on LAN', () async {
      expect(await link.sendAudio([1, 0, 0]), isFalse);
      expect(methodCalls, isEmpty); // no native call while on BLE
      final sub = link.events.listen((_) {});
      injected.add(const LanAudioEvent.route('lan'));
      await waitFor(() => link.isUp);
      expect(await link.sendAudio([1, 0, 0, 0xaa]), isTrue);
      expect(methodCalls.single.method, 'sendAudio');
      await sub.cancel();
    });

    test('audio events arrive from the injected stream', () async {
      final frames = <List<int>>[];
      final sub = link.events.listen((e) {
        if (e.kind == 'audio') frames.add(e.bytes!);
      });
      injected.add(const LanAudioEvent.audio([1, 0, 1, 0xaa]));
      await waitFor(() => frames.isNotEmpty);
      expect(frames.single, [1, 0, 1, 0xaa]);
      await sub.cancel();
    });

    test('missing plugin degrades to no LAN', () async {
      messenger.setMockMethodCallHandler(
        const MethodChannel('com.simbridge/lan_audio'),
        null,
      );
      final bare = LanAudioLink(events: injected.stream);
      expect(await bare.listen(), isNull);
      expect(await bare.connect(LanAudioOffer(
        port: 54321,
        hosts: const ['192.168.1.2'],
        key: List<int>.filled(32, 7),
      )), isFalse);
      expect(await bare.sendAudio([1]), isFalse);
      await bare.dispose();
    });
  });
}
