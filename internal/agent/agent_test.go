package agent

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/alpha/ada-vinci/internal/execengine"
	"github.com/alpha/ada-vinci/internal/proto"
	"github.com/alpha/ada-vinci/internal/transport"
)

// fastOpts 测试节奏参数：注册/心跳/退避全部缩短。
func fastOpts(d Dialer) Options {
	o := DefaultOptions()
	o.RegisterTimeout = 500 * time.Millisecond
	o.KeepaliveInterval = 200 * time.Millisecond
	o.KeepaliveTimeout = 400 * time.Millisecond
	o.BackoffBase = 10 * time.Millisecond
	o.BackoffMax = 50 * time.Millisecond
	o.Dialer = d
	return o
}

// waitState 有界轮询等待目标状态（5ms 间隔，5s 上限）。
func waitState(t *testing.T, a *Agent, want RelayState) {
	t.Helper()
	deadline := time.After(5 * time.Second)
	for {
		if a.Status().State == want {
			return
		}
		select {
		case <-deadline:
			t.Fatalf("等待状态 %v 超时，当前 %v", want, a.Status())
		case <-time.After(5 * time.Millisecond):
		}
	}
}

func waitCount(t *testing.T, a *Agent, want int) {
	t.Helper()
	deadline := time.After(3 * time.Second)
	for a.Status().AttachedCount != want {
		select {
		case <-deadline:
			t.Fatalf("等待 count=%d 超时，当前 %d", want, a.Status().AttachedCount)
		case <-time.After(5 * time.Millisecond):
		}
	}
}

// pipeDial 内存拨号：每次 dial 生成一对 PipePair，relay 侧递到 srvCh。
type pipeDial struct{ srvCh chan proto.Transport }

func (p *pipeDial) dial(ctx context.Context, url string, header http.Header) (proto.Transport, error) {
	tr, srv := proto.PipePair()
	p.srvCh <- srv
	return tr, nil
}

// relayStub 内存 relay：接受 agent 注册，可编程控制事件与断开。
type relayStub struct {
	sess        *proto.Session
	d           *pipeDial
	regAttached bool // registered 事件中的 attached 字段值
}

func newRelayStub(t *testing.T) *relayStub {
	t.Helper()
	return &relayStub{d: &pipeDial{srvCh: make(chan proto.Transport, 8)}}
}

// acceptOnce 从拨号队列取一端建 relay 侧会话；reply 为 true 时回应 registered。
func (rs *relayStub) acceptOnce(t *testing.T, reply bool) {
	t.Helper()
	var srv proto.Transport
	select {
	case srv = <-rs.d.srvCh:
	case <-time.After(5 * time.Second):
		t.Fatal("等待 agent 拨号超时")
	}
	ss := proto.NewSession(srv, proto.RoleInitiator, nil)
	rs.sess = ss
	t.Cleanup(func() { ss.Close() })
	go func() {
		for {
			select {
			case <-ss.Done():
				return
			case raw := <-ss.Events():
				var probe struct{ Type string }
				if json.Unmarshal(raw, &probe) != nil {
					continue
				}
				if probe.Type == "register" && reply {
					sendJSON(ss, proto.RegisteredEvent{Type: "registered", ProtoVersion: proto.ProtoVersion, Attached: rs.regAttached})
				}
			}
		}
	}()
}

func TestRunConnectsAndReconnects(t *testing.T) {
	rs := newRelayStub(t)
	a := New(&Config{RelayURL: "https://r.example.com", Token: "tok", Name: "n"}, fastOpts(rs.d.dial))

	ctx, cancel := context.WithCancel(context.Background())
	runDone := make(chan error, 1)
	go func() { runDone <- a.Run(ctx) }()

	rs.acceptOnce(t, true) // 第一次：注册成功
	waitState(t, a, StateConnected)
	// 注册握手是一次真实收发：流量计数必须在成功路径上已接线。
	if st := a.Status(); st.BytesIn <= 0 || st.BytesOut <= 0 {
		t.Fatalf("注册成功后流量计数应非零: in=%d out=%d", st.BytesIn, st.BytesOut)
	}

	rs.sess.Close() // relay 侧断开
	waitState(t, a, StateReconnecting)

	rs.acceptOnce(t, true) // 第二次：重连成功
	waitState(t, a, StateConnected)

	cancel()
	if err := <-runDone; err != nil {
		t.Fatalf("ctx 取消应返回 nil: %v", err)
	}
	if a.Status().State != StateStopped {
		t.Fatalf("取消后应已停止: %v", a.Status())
	}
}

