/// LAN audio for near mode (EasyCall comparison, 2026-12-04 §2-2):
/// call audio over UDP on the local Wi-Fi / hotspot, with fallback
/// to BLE.
///
/// Mirrors EasyCall's `LanAudio` (MIT): audio stays on BLE until the
/// two phones prove a bidirectional Wi-Fi route with authenticated
/// probes; a lost route falls back to BLE without dropping the call.
/// The difference is the layering: EasyCall is fully native, so its
/// LAN layer lives beside the BLE layer; here Dart owns transport
/// selection and the native engines (Kotlin `LanAudio.kt`, Swift
/// `LanAudio.swift`) own the UDP socket and the probes, because only
/// the native side can pin a socket to the Wi-Fi network
/// (Android `ConnectivityManager.bindSocket`, iOS
/// `NWParameters.requiredInterfaceType = .wifi`).
///
/// Wire format (both native sides implement it identically; adapted
/// from EasyCall's `Wire.AudioSeal`, MIT — see the native files):
/// - audio datagram: `5 ‖ seq:u32be ‖ AES-256-GCM(key, nonce =
///   direction:u32be ‖ 0 ‖ seq, AAD = header)`; the plaintext is one
///   [AudioFrame] (`codec ‖ seq:u16 ‖ payload`), the same bytes the
///   BLE audio channel carries. Direction 1 = Android→iPhone,
///   2 = iPhone→Android. Sequences are per-direction, strictly
///   increasing (replays rejected, gaps allowed).
/// - probe datagram: `6 ‖ AudioSeal(direction 3/4, payload =
///   time:u64be ‖ echo:u64be)`, every 150 ms, route confirmed after
///   one round trip, lost after 650 ms without a fresh echo.
///
/// Key exchange: the listening side generates a random 32-byte key
/// and sends it inside the [LanAudioOffer] over the already-sealed
/// BLE control channel (`lan.offer` / `lan.answer` — shapes below,
/// dispatch wiring is the coordinator's: Hub/LinkClient). The key
/// never travels in the clear.
///
/// Capability: announced in the `sync` client object as
/// `'lan_audio': '1'` ([capabilityKey]/[capabilityValue]) — the
/// coordinator adds one line in `LinkClient.sendSync` and records
/// it in the Hub's `sync` handler. Until both sides announce it,
/// audio stays on BLE.
///
/// Dart-side selection only: [LanAudioLink] reports the route and
/// moves frames; [AudioSession] (which owns it via
/// `attachLanAudio`) decides the Opus rate (48 kHz on LAN, 16 kHz
/// on BLE) and falls back to `LinkConnection.sendAudio` whenever a
/// LAN send returns false.
library;

import 'dart:async';
import 'dart:convert' show base64Decode, base64Encode;
import 'dart:math' show Random;

import 'package:flutter/services.dart';

/// The capability flag, as announced in the `sync` client object
/// (EasyCall: `"lan_audio": "1"` in `ready`).
abstract final class LanAudioCapability {
  static const String key = 'lan_audio';
  static const String value = '1';
}

/// A LAN audio offer: where the listening side can be reached, plus
/// the 32-byte seal key for this LAN session.
///
/// The offer travels over the sealed BLE control channel, so the key
/// inside it is confidential. `key` is base64 in JSON (never logged).
class LanAudioOffer {
  const LanAudioOffer({
    required this.port,
    required this.hosts,
    required this.key,
  });

  /// UDP port the listener bound (1024–65535).
  final int port;

  /// The listener's local IPv4 addresses (1–4, site/link-local).
  final List<String> hosts;

  /// 32-byte AES-256-GCM key for this LAN session.
  final List<int> key;

  /// Generates a fresh offer key (32 random bytes).
  static List<int> newKey([Random? random]) {
    final r = random ?? Random.secure();
    return List<int>.generate(32, (_) => r.nextInt(256));
  }

