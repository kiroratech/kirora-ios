import Foundation

/// Timings for in-app messages; shorter in tests.
struct InAppTiming: Sendable {
    /// A stream silent this long has gone: Kirora pings every 15 seconds, so this is three
    /// missed pings, as on the web.
    var quiet: Double = 45
    /// The first wait before reconnecting, doubling with jitter up to `maxRetry`.
    var reconnect: Double = 1
    /// A stream open this long was healthy: the waits before reconnecting start over.
    var stable: Double = 30
    /// The first wait after a failed Confirm, draw or report (format 14.4: at least 5 s).
    /// Also the shortest after Confirm answers `notYet`.
    var retry: Double = 5
    var maxRetry: Double = 5 * 60
    /// A Confirm still unanswered after this has failed (format 14.3).
    var confirmTimeout: Double = 3
    /// The stream down this long is the device offline, not a brief reconnect: the inbox
    /// says its messages are the ones saved (as on the web).
    var offline: Double = 5
    /// How long `showMessage` waits for the sign-in under way and the stream, and a button
    /// that shows the next message waits for the stream.
    var streamWait: Double = 10
    /// How long a resumed tour step waits on its screen for its element (correction 17).
    var elementWait: Double = 5
    /// A message put back sooner than this never really showed: it waits this long before
    /// Kirora is asked again, so one that can't stay up doesn't ask over and over.
    var putBackWait: Double = 1
}

/// The waits after failures: from `first`, doubling up to `most`. The jitter only adds (up
/// to half again), so a wait is never shorter than its step (format 14.4) nor than Kirora
/// asked, and never longer than `most` unless Kirora asks for longer. (Event delivery's
/// `Backoff` jitters both ways, which format 14.4 doesn't allow.)
struct InAppBackoff: Sendable {
    private let first: Double
    private let most: Double
    private var next: Double
    /// After a failure, nothing is tried before this.
    private var ownUntil = Date.distantPast
    /// Nor before this, which Kirora asked for, even when trying at once.
    private var serverUntil = Date.distantPast

    init(first: Double, most: Double) {
        self.first = first
        self.most = most
        next = first
    }

    /// A try failed, Kirora asking for at least `atLeast` seconds: answers the wait.
    mutating func failed(atLeast: Double = 0) -> Double {
        let jittered = min(next * (1 + Double.random(in: 0..<0.5)), most)
        next = min(next * 2, most)
        let wait = min(max(jittered, atLeast), maxWaitSeconds)
        ownUntil = Date().addingTimeInterval(wait)
        serverUntil = atLeast > 0 ? ownUntil : .distantPast
        return wait
    }

    /// When the next try may be made; `waivingOwnDelay`, as when the device comes back
    /// online, only Kirora's wait holds.
    func notBefore(waivingOwnDelay: Bool) -> Date {
        waivingOwnDelay ? serverUntil : ownUntil
    }

    mutating func succeeded() {
        next = first
        ownUntil = .distantPast
        serverUntil = .distantPast
    }
}