func TestRunLogsNonFatalConnectErrors(t *testing.T) {
	// 非致命拨号失败会无限重试：原因必须进入日志，UI 不能只显示「重连中」。
	d := func(context.Context, string, http.Header) (proto.Transport, error) {
		return nil, errors.New("dial boom")
	}
	a := New(&Config{RelayURL: "https://r.example.com", Token: "tok", Name: "n"}, fastOpts(d))
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	if err := a.Run(ctx); err != nil {
		t.Fatalf("ctx 超时应返回 nil: %v", err)
	}
	entries := a.Logs().DrainAll()
	texts := make([]string, 0, len(entries))
	for _, e := range entries {
		texts = append(texts, e.Text)
	}
	logs := strings.Join(texts, "\n")
	if !strings.Contains(logs, "连接失败: dial boom") {
		t.Fatalf("日志未包含连接失败原因: %q", logs)
	}
}

// TestLastErrorSetThenClearedOnConnect LastError 生命周期：非致命连接失败写入，
// 注册成功（进入已连接）时清空——观察到 StateConnected 的读者必见空错误。
func TestLastErrorSetThenClearedOnConnect(t *testing.T) {
	rs := newRelayStub(t)
	var failed atomic.Bool
	d := func(ctx context.Context, url string, h http.Header) (proto.Transport, error) {
		if failed.CompareAndSwap(false, true) {
			return nil, errors.New("dial boom")
		}
		return rs.d.dial(ctx, url, h)
	}
	a := New(&Config{RelayURL: "https://r.example.com", Token: "tok", Name: "n"}, fastOpts(d))
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	go func() { _ = a.Run(ctx) }()
	deadline := time.Now().Add(500 * time.Millisecond)
	for a.Status().LastError == "" && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	if a.Status().LastError == "" {
		t.Fatal("拨号失败后 LastError 应非空")
	}
	// 同步等待重试拨号（srvCh 带缓冲，acceptOnce 立即返回）。
	// 不用 go：acceptOnce 内含 t.Cleanup/t.Fatal，仅测试 goroutine 可调用。
	rs.acceptOnce(t, true)
	waitState(t, a, StateConnected)
	if got := a.Status().LastError; got != "" {
		t.Fatalf("注册成功后 LastError 应清空，got %q", got)
	}
}

func TestRunFatalStops(t *testing.T) {
	d := func(ctx context.Context, url string, header http.Header) (proto.Transport, error) {
		return nil, &transport.HandshakeError{Status: 401}
	}
	a := New(&Config{RelayURL: "https://r.example.com", Token: "bad", Name: "n"}, fastOpts(d))
	err := a.Run(context.Background())
	if !IsFatal(err) {
		t.Fatalf("应返回致命错误: %v", err)
	}
	if a.Status().State != StateStopped || a.Status().FatalErr == "" {
		t.Fatalf("状态应已停止且带错误: %+v", a.Status())
	}
}

func TestRunAttachDetachCount(t *testing.T) {
	rs := newRelayStub(t)
	a := New(&Config{RelayURL: "https://r.example.com", Token: "t", Name: "n"}, fastOpts(rs.d.dial))
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go a.Run(ctx)

	rs.acceptOnce(t, true)
	waitState(t, a, StateConnected)

	sendJSON(rs.sess, proto.AttachEvent{Type: "attach", Client: "c1", Channels: 1})
	sendJSON(rs.sess, proto.AttachEvent{Type: "attach", Client: "c2", Channels: 1})
	waitCount(t, a, 2)
	sendJSON(rs.sess, proto.DetachEvent{Type: "detach", Client: "c1"})
	waitCount(t, a, 1)
}

// TestRunAttachedSnapshotSupersededByEvents 回归：registered.attached 仅为初始快照，
// 显式 attach/detach 事件流到达后必须接管计数（否则 detach 后残留 1）。
func TestRunAttachedSnapshotSupersededByEvents(t *testing.T) {
	rs := newRelayStub(t)
	rs.regAttached = true // relay 注册时报告已有客户端接入
	a := New(&Config{RelayURL: "https://r.example.com", Token: "t", Name: "n"}, fastOpts(rs.d.dial))
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go a.Run(ctx)

	rs.acceptOnce(t, true)
	waitState(t, a, StateConnected)
	waitCount(t, a, 1) // 快照兜底

	sendJSON(rs.sess, proto.DetachEvent{Type: "detach", Client: "c1"})
	waitCount(t, a, 0)
}

