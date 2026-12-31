import Foundation

/// In-app messages for the signed-in user: the stream from Kirora (`POST
/// /in-app/connect`) while the app is in the foreground, the messages it holds, and
/// asking Kirora before each is drawn (format 14). Kirora decides who gets what and
/// when; the SDK draws, and asks first.
actor InApp {
    struct Dependencies: Sendable {
        let api: ClientAPI
        let presenter: InAppPresenter
        /// The held messages, their `stateVersion`, the inbox and the closed messages.
        let file: PersistentFile
        let reports: InAppReports
        let log: Log
        let timing: InAppTiming
        /// What the app allows a message to use: custom HTML, a push prompt.
        var allowed = InAppAllowed()
        var scene = InAppScene.shared
        /// `inApp: { startPaused: true }`: nothing shows until resumed (format 14.9).
        var startPaused = false
        /// Tells the app's in-app listeners, never Kirora.
        var signal: @Sendable (KiroraInAppEvent) -> Void = { _ in }
        /// Tells the app's inbox listeners, with the inbox settings.
        /// The entries, the unread count, whether older ones exist, and the look.
        var inboxChanged: @Sendable ([InboxEntry], Int, Bool, JSONValue?) -> Void = { _, _, _, _ in }
        var inboxStatus: @Sendable (InboxStatus) -> Void = { _ in }
        var actions: InAppActions = ClientInAppActions(.init(
            linkSchemes: [], track: { _, _ in }, requestPush: { false }, recordMarketingConsent: { _ in }, signedIn: { nil },
            log: Log(level: .none)
        ))
        /// The app's light or dark choice now.
        var colorScheme: @Sendable () -> KiroraColorScheme = { .system }
        /// Whether this device has not been asked for push permission yet, for a push
        /// primer (format 4.6).
        var pushUnasked: @Sendable () async -> Bool = { false }
        /// Which visit this is since launch (format 15.2): it moves on when a Kirora
        /// session times out or gives way to another user's, never with tracking consent.
        var visit: @Sendable () -> Int = { 0 }
        /// Kirora's session now, if there's one: a visit is saved with it.
        var session: @Sendable () -> String? = { nil }
        /// The app's version, as a push registration sends it.
        var appVersion: @Sendable () -> String? = { nil }
    }

    /// A message waiting to be shown.
    private struct Held {
        var delivery: HeldDelivery
        /// Order received, for messages of equal priority (format 14.3); one asked for goes
        /// before those already here.
        var order: Int
        /// Not confirmed again before this (this device's clock).
        var notBefore = Date.distantPast
        /// After a failed Confirm or draw, the wait before the next (format 14.4).
        var backoff: InAppBackoff
        /// How far it is towards showing, carried over to a new revision.
        var progress = Progress()
        /// Since when a resumed tour step's screen has been open without its element.
        var missingSince: Double?

        var message: InAppMessage { delivery.message }

        /// Which comes first for a free place, the least: those asked for, the latest first,
        /// then by priority.
        var turn: (Int, Int, Int) {
            progress.onDemand ? (0, 0, order) : (1, message.priority, order)
        }
    }

    private struct Progress {
        /// Its timing for the visit (format 4.5), saved with it and started again at the next.
        var clock = Clock()
        /// Its placement or element has been on screen (format 15.3).
        var anchorSeen = false
        /// Asked for by `showMessage` or another message's button: it shows on any screen,
        /// without waiting for a delay or trigger.
        var onDemand = false
        /// It has been on screen, in this visit or an earlier one: if it expires while
        /// waiting to show again, that's no failure.
        var wasShown = false
    }

    /// How far a message's timing has come in the visit, as the web SDK's `Timing` keeps it.
    private struct Clock: Codable {
        /// Its trigger's event came: ready, after its delay, for the rest of the visit.
        var triggered = false
        /// Seconds its delay has counted, and since when it's been counting (uptime; not
        /// saved).
        var counted: Double = 0
        var countingSince: Double?
        /// It was shown: back on a screen it fits, it shows again without waiting (format
        /// 14.3).
        var shown = false

        private enum CodingKeys: String, CodingKey { case triggered, counted, shown }

        /// How long it has counted by `now` (uptime).
        func elapsed(_ now: Double) -> Double {
            counted + (countingSince.map { now - $0 } ?? 0)
        }

        /// Counts from `now`, unless it already is.
        mutating func start(_ now: Double) {
            if countingSince == nil { countingSince = now }
        }

        /// Stops counting, keeping the time so far.
        mutating func pause(_ now: Double) {
            counted = elapsed(now)
            countingSince = nil
        }

        mutating func reset() {
            counted = 0
            countingSince = nil
        }

        /// As saved: the time counted so far.
        func saved(now: Double) -> Clock {
            var clock = self
            clock.pause(now)
            return clock
        }
    }

    /// What's kept on the device between launches.
    private struct Saved: Codable {
        /// Closed messages, by id, with their expiry (seconds since 1970, Kirora's clock):
        /// a resent copy is never shown again (format 14.2). Whoever is signed in.
        var closed: [String: Double] = [:]
        /// Whose the rest is.
        var subject: String?
        /// Kept only together with the deliveries it describes.
        var stateVersion: Int?
        var deliveries: [JSONValue]?
        var inbox: InboxState.Snapshot?
        /// The held messages asked for on demand, which wait for no screen or delay.
        var onDemand: [String]?
        /// The held messages that have been on screen.
        var shown: [String]?
        /// Messages the user snoozed, by id, and until when (seconds since 1970, this
        /// device's clock).
        var snoozed: [String: Double]?
        /// The banner and inline messages displayed in the visit of session `sessionId`.
        var visit: SavedVisit?
    }

    private struct SavedVisit: Codable {
        var sessionId: String
        var displayed: [String]
        /// Each held message's clock, by id.
        var clocks: [String: Clock]?
        /// Where each held message with steps was left.
        var resumes: [String: InAppResume]?
    }

    private struct Visit {
        /// Which visit since launch (``Sessions/visitNumber``).
        var number = 0
        /// Its Kirora session, once it has one.
        var sessionId: String?
        var displayed = Set<String>()
    }

    nonisolated let deps: Dependencies
    private var user: SignedInUser?
    /// Whose reports may be made now: read from the presenter's thread.
    private nonisolated let reportingSubject = Locked<String?>(nil)
    /// The stream stopped for this sign-in: a token failed, or Kirora refused this SDK.
    private var stopped = false
    /// Kirora answered `IN_APP_DISABLED`: not asked again in this run of the app.
    private var disabled = false
    private var destroyed = false
    private var foreground = false
    private var paused: Bool
    private var inboxOpen = false
    /// Paused by the app, or under the inbox: nothing new goes on screen.
    private var holding: Bool { paused || inboxOpen }
    private var held: [String: Held] = [:]
    private var received = 0
    private var stateVersion: Int?
    private var closed: [String: Date] = [:]
    private var closedLoaded = false
    /// Messages the user snoozed, by id, and until when (this device's clock). Saved: without
    /// tracking consent, Kirora never hears of a snooze.
    private var snoozed: [String: Date] = [:]
    /// Sendings Kirora recalled since this user signed in: none of their messages shows
    /// again, even one it was sending meanwhile.
    private var recalled = Set<String>()
    private(set) var inbox = InboxState()
    /// Marks the inbox offline once the stream has been down for `timing.offline`.
    private var offlineTimer: Task<Void, Never>? {
        didSet { oldValue?.cancel() }
    }
    /// Loading until a list arrives or was saved; failed when connecting failed first.
    private var inboxStatus = InboxStatus.off {
        didSet { if inboxStatus != oldValue { deps.inboxStatus(inboxStatus) } }
    }
    /// Sends the inbox changes made here to Kirora, one at a time.
    private var inboxSending = InTurn()
    /// Inbox messages whose first read was reported (format 15.2).
    private var inboxReported = Set<String>()
    private var streamId: String?
    /// The older inbox page being fetched, which a second call waits for.
    private var pageFetch: Task<Bool, Error>?
    /// Opens when the stream connects, or the user it was for goes: on-demand asks wait.
    private var streamConnected: Gate?
    /// Kirora's clock less this device's, from its latest answer (format 3.2).
    private var serverClockOffset: Double?
    /// The message being confirmed or on screen in each place: one at a time in each.
    private var showing: [String: String] = [:]
    /// The visit now, and the banner and inline messages reported displayed in it (format
    /// 15.2): displayed once a visit. Saved with its session, so a relaunch within the
    /// session shows none of them again.
    private var visit = Visit()
    /// Where a message was left in this visit (corrections 17 and 22): it goes on from there
    /// in the same visit, and from its first step in the next.
    private var resumes: [String: InAppResume] = [:]
    /// Tells each message being drawn or on screen that it's to go.
    private var removals: [String: Locked<InAppPresentation?>] = [:]
    private var stream: Task<Void, Never>?
    /// Changes whenever the stream should stop, so an event from an old one is ignored.
    private var streamGeneration = 0
    /// Changes when the user's messages are forgotten, so a late Confirm changes nothing.
    private var sessionGeneration = 0
    /// When the stream open now connected (uptime).
    private var connectedAt: Double?
    /// The wait before reconnecting: cancelled to connect at once.
    private var reconnectWait: Task<Void, Never>?
    /// The wait before reconnecting is one Kirora asked for, which coming back online
    /// doesn't cut short.
    private var waitSetByServer = false
    private var wake: Task<Void, Never>?
    private var inboxWake: Task<Void, Never>?

    init(_ deps: Dependencies) {
        self.deps = deps
        paused = deps.startPaused
        deps.file.onRecovered { [weak self, file = deps.file] data in
            let saved = data.flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
            file.markReadable()
            guard let saved else { return }
            Task { [weak self] in await self?.recovered(saved) }
        }
    }

    /// The file, which couldn't be read at first (before the first unlock), can be: what the
    /// user closed stays closed. The messages themselves come again from Kirora, since no
    /// `stateVersion` was read.
    private func recovered(_ saved: Saved) {
        closed.merge(saved.closed.mapValues { Date(timeIntervalSince1970: $0) }) { now, _ in now }
        if let user, saved.subject == user.subject { restoreSnoozes(saved) }
        for messageId in saved.closed.keys where !showing.values.contains(messageId) { held[messageId] = nil }
        save()
    }

    func handle(_ command: InAppController.Command) async {
        guard !destroyed else { return }
        switch command {
        case .start(let user): await start(user)
        case .signOut(let subject): await signOut(subject)
        case .leaving(let subject):
            if let user, user.subject != subject { await signOut(user.subject) }
        case .foreground:
            foreground = true
            resumeCounting()
            connectIfWanted()
            evaluate()
            deps.reports.send(now: true)
        case .background:
            foreground = false
            pauseCounting()
            saveClocks()
            stopStream()
        case .flush:
            break
        case .online:
            if !waitSetByServer { reconnectWait?.cancel() }
            evaluate()
            deps.reports.send(now: true)
        case .trackingWithdrawn:
            // Its reports are forgotten already, before setTrackingConsent(_:) returned. The
            // visit carries on, but nothing of its session stays on the device.
            visit.sessionId = nil
            if user == nil { forgetSavedVisit() } else { saveForgetting() }
        case .sceneChanged:
            if streamId != nil, user != nil { sendDetailsIfNew() }
            evaluate()
        case .event(let name, let properties):
            eventTracked(name, properties)
        case .pause:
            paused = true
        case .resume:
            paused = false
            evaluate()
        case .inboxOpen(let open):
            inboxOpen = open
            if !open { evaluate() }
        case .destroy:
            // The stream closes and the message on screen goes; the rest stays for the next
            // client.
            destroyed = true
            deps.reports.stop()
            await forget()
        }
    }

    /// The SDK details object (format 13.1). The platform and version are the
    /// `Kirora-SDK` header's, which Kirora goes by: a wrapper's, when one set it.
    var sdkDetails: SDKDetails {
        let sdk = sdkIdentity.current
        return SDKDetails(
            platform: sdk.platform, sdkVersion: sdk.releaseVersion,
            format: inAppFormat, placements: deps.scene.placementsSeen,
            app: deps.appVersion().flatMap(SDKDetails.App.init)
        )
    }

    // For tests only.
    var heldMessageIds: [String] { heldInOrder.map(\.delivery.messageId) }
    var currentStateVersion: Int? { stateVersion }
    var isStreamOpen: Bool { streamId != nil }

    /// Somebody is signed in, and in-app messages aren't off for the workspace.
    var hasInbox: Bool { user != nil && !disabled && !destroyed }

    /// The held messages: those asked for first, the latest before the rest, then in the
    /// order received.
    private var heldInOrder: [Held] { held.values.sorted { $0.order < $1.order } }

    // MARK: - Signing in and out

    private func start(_ user: SignedInUser) async {
        if let current = self.user {
            if current.subject == user.subject {
                self.user = user
                // A stream stopped by a refused token, or waiting to try again after one that
                // couldn't be fetched, connects now with the new sign-in.
                reconnectNow()
                deps.reports.send()
                return
            }
            await signOut(current.subject)
        }
        self.user = user
        reportingSubject.withLock { $0 = user.subject }
        stopped = false
        inboxStatus = disabled ? .off : .loading
        if !disabled { restore(user.subject) }
        connectIfWanted()
        evaluate()
        deps.reports.send()
    }

    /// The user signs out: the stream closes, the message on screen goes, and their held
    /// messages, `stateVersion`, inbox and unsent reports are forgotten (format 17.5).
    private func signOut(_ subject: String?) async {
        if let subject {
            if user?.subject == subject {
                user = nil
                reportingSubject.withLock { $0 = nil }
                stopped = false
                await forget()
            }
            deps.reports.forget(owner: subject)
        } else if user == nil {
            // With nobody signed in, every report waiting is a past user's.
            deps.reports.forgetAll()
        }
        guard user == nil else { return }
        // Saved with nobody signed in, the file keeps only what's closed on the device: not
        // what it held of a user whose sign-in was still under way.
        saveForgetting()
    }

    /// Turned off for the workspace: nothing of in-app's is kept meanwhile, but the answers
    /// still to be sent, as on the web.
    private func turnedOff() async {
        disabled = true
        await forget()
        deps.reports.forgetTracking()
        saveForgetting()
    }

    /// Closes the stream and takes the messages on screen down, forgetting what's held in
    /// memory (the file keeps it until `save()`). Returns once they're off screen.
    private func forget() async {
        stopStream()
        sessionGeneration += 1
        openStreamGate()
        pageFetch = nil
        let onScreen = Array(showing.values)
        showing = [:]
        wake?.cancel()
        wake = nil
        inboxWake?.cancel()
        inboxWake = nil
        held = [:]
        snoozed = [:]
        recalled = []
        stateVersion = nil
        inbox = InboxState()
        // What's still being sent never holds up the next user's changes.
        inboxSending = InTurn()
        inboxStatus = .off
        inboxReported = []
        visit = Visit(number: deps.visit())
        resumes = [:]
        tellInbox()
        noteWantedElements()
        for messageId in onScreen { await takeDown(messageId, .putBack) }
        // Their inbox closes with them, as on the web, so nothing in it acts for the next user.
        await deps.presenter.closeInbox()
    }

    // MARK: - The stream

    private func connectIfWanted() {
        guard stream == nil, let user, foreground, !stopped, !disabled, !destroyed else { return }
        streamGeneration += 1
        let generation = streamGeneration
        stream = Task { await self.runStream(user.subject, generation) }
    }

    /// The panel's "Try again": connects now, unless Kirora asked the SDK to wait.
    func retryInbox() {
        guard inboxStatus == .failed else { return }
        inboxStatus = .loading
        reconnectNow()
    }

    /// `fetchNextInboxPage()`: the next older entries, from `GET /inbox`, join those held.
    /// A call while one is under way waits for it.
    /// Answers whether the inbox got further: not while the whole list is arriving, say.
    @discardableResult
    func fetchNextInboxPage() async throws -> Bool {
        if let pageFetch { return try await pageFetch.value }
        guard let user, let cursor = inbox.beginPage() else { return false }
        let session = sessionGeneration
        let fetch = Task { try await self.fetchPage(cursor, as: user, session: session) }
        pageFetch = fetch
        defer { if session == sessionGeneration { pageFetch = nil } }
        return try await fetch.value
    }

    private func fetchPage(_ cursor: String, as user: SignedInUser, session: Int) async throws -> Bool {
        let answer: JSONValue?
        do {
            answer = try await deps.api.request(
                "GET", "/inbox", query: [URLQueryItem(name: "limit", value: "\(inboxPageSize)"), URLQueryItem(name: "cursor", value: cursor)],
                as: user, whole: true
            )
        } catch {
            if session == sessionGeneration { inbox.endPage() }
            throw error
        }
        // Signed out meanwhile: the inbox was forgotten with them.
        guard session == sessionGeneration else { return false }
        guard case .array(let page)? = answer?["data"] else {
            inbox.endPage()
            return false
        }
        let leftOut = inbox.addPage(page, next: answer?["meta"]?["pagination"]?["nextCursor"]?.stringValue, cursor: cursor, now: serverNow)
        leftOut.forEach(note)
        inboxSaved()
        return inbox.nextCursor != cursor
    }

    /// The inbox pulled down: a live list is already current; one offline or that failed
    /// to load connects again now.
    func refreshInbox() {
        switch inboxStatus {
        case .failed: retryInbox()
        case .offline: reconnectNow()
        case .off, .loading, .ready: break
        }
    }

    /// Connects now, not after the wait, unless Kirora asked for that wait.
    private func reconnectNow() {
        if stream == nil {
            stopped = false
            connectIfWanted()
        } else if !waitSetByServer {
            reconnectWait?.cancel()
        }
    }

    private func stopStream() {
        streamGeneration += 1
        stream?.cancel()
        stream = nil
        reconnectWait?.cancel()
        reconnectWait = nil
        waitSetByServer = false
        streamId = nil
        inbox.cutOff(now: serverNow)
        offlineTimer = nil
        // One stopped for good is still out of date when the app comes back.
        if inboxStatus == .offline, !stopped { inboxStatus = .ready }
    }

    /// The stream dropped: if it's still down after `timing.offline`, the inbox says so.
    private func streamDown(_ generation: Int) {
        guard offlineTimer == nil, inboxStatus == .ready else { return }
        let wait = deps.timing.offline
        offlineTimer = Task { [weak self] in
            await sleep(seconds: wait)
            guard !Task.isCancelled else { return }
            await self?.wentOffline(generation)
        }
    }

    private func wentOffline(_ generation: Int) {
        offlineTimer = nil
        guard isCurrent(generation), streamId == nil, inboxStatus == .ready else { return }
        inboxStatus = .offline
    }

    private func isCurrent(_ generation: Int) -> Bool {
        generation == streamGeneration && !destroyed
    }

    /// Connects, reads, and connects again after a drop, until the stream should stop.
    private func runStream(_ subject: String, _ generation: Int) async {
        var backoff = InAppBackoff(first: deps.timing.reconnect, most: deps.timing.maxRetry)
        while isCurrent(generation), let user, user.subject == subject {
            connectedAt = nil
            // A sync the last stream left before `ready` is dropped: this one starts afresh.
            inbox.cutOff(now: serverNow)
            let requestedWait = Locked<Double?>(nil)
            do {
                let details = sdkDetails
                // What this Connect carries: any found while it waits go once it's connected.
                sentPlacements = details.placements
                let body = try await deps.api.openStream(
                    "/in-app/connect",
                    body: ConnectBody(sdk: details, stateVersion: stateVersion),
                    as: user, idleTimeout: deps.timing.quiet + 15
                )
                guard isCurrent(generation) else { return }
                try await read(body, generation: generation, requestedWait: requestedWait)
            } catch {
                guard isCurrent(generation) else { return }
                let next = afterStreamError(error, as: user)
                if next == .turnedOff {
                    stopped = true
                    // This task is the stream: not cancelled while it cleans up.
                    stream = nil
                    await turnedOff()
                    return
                }
                guard next == .retry else {
                    stopped = true
                    // Nothing brings the list up to date now but a pull or a new sign-in.
                    offlineTimer = nil
                    if inboxStatus == .loading { inboxStatus = .failed }
                    if inboxStatus == .ready { inboxStatus = .offline }
                    streamId = nil
                    stream = nil
                    return
                }
                let retryAfter = error.retryAfterSeconds
                if retryAfter > 0 { requestedWait.withLock { $0 = retryAfter } }
            }
            guard isCurrent(generation) else { return }
            streamId = nil
            // It failed, closed or went quiet before `ready`: "Try again" shows meanwhile.
            if inboxStatus == .loading { inboxStatus = .failed }
            streamDown(generation)
            // Only a stream that lasted starts the waits over: one that drops as soon as it
            // connects, again and again, is tried less and less often.
            if let connectedAt, uptime() - connectedAt >= deps.timing.stable { backoff.succeeded() }
            let wait: Double
            if let delay = requestedWait.current {
                wait = delay
                waitSetByServer = true
            } else {
                wait = backoff.failed()
            }
            let waiting = Task { await sleep(seconds: wait) }
            reconnectWait = waiting
            await withTaskCancellationHandler { await waiting.value } onCancel: { waiting.cancel() }
            // Stopped meanwhile: the wait now is another stream's.
            guard isCurrent(generation) else { return }
            reconnectWait = nil
            waitSetByServer = false
        }
    }

    /// Reads the stream until it ends, goes quiet for `timing.quiet`, or is cancelled.
    private nonisolated func read(
        _ body: AsyncThrowingStream<Data, Error>, generation: Int, requestedWait: Locked<Double?>
    ) async throws {
        let heard = Locked(uptime())
        let reading = Task {
            var parser = EventStreamParser()
            for try await chunk in body {
                heard.withLock { $0 = uptime() }
                for event in try parser.feed(chunk) {
                    if let delay = await self.onStreamEvent(event, generation: generation) {
                        requestedWait.withLock { $0 = delay }
                    }
                }
            }
        }
        let quiet = deps.timing.quiet
        let watchdog = Task {
            while !Task.isCancelled {
                let left = quiet - (uptime() - heard.current)
                if left <= 0 {
                    reading.cancel()
                    return
                }
                await sleep(seconds: left)
            }
        }
        defer { watchdog.cancel() }
        try await withTaskCancellationHandler {
            try await reading.value
        } onCancel: {
            reading.cancel()
        }
    }

    private enum AfterStreamError { case retry, stop, turnedOff }

    /// Whether to connect again after `error`, as `user`. A failed token has been told to
    /// the app: one its server couldn't give this time is asked for again later.
    private func afterStreamError(_ error: Error, as user: SignedInUser) -> AfterStreamError {
        guard let refusal = error as? KiroraApiError else {
            deps.log.debug("In-app stream closed; reconnecting", error)
            return .retry
        }
        // Signed in again meanwhile: the new token hasn't been tried.
        if refusal.status == 401 { return user === self.user ? .stop : .retry }
        if refusal.code == "IN_APP_DISABLED" {
            deps.log.debug("In-app messages are turned off for this workspace")
            return .turnedOff
        }
        // Without Kirora's code, it's from something in between, such as a Wi-Fi sign-in page.
        if refusal.status == 400, refusal.code != nil {
            // Refused for this SDK's version or the request's form: asking again won't help.
            deps.log.error("Kirora refused this SDK's in-app connection", refusal)
            return .stop
        }
        deps.log.debug("In-app stream refused; reconnecting", refusal)
        return .retry
    }

    /// One event from the stream. Answers the wait Kirora asked for before the next
    /// connect, if it asked.
    private func onStreamEvent(_ event: StreamEvent, generation: Int) -> Double? {
        guard isCurrent(generation) else { return nil }
        let data = (try? JSONValue.parse(Data(event.data.utf8))) ?? .null
        switch event.name {
        case "connected":
            guard let id = data["streamId"]?.stringValue else { return nil }
            streamId = id
            openStreamGate()
            connectedAt = uptime()
            syncClock(data["serverTime"])
            sendDetailsIfNew()
            inbox.connected(data, now: serverNow)
            if let look = data["inbox"], look != .null, InboxLook(look) == nil {
                deps.log.debug("The workspace's inbox settings or theme aren't valid, so the inbox uses its default look")
            }
            inboxSaved()
            evaluate()
        case "ready":
            // Kept only now, so a stream cut off part-way never leaves a version for
            // messages it didn't send.
            inbox.ready(now: serverNow)
            if let version = data["stateVersion"]?.intValue { stateVersion = version }
            // The messages first, so a list just loaded never looks empty.
            tellInbox()
            offlineTimer = nil
            inboxStatus = .ready
            save()
        case "delivery":
            receive(data)
        case "recall":
            if let dispatchId = data["dispatchId"]?.stringValue { recall(dispatchId) }
        case "inbox":
            if let leftOut = inbox.receive(data, now: serverNow) {
                note(leftOut)
            } else if !inbox.receivingAll {
                // While a full list arrives, the app hears it once, at `ready`.
                inboxSaved()
            }
        case "inboxState":
            inbox.state(data, now: serverNow)
            inboxSaved()
        case "reconnect":
            if let delayMs = data["delayMs"]?.doubleValue, delayMs >= 0 { return delayMs / 1000 }
        default:
            break
        }
        return nil
    }

    private func note(_ leftOut: InboxEntry.LeftOut) {
        deps.log.debug("Inbox message \(leftOut.messageId ?? "with no valid id") was left out: \(leftOut.reason) isn't valid")
    }

    private func syncClock(_ value: JSONValue?) {
        guard let serverTime = value?.stringValue.flatMap(parseServerTime) else { return }
        serverClockOffset = serverTime.timeIntervalSince(Date())
    }

    /// Kirora's time now, or nil until its clock is known.
    private var serverNow: Date? { serverClockOffset.map { Date().addingTimeInterval($0) } }

    // MARK: - Messages

    /// A delivery from the stream, or one Kirora answered with (format 14.2). Answers it if
    /// it's held now.
    private func receive(_ raw: JSONValue) {
        switch HeldDelivery.read(raw, allowed: deps.allowed) {
        case .unreadable:
            deps.log.debug("An in-app message couldn't be read")
        case .invalid(let messageId, let revision, let dispatchId):
            report(NewInAppReport(messageId: messageId, revision: revision, type: .failed, reason: "invalid"), dispatchId: dispatchId)
        case .unsupported(let messageId, let revision, let dispatchId, let feature):
            report(NewInAppReport(messageId: messageId, revision: revision, type: .unsupported, feature: feature), dispatchId: dispatchId)
        case .held(let delivery):
            if hold(delivery) {
                save()
                evaluate()
            }
        }
    }

    /// Holds `delivery` as the latest of its message. Answers whether it's held now. One the
    /// contact closed isn't, unless `reopening`: asked for again on demand, it's open again,
    /// as on the web, and closing it again remembers that.
    @discardableResult
    private func hold(_ delivery: HeldDelivery, reopening: Bool = false) -> Bool {
        guard !recalled.contains(delivery.dispatchId) else { return false }
        loadClosed()
        let current = held[delivery.messageId]
        if let current, current.delivery.revision >= delivery.revision { return false }
        if closed[delivery.messageId] != nil {
            guard reopening else { return false }
            closed.removeValue(forKey: delivery.messageId)
        }
        let order = current?.order ?? received
        received += 1
        // A newer revision keeps how far it got towards showing.
        held[delivery.messageId] = Held(
            delivery: delivery, order: order, backoff: InAppBackoff(first: deps.timing.retry, most: deps.timing.maxRetry),
            progress: current?.progress ?? Progress()
        )
        dropStaleResume(delivery.messageId)
        noteWantedElements()
        return true
    }

    /// A newer revision may have lost the steps where the contact left it, and never carries
    /// on a paused display: it starts again from its first.
    private func dropStaleResume(_ messageId: String) {
        guard let resume = resumes[messageId], let message = held[messageId]?.message else { return }
        if !resume.fits(message) { resumes.removeValue(forKey: messageId) }
    }

    /// Kirora recalled a sending: its message closes, on screen or waiting (format 14.5). Its
    /// inbox entry may stay: `inboxState` says when that goes too.
    private func recall(_ dispatchId: String) {
        recalled.insert(dispatchId)
        for entry in held.values where entry.delivery.dispatchId == dispatchId {
            let messageId = entry.delivery.messageId
            close(entry.delivery, saving: false)
            if showing.values.contains(messageId) { Task { await self.takeDown(messageId, .closed) } }
        }
        save()
    }

    /// Takes a message off screen, or keeps it off when it's still being drawn.
    private func takeDown(_ messageId: String, _ how: InAppPresentation) async {
        removals[messageId]?.withLock { $0 = how }
        await deps.presenter.remove(messageId, how)
    }

    /// `delivery` closed for good: not shown again before it expires (format 14.2).
    private func close(_ delivery: HeldDelivery, saving: Bool = true) {
        loadClosed()
        held.removeValue(forKey: delivery.messageId)
        resumes.removeValue(forKey: delivery.messageId)
        closed[delivery.messageId] = delivery.expiresAt
        noteWantedElements()
        if saving { save() }
    }

    // MARK: - Readiness (format 4.5)

    /// The app tracked `name`: messages waiting for it are ready, their delay counting from
    /// now. Only events after a message arrived count, so a held one is all there is.
    private func eventTracked(_ name: String, _ properties: [String: JSONValue]) {
        _ = currentVisit()
        var changed = false
        for (messageId, entry) in held {
            guard let trigger = entry.message.trigger, !entry.progress.clock.triggered, trigger.event == name, trigger.matches(properties) else {
                continue
            }
            held[messageId]?.progress.clock.triggered = true
            held[messageId]?.progress.clock.reset()
            if foreground { held[messageId]?.progress.clock.start(uptime()) }
            changed = true
        }
        if changed {
            saveClocks()
            evaluate()
        }
    }

    /// The app went to the background: delays stop counting.
    private func pauseCounting() {
        let now = uptime()
        for messageId in held.keys {
            held[messageId]?.progress.clock.pause(now)
            held[messageId]?.missingSince = nil
        }
    }

    /// Back in the foreground: delays already counting go on; `evaluate` starts the rest.
    private func resumeCounting() {
        let now = uptime()
        for (messageId, entry) in held where entry.progress.clock.counted > 0 || entry.progress.clock.triggered {
            held[messageId]?.progress.clock.start(now)
        }
    }

    /// Whether `messageId` is ready now on `screen` (format 4.5); if not yet, but it will be
    /// by waiting, when (uptime). Starts and resets its clock as the screen changes.
    private func readiness(_ messageId: String, on screen: String?) -> (ready: Bool, at: Double?) {
        // A tour that ended for the visit waits for the next.
        guard let entry = held[messageId], resumes[messageId]?.ended != true else { return (false, nil) }
        let message = entry.message
        let onDemand = entry.progress.onDemand
        let matches = message.fits(step(messageId), on: screen, onDemand: onDemand)
        var clock = entry.progress.clock
        // Asked for, or already shown: no delay or trigger to wait for, as on the web.
        if onDemand || clock.shown { return (matches, nil) }
        defer { held[messageId]?.progress.clock = clock }
        let now = uptime()
        if message.trigger == nil {
            // A screen that doesn't match sets the count back to zero.
            guard matches else {
                clock.reset()
                return (false, nil)
            }
        } else if !clock.triggered {
            return (false, nil)
        }
        // Once triggered, its delay counts on any screen (after a relaunch, from now).
        if foreground { clock.start(now) }
        guard matches else { return (false, nil) }
        guard let delay = message.display.delay, delay > 0 else { return (true, nil) }
        let left = delay - clock.elapsed(now)
        if left <= 0 { return (true, nil) }
        return (false, foreground ? now + left : nil)
    }

    // MARK: - Showing

    /// Asks Kirora about the waiting message that comes first in each free place, if the app
    /// is in the foreground and messages aren't paused (format 14.3), and wakes for the next
    /// that will be.
    private func evaluate() {
        defer { noteWantedElements() }
        wake?.cancel()
        wake = nil
        guard user != nil, !destroyed else { return }
        _ = currentVisit()
        let now = Date()
        var wakeAt = Date.distantFuture
        let onScreen = Set(showing.values)
        for messageId in held.keys where anchorPresent(messageId) {
            held[messageId]?.progress.anchorSeen = true
        }
        // Expired only by Kirora's clock: this device's may be ahead.
        if let serverClockOffset {
            var expired = false
            for (messageId, entry) in held where !onScreen.contains(messageId) {
                let expiry = entry.delivery.expiresAt.addingTimeInterval(-serverClockOffset)
                if expiry <= now {
                    held.removeValue(forKey: messageId)
                    resumes.removeValue(forKey: messageId)
                    expired = true
                    if entry.progress.wasShown { continue }
                    // Never shown: for want of its placement or element, if it never came.
                    let reason = entry.progress.anchorSeen ? "expired" : entry.message.display.mode.missingAnchor ?? "expired"
                    report(NewInAppReport(messageId: messageId, revision: entry.delivery.revision, type: .failed, reason: reason), dispatchId: entry.delivery.dispatchId)
                } else {
                    wakeAt = min(wakeAt, expiry)
                }
            }
            if expired { save() }
        }
        guard foreground else { return scheduleWake(wakeAt) }
        // Timing counts even while paused or waiting on Kirora (clauses 4.5 and 14.9), as
        // on the web: only showing waits.
        let choosing = streamId != nil && !holding
        let screen = deps.scene.screen
        var best: [String: Held] = [:]
        for messageId in held.keys where !onScreen.contains(messageId) {
            let (ready, readyAt) = readiness(messageId, on: screen)
            if let readyAt { wakeAt = min(wakeAt, Date().addingTimeInterval(readyAt - uptime())) }
            // Off its screen, or while nothing may show, a resumed tour step's wait for its
            // element starts over.
            if !ready || !choosing { held[messageId]?.missingSince = nil }
            guard choosing, ready, let entry = held[messageId] else { continue }
            let notBefore = max(entry.notBefore, snoozed[messageId] ?? .distantPast)
            if notBefore > now {
                wakeAt = min(wakeAt, notBefore)
                continue
            }
            let message = entry.message
            let slot = message.slot
            guard anchorPresent(messageId) else {
                if let left = waitForElement(messageId) { wakeAt = min(wakeAt, Date().addingTimeInterval(left)) }
                continue
            }
            held[messageId]?.missingSince = nil
            guard showing[slot] == nil else { continue }
            if let other = best[slot], other.turn <= entry.turn { continue }
            best[slot] = entry
        }
        for (slot, entry) in best {
            let messageId = entry.delivery.messageId
            showing[slot] = messageId
            Task { await self.confirmAndShow(messageId, slot: slot, checkPush: entry.message.pushPrimer) }
        }
        scheduleWake(wakeAt)
    }

    /// A tour resumed on a screen of its own: its element has 5 seconds there too, then the
    /// tour ends for the visit, as on the web. Answers how long it has left.
    private func waitForElement(_ messageId: String) -> Double? {
        guard let entry = held[messageId], let resume = resumes[messageId] else {
            held[messageId]?.missingSince = nil
            return nil
        }
        let now = uptime()
        let since = entry.missingSince ?? now
        held[messageId]?.missingSince = since
        let left = since + deps.timing.elementWait - now
        guard left <= 0 else { return left }
        report(
            NewInAppReport(messageId: messageId, revision: entry.delivery.revision, type: .failed, displayId: resume.displayId, stepId: step(messageId), reason: entry.message.display.mode.missingAnchor),
            dispatchId: entry.delivery.dispatchId
        )
        resumes[messageId] = .ended(displayId: resume.displayId)
        saveClocks()
        return nil
    }

    private func scheduleWake(_ at: Date) {
        guard at < .distantFuture else { return }
        let wait = at.timeIntervalSinceNow
        wake = Task {
            await sleep(seconds: wait)
            guard !Task.isCancelled else { return }
            self.evaluate()
        }
    }

    /// Confirms a message, then does what Kirora answers (format 14.3).
    private func confirmAndShow(_ messageId: String, slot: String, checkPush: Bool) async {
        let session = sessionGeneration
        var place = slot
        defer { freeSlot(place, messageId, session: session) }
        // A push primer only where the device hasn't been asked yet (format 4.6): never
        // asked again on this device once it has.
        if checkPush, !(await deps.pushUnasked()) {
            guard session == sessionGeneration, let entry = held[messageId] else { return }
            close(entry.delivery)
            return
        }
        guard let entry = held[messageId], let user, let streamId else { return }
        let delivery = entry.delivery
        // The same display coming back was confirmed already (correction 22), in this visit.
        _ = currentVisit()
        if resumes[messageId]?.pausedDisplay != nil {
            await draw(delivery, session: session, user: user)
            return
        }
        let answer: JSONValue?
        do {
            deps.log.debug("Confirming in-app message \(messageId)")
            answer = try await deps.api.request(
                "POST", "/in-app/messages/\(messageId)/confirm",
                body: ConfirmBody(revision: delivery.revision, streamId: streamId), as: user, within: deps.timing.confirmTimeout
            )
        } catch {
            guard session == sessionGeneration, held[messageId]?.delivery == delivery else { return }
            deps.log.debug("In-app message not confirmed; trying again later", error)
            retryLater(messageId, atLeast: error.retryAfterSeconds)
            return
        }
        // Signed out, or a newer revision arrived meanwhile: that one is confirmed next.
        guard session == sessionGeneration, held[messageId]?.delivery == delivery else { return }
        syncClock(answer?["serverTime"])
        var shown = delivery
        switch answer?["decision"]?.stringValue {
        case "show":
            break
        case "showRevised":
            guard let revised = revise(delivery, with: answer?["delivery"]) else { return }
            shown = revised
        case "notYet":
            // Kirora's time, read against Kirora's clock. One too soon, or already past, never
            // makes the SDK ask over and over.
            let retryAt = answer?["retryAt"]?.stringValue.flatMap(parseServerTime)?.addingTimeInterval(-(serverClockOffset ?? 0))
            held[messageId]?.notBefore = max(retryAt ?? .distantPast, Date().addingTimeInterval(deps.timing.retry))
            return
        case "doNotShow":
            close(delivery)
            return
        default:
            // An answer without a decision is a failed Confirm too.
            retryLater(messageId)
            return
        }
        // A revision in another place, such as a banner revised into a modal, waits for
        // that place to be free, and is confirmed again then, as on the web. Once there, it
        // leaves its old place to the next message.
        let revisedSlot = shown.message.slot
        if revisedSlot != slot {
            guard showing[revisedSlot] == nil else {
                held[messageId]?.notBefore = Date().addingTimeInterval(deps.timing.retry)
                return
            }
            showing[revisedSlot] = messageId
            place = revisedSlot
            freeSlot(slot, messageId, session: session)
        }
        await draw(shown, session: session, user: user)
    }

    /// Holds the revised delivery Kirora answered in place of `delivery`; nil, closing
    /// `delivery`, if it can't be shown.
    private func revise(_ delivery: HeldDelivery, with raw: JSONValue?) -> HeldDelivery? {
        let messageId = delivery.messageId
        guard case .held(let revised) = HeldDelivery.read(raw ?? .null, allowed: deps.allowed), revised.messageId == messageId else {
            // Reported as any delivery is, and closed (format 14.3).
            receive(raw ?? .null)
            close(delivery)
            return nil
        }
        held[messageId]?.delivery = revised
        dropStaleResume(messageId)
        save()
        return revised
    }

    /// Whether a confirmed message may still show. If not, it waits, and is confirmed again
    /// when it may.
    private func mayDraw(_ shown: HeldDelivery, session: Int) -> Bool {
        // Signed out, destroyed or recalled since it was asked for: never shown.
        guard session == sessionGeneration, let entry = held[shown.messageId] else { return false }
        // Gone to the background meanwhile, or paused.
        guard foreground, !holding else { return false }
        // The app may have moved to a screen it doesn't show on.
        return shown.message.fits(step(shown.messageId), on: deps.scene.screen, onDemand: entry.progress.onDemand)
            && anchorPresent(shown.messageId)
    }

    /// Draws a confirmed message, and does what its leaving the screen says.
    private func draw(_ shown: HeldDelivery, session: Int, user: SignedInUser) async {
        guard mayDraw(shown, session: session) else { return }
        let messageId = shown.messageId
        let message = shown.message
        // A tour going on from where it was left first scrolls to its element. That can take
        // a while, so everything is checked again.
        if message.display.mode == .tooltip, resumes[messageId] != nil, let elementId = message.elementId(on: step(messageId)) {
            await deps.presenter.bringIntoView(elementId)
            guard mayDraw(shown, session: session) else { return }
        }
        let visit = currentVisit()
        let onDemand = held[messageId]?.progress.onDemand ?? false
        let once = message.display.mode.displayedOncePerVisit
        let kept = Locked<InAppResume?>(nil)
        let showing = InAppShowing(
            actions: deps.actions,
            report: reporter(for: user.subject, dispatchId: message.dispatchId, extras: message.extras),
            followOn: { [weak self] componentId in
                Task { await self?.followOn(messageId, componentId: componentId) }
            },
            displayedBefore: once && visit.displayed.contains(messageId),
            noteDisplayed: { [weak self] in
                guard once else { return }
                Task { await self?.noteDisplayed(messageId) }
            },
            resume: resumes[messageId],
            keep: { [weak self] resume in
                kept.withLock { $0 = resume }
                Task { await self?.keep(messageId, kept, session: session, visitNumber: visit.number) }
            },
            expiresAt: shown.expiresAt.addingTimeInterval(-(serverClockOffset ?? 0)),
            scene: deps.scene,
            fits: { [scene = deps.scene] stepId in message.fits(stepId, on: scene.screen, onDemand: onDemand) },
            colorScheme: deps.colorScheme
        )
        let shownBefore = held[messageId]?.progress.wasShown ?? false
        held[messageId]?.progress.clock.shown = true
        held[messageId]?.progress.wasShown = true
        save()
        let began = uptime()
        removals[messageId] = showing.removed
        let outcome = await deps.presenter.present(message, showing)
        if removals[messageId] === showing.removed { removals[messageId] = nil }
        // Before its place is free: a tour that just ended for the visit isn't picked again.
        keep(messageId, kept, session: session, visitNumber: visit.number)
        guard session == sessionGeneration else { return }
        switch outcome {
        case .closed:
            if held[messageId] != nil { close(shown) }
        case .snoozed(let seconds):
            guard held[messageId] != nil else { return }
            snoozed[messageId] = Date().addingTimeInterval(seconds)
            held[messageId]?.backoff.succeeded()
            save()
            // Where it was left stays, so one with screens of its own comes back on that step.
            // A paused display ended here: it comes back as a new one.
            if resumes[messageId]?.pausedDisplay != nil { resumes.removeValue(forKey: messageId) }
        case .putBack:
            held[messageId]?.backoff.succeeded()
            // Put back at once: the view it goes in is known but can't take it yet.
            if uptime() - began < deps.timing.putBackWait {
                held[messageId]?.notBefore = Date().addingTimeInterval(deps.timing.putBackWait)
            }
        case .failed:
            deps.log.error("In-app message \(messageId) couldn't be drawn")
            held[messageId]?.progress.wasShown = shownBefore
            retryLater(messageId)
        }
    }

    private func noteDisplayed(_ messageId: String) {
        _ = currentVisit()
        // Closed or signed out by the time this ran: nothing to remember.
        guard held[messageId] != nil, visit.displayed.insert(messageId).inserted else { return }
        saveClocks()
    }

    /// Keeps the latest place in `kept`, unless that's done already.
    private func keep(_ messageId: String, _ kept: Locked<InAppResume?>, session: Int, visitNumber: Int) {
        // A place for an older revision, kept after a newer one came, is no place for it.
        guard session == sessionGeneration, let resume = kept.take(),
              let message = held[messageId]?.message, resume.fits(message)
        else { return }
        // Nor does a display go on in another visit than the one it began in.
        guard currentVisit().number == visitNumber || resume.pausedDisplay == nil else { return }
        resumes[messageId] = resume
        saveClocks()
        noteWantedElements()
    }

    /// The visit now: Kirora's session, or this run of the app while there's none
    /// (sessions off, no consent yet). A new one starts when the session times out or
    /// another user's begins, and at sign-out; a change of consent carries it on.
    private func currentVisit() -> Visit {
        let number = deps.visit()
        let session = deps.session()
        if number != visit.number {
            visit = Visit(number: number, sessionId: session)
            resumes = [:]
            for messageId in held.keys { held[messageId]?.progress.clock = Clock() }
            noteWantedElements()
        } else if let session, session != visit.sessionId {
            // The session consent started, or the next after consent came back: the same
            // visit, saved with it from now on.
            visit.sessionId = session
        } else {
            return visit
        }
        // What the last visit left is deleted from the device too. Before sign-in, the file
        // is still the last user's, to be read when they sign in.
        if user != nil { save() }
        return visit
    }

    /// Saves what the visit showed and its clocks, if it has a session to keep them with:
    /// without one, they last for the run.
    private func saveClocks() {
        if visit.sessionId != nil { save() }
    }

    /// Tells the app's side whether a held tooltip waits for an element, so it watches the
    /// views marked only while one does. Called wherever the messages held or their steps
    /// change.
    private func noteWantedElements() {
        let wanted = user != nil && !destroyed && held.contains { messageId, entry in
            entry.message.display.mode == .tooltip && resumes[messageId]?.ended != true
                && entry.message.elementId(on: step(messageId)) != nil
        }
        deps.scene.setWanted(wanted, by: ObjectIdentifier(self))
    }

    /// The step `messageId` shows next: where it was left this visit, or its first. Call
    /// ``currentVisit()`` first, once, as a new visit starts every message over.
    private func step(_ messageId: String) -> String {
        resumes[messageId]?.path.last ?? held[messageId]?.message.steps[0].id ?? ""
    }

    /// The placement or element the step it shows next needs is there.
    private func anchorPresent(_ messageId: String) -> Bool {
        held[messageId]?.message.anchorPresent(step(messageId), in: deps.scene, resumed: resumes[messageId] != nil) ?? false
    }

    private func retryLater(_ messageId: String, atLeast: Double = 0) {
        guard var entry = held[messageId] else { return }
        entry.notBefore = Date().addingTimeInterval(entry.backoff.failed(atLeast: atLeast))
        held[messageId] = entry
    }

    // MARK: - Messages asked for

    /// A `showMessage` action: Kirora answers the next message, already confirmed, which
    /// shows at once (correction 16).
    private func followOn(_ messageId: String, componentId: String) async {
        guard let streamId = await openStream(by: uptime() + deps.timing.streamWait) else { return }
        do {
            try await showNow("/in-app/messages/\(messageId)/follow-on", body: FollowOnBody(componentId: componentId, streamId: streamId))
        } catch {
            deps.log.debug("The next in-app message couldn't be shown", error)
        }
    }

    /// `showMessage(campaignId)`: a campaign set to show on demand, now. Throws Kirora's
    /// refusal; does nothing while in-app is off, paused, or nobody is signed in.
    /// Kirora holds the message for this stream, so it asks only with one: just after
    /// start or sign-in, it waits for the stream, as on the web. With nobody signed in, it's
    /// for whoever signs in within the wait; a signed-in user changing to another (a new
    /// session) asks nothing.
    func showOnDemand(_ campaignId: String, by deadline: Double) async throws {
        guard !disabled, !paused, !destroyed else { return }
        guard let streamId = await openStream(by: deadline), !paused else { return }
        try await showNow("/in-app/show", body: OnDemandBody(campaignId: campaignId, streamId: streamId))
    }

    /// The open stream's id, waiting for it to connect until `deadline` (uptime). Nil if it
    /// doesn't, or once another user has signed in.
    private func openStream(by deadline: Double) async -> String? {
        let session = sessionGeneration
        if streamId == nil, !stopped {
            let gate = streamConnected ?? Gate()
            streamConnected = gate
            await gate.wait(upTo: max(0, deadline - uptime()))
        }
        return session == sessionGeneration && !destroyed ? streamId : nil
    }

    /// Lets what waits for the stream go on.
    private func openStreamGate() {
        streamConnected?.open()
        streamConnected = nil
    }

    /// Asks Kirora at `path` for a message to show now, and shows the one it answers.
    private func showNow(_ path: String, body: any Encodable & Sendable) async throws {
        guard let user else { return }
        let session = sessionGeneration
        let answer = try await deps.api.request("POST", path, body: body, as: user, within: deps.timing.confirmTimeout)
        guard session == sessionGeneration, self.user?.subject == user.subject else { return }
        syncClock(answer?["serverTime"])
        guard answer?["decision"]?.stringValue == "show", let raw = answer?["delivery"] else { return }
        // What it starts belongs to no caller: a token failure later on is told to the app.
        Identity.$callerHearsFailures.withValue(false) { showOnDemandDelivery(raw, session: session, user: user) }
    }

    /// Shows a message asked for, as Kirora answered it.
    private func showOnDemandDelivery(_ raw: JSONValue, session: Int, user: SignedInUser) {
        guard let delivery = receiveConfirmed(raw) else { return }
        // On screen now: left as it is, as on the web.
        guard removals[delivery.messageId] == nil else { return }
        held[delivery.messageId]?.progress.onDemand = true
        // Asked for again: its snooze and any wait are over, a tour that ended for the visit
        // starts again, and it's the next to show.
        snoozed.removeValue(forKey: delivery.messageId)
        held[delivery.messageId]?.notBefore = .distantPast
        if resumes[delivery.messageId]?.ended == true { resumes.removeValue(forKey: delivery.messageId) }
        received += 1
        held[delivery.messageId]?.order = -received
        save()
        let slot = delivery.message.slot
        // Its place is taken: it waits its turn, confirmed again then.
        guard showing[slot] == nil, foreground, !holding else { return evaluate() }
        showing[slot] = delivery.messageId
        // Shown now; the caller doesn't wait for it to close.
        Task {
            await self.draw(delivery, session: session, user: user)
            self.freeSlot(slot, delivery.messageId, session: session)
        }
    }

    /// `messageId` left the screen: its place is free for the next.
    private func freeSlot(_ slot: String, _ messageId: String, session: Int) {
        guard session == sessionGeneration, showing[slot] == messageId else { return }
        showing.removeValue(forKey: slot)
        evaluate()
    }

    /// Holds a delivery Kirora has already confirmed, without evaluating it: asked for on
    /// demand (`showMessage` or a follow-on), so even one the contact closed shows again.
    /// Kirora answers with it while it hasn't heard of the close (a `dismissed` report not
    /// sent yet, or never, without tracking consent), as Android does.
    private func receiveConfirmed(_ raw: JSONValue) -> HeldDelivery? {
        switch HeldDelivery.read(raw, allowed: deps.allowed) {
        case .held(let delivery):
            guard hold(delivery, reopening: true) || held[delivery.messageId]?.delivery == delivery else { return nil }
            save()
            return delivery
        default:
            receive(raw)
            return nil
        }
    }

    // MARK: - The inbox

    var unreadCount: Int { inbox.unreadCount }

    /// Read or unread on every device; the first read is the message's open (format
    /// 15.2). Changed here at once, and back if Kirora refuses.
    ///
    /// This and the other changes answer the task that sends it to Kirora.
    func markRead(_ messageId: String, read: Bool, as subject: String?) throws -> Task<Void, Error> {
        let user = try signedIn(as: subject)
        let entry = try inboxEntry(messageId)
        if read, !entry.read, !inboxReported.contains(messageId) {
            report(NewInAppReport(messageId: messageId, revision: entry.revision, type: .displayed), dispatchId: entry.dispatchId)
        }
        if read || entry.read { inboxReported.insert(messageId) }
        return change(.read(messageId, read), "PUT", "/inbox/\(messageId)/read", body: JSONValue.object(["read": .bool(read)]), as: user)
    }

    func markAllRead(as subject: String?) throws -> Task<Void, Error> {
        try change(.readAll, "POST", "/inbox/read-all", as: signedIn(as: subject))
    }

    /// Deletes it on every device, where the workspace allows it; Kirora refuses otherwise,
    /// and it comes back.
    func deleteInboxMessage(_ messageId: String, as subject: String?) throws -> Task<Void, Error> {
        let user = try signedIn(as: subject)
        // Only this user's: a sheet left open from someone else's inbox can't delete theirs.
        _ = try inboxEntry(messageId)
        return change(.delete(messageId), "DELETE", "/inbox/\(messageId)", as: user)
    }

    /// The user signed in, if they're still `subject`.
    private func signedIn(as subject: String?) throws -> SignedInUser {
        guard let user, user.subject == subject else { throw KiroraError("call identify() with a user token first") }
        return user
    }

    private func inboxEntry(_ messageId: String) throws -> InboxEntry {
        guard let entry = inbox.entries[messageId] else { throw KiroraError("no inbox message \(messageId)") }
        return entry
    }

    /// Ends once the inbox changes made so far have been answered; nil if there were none.
    var inboxSends: Task<Void, Never>? { inboxSending.latest }

    /// Makes `edit` here at once, then asks Kirora for it, after those made before it: sent
    /// together, a later one could arrive first.
    private func change(
        _ edit: InboxState.Edit, _ method: String, _ path: String, body: JSONValue? = nil, as user: SignedInUser
    ) -> Task<Void, Error> {
        let session = sessionGeneration
        let number = inbox.make(edit)
        tellInbox()
        return inboxSending.start { try await self.send(edit, number, method, path, body: body, as: user, session: session) }
    }

    /// Asks Kirora for the change `number`. If Kirora refuses, it's as if it was never made,
    /// unless the user has signed out meanwhile.
    private func send(
        _ edit: InboxState.Edit, _ number: Int, _ method: String, _ path: String, body: JSONValue?, as user: SignedInUser, session: Int
    ) async throws {
        var answer: JSONValue?
        do {
            answer = try await deps.api.request(method, path, body: body, as: user)
        } catch {
            // A 404 on a delete: deleted already, by a try whose answer was lost or on
            // another device.
            guard case .delete = edit, (error as? KiroraApiError)?.status == 404 else {
                if session == sessionGeneration {
                    inbox.refused(number)
                    tellInbox()
                }
                throw asKiroraError(error)
            }
        }
        guard session == sessionGeneration else { return }
        inbox.accepted(number, unreadCount: answer?["unreadCount"]?.intValue)
        inboxSaved()
    }

    /// The contact opened a message, or one of its buttons (format 5.6): it's read, the
    /// click reported, and its link opened under format 9.2. Answers whether the link opened
    /// in the app, once it has.
    func openInboxMessage(_ messageId: String, button: Int?, as subject: String?) throws -> Task<Bool, Never> {
        let entry = try inboxEntry(messageId)
        let url = button.map { index in index < entry.buttons.count ? entry.buttons[index].url : nil } ?? entry.actionUrl
        if button != nil, url == nil { return Task { false } }
        let log = deps.log
        let read = try markRead(messageId, read: true, as: subject)
        Task { do { try await read.value } catch { log.debug("Couldn't mark an inbox message read", error) } }
        guard let url else { return Task { false } }
        var clicked = NewInAppReport(messageId: messageId, revision: entry.revision, type: .clicked)
        clicked.componentId = button.map { $0 == 0 ? "primary" : "secondary" }
        report(clicked, dispatchId: entry.dispatchId)
        let actions = deps.actions
        return Task { await actions.open(url).isInApp }
    }

    /// The inbox changed: saved, and told to the app.
    private func inboxSaved() {
        save()
        tellInbox()
    }

    private func tellInbox() {
        deps.inboxChanged(inbox.list(now: serverNow), inbox.unreadCount, inbox.hasMore, inbox.look)
        expireInboxLater()
    }

    /// Wakes when the next inbox entry expires, so the app hears it's gone though no
    /// event says so.
    private func expireInboxLater() {
        inboxWake?.cancel()
        inboxWake = nil
        // Nothing expires while a full list arrives; `ready` schedules it again.
        guard let serverClockOffset, !inbox.receivingAll, let next = inbox.nextExpiry else { return }
        let wait = next.addingTimeInterval(-serverClockOffset).timeIntervalSinceNow
        inboxWake = Task {
            await sleep(seconds: max(0, wait))
            guard !Task.isCancelled else { return }
            self.expireInbox()
        }
    }

    private func expireInbox() {
        if inbox.expire(now: serverNow) { inboxSaved() } else { expireInboxLater() }
    }

    // MARK: - Reports and placements

    /// Keeps a report the SDK makes itself, for the signed-in user.
    private func report(_ new: NewInAppReport, dispatchId: String?) {
        guard let user else { return }
        reporter(for: user.subject, dispatchId: dispatchId, extras: [:])(new)
    }

    /// Reports for `subject`, from wherever the message is drawn: in the order made, and
    /// only while they're signed in. Each also tells the app's listeners what it means for
    /// them (format 15.6), consent or not: that stays on the device. Without tracking
    /// consent, what the contact saw or did isn't kept (`InAppReport.Kind.isTracking`).
    private nonisolated func reporter(for subject: String, dispatchId: String?, extras: [String: String]) -> @Sendable (NewInAppReport) -> Void {
        let reports = deps.reports
        let reportingSubject = self.reportingSubject
        let signal = deps.signal
        return { new in
            guard reportingSubject.current == subject else { return }
            if let dispatchId, let kind = KiroraInAppEvent.Kind(of: new) {
                signal(KiroraInAppEvent(
                    kind: kind, messageId: new.messageId, dispatchId: dispatchId,
                    componentId: kind == .clicked ? new.componentId : nil,
                    reason: kind == .failed ? (new.type == .unsupported ? "unsupported" : new.reason) : nil,
                    extras: extras
                ))
            }
            reports.add(InAppReport(new), owner: subject, own: new.ownEntry)
        }
    }

    /// A placement found in the app (format 13.1): Kirora hears of a new one at once while
    /// connected, or at the next Connect otherwise.
    private var sentPlacements: [String] = []

    private func sendDetailsIfNew() {
        let details = sdkDetails
        guard details.placements != sentPlacements, let user else { return }
        sentPlacements = details.placements
        let api = deps.api, log = deps.log
        Task {
            do {
                try await api.request("PUT", "/in-app/sdk-details", body: details, as: user)
            } catch {
                log.debug("In-app placements not sent; sent at the next connect", error)
            }
        }
    }

    // MARK: - Saving

    /// Reads the closed messages, from `saved` if it's been read already.
    private func loadClosed(from saved: Saved? = nil) {
        guard !closedLoaded else { return }
        closedLoaded = true
        closed = (saved ?? loadSaved()).closed.mapValues { Date(timeIntervalSince1970: $0) }
    }

    private func loadSaved() -> Saved {
        deps.file.readNow { data in
            guard let data else { return Saved() }
            guard let saved = try? JSONDecoder().decode(Saved.self, from: data) else {
                deps.file.noteUnreadable()
                return Saved()
            }
            return saved
        }
    }

    /// Brings back what `subject` held before the app last stopped.
    private func restore(_ subject: String) {
        let saved = loadSaved()
        loadClosed(from: saved)
        guard saved.subject == subject, let deliveries = saved.deliveries else { return }
        // The version describes every message: kept only if all of them came back.
        var all = saved.inbox != nil
        for raw in deliveries {
            if case .held(let delivery) = HeldDelivery.read(raw, allowed: deps.allowed) {
                hold(delivery)
            } else {
                all = false
            }
        }
        if let snapshot = saved.inbox {
            inbox = InboxState(snapshot)
            // A list saved from an earlier connection: shown while this one connects.
            tellInbox()
            inboxStatus = .ready
        }
        stateVersion = all ? saved.stateVersion : nil
        restoreSnoozes(saved)
        for messageId in saved.onDemand ?? [] { held[messageId]?.progress.onDemand = true }
        for messageId in saved.shown ?? [] { held[messageId]?.progress.wasShown = true }
        // Relaunched within the same session: the same visit.
        if let kept = saved.visit, kept.sessionId == deps.session() {
            visit = Visit(number: deps.visit(), sessionId: kept.sessionId, displayed: Set(kept.displayed))
            for (messageId, clock) in kept.clocks ?? [:] where held[messageId] != nil {
                held[messageId]?.progress.clock = clock
            }
            for (messageId, resume) in kept.resumes ?? [:] {
                guard let message = held[messageId]?.message, resume.fits(message) else { continue }
                resumes[messageId] = resume
            }
        }
    }

    private func restoreSnoozes(_ saved: Saved) {
        snoozed.merge((saved.snoozed ?? [:]).mapValues { Date(timeIntervalSince1970: $0) }) { now, _ in now }
    }

    /// A file that can't be read (before the first unlock) may hold a user's messages and
    /// inbox: at sign-out or a withdrawn consent it's deleted, so none stay on the device.
    /// The closed messages in it go too, so one Kirora hasn't heard was closed may show again.
    private func saveForgetting() {
        loadClosed()
        deps.file.deleteIfUnreadable()
        save()
    }

    /// Tracking consent withdrawn before sign-in: the last user's visit goes from the file,
    /// and the rest stays for when they sign in.
    private func forgetSavedVisit() {
        // Only a read finds out whether it can be read.
        var saved = loadSaved()
        deps.file.deleteIfUnreadable()
        guard saved.visit != nil else { return }
        saved.visit = nil
        deps.file.write { [saved] in try JSONEncoder().encode(saved) }
    }

    /// Saves the held messages with their `stateVersion` and the inbox, together, and the
    /// closed messages. A closed message expired by Kirora's clock is forgotten.
    private func save() {
        // Destroyed, the file is the next client's.
        guard !destroyed else { return }
        loadClosed()
        if let now = serverNow { closed = closed.filter { $0.value > now } }
        var saved = Saved(closed: closed.mapValues(\.timeIntervalSince1970))
        if let user {
            saved.subject = user.subject
            saved.stateVersion = stateVersion
            saved.deliveries = heldInOrder.map(\.delivery.raw)
            // Only once there's a list: an empty one saved while loading would come back as
            // an inbox with no messages.
            if inboxStatus == .ready || inboxStatus == .offline { saved.inbox = inbox.snapshot }
            let onDemandIds = held.filter(\.value.progress.onDemand).keys.sorted()
            saved.onDemand = onDemandIds.isEmpty ? nil : onDemandIds
            let shown = held.filter(\.value.progress.wasShown).keys.sorted()
            saved.shown = shown.isEmpty ? nil : shown
            snoozed = snoozed.filter { $0.value > Date() }
            saved.snoozed = snoozed.isEmpty ? nil : snoozed.mapValues(\.timeIntervalSince1970)
            if let sessionId = visit.sessionId {
                let now = uptime()
                // Answers of a message with no screens of its own stay off the device.
                let savedResumes = resumes.filter { $0.value.pausedDisplay == nil }
                saved.visit = .init(
                    sessionId: sessionId, displayed: visit.displayed.sorted(),
                    clocks: held.mapValues { $0.progress.clock.saved(now: now) },
                    resumes: savedResumes.isEmpty ? nil : savedResumes
                )
            }
        }
        let empty = saved.closed.isEmpty && saved.subject == nil
        deps.file.write { [saved] in empty ? nil : try JSONEncoder().encode(saved) }
    }
}

