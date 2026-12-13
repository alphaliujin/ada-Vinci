package main

import (
	"crypto/tls"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// httpReq 发一条 HTTP 请求；auth 为 Bearer token（可空），cookie 可空，body 可空。
func httpReq(t *testing.T, baseURL, method, path, auth string, cookie *http.Cookie, body string) (*http.Response, []byte) {
	t.Helper()
	var rd io.Reader
	if body != "" {
		rd = strings.NewReader(body)
	}
	req, err := http.NewRequest(method, baseURL+path, rd)
	if err != nil {
		t.Fatal(err)
	}
	if auth != "" {
		req.Header.Set("Authorization", "Bearer "+auth)
	}
	if cookie != nil {
		req.AddCookie(cookie)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	return resp, b
}

// adminReq 发一条管理面请求。
func adminReq(t *testing.T, r *testRelay, method, path, auth string, cookie *http.Cookie, body string) (*http.Response, []byte) {
	t.Helper()
	return httpReq(t, r.adminURL, method, path, auth, cookie, body)
}

// publicReq 发一条公网监听器请求（测试中为明文；ws:// → http://）。
func publicReq(t *testing.T, r *testRelay, method, path, auth string, cookie *http.Cookie, body string) (*http.Response, []byte) {
	t.Helper()
	base := strings.Replace(r.wsURL, "ws://", "http://", 1)
	return httpReq(t, base, method, path, auth, cookie, body)
}

// adminLogin 登录并返回会话 cookie（失败即 fatal）。
func adminLogin(t *testing.T, r *testRelay) *http.Cookie {
	t.Helper()
	resp, _ := adminReq(t, r, http.MethodPost, "/api/login", "", nil, `{"token":"`+testAdminToken+`"}`)
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("登录状态码 = %d, want 204", resp.StatusCode)
	}
	for _, c := range resp.Cookies() {
		if c.Name == adminCookieName {
			return c
		}
	}
	t.Fatal("登录响应未携带 cookie")
	return nil
}

func TestAdminAuthMatrix(t *testing.T) {
	r := startRelay(t, nil)
	guarded := []struct{ method, path string }{
		{http.MethodGet, "/api/machines"},
		{http.MethodGet, "/api/clients"},
		{http.MethodPost, "/api/machines/" + testMachineName + "/kick"},
	}
	for _, g := range guarded {
		// 无凭证 → 401
		resp, _ := adminReq(t, r, g.method, g.path, "", nil, "")
		if resp.StatusCode != http.StatusUnauthorized {
			t.Fatalf("%s %s 无凭证 = %d, want 401", g.method, g.path, resp.StatusCode)
		}
		// 错误 token → 401
		resp, _ = adminReq(t, r, g.method, g.path, "wrong-token-0123456789", nil, "")
		if resp.StatusCode != http.StatusUnauthorized {
			t.Fatalf("%s %s 错误 token = %d, want 401", g.method, g.path, resp.StatusCode)
		}
		// 正确 Bearer → 鉴权通过（404 亦可：本组不含已注册机器）
		resp, _ = adminReq(t, r, g.method, g.path, testAdminToken, nil, "")
		if resp.StatusCode == http.StatusUnauthorized {
			t.Fatalf("%s %s 正确 token 仍 401", g.method, g.path)
		}
	}
	// 登录失败：token 错 → 401；JSON 坏 → 400；未登录 cookie → 401
	resp, _ := adminReq(t, r, http.MethodPost, "/api/login", "", nil, `{"token":"nope-nope-nope-123"}`)
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("错误登录 = %d, want 401", resp.StatusCode)
	}
	resp, _ = adminReq(t, r, http.MethodPost, "/api/login", "", nil, `{`)
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("坏 JSON 登录 = %d, want 400", resp.StatusCode)
	}
	req, err := http.NewRequest(http.MethodGet, r.adminURL+"/api/machines", nil)
	if err != nil {
		t.Fatal(err)
	}
	req.AddCookie(&http.Cookie{Name: adminCookieName, Value: "forged-cookie-000000"})
	resp2, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp2.Body.Close()
	if resp2.StatusCode != http.StatusUnauthorized {
		t.Fatalf("伪造 cookie = %d, want 401", resp2.StatusCode)
	}
}

