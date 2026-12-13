package proto

import (
	"bytes"
	"encoding/json"
	"fmt"
)

// ProtoVersion 当前线上协议版本。
const ProtoVersion = 1

// ---- channel 0 控制事件（protocol.md §5/§8）----

type RegisterEvent struct {
	Type         string `json:"type"` // "register"
	ProtoVersion int    `json:"protoVersion"`
	Role         string `json:"role"` // "agent" | "client"
	MachineName  string `json:"machineName,omitempty"`
	Hostname     string `json:"hostname,omitempty"`
	OS           string `json:"os,omitempty"`
	Arch         string `json:"arch,omitempty"`
	AgentVersion string `json:"agentVersion,omitempty"`
	PrivateIP    string `json:"privateIP,omitempty"`  // agent/client 可选：本机私网 IPv4，relay 展示标识用
	ClientType   string `json:"clientType,omitempty"` // client 可选：controller | helper，仅展示用
	// client 可选：已导入的被控端 token SHA-256（64 位小写 hex，≤256 项）；
	// 缺失等价于空集，agent 角色忽略。
	MachineTokenHashes []string `json:"machineTokenHashes,omitempty"`
}

func NewRegisterEvent(role, machineName string) RegisterEvent {
	return RegisterEvent{Type: "register", ProtoVersion: ProtoVersion, Role: role, MachineName: machineName}
}

type RegisteredEvent struct {
	Type         string `json:"type"` // "registered"
	ProtoVersion int    `json:"protoVersion"`
	MachineName  string `json:"machineName,omitempty"`
	Attached     bool   `json:"attached"`
}

type AttachEvent struct {
	Type     string `json:"type"` // "attach"
	Client   string `json:"client"`
	Channels int    `json:"channels"`
}

type DetachEvent struct {
	Type   string `json:"type"` // "detach"
	Client string `json:"client"`
}

type ErrorEvent struct {
	Type      string `json:"type"` // "error"
	Code      string `json:"code"` // 如 "VERSION_MISMATCH"
	Supported []int  `json:"supported,omitempty"`
}

// ---- OPEN payload（protocol.md §6.2）----

const (
	ChannelTypeExec       = "exec"
	ChannelTypeTCPForward = "tcp-forward"
)

type OpenPayload struct {
	Type     string `json:"type"`               // exec | tcp-forward
	Target   string `json:"target,omitempty"`   // 仅 client→relay 方向；relay 必须剥离
	DialAddr string `json:"dialAddr,omitempty"` // tcp-forward：agent 拨号地址

	raw []byte // ParseOpenPayload 捕获的原始 JSON，ForwardedJSON 透传未知字段用
}

func ParseOpenPayload(b []byte) (OpenPayload, error) {
	var o OpenPayload
	if err := json.Unmarshal(b, &o); err != nil {
		return o, err
	}
	if o.Type != ChannelTypeExec && o.Type != ChannelTypeTCPForward {
		return o, fmt.Errorf("proto: 未知通道类型 %q", o.Type)
	}
	o.raw = append([]byte(nil), b...) // 防御性拷贝：调用方可能复用缓冲
	return o, nil
}

// ForwardedJSON 返回剥离 target 后的 OPEN 体（relay → agent 转发用）。
// §11 兼容原则「加字段=兼容」：基于原始 JSON 做 map round-trip，仅删 target 键，
// 未知字段（含未来版本新增的）原样透传；UseNumber 保留数字字面量不被 float64 改写。
func (o OpenPayload) ForwardedJSON() []byte {
	if len(o.raw) > 0 {
		dec := json.NewDecoder(bytes.NewReader(o.raw))
		dec.UseNumber()
		var m map[string]any
		if dec.Decode(&m) == nil && m != nil {
			delete(m, "target")
			if b, err := json.Marshal(m); err == nil {
				return b
			}
		}
	}
	// 非 ParseOpenPayload 构造（无原始字节）：按已知字段兜底重组
	m := map[string]any{"type": o.Type}
	if o.DialAddr != "" {
		m["dialAddr"] = o.DialAddr
	}
	b, _ := json.Marshal(m)
	return b
}
