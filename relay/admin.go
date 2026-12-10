package main

import (
	"encoding/json"
	"errors"
	"net"
	"net/http"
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

// writeJSON 统一 JSON 响应。
func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

// adminAuth 管理面鉴权：Bearer admin token（常量时间）或登录 cookie。
func (s *Server) adminAuth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if tok := bearerToken(r); tok != "" && constantTimeEqual(tok, s.cfg.Auth.AdminToken) {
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
	if !constantTimeEqual(req.Token, s.cfg.Auth.AdminToken) {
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
	mux.HandleFunc("GET /api/clients", s.adminAuth(s.handleClients))
	mux.HandleFunc("GET /api/events", s.adminAuth(s.handleEvents))
	if !readOnly {
		mux.HandleFunc("POST /api/machines/{name}/kick", s.adminAuth(s.handleKick))
	}
	// 令牌管理在公网只读仪表盘也开放（仍须 admin token/login）；公网无踢人。
	mux.HandleFunc("GET /api/tokens", s.adminAuth(s.handleTokensList))
	mux.HandleFunc("POST /api/tokens", s.adminAuth(s.handleTokenCreate))
	mux.HandleFunc("DELETE /api/tokens/{id}", s.adminAuth(s.handleTokenDelete))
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
