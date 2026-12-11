# 概览页服务器指标实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 概览页显示中转服务器的 CPU/负载、内存、磁盘、网络与运行时长，数据来自新增的 admin 只读接口。

**Architecture:** 在 relay 包内新增 `hostMetricsSampler` 抽象与 gopsutil 生产实现（带 1 秒缓存与网络速率差分）；`ServerDeps` 可注入假采集器；新增 `GET /api/host-metrics`；概览页新增四张指标卡并每 5 秒轮询。复用仓库已有的 `gopsutil/v4`，不新增依赖。

**Tech Stack:** Go 1.27、`github.com/shirou/gopsutil/v4`（cpu/mem/disk/net/load/host）、单文件内联 HTML/JS。

**Spec:** `docs/superpowers/specs/2026-12-11-overview-host-metrics-design.md`

## Global Constraints

- 接口 `GET /api/host-metrics` 必须挂 `adminAuth`；只返回聚合数值。
- CPU/内存/磁盘采集失败 → 500 `{"error":"metrics unavailable"}`；负载/网络失败只置对应 `*_available:false`。
- 网络速率 = 两次采样字节差 / 时间差；负差或零时间 → 0。
- 采集器 1 秒内返回缓存，避免并发刷新重复采样；首次 CPU 采样等待 200ms 取差值。
- 概览保留“被控在线 / 控制端在线”，新增四张指标卡；5 秒刷新，`document.hidden` 时跳过。
- 不新增依赖、不改 agent/协议；`go test ./...` 全绿。

## Review Focus

1. **指标正确性**：百分比计算、字节格式化、网络速率差分（负差/零间隔）不产生 NaN/Inf。
2. **失败隔离**：负载/网络失败不影响 CPU/内存/磁盘；接口失败页面显示“不可用”而不是卡死。
3. **鉴权**：未登录/无 admin 会话返回 401，不泄露机器指标。
4. **轮询与生命周期**：5 秒刷新只创建一次定时器；页面隐藏时跳过；退出登录不继续请求。
5. **布局**：四张指标卡在桌面 2×2/自适应、窄屏单列；进度条颜色阈值正确。

---

### Task 1: 指标采集器与纯函数

**Files:**
- Create: `relay/metrics.go`
- Create: `relay/metrics_test.go`

**Interfaces:**
- Produces:
  - `type hostMetrics struct { CPUPercent float64; CPUAvailable bool; Load1, Load5, Load15 float64; LoadAvailable bool; MemTotal, MemUsed uint64; MemPercent float64; DiskTotal, DiskUsed uint64; DiskPercent float64; NetRxPerSec, NetTxPerSec float64; NetRxTotal, NetTxTotal uint64; NetAvailable bool; UptimeSeconds uint64; SampledAt time.Time }`（JSON 字段见规格 §3）
  - `type hostMetricsSampler interface { snapshot(ctx context.Context) (hostMetrics, error) }`
  - `type gopsutilMetrics struct { … }`、`func newGopsutilMetrics() *gopsutilMetrics`
  - `func netRate(prev, cur uint64, seconds float64) float64`
  - `func percent(used, total uint64) float64`

- [ ] **Step 1: 写失败测试**

`relay/metrics_test.go`：

```go
func TestNetRate(t *testing.T) {
	cases := []struct{ prev, cur uint64; seconds, want float64 }{
		{0, 1000, 2, 500},
		{1000, 1000, 1, 0},
		{2000, 1000, 1, 0}, // 计数器回绕/重置
		{0, 1000, 0, 0},    // 零间隔
	}
	for _, c := range cases {
		if got := netRate(c.prev, c.cur, c.seconds); got != c.want {
			t.Fatalf("netRate(%d,%d,%v)=%v, want %v", c.prev, c.cur, c.seconds, got, c.want)
		}
	}
}

func TestPercent(t *testing.T) {
	if got := percent(50, 200); got != 25 { t.Fatalf("percent = %v", got) }
	if got := percent(1, 0); got != 0 { t.Fatalf("total=0 -> %v", got) }
	if got := percent(300, 200); got != 100 { t.Fatalf("clamp -> %v", got) }
}
```

- [ ] **Step 2: 运行确认失败**

Run: `go test ./relay -run 'TestNetRate|TestPercent' -v`
Expected: FAIL（未定义）。

- [ ] **Step 3: 实现采集器**

- `percent`：`total==0 → 0`；`used/total*100`，结果 clamp 到 `[0,100]`，保留 1 位小数可用 `math.Round(v*10)/10`。
- `netRate`：`seconds<=0 || cur<prev → 0`，否则 `float64(cur-prev)/seconds`。
- `gopsutilMetrics`：
  - 互斥锁 + `cache hostMetrics` + `cachedAt` + `lastNetRx/Tx` + `lastNetAt` + `cpuPrimed bool`。
  - 1 秒内直接返回缓存。
  - CPU：首次 `cpu.PercentWithContext(ctx, 0, false)` 后等待 200ms（可被 ctx 取消）再取一次；之后每次一次调用。
  - 内存：`mem.VirtualMemoryWithContext`；磁盘：`disk.UsageWithContext(ctx, "/")`；任一失败返回 error。
  - 网络：`net.IOCountersWithContext(ctx, false)` 汇总；失败置 `NetAvailable=false`、速率为 0；成功则按 `netRate` 与上次采样计算速率，更新累计值。
  - 负载：`load.AvgWithContext`；失败置 `LoadAvailable=false`。
  - 运行时长：`host.InfoWithContext`；失败置 0（不致命）。
  - `SampledAt = time.Now().UTC()`；仅在全量成功后更新缓存。

