package main

import (
	"fmt"
	"reflect"
	"sync"
	"testing"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
)

func regMachine(name, connID string) *machineEntry {
	return newMachineEntry(name, nil, connID, "10.0.0.1:5555", proto.RegisterEvent{
		Hostname: "web-01", OS: "linux", Arch: "amd64", AgentVersion: "0.1.0",
	})
}

func TestRegistryMachineAddRemoveOwnership(t *testing.T) {
	r := NewRegistry()
	m := regMachine("web-server", "conn-1")
	if old := r.AddMachine(m); old != nil {
		t.Fatalf("首次注册应无旧条目，old = %v", old)
	}
	if r.Machine("web-server") != m {
		t.Fatal("Machine 未命中")
	}

	// 旧连接的迟到清理（connID 不符）不得删除新条目
	if got := r.RemoveMachine("web-01", "conn-stale"); got != nil {
		t.Fatalf("错误 connID 的删除被接受: %v", got)
	}
	if r.Machine("web-01") == nil {
		t.Fatal("条目被误删")
	}

	if got := r.RemoveMachine("web-01", "conn-1"); got != m {
		t.Fatalf("正主删除失败: %v", got)
	}
	if r.Machine("web-01") != nil {
		t.Fatal("RemoveMachine 后仍存在")
	}
	if r.RemoveMachine("web-01", "conn-1") != nil {
		t.Fatal("重复删除应返回 nil")
	}
}

func TestRegistryDuplicateMachineReturnsOld(t *testing.T) {
	r := NewRegistry()
	m1 := regMachine("web-server", "conn-1")
	m2 := regMachine("web-server", "conn-2")
	r.AddMachine(m1)
	if old := r.AddMachine(m2); old != m1 {
		t.Fatalf("同机重登记应返回旧条目，old = %v", old)
	}
	if r.Machine("web-01") != m2 {
		t.Fatal("新条目未生效")
	}
}

func TestRegistrySameGroupMachinesCoexist(t *testing.T) {
	r := NewRegistry()
	m1 := regMachine("win", "conn-1") // hostname web-01，无私网 IP
	r.AddMachine(m1)

	// 同一分组名的另一台机器：唯一键不同，应同时在线而不是顶替。
	other := newMachineEntry("win", nil, "conn-2", "10.0.0.9:7000", proto.RegisterEvent{
		Hostname: "laptop-02", OS: "windows", Arch: "amd64", AgentVersion: "0.1.0",
		PrivateIP: "10.9.9.9",
	})
	if old := r.AddMachine(other); old != nil {
		t.Fatalf("异机同组不应顶替，old = %v", old)
	}
	if r.Machine("web-01") != m1 || r.Machine("laptop-02（10.9.9.9）") != other {
		t.Fatal("两台机器应各按唯一键在线")
	}
	if r.Machine("win") != nil {
		t.Fatal("分组名有歧义时不应解析到某一台机器")
	}

	// 分组名唯一（只剩一台）时，旧客户端继续按分组名路由。
	if got := r.RemoveMachine("web-01", "conn-1"); got != m1 {
		t.Fatalf("按唯一键删除失败: %v", got)
	}
	if r.Machine("win") != other {
		t.Fatal("分组名唯一时应回退解析到该机器")
	}
}

func TestRegistryClientLifecycle(t *testing.T) {
	r := NewRegistry()
	c := newClientEntry("client-aaaa", nil, "10.0.0.2:6666")
	r.AddClient(c)
	if r.Client("client-aaaa") != c {
		t.Fatal("Client 未命中")
	}
	r.RemoveClient("client-aaaa")
	if r.Client("client-aaaa") != nil {
		t.Fatal("RemoveClient 后仍存在")
	}
}

func TestMachineAttachDetach(t *testing.T) {
	m := regMachine("web-server", "conn-1")

	// 不同 client：首条触发 attach，最后一条触发 detach
	if !m.attach("client-aaaa") {
		t.Fatal("首条通道应触发 attach")
	}
	if m.attach("client-bbbb") {
		t.Fatal("第二条通道不应触发 attach（attach 是机器级事件）")
	}
	if m.detach("client-aaaa") {
		t.Fatal("非最后一条不应触发 detach")
	}
	if !m.detach("client-bbbb") {
		t.Fatal("最后一条应触发 detach")
	}
	if !m.attach("client-cccc") {
		t.Fatal("清空后再建应重新触发 attach")
	}

	// 同一 client 多条通道：计数递减到零才 detach
	if m.attach("client-cccc") {
		t.Fatal("同一 client 第二条通道不应触发 attach")
	}
	if m.detach("client-cccc") {
		t.Fatal("同一 client 仍有 1 条通道，不应 detach")
	}
	if !m.detach("client-cccc") {
		t.Fatal("归零应触发 detach")
	}
}

