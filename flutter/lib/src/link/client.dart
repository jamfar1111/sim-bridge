/// The iPhone side of the link (finding 2): a [CentralConnection]
/// over a transport (BLE via [BleLink] or TCP), sending `sync` /
/// `sms.send` / `call.*` / `net.*` / `selftest` / `unpair`, and
/// applying incoming batches and call events to a [ClientStore]
/// (the app model).
///
/// Design note: message handling is split by direction, in the class
/// that owns that role. The [Hub] handles the iPhone→Android types
/// (it is the peripheral, and its `onMessage` is the Android side);
/// this class handles the Android→iPhone types. Neither class sees
/// the other's direction, so there is exactly one place where each
/// message type is applied.
library;

import 'dart:async';

import '../log/log.dart';
import '../protocol/audio.dart';
import '../protocol/crypto.dart';
import '../protocol/messages.dart';
import 'ble_transport.dart';
import 'callkit.dart';
import 'connection.dart';
import 'ios_audio.dart';
import 'lan_audio.dart';
import 'transport.dart';

/// The app data the client applies incoming link data to.
///
/// Implemented by the app model (see `AppModel`); a fake stands in
/// for it in tests. All methods are fire-and-forget: the link never
/// waits for the UI.
abstract class ClientStore {
  /// Highest SMS id the store holds (sent in `sync` as `sms`).
  int get smsSince;

  /// Highest call id the store holds (sent in `sync` as `calls`).
  int get callsSince;

  /// Contacts version the store holds (sent in `sync` as `contacts`).
  String get contactsVersion;

  /// This iPhone's Bark device key, for the `sync` client object
  /// (so the Android side can wake it when the link is down).
  String? get barkKey;

  void applyStatus(Map<String, dynamic> status);
  void applySmsBatch(List<Sms> msgs, {required bool more});
  void applySmsNew(Sms msg);

  /// Another client marked a thread read up to an SMS id.
  void applySmsRead(int thread, int upTo);
  void applySmsUnread(List<int> ids, {required bool all});
  void applySmsResult({required bool ok, String? state, String? err});
  void applySmsDeleted(List<int> ids);

  /// Call history (recents): `calls.batch` carries [CallEntry] rows,
  /// not live [CallInfo] — the two are different shapes.
  void applyCallsBatch(List<CallEntry> calls, {required bool more});
  void applyCallState(CallInfo call);
  void applyCallList(List<CallInfo> calls);
  void applyCallDialed({required bool ok, String? err});
  void applyCallsDeleted(List<int> ids, {required bool all});
  void applyContactsBatch(List<Contact> contacts,
      {required String version, required bool full});
  void applyContactResult({required bool ok, int? id, String? err});
  void applyLists(Map<String, dynamic> lists);
  void applySyncIds(
      {required List<List<int>> smsRanges,
      required List<List<int>> callRanges,
      required bool more});
  void applyNetState(Map<String, dynamic> net);
  void applySelftestResult(Map<String, dynamic> result);
  void applyAudioStarted({required String codec, required int rate});
  void applyAudioStopped();
  void applyLinkUp();
  void applyLinkLost();
}

/// The iPhone's audio path: the native audio engine behind CallKit.
///
/// The client's captured microphone frames are forwarded to the
/// Android phone as audio records; downlink frames from the Android
/// phone are played through the engine.
abstract class ClientAudioSink {
  Future<void> startAudio(
      {required String codec, required int rate, int? bitrate});
  Future<void> stopAudio();

  /// Encoded microphone frames, captured while a call is active.
  Stream<AudioFrame> get captured;

  Future<void> playFrame(
      {required int codec, required int seq, required List<int> payload});

  /// Codecs this phone can encode/decode, advertised in `sync`
  /// (finding P4). Defaults to the two codecs the protocol knows;
  /// the iOS sink asks the native engine, which may lack Opus.
  Future<List<String>> supportedCodecs() async =>
      const ['opus', 'pcmu'];
}

/// [ClientAudioSink] over the iOS `com.simbridge/audio` channel.
class IosClientAudioSink implements ClientAudioSink {
  IosClientAudioSink(this._bridge);

  final IosAudioBridge _bridge;

  @override
  Future<void> startAudio(
          {required String codec, required int rate, int? bitrate}) =>
      _bridge.audioStart(codec: codec, rate: rate, bitrate: bitrate);

  @override
  Future<void> stopAudio() => _bridge.audioStop();

