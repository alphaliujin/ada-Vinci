//go:build unix

package execengine

import (
	"context"
	"os/exec"
	"syscall"
	"testing"
	"time"
)

// TestRealCollectorCPUPercent 钉死「两次调用之间 CPU 瞬时百分比非零」：
// gopsutil Percent(0) 依赖进程对象内上一次 CPU 时间样本，Processes() 每次返回
// 新对象，采集器必须跨调用保留对象（Important 修复的回归测试）。
//
// 起一个纯 shell 内建死循环子进程烧满一个核；首次 ListProcesses 建立基准
// （首次观察按 gopsutil 语义为 0），随后短间隔重采样，断言该 PID cpu > 0。
func TestRealCollectorCPUPercent(t *testing.T) {
	cmd := exec.Command("/bin/sh", "-c", "while :; do :; done")
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) // 杀进程组，防残留
		_ = cmd.Wait()
	})
	pid := cmd.Process.Pid

	gc := &gopsutilCollector{}                                        // 独立实例，避免污染服务级 realCollector 缓存
	if _, err := gc.ListProcesses(context.Background()); err != nil { // 首次：建立基准
		t.Fatal(err)
	}
	deadline := time.Now().Add(5 * time.Second)
	for {
		time.Sleep(100 * time.Millisecond)
		procs, err := gc.ListProcesses(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		for _, p := range procs {
			if p.PID == pid && p.CPU > 0 {
				return // 命中：瞬时百分比生效
			}
		}
		if time.Now().After(deadline) {
			t.Fatalf("pid %d 的 cpu 在 5s 内始终为 0（瞬时百分比失效）", pid)
		}
	}
}
