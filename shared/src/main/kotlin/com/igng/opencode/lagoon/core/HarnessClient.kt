package com.igng.opencode.lagoon.core

import kotlinx.coroutines.flow.Flow

/** Pending question cards and the session IDs for which absence was checked. */
data class QuestionRecovery(val questions: List<QuestionRequest>, val verifiedSessionIds: Set<String>)

enum class StopResult { REQUESTED, NOT_INTERRUPTED, INTERRUPTED }

enum class ActivityScope { COMPLETE, OBSERVED, UNAVAILABLE }

data class SettledTurn(val id: String, val outcome: String)

data class ActivityRead(
  val active: Set<String>,
  val scope: ActivityScope = ActivityScope.COMPLETE,
  val turns: Map<String, String> = emptyMap(),
  val settled: Map<String, SettledTurn> = emptyMap()
)

/**
 * 一个 harness 客户端。
 *
 * OpenCode（[OpenCodeApi]）、DeepSeek Harness（[DshApi]）、Codex（[CodexApi]）与 ACP（[AgyApi]）
 * 各自实现同一套方法面，控制器与 UI 因此完全与协议无关：读列表、发消息、中止、审批、事件流都走这里。
 */
sealed interface QueueAction {
  data class Edit(val text: String) : QueueAction {
    internal val replacementId = MessageIds.ascending()
    // Kept with the user's edit until an exact admission is known.
    @Volatile internal var replacement: QueuedPromptReplacement? = null
  }
  data object Remove : QueueAction
  data object Steer : QueueAction
}

interface HarnessClient {
  /** Releases transport-owned sockets and cryptographic state; safe to call more than once. */
  fun close() = Unit

  /** A carrier owner may wait for bounded business-ownership handoffs before destroying its tunnel. */
  suspend fun awaitClosed() = Unit

  /** True after [close] or after the shared Remote session was released. */
  val isClosed: Boolean get() = false

  fun capabilities(): ApiCapabilities

  suspend fun discoverCapabilities(): ApiCapabilities

  /** 连通性探测；返回服务端可读的版本描述。 */
  suspend fun health(): String
  /** Called after this same client has successfully returned its first session page. */
  suspend fun healthAfterCatalog(): String = health()

  suspend fun projects(): List<Project>

  /** Explicit Codex project registration; null means that this harness has no such operation. */
  suspend fun createCodexProject(path: String): Project? = null

  /** Fresh native OpenCode metadata, including archived projects; never local registrations. */
  suspend fun openCodeProjects(): List<OpenCodeProjectInfo>? = null
  suspend fun updateOpenCodeProject(expected: OpenCodeProjectInfo, edit: OpenCodeProjectEdit): OpenCodeProjectInfo? = null
  suspend fun openCodeWorktrees(expected: OpenCodeProjectInfo): List<OpenCodeWorktree>? = null
  suspend fun createOpenCodeWorktree(expected: OpenCodeProjectInfo, input: OpenCodeWorktreeCreate): OpenCodeWorktree? = null
  suspend fun removeOpenCodeWorktree(expected: OpenCodeProjectInfo, worktree: OpenCodeWorktree, force: Boolean = false): Boolean? = null
  /** Native reconciliation is a write, not a read-only inventory refresh. */
  suspend fun refreshOpenCodeWorktrees(expected: OpenCodeProjectInfo): Boolean? = null

  /** Fresh Host-owned registrations; null means unsupported, not an empty catalog. */
  suspend fun serverWorkspaces(): List<ServerWorkspace>? = null
  suspend fun registerWorkspace(path: String): WorkspaceRegistration? = null
  /** Snapshot preflight only: the native Host has no atomic compare-and-swap/revision contract. */
  suspend fun renameWorkspace(expected: ServerWorkspace, title: String): ServerWorkspace? = null
  /** Removes the registration only; files and Sessions are retained by the Host. */
  suspend fun deleteWorkspace(expected: ServerWorkspace): Boolean? = null
  /** Null anchor means move to the end of the Host's display order. */
  suspend fun moveWorkspace(expected: ServerWorkspace, before: ServerWorkspace?): List<String>? = null

  /**
   * 行内展示用的项目/工作区标题，绝不参与筛选、计数或新建会话目标。
   * 已经持续维护工作区清单的 harness 直接返回本地清单，不额外开流；其余可以按需做一次廉价读取。
   */
  suspend fun projectsForDisplay(): List<Project> = projects()
  suspend fun projectsForDisplay(firstPage: ApiPage<Session>): List<Project> = projectsForDisplay()
  suspend fun displayProjectCatalog(firstPage: ApiPage<Session>): DisplayProjectCatalog =
    DisplayProjectCatalog(projectsForDisplay(firstPage), firstPage.notice)

