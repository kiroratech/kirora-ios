#if canImport(UIKit) && !os(watchOS)
import UIKit

/// Draws in-app messages with UIKit: modal, fullscreen, banner and tooltip messages in a
/// window of their own over the app's, inline ones in the app's ``KiroraPlacementView``.
final class UIKitInAppPresenter: InAppPresenter {
    func present(_ message: InAppMessage, _ showing: InAppShowing) async -> InAppPresentation {
        await withCheckedContinuation { (continuation: CheckedContinuation<InAppPresentation, Never>) in
            Task { @MainActor in
                if let how = showing.removed.current { return continuation.resume(returning: how) }
                InAppMessageController.show(message, showing) { continuation.resume(returning: $0) }
            }
        }
    }

    func remove(_ messageId: String, _ how: InAppPresentation) async {
        await MainActor.run { InAppMessageController.onScreen[messageId]?.display.remove(how) }
    }

    func bringIntoView(_ elementId: String) async { await InAppElements.returnTo(elementId) }

    func colorSchemeChanged() async {
        await MainActor.run { InAppMessageController.onScreen.values.forEach { $0.applyColorScheme() } }
    }

    func openInbox(_ client: Kirora) async {
        // Closed meanwhile: checked here, so a close either cancels this or finds the panel.
        await MainActor.run { if !Task.isCancelled { InboxPanelWindow.open(client) } }
    }

    func closeInbox() async {
        await MainActor.run { InboxPanelWindow.close() }
    }
}

/// Lengths of the transitions (format 12), and the quick fade that replaces them for
/// someone who asked for less motion.
@MainActor
private enum Transition {
    static let enter = 0.25
    static let exit = 0.25
    static let reducedMotion = 0.15
    static let step = 0.25
    // The design's curves: in decelerates, out accelerates, a step does both.
    static let enterCurve = UICubicTimingParameters(controlPoint1: CGPoint(x: 0.2, y: 0), controlPoint2: CGPoint(x: 0, y: 1))
    static let exitCurve = UICubicTimingParameters(controlPoint1: CGPoint(x: 0.4, y: 0), controlPoint2: CGPoint(x: 1, y: 1))
    static let stepCurve = UICubicTimingParameters(controlPoint1: CGPoint(x: 0.4, y: 0), controlPoint2: CGPoint(x: 0.2, y: 1))

    /// `motion` and `duration`, or for someone who asked for less motion, a quick fade.
    static func reducingMotion(_ motion: InAppMessage.Motion, _ duration: Double) -> (motion: InAppMessage.Motion, duration: Double) {
        if motion == .none { return (.none, 0) }
        return UIAccessibility.isReduceMotionEnabled ? (.fade, reducedMotion) : (motion, duration)
    }

    static func run(_ duration: Double, _ curve: UICubicTimingParameters, _ animations: @escaping () -> Void, completion: (() -> Void)? = nil) {
        let animator = UIViewPropertyAnimator(duration: duration, timingParameters: curve)
        animator.isUserInteractionEnabled = true
        animator.addAnimations(animations)
        if let completion { animator.addCompletion { _ in completion() } }
        animator.startAnimation()
    }
}

/// One message on screen: its frame, its current step's views, and its display.
@MainActor
final class InAppMessageController: NSObject, InAppDrawing {
    static private(set) var onScreen: [String: InAppMessageController] = [:]

    let message: InAppMessage
    private(set) var display: InAppDisplay!
    private let style: InAppStyle
    private var builder: InAppComponentBuilder!
    private let done: (InAppPresentation) -> Void
    private let colorScheme: @Sendable () -> KiroraColorScheme

    private var window: InAppWindow?
    /// The view everything is drawn in: the window's root, or the placement's.
    private var host: UIView?
    /// The app's view an inline message is in.
    private weak var placement: KiroraPlacementView?
    private let frame: InAppMessageFrame
    private var card: InAppBoxView { frame.card }
    private var overlay: UIView { frame.overlay }
    private var scroll: UIScrollView { frame.scroll }
    private var content: UIStackView { frame.content }
    private var progress: UILabel { frame.progress }
    private var stepView: UIView?
    private var placer: InAppTooltipPlacer?
    private var visibilityTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var started = false
    private var stepFill: NSLayoutConstraint?
    /// What VoiceOver had in focus before the message took it.
    private var focusBefore: AnyObject?
    /// The step's html documents still loading, and the wait that gives up on them.
    private var awaitedDocuments: [InAppHTMLView] = []
    private var documentWait: Task<Void, Never>?
    /// What keeps a message that closes by itself open: a finger on it, a field being typed
    /// in, VoiceOver on one of its controls, or a list or full-screen video open over it.
    private enum Hold { case touch, typing, voiceOver, covered }
    private var holds: Set<Hold> = [] {
        didSet { if holds.isEmpty != oldValue.isEmpty { display.hold(!holds.isEmpty) } }
    }

