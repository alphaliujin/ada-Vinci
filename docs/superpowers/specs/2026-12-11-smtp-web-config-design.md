# SMTP 账号 Web 可配置设计

- 日期：2026-12-11
- 范围：ada-relay（中转服务器）内嵌仪表盘
- 状态：已批准并实现（2026-12-11）
- 前置：`docs/superpowers/specs/2026-12-10-admin-token-email-design.md`（邮件轮换与 from/to Web 配置）

## 1. 意图与为什么

现在 SMTP 主机、端口、账号写在服务器 `relay.yaml` 的 `mail:` 段，密码写在
`/etc/ada-relay/smtp-password`，只有发件/收件地址能在仪表盘改。任何一次换 SMTP
服务商、换账号、改密码，都要 SSH 上服务器改文件并重启 relay。

用户希望**在仪表盘上完整配置 SMTP**：主机、端口、账号、密码、发件、收件，保存后
立即生效；并提供「发送测试邮件」按钮，配置完当场验证能否发出，而不是等下一次
admin token 轮换才发现配错。

## 2. 目标 / 非目标 / 反目标

### 目标

- 「邮件设置」区新增 `smtp_host`、`smtp_port`（465/587）、`username`、`password`
  输入，与现有 `from`、`to` 一起保存。
- 保存后**热替换**发信器，下一次轮换/测试立即使用新配置，无需重启。
- 密码**只写不读回**：GET 只返回 `password_set: true/false`，任何响应、日志、
  错误消息都不含明文密码。
- 新增 `POST /api/mail-settings/test`：向当前保存的 `to` 发一封固定内容的测试邮件；
  只有管理员可调用。
- 持久化到现有 `mail.settings_file`，JSON 升到 v2（含 SMTP 字段）；文件缺失时按
  字段回退到 `relay.yaml` 的 `mail:` 与 `password_file`。
- v1 设置文件（只有 from/to）继续可读，SMTP 字段回退 yaml。
- 现有轮换、限流、会话清空、匿名找回语义不变。

### 非目标（本次不做）

- 多 SMTP 账号、按收件人路由、多收件人。
- OAuth2 / XOAUTH2 等新认证方式；仍只支持服务器通告的 LOGIN 与 PLAIN。
- 在 Web 上修改 `relay.yaml` 本身。
- 邮件模板、HTML 邮件、附件。
- 改变匿名轮换接口的鉴权（仍匿名 + 限流）。

### 反目标（即使能跑也算失败）

- 密码出现在 API 响应、页面 DOM、日志或错误文本中。
- 保存成功但内存仍是旧配置（下次发信仍用旧主机/密码）。
- 落盘失败却报告成功，或内存已改而磁盘没改（重启回退）。
- 测试邮件可以发往请求方临时指定的任意地址（只能发到已保存的 `to`）。
- 明文 SMTP；端口仍只允许 465/587。
- 非管理员会话可以读写 SMTP 配置或触发测试发信。

## 3. 约束

- 仅 Go 标准库与现有依赖；前端仍是单个内嵌 HTML，无构建步骤。
- 设置文件 0600；非 Windows 上权限过宽拒绝启动/保存（沿用现有检查）。
- 设置文件现在包含 SMTP 密码，安全等级与现有 `smtp-password` 文件相同。
- 生产 relay 以 `ada-relay` 用户运行，`/var/lib/ada-relay` 已是其私有目录。
- `ServerDeps.Mail` 作为测试注入覆盖继续可用，现有测试尽量不改。
- 现有测试套件不得退化；需要更新的断言（如「version 2 非法」）在计划里列出。

## 4. 方案选择

