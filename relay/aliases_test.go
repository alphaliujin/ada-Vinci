package main

import (
	"encoding/json"
	"net/http"
	"net/url"
	"strings"
	"testing"
)

func TestMachineAliasStorePersistsAndClears(t *testing.T) {
	path := t.TempDir() + "/machine-aliases.json"
	st, err := loadMachineAliasStore(path)
	if err != nil {
		t.Fatal(err)
	}
	if got := st.get("box"); got != "" {
		t.Fatalf("初始别名应为空，得到 %q", got)
	}
	if err := st.set("box", "办公室机器"); err != nil {
		t.Fatal(err)
	}
	reloaded, err := loadMachineAliasStore(path)
	if err != nil {
		t.Fatal(err)
	}
	if got := reloaded.get("box"); got != "办公室机器" {
		t.Fatalf("重启后别名 = %q", got)
	}
	if err := st.set("box", ""); err != nil {
		t.Fatal(err)
	}
	cleared, err := loadMachineAliasStore(path)
	if err != nil {
		t.Fatal(err)
	}
	if got := cleared.get("box"); got != "" {
		t.Fatalf("清除后别名应消失，得到 %q", got)
	}
}

func TestMachineAliasEndpointSyncsDashboardDiscoveryAndPersists(t *testing.T) {
	r := startRelay(t, nil)
	dialAgentAs(t, r, testMachineName, testMachineToken, "WIN-LA874NJ8C95", "10.67.58.241")
	key := "WIN-LA874NJ8C95（10.67.58.241）"
	path := "/api/discovery/machines/" + url.PathEscape(key) + "/alias"

	// 未授权（匿名/被控端令牌）拒绝。
	for _, token := range []string{"", testMachineToken} {
		resp, _ := publicReq(t, r, http.MethodPut, path, token, nil, `{"alias":"x"}`)
		if resp.StatusCode != http.StatusUnauthorized {
			t.Fatalf("token=%q 状态码 = %d, want 401", token, resp.StatusCode)
		}
	}

	resp, body := publicReq(t, r, http.MethodPut, path, testClientToken, nil,
		`{"alias":"办公室 Windows"}`)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("设置别名 = %d（%s）", resp.StatusCode, body)
	}

	// 管理面机器清单带别名。
	_, body = adminReq(t, r, http.MethodGet, "/api/machines", testAdminToken, nil, "")
	var mresp struct {
		Machines []MachineInfo `json:"machines"`
	}
	if err := json.Unmarshal(body, &mresp); err != nil {
		t.Fatalf("machines JSON: %v", err)
	}
	if len(mresp.Machines) != 1 || mresp.Machines[0].Alias != "办公室 Windows" {
		t.Fatalf("管理面别名不符: %+v", mresp.Machines)
	}

	// 发现接口同样带别名，供其它控制端展示。
	_, body = getDiscovery(t, r, r.adminURL, testClientToken)
	var dresp struct {
		Machines []struct {
			Key   string `json:"key"`
			Alias string `json:"alias"`
		} `json:"machines"`
	}
	if err := json.Unmarshal(body, &dresp); err != nil {
		t.Fatalf("discovery JSON: %v", err)
	}
	if len(dresp.Machines) != 1 || dresp.Machines[0].Alias != "办公室 Windows" {
		t.Fatalf("发现接口别名不符: %+v", dresp.Machines)
	}

	// 仪表盘 HTML 在被控表加入别名列（标识与系统之间）。
	_, page := adminReq(t, r, http.MethodGet, "/", "", nil, "")
	if !strings.Contains(string(page), "<th>标识</th><th>别名</th><th>系统</th>") {
		t.Fatal("仪表盘应包含别名列")
	}

	// 超长/含控制字符的别名拒绝。
	long := strings.Repeat("a", 65)
	for _, bad := range []string{long, "a\nb"} {
		payload, _ := json.Marshal(map[string]string{"alias": bad})
		resp, _ := publicReq(t, r, http.MethodPut, path, testClientToken, nil, string(payload))
		if resp.StatusCode != http.StatusBadRequest {
			t.Fatalf("非法别名 %q 状态码 = %d, want 400", bad, resp.StatusCode)
		}
	}

	// 空字符串清除别名。
	resp, body = publicReq(t, r, http.MethodPut, path, testClientToken, nil, `{"alias":""}`)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("清除别名 = %d（%s）", resp.StatusCode, body)
	}
	_, body = adminReq(t, r, http.MethodGet, "/api/machines", testAdminToken, nil, "")
	mresp = struct {
		Machines []MachineInfo `json:"machines"`
	}{}
	if err := json.Unmarshal(body, &mresp); err != nil {
		t.Fatal(err)
	}
	if mresp.Machines[0].Alias != "" {
		t.Fatalf("清除后别名应为空: %+v", mresp.Machines[0])
	}
}

func TestMachineAliasAppliesWhenMachineComesOnlineLater(t *testing.T) {
	r := startRelay(t, nil)
	key := "laptop-02（10.9.9.9）"
	path := "/api/discovery/machines/" + url.PathEscape(key) + "/alias"
	resp, body := publicReq(t, r, http.MethodPut, path, testClientToken, nil,
		`{"alias":"笔记本"}`)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("离线设置别名 = %d（%s）", resp.StatusCode, body)
	}
	dialAgentAs(t, r, testMachineName, testMachineToken, "laptop-02", "10.9.9.9")
	_, body = adminReq(t, r, http.MethodGet, "/api/machines", testAdminToken, nil, "")
	var mresp struct {
		Machines []MachineInfo `json:"machines"`
	}
	if err := json.Unmarshal(body, &mresp); err != nil {
		t.Fatal(err)
	}
	if len(mresp.Machines) != 1 || mresp.Machines[0].Alias != "笔记本" {
		t.Fatalf("上线后应显示已保存别名: %+v", mresp.Machines)
	}
}
