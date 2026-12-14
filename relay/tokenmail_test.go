package main

import (
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

func tokenEmailTestServer(t *testing.T, appMode bool, deps ServerDeps) *httptest.Server {
	t.Helper()
	cfg := testConfig()
	dir := t.TempDir()
	cfg.Auth.AppTokensFile = filepath.Join(dir, "app-tokens.json")
	cfg.Auth.MachineTokensFile = filepath.Join(dir, "machine-tokens.json")
	if appMode {
		cfg.Auth.Mode = AuthModeAppToken
		cfg.Auth.ClientToken = ""
	}
	cfg.applyDefaults()
	if err := cfg.Validate(); err != nil {
		t.Fatalf("测试配置非法: %v", err)
	}
	srv := newServer(cfg, slog.New(slog.NewTextHandler(io.Discard, nil)), deps)
	return rotateHTTP(t, srv)
}

func tokenEmailTestDeps(t *testing.T, mail mailSender) ServerDeps {
	t.Helper()
	return ServerDeps{Mail: mail, MailSettings: mailSettingsForTest(t)}
}

func createTokenViaAPI(t *testing.T, ts *httptest.Server, api, label string) (string, string) {
	t.Helper()
	payload, err := json.Marshal(map[string]string{"label": label})
	if err != nil {
		t.Fatal(err)
	}
	resp, body := httpReq(t, ts.URL, http.MethodPost, api, testAdminToken, nil, string(payload))
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("创建 %s = %d, want 201（%s）", api, resp.StatusCode, body)
	}
	var created struct {
		Token string `json:"token"`
		ID    string `json:"id"`
	}
	if err := json.Unmarshal(body, &created); err != nil {
		t.Fatalf("解析创建响应: %v（%s）", err, body)
	}
	return created.Token, created.ID
}

func tokenEmailReq(t *testing.T, ts *httptest.Server, path, auth, token, email string) (*http.Response, []byte) {
	t.Helper()
	payload, err := json.Marshal(map[string]string{"token": token, "email": email})
	if err != nil {
		t.Fatal(err)
	}
	return httpReq(t, ts.URL, http.MethodPost, path, auth, nil, string(payload))
}

func TestTokenEmailRequiresAdminAuth(t *testing.T) {
	mail := &fakeMailer{}
	ts := tokenEmailTestServer(t, true, tokenEmailTestDeps(t, mail))
	for _, path := range []string{"/api/tokens/email", "/api/machine-tokens/email"} {
		resp, _ := tokenEmailReq(t, ts, path, "", "C-whatever", "user@example.com")
		if resp.StatusCode != http.StatusUnauthorized {
			t.Fatalf("未鉴权 %s = %d, want 401", path, resp.StatusCode)
		}
	}
	if calls, _, _, _, _ := mail.result(); calls != 0 {
		t.Fatalf("未鉴权请求不应发信，calls = %d", calls)
	}
}

func TestAppTokenEmailSendsToken(t *testing.T) {
	mail := &fakeMailer{}
	ts := tokenEmailTestServer(t, true, tokenEmailTestDeps(t, mail))
	token, _ := createTokenViaAPI(t, ts, "/api/tokens", "我的 Mac")

	resp, body := tokenEmailReq(t, ts, "/api/tokens/email", testAdminToken, token, " user@example.com ")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("发送控制端令牌邮件 = %d, want 200（%s）", resp.StatusCode, body)
	}
	if strings.Contains(string(body), token) {
		t.Fatalf("响应体不应包含令牌明文: %s", body)
	}
	calls, from, to, subject, msg := mail.result()
	if calls != 1 || from != mailSettingsTestFrom || to != "user@example.com" {
		t.Fatalf("mailer 调用 = %d from=%q to=%q", calls, from, to)
	}
	if !strings.Contains(subject, "控制端令牌") || strings.Contains(subject, token) {
		t.Fatalf("控制端令牌邮件主题不符或泄露令牌: %q", subject)
	}
	for _, want := range []string{token, "我的 Mac", "客户端令牌"} {
		if !strings.Contains(msg, want) {
			t.Fatalf("邮件正文缺少 %q: %s", want, msg)
		}
	}

	// 发送邮件只查记录，不应增加 token 使用次数。
	resp, body = httpReq(t, ts.URL, http.MethodGet, "/api/tokens", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("列表 = %d, want 200", resp.StatusCode)
	}
	var listed struct {
		Tokens []struct {
			UseCount int `json:"use_count"`
		} `json:"tokens"`
	}
	if err := json.Unmarshal(body, &listed); err != nil {
		t.Fatalf("解析列表: %v（%s）", err, body)
	}
	if len(listed.Tokens) != 1 || listed.Tokens[0].UseCount != 0 {
		t.Fatalf("发信不应计为令牌使用: %+v", listed.Tokens)
	}
}

