import Foundation

/// Decides when to start the key tap again after macOS stopped it. The first try comes after a
/// short pause; each further stop doubles it, so a tap that keeps timing out cannot hold up
/// typing over and over. A pause chosen in the menu is never overridden.
struct TapRecovery {
    static let firstDelay: TimeInterval = 5
    static let maxDelay: TimeInterval = 300
    /// A tap that ran this long is healthy: the next stop starts from the short pause again.
    static let healthyAfter: TimeInterval = 120

    private var delay = TapRecovery.firstDelay
    private var retryAt: TimeInterval?
    private var runningSince: TimeInterval?

    /// Call regularly. Returns true when the tap should be started now.
    mutating func shouldRestart(now: TimeInterval, running: Bool, userPaused: Bool) -> Bool {
        if userPaused {
            self = TapRecovery()
            return false
        }
        if running {
            retryAt = nil
            let since = runningSince ?? now
            runningSince = since
            if now - since >= Self.healthyAfter { delay = Self.firstDelay }
            return false
        }
        runningSince = nil
        guard let due = retryAt else {
            retryAt = now + delay
            return false
        }
        guard now >= due else { return false }
        delay = min(delay * 2, Self.maxDelay)
        retryAt = now + delay
        return true
    }
}
