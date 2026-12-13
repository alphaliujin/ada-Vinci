//go:build windows

package execengine

import (
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
	"sync"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
)

// newOutputDecoder Windows 控制台输出默认按本地代码页（GBK/CP936）流式转
// UTF-8；encoding="utf8" 时原样透传（chcp 65001 / PowerShell 7 等场景）。
// stdout/stderr 两条流都经 copyStream 走这里（spec §4.3）。
func newOutputDecoder(r io.Reader, encoding string) io.Reader {
	if encoding == "utf8" {
		return r
	}
	return newGBKReader(r)
}

// buildCmdline 命令字符串 + MSVCRT 转义的 args 拼接。
// cmd.exe 按行解析命令行，args 内的 CR/LF 无法用引号安全表示（可能拆出
// 额外命令），因此直接拒绝而不是转义。
func buildCmdline(command string, args []string) (string, error) {
	parts := make([]string, 0, len(args)+1)
	parts = append(parts, command)
	for _, a := range args {
		if strings.ContainsAny(a, "\r\n") {
			return "", fmt.Errorf("args 含换行，Windows 命令行无法安全转义")
		}
		parts = append(parts, windowsQuote(a))
	}
	return strings.Join(parts, " "), nil
}

// newShellCommand cmd /d /s /c：/d 跳过 AutoRun 注册表命令，/s 固定引号剥离
// 规则，命令行行为可预期。
//
// 这里不写成 exec.Command("cmd", "/d", "/s", "/c", line)：os/exec 会按 MSVCRT
// 规则重新转义 argv（argv 内引号 → \"），而 cmd.exe 不把反斜杠当转义符、/s 又会
// 剥掉最外层引号，line 里的引号会被劈开或残留反斜杠。改为把完整命令行直接写入
// SysProcAttr.CmdLine（syscall.StartProcess 会原样使用）：
//
//	cmd /d /s /c "<line>"
//
// cmd 按 /s 规则剥掉这一对最外层包装引号后恰好得到 line；line 自身以 " 开头时
// 包装自然构成 "" 开头的双引号形式，剥壳后内部引号原样保留，带引号的命令路径
// 也能解析。
func newShellCommand(line string) *exec.Cmd {
	cmd := exec.Command("cmd")
	cmd.SysProcAttr = &syscall.SysProcAttr{
		CmdLine: `cmd /d /s /c "` + line + `"`,
	}
	return cmd
}

func exitCodeOf(ps *os.ProcessState) int { return ps.ExitCode() }

// startExec 以挂起态（CREATE_SUSPENDED）创建进程：在它执行任何用户代码前把
// 整个进程纳入 kill-on-close 作业，再恢复主线程。这样 TerminateJobObject /
// 关句柄必覆盖全部后代，没有「先启动后遍历」的杀树竞态（spec §4.3）。
func startExec(cmd *exec.Cmd) error {
	if cmd.SysProcAttr == nil {
		cmd.SysProcAttr = &syscall.SysProcAttr{}
	}
	// 只叠加标志位，保留 newShellCommand 写入的 CmdLine。
	// CREATE_NO_WINDOW：agent 是 GUI 子系统程序、自身没有控制台，启动 cmd.exe
	// 这类控制台子进程时系统会分配新控制台并弹窗；该标志让控制台不可见，
	// 输出仍经管道正常回传。
	cmd.SysProcAttr.CreationFlags |= windows.CREATE_SUSPENDED | windows.CREATE_NO_WINDOW
	if err := cmd.Start(); err != nil {
		return err
	}
	if err := assignJobAfterStart(cmd); err != nil {
		// 分配失败兜底：进程仍挂起，直接杀并回收；drop 关闭可能已登记的作业句柄。
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
		jobs.drop(cmd.Process.Pid)
		return fmt.Errorf("作业对象分配失败: %w", err)
	}
	return nil
}

