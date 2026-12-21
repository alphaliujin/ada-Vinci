# ada Vinci 线上协议规范 v1

状态：冻结（frozen）。Go 与 Swift 双实现的唯一契约；任何分歧以本文为准。
不兼容变更必须递增 `protoVersion` 并修订本文。

## 1. 概述

三个角色：

- **agent**：远端机器上的 agent（Win/macOS/Linux），出站连接中继
- **relay**：公网中转平台
- **client**：本地客户端（macOS），出站连接中继

一条 WebSocket 连接 = 一个 `Session`；一个 Session 上多路复用多条 `Channel`。
relay 对通道做桥接（盲转发字节），仅解析 OPEN 的路由字段与控制事件。

## 2. 传输与连接

- 传输：WebSocket（RFC 6455）over TLS。**一条 WebSocket 消息 = 一帧**（二进制消息）
- 端点：agent 连 `wss://<relay>/agent`；client 连 `wss://<relay>/client`
- 认证：HTTP 头 `Authorization: Bearer <token>`（设备 token / 客户端 token）。token 不得出现在 URL 查询串
- 升级失败：401（token 无效）；403（token 正确但角色不符）

## 3. 帧格式

```
┌────────┬────────┬────────────┬─────────┐
│ kind   │ flags  │ channel ID │ payload │
│ 1 byte │ 1 byte │ 4 bytes    │ …       │
└────────┴────────┴────────────┴─────────┘
```

- 多字节整数一律大端（big-endian）
- `flags`：保留。发送方必须置 0x00；接收方必须忽略其值
- `channel ID`：0 = 控制通道；其余见 §6
- payload 上限 **32768 字节**（32 KiB）；更大的流由发送方分帧、接收方按通道重组，对上层透明
- 帧总长 < 6 字节、payload 超限、kind 未知 → 协议错误，立即断开连接

### 3.1 帧类型

| kind | 名 | payload | 语义 |
|---|---|---|---|
| 0x01 | OPEN | JSON 对象（见 §6.2） | 发起方建立通道 |
| 0x02 | DATA | ≤ 32 KiB 任意字节 | 通道数据 |
| 0x03 | CLOSE | 2 字节原因码（§9） | 半关闭：本端不再发送；对端读尽缓冲后结束 |
| 0x04 | PING | 任意（建议 8 字节随机数） | 心跳请求；仅允许在 channel 0 |
| 0x05 | PONG | 回显 PING 的 payload | 心跳应答；接收方必须把任意 PONG 视为存活信号 |
| 0x06 | WINDOW | 4 字节字节数 | 归还流控信用（§7） |
| 0x07 | EVENT | UTF-8 JSON 对象 | 控制事件；仅允许在 channel 0 |

## 4. 心跳

- 应用层：任一端每 30 s 发 PING（channel 0），对端必须立即回 PONG
- 90 s 内未收到对方任何 PONG/PING → 判定断线，关闭连接
- WS 协议层 ping/pong 可以并行使用，但不作为判定依据（部分库自动应答）

## 5. 注册握手（channel 0 上的 EVENT）

连接建立后，发起方（agent/client）**必须首先**发送 `register` 事件：

```json
{"type":"register","protoVersion":1,"role":"agent",
 "machineName":"web-server","hostname":"web-01","os":"linux","arch":"amd64",
 "agentVersion":"0.1.0"}
```

- `role`：`"agent"` 或 `"client"`（client 的其余字段可省略）
- `machineName`：分组名（默认主机名；`-name` 覆盖；静态 token 时须与 token 绑定名一致）。
  分组名不要求在线唯一，仅用于展示与组织
- `privateIP`：可选，agent/client 均可上报；本机私网 IPv4，relay 用于生成展示标识，不参与鉴权与路由
- `clientType`：client 可选，`"controller"` 或 `"helper"`；仅用于仪表盘区分控制端与会话助手，
  不参与鉴权、路由或状态判断（旧客户端可省略）
- `machineTokenHashes`：client 可选；已导入的被控端 token SHA-256（64 位小写 hex，最多
  256 项）。relay 据此过滤发现结果并在 OPEN 时校验目标机器；缺失等价于空集，agent 上报时
  忽略。非法格式或超限回 `{"type":"error","code":"INVALID_MACHINE_TOKEN_HASHES"}` 并断开
