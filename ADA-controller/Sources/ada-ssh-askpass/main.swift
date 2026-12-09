// ada-ssh-askpass
// 随包 SSH askpass helper：只回答密码提示，密码从 0600 FIFO 读取。
//
// 约定：
// - ssh 以 `SSH_ASKPASS=<本程序>`、`SSH_ASKPASS_REQUIRE=force` 调用；
// - 密码只经 `ADA_SSH_ASKPASS_FIFO` 指向的命名管道传递，绝不放在 argv 或环境变量；
// - 非密码提示（主机密钥确认等）一律拒绝，避免被 ssh 的其它交互复用；
// - 15 秒未读到密码即放弃，防止 App 异常退出后 helper 悬挂。

import Darwin
import Foundation

alarm(15)

let prompt = CommandLine.arguments.dropFirst().first?.lowercased() ?? ""
guard prompt.contains("password") else {
    FileHandle.standardError.write(Data("ada-ssh-askpass: unsupported prompt\n".utf8))
    exit(1)
}
guard let fifoPath = ProcessInfo.processInfo.environment["ADA_SSH_ASKPASS_FIFO"],
      !fifoPath.isEmpty else {
    FileHandle.standardError.write(Data("ada-ssh-askpass: missing password channel\n".utf8))
    exit(1)
}

let fd = open(fifoPath, O_RDONLY)
guard fd >= 0 else {
    FileHandle.standardError.write(Data("ada-ssh-askpass: cannot open channel\n".utf8))
    exit(2)
}

var data = Data()
var buffer = [UInt8](repeating: 0, count: 4096)
while true {
    let count = buffer.withUnsafeMutableBytes { raw -> Int in
        guard let base = raw.baseAddress else { return 0 }
        return read(fd, base, raw.count)
    }
    if count <= 0 { break }
    data.append(contentsOf: buffer[0..<count])
    if data.contains(0x0a) { break }
}
close(fd)

guard var text = String(data: data, encoding: .utf8) else { exit(2) }
if let newline = text.firstIndex(of: "\n") {
    text = String(text[..<newline])
}
FileHandle.standardOutput.write(Data((text + "\n").utf8))
