import Foundation
import AdaProtocol

public enum Keepalive {
    public static func loop(session: Session, interval: Duration, timeout: Duration) async -> Error? {
        while true {
            do { try await session.ping(timeout: timeout) }
            catch { return error }
            do { try await Task.sleep(for: interval) }
            catch { return error }
        }
    }
}
