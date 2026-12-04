import CryptoKit
import Flutter
import Foundation
import Network
import OSLog

// LAN audio for near mode (UDP on Wi-Fi, fallback to BLE).
//
// Adapted from EasyCall's `LanAudio.swift` and the `AudioSeal` /
// `LanAudioProof` in `RelayWire.swift` (MIT License, Copyright (c)
// EasyCall contributors — https://github.com/ehsatn/EZcall): the
// engine structure, probe exchange and route logic are theirs; the
// seal is re-implemented here in the same wire format (AES-256-GCM,
// header `5 ‖ seq:u32be`, nonce `direction:u32be ‖ 0 ‖ seq`,
// AAD = header), and the plugin shell (`com.simbridge/lan_audio`)
// is sim-bridge's own.
//
// Audio stays on BLE until the two phones prove a bidirectional
// Wi-Fi route with authenticated probes (type 6, every 150 ms,
// confirmed after one round trip, lost after 650 ms without a fresh
// echo). A lost route falls back to BLE without dropping the call:
// Dart sends each frame over LAN only while the route is up, and a
// failed LAN send goes over BLE instead (see `lan_audio.dart`).
//
// The 32-byte seal key is generated in Dart per LAN session and
// travels inside the `lan.offer` over the already-sealed BLE control
// channel. Directions: 1 = Android→iPhone, 2 = iPhone→Android
// (audio); 3/4 for probes.
//
// ROLE: the iPhone is the connector (it calls `connect` with the
// Android phone's offer). `listen` is NOT implemented on iOS — the
// Android side listens, the iPhone connects — and the plugin answers
// it with null, so Dart treats LAN as unavailable rather than
// hanging.
//
// WIRING: this file only defines the engine + plugin. The
// coordinator registers it with one line in
// `AppDelegate.didInitializeImplicitFlutterEngine`:
// `if let r = registry.registrar(forPlugin: "LanAudioPlugin") {
//   LanAudioPlugin.register(with: r) }`.
//
// NOTE: `LanAudio` unseals incoming datagrams before handing them
// to Dart, and seals outgoing ones: Dart works with plain
// AudioFrame bytes, the same as the BLE audio channel.

// One sealed payload per media datagram. The key arrives in the
// `lan.offer` over the authenticated link. Skipped packets are
// allowed, but a sequence number is never accepted twice.
struct LanAudioSeal {
    static let androidToIPhone: UInt32 = 1
    static let iPhoneToAndroid: UInt32 = 2
    static let maxPayload = 1_024
    static let overhead = 21 // 5-byte header + 16-byte GCM tag

    private let key: SymmetricKey
    private let outgoing: UInt32
    private let incoming: UInt32
    private var nextSend: UInt32 = 0
    private var lastReceived: Int64 = -1

    init(key: Data, outgoing: UInt32, incoming: UInt32) throws {
        guard key.count == 32, outgoing != incoming else { throw LanAudioError.malformed }
        self.key = SymmetricKey(data: key)
        self.outgoing = outgoing
        self.incoming = incoming
    }

    mutating func seal(_ payload: Data) throws -> Data {
        guard (1...Self.maxPayload).contains(payload.count), nextSend < UInt32.max else {
            throw LanAudioError.malformed
        }
        var header = Data([5])
        header.append(contentsOf: withUnsafeBytes(of: nextSend.bigEndian) { Data($0) })
        let box = try AES.GCM.seal(payload, using: key, nonce: Self.nonce(outgoing, nextSend), authenticating: header)
        nextSend += 1
        return header + box.ciphertext + box.tag
    }

    mutating func open(_ packet: Data) -> Data? {
        let bytes = [UInt8](packet)
        guard ((Self.overhead + 1)...(Self.maxPayload + Self.overhead)).contains(bytes.count), bytes[0] == 5 else { return nil }
        let sequence = bytes[1...4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard Int64(sequence) > lastReceived,
              let nonce = try? Self.nonce(incoming, sequence),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: Data(bytes[5..<(bytes.count - 16)]),
                                               tag: Data(bytes.suffix(16))),
              let payload = try? AES.GCM.open(box, using: key, authenticating: Data(bytes[0..<5]))
        else { return nil }
        lastReceived = Int64(sequence)
        return payload
    }

