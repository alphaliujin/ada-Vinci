package agent

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"strings"
)

// Config agent 运行配置。
type Config struct {
	RelayURL string // base URL，如 https://relay.example.com
	Token    string // 设备 token
	Name     string // 分组名（注册上报，仅用于分组展示；机器唯一标识用主机名+私网IP），缺省主机名

	SourcePath string `json:"-"` // 实际读取的配置文件路径（启动日志用）
}

// Overrides 命令行覆盖项；非空字段覆盖配置文件同名字段。
type Overrides struct {
	ConfigPath string // -config：替代默认路径
	Relay      string // -relay
	Token      string // 命令行/环境覆盖（ADA_AGENT_TOKEN）
	Name       string // -name
}

// legacyConfigName 旧版统一配置名；新版本按可执行文件名命名，旧名仅作回退。
const legacyConfigName = "ada-agent.json"

// configName 默认配置名：与可执行文件同名、扩展名 .json（去掉 Windows 的 .exe）。
func configName(exeName string) string {
	base := strings.TrimSuffix(exeName, ".exe")
	if base == "" {
		base = "agent"
	}
	return base + ".json"
}

func fileExists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

func LoadConfig(exeDir, exeName string, o Overrides) (*Config, error) {
	path := filepath.Join(exeDir, configName(exeName))
	if o.ConfigPath != "" {
		path = o.ConfigPath
	} else if !fileExists(path) {
		if legacy := filepath.Join(exeDir, legacyConfigName); fileExists(legacy) {
			path = legacy
		}
	}
	var cfg Config
	if b, err := os.ReadFile(path); err == nil {
		// 配置文件携带设备 token：与 relay/controller/macOS agent 一致，
		// 组或其他用户可读时拒绝启动（Windows 无 POSIX 权限位，跳过）。
		if err := checkConfigFilePerm(path); err != nil {
			return nil, err
		}
		if err := json.Unmarshal(b, &cfg); err != nil {
			return nil, fmt.Errorf("配置文件 %s 解析失败: %w", path, err)
		}
	} else if !os.IsNotExist(err) || o.ConfigPath != "" {
		return nil, fmt.Errorf("读取配置文件 %s 失败: %w", path, err)
	}
	if o.Relay != "" {
		cfg.RelayURL = o.Relay
	}
	if o.Token != "" {
		cfg.Token = o.Token
	}
	if o.Name != "" {
		cfg.Name = o.Name
	}
	if cfg.RelayURL == "" || cfg.Token == "" {
		return nil, fmt.Errorf("未找到配置文件 %s，且 -relay/-token 未同时提供；请在 exe 同目录创建 %s（或旧名 %s）（relayURL/token/name）或用命令行参数覆盖",
			path, configName(exeName), legacyConfigName)
	}
	if err := validateRelayURL(cfg.RelayURL); err != nil {
		return nil, err
	}
	if cfg.Name == "" {
		h, err := os.Hostname()
		if err != nil {
			return nil, errors.New("无法确定缺省机器名，请在配置或 -name 中指定")
		}
		cfg.Name = h
	}
	cfg.SourcePath = path
	return &cfg, nil
}

// validateRelayURL 与 relay/controller/macOS agent 的规则一致：
// 只接受 http/https/ws/wss 且必须带主机名。写错时按配置错误立即暴露，
// 而不是带着非法地址进入无限重连。
func validateRelayURL(raw string) error {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return fmt.Errorf("relayURL 无效（%q）：%w", raw, err)
	}
	switch strings.ToLower(u.Scheme) {
	case "http", "https", "ws", "wss":
	default:
		return fmt.Errorf("relayURL 无效（%q）：仅支持 http、https、ws、wss", raw)
	}
	host := u.Hostname()
	if host == "" {
		return fmt.Errorf("relayURL 缺少主机名（%q），例如 https://relay.example.com", raw)
	}
	switch strings.ToLower(u.Scheme) {
	case "http", "ws":
		if !isLoopbackHost(host) && os.Getenv("ADA_ALLOW_INSECURE") != "1" {
			return fmt.Errorf("relayURL 使用明文 %s 且主机 %q 非回环：Bearer token 会明文过网，请改用 https/wss；确需明文时设置 ADA_ALLOW_INSECURE=1", u.Scheme, host)
		}
	}
	return nil
}

// isLoopbackHost 判断主机是否为本机（localhost / 127.0.0.0/8 / ::1）。
func isLoopbackHost(host string) bool {
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

// agentURL base URL 拼 /agent 端点；容忍尾部斜杠。
func agentURL(base string) string {
	return strings.TrimSuffix(base, "/") + "/agent"
}