| 方案 | 描述 | 结论 |
|---|---|---|
| A. 扩展现有 `mailSettingsStore` | settings JSON 升 v2，store 同时持有 SMTP 配置与 from/to，保存时重建并热替换发送器 | **已选（用户确认）** |
| B. 新建独立 `smtpConfigStore` | SMTP 主机/端口/账号/密码单独一个文件，发信时与 from/to 组合 | 未选：两个文件、两套 API/UI 与迁移逻辑，此规模收益不足 |
| C. Web 直接改 yaml 与 password_file | Web 重写 `relay.yaml` 和密码文件 | 未选：需处理 yaml 注释/权限/原子性，仍需重启，两个文件无法原子提交 |

## 5. 组件设计

### 5.1 存储格式

`mail.settings_file`（0600 JSON）：

```json
{
  "version": 2,
  "smtp_host": "mail.example.com",
  "smtp_port": 465,
  "username": "relay@example.com",
  "password": "******",
  "from": "relay@example.com",
  "to": "admin@example.com"
}
```

- `version: 1` 仍可读：只有 `from`/`to`，SMTP 字段为空。
- 其他版本拒绝启动（与现有行为一致，错误信息给出期望版本）。
- 密码在 0600 文件内明文保存——与现有 `smtp-password` 文件同等保护。

### 5.2 `mailSettingsStore`

字段（互斥锁保护）：

```go
type mailSettingsStore struct {
    path string
    from, to string
    smtp smtpMailConfig        // host/port/username/password
    factory func(smtpMailConfig) mailSender
    sender mailSender          // 仅在配置完整时非 nil
    mu sync.RWMutex
}
```

接口：

- `loadMailSettings(path string, fallback MailConfig) (*mailSettingsStore, error)`
  - 文件存在：校验 0600，按 v1/v2 解析并规范化 from/to。
  - 文件缺失：不创建文件，`from/to` 用 yaml 回退值（现有行为）。
  - SMTP 字段**逐字段合并**：settings 文件中的非空值优先，空值回退 yaml 的
    `smtp_host`/`smtp_port`/`username`。
  - 密码来源顺序（由 store 自己解析，`main` 不单独读密码文件）：
    1. settings 文件中的非空 `password`；
    2. 否则读取 `fallback.PasswordFile`（0600、非空）——配置了但文件缺失/为空/
       权限过宽 = **启动失败**，保持现有 `readPasswordFile` 行为；
    3. 都没有 → 无密码，正常启动（degraded），页面可补填。
  - `from`/`to` 允许为空字符串表示「尚未配置」：空值不报错，但只有两者都非空
    且 SMTP 四要素齐全时才算发送就绪。PUT 仍拒绝空地址。
  - 合并后若 `host/port/username/password` 齐全**且** `from`/`to` 非空，构造
    sender 并置为可用；否则 sender 为 nil（管理页仍可编辑，轮换/测试返回未配置）。
- `current() (from, to string)`：保留现有调用与测试。
- `snapshot()`：返回 `{SMTPHost, SMTPPort, Username, From, To, PasswordSet, Configured}`，
  供 GET/PUT 响应；**不含密码**。`Configured` = 发送就绪（SMTP 四要素齐全且
  `from`/`to` 非空），与轮换/测试是否返回 503 使用同一个判定。
- `save(req mailSaveRequest) error`：
  1. 校验：host 非空且无空白/控制字符；port ∈ {465,587}；username 非空且无控制
     字符；from/to 用 `normalizeMailAddress`。
  2. 密码：请求中为空字符串表示**保持原值**；非空则替换。
  3. 构造 v2 JSON → 同目录临时文件（0600）→ Sync → Rename → 尽力目录 fsync
     （复用现有 `writeMailSettingsFile` 的做法）。
  4. 落盘成功后才在锁内更新内存并重建 sender；失败则内存保持旧值。
- `mailer() (mailSender, from, to string, err error)`：配置完整时返回当前
  sender 与地址；否则返回 `errMailNotConfigured`。
- `testSend(ctx, subject, body)` 不单独做：由 handler 调 `mailer()` 后
  `sender.send(ctx, from, to, ...)`。

并发：`mailer()` 读锁复制 sender 指针与地址；sender 本身无状态，保存时整体替换。

### 5.3 发信器构造

