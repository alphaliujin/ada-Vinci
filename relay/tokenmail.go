package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
)

// tokenEmailKind 描述要邮寄的令牌种类；控制端与被控端共用同一套校验与发信流程。
type tokenEmailKind struct {
	name         string // 邮件正文中的名称，如「控制端令牌」
	subject      string
	instructions string
	storeErrMsg  string
	store        func() (*hashedTokenStore, error)
}

// tokenEmailBody 构造令牌邮件正文；明文 token 只出现在正文，主题与响应绝不包含。
func tokenEmailBody(kindName, instructions string, entry tokenEntry, token string) string {
	return fmt.Sprintf("这是一封来自 ada-relay 仪表盘的%s邮件。\n\n用途标签：%s\n创建时间：%s\n\n令牌（请完整复制）：\n%s\n\n%s\n\n此邮件包含敏感令牌，请妥善保管，不要转发给他人。如非本人操作，请立即在仪表盘删除该令牌。\n",
		kindName, entry.Label, entry.CreatedAt.Format("2006-01-02T15:04:05Z07:00"), token, instructions)
}

// sendTokenEmail 把请求中指定的令牌明文发送到指定邮箱。
// 令牌必须确实存在于对应存储中（仅管理员可用，且不能借发信接口发送任意内容）。
// 响应与日志不包含令牌明文或邮箱地址。
func (s *Server) sendTokenEmail(w http.ResponseWriter, r *http.Request, kind tokenEmailKind) {
	r.Body = http.MaxBytesReader(w, r.Body, 4096)
	var req struct {
		Token string `json:"token"`
		Email string `json:"email"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "bad request"})
		return
	}
	email, err := normalizeMailAddress(strings.TrimSpace(req.Email))
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid email"})
		return
	}
	store, err := kind.store()
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": kind.storeErrMsg})
		return
	}
	entry, ok := store.lookup(req.Token)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]string{"error": "unknown token"})
		return
	}
	// 与轮换、测试邮件共用同一份 SMTP 配置与发件人；收件人用本次请求的邮箱。
	sender, from, _, err := s.resolveMailer()
	if err != nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "mail not configured"})
		return
	}

	ctx, cancel := context.WithTimeout(context.Background(), mailTotalTimeout)
	defer cancel()
	if err := sender.send(ctx, from, email, kind.subject, tokenEmailBody(kind.name, kind.instructions, entry, req.Token)); err != nil {
		s.log.Warn("令牌邮件发送失败", "kind", kind.name, "id", entry.ID, "err", err)
		writeJSON(w, http.StatusBadGateway, map[string]string{"error": "mail send failed"})
		return
	}
	s.log.Info("令牌邮件已发送", "kind", kind.name, "id", entry.ID)
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}
