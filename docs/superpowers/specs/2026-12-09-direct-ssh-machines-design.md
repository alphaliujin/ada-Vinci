# 直连被控机（SSH 原生）设计文档

- 日期：2026-12-09
- 范围：ADA-controller（macOS 控制端）
- 状态：待用户批准（批准后进入实施计划）

## 1. 意图与为什么

ADA-controller 目前只能操作已经部署 agent 并接入 relay 的机器。用户希望在侧栏
relay 状态卡下方增加「直连被控机」按钮：点击后弹出 SSH 登录表单，连接验证成功后
该主机直接出现在「被控机器」列表中；其在线状态与全部远程工具调用都通过 SSH 直连，
不经过 relay。

典型场景：临时 VPS、内网服务器、客户机器等没有（或不方便）部署 ada agent 的主机，
只要能用 SSH 登录，就应该能被控制端使用；同时也降低对 relay 可用性的依赖。

## 2. 目标 / 非目标 / 反目标

### 目标

- 侧栏新增「直连被控机」入口，位置在 relay 状态卡与「被控机器」分区之间。
- 表单字段：名称（默认主机名）、主机、端口、用户名、身份文件（可选）、密码（可选）。
- 连接测试成功后登记为「直连机器」，立即出现在被控机器列表，并每 15 秒 SSH 探活。
- 直连机器可被新建会话绑定，支持全部 10 个远程工具，工具结果 schema 与 agent
  （execengine）一致。
- 同一会话可同时绑定 relay 机器与直连机器；只绑定直连机器时不需要 relay token。
- 支持两种认证：系统 ssh（`~/.ssh/config`、ssh-agent、密钥文件）与密码。
- 密码只存 Keychain；会话启动时写入 0600 helper 配置供 helper 使用；
  绝不进入 `config.json`、日志或界面回显。
- 直连机器可在设置中删除（同时清理 Keychain 密码）。
- 远端平台：Linux 与 macOS。Windows（OpenSSH）明确报「暂不支持」。

### 非目标（v1 不做）

- 直连机器的端口转发、SFTP 文件浏览、PTY 终端。
- 修改 `protocol.md`、relay 或 agent；直连完全绕开协议栈。
- Windows 直连工具实现。
- 直连机器自动发现、批量导入、主机指纹管理界面。
- 在已有会话中改绑/新增直连机器（绑定仍在创建时固定）。
- ControlMaster/连接复用、持久 SSH 会话池。
- 直连机器在 AdaLocal 中使用（仅 ADA-controller）。

### 反目标（即使能跑也算失败）

- 密码或任何凭据以明文写入 `config.json`、日志、错误消息或界面。
- 直连失败时静默回落 relay，或把直连机器标成在线。
- 未配置直连机器时改变既有 relay 行为。
- 远端命令拼接不转义，导致参数错位或命令注入（`machine`/host/user 等用户输入）。
- 直连调用失败让 helper 崩溃或污染 MCP stdio 通道。

## 3. 约束

- macOS 14+，Universal；仅 Apple 原生框架，不新增 Swift 第三方依赖。
- SSH 通过系统 `/usr/bin/ssh` 子进程执行（与项目现有「参数数组、不拼 shell」
  原则一致的部分用参数数组；远端命令字符串只在远端 shell 内拼接）。
- 直连能力放在 `AdaControllerCore`，由 App（监控/连接测试）与 `ada-mcp` helper
  （工具调用）共同复用。
- 工具结果 JSON 必须与 `internal/execengine` 一致：
  - `exec` → `{exitCode, truncated}`，流式 `ada/stdout` / `ada/stderr`；
  - `file_read` → `{data(base64), totalSize, eof}`；
  - `file_write` → `{written}`；
  - `file_edit` → `{replaced:1}`（oldText 必须唯一，错误码 -32002 语义）；
  - `file_list` → `{entries:[{name,size,isDir,modTime(RFC3339 UTC)}]}`；
  - `file_stat` → `{size,isDir,modTime,mode}`（mode 与 Go `fs.FileMode.String()` 一致）；
  - `file_delete` → `{deleted:true}`（目录必须为空）；
  - `process_list` → `{processes:[{pid,name,cpu,memBytes}]}`；
  - `process_kill` → `{killed:true}`；
  - `system_info` → `{os,arch,hostname,loadAvg,uptimeSec}`。
