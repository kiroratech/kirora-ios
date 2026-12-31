import Foundation
@testable import Kirora

/// A user token naming `sub`, as the customer's server signs it (the SDK never checks the
/// signature: Kirora does).
/// Valid for the hour after `issuedAt`; by default, from just before the test clock's time.
func userToken(_ sub: String?, issuedAt: Int = 1_799_999_000, expiresIn: Int = 3600) -> String {
    func encode(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    var claims: [String: Any] = ["iat": issuedAt, "exp": issuedAt + expiresIn]
    if let sub { claims["sub"] = sub }
    return "\(encode(["alg": "HS256", "typ": "JWT"])).\(encode(claims)).signature"
}

/// A request the fake Kirora received.
struct SentRequest: Sendable {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: JSONValue?

    var token: String? { headers["Authorization"].map { String($0.dropFirst("Bearer ".count)) } }
    var events: [JSONValue] {
        if case .array(let events)? = body?["events"] { return events }
        return []
    }
    var eventNames: [String] { events.compactMap { $0["name"]?.stringValue } }
    /// The `deviceSecret` a `PUT /devices` was sent with.
    var deviceSecret: String? { body?["deviceSecret"]?.stringValue }
}

/// What the fake answers.
struct FakeAnswer: Sendable {
    var status: Int
    var body: JSONValue?
    var headers: [String: String] = [:]
    /// Throws a network error instead of answering.
    var offline = false
    /// Answers after this many seconds, as a slow network would.
    var delay: Double = 0
    /// Answers a request (not a stream) only once this is true, however slow the machine.
    var canAnswer: @Sendable () -> Bool = { true }
    /// A stream's body is cut off before it ends.
    var cutOff = false

    static func ok(_ data: JSONValue? = nil) -> FakeAnswer {
        FakeAnswer(status: 200, body: data.map { .object(["data": $0]) })
    }
    static let noContent = FakeAnswer(status: 204, body: nil)
    static let networkError = FakeAnswer(status: 0, body: nil, offline: true)
    /// Kirora's 400 for a request whose body (or `in`) fields are invalid, naming each.
    static func validationError(fields: [String], in part: String = "body", status: Int = 400) -> FakeAnswer {
        let errors = fields.map { field -> JSONValue in
            .object(["in": .string(part), "field": .string(field), "code": .string("custom"), "message": .string("invalid")])
        }
        return FakeAnswer(status: status, body: .object(["error": .object([
            "code": .string("VALIDATION_ERROR"), "message": .string("invalid"), "errors": .array(errors),
        ])]))
    }

    static func error(_ status: Int, _ code: String, retryAfter: String? = nil) -> FakeAnswer {
        FakeAnswer(
            status: status,
            body: .object(["error": .object(["code": .string(code), "message": .string("refused")])]),
            headers: retryAfter.map { ["Retry-After": $0] } ?? [:]
        )
    }
}

/// Kirora's `/client/v1`, faked: records every call and answers as scripted, by default as
/// Kirora would for a healthy workspace with one iOS push app.
final class FakeKirora: HTTPTransport, StreamTransport, @unchecked Sendable {
    static let pushAppId = "7f1c9c2e-6a0b-4d3c-9a43-2d1f0f6f1e11"

    private let state = Locked<(requests: [SentRequest], handler: (@Sendable (SentRequest) -> FakeAnswer?)?)>(([], nil))

    var requests: [SentRequest] { state.withLock { $0.requests } }
    private let completed = Locked<[SentRequest]>([])
    /// Requests answered, as opposed to cancelled while waiting for the answer.
    var completedRequests: [SentRequest] { completed.current }

    func requests(_ method: String, _ path: String) -> [SentRequest] {
        requests.filter { $0.method == method && $0.path == path }
    }

    var batches: [SentRequest] { requests("POST", "/client/v1/events/batch") }
    var sentEventNames: [String] { batches.flatMap(\.eventNames) }
    /// The names of the events sent with `subject`'s token.
    func eventNames(sentAs subject: String) -> [String] {
        batches.filter { subjectOf($0.token ?? "") == subject }.flatMap(\.eventNames)
    }

    private let openStreams = Locked<[FakeStream]>([])
    /// Every in-app stream opened, oldest first.
    var streams: [FakeStream] { openStreams.current }

    /// The stream opened after `count` others, once it's open.
    func stream(_ index: Int, within seconds: Double = 2) async -> FakeStream? {
        _ = await eventually(seconds) { self.streams.count > index }
        let streams = self.streams
        return streams.count > index ? streams[index] : nil
    }

    /// Answers calls `handler` returns an answer for; the rest as by default.
    func answer(_ handler: @escaping @Sendable (SentRequest) -> FakeAnswer?) {
        state.withLock { $0.handler = handler }
    }

    /// Records `request`, and answers the handler's answer for it, if it has one.
    private func record(_ request: URLRequest) -> (SentRequest, FakeAnswer?) {
        let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] { query[item.name] = item.value }
        let body = request.httpBody.flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
        let sent = SentRequest(
            method: request.httpMethod ?? "GET", path: components.path, query: query,
            headers: request.allHTTPHeaderFields ?? [:], body: body
        )
        let handler = state.withLock { state -> (@Sendable (SentRequest) -> FakeAnswer?)? in
            state.requests.append(sent)
            return state.handler
        }
        return (sent, handler?(sent))
    }

    func open(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        let url = request.url!
        let (sent, answer) = record(request)
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        if let answer {
            if answer.delay > 0 { try await Task.sleep(nanoseconds: UInt64(answer.delay * 1_000_000_000)) }
            if answer.offline { throw URLError(.notConnectedToInternet) }
            let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)!
            if let body = answer.body { continuation.yield(try JSONEncoder().encode(body)) }
            continuation.finish(throwing: answer.cutOff ? URLError(.networkConnectionLost) : nil)
            return (response, stream)
        }
        openStreams.withLock { $0.append(FakeStream(request: sent, continuation: continuation)) }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
        return (response, stream)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        // As the real one: a cancelled request is never sent.
        try Task.checkCancellation()
        let (sent, scripted) = record(request)
        let answer = scripted ?? Self.defaultAnswer(sent)
        if answer.delay > 0 { try await Task.sleep(nanoseconds: UInt64(answer.delay * 1_000_000_000)) }
        while !answer.canAnswer() { try await Task.sleep(nanoseconds: 5_000_000) }
        completed.withLock { $0.append(sent) }
        if answer.offline { throw URLError(.notConnectedToInternet) }
        let data = try answer.body.map { try JSONEncoder().encode($0) } ?? Data()
        let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)!
        return (data, response)
    }

    static func defaultAnswer(_ request: SentRequest) -> FakeAnswer {
        switch (request.method, request.path) {
        case ("POST", "/client/v1/events/batch"):
            let results = request.events.map { event -> JSONValue in
                .object(["idempotencyKey": event["idempotencyKey"] ?? .null, "replayed": .bool(false), "event": recordedEvent])
            }
            return .ok(.object(["results": .array(results)]))
        case ("GET", "/client/v1/push-app"):
            return .ok(.object([
                "pushAppId": .string(pushAppId), "name": .string("iOS"),
                "targetKind": .string("apns_token"), "vapidPublicKey": .null,
            ]))
        case ("POST", "/client/v1/in-app/reports"):
            let ids = (request.body?["reports"].flatMap { value -> [JSONValue]? in
                if case .array(let reports) = value { return reports }
                return nil
            } ?? []).compactMap { $0["reportId"] }
            return .ok(.object(["reportIds": .array(ids)]))
        case ("POST", _) where request.path.hasPrefix("/client/v1/in-app/messages/") && request.path.hasSuffix("/confirm"):
            return .ok(.object(["decision": .string("show"), "serverTime": .string("2027-01-01T00:00:00.000Z")]))
        case ("PUT", _) where request.path.hasPrefix("/client/v1/devices/"):
            return FakeAnswer(status: 201, body: .object(["data": .object(["lastSeenAt": .string("2026-11-13T10:00:00.000Z")])]))
        default:
            return .noContent
        }
    }
}

