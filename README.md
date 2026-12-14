# ada Vinci

网络通道平台：本地 macOS 的 AI 工具（Claude Code / Codex / Hermes）经公网中继
操作远端计算机（Windows / macOS / Linux），远端零入站暴露。

- 线上协议：`protocol.md` —— Go 与 Swift 双实现的冻结契约（v1）
- 设计/计划文档：`docs/superpowers/specs/`、`docs/superpowers/plans/`
- 最新发布：**v0.1.0**（https://github.com/alphaliujin/ada-Vinci/releases/tag/v0.1.0）

## 架构

三个角色：**client**（本地 macOS 控制端）、**relay**（公网中转）、**agent**（远端被控机）。
client 与 agent 都只对 relay 发起出站 WebSocket 连接；relay 对通道做盲桥接，
仅消费 OPEN 的路由字段与控制事件。

控制端的 relay 连接有两条：App 自身的监控连接（`clientType=controller`，负责状态与
自动发现）和每个聊天会话的 `ada-mcp` helper 连接（`clientType=helper`，负责远程工具）。
控制端还可绕过 relay，直接用系统 SSH 连接被控机（直连通道）。relay 注册表以
「主机名（私网IP）」作为机器唯一身份，agent 配置里的 `name` 仅作分组；控制端通过
`GET /api/discovery/machines` 自动发现在线被控机。

```mermaid
flowchart LR
    AI["AI 工具<br/>Claude Code / Codex / Hermes"]
    subgraph MAC["本地 macOS"]
        LOCAL["AdaLocal.app<br/>MCP stdio 桥 · 端口转发"]
        CTRL["ADA-controller.app<br/>原生聊天界面<br/>监控 + 会话 helper"]
    end
    subgraph VPS["ada-relay · 公网 VPS"]
        WSC["/client 端点"]
        WSA["/agent 端点"]
        DISC["发现接口<br/>/api/discovery/machines"]
        CORE["注册表 · 盲桥接 · 管理面/仪表盘"]
        WSC --- CORE
        WSA --- CORE
        DISC --- CORE
    end
    subgraph REMOTE["远端计算机 · 零入站"]
        AGENT["agent-win / agent-linux / agent-mac<br/>分组 name + 机器身份"]
        TARGET["本地服务<br/>127.0.0.1:port"]
        SSHD["SSH 服务<br/>直连目标（可选）"]
    end
    AI -->|"MCP stdio"| LOCAL
    LOCAL -->|"wss + client token"| WSC
    CTRL -->|"wss ×2 + client token"| WSC
    CTRL -.->|"HTTPS + client token"| DISC
    CTRL -.->|"ssh 直连（可选）"| SSHD
    AGENT -->|"wss + 机器 token"| WSA
    AGENT --> TARGET
```

| 角色 | 实现 | 产物 |
|---|---|---|
| relay | Go，单二进制，内嵌 Web 仪表盘 | `ada-relay`（Linux VPS） |
| agent | Windows：Go + Win32 原生窗口；Linux：Go + Bubble Tea TUI；macOS：Swift + SwiftUI | `agent-win.exe` / `agent-linux` / `agent-mac.app` |
| client | AdaLocal.app（Swift，MCP 桥 + 端口转发）；ADA-controller.app（Swift，Claude Code 图形控制端，含监控/helper 两条 relay 连接与可选 SSH 直连） | macOS 应用 |

更完整的结构图（含三端内部模块、监控/helper 两条控制端 relay 连接、自动发现与 SSH 直连数据流）：
`docs/architecture-overview.html`，Mermaid 源见 `docs/architecture-overview.mmd`。

## 仓库结构

