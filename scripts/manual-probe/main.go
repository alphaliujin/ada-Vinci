package main

// manual-probe 是 P4/P5 手工验收用的 MCP 客户端：连接 relay /client，
// 打开 exec 通道，initialize 后调用一次工具并打印流式输出。
// 用法：ADA_CLIENT_TOKEN=... go run ./scripts/manual-probe -machine win-pc \
//        -tool exec -args '{"command":"uname","args":["-a"]}'

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/json"
	"flag"
	"fmt"
	"net/http"
	"os"
	"strings"
	"sync/atomic"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
	"github.com/alpha/ada-vinci/internal/transport"
)

// timedOut 由看门狗置位：此后 fatal 不再打印自己的错误，避免超时信息被竞态覆盖。
var timedOut atomic.Bool

func main() {
	relay := flag.String("relay", "https://relay.zaowu.team", "relay base URL")
	token := flag.String("token", "", "client token（默认读环境变量 ADA_CLIENT_TOKEN）")
	machine := flag.String("machine", "", "目标机器名")
	tool := flag.String("tool", "exec", "MCP 工具名")
	argsJSON := flag.String("args", "", "tools/call arguments JSON")
	timeout := flag.Duration("timeout", 60*time.Second, "整体超时")
	flag.Parse()
	// token 不从 flag 默认值读取，避免 -h / 解析错误时把 token 打印到 stderr。
	tok := *token
	if tok == "" {
		tok = os.Getenv("ADA_CLIENT_TOKEN")
	}
	if tok == "" || *machine == "" || *argsJSON == "" {
		fmt.Fprintln(os.Stderr, "用法: ADA_CLIENT_TOKEN=... go run ./scripts/manual-probe -machine <name> -tool exec -args '<json>'")
		os.Exit(2)
	}

	ctx, cancel := context.WithTimeout(context.Background(), *timeout)
	defer cancel()

	base := strings.TrimPrefix(strings.TrimPrefix(strings.TrimRight(*relay, "/"), "https://"), "http://")
	scheme := "wss://"
	if strings.HasPrefix(*relay, "http://") {
		scheme = "ws://"
	}
	hdr := http.Header{}
	hdr.Set("Authorization", "Bearer "+tok)
	tr, err := transport.Dial(ctx, scheme+base+"/client", transport.DialOptions{Header: hdr})
	if err != nil {
		fatal("连接 relay 失败: " + err.Error())
	}
	sess := proto.NewSession(tr, proto.RoleInitiator, nil)
	defer sess.Close()
	// 整体看门狗：注册/通道读取都可能无限阻塞，超时即关闭会话并以 2 退出。
	// 先置位并输出，再 Close 唤醒阻塞的读循环，保证「整体超时」不被竞态吞掉。
	timer := time.AfterFunc(*timeout, func() {
		timedOut.Store(true)
		fmt.Fprintln(os.Stderr, "整体超时")
		sess.Close()
		os.Exit(2)
	})

	reg, _ := json.Marshal(proto.NewRegisterEvent("client", ""))
	if err := sess.SendEvent(reg); err != nil {
		fatal("发送 register 失败: " + err.Error())
	}
	select {
	case b := <-sess.Events():
		var ev map[string]any
		_ = json.Unmarshal(b, &ev)
		if ev["type"] != "registered" {
			bb, _ := json.Marshal(ev)
			fatal("注册被拒: " + string(bb))
		}
	case <-sess.Done():
		// 主动 Close（看门狗）时 Err 为 nil，不能直接 Error()。
		msg := "会话已关闭"
		if err := sess.Err(); err != nil {
			msg = err.Error()
		}
		fatal("注册失败: " + msg)
	case <-time.After(*timeout):
		fatal("等待 registered 超时")
	}

	open, _ := json.Marshal(map[string]string{"type": "exec", "target": *machine})
	ch, err := sess.OpenChannel(open)
	if err != nil {
		fatal("打开通道失败: " + err.Error())
	}

	var args any
	if err := json.Unmarshal([]byte(*argsJSON), &args); err != nil {
		fatal("args 不是合法 JSON: " + err.Error())
	}

	br := bufio.NewReader(ch)
	enc := json.NewEncoder(ch)
	send := func(id int, method string, params any) {
		if err := enc.Encode(map[string]any{"jsonrpc": "2.0", "id": id, "method": method, "params": params}); err != nil {
			fatal(fmt.Sprintf("发送 %s 失败: %v", method, err))
		}
	}
	readResp := func(id int) map[string]any {
		for {
			line, rerr := br.ReadBytes('\n')
			if len(line) > 0 {
				var m map[string]any
				if json.Unmarshal(line, &m) == nil {
					if m["id"] == nil {
						printNotification(m)
						continue
					}
					if got, ok := m["id"].(float64); ok && int(got) == id {
						return m
					}
				}
			}
			if rerr != nil {
				fatal("等待响应失败: " + rerr.Error())
			}
		}
	}

	send(1, "initialize", map[string]any{"protocolVersion": "2025-06-18"})
	if initResp := readResp(1); initResp["error"] != nil {
		b, _ := json.Marshal(initResp["error"])
		fatal("initialize 失败: " + string(b))
	}
	send(2, "tools/call", map[string]any{"name": *tool, "arguments": args})
	resp := readResp(2)
	timer.Stop() // 结果已到，停止看门狗，避免打印后被迟到的超时打断
	if e := resp["error"]; e != nil {
		b, _ := json.Marshal(e)
		fmt.Fprintln(os.Stderr, string(b))
		os.Exit(1)
	}
	b, _ := json.MarshalIndent(resp["result"], "", "  ")
	fmt.Println(string(b))
	_ = ch.Close()
}

func printNotification(m map[string]any) {
	method, _ := m["method"].(string)
	params, _ := m["params"].(map[string]any)
	data, _ := params["data"].(string)
	raw, err := base64.StdEncoding.DecodeString(data)
	if err != nil {
		return
	}
	switch method {
	case "ada/stdout":
		os.Stdout.Write(raw)
	case "ada/stderr":
		os.Stderr.Write(raw)
	}
}

func fatal(msg string) {
	if timedOut.Load() {
		os.Exit(2) // 看门狗已输出「整体超时」
	}
	fmt.Fprintln(os.Stderr, msg)
	os.Exit(2)
}
