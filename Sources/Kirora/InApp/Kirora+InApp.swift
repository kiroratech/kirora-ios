import Foundation

/// In-app messages and the inbox, for ``KiroraOptions/inApp``. On by default, following
/// the workspace's setting.
public struct KiroraInAppOptions: Sendable, Equatable {
    /// `false` turns in-app messages and the inbox off in this app: no stream, nothing shown.
    public var enabled: Bool
    /// Starts with messages paused, so nothing covers a splash screen, until
    /// ``Kirora/resumeInApp()``. Messages still arrive; none is shown.
    public var startPaused: Bool

    public init(enabled: Bool = true, startPaused: Bool = false) {
        self.enabled = enabled
        self.startPaused = startPaused
    }

    /// In-app messages off in this app.
    public static let off = KiroraInAppOptions(enabled: false)
}

/// Light or dark mode, for ``KiroraOptions/colorScheme`` and ``KiroraInboxTheme/mode``.
public enum KiroraColorScheme: String, Sendable, Equatable {
    /// As the device is set, or the app's `Info.plist`. Something drawn in the app's own
    /// screen (an inline message, the inbox list or button) follows that screen.
    case system
    case light
    case dark
}

/// What happened to an in-app message, for ``Kirora/addInAppListener(_:)``. Never the
/// answers or the content.
public struct KiroraInAppEvent: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        /// It counted as seen: a second on screen, or a tap sooner.
        case shown
        case clicked
        /// The user closed it, or it closed by itself.
        case dismissed
        /// It couldn't be shown: ``KiroraInAppEvent/reason`` says why.
        case failed
    }

    public let kind: Kind
    public let messageId: String
    public let dispatchId: String
    /// The button or link tapped, for ``Kind/clicked``, if it has an id.
    public let componentId: String?
    /// For ``Kind/failed``: `invalid`, `htmlFailed` or `unsupported`.
    public let reason: String?
    /// Keys and words the message carries for the app's own code; empty when it has none.
    public let extras: [String: String]
}

/// An inbox message (format 5.6), as ``Kirora/getInboxMessages()`` gives it. An app
/// drawing its own list must show the whole title and body.
public struct KiroraInboxMessage: Sendable, Equatable, Identifiable {
    public struct Button: Sendable, Equatable {
        public let title: String
        public let url: String
    }

    public var id: String { messageId }
    public let messageId: String
    public let dispatchId: String
    public let title: String
    public let body: String?
    /// A small square image beside the title.
    public let iconUrl: String?
    /// A wide picture under the words.
    public let imageUrl: String?
    /// Where tapping the message goes. Nil when it has no link, or its link may not be
    /// opened here (``KiroraOptions/linkSchemes``).
    public let actionUrl: String?
    /// One or two, or nil. They end before the first whose link may not be opened here
    /// (``KiroraOptions/linkSchemes``).
    public let buttons: [Button]?
    public let sentAt: Date
    public let read: Bool
    /// Offer Delete only when this is true.
    public let deletable: Bool
    /// The icon's colour and the fill behind it, for the SDK's own panel.
    var iconColor: String?
    var iconBackgroundColor: String?
    /// How the panel lays it out and writes its time.
    var rightToLeft = false
    var language = "en"
}

/// Which of an inbox message's buttons, for ``Kirora/openInboxMessage(_:button:)``.
public enum KiroraInboxButtonType: String, Sendable, Equatable {
    case primary
    case secondary

    /// Its place in the message's buttons.
    var index: Int { self == .primary ? 0 : 1 }
}

/// How Kirora's inbox button and panel look, over the workspace's theme and inbox
/// settings: what's set here wins, and what's left out keeps them. It changes only the
/// inbox, never in-app messages. Give it as ``KiroraOptions/inboxTheme``, or later with
/// ``Kirora/setInboxTheme(_:)``. An invalid value is left out, with an error logged, and
/// the rest still apply.
public struct KiroraInboxTheme: Sendable, Equatable {
    /// A hex colour (`#rgb`, `#rrggbb` or `#rrggbbaa`) for both modes, or one for each.
    /// A string literal is one for both.
    public struct Color: Sendable, Equatable, ExpressibleByStringLiteral {
        public var light: String
        public var dark: String

