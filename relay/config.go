package main

import (
	"fmt"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"gopkg.in/yaml.v3"
)

// Duration 支持 "30s" 形式的时长（yaml.v3 原生不解析 time.Duration）。
type Duration time.Duration

func (d *Duration) UnmarshalYAML(value *yaml.Node) error {
	var s string
	if err := value.Decode(&s); err != nil {
		return err
	}
	dd, err := time.ParseDuration(s)
	if err != nil {
		return fmt.Errorf("非法时长 %q（示例 \"30s\"）: %w", s, err)
	}
	*d = Duration(dd)
	return nil
}

// Std 转回标准库 time.Duration。
func (d Duration) Std() time.Duration { return time.Duration(d) }

// TLS 模式。
const (
	TLSModeAutocert = "autocert" // Let's Encrypt 自动签发/续期
	TLSModeFiles    = "files"    // 证书文件
	TLSModeOff      = "off"      // 明文，仅限本地开发
)

// 控制端认证模式。
const (
	AuthModeStatic   = "static"    // 单个静态 client_token（旧配置默认）
	AuthModeAppToken = "app_token" // 管理面生成/撤销的 app token
)

// minTokenLen 高熵 token 的最小长度（gen 建议：openssl rand -hex 32）。
const minTokenLen = 16

type Config struct {
	Listen      string          `yaml:"listen"`
	AdminListen string          `yaml:"admin_listen"`
	TLS         TLSConfig       `yaml:"tls"`
	Auth        AuthConfig      `yaml:"auth"`
	Access      AccessConfig    `yaml:"access"`
	Mail        MailConfig      `yaml:"mail"`
	Limits      LimitsConfig    `yaml:"limits"`
	Keepalive   KeepaliveConfig `yaml:"keepalive"`
	Log         LogConfig       `yaml:"log"`
	// MachineAliasesFile 机器别名持久化文件（JSON，0600）；默认 machine-aliases.json。
	MachineAliasesFile string `yaml:"machine_aliases_file"`
}

const (
	machineVisibilityScoped = "scoped"
	machineVisibilityAll    = "all"
)

// AccessConfig 控制 client 连接能看到/控制哪些被控机。
type AccessConfig struct {
	MachineVisibility string `yaml:"machine_visibility"` // scoped | all
}

type TLSConfig struct {
	Mode     string   `yaml:"mode"` // autocert | files | off
	Hosts    []string `yaml:"hosts"`
	CertFile string   `yaml:"cert_file"`
	KeyFile  string   `yaml:"key_file"`
	CacheDir string   `yaml:"cache_dir"`
}

type AuthConfig struct {
	// Mode：static（默认，单 client_token）| app_token（管理面生成的多 token）。
	Mode              string            `yaml:"mode"`
	ClientToken       string            `yaml:"client_token"`
	AdminToken        string            `yaml:"admin_token"`
	AdminTokenFile    string            `yaml:"admin_token_file"` // 与 AdminToken 二选一
	AppTokensFile     string            `yaml:"app_tokens_file"`
	MachineTokensFile string            `yaml:"machine_tokens_file"` // 被控端令牌存储
	Machines          map[string]string `yaml:"machines"`            // 机器名 → 设备 token
}

// MailConfig 平台所有邮件的 SMTP 配置（轮换通知、测试邮件、令牌发送）；整段缺省表示未启用邮件。
type MailConfig struct {
	SMTPHost     string `yaml:"smtp_host"`
	SMTPPort     int    `yaml:"smtp_port"` // 仅 465（隐式 TLS）或 587（STARTTLS）
	Username     string `yaml:"username"`
	PasswordFile string `yaml:"password_file"`
	SettingsFile string `yaml:"settings_file"` // Web 可修改的完整 SMTP 配置（0600 JSON）
	From         string `yaml:"from"`          // 初始发件地址（settings 文件缺失时使用）
	To           string `yaml:"to"`            // 初始收件地址（settings 文件缺失时使用）
}

type LimitsConfig struct {
	MaxConnections         int `yaml:"max_connections"`
	MaxConnectionsPerToken int `yaml:"max_connections_per_token"`
	MaxChannelsPerConn     int `yaml:"max_channels_per_conn"`
	MaxChannelsPerAgent    int `yaml:"max_channels_per_agent"`
	MaxChannelsTotal       int `yaml:"max_channels_total"`
}

