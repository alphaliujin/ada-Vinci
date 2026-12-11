# 仪表盘绿盟 UI 5.0 改版实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 把 ada-relay 内嵌仪表盘改成绿盟 UI 5.0 风格（浅色卡片 + 深色顶栏 + 品牌绿），不改变任何功能。

**Architecture:** 只改 `relay/web/index.html`（内联 CSS/HTML/少量 JS）与 `relay/web_test.go`。保留全部现有 DOM ID、接口与事件；新增顶栏、锚点导航、统计卡与卡片容器；用规范 CSS 变量统一字体、颜色、间距、表格与表单。

**Tech Stack:** 单文件 HTML + 原生 CSS/JS，无构建步骤、无外部资源。

**Spec:** `docs/superpowers/specs/2026-12-11-dashboard-nsfocus-redesign-design.md`

## Global Constraints

- 主色 `#55A722`、悬停 `#68B92E`、按下 `#398013`、选中底 `#EEF6E8`。
- 顶栏 `#26303A` 高 48px；页面 `#F7F8FA`；卡片 `#FFFFFF`、4px 圆角、`0 0 16px rgba(0,0,0,.06)`。
- 字体 `'Pingfang SC','Helvetica Neue',sans-serif`；正文 14px/22px；标题 `#2E2E2E`、正文 `#535353`、辅助 `#7E7E7E`、提示 `#AAAAAA`。
- 页面左右边距 24px，最大宽度 1280px 居中；间距只用 4 的倍数。
- 组件边框 `#DEE0E3`、分割线 `#EBEEF2`；输入框高 32px；主按钮高 32px。
- 表格表头 `#F7F8FA`、行高 46px、悬停 `#F7F8FA`、分割线 `#EBEEF2`。
- 保留现有全部 DOM ID 与 JS 事件；不引外部字体/图标库/CDN/框架；不使用 emoji。
- Logo 使用规范提供的 `logo-堆叠星星.png`（40×32），base64 内嵌。
- `go test ./relay -run TestWeb` 与 `go test ./...` 全绿。

## Review Focus

1. **功能不回归**：所有现有 ID、SSE 状态、令牌生成/删除、邮件保存/测试、登录/退出仍工作（测试与浏览器操作）。
2. **层级与可读性**：页面标题、卡片标题、表头、正文、辅助文字层级清楚；空状态不拥挤。
3. **窄屏**：375px 下卡片单列、表格可横向滚动、导航菜单隐藏、按钮不溢出。
4. **规范一致性**：颜色/字号/间距/圆角取自设计文档，不使用近似值或纯黑纯白灰。
5. **Logo 内嵌**：`img` 使用 data URI、40×32、`alt="NSFOCUS"`，页面无外部请求。

---

### Task 1: 仪表盘视觉重构

**Files:**
- Modify: `relay/web/index.html`
- Modify: `relay/web_test.go`

**Interfaces:**
- 保留所有现有 ID：`machines`、`clients`、`tokensSection`、`tokenLimit`、`tokenLabel`、`tokenCreate`、`tokenOnce`、`tokens`、`machineTokensSection`、`machineTokenLimit`、`machineTokenLabel`、`machineTokenCreate`、`machineTokenOnce`、`machineTokens`、`mailSection`、`mailHost`/`mailPort`/`mailUser`/`mailPass`/`mailFrom`/`mailTo`/`mailSave`/`mailTest`/`mailHint`、`status`、`logout`、`token`、`loginForm`、`loginErr`、`rotateToken`、`rotateHint`。
- 新增 ID：`statMachines`、`statClients`。
- 新增结构标记：`header.topnav`、`img.nav-logo`、`main.page`、`section.stat-card`、`section.card`、`div.table-wrap`。

- [ ] **Step 1: 写失败测试**

在 `relay/web_test.go` 增加：

