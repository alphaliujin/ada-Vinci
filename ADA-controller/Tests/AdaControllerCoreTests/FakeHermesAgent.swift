// FakeHermesAgent.swift
// 测试用假 hermes-acp 对端：/usr/bin/python3 脚本，按场景（JSON 文件）应答 ACP 请求。
//
// 用法：FakeHermesAgent.makeScript(in: directory, scenario: [...])
// 返回 script（可执行）、scenarioURL、logURL；脚本把收到的每条消息按行
// 追加到 logURL（JSON），供测试断言握手顺序与请求载荷。

import Foundation

enum FakeHermesAgent {

    struct Fixture {
        let script: URL
        let scenario: URL
        let log: URL
    }

    static func makeScript(in directory: URL, scenario: [String: Any]) throws -> Fixture {
        let id = UUID().uuidString
        let script = directory.appendingPathComponent("fake-hermes-\(id).py")
        let scenarioURL = directory.appendingPathComponent("scenario-\(id).json")
        let logURL = directory.appendingPathComponent("requests-\(id).log")
        try ("#!/usr/bin/python3\n" + pythonSource).write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: script.path)
        let data = try JSONSerialization.data(withJSONObject: scenario)
        try data.write(to: scenarioURL)
        FileManager.default.createFile(atPath: logURL.path, contents: Data())
        return Fixture(script: script, scenario: scenarioURL, log: logURL)
    }

    /// 读取日志：每条是 JSON 对象；`kind` 字段来自原始消息（method 或 result 等）。
    static func logObjects(_ url: URL) -> [[String: Any]] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }

    private static let pythonSource = #"""
import json, sys, os
scenario_path = sys.argv[1]
log_path = sys.argv[2]
with open(scenario_path) as f:
    cfg = json.load(f)
log_file = open(log_path, "a")
def log(obj):
    log_file.write(json.dumps(obj, sort_keys=True) + "\n")
    log_file.flush()
def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()
def send_error(req_id, code, message):
    send({"jsonrpc": "2.0", "id": req_id, "error": {"code": code, "message": message}})
def update(sid, payload):
    send({"jsonrpc": "2.0", "method": "session/update",
          "params": {"sessionId": sid, "update": payload}})

session_id = cfg.get("sessionId", "fake-session-1")
new_session_id = cfg.get("newSessionId", session_id)
model = cfg.get("model", "fake-model")
created_sessions = 0
prompt_count = 0
permission_seq = 0

def run_actions(sid, actions):
    global permission_seq
    for action in actions:
        if "text" in action:
            kind = "agent_thought_chunk" if action.get("thought") else "agent_message_chunk"
            payload = {"sessionUpdate": kind,
                       "content": {"type": "text", "text": action["text"]}}
            if "messageId" in action:
                payload["messageId"] = action["messageId"]
            update(sid, payload)
        elif "toolCall" in action:
            tc = dict(action["toolCall"])
            tc["sessionUpdate"] = "tool_call"
            update(sid, tc)
        elif "toolUpdate" in action:
            tu = dict(action["toolUpdate"])
            tu["sessionUpdate"] = "tool_call_update"
            update(sid, tu)
        elif "update" in action:
            update(sid, action["update"])
        elif "permission" in action:
            permission_seq += 1
            p = action["permission"]
            req_id = p.get("id", 9000 + permission_seq)
            send({"jsonrpc": "2.0", "id": req_id, "method": "session/request_permission",
                  "params": {"sessionId": sid,
                             "toolCall": p.get("toolCall", {}),
                             "options": p.get("options", [])}})
            line = sys.stdin.readline()
            if not line:
                sys.exit(0)
            try:
                msg = json.loads(line)
            except Exception:
                msg = {"raw": line}
            log({"permissionResponse": msg})
        elif "exit" in action:
            log({"exiting": action["exit"]})
            sys.exit(action["exit"])
        elif "oversized" in action:
            sys.stdout.write(json.dumps({"jsonrpc": "2.0", "method": "noise",
                                         "params": {"x": "a" * int(action["oversized"])}}) + "\n")
            sys.stdout.flush()

for line in sys.stdin:
    if not line.strip():
        continue
    msg = json.loads(line)
    if "method" not in msg:
        log({"permissionResponse": msg})
        continue
    method = msg["method"]
    req_id = msg.get("id")
    params = msg.get("params", {})
    log(msg)
    if req_id is None:
        continue
    if method == "initialize":
        if cfg.get("initializeHang"):
            continue
        if cfg.get("oversizedOnInitialize"):
            sys.stdout.write(json.dumps({"jsonrpc": "2.0", "method": "noise",
                                         "params": {"x": "a" * int(cfg["oversizedOnInitialize"])}}) + "\n")
            sys.stdout.flush()
            continue
        send({"jsonrpc": "2.0", "id": req_id, "result": {
            "protocolVersion": 1, "agentInfo": {"name": "fake"}, "agentCapabilities": {}}})
    elif method == "session/new":
        created_sessions += 1
        asid = cfg.get("newSessionId", session_id)
        send({"jsonrpc": "2.0", "id": req_id, "result": {
            "sessionId": asid,
            "models": {"currentModelId": model,
                       "availableModels": [{"modelId": model, "name": model}]}}})
    elif method == "session/resume":
        if cfg.get("resumeError"):
            send_error(req_id, -32000, "session not found")
            continue
        sid = params.get("sessionId", session_id)
        if cfg.get("resumeReplay"):
            run_actions(sid, [
                {"text": "old user", "messageId": "replay-u", "thought": False},
                {"toolCall": {"toolCallId": "replay-tool", "title": "old tool",
                              "kind": "other", "status": "pending", "rawInput": {}}},
                {"toolUpdate": {"toolCallId": "replay-tool", "status": "completed",
                                "rawOutput": "old output"}},
            ])
        send({"jsonrpc": "2.0", "id": req_id, "result": {
            "models": {"currentModelId": model}}})
    elif method == "session/prompt":
        prompt_count += 1
        sid = params.get("sessionId", session_id)
        script = None
        plans = cfg.get("promptScripts") or []
        if prompt_count <= len(plans):
            script = plans[prompt_count - 1]
        if script is None:
            script = {"actions": cfg.get("promptActions", []),
                      "stopReason": cfg.get("promptStopReason", "end_turn")}
        run_actions(sid, script.get("actions", []))
        if "error" in script:
            err = script["error"]
            send_error(req_id, err.get("code", -32000), err.get("message", "prompt failed"))
        else:
            send({"jsonrpc": "2.0", "id": req_id,
                  "result": {"stopReason": script.get("stopReason", "end_turn")}})
    elif method == "session/set_model":
        send({"jsonrpc": "2.0", "id": req_id, "result": {}})
    elif method == "session/set_mode":
        send({"jsonrpc": "2.0", "id": req_id, "result": {}})
    else:
        send_error(req_id, -32601, "Method not found")
"""#
}
