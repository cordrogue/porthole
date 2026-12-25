import Foundation

/// One hour from first video. Reconnecting, rotating or waking keeps the same deadline.
public struct SessionLimit {
    private var deadline: ContinuousClock.Instant?
    public init() {}

    public mutating func started(at now: ContinuousClock.Instant = .now) {
        if deadline == nil { deadline = now.advanced(by: .seconds(3600)) }
    }

    public func remaining(at now: ContinuousClock.Instant = .now, unlimited: Bool, sample: Bool) -> Duration? {
        guard !unlimited, !sample, let deadline else { return nil }
        return max(.zero, now.duration(to: deadline))
    }
}
