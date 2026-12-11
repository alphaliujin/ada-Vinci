# 被控端令牌生成与管理实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 在 ada-relay 仪表盘增加被控端令牌的生成/列表/删除，界面与控制端令牌一致，令牌以 `A-` 开头且不绑定机器名。

**Architecture:** 把控制端令牌的「SHA-256 摘要存储 + 原子落盘 + 列表/删除/用量」抽成通用 `hashedTokenStore`（按路径、上限、前缀参数化）；控制端与被控端各持一个懒加载实例。连接时按前缀路由：`A-` 只查被控端路径，`C-` 只查控制端路径，无前缀一律拒绝。动态被控端令牌注册时由 agent 提供机器名并做格式校验。

**Tech Stack:** Go 标准库、内嵌 HTML/原生 JS、现有测试工具。

**Spec:** `docs/superpowers/specs/2026-12-11-machine-token-management-design.md`

## Global Constraints

- 仅 Go 标准库与现有依赖；不新增第三方包。
- 令牌明文只出现在生成响应中一次；磁盘只存 SHA-256 摘要；列表/日志/页面不出现明文或摘要。
- 令牌文件写入 0600、原子写（临时文件 + Sync + Rename）；加载时不额外检查权限（与现有 app token store 一致）。
- 被控端令牌上限 100；控制端令牌上限 100。
- 令牌前缀：被控端 `A-`，控制端 `C-`，admin 无前缀。**所有无前缀 WS 令牌一律拒绝**；
  `static` 的 `client_token` 必须 `C-`，`auth.machines` 的 token 必须 `A-`。
- 三个被控端令牌接口都要求 `adminAuth`。
- 动态被控端令牌不绑定机器名；注册时机器名非空、无控制字符、≤128 个字符。
- 现有测试不得退化；`go test ./...` 全绿。

## Review Focus

1. **前缀与角色隔离**：所有无前缀 WS 令牌被拒绝；`A-` 不能用于控制端端点，`C-`
   不能用于被控端端点；静态配置也必须是 `A-`/`C-`（测试：`TestUnprefixedWSTokenRejected`、
   `TestDynamicTokenRoleMismatch`、`TestConfig` 前缀用例）。
2. **被控端 store 损坏**：只让 `A-` 令牌认证失败（401），静态机器与 `C-` 控制端令牌不受影响；不因加载失败创建文件（测试：`TestCorruptMachineTokenStore`）。
3. **机器名校验与清理**：空名/控制字符/超 128 字符被拒绝；合法 Unicode 名注册成功；断开清理使用实际注册名（测试：`TestDynamicMachineNameValidation`、`TestDynamicMachineRegistered`）。
4. **配置边界**：`auth.machines` 可为空；`app_tokens_file` 与 `machine_tokens_file` 同路径启动失败（测试：`TestConfigMachineTokenPaths`）。
5. **令牌保密**：列表/接口/日志无明文与摘要；文件 0600 且内容仅摘要（测试：`TestMachineTokenFileStoresHashOnly`、API 列表断言）。

---

### Task 1: 通用 hashedTokenStore 与控制端令牌前缀

**Files:**
- Create: `relay/hashedtokens.go`
- Modify: `relay/apptokens.go`
- Modify: `relay/apptokens_test.go`
- Modify: `relay/apptokens_admin_test.go`

**Interfaces:**
- Produces（`relay/hashedtokens.go`）：
  - `const tokenFileVersion = 1`
  - `var errTokenLimit = errors.New("token 数量已达上限")`
  - `type tokenEntry struct { ID, Label, Hash string; CreatedAt time.Time; LastUsedAt *time.Time; UseCount int }`（JSON 字段与现有一致）
  - `type tokenFile struct { Version int; Tokens []tokenEntry }`
  - `type hashedTokenStore struct { mu sync.Mutex; path string; max int; kind, prefix string; tokens []tokenEntry }`
  - `func loadHashedTokenStore(path string, max int, kind, prefix string) (*hashedTokenStore, error)`
  - `func (s *hashedTokenStore) create(label string) (string, tokenEntry, error)`
  - `func (s *hashedTokenStore) authenticate(token string) (bool, error)`
  - `func (s *hashedTokenStore) list() []tokenEntry`
  - `func (s *hashedTokenStore) delete(id string) (bool, error)`
  - `func (s *hashedTokenStore) count() int`
  - `func hashToken(token string) string`
  - `func normalizeLabel(label string) string`
