# admin token 轮换与邮件找回 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** admin token 由 relay 生成并持久化到 0600 文件；登录页按钮每点击一次就生成新 token、发到预设邮箱，成功后旧 token 立即失效。

**Architecture:** 新增文件型 `adminTokenStore` 替换 `cfg.Auth.AdminToken` 的读取点；新增 `mailSender`（标准库 SMTP，465 隐式 TLS / 587 STARTTLS）；轮换接口在发信成功后才落盘并清空 admin 会话；内存限流器控制匿名触发频率。

**Tech Stack:** Go 标准库（`net/smtp`、`crypto/tls`、`crypto/rand`）、现有 `gopkg.in/yaml.v3`、内嵌 HTML/JS。无新增依赖。

**Spec:** `docs/superpowers/specs/2026-12-10-admin-token-email-design.md`

## Global Constraints

- 仅 Go 标准库与现有依赖；不新增第三方包。
- admin token 文件、SMTP 密码文件、relay.yaml 均必须 0600；权限过宽拒绝启动。
- 邮件正文可含 token；主题、日志、HTTP 响应体、错误消息绝不包含 token。
- 收件人只来自配置 `mail.to`，请求方不能指定。
- 发信失败时旧 token 必须保持有效；落盘成功后才替换内存值。
- 未配置 `mail` 时轮换接口返回 503；`mail` 配置必须同时要求 `auth.admin_token_file`。
- 限流：全局 5 分钟冷却，每来源 IP 每小时 3 次，超限 429 + `Retry-After`。
- SMTP 只允许 465（隐式 TLS）与 587（STARTTLS）；其他端口配置校验失败。
- 现有 Go 测试全部保持通过（`go test ./...`）。

## Review Focus

| 容易漏掉的情况 | 必须观察到的结果 | 任务 |
|---|---|---|
| 邮件已发出但落盘失败 | 返回 500，旧 token 仍可登录，内存值不变；重试可用 | 2、5 |
| 两个请求同时点击按钮 | 只发生一次轮换与一封邮件，另一个 429 | 4、5 |
| token 文件被删除 / 权限被放宽 | 删除则重新生成 0600 文件；权限过宽拒绝启动且不泄露 token | 1、2 |
| 429 的 `Retry-After` 语义 | 值等于最早可重试的剩余秒数，且不会早于时限放行 | 4 |
| 邮件未配置时登录页按钮 | 接口 503，页面给出明确文案，既有登录不受影响 | 5、6 |

---

## 改动地图

| 区域 | 文件与职责 |
|---|---|
| 配置 | 修改 `relay/config.go`、`relay/config_test.go`、`relay.example.yaml`：新增 `auth.admin_token_file` 与 `mail` 段及校验 |
| 令牌存储 | 新建 `relay/admintoken.go`、`relay/admintoken_test.go`：加载/生成/原子轮换/权限校验 |
| 邮件发送 | 新建 `relay/mail.go`、`relay/mail_test.go`：SMTP 发送、邮件构造、密码文件读取 |
| 限流 | 新建 `relay/ratelimit.go`、`relay/ratelimit_test.go`：全局冷却与每 IP 配额 |
| 服务接线 | 修改 `relay/server.go`、`relay/admin.go`、`relay/main.go`；新建 `relay/adminrotate_test.go`：存储替换、路由、处理器、会话清空 |
| 登录页 | 修改 `relay/web/index.html`、`relay/web_test.go`：按钮、提示、请求逻辑 |
| 文档 | 修改 `README.md`：配置说明、按钮语义、限流与凭据建议 |
| 部署 | 无代码改动：构建 linux/amd64、迁移 token 文件、SMTP 密码文件、重启与真实邮件验收 |

---

### Task 1: 配置支持 admin_token_file 与 mail

**Files:**
- Modify: `relay/config.go`
- Test: `relay/config_test.go`
- Modify: `relay.example.yaml`

**Interfaces:**
- Consumes: 现有 `Config`、`AuthConfig`、`Validate()`、`LoadConfig`。
- Produces:
  - `AuthConfig.AdminTokenFile string`（yaml `admin_token_file`）
  - `MailConfig{ SMTPHost string; SMTPPort int; Username, PasswordFile, From, To string }`
  - `Config.Mail MailConfig`（yaml `mail`）

