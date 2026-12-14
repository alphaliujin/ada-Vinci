package main

// 被控端机器 token：与控制端 app token 共用通用 hashed-token 存储
// （见 hashedtokens.go），仅路径/上限/种类/前缀不同。
// token 明文为 "A-" + 64 位十六进制；服务器只保存 SHA-256 摘要。

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"time"
)

const (
	maxMachineTokens   = 100
	machineTokenPrefix = "A-"
)

// errMachineTokenLimit 与被控端上限错误保持同一变量，测试按身份比较。
var errMachineTokenLimit = errTokenLimit

// loadMachineTokenStore 读取被控端 token 存储文件；文件不存在时返回空存储。
func loadMachineTokenStore(path string) (*hashedTokenStore, error) {
	return loadHashedTokenStore(path, maxMachineTokens, "被控端令牌", machineTokenPrefix)
}

// MARK: - 管理面接口（本地与公网管理监听器均以 adminAuth 鉴权注册）

// machineTokenView 是列表接口的公开视图：绝不包含 hash 或明文。
type machineTokenView struct {
	ID         string     `json:"id"`
	Label      string     `json:"label"`
	CreatedAt  time.Time  `json:"created_at"`
	LastUsedAt *time.Time `json:"last_used_at,omitempty"`
	UseCount   int        `json:"use_count"`
}

func (s *Server) handleMachineTokensList(w http.ResponseWriter, _ *http.Request) {
	store, err := s.machineTokenStore()
	if err != nil {
		writeJSON(w, http.StatusInternalServerError,
			map[string]string{"error": "被控端令牌存储不可用"})
		return
	}
	entries := store.list()
	views := make([]machineTokenView, 0, len(entries))
	for _, entry := range entries {
		views = append(views, machineTokenView{
			ID: entry.ID, Label: entry.Label, CreatedAt: entry.CreatedAt,
			LastUsedAt: entry.LastUsedAt, UseCount: entry.UseCount,
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"tokens": views,
		"limit":  maxMachineTokens,
	})
}

// handleMachineTokensCreate 生成一条被控端 token；明文只在本次响应中出现一次。
func (s *Server) handleMachineTokensCreate(w http.ResponseWriter, r *http.Request) {
	r.Body = http.MaxBytesReader(w, r.Body, 4096)
	var req struct {
		Label string `json:"label"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "bad request"})
		return
	}
	store, err := s.machineTokenStore()
	if err != nil {
		writeJSON(w, http.StatusInternalServerError,
			map[string]string{"error": "被控端令牌存储不可用"})
		return
	}
	token, entry, err := store.create(req.Label)
	if errors.Is(err, errMachineTokenLimit) {
		writeJSON(w, http.StatusConflict, map[string]any{
			"error":   "token_limit",
			"message": fmt.Sprintf("最多保存 %d 个被控端令牌，请先删除不再使用的令牌", maxMachineTokens),
		})
		return
	}
	if err != nil {
		s.log.Error("生成被控端令牌失败", "err", err)
		writeJSON(w, http.StatusInternalServerError,
			map[string]string{"error": "生成被控端令牌失败"})
		return
	}
	// 日志只记录 id/label，绝不记录明文 token 或 hash。
	s.log.Info("生成被控端令牌", "id", entry.ID, "label", entry.Label)
	writeJSON(w, http.StatusCreated, map[string]any{
		"token":      token,
		"id":         entry.ID,
		"label":      entry.Label,
		"created_at": entry.CreatedAt,
	})
}

// handleMachineTokenEmail 把刚生成的被控端 token 明文发送到指定邮箱。
func (s *Server) handleMachineTokenEmail(w http.ResponseWriter, r *http.Request) {
	s.sendTokenEmail(w, r, tokenEmailKind{
		name:         "被控端令牌（Machine Token）",
		subject:      "ada-relay 被控端令牌（Machine Token）",
		instructions: "请把以下令牌（以 A- 开头）填入被控端配置的 token 字段；机器名由被控端自己填写。令牌不绑定机器名，请只在可信设备上使用。",
		storeErrMsg:  "被控端令牌存储不可用",
		store:        s.machineTokenStore,
	})
}

// handleMachineTokensDelete 按 id 删除；未知 id 返回 404。
func (s *Server) handleMachineTokensDelete(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	store, err := s.machineTokenStore()
	if err != nil {
		writeJSON(w, http.StatusInternalServerError,
			map[string]string{"error": "被控端令牌存储不可用"})
		return
	}
	entry, deleted, err := store.deleteEntry(id)
	if err != nil {
		s.log.Error("删除被控端令牌失败", "id", id, "err", err)
		writeJSON(w, http.StatusInternalServerError,
			map[string]string{"error": "删除被控端令牌失败"})
		return
	}
	if !deleted {
		writeJSON(w, http.StatusNotFound, map[string]string{"error": "unknown token"})
		return
	}
	if n := s.disconnectToken(entry.Hash); n > 0 {
		s.log.Info("被控端令牌已删除，关闭既有连接", "id", id, "connections", n)
	}
	s.log.Info("删除被控端令牌", "id", id)
	w.WriteHeader(http.StatusNoContent)
}
