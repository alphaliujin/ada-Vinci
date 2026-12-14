// DirectActionContractTests.swift
// 直连工具结果契约测试：Linux/Darwin fixture + 假 SSH 执行器。
//
// 所有 ApprovedDirectAction 都走真实审批流程（submit → 用户 approveOnce），
// 测试目标没有免审批后门。断言结果 JSON 与 internal/execengine 的契约一致。

import Foundation
import XCTest
@testable import AdaControllerCore

final class DirectActionContractTests: XCTestCase {

    final class ScriptedRunner: SSHProcessRunning, @unchecked Sendable {
        struct Call {
            let command: String
            let stdin: Data?
        }

        private let lock = NSLock()
        private var results: [SSHProcessResult]
        private(set) var calls: [Call] = []

        init(results: [SSHProcessResult]) {
            self.results = results
        }

        func run(executable: URL, arguments: [String], environment: [String: String],
                 passwordFIFO: URL?, password: String?, stdin: Data?,
                 timeout: Duration,
                 onStdout: (@Sendable (Data) -> Void)?,
                 onStderr: (@Sendable (Data) -> Void)?,
                 maxCollectedBytes: Int?) async throws -> SSHProcessResult {
            let command = arguments.last ?? ""
            let result: SSHProcessResult? = lock.withLock {
                calls.append(Call(command: command, stdin: stdin))
                return results.isEmpty ? nil : results.removeFirst()
            }
            if let result {
                if let onStdout { onStdout(result.stdout) }
                if let onStderr { onStderr(result.stderr) }
                return result
            }
            throw DirectToolError.remote("fake 结果耗尽")
        }
    }

    private struct Fixture {
        let service: ApprovedDirectActionService
        let runner: ScriptedRunner
        let machine: DirectMachine
        let gate: DirectActionApproval
        let sessionID: UUID
    }

    private func makeFixture(platform: String = "Linux",
                             results: [SSHProcessResult],
                             usesPassword: Bool = true,
                             password: String? = "pw") -> Fixture {
        let machine = DirectMachine(name: "vps", host: "vps.example",
                                    usesPassword: usesPassword)
        let uname = SSHProcessResult(exitCode: 0,
                                     stdout: Data("\(platform)\n".utf8),
                                     stderr: Data(), timedOut: false)
        let runner = ScriptedRunner(results: [uname] + results)
        let service = ApprovedDirectActionService(
            machineProvider: { _ in machine },
            passwordProvider: { _ in password },
            runner: DirectSSHRunner(executor: runner))
        return Fixture(service: service, runner: runner, machine: machine,
                       gate: DirectActionApproval(), sessionID: UUID())
    }

