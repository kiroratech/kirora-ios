import CoreGraphics
import Foundation

/// What a display does in the app: the actions that reach beyond the message (format 9).
/// The SDK's client in the app, a fake in tests. Called on the main thread.
@MainActor
protocol InAppActions: AnyObject, Sendable {
    /// Opens `url` if its scheme is allowed (format 17.3): the app's `handleDeepLink`
    /// first, then a wrapper's, then the system. Refused when it may not be opened, so the
    /// actions after it don't run.
    func open(_ url: String) -> LinkResult
    /// Records an event through the SDK's queue (format 9.5); it never makes a message
    /// ready (format 4.5).
    func track(_ name: String, _ properties: [String: JSONValue])
    /// Asks for push permission, and records marketing consent only if `marketingConsent`
    /// and granted (format 9.7). Returns once the prompt has closed.
    func requestPushPermission(marketingConsent: Bool) async
    /// The app's `handleInAppAction`: false when the app has none (format 9.10).
    func perform(_ action: KiroraInAppAction) -> Bool
    func copy(_ text: String)
    /// The store's own rating prompt, which may show nothing.
    func requestReview()
}

/// Where a link opened: in the app (taken by `handleDeepLink`, or one of the app's own), or
/// in the browser or another app. `asking` while a wrapper's handler decides: the message
/// goes on meanwhile, and the task answers whether it opened in the app.
enum LinkResult: Sendable, Equatable {
    case inApp, elsewhere, refused
    case asking(Task<Bool, Never>)

    /// Whether it opened in the app, once that's known.
    var isInApp: Bool {
        get async {
            if case .asking(let answer) = self { return await answer.value }
            return self == .inApp
        }
    }
}

/// What a display draws: UIKit in the app, a fake in tests.
@MainActor
protocol InAppDrawing: AnyObject {
    /// Draws another of the message's steps; `back` when returning to an earlier one.
    func showStep(_ stepId: String, back: Bool)
    /// Shows what holds the current step back, and moves focus to the first (format 10.2).
    /// Each by its question's key.
    func showProblems(_ problems: [(key: String, message: String)])
}

/// Where a message was left, to go on from: one with steps on their own screens
/// (correction 17), or an inline message or banner that left the screen part way through
/// (correction 22).
struct InAppResume: Sendable, Equatable, Codable {
    var path: [String]
    var displayId: String
    var locked: Int
    var completed: Bool
    var entries: [String: Entry]
    /// It had been reported displayed: one left sooner still can be.
    var displayed = true
    /// It ended for the visit: a tour's step whose element never came.
    var ended = false
    /// For an inline message or banner that left part way through: it comes back as the same
    /// display, with no Confirm. In memory only, never saved.
    var pausedDisplay: PausedDisplay?

    /// What else of a display goes on when its message comes back.
    struct PausedDisplay: Sendable, Equatable {
        /// The message's revision: a newer one starts again.
        let revision: Int
        let tabs: [Int: Int]
        let videosReported: Set<String>
        let htmlTracks: Int
        /// The step it was left on had been shown, and so reported viewed.
        let isStepShown: Bool
        /// What was left before the message, and that step, close by themselves.
        let messageTimeLeft: Double?
        let stepTimeLeft: Double?
    }

    /// Without ``pausedDisplay``.
    private enum CodingKeys: String, CodingKey {
        case path, displayId, locked, completed, entries, displayed, ended
    }

    /// A tour ended for the visit.
    static func ended(displayId: String) -> InAppResume {
        InAppResume(path: [], displayId: displayId, locked: 0, completed: false, entries: [:], ended: true)
    }

    /// Whether `message` still has every step on its path: a newer revision may not. An
    /// ended one always does. A paused display goes on only at its own revision.
    func fits(_ message: InAppMessage) -> Bool {
        if let pausedDisplay, pausedDisplay.revision != message.revision { return false }
        return path.allSatisfy { message.step($0) != nil }
    }
}

private extension Action {
    /// It closes the message, for good or to show another.
    var endsMessage: Bool { self == .dismiss || self == .showMessage }
}

private extension InAppMessage {
    /// What `entries` hold for the questions and options this revision still has.
    func stillAsked(_ entries: [String: Entry]) -> [String: Entry] {
        var kept: [String: Entry] = [:]
        func keepText(_ id: String) {
            if case .text? = entries[id] { kept[id] = entries[id] }
        }
        for question in steps.flatMap(\.root.questions) {
            let id = question.key
            switch (question, entries[id]) {
            case (.choice(let picker), .chosen(let chosen)?):
                let offered = chosen.filter { value in picker.options.contains { $0.value == value } }
                if !offered.isEmpty { kept[id] = .chosen(offered) }
            case (.checkbox, .ticked?): kept[id] = entries[id]
            case (.text, _): keepText(id)
            default: break
            }
            switch question {
            case .choice(let picker): picker.options.forEach { if let other = $0.other { keepText(other.questionId) } }
            case .text: keepText(countryKey(id))
            case .checkbox: break
            }
        }
        return kept
    }
}