- [ ] **Step 1: 写失败测试**

在 `config_test.go` 新增：

- `TestConfigAdminTokenSourcesExclusive`：`admin_token` 与 `admin_token_file` 同时存在 → 报错；只有 `admin_token_file`（文件可暂不存在，校验不读文件）→ 通过；两者都没有 → 报错且错误含 “admin_token”。
- `TestConfigMailValidation`：表驱动覆盖
  - 整段缺省 → 通过；
  - 完整配置（port 465）→ 通过；
  - port 587 → 通过；
  - port 25 / 2525 → 报错；
  - 缺 `username`/`password_file`/`from`/`to` 任一 → 报错；
  - 有 `mail` 但没有 `admin_token_file` → 报错且错误含 “admin_token_file”。

```go
func TestConfigMailValidation(t *testing.T) {
	base := validAutocertYAML + `
auth:
  admin_token_file: /tmp/admin-token
  machines:
    web-server: "machine-token-0123456789abcdef"
`
	// 每个 case 在 base 上追加/替换 mail 段，断言 err 是否为 nil 及错误关键字
}
```

- [ ] **Step 2: 运行测试确认失败**

Run: `go test ./relay -run 'TestConfigAdminTokenSourcesExclusive|TestConfigMailValidation' -v`
Expected: FAIL，字段/校验不存在。

- [ ] **Step 3: 实现配置结构**

`config.go`：

```go
type AuthConfig struct {
	Mode          string            `yaml:"mode"`
	ClientToken   string            `yaml:"client_token"`
	AdminToken    string            `yaml:"admin_token"`
	AdminTokenFile string           `yaml:"admin_token_file"`
	AppTokensFile string            `yaml:"app_tokens_file"`
	Machines      map[string]string `yaml:"machines"`
}

type MailConfig struct {
	SMTPHost     string `yaml:"smtp_host"`
	SMTPPort     int    `yaml:"smtp_port"`
	Username     string `yaml:"username"`
	PasswordFile string `yaml:"password_file"`
	From         string `yaml:"from"`
	To           string `yaml:"to"`
}
```

`Config` 增加 `Mail MailConfig `yaml:"mail"``。

`Validate()`：
- `admin_token` 与 `admin_token_file` 恰有一个非空；仅前者时保留长度 ≥ `minTokenLen` 检查。
- `mail` 整段为空（`SMTPHost==""` 且其余全空）→ 跳过；否则
  - `SMTPHost`、`Username`、`PasswordFile`、`From`、`To` 非空；
  - `SMTPPort` 仅 465 或 587；
  - `AdminTokenFile` 非空（否则报 “mail 需要 auth.admin_token_file”）。

`relay.example.yaml` 增加：

```yaml
auth:
  # admin_token_file: /var/lib/ada-relay/admin-token   # 与 admin_token 二选一
  ...
# mail:
#   smtp_host: mail.example.com
#   smtp_port: 465          # 465 隐式 TLS；587 STARTTLS
#   username: user
#   password_file: /etc/ada-relay/smtp-password
#   from: relay@example.com
#   to: admin@example.com
```

- [ ] **Step 4: 运行测试确认通过**

Run: `go test ./relay -run 'TestConfig' -v`
Expected: PASS（既有 Config 测试也通过）。

- [ ] **Step 5: 提交**

```bash
git add relay/config.go relay/config_test.go relay.example.yaml
git commit -m "feat(relay): 配置支持 admin_token_file 与 mail"
```

---

### Task 2: adminTokenStore（加载、生成、原子轮换）

**Files:**
- Create: `relay/admintoken.go`
- Test: `relay/admintoken_test.go`

**Interfaces:**
- Consumes: `AuthConfig`、`minTokenLen`。
- Produces:
  - `func newStaticAdminTokenStore(token string) *adminTokenStore`
  - `func loadAdminTokenStore(auth AuthConfig) (*adminTokenStore, error)`
  - `func (s *adminTokenStore) current() string`
  - `func (s *adminTokenStore) rotate(token string) error`
  - `func generateAdminToken() (string, error)`
  - `func writeAdminTokenFile(path, token string) error`（原子写，0600）

