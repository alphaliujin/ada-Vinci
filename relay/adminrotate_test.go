package main

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"
)

// rotateTestNow 固定处理器时钟：邮件正文时间与限流冷却均可精确断言。
var rotateTestNow = time.Date(2026, 12, 10, 12, 34, 56, 0, time.UTC)

// rotateTokenRe 从邮件正文提取 64 位十六进制 token。
var rotateTokenRe = regexp.MustCompile(`[0-9a-f]{64}`)

// fakeMailer 记录 send 调用；gate 非 nil 时阻塞至关闭（并发测试用），
// started 非 nil 时进入 send 即非阻塞通知（同步并发时序用）。
type fakeMailer struct {
	mu      sync.Mutex
	calls   int
	from    string
	to      string
	subject string
	body    string
	err     error

	gate    <-chan struct{}
	started chan struct{}
}

func (f *fakeMailer) send(_ context.Context, from, to, subject, body string) error {
	if f.started != nil {
		select {
		case f.started <- struct{}{}:
		default:
		}
	}
	if f.gate != nil {
		<-f.gate
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls++
	f.from = from
	f.to = to
	f.subject = subject
	f.body = body
	return f.err
}

// result 读取调用记录（并发安全）。
func (f *fakeMailer) result() (calls int, from, to, subject, body string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.calls, f.from, f.to, f.subject, f.body
}

// rotateTestServer 构造文件 token store（初值 testAdminToken）与注入依赖的服务器。
func rotateTestServer(t *testing.T, mail mailSender) (*Server, *adminTokenStore, string) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "admin-token")
	if err := os.WriteFile(path, []byte(testAdminToken), 0o600); err != nil {
		t.Fatalf("写入测试 token 文件: %v", err)
	}
	store, err := loadAdminTokenStore(AuthConfig{AdminTokenFile: path})
	if err != nil {
		t.Fatalf("loadAdminTokenStore: %v", err)
	}
	cfg := testConfig()
	cfg.Auth.AdminToken = ""
	cfg.Auth.AdminTokenFile = path
	deps := ServerDeps{AdminTokens: store, Now: func() time.Time { return rotateTestNow }}
	if mail != nil {
		deps.Mail = mail
		// 轮换发信要求 mail 与 mailSettings 同时存在；注入回退到测试地址的 store。
		deps.MailSettings = mailSettingsForTest(t)
	}
	srv := newServer(cfg, slog.New(slog.NewTextHandler(io.Discard, nil)), deps)
	return srv, store, path
}

// rotateHTTP 在 srv 的管理面处理器上起测试 HTTP 服务器。
func rotateHTTP(t *testing.T, srv *Server) *httptest.Server {
	t.Helper()
	ts := httptest.NewServer(srv.AdminHandler())
	t.Cleanup(ts.Close)
	return ts
}

// loginWith 以指定 token 登录并返回管理会话 cookie（失败即 fatal）。
func loginWith(t *testing.T, baseURL, token string) *http.Cookie {
	t.Helper()
	resp, body := httpReq(t, baseURL, http.MethodPost, "/api/login", "", nil, `{"token":"`+token+`"}`)
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("token %q 登录 = %d, want 204（%s）", token, resp.StatusCode, body)
	}
	for _, c := range resp.Cookies() {
		if c.Name == adminCookieName {
			return c
		}
	}
	t.Fatal("登录响应未携带 cookie")
	return nil
}