- 既有安全模型：敏感值进 Keychain；helper 配置 0600；日志全局掩码。
- 现有 191 个核心层测试必须保持通过。

## 4. 方案选择（已与用户确认）

| 方案 | 描述 | 结论 |
|---|---|---|
| A1. SSH 原生 · 全 10 工具 | helper 用系统 ssh 执行全部工具，先支持 Linux/macOS | **已选** |
| A2. SSH 原生 · 仅 exec | 同样直连，但只开放 exec | 未选：工具面与 relay 机器不一致 |
| B. SSH 隧道 + 远端 agent | 复用协议，但要求远端预装并运行 agent | 未选：违背零安装、登录即用 |
| C. 只登记 + exec | 最小闭环 | 未选：能力不对等 |

认证：**同时支持系统 ssh 与密码输入**（用户确认）。

方案 A1 的代价：文件/进程工具需要处理 Linux（GNU）与 macOS（BSD）命令差异；
Windows 直连暂不支持。这些在 §7、§9 中明确边界。

## 5. 总体架构

```
┌──────────────────────── ADA-controller.app ────────────────────────┐
│ SidebarView ──「直连被控机」──► DirectConnectSheet                  │
│        │                              │                            │
│        │                    AppState.addDirectMachine              │
│        │                     ├─ ConfigStore（config.json）          │
│        │                     └─ Keychain（密码，按机器 id）          │
│        │                                                           │
│        ├─ RelayMonitorService ──► relay（既有，仅 relay 机器）       │
│        └─ DirectMonitorService ──► DirectSSHClient ──► ssh 探活     │
│                                                                    │
│ ChatController ──写 helper 配置（relay + direct）──► claude          │
└──────────────────────────────────┬─────────────────────────────────┘
                                   │ stdio MCP
                       ada-mcp helper（独立进程）
                                   │
                     CompositeMachineRouter
                     ├─ MachineRouter（relay，既有）
                     └─ DirectMachineRouter
                          └─ DirectSSHClient ──► /usr/bin/ssh ──► 远端 shell
                                                          └─ 10 个工具
```

关键点：

1. App 的监控连接与直连探活互不影响；直连探活不依赖 relay 状态。
2. helper 的工具执行新增直连路由；relay 路由保持原样。
3. 直连机器的机器名与 relay 机器共用同一命名空间，必须全局唯一。

## 6. 组件设计

### 6.1 数据模型

```swift
/// 直连机器（config.json 持久化；不含密码）。
public struct DirectMachine: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var name: String        // 机器路由名（会话绑定 / 工具参数 machine）
    public var host: String        // 主机名或 IP
    public var port: Int?          // nil = ssh 默认
    public var user: String?       // nil = ssh 默认（~/.ssh/config / 当前用户）
    public var identityFile: String? // nil = ssh 默认
    public var usesPassword: Bool  // true 时密码存 Keychain
}

/// helper 配置中的直连机器（含密码，仅写入 0600 文件）。
public struct DirectMachineSpec: Codable, Equatable, Sendable {
    public var name: String
    public var host: String
    public var port: Int?
    public var user: String?
    public var identityFile: String?
    public var password: String?
}
```

- `AppConfig` 新增 `directMachines: [DirectMachine]`；`decodeIfPresent` 缺省空数组，
  旧配置无需迁移。
- `MonitorSnapshot` / `MachineStatus` 不变。UI 通过
  `AppState.isDirectMachine(name)` 决定「直连」标识，避免改动既有快照契约与测试。

### 6.2 配置与凭据

- `config.json`：只存 `DirectMachine`（名称/主机/端口/用户/身份文件/是否用密码）。
- Keychain：密码按机器 id 存 `direct-ssh-password.<机器UUID>`（service 沿用
  `com.ada-vinci.ADA-controller`）。删除直连机器时删除对应条目。
- helper 配置（会话级，0600）：`MCPHelperConfig` 新增
  `directMachines: [DirectMachineSpec]`；密码随 spec 写入（与 token 同等级）。
