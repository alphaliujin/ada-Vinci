package main

import (
	"bytes"
	"net/http"
	"strings"
	"testing"
)

func TestDashboardServed(t *testing.T) {
	r := startRelay(t, nil)

	// 公开可访问（数据接口仍是鉴权边界）
	resp, body := adminReq(t, r, http.MethodGet, "/", "", nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("仪表盘 = %d, want 200", resp.StatusCode)
	}
	if ct := resp.Header.Get("Content-Type"); !strings.HasPrefix(ct, "text/html") {
		t.Fatalf("Content-Type = %q", ct)
	}
	for _, want := range []string{"EventSource", "/api/events", "/api/machines"} {
		if !bytes.Contains(body, []byte(want)) {
			t.Errorf("页面缺少 %q", want)
		}
	}

	// 未知路径 404（{$} 精确匹配 "/"）
	resp, _ = adminReq(t, r, http.MethodGet, "/nope", "", nil, "")
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("未知路径 = %d, want 404", resp.StatusCode)
	}
}
