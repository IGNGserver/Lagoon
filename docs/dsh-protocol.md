# DeepSeek Harness 协议适配（dsh web）

> v6 起的连接入口见 [设备模型](DEVICE_MODEL.md) 与 [SSH 设备](SSH_HOSTS.md)。本文中的 Remote 配对、签名密钥模式和凭据落盘记录适用于旧版。当前 SSH 从启动记录读取令牌，浏览器 Cookie 仅保留在对应运行链路的内存中。旧令牌被拒后，旧 Cookie 只尝试一次，并通过受保护读取确认可用。两者均失效时，同一 Harness 会重读启动记录。

本文记录 Lagoon 的 DSH 适配所依赖的 Host 契约。所有条目都在真实实例上核对过：
`@deepseek-ai/dsh@0.2.0-rc.2`（npm `latest`）与源码 `deepseek-ai/deepseek-harness` master
（2026-10 的 `0.2.1-rc.2` 线）。DSH 处于 developer preview，协议可能破坏性变化；本文件
描述当前支持的形状，代码按「方法级探测 + 明确降级」处理漂移。

## 支持范围

- 目标表面是 `dsh web`（`dsh --profile web`）暴露的 Typert RPC Gateway。
- 同一套 RPC 也是官方 Web UI 的客户端协议；CLI/MCP 走 `/connect` 时同样落到这里。
- `dsh sdk` / `dsh acp` / `headless` 是 stdio 表面，能力远小于 Gateway，不在适配范围。
- 其他 surface（`tui`）与 `dsh web` 共用 `$DSH_HOME` 的会话存储，但运行状态、审批
  瀑布只在各自的进程内可见。

## 鉴权

- 启动令牌（launch token）每个进程随机生成，只出现在 `dsh web` 打印的 URL 里。
- **浏览器式交换（主路线）**：`GET /?token=<token>` → `303` + `Set-Cookie: dsh-auth-<hash>=v1.<payload>.<sig>`
  （也见过 `302`）。Cookie 30 天有效（`cookieMaxAgeDays`），签名密钥持久化在
  `$DSH_HOME/.credentials.yaml`，因此 **dsh 重启后仍然有效**；对应「共享浏览器 Peer」，
  `interactions=answer`，可回答审批/问答。
- **API Peer 交换（备选）**：`GET /connect?token=<token>&interactions=answer|none` →
  302 + API Cookie。仅 0.2.1 线起提供（0.2.0-rc.2 上为 404）。该 Cookie 绑定独立 Peer，
  生命周期 WebSocket 关闭或 Host 重启后失效，必须重新 connect。
- 每个请求都要求 `Host` 属于 loopback / 监听绑定 IP / `--trusted-host` 之一（否则 403），
  未认证返回 401。Cookie 按 authority（host:port，TLS 时含 scheme）绑定。

### Lagoon 的登录保持

源码依据：dsh `packages/client/connection/src/browser-auth.ts`（2026-10 master）。

- 启动令牌是**每个进程随机生成、从不落盘**的；dsh 一重启旧令牌就作废。真正长期有效的是浏览器
  Cookie：`dsh-auth-<base64url(sha256(authority))>=v1.<base64url(JSON{version,authority,issuedAt,expiresAt})>.<base64url(HMAC-SHA256(secret, body))>`，
  `authority` 是请求 Host（HTTP 为 `host[:port]`、默认端口省略；HTTPS 为完整 origin）。服务端只校验签名、
  authority 与 `issuedAt <= now < expiresAt`、`expiresAt - issuedAt <= cookieMaxAgeDays`。
- 因此 Lagoon 把换到的 **v1 浏览器 Cookie** 加密落盘（凭据的 `cookie` 槽位），之后 App 与 dsh 重启都直接复用；
  启动令牌只在没有可用 Cookie 时使用。`/connect` 的 v2 API Peer Cookie 绑定进程内 Peer，只放内存。
- 滑动续期：Cookie 签发超过 12 小时后，后台用保存的令牌再换一张（dsh 未重启时成功，失败静默、冷却 1 小时）。
- 服务端 401：清掉落盘 Cookie，用令牌重换一次；仍失败则以错误码 `auth/expired` 提示「重新配对」，
  控制器按最慢节奏重试而不是当成网络抖动。403 是 Host 栅栏（未 `--host` 绑定该 IP 或缺 `--trusted-host`）。