- 校验（`ConfigStore.validate`）：直连机器 name 非空且唯一，且不得与 relay
  `machines` 重名；host 非空；port 若存在必须在 1...65535。
- 删除直连机器：删除 config 项与 Keychain 密码，并**清理所有会话**
  `mcp/<session>/helper-config.json` 中该机器的条目（含密码）。运行中的会话
  在下一次直连工具调用时即被拒绝（见 §6.7 的逐次重读），密码也不会残留在
  旧会话配置里。
- 日志：只记录名称、主机、用户与认证方式；绝不记录密码。

### 6.3 DirectSSHClient（新增，Core）

职责：把「一次远端命令」变成一次有界、可取消、可流式的 ssh 子进程调用。

```swift
public struct DirectSSHTarget: Sendable {
    public var host: String
    public var port: Int?
    public var user: String?
    public var identityFile: String?
    public var password: String?
}

public protocol SSHProcessRunning: Sendable {  // 可注入，便于单测
    func run(target: DirectSSHTarget,
             remoteCommand: String,
             stdin: Data?,
             timeout: Duration?,
             onStdout: (@Sendable (Data) -> Void)?,
             onStderr: (@Sendable (Data) -> Void)?) async throws -> SSHProcessResult
}

public struct SSHProcessResult: Sendable {
    public var exitCode: Int32
    public var stdout: Data   // 未流式消费时收集
    public var stderr: Data
    public var timedOut: Bool
}
```

进程参数（全部通过 argv 传递，不经本地 shell）：

```
/usr/bin/ssh
  -o BatchMode=yes|no
  -o ConnectTimeout=10
  -o StrictHostKeyChecking=accept-new
  -o ServerAliveInterval=15 -o ServerAliveCountMax=3
  -o NumberOfPasswordPrompts=1
  [-p <port>]
  [-i <identityFile>]
  <user@host 或 host>
  <remoteCommand>            # 单个 argv，远端 shell 执行
```

- 密码认证：设置子进程环境
  `SSH_ASKPASS=<支持目录>/ssh/askpass.sh`、`SSH_ASKPASS_REQUIRE=force`、
  `DISPLAY=:0`、`ADA_SSH_PASSWORD=<password>`。askpass.sh（0700）内容为
  `#!/bin/sh\nprintf '%s\n' "$ADA_SSH_PASSWORD"\n`，由首次使用时写入。
  `BatchMode=no`；否则 `BatchMode=yes`。
- 远端 shell：sshd 会用远端用户的登录 shell 执行命令，csh/fish 等会破坏 POSIX
  语法。因此所有远端命令统一包裹为 `/bin/sh -c '<script>'`（Linux/macOS 均自带
  `/bin/sh`），内层脚本再按 POSIX 单引号规则转义；外层只负责把整个脚本作为一个
  参数交给登录 shell。
- 平台检测：探测命令为 `/bin/sh -c 'uname -s'`；若失败或输出为空，再执行一次
  `cmd /c ver`（Windows OpenSSH 的 cmd/PowerShell 都可用）——能识别为
  「Microsoft Windows」时归类为「暂不支持」，避免把它误报成认证失败。
- 主机名校验：host/user 不得以 `-` 开头，host 仅允许
  `[A-Za-z0-9._:%-]`（IPv6 字面量可用），避免参数被当作 ssh 选项。
- 首次连接 `accept-new` 写入用户 `known_hosts`；界面文案提示首次指纹由 SSH
  自身确认（非交互）。
- 超时：到时先 `terminate()`，宽限 2 秒后 `kill()`；结果标记 `timedOut`。
- 取消：`Task` 取消同样走 terminate/kill；router 另外提供按 token 取消。
- 流式：stdout/stderr 各自管道，读到即回调；`exec` 用流式，其余工具收集。

### 6.4 DirectToolExecutor（新增，Core）

把 10 个工具映射为远端命令并解析结果。持有 `DirectSSHClient` 与每台机器缓存的
远端平台（`uname -s`：`Linux` / `Darwin`；其他报不支持）。

