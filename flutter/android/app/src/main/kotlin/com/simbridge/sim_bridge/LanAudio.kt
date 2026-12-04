package com.simbridge.sim_bridge

// LAN audio for near mode (UDP on Wi-Fi / hotspot, fallback to BLE).
//
// Adapted from EasyCall's `LanAudio.kt` (MIT License, Copyright (c)
// EasyCall contributors — https://github.com/ehsatn/EZcall):
// the engine structure, probe exchange and route logic are theirs;
// the seal is re-implemented here in the same wire format as
// EasyCall's `Wire.AudioSeal` (AES-256-GCM, header `5 ‖ seq:u32be`,
// nonce `direction:u32be ‖ 0 ‖ seq`, AAD = header), and the plugin
// shell (`com.simbridge/lan_audio`) is sim-bridge's own.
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
// channel — it never goes over the air in the clear. Directions:
// 1 = Android→iPhone, 2 = iPhone→Android (audio); 3/4 for probes
// (listener answers, connector probes).
//
// WIRING: this file only defines the engine + plugin. The coordinator
// registers it with one line in `MainActivity.configureFlutterEngine`:
// `flutterEngine.plugins.add(LanAudioPlugin())`.
//
// NOTE: the Android side is the listener (it holds the SIM and is the
// BLE peripheral); the iPhone connects. `listen` binds the UDP socket
// on the Wi-Fi interfaces (plus the hotspot interface, which
// tethering owns outside ConnectivityManager).

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.Closeable
import java.io.IOException
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.nio.ByteBuffer
import java.nio.channels.DatagramChannel
import java.nio.channels.SelectionKey
import java.nio.channels.Selector
import java.util.concurrent.ArrayBlockingQueue
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import kotlin.concurrent.thread

/** AES-256-GCM seal for one LAN audio datagram. Wire format (same as
 * EasyCall's `Wire.AudioSeal`, so the Kotlin and Swift sides agree):
 * `header ‖ ciphertext ‖ tag`, where `header = 5 ‖ seq:u32be` (5
 * bytes), nonce = `direction:u32be ‖ 0 ‖ seq:u32be` (12 bytes), AAD =
 * header, 128-bit tag. Sequences are per-direction and strictly
 * increasing: a replayed or old packet is rejected, a gap is allowed
 * (voice is drop-late). */
internal class LanAudioSeal(key: ByteArray, private val outgoing: Int, private val incoming: Int) {
    private val keySpec = SecretKeySpec(key.copyOf(), "AES")
    private var nextSend = 0L
    private var lastReceived = -1L

    init {
        require(key.size == 32 && outgoing != incoming)
    }

    fun seal(payload: ByteArray): ByteArray {
        require(payload.size in 1..MAX_PAYLOAD && nextSend <= 0xFFFF_FFFFL)
        val header = ByteBuffer.allocate(5).put(AUDIO_PACKET).putInt(nextSend.toInt()).array()
        val sealed = cipher(Cipher.ENCRYPT_MODE, outgoing, nextSend, header).doFinal(payload)
        nextSend++
        return header + sealed
    }

    fun open(packet: ByteArray): ByteArray? {
        if (packet.size !in OVERHEAD + 1..MAX_PAYLOAD + OVERHEAD || packet[0] != AUDIO_PACKET) return null
        val sequence = ByteBuffer.wrap(packet, 1, 4).int.toLong() and 0xFFFF_FFFFL
        if (sequence <= lastReceived) return null
        val payload = runCatching {
            cipher(Cipher.DECRYPT_MODE, incoming, sequence, packet.copyOfRange(0, 5))
                .doFinal(packet, 5, packet.size - 5)
        }.getOrNull() ?: return null
        lastReceived = sequence
        return payload
    }

    private fun cipher(mode: Int, direction: Int, sequence: Long, aad: ByteArray): Cipher =
        Cipher.getInstance("AES/GCM/NoPadding").apply {
            val nonce = ByteBuffer.allocate(12).putInt(direction).putInt(0).putInt(sequence.toInt()).array()
            init(mode, keySpec, GCMParameterSpec(128, nonce))
            updateAAD(aad)
        }