  suspend fun session(id: String): Session

  /** Explicit server-side literal content search; null means unsupported, never an empty result. */
  suspend fun searchSessionContent(query: String): SessionContentSearchResult? = null

  /** Resolve a clicked hit's current metadata; DSH requires a fresh authorized listing. */
  suspend fun searchResultSession(id: String): Session? = session(id)

  suspend fun projectAt(directory: String): Project?

  suspend fun rootSessionsPage(directory: String? = null, cursor: String? = null, size: Int = 100): ApiPage<Session>

  /** Set or clear the selected Codex thread independently of read acknowledgements. */
  suspend fun selectCodexSession(session: Session?) = Unit
  /** Refresh the bounded Codex background subscription lease; selectedId is the live foreground target. */
  suspend fun monitorCodexSessions(active: List<Session>, selectedId: () -> String?) = Unit

  suspend fun viewSession(session: Session, idle: Long)

  suspend fun messagesPage(id: String, cursor: String? = null, size: Int = 20): ApiPage<Message>

  /**
   * True when [messageRecords] returns each message's wire form and the protocol pages a stable,
   * server-ordered timeline, so the device may keep a verified copy (see [TranscriptSync]).
   */
  val cacheableTranscripts: Boolean get() = false

  /** [messagesPage] with each message's wire JSON when [cacheableTranscripts]; null `raw` otherwise. */
  suspend fun messageRecords(id: String, cursor: String? = null, size: Int = 20): ApiPage<MessageRecord> =
    messagesPage(id, cursor, size).let { page -> ApiPage(page.items.map { MessageRecord(it, null) }, page.next) }

  /** Allows a saved session's confirmed cwd to be used when the protocol cannot enumerate history. */
  suspend fun messageRecords(session: Session, cursor: String? = null, size: Int = 20): ApiPage<MessageRecord> =
    messageRecords(session.id, cursor, size)

  suspend fun inbox(id: String): List<Message>

  /**
   * [inbox] plus the conversation's durable todo list and goal, when the harness projects them.
   * DSH reads all three from one `session/projections` round trip, so opening a conversation costs
   * no extra request; other harnesses fall back to [inbox] alone.
   */
  suspend fun composerContext(id: String): ComposerContext = ComposerContext(inbox = inbox(id))

  /** Edits/removes/steers a still-queued prompt. False when the harness has no queue RPC. */
  suspend fun updateQueue(sessionId: String, itemId: String, action: QueueAction): Boolean = false

  /**
   * Streams one background job's output (`job/follow`), appending text and reporting running/finished.
   * Returns false when the harness has no such stream.
   */
  suspend fun followJobOutput(
    sessionId: String,
    jobId: String,
    onUpdate: (text: String, running: Boolean, finished: Boolean) -> Unit
  ): Boolean = false

  /** Sends one follow-up to a continuable subagent child. False when unsupported. */
  suspend fun promptSubagent(parentId: String, childId: String, text: String): Boolean = false

  /** Official plugin inventory; empty when the harness has no plugin channel. */
  suspend fun pluginBundles(): List<DshPluginBundle> = emptyList()
  suspend fun pluginEntries(): List<DshPluginEntry> = emptyList()
  suspend fun setPluginBundle(name: String, enabled: Boolean): Boolean = false
  suspend fun setPluginEntry(entryId: String, enabled: Boolean): Boolean = false

  /** Host credential metadata; values are never returned. */
  suspend fun credentialStatus(refs: List<String>): Map<String, DshCredentialStatus> = emptyMap()
  suspend fun setCredential(ref: String, value: String): Boolean = false
  suspend fun clearCredential(ref: String): Boolean = false

  /** Session goal, when the harness exposes durable goals. */
  suspend fun goal(sessionId: String): DshGoal? = null
  suspend fun createGoal(sessionId: String, objective: String, maxRounds: Int? = null): Boolean = false
  /** Long-cap entry point; legacy clients may only represent an Int-sized cap. */
  suspend fun createGoalWithLimit(sessionId: String, objective: String, maxRounds: Long? = null): Boolean =
    if (maxRounds == null || maxRounds in 1L..Int.MAX_VALUE.toLong())
      createGoal(sessionId, objective, maxRounds?.toInt()) else false
  /** Edit the exact current revision without changing phase or resuming continuation. */
  suspend fun editGoal(
    sessionId: String, id: String, revision: Int, objective: String? = null, maxRounds: Long? = null
  ): DshGoal? = null
  suspend fun goalAction(sessionId: String, id: String, revision: Int, action: String): Boolean = false