- **签名密钥模式**（不看电脑配对）：凭据填 `$DSH_HOME/.credentials.yaml` 中
  `records."client-connection/browser-session".payload.secret`（32 字节 base64url，43 个字符）。Lagoon 按上面的格式
  在本机签发 v1 Cookie：`issuedAt` 回拨 10 分钟吸收时钟偏差，有效期 20 小时（不超过 `cookieMaxAgeDays` 的下限 1 天），
  到期前 2 小时重签。这是依赖 dsh 内部 Cookie 格式的做法：dsh 改动格式时会表现为 401，需要改回令牌模式。
  删除该记录并重启 dsh 会轮换密钥、吊销所有 Cookie。
- 延长 Cookie 有效期（令牌模式）：在 `~/.dsh/profiles/web/cordis.patch.yml` 重述 `connection` 行（patch 会整体替换该行 config）：

  ```yaml
  - id: connection
    inject: [webStartup]
    config:
      trustedHosts: !!js ctx.webStartup.trustedHosts
      cookieMaxAgeDays: 365
  ```

  该写法按 dsh 源码与升级指南整理，尚未在真机上逐项核对；启动前可用 `dsh --profile web --dump-config` 检查组合结果。

## 传输

- 一元调用：`POST /api/<namespace>/<method>`，信封
  `{type:"client-request", rpcId, method:"<namespace>/<method>", payload:{args:{…}}}`。
  `args` 里是**方法形参名**（`signal` 除外）：常见为 `{request:{…}}`，
  `session/list` 为 `{_request:{}}`，无参方法为 `{}`。响应
  `{type:"server-response", rpcId, result:{ok:true, value}|{ok:false, error:{code,message,details}}}`。
  错误码形如 `gateway/arguments-invalid`、`gateway/lookup-unavailable`、`session/not-found`。
- 流：`/api/remote.mux` WebSocket。客户端发
  `{type:"open", streamId, endpoint, payload:{args:{…}}}`；服务端回
  `{type:"item", streamId, value}` / `{type:"end", streamId}` /
  `{type:"error", streamId, error:{code,message,details}}`；取消发 `{type:"cancel", streamId}`。
- 全局事件流：mux 上 `open` 的 `endpoint` 为 `$events`，`payload:{args:{}}`。首帧
  `{type:"ready", clientId, host:{home}}`；之后 `{type:"emit", event, args}`、
  `{type:"waterfall", event, eventId, agentId, request}`、`{type:"cancel", eventId}`。
- 审批/问答回应：一元 `POST /api/$events/result`，`args` 为
  `{clientId, eventId, outcome}`；`outcome` 为 `{kind:"result", value?}` 或
  `{kind:"rejected", error}`。审批 outcome 词汇：`allowed-once` / `rejected` /
  `cancelled` / `unavailable`；问答结果值是 `{answers:[{id, selected, custom?}]}`。
- 精确路由（非 RPC，同一认证栅栏内）：
  - `GET /api/changes.summary?sessionId=<id>&seq=<n>` → 该 `workspace/changes` 事件宣告的
    轮次改动摘要 `{turn, files:[{path, display, added, deleted, binary?, oversized?}], total, added, deleted}`；
  - `GET /api/changes.diff?sessionId=<id>&seq=<n>&index=<i>` → 单文件对比
    `{kind:"text", hunks:[{oldStart, oldLines, newStart, newLines, lines[]}], coarse}` 或
    `{kind:"binary"|"oversized"}`；
  - `GET /api/file?path=<绝对路径>` → 只读的文件字节（官方 chat UI 的图片预览就走这里）。
    Lagoon 的图片/PDF 预览优先用它：一次 GET 直接拿字节 + `Content-Type`，比二进制 RPC 的
    multipart 往返少一层解码；Remote 中继只代理 RPC，没有这条路由，那里仍回落 `readBytes`。
  摘要与对比只在该 Host 进程内、该会话存活期间可用；重启后旧轮次没有对比。

## 用到的命名空间（0.2.x 已核对）

