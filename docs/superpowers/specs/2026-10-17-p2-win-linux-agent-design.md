# ada Vinci P2 —— Windows/Linux Agent 设计文档

- 日期：2026-10-17
- 状态：设计已逐节评审确认（第 1–5 节），待用户终审
- 前置：P0（协议契约冻结 + internal/proto）、P1（relay）均已合并 main
- 协议改动：**零**——P2 不动 `protocol.md`，不新增帧类型/payload 字段

## 1. 目标与范围

实现远端 agent 的 Windows 与 Linux 两个平台变体：

- **Windows**：单 exe（手写 Win32 窗口，无 cgo），免安装
- **Linux**：Go + Bubble Tea TUI，免安装

两平台共享同一个核心（配置/拨号/注册/重连/路由），对外提供 10 个 MCP 工具（exec + 文件 + 进程 + 系统信息）与 tcp-forward 拨号能力，UI 显示「中转连接」「本地接入」两状态。

不在范围内（v1 非目标）：托盘图标、守护进程化、通道迁移、PTY、路径沙箱、e2e 加密、append/分段文件写。macOS agent（AdaAgent）是 P4，不在本 spec 内。

## 2. 架构与包结构（方案 A：分层共享核心）

```
agent/windows (main+Win32窗口)   agent/linux (main+Bubble Tea TUI)
              \                 /
               internal/agent       配置加载·拨号/注册/心跳/退避重连·通道路由·状态与日志
             /                   \
   exec 通道                      tcp-forward 通道
   internal/execengine            TCP 拨号 + 双向泵
   MCP JSON-RPC 2.0 + 10 工具
```

- **`internal/execengine`**：`Serve(ctx, rw, opts)` 每条 exec 通道一个实例，生命周期 = 通道生命周期；NDJSON JSON-RPC 2.0，请求串行处理；10 个工具全部在此；平台差异用 build tag 拆文件；仅依赖 `io.ReadWriter`，测试用 `net.Pipe`。
- **`internal/agent`**：共享核心——Config、重连循环、通道路由、Status 快照、非阻塞日志队列；配置加载（JSON 同目录默认 + flag 覆盖）；`Run(ctx)`，ctx 取消即优雅退出。
- agent 是 `proto.RoleAcceptor`：不分配通道 ID，只实现 Handler 接收 relay 发来的 OPEN。
- 平台目录（agent/windows、agent/linux）只含 main、UI、退出处理。

新增第三方依赖：`gopsutil/v4`（进程/系统信息，纯 Go 无 cgo）、`charmbracelet/bubbletea`（仅 Linux TUI）、`golang.org/x/text`（Windows GBK 转码）。

## 3. 连接生命周期与路由（internal/agent）

### 3.1 配置

- `ada-agent.json` 与 exe 同目录：`relayURL` / `token` / `name`；命令行 `-config/-relay/-token/-name` 覆盖；缺配置时 UI 显示明确错误（见 §5.4），不发起连接。
- `relayURL` 是 base URL，代码自动拼 `/agent` 路径；生产环境 wss，ws 仅联调。
- token 永不写日志（含错误路径）；`name` 缺省取主机名。

### 3.2 连接与注册

- Dial 携带 `Authorization: Bearer <token>` → 发 register（role=agent, protoVersion, machineName, hostname, os, arch, agentVersion）→ 10s 内等 registered，超时断开重试。
- 注册成功后 Keepalive：30s ping / 60s timeout（最坏 90s 判定掉线）。

### 3.3 重连与退出

- 指数退避：1s 起步、上限 60s、±20% 抖动；注册成功即重置为 1s。
- **致命错误不重试**：HTTP 401/403（token 错）、VERSION_MISMATCH。现状 `coder/websocket` 的 Dial 错误不含 HTTP 状态码——给 `transport.Dial` 加包装 RoundTripper 捕获握手响应码，返回 typed error；网络错误照常退避。（这是对 P1 transport 的定点增强，不改变其既有行为。）
- ctx 取消 → 关闭会话 → 状态「已停止」→ 退出；v1 不做通道迁移。