```
ada-vinci/
├── protocol.md                  # 线上协议规范 v1（冻结契约，双实现以此为准）
├── go.mod / go.sum              # Go module：github.com/alpha/ada-vinci
├── relay.example.yaml           # ada-relay 配置样例
├── ada-vinci.xcworkspace        # macOS Xcode 工作区（agent/mac + local）
│
├── internal/                    # Go 共享核心（relay 与 Go agent 共用）
│   ├── proto/                   #   帧编解码、通道/会话、流控、控制事件（零第三方依赖）
│   ├── transport/               #   WebSocket 适配器、应用层心跳
│   ├── execengine/              #   MCP NDJSON JSON-RPC 执行引擎：exec / 文件 / 进程 / 系统信息
│   └── agent/                   #   Go agent 通用层：配置、握手、退避重连、TCP 转发、状态/流量
│
├── relay/                       # ada-relay：公网中继（Go 单二进制）
│   ├── main.go                  #   入口：TLS 三模式（autocert / files / off）双监听
│   ├── server.go                #   /client、/agent 端点、token 鉴权、注册握手
│   ├── bridge.go                #   通道盲桥接（ID 映射、WINDOW 透传、attach/detach）
│   ├── registry.go              #   机器注册表（在线状态、心跳、流量）
│   ├── identity.go              #   展示标识：主机名（私网IP）
│   ├── admin.go / sse.go        #   管理 API（仅回环）与 SSE 事件流
│   ├── web.go + web/index.html  #   内嵌 Web 仪表盘（go:embed，公网可读 + 令牌管理）
│   ├── config.go                #   YAML 配置加载与校验（权限过宽拒绝启动）
│   └── *_test.go                #   单元/集成测试；swift_interop_test.go 为 Go↔Swift e2e
│
├── agent/
│   ├── win/                     # Windows agent：Go + Win32 原生窗口（无控制台）
│   ├── linux/                   # Linux agent：Go + Bubble Tea TUI（状态栏 + 日志视口）
│   └── mac/                     # macOS agent 外壳：SwiftUI MenuBarExtra，复用 AdaCore
│
├── AdaCore/                     # Swift Package（macOS 14+）
│   ├── Sources/AdaProtocol/     #   帧/通道/会话/流控（与 Go 端同契约）
│   ├── Sources/AdaTransport/    #   URLSessionWebSocketTask、握手、心跳、退避、流量计数
│   ├── Sources/AgentMac/        #   macOS agent 核心：MCP server、工具集、exec、TCP 转发
│   ├── Sources/AdaClient/       #   relay 客户端库
│   └── Sources/agent-mac-cli/   #   agent 命令行入口
│
├── local/                       # AdaLocal.app：本地 macOS 客户端
│   ├── Sources/AdaLocalCore/    #   daemon/CLI、MCP server（10 工具 + machine 路由）、
│   │                            #   端口转发（NWListener，仅 127.0.0.1）、unix socket、重连
│   ├── Sources/AdaLocalUI/      #   菜单栏 UI
│   └── Sources/AdaLocalApp/     #   应用入口（GUI 内嵌 daemon；另有 CLI 子命令与 mcp stdio shim）
│
├── ADA-controller/              # ADA-controller.app：macOS 原生 AI 控制端（详见其 README）
│   ├── Sources/AdaControllerCore/   # 模型、relay 监控与自动发现、Claude 子进程、
│   │                                # 控制通道、直连 SSH、权限协调、配置/密钥/转录/日志
│   ├── Sources/AdaControllerUI/     # 聊天界面、侧栏、设置、权限 sheet
│   ├── Sources/AdaControllerApp/    # 应用入口 / 菜单 / Asset Catalog
│   ├── Sources/ada-mcp/             # 随包 stdio MCP helper（独立 relay 连接，clientType=helper）
│   ├── Tests/                       # 核心层单元测试
│   └── scripts/                     # 构建、发布、公证、产物校验
│
├── docs/
│   ├── architecture-overview.mmd    # 架构总览图（源码）
│   ├── architecture-overview.html
│   └── superpowers/
│       ├── specs/                   # 各阶段设计文档（P0…P6、agent 重命名、终端 UI、
│       │                            # 客户端/机器标识、公网仪表盘、ADA-controller）
│       └── plans/                   # 与 specs 对应的 TDD 实施计划
│
└── scripts/
    ├── build-agent-mac.sh       # 构建 agent-mac.app（xcodegen + xcodebuild Release）
    ├── build-macos-local.sh     # 构建 AdaLocal.app
    ├── interop.sh               # 互操作测试入口
    └── manual-probe/main.go     # 手工验收用 MCP 探针（exec/file 等单工具调用）
```

