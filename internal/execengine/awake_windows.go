//go:build windows

package execengine

// Task 2 将替换为真实 Win32 后端；先保持各平台构建与工具契约可用。
func newPlatformKeepAwakeBackend() keepAwakeBackend {
	return unsupportedKeepAwakeBackend{}
}
