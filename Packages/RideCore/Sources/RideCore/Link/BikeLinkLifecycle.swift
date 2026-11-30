import Foundation

/// Which connection attempt owns the link. Every attempt (connect, reconnect,
/// switch to another bike) gets a new epoch. Timers check their epoch; delegate
/// callbacks are accepted only while that peripheral owns an active attempt.
public struct BikeLinkLifecycle: Sendable, Equatable {
    public enum EndReason: Sendable, Equatable {
        case interrupted
        case incompatible(BikeLinkFailure)
    }

    public enum EndAction: Sendable, Equatable {
        case retry(attempt: Int, delay: Duration)
        case fail(BikeLinkFailure)
    }

    public private(set) var target: UUID?
    public private(set) var epoch = 0
    public private(set) var retryAttempt = 0
    /// The epoch whose link passed GATT validation, if any.
    public private(set) var validatedEpoch: Int?
    private var active = false

    public init() {}

    /// Starts an attempt on `peripheral`. Returns the previous target when the rider
    /// switched bikes, so its connection can be cancelled first.
    @discardableResult
    public mutating func begin(_ peripheral: UUID) -> (epoch: Int, replaced: UUID?) {
        if isCurrent(peripheral) { return (epoch, nil) }
        let replaced = target.flatMap { $0 == peripheral ? nil : $0 }
        target = peripheral
        epoch += 1
        validatedEpoch = nil
        active = true
        return (epoch, replaced)
    }

    /// The link is torn down; whatever was in flight belongs to the past.
    public mutating func retire() {
        epoch += 1
        validatedEpoch = nil
        active = false
    }

    public mutating func forget() {
        retire()
        target = nil
    }

    public func owns(_ peripheral: UUID, epoch: Int) -> Bool {
        peripheral == target && epoch == self.epoch
    }

    public func isCurrent(_ peripheral: UUID) -> Bool { active && peripheral == target }

    public mutating func resetRetryBudget() { retryAttempt = 0 }

    /// The first end event owns teardown and the next state. Later callbacks from
    /// an app-issued cancellation have no authority, even for the same bike.
    public mutating func end(_ peripheral: UUID, reason: EndReason, retryWith policy: ReconnectPolicy?) -> EndAction? {
        guard isCurrent(peripheral) else { return nil }
        retire()
        switch reason {
        case .incompatible(let failure): return .fail(failure)
        case .interrupted:
            guard let policy else { return .fail(.connectTimeout) }
            let next = retryAttempt + 1
            guard let delay = policy.delay(beforeAttempt: next) else { return .fail(.gaveUp(attempts: retryAttempt)) }
            retryAttempt = next
            return .retry(attempt: next, delay: delay)
        }
    }

    /// Records a validated link; refused for a stale epoch.
    public mutating func validated(_ peripheral: UUID, epoch: Int) -> Bool {
        guard owns(peripheral, epoch: epoch), isCurrent(peripheral), validatedEpoch == nil else { return false }
        validatedEpoch = epoch
        return true
    }
}
