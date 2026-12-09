//go:build unix

package execengine

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// discardWriter 丢弃所有写入（超时测试不检查流内容）。
type discardWriter struct{}

func (discardWriter) Write(p []byte) (int, error) { return len(p), nil }

// treeMarker 超时测试的唯一 sleep 时长标记：\b 词边界保证不会子串命中机器上
// 无关的 sleep 进程（如 sleep 307770、sleep 30）。
var treeMarker = regexp.MustCompile(`\bsleep (30777|30778)\b`)

// markedSleeps 扫描进程表，返回命令行命中唯一标记的行。扫描失败返回错误——
// 不能把「没扫成」当成「没有残留」。
func markedSleeps(re *regexp.Regexp) ([]string, error) {
	out, err := exec.Command("ps", "-eo", "pid=,command=").Output()
	if err != nil {
		return nil, err
	}
	var hits []string
	for _, line := range strings.Split(string(out), "\n") {
		if re.MatchString(line) {
			hits = append(hits, strings.TrimSpace(line))
		}
	}
	return hits, nil
}

// killMarkedSleeps 清场：杀掉仍带唯一标记的残留进程（尽力而为），
// 确保失败运行不会污染后续运行。
func killMarkedSleeps(re *regexp.Regexp) {
	out, err := exec.Command("ps", "-eo", "pid=,command=").Output()
	if err != nil {
		return
	}
	for _, line := range strings.Split(string(out), "\n") {
		if !re.MatchString(line) {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) == 0 {
			continue
		}
		if pid, err := strconv.Atoi(fields[0]); err == nil {
			_ = syscall.Kill(pid, syscall.SIGKILL)
		}
	}
}

func TestExecTimeoutKillsTree(t *testing.T) {
	t.Cleanup(func() { killMarkedSleeps(treeMarker) })

	e := &engine{w: &ndjsonWriter{w: discardWriter{}}, opts: DefaultOptions().withDefaults()}
	// 直接调 execTool 等价路径；超时参数 150ms。两个 sleep 用唯一时长作为
	// 进程树标记，避免机器全局字符串扫描的误报/漏报。
	res, rerr := e.execTool(context.Background(), mustJSON(map[string]any{
		"command": "sh -c 'sleep 30777 & sleep 30778 & wait'", "timeoutMs": 150,
	}))
	_ = res
	if rerr == nil || rerr.Code != ErrCodeTimeout {
		t.Fatalf("期望超时错误: %v", rerr)
	}
	if !strings.Contains(rerr.Message, "150") {
		t.Fatalf("超时消息应含超时毫秒数: %v", rerr)
	}
	// 杀树断言：200ms 后唯一标记的 sleep 均应消失。
	time.Sleep(200 * time.Millisecond)
	survivors, err := markedSleeps(treeMarker)
	if err != nil {
		t.Fatalf("进程表扫描失败: %v", err)
	}
	if len(survivors) != 0 {
		t.Fatalf("杀树后仍有残留进程: %v", survivors)
	}
}

// cancelMarker 取消测试的长驻子进程唯一标记（后台启动，供清场使用）。
var cancelMarker = regexp.MustCompile(`\bsleep 30779\b`)

func TestExecCancelledNotification(t *testing.T) {
	// net.Pipe 全链路：发起长 exec，先确认 stdout 通知已流出，再发 cancelled，
	// 应在远小于自然结束时收到 -32001；已流出的通知不丢失。
	p := startEngine(t, DefaultOptions())
	p.call(9, "initialize", map[string]any{"protocolVersion": "2025-06-18"}) // initialize 响应

	// 长驻 sleep 必须先于 echo 进入进程组：若写成 `echo ready; sleep 30`，
	// 客户端看到 ready 后立刻取消的往返可能快于 shell fork sleep 的时刻，
	// 使 fork 落在进程组 SIGKILL 扫描之后而逃逸（实测高概率挂起、管道不关）。
	// 后台启动后 wait，收到 ready 即保证长驻子进程已在组内被杀树覆盖。
	t.Cleanup(func() { killMarkedSleeps(cancelMarker) })
	p.send(10, "tools/call", map[string]any{"name": "exec", "arguments": map[string]any{"command": "sh -c 'sleep 30779 & echo ready; wait'"}})

	// 先等到 ada/stdout 通知：既证明通知已流出且保留，也确定性表明 exec 已
	// 登记在 inFlight（不再依赖固定 sleep 猜测登记时刻）。
	first := p.readLine()
	if first["method"] != "ada/stdout" {
		t.Fatalf("取消前应先收到 stdout 通知: %v", first)
	}
	params, _ := first["params"].(map[string]any)
	if params["data"] != base64.StdEncoding.EncodeToString([]byte("ready\n")) {
		t.Fatalf("stdout 通知内容错误: %v", first)
	}

	start := time.Now()
	p.notify("notifications/cancelled", map[string]any{"requestId": 10})
	resp := p.readLine() // 错误响应必须在已流出的通知之后
	if time.Since(start) > 5*time.Second {
		t.Fatalf("取消响应过慢: %v", time.Since(start))
	}
	e := resp["error"].(map[string]any)
	if e["code"].(float64) != float64(ErrCodeTimeout) {
		t.Fatalf("取消应 -32001: %v", e)
	}
	if msg, _ := e["message"].(string); !strings.Contains(msg, "已取消") {
		t.Fatalf("取消消息应含「已取消」: %v", e)
	}
}

