package com.simbridge.sim_bridge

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
//   completes when the speaker consumed it (playback-head marker),
//   not when the bytes were merely written.
// - `startMic {rate}` — start microphone capture; 20 ms PCM frames
//   arrive on the event channel as byte arrays. Returns at once;
//   a failure (no permission, unsupported rate) answers the call
//   with an error instead of hanging.
// - `stopMic`, `stop` — stop capture / everything. Idempotent.
//
// Playback uses AudioTrack (music stream, so the tone comes out the
// loudspeaker). Capture uses AudioRecord with the MIC source —
// deliberately NOT VOICE_COMMUNICATION: its echo canceller would
// suppress the very cue the test is listening for. That also means
// the test hears the room: a pass means "the pipeline ran", not
// "calls will sound right" (same honest limit as the Dart side).
//
// WIRING: registered in `MainActivity.configureFlutterEngine`:
// `flutterEngine.plugins.add(AudioTestPlugin())`.

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

/** The audio-test engine: tone playback + mic capture. */
internal class AudioTestEngine(private val context: Context) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val lock = Any()

    private var playThread: Thread? = null
    private var playStop = AtomicBoolean(false)
    private var recordThread: Thread? = null
    private var recordStop = AtomicBoolean(false)
    private var recorder: AudioRecord? = null
    private var onMicFrame: ((ByteArray) -> Unit)? = null

    fun setMicListener(listener: ((ByteArray) -> Unit)?) {
        synchronized(lock) { onMicFrame = listener }
    }

    /** Plays [pcm] (16-bit LE mono at [rate]) through the speaker.
     * [onDone] fires on the main thread when the speaker consumed
     * it, or with an error message when playback failed. */
    fun play(pcm: ByteArray, rate: Int, onDone: (String?) -> Unit) {
        stopPlayback()
        if (pcm.isEmpty() || rate <= 0) {
            mainHandler.post { onDone("empty cue") }
            return
        }
        playStop.set(false)
        playThread = thread(name = "simbridge-audio-test-play", isDaemon = true) {
            val error = runCatching { playBlocking(pcm, rate) }.getOrElse { it.message ?: "playback failed" }
            mainHandler.post { onDone(error) }
        }
    }

    /** Returns null on success, or an error message. */
    private fun playBlocking(pcm: ByteArray, rate: Int): String? {
        val minBuffer = AudioTrack.getMinBufferSize(
            rate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT)
        if (minBuffer <= 0) return "unsupported rate $rate"
        val totalFrames = pcm.size / 2
        val track = AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build())
            .setAudioFormat(
                AudioFormat.Builder()
                    .setSampleRate(rate)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .build())
            .setBufferSizeInBytes(maxOf(minBuffer * 2, pcm.size))
            .setTransferMode(AudioTrack.MODE_STREAM)
            .build()
        try {
            track.play()
            var written = 0
            while (written < pcm.size && !playStop.get()) {
                val n = track.write(pcm, written, pcm.size - written)
                if (n <= 0) break
                written += n
            }
            if (playStop.get()) return null
            if (written < pcm.size) return "playback write failed"
            // Wait until the speaker consumed the tone (or a
            // generous timeout: the tone length + 3 s). The result
            // must mean "played", not "buffered".
            val timeoutMs = (totalFrames * 1000L / rate) + 3000
            val deadline = System.currentTimeMillis() + timeoutMs
            while (track.playbackHeadPosition < totalFrames &&
                !playStop.get() &&
                System.currentTimeMillis() < deadline) {
                Thread.sleep(10)
            }
            if (playStop.get()) return null
            if (track.playbackHeadPosition < totalFrames) {
                return "playback timed out"
            }
            return null
        } finally {
            runCatching { track.stop() }
            track.release()
        }
    }

    /** Starts microphone capture at [rate]. Returns null on success,
     * or an error message. Frames (20 ms each) go to the listener
     * set by [setMicListener]. */
    fun startMic(rate: Int): String? {
        stopMic()
        if (rate <= 0) return "bad rate $rate"
        if (context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) !=
            PackageManager.PERMISSION_GRANTED) {
            return "microphone permission not granted"
        }
        val frameBytes = (rate / 50) * 2
        val minBuffer = AudioRecord.getMinBufferSize(
            rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        if (minBuffer <= 0) return "unsupported rate $rate"
        val recorder = try {
            AudioRecord(
                MediaRecorder.AudioSource.MIC,
                rate,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                maxOf(minBuffer * 2, frameBytes * 10))
        } catch (e: Exception) {
            return e.message ?: "microphone unavailable"
        }
        if (recorder.state != AudioRecord.STATE_INITIALIZED) {
            recorder.release()
            return "microphone unavailable"
        }
        try {
            recorder.startRecording()
        } catch (e: Exception) {
            recorder.release()
            return e.message ?: "microphone unavailable"
        }
        synchronized(lock) { this.recorder = recorder }
        recordStop.set(false)
        recordThread = thread(name = "simbridge-audio-test-mic", isDaemon = true) {
            readLoop(recorder, frameBytes)
        }
        return null
    }

    private fun readLoop(recorder: AudioRecord, frameBytes: Int) {
        val pending = ByteArray(frameBytes)
        var filled = 0
        val chunk = ByteArray(frameBytes)
        try {
            while (!recordStop.get()) {
                val n = recorder.read(chunk, 0, chunk.size)
                if (n <= 0) {
                    if (n < 0) break
                    continue
                }
                var offset = 0
                while (offset < n) {
                    val take = minOf(n - offset, frameBytes - filled)
                    chunk.copyInto(pending, filled, offset, offset + take)
                    filled += take
                    offset += take
                    if (filled == frameBytes) {
                        filled = 0
                        val frame = pending.copyOf()
                        val listener = synchronized(lock) { onMicFrame }
                        if (listener != null) {
                            mainHandler.post { listener(frame) }
                        }
                    }
                }
            }
        } catch (_: Exception) {
            // The recorder died (route change, stop): the Dart side
            // treats a quiet mic as a timeout, not a crash.
        } finally {
            runCatching { recorder.stop() }
            recorder.release()
            synchronized(lock) {
                if (this.recorder === recorder) this.recorder = null
            }
        }
    }

    fun stopMic() {
        recordStop.set(true)
        // Unblock the read loop at once (a blocking `read` would
        // otherwise hold the thread until the next mic buffer).
        val rec = synchronized(lock) { recorder }
        runCatching { rec?.stop() }
        recordThread?.join(500)
        recordThread = null
    }

    fun stopPlayback() {
        playStop.set(true)
        playThread?.join(500)
        playThread = null
    }

    fun stop() {
        stopPlayback()
        stopMic()
    }
}

