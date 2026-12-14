package execengine

import (
	"errors"
	"strings"
	"sync"
	"testing"
	"time"
)

// fakeKeepAwakeBackend 假后端：记录调用并模拟锁屏/空闲/错误，绝不触碰真实桌面。
type fakeKeepAwakeBackend struct {
	mu        sync.Mutex
	locked    bool
	idle      time.Duration
	pulseErr  error
	enterErr  error
	pulses    int
	enters    int
	leaves    int
	lockedN   int
	idleCalls int
}

func (f *fakeKeepAwakeBackend) Supported() bool { return true }

func (f *fakeKeepAwakeBackend) Locked() bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.lockedN++
	return f.locked
}

func (f *fakeKeepAwakeBackend) Pulse() error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.pulseErr != nil {
		return f.pulseErr
	}
	f.pulses++
	return nil
}

func (f *fakeKeepAwakeBackend) Idle() (time.Duration, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.idleCalls++
	return f.idle, nil
}

func (f *fakeKeepAwakeBackend) EnterExecutionState() error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.enterErr != nil {
		return f.enterErr
	}
	f.enters++
	return nil
}

func (f *fakeKeepAwakeBackend) LeaveExecutionState() {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.leaves++
}

type fakeKeepAwakeSnapshot struct {
	locked    bool
	idle      time.Duration
	pulses    int
	enters    int
	leaves    int
	lockedN   int
	idleCalls int
}

func (f *fakeKeepAwakeBackend) snapshot() fakeKeepAwakeSnapshot {
	f.mu.Lock()
	defer f.mu.Unlock()
	return fakeKeepAwakeSnapshot{
		locked:    f.locked,
		idle:      f.idle,
		pulses:    f.pulses,
		enters:    f.enters,
		leaves:    f.leaves,
		lockedN:   f.lockedN,
		idleCalls: f.idleCalls,
	}
}

func (f *fakeKeepAwakeBackend) setLocked(v bool) {
	f.mu.Lock()
	f.locked = v
	f.mu.Unlock()
}

func (f *fakeKeepAwakeBackend) setIdle(d time.Duration) {
	f.mu.Lock()
	f.idle = d
	f.mu.Unlock()
}

func (f *fakeKeepAwakeBackend) setPulseErr(err error) {
	f.mu.Lock()
	f.pulseErr = err
	f.mu.Unlock()
}

func (f *fakeKeepAwakeBackend) setEnterErr(err error) {
	f.mu.Lock()
	f.enterErr = err
	f.mu.Unlock()
}

func waitKeepAwake(t *testing.T, timeout time.Duration, desc string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if cond() {
			return
		}
		time.Sleep(2 * time.Millisecond)
	}
	t.Fatalf("等待超时: %s", desc)
}

func awakeCall(t *testing.T, p *pipeClient, id int, args map[string]any) map[string]any {
	t.Helper()
	resp := p.call(id, "tools/call", map[string]any{
		"name":      "system_keep_awake",
		"arguments": args,
	})
	if e, ok := resp["error"].(map[string]any); ok {
		t.Fatalf("意外错误响应: %v", e)
	}
	result, ok := resp["result"].(map[string]any)
	if !ok {
		t.Fatalf("tools/call result 非对象: %v", resp)
	}
	return result
}

func awakeError(t *testing.T, p *pipeClient, id int, args map[string]any) (float64, string) {
	t.Helper()
	resp := p.call(id, "tools/call", map[string]any{
		"name":      "system_keep_awake",
		"arguments": args,
	})
	e, ok := resp["error"].(map[string]any)
	if !ok {
		t.Fatalf("期望错误响应，得到: %v", resp)
	}
	code, _ := e["code"].(float64)
	msg, _ := e["message"].(string)
	return code, msg
}

