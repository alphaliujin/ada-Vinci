package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
)

// 管理会话：登录成功发 HttpOnly cookie；EventSource 无法自定义请求头，
// 仪表盘靠 cookie 鉴权（Bearer admin token 用于脚本/curl）。
const (
	adminCookieName = "ada_admin"
	adminSessionTTL = 12 * time.Hour
)

// adminStore 登录会话表（内存即可：管理面个人自用，重启重登可接受）。
type adminStore struct {
	ttl time.Duration

	mu sync.Mutex
	m  map[string]time.Time
}

func newAdminStore(ttl time.Duration) *adminStore {
	return &adminStore{ttl: ttl, m: map[string]time.Time{}}
}

// create 新建登录会话，返回 cookie 值。
func (a *adminStore) create() string {
	id := randomID()
	a.mu.Lock()
	a.m[id] = time.Now().Add(a.ttl)
	a.mu.Unlock()
	return id
}

// valid 校验会话有效性；过期的顺手清理。
func (a *adminStore) valid(id string) bool {
	if id == "" {
		return false
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	exp, ok := a.m[id]
	if !ok {
		return false
	}
	if time.Now().After(exp) {
		delete(a.m, id)
		return false
	}
	return true
}

// remove 注销会话（logout）。
func (a *adminStore) remove(id string) {
	a.mu.Lock()
	delete(a.m, id)
	a.mu.Unlock()
}

// clearAll 清空全部登录会话（admin token 轮换后旧会话立即失效）。
func (a *adminStore) clearAll() {
	a.mu.Lock()
	a.m = map[string]time.Time{}
	a.mu.Unlock()
}

// writeJSON 统一 JSON 响应；管理面响应可能含令牌明文，禁止缓存。
func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

// requestIsHTTPS 判断请求是否经 TLS 到达；反代终止 TLS 时信任 X-Forwarded-Proto
// 仅用于把 cookie 标记为 Secure（误判只会更严格，不会放宽）。
func requestIsHTTPS(r *http.Request) bool {
	return r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https")
}

// crossSiteRequest 识别浏览器跨站/同站跨源请求：Sec-Fetch-Site 优先（反代无关），
// 缺失时回退 Origin 与 Host 比较。非浏览器客户端（无这些头）不受影响。
func crossSiteRequest(r *http.Request) bool {
	switch strings.ToLower(r.Header.Get("Sec-Fetch-Site")) {
	case "", "same-origin", "none":
	default:
		return true
	}
	if origin := r.Header.Get("Origin"); origin != "" {
		u, err := url.Parse(origin)
		if err != nil || !strings.EqualFold(u.Host, r.Host) {
			return true
		}
	}
	return false
}

// rejectCrossSite 对跨站状态变更请求回 403；返回 true 表示已拒绝。
func rejectCrossSite(w http.ResponseWriter, r *http.Request) bool {
	if !crossSiteRequest(r) {
		return false
	}
	writeJSON(w, http.StatusForbidden, map[string]string{"error": "cross-site request rejected"})
	return true
}

// ensureJSON 对携带 Content-Type 的 JSON API 请求要求 application/json；
// 空 Content-Type 保持兼容（测试/命令行客户端），跨站简单请求的 text/plain
// 会被拒绝，从而无法绕过预检。
func ensureJSON(w http.ResponseWriter, r *http.Request) bool {
	ct := strings.TrimSpace(r.Header.Get("Content-Type"))
	if ct == "" || strings.HasPrefix(strings.ToLower(ct), "application/json") {
		return false
	}
	writeJSON(w, http.StatusUnsupportedMediaType,
		map[string]string{"error": "content-type must be application/json"})
	return true
}

// protectState 包装状态变更 handler：先拒绝跨站请求。
func (s *Server) protectState(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if rejectCrossSite(w, r) {
			return
		}
		next(w, r)
	}
}

// protectJSON 在 protectState 基础上要求 JSON Content-Type。
func (s *Server) protectJSON(next http.HandlerFunc) http.HandlerFunc {
	return s.protectState(func(w http.ResponseWriter, r *http.Request) {
		if ensureJSON(w, r) {
			return
		}
		next(w, r)
	})
}

