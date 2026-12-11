# 被控端令牌生成与管理设计

- 日期：2026-12-11
- 范围：ada-relay（中转服务器）与内嵌仪表盘
- 状态：已批准并实现
- 前置：`docs/superpowers/specs/2026-12-11-smtp-web-config-design.md`（同一仪表盘的邮件配置）

## 1. 意图与为什么

被控端（agent）令牌目前只能写在 `relay.yaml` 的 `auth.machines`（机器名 → token）。
新增一台机器或轮换 token 都要 SSH 上服务器改配置并重启 relay。

控制端令牌已经是动态管理（仪表盘「控制端令牌」区：生成、列表、删除、明文只显示一次）。
用户希望被控端令牌也有同样的能力，并且**界面布局与控制端令牌保持一致**。

用户明确决定：**被控端令牌不绑定机器名**。令牌只是接入凭据；机器名由 agent 在
注册事件里自带（`name` 字段），relay 校验格式后使用。这样生成的令牌可以给任意
被控端使用，界面只需要一个「用途标签」输入，与控制端令牌完全一致。

令牌格式带角色前缀：

- 被控端令牌：`A-` + 64 位十六进制（32 字节随机数）。
- 控制端令牌：`C-` + 64 位十六进制。
- admin 管理令牌：无前缀（保持现状）。

前缀不是秘密，参与 SHA-256 摘要；主要用于连接时按角色路由。**所有无前缀的 WS
令牌一律作废**：动态存储里的旧控制端令牌、`auth.machines` 静态机器令牌、
`static` 模式的 `client_token` 都必须改成带前缀的新格式后才能继续连接。admin
管理令牌保持无前缀，不受此规则影响。

## 2. 目标 / 非目标 / 反目标

### 目标

- 仪表盘新增「被控端令牌（Machine Token）」区，布局与控制端令牌一致：
  用途标签输入、生成按钮、明文一次性显示、列表（标签/创建/最近使用/次数/ID/删除）。
- 新增 `GET/POST /api/machine-tokens`、`DELETE /api/machine-tokens/{id}`，全部要求
  admin 鉴权；行为与 `/api/tokens` 对齐（最多 100 个，409 超限，404 未知 id）。
- 令牌只保存 SHA-256 摘要与元数据到 `auth.machine_tokens_file`（0600、原子写）；
  明文只在生成响应中出现一次。
- 生成的被控端令牌以 `A-` 开头，控制端令牌以 `C-` 开头；admin 令牌无前缀。
- 动态令牌在 `static` 与 `app_token` 两种模式下都可用于被控端连接。
- 作废旧格式：无前缀的 WS 令牌（动态旧控制端令牌、静态机器令牌、static
  `client_token`）全部拒绝；只接受 `A-`/`C-`。admin 令牌不变。
- 静态配置在启动时校验前缀：`static` 的 `client_token` 必须 `C-` 开头，
  `auth.machines` 的每个 token 必须 `A-` 开头，否则拒绝启动并给出明确错误。
- 注册时机器名由 agent 提供：非空、无控制字符、长度 ≤ 128 个字符；非法则拒绝。
- 现有 `auth.machines` 静态令牌保留，作为兜底与迁移路径。
- 删除令牌只影响后续连接；已建立的连接不被立即踢下线（与控制端令牌一致）。

### 非目标（本次不做）

- 令牌绑定机器名、首次连接绑定、按机器名去重。
- 删除令牌时主动断开已连接的被控端。
- 按令牌限制单台机器只能有一个连接（现有「同名重连顶替」逻辑不变）。
- 令牌过期时间、作用域、只读权限。
- 修改 agent/客户端代码或协议版本。

### 反目标（即使能跑也算失败）

- 磁盘上出现可用明文 token；接口列表/日志/页面出现明文或摘要。
- 非管理员会话能生成、查看或删除被控端令牌。
- 旧的无前缀令牌仍能连接（动态存储或静态配置）。
- 动态令牌绕过角色校验（被控端端点不接受控制端令牌，反之亦然）。
- 非法机器名（空、含控制字符、超长）能注册成功。
- 现有静态机器令牌、控制端令牌或注册重连语义退化。

## 3. 约束

- 仅 Go 标准库与现有依赖。
- 令牌文件 0600；临时文件 + Sync + Rename 原子写入（沿用现有做法）。
- 仪表盘是单个内嵌 HTML，原生 JS，无构建步骤；沿用现有表格/输入样式。
- 管理接口走 `adminAuth`；公网只读仪表盘与本地管理面都可访问（与 app token 相同）。
- 现有 288+ 测试不得退化；`go test ./...` 全绿。

