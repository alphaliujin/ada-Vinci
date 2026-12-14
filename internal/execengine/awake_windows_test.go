//go:build windows

package execengine

import "testing"

func TestWin32BackendSupportedAndIdle(t *testing.T) {
	b := newPlatformKeepAwakeBackend()
	if !b.Supported() {
		t.Fatal("Windows 平台后端应报告 Supported()==true")
	}
	idle, err := b.Idle()
	if err != nil {
		t.Fatalf("Idle 失败: %v", err)
	}
	if idle < 0 {
		t.Fatalf("Idle 不应为负: %v", idle)
	}
	if b.Locked() {
		t.Skip("需要未锁屏的交互式用户桌面（锁屏或 CI 服务会话会始终返回 locked=true）")
	}
}
