package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func writeCfg(t *testing.T, yaml string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "relay.yaml")
	if err := os.WriteFile(p, []byte(yaml), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

const validAutocertYAML = `
listen: ":443"
tls:
  mode: autocert
  hosts: ["relay.example.com"]
  cache_dir: "./acme"
auth:
  client_token: "client-token-0123456789abcdef"
  admin_token: "admin-token-0123456789abcdef"
  machines:
    web-server: "machine-token-0123456789abcdef"
`

func TestLoadConfigDefaults(t *testing.T) {
	cfg, err := LoadConfig(writeCfg(t, validAutocertYAML))
	if err != nil {
		t.Fatalf("LoadConfig: %v", err)
	}
	checks := []struct {
		name string
		got  any
		want any
	}{
		{"admin_listen", cfg.AdminListen, "127.0.0.1:8080"},
		{"max_connections", cfg.Limits.MaxConnections, 64},
		{"max_channels_per_conn", cfg.Limits.MaxChannelsPerConn, 256},
		{"keepalive.interval", cfg.Keepalive.Interval.Std(), 30 * time.Second},
		{"keepalive.timeout", cfg.Keepalive.Timeout.Std(), 60 * time.Second},
		{"keepalive.register_timeout", cfg.Keepalive.RegisterTimeout.Std(), 10 * time.Second},
		{"log.level", cfg.Log.Level, "info"},
	}
	for _, c := range checks {
		if c.got != c.want {
			t.Errorf("%s = %v, want %v", c.name, c.got, c.want)
		}
	}
	if cfg.TLS.Mode != TLSModeAutocert || len(cfg.TLS.Hosts) != 1 {
		t.Errorf("tls 解析异常: %+v", cfg.TLS)
	}
}

func TestLoadConfigExplicitDurations(t *testing.T) {
	y := validAutocertYAML + `
keepalive:
  interval: 5s
  timeout: 12s
  register_timeout: 3s
`
	cfg, err := LoadConfig(writeCfg(t, y))
	if err != nil {
		t.Fatalf("LoadConfig: %v", err)
	}
	if cfg.Keepalive.Interval.Std() != 5*time.Second ||
		cfg.Keepalive.Timeout.Std() != 12*time.Second ||
		cfg.Keepalive.RegisterTimeout.Std() != 3*time.Second {
		t.Errorf("显式时长解析异常: %+v", cfg.Keepalive)
	}
}

func TestLoadConfigInvalid(t *testing.T) {
	tests := []struct {
		name string
		yaml string
		want string // 错误信息须包含的子串
	}{
		{"未知字段", validAutocertYAML + "\nbogus: 1\n", "bogus"},
		{"非法时长", validAutocertYAML + "\nkeepalive:\n  interval: \"30xx\"\n", "非法时长"},
		{"未知 tls.mode", strings.Replace(validAutocertYAML, "autocert", "weird", 1), "tls.mode 必须"},
		{"files 缺 cert", `
listen: ":443"
tls: {mode: files}
auth:
  client_token: "client-token-0123456789abcdef"
  admin_token: "admin-token-0123456789abcdef"
  machines: {web-server: "machine-token-0123456789abcdef"}
`, "tls.cert_file"},
		{"client token 过短", strings.Replace(validAutocertYAML,
			"client-token-0123456789abcdef", "short", 1), "auth.client_token"},
		{"machine token 过短", strings.Replace(validAutocertYAML,
			"machine-token-0123456789abcdef", "short", 1), "auth.machines"},
		{"machines 为空", `
listen: ":443"
tls: {mode: off}
auth:
  client_token: "client-token-0123456789abcdef"
  admin_token: "admin-token-0123456789abcdef"
  machines: {}
`, "auth.machines 不能为空"},
		{"负数限制", validAutocertYAML + "\nlimits:\n  max_connections: -1\n", "limits.max_connections"},
		{"非法日志级别", validAutocertYAML + "\nlog:\n  level: verbose\n", "log.level"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := LoadConfig(writeCfg(t, tt.yaml))
			if err == nil {
				t.Fatal("期望报错，实际通过")
			}
			if !strings.Contains(err.Error(), tt.want) {
				t.Fatalf("错误信息 %q 不含 %q", err.Error(), tt.want)
			}
		})
	}
}

func TestLoadConfigRejectsGroupReadableTokens(t *testing.T) {
	p := writeCfg(t, validAutocertYAML)
	if err := os.Chmod(p, 0o644); err != nil {
		t.Fatal(err)
	}
	_, err := LoadConfig(p)
	if err == nil || !strings.Contains(err.Error(), "chmod 600") {
		t.Fatalf("0644 配置应被拒绝并提示 chmod 600，实际: %v", err)
	}
}

func TestAdminListenMustBeLoopback(t *testing.T) {
	bad := strings.Replace(validAutocertYAML, `listen: ":443"`,
		"listen: \":443\"\nadmin_listen: \"0.0.0.0:8080\"", 1)
	if _, err := LoadConfig(writeCfg(t, bad)); err == nil || !strings.Contains(err.Error(), "回环") {
		t.Fatalf("公网 admin_listen 应被拒绝，实际: %v", err)
	}

	good := strings.Replace(validAutocertYAML, `listen: ":443"`,
		"listen: \":443\"\nadmin_listen: \"[::1]:8080\"", 1)
	if _, err := LoadConfig(writeCfg(t, good)); err != nil {
		t.Fatalf("回环 IPv6 admin_listen 应通过: %v", err)
	}
}

const validAppTokenYAML = `
listen: ":443"
tls:
  mode: autocert
  hosts: ["relay.example.com"]
  cache_dir: "./acme"
auth:
  mode: app_token
  admin_token: "admin-token-0123456789abcdef"
  machines:
    web-server: "machine-token-0123456789abcdef"
`

func TestLoadConfigAppTokenMode(t *testing.T) {
	cfg, err := LoadConfig(writeCfg(t, validAppTokenYAML))
	if err != nil {
		t.Fatalf("app_token 模式不应要求 client_token: %v", err)
	}
	if cfg.Auth.Mode != AuthModeAppToken {
		t.Fatalf("mode = %q, want %q", cfg.Auth.Mode, AuthModeAppToken)
	}
	if cfg.Auth.AppTokensFile != "app-tokens.json" {
		t.Fatalf("默认 app_tokens_file = %q", cfg.Auth.AppTokensFile)
	}
}

func TestLoadConfigStaticModeIsDefault(t *testing.T) {
	cfg, err := LoadConfig(writeCfg(t, validAutocertYAML))
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Auth.Mode != AuthModeStatic {
		t.Fatalf("未配置 mode 时应默认 static，得到 %q", cfg.Auth.Mode)
	}
}

func TestLoadConfigRejectsUnknownAuthMode(t *testing.T) {
	bad := strings.Replace(validAppTokenYAML, "mode: app_token", "mode: magic", 1)
	_, err := LoadConfig(writeCfg(t, bad))
	if err == nil || !strings.Contains(err.Error(), "auth.mode") {
		t.Fatalf("未知 auth.mode 应被拒绝，实际: %v", err)
	}
}

func TestLoadConfigStaticModeStillRequiresClientToken(t *testing.T) {
	bad := strings.Replace(validAutocertYAML,
		`  client_token: "client-token-0123456789abcdef"`+"\n", "", 1)
	_, err := LoadConfig(writeCfg(t, bad))
	if err == nil || !strings.Contains(err.Error(), "client_token") {
		t.Fatalf("static 模式缺少 client_token 应被拒绝，实际: %v", err)
	}
}
