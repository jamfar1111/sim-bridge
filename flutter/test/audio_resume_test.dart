// Tests for call resume after a short BLE drop (EasyCall
// comparison, 2026-12-04 §2-9): after a peer restart mid-call the
// replacement connection gets `call.resumed` with the audio flag,
// and the audio route is renegotiated.
//
// Two levels: the Hub-level proactive path (the audio session sends
// `call.resumed` itself when it restarts onto the replacement
// connection) and the session-level `resumeCall` answer to a
// `call.resume` request.
//
// NOTE: the Hub dispatch for `call.resume` and the client-side send
// are the coordinator's wiring (Hub/LinkClient are owned elsewhere);
// these tests cover the session behaviour that wiring calls into.
// SMS/data snapshot restore after a drop is already the `sync`
// re-run: the client sends `sync` on every `onEstablished`
// (LinkClient), and the Hub answers with the full batches + ids, so
// no new code was needed for that half.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bridge/src/link/link.dart';
import 'package:sim_bridge/src/protocol/protocol.dart';

import 'audio_session_test.dart' show AudioHarness, FakeAudioBridge;
import 'link_test.dart' show CollectingListener, waitFor;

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

Message? audioStartFor(CollectingListener listener) {
  final found = listener.messages
      .where((e) => e.$2.t == MessageType.audioStart)
      .toList();
  return found.isEmpty ? null : found.last.$2;
}

Message? resumedFor(CollectingListener listener) {
  final found = listener.messages
      .where((e) => e.$2.t == CallResume.resumed)
      .toList();
  return found.isEmpty ? null : found.last.$2;
}