- 所有路径/参数经 POSIX 单引号转义（与 execengine `shellQuote` 同规则）。
- `exec`：
  - 远端命令：`[cd <cwd> &&] [env 'K=V' ...] <command> <quoted args...>`，
    语义与 agent 的 `/bin/sh -c` 拼接一致（command 本身是 shell 字符串）。
  - 流式转发 stdout/stderr；stdout+stderr 合计 16 MiB 预算，超出后继续排空并
    标记 `truncated`。
  - `timeoutMs` 透传为超时；超时/取消返回工具错误。
  - ssh 自身失败（255 且 stderr 匹配连接/认证错误）作为工具错误返回，
    不伪装成命令退出码。
- `file_read`：`test -f` 校验（跟随符号链接）→ `wc -c` 取 totalSize →
  `tail -c +<offset+1> | head -c <limit> | base64`。limit 默认 262144、
  上限 32 MiB；本地 `Data(base64Encoded:options:.ignoreUnknownCharacters)`。
  `eof = offset + 实际字节数 >= totalSize`。
- `file_write`：校验父目录存在、目标为普通文件或不存在 →
  `cat > <path> && chmod <octal> <path>`，原始字节经 ssh stdin 送入；
  返回 `{written: n}`。
- `file_edit`：`wc -c` 校验上限 32 MiB → `cat` 读回 → 本地统计 oldText 唯一性
  （0 或 >1 返回唯一性错误）→ 替换后写回（保留原权限：原地截断写）。
- `file_list`：按平台执行（`LC_ALL=C`，符号链接不跟随）：
  - Linux：`find <p> -mindepth 1 -maxdepth 1 -exec stat -c '%s\t%Y\t%F\t%n' {} +`
  - Darwin：`find <p> -mindepth 1 -maxdepth 1 -exec stat -f '%z\t%m\t%HT\t%N' {} +`
  - 本地按名称排序，`modTime` 转 RFC3339 UTC；`isDir` 由类型字段判断。
  - 限制：文件名含换行/制表符时解析受限（记录为已知限制）。
- `file_stat`：`stat -L`（跟随链接）+ 数字 mode（Linux `%a`、Darwin `%Lp`）；
  本地渲染与 Go `fs.FileMode.String()` 一致的 mode 字符串。
- `file_delete`：链接 → `rm`；目录 → `rmdir`（非空报「目录非空，v1 不支持
  递归删除」）；普通文件 → `rm`；不存在 → not found。
- `process_list`：Linux `ps -eo pid=,comm=,pcpu=,rss=`；
  Darwin `ps -axo pid=,ucomm=,pcpu=,rss=`；RSS 为 KiB → `memBytes = rss*1024`。
  CPU 为 ps 瞬时百分比，与 gopsutil 的两次采样差值语义略有差异（记录为已知限制）。
- `process_kill`：`kill -0` 判存在 → `kill <pid>`（SIGTERM）。
- `system_info`：
  - Linux：`uname -m`、`hostname`、`/proc/loadavg` 前三值、`/proc/uptime`；
  - Darwin：`uname -m`、`hostname`、`sysctl -n vm.loadavg`、`kern.boottime`
    与当前时间差。
  - 单次 ssh 输出带分隔符，本地解析为 `{os,arch,hostname,loadAvg,uptimeSec}`。

### 6.5 DirectMachineRouter（新增，Core）

- 实现 `MachineRouting` 的 `call/cancel/statuses/refresh/reapIdle/shutdown`。
- 每台机器一个串行闸门（同机调用排队，避免并发 ssh 争抢）；跨机器并行。
- 记录在途调用的 token 与子进程；`cancel(machine:token:)` 只终止对应调用。
- `statuses` 对直连机器回 `unknown`（helper 不使用）；`refresh` 空操作。
- `shutdown` 终止全部在途 ssh。
- 失败语义：连接/认证 → `.closed` 或专用错误（MCPServer 转为 `isError`）；
  远端工具错误按工具返回的文本映射为 `toolError`。

### 6.6 CompositeMachineRouter（新增，Core）

- 持有可选的 relay `MachineRouter` 与 `DirectMachineRouter`。
- 按机器名集合分流 `call` / `cancel` / `statuses` / `refresh` / `reapIdle` /
  `shutdown`；未知名字按 relay 处理（与当前行为兼容）。