func TestRotateAdminTokenSuccess(t *testing.T) {
	mail := &fakeMailer{}
	srv, store, path := rotateTestServer(t, mail)
	ts := rotateHTTP(t, srv)

	// 轮换前登录，轮换后旧 cookie 必须失效。
	cookie := loginWith(t, ts.URL, testAdminToken)

	resp, body := httpReq(t, ts.URL, http.MethodPost, "/api/admin-token/rotate", "", nil, "")
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("轮换 = %d, want 204（%s）", resp.StatusCode, body)
	}
	if got := resp.Header.Get("Retry-After"); got != "" {
		t.Fatalf("成功响应不应带 Retry-After，得到 %q", got)
	}
	if len(body) != 0 {
		t.Fatalf("204 响应体应为空，得到 %q", body)
	}

	calls, mailFrom, mailTo, subject, mailBody := mail.result()
	if calls != 1 {
		t.Fatalf("邮件发送次数 = %d, want 1", calls)
	}
	if mailFrom != mailSettingsTestFrom || mailTo != mailSettingsTestTo {
		t.Fatalf("邮件 from/to = (%q, %q), want settings 默认值 (%q, %q)",
			mailFrom, mailTo, mailSettingsTestFrom, mailSettingsTestTo)
	}
	if subject != "ada-relay 管理员令牌" {
		t.Fatalf("邮件主题 = %q, want %q", subject, "ada-relay 管理员令牌")
	}
	newToken := store.current()
	if newToken == testAdminToken {
		t.Fatal("轮换后 store.current() 未变化")
	}
	if !adminTokenHexRe.MatchString(newToken) {
		t.Fatalf("新 token = %q, want 64 位小写十六进制", newToken)
	}
	wantBody := "你的 ada-relay 管理员令牌：\n\n" + newToken +
		"\n\n生成时间：" + rotateTestNow.Format(time.RFC3339) +
		"\n来源 IP：127.0.0.1\n\n此令牌已替换旧令牌，旧令牌立即失效。请勿转发此邮件。\n"
	if mailBody != wantBody {
		t.Fatalf("邮件正文 = %q, want %q", mailBody, wantBody)
	}

	// 旧 cookie 会话已被清空。
	resp, _ = httpReq(t, ts.URL, http.MethodGet, "/api/machines", "", cookie, "")
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("轮换后旧 cookie 访问 = %d, want 401", resp.StatusCode)
	}

	// 旧 token 失效，新 token 可登录。
	resp, _ = httpReq(t, ts.URL, http.MethodPost, "/api/login", "", nil, `{"token":"`+testAdminToken+`"}`)
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("旧 token 登录 = %d, want 401", resp.StatusCode)
	}
	loginWith(t, ts.URL, newToken)

	// 磁盘内容与内存值一致。
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("读取 token 文件: %v", err)
	}
	if got := strings.TrimSpace(string(raw)); got != newToken {
		t.Fatalf("磁盘内容 = %q, want %q", got, newToken)
	}
}

func TestRotateAdminTokenMailFailureKeepsOld(t *testing.T) {
	mail := &fakeMailer{err: errors.New("smtp down")}
	srv, store, path := rotateTestServer(t, mail)
	ts := rotateHTTP(t, srv)
	before, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("读取 token 文件: %v", err)
	}

	resp, body := httpReq(t, ts.URL, http.MethodPost, "/api/admin-token/rotate", "", nil, "")
	if resp.StatusCode != http.StatusBadGateway {
		t.Fatalf("发信失败轮换 = %d, want 502（%s）", resp.StatusCode, body)
	}
	if got := resp.Header.Get("Retry-After"); got != "" {
		t.Fatalf("非 429 响应不应带 Retry-After，得到 %q", got)
	}
	if got := store.current(); got != testAdminToken {
		t.Fatalf("发信失败后 current() = %q, want %q", got, testAdminToken)
	}
	after, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("读取 token 文件: %v", err)
	}
	if string(after) != string(before) {
		t.Fatalf("发信失败后文件被改动：%q", string(after))
	}

	// 旧 token 仍可登录。
	loginWith(t, ts.URL, testAdminToken)

	// 响应体不得包含邮件里的新 token。
	_, _, _, _, mailBody := mail.result()
	generated := rotateTokenRe.FindString(mailBody)
	if generated == "" {
		t.Fatalf("邮件正文缺少新 token：%q", mailBody)
	}
	if strings.Contains(string(body), generated) {
		t.Fatalf("502 响应体泄露新 token：%q", body)
	}
}

func TestRotateAdminTokenPersistFailureKeepsOld(t *testing.T) {
	mail := &fakeMailer{}
	srv, store, path := rotateTestServer(t, mail)
	ts := rotateHTTP(t, srv)

	// 删除 token 所在目录：原子落盘必然失败。
	if err := os.RemoveAll(filepath.Dir(path)); err != nil {
		t.Fatalf("删除 token 目录: %v", err)
	}

	resp, body := httpReq(t, ts.URL, http.MethodPost, "/api/admin-token/rotate", "", nil, "")
	if resp.StatusCode != http.StatusInternalServerError {
		t.Fatalf("落盘失败轮换 = %d, want 500（%s）", resp.StatusCode, body)
	}
	if got := store.current(); got != testAdminToken {
		t.Fatalf("落盘失败后 current() = %q, want %q", got, testAdminToken)
	}
	// 旧 token 仍可登录。
	loginWith(t, ts.URL, testAdminToken)

	// 响应体不得包含邮件里的新 token。
	_, _, _, _, mailBody := mail.result()
	generated := rotateTokenRe.FindString(mailBody)
	if generated != "" && strings.Contains(string(body), generated) {
		t.Fatalf("500 响应体泄露新 token：%q", body)
	}
}

