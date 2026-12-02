package com.igng.opencode.lagoon.core

import java.nio.file.Files
import java.nio.file.Path
import java.io.IOException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.async
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class AgyApiTest {
  private class Fake : AgyTransport {
    private data class Packet(val frame: JSONObject?, val barrier: CompletableDeferred<Unit>? = null)
    private val frames = Channel<Packet>(64)
    val calls = mutableListOf<String>()
    val paramsByMethod = mutableListOf<Pair<String, JSONObject>>()
    val prompts = mutableListOf<JSONObject>()
    val replies = mutableListOf<Pair<Any, JSONObject>>()
    val firstReply = CompletableDeferred<Pair<Any, JSONObject>>()
    val completions = mutableListOf<CompletableDeferred<JSONObject>>()
    var listed = JSONArray().put(JSONObject().put("sessionId", "one").put("cwd", "/repo").put("title", "Title"))
    var lookupComplete: Boolean? = null
    var listedByCursor = emptyMap<String, JSONArray>()
    var nextCursor: String? = null
    var workspaceSupplement = emptyMap<String, List<String>>()
    var supplementCalls = 0
    var verifyPath: (String) -> String = { it }
    var configFor: (String) -> JSONArray? = { null }
    var loadCount = 0
    override var initialization: JSONObject? = JSONObject().put("agentCapabilities", JSONObject()
      .put("loadSession", true).put("sessionCapabilities", JSONObject().put("list", JSONObject()))
      .put("promptCapabilities", JSONObject().put("image", true)))
    var listFailure: ApiException? = null
    override suspend fun call(method: String, params: JSONObject): JSONObject {
      calls += method
      paramsByMethod += method to JSONObject(params.toString())
      return when (method) {
        "session/list" -> listFailure?.let { throw it } ?: JSONObject().put("sessions", listedByCursor[params.optString("cursor")] ?: listed).also { value ->
          if (!params.has("cursor")) nextCursor?.let { value.put("nextCursor", it) }
          lookupComplete?.let { value.put("_lagoonWorkspaceLookupComplete", it) }
        }
        "session/load" -> {
          loadCount++
          val id = params.getString("sessionId")
          emitUpdate(id, "user_message_chunk", "old question")
          emitUpdate(id, "agent_message_chunk", "old answer")
          JSONObject().also { result -> configFor(params.getString("sessionId"))?.let { result.put("configOptions", it) } }
        }
        "session/new" -> JSONObject().put("sessionId", "new")
        else -> JSONObject()
      }
    }
    override suspend fun beginPrompt(params: JSONObject): Deferred<JSONObject> {
      prompts += JSONObject(params.toString())
      return CompletableDeferred<JSONObject>().also { completions += it }
    }
    override suspend fun notify(method: String, params: JSONObject) { calls += method }
    override suspend fun respond(requestId: Any, result: JSONObject) {
      val reply = requestId to result
      replies += reply
      firstReply.complete(reply)
    }
    override suspend fun respondError(requestId: Any, code: Int, message: String) = Unit
    override suspend fun subscribe(sessionId: String) = Unit
    override suspend fun unsubscribe(sessionId: String) = Unit
    override suspend fun verifyDirectory(path: String): String = verifyPath(path)
    override suspend fun enrichWorkspaceCatalog(response: JSONObject): JSONObject {
      supplementCalls++
      response.getJSONArray("sessions").objects().forEach { row ->
        workspaceSupplement[row.str("sessionId")]?.let { row.put("_lagoonWorkspaces", JSONArray(it)) }
      }
      lookupComplete?.let { response.put("_lagoonWorkspaceLookupComplete", it) }
      return response
    }
    override suspend fun syncEvents() { val done = CompletableDeferred<Unit>(); frames.send(Packet(null, done)); done.await() }
    override fun events(): Flow<JSONObject> = flow {
      for (packet in frames) if (packet.frame != null) emit(packet.frame) else packet.barrier?.complete(Unit)
    }
    suspend fun emit(frame: JSONObject) { frames.send(Packet(frame)); syncEvents() }
    suspend fun emitUpdate(id: String, type: String, text: String) {
      frames.send(Packet(JSONObject().put("method", "session/update").put("params", JSONObject().put("sessionId", id)
        .put("update", JSONObject().put("sessionUpdate", type).put("content", JSONObject().put("type", "text").put("text", text))))))
    }
    override fun close() { frames.close() }
  }
  @Test fun providerIdentityDrivesProjectIdsAndUnsupportedMessages() = runBlocking {
    val openCode = AgyApi(Fake(), "opencode", "OpenCode ACP", "opencode")
    val session = openCode.rootSessionsPage().items.single()
    assertEquals("opencode:cwd:/repo", session.projectId)
    val projects = openCode.projects()
    assertEquals(listOf("opencode:cwd:/repo"), projects.map { it.id })
    val failure = runCatching { openCode.renameSession(session, "renamed") }.exceptionOrNull()
    assertTrue("Expected an unsupported failure: $failure", failure is ApiException)
    assertTrue(failure!!.message.orEmpty().contains("OpenCode ACP"))

    val antigravity = AgyApi(Fake())
    assertEquals("agy:cwd:/repo", antigravity.rootSessionsPage().items.single().projectId)
  }

  @Test fun replayIsOrderedAndLiveTurnsDoNotReloadTheRunningSession() = runBlocking {
    val transport = Fake(); val api = AgyApi(transport)
    val session = api.rootSessionsPage().items.single()
    val history = api.messagesPage(session.id).items
    assertEquals(listOf("old question", "old answer"), history.map { it.parts.single().text })
    withTimeout(1000) { api.send(session, "new question", id = "local-1") }
    assertTrue(runCatching { api.activeSessions() }.isFailure)
    transport.emitUpdate(session.id, "user_message_chunk", "new question")
    transport.emitUpdate(session.id, "agent_message_chunk", "new answer")
    transport.syncEvents()
    assertEquals(1, transport.loadCount)
    assertEquals("new answer", api.messagesPage(session.id).items.last().parts.single().text)
    assertEquals(1, api.messagesPage(session.id).items.count { it.role == "user" && it.parts.any { part -> part.text == "new question" } })
    val completed = async(start = CoroutineStart.UNDISPATCHED) { withTimeout(3000) { api.events().first { it.type == "session.execution.succeeded" } } }
    transport.completions.single().complete(JSONObject().put("stopReason", "end_turn"))
    completed.await()
    api.close()
  }

  @Test fun disconnectAfterPromptWriteKeepsTheTaskUncertainAndDoesNotReplay() = runBlocking {
    val transport = Fake(); val api = AgyApi(transport)
    try {
      val session = api.rootSessionsPage().items.single()
      val disconnected = async(start = CoroutineStart.UNDISPATCHED) {
        var task: TaskState? = null
        withTimeout(3_000) {
          api.events().first { event ->
            task = TaskReducer.event(session.id, event.type, event.properties, task, event.created) ?: task
            event.type == "server.connection"
          }
        }
        task
      }
      api.send(session, "keep my input", id = "unverified")
      transport.completions.single().completeExceptionally(IOException("fixture disconnected"))
      val task = requireNotNull(disconnected.await())
      assertTrue(task.active)
      assertTrue(task.uncertain)
      assertEquals(1, transport.prompts.size)
      assertEquals("keep my input", api.messagesPage(session.id).items.last().parts.single().text)
    } finally { api.close() }
  }
  private fun option(id: String, name: String, kind: String) = JSONObject()
    .put("optionId", id).put("name", name).put("kind", kind)

  private fun permission(id: Int, sessionId: String, vararg options: JSONObject) =
    JSONObject().put("id", id).put("method", "session/request_permission").put("params", JSONObject()
      .put("sessionId", sessionId).put("toolCall", JSONObject().put("toolCallId", "t").put("title", "run"))
      .put("options", JSONArray(options.toList())))

  @Test fun permissionUsesActualNamesAndIdsEvenWhenKindsRepeat() = runBlocking {
    val transport = Fake(); val api = AgyApi(transport)
    val session = api.rootSessionsPage().items.single(); api.messagesPage(session.id)
    api.send(session, "go", id = "local-1")
    val asked = async(start = CoroutineStart.UNDISPATCHED) { withTimeout(3000) { api.events().first { it.type == "permission.asked" } } }
    transport.emit(permission(7, session.id, option("restricted", "Allow only this file", "allow_once"),
      option("whole", "Allow all files in this command", "allow_once")))
    val permission = api.sessionPermissions(session).single()
    assertTrue(permission.manualOnly)
    assertEquals(listOf("Allow only this file", "Allow all files in this command"), permission.options!!.map { it.name })
    assertEquals(permission, asked.await().properties.toPermission("/repo"))
    assertTrue(runCatching { api.replyPermission(permission, "once") }.isFailure)
    api.replyPermission(permission, "restricted")
    assertEquals(7, transport.replies.single().first)
    assertEquals("restricted", transport.replies.single().second.getJSONObject("outcome").getString("optionId"))
    assertTrue(api.sessionPermissions(session).isEmpty())
    assertTrue(runCatching { api.replyPermission(permission, "whole") }.isFailure)
    assertEquals(1, transport.replies.size)
    api.close()
  }

  @Test fun persistentRejectionIsSelectableAndCancelledWireIdCannotSettleReusedRequest() = runBlocking {
    val transport = Fake(); val api = AgyApi(transport)
    try {
      val session = api.rootSessionsPage().items.single()
      transport.emit(permission(7, session.id, option("stop", "Never allow workspace writes", "reject_always")))
      val old = api.sessionPermissions(session).single()
      assertEquals("reject_always", old.options!!.single().kind)
      val settled = async(start = CoroutineStart.UNDISPATCHED) {
        withTimeout(3000) { api.events().first { it.type == "permission.replied" } }
      }
      transport.emit(JSONObject().put("method", "$/cancel_request").put("params", JSONObject().put("requestId", 7)))
      assertEquals(old.id, settled.await().properties.getString("requestID"))
      assertEquals("cancelled", withTimeout(3000) { transport.firstReply.await() }.second.getJSONObject("outcome").getString("outcome"))
      assertTrue(api.sessionPermissions(session).isEmpty())
      transport.emit(permission(7, session.id, option("stop", "Never allow workspace writes", "reject_always")))
      val current = api.sessionPermissions(session).single()
      assertNotEquals(old.id, current.id)
      assertTrue(runCatching { api.replyPermission(old, "stop") }.isFailure)
      api.replyPermission(current, "stop")
      assertEquals("stop", transport.replies.last().second.getJSONObject("outcome").getString("optionId"))
    } finally { api.close() }
  }

  @Test fun handshakeWithoutListLoadOrImageStillAllowsNewTextSessions() = runBlocking {
    val transport = Fake().apply { initialization = JSONObject() }
    val api = AgyApi(transport)
    try {
      assertTrue(api.health().contains("未提供历史列表"))
      assertFalse(api.discoverCapabilities().imageInput)
      assertTrue(api.rootSessionsPage().items.isEmpty())
      val old = Session("historical", "/repo", "Saved", 0)
      val historyError = runCatching { api.messageRecords(old) }.exceptionOrNull() as ApiException
      assertEquals(501, historyError.status)
      val created = api.createSession("/repo", "New")
      val blockedImage = runCatching {
        api.send(created, "", inline = listOf(InlineFile("image.png", "image/png", "data:image/png;base64,AAAA")), id = "image")
      }.exceptionOrNull() as ApiException
      assertEquals(501, blockedImage.status)
      api.send(created, "text", id = "text")
      assertEquals(listOf("session/new"), transport.calls)
      assertEquals("text", transport.prompts.single().getJSONArray("prompt").getJSONObject(0).getString("text"))
      assertEquals(listOf(created), api.rootSessionsPage().items)
    } finally { api.close() }
  }

  @Test fun savedSessionLoadsWithoutListWhenLoadIsDeclaredAndHealthReportsAuthError() = runBlocking {
    val transport = Fake().apply { initialization = JSONObject().put("agentCapabilities", JSONObject().put("loadSession", true)) }
    val api = AgyApi(transport)
    try {
      val cached = Session("cached", "/repo", "Saved", 0)
      assertEquals(listOf("old question", "old answer"),
        api.messageRecords(cached).items.map { it.message.parts.single().text })
      assertEquals(listOf("session/load"), transport.calls)
    } finally { api.close() }
    val rejected = Fake().apply { listFailure = ApiException(-32000, "Sign in") }
    val unauthorized = AgyApi(rejected)
    try {
      val firstPage = runCatching { unauthorized.rootSessionsPage() }
      assertEquals(401, (runCatching { unauthorized.healthAfterCatalog(firstPage) }.exceptionOrNull() as ApiException).status)
      assertEquals(listOf("session/list"), rejected.calls)
    } finally { unauthorized.close() }
  }
  @Test fun structuredFormIsValidatedBeforeReply() = runBlocking {
    val transport = Fake(); val api = AgyApi(transport)
    val session = api.rootSessionsPage().items.single(); api.messagesPage(session.id)
    val created = async(start = CoroutineStart.UNDISPATCHED) { withTimeout(3000) { api.events().first { it.type == "form.created" } } }
    transport.emit(JSONObject().put("id", 9).put("method", "elicitation/create").put("params", JSONObject().put("sessionId", session.id)
      .put("mode", "form").put("message", "Choose").put("requestedSchema", JSONObject().put("type", "object")
        .put("properties", JSONObject().put("choice", JSONObject().put("type", "string").put("enum", JSONArray().put("a").put("b"))))
        .put("required", JSONArray().put("choice")))))
    created.await()
    val question = api.forms("/repo").single()
    assertTrue(runCatching { api.replyQuestion(question, listOf(listOf("invalid"))) }.isFailure)
    api.replyQuestion(question, listOf(listOf("b")))
    assertEquals("b", transport.replies.single().second.getJSONObject("content").getString("choice"))
    api.close()
  }
  @Test fun modelsAreReadFromTheSelectedSessionNotAnotherSessionInTheSameDirectory() = runBlocking {
    val transport = Fake()
    transport.listed.put(JSONObject().put("sessionId", "two").put("cwd", "/repo").put("title", "Other"))
    transport.configFor = { id -> JSONArray().put(JSONObject().put("id", "model").put("type", "select").put("currentValue", id)
      .put("options", JSONArray().put(JSONObject().put("value", id).put("name", id)))) }
    val api = AgyApi(transport)
    try {
      val sessions = api.rootSessionsPage().items.associateBy { it.id }
      assertEquals("one", api.modelCatalogForSession("/repo", sessions.getValue("one")).single().choice.modelId)
      assertEquals("two", api.modelCatalogForSession("/repo", sessions.getValue("two")).single().choice.modelId)
      assertTrue(api.modelCatalogForSession("/repo", null).isEmpty())
    } finally { api.close() }
  }
  @Test fun sessionListingEnforcesTheRequestedWorkspaceWhenAgyReturnsAGlobalPage() = runBlocking {
    val transport = Fake()
    transport.listed.getJSONObject(0).put("cwd", "/home/dev")
    transport.workspaceSupplement = mapOf("one" to listOf("/home/dev", "/repo"))
    transport.listed.put(JSONObject().put("sessionId", "other").put("cwd", "/repo-other").put("title", "Other"))
    val api = AgyApi(transport)
    try {
      assertEquals(listOf("one"), api.rootSessionsPage("/repo").items.map { it.id })
      assertEquals("/repo", api.rootSessionsPage("/repo").items.single().directory)
      assertEquals(2, api.rootSessionsPage().items.size)
    } finally { api.close() }
  }
  @Test fun loadingFromASecondaryRootRestoresTheReportedCwdAndOrderedAdditionalRoots() = runBlocking {
    val transport = Fake().apply {
      initialization!!.getJSONObject("agentCapabilities").getJSONObject("sessionCapabilities")
        .put("additionalDirectories", JSONObject())
      listed.getJSONObject(0).put("additionalDirectories", JSONArray().put("/second%20root").put("/third"))
    }
    val api = AgyApi(transport)
    try {
      val chosen = api.rootSessionsPage("/third").items.single()
      assertFalse(transport.paramsByMethod.single().second.has("cwd"))
      assertEquals("/third", chosen.directory)
      api.messageRecords(chosen)
      val load = transport.paramsByMethod.single { it.first == "session/load" }.second
      assertEquals("/repo", load.getString("cwd"))
      assertEquals(listOf("/second%20root", "/third"), load.getJSONArray("additionalDirectories").strings())
      assertEquals(0, transport.supplementCalls)
    } finally { api.close() }
  }

  @Test fun unavailableWorkspaceMetadataKeepsKnownDirectoriesAndReportsPartialCatalog() = runBlocking {
    val transport = Fake().apply {
      lookupComplete = false
      listed.put(JSONObject().put("sessionId", "other").put("cwd", "/other"))
    }
    val api = AgyApi(transport)
    try {
      val matched = api.rootSessionsPage("/repo")
      assertEquals(listOf("/repo"), matched.items.map { it.directory })
      assertTrue(matched.notice.orEmpty().contains("不完整"))
      val catalog = api.displayProjectCatalog(api.rootSessionsPage())
      assertEquals(listOf("/repo", "/other"), catalog.projects.map { it.directory })
      assertTrue(catalog.notice.orEmpty().contains("不完整"))
    } finally { api.close() }
  }

  @Test fun fileUriIsDecodedAsUtf8OnceForSessionAndProjectLabels() = runBlocking {
    val transport = Fake()
    transport.listed = JSONArray().put(JSONObject().put("sessionId", "cn").put("title", "t")
      .put("cwd", "file:///Users/dev/%E4%B8%AD%E6%96%87%20%E7%9B%AE%E5%BD%95"))
    val api = AgyApi(transport)
    try {
      val session = api.rootSessionsPage().items.single()
      assertEquals("/Users/dev/中文 目录", session.directory)
      assertEquals("agy:cwd:/Users/dev/中文 目录", session.projectId)
      assertEquals("中文 目录", api.projects().single().name)
    } finally { api.close() }
  }

  @Test fun literalPercentAndSpacesRemainDistinctThroughCreateAndReplayCwd() = runBlocking {
    val root = Files.createTempDirectory("lagoon-acp")
    val literal = Files.createDirectory(root.resolve("report%20v1"))
    val spaced = Files.createDirectory(root.resolve("report v1"))
    val chinese = Files.createDirectory(root.resolve("中文%20目录"))
    val transport = Fake().apply {
      verifyPath = { Path.of(it).toRealPath().toString() }
      listed = JSONArray().put(JSONObject().put("sessionId", "plain").put("cwd", literal.toString()))
        .put(JSONObject().put("sessionId", "spaced").put("cwd", spaced.toUri().toASCIIString().trimEnd('/')))
      workspaceSupplement = mapOf("plain" to listOf(chinese.toString()))
    }
    val api = AgyApi(transport)
    try {
      val page = api.rootSessionsPage()
      assertEquals(listOf(literal.toString(), spaced.toString()), page.items.map(Session::directory))
      assertEquals(0, transport.supplementCalls)
      assertEquals(listOf(literal.toString(), spaced.toString(), chinese.toString()),
        api.displayProjectCatalog(page).projects.map(Project::directory))
      assertEquals(1, transport.supplementCalls)
      api.messageRecords(page.items.first())
      api.messageRecords(page.items.last())
      api.createSession(literal.toString(), "literal")
      assertEquals(listOf(literal.toString(), spaced.toString(), literal.toString()),
        transport.paramsByMethod.filter { it.first in setOf("session/load", "session/new") }.map { it.second.getString("cwd") })
    } finally {
      api.close()
      Files.delete(chinese); Files.delete(spaced); Files.delete(literal); Files.delete(root)
    }
  }

  @Test fun firstListPageConfirmsHealthAndFeedsCatalogWithoutRepeatingRead() = runBlocking {
    val transport = Fake().apply {
      nextCursor = "next"
      listedByCursor = mapOf("next" to JSONArray().put(JSONObject().put("sessionId", "two").put("cwd", "/repo")))
      workspaceSupplement = mapOf("two" to listOf("/extra"))
    }
    val api = AgyApi(transport)
    try {
      val first = api.rootSessionsPage()
      assertEquals("Antigravity ACP", api.healthAfterCatalog(Result.success(first)))
      assertEquals(listOf("/repo", "/extra"), api.displayProjectCatalog(first).projects.map(Project::directory))
      assertEquals(listOf("", "next"), transport.paramsByMethod.map { it.second.optString("cursor") })
      assertEquals(1, transport.supplementCalls)
    } finally { api.close() }
  }

  @Test fun pathParsingPreservesPlainCwdsAndRejectsUnsupportedUris() {
    assertEquals("/repo/100%", AgyPath.fromProtocol("/repo/100%"))
    assertEquals("/repo/中文  ", AgyPath.fromProtocol("/repo/中文  "))
    assertEquals("/repo/%20", AgyPath.fromProtocol("file:///repo/%2520"))
    assertEquals("", AgyPath.fromProtocol("file://not-local/repo/file"))
    assertEquals("", AgyPath.fromProtocol("file:///repo/%FF"))
  }
}
