package main

import (
	"sort"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
)

// machineEntry 一台已注册机器的在场状态。桥接直接持有条目指针（而非按键查询），
// 因此机器重连顶替后，旧连接的清理与旧通道的事件都作用于旧条目，互不干扰。
type machineEntry struct {
	key          string // 注册表唯一键：主机名（私网IP）；name 仅作分组
	name         string // 分组名（agent 配置/静态 token 绑定），不要求唯一
	hostname     string
	identity     string // 展示标识：主机名（私网IP），私网 IP 缺失时省略括号段
	osName       string
	arch         string
	agentVersion string
	sess         *proto.Session
	connID       string // 本条目归属的连接实例；清理时校验归属
	tokenHash    string // 注册所用 token 的 SHA-256；删除动态 token 时关闭连接
	remoteAddr   string
	connectedAt  time.Time

	channels atomic.Int64 // 本机当前桥接通道总数（跨所有 client，限额用）

	lastPongAt    atomic.Int64  // UnixNano；0 = 尚未收到 PONG
	bytesToAgent  atomic.Uint64 // client → agent 方向字节
	bytesToClient atomic.Uint64 // agent → client 方向字节

	mu      sync.Mutex
	clients map[string]int // clientID → 该 client 到本机的活跃通道数
}

// machineKey 由机器自身的主机名与私网 IP 组成：这是路由与去重的唯一标识，
// 与分组名（name）无关，因此同名分组的多个 agent 可以同时在线。
func machineKey(ev proto.RegisterEvent) string {
	return buildMachineID(ev.PrivateIP, ev.Hostname)
}

func newMachineEntry(name string, sess *proto.Session, connID, remoteAddr string, ev proto.RegisterEvent) *machineEntry {
	identity := machineKey(ev)
	return &machineEntry{
		key:          identity,
		name:         name,
		hostname:     ev.Hostname,
		identity:     identity,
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
		Key:             m.key,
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
	clientType  string // 展示类型：controller | helper（可选，仅仪表盘展示）
	sess        *proto.Session
	tokenHash   string // 握手所用 token 的 SHA-256；删除动态 token 时关闭连接
	remoteAddr  string
	connectedAt time.Time
	// machineTokens 已导入的被控端 token 哈希集合；scoped 模式下 OPEN 必须命中。
	machineTokens map[string]struct{}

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
		ClientType:      c.clientType,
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
	Key             string    `json:"key"`
	Name            string    `json:"name"`
	Alias           string    `json:"alias,omitempty"`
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
	ClientType      string    `json:"clientType"` // controller | helper；旧客户端为空
	RemoteAddr      string    `json:"remoteAddr"`
	ConnectedAt     time.Time `json:"connectedAt"`
	ConnectedForSec int64     `json:"connectedForSec"`
	BytesOut        uint64    `json:"bytesOut"`
	BytesIn         uint64    `json:"bytesIn"`
	Channels        int       `json:"channels"`
}

// Registry 内存注册表：机器唯一键（主机名（私网IP））→ 机器、连接实例 ID → client。
// 并发安全。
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

// AddMachine 按机器唯一键注册（或替换）机器，返回被替换的旧条目。
// 同键表示同一台机器重连，顶替旧连接；分组名相同的不同机器互不影响。
func (r *Registry) AddMachine(m *machineEntry) (old *machineEntry) {
	r.mu.Lock()
	defer r.mu.Unlock()
	old = r.machines[m.key]
	r.machines[m.key] = m
	return old
}

// AddMachineIfAllowed 按唯一键注册机器；若该键已被不同 tokenHash 的连接占用，
// 拒绝新连接（conflict=true）并保留旧条目，避免别的机器 token 冒用身份踢人。
func (r *Registry) AddMachineIfAllowed(m *machineEntry) (old *machineEntry, conflict bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if existing := r.machines[m.key]; existing != nil &&
		existing.tokenHash != m.tokenHash {
		return existing, true
	}
	old = r.machines[m.key]
	r.machines[m.key] = m
	return old, false
}

// MachineByKey 按唯一键精确查找在线机器（不做分组名回退），返回其 tokenHash。
func (r *Registry) MachineByKey(key string) *machineEntry {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.machines[key]
}

// RemoveMachine 仅当 connID 与现存条目一致才删除（归属校验：旧连接的
// 迟到清理不得误删顶替它的新条目）；不匹配或不存在返回 nil。
func (r *Registry) RemoveMachine(key, connID string) *machineEntry {
	r.mu.Lock()
	defer r.mu.Unlock()
	m := r.machines[key]
	if m == nil || m.connID != connID {
		return nil
	}
	delete(r.machines, key)
	return m
}

// Machine 按唯一键查机器；未命中时回退到分组名，仅当该分组下恰好一台
// 在线机器时返回（兼容把分组名当路由名的旧客户端）。分组名有歧义时返回 nil。
func (r *Registry) Machine(key string) *machineEntry {
	r.mu.Lock()
	defer r.mu.Unlock()
	if m := r.machines[key]; m != nil {
		return m
	}
	var match *machineEntry
	for _, m := range r.machines {
		if m.name != key {
			continue
		}
		if match != nil {
			return nil
		}
		match = m
	}
	return match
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

// SessionsByTokenHash 返回由指定 token 建立的机器/控制端会话。
// 调用方在锁外关闭这些会话，避免会话清理路径（RemoveMachine/RemoveClient）
// 与注册表锁相互等待。
func (r *Registry) SessionsByTokenHash(tokenHash string) []*proto.Session {
	if tokenHash == "" {
		return nil
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	var out []*proto.Session
	for _, m := range r.machines {
		if m.tokenHash == tokenHash {
			out = append(out, m.sess)
		}
	}
	for _, c := range r.clients {
		if c.tokenHash == tokenHash {
			out = append(out, c.sess)
		}
	}
	return out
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
	sort.Slice(machines, func(i, j int) bool { return machines[i].Key < machines[j].Key })

	clients := make([]ClientInfo, 0, len(cs))
	for _, c := range cs {
		clients = append(clients, c.snapshot())
	}
	sort.Slice(clients, func(i, j int) bool { return clients[i].ID < clients[j].ID })
	return machines, clients
}

// VisibleMachines 只返回注册 token 哈希在 allowed 中的机器；allowed 为空返回空清单。
func (r *Registry) VisibleMachines(allowed map[string]struct{}) []MachineInfo {
	r.mu.Lock()
	ms := make([]*machineEntry, 0, len(r.machines))
	for _, m := range r.machines {
		if _, ok := allowed[m.tokenHash]; ok {
			ms = append(ms, m)
		}
	}
	r.mu.Unlock()

	machines := make([]MachineInfo, 0, len(ms))
	for _, m := range ms {
		machines = append(machines, m.snapshot())
	}
	sort.Slice(machines, func(i, j int) bool { return machines[i].Key < machines[j].Key })
	return machines
}