/// A server-sent event stream the test writes to, as Kirora's in-app stream.
final class FakeStream: @unchecked Sendable {
    let request: SentRequest
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let endedFlag = Locked(false)
    /// The SDK stopped reading it (closed, cancelled or gone quiet).
    var ended: Bool { endedFlag.current }

    init(request: SentRequest, continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        self.request = request
        self.continuation = continuation
        continuation.onTermination = { [endedFlag] _ in endedFlag.withLock { $0 = true } }
    }

    /// Sends one event, in as many chunks as `chunks` (to test reading across them).
    func send(_ name: String, _ data: JSONValue, chunks: Int = 1) {
        let json = String(decoding: try! JSONEncoder().encode(data), as: UTF8.self)
        write("event: \(name)\ndata: \(json)\n\n", chunks: chunks)
    }

    func write(_ text: String, chunks: Int = 1) {
        let bytes = Array(text.utf8)
        let size = max(1, (bytes.count + chunks - 1) / chunks)
        stride(from: 0, to: bytes.count, by: size).forEach {
            continuation.yield(Data(bytes[$0..<min($0 + size, bytes.count)]))
        }
    }

    func ping() { write(": ping\n\n") }

    /// Kirora closes the stream.
    func close() { continuation.finish() }
}

/// The app's lifecycle, driven by the test.
final class ManualLifecycle: AppLifecycleSource, @unchecked Sendable {
    private let handler = Locked<(@Sendable (LifecycleEvent) -> Void)?>(nil)
    let backgroundWork = Locked(0)