- relay 为每条 client 连接生成展示标识 `<主机名>（<私网IP>）`（私网 IP 未上报时省略括号段），并发重名时追加 `-2`、`-3`…
- relay 为每台 agent 生成展示标识 `<主机名>（<私网IP>）`（私网 IP 未上报时省略括号段）。
  该标识同时是机器唯一键与路由标识：注册表按它去重，同一标识重连时顶替旧连接（仅限同一 token）；
  不同机器即使分组名相同也可同时在线。`target` 使用该标识（见 §6.2）
- relay 成功 → 回 `{"type":"registered","protoVersion":1,"machineName":"web-server","attached":false}`
  （agent 重连后由 `attached` 恢复在场状态，§8）
- 版本不兼容 → 回 `{"type":"error","code":"VERSION_MISMATCH","supported":[1]}` 并断开
- 机器标识已被其他 token 的连接占用 → 回 `{"type":"error","code":"MACHINE_CONFLICT"}` 并断开，
  原连接保持在线
- 注册前收到其他帧 → 协议错误断开

## 6. 通道生命周期

### 6.1 ID 分配

- `channel ID` 由**发起 OPEN 的一端**在其所在连接上分配：uint32，从 1 单调递增至 2^31-1，不复用、不回绕
- 连接角色：client 连接上只有 client 发起 OPEN；agent 连接上只有 relay 发起 OPEN（桥接转发）
- 可见性：client 只能对注册时 `machineTokenHashes` 命中的机器发起 OPEN；未命中与目标离线
  同样返回 `0x0001 UNKNOWN_MACHINE`，不暴露机器是否存在
- relay 桥接时在目标 agent 连接上重新分配 ID，双向维护映射表
- 重复 ID 的 OPEN → 协议错误断开

### 6.2 OPEN payload（JSON）

client → relay 方向（relay 消费 `target` 后转发其余字段给 agent）：

```json
{"type":"exec","target":"web-server"}
{"type":"tcp-forward","target":"web-server","dialAddr":"127.0.0.1:3000"}
```

- `type`：`"exec"` | `"tcp-forward"`
- `target`：目标机器唯一标识（`主机名（私网IP）`，见 §5；仅 client→relay 方向存在；relay 必须剥离后转发。兼容：旧客户端也可用无歧义的分组名）
- `dialAddr`：tcp-forward 类型时 agent 要拨号的 `host:port`（默认 `127.0.0.1:<同侧端口>`）

### 6.3 通道上的帧规则

- DATA/WINDOW/CLOSE 携带该连接上分配的 channel ID
- 引用不存在通道的 DATA/WINDOW/CLOSE：**静默忽略**（容忍 CLOSE 与迟到数据的竞态）
- channel 0 上的 CLOSE/WINDOW 同样静默忽略（channel 0 是隐式控制通道，不可 OPEN/CLOSE）
- channel 0 上的 DATA、非 0 通道上的 EVENT/PING → 协议错误断开
- 接受方拒绝通道：回 CLOSE(0x0003)

## 7. 流控

- 每通道、每方向独立滑动窗口，初始信用 **262144 字节**（256 KiB），OPEN 后立即可用（无需先行 WINDOW）
- 发送方：每个 DATA payload 字节消耗 1 信用；信用为 0 必须暂停发送
- 接收方：应用层每消费 N 字节，回一条 `WINDOW(N)`（channel ID 同通道）归还信用
- 接收方超收（未归还预算外的 DATA 到达）→ 协议错误断开
- WINDOW 归还可合并（一次归还多次读取之和），但不得延迟到信用可能耗尽对端仍不归还

## 8. 在场事件（attach/detach）

relay → agent，channel 0 EVENT：

```json
{"type":"attach","client":"alpha-macbook.local（192.168.1.23）","channels":1}
{"type":"detach","client":"alpha-macbook.local（192.168.1.23）"}
```

- `client`：relay 生成的客户端展示标识（格式见 §5）
- 该机器**第一条**桥接通道建立 → attach；**最后一条**桥接通道关闭 → detach
- `attached`/`attach`/`detach` 三者共同定义 agent UI 的「本地已接入」状态

## 9. CLOSE 原因码

| 码 | 名 | 含义 |
|---|---|---|
| 0x0000 | NORMAL | 正常关闭（EOF） |
| 0x0001 | UNKNOWN_MACHINE | 目标未注册或离线 |
| 0x0002 | UNAUTHORIZED | token 无效或越权 |
| 0x0003 | REJECTED | 通道被拒（类型不支持/接受方拒绝） |
| 0x0004 | OVERLOADED | 中继过载 |
| 0x0005 | PROTOCOL | 协议错误 |
| 0x0006 | OUTPUT_LIMIT | exec 输出超 16 MiB 截断标记 |