func TestMachineSnapshot(t *testing.T) {
	m := regMachine("web-server", "conn-1")
	m.markPong()
	m.bytesToAgent.Add(100)
	m.bytesToClient.Add(250)
	m.attach("client-bbbb")
	m.attach("client-aaaa")

	s := m.snapshot()
	if s.Key != "web-01" || s.Name != "web-server" || s.Hostname != "web-01" || s.OS != "linux" ||
		s.Arch != "amd64" || s.AgentVersion != "0.1.0" {
		t.Errorf("身份字段异常: %+v", s)
	}
	if s.Identity != "web-01" {
		t.Errorf("Identity = %q, want %q", s.Identity, "web-01")
	}
	if s.BytesToAgent != 100 || s.BytesToClient != 250 {
		t.Errorf("字节计数异常: %+v", s)
	}
	if s.Channels != 2 {
		t.Errorf("Channels = %d, want 2", s.Channels)
	}
	if len(s.Clients) != 2 || s.Clients[0] != "client-aaaa" || s.Clients[1] != "client-bbbb" {
		t.Errorf("Clients 应有序: %v", s.Clients)
	}
	if s.ConnectedForSec < 0 || s.LastPongAgoSec < 0 {
		t.Errorf("时长字段为负: %+v", s)
	}
}

// TestMachineSnapshotPongFallback 从未收到 PONG 时以连接时刻兜底（仪表盘不显示 1970）。
func TestMachineSnapshotPongFallback(t *testing.T) {
	m := regMachine("web-server", "conn-1")
	s := m.snapshot()
	if time.Since(s.LastPong) > time.Minute {
		t.Fatalf("LastPong 兜底异常: %v", s.LastPong)
	}
	if s.LastPongAgoSec > 60 {
		t.Fatalf("LastPongAgoSec = %d", s.LastPongAgoSec)
	}
}

func TestRegistrySnapshotSorted(t *testing.T) {
	r := NewRegistry()
	mk := func(group, host, conn string) *machineEntry {
		return newMachineEntry(group, nil, conn, "10.0.0.1:5555", proto.RegisterEvent{
			Hostname: host, OS: "linux", Arch: "amd64", AgentVersion: "0.1.0",
		})
	}
	r.AddMachine(mk("web-server", "host-web", "conn-1"))
	r.AddMachine(mk("alpha-node", "host-alpha", "conn-2"))
	r.AddClient(newClientEntry("client-zzzz", nil, "10.0.0.9:1"))
	r.AddClient(newClientEntry("client-aaaa", nil, "10.0.0.9:2"))

	machines, clients := r.Snapshot()
	if len(machines) != 2 || machines[0].Key != "host-alpha" || machines[1].Key != "host-web" {
		t.Fatalf("machines 未按唯一键排序: %+v", machines)
	}
	if len(clients) != 2 || clients[0].ID != "client-aaaa" || clients[1].ID != "client-zzzz" {
		t.Fatalf("clients 未按 ID 排序: %+v", clients)
	}
}

// TestRegistryConcurrentAttachDetach -race 浸泡：并发 attach/detach 后计数归零。
func TestRegistryConcurrentAttachDetach(t *testing.T) {
	m := regMachine("web-server", "conn-1")
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			id := fmt.Sprintf("client-%d", i%2)
			for j := 0; j < 100; j++ {
				m.attach(id)
				m.detach(id)
			}
		}(i)
	}
	wg.Wait()
	if s := m.snapshot(); s.Channels != 0 {
		t.Fatalf("计数未归零: %d", s.Channels)
	}
}

func TestAddClientAssignsUniqueIDs(t *testing.T) {
	r := NewRegistry()
	base := "client-203.0.113.5-mac-192.168.1.23"
	if got := r.AddClient(newClientEntry(base, nil, "203.0.113.5:1")); got != base {
		t.Fatalf("第一个 ID = %q, want %q", got, base)
	}
	c2 := newClientEntry(base, nil, "203.0.113.5:2")
	if got := r.AddClient(c2); got != base+"-2" {
		t.Fatalf("第二个 ID = %q, want %q", got, base+"-2")
	}
	if c2.id != base+"-2" {
		t.Fatalf("条目 ID 未写回: %q", c2.id)
	}
	r.RemoveClient(base)
	if got := r.AddClient(newClientEntry(base, nil, "203.0.113.5:3")); got != base {
		t.Fatalf("重连应恢复基础 ID，得到 %q", got)
	}
}

func TestAddClientConcurrentIDsAreUnique(t *testing.T) {
	r := NewRegistry()
	base := "client-203.0.113.5-mac"
	const n = 3
	ids := make(chan string, n)
	for i := 0; i < n; i++ {
		go func() { ids <- r.AddClient(newClientEntry(base, nil, "x")) }()
	}
	seen := map[string]bool{}
	for i := 0; i < n; i++ {
		seen[<-ids] = true
	}
	want := map[string]bool{base: true, base + "-2": true, base + "-3": true}
	if !reflect.DeepEqual(seen, want) {
		t.Fatalf("并发 ID = %v, want %v", seen, want)
	}
}
