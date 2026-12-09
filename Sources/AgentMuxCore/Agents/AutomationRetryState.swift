import Foundation

/// Tracks automatic sends for one running agent. Rules share the send limit
/// and each rule can be paused independently.
public struct AutomationRetryState: Codable, Equatable, Sendable {
    public static let sendLimit = 3
    public static let sendWindowMinutes = 15
    public static let rapidRepeatWindow: TimeInterval = 60
    private static let sendWindow = TimeInterval(sendWindowMinutes * 60)

    public struct Reservation: Sendable {
        fileprivate let id: UUID
        public let number: Int
    }

    private struct Attempt: Codable, Equatable, Sendable {
        let id: UUID
        var ruleID: String?
        var date: Date
    }

    private var attempts: [Attempt] = []
    private var pausedRules: Set<String> = []

    public init() {}

    public func nextSendNumber(at now: Date) -> Int? {
        let count = attempts.count { now.timeIntervalSince($0.date) < Self.sendWindow }
        return count < Self.sendLimit ? count + 1 : nil
    }

    /// Reserve and persist a slot before sending. An interrupted send may
    /// have reached the terminal, even if the app never sees its result.
    public mutating func reserve(ruleID: String, at now: Date) -> Reservation? {
        attempts.removeAll { now.timeIntervalSince($0.date) >= Self.sendWindow }
        guard let number = nextSendNumber(at: now) else { return nil }
        let reservation = Reservation(id: UUID(), number: number)
        attempts.append(Attempt(id: reservation.id, ruleID: ruleID, date: now))
        return reservation
    }

    /// Refund only when we know Enter was never sent.
    public mutating func finish(_ reservation: Reservation, mayHaveSubmitted: Bool, at now: Date) {
        guard let index = attempts.firstIndex(where: { $0.id == reservation.id }) else { return }
        if mayHaveSubmitted {
            attempts[index].date = max(attempts[index].date, now)
        } else {
            attempts.remove(at: index)
        }
    }

    public func isPaused(_ ruleID: String) -> Bool { pausedRules.contains(ruleID) }

    /// Call when a new matching stop is observed, not on each repeated poll
    /// of a stop still on screen. Returns true only when the rule first pauses.
    public mutating func pauseIfRepeated(_ ruleID: String, enabled: Bool, at now: Date) -> Bool {
        guard enabled, attempts.contains(where: {
            $0.ruleID == ruleID && now.timeIntervalSince($0.date) < Self.rapidRepeatWindow
        }) else { return false }
        return pausedRules.insert(ruleID).inserted
    }

    public mutating func resume(_ ruleID: String) {
        guard pausedRules.remove(ruleID) != nil else { return }
        // Allow a fresh attempt without restoring consumed send slots.
        for index in attempts.indices where attempts[index].ruleID == ruleID {
            attempts[index].ruleID = nil
        }
    }
}
