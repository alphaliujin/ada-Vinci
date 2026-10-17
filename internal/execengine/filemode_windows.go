//go:build windows

package execengine

import "io/fs"

// fileModeString Windows 无 POSIX 权限位：按 目录/只读/普通文件 三态归类。
func fileModeString(fm fs.FileMode) string {
	switch {
	case fm.IsDir():
		return "dir"
	case fm.Perm()&0o200 == 0:
		return "ro"
	default:
		return "file"
	}
}