  @override
  Stream<AudioFrame> get captured => _bridge.captured
      .map((f) => AudioFrame(f.codec, f.seq, f.payload));

  @override
  Future<void> playFrame(
          {required int codec,
          required int seq,
          required List<int> payload}) =>
      _bridge.playFrame(codec: codec, seq: seq, payload: payload);

  /// The native engine's real codec list (finding P4): `['opus',
  /// 'pcmu']`, or `['pcmu']` when AudioToolbox Opus is unavailable.
  /// Falls back to the protocol default when the native side does
  /// not implement it (yet).
  @override
  Future<List<String>> supportedCodecs() async {
    try {
      return await _bridge.supportedCodecs();
    } catch (_) {
      return const ['opus', 'pcmu'];
    }
  }
}

/// The iPhone side of one link to the Android phone.
///
/// Owns the [CentralConnection] (via a [ReconnectingLink], so a
/// dropped transport is retried with backoff), the sync flow, the
/// CallKit wiring, the audio sink, and the ping timer. Pairing is
/// [pair] (QR code → pair-mode handshake); a later launch resumes
/// with [loadPaired] and no token.
class LinkClient implements ConnectionListener {
  LinkClient({
    required this.transportFactory,
    required this.ownKey,
    required this.audioSink,
    this.store,
    this.clientName = 'iPhone',
    this.pingInterval = const Duration(seconds: 25),
    this.pairingTimeout = const Duration(seconds: 30),
  }) {
    _capturedSub = audioSink.captured.listen(
      (frame) {
        unawaited(_sendCaptured(frame));
      },
      onError: (_) {},
      cancelOnError: false,
    );
  }

  /// Sends one captured microphone frame: over LAN while the route
  /// is up, else over the BLE audio channel (the Hub falls back
  /// per frame the same way, so a flapping route costs one frame).
  Future<void> _sendCaptured(AudioFrame frame) async {
    final lan = lanAudio;
    if (lan != null && lan.isUp) {
      final sent =
          await lan.sendAudio(frame.encoded()).catchError((_) => false);
      if (sent) return;
    }
    _connection?.sendAudio(frame.encoded());
  }

  /// Subscribes to the LAN link's incoming audio (once): frames
  /// that arrive over UDP go to the audio sink, like the BLE audio
  /// channel's do in [onAudio]. Without this the Hub's LAN
  /// downlink would have nobody listening and the call would go
  /// silent as soon as the route came up.
  void _subscribeLanAudio() {
    final lan = lanAudio;
    if (lan == null || _lanSub != null) return;
    _lanSub = lan.events.listen(
      (event) {
        if (event.kind != 'audio') return;
        // Route events need no client-side action: the Hub drives
        // the rate through `audio.start` when the route changes.
        final bytes = event.bytes;
        if (bytes == null) return;
        final frame = AudioFrame.parse(bytes);
        if (frame == null) return;
        unawaited(audioSink
            .playFrame(
                codec: frame.codec, seq: frame.seq, payload: frame.payload)
            .catchError((_) {}));
      },
      onError: (_) {},
      cancelOnError: false,
    );
  }

  /// Answers a `lan.offer` from the Android phone (the listener):
  /// connects the UDP engine to it, then sends `lan.answer` so the
  /// listener knows this side is ready. The answer echoes the
  /// received offer back: the listener only needs readiness + the
  /// key echo (the connector's own hosts in the answer are for the
  /// currently unused reverse direction), and this side cannot
  /// produce its own offer — iOS `listen` is unimplemented, and
  /// calling `listen` after `connect` would replace the engine
  /// that just connected.
  Future<void> _onLanOffer(LinkConnection c, LanAudioOffer offer) async {
    final link = lanAudio ??= LanAudioLink();
    final connected = await link.connect(offer);
    if (!connected) {
      AppLogger.w('client', 'LAN audio connect failed');
      return;
    }
    _subscribeLanAudio();
    c.send(Message(LanAudioMessage.answer, b: offer.toJson()));
  }

  /// Creates a transport for each (re)connect attempt. Mutable: the
  /// transport switch (BLE ↔ WebRTC) swaps it at runtime through
  /// [useTransportFactory].
  Future<Transport> Function() transportFactory;

  /// This iPhone's long-term static P-256 key pair.
  final P256KeyPair ownKey;

  /// The native audio engine.
  final ClientAudioSink audioSink;