    companion object {
        const val ANDROID_TO_IPHONE = 1
        const val IPHONE_TO_ANDROID = 2
        const val MAX_PAYLOAD = 1_024
        const val OVERHEAD = 21 // 5-byte header + 16-byte GCM tag
        private const val AUDIO_PACKET: Byte = 5

        fun sequence(packet: ByteArray): Long =
            ByteBuffer.wrap(packet, 1, 4).int.toLong() and 0xFFFF_FFFFL
    }
}

/** Authenticated probe packets (type 6): `6 ‖ seal(time ‖ echo)`,
 * sealed with directions 3/4 so probes never collide with audio
 * sequences. The connector probes; the listener answers with the
 * probe's time echoed back. */
internal class LanAudioProof(key: ByteArray, sender: Boolean) {
    data class Ping(val time: Long, val echo: Long)

    // Audio uses nonce directions 1 and 2. Probes use 3 and 4 with independent counters.
    private val seal = LanAudioSeal(key, if (sender) 3 else 4, if (sender) 4 else 3)

    fun packet(time: Long, echo: Long): ByteArray =
        byteArrayOf(TYPE) + seal.seal(ByteBuffer.allocate(16).putLong(time).putLong(echo).array())

    fun read(bytes: ByteArray): Ping? {
        if (bytes.size != 1 + LanAudioSeal.OVERHEAD + 16 || bytes[0] != TYPE) return null
        val payload = seal.open(bytes.copyOfRange(1, bytes.size)) ?: return null
        val buffer = ByteBuffer.wrap(payload)
        val time = buffer.long
        val echo = buffer.long
        return if (time > 0 && echo >= 0) Ping(time, echo) else null
    }

    companion object {
        const val TYPE: Byte = 6
        const val INTERVAL_MS = 150L
        const val TIMEOUT_MS = 650L
        fun fresh(time: Long, now: Long) = time > 0 && now - time in 0 until TIMEOUT_MS
    }
}

