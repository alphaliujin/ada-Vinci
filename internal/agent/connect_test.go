package agent

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"testing"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
	"github.com/alpha/ada-vinci/internal/transport"
)

// fakeDialer 让 Connect 跑在内存 PipePair 上。dial 同步把 relay 侧一端递到
// srvCh（缓冲 1，dial 不因测试暂未接收而阻塞）；测试主体收到后内联建服务
// 会话——无轮询、无 goroutine 内 t.Cleanup。
type fakeDialer struct {
	srvCh chan proto.Transport
	auth  string // dial 时记录的 Authorization 头（写于 dial、读于 srvCh/结果接收之后，同步安全）
	url   string // dial 时记录的拨号 URL
}

func newFakeDialer() *fakeDialer {
	return &fakeDialer{srvCh: make(chan proto.Transport, 1)}
}

func (f *fakeDialer) dial(ctx context.Context, url string, header http.Header) (proto.Transport, error) {
	f.url = url
	f.auth = header.Get("Authorization")
	tr, srv := proto.PipePair()
	f.srvCh <- srv
	return tr, nil
}

// connectResult Connect 返回三元组，经缓冲 channel 送回测试主体。
type connectResult struct {
	sess *proto.Session
	reg  proto.RegisteredEvent
	err  error
}

// startConnect 后台跑 Connect：服务端必须与 Connect 的 registered 等待并发
// 应答，故 Connect 侧并发、结果落 channel；服务会话仍由测试主体同步建立。
func startConnect(cfg *Config, d Dialer, registerTimeout time.Duration) <-chan connectResult {
	ch := make(chan connectResult, 1)
	go func() {
		sess, reg, err := Connect(context.Background(), cfg, nil, d, registerTimeout)
		ch <- connectResult{sess: sess, reg: reg, err: err}
	}()
	return ch
}

// srvSession 测试主体内同步建 relay 侧会话；t.Cleanup 也在测试主体注册。
func srvSession(t *testing.T, tr proto.Transport) *proto.Session {
	t.Helper()
	sess := proto.NewSession(tr, proto.RoleInitiator, nil)
	t.Cleanup(func() { sess.Close() })
	return sess
}

func TestConnectRegisterHandshake(t *testing.T) {
	f := newFakeDialer()
	res := startConnect(&Config{RelayURL: "https://relay.example.com", Token: "tok", Name: "win-box"}, f.dial, 2*time.Second)

	ss := srvSession(t, <-f.srvCh)
	if f.url != "https://relay.example.com/agent" {
		t.Fatalf("拨号 URL 应指向 /agent 端点，得到 %q", f.url)
	}

	// relay 侧读 register 并校验字段
	var ev map[string]any
	b, err := readEvent(ss)
	if err != nil {
		t.Fatalf("relay 侧读 register: %v", err)
	}
	if err := json.Unmarshal(b, &ev); err != nil {
		t.Fatalf("register 事件非合法 JSON: %v", err)
	}
	if ev["role"] != "agent" || ev["machineName"] != "win-box" {
		t.Errorf("register 事件字段错误: %v", ev)
	}
	sendJSON(ss, proto.RegisteredEvent{Type: "registered", ProtoVersion: proto.ProtoVersion, Attached: true})

	r := <-res
	if r.err != nil {
		t.Fatal(r.err)
	}
	defer r.sess.Close()
	if got := f.auth; got != "Bearer tok" {
		t.Fatalf("Authorization=%q", got)
	}
	if !r.reg.Attached {
		t.Fatalf("registered.Attached 应为 true: %+v", r.reg)
	}
}

