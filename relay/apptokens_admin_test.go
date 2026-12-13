package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
	"github.com/alpha/ada-vinci/internal/transport"
)

func startAppTokenRelay(t *testing.T) *testRelay {
	t.Helper()
	file := filepath.Join(t.TempDir(), "app-tokens.json")
	return startRelay(t, func(cfg *Config) {
		cfg.Auth.Mode = AuthModeAppToken
		cfg.Auth.ClientToken = ""
		cfg.Auth.AppTokensFile = file
	})
}

func newAppToken(t *testing.T, r *testRelay) string {
	t.Helper()
	store, err := r.srv.tokens()
	if err != nil {
		t.Fatalf("加载 token 存储: %v", err)
	}
	token, _, err := store.create("测试")
	if err != nil {
		t.Fatalf("创建 token: %v", err)
	}
	return token
}

func TestAppTokenModeClientAuth(t *testing.T) {
	r := startAppTokenRelay(t)
	token := newAppToken(t, r)

	sess := proto.NewSession(dialWS(t, r.wsURL+"/client", token), proto.RoleInitiator, nil)
	t.Cleanup(func() { sess.Close() })
	sendEvent(t, sess, proto.NewRegisterEvent(roleClient, ""))
	if got := waitEvent(t, sess); got["type"] != "registered" {
		t.Fatalf("app token 应能注册控制端，得到 %v", got)
	}
}

func TestAppTokenModeRejectsStaticClientToken(t *testing.T) {
	r := startAppTokenRelay(t)
	ctx, cancel := context.WithTimeout(context.Background(), testTimeout)
	defer cancel()
	_, err := transport.Dial(ctx, r.wsURL+"/client", transport.DialOptions{
		Header: http.Header{"Authorization": []string{"Bearer " + testClientToken}},
	})
	if err == nil {
		t.Fatal("app_token 模式下静态 client_token 必须被拒绝")
	}
}

func TestAppTokenModeKeepsAgentTokens(t *testing.T) {
	r := startAppTokenRelay(t)
	dialAgent(t, r, testMachineName, testMachineToken)
}

