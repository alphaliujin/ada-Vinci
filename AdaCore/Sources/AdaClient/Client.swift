import Foundation
import AdaProtocol
import AdaTransport

public final class Client {
    public let session: Session
    private init(session: Session) { self.session = session }

    public static func connect(relayURL: URL, token: String,
                               dialer: Handshake.Dialer? = nil,
                               statusProbe: Handshake.StatusProbe? = nil,
                               privateIP: String? = nil,
                               clientType: String? = nil,
                               machineTokenHashes: [String]? = nil,
                               timeout: Duration = .seconds(10)) async throws -> Client {
        let (session, _) = try await Handshake.connectAndRegister(
            baseURL: relayURL, endpoint: "client", token: token,
            role: "client", machineName: "", handler: nil,
            dialer: dialer, statusProbe: statusProbe,
            privateIP: privateIP, clientType: clientType,
            machineTokenHashes: machineTokenHashes, timeout: timeout)
        return Client(session: session)
    }

    public func openExec(machine: String) async throws -> Channel {
        try await session.openChannel(try OpenPayload(type: .exec, target: machine).json())
    }

    public func openForward(machine: String, dialAddr: String) async throws -> Channel {
        try await session.openChannel(
            try OpenPayload(type: .tcpForward, target: machine, dialAddr: dialAddr).json())
    }

    public func close() async { await session.close() }
}
