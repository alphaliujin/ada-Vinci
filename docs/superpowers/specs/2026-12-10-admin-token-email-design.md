# admin token 轮换与邮件找回设计

- 日期：2026-12-10
- 范围：ada-relay（中转服务器）与内嵌公网仪表盘
- 状态：待用户批准

## 1. 意图与为什么

目前 admin token 是 `relay.yaml` 里的静态值，由人工用 `openssl rand` 生成后手工维护。
用户希望把生成机制交给 relay 自己：在公网登录页加一个按钮，**每次点击都生成一个新的
admin token，发到预设邮箱，并让旧 token 立即失效**。邮件是唯一的交付通道，也是忘记
token 时的找回方式。

典型场景：用户在别的设备上登录仪表盘，手边没有 admin token；点击按钮，到预设邮箱
取新 token 登录。它同时承担主动轮换职责。

## 2. 目标 / 非目标 / 反目标

### 目标

- admin token 由 relay 生成并持久化到独立文件，不再依赖手工编辑 yaml 生成。
- 登录页新增「生成新 token 并发送到邮箱」按钮；每次成功点击都完成一次轮换。
- 新 token 只通过邮件交付到预设收件地址；旧 token 在轮换成功后立即失效。
- 发信失败时旧 token 保持有效，不出现「邮件没收到、旧 token 也没了」的锁死。
- 轮换事件有审计日志（时间、来源 IP、结果），日志不含 token。
- 未配置 SMTP 时按钮可点击但只返回明确错误，不影响既有登录。

### 非目标（v1 不做）

- 一次性登录码/魔法链接、多用户、角色权限。
- 在界面上修改收件地址或 SMTP 配置。
- 更换 SMTP 服务商的抽象层、HTML 邮件、附件。
- 改动 app token、机器 token、协议或 agent/客户端代码。
- 给轮换接口加登录鉴权（找回流程本身要求匿名可用）。

### 反目标（即使能跑也算失败）

- admin token 出现在日志、URL、邮件主题、HTTP 响应体或错误消息里。
- 明文 SMTP；或邮件发送失败时旧 token 已被作废。
- 轮换成功但文件未落盘，重启后回到旧 token。
- 收件地址可由请求方指定（必须只来自预设配置）。
- 无速率限制，任何人可无限触发轮换把管理员锁在门外。

## 3. 约束

- 仅 Go 标准库与现有依赖；不新增第三方包。
- 登录页与仪表盘是内嵌的单个 HTML，按钮用现有原生 JS 风格。
- 配置文件包含全部 token，仍是 0600；新增的 token 文件与 SMTP 密码文件同样 0600。
- 生产 relay 以 `ada-relay` 用户运行，`/var/lib/ada-relay` 已是其私有目录。
- 现有 `admin_token` 静态配置保持兼容（不配置 `admin_token_file` 时行为不变）。
- 现有 288+ 个 Go 测试不得退化。

## 4. 方案选择

| 方案 | 描述 | 结论 |
|---|---|---|
| A. 邮件发送当前 token | 按钮只把 yaml 中的静态 token 发到邮箱 | 未选：用户要求每次点击生成新 token，且无法轮换 |
| B. 点击轮换 + 邮件交付 | 每次点击生成新 token，发送成功后生效，旧 token 失效 | **已选（用户确认）** |
| C. 一次性登录码 | 邮件发短时验证码，换登录会话，token 不出服务器 | 未选：偏离用户「邮件中包含 admin token」的要求 |

实现层选择（可在评审时推翻）：

- **令牌存储**：独立文件 `auth.admin_token_file`（默认建议
  `/var/lib/ada-relay/admin-token`，0600，属主 `ada-relay`），yaml 不再保存 admin
  token。轮换不需要改 yaml、不需要重启。
- **生效顺序**：生成 → 发信 → 原子落盘并替换内存值 → 清空 admin cookie 会话。
  发信失败则一切不变；发信成功后落盘失败则返回 500，旧 token 仍有效，重试即可。
- **SMTP**：标准库 `net/smtp`；465 用隐式 TLS，587 用 STARTTLS；其他端口在配置
  校验阶段拒绝。SMTP 密码单独存 `mail.password_file`（0600），不写进 yaml。
- **防滥用**：全局冷却 5 分钟 + 每来源 IP 每小时 3 次；超限返回 429 与
  `Retry-After`。内存计数，重启清零。