  /** PDF/image bytes, or Office converted to PDF; null when the harness cannot preview this path. */
  suspend fun previewFile(directory: String, path: String, session: Session?): FilePreview? = null

  /** Legacy active-only reminders bound to this Session. */
  suspend fun schedules(sessionId: String): List<DshSchedule> = emptyList()
  /** All reminders with original owner/status; null means unsupported, not an empty catalog. */
  suspend fun scheduleCatalog(): List<DshSchedule>? = null
  suspend fun scheduleHistory(
    sessionId: String, id: String, before: String? = null, limit: Int = 20
  ): ScheduleHistoryPage? = null
  suspend fun deleteSchedule(sessionId: String, id: String): ScheduleDeleteResult? = null
  suspend fun updateSchedule(
    sessionId: String, id: String, expected: ScheduleRecord,
    title: String? = null, prompt: String? = null, change: ScheduleTimingChange? = null
  ): ScheduleUpdateResult? = null

  /** Creates one custom model route in the Host's pi-ai settings; false when unsupported. */
  suspend fun createProviderRoute(
    route: String, displayName: String, api: String, baseUrl: String,
    apiKeyEnv: String, modelId: String, apiKey: String
  ): Boolean = false

  /** Includes admitted internal inputs (e.g. compaction/move) which have no transcript row. */
  suspend fun hasPendingInput(id: String): Boolean = inbox(id).isNotEmpty()

  suspend fun activeSessions(): Set<String>

  /** Settled results are tied to the tracked run for the corresponding session. */
  suspend fun readActivity(tracked: Map<String, TaskState>): ActivityRead = ActivityRead(activeSessions())

  suspend fun shells(directory: String): List<ShellJob>

  /** The scope stays explicit even if two Sessions have the same directory. */
  suspend fun terminals(scope: TerminalScope): List<NativeTerminal> = when (scope) {
    is TerminalScope.Location -> terminals(scope.directory)
    is TerminalScope.Session -> throw ApiException(501, "此 harness 不支持会话归属终端")
  }
  suspend fun createTerminal(scope: TerminalScope): NativeTerminal = when (scope) {
    is TerminalScope.Location -> createTerminal(scope.directory)
    is TerminalScope.Session -> throw ApiException(501, "此 harness 不支持会话归属终端")
  }
  suspend fun resizeTerminal(scope: TerminalScope, id: String, cols: Int, rows: Int): NativeTerminal = when (scope) {
    is TerminalScope.Location -> resizeTerminal(scope.directory, id, cols, rows)
    is TerminalScope.Session -> throw ApiException(501, "会话终端尺寸必须经当前可写附着按序确认")
  }
  suspend fun renameTerminal(scope: TerminalScope, id: String, title: String): NativeTerminal = when (scope) {
    is TerminalScope.Location -> renameTerminal(scope.directory, id, title)
    is TerminalScope.Session -> throw ApiException(501, "此 harness 不支持会话归属终端")
  }
  suspend fun closeTerminal(scope: TerminalScope, id: String): Unit = when (scope) {
    is TerminalScope.Location -> closeTerminal(scope.directory, id)
    is TerminalScope.Session -> throw ApiException(501, "此 harness 不支持会话归属终端")
  }
  suspend fun attachTerminal(scope: TerminalScope, id: String): TerminalAttachment = when (scope) {
    is TerminalScope.Location -> attachTerminal(scope.directory, id)
    is TerminalScope.Session -> throw ApiException(501, "此 harness 不支持会话归属终端")
  }

  /** Native interactive PTYs; unsupported harnesses fail explicitly rather than creating a shell job. */
  suspend fun terminals(directory: String): List<NativeTerminal> = throw ApiException(501, "此 harness 不支持原生终端")
  /** Only an explicit caller action may create a terminal; the server chooses its default shell. */
  suspend fun createTerminal(directory: String): NativeTerminal = throw ApiException(501, "此 harness 不支持原生终端")
  suspend fun resizeTerminal(directory: String, id: String, cols: Int, rows: Int): NativeTerminal =
    throw ApiException(501, "此 harness 不支持原生终端")
  suspend fun renameTerminal(directory: String, id: String, title: String): NativeTerminal =
    throw ApiException(501, "此 harness 不支持原生终端")
  suspend fun closeTerminal(directory: String, id: String): Unit = throw ApiException(501, "此 harness 不支持原生终端")
  suspend fun attachTerminal(directory: String, id: String): TerminalAttachment = throw ApiException(501, "此 harness 不支持原生终端")

