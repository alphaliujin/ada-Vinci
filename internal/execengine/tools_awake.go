package execengine

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"runtime"
	"strings"
	"sync"
	"time"
)

const (
	keepAwakeDefaultDuration    = 30 * time.Minute
	keepAwakeMaxDuration        = 24 * time.Hour
	keepAwakePollInterval       = 5 * time.Second
	keepAwakeIdleThreshold      = 20 * time.Second
	keepAwakeDefaultDurationSec = 1800
	keepAwakeMinDurationSec     = 1
	keepAwakeMaxDurationSec     = 86400
)

var (
	errKeepAwakeUnsupported = errors.New("system_keep_awake 仅 Windows agent 支持")
	errKeepAwakeLocked      = errors.New("当前已锁屏，无法远程解锁或唤醒；请先在主机上解锁")
)

// keepAwakeBackend 封装平台相关调用；状态机保持跨平台可测。
type keepAwakeBackend interface {
	Supported() bool
	Locked() bool
	Pulse() error
	Idle() (time.Duration, error)
	EnterExecutionState() error
	LeaveExecutionState()
}

type keepAwakeStatus struct {
	Enabled      bool    `json:"enabled"`
	Locked       bool    `json:"locked"`
	ExpiresAt    *string `json:"expiresAt"`
	RemainingSec int     `json:"remainingSec"`
}

// unsupportedKeepAwakeBackend 非 Windows 与 Windows 占位后端的统一实现。
type unsupportedKeepAwakeBackend struct{}

func (unsupportedKeepAwakeBackend) Supported() bool              { return false }
func (unsupportedKeepAwakeBackend) Locked() bool                 { return true }
func (unsupportedKeepAwakeBackend) Pulse() error                 { return errKeepAwakeUnsupported }
func (unsupportedKeepAwakeBackend) Idle() (time.Duration, error) { return 0, errKeepAwakeUnsupported }
func (unsupportedKeepAwakeBackend) EnterExecutionState() error   { return errKeepAwakeUnsupported }
func (unsupportedKeepAwakeBackend) LeaveExecutionState()         {}

type awakeSession struct {
	expiresAt time.Time // 受 keepAwakeController.mu 保护
	kick      chan struct{}
	stop      chan struct{}
	done      chan struct{}
}

type keepAwakeController struct {
	backend       keepAwakeBackend
	pollEvery     time.Duration
	idleThreshold time.Duration

	// onMu 串行化 on 的启动/续期，避免首个会话 Enter 失败前被并发 on 误续期。
	onMu sync.Mutex

	mu     sync.Mutex
	active *awakeSession
}

var defaultKeepAwake = newKeepAwakeController(newPlatformKeepAwakeBackend())

func newKeepAwakeController(backend keepAwakeBackend) *keepAwakeController {
	return &keepAwakeController{
		backend:       backend,
		pollEvery:     keepAwakePollInterval,
		idleThreshold: keepAwakeIdleThreshold,
	}
}

func (c *keepAwakeController) on(duration time.Duration) (keepAwakeStatus, error) {
	c.onMu.Lock()
	defer c.onMu.Unlock()
	if !c.backend.Supported() {
		return keepAwakeStatus{}, errKeepAwakeUnsupported
	}
	if duration <= 0 || duration > keepAwakeMaxDuration {
		return keepAwakeStatus{}, fmt.Errorf("无效的保持唤醒时长")
	}
	if c.backend.Locked() {
		return keepAwakeStatus{Locked: true}, errKeepAwakeLocked
	}
	if err := c.backend.Pulse(); err != nil {
		return keepAwakeStatus{}, err
	}

	now := time.Now()
	expiresAt := now.Add(duration)

	c.mu.Lock()
	if s := c.active; s != nil {
		select {
		case <-s.done:
			c.active = nil
		default:
		}
	}
	if s := c.active; s != nil {
		s.expiresAt = expiresAt
		kick := s.kick
		c.mu.Unlock()
		select {
		case kick <- struct{}{}:
		default:
		}
		return c.status()
	}
	s := &awakeSession{
		expiresAt: expiresAt,
		kick:      make(chan struct{}, 1),
		stop:      make(chan struct{}),
		done:      make(chan struct{}),
	}
	c.active = s
	c.mu.Unlock()

	ready := make(chan error, 1)
	go c.runSession(s, ready)
	if err := <-ready; err != nil {
		c.mu.Lock()
		if c.active == s {
			c.active = nil
		}
		c.mu.Unlock()
		return keepAwakeStatus{}, err
	}
	return c.status()
}

func (c *keepAwakeController) off() (keepAwakeStatus, error) {
	if !c.backend.Supported() {
		return keepAwakeStatus{}, errKeepAwakeUnsupported
	}
	c.mu.Lock()
	s := c.active
	c.active = nil
	c.mu.Unlock()
	if s != nil {
		close(s.stop)
		select {
		case <-s.done:
		case <-time.After(2 * time.Second):
		}
	}
	return c.status()
}

