# SMTP 账号 Web 可配置实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 让 ada-relay 仪表盘完整配置 SMTP（主机、端口、账号、密码、发件、收件），保存即生效，并能发送测试邮件。

**Architecture:** 把 `mailSettingsStore` 从「只存 from/to」扩展为「完整邮件配置 + 发信器工厂」，settings 文件升到 v2；保存时先原子落盘、再在锁内替换内存与 sender。`relay.yaml` 的 `mail:` 降级为初始值/兜底；GET/PUT 与轮换统一按 store 是否存在判断邮件是否启用。

**Tech Stack:** Go 标准库（`net/smtp`、`net/mail`、`encoding/json`）、内嵌 HTML/原生 JS、现有测试工具。

**Spec:** `docs/superpowers/specs/2026-12-11-smtp-web-config-design.md`

## Global Constraints

- 仅 Go 标准库与现有依赖；不新增第三方包。
- `mail.settings_file` 必须 0600；原子写入（临时文件 + Sync + Rename + 尽力目录 fsync）。
- 密码明文只允许存在于 0600 设置文件/内存；任何 API 响应、页面 DOM、日志、错误文本不得包含密码。
- SMTP 端口只允许 465（隐式 TLS）与 587（STARTTLS）；最低 TLS 1.2。
- 三个邮件设置接口（GET/PUT/test）都必须挂 `adminAuth`。
- 测试邮件只能发到已保存的 `to`，请求方不能指定收件人。
- `ServerDeps.Mail` 仅作为测试注入覆盖；生产发信走 store 的 `mailer()`。
- 每个任务结束运行 `go test ./relay -run '<相关测试>' -v` 与 `go build ./...`，最终 `go test ./...` 全绿。

## Review Focus

1. **密码含空格/特殊字符**：保存后必须原样使用，不能被 trim 或改写（测试：`TestMailSettingsSaveFullConfig` 使用 `"p@ss word"`）。
2. **空密码且无 `password_file`**：保存成功但 `configured=false`；轮换/测试返回 503，不 panic（测试：`TestMailSettingsAllowsEmptyPassword`、`TestRotateUnconfiguredMail`）。
3. **v1 settings 文件 + yaml 无 SMTP**：relay 正常启动，页面可编辑，不因缺字段拒绝启动（测试：`TestMailSettingsLoadsLegacyV1File`、`TestConfigMailValidation` 的「只有 settings_file」）。
4. **非法 host/port/username**：PUT 返回 400，内存与磁盘都保持旧值（测试：`TestMailSettingsSaveRejectsInvalid`、`TestMailSettingsAPIInvalid`）。
5. **SMTP 错误含密码**：日志经 `maskPassword`，接口只返回通用错误（测试：`TestMailSettingsTestSendFailureGeneric`）。

---

### Task 1: 存储模型 v2、配置合并与就绪判定

**Files:**
- Modify: `relay/mailsettings.go`
- Modify: `relay/mail.go`（新增 `newSMTPSender`）
- Modify: `relay/mailsettings_test.go`（更新既有 load 测试与 helper）
- Modify: `relay/adminrotate_test.go`（helper 调用随签名更新）

**Interfaces:**
- Produces:
  - `const mailSettingsVersion = 2`、`const mailSettingsLegacyVersion = 1`
  - `type mailSettingsFile struct { Version int; SMTPHost string; SMTPPort int; Username, Password, From, To string }`（JSON 字段 `version/smtp_host/smtp_port/username/password/from/to`）
  - `type mailSettingsStore struct { path string; factory func(smtpMailConfig) mailSender; mu sync.RWMutex; from, to string; smtp smtpMailConfig; sender mailSender }`
  - `type mailSnapshot struct { SMTPHost string; SMTPPort int; Username, From, To string; PasswordSet, Configured bool }`（JSON 字段 `smtp_host/smtp_port/username/from/to/password_set/configured`）
  - `func loadMailSettings(path string, fallback MailConfig) (*mailSettingsStore, error)`
  - `func (s *mailSettingsStore) current() (from, to string)`
  - `func (s *mailSettingsStore) snapshot() mailSnapshot`
  - `func (s *mailSettingsStore) configured() bool`
  - `func (s *mailSettingsStore) mailer() (mailSender, string, string, error)`
  - `var errMailNotConfigured = errors.New("mail not configured")`
  - `func newSMTPSender(cfg smtpMailConfig) mailSender`
  - `func normalizeSMTPHost(s string) (string, error)`、`func normalizeSMTPUsername(s string) (string, error)`、`func validateSMTPPort(p int) error`（0 表示未配置，合法值 465/587）
  - `func resolveMailPassword(filePassword string, fallback MailConfig) (string, error)`

- [ ] **Step 1: 更新测试 helper 以适配新签名**

在 `relay/mailsettings_test.go` 中新增：

