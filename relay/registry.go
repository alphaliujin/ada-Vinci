package main

import (
	"sort"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
)

// machineEntry 一台已注册机器的在场状态。桥接直接持有条目指针（而非按名查询），
// 因此机器重连顶替后，旧连接的清理与旧通道的事件都作用于旧条目，互不干扰。
type machineEntry struct {
	name         string
	hostname     string
	identity     string // 展示标识：主机名（私网IP），私网 IP 缺失时省略括号段
	osName       string
	arch         string
	agentVersion string
	sess         *proto.Session
	connID       string // 本条目归属的连接实例；清理时校验归属
	remoteAddr   string
	connectedAt  time.Time

	lastPongAt    atomic.Int64  // UnixNano；0 = 尚未收到 PONG
	bytesToAgent  atomic.Uint64 // client → agent 方向字节
	bytesToClient atomic.Uint64 // agent → client 方向字节

	mu      sync.Mutex
	clients map[string]int // clientID → 该 client 到本机的活跃通道数
}

func newMachineEntry(name string, sess *proto.Session, connID, remoteAddr string, ev proto.RegisterEvent) *machineEntry {
	return &machineEntry{
		name:         name,
		hostname:     ev.Hostname,
		identity:     buildMachineID(ev.PrivateIP, ev.Hostname),
		osName:       ev.OS,
		arch:         ev.Arch,
		agentVersion: ev.AgentVersion,
		sess:         sess,
		connID:       connID,
		remoteAddr:   remoteAddr,
		connectedAt:  time.Now(),
		clients:      map[string]int{},
	}
}

// markPong 心跳存活回调（transport.Keepalive 的 onAlive）。
func (m *machineEntry) markPong() { m.lastPongAt.Store(time.Now().UnixNano()) }

// attach 记录某 client 新增一条桥接通道；返回是否为该机的首条（触发 attach 事件）。
func (m *machineEntry) attach(clientID string) (first bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	first = len(m.clients) == 0
	m.clients[clientID]++
	return first
}

// detach 记录某 client 关闭一条桥接通道；返回是否为该机最后一条（触发 detach 事件）。
func (m *machineEntry) detach(clientID string) (last bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if n := m.clients[clientID]; n > 1 {
		m.clients[clientID] = n - 1
	} else {
		delete(m.clients, clientID)
	}
	return len(m.clients) == 0
}

// hasChannels 是否存在桥接通道（注册回执的 attached 取值依据）。
func (m *machineEntry) hasChannels() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return len(m.clients) > 0
}

func (m *machineEntry) snapshot() MachineInfo {
	m.mu.Lock()
	clients := make([]string, 0, len(m.clients))
	channels := 0
	for id, n := range m.clients {
		clients = append(clients, id)
		channels += n
	}
	m.mu.Unlock()
	sort.Strings(clients)

	last := m.lastPongAt.Load()
	lastPong := m.connectedAt // 从未收到 PONG：以连接时刻兜底
	if last != 0 {
		lastPong = time.Unix(0, last)
	}
	now := time.Now()
	return MachineInfo{
		Name:            m.name,
		Hostname:        m.hostname,
		Identity:        m.identity,
		OS:              m.osName,
		Arch:            m.arch,
		AgentVersion:    m.agentVersion,
		RemoteAddr:      m.remoteAddr,
		ConnectedAt:     m.connectedAt,
		LastPong:        lastPong,
		ConnectedForSec: int64(now.Sub(m.connectedAt).Seconds()),
		LastPongAgoSec:  int64(now.Sub(lastPong).Seconds()),
		BytesToAgent:    m.bytesToAgent.Load(),
		BytesToClient:   m.bytesToClient.Load(),
		Channels:        channels,
		Clients:         clients,
	}
}

// clientEntry 一条已注册 client 连接的在场状态。
type clientEntry struct {
	id          string
	sess        *proto.Session
	remoteAddr  string
	connectedAt time.Time

	bytesOut atomic.Uint64 // client → agent
	bytesIn  atomic.Uint64 // agent → client
	channels atomic.Int64  // 本连接活跃通道数（并发上限与显示共用）
}

func newClientEntry(id string, sess *proto.Session, remoteAddr string) *clientEntry {
	return &clientEntry{id: id, sess: sess, remoteAddr: remoteAddr, connectedAt: time.Now()}
}

func (c *clientEntry) snapshot() ClientInfo {
	now := time.Now()
	return ClientInfo{
		ID:              c.id,
		RemoteAddr:      c.remoteAddr,
		ConnectedAt:     c.connectedAt,
		ConnectedForSec: int64(now.Sub(c.connectedAt).Seconds()),
		BytesOut:        c.bytesOut.Load(),
		BytesIn:         c.bytesIn.Load(),
		Channels:        int(c.channels.Load()),
	}
}

