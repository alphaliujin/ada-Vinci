//go:build unix

package execengine

import (
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"
)

// decodeJSONLine 解析单条 NDJSON 通知行（ndjsonWriter.send 每次写整行）。
func decodeJSONLine(t *testing.T, line string, v any) {
	t.Helper()
	if err := json.Unmarshal([]byte(line), v); err != nil {
		t.Fatalf("解析通知行失败: %v\n行: %s", err, line)
	}
}

// streamChunks 解码指定 method 的流式通知，按发出顺序返回各块原始字节。
func streamChunks(t *testing.T, lines []string, method string) [][]byte {
	t.Helper()
	var out [][]byte
	for _, l := range lines {
		var n struct {
			Method string `json:"method"`
			Params struct {
				Data string `json:"data"`
			} `json:"params"`
		}
		decodeJSONLine(t, l, &n)
		if n.Method != method {
			continue
		}
		raw, err := base64.StdEncoding.DecodeString(n.Params.Data)
		if err != nil {
			t.Fatalf("通知 data 非 base64: %v\n行: %s", err, l)
		}
		out = append(out, raw)
	}
	return out
}

// streamBytes 拼接指定 method 所有通知的原始字节。
func streamBytes(t *testing.T, lines []string, method string) []byte {
	t.Helper()
	var out []byte
	for _, chunk := range streamChunks(t, lines, method) {
		out = append(out, chunk...)
	}
	return out
}

func TestExecTruncation(t *testing.T) {
	// 预算 8 字节；命令输出 200 字节后正常退出 0
	opts := Options{MaxOutputBytes: 8}
	m, rerr, lines := runExec(t, opts, map[string]any{"command": "sh -c 'printf \"abcdefghij%.0s\" {1..20}; exit 0'"})
	if rerr != nil {
		t.Fatal(rerr)
	}
	if m["truncated"] != true {
		t.Fatalf("应 truncated: %v", m)
	}
	if m["exitCode"].(float64) != 0 {
		t.Fatalf("进程应跑完: %v", m)
	}
	// 通知总量 ≤ 预算
	total := 0
	for _, l := range lines {
		if strings.Contains(l, "ada/stdout") {
			var n struct {
				Params struct {
					Data string `json:"data"`
				} `json:"params"`
			}
			decodeJSONLine(t, l, &n)
			raw, _ := base64.StdEncoding.DecodeString(n.Params.Data)
			total += len(raw)
		}
	}
	if total > 8 {
		t.Fatalf("通知超预算: %d", total)
	}
}

func TestExecCombinedStreamsBudget(t *testing.T) {
	// stdout 6 字节 + stderr 6 字节，预算 8 → 合并截断
	opts := Options{MaxOutputBytes: 8}
	m, _, _ := runExec(t, opts, map[string]any{"command": "sh -c 'printf aaaaaa; printf bbbbbb 1>&2'"})
	if m["truncated"] != true {
		t.Fatalf("合并预算应截断: %v", m)
	}
}

func TestExecTruncationExactLimit(t *testing.T) {
	// 输出恰好等于预算：truncated 保持 false（Task 8 复审边界）。
	opts := Options{MaxOutputBytes: 8}
	m, rerr, lines := runExec(t, opts, map[string]any{"command": "sh -c 'printf abcdefgh'"})
	if rerr != nil {
		t.Fatal(rerr)
	}
	if m["truncated"] != false {
		t.Fatalf("恰好填满预算不应 truncated: %v", m)
	}
	if m["exitCode"].(float64) != 0 {
		t.Fatalf("exitCode: %v", m)
	}
	if got := string(streamBytes(t, lines, "ada/stdout")); got != "abcdefgh" {
		t.Fatalf("stdout 通知应恰好为 8 字节: %q", got)
	}
}

func TestExecTruncationOneByteOver(t *testing.T) {
	// 恰好填满后再来 1 字节才置 truncated；通知总量仍为预算。
	opts := Options{MaxOutputBytes: 8}
	m, rerr, lines := runExec(t, opts, map[string]any{"command": "sh -c 'printf abcdefghi'"})
	if rerr != nil {
		t.Fatal(rerr)
	}
	if m["truncated"] != true {
		t.Fatalf("超预算 1 字节应 truncated: %v", m)
	}
	if m["exitCode"].(float64) != 0 {
		t.Fatalf("进程应跑完: %v", m)
	}
	if got := string(streamBytes(t, lines, "ada/stdout")); got != "abcdefgh" {
		t.Fatalf("应只发送预算内的前 8 字节: %q", got)
	}
}

func TestExecTruncationPartialChunk(t *testing.T) {
	// 预算 10，单次原子写 20 字节跨预算：跨越块应部分发送前 10 字节，
	// 而非整块丢弃（单条通知由管道原子写 ≤ PIPE_BUF 保证）。
	opts := Options{MaxOutputBytes: 10}
	m, rerr, lines := runExec(t, opts, map[string]any{"command": "sh -c 'printf abcdefghijklmnopqrst'"})
	if rerr != nil {
		t.Fatal(rerr)
	}
	if m["truncated"] != true {
		t.Fatalf("应 truncated: %v", m)
	}
	if m["exitCode"].(float64) != 0 {
		t.Fatalf("进程应跑完: %v", m)
	}
	chunks := streamChunks(t, lines, "ada/stdout")
	if len(chunks) != 1 {
		t.Fatalf("跨预算块应产生一条部分通知: %d", len(chunks))
	}
	if got := string(chunks[0]); got != "abcdefghij" {
		t.Fatalf("应发送预算内的前 10 字节: %q", got)
	}
}

func TestExecTruncationDrainsPipe(t *testing.T) {
	// 预算 8，输出 1 MiB：超限后必须继续排空管道，否则 dd 写阻塞、进程无法自然退出。
	// timeoutMs 只是护栏——实现正确时毫秒级跑完；排空缺陷会以超时错误快速失败而非挂死。
	opts := Options{MaxOutputBytes: 8}
	m, rerr, lines := runExec(t, opts, map[string]any{
		"command":   "sh -c 'dd if=/dev/zero bs=1024 count=1024 2>/dev/null'",
		"timeoutMs": 10000,
	})
	if rerr != nil {
		t.Fatalf("进程应自然跑完（管道需继续排空）: %v", rerr)
	}
	if m["exitCode"].(float64) != 0 {
		t.Fatalf("exitCode: %v", m)
	}
	if m["truncated"] != true {
		t.Fatalf("应 truncated: %v", m)
	}
	chunks := streamChunks(t, lines, "ada/stdout")
	if len(chunks) != 1 || len(chunks[0]) != 8 {
		t.Fatalf("超限后应停发通知，仅保留预算内 8 字节: %d 条, 长度 %v", len(chunks), chunkLens(chunks))
	}
}

// chunkLens 各通知块长度（失败信息用）。
func chunkLens(chunks [][]byte) []int {
	lens := make([]int, len(chunks))
	for i, c := range chunks {
		lens[i] = len(c)
	}
	return lens
}
