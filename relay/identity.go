package main

import (
	"net"
	"strings"
	"unicode"
)

// buildClientID 合成客户端展示标识：client-<公网IP>-<主机名>[-<私网IP>]。
// 公网 IP 取自连接源地址（不可解析时用原值）；主机名清洗后为空回退 unknown-host；
// 私网 IP 仅在 net.ParseIP 校验通过时追加。IPv6 段用 [...] 包裹。
func buildClientID(remoteAddr, hostname, privateIP string) string {
	id := "client-" + formatIDIP(publicHost(remoteAddr)) + "-" + sanitizeHostname(hostname)
	if ip := strings.TrimSpace(privateIP); ip != "" {
		if net.ParseIP(ip) != nil {
			id += "-" + formatIDIP(ip)
		}
	}
	return id
}

// buildMachineID 合成机器展示标识：<公网IP>-<主机名>（<私网IP>）。
// 私网 IP 缺失或非法时省略括号段；主机名清洗后为空回退 unknown-host。
func buildMachineID(remoteAddr, privateIP, hostname string) string {
	id := formatIDIP(publicHost(remoteAddr)) + "-" + sanitizeHostname(hostname)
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

// publicHost 用 net.SplitHostPort 取 host；失败时用去空白的原值；空值返回 "unknown-ip"。
func publicHost(remoteAddr string) string {
	host, _, err := net.SplitHostPort(remoteAddr)
	if err != nil {
		host = strings.TrimSpace(remoteAddr)
	}
	if host == "" {
		return "unknown-ip"
	}
	return host
}

// formatIDIP 含 ':' 的地址用 "[addr]" 包裹。
func formatIDIP(host string) string {
	if strings.Contains(host, ":") {
		return "[" + host + "]"
	}
	return host
}
