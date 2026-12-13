package main

import (
	"bytes"
	"net/http"
	"strings"
	"testing"
)

func TestDashboardServed(t *testing.T) {
	r := startRelay(t, nil)

	// 公开可访问（数据接口仍是鉴权边界）
	resp, body := adminReq(t, r, http.MethodGet, "/", "", nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("仪表盘 = %d, want 200", resp.StatusCode)
	}
	if ct := resp.Header.Get("Content-Type"); !strings.HasPrefix(ct, "text/html") {
		t.Fatalf("Content-Type = %q", ct)
	}
	for _, want := range []string{"EventSource", "/api/events", "/api/machines", "m.identity", "被控（agents）", "控制端（Controller）"} {
		if !bytes.Contains(body, []byte(want)) {
			t.Errorf("页面缺少 %q", want)
		}
	}
	if !bytes.Contains(body, []byte("isLoopback")) {
		t.Error("页面缺少公网踢人按钮显隐逻辑")
	}

	// 未知路径 404（{$} 精确匹配 "/"）
	resp, _ = adminReq(t, r, http.MethodGet, "/nope", "", nil, "")
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("未知路径 = %d, want 404", resp.StatusCode)
	}
}

func TestWebNsfocusTheme(t *testing.T) {
	body := string(indexHTML)
	for _, want := range []string{
		`class="topnav"`, `class="nav-logo"`, `alt="NSFOCUS"`,
		`data:image/png;base64,`, `id="statMachines"`, `id="statClients"`,
		`class="page"`, `class="card"`, `class="stat-card"`,
		`--primary-color: #55A722`, `Pingfang SC`,
		`id="machines"`, `id="clients"`, `id="status"`,
		`id="machineTokensSection"`, `id="mailSection"`, `id="loginForm"`,
		`id="tokens"`, `id="tokensGrid"`, `<h1 class="nav-title">`,
		`$("statMachines").textContent`, `$("statClients").textContent`,
		`id="metricCpu"`, `id="metricMem"`, `id="metricDisk"`, `id="metricNetRx"`,
		`id="meterCpu"`, `/api/host-metrics`, `setInterval(loadHostMetrics, 5000)`,
		`data-view="overview"`, `data-view="connections"`, `data-view="mail"`,
		`href="#/connections"`, `id="view-overview"`, `id="view-tokens"`,
		`连接清单`,
	} {
		if !strings.Contains(body, want) {
			t.Fatalf("页面缺少 %q", want)
		}
	}
	for _, bad := range []string{`src="http`, `href="http`, `url(http`} {
		if strings.Contains(body, bad) {
			t.Fatalf("页面不应引用外部资源：%q", bad)
		}
	}
}

func TestWebPageRouting(t *testing.T) {
	body := string(indexHTML)
	for _, want := range []string{
		`class="view"`, `id="view-connections"`, `id="view-mail"`,
		`data-view="tokens"`, `id="agents"`, `id="controllers"`,
		`function showView(`, `addEventListener("hashchange"`, `aria-current`,
	} {
		if !strings.Contains(body, want) {
			t.Fatalf("页面缺少 %q", want)
		}
	}
}

func TestPublicReadOnlyDashboard(t *testing.T) {
	r := startRelay(t, nil)

	// 1) 仪表盘公开
	resp, body := publicReq(t, r, http.MethodGet, "/", "", nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("公网仪表盘 = %d, want 200", resp.StatusCode)
	}
	if ct := resp.Header.Get("Content-Type"); !strings.HasPrefix(ct, "text/html") {
		t.Fatalf("Content-Type = %q", ct)
	}
	for _, want := range []string{"EventSource", "/api/events"} {
		if !bytes.Contains(body, []byte(want)) {
			t.Errorf("页面缺少 %q", want)
		}
	}

	// 2) 数据接口未登录 401（含 SSE 路由注册证明）
	for _, path := range []string{"/api/machines", "/api/clients", "/api/events"} {
		resp, _ := publicReq(t, r, http.MethodGet, path, "", nil, "")
		if resp.StatusCode != http.StatusUnauthorized {
			t.Fatalf("公网 %s 无凭证 = %d, want 401", path, resp.StatusCode)
		}
	}

	// 3) 公网登录后 cookie 可读
	resp, _ = publicReq(t, r, http.MethodPost, "/api/login", "", nil, `{"token":"`+testAdminToken+`"}`)
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("公网登录 = %d, want 204", resp.StatusCode)
	}
	var cookie *http.Cookie
	for _, c := range resp.Cookies() {
		if c.Name == adminCookieName {
			cookie = c
		}
	}
	if cookie == nil {
		t.Fatal("公网登录未携带 cookie")
	}
	resp, _ = publicReq(t, r, http.MethodGet, "/api/machines", "", cookie, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("公网 cookie 访问 = %d, want 200", resp.StatusCode)
	}

	// 4) Bearer 也可读
	resp, _ = publicReq(t, r, http.MethodGet, "/api/clients", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("公网 Bearer 访问 = %d, want 200", resp.StatusCode)
	}

	// 5) 公网 kick 未注册
	resp, _ = publicReq(t, r, http.MethodPost,
		"/api/machines/"+testMachineName+"/kick", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("公网 kick = %d, want 404", resp.StatusCode)
	}
}

