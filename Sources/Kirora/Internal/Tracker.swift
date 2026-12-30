import Foundation

let sessionStartedEvent = "Session Started"
let screenViewedEvent = "Screen Viewed"

/// A visit ends after 30 minutes without activity.
let sessionTimeout: Double = 30 * 60
/// How often the foreground keeps its visit alive: well inside the timeout.
let sessionKeepAlive: Double = 5 * 60

/// Tracking consent. With `requireTrackingConsent`, nothing is tracked until the user says
/// yes; without it, until they say no. The answer is kept in the app's store, per
/// workspace: in memory at once, shared by every client of the workspace, and saved.
///
/// A refusal is also kept in a second store of its own (`consent.json`, which nothing else
/// writes), so losing or corrupting either file can't lose it: either one saying
/// `refused` is a refusal, and a grant clears both.
///
/// If the main store's answer was lost (its file couldn't be read), a grant is never
/// assumed. With `requireTrackingConsent`, nothing is tracked until a fresh answer. Without
/// it, tracking goes on as on a fresh install, but only once the refusal copy has been read
/// and holds no refusal; while it can't be read either, nothing is tracked.
struct TrackingConsent: Sendable {
    let store: KeyValueStore
    /// The second copy of a refusal.
    let refusals: KeyValueStore
    let required: Bool
    let log: Log
    private let warned = Locked(false)

    init(store: KeyValueStore, refusals: KeyValueStore, required: Bool, log: Log = Log(level: .none)) {
        self.store = store
        self.refusals = refusals
        self.required = required
        self.log = log
    }

    var allowed: Bool {
        // One read of each copy; whether the main one was lost is asked only without an answer.
        let answer = store.string(StorageKeys.trackingConsent)
        if answer == "refused" || refusals.string(StorageKeys.trackingConsent) == "refused" { return false }
        if answer == "granted" { return true }
        guard Self.lost(store) else { return !required }
        if required {
            warnOnce("The saved tracking consent answer can't be read: nothing is tracked until setTrackingConsent(_:) is called again")
            return false
        }
        if Self.lost(refusals) {
            warnOnce("The saved tracking consent answer can't be read, nor whether the user refused: nothing is tracked until one can be, or setTrackingConsent(_:) is called again")
            return false
        }
        warnOnce("The saved tracking consent answer can't be read; no refusal is on record, so tracking goes on as on a fresh install")
        return true
    }

    /// The user said no, as opposed to not having answered yet: in either copy.
    var refused: Bool {
        store.string(StorageKeys.trackingConsent) == "refused"
            || refusals.string(StorageKeys.trackingConsent) == "refused"
    }

    /// Records the answer, in both copies. True if tracking has just become allowed.
    func answer(_ granted: Bool) -> Bool {
        let newlyAllowed = granted && !allowed
        // The refusal copy first, either way: a refusal is on record somewhere as soon as
        // possible, and a grant leaves the main copy's refusal until the copy is cleared.
        refusals.set(granted ? nil : "refused", for: StorageKeys.trackingConsent)
        store.set(granted ? "granted" : "refused", for: StorageKeys.trackingConsent)
        // A fresh answer: whatever either file lost no longer matters to this workspace.
        if Self.lost(store) { store.set("0", for: StorageKeys.trackingConsentUnknown) }
        if Self.lost(refusals) { refusals.set("0", for: StorageKeys.trackingConsentUnknown) }
        if store.writeFailed || (!granted && refusals.writeFailed) {
            log.error("The tracking consent answer can't be saved on this device: it holds until the app is closed, then ask again")
        }
        return newlyAllowed
    }

    private func warnOnce(_ message: String) {
        if warned.claimOnce() { log.error(message) }
    }

    /// Whether what `store` held for this workspace may have been lost (its file couldn't be
    /// read, or decoded), with no fresh answer since.
    private static func lost(_ store: KeyValueStore) -> Bool {
        switch store.string(StorageKeys.trackingConsentUnknown) {
        case "1": return true
        case "0": return false
        default: return store.string(StorageKeys.stateUnreadable) == "1"
        }
    }
}