- 新增 `newSMTPSender(cfg smtpMailConfig) mailSender`，返回 `&smtpSender{cfg: cfg}`。
- `main.go` 不再调用 `loadMailSender`；改为：
  - 直接调用 `loadMailSettings(cfg.Mail.SettingsFile, cfg.Mail)` 构造 store；
    密码文件由 store 按 §5.2 的顺序读取，`main` 不单独读取密码。
- 邮件管理是否启用只看 `cfg.Mail.SettingsFile != ""`：为真则构造 store；
  为空（含完全没有 `mail:` 段或 `mail: {}`）则 store 与 mail 均为 nil，
  行为与现在一致（503）。

### 5.4 配置校验调整（`Config.Validate`）

- **「`mail:` 段存在」的判定**：沿用现有 `mailSet`（任一 mail 字段非零）。
  `mail: {}`（全零）视为未启用；有任一非零字段但缺 `settings_file` →
  **启动失败**（保持现有校验）。
- `mail:` 段存在（即 `settings_file` 已配置）时，`smtp_host`、`smtp_port`、
  `username`、`from`、`to` 从必填改为**可选初始值**：非空时校验格式（port 仍只
  465/587；地址仍须合法）。
- `password_file` 从必填改为可选：省略表示「密码只在 Web 设置里」。
- 若 `settings_file` 已配置但合并后配置不完整：relay 正常启动（degraded），
  管理页可编辑，轮换/测试返回 `503 mail not configured`——而不是拒绝启动。
- `relay.example.yaml` 同步更新注释：说明这些字段是初始值，Web 保存后以
  settings 文件为准。

### 5.5 HTTP 接口

均挂在 `adminAuth` 下，三者共用同一鉴权。**启用判定统一为
`s.mailSettings == nil`**（没有配置 `settings_file`）→ 503；`s.mail` 只作为
测试注入覆盖，不参与启用判定。发信路径（轮换/测试）在 `s.mail != nil` 时优先
使用注入的 sender，否则用 store 的 `mailer()`。

- `GET /api/mail-settings`
  - 200：`{"smtp_host","smtp_port","username","from","to","password_set","configured"}`。
  - 503：邮件管理未启用（没有 `mail:` 段）。
- `PUT /api/mail-settings`
  - 请求：`{"smtp_host","smtp_port","username","password","from","to"}`；
    `password` 缺省或空串 = 保持原密码。
  - 400：任一字段非法。
  - 200：返回与 GET 相同的结构（不回显密码）。
  - 500：落盘失败。
  - 503：邮件管理未启用。
- `POST /api/mail-settings/test`
  - 无请求体。发信路径与轮换一致：注入的 `s.mail` 优先，否则 `mailer()`。
    向当前 `to` 发固定测试邮件：
    - 主题：`ada-relay 测试邮件`
    - 正文：说明这是仪表盘触发的测试，不含任何 token。
  - 200：已投递（DATA 250）。
  - 503：未配置完整（缺 host/port/username/password 或 to）。
  - 502：SMTP 失败；错误文本经 `maskPassword` 处理后再记录，响应只返回
    `mail send failed`。
  - 401：未鉴权。

### 5.6 仪表盘

「邮件设置」区扩展为表单：

```
SMTP 主机 [mail.example.com]   端口 [465 ▾]
账号     [relay@example.com]
密码     [•••••• 留空保持不变]
发件邮箱 [relay@example.com]   收件邮箱 [admin@example.com]
[保存] [发送测试邮件]
```

- 读取：GET 后填充；`password_set` 决定密码框 placeholder（「已设置，留空保持不变」
  或「未设置」）；`configured=false` 时提示补全字段。
- 保存：PUT；成功后清空密码框、更新提示。
- 测试：POST；期间禁用按钮；200 提示「测试邮件已发送到收件邮箱」，502 提示
  「发送失败，请检查 SMTP 配置」。
- 503 时保持现有「邮件未配置」且禁用输入。

### 5.7 轮换处理器