接收方对非 0x0000 的 CLOSE 应把异常原因呈现给上层（读取端以错误而非纯 EOF 结束）。

越权 OPEN 由 relay 以 `UNKNOWN_MACHINE` 隐藏，不复用 `UNAUTHORIZED`，避免泄露机器是否存在。

## 10. exec 通道：MCP 承载

- exec 通道字节流 = **NDJSON**（每行一条 JSON-RPC 2.0 消息，UTF-8，`\n` 分隔）
- agent 侧：每条 exec 通道挂一个 MCP server（协议版本 2025-06-18），initialize 握手按 MCP 标准执行
- client 侧（AdaLocal）：对 AI 工具是 MCP server；对每台机器的 exec 通道是 MCP client，按 `machine` 参数路由

### 10.1 工具（agent 暴露给 client）

所有工具参数/返回均为 JSON；文件内容与输出块一律 base64。

**exec**
```json
请求参数: {"command":"string","args":["string"],"cwd":"string?","env":{"k":"v"}?,"timeoutMs":int?,"encoding":"gbk"|"utf8"?}  // encoding 缺省 gbk，仅 Windows 生效
流式通知: 方法 "ada/stdout"、"ada/stderr"，参数 {"data":"<base64>"}，顺序即真实输出顺序
最终结果: {"exitCode":int,"truncated":bool}   // truncated=true 表示超 16 MiB 截断
```

**file_read** `{"path":"string","offset":int?=0,"limit":int?=262144}` → `{"data":"<base64>","totalSize":int,"eof":bool}`
**file_write** `{"path":"string","data":"<base64>","mode":int?=0644}` → `{"written":int}`
**file_edit** `{"path":"string","oldText":"string","newText":"string"}` → `{"replaced":int}`（oldText 必须唯一匹配，否则错误）
**file_list** `{"path":"string"}` → `{"entries":[{"name":"string","size":int,"isDir":bool,"modTime":"RFC3339"}]}`
**file_stat** `{"path":"string"}` → `{"size":int,"isDir":bool,"modTime":"RFC3339","mode":"string"}`
**file_delete** `{"path":"string"}` → `{"deleted":true}`
**process_list** `{}` → `{"processes":[{"pid":int,"name":"string","cpu":float,"memBytes":int}]}`
**process_kill** `{"pid":int}` → `{"killed":true}`
**system_info** `{}` → `{"os":"string","arch":"string","hostname":"string","loadAvg":[float]?,"uptimeSec":int}`
**system_keep_awake** `{"action":"on"|"off"|"status"|"wake","durationSec":int?}` → `{"enabled":bool,"locked":bool,"expiresAt":"RFC3339"|null,"remainingSec":int}`
- 仅 Windows agent 实现；非 Windows agent 与直连 SSH 返回 `-32603`“system_keep_awake 仅 Windows agent 支持”。
- 仅在 Windows 交互式用户会话内生效；服务会话或无法确认 `Default` 桌面时按已锁屏处理。
- `durationSec` 缺省 1800，合法范围 1..86400，非法参数返回 `-32602`。
- 仅输入桌面为 `Default` 时视为未锁屏；锁屏时 `on`/`wake` 返回 `-32603` 明确错误且不发送输入，`off` 仍幂等成功。
- `on` 立即唤醒显示器并开启/续期防休眠与防自动锁屏，自动到期（最长 24 小时）或检测到锁屏时自动释放执行状态；`wake` 仅唤醒显示器，不改变开启状态与到期时间。

### 10.2 工具（AdaLocal 暴露给 AI 工具）

同名工具集，每个工具增加必填首参数 `"machine":"string"`；错误消息包含机器名。
例：`{"machine":"web-server","command":"uptime"}`

## 11. 互操作测试要求

- Go ↔ Swift 一致性以本文为准；CI（macOS runner）跑 Go relay ↔ Swift AdaCore 真互操作 e2e
- 帧编解码必须有 roundtrip + fuzz 测试（两种语言各自）
- 协议演进：加字段=兼容（旧实现忽略未知 JSON 字段）；改语义/格式=递增 protoVersion
