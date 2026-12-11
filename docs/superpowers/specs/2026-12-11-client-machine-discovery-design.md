# 控制端被控机自动发现设计

日期：2026-12-11
状态：待评审
关联：`docs/superpowers/specs/2026-12-06-ada-controller-design.md`（v1 明确不做自动发现，本设计改变该决定）、`protocol.md`（协议 v1，不修改）

## 背景与动机

control 端（ADA-controller.app）目前只按「设置 → 机器」里手工维护的机器名清单探活：
`RelayMonitorService.Configuration.machines` 决定快照与侧栏列表，`MachineRouter.refresh`
只探测这些名字。新被控机连上 relay 后，除非用户在设置里手工加入它的注册名，否则
控制端完全看不到它。

今天的线上状态印证了这一点：控制端配置 `machines: []`，日志一直是「开始监控（机器 0 台）」。
用户期望控制端像 relay 网页仪表盘的「连接清单」一样，自动看到当前连在 relay 上的被控机。

## 目标

- 控制端自动获得 relay 上**在线被控机**的清单（路由名 + 展示标识 + 基本系统信息）。
- 发现的机器直接出现在侧栏机器列表与「新建会话」的主机选择中，无需手工加入配置。
- 手工配置的机器继续保留：即使暂时离线也显示，行为与现在一致。
- 不改动被控端协议（`protocol.md` v1 不变），不影响 AdaLocal / ada-mcp / Go agent。

## 非目标

- 不改 `protocol.md`，不新增 relay → client 的推送事件。
- 不给 AdaLocal daemon / ada-mcp helper 增加自动发现（后续可复用同一接口）。
- 不持久化发现结果（在线集合天然短暂，离线即消失）。
- 不做「发现后一键加入配置」的固化操作（侧栏/新建会话已可直接使用）。
- 不改 relay 管理面的现有鉴权语义（`/api/machines` 仍只接受 admin）。

## 反目标（即使实现也不能算成功）

- 让任何持有 `A-` 被控端令牌的客户端能枚举机器清单。
- 轮询把 `app-tokens.json` 的 `use_count`/`last_used_at` 刷爆或频繁写盘。
- 发现失败导致 relay 连接状态、探活、会话创建等既有功能回归。

## 方案选择

### 方案 A：控制端轮询只读 HTTP 接口（已选）

relay 新增 `GET /api/discovery/machines`，用控制端令牌（`C-`）鉴权，返回在线被控机的
精简清单；控制端监控循环里拉取并合并进快照。

- 优点：不动协议与 Swift 会话层；老客户端零影响；Go/Swift 两侧测试都简单；
  与现有 15 秒刷新周期天然契合；HTTP 失败不影响 WebSocket 监控。
- 缺点：非实时（最坏一个轮询周期）；多一个公网 HTTP 面（仍需令牌鉴权）。

### 方案 B：`/client` 长连接推送机器清单（未选）

relay 在客户端注册后发 `machines` 事件并在上下线时广播。

- 优点：实时；复用现有连接。
- 缺点：Swift `Session` 会把无消费者的事件缓存在 `pendingEvents`，旧客户端
  （AdaLocal/ada-mcp）不消费 → 必须给 register 增加能力声明做门控；协议文档、
  互操作测试、两种语言都要改。当前需求只是「看得到」，收益不值这些成本。

### 方案 C：控制端持有 admin 凭据直连管理面（否决）

控制端不应持有 admin token；会放大凭据泄露的后果。

## 详细设计

### 1. relay：发现接口

**路由**：`GET /api/discovery/machines`，注册在 `registerAdminRoutes`，本地管理面与
公网监听器都可用（只读接口，不受 `readOnly` 限制）。

**鉴权**：`Authorization: Bearer <控制端令牌>`，只接受控制端身份：

- `auth.mode: app_token`：令牌须以 `C-` 开头，并且命中原有 `hashedTokenStore`；
- `auth.mode: static`：常量时间比较 `auth.client_token`（与 `/client` 一致）；
- `A-` 令牌、空令牌、无效令牌一律 `401`。

匿名轮询不得污染令牌用量统计。`hashedTokenStore` 新增只读校验方法：

```go
// verify 常量时间校验 token 是否有效；不记录 last_used_at / use_count，不写盘。
func (s *hashedTokenStore) verify(token string) bool
```

`authenticate` 保持现状（连接握手仍然计数）。

**响应**（200，`application/json; charset=utf-8`，`Cache-Control: no-store`）：

