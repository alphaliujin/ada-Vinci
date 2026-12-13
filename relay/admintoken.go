package main

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"unicode"
)

// admin token 文件模式：启动时读取（缺失则生成），轮换时原子落盘。
// 静态模式（path 为空）只读，不支持轮换。

type adminTokenStore struct {
	path  string
	mu    sync.RWMutex
	token string
}

// newStaticAdminTokenStore 构造静态只读 store（auth.admin_token 模式）。
func newStaticAdminTokenStore(token string) *adminTokenStore {
	return &adminTokenStore{token: token}
}

// loadAdminTokenStore 按配置加载 token：
// AdminTokenFile 为空时返回静态 store；文件存在则读取校验，缺失则生成并以 0600 创建。
func loadAdminTokenStore(auth AuthConfig) (*adminTokenStore, error) {
	if auth.AdminTokenFile == "" {
		return newStaticAdminTokenStore(auth.AdminToken), nil
	}
	token, err := readAdminTokenFile(auth.AdminTokenFile)
	if errors.Is(err, os.ErrNotExist) {
		token, err = generateAdminToken()
		if err != nil {
			return nil, err
		}
		if err := writeAdminTokenFile(auth.AdminTokenFile, token); err != nil {
			return nil, err
		}
	} else if err != nil {
		return nil, err
	}
	return &adminTokenStore{path: auth.AdminTokenFile, token: token}, nil
}

// readAdminTokenFile 读取并校验 token 文件；文件不存在时返回 os.ErrNotExist。
// 权限过宽（group/other 任一位置可访问）、空值、过短或含控制字符均拒绝。
func readAdminTokenFile(path string) (string, error) {
	st, err := os.Stat(path)
	if err != nil {
		return "", err
	}
	// Windows 的 os.Stat 不提供 POSIX 权限位，跳过该检查（与配置文件一致）。
	if runtime.GOOS != "windows" && st.Mode().Perm()&0o077 != 0 {
		return "", fmt.Errorf("admin token 文件 %s 权限过宽（%04o）：请执行 chmod 600 %s",
			path, st.Mode().Perm(), path)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return "", fmt.Errorf("读取 admin token 文件 %s: %w", path, err)
	}
	token := strings.TrimSpace(string(raw))
	if err := validateAdminToken(token); err != nil {
		return "", fmt.Errorf("admin token 文件 %s: %w", path, err)
	}
	return token, nil
}

// validateAdminToken 拒绝空值、过短值与含控制字符的值；错误信息不含 token 内容。
func validateAdminToken(token string) error {
	if token == "" {
		return errors.New("admin token 为空")
	}
	if len(token) < minTokenLen {
		return fmt.Errorf("admin token 长度 %d，至少需要 %d", len(token), minTokenLen)
	}
	for _, r := range token {
		if unicode.IsControl(r) {
			return errors.New("admin token 含控制字符")
		}
	}
	if containsPlaceholder(token) {
		return errors.New("admin token 含示例占位符，请替换为真实 token")
	}
	return nil
}

// generateAdminToken 生成 32 字节 crypto/rand 随机数的 64 位十六进制。
func generateAdminToken() (string, error) {
	buf := make([]byte, 32)
	if _, err := rand.Read(buf); err != nil {
		return "", fmt.Errorf("生成 admin token: %w", err)
	}
	return hex.EncodeToString(buf), nil
}

// writeAdminTokenFile 原子写入：同目录临时文件（0600）→ Sync → Rename。
func writeAdminTokenFile(path, token string) error {
	tmp, err := os.CreateTemp(filepath.Dir(path), ".admin-token-*")
	if err != nil {
		return fmt.Errorf("创建 admin token 临时文件: %w", err)
	}
	tmpName := tmp.Name()
	// Rename 成功后临时路径已不存在，Remove 无害；失败路径借此清理。
	defer os.Remove(tmpName)
	if err := tmp.Chmod(0o600); err != nil {
		tmp.Close()
		return fmt.Errorf("设置 admin token 临时文件权限: %w", err)
	}
	if _, err := tmp.WriteString(token); err != nil {
		tmp.Close()
		return fmt.Errorf("写入 admin token 临时文件: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		tmp.Close()
		return fmt.Errorf("同步 admin token 临时文件: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("关闭 admin token 临时文件: %w", err)
	}
	if err := os.Rename(tmpName, path); err != nil {
		return fmt.Errorf("替换 admin token 文件 %s: %w", path, err)
	}
	// Rename 已成功，尽力 fsync 目录让目录项本身落盘；失败忽略：
	// 此时磁盘与内存已一致，向上报错反而会造成状态不同步，且部分平台不支持目录 Sync。
	if dir, err := os.Open(filepath.Dir(path)); err == nil {
		_ = dir.Sync()
		_ = dir.Close()
	}
	return nil
}

// current 返回内存中的当前 token。
func (s *adminTokenStore) current() string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.token
}

// rotate 校验候选值后原子落盘并更新内存；任何失败都不改变内存中的当前值。
func (s *adminTokenStore) rotate(token string) error {
	if s.path == "" {
		return errors.New("静态 admin token 不支持轮换")
	}
	if err := validateAdminToken(token); err != nil {
		return err
	}
	// 持写锁串行化落盘与内存更新，避免并发轮换时内存与磁盘不一致。
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := writeAdminTokenFile(s.path, token); err != nil {
		return err
	}
	s.token = token
	return nil
}
