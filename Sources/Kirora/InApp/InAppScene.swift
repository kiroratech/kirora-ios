import CoreGraphics
import Foundation

/// Where in the app messages can go: the latest screen name (`trackScreenView`), and the
/// placements and tooltip elements on screen now. One for the whole app, since the app's
/// views mark themselves without knowing its client.
final class InAppScene: Sendable {
    static let shared = InAppScene()

    init() {}

    private struct State {
        var screen: String?
        /// Placement views on screen with each id: one may be shown twice.
        var placements: [String: Int] = [:]
        /// The tooltip elements on screen.
        var elements = Set<String>()
        /// Those, and the ones scrolled out of view, which a tour can bring into it.
        var reachable = Set<String>()
        /// The clients with a held message that waits for a tooltip element: the views marked
        /// need watching. By client, as an old one may be destroyed after the new one starts.
        var wanting = Set<ObjectIdentifier>()
        var wantsElements: Bool { !wanting.isEmpty }
        /// Told when `wantsElements` changes: the element watcher, not the other observers,
        /// as nothing on screen changed.
        var wantedObserver: (@Sendable () -> Void)?
        /// Every placement found since the app started, for the SDK details (format 13.1).
        var placementsSeen: [String] = []
        var observers: [Int: @Sendable () -> Void] = [:]
        var observed = 0
    }

    private let state = Locked(State())

    var screen: String? { state.current.screen }

    func hasPlacement(_ placementId: String) -> Bool { state.current.placements[placementId] != nil }
    func hasElement(_ elementId: String) -> Bool { state.current.elements.contains(elementId) }
    func canReach(_ elementId: String) -> Bool { state.current.reachable.contains(elementId) }
    var wantsElements: Bool { state.current.wantsElements }
    var placementsSeen: [String] { state.current.placementsSeen }

    func setWanted(_ wants: Bool, by client: ObjectIdentifier) {
        let observer = state.withLock { state -> (@Sendable () -> Void)? in
            let before = state.wantsElements
            if wants { state.wanting.insert(client) } else { state.wanting.remove(client) }
            return state.wantsElements == before ? nil : state.wantedObserver
        }
        observer?()
    }

    /// Calls `observer` when `wantsElements` changes, in place of the one before.
    func observeWanted(_ observer: @escaping @Sendable () -> Void) {
        state.withLock { $0.wantedObserver = observer }
    }

    func setScreen(_ name: String) {
        if set(\.screen, name) { notify() }
    }

    /// How many views of `placementId` are on screen now.
    func setPlacement(_ placementId: String, count: Int) {
        let changed = state.withLock { state -> Bool in
            guard (state.placements[placementId] ?? 0) != count else { return false }
            state.placements[placementId] = count > 0 ? count : nil
            // Only an id Kirora takes: it would refuse the whole Connect for one it doesn't.
            if count > 0, isFormatId(placementId), !state.placementsSeen.contains(placementId), state.placementsSeen.count < 200 {
                state.placementsSeen.append(placementId)
            }
            return true
        }
        if changed { notify() }
    }

    /// The tooltip elements on screen now, and those `reachable` by scrolling to them: the
    /// same ones, unless given.
    func setElements(_ elements: Set<String>, reachable: Set<String>? = nil) {
        let changed = set(\.elements, elements)
        if set(\.reachable, reachable ?? elements) || changed { notify() }
    }

    /// Sets `key` to `value`. Answers whether that changed it.
    private func set<Value: Equatable>(_ key: WritableKeyPath<State, Value>, _ value: Value) -> Bool {
        state.withLock { state in
            defer { state[keyPath: key] = value }
            return state[keyPath: key] != value
        }
    }

    /// Calls `observer` after each change, on the thread that made it. Answers what stops it.
    func observe(_ observer: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let id = state.withLock { state -> Int in
            state.observed += 1
            state.observers[state.observed] = observer
            return state.observed
        }
        return { [weak self] in _ = self?.state.withLock { $0.observers.removeValue(forKey: id) } }
    }

    private func notify() {
        for observer in state.current.observers.values { observer() }
    }
}

extension ScreenRules? {
    /// Whether the app is on a screen these rules name (format 4.4 on mobile): no exclude
    /// rule matches, and an include rule does if the message has any, even if only for other
    /// platforms. Before any screen is named, only messages without include rules show. A
    /// pattern too slow to try holds the message back, whichever list it's in.
    func match(_ screen: String?) -> Bool {
        guard let rules = self else { return true }
        if rules.exclude?.contains(where: { $0.matches(screen, unsure: true) }) == true { return false }
        guard let include = rules.include else { return true }
        return include.contains { $0.matches(screen, unsure: false) }
    }
}

extension ScreenRule {
    /// Whether `screen` is the one this rule names: the whole name, an asterisk standing
    /// for any text, or a regular expression. `unsure` for an expression too slow to say.
    func matches(_ screen: String?, unsure: Bool) -> Bool {
        guard let screen else { return false }
        guard let pattern else { return screen == value }
        return pattern.matches(screen, within: 0.05) ?? unsure
    }
}

private extension NSRegularExpression {
    /// Whether it matches in `text`; nil when it can't say within about `seconds`, as one
    /// that goes back over the text again and again (`^(a+)+$`), which would otherwise hold
    /// up every message.
    func matches(_ text: String, within seconds: Double) -> Bool? {
        let deadline = uptime() + seconds
        var found: Bool? = false
        enumerateMatches(in: text, options: .reportProgress, range: NSRange(text.startIndex..., in: text)) { match, flags, stop in
            if match != nil {
                found = true
            } else if flags.contains(.internalError) || uptime() > deadline {
                found = nil
            } else {
                return
            }
            stop.pointee = true
        }
        return found
    }
}

extension InAppMessage {
    /// Where on screen it goes: one message at a time in each (format 5.1).
    var slot: String {
        switch display.mode {
        case .modal, .fullscreen: return "screen"
        case .banner: return "banner:\(display.position)"
        case .inline: return "placement:\(display.placementId ?? "")"
        case .tooltip: return "element:\(elementId(on: steps[0].id) ?? "")"
        }
    }

    /// Whether step `stepId` may show on `screen`: on one of the step's own screens if it
    /// has them, otherwise the message's; `onDemand` (asked for by the app or another
    /// message), on any screen the step doesn't limit. As the web does.
    func fits(_ stepId: String, on screen: String?, onDemand: Bool = false) -> Bool {
        if let own = step(stepId)?.screens { return Optional(ScreenRules(include: own, exclude: nil)).match(screen) }
        return onDemand || screens.match(screen)
    }

    /// Whether what it's drawn in or beside is on screen: a placement, or a tooltip's
    /// element, for step `stepId`.
    /// A tour being `resumed` may scroll to its element.
    func anchorPresent(_ stepId: String, in scene: InAppScene, resumed: Bool) -> Bool {
        switch display.mode {
        case .inline: return scene.hasPlacement(display.placementId ?? "")
        case .tooltip: return elementId(on: stepId).map(resumed ? scene.canReach : scene.hasElement) ?? false
        default: return true
        }
    }
}