```json
{
  "machines": [
    {
      "name": "win-pc",
      "hostname": "WIN-PC",
      "identity": "WIN-PC（192.168.1.20）",
      "os": "windows",
      "arch": "amd64",
      "agentVersion": "0.1.0",
      "connectedAt": "2026-12-11T08:57:04Z",
      "connectedForSec": 123
    }
  ]
}
```

- 只包含 relay 注册表里当前在线的 agent（即已注册、心跳未超时）。
- **不返回** `remoteAddr`、流量字节、`clients` 数组等管理面信息。
- 未鉴权：`401 {"error":"unauthorized"}`。实现复用 `writeJSON`。

**安全取舍**：任何持有控制端令牌的客户端都能枚举机器名。控制端令牌本来就有权向
任意已知机器名发起通道；枚举只是把「知道名字」这一步变得容易。个人自用中继可接受，
在设计评审中明确记录。

### 2. 控制端核心：发现客户端

新增 `AdaControllerCore/Services/MachineDiscovery.swift`：

```swift
public struct DiscoveredMachine: Sendable, Equatable {
    public var name: String
    public var identity: String
    public var os: String
    public var arch: String
    public var agentVersion: String
    public var connectedForSec: Int
}

public protocol MachineDiscovering: Sendable {
    func discoverMachines() async throws -> [DiscoveredMachine]
}

public struct RelayMachineDiscovery: MachineDiscovering { ... }
```

- 由 `relayURL` 推导 HTTP 基址：`wss → https`、`ws → http`，其余保持；保留 host/port
  与 **base path**。路径语义与 `Handshake.endpointURL` 一致：请求
  `<base path>/api/discovery/machines`（例如 `wss://relay.example:8443/ada` →
  `https://relay.example:8443/ada/api/discovery/machines`），不假定根路径。
- `URLSession` GET，`Authorization: Bearer <token>`，超时 5 秒，要求 `200` 与可解析 JSON；
  其它状态/网络错误抛出可读错误。旧 relay 返回 404 视作「不支持发现」的降级信号。
- 解码失败、字段缺失按空值处理（向前兼容 relay 将来的加字段）。

### 3. 控制端监控：合并规则

`RelayMonitorService` 增加可选依赖 `discovery: MachineDiscovering?`：nil 表示关闭发现
（既有测试与不需要发现的调用方不发起网络请求）；生产由 `AppState.startMonitor` 显式注入
`RelayMachineDiscovery`，测试注入假实现。

每轮 `refreshRound()`：

1. relay 状态为 `.connected` 时先拉取发现清单（失败保留上一次成功结果，并通过
   `discoveryError` 交给 `AppState` 按变化记录）；未连接时跳过发现，保留上次结果。
2. 计算机器集合 = 配置机器名 ∪ 发现的机器名：
   - 名字在发现清单里 → 状态 `.online`，`channels` 为 0；
   - 仅在配置里 → 沿用现有 `MachineRouter` 探活结果（离线/未知语义不变）；
   - 仅在发现里 → 追加在配置机器之后，按名字排序。
3. **重名优先级**（按名字去重，只保留一条）：
   - 配置的 relay 机器优先于发现结果（已有配置项按配置展示，不加「自动」标签）；
   - 直连机器优先于发现结果：若发现的机器名与某台直连机器同名，丢弃该发现项，
     `AppState.machines` 中只保留直连行，避免重复行与 `NewChatSheet` 中重复的
     SwiftUI `id`（现有校验只防配置内部重名，防不了 relay 发现名撞直连名）。
4. `MonitorSnapshot` 新增两个字段供 UI 与日志消费（`MachineStatus` 本身不变）：
   - `discoveredNames: Set<String>`：本次发现命中的机器名（含与配置重名的项）；
   - `discoveryError: String?`：最近一次发现失败的可读错误；成功后置 nil。
   展示「自动」标签的判定：`discoveredNames.contains(name)`
   且 `!config.machines.contains(name)` 且非直连机器。

`refreshNow()`（手动刷新）同样执行一次发现，失败不影响探活结果发布。

发现集合不进入 `MachineRouter` 的探测队列：在线状态直接来自 relay 注册表，避免对
大量机器每 15 秒各开一次 exec 通道。首次真正调用工具时仍按现有惰性会话逻辑建链。

### 4. 控制端 UI

- **侧栏机器列表**：`AppState.machines` 继续返回 `snapshot.machines + 直连机器`，
  自动发现的机器自动出现。自动发现的机器行显示 `自动` 小标签（类似现有 `直连`
  标签），判定规则见「合并规则」第 4 点。
- **删除/重连动作**：自动发现的机器不提供「删除机器…」（它不在配置里）；
  「重连」保留（触发手动刷新）。配置机器行为不变。