  Map<String, dynamic> toJson() => {
        'port': port,
        'hosts': hosts,
        // Base64: JSON has no byte arrays. The key is secret — the
        // offer only ever travels over the sealed control channel.
        'key': base64Encode(key),
      };

  static LanAudioOffer? fromJson(Map<String, dynamic> json) {
    final port = (json['port'] as num?)?.toInt();
    final hosts = (json['hosts'] as List?)
        ?.map((e) => e.toString())
        .toList();
    List<int>? key;
    final rawKey = json['key'] as String?;
    if (rawKey != null) {
      try {
        key = base64Decode(rawKey);
      } catch (_) {
        key = null;
      }
    }
    if (port == null ||
        port < 1024 ||
        port > 65535 ||
        hosts == null ||
        hosts.isEmpty ||
        hosts.length > 4 ||
        key == null ||
        key.length != 32) {
      return null;
    }
    return LanAudioOffer(port: port, hosts: hosts, key: key);
  }
}

/// Control-message shapes for the offer exchange (wiring:
/// Hub/LinkClient dispatch — the coordinator's one-line hook each
/// way; the messages themselves are defined here so both sides
/// agree).
///
/// - `lan.offer`: listener → connector, body = [LanAudioOffer] JSON.
/// - `lan.answer`: connector → listener, body = its own
///   [LanAudioOffer] JSON (its port/hosts, same key echoed back).
///   The listener needs no answer to start probing — the connector
///   starts probing as soon as it connects — but the answer tells
///   the listener the connector is ready, and carries the connector's
///   hosts for the (currently unused) reverse direction.
abstract final class LanAudioMessage {
  static const String offer = 'lan.offer';
  static const String answer = 'lan.answer';
}

/// An event from the native LAN engine.
class LanAudioEvent {
  const LanAudioEvent.route(this.route) : bytes = null;

  const LanAudioEvent.audio(this.bytes) : route = null;

  /// `'route'` — the audio route changed; [route] is `'lan'` or
  /// `'ble'`. `'audio'` — one unsealed audio frame arrived over
  /// LAN; [bytes] is an [AudioFrame]-encoded frame.
  String get kind => route != null ? 'route' : 'audio';

  /// The new route, for `route` events.
  final String? route;

  /// The audio frame bytes, for `audio` events.
  final List<int>? bytes;

  static LanAudioEvent? parse(dynamic event) {
    if (event is! Map) return null;
    final map = Map<String, dynamic>.from(event);
    final kind = map['t'] as String?;
    if (kind == 'route') {
      final route = map['route'] as String?;
      if (route != 'lan' && route != 'ble') return null;
      return LanAudioEvent.route(route);
    }
    if (kind == 'audio') {
      final raw = map['bytes'];
      final bytes = raw is Uint8List
          ? raw.toList()
          : raw is List
              ? List<int>.from(raw)
              : null;
      if (bytes == null) return null;
      return LanAudioEvent.audio(bytes);
    }
    return null;
  }
}

/// The native LAN audio engine, behind the `com.simbridge/lan_audio`
/// method + event channels (Kotlin `LanAudioPlugin`, Swift
/// `LanAudioPlugin`).
///
/// Methods: `listen {key}` → `{port, hosts}` or null;
/// `connect {port, hosts, key}` → bool; `sendAudio {bytes}` → bool
/// (false = no LAN route, send over BLE instead); `stop`.
/// Events: `{t: 'route', route: 'lan' | 'ble'}`,
/// `{t: 'audio', bytes}`.
///
/// A missing plugin (old build, or a platform that never registered
/// it) is not an error: every call degrades to "no LAN" and audio
/// stays on BLE.
class LanAudioLink {
  LanAudioLink({
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
    Stream<LanAudioEvent>? events,
  })  : _methods = methodChannel ??
            const MethodChannel('com.simbridge/lan_audio'),
        _events = eventChannel ??
            const EventChannel('com.simbridge/lan_audio/events'),
        _injectedEvents = events;

