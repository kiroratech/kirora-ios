#if canImport(UIKit) && !os(watchOS)
import UIKit

/// The user's inbox, to place in a screen or tab of your own: the same list as the SDK's
/// panel, with its "Mark all as read", options on each message, older messages as the user
/// scrolls, pull to refresh, and ``KiroraOptions/inboxTheme``. It fills the size you give
/// it, and has no title or close button, since the screen is yours. It's empty while nobody
/// is signed in or in-app messages are off. SwiftUI: ``KiroraInbox``.
public final class KiroraInboxView: UIView {
    private let list = InboxPanelController(nil, embedded: true)
    private let bar = UIView()
    private let rule = UIView()

    public init() {
        super.init(frame: .zero)
        let button = list.readAllButton
        for view in [button, rule] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(view)
        }
        let stack = UIStackView(arrangedSubviews: [bar, list.view])
        stack.axis = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: bar.topAnchor), button.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            button.trailingAnchor.constraint(equalTo: bar.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            button.leadingAnchor.constraint(greaterThanOrEqualTo: bar.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            rule.leadingAnchor.constraint(equalTo: bar.leadingAnchor), rule.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            rule.bottomAnchor.constraint(equalTo: bar.bottomAnchor), rule.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
            // Below the app's bar; the list itself scrolls under a tab bar.
            stack.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        // No title drawn, as the screen has its own, but VoiceOver says whose list it is.
        accessibilityContainerType = .semanticGroup
        list.onChange = { [weak self] in self?.refresh() }
        refresh()
        NotificationCenter.default.addObserver(self, selector: #selector(clientChanged), name: inAppClientChanged, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Posted on the thread the client is made on.
    @objc private nonisolated func clientChanged() {
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.listen() } }
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        // A child of the screen it's on, so it presents its sheets and hears its traits.
        if window == nil {
            list.willMove(toParent: nil)
            list.removeFromParent()
        } else if list.parent == nil, let screen = superview?.nearestViewController {
            screen.addChild(list)
            list.didMove(toParent: screen)
        }
        listen()
    }

    /// Hears the client's inbox while on screen.
    private func listen() {
        // Off screen, it keeps what it shows for when it's back.
        if window == nil { list.stopListening() } else { list.listen(to: inAppClient.value) }
    }

    /// Nothing at all without an inbox; otherwise the list, and "Mark all as read" above it
    /// while something is unread.
    private func refresh() {
        let off = list.status == .off
        subviews.forEach { $0.isHidden = off }
        accessibilityLabel = off ? nil : list.words(.title)
        bar.isHidden = !list.hasUnread
        rule.backgroundColor = list.colors.line
        // Not behind the app's own bar, whose words may not show on it.
        bar.backgroundColor = list.colors.background
        overrideUserInterfaceStyle = list.overrideUserInterfaceStyle
    }
}

extension UIResponder {
    /// The view controller this is in, or is.
    var nearestViewController: UIViewController? {
        (self as? UIViewController) ?? next?.nearestViewController
    }
}
#endif

#if canImport(SwiftUI) && canImport(UIKit) && !os(watchOS)
import SwiftUI

/// The user's inbox in a screen of your own, in SwiftUI: see ``KiroraInboxView``.
public struct KiroraInbox: UIViewRepresentable {
    public init() {}

    public func makeUIView(context: Context) -> KiroraInboxView { KiroraInboxView() }
    public func updateUIView(_ view: KiroraInboxView, context: Context) {}
}
#endif
