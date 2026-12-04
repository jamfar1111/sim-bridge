// Integration tests for the 1.0.1 wiring (coordinator pass,
// 2026-12-04): the `lan.offer` / `lan.answer` exchange, the
// `lan_audio` capability flag, `call.resume` dispatch (Hub) and
// send (client), `AppModel.sendSms` sub routing, and the
// `AppModel.pairedCentrals` list + forget. All over FakeTransport
// — no native code, no sockets.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bridge/src/link/link.dart';
import 'package:sim_bridge/src/protocol/protocol.dart';
import 'package:sim_bridge/src/ui/ui.dart';

import 'audio_resume_test.dart' show audioStartFor, resumedFor;
import 'audio_session_test.dart' show AudioHarness;
import 'client_test.dart' show ClientHarness, RecordingHub;
import 'link_test.dart' show FakeHubData, waitFor;

const _ringing = CallInfo(
  cid: 'c1',
  num: '+989121234567',
  name: 'سارا احمدی',
  state: 'ringing',
  dir: 'in',
  hold: true,
);

const _ended = CallInfo(
  cid: 'c1',
  num: '+989121234567',
  state: 'ended',
  dir: 'in',
  hold: false,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  /// Mock for the `com.simbridge/lan_audio` method channel: the
  /// native UDP engine answers `listen` with a canned offer and
  /// accepts `connect`. Records every call, so tests can assert
  /// the client connected to the Hub's offer.
  final lanMethodCalls = <MethodCall>[];

  setUp(() {
    lanMethodCalls.clear();
    messenger.setMockMethodCallHandler(
      const MethodChannel('com.simbridge/lan_audio'),
      (call) async {
        lanMethodCalls.add(call);
        return switch (call.method) {
          'listen' => {'port': 54321, 'hosts': ['192.168.1.2']},
          'connect' => true,
          'sendAudio' => true,
          'stop' => null,
          _ => null,
        };
      },
    );
    messenger.setMockMethodCallHandler(
        const MethodChannel('com.simbridge/telecom'), (call) async {
      return null;
    });
    messenger.setMockMethodCallHandler(
        const MethodChannel('com.simbridge/ble'), (call) async {
      return null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(
        const MethodChannel('com.simbridge/lan_audio'), null);
    messenger.setMockMethodCallHandler(
        const MethodChannel('com.simbridge/telecom'), null);
    messenger.setMockMethodCallHandler(
        const MethodChannel('com.simbridge/ble'), null);
  });

  group('lan_audio capability + offer exchange', () {
    test('sync announces lan_audio=1; Hub records it and offers',
        () async {
      RecordingHub? recorded;
      final h = ClientHarness.open(makeHub: (data, factory, bridge) {
        final r = RecordingHub(data,
            connectionFactory: factory, audioBridge: bridge);
        recorded = r;
        return r;
      });
      // The Hub side listens (mock UDP socket); the iPhone side
      // connects to the offer.
      final hubLanEvents = StreamController<LanAudioEvent>.broadcast();
      final clientLanEvents =
          StreamController<LanAudioEvent>.broadcast();
      h.hub.audio.attachLanAudio(LanAudioLink(events: hubLanEvents.stream));
      h.client.lanAudio = LanAudioLink(events: clientLanEvents.stream);
      await h.pair();

      // The client's `sync` announced the capability…
      final sync = recorded!.received
          .firstWhere((m) => m.t == MessageType.sync);
      final client = sync.b['client'] as Map<String, dynamic>;
      expect(client['lan_audio'], '1');
      // …the Hub recorded it on the connection…
      expect(h.hub.conns.first.lanAudio, isTrue);
      // …and offered its UDP route over the sealed channel. The
      // offer travels Hub -> client, so it never appears in the
      // Hub's inbound log: observe it on the client side, where
      // the mocked `com.simbridge/lan_audio` channel records the
      // client's `connect` to the offered route.
      await waitFor(
          () => lanMethodCalls.any((c) => c.method == 'connect'));
      final connectCall =
          lanMethodCalls.firstWhere((c) => c.method == 'connect');
      final offerArgs = connectCall.arguments as Map;
      expect(offerArgs['port'], 54321);
      expect(offerArgs['hosts'], ['192.168.1.2']);
      final offerKey = (offerArgs['key'] as Uint8List).toList();
      expect(offerKey.length, 32);

      // The client connected to the offer (mock) and answered with
      // the key echoed back; the Hub validated it.
      await waitFor(() => recorded!.received
          .any((m) => m.t == LanAudioMessage.answer));
      final answer = recorded!.received
          .firstWhere((m) => m.t == LanAudioMessage.answer);
      expect(LanAudioOffer.fromJson(answer.b)?.key, offerKey);
      await waitFor(() => h.hub.conns.first.lanAnswered);

      await hubLanEvents.close();
      await clientLanEvents.close();
      h.close();
    });

    test('no offer without an attached engine', () async {
      final h = ClientHarness.open();
      // No LanAudioLink attached to the Hub's audio session: the
      // sync still announces the flag, but no offer goes out — the
      // client never connects to a LAN route.
      await h.pair();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(lanMethodCalls.any((c) => c.method == 'connect'), isFalse);
      expect(h.hub.conns.first.lanAudio, isTrue);
      h.close();
    });

    test('a bad answer key is rejected', () async {
      // This test makes the client's `connect` fail, so the real
      // answer never goes out: only the forged one reaches the Hub.
      messenger.setMockMethodCallHandler(
        const MethodChannel('com.simbridge/lan_audio'),
        (call) async {
          lanMethodCalls.add(call);
          return switch (call.method) {
            'listen' => {'port': 54321, 'hosts': ['192.168.1.2']},
            'connect' => false,
            _ => null,
          };
        },
      );
      final h = ClientHarness.open();
      final hubLanEvents = StreamController<LanAudioEvent>.broadcast();
      final clientLanEvents =
          StreamController<LanAudioEvent>.broadcast();
      h.hub.audio.attachLanAudio(LanAudioLink(events: hubLanEvents.stream));
      h.client.lanAudio = LanAudioLink(events: clientLanEvents.stream);
      await h.pair();
      // The offer reached the client (it tried to connect, and the
      // mocked native side refused), so the Hub has an outstanding
      // offer key to validate against.
      await waitFor(
          () => lanMethodCalls.any((c) => c.method == 'connect'));
      // A forged answer (right shape, wrong key) must not count.
      final conn = h.hub.conns.first;
      h.hub.onMessage(
          conn,
          Message(LanAudioMessage.answer, b: LanAudioOffer(
            port: 54321,
            hosts: const ['192.168.1.2'],
            key: List<int>.filled(32, 9),
          ).toJson()));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(conn.lanAnswered, isFalse);
      await hubLanEvents.close();
      await clientLanEvents.close();
      h.close();
    });
  });

  group('call.resume', () {
    test('Hub dispatch answers with the audio flag', () async {
      final h = await AudioHarness.open();
      h.hub.startTimers();
      h.hub.onCall(_ringing);
      // Audio starts to the only client (standing ownership rule);
      // nothing dropped, so no proactive resume is pending — the
      // `call.resumed` below can only come from the dispatch.
      await waitFor(() => audioStartFor(h.clientListener) != null);
      expect(h.hub.audio.resumePending, isFalse);

      h.client.send(Message(CallResume.request,
          b: CallResume.requestBody(wantsAudio: true)));
      await waitFor(() => resumedFor(h.clientListener) != null);
      expect(CallResume.audioFlag(resumedFor(h.clientListener)!.b),
          isTrue);

      h.client.send(Message(CallResume.request,
          b: CallResume.requestBody(wantsAudio: false)));
      await waitFor(() => h.clientListener.messages
          .where((e) => e.$2.t == CallResume.resumed)
          .length == 2);
      expect(CallResume.audioFlag(resumedFor(h.clientListener)!.b),
          isFalse);
      await h.close();
    });

    test('client sends call.resume after a mid-call drop', () async {
      RecordingHub? recorded;
      final h = ClientHarness.open(makeHub: (data, factory, bridge) {
        final r = RecordingHub(data,
            connectionFactory: factory, audioBridge: bridge);
        recorded = r;
        return r;
      });
      await h.pair();
      h.hub.onCall(_ringing);
      h.client.answer('c1');
      await waitFor(() => h.store.audioStarted.isNotEmpty);
      // Drop the link mid-call; the reconnect loop brings it back.
      h.hub.conns.first.close('test drop');
      await waitFor(() => h.store.linkLost == 1);
      await waitFor(() => h.client.isConnected);
      // The client asks the Hub to resume the audio on the new
      // connection, and the Hub answers.
      await waitFor(() => recorded!.received
          .any((m) => m.t == CallResume.request));
      final resume = recorded!.received
          .firstWhere((m) => m.t == CallResume.request);
      expect(CallResume.audioFlag(resume.b), isTrue);
      await waitFor(() => h.store.audioStarted.length == 2);
      h.close();
    });

    test('call ended while down: resume answered, no audio restarts',
        () async {
      RecordingHub? recorded;
      final h = ClientHarness.open(makeHub: (data, factory, bridge) {
        final r = RecordingHub(data,
            connectionFactory: factory, audioBridge: bridge);
        recorded = r;
        return r;
      });
      await h.pair();
      h.hub.onCall(_ringing);
      h.client.answer('c1');
      await waitFor(() => h.store.audioStarted.isNotEmpty);
      h.hub.conns.first.close('test drop');
      await waitFor(() => h.store.linkLost == 1);
      // The call ends while the link is down: the client cannot
      // know (no `audio.stop` reached it), so it still asks to
      // resume — but the Hub must answer audio=0 and start no
      // audio on the new connection.
      h.hub.onCall(_ended);
      await waitFor(() => h.client.isConnected);
      await waitFor(() => recorded!.received
          .any((m) => m.t == CallResume.request));
      expect(h.hub.audio.running, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(h.store.audioStarted.length, 1);
      h.close();
    });
  });

  group('AppModel.sendSms sub', () {
    test('client path sends the sub to the Hub', () async {
      RecordingHub? recorded;
      final h = ClientHarness.open(makeHub: (data, factory, bridge) {
        final r = RecordingHub(data,
            connectionFactory: factory, audioBridge: bridge);
        recorded = r;
        return r;
      });
      await h.pair();
      final model = AppModel.real();
      model.attachClient(h.client);
      model.sendSms('+989121234567', 'سلام', sub: 2);
      await waitFor(() => recorded!.received
          .any((m) => m.t == MessageType.smsSend));
      final sent = recorded!.received
          .firstWhere((m) => m.t == MessageType.smsSend);
      expect(sent.b['to'], '+989121234567');
      expect(sent.b['body'], 'سلام');
      expect(sent.b['sub'], 2);
      h.close();
    });

    test('hub path sends the sub to the phone', () async {
      final data = FakeHubData();
      final hub = Hub(data,
          connectionFactory: (t) =>
              throw StateError('no transport in this test'));
      final model = AppModel.real();
      model.attachHub(hub);
      model.sendSms('+989121234567', 'سلام', sub: 3);
      await waitFor(() => data.sentSms.isNotEmpty);
      expect(data.sentSms.single['to'], '+989121234567');
      expect(data.sentSms.single['sub'], 3);
      hub.dispose();
    });
  });

  group('AppModel.pairedCentrals', () {
    test('iPhone side falls back to the single peer', () {
      final model = AppModel.real();
      model.isPaired = true;
      model.peerName = 'Galaxy A52';
      // No client attached: the fallback still names the peer.
      expect(model.pairedCentrals.single.name, 'Galaxy A52');
      expect(model.pairedCentrals.single.kind, 'iphone');
      expect(model.pairedCentrals.single.staticKey, isNull);
    });

    test('unpaired model lists nothing', () {
      expect(AppModel.real().pairedCentrals, isEmpty);
    });

    test('forget on the iPhone side unpairs', () {
      final model = AppModel.real();
      model.isPaired = true;
      model.peerName = 'Galaxy A52';
      model.forgetPairedCentral(model.pairedCentrals.single);
      expect(model.isPaired, isFalse);
    });

    test('fromCentral carries the KeyStore dates when recorded', () {
      final central = PairedCentral(
        List<int>.generate(65, (i) => i),
        name: 'آیفون فرهاد',
        kind: 'iphone',
        pairedAt: DateTime(2026, 12, 1),
        lastSeen: DateTime(2026, 12, 4),
      );
      final display = PairedDeviceDisplay.fromCentral(central);
      expect(display.pairedAt, DateTime(2026, 12, 1));
      expect(display.lastSeenAt, DateTime(2026, 12, 4));
      expect(display.staticKey, List<int>.generate(65, (i) => i));
    });
  });

  group('main.dart rekey persistence', () {
    test('savePeer keeps the next key across a reload', () async {
      final backend = MemoryKeyStoreBackend();
      final keys = KeyStore(backend: backend);
      await keys.init();
      final peerKey = P256.generate().publicEncoded;
      final nextKey = List<int>.generate(32, (i) => i + 1);
      // What main.dart does in `client.onPaired` (item 10).
      await keys.savePeer(peerKey, 'Android', nextKey: nextKey);
      final reloaded = KeyStore(backend: backend);
      await reloaded.init();
      expect(reloaded.peer?.nextKey, nextKey);
    });
  });
}
