package agent

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"math/rand"
	"sync"
	"time"

	"github.com/alpha/ada-vinci/internal/execengine"
	"github.com/alpha/ada-vinci/internal/proto"
	"github.com/alpha/ada-vinci/internal/transport"
)

// Options agent 运行参数（测试注入快节奏）。
type Options struct {
	RegisterTimeout   time.Duration
	KeepaliveInterval time.Duration
	KeepaliveTimeout  time.Duration
	BackoffBase       time.Duration
	BackoffMax        time.Duration
	BackoffJitter     float64
	Dialer            Dialer
	Exec              execengine.Options
	LogCapacity       int
}

// DefaultOptions 生产缺省：10s 注册等待 / 30s 心跳间隔 / 60s 心跳超时 /
// 1s 起 60s 封顶 ±20% 抖动退避 / 1000 条日志。
func DefaultOptions() Options {
	return Options{
		RegisterTimeout:   10 * time.Second,
		KeepaliveInterval: 30 * time.Second,
		KeepaliveTimeout:  60 * time.Second,
		BackoffBase:       time.Second,
		BackoffMax:        60 * time.Second,
		BackoffJitter:     0.2,
		Exec:              execengine.DefaultOptions(),
		LogCapacity:       1000,
	}
}

// maxAgentChannels 单条 agent 会话同时接受的通道上限：与 relay 每客户端
// 通道上限一致，防止多个 relay 连接向同一 agent 叠加数万通道。
const maxAgentChannels = 256

// Agent 共享核心：重连循环 + 通道路由 + 状态/日志。
type Agent struct {
	cfg  *Config
	opts Options

	mu        sync.Mutex
	state     RelayState
	retryIn   time.Duration
	clients   map[string]bool
	channels  map[*proto.Channel]struct{}
	attached  bool
	lastError string
	fatalErr  string

	traffic *trafficStats

	logs *LogQueue
}

func New(cfg *Config, opts Options) *Agent {
	if opts.LogCapacity <= 0 {
		opts.LogCapacity = 1000
	}
	return &Agent{
		cfg:      cfg,
		opts:     opts,
		clients:  map[string]bool{},
		channels: map[*proto.Channel]struct{}{},
		traffic:  &trafficStats{},
		logs:     NewLogQueue(opts.LogCapacity),
	}
}

// Logs 非阻塞日志队列（UI 拉取，慢消费丢最旧）。
func (a *Agent) Logs() *LogQueue { return a.logs }

// Status 状态快照（UI 轮询）。流量快照在状态锁释放后获取，两把锁不嵌套。
func (a *Agent) Status() Status {
	a.mu.Lock()
	st := Status{
		State:     a.state,
		RetryIn:   a.retryIn,
		LastError: a.lastError,
		FatalErr:  a.fatalErr,
	}
	st.AttachedCount = len(a.clients)
	if st.AttachedCount == 0 && a.attached {
		st.AttachedCount = 1 // registered.attached=true 但尚未见 attach 事件
	}
	a.mu.Unlock()
	st.BytesIn, st.BytesOut = a.traffic.snapshot()
	return st
}

// setLastError 记录最近非致命错误（连接失败/会话断开），供 UI 展示。
func (a *Agent) setLastError(msg string) {
	clean := sanitizeLogText(msg)
	a.mu.Lock()
	a.lastError = clean
	a.mu.Unlock()
}

// setState 状态迁移 + 日志（同状态不重复记录）。
func (a *Agent) setState(s RelayState) {
	a.mu.Lock()
	if a.state == s {
		a.mu.Unlock()
		return
	}
	a.state = s
	a.mu.Unlock()
	a.logs.Push("状态: " + s.String())
}

func (a *Agent) setRetryIn(d time.Duration) {
	if d < 0 {
		d = 0
	}
	a.mu.Lock()
	a.retryIn = d
	a.mu.Unlock()
}

// resetSessionState 会话断开的本地清理：接入集合与 attached 均归属旧会话。
func (a *Agent) resetSessionState() {
	a.mu.Lock()
	a.clients = map[string]bool{}
	a.channels = map[*proto.Channel]struct{}{}
	a.attached = false
	a.mu.Unlock()
}

// trackChannel 登记新通道；超过上限返回 false，由 proto.Session 回 REJECTED。
func (a *Agent) trackChannel(ch *proto.Channel) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	if len(a.channels) >= maxAgentChannels {
		return false
	}
	a.channels[ch] = struct{}{}
	return true
}

