package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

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