type KeepaliveConfig struct {
	Interval        Duration `yaml:"interval"`
	Timeout         Duration `yaml:"timeout"`
	RegisterTimeout Duration `yaml:"register_timeout"`
}

type LogConfig struct {
	Level string `yaml:"level"` // debug | info | warn | error
}

// LoadConfig 读取、补默认值并校验；未知字段直接报错（防拼写错误静默生效）。
func LoadConfig(path string) (*Config, error) {
	// 配置含全部设备/客户端/管理 token：group/other 可读即拒绝启动。
	// Windows 的 os.Stat 不提供 POSIX 权限位，跳过该检查。
	st, err := os.Stat(path)
	if err != nil {
		return nil, err
	}
	if runtime.GOOS != "windows" && st.Mode().Perm()&0o077 != 0 {
		return nil, fmt.Errorf("配置文件 %s 权限过宽（%04o）：包含全部 token，请执行 chmod 600 %s",
			path, st.Mode().Perm(), path)
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	dec := yaml.NewDecoder(f)
	dec.KnownFields(true)
	var cfg Config
	if err := dec.Decode(&cfg); err != nil {
		return nil, fmt.Errorf("解析配置 %s: %w", path, err)
	}
	cfg.applyDefaults()
	if err := cfg.Validate(); err != nil {
		return nil, err
	}
	return &cfg, nil
}

// applyDefaults 仅对零值字段填默认。
func (c *Config) applyDefaults() {
	if c.Auth.Mode == "" {
		c.Auth.Mode = AuthModeStatic
	}
	if c.Auth.Mode == AuthModeAppToken && c.Auth.AppTokensFile == "" {
		c.Auth.AppTokensFile = "app-tokens.json"
	}
	if c.Auth.MachineTokensFile == "" {
		c.Auth.MachineTokensFile = "machine-tokens.json"
	}
	if c.AdminListen == "" {
		c.AdminListen = "127.0.0.1:8080"
	}
	if c.Access.MachineVisibility == "" {
		c.Access.MachineVisibility = machineVisibilityScoped
	}
	if c.TLS.CacheDir == "" {
		c.TLS.CacheDir = "./autocert-cache"
	}
	if c.MachineAliasesFile == "" {
		c.MachineAliasesFile = "machine-aliases.json"
	}
	if c.Limits.MaxConnections == 0 {
		c.Limits.MaxConnections = 64
	}
	if c.Limits.MaxConnectionsPerToken == 0 {
		c.Limits.MaxConnectionsPerToken = 16
	}
	if c.Limits.MaxChannelsPerConn == 0 {
		c.Limits.MaxChannelsPerConn = 256
	}
	if c.Limits.MaxChannelsPerAgent == 0 {
		c.Limits.MaxChannelsPerAgent = 256
	}
	if c.Limits.MaxChannelsTotal == 0 {
		c.Limits.MaxChannelsTotal = 1024
	}
	if c.Keepalive.Interval == 0 {
		c.Keepalive.Interval = Duration(30 * time.Second)
	}
	if c.Keepalive.Timeout == 0 {
		c.Keepalive.Timeout = Duration(60 * time.Second)
	}
	if c.Keepalive.RegisterTimeout == 0 {
		c.Keepalive.RegisterTimeout = Duration(10 * time.Second)
	}
	if c.Log.Level == "" {
		c.Log.Level = "info"
	}
}

// placeholderMarkers 是示例配置/占位符中常见的 token 片段；这些值若未替换，
// 相当于用公开可知的凭据启动服务，必须在校验阶段 fail closed。
var placeholderMarkers = []string{"replace", "changeme", "change_me", "your_", "<", ">"}

// containsPlaceholder 判断 token 是否含示例/占位符片段（大小写不敏感）。
func containsPlaceholder(token string) bool {
	lower := strings.ToLower(token)
	for _, marker := range placeholderMarkers {
		if strings.Contains(lower, marker) {
			return true
		}
	}
	return false
}

// Validate 收集全部问题一次性报告（配置错误一次看完，不用反复试错）。
func (c *Config) Validate() error {
	var issues []string
	add := func(format string, args ...any) { issues = append(issues, fmt.Sprintf(format, args...)) }

	if c.Listen == "" {
		add("listen 不能为空")
	}
	if err := validateAdminListen(c.AdminListen); err != nil {
		add("%v", err)
	}
	switch c.TLS.Mode {
	case TLSModeAutocert:
		if len(c.TLS.Hosts) == 0 {
			add("tls.hosts 不能为空（autocert 模式）")
		}
	case TLSModeFiles:
		if c.TLS.CertFile == "" {
			add("tls.cert_file 不能为空（files 模式）")
		}
		if c.TLS.KeyFile == "" {
			add("tls.key_file 不能为空（files 模式）")
		}
	case TLSModeOff:
		// 显式允许：本地开发；启动时打警告。
		if !allowInsecureTransport() && !listenIsLoopback(c.Listen) {
			add("tls.mode=off 且 listen=%q 非回环：token 与全部通信会明文过网；请启用 TLS，或设置 ADA_ALLOW_INSECURE=1 明确接受风险", c.Listen)
		}
	default:
		add("tls.mode 必须是 autocert | files | off，得到 %q", c.TLS.Mode)
	}
	switch c.Auth.Mode {
	case AuthModeStatic:
		if len(c.Auth.ClientToken) < minTokenLen {
			add("auth.client_token 长度须 ≥ %d（openssl rand -hex 32）", minTokenLen)
		}
		if c.Auth.ClientToken != "" && !strings.HasPrefix(c.Auth.ClientToken, appTokenPrefix) {
			add("auth.client_token 须以 %q 开头（控制端令牌）", appTokenPrefix)
		}
		if c.Auth.ClientToken != "" && containsPlaceholder(c.Auth.ClientToken) {
			add("auth.client_token 含示例占位符，请替换为真实 token")
		}
	case AuthModeAppToken:
		if c.Auth.AppTokensFile == "" {
			add("auth.app_tokens_file 不能为空（app_token 模式）")
		}
	default:
		add("auth.mode 必须是 static | app_token，得到 %q", c.Auth.Mode)
	}
	switch c.Access.MachineVisibility {
	case machineVisibilityScoped, machineVisibilityAll:
	default:
		add("access.machine_visibility 必须是 scoped | all，得到 %q", c.Access.MachineVisibility)
	}
	// 同一静态 token 绑定多个分组名会让 classify 的匹配结果不确定。
	seenMachineTokens := make(map[string]string, len(c.Auth.Machines))
	for name, token := range c.Auth.Machines {
		if token == "" {
			continue
		}
		if first, ok := seenMachineTokens[token]; ok {
			add("auth.machines 中 token 重复（%s 与 %s）", first, name)
			continue
		}
		seenMachineTokens[token] = name
	}
	// 两类令牌共用同一 hashed-token 存储实现；同文件会让记录互相污染。
	// 用绝对路径比较，避免绝对/相对别名绕过（Abs 失败时退回 Clean）。
	if c.Auth.AppTokensFile != "" && c.Auth.MachineTokensFile != "" &&
		absOrCleanPath(c.Auth.AppTokensFile) == absOrCleanPath(c.Auth.MachineTokensFile) {
		add("auth.app_tokens_file 与 auth.machine_tokens_file 不能指向同一文件")
	}
	switch {
	case c.Auth.AdminToken != "" && c.Auth.AdminTokenFile != "":
		add("auth.admin_token 与 auth.admin_token_file 只能二选一")
	case c.Auth.AdminToken != "":
		if len(c.Auth.AdminToken) < minTokenLen {
			add("auth.admin_token 长度须 ≥ %d（openssl rand -hex 32）", minTokenLen)
		}
		if containsPlaceholder(c.Auth.AdminToken) {
			add("auth.admin_token 含示例占位符，请替换为真实 token")
		}
	case c.Auth.AdminTokenFile == "":
		add("auth.admin_token 或 auth.admin_token_file 必须配置其一")
	}
	for name, tok := range c.Auth.Machines {
		if name == "" {
			add("auth.machines 含空机器名")
		}
		if len(tok) < minTokenLen {
			add("auth.machines[%s] token 长度须 ≥ %d", name, minTokenLen)
		}
		if !strings.HasPrefix(tok, machineTokenPrefix) {
			add("auth.machines[%s] token 须以 %q 开头（被控端令牌）", name, machineTokenPrefix)
		}
		if containsPlaceholder(tok) {
			add("auth.machines[%s] token 含示例占位符，请替换为真实 token", name)
		}
	}
	mailSet := c.Mail.SMTPHost != "" || c.Mail.SMTPPort != 0 || c.Mail.Username != "" ||
		c.Mail.PasswordFile != "" || c.Mail.SettingsFile != "" || c.Mail.From != "" || c.Mail.To != ""
	if mailSet {
		if c.Mail.SettingsFile == "" {
			add("mail.settings_file 不能为空（Web 修改 SMTP 配置的持久化文件）")
		}
		// 其余 SMTP 字段是可选初始值/兜底；非零时仍严格校验。
		if c.Mail.SMTPPort != 0 && c.Mail.SMTPPort != 465 && c.Mail.SMTPPort != 587 {
			add("mail.smtp_port 只能是 465（隐式 TLS）或 587（STARTTLS），得到 %d", c.Mail.SMTPPort)
		}
		if c.Mail.SMTPHost != "" {
			if _, err := normalizeSMTPHost(c.Mail.SMTPHost); err != nil {
				add("mail.smtp_host 无效: %v", err)
			}
		}
		if c.Mail.Username != "" {
			if _, err := normalizeSMTPUsername(c.Mail.Username); err != nil {
				add("mail.username 无效: %v", err)
			}
		}
		// from/to 用与 Web API 相同的规范化逻辑校验；非空时非法即拒绝。
		if c.Mail.From != "" {
			if _, err := normalizeMailAddress(c.Mail.From); err != nil {
				add("mail.from 无效: %v", err)
			}
		}
		if c.Mail.To != "" {
			if _, err := normalizeMailAddress(c.Mail.To); err != nil {
				add("mail.to 无效: %v", err)
			}
		}
		if c.Auth.AdminTokenFile == "" {
			add("mail 需要 auth.admin_token_file（轮换后的令牌写入该文件）")
		}
	}
	if c.Limits.MaxConnections < 1 {
		add("limits.max_connections 须 ≥ 1")
	}
	if c.Limits.MaxConnectionsPerToken < 1 {
		add("limits.max_connections_per_token 须 ≥ 1")
	}
	if c.Limits.MaxChannelsPerConn < 1 {
		add("limits.max_channels_per_conn 须 ≥ 1")
	}
	if c.Limits.MaxChannelsPerAgent < 1 {
		add("limits.max_channels_per_agent 须 ≥ 1")
	}
	if c.Limits.MaxChannelsTotal < 1 {
		add("limits.max_channels_total 须 ≥ 1")
	}
	if c.Keepalive.Interval.Std() <= 0 {
		add("keepalive.interval 须 > 0")
	}
	if c.Keepalive.Timeout.Std() <= 0 {
		add("keepalive.timeout 须 > 0")
	}
	if c.Keepalive.RegisterTimeout.Std() <= 0 {
		add("keepalive.register_timeout 须 > 0")
	}
	switch c.Log.Level {
	case "debug", "info", "warn", "error":
	default:
		add("log.level 必须是 debug|info|warn|error，得到 %q", c.Log.Level)
	}
	if len(issues) > 0 {
		return fmt.Errorf("配置校验失败:\n  - %s", strings.Join(issues, "\n  - "))
	}
	return nil
}

// absOrCleanPath 返回用于同文件比较的路径：优先绝对路径，Abs 失败时退回 Clean。
func absOrCleanPath(path string) string {
	if abs, err := filepath.Abs(path); err == nil {
		return abs
	}
	return filepath.Clean(path)
}

// validateAdminListen 管理面只允许回环绑定：该监听器不走 TLS，公网绑定
// 会让 admin token、会话 cookie（无 Secure）与机器清单明文过网。
func validateAdminListen(addr string) error {
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		return fmt.Errorf("admin_listen 无效（%q）: %v", addr, err)
	}
	if isLoopbackHost(host) {
		return nil
	}
	return fmt.Errorf("admin_listen 必须绑定回环地址（127.0.0.1 / ::1 / localhost），得到 %q", addr)
}

// allowInsecureTransport 是否允许显式接受明文传输（本地开发/受控内网）。
func allowInsecureTransport() bool {
	return os.Getenv("ADA_ALLOW_INSECURE") == "1"
}

// listenIsLoopback 判断 listen 是否只绑定回环地址；裸 ":443" 的 host 为空，非回环。
func listenIsLoopback(addr string) bool {
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		return false
	}
	return isLoopbackHost(host)
}

func isLoopbackHost(host string) bool {
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}
