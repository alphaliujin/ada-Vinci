package main

import (
	"context"
	"net/http"
	"os"
	"path/filepath"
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
	want := "DESKTOP-8KUTV79（192.168.31.94）"
	if len(machines) != 1 || machines[0].Identity != want {
		t.Fatalf("machines = %+v, want Identity %q", machines, want)
	}
}

func TestClientRegister(t *testing.T) {
	r := startRelay(t, nil)
	dialClient(t, r)

	_, clients := r.srv.reg.Snapshot()
	if len(clients) != 1 || clients[0].ID != "unknown-host" {
		t.Fatalf("client 快照异常: %+v", clients)
	}
}

func TestClientRegisterIdentity(t *testing.T) {
	r := startRelay(t, nil)
	sess := dialRaw(t, r, "/client", testClientToken, proto.RoleInitiator)
	ev := proto.NewRegisterEvent(roleClient, "")
	ev.Hostname = "alpha-macbook.local"
	ev.PrivateIP = "192.168.1.23"
	ev.ClientType = "helper"
	sendEvent(t, sess, ev)
	if got := waitEvent(t, sess); got["type"] != "registered" {
		t.Fatalf("期望 registered，得到 %v", got)
	}
	_, clients := r.srv.reg.Snapshot()
	want := "alpha-macbook.local（192.168.1.23）"
	if len(clients) != 1 || clients[0].ID != want {
		t.Fatalf("clients = %+v, want ID %q", clients, want)
	}
	if clients[0].ClientType != "helper" {
		t.Fatalf("ClientType = %q, want helper", clients[0].ClientType)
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

func TestAgentRegisterIdentityConflictRejected(t *testing.T) {
	r := startRelay(t, nil)
	victim := dialAgentAs(t, r, testMachineName, testMachineToken, "laptop-02", "10.9.9.9")
	key := "laptop-02（10.9.9.9）"
	before := r.srv.reg.MachineByKey(key)
	if before == nil {
		t.Fatal("受害者机器未注册")
	}

	attacker := dialRaw(t, r, "/agent", testOtherMachineToken, proto.RoleAcceptor)
	ev := proto.NewRegisterEvent(roleAgent, testOtherMachineName)
	ev.Hostname = "laptop-02"
	ev.PrivateIP = "10.9.9.9"
	sendEvent(t, attacker, ev)
	if got := waitEvent(t, attacker); got["type"] != "error" || got["code"] != "MACHINE_CONFLICT" {
		t.Fatalf("身份冲突应回 MACHINE_CONFLICT error，得到 %v", got)
	}
	select {
	case <-attacker.Done():
	case <-time.After(testTimeout):
		t.Fatal("身份冲突的新连接应被关闭")
	}
	select {
	case <-victim.Done():
		t.Fatal("原机器不应被不同 token 踢下线")
	default:
	}
	if after := r.srv.reg.MachineByKey(key); after != before {
		t.Fatal("注册表不应被冲突连接替换")
	}
}

// TestSameGroupAgentsCoexist 分组名相同、主机身份不同的两台 agent 必须同时
// 在线：唯一键由 hostname + 私网 IP 组成，与分组名无关。
func TestSameGroupAgentsCoexist(t *testing.T) {
	r := startRelay(t, nil)
	sessA, _ := dialAgent(t, r, testMachineName, testMachineToken) // hostname web-01
	sessB := dialAgentAs(t, r, testMachineName, testMachineToken, "laptop-02", "10.9.9.9")

	select {
	case <-sessA.Done():
		t.Fatal("先注册的机器不应被同组新机器踢下线")
	case <-sessB.Done():
		t.Fatal("同组新机器应注册成功并保持在线")
	default:
	}
	machines, _ := r.srv.reg.Snapshot()
	if len(machines) != 2 {
		t.Fatalf("同组两台机器应同时在线，得到 %+v", machines)
	}
	if r.srv.reg.Machine("laptop-02（10.9.9.9）") == nil {
		t.Fatal("新机器应按身份唯一键可路由")
	}
	if r.srv.reg.Machine(testMachineName) != nil {
		t.Fatal("分组名有歧义时不应解析到某一台机器")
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

// TestDynamicMachineRegistered 动态机器 token 不绑定机器名：注册时以 register
// 事件中的机器名生效，注册表与 registered 回执均使用该名。
func TestDynamicMachineRegistered(t *testing.T) {
	path := filepath.Join(t.TempDir(), "machine-tokens.json")
	r := startRelay(t, func(c *Config) { c.Auth.MachineTokensFile = path })
	store, err := r.srv.machineTokenStore()
	if err != nil {
		t.Fatal(err)
	}
	token, _, err := store.create("测试机")
	if err != nil {
		t.Fatal(err)
	}
	sess := dialRaw(t, r, "/agent", token, proto.RoleAcceptor)
	sendEvent(t, sess, proto.NewRegisterEvent(roleAgent, "办公室主机"))
	got := waitEvent(t, sess)
	if got["type"] != "registered" || got["machineName"] != "办公室主机" {
		t.Fatalf("registered = %v", got)
	}
	if r.srv.reg.Machine("办公室主机") == nil {
		t.Fatal("注册表缺少动态机器名")
	}
}

// TestDynamicMachineTokenInAppTokenMode app_token 模式下 A- 动态 token 同样可用：
// 控制端走 app token 存储，被控端走独立的机器 token 存储。
func TestDynamicMachineTokenInAppTokenMode(t *testing.T) {
	dir := t.TempDir()
	r := startRelay(t, func(c *Config) {
		c.Auth.Mode = AuthModeAppToken
		c.Auth.AppTokensFile = filepath.Join(dir, "app-tokens.json")
		c.Auth.MachineTokensFile = filepath.Join(dir, "machine-tokens.json")
		c.Auth.Machines = nil
	})
	store, err := r.srv.machineTokenStore()
	if err != nil {
		t.Fatal(err)
	}
	token, _, err := store.create("模式测试")
	if err != nil {
		t.Fatal(err)
	}
	sess := dialRaw(t, r, "/agent", token, proto.RoleAcceptor)
	sendEvent(t, sess, proto.NewRegisterEvent(roleAgent, "app-token-模式机"))
	if got := waitEvent(t, sess); got["type"] != "registered" {
		t.Fatalf("registered = %v", got)
	}
}

// TestDynamicMachineCleanupUsesNormalizedName 注册名规范化后写入注册表，
// 断开时须按规范化名清理（而非原始带空白名）。
func TestDynamicMachineCleanupUsesNormalizedName(t *testing.T) {
	path := filepath.Join(t.TempDir(), "machine-tokens.json")
	r := startRelay(t, func(c *Config) { c.Auth.MachineTokensFile = path })
	store, err := r.srv.machineTokenStore()
	if err != nil {
		t.Fatal(err)
	}
	token, _, err := store.create("t")
	if err != nil {
		t.Fatal(err)
	}
	sess := dialRaw(t, r, "/agent", token, proto.RoleAcceptor)
	sendEvent(t, sess, proto.NewRegisterEvent(roleAgent, "  办公室  "))
	got := waitEvent(t, sess)
	if got["type"] != "registered" || got["machineName"] != "办公室" {
		t.Fatalf("registered = %v", got)
	}
	sess.Close()
	deadline := time.Now().Add(testTimeout)
	for r.srv.reg.Machine("办公室") != nil {
		if time.Now().After(deadline) {
			t.Fatal("规范化机器名未从注册表清理")
		}
		time.Sleep(10 * time.Millisecond)
	}
	if r.srv.reg.Machine("  办公室  ") != nil {
		t.Fatal("带空白机器名不应存在于注册表")
	}
}

// TestDynamicMachineNameValidation 动态 token 注册必须携带合法机器名。
func TestDynamicMachineNameValidation(t *testing.T) {
	path := filepath.Join(t.TempDir(), "machine-tokens.json")
	r := startRelay(t, func(c *Config) { c.Auth.MachineTokensFile = path })
	store, _ := r.srv.machineTokenStore()
	token, _, _ := store.create("t")
	for _, name := range []string{"", "bad\nname", strings.Repeat("x", 129)} {
		sess := dialRaw(t, r, "/agent", token, proto.RoleAcceptor)
		sendEvent(t, sess, proto.NewRegisterEvent(roleAgent, name))
		if got := waitEvent(t, sess); got["code"] != "INVALID_MACHINE_NAME" {
			t.Fatalf("name %q: got %v", name, got)
		}
	}
}

// TestDynamicTokenRoleMismatch 机器 token 用于控制端端点应 403。
func TestDynamicTokenRoleMismatch(t *testing.T) {
	path := filepath.Join(t.TempDir(), "machine-tokens.json")
	r := startRelay(t, func(c *Config) { c.Auth.MachineTokensFile = path })
	store, _ := r.srv.machineTokenStore()
	token, _, _ := store.create("t")
	ctx, cancel := context.WithTimeout(context.Background(), testTimeout)
	defer cancel()
	_, err := transport.Dial(ctx, r.wsURL+"/client", transport.DialOptions{
		Header: http.Header{"Authorization": []string{"Bearer " + token}},
	})
	if err == nil || !strings.Contains(err.Error(), "403") {
		t.Fatalf("A- token 用于控制端应 403，得到 %v", err)
	}
}

// TestCorruptMachineTokenStore 动态存储损坏时拒绝 A- token；静态机器不受影响。
func TestCorruptMachineTokenStore(t *testing.T) {
	path := filepath.Join(t.TempDir(), "machine-tokens.json")
	if err := os.WriteFile(path, []byte("{bad"), 0o600); err != nil {
		t.Fatal(err)
	}
	r := startRelay(t, func(c *Config) { c.Auth.MachineTokensFile = path })
	dialAgent(t, r, testMachineName, testMachineToken) // 静态机器不受影响
	dialClient(t, r)                                   // 客户端路径同样不受损坏的机器存储影响
	ctx, cancel := context.WithTimeout(context.Background(), testTimeout)
	defer cancel()
	_, err := transport.Dial(ctx, r.wsURL+"/agent", transport.DialOptions{
		Header: http.Header{"Authorization": []string{"Bearer A-deadbeef"}},
	})
	if err == nil || !strings.Contains(err.Error(), "401") {
		t.Fatalf("store 损坏时 A- token 应 401，得到 %v", err)
	}
}

// TestUnprefixedWSTokenRejected 无前缀 token 不再被任何端点接受。
func TestUnprefixedWSTokenRejected(t *testing.T) {
	r := startRelay(t, nil)
	for _, endpoint := range []string{"/agent", "/client"} {
		ctx, cancel := context.WithTimeout(context.Background(), testTimeout)
		_, err := transport.Dial(ctx, r.wsURL+endpoint, transport.DialOptions{
			Header: http.Header{"Authorization": []string{"Bearer client-token-0123456789abcdef"}},
		})
		cancel()
		if err == nil || !strings.Contains(err.Error(), "401") {
			t.Fatalf("%s 无前缀 token 应 401，得到 %v", endpoint, err)
		}
	}
}

// TestUnprefixedAppTokenRejectedInAppTokenMode app_token 模式下，即便存储文件里
// 存在与旧无前缀 token 摘要一致的记录，缺少 C- 前缀也不得通过。
func TestUnprefixedAppTokenRejectedInAppTokenMode(t *testing.T) {
	dir := t.TempDir()
	legacy := "client-token-0123456789abcdef"
	appPath := filepath.Join(dir, "app-tokens.json")
	payload := `{"version":1,"tokens":[{"id":"legacy","hash":"` + hashToken(legacy) + `"}]}`
	if err := os.WriteFile(appPath, []byte(payload), 0o600); err != nil {
		t.Fatal(err)
	}
	r := startRelay(t, func(c *Config) {
		c.Auth.Mode = AuthModeAppToken
		c.Auth.AppTokensFile = appPath
		c.Auth.MachineTokensFile = filepath.Join(dir, "machine-tokens.json")
	})
	ctx, cancel := context.WithTimeout(context.Background(), testTimeout)
	defer cancel()
	_, err := transport.Dial(ctx, r.wsURL+"/client", transport.DialOptions{
		Header: http.Header{"Authorization": []string{"Bearer " + legacy}},
	})
	if err == nil || !strings.Contains(err.Error(), "401") {
		t.Fatalf("app_token 模式旧无前缀 token 应 401，得到 %v", err)
	}
}
