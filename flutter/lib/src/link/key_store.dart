/// Long-term identity and pairing storage.
///
/// Mirrors Tether's Android `link/Keys.kt`: the static P-256 key pair
/// lives in secure storage (Keychain on iOS, EncryptedSharedPreferences
/// on Android — via `flutter_secure_storage`), the paired centrals are
/// a JSON list, and pairing tokens follow the protocol rules
/// (protocol §1/§3):
///
/// - a pairing code is open for 5 minutes and one use;
/// - a pair-mode HELLO repeated by the same central within 10 minutes
///   of a completed pairing is accepted with that pairing's token
///   (the central may have lost our FIN).
/// - key rotation (protocol §6, after EasyCall): after pairing, the
///   central's first authenticated `sync` carries `"rekey": "1"` and
///   the stored pairing secret is replaced by the derived `next`
///   key, so a copied QR stops working; the old secret stays
///   accepted while the repeat grace lasts.
/// - up to 8 paired devices are stored, each with its own secret
///   state and timestamps; pairing a ninth forgets the
///   least-recently-seen one.
///
/// The store is loaded once with [init] (generating the own key when
/// there is none); after that the accessors are synchronous and the
/// writes persist in the background.
library;

import 'dart:convert' show jsonDecode, jsonEncode;

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../protocol/bytes.dart';
import '../protocol/crypto.dart';

/// Storage backend, so tests can use memory instead of the Keychain.
abstract class KeyStoreBackend {
  Future<String?> read(String key);

  Future<void> write(String key, String value);

  Future<void> delete(String key);
}

/// Secure storage (Keychain / EncryptedSharedPreferences).
class SecureKeyStoreBackend implements KeyStoreBackend {
  SecureKeyStoreBackend({FlutterSecureStorage? storage})
      : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

/// In-memory backend (tests, demo mode).
class MemoryKeyStoreBackend implements KeyStoreBackend {
  final Map<String, String> _values = {};

  @override
  Future<String?> read(String key) async => _values[key];

  @override
  Future<void> write(String key, String value) async {
    _values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    _values.remove(key);
  }
}

/// The paired peer (peripheral) this central is paired with.
class PairedPeer {
  const PairedPeer(this.key, this.name, {this.nextKey});

  /// The peripheral's long-term static public key (65 bytes).
  final List<int> key;

  final String name;

  /// The rotated pairing secret for this peer (32 bytes, see
  /// [KeySchedule.deriveNext]), derived from the pairing token at
  /// pairing time. `null` until the first pairing that derived one,
  /// or for peers paired before rotation existed. Sent to the peer
  /// implicitly: the central adds `"rekey": "1"` to its `sync` and
  /// the peripheral replaces the stored secret with this key.
  final List<int>? nextKey;
}

class KeyStore {
  KeyStore({KeyStoreBackend? backend})
      : _backend = backend ?? SecureKeyStoreBackend();

  final KeyStoreBackend _backend;

  /// A pairing code is open for 5 minutes (protocol §3).
  static const Duration pairingTtl = Duration(minutes: 5);

  /// A pair-mode HELLO repeated by the same central within 10
  /// minutes of a completed pairing is accepted (protocol §1).
  static const Duration repeatGrace = Duration(minutes: 10);

  /// At most this many paired devices are stored (protocol §6,
  /// same cap as EasyCall's `PairedReceivers.LIMIT`). Pairing a
  /// ninth device forgets the least-recently-seen one; the UI
  /// builds its device list on [pairedCentrals].
  static const int maxPairedDevices = 8;

  static const String _ownKey = 'sim_bridge_own_key';
  static const String _pairedKey = 'sim_bridge_paired';
  static const String _pairingKey = 'sim_bridge_pairing';
  static const String _lastPairingKey = 'sim_bridge_last_pairing';
  static const String _peerKey = 'sim_bridge_peer';
  static const String _signallingKey = 'sim_bridge_signalling_key';

  bool _loaded = false;

  late P256KeyPair _ownKeyPair;
  List<PairedCentral> _paired = [];
  List<int>? _openToken;
  DateTime? _openTokenCreatedAt;
  List<int>? _lastPairingCentral;
  List<int>? _lastPairingToken;
  DateTime? _lastPairingCompletedAt;