| 命名空间 | 方法 | 用途 |
|---|---|---|
| `session` | `list` / `search` / `create` / `rename` / `fork` / `prompt` / `cancel` / `updateQueue` / `selectModel` / `modelCatalog` / `page` / `follow` / `projections` / `control` | 会话生命周期、历史、实时 |
| `workspace` | `follow` / `create` / `rename` / `delete` / `archiveSession` / `unarchiveSession` / `pinSession` / `unpinSession` | 工作区（项目）与会话归档/置顶 |
| `commands` | `list` / `execute` | 斜杠命令（含 `/compact`） |
| `workspaceFiles` | `stat` / `read` / `readBytes` / `list` / `changes` | 工作区文件浏览（需 `workspaceFileScopeId`） |
| `job` | `list` / `follow` / `kill` | 后台作业（后台 shell / 长任务）；`kill` 入参 `{sessionId, jobId}` |
| `session` | `attachment` | `{sessionId, attachmentId}` → `{attachment, data(base64)}`：历史图片/文件的字节 |
| `fileUploads` | `upload` | `{agentId, request:{data(base64), name?}}` → `{receiptId, file}`，供 prompt 的 `file` 块引用 |
| `permissionPresets` | `catalog` | 进程级权限目录；**切换没有独立 RPC**，执行 `/permission <preset>` 命令 |
| `terminal` | — | 交互终端（未接入） |
| `userQuestions` | 瀑布 + `userQuestions` 投影 | 结构化提问 |
| `subagent` | — | 子代理（当前用列表行 `parentSessionId` 折算） |
| `$events` | `$events` / `$events/result` | 全局事件、审批/问答瀑布与结算 |
| `fileReferences` | `list` | 文件搜索（`{agentId, query}` → `[{path, kind}]`，与 `@` 提及同源） |
| `agentPresets` | `list` / `select` | Agent 预设名册（`{presets:[{id,isDefault,name?,description?,broken?}]}`）与切换（`{agentId, agentPreset}`，轮次边界生效） |
| `directoryPicker` | `list` | Host 账户的一层子目录（`{path}` → `{path,home,crumbs,entries:[{name,path,hidden}],truncated}`），用于没有会话的目录 |

关键请求形状（0.2.0-rc.2 实测）：

- `session/create`：`{request:{cwd?, workspaceId?, sessionId?, agentPreset?}}`（没有 `title`；网关严格校验，多带字段会
  `gateway/arguments-invalid`，标题在创建后用 `session/rename` 设置）。
  **`workspaceId` 与 `cwd` 互斥，且只有带 `workspaceId` 时 Host 才会把新会话记进工作区**
  （`session.create` 内部的 `workspace.attachSession()`）。只带 `cwd` 会留下「未分组」会话：远端按工作区
  枚举的客户端（Remote 中枢的会话目录、电脑端工作区视图）看不到它，且 DSH 没有事后补挂的 RPC。
  目标目录正好是某个工作区根目录时必须传 `workspaceId`；工作区子目录只能传 `cwd`，否则会话的 cwd 会被
  强制成工作区根。
- `session/prompt`：`{request:{requestId, sessionId, mode:"queue"|"steer", content:[…], clientTimeZone?}}`。
  `content` 支持 `{type:"text",text}`、`{type:"image",mediaType,data,name?}`、
  `{type:"file",receiptId}`（receipt 需要先上传）。
- `session/fork`：`{request:{sessionId, atSeq?}}`。
- `workspace/archiveSession` / `unarchiveSession`：`{request:{sessionId, stopActivity?}}`。
- `commands/list`：`{agentId}`；`commands/execute`：`{agentId, line, submittedAttachments:[]}`。
  `agentId` 就是会话 id（Agent 与会话一一对应，lookup 会复用/恢复）。
- `workspaceFiles/list`：`{workspaceFileScopeId, path}` → `{path, entries:[{name,type,size?}], truncated?}`。
- `workspaceFiles/read`：`{workspaceFileScopeId, path, range:{offset?,limit?}}` → `{text,…}`；
  二进制以 `workspace-file/not-text` 失败。
- `workspaceFiles/readBytes`：`{workspaceFileScopeId, path, options:{range:{offset?,length?}, baseFile?}}`。
  **字节窗口在 `options.range` 里**，顶层 `range` 会被网关以 `gateway/arguments-invalid: missing "options"`
  拒绝。响应是 `multipart/form-data`：`metadata` 分片是信封、`value.data` 为 `null`，真实字节在
  `bytes-0` 分片，由顶层 `attachments:[{path:["data"], codec:"bytes", part:"bytes-0"}]` 声明。
  Lagoon 在 `DshApi.decodeRpcResponse` 里把分片折回 `data` 的 base64，`officeToPdf/render` 同形。
