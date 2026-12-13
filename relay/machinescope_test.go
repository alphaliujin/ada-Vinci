package main

import (
	"fmt"
	"strings"
	"testing"
)

func TestParseMachineTokenHashes(t *testing.T) {
	a := strings.Repeat("a", 64)
	b := strings.Repeat("b", 64)

	if got, err := parseMachineTokenHashes(nil); err != nil || len(got) != 0 {
		t.Fatalf("空输入 = (%v, %v), want 空 map", got, err)
	}
	got, err := parseMachineTokenHashes([]string{" " + a + " , " + b + " "})
	if err != nil || len(got) != 2 {
		t.Fatalf("合法输入 = (%v, %v), want 2 项", got, err)
	}
	if _, ok := got[a]; !ok {
		t.Fatal("缺少哈希 a")
	}
	if got, err := parseMachineTokenHashes([]string{a + "," + a}); err != nil || len(got) != 1 {
		t.Fatalf("重复哈希应折叠，实际 = (%v, %v)", got, err)
	}

	bad := []string{
		strings.Repeat("A", 64), // 大写
		strings.Repeat("a", 63), // 长度不足
		strings.Repeat("g", 64), // 非 hex
	}
	for _, raw := range bad {
		if _, err := parseMachineTokenHashes([]string{raw}); err != errInvalidMachineTokenHashes {
			t.Fatalf("非法哈希 %q 的 err = %v, want errInvalidMachineTokenHashes", raw, err)
		}
	}

	many := make([]string, maxMachineTokenHashes+1)
	for i := range many {
		many[i] = fmt.Sprintf("%064x", i)
	}
	if _, err := parseMachineTokenHashes([]string{strings.Join(many, ",")}); err != errInvalidMachineTokenHashes {
		t.Fatalf("超限 err = %v, want errInvalidMachineTokenHashes", err)
	}
}

func TestValidateMachineTokenHashes(t *testing.T) {
	a := strings.Repeat("a", 64)
	b := strings.Repeat("b", 64)

	got, err := validateMachineTokenHashes([]string{a, a, b})
	if err != nil || len(got) != 2 {
		t.Fatalf("合法列表 = (%v, %v), want 2 项", got, err)
	}
	if _, err := validateMachineTokenHashes([]string{""}); err != errInvalidMachineTokenHashes {
		t.Fatalf("空项 err = %v, want errInvalidMachineTokenHashes", err)
	}
	if _, err := validateMachineTokenHashes([]string{strings.Repeat("A", 64)}); err != errInvalidMachineTokenHashes {
		t.Fatalf("大写 err = %v, want errInvalidMachineTokenHashes", err)
	}
}
