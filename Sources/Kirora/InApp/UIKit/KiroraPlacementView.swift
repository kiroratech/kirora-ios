#if canImport(UIKit) && !os(watchOS)
import ObjectiveC
import UIKit

/// Where an inline message goes in your screen (format 5.4): Kirora draws a message set
/// for `placementId` here while there is one, and the view is empty and takes no room
/// otherwise. Give it a width; its height follows the message. SwiftUI: ``KiroraPlacement``.
public final class KiroraPlacementView: UIView {
    /// The placement's id, as named in Kirora's dashboard.
    public var placementId: String {
        didSet {
            guard placementId != oldValue, window != nil else { return }
            // The message for the old id isn't this one's: it goes back to wait for its
            // own placement, as it does when its view leaves the screen.
            messageHost.subviews.forEach { $0.removeFromSuperview() }
            messageResized()
            InAppPlacements.left(oldValue, self)
            InAppPlacements.arrived(placementId, self)
        }
    }

    /// Called with the message's height at the view's width: at once when you set this, each
    /// time the height changes, and with 0 when the message leaves. For a wrapper, whose own
    /// layout sets the view's frame.
    @_spi(Wrapper) public var onHeightChange: (@MainActor @Sendable (CGFloat) -> Void)? {
        didSet {
            reportedHeight = nil
            tellHeight()
        }
    }
    private var reportedHeight: CGFloat?

    /// What a message is drawn in.
    let messageHost = UIView()

    public init(placementId: String) {
        self.placementId = placementId
        super.init(frame: .zero)
        addSubview(messageHost)
        pinEdges(messageHost, to: self)
        // No room while empty; the message's own height wins when there is one.
        let empty = heightAnchor.constraint(equalToConstant: 0)
        empty.priority = .defaultLow
        empty.isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            InAppPlacements.arrived(placementId, self)
        } else {
            InAppPlacements.left(placementId, self)
        }
    }

    public override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: height(at: bounds.width > 0 ? bounds.width : (superview?.bounds.width ?? 320)))
    }

    /// Its message's height at `width`; none when empty.
    func height(at width: CGFloat) -> CGFloat {
        guard !messageHost.subviews.isEmpty else { return 0 }
        return messageHost.fitted(width: width).height
    }

    private var lastHeight: CGFloat = 0

    public override func layoutSubviews() {
        super.layoutSubviews()
        // SwiftUI asks for the size: told again when the message's height changes.
        let height = intrinsicContentSize.height
        if height != lastHeight {
            lastHeight = height
            invalidateIntrinsicContentSize()
        }
        // Measured at the view's own width, whenever there's one to tell.
        tellHeight(height)
    }

    /// Its message became taller or shorter, or left.
    func messageResized() {
        invalidateIntrinsicContentSize()
        setNeedsLayout()
        // Off screen it isn't laid out again, and still has to say its message left.
        if messageHost.subviews.isEmpty { tellHeight() }
    }

    private func tellHeight(_ measured: CGFloat? = nil) {
        // Without a width of its own yet, a message has no height to tell.
        guard let onHeightChange, bounds.width > 0 || messageHost.subviews.isEmpty else { return }
        let height = measured ?? height(at: bounds.width)
        guard height != reportedHeight else { return }
        reportedHeight = height
        onHeightChange(height)
    }
}

/// The placements on screen, by id: the latest of each.
@MainActor
enum InAppPlacements {
    private static var views: [String: [Weak<KiroraPlacementView>]] = [:]

    static func view(_ placementId: String) -> KiroraPlacementView? {
        views[placementId]?.last { $0.value?.window != nil }?.value
    }

    static func arrived(_ placementId: String, _ view: KiroraPlacementView) {
        update(placementId, view, arrived: true)
    }

    static func left(_ placementId: String, _ view: KiroraPlacementView) {
        update(placementId, view, arrived: false)
    }

    /// Notes `view` arriving or leaving, and tells the scene how many are on screen now: a
    /// view moving between windows arrives twice, and one freed never says it left.
    private static func update(_ placementId: String, _ view: KiroraPlacementView, arrived: Bool) {
        var list = views[placementId] ?? []
        list.removeAll { $0.value == nil || $0.value === view }
        if arrived { list.append(Weak(view)) }
        views[placementId] = list.isEmpty ? nil : list
        InAppScene.shared.setPlacement(placementId, count: list.count)
    }
}

// MARK: - Tooltip elements

// Swift 5.9 (Xcode 15.0 to 15.2) has no nonisolated(unsafe), and doesn't need it.
#if compiler(>=5.10)
nonisolated(unsafe) private var elementIdKey: UInt8 = 0
#else
private var elementIdKey: UInt8 = 0
#endif