func TestKeepAwakeRegisteredAndListed(t *testing.T) {
	found := false
	for _, name := range Tools() {
		if name == "system_keep_awake" {
			found = true
		}
	}
	if !found {
		t.Fatalf("system_keep_awake 未注册: %v", Tools())
	}

	fake := &fakeKeepAwakeBackend{}
	ctrl := newKeepAwakeController(fake)
	p := startEngine(t, Options{keepAwake: ctrl}.withDefaults())
	resp := p.call(1, "tools/list", nil)
	tools, ok := resp["result"].(map[string]any)["tools"].([]any)
	if !ok {
		t.Fatalf("tools/list 响应异常: %v", resp)
	}
	var schema map[string]any
	for _, raw := range tools {
		tool := raw.(map[string]any)
		if tool["name"] == "system_keep_awake" {
			schema, _ = tool["inputSchema"].(map[string]any)
			break
		}
	}
	if schema == nil {
		t.Fatalf("tools/list 缺少 system_keep_awake: %v", tools)
	}
	required := schema["required"].([]any)
	if len(required) != 1 || required[0] != "action" {
		t.Fatalf("required 应为 [action]: %v", required)
	}
	props := schema["properties"].(map[string]any)
	action := props["action"].(map[string]any)
	enum := action["enum"].([]any)
	if len(enum) != 4 || enum[0] != "on" || enum[1] != "off" || enum[2] != "status" || enum[3] != "wake" {
		t.Fatalf("action 枚举错误: %v", enum)
	}
	duration := props["durationSec"].(map[string]any)
	if duration["default"].(float64) != 1800 || duration["minimum"].(float64) != 1 || duration["maximum"].(float64) != 86400 {
		t.Fatalf("durationSec schema 错误: %v", duration)
	}
}

func TestKeepAwakeInvalidArgs(t *testing.T) {
	fake := &fakeKeepAwakeBackend{}
	ctrl := newKeepAwakeController(fake)
	p := startEngine(t, Options{keepAwake: ctrl}.withDefaults())

	cases := []map[string]any{
		{},
		{"action": ""},
		{"action": "nope"},
		{"action": "on", "durationSec": 0},
		{"action": "on", "durationSec": 86401},
		{"action": "on", "durationSec": "60"},
		{"action": "on", "durationSec": 1.5},
		{"action": "off", "durationSec": 0},
		{"action": "status", "durationSec": -1},
	}
	for i, args := range cases {
		code, _ := awakeError(t, p, i+1, args)
		if code != -32602 {
			t.Fatalf("args=%v 期望 -32602，得到 %v", args, code)
		}
	}
	snap := fake.snapshot()
	if snap.enters != 0 || snap.pulses != 0 || snap.leaves != 0 || snap.lockedN != 0 || snap.idleCalls != 0 {
		t.Fatalf("非法参数不得调用后端: %+v", snap)
	}
}

func TestKeepAwakeActionContract(t *testing.T) {
	fake := &fakeKeepAwakeBackend{}
	ctrl := newKeepAwakeController(fake)
	p := startEngine(t, Options{keepAwake: ctrl}.withDefaults())

	status := awakeCall(t, p, 1, map[string]any{"action": "status"})
	if status["enabled"] != false || status["locked"] != false || status["expiresAt"] != nil || status["remainingSec"].(float64) != 0 {
		t.Fatalf("初始 status 异常: %v", status)
	}

	on := awakeCall(t, p, 2, map[string]any{"action": "on", "durationSec": 60})
	if on["enabled"] != true || on["locked"] != false {
		t.Fatalf("on 结果异常: %v", on)
	}
	firstExpires, ok := on["expiresAt"].(string)
	if !ok || firstExpires == "" {
		t.Fatalf("expiresAt 应为非空 RFC3339: %v", on)
	}
	firstTime, err := time.Parse(time.RFC3339, firstExpires)
	if err != nil {
		t.Fatalf("expiresAt 不可解析: %v", err)
	}
	if on["remainingSec"].(float64) != 60 {
		t.Fatalf("remainingSec 应约 60: %v", on["remainingSec"])
	}
	snap := fake.snapshot()
	if snap.enters != 1 || snap.pulses < 1 {
		t.Fatalf("on 应进入一次并立即脉冲: %+v", snap)
	}

	second := awakeCall(t, p, 3, map[string]any{"action": "on", "durationSec": 120})
	secondExpires := second["expiresAt"].(string)
	secondTime, err := time.Parse(time.RFC3339, secondExpires)
	if err != nil {
		t.Fatalf("第二次 expiresAt 不可解析: %v", err)
	}
	if !secondTime.After(firstTime) {
		t.Fatalf("第二次 on 应延后到期: %v vs %v", secondTime, firstTime)
	}
	if second["remainingSec"].(float64) != 120 {
		t.Fatalf("remainingSec 应约 120: %v", second["remainingSec"])
	}
	if snap := fake.snapshot(); snap.enters != 1 {
		t.Fatalf("续期不应重复进入执行状态: %+v", snap)
	}

	pulsesBeforeWake := fake.snapshot().pulses
	woke := awakeCall(t, p, 4, map[string]any{"action": "wake"})
	if woke["enabled"] != true || woke["expiresAt"] != secondExpires {
		t.Fatalf("wake 不应改变开启状态: %v", woke)
	}
	if fake.snapshot().pulses != pulsesBeforeWake+1 {
		t.Fatalf("wake 应发送一次脉冲")
	}

	off := awakeCall(t, p, 5, map[string]any{"action": "off"})
	if off["enabled"] != false || off["expiresAt"] != nil || off["remainingSec"].(float64) != 0 {
		t.Fatalf("off 结果异常: %v", off)
	}
	if fake.snapshot().leaves != 1 {
		t.Fatalf("off 后应释放一次执行状态: %+v", fake.snapshot())
	}
	offAgain := awakeCall(t, p, 6, map[string]any{"action": "off"})
	if offAgain["enabled"] != false || fake.snapshot().leaves != 1 {
		t.Fatalf("重复 off 应幂等: %v", fake.snapshot())
	}
}