- 把 `if s.mail == nil || s.mailSettings == nil` 改为：
  - `s.mailSettings == nil` → 503（邮件管理未启用）。
  - 若注入了 `s.mail`（测试覆盖）：沿用 `s.mail` + `s.mailSettings.current()`。
  - 否则调用 `s.mailSettings.mailer()`；未配置 → 503。
- 发信成功后其余逻辑（生成 token、落盘、清会话）不变。

## 6. 安全设计

- **密码不读出**：GET/PUT 响应、页面 DOM、日志一律无密码。PUT 的空密码语义是
  「保持」，不会把现有密码回传。
- **鉴权**：三个接口都要求 admin 会话或 Bearer admin token；匿名轮换接口不变。
- **测试邮件固定收件人**：只能发到已保存的 `to`，请求方不能指定地址，不构成
  开放邮件中继。
- **错误脱敏**：SMTP 错误经现有 `maskPassword`；响应只给类别。
- **文件保护**：设置文件 0600、原子替换；权限过宽拒绝启动/保存。
- **不降低传输安全**：端口仍只 465（隐式 TLS）或 587（STARTTLS），最低 TLS 1.2。
- **新增的暴露面**：管理员现在能改 SMTP 主机，因此被接管的 admin 可以把轮换邮件
  导向自己的邮箱——但当前版本已允许改 `to` 并轮换，风险等级不变；文档中明确。

## 7. 测试策略

- store：
  - v1 文件加载 + yaml 回退；v2 文件加载；逐字段合并；密码回退 `password_file`。
  - 空密码保存保持原值；非空替换。
  - 非法 host/port/username/from/to 拒绝且不改内存。
  - 原子保存、权限过宽拒绝、保存失败不改内存。
  - 版本 3 拒绝；更新现有「version 2 非法」用例为「version 3 非法」。
- API：
  - GET 响应不含密码、`password_set` 正确。
  - PUT 400/200/500/503；保存后 GET 反映新值。
  - test：用 `ServerDeps.Mail` 注入 fake sender（与现有轮换测试一致）验证收件人
    固定为 `to`、内容不含 token；未配置 503；SMTP 错误 502。
- 轮换：
  - 保存新配置后，下一次轮换使用新 sender 与新密码（fake factory 断言）。
  - 现有轮换/限流/会话测试保持通过。
- Web：页面包含新输入 ID、保存与测试按钮；既有断言不退化。
- `go test ./...` 全绿。

## 8. 部署与迁移

1. 无需改 `relay.yaml`：现有 `smtp_host/port/username/password_file/from/to` 继续
   作为初始值与回退。
2. 管理员登录仪表盘，填写/确认 SMTP 字段（密码留空即沿用现有密码文件），保存。
3. 第一次保存生成 v2 settings 文件；之后以它为准。`password_file` 可保留，也可在
   确认密码已存入 settings 文件后移除（可选）。
4. 点击「发送测试邮件」验证；再按需触发一次轮换。
5. 不需要重启服务。

## 9. 风险与缓解

| 风险 | 缓解 |
|---|---|
| 设置文件持有 SMTP 密码 | 0600 + 原子写；与现有密码文件同级；文档提示备份与权限 |
| admin 被接管后可改 SMTP | 与现有「可改 to 并轮换」同级；不改匿名轮换语义 |
| 配置不完整导致轮换失败 | 保存时校验必填；管理页显示 `configured`；提供测试按钮 |
| 保存后内存/磁盘不一致 | 先落盘成功再换内存；失败返回 500 且旧配置继续可用 |
| 误点测试邮件刷屏 | 仅管理员可调用；如需再加短冷却（留给实施者决定） |

## 10. 留给实施者的决定

- 具体函数/字段命名与文件拆分。
- `mailSaveRequest` 与 `snapshot` 的内部形态。
- 测试用 fake sender/factory 的放置与命名。
- 测试接口是否需要额外短冷却（在 §5.5 语义内）。