  /// LAN audio (near mode): the UDP engine for the `lan.offer` /
  /// `lan.answer` exchange. The iPhone is the connector — it
  /// connects to the Android phone's offer. Injected in tests;
  /// created on demand otherwise (a missing plugin degrades to
  /// BLE-only, like [LanAudioLink] itself).
  LanAudioLink? lanAudio;

  /// Where incoming data is applied. Set before [start].
  ClientStore? store;

  /// Display name sent in the `sync` client object.
  final String clientName;

  /// How often to ping while connected (the Hub answers `pong`).
  final Duration pingInterval;

  /// How long a pairing attempt may take before it is declared
  /// failed (finding B1): long enough for a couple of handshake
  /// attempts with reconnect backoff, short enough that the user
  /// is not left on "connecting…" forever.
  final Duration pairingTimeout;

  /// This iPhone's Bark device key (sent in every `sync`).
  String? barkKey;

  /// Called after a successful pair-mode handshake, so the caller can
  /// persist the peer (KeyStore).
  void Function()? onPaired;

  /// Called when a pairing attempt fails: the handshake never
  /// completed (rejected — e.g. an expired code — or the pairing
  /// timeout fired). The caller resets to unpaired and lets the
  /// user retry with a fresh code (finding B1). The argument is a
  /// short machine-readable reason (`'timeout'` / `'rejected'`).
  void Function(String reason)? onPairFailed;

  /// Called when the user unpairs (or the peer unpairs us).
  void Function()? onUnpaired;

  List<int>? _peerStatic;
  List<int>? _pairToken;
  List<int>? _rekeyNext;
  String? _peerName;
  ReconnectingLink? _link;

  /// The pairing token from the QR code, while pairing is in
  /// progress. The caller reads it in [onPaired] to persist the
  /// signalling key ([KeyStore.saveSignallingKey]); it is cleared
  /// right after, so a later read returns `null`.
  List<int>? get pairToken => _pairToken;

  /// The rotated pairing secret ("next key", protocol §6) derived
  /// from the pairing token at [pair] time. The caller may persist
  /// it with the peer ([KeyStore.savePeer]); the client itself sends
  /// `"rekey": "1"` in every `sync` while it holds one, asking the
  /// peripheral to replace the pairing secret with this key. Cleared
  /// by [unpair] (and by a failed pairing). `null` when this client
  /// resumed a pairing from storage instead of scanning a QR code.
  List<int>? get pairNextKey => _rekeyNext;

  /// Set when the link is closed deliberately (unpair / stop): the
  /// close is not a loss, so the store is not told the link was
  /// lost. Cleared when a new link starts.
  bool _closedByUs = false;
  StreamSubscription<AudioFrame>? _capturedSub;
  StreamSubscription<LanAudioEvent>? _lanSub;
  Timer? _pingTimer;
  int _nextId = 1;

  /// Call audio was flowing to this iPhone when the link dropped:
  /// the next (re)connect asks the Hub to resume it (`call.resume`,
  /// see [onEstablished]). Set by `audio.start` / `audio.stop`;
  /// cleared by [stop] (a deliberate close is not a drop).
  bool _audioActive = false;

  /// A pairing attempt is in flight (set by [pair], cleared by a
  /// successful handshake or by [_failPair]).
  bool _pairing = false;
  Timer? _pairTimer;

  /// Codecs advertised in `sync` (finding P4): the audio sink's
  /// real list once [refreshCodecs] has run, the protocol default
  /// until then.
  List<String> _codecs = const ['opus', 'pcmu'];

  /// The codec list the next `sync` will advertise.
  List<String> get codecs => List.unmodifiable(_codecs);

  /// Monotonic counter for dial call ids (`c1`, `c2`, …) — never
  /// reused while the client lives (finding N12).
  int _nextCid = 1;

  /// Requests waiting for their `re` reply: id → completer with the
  /// reply body.
  final Map<int, Completer<Map<String, dynamic>>> _pending = {};

  /// Request id → call id, for `call.dialed` → CallKit.
  final Map<int, String> _dialCids = {};

  /// SMS ids whose read state changed while offline: sent after the
  /// next sync. Entries are (thread, upTo) pairs.
  final List<(int, int)> _pendingReadSms = [];

  bool get isPaired => _peerStatic != null;
  bool get isConnected => _link?.isUp ?? false;

  /// The paired peripheral's static key, for persistence (KeyStore).
  List<int>? get peerStaticKey => _peerStatic;

  /// The paired peripheral's name, from the pairing code.
  String? get peerName => _peerName;
  CentralConnection? get _connection =>
      _link?.current as CentralConnection?;