- Produces（`relay/apptokens.go` 保留的兼容名）：
  - `const maxAppTokens = 100`、`const appTokenPrefix = "C-"`、`const appTokenHexLen = 64`
  - `var errAppTokenLimit = errTokenLimit`
  - `type appTokenEntry = tokenEntry`
  - `func loadAppTokenStore(path string) (*hashedTokenStore, error)` → `loadHashedTokenStore(path, maxAppTokens, "app token", appTokenPrefix)`
  - `func hashAppToken(token string) string { return hashToken(token) }`

- [ ] **Step 1: 更新现有测试断言并新增旧格式拒绝测试**

`relay/apptokens_test.go` 中 token 长度断言改为：

```go
if !strings.HasPrefix(token, appTokenPrefix) || len(token) != len(appTokenPrefix)+appTokenHexLen {
    t.Fatalf("token = %q，want %s 前缀 + %d 位十六进制", token, appTokenPrefix, appTokenHexLen)
}
```

`relay/apptokens_admin_test.go` 的 `len(created.Token) != appTokenHexLen` 做同样修改（补 `strings` import）。

新增：

```go
func TestAppTokenRejectsUnprefixed(t *testing.T) {
	path := filepath.Join(t.TempDir(), "app-tokens.json")
	legacy := "legacy-unprefixed-token"
	content := fmt.Sprintf(`{"version":1,"tokens":[{"id":"x","label":"old","hash":%q,"created_at":"2026-12-10T00:00:00Z","use_count":0}]}`, hashToken(legacy))
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil { t.Fatal(err) }
	if err := os.Chmod(path, 0o600); err != nil { t.Fatal(err) }
	store, err := loadAppTokenStore(path)
	if err != nil { t.Fatalf("loadAppTokenStore: %v", err) }
	if used, err := store.authenticate(legacy); used || err != nil {
		t.Fatalf("无前缀旧 token 必须失效: used=%v err=%v", used, err)
	}
	if used, _ := store.authenticate("C-" + legacy); used {
		t.Fatal("加了前缀但摘要不同的 token 不应命中")
	}
}
```

（补 `fmt`、`os`、`path/filepath`、`strings` import；`time` 若已在文件中则不用重复。）

- [ ] **Step 2: 运行确认失败**

Run: `go test ./relay -run 'TestAppToken|TestLoadAppToken|TestTokens' -v`
Expected: FAIL（前缀断言失败 / `loadAppTokenStore` 返回类型或 `hashToken` 未定义）。

- [ ] **Step 3: 抽取通用 store 并改造 apptokens.go**

- 新建 `relay/hashedtokens.go`：把 `appTokenEntry`/`appTokenFile`/`appTokenStore` 的结构与
  `load/create/authenticate/list/delete/count/saveLocked/hash/normalizeLabel` 迁移为通用实现；
  `create` 生成 `prefix + 64 位十六进制`，`Hash = hashToken(prefix+hex)`；错误信息用 `kind`。
- `authenticate` 先检查 `strings.HasPrefix(token, s.prefix)`，不匹配直接返回 `(false, nil)`，
  再按摘要常量时间比较；这样旧的无前缀条目即使摘要一致也不再可用。
- `relay/apptokens.go` 只保留：常量/别名/`loadAppTokenStore`/`hashAppToken`、
  `appTokenView` 与三个 handler（改为使用 `*hashedTokenStore`）。
- `saveLocked` 的文件名临时前缀可按 kind 区分（如 `.tokens-*.tmp`），权限 0600。
- 现有测试中的 `errAppTokenLimit` 比较依赖同一错误变量，保持 `var errAppTokenLimit = errTokenLimit`。

- [ ] **Step 4: 运行确认通过**

Run: `go test ./relay -run 'TestAppToken|TestLoadAppToken|TestTokens' -v`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add relay/hashedtokens.go relay/apptokens.go relay/apptokens_test.go relay/apptokens_admin_test.go
git commit -m "refactor(relay): 抽出通用 hashedTokenStore，控制端令牌加 C- 前缀"
```

---

### Task 2: 被控端令牌 store 与配置

**Files:**
- Create: `relay/machinetokens.go`
- Modify: `relay/config.go`
- Modify: `relay/config_test.go`

**Interfaces:**
- Produces（`relay/machinetokens.go`）：
  - `const maxMachineTokens = 100`
  - `var errMachineTokenLimit = errTokenLimit`
  - `type machineTokenEntry = tokenEntry`
  - `func loadMachineTokenStore(path string) (*hashedTokenStore, error)` → `loadHashedTokenStore(path, maxMachineTokens, "被控端令牌", "A-")`
- Produces（`relay/config.go`）：
  - `AuthConfig.MachineTokensFile string \`yaml:"machine_tokens_file"\``
  - `applyDefaults`：为空时设为 `"machine-tokens.json"`
  - `Validate`：不再要求 `auth.machines` 非空；`auth.mode: static` 时
    `client_token` 必须以 `C-` 开头；`auth.machines` 的每个 token 必须 `A-` 开头；
    `app_tokens_file` 与 `machine_tokens_file` 经 `filepath.Clean` 后相同 → 错误

