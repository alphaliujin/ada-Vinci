package main

import (
	"bufio"
	"context"
	"encoding/base64"
	"errors"
	"mime"
	"net"
	"net/smtp"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// mailTestToken 模拟轮换时传入邮件正文的新 admin token（64 位十六进制）。
const mailTestToken = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

// writeMailPasswordFileForTest 在独立临时目录写入 SMTP 密码文件并固定权限。
func writeMailPasswordFileForTest(t *testing.T, content string, perm os.FileMode) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "smtp-password")
	if err := os.WriteFile(path, []byte(content), perm); err != nil {
		t.Fatalf("写入测试密码文件: %v", err)
	}
	// os.WriteFile 受 umask 影响，显式 chmod 以固定权限。
	if err := os.Chmod(path, perm); err != nil {
		t.Fatalf("chmod 测试密码文件: %v", err)
	}
	return path
}

// mailConfigForTest 返回除密码文件外字段齐全的 MailConfig。
func mailConfigForTest(passwordFile string) MailConfig {
	return MailConfig{
		SMTPHost:     "smtp.example.com",
		SMTPPort:     465,
		Username:     "mailer@example.com",
		PasswordFile: passwordFile,
		From:         "relay@example.com",
		To:           "admin@example.com",
	}
}

func TestBuildMailMessage(t *testing.T) {
	const (
		from    = "relay@example.com"
		to      = "admin@example.com"
		subject = "ada-relay 管理员令牌"
	)
	now := time.Date(2026, 12, 10, 9, 30, 0, 0, time.FixedZone("CST", 8*60*60))
	body := "你的 ada-relay 管理员令牌：\r\n\r\n" + mailTestToken + "\r\n"
	msg := string(buildMailMessage(from, to, subject, body, now))

	if !strings.HasPrefix(msg, "From: "+from+"\r\n") {
		t.Fatalf("消息应以 From 头开始，实际:\n%s", msg)
	}
	for _, header := range []string{
		"To: " + to + "\r\n",
		"Date: Thu, 10 Dec 2026 09:30:00 +0800\r\n",
		"MIME-Version: 1.0\r\n",
		"Content-Type: text/plain; charset=UTF-8\r\n",
		"Content-Transfer-Encoding: 8bit\r\n",
	} {
		if !strings.Contains(msg, header) {
			t.Fatalf("消息缺少头部 %q:\n%s", header, msg)
		}
	}

	sep := strings.Index(msg, "\r\n\r\n")
	if sep < 0 {
		t.Fatalf("消息缺少头部与正文之间的空行:\n%s", msg)
	}
	headers, bodyPart := msg[:sep], msg[sep+4:]
	if strings.Contains(headers, mailTestToken) {
		t.Fatalf("token 不得出现在头部:\n%s", headers)
	}
	if !strings.Contains(bodyPart, mailTestToken) {
		t.Fatalf("正文应包含 token，实际:\n%s", bodyPart)
	}

	subjectHeader := ""
	for _, line := range strings.Split(headers, "\r\n") {
		if strings.HasPrefix(line, "Subject: ") {
			subjectHeader = strings.TrimPrefix(line, "Subject: ")
		}
	}
	if !strings.HasPrefix(subjectHeader, "=?utf-8?q?") {
		t.Fatalf("中文主题应使用 Q 编码，得到 %q", subjectHeader)
	}
	decoded, err := new(mime.WordDecoder).DecodeHeader(subjectHeader)
	if err != nil {
		t.Fatalf("解码主题头: %v", err)
	}
	if decoded != subject {
		t.Fatalf("解码主题 = %q, want %q", decoded, subject)
	}
}

func TestLoadMailSenderDisabled(t *testing.T) {
	cases := map[string]MailConfig{
		"整段缺省": {},
		"仅端口":  {SMTPPort: 465},
	}
	for name, cfg := range cases {
		t.Run(name, func(t *testing.T) {
			sender, err := loadMailSender(cfg)
			if err != nil {
				t.Fatalf("loadMailSender: %v", err)
			}
			if sender != nil {
				t.Fatalf("SMTPHost 为空时应返回 nil sender，得到 %T", sender)
			}
		})
	}
}

func TestLoadMailSenderPasswordFilePerms(t *testing.T) {
	path := writeMailPasswordFileForTest(t, "smtp-secret\n", 0o644)
	_, err := loadMailSender(mailConfigForTest(path))
	if err == nil {
		t.Fatal("权限 0644 的 SMTP 密码文件应被拒绝")
	}
	if strings.Contains(err.Error(), "smtp-secret") {
		t.Fatalf("错误信息不得包含 SMTP 密码: %v", err)
	}
}

