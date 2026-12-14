package main

import (
	"context"
	"crypto/tls"
	"fmt"
	"mime"
	"net"
	"net/smtp"
	"os"
	"runtime"
	"strconv"
	"strings"
	"time"
)

// SMTP 超时：连接（TCP + TLS 握手）10 秒，整体会话 20 秒。
const (
	mailDialTimeout  = 10 * time.Second
	mailTotalTimeout = 20 * time.Second
)

// mailSender 是管理面所有邮件（轮换、测试、令牌发送）依赖的发送抽象，便于测试注入。
// from/to 由调用方（当前邮件设置）传入，不固化在 SMTP 配置中。
type mailSender interface {
	send(ctx context.Context, from, to, subject, body string) error
}

// smtpMailConfig 是发信器内部的 SMTP 配置（密码已读出）；由邮件设置 store 构造。
type smtpMailConfig struct {
	host     string
	port     int
	username string
	password string
}

// smtpSender 是标准库实现；dial 为测试注入点，生产为 nil（走 TLS dialer）。
type smtpSender struct {
	cfg  smtpMailConfig
	dial func(context.Context) (*smtp.Client, error)
}

// loadMailSender 按配置构造 sender；SMTPHost 为空表示未启用邮件，返回 (nil, nil)。
// SMTP 密码从 password_file 读取（0600、非空），只保存在内存中。
func loadMailSender(mail MailConfig) (mailSender, error) {
	if mail.SMTPHost == "" {
		return nil, nil
	}
	password, err := readPasswordFile(mail.PasswordFile)
	if err != nil {
		return nil, err
	}
	return &smtpSender{cfg: smtpMailConfig{
		host:     mail.SMTPHost,
		port:     mail.SMTPPort,
		username: mail.Username,
		password: password,
	}}, nil
}

// newSMTPSender 按已解析的配置构造真实发信器（密码由调用方读入内存）。
func newSMTPSender(cfg smtpMailConfig) mailSender { return &smtpSender{cfg: cfg} }

// readPasswordFile 读取 SMTP 密码：文件须存在，非 Windows 上权限不宽于 0600；
// 内容去掉首尾空白后不得为空。错误信息不含密码内容。
func readPasswordFile(path string) (string, error) {
	st, err := os.Stat(path)
	if err != nil {
		return "", fmt.Errorf("读取 SMTP 密码文件 %s: %w", path, err)
	}
	// Windows 的 os.Stat 不提供 POSIX 权限位，跳过该检查（与配置文件一致）。
	if runtime.GOOS != "windows" && st.Mode().Perm()&0o077 != 0 {
		return "", fmt.Errorf("SMTP 密码文件 %s 权限过宽（%04o）：请执行 chmod 600 %s",
			path, st.Mode().Perm(), path)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return "", fmt.Errorf("读取 SMTP 密码文件 %s: %w", path, err)
	}
	password := strings.TrimSpace(string(raw))
	if password == "" {
		return "", fmt.Errorf("SMTP 密码文件 %s 为空", path)
	}
	return password, nil
}

// buildMailMessage 构造纯文本 UTF-8 邮件；中文主题用 Q 编码，token 只在正文。
func buildMailMessage(from, to, subject, body string, now time.Time) []byte {
	var b strings.Builder
	fmt.Fprintf(&b, "From: %s\r\n", from)
	fmt.Fprintf(&b, "To: %s\r\n", to)
	fmt.Fprintf(&b, "Subject: %s\r\n", mime.QEncoding.Encode("utf-8", subject))
	fmt.Fprintf(&b, "Date: %s\r\n", now.Format(time.RFC1123Z))
	b.WriteString("MIME-Version: 1.0\r\n")
	b.WriteString("Content-Type: text/plain; charset=UTF-8\r\n")
	b.WriteString("Content-Transfer-Encoding: 8bit\r\n")
	b.WriteString("\r\n")
	b.WriteString(body)
	return []byte(b.String())
}

// send 完成一次 SMTP 投递：AUTH → MAIL FROM → RCPT TO → DATA → 写正文 → QUIT。
// from/to 来自调用参数（当前邮件设置）；任何错误路径都会关闭连接；
// 错误文本中的密码会被掩码。
func (s *smtpSender) send(ctx context.Context, from, to, subject, body string) error {
	client, err := s.connect(ctx)
	if err != nil {
		addr := net.JoinHostPort(s.cfg.host, strconv.Itoa(s.cfg.port))
		return maskPassword(fmt.Errorf("连接 SMTP 服务器 %s: %w", addr, err), s.cfg.password)
	}
	// QUIT 失败时 net/smtp 不会关闭底层 conn，所以统一在此兜底关闭；
	// Quit 成功后再次 Close 无害。
	defer client.Close()
	if err := s.sendMessage(client, from, to, subject, body); err != nil {
		return maskPassword(err, s.cfg.password)
	}
	// DATA 已收到 250，投递已成立；QUIT 失败不影响结果。
	_ = client.Quit()
	return nil
}

// connect 使用注入的 dial（测试）或生产 TLS dialer。
func (s *smtpSender) connect(ctx context.Context) (*smtp.Client, error) {
	if s.dial != nil {
		return s.dial(ctx)
	}
	return s.dialTLS(ctx)
}