```go
func TestWebNsfocusTheme(t *testing.T) {
	body := string(indexHTML)
	for _, want := range []string{
		`class="topnav"`, `class="nav-logo"`, `alt="NSFOCUS"`,
		`data:image/png;base64`, `id="statMachines"`, `id="statClients"`,
		`class="page"`, `class="card"`, `class="stat-card"`,
		`--primary-color: #55A722`, `Pingfang SC`,
		`id="machines"`, `id="machineTokensSection"`, `id="mailSection"`, `id="loginForm"`,
	} {
		if !strings.Contains(body, want) {
			t.Fatalf("页面缺少 %q", want)
		}
	}
}
```

- [ ] **Step 2: 运行确认失败**

Run: `go test ./relay -run TestWebNsfocusTheme -v`
Expected: FAIL（缺少新标记）。

- [ ] **Step 3: 重构 HTML/CSS/JS**

**CSS**：用规范变量重写 `<style>`：

```css
:root{
  --primary-color:#55A722; --primary-hover:#68B92E; --primary-active:#398013; --primary-selected:#EEF6E8;
  --bg-page:#F7F8FA; --bg-disabled:#F0F1F3; --border-component:#DEE0E3; --border-divider:#EBEEF2;
  --font-title:#2E2E2E; --font-body:#535353; --font-secondary:#7E7E7E; --font-hint:#AAAAAA;
  --color-warning:#FA8C16; --color-error:#EC4F4F; --color-info:#0072EE;
  --shadow-card:0 0 16px rgba(0,0,0,.06); --shadow-float:0 2px 12px rgba(0,0,0,.16);
  --nav-bg:#26303A; --radius:4px;
}
```

- `body`：浅色背景、`font-family:'Pingfang SC','Helvetica Neue',sans-serif`、14px/22px、`#535353`。
- `.topnav`：48px、`#26303A`、横向 flex；logo 40×32、左边距 24px、右间距 16px；标题白色 16px Medium；菜单项 14px `rgba(255,255,255,.65)`，悬停/选中白色、选中背景品牌绿；右侧状态与退出按钮。
- `.page`：`max-width:1280px;margin:0 auto;padding:24px`。
- `.stat-grid`：`display:grid;grid-template-columns:repeat(auto-fit,minmax(200px,1fr));gap:16px`；
  `.stat-card`：白底、4px 圆角、卡片阴影、padding 16；数值 24px Medium `#2E2E2E`，标签 14px `#7E7E7E`。
- `.card`：白底、4px 圆角、卡片阴影、`margin-bottom:24px`；`.card-head` 高 56px、padding 0 20px、标题 16px Medium。
- `.table-wrap{overflow-x:auto}`；`table{width:100%;border-collapse:collapse}`；
  `th{height:46px;padding:0 16px;background:#F7F8FA;font:500 14px ...;color:#2E2E2E;text-align:left}`；
  `td{height:46px;padding:0 16px;border-bottom:1px solid #EBEEF2;color:#535353}`；
  `tbody tr:hover td{background:#F7F8FA}`；ID 列用 `.mono{font-family:ui-monospace,...;font-size:12px;color:#7E7E7E}`。
- 按钮：`button` 基础 32px 高、14px、4px 圆角；`.btn-primary` 绿底白字；`.btn-secondary` 白底描边；`.btn-danger` 白底红字红边；`.btn-sm` 24px 高、padding 0 8px；`:disabled` 灰底灰字；`:focus-visible` 2px 品牌绿轮廓。
- 输入：32px 高、白底、`#DEE0E3` 边框、聚焦品牌绿；`label` 用 14px `#2E2E2E`，字段纵向排列、gap 4px；占位符 `#AAAAAA`。
- `.once`：`#EEF6E8` 背景、`#CFE6C0` 边框、等宽字体、4px 圆角。
- `#login` 遮罩 `rgba(0,0,0,.4)`；表单白卡、宽 360px、padding 24、阴影 `--shadow-float`、标题 20px。
- `#status` 用圆点伪元素；`#status[data-state="on"]` 绿色、`[data-state="warn"]` 橙色。
- `@media (max-width:720px)`：`.page{padding:16px}`、导航菜单隐藏、统计卡单列、登录卡宽 `calc(100vw - 32px)`。
- `@media (min-width:1100px)`：`.token-grid{display:grid;grid-template-columns:1fr 1fr;gap:24px}`。

**HTML**：顶栏 + 主区结构：

```html
<header class="topnav">
  <img class="nav-logo" src="data:image/png;base64,__LOGO_B64__" alt="NSFOCUS" width="40" height="32">
  <span class="nav-title">ada-relay</span>
  <nav class="nav-menu">
    <a class="active" href="#overview">概览</a>
    <a href="#agents">被控端</a><a href="#controllers">控制端</a><a href="#tokensGrid">令牌</a>
  </nav>
  <div class="nav-right"><span id="status" data-state="warn">连接中…</span><button class="btn-secondary" id="logout">退出</button></div>
</header>
<main class="page" id="overview">
  <section class="stat-grid">
    <div class="stat-card"><div class="stat-value" id="statMachines">0</div><div class="stat-label">被控在线</div></div>
    <div class="stat-card"><div class="stat-value" id="statClients">0</div><div class="stat-label">控制端在线</div></div>
  </section>
  <section class="card" id="agents">
    <div class="card-head"><h2>被控（agents）</h2></div>
    <div class="card-body"><div class="table-wrap" id="machines"></div></div>
  </section>
  ...
</main>
```

