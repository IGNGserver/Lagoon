# SSH 设备

Lagoon 通过 SSH 连接 Linux、macOS 或 WSL 开发机，这是本应用唯一的设备连接方式。一台 SSH 设备可按需挂载并独立启停 **DeepSeek Harness (DSH)**、**OpenCode 2.x Native**、**OpenCode ACP**、**Codex** 和 **Antigravity ACP**；设备地址、登录凭据与主机指纹由同一设备上的全部 Harness 共享。

设备与 Harness 的模型、身份与存储契约见 [`DEVICE_MODEL.md`](DEVICE_MODEL.md)。

## 添加与发现

1. 点「+ 添加设备」直达 SSH 设备表单，填写地址、用户名和验证方式（密码 / 密钥 / 密钥优先）。地址支持 `user@host:port` 或 `ssh -p 端口 user@host`；不支持的 SSH 命令选项会明确提示，不会静默忽略。
2. 点「保存并检测」，先核对 SSH 主机密钥的类型和 `SHA256:` 指纹。确认后保存设备、跳入设备详情页并执行一次只读发现。发现不安装、不启动、也不停止任何远端程序。
3. 也可以先离线保存，稍后在设备详情页或首页状态条确认指纹。地址或端口变化后旧指纹不会沿用；指纹或密钥类型变化时拒绝连接，并在重新信任前展示旧值与新值。
4. 在设备详情页按需添加或开关 Harness。打开设备页仅展示缓存结果，「刷新发现」才会再次连接探测。
5. 表单中的「测试 SSH」只验证主机指纹与 SSH 登录，随后关闭测试连接。远端服务注册与 CLI 探测在「刷新发现」运行。

SSH 密码、私钥、口令与硬件/生物识别密钥均由 Android Keystore 保护；交互式验证（含一次性验证码）仅在前台本次握手中使用，不落盘。

## 5 种 Harness 的 SSH 运行时

同一台设备的全部 Harness 共用 `SshTransportPool` 中的**一条已认证 JSch 物理会话**（开启底层 SSH KeepAlive，支持网络切换自动探活恢复），按传输形态分为两类：

1. **本地隧道型（DSH、OpenCode Native）**：
   - 每条链路使用独立的 `SshForwarder` 和 OkHttp 连接池。应用通过随机 `127.0.0.1` 端口和 32 字节随机接入令牌访问本地转发器。
   - **DSH**：由 `SshDshBootstrap` 在 `~/.lagoon-ssh-dsh/` 下管理自己的 `dsh web --host 127.0.0.1 --port 0 --no-open`。启动使用 `flock` 或 macOS 的 Perl 文件锁协调客户端，保留 PID 标记供旧客户端识别，并校验进程代次和安装指纹 `web.ver`。每次建立 SSH 链路时核实监听进程归属。远端缺少验证所需工具时，使用已核实的启动记录，并在诊断日志中注明。可验证的旧 `~/.dsh-app-remote/` 实例按只读方式复用。启动命令与默认工作目录配置在 DSH Harness 详情中，修改它们不会断开同机其他 Harness。
   - **OpenCode Native**：附着 `$XDG_STATE_HOME/opencode/service.json` 或所选注册路径。发现只做匿名探活。对于配置了 Basic 凭据的实例，每次建立远端 TCP 连接时，先在该套接字上校验监听归属，再通过同一连接发送请求。后续 HTTP 请求可复用已校验的连接。应用通过受保护的读取核实登录。默认实例的「启动服务」调用 `opencode service start`，「重启服务」调用 `opencode service restart`，启停结果以所选注册重新附着为准。自定义注册由所属进程管理，应用提供刷新与外部管理说明。
2. **标准流型（Codex、Antigravity ACP、OpenCode ACP）**：
   - 共用 `SshStdioRpcTransport` 在复用的 SSH 会话上打开非 PTY exec 通道，按协议收发 JSONL / JSON-RPC 2.0 帧，并通过同一连接池执行 SFTP 只读工作区浏览（ACP）或目录查询（AGY）。
   - 同样暴露实时 `SshLinkStatus`、支持网络切换恢复与显式重试。

## 限制与验证

- 需要 SSH 登录后的 POSIX shell、可用 exec 通道及 loopback 转发。Windows 原生 cmd / PowerShell 暂不支持，请使用 WSL。
- 自动化测试基于临时目录、回环 `sshd`（Apache MINA SSHD）与虚拟凭据验证；真实开发机与 Android 真机仍需按目标环境验收。