  /**
   * One shell command including its terminal status. OpenCode exposes this as `GET /api/shell/{id}`;
   * harnesses without a shell route return null and the UI hides the output action.
   */
  suspend fun shellInfo(id: String, directory: String): ShellSnapshot? = null

  /** Captured output page at an absolute byte cursor. Null when the harness has no shell output route. */
  suspend fun shellOutput(id: String, directory: String, cursor: Long? = null, limit: Int = SHELL_OUTPUT_PAGE): ShellOutput? = null

  /** Terminate/remove a shell command and its retained output. */
  suspend fun removeShell(id: String, directory: String) = Unit

  /**
   * Creates a session. [workspaceId] is the server's workspace identity for DSH hosts: without it
   * the Host creates an ungrouped session that other clients cannot see. Harnesses with a single
   * directory namespace ignore it.
   */
  suspend fun createSession(directory: String, title: String, workspaceId: String? = null): Session

  suspend fun renameSession(session: Session, title: String)

  suspend fun setArchived(session: Session, archived: Boolean, now: Long = System.currentTimeMillis())

  suspend fun deleteSession(session: Session)

  suspend fun forkSession(session: Session): Session
  /** Exact native history boundary; no row-index or cross-protocol emulation. */
  suspend fun forkSession(session: Session, boundary: ForkBoundary): Session =
    throw ApiException(501, "此服务未声明指定历史边界分叉")

  suspend fun abort(session: Session): StopResult

  suspend fun compact(session: Session)

  suspend fun revert(session: Session, messageId: String)

  suspend fun unrevert(session: Session)

  suspend fun send(
    session: Session,
    text: String,
    agent: String? = null,
    model: ModelChoice? = null,
    references: List<FileReference> = emptyList(),
    inline: List<InlineFile> = emptyList(),
    id: String = MessageIds.ascending(),
    delivery: Delivery = Delivery.STEER
  )

  suspend fun command(
    session: Session,
    name: String,
    arguments: String,
    agent: String? = null,
    model: ModelChoice? = null,
    references: List<FileReference> = emptyList(),
    inline: List<InlineFile> = emptyList(),
    delivery: Delivery = Delivery.STEER
  )

  suspend fun agents(directory: String): List<AgentChoice>

  suspend fun commands(directory: String): List<CommandChoice>

  suspend fun modelCatalog(directory: String): List<ModelInfo>

  /** Some protocols negotiate their model choices per session rather than per directory. */
  suspend fun modelCatalogForSession(directory: String, session: Session?): List<ModelInfo> = modelCatalog(directory)

  /**
   * 可选的权限模式目录（DSH：`permissionPresets/catalog`）。空列表＝该 harness 没有这个概念，
   * 界面不显示选择器。
   */
  suspend fun permissionPresets(directory: String): List<PermissionPresetChoice> = emptyList()

  /** 切换一个会话的权限模式（DSH：执行 `/permission <value>`）；不支持的 harness 返回 false。 */
  suspend fun setPermission(session: Session, value: String): Boolean = false

  /** 服务端记录的置顶会话（DSH：`workspace/follow` 的 `pinnedSessionIds`）；null＝该 harness 没有。 */
  suspend fun serverPinnedSessions(): Set<String>? = null

  /** 把置顶同步到服务端（DSH：`workspace/pinSession` / `unpinSession`）；不支持返回 false。 */
  suspend fun setSessionPinned(session: Session, pinned: Boolean): Boolean = false

  suspend fun sessionPermissions(session: Session): List<PermissionRequest>

  suspend fun pendingPermissions(directory: String): List<PermissionRequest>

  suspend fun forms(directory: String): List<QuestionRequest>

  /** Durable continued questions can remain answerable while their session is idle. */
  val recoverableQuestions: Boolean get() = false
  /** One binding-wide question reconciliation, with durable identities still relevant to the UI. */
  suspend fun recoverQuestions(sessionIds: Set<String>): QuestionRecovery = QuestionRecovery(forms(""), emptySet())

  suspend fun replyPermission(request: PermissionRequest, reply: String)

  suspend fun replyQuestion(request: QuestionRequest, answers: List<List<String>>)

  suspend fun rejectQuestion(request: QuestionRequest)

