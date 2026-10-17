package agent

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// Config agent 运行配置。
type Config struct {
	RelayURL string // base URL，如 https://relay.example.com
	Token    string // 设备 token
	Name     string // 机器名（注册用），缺省主机名
}

// Overrides 命令行覆盖项；非空字段覆盖配置文件同名字段。
type Overrides struct {
	ConfigPath string // -config：替代默认路径
	Relay      string // -relay
	Token      string // -token
	Name       string // -name
}

const configFileName = "ada-agent.json"

func LoadConfig(exeDir string, o Overrides) (*Config, error) {
	path := filepath.Join(exeDir, configFileName)
	if o.ConfigPath != "" {
		path = o.ConfigPath
	}
	var cfg Config
	if b, err := os.ReadFile(path); err == nil {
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
		return nil, fmt.Errorf("未找到配置文件 %s，且 -relay/-token 未同时提供；请在 exe 同目录创建 %s（relayURL/token/name）或用命令行参数覆盖", path, configFileName)
	}
	if cfg.Name == "" {
		h, err := os.Hostname()
		if err != nil {
			return nil, errors.New("无法确定缺省机器名，请在配置或 -name 中指定")
		}
		cfg.Name = h
	}
	return &cfg, nil
}

// agentURL base URL 拼 /agent 端点；容忍尾部斜杠。
func agentURL(base string) string {
	return strings.TrimSuffix(base, "/") + "/agent"
}
