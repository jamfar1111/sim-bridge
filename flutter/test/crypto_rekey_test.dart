// Tests for key rotation (rekey) after pairing and multi-device
// storage (protocol §6, after EasyCall).
//
// - the `next` key is derived from the pairing token by HKDF and
//   replaces the pairing secret once the central's first
//   authenticated `sync` carries `"rekey": "1"`;
// - the peripheral accepts both the current and the next pairing
//   secret until the rotation is confirmed, so a lost `rekey` never
//   locks the peer out;
// - a copied QR stops working after the first registration;
// - up to 8 paired devices are stored, each with its own secret
//   state and timestamps, and each forgettable on its own.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bridge/src/link/link.dart';
import 'package:sim_bridge/src/protocol/protocol.dart';

import 'audio_session_test.dart' show FakeAudioBridge;
import 'client_test.dart' show FakeClientAudioSink, FakeClientStore;
import 'link_test.dart' show FakeHubData, waitFor;
import 'protocol_vectors_test.dart' show loadVectors, unhex;

P256KeyPair _kp(Map<String, dynamic> h, String priv, String pub) =>
    P256.keyPairFromScalar(
        unhex(h[priv] as String), unhex(h[pub] as String));

/// A Hub wired to a real [KeyStore] exactly like the production
/// [AndroidLinkService] wires it, plus raw central connections over
/// fake transport pairs.
class RekeyHub {
  RekeyHub._(this.keys, this.data, this.code) {
    late final Hub hub;
    hub = Hub(
      data,
      connectionFactory: (t) {
        final c = PeripheralConnection(
          t,
          hub,
          PeripheralKeys(
            staticKey: keys.ownKey,
            pairedCentrals: keys.pairedCentrals,
            openToken: keys.currentToken,
            tokenFor: keys.tokenFor,
            pskCandidatesFor: keys.pskCandidatesFor,
          ),
        );
        peripheral = c;
        return c;
      },
      audioBridge: FakeAudioBridge(),
    );
    _hub = hub;
    hub.onPaired = (c) {
      final key = c.peerKey;
      if (key != null) {
        unawaited(keys.addPairedCentral(
          PairedCentral(key, name: c.name, kind: c.kind),
        ));
        unawaited(keys.completePairing(key));
      }
    };
    hub.onRekey = (key) {
      unawaited(keys.rotatePairedSecret(key));
    };
  }

  final KeyStore keys;
  final FakeHubData data;
  final PairingCode code;

  PeripheralConnection? peripheral;
  final List<CentralConnection> _centrals = [];
  late final Hub _hub;

  Hub get hub => _hub;

  static Future<RekeyHub> open() async {
    final keys = KeyStore(backend: MemoryKeyStoreBackend());
    await keys.init();
    final code = await keys.openPairing('Galaxy A52');
    return RekeyHub._(keys, FakeHubData(), code);
  }

  /// Connects a central with [keys] over a fresh fake transport and
  /// waits until the session is up on both sides.
  Future<CentralConnection> connectCentral(
    P256KeyPair centralKeys, {
    List<int>? token,
  }) async {
    final (a, b) = FakeTransport.pair();
    final listener = _CollectingListener();
    final central = CentralConnection(
      b,
      listener,
      CentralKeys(
        staticKey: centralKeys,
        peerStatic: keys.ownKey.publicEncoded,
        token: token,
      ),
    );
    _centrals.add(central);
    hub.onTransport(a);
    central.start();
    await waitFor(() => peripheral!.isUp && central.isUp);
    return central;
  }

  Future<void> close() async {
    hub.stopTimers();
    for (final c in _centrals) {
      c.close();
    }
    peripheral?.close();
  }
}

class _CollectingListener implements ConnectionListener {
  final List<(LinkConnection, bool)> established = [];
  final List<(LinkConnection, Message)> messages = [];

  @override
  bool admits(LinkConnection c) => true;

  @override
  void onEstablished(LinkConnection c, bool newlyPaired) {
    established.add((c, newlyPaired));
  }

  @override
  void onMessage(LinkConnection c, Message m) {
    messages.add((c, m));
  }

  @override
  void onAudio(LinkConnection c, List<int> payload) {}

  @override
  void onClosed(LinkConnection c) {}
}