/// The current visit, kept in device storage so a relaunch continues it. Read once and kept
/// in memory; written when a visit starts, when the app goes to the background, and at most
/// once a minute otherwise: a minute is nothing against the 30-minute timeout.
///
/// A visit is its owner's: the user signed in when it began, or nobody. A different user's
/// activity begins a visit of their own; one begun before sign-in becomes the user's.
final class Sessions: @unchecked Sendable {
    private struct Stored: Codable, Equatable {
        var sessionId: String
        var lastActivityAt: Int64
        /// Whose visit: the token subject, or nil before sign-in.
        var owner: String?
    }

    /// The visit as last recorded, and when it was last written.
    private struct State {
        var loaded = false
        var current: Stored?
        var writtenAt: Int64 = 0
        /// Visits ended since launch: by the timeout, or another user's activity. Never
        /// by a change of tracking consent (`end()`).
        var ended = 0
    }

    private static let writeEvery: Int64 = 60_000

    private let store: KeyValueStore
    private let now: @Sendable () -> Date
    private let state = Locked(State())

    init(store: KeyValueStore, now: @escaping @Sendable () -> Date) {
        self.store = store
        self.now = now
    }

    /// Records `owner`'s activity on the current visit. `started` is true if a new one began;
    /// `visitOwner` is whose visit it is: before sign-in, a user's whose visit it continues.
    /// `isClaimed` is true if a visit begun by nobody has just become `owner`'s.
    func touch(owner: String?) -> (sessionId: String, started: Bool, visitOwner: String?, isClaimed: Bool) {
        state.withLock { state in
            var live = liveSessionId(&state)
            if live == nil, state.current != nil { state.ended += 1 }
            if live != nil, let owner, let current = state.current?.owner, current != owner {
                live = nil
                state.ended += 1
            }
            let sessionId = live ?? newId()
            let isClaimed = live != nil && owner != nil && state.current?.owner == nil
            let keptOwner = owner ?? (live == nil ? nil : state.current?.owner)
            record(sessionId, owner: keptOwner, &state, writeNow: live == nil || keptOwner != state.current?.owner)
            return (sessionId, live == nil, keptOwner, isClaimed)
        }
    }

    /// Extends the current visit without starting one, so time in the foreground never
    /// ends a visit but a timer alone never begins one. `writeNow` before suspension.
    func keepAlive(writeNow: Bool = false) {
        state.withLock { state in
            if let sessionId = liveSessionId(&state) {
                record(sessionId, owner: state.current?.owner, &state, writeNow: writeNow)
            }
        }
    }

    /// The current visit's id, if one is live; neither starts nor extends one.
    var currentId: String? { state.withLock { liveSessionId(&$0) } }

    /// Which visit this is since launch, for what's shown once a visit (format 15.2). It
    /// moves on at the timeout, even before the next activity, and when another user's
    /// activity begins one; not when tracking consent starts or ends a session.
    var visitNumber: Int {
        state.withLock { state in
            let timedOut = liveSessionId(&state) == nil && state.current != nil
            return state.ended + (timedOut ? 1 : 0)
        }
    }

    /// Ends the visit; with an `owner`, only if it's theirs, as they sign out (one begun
    /// since, by nobody, goes on, and becomes the next user's).
    func end(ifOwnedBy owner: String? = nil) {
        state.withLock { state in
            if let owner {
                _ = liveSessionId(&state)
                guard state.current?.owner == owner else { return }
            }
            state = State(loaded: true, ended: state.ended)
            store.set(nil, for: StorageKeys.session)
        }
    }

    private func record(_ sessionId: String, owner: String?, _ state: inout State, writeNow: Bool) {
        let at = epochMs(now())
        state.current = Stored(sessionId: sessionId, lastActivityAt: at, owner: owner)
        if writeNow || at - state.writtenAt >= Self.writeEvery {
            store.setJSON(state.current, for: StorageKeys.session)
            state.writtenAt = at
        }
    }