- 令牌两区包在 `<div class="token-grid" id="tokens">`（注意：现有 `#tokens` 是列表容器，避免重名——外层用 `id="tokensGrid"`，导航锚点指 `#tokensGrid`）。
- 每个卡片保留原 ID 与内部元素；`.sub` 文案保留，改为辅助色。
- 表格由现有 JS 生成；把 `renderMachines`/`renderClients` 的外层 `<table>` 不需要改，只要 `.table-wrap` 容器存在。
- 登录浮层：`.login-card`、标题、输入、主按钮 `class="btn-primary"`、找回按钮 `class="btn-secondary"`。

**JS 最小改动**：
- `renderMachines` 开头加 `$("statMachines").textContent = ms.length;`
- `renderClients` 开头加 `$("statClients").textContent = cs.length;`
- `connect()` 的 `onopen` 设 `$("status").dataset.state = "on"`，`onerror` 设 `"warn"`。
- 删除/踢下线按钮生成时用 `class="btn btn-danger btn-sm"`；复制按钮用 `class="btn btn-secondary btn-sm"`。
- 不改变任何 fetch 路径、请求体或事件绑定。

**Logo 内嵌**：先用占位符 `__LOGO_B64__`，实现后运行：

```bash
B64=$(base64 -i "/Users/alpha/.claude/skills/nsfocus-web-ui-5.0-guide-v1.0/assets/logo-堆叠星星.png" | tr -d '\n')
python3 - "$B64" <<'PY'
import sys, pathlib
p = pathlib.Path("relay/web/index.html")
s = p.read_text()
s = s.replace("__LOGO_B64__", sys.argv[1])
p.write_text(s)
PY
```

- [ ] **Step 4: 运行确认通过**

Run: `go test ./relay -run 'TestWeb' -v && go test ./relay -count=1`
Expected: PASS。若现有 `TestWebMailSettings`/`TestWebMachineTokens` 因结构变化失败，只调整断言中必须保留的 ID/文案，不放宽业务断言。

- [ ] **Step 5: 提交**

```bash
git add relay/web/index.html relay/web_test.go
git commit -m "feat(relay): 仪表盘改为绿盟 UI 5.0 风格"
```

---

### Task 2: 浏览器验收与视觉修正

**Files:**
- Modify: `relay/web/index.html`（仅修正发现的问题）
- Modify: `docs/superpowers/specs/2026-12-11-dashboard-nsfocus-redesign-design.md`（状态改为已实现）

- [ ] **Step 1: 桌面验收（1440×900）**

启动本地 relay（临时配置，mail 未配置也可），浏览器登录后检查：
- 顶栏 logo 40×32、标题、菜单、状态圆点、退出按钮对齐；
- 统计卡数值与表内行数一致；
- 卡片阴影/圆角/间距一致，表头灰底、行悬停；
- 令牌两区并排；生成令牌后一次性框为浅绿底；删除按钮红色描边；
- 登录浮层居中、主按钮品牌绿、错误提示红色。

- [ ] **Step 2: 窄屏验收（375×812）**

检查卡片单列、导航菜单隐藏、表格可横向滚动、按钮不溢出、登录卡不超出视口。

- [ ] **Step 3: 功能回归**

依次操作：登录 → 生成控制端令牌 → 删除 → 生成被控端令牌 → 删除 → 邮件设置保存（若启用）→ 退出。确认无 JS 报错（控制台）。

- [ ] **Step 4: 修正与提交**

把发现的问题修在 `index.html`，重跑：

```bash
gofmt -l relay internal
go build ./...
go test ./... -count=1
```

Expected: 全部通过。然后：

```bash
git add relay/web/index.html docs/superpowers/specs/2026-12-11-dashboard-nsfocus-redesign-design.md
git commit -m "fix(relay): 仪表盘视觉验收修正"
```

---

## Self-Review 记录

- 设计 §3/§4/§5 的颜色、字体、间距、卡片、表格、表单、登录均有对应 CSS 步骤。
- Review Focus 的 5 类风险均有测试或验收步骤覆盖；功能不回归由保留 ID + Task 2 手工回归保证。
- 没有引入新接口或业务逻辑；只有两个统计元素的 JS 更新。
- `#tokens` 列表容器与外层网格避免重名（外层 `tokensGrid`）。