语义：
- `path` 为空表示静态模式；`rotate` 返回错误（邮件模式由配置校验保证不会走静态）。
- 文件存在：读取、去首尾空白；长度 ≥ `minTokenLen`；拒绝控制字符；`perm&0o077 != 0` 报错。
- 文件不存在：`generateAdminToken()`（`crypto/rand` 32 字节 → 64 位十六进制）并创建 0600。
- `rotate`：写同目录临时文件（0600）→ `Sync` → `Rename` → 成功后更新内存值；失败不改内存。

- [ ] **Step 1: 写失败测试**

`admintoken_test.go`：

```go
func TestAdminTokenStoreLoadsFile(t *testing.T)        // 0600 文件带换行 → current 等于去空白后的值
func TestAdminTokenStoreGeneratesWhenMissing(t *testing.T) // 文件不存在 → current 64 hex，stat 权限 0600
func TestAdminTokenStoreRejectsLoosePermissions(t *testing.T) // 0644 → load 报错
func TestAdminTokenStoreRotatePersists(t *testing.T)   // rotate(new) 后 current=new，磁盘内容=new
func TestAdminTokenStoreRotateStaticFails(t *testing.T) // static store rotate → error
func TestAdminTokenStoreRotateFailureKeepsMemory(t *testing.T) // 目录删除后 rotate → error，current 不变
```

- [ ] **Step 2: 运行测试确认失败**

Run: `go test ./relay -run TestAdminTokenStore -v`
Expected: FAIL（类型不存在）。

- [ ] **Step 3: 实现 `admintoken.go`**

```go
type adminTokenStore struct {
	path  string
	mu    sync.RWMutex
	token string
}

func newStaticAdminTokenStore(token string) *adminTokenStore
func loadAdminTokenStore(auth AuthConfig) (*adminTokenStore, error)
func readAdminTokenFile(path string) (string, error)
func generateAdminToken() (string, error)
func writeAdminTokenFile(path, token string) error
func (s *adminTokenStore) current() string
func (s *adminTokenStore) rotate(token string) error
```

原子写：`os.CreateTemp(filepath.Dir(path), ".admin-token-*")` → `Chmod(0600)` → `WriteString` → `Sync` → `Close` → `os.Rename`；失败路径删除临时文件。

- [ ] **Step 4: 运行测试确认通过**

