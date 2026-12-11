package main

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"testing"
)

type fakeMetrics struct {
	m   hostMetrics
	err error
}

func (f *fakeMetrics) snapshot(context.Context) (hostMetrics, error) { return f.m, f.err }

func TestHostMetricsAPI(t *testing.T) {
	m := hostMetrics{
		CPUPercent: 12.5, CPUAvailable: true,
		MemTotal: 100, MemUsed: 40, MemPercent: 40,
		DiskTotal: 200, DiskUsed: 50, DiskPercent: 25,
		NetAvailable: true, LoadAvailable: true, UptimeSeconds: 99,
	}
	srv := newServer(testConfig(), slog.New(slog.NewTextHandler(io.Discard, nil)),
		ServerDeps{Metrics: &fakeMetrics{m: m}})
	ts := rotateHTTP(t, srv)

	resp, _ := httpReq(t, ts.URL, http.MethodGet, "/api/host-metrics", "", nil, "")
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("未鉴权 = %d, want 401", resp.StatusCode)
	}

	resp, body := httpReq(t, ts.URL, http.MethodGet, "/api/host-metrics", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("鉴权后 = %d (%s)", resp.StatusCode, body)
	}
	for _, want := range []string{
		`"cpu_percent":12.5`, `"mem_percent":40`, `"disk_percent":25`, `"uptime_seconds":99`,
	} {
		if !strings.Contains(string(body), want) {
			t.Fatalf("响应缺少 %s: %s", want, body)
		}
	}
}

func TestHostMetricsAPIError(t *testing.T) {
	srv := newServer(testConfig(), slog.New(slog.NewTextHandler(io.Discard, nil)),
		ServerDeps{Metrics: &fakeMetrics{err: errors.New("boom")}})
	ts := rotateHTTP(t, srv)

	resp, body := httpReq(t, ts.URL, http.MethodGet, "/api/host-metrics", testAdminToken, nil, "")
	if resp.StatusCode != http.StatusInternalServerError {
		t.Fatalf("采集失败 = %d (%s), want 500", resp.StatusCode, body)
	}
	if !strings.Contains(string(body), "metrics unavailable") {
		t.Fatalf("错误体 = %s", body)
	}
}
