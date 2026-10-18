# ada Vinci 网络通道平台 —— 设计文档

- 日期：2026-10-16
- 状态：已评审，全部改进点已并入（2026-10-16 第二稿），待用户最终确认
- 审阅人：用户

## 1. 项目目标

本地 macOS 上的 AI 工具（Claude Code、Codex、Hermes）通过公网中转平台，操作与管理远端计算机（Windows / macOS / Linux），远端机器保持**零入站暴露**。

三个组件：

| 组件 | 形态 | 技术栈 |
|---|---|---|
| 中转平台 `ada-relay` | Linux VPS，单二进制 | Go，内嵌 Web 仪表盘 |
| 远端 agent | Windows 单 exe / macOS .app / Linux TUI，均免安装 | Win+Linux：Go；macOS：Swift+SwiftUI（纯原生） |
| 本地客户端 `AdaLocal.app` | 仅 macOS，原生应用 | Swift + SwiftUI + Network.framework（纯原生） |

使用规模：**个人自用**（设备 token 认证，非多租户）。

## 2. 总体架构

```
┌──────────────────┐          ┌───────────────────┐          ┌──────────────────┐
│  本地客户端        │   wss    │    中转平台         │   wss    │   远端 agent      │
│  (macOS 原生应用) │◄────────►│   (公网 VPS)       │◄────────►│  (Win/Mac/Linux) │
│  · MCP stdio 桥   │          │  · 通道桥接（盲转发）│          │  · exec 执行引擎   │
│  · 本地端口监听    │          │  · 机器注册表/状态   │          │  · TCP 拨号器     │
│  · 机器列表/转发管理│          │  · 本地管理 API    │          │  · 状态显示+重连   │
└──────────────────┘          └───────────────────┘          └──────────────────┘
```

### 数据流

1. **远端 agent** 只做出站连接：`wss://relay/agent`，携带设备 token（Authorization header）注册（机器名、主机名、OS、protoVersion），保持心跳。无需任何入站端口 —— 可在 NAT/防火墙后工作。
2. **本地客户端** 出站连接 `wss://relay/client`，携带客户端 token（Authorization header），可查询机器列表与在线状态。
3. **操作远端**：本地客户端在连接上打开命名通道（如 `exec`）→ 中继按目标机器把通道对接到该 agent 的连接 → agent 执行。中继只做**盲转发**（桥接字节流），不解析业务内容。
4. **端口转发**：本地客户端监听 `localhost:3000` → 入站连接映射为 `tcp-forward` 通道 → 中继桥接 → agent 拨号远端目标，双向流转发。

## 3. 帧协议（Go ↔ Swift 双实现的契约）

传输层：WebSocket（RFC 6455）over TLS，二进制消息。一条物理连接上多路复用多条逻辑通道。

### 3.1 帧格式（固定 6 字节头 + payload）

```
┌────────┬────────┬────────────┬─────────┐
│ kind   │ flags  │ channel ID │ payload │
│ 1 byte │ 1 byte │ 4 bytes    │ …       │
└────────┴────────┴────────────┴─────────┘
```

- 不设 sequence 字段：WebSocket over TCP 消息天然有序，且 v1 无会话迁移，序号是死重
- 单帧 payload 上限 32 KiB；更大数据流由发送端自动分帧（接收端按通道重组，对上层透明）

### 3.2 帧类型（kind）

| kind | 值 | 说明 |
|---|---|---|
| `OPEN` | 0x01 | 建立通道，payload 含通道描述 |
| `DATA` | 0x02 | 数据帧（payload ≤ 32 KiB） |
| `CLOSE` | 0x03 | 关闭通道，payload 为 2 字节原因码 |
| `PING` / `PONG` | 0x04 / 0x05 | 应用层心跳（配合 WS 层 ping） |
| `WINDOW` | 0x06 | 流控信用归还 |
| `EVENT` | 0x07 | 控制通道事件（attach/detach） |

`channel ID = 0` 为隐式存在的**控制通道**（注册、事件、机器列表均走它），其余通道由 `OPEN` 建立。

### 3.3 通道类型（OPEN payload 中声明）

| 类型 | 值 | 内容 |
|---|---|---|
| `exec` | 0x01 | MCP JSON-RPC 2.0 消息流 |
| `tcp-forward` | 0x02 | 裸字节流（本地监听 ↔ 远端拨号） |

### 3.4 流控

- 每通道滑动窗口信用额度，初始 256 KiB；发送方消耗，接收方以 `WINDOW` 帧归还
- 信用耗尽必须暂停发送 —— 保证慢接收端对快发送端施加背压，中继无界缓冲

### 3.5 在场事件（attach/detach）

