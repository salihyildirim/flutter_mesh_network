package com.fluttermeshnetwork.flutter_mesh_network

import android.app.Activity
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.wifi.aware.*
import android.net.wifi.rtt.RangingRequest
import android.net.wifi.rtt.RangingResult
import android.net.wifi.rtt.RangingResultCallback
import android.net.wifi.rtt.WifiRttManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.nio.charset.StandardCharsets

/**
 * Handles Wi-Fi Aware (NAN) publish, subscribe, messaging, and RTT ranging.
 *
 * Channel: `flutter_mesh_network/nearby`
 *
 * Service info format: "MSH2|userId" (names and positions travel inside
 * sealable mesh messages, never in clear-text discovery data).
 */
class WifiAwareHandler(private val context: Context) {

    companion object {
        private const val TAG = "MshNearby"
        private const val MAX_NAN_MESSAGE_SIZE = 255
        private const val CHUNK_HEADER_OVERHEAD = 40
        private const val CHUNK_SEND_DELAY_MS = 50L
        private const val SERVICE_INFO_PREFIX = "MSH2"
        private const val SEND_TIMEOUT_MS = 10_000L
        private const val MAX_CHUNK_ENTRIES = 32
        private const val MAX_TOTAL_PARTS = 512
        private const val MAX_ASSEMBLED_CHARS = 131_072
        private const val MAX_PENDING = 50
        private const val PEER_TIMEOUT_MS = 5 * 60_000L
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var methodChannel: MethodChannel? = null
    private var activity: Activity? = null

    // Wi-Fi Aware state
    private var wifiAwareManager: WifiAwareManager? = null
    private var wifiAwareSession: WifiAwareSession? = null
    private var publishSession: PublishDiscoverySession? = null
    private var subscribeSession: SubscribeDiscoverySession? = null

    // Peer tracking: peerId -> PeerHandle
    private val peerHandles = mutableMapOf<String, PeerHandle>()
    // Reverse mapping: PeerHandle hashCode -> peerId
    private val peerIdByHandle = mutableMapOf<Int, String>()
    // Peer info cache
    private val peerInfo = mutableMapOf<String, MutableMap<String, Any>>()

    // Cached publish config (for re-attach after availability restore)
    private var cachedServiceName: String? = null
    private var cachedUserId: String? = null

    // Message chunking: key -> accumulated data
    private val incomingChunks = mutableMapOf<String, StringBuilder>()

    // Messages queued while no session is available (bounded)
    private val pendingMessages = mutableListOf<Pair<String, ByteArray>>()

    // The discovery session that produced each PeerHandle: a handle is only
    // valid in that session.
    private val peerSessions = mutableMapOf<String, DiscoverySession>()

    // Outstanding sends by NAN message id, completed from the session callbacks.
    private val pendingSends = mutableMapOf<Int, (Boolean) -> Unit>()

    /** Framework callbacks run on the main looper: an exception there (e.g. a
     *  SecurityException without NEARBY_WIFI_DEVICES) must not kill the app. */
    private inline fun safely(block: () -> Unit): Boolean =
        try {
            block()
            true
        } catch (e: Exception) {
            log("Wi-Fi Aware call failed: ${e.javaClass.simpleName}")
            false
        }

    // Availability receiver
    private var availabilityReceiver: BroadcastReceiver? = null
    private var isReceiverRegistered = false

    init {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            wifiAwareManager =
                context.getSystemService(Context.WIFI_AWARE_SERVICE) as? WifiAwareManager
        }
        registerAvailabilityReceiver()
    }

    fun setMethodChannel(channel: MethodChannel) {
        methodChannel = channel
    }

    fun setActivity(act: Activity?) {
        activity = act
    }

    /** Set from Dart (MeshConfig.enableLogging). Logs never carry payloads or names. */
    var logging = false

    private fun log(message: String) {
        if (logging) Log.d(TAG, message)
    }

    // =========================================================================
    // MethodCall dispatch
    // =========================================================================

    fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isAvailable" -> {
                logging = call.argument<Boolean>("logging") == true
                result.success(isWifiAwareAvailable())
            }

            "publish" -> {
                val serviceName = call.argument<String>("serviceName") ?: "_mshmesh._tcp"
                val userId = call.argument<String>("userId") ?: ""
                startPublish(serviceName, userId, result)
            }

            "subscribe" -> {
                val serviceName = call.argument<String>("serviceName") ?: "_mshmesh._tcp"
                startSubscribe(serviceName, result)
            }

            "sendMessage" -> {
                val peerId = call.argument<String>("peerId") ?: ""
                val data = call.argument<String>("data") ?: ""
                sendMessageToPeer(peerId, data, result)
            }

            "measureDistance" -> {
                val peerId = call.argument<String>("peerId") ?: ""
                measureDistance(peerId, result)
            }

            "stopPublish" -> {
                publishSession?.close()
                publishSession = null
                log("Publish stopped")
                result.success(true)
            }

            "stopSubscribe" -> {
                subscribeSession?.close()
                subscribeSession = null
                log("Subscribe stopped")
                result.success(true)
            }

            "updateLocation" -> result.success(true) // positions travel inside messages

            "getPeers" -> {
                prunePeers()
                result.success(peerInfo.keys.map { mapOf("id" to it) })
            }

            else -> result.notImplemented()
        }
    }

    // =========================================================================
    // Availability
    // =========================================================================

    private fun isWifiAwareAvailable(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return false
        val manager = wifiAwareManager ?: return false
        return context.packageManager.hasSystemFeature("android.hardware.wifi.aware")
                && manager.isAvailable
    }

    private fun registerAvailabilityReceiver() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        if (wifiAwareManager == null) return

        availabilityReceiver = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context, intent: Intent) {
                if (intent.action != WifiAwareManager.ACTION_WIFI_AWARE_STATE_CHANGED) return

                val available = wifiAwareManager?.isAvailable == true
                log("Wi-Fi Aware availability changed: $available")

                mainHandler.post {
                    methodChannel?.invokeMethod("onAvailabilityChanged", available)
                }

                if (available && wifiAwareSession == null && cachedServiceName != null) {
                    log("Re-attaching after availability restore")
                    reattachSession()
                }

                if (!available) {
                    wifiAwareSession = null
                    publishSession = null
                    subscribeSession = null
                    peerHandles.clear()
                    peerIdByHandle.clear()
                }
            }
        }

        val filter = IntentFilter(WifiAwareManager.ACTION_WIFI_AWARE_STATE_CHANGED)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context.registerReceiver(availabilityReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            context.registerReceiver(availabilityReceiver, filter)
        }
        isReceiverRegistered = true
    }

    // =========================================================================
    // Session management
    // =========================================================================

    private fun attachAndRun(onAttached: (WifiAwareSession) -> Unit, onFailed: () -> Unit) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            onFailed()
            return
        }

        wifiAwareSession?.let {
            onAttached(it)
            return
        }

        wifiAwareManager?.attach(object : AttachCallback() {
            override fun onAttached(session: WifiAwareSession) {
                log("Wi-Fi Aware session attached")
                wifiAwareSession = session
                onAttached(session)
            }

            override fun onAttachFailed() {
                log("Wi-Fi Aware attach failed")
                wifiAwareSession = null
                onFailed()
            }

            override fun onAwareSessionTerminated() {
                log("Wi-Fi Aware session terminated")
                wifiAwareSession = null
                publishSession = null
                subscribeSession = null
            }
        }, mainHandler)
    }

    private fun reattachSession() {
        val serviceName = cachedServiceName ?: return
        val userId = cachedUserId ?: return

        attachAndRun(
            onAttached = { session ->
                safely { doPublish(session, serviceName, userId) }
                safely { doSubscribe(session, serviceName) }
            },
            onFailed = { log("Re-attach failed") }
        )
    }

    // =========================================================================
    // Publish
    // =========================================================================

    private fun startPublish(serviceName: String, userId: String, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            result.success(false)
            return
        }

        cachedServiceName = serviceName
        cachedUserId = userId

        attachAndRun(
            onAttached = { session -> result.success(safely { doPublish(session, serviceName, userId) }) },
            onFailed = { result.success(false) }
        )
    }

    private fun doPublish(session: WifiAwareSession, serviceName: String, userId: String) {
        val serviceInfo = buildServiceInfo(userId)

        val config = PublishConfig.Builder()
            .setServiceName(serviceName)
            .setPublishType(PublishConfig.PUBLISH_TYPE_UNSOLICITED)
            .setServiceSpecificInfo(serviceInfo)
            .setTerminateNotificationEnabled(true)
            .build()

        session.publish(config, object : DiscoverySessionCallback() {
            override fun onPublishStarted(session: PublishDiscoverySession) {
                log("Publish started: $serviceName")
                publishSession = session
                processPendingMessages()
            }

            override fun onMessageReceived(peerHandle: PeerHandle, message: ByteArray) {
                handleIncomingMessage(peerHandle, message, publishSession)
            }

            override fun onMessageSendSucceeded(msgId: Int) = completeSend(msgId, true)

            override fun onMessageSendFailed(msgId: Int) = completeSend(msgId, false)

            override fun onSessionTerminated() {
                log("Publish session terminated")
                publishSession = null
            }
        }, mainHandler)
    }

    private fun buildServiceInfo(userId: String): ByteArray {
        val bytes = "$SERVICE_INFO_PREFIX|$userId".toByteArray(StandardCharsets.UTF_8)
        return if (bytes.size > MAX_NAN_MESSAGE_SIZE) bytes.copyOf(MAX_NAN_MESSAGE_SIZE) else bytes
    }

    private fun updatePublishServiceInfo() {
        val userId = cachedUserId ?: return
        val session = publishSession ?: return

        val serviceInfo = buildServiceInfo(userId)
        val config = PublishConfig.Builder()
            .setServiceName(cachedServiceName ?: "_mshmesh._tcp")
            .setPublishType(PublishConfig.PUBLISH_TYPE_UNSOLICITED)
            .setServiceSpecificInfo(serviceInfo)
            .setTerminateNotificationEnabled(true)
            .build()

        try {
            session.updatePublish(config)
            log("Publish service info updated")
        } catch (e: Exception) {
            log("Failed to update publish: ${e.message}")
        }
    }

    // =========================================================================
    // Subscribe
    // =========================================================================

    private fun startSubscribe(serviceName: String, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            result.success(false)
            return
        }

        attachAndRun(
            onAttached = { session -> result.success(safely { doSubscribe(session, serviceName) }) },
            onFailed = { result.success(false) }
        )
    }

    private fun doSubscribe(session: WifiAwareSession, serviceName: String) {
        val config = SubscribeConfig.Builder()
            .setServiceName(serviceName)
            .setSubscribeType(SubscribeConfig.SUBSCRIBE_TYPE_PASSIVE)
            .setTerminateNotificationEnabled(true)
            .build()

        session.subscribe(config, object : DiscoverySessionCallback() {
            override fun onSubscribeStarted(session: SubscribeDiscoverySession) {
                log("Subscribe started: $serviceName")
                subscribeSession = session
            }

            override fun onServiceDiscovered(
                peerHandle: PeerHandle,
                serviceSpecificInfo: ByteArray?,
                matchFilter: MutableList<ByteArray>?
            ) {
                handlePeerDiscovered(peerHandle, serviceSpecificInfo)
            }

            override fun onServiceDiscoveredWithinRange(
                peerHandle: PeerHandle,
                serviceSpecificInfo: ByteArray?,
                matchFilter: MutableList<ByteArray>?,
                distanceMm: Int
            ) {
                handlePeerDiscovered(peerHandle, serviceSpecificInfo, distanceMm)
            }

            override fun onMessageReceived(peerHandle: PeerHandle, message: ByteArray) {
                handleIncomingMessage(peerHandle, message, subscribeSession)
            }

            override fun onMessageSendSucceeded(msgId: Int) = completeSend(msgId, true)

            override fun onMessageSendFailed(msgId: Int) = completeSend(msgId, false)

            override fun onSessionTerminated() {
                log("Subscribe session terminated")
                subscribeSession = null
            }
        }, mainHandler)
    }

    // =========================================================================
    // Peer discovery
    // =========================================================================

    private fun handlePeerDiscovered(
        peerHandle: PeerHandle,
        serviceSpecificInfo: ByteArray?,
        distanceMm: Int? = null
    ) {
        val info = serviceSpecificInfo?.toString(StandardCharsets.UTF_8) ?: ""
        val parts = info.split("|")

        if (parts.isEmpty() || parts[0] != SERVICE_INFO_PREFIX) {
            log("Ignoring non-mesh peer")
            return
        }

        val userId = parts.getOrNull(1)?.takeIf { it.isNotEmpty() } ?: return

        peerHandles[userId] = peerHandle
        peerIdByHandle[peerHandle.hashCode()] = userId
        peerInfo[userId] = mutableMapOf("lastSeen" to System.currentTimeMillis())
        subscribeSession?.let { peerSessions[userId] = it }

        val nodeData = mutableMapOf<String, Any>("id" to userId)
        if (distanceMm != null && distanceMm > 0) {
            nodeData["distanceMm"] = distanceMm
            nodeData["signalStrength"] = estimateRssiFromDistance(distanceMm)
        }

        log("Peer discovered (distance=${distanceMm}mm)")

        mainHandler.post {
            methodChannel?.invokeMethod("onPeerDiscovered", nodeData)
        }

        // Establish bidirectional communication
        sendPing(peerHandle)
    }

    private fun estimateRssiFromDistance(distanceMm: Int): Int {
        val meters = distanceMm / 1000.0
        return when {
            meters < 5   -> -30
            meters < 20  -> -50
            meters < 50  -> -60
            meters < 100 -> -70
            meters < 200 -> -80
            else         -> -90
        }
    }

    private fun sendPing(peerHandle: PeerHandle) {
        val pingData = "PING|${cachedUserId ?: ""}"
        val session = subscribeSession ?: publishSession ?: return

        try {
            session.sendMessage(
                peerHandle, 0, pingData.toByteArray(StandardCharsets.UTF_8)
            )
        } catch (e: Exception) {
            log("Failed to send ping: ${e.message}")
        }
    }

    // =========================================================================
    // Message handling
    // =========================================================================

    private fun handleIncomingMessage(
        peerHandle: PeerHandle,
        message: ByteArray,
        session: DiscoverySession?
    ) {
        val data = String(message, StandardCharsets.UTF_8)
        val peerId = peerIdByHandle[peerHandle.hashCode()]

        // Handle ping — register the peer from the publisher side
        if (data.startsWith("PING|")) {
            val userId = data.split("|").getOrElse(1) { "" }
            if (userId.isNotEmpty()) {
                peerHandles[userId] = peerHandle
                peerIdByHandle[peerHandle.hashCode()] = userId
                peerInfo[userId] = mutableMapOf("lastSeen" to System.currentTimeMillis())
                session?.let { peerSessions[userId] = it }
                log("Ping received")
            }
            return
        }

        // Chunked message
        if (data.startsWith("CHUNK|")) {
            handleChunkedMessage(peerId ?: peerHandle.hashCode().toString(), data)
            return
        }

        // Full (single-frame) message
        val payload = if (data.startsWith("FULL|")) data.removePrefix("FULL|") else data
        if (payload.length > MAX_ASSEMBLED_CHARS) return
        log("Message received (${payload.length} chars)")

        mainHandler.post {
            methodChannel?.invokeMethod("onMessageReceived", payload)
        }
    }

    private fun handleChunkedMessage(peerId: String, data: String) {
        val parts = data.split("|", limit = 5)
        if (parts.size < 5) return

        val msgId = parts[1]
        val partIndex = parts[2].toIntOrNull() ?: return
        val totalParts = parts[3].toIntOrNull() ?: return
        if (totalParts !in 1..MAX_TOTAL_PARTS || partIndex !in 0 until totalParts) return
        val chunkData = parts[4]
        val key = "$peerId:$msgId"

        if (partIndex == 0) {
            // Keyless peers can start assemblies at will: bound them.
            if (incomingChunks.size >= MAX_CHUNK_ENTRIES) incomingChunks.remove(incomingChunks.keys.first())
            incomingChunks[key] = StringBuilder()
        }
        val buffer = incomingChunks[key] ?: return
        if (buffer.length + chunkData.length > MAX_ASSEMBLED_CHARS) {
            incomingChunks.remove(key)
            return
        }
        buffer.append(chunkData)

        if (partIndex == totalParts - 1) {
            val fullMessage = incomingChunks.remove(key)?.toString() ?: return
            log("Message assembled (${fullMessage.length} chars)")
            mainHandler.post {
                methodChannel?.invokeMethod("onMessageReceived", fullMessage)
            }
        }
    }
    // =========================================================================
    // Send message
    // =========================================================================

    private fun sendMessageToPeer(peerId: String, data: String, result: MethodChannel.Result) {
        val peerHandle = peerHandles[peerId]
        val session = peerSessions[peerId] ?: publishSession ?: subscribeSession
        if (peerHandle == null || session == null) {
            log("Peer or session not ready — queuing message")
            queuePending(peerId, data)
            result.success(false)
            return
        }
        val ids = try {
            sendViaSession(session, peerHandle, data)
        } catch (e: Exception) {
            log("Send failed: ${e.javaClass.simpleName}")
            result.success(false)
            return
        }
        awaitSends(ids, result)
    }

    /** Answers true only once every NAN message of this send was acknowledged. */
    private fun awaitSends(ids: List<Int>, result: MethodChannel.Result) {
        var remaining = ids.size
        var done = false
        fun finish(ok: Boolean) {
            if (done) return
            done = true
            ids.forEach { pendingSends.remove(it) }
            result.success(ok)
        }
        if (ids.isEmpty()) {
            finish(false)
            return
        }
        for (id in ids) {
            pendingSends[id] = { ok -> if (!ok) finish(false) else if (--remaining == 0) finish(true) }
        }
        mainHandler.postDelayed({ finish(false) }, SEND_TIMEOUT_MS)
    }

    private fun completeSend(msgId: Int, ok: Boolean) {
        pendingSends.remove(msgId)?.invoke(ok)
    }

    private fun queuePending(peerId: String, data: String) {
        if (pendingMessages.size >= MAX_PENDING) pendingMessages.removeAt(0)
        pendingMessages.add(peerId to data.toByteArray(StandardCharsets.UTF_8))
    }

    /** Sends [data] as one NAN message or as chunks; returns the message ids used. */
    private fun sendViaSession(session: DiscoverySession, peerHandle: PeerHandle, data: String): List<Int> {
        val dataBytes = data.toByteArray(StandardCharsets.UTF_8)
        if (dataBytes.size <= MAX_NAN_MESSAGE_SIZE - 5) {
            val id = msgIdTick()
            session.sendMessage(peerHandle, id, "FULL|$data".toByteArray(StandardCharsets.UTF_8))
            return listOf(id)
        }
        val msgId = (System.currentTimeMillis() % 10000).toString()
        val chunks = data.chunked(MAX_NAN_MESSAGE_SIZE - CHUNK_HEADER_OVERHEAD)
        if (chunks.size > MAX_TOTAL_PARTS) throw IllegalArgumentException("message too large")
        val ids = List(chunks.size) { msgIdTick() }
        chunks.forEachIndexed { index, chunk ->
            mainHandler.postDelayed({
                try {
                    session.sendMessage(
                        peerHandle, ids[index],
                        "CHUNK|$msgId|$index|${chunks.size}|$chunk".toByteArray(StandardCharsets.UTF_8)
                    )
                } catch (e: Exception) {
                    completeSend(ids[index], false)
                }
            }, index * CHUNK_SEND_DELAY_MS)
        }
        return ids
    }

    private fun processPendingMessages() {
        if (pendingMessages.isEmpty()) return
        val snapshot = pendingMessages.toList()
        pendingMessages.clear()
        for ((peerId, data) in snapshot) {
            val peerHandle = peerHandles[peerId] ?: continue
            val session = peerSessions[peerId] ?: publishSession ?: subscribeSession ?: continue
            safely { sendViaSession(session, peerHandle, String(data, StandardCharsets.UTF_8)) }
        }
    }

    /** Forgets peers not seen for [PEER_TIMEOUT_MS]: departed phones are not targets. */
    private fun prunePeers() {
        val cutoff = System.currentTimeMillis() - PEER_TIMEOUT_MS
        val stale = peerInfo.filterValues { ((it["lastSeen"] as? Long) ?: 0L) < cutoff }.keys.toList()
        for (id in stale) {
            peerInfo.remove(id)
            peerHandles.remove(id)?.let { h -> peerIdByHandle.remove(h.hashCode()) }
            peerSessions.remove(id)
        }
    }
    /** Simple incrementing message ID (wraps at 255). */
    private var msgIdCounter = 0
    private fun msgIdTick(): Int {
        msgIdCounter = (msgIdCounter + 1) and 0xFF
        return msgIdCounter
    }

    // =========================================================================
    // RTT Ranging
    // =========================================================================

    private fun measureDistance(peerId: String, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) {
            result.success(null)
            return
        }

        val peerHandle = peerHandles[peerId]
        if (peerHandle == null) {
            log("No PeerHandle — cannot measure distance")
            result.success(null)
            return
        }

        val rttManager =
            context.getSystemService(Context.WIFI_RTT_RANGING_SERVICE) as? WifiRttManager
        if (rttManager == null || !rttManager.isAvailable) {
            log("Wi-Fi RTT not available")
            result.success(null)
            return
        }

        try {
            val request = RangingRequest.Builder()
                .addWifiAwarePeer(peerHandle)
                .build()

            val executor = activity?.mainExecutor ?: context.mainExecutor
            rttManager.startRanging(request, executor, object : RangingResultCallback() {
                override fun onRangingResults(results: MutableList<RangingResult>) {
                    val r = results.firstOrNull()
                    if (r != null && r.status == RangingResult.STATUS_SUCCESS) {
                        log("RTT distance: ${r.distanceMm}mm")
                        result.success(r.distanceMm)
                    } else {
                        log("Ranging returned no success result")
                        result.success(null)
                    }
                }

                override fun onRangingFailure(code: Int) {
                    log("Ranging failure, code=$code")
                    result.success(null)
                }
            })
        } catch (e: SecurityException) {
            log("RTT permission denied: ${e.message}")
            result.success(null)
        } catch (e: Exception) {
            log("RTT error: ${e.message}")
            result.success(null)
        }
    }

    // =========================================================================
    // Lifecycle
    // =========================================================================

    fun dispose() {
        methodChannel = null // the engine is detached: late callbacks report nothing
        publishSession?.close()
        subscribeSession?.close()
        wifiAwareSession?.close()
        publishSession = null
        subscribeSession = null
        wifiAwareSession = null

        peerHandles.clear()
        peerIdByHandle.clear()
        peerInfo.clear()
        peerSessions.clear()
        pendingSends.clear()
        incomingChunks.clear()
        pendingMessages.clear()

        if (isReceiverRegistered) {
            try {
                context.unregisterReceiver(availabilityReceiver)
            } catch (_: Exception) {}
            isReceiverRegistered = false
        }
    }
}