/// Timings for one display; shorter in tests.
struct DisplayTiming: Sendable {
    /// A message counts as displayed after a continuous second in view (format 15.2).
    var displayedAfter: Double = 1
    /// As a message opens (correction 26), and after a change of step (format 14.8), taps
    /// are ignored this long.
    var settle: Double = 0.3
    /// How long a tour's step waits for its element, and how often it looks (correction 17).
    var elementWait: Double = 5
    var elementPoll: Double = 0.25
}

extension InAppDisplay.Hooks {
    init(
        _ showing: InAppShowing, gone: @escaping (InAppPresentation) -> Void, elementPresent: @escaping (String) -> Bool
    ) {
        self.init(
            actions: showing.actions, report: showing.report, gone: gone, followOn: showing.followOn,
            fits: showing.fits, elementPresent: elementPresent, keep: showing.keep,
            displayedBefore: showing.displayedBefore, noteDisplayed: showing.noteDisplayed,
            resume: showing.resume, expiresAt: showing.expiresAt, scene: showing.scene
        )
    }
}

/// Whether enough of a message is in view to count as displayed (format 15.2): at least half
/// of it, or as much as fills half the screen's height, which is all that one more than
/// twice as tall as the screen can show. `shown` is the part of `size` that can be seen.
func enoughInView(_ shown: CGSize, of size: CGSize, screenHeight: CGFloat) -> Bool {
    let area = size.width * size.height
    guard area > 0, shown.width > 0, shown.height > 0 else { return false }
    return shown.width * shown.height >= area / 2 || (screenHeight > 0 && shown.height >= screenHeight / 2)
}

/// One display of a message: its steps, its actions, and the reports and timers that
/// belong to it (format 9, 12, 14.6 and 15.2). Ported from the web SDK's `Display`.
@MainActor
final class InAppDisplay {
    /// What the display needs from the SDK.
    struct Hooks {
        var actions: InAppActions
        /// Makes a report for this message, and tells the app's listeners.
        var report: (NewInAppReport) -> Void
        /// The display is gone, and how: called once, to take the message off screen.
        var gone: (InAppPresentation) -> Void
        /// Asks Kirora for the message `componentId`'s `showMessage` action shows.
        var followOn: (String) -> Void
        /// Whether step `stepId` may show on the current screen.
        var fits: (String) -> Bool = { _ in true }
        /// Whether a tooltip's element is on screen for step `stepId`, scrolled to if need be.
        var elementPresent: (String) -> Bool = { _ in true }
        /// Keeps where it is, to go on from (``InAppResume``).
        var keep: (InAppResume) -> Void = { _ in }
        /// Already reported displayed this visit: a banner or inline message (format 15.2).
        var displayedBefore = false
        /// `displayed` was reported.
        var noteDisplayed: () -> Void = {}
        var resume: InAppResume?
        /// When the message expires, by this device's clock.
        var expiresAt: Date = .distantFuture
        /// Says when the app moves to another screen (`trackScreenView`).
        var scene: InAppScene?
    }

    let message: InAppMessage
    private var hooks: Hooks
    private let timing: DisplayTiming
    private weak var drawing: InAppDrawing?