Run: `go test ./relay -run TestAdminTokenStore -v`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add relay/admintoken.go relay/admintoken_test.go
git commit -m "feat(relay): admin token 文件存储与原子轮换"
```

---

### Task 3: SMTP 邮件发送

**Files:**
- Create: `relay/mail.go`
- Test: `relay/mail_test.go`

**Interfaces:**
- Consumes: `MailConfig`。
- Produces:
  - `type mailSender interface { send(ctx context.Context, subject, body string) error }`
  - `func loadMailSender(mail MailConfig) (mailSender, error)`：`SMTPHost==""` 返回 `(nil, nil)`。
  - `type smtpSender struct { cfg smtpMailConfig; dial func(context.Context) (*smtp.Client, error) }`
  - `func buildMailMessage(from, to, subject, body string, now time.Time) []byte`
  - `func readPasswordFile(path string) (string, error)`（0600 检查，去首尾空白，空报错）

生产 dialer：
- 465：`tls.DialWithDialer(&net.Dialer{Timeout: 10*time.Second}, "tcp", addr, &tls.Config{ServerName: host, MinVersion: tls.VersionTLS12})`。
- 587：`net.Dialer.DialContext` → `smtp.NewClient(conn, host)` → `StartTLS` 同配置。
- 返回前对底层连接设置 20 秒整体 deadline（由 `ctx` 计算）。

`send`：`Auth(smtp.PlainAuth("", Username, Password, Host))` → `Mail(From)` → `Rcpt(To)` → `Data` → 写 `buildMailMessage(...)` → `Close`。

邮件格式：`From`/`To`/`Subject`/`Date`/`MIME-Version`/`Content-Type: text/plain; charset=UTF-8`/`Content-Transfer-Encoding: 8bit`；中文主题用 `mime.QEncoding.Encode("utf-8", subject)`。

- [ ] **Step 1: 写失败测试**

```go
func TestBuildMailMessage(t *testing.T)          // 含 From/To 头、Q 编码主题、正文含 token
func TestLoadMailSenderDisabled(t *testing.T)    // SMTPHost 为空 → nil, nil
func TestLoadMailSenderPasswordFilePerms(t *testing.T) // 0644 → error
func TestSMTPSenderDelivers(t *testing.T)        // 假 SMTP 服务器（注入 dial），断言 AUTH/MAIL FROM/RCPT TO/DATA
func TestSMTPSenderAuthFailure(t *testing.T)     // 服务器 535 → error
```

假 SMTP 服务器：`net.Listen("tcp", "127.0.0.1:0")`，逐行读取命令，返回 `220/250/354/235/221`；`DATA` 后收集到 `.` 行为止。测试把 `dial` 注入为 `smtp.NewClient(net.Dial(...), "127.0.0.1")`。

- [ ] **Step 2: 运行测试确认失败**

Run: `go test ./relay -run 'TestBuildMail|TestLoadMail|TestSMTPSender' -v`
Expected: FAIL。

- [ ] **Step 3: 实现 `mail.go`**

按上述接口实现。密码只在内存与 SMTP 会话中使用；错误信息不得包含密码。

- [ ] **Step 4: 运行测试确认通过**

Run: `go test ./relay -run 'TestBuildMail|TestLoadMail|TestSMTPSender' -v`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add relay/mail.go relay/mail_test.go
git commit -m "feat(relay): SMTP 邮件发送"
```

---

### Task 4: 轮换限流器

**Files:**
- Create: `relay/ratelimit.go`
- Test: `relay/ratelimit_test.go`

**Interfaces:**
- Produces:
  - `const rotateGlobalCooldown = 5 * time.Minute`
  - `const rotatePerIPWindow = time.Hour`
  - `const rotatePerIPLimit = 3`
  - `type rotationLimiter struct { ... }`
  - `func newRotationLimiter() *rotationLimiter`
  - `func (l *rotationLimiter) allow(ip string, now time.Time) (ok bool, retryAfter time.Duration)`

语义：`allow` 是原子判定并记账；一条请求同时占用全局冷却与 IP 配额。拒绝时 `retryAfter` 为两个限制中更晚可放行的时间；允许时返回 0。

- [ ] **Step 1: 写失败测试**

```go
func TestRotationLimiterGlobalCooldown(t *testing.T) // t0 允许；t0+1m 拒绝 retry=4m；t0+5m 允许
func TestRotationLimiterPerIP(t *testing.T)          // 同 IP 三次允许，第四次拒绝；不同 IP 不受影响
func TestRotationLimiterWindowExpires(t *testing.T)  // t0+1h 后旧记录过期，允许
func TestRotationLimiterGlobalSharedAcrossIPs(t *testing.T) // IP A 允许后 IP B 在冷却内拒绝
```

- [ ] **Step 2: 运行测试确认失败**

Run: `go test ./relay -run TestRotationLimiter -v`
Expected: FAIL。

- [ ] **Step 3: 实现 `ratelimit.go`**

互斥锁 + `global time.Time` + `perIP map[string][]time.Time`；每次判定时清理该 IP 窗口外记录；空 map 条目可在允许时重建。

- [ ] **Step 4: 运行测试确认通过**

