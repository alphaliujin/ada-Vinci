package main

import (
	"strings"
	"testing"
)

func TestBuildClientID(t *testing.T) {
	tests := []struct {
		name, hostname, privateIP, want string
	}{
		{"IPv4 全字段", "alpha-macbook.local", "192.168.1.23", "alpha-macbook.local（192.168.1.23）"},
		{"空私网 IP", "mac", "", "mac"},
		{"空主机名", "", "192.168.1.23", "unknown-host（192.168.1.23）"},
		{"非法私网 IP", "mac", "not-an-ip", "mac"},
		{"空白与控制字符", "my host\tname", "", "my-host-name"},
		{"私网 IPv6", "mac", "fd00::5", "mac（[fd00::5]）"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := buildClientID(tt.hostname, tt.privateIP); got != tt.want {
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
	got := buildClientID(strings.Repeat("机", 120), "")
	want := strings.Repeat("机", 100)
	if got != want {
		t.Fatalf("buildClientID = %q, want %q", got, want)
	}
}
