package main

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"

	"github.com/alpha/ada-vinci/internal/proto"
	"github.com/alpha/ada-vinci/internal/transport"
)

// 连接角色（与注册事件的 role 字段同值）。
const (
	roleAgent  = "agent"
	roleClient = "client"
)

var (
	errNotRegistered  = errors.New("relay: 注册前收到 OPEN")
	errAgentOpen      = errors.New("relay: agent 连接收到 OPEN")
	errUnknownMachine = errors.New("relay: 目标机器未注册或离线")
	errChannelLimit   = errors.New("relay: 连接通道数超限")
	errAgentChannels  = errors.New("relay: 单机通道数超限")
	errGlobalChannels = errors.New("relay: 全局通道数超限")
)

// connState 一条连接的会话级状态（client 注册后填充 entry；agent 连接只用于门禁）。
type connState struct {
	sess       *proto.Session
	registered atomic.Bool
	entry      *clientEntry
	tokenHash  string // 握手所用 token 的 SHA-256；删除 token 时据此关闭既有连接

	// sessMu 串行化 sess 的写入（连接建立，handleWS）与读取（入站 OPEN 处理器
	// goroutine）。proto.NewSession 返回前即启动读循环，流水线 OPEN 可令读循环
	// 在赋值之前就派生处理器——写入必须跨 NewSession 持锁（见 handleWS），
	// 否则处理器可能读到 nil（panic）并与写入构成数据竞争（-race 可检出）。
	// 后续任务访问 cs.sess 必须持有本锁（或经 closeSess）。
	sessMu sync.Mutex
}

// closeSess 关闭整条会话（注册门禁违规路径；加锁读取 sess）。
func (cs *connState) closeSess() {
	cs.sessMu.Lock()
	sess := cs.sess
	cs.sessMu.Unlock()
	sess.Close()
}

// session 返回会话指针（加锁读取，配合 sessMu 的写入串行纪律）。
func (cs *connState) session() *proto.Session {
	cs.sessMu.Lock()
	defer cs.sessMu.Unlock()
	return cs.sess
}

// Server 中继服务。测试可直接以 127.0.0.1:0 明文驱动（TLS 由 main.go 套 tls.NewListener）。
type Server struct {
	cfg     *Config
	log     *slog.Logger
	reg     *Registry
	admin   *adminStore
	aliases *machineAliasStore

	// admin token 与轮换依赖：main.go 注入文件 store 与邮件设置 store（后者自带
	// 发信器）；ServerDeps.Mail 仅作测试注入覆盖，测试可另注入假时钟与假 store。
	adminTokens   *adminTokenStore
	mail          mailSender
	mailSettings  *mailSettingsStore
	metrics       hostMetricsSampler
	rotateLimiter *rotationLimiter
	rotationCodes *pendingRotationStore
	loginLimiter  *loginLimiter
	now           func() time.Time

	conns atomic.Int64 // 当前连接数（全局上限）

	// tokenConns 每 token 连接数：防止单个泄露令牌占满全局连接池。
	tokenConnsMu sync.Mutex
	tokenConns   map[string]int
	// totalChannels 全局桥接通道数（跨所有 agent/client）。
	totalChannels atomic.Int64

	mu       sync.Mutex
	sessions map[*proto.Session]struct{}
	srvWS    *http.Server
	srvAdmin *http.Server // Task 8 起赋值

	// authed 记录所有已认证连接（含尚未完成 register 的会话），
	// 删除动态 token 时据此关闭，避免握手期连接绕过撤销。
	authedMu sync.Mutex
	authed   map[*proto.Session]string // session → tokenHash

	hub           *eventHub
	notifyMu      sync.Mutex
	notifyPending bool
	sseTick       atomic.Int64 // SSE 周期快照间隔（纳秒；测试可调）

	// app token 存储：app_token 模式下首次认证/管理请求时加载。
	appTokensOnce sync.Once
	appTokens     *appTokenStore
	appTokensErr  error

	// 被控端 token 存储：动态 A- token 首次认证时加载（静态 machines 不触发）。
	machineTokensOnce sync.Once
	machineTokens     *hashedTokenStore
	machineTokensErr  error
}

