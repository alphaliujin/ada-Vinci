package main

import (
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

// 测试用默认发件/收件地址（settings 文件缺失时作为 yaml 回退值）。
const (
	mailSettingsTestFrom = "relay@example.com"
	mailSettingsTestTo   = "admin@example.com"
)

// writeMailSettingsFileForTest 写入测试 settings 文件并固定权限（umask 影响 WriteFile）。
func writeMailSettingsFileForTest(t *testing.T, path, content string, perm os.FileMode) {
	t.Helper()
	if err := os.WriteFile(path, []byte(content), perm); err != nil {
		t.Fatalf("写入测试 settings 文件: %v", err)
	}
	if err := os.Chmod(path, perm); err != nil {
		t.Fatalf("chmod 测试 settings 文件: %v", err)
	}
}

// mailFallbackForTest 返回测试用 yaml 回退配置（SMTP 四要素 + from/to）。
func mailFallbackForTest() MailConfig {
	return MailConfig{
		SMTPHost: "mail.example.com", SMTPPort: 465, Username: "user",
		From: "relay@example.com", To: "admin@example.com",
	}
}

// mailSettingsForTest 在临时目录构造回退到测试配置的 store（文件不存在）。
func mailSettingsForTest(t *testing.T) *mailSettingsStore {
	t.Helper()
	st, err := loadMailSettings(filepath.Join(t.TempDir(), "mail-settings.json"), mailFallbackForTest())
	if err != nil {
		t.Fatalf("loadMailSettings: %v", err)
	}
	return st
}

// mailSettingsServer 构造注入 mail/settings 依赖的服务器（静态 admin token）。
func mailSettingsServer(t *testing.T, mail mailSender, settings *mailSettingsStore) *Server {
	t.Helper()
	return newServer(testConfig(), slog.New(slog.NewTextHandler(io.Discard, nil)), ServerDeps{
		Mail:         mail,
		MailSettings: settings,
		Now:          func() time.Time { return rotateTestNow },
	})
}

func TestMailSettingsFallback(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mail-settings.json")
	st, err := loadMailSettings(path, MailConfig{
		From: "Relay <relay@example.com>", To: "admin@example.com",
	})
	if err != nil {
		t.Fatalf("loadMailSettings: %v", err)
	}
	from, to := st.current()
	if from != "relay@example.com" || to != "admin@example.com" {
		t.Fatalf("current() = (%q, %q), want 回退 yaml 值（from 应规范化为纯地址）", from, to)
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("文件缺失时不应创建 settings 文件，stat err = %v", err)
	}
}

func TestMailSettingsLoadsFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mail-settings.json")
	writeMailSettingsFileForTest(t, path,
		`{"version":1,"from":"File From <file-from@example.com>","to":"file-to@example.com"}`, 0o600)
	st, err := loadMailSettings(path, MailConfig{From: "fallback-from@example.com", To: "fallback-to@example.com"})
	if err != nil {
		t.Fatalf("loadMailSettings: %v", err)
	}
	from, to := st.current()
	if from != "file-from@example.com" || to != "file-to@example.com" {
		t.Fatalf("current() = (%q, %q), want 文件值（from 应规范化为纯地址）", from, to)
	}
}

func TestMailSettingsLoadsV2File(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mail-settings.json")
	writeMailSettingsFileForTest(t, path,
		`{"version":2,"smtp_host":"smtp.example.com","smtp_port":587,"username":"u@example.com","password":"p@ss word","from":"f@example.com","to":"t@example.com"}`, 0o600)
	st, err := loadMailSettings(path, mailFallbackForTest())
	if err != nil {
		t.Fatalf("loadMailSettings: %v", err)
	}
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
	if err != nil {
		t.Fatalf("loadMailSettings: %v", err)
	}
	snap := st.snapshot()
	if snap.SMTPHost != "mail.example.com" || snap.SMTPPort != 465 || snap.Username != "user" {
		t.Fatalf("v1 应回退 yaml 的 SMTP 字段，snapshot = %+v", snap)
	}
	if snap.From != "file-from@example.com" || snap.To != "file-to@example.com" {
		t.Fatalf("from/to = %q/%q", snap.From, snap.To)
	}
	if snap.PasswordSet || snap.Configured {
		t.Fatalf("无密码时应未就绪，snapshot = %+v", snap)
	}
}

