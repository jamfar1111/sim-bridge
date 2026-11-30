// Tests for AppModel real-mode routing (finding 4): the model
// implements ClientStore, routes actions through the LinkClient
// (iOS) — never the demo simulation — with real pairing, optimistic
// SMS, and reconnect. The peer is a real Hub over FakeTransport
// (see ClientHarness in client_test.dart).
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bridge/src/link/link.dart';
import 'package:sim_bridge/src/protocol/protocol.dart';
import 'package:sim_bridge/src/ui/app_model.dart';

import 'client_test.dart' show ClientHarness, FakeClientAudioSink;
import 'link_test.dart' show waitFor;

/// A client whose Bluetooth state is scripted, for the link-loss
/// mapping test (finding U3): the real query goes through the BLE
/// transport, which the fake transports in these tests never are.
class _ScriptedBtClient extends LinkClient {
  _ScriptedBtClient({this.btState, this.btThrows = false})
      : super(
          transportFactory: () async =>
              throw StateError('no transport'),
          ownKey: P256.generate(),
          audioSink: FakeClientAudioSink(),
        );

  final String? btState;
  final bool btThrows;

  @override
  Future<String?> bluetoothState() async {
    if (btThrows) throw MissingPluginException('bluetoothState');
    return btState;
  }
}