## 4. 方案选择

| 方案 | 描述 | 结论 |
|---|---|---|
| A. 独立 `machineTokenStore` | 复制控制端令牌的存储与接口模式 | 未选：约 200 行重复，后续易漂移 |
| B. 抽出通用 `hashedTokenStore` | 摘要存储/原子落盘/列表/删除/用量抽成按路径与上限参数化的 store，两边各持一个实例 | **已选（用户确认）** |
| C. 只共享工具函数 | 共享哈希/标签/原子写，store 与 handler 各写一套 | 未选：仍保留整段重复 |

## 5. 组件设计

### 5.1 通用存储（重构 `apptokens.go`）

新增 `relay/hashedtokens.go`：

```go
type tokenEntry struct {
    ID         string     `json:"id"`
    Label      string     `json:"label"`
    Hash       string     `json:"hash"`
    CreatedAt  time.Time  `json:"created_at"`
    LastUsedAt *time.Time `json:"last_used_at,omitempty"`
    UseCount   int        `json:"use_count"`
}

type tokenFile struct {
    Version int          `json:"version"`
    Tokens  []tokenEntry `json:"tokens"`
}

type hashedTokenStore struct {
    mu     sync.Mutex
    path   string
    max    int
    kind   string // 错误信息用："app token" / "被控端令牌"
    prefix string // 生成时的令牌前缀："C-" / "A-"；空表示无前缀
    tokens []tokenEntry
}

func loadHashedTokenStore(path string, max int, kind, prefix string) (*hashedTokenStore, error)
func (s *hashedTokenStore) create(label string) (token string, entry tokenEntry, err error)
func (s *hashedTokenStore) authenticate(token string) (used bool, saveErr error)
func (s *hashedTokenStore) list() []tokenEntry
func (s *hashedTokenStore) delete(id string) (bool, error)
func (s *hashedTokenStore) count() int
```

- 文件格式与现有 app token 文件相同（`version: 1`），直接复用。
- `create`：生成 32 字节随机数（64 位十六进制），明文为 `prefix + hex`，只存
  `prefix+hex` 的 SHA-256 摘要；达到 `max` 返回 `errTokenLimit`。
- `authenticate` 先校验前缀：提交值不是 `prefix` 开头直接返回未命中；否则对整个
  提交值做摘要匹配（常量时间比较）。因此旧的无前缀条目即使摘要匹配也不再可用。
  命中时更新 `LastUsedAt`/`UseCount` 并落盘，落盘失败只返回给调用方记日志，
  不影响认证结果。
- `list`/`delete`/`count` 语义与现有一致；删除失败回滚内存。
- 旧函数保留为薄包装，减少测试与调用方改动：
  - `const maxAppTokens = 100`
  - `func loadAppTokenStore(path string) (*hashedTokenStore, error)` →
    `loadHashedTokenStore(path, maxAppTokens, "app token", "C-")`
  - `hashAppToken` → 指向通用 `hashToken`；`normalizeLabel` 不变。
- 现有 `appTokenEntry` 用类型别名 `= tokenEntry`，`appTokenView` 保持 JSON 形状。

### 5.2 被控端令牌存储与配置

新增 `relay/machinetokens.go`：

```go
const maxMachineTokens = 100

func loadMachineTokenStore(path string) (*hashedTokenStore, error) {
    return loadHashedTokenStore(path, maxMachineTokens, "被控端令牌", "A-")
}
```

配置（`relay/config.go`）：

```yaml
auth:
  machine_tokens_file: /var/lib/ada-relay/machine-tokens.json  # 可选
```

- 字段 `MachineTokensFile string \`yaml:"machine_tokens_file"\``。
- 为空时默认工作目录下 `machine-tokens.json`（与 app token 的默认值风格一致）。
- 文件缺失视为空存储，不创建；首次生成时才写文件。
- 加载失败（坏 JSON/版本不符）→ 认证时按无效令牌处理（WS 握手只能返回 401），
  管理接口返回 500 并记录原因；不影响静态机器令牌与 `C-` 控制端令牌。
- 配置校验：
  - `auth.machines` 可以为空（改为「至少有一种被控端鉴权方式」：非空静态列表或
    `machine_tokens_file` 已配置；后者有默认值，等于放宽原有限制）。
  - `auth.mode: static` 时 `client_token` 必须以 `C-` 开头；`auth.machines` 的
    每个 token 必须以 `A-` 开头；否则启动失败并指出具体字段。
  - 若 `app_tokens_file` 与 `machine_tokens_file` 指向同一路径，启动失败，避免
    两个 store 互相覆盖、两类令牌混用。
  - 写入始终 0600；加载时**不**额外检查权限，保持与现有 app token store 一致
    （不因历史文件权限让认证失败）。

