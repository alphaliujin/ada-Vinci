package proto

import (
	"encoding/json"
	"testing"
)

func TestRegisterEventJSON(t *testing.T) {
	r := NewRegisterEvent("agent", "web-server")
	r.Hostname, r.OS, r.Arch, r.AgentVersion = "web-01", "linux", "amd64", "0.1.0"
	r.PrivateIP = "192.168.1.23"
	b, err := json.Marshal(r)
	if err != nil {
		t.Fatal(err)
	}
	want := `{"type":"register","protoVersion":1,"role":"agent","machineName":"web-server","hostname":"web-01","os":"linux","arch":"amd64","agentVersion":"0.1.0","privateIP":"192.168.1.23"}`
	if string(b) != want {
		t.Fatalf("got  %s\nwant %s", b, want)
	}
}

func TestRegisterEventOmitsEmptyPrivateIP(t *testing.T) {
	r := NewRegisterEvent("client", "")
	b, err := json.Marshal(r)
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	if err := json.Unmarshal(b, &m); err != nil {
		t.Fatal(err)
	}
	if _, ok := m["privateIP"]; ok {
		t.Fatalf("空 privateIP 不应出现在 JSON: %s", b)
	}
}

func TestRegisterEventMachineTokenHashes(t *testing.T) {
	r := NewRegisterEvent("client", "")
	r.MachineTokenHashes = []string{"hash-a", "hash-b"}
	b, err := json.Marshal(r)
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	if err := json.Unmarshal(b, &m); err != nil {
		t.Fatal(err)
	}
	list, ok := m["machineTokenHashes"].([]any)
	if !ok || len(list) != 2 || list[0] != "hash-a" || list[1] != "hash-b" {
		t.Fatalf("machineTokenHashes 编码不符: %s", b)
	}

	empty, err := json.Marshal(NewRegisterEvent("client", ""))
	if err != nil {
		t.Fatal(err)
	}
	var em map[string]any
	if err := json.Unmarshal(empty, &em); err != nil {
		t.Fatal(err)
	}
	if _, ok := em["machineTokenHashes"]; ok {
		t.Fatalf("空列表不应出现在 JSON: %s", empty)
	}

	var decoded RegisterEvent
	if err := json.Unmarshal([]byte(`{"type":"register","protoVersion":1,"role":"client","machineTokenHashes":["x"]}`), &decoded); err != nil {
		t.Fatal(err)
	}
	if len(decoded.MachineTokenHashes) != 1 || decoded.MachineTokenHashes[0] != "x" {
		t.Fatalf("解码 machineTokenHashes 失败: %+v", decoded)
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
	// map round-trip 后 encoding/json 按键排序输出（确定性）
	if got != `{"dialAddr":"127.0.0.1:3000","type":"tcp-forward"}` {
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

// TestForwardedJSONPreservesUnknownFields §11 兼容原则「加字段=兼容」：
// 转发必须走 map round-trip——未知字段（含未来版本新增的）原样透传，仅剥离 target。
func TestForwardedJSONPreservesUnknownFields(t *testing.T) {
	o, err := ParseOpenPayload([]byte(`{"type":"exec","target":"m1","futureField":123}`))
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	if err := json.Unmarshal(o.ForwardedJSON(), &m); err != nil {
		t.Fatal(err)
	}
	if _, ok := m["target"]; ok {
		t.Fatal("target 应被剥离")
	}
	if v, ok := m["futureField"].(float64); !ok || v != 123 {
		t.Fatalf("futureField = %v, want 123", m["futureField"])
	}
	if m["type"] != "exec" {
		t.Fatalf("type = %v", m["type"])
	}
}
