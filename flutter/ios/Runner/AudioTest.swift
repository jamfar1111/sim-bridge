import AVFoundation
import Flutter
import Foundation

// Simulated audio test (EasyCall comparison, 2026-12-04 §2-1):
// checks the call-audio loopback without a SIM card or a real call.
//
// The Dart side (`lib/src/link/audio_test.dart`) generates a sine
// sweep in Dart, plays it through this engine, captures the
// microphone, and plays the capture back as the echo — reporting
// CUE_PLAYED / MIC_SIGNAL / ECHO_PLAYED.
//
// Contract (see `MethodChannelAudioTestEngine`):
// - `playCue {pcm, rate}` / `playEcho {pcm, rate}` — play 16-bit
//   little-endian mono PCM through the speaker; the result
//   completes when the speaker consumed it, not when the bytes
//   were merely scheduled.
// - `startMic {rate}` — start microphone capture; 20 ms PCM frames
//   arrive on the event channel as byte arrays. Returns at once;
//   a failure (no input, unsupported rate) answers the call with
//   an error instead of hanging.
// - `stopMic`, `stop` — stop capture / everything. Idempotent.
//
// The session is `.playAndRecord` with mode `.default` and
// `.defaultToSpeaker` — deliberately NOT `.voiceChat`: voice
// processing (echo cancellation) would suppress the very cue the
// test is listening for, and the cue must come out the
// loudspeaker, not the earpiece. That also means the test hears
// the room: a pass means "the pipeline ran", not "calls will
// sound right" (same honest limit as the Dart side).
//
// The test runs while no call is active (user-initiated from the
// Link tab). The call engine (`CallAudioEngine`) configures its
// own session when a call starts, so this engine leaves the
// session category alone on `stop`.
//
// WIRING: registered in `AppDelegate.didInitializeImplicitFlutterEngine`:
// `if let r = registry.registrar(forPlugin: "AudioTestPlugin") {
//   AudioTestPlugin.register(with: r) }`.
//
// HONEST LIMIT: compile-checked only against the patterns in
// `CallAudioEngine` — there is no Xcode on this VM, so the first
// real compile is the iOS CI build. The engine is self-contained
// (its own AVAudioEngine, no CallKit touch), so a failure here
// cannot take the call path down with it.

// One-shot playback + mic capture for the simulated audio test.
// State lives behind the serial queue `q` (same pattern as
// `CallAudioEngine`); completions and mic frames go out on main.
final class AudioTestEngine: @unchecked Sendable {
    private let q = DispatchQueue(label: "com.simbridge.audio-test", qos: .userInitiated)
    private var engine = AVAudioEngine()
    private var player: AVAudioPlayerNode?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var rate: Double = 16000
    private var capturing = false
    private var pending: [Int16] = []
    private var onFrame: ((Data) -> Void)?
    private var engineRunning = false
    private var playWatchdog: DispatchWorkItem?

    /// Plays [pcm] (16-bit little-endian mono at [rate]) through
    /// the speaker. [completion] fires on main with `nil` when the
    /// speaker consumed the tone, or an error message when playback
    /// failed (a watchdog — tone length + 3 s — guarantees it
    /// fires; Dart has no timeout on `playCue`).
    func play(pcm: Data, rate: Double, completion: @escaping (String?) -> Void) {
        q.async { [weak self] in
            self?.playLocked(pcm: pcm, rate: rate, completion: completion)
        }
    }