/// The SDK details object (format 13.1).
struct SDKDetails: Encodable, Sendable, Equatable {
    let platform: String
    let sdkVersion: String
    let format: String
    let placements: [String]
    /// Left out when the app has no version.
    let app: App?

    /// The app and what it runs on, which a wrapper's name doesn't say. Segments find old
    /// versions with it, also among contacts who never allowed push.
    struct App: Encodable, Sendable, Equatable {
        let platform = "ios"
        let version: String

        init?(version: String) {
            guard !version.allSatisfy(\.isWhitespace) else { return nil }
            self.version = version
        }
    }
}

private struct ConnectBody: Encodable, Sendable {
    let sdk: SDKDetails
    let stateVersion: Int?
}

private struct ConfirmBody: Encodable, Sendable {
    let revision: Int
    let streamId: String
}

private struct FollowOnBody: Encodable, Sendable {
    let componentId: String
    let streamId: String
}

private struct OnDemandBody: Encodable, Sendable {
    let campaignId: String
    let streamId: String
}

extension KiroraInAppEvent.Kind {
    /// What a report means for the app's listeners, if anything (format 15.6): a failure
    /// only when it's invalid, its html failed, or it's unsupported.
    init?(of report: NewInAppReport) {
        switch report.type {
        case .displayed: self = .shown
        case .clicked: self = .clicked
        case .dismissed: self = .dismissed
        case .unsupported: self = .failed
        case .failed where report.reason == "invalid" || report.reason == "htmlFailed": self = .failed
        default: return nil
        }
    }
}
