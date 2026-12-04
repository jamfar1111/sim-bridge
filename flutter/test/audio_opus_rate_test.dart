// Tests for the Opus sample-rate negotiation (EasyCall comparison,
// 2026-12-04 §2-3): 48 kHz over LAN / non-BLE transports, 16 kHz
// over BLE, with a mid-call restart when the route changes. The
// native codecs take the rate as a parameter, so the Dart side is
// the whole negotiation: the rate rides in `audio.start` and in
// `startCapture`.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bridge/src/link/link.dart';
import 'package:sim_bridge/src/protocol/protocol.dart';

import 'audio_session_test.dart' show FakeAudioBridge;
import 'link_test.dart' show CollectingListener, FakeHubData, waitFor;

/// A Hub wired to a central-side test client, like `AudioHarness`,
/// but with a selectable transport kind (BLE vs far) and an optional
/// LAN link attached to the audio session.
class RateHarness {
  RateHarness._(
    this.hub,
    this.client,
    this.clientListener,
    this.data,
    this.peripheral,
    this.central,
    this.bridge,
    this.peripheralKeys,
    this.token,
  );

  final Hub hub;
  final CentralConnection client;
  final CollectingListener clientListener;
  final FakeHubData data;
  final PeripheralConnection peripheral;
  final CentralConnection central;
  final FakeAudioBridge bridge;
  final P256KeyPair peripheralKeys;
  final List<int> token;

  static Future<RateHarness> open({
    List<String> codecs = const ['opus', 'pcmu'],
    bool isBle = true,
    LanAudioLink? lanAudio,
  }) async {
    final peripheralKeys = P256.generate();
    final centralKeys = P256.generate();
    final token = P256.randomNonce();
    final data = FakeHubData();
    final bridge = FakeAudioBridge();
    final (a, b) = FakeTransport.pair(isBle: isBle);
    PeripheralConnection? peripheral;
    late final Hub hub;
    hub = Hub(
      data,
      connectionFactory: (t) {
        final c = PeripheralConnection(
          t,
          hub,
          PeripheralKeys(staticKey: peripheralKeys, openToken: token),
        );
        peripheral = c;
        return c;
      },
      audioBridge: bridge,
      telecom: TelecomBridge(),
      ble: BleLink(),
    );
    final clientListener = CollectingListener();
    final central = CentralConnection(
      b,
      clientListener,
      CentralKeys(
        staticKey: centralKeys,
        peerStatic: peripheralKeys.publicEncoded,
        token: token,
      ),
    );
    hub.onTransport(a);
    central.start();
    await waitFor(() => peripheral!.isUp && central.isUp);
    central.send(Message(MessageType.sync, b: {
      'sms': 0,
      'calls': 0,
      'contacts': '',
      'codecs': codecs,
      'client': {'kind': 'iphone', 'name': 'Test iPhone'},
    }));
    await waitFor(() => hub.conns.first.codecs.isNotEmpty);
    if (lanAudio != null) hub.audio.attachLanAudio(lanAudio);
    return RateHarness._(hub, central, clientListener, data, peripheral!,
        central, bridge, peripheralKeys, token);
  }

  Future<void> close() async {
    hub.stopTimers();
    hub.dispose();
    central.close();
    peripheral.close();
    await bridge.downlinkController.close();
  }
}

