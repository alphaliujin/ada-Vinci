package execengine

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"runtime"
	"testing"

	"github.com/shirou/gopsutil/v4/process"
)

// fakeCollector 假采集器：测试注入，绝不触碰真实进程。
// err 非 nil 时三个方法均返回该错误（错误路径注入）。
type fakeCollector struct {
	procs  []ProcessInfo
	killed []int
	sys    SysInfo
	err    error
}

func (f *fakeCollector) ListProcesses() ([]ProcessInfo, error) {
	if f.err != nil {
		return nil, f.err
	}
	return f.procs, nil
}

func (f *fakeCollector) KillProcess(pid int) error {
	if f.err != nil {
		return f.err
	}
	f.killed = append(f.killed, pid)
	return nil
}

func (f *fakeCollector) SystemInfo() (SysInfo, error) {
	if f.err != nil {
		return SysInfo{}, f.err
	}
	return f.sys, nil
}

func TestProcessList(t *testing.T) {
	fc := &fakeCollector{procs: []ProcessInfo{{PID: 1, Name: "init", CPU: 0.5, MemBytes: 1024}}}
	e := &engine{w: nil, opts: Options{Collector: fc}.withDefaults()}
	res, rerr := e.processList(context.Background(), nil)
	if rerr != nil {
		t.Fatal(rerr)
	}
	m := res.(map[string]any)
	list := m["processes"].([]ProcessInfo)
	if len(list) != 1 {
		t.Fatalf("processes: %v", list)
	}
	p := list[0]
	if p.Name != "init" || p.CPU != 0.5 {
		t.Fatalf("p: %v", p)
	}
}

func TestProcessListCollectorError(t *testing.T) {
	fc := &fakeCollector{err: errProcNotFound}
	e := &engine{w: nil, opts: Options{Collector: fc}.withDefaults()}
	_, rerr := e.processList(context.Background(), nil)
	// 枚举失败一律内部错误，绝不为「目标不存在」。
	if rerr == nil || rerr.Code != ErrCodeInternal {
		t.Fatalf("采集失败应返回 -32603: %v", rerr)
	}
}

func TestProcessKillAndNotFound(t *testing.T) {
	fc := &fakeCollector{}
	e := &engine{w: nil, opts: Options{Collector: fc}.withDefaults()}
	res, rerr := e.processKill(context.Background(), mustJSON(map[string]any{"pid": 42}))
	if rerr != nil {
		t.Fatal(rerr)
	}
	if res.(map[string]any)["killed"] != true || len(fc.killed) != 1 || fc.killed[0] != 42 {
		t.Fatalf("kill: %v %v", res, fc.killed)
	}
	// 采集器报不存在 → -32003
	fcErr := &fakeCollector{err: errProcNotFound}
	eErr := &engine{w: nil, opts: Options{Collector: fcErr}.withDefaults()}
	_, rerr = eErr.processKill(context.Background(), mustJSON(map[string]any{"pid": 42}))
	if rerr == nil || rerr.Code != ErrCodeNotFound {
		t.Fatalf("不存在应返回 -32003: %v", rerr)
	}
	if len(fcErr.killed) != 0 {
		t.Fatalf("失败路径不得记录 killed: %v", fcErr.killed)
	}
}

func TestProcessKillOtherErrorIsInternal(t *testing.T) {
	// 非「不存在」的结束失败（权限/系统调用）→ -32603，而非 -32003。
	fcErr := &fakeCollector{err: errors.New("operation not permitted")}
	e := &engine{w: nil, opts: Options{Collector: fcErr}.withDefaults()}
	_, rerr := e.processKill(context.Background(), mustJSON(map[string]any{"pid": 42}))
	if rerr == nil || rerr.Code != ErrCodeInternal {
		t.Fatalf("结束失败应返回 -32603: %v", rerr)
	}
}