```go
func mailFallbackForTest() MailConfig {
	return MailConfig{
		SMTPHost: "mail.example.com", SMTPPort: 465, Username: "user",
		From: "relay@example.com", To: "admin@example.com",
	}
}
```

把 `mailSettingsForTest` 改为：

```go
func mailSettingsForTest(t *testing.T) *mailSettingsStore {
	t.Helper()
	st, err := loadMailSettings(filepath.Join(t.TempDir(), "mail-settings.json"), mailFallbackForTest())
	if err != nil {
		t.Fatalf("loadMailSettings: %v", err)
	}
	return st
}
```

把 `relay/adminrotate_test.go` 中 `rotateTestServer` 的注入保持为 `deps.MailSettings = mailSettingsForTest(t)`（无需其他改动）。把所有旧调用 `loadMailSettings(path, "f@example.com", "t@example.com")` 换成 `loadMailSettings(path, MailConfig{From: "f@example.com", To: "t@example.com"})`。

- [ ] **Step 2: 写新的失败测试**

在 `relay/mailsettings_test.go` 增加（补 `errors` import）：

```go
func TestMailSettingsLoadsV2File(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mail-settings.json")
	writeMailSettingsFileForTest(t, path,
		`{"version":2,"smtp_host":"smtp.example.com","smtp_port":587,"username":"u@example.com","password":"p@ss word","from":"f@example.com","to":"t@example.com"}`, 0o600)
	st, err := loadMailSettings(path, mailFallbackForTest())
	if err != nil { t.Fatalf("loadMailSettings: %v", err) }
	snap := st.snapshot()
	if snap.SMTPHost != "smtp.example.com" || snap.SMTPPort != 587 || snap.Username != "u@example.com" ||
		!snap.PasswordSet || !snap.Configured || snap.From != "f@example.com" || snap.To != "t@example.com" {
		t.Fatalf("snapshot = %+v", snap)
	}
	sender, from, to, err := st.mailer()
	if err != nil || sender == nil || from != "f@example.com" || to != "t@example.com" {
		t.Fatalf("mailer() = (%v,%q,%q,%v)", sender, from, to, err)
	}
}

func TestMailSettingsLoadsLegacyV1File(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mail-settings.json")
	writeMailSettingsFileForTest(t, path,
		`{"version":1,"from":"file-from@example.com","to":"file-to@example.com"}`, 0o600)
	st, err := loadMailSettings(path, mailFallbackForTest())
	if err != nil { t.Fatalf("loadMailSettings: %v", err) }
	snap := st.snapshot()
	if snap.SMTPHost != "mail.example.com" || snap.SMTPPort != 465 || snap.Username != "user" {
		t.Fatalf("v1 应回退 yaml 的 SMTP 字段，snapshot = %+v", snap)
	}
	if snap.From != "file-from@example.com" || snap.To != "file-to@example.com" { t.Fatalf("from/to = %q/%q", snap.From, snap.To) }
	if snap.PasswordSet || snap.Configured { t.Fatalf("无密码时应未就绪，snapshot = %+v", snap) }
}

func TestMailSettingsPasswordPrefersFile(t *testing.T) {
	dir := t.TempDir()
	pwPath := filepath.Join(dir, "smtp-password")
	if err := os.WriteFile(pwPath, []byte("file-password\n"), 0o600); err != nil { t.Fatal(err) }
	fallback := mailFallbackForTest()
	fallback.PasswordFile = pwPath
	path := filepath.Join(dir, "mail-settings.json")
	writeMailSettingsFileForTest(t, path,
		`{"version":2,"password":"settings-password","from":"f@example.com","to":"t@example.com"}`, 0o600)
	st, err := loadMailSettings(path, fallback)
	if err != nil { t.Fatalf("loadMailSettings: %v", err) }
	if _, _, _, err := st.mailer(); err != nil { t.Fatalf("settings 密码应让配置就绪: %v", err) }
}

func TestMailSettingsPasswordFallsBackToPasswordFile(t *testing.T) {
	dir := t.TempDir()
	pwPath := filepath.Join(dir, "smtp-password")
	if err := os.WriteFile(pwPath, []byte("file-password\n"), 0o600); err != nil { t.Fatal(err) }
	fallback := mailFallbackForTest()
	fallback.PasswordFile = pwPath
	path := filepath.Join(dir, "mail-settings.json")
	writeMailSettingsFileForTest(t, path,
		`{"version":2,"from":"f@example.com","to":"t@example.com"}`, 0o600)
	st, err := loadMailSettings(path, fallback)
	if err != nil { t.Fatalf("loadMailSettings: %v", err) }
	if !st.snapshot().PasswordSet { t.Fatal("文件无密码时应回退 password_file") }
	if _, _, _, err := st.mailer(); err != nil { t.Fatalf("回退密码应让配置就绪: %v", err) }
}

func TestMailSettingsMissingPasswordFileFatal(t *testing.T) {
	fallback := mailFallbackForTest()
	fallback.PasswordFile = filepath.Join(t.TempDir(), "nope")
	_, err := loadMailSettings(filepath.Join(t.TempDir(), "mail-settings.json"), fallback)
	if err == nil { t.Fatal("配置了 password_file 但文件缺失应启动失败") }
}

func TestMailSettingsAllowsEmptyPassword(t *testing.T) {
	st, err := loadMailSettings(filepath.Join(t.TempDir(), "mail-settings.json"), MailConfig{From: "f@example.com", To: "t@example.com"})
	if err != nil { t.Fatalf("loadMailSettings: %v", err) }
	snap := st.snapshot()
	if snap.Configured || snap.PasswordSet { t.Fatalf("空密码不应就绪: %+v", snap) }
	if _, _, _, err := st.mailer(); !errors.Is(err, errMailNotConfigured) { t.Fatalf("mailer err = %v", err) }
}
```

