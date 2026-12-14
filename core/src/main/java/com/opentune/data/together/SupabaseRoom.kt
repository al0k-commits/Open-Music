package com.opentune.data.together

import com.opentune.data.DebugLog as Log
import com.opentune.data.sync.OkHttpSupabaseTransport
import com.opentune.data.sync.SupabaseConfig
import com.opentune.data.sync.SupabaseTransport
import java.net.URLEncoder
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put

private const val TAG = "TogetherRoom"
private const val HEARTBEAT_MS = 25_000L

/**
 * A room's events over Supabase Realtime Broadcast. The public Nostr relays
 * carry rooms for the web player and older installs; this carries the same
 * events between phones without relying on any third-party relay, using the
 * project the app already has for cloud sync.
 *
 * The channel is `realtime:together:<tag>`, the same tag the relays index the
 * room by, so the room code alone names it. Every message is still sealed by
 * the room itself; Realtime only moves the bytes.
 */
internal class SupabaseRoom(
    private val config: SupabaseConfig,
    code: RoomCode,
    private val transport: SupabaseTransport = OkHttpSupabaseTransport,
    parent: CoroutineScope,
) : RoomTransport {
    private val json = Json { ignoreUnknownKeys = true }
    private val topic = "realtime:together:${code.tag}"
    private val wsUrl = "${config.normalizedUrl.replaceFirst("https://", "wss://").replaceFirst("http://", "ws://")}" +
        "/realtime/v1/websocket?apikey=${URLEncoder.encode(config.anonKey, "UTF-8")}&vsn=1.0.0"
    private val presence = code.tag + "-" + java.util.UUID.randomUUID().toString().take(8)
    private val ref = AtomicInteger(1)
    private val job = SupervisorJob(parent.coroutineContext[Job])
    private val scope = CoroutineScope(parent.coroutineContext + job + Dispatchers.IO)
    private val wakeups = MutableSharedFlow<Unit>(extraBufferCapacity = 1)
    private val seen = object : LinkedHashMap<String, Unit>(256, .75f, false) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Unit>?) = size > 2000
    }

    private val _events = MutableSharedFlow<NostrEvent>(extraBufferCapacity = 256)
    override val events: SharedFlow<NostrEvent> = _events.asSharedFlow()

    private val _connected = MutableStateFlow(0)
    override val connected: StateFlow<Int> = _connected.asStateFlow()

    @Volatile private var socket: SupabaseTransport.WebSocketConnection? = null
    @Volatile private var heartbeat: Job? = null
    @Volatile private var closed = false

    override fun start() {
        scope.launch { keepConnected() }
    }

    private suspend fun keepConnected() {
        var backoff = 1_000L
        while (!closed) {
            val gone = CompletableDeferred<Unit>()
            val connection = transport.connectWebSocket(
                url = wsUrl,
                headers = mapOf("apikey" to config.anonKey),
                listener = object : SupabaseTransport.WebSocketListener {
                    override fun onOpen(connection: SupabaseTransport.WebSocketConnection) {
                        socket = connection
                        connection.send(joinFrame())
                        connection.send(trackFrame())
                        _connected.value = 1
                        heartbeat?.cancel()
                        heartbeat = scope.launch {
                            while (isActive) {
                                delay(HEARTBEAT_MS)
                                if (!connection.send(heartbeatFrame())) break
                            }
                        }
                        backoff = 1_000L
                    }

                    override fun onMessage(text: String) = handle(text)

                    override fun onClosed(code: Int, reason: String) {
                        done(gone)
                    }

                    override fun onFailure(error: Throwable) {
                        Log.w(TAG, "realtime: ${error.message}")
                        done(gone)
                    }
                },
            )
            gone.await()
            heartbeat?.cancel()
            heartbeat = null
            socket = null
            _connected.value = 0
            if (closed) break
            val woken = withTimeoutOrNull(backoff) { wakeups.first() } != null
            backoff = if (woken) 1_000L else (backoff * 2).coerceAtMost(30_000L)
        }
    }

    private fun done(gone: CompletableDeferred<Unit>) {
        if (!gone.isCompleted) gone.complete(Unit)
    }

    private fun joinFrame() = buildJsonObject {
        put("topic", topic)
        put("event", "phx_join")
        put("payload", buildJsonObject {
            put("config", buildJsonObject {
                put("broadcast", buildJsonObject {
                    put("ack", false)
                    put("self", false)
                })
                put("presence", buildJsonObject { put("key", presence) })
            })
        })
        put("ref", ref.getAndIncrement().toString())
    }.toString()

    private fun trackFrame() = buildJsonObject {
        put("topic", topic)
        put("event", "presence")
        put("payload", buildJsonObject {
            put("event", "track")
            put("payload", buildJsonObject { put("at", System.currentTimeMillis()) })
        })
        put("ref", ref.getAndIncrement().toString())
    }.toString()

    private fun heartbeatFrame() = buildJsonObject {
        put("topic", "phoenix")
        put("event", "heartbeat")
        put("payload", buildJsonObject {})
        put("ref", ref.getAndIncrement().toString())
    }.toString()

    /** Sends [event] on the room's channel; false when the channel isn't open. */
    override fun publish(event: NostrEvent): Boolean {
        val connection = socket ?: return false
        synchronized(seen) { seen[event.id] = Unit }
        val frame = buildJsonObject {
            put("topic", topic)
            put("event", "broadcast")
            put("payload", buildJsonObject {
                put("type", "broadcast")
                put("event", BROADCAST)
                put("payload", event.toJson())
            })
            put("ref", ref.getAndIncrement().toString())
        }.toString()
        return connection.send(frame)
    }

    private fun handle(text: String) {
        val root = runCatching { json.parseToJsonElement(text).jsonObject }.getOrNull() ?: return
        when (root["event"]?.jsonPrimitive?.contentOrNull) {
            "broadcast" -> {
                val payload = root["payload"] as? JsonObject ?: return
                if ((payload["event"] as? JsonPrimitive)?.contentOrNull != BROADCAST) return
                val body = payload["payload"] as? JsonObject ?: return
                val event = NostrEvent.parse(body) ?: return
                val fresh = synchronized(seen) { seen.put(event.id, Unit) == null }
                if (fresh) _events.tryEmit(event)
            }
            "phx_reply" -> {
                val payload = root["payload"] as? JsonObject ?: return
                if ((payload["status"] as? JsonPrimitive)?.contentOrNull != "ok") {
                    Log.w(TAG, "realtime refused: ${payload["response"]}")
                }
            }
        }
    }

    override fun wake() {
        wakeups.tryEmit(Unit)
    }

    override fun close() {
        closed = true
        heartbeat?.cancel()
        runCatching { socket?.close(1000, "bye") }
        socket = null
        _connected.value = 0
        job.cancel()
        scope.cancel()
    }

    companion object {
        private const val BROADCAST = "together"

        /** A Realtime room for [code], if this install has a Supabase project configured. */
        fun forRoom(code: RoomCode, config: SupabaseConfig?, parent: CoroutineScope): SupabaseRoom? =
            if (config == null) null else SupabaseRoom(config, code, OkHttpSupabaseTransport, parent)
    }
}

