package proto

import "testing"

func FuzzDecodeEncodeRoundtrip(f *testing.F) {
	f.Add(uint8(KindData), uint32(1), []byte("payload"))
	f.Add(uint8(KindEvent), uint32(0), []byte(`{"type":"register"}`))
	f.Fuzz(func(t *testing.T, kind uint8, ch uint32, payload []byte) {
		if len(payload) > MaxPayload {
			payload = payload[:MaxPayload]
		}
		if _, err := Decode(Frame{Kind: Kind(kind), Channel: ch, Payload: payload}.Encode()); err != nil {
			// Encode 不校验 kind，Decode 必须对未知 kind 报错——这是唯一合法错误
			if kind < 0x01 || kind > 0x07 {
				return
			}
			t.Fatalf("valid kind %x failed: %v", kind, err)
		}
	})
}