- helper 装配：有 relay 机器才创建 `RelayConnection`；直连机器来自 spec。

### 6.7 helper 配置与装配

`MCPHelperConfig`：

```json
{
  "relayURL": "wss://relay.example.com",
  "clientToken": "...",
  "machines": ["win-pc"],
  "directMachines": [
    {"name": "vps-1", "host": "203.0.113.7", "port": 22,
     "user": "root", "identityFile": null, "password": "..."}
  ]
}
```

- 校验规则调整：
  - `machines` 非空 ⇒ `relayURL` 合法且 `clientToken` 非空（既有规则）；
  - `machines` 为空且 `directMachines` 非空 ⇒ 允许 `relayURL`/`clientToken` 为空；
  - 两者都为空 ⇒ 非法（helper 无事可做）。
  - `directMachines` 名称非空且与 `machines` 不重名。
- 密码绝不进入错误消息；错误消息只引用名称/主机。
- helper 启动：按需创建 relay 连接；`MCPServer.allowedMachines` 为两者并集。
- **配置逐次生效**：helper 每次直连 `tools/call` 前重新读取 `--config` 文件，
  以其中的 `directMachines` 为准并校验目标机器仍在列表内。文件被删除/条目被
  移除时，该调用立即以「机器不在本会话的直连配置内」拒绝。这样 App 删除机器时
  无需重启或杀掉运行中的会话，密码也会随条目从磁盘清除。

### 6.8 DirectMonitorService（新增，Core）

- `Configuration { machines: [DirectMachineSpec] }`（含密码，来自 Keychain）。
- 每 15 秒并发探活（上限 3 台同时），执行 `ssh <target> 'uname -s'`（8 秒超时）。
- 状态映射：
  - 成功 → `.online`；
  - 连接失败/超时 → `.offline`；
  - 认证失败、主机密钥不匹配、密码缺失、平台不支持 → `.unknown`（配置问题）。
- 发布 `AsyncStream<[MachineStatus]>`，顺序与配置一致；`stop()` 终止流。
- AppState 持有 relay 快照与直连状态，暴露合并后的 `machines` 供侧栏与新建会话
  弹窗使用。

### 6.9 AppState 与界面

- 侧栏：relay 状态卡分区下方新增一行按钮「直连被控机」（`cable.connector`），
  点击打开 `DirectConnectSheet`。
- 侧栏机器行：直连机器显示「直连」标识；relay 机器保持原样。
- `DirectConnectSheet`：
  - 字段：名称（默认 host）、主机、端口（默认 22，可清空）、用户名（可空）、
    认证方式（系统 ssh / 密码）、身份文件（可选）、密码（SecureField）。
  - 主按钮「连接并添加」：先执行一次探活（`uname -s`），成功才落盘；
    失败就地展示脱敏后的 stderr，不持久化。
  - 成功：写 config + Keychain（密码时）→ 触发直连监控刷新 → 关闭并提示。
  - 主机名/名称冲突、Windows 远端、认证失败分别给出明确文案。
- 设置 → 机器：新增「直连机器」列表（名称、user@host:port、认证方式、删除），
  删除需二次确认并清理 Keychain；「添加直连机器…」复用同一 sheet。
- `NewChatSheet`：可选主机 = relay 机器 ∪ 直连机器，展示来源标识与在线状态。
- `requestNewChat`：任一类机器存在就弹出选择框；都没有才直接建本机会话。
- 缺 token 横幅：仅当配置了 relay 机器（或完全没有机器）时提示；只有直连机器
  时不显示该横幅，relay 状态卡自然显示「未连接」。
- 启动：有 token → 启动 relay 监控；有直连机器 → 启动直连监控；互不依赖。
- `hasActiveWork` / `shutdown` 纳入直连监控。

### 6.10 ChatController 与绑定

- 绑定名集合拆分为：
  - `directNames = bound ∩ config.directMachines`（密码从 Keychain 读取）；
  - `relayNames = bound − directNames`（保持顺序）。不在任何配置里的旧名字
    也留在 relayNames 中，维持「按 relay 机器处理、调用时失败」的既有行为；
  - 因此 `machines` 字段 = relayNames，`directMachines` 字段 = 直连 spec 列表。
