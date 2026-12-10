package main

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

const (
	adminTestTokenA = "0123456789abcdef0123456789abcdef"
	adminTestTokenB = "fedcba9876543210fedcba9876543210"
)

var adminTokenHexRe = regexp.MustCompile(`^[0-9a-f]{64}$`)

// writeAdminTokenForTest 在独立临时目录写入 token 文件并强制权限位。
func writeAdminTokenForTest(t *testing.T, content string, perm os.FileMode) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "admin-token")
	if err := os.WriteFile(path, []byte(content), perm); err != nil {
		t.Fatalf("写入测试 token 文件: %v", err)
	}
	// os.WriteFile 受 umask 影响，显式 chmod 以固定权限。
	if err := os.Chmod(path, perm); err != nil {
		t.Fatalf("chmod 测试 token 文件: %v", err)
	}
	return path
}

func TestAdminTokenStoreLoadsFile(t *testing.T) {
	path := writeAdminTokenForTest(t, adminTestTokenA+"\n", 0o600)
	store, err := loadAdminTokenStore(AuthConfig{AdminTokenFile: path})
	if err != nil {
		t.Fatalf("loadAdminTokenStore: %v", err)
	}
	if got := store.current(); got != adminTestTokenA {
		t.Fatalf("current() = %q, want %q（应去掉首尾空白）", got, adminTestTokenA)
	}
	if store.path != path {
		t.Fatalf("store.path = %q, want %q", store.path, path)
	}
}

func TestAdminTokenStoreGeneratesWhenMissing(t *testing.T) {
	path := filepath.Join(t.TempDir(), "admin-token")
	store, err := loadAdminTokenStore(AuthConfig{AdminTokenFile: path})
	if err != nil {
		t.Fatalf("loadAdminTokenStore: %v", err)
	}
	token := store.current()
	if !adminTokenHexRe.MatchString(token) {
		t.Fatalf("current() = %q, want 64 位小写十六进制", token)
	}
	st, err := os.Stat(path)
	if err != nil {
		t.Fatalf("生成的 token 文件应存在: %v", err)
	}
	if perm := st.Mode().Perm(); perm != 0o600 {
		t.Fatalf("文件权限 = %04o, want 0600", perm)
	}

	// 再次加载应返回同一 token（已持久化）。
	reloaded, err := loadAdminTokenStore(AuthConfig{AdminTokenFile: path})
	if err != nil {
		t.Fatalf("重新加载: %v", err)
	}
	if got := reloaded.current(); got != token {
		t.Fatalf("重新加载后 current() = %q, want %q", got, token)
	}
}

func TestAdminTokenStoreRejectsLoosePermissions(t *testing.T) {
	path := writeAdminTokenForTest(t, adminTestTokenA+"\n", 0o644)
	if _, err := loadAdminTokenStore(AuthConfig{AdminTokenFile: path}); err == nil {
		t.Fatal("权限 0644 的 token 文件应拒绝加载")
	}
}

func TestAdminTokenStoreRotatePersists(t *testing.T) {
	path := filepath.Join(t.TempDir(), "admin-token")
	store, err := loadAdminTokenStore(AuthConfig{AdminTokenFile: path})
	if err != nil {
		t.Fatalf("loadAdminTokenStore: %v", err)
	}
	if store.current() == adminTestTokenB {
		t.Fatal("初始 token 不应恰好等于待轮换值")
	}
	if err := store.rotate(adminTestTokenB); err != nil {
		t.Fatalf("rotate: %v", err)
	}
	if got := store.current(); got != adminTestTokenB {
		t.Fatalf("rotate 后 current() = %q, want %q", got, adminTestTokenB)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("读取 token 文件: %v", err)
	}
	if got := strings.TrimSpace(string(raw)); got != adminTestTokenB {
		t.Fatalf("磁盘内容 = %q, want %q", got, adminTestTokenB)
	}
	if st, err := os.Stat(path); err != nil || st.Mode().Perm() != 0o600 {
		t.Fatalf("轮换后文件权限 = %v, want 0600", st.Mode().Perm())
	}
}

func TestAdminTokenStoreRotateStaticFails(t *testing.T) {
	store := newStaticAdminTokenStore(adminTestTokenA)
	if err := store.rotate(adminTestTokenB); err == nil {
		t.Fatal("静态 store 的 rotate 应返回错误")
	}
	if got := store.current(); got != adminTestTokenA {
		t.Fatalf("静态 store rotate 失败后 current() = %q, want %q", got, adminTestTokenA)
	}
}

func TestAdminTokenStoreRotateFailureKeepsMemory(t *testing.T) {
	path := filepath.Join(t.TempDir(), "admin-token")
	store, err := loadAdminTokenStore(AuthConfig{AdminTokenFile: path})
	if err != nil {
		t.Fatalf("loadAdminTokenStore: %v", err)
	}
	before := store.current()

	// 删除目录后原子写必然失败：内存值必须保持不变。
	if err := os.RemoveAll(filepath.Dir(path)); err != nil {
		t.Fatalf("删除目录: %v", err)
	}
	if err := store.rotate(adminTestTokenB); err == nil {
		t.Fatal("目录不存在时 rotate 应返回错误")
	}
	if got := store.current(); got != before {
		t.Fatalf("rotate 失败后 current() = %q, want %q", got, before)
	}
}

// 轮换候选必须与文件加载同规则校验；非法值不得改动内存或磁盘。
func TestAdminTokenStoreRotateRejectsInvalidToken(t *testing.T) {
	path := filepath.Join(t.TempDir(), "admin-token")
	store, err := loadAdminTokenStore(AuthConfig{AdminTokenFile: path})
	if err != nil {
		t.Fatalf("loadAdminTokenStore: %v", err)
	}
	before := store.current()
	beforeRaw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("读取 token 文件: %v", err)
	}

	cases := map[string]string{
		"空":       "",
		"过短":      "0123456789abcde",
		"含换行控制字符": adminTestTokenB + "\n",
		"含制表控制字符": adminTestTokenB + "\t",
	}
	for name, candidate := range cases {
		t.Run(name, func(t *testing.T) {
			if err := store.rotate(candidate); err == nil {
				t.Fatalf("rotate(%q) 应返回错误", candidate)
			}
			if got := store.current(); got != before {
				t.Fatalf("校验失败后 current() = %q, want %q", got, before)
			}
			afterRaw, err := os.ReadFile(path)
			if err != nil {
				t.Fatalf("读取 token 文件: %v", err)
			}
			if string(afterRaw) != string(beforeRaw) {
				t.Fatalf("校验失败后磁盘内容被改动：%q", string(afterRaw))
			}
		})
	}
}