### 5.3 认证与注册（不绑定机器名）

`Server` 增加懒加载字段（与 app token 相同）：`machineTokensOnce sync.Once`、
`machineTokens *hashedTokenStore`、`machineTokensErr error`；方法
`func (s *Server) machineTokenStore() (*hashedTokenStore, error)`。

`classify` 顺序（前缀即角色，不再接受无前缀 WS 令牌）：

1. token 必须以 `A-` 或 `C-` 开头；否则直接拒绝（401）。
2. `C-`：
   - `app_token` 模式：查 app store → `roleClient`；不匹配即拒绝。
   - `static` 模式：常量时间比对 `client_token` → `roleClient`；不匹配即拒绝。
3. `A-`：
   - 遍历 `auth.machines` 静态令牌：命中 → `roleAgent, name, true`（仍绑定机器名）。
   - 否则查询被控端动态 store：命中 → `roleAgent, "", true`（空机器名表示未绑定）。
     加载失败按无效令牌处理（记日志后拒绝；WS 握手只能返回 401）。
4. 都不匹配 → 拒绝。

`A-` 令牌不会进入控制端角色，`C-` 令牌也不会被当作被控端令牌。

`awaitRegister` 调整：

- `roleAgent` 且 `tokenMachine != ""`（静态令牌）：保持现有
  `ev.MachineName != tokenMachine` → `MACHINE_MISMATCH`。
- `roleAgent` 且 `tokenMachine == ""`（动态令牌）：用
  `normalizeMachineName(ev.MachineName)` 校验并使用其返回值；非法时发送
  `ErrorEvent{Code: "INVALID_MACHINE_NAME"}` 并关闭会话。
- 后续注册、重连顶替、心跳、清理统一使用 `machineName`（动态时为注册值）。

`normalizeMachineName`：去除首尾空白；不得为空；不得含控制字符；最多 128 个字符
（超出拒绝，不截断）。静态配置的机器名不经过该函数，行为不变。

### 5.4 HTTP 接口

新增（`admin.go` 路由表，均 `adminAuth`）：

- `GET /api/machine-tokens` → `{"tokens":[{id,label,created_at,last_used_at,use_count}],"limit":100}`
- `POST /api/machine-tokens` 请求 `{"label":"..."}` →
  201 `{"token","id","label","created_at"}`；409 `{"error":"token_limit","message":...}`。
- `DELETE /api/machine-tokens/{id}` → 204；未知 id → 404。

处理器与 app token 同构：绝不明文/摘要落日志；标签经 `normalizeLabel`（默认
「未命名」，最多 64 字符）。

### 5.5 仪表盘

在「控制端令牌」区之后新增同布局区块：

```html
<section id="machineTokensSection" style="display:none">
  <h2>被控端令牌（Machine Token）</h2>
  <div class="sub" id="machineTokenLimit"></div>
  <div class="row">
    <input id="machineTokenLabel" placeholder="用途标签，例如 办公室主机" maxlength="64">
    <button id="machineTokenCreate">生成令牌</button>
  </div>
  <div class="once" id="machineTokenOnce" style="display:none"></div>
  <div id="machineTokens"></div>
  <div class="sub">把生成的令牌（以 A- 开头）填入被控端配置的 token 字段；机器名由被控端自己填写。
    令牌不绑定机器名，请只在可信设备上使用。明文只显示一次，最多保存 100 个。</div>
</section>
```

- JS 复用现有表格渲染/创建/删除逻辑：抽出一组参数化的
  `loadTokens(sectionEl, endpoint)` / `renderTokens(...)` / `createToken(...)` /
  `deleteToken(...)`，控制端与被控端各调用一次；保持现有元素 ID 与文案不变。
- 控制端令牌区的 DOM ID、接口路径、行为保持不变，避免回归。

### 5.6 安全

- **不绑定机器名的代价（明确接受）**：持有被控端令牌的人可以在注册时声明任意
  机器名，从而冒充该机器或把同名真实机器顶下线。缓解：令牌仅管理员可生成；
  磁盘只存摘要；删除令牌使后续连接失效；生成/删除记录审计日志；界面与 README
  明确提示「只在可信设备上使用」。
- 令牌明文只出现一次，列表只返回元数据；生成值分别为 `A-…` / `C-…`。
- 角色前缀让被控端令牌无法用于控制端端点，反之亦然；`A-` 令牌只在被控端
  store/静态列表中校验，`C-` 只在控制端路径校验。