// ServerDeps 是 newServer 的可选注入项；零值字段按配置或默认实现兜底。
type ServerDeps struct {
	AdminTokens  *adminTokenStore
	Mail         mailSender
	MailSettings *mailSettingsStore
	Metrics      hostMetricsSampler
	Now          func() time.Time
}

// NewServer 以配置构造服务（生产入口，依赖使用默认实现）。
func NewServer(cfg *Config, logger *slog.Logger) *Server {
	return newServer(cfg, logger, ServerDeps{})
}

// newServer 构造服务并填充依赖默认值；main.go 注入文件 store 与邮件设置 store，
// 测试可经 ServerDeps 注入假 store、假 mailer（仅测试覆盖）与假时钟。
func newServer(cfg *Config, logger *slog.Logger, deps ServerDeps) *Server {
	if deps.AdminTokens == nil {
		deps.AdminTokens = newStaticAdminTokenStore(cfg.Auth.AdminToken)
	}
	if deps.Now == nil {
		deps.Now = time.Now
	}
	if deps.Metrics == nil {
		deps.Metrics = newGopsutilMetrics()
	}
	s := &Server{
		cfg:           cfg,
		log:           logger,
		reg:           NewRegistry(),
		admin:         newAdminStore(adminSessionTTL),
		hub:           newEventHub(),
		sessions:      map[*proto.Session]struct{}{},
		authed:        map[*proto.Session]string{},
		tokenConns:    map[string]int{},
		adminTokens:   deps.AdminTokens,
		mail:          deps.Mail,
		mailSettings:  deps.MailSettings,
		metrics:       deps.Metrics,
		rotateLimiter: newRotationLimiter(),
		rotationCodes: newPendingRotationStore(),
		loginLimiter:  newLoginLimiter(),
		now:           deps.Now,
	}
	s.sseTick.Store(int64(5 * time.Second))
	s.aliases = &machineAliasStore{path: cfg.MachineAliasesFile, records: map[string]machineAliasRecord{}}
	if loaded, err := loadMachineAliasStore(cfg.MachineAliasesFile); err != nil {
		logger.Error("加载机器别名存储失败", "path", cfg.MachineAliasesFile, "err", err)
	} else {
		s.aliases = loaded
	}
	return s
}

func (s *Server) trackSession(sess *proto.Session) {
	s.mu.Lock()
	s.sessions[sess] = struct{}{}
	s.mu.Unlock()
}

func (s *Server) untrackSession(sess *proto.Session) {
	s.mu.Lock()
	delete(s.sessions, sess)
	s.mu.Unlock()
}

func (s *Server) trackAuthed(tokenHash string, sess *proto.Session) {
	if tokenHash == "" {
		return
	}
	s.authedMu.Lock()
	s.authed[sess] = tokenHash
	s.authedMu.Unlock()
}

func (s *Server) untrackAuthed(sess *proto.Session) {
	s.authedMu.Lock()
	delete(s.authed, sess)
	s.authedMu.Unlock()
}

// acquireTokenConn 为 token 占用一个连接配额；超过 per-token 上限返回 false。
func (s *Server) acquireTokenConn(tokenHash string) bool {
	s.tokenConnsMu.Lock()
	defer s.tokenConnsMu.Unlock()
	if limit := s.cfg.Limits.MaxConnectionsPerToken; limit > 0 &&
		s.tokenConns[tokenHash] >= limit {
		return false
	}
	s.tokenConns[tokenHash]++
	return true
}

func (s *Server) releaseTokenConn(tokenHash string) {
	s.tokenConnsMu.Lock()
	if n := s.tokenConns[tokenHash] - 1; n > 0 {
		s.tokenConns[tokenHash] = n
	} else {
		delete(s.tokenConns, tokenHash)
	}
	s.tokenConnsMu.Unlock()
}