- **新建会话**：可选主机 = 配置的 relay 机器 ∪ 自动发现的在线机器 ∪ 直连机器；
  按上述优先级去重，排列为「配置顺序 → 发现按名字 → 直连」。选择逻辑与会话绑定
  完全复用现有机制（绑定只是机器名数组，relay 与 helper 无需再改）。
  `AppState.requestNewChat` 的弹出条件从「配置机器或直连机器非空」改为
  **「合并后的已知机器非空」**（`AppState.machines`），否则在 `machines: []` 的
  目标场景里 `NewChatSheet` 永远不会弹出，发现的机器无法被选择。不勾选任何主机
  仍然是本机会话，语义不变。
- **设置 → 机器**：保持只管理手工配置清单；自动发现结果不写入配置文件。

### 5. 日志

- `RelayMonitorService`（Core）不直接写日志，保持不依赖 UI/LogStore：
  发现结果通过 `MonitorSnapshot.discoveredNames` / `discoveryError` 发布。
- `AppState.apply(_:)` 在消费快照时比较 `discoveryError` 与发现数量，**仅在变化时**
  写日志（失败 warn、成功恢复到 0 时可 info，不刷屏），日志不含令牌。
- 既有「开始监控（机器 N 台）」中的 N 仍表示配置机器数；发现数量变化时另记一条
  「自动发现 N 台在线被控机」。

## 兼容性与影响面

- `protocol.md` 不变；Go agent、AdaLocal、ada-mcp 不受影响。
- relay 现有接口与鉴权不变；新增接口对旧客户端不可见。
- 控制端配置格式不变；`config.machines` 语义不变（手工清单/离线保留）。
- 控制端与 relay 可以分别升级：新控制端连旧 relay 时发现接口 404，发现功能降级为
  当前行为（记一条日志，不影响探活）；旧控制端连新 relay 完全无感。

## 测试

**Go**
- 鉴权：有效 `C-` app token → 200；无效/`A-`/空 → 401；static 模式下
  `client_token` → 200、app token → 401。
- 只读校验：轮询后 `app-tokens.json` 的 `use_count`/`last_used_at`/mtime 不变。
- 载荷：只含在线 agent；不含 `remoteAddr`/字节/`clients`；字段名与前端契约一致。
- 多种 agent（静态 machines + 动态令牌）混合时清单完整、排序稳定。

**Swift（AdaControllerCore）**
- 合并规则：发现 ∩ 配置、仅发现、仅配置三种情况的状态与顺序。
- 发现失败保留上次结果；relay 未连接时不发起发现。
- URL 推导：`wss→https`、`ws→http`、带端口。
- 解码向前兼容（多余字段忽略、可选字段缺失）。

**手工验收**
- 控制端配置 `machines: []`，启动后被控机自动出现在侧栏与「新建会话」。
- 被控机断开后一个轮询周期内从列表消失；其会话仍可查看历史。
- 手工配置但离线的机器仍显示（离线/未知），不因发现功能被移除。
- relay 不可达时发现失败不刷屏、不影响既有状态展示。
- relay 地址带路径前缀（如 `wss://host/ada`）时，发现请求打到 `/ada/api/discovery/machines`。

**Swift 补充用例（评审后）**
- `AppState.requestNewChat`：`config.machines` 为空、但快照里有自动发现机器时，
  仍弹出 `NewChatSheet`；没有任何已知机器时直接创建本机会话（原行为）。
- 发现的机器与直连机器同名时：`AppState.machines` 只有一条（直连优先），
  `NewChatSheet` 无重复 `id`。

## 评审后的实现决定（需要一并确认）

1. **新建会话弹出条件**：从「配置/直连非空」改为「合并后的已知机器非空」。
   副作用：`machines: []` 且发现到机器时，点「新对话」会先弹出选择框（不选 = 本机会话）。
   这是让发现机器可被选用所必需的；若不想改变该交互，需要另定入口。
2. **带路径的 relay 地址**：发现请求沿用 `Handshake.endpointURL` 的 base path 语义，
   打到 `<base path>/api/discovery/machines`，而不是主机根路径。
3. **发现日志归 AppState**：Core 只发布 `discoveryError` / `discoveredNames`，
   由 `AppState.apply` 做「变化才记录」的去重，避免给 Core 注入日志依赖。
4. **重名优先级**：配置 relay 机器 > 直连机器 > 自动发现；发现项与直连同名时丢弃发现项。

## 留给实现者的决定

- 发现请求与探活的先后/并发方式（默认顺序执行，5 秒超时足以覆盖）。
- 发现失败日志的精确措辞与去重方式。
- 是否把轮询周期从 15 秒下调到 5 秒（默认沿用 15 秒，先观察体验）。