// adminAuth 管理面鉴权：Bearer admin token（常量时间）或登录 cookie。
func (s *Server) adminAuth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if tok := bearerToken(r); tok != "" && constantTimeEqual(tok, s.adminTokens.current()) {
			next(w, r)
			return
		}
		if c, err := r.Cookie(adminCookieName); err == nil && s.admin.valid(c.Value) {
			next(w, r)
			return
		}
		writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "unauthorized"})
	}
}

// handleLogin 校验管理 token 并建立 cookie 会话。
func (s *Server) handleLogin(w http.ResponseWriter, r *http.Request) {
	ip := clientIP(r)
	if s.loginLimiter.blocked(ip, s.now()) {
		writeJSON(w, http.StatusTooManyRequests, map[string]string{"error": "too many login attempts"})
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, 1024)
	var req struct {
		Token string `json:"token"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "bad request"})
		return
	}
	if !constantTimeEqual(req.Token, s.adminTokens.current()) {
		s.loginLimiter.fail(ip, s.now())
		writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "invalid token"})
		return
	}
	id := s.admin.create()
	// 会话创建后再复核一次当前 token：轮换可能恰好在两次读取之间完成，
	// 此时 clearAll 可能已先于本次 create，必须撤销刚创建的会话。
	if !constantTimeEqual(req.Token, s.adminTokens.current()) {
		s.admin.remove(id)
		s.loginLimiter.fail(ip, s.now())
		writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "invalid token"})
		return
	}
	s.loginLimiter.succeed(ip)
	http.SetCookie(w, &http.Cookie{
		Name:     adminCookieName,
		Value:    id,
		Path:     "/",
		MaxAge:   int(s.admin.ttl / time.Second),
		HttpOnly: true,
		Secure:   requestIsHTTPS(r),
		SameSite: http.SameSiteLaxMode,
	})
	w.WriteHeader(http.StatusNoContent)
}

// handleLogout 注销 cookie 会话（幂等）。
func (s *Server) handleLogout(w http.ResponseWriter, r *http.Request) {
	if c, err := r.Cookie(adminCookieName); err == nil {
		s.admin.remove(c.Value)
	}
	http.SetCookie(w, &http.Cookie{
		Name: adminCookieName, Value: "", Path: "/", MaxAge: -1,
		HttpOnly: true, Secure: requestIsHTTPS(r), SameSite: http.SameSiteLaxMode,
	})
	w.WriteHeader(http.StatusNoContent)
}

// clientIP 提取请求来源 IP；RemoteAddr 无端口时原样返回。
func clientIP(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

// adminTokenRotationMailBody 构造轮换确认邮件正文；确认码只出现在正文中。
// 第一步只发送确认码，不改变当前 admin token。
func adminTokenRotationMailBody(code string, now time.Time, ip string) string {
	return fmt.Sprintf("有人请求轮换 ada-relay 管理员令牌。\n\n确认码（%d 位字母数字，%s 内有效，仅可使用一次，连续输错 %d 次后失效）：\n\n%s\n\n请在 relay 仪表盘的登录窗口输入确认码并点击「确认轮换」。确认成功后页面会显示新的管理员令牌，并同时发送到本邮箱。\n\n如果这不是你发起的请求，请忽略本邮件：当前管理员令牌不会被替换。\n\n请求时间：%s\n来源 IP：%s\n",
		rotationCodeLength, rotationCodeTTL, maxRotationCodeAttempts, code,
		now.Format(time.RFC3339), ip)
}

// adminTokenRotatedMailBody 构造轮换完成后的新 token 邮件正文。
// 新 token 只在邮件正文中出现，主题、响应与日志绝不包含。
func adminTokenRotatedMailBody(token string, now time.Time, ip string) string {
	return fmt.Sprintf("ada-relay 管理员令牌已完成轮换，旧管理员令牌与既有登录会话已失效。\n\n新的管理员令牌（请完整复制并妥善保存）：\n\n%s\n\n请使用新管理员令牌登录 relay 仪表盘。此邮件包含敏感令牌，请勿转发给他人；如非本人操作，请立即检查服务器安全。\n\n轮换确认时间：%s\n来源 IP：%s\n",
		token, now.Format(time.RFC3339), ip)
}

// handleAdminTokenRotate 匿名发起 admin token 轮换（邮件找回）第一步：
// 限流 → 邮件未配置 503 → 生成新 token 与确认码 → 发信 → 202。
// 此步不改变当前 token；只有确认码经第二步确认后才落盘替换，匿名请求无法
// 直接使现有管理员令牌失效。
func (s *Server) handleAdminTokenRotate(w http.ResponseWriter, r *http.Request) {
	ip := clientIP(r)
	now := s.now()

	if ok, retryAfter := s.rotateLimiter.allow(ip, now); !ok {
		secs := int(math.Ceil(retryAfter.Seconds()))
		if secs < 1 {
			secs = 1
		}
		w.Header().Set("Retry-After", strconv.Itoa(secs))
		s.log.Info("admin token 轮换", "ip", ip, "ok", false, "reason", "rate_limit")
		writeJSON(w, http.StatusTooManyRequests, map[string]string{"error": "rate limited"})
		return
	}

	// 所有邮件共用邮件设置中的 SMTP 配置与发件人；保存设置后无需重启即生效。
	sender, from, to, err := s.resolveMailer()
	if err != nil {
		s.log.Info("admin token 轮换", "ip", ip, "ok", false, "reason", "mail_unconfigured")
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "mail not configured"})
		return
	}

	token, err := generateAdminToken()
	if err != nil {
		s.log.Error("admin token 轮换", "ip", ip, "ok", false, "reason", "generate", "err", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "token generation failed"})
		return
	}

	code, err := s.rotationCodes.create(token, now)
	if err != nil {
		s.log.Error("admin token 轮换", "ip", ip, "ok", false, "reason", "code", "err", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "confirmation generation failed"})
		return
	}

	// 独立 context 限制发信时长（与 SMTP 整体预算一致），不随客户端断开取消。
	ctx, cancel := context.WithTimeout(context.Background(), mailTotalTimeout)
	defer cancel()
	if err := sender.send(ctx, from, to, "ada-relay 管理员令牌轮换", adminTokenRotationMailBody(code, now, ip)); err != nil {
		s.rotationCodes.clear()
		s.log.Warn("admin token 轮换", "ip", ip, "ok", false, "reason", "smtp", "err", err)
		writeJSON(w, http.StatusBadGateway, map[string]string{"error": "mail send failed"})
		return
	}

	s.log.Info("admin token 轮换", "ip", ip, "ok", true, "stage", "confirmation_sent")
	writeJSON(w, http.StatusAccepted, map[string]string{"status": "confirmation_sent"})
}

// handleAdminTokenRotateConfirm 轮换第二步：校验邮件确认码并落盘替换 token。
// 确认成功前旧 token 一直有效；响应体仅在此时返回一次新 token，服务端不记录。
func (s *Server) handleAdminTokenRotateConfirm(w http.ResponseWriter, r *http.Request) {
	r.Body = http.MaxBytesReader(w, r.Body, 4096)
	var req struct {
		Code string `json:"code"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "bad request"})
		return
	}
	code := strings.TrimSpace(req.Code)
	if code == "" {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "code required"})
		return
	}
	token, ok := s.rotationCodes.take(code, s.now())
	if !ok {
		s.log.Info("admin token 轮换确认", "ip", clientIP(r), "ok", false, "reason", "invalid_code")
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid or expired code"})
		return
	}
	if err := s.adminTokens.rotate(token); err != nil {
		s.log.Error("admin token 轮换确认", "ip", clientIP(r), "ok", false, "reason", "persist", "err", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "persist failed"})
		return
	}
	s.rotationCodes.clear()
	s.admin.clearAll()
	s.sendAdminTokenRotatedMail(token, clientIP(r), s.now())
	s.log.Info("admin token 轮换确认", "ip", clientIP(r), "ok", true)
	writeJSON(w, http.StatusOK, map[string]string{"token": token})
}

