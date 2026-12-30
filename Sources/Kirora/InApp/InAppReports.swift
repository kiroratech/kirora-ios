import Foundation

/// A report object (format 15.1), with the copy's id named `messageId` (correction 3).
struct InAppReport: Sendable, Equatable, Codable {
    enum Kind: String, Sendable, Codable {
        case displayed, stepViewed, clicked, answered, completed
        case videoStarted, videoCompleted, dismissed, failed, unsupported
    }

    let reportId: String
    let messageId: String
    var displayId: String?
    let revision: Int
    let type: Kind
    let occurredAt: String
    var stepId: String?
    var componentId: String?
    var answers: [String: JSONValue]?
    var reason: String?
    var feature: String?

    init(_ report: NewInAppReport, reportId: String = newId(), at date: Date = Date()) {
        self.reportId = reportId
        messageId = report.messageId
        displayId = report.displayId
        revision = report.revision
        type = report.type
        occurredAt = isoTimestamp(date)
        stepId = report.stepId
        componentId = report.componentId
        answers = report.answers
        reason = report.reason
        feature = report.feature
    }
}

/// A report as the SDK makes it, before it has an id and a time.
struct NewInAppReport: Sendable, Equatable {
    var messageId: String
    var revision: Int
    var type: InAppReport.Kind
    var displayId: String?
    var stepId: String?
    var componentId: String?
    var answers: [String: JSONValue]?
    var reason: String?
    var feature: String?
    /// The contact's own entry: a click that saves a choice to the contact (`setAttribute`),
    /// or the close that ends an answered survey.
    var ownEntry = false
}

extension InAppReport.Kind {
    /// What the contact saw or did, sent only with tracking consent. Without it only what
    /// they entered goes: answers, a choice a click saves, and the close that ends an answered
    /// survey (`ownEntry`) (owner, 17 and 19 December 2026; in-app-messaging.md, decision 8).
    func isTracking(ownEntry: Bool) -> Bool {
        self != .answered && self != .completed && !((self == .clicked || self == .dismissed) && ownEntry)
    }
}

/// In-app reports, kept on the device until Kirora answers for them (format 15.4): those
/// its answer lists are recorded, and those it leaves out were malformed, so neither is
/// sent again. Each goes as the user it belongs to, never another.
final class InAppReports: @unchecked Sendable {
    /// Most reports in one call (`POST /in-app/reports`).
    static let batchSize = 100
    private struct State {
        /// The send under way, by number, so a cancelled one that ends late changes nothing.
        var sending: (id: Int, task: Task<Void, Never>)?
        var sends = 0
        /// A send was asked for during one: run when it ends.
        var sendAgain = false
        var backoff: InAppBackoff
        var retry: Task<Void, Never>?
        var stopped = false
    }

    private let api: ClientAPI
    private let identity: Identity
    private let store: InAppReportStore
    private let log: Log
    private let trackingAllowed: @Sendable () -> Bool
    private let state: Locked<State>

    init(
        api: ClientAPI, identity: Identity, file: PersistentFile, log: Log, timing: InAppTiming,
        trackingAllowed: @escaping @Sendable () -> Bool
    ) {
        self.api = api
        self.identity = identity
        store = .shared(file: file)
        self.log = log
        self.trackingAllowed = trackingAllowed
        state = Locked(State(backoff: InAppBackoff(first: timing.retry, most: timing.maxRetry)))
        store.onRecovered { [weak self] in self?.send() }
    }

    /// Keeps `report` for `owner` and sends it. Returns at once. Without tracking consent,
    /// what the contact saw or did isn't kept at all, so a later yes never sends it.
    func add(_ report: InAppReport, owner: String, own: Bool) {
        // Read first, so a withdrawal just after the check still stops it.
        let withdrawals = store.withdrawals
        guard trackingAllowed() || !report.type.isTracking(ownEntry: own) else { return }
        store.add(.init(owner: owner, report: report, own: own ? true : nil), withdrawals: withdrawals) { self.send() }
    }

    /// Forgets every report of `owner`, after any added before: they're the outgoing
    /// user's. Never on the app's thread.
    func forget(owner: String) {
        store.forget { $0.owner == owner }
    }

    /// Forgets every report waiting: nobody is signed in, so they're all past users'.
    func forgetAll() {
        store.forget { _ in true }
    }

    /// Forgets what the contact saw or did, unsent: tracking consent was withdrawn. None is
    /// sent once this returns, even if consent is given again at once. A call that may hold
    /// some is cancelled, and the rest sent again without them. Never waits for the disk.
    func forgetTracking() {
        store.forgetTracking()
        let cancelled = state.withLock { state -> Bool in
            guard let sending = state.sending else { return false }
            sending.task.cancel()
            state.sending = nil
            return true
        }
        if cancelled { send() }
    }

    /// Stops sending, keeping what waits.
    func stop() {
        state.withLock { state in
            state.stopped = true
            state.retry?.cancel()
            state.retry = nil
        }
    }

