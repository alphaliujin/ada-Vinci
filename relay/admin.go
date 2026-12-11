package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net"
	"net/http"
	"strconv"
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

// writeJSON 统一 JSON 响应。
func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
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
	r.Body = http.MaxBytesReader(w, r.Body, 1024)
	var req struct {
		Token string `json:"token"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "bad request"})
		return
	}
	if !constantTimeEqual(req.Token, s.adminTokens.current()) {
		writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "invalid token"})
		return
	}
	http.SetCookie(w, &http.Cookie{
		Name:     adminCookieName,
		Value:    s.admin.create(),
		Path:     "/",
		MaxAge:   int(s.admin.ttl / time.Second),
		HttpOnly: true,
		Secure:   r.TLS != nil,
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
		HttpOnly: true, Secure: r.TLS != nil, SameSite: http.SameSiteLaxMode,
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

// adminTokenMailBody 构造轮换通知邮件正文；token 只出现在正文中。
func adminTokenMailBody(token string, now time.Time, ip string) string {
	return fmt.Sprintf("你的 ada-relay 管理员令牌：\n\n%s\n\n生成时间：%s\n来源 IP：%s\n\n此令牌已替换旧令牌，旧令牌立即失效。请勿转发此邮件。\n",
		token, now.Format(time.RFC3339), ip)
}

// handleAdminTokenRotate 匿名轮换 admin token（邮件找回）：
// 限流 → 邮件未配置 503 → 生成新 token → 发信 → 落盘并替换内存 → 清空会话 → 204。
// 发信或落盘失败时旧 token 保持有效；日志与响应体绝不包含 token。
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

	if s.mailSettings == nil {
		s.log.Info("admin token 轮换", "ip", ip, "ok", false, "reason", "mail_unconfigured")
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "mail not configured"})
		return
	}

	// 注入的测试 mailer 优先；生产路径每次按当前保存的配置取发信器，
	// 保存邮件设置后无需重启即可生效。
	var sender mailSender
	var from, to string
	if s.mail != nil {
		sender = s.mail
		from, to = s.mailSettings.current()
	} else {
		var err error
		sender, from, to, err = s.mailSettings.mailer()
		if err != nil {
			s.log.Info("admin token 轮换", "ip", ip, "ok", false, "reason", "mail_unconfigured")
			writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "mail not configured"})
			return
		}
	}

	token, err := generateAdminToken()
	if err != nil {
		s.log.Error("admin token 轮换", "ip", ip, "ok", false, "reason", "generate", "err", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "token generation failed"})
		return
	}

	// 独立 context 限制发信时长（与 SMTP 整体预算一致），不随客户端断开取消。
	ctx, cancel := context.WithTimeout(context.Background(), mailTotalTimeout)
	defer cancel()
	if err := sender.send(ctx, from, to, "ada-relay 管理员令牌", adminTokenMailBody(token, now, ip)); err != nil {
		s.log.Warn("admin token 轮换", "ip", ip, "ok", false, "reason", "smtp", "err", err)
		writeJSON(w, http.StatusBadGateway, map[string]string{"error": "mail send failed"})
		return
	}

	if err := s.adminTokens.rotate(token); err != nil {
		s.log.Error("admin token 轮换", "ip", ip, "ok", false, "reason", "persist", "err", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "persist failed"})
		return
	}

	s.admin.clearAll()
	s.log.Info("admin token 轮换", "ip", ip, "ok", true)
	w.WriteHeader(http.StatusNoContent)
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
	if s.mailSettings == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "mail not configured"})
		return
	}

	// 与轮换相同的 sender 选择：注入的测试 mailer 优先，否则按当前保存配置构造。
	var sender mailSender
	var from, to string
	if s.mail != nil {
		sender = s.mail
		from, to = s.mailSettings.current()
	} else {
		var err error
		sender, from, to, err = s.mailSettings.mailer()
		if err != nil {
			writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "mail not configured"})
			return
		}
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
	writeJSON(w, http.StatusOK, map[string]any{"machines": machines})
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
	mux.HandleFunc("POST /api/login", s.handleLogin)
	mux.HandleFunc("POST /api/logout", s.handleLogout)
	mux.HandleFunc("GET /api/machines", s.adminAuth(s.handleMachines))
	mux.HandleFunc("GET /api/host-metrics", s.adminAuth(s.handleHostMetrics))
	mux.HandleFunc("GET /api/clients", s.adminAuth(s.handleClients))
	mux.HandleFunc("GET /api/events", s.adminAuth(s.handleEvents))
	// 控制端自动发现：只读、控制端令牌鉴权（本地与公网都开放）。
	mux.HandleFunc("GET /api/discovery/machines", s.handleDiscoveryMachines)
	if !readOnly {
		mux.HandleFunc("POST /api/machines/{name}/kick", s.adminAuth(s.handleKick))
	}
	// 令牌管理在公网只读仪表盘也开放（仍须 admin token/login）；公网无踢人。
	mux.HandleFunc("GET /api/tokens", s.adminAuth(s.handleTokensList))
	mux.HandleFunc("POST /api/tokens", s.adminAuth(s.handleTokenCreate))
	mux.HandleFunc("DELETE /api/tokens/{id}", s.adminAuth(s.handleTokenDelete))
	// 被控端令牌管理：与 app token 同构，公网只读仪表盘也可管理（仍须 admin 鉴权）。
	mux.HandleFunc("GET /api/machine-tokens", s.adminAuth(s.handleMachineTokensList))
	mux.HandleFunc("POST /api/machine-tokens", s.adminAuth(s.handleMachineTokensCreate))
	mux.HandleFunc("DELETE /api/machine-tokens/{id}", s.adminAuth(s.handleMachineTokensDelete))
	// admin token 轮换匿名可用（找回流程在登录之前），安全边界由限流与邮件交付承担。
	mux.HandleFunc("POST /api/admin-token/rotate", s.handleAdminTokenRotate)
	// 完整 SMTP 配置（主机/端口/账号/密码）与发件/收件地址只允许已鉴权的 admin
	// 修改；轮换请求方不能指定地址。
	mux.HandleFunc("GET /api/mail-settings", s.adminAuth(s.handleMailSettingsGet))
	mux.HandleFunc("PUT /api/mail-settings", s.adminAuth(s.handleMailSettingsPut))
	// 测试发送只允许 admin 触发，收件地址固定为已保存的 to。
	mux.HandleFunc("POST /api/mail-settings/test", s.adminAuth(s.handleMailSettingsTest))
}

// AdminHandler 本机管理面路由（全量，含 kick）。
func (s *Server) AdminHandler() http.Handler {
	mux := http.NewServeMux()
	s.registerAdminRoutes(mux, false)
	return mux
}

// ServeAdmin 在 ln 上服务管理面（生产绑 127.0.0.1，配置可改）。阻塞直到监听器关闭。
func (s *Server) ServeAdmin(ln net.Listener) error {
	srv := &http.Server{Handler: s.AdminHandler(), ReadHeaderTimeout: 10 * time.Second}
	s.mu.Lock()
	s.srvAdmin = srv
	s.mu.Unlock()
	if err := srv.Serve(ln); err != nil && !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}