func TestProcessKillBadPID(t *testing.T) {
	fc := &fakeCollector{}
	e := &engine{w: nil, opts: Options{Collector: fc}.withDefaults()}
	for _, args := range []json.RawMessage{
		nil,
		mustJSON(map[string]any{}),
		mustJSON(map[string]any{"pid": 0}),
		mustJSON(map[string]any{"pid": -3}),
	} {
		_, rerr := e.processKill(context.Background(), args)
		if rerr == nil || rerr.Code != -32602 {
			t.Fatalf("pid 非法应返回 -32602: %v (args=%s)", rerr, args)
		}
	}
	if len(fc.killed) != 0 {
		t.Fatalf("非法参数不得杀进程: %v", fc.killed)
	}
}

func TestSystemInfoLoadAvgNilOnWindows(t *testing.T) {
	fc := &fakeCollector{sys: SysInfo{OS: "windows", Arch: "amd64", Hostname: "h", LoadAvg: nil, UptimeSec: 100}}
	e := &engine{w: nil, opts: Options{Collector: fc}.withDefaults()}
	res, _ := e.systemInfo(context.Background(), nil)
	// 结果最终按 JSON 序列化上线：经 JSON 往返验证 windows loadAvg 为 null。
	b, err := json.Marshal(res)
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	if err := json.Unmarshal(b, &m); err != nil {
		t.Fatal(err)
	}
	if m["loadAvg"] != nil {
		t.Fatalf("windows loadAvg 应为 null: %v", m["loadAvg"])
	}
	if m["os"] != "windows" || m["hostname"] != "h" || m["uptimeSec"].(float64) != 100 {
		t.Fatalf("系统信息字段: %v", m)
	}
}

func TestSystemInfoCollectorError(t *testing.T) {
	fc := &fakeCollector{err: errProcNotFound}
	e := &engine{w: nil, opts: Options{Collector: fc}.withDefaults()}
	_, rerr := e.systemInfo(context.Background(), nil)
	if rerr == nil || rerr.Code != ErrCodeInternal {
		t.Fatalf("采集失败应返回 -32603: %v", rerr)
	}
}

func TestSysToolsRegistered(t *testing.T) {
	want := map[string]bool{"process_list": false, "process_kill": false, "system_info": false}
	for _, n := range Tools() {
		if _, ok := want[n]; ok {
			want[n] = true
		}
	}
	for n, ok := range want {
		if !ok {
			t.Fatalf("工具未注册: %s (all=%v)", n, Tools())
		}
	}
}

// ---- 真实采集器冒烟（不注入 Options.Collector）----

func TestRealCollectorSystemInfo(t *testing.T) {
	si, err := realCollector.SystemInfo()
	if err != nil {
		t.Fatal(err)
	}
	if si.OS != runtime.GOOS || si.Arch != runtime.GOARCH || si.Hostname == "" {
		t.Fatalf("系统信息: %+v", si)
	}
	if runtime.GOOS == "windows" && si.LoadAvg != nil {
		t.Fatalf("windows loadAvg 应为 nil: %v", si.LoadAvg)
	}
	if runtime.GOOS != "windows" && len(si.LoadAvg) != 3 {
		t.Fatalf("loadAvg 应为 3 元组: %v", si.LoadAvg)
	}
}

func TestRealCollectorListProcessesContainsSelf(t *testing.T) {
	procs, err := realCollector.ListProcesses()
	if err != nil {
		t.Fatal(err)
	}
	if len(procs) == 0 {
		t.Fatal("进程列表为空")
	}
	self := 0
	for _, p := range procs {
		if p.PID == os.Getpid() {
			self++
			if p.Name == "" {
				t.Fatalf("本进程 name 为空: %+v", p)
			}
		}
	}
	if self != 1 {
		t.Fatalf("进程列表应恰好包含本进程一次（实际 %d）", self)
	}
}

func TestRealCollectorKillNonexistent(t *testing.T) {
	// 只用必然不存在的 pid 验证错误分岔，绝不触碰真实进程。
	// 1<<30 在结构上是合法 PID（Windows 尤其如此），先做存在性前置检查。
	const pid = 1 << 30
	if found, err := process.PidExists(int32(pid)); err != nil || found {
		t.Skipf("pid %d 存在或不可判定（err=%v），跳过以免误杀", pid, err)
	}
	if err := realCollector.KillProcess(pid); err != errProcNotFound {
		t.Fatalf("不存在的 pid 应返回 errProcNotFound: %v", err)
	}
}