/** Audio remains on BLE until the paired phones prove a bidirectional Wi-Fi route. */
internal class LanAudio private constructor(
    private val channels: List<DatagramChannel>,
    private val selector: Selector,
    private val targets: List<InetSocketAddress>,
    private val proof: LanAudioProof,
    private val seal: LanAudioSeal,
    private val onAudio: (ByteArray) -> Unit,
    private val onRoute: (Boolean) -> Unit
) : Closeable {
    private data class Peer(val channel: DatagramChannel, val address: InetSocketAddress)
    private data class Route(val peer: Peer, val expires: Long)
    private data class Packet(val bytes: ByteArray, val expires: Long)
    private data class Binding(val address: Inet4Address?, val network: Network?)
    private data class Challenge(val first: Long, val last: Long)

    private val sender = targets.isEmpty()
    private val pending = ArrayBlockingQueue<Packet>(5)
    @Volatile private var closed = false
    @Volatile private var route: Route? = null
    private val challenges = LinkedHashMap<Peer, Challenge>()
    private var echo = 0L
    private var firstProbe = 0L
    private var lastProbe = 0L
    private val localAddresses = channels.map { it.localAddress as InetSocketAddress }

    /** Local port + hosts for the `lan.offer` (Dart sends it to the peer). */
    val offer: Map<String, Any>
        get() = mapOf(
            "port" to localAddresses.first().port,
            "hosts" to localAddresses.map { it.address.hostAddress },
        )

    /** Whether the Wi-Fi route is currently proven. */
    val isUp: Boolean get() = route != null

    /** Sends one (already AudioFrame-encoded) frame over LAN. Returns
     * false when there is no route or the frame is stale — the caller
     * (Dart) falls back to BLE for that frame. */
    fun send(bytes: ByteArray, expires: Long): Boolean {
        val now = SystemClock.elapsedRealtime()
        if (closed || expires <= now || route?.expires?.let { it > now } != true) return false
        val sealed = runCatching { seal.seal(bytes) }.getOrNull() ?: return false
        val packet = Packet(sealed, expires)
        if (!pending.offer(packet)) {
            pending.poll()
            if (!pending.offer(packet)) return false
        }
        runCatching { selector.wakeup() }
        return true
    }

    fun discardPending() = pending.clear()

    private fun run() {
        val buffer = ByteBuffer.allocate(LanAudioSeal.MAX_PAYLOAD + LanAudioSeal.OVERHEAD + 1)
        var nextProbe = 0L
        var targetOffset = 0
        try {
            while (!closed) {
                val now = SystemClock.elapsedRealtime()
                if (route?.let { it.expires <= now } == true) {
                    useRoute(null)
                    echo = 0
                }
                if (!sender && now >= nextProbe) {
                    if (firstProbe == 0L) firstProbe = now
                    lastProbe = now
                    val peer = route?.peer
                    if (peer == null) {
                        for (i in targets.indices) {
                            val target = targets[(targetOffset + i) % targets.size]
                            write(proof.packet(now, 0), Peer(channels.first(), target))
                        }
                        targetOffset = (targetOffset + 1) % targets.size
                    } else write(proof.packet(now, echo), peer)
                    nextProbe = now + LanAudioProof.INTERVAL_MS
                }
                repeat(5) {
                    val packet = pending.poll() ?: return@repeat
                    val at = SystemClock.elapsedRealtime()
                    if (packet.expires <= at) return@repeat
                    val active = route?.takeIf { it.expires > at }
                    if (active == null || !write(packet.bytes, active.peer)) {
                        useRoute(null)
                        // Voice is drop-late: a frame queued for a
                        // dead route is dropped, not re-sent over BLE
                        // (Dart already moved on to the next frame).
                    }
                }
                selector.select(LanAudioProof.INTERVAL_MS)
                val ready = selector.selectedKeys().iterator()
                while (ready.hasNext()) {
                    val channel = ready.next().channel() as DatagramChannel
                    ready.remove()
                    // Bound each read burst so incoming traffic cannot starve the outgoing voice queue.
                    for (i in 0 until 16) {
                        buffer.clear()
                        val address = channel.receive(buffer) as? InetSocketAddress ?: break
                        if (buffer.position() == buffer.capacity()) continue
                        receive(buffer.array().copyOf(buffer.position()), Peer(channel, address))
                    }
                }
            }
        } catch (_: IOException) {
            // A lost Wi-Fi socket leaves the BLE media path available.
        } finally {
            useRoute(null)
            if (!closed) {
                // Nothing to flush over BLE from here: Dart owns the fallback per frame.
                pending.clear()
            }
            channels.forEach { runCatching { it.close() } }
            runCatching { selector.close() }
        }
    }

    private fun receive(bytes: ByteArray, peer: Peer) {
        if (closed || !localAddress(peer.address.address) || (!sender && peer.address !in targets)) return
        val now = SystemClock.elapsedRealtime()
        if (bytes.firstOrNull() == LanAudioProof.TYPE) {
            if (route?.let { it.expires > now && it.peer != peer } == true) return
            val ping = proof.read(bytes) ?: return
            if (sender) {
                val previous = challenges.remove(peer)?.takeIf { LanAudioProof.fresh(it.last, now) }
                if (previous != null && ping.echo in previous.first..previous.last && LanAudioProof.fresh(ping.echo, now)) {
                    useRoute(Route(peer, ping.echo + LanAudioProof.TIMEOUT_MS))
                }
                if (challenges.size == MAX_HOSTS) challenges.remove(challenges.keys.first())
                challenges[peer] = Challenge(previous?.first ?: now, now)
                write(proof.packet(now, ping.time), peer)
            } else if (ping.echo in firstProbe..lastProbe && LanAudioProof.fresh(ping.echo, now)) {
                echo = ping.time
                useRoute(Route(peer, ping.echo + LanAudioProof.TIMEOUT_MS))
            }
        } else if (bytes.firstOrNull() == 5.toByte() && bytes.size > LanAudioSeal.OVERHEAD &&
            (route?.let { it.peer == peer && it.expires > now } == true ||
                sender && challenges[peer]?.let { LanAudioProof.fresh(it.last, now) } == true)) {
            // Unseal before handing to Dart: Dart works with plain
            // AudioFrame bytes, the same as the BLE audio channel.
            seal.open(bytes)?.let { onAudio(it) }
        }
    }

    private fun write(bytes: ByteArray, peer: Peer): Boolean = try {
        peer.channel.send(ByteBuffer.wrap(bytes), peer.address) == bytes.size
    } catch (_: IOException) {
        false
    }

    private fun useRoute(next: Route?) {
        if (!closed && (route == null) != (next == null)) {
            Log.i("SimBridgeLanAudio", if (next == null) "Call audio using Bluetooth" else "Call audio using direct Wi-Fi")
            onRoute(next != null)
        }
        route = next
    }

    override fun close() {
        closed = true
        pending.clear()
        // The worker owns socket cleanup. Wake it even when the network is idle.
        runCatching { selector.wakeup() }
    }

    companion object {
        private const val MAX_HOSTS = 4

        fun listen(context: Context, key: ByteArray, onAudio: (ByteArray) -> Unit,
                   onRoute: (Boolean) -> Unit): LanAudio? = runCatching {
            val manager = context.getSystemService(ConnectivityManager::class.java)
            val wifi = manager.wifiBindings()
            // The hotspot interface is owned by tethering, outside ConnectivityManager's Wi-Fi client networks.
            val hotspot = NetworkInterface.getNetworkInterfaces().toList().asSequence()
                .filter { it.isUp && isWifiInterface(it.name) }
                .flatMap { it.inetAddresses.toList().asSequence() }
                .filterIsInstance<Inet4Address>().filter(::localAddress).map { Binding(it, null) }.toList()
            // Tethering can expose the same IP as a managed Wi-Fi Network. Keep the address-only
            // option in case Android refuses to attach an app socket to that Network.
            val bindings = (wifi + hotspot).distinct()
            if (bindings.isEmpty()) return null
            open(emptyList(), bindings, key, onAudio, onRoute)
        }.getOrNull()

        fun connect(context: Context, port: Int, hosts: List<String>, key: ByteArray,
                    onAudio: (ByteArray) -> Unit, onRoute: (Boolean) -> Unit): LanAudio? = runCatching {
            if (port !in 1024..65535 || hosts.size !in 1..MAX_HOSTS) return null
            val manager = context.getSystemService(ConnectivityManager::class.java)
            val wifi = manager.allNetworks.firstOrNull { network ->
                manager.getNetworkCapabilities(network)?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true
            } ?: return null
            val targets = hosts.mapNotNull { parseAddress(it) }
                .distinct().map { InetSocketAddress(it, port) }
            if (targets.isEmpty()) return null
            open(targets, listOf(Binding(null, wifi)), key, onAudio, onRoute)
        }.getOrNull()

        private fun open(targets: List<InetSocketAddress>, bindings: List<Binding>, key: ByteArray,
                         onAudio: (ByteArray) -> Unit, onRoute: (Boolean) -> Unit): LanAudio {
            val selector = Selector.open()
            val channels = mutableListOf<DatagramChannel>()
            var port = 0
            try {
                for (binding in bindings) {
                    if (channels.size == MAX_HOSTS) break
                    if (channels.any { (it.localAddress as InetSocketAddress).address == binding.address }) continue
                    val channel = DatagramChannel.open()
                    try {
                        binding.network?.bindSocket(channel.socket())
                        channel.bind(InetSocketAddress(binding.address, port))
                        channel.configureBlocking(false)
                        channel.register(selector, SelectionKey.OP_READ)
                        port = (channel.localAddress as InetSocketAddress).port
                        channels.add(channel)
                    } catch (_: Exception) {
                        channel.close()
                    }
                }
                if (channels.isEmpty()) throw IOException("No Wi-Fi socket could be opened")
                val sender = targets.isEmpty()
                val seal = LanAudioSeal(
                    key,
                    if (sender) LanAudioSeal.ANDROID_TO_IPHONE else LanAudioSeal.IPHONE_TO_ANDROID,
                    if (sender) LanAudioSeal.IPHONE_TO_ANDROID else LanAudioSeal.ANDROID_TO_IPHONE,
                )
                return LanAudio(channels, selector, targets, LanAudioProof(key, sender), seal, onAudio, onRoute)
                    .also { thread(name = "simbridge-wifi-audio", isDaemon = true) { it.run() } }
            } catch (error: Exception) {
                channels.forEach { runCatching { it.close() } }
                selector.close()
                throw error
            }
        }

        private fun ConnectivityManager.wifiBindings(): List<Binding> = allNetworks.flatMap { network ->
            if (getNetworkCapabilities(network)?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true) {
                getLinkProperties(network)?.linkAddresses.orEmpty().map { it.address }
                    .filterIsInstance<Inet4Address>().filter(::localAddress)
                    .map { Binding(it, network) }
            } else emptyList()
        }

        private fun isWifiInterface(name: String) =
            name.startsWith("wlan") || name.startsWith("swlan") || name.startsWith("ap") ||
                name.startsWith("softap") || name.startsWith("wifi")

        internal fun parseAddress(host: String): Inet4Address? {
            if (host.length !in 7..15) return null
            val parts = host.split('.')
            if (parts.size != 4) return null
            val octets = parts.map { part ->
                val value = part.toIntOrNull()?.takeIf { it in 0..255 } ?: return null
                if (value.toString() != part) return null
                value.toByte()
            }
            return (InetAddress.getByAddress(octets.toByteArray()) as? Inet4Address)?.takeIf(::localAddress)
        }

        private fun localAddress(address: InetAddress) =
            address is Inet4Address && (address.isSiteLocalAddress || address.isLinkLocalAddress)
    }
}

