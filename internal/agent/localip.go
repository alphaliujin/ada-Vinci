package agent

import "net"

// privateIPv4 返回本机首选私网 IPv4；取不到返回空串（注册照常进行）。
func privateIPv4() string {
	if ip := egressIPv4(); ip != "" {
		return ip
	}
	return firstPrivateIPv4(interfaceIPv4s())
}

// egressIPv4 让内核按路由表选出口地址；UDP 拨号不发送任何数据。
// 只在结果属于 RFC1918 时采用，避免把公网出口地址误当私网 IP。
func egressIPv4() string {
	conn, err := net.Dial("udp4", "192.0.2.1:9") // TEST-NET-1，仅触发路由选择
	if err != nil {
		return ""
	}
	defer conn.Close()
	addr, ok := conn.LocalAddr().(*net.UDPAddr)
	if !ok || addr.IP == nil {
		return ""
	}
	ip := addr.IP.To4()
	if ip == nil || !isPrivateIPv4(ip) {
		return ""
	}
	return ip.String()
}

// interfaceIPv4s 收集 up、非回环接口的 IPv4（跳过 loopback 与 link-local）。
func interfaceIPv4s() []string {
	ifaces, err := net.Interfaces()
	if err != nil {
		return nil
	}
	var out []string
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, addr := range addrs {
			ipnet, ok := addr.(*net.IPNet)
			if !ok {
				continue
			}
			ip := ipnet.IP.To4()
			if ip == nil || ip.IsLoopback() || ip.IsLinkLocalUnicast() {
				continue
			}
			out = append(out, ip.String())
		}
	}
	return out
}

// firstPrivateIPv4 返回候选列表里第一个合法私网 IPv4；没有返回空串。
func firstPrivateIPv4(addrs []string) string {
	for _, s := range addrs {
		ip := net.ParseIP(s).To4()
		if ip != nil && isPrivateIPv4(ip) {
			return ip.String()
		}
	}
	return ""
}

// isPrivateIPv4 判断 RFC1918 私网 IPv4（10/8、172.16/12、192.168/16）。
func isPrivateIPv4(ip net.IP) bool {
	ip = ip.To4()
	if ip == nil {
		return false
	}
	return ip[0] == 10 ||
		(ip[0] == 172 && ip[1] >= 16 && ip[1] <= 31) ||
		(ip[0] == 192 && ip[1] == 168)
}
