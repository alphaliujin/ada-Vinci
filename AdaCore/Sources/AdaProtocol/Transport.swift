import Foundation

public protocol Transport: AnyObject {
    func send(_ data: Data) async throws
    func receive() async throws -> Data
    func close() async
}

public enum TransportError: Error, Equatable {
    case closed
    case unexpectedText(String)
}
