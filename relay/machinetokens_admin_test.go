package main

import (
	"encoding/json"
	"net/http"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func startMachineTokenRelay(t *testing.T) *testRelay {
	t.Helper()
	file := filepath.Join(t.TempDir(), "machine-tokens.json")
	return startRelay(t, func(cfg *Config) {
		cfg.Auth.MachineTokensFile = file
	})
}

// 未鉴权的三条管理接口都必须被 adminAuth 拦截。
func TestMachineTokensRequireAdminAuth(t *testing.T) {
	r := startMachineTokenRelay(t)
	cases := []struct {
		method, path, body string
	}{
		{http.MethodGet, "/api/machine-tokens", ""},
		{http.MethodPost, "/api/machine-tokens", `{"label":"x"}`},
		{http.MethodDelete, "/api/machine-tokens/does-not-matter", ""},
	}
	for _, c := range cases {
		resp, _ := adminReq(t, r, c.method, c.path, "", nil, c.body)
		if resp.StatusCode != http.StatusUnauthorized {
			t.Fatalf("%s %s 未鉴权 = %d, want 401", c.method, c.path, resp.StatusCode)
		}
	}
}

func TestMachineTokensLifecycle(t *testing.T) {
	r := startMachineTokenRelay(t)

	resp, body := adminReq(t, r, http.MethodPost, "/api/machine-tokens", testAdminToken, nil,
		`{"label":"办公室主机"}`)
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
	if !strings.HasPrefix(created.Token, machineTokenPrefix) ||
		len(created.Token) != len(machineTokenPrefix)+tokenHexLen ||
		created.ID == "" || created.Label != "办公室主机" {
		t.Fatalf("创建响应不完整: %+v", created)
	}

	// 列表只暴露元数据：不得包含明文 token 或 hash。
	resp, body = adminReq(t, r, http.MethodGet, "/api/machine-tokens", testAdminToken, nil, "")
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
			CreatedAt string `json:"created_at"`
		} `json:"tokens"`
		Limit int `json:"limit"`
	}
	if err := json.Unmarshal(body, &listed); err != nil {
		t.Fatalf("列表解析: %v（%s）", err, body)
	}
	if len(listed.Tokens) != 1 || listed.Tokens[0].ID != created.ID ||
		listed.Tokens[0].Label != "办公室主机" || listed.Limit != maxMachineTokens {
		t.Fatalf("列表内容不符: %+v", listed)
	}

	// 删除前先建立一条使用该动态 token 的 agent 连接，验证删除会撤销既有连接。
	sess, _ := dialAgent(t, r, "dynamic-host", created.Token)

	// 删除后同一 token 不能再通过存储认证。
	resp, _ = adminReq(t, r, http.MethodDelete, "/api/machine-tokens/"+created.ID,
		testAdminToken, nil, "")
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("删除 = %d, want 204", resp.StatusCode)
	}
	select {
	case <-sess.Done():
	case <-time.After(testTimeout):
		t.Fatal("删除被控端 token 后既有 agent 连接应被关闭")
	}
	store, err := r.srv.machineTokenStore()
	if err != nil {
		t.Fatal(err)
	}
	if used, _ := store.authenticate(created.Token); used {
		t.Fatal("删除后 token 必须失效")
	}

	// 未知 id 删除返回 404。
	resp, _ = adminReq(t, r, http.MethodDelete, "/api/machine-tokens/"+created.ID,
		testAdminToken, nil, "")
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("重复删除 = %d, want 404", resp.StatusCode)
	}
}

func TestMachineTokensLimitReturns409(t *testing.T) {
	r := startMachineTokenRelay(t)
	store, err := r.srv.machineTokenStore()
	if err != nil {
		t.Fatal(err)
	}
	for i := 0; i < maxMachineTokens; i++ {
		if _, _, err := store.create(""); err != nil {
			t.Fatal(err)
		}
	}
	resp, body := adminReq(t, r, http.MethodPost, "/api/machine-tokens", testAdminToken, nil,
		`{"label":"超额"}`)
	if resp.StatusCode != http.StatusConflict {
		t.Fatalf("达到上限 = %d, want 409（%s）", resp.StatusCode, body)
	}
	var payload struct {
		Error string `json:"error"`
	}
	if err := json.Unmarshal(body, &payload); err != nil || payload.Error != "token_limit" {
		t.Fatalf("409 响应体不符: %v（%s）", err, body)
	}
}
