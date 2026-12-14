package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/mail"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"unicode"
)

// settings 文件的格式版本：v2 保存完整 SMTP 配置，v1（仅 from/to）仍可读。
const (
	mailSettingsVersion       = 2
	mailSettingsLegacyVersion = 1
)

// errMailNotConfigured 表示邮件发送配置不完整（轮换/测试接口据此返回 503）。
var errMailNotConfigured = errors.New("mail not configured")

// errInvalidMailSettings 标记 save 的输入校验失败（API 据此返回 400 而非 500）。
var errInvalidMailSettings = errors.New("invalid mail settings")

// mailSettingsRequest 是保存完整 SMTP 配置的请求；Password 为空表示保持原密码。
type mailSettingsRequest struct {
	SMTPHost string `json:"smtp_host"`
	SMTPPort int    `json:"smtp_port"`
	Username string `json:"username"`
	Password string `json:"password"`
	From     string `json:"from"`
	To       string `json:"to"`
}

// mailSettingsFile 是 mail.settings_file 的 JSON 结构（0600）。
type mailSettingsFile struct {
	Version  int    `json:"version"`
	SMTPHost string `json:"smtp_host,omitempty"`
	SMTPPort int    `json:"smtp_port,omitempty"`
	Username string `json:"username,omitempty"`
	Password string `json:"password,omitempty"`
	From     string `json:"from"`
	To       string `json:"to"`
}

// mailSnapshot 是管理页可见的邮件配置摘要；不含密码，只暴露是否已设置。
type mailSnapshot struct {
	SMTPHost    string `json:"smtp_host"`
	SMTPPort    int    `json:"smtp_port"`
	Username    string `json:"username"`
	From        string `json:"from"`
	To          string `json:"to"`
	PasswordSet bool   `json:"password_set"`
	Configured  bool   `json:"configured"`
}

// mailSettingsStore 保存 Web 可修改的 SMTP 配置与发件/收件地址；保存原子落盘后才更新内存。
// factory 构造真实发信器（测试可注入），sender 仅在配置完整时非 nil。
type mailSettingsStore struct {
	path string

	factory func(smtpMailConfig) mailSender

	mu     sync.RWMutex
	from   string
	to     string
	smtp   smtpMailConfig
	sender mailSender
}

// normalizeMailAddress 用 net/mail.ParseAddress 解析地址，只返回纯地址
// （显示名被剥离）。空值、含控制字符与解析失败均报错。
func normalizeMailAddress(s string) (string, error) {
	if strings.TrimSpace(s) == "" {
		return "", errors.New("邮箱地址为空")
	}
	for _, r := range s {
		if unicode.IsControl(r) {
			return "", fmt.Errorf("邮箱地址 %q 含控制字符", s)
		}
	}
	addr, err := mail.ParseAddress(s)
	if err != nil {
		return "", fmt.Errorf("非法邮箱地址 %q: %w", s, err)
	}
	return addr.Address, nil
}

// normalizeOptionalMailAddress 允许空值（表示尚未配置），非空时按正规邮箱校验。
func normalizeOptionalMailAddress(s string) (string, error) {
	if s == "" {
		return "", nil
	}
	return normalizeMailAddress(s)
}

// normalizeSMTPHost 去首尾空白；空值允许（表示尚未配置），非空时拒绝空白与控制字符。
func normalizeSMTPHost(s string) (string, error) {
	s = strings.TrimSpace(s)
	if s == "" {
		return "", nil
	}
	for _, r := range s {
		if unicode.IsSpace(r) || unicode.IsControl(r) {
			return "", fmt.Errorf("SMTP 主机 %q 含空白或控制字符", s)
		}
	}
	return s, nil
}

// normalizeSMTPUsername 去首尾空白；空值允许（表示尚未配置），非空时拒绝控制字符。
func normalizeSMTPUsername(s string) (string, error) {
	s = strings.TrimSpace(s)
	if s == "" {
		return "", nil
	}
	for _, r := range s {
		if unicode.IsControl(r) {
			return "", fmt.Errorf("SMTP 用户名 %q 含控制字符", s)
		}
	}
	return s, nil
}

// validateSMTPPort 校验端口：0 表示未配置，合法值仅 465（隐式 TLS）与 587（STARTTLS）。
func validateSMTPPort(p int) error {
	switch p {
	case 0, 465, 587:
		return nil
	default:
		return fmt.Errorf("SMTP 端口只能是 465（隐式 TLS）或 587（STARTTLS），得到 %d", p)
	}
}

// resolveMailPassword 解析 SMTP 密码：settings 文件中的非空密码优先；否则读取
// fallback.PasswordFile（配置了但缺失/为空/权限过宽即报错）；都没有则返回空。
func resolveMailPassword(filePassword string, fallback MailConfig) (string, error) {
	if filePassword != "" {
		return filePassword, nil
	}
	if fallback.PasswordFile != "" {
		return readPasswordFile(fallback.PasswordFile)
	}
	return "", nil
}