  /// Starts the (re)connect loop. Does nothing until paired.
  /// Also refreshes the advertised codec list from the audio sink
  /// (finding P4), so the first `sync` already carries the real
  /// codecs instead of the hardcoded default.
  void start() {
    final peer = _peerStatic;
    if (peer == null || _link != null) return;
    AppLogger.i('client', 'connect loop start');
    _closedByUs = false;
    unawaited(refreshCodecs());
    // The pairing token is read fresh on EVERY connection attempt:
    // after the first pair `onEstablished` clears `_pairToken`, so
    // reconnects send a resume HELLO (token null). Capturing the
    // token once here used to make every reconnect look like a fresh
    // pairing (`newlyPaired == true`): the `call.resume` branch in
    // `onEstablished` never ran, and once the peripheral closed
    // pairing after its 10-minute HELLO-repeat grace the reconnect
    // failed with `pairingClosed`. A failed first attempt keeps the
    // token set, so the retry still pairs.
    _link = ReconnectingLink(
      transportFactory: transportFactory,
      connectionFactory: (t) => CentralConnection(
        t,
        this,
        CentralKeys(staticKey: ownKey, peerStatic: peer, token: _pairToken),
      ),
      listener: this,
    );
    _link!.start();
  }

  /// Stops reconnecting and closes the current connection, if any.
  /// A pairing attempt in flight is abandoned, not failed: the
  /// user (or an unpair) stopped it on purpose, so [onPairFailed]
  /// must not fire.
  void stop() {
    AppLogger.i('client', 'stop');
    _closedByUs = true;
    _pairing = false;
    _pairTimer?.cancel();
    _pairTimer = null;
    _pingTimer?.cancel();
    _pingTimer = null;
    _audioActive = false;
    _link?.stop();
    _link = null;
    unawaited(audioSink.stopAudio().catchError((_) {}));
  }

  /// Swaps the transport factory (BLE ↔ WebRTC when the user flips
  /// the transport switch) and restarts the reconnect loop, so the
  /// next attempt uses the new transport. No-op when the link is
  /// not running yet (the new factory is used at the next [start]).
  void useTransportFactory(Future<Transport> Function() factory) {
    transportFactory = factory;
    if (_link != null) {
      stop();
      start();
    }
  }

  void dispose() {
    stop();
    unawaited(_capturedSub?.cancel());
    _capturedSub = null;
    unawaited(_lanSub?.cancel());
    _lanSub = null;
  }

  /// Pairs with the Android phone from a scanned QR code: connects
  /// in pair mode with the code's token. On success [onPaired] fires
  /// and the caller persists the peer; on failure (rejected, or the
  /// handshake never completes within [pairingTimeout]) [onPairFailed]
  /// fires and the attempt is abandoned (finding B1) — the caller
  /// must not report success before [onPaired].
  void pair(PairingCode code) {
    AppLogger.i('client', 'pairing with ${code.deviceName}');
    _peerStatic = code.peripheralKey;
    _pairToken = code.token;
    // Key rotation (protocol §6): the `next` key is derived from
    // the QR token now, so the first `sync` after the handshake can
    // ask the peripheral to retire the token.
    _rekeyNext = KeySchedule.deriveNext(code.token);
    _peerName = code.deviceName;
    _link?.stop();
    _link = null;
    _pairing = true;
    _pairTimer?.cancel();
    _pairTimer = Timer(pairingTimeout, () => _failPair('timeout'));
    start();
  }

  /// A pairing attempt failed: stop hammering the peer with a dead
  /// token (every retry would be rejected again), forget the peer,
  /// and tell the caller so it can reset to unpaired and let the
  /// user retry with a fresh code.
  void _failPair(String reason) {
    if (!_pairing) return;
    _pairing = false;
    _pairTimer?.cancel();
    _pairTimer = null;
    AppLogger.w('client', 'pairing failed: $reason');
    _peerStatic = null;
    _pairToken = null;
    _rekeyNext = null;
    _peerName = null;
    stop();
    onPairFailed?.call(reason);
  }

  /// Asks the audio sink for the codecs it can really encode/decode
  /// (finding P4). The next `sync` advertises this list. A failure
  /// (or an empty list) keeps the protocol default.
  Future<void> refreshCodecs() async {
    try {
      final codecs = await audioSink.supportedCodecs();
      if (codecs.isNotEmpty) _codecs = List.unmodifiable(codecs);
    } catch (_) {
      // Keep the default list.
    }
  }