func TestMailSettingsPasswordPrefersFile(t *testing.T) {
	dir := t.TempDir()
	pwPath := filepath.Join(dir, "smtp-password")
	if err := os.WriteFile(pwPath, []byte("file-password\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	fallback := mailFallbackForTest()
	fallback.PasswordFile = pwPath
	path := filepath.Join(dir, "mail-settings.json")
	writeMailSettingsFileForTest(t, path,
		`{"version":2,"password":"settings-password","from":"f@example.com","to":"t@example.com"}`, 0o600)
	st, err := loadMailSettings(path, fallback)
	if err != nil {
		t.Fatalf("loadMailSettings: %v", err)
	}
	sender, _, _, err := st.mailer()
	if err != nil {
		t.Fatalf("settings 密码应让配置就绪: %v", err)
	}
	smtp, ok := sender.(*smtpSender)
	if !ok {
		t.Fatalf("sender 类型 = %T, want *smtpSender", sender)
	}
	if got := smtp.cfg.password; got != "settings-password" {
		t.Fatalf("password = %q, want 设置文件密码优先于 password_file（%q）", got, "file-password")
	}
}

func TestMailSettingsPasswordFallsBackToPasswordFile(t *testing.T) {
	dir := t.TempDir()
	pwPath := filepath.Join(dir, "smtp-password")
	if err := os.WriteFile(pwPath, []byte("file-password\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	fallback := mailFallbackForTest()
	fallback.PasswordFile = pwPath
	path := filepath.Join(dir, "mail-settings.json")
	writeMailSettingsFileForTest(t, path,
		`{"version":2,"from":"f@example.com","to":"t@example.com"}`, 0o600)
	st, err := loadMailSettings(path, fallback)
	if err != nil {
		t.Fatalf("loadMailSettings: %v", err)
	}
	if !st.snapshot().PasswordSet {
		t.Fatal("文件无密码时应回退 password_file")
	}
	if _, _, _, err := st.mailer(); err != nil {
		t.Fatalf("回退密码应让配置就绪: %v", err)
	}
}

func TestMailSettingsMissingPasswordFileFatal(t *testing.T) {
	fallback := mailFallbackForTest()
	fallback.PasswordFile = filepath.Join(t.TempDir(), "nope")
	_, err := loadMailSettings(filepath.Join(t.TempDir(), "mail-settings.json"), fallback)
	if err == nil {
		t.Fatal("配置了 password_file 但文件缺失应启动失败")
	}
}

func TestMailSettingsAllowsEmptyPassword(t *testing.T) {
	st, err := loadMailSettings(filepath.Join(t.TempDir(), "mail-settings.json"),
		MailConfig{From: "f@example.com", To: "t@example.com"})
	if err != nil {
		t.Fatalf("loadMailSettings: %v", err)
	}
	snap := st.snapshot()
	if snap.Configured || snap.PasswordSet {
		t.Fatalf("空密码不应就绪: %+v", snap)
	}
	if _, _, _, err := st.mailer(); !errors.Is(err, errMailNotConfigured) {
		t.Fatalf("mailer err = %v", err)
	}
}

func TestMailSettingsLoadsFileInvalid(t *testing.T) {
	cases := map[string]string{
		"非法 JSON":   `{`,
		"版本不符":      `{"version":3,"from":"a@example.com","to":"b@example.com"}`,
		"缺 version": `{"from":"a@example.com","to":"b@example.com"}`,
		"from 非法":   `{"version":1,"from":"not-an-email","to":"b@example.com"}`,
		"to 非法":     `{"version":1,"from":"a@example.com","to":"not-an-email"}`,
	}
	for name, content := range cases {
		t.Run(name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "mail-settings.json")
			writeMailSettingsFileForTest(t, path, content, 0o600)
			if _, err := loadMailSettings(path, MailConfig{From: "f@example.com", To: "t@example.com"}); err == nil {
				t.Fatal("非法 settings 文件应报错")
			}
		})
	}
}

func TestNormalizeSMTPFields(t *testing.T) {
	t.Run("host", func(t *testing.T) {
		if got, err := normalizeSMTPHost("  smtp.example.com  "); err != nil || got != "smtp.example.com" {
			t.Fatalf("normalizeSMTPHost = (%q, %v), want 去空白后的主机", got, err)
		}
		if got, err := normalizeSMTPHost(""); err != nil || got != "" {
			t.Fatalf("空主机应允许（未配置），得到 (%q, %v)", got, err)
		}
		if _, err := normalizeSMTPHost("bad host"); err == nil {
			t.Fatal("含空格的主机应报错")
		}
	})
	t.Run("username", func(t *testing.T) {
		if got, err := normalizeSMTPUsername(" u@example.com "); err != nil || got != "u@example.com" {
			t.Fatalf("normalizeSMTPUsername = (%q, %v)", got, err)
		}
		if got, err := normalizeSMTPUsername(""); err != nil || got != "" {
			t.Fatalf("空用户名应允许（未配置），得到 (%q, %v)", got, err)
		}
		if _, err := normalizeSMTPUsername("u\r\nBcc: evil"); err == nil {
			t.Fatal("含控制字符的用户名应报错")
		}
	})
	t.Run("port", func(t *testing.T) {
		for _, p := range []int{0, 465, 587} {
			if err := validateSMTPPort(p); err != nil {
				t.Fatalf("validateSMTPPort(%d) = %v, want nil", p, err)
			}
		}
		for _, p := range []int{25, 993, -1} {
			if err := validateSMTPPort(p); err == nil {
				t.Fatalf("validateSMTPPort(%d) 应报错", p)
			}
		}
	})
}

func TestMailSettingsRejectsLoosePermissions(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mail-settings.json")
	writeMailSettingsFileForTest(t, path,
		`{"version":1,"from":"a@example.com","to":"b@example.com"}`, 0o644)
	_, err := loadMailSettings(path, MailConfig{From: "f@example.com", To: "t@example.com"})
	if err == nil {
		t.Fatal("权限 0644 的 settings 文件应被拒绝")
	}
	if !strings.Contains(err.Error(), "chmod 600") {
		t.Fatalf("错误信息应提示 chmod 600，实际: %v", err)
	}
}

func TestMailSettingsSavePersists(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mail-settings.json")
	st, err := loadMailSettings(path, MailConfig{From: "old-from@example.com", To: "old-to@example.com"})
	if err != nil {
		t.Fatalf("loadMailSettings: %v", err)
	}
	if _, err := st.save(mailSettingsRequest{
		SMTPHost: "smtp.example.com", SMTPPort: 587, Username: "u@example.com", Password: "secret",
		From: "New From <new-from@example.com>", To: "new-to@example.com",
	}); err != nil {
		t.Fatalf("save: %v", err)
	}
	if from, to := st.current(); from != "new-from@example.com" || to != "new-to@example.com" {
		t.Fatalf("save 后 current() = (%q, %q), want 规范化新值", from, to)
	}

	info, err := os.Stat(path)
	if err != nil {
		t.Fatalf("stat settings 文件: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("settings 文件权限 = %04o, want 0600", perm)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("读取 settings 文件: %v", err)
	}
	var persisted struct {
		Version int    `json:"version"`
		From    string `json:"from"`
		To      string `json:"to"`
	}
	if err := json.Unmarshal(raw, &persisted); err != nil {
		t.Fatalf("settings 文件非合法 JSON: %v（%q）", err, string(raw))
	}
	if persisted.Version != 2 || persisted.From != "new-from@example.com" || persisted.To != "new-to@example.com" {
		t.Fatalf("落盘内容 = %+v, want version=2 且地址为纯地址", persisted)
	}

	// 模拟重启：从同一文件重新加载（回退值必须被文件覆盖）。
	st2, err := loadMailSettings(path, MailConfig{From: "ignored@example.com", To: "ignored@example.com"})
	if err != nil {
		t.Fatalf("重新 loadMailSettings: %v", err)
	}
	if from, to := st2.current(); from != "new-from@example.com" || to != "new-to@example.com" {
		t.Fatalf("重启后 current() = (%q, %q), want 持久化值", from, to)
	}
}

func TestMailSettingsSaveFailureKeepsMemory(t *testing.T) {
	// 父目录不存在：load 走回退，save 的临时文件创建必然失败。
	path := filepath.Join(t.TempDir(), "missing-dir", "mail-settings.json")
	st, err := loadMailSettings(path, MailConfig{From: "old-from@example.com", To: "old-to@example.com"})
	if err != nil {
		t.Fatalf("loadMailSettings: %v", err)
	}
	if _, err := st.save(mailSettingsRequest{
		SMTPHost: "smtp.example.com", SMTPPort: 587, Username: "u@example.com", Password: "secret",
		From: "new-from@example.com", To: "new-to@example.com",
	}); err == nil {
		t.Fatal("目录不存在时 save 应失败")
	}
	if from, to := st.current(); from != "old-from@example.com" || to != "old-to@example.com" {
		t.Fatalf("落盘失败后 current() = (%q, %q), want 保持旧值", from, to)
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("落盘失败后不应存在 settings 文件，stat err = %v", err)
	}
}

func TestMailSettingsSaveFullConfig(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mail-settings.json")
	st, err := loadMailSettings(path, MailConfig{})
	if err != nil {
		t.Fatalf("loadMailSettings: %v", err)
	}
	snap, err := st.save(mailSettingsRequest{
		SMTPHost: "smtp.example.com", SMTPPort: 587, Username: "u@example.com",
		Password: "p@ss word", From: "New <new-from@example.com>", To: "new-to@example.com",
	})
	if err != nil {
		t.Fatalf("save: %v", err)
	}
	if !snap.Configured || !snap.PasswordSet || snap.From != "new-from@example.com" || snap.SMTPPort != 587 {
		t.Fatalf("snapshot = %+v", snap)
	}
	raw, _ := os.ReadFile(path)
	var f mailSettingsFile
	if err := json.Unmarshal(raw, &f); err != nil {
		t.Fatal(err)
	}
	if f.Version != 2 || f.Password != "p@ss word" || f.SMTPHost != "smtp.example.com" {
		t.Fatalf("落盘 = %+v（密码必须原样保留）", f)
	}
}

func TestMailSettingsSaveEmptyPasswordKeepsExisting(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mail-settings.json")
	writeMailSettingsFileForTest(t, path,
		`{"version":2,"smtp_host":"h","smtp_port":465,"username":"u","password":"keep-me","from":"f@example.com","to":"t@example.com"}`, 0o600)
	st, err := loadMailSettings(path, MailConfig{})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.save(mailSettingsRequest{SMTPHost: "h2", SMTPPort: 465, Username: "u", Password: "", From: "f@example.com", To: "t@example.com"}); err != nil {
		t.Fatalf("save: %v", err)
	}
	raw, _ := os.ReadFile(path)
	if !strings.Contains(string(raw), `"password":"keep-me"`) {
		t.Fatalf("空密码应保持原值，落盘 = %s", raw)
	}
}

func TestMailSettingsSaveKeepsLatestPassword(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mail-settings.json")
	st, err := loadMailSettings(path, MailConfig{})
	if err != nil {
		t.Fatal(err)
	}
	// 两次带非空密码的保存：最近写入的密码必须同时出现在内存与磁盘。
	for _, pw := range []string{"first-secret", "second-secret"} {
		if _, err := st.save(mailSettingsRequest{
			SMTPHost: "h", SMTPPort: 465, Username: "u", Password: pw,
			From: "f@example.com", To: "t@example.com",
		}); err != nil {
			t.Fatalf("save(%q): %v", pw, err)
		}
	}
	if snap := st.snapshot(); !snap.PasswordSet {
		t.Fatalf("保存后应已设置密码: %+v", snap)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("读取 settings 文件: %v", err)
	}
	var f mailSettingsFile
	if err := json.Unmarshal(raw, &f); err != nil {
		t.Fatal(err)
	}
	if f.Password != "second-secret" {
		t.Fatalf("落盘密码 = %q, want 最近写入的 %q", f.Password, "second-secret")
	}
}

type recordingSenderFactory struct {
	mu   sync.Mutex
	cfgs []smtpMailConfig
}

func (f *recordingSenderFactory) make(c smtpMailConfig) mailSender {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.cfgs = append(f.cfgs, c)
	return &fakeMailer{}
}

func TestMailSettingsSaveRebuildsSender(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mail-settings.json")
	st, err := loadMailSettings(path, MailConfig{})
	if err != nil {
		t.Fatal(err)
	}
	f := &recordingSenderFactory{}
	st.factory = f.make
	_, err = st.save(mailSettingsRequest{SMTPHost: "new-host", SMTPPort: 465, Username: "u", Password: "p", From: "f@example.com", To: "t@example.com"})
	if err != nil {
		t.Fatalf("save: %v", err)
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if len(f.cfgs) != 1 || f.cfgs[0].host != "new-host" || f.cfgs[0].password != "p" {
		t.Fatalf("factory 收到 %+v", f.cfgs)
	}
}

func TestMailSettingsSaveRejectsInvalid(t *testing.T) {
	cases := map[string]mailSettingsRequest{
		"host 含空格": {SMTPHost: "bad host", SMTPPort: 465, Username: "u", Password: "p", From: "f@example.com", To: "t@example.com"},
		"端口非法":     {SMTPHost: "h", SMTPPort: 25, Username: "u", Password: "p", From: "f@example.com", To: "t@example.com"},
		"用户名空":     {SMTPHost: "h", SMTPPort: 465, Username: "", Password: "p", From: "f@example.com", To: "t@example.com"},
		"from 空":   {SMTPHost: "h", SMTPPort: 465, Username: "u", Password: "p", From: "", To: "t@example.com"},
		"to 非法":    {SMTPHost: "h", SMTPPort: 465, Username: "u", Password: "p", From: "f@example.com", To: "nope"},
	}
	for name, req := range cases {
		t.Run(name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "mail-settings.json")
			st, _ := loadMailSettings(path, MailConfig{From: "old@example.com", To: "old-to@example.com"})
			if _, err := st.save(req); err == nil {
				t.Fatal("应拒绝非法配置")
			}
			if from, to := st.current(); from != "old@example.com" || to != "old-to@example.com" {
				t.Fatalf("失败后内存被改动: %q/%q", from, to)
			}
			if _, err := os.Stat(path); !os.IsNotExist(err) {
				t.Fatal("失败后不应落盘")
			}
		})
	}
}

func TestNormalizeMailAddress(t *testing.T) {
	tests := []struct {
		name    string
		in      string
		want    string
		wantErr bool
	}{
		{"纯地址", "admin@example.com", "admin@example.com", false},
		{"显示名只留纯地址", "Admin <admin@example.com>", "admin@example.com", false},
		{"空", "", "", true},
		{"仅空白", "   ", "", true},
		{"含换行", "admin@example.com\n", "", true},
		{"含 CRLF 头注入", "a@example.com\r\nBcc: evil@example.com", "", true},
		{"非地址", "not-an-email", "", true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := normalizeMailAddress(tt.in)
			if tt.wantErr {
				if err == nil {
					t.Fatalf("normalizeMailAddress(%q) 应报错，得到 %q", tt.in, got)
				}
				return
			}
			if err != nil {
				t.Fatalf("normalizeMailAddress(%q): %v", tt.in, err)
			}
			if got != tt.want {
				t.Fatalf("normalizeMailAddress(%q) = %q, want %q", tt.in, got, tt.want)
			}
		})
	}
}

func TestMailSettingsAPIAuth(t *testing.T) {
	srv := mailSettingsServer(t, &fakeMailer{}, mailSettingsForTest(t))
	ts := rotateHTTP(t, srv)

	cases := []struct {
		method string
		body   string
	}{
		{http.MethodGet, ""},
		{http.MethodPut, `{"smtp_host":"h","smtp_port":465,"username":"u","password":"p","from":"a@example.com","to":"b@example.com"}`},
	}
	for _, tc := range cases {
		resp, body := httpReq(t, ts.URL, tc.method, "/api/mail-settings", "", nil, tc.body)
		if resp.StatusCode != http.StatusUnauthorized {
			t.Fatalf("%s 无鉴权 = %d, want 401（%s）", tc.method, resp.StatusCode, body)
		}
	}

	// Bearer admin token 可访问。
	resp, body := httpReq(t, ts.URL, http.MethodGet, "/api/mail-settings", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET 带 admin token = %d, want 200（%s）", resp.StatusCode, body)
	}
}

func TestMailSettingsAPIGetPut(t *testing.T) {
	settings := mailSettingsForTest(t)
	srv := mailSettingsServer(t, &fakeMailer{}, settings)
	ts := rotateHTTP(t, srv)

	// decodeSnapshot 断言响应不含 password 键且包含完整摘要字段。
	decodeSnapshot := func(body []byte) mailSnapshot {
		t.Helper()
		if strings.Contains(string(body), `"password":`) {
			t.Fatalf("响应不得包含 password 键: %s", body)
		}
		var keys map[string]json.RawMessage
		if err := json.Unmarshal(body, &keys); err != nil {
			t.Fatalf("响应非 JSON: %v（%q）", err, string(body))
		}
		for _, k := range []string{"smtp_host", "smtp_port", "username", "password_set", "configured", "from", "to"} {
			if _, ok := keys[k]; !ok {
				t.Fatalf("响应缺少 %q 键: %s", k, body)
			}
		}
		var snap mailSnapshot
		if err := json.Unmarshal(body, &snap); err != nil {
			t.Fatalf("响应非 mailSnapshot: %v（%q）", err, string(body))
		}
		return snap
	}

	// GET 默认值（settings 文件缺失 → yaml 回退值）；无密码。
	resp, body := httpReq(t, ts.URL, http.MethodGet, "/api/mail-settings", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET = %d, want 200（%s）", resp.StatusCode, body)
	}
	snap := decodeSnapshot(body)
	if snap.SMTPHost != "mail.example.com" || snap.SMTPPort != 465 || snap.Username != "user" ||
		snap.From != mailSettingsTestFrom || snap.To != mailSettingsTestTo ||
		snap.PasswordSet || snap.Configured {
		t.Fatalf("GET 默认值 = %+v", snap)
	}

	// PUT 完整字段：响应返回完整摘要且不含密码，地址被规范化（显示名剥离）。
	resp, body = httpReq(t, ts.URL, http.MethodPut, "/api/mail-settings", testAdminToken, nil,
		`{"smtp_host":"smtp.example.com","smtp_port":587,"username":"u@example.com","password":"secret","from":"Ops <ops@example.com>","to":"new-admin@example.com"}`)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("PUT = %d, want 200（%s）", resp.StatusCode, body)
	}
	snap = decodeSnapshot(body)
	if snap.SMTPHost != "smtp.example.com" || snap.SMTPPort != 587 || snap.Username != "u@example.com" ||
		snap.From != "ops@example.com" || snap.To != "new-admin@example.com" ||
		!snap.PasswordSet || !snap.Configured {
		t.Fatalf("PUT 响应 = %+v", snap)
	}

	// GET 反映变化。
	resp, body = httpReq(t, ts.URL, http.MethodGet, "/api/mail-settings", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("PUT 后 GET = %d, want 200（%s）", resp.StatusCode, body)
	}
	snap = decodeSnapshot(body)
	if snap.SMTPHost != "smtp.example.com" || snap.SMTPPort != 587 || snap.Username != "u@example.com" ||
		snap.From != "ops@example.com" || snap.To != "new-admin@example.com" || !snap.PasswordSet {
		t.Fatalf("PUT 后 GET = %+v", snap)
	}

	// 文件已落盘且 0600。
	info, err := os.Stat(settings.path)
	if err != nil {
		t.Fatalf("stat settings 文件: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("settings 文件权限 = %04o, want 0600", perm)
	}
}

func TestMailSettingsAPIInvalid(t *testing.T) {
	srv := mailSettingsServer(t, &fakeMailer{}, mailSettingsForTest(t))
	ts := rotateHTTP(t, srv)

	cases := map[string]string{
		"非法 JSON":  `{`,
		"host 为空":  `{"smtp_host":"","smtp_port":465,"username":"u","password":"p","from":"f@example.com","to":"t@example.com"}`,
		"host 含空格": `{"smtp_host":"bad host","smtp_port":465,"username":"u","password":"p","from":"f@example.com","to":"t@example.com"}`,
		"端口非法":     `{"smtp_host":"h","smtp_port":25,"username":"u","password":"p","from":"f@example.com","to":"t@example.com"}`,
		"用户名空":     `{"smtp_host":"h","smtp_port":465,"username":"","password":"p","from":"f@example.com","to":"t@example.com"}`,
		"from 为空":  `{"smtp_host":"h","smtp_port":465,"username":"u","password":"p","from":"","to":"t@example.com"}`,
		"to 非法":    `{"smtp_host":"h","smtp_port":465,"username":"u","password":"p","from":"f@example.com","to":"not-an-email"}`,
		"from 含换行": `{"smtp_host":"h","smtp_port":465,"username":"u","password":"p","from":"a@example.com\nBcc: evil@example.com","to":"t@example.com"}`,
	}
	for name, body := range cases {
		t.Run(name, func(t *testing.T) {
			resp, respBody := httpReq(t, ts.URL, http.MethodPut, "/api/mail-settings", testAdminToken, nil, body)
			if resp.StatusCode != http.StatusBadRequest {
				t.Fatalf("PUT 非法输入 = %d, want 400（%s）", resp.StatusCode, respBody)
			}
		})
	}

	// 非法请求不应改变当前值。
	resp, body := httpReq(t, ts.URL, http.MethodGet, "/api/mail-settings", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET = %d, want 200（%s）", resp.StatusCode, body)
	}
	var got mailSnapshot
	if err := json.Unmarshal(body, &got); err != nil {
		t.Fatalf("响应非 JSON: %v（%q）", err, string(body))
	}
	if got.SMTPHost != "mail.example.com" || got.SMTPPort != 465 || got.Username != "user" ||
		got.From != mailSettingsTestFrom || got.To != mailSettingsTestTo ||
		got.PasswordSet || got.Configured {
		t.Fatalf("非法 PUT 后 GET = %+v, want 保持默认值", got)
	}
}

func TestMailSettingsAPIEmptyPasswordKeeps(t *testing.T) {
	settings := mailSettingsForTest(t)
	srv := mailSettingsServer(t, &fakeMailer{}, settings)
	ts := rotateHTTP(t, srv)
	_, _ = httpReq(t, ts.URL, http.MethodPut, "/api/mail-settings", testAdminToken, nil,
		`{"smtp_host":"h","smtp_port":465,"username":"u","password":"first","from":"f@example.com","to":"t@example.com"}`)
	_, body := httpReq(t, ts.URL, http.MethodPut, "/api/mail-settings", testAdminToken, nil,
		`{"smtp_host":"h","smtp_port":465,"username":"u","password":"","from":"f@example.com","to":"t@example.com"}`)
	if strings.Contains(string(body), "first") || strings.Contains(string(body), `"password":`) {
		t.Fatalf("响应泄露密码或改动: %s", body)
	}
	_, getBody := httpReq(t, ts.URL, http.MethodGet, "/api/mail-settings", testAdminToken, nil, "")
	if !strings.Contains(string(getBody), `"password_set":true`) {
		t.Fatalf("密码应仍存在: %s", getBody)
	}
}

func TestMailSettingsAPIDisabled(t *testing.T) {
	cases := []struct {
		name string
		srv  *Server
	}{
		{"mail 与 settings 均缺失", mailSettingsServer(t, nil, nil)},
		{"mail 存在但 settings 缺失", mailSettingsServer(t, &fakeMailer{}, nil)},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			ts := rotateHTTP(t, tc.srv)
			resp, body := httpReq(t, ts.URL, http.MethodGet, "/api/mail-settings", testAdminToken, nil, "")
			if resp.StatusCode != http.StatusServiceUnavailable {
				t.Fatalf("GET = %d, want 503（%s）", resp.StatusCode, body)
			}
			resp, body = httpReq(t, ts.URL, http.MethodPut, "/api/mail-settings", testAdminToken, nil,
				`{"smtp_host":"h","smtp_port":465,"username":"u","password":"p","from":"a@example.com","to":"b@example.com"}`)
			if resp.StatusCode != http.StatusServiceUnavailable {
				t.Fatalf("PUT = %d, want 503（%s）", resp.StatusCode, body)
			}
		})
	}

	// 轮换接口同样要求在 mail 与 settings 任一缺失时返回 503。
	t.Run("settings 缺失时轮换 503", func(t *testing.T) {
		mail := &fakeMailer{}
		srv := mailSettingsServer(t, mail, nil)
		ts := rotateHTTP(t, srv)
		resp, body := httpReq(t, ts.URL, http.MethodPost, "/api/admin-token/rotate", "", nil, "")
		if resp.StatusCode != http.StatusServiceUnavailable {
			t.Fatalf("轮换 = %d, want 503（%s）", resp.StatusCode, body)
		}
		if calls, _, _, _, _ := mail.result(); calls != 0 {
			t.Fatalf("settings 缺失时不应发信，calls = %d", calls)
		}
	})
}

