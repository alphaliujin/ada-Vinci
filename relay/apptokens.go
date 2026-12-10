package main

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

// app token 模式：中转服务器生成随机 token，客户端连接时提交 Bearer；
// 服务器只保存 SHA-256 摘要与元数据，磁盘泄漏不产生可用的 token。
const (
	maxAppTokens   = 100
	appTokenHexLen = 64 // 32 字节随机数的十六进制长度
	appTokenFileV  = 1
)

var errAppTokenLimit = errors.New("app token 数量已达上限（100）")

// appTokenEntry 是一条 app token 的持久化记录（不含明文）。
type appTokenEntry struct {
	ID         string     `json:"id"`
	Label      string     `json:"label"`
	Hash       string     `json:"hash"` // sha256(token) 的十六进制
	CreatedAt  time.Time  `json:"created_at"`
	LastUsedAt *time.Time `json:"last_used_at,omitempty"`
	UseCount   int        `json:"use_count"`
}

type appTokenFile struct {
	Version int             `json:"version"`
	Tokens  []appTokenEntry `json:"tokens"`
}

// appTokenStore 线程安全；所有修改立即原子落盘（0600）。
type appTokenStore struct {
	mu     sync.Mutex
	path   string
	tokens []appTokenEntry
}

// loadAppTokenStore 读取存储文件；文件不存在时返回空存储。
func loadAppTokenStore(path string) (*appTokenStore, error) {
	store := &appTokenStore{path: path}
	raw, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return store, nil
	}
	if err != nil {
		return nil, fmt.Errorf("读取 app token 文件 %s: %w", path, err)
	}
	var file appTokenFile
	if err := json.Unmarshal(raw, &file); err != nil {
		return nil, fmt.Errorf("解析 app token 文件 %s: %w", path, err)
	}
	if file.Version != appTokenFileV {
		return nil, fmt.Errorf("app token 文件版本 %d 不受支持", file.Version)
	}
	if len(file.Tokens) > maxAppTokens {
		return nil, fmt.Errorf("app token 文件含 %d 条记录，超过上限 %d",
			len(file.Tokens), maxAppTokens)
	}
	seenHash := make(map[string]struct{}, len(file.Tokens))
	seenID := make(map[string]struct{}, len(file.Tokens))
	for _, entry := range file.Tokens {
		if entry.ID == "" {
			return nil, errors.New("app token 记录缺少 id")
		}
		if rawHash, err := hex.DecodeString(entry.Hash); err != nil || len(rawHash) != sha256.Size {
			return nil, fmt.Errorf("app token %s 的 hash 非法", entry.ID)
		}
		if _, dup := seenHash[entry.Hash]; dup {
			return nil, fmt.Errorf("app token %s 的 hash 重复", entry.ID)
		}
		if _, dup := seenID[entry.ID]; dup {
			return nil, fmt.Errorf("app token id %s 重复", entry.ID)
		}
		seenHash[entry.Hash] = struct{}{}
		seenID[entry.ID] = struct{}{}
	}
	store.tokens = file.Tokens
	return store, nil
}

// create 生成新 token（返回唯一一次明文）并持久化其摘要。
func (s *appTokenStore) create(label string) (string, appTokenEntry, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.tokens) >= maxAppTokens {
		return "", appTokenEntry{}, errAppTokenLimit
	}
	buf := make([]byte, appTokenHexLen/2)
	if _, err := rand.Read(buf); err != nil {
		return "", appTokenEntry{}, fmt.Errorf("生成 token: %w", err)
	}
	token := hex.EncodeToString(buf)
	entry := appTokenEntry{
		ID:        randomID(),
		Label:     normalizeLabel(label),
		Hash:      hashAppToken(token),
		CreatedAt: time.Now().UTC(),
	}
	previous := s.tokens
	s.tokens = append(s.tokens, entry)
	if err := s.saveLocked(); err != nil {
		s.tokens = previous
		return "", appTokenEntry{}, err
	}
	return token, entry, nil
}

// authenticate 校验 token；命中时记录使用时间与次数。
// 返回值 ok 表示 token 有效；err 仅表示使用记录落盘失败（认证仍然有效）。
func (s *appTokenStore) authenticate(token string) (bool, error) {
	if token == "" {
		return false, nil
	}
	hash := hashAppToken(token)
	s.mu.Lock()
	defer s.mu.Unlock()
	for i := range s.tokens {
		if subtle.ConstantTimeCompare([]byte(s.tokens[i].Hash), []byte(hash)) != 1 {
			continue
		}
		now := time.Now().UTC()
		s.tokens[i].LastUsedAt = &now
		s.tokens[i].UseCount++
		return true, s.saveLocked()
	}
	return false, nil
}