        public init(_ hex: String) {
            self.init(light: hex, dark: hex)
        }

        public init(light: String, dark: String) {
            self.light = light
            self.dark = dark
        }

        public init(stringLiteral hex: String) {
            self.init(hex)
        }
    }

    public enum Shadow: String, Sendable, Equatable {
        case none, small, large
    }

    /// Any of the theme's colour names, such as `background`, `text`, `accent`,
    /// `buttonText`, `mutedText` or `error`.
    public var colors: [String: Color]
    /// A font the app bundles, by its name, such as `"Inter"`.
    public var fontFamily: String?
    /// In points, 12 to 20: the size body text is drawn at before the user's text size.
    public var baseFontSize: Int?
    /// In points, 0 to 64. The panel fills the screen on iPhone and iPad, so for now it has
    /// no corners for this to round.
    public var borderRadius: Int?
    /// The panel fills the screen on iPhone and iPad, so for now nothing in it is raised.
    public var shadow: Shadow?
    /// Light or dark mode for the inbox alone. `nil`, the default, follows
    /// ``KiroraOptions/colorScheme``; any other value wins over it, `system` included.
    public var mode: KiroraColorScheme?

    public init(
        colors: [String: Color] = [:], fontFamily: String? = nil, baseFontSize: Int? = nil,
        borderRadius: Int? = nil, shadow: Shadow? = nil, mode: KiroraColorScheme? = nil
    ) {
        self.colors = colors
        self.fontFamily = fontFamily
        self.baseFontSize = baseFontSize
        self.borderRadius = borderRadius
        self.shadow = shadow
        self.mode = mode
    }
}

/// The inbox as ``Kirora/addInboxListener(_:)`` gives it.
public struct KiroraInboxState: Sendable, Equatable {
    /// Counts every unread message, including older ones not loaded yet.
    public let unreadCount: Int
    /// Newest first.
    public let messages: [KiroraInboxMessage]
    /// Older messages exist than these: ``Kirora/fetchNextInboxPage()`` loads them.
    public let hasMore: Bool

    init(unreadCount: Int, messages: [KiroraInboxMessage], hasMore: Bool = false) {
        self.unreadCount = unreadCount
        self.messages = messages
        self.hasMore = hasMore
    }
}

extension Kirora {
    /// Pauses in-app messages, for a screen where nothing should interrupt, such as
    /// checkout. Nothing new shows; a message already on screen stays, and messages keep
    /// arriving and their delays counting. The inbox works as usual. A restart ends a
    /// pause unless the app starts paused (``KiroraInAppOptions/startPaused``).
    public func pauseInApp() {
        inApp?.post(.pause)
    }

    /// Shows what's ready, after ``pauseInApp()`` or ``KiroraInAppOptions/startPaused``.
    public func resumeInApp() {
        inApp?.post(.resume)
    }

    /// Shows a live campaign's message to the signed-in user now, skipping its audience,
    /// screens, frequency and repeats: for a help link, or a support agent. Only a campaign
    /// set to show on demand; Kirora refuses others. It waits up to 10 seconds for someone
    /// to be signed in and for the connection to Kirora. Nothing happens if either is still
    /// missing then, or while in-app messages are off or paused.
    ///
    /// - Throws: ``KiroraApiError`` with Kirora's refusal (404 for a campaign that isn't
    ///   live or not set to show on demand), or ``KiroraError`` when Kirora couldn't be reached.
    public func showMessage(_ campaignId: String) async throws {
        guard let inApp else { return }
        // After what was asked before it, as the user it leaves signed in: a sign-in under
        // way, then a pause, a resume or a logout. One limit for that and the stream.
        let deadline = uptime() + inApp.inApp.deps.timing.streamWait
        guard await settled(inApp) else { return }
        do {
            try await Identity.$callerHearsFailures.withValue(true) {
                try await inApp.inApp.showOnDemand(campaignId, by: deadline)
            }
        } catch {
            throw asKiroraError(error)
        }
    }

    /// Waits for what the app asked before: a sign-in under way, then the commands posted.
    /// False if the sign-in takes longer than `showMessage` waits.
    private func settled(_ inApp: InAppController) async -> Bool {
        let signedIn = await identity.arrived(within: inApp.inApp.deps.timing.streamWait)
        await inApp.run(.flush)
        return signedIn
    }