func TestConnectVersionMismatchFatal(t *testing.T) {
	f := newFakeDialer()
	res := startConnect(&Config{RelayURL: "https://relay.example.com", Token: "t", Name: "n"}, f.dial, 2*time.Second)

	ss := srvSession(t, <-f.srvCh)
	if _, err := readEvent(ss); err != nil {
		t.Fatalf("relay 侧读 register: %v", err)
	}
	sendJSON(ss, proto.ErrorEvent{Type: "error", Code: "VERSION_MISMATCH"})

	r := <-res
	if !errors.Is(r.err, ErrVersionMismatch) {
		t.Fatalf("期望 ErrVersionMismatch，得到 %v", r.err)
	}
	if !IsFatal(r.err) {
		t.Fatal("VERSION_MISMATCH 应为致命")
	}
}

func TestConnectMachineMismatchFatal(t *testing.T) {
	f := newFakeDialer()
	res := startConnect(&Config{RelayURL: "https://relay.example.com", Token: "t", Name: "n"}, f.dial, 2*time.Second)

	ss := srvSession(t, <-f.srvCh)
	if _, err := readEvent(ss); err != nil {
		t.Fatalf("relay 侧读 register: %v", err)
	}
	sendJSON(ss, proto.ErrorEvent{Type: "error", Code: "MACHINE_MISMATCH"})

	r := <-res
	if !errors.Is(r.err, ErrMachineMismatch) {
		t.Fatalf("期望 ErrMachineMismatch，得到 %v", r.err)
	}
	if !IsFatal(r.err) {
		t.Fatal("MACHINE_MISMATCH 应为致命：token 绑定机器名，重试不可能成功")
	}
}

func TestConnectMachineNameConflictRetryable(t *testing.T) {
	f := newFakeDialer()
	res := startConnect(&Config{RelayURL: "https://relay.example.com", Token: "t", Name: "n"}, f.dial, 2*time.Second)

	ss := srvSession(t, <-f.srvCh)
	if _, err := readEvent(ss); err != nil {
		t.Fatalf("relay 侧读 register: %v", err)
	}
	sendJSON(ss, proto.ErrorEvent{Type: "error", Code: "MACHINE_NAME_CONFLICT"})

	r := <-res
	if !errors.Is(r.err, ErrMachineConflict) {
		t.Fatalf("期望 ErrMachineConflict，得到 %v", r.err)
	}
	if IsFatal(r.err) {
		t.Fatal("MACHINE_NAME_CONFLICT 应可重试：对端下线或改名后可恢复")
	}
}

func TestConnectHandshake401Fatal(t *testing.T) {
	d := func(ctx context.Context, url string, header http.Header) (proto.Transport, error) {
		return nil, &transport.HandshakeError{Status: 401}
	}
	_, _, err := Connect(context.Background(), &Config{RelayURL: "https://r.example.com", Token: "t", Name: "n"}, nil, d, time.Second)
	var fe *FatalError
	if !errors.As(err, &fe) || !IsFatal(err) {
		t.Fatalf("期望 FatalError，得到 %v", err)
	}
	var he *transport.HandshakeError
	if !errors.As(err, &he) || he.Status != 401 {
		t.Fatalf("应保留 401 信息: %v", err)
	}
}

func TestConnectRegisterTimeoutRetryable(t *testing.T) {
	f := newFakeDialer()
	res := startConnect(&Config{RelayURL: "https://relay.example.com", Token: "t", Name: "n"}, f.dial, 100*time.Millisecond)

	ss := srvSession(t, <-f.srvCh)
	_, _ = readEvent(ss) // 收 register 但永不回 registered

	r := <-res
	if r.err == nil {
		t.Fatal("期望超时错误")
	}
	if IsFatal(r.err) {
		t.Fatal("注册超时应可重试")
	}
}

// readEvent/sendJSON 为本文件小助手。
func readEvent(sess *proto.Session) ([]byte, error) {
	select {
	case b := <-sess.Events():
		return b, nil
	case <-sess.Done():
		return nil, errors.New("session closed")
	case <-time.After(2 * time.Second):
		return nil, errors.New("timeout")
	}
}

func sendJSON(sess *proto.Session, v any) {
	b, _ := json.Marshal(v)
	_ = sess.SendEvent(b)
}