  /// The signalling HMAC key: SHA-256 of the pairing token,
  /// persisted at pairing time (finding N6). Both phones derive
  /// the same key from the same token, so either side can
  /// authenticate signalling messages without ever sending the
  /// token itself. `null` until the first pairing.
  List<int>? _signallingKeyValue;

  List<int>? get signallingKey {
    _requireLoaded();
    return _signallingKeyValue;
  }

  /// Persists the signalling key derived from a pairing token.
  /// Called by the iPhone after pairing (it holds the token from
  /// the QR code until the handshake completes).
  Future<void> saveSignallingKey(List<int> token) async {
    _requireLoaded();
    _signallingKeyValue = P256.sha256([token]);
    await _backend.write(_signallingKey, b64url(_signallingKeyValue!));
  }
  PairedPeer? _peer;

  /// Loads (or generates) the own key and the stored pairing state.
  /// Call once at startup, before any accessor.
  Future<void> init() async {
    final own = await _backend.read(_ownKey);
    if (own != null) {
      final map = jsonDecode(own) as Map<String, dynamic>;
      _ownKeyPair = P256.keyPairFromScalar(
        unb64url(map['priv'] as String),
        unb64url(map['pub'] as String),
      );
    } else {
      _ownKeyPair = P256.generate();
      await _backend.write(
          _ownKey,
          jsonEncode({
            'priv': b64url(_ownKeyPair.privateScalar),
            'pub': b64url(_ownKeyPair.publicEncoded),
          }));
    }
    final paired = await _backend.read(_pairedKey);
    if (paired != null) {
      final list = jsonDecode(paired) as List;
      _paired = list.map((e) {
        final m = e as Map<String, dynamic>;
        DateTime? at(String field) {
          final v = m[field];
          return v is int
              ? DateTime.fromMillisecondsSinceEpoch(v)
              : null;
        }

        List<int>? bytes(String field) {
          final v = m[field];
          if (v is! String) return null;
          try {
            return unb64url(v);
          } catch (_) {
            return null;
          }
        }

        return PairedCentral(
          unb64url(m['key'] as String),
          name: m['name'] as String? ?? 'iPhone',
          kind: m['kind'] as String? ?? 'iphone',
          secret: bytes('secret'),
          previousSecret: bytes('prev'),
          pairedAt: at('pairedAt'),
          lastSeen: at('lastSeen'),
          rotatedAt: at('rotatedAt'),
        );
      }).toList();
    }
    final pairing = await _backend.read(_pairingKey);
    if (pairing != null) {
      final map = jsonDecode(pairing) as Map<String, dynamic>;
      _openToken = unb64url(map['token'] as String);
      _openTokenCreatedAt =
          DateTime.fromMillisecondsSinceEpoch(map['createdAt'] as int);
    }
    final last = await _backend.read(_lastPairingKey);
    if (last != null) {
      final map = jsonDecode(last) as Map<String, dynamic>;
      _lastPairingCentral = unb64url(map['key'] as String);
      _lastPairingToken = unb64url(map['token'] as String);
      _lastPairingCompletedAt =
          DateTime.fromMillisecondsSinceEpoch(map['completedAt'] as int);
    }
    final peer = await _backend.read(_peerKey);
    if (peer != null) {
      final map = jsonDecode(peer) as Map<String, dynamic>;
      List<int>? nextKey;
      final rawNext = map['nextKey'];
      if (rawNext is String) {
        try {
          nextKey = unb64url(rawNext);
        } catch (_) {
          nextKey = null;
        }
      }
      _peer = PairedPeer(
        unb64url(map['key'] as String),
        map['name'] as String? ?? 'Android',
        nextKey: nextKey,
      );
    }
    final signalling = await _backend.read(_signallingKey);
    if (signalling != null) {
      try {
        _signallingKeyValue = unb64url(signalling);
      } catch (_) {
        _signallingKeyValue = null;
      }
    }
    _loaded = true;
  }