- 本地客户端与某机器建立第一条通道 → 中继向该 agent 的控制通道推送 `EVENT attach`（含客户端标识）
- 该机器最后一条通道关闭 → 推送 `EVENT detach`
- agent 注册成功后，中继回送当前在场状态（重连后状态不丢失）
- 语义定义：「本地已接入」= 至少有一条通道通向该机器

### 3.6 错误码（CLOSE 原因码）

| 码 | 含义 |
|---|---|
| 0x01 | 未知机器（目标未注册或离线） |
| 0x02 | 未授权（token 无效/越权） |
| 0x03 | 通道被拒（类型不支持） |
| 0x04 | 中继过载 |
| 0x05 | 协议错误（帧格式非法） |
| 0x06 | 输出超限（exec 输出超 16 MiB 截断标记） |

### 3.7 心跳与超时

- 方向：agent 与本地客户端每 30 s 发 WS ping；relay 对空闲连接也主动 ping（双向检测）
- 任一方向 90 s 无响应即判定断线
- 通道无空闲超时（端口转发可长期静默）

### 3.8 MCP 工具 schema 与流式输出

exec 通道承载 JSON-RPC 2.0。工具 schema 在 `protocol.md` 中精确定义，Go 与 Swift 实现必须逐字一致。

**exec 流式输出格式**（双实现契约，禁止各自发挥）：

- 每个 stdout/stderr 输出块 = 一条 JSON-RPC notification：方法名 `ada/stdout`、`ada/stderr`，参数为 base64 编码的字节块
- 命令结束后发最终 JSON-RPC response，result 携带 `exitCode`、`truncated`（是否超 16 MiB 截断）、可选 `error` 字段
- notification 与 response 的发送顺序即真实输出顺序

**文件内容编码**：file_read / file_write 的内容一律 base64（JSON 二进制安全）；file_read 支持 `offset`/`limit` 分页，大文件分多次读，避免撞输出上限。

### 3.9 协议版本协商

- 注册消息携带 `protoVersion`（整数，从 1 起）
- relay 不兼容时拒绝注册，返回明确错误与自身支持的版本范围
- protocol.md 的每次不兼容变更必须递增版本号

### 3.10 channel ID 分配

- 发起方在**本侧连接**上分配 channel ID（uint31 单调递增，不复用）
- relay 桥接时在对侧连接重新分配 ID，双向维护映射表
- relay 主动发起的通道同样遵守该规则

## 4. 组件设计

### 4.1 中继 `ada-relay`（Go，Linux amd64/arm64）

- **部署**：单二进制 + 一个 YAML 配置文件；TLS 支持 Let's Encrypt 自动签发或指定证书文件；监听 443 或自定义端口
- **配置**：监听地址、TLS、客户端 token、设备 token 表（机器名 → token）、admin token
- **机器注册表**：内存实现；机器名 → agent 连接、心跳时间、流量计数、attached 客户端数
- **桥接**：命名通道路由 + 流控透传；单连接通道数上限 256，全局连接上限可配置
- **管理 API**（仅监听 `127.0.0.1`，admin token）：
  - `GET /api/machines` 机器状态列表
  - `GET /api/clients` 客户端连接列表
  - `POST /api/machines/{name}/kick` 踢下线
  - `GET /api/events` SSE 实时事件流
- **Web 仪表盘**：`go:embed` 内嵌静态页，原生 JS（无前端框架、无构建链），SSE 实时刷新；内容：远端 agent 列表（机器名、OS、IP、连接时长、心跳、流量）+ 本地客户端列表（连接时长、流量）；admin token 登录（cookie 会话）；默认仅 127.0.0.1，配置可开放公网；远程查看推荐 SSH 隧道（如 `ssh -L 8080:127.0.0.1:8080 vps`）

### 4.2 远端 agent（三平台，均免安装）

共同行为：

- 出站 wss 连接 + 注册（机器名默认主机名，可 `-name` 覆盖）
- 指数退避重连（1 s 起步，上限 60 s，带抖动）；重连后重新注册，历史通道全部作废（v1 不做会话迁移）
- 订阅 attach/detach 事件
- **UI 必须显示两个状态**：① 中转平台连接（连接中/已连接/重连中）② 本地接入（已接入/未接入）

平台形态：

| 平台 | 形态 | 细节 |
|---|---|---|
| Windows | 单一 exe，双击即用 | Go + 直接调 Win32 API 的原生小窗口（两状态 + 滚动日志），关闭窗口即退出 |
| macOS | `AdaAgent.app`，双击即用 | Swift + SwiftUI + Network.framework，**最低 macOS 14 Sonoma**，菜单栏常驻（MenuBarExtra），面板显示两状态 + 机器名 + 流量 + 日志；ad-hoc 签名，不做公证（Gatekeeper 首次右键打开）；禁用 App Nap（`ProcessInfo.beginActivity`），保证心跳与重连不被系统节流 |
| Linux | 单二进制 TUI | Go + Bubble Tea，顶部状态栏 + 滚动日志，`q` 退出；SSH 断开后需 tmux/nohup 维持运行（使用文档说明） |

