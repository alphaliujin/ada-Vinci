# 公网连接状态仪表盘 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 让 relay 的公网 HTTPS 监听提供只读连接状态仪表盘，admin token 登录后查看机器/客户端实时状态；踢机器仍仅限本机管理面。

**Architecture:** 把现有管理路由注册抽成 `registerAdminRoutes(mux, readOnly)`：本机 `AdminHandler()` 用全量，公网 `ServeWS()` 用只读（不挂 kick）。登录 cookie 在 TLS 请求下加 `Secure`；仪表盘页面在非回环来源隐藏踢人按钮。

**Tech Stack:** Go 1.27、`net/http` ServeMux（Go 1.22 模式路由）、`go:embed`、SSE、原生 JS。

**Spec:** `docs/superpowers/specs/2026-12-06-public-dashboard-design.md`

## Global Constraints

- 公网监听只注册只读路由；`POST /api/machines/{name}/kick` 不得出现在 `ServeWS` 的 mux 中。
- `admin_listen` 必须回环的配置校验（`relay/config.go`）保持不变。
- 不新增 token、配置字段或监听端口；不改 TLS 模式。
- Cookie 保留 `HttpOnly`、`SameSite=Lax`；`Secure` 仅当 `r.TLS != nil`。
- 仪表盘 HTML 可公开，但所有数据接口保持鉴权边界。
- 提交信息用中文、conventional 前缀（仓库既有风格）；测试门槛：`go test -race ./...`、`go vet ./...`、`gofmt -l .` 全绿/无输出。

## Review Focus

- 未登录从公网访问 `/api/machines`、`/api/clients`、`/api/events` 必须 401，不能因公网挂载而放开。
- 公网 `POST /api/machines/{name}/kick` 必须 404——路由根本没注册，不能只靠前端隐藏。
- TLS 下登录响应缺少 `Secure` cookie 会被中间人窃取；非 TLS 的本机管理面不能被强制 `Secure` 弄坏。
- 公网登录后，EventSource（只带 cookie、不带 Bearer）必须能通过 `/api/events` 鉴权。
- 路由抽取不得误伤本机管理面：dashboard、登录、kick 的既有测试必须全部保持通过。

---

### Task 0: 提交设计与计划文档

- [ ] **Step 1: 提交文档**

```bash
git add docs/superpowers/specs/2026-12-06-public-dashboard-design.md docs/superpowers/plans/2026-12-06-public-dashboard.md
git commit -m "docs: 公网连接状态仪表盘设计与实现计划"
```

---

### Task 1: 公网只读管理路由

**Files:**
- Modify: `relay/admin.go`（`AdminHandler` 附近）
- Modify: `relay/server.go:137-150`（`ServeWS`）
- Test: `relay/web_test.go`（新增 `TestPublicReadOnlyDashboard`）
- Test: `relay/admin_test.go`（抽出 `httpReq` / `publicReq` 辅助，无行为变化）

**Interfaces:**
- Produces: `func (s *Server) registerAdminRoutes(mux *http.ServeMux, readOnly bool)` — 注册 `GET /{$}`、`POST /api/login`、`POST /api/logout`、`GET /api/machines`、`GET /api/clients`、`GET /api/events`；仅 `readOnly=false` 时注册 kick。
- Produces（测试辅助）: `func httpReq(t *testing.T, baseURL, method, path, auth string, cookie *http.Cookie, body string) (*http.Response, []byte)`；`func publicReq(t *testing.T, r *testRelay, method, path, auth string, cookie *http.Cookie, body string) (*http.Response, []byte)`（`baseURL` 用 `r.wsURL`）。

- [ ] **Step 1: 抽出测试请求辅助**

将 `relay/admin_test.go` 的 `adminReq` 改为委托给新的 `httpReq(t, baseURL, ...)`；新增 `publicReq` 指向 `r.wsURL`。行为不变。

- [ ] **Step 2: 运行既有管理面测试确认重构无回归**

Run: `go test ./relay -run 'TestAdmin|TestDashboard'`
Expected: PASS（与重构前一致）

- [ ] **Step 3: 写失败测试 `TestPublicReadOnlyDashboard`**

```go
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
```

- [ ] **Step 4: 运行测试确认 RED**

Run: `go test ./relay -run TestPublicReadOnlyDashboard`
Expected: FAIL —— 公网 `/` 返回 404（尚未挂载）

- [ ] **Step 5: 实现路由抽取与公网挂载**

`relay/admin.go`：