    /// Opens the SDK's inbox panel, as ``KiroraInboxButtonView`` does, for the app's own
    /// button. Nothing happens when nobody is signed in or in-app messages are off.
    public func openInbox() {
        guard let inApp else { return }
        openingInbox.withLock { opening in
            opening?.cancel()
            opening = Task {
                // After what was asked before it: just after identify(), its user's inbox.
                guard await settled(inApp), await inApp.inApp.hasInbox else { return }
                await inApp.inApp.deps.presenter.openInbox(self)
            }
        }
    }

    /// The inbox panel's "Try again".
    func retryInbox() {
        guard let inApp else { return }
        Task { await inApp.inApp.retryInbox() }
    }

    /// The SDK's panel pulled down.
    func refreshInbox() {
        guard let inApp else { return }
        Task { await inApp.inApp.refreshInbox() }
    }

    /// Replaces ``KiroraOptions/colorScheme``, such as when the app's own dark-mode switch
    /// is used. A message on screen and an open inbox change at once, and the user keeps
    /// their answers and their step. It isn't saved: set it again each time the app starts.
    public func setColorScheme(_ scheme: KiroraColorScheme) {
        guard inAppListeners.setColorScheme(scheme), let presenter = inApp?.inApp.deps.presenter else { return }
        Task { await presenter.colorSchemeChanged() }
    }

    /// Replaces ``KiroraOptions/inboxTheme``: the inbox button and an open panel are drawn
    /// again with it at once. `nil` goes back to the workspace's look. It never fails.
    public func setInboxTheme(_ theme: KiroraInboxTheme?) {
        inAppListeners.setTheme(theme)
    }

    /// Replaces ``KiroraOptions/language``, such as when the user picks another in the app's own
    /// menu: the inbox button and an open inbox take it at once. `nil`, or a value that isn't a
    /// language tag, goes back to the language iOS shows your app in. It isn't saved: set it
    /// again each time the app starts. It never fails.
    public func setLanguage(_ language: String?) {
        inAppListeners.setLanguage(language)
    }

    /// Closes the SDK's inbox panel, if it's open or an ``openInbox()`` is still waiting for
    /// a sign-in.
    public func closeInbox() {
        openingInbox.current?.cancel()
        guard let presenter = inApp?.inApp.deps.presenter else { return }
        Task { await presenter.closeInbox() }
    }

    /// Calls `listener` on the main thread with what happens to in-app messages: shown,
    /// clicked, dismissed and failed. It only hears: links go to
    /// ``KiroraOptions/handleDeepLink``, app actions to ``KiroraOptions/handleInAppAction``.
    @discardableResult
    public func addInAppListener(_ listener: @escaping @MainActor @Sendable (KiroraInAppEvent) -> Void) -> KiroraListenerRegistration {
        inAppListeners.addInApp(listener)
    }

    /// Stops a listener ``addInAppListener(_:)`` added, as its `remove()` does.
    public func removeInAppListener(_ registration: KiroraListenerRegistration) {
        registration.remove()
    }

    /// Calls `listener` on the main thread at once, and on every change, with the unread
    /// count and the messages: for a button's count, or the app's own list.
    @discardableResult
    public func addInboxListener(_ listener: @escaping @MainActor @Sendable (KiroraInboxState) -> Void) -> KiroraListenerRegistration {
        inAppListeners.addInbox(listener)
    }

    /// Stops a listener ``addInboxListener(_:)`` added, as its `remove()` does.
    public func removeInboxListener(_ registration: KiroraListenerRegistration) {
        registration.remove()
    }

    /// The inbox messages loaded so far, newest first: ``fetchNextInboxPage()`` loads older
    /// ones. Empty when nobody is signed in or in-app
    /// messages are off.
    public func getInboxMessages() -> [KiroraInboxMessage] {
        inAppListeners.inbox.messages
    }

    /// Read or unread, on every device of the user. The first read counts as the message's
    /// open. Changed here at once, and back if Kirora refuses.
    ///
    /// - Throws: ``KiroraError`` when there's no such message, nobody is signed in, or
    ///   Kirora didn't record it.
    public func markInboxMessageRead(_ messageId: String, read: Bool = true) async throws {
        try await beginMarkInboxMessageRead(messageId, read: read).value
    }

