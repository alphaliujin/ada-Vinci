package main

import (
	"sync"
	"time"
)

// admin token 轮换限流：全局冷却 + 每 IP 滑动窗口配额。
// allow 在一次加锁内完成判定与记账：允许时同时占用全局冷却与一个 IP 配额，
// 拒绝时不记账。内存实现，重启清零。

const (
	rotateGlobalCooldown = 5 * time.Minute
	rotatePerIPWindow    = time.Hour
	rotatePerIPLimit     = 3
	// 每 IP map 的条目阈值：超过后在 allow 内顺带清扫所有过期 bucket，
	// 防止大量一次性 IP 无限撑大内存。
	rotatePerIPMapLimit = 1024
)

type rotationLimiter struct {
	mu     sync.Mutex
	global time.Time              // 最近一次允许的时间；零值表示尚未允许过
	perIP  map[string][]time.Time // 每 IP 窗口内的允许时间，按时间升序
}

func newRotationLimiter() *rotationLimiter {
	return &rotationLimiter{perIP: make(map[string][]time.Time)}
}

// allow 原子判定并记账。允许返回 (true, 0)；拒绝返回 (false, retryAfter)，
// retryAfter 取全局冷却与 IP 配额两者中较晚的可重试剩余时长。
func (l *rotationLimiter) allow(ip string, now time.Time) (ok bool, retryAfter time.Duration) {
	l.mu.Lock()
	defer l.mu.Unlock()

	// 每次判定都清理该 IP 窗口外的过期记录；清空则删除条目，允许时再重建。
	records := l.perIP[ip]
	live := records[:0]
	for _, ts := range records {
		if now.Before(ts.Add(rotatePerIPWindow)) {
			live = append(live, ts)
		}
	}
	if len(live) == 0 {
		delete(l.perIP, ip)
	} else {
		l.perIP[ip] = live
	}

	// 仅当 map 超阈值时做全量清扫：常态每次只清理当前 IP，开销仍为 O(1)。
	if len(l.perIP) > rotatePerIPMapLimit {
		l.sweepExpiredLocked(now)
	}

	var globalWait time.Duration
	if now.Before(l.global.Add(rotateGlobalCooldown)) {
		globalWait = l.global.Add(rotateGlobalCooldown).Sub(now)
	}
	var ipWait time.Duration
	if len(live) >= rotatePerIPLimit {
		// 记录按时间升序，最早一条滑出窗口时才腾出配额。
		ipWait = live[len(live)-rotatePerIPLimit].Add(rotatePerIPWindow).Sub(now)
	}
	if globalWait > 0 || ipWait > 0 {
		if ipWait > globalWait {
			return false, ipWait
		}
		return false, globalWait
	}

	l.global = now
	l.perIP[ip] = append(live, now)
	return true, 0
}

// sweepExpiredLocked 删除所有窗口外记录为空的 bucket；调用者必须持有 l.mu。
// 遍历中删除 map 条目是安全的。
func (l *rotationLimiter) sweepExpiredLocked(now time.Time) {
	for ip, records := range l.perIP {
		live := records[:0]
		for _, ts := range records {
			if now.Before(ts.Add(rotatePerIPWindow)) {
				live = append(live, ts)
			}
		}
		if len(live) == 0 {
			delete(l.perIP, ip)
		} else {
			l.perIP[ip] = live
		}
	}
}

// 管理登录失败限流：每 IP 固定窗口计数，登录成功即清零。
// 管理 token 本身是高熵随机串，限流只做纵深防御，不参与授权判断；
// 按 IP 计数可避免全局锁死让匿名者挡住真正的管理员。
const (
	loginFailWindow    = 10 * time.Minute
	loginFailLimit     = 10
	loginPerIPMapLimit = 1024
)

type loginLimiter struct {
	mu    sync.Mutex
	perIP map[string]*loginRecord
}

type loginRecord struct {
	fails int
	reset time.Time
}

func newLoginLimiter() *loginLimiter {
	return &loginLimiter{perIP: make(map[string]*loginRecord)}
}

// blocked 报告该 IP 是否因失败过多而被暂时拒绝。
func (l *loginLimiter) blocked(ip string, now time.Time) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	rec := l.perIP[ip]
	if rec == nil {
		return false
	}
	if !now.Before(rec.reset) {
		delete(l.perIP, ip)
		return false
	}
	return rec.fails >= loginFailLimit
}

// fail 记录一次失败；窗口从首次失败起算，不给连续尝试无限续期。
func (l *loginLimiter) fail(ip string, now time.Time) {
	l.mu.Lock()
	defer l.mu.Unlock()
	rec := l.perIP[ip]
	if rec == nil || !now.Before(rec.reset) {
		rec = &loginRecord{reset: now.Add(loginFailWindow)}
		l.perIP[ip] = rec
	}
	rec.fails++
	if len(l.perIP) > loginPerIPMapLimit {
		l.sweepLocked(now)
	}
}

func (l *loginLimiter) succeed(ip string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	delete(l.perIP, ip)
}

func (l *loginLimiter) sweepLocked(now time.Time) {
	for ip, rec := range l.perIP {
		if !now.Before(rec.reset) {
			delete(l.perIP, ip)
		}
	}
}