func TestMachineTokenEmailSendsToken(t *testing.T) {
	mail := &fakeMailer{}
	ts := tokenEmailTestServer(t, true, tokenEmailTestDeps(t, mail))
	token, _ := createTokenViaAPI(t, ts, "/api/machine-tokens", "办公室主机")

	resp, body := tokenEmailReq(t, ts, "/api/machine-tokens/email", testAdminToken, token, "win@example.com")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("发送被控端令牌邮件 = %d, want 200（%s）", resp.StatusCode, body)
	}
	if strings.Contains(string(body), token) {
		t.Fatalf("响应体不应包含令牌明文: %s", body)
	}
	calls, _, to, subject, msg := mail.result()
	if calls != 1 || to != "win@example.com" {
		t.Fatalf("mailer 调用 = %d to=%q", calls, to)
	}
	if !strings.Contains(subject, "被控端令牌") || strings.Contains(subject, token) {
		t.Fatalf("被控端令牌邮件主题不符或泄露令牌: %q", subject)
	}
	for _, want := range []string{token, "办公室主机", "A- 开头", "token 字段"} {
		if !strings.Contains(msg, want) {
			t.Fatalf("邮件正文缺少 %q: %s", want, msg)
		}
	}

	// 令牌类型与接口必须匹配。
	appToken, _ := createTokenViaAPI(t, ts, "/api/tokens", "mac")
	if resp, _ := tokenEmailReq(t, ts, "/api/machine-tokens/email", testAdminToken, appToken, "a@example.com"); resp.StatusCode != http.StatusNotFound {
		t.Fatalf("控制端令牌发到被控端接口 = %d, want 404", resp.StatusCode)
	}
	if resp, _ := tokenEmailReq(t, ts, "/api/tokens/email", testAdminToken, token, "a@example.com"); resp.StatusCode != http.StatusNotFound {
		t.Fatalf("被控端令牌发到控制端接口 = %d, want 404", resp.StatusCode)
	}
}

func TestTokenEmailValidation(t *testing.T) {
	mail := &fakeMailer{}
	ts := tokenEmailTestServer(t, true, tokenEmailTestDeps(t, mail))
	token, id := createTokenViaAPI(t, ts, "/api/tokens", "x")

	cases := []struct {
		name string
		body string
		want int
	}{
		{"非法邮箱", `{"token":` + strconv.Quote(token) + `,"email":"not-an-email"}`, http.StatusBadRequest},
		{"空邮箱", `{"token":` + strconv.Quote(token) + `,"email":""}`, http.StatusBadRequest},
		{"未知令牌", `{"token":"C-deadbeef","email":"a@example.com"}`, http.StatusNotFound},
		{"空令牌", `{"token":"","email":"a@example.com"}`, http.StatusNotFound},
		{"非法 JSON", `not-json`, http.StatusBadRequest},
	}
	for _, c := range cases {
		resp, body := httpReq(t, ts.URL, http.MethodPost, "/api/tokens/email", testAdminToken, nil, c.body)
		if resp.StatusCode != c.want {
			t.Fatalf("%s = %d, want %d（%s）", c.name, resp.StatusCode, c.want, body)
		}
	}
	if calls, _, _, _, _ := mail.result(); calls != 0 {
		t.Fatalf("校验失败不应发信，calls = %d", calls)
	}

	resp, _ := httpReq(t, ts.URL, http.MethodDelete, "/api/tokens/"+id, testAdminToken, nil, "")
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("删除令牌 = %d, want 204", resp.StatusCode)
	}
	resp, _ = tokenEmailReq(t, ts, "/api/tokens/email", testAdminToken, token, "a@example.com")
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("已删除令牌发信 = %d, want 404", resp.StatusCode)
	}
}