    let displayId: String
    /// The steps the contact has taken, ending with the current one (format 9.3).
    private(set) var path: [String]
    /// The step on screen: the one before, while a tour's next waits for its element.
    private(set) var shownStepId: String
    /// What the contact entered, by its question's key: kept to draw a control again
    /// (format 10.1).
    private(set) var entries: [String: Entry] = [:]
    /// The panel each tabs shows, by its index, when not the first.
    private var tabs: [Int: Int] = [:]
    /// The contact has entered something: the message no longer closes by itself.
    var entered: Bool { !entries.isEmpty }
    /// Steps at the start of the path the contact can't go back to, after submit (9.4).
    private var locked = 0
    private var completed = false
    private(set) var displayed: Bool
    private var inView = false
    /// On screen: drawn, and its html documents loaded, if it has any.
    private var revealed = false
    /// The app is in the foreground.
    private var visible = true
    /// A finger or the focus is inside the message: autoDismiss waits.
    private var holding = false
    /// The system's push prompts open: autoDismiss waits, so the actions after one still run.
    private var openPushPrompts = 0
    private(set) var isGone = false
    /// Taps before this are ignored (format 14.8).
    private var settledAt = Date.distantPast
    private var takesTaps: Bool { !isGone && Date() >= settledAt }
    /// The contact's taps and swipes before this were meant for what was on screen before
    /// the message, and are ignored (correction 26).
    private var openingEndsAt = Date.distantPast
    var isOpening: Bool { Date() < openingEndsAt }
    /// Whether a tap on something with actions runs them now.
    var canRunTappedActions: Bool { takesTaps && !isOpening }
    /// The step it opened on, until its `stepViewed` is reported: with `displayed`, so a message
    /// nobody saw counts neither (format 15.2).
    private var openingStep: String?
    /// Seconds left before it closes by itself: the display's, and the current step's own,
    /// which goes first (correction 25).
    private var messageTimeLeft: Double?
    private var stepTimeLeft: Double?
    /// When the countdown last started, by the device's uptime, which a clock change doesn't move.
    private var countdownStartedAt: Double?
    private var displayedTimer: Task<Void, Never>?
    private var countdownTimer: Task<Void, Never>?
    private var expiryTimer: Task<Void, Never>?
    private var elementTimer: Task<Void, Never>?
    /// It goes on from a ``InAppResume/PausedDisplay``.
    private let isResumedDisplay: Bool
    /// A tour's step whose element never came: kept as ended for the visit.
    private var endedForVisit = false
    /// The next step belongs to another screen: the message goes back to waiting once the
    /// actions with it have run.
    private var leavingScreen = false
    /// The next step isn't shown yet: a tour's waits for its element, or it belongs to another
    /// screen. The step before, whose answers were sent, takes nothing more meanwhile.
    var isBetweenSteps: Bool { elementTimer != nil || leavingScreen }
    /// It's on its way to closing by itself, for tests.
    var isCountingDown: Bool { countdownStartedAt != nil }