    private func liveSessionId(_ state: inout State) -> String? {
        if !state.loaded {
            state.current = store.json(Stored.self, StorageKeys.session)
            state.loaded = true
        }
        guard let current = state.current else { return nil }
        let idle = Double(epochMs(now()) - current.lastActivityAt) / 1000
        return idle < sessionTimeout ? current.sessionId : nil
    }
}

/// Turns what the app tracks into queued events: their time, visit and device, owned by
/// whoever is signed in, passed through the app's `beforeSend`. Nothing is recorded without
/// tracking consent, and nothing here throws: a failure is logged, so it never breaks the app.
///
/// Everything runs on the caller's thread. Events are built under one lock, with the user
/// signed in at that moment, and queued in the order they're tracked. The app's
/// `beforeSend` runs outside the lock, so a hook that waits on another thread that is
/// itself tracking can't freeze the app; with a hook, events tracked at the same moment on
/// different threads may be queued in either order (each keeps its own time).
final class Tracker: @unchecked Sendable {
    private let identity: Identity
    private let queue: EventQueue
    private let consent: TrackingConsent
    private let sessions: Sessions

    /// The current visit's id, if one is live.
    var currentSessionId: String? { sessions.currentId }
    /// Which visit this is since launch (``Sessions/visitNumber``).
    var visitNumber: Int { sessions.visitNumber }
    private let deviceId: DeviceId
    private let deviceInfo: DeviceInfo
    private let trackSessions: Bool
    private let beforeSend: (@Sendable (BeforeSendEvent) throws -> BeforeSendEvent?)?
    private let log: Log
    private let now: @Sendable () -> Date
    private let onQueued: @Sendable (Int) -> Void
    private let lock = NSLock()
    /// Events built under `lock`, waiting for `beforeSend` outside it. Only under `lock`.
    private var drafts: [Draft] = []

    /// An event as built, before `beforeSend`.
    private struct Draft {
        let name: String
        let properties: [String: JSONValue]
        let context: [String: JSONValue]
        let occurredAt: String
        let idempotencyKey: String
    }

    /// The events the latest sign-in adopted, by key, to give back if Kirora refuses its
    /// token before ever accepting it. Only under `lock`.
    private var adoption: (user: SignedInUser, keys: Set<String>)?

    /// For each logout still waiting, by number: the events that were waiting for a sign-in
    /// as it began, tracked since the logout before. Held for a sign-in already under way
    /// then (one that lands leaving), and never for a later one. Only under `lock`.
    /// By key, each with whether it continued a signed-in user's visit.
    private var held: [Int: [String: Bool]] = [:]
    /// The ids of the logouts not over yet. Only under `lock`.
    private var logoutIds = Set<String>()

    init(
        identity: Identity,
        queue: EventQueue,
        consent: TrackingConsent,
        sessions: Sessions,
        deviceId: DeviceId,
        deviceInfo: DeviceInfo,
        trackSessions: Bool,
        beforeSend: (@Sendable (BeforeSendEvent) throws -> BeforeSendEvent?)? = nil,
        log: Log,
        now: @escaping @Sendable () -> Date,
        onQueued: @escaping @Sendable (Int) -> Void
    ) {
        self.identity = identity
        self.queue = queue
        self.consent = consent
        self.sessions = sessions
        self.deviceId = deviceId
        self.deviceInfo = deviceInfo
        self.trackSessions = trackSessions
        self.beforeSend = beforeSend
        self.log = log
        self.now = now
        self.onQueued = onQueued
    }

    /// Builds the event right away so its time is accurate, then queues it. Kirora decides
    /// whether its name is acceptable. `beforeHook` runs once it's built, or refused for want
    /// of consent, before the app's `beforeSend`, which may take a while.
    func track(_ name: String, properties: [String: JSONValue], beforeHook: () -> Void = {}) {
        exclusively({
            guard consent.allowed else { return }
            let owner = identity.capturingSubject
            capture(name, properties, touchSession(owner), owner)
        }, beforeHook: beforeHook)
    }

