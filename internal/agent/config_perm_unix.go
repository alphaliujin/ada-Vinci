//go:build unix

package agent

import (
	"fmt"
	"os"
)

// checkConfigFilePerm 拒绝组或其他用户可读的配置文件：其中含设备 token。
func checkConfigFilePerm(path string) error {
	st, err := os.Stat(path)
	if err != nil {
		return fmt.Errorf("读取配置文件权限失败: %w", err)
	}
	perm := st.Mode().Perm()
	if perm&0o077 != 0 {
		return fmt.Errorf("配置文件 %s 权限过宽（%04o）：包含设备 token，请执行 chmod 600 %s",
			path, perm, path)
	}
	return nil
}