生成产物不入库（见 `.gitignore`）：根目录 `build/`（本地构建）、`dist/`（发布包）、
各 Xcode 工程的 `*.xcodeproj`/`build/`、`AdaCore/.build/`。

## 模块说明

### internal/ —— Go 共享核心

| 包 | 职责 |
|---|---|
| `proto` | 契约实现：6 字节帧头（kind + flags + channelID）、通道生命周期、256 KiB 初始窗口的流控、应用层 PING/PONG、注册/控制事件。零第三方依赖，带 fuzz/roundtrip 测试。 |
| `transport` | 把 `coder/websocket` 适配为 `proto.Transport`；应用层 Keepalive（30 s PING / 90 s 超时）。 |
| `execengine` | exec 通道的 NDJSON JSON-RPC 引擎：`exec`（流式 `ada/stdout`/`ada/stderr`、超时杀进程树、16 MiB 截断、Windows GBK→UTF-8）、文件六工具（base64 + 分页）、进程/系统信息工具。 |
| `agent` | Go agent 通用层：配置文件解析与命令行覆盖、连接握手（401/403 探测）、指数退避重连、TCP 拨号转发、状态日志与流量计数、本机私网 IP 选路。 |

### relay/ —— ada-relay

- 端点：`/agent`（`A-` 被控端令牌）、`/client`（`C-` 控制端令牌），均 `Authorization: Bearer`。
  所有无前缀的 WS 令牌一律拒绝（admin 管理令牌无前缀，仅管理面使用，不受影响）。
- 被控端认证两种方式并存：`auth.machines` 静态配置（令牌须 `A-` 开头、绑定分组名），
  或仪表盘「被控端令牌」生成动态 `A-` 令牌（最多 100 个，只存 SHA-256 摘要、
  不绑定分组名，分组名由 agent 注册时提供）。
- 控制端认证支持两种模式（`auth.mode`）：
  - `static`（默认）：所有控制端共用一个静态 `client_token`（须 `C-` 开头）；
  - `app_token`：在管理面或公网仪表盘「控制端令牌」生成随机令牌（最多 100 个），
    明文只在生成时显示一次，服务器只保存 SHA-256 摘要与使用记录；删除后既有连接
    立即断开且无法重连。控制端把令牌填入「设置 → 一般 → 客户端令牌」并保存在本机钥匙串。
- 注册表按机器唯一身份「主机名（私网IP）」路由；agent 上报的 `name` 仅作分组，
  同组多台机器可同时在线。`MachineInfo`/发现接口同时返回 `key`（唯一身份）与 `name`
  （分组），仪表盘主列显示身份、副行显示分组。
- 控制端可通过 `GET /api/discovery/machines`（`C-` 令牌鉴权、不记用量）自动发现在线
  被控机；返回精简字段（key/name/identity/os/arch/版本/在线时长）。
- `access.machine_visibility` 默认 `scoped`：控制端注册时携带已导入被控端 token 的
  SHA-256 列表（注册事件 `machineTokenHashes`，发现请求头
  `X-Ada-Machine-Token-Hashes`），relay 只返回命中的机器；未命中机器的 OPEN 与离线
  一样返回 `0x0001 UNKNOWN_MACHINE`，不泄露机器是否存在。`all` 仅供灰度/回滚，
  会忽略这些哈希。
- client 注册可携带 `clientType`（`controller` / `helper`），仅用于仪表盘区分连接类型。
- 桥接层剥离 OPEN 的 `target`（机器唯一身份；分组名仅在无歧义时回退），在目标连接上
  重新分配通道 ID，双向泵字节并透传 WINDOW。
- 管理面 `admin_listen`（默认 `127.0.0.1:8080`）提供列表/kick + SSE；公网 443 上复用列表 API 与仪表盘（登录 cookie 会话），并在 `app_token` 模式下开放控制端令牌管理（`static` 模式显示禁用提示），踢人仍仅限本机。
- 概览页展示中转服务器整机状态（CPU/负载、内存、根磁盘、网络速率与累计、运行时长），
  数据来自 `GET /api/host-metrics`（admin 鉴权，gopsutil 采集，页面每 5 秒刷新）。