    /// Activity keeps the visit alive, or starts a new one with `Session Started`.
    func noteActivity() {
        exclusively {
            guard consent.allowed else { return }
            _ = touchSession(identity.capturingSubject)
        }
    }

    /// Extends the current visit without starting one, e.g. while in the foreground.
    /// `writeNow` as the app goes to the background.
    func keepSessionAlive(writeNow: Bool = false) {
        exclusively {
            if trackSessions, consent.allowed { sessions.keepAlive(writeNow: writeNow) }
        }
    }

    /// Tracks the events `build` makes, building them only if tracking is allowed: building
    /// may store state (the app's version, for lifecycle events), which consent covers too.
    func trackAll(_ build: () -> [(String, [String: JSONValue])]) {
        exclusively {
            guard consent.allowed else { return }
            let owner = identity.capturingSubject
            for (name, properties) in build() {
                capture(name, properties, touchSession(owner), owner)
            }
        }
    }

    /// Gives the events waiting for a sign-in to `owner`. Under the tracker's lock, so an
    /// event tracked as they sign in is either tracked as theirs or adopted, never left
    /// waiting for whoever signs in next. While a logout waits, one leaving (a sign-in under
    /// way as it began) takes only those it holds, and any other only the rest. Returns
    /// whether `user` is leaving, or signed out already.
    func adoptWaitingEvents(as user: SignedInUser) -> Bool {
        withQueueLock {
            guard identity.user === user else { return true }
            // Read under this lock, as a logout begins under it too.
            let leaving = identity.capturingUser !== user
            if leaving {
                // The first logout after their identify() signs them out.
                let theirs = held[user.logoutsBefore + 1] ?? [:]
                adoption = (user, queue.adopt(user.subject, isLeaving: true) { theirs[$0] != nil })
                return true
            }
            adoption = (user, queue.adopt(user.subject) { !isHeld($0) })
            // Signed in again during a logout of theirs.
            queue.unmarkDropped(ownedBy: user.subject)
            return false
        }
    }

    /// Ends `owner`'s visit, as they sign out: the next activity begins a new one.
    func endSession(ownedBy owner: String) {
        lock.lock()
        defer { lock.unlock() }
        sessions.end(ifOwnedBy: owner)
    }

    /// Forgets queued events and the visit, as when consent is withdrawn; if `condition`
    /// holds, checked under the same lock as tracking, so an event tracked right after
    /// consent is granted is never forgotten with the rest. Never refused, even from
    /// inside `beforeSend`.
    @discardableResult
    func forget(if condition: () -> Bool = { true }) -> Bool {
        withQueueLock {
            guard condition() else { return false }
            queue.clearAll()
            sessions.end()
            return true
        }
    }

    /// Kirora never accepted `user`'s sign-in: the events it adopted wait for the next one
    /// again, unless they're signing out: then they stay theirs, and are forgotten with them.
    /// Under the lock a logout begins under, so none falls between the two.
    func giveBackEvents(adoptedBy user: SignedInUser) {
        guard !user.confirmed else { return }
        withQueueLock {
            guard let adopted = adoption, adopted.user === user else { return }
            adoption = nil
            guard !identity.isLeaving(user) else { return }
            queue.release(adopted.keys, owner: user.subject)
        }
    }

    /// Holds the events waiting for a sign-in as a logout begins, those being built
    /// included: only a sign-in already under way may adopt them now. One an earlier logout
    /// still holds stays with that one. The logout begins under the same lock as adoption, so
    /// no sign-in lands between the two, and ends the visit of the user signing out.
    func beginLogout() -> Identity.Logout {
        withQueueLock {
            let (keys, onSignedInVisits) = queue.waitingKeys()
            let logout = identity.beginLogout()
            held[logout.number] = Dictionary(uniqueKeysWithValues: keys.filter { !isHeld($0) }.map { ($0, onSignedInVisits.contains($0)) })
            logoutIds.insert(logout.id)
            // What it drops is saved now, with the events: if the app closes meanwhile, the
            // next launch drops them. Those an earlier logout holds included: what that one
            // keeps passes to this one.
            let leaving = logout.user?.subject
            let dropped = logout.dropsAllWaitingEvents ? keys : onSignedInVisits
            queue.markDropped(byLogout: logout.id) { owner, key in
                owner == nil ? dropped.contains(key) : owner == leaving
            }
            if logout.isSignInUnderWay {
                // The visit is, or was about to be, that sign-in's user's.
                sessions.end()
            } else if let user = logout.user {
                sessions.end(ifOwnedBy: user.subject)
            }
            return logout
        }
    }