### 3.4 两状态模型

- **中转连接**：连接中 / 已连接 / 重连中（含倒计时）/ 已停止。
- **本地接入**：registered.attached 初始化 + attach/detach 事件维护客户端集合，>0 即「已接入」（显示台数）。
- 状态变化写日志。

### 3.5 通道路由

- `ParseOpenPayload` 分流：`exec` → execengine；`tcp-forward` → TCP 拨号 + 双向泵。
- 未知通道类型 / payload 解析失败 → CLOSE(0x0003)（Session 自动处理）。
- 拨号失败 → CloseReason 0x0003；`dialAddr` 缺省直接拒绝（「同侧端口」语义只能由客户端填）。
- 拨号泵收尾顺序（CLOSE 是半关闭）：
  - 通道→TCP 方向读到 EOF → 对 TCP `CloseWrite`；
  - TCP→通道方向读到 EOF → Close 通道；
  - 两个方向都结束才关底层 TCP 连接。

## 4. execengine（internal/execengine）

### 4.1 MCP 承载

- 每条 exec 通道一个 MCP server 实例，`Serve(ctx, rw, opts)`。
- initialize 按标准握手，protocolVersion `2025-06-18`，serverInfo `{name:"ada-agent", version:…}`；capabilities 只声明 tools。
- 请求串行处理（一通道内一次一个 in-flight 请求）；支持 `ping`、`notifications/initialized`、`notifications/cancelled`（取消 exec 走与超时相同的杀树路径）。
- 2025-06-18 已移除 JSON-RPC batching，天然贴合 NDJSON。
- 通知（ada/stdout 等）是 JSON-RPC notification（无 id），不受串行约束，可在 exec 请求挂起期间持续推送。

### 4.2 工具实现（10 个，签名照抄 protocol.md §10.1）

| 工具 | 平台/实现要点 |
|---|---|
| exec | 见 §4.3 |
| file_read | offset/limit 分页，base64；`eof` = 读到短读 |
| file_write | mode 仅 Unix 生效，Windows 忽略沿用默认 |
| file_edit | oldText 全文唯一匹配（`strings.Count==1`），否则 JSON-RPC 错误 |
| file_list | 单层非递归，按 name 排序，符号链接不跟随 |
| file_stat | mode 字符串：Unix `os.FileMode.String()`；Windows 简化为 `dir`/`file`/`ro` |
| file_delete | 非递归；目录非空 → 错误；v1 不加 recursive 参数 |
| process_list / process_kill | gopsutil/v4；cpu = 瞬时百分比，memBytes = RSS；kill 单个 PID（非树） |
| system_info | loadAvg 仅 Unix（Windows 为 null），uptimeSec 走 gopsutil |