// sendMessage 在已建立的会话上完成认证与投递。
func (s *smtpSender) sendMessage(client *smtp.Client, from, to, subject, body string) error {
	auth := &autoAuth{host: s.cfg.host, username: s.cfg.username, password: s.cfg.password}
	if err := client.Auth(auth); err != nil {
		return fmt.Errorf("SMTP 认证失败: %w", err)
	}
	if err := client.Mail(from); err != nil {
		return fmt.Errorf("SMTP MAIL FROM 失败: %w", err)
	}
	if err := client.Rcpt(to); err != nil {
		return fmt.Errorf("SMTP RCPT TO 失败: %w", err)
	}
	w, err := client.Data()
	if err != nil {
		return fmt.Errorf("SMTP DATA 失败: %w", err)
	}
	if _, err := w.Write(buildMailMessage(from, to, subject, body, time.Now())); err != nil {
		w.Close()
		return fmt.Errorf("SMTP 写入邮件失败: %w", err)
	}
	if err := w.Close(); err != nil {
		return fmt.Errorf("SMTP 结束 DATA 失败: %w", err)
	}
	return nil
}

// loginAuth 实现 SMTP AUTH LOGIN（企业邮箱常仅通告该机制，标准库未内置）。
// Start 只返回机制名；Next 按内部步骤依次返回用户名、密码，不依赖挑战文本
// （各服务器提示可不同）。额外挑战返回错误，错误文本不含凭据。
type loginAuth struct {
	username string
	password string
	step     int
}

func (a *loginAuth) Start(*smtp.ServerInfo) (string, []byte, error) {
	return "LOGIN", nil, nil
}

func (a *loginAuth) Next(_ []byte, more bool) ([]byte, error) {
	if !more {
		return nil, nil
	}
	a.step++
	switch a.step {
	case 1:
		return []byte(a.username), nil
	case 2:
		return []byte(a.password), nil
	default:
		return nil, fmt.Errorf("SMTP AUTH LOGIN: 服务器发起了意外的额外挑战")
	}
}

// autoAuth 按服务器 EHLO 通告的 AUTH 机制选择认证方式：
// 含 LOGIN 时使用 loginAuth，否则回退到 smtp.PlainAuth。
type autoAuth struct {
	host     string
	username string
	password string
	auth     smtp.Auth
}

func (a *autoAuth) Start(server *smtp.ServerInfo) (string, []byte, error) {
	for _, mech := range server.Auth {
		if strings.EqualFold(mech, "LOGIN") {
			a.auth = &loginAuth{username: a.username, password: a.password}
			return a.auth.Start(server)
		}
	}
	a.auth = smtp.PlainAuth("", a.username, a.password, a.host)
	return a.auth.Start(server)
}

func (a *autoAuth) Next(fromServer []byte, more bool) ([]byte, error) {
	if a.auth == nil {
		return nil, fmt.Errorf("SMTP AUTH: 未选择认证机制（Start 未被调用）")
	}
	return a.auth.Next(fromServer, more)
}

// dialTLS 建立生产连接：465 隐式 TLS，587 STARTTLS；最低 TLS 1.2。
// 返回前给底层连接设置整体 deadline（最多 20 秒，且不晚于 ctx 截止时间）。
func (s *smtpSender) dialTLS(ctx context.Context) (*smtp.Client, error) {
	addr := net.JoinHostPort(s.cfg.host, strconv.Itoa(s.cfg.port))
	tlsCfg := &tls.Config{ServerName: s.cfg.host, MinVersion: tls.VersionTLS12}
	dialer := &net.Dialer{Timeout: mailDialTimeout}

	switch s.cfg.port {
	case 465:
		conn, err := tls.DialWithDialer(dialer, "tcp", addr, tlsCfg)
		if err != nil {
			return nil, err
		}
		if err := conn.SetDeadline(mailConnDeadline(ctx)); err != nil {
			conn.Close()
			return nil, err
		}
		client, err := smtp.NewClient(conn, s.cfg.host)
		if err != nil {
			conn.Close()
			return nil, err
		}
		return client, nil
	case 587:
		conn, err := dialer.DialContext(ctx, "tcp", addr)
		if err != nil {
			return nil, err
		}
		if err := conn.SetDeadline(mailConnDeadline(ctx)); err != nil {
			conn.Close()
			return nil, err
		}
		client, err := smtp.NewClient(conn, s.cfg.host)
		if err != nil {
			conn.Close()
			return nil, err
		}
		if err := client.StartTLS(tlsCfg); err != nil {
			client.Close()
			return nil, err
		}
		return client, nil
	default:
		return nil, fmt.Errorf("不支持的 SMTP 端口 %d（仅 465/587）", s.cfg.port)
	}
}

// mailConnDeadline 取 now+20s 与 ctx 截止时间中较早者。
func mailConnDeadline(ctx context.Context) time.Time {
	deadline := time.Now().Add(mailTotalTimeout)
	if d, ok := ctx.Deadline(); ok && d.Before(deadline) {
		deadline = d
	}
	return deadline
}

// maskPassword 返回错误文本中密码被替换为 [REDACTED] 的错误。
// 返回的 maskedError 不实现 Unwrap：内层错误可能仍含明文密码，
// 不能让 %+v 或未来的 unwrap 日志把它带出来；现有调用方也不需要 errors.Is/As。
func maskPassword(err error, password string) error {
	if err == nil || password == "" || !strings.Contains(err.Error(), password) {
		return err
	}
	return &maskedError{msg: strings.ReplaceAll(err.Error(), password, "[REDACTED]")}
}

type maskedError struct {
	msg string
}

func (e *maskedError) Error() string { return e.msg }
