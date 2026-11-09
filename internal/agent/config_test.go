package agent

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func writeCfgNamed(t *testing.T, dir, name, content string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func writeCfg(t *testing.T, dir, content string) {
	t.Helper()
	writeCfgNamed(t, dir, "agent-win.json", content)
}

func TestLoadConfigUsesExeName(t *testing.T) {
	dir := t.TempDir()
	writeCfgNamed(t, dir, "agent-win.json", `{"relayURL":"https://r","token":"t"}`)
	cfg, err := LoadConfig(dir, "agent-win.exe", Overrides{})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasSuffix(cfg.SourcePath, "agent-win.json") {
		t.Fatalf("SourcePath=%q", cfg.SourcePath)
	}
}

func TestLoadConfigFallsBackToLegacyName(t *testing.T) {
	dir := t.TempDir()
	writeCfgNamed(t, dir, "ada-agent.json", `{"relayURL":"https://r","token":"t"}`)
	cfg, err := LoadConfig(dir, "agent-win.exe", Overrides{})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasSuffix(cfg.SourcePath, "ada-agent.json") {
		t.Fatalf("SourcePath=%q", cfg.SourcePath)
	}
}

func TestLoadConfigPrefersExeNameOverLegacy(t *testing.T) {
	dir := t.TempDir()
	writeCfgNamed(t, dir, "agent-win.json", `{"relayURL":"https://new","token":"new"}`)
	writeCfgNamed(t, dir, "ada-agent.json", `{"relayURL":"https://old","token":"old"}`)
	cfg, err := LoadConfig(dir, "agent-win.exe", Overrides{})
	if err != nil {
		t.Fatal(err)
	}
	if cfg.RelayURL != "https://new" {
		t.Fatalf("应优先新配置，得到 %q", cfg.RelayURL)
	}
}

func TestLoadConfigFromFile(t *testing.T) {
	dir := t.TempDir()
	writeCfg(t, dir, `{"relayURL":"https://relay.example.com","token":"tok","name":"win-box"}`)
	cfg, err := LoadConfig(dir, "agent-win", Overrides{})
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
	cfg, err := LoadConfig(dir, "agent-win", Overrides{Relay: "https://b.example.com", Token: "flag-tok"})
	if err != nil {
		t.Fatal(err)
	}
	if cfg.RelayURL != "https://b.example.com" || cfg.Token != "flag-tok" {
		t.Fatalf("覆盖未生效: %+v", cfg)
	}
}

func TestLoadConfigMissingFileWithOverrides(t *testing.T) {
	dir := t.TempDir() // 无文件
	cfg, err := LoadConfig(dir, "agent-win", Overrides{Relay: "https://r.example.com", Token: "t"})
	if err != nil {
		t.Fatal(err)
	}
	if cfg.RelayURL != "https://r.example.com" {
		t.Fatalf("cfg=%+v", cfg)
	}
}

func TestLoadConfigMissingAll(t *testing.T) {
	dir := t.TempDir()
	_, err := LoadConfig(dir, "agent-win", Overrides{})
	if err == nil {
		t.Fatal("期望错误")
	}
	want := "未找到配置文件"
	if !strings.Contains(err.Error(), want) {
		t.Fatalf("错误应含 %q，得到 %v", want, err)
	}
	if !strings.Contains(err.Error(), "agent-win.json") {
		t.Fatalf("错误应提示新配置名，得到 %v", err)
	}
}

func TestLoadConfigNameDefaultsHostname(t *testing.T) {
	dir := t.TempDir()
	writeCfg(t, dir, `{"relayURL":"https://r.example.com","token":"t"}`)
	cfg, err := LoadConfig(dir, "agent-win", Overrides{})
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