  /** Presentation ownership is separate from monitoring; only the visible foreground reader may claim a timed question. */
  fun questionPresentation(sessionId: String?, foreground: Boolean) {}
  fun questionFocus(id: String, focused: Boolean) {}
  fun questionEngage(id: String) {}
  fun questionTakeTime(id: String) {}

  suspend fun children(session: Session): List<Session>

  suspend fun diff(session: Session): List<FileChange>

  /**
   * 工作区文件浏览。[session] 是可选的文件访问身份：DSH 的 `workspaceFiles` 需要会话
   * （`workspaceFileScopeId`），OpenCode 按目录读取、忽略该参数。
   */
  suspend fun files(directory: String, path: String, session: Session? = null): List<FileNode>

  suspend fun fileContent(directory: String, path: String, session: Session? = null): FileContent

  suspend fun searchFiles(directory: String, query: String, session: Session? = null): List<String>

  /**
   * Full content subscription. Only the selected connection may watch content; background monitors
   * call [setContentWatching] with `false` so they keep the control stream but do not open a
   * `session/follow` for every running session.
   */
  fun events(onOpen: () -> Unit = {}): Flow<ServerEvent>

  /**
   * Enables or disables the expensive half of [events] (workspace stream and per-session follows).
   * The selected harness is the only one that needs it; background monitoring only needs control
   * events (running state, permissions, results). Default: no-op for harnesses whose event stream is
   * already cheap.
   */
  fun setContentWatching(enabled: Boolean) {}

  /**
   * Live server workspace titles, when the harness maintains them. The controller uses this to make
   * a newly created/renamed workspace selectable without waiting for the next catalog reconciliation.
   */
  val workspaceUpdates: Flow<List<Project>>? get() = null

  /** Low-cardinality transport step for the connection strip (SSH bootstrap, relay handshake). */
  fun transportStatus(): String? = null

  companion object {
    /** 一次消息翻页的默认条数。 */
    const val MESSAGE_PAGE = 20

    /** 一次历史回补（向更早方向）的默认条数。 */
    const val HISTORY_PAGE = 200

    /** 后台 shell 输出一次读取的字节数；界面只保留最近一页，避免长任务占满内存。 */
    const val SHELL_OUTPUT_PAGE = 64 * 1024
  }
}

data class DisplayProjectCatalog(val projects: List<Project>, val notice: String? = null)

/** Reuse the current ACP list as the authorization probe. A catalog parse failure can still use the raw probe. */
internal suspend fun HarnessClient.healthAfterCatalog(firstPage: Result<ApiPage<Session>>): String {
  val failure = firstPage.exceptionOrNull() ?: return healthAfterCatalog()
  if (failure is ApiException && failure.status in setOf(401, 403)) throw failure
  return health()
}

/** One timeline message and, when the protocol has one, its wire JSON exactly as the server sent it. */
data class MessageRecord(val message: Message, val raw: org.json.JSONObject?)

/**
 * Durable values the open conversation shows beside its composer.
 *
 * [todos] is null when the harness exposes no `todos` projection (an older Host, or another
 * harness); an empty list means the Host cleared the list. [goal] has no process-local activation:
 * that only comes from a live `goals/get` read.
 */
data class ComposerContext(
  val inbox: List<Message> = emptyList(),
  val todos: List<DshTodo>? = null,
  val goal: DshGoal? = null
)

/** 按 Harness 协议与 SSH 工厂创建对应的客户端。 */
fun createHarnessClient(
  profile: ServerProfile,
  credentials: ServerCredentials = ServerCredentials(profile.username),
  callTimeoutSeconds: Long = 60,
  onCookie: (String) -> Unit = {},
  /** App-provided factory for SSH devices (`deviceId != null`); shared/ has no Android SSH implementation. */
  sshClientFactory: ((ServerProfile, ServerCredentials) -> HarnessClient)? = null
): HarnessClient {
  if (profile.deviceId != null) {
    return sshClientFactory?.invoke(profile, credentials) ?: throw IllegalStateException("SSH backend 尚未配置")
  }
  // Direct loopback HTTP fallback is retained only for local JVM protocol unit tests.
  return when (profile.protocol) {
    HarnessProtocol.OPENCODE_NATIVE -> OpenCodeApi(profile, credentials, callTimeoutSeconds)
    HarnessProtocol.DSH -> DshApi(profile, credentials, callTimeoutSeconds, onCookie)
    HarnessProtocol.CODEX, HarnessProtocol.ANTIGRAVITY_ACP, HarnessProtocol.OPENCODE_ACP ->
      throw IllegalStateException("${profile.protocol.label} 需要通过 SSH 设备连接")
  }
}
