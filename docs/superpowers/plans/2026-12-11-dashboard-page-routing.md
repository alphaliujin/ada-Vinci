# 仪表盘分页实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 把仪表盘从长页面改成 5 个 hash 路由页面，每页只显示本页内容。

**Architecture:** 只改 `relay/web/index.html` 与 `relay/web_test.go`。把现有区块分别包进 5 个 `.view` 容器，导航改为 `#/…` + `data-view`；一个约 30 行的原生 JS 路由按 hash 显示/隐藏页面并维护 active/aria-current。移动端导航改为第二行横向滚动。

**Tech Stack:** 单文件 HTML + 原生 CSS/JS，无构建步骤、无外部资源。

**Spec:** `docs/superpowers/specs/2026-12-11-dashboard-page-routing-design.md`

## Global Constraints

- 保留全部现有 DOM ID、事件绑定、接口路径与请求体。
- 页面：`overview`、`agents`、`controllers`、`tokens`、`mail`；默认 `overview`；未知 hash 回落概览。
- 导航项使用 `href="#/<view>"` 与 `data-view="<view>"`，当前项 `.active` + `aria-current="page"`。
- 同一时刻只显示一个 `.view`；切换不重新请求数据。
- 令牌卡片加载失败不再整体消失：500 显示「令牌存储不可用」，网络/401 显示「加载失败，请刷新」。
- 邮件页 503 显示禁用表单 + 「邮件未配置」；网络失败显示「加载失败，请刷新」。
- 移动端（≤720px）导航为第二行，横向滚动，不隐藏。
- 不引入依赖/外部资源；`go test ./...` 全绿。

## Review Focus

1. **页面隔离**：概览只有统计，被控页只有被控表，控制端页只有控制端表，令牌页只有两张令牌卡，邮件页只有 SMTP 表单。
2. **路由行为**：刷新 `#/agents` 停留在被控页；前进/后退生效；未知 hash 回落概览。
3. **功能不回归**：登录、SSE 更新、令牌生成/删除、邮件保存/测试仍工作。
4. **移动端**：375px 下五个导航项可达（第二行横向滚动），主区单列、表格可横滚。
5. **错误状态**：令牌/邮件加载失败时页内有可读提示，不是空白页。

---

### Task 1: 分页结构、路由与错误状态

**Files:**
- Modify: `relay/web/index.html`
- Modify: `relay/web_test.go`

**Interfaces:**
- 新增页面容器：`id="view-overview"`、`view-agents`、`view-controllers`、`view-tokens`、`view-mail`，均带 `class="view"` 与 `data-view`。
- 导航：`<a href="#/overview" data-view="overview">概览</a>` 等五项。
- 路由函数：`function showView(name)`，监听 `hashchange`，初始化时调用一次。

- [ ] **Step 1: 写失败测试**

在 `relay/web_test.go` 的 `TestWebNsfocusTheme` 断言列表中加入：

```go
`data-view="overview"`, `data-view="agents"`, `data-view="mail"`,
`href="#/agents"`, `id="view-overview"`, `id="view-tokens"`,
```

新增：

