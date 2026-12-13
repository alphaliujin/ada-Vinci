# 被控端 token 导入与可见性收敛设计

- 日期：2026-12-13
- 状态：待评审
- 适用范围：relay、ADA-controller（含 ada-mcp helper）、AdaLocal

## 1. 背景与目标

当前任何有效 `C-` 控制端 token 都能从 relay 发现全部在线被控机，并直接对任意机器
发起 OPEN。目标是：控制端必须**导入**被控机使用的 `A-` token，才能看见并控制该
token 对应的被控机；多个被控机可以共用同一个 token。

### 目标

- relay 侧强制执行：未导入 token 的机器不出现在发现结果中，也不能被 OPEN 命中。
- 控制端提供导入/查看/移除被控端 token 的入口；原始 token 只存 Keychain。
- 共用同一 token 的多台机器，导入一次即可全部可见、可控。
- token 轮换或删除后，旧授权自动失效。
- 默认强制（`scoped`），并提供显式兼容开关用于灰度。

### 非目标

- 不解决同一 token 组内 agent 互报 `hostname/privateIP` 的身份冒充；完整身份绑定
  仍按既有决定暂缓。
- 不改管理面/仪表盘：admin 仍可见全部机器。
- 不新增“验证 token 是否存在”的接口；导入后以发现结果为准。
- 不引入按用户/角色的细粒度权限。

## 2. 现状

- 机器注册时 relay 已记录其 token 的 SHA-256（`machineEntry.tokenHash`），
  删除 token 会关闭对应机器连接。
- `GET /api/discovery/machines` 只校验 `C-` token，然后返回全部在线机器。
- 桥接层 OPEN 只按机器唯一键查找，没有控制端授权校验。
- ADA-controller 已有 Keychain（`SecretStoring`）、监控连接与每会话 helper；
  两者都通过 `Handshake.connectAndRegister` 注册，可携带 `clientType`。
- AdaLocal 使用同一 `C-` token 连接 relay，并按本地 `machines` 清单控制机器。
- 静态 `auth.machines` 把一个 token 绑定到一个分组名；多台机器可共用同一 token
  并上报同一分组名。同一 token 配置在不同分组名下时，`classify` 的匹配结果不确定。
- 动态 `A-` token 不绑定身份，天然支持多台机器共用。

## 3. 方案

采用**连接级哈希白名单**：

1. 控制端导入原始 `A-` token，只存 Keychain。
2. 控制端计算 token 的 SHA-256，随连接注册事件和发现请求发送给 relay。
3. relay 按哈希过滤发现结果；OPEN 时校验目标机器的 `tokenHash` 是否在列表内。
4. 授权只存在于连接生命周期内，relay 不持久化控制端授权。

未采用方案：relay 侧持久授权（新 API + 存储“控制端身份 → token 集合”）。它会让
共用同一 `C-` token 的多个控制端共享授权，并引入额外的存储、撤销与迁移语义；
无状态哈希白名单与现有 `tokenHash` 模型直接对齐。

## 4. 详细设计

### 4.1 relay 配置

新增：

```yaml
access:
  machine_visibility: scoped   # scoped（默认）| all
```

- `scoped`：所有 client 连接按导入哈希过滤；缺失哈希列表视为空集。
- `all`：忽略哈希校验与过滤（包括非法/超限列表），保持旧行为；启动时记录警告。
  仅供灰度/兼容。
- 校验：只接受 `scoped`、`all`；缺省填 `scoped`。

静态 token 重复值校验：`auth.machines` 中同一个 token 值出现在不同分组名下时拒绝
启动（避免 `classify` 取到不确定的分组名）。同一分组多台机器共用 token 不受影响。

### 4.2 协议扩展（v1 兼容）

client 注册事件新增可选字段：

```json
{"type":"register","protoVersion":1,"role":"client",
 "clientType":"controller",
 "machineTokenHashes":["<64位小写hex>","..."]}
```

- 仅对 `role=client` 生效；agent 连接上忽略。
- 每项必须是 SHA-256 的 64 位小写十六进制；最多 256 项。
- 仅 `scoped` 模式校验：格式非法或超限回
  `{"type":"error","code":"INVALID_MACHINE_TOKEN_HASHES"}` 并断开；`all` 模式完全
  忽略该字段（包括非法内容），保证回滚模式不会被新客户端的坏列表挡住。
- 字段缺失等价于空数组。relay 计算哈希与现有 `hashToken` 一致：对去掉首尾空白后的
  原始 token 做 SHA-256，hex 小写编码。