    func start(_ handler: @escaping @Sendable (LifecycleEvent) -> Void) { self.handler.withLock { $0 = handler } }
    func stop() { handler.withLock { $0 = nil } }
    func runInBackground(_ name: String, _ work: @escaping @Sendable () async -> Void) {
        backgroundWork.withLock { $0 += 1 }
        Task { await work() }
    }

    func fire(_ event: LifecycleEvent) { handler.withLock { $0 }?(event) }
}

/// The OS's notification permission and APNs, faked.
final class FakePushPlatform: PushPlatform, @unchecked Sendable {
    let status = Locked(PushAuthorization.authorized)
    /// What the prompt answers.
    let promptAnswer = Locked<PushAuthorization>(.authorized)
    let tokens: PushTokens
    /// The token iOS gives when asked; nil gives none.
    let apnsToken = Locked<Data?>(Data([0xAB, 0xCD, 0x01]))
    let registrations = Locked(0)

    init(tokens: PushTokens) { self.tokens = tokens }

    var isSupported: Bool { true }
    func authorization() async -> PushAuthorization { status.current }
    func requestAuthorization() async throws -> Bool {
        let answer = promptAnswer.current
        status.withLock { $0 = answer }
        return answer == .authorized
    }
    /// Firebase's token, when the app includes Firebase.
    let fcmToken = Locked<String?>(nil)
    /// Firebase's installation id, when the app is in Firebase's installation-id mode.
    let firebaseInstallationId = Locked<String?>(nil)
    func firebaseTarget() async -> PushTarget? {
        if let id = firebaseInstallationId.current { return PushTarget(kind: firebaseInstallationIdKind, token: id) }
        return fcmToken.current.map { PushTarget(kind: fcmTokenKind, token: $0) }
    }
    func registerForRemoteNotifications() async {
        registrations.withLock { $0 += 1 }
        if let token = apnsToken.current { tokens.received(token) }
    }
}

