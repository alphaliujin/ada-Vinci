package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"time"
)

// 控制端 app token 模式的兼容层：存储逻辑见 hashedtokens.go。
// token 明文为 "C-" + 64 位十六进制；服务器只保存 SHA-256 摘要。
const (
	maxAppTokens   = 100
	appTokenPrefix = "C-"
	appTokenHexLen = tokenHexLen // 与通用 store 的随机数长度保持一致
)

// errAppTokenLimit 与控制端上限错误保持同一变量，测试按身份比较。
var errAppTokenLimit = errTokenLimit

// appTokenEntry / appTokenStore 是通用类型的别名，保留既有调用方。
type appTokenEntry = tokenEntry

type appTokenStore = hashedTokenStore

// loadAppTokenStore 读取控制端 token 存储文件；文件不存在时返回空存储。
func loadAppTokenStore(path string) (*hashedTokenStore, error) {
	return loadHashedTokenStore(path, maxAppTokens, "app token", appTokenPrefix)
}

func hashAppToken(token string) string { return hashToken(token) }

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
