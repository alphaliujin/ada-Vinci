package main

import (
	"net/http/httptest"
	"testing"
)

func TestCrossSiteRequest(t *testing.T) {
	tests := []struct {
		name   string
		sfs    string
		origin string
		host   string
		want   bool
	}{
		{"no headers", "", "", "relay.example.com", false},
		{"same-origin fetch", "same-origin", "https://relay.example.com", "relay.example.com", false},
		{"top-level navigation", "none", "", "relay.example.com", false},
		{"cross-site fetch", "cross-site", "", "relay.example.com", true},
		{"same-site sibling", "same-site", "", "relay.example.com", true},
		{"origin mismatch", "", "https://evil.example", "relay.example.com", true},
		{"origin match", "", "https://relay.example.com", "relay.example.com", false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			r := httptest.NewRequest("POST", "https://"+tt.host+"/api/login", nil)
			r.Host = tt.host
			if tt.sfs != "" {
				r.Header.Set("Sec-Fetch-Site", tt.sfs)
			}
			if tt.origin != "" {
				r.Header.Set("Origin", tt.origin)
			}
			if got := crossSiteRequest(r); got != tt.want {
				t.Fatalf("crossSiteRequest = %v, want %v", got, tt.want)
			}
		})
	}
}

func TestEnsureJSON(t *testing.T) {
	tests := []struct {
		name        string
		contentType string
		wantReject  bool
	}{
		{"empty is compatible", "", false},
		{"json", "application/json", false},
		{"json with charset", "application/json; charset=utf-8", false},
		{"text plain is rejected", "text/plain;charset=UTF-8", true},
		{"form is rejected", "application/x-www-form-urlencoded", true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			r := httptest.NewRequest("POST", "https://relay.example.com/api/login", nil)
			if tt.contentType != "" {
				r.Header.Set("Content-Type", tt.contentType)
			}
			w := httptest.NewRecorder()
			if got := ensureJSON(w, r); got != tt.wantReject {
				t.Fatalf("ensureJSON = %v, want %v", got, tt.wantReject)
			}
		})
	}
}