执行引擎（MCP 工具集，schema 见 protocol.md）：

| 工具 | 说明 |
|---|---|
| `exec` | 执行命令：command+args、cwd、env、timeout；流式 stdout/stderr（按 3.8 格式）、退出码；输出上限 16 MiB，超限截断并标记；Windows 走 cmd.exe 且输出按系统代码页转 UTF-8（解决中文 GBK 乱码），Unix 走 /bin/sh -c |
| `file_read` / `file_write` | 文件读写，内容 base64；read 支持 offset/limit 分页 |
| `file_edit` | 定点替换（old_string → new_string） |
| `file_list` / `file_stat` / `file_delete` | 目录遍历、元信息、删除 |
| `process_list` / `process_kill` | 进程管理 |
| `system_info` | OS、架构、主机名、负载、运行时长 |

- 默认**不限根目录**（完整机器操作权限），文档明示
- TCP 拨号器：端口转发目标默认 localhost，可指定其他目标

### 4.3 本地客户端 `AdaLocal.app`（Swift，仅 macOS，最低 macOS 14）

```
AdaLocal.app（SwiftUI 菜单栏应用）
├─ 常驻：持有到中继的 wss 连接（URLSessionWebSocketTask / Network.framework）
├─ UI：中继连接状态、机器列表（在线/离线/通道数）、端口转发管理、日志
├─ 端口转发：NWListener 监听 localhost → tcp-forward 通道 → 远端 agent 拨号
└─ unix socket 控制接口（供 mcp 模式与 CLI 使用）
```

- **一个二进制两种模式**：Finder 双击 = 菜单栏应用；被 AI 工具以 `mcp` 子命令 spawn = 无界面 stdio 进程，经 unix socket 连到运行中的应用再进隧道。AI 工具关闭不影响端口转发
- **mcp 模式启动时序**：应用未运行时 shim 自动 `open -a` 拉起，随后轮询等待 unix socket 出现（超时 10 s，报明确错误）；daemon 支持多个 AI 工具同时连接（多 socket 客户端并发，按机器名路由 JSON-RPC）
- **端口转发只绑回环**：NWListener 固定绑定 127.0.0.1，绝不暴露到局域网
- 禁用 App Nap，长连接与心跳不被节流
- **AI 工具接入配置**（Claude Code / Codex / Hermes 格式相同）：
  `mcpServers.ada = { command: "/Applications/AdaLocal.app/Contents/MacOS/AdaLocal", args: ["mcp"] }`
- **按需挂接**：MCP 工具调用携带机器名参数，首条通道 attach、末条通道关闭 detach
- **CLI**：`AdaLocal machines`、`AdaLocal forward add 3000 web-server:3000`、`forward remove/list`、`status`（经 socket 控制运行中的应用；应用未运行时自动 `open -a` 拉起）
- **配置持久化**：`~/Library/Application Support/AdaLocal/config.json`（JSON，Swift 零依赖解析）
- 签名：ad-hoc，不公证

### 4.4 共享 Swift 包 `AdaCore`

远端 mac agent 与本地客户端共享的本地 Swift 包：

| 模块 | 内容 | 使用者 |
|---|---|---|
| 帧协议 + 通道多路复用 | protocol.md 的 Swift 实现 | 两端 |
| wss 传输 + 心跳重连 | 连接管理 | 两端 |
| agent 角色 | exec 引擎、文件操作、TCP 拨号、事件订阅 | AdaAgent |
| client 角色 | MCP stdio 桥、端口转发监听、按需通道 | AdaLocal |

### 4.5 安全模型

- **传输**：TLS 全程（Let's Encrypt 或自备证书）
- **设备 token**：每台远端机器一个高熵 token，agent 启动参数携带，连接时经 Authorization header 传输（不进 URL 查询串，避免落入访问日志）
- **客户端 token**：本地访问用，独立于设备 token（本地 token 泄露 = 可操作全部远端机器，仅存本机、不入仓库）
- **admin token**：中继管理 API 与仪表盘登录用
- **信任模型**：中继是用户自己的服务器，可见明文；不做端到端加密（文档明示）
- 每设备独立 token 为将来吊销单台设备留出空间

## 5. 测试策略