/** `com.simbridge/audio_test` — Flutter plugin shell for
 * [AudioTestEngine].
 *
 * Methods (see `lib/src/link/audio_test.dart`):
 * - `playCue {pcm, rate}` → null (when the tone was consumed).
 * - `startMic {rate}` → null (frames follow on the event channel).
 * - `stopMic` → null.
 * - `playEcho {pcm, rate}` → null (when the echo was consumed).
 * - `stop` → null.
 *
 * Events (`com.simbridge/audio_test/events`): mic PCM frames
 * (16-bit little-endian mono, 20 ms each) as byte arrays.
 *
 * A failure answers with an error (never a hang): Dart reports it
 * as a failed run with the stages reached so far.
 */
class AudioTestPlugin : FlutterPlugin, MethodChannel.MethodCallHandler, EventChannel.StreamHandler {
    private var methods: MethodChannel? = null
    private var events: EventChannel? = null
    private var engine: AudioTestEngine? = null
    private var sink: EventChannel.EventSink? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        engine = AudioTestEngine(binding.applicationContext)
        methods = MethodChannel(binding.binaryMessenger, "com.simbridge/audio_test").also {
            it.setMethodCallHandler(this)
        }
        events = EventChannel(binding.binaryMessenger, "com.simbridge/audio_test/events").also {
            it.setStreamHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        engine?.stop()
        engine = null
        methods?.setMethodCallHandler(null)
        methods = null
        events?.setStreamHandler(null)
        events = null
        sink = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val engine = engine
        if (engine == null) {
            result.error("unavailable", "audio test engine not attached", null)
            return
        }
        when (call.method) {
            "playCue", "playEcho" -> {
                val pcm = call.argument<ByteArray>("pcm")
                val rate = call.argument<Int>("rate") ?: -1
                if (pcm == null || pcm.isEmpty() || rate <= 0) {
                    result.error("bad_args", "play needs pcm bytes and a rate", null)
                    return
                }
                engine.play(pcm, rate) { error ->
                    if (error == null) result.success(null)
                    else result.error("playback_failed", error, null)
                }
            }
            "startMic" -> {
                val rate = call.argument<Int>("rate") ?: -1
                val error = engine.startMic(rate)
                if (error == null) result.success(null)
                else result.error("mic_failed", error, null)
            }
            "stopMic" -> {
                engine.stopMic()
                result.success(null)
            }
            "stop" -> {
                engine.stop()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
        engine?.setMicListener { frame ->
            mainHandler.post { sink?.success(frame) }
        }
    }

    override fun onCancel(arguments: Any?) {
        engine?.setMicListener(null)
        sink = null
    }
}