```go
func TestWebPageRouting(t *testing.T) {
	body := string(indexHTML)
	for _, want := range []string{
		`class="view"`, `id="view-agents"`, `id="view-controllers"`, `id="view-mail"`,
		`data-view="controllers"`, `data-view="tokens"`,
		`function showView(`, `addEventListener("hashchange"`, `aria-current`,
	} {
		if !strings.Contains(body, want) {
			t.Fatalf("页面缺少 %q", want)
		}
	}
}
```

- [ ] **Step 2: 运行确认失败**

Run: `go test ./relay -run 'TestWebNsfocusTheme|TestWebPageRouting' -v`
Expected: FAIL（缺少 `data-view` / `view-*` / 路由函数）。

- [ ] **Step 3: 重构页面容器与导航**

把 `<main class="page" id="overview">` 内的内容改成 5 个 `.view`：

```html
<main class="page">
  <section class="view" id="view-overview" data-view="overview">
    <h2 class="view-title">概览</h2>
    <section class="stat-grid">…两张统计卡…</section>
  </section>
  <section class="view" id="view-agents" data-view="agents" hidden>
    <section class="card">…被控卡片（`id="agents"` 可移到 view 上或保留在 card）…</section>
  </section>
  <section class="view" id="view-controllers" data-view="controllers" hidden>
    <section class="card">…控制端卡片…</section>
  </section>
  <section class="view" id="view-tokens" data-view="tokens" hidden>
    <h2 class="view-title">令牌</h2>
    <div class="token-grid" id="tokensGrid">…两张令牌卡…</div>
  </section>
  <section class="view" id="view-mail" data-view="mail" hidden>
    <section class="card" id="mailSection">…邮件表单…</section>
  </section>
</main>
```

- 导航改为：

```html
<nav class="nav-menu">
  <a class="active" href="#/overview" data-view="overview" aria-current="page">概览</a>
  <a href="#/agents" data-view="agents">被控端</a>
  <a href="#/controllers" data-view="controllers">控制端</a>
  <a href="#/tokens" data-view="tokens">令牌</a>
  <a href="#/mail" data-view="mail">邮件设置</a>
</nav>
```

- 移除令牌卡与邮件卡的初始 `style="display:none"`（页面可见性交给路由；卡片可用性交给加载函数）。
- `.card` 在 `.view` 内仍保留 `margin-bottom:24px`；概览页 `stat-grid` 已有下边距。

- [ ] **Step 4: 实现路由与错误状态**

在脚本中加入：

```js
const viewNames = ["overview", "agents", "controllers", "tokens", "mail"];
function currentView() {
  const m = location.hash.match(/^#\/([a-z]+)$/);
  return m && viewNames.includes(m[1]) ? m[1] : "overview";
}
function showView(name) {
  if (!viewNames.includes(name)) name = "overview";
  for (const v of document.querySelectorAll(".view")) v.hidden = v.dataset.view !== name;
  for (const a of document.querySelectorAll(".nav-menu a[data-view]")) {
    const on = a.dataset.view === name;
    a.classList.toggle("active", on);
    if (on) a.setAttribute("aria-current", "page");
    else a.removeAttribute("aria-current");
  }
  window.scrollTo(0, 0);
}
window.addEventListener("hashchange", () => showView(currentView()));
for (const a of document.querySelectorAll(".nav-menu a[data-view]")) {
  a.addEventListener("click", () => showView(a.dataset.view));
}
showView(currentView());
```

- 删除此前的导航 `click` 切换 active 的旧循环（被上面的路由取代）。
- `loadTokens`：网络错误 / 非 200 不再 `display="none"`，改为
  `$(cfg.limitId).textContent = "加载失败，请刷新";` 并保持卡片可见；500 分支不变。
- `loadMailSettings`：网络错误或非 200/503 时保持 `mailSection` 可见、禁用表单，
  `mailHint` 显示「加载失败，请刷新」；200/503 分支不变。

- [ ] **Step 5: 移动端导航样式**

在 `@media (max-width: 720px)` 中替换 `.nav-menu { display: none; }`：

```css
.topnav { flex-wrap: wrap; height: auto; min-height: 48px; }
.nav-menu {
  order: 3; flex-basis: 100%; margin-left: 0; height: 44px;
  overflow-x: auto; border-top: 1px solid rgba(255, 255, 255, .08);
}
.nav-menu a { height: 44px; padding: 0 16px; white-space: nowrap; }
.nav-title { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; }
```

并新增：

```css
.view-title { font-size: 20px; line-height: 28px; font-weight: 500; color: var(--font-title); margin-bottom: 16px; }
```

在 `@media (max-width: 480px)` 中隐藏 `.nav-title`，给状态与退出按钮留空间。

- [ ] **Step 6: 运行确认通过**

Run: `go test ./relay -run 'TestWeb' -v && go test ./relay -count=1`
Expected: PASS。

- [ ] **Step 7: 提交**

```bash
git add relay/web/index.html relay/web_test.go
git commit -m "feat(relay): 仪表盘按导航分页，每页只显示本页内容"
```

---

### Task 2: 浏览器验收与修正

**Files:**
- Modify: `relay/web/index.html`（仅修发现的问题）
- Modify: `docs/superpowers/specs/2026-12-11-dashboard-page-routing-design.md`（状态改为已实现）

- [ ] **Step 1: 桌面验收（1440×900）**

逐项点击五个导航：概览只有统计；被控端只有被控表；控制端只有控制端表；令牌只有两张令牌卡；邮件设置只有 SMTP 表单。检查 active/aria-current、卡片间距、无残留区块。

- [ ] **Step 2: 深链与历史**

- 直接打开 `/#agents`（或 `#/agents`）刷新，仍显示被控端；
- 依次切换后按浏览器后退/前进，页面跟随；
- 打开 `#/nope` 回落到概览。

- [ ] **Step 3: 移动端验收（375×812）**

- 第二行菜单可横向滚动，五项都可达；
- 主区单列，表格可横向滚动，操作列固定；
- 登录浮层不溢出。

- [ ] **Step 4: 功能回归**

登录 → 生成/删除控制端令牌 → 生成/删除被控端令牌 → 邮件保存 → SSE 状态更新 → 退出；控制台无登录后的 JS 报错。

- [ ] **Step 5: 提交**

```bash
gofmt -l relay internal
go build ./...
go test ./... -count=1
git add relay/web/index.html docs/superpowers/specs/2026-12-11-dashboard-page-routing-design.md
git commit -m "fix(relay): 分页验收修正"
```

---

## Self-Review 记录

- 设计 §2–§5 的页面、路由、错误状态、移动导航均有对应步骤。
- 五个页面容器与导航五项一一对应；默认/未知 hash 回落概览。
- 现有 ID 与事件保留；令牌/邮件加载失败改为页内提示。
- Review Focus 的 5 类风险由测试与手工验收覆盖。