更新 `TestMailSettingsLoadsFileInvalid`：把 `"版本不符"` 内容改成 `{"version":3,...}`；新增一个 v2 合法文件不报错的子用例（或并入 `TestMailSettingsLoadsV2File`）。

- [ ] **Step 3: 运行测试确认失败**

Run: `go test ./relay -run 'TestMailSettingsLoads|TestMailSettingsPassword|TestMailSettingsMissingPassword|TestMailSettingsAllowsEmpty' -v`
Expected: 编译失败（`loadMailSettings` 参数数量不符 / `snapshot` 未定义）。

- [ ] **Step 4: 实现 store 新模型**

在 `relay/mailsettings.go`：

- 版本常量改为 2 与 legacy 1。
- `mailSettingsFile` 增加五个 SMTP 字段（`omitempty`）。
- `loadMailSettings`：
  1. 文件存在：0600 校验；按版本 1 或 2 解析；版本 1 时 SMTP 字段为空；其他版本报错并说明期望 2。
  2. 文件缺失：`from/to` 取 fallback（允许空），SMTP 字段全空。
  3. 逐字段合并：文件非空值优先，否则 fallback 的 `SMTPHost/SMTPPort/Username`。
  4. `password := resolveMailPassword(file.Password, fallback)`。
  5. 校验：`normalizeSMTPHost`、`normalizeSMTPUsername`（空值允许），`validateSMTPPort`（0 允许），`from/to` 非空时才 `normalizeMailAddress`。
  6. `configured = host!="" && port∈{465,587} && username!="" && password!="" && from!="" && to!=""`；configured 时 `sender = factory(smtpMailConfig{...})`，否则 nil。
- `resolveMailPassword`：filePassword 非空直接返回；否则 `fallback.PasswordFile != ""` 时调用现有 `readPasswordFile`；否则返回空。
- `snapshot()`/`configured()`/`mailer()` 按上表实现。`mailer()` 在未就绪时返回 `errMailNotConfigured`。
- `current()` 保留（加读锁）。

在 `relay/mail.go` 增加：

```go
func newSMTPSender(cfg smtpMailConfig) mailSender { return &smtpSender{cfg: cfg} }
```

（`loadMailSender` 保留给现有 `mail_test.go`，不改行为。）

- [ ] **Step 5: 运行测试确认通过**

Run: `go test ./relay -run 'TestMailSettings' -v`
Expected: PASS。若 `adminrotate_test.go` 编译失败，修正 helper 调用后重跑。

- [ ] **Step 6: 提交**

```bash
git add relay/mailsettings.go relay/mail.go relay/mailsettings_test.go relay/adminrotate_test.go
git commit -m "feat(relay): 邮件设置存储升级为完整 SMTP 配置（v2）"
```

---

### Task 2: 保存完整配置并热替换发信器

**Files:**
- Modify: `relay/mailsettings.go`
- Modify: `relay/mailsettings_test.go`

**Interfaces:**
- Consumes: Task 1 的 `mailSettingsStore`、`mailSnapshot`、`newSMTPSender`。
- Produces:
  - `type mailSettingsRequest struct { SMTPHost string; SMTPPort int; Username, Password, From, To string }`
  - `func (s *mailSettingsStore) save(req mailSettingsRequest) (mailSnapshot, error)`
  - `var errInvalidMailSettings = errors.New("invalid mail settings")`：校验失败的错误用 `fmt.Errorf("%w: ...", errInvalidMailSettings)` 包装，落盘错误原样返回。
  - 保存语义：`Password == ""` 保持原密码；否则替换。

- [ ] **Step 1: 写失败测试**

