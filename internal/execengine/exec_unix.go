//go:build unix

package execengine

import (
	"io"
	"os"
	"os/exec"
	"strings"
	"syscall"
)

// newOutputDecoder unix 输出原样透传（UTF-8）；encoding 仅用于 Windows。
func newOutputDecoder(r io.Reader, encoding string) io.Reader { return r }

// buildCmdline 命令字符串 + 平台转义的 args 拼接。
func buildCmdline(command string, args []string) (string, error) {
	parts := make([]string, 0, len(args)+1)
	parts = append(parts, command)
	for _, a := range args {
		parts = append(parts, shellQuote(a))
	}
	return strings.Join(parts, " "), nil
}

func newShellCommand(line string) *exec.Cmd {
	cmd := exec.Command("/bin/sh", "-c", line)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true} // 建进程组，杀树用
	return cmd
}

// startExec 启动进程（unix 直接启动；windows 需先挂起建作业再恢复）。
func startExec(cmd *exec.Cmd) error { return cmd.Start() }

// afterWait 平台收尾钩子（unix 无额外资源）。
func afterWait(cmd *exec.Cmd) {}

// killTree 进程组整体 SIGKILL。
func killTree(pid int) {
	_ = syscall.Kill(-pid, syscall.SIGKILL)
}

// exitCodeOf 正常退出 0-255；信号致死 -signum。
func exitCodeOf(ps *os.ProcessState) int {
	if ws, ok := ps.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
		return -int(ws.Signal())
	}
	return ps.ExitCode()
}