    static func show(_ message: InAppMessage, _ showing: InAppShowing, done: @escaping (InAppPresentation) -> Void) {
        // A placement that has gone, or an app with no window to draw in, tries later.
        let controller = InAppMessageController(message, showing: showing, done: done)
        guard controller.attach() else {
            done(message.display.mode.missingAnchor == nil ? .failed : .putBack)
            return
        }
        onScreen[message.messageId] = controller
        controller.drawFirstStep()
    }

    /// Draws `message`'s first step into `host` as it would show, without a window or its
    /// display starting: for the look tests.
    static func preview(_ message: InAppMessage, _ showing: InAppShowing, in host: UIView) -> InAppMessageController {
        let controller = InAppMessageController(message, showing: showing, done: { _ in })
        controller.host = host
        controller.frame.build(in: host)
        controller.draw(controller.display.stepId)
        return controller
    }

    /// Shows what holds the step back, as a tap on submit would: for the look tests.
    func previewProblems() {
        display.activate("preview", [.submit])
    }

    private init(_ message: InAppMessage, showing: InAppShowing, done: @escaping (InAppPresentation) -> Void) {
        self.message = message
        self.done = done
        colorScheme = showing.colorScheme
        style = InAppStyle(theme: message.theme, rightToLeft: message.rightToLeft)
        frame = InAppMessageFrame(message, style: style)
        super.init()
        let hooks = InAppDisplay.Hooks(
            showing,
            gone: { [weak self] outcome in self?.gone(outcome) },
            elementPresent: { stepId in
                message.display.mode != .tooltip || InAppElements.bringIntoView(message.elementId(on: stepId) ?? "")
            }
        )
        display = InAppDisplay(message, hooks: hooks)
        builder = InAppComponentBuilder(style: style, message: message, display: display)
    }

    private var mode: InAppMessage.Mode { message.display.mode }

    // MARK: - Frame

    /// Puts the frame where the mode says. False when there's nowhere to draw it now.
    private func attach() -> Bool {
        let host: UIView
        if mode == .inline {
            guard let placement = InAppPlacements.view(message.display.placementId ?? "") else { return false }
            host = placement.messageHost
            self.placement = placement
        } else {
            if mode == .tooltip, InAppElements.view(message.elementId(on: display.stepId) ?? "") == nil { return false }
            guard let window = InAppWindow.overApp() else { return false }
            window.passesTouches = mode == .banner || (mode == .tooltip && message.display.spotlight == nil)
            // A tap elsewhere closes a tooltip, and still does what it does in the app.
            if mode == .tooltip { window.onOutsideTouch = { [weak self] in self?.display.tappedOutside() } }
            // Until it shows, and while a tooltip is hidden with its element.
            window.isWaiting = { [weak self] in
                guard let self else { return true }
                return !self.started || self.placer?.isHidden == true
            }
            let root = InAppRootController()
            // VoiceOver's escape gesture: back a step, or closed (see `systemBack`).
            root.onEscape = { [weak self] in self?.display.systemBack() ?? false }
            window.show(root, above: 1, modal: mode.interrupts)
            self.window = window
            host = root.view
        }
        self.host = host
        applyColorScheme()
        frame.build(in: host)
        watch(host)
        return true
    }

    /// Light or dark as the app says. On its whole window, for what opens over it too; an
    /// inline message has only its place in the app's screen.
    fileprivate func applyColorScheme() {
        (window ?? host)?.overrideUserInterfaceStyle = colorScheme().interfaceStyle
    }

