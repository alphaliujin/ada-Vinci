package main

// 通用 hashed-token 存储：生成随机 token，客户端提交明文，
// 服务器只保存 SHA-256 摘要与元数据，磁盘泄漏不产生可用的 token。
// 控制端 app token 与后续的被控端机器 token 共用该实现，仅路径/上限/种类/前缀不同。

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"
)

const (
	tokenFileVersion = 1
	tokenHexLen      = 64 // 32 字节随机数的十六进制长度

	// tokenUsePersistInterval 使用记录的落盘节流：每个成功握手都 fsync 会
	// 把认证变成磁盘写放大；last_used/use_count 允许最多滞后一个间隔。
	tokenUsePersistInterval = time.Minute
)

var errTokenLimit = errors.New("token 数量已达上限")

// tokenEntry 是一条 token 的持久化记录（不含明文）。
type tokenEntry struct {
	ID         string     `json:"id"`
	Label      string     `json:"label"`
	Hash       string     `json:"hash"` // sha256(token) 的十六进制
	CreatedAt  time.Time  `json:"created_at"`
	LastUsedAt *time.Time `json:"last_used_at,omitempty"`
	UseCount   int        `json:"use_count"`
}

type tokenFile struct {
	Version int          `json:"version"`
	Tokens  []tokenEntry `json:"tokens"`
}

// hashedTokenStore 线程安全；所有修改立即原子落盘（0600）。
type hashedTokenStore struct {
	mu     sync.Mutex
	path   string
	max    int
	kind   string // 用于错误信息，例如 "app token"
	prefix string // token 明文前缀，例如 "C-"
	tokens []tokenEntry

	lastPersist time.Time // 上次使用记录落盘时间；节流 fsync
}

// loadHashedTokenStore 读取存储文件；文件不存在时返回空存储。
func loadHashedTokenStore(path string, max int, kind, prefix string) (*hashedTokenStore, error) {
	store := &hashedTokenStore{path: path, max: max, kind: kind, prefix: prefix}
	st, err := os.Stat(path)
	if errors.Is(err, os.ErrNotExist) {
		return store, nil
	}
	if err != nil {
		return nil, fmt.Errorf("读取 %s 文件 %s: %w", kind, path, err)
	}
	// 文件含令牌摘要，仍应限制为 0600（Windows 无 POSIX 权限位）。
	if runtime.GOOS != "windows" && st.Mode().Perm()&0o077 != 0 {
		return nil, fmt.Errorf("%s 文件 %s 权限过宽（%04o）：请执行 chmod 600 %s",
			kind, path, st.Mode().Perm(), path)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("读取 %s 文件 %s: %w", kind, path, err)
	}
	var file tokenFile
	if err := json.Unmarshal(raw, &file); err != nil {
		return nil, fmt.Errorf("解析 %s 文件 %s: %w", kind, path, err)
	}
	if file.Version != tokenFileVersion {
		return nil, fmt.Errorf("%s 文件版本 %d 不受支持", kind, file.Version)
	}
	if len(file.Tokens) > max {
		return nil, fmt.Errorf("%s 文件含 %d 条记录，超过上限 %d", kind, len(file.Tokens), max)
	}
	seenHash := make(map[string]struct{}, len(file.Tokens))
	seenID := make(map[string]struct{}, len(file.Tokens))
	for _, entry := range file.Tokens {
		if entry.ID == "" {
			return nil, fmt.Errorf("%s 记录缺少 id", kind)
		}
		if rawHash, err := hex.DecodeString(entry.Hash); err != nil || len(rawHash) != sha256.Size {
			return nil, fmt.Errorf("%s %s 的 hash 非法", kind, entry.ID)
		}
		if _, dup := seenHash[entry.Hash]; dup {
			return nil, fmt.Errorf("%s %s 的 hash 重复", kind, entry.ID)
		}
		if _, dup := seenID[entry.ID]; dup {
			return nil, fmt.Errorf("%s id %s 重复", kind, entry.ID)
		}
		seenHash[entry.Hash] = struct{}{}
		seenID[entry.ID] = struct{}{}
	}
	store.tokens = file.Tokens
	return store, nil
}

// create 生成新 token（prefix + 十六进制随机数，返回唯一一次明文）并持久化其摘要。
func (s *hashedTokenStore) create(label string) (string, tokenEntry, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.tokens) >= s.max {
		return "", tokenEntry{}, errTokenLimit
	}
	buf := make([]byte, tokenHexLen/2)
	if _, err := rand.Read(buf); err != nil {
		return "", tokenEntry{}, fmt.Errorf("生成 token: %w", err)
	}
	token := s.prefix + hex.EncodeToString(buf)
	entry := tokenEntry{
		ID:        randomID(),
		Label:     normalizeLabel(label),
		Hash:      hashToken(token),
		CreatedAt: time.Now().UTC(),
	}
	previous := s.tokens
	s.tokens = append(s.tokens, entry)
	if err := s.saveLocked(); err != nil {
		s.tokens = previous
		return "", tokenEntry{}, err
	}
	return token, entry, nil
}