final class TestClock: @unchecked Sendable {
    private let date = Locked(Date(timeIntervalSince1970: 1_800_000_000))
    var now: Date { date.current }
    func advance(_ seconds: Double) { date.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

/// One client and everything it runs on, so a test can restart the app with the same
/// device storage.
final class TestApp: @unchecked Sendable {
    let kirora = Locked<Kirora?>(nil)
    let server = FakeKirora()
    let store = MemoryKeyValueStore()
    /// The second copy of a tracking refusal.
    let refusals = MemoryKeyValueStore()
    let clock = TestClock()
    let lifecycle = ManualLifecycle()
    let tokens = PushTokens()
    lazy var push = FakePushPlatform(tokens: tokens)
    let directory: URL
    var deviceInfo = DeviceInfo(
        appName: { "Shop" }, bundleId: { "com.example.shop" },
        screen: { DeviceInfo.Screen(width: 393, height: 852, density: 3) },
        appVersion: { "2.4.0" }, appBuild: { "412" }, osVersion: { "17.4.1" },
        locale: { "en-GB" }, timezone: { "Africa/Lagos" }
    )
    var timing = DeliveryTiming(flushAtEvents: 20, flushInterval: 0.05, maxRetryDelay: 0.2)
    /// Draws in-app messages: with one, the client keeps an in-app stream.
    var inAppPresenter: FakePresenter?
    let inAppScene = InAppScene()
    var inAppTiming = InAppTiming(quiet: 30, reconnect: 0.05, retry: 0.05, maxRetry: 0.2, confirmTimeout: 1, putBackWait: 0.05)
    var logoutWait: Double = 5

    init() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("kirora-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit {
        kirora.current?.destroy()
        try? FileManager.default.removeItem(at: directory)
    }

    /// Where the client keeps `key` in the app's store.
    func scopedKey(_ key: String, clientKey: String = "kirora_pk_test") -> String {
        StorageKeys.scoped.contains(key) ? StorageKeys.scoped(key, "\(clientKey)@api.test.kirora.io") : key
    }

    /// What the client has stored under `key`.
    func stored(_ key: String, clientKey: String = "kirora_pk_test") -> String? {
        store.string(scopedKey(key, clientKey: clientKey))
    }

    /// Starts (or restarts) the client.
    @discardableResult
    func start(
        clientKey: String = "kirora_pk_test",
        fetchUserToken: (@Sendable () async throws -> String?)? = nil,
        onAuthenticationFailed: (@MainActor @Sendable (AuthenticationFailureReason) -> Void)? = nil,
        push: KiroraPushOptions? = nil,
        requireTrackingConsent: Bool = false,
        trackSessions: Bool = true,
        trackAppLifecycle: Bool = false,
        tokenTimeout: Double = 30,
        apiUrl: String = "https://api.test.kirora.io",
        beforeSend: (@Sendable (BeforeSendEvent) throws -> BeforeSendEvent?)? = nil,
        options configure: (inout KiroraOptions) -> Void = { _ in }
    ) -> Kirora {
        kirora.current?.destroy()
        let clock = self.clock
        let directory = self.directory
        var environment = KiroraEnvironment(
            transport: server, store: store, refusals: refusals,
            eventsFile: { namespace in
                PersistentFile(url: directory.appendingPathComponent("events-\(fileSafe(namespace)).json"), onError: { _ in })
            },
            lifecycle: lifecycle, pushPlatform: self.push, tokens: tokens, deviceInfo: deviceInfo,
            timing: timing, tokenTimeout: tokenTimeout, now: { clock.now }, installPushIntegration: { _ in }
        )
        environment.logoutWait = logoutWait
        environment.streams = server
        environment.inAppPresenter = inAppPresenter
        environment.inAppTiming = inAppTiming
        environment.inAppScene = inAppScene
        environment.inAppFiles = KiroraEnvironment.inAppFiles(in: directory, onError: { _ in })
        var options = KiroraOptions(
            clientKey: clientKey, fetchUserToken: fetchUserToken,
            onAuthenticationFailed: onAuthenticationFailed, push: push,
            requireTrackingConsent: requireTrackingConsent, trackSessions: trackSessions,
            trackAppLifecycle: trackAppLifecycle, logLevel: .none, apiUrl: apiUrl,
            beforeSend: beforeSend
        )
        configure(&options)
        let client = Kirora(options: options, environment: environment)
        kirora.withLock { $0 = client }
        return client
    }
}

/// Waits up to `seconds` for `condition`, for work the SDK does in the background.
func eventually(_ seconds: Double = 10, _ condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if await condition() { return true }
        await sleep(seconds: 0.01)
    }
    return await condition()
}

/// Lets background work that should *not* happen have its chance to.
func settle(_ seconds: Double = 0.15) async {
    await sleep(seconds: seconds)
}

/// What a failing `fetchUserToken` throws in tests.
struct TokenServerDown: Error {}

/// The tests' `apiUrl`, which push reports must be on.
let testApiBase = URL(string: "https://api.test.kirora.io")!

/// What Kirora answers for an event it recorded (`TrackedEvent`).
let recordedEvent: JSONValue = .object([
    "id": .string("00000000-0000-4000-8000-000000000000"),
    "occurredAt": .string("2026-11-17T00:00:00.000Z"),
    "expiresAt": .string("2027-11-17T00:00:00.000Z"),
])

/// Draws nothing: notes what it was asked to show, and closes each as the test says.
final class FakePresenter: InAppPresenter, @unchecked Sendable {
    private let state = Locked<(shown: [InAppMessage], open: [String: CheckedContinuation<InAppPresentation, Never>], removed: [String])>(([], [:], []))
    private let showings = Locked<[String: InAppShowing]>([:])

    var shown: [InAppMessage] { state.current.shown }
    var shownIds: [String] { shown.map(\.messageId) }
    var removed: [String] { state.current.removed }
    var onScreen: [String] { Array(state.current.open.keys) }
    func showing(_ messageId: String) -> InAppShowing? { showings.current[messageId] }

    func present(_ message: InAppMessage, _ showing: InAppShowing) async -> InAppPresentation {
        showings.withLock { $0[message.messageId] = showing }
        return await withCheckedContinuation { continuation in
            state.withLock { state in
                state.shown.append(message)
                state.open[message.messageId] = continuation
            }
        }
    }