func TestKeepAwakeDefaultDuration(t *testing.T) {
	fake := &fakeKeepAwakeBackend{}
	ctrl := newKeepAwakeController(fake)
	p := startEngine(t, Options{keepAwake: ctrl}.withDefaults())
	on := awakeCall(t, p, 1, map[string]any{"action": "on"})
	if on["remainingSec"].(float64) != 1800 {
		t.Fatalf("缺省时长应为 1800 秒: %v", on)
	}
	awakeCall(t, p, 2, map[string]any{"action": "off"})
}

func TestKeepAwakeExpiryAutoStops(t *testing.T) {
	fake := &fakeKeepAwakeBackend{}
	ctrl := newKeepAwakeController(fake)
	ctrl.pollEvery = 5 * time.Millisecond
	st, err := ctrl.on(30 * time.Millisecond)
	if err != nil || !st.Enabled {
		t.Fatalf("on 失败: %+v %v", st, err)
	}
	waitKeepAwake(t, 2*time.Second, "到期自动停止", func() bool {
		s, err := ctrl.status()
		return err == nil && !s.Enabled && fake.snapshot().leaves == 1
	})
	st, err = ctrl.status()
	if err != nil {
		t.Fatal(err)
	}
	if st.Enabled || st.ExpiresAt != nil || st.RemainingSec != 0 {
		t.Fatalf("到期后 status 异常: %+v", st)
	}
}

func TestKeepAwakePeriodicIdlePulse(t *testing.T) {
	fake := &fakeKeepAwakeBackend{}
	fake.setIdle(100 * time.Millisecond)
	ctrl := newKeepAwakeController(fake)
	ctrl.pollEvery = 5 * time.Millisecond
	ctrl.idleThreshold = 20 * time.Millisecond
	if _, err := ctrl.on(200 * time.Millisecond); err != nil {
		t.Fatal(err)
	}
	if fake.snapshot().pulses < 1 {
		t.Fatalf("on 应立即发送一次脉冲")
	}
	waitKeepAwake(t, 2*time.Second, "空闲脉冲 >= 2", func() bool {
		return fake.snapshot().pulses >= 2
	})
	fake.setIdle(0)
	time.Sleep(20 * time.Millisecond)
	pulses := fake.snapshot().pulses
	time.Sleep(30 * time.Millisecond)
	if got := fake.snapshot().pulses; got != pulses {
		t.Fatalf("不再空闲时不应继续脉冲: %d -> %d", pulses, got)
	}
	if _, err := ctrl.off(); err != nil {
		t.Fatal(err)
	}
}

func TestKeepAwakeActiveLockStopsSession(t *testing.T) {
	fake := &fakeKeepAwakeBackend{}
	ctrl := newKeepAwakeController(fake)
	ctrl.pollEvery = 5 * time.Millisecond
	if _, err := ctrl.on(5 * time.Second); err != nil {
		t.Fatal(err)
	}
	fake.setLocked(true)
	waitKeepAwake(t, 2*time.Second, "锁屏自动停止会话", func() bool {
		s, err := ctrl.status()
		return err == nil && !s.Enabled && s.Locked && fake.snapshot().leaves == 1
	})
	pulses := fake.snapshot().pulses
	time.Sleep(30 * time.Millisecond)
	if got := fake.snapshot().pulses; got != pulses {
		t.Fatalf("锁屏停止后不应继续脉冲: %d -> %d", pulses, got)
	}
}

