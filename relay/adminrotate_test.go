package main

import (
	"context"
	"encoding/json"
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

// rotateTokenRe 从响应或邮件正文提取 64 位十六进制 token。
var rotateTokenRe = regexp.MustCompile(`[0-9a-f]{64}`)

// rotateCodeRe 提取邮件中的 43 字符 base64url 确认码。
var rotateCodeRe = regexp.MustCompile(`[A-Z0-9]{8}`)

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
	// errFromCall > 0 时从第 N 次调用起返回 err（1-based）；0 表示每次调用都按 err 处理。
	errFromCall int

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
	if f.errFromCall > 0 && f.calls < f.errFromCall {
		return nil
	}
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

// requestRotation 发起第一步并返回邮件中的确认码。
func requestRotation(t *testing.T, ts *httptest.Server, mail *fakeMailer) string {
	t.Helper()
	resp, body := httpReq(t, ts.URL, http.MethodPost, "/api/admin-token/rotate", "", nil, "")
	if resp.StatusCode != http.StatusAccepted {
		t.Fatalf("轮换请求 = %d, want 202（%s）", resp.StatusCode, body)
	}
	_, _, _, _, mailBody := mail.result()
	code := rotateCodeRe.FindString(mailBody)
	if code == "" {
		t.Fatalf("邮件正文缺少确认码：%q", mailBody)
	}
	if tok := rotateTokenRe.FindString(mailBody); tok != "" {
		t.Fatalf("确认邮件不应包含可用 token：%q", mailBody)
	}
	return code
}

// confirmRotation 提交第二步确认并返回响应、响应体与解析出的新 token。
func confirmRotation(t *testing.T, ts *httptest.Server, code string) (*http.Response, []byte, string) {
	t.Helper()
	resp, body := httpReq(t, ts.URL, http.MethodPost, "/api/admin-token/rotate/confirm", "", nil,
		`{"code":"`+code+`"}`)
	var out struct {
		Token string `json:"token"`
	}
	_ = json.Unmarshal(body, &out)
	return resp, body, out.Token
}

func TestRotateAdminTokenSuccess(t *testing.T) {
	mail := &fakeMailer{}
	srv, store, path := rotateTestServer(t, mail)
	ts := rotateHTTP(t, srv)

	// 请求轮换前登录，确认成功后旧 cookie 必须失效。
	cookie := loginWith(t, ts.URL, testAdminToken)

	resp, body := httpReq(t, ts.URL, http.MethodPost, "/api/admin-token/rotate", "", nil, "")
	if resp.StatusCode != http.StatusAccepted {
		t.Fatalf("轮换请求 = %d, want 202（%s）", resp.StatusCode, body)
	}
	if got := resp.Header.Get("Retry-After"); got != "" {
		t.Fatalf("成功响应不应带 Retry-After，得到 %q", got)
	}

	calls, mailFrom, mailTo, subject, mailBody := mail.result()
	if calls != 1 {
		t.Fatalf("邮件发送次数 = %d, want 1", calls)
	}
	if mailFrom != mailSettingsTestFrom || mailTo != mailSettingsTestTo {
		t.Fatalf("邮件 from/to = (%q, %q), want settings 默认值 (%q, %q)",
			mailFrom, mailTo, mailSettingsTestFrom, mailSettingsTestTo)
	}
	if subject != "ada-relay 管理员令牌轮换" {
		t.Fatalf("邮件主题 = %q, want %q", subject, "ada-relay 管理员令牌轮换")
	}
	code := rotateCodeRe.FindString(mailBody)
	if code == "" {
		t.Fatalf("邮件正文缺少确认码：%q", mailBody)
	}
	if tok := rotateTokenRe.FindString(mailBody); tok != "" {
		t.Fatalf("确认邮件不应包含可用 token：%q", mailBody)
	}
	wantBody := "有人请求轮换 ada-relay 管理员令牌。\n\n确认码（8 位字母数字，10m0s 内有效，仅可使用一次，连续输错 3 次后失效）：\n\n" + code +
		"\n\n请在 relay 仪表盘的登录窗口输入确认码并点击「确认轮换」。确认成功后页面会显示新的管理员令牌，并同时发送到本邮箱。\n\n" +
		"如果这不是你发起的请求，请忽略本邮件：当前管理员令牌不会被替换。\n\n请求时间：" +
		rotateTestNow.Format(time.RFC3339) + "\n来源 IP：127.0.0.1\n"
	if mailBody != wantBody {
		t.Fatalf("邮件正文 = %q, want %q", mailBody, wantBody)
	}
	if strings.Contains(string(body), code) {
		t.Fatalf("202 响应体泄露确认码：%q", body)
	}

	// 确认前旧 token 与登录会话仍然有效（匿名请求无法直接造成锁死）。
	if got := store.current(); got != testAdminToken {
		t.Fatalf("确认前 current() = %q, want %q", got, testAdminToken)
	}
	resp, _ = httpReq(t, ts.URL, http.MethodGet, "/api/machines", "", cookie, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("确认前旧 cookie 访问 = %d, want 200", resp.StatusCode)
	}

	resp, body, newToken := confirmRotation(t, ts, code)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("确认轮换 = %d, want 200（%s）", resp.StatusCode, body)
	}
	if !adminTokenHexRe.MatchString(newToken) {
		t.Fatalf("新 token = %q, want 64 位小写十六进制", newToken)
	}
	if got := store.current(); got != newToken {
		t.Fatalf("确认后 current() = %q, want %q", got, newToken)
	}
	if strings.Contains(string(body), testAdminToken) {
		t.Fatalf("确认响应泄露旧 token：%q", body)
	}

	// 确认成功后第二封邮件把新 token 发到同一预设邮箱。
	calls, mailFrom, mailTo, subject, mailBody = mail.result()
	if calls != 2 {
		t.Fatalf("轮换成功应再发送一封新 token 邮件，邮件发送次数 = %d, want 2", calls)
	}
	if mailFrom != mailSettingsTestFrom || mailTo != mailSettingsTestTo {
		t.Fatalf("新 token 邮件 from/to = (%q, %q)", mailFrom, mailTo)
	}
	if subject != "ada-relay 管理员令牌已轮换" {
		t.Fatalf("新 token 邮件主题 = %q", subject)
	}
	if !strings.Contains(mailBody, newToken) {
		t.Fatalf("新 token 邮件应包含新 token：%q", mailBody)
	}
	if strings.Contains(mailBody, testAdminToken) {
		t.Fatalf("新 token 邮件不应包含旧 token：%q", mailBody)
	}
	if !strings.Contains(mailBody, rotateTestNow.Format(time.RFC3339)) ||
		!strings.Contains(mailBody, "来源 IP：127.0.0.1") {
		t.Fatalf("新 token 邮件应包含确认时间与来源 IP：%q", mailBody)
	}

	// 旧 cookie 会话已被清空。
	resp, _ = httpReq(t, ts.URL, http.MethodGet, "/api/machines", "", cookie, "")
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("确认后旧 cookie 访问 = %d, want 401", resp.StatusCode)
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

	// 确认码一次性：重放返回 400 且 token 不再变化。
	resp, _, replayToken := confirmRotation(t, ts, code)
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("重放确认码 = %d, want 400", resp.StatusCode)
	}
	if replayToken != "" {
		t.Fatalf("重放响应不应返回 token：%q", replayToken)
	}
	if got := store.current(); got != newToken {
		t.Fatalf("重放后 current() = %q, want %q", got, newToken)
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

	// 响应体不得包含确认码或 token。
	if code := rotateCodeRe.FindString(string(body)); code != "" {
		t.Fatalf("502 响应体泄露确认码：%q", body)
	}
}

