// Package proto 实现 ada Vinci 线上协议 v1（见仓库根 protocol.md）：
// 帧编解码与多路复用通道。零第三方依赖。
package proto

import (
	"encoding/binary"
	"errors"
	"fmt"
)

var (
	ErrShortFrame  = errors.New("proto: 帧短于 6 字节头")
	ErrTooLarge    = errors.New("proto: payload 超过 32 KiB")
	ErrUnknownKind = errors.New("proto: 未知帧类型")
)

// 帧头固定 6 字节：kind | flags | channelID(大端)。
const HeaderSize = 6

// 单帧 payload 上限 32 KiB；更大的流由发送方分帧。
const MaxPayload = 32 << 10

// Kind 帧类型。
type Kind uint8

const (
	KindOpen   Kind = 0x01 // 建立通道，payload 为 JSON 描述
	KindData   Kind = 0x02 // 通道数据
	KindClose  Kind = 0x03 // 半关闭，payload 为 2 字节原因码
	KindPing   Kind = 0x04 // 心跳请求（仅 channel 0）
	KindPong   Kind = 0x05 // 心跳应答（仅 channel 0）
	KindWindow Kind = 0x06 // 归还流控信用
	KindEvent  Kind = 0x07 // 控制事件（仅 channel 0）
)

// CLOSE 原因码（protocol.md §9）。
const (
	CloseNormal         uint16 = 0x0000 // 正常 EOF
	CloseUnknownMachine uint16 = 0x0001 // 目标未注册或离线
	CloseUnauthorized   uint16 = 0x0002 // token 无效或越权
	CloseRejected       uint16 = 0x0003 // 通道被拒
	CloseOverloaded     uint16 = 0x0004 // 中继过载
	CloseProtocol       uint16 = 0x0005 // 协议错误
	CloseOutputLimit    uint16 = 0x0006 // exec 输出超 16 MiB 截断标记（§9）
)

// Frame 一帧。Flags 保留位：本包编码恒置 0。
type Frame struct {
	Kind    Kind
	Flags   uint8
	Channel uint32 // 0 = 控制通道
	Payload []byte
}

// Encode 编码为线上字节（header + payload，大端）。
func (f Frame) Encode() []byte {
	buf := make([]byte, HeaderSize+len(f.Payload))
	buf[0] = byte(f.Kind)
	buf[1] = 0 // 保留位必须置 0
	binary.BigEndian.PutUint32(buf[2:6], f.Channel)
	copy(buf[HeaderSize:], f.Payload)
	return buf
}

// Decode 解码一帧。payload 直接引用 b 的底层数组，调用方不得复用 b。
func Decode(b []byte) (Frame, error) {
	if len(b) < HeaderSize {
		return Frame{}, ErrShortFrame
	}
	k := Kind(b[0])
	if k < KindOpen || k > KindEvent {
		return Frame{}, fmt.Errorf("%w: 0x%02x", ErrUnknownKind, k)
	}
	if len(b)-HeaderSize > MaxPayload {
		return Frame{}, ErrTooLarge
	}
	return Frame{
		Kind:    k,
		Flags:   b[1], // 忽略语义，仅透传
		Channel: binary.BigEndian.Uint32(b[2:6]),
		Payload: b[HeaderSize:],
	}, nil
}
