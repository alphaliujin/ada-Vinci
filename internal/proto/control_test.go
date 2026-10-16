package proto

import (
	"encoding/json"
	"testing"
)

func TestRegisterEventJSON(t *testing.T) {
	r := NewRegisterEvent("agent", "web-server")
	r.Hostname, r.OS, r.Arch, r.AgentVersion = "web-01", "linux", "amd64", "0.1.0"
	b, err := json.Marshal(r)
	if err != nil {
		t.Fatal(err)
	}
	want := `{"type":"register","protoVersion":1,"role":"agent","machineName":"web-server","hostname":"web-01","os":"linux","arch":"amd64","agentVersion":"0.1.0"}`
	if string(b) != want {
		t.Fatalf("got  %s\nwant %s", b, want)
	}
}

func TestRegisteredEventJSON(t *testing.T) {
	b, _ := json.Marshal(RegisteredEvent{Type: "registered", ProtoVersion: 1, MachineName: "web-server"})
	if string(b) != `{"type":"registered","protoVersion":1,"machineName":"web-server","attached":false}` {
		t.Fatalf("got %s", b)
	}
}

func TestOpenPayloadStripTarget(t *testing.T) {
	o, err := ParseOpenPayload([]byte(`{"type":"tcp-forward","target":"web-server","dialAddr":"127.0.0.1:3000"}`))
	if err != nil || o.Type != "tcp-forward" || o.Target != "web-server" || o.DialAddr != "127.0.0.1:3000" {
		t.Fatalf("parse: %+v err=%v", o, err)
	}
	got := string(o.ForwardedJSON())
	if got != `{"type":"tcp-forward","dialAddr":"127.0.0.1:3000"}` {
		t.Fatalf("forwarded = %s", got)
	}
	// exec 转发后仅剩 type
	o2, _ := ParseOpenPayload([]byte(`{"type":"exec","target":"m1"}`))
	if string(o2.ForwardedJSON()) != `{"type":"exec"}` {
		t.Fatalf("exec forwarded = %s", o2.ForwardedJSON())
	}
}

func TestParseOpenPayloadRejectsUnknownType(t *testing.T) {
	if _, err := ParseOpenPayload([]byte(`{"type":"quic"}`)); err == nil {
		t.Fatal("未知通道类型应报错")
	}
}