    /// Hears what the frame, the app and the system say while it's on screen.
    private func watch(_ host: UIView) {
        frame.onClose = { [weak self] in self?.display.close() }
        frame.onOutsideTap = { [weak self] in self?.display.tappedOutside() }
        frame.onContentResize = { [weak self] in self?.placement?.messageResized() }
        // Swiped away, up or down, when the banner may be closed.
        if mode == .banner, message.display.closable {
            let swipe = BannerSwipe(target: self, action: #selector(swiped(_:)))
            swipe.canStart = { [weak self] in self?.display.isOpening == false }
            card.addGestureRecognizer(swipe)
        }
        card.addGestureRecognizer(HoldRecognizer { [weak self] inside in self?.hold(.touch, inside) })

        // Seen while its own scene is in front: with two windows side by side, the other
        // one going to the background doesn't hide it, and its own going does.
        let scene = host.window?.windowScene
        observers = [
            onNotification(scene == nil ? UIApplication.didEnterBackgroundNotification : UIScene.didEnterBackgroundNotification, from: scene) { [weak self] in
                self?.display.appVisible(false)
            },
            onNotification(scene == nil ? UIApplication.willEnterForegroundNotification : UIScene.willEnterForegroundNotification, from: scene) { [weak self] in
                self?.display.appVisible(true)
            },
        ]
        // Its window closed (iPad, Mac): it goes back to wait for another, so a closed window
        // never keeps the next message off screen.
        if let scene {
            observers.append(onNotification(UIScene.didDisconnectNotification, from: scene) { [weak self] in self?.display.remove(.putBack) })
        }
        watchFocus()
        observers.append(NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
            let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            MainActor.assumeIsolated { self?.keyboardMoved(to: end) }
        })
    }