    private func playLocked(pcm: Data, rate: Double, completion: @escaping (String?) -> Void) {
        // One finish, from either the player callback or the
        // watchdog — whichever fires first (both run on `q`, but
        // the player callback arrives on an audio thread, so the
        // gate is a lock, not a queue check).
        let gate = NSLock()
        var done = false
        let finish: (String?) -> Void = { error in
            gate.lock()
            if done { gate.unlock(); return }
            done = true
            gate.unlock()
            self.playWatchdog?.cancel()
            self.playWatchdog = nil
            DispatchQueue.main.async { completion(error) }
        }
        guard rate > 0, pcm.count >= 2,
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count / 2)) else {
            finish("unsupported rate \(Int(rate))")
            return
        }
        buffer.frameLength = buffer.frameCapacity
        pcm.withUnsafeBytes { raw in
            guard let src = raw.baseAddress?.assumingMemoryBound(to: Int16.self),
                  let dst = buffer.int16ChannelData else { return }
            dst[0].update(from: src, count: pcm.count / 2)
        }
        // One-shot player for this rate (a player keeps the format
        // it was connected with).
        if let old = player { old.stop(); engine.detach(old) }
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        player = node
        configureSession(rate: rate)
        do {
            try ensureEngine()
        } catch {
            finish("audio engine failed: \(error)")
            return
        }
        let seconds = Double(pcm.count / 2) / rate + 3
        let watchdog = DispatchWorkItem { finish("playback timed out") }
        playWatchdog = watchdog
        q.asyncAfter(deadline: .now() + seconds, execute: watchdog)
        node.scheduleBuffer(buffer, at: nil, options: []) { [weak self] in
            self?.q.async { finish(nil) }
        }
        node.play()
    }

    /// Starts microphone capture at [rate]; 20 ms PCM frames go to
    /// [onFrame] (on main). [completion] fires on main with `nil`
    /// on success, or an error message.
    func startMic(rate: Double, onFrame: @escaping (Data) -> Void, completion: @escaping (String?) -> Void) {
        q.async { [weak self] in
            self?.startMicLocked(rate: rate, onFrame: onFrame, completion: completion)
        }
    }

    private func startMicLocked(rate: Double, onFrame: @escaping (Data) -> Void, completion: @escaping (String?) -> Void) {
        self.rate = rate
        self.onFrame = onFrame
        pending.removeAll()
        configureSession(rate: rate)
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true),
              let conv = AVAudioConverter(from: inFormat, to: target) else {
            DispatchQueue.main.async { completion("microphone unavailable") }
            return
        }
        targetFormat = target
        converter = conv
        if capturing {
            // Already capturing (re-start at a new rate): the tap
            // keeps running; the new converter applies to new
            // buffers.
            DispatchQueue.main.async { completion(nil) }
            return
        }
        capturing = true
        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [weak self] buffer, _ in
            self?.q.async { self?.handleTap(buffer) }
        }
        do {
            try ensureEngine()
            DispatchQueue.main.async { completion(nil) }
        } catch {
            input.removeTap(onBus: 0)
            capturing = false
            DispatchQueue.main.async { completion("audio engine failed: \(error)") }
        }
    }

    func stopMic() {
        q.async { [weak self] in
            guard let self else { return }
            self.engine.inputNode.removeTap(onBus: 0)
            self.capturing = false
            self.converter = nil
            self.onFrame = nil
            self.pending.removeAll()
            self.stopEngineIfIdle()
        }
    }

    func stop() {
        q.async { [weak self] in
            guard let self else { return }
            self.engine.inputNode.removeTap(onBus: 0)
            self.capturing = false
            self.converter = nil
            self.onFrame = nil
            self.pending.removeAll()
            self.playWatchdog?.cancel()
            self.playWatchdog = nil
            if let node = self.player {
                node.stop()
                self.engine.detach(node)
                self.player = nil
            }
            self.stopEngineIfIdle()
        }
    }

    private func handleTap(_ buffer: AVAudioPCMBuffer) {
        guard capturing, let conv = converter, let target = targetFormat else { return }
        let ratio = target.sampleRate / buffer.format.sampleRate
        guard ratio > 0,
              let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16) else { return }
        var fed = false
        var err: NSError?
        // Same converter pattern as `CallAudioEngine.drainCapture`.
        _ = conv.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return buffer
        }
        guard out.frameLength > 0, let channels = out.int16ChannelData else { return }
        pending.append(contentsOf: UnsafeBufferPointer(start: channels[0], count: Int(out.frameLength)))
        let frameSamples = Int(rate / 50)
        while pending.count >= frameSamples {
            let chunk = Array(pending.prefix(frameSamples))
            pending.removeFirst(frameSamples)
            let data = chunk.withUnsafeBytes { Data($0) }
            let sink = onFrame
            DispatchQueue.main.async { sink?(data) }
        }
    }

    private func configureSession(rate: Double) {
        let s = AVAudioSession.sharedInstance()
        // `.default`, not `.voiceChat`: no echo cancellation (it
        // would eat the test tone), and `.defaultToSpeaker` so the
        // cue comes out the loudspeaker.
        try? s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try? s.setPreferredSampleRate(rate)
        try? s.setActive(true)
    }

    private func ensureEngine() throws {
        guard !engineRunning else { return }
        engine.prepare()
        try engine.start()
        engineRunning = true
    }

    private func stopEngineIfIdle() {
        guard !capturing, player == nil, engineRunning else { return }
        engine.stop()
        engineRunning = false
    }
}