Run: `go test ./relay -run TestRotationLimiter -v`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add relay/ratelimit.go relay/ratelimit_test.go
git commit -m "feat(relay): admin token 轮换限流"
```

---

### Task 5: 服务接线与轮换处理器

**Files:**
- Modify: `relay/server.go`（Server 字段、`newServer`、登录/鉴权改读 store）
- Modify: `relay/admin.go`（`clearAll`、路由注册、处理器）
- Modify: `relay/main.go`（加载 store 与 mailer，注入 Server）
- Create: `relay/adminrotate_test.go`

**Interfaces:**
- Consumes: Task 1-4 的 `adminTokenStore`、`mailSender`、`rotationLimiter`。
- Produces:
  - `type ServerDeps struct { AdminTokens *adminTokenStore; Mail mailSender; Now func() time.Time }`
  - `func newServer(cfg *Config, logger *slog.Logger, deps ServerDeps) *Server`；`NewServer` 保持原签名并调用它。
  - `func (s *Server) handleAdminTokenRotate(w http.ResponseWriter, r *http.Request)`
  - `func adminTokenMailBody(token string, now time.Time, ip string) string`
  - `func (a *adminStore) clearAll()`

处理器顺序：
1. `s.rotateLimiter.allow(clientIP(r), s.now())`；拒绝 → `Retry-After: ceil(seconds)` + 429。
2. `s.mail == nil` → 503。
3. `generateAdminToken()`；失败 → 500。
4. 用 20 秒独立 context 调用 `s.mail.send(ctx, "ada-relay 管理员令牌", adminTokenMailBody(...))`；失败 → 502（旧 token 不变）。
5. `s.adminTokens.rotate(newToken)`；失败 → 500（内存不变）。
6. `s.admin.clearAll()`；日志记录 IP 与成功；204。

`handleLogin` 与 `adminAuth` 的常量时间比较改为 `s.adminTokens.current()`。路由注册在 `registerAdminRoutes`：`mux.HandleFunc("POST /api/admin-token/rotate", s.handleAdminTokenRotate)`（公网与本地都挂）。

- [ ] **Step 1: 写失败测试**

`adminrotate_test.go`（直接构造 `newServer` + `httptest`，或在 `startRelay` 后替换字段）：

```go
type fakeMailer struct { mu sync.Mutex; calls int; subject, body string; err error }
func (f *fakeMailer) send(ctx context.Context, subject, body string) error

func TestRotateAdminTokenSuccess(t *testing.T)
// 文件 store（0600，初值 testAdminToken）+ fakeMailer；POST → 204
// 旧 token POST /api/login → 401；新 token（取 fakeMailer.body 中的 64hex 或用 store.current()）→ 204
// 先登录拿 cookie，轮换后带 cookie GET /api/machines → 401
// 磁盘文件内容 == store.current()

func TestRotateAdminTokenMailFailureKeepsOld(t *testing.T)
// fakeMailer.err != nil → 502；旧 token 登录仍 204；文件未变

func TestRotateAdminTokenPersistFailureKeepsOld(t *testing.T)
// rotate 前删除 token 所在目录 → 500；内存 current 仍为旧值

func TestRotateAdminTokenUnconfiguredMail503(t *testing.T)
func TestRotateAdminTokenRateLimited(t *testing.T)   // 第一次 204，第二次 429 且 Retry-After 非空
func TestRotateAdminTokenConcurrent(t *testing.T)    // 两个并发请求：恰好一次 204、一次 429，fakeMailer.calls==1
```

- [ ] **Step 2: 运行测试确认失败**

Run: `go test ./relay -run TestRotateAdminToken -v`
Expected: FAIL（路由/类型不存在）。

- [ ] **Step 3: 实现接线与处理器**

按接口与顺序实现。`clientIP`：`net.SplitHostPort(r.RemoteAddr)` 失败时原样返回。邮件正文：

```text
你的 ada-relay 管理员令牌：

<token>

生成时间：<RFC3339>
来源 IP：<ip>

此令牌已替换旧令牌，旧令牌立即失效。请勿转发此邮件。
```

`main.go`：

```go
tokens, err := loadAdminTokenStore(cfg.Auth)
if err != nil { return err }
mail, err := loadMailSender(cfg.Mail)
if err != nil { return err }
srv := newServer(cfg, log, ServerDeps{AdminTokens: tokens, Mail: mail})
```

- [ ] **Step 4: 运行定向与全量测试**

Run: `go test ./relay -run 'TestRotateAdminToken|TestAdmin|TestWeb' -v`
Expected: PASS。
Run: `go test ./...`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add relay/server.go relay/admin.go relay/main.go relay/adminrotate_test.go
git commit -m "feat(relay): admin token 轮换接口与邮件找回"
```