    private static func nonce(_ direction: UInt32, _ sequence: UInt32) throws -> AES.GCM.Nonce {
        var data = Data()
        data.append(contentsOf: withUnsafeBytes(of: direction.bigEndian) { Data($0) })
        data.append(contentsOf: [0, 0, 0, 0])
        data.append(contentsOf: withUnsafeBytes(of: sequence.bigEndian) { Data($0) })
        return try AES.GCM.Nonce(data: data)
    }
}

enum LanAudioError: Error {
    case malformed
}

struct LanAudioProof {
    static let type: UInt8 = 6
    static let interval: UInt64 = 150
    static let timeout: UInt64 = 650
    private var seal: LanAudioSeal

    // The iPhone is the connector: probes go out on direction 4,
    // answers come back on 3 (the Android listener uses 3 out, 4 in).
    init(key: Data) throws {
        seal = try LanAudioSeal(key: key, outgoing: 4, incoming: 3)
    }

    mutating func packet(time: UInt64, echo: UInt64) throws -> Data {
        var payload = Data()
        payload.append(contentsOf: withUnsafeBytes(of: time.bigEndian) { Data($0) })
        payload.append(contentsOf: withUnsafeBytes(of: echo.bigEndian) { Data($0) })
        return try Data([Self.type]) + seal.seal(payload)
    }

    mutating func read(_ bytes: Data) -> (time: UInt64, echo: UInt64)? {
        guard bytes.count == 1 + LanAudioSeal.overhead + 16, bytes.first == Self.type,
              let payload = seal.open(Data(bytes.dropFirst())) else { return nil }
        let time = payload.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        let echo = payload.suffix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard time > 0, time <= UInt64(Int64.max), echo <= UInt64(Int64.max) else { return nil }
        return (time, echo)
    }

    static func fresh(_ time: UInt64, now: UInt64) -> Bool {
        time > 0 && now >= time && now - time < timeout
    }
}

/// Audio remains on BLE until the paired phones prove a bidirectional Wi-Fi route.
@MainActor
final class LanAudio {
    private final class Peer {
        let host: NWEndpoint.Host
        var connection: NWConnection?
        var ready = false
        var receiving = false
        var retryAt: UInt64 = 0
        var inFlight = 0

        init(_ host: NWEndpoint.Host) { self.host = host }
    }

    private let port: NWEndpoint.Port
    private let peers: [Peer]
    private let onAudio: (Data) -> Void
    private let onRoute: (Bool) -> Void
    private var proof: LanAudioProof
    private var seal: LanAudioSeal
    private var active: Peer?
    private var confirmedProbe: UInt64 = 0
    private var firstProbe: UInt64 = 0
    private var lastProbe: UInt64 = 0
    private var echo: UInt64 = 0
    private var targetOffset = 0
    private var timer: Task<Void, Never>?
    private let logger = Logger(subsystem: "com.simbridge", category: "LAN audio")

    init?(hosts: [String], port: Int, key: Data, onAudio: @escaping (Data) -> Void,
          onRoute: @escaping (Bool) -> Void) {
        guard (1...4).contains(hosts.count), (1024...65535).contains(port),
              let socketPort = NWEndpoint.Port(rawValue: UInt16(port)),
              let proof = try? LanAudioProof(key: key),
              let seal = try? LanAudioSeal(key: key, outgoing: LanAudioSeal.iPhoneToAndroid,
                                           incoming: LanAudioSeal.androidToIPhone) else { return nil }
        var seen = Set<String>()
        let peers = hosts.compactMap { host -> Peer? in
            guard Self.isLocalAddress(host), seen.insert(host).inserted else { return nil }
            return Peer(NWEndpoint.Host(host))
        }
        guard !peers.isEmpty else { return nil }
        self.port = socketPort
        self.peers = peers
        self.proof = proof
        self.seal = seal
        self.onAudio = onAudio
        self.onRoute = onRoute
        timer = Task { [weak self] in
            while !Task.isCancelled, self != nil {
                self?.probe()
                try? await Task.sleep(for: .milliseconds(Int(LanAudioProof.interval)))
            }
        }
    }

