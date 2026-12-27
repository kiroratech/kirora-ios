import Foundation

/// Draws in-app messages: UIKit in the app, a fake in tests. The SDK holds no stream
/// without one.
protocol InAppPresenter: Sendable {
    /// Draws `message`, reporting what the contact sees and does through `showing`, and
    /// returns once it's off screen.
    func present(_ message: InAppMessage, _ showing: InAppShowing) async -> InAppPresentation
    /// Takes `messageId` off screen at once: `closed` for good, with the answers on its step
    /// sent, when it was recalled; `putBack`, reporting nothing, when the user signed out. Its
    /// `present` then returns.
    func remove(_ messageId: String, _ how: InAppPresentation) async
    /// Scrolls to the element a tour goes on from, if it isn't on screen.
    func bringIntoView(_ elementId: String) async
    /// The app's ``InAppShowing/colorScheme`` changed: messages on screen take it.
    func colorSchemeChanged() async
    /// Opens the SDK's inbox panel for `client`, or closes it.
    func openInbox(_ client: Kirora) async
    func closeInbox() async
}

/// What a message on screen needs from the SDK while it's drawn.
struct InAppShowing: Sendable {
    /// What its actions do in the app.
    let actions: InAppActions
    /// Makes a report, and tells the app's listeners.
    let report: @Sendable (NewInAppReport) -> Void
    /// Asks Kirora for the message a `showMessage` action on `componentId` shows.
    let followOn: @Sendable (String) -> Void
    /// Already reported displayed this visit: a banner or inline message (format 15.2).
    let displayedBefore: Bool
    let noteDisplayed: @Sendable () -> Void
    /// Where a message of steps on their own screens was left.
    let resume: InAppResume?
    let keep: @Sendable (InAppResume) -> Void
    /// When it expires, by this device's clock.
    let expiresAt: Date
    let scene: InAppScene
    /// Whether the step with this id may show on the screen the app is on now: the
    /// controller's rule, so the two never differ.
    var fits: @Sendable (String) -> Bool = { _ in true }
    /// The app's light or dark choice now.
    var colorScheme: @Sendable () -> KiroraColorScheme = { .system }
    /// Set when the message is to go, before ``InAppPresenter/remove(_:_:)``: one not drawn
    /// yet, which `remove` can't find, never is.
    var removed = Locked<InAppPresentation?>(nil)
}

/// How a message left the screen.
enum InAppPresentation: Sendable, Equatable {
    /// Closed for good: not shown again before it expires (format 14.6).
    case closed
    /// Snoozed for this many seconds: the SDK keeps it back until then.
    case snoozed(Double)
    /// Taken off screen without being closed: it may show again.
    case putBack
    /// It couldn't be drawn: tried again later, and later each time.
    case failed
}
