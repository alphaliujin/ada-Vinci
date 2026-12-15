package main

import (
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"net"
	"net/http"
	"path/filepath"
	"testing"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
	"github.com/alpha/ada-vinci/internal/transport"
)

const (
	testClientToken       = "C-client-token-0123456789abcdef"
	testAdminToken        = "admin-token-0123456789abcdef"
	testMachineName       = "web-server"
	testMachineToken      = "A-machine-token-0123456789abcdef"
	testOtherMachineName  = "other-server"
	testOtherMachineToken = "A-other-token-0123456789abcdef"
	testTimeout           = 5 * time.Second
)

// testConfig 返回指向本地测试的合法配置（applyDefaults+Validate 在 startRelay 中执行）。
func testConfig() *Config {
	return &Config{
		Listen:      "127.0.0.1:0",
		AdminListen: "127.0.0.1:0",
		TLS:         TLSConfig{Mode: TLSModeOff, CacheDir: "./acme"},
		Auth: AuthConfig{
			ClientToken: testClientToken,
			AdminToken:  testAdminToken,
			Machines: map[string]string{
				testMachineName:      testMachineToken,
				testOtherMachineName: testOtherMachineToken,
			},
		},
		Access: AccessConfig{MachineVisibility: machineVisibilityAll},
		Keepalive: KeepaliveConfig{
			Interval:        Duration(30 * time.Second),
			Timeout:         Duration(60 * time.Second),
			RegisterTimeout: Duration(10 * time.Second),
		},
	}
}

type testRelay struct {
	srv      *Server
	wsURL    string
	adminURL string // Task 8 起非空
}

// startRelay 起一个明文 relay（随机端口）；mutate 可覆盖配置字段。
func startRelay(t *testing.T, mutate func(*Config)) *testRelay {
	t.Helper()
	cfg := testConfig()
	if mutate != nil {
		mutate(cfg)
	}
	if cfg.MachineAliasesFile == "" {
		cfg.MachineAliasesFile = filepath.Join(t.TempDir(), "machine-aliases.json")
	}
	cfg.applyDefaults()
	if err := cfg.Validate(); err != nil {
		t.Fatalf("测试配置非法: %v", err)
	}
	srv := NewServer(cfg, slog.New(slog.NewTextHandler(io.Discard, nil)))

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		if err := srv.ServeWS(ln); err != nil {
			t.Logf("ServeWS 退出: %v", err)
		}
	}()
	adm, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		if err := srv.ServeAdmin(adm); err != nil {
			t.Logf("ServeAdmin 退出: %v", err)
		}
	}()
	t.Cleanup(srv.Close)
	return &testRelay{srv: srv, wsURL: "ws://" + ln.Addr().String(), adminURL: "http://" + adm.Addr().String()}
}

// dialWS 以 Bearer token 连接端点并返回传输（失败即 fatal）。
func dialWS(t *testing.T, url, token string) *transport.WSTransport {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), testTimeout)
	defer cancel()
	tr, err := transport.Dial(ctx, url, transport.DialOptions{
		Header: http.Header{"Authorization": []string{"Bearer " + token}},
	})
	if err != nil {
		t.Fatalf("Dial %s: %v", url, err)
	}
	t.Cleanup(func() { tr.Close() })
	return tr
}

// dialRaw 连接端点但不注册；role 由调用方指定（注册环与拒绝路径测试用）。
func dialRaw(t *testing.T, r *testRelay, endpoint, token string, role proto.Role) *proto.Session {
	t.Helper()
	sess := proto.NewSession(dialWS(t, r.wsURL+endpoint, token), role, nil)
	t.Cleanup(func() { sess.Close() })
	return sess
}

// agentSide 假 agent 收到的桥接通道与 OPEN 载荷。
type agentSide struct {
	ch   *proto.Channel
	open []byte
}

// dialAgent 连接 /agent、注册并返回（会话，入站通道流）。
func dialAgent(t *testing.T, r *testRelay, name, token string) (*proto.Session, <-chan agentSide) {
	t.Helper()
	chans := make(chan agentSide, 8)
	sess := proto.NewSession(dialWS(t, r.wsURL+"/agent", token), proto.RoleAcceptor,
		proto.HandlerFunc(func(ch *proto.Channel, open []byte) error {
			chans <- agentSide{ch: ch, open: open}
			return nil
		}))
	t.Cleanup(func() { sess.Close() })
	ev := proto.NewRegisterEvent(roleAgent, name)
	ev.Hostname, ev.OS, ev.Arch, ev.AgentVersion = "web-01", "linux", "amd64", "0.1.0"
	sendEvent(t, sess, ev)
	if got := waitEvent(t, sess); got["type"] != "registered" {
		t.Fatalf("期望 registered，得到 %v", got)
	}
	return sess, chans
}

// dialAgentAs 连接 /agent 并以指定身份（hostname/私网 IP）注册；分组名与
// 唯一键解耦的测试用它构造同组多机。
func dialAgentAs(t *testing.T, r *testRelay, name, token, hostname, privateIP string) *proto.Session {
	t.Helper()
	sess := proto.NewSession(dialWS(t, r.wsURL+"/agent", token), proto.RoleAcceptor, nil)
	t.Cleanup(func() { sess.Close() })
	ev := proto.NewRegisterEvent(roleAgent, name)
	ev.Hostname, ev.OS, ev.Arch, ev.AgentVersion = hostname, "windows", "amd64", "V0.9.0.1"
	ev.PrivateIP = privateIP
	sendEvent(t, sess, ev)
	if got := waitEvent(t, sess); got["type"] != "registered" {
		t.Fatalf("期望 registered，得到 %v", got)
	}
	return sess
}

// dialClient 连接 /client、注册并返回会话。
func dialClient(t *testing.T, r *testRelay) *proto.Session {
	t.Helper()
	sess := proto.NewSession(dialWS(t, r.wsURL+"/client", testClientToken), proto.RoleInitiator, nil)
	t.Cleanup(func() { sess.Close() })
	sendEvent(t, sess, proto.NewRegisterEvent(roleClient, ""))
	if got := waitEvent(t, sess); got["type"] != "registered" {
		t.Fatalf("期望 registered，得到 %v", got)
	}
	return sess
}

func sendEvent(t *testing.T, sess *proto.Session, v any) {
	t.Helper()
	b, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	if err := sess.SendEvent(b); err != nil {
		t.Fatalf("SendEvent: %v", err)
	}
}

// waitEvent 等一条事件并解析为 map。
//
// 会话终止分支先做一次非阻塞取事件：读循环保证「先投递事件、后关闭 Done」，
// 若 select 在两者同时就绪时随机选中 Done，会把已入队的预期事件当作
// 「提前终止」误判——二次排空消除这一时序抖动。
func waitEvent(t *testing.T, sess *proto.Session) map[string]any {
	t.Helper()
	parse := func(b []byte) map[string]any {
		var m map[string]any
		if err := json.Unmarshal(b, &m); err != nil {
			t.Fatalf("事件非 JSON: %v", err)
		}
		return m
	}
	select {
	case b := <-sess.Events():
		return parse(b)
	case <-sess.Done():
		select {
		case b := <-sess.Events():
			return parse(b)
		default:
			t.Fatalf("会话提前终止: %v", sess.Err())
		}
	case <-time.After(testTimeout):
		t.Fatal("等待事件超时")
	}
	return nil
}
