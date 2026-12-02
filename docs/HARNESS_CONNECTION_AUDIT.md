# SSH Harness 连接全链路审查与修正方案

审查日期 2026-12-01 至 2026-12-02。基线为 Lagoon v6.0.0 对应的 `origin/main`，提交 `e4c3522c9168266c12d584406c0e32fb4f335452`。本文交给下一轮实现和独立复审使用。文中行号都指向该基线。

**建议保留现有的“设备 → Harness”模型和共享 SSH 连接。** 最先应修复的是发现阶段过早使用 OpenCode 凭据、服务按钮假成功、DSH 并发启动、编辑排队消息丢失，以及已受理的停止请求被界面写成终态。它们都有局部修法，重做整套连接框架会增加验证成本。

## 一次连接实际经过什么

设备编辑页保存 SSH 地址、登录身份、主机指纹；设备下的每个 Harness 有稳定 ID、协议、开关和专属配置。发现结果带有效期。选中或监控已启用的 Harness 时，运行时由设备和该 Harness 派生，`SshHostManager.kt` 按协议分派，`SshTransportPool.kt` 复用物理 SSH 会话。绑定 ID 继续作为草稿、缓存、任务和通知的作用域。已有设备迁移和双层开关应作为回归基线。[设备模型](DEVICE_MODEL.md) · [设备管理](DEVICE_MANAGEMENT.md)

| 接入 | 正式建连与数据来源 | 用户操作和事实边界 |
| --- | --- | --- |
| OpenCode Native | 从所选注册文件定位原生服务，核对实例、建立转发；HTTP 读项目、会话、游标历史和活动集合，SSE 收事件，实例 OpenAPI 给出可选路由 | prompt/inbox 是服务端准入的输入；文件、终端和中止走各自的原生接口。Native 和 ACP 是同设备上可独立选择的接入方式。[原生契约][oc-schema] |
| DeepSeek Harness | SSH 复用或启动受管理的 `dsh web`，转发 loopback、交换令牌，按官方 Typert 接入。列表与工作区、历史 follow/page、projections、实时事件及交互归属分别读取 | 审批和回答需要原 Peer 的交互身份；会话可先创建成功再挂接工作区。历史列表、轮次终态、可回答状态各有自己的证据。[官方会话控制器][ds-controller] |
| Codex | SSH 启动独立的 `codex app-server --listen stdio://`，`initialize → initialized`；`account/read` 检查登录，`thread/list`、`thread/read` 和 `thread/turns/list` 读线程与历史 | 打开历史可只读。发送按需 resume，再 start 或 steer；审批回复使用原请求 ID，轮次结束由服务端通知。进程生命周期取决于 SSH 通道。[App Server 文档][codex] |
| OpenCode ACP | SSH 运行 `opencode acp`，按其 ACP 握手能力调用 list/new/load；历史通过 load 期间的 update 重放 | prompt 结果与增量事件分工；权限选择和模型选项属于当前 ACP 实例。文件面板使用 SSH SFTP。[OpenCode ACP][oc-acp] · [ACP v1][acp-schema] |
| Antigravity ACP | SSH 运行 `agy acp`，复用该用户的 CLI 登录态，共用 ACP 适配器。AGY 的目录数据库和 Python 查询为 Lagoon 给旧版本补多工作区信息的实现 | 目录数据库属于版本相关的补充来源。按会话配置选择模型，按选项 ID 回答权限；用 cancel 通知请求停止，等 prompt 的 stopReason。[Google ACP 指南][agy] |

前台 `LagoonController.kt`、多设备 `AllServersOverview.kt` 和 Android `TaskMonitorService.kt` 都会消费任务状态。持久化缓存供离线浏览；恢复时需要用同一 Harness、会话及连接代次的快照或事件对账。设备可达、服务已认证、目录能读、远端任务仍在运行是四个独立判断。下面的修正主要发生在这些判断被合并的地方。

## 应优先修复

### 1 · OpenCode 发现和认证使用了相反的顺序