    /// Notes when a field in the message is typed in, and when VoiceOver is on a control in it.
    private func watchFocus() {
        func hear(_ name: Notification.Name, _ hold: Hold, _ held: @escaping @MainActor @Sendable (InAppMessageController, UIView?) -> Bool?) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let view = (note.userInfo?[UIAccessibility.focusedElementUserInfoKey] ?? note.object) as? UIView
                MainActor.assumeIsolated {
                    guard let self, let inside = held(self, view) else { return }
                    self.hold(hold, inside)
                }
            })
        }
        for name in [UITextField.textDidBeginEditingNotification, UITextView.textDidBeginEditingNotification] {
            hear(name, .typing) { controller, field in field?.isDescendant(of: controller.card) == true ? true : nil }
        }
        for name in [UITextField.textDidEndEditingNotification, UITextView.textDidEndEditingNotification] {
            hear(name, .typing) { controller, field in field?.isDescendant(of: controller.card) == true ? false : nil }
        }
        hear(UIAccessibility.elementFocusedNotification, .voiceOver) { controller, element in
            // On a control: focus starts on the heading, which mustn't keep it open for good.
            guard let element, element.isDescendant(of: controller.card) else { return false }
            return element is UIControl || element is UITextInput || !element.accessibilityTraits.isDisjoint(with: [.button, .link, .adjustable])
        }
    }

    private func hold(_ hold: Hold, _ inside: Bool) {
        if inside { holds.insert(hold) } else { holds.remove(hold) }
    }

    // MARK: - Steps

    private func drawFirstStep() {
        drawStep(display.stepId)
        if mode == .tooltip, let host {
            let placer = InAppTooltipPlacer(frame, message: message, host: host) { [weak self] in self?.display.shownStepId ?? "" }
            placer.waiting = { [weak self] in self?.display.isBetweenSteps ?? false }
            placer.onMove = { [weak self] in self?.tooltipMoved() }
            placer.onElementGone = { [weak self] in self?.elementGone() }
            self.placer = placer
            placer.start()
        }
        card.alpha = 0
        overlay.alpha = 0
        // Nothing shows until its documents have loaded.
        waitForDocuments { [weak self] in self?.reveal() }
    }

    /// Calls `loaded` once the html documents seen on this step have loaded. If one doesn't
    /// in time, the message goes, for good (format 17.4). One in a tab not open loads in its
    /// own time, as on Android.
    private func waitForDocuments(_ loaded: @escaping () -> Void) {
        documentWait?.cancel()
        documentWait = nil
        awaitedDocuments = builder.html.filter { document in
            !sequence(first: document as UIView, next: \.superview).prefix { $0 !== card }.contains { $0.isHidden }
        }
        guard !awaitedDocuments.isEmpty else { return loaded() }
        for document in awaitedDocuments {
            document.onLoad = { [weak self] in
                guard let self, self.awaitedDocuments.allSatisfy(\.loaded) else { return }
                self.documentWait?.cancel()
                loaded()
            }
        }
        documentWait = Task { [weak self] in
            await sleep(seconds: InAppHTMLView.loadWait)
            guard !Task.isCancelled else { return }
            self?.display.htmlFailed()
        }
    }

    /// Shows the message with its entrance, and starts its display.
    private func reveal() {
        guard !started, !display.isGone else { return }
        started = true
        display.start(self)
        // A countdown already at zero closes it as it starts.
        guard !display.isGone else { return }
        let (motion, duration) = Transition.reducingMotion(message.enter, Transition.enter)
        card.transform = enterTransform(motion)
        Transition.run(duration, Transition.enterCurve) {
            self.card.alpha = 1
            self.overlay.alpha = 1
            self.card.transform = .identity
        }
        // Shows that it scrolls, when it's taller than the screen allows.
        scroll.flashScrollIndicators()
        if mode.takesFocus {
            // Focus starts on the title, and goes back where it was when it closes.
            focusBefore = UIAccessibility.focusedElement(using: .notificationVoiceOver) as AnyObject?
            UIAccessibility.post(notification: .screenChanged, argument: firstHeading() ?? card)
        } else {
            // A banner or inline card is read out without moving focus.
            let words = texts(in: stepView).prefix(2).joined(separator: ". ")
            if mode == .banner, !words.isEmpty { UIAccessibility.post(notification: .announcement, argument: words) }
            UIAccessibility.post(notification: .layoutChanged, argument: nil)
        }
        startWatchingVisibility()
    }

    private func enterTransform(_ motion: InAppMessage.Motion) -> CGAffineTransform {
        switch motion {
        // Beside its element from the start, as on the web.
        case .slide where mode == .tooltip: return .identity
        case .slide:
            // From the edge it sits at.
            let fromTop = message.display.position == "top"
            return CGAffineTransform(translationX: 0, y: fromTop ? -40 : 40)
        case .scale:
            return CGAffineTransform(scaleX: 0.9, y: 0.9)
        case .none, .fade:
            return .identity
        }
    }

    /// Draws step `stepId` and lays it out, its last buttons with its words if there isn't
    /// room to keep them in view.
    private func drawStep(_ stepId: String) {
        draw(stepId)
        host?.layoutIfNeeded()
        guard frame.footerIsTooTall else { return }
        draw(stepId, pinsButtons: false)
        host?.layoutIfNeeded()
    }

    /// Draws step `stepId`'s components in place of the last.
    private func draw(_ stepId: String, pinsButtons: Bool = true) {
        guard var step = message.step(stepId) else { return }
        // The root's fill, border and shadow are the frame's to draw, not the content's.
        frame.setFill(step.root.rootFill)
        frame.setBorder(step.root.rootBorder)
        step.root = step.root.withoutFrame
        for video in builder.videos { video.pause() }
        for document in builder.html { document.stop() }
        // While its field is still in the message, so it's heard to end.
        stepView?.endEditing(true)
        stepView?.removeFromSuperview()
        let count = message.stepCount(stepId)
        progress.text = count?.shown
        progress.accessibilityLabel = count?.spoken
        let split = pinsButtons && mode.interrupts ? step.root.lastButtons : nil
        if let split { step.root = split.rest }
        let view = builder.build(step, header: count == nil ? nil : progress, underClose: frame.closeIsOverContent)
        content.addArrangedSubview(view)
        builder.contentUnderClose.forEach(frame.keepClear)
        view.direct(rightToLeft: message.rightToLeft)
        stepView = view
        frame.setFooter(split.map { builder.view($0.buttons, parentAxis: .vertical) })
        // A root that fills the height is at least as tall as the screen, so what it puts at
        // its end (buttons) sits at the bottom.
        stepFill?.isActive = false
        stepFill = nil
        if case .column(let root) = step.root.kind, root.height == .fill, mode == .fullscreen {
            stepFill = view.heightAnchor.constraint(greaterThanOrEqualTo: scroll.frameLayoutGuide.heightAnchor)
            stepFill?.isActive = true
        }
        scroll.setContentOffset(.zero, animated: false)
    }

    func showStep(_ stepId: String, back: Bool) {
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        let motion = reduceMotion ? .none : message.stepMotion
        guard motion != .none, let old = stepView?.snapshotView(afterScreenUpdates: false) else {
            drawStep(stepId)
            stepDrawn()
            UIAccessibility.post(notification: .screenChanged, argument: stepFocus())
            return
        }
        old.frame = stepView?.frame ?? .zero
        content.addSubview(old)
        drawStep(stepId)
        stepDrawn()
        // A slide moves a whole width, the old step out as the new one comes in.
        let width = content.bounds.width
        let shift: CGFloat = motion == .slide ? (back ? -width : width) * (message.rightToLeft ? -1 : 1) : 0
        // The root's own opacity, which the step ends at.
        let opacity = stepView?.alpha ?? 1
        stepView?.alpha = motion == .slide ? opacity : 0
        stepView?.transform = CGAffineTransform(translationX: shift, y: 0)
        frame.clipsSteps(true)
        Transition.run(Transition.step, Transition.stepCurve, {
            old.alpha = motion == .slide ? 1 : 0
            old.transform = CGAffineTransform(translationX: -shift, y: 0)
            self.stepView?.alpha = opacity
            self.stepView?.transform = .identity
        }, completion: {
            old.removeFromSuperview()
            self.frame.clipsSteps(false)
        })
        UIAccessibility.post(notification: .screenChanged, argument: stepFocus())
    }

    /// Another step is drawn: a tooltip moves beside its element, and its html documents, if
    /// it has any, fail as the first step's do.
    private func stepDrawn() {
        placer?.placeAgain()
        waitForDocuments {}
    }

    func showProblems(_ problems: [(key: String, message: String)]) {
        var first: InAppQuestionView?
        for (key, words) in problems {
            guard let view = builder.questions[key] else { continue }
            view.show(problem: words)
            if first == nil { first = view }
        }
        placer?.placeAgain()
        guard let first else { return }
        scroll.scrollRectToVisible(first.convert(first.bounds, to: scroll), animated: true)
        UIAccessibility.post(notification: .layoutChanged, argument: first.focusTarget)
        if let words = problems.first?.message {
            UIAccessibility.post(notification: .announcement, argument: words)
        }
    }

    // MARK: - Leaving

    /// The display ended: takes the message off screen, with its closing transition if it
    /// had shown.
    private func gone(_ outcome: InAppPresentation) {
        Self.onScreen.removeValue(forKey: message.messageId)
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        visibilityTimer?.invalidate()
        visibilityTimer = nil
        placer?.stop()
        documentWait?.cancel()
        for video in builder.videos { video.pause() }
        for document in builder.html { document.stop() }
        let (motion, duration) = Transition.reducingMotion(message.exit, Transition.exit)
        Transition.run(started ? duration : 0, Transition.exitCurve, {
            self.card.alpha = 0
            self.overlay.alpha = 0
            self.card.transform = self.card.transform.concatenating(self.enterTransform(motion))
        }, completion: {
            self.card.removeFromSuperview()
            self.overlay.removeFromSuperview()
            retire(self.window)
            self.window = nil
            self.placement?.messageResized()
            // Only if it took the focus: a banner closing by itself leaves it where it is.
            if self.started, self.mode.takesFocus { UIAccessibility.post(notification: .screenChanged, argument: self.focusBefore) }
        })
        done(outcome)
    }

    /// The tooltip moved with its element, or went out of view with it.
    private func tooltipMoved() {
        guard started, !display.isGone else { return }
        checkInView()
    }

    /// The tooltip's element went for good: back to waiting for it.
    private func elementGone() {
        // The SDK hears it first, or it would ask Kirora again for one that can't show.
        InAppElements.check()
        display.remove(.putBack)
    }

    /// A banner swiped sideways, or towards the edge it sits at, fading as it goes.
    @objc private func swiped(_ pan: UIPanGestureRecognizer) {
        let moved = pan.translation(in: card)
        let sideways = abs(moved.x) > abs(moved.y)
        let x = sideways ? moved.x : 0
        let y = sideways ? 0 : message.display.position == "bottom" ? max(moved.y, 0) : min(moved.y, 0)
        let distance = max(abs(x), abs(y))
        switch pan.state {
        case .changed:
            card.transform = CGAffineTransform(translationX: x, y: y)
            card.alpha = max(1 - distance / max(card.bounds.width, 1), 0.3)
        case .ended, .cancelled:
            let velocity = pan.velocity(in: card)
            let fast = sideways ? abs(velocity.x) > 600 : abs(velocity.y) > 600
            if distance > (sideways ? card.bounds.width / 3 : 40) || (fast && distance > 0) {
                display.close()
            } else {
                UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.2) {
                    self.card.transform = .identity
                    self.card.alpha = 1
                }
            }
        default:
            break
        }
    }

    /// The step's first heading, where VoiceOver starts.
    private func firstHeading(in view: UIView? = nil) -> UIView? {
        guard let view = view ?? stepView else { return nil }
        if view.accessibilityTraits.contains(.header), view.isAccessibilityElement, !view.isHidden { return view }
        for child in view.subviews { if let found = firstHeading(in: child) { return found } }
        return nil
    }

    /// Where focus goes on a new step: its count, read as "Step 2 of 3", or its heading.
    private func stepFocus() -> Any? {
        if progress.superview != nil { return progress }
        return firstHeading() ?? stepView
    }

    /// The words of the texts in `view`, in order.
    private func texts(in view: UIView?) -> [String] {
        guard let view, !view.isHidden else { return [] }
        if let text = view as? UITextView { return text.text.isEmpty ? [] : [text.text] }
        return view.subviews.flatMap { texts(in: $0) }
    }

    // MARK: - Watching

    /// Tells the display when enough of it is in view (format 15.2), and whether anything is
    /// open over one that closes by itself. A placement that left the screen takes its
    /// message with it.
    private func startWatchingVisibility() {
        checkInView()
        // A tooltip's is checked as it follows its element.
        guard mode == .inline || message.closesByItself else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hold(.covered, self.card.nearestViewController?.presentedViewController != nil)
                guard self.mode == .inline else { return }
                if self.card.window == nil { return self.display.remove(.putBack) }
                // Only its first `displayed` needs it.
                if !self.display.displayed { self.checkInView() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        visibilityTimer = timer
    }

    /// What can be seen of it, inside what clips it and the window.
    private func checkInView() {
        display.inView(enoughInView(card.visibleFrame?.size ?? .zero, of: card.bounds.size, screenHeight: card.window?.bounds.height ?? 0))
    }

    /// Keeps what's being typed in above the keyboard, which ends at `end` on the screen.
    private func keyboardMoved(to end: CGRect?) {
        guard let end, let host, let window = host.window else { return }
        // In the window, which isn't always the whole screen on an iPad; a keyboard floating
        // or split there covers no edge of it.
        let keyboard = window.convert(end, from: window.screen.coordinateSpace)
        let top = keyboard.height > 0 && keyboard.maxY >= window.bounds.maxY - 1 ? keyboard.minY : .greatestFiniteMagnitude
        if mode == .inline {
            // The app moves its own screen: the message only scrolls clear.
            let covered = max(0, card.convert(card.bounds, to: window).maxY - top)
            scroll.contentInset.bottom = covered
            scroll.verticalScrollIndicatorInsets.bottom = covered
        } else {
            // It keeps inside the safe area, which now ends where the keyboard starts.
            window.rootViewController?.additionalSafeAreaInsets.bottom = max(0, window.bounds.maxY - window.safeAreaInsets.bottom - top)
            UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.25) { host.layoutIfNeeded() }
        }
        if let field = card.firstResponder {
            scroll.scrollRectToVisible(field.convert(field.bounds, to: scroll), animated: true)
        }
    }
}