func TestExecCancellationBypassesQueuedRequest(t *testing.T) {
	p := startEngine(t, DefaultOptions())
	p.send(10, "tools/call", map[string]any{"name": "exec", "arguments": map[string]any{
		"command": "sleep 30 & echo ready; wait", "timeoutMs": 3000,
	}})
	if first := p.readLine(); first["method"] != "ada/stdout" {
		t.Fatalf("取消前应收到 stdout: %v", first)
	}

	queued := mustJSON(map[string]any{"jsonrpc": "2.0", "id": 11, "method": "tools/call",
		"params": map[string]any{"name": "exec", "arguments": map[string]any{"command": "echo queued"}}})
	cancelled := mustJSON(map[string]any{"jsonrpc": "2.0", "method": "notifications/cancelled",
		"params": map[string]any{"requestId": 10}})
	batch := append(append(queued, '\n'), append(cancelled, '\n')...)
	if _, err := p.c.Write(batch); err != nil {
		t.Fatal(err)
	}

	response := p.readLine()
	rerr, _ := response["error"].(map[string]any)
	message, _ := rerr["message"].(string)
	if response["id"] != float64(10) || !strings.Contains(message, "已取消") {
		t.Fatalf("排队请求不能阻止取消当前命令: %v", response)
	}
	for {
		response = p.readLine()
		if response["id"] == float64(11) {
			if response["error"] != nil {
				t.Fatalf("后续排队调用应正常完成: %v", response)
			}
			break
		}
	}
}

func TestPingRespondsDuringExec(t *testing.T) {
	p := startEngine(t, DefaultOptions())
	p.send(10, "tools/call", map[string]any{"name": "exec", "arguments": map[string]any{
		"command": "sleep 30 & echo ready; wait", "timeoutMs": 3000,
	}})
	if first := p.readLine(); first["method"] != "ada/stdout" {
		t.Fatalf("ping 前应收到 stdout: %v", first)
	}
	p.send(11, "ping", nil)
	if response := p.readLine(); response["id"] != float64(11) || response["result"] == nil {
		t.Fatalf("ping 必须在命令完成前回应: %v", response)
	}
	p.notify("notifications/cancelled", map[string]any{"requestId": 10})
	response := p.readLine()
	rerr, _ := response["error"].(map[string]any)
	if rerr["code"] != float64(ErrCodeTimeout) {
		t.Fatalf("应收到命令取消结果: %v", response)
	}
}

func TestQueuedRequestCanBeCancelledBeforeExecution(t *testing.T) {
	p := startEngine(t, DefaultOptions())
	p.send(10, "tools/call", map[string]any{"name": "exec", "arguments": map[string]any{
		"command": "sleep 30 & echo ready; wait", "timeoutMs": 3000,
	}})
	if first := p.readLine(); first["method"] != "ada/stdout" {
		t.Fatalf("取消前应收到 stdout: %v", first)
	}
	path := filepath.Join(t.TempDir(), "cancelled.txt")
	requests := []map[string]any{
		{"jsonrpc": "2.0", "id": 11, "method": "tools/call", "params": map[string]any{
			"name": "file_write", "arguments": map[string]any{"path": path, "data": "eA=="},
		}},
		{"jsonrpc": "2.0", "method": "notifications/cancelled", "params": map[string]any{"requestId": 11}},
		{"jsonrpc": "2.0", "method": "notifications/cancelled", "params": map[string]any{"requestId": 10}},
	}
	var batch []byte
	for _, request := range requests {
		batch = append(batch, append(mustJSON(request), '\n')...)
	}
	if _, err := p.c.Write(batch); err != nil {
		t.Fatal(err)
	}
	for _, id := range []int{10, 11} {
		response := p.readLine()
		rerr, _ := response["error"].(map[string]any)
		message, _ := rerr["message"].(string)
		if response["id"] != float64(id) || !strings.Contains(message, "已取消") {
			t.Fatalf("请求 %d 应被取消: %v", id, response)
		}
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("已取消的排队请求不应写入文件: %v", err)
	}
}