// list 返回记录副本（按创建顺序）。
func (s *appTokenStore) list() []appTokenEntry {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]appTokenEntry, len(s.tokens))
	copy(out, s.tokens)
	return out
}

// delete 按 id 删除；返回是否命中。
func (s *appTokenStore) delete(id string) (bool, error) {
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
		return false, nil
	}
	previous := s.tokens
	s.tokens = append(append([]appTokenEntry{}, s.tokens[:index]...), s.tokens[index+1:]...)
	if err := s.saveLocked(); err != nil {
		s.tokens = previous
		return false, err
	}
	return true, nil
}

// count 返回当前记录数。
func (s *appTokenStore) count() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.tokens)
}

// saveLocked 原子写入：同目录临时文件 + rename，权限 0600。
func (s *appTokenStore) saveLocked() error {
	if err := os.MkdirAll(filepath.Dir(s.path), 0o700); err != nil {
		return fmt.Errorf("创建 app token 目录: %w", err)
	}
	payload, err := json.MarshalIndent(appTokenFile{
		Version: appTokenFileV,
		Tokens:  s.tokens,
	}, "", "  ")
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(s.path), ".app-tokens-*.tmp")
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

func hashAppToken(token string) string {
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

// MARK: - 管理面接口（仅本机管理监听器注册）

// appTokenView 是列表接口的公开视图：绝不包含 hash。
type appTokenView struct {
	ID         string     `json:"id"`
	Label      string     `json:"label"`
	CreatedAt  time.Time  `json:"created_at"`
	LastUsedAt *time.Time `json:"last_used_at,omitempty"`
	UseCount   int        `json:"use_count"`
}

func (s *Server) handleTokensList(w http.ResponseWriter, _ *http.Request) {
	store, err := s.tokens()
	if err != nil {
		writeJSON(w, http.StatusInternalServerError,
			map[string]string{"error": "app token 存储不可用"})
		return
	}
	entries := store.list()
	views := make([]appTokenView, 0, len(entries))
	for _, entry := range entries {
		views = append(views, appTokenView{
			ID: entry.ID, Label: entry.Label, CreatedAt: entry.CreatedAt,
			LastUsedAt: entry.LastUsedAt, UseCount: entry.UseCount,
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"tokens": views,
		"limit":  maxAppTokens,
	})
}

// handleTokenCreate 生成一条 token；明文只在本次响应中出现一次。
func (s *Server) handleTokenCreate(w http.ResponseWriter, r *http.Request) {
	r.Body = http.MaxBytesReader(w, r.Body, 4096)
	var req struct {
		Label string `json:"label"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "bad request"})
		return
	}
	store, err := s.tokens()
	if err != nil {
		writeJSON(w, http.StatusInternalServerError,
			map[string]string{"error": "app token 存储不可用"})
		return
	}
	token, entry, err := store.create(req.Label)
	if errors.Is(err, errAppTokenLimit) {
		writeJSON(w, http.StatusConflict, map[string]any{
			"error":   "token_limit",
			"message": fmt.Sprintf("最多保存 %d 个 token，请先删除不再使用的 token", maxAppTokens),
		})
		return
	}
	if err != nil {
		s.log.Error("生成 app token 失败", "err", err)
		writeJSON(w, http.StatusInternalServerError,
			map[string]string{"error": "生成 app token 失败"})
		return
	}
	s.log.Info("生成 app token", "id", entry.ID, "label", entry.Label)
	writeJSON(w, http.StatusCreated, map[string]any{
		"token":      token,
		"id":         entry.ID,
		"label":      entry.Label,
		"created_at": entry.CreatedAt,
	})
}

// handleTokenDelete 按 id 删除；未知 id 返回 404。
func (s *Server) handleTokenDelete(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	store, err := s.tokens()
	if err != nil {
		writeJSON(w, http.StatusInternalServerError,
			map[string]string{"error": "app token 存储不可用"})
		return
	}
	deleted, err := store.delete(id)
	if err != nil {
		s.log.Error("删除 app token 失败", "id", id, "err", err)
		writeJSON(w, http.StatusInternalServerError,
			map[string]string{"error": "删除 app token 失败"})
		return
	}
	if !deleted {
		writeJSON(w, http.StatusNotFound, map[string]string{"error": "unknown token"})
		return
	}
	s.log.Info("删除 app token", "id", id)
	w.WriteHeader(http.StatusNoContent)
}