// Close 优雅关停：停收新连接、关闭全部会话、等待 HTTP 服务退出。
func (s *Server) Close() {
	s.mu.Lock()
	srvs := make([]*http.Server, 0, 2)
	if s.srvWS != nil {
		srvs = append(srvs, s.srvWS)
	}
	if s.srvAdmin != nil {
		srvs = append(srvs, s.srvAdmin)
	}
	sessions := make([]*proto.Session, 0, len(s.sessions))
	for sess := range s.sessions {
		sessions = append(sessions, sess)
	}
	s.mu.Unlock()

	for _, srv := range srvs {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		if err := srv.Shutdown(ctx); err != nil {
			srv.Close() // 有 SSE 等长连接未退：超时后强断
		}
		cancel()
	}
	for _, sess := range sessions {
		sess.Close()
	}
}

// ServeWS 在 ln 上服务 /agent 与 /client。阻塞直到监听器关闭。
func (s *Server) ServeWS(ln net.Listener) error {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /agent", s.handleWS(roleAgent))
	mux.HandleFunc("GET /client", s.handleWS(roleClient))
	s.registerAdminRoutes(mux, true)
	srv := &http.Server{
		Handler:           s.securityHeaders(mux),
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       15 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       60 * time.Second,
		MaxHeaderBytes:    1 << 20,
	}
	s.mu.Lock()
	s.srvWS = srv
	s.mu.Unlock()
	if err := srv.Serve(ln); err != nil && !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

// bearerToken 从 Authorization 头提取 Bearer token；缺失或格式不符返回 ""。
func bearerToken(r *http.Request) string {
	const prefix = "Bearer "
	h := r.Header.Get("Authorization")
	if !strings.HasPrefix(h, prefix) {
		return ""
	}
	return strings.TrimSpace(h[len(prefix):])
}

// tokens 返回 app token 存储（首次调用时加载）；static 模式不会调用。
func (s *Server) tokens() (*appTokenStore, error) {
	s.appTokensOnce.Do(func() {
		s.appTokens, s.appTokensErr = loadAppTokenStore(s.cfg.Auth.AppTokensFile)
		if s.appTokensErr != nil {
			s.log.Error("加载 app token 存储失败",
				"path", s.cfg.Auth.AppTokensFile, "err", s.appTokensErr)
		}
	})
	return s.appTokens, s.appTokensErr
}

// machineTokenStore 返回被控端 token 存储（首次调用时加载）；静态 machines 不调用。
func (s *Server) machineTokenStore() (*hashedTokenStore, error) {
	s.machineTokensOnce.Do(func() {
		s.machineTokens, s.machineTokensErr = loadMachineTokenStore(s.cfg.Auth.MachineTokensFile)
		if s.machineTokensErr != nil {
			s.log.Error("加载被控端 token 存储失败",
				"path", s.cfg.Auth.MachineTokensFile, "err", s.machineTokensErr)
		}
	})
	return s.machineTokens, s.machineTokensErr
}

// classify 按 token 前缀判定角色与归属机器（常量时间比较，§2）。
// 只接受带前缀的令牌：C- 为控制端，A- 为被控端；其余一律拒绝。
// A- 先匹配静态 machines（绑定机器名），未命中再查动态存储（不绑定机器名）。
// tokenHash 用于把会话绑定到 token，删除动态 token 时关闭既有连接。
func (s *Server) classify(token string) (role, machineName, tokenHash string, ok bool) {
	if token == "" {
		return "", "", "", false
	}
	switch {
	case strings.HasPrefix(token, appTokenPrefix):
		switch s.cfg.Auth.Mode {
		case AuthModeAppToken:
			// 仅接受管理面生成的 app token；静态 client_token 不再生效。
			store, err := s.tokens()
			if err != nil {
				return "", "", "", false
			}
			if used, saveErr := store.authenticate(token); used {
				if saveErr != nil {
					s.log.Warn("app token 使用记录写入失败", "err", saveErr)
				}
				return roleClient, "", hashToken(token), true
			}
		default:
			if constantTimeEqual(token, s.cfg.Auth.ClientToken) {
				return roleClient, "", hashToken(token), true
			}
		}
	case strings.HasPrefix(token, machineTokenPrefix):
		for name, tok := range s.cfg.Auth.Machines {
			if constantTimeEqual(token, tok) {
				return roleAgent, name, hashToken(token), true
			}
		}
		store, err := s.machineTokenStore()
		if err != nil {
			return "", "", "", false
		}
		if used, saveErr := store.authenticate(token); used {
			if saveErr != nil {
				s.log.Warn("被控端 token 使用记录写入失败", "err", saveErr)
			}
			return roleAgent, "", hashToken(token), true
		}
	}
	return "", "", "", false
}

func constantTimeEqual(a, b string) bool {
	return subtle.ConstantTimeCompare([]byte(a), []byte(b)) == 1
}

// handleWS 端点处理器：认证在升级前完成（§2），注册在会话建立后（§5）。
func (s *Server) handleWS(endpointRole string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		token := bearerToken(r)
		role, machineName, tokenHash, ok := s.classify(token)
		if !ok {
			http.Error(w, "invalid token", http.StatusUnauthorized)
			return
		}
		if role != endpointRole {
			http.Error(w, "role mismatch", http.StatusForbidden)
			return
		}
		if n := s.conns.Add(1); n > int64(s.cfg.Limits.MaxConnections) {
			s.conns.Add(-1)
			http.Error(w, "relay overloaded", http.StatusServiceUnavailable)
			return
		}
		defer s.conns.Add(-1)
		if !s.acquireTokenConn(tokenHash) {
			http.Error(w, "too many connections for token", http.StatusTooManyRequests)
			return
		}
		defer s.releaseTokenConn(tokenHash)

		tr, err := transport.Upgrade(w, r)
		if err != nil {
			s.log.Warn("WebSocket 升级失败", "remote", r.RemoteAddr, "err", err)
			return
		}
		remoteAddr := r.RemoteAddr

		// 会话角色（§6.1）：agent 连接上只有 relay 发起 OPEN；client 连接上只有 client 发起 OPEN。
		sessRole := proto.RoleInitiator
		cs := &connState{tokenHash: tokenHash}
		handler := s.agentConnHandler(cs)
		if endpointRole == roleClient {
			sessRole = proto.RoleAcceptor
			handler = s.clientConnHandler(cs)
		}
		// 跨 NewSession 持锁：读循环在 NewSession 内启动，流水线 OPEN 可令
		// 处理器先于赋值抢锁读到 nil；先持锁则处理器首次读取必在赋值之后
		// （handleWS 从不等待处理器，无死锁、无锁序反转）。
		cs.sessMu.Lock()
		sess := proto.NewSession(tr, sessRole, handler)
		cs.sess = sess
		cs.sessMu.Unlock()
		s.trackSession(sess)
		defer s.untrackSession(sess)
		s.trackAuthed(tokenHash, sess)
		defer s.untrackAuthed(sess)

		connID := randomID()
		s.log.Info("连接建立", "role", endpointRole, "remote", remoteAddr, "conn", connID)

		registeredMachine, err := s.awaitRegister(sess, endpointRole, machineName, tokenHash, connID, remoteAddr, cs)
		if err != nil {
			s.log.Info("注册失败", "role", endpointRole, "remote", remoteAddr, "err", err)
			return
		}

		<-sess.Done()
		// 清理：归属校验保证旧连接的迟到清理不误删顶替条目。
		if endpointRole == roleAgent {
			s.reg.RemoveMachine(registeredMachine, connID)
		} else {
			s.reg.RemoveClient(cs.entry.id)
		}
		s.notifyState()
		s.log.Info("连接断开", "role", endpointRole, "remote", remoteAddr, "conn", connID)
	}
}