func TestMailSettingsAPIPersistFailure(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "settings-dir")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatalf("创建 settings 目录: %v", err)
	}
	settings, err := loadMailSettings(filepath.Join(dir, "mail-settings.json"), mailFallbackForTest())
	if err != nil {
		t.Fatalf("loadMailSettings: %v", err)
	}
	// 删除目录：原子落盘必然失败。
	if err := os.RemoveAll(dir); err != nil {
		t.Fatalf("删除 settings 目录: %v", err)
	}
	srv := mailSettingsServer(t, &fakeMailer{}, settings)
	ts := rotateHTTP(t, srv)

	resp, body := httpReq(t, ts.URL, http.MethodPut, "/api/mail-settings", testAdminToken, nil,
		`{"smtp_host":"h","smtp_port":465,"username":"u","password":"p","from":"new-from@example.com","to":"new-to@example.com"}`)
	if resp.StatusCode != http.StatusInternalServerError {
		t.Fatalf("落盘失败 PUT = %d, want 500（%s）", resp.StatusCode, body)
	}
	if from, to := settings.current(); from != mailSettingsTestFrom || to != mailSettingsTestTo {
		t.Fatalf("落盘失败后 current() = (%q, %q), want 保持旧值", from, to)
	}

	resp, body = httpReq(t, ts.URL, http.MethodGet, "/api/mail-settings", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET = %d, want 200（%s）", resp.StatusCode, body)
	}
	var got mailSnapshot
	if err := json.Unmarshal(body, &got); err != nil {
		t.Fatalf("响应非 JSON: %v（%q）", err, string(body))
	}
	if got.From != mailSettingsTestFrom || got.To != mailSettingsTestTo {
		t.Fatalf("落盘失败后 GET = (%q, %q), want 保持旧值", got.From, got.To)
	}
}

