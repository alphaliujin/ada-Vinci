package proto

import (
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
}

func ParseOpenPayload(b []byte) (OpenPayload, error) {
	var o OpenPayload
	if err := json.Unmarshal(b, &o); err != nil {
		return o, err
	}
	if o.Type != ChannelTypeExec && o.Type != ChannelTypeTCPForward {
		return o, fmt.Errorf("proto: 未知通道类型 %q", o.Type)
	}
	return o, nil
}

// ForwardedJSON 返回剥离 target 后的 OPEN 体（relay → agent 转发用）。
func (o OpenPayload) ForwardedJSON() []byte {
	f := OpenPayload{Type: o.Type, DialAddr: o.DialAddr}
	b, _ := json.Marshal(f)
	return b
}