// normalizeMachineName 规范化并校验动态 token 注册上报的机器名：
// 去除首尾空白；空、超过 128 rune 或含控制/格式字符与行/段分隔符均拒绝。
func normalizeMachineName(name string) (string, error) {
	name = strings.TrimSpace(name)
	if name == "" {
		return "", errors.New("机器名为空")
	}
	if len([]rune(name)) > 128 {
		return "", errors.New("机器名超过 128 字符")
	}
	for _, r := range name {
		if unicode.IsControl(r) || unicode.Is(unicode.Cf, r) || r == '\u2028' || r == '\u2029' {
			return "", errors.New("机器名含控制字符")
		}
	}
	return name, nil
}

// securityHeaders 为所有 HTTP 响应加基础安全头；HSTS 仅在直连 TLS 时发送。
func (s *Server) securityHeaders(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h := w.Header()
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("X-Frame-Options", "DENY")
		h.Set("Referrer-Policy", "no-referrer")
		h.Set("Content-Security-Policy",
			"default-src 'self'; script-src 'self' 'unsafe-inline'; "+
				"style-src 'self' 'unsafe-inline'; img-src 'self' data:; "+
				"connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; "+
				"form-action 'self'")
		if r.TLS != nil {
			h.Set("Strict-Transport-Security", "max-age=31536000; includeSubDomains")
		}
		next.ServeHTTP(w, r)
	})
}