func TestFullQueueStillProcessesPingAndCancellation(t *testing.T) {
	p := startEngine(t, DefaultOptions())
	p.send(10, "tools/call", map[string]any{"name": "exec", "arguments": map[string]any{
		"command": "sleep 30 & echo ready; wait", "timeoutMs": 3000,
	}})
	if first := p.readLine(); first["method"] != "ada/stdout" {
		t.Fatalf("填满队列前应收到 stdout: %v", first)
	}
	var batch []byte
	for id := 100; id < 180; id++ {
		request := map[string]any{"jsonrpc": "2.0", "id": id, "method": "tools/call",
			"params": map[string]any{"name": "file_stat", "arguments": map[string]any{"path": t.TempDir()}}}
		batch = append(batch, append(mustJSON(request), '\n')...)
	}
	batch = append(batch, []byte("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\n")...)
	batch = append(batch, []byte("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":10}}\n")...)
	if _, err := p.c.Write(batch); err != nil {
		t.Fatal(err)
	}
	responses, rejected := 0, 0
	pinged, cancelled := false, false
	for responses < 80 || !pinged || !cancelled {
		response := p.readLine()
		id, _ := response["id"].(float64)
		rerr, _ := response["error"].(map[string]any)
		switch {
		case id >= 100 && id < 180:
			responses++
			if rerr["code"] == float64(ErrCodeInternal) {
				rejected++
			} else if response["result"] == nil {
				t.Fatalf("入队的 file_stat 应正常完成: %v", response)
			}
		case id == 2:
			pinged = response["result"] != nil
		case id == 10:
			message, _ := rerr["message"].(string)
			if !strings.Contains(message, "已取消") {
				t.Fatalf("队列满时仍应处理取消: %v", response)
			}
			cancelled = true
		default:
			t.Fatalf("意外响应: %v", response)
		}
	}
	if rejected == 0 {
		t.Fatal("队列应有界，不能无限累积请求")
	}
}

// 队列只按条数限制时，64 条接近 MaxLineBytes 的请求可以让单条通道占用数 GiB；
// 字节预算必须把排队中的总参数体积压住。
func TestQueueByteBudgetRejectsOversizedBacklog(t *testing.T) {
	p := startEngine(t, DefaultOptions())
	p.send(10, "tools/call", map[string]any{"name": "exec", "arguments": map[string]any{
		"command": "sleep 30 & echo ready; wait", "timeoutMs": 30000,
	}})
	if first := p.readLine(); first["method"] != "ada/stdout" {
		t.Fatalf("准备忙碌 worker 前应收到 stdout: %v", first)
	}
	payload := strings.Repeat("x", 2<<20)
	var batch []byte
	for id := 100; id < 140; id++ {
		request := mustJSON(map[string]any{"jsonrpc": "2.0", "id": id, "method": "tools/call",
			"params": map[string]any{"name": "file_stat", "arguments": map[string]any{"path": payload}}})
		batch = append(batch, append(request, '\n')...)
	}
	if _, err := p.c.Write(batch); err != nil {
		t.Fatal(err)
	}
	response := p.readLine()
	rerr, _ := response["error"].(map[string]any)
	if rerr["code"] != float64(ErrCodeInternal) {
		t.Fatalf("超过字节预算的排队请求应被拒绝: %v", response)
	}
	p.notify("notifications/cancelled", map[string]any{"requestId": 10})
}

// earlyEOFMarker 管道提前 EOF 测试的唯一标记。
var earlyEOFMarker = regexp.MustCompile(`\bsleep 30781\b`)