    /// Every message read, on every device of the user.
    public func markAllInboxMessagesRead() async throws {
        try await beginMarkAllInboxMessagesRead().value
    }

    /// Deletes it on every device of the user. Kirora refuses when the workspace doesn't
    /// allow deleting, or the message is transactional (``KiroraInboxMessage/deletable``).
    public func deleteInboxMessage(_ messageId: String) async throws {
        try await beginDeleteInboxMessage(messageId).value
    }

    /// Loads the next older messages, for your own list reaching its end: the inbox
    /// listener then hears them. The SDK's panel does this itself when scrolled to the
    /// bottom. Nothing happens when ``KiroraInboxState/hasMore`` is false. A second call
    /// while one is under way waits for it.
    ///
    /// - Throws: ``KiroraApiError`` with Kirora's refusal, or ``KiroraError`` when it
    ///   couldn't be reached.
    public func fetchNextInboxPage() async throws {
        guard inApp != nil else { return }
        do {
            _ = try await inboxCall { try await $0.fetchNextInboxPage() }
        } catch {
            throw asKiroraError(error)
        }
    }

    // The inbox changes, whose place in the order and user are fixed before these return: for
    // the methods above, the wrappers, and the SDK's panel (`fromPanel`).

    func beginMarkInboxMessageRead(_ messageId: String, read: Bool, fromPanel: Bool = false) -> Task<Void, Error> {
        beginInboxChange(fromPanel) { try await $0.markRead(messageId, read: read, as: $1) }
    }

    func beginMarkAllInboxMessagesRead(fromPanel: Bool = false) -> Task<Void, Error> {
        beginInboxChange(fromPanel) { try await $0.markAllRead(as: $1) }
    }

    func beginDeleteInboxMessage(_ messageId: String, fromPanel: Bool = false) -> Task<Void, Error> {
        beginInboxChange(fromPanel) { try await $0.deleteInboxMessage(messageId, as: $1) }
    }

    /// Makes a change, and ends as Kirora's answer to it does.
    private func beginInboxChange(
        _ fromPanel: Bool, _ make: @escaping @Sendable (InApp, String?) async throws -> Task<Void, Error>
    ) -> Task<Void, Error> {
        let making = makeInboxChange(fromPanel: fromPanel, make)
        return Task { try await making.value.value }
    }

    /// Runs `make`, given the user's subject, after the changes called before it. It ends once
    /// the change is made here, so the next needn't wait for Kirora's answer.
    private func makeInboxChange<Made: Sendable>(
        fromPanel: Bool, _ make: @escaping @Sendable (InApp, String?) async throws -> Made
    ) -> Task<Made, Error> {
        guard let inApp else { return Task { throw inAppOff } }
        let finding = identity.startFindingInboxUser(within: inApp.inApp.deps.timing.streamWait)
        return inboxChanges.start {
            let subject = try await finding.value?.subject
            await inApp.run(.flush)
            return try await Identity.$callerHearsFailures.withValue(!fromPanel) { try await make(inApp.inApp, subject) }
        }
    }

    /// Runs an inbox method the app called, which hears its failure; or, `fromPanel`, one the
    /// SDK's panel did, whose token failures the app hears from `onAuthenticationFailed`.
    func inboxCall<Answer: Sendable>(fromPanel: Bool = false, _ body: @Sendable (InApp) async throws -> Answer) async throws -> Answer {
        guard let inApp else { throw inAppOff }
        // After what was asked before it: just after identify(), its user's inbox.
        guard await settled(inApp) else { throw signInTooSlow }
        return try await Identity.$callerHearsFailures.withValue(!fromPanel) { try await body(inApp.inApp) }
    }

    /// Opens the message's link, or one of its buttons', as the SDK's panel does: it's
    /// marked read, the tap reported, and the link goes to ``KiroraOptions/handleDeepLink``
    /// first, then the system. For the app's own list.
    public func openInboxMessage(_ messageId: String, button: KiroraInboxButtonType? = nil) {
        beginOpeningInboxMessage(messageId, button: button)
    }