```go
func TestMailSettingsSaveFullConfig(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mail-settings.json")
	st, err := loadMailSettings(path, MailConfig{})
	if err != nil { t.Fatalf("loadMailSettings: %v", err) }
	snap, err := st.save(mailSettingsRequest{
		SMTPHost: "smtp.example.com", SMTPPort: 587, Username: "u@example.com",
		Password: "p@ss word", From: "New <new-from@example.com>", To: "new-to@example.com",
	})
	if err != nil { t.Fatalf("save: %v", err) }
	if !snap.Configured || !snap.PasswordSet || snap.From != "new-from@example.com" || snap.SMTPPort != 587 {
		t.Fatalf("snapshot = %+v", snap)
	}
	raw, _ := os.ReadFile(path)
	var f mailSettingsFile
	if err := json.Unmarshal(raw, &f); err != nil { t.Fatal(err) }
	if f.Version != 2 || f.Password != "p@ss word" || f.SMTPHost != "smtp.example.com" {
		t.Fatalf("落盘 = %+v（密码必须原样保留）", f)
	}
}

func TestMailSettingsSaveEmptyPasswordKeepsExisting(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mail-settings.json")
	writeMailSettingsFileForTest(t, path,
		`{"version":2,"smtp_host":"h","smtp_port":465,"username":"u","password":"keep-me","from":"f@example.com","to":"t@example.com"}`, 0o600)
	st, err := loadMailSettings(path, MailConfig{})
	if err != nil { t.Fatal(err) }
	if _, err := st.save(mailSettingsRequest{SMTPHost: "h2", SMTPPort: 465, Username: "u", Password: "", From: "f@example.com", To: "t@example.com"}); err != nil {
		t.Fatalf("save: %v", err)
	}
	raw, _ := os.ReadFile(path)
	if !strings.Contains(string(raw), `"password":"keep-me"`) { t.Fatalf("空密码应保持原值，落盘 = %s", raw) }
}

// 补 sync import。
type recordingSenderFactory struct {
	mu   sync.Mutex
	cfgs []smtpMailConfig
}

func (f *recordingSenderFactory) make(c smtpMailConfig) mailSender {
	f.mu.Lock(); defer f.mu.Unlock()
	f.cfgs = append(f.cfgs, c)
	return &fakeMailer{}
}

func TestMailSettingsSaveRebuildsSender(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mail-settings.json")
	st, err := loadMailSettings(path, MailConfig{})
	if err != nil { t.Fatal(err) }
	f := &recordingSenderFactory{}
	st.factory = f.make
	_, err = st.save(mailSettingsRequest{SMTPHost: "new-host", SMTPPort: 465, Username: "u", Password: "p", From: "f@example.com", To: "t@example.com"})
	if err != nil { t.Fatalf("save: %v", err) }
	f.mu.Lock(); defer f.mu.Unlock()
	if len(f.cfgs) != 1 || f.cfgs[0].host != "new-host" || f.cfgs[0].password != "p" {
		t.Fatalf("factory 收到 %+v", f.cfgs)
	}
}

func TestMailSettingsSaveRejectsInvalid(t *testing.T) {
	cases := map[string]mailSettingsRequest{
		"host 含空格": {SMTPHost: "bad host", SMTPPort: 465, Username: "u", Password: "p", From: "f@example.com", To: "t@example.com"},
		"端口非法":   {SMTPHost: "h", SMTPPort: 25, Username: "u", Password: "p", From: "f@example.com", To: "t@example.com"},
		"用户名空":   {SMTPHost: "h", SMTPPort: 465, Username: "", Password: "p", From: "f@example.com", To: "t@example.com"},
		"from 空":  {SMTPHost: "h", SMTPPort: 465, Username: "u", Password: "p", From: "", To: "t@example.com"},
		"to 非法":   {SMTPHost: "h", SMTPPort: 465, Username: "u", Password: "p", From: "f@example.com", To: "nope"},
	}
	for name, req := range cases {
		t.Run(name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "mail-settings.json")
			st, _ := loadMailSettings(path, MailConfig{From: "old@example.com", To: "old-to@example.com"})
			if _, err := st.save(req); err == nil { t.Fatal("应拒绝非法配置") }
			if from, to := st.current(); from != "old@example.com" || to != "old-to@example.com" {
				t.Fatalf("失败后内存被改动: %q/%q", from, to)
			}
			if _, err := os.Stat(path); !os.IsNotExist(err) { t.Fatal("失败后不应落盘") }
		})
	}
}
```

更新 `TestMailSettingsSavePersists` 与 `TestMailSettingsSaveFailureKeepsMemory` 使用 `save(mailSettingsRequest{...})`，并断言落盘 `version == 2`。

- [ ] **Step 2: 运行确认失败**

Run: `go test ./relay -run 'TestMailSettingsSave' -v`
Expected: FAIL（`save` 参数类型不符 / `mailSettingsRequest` 未定义）。

- [ ] **Step 3: 实现 `save`**

