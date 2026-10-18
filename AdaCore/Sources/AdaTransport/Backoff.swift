import Foundation

public struct Backoff: Sendable {
    private let base: Duration
    private let max: Duration
    private let jitter: Double
    private var current: Duration = .zero

    public init(base: Duration, max: Duration, jitter: Double) {
        self.base = base
        self.max = max
        self.jitter = jitter
    }

    public mutating func next() -> Duration {
        if current == .zero { current = base }
        else if current < max { current = current * 2 }
        if current > max { current = max }
        guard jitter > 0 else { return current }
        let factor = 1.0 + (Double.random(in: -1...1) * jitter)
        return .seconds(seconds(current) * factor)
    }

    public mutating func reset() { current = .zero }

    private func seconds(_ d: Duration) -> Double {
        let c = d.components
        return Double(c.seconds) + Double(c.attoseconds) / 1e18
    }
}