// loadMailSettings 加载邮件设置：文件存在则校验权限（非 Windows 上不宽于
// 0600）并按版本解析；文件缺失则 from/to 使用 yaml 回退值，且不创建文件。
// SMTP 字段逐字段合并（文件非空值优先，否则回退 yaml），密码按
// resolveMailPassword 的顺序解析。from/to 允许为空（degraded），仅当
// host/port/username/password/from/to 全部齐备时构造 sender 并视为就绪。
func loadMailSettings(path string, fallback MailConfig) (*mailSettingsStore, error) {
	st := &mailSettingsStore{path: path, factory: newSMTPSender}

	var f mailSettingsFile
	info, err := os.Stat(path)
	switch {
	case errors.Is(err, os.ErrNotExist):
		// 文件缺失：from/to 回退 yaml（允许为空），SMTP 字段全空后逐字段合并。
		f.From, f.To = fallback.From, fallback.To
	case err != nil:
		return nil, fmt.Errorf("读取邮件设置文件 %s: %w", path, err)
	default:
		// Windows 的 os.Stat 不提供 POSIX 权限位，跳过该检查（与配置文件一致）。
		if runtime.GOOS != "windows" && info.Mode().Perm()&0o077 != 0 {
			return nil, fmt.Errorf("邮件设置文件 %s 权限过宽（%04o）：请执行 chmod 600 %s",
				path, info.Mode().Perm(), path)
		}
		raw, err := os.ReadFile(path)
		if err != nil {
			return nil, fmt.Errorf("读取邮件设置文件 %s: %w", path, err)
		}
		if err := json.Unmarshal(raw, &f); err != nil {
			return nil, fmt.Errorf("解析邮件设置文件 %s: %w", path, err)
		}
		switch f.Version {
		case mailSettingsLegacyVersion:
			// v1 只有 from/to；清除可能多出的 SMTP 字段，统一回退 yaml。
			f.SMTPHost, f.SMTPPort, f.Username, f.Password = "", 0, "", ""
		case mailSettingsVersion:
		default:
			return nil, fmt.Errorf("邮件设置文件 %s 版本 %d 不受支持（需要 %d）",
				path, f.Version, mailSettingsVersion)
		}
	}

	host := f.SMTPHost
	if host == "" {
		host = fallback.SMTPHost
	}
	port := f.SMTPPort
	if port == 0 {
		port = fallback.SMTPPort
	}
	username := f.Username
	if username == "" {
		username = fallback.Username
	}

	password, err := resolveMailPassword(f.Password, fallback)
	if err != nil {
		return nil, err
	}

	host, err = normalizeSMTPHost(host)
	if err != nil {
		return nil, fmt.Errorf("邮件设置 smtp_host: %w", err)
	}
	if err := validateSMTPPort(port); err != nil {
		return nil, fmt.Errorf("邮件设置 smtp_port: %w", err)
	}
	username, err = normalizeSMTPUsername(username)
	if err != nil {
		return nil, fmt.Errorf("邮件设置 username: %w", err)
	}
	from, err := normalizeOptionalMailAddress(f.From)
	if err != nil {
		return nil, fmt.Errorf("邮件设置 from: %w", err)
	}
	to, err := normalizeOptionalMailAddress(f.To)
	if err != nil {
		return nil, fmt.Errorf("邮件设置 to: %w", err)
	}

	st.from, st.to = from, to
	st.smtp = smtpMailConfig{host: host, port: port, username: username, password: password}
	if st.configuredLocked() {
		st.sender = st.factory(st.smtp)
	}
	return st, nil
}

// configuredLocked 判定发送是否就绪（调用方需持锁）：SMTP 四要素齐全且
// from/to 非空，与 mailer() 的可用判定一致。
func (s *mailSettingsStore) configuredLocked() bool {
	return s.smtp.host != "" &&
		(s.smtp.port == 465 || s.smtp.port == 587) &&
		s.smtp.username != "" && s.smtp.password != "" &&
		s.from != "" && s.to != ""
}

// current 返回当前发件/收件地址。
func (s *mailSettingsStore) current() (from, to string) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.from, s.to
}

// snapshot 返回管理页可见的配置摘要（不含密码）。
func (s *mailSettingsStore) snapshot() mailSnapshot {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.snapshotLocked()
}

// snapshotLocked 构造配置摘要（调用方需持锁）。
func (s *mailSettingsStore) snapshotLocked() mailSnapshot {
	return mailSnapshot{
		SMTPHost:    s.smtp.host,
		SMTPPort:    s.smtp.port,
		Username:    s.smtp.username,
		From:        s.from,
		To:          s.to,
		PasswordSet: s.smtp.password != "",
		Configured:  s.configuredLocked(),
	}
}

// mailer 返回当前 sender 与发件/收件地址；未就绪时返回 errMailNotConfigured。
func (s *mailSettingsStore) mailer() (mailSender, string, string, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if !s.configuredLocked() || s.sender == nil {
		return nil, "", "", errMailNotConfigured
	}
	return s.sender, s.from, s.to, nil
}