  /// Bluetooth radio state, when the current transport is BLE:
  /// `"on" | "poweredOff" | "unauthorized" | "unsupported" |
  /// "unknown"`. Returns `null` for a non-BLE transport, or when
  /// the native side does not implement it (finding U3): the caller
  /// falls back to "connecting" instead of guessing.
  Future<String?> bluetoothState() async {
    final transport = _link?.current?.transport;
    if (transport is! BleTransport) return null;
    try {
      return await transport.link.bluetoothState();
    } catch (_) {
      return null;
    }
  }

  /// Resumes a previously paired peer (no token): the handshake runs
  /// in resume mode.
  void loadPaired(List<int> peerStaticKey) {
    _peerStatic = peerStaticKey;
    _pairToken = null;
  }

  /// Unpairs: tells the Android phone to forget this iPhone, then
  /// drops the link and clears the peer. The link is closed after a
  /// short delay so the `unpair` message goes out first (the same
  /// reason the Hub waits 300 ms after a REJECT).
  void unpair() {
    // Deliberate: any close from here on (including the Hub
    // closing the link when it receives this) is not a link loss.
    _closedByUs = true;
    _connection?.send(const Message(MessageType.unpair));
    // The peer is forgotten at once (the message is already
    // queued); only the link close waits, so it goes out first.
    _peerStatic = null;
    _pairToken = null;
    _rekeyNext = null;
    _peerName = null;
    Future<void>.delayed(const Duration(milliseconds: 300), () {
      stop();
      onUnpaired?.call();
    });
  }

  /// Attaches CallKit: its actions become `call.*` messages, and
  /// incoming call state is mirrored into the native call screen.
  /// Dialing from CallKit goes through [dial] so the `call.dialed`
  /// reply can be reported back as accepted/failed; the other
  /// actions use [CallKitAction.toMessage] directly.
  void attachCallKit(CallKitBridge kit) {
    kit.actions.listen((event) {
      if (event.kind == 'dial') {
        final num = event.num;
        if (num != null) unawaited(dial(num, sub: event.sub));
        return;
      }
      final msg = event.toMessage();
      if (msg != null) _connection?.sendUrgent(msg);
    });
    _callKit = kit;
  }

  /// Mirrors a call into CallKit without ever crashing the Dart
  /// side (finding I3 — same helper as the Hub's): a CallKit
  /// failure (missing native method, dead channel) is logged, never
  /// thrown — the link must survive it.
  void _mirrorCallKit(Future<void>? Function() call) {
    Future<void>? future;
    try {
      future = call();
    } catch (e) {
      AppLogger.w('callkit', 'mirror failed: $e');
      return;
    }
    unawaited(future?.catchError((Object e) {
      AppLogger.w('callkit', 'mirror failed: $e');
    }));
  }

  CallKitBridge? _callKit;

  // ------------------------------------------------------------------
  // outgoing

  /// Sends `sync`: what this iPhone already has, so the Android
  /// phone replies with only the missing batches, then the ids that
  /// still exist, the lists, and the unread ids.
  void sendSync() {
    final s = store;
    final client = <String, dynamic>{
      'kind': 'iphone',
      'name': clientName,
      // LAN audio (near mode, UDP on Wi-Fi with BLE fallback): this
      // side can do the `lan.offer` / `lan.answer` exchange. The
      // Hub records it per connection and only offers LAN audio to
      // a peer that announced it.
      LanAudioCapability.key: LanAudioCapability.value,
    };
    final key = barkKey ?? s?.barkKey;
    if (key != null && key.isNotEmpty) client['barkKey'] = key;
    _connection?.send(Message(MessageType.sync, b: {
      'sms': s?.smsSince ?? 0,
      'calls': s?.callsSince ?? 0,
      'contacts': s?.contactsVersion ?? '',
      // The audio sink's real codec list (finding P4), refreshed at
      // startup — not the old hardcoded `['opus', 'pcmu']`.
      'codecs': _codecs,
      'client': client,
      // Key rotation (protocol §6): ask the peripheral to replace
      // the pairing secret with the derived `next` key, so a copied
      // QR stops working. Sent on every `sync` while this client
      // holds a `next` key; the peripheral rotates at most once per
      // pairing, so repeats are harmless.
      'rekey': ?(_rekeyNext != null ? '1' : null),
    }));
  }