- 管理员令牌二选一：`auth.admin_token`（静态，不支持轮换）或 `auth.admin_token_file`
  （独立文件 0600，缺失时自动生成，轮换接口原子更新）；`mail:` 段启用邮件找回
  （SMTP 主机/端口/账号/密码/发件/收件均可在仪表盘配置，存 `settings_file` 0600），
  详见「快速上手」第 4 步。

### agent/ —— 远端 agent

三种平台外壳共享同一套协议与执行引擎（macOS 外壳复用 `AdaCore`）：

| 平台 | 入口 | UI | 说明 |
|---|---|---|---|
| Windows | `agent/win` | Win32 原生窗口（`-H=windowsgui` 无控制台） | 日志同时落盘 `agent-win.log`；关窗即退出 |
| Linux | `agent/linux` | Bubble Tea TUI | 固定状态栏 + 可滚动日志视口；SSH 掉线即退出（建议 tmux/systemd） |
| macOS | `agent/mac` | SwiftUI MenuBarExtra | `agent-mac.app`，显示中转/本地接入状态、流量、日志 |

### AdaCore/ —— Swift Package

| Target | 职责 |
|---|---|
| `AdaProtocol` | 帧/通道/会话/流控的 Swift 实现（与 `internal/proto` 同契约）。 |
| `AdaTransport` | URLSessionWebSocketTask 传输、注册握手（含 401/403 探测）、Keepalive、退避、流量统计。 |
| `AgentMac` | macOS agent 核心：MCP server（NDJSON JSON-RPC）、exec/文件/进程/系统工具、TCP 转发。 |
| `AdaClient` | relay 客户端库（供 AdaLocal 复用）。 |
| `agent-mac-cli` | agent 的命令行可执行入口。 |

### local/ —— AdaLocal.app

一个二进制：GUI（内嵌常驻 daemon）、CLI 子命令（`machines` / `status` / `forward` /
`tokens`）、`mcp` stdio shim：

- `AdaLocalCore`：常驻 daemon 维持 relay 连接；本地 MCP server 暴露 11 个工具，
  必填 `machine` 参数做跨机器路由；`ForwardManager` 用 NWListener 只在
  `127.0.0.1:<port>` 监听并拨号到远端；unix socket 连接 daemon 与 shim。
- `AdaLocalUI`：菜单栏状态面板（中继/机器/转发/日志）。
- 配置：`~/Library/Application Support/AdaLocal/config.json`（600）。`machines`
  非空时同时作为 MCP `tools/call` 的机器允许清单，清单外的 machine 直接回 -32602。
  `machineTokens` 是已导入的被控端原始 token 数组；用 `AdaLocal tokens list`、
  `tokens add <A-...>`、`tokens remove <index>` 增删（序号从 1 开始），命令直接改配置并
  提示重启 daemon，daemon 重连时只向 relay 发送 SHA-256 哈希。

### ADA-controller/ —— 原生 AI 控制端

macOS 14+ SwiftUI 应用：原生聊天界面内嵌 Claude Code CLI（stream-json + stdio 控制协议），
随包 `ada-mcp` helper 以独立 relay 连接执行 11 个远程工具；App 自身另有一条监控连接
（状态 + 自动发现）。本机工具权限经原生 sheet fail-closed 把关；密钥只进 Keychain。
另支持 SSH 直连被控机：App 独立探活与执行，读取类工具直通，执行/写入/删除类操作逐次
审批，helper 不持有 SSH 凭据。细节（安全模型、构建/公证、验收清单）见
[`ADA-controller/README.md`](ADA-controller/README.md)。

## 协议速览（完整见 `protocol.md`）