func TestRotateAdminTokenPersistFailureKeepsOldAndAllowsRetry(t *testing.T) {
	mail := &fakeMailer{}
	srv, store, path := rotateTestServer(t, mail)
	ts := rotateHTTP(t, srv)
	code := requestRotation(t, ts, mail)

	// 删除 token 所在目录：原子落盘必然失败。
	dir := filepath.Dir(path)
	if err := os.RemoveAll(dir); err != nil {
		t.Fatalf("删除 token 目录: %v", err)
	}

	resp, body, _ := confirmRotation(t, ts, code)
	if resp.StatusCode != http.StatusInternalServerError {
		t.Fatalf("落盘失败确认 = %d, want 500（%s）", resp.StatusCode, body)
	}
	if got := store.current(); got != testAdminToken {
		t.Fatalf("落盘失败后 current() = %q, want %q", got, testAdminToken)
	}
	// 旧 token 仍可登录。
	loginWith(t, ts.URL, testAdminToken)

	// 恢复目录后同一确认码可重试成功。
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatalf("恢复 token 目录: %v", err)
	}
	resp, _, newToken := confirmRotation(t, ts, code)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("重试确认 = %d, want 200（%s）", resp.StatusCode, body)
	}
	if got := store.current(); got != newToken {
		t.Fatalf("重试后 current() = %q, want %q", got, newToken)
	}
	if newToken != "" && strings.Contains(string(body), newToken) {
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
	if resp.StatusCode != http.StatusAccepted {
		t.Fatalf("首次轮换 = %d, want 202", resp.StatusCode)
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
	if store.current() != testAdminToken {
		t.Fatal("仅发送确认码不应改变当前 token")
	}
	if code := rotateCodeRe.FindString(string(body)); code != "" {
		t.Fatalf("429 响应体泄露确认码：%q", body)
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
	if allowed.code != http.StatusAccepted {
		t.Fatalf("并发请求之一 = %d, want 202", allowed.code)
	}
	if calls, _, _, _, _ := mail.result(); calls != 1 {
		t.Fatalf("并发轮换应只发一封邮件，calls = %d", calls)
	}
	if store.current() != testAdminToken {
		t.Fatal("仅发送确认码不应改变当前 token")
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
	code := requestRotation(t, ts, mail)
	calls, from, to, _, _ := mail.result()
	if calls != 1 || from != "from@example.com" || to != "to@example.com" {
		t.Fatalf("mailer = %d %q %q", calls, from, to)
	}
	resp, body, newToken := confirmRotation(t, ts, code)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("confirm = %d (%s)", resp.StatusCode, body)
	}
	if store.current() != newToken {
		t.Fatal("确认后 token 未更新")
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
	if resp.StatusCode != http.StatusAccepted {
		t.Fatalf("轮换 = %d, want 202（%s）", resp.StatusCode, body)
	}

	calls, from, to, _, mailBody := mail.result()
	if calls != 1 {
		t.Fatalf("邮件发送次数 = %d, want 1", calls)
	}
	if from != "new-from@example.com" || to != "new-to@example.com" {
		t.Fatalf("邮件 from/to = (%q, %q), want 保存后的新地址", from, to)
	}
	if code := rotateCodeRe.FindString(mailBody); code == "" {
		t.Fatalf("邮件正文仍应包含确认码：%q", mailBody)
	}
	if token := rotateTokenRe.FindString(mailBody); token != "" {
		t.Fatalf("确认邮件不应包含可用 token：%q", mailBody)
	}
}

func TestRotateConfirmSucceedsWhenNewTokenMailFails(t *testing.T) {
	mail := &fakeMailer{err: errors.New("smtp down"), errFromCall: 2}
	srv, store, _ := rotateTestServer(t, mail)
	ts := rotateHTTP(t, srv)
	code := requestRotation(t, ts, mail)

	resp, body, newToken := confirmRotation(t, ts, code)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("新 token 邮件失败时轮换仍应成功 = %d（%s）", resp.StatusCode, body)
	}
	if newToken == "" || store.current() != newToken {
		t.Fatalf("轮换未生效：newToken=%q current=%q", newToken, store.current())
	}
	if calls, _, _, _, mailBody := mail.result(); calls != 2 || !strings.Contains(mailBody, newToken) {
		t.Fatalf("应尝试发送包含新 token 的第二封邮件：calls=%d body=%q", calls, mailBody)
	}
	// 旧 token 仍已失效。
	resp, _ = httpReq(t, ts.URL, http.MethodPost, "/api/login", "", nil,
		`{"token":"`+testAdminToken+`"}`)
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("旧 token 登录 = %d, want 401", resp.StatusCode)
	}
}

func TestRotateConfirmRejectsNonJSON(t *testing.T) {
	mail := &fakeMailer{}
	srv, store, _ := rotateTestServer(t, mail)
	ts := rotateHTTP(t, srv)

	req, err := http.NewRequest(http.MethodPost, ts.URL+"/api/admin-token/rotate/confirm",
		strings.NewReader("code=whatever"))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusUnsupportedMediaType {
		t.Fatalf("非 JSON 确认 = %d, want 415", resp.StatusCode)
	}
	if store.current() != testAdminToken {
		t.Fatal("非法请求不应改变 token")
	}
}
func TestRotationCodeIsEightRandomChars(t *testing.T) {
	valid := regexp.MustCompile(`^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{8}$`)
	for i := 0; i < 20; i++ {
		code, err := generateRotationCode()
		if err != nil {
			t.Fatal(err)
		}
		if len(code) != 8 || !valid.MatchString(code) {
			t.Fatalf("确认码格式不符：%q", code)
		}
	}
	if normalizeRotationCode(" abcd2345 ") != "ABCD2345" {
		t.Fatalf("确认码应去空白并转大写：%q", normalizeRotationCode(" abcd2345 "))
	}
}

func TestRotateConfirmAllowsTwoWrongAttemptsThenCorrect(t *testing.T) {
	mail := &fakeMailer{}
	srv, store, _ := rotateTestServer(t, mail)
	ts := rotateHTTP(t, srv)
	code := requestRotation(t, ts, mail)

	for i := 0; i < 2; i++ {
		resp, body, tok := confirmRotation(t, ts, "00000000")
		if resp.StatusCode != http.StatusBadRequest || tok != "" {
			t.Fatalf("第 %d 次错误确认码 = %d（%s），token=%q", i+1, resp.StatusCode, body, tok)
		}
		if store.current() != testAdminToken {
			t.Fatal("输错确认码不应改变 token")
		}
	}
	// 第 3 次输入正确确认码（小写也可）仍应成功。
	resp, body, newToken := confirmRotation(t, ts, strings.ToLower(code))
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("两次输错后正确确认码 = %d, want 200（%s）", resp.StatusCode, body)
	}
	if newToken == "" || store.current() != newToken {
		t.Fatalf("确认后 token 未更新：newToken=%q current=%q", newToken, store.current())
	}
}