- 旧的无前缀 WS 令牌全部失效；`app-tokens.json` 里的旧条目保留在文件中但无法
  认证，管理员可在列表里删除。启动配置校验会阻止继续使用无前缀的静态令牌。
- 机器名规范化防止空名、控制字符与超长 key 污染注册表与日志。
- 写入始终 0600、原子写；加载时不额外检查历史文件权限（与现有 app token
  store 行为一致）。
- 动态令牌不改变角色校验：被控端端点只接受 `roleAgent`，控制端端点只接受
  `roleClient`。

## 6. 测试策略

- 通用 store（重构后）：
  - 现有 app token 测试全部保持通过（加载/创建/明文不落盘/上限/认证计数/删除/坏文件/权限）。
  - 新增：`loadHashedTokenStore` 的 kind/max 参数生效；错误信息含对应上限。
- 被控端 store：
  - 创建返回 64 位十六进制明文，文件中无明文、只有 SHA-256；0600。
  - 上限 100、删除、未知 id、重启后仍可认证。
- 认证：
  - 动态被控端令牌（`A-`）→ `roleAgent` 且机器名为空；在 static 与 app_token
    模式下都成立；`A-` 令牌不会命中控制端角色。
  - 控制端新令牌以 `C-` 开头；无前缀旧 app token 与无前缀 WS 连接一律被拒绝。
  - 静态 `auth.machines`（`A-`）仍可用；控制端令牌不会被当作被控端令牌。
  - 删除后同一 token 认证失败。
  - 被控端 store 损坏时，`A-` 令牌被拒绝，但静态机器与 `C-` 控制端令牌不受影响。
- 配置：
  - `auth.machines` 为空时可通过校验（有 `machine_tokens_file` 默认值）。
  - `auth.mode: static` 的 `client_token` 不以 `C-` 开头 → 校验失败；`auth.machines`
    的 token 不以 `A-` 开头 → 校验失败。
  - `app_tokens_file` 与 `machine_tokens_file` 相同时启动失败。
- 注册：
  - 动态令牌 + 合法机器名注册成功，注册表使用该名字。
  - 空名/含控制字符/超 128 字符 → `INVALID_MACHINE_NAME` 并断开。
  - 静态令牌机器名不匹配仍是 `MACHINE_MISMATCH`。
- API：401 未鉴权；GET/POST/DELETE 正常；409 超限；404 未知 id；列表不含 hash/明文。
- Web：页面包含新 section、输入、按钮与提示文案；控制端令牌区断言不退化。
- `go test ./...` 全绿。

## 7. 部署与迁移

建议在 yaml 显式配置 `auth.machine_tokens_file: /var/lib/ada-relay/machine-tokens.json`
（缺省为工作目录下 `machine-tokens.json`）。

1. 现有部署需要先改配置：`auth.mode: static` 的 `client_token` 改为 `C-` 开头；
   `auth.machines` 的每个 token 改为 `A-` 开头（或清空，改用动态令牌）。否则新版
   启动校验会拒绝。
2. 旧的无前缀动态控制端令牌失效：升级前在旧版本或用新版本生成 `C-` 令牌并更新
   控制端；升级后在仪表盘删除旧条目（它们保留在文件里但无法认证）。
3. 被控端：生成 `A-` 令牌，填入 agent 配置的 `token`，`name` 由 agent 自己填写；
   验证连接后再从 `auth.machines` 删除对应静态项（可全部删空）。
4. 无需重启即可生成/删除令牌；配置文件路径变更需要重启。

## 8. 风险与缓解

| 风险 | 缓解 |
|---|---|
| 令牌泄露后可冒充任意机器名 | 仅管理员生成；只存摘要；删除即失效；审计日志；界面提示可信设备 |
| 同名机器被顶下线 | 现有重连顶替语义；动态令牌持有者可主动触发，接受该风险 |
| 默认文件落在不可写工作目录 | 生成返回 500 且日志说明；文档建议显式配置路径 |
| 重构 app token 存储引入回归 | 保留原函数名/别名与全部现有测试；分阶段提交 |
| 升级即断开所有旧令牌 | 启动校验拦截无前缀静态配置；README 给出升级前迁移步骤；旧动态条目可由管理员删除 |
| 非法机器名污染注册表 | 非空/无控制字符/≤128 字符，非法即拒绝 |

## 9. 留给实施者的决定

- 通用 store 的字段/方法命名与文件拆分（`hashedtokens.go` 等）。
- 前端参数化渲染函数的具体形态。
- 现有 app token 测试的最小改动方式（包装函数 vs. 直接改调用）。
- `errTokenLimit` 的错误包装方式，只要 `errors.Is`/比较兼容现有测试。
