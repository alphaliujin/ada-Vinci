//go:build windows

package execengine

import (
	"fmt"
	"runtime"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

const (
	esSystemRequired  = 0x00000001
	esDisplayRequired = 0x00000002
	esContinuous      = 0x80000000

	desktopReadObjects = 0x0001
	uoiName            = 2

	mouseEventMove = 0x0001
	inputMouse     = 0
)

var (
	awakeUser32   = windows.NewLazySystemDLL("user32.dll")
	awakeKernel32 = windows.NewLazySystemDLL("kernel32.dll")

	procSetThreadExecutionState   = awakeKernel32.NewProc("SetThreadExecutionState")
	procGetTickCount              = awakeKernel32.NewProc("GetTickCount")
	procOpenInputDesktop          = awakeUser32.NewProc("OpenInputDesktop")
	procCloseDesktop              = awakeUser32.NewProc("CloseDesktop")
	procGetUserObjectInformationW = awakeUser32.NewProc("GetUserObjectInformationW")
	procGetLastInputInfo          = awakeUser32.NewProc("GetLastInputInfo")
	procGetCursorPos              = awakeUser32.NewProc("GetCursorPos")
	procSetCursorPos              = awakeUser32.NewProc("SetCursorPos")
	procSendInput                 = awakeUser32.NewProc("SendInput")
)

type winPoint struct {
	X int32
	Y int32
}

type winLastInputInfo struct {
	CbSize uint32
	DwTime uint32
}

// winMouseInput / winInput 对齐 Windows x64 的 MOUSEINPUT / INPUT 布局：
// Type 后 4 字节填充到联合体的 8 字节对齐，uintptr 字段位于偏移 24。
type winMouseInput struct {
	Dx          int32
	Dy          int32
	MouseData   uint32
	DwFlags     uint32
	Time        uint32
	DwExtraInfo uintptr
}

type winInput struct {
	Type uint32
	Mi   winMouseInput
}

// 编译期校验 Windows amd64 C ABI 布局，避免字段/对齐漂移只在运行期暴露。
var (
	winInputProbe         winInput
	winMouseInputProbe    winMouseInput
	winLastInputInfoProbe winLastInputInfo
	_                     [unsafe.Sizeof(winInputProbe) - 40]byte
	_                     [unsafe.Offsetof(winInputProbe.Mi) - 8]byte
	_                     [unsafe.Sizeof(winMouseInputProbe) - 32]byte
	_                     [unsafe.Offsetof(winMouseInputProbe.DwExtraInfo) - 24]byte
	_                     [unsafe.Sizeof(winLastInputInfoProbe) - 8]byte
)

type win32KeepAwakeBackend struct{}

func newPlatformKeepAwakeBackend() keepAwakeBackend {
	return win32KeepAwakeBackend{}
}

func (win32KeepAwakeBackend) Supported() bool { return true }

func (win32KeepAwakeBackend) Locked() bool {
	h, _, _ := procOpenInputDesktop.Call(0, 0, desktopReadObjects)
	if h == 0 {
		return true
	}
	defer procCloseDesktop.Call(h)

	var buf [256]uint16
	var needed uint32
	r, _, _ := procGetUserObjectInformationW.Call(
		h,
		uoiName,
		uintptr(unsafe.Pointer(&buf[0])),
		uintptr(len(buf)*2),
		uintptr(unsafe.Pointer(&needed)),
	)
	runtime.KeepAlive(&buf)
	runtime.KeepAlive(&needed)
	if r == 0 {
		return true
	}
	name := windows.UTF16ToString(buf[:])
	if name == "" {
		return true
	}
	return !desktopNameIsUnlocked(name)
}

func (win32KeepAwakeBackend) Idle() (time.Duration, error) {
	info := winLastInputInfo{CbSize: uint32(unsafe.Sizeof(winLastInputInfo{}))}
	r, _, err := procGetLastInputInfo.Call(uintptr(unsafe.Pointer(&info)))
	runtime.KeepAlive(&info)
	if r == 0 {
		return 0, fmt.Errorf("GetLastInputInfo 失败: %w", err)
	}
	tick, _, _ := procGetTickCount.Call()
	return idleFromTicks(info.DwTime, uint32(tick)), nil
}

func (win32KeepAwakeBackend) Pulse() error {
	var saved winPoint
	if r, _, err := procGetCursorPos.Call(uintptr(unsafe.Pointer(&saved))); r == 0 {
		return fmt.Errorf("GetCursorPos 失败: %w", err)
	}
	runtime.KeepAlive(&saved)

	inputs := [2]winInput{
		{Type: inputMouse, Mi: winMouseInput{Dx: 1, DwFlags: mouseEventMove}},
		{Type: inputMouse, Mi: winMouseInput{Dx: -1, DwFlags: mouseEventMove}},
	}
	sent, _, err := procSendInput.Call(
		uintptr(len(inputs)),
		uintptr(unsafe.Pointer(&inputs[0])),
		unsafe.Sizeof(inputs[0]),
	)
	runtime.KeepAlive(inputs)
	if sent != uintptr(len(inputs)) {
		restoreCursor(saved)
		return fmt.Errorf("SendInput 发送 %d/%d: %w", sent, len(inputs), err)
	}

	var now winPoint
	if r, _, _ := procGetCursorPos.Call(uintptr(unsafe.Pointer(&now))); r != 0 {
		runtime.KeepAlive(&now)
		if now.X != saved.X || now.Y != saved.Y {
			if rr, _, serr := procSetCursorPos.Call(uintptr(saved.X), uintptr(saved.Y)); rr == 0 {
				return fmt.Errorf("SetCursorPos 复位失败: %w", serr)
			}
		}
	}
	return nil
}

func restoreCursor(saved winPoint) {
	var now winPoint
	if r, _, _ := procGetCursorPos.Call(uintptr(unsafe.Pointer(&now))); r != 0 {
		runtime.KeepAlive(&now)
		if now.X != saved.X || now.Y != saved.Y {
			procSetCursorPos.Call(uintptr(saved.X), uintptr(saved.Y))
		}
	}
}

func (win32KeepAwakeBackend) EnterExecutionState() error {
	r, _, err := procSetThreadExecutionState.Call(
		uintptr(esContinuous | esSystemRequired | esDisplayRequired),
	)
	if r == 0 {
		return fmt.Errorf("SetThreadExecutionState 失败: %w", err)
	}
	return nil
}

func (win32KeepAwakeBackend) LeaveExecutionState() {
	procSetThreadExecutionState.Call(uintptr(esContinuous))
}