- 一条 WebSocket = 一个 `Session`；其上多路复用多条 `Channel`（channel 0 为控制通道）。
- 帧头 6 字节：`kind(1) + flags(1) + channelID(4)`，大端；payload ≤ 32 KiB，更大流分帧重组。
- 帧类型：`OPEN 0x01`、`DATA 0x02`、`CLOSE 0x03`、`PING 0x04`、`PONG 0x05`、`WINDOW 0x06`、`EVENT 0x07`。
- 流控：每通道每方向独立滑动窗口，初始信用 256 KiB；消费后回 WINDOW 归还。
- exec 通道 = NDJSON 承载的 MCP（JSON-RPC 2.0）；文件内容与输出块一律 base64。
- 工具集（11 个）：`exec`（流式）/ `file_read` / `file_write` / `file_edit` / `file_list` /
  `file_stat` / `file_delete` / `process_list` / `process_kill` / `system_info` /
  `system_keep_awake`（仅 Windows agent 支持，按需防锁屏/唤醒显示器）。
- 版本协商：注册时带 `protoVersion`，不兼容回 `VERSION_MISMATCH`；加字段兼容，改语义需递增版本。

## 构建与测试

Go（relay + Win/Linux agent）：

```bash
go build ./...
go test -race ./...
go vet ./...
```

Swift 核心（macOS，Swift 6 工具链）：

```bash
cd AdaCore && swift test
```

Go ↔ Swift 互操作 e2e（真 Go relay + 真 Swift agent）：

```bash
go test -tags interop ./relay -run TestSwiftInterop -v
```

macOS 三个 Xcode 工程（均用 XcodeGen，`project.yml` 为源）：

```bash
./scripts/build-agent-mac.sh     # agent-mac.app
./scripts/build-macos-local.sh   # AdaLocal.app
cd ADA-controller && ./scripts/build.sh   # ADA-controller.app（测试/发布见其 README）
```

## 快速上手

### 1. 启动 relay

```bash
cp relay.example.yaml relay.yaml   # 改 token 与域名
chmod 600 relay.yaml               # 配置含全部 token，权限过宽会拒绝启动
go run ./relay -config relay.yaml
```

令牌用 `openssl rand -hex 32` 生成并加角色前缀：控制端 `C-`、被控端 `A-`。
每台机器一个独立令牌：可登记在 `auth.machines`（须 `A-` 开头，绑定分组名），
或在仪表盘「被控端令牌」生成动态令牌（不绑定分组名）。`auth.machine_tokens_file`
缺省为工作目录下 `machine-tokens.json`，建议生产显式写
`/var/lib/ada-relay/machine-tokens.json`；它不能与 `auth.app_tokens_file` 同路径。

控制端令牌二选一：

- `auth.mode: static`：填写 `auth.client_token`（须 `C-` 开头），所有控制端共用；
  仪表盘「控制端令牌」区域显示禁用提示，创建/删除接口返回 409（静态模式不产生
  可用的动态令牌）；
- `auth.mode: app_token`：访问仪表盘（`https://relay.zaowu.team/` 或本机
  `http://127.0.0.1:8080`）的「控制端令牌」区域生成令牌（最多 100 个），把明文
  填入控制端设置并保存。服务器只在 `auth.app_tokens_file` 保存摘要；删除令牌后
  既有连接立即断开，对应控制端无法重连。

### 2. 配置并启动 agent

- **Windows / Linux**：exe 同目录 `agent-win.json` / `agent-linux.json`（旧名 `ada-agent.json` 自动兼容）：

  ```json
  {"relayURL": "https://your-relay.example.com", "token": "A-机器token", "name": "office"}
  ```

  命令行可覆盖：`-config <path>` `-relay <url>` `-token <tok>` `-name <n>`。

- **macOS**：`~/Library/Application Support/agent-mac/config.json`（600），字段同上。
- `token` 须为 `A-` 开头的被控端令牌（静态 `auth.machines` 或仪表盘生成）。
- 同一个动态 `A-` 令牌可由多台 agent 共用：控制端导入一次即可看到并控制这些机器。
  静态 `auth.machines` 令牌仍绑定单一分组名（多台机器须上报同一分组名）。共用时每台
  agent 占用一条连接，需按共用机器数调大 relay 的 `limits.max_connections_per_token`。