**影响**（静态核实）　普通的“刷新发现”和正式 attach 的前置发现都会进入 [SshHarnessProbe.kt:102](../app/src/main/java/com/igng/opencode/lagoon/core/ssh/SshHarnessProbe.kt#L102)。它从注册文件取 Basic 凭据访问 loopback 的 `/api/info`，随后可由 HTTP 200 推断已认证。此时尚未进入 [SshHostLink.kt:451](../app/src/main/java/com/igng/opencode/lagoon/core/ssh/SshHostLink.kt#L451) 的监听进程归属验证。注册过期时，存在把凭据交给错误监听方的条件。公开 info 返回 200 也不足以证明凭据有效。此项由静态调用顺序确认，未观察到实际泄漏。

**改法和验收**　发现只读取注册、匿名探活，保留“已安装／有监听／认证待确认”。正式 attach 复用现有归属检查，通过后再使用凭据，并以受保护读确认就绪。用假 transport 检查发现请求没有认证头，公开 info 成功但受保护读 401 时不显示已认证；归属检查失败时没有带凭据的请求。两条路径使用同一判定规则。

### 2 · OpenCode 的“启动服务”可能什么都没做却显示成功

**已复现**　把 [SshOpenCodeService.kt:74](../app/src/main/java/com/igng/opencode/lagoon/core/ssh/SshOpenCodeService.kt#L74) 起的脚本按生产模板展开，交给真实 `/bin/sh` 和模拟 CLI。赋值左侧及 `read` 目标都被展开成变量的值，动作、版本、内层退出码为空，最外层仍退出 0。解析器又以外层退出码补缺，结果可显示“已启动”。还有独立的契约差异：官方 v2.2.6 的 status 输出监听 URL 或 `stopped`，当前脚本搜索 `running`。详情页从 Harness 退回 deviceId，还会把自定义注册实例的动作发给 PATH 上的默认 CLI。见 [LagoonController.kt:1907](../app/src/main/java/com/igng/opencode/lagoon/core/LagoonController.kt#L1907)。[官方 status][oc-status] · [官方 start][oc-start]

**改法和验收**　把“启动当前服务”和“明确重启当前服务”的意图与目标槽位从按钮传到底。默认实例的启动直接走官方 ensure/start，重启仅由显示为重启的操作触发；无法经 CLI 唯一寻址的自定义实例提供刷新和外部管理说明。修复 shell 变量语法，必需结果字段缺失应报“未确认”，成功后重读目标的注册及就绪状态。测试执行完整脚本，记录传给假 CLI 的实参；覆盖运行中的 URL、stopped、非零退出、缺标记和同设备第二个注册路径。单纯模拟成功标记无法捕获此缺陷。

### 3 · DSH 慢启动时第二个连接可能破坏第一个启动

**影响**　[SshDshBootstrap.kt:248](../app/src/main/java/com/igng/opencode/lagoon/core/ssh/SshDshBootstrap.kt#L248) 的持有者仍存活时也能走到按文件年龄回收锁的分支，而正常启动等待窗口可长于回收阈值。第二个客户端随后可能把正在初始化的受管理进程判作旧实例；旧持有者退出时又会无条件清理锁。另在 [SshDshBootstrap.kt:109](../app/src/main/java/com/igng/opencode/lagoon/core/ssh/SshDshBootstrap.kt#L109)，分类函数会顺带 chmod，`_inspect` 检查承诺只读的旧实例记录时也会触发。

**改法和验收**　存活的原持有者完成后再复用；无法确认时返回可重试的“其他客户端正在启动”。回收与释放均核对锁的所有者及代次，处理两个等待者同时回收旧锁的情况。把路径检查改为只读，权限初始化仅用于 Lagoon 实际管理的文件。在临时目录用假启动器测试双客户端只启动一次、活锁不因 mtime 老化而被夺取、死锁可恢复、旧持有者不能删新锁；比较 legacy 目录和记录的 mode 前后相同。

### 4 · OpenCode 排队编辑会丢原输入，409 会被误报为发送成功

**影响**　[OpenCodeApi.kt:481](../shared/src/main/kotlin/com/igng/opencode/lagoon/core/OpenCodeApi.kt#L481) 先取 inbox 中的 files、撤回旧项，再新建一条 prompt。官方 inbox 的已解析附件含 `data/mime/source` 等字段，新 prompt 的附件输入要求 `uri`。现代码原样回传，还丢失原项的其他选择或上下文；即便没查到原项也继续写。若条目已被消费，删除回执无法证明原文没有投递。[ChatScreen.kt:325](../app/src/main/java/com/igng/opencode/lagoon/ui/ChatScreen.kt#L325) 提交后即关闭编辑框。另在 [OpenCodeApi.kt:543](../shared/src/main/kotlin/com/igng/opencode/lagoon/core/OpenCodeApi.kt#L543)，I/O 失败后同 ID 重试收到 409 被当成成功；上游对匹配的已准入输入返回原项，冲突有独立含义。[官方读写 schema][oc-schema] · [官方 inbox 实现][oc-inbox]

**改法和验收**　先核对会话、item ID 和原 payload 类型，在撤回前构造并验证完整替换请求，按读写 schema 把内联数据和 MIME 还原为 data URI，保留适用的 source、name、mention、原选择和元数据。原项消失、类型不可还原或撤回状态不确定时保留编辑草稿，用原会话历史及 inbox 对账；缺少原子替换的版本对仍有竞争歧义的情况交还用户。替换请求只使用同一个新 ID；冲突保留错误，只有准入回执或精确对账才能清草稿。改写 [OpenCodeApiTest.kt:604](../app/src/test/java/com/igng/opencode/lagoon/core/OpenCodeApiTest.kt#L604) 那类返回写入格式的假 inbox，覆盖文本加图片、原项已消费、撤回后新建失败、丢 ACK 后同 ID 成功及重试返回 409，并检查 UI 可恢复原文与附件。

### 5 · 停止请求和任务终态混在同一个回调里

**影响**　[LagoonController.kt:5143](../app/src/main/java/com/igng/opencode/lagoon/core/LagoonController.kt#L5143) 在所有非 ACP 连接的 abort 返回后直接写入 ABORTED。[OpenCodeApi.kt:450](../shared/src/main/kotlin/com/igng/opencode/lagoon/core/OpenCodeApi.kt#L450) 丢弃官方响应里的布尔 `interrupted`；自然完成与用户点击停止相遇时可能覆盖真实结果。[CodexApi.kt:379](../shared/src/main/kotlin/com/igng/opencode/lagoon/core/CodexApi.kt#L379) 使用正确的 `turn/interrupt`，该调用返回空对象，真正的状态在 `turn/completed`。DSH 根会话的 cancel、子代理的 interrupt 和后续执行事件也有各自语义。[OpenCode 契约][oc-schema] · [Codex 轮次协议][codex] · [DSH 控制器][ds-controller]

**改法和验收**　让适配器区分“已发出、未中止、已确认结果”，控制器仅呈现已知事实。Codex 等待匹配 turnId 的终态；OpenCode 处理 false 并刷新，true 按该版本契约展示；DSH 用其执行事件或只读状态核实。沿用 ACP 已有的等待结果行为。覆盖自然完成后点停止、收到 ACK 后断线、旧轮次晚到、DSH 子任务和正常停止；任务行、首页和通知对同一轮次最终只结算一次。

### 6 · Codex 工作区目录首先依赖未协商的实验接口

**已复现**　在全新本地配置目录，按 Lagoon 的参数初始化官方 Codex 0.172.0。实测 `project/list` 返回 `-32600 project/list requires experimentalApi capability`，同一连接的 `thread/list` 与 `account/read` 均返回正常结构。默认生成的 ClientRequest schema 含 thread/list，未列 project/list。[CodexApi.kt:140](../shared/src/main/kotlin/com/igng/opencode/lagoon/core/CodexApi.kt#L140) 的回退处理包含旧 Remote 错误码，却不处理这个实际响应。前台把目录失败当成展示数据失败，可出现有线程却拿不到工作区名称或默认草稿工作区；调用 `projects()` 的测试入口还会把整个测试判失败。见 [LagoonController.kt:2484](../app/src/main/java/com/igng/opencode/lagoon/core/LagoonController.kt#L2484)、[LagoonController.kt:659](../app/src/main/java/com/igng/opencode/lagoon/core/LagoonController.kt#L659)。[官方 App Server][codex] · [固定版协议][codex-schema]

**改法和验收**　SSH 标准握手直接使用稳定的 `thread/list` 分页收集实际 cwd，继续保留手动登记的空目录。仅在明确协商并支持时才用项目扩展；避免把所有 -32600 当作“方法不存在”或为了目录开启全局实验能力。一次刷新复用首个线程列表页，按需补其余活动和归档页。用标准握手、无历史、只有归档线程、多页相同 cwd 验证；工作区失败不得吞掉无关鉴权错误。

## 状态、能力与恢复

| 编号 | 现象和依据 | 最小改动与验收 |
| --- | --- | --- |
| 7 · 活动集合的证据范围 | [CodexApi.kt:331](../shared/src/main/kotlin/com/igng/opencode/lagoon/core/CodexApi.kt#L331) 把实例内看到的 busy 集合返回为完整清单，前台甚至并发启动目录和活动读取。[AgyApi.kt:269](../shared/src/main/kotlin/com/igng/opencode/lagoon/core/AgyApi.kt#L269) 正确指出 ACP 没有全局活动清单，却以 501 表达。[TaskReconciliation.kt:58](../shared/src/main/kotlin/com/igng/opencode/lagoon/core/TaskReconciliation.kt#L58) 可把缺席于成功读取的旧任务结算；[AllServersOverview.kt:750](../shared/src/main/kotlin/com/igng/opencode/lagoon/core/AllServersOverview.kt#L750) 和 [LagoonController.kt:2702](../app/src/main/java/com/igng/opencode/lagoon/core/LagoonController.kt#L2702) 又把预期的缺能力持续标为降级。 | 给活动读取补上范围：全量、仅已观察的会话、协议未提供；实际读失败单独处理。OpenCode Native 与 DSH 完整清单继续允许按缺席对账，Codex/ACP 以特定线程或轮次的正反证据更新。沿用同一 reducer 供首页和后台。验收重连首屏外的旧任务、不在本 app-server 加载的线程、ACP 正常空闲、网络错误；检查通知无假完成、健康 ACP 不常驻“部分数据待同步”。 |
| 8 · ACP 选择与握手能力 | [AgyApi.kt:449](../shared/src/main/kotlin/com/igng/opencode/lagoon/core/AgyApi.kt#L449) 将权限请求投影成通用卡，[ChatScreen.kt:1031](../app/src/main/java/com/igng/opencode/lagoon/ui/ChatScreen.kt#L1031) 固定按钮，回复时按 kind 寻找唯一 option。合法的同 kind 不同 ID 无法作答。另有 list、load 和图片缺省值的问题：health 无条件 list，打开旧会话无条件 load，图片只有显式 false 才阻止。本机两个实现都宣告支持这些方法，但 ACP v1 明确要求协商。[初始化][acp-init] · [列举会话][acp-list] · [schema][acp-schema] | 让卡片和通知使用原请求提供的 name、optionId、kind，点击只结算该请求的确切 ID，保留 manualOnly。按 initialize 决定 list、历史重放和图片入口；缺省 image 按 false。健康检查分清“握手成功”“需登录”和“未提供历史列表”，新建与打开历史分别判定。测试重复 kind、仅拒绝或持久选项、撤卡、缺 list/load/image；有完整能力的两产品照常使用。 |
| 9 · UI 宣告了适配器无法完成的动作 | [CodexApi.kt:113](../shared/src/main/kotlin/com/igng/opencode/lagoon/core/CodexApi.kt#L113) 继承 fileSearch/fileReferences 为 true，但 searchFiles 及带文件引用的 send 直接 501。[ChatScreen.kt:1397](../app/src/main/java/com/igng/opencode/lagoon/ui/ChatScreen.kt#L1397) 因而可让用户编辑一条必定失败的消息。OpenCode Native 在 [OpenCodeApi.kt:92](../shared/src/main/kotlin/com/igng/opencode/lagoon/core/OpenCodeApi.kt#L92) 把首次 OpenAPI 读取失败缓存为新版 BASELINE；2.0.18 的实例没有新版归档字段。[2.0.18 schema][oc-old] | Codex 保留可用的文件浏览、支持的图片输入，显式关闭未实现的搜索与文件引用；旧草稿里的引用可见、可移除。OpenCode 仅缓存成功解析的能力，未知时保留确定可用的基础操作，重连或显式刷新后再读。测试“503 → 2.0.18 文档”不出现归档，新版文档能开放其实际支持的动作。 |
| 10 · DSH 双重失效的认证回退 | [DshApi.kt:439](../shared/src/main/kotlin/com/igng/opencode/lagoon/core/DshApi.kt#L439) 在令牌被拒时采用构造时的旧 Cookie，`probeAuth` 到此即可返回；[SshHostLink.kt:395](../app/src/main/java/com/igng/opencode/lagoon/core/ssh/SshHostLink.kt#L395) 发布 CONNECTED。若旧 Cookie 也被受保护读拒绝，清理运行态仍可能再次选中同一构造参数，延迟重取启动记录。[官方 Connection][ds-auth] | 同一认证代只回退一次；仅在使用旧 Cookie 的分支以轻量受保护读或已认证 mux 就绪确认，再报已登录。被拒的组合触发原 binding 重读启动记录；保持正常的令牌交换路径轻量。测试旧令牌和 Cookie 各被拒、新代令牌成功，核对有限请求次数且无业务写重放。 |
| 11 · DSH 提问对账的读取范围和顺序 | [LagoonController.kt:2605](../app/src/main/java/com/igng/opencode/lagoon/core/LagoonController.kt#L2605) 按目录读取 forms，[DshApi.kt:4402](../shared/src/main/kotlin/com/igng/opencode/lagoon/core/DshApi.kt#L4402) 逐一读取目录的非空非归档会话，超过 256 项整个目录报错。[DshApi.kt:2671](../shared/src/main/kotlin/com/igng/opencode/lagoon/core/DshApi.kt#L2671) 和 [DshApi.kt:3395](../shared/src/main/kotlin/com/igng/opencode/lagoon/core/DshApi.kt#L3395) 应用 projection 时丢弃 kind/asOfSeq，晚到的只读快照可能覆盖更新的待答状态。[官方 control][ds-control] · [官方投影消费方式][ds-projection] | 优先用 control 的已附着会话快照及增量限定范围，再为选中或曾有未决问题的冷会话补读。按会话单调应用 sequenced 快照；migration-required 缓存和 null 按版本解释，保留已有较新事实。回答仍走拥有交互的 Peer。测试 300 条历史加一个待答、倒序返回、断线恢复和他端结算；调用数随相关会话增长。 |
| 12 · DSH 部分成功缺少恢复入口 | 官方创建／分叉可已持久化会话、随后挂接工作区失败，并返回 details.sessionId。[DshApi.kt:3993](../shared/src/main/kotlin/com/igng/opencode/lagoon/core/DshApi.kt#L3993) 明知该情况仍只抛出，[LagoonController.kt:5009](../app/src/main/java/com/igng/opencode/lagoon/core/LagoonController.kt#L5009) 停在统一失败，空白又会被首页过滤，用户重试时难知原会话存在。[官方操作实现][ds-commands] | 保留原 Harness 和 ID，定点读回，显示“会话已创建，工作区挂接失败”，提供打开或重新核对，草稿和附件保留。验收创建与分叉均只写一次；读回失败时保留 ID 和提示，不擅自向该会话发送首条 prompt。 |
| 13 · 工作目录身份被二次解码 | [AgyApi.kt:208](../shared/src/main/kotlin/com/igng/opencode/lagoon/core/AgyApi.kt#L208) 与 [AgyApi.kt:676](../shared/src/main/kotlin/com/igng/opencode/lagoon/core/AgyApi.kt#L676) 对文件 URI、SFTP 已解析路径和用户输入的普通绝对路径都做 percentDecode；AGY 数据库补出的已解码目录也再次经过它。字面目录 `/work/report%20v1` 可指向另一个名为 `report v1` 的目录。 | 区分输入来源：文件 URI 按 UTF-8 解一次；协议 cwd、SFTP realpath 及用户输入的普通路径保持真实值。对历史版本若确有编码异常，仅在已验证的来源修显示或兼容解析。用两个同时存在的目录、中文 URI 和字面百分号测试，断言传入 session/new、load 的 cwd 与所选目录一致。 |
| 14 · 前后台恢复和主机确认的两个遗漏 | 故障条确认指纹走 [LagoonController.kt:1832](../app/src/main/java/com/igng/opencode/lagoon/core/LagoonController.kt#L1832) 的按 ID 写入，与发现弹窗的“配置未变化才固定”不同。任务活跃时 [LagoonController.kt:3025](../app/src/main/java/com/igng/opencode/lagoon/core/LagoonController.kt#L3025) 先记已请求监控；若系统随后在 [TaskMonitorService.kt:97](../app/src/main/java/com/igng/opencode/lagoon/system/TaskMonitorService.kt#L97) 首次前台化失败，monitor 仍为空，销毁路径没有解除该标记。 | 两个指纹入口共用现有 expected-config 校验；弹窗期间改地址或停用时提示重核。监控在首次前台化失败后结束本次启动意图，下次允许的前台机会重试一次。测试同 ID 改地址后无旧指纹写入、首次启动失败且任务持续活跃后回到前台能恢复、同次失败没有热循环。 |

## 让连接行为更容易理解

- **把设备测试与服务发现拆开。** “测试 SSH”当前调用 [LagoonController.kt:1934](../app/src/main/java/com/igng/opencode/lagoon/core/LagoonController.kt#L1934)，等待 [SshHostManager.kt:417](../app/src/main/java/com/igng/opencode/lagoon/core/ssh/SshHostManager.kt#L417) 的多项 CLI 探测。让它只完成主机指纹、SSH 认证和释放；“刷新发现”负责读注册及识别 CLI，单项失败只影响该项。验收某 CLI 探测超时时，设备测试仍及时成功；测试 SSH 时没有 Harness 命令。AGY 目录数据库只用于补充多工作区；数据库不可用时展示已确认的目录与“不完整”提示，避免阻断能确认的首工作区。
- **减少重复读的地方有具体调用点。** ACP 的 events 开始、首屏刷新及 projects 枚举都可能调用 session/list，AGY 的每次 list 还会触发数据库补查。以同代的一次首屏读取供健康／目录共享；只在需要附加工作区时补查，按刷新范围复用结果。Codex 的 start/resume 建立真实订阅，[SshCodexTransport.kt:106](../app/src/main/java/com/igng/opencode/lagoon/core/ssh/SshCodexTransport.kt#L106) 的 subscribe/unsubscribe 目前只有本地效果。在已有监控、前台、活跃任务均释放后，按支持版本的 thread/unsubscribe 释放真正的订阅并清理 loaded；再次显式发送时 resume，浏览历史使用只读接口。验收切页时进行中任务继续收事件，结束后只释放一次。[Codex App Server][codex]
- **同步连接文档。** 以 [DEVICE_MODEL.md](DEVICE_MODEL.md) 为入口。[DSH 协议说明](dsh-protocol.md) 仍按旧路径描述凭据持久化等行为；[能力账本](HARNESS_CAPABILITY_LEDGER.md) 与[统一连接重构记录](UNIFIED_CONNECTIONS.md) 含已退场的 Remote/Hub。保留历史依据，在入口标注适用版本和当前替代文档，明确 SSH 两类服务的生命周期、授权就绪与活动可见范围。若实施改动触及设备模型或页面层级，先同步架构契约。

**能力扩展另行定级。** 本机 OpenCode ACP 2.0.18 在 initialize 中声明了 fork 和 delete，Antigravity 1.5.21 的响应没有这两项；Codex 0.172.0 的默认 schema 含 thread/delete，Lagoon 仅对已验证的 0.167.2 开放。隐藏未实现的功能属于当前产品边界。只有产品决定开放时，再按具体协议补实现与互操作验收；本轮先修已经开放却无法执行或会误报成功的路径。

## 实施顺序与复审清单

1. **先验证连的对象和连接副作用。** 完成 1–3、10、14 的指纹部分。复用现有 SSH 池、端点校验和退避；用同设备两条 binding 覆盖停用、替换地址、手动恢复与兄弟连接隔离。
2. **再处理用户输入和任务结果。** 完成 4、5、7、8、11、12 及后台监控恢复。每种协议至少覆盖一次成功、一个确定失败、一次断线后的结果未知；断线场景统计写请求次数。把断言落在会话行、草稿、审批卡或通知上，避免仅验证 RPC 名称。
3. **最后收口读取、能力与文案。** 完成 6、9、13，以及设备测试拆分、订阅释放、重复读取和文档修订。以方法调用数和实际菜单项验收，无需引入新的连接图、通用重试层或支持所有可选的官方功能。
4. **提交复审材料。** 逐编号给出实现位置、针对性回归结果和未覆盖的环境。运行 `ANDROID_HOME=/home/lvziw/Android/Sdk ./gradlew :app:testDebugUnitTest :app:assembleDebug`。真机／测试 Host 具备时，用同一设备两种 Harness 验证添加与指纹确认、列会话和历史、发起／中止、审批、切后台、断线恢复及关闭单个开关。真机不可用时保留待验项并给出实际替代证据。

**本轮证据范围**　阅读 v6 Android、shared、测试与相关文档；核对固定上游实现及协议；在隔离本地目录对 Codex 0.172.0、OpenCode ACP 2.0.18、AGY 1.5.21 做 stdio 初始化，生成 Codex 默认 schema 并执行上述只读 RPC，另用 POSIX shell 和假 OpenCode CLI 验证服务脚本。DSH 对照官方 0.2.2-rc.5，并考虑仓库已有的旧 RC fixture。官方 OpenAPI 的读写附件 schema 和 interrupt 布尔回执已逐字段核对。本文没有执行 Android → SSH → 真人账户的端到端用例，也未发送模型 prompt、执行真实服务重启、跑 Android 编译或宣称线上发生过所述故障。

[oc-schema]: https://github.com/anomalyco/opencode/blob/dc2ffcf8bf26f9e669b6aa22b95f50e12be15e06/packages/protocol/openapi.json
[oc-status]: https://github.com/anomalyco/opencode/blob/dc2ffcf8bf26f9e669b6aa22b95f50e12be15e06/packages/cli/src/commands/handlers/service/status.ts
[oc-start]: https://github.com/anomalyco/opencode/blob/dc2ffcf8bf26f9e669b6aa22b95f50e12be15e06/packages/cli/src/commands/handlers/service/start.ts
[oc-inbox]: https://github.com/anomalyco/opencode/blob/dc2ffcf8bf26f9e669b6aa22b95f50e12be15e06/packages/core/src/session/inbox.ts#L177-L188
[oc-old]: https://github.com/anomalyco/opencode/blob/v2.0.18/packages/protocol/openapi.json
[oc-acp]: https://github.com/anomalyco/opencode/blob/dc2ffcf8bf26f9e669b6aa22b95f50e12be15e06/packages/web/src/content/docs/acp.mdx
[ds-controller]: https://github.com/deepseek-ai/deepseek-harness/tree/9c2670d3bce5275e0d1610272958121af87787bb/packages/api/session-controller
[ds-auth]: https://github.com/deepseek-ai/deepseek-harness/blob/9c2670d3bce5275e0d1610272958121af87787bb/packages/client/connection/src/index.ts#L146-L164
[ds-control]: https://github.com/deepseek-ai/deepseek-harness/blob/9c2670d3bce5275e0d1610272958121af87787bb/packages/api/session-controller/src/control.ts#L37-L74
[ds-projection]: https://github.com/deepseek-ai/deepseek-harness/blob/9c2670d3bce5275e0d1610272958121af87787bb/packages/api/session-controller/src/client/sessions/manager.ts#L346-L373
[ds-commands]: https://github.com/deepseek-ai/deepseek-harness/blob/9c2670d3bce5275e0d1610272958121af87787bb/packages/api/session-controller/src/commands.ts#L145-L157
[codex]: https://developers.openai.com/codex/app-server
[codex-schema]: https://github.com/openai/codex/tree/rust-v0.172.0/codex-rs/app-server-protocol
[acp-init]: https://agentclientprotocol.com/protocol/v1/initialization
[acp-list]: https://agentclientprotocol.com/protocol/v1/session-list
[acp-schema]: https://github.com/agentclientprotocol/agent-client-protocol/blob/cf69bdd579bcf737bedb9be8ef6f7c379778fd57/schema/v1/schema.json
[agy]: https://antigravity.google/docs/ide/extensions/acp