- `job/list`：`{request:{sessionId}}` 流，首帧 `{type:"rows", jobs:[JobView]}`。
- `session/follow`：`{request:{address:{kind:"session",sessionId}, assistantStream:true, …}}`。

## 事件与帧形状

`session/follow` 帧：

- `{type:"snapshot", header, cursor, records, hasMore, projections, assistantStream?}`；
- `{type:"event", event:{type, seq, time, data}}`（`SessionEventEntry`）；
- `{type:"assistant-stream", frame}`：`start` / `chunk` / `end`。`chunk.chunk` 是
  `StreamChunk`：`block-start` / `text-delta{index,text}` / `reasoning-delta{index,text}` /
  `tool-call-delta` / `block-end` / `usage` / `finish`。

会话日志事件（`SessionEventMap`，插件可合并扩展）：

- `turn/start{turn}`、`turn/end{turn, reason}`（`completed` / `aborted` / `blocked` /
  `error{error}` / `max-tokens` / `interrupted` / `forked`）、
  `step/start{turn,step}`、`step/end{turn,step}`；
- `user/message`（`UserMessage`：`{id, role, content, source}`）、
  `assistant/message{turn,step,message,stream,usage?,interrupted?}`、
  `assistant/attempt{turn,step,stream}`、`tool/call{turn,step,callId,name,arguments}`、
  `tool/result{turn,step,message{toolCallId,content,isError?},error?,meta?}`；
- 插件事件：`session/title{title,messageSeqs,source}`、`workspace/changes{turn}`、
  `compaction/start{compactionId,turn}` / `compaction/end{compactionId,turn,error?}`、
  `command/run{commandId,name,args?}` / `command/done{commandId,kind,text?}`、
  `approval/asked{id,toolName,callId?,reason?}` / `approval/decided{id,outcome}`。

全局事件（`$events` 转发名单）：

- `api-session/added(summary)`、`api-session/removed(sessionId)`、
  `api-session/status(sessionId, running)`、`api-session/activity(sessionId, updatedAt)`、
  `api-session/error(sessionId, message)`；
- 瀑布：`approval/request(request:{toolName,callId?,reason?})`、
  `user-questions/request(request:{questions:[{id,question,detail?,options?,multiSelect?}], wait?})`。

投影（`session/list` 行的 `projections.values`、`session/projections`）：

- `inbox`：`{"next-turn":[UserMessage],"next-step":[UserMessage]}`；
- `todos`：`[{content,status:"pending"|"in_progress"|"completed"}] | null`。`todo/write` 每次写入完整清单，
  折叠为“最后写入者胜”；`turn/start` 清空、`turn/end` 保留到下一轮开始。键缺失＝该 Host 没有清单能力。
- `goal`：`{goal:{id,revision,objective,phase,blockedReason?,maxGoalRounds},roundsStarted,createdAt,updatedAt} | null`。
  没有进程内的 `activation`（“armed”/“disarmed”），它只出现在 `goals/get` 的返回里。
- `userQuestions`：`{active:[{callId,questions,state}], settled:[…]}`；
- `agentPreset`、`modelSelection`、`sessionListMetadata{blank,lastPromptAt}`、`permissions` 等。
- 注意：会话工作目录在列表行的顶层 `cwd`，不是投影字段。

## Lagoon 的折算

- 项目 = Workspace（`workspace/follow` 首帧 `value.items`）；会话目录取行内 `cwd`。
- `activeSessions` = 列表行 `running`；后台工作 = `job/list` 的运行作业 + 子会话。
  每次目录扫描使用当前会话名册，覆盖该目录全部 owner（不再只取最近三个会话），并校验返回的 owner；
  `job/list` 失败/坏首帧抛错，不缓存成空列表。只有成功完整读取才能删除旧任务；失败保留旧任务为“状态待核实”，
  不把未核实任务算成正在运行，下一次权威空列表或删除 owner 才清除。
  直连、Remote、SSH 都由 `jobOutputStream` 能力选择 `job/follow`，不按连接类型分支。