- [ ] **Step 1: 写失败测试**

`relay/machinetokens_test.go`（新建）：

```go
func TestMachineTokenFileStoresHashOnly(t *testing.T) {
	path := filepath.Join(t.TempDir(), "machine-tokens.json")
	store, err := loadMachineTokenStore(path)
	if err != nil { t.Fatal(err) }
	token, entry, err := store.create("办公室主机")
	if err != nil { t.Fatal(err) }
	if !strings.HasPrefix(token, "A-") || entry.Label != "办公室主机" { t.Fatalf("token=%q entry=%+v", token, entry) }
	raw, err := os.ReadFile(path)
	if err != nil { t.Fatal(err) }
	if strings.Contains(string(raw), token) { t.Fatalf("文件不应包含明文 token") }
	if !strings.Contains(string(raw), hashToken(token)) { t.Fatalf("文件应包含摘要") }
	if info, _ := os.Stat(path); info.Mode().Perm() != 0o600 { t.Fatalf("权限 = %04o", info.Mode().Perm()) }
	reloaded, err := loadMachineTokenStore(path)
	if err != nil { t.Fatal(err) }
	if used, _ := reloaded.authenticate(token); !used { t.Fatal("重启后应可认证") }
}
```

`relay/config_test.go`：
- 把所有 YAML fixture 的 `client_token` 改为 `C-client-token-0123456789abcdef`，
  所有 `machines` token 改为 `A-machine-token-0123456789abcdef`；「short」用例改成
  `C-short` / `A-short`，继续测长度下限。
- 把「machines 为空」用例改为期望通过（`wantErr: ""`）。
- 新增前缀校验用例：`static` 模式下 `client_token: "client-token-..."` →
  错误含 `client_token`；`machines: {m: "machine-token-..."}` → 错误含 `auth.machines`。
- 新增同路径用例：

```go
func TestConfigMachineTokenPaths(t *testing.T) {
	base := `
listen: "127.0.0.1:0"
admin_listen: "127.0.0.1:8080"
tls: {mode: off}
auth:
  mode: app_token
  admin_token: "0123456789abcdef0123456789abcdef"
  app_tokens_file: "/tmp/shared.json"
  machine_tokens_file: "/tmp/shared.json"
  machines: {}
limits: {max_connections: 1, max_channels_per_conn: 1}
keepalive: {interval: 1s, timeout: 1s, register_timeout: 1s}
log: {level: info}
`
	if _, err := LoadConfig(writeCfg(t, base)); err == nil {
		t.Fatal("app_tokens_file 与 machine_tokens_file 同路径应被拒绝")
	}
	if _, err := LoadConfig(writeCfg(t, strings.Replace(base, `machine_tokens_file: "/tmp/shared.json"`, `machine_tokens_file: "/tmp/other.json"`, 1))); err != nil {
		t.Fatalf("不同路径应通过: %v", err)
	}
}
```

- [ ] **Step 2: 运行确认失败**

Run: `go test ./relay -run 'TestMachineToken|TestConfigMachineToken' -v`
Expected: FAIL（未定义 / 同路径未拒绝 / machines 为空仍报错）。

- [ ] **Step 3: 实现 store 与配置**

- `loadMachineTokenStore` 薄包装。
- `AuthConfig` 增加字段；`applyDefaults` 设默认值；`Validate` 删除 machines 非空检查，
  新增同路径检查（`filepath.Clean`）与前缀检查：`static` 模式的 `client_token`
  必须 `strings.HasPrefix(..., "C-")`，每个 machines token 必须 `A-` 开头。
- `relay.example.yaml` 的 `auth` 段增加注释占位（文档在 Task 6 完善也可，但本任务可先加字段）。

- [ ] **Step 4: 运行确认通过**

