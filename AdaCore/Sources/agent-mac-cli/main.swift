import Foundation
import AdaProtocol
import AgentMac

let env = ProcessInfo.processInfo.environment
guard let relay = env["ADA_RELAY_URL"], !relay.isEmpty,
      let token = env["ADA_TOKEN"], !token.isEmpty,
      let name = env["ADA_NAME"], !name.isEmpty else {
    FileHandle.standardError.write(Data("缺少 ADA_RELAY_URL / ADA_TOKEN / ADA_NAME\n".utf8))
    exit(2)
}
guard let url = URL(string: relay), url.host?.isEmpty == false,
      let scheme = url.scheme?.lowercased(),
      ["http", "https", "ws", "wss"].contains(scheme) else {
    FileHandle.standardError.write(Data("无效的 ADA_RELAY_URL（需为 http/https/ws/wss 且包含主机）: \(relay)\n".utf8))
    exit(2)
}
guard RelayURLPolicy.permits(url) else {
    FileHandle.standardError.write(Data("明文 ADA_RELAY_URL 的主机非回环：请改用 https/wss，或设置 ADA_ALLOW_INSECURE=1\n".utf8))
    exit(2)
}

let agent = Agent(config: AgentConfig(relayURL: url, token: token, name: name))
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
term.setEventHandler { Task { await agent.stop() } }
intr.setEventHandler { Task { await agent.stop() } }
term.resume()
intr.resume()

do {
    try await agent.run()
} catch {
    FileHandle.standardError.write(Data("agent 退出: \(error)\n".utf8))
    exit(1)
}