在 `relay/mailsettings.go`：
1. 规范化并校验：host/username 走 `normalizeSMTPHost`/`normalizeSMTPUsername` 且非空；port 必须 465/587；from/to 走 `normalizeMailAddress`（非空）。校验失败统一返回包装了 `errInvalidMailSettings` 的错误。
2. 读锁取当前密码：`req.Password == ""` 时沿用内存密码。
3. 构造 v2 `mailSettingsFile` → `writeMailSettingsFile`（复用现有原子写入）。
4. 落盘成功后加写锁更新 `from/to/smtp`，`configured` 为真时用 `factory(smtp)` 重建 sender，否则置 nil。
5. 返回新的 `snapshot()`。

- [ ] **Step 4: 运行确认通过**

Run: `go test ./relay -run 'TestMailSettingsSave|TestMailSettings' -v`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add relay/mailsettings.go relay/mailsettings_test.go
git commit -m "feat(relay): 邮件设置保存完整 SMTP 配置并热替换发信器"
```

---

### Task 3: 放宽配置校验并在 main 中接线

**Files:**
- Modify: `relay/config.go`
- Modify: `relay/config_test.go`
- Modify: `relay/main.go`

**Interfaces:**
- Consumes: Task 1 的 `loadMailSettings(path, MailConfig)`。
- Produces: `main` 在 `cfg.Mail.SettingsFile != ""` 时构造 store 并注入；不再调用 `loadMailSender`。

- [ ] **Step 1: 更新配置测试**

修改 `relay/config_test.go` 的 `TestConfigMailValidation`：
- 「只配置 smtp_host」期望错误 `settings_file`（不再要求 smtp_port）。
- 「缺 username」「缺 password_file」「缺 from」「缺 to」改为通过（`wantErr: ""`）。
- 保留「端口 25」「端口 2525」（带 settings_file）→ `smtp_port`。
- 保留「缺 settings_file」「from 非法」「to 非法」「有 mail 但无 admin_token_file」。
- 新增：

```go
{"只有 settings_file", validAdminTokenFileYAML + "\nmail:\n  settings_file: /var/lib/ada-relay/mail-settings.json\n", ""},
{"mail 空对象", validAdminTokenFileYAML + "\nmail: {}\n", ""},
{"host 含空格", strings.Replace(full465, "smtp_host: mail.example.com", "smtp_host: \"bad host\"", 1), "smtp_host"},
{"username 含控制字符", strings.Replace(full465, "username: user", "username: \"u\\nv\"", 1), "username"},
```

- [ ] **Step 2: 运行确认失败**

Run: `go test ./relay -run TestConfigMailValidation -v`
Expected: FAIL（旧实现仍要求 username/password_file/from/to）。

- [ ] **Step 3: 修改 `Config.Validate` 与 `main.go`**

`Validate` 中 mail 块：
- 保留：`mailSet` 且 `SettingsFile == ""` → 错误。
- 保留：port 非 0 时必须是 465/587。
- 保留：from/to 非空时必须 `normalizeMailAddress` 合法。
- 删除：`smtp_host`/`username`/`password_file`/`from`/`to` 的必填检查。
- 新增：`smtp_host` 非空时用 `normalizeSMTPHost` 校验；`username` 非空时用 `normalizeSMTPUsername` 校验。
- 保留：mail 需要 `auth.admin_token_file`。

`main.go`：

```go
var mailSettings *mailSettingsStore
if cfg.Mail.SettingsFile != "" {
	mailSettings, err = loadMailSettings(cfg.Mail.SettingsFile, cfg.Mail)
	if err != nil {
		return err
	}
}
```

删除 `loadMailSender(cfg.Mail)` 调用；`ServerDeps` 不再传 `Mail`。`loadMailSender` 保留在 `mail.go` 供测试使用。

- [ ] **Step 4: 运行确认通过**

Run: `go test ./relay -run TestConfig -v && go build ./...`
Expected: PASS 且构建成功。

- [ ] **Step 5: 提交**

```bash
git add relay/config.go relay/config_test.go relay/main.go
git commit -m "feat(relay): SMTP 字段改为可选初始值，main 接线完整邮件配置"
```

---

### Task 4: GET/PUT 接口扩展（密码只写不读回）

**Files:**
- Modify: `relay/admin.go:203-246`
- Modify: `relay/mailsettings_test.go`（API 测试）

**Interfaces:**
- Consumes: Task 1/2 的 `snapshot()`、`save()`。
- Produces:
  - `GET /api/mail-settings` → 200 `mailSnapshot`；`s.mailSettings == nil` → 503。
  - `PUT /api/mail-settings` 请求体 `{"smtp_host","smtp_port","username","password","from","to"}` → 200 `mailSnapshot`；400 非法；500 落盘失败；503 未启用。

- [ ] **Step 1: 更新/新增 API 测试**

- `TestMailSettingsAPIGetPut`：GET 断言响应含 `smtp_host/smtp_port/username/password_set/configured` 且**不含** `password` 键；PUT 发送完整字段后再次 GET 断言新值；PUT 的响应也不含密码。
- `TestMailSettingsAPIInvalid`：各非法字段 → 400。
- `TestMailSettingsAPIDisabled`：`s.mailSettings == nil` 时 GET/PUT → 503（沿用现有服务器构造）。
- 新增：

```go
func TestMailSettingsAPIEmptyPasswordKeeps(t *testing.T) {
	settings := mailSettingsForTest(t)
	srv := mailSettingsServer(t, &fakeMailer{}, settings)
	ts := rotateHTTP(t, srv)
	_, _ = httpReq(t, ts.URL, http.MethodPut, "/api/mail-settings", testAdminToken, nil,
		`{"smtp_host":"h","smtp_port":465,"username":"u","password":"first","from":"f@example.com","to":"t@example.com"}`)
	_, body := httpReq(t, ts.URL, http.MethodPut, "/api/mail-settings", testAdminToken, nil,
		`{"smtp_host":"h","smtp_port":465,"username":"u","password":"","from":"f@example.com","to":"t@example.com"}`)
	if strings.Contains(body, "first") || strings.Contains(body, "password\":") {
		t.Fatalf("响应泄露密码或改动: %s", body)
	}
	_, getBody := httpReq(t, ts.URL, http.MethodGet, "/api/mail-settings", testAdminToken, nil, "")
	if !strings.Contains(getBody, `"password_set":true`) { t.Fatalf("密码应仍存在: %s", getBody) }
}
```

- [ ] **Step 2: 运行确认失败**

Run: `go test ./relay -run 'TestMailSettingsAPI' -v`
Expected: FAIL（GET 不返回 SMTP 字段/密码键检查失败）。

- [ ] **Step 3: 实现 handlers**

- `handleMailSettingsGet`：`if s.mailSettings == nil` → 503；`writeJSON(w, 200, s.mailSettings.snapshot())`。
- `handleMailSettingsPut`：同上 gate；解析六个字段到 `mailSettingsRequest`；`snap, err := s.mailSettings.save(req)`；用 `errors.Is(err, errInvalidMailSettings)` 判 400，其余非 nil 错误判 500（落盘失败）；成功 200 返回 `snap`。
- 日志只记录字段名与来源 IP，不记录密码。

- [ ] **Step 4: 运行确认通过**

Run: `go test ./relay -run 'TestMailSettingsAPI' -v`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add relay/admin.go relay/mailsettings.go relay/mailsettings_test.go
git commit -m "feat(relay): 邮件设置 API 支持完整 SMTP 配置，密码只写不读回"
```