extension UIView {
    /// The id a tooltip points at (format 5.5), as named in Kirora's dashboard. A tooltip
    /// for it waits until the view is on screen. SwiftUI: `.kiroraElement("<id>")`.
    @MainActor
    public var kiroraElementId: String? {
        get { objc_getAssociatedObject(self, &elementIdKey) as? String }
        set {
            objc_setAssociatedObject(self, &elementIdKey, newValue, .OBJC_ASSOCIATION_COPY_NONATOMIC)
            InAppElements.mark(self, newValue)
        }
    }
}

/// The views marked as tooltip elements. Which are on screen is checked twice a second
/// while the app is active and a message waits for one, as a view can't say when it comes
/// and goes without being a subclass.
@MainActor
enum InAppElements {
    private static var marked: [(id: String, view: Weak<UIView>)] = []
    private static var timer: Timer?
    private static var watchingApp = false
    /// Read once, then kept by the notifications: at `willEnterForeground` the app still
    /// says it's in the background.
    private static var inBackground = false

    /// Elements scrolling didn't bring into view, each with the app's screen then: not tried
    /// again there until they're on screen, or a tour would be, again and again.
    private static var outOfReach: [String: String] = [:]
    private static var screen: String { InAppScene.shared.screen ?? "" }

    private static func couldNotReach(_ elementId: String) {
        // Gone with its screen meanwhile: it can be tried when it's back.
        guard attached(elementId) != nil else { return }
        outOfReach[elementId] = screen
        check()
    }

    static func view(_ elementId: String) -> UIView? {
        marked.last { $0.id == elementId && onScreen($0.view.value) }?.view.value
    }

    /// The view marked `elementId`, on screen or scrolled out of view: one in view first.
    static func attached(_ elementId: String) -> UIView? {
        view(elementId) ?? marked.last { $0.id == elementId && $0.view.value?.window != nil }?.view.value
    }

    static func mark(_ view: UIView, _ elementId: String?) {
        marked.removeAll { $0.view.value == nil || $0.view.value === view }
        if let elementId { marked.append((elementId, Weak(view))) }
        watchApp()
        check()
    }

    /// Tells the SDK which elements are on screen, and runs the timer while it has
    /// something to find: a view marked, a message waiting for an element, and the app not
    /// in the background.
    static func check() {
        marked.removeAll { $0.view.value == nil }
        for element in marked where onScreen(element.view.value) { outOfReach[element.id] = nil }
        let reachable = marked.filter { canReach($0.view.value) && outOfReach[$0.id] != screen }
        InAppScene.shared.setElements(Set(reachable.filter { onScreen($0.view.value) }.map(\.id)), reachable: Set(reachable.map(\.id)))
        syncTimer()
    }

    /// The elements a wrapper is scrolling to now.
    private static var scrolling: [String: Task<Void, Never>] = [:]

    /// Whether `elementId` is on screen, scrolling to it first if it's out of view, as on the
    /// web: a tour's next step may be further down. A wrapper is asked once, and scrolls in
    /// its own time: false until it's done.
    static func bringIntoView(_ elementId: String) -> Bool {
        guard scrolling[elementId] == nil else { return false }
        if view(elementId) != nil { return true }
        guard let element = marked.last(where: { $0.id == elementId && canReach($0.view.value) })?.view.value else { return false }
        for case let scroll as UIScrollView in sequence(first: element, next: \.superview).dropFirst() {
            scroll.scrollRectToVisible(element.convert(element.bounds, to: scroll), animated: false)
        }
        if onScreen(element) { return true }
        if let scroller = wrapperCallbacks.current.scrollToElement, outOfReach[elementId] != screen {
            scrolling[elementId] = Task {
                _ = try? await withTimeout(seconds: wrapperCallbackTimeout) { await scroller(elementId) }
                scrolling[elementId] = nil
                if view(elementId) == nil { couldNotReach(elementId) } else { check() }
            }
        }
        return false
    }

    /// Scrolls to the element a tour goes on from, waiting for a wrapper to. One that still
    /// isn't on screen is out of reach.
    static func returnTo(_ elementId: String) async {
        if bringIntoView(elementId) { return }
        if let wrapper = scrolling[elementId] { return await wrapper.value }
        couldNotReach(elementId)
    }