// afterWait 进程收尾钩子：关闭作业句柄。kill-on-close 顺带清理仍在作业内的
// 后代（直接子进程已由 Wait 回收）。
func afterWait(cmd *exec.Cmd) {
	if cmd.Process != nil {
		jobs.drop(cmd.Process.Pid)
	}
}

// ---- Job Object 杀树 ----

// jobs pid → 作业句柄映射。killTree 的签名沿用 Task 8 的 killTree(pid)，
// 由映射把 pid 翻译成作业句柄；agent 单进程内并发 exec 数量有限，全局加锁足够。
var jobs = &jobRegistry{}

type jobRegistry struct {
	mu   sync.Mutex
	byID map[int]windows.Handle
}

func (j *jobRegistry) track(pid int, h windows.Handle) {
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.byID == nil {
		j.byID = map[int]windows.Handle{}
	}
	j.byID[pid] = h
}

func (j *jobRegistry) drop(pid int) {
	j.mu.Lock()
	defer j.mu.Unlock()
	if h, ok := j.byID[pid]; ok {
		windows.CloseHandle(h)
		delete(j.byID, pid)
	}
}

// killTree 终止整个作业：内核保证覆盖全部后代，无 taskkill /T 的遍历竞态。
// 持锁调用 TerminateJobObject，避免与 drop 的 CloseHandle 并发导致句柄被复用。
func killTree(pid int) {
	jobs.mu.Lock()
	defer jobs.mu.Unlock()
	if h, ok := jobs.byID[pid]; ok {
		_ = windows.TerminateJobObject(h, 1)
	}
}

// assignJobAfterStart 把已启动（挂起态）的进程纳入 kill-on-close 作业后恢复
// 其主线程。exec.Cmd 不暴露线程句柄，用 toolhelp 线程快照按 pid 枚举主线程。
func assignJobAfterStart(cmd *exec.Cmd) error {
	hProc, err := windows.OpenProcess(windows.PROCESS_SET_QUOTA|windows.PROCESS_TERMINATE, false, uint32(cmd.Process.Pid))
	if err != nil {
		return err
	}
	defer windows.CloseHandle(hProc)

	job, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		return err
	}
	info := windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION{}
	info.BasicLimitInformation.LimitFlags = windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
	if _, err := windows.SetInformationJobObject(job,
		windows.JobObjectExtendedLimitInformation,
		uintptr(unsafe.Pointer(&info)),
		uint32(unsafe.Sizeof(info))); err != nil {
		windows.CloseHandle(job)
		return err
	}
	if err := windows.AssignProcessToJobObject(job, hProc); err != nil {
		windows.CloseHandle(job)
		return err
	}
	jobs.track(cmd.Process.Pid, job)

	// 作业分配完成后才恢复主线程；恢复失败时 startExec 的兜底路径会杀进程并 drop。
	return resumeMainThread(cmd.Process.Pid)
}

// resumeMainThread 枚举全部线程，恢复 pid 所属进程的主线程。进程以
// CREATE_SUSPENDED 创建，此刻它必然恰好只有一个（挂起的）线程。
func resumeMainThread(pid int) error {
	snap, err := windows.CreateToolhelp32Snapshot(windows.TH32CS_SNAPTHREAD, 0)
	if err != nil {
		return err
	}
	defer windows.CloseHandle(snap)
	var te windows.ThreadEntry32
	te.Size = uint32(unsafe.Sizeof(te))
	err = windows.Thread32First(snap, &te)
	for err == nil {
		if int(te.OwnerProcessID) == pid {
			hThread, oerr := windows.OpenThread(windows.THREAD_SUSPEND_RESUME, false, te.ThreadID)
			if oerr != nil {
				return oerr
			}
			defer windows.CloseHandle(hThread)
			_, rerr := windows.ResumeThread(hThread)
			return rerr
		}
		err = windows.Thread32Next(snap, &te)
	}
	return fmt.Errorf("未找到进程 %d 的主线程: %w", pid, err)
}