```go
func (s *Server) registerAdminRoutes(mux *http.ServeMux, readOnly bool) {
	mux.HandleFunc("GET /{$}", s.handleDashboard)
	mux.HandleFunc("POST /api/login", s.handleLogin)
	mux.HandleFunc("POST /api/logout", s.handleLogout)
	mux.HandleFunc("GET /api/machines", s.adminAuth(s.handleMachines))
	mux.HandleFunc("GET /api/clients", s.adminAuth(s.handleClients))
	mux.HandleFunc("GET /api/events", s.adminAuth(s.handleEvents))
	if !readOnly {
		mux.HandleFunc("POST /api/machines/{name}/kick", s.adminAuth(s.handleKick))
	}
}

func (s *Server) AdminHandler() http.Handler {
	mux := http.NewServeMux()
	s.registerAdminRoutes(mux, false)
	return mux
}
```

`relay/server.go` 的 `ServeWS` 在 `/agent`、`/client` 之后调用 `s.registerAdminRoutes(mux, true)`。

- [ ] **Step 6: 运行测试确认 GREEN 并做本机回归**

Run: `go test ./relay -run 'TestPublicReadOnlyDashboard|TestAdmin|TestDashboard'`
Expected: PASS（含既有 `TestAdminKick`、`TestAdminCookieFlow`）

- [ ] **Step 7: 提交**

```bash
git add relay/admin.go relay/server.go relay/web_test.go relay/admin_test.go
git commit -m "feat(relay): 公网监听挂载只读管理路由"
```

---

### Task 2: TLS 登录 cookie 加 Secure

**Files:**
- Modify: `relay/admin.go`（`handleLogin`、`handleLogout`）
- Test: `relay/admin_test.go`（新增 `TestLoginCookieSecureOnlyUnderTLS`）

**Interfaces:**
- Consumes: `NewServer(cfg *Config, logger *slog.Logger) *Server`、`srv.handleLogin(w, r)`、`adminCookieName`。

- [ ] **Step 1: 写失败测试**

```go
func TestLoginCookieSecureOnlyUnderTLS(t *testing.T) {
	cfg := testConfig()
	cfg.applyDefaults()
	if err := cfg.Validate(); err != nil {
		t.Fatal(err)
	}
	srv := NewServer(cfg, slog.New(slog.NewTextHandler(io.Discard, nil)))

	login := func(tls bool) *http.Cookie {
		req := httptest.NewRequest(http.MethodPost, "/api/login",
			strings.NewReader(`{"token":"`+testAdminToken+`"}`))
		if tls {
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
```

需要的导入：`crypto/tls`（`var tlsState tls.ConnectionState`）、`log/slog`、`net/http/httptest`；`io`、`strings`、`testing` 已在文件中。

- [ ] **Step 2: 运行确认 RED**

Run: `go test ./relay -run TestLoginCookieSecureOnlyUnderTLS`
Expected: FAIL —— TLS 下 `Secure == false`

- [ ] **Step 3: 实现**

`handleLogin` 与 `handleLogout` 的 `http.Cookie` 字面量各加一行：

```go
Secure: r.TLS != nil,
```

其余属性（`HttpOnly`、`SameSite=Lax`、`Path`、`MaxAge`）不变。

- [ ] **Step 4: 运行确认 GREEN**

Run: `go test ./relay -run 'TestLoginCookieSecureOnlyUnderTLS|TestAdminCookieFlow'`
Expected: PASS

- [ ] **Step 5: 提交**

```bash
git add relay/admin.go relay/admin_test.go
git commit -m "fix(relay): TLS 下管理会话 cookie 加 Secure"
```

---

### Task 3: 公网页面隐藏踢人按钮

**Files:**
- Modify: `relay/web/index.html`
- Test: `relay/web_test.go`

**Interfaces:**
- Consumes: 嵌入的 `indexHTML`（`go:embed web/index.html`）。

- [ ] **Step 1: 在 `TestDashboardServed` 增加失败断言**

```go
if !bytes.Contains(body, []byte("isLoopback")) {
	t.Error("页面缺少公网踢人按钮显隐逻辑")
}
```

- [ ] **Step 2: 运行确认 RED**

Run: `go test ./relay -run TestDashboardServed`
Expected: FAIL —— 页面缺少 `isLoopback`

- [ ] **Step 3: 实现页面显隐**

在 `const $ = (id) => document.getElementById(id);` 之后加入：

```js
const isLoopback = ["127.0.0.1", "localhost", "::1", "[::1]"].includes(location.hostname);
```

`renderMachines` 中：表头 `<th></th>` 与每行的踢人 `<td>` 仅在 `isLoopback` 为真时拼接；其余列不变。事件绑定循环无需改（无按钮时 `querySelectorAll` 为空）。

- [ ] **Step 4: 运行确认 GREEN**

Run: `go test ./relay -run 'TestDashboardServed|TestPublicReadOnlyDashboard'`
Expected: PASS