    /// A logout still waiting holds the event. Only under `lock`.
    private func isHeld(_ key: String) -> Bool { held.values.contains { $0[key] != nil } }

    /// As the logout's wait ends, forgets the held events still waiting: a sign-in under way
    /// as it began has adopted them, if it signed in. What was tracked since waits for the
    /// next user, as do those not forgotten.
    ///
    /// With a user to sign out, all of them: they were waiting as theirs. With nobody
    /// (`dropsAllWaitingEvents` is false), only those that continued a signed-in user's visit,
    /// made by an app that restored its own session without identify(); a visitor who never
    /// signed in keeps theirs, so a logout() on a screen before sign-up can't lose them.
    /// Without visits, that can't be told, so none. Those kept pass to the next logout, if it
    /// has begun.
    func releaseHeldEvents(of logout: Identity.Logout) {
        withQueueLock {
            guard let events = held.removeValue(forKey: logout.number) else { return }
            let forgotten = events.filter { logout.dropsAllWaitingEvents || $0.value }
            queue.clearWaiting(Set(forgotten.keys))
            held[logout.number + 1]?.merge(events.filter { forgotten[$0.key] == nil }) { mine, _ in mine }
        }
    }

    /// `logout` is over: what's left of its user's events is theirs to send (they signed in
    /// again meanwhile, or another sign-in was the one signed out).
    func endLogout(_ logout: Identity.Logout) {
        withQueueLock {
            logoutIds.remove(logout.id)
            queue.unmarkDropped(byLogout: logout.id)
        }
    }

    /// The client is destroyed: what its logouts under way were to drop goes now, those still
    /// in `beforeSend` included. Any other event waits for a later client.
    func destroy() {
        lock.lock()
        defer { lock.unlock() }
        queue.clearDropped(byLogouts: logoutIds)
        logoutIds = []
    }

    /// Forgets `owner`'s queued events, as `logout` signs them out, including one being built
    /// for them right now. False, and nothing forgotten, if the client was destroyed since:
    /// what was to go went then, and what's there now may be a later client's.
    func forgetEvents(ownedBy owner: String, as logout: Identity.Logout) -> Bool {
        withQueueLock {
            guard logoutIds.contains(logout.id) else { return false }
            queue.clearAll(ownedBy: owner)
            return true
        }
    }

