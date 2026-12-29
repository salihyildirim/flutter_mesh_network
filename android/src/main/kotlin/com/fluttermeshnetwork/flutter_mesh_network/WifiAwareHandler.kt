package com.fluttermeshnetwork.flutter_mesh_network

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.wifi.aware.AttachCallback
import android.net.wifi.aware.DiscoverySession
import android.net.wifi.aware.DiscoverySessionCallback
import android.net.wifi.aware.PeerHandle
import android.net.wifi.aware.PublishConfig
import android.net.wifi.aware.PublishDiscoverySession
import android.net.wifi.aware.SubscribeConfig
import android.net.wifi.aware.SubscribeDiscoverySession
import android.net.wifi.aware.WifiAwareManager
import android.net.wifi.aware.WifiAwareSession
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.nio.charset.StandardCharsets

/**
 * Wi-Fi Aware (NAN) discovery and messaging: the Android side of the opt-in
 * `TransportType.nearby`. Experimental — not verified on physical devices.
 *
 * Channel: `flutter_mesh_network/nearby`
 *
 * Discovery data is "MSH2|userId"; names and positions travel inside
 * (sealable) mesh messages, never in clear-text discovery data. A frame goes
 * out as one NAN message of at most 255 bytes, or as numbered chunks.
 *
 * Everything here runs on the main thread: method calls, framework callbacks
 * (they are given [mainHandler]) and the availability broadcast.
 */
class WifiAwareHandler(private val context: Context) {

    companion object {
        private const val TAG = "MshNearby"
        private const val MAX_NAN_MESSAGE_SIZE = 255
        private const val CHUNK_HEADER_OVERHEAD = 40
        private const val CHUNK_SEND_DELAY_MS = 50L
        private const val SERVICE_INFO_PREFIX = "MSH2|"
        private const val PING_PREFIX = "PING|"
        private const val SEND_TIMEOUT_MS = 10_000L
        private const val MAX_CHUNK_ENTRIES = 32
        private const val MAX_TOTAL_PARTS = 512
        private const val MAX_ASSEMBLED_CHARS = 131_072
        private const val PEER_TIMEOUT_MS = 5 * 60_000L
    }

    /** A peer and the discovery session its handle belongs to: a handle is
     *  only valid in the session that produced it. */
    private class Peer(val handle: PeerHandle, val session: DiscoverySession, var lastHeard: Long)

    private val mainHandler = Handler(Looper.getMainLooper())
    private var methodChannel: MethodChannel? = null

    private val wifiAwareManager =
        context.getSystemService(Context.WIFI_AWARE_SERVICE) as? WifiAwareManager
    private var wifiAwareSession: WifiAwareSession? = null
    private var publishSession: PublishDiscoverySession? = null
    private var subscribeSession: SubscribeDiscoverySession? = null

    private val peers = mutableMapOf<String, Peer>()
    private val peerIdByHandle = mutableMapOf<Int, String>()

    // What to publish and subscribe to again when Wi-Fi Aware comes back.
    // Null while stopped: nothing may come back to life then.
    private var serviceName: String? = null
    private var userId: String? = null

    // Chunk assembly: "peer:message" -> text received so far.
    private val incomingChunks = mutableMapOf<String, StringBuilder>()

    // Outstanding sends by NAN message id, completed from the session callbacks.
    private val pendingSends = mutableMapOf<Int, (Boolean) -> Unit>()
    private var lastMessageId = 0
    private var lastChunkedMessage = 0

    private var availabilityReceiver: BroadcastReceiver? = null

    /** Set from Dart (MeshConfig.enableLogging). Logs never carry payloads or names. */
    var logging = false

    init {
        registerAvailabilityReceiver()
    }

    fun setMethodChannel(channel: MethodChannel) {
        methodChannel = channel
    }

    private fun log(message: String) {
        if (logging) Log.d(TAG, message)
    }

    /** A framework call that throws (e.g. a SecurityException without the
     *  nearby-devices permission) must not take the app down. */
    private inline fun safely(block: () -> Unit): Boolean =
        try {
            block()
            true
        } catch (e: Exception) {
            log("Wi-Fi Aware call failed: ${e.javaClass.simpleName}")
            false
        }

    // =========================================================================
    // MethodCall dispatch
    // =========================================================================

    fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isAvailable" -> {
                logging = call.argument<Boolean>("logging") == true
                result.success(isAvailable())
            }

            "publish" -> {
                serviceName = call.argument<String>("serviceName")
                userId = call.argument<String>("userId")
                withSession(result) { session -> publish(session) }
            }

            "subscribe" -> {
                serviceName = call.argument<String>("serviceName")
                withSession(result) { session -> subscribe(session) }
            }

            "sendMessage" -> send(
                call.argument<String>("peerId") ?: "",
                call.argument<String>("data") ?: "",
                result
            )

            "getPeers" -> result.success(peers.keys.map { mapOf("id" to it) })

            "stop" -> {
                stop()
                result.success(null)
            }

            else -> result.notImplemented()
        }
    }

    // =========================================================================
    // Availability
    // =========================================================================

    private fun isAvailable(): Boolean =
        context.packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI_AWARE) &&
            isManagerAvailable()

    private fun isManagerAvailable(): Boolean =
        try {
            wifiAwareManager?.isAvailable == true
        } catch (e: SecurityException) {
            false // ACCESS_WIFI_STATE is not declared
        }

    private fun registerAvailabilityReceiver() {
        if (wifiAwareManager == null) return
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context, intent: Intent) {
                if (intent.action != WifiAwareManager.ACTION_WIFI_AWARE_STATE_CHANGED) return
                val available = isManagerAvailable()
                log("Wi-Fi Aware availability changed: $available")
                if (!available) {
                    // The system has ended every session; their handles are void.
                    dropSessions()
                    methodChannel?.invokeMethod("onAvailabilityChanged", false)
                } else if (wifiAwareSession == null && serviceName != null) {
                    resume()
                }
            }
        }
        val filter = IntentFilter(WifiAwareManager.ACTION_WIFI_AWARE_STATE_CHANGED)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            context.registerReceiver(receiver, filter)
        }
        availabilityReceiver = receiver
    }

    /** Publishes and subscribes again after Wi-Fi Aware came back. */
    private fun resume() {
        log("Re-attaching after availability restore")
        attach(
            onAttached = { session ->
                val up = safely { publish(session) } or safely { subscribe(session) }
                methodChannel?.invokeMethod("onAvailabilityChanged", up)
            },
            onFailed = { log("Re-attach failed") }
        )
    }

    // =========================================================================
    // Sessions
    // =========================================================================

    /** Runs [block] with the attached session and answers whether it went through. */
    private fun withSession(result: MethodChannel.Result, block: (WifiAwareSession) -> Unit) {
        attach(
            onAttached = { session -> result.success(safely { block(session) }) },
            onFailed = { result.success(false) }
        )
    }

    private fun attach(onAttached: (WifiAwareSession) -> Unit, onFailed: () -> Unit) {
        wifiAwareSession?.let {
            onAttached(it)
            return
        }
        val manager = wifiAwareManager
        if (manager == null) {
            onFailed()
            return
        }
        val requested = safely {
            manager.attach(object : AttachCallback() {
                override fun onAttached(session: WifiAwareSession) {
                    log("Wi-Fi Aware session attached")
                    wifiAwareSession = session
                    onAttached(session)
                }

                override fun onAttachFailed() {
                    log("Wi-Fi Aware attach failed")
                    onFailed()
                }

                override fun onAwareSessionTerminated() {
                    log("Wi-Fi Aware session terminated")
                    dropSessions()
                }
            }, mainHandler)
        }
        if (!requested) onFailed()
    }

    private fun publish(session: WifiAwareSession) {
        val name = serviceName ?: return
        val info = (SERVICE_INFO_PREFIX + (userId ?: "")).toByteArray(StandardCharsets.UTF_8)
        val config = PublishConfig.Builder()
            .setServiceName(name)
            .setPublishType(PublishConfig.PUBLISH_TYPE_UNSOLICITED)
            .setServiceSpecificInfo(info.copyOf(minOf(info.size, MAX_NAN_MESSAGE_SIZE)))
            .setTerminateNotificationEnabled(true)
            .build()

        session.publish(config, object : DiscoverySessionCallback() {
            override fun onPublishStarted(session: PublishDiscoverySession) {
                log("Publish started")
                publishSession = session
            }

            override fun onMessageReceived(peerHandle: PeerHandle, message: ByteArray) {
                publishSession?.let { receive(peerHandle, message, it) }
            }

            override fun onMessageSendSucceeded(messageId: Int) = completeSend(messageId, true)

            override fun onMessageSendFailed(messageId: Int) = completeSend(messageId, false)

            override fun onSessionTerminated() {
                log("Publish session terminated")
                publishSession?.let { forgetPeersOf(it) }
                publishSession = null
            }
        }, mainHandler)
    }

    private fun subscribe(session: WifiAwareSession) {
        val name = serviceName ?: return
        val config = SubscribeConfig.Builder()
            .setServiceName(name)
            .setSubscribeType(SubscribeConfig.SUBSCRIBE_TYPE_PASSIVE)
            .setTerminateNotificationEnabled(true)
            .build()

        session.subscribe(config, object : DiscoverySessionCallback() {
            override fun onSubscribeStarted(session: SubscribeDiscoverySession) {
                log("Subscribe started")
                subscribeSession = session
            }

            override fun onServiceDiscovered(
                peerHandle: PeerHandle,
                serviceSpecificInfo: ByteArray?,
                matchFilter: MutableList<ByteArray>?
            ) = discovered(peerHandle, serviceSpecificInfo)

            override fun onServiceDiscoveredWithinRange(
                peerHandle: PeerHandle,
                serviceSpecificInfo: ByteArray?,
                matchFilter: MutableList<ByteArray>?,
                distanceMm: Int
            ) = discovered(peerHandle, serviceSpecificInfo)

            override fun onMessageReceived(peerHandle: PeerHandle, message: ByteArray) {
                subscribeSession?.let { receive(peerHandle, message, it) }
            }

            override fun onMessageSendSucceeded(messageId: Int) = completeSend(messageId, true)

            override fun onMessageSendFailed(messageId: Int) = completeSend(messageId, false)

            override fun onSessionTerminated() {
                log("Subscribe session terminated")
                subscribeSession?.let { forgetPeersOf(it) }
                subscribeSession = null
            }
        }, mainHandler)
    }

    /** Every session is gone (Wi-Fi Aware lost, or stopping): nothing can be
     *  sent, and nobody may be left waiting for an answer. */
    private fun dropSessions() {
        pendingSends.values.toList().forEach { it(false) }
        pendingSends.clear()
        mainHandler.removeCallbacksAndMessages(null) // chunks and timeouts still queued
        wifiAwareSession = null
        publishSession = null
        subscribeSession = null
        peers.clear()
        peerIdByHandle.clear()
        incomingChunks.clear()
    }

    // =========================================================================
    // Peers
    // =========================================================================

    private fun discovered(peerHandle: PeerHandle, serviceSpecificInfo: ByteArray?) {
        val session = subscribeSession ?: return
        val info = serviceSpecificInfo?.toString(StandardCharsets.UTF_8) ?: return
        if (!info.startsWith(SERVICE_INFO_PREFIX)) return // not a mesh node
        val peerId = info.substring(SERVICE_INFO_PREFIX.length)
        if (peerId.isEmpty()) return

        register(peerId, peerHandle, session)
        log("Peer discovered")
        methodChannel?.invokeMethod("onPeerDiscovered", mapOf("id" to peerId))

        // The publisher cannot see who subscribed: introduce this node, so the
        // link works in both directions.
        safely {
            session.sendMessage(
                peerHandle, 0, (PING_PREFIX + (userId ?: "")).toByteArray(StandardCharsets.UTF_8)
            )
        }
    }

    private fun register(peerId: String, handle: PeerHandle, session: DiscoverySession) {
        peers[peerId]?.let { peerIdByHandle.remove(it.handle.hashCode()) }
        peers[peerId] = Peer(handle, session, System.currentTimeMillis())
        peerIdByHandle[handle.hashCode()] = peerId
    }

    private fun forget(peerId: String) {
        peers.remove(peerId)?.let { peerIdByHandle.remove(it.handle.hashCode()) }
    }

    private fun forgetPeersOf(session: DiscoverySession) {
        peers.filterValues { it.session === session }.keys.toList().forEach { forget(it) }
    }

    /** A peer that does not acknowledge and has not been heard for a while has
     *  left. One that is merely quiet stays: it may not be discovered again. */
    private fun sendFailed(peerId: String) {
        val peer = peers[peerId] ?: return
        if (System.currentTimeMillis() - peer.lastHeard > PEER_TIMEOUT_MS) forget(peerId)
    }

    // =========================================================================
    // Receiving
    // =========================================================================

    private fun receive(peerHandle: PeerHandle, message: ByteArray, session: DiscoverySession) {
        val data = String(message, StandardCharsets.UTF_8)

        if (data.startsWith(PING_PREFIX)) {
            val peerId = data.substring(PING_PREFIX.length)
            if (peerId.isNotEmpty()) {
                register(peerId, peerHandle, session)
                log("Ping received")
            }
            return
        }

        val peerId = peerIdByHandle[peerHandle.hashCode()]
        peerId?.let { peers[it] }?.lastHeard = System.currentTimeMillis()

        if (data.startsWith("CHUNK|")) {
            receiveChunk(peerId ?: peerHandle.hashCode().toString(), data)
            return
        }
        val payload = data.removePrefix("FULL|")
        log("Message received (${payload.length} chars)")
        methodChannel?.invokeMethod("onMessageReceived", payload)
    }

    private fun receiveChunk(peerId: String, data: String) {
        val parts = data.split("|", limit = 5)
        if (parts.size < 5) return
        val index = parts[2].toIntOrNull() ?: return
        val total = parts[3].toIntOrNull() ?: return
        if (total !in 1..MAX_TOTAL_PARTS || index !in 0 until total) return
        val key = "$peerId:${parts[1]}"

        if (index == 0) {
            // Anyone in range can start assemblies at will: bound them.
            if (incomingChunks.size >= MAX_CHUNK_ENTRIES) incomingChunks.remove(incomingChunks.keys.first())
            incomingChunks[key] = StringBuilder()
        }
        val buffer = incomingChunks[key] ?: return
        if (buffer.length + parts[4].length > MAX_ASSEMBLED_CHARS) {
            incomingChunks.remove(key)
            return
        }
        buffer.append(parts[4])

        if (index == total - 1) {
            incomingChunks.remove(key)
            log("Message assembled (${buffer.length} chars)")
            methodChannel?.invokeMethod("onMessageReceived", buffer.toString())
        }
    }

    // =========================================================================
    // Sending
    // =========================================================================

    /** Answers true only once the peer acknowledged every part. A message that
     *  cannot be sent now is not kept here: the router offers it again. */
    private fun send(peerId: String, data: String, result: MethodChannel.Result) {
        val peer = peers[peerId]
        if (peer == null) {
            result.success(false)
            return
        }
        val parts = if (data.length <= MAX_NAN_MESSAGE_SIZE - 5) {
            listOf("FULL|$data")
        } else {
            val chunks = data.chunked(MAX_NAN_MESSAGE_SIZE - CHUNK_HEADER_OVERHEAD)
            if (chunks.size > MAX_TOTAL_PARTS) {
                result.success(false)
                return
            }
            val message = ++lastChunkedMessage
            chunks.mapIndexed { index, chunk -> "CHUNK|$message|$index|${chunks.size}|$chunk" }
        }

        val ids = List(parts.size) { ++lastMessageId }
        var remaining = ids.size
        var done = false
        fun finish(ok: Boolean) {
            if (done) return
            done = true
            ids.forEach { pendingSends.remove(it) }
            if (ok) peers[peerId]?.lastHeard = System.currentTimeMillis() else sendFailed(peerId)
            result.success(ok)
        }
        for (id in ids) {
            pendingSends[id] = { ok -> if (!ok) finish(false) else if (--remaining == 0) finish(true) }
        }
        parts.forEachIndexed { index, part ->
            mainHandler.postDelayed({
                if (!done && !safely {
                        peer.session.sendMessage(peer.handle, ids[index], part.toByteArray(StandardCharsets.UTF_8))
                    }) {
                    finish(false)
                }
            }, index * CHUNK_SEND_DELAY_MS)
        }
        mainHandler.postDelayed({ finish(false) }, SEND_TIMEOUT_MS + parts.size * CHUNK_SEND_DELAY_MS)
    }

    private fun completeSend(messageId: Int, ok: Boolean) {
        pendingSends.remove(messageId)?.invoke(ok)
    }

    // =========================================================================
    // Lifecycle
    // =========================================================================

    /** Ends discovery and messaging. Nothing answers, and nothing comes back
     *  when Wi-Fi Aware next becomes available. */
    fun stop() {
        serviceName = null
        userId = null
        val sessions = listOf(publishSession, subscribeSession, wifiAwareSession)
        dropSessions()
        sessions.forEach { session -> safely { session?.close() } }
        log("Stopped")
    }

    fun dispose() {
        methodChannel = null // the engine is detached: late callbacks report nothing
        pendingSends.clear() // and nobody waits for an answer
        stop()
        availabilityReceiver?.let { safely { context.unregisterReceiver(it) } }
        availabilityReceiver = null
    }
}
