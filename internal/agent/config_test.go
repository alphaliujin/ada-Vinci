package agent

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func writeCfg(t *testing.T, dir, content string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(dir, "ada-agent.json"), []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestLoadConfigFromFile(t *testing.T) {
	dir := t.TempDir()
	writeCfg(t, dir, `{"relayURL":"https://relay.example.com","token":"tok","name":"win-box"}`)
	cfg, err := LoadConfig(dir, Overrides{})
	if err != nil {
		t.Fatal(err)
	}
	if cfg.RelayURL != "https://relay.example.com" || cfg.Token != "tok" || cfg.Name != "win-box" {
		t.Fatalf("cfg=%+v", cfg)
	}
}

func TestLoadConfigOverrides(t *testing.T) {
	dir := t.TempDir()
	writeCfg(t, dir, `{"relayURL":"https://a.example.com","token":"file-tok"}`)
	cfg, err := LoadConfig(dir, Overrides{Relay: "https://b.example.com", Token: "flag-tok"})
	if err != nil {
		t.Fatal(err)
	}
	if cfg.RelayURL != "https://b.example.com" || cfg.Token != "flag-tok" {
		t.Fatalf("覆盖未生效: %+v", cfg)
	}
}

func TestLoadConfigMissingFileWithOverrides(t *testing.T) {
	dir := t.TempDir() // 无文件
	cfg, err := LoadConfig(dir, Overrides{Relay: "https://r.example.com", Token: "t"})
	if err != nil {
		t.Fatal(err)
	}
	if cfg.RelayURL != "https://r.example.com" {
		t.Fatalf("cfg=%+v", cfg)
	}
}

func TestLoadConfigMissingAll(t *testing.T) {
	dir := t.TempDir()
	_, err := LoadConfig(dir, Overrides{})
	if err == nil {
		t.Fatal("期望错误")
	}
	want := "未找到配置文件"
	if !strings.Contains(err.Error(), want) {
		t.Fatalf("错误应含 %q，得到 %v", want, err)
	}
}

func TestLoadConfigNameDefaultsHostname(t *testing.T) {
	dir := t.TempDir()
	writeCfg(t, dir, `{"relayURL":"https://r.example.com","token":"t"}`)
	cfg, err := LoadConfig(dir, Overrides{})
	if err != nil {
		t.Fatal(err)
	}
	h, _ := os.Hostname()
	if cfg.Name != h {
		t.Fatalf("Name=%q，期望主机名 %q", cfg.Name, h)
	}
}

func TestAgentURL(t *testing.T) {
	cases := [][2]string{
		{"https://r.example.com", "https://r.example.com/agent"},
		{"https://r.example.com/", "https://r.example.com/agent"},
		{"ws://127.0.0.1:8080", "ws://127.0.0.1:8080/agent"},
	}
	for _, c := range cases {
		if got := agentURL(c[0]); got != c[1] {
			t.Fatalf("agentURL(%q)=%q，期望 %q", c[0], got, c[1])
		}
	}
}