    /// On screen, or in a scroll view that can show it. A wrapper with a scroller hides the
    /// marker of an element that's out of view, so one in a window will do.
    private static func canReach(_ view: UIView?) -> Bool {
        if wrapperCallbacks.current.scrollToElement != nil, view?.window != nil { return true }
        guard let view, let visible = view.visibleFrame else { return false }
        if !visible.isEmpty { return true }
        // The outermost, as one inside another may be scrolled out of view too. In a closed
        // side menu, say, it can't be seen itself.
        let scrolls = sequence(first: view, next: \.superview).dropFirst().filter { $0 is UIScrollView }
        return onScreen(scrolls.last)
    }

    static func onScreen(_ view: UIView?) -> Bool {
        view?.visibleFrame.map { !$0.isEmpty } ?? false
    }

    private static func syncTimer() {
        guard !marked.isEmpty, InAppScene.shared.wantsElements, !inBackground else {
            timer?.invalidate()
            timer = nil
            return
        }
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { _ in MainActor.assumeIsolated { check() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private static func watchApp() {
        guard !watchingApp else { return }
        watchingApp = true
        inBackground = UIApplication.shared.applicationState == .background
        let center = NotificationCenter.default
        _ = center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                inBackground = true
                syncTimer()
            }
        }
        _ = center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                inBackground = false
                check()
            }
        }
        // A message starts or stops waiting for an element.
        InAppScene.shared.observeWanted {
            DispatchQueue.main.async { MainActor.assumeIsolated { check() } }
        }
    }
}

// MARK: - Inbox button

/// Kirora's inbox button (template 5.3): drawn as the workspace's inbox settings say, with
/// the unread count when they show it, opening the SDK's inbox panel. Place it where your
/// app shows it, such as a navigation bar. SwiftUI: ``KiroraInboxButton``.
public final class KiroraInboxButtonView: UIControl {
    /// The icon drawn last, so an inbox change doesn't load it again.
    private var drawnIcon: String?
    private let icon = UIImageView()
    private let badge = UnreadCountBadge()
    private var listener: KiroraListenerRegistration?
    private weak var client: Kirora?

    public init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        icon.contentMode = .scaleAspectFit
        icon.tintColor = tintColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.isUserInteractionEnabled = false
        addSubview(icon)
        badge.isHidden = true
        badge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(badge)
        // A wide count moves in over the icon, as a glass toolbar cuts off what's outside the
        // button. Too weak to widen the button instead.
        let badgeAtIconsCorner = badge.centerXAnchor.constraint(equalTo: icon.trailingAnchor)
        badgeAtIconsCorner.priority = UILayoutPriority(1)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(greaterThanOrEqualToConstant: 44), heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            icon.centerXAnchor.constraint(equalTo: centerXAnchor), icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 24), icon.heightAnchor.constraint(equalToConstant: 24),
            badgeAtIconsCorner, badge.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            badge.centerYAnchor.constraint(equalTo: icon.topAnchor, constant: 4),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
        addTarget(self, action: #selector(tapped), for: .touchUpInside)
        draw(KiroraInboxState(unreadCount: 0, messages: []))
        // On screen before the client was made, or the client replaced since.
        NotificationCenter.default.addObserver(self, selector: #selector(clientChanged), name: inAppClientChanged, object: nil)
    }

    /// Posted on the thread the client is made on.
    @objc private nonisolated func clientChanged() {
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.listen() } }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    public override var intrinsicContentSize: CGSize { CGSize(width: 44, height: 44) }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        listen()
    }

    /// Hears the client's inbox while on screen.
    private func listen() {
        listener?.remove()
        listener = nil
        guard window != nil, let client = inAppClient.value else { return }
        self.client = client
        listener = client.addInboxListener { [weak self] change in self?.draw(change) }
    }

    @objc private func tapped() {
        (client ?? inAppClient.value)?.openInbox()
    }

    private func draw(_ change: KiroraInboxState) {
        let look = client?.inAppListeners.look ?? .own
        // Light or dark as the app's inbox theme says: its badge's colours follow.
        overrideUserInterfaceStyle = Optional(look).interfaceStyle
        if look.icon != drawnIcon {
            drawnIcon = look.icon
            switch look.icon {
            case "envelope": icon.image = UIImage(systemName: "envelope")
            case "bell": icon.image = UIImage(systemName: "bell")
            case let address:
                icon.image = UIImage(systemName: "bell")
                if let url = URL(string: address) {
                    Task { [weak self] in
                        if let image = await InAppImages.shared.load(url, .inside(48)), self?.drawnIcon == address { self?.icon.image = image }
                    }
                }
            }
        }
        let count = look.showUnreadCount ? change.unreadCount : 0
        badge.isHidden = count == 0
        badge.countText = count > 99 ? "99+" : "\(count)"
        // The workspace's colour, or the default theme's accent.
        badge.fillColor = look.style.named(look.unreadIndicatorColor)
        badge.textColor = look.style.buttonText
        accessibilityLabel = InboxLook.words(.title, look)
        // Read out only when the workspace shows it, as on the web.
        accessibilityValue = count > 0
            ? InboxLook.words(.unreadCount, look).replacingOccurrences(of: "{count}", with: "\(count)") : nil
    }

    public override func tintColorDidChange() {
        super.tintColorDidChange()
        icon.tintColor = tintColor
    }
}