// disconnectToken 关闭由指定 token 建立的既有会话；返回关闭数量。
// 删除动态 token 时调用，确保撤销立即生效而不只是阻止新连接。
func (s *Server) disconnectToken(tokenHash string) int {
	s.authedMu.Lock()
	sessions := make([]*proto.Session, 0, len(s.authed))
	for sess, hash := range s.authed {
		if hash == tokenHash {
			sessions = append(sessions, sess)
		}
	}
	s.authedMu.Unlock()
	// 注册表查询兜底；已注册会话同时在 authed 中，下面按会话去重。
	sessions = append(sessions, s.reg.SessionsByTokenHash(tokenHash)...)
	seen := make(map[*proto.Session]struct{}, len(sessions))
	closed := 0
	for _, sess := range sessions {
		if _, ok := seen[sess]; ok {
			continue
		}
		seen[sess] = struct{}{}
		sess.Close()
		closed++
	}
	if closed > 0 {
		s.notifyState()
	}
	return closed
}

// awaitRegister 等待并校验首条 register 事件（§5）。失败路径统一：发 error 事件（尽力）后关闭会话。
// 返回注册表唯一键（主机名（私网IP）），供断开清理；client 连接返回空串。
func (s *Server) awaitRegister(sess *proto.Session, role, tokenMachine, tokenHash, connID, remoteAddr string, cs *connState) (string, error) {
	timer := time.NewTimer(s.cfg.Keepalive.RegisterTimeout.Std())
	defer timer.Stop()

	var payload []byte
	select {
	case payload = <-sess.Events():
	case <-timer.C:
		s.sendEvent(sess, proto.ErrorEvent{Type: "error", Code: "REGISTER_TIMEOUT"})
		sess.Close()
		return "", errors.New("注册超时")
	case <-sess.Done():
		return "", fmt.Errorf("注册前断开: %w", sess.Err())
	}

	var ev proto.RegisterEvent
	if err := json.Unmarshal(payload, &ev); err != nil || ev.Type != "register" {
		// §5：注册前收到其他帧 → 协议错误断开（不礼貌地对端，无需 error 事件）
		sess.Close()
		return "", fmt.Errorf("首条事件非法: %v", err)
	}
	if ev.ProtoVersion != proto.ProtoVersion {
		s.sendEvent(sess, proto.ErrorEvent{Type: "error", Code: "VERSION_MISMATCH", Supported: []int{proto.ProtoVersion}})
		sess.Close()
		return "", fmt.Errorf("版本不兼容: %d", ev.ProtoVersion)
	}
	if ev.Role != role {
		s.sendEvent(sess, proto.ErrorEvent{Type: "error", Code: "ROLE_MISMATCH"})
		sess.Close()
		return "", fmt.Errorf("角色不符: %q", ev.Role)
	}

	if role == roleAgent {
		machineName := tokenMachine
		if tokenMachine == "" {
			// 动态 token 不绑定机器名：以注册上报的名字为准（校验并规范化）。
			name, err := normalizeMachineName(ev.MachineName)
			if err != nil {
				s.sendEvent(sess, proto.ErrorEvent{Type: "error", Code: "INVALID_MACHINE_NAME"})
				sess.Close()
				return "", fmt.Errorf("机器名非法: %w", err)
			}
			machineName = name
		} else if ev.MachineName != tokenMachine {
			s.sendEvent(sess, proto.ErrorEvent{Type: "error", Code: "MACHINE_MISMATCH"})
			sess.Close()
			return "", fmt.Errorf("机器名不符: %q ≠ token 归属 %q", ev.MachineName, tokenMachine)
		}

		entry := newMachineEntry(machineName, sess, connID, remoteAddr, ev)
		entry.tokenHash = tokenHash
		old, conflict := s.reg.AddMachineIfAllowed(entry)
		if conflict {
			// 不同 token 不能占用同一机器身份：拒绝新连接，旧连接保持在线。
			s.sendEvent(sess, proto.ErrorEvent{Type: "error", Code: "MACHINE_CONFLICT"})
			sess.Close()
			s.log.Warn("机器身份冲突，拒绝注册", "machine", entry.key, "group", machineName)
			return "", fmt.Errorf("机器身份冲突: %q 已被其他令牌占用", entry.key)
		}
		if old != nil {
			// 同一台机器（唯一键相同）重连顶替：新连接获胜，旧连接踢下线
			// （旧通道全部作废 → client 侧收 0x0001）。同组不同机器互不影响。
			s.log.Info("机器重连顶替", "machine", entry.key, "group", machineName, "oldConn", old.connID)
			old.sess.Close()
		}
		s.notifyState()
		s.sendEvent(sess, proto.RegisteredEvent{
			Type: "registered", ProtoVersion: proto.ProtoVersion,
			MachineName: machineName, Attached: entry.hasChannels(),
		})
		go func() {
			err := transport.Keepalive(sess, s.cfg.Keepalive.Interval.Std(), s.cfg.Keepalive.Timeout.Std(), entry.markPong)
			if err != nil {
				s.log.Info("心跳失败，断开机器", "machine", machineName, "err", err)
				sess.Close()
			}
		}()
		return entry.key, nil
	}

	var allowed map[string]struct{}
	if s.cfg.Access.MachineVisibility != machineVisibilityAll {
		var err error
		allowed, err = validateMachineTokenHashes(ev.MachineTokenHashes)
		if err != nil {
			s.sendEvent(sess, proto.ErrorEvent{Type: "error", Code: "INVALID_MACHINE_TOKEN_HASHES"})
			sess.Close()
			return "", fmt.Errorf("机器 token 哈希非法: %w", err)
		}
	}
	entry := newClientEntry(buildClientID(ev.Hostname, ev.PrivateIP), sess, remoteAddr)
	entry.clientType = strings.TrimSpace(ev.ClientType)
	entry.tokenHash = tokenHash
	entry.machineTokens = allowed
	s.reg.AddClient(entry)
	cs.entry = entry
	s.notifyState()
	// 先发布 registered 再发 ack：合规客户端收到 ack 后立即 OPEN，
	// 门卫若此时仍未观察到 registered 会误杀已完整注册的会话。
	cs.registered.Store(true)
	s.sendEvent(sess, proto.RegisteredEvent{Type: "registered", ProtoVersion: proto.ProtoVersion})
	go func() {
		if err := transport.Keepalive(sess, s.cfg.Keepalive.Interval.Std(), s.cfg.Keepalive.Timeout.Std(), nil); err != nil {
			s.log.Info("心跳失败，断开客户端", "client", entry.id, "err", err)
			sess.Close()
		}
	}()
	return "", nil
}

// sendEvent 在 channel 0 发送 JSON 控制事件；失败仅记日志（会话可能正在消亡）。
func (s *Server) sendEvent(sess *proto.Session, v any) {
	b, err := json.Marshal(v)
	if err != nil {
		s.log.Error("事件序列化失败", "err", err)
		return
	}
	if err := sess.SendEvent(b); err != nil {
		s.log.Debug("事件发送失败", "err", err)
	}
}

// randomID 8 字节随机 hex：连接实例标识与会话 token。
func randomID() string {
	b := make([]byte, 16)
	if _, err := rand.Read(b); err != nil {
		panic(err) // crypto/rand 故障属系统级，panic 即让进程退出
	}
	return hex.EncodeToString(b)
}
