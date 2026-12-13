package main

import (
	"fmt"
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
  client_token: "C-client-token-0123456789abcdef"
  admin_token: "admin-token-0123456789abcdef"
  machines:
    web-server: "A-machine-token-0123456789abcdef"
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
		name    string
		yaml    string
		wantErr string // 空串表示期望通过
	}{
		{"未知字段", validAutocertYAML + "\nbogus: 1\n", "bogus"},
		{"非法时长", validAutocertYAML + "\nkeepalive:\n  interval: \"30xx\"\n", "非法时长"},
		{"未知 tls.mode", strings.Replace(validAutocertYAML, "autocert", "weird", 1), "tls.mode 必须"},
		{"files 缺 cert", `
listen: ":443"
tls: {mode: files}
auth:
  client_token: "C-client-token-0123456789abcdef"
  admin_token: "admin-token-0123456789abcdef"
  machines: {web-server: "A-machine-token-0123456789abcdef"}
`, "tls.cert_file"},
		{"client token 过短", strings.Replace(validAutocertYAML,
			"C-client-token-0123456789abcdef", "C-short", 1), "auth.client_token"},
		{"machine token 过短", strings.Replace(validAutocertYAML,
			"A-machine-token-0123456789abcdef", "A-short", 1), "auth.machines"},
		{"client token 缺少 C- 前缀", strings.Replace(validAutocertYAML,
			"C-client-token-0123456789abcdef", "client-token-0123456789abcdef", 1), "auth.client_token"},
		{"machine token 缺少 A- 前缀", strings.Replace(validAutocertYAML,
			"A-machine-token-0123456789abcdef", "machine-token-0123456789abcdef", 1), "auth.machines"},
		{"machines 为空", `
listen: "127.0.0.1:443"
tls: {mode: off}
auth:
  client_token: "C-client-token-0123456789abcdef"
  admin_token: "admin-token-0123456789abcdef"
  machines: {}
`, ""},
		{"负数限制", validAutocertYAML + "\nlimits:\n  max_connections: -1\n", "limits.max_connections"},
		{"非法日志级别", validAutocertYAML + "\nlog:\n  level: verbose\n", "log.level"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := LoadConfig(writeCfg(t, tt.yaml))
			if tt.wantErr == "" {
				if err != nil {
					t.Fatalf("期望通过，实际报错: %v", err)
				}
				return
			}
			if err == nil {
				t.Fatal("期望报错，实际通过")
			}
			if !strings.Contains(err.Error(), tt.wantErr) {
				t.Fatalf("错误信息 %q 不含 %q", err.Error(), tt.wantErr)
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

func TestConfigPlaintextTransportPolicy(t *testing.T) {
	const base = `
listen: "0.0.0.0:443"
tls: {mode: off}
auth:
  client_token: "C-client-token-0123456789abcdef"
  admin_token: "admin-token-0123456789abcdef"
  machines: {web: "A-machine-token-0123456789abcdef"}
`
	t.Setenv("ADA_ALLOW_INSECURE", "")
	if _, err := LoadConfig(writeCfg(t, base)); err == nil || !strings.Contains(err.Error(), "ADA_ALLOW_INSECURE") {
		t.Fatalf("非回环明文监听应被拒绝并提示 ADA_ALLOW_INSECURE，实际: %v", err)
	}
	loopback := strings.Replace(base, `"0.0.0.0:443"`, `"[::1]:443"`, 1)
	if _, err := LoadConfig(writeCfg(t, loopback)); err != nil {
		t.Fatalf("回环明文监听应通过: %v", err)
	}
	t.Setenv("ADA_ALLOW_INSECURE", "1")
	if _, err := LoadConfig(writeCfg(t, base)); err != nil {
		t.Fatalf("ADA_ALLOW_INSECURE=1 应放行非回环明文监听: %v", err)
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
    web-server: "A-machine-token-0123456789abcdef"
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
		`  client_token: "C-client-token-0123456789abcdef"`+"\n", "", 1)
	_, err := LoadConfig(writeCfg(t, bad))
	if err == nil || !strings.Contains(err.Error(), "client_token") {
		t.Fatalf("static 模式缺少 client_token 应被拒绝，实际: %v", err)
	}
}

// validAdminTokenFileYAML 用 admin_token_file 代替 admin_token；指向的文件
// 无需存在：配置校验只检查字段互斥，不读文件（读取由启动流程负责）。
const validAdminTokenFileYAML = `
listen: ":443"
tls:
  mode: autocert
  hosts: ["relay.example.com"]
  cache_dir: "./acme"
auth:
  client_token: "C-client-token-0123456789abcdef"
  admin_token_file: "/tmp/admin-token"
  machines:
    web-server: "A-machine-token-0123456789abcdef"
`

func TestConfigAdminTokenSourcesExclusive(t *testing.T) {
	// admin_token 与 admin_token_file 同时配置 → 报错。
	both := strings.Replace(validAdminTokenFileYAML,
		`  admin_token_file: "/tmp/admin-token"`,
		"  admin_token: \"admin-token-0123456789abcdef\"\n  admin_token_file: \"/tmp/admin-token\"", 1)
	if _, err := LoadConfig(writeCfg(t, both)); err == nil {
		t.Fatal("admin_token 与 admin_token_file 同时配置应被拒绝")
	} else if !strings.Contains(err.Error(), "admin_token") {
		t.Fatalf("错误信息 %q 应提及 admin_token", err.Error())
	}

	// 仅 admin_token_file → 通过（文件暂不存在也不影响校验）。
	cfg, err := LoadConfig(writeCfg(t, validAdminTokenFileYAML))
	if err != nil {
		t.Fatalf("仅配置 admin_token_file 应通过: %v", err)
	}
	if cfg.Auth.AdminTokenFile != "/tmp/admin-token" {
		t.Errorf("AdminTokenFile = %q, want %q", cfg.Auth.AdminTokenFile, "/tmp/admin-token")
	}

	// 两者都缺 → 报错。
	neither := strings.Replace(validAdminTokenFileYAML,
		"  admin_token_file: \"/tmp/admin-token\"\n", "", 1)
	_, err = LoadConfig(writeCfg(t, neither))
	if err == nil {
		t.Fatal("admin_token 与 admin_token_file 都未配置应被拒绝")
	}
	if !strings.Contains(err.Error(), "admin_token") {
		t.Fatalf("错误信息 %q 应提及 admin_token", err.Error())
	}
}

func mailSection(port int) string {
	return fmt.Sprintf(`
mail:
  smtp_host: mail.example.com
  smtp_port: %d
  username: user
  password_file: /etc/ada-relay/smtp-password
  settings_file: /var/lib/ada-relay/mail-settings.json
  from: relay@example.com
  to: admin@example.com
`, port)
}

func TestConfigMailValidation(t *testing.T) {
	full465 := validAdminTokenFileYAML + mailSection(465)
	tests := []struct {
		name    string
		yaml    string
		wantErr string // 空串表示期望通过
	}{
		{"mail 整段缺省", validAdminTokenFileYAML, ""},
		{"完整配置 465", full465, ""},
		{"完整配置 587", validAdminTokenFileYAML + mailSection(587), ""},
		{"只配置 smtp_host", validAdminTokenFileYAML + "\nmail:\n  smtp_host: mail.example.com\n", "settings_file"},
		{"端口 25", validAdminTokenFileYAML + mailSection(25), "smtp_port"},
		{"端口 2525", validAdminTokenFileYAML + mailSection(2525), "smtp_port"},
		{"缺 username", strings.Replace(full465, "  username: user\n", "", 1), ""},
		{"缺 password_file", strings.Replace(full465, "  password_file: /etc/ada-relay/smtp-password\n", "", 1), ""},
		{"缺 settings_file", strings.Replace(full465, "  settings_file: /var/lib/ada-relay/mail-settings.json\n", "", 1), "settings_file"},
		{"缺 from", strings.Replace(full465, "  from: relay@example.com\n", "", 1), ""},
		{"缺 to", strings.Replace(full465, "  to: admin@example.com\n", "", 1), ""},
		{"from 非法", strings.Replace(full465, "  from: relay@example.com\n", "  from: not-an-email\n", 1), "mail.from"},
		{"to 非法", strings.Replace(full465, "  to: admin@example.com\n", "  to: not-an-email\n", 1), "mail.to"},
		{"只有 settings_file", validAdminTokenFileYAML + "\nmail:\n  settings_file: /var/lib/ada-relay/mail-settings.json\n", ""},
		{"mail 空对象", validAdminTokenFileYAML + "\nmail: {}\n", ""},
		{"host 含空格", strings.Replace(full465, "smtp_host: mail.example.com", "smtp_host: \"bad host\"", 1), "smtp_host"},
		{"username 含控制字符", strings.Replace(full465, "username: user", "username: \"u\\nv\"", 1), "username"},
		// 每个 case 都是完整的 YAML 文档（不追加第二个顶层 auth: 块，避免重复键）。
		{"有 mail 但无 admin_token_file", validAutocertYAML + mailSection(465), "admin_token_file"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := LoadConfig(writeCfg(t, tt.yaml))
			if tt.wantErr == "" {
				if err != nil {
					t.Fatalf("期望通过，实际报错: %v", err)
				}
				return
			}
			if err == nil {
				t.Fatalf("期望错误含 %q，实际通过", tt.wantErr)
			}
			if !strings.Contains(err.Error(), tt.wantErr) {
				t.Fatalf("错误信息 %q 不含 %q", err.Error(), tt.wantErr)
			}
		})
	}
}

func TestConfigMachineTokenPaths(t *testing.T) {
	base := `
listen: "127.0.0.1:0"
admin_listen: "127.0.0.1:8080"
tls: {mode: off}
auth:
  mode: app_token
  admin_token: "0123456789abcdef0123456789abcdef"
  app_tokens_file: "/tmp/shared.json"
  machine_tokens_file: "/tmp/shared.json"
  machines: {}
limits: {max_connections: 1, max_channels_per_conn: 1}
keepalive: {interval: 1s, timeout: 1s, register_timeout: 1s}
log: {level: info}
`
	if _, err := LoadConfig(writeCfg(t, base)); err == nil {
		t.Fatal("app_tokens_file 与 machine_tokens_file 同路径应被拒绝")
	}
	if _, err := LoadConfig(writeCfg(t, strings.Replace(base, `machine_tokens_file: "/tmp/shared.json"`, `machine_tokens_file: "/tmp/other.json"`, 1))); err != nil {
		t.Fatalf("不同路径应通过: %v", err)
	}
}

func TestConfigRejectsPlaceholderTokens(t *testing.T) {
	const base = `
listen: "127.0.0.1:0"
admin_listen: "127.0.0.1:8080"
tls: {mode: off}
auth:
  mode: static
  client_token: "C-0123456789abcdef0123456789abcdef"
  admin_token: "0123456789abcdef0123456789abcdef"
  machines: {}
limits: {max_connections: 1, max_channels_per_conn: 1}
keepalive: {interval: 1s, timeout: 1s, register_timeout: 1s}
log: {level: info}
`
	const clientPlaceholder = "C-REPLACE_openssl_rand_hex_32"
	tests := []struct {
		name string
		yaml string
		want string
	}{
		{
			"client placeholder",
			strings.Replace(base, `C-0123456789abcdef0123456789abcdef`, clientPlaceholder, 1),
			"client_token 含示例占位符",
		},
		{
			"admin placeholder",
			strings.Replace(base,
				`admin_token: "0123456789abcdef0123456789abcdef"`,
				`admin_token: "REPLACE_openssl_rand_hex_32"`, 1),
			"admin_token 含示例占位符",
		},
		{
			"machine placeholder",
			strings.Replace(base, "machines: {}", `machines:
    web: "A-REPLACE_openssl_rand_hex_32"`, 1),
			"auth.machines[web] token 含示例占位符",
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if _, err := LoadConfig(writeCfg(t, tt.yaml)); err == nil || !strings.Contains(err.Error(), tt.want) {
				t.Fatalf("期望错误含 %q，实际: %v", tt.want, err)
			}
		})
	}
}

func TestAdminTokenFileRejectsPlaceholder(t *testing.T) {
	if err := validateAdminToken("REPLACE_openssl_rand_hex_32"); err == nil {
		t.Fatal("admin token 占位符应被拒绝")
	}
}

func TestConfigMachineVisibilityDefaults(t *testing.T) {
	cfg, err := LoadConfig(writeCfg(t, validAutocertYAML))
	if err != nil {
		t.Fatalf("LoadConfig: %v", err)
	}
	if cfg.Access.MachineVisibility != "scoped" {
		t.Fatalf("默认 machine_visibility = %q, want scoped", cfg.Access.MachineVisibility)
	}
}

func TestConfigMachineVisibilityInvalid(t *testing.T) {
	yaml := validAutocertYAML + "\naccess:\n  machine_visibility: weird\n"
	if _, err := LoadConfig(writeCfg(t, yaml)); err == nil || !strings.Contains(err.Error(), "machine_visibility") {
		t.Fatalf("非法 machine_visibility 应报错，实际: %v", err)
	}
}

func TestConfigMachineVisibilityAll(t *testing.T) {
	yaml := validAutocertYAML + "\naccess:\n  machine_visibility: all\n"
	cfg, err := LoadConfig(writeCfg(t, yaml))
	if err != nil {
		t.Fatalf("LoadConfig: %v", err)
	}
	if cfg.Access.MachineVisibility != "all" {
		t.Fatalf("machine_visibility = %q, want all", cfg.Access.MachineVisibility)
	}
}

func TestConfigRejectsDuplicateStaticMachineTokens(t *testing.T) {
	const machineToken = "A-machine-token-0123456789abcdef"
	yaml := strings.Replace(validAutocertYAML,
		`web-server: "`+machineToken+`"`,
		`web-server: "`+machineToken+`"`+"\n    db-server: \""+machineToken+`"`, 1)
	_, err := LoadConfig(writeCfg(t, yaml))
	if err == nil || !strings.Contains(err.Error(), "重复") {
		t.Fatalf("重复静态 token 应被拒绝，实际: %v", err)
	}
	if strings.Contains(err.Error(), machineToken) {
		t.Fatalf("错误消息不得回显 token 值: %v", err)
	}
	if !strings.Contains(err.Error(), "web-server") || !strings.Contains(err.Error(), "db-server") {
		t.Fatalf("错误消息应包含两个分组名: %v", err)
	}
}