Run: `go test ./relay -run 'TestMachineToken|TestConfig' -v`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add relay/machinetokens.go relay/machinetokens_test.go relay/config.go relay/config_test.go
git commit -m "feat(relay): 被控端令牌存储与配置"
```

---

### Task 3: 认证路由与注册（A- 前缀、不绑定机器名）

**Files:**
- Modify: `relay/server.go`
- Modify: `relay/server_test.go`

**Interfaces:**
- Produces:
  - `Server.machineTokensOnce sync.Once`、`machineTokens *hashedTokenStore`、`machineTokensErr error`
  - `func (s *Server) machineTokenStore() (*hashedTokenStore, error)`（懒加载 `cfg.Auth.MachineTokensFile`）
  - `func normalizeMachineName(name string) (string, error)`：TrimSpace；空 → 错误；含 `unicode.IsControl` → 错误；超过 128 rune → 错误
  - `awaitRegister` 返回实际机器名：`func (s *Server) awaitRegister(...) (registeredMachine string, err error)`

- [ ] **Step 1: 写失败测试**

`relay/harness_test.go` 的常量改成带前缀：

```go
testClientToken  = "C-client-token-0123456789abcdef"
testMachineToken = "A-machine-token-0123456789abcdef"
```

`relay/server_test.go` 新增（使用 `startRelay` 的 mutate 设置临时 `MachineTokensFile`）：

```go
func TestDynamicMachineRegistered(t *testing.T) {
	path := filepath.Join(t.TempDir(), "machine-tokens.json")
	r := startRelay(t, func(c *Config) { c.Auth.MachineTokensFile = path })
	store, err := r.srv.machineTokenStore()
	if err != nil { t.Fatal(err) }
	token, _, err := store.create("测试机")
	if err != nil { t.Fatal(err) }
	sess := dialRaw(t, r, "/agent", token, proto.RoleAcceptor)
	sendEvent(t, sess, proto.NewRegisterEvent(roleAgent, "办公室主机"))
	got := waitEvent(t, sess)
	if got["type"] != "registered" || got["machineName"] != "办公室主机" {
		t.Fatalf("registered = %v", got)
	}
	if r.srv.reg.Machine("办公室主机") == nil { t.Fatal("注册表缺少动态机器名") }
}

func TestDynamicMachineNameValidation(t *testing.T) {
	path := filepath.Join(t.TempDir(), "machine-tokens.json")
	r := startRelay(t, func(c *Config) { c.Auth.MachineTokensFile = path })
	store, _ := r.srv.machineTokenStore()
	token, _, _ := store.create("t")
	for _, name := range []string{"", "bad\nname", strings.Repeat("x", 129)} {
		sess := dialRaw(t, r, "/agent", token, proto.RoleAcceptor)
		sendEvent(t, sess, proto.NewRegisterEvent(roleAgent, name))
		if got := waitEvent(t, sess); got["code"] != "INVALID_MACHINE_NAME" {
			t.Fatalf("name %q: got %v", name, got)
		}
	}
}

func TestDynamicTokenRoleMismatch(t *testing.T) {
	path := filepath.Join(t.TempDir(), "machine-tokens.json")
	r := startRelay(t, func(c *Config) { c.Auth.MachineTokensFile = path })
	store, _ := r.srv.machineTokenStore()
	token, _, _ := store.create("t")
	ctx, cancel := context.WithTimeout(context.Background(), testTimeout)
	defer cancel()
	_, err := transport.Dial(ctx, r.wsURL+"/client", transport.DialOptions{
		Header: http.Header{"Authorization": []string{"Bearer " + token}},
	})
	if err == nil || !strings.Contains(err.Error(), "403") {
		t.Fatalf("A- token 用于控制端应 403，得到 %v", err)
	}
}

func TestCorruptMachineTokenStore(t *testing.T) {
	path := filepath.Join(t.TempDir(), "machine-tokens.json")
	if err := os.WriteFile(path, []byte("{bad"), 0o600); err != nil { t.Fatal(err) }
	r := startRelay(t, func(c *Config) { c.Auth.MachineTokensFile = path })
	dialAgent(t, r, testMachineName, testMachineToken) // 静态机器不受影响
	ctx, cancel := context.WithTimeout(context.Background(), testTimeout)
	defer cancel()
	_, err := transport.Dial(ctx, r.wsURL+"/agent", transport.DialOptions{
		Header: http.Header{"Authorization": []string{"Bearer A-deadbeef"}},
	})
	if err == nil || !strings.Contains(err.Error(), "401") {
		t.Fatalf("store 损坏时 A- token 应 401，得到 %v", err)
	}
}

