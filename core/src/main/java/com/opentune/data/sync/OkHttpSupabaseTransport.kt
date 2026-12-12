package com.opentune.data.sync

import com.opentune.data.Http
import java.io.IOException
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Call
import okhttp3.Callback
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener

/**
 * OkHttp-backed [SupabaseTransport] shared by `:core` (Android) and `:desktop`.
 */
object OkHttpSupabaseTransport : SupabaseTransport {
    private val jsonMediaType = "application/json; charset=utf-8".toMediaType()

    override suspend fun request(
        method: String,
        url: String,
        headers: Map<String, String>,
        body: String?,
    ): SupabaseTransport.HttpResponse = suspendCancellableCoroutine { cont ->
        val reqBody = when {
            body != null -> body.toRequestBody(jsonMediaType)
            method.equals("POST", ignoreCase = true) ||
                method.equals("PUT", ignoreCase = true) ||
                method.equals("PATCH", ignoreCase = true) -> "".toRequestBody(jsonMediaType)
            else -> null
        }
        val builder = Request.Builder().url(url).method(method.uppercase(), reqBody)
        headers.forEach { (k, v) -> builder.header(k, v) }
        val call = Http.client.newCall(builder.build())
        cont.invokeOnCancellation { call.cancel() }
        call.enqueue(object : Callback {
            override fun onFailure(call: Call, e: IOException) {
                if (cont.isActive) cont.resumeWithException(e)
            }

            override fun onResponse(call: Call, response: Response) {
                response.use { res ->
                    val text = runCatching { res.body?.string().orEmpty() }.getOrDefault("")
                    if (cont.isActive) cont.resume(SupabaseTransport.HttpResponse(res.code, text))
                }
            }
        })
    }

    override fun connectWebSocket(
        url: String,
        headers: Map<String, String>,
        listener: SupabaseTransport.WebSocketListener,
    ): SupabaseTransport.WebSocketConnection {
        val builder = Request.Builder().url(url)
        headers.forEach { (k, v) -> builder.header(k, v) }
        lateinit var wrapper: SupabaseTransport.WebSocketConnection
        val ws = Http.client.newWebSocket(builder.build(), object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                listener.onOpen(wrapper)
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                listener.onMessage(text)
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                listener.onClosed(code, reason)
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                listener.onFailure(t)
            }
        })
        wrapper = object : SupabaseTransport.WebSocketConnection {
            override fun send(text: String): Boolean = ws.send(text)
            override fun close(code: Int, reason: String) {
                ws.close(code, reason)
            }
        }
        return wrapper
    }
}
