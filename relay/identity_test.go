package main

import (
	"strings"
	"testing"
)

func TestBuildClientID(t *testing.T) {
	tests := []struct {
		name, remote, hostname, privateIP, want string
	}{
		{"IPv4 全字段", "203.0.113.5:51234", "alpha-macbook.local", "192.168.1.23", "client-203.0.113.5-alpha-macbook.local-192.168.1.23"},
		{"IPv6 公网", "[2001:db8::1]:51234", "mac", "", "client-[2001:db8::1]-mac"},
		{"空主机名", "203.0.113.5:1", "", "", "client-203.0.113.5-unknown-host"},
		{"非法私网 IP", "203.0.113.5:1", "mac", "not-an-ip", "client-203.0.113.5-mac"},
		{"源地址无端口", "203.0.113.5", "mac", "", "client-203.0.113.5-mac"},
		{"空源地址", "", "mac", "", "client-unknown-ip-mac"},
		{"空白与控制字符", "10.0.0.1:1", "my host\tname", "", "client-10.0.0.1-my-host-name"},
		{"私网 IPv6", "203.0.113.5:1", "mac", "fd00::5", "client-203.0.113.5-mac-[fd00::5]"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := buildClientID(tt.remote, tt.hostname, tt.privateIP); got != tt.want {
				t.Fatalf("buildClientID = %q, want %q", got, tt.want)
			}
		})
	}
}

func TestBuildMachineID(t *testing.T) {
	tests := []struct {
		name, privateIP, hostname, want string
	}{
		{"IPv4 全字段", "192.168.1.23", "DESKTOP-ABC", "DESKTOP-ABC（192.168.1.23）"},
		{"无私网 IP", "", "DESKTOP-ABC", "DESKTOP-ABC"},
		{"非法私网 IP", "not-an-ip", "DESKTOP-ABC", "DESKTOP-ABC"},
		{"空主机名", "192.168.1.23", "", "unknown-host（192.168.1.23）"},
		{"私网 IPv6", "fd00::5", "mac", "mac（[fd00::5]）"},
		{"空白与控制字符", "", "my host\tname", "my-host-name"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := buildMachineID(tt.privateIP, tt.hostname); got != tt.want {
				t.Fatalf("buildMachineID = %q, want %q", got, tt.want)
			}
		})
	}
}

func TestBuildClientIDTruncatesHostnameByRune(t *testing.T) {
	got := buildClientID("10.0.0.1:1", strings.Repeat("机", 120), "")
	want := "client-10.0.0.1-" + strings.Repeat("机", 100)
	if got != want {
		t.Fatalf("buildClientID = %q, want %q", got, want)
	}
}