  void _requireLoaded() {
    if (!_loaded) throw StateError('KeyStore.init() not called');
  }

  /// This phone's long-term static P-256 key pair.
  P256KeyPair get ownKey {
    _requireLoaded();
    return _ownKeyPair;
  }

  /// Centrals already paired with this phone.
  List<PairedCentral> get pairedCentrals {
    _requireLoaded();
    return List.unmodifiable(_paired);
  }

  bool get isPaired {
    _requireLoaded();
    return _paired.isNotEmpty;
  }

  /// Adds (or renames) a paired central. Pairing a second device
  /// never forgets the first — until the store holds
  /// [maxPairedDevices] devices, when the least-recently-seen one
  /// is forgotten to make room (protocol §6). Re-adding a known
  /// device renames it and keeps its pairing-secret state and
  /// timestamps; a new device is stamped with the pairing time.
  Future<void> addPairedCentral(PairedCentral central) async {
    _requireLoaded();
    final now = DateTime.now();
    final existing =
        _paired.where((c) => c.matches(central.staticKey)).toList();
    final kept = _paired
        .where((c) => !c.matches(central.staticKey))
        .toList();
    final merged = existing.isEmpty
        ? central.copyWith(
            pairedAt: central.pairedAt ?? now,
            lastSeen: central.lastSeen ?? now)
        : central.copyWith(
            secret: existing.first.secret,
            previousSecret: existing.first.previousSecret,
            pairedAt: existing.first.pairedAt ?? now,
            lastSeen: now,
            rotatedAt: existing.first.rotatedAt,
          );
    // Evict the least-recently-seen device when the cap would be
    // exceeded (a device never seen sorts as the oldest).
    var all = [...kept, merged];
    if (all.length > maxPairedDevices) {
      all.sort((a, b) {
        final aSeen = a.lastSeen ?? a.pairedAt ??
            DateTime.fromMillisecondsSinceEpoch(0);
        final bSeen = b.lastSeen ?? b.pairedAt ??
            DateTime.fromMillisecondsSinceEpoch(0);
        return aSeen.compareTo(bSeen);
      });
      all = all.sublist(all.length - maxPairedDevices);
    }
    _paired = all;
    await _savePaired();
  }

  /// Forgets a paired central.
  Future<void> removePairedCentral(List<int> key) async {
    _requireLoaded();
    _paired = _paired.where((c) => !c.matches(key)).toList();
    await _savePaired();
  }

  Future<void> clearPairedCentrals() async {
    _requireLoaded();
    _paired = [];
    await _savePaired();
  }

  Future<void> _savePaired() => _backend.write(
      _pairedKey,
      jsonEncode(_paired
          .map((c) => {
                'key': b64url(c.staticKey),
                'name': c.name,
                'kind': c.kind,
                'secret':
                    c.secret == null ? null : b64url(c.secret!),
                'prev': c.previousSecret == null
                    ? null
                    : b64url(c.previousSecret!),
                'pairedAt': c.pairedAt?.millisecondsSinceEpoch,
                'lastSeen': c.lastSeen?.millisecondsSinceEpoch,
                'rotatedAt': c.rotatedAt?.millisecondsSinceEpoch,
              })
          .toList()));

  /// Notes that a paired central had a session, so the 8-device
  /// eviction keeps it (see [addPairedCentral]). No-op for an
  /// unknown key.
  Future<void> markPairedCentralSeen(List<int> key) async {
    _requireLoaded();
    final i = _paired.indexWhere((c) => c.matches(key));
    if (i < 0) return;
    _paired[i] = _paired[i].copyWith(lastSeen: DateTime.now());
    await _savePaired();
  }