func TestUnprefixedWSTokenRejected(t *testing.T) {
	r := startRelay(t, nil)
	for _, endpoint := range []string{"/agent", "/client"} {
		ctx, cancel := context.WithTimeout(context.Background(), testTimeout)
		_, err := transport.Dial(ctx, r.wsURL+endpoint, transport.DialOptions{
			Header: http.Header{"Authorization": []string{"Bearer client-token-0123456789abcdef"}},
		})
		cancel()
		if err == nil || !strings.Contains(err.Error(), "401") {
			t.Fatalf("%s 无前缀 token 应 401，得到 %v", endpoint, err)
		}
	}
}
```

- [ ] **Step 2: 运行确认失败**

Run: `go test ./relay -run 'TestDynamic|TestCorruptMachine|TestUnprefixed' -v`
Expected: FAIL（未定义 / A- 未被识别）。

- [ ] **Step 3: 实现认证与注册**

- 增加机器令牌懒加载字段与方法。
- `classify`：先判断前缀，`A-`/`C-` 之外直接拒绝。
  - `C-`：`app_token` 模式查 app store；`static` 模式比对 `client_token`。
  - `A-`：先遍历 `auth.machines` 静态令牌；未命中再查机器 store（懒加载）。
  - 加载失败记日志并拒绝。
- `awaitRegister`：
  - 返回 `(machineName string, err error)`。
  - `tokenMachine != ""`：保持 `ev.MachineName != tokenMachine` → `MACHINE_MISMATCH`。
  - `tokenMachine == ""`：`normalizeMachineName(ev.MachineName)`，失败发送 `ErrorEvent{Code:"INVALID_MACHINE_NAME"}` 并关闭。
  - 注册、重连顶替、心跳、`RegisteredEvent` 均使用实际 `machineName`。
- `handleWS` 使用返回的机器名做 `RemoveMachine` 清理。

- [ ] **Step 4: 运行确认通过**

Run: `go test ./relay -run 'TestDynamic|TestCorruptMachine|TestUnprefixed|TestMachine|TestClient' -v`
Expected: PASS（现有 MACHINE_MISMATCH 等测试保持通过）。

- [ ] **Step 5: 提交**

```bash
git add relay/server.go relay/server_test.go
git commit -m "feat(relay): 被控端令牌认证与不绑定机器名注册"
```

---

### Task 4: 被控端令牌管理接口

**Files:**
- Modify: `relay/machinetokens.go`
- Modify: `relay/admin.go`
- Create: `relay/machinetokens_admin_test.go`

**Interfaces:**
- Produces:
  - `type machineTokenView struct { ID, Label string; CreatedAt time.Time; LastUsedAt *time.Time; UseCount int }`
  - `func (s *Server) handleMachineTokensList(w, r)`
  - `func (s *Server) handleMachineTokensCreate(w, r)`
  - `func (s *Server) handleMachineTokensDelete(w, r)`
  - 路由：`GET/POST /api/machine-tokens`、`DELETE /api/machine-tokens/{id}`（均 `adminAuth`）

- [ ] **Step 1: 写失败测试**

`relay/machinetokens_admin_test.go` 覆盖：
- 未鉴权 GET/POST/DELETE → 401。
- POST 返回 201，`token` 以 `A-` 开头；GET 列表含 label/limit=100，且响应不含 `hash`/明文。
- DELETE 后同一 token 无法再认证（调用 `r.srv.machineTokenStore().authenticate`）。
- 未知 id DELETE → 404。
- 造满 100 条后 POST → 409。

- [ ] **Step 2: 运行确认失败**

Run: `go test ./relay -run 'TestMachineTokens' -v`
Expected: FAIL（404/未注册路由）。

- [ ] **Step 3: 实现处理器与路由**

- 处理器与 app token 同构，使用 `s.machineTokenStore()`；错误 500；超限 409；
  日志只记录 id/label，不记录 token。
- 在 `registerAdminRoutes` 注册三条路由。

- [ ] **Step 4: 运行确认通过**

Run: `go test ./relay -run 'TestMachineTokens' -v`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add relay/machinetokens.go relay/machinetokens_admin_test.go relay/admin.go
git commit -m "feat(relay): 被控端令牌管理接口"
```

---

### Task 5: 仪表盘被控端令牌区

**Files:**
- Modify: `relay/web/index.html`
- Modify: `relay/web_test.go`

