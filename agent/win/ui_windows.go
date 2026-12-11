//go:build windows

package main

import (
	"fmt"
	"runtime"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	user32 = windows.NewLazySystemDLL("user32.dll")
	gdi32  = windows.NewLazySystemDLL("gdi32.dll")

	pRegisterClassExW              = user32.NewProc("RegisterClassExW")
	pCreateWindowExW               = user32.NewProc("CreateWindowExW")
	pDefWindowProcW                = user32.NewProc("DefWindowProcW")
	pDestroyWindow                 = user32.NewProc("DestroyWindow")
	pGetMessageW                   = user32.NewProc("GetMessageW")
	pTranslateMessage              = user32.NewProc("TranslateMessage")
	pDispatchMessageW              = user32.NewProc("DispatchMessageW")
	pPostQuitMessage               = user32.NewProc("PostQuitMessage")
	pSetTimer                      = user32.NewProc("SetTimer")
	pSetWindowTextW                = user32.NewProc("SetWindowTextW")
	pSendMessageW                  = user32.NewProc("SendMessageW")
	pGetSysColorBrush              = user32.NewProc("GetSysColorBrush")
	pSetProcessDpiAwarenessContext = user32.NewProc("SetProcessDpiAwarenessContext")
	pGetStockObject                = gdi32.NewProc("GetStockObject")
	pMessageBoxW                   = user32.NewProc("MessageBoxW")
)

const (
	// MessageBoxW 的按钮与图标标志。
	mbOK        = 0x00000000
	mbIconError = 0x00000010
)

const (
	WM_DESTROY       = 0x0002
	WM_GETTEXTLENGTH = 0x000E
	WM_SETFONT       = 0x0030
	WM_COMMAND       = 0x0111
	WM_TIMER         = 0x0113

	WS_OVERLAPPEDWINDOW = 0x00CF0000
	WS_VISIBLE          = 0x10000000
	WS_CHILD            = 0x40000000
	WS_VSCROLL          = 0x00200000

	ES_MULTILINE   = 0x0004
	ES_AUTOVSCROLL = 0x0040 // 注意：不是 0x0080（那是 ES_AUTOHSCROLL）
	ES_READONLY    = 0x0800

	DEFAULT_GUI_FONT = 17 // wingdi.h；DEFAULT_GUI_FONT 可显示 CJK
	COLOR_BTNFACE    = 15 // winuser.h

	EM_SETSEL      = 0x00B1
	EM_SCROLLCARET = 0x00B7
	EM_REPLACESEL  = 0x00C2

	// WM_COMMAND 的 LOWORD(wParam) 是控件 ID，HIWORD(wParam) 是通知码。
	BN_CLICKED = 0
	idReload   = 1001
	idExit     = 1002

	timerID = 1

	// maxLogChars EDIT 文本上限（UTF-16 代码单元）。EDIT 内容无界增长时每次
	// EM_REPLACESEL 都可能触发全量重排，UI 越来越卡；且控件有硬性文本上限，
	// 到顶后追加全部失败、日志窗冻结。超限时从头裁到一半再整体重建，
	// 平摊到每行仍是 O(1) 追加。
	maxLogChars = 60000

	// maxLogLineChars 单行上限（含 "\r\n" 恰好为 maxLogChars/2）。没有它时，
	// 单条超长行（如整段堆栈拼成一行）会让 trimLog 丢光所有行仍超阈值，
	// 日志窗被清空且重建后照样超限。
	maxLogLineChars = maxLogChars/2 - 2 // 预留 1 个 UTF-16 单元给省略号
)

type wndClassExW struct {
	Size, Style                uint32
	WndProc                    uintptr
	ClsExtra, WndExtra         int32
	Instance, Icon, Cursor, Bg windows.Handle
	MenuName, ClassName        *uint16
	IconSm                     windows.Handle
}

type point struct{ X, Y int32 }

type msg struct {
	Hwnd    windows.HWND
	Message uint32
	WParam  uintptr
	LParam  uintptr
	Time    uint32
	Pt      point
}

// appUI 持控件句柄与回调；只在 UI 线程（消息循环 goroutine）触碰。
// hwndTitle 是主窗口句柄（setWindowTitle 用 SetWindowText 改标题），
// 其余为子控件。logLines/logChars 是 EDIT 内容的 Go 侧镜像，供超限裁剪使用。
type appUI struct {
	hwndTitle    windows.HWND // 主窗口句柄（setWindowTitle 改标题）
	hwndStatus   windows.HWND
	hwndAttached windows.HWND
	hwndInfo     windows.HWND
	hwndLastErr  windows.HWND
	hwndLog      windows.HWND
	hwndReload   windows.HWND
	hwndExit     windows.HWND
	onTimer      func()
	onReload     func()
	logLines     []string
	logChars     int // 镜像文本的 UTF-16 代码单元数
}

