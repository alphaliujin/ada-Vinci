package main

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"strings"
	"sync"
	"time"
)

// rotationCodeTTL 邮件确认码有效期；确认成功前旧 admin token 始终有效。
const rotationCodeTTL = 10 * time.Minute

// 轮换确认码：8 位大写字母与数字（去掉易混淆的 I/O/0/1），连续输错 3 次失效。
const (
	rotationCodeLength      = 8
	maxRotationCodeAttempts = 3
	rotationCodeAlphabet    = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
)

// pendingRotation 一次待确认的 admin token 轮换。token 只驻留内存，
// 确认成功后落盘；进程重启或超时后确认码自然失效。
type pendingRotation struct {
	token    string
	codeHash [sha256.Size]byte
	expires  time.Time
	attempts int
}

// pendingRotationStore 只保留最近一次轮换请求；新请求覆盖旧请求，
// 旧确认码随即失效，避免多封邮件并存造成混乱。
type pendingRotationStore struct {
	mu      sync.Mutex
	pending *pendingRotation
}

func newPendingRotationStore() *pendingRotationStore {
	return &pendingRotationStore{}
}

// generateRotationCode 生成 8 位随机确认码（32 字符字母表整除 256，无取模偏差）。
func generateRotationCode() (string, error) {
	raw := make([]byte, rotationCodeLength)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	out := make([]byte, rotationCodeLength)
	for i, b := range raw {
		out[i] = rotationCodeAlphabet[int(b)%len(rotationCodeAlphabet)]
	}
	return string(out), nil
}

// normalizeRotationCode 去空白并转大写，输入小写不影响校验。
func normalizeRotationCode(code string) string {
	return strings.ToUpper(strings.TrimSpace(code))
}

// create 为新 token 生成一次性确认码并登记为待确认；返回明文确认码。
func (p *pendingRotationStore) create(token string, now time.Time) (string, error) {
	code, err := generateRotationCode()
	if err != nil {
		return "", err
	}
	p.mu.Lock()
	p.pending = &pendingRotation{
		token:    token,
		codeHash: sha256.Sum256([]byte(code)),
		expires:  now.Add(rotationCodeTTL),
	}
	p.mu.Unlock()
	return code, nil
}

// take 校验确认码并返回待生效 token；不消费记录，落盘失败时允许重试。
// 超过 10 分钟或连续输错 3 次后待确认记录失效，此后即使输入正确确认码也拒绝。
func (p *pendingRotationStore) take(code string, now time.Time) (string, bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.pending == nil {
		return "", false
	}
	if !now.Before(p.pending.expires) {
		p.pending = nil
		return "", false
	}
	sum := sha256.Sum256([]byte(normalizeRotationCode(code)))
	if subtle.ConstantTimeCompare(sum[:], p.pending.codeHash[:]) != 1 {
		p.pending.attempts++
		if p.pending.attempts >= maxRotationCodeAttempts {
			p.pending = nil
		}
		return "", false
	}
	return p.pending.token, true
}

// clear 在轮换成功后丢弃待确认记录。
func (p *pendingRotationStore) clear() {
	p.mu.Lock()
	p.pending = nil
	p.mu.Unlock()
}