    init(_ message: InAppMessage, hooks: Hooks, timing: DisplayTiming = DisplayTiming()) {
        self.message = message
        self.hooks = hooks
        self.timing = timing
        // Only a place it still has: a newer revision may have lost the steps.
        let left = hooks.resume.flatMap { !$0.ended && $0.fits(message) ? $0 : nil }
        path = left?.path ?? [message.steps[0].id]
        shownStepId = path[path.count - 1]
        displayId = left?.displayId ?? newId()
        locked = left?.locked ?? 0
        completed = left?.completed ?? false
        entries = left.map { message.stillAsked($0.entries) } ?? [:]
        displayed = hooks.displayedBefore || left?.displayed == true
        // A banner or inline message shown again in the visit counts no second view.
        let paused = left?.pausedDisplay
        isResumedDisplay = paused != nil
        let isStepCounted = left?.displayed == true ? paused?.isStepShown == true : displayed
        openingStep = isStepCounted ? nil : path[path.count - 1]
        messageTimeLeft = message.display.autoDismiss
        stepTimeLeft = message.step(path[path.count - 1])?.autoDismiss
        if let paused {
            tabs = paused.tabs
            videosReported = paused.videosReported
            htmlTracks = paused.htmlTracks
            messageTimeLeft = paused.messageTimeLeft
            if paused.isStepShown { stepTimeLeft = paused.stepTimeLeft }
        }
        if let scene = hooks.scene {
            stopWatchingScreen = scene.observe { [weak self] in
                DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.screenChanged() } }
            }
        }
    }

    deinit { stopWatchingScreen() }

    /// Starts the display once `drawing` has drawn the current step.
    func start(_ drawing: InAppDrawing) {
        self.drawing = drawing
        openingEndsAt = Date().addingTimeInterval(timing.settle)
        if displayed { reportOpeningStep() }
        waitForExpiry()
        if endsAtStart { dismiss(reason: "autoDismiss") }
    }

    /// Closes it when it expires. The time is read again on waking, and as the app comes
    /// back: a wait stops while the device sleeps, and is a week at most.
    private func waitForExpiry() {
        expiryTimer?.cancel()
        expiryTimer = nil
        guard !isGone else { return }
        let left = hooks.expiresAt.timeIntervalSinceNow
        if left <= 0 {
            // Not once the contact has entered something: it stays until it closes (14.6).
            if !entered { remove(.closed) }
            return
        }
        expiryTimer = Task { [weak self] in
            await sleep(seconds: left)
            guard !Task.isCancelled else { return }
            self?.waitForExpiry()
        }
    }

    /// Stops hearing the app's screen change.
    private var stopWatchingScreen: @Sendable () -> Void = {}

    var stepId: String { path[path.count - 1] }

    /// What the contact entered under `key`, to draw it again.
    func entry(_ key: String) -> Entry? { entries[key] }

    /// The panel the tabs at `index` show (format 6.18): the first until the contact picks
    /// another. Kept for this display only, so Back to the step finds it as it was.
    func tab(_ index: Int) -> Int { tabs[index] ?? 0 }

    /// Step `stepId`'s questions asked now: on its tabs, only those of the panel showing.
    func questions(_ stepId: String) -> [Question] {
        message.step(stepId)?.root.questions(showing: tab) ?? []
    }

    // MARK: - Told by the drawing

    /// The contact changed an entry.
    func entered(_ key: String, _ entry: Entry) {
        guard !isBetweenSteps else { return }
        entries[key] = entry
        countDown()
    }

    /// Enough of it to count as displayed came into view, or left it: see `enoughInView`.
    func inView(_ inView: Bool) {
        // Checked twice a second: only a change restarts the one-second wait.
        guard inView != self.inView || !revealed else { return }
        self.inView = inView
        revealed = true
        visibilityChanged()
    }

    /// The app went to the background or came back.
    func appVisible(_ visible: Bool) {
        guard visible != self.visible else { return }
        self.visible = visible
        if visible, drawing != nil { waitForExpiry() }
        guard !isGone else { return }
        visibilityChanged()
    }

    /// The contact picked panel `panel` of the tabs at `index`. Not an entry: the message
    /// still closes by itself, and nothing of it is kept past this display.
    func showTab(_ index: Int, _ panel: Int) {
        guard !isBetweenSteps else { return }
        tabs[index] = panel
    }

    /// A finger or the focus went into the message, or left it: for autoDismiss.
    func hold(_ inside: Bool) {
        holding = inside
        countDown()
    }

    /// The close control or a swipe.
    func close() {
        guard !isOpening else { return }
        dismiss()
    }

    /// A tap outside the message closes a tooltip always (format 5.5), and another when it's
    /// set to; never one the contact has entered something in (14.6).
    func tappedOutside() {
        guard drawing != nil, !isOpening, !entered, message.display.mode == .tooltip || message.display.dismissOnOutsideTap else { return }
        dismiss()
    }

    /// The system's back (VoiceOver's escape on iOS, Back on Android): in a modal,
    /// fullscreen message or tooltip, the step before, keeping its answers, as the
    /// message's own back does; on its first step, or in a banner or inline message, it
    /// closes, as dismissed. Answers whether it did either.
    func systemBack() -> Bool {
        guard !isGone else { return false }
        if message.display.mode.takesFocus, canGoBack {
            run([.back][...], ActionsResult())
            return true
        }
        // A tooltip has no close control, but always closes, as on the web.
        guard message.display.closable || message.display.mode == .tooltip else { return false }
        dismiss()
        return true
    }

    /// A component or span with `actions` was tapped.
    func activate(_ componentId: String, _ actions: [Action]) {
        activate(componentId, actions, byContact: true)
    }

    /// A choice that sends the answers at once was made: like a tap, it counts as
    /// displayed (format 15.2).
    func submitOnChoose() {
        guard canRunTappedActions else { return }
        sendDisplayed()
        run([.submit][...], ActionsResult())
    }

    func imageFailed() {
        guard !isGone else { return }
        report(.failed, reason: "imageFailed")
    }

    /// A video first played, or first reached its end, in this display (format 15.2): once
    /// each, also when it plays again, loops, or its step is drawn again.
    func video(_ componentId: String, started: Bool) {
        guard videosReported.insert("\(started) \(componentId)").inserted else { return }
        report(started ? .videoStarted : .videoCompleted, stepId: shownStepId, componentId: componentId)
    }

    private var videosReported: Set<String> = []

    func videoFailed(_ componentId: String) {
        guard !isGone, videosReported.insert("failed \(componentId)").inserted else { return }
        report(.failed, reason: "videoFailed")
    }

    /// A countdown that closes the message reached zero. Before the message shows (one
    /// already at zero, its documents still loading), it closes as it shows.
    func countdownEnded() {
        guard drawing != nil else { endsAtStart = true; return }
        guard !isBetweenSteps else { return }
        dismiss(reason: "autoDismiss")
    }
    private var endsAtStart = false

    /// An html document of the first step didn't load in time: never shown, and never
    /// tried again (format 17.4).
    func htmlFailed() {
        reportFailed("htmlFailed")
        remove(.closed)
    }

    /// An html document asked for `raw` (format 17.4): checked as one from the message.
    /// A link opens, and a click is reported, only for the contact's own tap.
    /// At most 10 `track` actions per display, the rest ignored, as on the web.
    func htmlAction(_ componentId: String, _ raw: JSONValue, tapped: Bool) {
        guard let action = htmlAction(raw) else { return }
        if case .openUrl = action, !tapped { return }
        if case .track = action {
            guard htmlTracks < 10 else { return }
            htmlTracks += 1
        }
        activate(componentId, [action], byContact: tapped)
    }

    /// The `track` actions custom HTML has run in this display.
    private var htmlTracks = 0

    /// The app moved to another screen: on one its rules don't cover, the message goes back
    /// to waiting, to show again on one they do. Not a modal or fullscreen message the
    /// contact has entered something in (format 14.6), as on the web.
    func screenChanged() {
        // While a push prompt is open, the actions after it are still to run: looked at after.
        guard !isGone, openPushPrompts == 0, !hooks.fits(stepId) else { return }
        if entered, message.display.mode.interrupts { return }
        remove(.putBack)
    }

    /// Takes the message off screen without the contact closing it. `closed`: for good.
    func remove(_ outcome: InAppPresentation) {
        guard !isGone else { return }
        // Put back: where it was, with what was entered since the step began, so it goes on
        // from there.
        if outcome == .putBack { keepPlace(isLeavingScreen: true) } else { sendAnswered() }
        isGone = true
        for timer in [displayedTimer, countdownTimer, expiryTimer, elementTimer] { timer?.cancel() }
        stopWatchingScreen()
        hooks.gone(outcome)
    }

    /// A message with steps on their own screens keeps where it is, to go on from there; so
    /// does an inline message or banner with something entered or past its first step, in
    /// memory only and only as it leaves the screen; a tour whose element never came, that
    /// it ended for the visit.
    private func keepPlace(isLeavingScreen: Bool) {
        if endedForVisit {
            hooks.keep(.ended(displayId: displayId))
        } else if message.steps.contains(where: { $0.screens != nil }) {
            hooks.keep(place)
        } else if isLeavingScreen, message.display.mode.displayedOncePerVisit, entered || path.count > 1 || isResumedDisplay {
            pauseCountDown()
            var place = place
            place.pausedDisplay = .init(
                revision: message.revision, tabs: tabs, videosReported: videosReported, htmlTracks: htmlTracks,
                isStepShown: shownStepId == stepId, messageTimeLeft: messageTimeLeft, stepTimeLeft: stepTimeLeft
            )
            hooks.keep(place)
        }
    }

    /// Where it is now, with what was entered.
    private var place: InAppResume {
        InAppResume(path: path, displayId: displayId, locked: locked, completed: completed, entries: entries, displayed: displayed)
    }

    /// There's a step before this one the contact may go back to.
    private var canGoBack: Bool { path.count - 2 >= locked }

    // MARK: - Reports

    private func report(
        _ type: InAppReport.Kind, stepId: String? = nil, componentId: String? = nil,
        answers: [String: JSONValue]? = nil, reason: String? = nil, own: Bool = false
    ) {
        hooks.report(NewInAppReport(
            messageId: message.messageId, revision: message.revision, type: type,
            displayId: displayId, stepId: stepId, componentId: componentId, answers: answers,
            reason: reason, ownEntry: own
        ))
    }

    /// `failed` has no `displayId` (format 15.1).
    private func reportFailed(_ reason: String) {
        hooks.report(NewInAppReport(messageId: message.messageId, revision: message.revision, type: .failed, reason: reason))
    }

    /// At most once a display; closing or tapping sooner still counts (format 15.2).
    private func sendDisplayed() {
        displayedTimer?.cancel()
        guard !displayed else { return }
        displayed = true
        report(.displayed)
        hooks.noteDisplayed()
        reportOpeningStep()
    }

    private func reportOpeningStep() {
        guard let stepId = openingStep else { return }
        openingStep = nil
        report(.stepViewed, stepId: stepId)
    }

    /// A continuous second in view, in the foreground, for `displayed`.
    private func visibilityChanged() {
        displayedTimer?.cancel()
        if !displayed, visible, inView {
            let wait = timing.displayedAfter
            displayedTimer = Task { [weak self] in
                await sleep(seconds: wait)
                guard !Task.isCancelled else { return }
                self?.sendDisplayed()
            }
        }
        countDown()
    }

    /// Runs autoDismiss's countdown once the message is on screen, in the foreground and
    /// with nothing holding it (format 5.2). Something entered stops the display's, not a
    /// step's own.
    private func countDown() {
        pauseCountDown()
        guard let left = stepTimeLeft ?? (entered ? nil : messageTimeLeft), !isGone, revealed, visible, !holding, openPushPrompts == 0, !isBetweenSteps else { return }
        countdownStartedAt = uptime()
        countdownTimer = Task { [weak self] in
            await sleep(seconds: max(left, 0))
            guard !Task.isCancelled else { return }
            self?.dismiss(reason: "autoDismiss")
        }
    }

    /// Stops the countdown, keeping what's left of the one running.
    private func pauseCountDown() {
        countdownTimer?.cancel()
        guard let since = countdownStartedAt else { return }
        countdownStartedAt = nil
        let spent = uptime() - since
        if let left = stepTimeLeft { stepTimeLeft = left - spent } else { messageTimeLeft = messageTimeLeft.map { $0 - spent } }
    }

    /// The contact closed it, or it closed by itself: it counts as displayed (15.2).
    private func dismiss(reason: String? = nil) {
        guard !isGone else { return }
        sendDisplayed()
        // Closing by itself once the response completed ends it as answered (correction 25).
        let answered = reason != nil && completed
        report(.dismissed, reason: answered ? "completed" : reason, own: answered)
        remove(.closed)
    }

    // MARK: - Actions

    /// What the rest of a list of actions does once it has run.
    private struct ActionsResult {
        var dismiss = false
        /// A submit ran, so the response completes once nothing more is asked.
        var submitted = false
        var componentId: String?
        /// It closes to show another message.
        var followOn = false
        /// It closes until Kirora shows it again, after this many seconds.
        var snooze: Double?
    }

    /// Runs `actions` in order, stopping at one that fails or is held back (format 9.1);
    /// after a submit that went through, one that fails is skipped (correction 23). A
    /// click is reported only for the contact's own tap (format 17.4).
    private func activate(_ componentId: String, _ actions: [Action], byContact: Bool) {
        // What an html document does by itself as it loads isn't a tap.
        guard byContact ? canRunTappedActions : takesTaps else { return }
        let onlyDismiss = actions == [.dismiss]
        if onlyDismiss || byContact {
            sendDisplayed()
            if onlyDismiss {
                report(.dismissed)
            } else {
                let saves = actions.contains { if case .setAttribute = $0 { return true } else { return false } }
                report(.clicked, stepId: stepId, componentId: componentId, own: saves)
            }
        }
        var after = ActionsResult()
        after.componentId = componentId
        run(actions[...], after)
    }

    /// Runs `actions` in turn. A push prompt holds the rest until it closes (format 9.7);
    /// they then run if the message is still open.
    private func run(_ actions: ArraySlice<Action>, _ start: ActionsResult) {
        var after = start
        let app = hooks.actions
        for (index, action) in zip(actions.indices, actions) {
            switch action {
            case .requestPushPermission(let marketing):
                let rest = actions[(index + 1)...]
                // Submitted and about to end: complete now, as the message may close, or the
                // app be closed, before the prompt is answered. As on the web.
                if after.submitted, after.dismiss || after.followOn || rest.contains(where: \.endsMessage) {
                    complete(nil)
                }
                openPushPrompts += 1
                countDown()
                Task { [weak self] in
                    await app.requestPushPermission(marketingConsent: marketing)
                    guard let self, !self.isGone else { return }
                    self.openPushPrompts -= 1
                    self.run(rest, after)
                    self.screenChanged()
                    self.countDown()
                }
                return
            case .openUrl(let address, let answers):
                let url = link(address, adding: answers.compactMap { answer in
                    chosen(answer.questionId).map { (answer.name, $0) }
                })
                // Only https and the app's schemes; it opens in its turn, so the app's own
                // handler can move before a later dismiss.
                guard app.open(url) != .refused || after.submitted else { return finish(after) }
            case .track(let name, let properties):
                app.track(name, properties)
            case .copyText(let text):
                app.copy(text)
            case .requestReview:
                app.requestReview()
            case .performAction(let name, let value, let questionId):
                let request = KiroraInAppAction(
                    action: name, value: questionId.flatMap(chosen) ?? value, messageId: message.messageId, dispatchId: message.dispatchId
                )
                guard app.perform(request) || after.submitted else { return finish(after) }
            case .goToStep:
                guard stepAnswered() else { return finish(after) }
                let to = target(action)
                if after.submitted { complete(to) }
                goTo(to)
            case .submit:
                guard stepAnswered() else { return finish(after) }
                after.submitted = true
                // A later step change, dismiss or next message in the same list says where it goes;
                // without one, the step's `next`, or the following one; after the last, the end.
                let rest = actions[(index + 1)...]
                let decides = rest.contains { if case .goToStep = $0 { return true }; return $0.endsMessage }
                if !decides {
                    let at = message.steps.firstIndex { $0.id == stepId } ?? 0
                    let to = message.steps[at].next ?? (at + 1 < message.steps.count ? message.steps[at + 1].id : nil)
                    if let to {
                        complete(to)
                        goTo(to)
                    } else {
                        after.dismiss = true
                    }
                }
            case .back:
                if canGoBack {
                    sendAnswered()
                    path.removeLast()
                    stepChanged(back: true)
                }
            case .dismiss:
                after.dismiss = true
            case .snooze(let seconds):
                after.snooze = seconds
            case .showMessage:
                after.followOn = true
            case .complete:
                complete(nil, now: true)
            case .setAttribute:
                // Kirora saves it when the click is reported (format 9.9).
                break
            }
            if isGone { return }
        }
        finish(after)
    }

    private func finish(_ after: ActionsResult) {
        guard !isGone else { return }
        if let snooze = after.snooze {
            // Its click tells Kirora; this counts it apart from a close.
            report(.dismissed, reason: "snoozed")
            remove(.snoozed(snooze))
        } else if after.dismiss || after.followOn {
            if after.submitted {
                complete(nil)
                // Its click alone doesn't close it for Kirora: an answer may have been missing.
                report(.dismissed, reason: "completed", own: true)
            }
            remove(.closed)
            if after.followOn, let componentId = after.componentId { hooks.followOn(componentId) }
        } else if leavingScreen {
            remove(.putBack)
        }
    }

    /// After a submit, on the way to step `to` (nil: the end): the response completes, with
    /// every step's answers, once nothing more is asked. `now`: a `complete` action, which
    /// completes it wherever it is.
    private func complete(_ to: String?, now: Bool = false) {
        guard !completed, now || questions(to ?? "").isEmpty else { return }
        completed = true
        locked = path.count
        report(.completed, answers: answers())
    }

    /// Where `action` goes: its first branch whose condition holds, or its own step.
    private func target(_ action: Action) -> String {
        guard case .goToStep(let stepId, let branches) = action else { return self.stepId }
        let answers = answers()
        return branches.first { $0.when.holds(answers) }?.stepId ?? stepId
    }

    /// Goes to `stepId`: back along the path if it's on it, otherwise on (format 9.3).
    private func goTo(_ to: String) {
        let index = path.firstIndex(of: to)
        // Not to the current step, or to one before a submit (format 9.4).
        if index == path.count - 1 { return }
        if let index, index < locked { return }
        sendAnswered()
        if let index {
            path.removeSubrange((index + 1)...)
        } else {
            path.append(to)
        }
        stepChanged(back: index != nil)
    }

    // MARK: - Answers

    /// The answers that count, from the steps on the path (format 10.1).
    func answers(of stepIds: [String]? = nil) -> [String: JSONValue] {
        var answers: [String: JSONValue] = [:]
        for stepId in stepIds ?? path {
            for question in questions(stepId) {
                guard case .answer(let answer) = outcome(question) else { continue }
                answers[question.questionId] = answer
                // An "Other" option's words, under their own id, while it's chosen.
                if case .choice(let picker) = question {
                    let chosen: [JSONValue]
                    if case .array(let values) = answer { chosen = values } else { chosen = [answer] }
                    if let other = picker.options.first(where: { $0.other != nil && chosen.contains($0.value.json) })?.other,
                       case .text(let words)? = entries[other.questionId] {
                        let trimmed = words.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { answers[other.questionId] = .string(trimmed) }
                    }
                }
            }
        }
        return answers
    }

    /// The option chosen in `questionId`, as text, to pass on (correction 25): only for a
    /// choice of one, whatever custom HTML asks for, never what was typed.
    private func chosen(_ questionId: String) -> String? {
        let question = path.lazy.flatMap { self.questions($0) }.first { $0.questionId == questionId }
        guard case .choice(let picker)? = question, !picker.multiple,
              case .chosen(let values)? = entries[picker.info.key] else { return nil }
        return values.first?.text
    }

    /// The country a phone field's picker shows: the one chosen, or its default.
    func country(for field: TextField) -> TextField.Country? {
        guard let countries = field.countries else { return nil }
        let key = countryKey(field.info.questionId)
        if case .text(let letters)? = entries[key], let chosen = countries.first(where: { $0.letters == letters }) {
            return chosen
        }
        return countries.first { $0.letters == field.defaultCountry } ?? countries.first
    }

    func outcome(_ question: Question) -> Outcome {
        var country: TextField.Country?
        if case .text(let field) = question { country = self.country(for: field) }
        return question.outcome(entries[question.key], language: message.language, country: country)
    }

    /// The current step's answers, as the contact leaves it or it closes (format 15.2).
    private func sendAnswered() {
        // Nobody has seen the next step yet, and the answers of the step before went as it
        // was left.
        if isBetweenSteps { return }
        // A step the response was completed on: its answers went with it.
        if completed, path.count <= locked { return }
        let answers = answers(of: [stepId])
        if !answers.isEmpty { report(.answered, stepId: stepId, answers: answers) }
    }

    /// Whether the current step can be left by goToStep or submit: if not, the controls in
    /// the way show why (format 10.2).
    private func stepAnswered() -> Bool {
        let problems = questions(stepId).compactMap { question -> (key: String, message: String)? in
            question.problem(outcome(question)).map { (question.key, $0) }
        }
        if !problems.isEmpty { drawing?.showProblems(problems) }
        return problems.isEmpty
    }

    // MARK: - Steps

    private func stepChanged(back: Bool) {
        keepPlace(isLeavingScreen: false)
        elementTimer?.cancel()
        elementTimer = nil
        settledAt = .distantFuture
        // On another screen: back to waiting, to go on from here on one of the step's, once
        // the actions with this one have run, such as a snooze.
        leavingScreen = !hooks.fits(stepId)
        if leavingScreen { return }
        // A tour's step waits for its element, taps ignored meanwhile; one that doesn't come
        // ends the message for the visit (correction 17).
        let stepId = self.stepId
        if showIfPresent(stepId, back: back) { return }
        let started = Date()
        let poll = timing.elementPoll, wait = timing.elementWait
        elementTimer = Task { [weak self] in
            while !Task.isCancelled {
                await sleep(seconds: poll)
                guard !Task.isCancelled, let self, !self.isGone else { return }
                if self.showIfPresent(stepId, back: back) { return }
                if Date().timeIntervalSince(started) >= wait {
                    self.report(.failed, stepId: stepId, reason: "elementMissing")
                    self.endedForVisit = true
                    self.remove(.putBack)
                    return
                }
            }
        }
        // It doesn't close by itself meanwhile.
        countDown()
    }

    private func showIfPresent(_ stepId: String, back: Bool) -> Bool {
        guard hooks.elementPresent(stepId) else { return false }
        elementTimer = nil
        shownStepId = stepId
        drawing?.showStep(stepId, back: back)
        // The step's own time starts as it shows; without one, the display's goes on.
        pauseCountDown()
        stepTimeLeft = message.step(stepId)?.autoDismiss
        countDown()
        settledAt = Date().addingTimeInterval(timing.settle)
        report(.stepViewed, stepId: stepId)
        return true
    }

    /// An action an html document asked for, checked as the format allows it there:
    /// `openUrl`, `back`, `goToStep` to one of the message's steps, `track` and `dismiss`.
    private func htmlAction(_ raw: JSONValue) -> Action? {
        guard case .object(let json) = raw, let type = json["type"]?.stringValue else { return nil }
        switch type {
        case "openUrl":
            guard let url = formatText(json["url"], 1...2048) else { return nil }
            guard let raw = json["answerParameters"] else { return .openUrl(url) }
            return AnswerParameter.list(raw).map { .openUrl(url, answers: $0) }
        case "back": return .back
        case "dismiss": return .dismiss
        case "goToStep":
            guard let stepId = formatId(json["stepId"]), message.step(stepId) != nil else { return nil }
            return .goToStep(stepId: stepId, branches: [])
        case "track":
            guard let name = formatText(json["name"], 1...100) else { return nil }
            var properties: [String: JSONValue] = [:]
            if case .object(let given)? = json["properties"] {
                guard given.count <= 20, given.values.allSatisfy(\.isScalar) else { return nil }
                properties = given
            }
            return .track(name: name, properties: properties)
        default:
            // submit, and anything else, is refused.
            return nil
        }
    }
}

/// The key a phone field's chosen country is kept under, beside its number.
func countryKey(_ questionId: String) -> String { "\(questionId)#country" }

/// What a message runs in the app with `performAction` (format 9.10), for
/// ``KiroraOptions/handleInAppAction``.
public struct KiroraInAppAction: Sendable, Equatable {
    /// The name agreed with the app's developer, such as `openChat`.
    public let action: String
    /// The detail passed with it, if the message gave one.
    public let value: String?
    public let messageId: String
    public let dispatchId: String

    public init(action: String, value: String?, messageId: String, dispatchId: String) {
        self.action = action
        self.value = value
        self.messageId = messageId
        self.dispatchId = dispatchId
    }
}