  /// Sends an SMS. Completes with the `sms.result` body when the
  /// Android phone reports it sent (or failed).
  Future<Map<String, dynamic>> sendSms({
    required String to,
    required String body,
    int? sub,
    bool draft = false,
  }) =>
      _request(Message(MessageType.smsSend, b: {
        'to': to,
        'body': body,
        'sub': ?sub,
        'draft': draft,
      }));

  /// Marks a thread read up to an SMS id. While offline the pair is
  /// queued and flushed after the next sync.
  void markThreadRead(int thread, int upTo) {
    final c = _connection;
    if (c == null || !c.isUp) {
      _pendingReadSms.add((thread, upTo));
      return;
    }
    c.send(Message(MessageType.smsRead, b: {
      'thread': thread,
      'upTo': upTo,
    }));
  }

  void deleteSms(List<int> ids, {int? thread}) {
    _connection?.send(Message(MessageType.smsDelete, b: {
      'ids': ids,
      'thread': ?thread,
    }));
  }

  void deleteCalls(List<int> ids) {
    _connection?.send(Message(MessageType.callsDelete, b: {'ids': ids}));
  }

  void setLists(Map<String, dynamic> lists) {
    _connection?.send(Message(MessageType.listsSet, b: lists));
  }

  Future<Map<String, dynamic>> addContact(Contact contact) =>
      _request(Message(MessageType.contactAdd, b: contact.toJson()));

  Future<Map<String, dynamic>> updateContact(Contact contact) =>
      _request(Message(MessageType.contactUpdate, b: contact.toJson()));

  Future<Map<String, dynamic>> starContact(int id, bool starred) =>
      _request(Message(MessageType.contactStar, b: {
        'id': id,
        'on': starred,
      }));

  /// Dials from this iPhone. Completes with the `call.dialed` body;
  /// CallKit is told whether the dial was accepted. The call id is a
  /// monotonic counter, not wall-clock milliseconds: two dials in
  /// the same millisecond must not collide (finding N12).
  Future<Map<String, dynamic>> dial(String num, {int? sub}) {
    final cid = 'c${_nextCid++}';
    final id = _nextId++;
    _dialCids[id] = cid;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    _connection?.sendUrgent(Message(MessageType.callDial,
        b: {
          'num': num,
          'cid': cid,
          'sub': ?sub,
        },
        id: id));
    return _timeout(id, completer);
  }

  /// The live connection, or a clear failure (finding P3): call
  /// control must never be sent into the void when the link is
  /// down — the caller reports the failure instead of the user
  /// thinking the action went through.
  LinkConnection _upConnection(String action) {
    final c = _connection;
    if (c == null || !c.isUp) {
      throw StateError('$action dropped: link is not up');
    }
    return c;
  }

  void answer(String cid) {
    _upConnection('call.answer').sendUrgent(
        Message(MessageType.callAnswer, b: {'cid': cid}));
  }

  void reject(String cid) {
    _upConnection('call.reject').sendUrgent(
        Message(MessageType.callReject, b: {'cid': cid}));
  }

  void end(String cid) {
    _upConnection('call.end').sendUrgent(
        Message(MessageType.callEnd, b: {'cid': cid}));
  }

  void hold(String cid, bool on) {
    _upConnection('call.hold').sendUrgent(
        Message(MessageType.callHold, b: {'cid': cid, 'on': on}));
  }

  void mute(String cid, bool on) {
    // PROTOCOL §5: `call.mute` body is `{on}` only — no `cid`
    // (finding N4; the Hub's `callMute` handler reads only `on`).
    // `cid` is kept as a parameter so callers do not change; it is
    // deliberately not sent.
    _upConnection('call.mute').sendUrgent(
        Message(MessageType.callMute, b: {'on': on}));
  }

  void dtmf(String cid, String digit) {
    _upConnection('call.dtmf').sendUrgent(
        Message(MessageType.callDtmf, b: {'cid': cid, 'd': digit}));
  }

  void take(String cid) {
    _upConnection('call.take')
        .sendUrgent(Message(MessageType.callTake, b: {'cid': cid}));
  }

  Future<Map<String, dynamic>> getNet() =>
      _request(const Message(MessageType.netGet));

  Future<Map<String, dynamic>> setNet(Map<String, dynamic> net) =>
      _request(Message(MessageType.netSet, b: net));

  Future<Map<String, dynamic>> selftest() =>
      _request(const Message(MessageType.selftest));

  Future<Map<String, dynamic>> _request(Message m) {
    final id = _nextId++;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    _connection?.send(Message(m.t, b: m.b, id: id));
    return _timeout(id, completer);
  }