// MARK: - Flutter plugin

/// `com.simbridge/audio_test` — Flutter plugin shell for
/// [AudioTestEngine].
///
/// Methods (see `lib/src/link/audio_test.dart`):
/// - `playCue {pcm, rate}` → null (when the tone was consumed).
/// - `startMic {rate}` → null (frames follow on the event channel).
/// - `stopMic` → null.
/// - `playEcho {pcm, rate}` → null (when the echo was consumed).
/// - `stop` → null.
///
/// Events (`com.simbridge/audio_test/events`): mic PCM frames
/// (16-bit little-endian mono, 20 ms each) as byte arrays.
///
/// A failure answers with an error (never a hang): Dart reports it
/// as a failed run with the stages reached so far.
final class AudioTestPlugin: NSObject, FlutterPlugin {
    static func register(with registrar: FlutterPluginRegistrar) {
        let instance = AudioTestPlugin()
        let methods = FlutterMethodChannel(name: "com.simbridge/audio_test", binaryMessenger: registrar.messenger())
        methods.setMethodCallHandler(instance.handle)
        let events = FlutterEventChannel(name: "com.simbridge/audio_test/events", binaryMessenger: registrar.messenger())
        events.setStreamHandler(instance)
    }

    private let engine = AudioTestEngine()
    private var sink: FlutterEventSink?

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "playCue", "playEcho":
            guard let args = call.arguments as? [String: Any],
                  let pcm = (args["pcm"] as? FlutterStandardTypedData)?.data,
                  let rate = (args["rate"] as? NSNumber)?.intValue else {
                result(FlutterError(code: "bad_args", message: "play needs pcm bytes and a rate", details: nil))
                return
            }
            engine.play(pcm: pcm, rate: Double(rate)) { error in
                if let error {
                    result(FlutterError(code: "playback_failed", message: error, details: nil))
                } else {
                    result(nil)
                }
            }
        case "startMic":
            guard let args = call.arguments as? [String: Any],
                  let rate = (args["rate"] as? NSNumber)?.intValue else {
                result(FlutterError(code: "bad_args", message: "startMic needs a rate", details: nil))
                return
            }
            engine.startMic(rate: Double(rate), onFrame: { [weak self] data in
                // Already on main (the engine dispatches there).
                self?.sink?(FlutterStandardTypedData(bytes: data))
            }) { error in
                if let error {
                    result(FlutterError(code: "mic_failed", message: error, details: nil))
                } else {
                    result(nil)
                }
            }
        case "stopMic":
            engine.stopMic()
            result(nil)
        case "stop":
            engine.stop()
            result(nil)
        default:
            result(FlutterMethodNotImplemented)
        }
    }
}

extension AudioTestPlugin: FlutterStreamHandler {
    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        sink = events
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        sink = nil
        return nil
    }
}
