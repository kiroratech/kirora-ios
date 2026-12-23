#if canImport(UIKit) && !os(watchOS)
import UIKit

/// The SDK's inbox panel in a window of its own over the app's: one at a time.
@MainActor
final class InboxPanelWindow {
    private static var current: InboxPanelWindow?

    private let window: InAppWindow
    private let panel: InboxPanelController
    private weak var client: Kirora?
    private var sceneClosed: NSObjectProtocol?
    private var isClosing = false

    static func open(_ client: Kirora) {
        guard let window = InAppWindow.overApp() else { return }
        if let current {
            guard current.isClosing || current.window.windowScene !== window.windowScene else { return }
            // Still sliding away, perhaps the last user's: it goes at once. Or open in another
            // of the app's windows (iPad, Mac): it moves to this one.
            current.ended()
        }
        current = InboxPanelWindow(client, window)
    }

    static func close() {
        current?.close()
    }

    private init(_ client: Kirora, _ window: InAppWindow) {
        self.client = client
        self.window = window
        panel = InboxPanelController(client)
        let root = InAppRootController()
        window.show(root, above: 2, modal: true)
        panel.close = { [weak self] in self?.close() }
        client.inApp?.post(.inboxOpen(true))
        // Its window closed: over, or in-app messages would wait for the inbox for good.
        if let scene = window.windowScene {
            sceneClosed = onNotification(UIScene.didDisconnectNotification, from: scene) { [weak self] in self?.ended() }
        }
        let navigation = InboxNavigationController(rootViewController: panel)
        navigation.modalPresentationStyle = .fullScreen
        root.present(navigation, animated: true)
    }

    private func close() {
        guard let root = window.rootViewController, root.presentedViewController != nil else { return ended() }
        isClosing = true
        root.dismiss(animated: true) { self.ended() }
    }

    private func ended() {
        guard Self.current === self else { return }
        Self.current = nil
        if let sceneClosed { NotificationCenter.default.removeObserver(sceneClosed) }
        client?.inApp?.post(.inboxOpen(false))
        panel.stopListening()
        retire(window)
    }
}

/// The panel's bar and list, which turn only as the app's own screen does.
private final class InboxNavigationController: UINavigationController {
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        presentingViewController?.supportedInterfaceOrientations ?? super.supportedInterfaceOrientations
    }
}
#endif
