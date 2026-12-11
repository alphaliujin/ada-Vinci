package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestMachineTokenFileStoresHashOnly(t *testing.T) {
	path := filepath.Join(t.TempDir(), "machine-tokens.json")
	store, err := loadMachineTokenStore(path)
	if err != nil {
		t.Fatal(err)
	}
	token, entry, err := store.create("办公室主机")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(token, "A-") || entry.Label != "办公室主机" {
		t.Fatalf("token=%q entry=%+v", token, entry)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), token) {
		t.Fatalf("文件不应包含明文 token")
	}
	if !strings.Contains(string(raw), hashToken(token)) {
		t.Fatalf("文件应包含摘要")
	}
	if info, _ := os.Stat(path); info.Mode().Perm() != 0o600 {
		t.Fatalf("权限 = %04o", info.Mode().Perm())
	}
	reloaded, err := loadMachineTokenStore(path)
	if err != nil {
		t.Fatal(err)
	}
	if used, _ := reloaded.authenticate(token); !used {
		t.Fatal("重启后应可认证")
	}
}