---

### Task 6: 登录页按钮

**Files:**
- Modify: `relay/web/index.html`
- Test: `relay/web_test.go`

**Interfaces:**
- Consumes: `POST /api/admin-token/rotate`。
- Produces: 按钮 `id="rotateToken"`、提示 `id="rotateHint"`。

- [ ] **Step 1: 写失败测试**

`web_test.go` 增加断言：内嵌页面包含 `id="rotateToken"` 与文案「生成新 token 并发送到邮箱」；`publicReq POST /api/admin-token/rotate` 在无 mail 的测试服务器上返回 503（而不是 404）。

- [ ] **Step 2: 运行测试确认失败**

Run: `go test ./relay -run TestWeb -v`
Expected: FAIL。

- [ ] **Step 3: 实现按钮与 JS**

登录表单内、登录按钮下一行：

```html
<button type="button" id="rotateToken">生成新 token 并发送到邮箱</button>
<div class="hint" id="rotateHint"></div>
```

JS（沿用现有 `$` 与原生 fetch 风格）：

- confirm 文案：「当前 admin token 将立即失效，新 token 会发送到预设邮箱。继续？」
- 请求中 `disabled = true`；`204` → 「已发送到预设邮箱，请查收；旧 token 已失效」；`429` → 读取 `Retry-After` 显示「请 N 秒后再试」；`503` → 「邮件未配置」；其他 → 「发送失败，请稍后再试」。
- 结束后恢复按钮；不把响应内容写入页面。

- [ ] **Step 4: 运行测试确认通过**

Run: `go test ./relay -run TestWeb -v`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add relay/web/index.html relay/web_test.go
git commit -m "feat(relay): 登录页 admin token 邮件轮换按钮"
```

---

### Task 7: 文档

**Files:**
- Modify: `README.md`

- [ ] **Step 1: 更新 README**

- relay 配置示例增加 `auth.admin_token_file` 与 `mail` 段说明（465/587、密码文件 0600）。
- 仪表盘一节说明登录页按钮：每次点击轮换、邮件只发预设地址、旧 token 与所有 admin 会话立即失效、5 分钟冷却与每 IP 每小时 3 次。
- 安全提示：邮件是明文长期凭据；SMTP 密码建议专用账号/应用密码；邮箱被入侵等同 admin 被接管。
- 说明找回/兜底：服务器 `ada-relay` 或 root 可直接读取 `/var/lib/ada-relay/admin-token`。

- [ ] **Step 2: 检查无密钥**

Run: `grep -n "nsfocus\|smtp-password\|4swU" README.md relay.example.yaml docs/superpowers`
Expected: 只出现路径与占位符，无真实密码/收件地址。

- [ ] **Step 3: 提交**

```bash
git add README.md
git commit -m "docs(relay): admin token 邮件轮换说明"
```

---

### Task 8: 生产部署与真实验收

**Files:** 无仓库改动（运维操作）。

- [ ] **Step 1: 构建与备份**

```bash
GOOS=linux GOARCH=amd64 go build -trimpath -ldflags "-s -w" -o build/ada-relay-linux-amd64 ./relay
shasum -a 256 build/ada-relay-linux-amd64
```

服务器上备份 `/usr/local/bin/ada-relay` 与 `/etc/ada-relay/relay.yaml`（`.prev-<时间戳>`）。

- [ ] **Step 2: 迁移 admin token**

服务器执行（密码不在命令中）：
1. 从当前 yaml 读取 `admin_token` 值，写入 `/var/lib/ada-relay/admin-token`（0600，`ada-relay:ada-relay`）。
2. 从 yaml 删除 `admin_token:` 行，改为 `admin_token_file: /var/lib/ada-relay/admin-token`。
3. 校验：`grep -c admin_token` 只剩 file 键；masked 输出确认。

- [ ] **Step 3: 写入 SMTP 配置与密码文件**

1. 本地创建 0600 的 `smtp-password` 文件（内容为发信密码），`workbench upload` 到 `/root`，服务器 `install -m 600 -o ada-relay -g ada-relay` 到 `/etc/ada-relay/smtp-password`，删除上传副本。
2. yaml 增加 `mail:` 段（`smtp_host: mail.nsfocus.com`、`smtp_port: 465`、`username: liujin`、`password_file`、`settings_file: /var/lib/ada-relay/mail-settings.json`、`from`/`to` 为预设地址）。输出一律 masked。

- [ ] **Step 4: 部署与启动验证**

上传新二进制 → `install` → `systemctl restart ada-relay` → `systemctl is-active ada-relay`；`/` 200、未登录 `/api/machines` 401；旧 admin token 仍 200（迁移未改变 token）。

- [ ] **Step 5: 真实轮换验收**

1. 浏览器打开 `https://relay.zaowu.team/`，确认按钮可见；点击并确认。
2. 预设邮箱收到含新 token 的邮件（用户确认）。
3. 旧 token 访问 `/api/machines` → 401；服务器读取新 token 文件并在本机 curl → 200（只打印状态码）。
4. 重启 relay 后新 token 仍 200。
5. 5 分钟内再次点击 → 429。
6. 记录 zip/二进制 sha256、备份路径与验收结果，更新 README 进度（如需要）。

