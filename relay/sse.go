package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"sync"
	"time"
)

// eventHub 向所有 SSE 订阅者广播状态帧。
// 订阅 channel cap=1：广播永不阻塞，慢订阅者只保留最新帧（状态快照后到者胜）。
type eventHub struct {
	mu   sync.Mutex
	subs map[chan []byte]struct{}
}

func newEventHub() *eventHub {
	return &eventHub{subs: map[chan []byte]struct{}{}}
}

func (h *eventHub) subscribe() chan []byte {
	ch := make(chan []byte, 1)
	h.mu.Lock()
	h.subs[ch] = struct{}{}
	h.mu.Unlock()
	return ch
}

func (h *eventHub) unsubscribe(ch chan []byte) {
	h.mu.Lock()
	delete(h.subs, ch)
	h.mu.Unlock()
}

// broadcast 非阻塞投递：满时挤掉最旧帧再放新帧。
func (h *eventHub) broadcast(b []byte) {
	h.mu.Lock()
	defer h.mu.Unlock()
	for ch := range h.subs {
		select {
		case ch <- b:
		default:
			select {
			case <-ch:
			default:
			}
			select {
			case ch <- b:
			default:
			}
		}
	}
}

// stateJSON 当前状态快照（管理 API 与 SSE 的同一载荷）。
func (s *Server) stateJSON() []byte {
	machines, clients := s.reg.Snapshot()
	machines = s.applyAliases(machines, nil)
	b, err := json.Marshal(map[string]any{
		"machines": machines,
		"clients":  clients,
		"ts":       time.Now().Unix(),
	})
	if err != nil {
		// 快照结构固定，不可序列化属编程错误
		panic(fmt.Sprintf("relay: 状态快照序列化失败: %v", err))
	}
	return b
}

// notifyState 广播新快照；100ms 去抖合并突发变更（如重连顶替的上下线连环）。
// 字节计数不触发通知——由周期帧兜底对齐。
func (s *Server) notifyState() {
	s.notifyMu.Lock()
	if s.notifyPending {
		s.notifyMu.Unlock()
		return
	}
	s.notifyPending = true
	s.notifyMu.Unlock()
	time.AfterFunc(100*time.Millisecond, func() {
		s.notifyMu.Lock()
		s.notifyPending = false
		s.notifyMu.Unlock()
		s.hub.broadcast(s.stateJSON())
	})
}

// adminAuthStillValid 复核 SSE 建连时使用的凭证：logout、admin token 轮换
// 或 cookie 过期后，已建立的流也必须结束，不能只靠建连时的一次鉴权。
func (s *Server) adminAuthStillValid(r *http.Request) bool {
	if c, err := r.Cookie(adminCookieName); err == nil && s.admin.valid(c.Value) {
		return true
	}
	tok := bearerToken(r)
	return tok != "" && constantTimeEqual(tok, s.adminTokens.current())
}

// handleEvents SSE 状态流：订阅 → 立即快照 → 周期帧 + 通知帧直到断开。
func (s *Server) handleEvents(w http.ResponseWriter, r *http.Request) {
	fl, ok := w.(http.Flusher)
	if !ok {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "streaming unsupported"})
		return
	}
	// SSE 是长连接：清除 http.Server 的读写 deadline，避免 WriteTimeout/ReadTimeout
	// 在流存活期间触发。其他普通 handler 仍受服务器级超时保护。
	rc := http.NewResponseController(w)
	_ = rc.SetReadDeadline(time.Time{})
	_ = rc.SetWriteDeadline(time.Time{})
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("X-Accel-Buffering", "no")
	w.WriteHeader(http.StatusOK)

	ch := s.hub.subscribe()
	defer s.hub.unsubscribe(ch)

	write := func(b []byte) bool {
		if _, err := fmt.Fprintf(w, "event: state\ndata: %s\n\n", b); err != nil {
			return false
		}
		fl.Flush()
		return true
	}
	if !write(s.stateJSON()) {
		return
	}
	tick := time.NewTicker(time.Duration(s.sseTick.Load()))
	defer tick.Stop()
	for {
		select {
		case <-r.Context().Done():
			return
		case b := <-ch:
			if !s.adminAuthStillValid(r) {
				return
			}
			if !write(b) {
				return
			}
		case <-tick.C:
			if !s.adminAuthStillValid(r) {
				return
			}
			if !write(s.stateJSON()) {
				return
			}
		}
	}
}
