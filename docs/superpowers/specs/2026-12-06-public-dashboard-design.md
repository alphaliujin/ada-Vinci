# 公网连接状态仪表盘设计（ada-relay）

日期：2026-12-06
状态：待批准

## 背景与目标

relay 已内置仪表盘（机器/客户端实时表、SSE、流量/通道/心跳、踢机器、admin token 登录），但只挂在管理监听器 `127.0.0.1:8080`；公网监听只服务 `/client` 与 `/agent`，浏览器打不开。

目标：浏览器直接访问 `https://relay.zaowu.team`，用 admin token 登录后查看当前连接状态。公网只读——踢机器仍仅限本机管理面。

非目标：不新增 token、不改登录方式、不改 TLS 模式、不做状态汇总重设计。

## 选定方案（A）

在公网监听器（443 TLS）上挂载只读版管理路由：

- `GET /`：仪表盘（登录页 + 实时表）
- `POST /api/login`、`POST /api/logout`
- `GET /api/machines`、`GET /api/clients`、`GET /api/events`
- **不挂** `POST /api/machines/{name}/kick`

管理监听器 `127.0.0.1:8080` 保持全量路由（含 kick）。

用户选择 A；替代方案 B（完整管理台公网化，写操作暴露面更大）与 C（独立只读 token/页面，多一套凭证）均未选。

## 关键设计点

1. **路由复用**：抽出 `registerAdminRoutes(mux, readOnly bool)`，`AdminHandler()` 用 `readOnly=false`，`ServeWS()` 的公网 mux 用 `readOnly=true`，避免两处路由定义漂移。
2. **Cookie 安全**：`handleLogin` 在 TLS 请求（`r.TLS != nil`）下给 cookie 加 `Secure`；本机 HTTP 管理面不加，保持可用。保留 `HttpOnly`、`SameSite=Lax`、host-only。
3. **前端显隐**：公网页面隐藏“踢下线”按钮（按 `location.hostname` 是否为回环判断）；即使误显，接口也未注册（404），边界由路由保证。
4. **会话**：公网与本地共用同一 `adminStore` 与 admin token；cookie 不设 Domain，公网域与本机各自独立。

## 安全考量

- 仪表盘 HTML 公开但无业务数据；数据接口仍以 admin token/cookie 为鉴权边界。
- admin token 为 32 字节随机值，公网登录不可暴力猜解；本期不加限速。
- `admin_listen` 必须回环的配置校验不变；不引入新的公网监听端口。
- 踢机器等写操作公网不可达，降低误操作与令牌泄露后的影响面。

## 代码改动

- `relay/admin.go`：抽出 `registerAdminRoutes`；`handleLogin`/`handleLogout` 按 `r.TLS` 设置 `Secure`。
- `relay/server.go`：`ServeWS` 的公网 mux 注册只读管理路由。
- `relay/web/index.html`：公网隐藏踢人按钮。
- `relay/admin_test.go` / 新增测试：公网 `/` 200、`/api/machines` 未登录 401 / Bearer 200、`/api/machines/{name}/kick` 404；登录响应在 TLS 下含 `Secure`、非 TLS 下不含。

## 验收标准

- `https://relay.zaowu.team/` 显示登录页；输入 admin token 后看到机器/客户端实时表，连接变化经 SSE 自动刷新。
- 公网 `POST /api/machines/{name}/kick` 返回 404；本机 `127.0.0.1:8080` 仍可踢机器。
- curl：`/` 200；`/api/machines` 无凭证 401、Bearer 200；登录响应 `Set-Cookie` 含 `Secure`。
- 现有 `go test -race ./...`、vet、gofmt 全绿。

## 部署

重新构建 linux/amd64 二进制，经 Workbench CLI 上传替换并重启 `ada-relay`，旧包备份；复核 `/client`、`/agent` 仍为 401。