func (a *Agent) untrackChannel(ch *proto.Channel) {
	a.mu.Lock()
	delete(a.channels, ch)
	a.mu.Unlock()
}

// Run 阻塞运行至 ctx 取消（返回 nil）或致命错误（返回该错误）。
func (a *Agent) Run(ctx context.Context) error {
	// 抖动必须启用（spec §3.3 ±20%）：注入真随机源，nil rng 会静默关闭抖动。
	bo := NewBackoff(a.opts.BackoffBase, a.opts.BackoffMax, a.opts.BackoffJitter,
		rand.New(rand.NewSource(time.Now().UnixNano())))
	for {
		a.setState(StateConnecting)
		sessCtx, sessCancel := context.WithCancel(ctx)
		handler := proto.HandlerFunc(func(ch *proto.Channel, open []byte) error {
			return a.handleOpen(sessCtx, ch, open)
		})
		sess, reg, err := Connect(sessCtx, a.cfg, handler, countingDialer(a.opts.Dialer, a.traffic), a.opts.RegisterTimeout)
		if err != nil {
			sessCancel()
			if IsFatal(err) {
				a.markStopped(err)
				return err
			}
			if ctx.Err() != nil {
				a.setState(StateStopped)
				return nil
			}
			// 非致命错误也会无限重试：把原因写进日志与 LastError，否则 UI 只有
			// 「重连中」，配置错误与网络故障无法区分。
			msg := errString(err)
			a.setLastError(msg)
			a.logs.PushLevel(LogWarn, "连接失败: "+msg)
			if !a.backoffWait(ctx, bo) {
				return nil
			}
			continue
		}

		// 注册成功：重置退避、进入已连接、记录初始 attached。
		// LastError 必须在状态迁移前清空：观察到 StateConnected 的读者必见空错误。
		bo.Reset()
		a.mu.Lock()
		a.lastError = ""
		a.attached = reg.Attached
		a.mu.Unlock()
		a.setState(StateConnected)
		a.logs.Push("已连接 relay，分组 " + a.cfg.Name)

		eventDone := make(chan struct{})
		go func() {
			defer close(eventDone)
			a.eventLoop(sessCtx, sess)
		}()
		go func() {
			if err := transport.Keepalive(sess, a.opts.KeepaliveInterval, a.opts.KeepaliveTimeout, nil); err != nil {
				sess.Close() // 心跳失败：关会话触发重连
			}
		}()

		select {
		case <-sess.Done():
			sessCancel()
			// 先等旧 eventLoop 退出再清理：它可能在 select 中先取到已排队的
			// attach 事件，若清理在前，迟到的 handleEvent 会把旧会话的客户端
			// 写回新会话的接入集合。LogQueue.Push 非阻塞，等待不会死锁。
			<-eventDone
			a.resetSessionState()
			if ctx.Err() != nil {
				a.setState(StateStopped)
				return nil
			}
			msg := errString(sess.Err())
			a.setLastError(msg)
			a.logs.PushLevel(LogWarn, "会话断开: "+msg)
			if !a.backoffWait(ctx, bo) {
				return nil
			}
		case <-ctx.Done():
			sess.Close()
			sessCancel()
			<-eventDone
			a.resetSessionState()
			a.setState(StateStopped)
			return nil
		}
	}
}

// backoffWait 重连等待；每 100ms 刷新 RetryIn 快照，供 UI 倒计时。
// 返回 false 表示 ctx 取消（状态已置为已停止）。
func (a *Agent) backoffWait(ctx context.Context, bo *Backoff) bool {
	a.setState(StateReconnecting)
	d := bo.Next()
	deadline := time.NewTimer(d)
	defer deadline.Stop()
	tick := time.NewTicker(100 * time.Millisecond)
	defer tick.Stop()
	start := time.Now()
	for {
		a.setRetryIn(d - time.Since(start))
		select {
		case <-deadline.C:
			a.setRetryIn(0)
			return true
		case <-ctx.Done():
			a.setRetryIn(0)
			a.setState(StateStopped)
			return false
		case <-tick.C:
		}
	}
}