  /// Rotates a paired device's pairing secret (protocol §6): the
  /// stored secret becomes the derived `next` key and the old
  /// secret is kept as the previous one while the repeat grace
  /// lasts. Called when the device's first authenticated `sync`
  /// carries `"rekey": "1"`.
  ///
  /// Idempotent: a device that already rotated is left alone, so
  /// a repeated `rekey` (the central sends it on every `sync`
  /// while it holds a `next` key) never rotates twice. Returns
  /// `false` when the device is unknown or has no stored secret
  /// (e.g. paired before rotation existed).
  Future<bool> rotatePairedSecret(List<int> centralKey) async {
    _requireLoaded();
    final i = _paired.indexWhere((c) => c.matches(centralKey));
    if (i < 0) return false;
    final current = _paired[i];
    final secret = current.secret;
    if (secret == null) return false;
    if (current.previousSecret != null) return true;
    _paired[i] = current.copyWith(
      previousSecret: secret,
      secret: KeySchedule.deriveNext(secret),
      lastSeen: DateTime.now(),
      rotatedAt: DateTime.now(),
    );
    await _savePaired();
    return true;
  }

  /// The PSKs a pair-mode HELLO from [centralKey] may prove, in
  /// trial order (protocol §6): the device's current pairing
  /// secret, its previous secret while the repeat grace lasts, and
  /// the derived `next` key — accepted even before the rotation is
  /// confirmed, so a lost `rekey` sync never locks the peer out.
  /// While pairing is open the open token is the only candidate
  /// (any central may pair). An empty list means pairing is closed
  /// for this central.
  List<List<int>> pskCandidatesFor(List<int> centralKey) {
    _requireLoaded();
    final open = currentToken;
    if (open != null) return [open];
    final out = <List<int>>[];
    void add(List<int>? key) {
      if (key != null && !out.any((e) => bytesEqual(e, key))) {
        out.add(key);
      }
    }

    final i = _paired.indexWhere((c) => c.matches(centralKey));
    if (i >= 0) {
      final rec = _paired[i];
      add(rec.secret);
      if (rec.previousSecret != null &&
          rec.rotatedAt != null &&
          DateTime.now().difference(rec.rotatedAt!) < repeatGrace) {
        add(rec.previousSecret);
      }
      if (rec.secret != null) add(KeySchedule.deriveNext(rec.secret!));
    }
    add(_graceTokenFor(centralKey));
    return out;
  }

  /// The last pairing's token for [centralKey], within the repeat
  /// grace — the same rule [tokenFor] applies.
  List<int>? _graceTokenFor(List<int> centralKey) {
    if (_lastPairingCentral != null &&
        bytesEqual(_lastPairingCentral!, centralKey) &&
        _lastPairingToken != null &&
        _lastPairingCompletedAt != null &&
        DateTime.now().difference(_lastPairingCompletedAt!) < repeatGrace) {
      return _lastPairingToken;
    }
    return null;
  }

  /// Opens pairing: a fresh 16-byte token, valid 5 minutes, one use.
  /// Returns the QR code to show on the Android phone.
  Future<PairingCode> openPairing(String deviceName) async {
    _requireLoaded();
    final token = P256.randomNonce();
    _openToken = token;
    _openTokenCreatedAt = DateTime.now();
    await _backend.write(
        _pairingKey,
        jsonEncode({
          'token': b64url(token),
          'createdAt': _openTokenCreatedAt!.millisecondsSinceEpoch,
        }));
    return PairingCode(_ownKeyPair.publicEncoded, token, deviceName);
  }

  /// The open pairing token, or `null` when pairing is closed or
  /// the token expired.
  List<int>? get currentToken {
    _requireLoaded();
    if (_openToken == null || _openTokenCreatedAt == null) return null;
    if (DateTime.now().difference(_openTokenCreatedAt!) > pairingTtl) {
      return null;
    }
    return _openToken;
  }

  /// Closes pairing (the code is used up or expired).
  Future<void> closePairing() async {
    _requireLoaded();
    _openToken = null;
    _openTokenCreatedAt = null;
    await _backend.delete(_pairingKey);
  }