/** `com.simbridge/lan_audio` — Flutter plugin shell for [LanAudio].
 *
 * Methods (see `lib/src/link/lan_audio.dart`):
 * - `listen {key}` → `{port, hosts}` or null (no Wi-Fi socket).
 * - `connect {port, hosts, key}` → bool.
 * - `sendAudio {bytes}` → bool (false = no LAN route, use BLE).
 * - `stop` → null.
 *
 * Events (`com.simbridge/lan_audio/events`):
 * - `{t: 'route', route: 'lan' | 'ble'}` — route changes.
 * - `{t: 'audio', bytes}` — one unsealed audio frame (AudioFrame
 *   bytes, same as the BLE audio channel).
 *
 * One engine at a time: `listen` / `connect` replace a running one.
 * The engine's worker thread owns the sockets; callbacks are posted
 * to the main thread before reaching the event sink.
 */
class LanAudioPlugin : FlutterPlugin, MethodChannel.MethodCallHandler, EventChannel.StreamHandler {
    private var methods: MethodChannel? = null
    private var events: EventChannel? = null
    private var appContext: Context? = null
    private var engine: LanAudio? = null
    private var sink: EventChannel.EventSink? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        methods = MethodChannel(binding.binaryMessenger, "com.simbridge/lan_audio").also {
            it.setMethodCallHandler(this)
        }
        events = EventChannel(binding.binaryMessenger, "com.simbridge/lan_audio/events").also {
            it.setStreamHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        stopEngine()
        methods?.setMethodCallHandler(null)
        methods = null
        events?.setStreamHandler(null)
        events = null
        sink = null
        appContext = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "listen" -> {
                val key = (call.argument<ByteArray>("key")) ?: run {
                    result.success(null)
                    return
                }
                val context = appContext
                if (context == null || key.size != 32) {
                    result.success(null)
                    return
                }
                stopEngine()
                val created = LanAudio.listen(context, key, ::emitAudio, ::emitRoute)
                engine = created
                result.success(created?.offer)
            }
            "connect" -> {
                val port = (call.argument<Int>("port")) ?: -1
                @Suppress("UNCHECKED_CAST")
                val hosts = (call.argument<List<Any>>("hosts"))
                    ?.mapNotNull { it as? String } ?: emptyList()
                val key = (call.argument<ByteArray>("key")) ?: run {
                    result.success(false)
                    return
                }
                val context = appContext
                if (context == null || key.size != 32) {
                    result.success(false)
                    return
                }
                stopEngine()
                val created = LanAudio.connect(context, port, hosts, key, ::emitAudio, ::emitRoute)
                engine = created
                result.success(created != null)
            }
            "sendAudio" -> {
                val bytes = call.argument<ByteArray>("bytes")
                // 60 ms expiry, like the BLE audio channel: stale
                // frames are dropped, never queued behind the call.
                val sent = bytes != null &&
                    (engine?.send(bytes, SystemClock.elapsedRealtime() + 60) == true)
                result.success(sent)
            }
            "stop" -> {
                stopEngine()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
    }

    override fun onCancel(arguments: Any?) {
        sink = null
    }

    private fun stopEngine() {
        engine?.close()
        engine = null
        emitRoute(false)
    }

    private fun emitAudio(bytes: ByteArray) {
        mainHandler.post {
            sink?.success(mapOf("t" to "audio", "bytes" to bytes))
        }
    }

    private fun emitRoute(lan: Boolean) {
        mainHandler.post {
            sink?.success(mapOf("t" to "route", "route" to if (lan) "lan" else "ble"))
        }
    }
}
