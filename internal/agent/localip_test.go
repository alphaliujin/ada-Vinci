package agent

import (
	"net"
	"testing"
)

func TestIsPrivateIPv4(t *testing.T) {
	tests := []struct {
		addr string
		want bool
	}{
		{"10.0.0.1", true},
		{"172.16.0.1", true},
		{"172.31.255.255", true},
		{"172.32.0.1", false},
		{"192.168.1.1", true},
		{"8.8.8.8", false},
		{"127.0.0.1", false},
		{"169.254.1.1", false},
		{"::1", false},
		{"fd00::1", false},
	}
	for _, tt := range tests {
		if got := isPrivateIPv4(net.ParseIP(tt.addr)); got != tt.want {
			t.Errorf("isPrivateIPv4(%s) = %v, want %v", tt.addr, got, tt.want)
		}
	}
}

func TestFirstPrivateIPv4(t *testing.T) {
	if got := firstPrivateIPv4([]string{"8.8.8.8", "192.168.31.94"}); got != "192.168.31.94" {
		t.Errorf("firstPrivateIPv4 = %q, want 192.168.31.94", got)
	}
	if got := firstPrivateIPv4([]string{"not-an-ip", "10.1.2.3"}); got != "10.1.2.3" {
		t.Errorf("firstPrivateIPv4 应跳过非法项，got %q", got)
	}
	if got := firstPrivateIPv4(nil); got != "" {
		t.Errorf("firstPrivateIPv4(nil) = %q, want 空", got)
	}
}