func TestAppTokenEmailStaticModeDisabled(t *testing.T) {
	mail := &fakeMailer{}
	ts := tokenEmailTestServer(t, false, tokenEmailTestDeps(t, mail))
	resp, body := tokenEmailReq(t, ts, "/api/tokens/email", testAdminToken, "C-whatever", "a@example.com")
	if resp.StatusCode != http.StatusConflict || !strings.Contains(string(body), "token_management_disabled") {
		t.Fatalf("static 模式发信 = %d, want 409（%s）", resp.StatusCode, body)
	}
	if calls, _, _, _, _ := mail.result(); calls != 0 {
		t.Fatalf("static 模式不应发信，calls = %d", calls)
	}
}

func TestTokenEmailMailUnconfigured(t *testing.T) {
	t.Run("无邮件设置", func(t *testing.T) {
		ts := tokenEmailTestServer(t, true, ServerDeps{Mail: &fakeMailer{}})
		token, _ := createTokenViaAPI(t, ts, "/api/tokens", "mac")
		resp, body := tokenEmailReq(t, ts, "/api/tokens/email", testAdminToken, token, "a@example.com")
		if resp.StatusCode != http.StatusServiceUnavailable {
			t.Fatalf("无邮件设置 = %d, want 503（%s）", resp.StatusCode, body)
		}
	})
	t.Run("SMTP 未配置完整", func(t *testing.T) {
		ts := tokenEmailTestServer(t, true, ServerDeps{MailSettings: mailSettingsForTest(t)})
		token, _ := createTokenViaAPI(t, ts, "/api/machine-tokens", "win")
		resp, body := tokenEmailReq(t, ts, "/api/machine-tokens/email", testAdminToken, token, "a@example.com")
		if resp.StatusCode != http.StatusServiceUnavailable {
			t.Fatalf("SMTP 未配置 = %d, want 503（%s）", resp.StatusCode, body)
		}
	})
}

func TestTokenEmailSendFailureGeneric(t *testing.T) {
	mail := &fakeMailer{err: errors.New("auth failed for p@ss word")}
	ts := tokenEmailTestServer(t, true, tokenEmailTestDeps(t, mail))
	token, _ := createTokenViaAPI(t, ts, "/api/tokens", "mac")
	resp, body := tokenEmailReq(t, ts, "/api/tokens/email", testAdminToken, token, "a@example.com")
	if resp.StatusCode != http.StatusBadGateway {
		t.Fatalf("发信失败 = %d, want 502（%s）", resp.StatusCode, body)
	}
	if strings.Contains(string(body), "p@ss word") || strings.Contains(string(body), token) {
		t.Fatalf("失败响应泄露敏感内容: %s", body)
	}
}