// TestTokenConnectionQuota 单个 token 不能占满全局连接池；释放后名额可复用。
func TestTokenConnectionQuota(t *testing.T) {
	file := filepath.Join(t.TempDir(), "app-tokens.json")
	r := startRelay(t, func(cfg *Config) {
		cfg.Auth.Mode = AuthModeAppToken
		cfg.Auth.ClientToken = ""
		cfg.Auth.AppTokensFile = file
		cfg.Limits.MaxConnectionsPerToken = 2
	})
	token := newAppToken(t, r)
	first := dialWS(t, r.wsURL+"/client", token)
	_ = dialWS(t, r.wsURL+"/client", token)

	dial := func() (*transport.WSTransport, error) {
		ctx, cancel := context.WithTimeout(context.Background(), testTimeout)
		defer cancel()
		return transport.Dial(ctx, r.wsURL+"/client", transport.DialOptions{
			Header: http.Header{"Authorization": []string{"Bearer " + token}},
		})
	}
	if _, err := dial(); err == nil {
		t.Fatal("超过 per-token 上限的连接应被拒绝")
	} else {
		var he *transport.HandshakeError
		if !errors.As(err, &he) || he.Status != http.StatusTooManyRequests {
			t.Fatalf("超限连接错误 = %v, want HTTP 429", err)
		}
	}

	first.Close()
	deadline := time.Now().Add(testTimeout)
	for {
		tr, err := dial()
		if err == nil {
			t.Cleanup(func() { tr.Close() })
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("释放连接后名额未恢复: %v", err)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestStaticModeTokenManagementDisabled(t *testing.T) {
	r := startRelay(t, nil) // 缺省 static 模式
	resp, body := adminReq(t, r, http.MethodGet, "/api/tokens", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusOK || !strings.Contains(string(body), `"disabled":true`) {
		t.Fatalf("static 列表 = %d %s, want 200 disabled", resp.StatusCode, body)
	}
	resp, body = adminReq(t, r, http.MethodPost, "/api/tokens", testAdminToken, nil,
		`{"label":"x"}`)
	if resp.StatusCode != http.StatusConflict ||
		!strings.Contains(string(body), "token_management_disabled") {
		t.Fatalf("static 创建 = %d %s, want 409", resp.StatusCode, body)
	}
	resp, _ = adminReq(t, r, http.MethodDelete, "/api/tokens/x", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusConflict {
		t.Fatalf("static 删除 = %d, want 409", resp.StatusCode)
	}
}

func TestAdminTokenLifecycle(t *testing.T) {
	r := startAppTokenRelay(t)

	resp, _ := adminReq(t, r, http.MethodGet, "/api/tokens", "", nil, "")
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("未鉴权列表 = %d, want 401", resp.StatusCode)
	}

	resp, body := adminReq(t, r, http.MethodPost, "/api/tokens", testAdminToken, nil,
		`{"label":"我的 Mac"}`)
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("创建 = %d, want 201（%s）", resp.StatusCode, body)
	}
	var created struct {
		Token string `json:"token"`
		ID    string `json:"id"`
		Label string `json:"label"`
	}
	if err := json.Unmarshal(body, &created); err != nil {
		t.Fatalf("创建响应: %v（%s）", err, body)
	}
	if !strings.HasPrefix(created.Token, appTokenPrefix) ||
		len(created.Token) != len(appTokenPrefix)+appTokenHexLen ||
		created.ID == "" || created.Label != "我的 Mac" {
		t.Fatalf("创建响应不完整: %+v", created)
	}

	// 新 token 必须能实际连上控制端。
	sess := proto.NewSession(dialWS(t, r.wsURL+"/client", created.Token),
		proto.RoleInitiator, nil)
	t.Cleanup(func() { sess.Close() })
	sendEvent(t, sess, proto.NewRegisterEvent(roleClient, ""))
	if got := waitEvent(t, sess); got["type"] != "registered" {
		t.Fatalf("新 token 应能注册，得到 %v", got)
	}

	// 列表只暴露元数据：不得包含明文 token 或 hash。
	resp, body = adminReq(t, r, http.MethodGet, "/api/tokens", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("列表 = %d, want 200", resp.StatusCode)
	}
	if strings.Contains(string(body), created.Token) || strings.Contains(string(body), "hash") {
		t.Fatalf("列表泄漏敏感字段: %s", body)
	}
	var listed struct {
		Tokens []struct {
			ID        string `json:"id"`
			Label     string `json:"label"`
			UseCount  int    `json:"use_count"`
			CreatedAt string `json:"created_at"`
		} `json:"tokens"`
		Limit int `json:"limit"`
	}
	if err := json.Unmarshal(body, &listed); err != nil {
		t.Fatalf("列表解析: %v（%s）", err, body)
	}
	if len(listed.Tokens) != 1 || listed.Tokens[0].ID != created.ID ||
		listed.Tokens[0].Label != "我的 Mac" || listed.Limit != maxAppTokens {
		t.Fatalf("列表内容不符: %+v", listed)
	}
	if listed.Tokens[0].UseCount == 0 {
		t.Fatal("使用后 use_count 应为正数")
	}

	resp, _ = adminReq(t, r, http.MethodDelete, "/api/tokens/"+created.ID,
		testAdminToken, nil, "")
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("删除 = %d, want 204", resp.StatusCode)
	}
	// 删除必须撤销既有连接，而不只是阻止新连接。
	select {
	case <-sess.Done():
	case <-time.After(testTimeout):
		t.Fatal("删除 token 后既有控制端连接应被关闭")
	}
	resp, _ = adminReq(t, r, http.MethodDelete, "/api/tokens/"+created.ID,
		testAdminToken, nil, "")
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("重复删除 = %d, want 404", resp.StatusCode)
	}

	// 删除后旧 token 不得再连上。
	ctx, cancel := context.WithTimeout(context.Background(), testTimeout)
	defer cancel()
	_, err := transport.Dial(ctx, r.wsURL+"/client", transport.DialOptions{
		Header: http.Header{"Authorization": []string{"Bearer " + created.Token}},
	})
	if err == nil {
		t.Fatal("删除后 token 必须失效")
	}
}

func TestAdminTokenLimitReturns409(t *testing.T) {
	r := startAppTokenRelay(t)
	store, err := r.srv.tokens()
	if err != nil {
		t.Fatal(err)
	}
	for i := 0; i < maxAppTokens; i++ {
		if _, _, err := store.create(""); err != nil {
			t.Fatal(err)
		}
	}
	resp, body := adminReq(t, r, http.MethodPost, "/api/tokens", testAdminToken, nil,
		`{"label":"超额"}`)
	if resp.StatusCode != http.StatusConflict {
		t.Fatalf("达到上限 = %d, want 409（%s）", resp.StatusCode, body)
	}
}

func TestAdminTokenBadRequest(t *testing.T) {
	r := startAppTokenRelay(t)
	resp, _ := adminReq(t, r, http.MethodPost, "/api/tokens", testAdminToken, nil, `{`)
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("坏 JSON = %d, want 400", resp.StatusCode)
	}
}

// 公网只读仪表盘也必须能管理控制端令牌（仍需 admin 鉴权）；踢人仍仅限本机。
func TestPublicDashboardTokenManagement(t *testing.T) {
	r := startAppTokenRelay(t)

	resp, _ := publicReq(t, r, http.MethodGet, "/api/tokens", "", nil, "")
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("公网未鉴权列表 = %d, want 401", resp.StatusCode)
	}
	resp, body := publicReq(t, r, http.MethodPost, "/api/tokens", testAdminToken, nil,
		`{"label":"公网生成"}`)
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("公网生成 = %d, want 201（%s）", resp.StatusCode, body)
	}
	var created struct {
		Token string `json:"token"`
		ID    string `json:"id"`
	}
	if err := json.Unmarshal(body, &created); err != nil || created.Token == "" {
		t.Fatalf("公网生成响应非法: %v（%s）", err, body)
	}
	resp, _ = publicReq(t, r, http.MethodGet, "/api/tokens", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("公网列表 = %d, want 200", resp.StatusCode)
	}
	resp, _ = publicReq(t, r, http.MethodDelete, "/api/tokens/"+created.ID,
		testAdminToken, nil, "")
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("公网删除 = %d, want 204", resp.StatusCode)
	}

	// 踢人仍只在管理面。
	resp, _ = publicReq(t, r, http.MethodPost,
		"/api/machines/"+testMachineName+"/kick", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("公网踢人 = %d, want 404", resp.StatusCode)
	}
}