    /// Sends one (already AudioFrame-encoded) frame over LAN. Returns
    /// false when there is no route or the frame is stale — the
    /// caller (Dart) falls back to BLE for that frame.
    func send(_ bytes: Data, expires: ContinuousClock.Instant) -> Bool {
        guard let peer = active, let connection = peer.connection, peer.ready,
              LanAudioProof.fresh(confirmedProbe, now: Self.now), ContinuousClock.now < expires,
              peer.inFlight < 5,
              let sealed = try? seal.seal(bytes) else { return false }
        peer.inFlight += 1
        connection.send(content: sealed, completion: .contentProcessed { [weak self, weak peer, weak connection] error in
            DispatchQueue.main.async {
                guard let self, let peer, let connection, self.timer != nil, peer.connection === connection else { return }
                peer.inFlight -= 1
                if error != nil {
                    if self.active === peer { self.use(nil) }
                    // Voice is drop-late: a failed frame is dropped,
                    // not re-sent over BLE (Dart already moved on).
                }
            }
        })
        return true
    }

    func close() {
        timer?.cancel()
        timer = nil
        active = nil
        for peer in peers {
            peer.connection?.cancel()
            peer.connection = nil
        }
    }

    private func probe() {
        let now = Self.now
        if active != nil && !LanAudioProof.fresh(confirmedProbe, now: now) { use(nil) }
        for peer in peers where peer.connection == nil && peer.retryAt <= now { open(peer) }
        let destinations = active.map { [$0] } ?? peers.filter { $0.ready }
        guard !destinations.isEmpty else { return }
        if firstProbe == 0 { firstProbe = now }
        lastProbe = now
        for index in destinations.indices {
            let peer = destinations[(targetOffset + index) % destinations.count]
            if let bytes = try? proof.packet(time: now, echo: active == nil ? 0 : echo) {
                peer.connection?.send(content: bytes, completion: .idempotent)
            }
        }
        if active == nil { targetOffset = (targetOffset + 1) % destinations.count }
    }