/// Notes when a finger is on the message, so a message that closes by itself waits.
private final class HoldRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private let changed: @MainActor (Bool) -> Void

    init(_ changed: @escaping @MainActor (Bool) -> Void) {
        self.changed = changed
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { changed(true) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        changed(false)
        state = .failed
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        changed(false)
        state = .failed
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// A banner's swipe away. A drag in something inside it that scrolls, such as a carousel,
/// scrolls it: the swipe waits for that scroll to fail first.
final class BannerSwipe: UIPanGestureRecognizer {
    /// Asked as a finger lands: one that lands as the banner opens never swipes it.
    var canStart: () -> Bool = { true }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard canStart() else {
            state = .failed
            return
        }
        super.touchesBegan(touches, with: event)
    }

    override func shouldRequireFailure(of other: UIGestureRecognizer) -> Bool {
        guard let scroll = other.view as? UIScrollView, other === scroll.panGestureRecognizer, scroll.isScrollEnabled,
              let view, scroll.isDescendant(of: view) else { return false }
        let content = scroll.contentSize
        return content.width > scroll.bounds.width + 0.5 || content.height > scroll.bounds.height + 0.5
    }
}

extension UIView {
    /// The field being typed in, inside this view.
    var firstResponder: UIView? {
        if isFirstResponder { return self }
        for view in subviews {
            if let found = view.firstResponder { return found }
        }
        return nil
    }
}
#endif