func TestRotateConfirmInvalidatedAfterThreeWrongAttempts(t *testing.T) {
	mail := &fakeMailer{}
	srv, store, _ := rotateTestServer(t, mail)
	ts := rotateHTTP(t, srv)
	code := requestRotation(t, ts, mail)

	for i := 0; i < 3; i++ {
		resp, body, tok := confirmRotation(t, ts, "00000000")
		if resp.StatusCode != http.StatusBadRequest || tok != "" {
			t.Fatalf("第 %d 次错误确认码 = %d（%s），token=%q", i+1, resp.StatusCode, body, tok)
		}
	}
	// 连续输错 3 次后待确认记录已失效：即使输入正确确认码也拒绝。
	resp, body, newToken := confirmRotation(t, ts, code)
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("输错 3 次后正确确认码 = %d, want 400（%s）", resp.StatusCode, body)
	}
	if newToken != "" {
		t.Fatalf("失效后不应返回新 token：%q", newToken)
	}
	if store.current() != testAdminToken {
		t.Fatalf("输错 3 次后 current() = %q, want %q", store.current(), testAdminToken)
	}
	loginWith(t, ts.URL, testAdminToken)
}

func TestRotationCodeExpiresAfterTenMinutesWithoutInput(t *testing.T) {
	store := newPendingRotationStore()
	code, err := store.create("new-token", rotateTestNow)
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := store.take(code, rotateTestNow.Add(rotationCodeTTL-time.Second)); !ok {
		t.Fatal("10 分钟内正确确认码应有效")
	}
	if _, ok := store.take(code, rotateTestNow.Add(rotationCodeTTL)); ok {
		t.Fatal("满 10 分钟确认码应失效")
	}
	if _, ok := store.take(code, rotateTestNow.Add(rotationCodeTTL)); ok {
		t.Fatal("失效后确认码不可再用")
	}
}