## 5. 组件设计

### 5.1 配置

```yaml
auth:
  admin_token_file: /var/lib/ada-relay/admin-token

mail:
  smtp_host: mail.nsfocus.com
  smtp_port: 465            # 465 隐式 TLS；587 STARTTLS
  username: liujin
  password_file: /etc/ada-relay/smtp-password
  from: <预设发件地址>
  to: <预设收件地址>
```

- `auth.admin_token` 与 `auth.admin_token_file` **二选一**，同时配置报错；都不配置
  也报错（与现状一致）。
- `mail` 整段可缺省；缺省即「邮件未配置」，轮换接口返回 503。一旦出现任一字段，
  则 `smtp_host`、`smtp_port`、`username`、`password_file`、`from`、`to` 均必填。
- `mail.password_file` 启动时读取并去掉首尾空白；文件必须存在且 0600（与配置文件
  同样的权限检查）。
- 新增字段全部走 `KnownFields(true)`，配置示例 `relay.example.yaml` 同步更新。

### 5.2 admin token 存储与轮换

- 新增 `adminTokenStore`（relay 包内）：
  - `loadOrCreate(path)`：文件存在则读取并校验（非空、无控制字符、0600）；不存在
    则生成 32 字节随机数的 64 位十六进制，以 0600 创建。权限过宽拒绝启动。
  - `current()`：内存中的当前值（`atomic.Pointer[string]` 或互斥锁保护）。
  - `rotate(newToken)`：写同目录临时文件（0600）→ `rename` 覆盖 → 更新内存值。
    服务重启后从文件恢复，不会回到旧值。
- 启动路径：`main.run()` 在 `NewServer` 前解析出初始 token，注入 `Server`。
  原有 `auth.admin_token` 静态模式走同一接口的只读实现。
- 轮换时：
  1. 校验速率限制与邮件配置。
  2. 生成新 token（不落盘）。
  3. 发送邮件；失败 → 502，旧 token 不变。
  4. 成功 → `rotate` 落盘并替换内存值 → 清空所有 admin cookie 会话 → 204。
- 清空会话：`adminStore` 增加 `clear()`；轮换后任何旧会话立即失效。发起轮换的
  匿名请求本来就无会话，不受影响。

### 5.3 邮件发送

- 新增 `mailSender` 接口与生产实现 `smtpSender`，便于测试注入。
- 连接：
  - 465：`tls.Dial`（ServerName = smtp_host，最低 TLS 1.2）→ `smtp.NewClient`。
  - 587：TCP 连接 → `smtp.NewClient` → `StartTLS`。
  - 认证：`smtp.PlainAuth("", username, password, smtp_host)`。
  - 超时：连接 10 秒，整体 20 秒；为底层连接设置 deadline，避免卡死请求。
- 邮件内容（纯文本 UTF-8，非 HTML）：
  - 主题：`ada-relay 管理员令牌`
  - 正文：新 token、生成时间（服务器本地时区与 UTC）、来源 IP、
    「此令牌已替换旧令牌，请勿转发」。
  - token 只出现在正文；主题、日志、响应体均不含。
- 发件人 `from`、收件人 `to` 只来自配置；请求方无法指定。

### 5.4 HTTP 接口与限流

- `POST /api/admin-token/rotate`，无请求体，注册在 `registerAdminRoutes`，
  公网与本地管理面都可用。
- 响应：
  - `204`：已发信并完成轮换。
  - `429`：触发限流，带 `Retry-After`（秒）。
  - `503`：邮件未配置。
  - `502`：SMTP 发送失败，旧 token 未变。
  - `500`：落盘失败（旧 token 在内存中仍有效，重试即可）。
- 限流器：互斥锁保护的 `lastGlobal` 与 `map[ip][]time.Time`；全局 5 分钟一次，
  同一 IP 每小时最多 3 次；定期清理过期条目（复用简单时间窗口即可，不引入依赖）。
- 审计日志：`s.log.Info("admin token 轮换", "ip", ip, "ok", true/false)`；
  失败记录原因类别（smtp/persist/rate_limit），绝不记录 token。

### 5.5 登录页

- 登录表单内、登录按钮下方新增次要按钮：「生成新 token 并发送到邮箱」。
- 点击流程：
  1. `confirm` 提示「当前 admin token 将立即失效，新 token 会发送到预设邮箱」。
  2. 请求期间禁用按钮。
  3. 成功：显示「已发送到预设邮箱，请查收；旧 token 已失效」。
  4. 429：显示等待秒数；503：显示「邮件未配置」；其余：显示重试提示。