- 路径规则：Windows 同时接受 `/` 与 `\`（Go 原生支持）。
- **不做路径沙箱**：产品前提是个人自用 + token 认证，exec 本身可做任何事，文件工具加沙箱无安全增益。

### 4.3 exec 流水线

- 拼装：`command` + 按平台规则转义拼接的 `args` → Windows `cmd /d /s /c "<line>"`，Unix `/bin/sh -c "<line>"`；支持管道/重定向/内建命令。
- **env 语义**：子进程 env = agent 进程 env + 参数覆盖同名键（叠加，不清空——PATH/TEMP 等健在）。
- **cwd 语义**：相对路径按 agent 进程工作目录解析；目录不存在 → JSON-RPC 错误（标准 -32602 参数错误）。
- **流式**：stdout/stderr 各一个读 goroutine，读到即发 `ada/stdout`/`ada/stderr` 通知；块大小 16 KiB 原始字节（base64 后 ≈21.8 KiB 单行 NDJSON）。
- **跨流顺序**：各流内部严格有序；跨流按到达序（管道本就不保留终端级交错）。
- **超时（timeoutMs）**：到期杀整棵进程树 + 返回 JSON-RPC 错误 `-32001`（message 含超时毫秒数）；已流出的通知不丢失，AI 能区分「超时被杀」与「自己崩了」。
- **截断（16 MiB）**：stdout+stderr **合并**预算 16 MiB；到限后停发通知但继续排空管道（防进程阻塞），进程跑完仍返回真实 exitCode + `truncated=true`，通道 CLOSE(0x0000)。CLOSE 原因码 0x0006 在 v1 保留未用。
- **杀树**：Unix `setpgid(0,0)` + `kill(-pgid, SIGKILL)`；Windows **Job Object**（assign-before-resume + kill-on-close，无竞态覆盖全部后代）。
- **exitCode**：Unix 正常退出 0–255；信号致死报 `-signum`（如 -9）；Windows 报原始码。
- **Windows 编码**：输出 GBK→UTF-8 流式转码（golang.org/x/text），无效字节替换 U+FFFD；Unix 原样透传。

### 4.4 错误码

标准 JSON-RPC（-32700/-32600/-32601/-32602）+ 自定义：

| 码 | 含义 |
|---|---|
| -32001 | exec 超时（进程已被杀） |
| -32002 | file_edit oldText 非唯一匹配 |
| -32003 | 目标不存在（文件/进程） |

message 一律人类可读，直接供 AI 消费。

### 4.5 NDJSON 行上限

- bufio.Scanner 上限 **64 MiB/行**；超限返回 JSON-RPC 错误后关闭。
- file_write 单次原始数据实际可用 ~48 MiB（base64 膨胀 4/3）；更大文件由 P3 AdaLocal 拆多次写；v1 不加 append/分段写参数。

## 5. 平台 UI

### 5.1 共享 UI 契约（internal/agent 提供）

- `Status` 快照：`RelayState`（连接中/已连接/重连中/已停止）+ `RetryIn` 倒计时 + `AttachedCount`。
- 日志走非阻塞队列：UI 消费慢则丢最旧，永不反压 agent 核心。
- 两个平台 UI 只做「拉快照 + 排空日志队列」的消费者，不含业务逻辑。

### 5.2 Windows（手写 Win32，golang.org/x/sys/windows 调 user32/gdi32）

- **线程模型**：main goroutine 创建窗口 + 消息循环（Win32 硬约束：消息循环必须在创建窗口的线程）；agent 核心在后台 goroutine；`SetTimer(250ms)` 周期 tick 排空快照与日志队列刷新 UI。
- **窗口**：标题 `ada agent — <machineName>`；两行静态文本（中转连接/本地接入）；只读多行 EDIT（ES_READONLY|ES_AUTOVSCROLL|WS_VSCROLL）做日志窗，追加后滚到底。
- 关窗 = 退出（cancel ctx → 优雅关停）；v1 无托盘。
- 启动即 `SetProcessDpiAwarenessContext(SYSTEM_AWARE)`；构建加 `-ldflags -H=windowsgui` 隐藏控制台。
- **日志落盘**：`ada-agent.log`（exe 同目录，追加写）——无控制台 GUI 的唯一事后取证通道。

### 5.3 Linux（Bubble Tea TUI）

- 布局与 Windows 同构：两行状态 + 日志尾窗（环形缓冲上限 1000 行）。
- 事件泵：goroutine 把 agent 状态/日志 channel 转 `p.Send(msg)`；500ms tick 刷新 `RetryIn` 倒计时。
- 退出：`q` 或 Ctrl+C → cancel ctx → 优雅关停 → 程序退出。
- SSH 掉线即进程消亡：文档注明持久运行用 tmux / `systemd --user`；agent 本身不守护化。

### 5.4 配置缺失的呈现

状态区直接显示错误文本（如「未找到 ada-agent.json，请在 exe 同目录创建」），日志窗同步记录；不发起连接。

## 6. 测试与验收

### 6.1 单元测试

| 包 | 关键用例 |
|---|---|
| internal/agent | 配置三态（缺省/覆盖/缺失报错文案）；退避序列 1→2→4→…→60（注入 jitter=0 断言）、注册成功重置、401/VERSION_MISMATCH 不重试且终态正确、ctx 取消退出；路由分流、未知类型→CLOSE(0x0003)、dialAddr 缺省拒绝；状态机四态 + attach/detach 计数 |
| internal/execengine | NDJSON 解析（坏行、半行跨帧）；initialize + tools/list 十工具齐；exec 流式到达序、exitCode 映射（含 -9）、超时杀树、截断（opts 注入小限额）、GBK→UTF-8；file_edit 唯一性；分页 eof |
| 平台注入 | 系统信息/进程接口注入假采集器；真实现按 build tag 在真机验证 |

- 开发机 macOS 直接跑 Unix 侧用例（`/bin/sh -c`、setpgid）；Linux 语义同 POSIX，差异极小，真机验收兜底。

### 6.2 集成测试（relay 回环）

- 进程内起真 relay 核心（复用 P1 装配），agent 走 `ws://127.0.0.1`：注册→心跳→attach→开 exec 通道→跑真命令（echo/管道）→文件工具往返→kick→通道全关→本地接入归零。
- P2 零协议改动，无需新增跨语言 fuzz；P0 编解码 fuzz 原样有效。

