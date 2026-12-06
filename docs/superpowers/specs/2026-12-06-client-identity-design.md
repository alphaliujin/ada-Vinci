# 客户端识别编号 — 设计

日期：2026-12-06
状态：已批准
范围：`relay/`（注册与注册表）、`internal/proto`（register 事件）、`AdaCore`（RegisterEvent / Handshake / Client）、`local/`（私网 IP 检测与上报）、`protocol.md`

## 1. 意图与背景

客户端（AdaLocal）连接到公网中继时，relay 目前给每条连接随机生成 `client-<16 位 hex>`
作为展示 ID（`relay/server.go` 的 `newClientEntry("client-"+randomID(), …)`）。该 ID 会出现在：

- relay 仪表盘的「客户端」列表（`relay/web/index.html`）
- relay 日志（心跳失败、断开等）
- agent 的 attach/detach 事件与日志（「客户端接入: client-…」）

随机 ID 每次重连都变、不含可读信息，多客户端在线时无法直观看出来自哪台机器。用户要求改用
「客户端公网 IP + 本机主机名 + 本机私网 IP」作为识别标识。

## 2. 目标 / 非目标

**目标**

1. 客户端展示标识改为 `client-<公网IP>-<主机名>-<私网IP>`。
2. 公网 IP 取 relay 观察到的连接源地址；主机名沿用 register 已有的 `hostname`；
   私网 IP 由客户端新增上报。
3. 标识自动体现在仪表盘、`ClientInfo.ID`、relay 日志、agent attach/detach 上。
4. 同一标识并发重复时自动加后缀去重；重连（旧连接已消失）恢复基础标识。
5. 协议保持向后兼容：只新增可选字段，不升 `protoVersion`。

**非目标**

- 不把标识回传或显示到 AdaLocal UI。
- 不让客户端查询外部 IP 服务。
- 不支持反向代理的 `X-Forwarded-For`（relay 当前直连公网）。
- 不做「同标识顶替踢线」。
- 不改仪表盘表格结构与字段。

## 3. 约束

- `protocol.md` 为冻结 v1 契约；本次只新增可选 register 字段（§11「加字段=兼容」）。
- 单一 `client_token` 认证；relay 无法从 token 区分客户端身份，标识只用于展示与关联。
- relay 直接监听公网（autocert），`r.RemoteAddr` 即客户端出口公网地址。
- 旧版客户端（v0.1.0）不带 `privateIP`，必须能正常注册。

## 4. 方案与取舍

- **A（选中）relay 侧合成 + 客户端上报私网 IP**：公网 IP 由 relay 从连接源地址取得（链路事实，
  权威且零额外请求）；主机名用 register 已有字段；私网 IP 只有客户端知道，新增可选字段上报。
- B 客户端查外部 IP 服务后上报公网 IP：多一个外部依赖，代理/VPN 下与 relay 实际看到的地址
  可能不一致，且可被伪造；不选。
- C 保留随机 ID、另加展示字段：标识本身仍被随机串主导，未满足「以 IP+主机名为标识」；不选。

选 A：用户已确认。

## 5. 设计

### 5.1 标识格式

```
client-<公网IP>-<主机名>-<私网IP>
```

示例：

- `client-203.0.113.5-alpha-macbook.local-192.168.1.23`
- IPv6 公网地址：`client-[2001:db8::1]-alpha-macbook.local-192.168.1.23`
- 旧客户端无 `privateIP`：`client-203.0.113.5-alpha-macbook.local`
- 重复在线：`client-203.0.113.5-alpha-macbook.local-192.168.1.23-2`

### 5.2 各段来源与回退

| 段 | 来源 | 回退 |
|---|---|---|
| 公网 IP | `r.RemoteAddr` 经 `net.SplitHostPort` 取 host | 解析失败用原值；为空用 `unknown-ip` |
| 主机名 | register 事件 `hostname`（AdaLocal 一直发送） | 空/全空白用 `unknown-host` |
| 私网 IP | register 事件新增可选字段 `privateIP` | 为空时**省略该段**（不写占位） |

- IPv6 公网地址在标识中用 `[addr]` 包裹。
- 标识是展示串而非可解析结构：主机名本身可含 `-`，不做反向解析。
- 主机名做最小清洗：去首尾空白、把空白/控制字符替换为 `-`、截断到 100 个字符以内；
  非 ASCII（如中文主机名）保留。