---

### Task 5: 轮换处理器改用 store 发信器

**Files:**
- Modify: `relay/admin.go:151-201`
- Modify: `relay/adminrotate_test.go`

**Interfaces:**
- Consumes: `s.mailSettings.mailer()`、`errMailNotConfigured`。
- Produces: 轮换在 `s.mailSettings == nil` 或不可用时 503；注入 `s.mail` 时优先使用（测试）。

- [ ] **Step 1: 写失败测试**

```go
func TestRotateUnconfiguredMail(t *testing.T) {
	settings, err := loadMailSettings(filepath.Join(t.TempDir(), "mail-settings.json"), MailConfig{From: "f@example.com", To: "t@example.com"})
	if err != nil { t.Fatal(err) }
	srv := newServer(testConfig(), slog.New(slog.NewTextHandler(io.Discard, nil)), ServerDeps{
		MailSettings: settings, Now: func() time.Time { return rotateTestNow },
	})
	ts := rotateHTTP(t, srv)
	resp, body := httpReq(t, ts.URL, http.MethodPost, "/api/admin-token/rotate", "", nil, "")
	if resp.StatusCode != http.StatusServiceUnavailable { t.Fatalf("rotate = %d, want 503 (%s)", resp.StatusCode, body) }
}
```

再新增 `TestRotateUsesSavedConfig`：

```go
func TestRotateUsesSavedConfig(t *testing.T) {
	settings, err := loadMailSettings(filepath.Join(t.TempDir(), "mail-settings.json"), MailConfig{})
	if err != nil { t.Fatal(err) }
	mail := &fakeMailer{}
	settings.factory = func(smtpMailConfig) mailSender { return mail }
	srv := newServer(testConfig(), slog.New(slog.NewTextHandler(io.Discard, nil)), ServerDeps{
		MailSettings: settings, Now: func() time.Time { return rotateTestNow },
	})
	ts := rotateHTTP(t, srv)
	_, _ = httpReq(t, ts.URL, http.MethodPut, "/api/mail-settings", testAdminToken, nil,
		`{"smtp_host":"h","smtp_port":465,"username":"u","password":"p","from":"from@example.com","to":"to@example.com"}`)
	resp, body := httpReq(t, ts.URL, http.MethodPost, "/api/admin-token/rotate", "", nil, "")
	if resp.StatusCode != http.StatusNoContent { t.Fatalf("rotate = %d (%s)", resp.StatusCode, body) }
	calls, from, to, _, msg := mail.result()
	if calls != 1 || from != "from@example.com" || to != "to@example.com" || !rotateTokenRe.MatchString(msg) {
		t.Fatalf("mailer = %d %q %q", calls, from, to)
	}
}
```