- 启动前置检查（fail fast，与缺 token 同风格）：
  - 某个直连机器声明了密码认证，但 Keychain 读取失败/为空 → 拒绝启动并列出
    机器名，提示重新添加该直连机器；
  - 绑定的直连机器在配置中已不存在（被删除）→ 落入 relayNames；若同时没有
    relay token，错误文案要列出这些名字并提示「可能已删除，请新建会话重新选择」。
- 仅当 `relayNames` 非空才要求 relay token；只绑直连机器的会话无 token 也能启动。
- helper 配置写入 `machines: relayNames`、`directMachines: directSpecs`。
- 只绑直连机器的会话：不创建 relay 连接；`relayURL`/`clientToken` 写空串。
- 系统提示中的主机列表仍使用会话绑定名（不区分来源）。
- 会话运行期间不因直连机器删除而改变绑定；调用时自然失败并报错。

## 7. 平台矩阵与已知限制

| 能力 | Linux | macOS | Windows(OpenSSH) |
|---|---|---|---|
| exec（流式） | ✅ | ✅ | ❌ 报不支持 |
| file_read/write/edit/delete | ✅ | ✅ | ❌ |
| file_list/stat | ✅ | ✅ | ❌ |
| process_list/kill | ✅ | ✅ | ❌ |
| system_info | ✅ | ✅ | ❌ |
| 密码认证 | ✅ | ✅ | — |

已知限制：

- 文件名含换行/制表符时 `file_list` 解析受限；文件读写本身不受影响。
- `process_list` 的 CPU% 是 ps 瞬时值，与 agent 的两次采样差语义不同。
- 无 ControlMaster：每次工具调用都新建 ssh 连接（约百余毫秒握手）；后续可优化。
- 超时/取消会终止本地 ssh；远端进程依赖 sshd 在连接关闭时回收，属尽力而为。
- 首次连接 `accept-new` 自动记录主机密钥；中间人风险由用户首次连接时承担。

## 8. 安全设计

- 命令构造：本地 argv 数组调用 ssh；远端命令里的所有用户数据经 POSIX 单引号
  转义；host/user 拒绝 `-` 开头并限制字符集，避免 ssh 选项注入。
- 密码：仅 Keychain 与会话级 0600 helper 配置；askpass 通过子进程环境传递
  （同一用户可见，等同于用户自身 shell 权限）；日志/错误/界面全局掩码。
- 主机密钥：`StrictHostKeyChecking=accept-new`；不做自动跳过校验。
- 失败关闭：连接/认证/平台不支持一律报错，不落到 relay，不吞错。
- helper：stdout 仍只写 MCP 协议；ssh 的 stderr 只作为工具错误文本或日志。
- 删除即吊销：App 删除直连机器时清理所有会话 helper 配置中的该条目；helper
  在下一次直连调用前重读配置，立即拒绝已删除机器。运行中的会话无需被强杀。
- 删除机器：同时删除 Keychain 密码与配置项；已建会话的绑定名保留，但直连
  凭据与条目已不可用。

## 9. 测试策略

单元测试（新增，优先覆盖纯逻辑）：

- `DirectMachine` 校验：重名（跨 relay/直连）、空名、端口范围、旧配置迁移。
- `MCPHelperConfig`：仅直连（空 token 合法）、混合、两者皆空非法、密码不进错误消息。
- `MCPConfigBuilder`：直连 spec 写入 helper 配置；仅直连会话的配置生成。
- SSH 参数构造：host/user 选项注入拒绝、端口/身份文件、密码环境与 askpass、
  远端命令单引号转义。
- 工具命令构造与解析：Linux/Darwin 两套 fixture（file_*、process_*、system_info），
  含特殊字符路径、非唯一 oldText、目录非空删除、limit 钳制。
- `DirectMachineRouter`：同机串行、跨机并行、取消只影响目标调用、shutdown。
- `CompositeMachineRouter`：按名字分流、未知名字走 relay。
- `DirectMonitorService`：状态映射（成功/连接拒绝/认证失败/超时）、顺序、stop。
- `RelayMonitorService` 等既有测试保持通过（不改其契约）。