// ---- OPEN 路由直测：真 Session 对 + 真 execengine/Forward ----

// chanRead 携带一次通道读结果。
type chanRead struct {
	b   []byte
	err error
}

// readBytesWithin 从通道累积读到 n 字节或遇错；3s 界限防回归挂起整个套件。
func readBytesWithin(t *testing.T, ch *proto.Channel, n int) ([]byte, error) {
	t.Helper()
	done := make(chan chanRead, 1)
	go func() {
		buf := make([]byte, 0, n)
		tmp := make([]byte, n)
		for len(buf) < n {
			m, err := ch.Read(tmp)
			buf = append(buf, tmp[:m]...)
			if err != nil {
				done <- chanRead{b: buf, err: err}
				return
			}
		}
		done <- chanRead{b: buf}
	}()
	select {
	case r := <-done:
		return r.b, r.err
	case <-time.After(3 * time.Second):
		t.Fatal("通道读取超时")
		return nil, nil
	}
}

// readLineWithin 读取一行 NDJSON 响应（3s 界限）。
func readLineWithin(t *testing.T, ch *proto.Channel) (string, error) {
	t.Helper()
	done := make(chan chanRead, 1)
	go func() {
		line, err := bufio.NewReader(ch).ReadString('\n')
		done <- chanRead{b: []byte(line), err: err}
	}()
	select {
	case r := <-done:
		return string(r.b), r.err
	case <-time.After(3 * time.Second):
		t.Fatal("等待 JSON-RPC 响应行超时")
		return "", nil
	}
}

// isCloseRejected 判 err 是否为 CLOSE(0x0003)。
func isCloseRejected(err error) bool {
	var ce *proto.CloseError
	return errors.As(err, &ce) && ce.Reason == proto.CloseRejected
}

// openRoutedChannel 构造内存 Session 对：agent 侧为 Acceptor 且 handler 直接调用
// a.route；返回客户端（发起方）通道。客户端关闭会话由 t.Cleanup 负责。
func openRoutedChannel(t *testing.T, a *Agent, openPayload string) *proto.Channel {
	t.Helper()
	clientTr, agentTr := proto.PipePair()
	agentSess := proto.NewSession(agentTr, proto.RoleAcceptor, proto.HandlerFunc(func(ch *proto.Channel, open []byte) error {
		return a.route(context.Background(), ch, open)
	}))
	clientSess := proto.NewSession(clientTr, proto.RoleInitiator, nil)
	t.Cleanup(func() {
		clientSess.Close()
		agentSess.Close()
	})
	ch, err := clientSess.OpenChannel([]byte(openPayload))
	if err != nil {
		t.Fatalf("OpenChannel: %v", err)
	}
	return ch
}

// openRawRoutedChannel 构造内存传输对：agent 侧会话 handler 直接调用 a.route，
// 返回发起侧原始传输（不建 proto.Session）。原始对端按线协议自行记账流控：
// 精确模拟 relay 桥接泵的线级行为，并让信用归还成为可显式断言的证据。
func openRawRoutedChannel(t *testing.T, a *Agent, openPayload string) proto.Transport {
	t.Helper()
	clientTr, agentTr := proto.PipePair()
	agentSess := proto.NewSession(agentTr, proto.RoleAcceptor, proto.HandlerFunc(func(ch *proto.Channel, open []byte) error {
		return a.route(context.Background(), ch, open)
	}))
	t.Cleanup(func() { agentSess.Close() })
	if err := clientTr.Send(proto.Frame{Kind: proto.KindOpen, Channel: 1, Payload: []byte(openPayload)}.Encode()); err != nil {
		t.Fatalf("发送 OPEN: %v", err)
	}
	return clientTr
}

