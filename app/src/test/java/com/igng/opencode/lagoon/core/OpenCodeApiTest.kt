package com.igng.opencode.lagoon.core

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import okhttp3.mockwebserver.SocketPolicy
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.json.JSONObject
import java.io.IOException
import java.util.concurrent.TimeUnit

/** Requests and payloads against the OpenCode 2.x contract (`packages/protocol`). */
internal fun promptAdmission(sessionId: String, id: String, text: String, delivery: String = "steer"): MockResponse {
  val item = JSONObject().put("id", id).put("sessionID", sessionId).put("type", "user").put("delivery", delivery)
    .put("time", JSONObject().put("created", 1)).put("payload", JSONObject().put("text", text))
  return MockResponse().setBody(JSONObject().put("data", item).toString())
}

internal fun RecordedRequest.promptAdmission(): MockResponse {
  val input = JSONObject(body.clone().readUtf8())
  return promptAdmission(requestUrl!!.pathSegments[2], input.getString("id"), input.getString("text"), input.getString("delivery"))
}

class OpenCodeApiTest {
  // Match the fixture's loopback listener exactly; write retries must not hide localhost IPv6/IPv4 mismatches.
  private fun api(server: MockWebServer) = OpenCodeApi(ServerProfile("local", "Local", server.url("/").newBuilder().host("127.0.0.1").build().toString().trimEnd('/'), "opencode", allowCleartext = true), "secret")