- `name` 只是分组名（用于展示与组织），不要求在线唯一；同一分组可同时运行多台机器。
  机器唯一标识由 relay 按 agent 上报的 `hostname` + 私网 IP 生成（`主机名（私网IP）`），
  注册表去重、`target` 路由与控制端展示都用它。动态令牌下 `name` 由 agent 在注册时
  上报，relay 校验其非空、不含控制字符、不超过 128 个字符。

### 3. 接入客户端

AdaLocal（AI 工具经 MCP 使用）：

```json
"mcpServers": {
  "ada": {"command": "/Applications/AdaLocal.app/Contents/MacOS/AdaLocal", "args": ["mcp"]}
}
```

relay 为 `scoped`（默认）时，先导入被控端 token：

```bash
/Applications/AdaLocal.app/Contents/MacOS/AdaLocal tokens add "A-..."
/Applications/AdaLocal.app/Contents/MacOS/AdaLocal tokens list
```

`tokens list` 只显示序号，不输出 token 或哈希；增删后需重启 daemon（菜单栏退出重开，
或使用 UI 的「重新加载配置」）才建立带新哈希的连接。

ADA-controller：打开 App，在设置中填入 relay 地址与 client token；relay 上在线的被控机会自动出现在侧栏与新建会话的主机选择中，也可手工添加机器唯一标识（`主机名（私网IP）`；分组下只有一台在线时也可用分组名）。

`scoped` 模式下还须在「设置 → 机器 → 被控端 token」逐个导入要控制的机器令牌：

1. 粘贴被控端的原始 `A-` token（可填标签），点「导入」；
2. 列表只显示标签与序号，token 仅保存在本机 Keychain，relay 只收到 SHA-256；
3. 移除令牌后后台监控立即收窄；**运行中的聊天会话需重启**（或新建会话）才会重新
   生成带新哈希的 helper 配置。

设置页的「导入 AdaLocal 配置」也会迁移 AdaLocal `config.json` 里的 `machineTokens`；
迁移失败会整体回滚配置与已写入的 token，不会留下半导入状态。

### 4. 管理员令牌轮换与邮件找回（可选）

管理员令牌二选一（`relay.example.yaml` 内有带注释的占位符）：

- `auth.admin_token`：写在 yaml 里的静态令牌，不支持轮换（旧行为）；
- `auth.admin_token_file`：独立文件保存令牌（0600）；文件缺失时 relay 自动生成，
  登录页的轮换确认流程会原子更新它，重启后仍是新值。

启用邮件找回需配置 `mail:` 段（整段缺省即未启用；一旦填写任一字段，
`mail.settings_file` 必填，且必须使用 `auth.admin_token_file`）。其余 SMTP 字段
都是**初始值/兜底**：仪表盘保存后以 `settings_file` 为准（逐字段回退，文件缺某
字段时才用这里的值）；`password_file` 可省略。部署也可以只保留 `settings_file`
（其余字段全留空），或保留现有配置作为初始值。

```yaml
auth:
  admin_token_file: /var/lib/ada-relay/admin-token   # 与 admin_token 二选一
mail:
  settings_file: /var/lib/ada-relay/mail-settings.json   # 启用邮件管理的持久化文件（0600 JSON）
  smtp_host: mail.example.com        # 以下均为初始值/兜底，可在仪表盘覆盖
  smtp_port: 465                     # 465 隐式 TLS；587 STARTTLS
  username: relay@example.com
  password_file: /etc/ada-relay/smtp-password   # 可选；0600，权限过宽会拒绝启动
  from: relay@example.com            # 初始发件地址；settings 文件缺失时使用
  to: admin@example.com              # 初始收件地址；轮换确认码只发往已保存的预设地址
```

公网仪表盘登录页的「发送轮换确认码到邮箱」按钮（两步确认）：

- 第一步只发送一次性确认码到预设收件地址，**当前 admin token 与登录会话仍然有效**；
  匿名请求无法直接使现有令牌失效，避免被他人反复轮换造成锁死。
- 第二步在登录窗口输入邮件中的确认码并点击「确认轮换」：确认成功后新 token 只在
  页面显示一次，旧 token 与所有 admin 登录会话立即失效。服务器只落盘新 token，
  不记录确认码或明文 token。