- `session/list` 里 `blank=true` 是服务端尚未发送任何轮次的草稿：不进入首页、搜索、归档可见性或项目计数，
  也不会为它单独开 `session/follow`。新建会话时优先复用同目录最新的空白会话（DSH Web 同样这么做），
  避免每次新建/首条发送失败都在服务端留下一个“新会话”。
- 时间线由 `turn/step/assistant/tool` 事件折算为控制器认识的 `session.*` 事件；
  实时文本来自 `assistant-stream` 帧（`text-delta`/`reasoning-delta` 折算为
  `session.text.delta` / `session.reasoning.delta`，耐久消息到达时用 `*.ended` 收口）。
  耐久事件 ID 包含 `session.id + seq + 部件序号`，因为 seq 只在单个会话内唯一；没有耐久 ID 的实时
  分片使用单调递增发件序号，不能用可能相同的毫秒时间戳去重。只有 `source.kind` 为 `user`（或旧 Host
  没有 source）的 `user/message` 才进入用户时间线；权威消息按 message id 原地替换同 ID 的本地乐观行。
  `agent-message{form:relay,senderSessionId}` 作为有来源的代理来信（Markdown 正文）显示；
  `subagent-settled{form:notice,summary,senderSessionId}` 与 `tool-jobs{form:notice,summary}` 只显示运行时摘要，
  不把模型侧注入指令误显示成用户气泡。通知保留在原始步骤间，不集中提前。投影后的会话消息和首页摘要缓存带有格式版本；来源语义升级时旧版本直接丢弃，不按正文猜测或迁移作者。
  工具 `isError/error/meta` 与文件 content 在实时/快照两条路径共享解码，重开不会把失败变成功；
  多段 text/reasoning 的耐久结果整体校正实时片段，事件属性独立拷贝。
- 排队输入单独附在时间线尾部，送达前不创建活动轮次；它不会夺走真正执行轮次的运行状态。
  活动详情按 message/part 引用重新定位，即使运行批次折为完成分组或补齐历史，也能读取同一工具的新正文。
- 历史窗口：首屏直接装入 `session/follow` 快照的 turn 窗口（与官方客户端一致：最多 500 条消息、
  至少 50 条 / 2 轮），不再用消息级 `size` 二次截断；`hasMore=true` 时把本页最早 record 的 seq
  作为 `session/page` 的 `beforeSeq`。更早页同样带 `turnWindow{minMessages:min(size,50),minTurns:2}`，
  让窗口从 `turn/start` 开始，而不是从一轮中间开始。
- 结局：DSH 列表只有 `running`，没有 OpenCode 的持久 `outcome`。`turn/end` 是唯一带结局的事件
  （`completed`/`forked` → 成功，`max-tokens` 与错误 → 失败，`aborted`/`blocked`/`interrupted` → 中断），
  翻译时记到本机会话缓存。`$events` 的 `api-session/status` 只有布尔值，follow 没开（后台监控、流预算已满）
  时读不到它，所以会话从运行变为空闲后用 `session/page` 补读日志尾部最近的 `turn/end`，再补发一条
  `session.execution.*`。读不到结局只报告空闲，不猜成成功；同一轮只补一次。
- 轮次边界：`turn/start` 折算为 `Message.turnId`（`turn:<n>`），`TranscriptRows` 按它切 turn，
  因此 goal 轮、自动继续、压缩检查点这类没有可显示用户提问的轮次不会并入上一轮。
  `goal` / `tool-goal` / `compact-checkpoint` 注入轮次折成一行 notice（“目标轮次”/“目标完成”/
  “上下文已压缩”），不展示模型侧原文；`time-context`、runtime context、skill catalog 等继续隐藏。
- 输入框上方的状态轨：`session/projections` 一次读取 `inbox` + `todos` + `goal`（`composerContext`），
  `todo/write` 折算为 `session.todos.changed`（整值替换），`goal/change` 折算为 `session.goal.changed`
  （触发 `goals/get` 重读阶段与 activation）。`turn/start`（`session.execution.started`）同时清空本地清单，
  与 Host 的投影边界一致；`todos`/`goal` 键缺失时保留上次的值，不把“没有该能力”误判成“已清空”。
  目标只显示“阶段 + 截断的目标”一行，轮次（`roundsStarted`/`maxGoalRounds`）不再展示。