  @Test fun failedCapabilityReadIsRetriedAndDoesNotAdvertiseArchive() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setResponseCode(503))
      server.enqueue(MockResponse().setBody("""{"paths":{"/api/session/{sessionID}/rename":{"post":{"requestBody":{"content":{"application/json":{"schema":{"type":"object","properties":{"title":{"type":"string"}}}}}}}}}}"""))
      val client = api(server)
      assertFalse(client.discoverCapabilities().documented)
      assertNull(client.capabilities().archive)
      assertTrue(client.discoverCapabilities().supports(SessionAction.RENAME))
      assertNull(client.discoverCapabilities().archive)
      assertEquals(2, server.requestCount)
    }
  }

  @Test fun interruptDistinguishesConfirmedStopFromIdleAndLegacyAcknowledgement() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""{"interrupted":false}"""))
      server.enqueue(MockResponse().setBody("""{"interrupted":true}"""))
      server.enqueue(MockResponse().setResponseCode(204))
      val client = api(server)
      val session = Session("run", "/repo", "Run", 0)
      assertEquals(StopResult.NOT_INTERRUPTED, client.abort(session))
      assertEquals(StopResult.INTERRUPTED, client.abort(session))
      assertEquals(StopResult.REQUESTED, client.abort(session))
      repeat(3) { assertEquals("/api/session/run/interrupt", server.takeRequest().path) }
    }
  }

  @Test fun healthReadsTheServerVersionFromApiInfoWithBasicAuth() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""{"version":"2.0.22","pid":1,"urls":[],"paths":{"tmp":"/tmp"}}"""))
      val api = api(server)
      assertEquals("2.0.22", api.health())
      val info = server.takeRequest()
      assertEquals("/api/info", info.requestUrl?.encodedPath)
      assertEquals("Basic b3BlbmNvZGU6c2VjcmV0", info.getHeader("Authorization"))
      // The version is read once per client.
      assertEquals("2.0.22", api.health())
      assertEquals(1, server.requestCount)
    }
  }

  @Test fun aServerWithoutApiInfoIsRejectedAsNotOpenCode2() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setResponseCode(404))
      val error = runCatching { api(server).health() }.exceptionOrNull()
      assertTrue(error is IOException && error !is ApiException)
      assertTrue(error!!.message!!, error.message!!.contains("OpenCode 2.x"))
    }
  }

  @Test fun displayProjectsAreReadOnceAndReusedForRowLabels() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""[{"id":"p1","canonical":"/repo","name":"Repo","sandboxes":["/repo/.wt/x"]}]"""))
      val api = api(server)
      val first = api.projectsForDisplay()
      val second = api.projectsForDisplay()
      assertEquals(listOf("p1" to "Repo"), first.map { it.id to it.name })
      assertEquals(first, second)
      // 一次对账读一次就够，行内标签随后只读缓存。
      assertEquals(1, server.requestCount)
    }
  }

  @Test fun promptCarriesClientIdDeliveryMetadataAndInlineFilesAfterSwitchingSelection() = runBlocking {
    MockWebServer().use { server ->
      repeat(2) { server.enqueue(MockResponse().setResponseCode(204)) }
      server.enqueue(promptAdmission("ses_1", "msg_fixed", "Fix it"))
      val api = api(server)
      api.send(Session("ses_1", "/repo", "Task", 0), "Fix it", "build", ModelChoice("openai", "gpt", "GPT", "high"),
        inline = listOf(InlineFile("a.png", "image/png", "data:image/png;base64,AAA=")), id = "msg_fixed")
      val agentRequest = server.takeRequest()
      assertEquals("/api/session/ses_1/agent", agentRequest.requestUrl?.encodedPath)
      assertEquals("build", JSONObject(agentRequest.body.readUtf8()).getString("agent"))
      val modelRequest = server.takeRequest()
      assertEquals("/api/session/ses_1/model", modelRequest.requestUrl?.encodedPath)
      val model = JSONObject(modelRequest.body.readUtf8()).getJSONObject("model")
      assertEquals("openai", model.getString("providerID")); assertEquals("gpt", model.getString("id")); assertEquals("high", model.getString("variant"))
      val prompt = server.takeRequest()
      assertEquals("/api/session/ses_1/prompt", prompt.requestUrl?.encodedPath)
      val body = JSONObject(prompt.body.readUtf8())
      assertEquals("msg_fixed", body.getString("id"))
      assertEquals("Fix it", body.getString("text"))
      assertEquals("steer", body.getString("delivery"))
      assertEquals("build", body.getJSONObject("metadata").getString("agent"))
      val file = body.getJSONArray("files").getJSONObject(0)
      assertEquals("data:image/png;base64,AAA=", file.getString("uri")); assertEquals("a.png", file.getString("name"))
    }
  }

  @Test fun defaultVariantIsOmittedFromTheModelReference() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setResponseCode(204))
      server.enqueue(promptAdmission("ses_1", "msg_model", "hello"))
      api(server).send(Session("ses_1", "/repo", "Task", 0), "hello", null, ModelChoice("openai", "gpt", "GPT"), id = "msg_model")
      server.takeRequest() // POST /model
      val prompt = server.takeRequest()
      val model = JSONObject(prompt.body.readUtf8()).getJSONObject("metadata").getJSONObject("model")
      assertFalse(model.has("variant"))
    }
  }

  @Test fun followingTheSessionSelectionSendsOnlyThePrompt() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(promptAdmission("ses_1", "msg_hello", "expanded hello"))
      api(server).send(Session("ses_1", "/repo", "Task", 0), "hello", null, null, id = "msg_hello")
      assertEquals("/api/session/ses_1/prompt", server.takeRequest().requestUrl?.encodedPath)
      assertEquals(1, server.requestCount)
    }
  }

  @Test fun missingOrUnrelatedPromptReceiptLeavesAdmissionUnknown() = runBlocking {
    MockWebServer().use { server ->
      val client = api(server)
      for (receipt in listOf(MockResponse().setResponseCode(204), promptAdmission("other", "msg_sent", "hello"),
        promptAdmission("ses_1", "msg_other", "hello"))) {
        server.enqueue(receipt)
        val failure = runCatching { client.send(Session("ses_1", "/repo", "T", 0), "hello", id = "msg_sent") }.exceptionOrNull()
        assertEquals("delivery/unknown", (failure as ApiException).code)
      }
      assertEquals(3, server.requestCount)
    }
  }

  @Test fun aRejectedPromptIsNotRetriedButALostResponseIsRetriedOnceWithTheSameId() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setResponseCode(400).setBody("""{"message":"bad"}"""))
      assertTrue(runCatching { api(server).send(Session("ses_1", "/repo", "T", 0), "x", null, null) }.isFailure)
      assertEquals(1, server.requestCount)
    }
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST))
      server.enqueue(MockResponse().setResponseCode(409).setBody("""{"message":"Prompt message ID conflicts"}"""))
      val error = runCatching { api(server).send(Session("ses_1", "/repo", "T", 0), "x", null, null, id = "msg_same") }.exceptionOrNull()
      assertEquals(409, (error as ApiException).status)
      val first = JSONObject(server.takeRequest().body.readUtf8()).getString("id")
      val second = JSONObject(server.takeRequest().body.readUtf8()).getString("id")
      assertEquals("msg_same", first); assertEquals(first, second)
    }
  }

  @Test fun slashCommandsRunThroughTheCommandRoute() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setResponseCode(204))
      api(server).command(Session("ses_1", "/repo", "T", 0), "review", "src/main", null, null)
      val request = server.takeRequest()
      assertEquals("/api/session/ses_1/command", request.requestUrl?.encodedPath)
      val body = JSONObject(request.body.readUtf8())
      assertEquals("review", body.getString("name")); assertEquals("src/main", body.getString("text"))
    }
  }

  @Test fun messagesUseTheOfficialPageSizeAndComeBackOldestFirst() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""{"data":[
        {"id":"msg_2","type":"assistant","time":{"created":4},"agent":"build","model":{"providerID":"openai","id":"gpt"},"content":[{"type":"text","text":"done"}]},
        {"id":"msg_1","type":"user","time":{"created":3},"text":"hello"}
      ],"cursor":{"next":"older"}}"""))
      server.enqueue(MockResponse().setBody("""{"data":[],"cursor":{}}"""))
      val api = api(server)
      val page = api.messagesPage("ses_1")
      assertEquals(listOf("msg_1", "msg_2"), page.items.map { it.id })
      assertEquals("older", page.next)
      api.messagesPage("ses_1", page.next)
      val first = server.takeRequest().requestUrl!!
      assertEquals("20", first.queryParameter("limit")); assertEquals("desc", first.queryParameter("order"))
      val second = server.takeRequest().requestUrl!!
      assertEquals("older", second.queryParameter("cursor")); assertNull(second.queryParameter("order"))
    }
  }

  @Test fun projectAtResolvesTheCanonicalProjectForADirectory() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""{"data":{"directory":"/repo/sub","project":{"id":"p","canonical":"/repo","name":"Repo","sandboxes":["/trees/task"]}}}"""))
      val project = api(server).projectAt("/repo/sub")
      assertEquals(Project("p", "/repo", "Repo", listOf("/trees/task")), project)
      val request = server.takeRequest().requestUrl!!
      assertEquals("/api/location", request.encodedPath)
      assertEquals("/repo/sub", request.queryParameter("location[directory]"))
    }
  }

  @Test fun modelCatalogKeepsServerVariantIdsIncludingMaxInOrder() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""{"data":[{"id":"gpt","providerID":"openai","name":"GPT","enabled":true,"variants":[{"id":"low","headers":{},"body":{}},{"id":"max","headers":{},"body":{}},{"id":"custom","headers":{},"body":{}}]}]}"""))
      server.enqueue(MockResponse().setResponseCode(404))
      val catalog = api(server).modelCatalog("/repo")
      assertEquals(listOf("low", "max", "custom"), catalog.single().variants.map { it.id })
      assertEquals(listOf("low", "max", "custom"), catalog.single().variants.map { it.label })
    }
  }

  @Test fun pendingInboxInputBecomesUserRows() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""{"data":[
        {"id":"msg_q","sessionID":"ses_1","type":"user","delivery":"queue","payload":{"text":"next","metadata":{"displayText":"下一步"}},"time":{"created":5}},
        {"id":"msg_c","sessionID":"ses_1","type":"compaction","delivery":"steer","payload":{},"time":{"created":6}}
      ]}"""))
      val pending = api(server).inbox("ses_1")
      assertEquals(listOf("msg_q"), pending.map { it.id })
      assertTrue(pending.single().queued)
      assertEquals("下一步", pending.single().parts.single().text)
      assertEquals("/api/session/ses_1/inbox", server.takeRequest().requestUrl?.encodedPath)
    }
  }

  @Test fun permissionsAreReadPerSessionAndRepliedWithADecision() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""{"data":[{"id":"per_a","sessionID":"ses_a","action":"bash","resources":["ls"],"save":["ls *"],"source":{"type":"tool","messageID":"msg","id":"call"}}]}"""))
      server.enqueue(MockResponse().setResponseCode(204))
      val api = api(server)
      val permission = api.sessionPermissions(Session("ses_a", "/repo", "T", 0)).single()
      assertEquals("/api/session/ses_a/permission", server.takeRequest().requestUrl?.encodedPath)
      assertEquals(listOf("ls *"), permission.always); assertEquals("call", permission.toolCallId); assertEquals("bash", permission.action)
      api.replyPermission(permission, "always")
      val reply = server.takeRequest()
      assertEquals("/api/session/ses_a/permission/per_a/reply", reply.requestUrl?.encodedPath)
      assertEquals("always", JSONObject(reply.body.readUtf8()).getString("decision"))
      // Without a server-provided save scope, “always” is refused before any request.
      assertTrue(runCatching { api.replyPermission(permission.copy(always = emptyList()), "always") }.isFailure)
      assertEquals(2, server.requestCount)
    }
  }

  @Test fun formsAreReadAtTheSessionLocation() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""{"location":{"directory":"/repo"},"data":[{"id":"frm_a","sessionID":"ses_a","title":"Config","fields":[{"key":"enabled","type":"boolean","required":true}]}]}"""))
      server.enqueue(MockResponse().setResponseCode(204))
      server.enqueue(MockResponse().setResponseCode(204))
      val api = api(server)
      val form = api.forms("/repo").single()
      val list = server.takeRequest()
      assertEquals("/api/form", list.requestUrl?.encodedPath)
      assertEquals("/repo", list.requestUrl?.queryParameter("location[directory]"))
      api.replyQuestion(form, listOf(listOf("true")))
      val reply = server.takeRequest()
      assertEquals("/api/session/ses_a/form/frm_a/reply", reply.requestUrl?.encodedPath)
      assertTrue(JSONObject(reply.body.readUtf8()).getJSONObject("answer").getBoolean("enabled"))
      api.rejectQuestion(form)
      assertEquals("DELETE", server.takeRequest().method)
    }
  }

  @Test fun activeSessionsAreTheKeysOfTheActiveMap() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""{"data":{"ses_1":{"type":"running"},"ses_2":{"type":"running"}}}"""))
      assertEquals(setOf("ses_1", "ses_2"), api(server).activeSessions())
      assertEquals("/api/session/active", server.takeRequest().requestUrl?.encodedPath)
    }
  }

  @Test fun runningShellsAreReadPerLocationAndCarryTheirSession() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""{"location":{"directory":"/repo"},"data":[
        {"id":"sh_1","status":"running","command":"sleep 100","cwd":"/repo","shell":"/bin/bash","file":"/tmp/sh_1","metadata":{"sessionID":"ses_1"},"time":{"started":5}},
        {"id":"sh_2","status":"running","command":"make","cwd":"/repo","shell":"/bin/bash","file":"/tmp/sh_2","metadata":{},"time":{"started":6}}
      ]}"""))
      val shells = api(server).shells("/repo")
      assertEquals(1, shells.size)
      assertEquals("sh_1", shells.single().id)
      assertEquals("ses_1", shells.single().sessionId)
      assertEquals("sleep 100", shells.single().command)
      assertEquals("/repo", shells.single().directory)
      val request = server.takeRequest()
      assertEquals("/api/shell", request.requestUrl?.encodedPath)
      assertEquals("/repo", request.requestUrl?.queryParameter("location[directory]"))
    }
  }

  @Test fun revertUsesTheDocumentedStageRouteAndRefusesMissingCapability() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""{"paths":{"/api/session/{sessionID}/revert/stage":{"post":{"requestBody":{"content":{"application/json":{"schema":{"type":"object","properties":{"messageID":{"type":"string"}},"required":["messageID"]}}}}}}}}"""))
      server.enqueue(MockResponse().setResponseCode(204))
      val client = api(server)
      assertTrue(client.discoverCapabilities().supports(SessionAction.REVERT))
      server.takeRequest()
      client.revert(Session("ses_native", "/repo", "Task", 0), "msg_native")
      val request = server.takeRequest()
      assertEquals("POST", request.method); assertEquals("/api/session/ses_native/revert/stage", request.path)
      assertEquals("msg_native", JSONObject(request.body.readUtf8()).getString("messageID"))
      client.close()
    }
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""{"paths":{}}"""))
      val client = api(server)
      client.discoverCapabilities(); server.takeRequest()
      assertTrue(runCatching { client.revert(Session("s", "/repo", "Task", 0), "msg_native") }.isFailure)
      assertEquals(1, server.requestCount)
      client.close()
    }
  }

  @Test fun renameAndUnrevertFollowTheDocumentedRoutes() = runBlocking {
    MockWebServer().use { server ->
      // An early 2.0.x instance: POST /rename and POST /revert/clear.
      server.enqueue(MockResponse().setBody("""{"paths":{
        "/api/session/{sessionID}/rename":{"post":{"requestBody":{"content":{"application/json":{"schema":{"type":"object","properties":{"title":{"type":"string"}},"required":["title"]}}}}}},
        "/api/session/{sessionID}/revert/clear":{"post":{}}
      }}"""))
      repeat(2) { server.enqueue(MockResponse().setResponseCode(204)) }
      val api = api(server)
      val capabilities = api.discoverCapabilities()
      assertEquals("/openapi.json", server.takeRequest().requestUrl?.encodedPath)
      assertFalse(capabilities.diff); assertNull(capabilities.sessionView)
      api.renameSession(Session("ses_1", "/repo", "Old", 0), "New")
      val rename = server.takeRequest()
      assertEquals("POST", rename.method); assertEquals("/api/session/ses_1/rename", rename.requestUrl?.encodedPath)
      api.unrevert(Session("ses_1", "/repo", "Old", 0))
      val clear = server.takeRequest()
      assertEquals("POST", clear.method); assertEquals("/api/session/ses_1/revert/clear", clear.requestUrl?.encodedPath)
    }
  }

  /** OpenCode 2.1+ archives through a top-level boolean; restoring sends `false`, never `null`. */
  @Test fun archivingWritesATopLevelArchivedBooleanAndRestoringSendsFalse() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""{"paths":{"/api/session/{sessionID}":{"patch":{"requestBody":{"content":{"application/json":{"schema":
        {"type":"object","properties":{"title":{"anyOf":[{"type":"string"},{"type":"null"}]},"archived":{"anyOf":[{"type":"boolean"},{"type":"null"}]}}}}}}}}}}"""))
      repeat(2) { server.enqueue(MockResponse().setResponseCode(204)) }
      val api = api(server)
      api.discoverCapabilities(); server.takeRequest()
      val session = Session("ses_1", "/repo", "Old", 0)
      api.setArchived(session, true, now = 42)
      val archive = server.takeRequest()
      assertEquals("PATCH", archive.method); assertEquals("/api/session/ses_1", archive.requestUrl?.encodedPath)
      val archived = JSONObject(archive.body.readUtf8())
      assertEquals(true, archived.getBoolean("archived"))
      assertFalse("a wall-clock timestamp is not part of the contract", archived.has("time"))
      api.setArchived(session, false)
      val restore = JSONObject(server.takeRequest().body.readUtf8())
      assertEquals(false, restore.getBoolean("archived"))
      assertFalse(restore.isNull("archived"))
    }
  }

  @Test fun archivingIsUnavailableUntilTheServerDocumentsIt() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setResponseCode(404))
      val api = api(server)
      assertNull(api.discoverCapabilities().archive)
      val error = runCatching { api.setArchived(Session("ses_1", "/repo", "Old", 0), true) }.exceptionOrNull()
      assertEquals(501, (error as ApiException).status)
      assertEquals("/openapi.json", server.takeRequest().requestUrl?.encodedPath)
      assertEquals(1, server.requestCount)
    }
  }

  @Test fun anUnreadableDocumentRetainsOnlyKnownBaselineOperations() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setResponseCode(404))
      server.enqueue(MockResponse().setBody("""[{"id":"p1","canonical":"/repo","name":"Repo"}]"""))
      val api = api(server)
      assertEquals(ApiCapabilities.UNKNOWN_NATIVE, api.discoverCapabilities())
      val session = Session("ses_1", "/repo", "Old", 0)
      assertEquals(501, (runCatching { api.renameSession(session, "New") }.exceptionOrNull() as ApiException).status)
      assertEquals(501, (runCatching { api.unrevert(session) }.exceptionOrNull() as ApiException).status)
      assertEquals(listOf("/repo"), api.projects().map(Project::directory))
      assertEquals("/openapi.json", server.takeRequest().requestUrl?.encodedPath)
      assertEquals("/api/project", server.takeRequest().requestUrl?.encodedPath)
      assertEquals(2, server.requestCount)
    }
  }

  @Test fun clientIdsSortWithServerIdsAndCarryTheMessagePrefix() {
    val first = MessageIds.ascending(1_700_000_000_000)
    val second = MessageIds.ascending(1_700_000_000_000)
    val later = MessageIds.ascending(1_700_000_000_001)
    assertTrue(first.startsWith("msg_")); assertEquals(30, first.length)
    assertTrue(first < second); assertTrue(second < later)
  }

  @Test fun eventFramesKeepTypeDataLocationAndCreatedTime() {
    val event = """{"id":"evt_1","created":42,"type":"session.text.delta","location":{"directory":"/repo"},"data":{"sessionID":"ses_1","assistantMessageID":"msg_a","ordinal":0,"delta":"hi"}}""".toServerEvent("")
    assertEquals("evt_1", event.id); assertEquals("session.text.delta", event.type); assertEquals("/repo", event.directory)
    assertEquals(42L, event.created); assertEquals("hi", event.properties.getString("delta"))
    assertEquals("msg_1", TranscriptProjection.messageId(event))
  }

  @Test fun taskPhaseGroupsStayConsistent() {
    // active must be the union of the running and waiting groups used by the UI filters.
    assertTrue(TaskState.ACTIVE_PHASES == TaskState.RUNNING_PHASES + TaskState.WAITING_PHASES)
    assertTrue(TaskState.RUNNING_PHASES.intersect(TaskState.WAITING_PHASES).isEmpty())
    for (phase in TaskPhase.entries) {
      assertEquals(phase in TaskState.ACTIVE_PHASES, TaskState("id", phase).active)
    }
  }

  @Test fun taskReducerRequiresPriorActivityBeforeIdleBecomesCompletion() {
    val idle = TaskReducer.status("id", false)
    assertEquals(TaskPhase.IDLE, idle.phase)
    val busy = TaskReducer.status("id", true, idle, idleBaseline = 0)
    assertEquals(TaskPhase.THINKING, busy.phase)
    val tool = TaskReducer.event("id", "session.tool.called", JSONObject("""{"name":"shell","input":{"command":"gradle test"}}"""), busy, 100)
    assertEquals(TaskPhase.TESTING, tool!!.phase)
    // Every running sub-phase shares one user-facing label.
    assertEquals(TaskState.RUNNING_DETAIL, tool.detail)
    // 不在前台活跃集合（active miss）不等于本轮结束：后台任务可能仍在跑。
    assertEquals(TaskPhase.TESTING, TaskReducer.status("id", false, tool).phase)
    // 服务端 time.idle 越过本轮基线时才是权威结束（对账兜底）。
    val completed = TaskReducer.terminal("id", "succeeded", tool)
    assertEquals(TaskPhase.COMPLETED, completed.phase)
    assertEquals(TaskPhase.COMPLETED, TaskReducer.status("id", false, completed).phase)
    assertEquals(TaskPhase.THINKING, TaskReducer.status("id", true, completed).phase)
  }

  /** Contract validation for TaskReducer phase transitions. */
  @Test fun taskReducerMatchesSharedContract() {
    val fixture = JSONObject(java.io.File("docs/task-event-contract.json").readText())
    val cases = fixture.getJSONArray("cases")
    for (index in 0 until cases.length()) {
      val case = cases.getJSONObject(index)
      val previous = case.optString("previous").takeIf { it.isNotBlank() && it != "null" }?.let { TaskState("s", TaskPhase.valueOf(it)) }
      val result = TaskReducer.event("s", case.getString("type"), case.getJSONObject("data"), previous) ?: previous
      assertEquals(case.getString("name"), case.getString("expectedPhase"), (result?.phase ?: TaskPhase.IDLE).name)
    }
  }

  @Test fun encodesSessionIdsExactlyOnceInPath() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""{"data":[],"cursor":{}}"""))
      api(server).messagesPage("ses 1/2")
      // 'ses 1/2' must be percent-encoded once: %20 for the space and %2F for the slash.
      assertEquals("/api/session/ses%201%2F2/message", server.takeRequest().requestUrl?.encodedPath)
    }
  }

  @Test fun diffMapsFileDiffInfo() {
    val change = JSONObject("""{"file":"a.kt","patch":"@@","additions":3,"deletions":1,"status":"modified"}""").toChange()
    assertEquals("a.kt", change.path); assertEquals(3, change.additions); assertEquals("@@", change.patch)
  }

  /**
   * A01: credentials must never leave the configured origin, not even when the server answers with a
   * redirect. The disallowed target must receive zero requests.
   */
  @Test fun apiDoesNotForwardCredentialsToRedirectTarget() = runBlocking {
    MockWebServer().use { target ->
      MockWebServer().use { origin ->
        target.enqueue(MockResponse().setBody("""{"version":"9"}"""))
        origin.enqueue(MockResponse().setResponseCode(302).addHeader("Location", target.url("/steal")))
        runCatching { api(origin).health() }
        // The redirect must not have been followed at all.
        assertEquals(0, target.requestCount)
        assertEquals("Basic b3BlbmNvZGU6c2VjcmV0", origin.takeRequest().getHeader("Authorization"))
      }
    }
  }

  /** A15: cancelling the caller must abort the in-flight HTTP call instead of waiting it out. */
  @Test fun cancellingApiInterruptsNetworkWait() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""{"version":"1"}""").setBodyDelay(3, TimeUnit.SECONDS))
      val api = api(server)
      val job = launch(Dispatchers.IO) { runCatching { api.health() } }
      delay(200)
      val started = System.nanoTime()
      job.cancelAndJoin()
      val elapsedMillis = (System.nanoTime() - started) / 1_000_000
      assertTrue("cancel took ${elapsedMillis}ms", elapsedMillis < 1_500)
    }
  }

  @Test fun degradedStateDefaultsToHealthyAndIsIndependentOfOfflineFlag() {
    val offline = LagoonState(connected = false, cached = true)
    assertTrue(offline.cached)
    assertFalse(offline.degraded)
  }

  /**
   * Adding a server against an address that answers HTTP 200 without a JSON object (a web UI, a
   * proxy page, plain text, an empty body) must surface a friendly Chinese error instead of the
   * raw org.json message "Value ... of type java.lang.String cannot be converted to JSONObject".
   */
  @Test fun nonJsonSuccessResponsesReportFriendlyErrors() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("<!DOCTYPE html><html><body>OpenCode</body></html>").addHeader("Content-Type", "text/html"))
      server.enqueue(MockResponse().setBody("OK"))
      server.enqueue(MockResponse().setResponseCode(200))
      suspend fun healthError(): Throwable? = api(server).let { api -> runCatching { api.health() }.exceptionOrNull() }
      val html = healthError()
      assertTrue("expected IOException, got $html", html is IOException && html !is ApiException)
      assertTrue(html!!.message!!, html.message!!.contains("服务器返回的是网页"))
      assertFalse(html.message!!, html.message!!.contains("cannot be converted"))
      val text = healthError()
      assertTrue(text!!.message!!, text.message!!.contains("不是有效 JSON"))
      val empty = healthError()
      assertTrue(empty!!.message!!, empty.message!!.contains("空响应"))
    }
  }

  @Test fun shellInfoAndOutputUseTheLocationScopedByteCursorRoutes() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""{"data":{"id":"sh_1","status":"running","command":"make","metadata":{"sessionID":"ses_1"},"time":{"started":5}}}"""))
      server.enqueue(MockResponse().setBody("""{"data":{"output":"line\n","cursor":10,"size":20,"truncated":false}}"""))
      val api = api(server)
      val info = api.shellInfo("sh_1", "/repo")!!
      assertEquals("make", info.command)
      assertTrue(info.running)
      val output = api.shellOutput("sh_1", "/repo", cursor = 5, limit = 20)!!
      assertEquals("line\n", output.output)
      assertEquals(10L, output.cursor)
      assertEquals(20L, output.size)
      val first = server.takeRequest()
      assertEquals("/api/shell/sh_1", first.requestUrl?.encodedPath)
      assertEquals("/repo", first.requestUrl?.queryParameter("location[directory]"))
      val second = server.takeRequest()
      assertEquals("/api/shell/sh_1/output", second.requestUrl?.encodedPath)
      assertEquals("5", second.requestUrl?.queryParameter("cursor"))
      assertEquals("20", second.requestUrl?.queryParameter("limit"))
      assertEquals("/repo", second.requestUrl?.queryParameter("location[directory]"))
    }
  }

  @Test fun aSilentEventStreamFailsInsteadOfLookingConnectedForever() = runBlocking {
    MockWebServer().use { server ->
      // One event, then the connection goes quiet without closing: a half-open socket.
      val event = "data: {\"type\":\"server.connected\",\"data\":{}}\n\n"
      server.enqueue(MockResponse().setHeader("Content-Type", "text/event-stream")
        .setBody(event + " ".repeat(64)).throttleBody(event.length.toLong(), 3, TimeUnit.SECONDS))
      val api = OpenCodeApi(ServerProfile("local", "Local", server.url("/").toString().trimEnd('/'), "opencode", allowCleartext = true),
        ServerCredentials("opencode", "secret"), streamIdleSeconds = 1)
      val received = mutableListOf<String>()
      val started = System.nanoTime()
      val failure = kotlinx.coroutines.withTimeout(10_000) { runCatching { api.events().collect { received += it.type } }.exceptionOrNull() }
      assertEquals(listOf("server.connected"), received)
      assertTrue("a quiet stream must fail so the caller reconnects: $failure", failure is IOException)
      assertTrue((System.nanoTime() - started) / 1_000_000 < 2_900)
    }
  }

  @Test fun malformedEventFramesFailTheStreamForReconciliation() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setHeader("Content-Type", "text/event-stream").setBody("data: {broken}\n\n"))
      val failure = kotlinx.coroutines.withTimeout(5_000) {
        runCatching { api(server).events().collect { } }.exceptionOrNull()
      }
      assertTrue("a malformed terminal event must not be silently skipped: $failure", failure is IOException)
      assertTrue(failure!!.message!!.contains("对账"))
    }
  }

  @Test fun eventFramesRejectMissingType() {
    assertTrue(runCatching { """{"id":"evt_1","data":{}}""".toServerEvent("fallback") }.isFailure)
    // A legacy envelope without its own id may still use the SSE cursor id.
    assertEquals("fallback", """{"type":"server.connected","data":{}}""".toServerEvent("fallback").id)
  }

  @Test fun activeSessionsReadsSessionIdsFromTheDataObject() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""{"data":{"ses_a":{"type":"running"},"ses_b":{"type":"running"}}}"""))
      assertEquals(setOf("ses_a", "ses_b"), api(server).activeSessions())
    }
  }

  /** A malformed envelope is not an authoritative empty activity snapshot. */
  @Test fun activeSessionsRejectsAnInvalidEnvelope() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""{"data":[]}"""))
      val failure = runCatching { api(server).activeSessions() }.exceptionOrNull()
      assertTrue("Malformed activity data must fail instead of clearing running tasks", failure is ApiException)
    }
  }

  @Test fun compactionAdmitsWithAClientMintedIdAndSteers() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setResponseCode(200).setBody("""{"data":{"id":"msg_1"}}"""))
      api(server).compact(Session("ses_1", "/repo", "T", 0))
      val request = server.takeRequest()
      assertEquals("POST", request.method); assertEquals("/api/session/ses_1/compact", request.requestUrl?.encodedPath)
      val body = JSONObject(request.body.readUtf8())
      assertTrue("重试必须能以同一 id 幂等", body.str("id").startsWith("msg_"))
      assertEquals("steer", body.str("delivery"))
    }
  }

  /**
   * `metadata.model` is written the way the official composer writes it (`modelID`, not `id`). A queued
   * prompt is exactly the case that relies on it: the selection is recorded but not applied yet.
   */
  @Test fun promptMetadataRecordsTheModelUnderModelID() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(promptAdmission("ses_1", "msg_model", "hi", "queue"))
      api(server).send(Session("ses_1", "/repo", "T", 0), "hi", agent = "build", id = "msg_model",
        model = ModelChoice("anthropic", "claude-x", "Claude X", variant = "high"), delivery = Delivery.QUEUE)
      val request = server.takeRequest()
      assertEquals("/api/session/ses_1/prompt", request.requestUrl?.encodedPath)
      val body = JSONObject(request.body.readUtf8())
      val model = body.obj("metadata").obj("model")
      assertEquals("anthropic", model.str("providerID"))
      assertEquals("claude-x", model.str("modelID"))
      assertEquals("high", model.str("variant"))
      assertFalse(model.has("id"))
      assertEquals("build", body.obj("metadata").str("agent"))
      assertEquals("queue", body.str("delivery"))
    }
  }

  @Test fun steeringAQueuedPromptUsesTheInboxDeliveryRoute() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setResponseCode(204))
      assertTrue(api(server).updateQueue("ses_1", "msg_9", QueueAction.Steer))
      val request = server.takeRequest()
      assertEquals("PATCH", request.method)
      assertEquals("/api/session/ses_1/inbox/msg_9", request.requestUrl?.encodedPath)
      assertEquals("steer", JSONObject(request.body.readUtf8()).str("delivery"))
    }
  }

  @Test fun cancellingAQueuedPromptDeletesTheInboxItem() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setResponseCode(204))
      assertTrue(api(server).updateQueue("ses_1", "msg_9", QueueAction.Remove))
      val request = server.takeRequest()
      assertEquals("DELETE", request.method)
      assertEquals("/api/session/ses_1/inbox/msg_9", request.requestUrl?.encodedPath)
    }
  }

  @Test fun editingRetainsResolvedImagesSelectionsAndContextBeforeCancelling() = runBlocking {
    MockWebServer().use { server ->
      val edit = QueueAction.Edit("new @image")
      val client = api(server)
      server.enqueue(promptFileContract(supportsSource = true))
      assertTrue(client.discoverCapabilities().promptFileSource)
      assertEquals("/openapi.json", server.takeRequest().path)
      server.queueConfirmedCancellation(queuedFileReference)
      server.enqueue(queueReceipt(edit))
      assertTrue(client.updateQueue("ses_1", "msg_9", edit))
      assertEquals(listOf(
        "GET /api/session/ses_1/inbox", "GET /api/session/ses_1/message/msg_9", "DELETE /api/session/ses_1/inbox/msg_9",
        "GET /api/session/ses_1/inbox", "GET /api/session/ses_1/message/msg_9"
      ), List(5) { server.takeRequest().let { "${it.method} ${it.path}" } })
      val readmit = server.takeRequest()
      assertEquals("POST", readmit.method); assertEquals("/api/session/ses_1/prompt", readmit.requestUrl?.encodedPath)
      val body = JSONObject(readmit.body.readUtf8())
      assertEquals("context new @image", body.str("text"))
      assertEquals("queue", body.str("delivery"))
      assertEquals(edit.replacementId, body.str("id"))
      assertEquals("new @image", body.obj("metadata").str("displayText"))
      assertEquals("build", body.obj("metadata").str("agent"))
      assertEquals("model", body.obj("metadata").obj("model").str("modelID"))
      assertEquals("repo", body.arr("agents").getJSONObject(0).str("name"))
      assertEquals("skill_x", body.arr("skills").getJSONObject(0).str("id"))
      val file = body.arr("files").getJSONObject(0)
      assertEquals("data:image/png;base64,AAA=", file.str("uri"))
      assertEquals("a.png", file.str("name"))
      assertEquals("file:///repo/a.png", file.obj("source").str("uri"))
      assertEquals(4, file.obj("mention").getInt("start"))
      assertEquals("@image", file.obj("mention").str("text"))

      val originalMessage = JSONObject(queuedFileReference).arr("data").getJSONObject(0).toInboxMessage()!!
      val originalRow = TranscriptRows.build(listOf(originalMessage)).single { it.key == "user:msg_9" }
      assertEquals("old @image", originalRow.text)
      assertEquals("data:image/png;base64,AAA=", originalRow.attachments.single().url)
    }
  }

  @Test fun olderNativeServerAcceptsInlineBytesAndPreservesAnUnrepresentableFileReference() = runBlocking {
    MockWebServer().use { server ->
      val client = api(server)
      server.enqueue(promptFileContract(supportsSource = false))
      assertFalse(client.discoverCapabilities().promptFileSource)
      server.takeRequest()
      server.enqueue(MockResponse().setBody(queuedFileReference))
      val failure = runCatching { client.updateQueue("ses_1", "msg_9", QueueAction.Edit("new @image")) }.exceptionOrNull()
      assertEquals(422, (failure as ApiException).status)
      assertEquals("GET", server.takeRequest().method)

      val edit = QueueAction.Edit("new @image")
      server.queueConfirmedCancellation()
      server.enqueue(queueReceipt(edit))
      assertTrue(client.updateQueue("ses_1", "msg_9", edit))
      repeat(5) { server.takeRequest() }
      val input = JSONObject(server.takeRequest().body.readUtf8()).arr("files").getJSONObject(0)
      assertEquals("data:image/png;base64,AAA=", input.str("uri"))
      assertFalse(input.has("source"))
    }
  }

  private fun promptFileContract(supportsSource: Boolean): MockResponse {
    val source = if (supportsSource) ""","source":{"type":"object"}""" else ""
    return MockResponse().setBody("""
      {"paths":{"/api/session/{sessionID}/prompt":{"post":{"requestBody":{"content":{"application/json":{"schema":{
        "properties":{"files":{"type":"array","items":{"${'$'}ref":"#/components/schemas/PromptInput.FileAttachment"}}}
      }}}}}}},"components":{"schemas":{"PromptInput.FileAttachment":{
        "type":"object","properties":{"uri":{"type":"string"}$source},"required":["uri"],"additionalProperties":false
      }}}}
    """.trimIndent())
  }

  @Test fun rejectedCancelLeavesTheOriginalEditableAndPreservesTheHttpError() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody(queuedOriginal))
      server.enqueue(noOriginalMessage())
      server.enqueue(MockResponse().setResponseCode(401).setBody("""{"message":"sign in again"}"""))
      val edit = QueueAction.Edit("new @image")
      val failure = runCatching { api(server).updateQueue("ses_1", "msg_9", edit) }.exceptionOrNull()
      assertEquals(401, (failure as ApiException).status)
      assertNull(edit.replacement)
      assertEquals(3, server.requestCount)
    }
  }

  @Test fun originalPromotionBeforeOrDuringCancellationNeverAdmitsAReplacement() = runBlocking {
    for (alreadyDelivered in listOf(true, false)) MockWebServer().use { server ->
      if (!alreadyDelivered) {
        server.enqueue(MockResponse().setBody(queuedOriginal))
        server.enqueue(noOriginalMessage())
        server.enqueue(MockResponse().setResponseCode(204))
      }
      server.enqueue(MockResponse().setBody("""{"data":[]}"""))
      server.enqueue(MockResponse().setBody("""{"data":{"id":"msg_9","type":"user","text":"old @image"}}"""))
      val edit = QueueAction.Edit("new @image")
      val failure = runCatching { api(server).updateQueue("ses_1", "msg_9", edit) }.exceptionOrNull()
      assertTrue(failure?.message.orEmpty().contains("原消息已进入会话"))
      assertEquals(if (alreadyDelivered) 2 else 5, server.requestCount)
      val methods = List(server.requestCount) { server.takeRequest().method }
      assertFalse(methods.contains("POST"))
    }
  }

  @Test fun lostCancellationReceiptReconcilesWithoutAnotherWrite() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody(queuedOriginal))
      server.enqueue(noOriginalMessage())
      server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST))
      repeat(2) {
        server.enqueue(MockResponse().setBody("""{"data":[]}"""))
        server.enqueue(noOriginalMessage())
      }
      val client = api(server)
      val edit = QueueAction.Edit("new @image")
      repeat(2) {
        val failure = runCatching { client.updateQueue("ses_1", "msg_9", edit) }.exceptionOrNull()
        assertTrue(failure?.message.orEmpty().contains("无法确认原消息已撤回"))
      }
      assertEquals(7, server.requestCount)
      assertEquals(listOf("DELETE"), List(server.requestCount) { server.takeRequest().method }.filter { it != "GET" })
      assertNotNull(edit.replacement)
    }
  }

  @Test fun failedReadmissionRetainsPreparedReplacementForExplicitRetry() = runBlocking {
    MockWebServer().use { server ->
      val edit = QueueAction.Edit("new @image")
      server.queueConfirmedCancellation()
      server.enqueue(MockResponse().setResponseCode(503))
      server.enqueue(queueReceipt(edit))
      val client = api(server)
      val error = runCatching { client.updateQueue("ses_1", "msg_9", edit) }.exceptionOrNull()
      assertEquals(503, (error as ApiException).status)
      assertEquals("data:image/png;base64,AAA=", edit.replacement?.body?.arr("files")?.getJSONObject(0)?.str("uri"))
      assertTrue(client.updateQueue("ses_1", "msg_9", edit))
      assertEquals(7, server.requestCount)
      repeat(5) { server.takeRequest() }
      val first = server.takeRequest()
      val second = server.takeRequest()
      assertEquals(first.path, second.path)
      assertEquals(first.body.readUtf8(), second.body.readUtf8())
    }
  }

  @Test fun lostPromptReceiptRetriesOneIdAndPreservesAConflict() = runBlocking {
    for (conflict in listOf(false, true)) MockWebServer().use { server ->
      val edit = QueueAction.Edit("new @image")
      server.queueConfirmedCancellation()
      server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST))
      server.enqueue(if (conflict) MockResponse().setResponseCode(409) else queueReceipt(edit))
      val result = runCatching { api(server).updateQueue("ses_1", "msg_9", edit) }
      if (conflict) assertEquals(409, (result.exceptionOrNull() as ApiException).status)
      else assertTrue(result.getOrThrow())
      assertEquals(7, server.requestCount)
      repeat(5) { server.takeRequest() }
      val first = server.takeRequest()
      val second = server.takeRequest()
      assertEquals(first.path, second.path)
      assertEquals(first.body.readUtf8(), second.body.readUtf8())
    }
  }

  @Test fun invalidOriginalIsRejectedBeforeCancel() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody(queuedOriginal.replace("AAA=", "invalid!")))
      val error = runCatching { api(server).updateQueue("ses_1", "msg_9", QueueAction.Edit("new @image")) }.exceptionOrNull()
      assertEquals(422, (error as ApiException).status)
      assertEquals(1, server.requestCount)
    }
  }

  @Test fun missingReceiptRequiresFullContentInInboxOrHistory() = runBlocking {
    for (inHistory in listOf(false, true)) {
      for (differentBytes in listOf(false, true)) MockWebServer().use { server ->
        val edit = QueueAction.Edit("new @image")
        val original = JSONObject(queuedOriginal).arr("data").getJSONObject(0)
        val payload = original.getJSONObject("payload")
        payload.put("text", "context new @image")
        payload.getJSONObject("metadata").put("displayText", edit.text)
        if (differentBytes) payload.getJSONArray("files").getJSONObject(0).put("data", "AAE=")
        original.put("id", edit.replacementId)
        server.queueConfirmedCancellation()
        server.enqueue(MockResponse().setBody("""{"data":{}}"""))
        if (inHistory) {
          server.enqueue(MockResponse().setBody("""{"data":[]}"""))
          payload.put("id", edit.replacementId).put("type", "user")
          server.enqueue(MockResponse().setBody(JSONObject().put("data", payload).toString()))
        } else {
          server.enqueue(MockResponse().setBody("""{"data":[$original]}"""))
        }
        val result = runCatching { api(server).updateQueue("ses_1", "msg_9", edit) }
        if (differentBytes) assertEquals("delivery/unknown", (result.exceptionOrNull() as ApiException).code)
        else assertTrue(result.getOrThrow())
        assertEquals(if (inHistory) 8 else 7, server.requestCount)
      }
    }
  }

  private fun MockWebServer.queueConfirmedCancellation(original: String = queuedOriginal) {
    enqueue(MockResponse().setBody(original))
    enqueue(noOriginalMessage())
    enqueue(MockResponse().setResponseCode(204))
    enqueue(MockResponse().setBody("""{"data":[]}"""))
    enqueue(noOriginalMessage())
  }

  private fun noOriginalMessage() = MockResponse().setResponseCode(404).setBody(
    """{"_tag":"MessageNotFoundError","sessionID":"ses_1","messageID":"msg_9","message":"message not found"}"""
  )

  private fun queueReceipt(edit: QueueAction.Edit) = MockResponse().setBody(
    """{"data":{"id":"${edit.replacementId}","sessionID":"ses_1","type":"user","delivery":"queue","time":{"created":2},
      "payload":{"text":"context new @image"}}}"""
  )

  private val queuedFileReference: String get() = queuedOriginal.replace(
    """{"type":"inline"}""", """{"type":"uri","uri":"file:///repo/a.png"}"""
  )

  private val queuedOriginal = """
    {"data":[{"id":"msg_9","sessionID":"ses_1","type":"user","delivery":"queue","time":{"created":1},
      "payload":{"text":"context old @image",
        "metadata":{"displayText":"old @image","agent":"build","model":{"providerID":"openai","modelID":"model"}},
        "files":[{"data":"AAA=","mime":"image/png","source":{"type":"inline"},"name":"a.png",
          "mention":{"start":4,"end":10,"text":"@image"}}],
        "agents":[{"name":"repo"}],"skills":[{"id":"skill_x","name":"skill","text":"skill contents"}]}}]}
  """.trimIndent()

}