void main() {
  group('deriveNext', () {
    test('matches the rekey vector and chains', () {
      final vectors = loadVectors();
      final r = vectors['rekey'] as Map<String, dynamic>;
      final token = unhex(r['token'] as String);
      final next = KeySchedule.deriveNext(token);
      expect(hexEncode(next), r['next']);
      expect(hexEncode(KeySchedule.deriveNext(next)), r['next_next']);
      expect(next, isNot(token));
      expect(next, hasLength(32));
      // A different token derives a different next key.
      expect(KeySchedule.deriveNext(List<int>.filled(16, 9)),
          isNot(next));
    });
  });

  group('both keys accepted', () {
    test('peripheral accepts a FIN derived with the token or with next',
        () {
      final vectors = loadVectors();
      final r = vectors['rekey'] as Map<String, dynamic>;
      final h = (vectors['handshakes'] as List)[0] as Map<String, dynamic>;
      final token = unhex(r['token'] as String);
      final next = KeySchedule.deriveNext(token);
      final sP = _kp(r, 's_P_priv', 'S_P');
      final eP = _kp(r, 'e_P_priv', 'E_P');
      final sC = _kp(r, 's_C_priv', 'S_C');
      final eC = _kp(r, 'e_C_priv', 'E_C');

      // With the original token: the first candidate verifies.
      final cToken = CentralHandshake(sC, unhex(r['S_P'] as String),
          token: token, ephemeral: eC, nonce: unhex(r['n_C'] as String));
      final pToken = PeripheralHandshake(sP,
          ephemeral: eP, nonce: unhex(r['n_P'] as String));
      final ackToken = pToken.receiveHello(cToken.hello(),
          pskCandidatesFor: (_) => [token, next]);
      final (_, finToken) = cToken.receive(ackToken);
      expect(hexEncode(cToken.keys!.c2p), h['k_c2p']);
      expect(hexEncode(cToken.keys!.p2c), h['k_p2c']);
      pToken.receiveFinish(finToken);
      expect(bytesEqual(pToken.acceptedPsk!, token), isTrue);

      // With the derived next key: the second candidate verifies,
      // and the session keys are the rekey vector's.
      final cNext = CentralHandshake(sC, unhex(r['S_P'] as String),
          token: next, ephemeral: eC, nonce: unhex(r['n_C'] as String));
      final pNext = PeripheralHandshake(sP,
          ephemeral: eP, nonce: unhex(r['n_P'] as String));
      final ackNext = pNext.receiveHello(cNext.hello(),
          pskCandidatesFor: (_) => [token, next]);
      final (_, finNext) = cNext.receive(ackNext);
      expect(hexEncode(cNext.keys!.c2p), r['k_c2p']);
      expect(hexEncode(cNext.keys!.p2c), r['k_p2c']);
      pNext.receiveFinish(finNext);
      expect(bytesEqual(pNext.acceptedPsk!, next), isTrue);
    });

    test('a FIN derived with an unrelated token fails', () {
      final sP = P256.generate();
      final sC = P256.generate();
      final token = List<int>.filled(16, 7);
      final next = KeySchedule.deriveNext(token);
      final c = CentralHandshake(sC, sP.publicEncoded,
          token: List<int>.filled(16, 8));
      final p = PeripheralHandshake(sP);
      final ack = p.receiveHello(c.hello(),
          pskCandidatesFor: (_) => [token, next]);
      expect(ack.kind, RecordKind.helloAck);
      final (_, fin) = c.receive(ack);
      expect(() => p.receiveFinish(fin),
          throwsA(isA<SessionException>()));
    });
  });

  group('copied QR stops working', () {
    test('a second device with the same token is rejected', () async {
      final keys = KeyStore(backend: MemoryKeyStoreBackend());
      await keys.init();
      final code = await keys.openPairing('Galaxy A52');
      final first = P256.generate();
      final second = P256.generate();
      await keys.addPairedCentral(PairedCentral(first.publicEncoded));
      await keys.completePairing(first.publicEncoded);
      // Pairing is closed: the open token is gone.
      expect(keys.currentToken, isNull);
      // The first central may still repeat its HELLO within grace.
      expect(keys.pskCandidatesFor(first.publicEncoded), isNotEmpty);
      // A different central presenting the copied token gets nothing.
      expect(keys.pskCandidatesFor(second.publicEncoded), isEmpty);
      expect(keys.tokenFor(second.publicEncoded), isNull);
      final p = PeripheralHandshake(keys.ownKey);
      final c = CentralHandshake(
          second, keys.ownKey.publicEncoded, token: code.token);
      final reply = p.receiveHello(c.hello(),
          pskCandidatesFor: keys.pskCandidatesFor);
      expect(reply,
          Record(RecordKind.reject, [RejectReason.pairingClosed]));
    });

    test('the old token cannot pair a new device after rotation',
        () async {
      final keys = KeyStore(backend: MemoryKeyStoreBackend());
      await keys.init();
      final code = await keys.openPairing('Galaxy A52');
      final central = P256.generate().publicEncoded;
      await keys.addPairedCentral(PairedCentral(central));
      await keys.completePairing(central);
      await keys.rotatePairedSecret(central);
      final rotated = keys.pairedCentrals.single;
      expect(rotated.secret, KeySchedule.deriveNext(code.token));
      // A new device with the copied token: no candidates at all.
      final other = P256.generate();
      expect(keys.pskCandidatesFor(other.publicEncoded), isEmpty);
      final p = PeripheralHandshake(keys.ownKey);
      final c = CentralHandshake(
          other, keys.ownKey.publicEncoded, token: code.token);
      expect(
          p.receiveHello(c.hello(),
              pskCandidatesFor: keys.pskCandidatesFor),
          Record(RecordKind.reject, [RejectReason.pairingClosed]));
    });
  });

  group('KeyStore rotation and multi-device store', () {
    test('rotation replaces the secret, keeps the previous, is idempotent',
        () async {
      final keys = KeyStore(backend: MemoryKeyStoreBackend());
      await keys.init();
      final code = await keys.openPairing('Galaxy A52');
      final central = P256.generate().publicEncoded;
      await keys.addPairedCentral(PairedCentral(central, name: 'iPhone'));
      // No secret yet: rotation refuses.
      expect(await keys.rotatePairedSecret(central), isFalse);
      await keys.completePairing(central);
      var rec = keys.pairedCentrals.single;
      expect(rec.secret, code.token);
      expect(rec.previousSecret, isNull);
      expect(rec.pairedAt, isNotNull);
      expect(rec.lastSeen, isNotNull);

      // Candidates before rotation: current + derived next.
      final before = keys.pskCandidatesFor(central);
      expect(before.length, 2);
      expect(bytesEqual(before[0], code.token), isTrue);
      expect(bytesEqual(before[1], KeySchedule.deriveNext(code.token)),
          isTrue);

      expect(await keys.rotatePairedSecret(central), isTrue);
      rec = keys.pairedCentrals.single;
      final next = KeySchedule.deriveNext(code.token);
      expect(rec.secret, next);
      expect(rec.previousSecret, code.token);
      expect(rec.rotatedAt, isNotNull);

      // A second rotation is a no-op (never rotates twice).
      expect(await keys.rotatePairedSecret(central), isTrue);
      expect(keys.pairedCentrals.single.secret, next);
      expect(keys.pairedCentrals.single.previousSecret, code.token);

      // Candidates after rotation: current, previous (grace), next.
      final after = keys.pskCandidatesFor(central);
      expect(after.length, 3);
      expect(bytesEqual(after[0], next), isTrue);
      expect(bytesEqual(after[1], code.token), isTrue);
      expect(bytesEqual(after[2], KeySchedule.deriveNext(next)), isTrue);

      // Unknown device: no rotation, no candidates.
      expect(
          await keys.rotatePairedSecret(
              P256.generate().publicEncoded),
          isFalse);
      expect(keys.pskCandidatesFor(P256.generate().publicEncoded),
          isEmpty);
    });

    test('a repeat completion after rotation never clobbers the secret',
        () async {
      final keys = KeyStore(backend: MemoryKeyStoreBackend());
      await keys.init();
      final code = await keys.openPairing('Galaxy A52');
      final central = P256.generate().publicEncoded;
      await keys.addPairedCentral(PairedCentral(central));
      await keys.completePairing(central);
      await keys.rotatePairedSecret(central);
      final next = KeySchedule.deriveNext(code.token);
      // The central lost our FIN and repeats its pair HELLO.
      await keys.completePairing(central);
      expect(keys.pairedCentrals.single.secret, next);
      expect(keys.pairedCentrals.single.previousSecret, code.token);
    });

    test('up to 8 devices: the least-recently-seen is evicted', () async {
      final keys = KeyStore(backend: MemoryKeyStoreBackend());
      await keys.init();
      expect(KeyStore.maxPairedDevices, 8);
      final added = <List<int>>[];
      for (var i = 0; i < 8; i++) {
        final k = P256.generate().publicEncoded;
        added.add(k);
        await keys.addPairedCentral(PairedCentral(
          k,
          name: 'Device $i',
          lastSeen: DateTime(2026, 1, i + 1),
        ));
      }
      expect(keys.pairedCentrals, hasLength(8));
      // The ninth device evicts the least-recently-seen (Device 0).
      final ninth = P256.generate().publicEncoded;
      await keys.addPairedCentral(PairedCentral(
        ninth,
        name: 'Device 8',
        lastSeen: DateTime(2026, 1, 9),
      ));
      expect(keys.pairedCentrals, hasLength(8));
      expect(
          keys.pairedCentrals.any((c) => c.matches(added[0])), isFalse);
      expect(
          keys.pairedCentrals.any((c) => c.matches(ninth)), isTrue);
      // Re-adding a known device renames it without growing the list.
      await keys.addPairedCentral(PairedCentral(
        added[1],
        name: 'Device 1 renamed',
        lastSeen: DateTime(2026, 1, 10),
      ));
      expect(keys.pairedCentrals, hasLength(8));
      expect(
          keys.pairedCentrals
              .firstWhere((c) => c.matches(added[1]))
              .name,
          'Device 1 renamed');
    });

    test('markPairedCentralSeen refreshes lastSeen', () async {
      final keys = KeyStore(backend: MemoryKeyStoreBackend());
      await keys.init();
      final k = P256.generate().publicEncoded;
      await keys.addPairedCentral(PairedCentral(
        k,
        lastSeen: DateTime(2026, 1, 1),
      ));
      final before =
          keys.pairedCentrals.single.lastSeen!;
      await keys.markPairedCentralSeen(k);
      expect(keys.pairedCentrals.single.lastSeen!.isAfter(before),
          isTrue);
      // Unknown key: no-op, no throw.
      await keys.markPairedCentralSeen(P256.generate().publicEncoded);
    });

    test('per-device forget removes only that device, secrets intact',
        () async {
      final keys = KeyStore(backend: MemoryKeyStoreBackend());
      await keys.init();
      final devices = <List<int>>[];
      for (var i = 0; i < 3; i++) {
        final code = await keys.openPairing('Galaxy A52');
        final central = P256.generate().publicEncoded;
        devices.add(central);
        await keys.addPairedCentral(
            PairedCentral(central, name: 'Device $i'));
        await keys.completePairing(central);
        // Rotate the middle device only.
        if (i == 1) await keys.rotatePairedSecret(central);
        expect(keys.pairedCentrals.length, i + 1);
        // (openPairing per device is only a test convenience: each
        // code's token belongs to its own device.)
        expect(code.token, hasLength(16));
      }
      final middle = keys.pairedCentrals[1];
      expect(middle.previousSecret, isNotNull);
      await keys.removePairedCentral(devices[1]);
      expect(keys.pairedCentrals, hasLength(2));
      expect(keys.pairedCentrals.any((c) => c.matches(devices[1])),
          isFalse);
      expect(keys.pairedCentrals.any((c) => c.matches(devices[0])),
          isTrue);
      expect(keys.pairedCentrals.any((c) => c.matches(devices[2])),
          isTrue);
      // The survivors keep their secrets.
      expect(keys.pairedCentrals[0].secret, isNotNull);
      expect(keys.pairedCentrals[1].secret, isNotNull);
      // Forgetting an unknown key changes nothing.
      await keys.removePairedCentral(P256.generate().publicEncoded);
      expect(keys.pairedCentrals, hasLength(2));
    });

    test('device metadata survives a reload over the same backend',
        () async {
      final backend = MemoryKeyStoreBackend();
      final a = KeyStore(backend: backend);
      await a.init();
      final code = await a.openPairing('Galaxy A52');
      final central = P256.generate().publicEncoded;
      await a.addPairedCentral(
          PairedCentral(central, name: 'iPhone', kind: 'iphone'));
      await a.completePairing(central);
      await a.rotatePairedSecret(central);
      await a.savePeer(P256.generate().publicEncoded, 'Galaxy A52',
          nextKey: KeySchedule.deriveNext(code.token));

      final b = KeyStore(backend: backend);
      await b.init();
      expect(b.pairedCentrals, hasLength(1));
      final rec = b.pairedCentrals.single;
      expect(rec.name, 'iPhone');
      expect(rec.secret, KeySchedule.deriveNext(code.token));
      expect(rec.previousSecret, code.token);
      expect(rec.pairedAt, isNotNull);
      expect(rec.lastSeen, isNotNull);
      expect(rec.rotatedAt, isNotNull);
      expect(b.peer?.nextKey, KeySchedule.deriveNext(code.token));
    });
  });

  group('rekey over a link', () {
    test('a sync without rekey does not rotate; with rekey it does',
        () async {
      final h = await RekeyHub.open();
      final centralKeys = P256.generate();
      final central = await h.connectCentral(centralKeys,
          token: h.code.token);
      final peerKey = centralKeys.publicEncoded;
      // The pairing completed when the session came up.
      await waitFor(() => h.keys.pairedCentrals
          .any((c) => c.matches(peerKey)));
      await waitFor(() =>
          h.keys.pairedCentrals
              .firstWhere((c) => c.matches(peerKey))
              .secret !=
          null);
      expect(
          h.keys.pairedCentrals
              .firstWhere((c) => c.matches(peerKey))
              .secret,
          h.code.token);

      // A sync without the flag leaves the secret alone.
      central.send(Message(MessageType.sync, b: {
        'sms': 0,
        'calls': 0,
        'contacts': '',
        'codecs': ['opus'],
        'client': {'kind': 'iphone', 'name': 'iPhone'},
      }));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(
          h.keys.pairedCentrals
              .firstWhere((c) => c.matches(peerKey))
              .secret,
          h.code.token);

      // A sync with "rekey": "1" rotates to the derived next key.
      central.send(Message(MessageType.sync, b: {
        'sms': 0,
        'calls': 0,
        'contacts': '',
        'codecs': ['opus'],
        'client': {'kind': 'iphone', 'name': 'iPhone'},
        'rekey': '1',
      }));
      final next = KeySchedule.deriveNext(h.code.token);
      await waitFor(() => bytesEqual(
          h.keys.pairedCentrals
              .firstWhere((c) => c.matches(peerKey))
              .secret!,
          next));
      final rec =
          h.keys.pairedCentrals.firstWhere((c) => c.matches(peerKey));
      expect(rec.previousSecret, h.code.token);

      // A repeated rekey sync never rotates twice.
      central.send(Message(MessageType.sync, b: {
        'sms': 0,
        'calls': 0,
        'contacts': '',
        'codecs': ['opus'],
        'client': {'kind': 'iphone', 'name': 'iPhone'},
        'rekey': '1',
      }));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(
          h.keys.pairedCentrals
              .firstWhere((c) => c.matches(peerKey))
              .secret,
          next);
      await h.close();
    });

    test('LinkClient sends rekey=1 in its sync after pairing', () async {
      final keys = KeyStore(backend: MemoryKeyStoreBackend());
      await keys.init();
      final code = await keys.openPairing('Galaxy A52');
      final data = FakeHubData();
      late final Hub hub;
      hub = Hub(
        data,
        connectionFactory: (t) => PeripheralConnection(
          t,
          hub,
          PeripheralKeys(
            staticKey: keys.ownKey,
            pairedCentrals: keys.pairedCentrals,
            openToken: keys.currentToken,
            tokenFor: keys.tokenFor,
            pskCandidatesFor: keys.pskCandidatesFor,
          ),
        ),
        audioBridge: FakeAudioBridge(),
      );
      hub.onPaired = (c) {
        final key = c.peerKey;
        if (key != null) {
          unawaited(keys.addPairedCentral(
            PairedCentral(key, name: c.name, kind: c.kind),
          ));
          unawaited(keys.completePairing(key));
        }
      };
      hub.onRekey = (key) {
        unawaited(keys.rotatePairedSecret(key));
      };
      final store = FakeClientStore();
      final client = LinkClient(
        transportFactory: () async {
          final (a, b) = FakeTransport.pair();
          hub.onTransport(a);
          return b;
        },
        ownKey: P256.generate(),
        audioSink: FakeClientAudioSink(),
        clientName: 'Test iPhone',
      );
      client.store = store;
      client.pair(PairingCode(
          keys.ownKey.publicEncoded, code.token, 'Galaxy A52'));
      // The derived next key is known as soon as pairing starts.
      expect(client.pairNextKey, KeySchedule.deriveNext(code.token));
      await waitFor(() => client.isConnected);
      // The client's first sync carried "rekey": "1": the Hub
      // rotated the secret to the derived next key.
      final next = KeySchedule.deriveNext(code.token);
      await waitFor(() =>
          keys.pairedCentrals.isNotEmpty &&
          keys.pairedCentrals.single.secret != null &&
          bytesEqual(keys.pairedCentrals.single.secret!, next));
      expect(keys.pairedCentrals.single.previousSecret, code.token);
      client.dispose();
      hub.dispose();
    });
  });
}