func TestAcceptRoutingMatrix(t *testing.T) {
	a := New(&Config{RelayURL: "https://r", Token: "t", Name: "n"}, DefaultOptions())

	t.Run("tcp-forward 缺 dialAddr 拒绝", func(t *testing.T) {
		ch := openRoutedChannel(t, a, `{"type":"tcp-forward"}`)
		b, err := readBytesWithin(t, ch, 16)
		if err == nil || !isCloseRejected(err) {
			t.Fatalf("缺 dialAddr 应 CLOSE(0x0003): %v %q", err, b)
		}
	})

	// 回归：拒绝路径发完 CLOSE 后必须继续排水。否则超过 256 KiB 初始窗口的
	// 在途数据永远拿不到 WINDOW 信用，relay 的 client→agent 泵阻塞在 Write。
	// 这里用原始协议对端而非 openRoutedChannel：原始对端按线协议自行记账，
	// 精确模拟 relay 桥接泵的线级行为，并让信用归还成为可显式断言的证据。
	t.Run("tcp-forward 缺 dialAddr 拒绝后排水", func(t *testing.T) {
		tr := openRawRoutedChannel(t, a, `{"type":"tcp-forward"}`)
		expectCloseRejectedFrame(t, tr, 1)
		floodWithinCredit(t, tr, 1, 512<<10)
	})

	t.Run("未知类型拒绝", func(t *testing.T) {
		ch := openRoutedChannel(t, a, `{"type":"bogus"}`)
		b, err := readBytesWithin(t, ch, 16)
		if err == nil || !isCloseRejected(err) {
			t.Fatalf("未知类型应 CLOSE(0x0003): %v %q", err, b)
		}
	})
}

func TestAcceptRoutesExec(t *testing.T) {
	a := New(&Config{RelayURL: "https://r", Token: "t", Name: "n"}, DefaultOptions())
	ch := openRoutedChannel(t, a, `{"type":"exec"}`)

	req := `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}` + "\n"
	if _, err := ch.Write([]byte(req)); err != nil {
		t.Fatalf("写入 initialize: %v", err)
	}
	line, err := readLineWithin(t, ch)
	if err != nil {
		t.Fatalf("读取 initialize 响应: %v", err)
	}
	if !strings.Contains(line, `"result"`) || !strings.Contains(line, `"agent"`) {
		t.Fatalf("initialize 响应: %s", line)
	}
}

func TestAcceptRoutesTCPForward(t *testing.T) {
	addr := echoServer(t)
	a := New(&Config{RelayURL: "https://r", Token: "t", Name: "n"}, DefaultOptions())
	ch := openRoutedChannel(t, a, `{"type":"tcp-forward","dialAddr":"`+addr+`"}`)

	if _, err := ch.Write([]byte("ping")); err != nil {
		t.Fatalf("写入: %v", err)
	}
	b, err := readBytesWithin(t, ch, 4)
	if err != nil {
		t.Fatalf("读取回显: %v", err)
	}
	if string(b) != "ping" {
		t.Fatalf("回显 %q", b)
	}
}

// TestAcceptExecClosesOnEOF 回归：客户端半关闭（通道 EOF）→ Serve 返回后，
// route 必须回 CLOSE(NORMAL)；客户端随后的读应在有界等待内得到 io.EOF，
// 而非无限挂起或 CloseError。缺失收尾会让 relay 桥接泵永不结束（T15 实证）。
func TestAcceptExecClosesOnEOF(t *testing.T) {
	a := New(&Config{RelayURL: "https://r", Token: "t", Name: "n"}, DefaultOptions())
	ch := openRoutedChannel(t, a, `{"type":"exec"}`)

	req := `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}` + "\n"
	if _, err := ch.Write([]byte(req)); err != nil {
		t.Fatalf("写入 initialize: %v", err)
	}
	if _, err := readLineWithin(t, ch); err != nil {
		t.Fatalf("读取 initialize 响应: %v", err)
	}

	if err := ch.Close(); err != nil { // 客户端半关闭：不再写，仍可读
		t.Fatalf("客户端 Close: %v", err)
	}
	_, err := readBytesWithin(t, ch, 1)
	if err != io.EOF {
		t.Fatalf("Serve 返回后应收到 CLOSE(NORMAL)（io.EOF），得到 %v", err)
	}
}