func TestLoadMailSenderReadsPassword(t *testing.T) {
	path := writeMailPasswordFileForTest(t, "  smtp-secret\n\n", 0o600)
	got, err := loadMailSender(mailConfigForTest(path))
	if err != nil {
		t.Fatalf("loadMailSender: %v", err)
	}
	sender, ok := got.(*smtpSender)
	if !ok {
		t.Fatalf("loadMailSender 返回 %T, want *smtpSender", got)
	}
	want := smtpMailConfig{
		host:     "smtp.example.com",
		port:     465,
		username: "mailer@example.com",
		password: "smtp-secret",
		from:     "relay@example.com",
		to:       "admin@example.com",
	}
	if sender.cfg != want {
		t.Fatalf("sender.cfg = %+v, want %+v（密码应去除首尾空白）", sender.cfg, want)
	}
	if sender.dial != nil {
		t.Fatal("生产 sender 的 dial 应为 nil（使用 TLS dialer）")
	}
}

func TestLoadMailSenderRejectsEmptyPassword(t *testing.T) {
	path := writeMailPasswordFileForTest(t, " \n\t\r\n", 0o600)
	if _, err := loadMailSender(mailConfigForTest(path)); err == nil {
		t.Fatal("空白内容的 SMTP 密码文件应报错")
	}
}

// fakeSMTPServer 是单连接的假 SMTP 服务器：按行读取命令并返回固定响应，
// DATA 后收集正文直到单独的 "." 行。记录 AUTH/MAIL FROM/RCPT TO/DATA 内容。
type fakeSMTPServer struct {
	ln       net.Listener
	failAuth bool
	done     chan struct{}

	auth     string
	mailFrom string
	rcptTo   string
	data     string
	commands []string
}

func startFakeSMTPServer(t *testing.T, failAuth bool) *fakeSMTPServer {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("启动假 SMTP 服务器: %v", err)
	}
	s := &fakeSMTPServer{ln: ln, failAuth: failAuth, done: make(chan struct{})}
	go s.serve()
	t.Cleanup(func() { ln.Close() })
	return s
}

// dial 是注入 smtpSender.dial 的测试拨号器；serverName 用 127.0.0.1，
// 使 net/smtp 的 PlainAuth 允许在回环明文连接上发送凭据。
func (s *fakeSMTPServer) dial(ctx context.Context) (*smtp.Client, error) {
	var d net.Dialer
	conn, err := d.DialContext(ctx, "tcp", s.ln.Addr().String())
	if err != nil {
		return nil, err
	}
	client, err := smtp.NewClient(conn, "127.0.0.1")
	if err != nil {
		conn.Close()
		return nil, err
	}
	return client, nil
}

// wait 等待服务端处理完连接；超时视为测试失败，避免悬挂。
func (s *fakeSMTPServer) wait(t *testing.T) {
	t.Helper()
	select {
	case <-s.done:
	case <-time.After(5 * time.Second):
		t.Fatal("假 SMTP 服务器在 5 秒内未结束")
	}
}

func (s *fakeSMTPServer) serve() {
	defer close(s.done)
	conn, err := s.ln.Accept()
	if err != nil {
		return
	}
	defer conn.Close()

	br := bufio.NewReader(conn)
	bw := bufio.NewWriter(conn)
	write := func(line string) {
		bw.WriteString(line + "\r\n")
		bw.Flush()
	}
	write("220 fake ESMTP ready")

	var data strings.Builder
	inData := false
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			return
		}
		line = strings.TrimRight(line, "\r\n")
		if inData {
			if line == "." {
				inData = false
				s.data = data.String()
				write("250 2.0.0 Ok: queued")
				continue
			}
			// 还原 DotWriter 对行首 "." 的转义。
			if strings.HasPrefix(line, "..") {
				line = line[1:]
			}
			data.WriteString(line + "\n")
			continue
		}
		s.commands = append(s.commands, line)
		cmd, rest, _ := strings.Cut(line, " ")
		switch strings.ToUpper(cmd) {
		case "EHLO", "HELO":
			bw.WriteString("250-fake ESMTP\r\n250-AUTH PLAIN\r\n250 HELP\r\n")
			bw.Flush()
		case "AUTH":
			s.auth = rest
			if s.failAuth {
				// 模拟异常/恶意服务器在 535 响应里回显密码，验证客户端掩码。
				write("535 5.7.8 Authentication failed for password " + authPasswordFromCommand(rest))
			} else {
				write("235 2.7.0 Authentication successful")
			}
		case "MAIL":
			s.mailFrom = rest
			write("250 2.1.0 Ok")
		case "RCPT":
			s.rcptTo = rest
			write("250 2.1.5 Ok")
		case "DATA":
			inData = true
			write("354 End data with <CR><LF>.<CR><LF>")
		case "*":
			// net/smtp 在 AUTH 失败后会发送 "*" 中止认证。
			write("501 5.5.4 Syntax error")
		case "QUIT":
			write("221 2.0.0 Bye")
			return
		default:
			write("500 5.5.1 Unrecognized command")
		}
	}
}