/// A fresh connection from the same phone (new transport, same
/// pairing token) after the old one dropped.
Future<(CentralConnection, CollectingListener)> reconnect(
    AudioHarness h) async {
  final keys = P256.generate();
  final (a, b) = FakeTransport.pair();
  final listener = CollectingListener();
  final central = CentralConnection(
    b,
    listener,
    CentralKeys(
      staticKey: keys,
      peerStatic: h.peripheralKeys.publicEncoded,
      token: h.token,
    ),
  );
  h.hub.onTransport(a);
  central.start();
  await waitFor(() => central.isUp);
  central.send(Message(MessageType.sync, b: {
    'sms': 0,
    'calls': 0,
    'contacts': '',
    'codecs': ['opus', 'pcmu'],
    'client': {'kind': 'iphone', 'name': 'Test iPhone'},
  }));
  return (central, listener);
}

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

  Future<AudioHarness> startCall() async {
    final h = await AudioHarness.open();
    // Production starts these in the link service; the harness does
    // not. The 1 s audio tick is what re-runs reconcile after the
    // peer's `sync` lands (codec upgrade on resume).
    h.hub.startTimers();
    h.hub.onCall(_ringing);
    h.client.send(Message(MessageType.callAnswer, b: {'cid': 'c1'}));
    await waitFor(() => audioStartFor(h.clientListener) != null);
    return h;
  }

  group('call resume (proactive, Hub level)', () {
    test('drop mid-call then reconnect: call.resumed + audio restarts',
        () async {
      final h = await startCall();
      expect(h.hub.audio.running, isTrue);
      // The link drops mid-call.
      h.peripheral.close();
      await waitFor(() => h.hub.audio.resumePending);
      expect(h.hub.audio.running, isFalse);
      // The peer restarts on a fresh transport.
      final (central2, listener2) = await reconnect(h);
      await waitFor(() => resumedFor(listener2) != null);
      expect(CallResume.audioFlag(resumedFor(listener2)!.b), isTrue);
      // ...and the audio path is renegotiated onto the new link.
      // The first audio.start goes out before the peer's `sync`
      // arrives (default codec pcmu); once the sync lands the
      // session upgrades to Opus on the Hub's 1 s audio tick.
      await waitFor(
          () => audioStartFor(listener2)?.b['codec'] == 'opus');
      expect(audioStartFor(listener2)!.b['rate'], 16000);
      expect(h.hub.audio.running, isTrue);
      central2.close();
      await h.close();
    });

    test('call ends before the reconnect: no resume', () async {
      final h = await startCall();
      h.peripheral.close();
      await waitFor(() => h.hub.audio.resumePending);
      // The call ends while the link is down: nothing to resume.
      h.hub.onCall(_ended);
      expect(h.hub.audio.resumePending, isFalse);
      final (central2, listener2) = await reconnect(h);
      // Let the reconcile + timers settle, then assert no resume.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(resumedFor(listener2), isNull);
      expect(audioStartFor(listener2), isNull);
      central2.close();
      await h.close();
    });
  });

  group('AudioSession.resumeCall', () {
    test('answers a call.resume request with audio=1 and restarts',
        () async {
      final bridge = FakeAudioBridge();
      final session = AudioSession(bridge: bridge);
      final peripheralKeys = P256.generate();
      final centralKeys = P256.generate();
      final token = P256.randomNonce();

      Future<(PeripheralConnection, CentralConnection, CollectingListener)>
          openPair() async {
        final (a, b) = FakeTransport.pair();
        final cListener = CollectingListener();
        final peripheral = PeripheralConnection(
          a,
          CollectingListener(),
          PeripheralKeys(staticKey: peripheralKeys, openToken: token),
        );
        final central = CentralConnection(
          b,
          cListener,
          CentralKeys(
            staticKey: centralKeys,
            peerStatic: peripheralKeys.publicEncoded,
            token: token,
          ),
        );
        peripheral.start();
        central.start();
        await waitFor(() => peripheral.isUp && central.isUp);
        return (peripheral, central, cListener);
      }

      final (p1, c1, cListener1) = await openPair();
      // The Hub normally sets these from the peer's `sync`; the
      // session reads them, so set them directly here.
      p1.codecs = ['opus', 'pcmu'];
      session.claim(p1);
      session.reconcile([p1], callWantsAudio: true);
      await waitFor(() => audioStartFor(cListener1) != null);
      expect(session.running, isTrue);

      // Drop mid-call.
      p1.close();
      session.reconcile([], callWantsAudio: true);
      expect(session.resumePending, isTrue);
      expect(session.running, isFalse);

      // The peer restarts and asks to resume with audio.
      final (p2, c2, cListener2) = await openPair();
      p2.codecs = ['opus', 'pcmu'];
      session.resumeCall(p2,
          wantsAudio: true, callWantsAudio: true, live: [p2]);
      await waitFor(() => resumedFor(cListener2) != null);
      expect(CallResume.audioFlag(resumedFor(cListener2)!.b), isTrue);
      expect(session.resumePending, isFalse);
      expect(session.running, isTrue);
      await waitFor(() => audioStartFor(cListener2) != null);
      expect(audioStartFor(cListener2)!.b['rate'], 16000);
      expect(
          bridge.calls, contains('startCapture:16000:auto:auto'));

      p2.close();
      c1.close();
      c2.close();
    });

    test('resume without audio reports audio=0, fresh audio may follow',
        () async {
      final bridge = FakeAudioBridge();
      final session = AudioSession(bridge: bridge);
      final peripheralKeys = P256.generate();
      final centralKeys = P256.generate();
      final token = P256.randomNonce();

      Future<(PeripheralConnection, CentralConnection, CollectingListener)>
          openPair() async {
        final (a, b) = FakeTransport.pair();
        final cListener = CollectingListener();
        final peripheral = PeripheralConnection(
          a,
          CollectingListener(),
          PeripheralKeys(staticKey: peripheralKeys, openToken: token),
        );
        final central = CentralConnection(
          b,
          cListener,
          CentralKeys(
            staticKey: centralKeys,
            peerStatic: peripheralKeys.publicEncoded,
            token: token,
          ),
        );
        peripheral.start();
        central.start();
        await waitFor(() => peripheral.isUp && central.isUp);
        return (peripheral, central, cListener);
      }

      final (p1, c1, cListener1) = await openPair();
      // The Hub normally sets these from the peer's `sync`; the
      // session reads them, so set them directly here.
      p1.codecs = ['opus', 'pcmu'];
      session.claim(p1);
      session.reconcile([p1], callWantsAudio: true);
      await waitFor(() => audioStartFor(cListener1) != null);
      p1.close();
      session.reconcile([], callWantsAudio: true);

      final (p2, c2, cListener2) = await openPair();
      p2.codecs = ['opus', 'pcmu'];
      // The peer resumes the call but it is not currently its audio
      // call (answered on the Android phone): the reply says no
      // *continuing* audio — but the standing ownership rule still
      // starts a fresh audio path to the only live client, like
      // EasyCall's `startAudio` when no audio call is active.
      session.resumeCall(p2,
          wantsAudio: false, callWantsAudio: true, live: [p2]);
      await waitFor(() => resumedFor(cListener2) != null);
      expect(CallResume.audioFlag(resumedFor(cListener2)!.b), isFalse);
      await waitFor(() => audioStartFor(cListener2) != null);
      expect(session.running, isTrue);

      p2.close();
      c1.close();
      c2.close();
    });
  });
}