/// The unread count, in a filled capsule. Drawn here, not with a `UILabel`: iOS 26's glass
/// toolbars recolour labels, which left the capsule blank.
private final class UnreadCountBadge: UIView {
    var countText = "" {
        didSet {
            guard countText != oldValue else { return }
            invalidateIntrinsicContentSize()
            setNeedsDisplay()
        }
    }
    var fillColor = UIColor.clear { didSet { setNeedsDisplay() } }
    var textColor = UIColor.clear { didSet { setNeedsDisplay() } }

    init() {
        super.init(frame: .zero)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        contentMode = .redraw
        for axis in [NSLayoutConstraint.Axis.horizontal, .vertical] { setContentHuggingPriority(.required, for: axis) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private var styledCount: NSAttributedString {
        NSAttributedString(string: countText, attributes: [.font: UIFont.systemFont(ofSize: 11, weight: .bold), .foregroundColor: textColor])
    }

    /// 5 points either side of the number, and never narrower than a circle.
    override var intrinsicContentSize: CGSize {
        CGSize(width: max(ceil(styledCount.size().width) + 10, 18), height: 18)
    }

    /// UIKit draws it again when light or dark mode changes, so the colours follow.
    override func draw(_ rect: CGRect) {
        fillColor.setFill()
        UIBezierPath(roundedRect: bounds, cornerRadius: bounds.height / 2).fill()
        let text = styledCount
        let size = text.size()
        text.draw(at: CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
    }
}
#endif

#if canImport(SwiftUI) && canImport(UIKit) && !os(watchOS)
import SwiftUI

/// Where an inline message goes, in SwiftUI: see ``KiroraPlacementView``.
public struct KiroraPlacement: UIViewRepresentable {
    public let placementId: String

    public init(placementId: String) {
        self.placementId = placementId
    }

    public func makeUIView(context: Context) -> KiroraPlacementView {
        let view = KiroraPlacementView(placementId: placementId)
        view.setContentHuggingPriority(.required, for: .vertical)
        return view
    }

    public func updateUIView(_ view: KiroraPlacementView, context: Context) {
        view.placementId = placementId
    }

    /// As tall as its message at the width SwiftUI offers, from the first layout on; no
    /// height without one.
    @available(iOS 16.0, macCatalyst 16.0, *)
    public func sizeThatFits(_ proposal: ProposedViewSize, uiView: KiroraPlacementView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        return CGSize(width: width, height: uiView.height(at: width))
    }
}

/// Kirora's inbox button, in SwiftUI: see ``KiroraInboxButtonView``.
public struct KiroraInboxButton: UIViewRepresentable {
    public init() {}

    public func makeUIView(context: Context) -> KiroraInboxButtonView {
        let view = KiroraInboxButtonView()
        // Before iOS 16, what keeps SwiftUI from stretching it.
        for axis in [NSLayoutConstraint.Axis.horizontal, .vertical] { view.setContentHuggingPriority(.required, for: axis) }
        return view
    }

    public func updateUIView(_ view: KiroraInboxButtonView, context: Context) {}

    /// Its own size, whatever SwiftUI offers: a toolbar may offer the whole bar.
    @available(iOS 16.0, macCatalyst 16.0, *)
    public func sizeThatFits(_ proposal: ProposedViewSize, uiView: KiroraInboxButtonView, context: Context) -> CGSize? {
        uiView.intrinsicContentSize
    }
}

extension View {
    /// Marks this view as the element a tooltip points at, by the id named in Kirora's
    /// dashboard. A tooltip for it waits until it's on screen.
    public func kiroraElement(_ elementId: String) -> some View {
        background(ElementMarker(elementId: elementId))
    }
}

/// An empty view the size of the one it's behind, carrying its element id.
private struct ElementMarker: UIViewRepresentable {
    let elementId: String

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.kiroraElementId = elementId
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        if view.kiroraElementId != elementId { view.kiroraElementId = elementId }
    }
}
#endif
