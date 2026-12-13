package main

import (
	"bytes"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// TestHashedTokenStoreRejectsWorldReadableFile 令牌摘要文件加载时也必须限制
// 为 0600；只在写入时收紧权限会让历史的过宽文件继续被接受。
func TestHashedTokenStoreRejectsWorldReadableFile(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Windows 无 POSIX 权限位")
	}
	path := filepath.Join(t.TempDir(), "tokens.json")
	if err := os.WriteFile(path, []byte(`{"version":1,"tokens":[]}`), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := loadHashedTokenStore(path, 10, "app token", "C-"); err == nil ||
		!strings.Contains(err.Error(), "权限过宽") {
		t.Fatalf("0644 令牌文件应被拒绝，得到 %v", err)
	}
}

// TestHashedTokenStoreLimitErrorText 超过上限时错误信息须包含种类名与「上限」，
// 让管理面或日志能区分是哪类令牌存储出了问题。
func TestHashedTokenStoreLimitErrorText(t *testing.T) {
	path := filepath.Join(t.TempDir(), "tokens.json")
	payload := `{"version":1,"tokens":[{"id":"a"},{"id":"b"},{"id":"c"}]}`
	if err := os.WriteFile(path, []byte(payload), 0o600); err != nil {
		t.Fatal(err)
	}
	_, err := loadHashedTokenStore(path, 2, "测试令牌", "X-")
	if err == nil {
		t.Fatal("超过上限应返回错误")
	}
	for _, want := range []string{"上限", "测试令牌"} {
		if !strings.Contains(err.Error(), want) {
			t.Fatalf("错误 %q 不含 %q", err.Error(), want)
		}
	}
}

func TestHashedTokenStoreVerifyDoesNotRecordUsage(t *testing.T) {
	path := filepath.Join(t.TempDir(), "tokens.json")
	store, err := loadHashedTokenStore(path, 10, "app token", "C-")
	if err != nil {
		t.Fatal(err)
	}
	token, _, err := store.create("测试")
	if err != nil {
		t.Fatal(err)
	}
	before, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}

	if !store.verify(token) {
		t.Fatal("有效 token 应通过 verify")
	}
	if store.verify("C-deadbeef") {
		t.Fatal("未知 token 不应通过 verify")
	}
	if store.verify("A-" + token[2:]) {
		t.Fatal("前缀不符的 token 不应通过 verify")
	}
	if store.verify("") {
		t.Fatal("空 token 不应通过 verify")
	}

	after, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(before, after) {
		t.Fatal("verify 不得写盘")
	}
	entries := store.list()
	if len(entries) != 1 || entries[0].UseCount != 0 || entries[0].LastUsedAt != nil {
		t.Fatalf("verify 不得记录用量，得到 %+v", entries)
	}
}