- [ ] **Step 6: 清理**

删除服务器上所有临时文件（上传的密码文件、迁移脚本），确认 `relay.yaml`、token 文件、密码文件均 0600，日志中无 token。

---

### Task 9: 邮件设置存储、发信接口与 API（扩展）

**Files:**
- Modify: `relay/config.go`, `relay/config_test.go`, `relay.example.yaml`
- Create: `relay/mailsettings.go`, `relay/mailsettings_test.go`
- Modify: `relay/mail.go`, `relay/mail_test.go`
- Modify: `relay/server.go`, `relay/admin.go`, `relay/main.go`, `relay/adminrotate_test.go`

**Interfaces:**
- Produces:
  - `MailConfig.SettingsFile string`（yaml `settings_file`）；mail 启用时必填。
  - `func loadMailSettings(path, fallbackFrom, fallbackTo string) (*mailSettingsStore, error)`
  - `func (s *mailSettingsStore) current() (from, to string)`
  - `func (s *mailSettingsStore) save(from, to string) error`
  - `func normalizeMailAddress(s string) (string, error)`
  - `mailSender.send(ctx context.Context, from, to, subject, body string) error`
  - `ServerDeps.MailSettings *mailSettingsStore`
  - `handleMailSettingsGet` / `handleMailSettingsPut`，路由 `GET/PUT /api/mail-settings`（adminAuth）。

- [ ] **Step 1: 写失败测试**

- `mailsettings_test.go`：`TestMailSettingsFallback`（文件缺失用 yaml 值）、
  `TestMailSettingsLoadsFile`、`TestMailSettingsRejectsLoosePermissions`、
  `TestMailSettingsSavePersists`（0600、重启加载一致）、
  `TestMailSettingsSaveFailureKeepsMemory`、`TestNormalizeMailAddress`
  （合法、空、含换行、显示名只留纯地址）。
- `config_test.go`：mail 启用但缺 `settings_file` → 报错；完整配置通过。
- `mail_test.go`：fake SMTP 断言 MAIL FROM / RCPT TO 来自 `send` 参数。
- `adminrotate_test.go`：fake mailer 新签名；`TestRotateUsesCurrentMailSettings`
  （保存新地址后轮换，mailer 收到新 from/to，正文仍含 token）。
- API 测试：`TestMailSettingsAPIAuth`（无 auth 401）、`TestMailSettingsAPIGetPut`
  （GET 默认值、PUT 后 GET 变化且文件 0600）、`TestMailSettingsAPIInvalid`（400）、
  `TestMailSettingsAPIDisabled`（mail/settings 为 nil → 503）、
  `TestMailSettingsAPIPersistFailure`（500）。

- [ ] **Step 2: 运行测试确认失败**

Run: `go test ./relay -run 'TestMailSettings|TestNormalizeMailAddress' -v`
Expected: FAIL（类型/接口不存在）。

- [ ] **Step 3: 实现**