func TestTokenEmailUsesSavedConfigAndRequestedRecipient(t *testing.T) {
	mail := &fakeMailer{}
	settings := mailSettingsForTest(t)
	settings.factory = func(smtpMailConfig) mailSender { return mail }
	ts := tokenEmailTestServer(t, true, ServerDeps{MailSettings: settings})

	resp, body := httpReq(t, ts.URL, http.MethodPut, "/api/mail-settings", testAdminToken, nil,
		`{"smtp_host":"h","smtp_port":465,"username":"u","password":"p","from":"from@example.com","to":"saved@example.com"}`)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("保存邮件设置 = %d, want 200（%s）", resp.StatusCode, body)
	}
	token, _ := createTokenViaAPI(t, ts, "/api/tokens", "mac")
	resp, body = tokenEmailReq(t, ts, "/api/tokens/email", testAdminToken, token, "target@example.com")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("发信 = %d, want 200（%s）", resp.StatusCode, body)
	}
	calls, from, to, _, msg := mail.result()
	if calls != 1 || from != "from@example.com" || to != "target@example.com" {
		t.Fatalf("mailer 调用 = %d from=%q to=%q", calls, from, to)
	}
	if !strings.Contains(msg, token) {
		t.Fatalf("邮件正文缺少令牌: %s", msg)
	}
}

func TestAllMailFlowsShareSMTPAndSender(t *testing.T) {
	mail := &fakeMailer{}
	factoryCalls := 0
	settings := mailSettingsForTest(t)
	settings.factory = func(smtpMailConfig) mailSender {
		factoryCalls++
		return mail
	}
	ts := tokenEmailTestServer(t, true, ServerDeps{MailSettings: settings})

	resp, body := httpReq(t, ts.URL, http.MethodPut, "/api/mail-settings", testAdminToken, nil,
		`{"smtp_host":"smtp.shared.example","smtp_port":465,"username":"shared-user","password":"p","from":"shared@example.com","to":"saved@example.com"}`)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("保存邮件设置 = %d, want 200（%s）", resp.StatusCode, body)
	}

	// 1) 轮换确认邮件：发往设置的收件邮箱。
	resp, body = httpReq(t, ts.URL, http.MethodPost, "/api/admin-token/rotate", "", nil, "")
	if resp.StatusCode != http.StatusAccepted {
		t.Fatalf("轮换请求 = %d, want 202（%s）", resp.StatusCode, body)
	}
	calls, from, to, _, _ := mail.result()
	if calls != 1 || from != "shared@example.com" || to != "saved@example.com" {
		t.Fatalf("轮换邮件 = %d from=%q to=%q", calls, from, to)
	}

	// 2) 测试邮件：同样使用设置的 SMTP 与发件人。
	resp, body = httpReq(t, ts.URL, http.MethodPost, "/api/mail-settings/test", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("测试邮件 = %d, want 200（%s）", resp.StatusCode, body)
	}
	calls, from, to, _, _ = mail.result()
	if calls != 2 || from != "shared@example.com" || to != "saved@example.com" {
		t.Fatalf("测试邮件 = %d from=%q to=%q", calls, from, to)
	}

	// 3) 令牌邮件：同一 SMTP 与发件人，只是收件人来自本次请求。
	token, _ := createTokenViaAPI(t, ts, "/api/tokens", "mac")
	resp, body = tokenEmailReq(t, ts, "/api/tokens/email", testAdminToken, token, "token@example.com")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("令牌邮件 = %d, want 200（%s）", resp.StatusCode, body)
	}
	calls, from, to, _, msg := mail.result()
	if calls != 3 || from != "shared@example.com" || to != "token@example.com" {
		t.Fatalf("令牌邮件 = %d from=%q to=%q", calls, from, to)
	}
	if !strings.Contains(msg, token) {
		t.Fatalf("令牌邮件正文缺少令牌: %s", msg)
	}

	// 保存配置时只构造一个发信器，三种邮件共用同一 SMTP 配置。
	if factoryCalls != 1 {
		t.Fatalf("发信器构造次数 = %d, want 1", factoryCalls)
	}
}

func TestWebTokenMailControls(t *testing.T) {
	body := string(indexHTML)
	for _, want := range []string{
		`/api/tokens/email`, `/api/machine-tokens/email`, `发送到邮箱`,
		`once-mail-input`, `sendTokenEmail`,
	} {
		if !strings.Contains(body, want) {
			t.Fatalf("页面缺少 %q", want)
		}
	}
}