- [ ] **Step 4: 运行确认通过**

Run: `go test ./relay -run 'TestNetRate|TestPercent' -v && go build ./...`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add relay/metrics.go relay/metrics_test.go
git commit -m "feat(relay): 服务器指标采集器"
```

---

### Task 2: 指标接口与依赖注入

**Files:**
- Modify: `relay/metrics.go`（handler）
- Modify: `relay/server.go`（字段/默认依赖）
- Modify: `relay/admin.go`（路由）
- Create: `relay/metrics_admin_test.go`

**Interfaces:**
- Consumes: Task 1 的 `hostMetricsSampler`、`hostMetrics`。
- Produces:
  - `Server.metrics hostMetricsSampler`
  - `ServerDeps.Metrics hostMetricsSampler`（可选覆盖）
  - `func (s *Server) handleHostMetrics(w http.ResponseWriter, r *http.Request)`
  - 路由 `GET /api/host-metrics`（`adminAuth`）

- [ ] **Step 1: 写失败测试**

`relay/metrics_admin_test.go`：

```go
type fakeMetrics struct {
	m   hostMetrics
	err error
}
func (f *fakeMetrics) snapshot(context.Context) (hostMetrics, error) { return f.m, f.err }

func TestHostMetricsAPI(t *testing.T) {
	m := hostMetrics{CPUPercent: 12.5, CPUAvailable: true, MemTotal: 100, MemUsed: 40,
		MemPercent: 40, DiskTotal: 200, DiskUsed: 50, DiskPercent: 25,
		NetAvailable: true, LoadAvailable: true, UptimeSeconds: 99}
	srv := newServer(testConfig(), slog.New(slog.NewTextHandler(io.Discard, nil)), ServerDeps{Metrics: &fakeMetrics{m: m}})
	ts := rotateHTTP(t, srv)

	resp, body := httpReq(t, ts.URL, http.MethodGet, "/api/host-metrics", "", nil, "")
	if resp.StatusCode != http.StatusUnauthorized { t.Fatalf("unauth = %d", resp.StatusCode) }

	resp, body = httpReq(t, ts.URL, http.MethodGet, "/api/host-metrics", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusOK { t.Fatalf("auth = %d (%s)", resp.StatusCode, body) }
	for _, want := range []string{`"cpu_percent":12.5`, `"mem_percent":40`, `"disk_percent":25`, `"uptime_seconds":99`} {
		if !strings.Contains(body, want) { t.Fatalf("body 缺少 %s: %s", want, body) }
	}
}

func TestHostMetricsAPIError(t *testing.T) {
	srv := newServer(testConfig(), slog.New(slog.NewTextHandler(io.Discard, nil)), ServerDeps{Metrics: &fakeMetrics{err: errors.New("boom")}})
	ts := rotateHTTP(t, srv)
	resp, body := httpReq(t, ts.URL, http.MethodGet, "/api/host-metrics", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusInternalServerError { t.Fatalf("err = %d (%s)", resp.StatusCode, body) }
}
```

- [ ] **Step 2: 运行确认失败**

Run: `go test ./relay -run 'TestHostMetrics' -v`
Expected: FAIL（404 / 未定义）。

- [ ] **Step 3: 实现**

- `Server` 增加 `metrics hostMetricsSampler`；`ServerDeps` 增加 `Metrics`；`newServer` 在未注入时使用 `newGopsutilMetrics()`。
- Handler：`context.WithTimeout(r.Context(), 3*time.Second)` → `snapshot`；错误 `s.log.Warn("采集主机指标失败","err",err)` + 500 `{"error":"metrics unavailable"}`；成功 200 JSON。
- `registerAdminRoutes` 增加 `mux.HandleFunc("GET /api/host-metrics", s.adminAuth(s.handleHostMetrics))`。

- [ ] **Step 4: 运行确认通过**

Run: `go test ./relay -run 'TestHostMetrics|TestAdmin' -v`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add relay/metrics.go relay/server.go relay/admin.go relay/metrics_admin_test.go
git commit -m "feat(relay): 主机指标管理接口"
```

---

### Task 3: 概览页指标卡与轮询

**Files:**
- Modify: `relay/web/index.html`
- Modify: `relay/web_test.go`
- Modify: `README.md`

**Interfaces:**
- Consumes: `GET /api/host-metrics`。
- Produces DOM：`metricCpu`、`meterCpu`、`metricLoad`、`metricMem`、`metricMemSub`、`meterMem`、`metricDisk`、`metricDiskSub`、`meterDisk`、`metricNetRx`、`metricNetTx`、`metricNetTotal`。

- [ ] **Step 1: 写失败测试**

在 `relay/web_test.go` 的 `TestWebNsfocusTheme` 断言列表中加入：

```go
`id="metricCpu"`, `id="metricMem"`, `id="metricDisk"`, `id="metricNetRx"`,
`id="meterCpu"`, `/api/host-metrics`, `setInterval(loadHostMetrics, 5000)`,
```

- [ ] **Step 2: 运行确认失败**

Run: `go test ./relay -run TestWebNsfocusTheme -v`
Expected: FAIL（缺少指标元素）。

- [ ] **Step 3: 实现 UI**

- 概览视图在 `.stat-grid` 之后新增：

```html
<section class="metric-grid">
  <div class="metric-card">
    <div class="metric-head"><span>CPU</span><strong id="metricCpu">—</strong></div>
    <div class="meter"><div class="meter-fill" id="meterCpu"></div></div>
    <div class="sub" id="metricLoad">负载 —</div>
  </div>
  <div class="metric-card">
    <div class="metric-head"><span>内存</span><strong id="metricMem">—</strong></div>
    <div class="meter"><div class="meter-fill" id="meterMem"></div></div>
    <div class="sub" id="metricMemSub">—</div>
  </div>
  <div class="metric-card">
    <div class="metric-head"><span>磁盘</span><strong id="metricDisk">—</strong></div>
    <div class="meter"><div class="meter-fill" id="meterDisk"></div></div>
    <div class="sub" id="metricDiskSub">—</div>
  </div>
  <div class="metric-card">
    <div class="metric-head"><span>网络</span><strong id="metricNetRx">↓ —</strong></div>
    <div class="metric-rows">
      <div id="metricNetTx">↑ —</div>
      <div class="sub" id="metricNetTotal">累计 —</div>
    </div>
  </div>
</section>
```

- CSS：`.metric-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(240px,1fr));gap:16px;margin-bottom:24px}`；`.metric-card{background:#fff;border-radius:var(--radius);box-shadow:var(--shadow-card);padding:16px 20px}`；`.metric-head{display:flex;justify-content:space-between;align-items:baseline}`；`.metric-head strong{font-size:24px;line-height:32px;color:var(--font-title);font-variant-numeric:tabular-nums}`；`.meter{height:8px;background:var(--bg-disabled);border-radius:4px;overflow:hidden;margin:8px 0}`；`.meter-fill{height:100%;width:0;background:var(--primary-color);transition:width .3s}`；`.meter-fill.warn{background:var(--color-warning)}`；`.meter-fill.danger{background:var(--color-error)}`。
- `fmtBytes` 扩展到 GiB/TiB；新增 `fmtRate`。
- `loadHostMetrics()`：fetch 接口；失败时四个数值设为「不可用」、进度条归零；成功时填充百分比、`已用 / 总量`、负载、网络速率与累计。
- `setMeter(id, pct)`：宽度 clamp 0–100；`pct>=80` 加 `warn`、`>=90` 加 `danger`。
- `connect()` 中调用 `loadHostMetrics()`，并 `setInterval(loadHostMetrics, 5000)`（用模块级变量避免重复定时器）；`document.hidden` 时直接返回。
- README 概览说明补充指标与接口。

- [ ] **Step 4: 运行确认通过**

Run: `go test ./relay -run 'TestWeb' -v`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add relay/web/index.html relay/web_test.go README.md
git commit -m "feat(relay): 概览页服务器指标"
```

---

### Task 4: 浏览器验收与收尾

**Files:**
- Modify: `relay/web/index.html`（仅修发现问题）
- Modify: `docs/superpowers/specs/2026-12-11-overview-host-metrics-design.md`（状态改为已实现）

- [ ] **Step 1: 浏览器验收**

登录后在概览页确认：
- 四张指标卡显示 CPU%、内存/磁盘已用总量与百分比、网络上下行速率与累计、负载与运行时长；
- 首次加载 200ms 后 CPU 有值（不是恒 0）；5 秒后数值刷新；
- 进度条颜色在 ≥80% 橙色、≥90% 红色；
- 窄屏 375px 单列、无溢出；其它页面不受影响。

- [ ] **Step 2: 全量验证**

```bash
gofmt -l relay internal
go build ./...
go test ./... -count=1
```

Expected: 全部通过。

- [ ] **Step 3: 提交**

```bash
git add relay/web/index.html docs/superpowers/specs/2026-12-11-overview-host-metrics-design.md
git commit -m "fix(relay): 概览指标验收修正"
```

---

## Self-Review 记录

- 规格 §3–§5 的接口字段、采集、UI、轮询均有任务覆盖。
- Review Focus 的 5 类风险由纯函数测试、handler 测试与浏览器验收覆盖。
- 采集器可注入假实现，测试不依赖真实机器负载。
- 复用已有 gopsutil 依赖，无新增模块。
