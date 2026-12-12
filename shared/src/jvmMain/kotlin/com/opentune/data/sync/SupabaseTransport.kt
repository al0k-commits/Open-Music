package com.opentune.data.sync

/**
 * Platform-agnostic HTTP + WebSocket transport for Supabase.
 * Backed by OkHttp in `:core` (Android) and `:desktop` (Windows/macOS/Linux),
 * avoiding `java.net.http` which is unavailable on Android.
 */
interface SupabaseTransport {
    suspend fun request(
        method: String,
        url: String,
        headers: Map<String, String> = emptyMap(),
        body: String? = null,
    ): HttpResponse

    fun connectWebSocket(
        url: String,
        headers: Map<String, String> = emptyMap(),
        listener: WebSocketListener,
    ): WebSocketConnection

    data class HttpResponse(
        val code: Int,
        val body: String,
    ) {
        val isSuccessful: Boolean get() = code in 200..299
    }

    interface WebSocketConnection {
        fun send(text: String): Boolean
        fun close(code: Int = 1000, reason: String = "closing")
    }

    interface WebSocketListener {
        fun onOpen(connection: WebSocketConnection) {}
        fun onMessage(text: String) {}
        fun onClosed(code: Int, reason: String) {}
        fun onFailure(error: Throwable) {}
    }
}