**Interfaces:**
- Consumes: `GET/POST /api/machine-tokens`、`DELETE /api/machine-tokens/{id}`。
- Produces DOM IDs：`machineTokensSection`、`machineTokenLimit`、`machineTokenLabel`、
  `machineTokenCreate`、`machineTokenOnce`、`machineTokens`。

- [ ] **Step 1: 写失败测试**

`TestWebMailSettings` 旁新增 `TestWebMachineTokens`，断言页面包含上述 ID、标题
「被控端令牌（Machine Token）」、提示「以 A- 开头」「不绑定机器名」「最多保存 100 个」，
并保留控制端令牌区的 ID 断言（`tokensSection`、`tokenLabel` 等）。

- [ ] **Step 2: 运行确认失败**

Run: `go test ./relay -run TestWebMachineTokens -v`
Expected: FAIL。

- [ ] **Step 3: 实现页面与 JS**

- 在控制端令牌区之后增加同布局 section（标题/上限/标签输入/生成/一次性明文/表格/说明）。
- 把现有渲染/创建/删除逻辑参数化为可复用函数，控制端与被控端各调用一次；控制端
  现有 ID、接口路径、文案保持不变。
- 说明文案：「把生成的令牌（以 A- 开头）填入被控端配置的 token 字段；机器名由
  被控端自己填写。令牌不绑定机器名，请只在可信设备上使用。明文只显示一次，最多
  保存 100 个。」

- [ ] **Step 4: 运行确认通过**

Run: `go test ./relay -run 'TestWeb' -v`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add relay/web/index.html relay/web_test.go
git commit -m "feat(relay): 仪表盘被控端令牌管理区"
```

---

### Task 6: 示例配置、文档与全量验证

**Files:**
- Modify: `relay.example.yaml`
- Modify: `README.md`
- Modify: `docs/superpowers/specs/2026-12-11-machine-token-management-design.md`（状态改为已批准/已实现）

- [ ] **Step 1: 更新示例与 README**

- `relay.example.yaml`：
  - `auth.machine_tokens_file` 注释占位（默认 `machine-tokens.json`；建议生产写
    `/var/lib/ada-relay/machine-tokens.json`）。
  - `client_token` 占位改成 `C-REPLACE_openssl_rand_hex_32`，`auth.machines`
    的占位改成 `A-REPLACE_openssl_rand_hex_32`，确保复制后能通过前缀校验。
- README 增加「被控端令牌」段与**破坏性升级说明**：
  - 所有无前缀 WS 令牌不再可用；升级前先把 `client_token` 改成 `C-` 开头、
    `auth.machines` 每个 token 改成 `A-` 开头，否则新版拒绝启动；
  - 旧动态控制端令牌失效，需先生成 `C-` 新令牌并更新控制端，升级后在仪表盘删除旧条目；
  - 仪表盘生成 `A-` 前缀被控端令牌，填入 agent 配置的 `token`，`name` 由 agent 填写；
  - 不绑定机器名的安全含义与「只在可信设备使用」；
  - 与控制端令牌同布局、同样只存摘要、最多 100 个；
  - 迁移：新令牌验证通过后再删除 `auth.machines` 静态项，可全部删空；
  - `app_tokens_file` 与 `machine_tokens_file` 不可同路径。

- [ ] **Step 2: 全量验证**

```bash
gofmt -l relay internal
go build ./...
go test ./... -count=1
```

Expected: `gofmt -l` 无输出；构建成功；全部测试 PASS。

- [ ] **Step 3: 提交**

```bash
git add relay.example.yaml README.md docs/superpowers/specs/2026-12-11-machine-token-management-design.md
git commit -m "docs(relay): 被控端令牌说明与示例"
```

---

## Self-Review 记录

- 规格 §5.1–§5.6 均有任务覆盖：通用 store（T1）、被控端 store/配置（T2）、认证与注册（T3）、API（T4）、UI（T5）、文档（T6）。
- 前缀规则贯穿：`C-`（T1）、`A-`（T2/T3）、admin 无前缀（不变）；无前缀 WS 令牌
  一律拒绝，配置校验覆盖静态令牌前缀（T2）；测试常量同步改为带前缀（T3）。
- 评审的 4 个歧义已写回规格：store 损坏只影响 `A-`、加载不查权限、允许空 machines、
  同路径拒绝。
- Review Focus 的 5 类输入均有对应测试任务。
- 类型/函数名在任务间一致：`hashedTokenStore`、`tokenEntry`、`loadMachineTokenStore`、`machineTokenStore()`、`normalizeMachineName`、`errTokenLimit`。
