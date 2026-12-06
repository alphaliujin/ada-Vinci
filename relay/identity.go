package main

import (
	"net"
	"strings"
	"unicode"
)

// buildClientID 合成客户端展示标识：<主机名>（<私网IP>），与机器标识同规则。
// 私网 IP 缺失或非法时省略括号段；主机名清洗后为空回退 unknown-host。
func buildClientID(hostname, privateIP string) string {
	id := sanitizeHostname(hostname)
	if ip := strings.TrimSpace(privateIP); ip != "" {
		if net.ParseIP(ip) != nil {
			id += "（" + formatIDIP(ip) + "）"
		}
	}
	return id
}

// buildMachineID 合成机器展示标识：<主机名>（<私网IP>）。公网 IP 不进入标识（地址列单独展示）。
// 私网 IP 缺失或非法时省略括号段；主机名清洗后为空回退 unknown-host。
func buildMachineID(privateIP, hostname string) string {
	id := sanitizeHostname(hostname)
	if ip := strings.TrimSpace(privateIP); ip != "" {
		if net.ParseIP(ip) != nil {
			id += "（" + formatIDIP(ip) + "）"
		}
	}
	return id
}

// sanitizeHostname 去首尾空白；空白与控制字符替换为 '-'；按 rune 截断到 100 字符；
// 结果为空返回 "unknown-host"。
func sanitizeHostname(s string) string {
	s = strings.TrimSpace(s)
	var b strings.Builder
	for _, r := range s {
		if unicode.IsSpace(r) || unicode.IsControl(r) {
			b.WriteByte('-')
			continue
		}
		b.WriteRune(r)
	}
	out := b.String()
	if runes := []rune(out); len(runes) > 100 {
		out = string(runes[:100])
	}
	if out == "" {
		return "unknown-host"
	}
	return out
}

// formatIDIP 含 ':' 的地址用 "[addr]" 包裹。
func formatIDIP(host string) string {
	if strings.Contains(host, ":") {
		return "[" + host + "]"
	}
	return host
}