// MachineInfo / ClientInfo 快照出参（JSON 即管理 API 与 SSE 的载荷格式，键名冻结）。
type MachineInfo struct {
	Name            string    `json:"name"`
	Hostname        string    `json:"hostname"`
	Identity        string    `json:"identity"`
	OS              string    `json:"os"`
	Arch            string    `json:"arch"`
	AgentVersion    string    `json:"agentVersion"`
	RemoteAddr      string    `json:"remoteAddr"`
	ConnectedAt     time.Time `json:"connectedAt"`
	LastPong        time.Time `json:"lastPong"`
	ConnectedForSec int64     `json:"connectedForSec"`
	LastPongAgoSec  int64     `json:"lastPongAgoSec"`
	BytesToAgent    uint64    `json:"bytesToAgent"`
	BytesToClient   uint64    `json:"bytesToClient"`
	Channels        int       `json:"channels"`
	Clients         []string  `json:"clients"`
}

type ClientInfo struct {
	ID              string    `json:"id"`
	RemoteAddr      string    `json:"remoteAddr"`
	ConnectedAt     time.Time `json:"connectedAt"`
	ConnectedForSec int64     `json:"connectedForSec"`
	BytesOut        uint64    `json:"bytesOut"`
	BytesIn         uint64    `json:"bytesIn"`
	Channels        int       `json:"channels"`
}

// Registry 内存注册表：机器名 → 机器、连接实例 ID → client。并发安全。
type Registry struct {
	mu       sync.Mutex
	machines map[string]*machineEntry
	clients  map[string]*clientEntry
}

func NewRegistry() *Registry {
	return &Registry{
		machines: map[string]*machineEntry{},
		clients:  map[string]*clientEntry{},
	}
}

// AddMachine 注册（或替换）机器。
// 同名条目存在时按连接身份区分：同一台机器（hostname 与展示标识一致）视为
// 重连顶替，返回旧条目；不同机器则拒绝注册（conflict=true，注册表保持旧条目），
// 避免两台同名机器互相踢下线。
func (r *Registry) AddMachine(m *machineEntry) (old *machineEntry, conflict bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	old = r.machines[m.name]
	if old != nil && !sameMachine(old, m) {
		return old, true
	}
	r.machines[m.name] = m
	return old, false
}

// sameMachine 判断两条同名注册是否来自同一台机器：hostname 与展示标识
// （主机名 + 私网 IP）都一致才视为重连。hostname 缺失时无法证明是同一台，
// 宁可按冲突拒绝，也不让未知身份互相顶替。
func sameMachine(a, b *machineEntry) bool {
	return a.hostname != "" && a.hostname == b.hostname && a.identity == b.identity
}

// RemoveMachine 仅当 connID 与现存条目一致才删除（归属校验：旧连接的
// 迟到清理不得误删顶替它的新条目）；不匹配或不存在返回 nil。
func (r *Registry) RemoveMachine(name, connID string) *machineEntry {
	r.mu.Lock()
	defer r.mu.Unlock()
	m := r.machines[name]
	if m == nil || m.connID != connID {
		return nil
	}
	delete(r.machines, name)
	return m
}

func (r *Registry) Machine(name string) *machineEntry {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.machines[name]
}

// AddClient 登记客户端连接；基础标识已被占用时依次追加 -2、-3… 后缀。
// 返回最终分配的 ID，并写回 c.id。
func (r *Registry) AddClient(c *clientEntry) string {
	r.mu.Lock()
	defer r.mu.Unlock()
	base := c.id
	id := base
	for n := 2; ; n++ {
		if _, exists := r.clients[id]; !exists {
			break
		}
		id = base + "-" + strconv.Itoa(n)
	}
	c.id = id
	r.clients[id] = c
	return id
}

func (r *Registry) RemoveClient(id string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	delete(r.clients, id)
}

func (r *Registry) Client(id string) *clientEntry {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.clients[id]
}

// Snapshot 返回按名字/ID 排序的两份快照（管理 API 与 SSE 的唯一数据出口）。
func (r *Registry) Snapshot() ([]MachineInfo, []ClientInfo) {
	r.mu.Lock()
	ms := make([]*machineEntry, 0, len(r.machines))
	for _, m := range r.machines {
		ms = append(ms, m)
	}
	cs := make([]*clientEntry, 0, len(r.clients))
	for _, c := range r.clients {
		cs = append(cs, c)
	}
	r.mu.Unlock()

	machines := make([]MachineInfo, 0, len(ms))
	for _, m := range ms {
		machines = append(machines, m.snapshot())
	}
	sort.Slice(machines, func(i, j int) bool { return machines[i].Name < machines[j].Name })

	clients := make([]ClientInfo, 0, len(cs))
	for _, c := range cs {
		clients = append(clients, c.snapshot())
	}
	sort.Slice(clients, func(i, j int) bool { return clients[i].ID < clients[j].ID })
	return machines, clients
}