// TestExecTimeoutWhenPipesCloseEarly 回归：sh 的 exec 优化会把自身替换为目标
// 进程；stdout/stderr 重定向到 /dev/null 后管道立即 EOF，但进程仍在运行。
// 旧实现管道排空后先停计时器再 Wait，Wait 将永久阻塞。修复后计时器保持到
// Wait 之后，超时必须仍能杀树并在有限时间内返回。
func TestExecTimeoutWhenPipesCloseEarly(t *testing.T) {
	t.Cleanup(func() { killMarkedSleeps(earlyEOFMarker) })
	e := &engine{w: &ndjsonWriter{w: discardWriter{}}, opts: DefaultOptions().withDefaults()}
	type out struct {
		res  any
		rerr *rpcError
	}
	ch := make(chan out, 1)
	go func() {
		res, rerr := e.execTool(context.Background(), mustJSON(map[string]any{
			"command":   "sh -c 'exec sleep 30781 >/dev/null 2>&1'",
			"timeoutMs": 200,
		}))
		ch <- out{res, rerr}
	}()
	select {
	case got := <-ch:
		if got.rerr == nil || got.rerr.Code != ErrCodeTimeout {
			t.Fatalf("管道提前 EOF 时期望超时错误: %v", got.rerr)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("管道 EOF 后 exec 未返回：计时器被提前停止，Wait 永久阻塞")
	}
	time.Sleep(200 * time.Millisecond)
	survivors, err := markedSleeps(earlyEOFMarker)
	if err != nil {
		t.Fatalf("进程表扫描失败: %v", err)
	}
	if len(survivors) != 0 {
		t.Fatalf("杀树后仍有残留进程: %v", survivors)
	}
}

// holdsPipeMarker 后代持有管道测试的唯一标记。
var holdsPipeMarker = regexp.MustCompile(`\bsleep 30782\b`)

// TestExecReturnsWhenDescendantHoldsPipe 回归：shell 后台启动的子进程继承
// stdout/stderr 写端后 shell 退出，管道不会 EOF。旧实现先等读 goroutine
// 收敛再 Wait，未设超时时 execTool 永久阻塞。修复后 Wait 与排空并发，
// 进程退出即返回（读端随后由排空收尾关闭）。
func TestExecReturnsWhenDescendantHoldsPipe(t *testing.T) {
	t.Cleanup(func() { killMarkedSleeps(holdsPipeMarker) })
	e := &engine{w: &ndjsonWriter{w: discardWriter{}}, opts: DefaultOptions().withDefaults()}
	type out struct {
		res  any
		rerr *rpcError
	}
	ch := make(chan out, 1)
	go func() {
		res, rerr := e.execTool(context.Background(), mustJSON(map[string]any{
			"command": "sh -c 'sleep 30782 & exit 0'",
		}))
		ch <- out{res, rerr}
	}()
	select {
	case got := <-ch:
		if got.rerr != nil {
			t.Fatalf("后代持有管道时 exec 应正常返回: %v", got.rerr)
		}
		res, ok := got.res.(execResult)
		if !ok || res.ExitCode != 0 {
			t.Fatalf("期望 exitCode 0: %#v", got.res)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("后代持有管道时 exec 未返回：Wait 被读 goroutine 拖住")
	}
}

func mustJSON(v any) json.RawMessage {
	b, _ := json.Marshal(v)
	return b
}

// disconnectMarker 客户端断开测试的长驻子进程唯一标记。
var disconnectMarker = regexp.MustCompile(`\bsleep 30780\b`)

// TestServeClientDisconnectCancelsExec：exec 通道 EOF 后 Serve 必须取消在途
// 命令（含 TimeoutMs=0 的命令）并返回；否则 worker 永不退出、CLOSE 永不上送。
func TestServeClientDisconnectCancelsExec(t *testing.T) {
	t.Cleanup(func() { killMarkedSleeps(disconnectMarker) })
	c, s := net.Pipe()
	done := make(chan error, 1)
	go func() { done <- Serve(context.Background(), s, DefaultOptions()) }()

	req, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0", "id": 1, "method": "tools/call",
		"params": map[string]any{"name": "exec",
			"arguments": map[string]any{"command": "sleep 30780"}},
	})
	if _, err := c.Write(append(req, '\n')); err != nil {
		t.Fatalf("写请求失败: %v", err)
	}

	deadline := time.Now().Add(2 * time.Second)
	for {
		procs, err := markedSleeps(disconnectMarker)
		if err == nil && len(procs) > 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("exec 未启动，无法验证断开取消")
		}
		time.Sleep(20 * time.Millisecond)
	}

	c.Close()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("客户端断开后 Serve 未返回：在途 exec 未被取消")
	}

	deadline = time.Now().Add(2 * time.Second)
	for {
		procs, err := markedSleeps(disconnectMarker)
		if err == nil && len(procs) == 0 {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("断开后进程树仍存活: %v", procs)
		}
		time.Sleep(20 * time.Millisecond)
	}
}