func (c *keepAwakeController) status() (keepAwakeStatus, error) {
	if !c.backend.Supported() {
		return keepAwakeStatus{}, errKeepAwakeUnsupported
	}
	locked := c.backend.Locked()
	now := time.Now()

	c.mu.Lock()
	defer c.mu.Unlock()
	if c.active == nil {
		return keepAwakeStatus{Locked: locked}, nil
	}
	remaining := c.active.expiresAt.Sub(now)
	if remaining <= 0 {
		return keepAwakeStatus{Locked: locked}, nil
	}
	sec := int(math.Ceil(remaining.Seconds()))
	if sec < 1 {
		sec = 1
	}
	expires := c.active.expiresAt.UTC().Format(time.RFC3339)
	return keepAwakeStatus{
		Enabled:      true,
		Locked:       locked,
		ExpiresAt:    &expires,
		RemainingSec: sec,
	}, nil
}

func (c *keepAwakeController) wake() (keepAwakeStatus, error) {
	if !c.backend.Supported() {
		return keepAwakeStatus{}, errKeepAwakeUnsupported
	}
	if c.backend.Locked() {
		return keepAwakeStatus{Locked: true}, errKeepAwakeLocked
	}
	if err := c.backend.Pulse(); err != nil {
		return keepAwakeStatus{}, err
	}
	return c.status()
}

func (c *keepAwakeController) clearActive(s *awakeSession) {
	c.mu.Lock()
	if c.active == s {
		c.active = nil
	}
	c.mu.Unlock()
}

func (c *keepAwakeController) runSession(s *awakeSession, ready chan<- error) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	if err := c.backend.EnterExecutionState(); err != nil {
		c.clearActive(s)
		ready <- err
		close(s.done)
		return
	}
	ready <- nil
	defer func() {
		c.backend.LeaveExecutionState()
		c.clearActive(s)
		close(s.done)
	}()

	c.mu.Lock()
	deadline := s.expiresAt
	c.mu.Unlock()
	timer := time.NewTimer(time.Until(deadline))
	defer timer.Stop()
	ticker := time.NewTicker(c.pollEvery)
	defer ticker.Stop()

	for {
		select {
		case <-s.stop:
			return
		case <-s.kick:
			c.mu.Lock()
			next := s.expiresAt
			c.mu.Unlock()
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
			timer.Reset(time.Until(next))
		case <-timer.C:
			now := time.Now()
			c.mu.Lock()
			next := s.expiresAt
			expired := !now.Before(next)
			if expired && c.active == s {
				c.active = nil
			}
			c.mu.Unlock()
			if expired {
				return
			}
			timer.Reset(time.Until(next))
		case <-ticker.C:
			if c.backend.Locked() {
				c.clearActive(s)
				return
			}
			idle, err := c.backend.Idle()
			if err == nil && idle >= c.idleThreshold {
				_ = c.backend.Pulse()
			}
		}
	}
}

func idleFromTicks(lastInput, now uint32) time.Duration {
	return time.Duration(uint32(now-lastInput)) * time.Millisecond
}

func desktopNameIsUnlocked(name string) bool {
	return strings.EqualFold(name, "Default")
}

func init() {
	registerTool("system_keep_awake", "保持 Windows 唤醒并防止自动锁屏（仅 Windows agent 支持）",
		json.RawMessage(`{"type":"object","required":["action"],"properties":{"action":{"type":"string","enum":["on","off","status","wake"]},"durationSec":{"type":"integer","minimum":1,"maximum":86400,"default":1800}}}`),
		func(e *engine, ctx context.Context, args json.RawMessage) (any, *rpcError) {
			return e.keepAwakeTool(args)
		})
}

func (e *engine) keepAwakeTool(args json.RawMessage) (any, *rpcError) {
	var fields map[string]json.RawMessage
	if len(args) > 0 {
		if err := json.Unmarshal(args, &fields); err != nil {
			return nil, &rpcError{Code: -32602, Message: "参数格式错误: " + err.Error()}
		}
	}
	var action string
	if raw, ok := fields["action"]; ok {
		if err := json.Unmarshal(raw, &action); err != nil {
			return nil, &rpcError{Code: -32602, Message: "action 必须是 on、off、status 或 wake"}
		}
	}
	switch action {
	case "on", "off", "status", "wake":
	default:
		return nil, &rpcError{Code: -32602, Message: "action 必须是 on、off、status 或 wake"}
	}
	durationSec := int64(keepAwakeDefaultDurationSec)
	if raw, ok := fields["durationSec"]; ok {
		var value *int64
		if err := json.Unmarshal(raw, &value); err != nil || value == nil {
			return nil, &rpcError{Code: -32602, Message: "durationSec 必须是 1..86400 的整数"}
		}
		if *value < keepAwakeMinDurationSec || *value > keepAwakeMaxDurationSec {
			return nil, &rpcError{Code: -32602, Message: "durationSec 必须在 1..86400 之间"}
		}
		durationSec = *value
	}

	ctrl := e.opts.keepAwake
	if ctrl == nil {
		ctrl = defaultKeepAwake
	}
	var (
		status keepAwakeStatus
		err    error
	)
	switch action {
	case "on":
		status, err = ctrl.on(time.Duration(durationSec) * time.Second)
	case "off":
		status, err = ctrl.off()
	case "status":
		status, err = ctrl.status()
	case "wake":
		status, err = ctrl.wake()
	}
	if err != nil {
		switch {
		case errors.Is(err, errKeepAwakeUnsupported), errors.Is(err, errKeepAwakeLocked):
			return nil, &rpcError{Code: -32603, Message: err.Error()}
		default:
			return nil, &rpcError{Code: -32603, Message: "保持唤醒失败: " + err.Error()}
		}
	}
	return status, nil
}