func (u *appUI) wndProc(hwnd windows.HWND, msg uint32, wp, lp uintptr) uintptr {
	switch msg {
	case WM_TIMER:
		if wp == timerID && u.onTimer != nil {
			u.onTimer()
		}
		return 0
	case WM_COMMAND:
		// 低字是控件 ID，高字是通知码；只响应按钮点击。
		if uint16(wp>>16) != BN_CLICKED {
			return 0
		}
		switch uint16(wp & 0xffff) {
		case idReload:
			if u.onReload != nil {
				u.onReload()
			}
		case idExit:
			// 销毁主窗口触发 WM_DESTROY → PostQuitMessage，消息循环返回后
			// main 走与关窗相同的 host.Stop 收尾路径。
			pDestroyWindow.Call(uintptr(hwnd))
		}
		return 0
	case WM_DESTROY:
		pPostQuitMessage.Call(0)
		return 0
	}
	r, _, _ := pDefWindowProcW.Call(uintptr(hwnd), uintptr(msg), wp, lp)
	return r
}

// toUTF16 转换出的缓冲在堆上：凡经 LazyProc.Call 传入 Win32 的，必须把
// 指针提为局部变量并在调用后 runtime.KeepAlive，避免 GC 在调用期间回收。
func toUTF16(s string) *uint16 { return windows.StringToUTF16Ptr(s) }

func (u *appUI) setText(h windows.HWND, s string) {
	p := toUTF16(s)
	pSetWindowTextW.Call(uintptr(h), uintptr(unsafe.Pointer(p)))
	runtime.KeepAlive(p)
}

func (u *appUI) setStatus(relay, attached, info, lastError string) {
	u.setText(u.hwndStatus, relay)
	u.setText(u.hwndAttached, attached)
	u.setText(u.hwndInfo, info)
	u.setText(u.hwndLastErr, lastError)
}

// utf16Len UTF-16 代码单元数（EDIT 的文本长度语义；非 BMP 字符占 2）。
func utf16Len(s string) int {
	n := 0
	for _, r := range s {
		if r >= 0x10000 {
			n += 2
		} else {
			n++
		}
	}
	return n
}

// clampLogLine 把超长行截断到 maxLogLineChars（按 UTF-16 单元计，保留行首
// 且不劈开代理对），末尾以省略号标注。
func clampLogLine(s string) string {
	if utf16Len(s) <= maxLogLineChars {
		return s
	}
	n := 0
	for i, r := range s {
		w := 1
		if r >= 0x10000 {
			w = 2
		}
		if n+w > maxLogLineChars-1 { // 留 1 单元给 "…"
			return s[:i] + "…"
		}
		n += w
	}
	return s
}

// appendLog 批量追加日志行：整批只做一次「取长度 + 定位 + 插入」。
// 逐行 SendMessage 会让积压（启动阶段、长时间最小化后恢复）时每次插入都
// 触发一次 EDIT 排版，窗口明显卡顿。超限时仍是整窗重建。
func (u *appUI) appendLog(lines []string) {
	if len(lines) == 0 {
		return
	}
	var batch strings.Builder
	for _, l := range lines {
		clamped := clampLogLine(l)
		u.logLines = append(u.logLines, clamped)
		u.logChars += utf16Len(clamped) + 2 // "\r\n"
		batch.WriteString(clamped)
		batch.WriteString("\r\n")
	}
	if u.logChars > maxLogChars {
		u.trimLog()
		u.rebuildLog()
		return
	}
	end, _, _ := pSendMessageW.Call(uintptr(u.hwndLog), WM_GETTEXTLENGTH, 0, 0)
	pSendMessageW.Call(uintptr(u.hwndLog), EM_SETSEL, end, end)
	p := toUTF16(batch.String())
	pSendMessageW.Call(uintptr(u.hwndLog), EM_REPLACESEL, 0, uintptr(unsafe.Pointer(p)))
	runtime.KeepAlive(p)
}

// trimLog 丢弃头部行直到剩一半上限，避免每来一行就全量重建一次。
// 单行已被 clampLogLine 限制在 maxLogLineChars，不会出现「丢空仍超限」。
func (u *appUI) trimLog() {
	for len(u.logLines) > 0 && u.logChars > maxLogChars/2 {
		u.logChars -= utf16Len(u.logLines[0]) + 2
		u.logLines = u.logLines[1:]
	}
}

