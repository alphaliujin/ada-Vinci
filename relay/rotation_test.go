package main

import (
	"testing"
	"time"
)

func TestPendingRotationStoreTakeAndClear(t *testing.T) {
	p := newPendingRotationStore()
	now := time.Date(2026, 12, 13, 10, 0, 0, 0, time.UTC)

	code, err := p.create("new-token", now)
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	if len(code) != rotationCodeLength {
		t.Fatalf("确认码长度 = %d, want %d", len(code), rotationCodeLength)
	}

	if _, ok := p.take("wrong-code", now); ok {
		t.Fatal("错误确认码不应通过")
	}
	if got, ok := p.take(code, now); !ok || got != "new-token" {
		t.Fatalf("take = (%q, %v), want (new-token, true)", got, ok)
	}
	// take 不消费记录：落盘失败后允许用同一确认码重试。
	if got, ok := p.take(code, now); !ok || got != "new-token" {
		t.Fatalf("重复 take = (%q, %v), want (new-token, true)", got, ok)
	}

	p.clear()
	if _, ok := p.take(code, now); ok {
		t.Fatal("clear 后确认码不应再通过")
	}
}

func TestPendingRotationStoreExpires(t *testing.T) {
	p := newPendingRotationStore()
	now := time.Date(2026, 12, 13, 10, 0, 0, 0, time.UTC)

	code, err := p.create("new-token", now)
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	if _, ok := p.take(code, now.Add(rotationCodeTTL-time.Second)); !ok {
		t.Fatal("有效期内确认码应通过")
	}
	if _, ok := p.take(code, now.Add(rotationCodeTTL)); ok {
		t.Fatal("TTL 到期后确认码不应通过")
	}
}

func TestPendingRotationStoreNewRequestReplacesOld(t *testing.T) {
	p := newPendingRotationStore()
	now := time.Date(2026, 12, 13, 10, 0, 0, 0, time.UTC)

	first, err := p.create("token-1", now)
	if err != nil {
		t.Fatalf("create first: %v", err)
	}
	second, err := p.create("token-2", now)
	if err != nil {
		t.Fatalf("create second: %v", err)
	}
	if _, ok := p.take(first, now); ok {
		t.Fatal("新请求应使旧确认码失效")
	}
	if got, ok := p.take(second, now); !ok || got != "token-2" {
		t.Fatalf("take second = (%q, %v), want (token-2, true)", got, ok)
	}
}