手工验收（需真实 SSH 主机）：

- 密钥与密码两种方式各连接一次；错误密码文案正确。
- 新会话绑定直连机器，跑 `exec`（流式输出）、file_*、process_*、system_info。
- 断网/关机后状态转离线；恢复后转在线。
- 只绑直连机器时无 relay token 也能会话。
- 混合绑定 relay + 直连同一会话，两个工具调用均成功。
- 删除直连机器后，新建会话列表不再出现，Keychain 条目已清理。

## 10. 实施顺序（供计划阶段展开）

1. 模型与配置：`DirectMachine`、`AppConfig.directMachines`、校验、Keychain 账号。
2. `DirectSSHClient` + 参数/转义/askpass + 可注入进程运行器与单测。
3. `DirectToolExecutor` 10 工具命令与解析 + 双平台 fixture 单测。
4. `DirectMachineRouter` + `CompositeMachineRouter` + 单测。
5. helper 配置扩展、relay 可选化、`AdaMCPMain` 装配。
6. `DirectMonitorService` + AppState 合并状态。
7. UI：侧栏按钮、`DirectConnectSheet`、机器标识、设置页直连列表、新建会话并集。
8. ChatController 绑定拆分与 token 条件。
9. 文档更新（README / 设计文档回顾）与手工验收。

每步 TDD：先写失败测试，再实现，最后回归全部既有测试。

## 11. 风险与缓解

| 风险 | 缓解 |
|---|---|
| Linux/macOS 命令差异 | 平台检测 + 每平台独立命令与 fixture 测试；不支持的输出形态明确报错 |
| askpass 在旧 OpenSSH 不可用 | 要求 `SSH_ASKPASS_REQUIRE`（macOS 14 自带 9.x）；失败时提示改用密钥 |
| 首次连接主机密钥 | `accept-new` + 界面提示；不提供「跳过校验」开关 |
| 长命令超时后远端残留 | 本地 kill + sshd 会话回收；文档标注尽力而为 |
| helper 配置含密码 | 0600、仅会话级目录、随会话删除；与 token 同等级 |
| 直连调用延迟 | 每次调用新建连接；后续可加 ControlMaster |
| 工具结果与 agent 不一致 | 以 execengine schema 为契约，逐工具 fixture 对齐 |

## 12. 已由我做出的实现层决定（可复核）

- 机器名默认取 host，可在表单中修改；v1 不支持编辑，只能删除后重加。
- 直连机器的凭据以「是否密码认证」区分；密钥认证不保存任何私钥内容。
- `MachineStatus` 不新增字段，来源标识由 UI 查配置决定，避免波及既有快照测试。
- 直连监控独立于 relay 监控（`DirectMonitorService`），不改 `RelayMonitorService`
  的契约。
- 直连探活使用 `uname -s`，同时完成平台检测与连通性验证。
- 未知/已删除的绑定名继续按 relay 机器处理，保持旧会话行为。
- 只支持 Linux 与 macOS 远端；Windows 直连在连接测试阶段即拒绝。
- 删除直连机器不杀运行中的会话：通过「App 清理各会话 helper 配置 + helper
  逐次重读配置」实现下一次调用即时吊销，密码随条目从磁盘清除。
- 所有远端命令统一包裹 `/bin/sh -c`，不依赖远端登录 shell 类型（csh/fish 兼容）。
- Windows 识别使用 `uname -s` 失败后的 `cmd /c ver` 二次探测，与认证失败区分。
- 直连凭据缺失（Keychain 读不到密码）在会话启动时 fail fast；已删除的直连
  机器名归入 relayNames，按旧语义处理并在缺 token 的错误文案中列出。

## 13. 留给实施者的决定

- 具体 Swift 进程封装（`Process` + `Pipe` + 读取回调/AsyncStream）的实现细节与
  缓冲区大小。
- 各工具远端命令的精确写法与错误文案（需满足 §3 的 schema 与 §7 的限制）。
- 新单测的文件拆分与命名（沿用现有 `*Tests.swift` 风格）。