- 审批/问答：瀑布事件折算为 `permission.asked` / `form.created`，回应走 `$events/result`；
  其他客户端结算时收到 `cancel` 帧，按本地待办移除并折算为 `permission.replied` / `form.cancelled`。
  `$events` 重连后 Host 会把仍在等待的瀑布按原 eventId 重新投递给新客户端；宽限 3 秒内没有重新投递的本地待办
  视为断线期间已被结算，同样撤回。审批 outcome 只有 `allowed-once` 一种授权，界面不提供「始终允许」。
- 缺口恢复：`session/page` 的 `beforeSeq` 是向前翻页的排他上界。缺口 `(previous,current)` 使用
  `beforeSeq=current / throughSeq=current-1`，串行补齐后才投影 current；不完整/超大缺口触发快照重读。
  follow 的 EOF 在已经接收的帧处理完成后才结算，避免丢最后的 tool/result 或 turn/end。
- 实时流：mux WebSocket 20 秒 ping；`$events` 建连后最多等待 20 秒 ready，超时、帧解析失败、streamId
  不匹配或缺失 item payload 都关闭该逻辑流并进入退避重连/快照对账，不把“TCP 已连接”误报为“事件流可用”。
  单条 `session/follow` 意外断开时按 2 秒起、最长 60 秒退避重连，重连后的快照把 seq 大于已投影位置的事件补投进时间线。
  服务端关闭整条连接按异常断开处理，上层重连。
  客户端按 Host 限制逻辑流：长期 follow 只保留最近活跃的 12 个（当前会话固定），首页只为运行中会话
  开 follow，`job/list` 最多并发 2 条，网关硬上限 32 条（`RemoteGateway.MAX_STREAMS`）。
- 附件：Lagoon 的附件是 `data:` URI。图片折算为 `{type:"image", mediaType, data, name}`，文本文件内联为带文件名的
  `text` 块；都不经 `fileUploads`，也不写进服务器上的项目。
- 删除会话 = 归档（DSH 没有删除），界面按能力隐藏「删除」、提供「分叉」；回退（revert）在 DSH 里没有对应语义，
  保持不支持；手动压缩走 `/compact` 命令。
- 附件：图片在 prompt 里是 `{type:"image", mediaType, data}`（Host 会落成附件引用）；**非图片附件**
  先走 `fileUploads/upload` 换 `receiptId`，再发 `{type:"file", receiptId}`——不再把正文拼进提示词，
  也就不会因为大文件把上下文撑爆，二进制文件同样能发送（旧实例没有该方法时，文本附件才退回内联）。
  历史消息里的 `{type:"image"|"file", attachment:{attachmentId}}` 由 `session/attachment` 换成
  `data:` URI 再渲染；读不到只丢图片、不丢消息。
- 后台任务：状态与输出走 `job/list` / `job/follow`，终止走一元 `job/kill`（作业归属从 `job/list` 行的
  `owner` 反查）。旧实现落到空默认实现，界面删掉本地行、远端进程却还在跑。
- 定时提问：`request.wait.timed === true` 的问答必须由客户端 `userQuestions/attachWait` 认领，否则
  Host 到点按 `pending` 收掉，用户还在看卡片时模型已经拿到「没人回答」。认领流的结束即这次等待的结算。
- 权限模式：当前值读 `permissions` 投影（`session/list` / `session/projections`），选项来自
  `permissionPresets/catalog`，切换执行 `/permission <preset>` 命令——与官方 UI 同一条路径。
- 置顶：服务端事实是 `workspace/follow` 的 `pinnedSessionIds`（含 `pinned` 增量帧），写入走
  `workspace/pinSession` / `unpinSession`；本地存储只做离线镜像。
- 改动列表取最近若干 `workspace/changes` 事件的摘要并按路径合并（最新轮次优先），
  逐文件对比来自 `/api/changes.diff`。

## 已知限制

- DSH 处于 developer preview，跨版本破坏性变更；适配按当前 0.2.x 形状实现，遇到未知
  错误码/形状时给出明确失败而不是猜测。
- 会话删除、消息级回退没有对应 RPC。
- 改动摘要/对比仅在 Host 进程内、会话存活期间提供；重启后旧轮次不可读。
- 工作区文件访问需要会话身份（`workspaceFileScopeId`）；没有会话的目录无法浏览。
- 二进制非图片附件（PDF 等）需要先经 `fileUploads` 上传换取 receipt；Lagoon 只发送图片与文本附件（与 OpenCode 侧一致）。