- 确认码 10 分钟内有效、仅可使用一次；每次重新请求都会使上一封邮件的确认码失效。
  落盘失败时确认码不会被消费，可修复磁盘问题后重试。
- 发信失败时旧 token 保持有效，重试是安全的；但失败的那次已计入限流（发信前即
  记账），同样受 5 分钟冷却与每 IP 每小时 3 次配额约束，登录页会显示需要等待的
  秒数；重启 relay 可清零内存计数。
- 限流：全局 5 分钟冷却 + 每 IP 每小时 3 次，超限返回 429（`Retry-After` 秒数；
  计数在内存中，重启清零）。
- 邮件未配置时接口返回 503，按钮提示「邮件未配置」，不影响既有登录。

登录后仪表盘会显示「邮件设置」区域（未启用 `mail:` 或 `settings_file` 缺失时显示
「邮件未配置」并禁用）：可配置 SMTP 主机、端口（465/587）、账号、密码、发件与收件
地址，保存后**立即热替换发信器**，下一次轮换/测试即生效，重启后仍保留。保存会原子
写入 `settings_file`（0600）。**密码只写不读回**：接口只返回是否已设置
（`password_set`），页面不回显明文，密码框留空保存表示保持原密码。配置补全后
「发送测试邮件」按钮可用，会向已保存的 `to` 发送一封固定内容的测试邮件，用于当场
验证 SMTP；收件地址固定为已保存值，调用方不能指定。**注意**：首次在仪表盘保存时，
会把当前生效的密码（包括从 `password_file` 读到的）一并写入 0600 的
`settings_file`；此后文件中的密码优先，`password_file` 仅在文件中没有密码时才回退读取。
**降级注意**：一旦在仪表盘保存过配置，`settings_file` 会被写成 `version: 2`；只接受
version 1 的旧版 relay 启动时会因版本不受支持而拒绝启动。如需回退到旧版，请先删除或
还原该设置文件再启动。
**修改配置需要管理员登录**（admin cookie 或 Bearer token）；
**发件地址必须与 `mail.username` 的 SMTP 账号匹配**，否则可能被发信服务器拒绝，
或被收件方判为伪造。轮换请求本身不能指定地址，只能使用这里保存的预设值。

**安全提示**：确认码是 10 分钟有效的一次性凭据；能读取管理员邮箱并在有效期内提交
确认码的人可以完成轮换。SMTP 密码建议使用专用账号或应用密码；邮箱被入侵的风险仍
等同 admin 被接管。新 token 只在确认成功的页面显示一次，邮件本身不会长期保留可用
凭据。

**找回兜底**：若轮换后邮件丢失，服务器上的 `ada-relay` 用户或 root 可直接读取
`/var/lib/ada-relay/admin-token`，该文件即 `auth.admin_token_file` 的部署路径。

## 被控端令牌（Machine Token）

仪表盘「被控端令牌」区与控制端令牌同布局：用途标签、生成按钮、明文只显示一次、
列表（标签 / 创建 / 最近使用 / 次数 / ID / 删除）。生成的令牌以 `A-` 开头，
填入被控端配置的 `token` 字段；分组名由被控端在注册时填写（`name` / `-name`），
令牌本身不绑定分组名。

- 最多保存 100 个；服务器只在 `auth.machine_tokens_file`（0600、原子写）保存
  SHA-256 摘要与元数据，明文只在生成响应中出现一次；删除令牌后，后续连接立即失败
  （已建立的连接不会被主动断开）。
- 动态令牌不绑定分组名：持有令牌者可在注册时上报任意分组名、hostname 与私网 IP，
  从而显示为任意机器，或用相同唯一标识把真实机器顶下线。只有管理员能生成令牌；
  请只在可信设备上使用，令牌泄露后立即删除并重新生成。
- 动态令牌与静态 `auth.machines` 并存：`A-` 令牌先匹配静态列表（绑定分组名，名字
  不匹配返回 `MACHINE_MISMATCH`），未命中再查动态存储（不绑定分组名）。