- [ ] **Step 2: 运行确认失败**

Run: `go test ./relay -run 'TestRotateUnconfiguredMail|TestRotateUses' -v`
Expected: FAIL（当前 gate 要求 `s.mail != nil`，生产路径 503）。

- [ ] **Step 3: 修改轮换处理器**

```go
if s.mailSettings == nil {
	... 503 mail not configured ...
}
var sender mailSender
var from, to string
if s.mail != nil {
	sender = s.mail
	from, to = s.mailSettings.current()
} else {
	var err error
	sender, from, to, err = s.mailSettings.mailer()
	if err != nil {
		... 503 ...
	}
}
```

其余生成 token/发信/落盘/清会话逻辑不变。

- [ ] **Step 4: 运行确认通过**

Run: `go test ./relay -run 'TestRotate|TestAdminToken' -v`
Expected: PASS（含现有全部轮换测试）。

- [ ] **Step 5: 提交**

```bash
git add relay/admin.go relay/adminrotate_test.go
git commit -m "feat(relay): 轮换发信改用可热替换的邮件配置"
```

---

### Task 6: 测试发送接口

**Files:**
- Modify: `relay/admin.go`（新增 handler 与路由）
- Modify: `relay/mailsettings_test.go`
- Modify: `relay/web_test.go`（如路由列表断言需要）

**Interfaces:**
- Produces: `POST /api/mail-settings/test` → 200 / 502 / 503 / 401；固定主题 `ada-relay 测试邮件`。
- `func (s *Server) handleMailSettingsTest(w http.ResponseWriter, r *http.Request)`

- [ ] **Step 1: 写失败测试**

```go
func TestMailSettingsTestSend(t *testing.T) {
	mail := &fakeMailer{}
	srv := mailSettingsServer(t, mail, mailSettingsForTest(t))
	ts := rotateHTTP(t, srv)
	// 先用 PUT 配好完整字段
	_, _ = httpReq(t, ts.URL, http.MethodPut, "/api/mail-settings", testAdminToken, nil,
		`{"smtp_host":"h","smtp_port":465,"username":"u","password":"p","from":"f@example.com","to":"t@example.com"}`)
	resp, body := httpReq(t, ts.URL, http.MethodPost, "/api/mail-settings/test", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusOK { t.Fatalf("test send = %d (%s)", resp.StatusCode, body) }
	calls, from, to, subject, msg := mail.result()
	if calls != 1 || from != "f@example.com" || to != "t@example.com" || subject != "ada-relay 测试邮件" {
		t.Fatalf("mailer 调用 = %d %q %q %q", calls, from, to, subject)
	}
	if strings.Contains(msg, "token") || strings.Contains(msg, "令牌") { t.Fatalf("测试邮件不应含 token: %s", msg) }
}

func TestMailSettingsTestSendFailureGeneric(t *testing.T) {
	mail := &fakeMailer{err: errors.New("auth failed for p@ss word")}
	srv := mailSettingsServer(t, mail, mailSettingsForTest(t))
	ts := rotateHTTP(t, srv)
	_, _ = httpReq(t, ts.URL, http.MethodPut, "/api/mail-settings", testAdminToken, nil,
		`{"smtp_host":"h","smtp_port":465,"username":"u","password":"p@ss word","from":"f@example.com","to":"t@example.com"}`)
	resp, body := httpReq(t, ts.URL, http.MethodPost, "/api/mail-settings/test", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusBadGateway { t.Fatalf("= %d", resp.StatusCode) }
	if strings.Contains(body, "p@ss word") { t.Fatalf("响应泄露密码: %s", body) }
}

func TestMailSettingsTestRequiresAdmin(t *testing.T) {
	srv := mailSettingsServer(t, &fakeMailer{}, mailSettingsForTest(t))
	ts := rotateHTTP(t, srv)
	resp, _ := httpReq(t, ts.URL, http.MethodPost, "/api/mail-settings/test", "", nil, "")
	if resp.StatusCode != http.StatusUnauthorized { t.Fatalf("= %d", resp.StatusCode) }
}
```

- [ ] **Step 2: 运行确认失败**

Run: `go test ./relay -run 'TestMailSettingsTest' -v`
Expected: FAIL（404 / 路由未定义）。

- [ ] **Step 3: 实现接口**