func TestAcceptExecDrainsAfterOversizedLine(t *testing.T) {
	a := New(&Config{RelayURL: "https://r", Token: "t", Name: "n"}, DefaultOptions())
	ch := openRoutedChannel(t, a, `{"type":"exec"}`)
	written := make(chan error, 1)
	go func() {
		chunk := make([]byte, proto.MaxPayload)
		for remaining := execengine.MaxLineBytes; remaining > 0; remaining -= len(chunk) {
			if _, err := ch.Write(chunk); err != nil {
				written <- err
				return
			}
		}
		if _, err := ch.Write(make([]byte, 2*proto.InitialWindow)); err != nil {
			written <- err
			return
		}
		written <- ch.Close()
	}()

	line, err := readLineWithin(t, ch)
	if err != nil {
		t.Fatalf("读取超长行错误响应: %v", err)
	}
	var response struct {
		Error struct {
			Code int `json:"code"`
		} `json:"error"`
	}
	if err := json.Unmarshal([]byte(line), &response); err != nil || response.Error.Code != -32700 {
		t.Fatalf("超长行应回 -32700: %s (%v)", line, err)
	}
	if _, err := readBytesWithin(t, ch, 1); err != io.EOF {
		t.Fatalf("错误响应后应半关闭通道: %v", err)
	}
	select {
	case err := <-written:
		if err != nil {
			t.Fatalf("在途数据写入失败: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("Serve 退出后未排空通道：超过初始窗口的在途写入仍被阻塞")
	}
}

// TestAcceptRoutesTCPForwardDialFailLogs 覆盖 Forward 拨号错误的日志与 LastError
// 义务：Forward 已自行 CLOSE(0x0003)，路由层仍须把错误写进 a.logs 供 UI 可见，
// 并写入 LastError（与 macOS 一致），使 Linux/Windows 也能显示最后错误。
func TestAcceptRoutesTCPForwardDialFailLogs(t *testing.T) {
	a := New(&Config{RelayURL: "https://r", Token: "t", Name: "n"}, DefaultOptions())
	ch := openRoutedChannel(t, a, `{"type":"tcp-forward","dialAddr":"127.0.0.1:1"}`)

	b, err := readBytesWithin(t, ch, 16)
	if err == nil || !isCloseRejected(err) {
		t.Fatalf("拨号失败应 CLOSE(0x0003): %v %q", err, b)
	}

	logged, lastErr := false, false
	deadline := time.After(3 * time.Second)
	for {
		for _, entry := range a.Logs().DrainAll() {
			if strings.Contains(entry.Text, "tcp-forward") && strings.Contains(entry.Text, "拨号失败") {
				logged = true
			}
		}
		if strings.Contains(a.Status().LastError, "tcp-forward:") {
			lastErr = true
		}
		if logged && lastErr {
			return
		}
		select {
		case <-deadline:
			t.Fatalf("拨号失败未写入日志/LastError: logged=%v lastErr=%v lastError=%q",
				logged, lastErr, a.Status().LastError)
		case <-time.After(5 * time.Millisecond):
		}
	}
}

func TestRoutedChannelStaysTrackedUntilClosed(t *testing.T) {
	a := New(&Config{}, DefaultOptions())
	clientTr, agentTr := proto.PipePair()
	agentSess := proto.NewSession(agentTr, proto.RoleAcceptor,
		proto.HandlerFunc(func(ch *proto.Channel, open []byte) error {
			return a.handleOpen(context.Background(), ch, open)
		}))
	clientSess := proto.NewSession(clientTr, proto.RoleInitiator, nil)
	if _, err := clientSess.OpenChannel([]byte(`{"type":"exec"}`)); err != nil {
		t.Fatalf("OpenChannel: %v", err)
	}
	tracked := func() int {
		a.mu.Lock()
		defer a.mu.Unlock()
		return len(a.channels)
	}
	deadline := time.Now().Add(2 * time.Second)
	for tracked() != 1 {
		if time.Now().After(deadline) {
			t.Fatalf("异步通道过早释放跟踪：len(channels)=%d", tracked())
		}
		time.Sleep(5 * time.Millisecond)
	}
	clientSess.Close()
	for tracked() != 0 {
		if time.Now().After(deadline) {
			t.Fatalf("通道关闭后未释放跟踪：len(channels)=%d", tracked())
		}
		time.Sleep(5 * time.Millisecond)
	}
	agentSess.Close()
}

func TestAgentChannelCap(t *testing.T) {
	a := New(&Config{}, DefaultOptions())
	chans := make([]*proto.Channel, 0, maxAgentChannels)
	for i := 0; i < maxAgentChannels; i++ {
		ch := &proto.Channel{}
		chans = append(chans, ch)
		if !a.trackChannel(ch) {
			t.Fatalf("第 %d 个通道不应被拒绝", i+1)
		}
	}
	if a.trackChannel(&proto.Channel{}) {
		t.Fatal("超过上限的通道应被拒绝")
	}
	a.untrackChannel(chans[0])
	if !a.trackChannel(&proto.Channel{}) {
		t.Fatal("释放一个通道后应能再登记")
	}
}