func (a *Agent) markStopped(err error) {
	a.mu.Lock()
	a.fatalErr = err.Error()
	a.mu.Unlock()
	a.logs.PushLevel(LogError, err.Error())
	a.setState(StateStopped)
}

// eventLoop 消费 channel 0 事件（attach/detach 维护客户端集合）。
// 会话生命周期清理由 Run 在 sess.Done 分支同步完成，此处只处理在途事件。
func (a *Agent) eventLoop(ctx context.Context, sess *proto.Session) {
	for {
		select {
		case <-ctx.Done():
			return
		case <-sess.Done():
			return
		case raw := <-sess.Events():
			a.handleEvent(raw)
		}
	}
}

func (a *Agent) handleEvent(raw []byte) {
	var probe struct{ Type string }
	if jsonUnmarshal(raw, &probe) != nil {
		return
	}
	switch probe.Type {
	case "attach":
		var ev proto.AttachEvent
		if jsonUnmarshal(raw, &ev) == nil && ev.Client != "" {
			a.mu.Lock()
			a.clients[ev.Client] = true
			a.attached = false // 显式事件流优先于注册快照（否则 detach 后残留计数 1）
			a.mu.Unlock()
			a.logs.Push("客户端接入: " + ev.Client)
		}
	case "detach":
		var ev proto.DetachEvent
		if jsonUnmarshal(raw, &ev) == nil && ev.Client != "" {
			a.mu.Lock()
			delete(a.clients, ev.Client)
			a.attached = false
			a.mu.Unlock()
			a.logs.Push("客户端断开: " + ev.Client)
		}
	}
}

var errUnknownChannel = errors.New("agent: 未知通道类型")
var errTooManyChannels = errors.New("agent: 通道数超过上限")

// handleOpen 处理 OPEN：先登记通道（受 maxAgentChannels 限制），再分流。
// 异步分支由各自 goroutine 结束时释放登记；同步错误路径在此释放。
func (a *Agent) handleOpen(ctx context.Context, ch *proto.Channel, open []byte) error {
	if !a.trackChannel(ch) {
		return errTooManyChannels
	}
	if err := a.route(ctx, ch, open); err != nil {
		a.untrackChannel(ch)
		return err
	}
	return nil
}

// route OPEN 分流（spec §3.5）。返回错误时 Session 自动 CLOSE(0x0003)。
// 成功的异步分支负责在 goroutine 结束时调用 untrackChannel。
func (a *Agent) route(ctx context.Context, ch *proto.Channel, open []byte) error {
	p, err := proto.ParseOpenPayload(open)
	if err != nil {
		return err // Session 自动 CLOSE(0x0003)
	}
	switch p.Type {
	case proto.ChannelTypeExec:
		go func() {
			defer a.untrackChannel(ch)
			_ = execengine.Serve(ctx, ch, a.opts.Exec)
			_ = ch.Close()
			// CLOSE 仅半关闭发送方向，仍须读取在途数据以归还流控信用。
			_, _ = io.Copy(io.Discard, ch)
		}()
		return nil
	case proto.ChannelTypeTCPForward:
		if p.DialAddr == "" {
			ch.CloseReason(proto.CloseRejected)
			// 排空对端在途数据：归还流控信用，避免 relay 桥接泵永久阻塞。
			go func() {
				defer a.untrackChannel(ch)
				_, _ = io.Copy(io.Discard, ch)
			}()
			return nil // 「同侧端口」语义只能由客户端填，缺省拒绝
		}
		addr := p.DialAddr
		go func() {
			defer a.untrackChannel(ch)
			if err := Forward(ctx, ch, addr); err != nil {
				// Forward 拨号失败已自行 CLOSE(0x0003)；泵内错误按其契约吞掉，
				// 拨号错误在此记录并写入 LastError（与 macOS 一致），保证各平台
				// UI 的日志与「最后错误」都能看到。
				a.setLastError("tcp-forward: " + err.Error())
				a.logs.PushLevel(LogError, "tcp-forward 拨号失败: "+err.Error())
			}
		}()
		return nil
	}
	return errUnknownChannel
}

// jsonUnmarshal 薄封装（测试可替换点保持与计划一致）。
func jsonUnmarshal(b []byte, v any) error { return json.Unmarshal(b, v) }

// errString 错误文案；nil（主动关闭，无原因）按 EOF 记录。
func errString(err error) string {
	if err != nil {
		return err.Error()
	}
	return "EOF"
}