  final MethodChannel _methods;
  final EventChannel _events;
  final Stream<LanAudioEvent>? _injectedEvents;

  StreamSubscription<LanAudioEvent>? _sub;
  StreamController<LanAudioEvent>? _controller;

  /// The current audio route, from the last `route` event the Dart
  /// side has seen. Starts `'ble'`: audio stays on BLE until the
  /// native engine proves the Wi-Fi route.
  String get route => _route;
  String _route = 'ble';

  /// True when the last route event said LAN.
  bool get isUp => _route == 'lan';

  /// Route + incoming audio events. Starts the native event stream
  /// on first listen.
  Stream<LanAudioEvent> get events {
    final injected = _injectedEvents;
    if (injected != null) {
      // Test seam (mirrors BleTransport's `events` parameter): the
      // injected stream drives [route]/[isUp] the same way.
      _controller ??= StreamController<LanAudioEvent>.broadcast();
      _sub ??= injected.listen((e) {
        if (e.kind == 'route' && e.route != null) _route = e.route!;
        _controller?.add(e);
      });
      return _controller!.stream;
    }
    _controller ??= StreamController<LanAudioEvent>.broadcast();
    _sub ??= _events.receiveBroadcastStream().map(LanAudioEvent.parse).where(
        (e) {
      if (e == null) return false;
      if (e.kind == 'route' && e.route != null) _route = e.route!;
      return true;
    }).cast<LanAudioEvent>().listen(
      _controller!.add,
      onError: (_) {},
      cancelOnError: false,
    );
    return _controller!.stream;
  }

  /// Binds the UDP socket on the Wi-Fi interfaces and returns the
  /// offer to send the peer (or `null` when no Wi-Fi socket could
  /// be opened — LAN audio is unavailable, BLE stays the route).
  /// The key is generated here and returned inside the offer.
  Future<LanAudioOffer?> listen() async {
    final key = LanAudioOffer.newKey();
    try {
      final result = await _methods.invokeMethod<Map<dynamic, dynamic>>(
        'listen',
        {'key': Uint8List.fromList(key)},
      );
      if (result == null) return null;
      final map = Map<String, dynamic>.from(result);
      final port = (map['port'] as num?)?.toInt();
      final hosts = (map['hosts'] as List?)
          ?.map((e) => e.toString())
          .toList();
      if (port == null || hosts == null || hosts.isEmpty) return null;
      return LanAudioOffer(port: port, hosts: hosts, key: key);
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Connects to the peer's offer and starts probing. Returns true
  /// when the engine accepted the offer (the route itself is
  /// confirmed later, by a `route` event — probing takes one round
  /// trip).
  Future<bool> connect(LanAudioOffer offer) async {
    try {
      final result = await _methods.invokeMethod<bool>(
        'connect',
        {
          'port': offer.port,
          'hosts': offer.hosts,
          'key': Uint8List.fromList(offer.key),
        },
      );
      return result ?? false;
    } on MissingPluginException {
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Sends one audio frame over LAN. Returns false when there is no
  /// LAN route (or the send failed) — the caller falls back to BLE.
  Future<bool> sendAudio(List<int> frame) async {
    if (!isUp) return false;
    try {
      final result = await _methods.invokeMethod<bool>(
        'sendAudio',
        {'bytes': Uint8List.fromList(frame)},
      );
      return result ?? false;
    } on MissingPluginException {
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Stops the engine (route back to BLE).
  Future<void> stop() async {
    _route = 'ble';
    try {
      await _methods.invokeMethod<void>('stop');
    } on MissingPluginException {
      // No plugin: nothing was running.
    } catch (_) {
      // Best effort.
    }
  }

  /// Stops the engine and the event subscription.
  Future<void> dispose() async {
    await stop();
    await _sub?.cancel();
    _sub = null;
    await _controller?.close();
    _controller = null;
  }
}