func TestWebAdminTokenRotate(t *testing.T) {
	r := startRelay(t, nil)

	// 登录页内嵌轮换按钮与提示行
	resp, body := publicReq(t, r, http.MethodGet, "/", "", nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("仪表盘 = %d, want 200", resp.StatusCode)
	}
	for _, want := range []string{`id="rotateToken"`, `id="rotateHint"`, `id="rotateConfirm"`, `id="rotateConfirmBtn"`, "发送轮换确认码到邮箱"} {
		if !bytes.Contains(body, []byte(want)) {
			t.Errorf("页面缺少 %q", want)
		}
	}

	// 无 mail 配置：公网匿名轮换返回 503（路由已注册，而非 404）
	resp, _ = publicReq(t, r, http.MethodPost, "/api/admin-token/rotate", "", nil, "")
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("公网 rotate = %d, want 503", resp.StatusCode)
	}
}

func TestWebMachineTokens(t *testing.T) {
	r := startRelay(t, nil)

	resp, body := publicReq(t, r, http.MethodGet, "/", "", nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("仪表盘 = %d, want 200", resp.StatusCode)
	}

	// 被控端令牌区：ID、标题与说明文案。
	for _, want := range []string{
		`id="machineTokensSection"`,
		`id="machineTokenLimit"`,
		`id="machineTokenLabel"`,
		`id="machineTokenCreate"`,
		`id="machineTokenOnce"`,
		`id="machineTokens"`,
		"被控端令牌（Machine Token）",
		"以 A- 开头",
		"不绑定机器名",
		"最多保存 100 个",
	} {
		if !bytes.Contains(body, []byte(want)) {
			t.Errorf("页面缺少 %q", want)
		}
	}

	// 保留控制端令牌区既有 ID 与文案（不回归）。
	for _, want := range []string{
		`id="tokensSection"`,
		`id="tokenLimit"`,
		`id="tokenLabel"`,
		`id="tokenCreate"`,
		`id="tokenOnce"`,
		`id="tokens"`,
		"控制端令牌（App Token）",
	} {
		if !bytes.Contains(body, []byte(want)) {
			t.Errorf("页面缺少控制端令牌元素 %q", want)
		}
	}
}

func TestWebMailSettings(t *testing.T) {
	r := startRelay(t, nil)

	// 仪表盘包含「邮件设置」区与表单元素。
	resp, body := publicReq(t, r, http.MethodGet, "/", "", nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("仪表盘 = %d, want 200", resp.StatusCode)
	}
	for _, want := range []string{
		`id="mailSection"`,
		`id="mailHost"`, `id="mailPort"`, `id="mailUser"`, `id="mailPass"`,
		`id="mailFrom"`, `id="mailTo"`, `id="mailSave"`, `id="mailTest"`, `id="mailHint"`,
		"邮件设置", "SMTP 主机", "发送测试邮件",
	} {
		if !bytes.Contains(body, []byte(want)) {
			t.Errorf("页面缺少 %q", want)
		}
	}

	// 无 mail 配置的测试服务器：带 admin 凭证的 GET /api/mail-settings 返回 503
	// （路由已注册并鉴权，而非 401/404），仪表盘据此禁用表单。
	resp, _ = publicReq(t, r, http.MethodGet, "/api/mail-settings", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("GET /api/mail-settings = %d, want 503", resp.StatusCode)
	}
}