void main() {
  group('AppModel real mode', () {
    late ClientHarness h;
    late AppModel model;

    setUp(() async {
      h = ClientHarness.open();
      model = AppModel.real();
      // The wiring main.dart does: the client's pairing callbacks
      // update the model, and the model is the client's store.
      h.client.onPaired = () {
        model.setPaired(h.client.peerName ?? 'Android');
      };
      h.client.onUnpaired = () {
        model.setUnpaired();
      };
      model.attachClient(h.client);
    });

    tearDown(() {
      model.dispose();
      h.close();
    });

    test('real pairing: QR code → link up, model paired', () async {
      final code = PairingCode(h.hubKeys.publicEncoded, h.token, 'Android');
      model.pair(code);
      // Finding B1: pairing is NOT reported until the handshake
      // completes — no optimistic isPaired, no success notice yet.
      expect(model.isPaired, isFalse);
      expect(model.isPairing, isTrue);
      expect(model.linkState, LinkState.handshaking);
      expect(model.notice, isNull);
      await waitFor(() => h.client.isConnected);
      await waitFor(() => model.isPaired && model.linkState.isConnected);
      expect(model.isPairing, isFalse);
      expect(model.notice, 'جفت‌سازی انجام شد');
      expect(model.peerName, 'Android');
      expect(h.hub.conns.length, 1);
    });

    test('pairing failure resets to unpaired with a retryable error (B1)',
        () async {
      // A short timeout and a wrong token: an expired code (5-minute
      // TTL) looks exactly like this — the Hub rejects every HELLO.
      final h2 = ClientHarness.open(
        pairingTimeout: const Duration(milliseconds: 500),
      );
      final model2 = AppModel.real();
      h2.client.onPaired = () {
        model2.setPaired(h2.client.peerName ?? 'Android');
      };
      h2.client.onUnpaired = () {
        model2.setUnpaired();
      };
      model2.attachClient(h2.client);
      model2.pair(PairingCode(
        h2.hubKeys.publicEncoded,
        P256.randomNonce(),
        'Android',
      ));
      expect(model2.isPaired, isFalse);
      expect(model2.isPairing, isTrue);
      await waitFor(() => model2.lastError != null);
      expect(model2.isPaired, isFalse);
      expect(model2.isPairing, isFalse);
      expect(model2.linkState, LinkState.unpaired);
      expect(model2.lastError, contains('جفت‌سازی انجام نشد'));
      // Not stuck: a fresh code can be tried right away.
      expect(model2.isPairing, isFalse);
      model2.dispose();
      h2.close();
    });

    test('call actions fail with a Persian error when the link is down (P3)',
        () async {
      // Client attached but never paired: no connection at all.
      model.answerCall('c1');
      expect(model.lastError, contains('پیوند برقرار نیست'));
      model.dismissError();
      model.rejectCall('c1');
      expect(model.lastError, contains('پیوند برقرار نیست'));
      model.dismissError();
      model.endCall('c1');
      expect(model.lastError, contains('پیوند برقرار نیست'));
      model.dismissError();
      model.holdCall('c1', true);
      expect(model.lastError, contains('پیوند برقرار نیست'));
      model.dismissError();
      model.takeCall('c1');
      expect(model.lastError, contains('پیوند برقرار نیست'));
      model.dismissError();
    });

    test('link loss maps the Bluetooth state instead of connecting (U3)',
        () async {
      final cases = <String?, LinkState>{
        'poweredOff': LinkState.poweredOff,
        'unauthorized': LinkState.unauthorized,
        'on': LinkState.connecting,
        'unknown': LinkState.connecting,
        null: LinkState.connecting,
      };
      for (final entry in cases.entries) {
        final client = _ScriptedBtClient(btState: entry.key);
        final m = AppModel.real();
        m.attachClient(client);
        m.applyLinkLost();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(m.linkState, entry.value,
            reason: 'bluetoothState=${entry.key}');
        m.dispose();
      }
      // A missing native method (MissingPluginException: the Swift
      // side is not there yet) falls back to connecting, not a crash.
      final throwing = _ScriptedBtClient(btThrows: true);
      final m = AppModel.real();
      m.attachClient(throwing);
      m.applyLinkLost();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(m.linkState, LinkState.connecting);
      m.dispose();
    });

    test('a failing CallKit never crashes the client or the model (I3)',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      // The CallKit methods channel has NO handler (the native side
      // is gone): every CallKit call throws MissingPluginException.
      // The event channel is mocked so the bridge can listen.
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('com.simbridge/callkit/events'),
        (call) async => null,
      );
      try {
        final h2 = ClientHarness.open();
        final model2 = AppModel.real();
        final kit = CallKitBridge();
        h2.client.onPaired = () {
          model2.setPaired(h2.client.peerName ?? 'Android');
        };
        model2.attachClient(h2.client, callKit: kit);
        await h2.pair();
        h2.hub.onCall(const CallInfo(
          cid: 'c1',
          num: '+989121234567',
          state: 'ringing',
          dir: 'in',
          hold: true,
        ));
        await waitFor(() => model2.callScreen != null);
        // Incoming call state is mirrored to CallKit (client
        // helper) and the answer is mirrored too (model helper):
        // both throw, both must be swallowed, and the call must
        // still go through the link.
        model2.answerCall('c1');
        await waitFor(() => h2.data.answered.isNotEmpty);
        expect(h2.data.answered.single, 'c1');
        expect(model2.lastError, isNull);
        expect(h2.client.isConnected, isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 200));
        model2.dispose();
        h2.close();
      } finally {
        messenger.setMockMethodCallHandler(
          const MethodChannel('com.simbridge/callkit/events'),
          null,
        );
      }
    });

    test('sync applies SMS, calls and contacts to the model', () async {
      h.data.unread = [1];
      h.data.sms.add(const Sms(
        id: 1,
        thread: 5,
        addr: '+989121234567',
        body: 'سلام',
        date: 1000,
        box: 1,
        read: false,
      ));
      h.data.contacts.add(const Contact(
        id: 1,
        name: 'سارا احمدی',
        phones: [Phone('+989121234567', 'mobile')],
        emails: [],
        starred: true,
      ));
      await h.pair();
      await waitFor(() => model.sms.isNotEmpty);
      expect(model.sms.single.body, 'سلام');
      expect(model.conversations.single.address, '+989121234567');
      expect(model.unreadTotal, 1);
      await waitFor(() => model.contacts.isNotEmpty);
      expect(model.contacts.single.name, 'سارا احمدی');
      expect(model.nameFor('+989121234567'), 'سارا احمدی');
    });

    test('dial, answer and end go through the link', () async {
      await h.pair();
      model.dial('+989121234567');
      await waitFor(() => h.data.dialed.isNotEmpty);
      expect(h.data.dialed.single.$1, '+989121234567');
      // The dialed reply arrives: no error.
      await waitFor(() => model.lastError == null);
      // An incoming call rings on the model, then is answered.
      h.hub.onCall(const CallInfo(
        cid: 'c1',
        num: '+989121234567',
        name: 'سارا احمدی',
        state: 'ringing',
        dir: 'in',
        hold: true,
      ));
      await waitFor(() => model.callScreen != null);
      expect(model.callScreen!.state, 'ringing');
      expect(model.showCallScreen, isTrue);
      model.answerCall('c1');
      await waitFor(() => h.data.answered.isNotEmpty);
      expect(h.data.answered.single, 'c1');
      model.endCall('c1');
      await waitFor(() => h.data.ended.isNotEmpty);
      expect(h.data.ended.single, 'c1');
    });

    test('mute toggles the uplink mute on the Hub', () async {
      await h.pair();
      h.hub.onCall(const CallInfo(
        cid: 'c1',
        num: '+989121234567',
        state: 'ringing',
        dir: 'in',
        hold: true,
      ));
      await waitFor(() => model.callScreen != null);
      model.answerCall('c1');
      await waitFor(() => h.data.answered.isNotEmpty);
      model.toggleMute();
      expect(model.callScreen!.muted, isTrue);
      await waitFor(() => h.hub.audio.uplinkMuted);
      model.toggleMute();
      expect(model.callScreen!.muted, isFalse);
      await waitFor(() => !h.hub.audio.uplinkMuted);
    });

    test('sendSms is optimistic, then replaced by the real message',
        () async {
      await h.pair();
      model.sendSms('+989121234567', 'سلام، چطوری؟');
      // Optimistic outbox copy, visible at once.
      expect(model.sms.single.box, 4);
      expect(model.sms.single.body, 'سلام، چطوری؟');
      await waitFor(() => h.data.sentSms.isNotEmpty);
      h.hub.smsResult(h.data.lastLocalId!, true, 'sent', null);
      await waitFor(
          () => model.sms.any((m) => m.box == 2 && m.id < 0));
      // The phone reports the sent message: the temp copy is
      // replaced by the real one (same address/body, stamped now).
      h.hub.onSms(
        Sms(
          id: 42,
          thread: 5,
          addr: '+989121234567',
          body: 'سلام، چطوری؟',
          date: DateTime.now().millisecondsSinceEpoch,
          box: 2,
          read: true,
        ),
        blocked: false,
      );
      await waitFor(() => model.sms.any((m) => m.id == 42));
      expect(model.sms.where((m) => m.id < 0), isEmpty);
      expect(model.sms.singleWhere((m) => m.id == 42).body,
          'سلام، چطوری؟');
    });

    test('markThreadRead and toggleStar go through the link', () async {
      h.data.sms.add(const Sms(
        id: 1,
        thread: 5,
        addr: '+989121234567',
        body: 'سلام',
        date: 1000,
        box: 1,
        read: false,
      ));
      h.data.contacts.add(const Contact(
        id: 1,
        name: 'سارا احمدی',
        phones: [Phone('+989121234567', 'mobile')],
        emails: [],
        starred: false,
      ));
      await h.pair();
      await waitFor(() => model.sms.isNotEmpty);
      model.markThreadRead(5);
      await waitFor(() => h.data.markedRead.isNotEmpty);
      expect(h.data.markedRead.single, (5, 1));
      await waitFor(() => model.contacts.isNotEmpty);
      model.toggleStar(model.contacts.single);
      expect(model.contacts.single.starred, isTrue);
      // The contact.result reply keeps the optimistic flip.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(model.contacts.single.starred, isTrue);
    });

    test('setNet sends net.set; the reply updates the state', () async {
      await h.pair();
      model.setNet('hotspot', true);
      expect(model.netState['hotspot'], isTrue);
      await waitFor(() => model.netState.containsKey('share'));
      expect(model.netState['share'], isFalse);
    });

    test('take moves the call audio to this iPhone', () async {
      await h.pair();
      h.hub.onCall(const CallInfo(
        cid: 'c1',
        num: '+989121234567',
        state: 'ringing',
        dir: 'in',
        hold: true,
      ));
      await waitFor(() => model.callScreen != null);
      model.takeCall('c1');
      await waitFor(() => h.hub.audio.owner != null);
      expect(h.hub.audio.target, isNotNull);
    });

    test('link loss shows connecting; reconnect restores it', () async {
      await h.pair();
      await waitFor(() => model.linkState.isConnected);
      h.hub.conns.first.close('test drop');
      await waitFor(() => model.linkState == LinkState.connecting);
      await waitFor(() => model.linkState.isConnected);
    });

    test('unpair tells the Hub and clears the model', () async {
      await h.pair();
      model.unpair();
      await waitFor(() => h.data.unpairKey != null);
      expect(model.isPaired, isFalse);
      expect(model.linkState, LinkState.unpaired);
      expect(model.client?.isPaired, isFalse);
    });
  });

  group('AppModel ClientStore (no link)', () {
    test('sync.ids prunes deleted messages only on the last page',
        () {
      final model = AppModel.real();
      model.applySmsBatch(const [
        Sms(id: 1, thread: 1, addr: 'a', body: 'one', date: 1, box: 1, read: true),
        Sms(id: 2, thread: 1, addr: 'a', body: 'two', date: 2, box: 1, read: true),
        Sms(id: 3, thread: 1, addr: 'a', body: 'three', date: 3, box: 1, read: true),
      ], more: false);
      expect(model.sms.length, 3);
      model.applySyncIds(smsRanges: const [
        [1, 1]
      ], callRanges: const [], more: true);
      expect(model.sms.length, 3);
      model.applySyncIds(smsRanges: const [
        [3, 3]
      ], callRanges: const [], more: false);
      expect(model.sms.map((m) => m.id), [1, 3]);
      model.dispose();
    });

    test('call state ends the screen; unread ids mark read state', () {
      final model = AppModel.real();
      model.applySmsBatch(const [
        Sms(id: 1, thread: 5, addr: 'a', body: 'x', date: 1, box: 1, read: true),
        Sms(id: 2, thread: 5, addr: 'a', body: 'y', date: 2, box: 1, read: false),
      ], more: false);
      model.applySmsUnread([2], all: true);
      expect(model.sms.firstWhere((m) => m.id == 1).read, isTrue);
      expect(model.sms.firstWhere((m) => m.id == 2).read, isFalse);
      model.applyCallState(const CallInfo(
        cid: 'c1',
        num: '+989121234567',
        state: 'ringing',
        dir: 'in',
        hold: true,
      ));
      expect(model.callScreen!.state, 'ringing');
      model.applyCallState(const CallInfo(
        cid: 'c1',
        num: '+989121234567',
        state: 'ended',
        dir: 'in',
        hold: false,
      ));
      expect(model.liveCalls, isEmpty);
      expect(model.callScreen, isNull);
      model.dispose();
    });

    test('audio start/stop and status update the model', () {
      final model = AppModel.real();
      model.applyAudioStarted(codec: 'opus', rate: 16000);
      expect(model.audioActive, isTrue);
      expect(model.audioCodec, 'opus');
      model.applyAudioStopped();
      expect(model.audioActive, isFalse);
      model.applyStatus({'device': 'Galaxy A52', 'battery': 55});
      expect(model.battery, 55);
      model.dispose();
    });

    test('flash does not clear lastError (U5)', () {
      final model = AppModel.real();
      model.fail('راه‌اندازی پیوند ناموفق بود؛ حالت نمایشی فعال شد.');
      expect(model.lastError, isNotNull);
      model.flash('جفت‌سازی انجام شد');
      expect(model.lastError,
          'راه‌اندازی پیوند ناموفق بود؛ حالت نمایشی فعال شد.');
      expect(model.notice, 'جفت‌سازی انجام شد');
      model.dispose();
    });

    test('shortTime uses Persian month names and digits (U7)', () {
      final now = DateTime.now();
      final todayMs = DateTime(now.year, now.month, now.day, 9, 5)
          .millisecondsSinceEpoch;
      expect(shortTime(todayMs), '۰۹:۰۵');
      final yesterdayMs = DateTime(now.year, now.month, now.day)
          .subtract(const Duration(days: 1))
          .add(const Duration(hours: 12))
          .millisecondsSinceEpoch;
      expect(shortTime(yesterdayMs), 'دیروز');
      final oldMs =
          DateTime(2020, 3, 15, 10, 30).millisecondsSinceEpoch;
      expect(shortTime(oldMs), '۱۵ مارس');
      final janMs = DateTime(2020, 1, 2, 8, 0).millisecondsSinceEpoch;
      expect(shortTime(janMs), '۲ ژانویه');
    });

    test('formatDuration and liveDuration use Persian digits (U7)', () {
      expect(formatDuration(95), '۰۱:۳۵');
      expect(formatDuration(0), '۰۰:۰۰');
      expect(formatDuration(3600), '۶۰:۰۰');
      expect(liveDuration(null), '۰۰:۰۰');
      expect(
        liveDuration(DateTime.now().subtract(const Duration(seconds: 5))),
        matches(RegExp(r'^[۰-۹]{2}:[۰-۹]{2}$')),
      );
    });
  });
}