// sendAdminTokenRotatedMail 在轮换成功后把新 admin token 发送到预设邮箱。
// 轮换已经落盘生效，邮件失败只记日志（响应仍返回新 token，避免误报轮换失败）。
func (s *Server) sendAdminTokenRotatedMail(token, ip string, now time.Time) {
	sender, from, to, err := s.resolveMailer()
	if err != nil {
		s.log.Warn("admin token 轮换", "ip", ip, "ok", true, "email", false,
			"reason", "mail_unconfigured")
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), mailTotalTimeout)
	defer cancel()
	if err := sender.send(ctx, from, to, "ada-relay 管理员令牌已轮换",
		adminTokenRotatedMailBody(token, now, ip)); err != nil {
		s.log.Warn("admin token 轮换", "ip", ip, "ok", true, "email", false, "err", err)
		return
	}
	s.log.Info("admin token 轮换", "ip", ip, "ok", true, "email", true)
}

// handleMailSettingsGet 返回完整邮件配置摘要（不含密码）；settings 缺失时 503。
func (s *Server) handleMailSettingsGet(w http.ResponseWriter, _ *http.Request) {
	if s.mailSettings == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "mail not configured"})
		return
	}
	writeJSON(w, http.StatusOK, s.mailSettings.snapshot())
}