    /// Runs `body` under the lock, having read the event file first: `track()` waits on the
    /// lock, so that wait is never a disk read.
    private func withQueueLock<T>(_ body: () -> T) -> T {
        queue.preload()
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Runs `body` under the lock, then passes what it built through `beforeSend` and queues
    /// it.
    private func exclusively(_ body: () -> Void, beforeHook: () -> Void = {}) {
        // An app's beforeSend that tracks would otherwise call itself without end.
        guard !isCalledFromBeforeSend() else { return }
        lock.lock()
        body()
        let built = drafts
        drafts = []
        lock.unlock()
        beforeHook()
        guard !built.isEmpty else { return }
        let filteredEvents = built.map { draft in
            (draft, redacted(draft.name, draft.properties, draft.context).map { properties, context in
                QueuedEvent(
                    idempotencyKey: draft.idempotencyKey, name: draft.name, properties: properties,
                    occurredAt: draft.occurredAt, context: context
                )
            })
        }
        lock.lock()
        defer { lock.unlock() }
        // The hook may have withdrawn consent.
        let isAllowed = consent.allowed
        // Without those a clear took while the hook ran (consent withdrawn, their user signed
        // out).
        for (draft, event) in filteredEvents {
            if let waiting = queue.finishFiltering(draft.idempotencyKey, as: isAllowed ? event : nil) {
                noteQueued(draft.name, waiting: waiting)
            }
        }
    }

    /// True, and logged, on a thread running the app's `beforeSend`: nothing is tracked there.
    func isCalledFromBeforeSend() -> Bool {
        // Only a hook sets the flag: without one, no thread lookup.
        guard beforeSend != nil, Thread.current.threadDictionary[beforeSendThreadKey] != nil else { return false }
        log.error("Not tracked: called from beforeSend")
        return true
    }

    /// The visit an event joins, if visits are on, starting one if needed. `borrowedFrom`:
    /// for one tracked before sign-in, the user whose visit it continues (after a relaunch,
    /// say), so that if someone else adopts it, it leaves their visit.
    private typealias Visit = (id: String?, borrowedFrom: String?)

    private func touchSession(_ owner: String?) -> Visit {
        guard trackSessions else { return (nil, nil) }
        let (sessionId, started, visitOwner, isClaimed) = sessions.touch(owner: owner)
        if isClaimed, let owner {
            // Begun while an identify() that failed was waiting: its events may be another's.
            queue.setSessionOwner(owner, ofWaitingIn: sessionId)
        }
        // Mobile SDKs track `Session Started` without properties.
        if started { capture(sessionStartedEvent, [:], (sessionId, nil), owner) }
        return (sessionId, owner == nil ? visitOwner : nil)
    }

    /// Makes the event and queues it as `owner`'s, or, with a `beforeSend`, leaves it for
    /// the hook outside the lock. Its time is taken first, so a slow hook doesn't move it.
    /// Under `lock`.
    private func capture(_ name: String, _ properties: [String: JSONValue], _ visit: Visit, _ owner: String?) {
        let occurredAt = isoTimestamp(now())
        // device.id will let Kirora link activity from before sign-in to the user later.
        let context = deviceInfo.eventContext(deviceId: deviceId.value(), sessionId: visit.id)
        let key = newId()
        guard beforeSend == nil else {
            queue.beginFiltering(key, owner: owner, sessionId: visit.id, sessionOwner: visit.borrowedFrom)
            drafts.append(Draft(name: name, properties: properties, context: context, occurredAt: occurredAt, idempotencyKey: key))
            return
        }
        let event = QueuedEvent(idempotencyKey: key, name: name, properties: properties, occurredAt: occurredAt, context: context)
        noteQueued(name, waiting: queue.add(event, owner: owner, sessionOwner: visit.borrowedFrom))
    }

    /// `waiting`: how many its owner may send now.
    private func noteQueued(_ name: String, waiting: Int) {
        log.debug("Queued \(name)")
        onQueued(waiting)
    }

    /// The event as `beforeSend` leaves it, or nil if it drops it. Only a failure's kind is
    /// logged, never the event: it may be what the hook was there to hide.
    private func redacted(
        _ name: String, _ properties: [String: JSONValue], _ context: [String: JSONValue]
    ) -> ([String: JSONValue], [String: JSONValue])? {
        guard let beforeSend else { return (properties, context) }
        let event = BeforeSendEvent(
            name: name,
            properties: properties.mapValues(\.foundationValue),
            context: context.mapValues(\.foundationValue)
        )
        let answer: BeforeSendEvent?
        let thread = Thread.current.threadDictionary
        thread[beforeSendThreadKey] = true
        defer { thread.removeObject(forKey: beforeSendThreadKey) }
        do {
            answer = try beforeSend(event)
        } catch {
            log.error("\(name) not tracked: beforeSend threw")
            return nil
        }
        guard let answer else {
            log.debug("\(name) dropped by beforeSend")
            return nil
        }
        do {
            return (try JSONValue.fromObject(answer.properties), try JSONValue.fromObject(answer.context))
        } catch {
            log.error("\(name) not tracked: beforeSend answered \(error)")
            return nil
        }
    }
}

/// Marks a thread running the app's `beforeSend`.
private let beforeSendThreadKey = "io.kirora.sdk.inBeforeSend"