    /// The same, for the SDK's list. It marks the message read in its place among the inbox
    /// changes. The task answers whether its link opened in the app.
    @discardableResult
    func beginOpeningInboxMessage(_ messageId: String, button: KiroraInboxButtonType?) -> Task<Bool, Never> {
        let making = makeInboxChange(fromPanel: true) { try await $0.openInboxMessage(messageId, button: button?.index, as: $1) }
        return Task {
            guard let opening = try? await making.value else { return false }
            return await opening.value
        }
    }
}

private let inAppOff = KiroraError("in-app messages are off")
let signInTooSlow = KiroraError("the sign-in is taking too long; try again")

/// The app's in-app and inbox listeners, and the inbox as they last heard it.
final class InAppListeners: Sendable {
    private struct State {
        var inApp: [UUID: AppListener<KiroraInAppEvent>] = [:]
        var inbox: [UUID: AppListener<KiroraInboxState>] = [:]
        var latest = KiroraInboxState(unreadCount: 0, messages: [])
        /// The inbox settings and default theme, for the SDK's panel and button.
        var look: InboxLook?
        /// The app's `inboxTheme`, as checked, over `look`.
        var theme: CheckedInboxTheme?
        /// The app's `colorScheme`, for messages, and the inbox unless `theme` has a mode.
        var colorScheme = KiroraColorScheme.system
        /// The app's `language`, for the inbox's own words.
        var language: String?
        var status = InboxStatus.off
        var statusWatchers: [UUID: AppListener<InboxStatus>] = [:]
    }

    private let state = Locked(State())
    let linkSchemes: [String]
    private let log: Log

    init(linkSchemes: [String], log: Log = Log(level: .none)) {
        self.linkSchemes = linkSchemes
        self.log = log
    }

    var inbox: KiroraInboxState { state.current.latest }
    var status: InboxStatus { state.current.status }
    var colorScheme: KiroraColorScheme { state.current.colorScheme }
    /// The workspace's look with the app's theme, colour scheme and language, as the SDK's
    /// inbox draws it. Over the SDK's own until the workspace's arrives; nil with none.
    var look: InboxLook? {
        var (look, theme, scheme, language) = state.withLock { ($0.look, $0.theme, $0.colorScheme, $0.language) }
        look?.language = language
        guard theme != nil || scheme != .system else { return look }
        var shown = look ?? .own
        shown.colorScheme = scheme
        return theme.map(shown.with) ?? shown
    }

    /// `colorScheme` and `setColorScheme(_:)`: the button and an open panel hear it at once.
    /// False when it was that already.
    @discardableResult
    func setColorScheme(_ scheme: KiroraColorScheme) -> Bool {
        state.withLock { state in
            guard state.colorScheme != scheme else { return false }
            state.colorScheme = scheme
            // An inbox with a mode of its own looks the same.
            if state.theme?.mode == nil { state.inbox.values.forEach { $0.send(state.latest) } }
            return true
        }
    }

    /// `language` and `setLanguage(_:)`: the button and an open panel hear it at once. One that
    /// isn't a language tag counts as none, with an error logged.
    func setLanguage(_ language: String?) {
        let checked = language.flatMap { isLanguageTag($0) ? $0 : nil }
        if let language, checked == nil { log.error("language: \"\(language)\" isn't a language tag such as \"fr\" or \"pt-BR\", so it's ignored") }
        state.withLock { state in
            guard state.language != checked else { return }
            state.language = checked
            state.inbox.values.forEach { $0.send(state.latest) }
        }
    }

    /// `inboxTheme` and `setInboxTheme(_:)`: the button and an open panel hear it at once.
    func setTheme(_ theme: KiroraInboxTheme?) {
        let checked = theme.map { CheckedInboxTheme($0, log: log) }
        state.withLock { state in
            guard state.theme != checked else { return }
            state.theme = checked
            if let look = state.look, let checked { look.with(checked).warnIfFaint(log) }
            state.inbox.values.forEach { $0.send(state.latest) }
        }
    }

