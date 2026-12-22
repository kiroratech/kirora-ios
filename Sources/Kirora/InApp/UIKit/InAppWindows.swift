#if canImport(UIKit) && !os(watchOS)
import UIKit

/// Hides one of the SDK's windows. If it was the key window (a text field in a message,
/// say), the app's own window in its scene becomes key again, so the keyboard and
/// shortcuts go back to the app.
@MainActor
func retire(_ window: UIWindow?) {
    guard let window, !window.isHidden else { return }
    let wasKey = window.isKeyWindow
    window.isHidden = true
    if wasKey { makeAppWindowKey(near: window) }
}

/// If `window`, one of the SDK's, is the key window, the app's own beside it becomes key.
@MainActor
func giveBackKey(from window: UIWindow?) {
    if let window, window.isKeyWindow { makeAppWindowKey(near: window) }
}

@MainActor
private func makeAppWindowKey(near window: UIWindow) {
    appWindows(near: window).first { $0 !== window && !$0.isHidden && $0.windowLevel == .normal }?.makeKey()
}

/// The windows in `window`'s scene; in an app with no scenes, its app delegate's window.
@MainActor
func appWindows(near window: UIWindow?) -> [UIWindow] {
    if let scene = window?.windowScene { return scene.windows }
    return (UIApplication.shared.delegate?.window ?? nil).map { [$0] } ?? []
}

/// The app's scene in the foreground, to draw a message's window in.
@MainActor
func activeWindowScene() -> UIWindowScene? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    // With several windows open, the one the user is using: it has the key window.
    let active = scenes.filter { $0.activationState == .foregroundActive }
    return active.first { $0.windows.contains { $0.isKeyWindow && !($0 is InAppWindow) } }
        ?? active.first
        ?? scenes.first { $0.activationState == .foregroundInactive }
}

/// A window over the app's, which lets touches through outside the message when it should:
/// a banner, or a tooltip without a cover.
final class InAppWindow: UIWindow {
    /// The last one to become the key window; it may not be any more.
    private(set) static weak var lastKey: InAppWindow?

    override func becomeKey() {
        super.becomeKey()
        Self.lastKey = self
    }

    /// One in the scene the user is using. An app with no scenes at all gets one the
    /// screen's size, as Braze and Customer.io do; nil when it isn't in the foreground.
    static func overApp() -> InAppWindow? {
        if let scene = activeWindowScene() { return InAppWindow(windowScene: scene) }
        guard UIApplication.shared.connectedScenes.isEmpty, UIApplication.shared.applicationState == .active else { return nil }
        return InAppWindow(frame: UIScreen.main.bounds)
    }

    /// Shows `root` in it, `above` levels over the app's own window. A `modal` one hides the
    /// app's from VoiceOver, which would read both.
    func show(_ root: InAppRootController, above: CGFloat, modal: Bool) {
        accessibilityViewIsModal = modal
        windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + above)
        rootViewController = root
        isHidden = false
    }

    /// Touches outside the message are the app's: a banner's, or a tooltip's without a cover.
    var passesTouches = false
    /// Told of a touch that starts outside the message, which the app gets all the same.
    var onOutsideTouch: () -> Void = {}
    /// While nothing of the message is on screen (its documents are loading, or its element
    /// scrolled away), every touch is the app's.
    var isWaiting: () -> Bool = { false }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if isWaiting() { return nil }
        let hit = super.hitTest(point, with: event)
        guard passesTouches, hit === rootViewController?.view else { return hit }
        // After the touch has gone to the app: closing the message changes the windows.
        if event?.type == .touches { DispatchQueue.main.async { [weak self] in self?.onOutsideTouch() } }
        return nil
    }
}

/// The root of a message's window: clear, following the app's look, and passing on
/// VoiceOver's escape gesture.
final class InAppRootController: UIViewController {
    var onEscape: () -> Bool = { false }

    override func loadView() {
        let view = EscapableView()
        view.backgroundColor = .clear
        view.onEscape = { [weak self] in self?.onEscape() ?? false }
        self.view = view
    }

    /// The app's screen under the message: the top of its own window in this scene, so
    /// the status bar and the rotations allowed stay as the app has them.
    private var appScreen: UIViewController? {
        let windows = appWindows(near: view.window).filter { !($0 is InAppWindow) && !$0.isHidden }
        return (windows.first { $0.isKeyWindow } ?? windows.first)?.rootViewController?.topmost
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        var screen = appScreen
        while let child = screen?.childForStatusBarStyle { screen = child }
        return screen?.preferredStatusBarStyle ?? .default
    }

    override var prefersStatusBarHidden: Bool {
        var screen = appScreen
        while let child = screen?.childForStatusBarHidden { screen = child }
        return screen?.prefersStatusBarHidden ?? false
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        appScreen?.supportedInterfaceOrientations ?? super.supportedInterfaceOrientations
    }
}

private final class EscapableView: UIView {
    var onEscape: () -> Bool = { false }
    override func accessibilityPerformEscape() -> Bool { onEscape() }
}

/// Calls `body` on the main thread at each `name` notification from `object`, or from any.
/// The observer it answers is for `removeObserver`.
func onNotification(_ name: Notification.Name, from object: Any? = nil, _ body: @escaping @MainActor @Sendable () -> Void) -> NSObjectProtocol {
    NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { _ in
        MainActor.assumeIsolated { body() }
    }
}

extension UIView {
    /// How much of the view can be seen, 0 to 1.
    var visibleShare: Double {
        let area = Double(bounds.width * bounds.height)
        guard area > 0, let shown = visibleFrame else { return 0 }
        return Double(shown.width * shown.height) / area
    }

    /// The part of the view that can be seen, in its window's coordinates: nil when it, or
    /// a view it's in, is hidden or transparent, or it isn't in a window. Each view it's
    /// in that clips (a scroll view does), and the window, cut it down.
    var visibleFrame: CGRect? {
        guard let window else { return nil }
        var visible = bounds
        var current: UIView = self
        while true {
            if current.isHidden || current.alpha < 0.01 { return nil }
            guard let parent = current.superview else { return visible }
            visible = current.convert(visible, to: parent)
            if parent.clipsToBounds || parent === window {
                visible = visible.intersection(parent.bounds)
                if visible.isNull { visible = .zero }
            }
            current = parent
        }
    }
}
#endif