- 按钮始终可见；失败信息只含状态语义，不泄露收件地址或 token。
- 页面沿用现有内联 CSS/JS 风格，不引入构建步骤。

## 6. 安全设计

- **凭据存储**：admin token 文件与 SMTP 密码文件均 0600、属主 `ada-relay`；
  仓库与邮件里都不出现 SMTP 密码。SMTP 密码建议使用专用账号或应用密码，
  并可在轮换后立即更换。
- **匿名轮换的代价**：攻击者能触发轮换，但只能让你收到邮件，拿不到 token；
  能造成的最大影响是让你的旧 token 失效/会话被清。5 分钟全局冷却把影响限制为
  「每 5 分钟最多一次骚扰」，且审计日志留下来源 IP。
- **锁死兜底**：服务器 root/`ada-relay` 始终可读取
  `/var/lib/ada-relay/admin-token`（经 Workbench 等运维通道）；发信失败不会
  轮换，落盘后重启也保持新值。
- **邮件风险提示**：邮件是明文长期凭据，邮箱被入侵等同于 admin 被接管；因此每次
  点击都会轮换，旧邮件自动作废。界面与 README 明确这一点。
- **不泄露 oracle**：接口不返回 token；收件地址只在配置中；错误消息不区分
  「邮箱不存在」等细节。
- **HTTPS**：生产 443 由 relay 自身终结 TLS；按钮与接口只在该监听器上暴露。

## 7. 测试策略

单元测试（新增）：

- 配置：`admin_token` 与 `admin_token_file` 互斥、mail 必填项、465/587 端口约束、
  密码文件权限、旧配置兼容。
- `adminTokenStore`：文件缺失自动生成（0600）、读取现有值、轮换原子落盘、
  重启后保持新值、权限过宽拒绝。
- 轮换处理器（注入假 `mailSender`）：
  - 成功：旧 token 登录 401、新 token 登录 204、文件内容更新、会话被清空、返回 204。
  - 发信失败：返回 502，旧 token 仍可登录，文件未变。
  - 落盘失败：返回 500，内存仍为旧 token（可用只读目录/假 store 注入模拟）。
  - 未配置邮件：503。
  - 限流：全局冷却与 IP 配额，第二次请求 429 且带 `Retry-After`。
  - 并发：同时两次点击只发生一次轮换，另一次 429。
- `smtpSender`：用本地假 SMTP 服务器验证 MAIL FROM / RCPT TO / DATA 内容包含
  token、日期与来源 IP；主题不含 token；认证失败归类为发送失败。
- Web：登录页包含按钮 ID 与文案；既有页面断言不退化。

手工验收（生产 relay）：

- 登录页点击按钮 → 预设邮箱收到新 token；旧 token 立即 401。
- 邮件中的新 token 可登录并访问 `/api/machines`。
- 5 分钟内再次点击 → 429；等待后可再次收到邮件（可选）。
- 发信配置错误（临时改坏密码文件）→ 502 且旧 token 仍可登录（恢复配置后）。
- 服务器重启后 token 仍为新值。

## 8. 部署与迁移

1. 构建 linux/amd64 新 relay；上传并备份旧二进制。
2. 创建 `/var/lib/ada-relay/admin-token`（0600，ada-relay），内容为当前 admin token
   （迁移，不改变现有登录）；从 yaml 删除 `admin_token`，加 `admin_token_file`。
3. 创建 `/etc/ada-relay/smtp-password`（0600），写入 SMTP 密码；yaml 增加 `mail:`
   段（host/port/username/from/to/password_file）。
4. 重启服务，验证启动日志、旧 token 仍可用、登录页出现按钮。
5. 点击按钮完成一次真实轮换；验证邮件到达、旧 token 401、新 token 200。
6. 清理临时文件与备份说明。

密码通过不进入聊天记录的方式写入服务器（本地 0600 文件上传或
`read -s` 经终端面板输入）。

## 9. 风险与缓解