  Future<Map<String, dynamic>> _timeout(
      int id, Completer<Map<String, dynamic>> completer) {
    Future<void>.delayed(const Duration(seconds: 30), () {
      if (!completer.isCompleted) {
        _pending.remove(id);
        _dialCids.remove(id);
        completer.complete({'ok': false, 'err': 'timeout'});
      }
    });
    return completer.future;
  }

  void _completePending(int? re, Map<String, dynamic> body) {
    if (re == null) return;
    final completer = _pending.remove(re);
    if (completer != null && !completer.isCompleted) {
      completer.complete(body);
    }
  }

  // ------------------------------------------------------------------
  // ConnectionListener

  @override
  bool admits(LinkConnection c) => true;

  @override
  void onEstablished(LinkConnection c, bool newlyPaired) {
    AppLogger.i('client', 'link up newlyPaired=$newlyPaired');
    if (newlyPaired) {
      // The handshake completed: the pairing attempt is over, so
      // the failure timer must not fire after the fact.
      _pairing = false;
      _pairTimer?.cancel();
      _pairTimer = null;
      // `onPaired` first: the caller persists the signalling key
      // from [pairToken] (finding N6) before it is cleared. The
      // pairing token has done its job: later reconnects must
      // resume (token null). The peripheral closes pairing after
      // the first pair — with only a 10-minute HELLO-repeat grace
      // (PROTOCOL §1) — so a token left over here would make every
      // reconnect after that window fail with `pairingClosed`.
      onPaired?.call();
      _pairToken = null;
    }
    _pingTimer?.cancel();
    _pingTimer = Timer.periodic(pingInterval, (_) {
      _connection?.send(const Message(MessageType.ping));
    });
    sendSync();
    // The link dropped mid-call and came back (not a fresh pairing):
    // ask the Hub to renegotiate the audio onto this connection
    // (`call.resume` → `call.resumed`, see `CallResume`). Only
    // when audio was flowing here before the drop — otherwise the
    // Hub would claim audio for a call this side never had.
    if (!newlyPaired && _audioActive) {
      _connection?.sendUrgent(Message(CallResume.request,
          b: CallResume.requestBody(wantsAudio: true)));
    }
    // Reads queued while offline go out after the sync, so the
    // Android phone applies them on the fresh state.
    if (_pendingReadSms.isNotEmpty) {
      final reads = List<(int, int)>.of(_pendingReadSms);
      _pendingReadSms.clear();
      for (final (thread, upTo) in reads) {
        markThreadRead(thread, upTo);
      }
    }
    store?.applyLinkUp();
  }