const _ringing = CallInfo(
  cid: 'c1',
  num: '+989121234567',
  name: 'سارا احمدی',
  state: 'ringing',
  dir: 'in',
  hold: true,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final methodCalls = <MethodCall>[];

  setUp(() {
    methodCalls.clear();
    messenger.setMockMethodCallHandler(
        const MethodChannel('com.simbridge/telecom'), (call) async {
      methodCalls.add(call);
      return null;
    });
    messenger.setMockMethodCallHandler(
        const MethodChannel('com.simbridge/ble'), (call) async {
      methodCalls.add(call);
      return null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(
        const MethodChannel('com.simbridge/telecom'), null);
    messenger.setMockMethodCallHandler(
        const MethodChannel('com.simbridge/ble'), null);
  });

  Message? audioStartFor(RateHarness h) {
    final found = h.clientListener.messages
        .where((e) => e.$2.t == MessageType.audioStart)
        .toList();
    return found.isEmpty ? null : found.last.$2;
  }

  Future<void> startCall(RateHarness h) async {
    h.hub.onCall(_ringing);
    h.client.send(Message(MessageType.callAnswer, b: {'cid': 'c1'}));
    await waitFor(() => audioStartFor(h) != null);
  }

  group('Opus rate negotiation', () {
    test('BLE: Opus stays 16 kHz (3x less data than 48 kHz)', () async {
      final h = await RateHarness.open(isBle: true);
      await startCall(h);
      final start = audioStartFor(h)!;
      expect(start.b['codec'], 'opus');
      expect(start.b['rate'], OpusRates.ble);
      expect(start.b['rate'], 16000);
      expect(h.bridge.calls, contains('startCapture:16000:auto:auto'));
      await h.close();
    });

    test('non-BLE transport: Opus is 48 kHz', () async {
      final h = await RateHarness.open(isBle: false);
      await startCall(h);
      final start = audioStartFor(h)!;
      expect(start.b['codec'], 'opus');
      expect(start.b['rate'], OpusRates.lan);
      expect(start.b['rate'], 48000);
      expect(h.bridge.calls, contains('startCapture:48000:auto:auto'));
      await h.close();
    });

    test('PCMU stays 8 kHz on any transport', () async {
      final h = await RateHarness.open(isBle: false, codecs: ['pcmu']);
      await startCall(h);
      final start = audioStartFor(h)!;
      expect(start.b['codec'], 'pcmu');
      expect(start.b['rate'], 8000);
      await h.close();
    });

    test('LAN route up before the call: 48 kHz over BLE control link',
        () async {
      final events = StreamController<LanAudioEvent>.broadcast();
      final lan = LanAudioLink(events: events.stream);
      final h = await RateHarness.open(isBle: true, lanAudio: lan);
      // Drive the route up before the call starts.
      final sub = lan.events.listen((_) {});
      events.add(const LanAudioEvent.route('lan'));
      await waitFor(() => lan.isUp);
      await startCall(h);
      final start = audioStartFor(h)!;
      expect(start.b['rate'], 48000);
      expect(h.bridge.calls, contains('startCapture:48000:auto:auto'));
      await sub.cancel();
      await lan.dispose();
      await events.close();
      await h.close();
    });

    test('LAN route up mid-call restarts the capture at 48 kHz',
        () async {
      final events = StreamController<LanAudioEvent>.broadcast();
      final lan = LanAudioLink(events: events.stream);
      final h = await RateHarness.open(isBle: true, lanAudio: lan);
      final sub = lan.events.listen((_) {});
      await startCall(h);
      expect(audioStartFor(h)!.b['rate'], 16000);
      // The Wi-Fi route proves itself mid-call: the session must
      // restart the capture at 48 kHz, not keep streaming 16 kHz
      // frames under a 48 kHz announcement (or the reverse).
      events.add(const LanAudioEvent.route('lan'));
      await waitFor(() => h.bridge.calls
          .contains('startCapture:48000:auto:auto'));
      final restarts = h.clientListener.messages
          .where((e) => e.$2.t == MessageType.audioStart)
          .toList();
      expect(restarts.length, greaterThanOrEqualTo(2));
      expect(restarts.last.$2.b['rate'], 48000);
      // And back down when the route is lost: BLE again, 16 kHz.
      events.add(const LanAudioEvent.route('ble'));
      await waitFor(() =>
          h.bridge.calls.where((c) => c == 'startCapture:16000:auto:auto').length >=
          2);
      expect(audioStartFor(h)!.b['rate'], 16000);
      await sub.cancel();
      await lan.dispose();
      await events.close();
      await h.close();
    });

    test('downlink falls back to BLE when the LAN send fails', () async {
      final events = StreamController<LanAudioEvent>.broadcast();
      final lan = LanAudioLink(events: events.stream);
      final h = await RateHarness.open(isBle: true, lanAudio: lan);
      final sub = lan.events.listen((_) {});
      await startCall(h);
      // No LAN route yet: the frame goes over BLE.
      h.bridge.downlinkController.add(List<int>.filled(640, 0));
      await waitFor(() => h.clientListener.audio.isNotEmpty);
      expect(h.clientListener.audio.length, 1);
      // Route up, but no native plugin is registered in this test,
      // so the LAN send fails: the frame must still arrive, over
      // BLE — the fallback path, not a dropped frame.
      events.add(const LanAudioEvent.route('lan'));
      await waitFor(() => lan.isUp);
      final before = h.clientListener.audio.length;
      h.bridge.downlinkController.add(List<int>.filled(640, 0));
      await waitFor(() => h.clientListener.audio.length > before);
      await sub.cancel();
      await lan.dispose();
      await events.close();
      await h.close();
    });
  });

  group('OpusRates', () {
    test('frame sizes match 20 ms at each rate', () {
      expect(OpusRates.frameSamples(16000), 320);
      expect(OpusRates.frameSamples(48000), 960);
      expect(OpusRates.frameBytes(48000), 1920);
    });
  });

  group('CallResume', () {
    test('bodies carry the audio flag as 1/0, parsed back', () {
      expect(CallResume.request, 'call.resume');
      expect(CallResume.resumed, 'call.resumed');
      expect(CallResume.requestBody(wantsAudio: true), {'audio': '1'});
      expect(CallResume.resumedBody(audio: false), {'audio': '0'});
      expect(CallResume.audioFlag({'audio': '1'}), isTrue);
      expect(CallResume.audioFlag({'audio': '0'}), isFalse);
      expect(CallResume.audioFlag({'audio': true}), isTrue);
      expect(CallResume.audioFlag({}), isFalse);
    });
  });
}