    func remove(_ messageId: String, _ how: InAppPresentation) async {
        state.withLock { state in
            state.removed.append(messageId)
            return state.open.removeValue(forKey: messageId)
        }?.resume(returning: how)
    }

    /// Reports as the message on screen would.
    func report(_ messageId: String, _ type: InAppReport.Kind, revision: Int = 1, ownEntry: Bool = false, componentId: String? = nil) {
        var report = NewInAppReport(messageId: messageId, revision: revision, type: type, displayId: "d1")
        report.ownEntry = ownEntry
        report.componentId = componentId
        if type == .answered { report.stepId = "s1" }
        if type == .answered || type == .completed { report.answers = ["q": .string("yes")] }
        showings.current[messageId]?.report(report)
    }

    /// The elements a tour scrolled to as it went on, and what happens while it does.
    let scrolledTo = Locked<[String]>([])
    let whileScrolling = Locked<(@Sendable () async -> Void)?>(nil)
    func bringIntoView(_ elementId: String) async {
        scrolledTo.withLock { $0.append(elementId) }
        await whileScrolling.current?()
    }

    /// How often it was told the app's light or dark choice changed.
    let colorSchemeChanges = Locked(0)
    func colorSchemeChanged() async { colorSchemeChanges.withLock { $0 += 1 } }

    let inboxOpened = Locked(0)
    func openInbox(_ client: Kirora) async { if !Task.isCancelled { inboxOpened.withLock { $0 += 1 } } }
    func closeInbox() async { inboxOpened.withLock { $0 = max(0, $0 - 1) } }

    /// The message on screen leaves it.
    func end(_ messageId: String, _ how: InAppPresentation = .closed) {
        state.withLock { $0.open.removeValue(forKey: messageId) }?.resume(returning: how)
    }
}

/// An on-screen delivery (format 4.2) with what the SDK reads before drawing it.
func inAppDelivery(
    _ messageId: String, revision: Int = 1, dispatchId: String = "campaign_1", priority: Int = 200_000_000_000,
    mode: String = "modal", position: String? = nil, expiresAt: String = "2027-02-01T00:00:00.000Z",
    display extra: [String: JSONValue] = [:], root: JSONValue? = nil, fields: [String: JSONValue] = [:]
) -> JSONValue {
    var display: [String: JSONValue] = ["mode": .string(mode)]
    if let position { display["position"] = .string(position) } else if mode == "banner" { display["position"] = .string("top") }
    if mode == "inline" { display["placementId"] = .string("home") }
    if mode == "tooltip" { display["elementId"] = .string("save") }
    display.merge(extra) { $1 }
    var delivery: [String: JSONValue] = [
        "format": .string("1.0"), "messageId": .string(messageId), "dispatchId": .string(dispatchId),
        "revision": .int(Int64(revision)), "priority": .int(Int64(priority)), "expiresAt": .string(expiresAt),
        "language": .string("en"), "direction": .string("ltr"),
        "display": .object(display),
        "theme": testTheme,
        "steps": .array([.object(["id": .string("s1"), "root": root ?? .object(["type": .string("text"), "id": .string("t"), "text": .string("Hi")])])]),
    ]
    delivery.merge(fields) { $1 }
    return .object(delivery)
}

/// A theme with the colours every message needs.
let testTheme: JSONValue = .object(["colors": .object([
    "background": .object(["light": .string("#FFFFFF"), "dark": .string("#111111")]),
    "text": .object(["light": .string("#111111"), "dark": .string("#FFFFFF")]),
    "accent": .object(["light": .string("#3355FF"), "dark": .string("#88AAFF")]),
    "buttonText": .object(["light": .string("#FFFFFF"), "dark": .string("#000000")]),
])])

/// `connected`, as Kirora sends it first on every stream.
func connectedEvent(streamId: String = "stream_1", unchanged: Bool = false, unreadCount: Int = 0, serverTime: String = "2027-01-01T00:00:00.000Z") -> JSONValue {
    .object([
        "streamId": .string(streamId), "serverTime": .string(serverTime), "unchanged": .bool(unchanged),
        "unreadCount": .int(Int64(unreadCount)),
    ])
}

/// A `fetchUserToken` that answers for each of `users` in turn, `delay` seconds after it's asked.
func tokensInTurn(_ users: [String], delay: Double) -> @Sendable () async throws -> String? {
    let next = Locked(users)
    return {
        if delay > 0 { await sleep(seconds: delay) }
        return userToken(next.withLock { $0.removeFirst() })
    }
}