- 配置：`MailConfig.SettingsFile`；`Validate()` 在 mail 启用时要求非空。
- `mailSettingsStore`：文件 JSON `{"version":1,"from":...,"to":...}`，0600；
  缺失回退 yaml 值；`save` 临时文件 + rename + 尽力目录 fsync，成功后更新内存。
- `normalizeMailAddress`：`net/mail.ParseAddress`，返回 `addr.Address`，
  空/含控制字符报错。
- `mail.go`：接口加 from/to 参数；`smtpSender.cfg` 去掉 from/to；
  `Mail`/`Rcpt`/`buildMailMessage` 使用参数。
- `server.go`：`ServerDeps` 加 `MailSettings`；`newServer` 保存字段。
- `admin.go`：轮换处理器在 mail/settings 任一为 nil 时 503，发信传
  `s.mailSettings.current()`；新增 GET/PUT 处理器与路由（adminAuth）。
  PUT 解码 `{from,to}`，400/503/500 语义按设计；成功 200 返回规范化值。
- `main.go`：`loadMailSettings(cfg.Mail.SettingsFile, cfg.Mail.From, cfg.Mail.To)` 注入。
- `relay.example.yaml`：mail 段增加 `settings_file`。

- [ ] **Step 4: 运行测试确认通过**

Run: `go test ./relay -run 'TestMailSettings|TestRotateAdminToken|TestSMTP|TestConfig' -v`
Expected: PASS。
Run: `go test -count=1 ./...`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add relay/config.go relay/config_test.go relay.example.yaml relay/mailsettings.go relay/mailsettings_test.go relay/mail.go relay/mail_test.go relay/server.go relay/admin.go relay/main.go relay/adminrotate_test.go
git commit -m "feat(relay): 发件/收件邮箱可配置的存储与 API"
```

---

### Task 10: 仪表盘邮件设置表单与文档（扩展）

**Files:**
- Modify: `relay/web/index.html`, `relay/web_test.go`, `README.md`

- [ ] **Step 1: 写失败测试**

`web_test.go`：页面包含 `id="mailSection"`、`id="mailFrom"`、`id="mailTo"`、
`id="mailSave"`；带 admin token 的 `GET /api/mail-settings` 在无 mail 的测试服务器上返回 503。

- [ ] **Step 2: 实现**

- 登录后显示「邮件设置」区：两个输入（发件邮箱 / 收件邮箱）、保存按钮、提示行。
- 登录成功时调用 `loadMailSettings()`：200 填充；503 显示「邮件未配置」并禁用。
- 保存：`PUT /api/mail-settings`，JSON `{from,to}`；成功提示「已保存」，用返回的
  规范化值更新输入；400/503/500 分别给出明确提示；不把响应外内容写入页面。
- README：`settings_file`、Web 修改 from/to 的语义与安全提示（发件地址需与
  SMTP 账号匹配；改地址需 admin）。

- [ ] **Step 3: 运行测试**

Run: `go test ./relay -run 'TestWeb' -v`
Expected: PASS。
Run: `go test -count=1 ./...`
Expected: PASS。

- [ ] **Step 4: 提交**

```bash
git add relay/web/index.html relay/web_test.go README.md
git commit -m "feat(relay): 仪表盘邮件设置表单与文档"
```

> 注：Task 8（生产部署）在 Task 9/10 完成并复审后执行；部署配置必须包含
> `mail.settings_file`，验收增加 Web 改地址与下一次轮换发往新地址。

## Self-Review 记录

- Spec §5.1 → Task 1；§5.2 → Task 2/5；§5.3 → Task 3；§5.4 → Task 4/5；§5.5 → Task 6；§6 安全 → Task 1/2/3/5/7；§7 测试 → 各任务测试与 Task 5 定向；§8 部署 → Task 8。
- 接口名在任务间一致：`adminTokenStore`、`mailSender`、`rotationLimiter`、`newServer`、`ServerDeps`。
- Review Focus 五行分别由 Task 2/5（落盘失败）、Task 4/5（并发）、Task 1/2（权限）、Task 4（Retry-After）、Task 5/6（未配置邮件）覆盖。