    private func open(_ peer: Peer) {
        let parameters = NWParameters.udp
        parameters.requiredInterfaceType = .wifi
        let connection = NWConnection(host: peer.host, port: port, using: parameters)
        peer.connection = connection
        connection.stateUpdateHandler = { [weak self, weak peer, weak connection] state in
            DispatchQueue.main.async {
                guard let self, let peer, let connection, peer.connection === connection else { return }
                switch state {
                case .ready:
                    peer.ready = true
                    if !peer.receiving {
                        peer.receiving = true
                        self.receive(peer, connection)
                    }
                case .waiting:
                    peer.ready = false
                    if self.active === peer { self.use(nil) }
                case .failed, .cancelled:
                    self.retry(peer, connection)
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }

    private func receive(_ peer: Peer, _ connection: NWConnection) {
        connection.receiveMessage { [weak self, weak peer, weak connection] bytes, _, _, error in
            DispatchQueue.main.async {
                guard let self, let peer, let connection, peer.connection === connection else { return }
                if let bytes { self.process(bytes, from: peer) }
                if error == nil { self.receive(peer, connection) }
                else { self.retry(peer, connection) }
            }
        }
    }

    private func retry(_ peer: Peer, _ connection: NWConnection) {
        if active === peer { use(nil) }
        peer.ready = false
        peer.receiving = false
        peer.inFlight = 0
        peer.connection = nil
        peer.retryAt = Self.now + 1_000
        connection.cancel()
    }

    private func process(_ bytes: Data, from peer: Peer) {
        let now = Self.now
        if active != nil && !LanAudioProof.fresh(confirmedProbe, now: now) { use(nil) }
        if let active, active !== peer { return }
        if bytes.first == LanAudioProof.type {
            guard peer.ready, let reply = proof.read(bytes), reply.echo >= firstProbe, reply.echo <= lastProbe,
                  LanAudioProof.fresh(reply.echo, now: now) else { return }
            confirmedProbe = reply.echo
            echo = reply.time
            use(peer)
        } else if active === peer, bytes.first == 5,
                  (LanAudioSeal.overhead + 1...LanAudioSeal.overhead + LanAudioSeal.maxPayload).contains(bytes.count),
                  let plain = seal.open(bytes) {
            // Unseal before handing to Dart: Dart works with plain
            // AudioFrame bytes, the same as the BLE audio channel.
            onAudio(plain)
        }
    }

    private func use(_ peer: Peer?) {
        if (active == nil) != (peer == nil) {
            logger.info("Call audio using \(peer == nil ? "Bluetooth" : "direct Wi-Fi", privacy: .public)")
            onRoute(peer != nil)
        }
        if peer == nil { echo = 0 }
        active = peer
    }

    private static var now: UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

    private static func isLocalAddress(_ host: String) -> Bool {
        guard (7...15).contains(host.utf8.count) else { return false }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { part -> UInt8? in
            guard let value = UInt8(part), String(value) == part else { return nil }
            return value
        }
        guard parts.count == 4, octets.count == 4 else { return false }
        return octets[0] == 10 || octets[0] == 172 && (16...31).contains(octets[1]) ||
            octets[0] == 192 && octets[1] == 168 || octets[0] == 169 && octets[1] == 254
    }
}

// MARK: - Flutter plugin

/// `com.simbridge/lan_audio` — Flutter plugin shell for [LanAudio].
///
/// Methods (see `lib/src/link/lan_audio.dart`):
/// - `listen` → null: not implemented on iOS (the iPhone connects,
///   the Android phone listens).
/// - `connect {port, hosts, key}` → bool.
/// - `sendAudio {bytes}` → bool (false = no LAN route, use BLE).
/// - `stop` → null.
///
/// Events (`com.simbridge/lan_audio/events`):
/// - `{t: 'route', route: 'lan' | 'ble'}` — route changes.
/// - `{t: 'audio', bytes}` — one unsealed audio frame (AudioFrame
///   bytes, same as the BLE audio channel).
///
/// One engine at a time: `connect` replaces a running one.
final class LanAudioPlugin: NSObject, FlutterPlugin {
    static func register(with registrar: FlutterPluginRegistrar) {
        let instance = LanAudioPlugin()
        let methods = FlutterMethodChannel(name: "com.simbridge/lan_audio", binaryMessenger: registrar.messenger())
        methods.setMethodCallHandler(instance.handle)
        let events = FlutterEventChannel(name: "com.simbridge/lan_audio/events", binaryMessenger: registrar.messenger())
        events.setStreamHandler(instance)
    }

    private var engine: LanAudio?
    private var sink: FlutterEventSink?

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "listen":
            // The iPhone never listens: the Android phone (BLE
            // peripheral) binds the UDP socket and offers it; the
            // iPhone connects. Null = LAN unavailable on this side.
            result(nil)
        case "connect":
            guard let args = call.arguments as? [String: Any],
                  let port = (args["port"] as? NSNumber)?.intValue,
                  let hosts = args["hosts"] as? [String],
                  let keyData = (args["key"] as? FlutterStandardTypedData)?.data else {
                result(false)
                return
            }
            Task { @MainActor in
                self.stopEngine()
                let created = LanAudio(hosts: hosts, port: port, key: keyData,
                                       onAudio: { [weak self] bytes in self?.emitAudio(bytes) },
                                       onRoute: { [weak self] lan in self?.emitRoute(lan) })
                self.engine = created
                result(created != nil)
            }
        case "sendAudio":
            guard let args = call.arguments as? [String: Any],
                  let bytes = (args["bytes"] as? FlutterStandardTypedData)?.data else {
                result(false)
                return
            }
            Task { @MainActor in
                // 60 ms expiry, like the BLE audio channel: stale
                // frames are dropped, never queued behind the call.
                let sent = self.engine?.send(bytes, expires: .now + .milliseconds(60)) ?? false
                result(sent)
            }
        case "stop":
            Task { @MainActor in
                self.stopEngine()
                result(nil)
            }
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MainActor: LanAudio is @MainActor, so close() may only be
    // called from a MainActor-isolated context. All callers are
    // handle's `Task { @MainActor in }` blocks; the annotation makes
    // that a compile-time guarantee instead of a comment.
    @MainActor
    private func stopEngine() {
        engine?.close()
        engine = nil
        emitRoute(false)
    }

    private func emitAudio(_ bytes: Data) {
        DispatchQueue.main.async { [weak self] in
            self?.sink?(["t": "audio", "bytes": FlutterStandardTypedData(bytes: bytes)])
        }
    }

    private func emitRoute(_ lan: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.sink?(["t": "route", "route": lan ? "lan" : "ble"])
        }
    }
}

extension LanAudioPlugin: FlutterStreamHandler {
    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        sink = events
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        sink = nil
        return nil
    }
}