### 6.3 真机验收清单（两台真机均有）

**Windows ①-⑨**：
① 交叉构建（GOOS=windows + `-H=windowsgui`）连同 `ada-agent.json` 拷上真机
② 启动出窗、两状态显示、无控制台黑框
③ 连上 relay、仪表盘可见该机器
④ exec：中文输出（GBK→UTF-8 正确）、管道、重定向
⑤ 文件工具往返
⑥ 断网 → 重连中+倒计时 → 恢复后自动回归
⑦ 错 token → 不重试、UI 明确报错
⑧ 超时杀树：跑一条会 spawn 子进程的命令，tasklist 验证无残留
⑨ 关窗退出干净
另在真机跑一次 `go test ./...`（覆盖 job object / GBK 的 build tag 用例）。

**Linux ①-⑥**：
① 构建 + 配置、tmux 内启动
② TUI 状态、注册成功
③ exec / 文件 / 进程工具
④ 断网重连、q/Ctrl+C 退出
⑤ SSH 掉线后 tmux attach 恢复
⑥ 仪表盘 kick → 通道关闭 → 本地接入归零

### 6.4 完成标准

- darwin：`go test -race ./...` + vet + gofmt 全绿
- Windows 真机：go test 全绿 + 验收 ①-⑨ 全过
- Linux 真机：验收 ①-⑥ 全过
- 全程 TDD（红-绿-重构）

## 7. 关联决策记录（brainstorming 已确认）

1. 配置来源：exe 同目录 JSON + 命令行覆盖；缺配置 UI 明确报错。
2. 系统信息/进程：gopsutil/v4（纯 Go）；测试注入假采集器。
3. exec 语义：统一 shell 语义（command 字符串 + args 平台转义拼接）；Windows `cmd /d /s /c`、Unix `/bin/sh -c`。
4. Windows UI：手写 Win32（x/sys/windows），无 cgo。
5. 验收：Windows 与 Linux 两台真机均有。
6. 包结构：方案 A 分层共享核心。
7. exec 超时：杀树 + JSON-RPC 错误 -32001。
8. 16 MiB 截断：继续跑完 + truncated 标记；0x0006 保留不用。
9. 跨流顺序：各流内有序，跨流按到达。
10. env：叠加在父进程环境上。
11. NDJSON 行上限 64 MiB；file_write 单次 ~48 MiB 上限由 P3 拆块。

## 8. 对既有代码的定点改动

- `internal/transport`：`Dial` 增加可选包装 RoundTripper，握手非 101 响应返回带状态码的 typed error（供 agent 区分 401/403 与网络错误）。不改变 relay 侧既有调用行为。
