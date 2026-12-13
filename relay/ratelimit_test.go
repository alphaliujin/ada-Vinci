package main

import (
	"fmt"
	"testing"
	"time"
)

// 所有测试使用显式传入的假时钟，不实际等待。

func rotationTestBase() time.Time {
	return time.Date(2026, 12, 10, 8, 0, 0, 0, time.UTC)
}

// 全局冷却：t0 允许；t0+1m 拒绝且剩余 4m；t0+5m 边界处再次允许。
func TestRotationLimiterGlobalCooldown(t *testing.T) {
	t0 := rotationTestBase()
	l := newRotationLimiter()

	if ok, retry := l.allow("192.0.2.1", t0); !ok || retry != 0 {
		t.Fatalf("t0 allow() = (%v, %v), want (true, 0)", ok, retry)
	}
	if ok, retry := l.allow("192.0.2.2", t0.Add(time.Minute)); ok || retry != 4*time.Minute {
		t.Fatalf("t0+1m allow() = (%v, %v), want (false, 4m)", ok, retry)
	}
	if ok, retry := l.allow("192.0.2.1", t0.Add(rotateGlobalCooldown)); !ok || retry != 0 {
		t.Fatalf("t0+5m allow() = (%v, %v), want (true, 0)", ok, retry)
	}
}

// 同一 IP 三次允许后拒绝；第四次拒绝的 retryAfter 为最早记录滑出窗口的剩余时长。
func TestRotationLimiterPerIP(t *testing.T) {
	t0 := rotationTestBase()
	l := newRotationLimiter()
	const ip = "192.0.2.10"

	for i := 0; i < rotatePerIPLimit; i++ {
		at := t0.Add(time.Duration(i) * rotateGlobalCooldown)
		if ok, retry := l.allow(ip, at); !ok || retry != 0 {
			t.Fatalf("第 %d 次 allow(%s, t0+%v) = (%v, %v), want (true, 0)",
				i+1, ip, at.Sub(t0), ok, retry)
		}
	}

	at := t0.Add(rotatePerIPLimit * rotateGlobalCooldown) // t0+15m，全局冷却已过
	wantRetry := rotatePerIPWindow - rotatePerIPLimit*rotateGlobalCooldown
	if ok, retry := l.allow(ip, at); ok || retry != wantRetry {
		t.Fatalf("第 4 次 allow(%s, t0+15m) = (%v, %v), want (false, %v)", ip, ok, retry, wantRetry)
	}
	// 同一时刻不同 IP 只受全局冷却约束（此刻已过），应允许。
	if ok, retry := l.allow("192.0.2.11", at); !ok || retry != 0 {
		t.Fatalf("不同 IP 在 t0+15m allow() = (%v, %v), want (true, 0)", ok, retry)
	}
}

// 窗口过期：t0 的记录在 t0+1h 滑出窗口后，配额不再占满。
func TestRotationLimiterWindowExpires(t *testing.T) {
	t0 := rotationTestBase()
	l := newRotationLimiter()
	const ip = "192.0.2.20"

	for i := 0; i < rotatePerIPLimit; i++ {
		if ok, _ := l.allow(ip, t0.Add(time.Duration(i)*rotateGlobalCooldown)); !ok {
			t.Fatalf("第 %d 次 allow 应允许", i+1)
		}
	}
	// t0+1h：t0 的记录恰好过期，剩两条不足配额，应再次允许；
	// 若不清理过期记录仍是三条，会错误拒绝。
	if ok, retry := l.allow(ip, t0.Add(rotatePerIPWindow)); !ok || retry != 0 {
		t.Fatalf("窗口过期后 allow() = (%v, %v), want (true, 0)", ok, retry)
	}
}

// 全局冷却跨 IP 共享：IP A 允许后 IP B 在冷却内被拒绝。
func TestRotationLimiterGlobalSharedAcrossIPs(t *testing.T) {
	t0 := rotationTestBase()
	l := newRotationLimiter()

	if ok, retry := l.allow("192.0.2.30", t0); !ok || retry != 0 {
		t.Fatalf("IP A t0 allow() = (%v, %v), want (true, 0)", ok, retry)
	}
	if ok, retry := l.allow("192.0.2.31", t0.Add(time.Minute)); ok || retry != 4*time.Minute {
		t.Fatalf("IP B t0+1m allow() = (%v, %v), want (false, 4m)", ok, retry)
	}
}

// 两个限制同时挡住时，retryAfter 取较晚的可重试时间。
func TestRotationLimiterBothLimitsBlockedUsesLaterRetry(t *testing.T) {
	t0 := rotationTestBase()
	l := newRotationLimiter()
	const ip = "192.0.2.40"

	for i := 0; i < rotatePerIPLimit; i++ {
		if ok, _ := l.allow(ip, t0.Add(time.Duration(i)*rotateGlobalCooldown)); !ok {
			t.Fatalf("第 %d 次 allow 应允许", i+1)
		}
	}
	// t0+11m：全局冷却剩 4m；IP 窗口最早 t0+1h 才放行，剩 49m。应取较晚的 49m。
	at := t0.Add(11 * time.Minute)
	if ok, retry := l.allow(ip, at); ok || retry != 49*time.Minute {
		t.Fatalf("双重受限 allow() = (%v, %v), want (false, 49m)", ok, retry)
	}
}