- 私网 IP 用 `net.ParseIP` 校验，非法则视为未提供（省略该段）。

### 5.3 register 字段

- `internal/proto.RegisterEvent` 增加 `PrivateIP string \`json:"privateIP,omitempty"\``。
- `AdaProtocol.RegisterEvent` 增加 `privateIP: String?`；`Handshake.connectAndRegister` 与
  `AdaClient.Client.connect` 增加可选 `privateIP: String? = nil` 参数并写入注册事件。
- `protocol.md` §5 补充 `privateIP` 说明（仅 client、可选、用途为展示标识），§8 示例更新为
  新格式；`protoVersion` 不变。

### 5.4 私网 IP 检测（AdaLocal / Swift）

- 新增一个小工具（放在 `AdaLocalCore`，`getifaddrs` 实现）：返回本机首选的私网 IPv4。
- 规则：跳过 loopback、down 状态、link-local（169.254.0.0/16）；优先 `en0`；其余按接口名
  字典序取第一个。只上报一个地址。
- `RelayConnection.run()` 建立连接前调用，将结果作为 `privateIP` 传给 `Client.connect`。
- 检测失败返回 nil，注册照常进行（标识省略该段）。

### 5.5 relay 合成与去重

- 客户端注册分支：解析 `remoteAddr`、清洗 `ev.Hostname`、校验 `ev.PrivateIP`，拼出基础标识。
- 去重：`Registry.AddClient` 在锁内分配唯一 ID——基础标识空闲则直接用，否则依次尝试
  `-2`、`-3`…；返回最终 ID 并写回 `clientEntry.id`。
- 旧连接移除后，同 IP+主机名+私网 IP 的新连接重新拿到基础标识（重连稳定）。
- 不做顶替踢线：同一 NAT 下同名同私网段的独立主机允许以 `-2` 并存。

### 5.6 生效范围

- `ClientInfo.ID`、仪表盘客户端表、relay 日志（「心跳失败，断开客户端」等）自动使用新 ID。
- bridge 的 attach/detach 事件携带新 ID；agent 侧无需改动（仅展示该字符串与计数）。
- `remoteAddr` 字段保留（便于看端口与排查）。

## 6. 测试与验证

**Go**

- 标识合成单测：IPv4、IPv6、空 hostname、空/非法 privateIP、remoteAddr 无法解析。
- 去重：同基础标识两条连接 → `-2`；移除后重连恢复基础标识；三条并发 → `-3`。
- 清洗：空白/控制字符/超长主机名。
- 更新现有断言：`relay/admin_test.go` 中「client- + 16 位随机」的长度断言；其余仅前缀断言保持。
- 门槛：`go test -race ./...`、`go vet ./...`、`gofmt -l .`。

**Swift**

- 私网 IP 检测：注入接口列表（或等价可测形态）验证 loopback/link-local/down 跳过、en0 优先、
  无可用地址返回 nil。
- register 序列化：含 `privateIP` 时出现在 JSON；nil 时字段省略。
- 门槛：`swift test`（AdaCore）、xcodebuild 测试、Release 构建。

**互操作与回归**

- `go test -tags interop ./relay -run TestSwiftInterop` 全绿。
- 手工：AdaLocal 连 relay，仪表盘/agent 日志出现 `<公网IP>-<主机名>-<私网IP>` 标识；
  断开重连标识不变。

## 7. 风险与未覆盖

- relay 若未来放到反向代理之后，`RemoteAddr` 会变成代理地址；本次不做 X-Forwarded-For。
- `privateIP` 是客户端上报值，token 持有者可填任意合法 IP；仅用于展示，不参与鉴权与路由。
- 多网卡主机只展示一个私网 IPv4（优先 en0），不列全。
- 同一 NAT 下「同名 + 同私网 IP」的独立主机会以 `-2` 后缀并存，属可接受折衷。

## 8. 留给实现者的空间

- 私网 IP 检测工具的具体命名与接口形态（只要满足「可注入测试」）。
- 唯一 ID 分配放在 `Registry.AddClient` 内部的具体签名。
- 主机名清洗的具体实现（rune 宽度 vs 字节截断，需 CJK 安全）。
