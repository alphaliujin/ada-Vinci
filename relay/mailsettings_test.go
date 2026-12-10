package main

import (
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"strings"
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

// mailSettingsForTest 在临时目录构造回退到测试地址的 store（文件不存在）。
func mailSettingsForTest(t *testing.T) *mailSettingsStore {
	t.Helper()
	st, err := loadMailSettings(filepath.Join(t.TempDir(), "mail-settings.json"),
		mailSettingsTestFrom, mailSettingsTestTo)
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
	st, err := loadMailSettings(path, "Relay <relay@example.com>", "admin@example.com")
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
	st, err := loadMailSettings(path, "fallback-from@example.com", "fallback-to@example.com")
	if err != nil {
		t.Fatalf("loadMailSettings: %v", err)
	}
	from, to := st.current()
	if from != "file-from@example.com" || to != "file-to@example.com" {
		t.Fatalf("current() = (%q, %q), want 文件值（from 应规范化为纯地址）", from, to)
	}
}

func TestMailSettingsLoadsFileInvalid(t *testing.T) {
	cases := map[string]string{
		"非法 JSON":   `{`,
		"版本不符":      `{"version":2,"from":"a@example.com","to":"b@example.com"}`,
		"缺 version": `{"from":"a@example.com","to":"b@example.com"}`,
		"from 缺失":   `{"version":1,"to":"b@example.com"}`,
		"to 非法":     `{"version":1,"from":"a@example.com","to":"not-an-email"}`,
	}
	for name, content := range cases {
		t.Run(name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "mail-settings.json")
			writeMailSettingsFileForTest(t, path, content, 0o600)
			if _, err := loadMailSettings(path, "f@example.com", "t@example.com"); err == nil {
				t.Fatal("非法 settings 文件应报错")
			}
		})
	}
}

func TestMailSettingsRejectsLoosePermissions(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mail-settings.json")
	writeMailSettingsFileForTest(t, path,
		`{"version":1,"from":"a@example.com","to":"b@example.com"}`, 0o644)
	_, err := loadMailSettings(path, "f@example.com", "t@example.com")
	if err == nil {
		t.Fatal("权限 0644 的 settings 文件应被拒绝")
	}
	if !strings.Contains(err.Error(), "chmod 600") {
		t.Fatalf("错误信息应提示 chmod 600，实际: %v", err)
	}
}

func TestMailSettingsSavePersists(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mail-settings.json")
	st, err := loadMailSettings(path, "old-from@example.com", "old-to@example.com")
	if err != nil {
		t.Fatalf("loadMailSettings: %v", err)
	}
	if err := st.save("New From <new-from@example.com>", "new-to@example.com"); err != nil {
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
	if persisted.Version != 1 || persisted.From != "new-from@example.com" || persisted.To != "new-to@example.com" {
		t.Fatalf("落盘内容 = %+v, want version=1 且地址为纯地址", persisted)
	}

	// 模拟重启：从同一文件重新加载（回退值必须被文件覆盖）。
	st2, err := loadMailSettings(path, "ignored@example.com", "ignored@example.com")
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
	st, err := loadMailSettings(path, "old-from@example.com", "old-to@example.com")
	if err != nil {
		t.Fatalf("loadMailSettings: %v", err)
	}
	if err := st.save("new-from@example.com", "new-to@example.com"); err == nil {
		t.Fatal("目录不存在时 save 应失败")
	}
	if from, to := st.current(); from != "old-from@example.com" || to != "old-to@example.com" {
		t.Fatalf("落盘失败后 current() = (%q, %q), want 保持旧值", from, to)
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("落盘失败后不应存在 settings 文件，stat err = %v", err)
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
		{http.MethodPut, `{"from":"a@example.com","to":"b@example.com"}`},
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

	decode := func(body []byte) (from, to string) {
		t.Helper()
		var got struct {
			From string `json:"from"`
			To   string `json:"to"`
		}
		if err := json.Unmarshal(body, &got); err != nil {
			t.Fatalf("响应非 JSON: %v（%q）", err, string(body))
		}
		return got.From, got.To
	}

	// GET 默认值（settings 文件缺失 → yaml 回退值）。
	resp, body := httpReq(t, ts.URL, http.MethodGet, "/api/mail-settings", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET = %d, want 200（%s）", resp.StatusCode, body)
	}
	if from, to := decode(body); from != mailSettingsTestFrom || to != mailSettingsTestTo {
		t.Fatalf("GET 默认值 = (%q, %q), want (%q, %q)", from, to, mailSettingsTestFrom, mailSettingsTestTo)
	}

	// PUT 返回规范化值（显示名被剥离）。
	resp, body = httpReq(t, ts.URL, http.MethodPut, "/api/mail-settings", testAdminToken, nil,
		`{"from":"Ops <ops@example.com>","to":"new-admin@example.com"}`)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("PUT = %d, want 200（%s）", resp.StatusCode, body)
	}
	if from, to := decode(body); from != "ops@example.com" || to != "new-admin@example.com" {
		t.Fatalf("PUT 响应 = (%q, %q), want 规范化值", from, to)
	}

	// GET 反映变化。
	resp, body = httpReq(t, ts.URL, http.MethodGet, "/api/mail-settings", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("PUT 后 GET = %d, want 200（%s）", resp.StatusCode, body)
	}
	if from, to := decode(body); from != "ops@example.com" || to != "new-admin@example.com" {
		t.Fatalf("PUT 后 GET = (%q, %q), want 新值", from, to)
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
		"from 为空":  `{"from":"","to":"b@example.com"}`,
		"to 非法":    `{"from":"a@example.com","to":"not-an-email"}`,
		"from 含换行": `{"from":"a@example.com\nBcc: evil@example.com","to":"b@example.com"}`,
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
	var got struct {
		From string `json:"from"`
		To   string `json:"to"`
	}
	if err := json.Unmarshal(body, &got); err != nil {
		t.Fatalf("响应非 JSON: %v（%q）", err, string(body))
	}
	if got.From != mailSettingsTestFrom || got.To != mailSettingsTestTo {
		t.Fatalf("非法 PUT 后 GET = (%q, %q), want 保持默认值", got.From, got.To)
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
				`{"from":"a@example.com","to":"b@example.com"}`)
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
	settings, err := loadMailSettings(filepath.Join(dir, "mail-settings.json"),
		mailSettingsTestFrom, mailSettingsTestTo)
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
		`{"from":"new-from@example.com","to":"new-to@example.com"}`)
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
	var got struct {
		From string `json:"from"`
		To   string `json:"to"`
	}
	if err := json.Unmarshal(body, &got); err != nil {
		t.Fatalf("响应非 JSON: %v（%q）", err, string(body))
	}
	if got.From != mailSettingsTestFrom || got.To != mailSettingsTestTo {
		t.Fatalf("落盘失败后 GET = (%q, %q), want 保持旧值", got.From, got.To)
	}
}
