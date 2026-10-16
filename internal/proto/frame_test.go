package proto

import (
	"bytes"
	"encoding/binary"
	"errors"
	"testing"
)

func TestFrameRoundtrip(t *testing.T) {
	cases := []Frame{
		{Kind: KindOpen, Channel: 1, Payload: []byte(`{"type":"exec"}`)},
		{Kind: KindData, Channel: 0x7fffffff, Payload: []byte("hello")},
		{Kind: KindData, Channel: 42, Payload: bytes.Repeat([]byte{0xAB}, MaxPayload)}, // 满载荷
		{Kind: KindClose, Channel: 7, Payload: []byte{0x00, 0x03}},
		{Kind: KindPing, Channel: 0, Payload: []byte("12345678")},
		{Kind: KindPong, Channel: 0, Payload: nil},
		{Kind: KindWindow, Channel: 9, Payload: []byte{0x00, 0x01, 0x00, 0x00}},
		{Kind: KindEvent, Channel: 0, Payload: []byte(`{"type":"register"}`)},
	}
	for _, f := range cases {
		got, err := Decode(f.Encode())
		if err != nil {
			t.Fatalf("Decode(%v): %v", f.Kind, err)
		}
		if got.Kind != f.Kind || got.Flags != 0 || got.Channel != f.Channel || !bytes.Equal(got.Payload, f.Payload) {
			t.Fatalf("roundtrip mismatch: %+v != %+v", got, f)
		}
	}
}

func TestEncodeHeaderLayout(t *testing.T) {
	b := Frame{Kind: KindData, Channel: 0x01020304, Payload: []byte("xy")}.Encode()
	if len(b) != HeaderSize+2 {
		t.Fatalf("frame len = %d, want %d", len(b), HeaderSize+2)
	}
	if b[0] != byte(KindData) || b[1] != 0 {
		t.Fatalf("kind/flags = %x/%x", b[0], b[1])
	}
	if got := binary.BigEndian.Uint32(b[2:6]); got != 0x01020304 {
		t.Fatalf("channel = %x", got)
	}
}

func TestDecodeErrors(t *testing.T) {
	if _, err := Decode(nil); !errors.Is(err, ErrShortFrame) {
		t.Fatalf("nil: err=%v", err)
	}
	if _, err := Decode([]byte{1, 2, 3, 4, 5}); !errors.Is(err, ErrShortFrame) {
		t.Fatalf("short: err=%v", err)
	}
	if _, err := Decode([]byte{0x99, 0, 0, 0, 0, 0}); !errors.Is(err, ErrUnknownKind) {
		t.Fatalf("kind: err=%v", err)
	}
	// 契约钉子：kind 合法域为 [0x01,0x07]，最近越界值确定性拒绝（Swift 移植对齐用）
	for _, k := range []byte{0x00, 0x08} {
		if _, err := Decode([]byte{k, 0, 0, 0, 0, 0}); !errors.Is(err, ErrUnknownKind) {
			t.Fatalf("kind 0x%02x: err=%v, want ErrUnknownKind", k, err)
		}
	}
	big := Frame{Kind: KindData, Channel: 1, Payload: make([]byte, MaxPayload+1)}.Encode()
	if _, err := Decode(big); !errors.Is(err, ErrTooLarge) {
		t.Fatalf("large: err=%v", err)
	}
}