func TestAdminCookieFlow(t *testing.T) {
	r := startRelay(t, nil)
	cookie := adminLogin(t, r)
	if !cookie.HttpOnly {
		t.Fatal("cookie 应 HttpOnly")
	}
	// cookie 可用
	resp, _ := adminReq(t, r, http.MethodGet, "/api/machines", "", cookie, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("cookie 访问 = %d, want 200", resp.StatusCode)
	}
	// 登出后同一 cookie 失效（服务端注销，不依赖浏览器删 cookie）
	resp, _ = adminReq(t, r, http.MethodPost, "/api/logout", "", cookie, "")
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("登出 = %d, want 204", resp.StatusCode)
	}
	resp, _ = adminReq(t, r, http.MethodGet, "/api/machines", "", cookie, "")
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("登出后访问 = %d, want 401", resp.StatusCode)
	}
}

// TestAdminSessionExpiry 会话过期逻辑（store 级单元测试；不经 HTTP，与服务器并发无关）。
func TestAdminSessionExpiry(t *testing.T) {
	st := newAdminStore(20 * time.Millisecond)
	id := st.create()
	if !st.valid(id) {
		t.Fatal("新会话应有效")
	}
	time.Sleep(40 * time.Millisecond)
	if st.valid(id) {
		t.Fatal("过期会话仍有效")
	}
	if st.valid("no-such-session") || st.valid("") {
		t.Fatal("未知/空会话不应有效")
	}
}

func TestAdminMachinesAndClients(t *testing.T) {
	r := startRelay(t, nil)
	dialAgent(t, r, testMachineName, testMachineToken)
	dialClient(t, r)

	_, body := adminReq(t, r, http.MethodGet, "/api/machines", testAdminToken, nil, "")
	var mresp struct {
		Machines []MachineInfo `json:"machines"`
	}
	if err := json.Unmarshal(body, &mresp); err != nil {
		t.Fatalf("machines JSON: %v（%s）", err, body)
	}
	if len(mresp.Machines) != 1 || mresp.Machines[0].Name != testMachineName {
		t.Fatalf("machines = %+v", mresp.Machines)
	}
	if mresp.Machines[0].Hostname != "web-01" || mresp.Machines[0].OS != "linux" {
		t.Fatalf("机器元信息 = %+v", mresp.Machines[0])
	}

	_, body = adminReq(t, r, http.MethodGet, "/api/clients", testAdminToken, nil, "")
	var cresp struct {
		Clients []ClientInfo `json:"clients"`
	}
	if err := json.Unmarshal(body, &cresp); err != nil {
		t.Fatalf("clients JSON: %v（%s）", err, body)
	}
	if len(cresp.Clients) != 1 || cresp.Clients[0].ID != "unknown-host" {
		t.Fatalf("clients = %+v", cresp.Clients)
	}
}

func TestAdminKick(t *testing.T) {
	r := startRelay(t, nil)
	agentSess, _ := dialAgent(t, r, testMachineName, testMachineToken)
	if r.srv.reg.Machine(testMachineName) == nil {
		t.Fatal("注册表应有机器")
	}

	resp, body := adminReq(t, r, http.MethodPost, "/api/machines/"+testMachineName+"/kick", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("kick = %d, want 200", resp.StatusCode)
	}
	var kresp struct {
		Kicked bool `json:"kicked"`
	}
	if err := json.Unmarshal(body, &kresp); err != nil || !kresp.Kicked {
		t.Fatalf("kick 响应 = %s (err %v)", body, err)
	}

	select {
	case <-agentSess.Done():
	case <-time.After(testTimeout):
		t.Fatal("踢下线后 agent 会话未关闭")
	}
	// 注册清理走正常路径（ReplaceMachine 归属校验）
	deadline := time.Now().Add(testTimeout)
	for r.srv.reg.Machine(testMachineName) != nil {
		if time.Now().After(deadline) {
			t.Fatal("踢下线后注册表未清理")
		}
		time.Sleep(10 * time.Millisecond)
	}

	// 未知机器 → 404
	resp, _ = adminReq(t, r, http.MethodPost, "/api/machines/nope/kick", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("未知机器 kick = %d, want 404", resp.StatusCode)
	}
}