- 生成/删除令牌无需重启 relay；修改 `auth.machine_tokens_file` 等配置路径需要重启。
- `auth.app_tokens_file` 与 `auth.machine_tokens_file` 不能指向同一路径，否则
  relay 拒绝启动（两类令牌共用同一存储实现，同文件会让记录互相污染）。

## 破坏性升级：控制端默认只能看到已导入 token 的机器

新 relay 的 `access.machine_visibility` 默认为 `scoped`：控制端与 AdaLocal 必须在
注册时携带被控端 token 的 SHA-256 才能发现/控制机器。旧客户端不发送哈希，升级后
将看不到任何机器（OPEN 返回 `0x0001 UNKNOWN_MACHINE`）。

升级顺序：

1. 先升级 ADA-controller 与 AdaLocal 到支持导入的版本；
2. 在控制端「设置 → 机器 → 被控端 token」导入各机器的 `A-` token；AdaLocal 用
   `tokens add` 写入配置并重启 daemon；
3. 最后升级并重启 relay。

灰度或回滚时可临时设 `access.machine_visibility: all`：relay 忽略导入列表，恢复
旧行为；该开关仅用于过渡，不建议长期开启。共用同一 `A-` 令牌的 agent 每台占用
一条连接，需同步调大 `limits.max_connections_per_token`。

## 破坏性升级：WS 令牌必须带 C-/A- 前缀

从本版本起，`/client` 与 `/agent` 的 WebSocket 令牌必须带角色前缀：控制端 `C-`、
被控端 `A-`。**所有无前缀的 WS 令牌一律失效**；admin 管理令牌保持无前缀，不受影响。

升级前请先完成：

1. `auth.mode: static` 的 `auth.client_token` 改为 `C-` 开头（例如
   `C-$(openssl rand -hex 32)`），并同步更新所有控制端。
2. `auth.machines` 中每个 token 改为 `A-` 开头，并同步更新对应 agent；不再使用的
   项可直接删除。**不改则会因启动校验失败而拒绝启动**（`client_token` 须 `C-`，
   每个 `auth.machines` token 须 `A-`）。
3. `app_token` 模式：旧的无前缀动态控制端令牌升级后将无法认证。请生成新的 `C-`
   令牌并更新控制端，再在仪表盘删除旧条目（旧条目仍留在文件中但不可用）。
4. 确认 `auth.app_tokens_file` 与 `auth.machine_tokens_file` 不是同一路径。

升级后迁移静态被控端令牌：在仪表盘生成 `A-` 令牌，填入 agent 的 `token`，由 agent
填写 `name`；确认新令牌能正常连接后，再从 `auth.machines` 删除对应静态项，全部切换
后可把 `auth.machines` 清空（可为空；动态存储是默认鉴权通道）。令牌生成/删除即时
生效，无需重启。

## 发布包（v0.1.0）

| 平台 | 资产 |
|---|---|
| Windows x64 | `agent-win-5347aa7-amd64.zip` |
| Linux x64 | `agent-linux-5347aa7-amd64.tar.gz` |
| Linux arm64 | `agent-linux-5347aa7-arm64.tar.gz` |
| macOS（universal） | `agent-mac-5347aa7-universal.zip` |

包内配置为 `*.json.example` 占位符：复制为正式配置文件后填入 relay 地址、`A-`
被控端令牌与分组名。**发布包不含任何 token。** 当前 agent 最新版本号为 `V0.9.0.1`。
发布前运行 `scripts/check-release-artifacts.sh`：若 `dist/` 中出现真实配置、非示例
JSON 或真实格式 token，检查会失败并阻止打包上传。

## 项目状态

- relay 已部署生产（`wss://relay.zaowu.team`），公网仪表盘（列表只读 + 令牌管理）与本机管理面在线。
- P0–P5 完成：协议、relay、Win/Linux agent、AdaCore 互操作、agent-mac.app、AdaLocal.app。
- P6 验收：macOS 与 Windows 真机已通过；Linux 独立远端复验待硬件。
- ADA-controller v0.1.0 完成（179 个单测），真实 GUI/relay 往返与公证待人工验收。
- 已知限制：v1 不含 PTY/会话迁移/端到端加密；远程 exec 输出一次性返回（无逐行实时 UI）。