    /// Sends what waits for the user signed in now, unless a send is under way or waiting
    /// after a failure. `now`: without waiting out the backoff, as when the device comes
    /// back online, but still after any wait Kirora asked for.
    func send(now: Bool = false) {
        state.withLock { state in
            guard !state.stopped, Date() >= state.backoff.notBefore(waivingOwnDelay: now) else { return }
            if state.sending != nil {
                state.sendAgain = true
                return
            }
            state.retry?.cancel()
            state.retry = nil
            state.sends += 1
            let id = state.sends
            // It waits for this lock before it starts, so `sending` is set first.
            // Belongs to no caller, even when an inbox method's report started it.
            state.sending = (id, Task { await Identity.$callerHearsFailures.withValue(false) { await self.sendAll(id) } })
        }
    }

    /// Sends what waits, and waits for it: before the app is suspended.
    func flush() async {
        // After the reports already being added.
        await store.changesDone()
        send(now: true)
        await state.withLock { $0.sending?.task }?.value
        await store.writesDone()
    }

    /// Waits for what's been changed to be saved, for tests.
    func waitForWrites() {
        store.waitForWrites()
    }

    /// How many reports wait, for tests.
    var waitingCount: Int { store.count }

    private func sendAll(_ id: Int) async {
        let finished = await sendWaiting()
        let again = state.withLock { state -> Bool in
            guard state.sending?.id == id else { return false }
            state.sending = nil
            if finished { state.backoff.succeeded() }
            defer { state.sendAgain = false }
            return state.sendAgain
        }
        if again { send() }
    }

    /// Sends every report waiting for the user signed in now. False if one failed.
    private func sendWaiting() async -> Bool {
        guard let user = identity.sendingUser else { return true }
        // Answered in this send: never sent twice, even if storing failed.
        var answered = Set<String>()
        store.removeOld()
        var batchLimit = Self.batchSize
        while !Task.isCancelled {
            let allowed = trackingAllowed()
            let batch = store.first(batchLimit) { waiting in
                waiting.owner == user.subject && !answered.contains(waiting.report.reportId) && (allowed || !waiting.isTracking)
            }
            guard !batch.isEmpty, !state.withLock({ $0.stopped }), identity.user?.subject == user.subject else { return true }
            do {
                try await api.request("POST", "/in-app/reports", body: ReportsBody(reports: batch), as: user)
            } catch {
                if Task.isCancelled { return false }
                // The user's token was refused: the app has heard, and the reports wait for
                // the next sign-in rather than being tried with it again.
                let status = (error as? KiroraApiError)?.status
                if status == 401 { return false }
                // Too large: sent in halves, as on the web. One too large by itself is
                // dropped, or it would hold back every report after it.
                if status == 413, batch.count > 1 {
                    batchLimit = (batch.count + 1) / 2
                    continue
                }
                guard status == 413 else {
                    log.debug("In-app reports not sent; trying again later", error)
                    scheduleRetry(after: error)
                    return false
                }
                log.error("An in-app report was dropped: too large to send", error)
                batchLimit = Self.batchSize
            }
            // Recorded, malformed or too large: never sent again.
            batch.forEach { answered.insert($0.reportId) }
            let done = answered
            store.remove { done.contains($0.report.reportId) }
        }
        return false
    }

    private func scheduleRetry(after error: Error) {
        state.withLock { state in
            let wait = state.backoff.failed(atLeast: error.retryAfterSeconds)
            state.retry = Task { [weak self] in
                await sleep(seconds: wait)
                guard !Task.isCancelled, let self else { return }
                self.send()
            }
        }
    }
}

private struct ReportsBody: Encodable, Sendable {
    let reports: [InAppReport]
}

/// The files in-app messages left when they were last on, while they're off: a sign-out or
/// a withdrawn consent still reaches them, so nothing forgotten comes back when they're on
/// again. Never sends anything, and works off the caller's thread, in order.
final class InAppLeftovers: Sendable {
    private let file: PersistentFile
    private let reports: InAppReports
    private let queue = DispatchQueue(label: "io.kirora.sdk.in-app-leftovers", qos: .utility)

    init(file: PersistentFile, reports: InAppReports) {
        self.file = file
        self.reports = reports
        reports.stop()
    }

    /// Every message, inbox and report saved is a past user's.
    func signedOut() {
        queue.async { [self] in
            reports.forgetAll()
            deleteIfUnreadable()
            file.write { nil }
        }
    }

    func trackingWithdrawn() {
        reports.forgetTracking()
        queue.async { [self] in deleteIfUnreadable() }
    }

    private func deleteIfUnreadable() {
        // Only a read finds out.
        file.readNow { _ in }
        file.deleteIfUnreadable()
    }

    /// For tests: after what was asked for so far.
    func done() {
        queue.sync {}
        reports.waitForWrites()
        file.waitForWrites()
    }
}