// handleMailSettingsPut 校验并原子保存完整 SMTP 配置：
// 400 非法输入、503 未配置邮件、500 落盘失败；成功 200 返回完整摘要（不含密码）。
// password 为空表示保持现有密码。响应与日志绝不包含密码。
func (s *Server) handleMailSettingsPut(w http.ResponseWriter, r *http.Request) {
	if s.mailSettings == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "mail not configured"})
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, 4096)
	var req mailSettingsRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "bad request"})
		return
	}
	snap, err := s.mailSettings.save(req)
	if err != nil {
		if errors.Is(err, errInvalidMailSettings) {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid mail settings"})
			return
		}
		s.log.Error("保存邮件设置", "err", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "persist failed"})
		return
	}
	// 只记录字段名与来源 IP；任何字段值（尤其密码）都不进日志。
	s.log.Info("邮件设置已更新", "ip", clientIP(r),
		"fields", "smtp_host,smtp_port,username,password,from,to")
	writeJSON(w, http.StatusOK, snap)
}

// mailTestBody 测试邮件正文：固定说明文本，不含 token 或任何机密。
const mailTestBody = "这是一封来自 ada-relay 仪表盘的测试邮件。\n\n收到此邮件说明邮件发送配置可用。\n"

// handleMailSettingsTest 发送一封测试邮件到已保存的收件地址。
// 收件人不可由调用方指定；发信失败只返回通用错误，日志不含密码（smtpSender 已脱敏）。
func (s *Server) handleMailSettingsTest(w http.ResponseWriter, _ *http.Request) {
	// 与轮换、令牌邮件共用同一份 SMTP 配置与发件人。
	sender, from, to, err := s.resolveMailer()
	if err != nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "mail not configured"})
		return
	}

	// 独立 context 限制发信时长，不随客户端断开取消。
	ctx, cancel := context.WithTimeout(context.Background(), mailTotalTimeout)
	defer cancel()
	if err := sender.send(ctx, from, to, "ada-relay 测试邮件", mailTestBody); err != nil {
		s.log.Warn("测试邮件发送失败", "err", err)
		writeJSON(w, http.StatusBadGateway, map[string]string{"error": "mail send failed"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleMachines(w http.ResponseWriter, _ *http.Request) {
	machines, _ := s.reg.Snapshot()
	writeJSON(w, http.StatusOK, map[string]any{"machines": s.applyAliases(machines, nil)})
}

func (s *Server) handleClients(w http.ResponseWriter, _ *http.Request) {
	_, clients := s.reg.Snapshot()
	writeJSON(w, http.StatusOK, map[string]any{"clients": clients})
}

// handleKick 踢掉一条 agent 连接；注册表清理走会话正常终止路径（含归属校验）。
func (s *Server) handleKick(w http.ResponseWriter, r *http.Request) {
	name := r.PathValue("name")
	m := s.reg.Machine(name)
	if m == nil {
		writeJSON(w, http.StatusNotFound, map[string]string{"error": "unknown machine"})
		return
	}
	m.sess.Close()
	s.log.Info("管理台踢下线", "machine", name)
	writeJSON(w, http.StatusOK, map[string]bool{"kicked": true})
}

// registerAdminRoutes 注册管理路由；readOnly 时不挂 kick（公网监听用）。
func (s *Server) registerAdminRoutes(mux *http.ServeMux, readOnly bool) {
	mux.HandleFunc("GET /{$}", s.handleDashboard)
	mux.HandleFunc("POST /api/login", s.protectJSON(s.handleLogin))
	mux.HandleFunc("POST /api/logout", s.protectState(s.handleLogout))
	mux.HandleFunc("GET /api/machines", s.adminAuth(s.handleMachines))
	mux.HandleFunc("GET /api/host-metrics", s.adminAuth(s.handleHostMetrics))
	mux.HandleFunc("GET /api/clients", s.adminAuth(s.handleClients))
	mux.HandleFunc("GET /api/events", s.adminAuth(s.handleEvents))
	// 控制端自动发现：只读、控制端令牌鉴权（本地与公网都开放）。
	mux.HandleFunc("GET /api/discovery/machines", s.handleDiscoveryMachines)
	// 控制端同步机器别名：控制端令牌鉴权（本地与公网都开放）。
	mux.HandleFunc("PUT /api/discovery/machines/{key}/alias",
		s.protectJSON(s.handleMachineAlias))
	if !readOnly {
		mux.HandleFunc("POST /api/machines/{name}/kick",
			s.protectState(s.adminAuth(s.handleKick)))
	}
	// 令牌管理在公网只读仪表盘也开放（仍须 admin token/login）；公网无踢人。
	mux.HandleFunc("GET /api/tokens", s.adminAuth(s.handleTokensList))
	mux.HandleFunc("POST /api/tokens", s.protectJSON(s.adminAuth(s.handleTokenCreate)))
	// 令牌邮件发送：明文由调用方凭据中的 admin 权限提交，服务端校验令牌存在后发信。
	mux.HandleFunc("POST /api/tokens/email", s.protectJSON(s.adminAuth(s.handleAppTokenEmail)))
	mux.HandleFunc("DELETE /api/tokens/{id}", s.protectState(s.adminAuth(s.handleTokenDelete)))
	// 被控端令牌管理：与 app token 同构，公网只读仪表盘也可管理（仍须 admin 鉴权）。
	mux.HandleFunc("GET /api/machine-tokens", s.adminAuth(s.handleMachineTokensList))
	mux.HandleFunc("POST /api/machine-tokens",
		s.protectJSON(s.adminAuth(s.handleMachineTokensCreate)))
	mux.HandleFunc("POST /api/machine-tokens/email",
		s.protectJSON(s.adminAuth(s.handleMachineTokenEmail)))
	mux.HandleFunc("DELETE /api/machine-tokens/{id}",
		s.protectState(s.adminAuth(s.handleMachineTokensDelete)))
	// admin token 轮换匿名可用（找回流程在登录之前）：第一步只发送确认码，
	// 第二步凭确认码才替换 token，匿名请求无法直接使现有令牌失效。
	// 两步都拒绝跨站请求，避免任意网页驱动访客浏览器触发。
	mux.HandleFunc("POST /api/admin-token/rotate", s.protectState(s.handleAdminTokenRotate))
	mux.HandleFunc("POST /api/admin-token/rotate/confirm",
		s.protectJSON(s.handleAdminTokenRotateConfirm))
	// 完整 SMTP 配置（主机/端口/账号/密码）与发件/收件地址只允许已鉴权的 admin
	// 修改；轮换请求方不能指定地址。
	mux.HandleFunc("GET /api/mail-settings", s.adminAuth(s.handleMailSettingsGet))
	mux.HandleFunc("PUT /api/mail-settings", s.protectJSON(s.adminAuth(s.handleMailSettingsPut)))
	// 测试发送只允许 admin 触发，收件地址固定为已保存的 to。
	mux.HandleFunc("POST /api/mail-settings/test",
		s.protectState(s.adminAuth(s.handleMailSettingsTest)))
}

// AdminHandler 本机管理面路由（全量，含 kick）。
func (s *Server) AdminHandler() http.Handler {
	mux := http.NewServeMux()
	s.registerAdminRoutes(mux, false)
	return mux
}

// ServeAdmin 在 ln 上服务管理面（生产绑 127.0.0.1，配置可改）。阻塞直到监听器关闭。
func (s *Server) ServeAdmin(ln net.Listener) error {
	srv := &http.Server{
		Handler:           s.securityHeaders(s.AdminHandler()),
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       15 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       60 * time.Second,
		MaxHeaderBytes:    1 << 20,
	}
	s.mu.Lock()
	s.srvAdmin = srv
	s.mu.Unlock()
	if err := srv.Serve(ln); err != nil && !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}