// map 超过阈值后，allow 会顺带清扫所有窗口外的 bucket，防止一次性 IP 撑大内存。
func TestRotationLimiterSweepsExpiredIPs(t *testing.T) {
	t0 := rotationTestBase()
	l := newRotationLimiter()

	// 直接填充 >1024 个一次性 IP；走 allow 会受全局冷却限制无法快速铺满。
	for i := 0; i < rotatePerIPMapLimit+1; i++ {
		l.perIP[fmt.Sprintf("198.51.100.%d", i)] = []time.Time{t0}
	}

	// 推进到窗口之外，再 allow 一个全新 IP，触发清扫。
	at := t0.Add(rotatePerIPWindow)
	if ok, retry := l.allow("203.0.113.1", at); !ok || retry != 0 {
		t.Fatalf("窗口外 allow() = (%v, %v), want (true, 0)", ok, retry)
	}
	if got := len(l.perIP); got > 2 {
		t.Fatalf("清扫后 perIP 条目数 = %d, want <= 2", got)
	}
}

// 拒绝不得记账：被全局冷却拒绝的请求不占用该 IP 的配额。
func TestRotationLimiterRejectionNotRecorded(t *testing.T) {
	t0 := rotationTestBase()
	l := newRotationLimiter()
	const ipB = "192.0.2.51"

	if ok, _ := l.allow("192.0.2.50", t0); !ok {
		t.Fatal("IP A 在 t0 应允许")
	}
	if ok, _ := l.allow(ipB, t0.Add(time.Minute)); ok {
		t.Fatal("IP B 在全局冷却内应被拒绝")
	}
	// 若那次拒绝被记账，IP B 在 t0+5m/+10m/+15m 的第三次允许会被配额挡住。
	for i := 1; i <= rotatePerIPLimit; i++ {
		at := t0.Add(time.Duration(i) * rotateGlobalCooldown)
		if ok, retry := l.allow(ipB, at); !ok || retry != 0 {
			t.Fatalf("IP B t0+%v allow() = (%v, %v)；被拒绝的请求不应占用配额",
				at.Sub(t0), ok, retry)
		}
	}
}

func TestLoginLimiterBlocksAfterLimit(t *testing.T) {
	t0 := rotationTestBase()
	l := newLoginLimiter()
	const ip = "192.0.2.60"

	for i := 0; i < loginFailLimit; i++ {
		if l.blocked(ip, t0) {
			t.Fatalf("第 %d 次失败前不应被限制", i+1)
		}
		l.fail(ip, t0)
	}
	if !l.blocked(ip, t0) {
		t.Fatalf("%d 次失败后应被限制", loginFailLimit)
	}
	// 其他 IP 不受影响。
	if l.blocked("192.0.2.61", t0) {
		t.Fatal("不同 IP 不应被连带限制")
	}
}

func TestLoginLimiterWindowExpires(t *testing.T) {
	t0 := rotationTestBase()
	l := newLoginLimiter()
	const ip = "192.0.2.70"

	for i := 0; i < loginFailLimit; i++ {
		l.fail(ip, t0)
	}
	if !l.blocked(ip, t0) {
		t.Fatal("窗口内应被限制")
	}
	// 固定窗口从首次失败起算，窗口外自动解除并删除条目。
	if l.blocked(ip, t0.Add(loginFailWindow)) {
		t.Fatal("窗口过期后应解除限制")
	}
	if _, ok := l.perIP[ip]; ok {
		t.Fatal("过期条目应被删除")
	}
}

func TestLoginLimiterSuccessResets(t *testing.T) {
	t0 := rotationTestBase()
	l := newLoginLimiter()
	const ip = "192.0.2.80"

	for i := 0; i < loginFailLimit; i++ {
		l.fail(ip, t0)
	}
	if !l.blocked(ip, t0) {
		t.Fatal("应先处于限制状态")
	}
	l.succeed(ip)
	if l.blocked(ip, t0) {
		t.Fatal("成功登录应清零失败计数")
	}
}

func TestLoginLimiterSweepsExpiredIPs(t *testing.T) {
	t0 := rotationTestBase()
	l := newLoginLimiter()

	for i := 0; i < loginPerIPMapLimit+1; i++ {
		l.perIP[fmt.Sprintf("198.51.100.%d", i)] = &loginRecord{fails: 1, reset: t0}
	}
	// 推进到窗口外，再记录一次失败触发清扫。
	l.fail("203.0.113.9", t0.Add(loginFailWindow))
	if got := len(l.perIP); got > 2 {
		t.Fatalf("清扫后条目数 = %d, want <= 2", got)
	}
}