| 风险 | 缓解 |
|---|---|
| 企业邮箱密码存放在公网服务器 | 0600 专用文件、日志脱敏、建议专用应用密码；轮换后立即改密 |
| 匿名接口被反复点击 | 全局 5 分钟冷却 + 每 IP 每小时 3 次 + 审计日志 |
| 邮件发送成功但落盘失败 | 返回 500，旧 token 仍有效；重试；服务器可读文件兜底 |
| 进程在发信后、落盘前崩溃 | 邮件里的 token 未生效；旧 token 仍有效，重新点击即可 |
| 邮件延迟/进入垃圾箱 | 发件域使用企业邮箱；界面提示检查垃圾箱；重试 |
| 轮换清空会话导致其他浏览器登出 | 设计使然（安全优先），重新用邮件 token 登录 |
| SMTP 服务器限制云 IP | 已验证 `mail.nsfocus.com:465` 可达且 TLS 正常；失败有 502 与日志 |

## 10. 留给实施者的决定

- `adminTokenStore` 与 `mailSender` 的具体接口形态与文件拆分。
- 限流器的窗口清理策略与并发实现细节。
- `smtpSender` 的 TLS/超时参数（在 §5.3 约束内）。
- 测试用假 SMTP 服务器与假 store 的放置位置。

## 14. 扩展：发件/收件邮箱 Web 可配置（2026-12-11，已批准）

### 目标

- 登录后的仪表盘新增「邮件设置」区，可修改**发件邮箱 from** 与**收件邮箱 to**。
- 修改持久化到 `mail.settings_file`（0600 JSON），保存后立即生效，无需重启；
  文件缺失时回退到 yaml 的 `mail.from` / `mail.to`。
- 新增 `GET/PUT /api/mail-settings`，两者都要求 admin 鉴权；未配置 SMTP 时 503；
  非法地址返回 400。
- 轮换发信使用当前设置；轮换接口、限流与会话语义不变。

### 非目标 / 反目标

- 不在 Web 修改 SMTP 主机、端口、账号或密码（仍在 `relay.yaml` / `smtp-password`）。
- 不支持多个收件人或按机器路由收件人。
- 请求轮换的匿名方仍然不能指定地址；只有已登录 admin 能改预设值。
- 不把 SMTP 密码写入 settings 文件、API 响应或日志。

### 设计

- `MailConfig.SettingsFile`（yaml `settings_file`）：mail 启用时必填。
- `mailSettingsStore`：`loadMailSettings(path, fallbackFrom, fallbackTo)`、
  `current() (from, to string)`、`save(from, to string) error`。
  - 文件存在：0600 校验，JSON `{"version":1,"from":...,"to":...}`；
  - 文件缺失：使用 yaml 回退值（校验合法性），不主动创建文件；
  - 保存：`net/mail` 解析后只存纯地址，拒绝换行/空值；临时文件 + rename +
    尽力目录 fsync；落盘成功后才更新内存。
- `mailSender` 接口改为 `send(ctx, from, to, subject, body)`；`smtpSender`
  不再从 yaml 固定 from/to，MAIL FROM / RCPT TO / 邮件头都使用调用参数。
- 轮换处理器发信前读取 `mailSettings.current()`；`mail` 或 `mailSettings`
  任一缺失都返回 503。
- `ServerDeps` 增加 `MailSettings *mailSettingsStore`；main 按
  `loadMailSettings(cfg.Mail.SettingsFile, cfg.Mail.From, cfg.Mail.To)` 注入。
- 仪表盘：登录后新增「邮件设置」表单（from/to 两个输入 + 保存），
  读取 `GET /api/mail-settings`；未配置时显示「邮件未配置」。
- 安全：改地址需要 admin 会话或 Bearer admin token；界面提示发件地址需与
  SMTP 账号匹配；日志只记录变更与来源 IP。

### 测试

- store：回退值、文件加载、非法地址、原子保存、保存失败不改内存、权限检查。
- API：401 未鉴权、GET/PUT 正常、非法 400、未配置 503、持久化失败 500。
- 发送：fake mailer 收到当前 from/to；改设置后轮换邮件发往新地址、正文仍含 token。
- Web：页面包含邮件设置区与两个输入、保存按钮。
- 既有轮换、限流、会话清空测试保持通过。

### 部署差异（Task 8）

- yaml 的 `mail:` 段增加 `settings_file: /var/lib/ada-relay/mail-settings.json`。
- 验收增加：GET 返回 yaml 默认值；PUT 改地址后保存成功；下一次轮换邮件
  发往新地址；重启后设置保持。