/**
 * Carries a room's events on more than one transport at once: the Nostr
 * relays, for the web player and older installs, and Supabase Realtime. An
 * event that arrives on both is handed on once.
 */
internal class RoomFanout(private val parts: List<RoomTransport>) : RoomTransport {
    private val _events = MutableSharedFlow<NostrEvent>(extraBufferCapacity = 256)
    override val events: SharedFlow<NostrEvent> = _events.asSharedFlow()

    private val _connected = MutableStateFlow(0)
    override val connected: StateFlow<Int> = _connected.asStateFlow()

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val seen = object : LinkedHashMap<String, Unit>(256, .75f, false) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Unit>?) = size > 2000
    }

    override fun start() {
        parts.forEach { it.start() }
        parts.forEach { part ->
            scope.launch {
                part.events.collect { event ->
                    val fresh = synchronized(seen) { seen.put(event.id, Unit) == null }
                    if (fresh) _events.tryEmit(event)
                }
            }
        }
        scope.launch {
            kotlinx.coroutines.flow.combine(parts.map { it.connected }) { counts -> counts.sum() }
                .collect { _connected.value = it }
        }
    }

    override fun publish(event: NostrEvent): Boolean {
        synchronized(seen) { seen[event.id] = Unit }
        return parts.map { it.publish(event) }.any { it }
    }

    override fun wake() = parts.forEach { it.wake() }

    override fun close() {
        parts.forEach { it.close() }
        scope.cancel()
        _connected.value = 0
    }
}