// resolveMailer 返回当前生效的发信器与发件/默认收件地址。
// 轮换、测试与令牌邮件都经此解析，确保共用同一份 SMTP 配置和发件人；
// 测试注入的 ServerDeps.Mail 仅覆盖发信器，from/to 仍来自邮件设置。
func (s *Server) resolveMailer() (mailSender, string, string, error) {
	if s.mailSettings == nil {
		return nil, "", "", errMailNotConfigured
	}
	if s.mail != nil {
		from, to := s.mailSettings.current()
		return s.mail, from, to, nil
	}
	return s.mailSettings.mailer()
}

// save 校验完整 SMTP 配置并原子落盘；落盘成功后才更新内存并重建 sender，
// 失败时内存保持旧值。Password 为空表示沿用当前密码（非空则原样替换）。
// 校验失败返回包装 errInvalidMailSettings 的错误，落盘失败原样返回。
func (s *mailSettingsStore) save(req mailSettingsRequest) (mailSnapshot, error) {
	if s.path == "" {
		return mailSnapshot{}, fmt.Errorf("%w: 邮件设置文件未配置", errInvalidMailSettings)
	}
	host, err := normalizeSMTPHost(req.SMTPHost)
	if err != nil {
		return mailSnapshot{}, fmt.Errorf("%w: smtp_host: %v", errInvalidMailSettings, err)
	}
	if host == "" {
		return mailSnapshot{}, fmt.Errorf("%w: smtp_host 不能为空", errInvalidMailSettings)
	}
	if err := validateSMTPPort(req.SMTPPort); err != nil {
		return mailSnapshot{}, fmt.Errorf("%w: smtp_port: %v", errInvalidMailSettings, err)
	}
	if req.SMTPPort == 0 {
		return mailSnapshot{}, fmt.Errorf("%w: smtp_port 不能为空", errInvalidMailSettings)
	}
	username, err := normalizeSMTPUsername(req.Username)
	if err != nil {
		return mailSnapshot{}, fmt.Errorf("%w: username: %v", errInvalidMailSettings, err)
	}
	if username == "" {
		return mailSnapshot{}, fmt.Errorf("%w: username 不能为空", errInvalidMailSettings)
	}
	from, err := normalizeMailAddress(req.From)
	if err != nil {
		return mailSnapshot{}, fmt.Errorf("%w: from: %v", errInvalidMailSettings, err)
	}
	to, err := normalizeMailAddress(req.To)
	if err != nil {
		return mailSnapshot{}, fmt.Errorf("%w: to: %v", errInvalidMailSettings, err)
	}

	// 持写锁串行化「沿用当前密码」读取、落盘与内存更新：并发保存时以提交时刻的
	// 当前密码为准（空密码沿用），避免较早开始、较晚提交的保存用陈旧密码覆盖。
	s.mu.Lock()
	defer s.mu.Unlock()

	// 空密码沿用当前密码；非空密码原样替换（不 trim，保留空格/特殊字符）。
	password := s.smtp.password
	if req.Password != "" {
		password = req.Password
	}
	raw, err := json.Marshal(mailSettingsFile{
		Version:  mailSettingsVersion,
		SMTPHost: host,
		SMTPPort: req.SMTPPort,
		Username: username,
		Password: password,
		From:     from,
		To:       to,
	})
	if err != nil {
		return mailSnapshot{}, fmt.Errorf("序列化邮件设置: %w", err)
	}
	if err := writeMailSettingsFile(s.path, raw); err != nil {
		return mailSnapshot{}, err
	}
	s.from, s.to = from, to
	s.smtp = smtpMailConfig{host: host, port: req.SMTPPort, username: username, password: password}
	if s.configuredLocked() {
		s.sender = s.factory(s.smtp)
	} else {
		s.sender = nil
	}
	return s.snapshotLocked(), nil
}

// writeMailSettingsFile 原子写入：同目录临时文件（0600）→ Sync → Rename。
func writeMailSettingsFile(path string, data []byte) error {
	tmp, err := os.CreateTemp(filepath.Dir(path), ".mail-settings-*")
	if err != nil {
		return fmt.Errorf("创建邮件设置临时文件: %w", err)
	}
	tmpName := tmp.Name()
	// Rename 成功后临时路径已不存在，Remove 无害；失败路径借此清理。
	defer os.Remove(tmpName)
	if err := tmp.Chmod(0o600); err != nil {
		tmp.Close()
		return fmt.Errorf("设置邮件设置临时文件权限: %w", err)
	}
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		return fmt.Errorf("写入邮件设置临时文件: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		tmp.Close()
		return fmt.Errorf("同步邮件设置临时文件: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("关闭邮件设置临时文件: %w", err)
	}
	if err := os.Rename(tmpName, path); err != nil {
		return fmt.Errorf("替换邮件设置文件 %s: %w", path, err)
	}
	// Rename 已成功，尽力 fsync 目录让目录项本身落盘；失败忽略：
	// 此时磁盘与内存已一致，向上报错反而会造成状态不同步，且部分平台不支持目录 Sync。
	if dir, err := os.Open(filepath.Dir(path)); err == nil {
		_ = dir.Sync()
		_ = dir.Close()
	}
	return nil
}