func TestMailSettingsTestSend(t *testing.T) {
	mail := &fakeMailer{}
	srv := mailSettingsServer(t, mail, mailSettingsForTest(t))
	ts := rotateHTTP(t, srv)
	// 先用 PUT 配好完整字段
	_, _ = httpReq(t, ts.URL, http.MethodPut, "/api/mail-settings", testAdminToken, nil,
		`{"smtp_host":"h","smtp_port":465,"username":"u","password":"p","from":"f@example.com","to":"t@example.com"}`)
	resp, body := httpReq(t, ts.URL, http.MethodPost, "/api/mail-settings/test", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("test send = %d (%s)", resp.StatusCode, body)
	}
	calls, from, to, subject, msg := mail.result()
	if calls != 1 || from != "f@example.com" || to != "t@example.com" || subject != "ada-relay 测试邮件" {
		t.Fatalf("mailer 调用 = %d %q %q %q", calls, from, to, subject)
	}
	if strings.Contains(msg, "token") || strings.Contains(msg, "令牌") {
		t.Fatalf("测试邮件不应含 token: %s", msg)
	}
}

func TestMailSettingsTestSendFailureGeneric(t *testing.T) {
	mail := &fakeMailer{err: errors.New("auth failed for p@ss word")}
	srv := mailSettingsServer(t, mail, mailSettingsForTest(t))
	ts := rotateHTTP(t, srv)
	_, _ = httpReq(t, ts.URL, http.MethodPut, "/api/mail-settings", testAdminToken, nil,
		`{"smtp_host":"h","smtp_port":465,"username":"u","password":"p@ss word","from":"f@example.com","to":"t@example.com"}`)
	resp, body := httpReq(t, ts.URL, http.MethodPost, "/api/mail-settings/test", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusBadGateway {
		t.Fatalf("= %d", resp.StatusCode)
	}
	if strings.Contains(string(body), "p@ss word") {
		t.Fatalf("响应泄露密码: %s", body)
	}
}

func TestMailSettingsTestSendUnconfigured(t *testing.T) {
	// settings store 存在但未配置（无密码），且不注入 ServerDeps.Mail：
	// 测试发送应走生产 mailer() 分支并返回 503。
	srv := mailSettingsServer(t, nil, mailSettingsForTest(t))
	ts := rotateHTTP(t, srv)
	resp, body := httpReq(t, ts.URL, http.MethodPost, "/api/mail-settings/test", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("未配置时测试发送 = %d, want 503（%s）", resp.StatusCode, body)
	}
}

func TestMailSettingsTestRequiresAdmin(t *testing.T) {
	srv := mailSettingsServer(t, &fakeMailer{}, mailSettingsForTest(t))
	ts := rotateHTTP(t, srv)
	resp, _ := httpReq(t, ts.URL, http.MethodPost, "/api/mail-settings/test", "", nil, "")
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("= %d", resp.StatusCode)
	}
}