  @override
  void onMessage(LinkConnection c, Message m) {
    final s = store;
    switch (m.t) {
      case MessageType.ping:
        c.send(const Message(MessageType.pong));
      case MessageType.pong:
        break;
      case MessageType.status:
        s?.applyStatus(m.b);
      case MessageType.smsBatch:
        s?.applySmsBatch(
          _parseList(m.b['items'], Sms.fromJson),
          more: m.b['more'] as bool? ?? false,
        );
      case MessageType.smsNew:
        final msg = m.b['item'];
        if (msg is Map<String, dynamic>) s?.applySmsNew(Sms.fromJson(msg));
      case MessageType.smsRead:
        final thread = (m.b['thread'] as num?)?.toInt();
        final upTo = (m.b['upTo'] as num?)?.toInt();
        if (thread != null && upTo != null) s?.applySmsRead(thread, upTo);
      case MessageType.smsUnread:
        final ids = _parseInts(m.b['ids']);
        s?.applySmsUnread(ids, all: m.b['all'] as bool? ?? false);
      case MessageType.smsResult:
        _completePending(m.re, m.b);
        s?.applySmsResult(
          ok: m.b['ok'] as bool? ?? false,
          state: m.b['state'] as String?,
          err: m.b['err'] as String?,
        );
      case MessageType.smsDeleted:
        s?.applySmsDeleted(_parseInts(m.b['ids']));
      case MessageType.callsBatch:
        s?.applyCallsBatch(
          _parseList(m.b['items'], CallEntry.fromJson),
          more: m.b['more'] as bool? ?? false,
        );
      case MessageType.callState:
        final call = CallInfo.fromJson(m.b);
        s?.applyCallState(call);
        _mirrorCallKit(() => _callKit?.reportCall(call));
      case MessageType.callList:
        s?.applyCallList(_parseList(m.b['calls'], CallInfo.fromJson));
      case MessageType.callDialed:
        _completePending(m.re, m.b);
        final ok = m.b['ok'] as bool? ?? false;
        final err = m.b['err'] as String?;
        s?.applyCallDialed(ok: ok, err: err);
        final cid = _dialCids.remove(m.re);
        if (cid != null) {
          if (ok) {
            _mirrorCallKit(() => _callKit?.dialAccepted());
          } else {
            _mirrorCallKit(
                () => _callKit?.dialFailed(err ?? 'dial failed'));
          }
        }
      case MessageType.callsDeleted:
        s?.applyCallsDeleted(_parseInts(m.b['ids']),
            all: m.b['all'] as bool? ?? false);
      case MessageType.contactsBatch:
        s?.applyContactsBatch(
          _parseList(m.b['items'], Contact.fromJson),
          version: m.b['version'] as String? ?? '',
          full: m.b['full'] as bool? ?? false,
        );
      case MessageType.contactResult:
        _completePending(m.re, m.b);
        s?.applyContactResult(
          ok: m.b['ok'] as bool? ?? false,
          id: (m.b['id'] as num?)?.toInt(),
          err: m.b['err'] as String?,
        );
      case MessageType.lists:
        s?.applyLists(m.b);
      case MessageType.syncIds:
        s?.applySyncIds(
          smsRanges: _parseRanges(m.b['sms']),
          callRanges: _parseRanges(m.b['calls']),
          more: m.b['more'] as bool? ?? false,
        );
      case MessageType.audioStart:
        final codec = m.b['codec'] as String? ?? 'opus';
        final rate = (m.b['rate'] as num?)?.toInt() ?? 16000;
        final bitrate = (m.b['bitrate'] as num?)?.toInt();
        _audioActive = true;
        unawaited(audioSink
            .startAudio(codec: codec, rate: rate, bitrate: bitrate)
            .catchError((_) {}));
        s?.applyAudioStarted(codec: codec, rate: rate);
      case MessageType.audioStop:
        _audioActive = false;
        unawaited(audioSink.stopAudio().catchError((_) {}));
        s?.applyAudioStopped();
      case LanAudioMessage.offer:
        // The Android phone (listener) offers its UDP route: connect
        // to it and answer, so call audio can move off BLE.
        final offer = LanAudioOffer.fromJson(m.b);
        if (offer != null) unawaited(_onLanOffer(c, offer));
      case CallResume.resumed:
        // The Hub's answer to our `call.resume` (or its proactive
        // resume onto a replacement connection): the renegotiated
        // `audio.start` that follows is the operative message — the
        // audio flag here needs no client-side action.
        break;
      case MessageType.netState:
        _completePending(m.re, m.b);
        s?.applyNetState(m.b);
      case MessageType.selftestResult:
        _completePending(m.re, m.b);
        s?.applySelftestResult(m.b);
      default:
        // Unknown types are ignored.
        break;
    }
  }

  @override
  void onAudio(LinkConnection c, List<int> payload) {
    final frame = AudioFrame.parse(payload);
    if (frame == null) return;
    unawaited(audioSink
        .playFrame(codec: frame.codec, seq: frame.seq, payload: frame.payload)
        .catchError((_) {}));
  }

  @override
  void onClosed(LinkConnection c) {
    AppLogger.i('client', 'link closed byUs=$_closedByUs');
    _pingTimer?.cancel();
    _pingTimer = null;
    unawaited(audioSink.stopAudio().catchError((_) {}));
    // A deliberate close (unpair / stop) is not a link loss: the
    // model already shows the right state, and the reconnect loop
    // is stopped anyway.
    if (!_closedByUs) {
      store?.applyLinkLost();
    }
    _mirrorCallKit(() => _callKit?.linkLost());
  }

  static List<T> _parseList<T>(
      dynamic raw, T Function(Map<String, dynamic>) fromJson) {
    if (raw is! List) return const [];
    return raw
        .whereType<Map<String, dynamic>>()
        .map(fromJson)
        .toList(growable: false);
  }

  static List<int> _parseInts(dynamic raw) {
    if (raw is! List) return const [];
    return raw.whereType<num>().map((e) => e.toInt()).toList();
  }

  static List<List<int>> _parseRanges(dynamic raw) {
    if (raw is! List) return const [];
    return raw
        .whereType<List>()
        .map((r) => r.whereType<num>().map((e) => e.toInt()).toList())
        .where((r) => r.length == 2)
        .toList();
  }
}
