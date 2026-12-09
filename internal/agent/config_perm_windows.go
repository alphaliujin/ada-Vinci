//go:build windows

package agent

// checkConfigFilePerm Windows 无 POSIX 权限位，配置文件的访问控制依赖 ACL。
func checkConfigFilePerm(string) error { return nil }
