package main

import (
	"context"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
	"github.com/alpha/ada-vinci/internal/transport"
)

func TestAgentRegister(t *testing.T) {
	r := startRelay(t, nil)
	dialAgent(t, r, testMachineName, testMachineToken)

	m := r.srv.reg.Machine(testMachineName)
	if m == nil {
		t.Fatal("注册表无机器")
	}
	if m.hostname != "web-01" || m.osName != "linux" || m.arch != "amd64" || m.agentVersion != "0.1.0" {
		t.Errorf("条目字段异常: %+v", m)
	}
	if m.hasChannels() {
		t.Error("刚注册不应有桥接通道")
	}
	machines, _ := r.srv.reg.Snapshot()
	if len(machines) != 1 || machines[0].Name != testMachineName {
		t.Errorf("Snapshot 异常: %+v", machines)
	}
}

// TestAgentRegisterIdentity 机器标识 = 公网IP-私网IP-主机名（私网 IP 由 agent 上报）。
func TestAgentRegisterIdentity(t *testing.T) {
	r := startRelay(t, nil)
	sess := dialRaw(t, r, "/agent", testMachineToken, proto.RoleAcceptor)
	ev := proto.NewRegisterEvent(roleAgent, testMachineName)
	ev.Hostname = "DESKTOP-8KUTV79"
	ev.PrivateIP = "192.168.31.94"
	sendEvent(t, sess, ev)
	if got := waitEvent(t, sess); got["type"] != "registered" {
		t.Fatalf("期望 registered，得到 %v", got)
	}
	machines, _ := r.srv.reg.Snapshot()
	want := "127.0.0.1-DESKTOP-8KUTV79（192.168.31.94）"
	if len(machines) != 1 || machines[0].Identity != want {
		t.Fatalf("machines = %+v, want Identity %q", machines, want)
	}
}

func TestClientRegister(t *testing.T) {
	r := startRelay(t, nil)
	dialClient(t, r)

	_, clients := r.srv.reg.Snapshot()
	if len(clients) != 1 || clients[0].ID != "client-127.0.0.1-unknown-host" {
		t.Fatalf("client 快照异常: %+v", clients)
	}
}

func TestClientRegisterIdentity(t *testing.T) {
	r := startRelay(t, nil)
	sess := dialRaw(t, r, "/client", testClientToken, proto.RoleInitiator)
	ev := proto.NewRegisterEvent(roleClient, "")
	ev.Hostname = "alpha-macbook.local"
	ev.PrivateIP = "192.168.1.23"
	sendEvent(t, sess, ev)
	if got := waitEvent(t, sess); got["type"] != "registered" {
		t.Fatalf("期望 registered，得到 %v", got)
	}
	_, clients := r.srv.reg.Snapshot()
	want := "client-127.0.0.1-alpha-macbook.local-192.168.1.23"
	if len(clients) != 1 || clients[0].ID != want {
		t.Fatalf("clients = %+v, want ID %q", clients, want)
	}
}

// TestAuthFailures 401/403 矩阵（transport.Dial 的错误文本含状态码）。
func TestAuthFailures(t *testing.T) {
	r := startRelay(t, nil)
	tests := []struct {
		name, endpoint, token, wantStatus string
	}{
		{"无 token", "/agent", "", "401"},
		{"坏 token", "/agent", "garbage-garbage-garbage", "401"},
		{"角色不符", "/agent", testClientToken, "403"},
		{"client 端点带机器 token", "/client", testMachineToken, "403"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), testTimeout)
			defer cancel()
			_, err := transport.Dial(ctx, r.wsURL+tt.endpoint, transport.DialOptions{
				Header: http.Header{"Authorization": []string{"Bearer " + tt.token}},
			})
			if err == nil {
				t.Fatal("期望拨号失败")
			}
			if !strings.Contains(err.Error(), tt.wantStatus) {
				t.Fatalf("错误 %q 不含状态码 %s", err.Error(), tt.wantStatus)
			}
		})
	}
}