    /// Calls `listener` with the inbox's status at once and when it changes: for the SDK's
    /// own panel.
    func watchInboxStatus(_ listener: @escaping @MainActor @Sendable (InboxStatus) -> Void) -> KiroraListenerRegistration {
        let token = UUID()
        let listener = AppListener(listener)
        state.withLock { state in
            state.statusWatchers[token] = listener
            listener.send(state.status)
        }
        return registration(token, listener)
    }

    func inboxStatusChanged(_ status: InboxStatus) {
        state.withLock { state in
            state.status = status
            state.statusWatchers.values.forEach { $0.send(status) }
        }
    }

    func addInApp(_ listener: @escaping @MainActor @Sendable (KiroraInAppEvent) -> Void) -> KiroraListenerRegistration {
        let token = UUID()
        let listener = AppListener(listener)
        state.withLock { $0.inApp[token] = listener }
        return registration(token, listener)
    }

    func addInbox(_ listener: @escaping @MainActor @Sendable (KiroraInboxState) -> Void) -> KiroraListenerRegistration {
        let token = UUID()
        let listener = AppListener(listener)
        // At once, with the inbox as it is: under the lock, so before any change after it.
        state.withLock { state in
            state.inbox[token] = listener
            listener.send(state.latest)
        }
        return registration(token, listener)
    }

    private func registration<Value>(_ token: UUID, _ listener: AppListener<Value>) -> KiroraListenerRegistration {
        KiroraListenerRegistration { [weak self] in
            self?.state.withLock { state in
                state.inApp.removeValue(forKey: token)
                state.inbox.removeValue(forKey: token)
                state.statusWatchers.removeValue(forKey: token)
            }
            listener.stop()
        }
    }

    /// Tells the in-app listeners, on the main thread.
    func signal(_ event: KiroraInAppEvent) {
        state.withLock { state in state.inApp.values.forEach { $0.send(event) } }
    }

    /// The inbox changed: kept, and told to the inbox listeners on the main thread.
    func inboxChanged(_ entries: [InboxEntry], unreadCount: Int, hasMore: Bool, look: JSONValue?) {
        let schemes = linkSchemes
        let change = KiroraInboxState(unreadCount: unreadCount, messages: entries.map { $0.forApp(linkSchemes: schemes) }, hasMore: hasMore)
        let look = InboxLook(look)
        state.withLock { state in
            // A new look (the workspace's icon, colours, title) is told too, so an inbox
            // button drawn before it arrived takes it, even with no message changed.
            guard state.latest != change || state.look != look else { return }
            if state.look != look, let look, let theme = state.theme { look.with(theme).warnIfFaint(log) }
            state.look = look
            state.latest = change
            state.inbox.values.forEach { $0.send(change) }
        }
    }
}

extension InboxEntry {
    func forApp(linkSchemes: [String]) -> KiroraInboxMessage {
        // Up to the first that may not be opened, as on the web, so each keeps its place.
        let buttons = self.buttons.prefix { mayOpen($0.url, linkSchemes: linkSchemes) != nil }
        return KiroraInboxMessage(
            messageId: messageId, dispatchId: dispatchId, title: title, body: body,
            iconUrl: iconUrl, imageUrl: imageUrl,
            actionUrl: actionUrl.flatMap { mayOpen($0, linkSchemes: linkSchemes) == nil ? nil : $0 },
            buttons: buttons.isEmpty ? nil : buttons.map { KiroraInboxMessage.Button(title: $0.title, url: $0.url) },
            sentAt: sentAt, read: read, deletable: deletable,
            iconColor: iconColor, iconBackgroundColor: iconBackgroundColor,
            rightToLeft: direction == "rtl", language: language
        )
    }
}

/// Schemes a message's link never opens, even when the app lists them (format 17.3).
private let refusedSchemes: Set<String> = ["http", "javascript", "data", "file", "blob", "content", "intent", "vbscript"]

/// `link` as a URL if it may be opened: `https`, or a scheme the app listed in
/// ``KiroraOptions/linkSchemes``, and never one of the refused ones (format 17.3).
func mayOpen(_ link: String, linkSchemes: [String]) -> URL? {
    guard let url = lenientURL(link.trimmingCharacters(in: .whitespacesAndNewlines)),
          let scheme = url.scheme?.lowercased(), !refusedSchemes.contains(scheme)
    else { return nil }
    if scheme == "https" { return url.host?.isEmpty == false ? url : nil }
    return hasScheme(url, in: linkSchemes) ? url : nil
}

