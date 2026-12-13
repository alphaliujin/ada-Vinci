package main

import (
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"
)

type discoveryResp struct {
	Machines []struct {
		Key             string `json:"key"`
		Name            string `json:"name"`
		Hostname        string `json:"hostname"`
		Identity        string `json:"identity"`
		OS              string `json:"os"`
		Arch            string `json:"arch"`
		AgentVersion    string `json:"agentVersion"`
		ConnectedAt     string `json:"connectedAt"`
		ConnectedForSec int64  `json:"connectedForSec"`
	} `json:"machines"`
}

func getDiscovery(t *testing.T, r *testRelay, base, token string) (*http.Response, []byte) {
	t.Helper()
	return httpReq(t, base, http.MethodGet, "/api/discovery/machines", token, nil, "")
}

func TestDiscoveryStaticModeAuthAndPayload(t *testing.T) {
	r := startRelay(t, nil)
	dialAgent(t, r, testMachineName, testMachineToken)

	resp, body := getDiscovery(t, r, r.adminURL, testClientToken)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("有效控制端令牌 = %d, want 200（%s）", resp.StatusCode, body)
	}
	var got discoveryResp
	if err := json.Unmarshal(body, &got); err != nil {
		t.Fatalf("响应非 JSON: %v", err)
	}
	if len(got.Machines) != 1 || got.Machines[0].Name != testMachineName {
		t.Fatalf("机器清单不符: %+v", got.Machines)
	}
	if got.Machines[0].Key != "web-01" || got.Machines[0].Identity != "web-01" {
		t.Fatalf("唯一键/展示标识不符: %+v", got.Machines[0])
	}
	if got.Machines[0].Hostname != "web-01" || got.Machines[0].OS != "linux" {
		t.Fatalf("字段不符: %+v", got.Machines[0])
	}
	if string(body) == "" || containsKey(body, "remoteAddr") || containsKey(body, "bytesToAgent") || containsKey(body, "clients") {
		t.Fatalf("响应含管理面字段: %s", body)
	}

	for name, token := range map[string]string{
		"匿名":    "",
		"被控端令牌": testMachineToken,
	} {
		resp, _ := getDiscovery(t, r, r.adminURL, token)
		if resp.StatusCode != http.StatusUnauthorized {
			t.Fatalf("%s = %d, want 401", name, resp.StatusCode)
		}
	}
}

// TestDiscoverySameGroupMachines 同一分组的在线机器必须逐台返回，
// 各自带唯一 key（主机名（私网IP）），控制端据此分别路由。
func TestDiscoverySameGroupMachines(t *testing.T) {
	r := startRelay(t, nil)
	dialAgent(t, r, testMachineName, testMachineToken) // hostname web-01
	dialAgentAs(t, r, testMachineName, testMachineToken, "laptop-02", "10.9.9.9")

	resp, body := getDiscovery(t, r, r.adminURL, testClientToken)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("发现接口 = %d（%s）", resp.StatusCode, body)
	}
	got := mustParse(t, body)
	if len(got.Machines) != 2 {
		t.Fatalf("同组两台机器应都返回，得到 %+v", got.Machines)
	}
	keys := map[string]bool{}
	for _, m := range got.Machines {
		if m.Name != testMachineName {
			t.Fatalf("分组名不符: %+v", m)
		}
		keys[m.Key] = true
	}
	if !keys["web-01"] || !keys["laptop-02（10.9.9.9）"] {
		t.Fatalf("唯一键不符: %+v", got.Machines)
	}
}

func TestDiscoveryAppTokenModeAuthAndNoUsageRecording(t *testing.T) {
	r := startAppTokenRelay(t)
	token := newAppToken(t, r)
	dialAgent(t, r, testMachineName, testMachineToken)

	store, err := r.srv.tokens()
	if err != nil {
		t.Fatal(err)
	}
	before := store.list()

	resp, body := getDiscovery(t, r, r.adminURL, token)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("有效 app token = %d, want 200（%s）", resp.StatusCode, body)
	}
	after := store.list()
	if len(after) != len(before) || after[0].UseCount != before[0].UseCount || after[0].LastUsedAt != nil {
		t.Fatalf("发现轮询不得记录用量: before=%+v after=%+v", before, after)
	}

	resp, _ = getDiscovery(t, r, r.adminURL, testClientToken)
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("app_token 模式下静态令牌 = %d, want 401", resp.StatusCode)
	}
}