func (u *appUI) rebuildLog() {
	var b strings.Builder
	b.Grow(u.logChars)
	for _, l := range u.logLines {
		b.WriteString(l)
		b.WriteString("\r\n")
	}
	u.setText(u.hwndLog, b.String())
	end, _, _ := pSendMessageW.Call(uintptr(u.hwndLog), WM_GETTEXTLENGTH, 0, 0)
	pSendMessageW.Call(uintptr(u.hwndLog), EM_SETSEL, end, end)
	pSendMessageW.Call(uintptr(u.hwndLog), EM_SCROLLCARET, 0, 0)
}

// theUI 包级单例：runUI 创建控件后赋值；main 的 onTimer 经
// setStatusLines/setWindowTitle/appendLogLine 薄封装访问，控件未就绪时安全空转。
var theUI *appUI

func setStatusLines(relay, attached, info, lastError string) {
	if theUI != nil {
		theUI.setStatus(relay, attached, info, lastError)
	}
}

// setWindowTitle 改主窗口标题；机器名变化（含配置重载后换名）时调用。
func setWindowTitle(title string) {
	if theUI != nil {
		theUI.setText(theUI.hwndTitle, title)
	}
}

func appendLogLine(line string) {
	if theUI != nil {
		theUI.appendLog([]string{line})
	}
}

// appendLogLines 批量追加（一次排版）；控件未就绪时安全空转。
func appendLogLines(lines []string) {
	if theUI != nil && len(lines) > 0 {
		theUI.appendLog(lines)
	}
}

// showFatalError 在窗口尚未创建（或初始化失败）时把致命错误直接展示给用户：
// GUI 子系统没有控制台，日志文件也可能打不开。窗口过程无关，任何时刻可用。
func showFatalError(title, text string) {
	t := toUTF16(title)
	m := toUTF16(text)
	pMessageBoxW.Call(0, uintptr(unsafe.Pointer(m)), uintptr(unsafe.Pointer(t)), mbOK|mbIconError)
	runtime.KeepAlive(t)
	runtime.KeepAlive(m)
}