// authPasswordFromCommand 从 "PLAIN <base64>" 中解出密码，供假服务器回显。
func authPasswordFromCommand(cmd string) string {
	fields := strings.Fields(cmd)
	if len(fields) != 2 {
		return ""
	}
	raw, err := base64.StdEncoding.DecodeString(fields[1])
	if err != nil {
		return ""
	}
	chunks := strings.Split(string(raw), "\x00")
	if len(chunks) != 3 {
		return ""
	}
	return chunks[2]
}

func TestSMTPSenderDelivers(t *testing.T) {
	const (
		user     = "mailer@example.com"
		password = "s3cret-smtp-pass"
		from     = "relay@example.com"
		to       = "admin@example.com"
	)
	srv := startFakeSMTPServer(t, false)
	sender := &smtpSender{
		cfg: smtpMailConfig{
			host:     "127.0.0.1",
			port:     587,
			username: user,
			password: password,
			from:     from,
			to:       to,
		},
		dial: srv.dial,
	}
	body := "你的 ada-relay 管理员令牌：\r\n\r\n" + mailTestToken + "\r\n"
	if err := sender.send(context.Background(), "ada-relay 管理员令牌", body); err != nil {
		t.Fatalf("send: %v", err)
	}
	srv.wait(t)

	verbs := make([]string, 0, len(srv.commands))
	for _, line := range srv.commands {
		verb, _, _ := strings.Cut(line, " ")
		verbs = append(verbs, strings.ToUpper(verb))
	}
	if got, want := strings.Join(verbs, ","), "EHLO,AUTH,MAIL,RCPT,DATA,QUIT"; got != want {
		t.Fatalf("SMTP 命令序列 = %s, want %s", got, want)
	}

	fields := strings.Fields(srv.auth)
	if len(fields) != 2 || fields[0] != "PLAIN" {
		t.Fatalf("AUTH 命令 = %q, want \"PLAIN <base64>\"", srv.auth)
	}
	rawAuth, err := base64.StdEncoding.DecodeString(fields[1])
	if err != nil {
		t.Fatalf("解码 AUTH PLAIN 凭据: %v", err)
	}
	if want := "\x00" + user + "\x00" + password; string(rawAuth) != want {
		t.Fatalf("AUTH PLAIN 凭据 = %q, want %q", string(rawAuth), want)
	}
	if want := "FROM:<" + from + ">"; srv.mailFrom != want {
		t.Fatalf("MAIL 命令 = %q, want %q", srv.mailFrom, want)
	}
	if want := "TO:<" + to + ">"; srv.rcptTo != want {
		t.Fatalf("RCPT 命令 = %q, want %q", srv.rcptTo, want)
	}
	for _, want := range []string{
		"From: " + from,
		"To: " + to,
		"Subject: =?utf-8?q?",
		"Content-Transfer-Encoding: 8bit",
		mailTestToken,
	} {
		if !strings.Contains(srv.data, want) {
			t.Fatalf("DATA 内容缺少 %q，实际:\n%s", want, srv.data)
		}
	}
	if strings.Contains(srv.data, password) {
		t.Fatal("邮件内容不得包含 SMTP 密码")
	}
}

func TestSMTPSenderAuthFailure(t *testing.T) {
	const password = "wrong-smtp-password"
	srv := startFakeSMTPServer(t, true)
	sender := &smtpSender{
		cfg: smtpMailConfig{
			host:     "127.0.0.1",
			port:     587,
			username: "mailer@example.com",
			password: password,
			from:     "relay@example.com",
			to:       "admin@example.com",
		},
		dial: srv.dial,
	}
	err := sender.send(context.Background(), "ada-relay 管理员令牌", mailTestToken)
	if err == nil {
		t.Fatal("服务器拒绝认证时 send 应返回错误")
	}
	if strings.Contains(err.Error(), password) {
		t.Fatalf("错误信息不得包含 SMTP 密码: %v", err)
	}
	if !strings.Contains(err.Error(), "[REDACTED]") {
		t.Fatalf("服务器回显密码时应掩码，实际: %v", err)
	}
	// 错误链也不能取回含明文密码的内层错误。
	for e := err; e != nil; e = errors.Unwrap(e) {
		if strings.Contains(e.Error(), password) {
			t.Fatalf("错误链中不得包含 SMTP 密码: %v", e)
		}
	}
	srv.wait(t)
	if srv.mailFrom != "" {
		t.Fatalf("认证失败后不应发送 MAIL，得到 %q", srv.mailFrom)
	}
}