func TestRegisterVersionMismatch(t *testing.T) {
	r := startRelay(t, nil)
	sess := dialRaw(t, r, "/agent", testMachineToken, proto.RoleAcceptor)
	ev := proto.NewRegisterEvent(roleAgent, testMachineName)
	ev.ProtoVersion = 99
	sendEvent(t, sess, ev)

	if got := waitEvent(t, sess); got["code"] != "VERSION_MISMATCH" {
		t.Fatalf("期望 VERSION_MISMATCH，得到 %v", got)
	}
	select {
	case <-sess.Done():
	case <-time.After(testTimeout):
		t.Fatal("版本不符后会话未断开")
	}
}

func TestRegisterMachineMismatch(t *testing.T) {
	r := startRelay(t, nil)
	sess := dialRaw(t, r, "/agent", testMachineToken, proto.RoleAcceptor)
	sendEvent(t, sess, proto.NewRegisterEvent(roleAgent, "other-node"))

	if got := waitEvent(t, sess); got["code"] != "MACHINE_MISMATCH" {
		t.Fatalf("期望 MACHINE_MISMATCH，得到 %v", got)
	}
	select {
	case <-sess.Done():
	case <-time.After(testTimeout):
		t.Fatal("机器名不符后会话未断开")
	}
	if r.srv.reg.Machine("other-node") != nil {
		t.Fatal("越权机器名进入了注册表")
	}
}

func TestRegisterRoleMismatch(t *testing.T) {
	r := startRelay(t, nil)
	sess := dialRaw(t, r, "/agent", testMachineToken, proto.RoleAcceptor)
	sendEvent(t, sess, proto.NewRegisterEvent(roleClient, "")) // agent 端点声明 client 角色

	if got := waitEvent(t, sess); got["code"] != "ROLE_MISMATCH" {
		t.Fatalf("期望 ROLE_MISMATCH，得到 %v", got)
	}
	select {
	case <-sess.Done():
	case <-time.After(testTimeout):
		t.Fatal("角色不符后会话未断开")
	}
}

func TestRegisterTimeout(t *testing.T) {
	r := startRelay(t, func(c *Config) {
		c.Keepalive.RegisterTimeout = Duration(200 * time.Millisecond)
	})
	sess := dialRaw(t, r, "/agent", testMachineToken, proto.RoleAcceptor)
	if got := waitEvent(t, sess); got["code"] != "REGISTER_TIMEOUT" {
		t.Fatalf("期望 REGISTER_TIMEOUT，得到 %v", got)
	}
	select {
	case <-sess.Done():
	case <-time.After(testTimeout):
		t.Fatal("注册超时后会话未断开")
	}
}

func TestDuplicateAgentReplaces(t *testing.T) {
	r := startRelay(t, nil)
	sessA, _ := dialAgent(t, r, testMachineName, testMachineToken)
	entryA := r.srv.reg.Machine(testMachineName) // A 的条目（顶替前唯一）
	if entryA == nil {
		t.Fatal("A 注册后注册表无条目")
	}
	sessB, _ := dialAgent(t, r, testMachineName, testMachineToken)

	select {
	case <-sessA.Done():
	case <-time.After(testTimeout):
		t.Fatal("旧会话未被顶替下线")
	}
	// 注册表须指向 B 的新条目。注意：客户端侧 sessB 与服务端条目持有的
	// *proto.Session 是连接两端各自构造的对象，无法跨端按指针比对；
	// 故以「条目实例已被整体替换」验证顶替生效。
	if m := r.srv.reg.Machine(testMachineName); m == nil || m == entryA {
		t.Fatal("注册表未指向新会话")
	}
	// 新会话（B）必须存活：被顶替的只能是旧的 A。
	select {
	case <-sessB.Done():
		t.Fatal("新会话不应被断开")
	default:
	}
}

func TestConnLimit(t *testing.T) {
	r := startRelay(t, func(c *Config) {
		c.Limits.MaxConnections = 1
	})
	dialAgent(t, r, testMachineName, testMachineToken) // 占满唯一名额

	ctx, cancel := context.WithTimeout(context.Background(), testTimeout)
	defer cancel()
	_, err := transport.Dial(ctx, r.wsURL+"/client", transport.DialOptions{
		Header: http.Header{"Authorization": []string{"Bearer " + testClientToken}},
	})
	if err == nil || !strings.Contains(err.Error(), "503") {
		t.Fatalf("超限连接应 503，err = %v", err)
	}
}