func TestKeepAwakeLockedRefusesOnAndWake(t *testing.T) {
	fake := &fakeKeepAwakeBackend{}
	fake.setLocked(true)
	ctrl := newKeepAwakeController(fake)
	p := startEngine(t, Options{keepAwake: ctrl}.withDefaults())

	status := awakeCall(t, p, 1, map[string]any{"action": "status"})
	if status["locked"] != true || status["enabled"] != false {
		t.Fatalf("锁屏 status 异常: %v", status)
	}
	for i, action := range []string{"on", "wake"} {
		args := map[string]any{"action": action}
		if action == "on" {
			args["durationSec"] = 60
		}
		code, msg := awakeError(t, p, i+2, args)
		if code != -32603 || !strings.Contains(msg, "已锁屏") {
			t.Fatalf("%s 锁屏应返回 -32603 含已锁屏: code=%v msg=%q", action, code, msg)
		}
	}
	snap := fake.snapshot()
	if snap.enters != 0 || snap.pulses != 0 {
		t.Fatalf("锁屏时不得启动会话或发送输入: %+v", snap)
	}
	off := awakeCall(t, p, 4, map[string]any{"action": "off"})
	if off["enabled"] != false || off["locked"] != true {
		t.Fatalf("锁屏 off 应幂等成功: %v", off)
	}
}

func TestKeepAwakePulseAndEnterErrors(t *testing.T) {
	fake := &fakeKeepAwakeBackend{}
	fake.setPulseErr(errors.New("pulse failed"))
	ctrl := newKeepAwakeController(fake)
	p := startEngine(t, Options{keepAwake: ctrl}.withDefaults())

	code, msg := awakeError(t, p, 1, map[string]any{"action": "on", "durationSec": 60})
	if code != -32603 || !strings.Contains(msg, "pulse failed") {
		t.Fatalf("on 脉冲失败应 -32603: code=%v msg=%q", code, msg)
	}
	code, msg = awakeError(t, p, 2, map[string]any{"action": "wake"})
	if code != -32603 || !strings.Contains(msg, "pulse failed") {
		t.Fatalf("wake 脉冲失败应 -32603: code=%v msg=%q", code, msg)
	}
	if snap := fake.snapshot(); snap.enters != 0 {
		t.Fatalf("脉冲失败不应启动会话: %+v", snap)
	}
	state := awakeCall(t, p, 3, map[string]any{"action": "status"})
	if state["enabled"] != false {
		t.Fatalf("脉冲失败后状态应保持未开启: %v", state)
	}

	fake.setPulseErr(nil)
	fake.setEnterErr(errors.New("enter failed"))
	code, msg = awakeError(t, p, 4, map[string]any{"action": "on", "durationSec": 60})
	if code != -32603 || !strings.Contains(msg, "enter failed") {
		t.Fatalf("进入执行状态失败应 -32603: code=%v msg=%q", code, msg)
	}
	state = awakeCall(t, p, 5, map[string]any{"action": "status"})
	if state["enabled"] != false {
		t.Fatalf("进入失败后状态应保持未开启: %v", state)
	}
	if snap := fake.snapshot(); snap.leaves != 0 {
		t.Fatalf("未成功进入执行状态不应记录清理: %+v", snap)
	}
}

// gatedEnterBackend 让第一次 EnterExecutionState 阻塞，用于暴露启动期间并发 on 的竞态。
type gatedEnterBackend struct {
	*fakeKeepAwakeBackend
	enterStarted chan struct{}
	enterRelease chan struct{}
	enterErr     error
}

func (g *gatedEnterBackend) EnterExecutionState() error {
	select {
	case g.enterStarted <- struct{}{}:
	default:
	}
	<-g.enterRelease
	if g.enterErr != nil {
		return g.enterErr
	}
	return g.fakeKeepAwakeBackend.EnterExecutionState()
}