    /// 通过真实审批门闩取得一次性 ApprovedDirectAction。
    private func approve(_ fixture: Fixture,
                         tool: String,
                         arguments: [String: Any]) async throws -> ApprovedDirectAction {
        await fixture.gate.beginSession(fixture.sessionID)
        let data = try JSONSerialization.data(withJSONObject: arguments)
        let task = Task {
            await fixture.gate.submit(sessionID: fixture.sessionID,
                                      machineID: fixture.machine.id,
                                      machineName: fixture.machine.name,
                                      tool: tool, arguments: data)
        }
        let deadline = Date().addingTimeInterval(2)
        var request: DirectActionRequest?
        while Date() < deadline {
            request = await fixture.gate.currentRequest()
            if request != nil { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let unwrapped = try XCTUnwrap(request)
        let approved = await fixture.gate.approveOnce(requestID: unwrapped.id)
        let action = try XCTUnwrap(approved)
        _ = await task.value
        return action
    }

    private func resultJSON(_ result: DirectActionResult) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: result.json) as? [String: Any])
    }

    private func ok(_ stdout: String = "", _ stderr: String = "",
                    exit: Int32 = 0, truncated: Bool = false) -> SSHProcessResult {
        SSHProcessResult(exitCode: exit, stdout: Data(stdout.utf8),
                         stderr: Data(stderr.utf8), timedOut: false,
                         truncated: truncated)
    }

    private func perform(_ fixture: Fixture, tool: String,
                         arguments: [String: Any]) async throws -> [String: Any] {
        let action = try await approve(fixture, tool: tool, arguments: arguments)
        return try resultJSON(try await fixture.service.perform(action))
    }

    // MARK: - exec

    func testExecCarriesExitCodeOutputAndTruncation() async throws {
        let fixture = makeFixture(results: [ok("hello\n", "warn\n", exit: 3, truncated: true)])
        let json = try await perform(fixture, tool: "exec", arguments: [
            "command": "printf", "args": ["hello"],
            "cwd": "/tmp/a b", "env": ["K": "V"],
            "timeoutMs": 5000,
        ])
        XCTAssertEqual(json["exitCode"] as? Int, 3)
        XCTAssertEqual(json["truncated"] as? Bool, true)
        XCTAssertEqual(json["stdout"] as? String, "hello\n")
        XCTAssertEqual(json["stderr"] as? String, "warn\n")

        let command = fixture.runner.calls[1].command
        let expectedScript = "cd " + POSIXShell.quote("/tmp/a b")
            + " && env " + POSIXShell.quote("K") + "=" + POSIXShell.quote("V")
            + " printf " + POSIXShell.quote("hello")
        XCTAssertTrue(command.contains(POSIXShell.quote(expectedScript)), command)
        XCTAssertTrue(command.hasPrefix("/bin/sh -c "), "远端命令必须包裹 /bin/sh -c")
    }

    func testExecConnectionFailureIsNotReportedAsExitCode() async throws {
        let fixture = makeFixture(results: [ok("", "Permission denied (publickey).\n", exit: 255)])
        do {
            _ = try await perform(fixture, tool: "exec", arguments: ["command": "true"])
            XCTFail("连接/认证失败必须抛错")
        } catch let DirectToolError.connection(message) {
            XCTAssertTrue(message.contains("SSH"), message)
        }
    }

    /// 远端命令自己把 "permission denied" 写到 stderr 且非 255 退出时，
    /// 不得误判为 SSH 连接失败——这正是 exec 必须区分的两种结果。
    func testExecCommandStderrLooksLikeSSHFailureButExitsNon255() async throws {
        let fixture = makeFixture(results: [ok("", "permission denied\n", exit: 1)])
        let json = try await perform(fixture, tool: "exec", arguments: ["command": "cat"])
        XCTAssertEqual(json["exitCode"] as? Int, 1)
        XCTAssertEqual(json["stderr"] as? String, "permission denied\n")
    }

    // MARK: - file_read / file_write

    func testFileReadPaginationAndEOF() async throws {
        let content = Data("abcde".utf8).base64EncodedString()
        let fixture = makeFixture(results: [ok("__ADA_SIZE__5\n\(content)\n")])
        let json = try await perform(fixture, tool: "file_read", arguments: [
            "path": "/tmp/a b.txt", "offset": 2, "limit": 3,
        ])
        XCTAssertEqual(json["data"] as? String, content)
        XCTAssertEqual(json["totalSize"] as? Int64, 5)
        XCTAssertEqual(json["eof"] as? Bool, true)
        XCTAssertTrue(fixture.runner.calls[1].command.contains("tail -c +3"),
                      fixture.runner.calls[1].command)
        XCTAssertTrue(fixture.runner.calls[1].command.contains("'/tmp/a b.txt'"))
    }

    func testFileReadOffsetBeyondEOFReturnsEmpty() async throws {
        let fixture = makeFixture(results: [ok("__ADA_SIZE__5\n\n")])
        let json = try await perform(fixture, tool: "file_read", arguments: [
            "path": "/tmp/x", "offset": 10,
        ])
        XCTAssertEqual(json["data"] as? String, "")
        XCTAssertEqual(json["eof"] as? Bool, true)
    }

    func testFileReadRejectsOverflowingOffsetWithoutDispatch() async throws {
        let fixture = makeFixture(results: [])
        do {
            _ = try await perform(fixture, tool: "file_read", arguments: [
                "path": "/tmp/x", "offset": Int64.max,
            ])
            XCTFail("offset=Int64.max 必须拒绝")
        } catch let DirectToolError.invalidArguments(message) {
            XCTAssertTrue(message.contains("offset"), message)
        }
        XCTAssertEqual(fixture.runner.calls.count, 1, "只允许平台探测，不得派发读取")
    }

    func testFileReadEOFHandlesOffsetNearInt64Max() async throws {
        let content = Data("ab".utf8).base64EncodedString()
        let fixture = makeFixture(results: [ok("__ADA_SIZE__5\n\(content)\n")])
        let json = try await perform(fixture, tool: "file_read", arguments: [
            "path": "/tmp/x", "offset": Int64.max - 1,
        ])
        XCTAssertEqual(json["eof"] as? Bool, true)
    }

    func testFileWriteSendsBytesAndAppliesModeOnlyForNewFile() async throws {
        let fixture = makeFixture(results: [ok()])
        let payload = Data("hello".utf8)
        let json = try await perform(fixture, tool: "file_write", arguments: [
            "path": "/tmp/new.txt", "data": payload.base64EncodedString(), "mode": 420,
        ])
        XCTAssertEqual(json["written"] as? Int, 5)
        XCTAssertEqual(fixture.runner.calls[1].stdin, payload)
        let command = fixture.runner.calls[1].command
        XCTAssertTrue(command.contains("chmod 644"), command)
        XCTAssertTrue(command.contains("existed=0"), command)
    }

    func testFileWriteAllowsEmptyData() async throws {
        let fixture = makeFixture(results: [ok()])
        let json = try await perform(fixture, tool: "file_write", arguments: [
            "path": "/tmp/empty", "data": "",
        ])
        XCTAssertEqual(json["written"] as? Int, 0)
        XCTAssertEqual(fixture.runner.calls[1].stdin, Data())
    }

    // MARK: - file_edit

    func testFileEditRequiresUniqueMatchAndWritesBack() async throws {
        let fixture = makeFixture(results: [
            ok("8\n"), ok("foo bar\n"), ok(),
        ])
        let json = try await perform(fixture, tool: "file_edit", arguments: [
            "path": "/tmp/f", "oldText": "bar", "newText": "baz",
        ])
        XCTAssertEqual(json["replaced"] as? Int, 1)
        XCTAssertEqual(fixture.runner.calls[3].stdin, Data("foo baz\n".utf8))
    }

    func testFileEditRejectsNonUniqueAndLeavesFileUntouched() async throws {
        let fixture = makeFixture(results: [ok("8\n"), ok("foo foo\n")])
        do {
            _ = try await perform(fixture, tool: "file_edit", arguments: [
                "path": "/tmp/f", "oldText": "foo", "newText": "x",
            ])
            XCTFail("多次匹配必须拒绝")
        } catch let DirectToolError.invalidArguments(message) {
            XCTAssertTrue(message.contains("出现 2 次"), message)
        }
        XCTAssertEqual(fixture.runner.calls.count, 3, "uname + size + cat；不得写回")
    }

    func testFileEditRejectsMissingMatch() async throws {
        let fixture = makeFixture(results: [ok("3\n"), ok("abc")])
        do {
            _ = try await perform(fixture, tool: "file_edit", arguments: [
                "path": "/tmp/f", "oldText": "zzz", "newText": "x",
            ])
            XCTFail("零匹配必须拒绝")
        } catch let DirectToolError.invalidArguments(message) {
            XCTAssertTrue(message.contains("未在文件中出现"), message)
        }
    }

    // MARK: - file_list / file_stat / file_delete

    func testFileListLinuxFixtureIncludesSpacesAndSorts() async throws {
        let fixture = makeFixture(platform: "Linux", results: [ok(
            "12\t1800000000\tregular file\t./b file.txt\n" +
            "0\t1800000001\tdirectory\t./a-dir\n")])
        let json = try await perform(fixture, tool: "file_list", arguments: ["path": "/tmp/d"])
        let entries = try XCTUnwrap(json["entries"] as? [[String: Any]])
        XCTAssertEqual(entries.map { $0["name"] as? String }, ["a-dir", "b file.txt"])
        XCTAssertEqual(entries[0]["isDir"] as? Bool, true)
        XCTAssertEqual(entries[1]["size"] as? Int64, 12)
        XCTAssertEqual(entries[1]["modTime"] as? String, "2027-01-15T08:00:00Z")
        XCTAssertTrue(fixture.runner.calls[1].command.contains("stat -c"),
                      fixture.runner.calls[1].command)
    }

    func testFileListDarwinFixture() async throws {
        let fixture = makeFixture(platform: "Darwin", results: [ok(
            "5\t1800000000\tRegular File\t./x y\n")])
        let json = try await perform(fixture, tool: "file_list", arguments: ["path": "/tmp/d"])
        let entries = try XCTUnwrap(json["entries"] as? [[String: Any]])
        XCTAssertEqual(entries.first?["name"] as? String, "x y")
        XCTAssertEqual(entries.first?["isDir"] as? Bool, false)
        XCTAssertTrue(fixture.runner.calls[1].command.contains("stat -f"),
                      fixture.runner.calls[1].command)
    }

    func testFileListAmbiguousNameIsRejected() async throws {
        let fixture = makeFixture(results: [ok("12\t1800000000\tregular file\n")])
        do {
            _ = try await perform(fixture, tool: "file_list", arguments: ["path": "/tmp/d"])
            XCTFail("无法无歧义解析的名称必须拒绝")
        } catch let DirectToolError.invalidArguments(message) {
            XCTAssertTrue(message.contains("无歧义"), message)
        }
    }

    func testFileStatModesMatchGoFileModeString() async throws {
        let regular = makeFixture(results: [ok("123\tregular file\t1800000000\t644\n")])
        let regularJSON = try await perform(regular, tool: "file_stat",
                                            arguments: ["path": "/tmp/f"])
        XCTAssertEqual(regularJSON["mode"] as? String, "-rw-r--r--")
        XCTAssertEqual(regularJSON["isDir"] as? Bool, false)
        let regularCommand = regular.runner.calls[1].command
        XCTAssertTrue(regularCommand.contains("p="), regularCommand)
        XCTAssertTrue(regularCommand.contains("/tmp/f"), regularCommand)
        XCTAssertTrue(regularCommand.contains("\"$p\""), regularCommand)

        let directory = makeFixture(results: [ok("4096\tdirectory\t1800000000\t755\n")])
        let dirJSON = try await perform(directory, tool: "file_stat",
                                        arguments: ["path": "/tmp/d"])
        XCTAssertEqual(dirJSON["mode"] as? String, "drwxr-xr-x")
        XCTAssertEqual(dirJSON["isDir"] as? Bool, true)

        let setuid = makeFixture(results: [ok("10\tregular file\t1800000000\t4755\n")])
        let setuidJSON = try await perform(setuid, tool: "file_stat",
                                           arguments: ["path": "/tmp/s"])
        XCTAssertEqual(setuidJSON["mode"] as? String, "urwxr-xr-x")
    }

    func testFileDeleteMapsMarkers() async throws {
        let success = makeFixture(results: [ok()])
        let json = try await perform(success, tool: "file_delete",
                                     arguments: ["path": "/tmp/f"])
        XCTAssertEqual(json["deleted"] as? Bool, true)

        let nonEmpty = makeFixture(results: [ok("__ADA_ERR__notempty\n", exit: 7)])
        do {
            _ = try await perform(nonEmpty, tool: "file_delete",
                                  arguments: ["path": "/tmp/d"])
            XCTFail("非空目录必须拒绝")
        } catch let DirectToolError.directoryNotEmpty(path) {
            XCTAssertEqual(path, "/tmp/d")
        }

        let missing = makeFixture(results: [ok("__ADA_ERR__notfound\n", exit: 3)])
        do {
            _ = try await perform(missing, tool: "file_delete",
                                  arguments: ["path": "/tmp/none"])
            XCTFail("不存在必须报 notFound")
        } catch let DirectToolError.notFound(path) {
            XCTAssertEqual(path, "/tmp/none")
        }
    }

    // MARK: - process / system

    func testProcessListParsesNamesWithSpacesAndMemoryUnits() async throws {
        let fixture = makeFixture(results: [ok(
            "1 init 0.0 1024\n42 my proc 1.5 2048\n")])
        let json = try await perform(fixture, tool: "process_list", arguments: [:])
        let processes = try XCTUnwrap(json["processes"] as? [[String: Any]])
        XCTAssertEqual(processes.count, 2)
        XCTAssertEqual(processes[1]["pid"] as? Int, 42)
        XCTAssertEqual(processes[1]["name"] as? String, "my proc")
        XCTAssertEqual(processes[1]["memBytes"] as? Int64, 2_048 * 1024)
    }

    func testProcessListSkipsOverflowingRSS() async throws {
        let fixture = makeFixture(results: [ok(
            "1 huge 0.0 9223372036854775807\n2 ok 0.0 1024\n")])
        let json = try await perform(fixture, tool: "process_list", arguments: [:])
        let processes = try XCTUnwrap(json["processes"] as? [[String: Any]])
        XCTAssertEqual(processes.count, 1)
        XCTAssertEqual(processes[0]["pid"] as? Int, 2)
        XCTAssertEqual(processes[0]["memBytes"] as? Int64, 1024 * 1024)
    }

    func testProcessKillRejectsNonPositivePIDWithoutSSH() async throws {
        let fixture = makeFixture(results: [])
        do {
            _ = try await perform(fixture, tool: "process_kill", arguments: ["pid": 0])
            XCTFail("pid<=0 必须拒绝")
        } catch let DirectToolError.invalidArguments(message) {
            XCTAssertTrue(message.contains("pid"), message)
        }
        XCTAssertEqual(fixture.runner.calls.count, 1, "只允许平台探测，不得派发 kill")
    }

    func testProcessKillMapsNotFound() async throws {
        let fixture = makeFixture(results: [ok("__ADA_ERR__notfound\n", exit: 3)])
        do {
            _ = try await perform(fixture, tool: "process_kill", arguments: ["pid": 999])
            XCTFail("不存在必须报错")
        } catch let DirectToolError.notFound(message) {
            XCTAssertTrue(message.contains("999"), message)
        }
    }

    func testSystemInfoLinuxAndDarwin() async throws {
        let linux = makeFixture(results: [ok(
            "os=linux\narch=x86_64\nhostname=box\nload=0.1 0.2 0.3\nuptime=1234\n")])
        let linuxJSON = try await perform(linux, tool: "system_info", arguments: [:])
        XCTAssertEqual(linuxJSON["os"] as? String, "linux")
        XCTAssertEqual(linuxJSON["arch"] as? String, "x86_64")
        XCTAssertEqual(linuxJSON["hostname"] as? String, "box")
        XCTAssertEqual(linuxJSON["uptimeSec"] as? UInt64, 1234)
        XCTAssertEqual((linuxJSON["loadAvg"] as? [Double])?.count, 3)

        let darwin = makeFixture(platform: "Darwin", results: [ok(
            "os=darwin\narch=arm64\nhostname=mac\nload= 1.5 2.0 2.5\nuptime=99\n")])
        let darwinJSON = try await perform(darwin, tool: "system_info", arguments: [:])
        XCTAssertEqual(darwinJSON["os"] as? String, "darwin")
        XCTAssertEqual(darwinJSON["loadAvg"] as? [Double], [1.5, 2.0, 2.5])
    }

    func testSystemKeepAwakeUnsupportedOnDirectMachines() async throws {
        let fixture = makeFixture(results: [])
        do {
            _ = try await perform(fixture, tool: "system_keep_awake",
                                  arguments: ["action": "on", "durationSec": 60])
            XCTFail("system_keep_awake 不应在直连主机执行")
        } catch let error as DirectToolError {
            XCTAssertEqual(error, .unsupportedTool("system_keep_awake"))
            XCTAssertTrue(error.localizedDescription.contains("仅 Windows agent 支持"))
        }
        XCTAssertTrue(fixture.runner.calls.isEmpty, "不得发起平台探测或 SSH")
    }

    func testMissingPasswordFailsBeforeExecution() async throws {
        let fixture = makeFixture(results: [], usesPassword: true, password: nil)
        do {
            _ = try await perform(fixture, tool: "system_info", arguments: [:])
            XCTFail("缺密码必须 fail fast")
        } catch let DirectToolError.passwordMissing(name) {
            XCTAssertEqual(name, "vps")
        }
        XCTAssertTrue(fixture.runner.calls.isEmpty, "缺密码不得发起 SSH")
    }

    /// 防御纵深：绕过配置校验构造的机器也不能把 - 开头的主机/用户交给 ssh。
    func testRunnerRejectsOptionLikeHostBeforeSpawning() async throws {
        let runner = ScriptedRunner(results: [])
        let ssh = DirectSSHRunner(executor: runner)
        for bad in [
            DirectMachine(name: "vps", host: "-oProxyCommand=bad"),
            DirectMachine(name: "vps", host: "host", user: "-oX"),
        ] {
            do {
                _ = try await ssh.run(machine: bad, password: nil, script: "true")
                XCTFail("非法目标必须被拒绝")
            } catch let DirectLoginError.invalidMachine(message) {
                XCTAssertFalse(message.isEmpty)
            }
        }
        XCTAssertTrue(runner.calls.isEmpty, "非法目标不得启动进程")
    }
}