发现接口请求头：

```
X-Ada-Machine-Token-Hashes: <hex>,<hex>,...
```

- 缺失：按空集处理（`scoped` 模式下返回空清单）。
- 仅 `scoped` 模式解析/校验；格式非法或超过 256 项：400。
- `all` 模式下忽略该头（包括非法内容）。

### 4.3 relay 强制执行

- `proto.RegisterEvent` 增加 `MachineTokenHashes []string`。
- `clientEntry` 增加 `machineTokens map[string]struct{}`；注册校验通过后、发布
  `registered` 之前填充。
- 发现：`handleDiscoveryMachines` 解析请求头；`scoped` 模式下只返回
  `m.tokenHash` 命中集合的机器。admin 的 `/api/machines` 不变。
- 桥接：`clientConnHandler` 在机器查找成功后、每 agent/全局通道计数前校验
  `cs.entry.machineTokens[m.tokenHash]`；未命中回 `CLOSE(0x0001 UNKNOWN_MACHINE)`
  并返回 `errUnknownMachine`，与离线不可区分。不使用 `0x0002 UNAUTHORIZED`，
  避免暴露“机器存在但未授权”。
- 每连接通道上限仍在解析 OPEN/查找机器之前检查（保护解析与查找本身）；未授权
  OPEN 不占用每 agent/全局通道配额，但占用一次连接级计数尝试。
- 被控端 token 共用：哈希相同即同一授权组，多台机器一次导入全部可见。
- 删除 token：既有逻辑关闭机器连接，机器随之从发现结果消失。
- 日志不得输出哈希列表或原始 token。

### 4.4 ADA-controller

#### 存储

- 新增 Keychain 账户 `machine-tokens`，值为 JSON 数组：

```json
[{"id":"<uuid>","label":"办公室","token":"A-..."}]
```

- 原始 token 只存在 Keychain；`config.json`、日志、错误消息、界面均不回显完整值。
- 导入时校验：`A-` 前缀、长度下限与既有 relay 规则一致、按 SHA-256 去重、
  上限 256 个（第 257 个直接拒绝并提示删除后再导入）。
- Keychain 加载时同样校验上限与格式：损坏或超限视为配置错误，界面展示可操作
  错误且不启动监控；不要静默截断，以免悄悄改变授权范围。
- 移除按 `id` 删除。
- 从 AdaLocal 配置导入时，一并迁移其 `machineTokens`（有效项写入 Keychain，
  按上方规则去重/限额），避免用户从 AdaLocal 迁移后丢失授权；错误消息不回显值。

#### UI

- 设置 → 机器页新增“被控端 token”区域：
  - `SecureField` 输入 + 可选标签 + 导入按钮；
  - 已导入列表只显示标签（无标签时显示序号）与移除按钮，不显示 token。
- 导入/移除成功后重建监控连接，使发现请求立即使用新哈希集合。
- 提示：正在运行的聊天会话使用启动时的哈希集合，新导入对**新会话**生效；
  如需立即收回控制，重启对应会话。

#### 传参链路

- `AppState` 读取 Keychain、计算哈希，传给：
  - `RelayMonitorService.Configuration` → 发现请求头；
  - 监控连接与 `ada-mcp` helper 的注册事件。
- `RelayConnection` / `Client.connect` / `Handshake.connectAndRegister` 增加
  `machineTokenHashes: [String]` 参数。
- `MCPHelperConfig` 增加 `machineTokenHashes: [String]`；helper 注册时原样携带。
- `MachineDiscovery` 增加请求头；超时与现有 5 秒一致。
- 哈希计算：CryptoKit SHA-256，hex 小写；输入先 trim 空白，与 relay 一致。

### 4.5 AdaLocal

默认强制会同样约束 AdaLocal；否则它仍是绕过入口。

- `LocalFileConfig` 增加 `machineTokens: [String]`（配置文件已是 0600，且现有
  `clientToken` 也存于此，保持一致）。
- 校验 `A-` 前缀/长度/去重/上限 256；计算哈希并在注册时发送。
- 生效方式：配置改动后需重启 daemon。AdaLocalUI 的“重新加载配置”本身会重建
  daemon，因此 UI 路径即时生效；CLI 路径在导入命令与文档中明确提示重启。
- 最低限度支持配置文件与 CLI，UI 设置入口可随后补。
- `machines` 清单仍作为本地 MCP 允许清单，与服务端授权形成双层限制。