func TestDiscoveryPublicListenerAndMachineLifecycle(t *testing.T) {
	r := startRelay(t, nil)
	base := strings.Replace(r.wsURL, "ws://", "http://", 1)

	resp, body := getDiscovery(t, r, base, testClientToken)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("公网监听器 = %d, want 200（%s）", resp.StatusCode, body)
	}
	if len(mustParse(t, body).Machines) != 0 {
		t.Fatal("未连接 agent 时应返回空清单")
	}

	sess, _ := dialAgent(t, r, testMachineName, testMachineToken)
	resp, body = getDiscovery(t, r, base, testClientToken)
	if resp.StatusCode != http.StatusOK || len(mustParse(t, body).Machines) != 1 {
		t.Fatalf("agent 注册后应出现在清单: %d %s", resp.StatusCode, body)
	}

	sess.Close()
	waitUntil(t, func() bool {
		_, b := getDiscovery(t, r, base, testClientToken)
		return len(mustParse(t, b).Machines) == 0
	})
}

func containsKey(body []byte, key string) bool {
	var m map[string]any
	if json.Unmarshal(body, &m) != nil {
		return false
	}
	var walk func(any) bool
	walk = func(v any) bool {
		switch x := v.(type) {
		case map[string]any:
			for k, vv := range x {
				if k == key || walk(vv) {
					return true
				}
			}
		case []any:
			for _, vv := range x {
				if walk(vv) {
					return true
				}
			}
		}
		return false
	}
	return walk(m)
}

func mustParse(t *testing.T, body []byte) discoveryResp {
	t.Helper()
	var got discoveryResp
	if err := json.Unmarshal(body, &got); err != nil {
		t.Fatalf("响应非 JSON: %v（%s）", err, body)
	}
	return got
}

func waitUntil(t *testing.T, cond func() bool) {
	t.Helper()
	for i := 0; i < 50; i++ {
		if cond() {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatal("条件未在超时内满足")
}

func startScopedRelay(t *testing.T) *testRelay {
	t.Helper()
	return startRelay(t, func(c *Config) {
		c.Access.MachineVisibility = machineVisibilityScoped
	})
}

func getDiscoveryWithHashes(t *testing.T, r *testRelay, token, hashes string) (*http.Response, []byte) {
	t.Helper()
	req, err := http.NewRequest(http.MethodGet, r.adminURL+"/api/discovery/machines", nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer "+token)
	if hashes != "" {
		req.Header.Set(machineTokenHashesHeader, hashes)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	return resp, body
}

func TestDiscoveryScopedFiltersByImportedHash(t *testing.T) {
	r := startScopedRelay(t)
	dialAgent(t, r, testMachineName, testMachineToken)
	dialAgentAs(t, r, testOtherMachineName, testOtherMachineToken, "web-02", "10.9.9.9")

	resp, body := getDiscoveryWithHashes(t, r, testClientToken, hashToken(testMachineToken))
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("发现接口 = %d（%s）", resp.StatusCode, body)
	}
	got := mustParse(t, body)
	if len(got.Machines) != 1 || got.Machines[0].Name != testMachineName {
		t.Fatalf("只应返回导入 token 的机器，得到 %+v", got.Machines)
	}
}

func TestDiscoveryScopedMissingHeaderReturnsNone(t *testing.T) {
	r := startScopedRelay(t)
	dialAgent(t, r, testMachineName, testMachineToken)

	resp, body := getDiscovery(t, r, r.adminURL, testClientToken)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("发现接口 = %d（%s）", resp.StatusCode, body)
	}
	if got := mustParse(t, body); len(got.Machines) != 0 {
		t.Fatalf("未导入 token 应返回空清单，得到 %+v", got.Machines)
	}
}

func TestDiscoveryScopedSharedTokenReturnsAll(t *testing.T) {
	r := startScopedRelay(t)
	dialAgent(t, r, testMachineName, testMachineToken)
	dialAgentAs(t, r, testMachineName, testMachineToken, "web-02", "10.9.9.9")

	resp, body := getDiscoveryWithHashes(t, r, testClientToken, hashToken(testMachineToken))
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("发现接口 = %d（%s）", resp.StatusCode, body)
	}
	if got := mustParse(t, body); len(got.Machines) != 2 {
		t.Fatalf("共用 token 的两台机器都应返回，得到 %+v", got.Machines)
	}
}

func TestDiscoveryScopedInvalidHeaderReturns400(t *testing.T) {
	r := startScopedRelay(t)
	dialAgent(t, r, testMachineName, testMachineToken)

	resp, body := getDiscoveryWithHashes(t, r, testClientToken, "not-a-hash")
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("非法哈希头 = %d, want 400（%s）", resp.StatusCode, body)
	}
}

func TestDiscoveryAllIgnoresHeader(t *testing.T) {
	r := startRelay(t, nil) // testConfig 为 all
	dialAgent(t, r, testMachineName, testMachineToken)

	resp, body := getDiscoveryWithHashes(t, r, testClientToken, "not-a-hash")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("all 模式应忽略非法头，得到 %d（%s）", resp.StatusCode, body)
	}
	if got := mustParse(t, body); len(got.Machines) != 1 {
		t.Fatalf("all 模式应返回全部机器，得到 %+v", got.Machines)
	}
}