/// The client whose in-app messages the SDK's own views show: the latest one created with
/// in-app messages on, since the app's views are made without one.
let inAppClient = WeakBox<Kirora>()
/// Posted, on any thread, when ``inAppClient`` changes: an inbox button or list already on
/// screen starts listening to the new client.
let inAppClientChanged = Notification.Name("io.kirora.sdk.in-app-client-changed")

final class WeakBox<Value: AnyObject & Sendable>: Sendable {
    private let box = Locked(Weak<Value>())

    var value: Value? { box.current.value }
    func set(_ value: Value?) { box.withLock { $0.value = value } }
}

/// What a message's actions do in the app (format 9): the client's, through closures, so a
/// message on screen never keeps a destroyed client alive.
@MainActor
final class ClientInAppActions: InAppActions {
    struct Hooks: Sendable {
        var linkSchemes: [String]
        var handleDeepLink: (@MainActor @Sendable (URL) -> Bool)?
        var handleInAppAction: (@MainActor @Sendable (KiroraInAppAction) -> Void)?
        /// Records an event that never makes a message ready (format 4.5).
        var track: @Sendable (String, [String: JSONValue]) -> Void
        /// Asks for push permission; answers whether it was granted.
        var requestPush: @Sendable () async -> Bool
        /// Records the marketing consent of the user given, with their token.
        var recordMarketingConsent: @Sendable (SignedInUser) async -> Void
        /// Who is signed in now: consent is recorded only for whoever was when it was asked.
        var signedIn: @Sendable () -> SignedInUser?
        var log: Log
        /// The wrapper's link handler, if it has one now: asked after `handleDeepLink`.
        var wrapperDeepLink: @Sendable () -> (@Sendable (URL) async -> Bool)? = { nil }
        /// Opens a link no handler took; in the app, the system opens it. Answers
        /// whether it's one of the app's own, rather than the browser's or another app's.
        var openSystem: @MainActor @Sendable (URL) -> Bool = { _ in false }
        var copy: @MainActor @Sendable (String) -> Void = { _ in }
        var requestReview: @MainActor @Sendable () -> Void = {}
        /// Makes the app's own window key, before its code runs: it may present a screen from
        /// the key window, which must not be a message's or the inbox's, which may close.
        var giveBackKey: @MainActor @Sendable () -> Void = {}
    }

    private let hooks: Hooks

    nonisolated init(_ hooks: Hooks) {
        self.hooks = hooks
    }

    func open(_ link: String) -> LinkResult {
        guard let url = mayOpen(link, linkSchemes: hooks.linkSchemes) else {
            hooks.log.error("Link not opened: add its scheme to linkSchemes to allow it")
            return .refused
        }
        hooks.giveBackKey()
        if hooks.handleDeepLink?(url) == true { return .inApp }
        let openSystem = hooks.openSystem
        guard let wrapper = hooks.wrapperDeepLink() else { return openSystem(url) ? .inApp : .elsewhere }
        return .asking(Task { @MainActor in
            if await wrapperOpenedLink(url, askedOf: wrapper) { return true }
            return openSystem(url)
        })
    }

    func track(_ name: String, _ properties: [String: JSONValue]) {
        hooks.track(name, properties)
    }

    /// Asks for push permission. Granted, it records the marketing consent the button
    /// asks for, but only for the user who tapped it: the app may sign someone else in
    /// while the system's prompt is open.
    func requestPushPermission(marketingConsent: Bool) async {
        let promptedUser = hooks.signedIn()
        let granted = await hooks.requestPush()
        guard granted, marketingConsent, let promptedUser, hooks.signedIn()?.subject == promptedUser.subject else { return }
        await hooks.recordMarketingConsent(promptedUser)
    }

    func perform(_ action: KiroraInAppAction) -> Bool {
        guard let handle = hooks.handleInAppAction else {
            hooks.log.debug("In-app action \(action.action) not run: set handleInAppAction to run it")
            return false
        }
        hooks.giveBackKey()
        handle(action)
        return true
    }

    func copy(_ text: String) { hooks.copy(text) }

    func requestReview() { hooks.requestReview() }
}