// runUI 创建主窗口与控件并进入消息循环，阻塞至关窗。onTimer 由
// SetTimer(250ms) 在 UI 线程周期回调；进入循环前先调用一次完成首帧渲染。
// onReload 由「重新加载配置」按钮的 WM_COMMAND 在 UI 线程触发，调用方
// 必须自行转入后台（重载会停止并重启 agent）。初始标题由调用方给出；
// 机器名变化后由 main 经 setWindowTitle 更新。
func runUI(title string, onTimer, onReload func()) error {
	// Win32 把 WM_TIMER/WM_PAINT/WM_DESTROY 投递到创建窗口的线程队列：消息循环
	// 必须固定在同一 OS 线程上。Go 1.27 的 runtime.main 会在 main_main 前解除
	// 主线程锁定；不重新锁定则 GetMessageW 阻塞期间 goroutine 可迁移到别的线程，
	// 窗口因收不到消息而冻结。
	runtime.LockOSThread()

	// spec §5.2：启动即 SYSTEM_AWARE（DPI_AWARENESS_CONTEXT_SYSTEM_AWARE = -2）。
	// 该导出仅 Win10 1607+ 存在：老系统 Find 失败时静默跳过。
	if err := pSetProcessDpiAwarenessContext.Find(); err == nil {
		pSetProcessDpiAwarenessContext.Call(^uintptr(1))
	}

	var hInst windows.Handle
	if err := windows.GetModuleHandleEx(0, nil, &hInst); err != nil {
		return fmt.Errorf("GetModuleHandleEx 失败: %w", err)
	}

	ui := &appUI{onTimer: onTimer, onReload: onReload}

	className := toUTF16("AgentWinWnd")
	bgBrush, _, _ := pGetSysColorBrush.Call(COLOR_BTNFACE)
	wc := &wndClassExW{
		Size:      uint32(unsafe.Sizeof(wndClassExW{})),
		WndProc:   windows.NewCallback(ui.wndProc),
		Instance:  hInst,
		Bg:        windows.Handle(bgBrush),
		ClassName: className,
	}
	r, _, callErr := pRegisterClassExW.Call(uintptr(unsafe.Pointer(wc)))
	runtime.KeepAlive(wc)
	runtime.KeepAlive(className)
	if r == 0 {
		return fmt.Errorf("RegisterClassExW 失败: %w", callErr)
	}

	titlePtr := toUTF16(title)
	r, _, callErr = pCreateWindowExW.Call(0,
		uintptr(unsafe.Pointer(className)),
		uintptr(unsafe.Pointer(titlePtr)),
		WS_OVERLAPPEDWINDOW|WS_VISIBLE,
		64, 64, 760, 520,
		0, 0, uintptr(hInst), 0)
	runtime.KeepAlive(className)
	runtime.KeepAlive(titlePtr)
	if r == 0 {
		return fmt.Errorf("CreateWindowExW 主窗口失败: %w", callErr)
	}
	hwnd := windows.HWND(r)
	ui.hwndTitle = hwnd // 保存主窗口句柄，供 setWindowTitle 改标题

	// createChild 的 id 作为 hMenu 传入：控件 ID 会随 WM_COMMAND 的
	// LOWORD(wParam) 回到窗口过程（按钮靠它识别）。
	createChild := func(class, text string, style, x, y, w, h, id uintptr) (windows.HWND, error) {
		cp := toUTF16(class)
		tp := toUTF16(text)
		r, _, callErr := pCreateWindowExW.Call(0,
			uintptr(unsafe.Pointer(cp)),
			uintptr(unsafe.Pointer(tp)),
			WS_CHILD|WS_VISIBLE|style,
			x, y, w, h,
			uintptr(hwnd), id, uintptr(hInst), 0)
		runtime.KeepAlive(cp)
		runtime.KeepAlive(tp)
		if r == 0 {
			// 控件句柄为 0 时后续 UI 操作会静默落在无效句柄上，必须报错。
			return 0, fmt.Errorf("CreateWindowExW %s 控件失败: %w", class, callErr)
		}
		return windows.HWND(r), nil
	}

	var err error
	if ui.hwndStatus, err = createChild("STATIC", "中转连接: …", 0, 16, 12, 580, 24, 0); err != nil {
		return err
	}
	if ui.hwndAttached, err = createChild("STATIC", "本地接入: …", 0, 16, 40, 580, 24, 0); err != nil {
		return err
	}
	if ui.hwndInfo, err = createChild("STATIC", "机器: …    版本: …", 0, 16, 68, 712, 24, 0); err != nil {
		return err
	}
	if ui.hwndLastErr, err = createChild("STATIC", "", 0, 16, 96, 712, 24, 0); err != nil {
		return err
	}
	if ui.hwndReload, err = createChild("BUTTON", "重新加载配置", 0, 608, 12, 120, 26, idReload); err != nil {
		return err
	}
	if ui.hwndExit, err = createChild("BUTTON", "退出", 0, 608, 44, 120, 26, idExit); err != nil {
		return err
	}
	// 760×520 的客户区在 96 DPI 下约 744×481（去掉 16px 边框与 23px 标题栏）：
	// 状态区占 y=12..120，右侧两行放「重新加载配置」「退出」，日志 EDIT 从
	// y=128 起，高 344（底边 472，留 9px 余量），已是该布局能给出的最大日志区域。
	if ui.hwndLog, err = createChild("EDIT", "",
		ES_MULTILINE|ES_READONLY|ES_AUTOVSCROLL|WS_VSCROLL, 16, 128, 712, 344, 0); err != nil {
		return err
	}

	font, _, _ := pGetStockObject.Call(DEFAULT_GUI_FONT)
	for _, h := range []windows.HWND{
		ui.hwndStatus, ui.hwndAttached, ui.hwndInfo, ui.hwndLastErr, ui.hwndLog, ui.hwndReload, ui.hwndExit,
	} {
		pSendMessageW.Call(uintptr(h), WM_SETFONT, font, 1)
	}

	theUI = ui
	if ui.onTimer != nil {
		ui.onTimer() // 首帧立即渲染，避免占位文案滞留到首个 WM_TIMER
	}

	pSetTimer.Call(uintptr(hwnd), timerID, 250, 0)

	// 消息结构体放堆上：DispatchMessageW 回调期间可能触发 goroutine 栈增长，
	// 栈上的 MSG 会随栈拷贝移动而失效；堆对象不会被 GC 移动。
	m := new(msg)
	for {
		r, _, _ := pGetMessageW.Call(uintptr(unsafe.Pointer(m)), 0, 0, 0)
		if int32(r) <= 0 { // 0 = WM_QUIT，-1 = 错误：均退出消息循环
			return nil
		}
		pTranslateMessage.Call(uintptr(unsafe.Pointer(m)))
		pDispatchMessageW.Call(uintptr(unsafe.Pointer(m)))
		runtime.KeepAlive(m)
	}
}