- 路由：`mux.HandleFunc("POST /api/mail-settings/test", s.adminAuth(s.handleMailSettingsTest))`。
- handler：
  1. `s.mailSettings == nil` → 503。
  2. 选择 sender/from/to（与轮换相同的 override 逻辑）；不可用 → 503。
  3. `ctx` 用 `mailTotalTimeout`；主题固定 `ada-relay 测试邮件`；正文固定说明文本（不含 token）。
  4. 失败：日志 `s.log.Warn("测试邮件发送失败", "err", err)`（真实 `smtpSender` 已用 `maskPassword` 脱敏）→ 502 `{"error":"mail send failed"}`，响应体不含错误原文。
  5. 成功：200 `{"ok":true}`。

- [ ] **Step 4: 运行确认通过**

Run: `go test ./relay -run 'TestMailSettingsTest|TestWeb' -v`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add relay/admin.go relay/mailsettings_test.go relay/web_test.go
git commit -m "feat(relay): 仪表盘测试邮件接口"
```

---

### Task 7: 仪表盘表单

**Files:**
- Modify: `relay/web/index.html:53-61, 164-190, 280-315`
- Modify: `relay/web_test.go:116-138`

**Interfaces:**
- Consumes: GET/PUT/test 三个接口。
- Produces: 元素 `mailHost`、`mailPort`（select 465/587）、`mailUser`、`mailPass`、`mailFrom`、`mailTo`、`mailSave`、`mailTest`、`mailHint`。

- [ ] **Step 1: 更新 Web 测试（失败）**

`TestWebMailSettings` 断言页面含：

```go
`id="mailHost"`, `id="mailPort"`, `id="mailUser"`, `id="mailPass"`,
`id="mailFrom"`, `id="mailTo"`, `id="mailSave"`, `id="mailTest"`,
"SMTP 主机", "发送测试邮件",
```

- [ ] **Step 2: 运行确认失败**

Run: `go test ./relay -run TestWebMailSettings -v`
Expected: FAIL。

- [ ] **Step 3: 实现表单与 JS**

- HTML：在 `mailSection` 内按设计 §5.6 排布输入；密码框 `type="password"`，placeholder 由 `password_set` 决定。
- `loadMailSettings`：填充六个字段；`password` 始终留空；`configured=false` 时 hint 提示「请补全 SMTP 配置」。
- `mailSave`：PUT 六个字段；成功后清空密码框并提示「已保存，下一次发信即生效」；400/503/500 分别提示。
- `mailTest`：POST；期间禁用按钮；200「测试邮件已发送到收件邮箱」；502「发送失败，请检查 SMTP 配置」。
- 不把 `password_set` 之外的密码相关值写入 DOM。

- [ ] **Step 4: 运行确认通过**

Run: `go test ./relay -run 'TestWeb' -v`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add relay/web/index.html relay/web_test.go
git commit -m "feat(relay): 仪表盘 SMTP 完整配置表单与测试发送按钮"
```

---

### Task 8: 示例配置、文档与全量验证

**Files:**
- Modify: `relay.example.yaml:28-38`
- Modify: `README.md:280-320`
- Modify: `docs/superpowers/specs/2026-12-11-smtp-web-config-design.md`（状态改为已批准/已实现，可选）

- [ ] **Step 1: 更新示例与 README**

`relay.example.yaml` 的 `mail:` 注释说明：所有字段都是初始值/兜底，Web 保存后以 `settings_file` 为准；`password_file` 可省略；`settings_file` 是启用邮件管理的开关。

README「管理员令牌轮换与邮件找回」段落补充：
- 仪表盘可配置 SMTP 主机/端口/账号/密码/发件/收件，保存即生效；
- 密码只写不读回，留空保持不变；
- 「发送测试邮件」验证配置；
- 部署只需在 yaml 保留 `mail.settings_file`（其余可全留空），或保留现有配置作为初始值。

- [ ] **Step 2: 全量验证**

```bash
gofmt -l relay internal
go build ./...
go test ./...
```

Expected: `gofmt -l` 无输出；构建成功；全部测试 PASS。

- [ ] **Step 3: 提交**

```bash
git add relay.example.yaml README.md docs/superpowers/specs/2026-12-11-smtp-web-config-design.md
git commit -m "docs(relay): SMTP Web 配置说明与示例"
```

---

## Self-Review 记录

- 规格 §5.1–§5.7 均有对应任务（存储/保存/校验/API/轮换/测试/UI）。
- 评审提出的 5 个歧义已写回规格：密码读取顺序、空 from/to、store 启用判定、`configured` 含 from/to、测试接口复用 `s.mail` 覆盖。
- 类型名在任务间一致：`mailSettingsStore`、`mailSnapshot`、`mailSettingsRequest`、`errMailNotConfigured`、`newSMTPSender`。
- 每类 Review Focus 输入都有对应测试：密码含空格（Task 2/4）、空密码（Task 1/5）、v1 迁移（Task 1/3）、非法字段（Task 2/4）、错误脱敏（Task 6）。