func TestRotateAdminTokenUnconfiguredMail503(t *testing.T) {
	srv, store, _ := rotateTestServer(t, nil)
	ts := rotateHTTP(t, srv)

	resp, body := httpReq(t, ts.URL, http.MethodPost, "/api/admin-token/rotate", "", nil, "")
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("未配置邮件轮换 = %d, want 503（%s）", resp.StatusCode, body)
	}
	if got := resp.Header.Get("Retry-After"); got != "" {
		t.Fatalf("非 429 响应不应带 Retry-After，得到 %q", got)
	}
	if got := store.current(); got != testAdminToken {
		t.Fatalf("未配置邮件时 current() = %q, want %q", got, testAdminToken)
	}
}

func TestRotateAdminTokenRateLimited(t *testing.T) {
	mail := &fakeMailer{}
	srv, store, _ := rotateTestServer(t, mail)
	ts := rotateHTTP(t, srv)

	resp, _ := httpReq(t, ts.URL, http.MethodPost, "/api/admin-token/rotate", "", nil, "")
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("首次轮换 = %d, want 204", resp.StatusCode)
	}
	resp, body := httpReq(t, ts.URL, http.MethodPost, "/api/admin-token/rotate", "", nil, "")
	if resp.StatusCode != http.StatusTooManyRequests {
		t.Fatalf("第二次轮换 = %d, want 429（%s）", resp.StatusCode, body)
	}
	// 固定时钟下全局冷却恰为 5 分钟；向上取整后为 300 秒。
	if got := resp.Header.Get("Retry-After"); got != "300" {
		t.Fatalf("Retry-After = %q, want %q", got, "300")
	}
	if calls, _, _, _, _ := mail.result(); calls != 1 {
		t.Fatalf("被限流的请求不应发信，calls = %d", calls)
	}
	if store.current() == testAdminToken {
		t.Fatal("首次轮换应已生效")
	}
	if token := rotateTokenRe.FindString(string(body)); token != "" {
		t.Fatalf("429 响应体泄露 token：%q", body)
	}
}

func TestRotateAdminTokenConcurrent(t *testing.T) {
	gate := make(chan struct{})
	var gateOnce sync.Once
	closeGate := func() { gateOnce.Do(func() { close(gate) }) }

	mail := &fakeMailer{gate: gate, started: make(chan struct{}, 2)}
	srv, store, _ := rotateTestServer(t, mail)
	ts := rotateHTTP(t, srv)
	// 后注册先执行：先放行阻塞的发信，再关闭测试服务器，避免 handler 卡死。
	t.Cleanup(closeGate)

	type result struct {
		code  int
		retry string
		err   error
	}
	results := make(chan result, 2)
	var wg sync.WaitGroup
	for i := 0; i < 2; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			resp, err := http.Post(ts.URL+"/api/admin-token/rotate", "", nil)
			if err != nil {
				results <- result{err: err}
				return
			}
			defer resp.Body.Close()
			_, _ = io.Copy(io.Discard, resp.Body)
			results <- result{code: resp.StatusCode, retry: resp.Header.Get("Retry-After")}
		}()
	}

	// 胜者已通过限流并阻塞在发信；败者应已被限流拒绝先返回。
	select {
	case <-mail.started:
	case <-time.After(testTimeout):
		t.Fatal("等待邮件发送开始超时")
	}
	var denied result
	select {
	case denied = <-results:
	case <-time.After(testTimeout):
		t.Fatal("等待被限流的并发请求返回超时")
	}
	if denied.err != nil {
		t.Fatalf("并发请求失败: %v", denied.err)
	}
	if denied.code != http.StatusTooManyRequests {
		t.Fatalf("并发请求之一 = %d, want 429", denied.code)
	}
	if denied.retry == "" {
		t.Fatal("429 响应应带 Retry-After")
	}

	closeGate()
	var allowed result
	select {
	case allowed = <-results:
	case <-time.After(testTimeout):
		t.Fatal("等待被允许的并发请求返回超时")
	}
	wg.Wait()
	if allowed.err != nil {
		t.Fatalf("并发请求失败: %v", allowed.err)
	}
	if allowed.code != http.StatusNoContent {
		t.Fatalf("并发请求之一 = %d, want 204", allowed.code)
	}
	if calls, _, _, _, _ := mail.result(); calls != 1 {
		t.Fatalf("并发轮换应只发一封邮件，calls = %d", calls)
	}
	if store.current() == testAdminToken {
		t.Fatal("并发轮换后 token 应已更新")
	}
}

