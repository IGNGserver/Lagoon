package com.igng.opencode.lagoon.core

import android.content.ContextWrapper
import android.content.SharedPreferences
import java.lang.reflect.Proxy
import java.util.concurrent.TimeUnit
import kotlin.coroutines.Continuation
import kotlin.coroutines.intrinsics.COROUTINE_SUSPENDED
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlin.coroutines.suspendCoroutine
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import okhttp3.mockwebserver.*
import org.junit.Assert.*
import org.junit.Test

/** Exercise actual Controller operations across delayed responses and context switches. */
class ControllerRegressionTest {
  private fun put(target: Any, name: String, value: Any?) {
    target.javaClass.getDeclaredField(name).apply { isAccessible = true }.set(target, value)
  }
  private fun preferences(): SharedPreferences {
    val data = mutableMapOf<String, Any?>()
    val editor = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) { proxy, method, args ->
      when {
        method.name.startsWith("put") -> { if (args!![1] == null) data.remove(args[0] as String) else data[args[0] as String] = args[1]; proxy }
        method.name == "remove" -> { data.remove(args!![0]); proxy }
        method.name == "clear" -> { data.clear(); proxy }
        method.name == "commit" -> true
        else -> null
      }
    }
    return Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, method, args ->
      when(method.name) {
        "edit" -> editor
        "getAll" -> data.toMap()
        "contains" -> data.containsKey(args!![0])
        "getString", "getBoolean", "getInt", "getLong", "getFloat", "getStringSet" -> data[args!![0]] ?: args[1]
        else -> null
      }
    } as SharedPreferences
  }
  private val context = object: ContextWrapper(null) {
    private val stores = mutableMapOf<String, SharedPreferences>()
    override fun getSharedPreferences(name: String, mode: Int) = stores.getOrPut(name) { preferences() }
  }
  private fun controller(api: HarnessClient, initial: LagoonState): Pair<LagoonController, MutableStateFlow<LagoonState>> {
    val unsafeClass = Class.forName("sun.misc.Unsafe")
    val unsafe = unsafeClass.getDeclaredField("theUnsafe").apply { isAccessible = true }.get(null)
    val c = unsafeClass.getMethod("allocateInstance", Class::class.java).invoke(unsafe, LagoonController::class.java) as LagoonController
    val mutable = MutableStateFlow(initial)
    put(c,"mutable", mutable); put(c,"state",mutable); put(c,"generation",1); put(c,"api",api)
    put(c,"operationScope",CoroutineScope(SupervisorJob()+Dispatchers.Unconfined))
    put(c,"scope",CoroutineScope(Job().apply { cancel() }+Dispatchers.Default))
    val savedStore = ServerStore(preferences(), preferences(), { it }, { it }) {
      mutable.value.profiles.ifEmpty { listOfNotNull(mutable.value.serverId?.let { ServerProfile(it, it, "https://fixture.invalid") }) }
    }
    put(c,"store",savedStore);put(c,"cache",OfflineCache(context.getSharedPreferences("cache",0),{it},{it}));put(c,"sendMutex",kotlinx.coroutines.sync.Mutex()); put(c,"referenceMutex",kotlinx.coroutines.sync.Mutex()); put(c,"monitorStart",MonitorStartRequest()); put(c,"draftWrites",mutableMapOf<String,Job>()); put(c,"attentionJobs",mutableMapOf<String,Job>()); put(c,"waitingEventSeqAt",mutableMapOf<String,Long>())
    put(c, "resolvedPermissions", linkedSetOf<String>()); put(c,"directoryHealth",DirectoryHealth())
    put(c, "connectTrace", ConnectTrace()); put(c, "openTrace", ConnectTrace()); put(c, "transcriptMemory", TranscriptMemory()); put(c, "queuedSends", mutableListOf<Any>())
    put(c, "storeDispatcher", Dispatchers.IO.limitedParallelism(1))
    put(c, "persistedTasks", HashMap<String, Any>())
    return c to mutable
  }
  private fun api(s:MockWebServer) = OpenCodeApi(ServerProfile("server","Server",s.url("/").toString(),allowCleartext=true), "fixture")
  private val mutationDocument = """{"paths":{
    "/api/session/{id}/revert/stage":{"post":{"requestBody":{"content":{"application/json":{"schema":{"properties":{"messageID":{"type":"string"}}}}}}}},
    "/api/session/{id}/revert":{"delete":{}},
    "/api/session/{id}/fork":{"post":{}},
    "/api/session/{id}/view":{"post":{"requestBody":{"content":{"application/json":{"schema":{"properties":{"idle":{"type":"number"}}}}}}}}
  }}"""
  private suspend fun mutationReadyApi(server: MockWebServer): OpenCodeApi {
    server.enqueue(MockResponse().setBody(mutationDocument))
    return api(server).also {
      assertTrue(it.discoverCapabilities().documented)
      assertEquals("/openapi.json", server.takeRequest(2, TimeUnit.SECONDS)?.path)
    }
  }
  private suspend fun refresh(c:LagoonController, controlOnly:Boolean = true) = suspendCoroutine<Unit> { cont ->
    try {
      val m = LagoonController::class.java.getDeclaredMethod("loadAll", Int::class.javaPrimitiveType, Boolean::class.javaPrimitiveType, Boolean::class.javaPrimitiveType, Continuation::class.java).apply{isAccessible=true}
      val result=m.invoke(c,1,controlOnly,true,cont)
      if(result !== COROUTINE_SUSPENDED) cont.resume(Unit)
    }catch(e:Throwable){cont.resumeWithException(e.cause?:e)}
  }
  private suspend fun readTranscript(c: LagoonController, client: HarnessClient, session: Session) = suspendCoroutine<Unit> { continuation ->
    try {
      val method = LagoonController::class.java.getDeclaredMethod("loadSession", Session::class.java, Boolean::class.javaPrimitiveType,
        Int::class.javaPrimitiveType, HarnessClient::class.java, Continuation::class.java).apply { isAccessible = true }
      val result = method.invoke(c, session, false, 1, client, continuation)
      if (result !== COROUTINE_SUSPENDED) continuation.resume(Unit)
    } catch (error: Throwable) { continuation.resumeWithException(error.cause ?: error) }
  }

  private fun viewing(c: LagoonController, server: String, session: String, foreground: Boolean = true) {
    put(c, "foreground", foreground); c.conversationVisible(server, session, true)
  }

  @Test fun openingASessionClearsEveryUnreadResultImmediately() {
    val session = Session("s", "/repo", "Title", 1)
    val now = System.currentTimeMillis()
    val store = ServerStore(memoryPreferences(), memoryPreferences(), { it }, { it })
    val notices = listOf(SessionNotice("first", "s", now, false), SessionNotice("second", "s", now + 1, true), SessionNotice("other", "o", now, false))
      .fold(emptyList<SessionNotice>()) { _, notice -> store.rememberNotice("server", notice) }
    val (controller, state) = controller(api(MockWebServer()), LagoonState(serverId = "server", connected = true, sessions = listOf(session), sessionId = "s", notices = notices))
    put(controller, "store", store)
    // Official MarkSessionNotificationsViewed: no transcript round trip is required.
    viewing(controller, "server", "s")
    assertTrue(state.value.notices.filter { it.sessionId == "s" }.all { it.viewed })
    assertFalse(state.value.notices.single { it.sessionId == "o" }.viewed)
    assertTrue(store.sessionNotices("server").filter { it.sessionId == "s" }.all { it.viewed })
    assertEquals(SessionStatus.NONE, state.value.sessionStatus(session))
    // Only the other session's unread result is still counted on the island.
    assertEquals(1, state.value.summary.completed)
    assertEquals(0, state.value.summary.failed)
  }

  @Test fun aConversationLeftOpenInTheBackgroundDoesNotReadNewResults() {
    val session = Session("s", "/repo", "Title", 1)
    val notice = SessionNotice("result", "s", System.currentTimeMillis(), false)
    val (controller, state) = controller(api(MockWebServer()), LagoonState(serverId = "server", connected = true, sessions = listOf(session), sessionId = "s", notices = listOf(notice)))
    viewing(controller, "server", "s", foreground = false)
    assertFalse(state.value.notices.single().viewed)
    assertEquals(SessionStatus.COMPLETED, state.value.sessionStatus(session))
  }

  @Test fun markingAllReadClearsTheLocalLedgerButKeepsLiveTasksRunning() {
    val profile = ServerProfile("server", "Server", "https://server.example")
    val session = Session("s", "/repo", "Title", 1)
    val now = System.currentTimeMillis()
    val store = ServerStore(memoryPreferences(), memoryPreferences(), { it }, { it })
    val notices = listOf(SessionNotice("first", "s", now, false), SessionNotice("second", "other", now + 1, true))
      .fold(emptyList<SessionNotice>()) { _, notice -> store.rememberNotice("server", notice) }
    val (controller, state) = controller(api(MockWebServer()), LagoonState(profiles = listOf(profile),
      serverId = "server", connected = true, sessions = listOf(session), notices = notices,
      tasks = mapOf("s" to TaskState("s", TaskPhase.THINKING, since = now))))
    put(controller, "store", store)
    put(controller, "allSnapshots", mutableMapOf<String, ServerOverviewSnapshot>())
    controller.markAllRead()
    assertTrue(state.value.notices.all { it.viewed })
    assertTrue(store.sessionNotices("server").all { it.viewed })
    assertEquals(0, state.value.summary.completed)
    assertEquals(0, state.value.summary.failed)
    assertEquals(1, state.value.summary.running)
    assertEquals("已将 2 个会话标记为已读", state.value.message)
  }

  @Test fun markingAllReadCoversEveryProjectedServerInAllMode() {
    val profileA = ServerProfile("a", "A", "https://a.example")
    val profileB = ServerProfile("b", "B", "https://b.example")
    val now = System.currentTimeMillis()
    val store = ServerStore(memoryPreferences(), memoryPreferences(), { it }, { it })
    val aNotices = listOf(SessionNotice("a1", "sa", now, false), SessionNotice("a2", "sa2", now + 1, true))
      .fold(emptyList<SessionNotice>()) { _, notice -> store.rememberNotice("a", notice) }
    val bNotices = listOf(SessionNotice("b1", "sb", now, false))
      .fold(emptyList<SessionNotice>()) { _, notice -> store.rememberNotice("b", notice) }
    val aSnapshot = ServerOverviewSnapshot("a", profileA, connected = true,
      sessions = listOf(Session("sa", "/repo", "A", 1)), notices = aNotices)
    val bSnapshot = ServerOverviewSnapshot("b", profileB, connected = true,
      sessions = listOf(Session("sb", "/repo", "B", 1)), notices = bNotices)
    val (controller, state) = controller(api(MockWebServer()), LagoonState(profiles = listOf(profileA, profileB),
      serverId = "a", homeServerId = "a", allServers = true, connected = true,
      sessions = aSnapshot.sessions, notices = aNotices,
      allServerSnapshots = mapOf("a" to aSnapshot, "b" to bSnapshot)))
    put(controller, "store", store)
    put(controller, "allSnapshots", linkedMapOf("a" to aSnapshot, "b" to bSnapshot))
    controller.markAllRead()
    assertTrue(state.value.notices.all { it.viewed })
    assertTrue(state.value.allServerSnapshots.getValue("a").notices.all { it.viewed })
    assertTrue(state.value.allServerSnapshots.getValue("b").notices.all { it.viewed })
    assertTrue(store.sessionNotices("a").all { it.viewed })
    assertTrue(store.sessionNotices("b").all { it.viewed })
  }

  @Test fun serverReadPostsTheExactIdleAndLeavesLocalUnreadAlone() = runBlocking {
    MockWebServer().use { server ->
      val paths = java.util.Collections.synchronizedList(mutableListOf<String>())
      val bodies = java.util.Collections.synchronizedList(mutableListOf<String>())
      server.dispatcher = object : Dispatcher() {
        override fun dispatch(request: RecordedRequest): MockResponse {
          paths += request.path.orEmpty()
          if (request.path == "/openapi.json") return MockResponse().setBody(mutationDocument)
          if (request.path == "/api/session/s/view") {
            bodies += request.body.readUtf8()
            return MockResponse().setResponseCode(200).setBody("{}")
          }
          return MockResponse().setResponseCode(404)
        }
      }
      val profile = ServerProfile("server", "Server", server.url("/").toString(), allowCleartext = true)
      val session = Session("s", "/repo", "Title", 1, idle = 100, viewed = 10)
      val notice = SessionNotice("n", "s", System.currentTimeMillis(), false)
      val client = OpenCodeApi(profile, "fixture")
      assertTrue(client.discoverCapabilities().sessionView != null)
      paths.clear()
      val (controller, state) = controller(client,
        LagoonState(profiles = listOf(profile), serverId = "server", connected = true,
          sessions = listOf(session), notices = listOf(notice), capabilities = ApiCapabilities.BASELINE))
      put(controller, "allSnapshots", mutableMapOf<String, ServerOverviewSnapshot>())
      controller.markServerRead()
      val job = controller.javaClass.getDeclaredField("serverReadJob").apply { isAccessible = true }.get(controller) as Job?
      requireNotNull(job).join()
      assertEquals(100L, state.value.sessions.single().viewed)
      assertFalse("服务端已读是独立动作，不得顺带清掉本机未读", state.value.notices.single().viewed)
      assertEquals(listOf("/api/session/s/view"), paths)
      assertTrue(bodies.single().contains("\"idle\":100"))
      assertFalse(state.value.serverReadPending)
    }
  }

  private fun v2Server(paths: MutableList<String>, sessionsBody: () -> String, active: () -> String, sessionBody: (String) -> String? = { null }): Dispatcher = object : Dispatcher() {
    override fun dispatch(request: RecordedRequest): MockResponse {
      // MockWebServer calls a dispatcher from several request threads; the first round fans out
      // five reads at once, so a plain ArrayList here corrupts under CI timing.
      synchronized(paths) { paths += request.path.orEmpty() }
      val path = request.requestUrl!!.encodedPath
      sessionBody(path)?.let { return MockResponse().setBody(it) }
      val body = when (path) {
        "/openapi.json" -> return MockResponse().setResponseCode(404)
        "/api/info" -> """{"version":"2.0.22"}"""
        // The published V2 contract returns Project[] as a bare array.
        "/api/project" -> """[{"id":"p","canonical":"/repo","sandboxes":["/trees/task"],"name":"Project","time":{"created":1,"updated":1,"active":1}}]"""
        "/api/session" -> sessionsBody()
        "/api/session/active" -> active()
        else -> """{"data":[]}"""
      }
      return MockResponse().setBody(body)
    }
  }

  @Test fun aRunThisDeviceSawEndWhileEventsWereMissedBecomesOneUnreadResult() = runBlocking {
    MockWebServer().use { server ->
      val paths = java.util.Collections.synchronizedList(mutableListOf<String>())
      // The finished worktree session has dropped out of the first page and out of the active list;
      // its authoritative re-read reports outcome/time.idle, which settles the run.
      server.dispatcher = v2Server(paths, { """{"data":[{"id":"old","projectID":"p","location":{"directory":"/repo"},"time":{"created":1,"updated":1}}],"cursor":{}}""" }, { """{"data":{}}""" },
        { path -> if (path == "/api/session/root") """{"data":{"id":"root","projectID":"p","outcome":"succeeded","location":{"directory":"/trees/task"},"time":{"created":1,"updated":200,"idle":200}}}""" else null })
      val root = Session("root", "/trees/task", "Worktree task", 50, projectId = "p")
      val (controller, state) = controller(api(server), LagoonState(serverId = "server", connected = true, sessions = listOf(root),
        tasks = mapOf("root" to TaskState("root", TaskPhase.TOOL, since = 100, activeAt = 150))))
      refresh(controller, controlOnly = false)
      assertTrue("a session seen running must not vanish when it finishes", state.value.sessions.any { it.id == "root" })
      assertEquals(SessionStatus.COMPLETED, state.value.sessionStatus(root))
      assertEquals(1, state.value.summary.completed)
      assertEquals(1, state.value.notices.size)
      refresh(controller, controlOnly = false)
      refresh(controller, controlOnly = true)
      assertEquals("reconciliation must not duplicate the result", 1, state.value.notices.size)
      assertNull("a finished run is not kept as a permanent phase", state.value.tasks["root"])
      assertTrue("an unread result keeps its session listed", state.value.sessions.any { it.id == "root" })
    }
  }

  @Test fun historicalAndInterruptedSessionsNeverGetACompletedMark() = runBlocking {
    MockWebServer().use { server ->
      val paths = java.util.Collections.synchronizedList(mutableListOf<String>())
      server.dispatcher = v2Server(paths, { """{"data":[
        {"id":"done","projectID":"p","outcome":"succeeded","location":{"directory":"/repo"},"time":{"created":1,"updated":9,"idle":9}},
        {"id":"stopped","projectID":"p","outcome":"interrupted","location":{"directory":"/repo"},"time":{"created":1,"updated":8,"idle":8}}],"cursor":{}}""" }, { """{"data":{}}""" })
      val (controller, state) = controller(api(server), LagoonState(serverId = "server", connected = true,
        tasks = mapOf("stopped" to TaskState("stopped", TaskPhase.THINKING, since = 5, activeAt = 6))))
      refresh(controller, controlOnly = false)
      assertTrue(state.value.notices.isEmpty())
      assertTrue(state.value.sessions.all { state.value.sessionStatus(it) == SessionStatus.NONE })
      assertTrue(state.value.summary.isEmpty)
    }
  }

  @Test fun aChildRunDoesNotMakeItsRootRunningAndTheRootResultRemainsUnread() = runBlocking {
    MockWebServer().use { server ->
      val paths = java.util.Collections.synchronizedList(mutableListOf<String>())
      server.dispatcher = v2Server(paths,
        { """{"data":[{"id":"root","projectID":"p","outcome":"succeeded","location":{"directory":"/repo"},"time":{"created":1,"updated":20,"idle":20}}],"cursor":{}}""" },
        { """{"data":{"child":{"type":"running"}}}""" },
        { path -> if (path == "/api/session/child") """{"data":{"id":"child","projectID":"p","parentID":"root","location":{"directory":"/repo"},"time":{"created":1,"updated":30}}}""" else null })
      val root = Session("root", "/repo", "Root", 20, projectId = "p", idle = 20, outcome = "succeeded")
      val child = Session("child", "/repo", "Child", 20, parentId = "root", projectId = "p")
      val (controller, state) = controller(api(server), LagoonState(serverId = "server", connected = true,
        sessions = listOf(root, child), knownParents = mapOf("child" to "root"),
        tasks = mapOf("root" to TaskState("root", TaskPhase.THINKING, since = 10, activeAt = 10),
          "child" to TaskState("child", TaskPhase.THINKING, since = 11))))
      refresh(controller, controlOnly = true)
      assertTrue("the child is still running", state.value.tasks["child"]?.active == true)
      assertEquals("the root's own execution is finished", SessionStatus.COMPLETED, state.value.sessionStatus(root))
      assertEquals(0, state.value.summary.running)
      assertEquals(1, state.value.summary.completed)
      assertTrue(state.value.backgroundRunning.contains("root"))
      assertEquals(listOf("root"), state.value.notices.map { it.sessionId })
    }
  }

  @Test fun aDerivedSubagentWithoutAServerBaselineSettlesOnceItsSessionIsIdle() = runBlocking {
    MockWebServer().use { server ->
      val paths = java.util.Collections.synchronizedList(mutableListOf<String>())
      server.dispatcher = v2Server(paths,
        { """{"data":[{"id":"root","projectID":"p","location":{"directory":"/repo"},"time":{"created":1,"updated":200,"idle":200}}],"cursor":{}}""" },
        { """{"data":{}}""" },
        { path -> when (path) {
          "/api/session/root" -> """{"data":{"id":"root","projectID":"p","outcome":"succeeded","location":{"directory":"/repo"},"time":{"created":1,"updated":200,"idle":200}}}"""
          "/api/session/child" -> """{"data":{"id":"child","projectID":"p","parentID":"root","outcome":"succeeded","location":{"directory":"/repo"},"time":{"created":1,"updated":210,"idle":210}}}"""
          else -> null
        } })
      val root = Session("root", "/repo", "Root", 200, projectId = "p", idle = 200, outcome = "succeeded")
      // 子代理任务来自父会话的工具结果：没有服务端时间基线（activeAt = -1），旧实现让它永远收不了尾。
      val child = Session("child", "/repo", "Child", 210, parentId = "root", projectId = "p", idle = 210, outcome = "succeeded")
      val (controller, state) = controller(api(server), LagoonState(serverId = "server", connected = true,
        sessions = listOf(root, child), knownParents = mapOf("child" to "root"),
        tasks = mapOf(
          "root" to TaskState("root", TaskPhase.THINKING, TaskState.RUNNING_DETAIL, since = 100, activeAt = 150),
          "child" to TaskState("child", TaskPhase.SUBAGENT, since = 110, activeAt = -1))))
      refresh(controller, controlOnly = true)
      assertFalse("子会话已结束，派生任务不能再算后台工作", state.value.tasks["child"]?.active == true)
      assertFalse("根会话必须按服务端结局收尾", state.value.tasks["root"]?.active == true)
      assertEquals(SessionStatus.COMPLETED, state.value.sessionStatus(root))
      assertEquals(0, state.value.summary.running)
      assertEquals(1, state.value.summary.completed)
    }
  }

  @Test fun aShellExitDuringAnOlderReadCannotResurrectTheJob() = runBlocking {
    MockWebServer().use { server ->
      val reading = java.util.concurrent.CountDownLatch(1)
      var oldRead = true
      val base = v2Server(mutableListOf(),
        { """{"data":[{"id":"root","location":{"directory":"/repo"},"outcome":"succeeded","time":{"updated":200,"idle":200}}],"cursor":{}}""" },
        { """{"data":{}}""" })
      server.dispatcher = object : Dispatcher() {
        override fun dispatch(request: RecordedRequest): MockResponse {
          if (request.requestUrl!!.encodedPath != "/api/shell") return base.dispatch(request)
          return if (oldRead) {
            reading.countDown()
            MockResponse().setBody("""{"data":[{"id":"sh","status":"running","metadata":{"sessionID":"root"},"time":{"started":100}}]}""")
              .setBodyDelay(350, TimeUnit.MILLISECONDS)
          } else MockResponse().setBody("""{"data":[]}""")
        }
      }
      val root = Session("root", "/repo", "Root", 200, idle = 200, outcome = "succeeded")
      val job = ShellJob("sh", "root", "sleep", 100, "/repo")
      val (controller, state) = controller(api(server), LagoonState(serverId = "server", connected = true,
        sessions = listOf(root), tasks = mapOf("root" to TaskState("root", TaskPhase.THINKING, since = 100)), shells = mapOf("sh" to job)))
      val pending = async { refresh(controller, controlOnly = false) }
      assertTrue(withContext(Dispatchers.IO) { reading.await(5, TimeUnit.SECONDS) })
      LagoonController::class.java.getDeclaredMethod("handleEvent", ServerEvent::class.java).apply { isAccessible = true }
        .invoke(controller, ServerEvent("exit", "/repo", "shell.exited", org.json.JSONObject().put("id", "sh"), 210))
      pending.await()
      assertTrue("旧的 shell HTTP 响应不能覆盖更新的退出事件", state.value.shells.isEmpty())
      oldRead = false
      refresh(controller, controlOnly = false)
      assertFalse(state.value.tasks["root"]?.active == true)
    }
  }

  @Test fun aRunningShellDoesNotKeepTheRootExecutionAlive() = runBlocking {
    MockWebServer().use { server ->
      val base = v2Server(mutableListOf(),
        { """{"data":[{"id":"root","location":{"directory":"/repo"},"outcome":"succeeded","time":{"updated":200,"idle":200}}],"cursor":{}}""" },
        { """{"data":{}}""" })
      server.dispatcher = object : Dispatcher() {
        override fun dispatch(request: RecordedRequest): MockResponse =
          if (request.requestUrl!!.encodedPath == "/api/shell")
            MockResponse().setBody("""{"data":[{"id":"sh","status":"running","command":"sleep","metadata":{"sessionID":"root"},"time":{"started":100}}]}""")
          else base.dispatch(request)
      }
      val root = Session("root", "/repo", "Root", 200, idle = 200, outcome = "succeeded")
      val (controller, state) = controller(api(server), LagoonState(serverId = "server", connected = true,
        sessions = listOf(root),
        tasks = mapOf("root" to TaskState("root", TaskPhase.THINKING, since = 100, activeAt = 100)),
        shells = mapOf("sh" to ShellJob("sh", "root", "sleep", 100, "/repo"))))
      refresh(controller, controlOnly = true)
      assertFalse("the root settled even though the shell is still running", state.value.tasks["root"]?.active == true)
      assertTrue(state.value.backgroundRunning.contains("root"))
      assertEquals(1, state.value.summary.completed)
      assertEquals(0, state.value.summary.running)
    }
  }

  @Test fun supportedIdleAndErrorEventsAlsoFenceOlderForegroundReads() = runBlocking {
    listOf("session.error", "session.idle", "session.status").forEach { type -> MockWebServer().use { server ->
      val reading = java.util.concurrent.CountDownLatch(1)
      val base = v2Server(mutableListOf(),
        { """{"data":[{"id":"root","location":{"directory":"/repo"},"time":{"updated":200,"idle":200}}],"cursor":{}}""" },
        { """{"data":{}}""" })
      server.dispatcher = object : Dispatcher() {
        override fun dispatch(request: RecordedRequest): MockResponse {
          if (request.requestUrl!!.encodedPath != "/api/session/active") return base.dispatch(request)
          reading.countDown()
          return MockResponse().setBody("""{"data":{"root":{"type":"running"}}}""").setBodyDelay(300, TimeUnit.MILLISECONDS)
        }
      }
      val (controller, state) = controller(api(server), LagoonState(serverId = "server", connected = true,
        sessions = listOf(Session("root", "/repo", "Root", 200)),
        tasks = mapOf("root" to TaskState("root", TaskPhase.THINKING, since = 100))))
      val pending = async { refresh(controller, controlOnly = false) }
      assertTrue(withContext(Dispatchers.IO) { reading.await(5, TimeUnit.SECONDS) })
      val props = org.json.JSONObject().put("sessionID", "root").put("status", org.json.JSONObject().put("type", "idle"))
      LagoonController::class.java.getDeclaredMethod("handleEvent", ServerEvent::class.java).apply { isAccessible = true }
        .invoke(controller, ServerEvent(type, "/repo", type, props, 210))
      pending.await()
      assertFalse("$type 不能被旧的前台读取覆盖", state.value.tasks.getValue("root").active)
    } }
  }

  @Test fun questionsOnInactiveUnselectedSessionsAreVerifiedByTheirOwnLocation() = runBlocking {
    listOf(false, true).forEach { formsSucceed -> MockWebServer().use { server ->
      val formReads = java.util.concurrent.atomic.AtomicInteger()
      val base = v2Server(mutableListOf(),
        { """{"data":[{"id":"root","location":{"directory":"/repo"},"time":{"updated":200,"idle":200}}],"cursor":{}}""" },
        { """{"data":{}}""" })
      server.dispatcher = object : Dispatcher() {
        override fun dispatch(request: RecordedRequest): MockResponse {
          if (request.requestUrl!!.encodedPath != "/api/form") return base.dispatch(request)
          formReads.incrementAndGet()
          return if (formsSucceed) MockResponse().setBody("""{"data":[]}""") else MockResponse().setResponseCode(500)
        }
      }
      val owner = Session("owner", "/other", "Other", 1)
      val question = QuestionRequest("q", "owner", "/other", emptyList())
      val (controller, state) = controller(api(server), LagoonState(serverId = "server", connected = true,
        sessions = listOf(Session("root", "/repo", "Root", 200), owner), questions = listOf(question)))
      refresh(controller)
      assertTrue("非当前会话的表单目录也必须核实", formReads.get() > 0)
      assertEquals(if (formsSucceed) emptyList<QuestionRequest>() else listOf(question), state.value.questions)
    } }
  }

  @Test fun aConfirmedDeletedChildIsRemovedFromMemoryAndTheTaskLedger() = runBlocking {
    MockWebServer().use { server ->
      val base = v2Server(mutableListOf(),
        { """{"data":[{"id":"root","location":{"directory":"/repo"},"outcome":"succeeded","time":{"updated":200,"idle":200}}],"cursor":{}}""" },
        { """{"data":{}}""" })
      server.dispatcher = object : Dispatcher() {
        override fun dispatch(request: RecordedRequest) = if (request.requestUrl!!.encodedPath == "/api/session/child")
          MockResponse().setResponseCode(404) else base.dispatch(request)
      }
      val child = TaskState("child", TaskPhase.SUBAGENT, since = 100)
      val store = ServerStore(memoryPreferences(), memoryPreferences(), { it }, { it })
      store.rememberTask("server", child, "root")
      val (controller, state) = controller(api(server), LagoonState(serverId = "server", connected = true,
        sessions = listOf(Session("root", "/repo", "Root", 200), Session("child", "/repo", "Child", 1, parentId = "root")),
        knownParents = mapOf("child" to "root"), tasks = mapOf("child" to child,
          "root" to TaskState("root", TaskPhase.THINKING, since = 100))))
      put(controller, "store", store)
      refresh(controller)
      assertNull(state.value.tasks["child"])
      assertNull(store.taskStates("server")["child"])
      assertFalse(state.value.tasks["root"]?.active == true)
      assertTrue(state.value.sessions.none { it.id == "child" })
      refresh(controller)
      assertFalse("二次对账也不能从持久化记录复活", state.value.tasks["root"]?.active == true)
    }
  }

  @Test fun staleTranscriptBackgroundMetadataCannotKeepAFinishedRootRunning() = runBlocking {
    MockWebServer().use { server ->
      var listChild = true
      server.dispatcher = object : Dispatcher() {
        override fun dispatch(request: RecordedRequest): MockResponse {
          val url = request.requestUrl!!
          val path = url.encodedPath
          val body = when {
            path == "/openapi.json" -> return MockResponse().setResponseCode(404)
            path == "/api/info" -> """{"version":"2.0.22"}"""
            path == "/api/project" -> "[]"
            path == "/api/session/active" -> """{"data":{}}"""
            path == "/api/session" && url.queryParameter("parentID") == "root" ->
              if (listChild) """{"data":[{"id":"child","projectID":"p","parentID":"root","location":{"directory":"/repo"},"time":{"created":1,"updated":210,"idle":210}}],"cursor":{}}"""
              else """{"data":[],"cursor":{}}"""
            path == "/api/session" -> """{"data":[{"id":"root","projectID":"p","outcome":"succeeded","location":{"directory":"/repo"},"time":{"created":1,"updated":200,"idle":200}}],"cursor":{}}"""
            path == "/api/session/root" -> """{"data":{"id":"root","projectID":"p","outcome":"succeeded","location":{"directory":"/repo"},"time":{"created":1,"updated":200,"idle":200}}}"""
            path == "/api/session/child" -> """{"data":{"id":"child","projectID":"p","parentID":"root","location":{"directory":"/repo"},"time":{"created":1,"updated":210,"idle":210}}}"""
            path == "/api/session/root/message" ->
              """{"data":[{"id":"m","type":"assistant","time":{"created":100},"agent":"build","content":[{"type":"tool","id":"p","name":"task","state":{"status":"completed","metadata":{"status":"running","sessionID":"child"}}}]}],"cursor":{}}"""
            else -> """{"data":[]}"""
          }
          return MockResponse().setBody(body)
        }
      }
      val messages = listOf(Message("m", "assistant", 100, listOf(
        MessagePart("p", "tool", tool = "task", target = "child", background = true))))
      val (controller, state) = controller(api(server), LagoonState(serverId = "server", connected = true,
        sessionId = "root", messages = messages))
      // 历史消息只发现待核实的身份，不能先创建虚假的运行态。
      refresh(controller, controlOnly = true)
      assertFalse(state.value.tasks["root"]?.active == true)
      // 第二次对账拿到子会话的权威状态（active 为空、time.idle 已写入），必须收尾且不再被旧消息复活。
      refresh(controller, controlOnly = true)
      assertFalse("根会话不能在服务端已完成后继续显示后台运行", state.value.tasks["root"]?.active == true)
      assertEquals(SessionStatus.NONE, state.value.sessionStatus(state.value.sessions.first { it.id == "root" }))
      assertEquals(0, state.value.summary.running)
      // 子会话不再出现在目录里也必须记住它已收尾：仅靠旧 transcript 的静态元数据不能把它重新派生。
      listChild = false
      refresh(controller, controlOnly = true)
      assertFalse(state.value.tasks["root"]?.active == true)
      assertEquals(0, state.value.summary.running)
    }
  }

  @Test fun reconciliationRecoversAnActiveChildFromTheRootListingAndDoesNotTrustAStaleRootRun() = runBlocking {
    MockWebServer().use { server ->
      server.dispatcher = object : Dispatcher() {
        override fun dispatch(request: RecordedRequest): MockResponse {
          val url = request.requestUrl!!
          return when (url.encodedPath) {
            "/openapi.json" -> MockResponse().setResponseCode(404)
            "/api/info" -> MockResponse().setBody("""{"version":"2.0.22"}""")
            "/api/session/active" -> MockResponse().setBody("""{"data":{"child":{"type":"running"}}}""")
            "/api/session/child" -> MockResponse().setResponseCode(404)
            "/api/session" -> if (url.queryParameter("parentID") == "root")
              MockResponse().setBody("""{"data":[{"id":"child","parentID":"root","location":{"directory":"/repo"},"time":{"created":1,"updated":20}}],"cursor":{}}""")
            else MockResponse().setBody("""{"data":[{"id":"root","location":{"directory":"/repo"},"outcome":"succeeded","time":{"created":1,"updated":20,"idle":20}}],"cursor":{}}""")
            else -> MockResponse().setBody("""{"data":[]}""")
          }
        }
      }
      val root = Session("root", "/repo", "Root", 20, idle = 20, outcome = "succeeded")
      val (controller, state) = controller(api(server), LagoonState(serverId = "server", connected = true,
        projects = listOf(Project("p", "/repo", "Repo")), sessions = listOf(root),
        tasks = mapOf("root" to TaskState("root", TaskPhase.THINKING, since = 10, activeAt = 10))))
      refresh(controller, controlOnly = false)

      assertEquals("root", state.value.parents["child"])
      assertTrue(state.value.tasks["child"]?.active == true)
      assertTrue(state.value.backgroundRunning.contains("root"))
      assertNotEquals(SessionStatus.RUNNING, state.value.sessionStatus(root))
    }
  }

  @Test fun nativeCatalogIncludesWorktreesWithoutNarrowingToTheSelectedProject() = runBlocking {
    MockWebServer().use { server ->
      val paths = java.util.Collections.synchronizedList(mutableListOf<String>())
      server.dispatcher = object : Dispatcher() { override fun dispatch(request: RecordedRequest): MockResponse {
        paths += request.path.orEmpty()
        val body = when (request.requestUrl!!.encodedPath) {
          "/openapi.json" -> return MockResponse().setResponseCode(404)
          "/api/info" -> """{"version":"2.0.22"}"""
          "/api/project" -> """{"data":[{"id":"p","canonical":"/repo","sandboxes":["/trees/task"],"name":"Project"},{"id":"q","canonical":"/other","name":"Other"}]}"""
          "/api/session" -> {
            assertNull(request.requestUrl!!.queryParameter("directory"))
            assertEquals("null", request.requestUrl!!.queryParameter("parentID"))
            """{"data":[{"id":"tree","projectID":"p","title":"Server title","location":{"directory":"/trees/task"},"time":{"updated":20}},{"id":"other","projectID":"q","title":"Other session","location":{"directory":"/other"},"time":{"updated":10}}],"cursor":{}}"""
          }
          "/api/session/active" -> """{"data":{}}"""
          else -> """{"data":[]}"""
        }
        return MockResponse().setBody(body)
      } }
      val (controller, state) = controller(api(server), LagoonState(serverId = "server", projectId = "q"))
      // Projects are device-local now: register the two server directories before refreshing.
      val store = LagoonController::class.java.getDeclaredField("store").apply { isAccessible = true }.get(controller) as ServerStore
      store.addLocalProject("server", Project("p", "/repo", "Project"))
      store.addLocalProject("server", Project("q", "/other", "Other"))
      refresh(controller, controlOnly = false)
      val groups = groupSessions(state.value.sessions, state.value.projects)
      assertEquals(listOf("p", "q"), groups.map { it.key })
      assertEquals("Server title", state.value.title(state.value.sessions.first()))
      assertEquals("q", state.value.projectId)
      assertEquals(1, paths.count { it.startsWith("/api/session/active") })
      assertFalse(paths.any { it.contains("/message") })
    }
  }

  /** 项目删除只发生在设备本地：移除后服务器目录与其中的数据不受影响。 */
  @Test fun removingAProjectOnlyDropsTheLocalRegistration() {
    MockWebServer().use { server ->
      val (c, state) = controller(api(server), LagoonState(serverId = "server", connected = true,
        projects = listOf(Project("a", "/a", "A"), Project("b", "/b", "B")), projectId = "a", scopeProjectId = "a"))
      val store = LagoonController::class.java.getDeclaredField("store").apply { isAccessible = true }.get(c) as ServerStore
      store.addLocalProject("server", Project("a", "/a", "A"))
      store.addLocalProject("server", Project("b", "/b", "B"))
      c.removeProject("a")
      assertEquals(listOf("b"), state.value.projects.map { it.id })
      assertEquals("b", state.value.projectId)
      assertNull(state.value.scopeProjectId)
      assertEquals(listOf("/b"), store.localProjects("server").map { it.directory })
    }
  }

  @Test fun offlineReadCannotOverwriteAChangedConnectionGeneration() = runBlocking {
    MockWebServer().use { server ->
      val (c,state)=controller(api(server),LagoonState(serverId="server",connected=true))
      val entered=java.util.concurrent.CountDownLatch(1);val release=java.util.concurrent.CountDownLatch(1)
      val prefs=memoryPreferences()
      val cache=OfflineCache(prefs,{it},{entered.countDown();check(release.await(3,TimeUnit.SECONDS));it})
      cache.saveCatalog("server",emptyList(),emptyList());cache.awaitWrites();put(c,"cache",cache)
      val job=async {
        suspendCoroutine<Unit> { cont ->
          try {
            val m=LagoonController::class.java.getDeclaredMethod("showOffline",String::class.java,Int::class.javaPrimitiveType,String::class.java,Continuation::class.java).apply{isAccessible=true}
            val result=m.invoke(c,"server",1,"offline",cont)
            if(result !== COROUTINE_SUSPENDED)cont.resume(Unit)
          }catch(e:Throwable){cont.resumeWithException(e.cause?:e)}
        }
      }
      yield();assertTrue(entered.await(2,TimeUnit.SECONDS))
      put(c,"generation",2);state.value=state.value.copy(connected=true,error="new connection")
      release.countDown();job.await()
      assertTrue(state.value.connected);assertFalse(state.value.cached);assertEquals("new connection",state.value.error)
    }
  }
  @Test fun showingTheOfflineCatalogDoesNotRaiseAToast() = runBlocking {
    MockWebServer().use { server ->
      val (c, state) = controller(api(server), LagoonState(serverId = "server", connected = true))
      val cache = OfflineCache(memoryPreferences(), { it }, { it })
      cache.saveCatalog("server", emptyList(), emptyList()); cache.awaitWrites(); put(c, "cache", cache)
      suspendCoroutine<Unit> { cont ->
        try {
          val method = LagoonController::class.java.getDeclaredMethod("showOffline", String::class.java,
            Int::class.javaPrimitiveType, String::class.java, Continuation::class.java).apply { isAccessible = true }
          val result = method.invoke(c, "server", 1, "连接失败", cont)
          if (result !== COROUTINE_SUSPENDED) cont.resume(Unit)
        } catch (error: Throwable) { cont.resumeWithException(error.cause ?: error) }
      }
      assertFalse(state.value.connected)
      assertTrue(state.value.cached)
      // The banner says “离线缓存”; retrying the same failure must not toast on every backoff.
      assertNull(state.value.error)
    }
  }
  @Test fun oldProjectFileResponseCannotOverwriteNewProject() = runBlocking {
    MockWebServer().use { s ->
      s.enqueue(MockResponse().setBody("""{"healthy":true}"""))
      s.enqueue(MockResponse().setBody("""{"type":"text","content":"private from project A"}""").setBodyDelay(250,TimeUnit.MILLISECONDS))
      val api=api(s);api.health();s.takeRequest()
      val(c,state)=controller(api,LagoonState(serverId="server",connected=true,projects=listOf(Project("a","/a","A"),Project("b","/b","B")),projectId="a"))
      val job=c.readFile("secret.txt");assertNotNull(s.takeRequest(2,TimeUnit.SECONDS))
      state.value=state.value.copy(projectId="b",sessionId="b-session")
      job.join();assertEquals("b",state.value.projectId);assertNull(state.value.fileText)
    }
  }
  @Test fun slowDeletePreservesNewlySelectedSession() = runBlocking {
    MockWebServer().use { s ->
      s.enqueue(MockResponse().setBody("""{"healthy":true}"""));s.enqueue(MockResponse().setResponseCode(204).setHeadersDelay(250,TimeUnit.MILLISECONDS))
      val api=api(s);api.health();s.takeRequest()
      val(c,state)=controller(api,LagoonState(serverId="server",connected=true,sessions=listOf(Session("a","/repo","A",0),Session("b","/repo","B",0)),sessionId="a"))
      val job=c.deleteSession();assertNotNull(s.takeRequest(2,TimeUnit.SECONDS));state.value=state.value.copy(sessionId="b")
      job.join();assertEquals("b",state.value.sessionId)
    }
  }
  @Test fun failedActivityReadPreservesTaskAndSelection() = runBlocking {
    MockWebServer().use { s ->
      s.dispatcher=object:Dispatcher(){override fun dispatch(r:RecordedRequest):MockResponse {
        val body=when(r.requestUrl!!.encodedPath) {
          "/api/info" -> """{"version":"2.0.22"}"""
          "/api/project" -> """[{"id":"a","canonical":"/a","sandboxes":[]},{"id":"b","canonical":"/b","sandboxes":[]}]"""
          "/api/session" -> """{"data":[{"id":"sb","location":{"directory":"/b"},"title":"B","time":{}}],"cursor":{}}"""
          "/api/session/active" -> return MockResponse().setResponseCode(500)
          else -> """{"data":[]}"""
        }; return MockResponse().setBody(body)
      }}
      val(c,state)=controller(api(s),LagoonState(serverId="server",connected=true,projects=listOf(Project("a","/a","A"),Project("b","/b","B")),projectId="a",sessions=listOf(Session("sa","/a","A",0)),sessionId="sa",tasks=mapOf("sa" to TaskState("sa",TaskPhase.THINKING))))
      refresh(c, controlOnly=false)
      assertTrue(state.value.degraded);assertTrue(state.value.sessions.any{it.id=="sa"});assertEquals(TaskPhase.THINKING,state.value.tasks["sa"]?.phase);assertEquals("sa",state.value.sessionId)
      assertTrue(state.value.tasks.getValue("sa").uncertain)
      assertEquals(SessionStatus.NONE, state.value.sessionStatus(state.value.sessions.first { it.id == "sa" }))
      assertEquals(0, state.value.summary.running)
    }
  }
  @Test fun permissionsAreReadPerRunningSessionAndSurviveReconciliation() = runBlocking {
    MockWebServer().use { s ->
      val paths = java.util.Collections.synchronizedList(mutableListOf<String>())
      s.dispatcher=object:Dispatcher(){override fun dispatch(r:RecordedRequest):MockResponse {
        paths += r.path.orEmpty()
        val body=when(r.requestUrl!!.encodedPath) {
          "/api/info" -> """{"version":"2.0.22"}"""
          "/api/project" -> """[{"id":"p","canonical":"/work/repo","sandboxes":[]}]"""
          "/api/session" -> """{"data":[{"id":"ses_r","projectID":"p","location":{"directory":"/work/repo"},"title":"R","time":{"updated":5}}],"cursor":{}}"""
          "/api/session/active" -> """{"data":{"ses_r":{"type":"running"}}}"""
          "/api/session/ses_r/permission" -> """{"data":[{"id":"per_1","sessionID":"ses_r","action":"bash","resources":["rm -rf build"]}]}"""
          "/api/form" -> """{"location":{"directory":"/work/repo"},"data":[]}"""
          else -> """{"data":[]}"""
        }; return MockResponse().setBody(body)
      }}
      val(c,state)=controller(api(s),LagoonState(serverId="server",connected=true))
      refresh(c, controlOnly=false)
      assertEquals(listOf("per_1"), state.value.permissions.map { it.id })
      assertEquals(TaskPhase.WAITING_PERMISSION, state.value.tasks["ses_r"]?.phase)
      // The location-scoped list is never read without a location: it would only cover the server's cwd.
      assertFalse(paths.any { it.startsWith("/api/permission/request") })
      assertTrue(paths.any { it.startsWith("/api/form") && it.contains("location%5Bdirectory%5D=%2Fwork%2Frepo") })
      refresh(c, controlOnly=true)
      assertEquals(listOf("per_1"), state.value.permissions.map { it.id })
    }
  }
  @Test fun terminalAttachmentRefusesInputAfterRouteReplacementAndDetachesOnly() = runBlocking {
    MockWebServer().use { server ->
      var sent = 0; var detached = 0; var terminated = 0
      val stream = object : TerminalAttachment {
        override val state = MutableStateFlow(TerminalStreamState(ready = true, connected = true))
        override fun sendText(text: String): Boolean { sent++; return true }
        override fun close() { detached++ }
      }
      val client = object : HarnessClient by api(server) {
        override suspend fun attachTerminal(scope: TerminalScope, id: String): TerminalAttachment = stream
        override suspend fun closeTerminal(scope: TerminalScope, id: String) { terminated++ }
      }
      val profile = ServerProfile("server", "Native", "https://terminal.example/")
      val (controller, state) = controller(client, LagoonState(profiles = listOf(profile), serverId = profile.id, connected = true,
        sessionId = "session", sessions = listOf(Session("session", "/repo", "Task", 1)), capabilities = ApiCapabilities(terminal = true)))
      val attachment = controller.attachTerminal(TerminalTarget(profile, "session", "/repo"), "pty_1")
      assertTrue(attachment.sendText("first\r"))
      val replacement = profile.copy(url = "https://other-terminal.example/")
      state.value = state.value.copy(profiles = listOf(replacement))
      assertFalse(attachment.sendText("must not send\r"))
      assertEquals(1, sent); assertTrue(detached > 0); assertEquals(0, terminated)
    }
  }

  @Test fun lateTerminalAttachmentIsClosedWhenSelectionChangesBeforeOpenCompletes() = runBlocking {
    MockWebServer().use { server ->
      var detached = 0; var terminated = 0
      val release = CompletableDeferred<TerminalAttachment>()
      val client = object : HarnessClient by api(server) {
        override suspend fun attachTerminal(scope: TerminalScope, id: String): TerminalAttachment = release.await()
        override suspend fun closeTerminal(scope: TerminalScope, id: String) { terminated++ }
      }
      val profile = ServerProfile("server", "Native", "https://terminal.example/")
      val (controller, state) = controller(client, LagoonState(profiles = listOf(profile), serverId = profile.id, connected = true,
        sessionId = "session", sessions = listOf(Session("session", "/repo", "Task", 1), Session("other", "/different", "Other", 1)),
        capabilities = ApiCapabilities(terminal = true)))
      val opening = async { runCatching { controller.attachTerminal(TerminalTarget(profile, "session", "/repo"), "pty_1") } }
      yield(); state.value = state.value.copy(sessionId = "other")
      release.complete(object : TerminalAttachment {
        override val state = MutableStateFlow(TerminalStreamState())
        override fun sendText(text: String) = false
        override fun close() { detached++ }
      })
      assertTrue(opening.await().isFailure); assertEquals(1, detached); assertEquals(0, terminated)
    }
  }

  @Test fun nativeTerminalReadsAndCreatesNeverRetargetOldDirectoryOrUnsupportedCarrier() = runBlocking {
    MockWebServer().use { server ->
      var reads = 0; var creates = 0
      val client = object : HarnessClient by api(server) {
        override suspend fun terminals(scope: TerminalScope): List<NativeTerminal> { reads++; return emptyList() }
        override suspend fun createTerminal(scope: TerminalScope): NativeTerminal { creates++; error("must not run") }
      }
      val profile = ServerProfile("server", "Native", "https://terminal.example/")
      val (controller, state) = controller(client, LagoonState(profiles = listOf(profile), serverId = profile.id, connected = true,
        sessionId = "session", sessions = listOf(Session("session", "/repo", "Task", 1)), capabilities = ApiCapabilities(terminal = true)))
      val target = TerminalTarget(profile, "session", "/repo")
      assertTrue(controller.terminals(target).isEmpty()); assertEquals(0, creates)
      assertTrue(runCatching { controller.createTerminal(target.copy(directory = "/other")) }.isFailure)
      assertTrue(runCatching { controller.terminals(target.copy(profile = profile.copy(url = "https://old.example/"))) }.isFailure)
      state.value = state.value.copy(capabilities = ApiCapabilities())
      assertTrue(runCatching { controller.createTerminal(target) }.isFailure)
      assertEquals(1, reads); assertEquals(0, creates)
    }
  }

  @Test fun lateTerminalCreationDoesNotAutoTerminateAnUnknownRemoteProcess() = runBlocking {
    MockWebServer().use { server ->
      val created = CompletableDeferred<NativeTerminal>(); var creates = 0; var deletes = 0
      val client = object : HarnessClient by api(server) {
        override suspend fun createTerminal(scope: TerminalScope): NativeTerminal { creates++; return created.await() }
        override suspend fun closeTerminal(scope: TerminalScope, id: String) { deletes++ }
      }
      val profile = ServerProfile("server", "Native", "https://terminal.example/")
      val (controller, state) = controller(client, LagoonState(profiles = listOf(profile), serverId = profile.id, connected = true,
        sessionId = "session", sessions = listOf(Session("session", "/repo", "Task", 1), Session("other", "/repo", "Other", 1)),
        capabilities = ApiCapabilities(terminal = true)))
      val creating = async { runCatching { controller.createTerminal(TerminalTarget(profile, "session", "/repo")) } }
      yield(); state.value = state.value.copy(sessionId = "other")
      created.complete(NativeTerminal("pty_created", "Created", "/repo", "running", "/bin/sh", emptyList(), 123))
      assertTrue(creating.await().isFailure); assertEquals(1, creates); assertEquals(0, deletes)
    }
  }

  @Test fun dshTerminalResultsMustMatchSessionEvenInTheSameDirectory() = runBlocking {
    MockWebServer().use { server ->
      var returnedOwner = "first"
      val scopes = mutableListOf<TerminalScope>()
      val client = object : HarnessClient by api(server) {
        override suspend fun terminals(scope: TerminalScope): List<NativeTerminal> {
          scopes += scope
          return listOf(NativeTerminal("pty", "Shell", "/repo", "running", "", emptyList(), 0,
            sessionId = returnedOwner, cwd = "/actual/cwd", pidKnown = false))
        }
        override suspend fun createTerminal(scope: TerminalScope): NativeTerminal = terminals(scope).single()
      }
      val profile = ServerProfile("server", "DSH", "https://terminal.example/", protocol = HarnessProtocol.DSH)
      val (controller, state) = controller(client, LagoonState(profiles = listOf(profile), serverId = profile.id, connected = true,
        sessionId = "first", sessions = listOf(Session("first", "/repo", "First", 1), Session("second", "/repo", "Second", 1)),
        capabilities = ApiCapabilities(terminal = true)))
      val first = TerminalTarget(profile, "first", "/repo")
      assertEquals("/actual/cwd", controller.terminals(first).single().cwd)
      returnedOwner = "second"
      assertTrue(runCatching { controller.terminals(first) }.isFailure)
      assertTrue(runCatching { controller.createTerminal(first) }.isFailure)
      state.value = state.value.copy(sessionId = "second")
      assertEquals("second", controller.terminals(first.copy(sessionId = "second")).single().sessionId)
      assertEquals(listOf(first.scope, first.scope, first.scope, TerminalScope.Session("second", "/repo")), scopes)
    }
  }

  @Test fun dshAttachmentResizeCannotCrossSameDirectoryConversationSwitch() = runBlocking {
    MockWebServer().use { server ->
      var resized = 0; var detached = 0; var terminated = 0
      val client = object : HarnessClient by api(server) {
        override suspend fun attachTerminal(scope: TerminalScope, id: String): TerminalAttachment {
          assertEquals(TerminalScope.Session("first", "/repo"), scope)
          return object : TerminalAttachment {
            override val state = MutableStateFlow(TerminalStreamState(connected = true, ready = true))
            override fun sendText(text: String) = true
            override fun resize(cols: Int, rows: Int): Boolean { resized++; return true }
            override fun close() { detached++ }
          }
        }
        override suspend fun closeTerminal(scope: TerminalScope, id: String) { terminated++ }
      }
      val profile = ServerProfile("server", "DSH", "https://terminal.example/", protocol = HarnessProtocol.DSH)
      val (controller, state) = controller(client, LagoonState(profiles = listOf(profile), serverId = profile.id, connected = true,
        sessionId = "first", sessions = listOf(Session("first", "/repo", "First", 1), Session("second", "/repo", "Second", 1)),
        capabilities = ApiCapabilities(terminal = true)))
      val attachment = controller.attachTerminal(TerminalTarget(profile, "first", "/repo"), "pty")
      assertTrue(attachment.resize(80, 24))
      state.value = state.value.copy(sessionId = "second")
      assertFalse(attachment.resize(90, 30))
      assertEquals(1, resized); assertTrue(detached > 0); assertEquals(0, terminated)
    }
  }

  private fun scheduleRecord() = ScheduleRecord("task", "daily", "Task", "Prompt", "2099-01-01T15:00:00.000Z", time = "23:00:00.000", timeZone = "Asia/Shanghai")
  private fun scheduleState(profile: ServerProfile, record: ScheduleRecord = scheduleRecord()) = LagoonState(
    profiles = listOf(profile), serverId = profile.id, connected = true, sessionId = "owner",
    sessions = listOf(Session("owner", "/repo", "Owner", 1), Session("other", "/repo", "Other", 1)),
    schedules = listOf(record.toDshSchedule("owner", "active")))

  @Test fun scheduleCatalogKeepsOnlyOriginalOwnerIncludingInactiveTasks() = runBlocking {
    MockWebServer().use { server ->
      val record = scheduleRecord()
      val rows = listOf(record.toDshSchedule("owner", "inactive"), record.copy(id = "foreign").toDshSchedule("other", "active"))
      val client = object : HarnessClient by api(server) { override suspend fun scheduleCatalog(): List<DshSchedule> = rows }
      val profile = ServerProfile("server", "DSH", "https://schedule.example/", protocol = HarnessProtocol.DSH)
      val (controller, state) = controller(client, scheduleState(profile).copy(schedules = emptyList()))
      controller.loadSchedules().join()
      assertEquals(listOf("task"), state.value.schedules.map { it.id })
      assertEquals("inactive", state.value.schedules.single().status)
      assertFalse(state.value.schedulesLoading)
    }
  }

  @Test fun oldCatalogReadCannotRestoreTaskAfterDeletionAndForcedReconciliation() = runBlocking {
    MockWebServer().use { server ->
      val record = scheduleRecord(); val old = record.toDshSchedule("owner", "active")
      val delayed = CompletableDeferred<List<DshSchedule>>()
      var reads = 0; var writes = 0
      val client = object : HarnessClient by api(server) {
        override suspend fun scheduleCatalog(): List<DshSchedule> = if (++reads == 1) delayed.await() else emptyList()
        override suspend fun deleteSchedule(sessionId: String, id: String): ScheduleDeleteResult { writes++; return ScheduleDeleteResult(id, true) }
      }
      val profile = ServerProfile("server", "DSH", "https://schedule.example/", protocol = HarnessProtocol.DSH)
      val (controller, state) = controller(client, scheduleState(profile))
      val reading = controller.loadSchedules()
      controller.deleteSchedule(ScheduleMutationTarget(profile, "owner", record.id, record)).join()
      delayed.complete(listOf(old)); reading.join()
      assertEquals(2, reads); assertEquals(1, writes); assertTrue(state.value.schedules.isEmpty())
      assertFalse(state.value.schedulesLoading)
    }
  }

  @Test fun scheduleUpdateNoOpAcknowledgementIsSuccessAndNeverChangesTiming() = runBlocking {
    MockWebServer().use { server ->
      val record = scheduleRecord(); var updates = 0
      val client = object : HarnessClient by api(server) {
        override suspend fun updateSchedule(sessionId: String, id: String, expected: ScheduleRecord, title: String?, prompt: String?, change: ScheduleTimingChange?): ScheduleUpdateResult {
          updates++; assertEquals(record, expected); assertNull(change)
          return ScheduleUpdateResult(id, false, record)
        }
        override suspend fun scheduleCatalog(): List<DshSchedule> = listOf(record.toDshSchedule("owner", "active"))
      }
      val profile = ServerProfile("server", "DSH", "https://schedule.example/", protocol = HarnessProtocol.DSH)
      val (controller, state) = controller(client, scheduleState(profile))
      var acknowledged = false
      controller.updateSchedule(ScheduleMutationTarget(profile, "owner", record.id, record), null, null) { acknowledged = true }.join()
      assertTrue(acknowledged); assertEquals(1, updates); assertEquals(record, state.value.schedules.single().record)
      assertEquals(ResourceState.READY, state.value.resource("action:schedule-mutation").state)
    }
  }

  @Test fun scheduleDeleteAndCatalogRefreshUseOriginalOwnerWithoutReplaying() = runBlocking {
    MockWebServer().use { server ->
      val record = scheduleRecord(); val calls = mutableListOf<String>()
      val client = object : HarnessClient by api(server) {
        override suspend fun deleteSchedule(sessionId: String, id: String): ScheduleDeleteResult {
          calls += "delete:$sessionId:$id"; return ScheduleDeleteResult(id, true)
        }
        override suspend fun scheduleCatalog(): List<DshSchedule> { calls += "catalog"; return emptyList() }
      }
      val profile = ServerProfile("server", "DSH", "https://schedule.example/", protocol = HarnessProtocol.DSH)
      val (controller, state) = controller(client, scheduleState(profile))
      var acknowledged = false
      controller.deleteSchedule(ScheduleMutationTarget(profile, "owner", record.id, record)) { acknowledged = true }.join()
      assertTrue(acknowledged); assertTrue(state.value.schedules.isEmpty())
      assertEquals(listOf("delete:owner:task", "catalog"), calls)
    }
  }

  @Test fun scheduleUpdateConflictRetainsDraftSnapshotRefreshesButNeverOverwrites() = runBlocking {
    MockWebServer().use { server ->
      val record = scheduleRecord(); val newest = record.copy(prompt = "Changed elsewhere")
      val calls = mutableListOf<String>()
      val client = object : HarnessClient by api(server) {
        override suspend fun updateSchedule(sessionId: String, id: String, expected: ScheduleRecord, title: String?, prompt: String?, change: ScheduleTimingChange?): ScheduleUpdateResult {
          calls += "update"; assertEquals(record, expected); assertNull(change)
          return ScheduleUpdateResult(id, false, code = "schedule_conflict")
        }
        override suspend fun scheduleCatalog(): List<DshSchedule> { calls += "catalog"; return listOf(newest.toDshSchedule("owner", "active")) }
      }
      val profile = ServerProfile("server", "DSH", "https://schedule.example/", protocol = HarnessProtocol.DSH)
      val (controller, state) = controller(client, scheduleState(profile))
      val expected = ScheduleMutationTarget(profile, "owner", record.id, record)
      var acknowledged = false
      controller.updateSchedule(expected, "My retained draft", null) { acknowledged = true }.join()
      assertFalse(acknowledged); assertEquals(listOf("update", "catalog"), calls)
      assertEquals(newest, state.value.schedules.single().record)
      assertEquals("Prompt", expected.record.prompt)
      assertEquals(ResourceState.ERROR, state.value.resource("action:schedule-mutation").state)
    }
  }

  @Test fun staleScheduleOwnerRouteRecordAndInactiveUpdateNeverCallClient() = runBlocking {
    MockWebServer().use { server ->
      var mutations = 0
      val client = object : HarnessClient by api(server) {
        override suspend fun deleteSchedule(sessionId: String, id: String): ScheduleDeleteResult? { mutations++; return null }
        override suspend fun updateSchedule(sessionId: String, id: String, expected: ScheduleRecord, title: String?, prompt: String?, change: ScheduleTimingChange?): ScheduleUpdateResult? { mutations++; return null }
      }
      val profile = ServerProfile("server", "DSH", "https://schedule.example/", protocol = HarnessProtocol.DSH)
      val record = scheduleRecord(); val (controller, state) = controller(client, scheduleState(profile))
      val target = ScheduleMutationTarget(profile, "owner", record.id, record)
      controller.deleteSchedule(target.copy(sessionId = "other")).join()
      controller.deleteSchedule(target.copy(profile = profile.copy(url = "https://old.example/"))).join()
      controller.updateSchedule(target.copy(record = record.copy(scheduledAt = "changed")), "Title", null).join()
      state.value = state.value.copy(schedules = listOf(record.toDshSchedule("owner", "inactive")))
      controller.updateSchedule(target, "Title", null).join()
      assertEquals(0, mutations)
    }
  }

  @Test fun oldMutationAckCannotStrandNewOwnerCatalogInLoadingState() = runBlocking {
    MockWebServer().use { server ->
      val mutation = CompletableDeferred<ScheduleDeleteResult>()
      val catalog = CompletableDeferred<List<DshSchedule>>()
      val started = CompletableDeferred<Unit>()
      val record = scheduleRecord()
      val client = object : HarnessClient by api(server) {
        override suspend fun deleteSchedule(sessionId: String, id: String): ScheduleDeleteResult = mutation.await()
        override suspend fun scheduleCatalog(): List<DshSchedule> { started.complete(Unit); return catalog.await() }
      }
      val profile = ServerProfile("server", "DSH", "https://schedule.example/", protocol = HarnessProtocol.DSH)
      val (controller, state) = controller(client, scheduleState(profile))
      val deletion = controller.deleteSchedule(ScheduleMutationTarget(profile, "owner", record.id, record))
      state.value = state.value.copy(sessionId = "other", schedules = emptyList())
      val reading = controller.loadSchedules(); started.await()
      mutation.complete(ScheduleDeleteResult(record.id, true)); deletion.join()
      val other = record.copy(id = "other-task").toDshSchedule("other", "active")
      catalog.complete(listOf(other)); reading.join()
      assertEquals(listOf(other), state.value.schedules); assertFalse(state.value.schedulesLoading)
    }
  }

  @Test fun lateScheduleDeleteCannotChangeAnotherSelectedOwnerOrFireOldCallback() = runBlocking {
    MockWebServer().use { server ->
      val result = CompletableDeferred<ScheduleDeleteResult>(); var mutations = 0; var reads = 0
      val client = object : HarnessClient by api(server) {
        override suspend fun deleteSchedule(sessionId: String, id: String): ScheduleDeleteResult { mutations++; return result.await() }
        override suspend fun scheduleCatalog(): List<DshSchedule> { reads++; return emptyList() }
      }
      val profile = ServerProfile("server", "DSH", "https://schedule.example/", protocol = HarnessProtocol.DSH)
      val record = scheduleRecord(); val (controller, state) = controller(client, scheduleState(profile))
      var acknowledged = false
      val deletion = controller.deleteSchedule(ScheduleMutationTarget(profile, "owner", record.id, record)) { acknowledged = true }
      val other = record.copy(id = "other-task").toDshSchedule("other", "active")
      state.value = state.value.copy(sessionId = "other", schedules = listOf(other))
      result.complete(ScheduleDeleteResult(record.id, true)); deletion.join()
      assertFalse(acknowledged); assertEquals(listOf(other), state.value.schedules)
      assertEquals(1, mutations); assertEquals(0, reads)
    }
  }

  @Test fun unknownScheduleWriteResultOnlyReadsCatalogAndNeverRetriesMutation() = runBlocking {
    MockWebServer().use { server ->
      val calls = mutableListOf<String>()
      val client = object : HarnessClient by api(server) {
        override suspend fun deleteSchedule(sessionId: String, id: String): ScheduleDeleteResult? { calls += "delete"; throw java.io.IOException("lost after write") }
        override suspend fun scheduleCatalog(): List<DshSchedule> { calls += "catalog"; return emptyList() }
      }
      val profile = ServerProfile("server", "DSH", "https://schedule.example/", protocol = HarnessProtocol.DSH)
      val record = scheduleRecord(); val (controller, state) = controller(client, scheduleState(profile))
      controller.deleteSchedule(ScheduleMutationTarget(profile, "owner", record.id, record)).join()
      assertEquals(listOf("delete", "catalog"), calls); assertTrue(state.value.schedules.isEmpty())
      assertEquals(ResourceState.ERROR, state.value.resource("action:schedule-mutation").state)
    }
  }

  @Test fun lateHistoryFromAnotherSelectedOwnerIsDiscarded() = runBlocking {
    MockWebServer().use { server ->
      val response = CompletableDeferred<ScheduleHistoryPage>()
      val client = object : HarnessClient by api(server) {
        override suspend fun scheduleHistory(sessionId: String, id: String, before: String?, limit: Int): ScheduleHistoryPage {
          assertEquals("owner", sessionId); assertEquals("task", id); return response.await()
        }
      }
      val profile = ServerProfile("server", "DSH", "https://schedule.example/", protocol = HarnessProtocol.DSH)
      val record = scheduleRecord(); val (controller, state) = controller(client, scheduleState(profile))
      val reading = async { runCatching { controller.scheduleHistory(ScheduleMutationTarget(profile, "owner", record.id, record)) } }
      yield(); state.value = state.value.copy(sessionId = "other")
      response.complete(ScheduleHistoryPage("task", emptyList(), false, false, 7, 100))
      assertTrue(reading.await().isFailure)
    }
  }

  @Test fun lateComposerProjectionCannotResurrectGoalClearedDuringTranscriptRead() = runBlocking {
    MockWebServer().use { server ->
      val goal = DshGoal("g", 2, "Old", "paused", "disarmed")
      val release = CompletableDeferred<Unit>()
      val contextRead = CompletableDeferred<Unit>()
      val target = Session("session", "/repo", "Task", 1)
      val client = object : HarnessClient by api(server) {
        override val cacheableTranscripts: Boolean get() = false
        override suspend fun messageRecords(id: String, cursor: String?, size: Int): ApiPage<MessageRecord> {
          release.await(); return ApiPage(emptyList())
        }
        override suspend fun composerContext(id: String): ComposerContext { contextRead.complete(Unit); return ComposerContext(goal = goal) }
        override suspend fun goalAction(sessionId: String, id: String, revision: Int, action: String): Boolean = true
        override suspend fun goal(sessionId: String): DshGoal? = null
      }
      val profile = ServerProfile("server", "DSH", "https://goal.example/", protocol = HarnessProtocol.DSH)
      val (controller, state) = controller(client, LagoonState(profiles = listOf(profile), serverId = profile.id, connected = true,
        sessionId = target.id, sessions = listOf(target), goal = goal, messages = listOf(Message("human", "user", 1, emptyList()))))
      val reading = async { readTranscript(controller, client, target) }
      contextRead.await()
      controller.goalAction("clear", GoalMutationTarget(profile, target.id, goal.id, goal.revision)).join()
      assertNull(state.value.goal)
      release.complete(Unit); reading.await()
      assertNull(state.value.goal)
    }
  }

  @Test fun goalCreationRejectsOldDialogAndActiveGoalWithoutRpc() = runBlocking {
    MockWebServer().use { server ->
      var calls = 0
      val client = object : HarnessClient by api(server) {
        override suspend fun createGoalWithLimit(sessionId: String, objective: String, maxRounds: Long?): Boolean { calls++; return true }
      }
      val profile = ServerProfile("server", "DSH", "https://goal.example/", protocol = HarnessProtocol.DSH)
      val base = LagoonState(profiles = listOf(profile), serverId = profile.id, connected = true,
        sessionId = "session", sessions = listOf(Session("session", "/repo", "Task", 1)))
      val (controller, state) = controller(client, base)
      controller.createGoal("new", expectedProfile = profile.copy(url = "https://old.example/"), expectedSession = "session").join()
      controller.createGoal("new", expectedProfile = profile, expectedSession = "other").join()
      state.value = base.copy(goal = DshGoal("g", 2, "Active", "active"))
      controller.createGoal("new", expectedProfile = profile, expectedSession = "session").join()
      assertEquals(0, calls)
    }
  }

  @Test fun goalEditCommitsReturnedRevisionAndActivationWithoutResumeOrStaleReload() = runBlocking {
    MockWebServer().use { server ->
      val original = DshGoal("g", 2, "Old", "paused", "disarmed", maxGoalRounds = 20L, roundsStarted = 4L)
      val edited = original.copy(revision = 3, objective = "Edited", maxGoalRounds = 40L)
      val calls = mutableListOf<String>()
      val client = object : HarnessClient by api(server) {
        override suspend fun editGoal(sessionId: String, id: String, revision: Int, objective: String?, maxRounds: Long?): DshGoal {
          calls += "edit"; assertEquals("session", sessionId); assertEquals("g", id); assertEquals(2, revision)
          assertEquals("Edited", objective); assertEquals(40L, maxRounds)
          return edited
        }
        override suspend fun goal(sessionId: String): DshGoal? { calls += "get"; return original }
        override suspend fun goalAction(sessionId: String, id: String, revision: Int, action: String): Boolean { calls += action; return true }
      }
      val profile = ServerProfile("server", "DSH", "https://goal.example/", protocol = HarnessProtocol.DSH)
      val (controller, state) = controller(client, LagoonState(profiles = listOf(profile), serverId = profile.id, connected = true,
        sessionId = "session", sessions = listOf(Session("session", "/repo", "Task", 1)), goal = original))
      var acknowledged = false
      controller.editGoal(GoalMutationTarget(profile, "session", "g", 2), " Edited ", 40L) { acknowledged = true }.join()
      assertTrue(acknowledged); assertEquals(edited, state.value.goal)
      assertEquals(listOf("edit"), calls); assertEquals("disarmed", state.value.goal?.activation)
    }
  }

  @Test fun goalEditRejectsStaleDialogDisabledRouteAndInvalidLimitWithoutRpc() = runBlocking {
    MockWebServer().use { server ->
      var edits = 0
      val client = object : HarnessClient by api(server) {
        override suspend fun editGoal(sessionId: String, id: String, revision: Int, objective: String?, maxRounds: Long?): DshGoal? { edits++; return null }
      }
      val profile = ServerProfile("server", "DSH", "https://goal.example/", protocol = HarnessProtocol.DSH)
      val goal = DshGoal("g", 2, "Old", "active")
      val initial = LagoonState(profiles = listOf(profile), serverId = profile.id, connected = true,
        sessionId = "session", sessions = listOf(Session("session", "/repo", "Task", 1)), goal = goal)
      val (controller, state) = controller(client, initial)
      controller.editGoal(GoalMutationTarget(profile, "session", "g", 1), "New", null).join()
      controller.editGoal(GoalMutationTarget(profile, "other", "g", 2), "New", null).join()
      controller.editGoal(GoalMutationTarget(profile, "session", "g", 2), " ", null).join()
      controller.editGoal(GoalMutationTarget(profile, "session", "g", 2), null, 0).join()
      controller.editGoal(GoalMutationTarget(profile, "session", "g", 2), null, MAX_GOAL_ROUNDS + 1).join()
      state.value = initial.copy(profiles = listOf(profile.copy(deviceEnabled = false)))
      controller.editGoal(GoalMutationTarget(profile, "session", "g", 2), "New", null).join()
      assertEquals(0, edits); assertEquals(goal, state.value.goal)
    }
  }

  @Test fun goalEditIsSingleFlightAndLateResultCannotMutateAnotherSelection() = runBlocking {
    MockWebServer().use { server ->
      val response = CompletableDeferred<DshGoal>()
      var calls = 0
      val client = object : HarnessClient by api(server) {
        override suspend fun editGoal(sessionId: String, id: String, revision: Int, objective: String?, maxRounds: Long?): DshGoal { calls++; return response.await() }
      }
      val profile = ServerProfile("server", "DSH", "https://goal.example/", protocol = HarnessProtocol.DSH)
      val goal = DshGoal("g", 2, "Old", "paused", "disarmed")
      val (controller, state) = controller(client, LagoonState(profiles = listOf(profile), serverId = profile.id, connected = true,
        sessionId = "session", sessions = listOf(Session("session", "/repo", "Task", 1), Session("other", "/repo", "Other", 1)), goal = goal))
      val expected = GoalMutationTarget(profile, "session", "g", 2)
      var acknowledged = false
      val first = controller.editGoal(expected, "New", null) { acknowledged = true }
      controller.editGoal(expected, "New again", null).join()
      assertEquals(1, calls)
      val other = goal.copy(id = "other-goal", objective = "Other")
      state.value = state.value.copy(sessionId = "other", goal = other)
      response.complete(goal.copy(revision = 3, objective = "New")); first.join()
      assertEquals(other, state.value.goal); assertFalse(acknowledged); assertEquals(1, calls)
    }
  }

  @Test fun goalReadStartedBeforeEditCannotRollbackTheAcknowledgedRevision() = runBlocking {
    MockWebServer().use { server ->
      val delayedRead = CompletableDeferred<DshGoal?>()
      val goal = DshGoal("g", 2, "Old", "paused", "disarmed")
      val edited = goal.copy(revision = 3, objective = "New")
      val client = object : HarnessClient by api(server) {
        override suspend fun goal(sessionId: String): DshGoal? = delayedRead.await()
        override suspend fun editGoal(sessionId: String, id: String, revision: Int, objective: String?, maxRounds: Long?): DshGoal = edited
      }
      val profile = ServerProfile("server", "DSH", "https://goal.example/", protocol = HarnessProtocol.DSH)
      val (controller, state) = controller(client, LagoonState(profiles = listOf(profile), serverId = profile.id, connected = true,
        sessionId = "session", sessions = listOf(Session("session", "/repo", "Task", 1)), goal = goal))
      val reading = controller.loadGoal()
      controller.editGoal(GoalMutationTarget(profile, "session", "g", 2), "New", null).join()
      delayedRead.complete(goal); reading.join()
      assertEquals(edited, state.value.goal)
    }
  }

  @Test fun staleGoalRevisionRefreshesMetadataButNeverRetriesOrRearms() = runBlocking {
    MockWebServer().use { server ->
      val old = DshGoal("g", 2, "Old", "paused", "disarmed")
      val newer = old.copy(revision = 4, objective = "Edited elsewhere")
      val calls = mutableListOf<String>()
      val client = object : HarnessClient by api(server) {
        override suspend fun editGoal(sessionId: String, id: String, revision: Int, objective: String?, maxRounds: Long?): DshGoal? {
          calls += "edit"; throw ApiException(409, "Goal changed", "GOAL_STALE_REVISION")
        }
        override suspend fun goal(sessionId: String): DshGoal? { calls += "get"; return newer }
        override suspend fun goalAction(sessionId: String, id: String, revision: Int, action: String): Boolean { calls += action; return true }
      }
      val profile = ServerProfile("server", "DSH", "https://goal.example/", protocol = HarnessProtocol.DSH)
      val (controller, state) = controller(client, LagoonState(profiles = listOf(profile), serverId = profile.id, connected = true,
        sessionId = "session", sessions = listOf(Session("session", "/repo", "Task", 1)), goal = old))
      controller.editGoal(GoalMutationTarget(profile, "session", "g", 2), "My draft", null).join()
      assertEquals(listOf("edit", "get"), calls); assertEquals(newer, state.value.goal)
      assertEquals(ResourceState.ERROR, state.value.resource("action:goal").state)
    }
  }

  @Test fun hostSettingsRejectStaleSameIdDialogBeforeResolvingOrDialingAnotherClient() = runBlocking {
    MockWebServer().use { server ->
      val saved = ServerProfile("server", "Host", server.url("/").toString(), allowCleartext = true, protocol = HarnessProtocol.DSH)
      val (controller, _) = controller(api(server), LagoonState(profiles = listOf(saved), serverId = saved.id, connected = true))
      val old = saved.copy(url = "https://previous-host.example/")
      val failures = listOf(
        runCatching { controller.pluginBundles(old) }.exceptionOrNull(),
        runCatching { controller.pluginEntries(old) }.exceptionOrNull(),
        runCatching { controller.setPluginBundle(old, "bundle", true) }.exceptionOrNull(),
        runCatching { controller.setPluginEntry(old, "entry", true) }.exceptionOrNull(),
        runCatching { controller.credentialStatus(old, "API_KEY") }.exceptionOrNull(),
        runCatching { controller.setCredential(old, "API_KEY", "fixture-never-sent") }.exceptionOrNull(),
        runCatching { controller.clearCredential(old, "API_KEY") }.exceptionOrNull(),
        runCatching { controller.createProviderRoute(old, "route", "Route", "openai-completions",
          "https://models.example/", "API_KEY", "model", "fixture-never-sent") }.exceptionOrNull())
      assertTrue(failures.all { it is IllegalStateException })
      assertEquals(0, server.requestCount)
    }
  }

  @Test fun hostSettingsRejectUnsupportedProtocolAndDisabledProfileBeforeClientLookup() = runBlocking {
    MockWebServer().use { server ->
      val profile = ServerProfile("server", "Native", server.url("/").toString(), allowCleartext = true)
      val (controller, state) = controller(api(server), LagoonState(profiles = listOf(profile), serverId = profile.id, connected = true))
      assertTrue(runCatching { controller.setCredential(profile, "API_KEY", "fixture-never-sent") }.isFailure)
      val disabled = profile.copy(protocol = HarnessProtocol.DSH, enabled = false)
      state.value = state.value.copy(profiles = listOf(disabled))
      assertTrue(runCatching { controller.pluginBundles(disabled) }.isFailure)
      assertEquals(0, server.requestCount)
    }
  }

  @Test fun nativeRevertAndRestoreUpdateBoundaryOnlyAfterAcknowledgement() = runBlocking {
    MockWebServer().use { server ->
      val client = mutationReadyApi(server)
      server.enqueue(MockResponse().setBody("{}")); server.enqueue(MockResponse().setBody("{}"))
      val original = Session("session", "/repo", "Task", 1)
      val message = Message("msg_2", "user", 1, listOf(MessagePart("part", "text", text = "Task")))
      val profile = ServerProfile("server", "Native", server.url("/").toString(), allowCleartext = true)
      val (controller, state) = controller(client, LagoonState(profiles = listOf(profile), serverId = profile.id,
        connected = true, sessions = listOf(original), sessionId = original.id, messages = listOf(message),
        capabilities = ApiCapabilities.BASELINE))
      var callbacks = 0
      controller.revert(message.id, onReverted = { callbacks++ }, expected = TimelineMutationTarget(profile, original.id)).join()
      assertEquals(message.id, state.value.session?.revertMessageId)
      assertEquals(1, callbacks)
      val revert = server.takeRequest(2, TimeUnit.SECONDS)!!
      assertEquals("POST", revert.method); assertEquals("/api/session/session/revert/stage", revert.path)
      assertEquals(message.id, org.json.JSONObject(revert.body.readUtf8()).getString("messageID"))
      controller.unrevert(TimelineMutationTarget(profile, original.id, message.id), onRestored = { callbacks++ }).join()
      assertNull(state.value.session?.revertMessageId); assertEquals(2, callbacks)
      val restore = server.takeRequest(2, TimeUnit.SECONDS)!!
      assertEquals("DELETE", restore.method); assertEquals("/api/session/session/revert", restore.path)
    }
  }

  @Test fun timelineMutationRejectsQueuedBusyAndStaleDialogWithoutNetwork() = runBlocking {
    MockWebServer().use { server ->
      val original = Session("session", "/repo", "Task", 1)
      val human = Message("msg_2", "user", 1, emptyList())
      val profile = ServerProfile("server", "Native", server.url("/").toString(), allowCleartext = true)
      val initial = LagoonState(profiles = listOf(profile), serverId = profile.id, connected = true,
        sessions = listOf(original), sessionId = original.id, capabilities = ApiCapabilities.BASELINE)
      val (controller, state) = controller(api(server), initial.copy(messages = listOf(human.copy(queued = true))))
      controller.revert(human.id).join()
      state.value = initial.copy(messages = listOf(human), tasks = mapOf(original.id to TaskState(original.id, TaskPhase.THINKING)))
      controller.revert(human.id).join()
      state.value = initial.copy(messages = listOf(human))
      controller.revert(human.id, expected = TimelineMutationTarget(profile, "other-session")).join()
      controller.unrevert().join() // No staged boundary is not a server action.
      assertEquals(0, server.requestCount)
      assertNull(state.value.session?.revertMessageId)
    }
  }

  @Test fun sendingDuringTimelineMutationKeepsDraftAndDoesNotIssueASecondMutation() = runBlocking {
    MockWebServer().use { server ->
      val client = mutationReadyApi(server)
      server.enqueue(MockResponse().setBody("{}").setBodyDelay(250, TimeUnit.MILLISECONDS))
      val original = Session("session", "/repo", "Task", 1)
      val message = Message("msg_2", "user", 1, emptyList())
      val profile = ServerProfile("server", "Native", server.url("/").toString(), allowCleartext = true)
      val (controller, state) = controller(client, LagoonState(profiles = listOf(profile), serverId = profile.id,
        connected = true, sessions = listOf(original), sessionId = original.id, messages = listOf(message),
        capabilities = ApiCapabilities.BASELINE, draft = "Do not lose this draft"))
      val revert = controller.revert(message.id)
      assertNotNull(server.takeRequest(2, TimeUnit.SECONDS))
      var accepted = false
      controller.send("Do not lose this draft", accepted = { accepted = true }).join()
      revert.join()
      assertFalse(accepted); assertEquals("Do not lose this draft", state.value.draft)
      assertEquals(2, server.requestCount)
    }
  }

  @Test fun delayedTimelineMutationCannotCommitIntoReplacedRouteOrInvokeOldDialog() = runBlocking {
    MockWebServer().use { server ->
      val client = mutationReadyApi(server)
      server.enqueue(MockResponse().setBody("{}").setBodyDelay(250, TimeUnit.MILLISECONDS))
      val original = Session("session", "/repo", "Task", 1)
      val message = Message("msg_2", "user", 1, emptyList())
      val profile = ServerProfile("server", "Native", server.url("/").toString(), allowCleartext = true)
      val (controller, state) = controller(client, LagoonState(profiles = listOf(profile), serverId = profile.id,
        connected = true, sessions = listOf(original), sessionId = original.id, messages = listOf(message),
        capabilities = ApiCapabilities.BASELINE))
      var callbacks = 0
      val job = controller.revert(message.id, onReverted = { callbacks++ })
      assertNotNull(server.takeRequest(2, TimeUnit.SECONDS))
      val replacement = profile.copy(url = "https://replacement.example/")
      state.value = state.value.copy(profiles = listOf(replacement))
      job.join()
      assertNull(state.value.session?.revertMessageId); assertEquals(0, callbacks)
      assertEquals(2, server.requestCount)
    }
  }

  @Test fun forkResponseSelectsNewSession() = runBlocking {
    MockWebServer().use { s ->
      val api = mutationReadyApi(s)
      s.enqueue(MockResponse().setBody("""{"version":"2.0.22"}"""));s.enqueue(MockResponse().setBody("""{"data":{"id":"forked","location":{"directory":"/repo"},"title":"Fork","time":{}}}"""))
      api.health()
      val profile = ServerProfile("server", "Native", s.url("/").toString(), allowCleartext = true)
      val(c,state)=controller(api,LagoonState(profiles=listOf(profile),serverId="server",connected=true,
        capabilities=ApiCapabilities.BASELINE,sessions=listOf(Session("original","/repo","Original",0)),sessionId="original"))
      c.fork().join();assertEquals("forked",state.value.sessionId);assertTrue(state.value.sessions.any{it.id=="forked"})
    }
  }
  @Test fun queuedPromptReturnsToDraftWhenSelectionExpiresBehindSendMutex() = runBlocking {
    MockWebServer().use { server ->
      val (controller, state) = controller(api(server), LagoonState(serverId = "server", connected = false,
        connection = ConnectionStatus(ConnectStage.RETRYING),
        sessions = listOf(Session("s", "/repo", "S", 0), Session("other", "/repo", "Other", 0)), sessionId = "s"))
      controller.send("不能丢失的离线消息").join()
      assertTrue(state.value.messages.any { it.queued })
      state.value = state.value.copy(connected = true, connection = ConnectionStatus(ConnectStage.READY))
      val mutex = LagoonController::class.java.getDeclaredField("sendMutex").apply { isAccessible = true }
        .get(controller) as kotlinx.coroutines.sync.Mutex
      mutex.lock()
      LagoonController::class.java.getDeclaredMethod("flushQueuedSends").apply { isAccessible = true }.invoke(controller)
      // flush has removed the local pending row, but the actual server request is still behind the lock.
      assertTrue(state.value.messages.none { it.queued })
      put(controller, "generation", 2)
      state.value = state.value.copy(sessionId = "other")
      mutex.unlock()
      withTimeout(3_000) { while (state.value.pending("send")) delay(10) }
      val store = LagoonController::class.java.getDeclaredField("store").apply { isAccessible = true }.get(controller) as ServerStore
      assertEquals("不能丢失的离线消息", store.draft("server", "s"))
      assertTrue(List(server.requestCount) { server.takeRequest() }.none { it.requestUrl!!.encodedPath.endsWith("/prompt") })
    }
  }

  @Test fun duplicateQueuedDeliveryRestoresTheComposerInsteadOfDroppingPrompt() = runBlocking {
    MockWebServer().use { server ->
      val (controller, state) = controller(api(server), LagoonState(serverId = "server", connected = false,
        connection = ConnectionStatus(ConnectStage.RETRYING),
        sessions = listOf(Session("s", "/repo", "S", 0)), sessionId = "s"))
      controller.send("重复操作也不能丢草稿").join()
      assertTrue(state.value.messages.any { it.queued })
      state.value = state.value.copy(connected = true, connection = ConnectionStatus(ConnectStage.READY),
        pendingOperations = setOf(operationKey("server", "s", null, "send")))
      LagoonController::class.java.getDeclaredMethod("flushQueuedSends").apply { isAccessible = true }.invoke(controller)
      withTimeout(3_000) { while (state.value.draft != "重复操作也不能丢草稿") delay(10) }
      assertTrue(state.value.messages.none { it.queued })
      assertEquals(0, server.requestCount)
    }
  }

  @Test fun queuedDeliveryWithoutAnOperationClientRestoresTheComposer() = runBlocking {
    MockWebServer().use { server ->
      val (controller, state) = controller(api(server), LagoonState(serverId = "server", connected = false,
        connection = ConnectionStatus(ConnectStage.RETRYING),
        sessions = listOf(Session("s", "/repo", "S", 0)), sessionId = "s"))
      controller.send("连接未建立时保留这句话").join()
      assertTrue(state.value.messages.any { it.queued })
      state.value = state.value.copy(connected = true, connection = ConnectionStatus(ConnectStage.READY))
      put(controller, "api", null)
      LagoonController::class.java.getDeclaredMethod("flushQueuedSends").apply { isAccessible = true }.invoke(controller)
      withTimeout(3_000) { while (state.value.draft != "连接未建立时保留这句话") delay(10) }
      assertTrue(state.value.messages.none { it.queued })
      assertFalse(state.value.pending("send"))
      assertEquals(0, server.requestCount)
    }
  }

  @Test fun queuedSendCannotMixServerAndSession() = runBlocking {
    MockWebServer().use { a -> MockWebServer().use { b ->
      a.dispatcher=object:Dispatcher(){override fun dispatch(r:RecordedRequest):MockResponse = when {
        r.path!!.startsWith("/api/info") -> MockResponse().setBody("""{"version":"2.0.22"}""")
        r.path!!.startsWith("/api/session/sa/prompt") -> MockResponse().setBody("{}").setBodyDelay(350,TimeUnit.MILLISECONDS)
        r.path!!.contains("/prompt") -> MockResponse().setBody("{}")
        else -> MockResponse().setBody("""{"data":[]}""")
      }}
      val aa=api(a);aa.health();a.takeRequest()
      val(c,state)=controller(aa,LagoonState(serverId="server",connected=true,sessions=listOf(Session("sa","/a","A",0)),sessionId="sa"))
      val first=c.send("first");assertTrue(a.takeRequest(2,TimeUnit.SECONDS)!!.path!!.contains("/sa/prompt"))
      val second=c.send("queued on A");delay(80)
      put(c,"generation",2);put(c,"api",api(b))
      state.value=LagoonState(serverId="other",connected=true,sessions=listOf(Session("sb","/b","B",0)),sessionId="sb")
      first.join();second.join()
      val requests=generateSequence { a.takeRequest(100,TimeUnit.MILLISECONDS) }.toList()
      assertFalse(requests.any{it.path!!.contains("/prompt")})
      assertEquals(0,b.requestCount)
    }}
  }
  @Test fun transcriptFailureKeepsCachedFlagAcrossControlRefresh() = runBlocking {
    MockWebServer().use { server ->
      server.dispatcher = object: Dispatcher() { override fun dispatch(request: RecordedRequest): MockResponse {
        return when (request.requestUrl!!.encodedPath) {
          "/api/info" -> MockResponse().setBody("""{"version":"2.0.22"}""")
          "/api/project" -> MockResponse().setBody("""[{"id":"p","canonical":"/repo","sandboxes":[]}]""")
          "/api/session" -> MockResponse().setBody("""{"data":[{"id":"s","location":{"directory":"/repo"},"title":"Task","time":{}}],"cursor":{}}""")
          "/api/session/active" -> MockResponse().setBody("""{"data":{}}""")
          "/api/session/s/message" -> MockResponse().setResponseCode(500)
          else -> MockResponse().setBody("""{"data":[]}""")
        }
      } }
      val api = api(server); api.health()
      val session = Session("s", "/repo", "Task", 0)
      val (controller, state) = controller(api, LagoonState(serverId="server", connected=true,
        projects=listOf(Project("p", "/repo", "P")), projectId="p", sessions=listOf(session), sessionId="s"))
      val cache = LagoonController::class.java.getDeclaredField("cache").apply { isAccessible=true }.get(controller) as OfflineCache
      cache.saveMessages("server", "s", listOf(Message("old", "user", 0, emptyList()))); cache.awaitWrites()
      suspendCoroutine<Unit> { cont ->
        val method=LagoonController::class.java.getDeclaredMethod("loadSession", Session::class.java, Boolean::class.javaPrimitiveType,
          Int::class.javaPrimitiveType, HarnessClient::class.java, Continuation::class.java).apply { isAccessible=true }
        val result=method.invoke(controller, session, false, 1, api, cont)
        if (result !== COROUTINE_SUSPENDED) cont.resume(Unit)
      }
      assertTrue(state.value.cached); assertEquals("old", state.value.messages.single().id)
      refresh(controller)
      assertTrue(state.value.cached); assertTrue(state.value.connected)
    }
  }


  @Test fun outgoingComposerCannotWriteOrSendIntoAnotherSession() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""{"version":"2.0.22"}"""))
      val api = api(server); api.health()
      val (controller, state) = controller(api, LagoonState(serverId="server", connected=true,
        sessions=listOf(Session("new", "/repo", "New", 0)), sessionId="new", draft="new draft"))
      controller.updateDraft("outgoing draft", "server", "old")
      controller.send("outgoing prompt", "server", "old").join()
      assertEquals("new draft", state.value.draft)
      assertEquals(1, server.requestCount)
    }
  }
  @Test fun firstPromptFailureKeepsCreatedSessionDraftAndOldConfiguration() = runBlocking {
    MockWebServer().use { server ->
      server.dispatcher = object: Dispatcher() { override fun dispatch(request: RecordedRequest) = when(request.requestUrl!!.encodedPath) {
        "/api/info" -> MockResponse().setBody("""{"version":"2.0.22"}""")
        "/api/session" -> MockResponse().setBody("""{"data":{"id":"created","location":{"directory":"/repo"},"title":"","time":{}}}""")
        "/api/session/created/prompt" -> MockResponse().setResponseCode(500)
        "/api/session/created/agent" -> MockResponse().setResponseCode(204)
        else -> MockResponse().setBody("""{"data":[]}""")
      } }
      val api = api(server); api.health()
      val (controller, state) = controller(api, LagoonState(serverId="server", connected=true,
        projects=listOf(Project("project", "/repo", "Repo")), projectId="project",
        sessions=listOf(Session("old", "/repo", "Old", 0)), sessionId="old", agent="previous"))
      val store=LagoonController::class.java.getDeclaredField("store").apply { isAccessible=true }.get(controller) as ServerStore
      store.rememberConfiguration("server", "old", SessionConfiguration("previous", agentChanged=true))
      var opened=0
      controller.startSession("", "retry this prompt", "build") { opened++ }.join()
      withTimeout(3_000) { while (state.value.pending("send")) delay(10) }
      assertEquals(1, opened)
      assertEquals("created", state.value.sessionId)
      assertEquals("retry this prompt", state.value.draft)
      assertEquals("retry this prompt", store.draft("server", "created"))
      assertEquals("previous", store.configuration("server", "old").agent)
      assertTrue(store.configuration("server", "old").agentChanged)
      assertEquals(ResourceState.ERROR, state.value.resource("action:send").state)
      val requests=List(server.requestCount) { server.takeRequest() }
      assertEquals(1, requests.count { it.method == "POST" && it.requestUrl!!.encodedPath == "/api/session" })
      assertEquals("build", org.json.JSONObject(requests.single { it.requestUrl!!.encodedPath.endsWith("/agent") }.body.readUtf8()).getString("agent"))
      assertEquals("build", org.json.JSONObject(requests.single { it.requestUrl!!.encodedPath.endsWith("/prompt") }.body.readUtf8()).getJSONObject("metadata").getString("agent"))
      // The failed admission leaves no optimistic row behind.
      assertTrue(state.value.messages.none { it.role == "user" })
    }
  }
  @Test fun draftFirstSendCreatesOnceAndCarriesPhoneAttachmentsIntoTheSession() = runBlocking {
    MockWebServer().use { server ->
      server.dispatcher = object: Dispatcher() { override fun dispatch(request: RecordedRequest) = when(request.requestUrl!!.encodedPath) {
        "/api/info" -> MockResponse().setBody("""{"version":"2.0.22"}""")
        "/api/session" -> MockResponse().setBody("""{"data":{"id":"created","location":{"directory":"/repo"},"title":"","time":{}}}""")
        "/api/session/created/prompt" -> MockResponse().setResponseCode(500)
        "/api/session/created/agent" -> MockResponse().setResponseCode(204)
        else -> MockResponse().setBody("""{"data":[]}""")
      } }
      val api = api(server); api.health()
      val photo = LocalAttachment("a1", "photo.jpg", "image/jpeg", 10, "/nonexistent/a1")
      val (controller, state) = controller(api, LagoonState(serverId="server", connected=true,
        projects=listOf(Project("project", "/repo", "Repo")), projectId="project", pendingAttachments=mapOf(attachmentKey(null) to listOf(photo))))
      controller.startSession("", "", null, null).join()
      withTimeout(3_000) { while (state.value.pending("send") || state.value.pending("create")) delay(10) }
      assertEquals("created", state.value.sessionId)
      assertEquals(listOf(photo), state.value.attachments)
      assertFalse(attachmentKey(null) in state.value.pendingAttachments)
      assertEquals(1, List(server.requestCount) { server.takeRequest() }.count { it.method == "POST" && it.requestUrl!!.encodedPath == "/api/session" })
    }
  }

  @Test fun partiallyCreatedDshDraftKeepsInputAndOpensRecoveredSessionWithoutSending() = runBlocking {
    val profile = ServerProfile("server", "DSH", "https://fixture.invalid", protocol = HarnessProtocol.DSH)
    val created = Session("persisted", "/repo", "Imported", 1, blank = true)
    val photo = LocalAttachment("a1", "photo.jpg", "image/jpeg", 10, "/nonexistent/a1")
    val reads = mutableListOf<String>()
    var creates = 0
    var sends = 0
    val client = object : HarnessClient by OpenCodeApi(profile, "fixture") {
      override suspend fun createSession(directory: String, title: String, workspaceId: String?): Session {
        creates++
        throw ApiException(200, "Failed after creation", "session/workspace-attach-failed",
          org.json.JSONObject().put("sessionId", created.id))
      }

      override suspend fun session(id: String): Session {
        reads += id
        return created
      }

      override suspend fun send(session: Session, text: String, agent: String?, model: ModelChoice?,
        references: List<FileReference>, inline: List<InlineFile>, id: String, delivery: Delivery) { sends++ }
    }
    try {
      val (controller, state) = controller(client, LagoonState(profiles = listOf(profile), serverId = profile.id,
        connected = true, projects = listOf(Project("repo", "/repo", "Repo")), projectId = "repo",
        pendingAttachments = mapOf(attachmentKey(null) to listOf(photo))))
      controller.startSession("Name", "Keep this draft").join()
      val recovery = state.value.dshWorkspaceRecovery()!!
      assertEquals(created.id, recovery.session?.id)
      assertNull(state.value.sessionId)
      assertEquals("Keep this draft", state.value.draft)
      assertEquals(listOf(photo), state.value.attachments)
      controller.startSession("Name", "Keep this draft").join()
      controller.recoverDshWorkspaceSession(recovery).join()
      assertEquals(created.id, state.value.sessionId)
      assertEquals("Keep this draft", state.value.draft)
      assertEquals(listOf(photo), state.value.attachments)
      assertNull(state.value.dshWorkspaceRecovery())
      assertEquals(listOf(created.id), reads)
      assertEquals(1, creates)
      assertEquals(0, sends)
    } finally { client.close() }
  }
  @Test fun scopeIsAFilterThatSurvivesUnknownProjects() {
    val (controller, state) = controller(OpenCodeApi(ServerProfile("server","Server","https://example.invalid"), "x"),
      LagoonState(serverId="server", projects=listOf(Project("p", "/repo", "Repo")), projectId="p"))
    controller.setScope("missing")
    assertEquals(null, state.value.scopeProjectId)
    controller.setScope("p")
    assertEquals("p", state.value.scopeProjectId)
    assertEquals("p", state.value.projectId)
    controller.setScope(null)
    assertEquals(null, state.value.scopeProjectId)
    assertEquals("p", state.value.projectId)
  }
  @Test fun rejectedDeleteKeepsSessionAndDoesNotNavigateAway() = runBlocking {
    MockWebServer().use { server ->
      server.enqueue(MockResponse().setBody("""{"version":"2.0.22"}""")); server.enqueue(MockResponse().setResponseCode(500))
      val api = api(server); api.health()
      val (controller, state)=controller(api, LagoonState(serverId="server", connected=true,
        sessions=listOf(Session("s", "/repo", "Task", 0)), sessionId="s"))
      var navigated=false
      controller.deleteSession { navigated=true }.join()
      assertFalse(navigated); assertEquals("s", state.value.sessionId)
      assertEquals(1, state.value.sessions.size)
      assertEquals(ResourceState.ERROR, state.value.resource("action:delete").state)
    }
  }
  @Test fun notificationTargetOutsideFirstPageResolvesItsParentChain() = runBlocking {
    MockWebServer().use { server ->
      server.dispatcher=object: Dispatcher() { override fun dispatch(request: RecordedRequest) = when(request.requestUrl!!.encodedPath) {
        "/api/info" -> MockResponse().setBody("""{"version":"2.0.22"}""")
        "/api/session/old-child" -> MockResponse().setBody("""{"data":{"id":"old-child","parentID":"old-parent","location":{"directory":"/repo"},"time":{}}}""")
        "/api/session/old-parent" -> MockResponse().setBody("""{"data":{"id":"old-parent","location":{"directory":"/repo"},"time":{}}}""")
        else -> MockResponse().setResponseCode(404)
      } }
      val api=api(server);api.health()
      val (controller,state)=controller(api,LagoonState(serverId="server", connected=true,
        projects=listOf(Project("p","/repo","Repo")),projectId="p",sessionCursors=mapOf("/repo" to "older")))
      var lineage=emptyList<String>()
      controller.resolveSession("old-child") { lineage=it }.join()
      assertEquals(listOf("old-parent","old-child"),lineage)
      assertEquals("old-parent",state.value.parents["old-child"])
      assertTrue(state.value.sessions.any { it.id=="old-parent" })
    }
  }
  @Test fun pendingOperationsBelongToTheirSessionOrApprovalRequest() {
    val key=operationKey("server","a","project","send")
    val state=LagoonState(serverId="server",sessionId="b",projectId="project",pendingOperations=setOf(key,operationKey("server","a","project","permission:approval")))
    assertFalse(state.pending("send"))
    assertTrue(state.pending("permission:approval"))
    assertFalse(state.pending("permission:another"))
  }

  @Test fun olderHistoryUsesTheFullOfficialPageSizeAndAdvancesTheRevision() = runBlocking {
    MockWebServer().use { server ->
      server.dispatcher = object : Dispatcher() { override fun dispatch(request: RecordedRequest): MockResponse {
        val url = request.requestUrl!!
        return when (url.encodedPath) {
          "/api/info" -> MockResponse().setBody("""{"version":"2.0.22"}""")
          "/api/session/s/message" -> if (url.queryParameter("cursor") == null)
            MockResponse().setBody("""{"data":[{"id":"m2","type":"user","time":{"created":2},"text":"b"}],"cursor":{"next":"older"}}""")
          else MockResponse().setBody("""{"data":[{"id":"m1","type":"user","time":{"created":1},"text":"a"}],"cursor":{}}""")
          else -> MockResponse().setBody("""{"data":[]}""")
        }
      } }
      val api = api(server); api.health()
      val session = Session("s", "/repo", "T", 0)
      val (controller, state) = controller(api, LagoonState(serverId = "server", connected = true,
        sessions = listOf(session), sessionId = "s", messages = listOf(Message("m2", "user", 2, emptyList())), messagesCursor = "older"))
      controller.loadOlderMessages().join()
      assertEquals(listOf("m1", "m2"), state.value.messages.map { it.id })
      assertEquals(1, state.value.historyRevision)
      val older = List(server.requestCount) { server.takeRequest() }.first { it.requestUrl!!.queryParameter("cursor") == "older" }
      assertEquals("200", older.requestUrl!!.queryParameter("limit"))
    }
  }

  /** Without a transcript store the server page is widened too: a page never ends the shown history mid-turn. */
  @Test fun olderHistoryIsWidenedToAWholeTurn() = runBlocking {
    MockWebServer().use { server ->
      server.dispatcher = object : Dispatcher() { override fun dispatch(request: RecordedRequest): MockResponse {
        val url = request.requestUrl!!
        return when (url.encodedPath) {
          "/api/info" -> MockResponse().setBody("""{"version":"2.0.22"}""")
          "/api/session/s/message" -> when (url.queryParameter("cursor")) {
            "older" -> MockResponse().setBody("""{"data":[{"id":"m2","type":"assistant","time":{"created":2,"completed":3},"content":[{"type":"text","text":"half"}]}],"cursor":{"next":"older2"}}""")
            "older2" -> MockResponse().setBody("""{"data":[{"id":"m1","type":"user","time":{"created":1},"text":"a"}],"cursor":{"next":"older3"}}""")
            else -> MockResponse().setBody("""{"data":[]}""")
          }
          else -> MockResponse().setBody("""{"data":[]}""")
        }
      } }
      val api = api(server); api.health()
      val session = Session("s", "/repo", "T", 0)
      val (controller, state) = controller(api, LagoonState(serverId = "server", connected = true,
        sessions = listOf(session), sessionId = "s", messages = listOf(Message("m4", "user", 4, emptyList())), messagesCursor = "older"))
      controller.loadOlderMessages().join()
      assertEquals(listOf("m1", "m2", "m4"), state.value.messages.map { it.id })
      assertEquals("older3", state.value.messagesCursor)
      val cursors = List(server.requestCount) { server.takeRequest() }.mapNotNull { it.requestUrl!!.queryParameter("cursor") }
      assertEquals(listOf("older", "older2"), cursors)
    }
  }

  @Test fun replyPermissionTolerates404WhenAlreadySettledElsewhere() = runBlocking {
    MockWebServer().use { server ->
      server.dispatcher = object : Dispatcher() { override fun dispatch(request: RecordedRequest): MockResponse {
        return when (request.requestUrl!!.encodedPath) {
          "/api/info" -> MockResponse().setBody("""{"version":"2.0.22"}""")
          "/api/session/ses_r/permission/per_1/reply" -> MockResponse().setResponseCode(404).setBody("""{"message":"Permission request not found"}""")
          else -> MockResponse().setBody("""{"data":[]}""")
        }
      } }
      val api = api(server); api.health()
      val perm = PermissionRequest("per_1", "ses_r", "/repo", "bash", "ls", emptyList())
      val (controller, state) = controller(api, LagoonState(serverId = "server", connected = true,
        permissions = listOf(perm), tasks = mapOf("ses_r" to TaskState("ses_r", TaskPhase.WAITING_PERMISSION))))
      controller.replyPermission(perm, "once").join()
      assertTrue(state.value.permissions.isEmpty())
      assertFalse(state.value.pending("permission:per_1"))
      assertEquals(TaskPhase.THINKING, state.value.tasks["ses_r"]?.phase)
      assertEquals(0, state.value.summary.waiting)
    }
  }

  @Test fun replyingOrRejectingQuestionRestoresRunningTaskAndSummary() = runBlocking {
    MockWebServer().use { server ->
      server.dispatcher = object : Dispatcher() { override fun dispatch(request: RecordedRequest) =
        if (request.requestUrl!!.encodedPath == "/api/info") MockResponse().setBody("""{"version":"2.0.22"}""")
        else MockResponse().setResponseCode(204)
      }
      val client = api(server); client.health()
      val form = org.json.JSONObject("""{"id":"q1","sessionID":"s","fields":[{"key":"k","type":"string","required":true}]}""").toForm("/repo")
      val (controller, state) = controller(client, LagoonState(serverId = "server", connected = true,
        questions = listOf(form), tasks = mapOf("s" to TaskState("s", TaskPhase.WAITING_QUESTION, "等待你的回答"))))
      controller.replyQuestion(form, listOf(listOf("ok"))).join()
      assertTrue(state.value.questions.isEmpty())
      assertEquals(TaskPhase.THINKING, state.value.tasks["s"]?.phase)
      assertEquals(0, state.value.summary.waiting)
      assertEquals(1, state.value.summary.running)
    }
  }

  @Test fun replyingOnePermissionKeepsOtherPendingPermissionsUntilLastReply() = runBlocking {
    MockWebServer().use { server ->
      server.dispatcher = object : Dispatcher() { override fun dispatch(request: RecordedRequest) =
        if (request.requestUrl!!.encodedPath == "/api/info") MockResponse().setBody("""{"version":"2.0.22"}""")
        else MockResponse().setResponseCode(204)
      }
      val client = api(server); client.health()
      val first = PermissionRequest("p1", "s", "/repo", "shell", "one")
      val second = first.copy(id = "p2")
      val (controller, state) = controller(client, LagoonState(serverId = "server", connected = true,
        permissions = listOf(first, second), tasks = mapOf("s" to TaskState("s", TaskPhase.WAITING_PERMISSION))))
      controller.replyPermission(first, "once").join()
      assertEquals(listOf(second), state.value.permissions)
      assertEquals(TaskPhase.WAITING_PERMISSION, state.value.tasks["s"]?.phase)
      controller.replyPermission(second, "once").join()
      assertEquals(TaskPhase.THINKING, state.value.tasks["s"]?.phase)
      assertEquals(0, state.value.summary.waiting)
    }
  }

  @Test fun initialLoadPullsOlderPagesUntilTheWindowStartsOnAWholeTurn() = runBlocking {
    MockWebServer().use { server ->
      val requests = java.util.Collections.synchronizedList(mutableListOf<String>())
      server.dispatcher = object : Dispatcher() { override fun dispatch(request: RecordedRequest): MockResponse {
        val url = request.requestUrl!!; requests += url.toString()
        return when (url.encodedPath) {
          "/api/info" -> MockResponse().setBody("""{"version":"2.0.22"}""")
          "/api/session/s/inbox" -> MockResponse().setBody("""{"data":[]}""")
          "/api/session/s/message" -> if (url.queryParameter("cursor") == null)
            MockResponse().setBody("""{"data":[{"id":"a1","type":"assistant","time":{"created":2},"content":[{"type":"text","text":"mid"}]}],"cursor":{"next":"older"}}""")
          else MockResponse().setBody("""{"data":[{"id":"u1","type":"user","time":{"created":1},"text":"hi"}],"cursor":{}}""")
          else -> MockResponse().setBody("""{"data":[]}""")
        }
      } }
      val api = api(server); api.health()
      val session = Session("s", "/repo", "T", 0)
      val (controller, state) = controller(api, LagoonState(serverId = "server", connected = true, sessions = listOf(session), sessionId = "s"))
      readTranscript(controller, api, session)
      // The newest page began mid-turn, so one older page was pulled to start on the user turn.
      assertEquals(listOf("u1", "a1"), state.value.messages.map { it.id })
      assertEquals(2, requests.count { it.contains("/api/session/s/message") })
    }
  }

  @Test fun cachePaintedRowsAreReplacedByTheServerPageWhileStreamedRowsSurvive() = runBlocking {
    MockWebServer().use { server ->
      server.dispatcher = object : Dispatcher() { override fun dispatch(request: RecordedRequest): MockResponse {
        val url = request.requestUrl!!
        return when (url.encodedPath) {
          "/api/info" -> MockResponse().setBody("""{"version":"2.0.22"}""")
          "/api/session/s/message" -> MockResponse().setBody("""{"data":[{"id":"u1","type":"user","time":{"created":1},"text":"hi"}],"cursor":{}}""")
          else -> MockResponse().setBody("""{"data":[]}""")
        }
      } }
      val api = api(server); api.health()
      val session = Session("s", "/repo", "T", 0)
      // "gone" was reverted on the server after the cache was written; "live" streamed in during the read.
      val cached = listOf(Message("u1", "user", 1, emptyList()), Message("gone", "assistant", 2, emptyList()))
      val (controller, state) = controller(api, LagoonState(serverId = "server", connected = true, sessions = listOf(session), sessionId = "s",
        messages = cached + Message("live", "assistant", 3, emptyList()), provisionalMessageIds = setOf("u1", "gone"),
        transcriptLoadingSince = 1))
      readTranscript(controller, api, session)
      assertEquals(listOf("u1", "live"), state.value.messages.map { it.id })
      assertTrue(state.value.provisionalMessageIds.isEmpty())
      assertEquals(0L, state.value.transcriptLoadingSince)
    }
  }


  @Test fun firstRoundReadsRunTogetherAndTheTranscriptDoesNotWaitForPendingRequests() = runBlocking {
    MockWebServer().use { server ->
      val firstRound = java.util.concurrent.CountDownLatch(4)
      val transcriptRead = java.util.concurrent.CountDownLatch(1)
      val sequentialFirstRound = java.util.concurrent.atomic.AtomicBoolean(false)
      val transcriptWaitedForPermissions = java.util.concurrent.atomic.AtomicBoolean(false)
      server.dispatcher = object : Dispatcher() { override fun dispatch(request: RecordedRequest): MockResponse {
        val url = request.requestUrl!!
        // Each first-round read holds its response until all four have arrived: a sequential client never gets there.
        fun gate() { firstRound.countDown(); if (!firstRound.await(3, TimeUnit.SECONDS)) sequentialFirstRound.set(true) }
        return when {
          url.encodedPath == "/api/info" -> { gate(); MockResponse().setBody("""{"version":"2.0.22"}""") }
          url.encodedPath == "/openapi.json" -> { gate(); MockResponse().setResponseCode(404) }
          url.encodedPath == "/api/session" && url.queryParameter("parentID") == "null" -> { gate()
            MockResponse().setBody("""{"data":[{"id":"s","projectID":"p","location":{"directory":"/repo"},"time":{"created":1,"updated":1}}],"cursor":{}}""") }
          url.encodedPath == "/api/session/active" -> { gate(); MockResponse().setBody("""{"data":{"s":{}}}""") }
          // The permission read only answers once the transcript was requested.
          url.encodedPath == "/api/session/s/permission" -> {
            if (!transcriptRead.await(3, TimeUnit.SECONDS)) transcriptWaitedForPermissions.set(true)
            MockResponse().setBody("""{"data":[]}""")
          }
          url.encodedPath == "/api/session/s/message" -> { transcriptRead.countDown()
            MockResponse().setBody("""{"data":[{"id":"u1","type":"user","time":{"created":1},"text":"hi"}],"cursor":{}}""") }
          else -> MockResponse().setBody("""{"data":[]}""")
        }
      } }
      val session = Session("s", "/repo", "T", 0, projectId = "p")
      val (controller, state) = controller(api(server), LagoonState(serverId = "server", sessions = listOf(session), sessionId = "s"))
      refresh(controller, controlOnly = false)
      assertFalse("probe, contract, catalog and activity must be read in one round trip", sequentialFirstRound.get())
      assertFalse("the transcript must not wait for pending-request reads", transcriptWaitedForPermissions.get())
      assertTrue(state.value.connected)
      assertEquals(ConnectStage.READY, state.value.connection.stage)
      assertEquals(listOf("u1"), state.value.messages.map { it.id })
    }
  }


  @Test fun aPromptTypedWhileReconnectingIsHeldThenDeliveredOnceTheServerAnswers() = runBlocking {
    MockWebServer().use { server ->
      val prompts = java.util.Collections.synchronizedList(mutableListOf<String>())
      server.dispatcher = object : Dispatcher() { override fun dispatch(request: RecordedRequest): MockResponse {
        val url = request.requestUrl!!
        return when (url.encodedPath) {
          "/api/info" -> MockResponse().setBody("""{"version":"2.0.22"}""")
          "/api/session" -> MockResponse().setBody("""{"data":[{"id":"s","projectID":"p","location":{"directory":"/repo"},"time":{"created":1,"updated":1}}],"cursor":{}}""")
          "/api/session/active" -> MockResponse().setBody("""{"data":{}}""")
          "/api/session/s/prompt" -> { prompts += request.body.readUtf8(); MockResponse().setResponseCode(204) }
          else -> MockResponse().setBody("""{"data":[]}""")
        }
      } }
      val session = Session("s", "/repo", "T", 0, projectId = "p")
      val (controller, state) = controller(api(server), LagoonState(serverId = "server", sessions = listOf(session), sessionId = "s",
        connection = ConnectionStatus(ConnectStage.RETRYING, 1, 2, "连接失败")))
      assertTrue(state.value.canQueueSend)
      var cleared = 0
      controller.send("hello", "server", "s") { cleared++ }.join()
      controller.send("again", "server", "s") { cleared++ }.join()
      // Shown at once as one pending row, the composer is cleared, nothing reached the server yet.
      val pending = state.value.messages.single()
      assertTrue(pending.id.startsWith(PENDING_PREFIX))
      assertEquals("hello\n\nagain", pending.parts.single().text)
      assertEquals(2, cleared)
      assertTrue(prompts.isEmpty())
      assertTrue("等待连接后发送" in TranscriptRows.build(state.value.messages, emptySet(), false).first { it.kind == "user" }.meta)
      // The server answers: the held prompt goes out once, and its placeholder is replaced by the real row.
      refresh(controller, controlOnly = false)
      withTimeout(3_000) { while (prompts.isEmpty() || state.value.pending("send")) delay(10) }
      assertEquals(1, prompts.size)
      assertTrue(prompts.single(), prompts.single().contains("hello\\n\\nagain"))
      assertTrue(state.value.messages.none { it.id.startsWith(PENDING_PREFIX) })
    }
  }

  @Test fun pendingPromptsAreNeverWrittenToTheTranscriptCache() {
    val rows = listOf(Message("m1", "user", 1, emptyList()), Message(PENDING_PREFIX + "x", "user", 2, emptyList(), queued = true))
    assertEquals(listOf("m1"), rows.persistable().map { it.id })
  }

  /** Wires a JDBC-backed transcript store and a live scope, as on a device with an OpenCode server. */
  private fun withTranscriptStore(controller: LagoonController): TranscriptStore {
    val store = testStore()
    put(controller, "transcripts", store); put(controller, "transcriptSync", TranscriptSync(store))
    put(controller, "scope", CoroutineScope(SupervisorJob() + Dispatchers.Unconfined))
    return store
  }
  private suspend fun storeIdle(controller: LagoonController) {
    val dispatcher = LagoonController::class.java.getDeclaredField("storeDispatcher").apply { isAccessible = true }.get(controller) as CoroutineDispatcher
    withContext(dispatcher) { }
  }

  @Test fun openCodeTranscriptsAreKeptVerbatimAndPaintAfterAFailedRead() = runBlocking {
    FakeTimelineServer().use { fake ->
      fake.timeline += FakeTimelineServer.conversation(turns = 2, steps = 3)
      val running = FakeTimelineServer.assistant("still going", completed = false)
      fake.timeline += running
      val api = fake.api()
      val session = Session("ses", "/repo", "Task", 5)
      val (controller, state) = controller(api, LagoonState(profiles = listOf(ServerProfile("server", "Server", "http://fake")),
        serverId = "server", connected = true, sessions = listOf(session), sessionId = "ses"))
      val store = withTranscriptStore(controller)
      readTranscript(controller, api, session)
      storeIdle(controller)
      val stored = store.newest("server", "ses", 100)
      // Everything settled is stored exactly as the server renders it; the running step is not.
      assertEquals(fake.timeline.dropLast(1).map { it.toMessage() }, stored)
      assertEquals(fake.timeline[fake.timeline.size - 2].getString("id"), store.info("server", "ses")!!.watermark)
      assertTrue(store.info("server", "ses")!!.historyComplete)

      fake.server.dispatcher = object : Dispatcher() { override fun dispatch(request: RecordedRequest) = MockResponse().setResponseCode(503) }
      mutable(controller).value = state.value.copy(messages = emptyList())
      readTranscript(controller, api, session)
      assertTrue(state.value.cached)
      assertEquals(stored.map { it.id }, state.value.messages.map { it.id })
    }
  }

  @Test fun aSessionDeletedDuringTheReadIsNotWrittenBack() = runBlocking {
    FakeTimelineServer(latencyMs = 200).use { fake ->
      fake.timeline += FakeTimelineServer.conversation(turns = 1, steps = 2)
      val api = fake.api()
      val session = Session("ses", "/repo", "Task", 5)
      val (controller, _) = controller(api, LagoonState(profiles = listOf(ServerProfile("server", "Server", "http://fake")),
        serverId = "server", connected = true, sessions = listOf(session), sessionId = "ses"))
      val store = withTranscriptStore(controller)
      val read = async(Dispatchers.Default) { readTranscript(controller, api, session) }
      delay(50)
      store.delete("server", "ses")
      read.await()
      storeIdle(controller)
      assertNull(store.info("server", "ses"))
    }
  }

  @Test fun storedHistoryScrollsWithoutAConnection() = runBlocking {
    MockWebServer().use { unreachable ->
      val api = api(unreachable)
      val timeline = FakeTimelineServer.conversation(turns = 30, steps = 9)
      val session = Session("ses", "/repo", "Task", 5)
      val (controller, state) = controller(api, LagoonState(profiles = listOf(ServerProfile("server", "Server", "http://fake")),
        serverId = "server", connected = false, cached = true, sessions = listOf(session), sessionId = "ses"))
      val store = withTranscriptStore(controller)
      store.replace("server", "ses", store.epoch("server", "ses"), timeline.map(::record), olderCursor = null, complete = true, sessionUpdated = 5)
      val (painted, cursor) = TranscriptSync(store).paintWindow("server", "ses")
      mutable(controller).value = state.value.copy(messages = painted, messagesCursor = cursor)
      assertTrue(state.value.olderFromDevice)
      var guard = 0
      while (state.value.messagesCursor != null && guard++ < 20) controller.loadOlderMessages().join()
      assertEquals(timeline.map { it.toMessage() }, state.value.messages)
      assertEquals("no request reached the server", 0, unreachable.requestCount)
    }
  }

  @Test fun blankDraftTextIsKeptWithoutAnOpenSession() {
    val (controller, state) = controller(api(MockWebServer()), LagoonState(serverId = "server", sessionId = null))
    controller.typeDraft("hello", "server", null)
    // The composer reads this back after a rotation or a harness switch on the blank page.
    assertEquals("hello", controller.draftFor("server", null, ""))
    controller.updateDraft("hello", "server", null)
    assertEquals("hello", state.value.draft)
    assertEquals(1, state.value.draftRevision)
    // A different identity (another server or a real session) never borrows the blank draft.
    assertEquals("fallback", controller.draftFor("other", null, "fallback"))
    assertEquals("fallback", controller.draftFor("server", "session", "fallback"))
  }

  @Test fun editingTheBlankDraftDoesNotAddAHomeSessionDraftMarker() {
    val (controller, state) = controller(api(MockWebServer()), LagoonState(serverId = "server", sessionId = null))
    controller.updateDraft("hello", "server", null)
    assertTrue(state.value.draftSessions.isEmpty())
    controller.updateDraft("", "server", null)
    assertTrue(state.value.draftSessions.isEmpty())
  }

  @Suppress("UNCHECKED_CAST")
  private fun mutable(controller: LagoonController) =
    LagoonController::class.java.getDeclaredField("mutable").apply { isAccessible = true }.get(controller) as MutableStateFlow<LagoonState>
  @Test fun anOfflineDraftQueuesTheFirstPromptUntilTheConnectionReturns() = runBlocking {
    MockWebServer().use { server ->
      server.dispatcher = object : Dispatcher() {
        override fun dispatch(request: RecordedRequest): MockResponse = when (request.requestUrl!!.encodedPath) {
          "/api/info" -> MockResponse().setBody("""{"version":"2.0.22"}""")
          "/api/session" -> MockResponse().setBody("""{"data":{"id":"created","location":{"directory":"/repo"},"title":"","time":{}}}""")
          "/api/session/created/agent" -> MockResponse().setResponseCode(204)
          "/api/session/created/prompt" -> MockResponse().setResponseCode(204)
          else -> MockResponse().setBody("""{"data":[]}""")
        }
      }
      val api = api(server); api.health()
      val (controller, state) = controller(api, LagoonState(serverId = "server", connected = false,
        projects = listOf(Project("project", "/repo", "Repo")), projectId = "project"))
      val before = server.requestCount
      controller.startSession("", "queued hello").join()
      delay(100)
      assertEquals("offline draft must not dial", before, server.requestCount)
      state.value = state.value.copy(connected = true)
      LagoonController::class.java.getDeclaredMethod("flushPendingDraft").apply { isAccessible = true }.invoke(controller)
      withTimeout(3_000) { while (state.value.pending("create") || state.value.pending("send")) delay(10) }
      assertEquals("created", state.value.sessionId)
      assertEquals(1, List(server.requestCount) { server.takeRequest() }.count {
        it.method == "POST" && it.requestUrl!!.encodedPath == "/api/session"
      })
      Unit
    }
  }

  @Test fun loadSessionStillCommitsWhenExecutionDirectoryDiffersFromSessionDirectory() = runBlocking {
    MockWebServer().use { server ->
      server.dispatcher = object : Dispatcher() {
        override fun dispatch(request: RecordedRequest): MockResponse = when (request.requestUrl!!.encodedPath) {
          "/api/info" -> MockResponse().setBody("""{"version":"2.0.22"}""")
          "/api/session/s-moved/message" -> MockResponse().setBody(
            """{"data":[{"id":"m1","role":"user","type":"user","text":"hello","time":{"created":100}}],"cursor":{}}"""
          )
          "/api/session/s-moved/inbox" -> MockResponse().setBody("""{"data":[]}""")
          else -> MockResponse().setBody("""{"data":[]}""")
        }
      }
      val client = api(server); client.health()
      // 模拟 openConversation 尚未补读到完整 session（sessions 为空、executionDirectory 回退到 project.directory）
      // 或 session.moved 在请求途中更新了目录的场景
      val (controller, state) = controller(client, LagoonState(
        serverId = "server",
        connected = true,
        projects = listOf(Project("p", "/project-root", "Repo")),
        projectId = "p",
        sessions = listOf(Session("s-moved", "/project-root/worktree-b", "Moved", 10)),
        sessionId = "s-moved",
        resources = mapOf("messages" to ResourceStatus(ResourceState.LOADING)),
        transcriptLoadingSince = 123L
      ))
      readTranscript(controller, client, Session("s-moved", "", "Moved", 10))
      assertEquals(ResourceState.READY, state.value.resource("messages").state)
      assertEquals(0L, state.value.transcriptLoadingSince)
      assertEquals(listOf("m1"), state.value.messages.map { it.id })
    }
  }

  @Test fun blankDraftPreservesTypedKeystrokesAcrossWorkspaceAndDraftReentry() {
    val profileA = ServerProfile("srv-a", "A", "https://a.example")
    val project1 = Project("p1", "/repo-1", "Repo 1", serverId = "srv-a")
    val project2 = Project("p2", "/repo-2", "Repo 2", serverId = "srv-a")
    val store = ServerStore(memoryPreferences(), memoryPreferences(), { it }, { it }) { listOf(profileA) }
    val (controller, state) = controller(api(MockWebServer()), LagoonState(
      profiles = listOf(profileA),
      serverId = "srv-a",
      connected = true,
      projects = listOf(project1, project2),
      projectId = "p1",
      sessionId = null
    ))
    put(controller, "store", store)
    controller.enterDraft("srv-a", "p1", keepComposer = false)
    // 用户在空白页打字只走 typeDraft，不改 state.draft
    controller.typeDraft("这段话切工作区或切设备不能丢", "srv-a", null)
    assertEquals("", state.value.draft)
    // 切换工作区与 keepComposer 重新进入空白页后，刚才敲的字必须写进 state.draft 保留
    controller.chooseWorkspace(project2)
    assertEquals("这段话切工作区或切设备不能丢", state.value.draft)
    controller.typeDraft("再加一句", "srv-a", null)
    controller.enterDraft("srv-a", "p1", keepComposer = true)
    assertEquals("再加一句", state.value.draft)
  }

  @Test fun firstSendInNewSessionDoesNotResurrectSentPromptFromAsyncDraftRestore() = runBlocking {
    MockWebServer().use { server ->
      server.dispatcher = object : Dispatcher() {
        override fun dispatch(request: RecordedRequest): MockResponse = when (request.requestUrl!!.encodedPath) {
          "/api/info" -> MockResponse().setBody("""{"version":"2.0.22"}""")
          "/api/session" -> MockResponse().setBody("""{"data":{"id":"new-sess","location":{"directory":"/repo"},"title":"新会话","time":{}}}""")
          "/api/session/new-sess/prompt" -> MockResponse().setResponseCode(204)
          else -> MockResponse().setBody("""{"data":[]}""")
        }
      }
      val client = api(server); client.health()
      val savedProfile = ServerProfile("server", "Server", server.url("/").toString(), allowCleartext = true)
      val store = ServerStore(memoryPreferences(), memoryPreferences(), { it }, { it }) { listOf(savedProfile) }
      val (controller, state) = controller(client, LagoonState(
        serverId = "server",
        connected = true,
        projects = listOf(Project("p", "/repo", "Repo")),
        projectId = "p"
      ))
      put(controller, "store", store)
      put(controller, "scope", CoroutineScope(SupervisorJob() + Dispatchers.Default))
      controller.startSession("新会话", "第一条提示词").join()
      withTimeout(3_000) { while (state.value.pending("create") || state.value.pending("send")) delay(10) }
      delay(150)
      assertEquals("new-sess", state.value.sessionId)
      assertEquals("发送成功后输入框与草稿必须清空，不得被异步草稿恢复写回", "", state.value.draft)
      assertEquals("", store.draft("server", "new-sess"))
    }
  }

  @Test fun streamingEventsAndDeleteSessionSynchronizeConversationStorePool() {
    val session = Session("s1", "/repo", "Task", 100)
    val initialMsg = Message("m1", "assistant", 100, listOf(MessagePart("p1", "text", text = "Hello")))
    val (controller, state) = controller(api(MockWebServer()), LagoonState(
      serverId = "server",
      connected = true,
      sessions = listOf(session),
      sessionId = "s1",
      messages = listOf(initialMsg),
      resources = mapOf("messages" to ResourceStatus(ResourceState.READY))
    ))
    val handleEvent = LagoonController::class.java.getDeclaredMethod("handleEvent", ServerEvent::class.java).apply { isAccessible = true }
    handleEvent.invoke(controller, ServerEvent(
      id = "evt-delta",
      directory = "/repo",
      type = "session.text.delta",
      properties = org.json.JSONObject().put("sessionID", "s1").put("assistantMessageID", "m1").put("delta", " world"),
      created = 101
    ))
    assertEquals("Hello world", state.value.messages.single().parts.single().text)
    assertEquals("流式增量必须同步记录到 ConversationStorePool", "Hello world",
      controller.conversationPool.get("server", "s1")?.messages?.single()?.parts?.single()?.text)

    handleEvent.invoke(controller, ServerEvent(
      id = "evt-del",
      directory = "/repo",
      type = "session.deleted",
      properties = org.json.JSONObject().put("sessionID", "s1"),
      created = 102
    ))
    assertNull("会话删除事件必须同步驱逐 ConversationStorePool 槽位", controller.conversationPool.get("server", "s1"))
  }

  @Test fun stoppingBackgroundJobCannotMutateAnotherServersSameNamedJob() = runBlocking {
    val entered = CompletableDeferred<Unit>()
    val release = CompletableDeferred<Unit>()
    val client = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(HarnessClient::class.java)) { _, method, args ->
      when (method.name) {
        "capabilities" -> ApiCapabilities(stopShell = true)
        "removeShell" -> {
          @Suppress("UNCHECKED_CAST")
          val continuation = args!!.last() as Continuation<Unit>
          entered.complete(Unit)
          launch { release.await(); continuation.resume(Unit) }
          COROUTINE_SUSPENDED
        }
        else -> error("unexpected ${method.name}")
      }
    } as HarnessClient
    val original = ShellJob("job", "owner", "first", 1, "/first")
    val other = original.copy(command = "second", directory = "/second")
    val (controller, state) = controller(client, LagoonState(serverId = "first", shells = mapOf("job" to original)))
    val operationScope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
    put(controller, "scope", operationScope)
    try {
      val stopping = controller.stopShell(original)
      entered.await()
      put(controller, "generation", 2)
      state.value = LagoonState(serverId = "second", shells = mapOf("job" to other))
      release.complete(Unit)
      stopping.join()
      assertEquals(other, state.value.shells["job"])
      assertNull(state.value.error)
    } finally { operationScope.cancel() }
  }

  @Test fun delayedProjectLookupCannotPersistIntoAReplacementRouteOrChangeItsLocation() = runBlocking {
    val entered = CompletableDeferred<Unit>()
    val release = CompletableDeferred<Unit>()
    val client = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(HarnessClient::class.java)) { _, method, args ->
      when (method.name) {
        "isClosed" -> false
        "projectAt" -> {
          @Suppress("UNCHECKED_CAST") val continuation = args!!.last() as Continuation<Project?>
          entered.complete(Unit)
          launch { release.await(); continuation.resume(Project("old-result", "/old", "Old route")) }
          COROUTINE_SUSPENDED
        }
        else -> error("unexpected ${method.name}")
      }
    } as HarnessClient
    val profile = ServerProfile("server", "Server", "https://old.example")
    val (controller, state) = controller(client, LagoonState(profiles = listOf(profile), serverId = profile.id,
      connected = true, projectId = "new-project"))
    val store = LagoonController::class.java.getDeclaredField("store").apply { isAccessible = true }.get(controller) as ServerStore
    store.select(profile.id, "new-project", "new-session")
    val job = controller.addProject("/old")
    entered.await()
    val replacement = profile.copy(url = "https://replacement.example")
    state.value = state.value.copy(profiles = listOf(replacement)) // same ID and controller generation
    release.complete(Unit)
    job.join()
    assertTrue(store.localProjects(profile.id).isEmpty())
    assertEquals("new-project", store.selectedProject(profile.id))
    assertEquals("new-session", store.selectedSession(profile.id))
    assertEquals("new-project", state.value.projectId)
    assertNull(state.value.error)
  }

  @Test fun delayedSessionDeleteCannotEraseReplacementRoutesDraftAndCaches() = runBlocking {
    val entered = CompletableDeferred<Unit>()
    val release = CompletableDeferred<Unit>()
    val client = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(HarnessClient::class.java)) { _, method, args ->
      when (method.name) {
        "isClosed" -> false
        "deleteSession" -> {
          @Suppress("UNCHECKED_CAST") val continuation = args!!.last() as Continuation<Unit>
          entered.complete(Unit)
          launch { release.await(); continuation.resume(Unit) }
          COROUTINE_SUSPENDED
        }
        else -> error("unexpected ${method.name}")
      }
    } as HarnessClient
    val profile = ServerProfile("server", "Server", "https://old.example")
    val session = Session("same-session", "/new", "Replacement data", 1)
    val (controller, state) = controller(client, LagoonState(profiles = listOf(profile), serverId = profile.id,
      connected = true, sessions = listOf(session), sessionId = session.id, pinned = setOf(session.id)))
    val store = LagoonController::class.java.getDeclaredField("store").apply { isAccessible = true }.get(controller) as ServerStore
    store.rememberDraft(profile.id, session.id, "unsent replacement draft")
    store.rememberPinnedSessions(profile.id, setOf(session.id))
    val job = controller.deleteSession()
    entered.await()
    val replacement = profile.copy(url = "https://replacement.example")
    state.value = state.value.copy(profiles = listOf(replacement))
    release.complete(Unit)
    job.join()
    assertEquals("unsent replacement draft", store.draft(profile.id, session.id))
    assertEquals(setOf(session.id), store.pinnedSessions(profile.id))
    assertEquals(session.id, state.value.sessionId)
    assertEquals(listOf(session), state.value.sessions)
    assertNull(state.value.error)
  }

  @Test fun jobOutputCapabilityWorksForLoopbackAndSshProfiles() {
    for (deviceId in listOf(null, "ssh-host")) {
      var called = false
      val client = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(HarnessClient::class.java)) { _, method, args ->
        when (method.name) {
          "capabilities" -> ApiCapabilities(jobOutputStream = true)
          "followJobOutput" -> {
            called = true
            assertEquals("owner", args!![0]); assertEquals("job", args[1])
            @Suppress("UNCHECKED_CAST")
            val update = args[2] as (String, Boolean, Boolean) -> Unit
            update("hello", true, false)
            update(" world", false, true)
            true
          }
          else -> error("unexpected ${method.name}")
        }
      } as HarnessClient
      val profile = ServerProfile("server", "DSH", "https://fixture", protocol = HarnessProtocol.DSH, deviceId = deviceId)
      val (controller, state) = controller(client, LagoonState(serverId = "server", profiles = listOf(profile)))
      val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
      put(controller, "scope", scope)
      try {
        controller.openShellOutput(ShellJob("job", "owner", "cmd", 1, "/repo"))
        assertTrue(called)
        assertEquals("hello world", state.value.shellOutput?.text)
        assertEquals(false, state.value.shellOutput?.loading)
        assertEquals(false, state.value.shellOutput?.running)
        assertNull(state.value.shellOutput?.error)
      } finally { controller.closeShellOutput(); scope.cancel() }
    }
  }

}