- **Go 单元测试**：帧 codec roundtrip + fuzz、流控窗口逻辑、exec 引擎（含 GBK→UTF-8 转换样本）、配置解析
- **Go 集成测试**：进程内真 relay（httptest + 自签证书）+ 真 agent + 真 client，端到端 exec、文件读写、端口转发（远端侧起 HTTP server 验证流量）
- **Swift 单元测试**：AdaCore XCTest（帧 codec、通道状态机）
- **互操作测试**：CI macOS runner 上构建 Swift agent，连 Go relay 跑真互操作 e2e（exec、文件、转发）—— 双协议实现一致性的最终保障
- **构建矩阵**：Go 三平台交叉编译（relay + Win/Linux agent）；Xcode build（两个 app）
- **手动验收**：真 VPS 跑 relay + 三台真远端（Windows/macOS/Linux）断网重连、状态显示验证

## 6. v1 范围

**包含**：exec + 文件 MCP、端口转发（静态配置 + CLI/UI 动态管理）、机器列表与在场状态、Web 仪表盘、自动重连、三平台免安装 agent、服务日志

**明确不做（YAGNI）**：

| 不做 | 原因 |
|---|---|
| 多租户/账号系统 | 个人自用，token 模型已够 |
| PTY 交互终端 | AI 工具用流式 exec 足够 |
| 会话迁移（重连续传） | 复杂度高，个人场景价值低 |
| UDP 转发、级联中继 | 无场景 |
| 端到端加密 | 中继是自己的服务器；文档明示明文可见 |
| 自动更新 | 手动替换二进制即可 |
| 公证/开发者签名 | 个人分发，ad-hoc 足够 |

## 7. 完成标准（v1 done）

1. 本地 Mac 的 Claude Code / Codex / Hermes 通过 MCP 在远端执行命令、读写编辑文件、查看系统信息
2. `AdaLocal forward add 3000 web-server:3000` 后，浏览器打开 `localhost:3000` 直达远端服务
3. 三 OS 远端 agent 断网/重启后自动重连；三端 UI 实时显示「中转连接」与「本地接入」两个状态
4. 中继单二进制部署到 Linux VPS，Web 仪表盘展示两端连接状况

## 8. 仓库结构

仓库根目录为 `ada-vinci`（无空格，规避 Xcode/SwiftPM/脚本路径坑；产品名仍是 ada Vinci）。
五个软件工程分列，远端按操作系统分三个子目录：

```
ada-vinci/
  go.mod                      # Go 单模块：relay + agent/windows + agent/linux
  internal/                   # Go 共享库（三个 Go 组件共用）
    proto/                    # 帧编解码 + 通道多路复用（P0）
    transport/                # wss 连接、心跳、重连退避
    execengine/               # 命令执行 + 文件操作（agent 共享）
  relay/                      # ① 中转平台（Go 单二进制；web/ 仪表盘 go:embed）
  agent/                      # 远端（三 OS 子目录）
    windows/                  # ② Go + Win32 原生窗口（单 exe）
    macos/                    # ③ Xcode 工程：AdaAgent.app（Swift+SwiftUI）
    linux/                    # ④ Go + Bubble Tea TUI
  local/                      # ⑤ 本地客户端：AdaLocal.app（Xcode，Swift+SwiftUI）
  AdaCore/                    # Swift 共享包（agent/macos 与 local 以相对路径引用）
  ada-vinci.xcworkspace       # 聚合 agent/macos 与 local 两个工程 + AdaCore
  protocol.md                 # 协议规范 —— Go ↔ Swift 双实现契约
  docs/superpowers/           # spec 与实现计划
```

## 9. 实现阶段建议

| 阶段 | 内容 |
|---|---|
| P0 | `protocol.md` 冻结（帧格式、MCP schema、流式输出格式、错误码、版本协商、channel ID 规则）+ Go 帧协议库 + 单元测试/fuzz |
| P1 | 中继 `ada-relay`：注册表、桥接、流控、管理 API、SSE、Web 仪表盘 |
| P2 | Windows / Linux agent（Go）：核心 + 原生窗口 / TUI |
| P3 | ✓ `AdaCore`（Swift）+ 互操作测试（Go relay ↔ Swift 核心）（2026-10-18 完成） |
| P4 | `AdaAgent.app`（macOS 远端 agent） ✓（2026-10-18 完成） |
| P5 | `AdaLocal.app`（macOS 本地客户端 + MCP 桥 + 端口转发） ✓（2026-10-18 完成） |
| P6 | 真机手动验收（VPS + 三 OS 远端） |

## 10. 命名

- Go 二进制：`ada-relay`（中继）、`ada-agent`（Windows/Linux agent）
- Swift 应用：`AdaAgent.app`（macOS 远端 agent）、`AdaLocal.app`（本地客户端）
- Swift 包：`AdaCore`