func TestLoginCookieSecureOnlyUnderTLS(t *testing.T) {
	cfg := testConfig()
	cfg.applyDefaults()
	if err := cfg.Validate(); err != nil {
		t.Fatal(err)
	}
	srv := NewServer(cfg, slog.New(slog.NewTextHandler(io.Discard, nil)))
	tlsState := tls.ConnectionState{}

	login := func(overTLS bool) *http.Cookie {
		req := httptest.NewRequest(http.MethodPost, "/api/login",
			strings.NewReader(`{"token":"`+testAdminToken+`"}`))
		if overTLS {
			req.TLS = &tlsState
		}
		rec := httptest.NewRecorder()
		srv.handleLogin(rec, req)
		if rec.Code != http.StatusNoContent {
			t.Fatalf("登录状态码 = %d, want 204", rec.Code)
		}
		for _, c := range rec.Result().Cookies() {
			if c.Name == adminCookieName {
				return c
			}
		}
		t.Fatal("登录响应未携带 cookie")
		return nil
	}

	if c := login(true); !c.Secure {
		t.Fatal("TLS 下 cookie 应带 Secure")
	}
	if c := login(false); c.Secure {
		t.Fatal("非 TLS 下 cookie 不应带 Secure")
	}
}

func TestLoginRateLimitPerIP(t *testing.T) {
	cfg := testConfig()
	cfg.applyDefaults()
	if err := cfg.Validate(); err != nil {
		t.Fatal(err)
	}
	srv := NewServer(cfg, slog.New(slog.NewTextHandler(io.Discard, nil)))

	attempt := func(token, remote string) int {
		req := httptest.NewRequest(http.MethodPost, "/api/login", strings.NewReader(`{"token":"`+token+`"}`))
		req.RemoteAddr = remote
		rec := httptest.NewRecorder()
		srv.handleLogin(rec, req)
		return rec.Code
	}
	const ip = "203.0.113.7"
	for i := 0; i < loginFailLimit; i++ {
		if code := attempt("wrong-token", ip+":1234"); code != http.StatusUnauthorized {
			t.Fatalf("第 %d 次失败登录状态码 = %d, want 401", i+1, code)
		}
	}
	if code := attempt("wrong-token", ip+":1234"); code != http.StatusTooManyRequests {
		t.Fatalf("超过失败上限后状态码 = %d, want 429", code)
	}
	// 窗口内即使 token 正确也先拒绝，防止被限流者继续试探。
	if code := attempt(testAdminToken, ip+":1234"); code != http.StatusTooManyRequests {
		t.Fatalf("受限 IP 使用正确 token 状态码 = %d, want 429", code)
	}
	// 其他 IP 不受影响。
	if code := attempt(testAdminToken, "203.0.113.8:1234"); code != http.StatusNoContent {
		t.Fatalf("其他 IP 登录状态码 = %d, want 204", code)
	}
}

func TestLoginSuccessResetsFailureCount(t *testing.T) {
	cfg := testConfig()
	cfg.applyDefaults()
	if err := cfg.Validate(); err != nil {
		t.Fatal(err)
	}
	srv := NewServer(cfg, slog.New(slog.NewTextHandler(io.Discard, nil)))

	attempt := func(token string) int {
		req := httptest.NewRequest(http.MethodPost, "/api/login", strings.NewReader(`{"token":"`+token+`"}`))
		req.RemoteAddr = "203.0.113.9:1234"
		rec := httptest.NewRecorder()
		srv.handleLogin(rec, req)
		return rec.Code
	}
	for i := 0; i < loginFailLimit-1; i++ {
		if code := attempt("wrong-token"); code != http.StatusUnauthorized {
			t.Fatalf("第 %d 次失败登录状态码 = %d, want 401", i+1, code)
		}
	}
	if code := attempt(testAdminToken); code != http.StatusNoContent {
		t.Fatalf("正确 token 状态码 = %d, want 204", code)
	}
	// 成功登录已清零：再失败 loginFailLimit-1 次仍不应触发 429。
	for i := 0; i < loginFailLimit-1; i++ {
		if code := attempt("wrong-token"); code != http.StatusUnauthorized {
			t.Fatalf("清零后第 %d 次失败状态码 = %d, want 401", i+1, code)
		}
	}
}