func TestRotateUnconfiguredMail(t *testing.T) {
	settings, err := loadMailSettings(filepath.Join(t.TempDir(), "mail-settings.json"), MailConfig{From: "f@example.com", To: "t@example.com"})
	if err != nil {
		t.Fatal(err)
	}
	srv := newServer(testConfig(), slog.New(slog.NewTextHandler(io.Discard, nil)), ServerDeps{
		MailSettings: settings, Now: func() time.Time { return rotateTestNow },
	})
	ts := rotateHTTP(t, srv)
	resp, body := httpReq(t, ts.URL, http.MethodPost, "/api/admin-token/rotate", "", nil, "")
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("rotate = %d, want 503 (%s)", resp.StatusCode, body)
	}
}

func TestRotateUsesSavedConfig(t *testing.T) {
	settings, err := loadMailSettings(filepath.Join(t.TempDir(), "mail-settings.json"), MailConfig{})
	if err != nil {
		t.Fatal(err)
	}
	mail := &fakeMailer{}
	settings.factory = func(smtpMailConfig) mailSender { return mail }
	// 轮换需要可持久化的 token store；静态 store 的 rotate 恒定失败。
	path := filepath.Join(t.TempDir(), "admin-token")
	if err := os.WriteFile(path, []byte(testAdminToken), 0o600); err != nil {
		t.Fatalf("写入测试 token 文件: %v", err)
	}
	store, err := loadAdminTokenStore(AuthConfig{AdminTokenFile: path})
	if err != nil {
		t.Fatalf("loadAdminTokenStore: %v", err)
	}
	srv := newServer(testConfig(), slog.New(slog.NewTextHandler(io.Discard, nil)), ServerDeps{
		AdminTokens: store, MailSettings: settings, Now: func() time.Time { return rotateTestNow },
	})
	ts := rotateHTTP(t, srv)
	_, _ = httpReq(t, ts.URL, http.MethodPut, "/api/mail-settings", testAdminToken, nil,
		`{"smtp_host":"h","smtp_port":465,"username":"u","password":"p","from":"from@example.com","to":"to@example.com"}`)
	resp, body := httpReq(t, ts.URL, http.MethodPost, "/api/admin-token/rotate", "", nil, "")
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("rotate = %d (%s)", resp.StatusCode, body)
	}
	calls, from, to, _, msg := mail.result()
	if calls != 1 || from != "from@example.com" || to != "to@example.com" || !rotateTokenRe.MatchString(msg) {
		t.Fatalf("mailer = %d %q %q", calls, from, to)
	}
}

func TestRotateUsesCurrentMailSettings(t *testing.T) {
	mail := &fakeMailer{}
	srv, _, _ := rotateTestServer(t, mail)
	ts := rotateHTTP(t, srv)

	// 通过 API 保存新的 from/to（PUT 需完整 SMTP 配置）。
	resp, body := httpReq(t, ts.URL, http.MethodPut, "/api/mail-settings", testAdminToken, nil,
		`{"smtp_host":"mail.example.com","smtp_port":465,"username":"user","password":"","from":"new-from@example.com","to":"new-to@example.com"}`)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("保存邮件设置 = %d, want 200（%s）", resp.StatusCode, body)
	}

	resp, body = httpReq(t, ts.URL, http.MethodPost, "/api/admin-token/rotate", "", nil, "")
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("轮换 = %d, want 204（%s）", resp.StatusCode, body)
	}

	calls, from, to, _, mailBody := mail.result()
	if calls != 1 {
		t.Fatalf("邮件发送次数 = %d, want 1", calls)
	}
	if from != "new-from@example.com" || to != "new-to@example.com" {
		t.Fatalf("邮件 from/to = (%q, %q), want 保存后的新地址", from, to)
	}
	if token := rotateTokenRe.FindString(mailBody); token == "" {
		t.Fatalf("邮件正文仍应包含新 token：%q", mailBody)
	}
}