- [ ] **Step 5: 提交**

```bash
git add relay/web/index.html relay/web_test.go
git commit -m "feat(relay): 公网仪表盘隐藏踢人按钮"
```

---

### Task 4: 全量门槛

- [ ] **Step 1: 跑全量测试与静态检查**

Run: `go test -race ./...`
Expected: PASS

Run: `go vet ./...`
Expected: 无输出

Run: `gofmt -l .`
Expected: 无输出（若有输出，`gofmt -w <files>` 后重跑并提交）

- [ ] **Step 2: 若有格式修正则提交**

```bash
git add -A
git commit -m "style(relay): gofmt"
```

（无输出则跳过本步。）

---

### Task 5: 生产部署与验收

**Files:**
- Build artifact: `build/deploy/ada-relay`

- [ ] **Step 1: 构建 linux/amd64 二进制**

Run: `CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -o build/deploy/ada-relay ./relay`
Run: `shasum -a 256 build/deploy/ada-relay && file build/deploy/ada-relay`
Expected: ELF 64-bit x86-64, statically linked；记下 sha256 供下一步校验。

- [ ] **Step 2: 上传并在服务器安装**

Run: `workbench upload build/deploy/ada-relay /tmp/ --instance-id i-bp18l7ynhelr0wddfhxk -f`

Run（`EXPECT` 替换为 Step 1 的 sha256）：

```bash
workbench exec --instance-id i-bp18l7ynhelr0wddfhxk --timeout 60 --command 'set -e; EXPECT=<sha256>; GOT=$(sha256sum /tmp/ada-relay | awk "{print \$1}"); [ "$GOT" = "$EXPECT" ] || { echo "checksum mismatch"; exit 1; }; install -m 0755 /tmp/ada-relay /usr/local/bin/ada-relay.new; TS=$(date +%Y%m%d-%H%M%S); cp -a /usr/local/bin/ada-relay "/root/ada-relay.prev-$TS"; mv /usr/local/bin/ada-relay.new /usr/local/bin/ada-relay; systemctl restart ada-relay; sleep 1; systemctl is-active ada-relay; sha256sum /usr/local/bin/ada-relay; echo "backup: /root/ada-relay.prev-$TS"; rm -f /tmp/ada-relay'
```

Expected: `active` + 新 sha256 与本地一致 + 打印备份路径。

- [ ] **Step 3: 服务器侧验收（token 不回显）**

```bash
workbench exec --instance-id i-bp18l7ynhelr0wddfhxk --timeout 30 --command 'ADMIN=$(awk "/admin_token:/{print \$2}" /etc/ada-relay/relay.yaml | tr -d "\""); echo "root:$(curl -s -o /dev/null -w "%{http_code}" https://relay.zaowu.team/)"; echo "machines-noauth:$(curl -s -o /dev/null -w "%{http_code}" https://relay.zaowu.team/api/machines)"; echo "machines-auth:$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $ADMIN" https://relay.zaowu.team/api/machines)"; echo "kick:$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Authorization: Bearer $ADMIN" https://relay.zaowu.team/api/machines/x/kick)"; echo "secure-cookie:$(curl -s -D - -o /dev/null -X POST -H "Content-Type: application/json" -d "{\"token\":\"$ADMIN\"}" https://relay.zaowu.team/api/login | grep -ci "^set-cookie:.*secure")"; echo "local-admin:$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $ADMIN" http://127.0.0.1:8080/api/machines)"; echo "client:$(curl -s -o /dev/null -w "%{http_code}" https://relay.zaowu.team/client)"; echo "agent:$(curl -s -o /dev/null -w "%{http_code}" https://relay.zaowu.team/agent)"'
```

Expected：`root:200`、`machines-noauth:401`、`machines-auth:200`、`kick:404`、`secure-cookie:1`、`local-admin:200`、`client:401`、`agent:401`。

- [ ] **Step 4: 浏览器验收（用户执行）**

打开 `https://relay.zaowu.team/` → 输入 admin token → 应看到机器/客户端两张实时表；公网页面无“踢下线”按钮；本机 `http://127.0.0.1:8080/` 仍保留踢人按钮。

---

## Self-Review

- Spec coverage：公网只读路由（Task 1）、Secure cookie（Task 2）、公网隐藏 kick（Task 3）、门槛（Task 4）、部署验收（Task 5）——无缺口。
- 类型一致性：`registerAdminRoutes(mux, readOnly)` 在 `AdminHandler` 与 `ServeWS` 两处使用；`httpReq`/`publicReq` 签名一致。
- Review Focus 五项分别由 Task 1（1、2、4）、Task 2（3）、既有管理面测试（5）覆盖。