func TestKeepAwakeConcurrentOnDuringFailedStartDoesNotReportEnabled(t *testing.T) {
	base := &fakeKeepAwakeBackend{}
	gate := &gatedEnterBackend{
		fakeKeepAwakeBackend: base,
		enterStarted:         make(chan struct{}, 1),
		enterRelease:         make(chan struct{}),
		enterErr:             errors.New("enter failed"),
	}
	ctrl := newKeepAwakeController(gate)

	firstErr := make(chan error, 1)
	go func() {
		_, err := ctrl.on(time.Second)
		firstErr <- err
	}()
	select {
	case <-gate.enterStarted:
	case <-time.After(2 * time.Second):
		t.Fatal("EnterExecutionState 未开始")
	}

	secondErr := make(chan error, 1)
	go func() {
		_, err := ctrl.on(time.Second)
		secondErr <- err
	}()
	select {
	case err := <-secondErr:
		if err == nil {
			t.Fatal("首个会话尚未启动成功，第二个 on 不得成功续期")
		}
	case <-time.After(30 * time.Millisecond):
		// 期望：等待首个启动流程结束后再决定续期或重新启动。
	}

	close(gate.enterRelease)
	for i, ch := range []chan error{firstErr, secondErr} {
		select {
		case err := <-ch:
			if err == nil {
				t.Fatalf("第 %d 个 on 应返回启动失败", i+1)
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("第 %d 个 on 未返回", i+1)
		}
	}
	st, err := ctrl.status()
	if err != nil {
		t.Fatal(err)
	}
	if st.Enabled {
		t.Fatalf("启动失败后不应 enabled: %+v", st)
	}
	if snap := base.snapshot(); snap.enters != 0 || snap.leaves != 0 {
		t.Fatalf("Enter 失败不应记录进入/释放: %+v", snap)
	}
}

func TestKeepAwakeConcurrentSharedController(t *testing.T) {
	fake := &fakeKeepAwakeBackend{}
	ctrl := newKeepAwakeController(fake)
	opts := Options{keepAwake: ctrl}.withDefaults()
	a := startEngine(t, opts)
	b := startEngine(t, opts)

	on := awakeCall(t, a, 1, map[string]any{"action": "on", "durationSec": 3600})
	if on["enabled"] != true {
		t.Fatalf("A on 失败: %v", on)
	}
	status := awakeCall(t, b, 2, map[string]any{"action": "status"})
	if status["enabled"] != true {
		t.Fatalf("B 应看到共享会话: %v", status)
	}

	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		for i := 0; i < 10; i++ {
			awakeCall(t, a, 100+i, map[string]any{"action": "on", "durationSec": 3600})
		}
	}()
	go func() {
		defer wg.Done()
		for i := 0; i < 10; i++ {
			awakeCall(t, b, 200+i, map[string]any{"action": "status"})
		}
	}()
	wg.Wait()

	off := awakeCall(t, b, 300, map[string]any{"action": "off"})
	if off["enabled"] != false {
		t.Fatalf("off 失败: %v", off)
	}
	after := awakeCall(t, a, 301, map[string]any{"action": "status"})
	if after["enabled"] != false {
		t.Fatalf("共享控制器应已停止: %v", after)
	}
	snap := fake.snapshot()
	if snap.enters != 1 || snap.leaves != 1 {
		t.Fatalf("续期不应重复进入/释放: %+v", snap)
	}
}

func TestKeepAwakeUnsupportedBackend(t *testing.T) {
	backend := newPlatformKeepAwakeBackend()
	if backend.Supported() {
		t.Skip("Windows 真机后端已支持，不支持路径仅在非 Windows 平台断言")
	}
	ctrl := newKeepAwakeController(backend)
	for _, action := range []string{"status", "on", "off", "wake"} {
		args := map[string]any{"action": action}
		if action == "on" {
			args["durationSec"] = 60
		}
		c := Options{keepAwake: ctrl}.withDefaults()
		p := startEngine(t, c)
		code, msg := awakeError(t, p, 1, args)
		if code != -32603 || !strings.Contains(msg, "仅 Windows agent 支持") {
			t.Fatalf("%s 不支持路径错误异常: code=%v msg=%q", action, code, msg)
		}
	}

	// 默认 Options 在非 Windows 上同样使用不支持后端。
	p := startEngine(t, DefaultOptions())
	code, msg := awakeError(t, p, 2, map[string]any{"action": "status"})
	if code != -32603 || !strings.Contains(msg, "仅 Windows agent 支持") {
		t.Fatalf("默认后端不支持路径错误异常: code=%v msg=%q", code, msg)
	}
}

func TestKeepAwakeHelpers(t *testing.T) {
	if got := idleFromTicks(0xFFFFFF00, 0x00000100); got != 512*time.Millisecond {
		t.Fatalf("32 位 tick 回绕计算错误: %v", got)
	}
	if got := idleFromTicks(100, 100); got != 0 {
		t.Fatalf("相同 tick 空闲应为 0: %v", got)
	}
	if !desktopNameIsUnlocked("Default") || !desktopNameIsUnlocked("default") {
		t.Fatal("Default 桌面应判定为未锁屏（不区分大小写）")
	}
	if desktopNameIsUnlocked("Winlogon") || desktopNameIsUnlocked("") {
		t.Fatal("Winlogon/空桌面名应判定为已锁屏")
	}
}