### 4.6 撤销与轮换

- 控制端移除导入：新监控连接与新 helper 立即失去可见/控制；旧 helper 在其
  生命周期内仍持有旧哈希，需重启会话。
- relay 侧删除/轮换机器 token：机器连接被关闭，新机器使用新哈希；控制端必须
  重新导入新 token。
- relay 重启：连接级授权本来就随连接重建，无额外状态。

### 4.7 兼容与灰度

- 新 relay 默认 `scoped`：旧控制端与旧 AdaLocal 不发送哈希，将看不到/控制不了
  任何机器；必须与新客户端一起升级。
- 灰度/回滚：显式设置 `access.machine_visibility: all` 恢复旧行为。
- 新控制端连接旧 relay：旧 relay 忽略未知字段，行为保持旧版（看到全部）。
- 文档需同步 `protocol.md`、`README.md`、`relay.example.yaml`。

### 4.8 安全分析

- 哈希是“可见/可控该 token 组”的能力标识；与 `C-` token 组合才能生效。
  helper 配置同时含 `C-` token 和哈希，已按 0600 保护，泄露后果不高于现状。
- 未导入机器在发现中完全不出现；直接按已知 key OPEN 也只得到 `UNKNOWN_MACHINE`，
  不泄露机器是否存在。
- 哈希不可反推原始 token；导入列表上限 256，避免内存滥用。
- 本方案不改变 relay 对 agent 的认证，也不解决同一 token 组内的身份冒充。

### 4.9 测试计划

Go / relay：

- 配置默认值、`all` 模式、非法值、静态 token 重复值拒绝。
- 注册事件字段解析：合法、缺失、非法格式、超限、agent 角色忽略、`all` 模式忽略。
- 发现：有头/无头/`all` 模式（含非法头）/非法头/共用 token 多机器。
- 桥接：允许命中、拒绝未命中（`0x0001 UNKNOWN_MACHINE`）、每连接计数仍先于
  解析/查找、未授权 OPEN 不占每 agent/全局配额。

Swift / AdaCore：

- `RegisterEvent` 编解码含新字段；`Handshake`/`Client` 参数透传。
- SHA-256 已知向量与 trim 规则。

ADA-controller：

- Keychain JSON 往返（InMemory）、导入校验/去重/移除/第 257 个拒绝。
- Keychain 超限或损坏时报错且不启动监控。
- 监控配置与 helper 配置携带哈希；发现请求头存在。
- 从 AdaLocal 配置导入时迁移 `machineTokens`。
- 现有测试在 scoped 模式下的适配。

AdaLocal：

- 配置解析/校验（含上限）；注册事件携带哈希；重启后生效。

集成：

- 两台机器分别使用 T1/T2；控制端只导入 T1 → 发现仅 T1，OPEN T2 被拒绝；
  再导入 T2 → 两台均可见可控；移除 T1 → 新连接仅 T2。

## 5. 评审后的取舍

以下为评审提出、已在设计中落定的实现细节：

- 未授权 OPEN 返回 `0x0001 UNKNOWN_MACHINE`，与离线一致；不使用
  `0x0002 UNAUTHORIZED`，避免暴露机器存在。
- `access.machine_visibility: all` 完全忽略哈希字段/请求头，包括非法或超限内容，
  保证回滚模式不会被客户端的坏列表挡住。
- 每连接通道上限保持最先检查；授权校验在机器查找之后、每 agent/全局计数之前。
- AdaLocal 的导入/移除以重启 daemon 生效；UI 的“重新加载配置”会重建 daemon，
  CLI 路径需明确提示重启。
- 256 条上限在客户端导入/加载与服务端双重执行；客户端超限报错，不静默截断。
- 控制端从 AdaLocal 配置导入时一并迁移 `machineTokens`，避免迁移后丢失授权。

## 6. 待实现者决定

- 设置页的具体布局、文案与空状态提示。
- Keychain JSON 是否需要版本字段；导入列表的排序规则。
- AdaLocal UI 导入入口的具体形态（配置 + CLI 为最低要求）。
- 发现请求头的常量命名与共享位置。

## 7. 风险

- 这是一次破坏性升级：relay 与所有控制端客户端必须同步发布。生产升级顺序建议
  先发布客户端（携带哈希但仍兼容旧 relay），再切换 relay 到 `scoped`。
- 静态 token 跨分组共用不支持；需要跨组共用时使用动态 `A-` token。
- 同一 token 的 `max_connections_per_token` 需按共用机器数量调整。
