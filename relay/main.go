package main

import (
	"context"
	"crypto/tls"
	"errors"
	"flag"
	"fmt"
	"log/slog"
	"net"
	"os"
	"os/signal"
	"strings"
	"syscall"

	"golang.org/x/crypto/acme/autocert"
)

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, "ada-relay:", err)
		os.Exit(1)
	}
}

func run() error {
	cfgPath := flag.String("config", "relay.yaml", "配置文件路径")
	flag.Parse()

	cfg, err := LoadConfig(*cfgPath)
	if err != nil {
		return err
	}
	log := newLogger(cfg.Log.Level)
	if cfg.Access.MachineVisibility == machineVisibilityAll {
		log.Warn("machine_visibility=all：忽略控制端导入的被控端 token")
	}

	tokens, err := loadAdminTokenStore(cfg.Auth)
	if err != nil {
		return err
	}
	// 邮件设置是生产发信的来源：配置了 settings_file 才构造 store，否则保持 nil
	//（轮换/邮件设置接口返回 503）。ServerDeps.Mail 仅作测试注入覆盖。
	var mailSettings *mailSettingsStore
	if cfg.Mail.SettingsFile != "" {
		mailSettings, err = loadMailSettings(cfg.Mail.SettingsFile, cfg.Mail)
		if err != nil {
			return err
		}
	}

	tlsCfg, err := buildTLSConfig(cfg)
	if err != nil {
		return err
	}
	ln, err := net.Listen("tcp", cfg.Listen)
	if err != nil {
		return fmt.Errorf("监听 %s: %w", cfg.Listen, err)
	}
	if tlsCfg != nil {
		ln = tls.NewListener(ln, tlsCfg)
	}
	adminLn, err := net.Listen("tcp", cfg.AdminListen)
	if err != nil {
		return fmt.Errorf("监听管理面 %s: %w", cfg.AdminListen, err)
	}

	srv := newServer(cfg, log, ServerDeps{AdminTokens: tokens, MailSettings: mailSettings})
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	errCh := make(chan error, 2)
	go func() { errCh <- srv.ServeWS(ln) }()
	go func() { errCh <- srv.ServeAdmin(adminLn) }()
	log.Info("ada-relay 启动", "listen", cfg.Listen, "admin", cfg.AdminListen, "tls", tlsSummary(cfg))

	select {
	case <-ctx.Done():
		log.Info("收到退出信号，开始关停")
	case err := <-errCh:
		srv.Close()
		if err != nil {
			return err
		}
		return errors.New("服务提前退出")
	}
	srv.Close()
	log.Info("ada-relay 已退出")
	return nil
}

// newLogger 从配置映射 slog 级别（Validate 已保证取值合法）。
func newLogger(level string) *slog.Logger {
	var lv slog.Level
	switch level {
	case "debug":
		lv = slog.LevelDebug
	case "warn":
		lv = slog.LevelWarn
	case "error":
		lv = slog.LevelError
	default:
		lv = slog.LevelInfo
	}
	return slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: lv}))
}

func tlsSummary(cfg *Config) string {
	switch cfg.TLS.Mode {
	case TLSModeAutocert:
		return "autocert(" + strings.Join(cfg.TLS.Hosts, ",") + ")"
	case TLSModeFiles:
		return "files"
	default:
		return "off（明文！仅限本地开发或反代终结 TLS）"
	}
}

// buildTLSConfig 三模式：autocert 自动证书（TLS-ALPN-01，需 443 可达）/
// files 证书文件 / off 明文（反代终结 TLS）。
func buildTLSConfig(cfg *Config) (*tls.Config, error) {
	switch cfg.TLS.Mode {
	case TLSModeOff:
		return nil, nil
	case TLSModeFiles:
		cert, err := tls.LoadX509KeyPair(cfg.TLS.CertFile, cfg.TLS.KeyFile)
		if err != nil {
			return nil, fmt.Errorf("加载证书失败: %w", err)
		}
		return &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS12}, nil
	case TLSModeAutocert:
		m := &autocert.Manager{
			Prompt:     autocert.AcceptTOS,
			HostPolicy: autocert.HostWhitelist(cfg.TLS.Hosts...),
			Cache:      autocert.DirCache(cfg.TLS.CacheDir),
		}
		tc := m.TLSConfig()
		tc.MinVersion = tls.VersionTLS12
		return tc, nil
	default:
		return nil, fmt.Errorf("未知 TLS 模式 %q", cfg.TLS.Mode)
	}
}