// authenticate 校验 token；命中时记录使用时间与次数。
// 缺少约定前缀的 token 直接拒绝，这样旧的无前缀记录即使摘要一致也不再生效。
// 返回值 ok 表示 token 有效；err 仅表示使用记录落盘失败（认证仍然有效）。
func (s *hashedTokenStore) authenticate(token string) (bool, error) {
	if token == "" || !strings.HasPrefix(token, s.prefix) {
		return false, nil
	}
	hash := hashToken(token)
	s.mu.Lock()
	defer s.mu.Unlock()
	for i := range s.tokens {
		if subtle.ConstantTimeCompare([]byte(s.tokens[i].Hash), []byte(hash)) != 1 {
			continue
		}
		now := time.Now().UTC()
		s.tokens[i].LastUsedAt = &now
		s.tokens[i].UseCount++
		if now.Sub(s.lastPersist) < tokenUsePersistInterval {
			return true, nil
		}
		if err := s.saveLocked(); err != nil {
			return true, err
		}
		s.lastPersist = now
		return true, nil
	}
	return false, nil
}

// verify 校验 token 是否有效；不记录 last_used_at / use_count，不写盘。
func (s *hashedTokenStore) verify(token string) bool {
	_, ok := s.lookup(token)
	return ok
}

// lookup 按明文查找记录（不修改使用统计）；前缀不符或未命中返回 false。
func (s *hashedTokenStore) lookup(token string) (tokenEntry, bool) {
	if token == "" || !strings.HasPrefix(token, s.prefix) {
		return tokenEntry{}, false
	}
	hash := hashToken(token)
	s.mu.Lock()
	defer s.mu.Unlock()
	for i := range s.tokens {
		if subtle.ConstantTimeCompare([]byte(s.tokens[i].Hash), []byte(hash)) == 1 {
			return s.tokens[i], true
		}
	}
	return tokenEntry{}, false
}

// list 返回记录副本（按创建顺序）。
func (s *hashedTokenStore) list() []tokenEntry {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]tokenEntry, len(s.tokens))
	copy(out, s.tokens)
	return out
}

// delete 按 id 删除；返回是否命中。
func (s *hashedTokenStore) delete(id string) (bool, error) {
	_, deleted, err := s.deleteEntry(id)
	return deleted, err
}

// deleteEntry 按 id 删除并返回被删除的记录（含 hash）；删除动态 token 的
// 管理接口据此关闭既有连接。未命中返回零值与 false。
func (s *hashedTokenStore) deleteEntry(id string) (tokenEntry, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	index := -1
	for i := range s.tokens {
		if s.tokens[i].ID == id {
			index = i
			break
		}
	}
	if index < 0 {
		return tokenEntry{}, false, nil
	}
	entry := s.tokens[index]
	previous := s.tokens
	s.tokens = append(append([]tokenEntry{}, s.tokens[:index]...), s.tokens[index+1:]...)
	if err := s.saveLocked(); err != nil {
		s.tokens = previous
		return tokenEntry{}, false, err
	}
	return entry, true, nil
}

// count 返回当前记录数。
func (s *hashedTokenStore) count() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.tokens)
}

// saveLocked 原子写入：同目录临时文件 + rename，权限 0600。
func (s *hashedTokenStore) saveLocked() error {
	if err := os.MkdirAll(filepath.Dir(s.path), 0o700); err != nil {
		return fmt.Errorf("创建 %s 目录: %w", s.kind, err)
	}
	payload, err := json.MarshalIndent(tokenFile{
		Version: tokenFileVersion,
		Tokens:  s.tokens,
	}, "", "  ")
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(s.path), ".tokens-*.tmp")
	if err != nil {
		return fmt.Errorf("创建临时文件: %w", err)
	}
	tmpName := tmp.Name()
	defer os.Remove(tmpName)
	if err := tmp.Chmod(0o600); err != nil {
		tmp.Close()
		return err
	}
	if _, err := tmp.Write(payload); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmpName, s.path)
}

func hashToken(token string) string {
	sum := sha256.Sum256([]byte(token))
	return hex.EncodeToString(sum[:])
}

func normalizeLabel(label string) string {
	label = strings.TrimSpace(label)
	if label == "" {
		return "未命名"
	}
	runes := []rune(label)
	if len(runes) > 64 {
		runes = runes[:64]
	}
	return string(runes)
}
