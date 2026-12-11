package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func newTestStore(t *testing.T) (*appTokenStore, string) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "app-tokens.json")
	store, err := loadAppTokenStore(path)
	if err != nil {
		t.Fatalf("load: %v", err)
	}
	return store, path
}

func TestAppTokenCreateAuthenticateDelete(t *testing.T) {
	store, _ := newTestStore(t)

	token, entry, err := store.create("我的 Mac")
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	if !strings.HasPrefix(token, appTokenPrefix) || len(token) != len(appTokenPrefix)+appTokenHexLen {
		t.Fatalf("token = %q，want %s 前缀 + %d 位十六进制", token, appTokenPrefix, appTokenHexLen)
	}
	if entry.Label != "我的 Mac" || entry.ID == "" {
		t.Fatalf("entry 不完整: %+v", entry)
	}
	if entry.Hash == token || strings.Contains(entry.Hash, token) {
		t.Fatal("存储中不得出现明文 token")
	}

	if ok, err := store.authenticate(token); !ok || err != nil {
		t.Fatalf("新 token 应通过认证: ok=%v err=%v", ok, err)
	}
	if ok, _ := store.authenticate(token + "x"); ok {
		t.Fatal("错误 token 不得通过")
	}
	if ok, _ := store.authenticate(""); ok {
		t.Fatal("空 token 不得通过")
	}

	list := store.list()
	if len(list) != 1 {
		t.Fatalf("列表长度 = %d, want 1", len(list))
	}
	if list[0].LastUsedAt == nil || list[0].UseCount != 1 {
		t.Fatalf("使用记录未更新: %+v", list[0])
	}

	if deleted, err := store.delete(entry.ID); !deleted || err != nil {
		t.Fatalf("delete: %v %v", deleted, err)
	}
	if ok, _ := store.authenticate(token); ok {
		t.Fatal("删除后旧 token 不得再通过")
	}
	if deleted, _ := store.delete(entry.ID); deleted {
		t.Fatal("重复删除应返回 false")
	}
}

func TestAppTokenStoreLimit(t *testing.T) {
	store, _ := newTestStore(t)
	for i := 0; i < maxAppTokens; i++ {
		if _, _, err := store.create(""); err != nil {
			t.Fatalf("第 %d 个 token 创建失败: %v", i+1, err)
		}
	}
	if _, _, err := store.create("超额"); err != errAppTokenLimit {
		t.Fatalf("超过上限应返回 errAppTokenLimit，得到 %v", err)
	}
	if store.count() != maxAppTokens {
		t.Fatalf("count = %d, want %d", store.count(), maxAppTokens)
	}
}

func TestAppTokenStoreReloadKeepsAuthentication(t *testing.T) {
	store, path := newTestStore(t)
	token, _, err := store.create("ci")
	if err != nil {
		t.Fatal(err)
	}
	reloaded, err := loadAppTokenStore(path)
	if err != nil {
		t.Fatalf("reload: %v", err)
	}
	if ok, _ := reloaded.authenticate(token); !ok {
		t.Fatal("重启后同一 token 应仍可通过认证")
	}

	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), token) {
		t.Fatal("磁盘上不得出现明文 token")
	}
	if st, _ := os.Stat(path); st.Mode().Perm() != 0o600 {
		t.Fatalf("文件权限 = %04o, want 0600", st.Mode().Perm())
	}
}

func TestAppTokenStoreRejectsMalformedFile(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "app-tokens.json")
	if err := os.WriteFile(path, []byte("{not json"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := loadAppTokenStore(path); err == nil {
		t.Fatal("非法 JSON 应报错")
	}

	badHash := `{"version":1,"tokens":[{"id":"a","label":"","hash":"short","created_at":"` +
		time.Now().UTC().Format(time.RFC3339) + `"}]}`
	if err := os.WriteFile(path, []byte(badHash), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := loadAppTokenStore(path); err == nil {
		t.Fatal("非法 hash 应报错")
	}
}

func TestAppTokenAuthenticatePersistFailureStillAccepts(t *testing.T) {
	store, path := newTestStore(t)
	token, _, err := store.create("x")
	if err != nil {
		t.Fatal(err)
	}
	// 把目录设为只读，模拟使用记录落盘失败。
	if err := os.Chmod(filepath.Dir(path), 0o500); err != nil {
		t.Skipf("无法修改目录权限: %v", err)
	}
	t.Cleanup(func() { _ = os.Chmod(filepath.Dir(path), 0o700) })

	ok, saveErr := store.authenticate(token)
	if !ok {
		t.Fatal("落盘失败不应阻止认证")
	}
	if saveErr == nil {
		t.Skip("当前环境仍可写入（可能以 root 运行），跳过")
	}
}

func TestAppTokenRejectsUnprefixed(t *testing.T) {
	path := filepath.Join(t.TempDir(), "app-tokens.json")
	legacy := "legacy-unprefixed-token"
	content := fmt.Sprintf(`{"version":1,"tokens":[{"id":"x","label":"old","hash":%q,"created_at":"2026-12-10T00:00:00Z","use_count":0}]}`, hashToken(legacy))
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, 0o600); err != nil {
		t.Fatal(err)
	}
	store, err := loadAppTokenStore(path)
	if err != nil {
		t.Fatalf("loadAppTokenStore: %v", err)
	}
	if used, err := store.authenticate(legacy); used || err != nil {
		t.Fatalf("无前缀旧 token 必须失效: used=%v err=%v", used, err)
	}
	if used, _ := store.authenticate("C-" + legacy); used {
		t.Fatal("加了前缀但摘要不同的 token 不应命中")
	}
}
