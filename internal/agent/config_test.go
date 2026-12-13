package agent

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

func writeCfgNamed(t *testing.T, dir, name, content string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0o600); err != nil {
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

// 配置文件含设备 token：组/其他用户可读时必须拒绝启动（与 relay、controller、
// macOS agent 的约定一致）。
func TestLoadConfigRejectsPermissiveFile(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Windows 不提供 POSIX 权限位")
	}
	dir := t.TempDir()
	writeCfg(t, dir, `{"relayURL":"https://r.example.com","token":"t"}`)
	if err := os.Chmod(filepath.Join(dir, "agent-win.json"), 0o644); err != nil {
		t.Fatal(err)
	}
	_, err := LoadConfig(dir, "agent-win", Overrides{})
	if err == nil || !strings.Contains(err.Error(), "权限过宽") {
		t.Fatalf("应拒绝组/其他用户可读的配置，得到 %v", err)
	}
}

func TestLoadConfigRejectsInvalidRelayURL(t *testing.T) {
	cases := []string{
		`{"relayURL":"ftp://relay.example.com","token":"t"}`,
		`{"relayURL":"relay.example.com","token":"t"}`,
		`{"relayURL":"https://","token":"t"}`,
		`{"relayURL":"","token":"t"}`,
	}
	for _, content := range cases {
		dir := t.TempDir()
		writeCfg(t, dir, content)
		if _, err := LoadConfig(dir, "agent-win", Overrides{}); err == nil ||
			!strings.Contains(err.Error(), "relayURL") {
			t.Fatalf("%s 的 relayURL 应被拒绝，得到 %v", content, err)
		}
	}
}

func TestLoadConfigPlaintextRelayPolicy(t *testing.T) {
	t.Run("远程明文拒绝", func(t *testing.T) {
		for _, url := range []string{
			"http://relay.example.com",
			"ws://relay.example.com:8080",
			"http://10.0.0.8:8080",
		} {
			dir := t.TempDir()
			writeCfg(t, dir, `{"relayURL":"`+url+`","token":"t"}`)
			if _, err := LoadConfig(dir, "agent-win", Overrides{}); err == nil ||
				!strings.Contains(err.Error(), "明文") {
				t.Fatalf("%s 应因明文非回环被拒绝，得到 %v", url, err)
			}
		}
	})
	t.Run("回环明文允许", func(t *testing.T) {
		for _, url := range []string{
			"http://127.0.0.1:8080",
			"ws://localhost:8080",
			"http://[::1]:8080",
		} {
			dir := t.TempDir()
			writeCfg(t, dir, `{"relayURL":"`+url+`","token":"t"}`)
			if _, err := LoadConfig(dir, "agent-win", Overrides{}); err != nil {
				t.Fatalf("%s 应允许回环明文，得到 %v", url, err)
			}
		}
	})
	t.Run("显式覆盖", func(t *testing.T) {
		t.Setenv("ADA_ALLOW_INSECURE", "1")
		dir := t.TempDir()
		writeCfg(t, dir, `{"relayURL":"http://relay.example.com","token":"t"}`)
		if _, err := LoadConfig(dir, "agent-win", Overrides{}); err != nil {
			t.Fatalf("ADA_ALLOW_INSECURE=1 应允许远程明文，得到 %v", err)
		}
	})
}

func TestLoadConfigOverrideRelayMustBeValid(t *testing.T) {
	dir := t.TempDir()
	writeCfg(t, dir, `{"relayURL":"https://r.example.com","token":"t"}`)
	if _, err := LoadConfig(dir, "agent-win",
		Overrides{Relay: "not-a-url"}); err == nil || !strings.Contains(err.Error(), "relayURL") {
		t.Fatalf("-relay 覆盖值同样要校验，得到 %v", err)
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
