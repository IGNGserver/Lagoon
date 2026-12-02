package com.igng.opencode.lagoon.core

import java.io.Closeable
import kotlinx.coroutines.flow.Flow
import org.json.JSONObject

/**
 * A connected Codex app-server channel over SSH stdio. Calls return the JSON-RPC result object
 * (not the envelope). Server-initiated requests retain their original string or numeric id in
 * events. A carrier must never retry a call whose outcome is unknown.
 */
interface CodexTransport : Closeable {
  /** Version reported by this initialized server process, or null when unknown or closed. */
  val serverVersion: String? get() = null
  /** True after the channel has terminated; it must not be reused for new calls. */
  val isClosed: Boolean get() = false
  suspend fun call(method: String, params: JSONObject): JSONObject
  suspend fun respond(requestId: Any, result: JSONObject)
  /** Reject a server request. */
  suspend fun respondError(requestId: Any, code: Int, message: String): Unit =
    throw ApiException(501, "Codex server request errors are not supported by this transport")
  /** Subscribe to a thread's notifications without owning or stopping the remote thread. */
  suspend fun subscribe(threadId: String)
  suspend fun unsubscribe(threadId: String)
  /** Release the local lease and, for loaded threads, the App Server subscription. */
  suspend fun releaseThread(threadId: String, loaded: Boolean) = unsubscribe(threadId)
  /** JSON-RPC notifications and server requests, normalized to {method, params, id?}. */
  fun events(): Flow<JSONObject>
}