  /// A pairing completed: the code is closed, but the same central
  /// may repeat its pair HELLO for 10 minutes (it may have lost
  /// our FIN).
  ///
  /// The signalling key is derived from the token that authorized
  /// this HELLO (finding P6): the open code's token, or — when the
  /// HELLO was a repeat within the grace window and pairing is
  /// already closed — that pairing's token. The old code used the
  /// open token only, so a repeat HELLO derived nothing (and never
  /// refreshed the grace window).
  Future<void> completePairing(List<int> centralKey) async {
    _requireLoaded();
    final token = tokenFor(centralKey);
    if (token != null) {
      _lastPairingCentral = List<int>.of(centralKey);
      _lastPairingToken = List<int>.of(token);
      _lastPairingCompletedAt = DateTime.now();
      await _backend.write(
          _lastPairingKey,
          jsonEncode({
            'key': b64url(centralKey),
            'token': b64url(token),
            'completedAt': _lastPairingCompletedAt!.millisecondsSinceEpoch,
          }));
      // The pairing token becomes this device's current pairing
      // secret (protocol §6) — unless it already has one: a repeat
      // completion after a rotation must never clobber the rotated
      // `next` key with the old token.
      final i = _paired.indexWhere((c) => c.matches(centralKey));
      if (i >= 0 && _paired[i].secret == null) {
        _paired[i] = _paired[i].copyWith(
          secret: List<int>.of(token),
          pairedAt: _paired[i].pairedAt ?? _lastPairingCompletedAt,
          lastSeen: _lastPairingCompletedAt,
        );
        await _savePaired();
      }
      // The same token seeds the signalling HMAC key (finding N6):
      // from now on this phone authenticates signalling messages.
      _signallingKeyValue = P256.sha256([token]);
      await _backend.write(_signallingKey, b64url(_signallingKeyValue!));
    }
    await closePairing();
  }

  /// The token a pair-mode HELLO from [centralKey] must prove: the
  /// open pairing code's, or, for 10 minutes after a pairing
  /// completed, that pairing's token for the same central only.
  List<int>? tokenFor(List<int> centralKey) {
    _requireLoaded();
    final open = currentToken;
    if (open != null) return open;
    if (_lastPairingCentral != null &&
        bytesEqual(_lastPairingCentral!, centralKey) &&
        _lastPairingToken != null &&
        _lastPairingCompletedAt != null &&
        DateTime.now().difference(_lastPairingCompletedAt!) < repeatGrace) {
      return _lastPairingToken;
    }
    return null;
  }

  /// The peripheral this central is paired with, or `null` when
  /// unpaired.
  PairedPeer? get peer {
    _requireLoaded();
    return _peer;
  }

  /// Remembers the paired peripheral. [nextKey] is the rotated
  /// pairing secret derived from the pairing token at pairing time
  /// (protocol §6, see [LinkClient.pairNextKey]); the caller passes
  /// it so the central keeps the key the peripheral will rotate to.
  Future<void> savePeer(List<int> key, String name,
      {List<int>? nextKey}) async {
    _requireLoaded();
    _peer = PairedPeer(List<int>.of(key), name,
        nextKey: nextKey == null ? null : List<int>.of(nextKey));
    await _backend.write(
        _peerKey,
        jsonEncode({
          'key': b64url(key),
          'name': name,
          'nextKey': nextKey == null ? null : b64url(nextKey),
        }));
  }

  /// Forgets the paired peripheral.
  Future<void> clearPeer() async {
    _requireLoaded();
    _peer = null;
    await _backend.delete(_peerKey);
  }

  /// Forgets everything (unpair + fresh identity on next init).
  /// The identity itself is forgotten too: a fresh key pair is
  /// generated and persisted at once, so the in-memory state
  /// matches the doc instead of keeping the old key (finding N8).
  Future<void> clearAll() async {
    _requireLoaded();
    _paired = [];
    _openToken = null;
    _openTokenCreatedAt = null;
    _lastPairingCentral = null;
    _lastPairingToken = null;
    _lastPairingCompletedAt = null;
    _peer = null;
    _signallingKeyValue = null;
    await _backend.delete(_pairedKey);
    await _backend.delete(_pairingKey);
    await _backend.delete(_lastPairingKey);
    await _backend.delete(_peerKey);
    await _backend.delete(_signallingKey);
    _ownKeyPair = P256.generate();
    await _backend.write(
        _ownKey,
        jsonEncode({
          'priv': b64url(_ownKeyPair.privateScalar),
          'pub': b64url(_ownKeyPair.publicEncoded),
        }));
  }
}
