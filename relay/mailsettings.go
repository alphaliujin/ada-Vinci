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

// mailSettingsVersion 是 settings 文件的格式版本；不匹配即拒绝启动。
const mailSettingsVersion = 1

// mailSettingsFile 是 mail.settings_file 的 JSON 结构（0600）。
type mailSettingsFile struct {
	Version int    `json:"version"`
	From    string `json:"from"`
	To      string `json:"to"`
}

// mailSettingsStore 保存 Web 可修改的发件/收件地址；保存原子落盘后才更新内存。
type mailSettingsStore struct {
	path string

	mu   sync.RWMutex
	from string
	to   string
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

// loadMailSettings 加载邮件设置：文件存在则校验权限（非 Windows 上不宽于
// 0600）并解析；文件缺失则使用经规范化的 yaml 回退值，且不创建文件。
func loadMailSettings(path, fallbackFrom, fallbackTo string) (*mailSettingsStore, error) {
	st, err := os.Stat(path)
	if errors.Is(err, os.ErrNotExist) {
		from, ferr := normalizeMailAddress(fallbackFrom)
		if ferr != nil {
			return nil, fmt.Errorf("mail.from: %w", ferr)
		}
		to, terr := normalizeMailAddress(fallbackTo)
		if terr != nil {
			return nil, fmt.Errorf("mail.to: %w", terr)
		}
		return &mailSettingsStore{path: path, from: from, to: to}, nil
	}
	if err != nil {
		return nil, fmt.Errorf("读取邮件设置文件 %s: %w", path, err)
	}
	// Windows 的 os.Stat 不提供 POSIX 权限位，跳过该检查（与配置文件一致）。
	if runtime.GOOS != "windows" && st.Mode().Perm()&0o077 != 0 {
		return nil, fmt.Errorf("邮件设置文件 %s 权限过宽（%04o）：请执行 chmod 600 %s",
			path, st.Mode().Perm(), path)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("读取邮件设置文件 %s: %w", path, err)
	}
	var f mailSettingsFile
	if err := json.Unmarshal(raw, &f); err != nil {
		return nil, fmt.Errorf("解析邮件设置文件 %s: %w", path, err)
	}
	if f.Version != mailSettingsVersion {
		return nil, fmt.Errorf("邮件设置文件 %s 版本 %d 不受支持（需要 %d）",
			path, f.Version, mailSettingsVersion)
	}
	from, err := normalizeMailAddress(f.From)
	if err != nil {
		return nil, fmt.Errorf("邮件设置文件 %s 的 from: %w", path, err)
	}
	to, err := normalizeMailAddress(f.To)
	if err != nil {
		return nil, fmt.Errorf("邮件设置文件 %s 的 to: %w", path, err)
	}
	return &mailSettingsStore{path: path, from: from, to: to}, nil
}

// current 返回当前发件/收件地址。
func (s *mailSettingsStore) current() (from, to string) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.from, s.to
}

// save 规范化后原子落盘（临时文件 + rename + 尽力目录 fsync）；
// 落盘成功后才更新内存，失败时内存保持旧值。
func (s *mailSettingsStore) save(from, to string) error {
	if s.path == "" {
		return errors.New("邮件设置文件未配置")
	}
	nf, err := normalizeMailAddress(from)
	if err != nil {
		return fmt.Errorf("from: %w", err)
	}
	nt, err := normalizeMailAddress(to)
	if err != nil {
		return fmt.Errorf("to: %w", err)
	}
	raw, err := json.Marshal(mailSettingsFile{Version: mailSettingsVersion, From: nf, To: nt})
	if err != nil {
		return fmt.Errorf("序列化邮件设置: %w", err)
	}
	// 持写锁串行化落盘与内存更新，避免并发保存时内存与磁盘不一致。
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := writeMailSettingsFile(s.path, raw); err != nil {
		return err
	}
	s.from, s.to = nf, nt
	return nil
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
