#if canImport(UIKit) && !os(watchOS)
import UIKit

/// Keeps a tooltip beside its element as it moves (format 5.5), with an arrow pointing at it
/// and the spotlight's hole around it; hidden while the element is scrolled out of view, as
/// on the web.
@MainActor
final class InAppTooltipPlacer {
    private let frame: InAppMessageFrame
    private let message: InAppMessage
    private weak var host: UIView?
    private let arrow = CAShapeLayer()
    private var link: CADisplayLink?
    /// What it was last placed for: placed again only when it changes.
    private var lastLayoutInput: TooltipLayoutInput?
    /// The step showing, whose element it's beside.
    private let stepId: () -> String
    /// The next step waits for its element, which may be scrolling in. The step showing stays
    /// by its own meanwhile, and takes no taps or typing.
    var waiting: () -> Bool = { false }
    /// It moved, or was hidden or shown again.
    var onMove: () -> Void = {}
    /// Its element left the screen for good: removed, or on a screen that's gone.
    var onElementGone: () -> Void = {}
    /// Its element is out of view.
    private(set) var isHidden = false

    init(_ frame: InAppMessageFrame, message: InAppMessage, host: UIView, stepId: @escaping () -> String) {
        self.frame = frame
        self.message = message
        self.host = host
        self.stepId = stepId
        frame.card.layer.addSublayer(arrow)
    }

    func start() {
        follow()
        let link = CADisplayLink(target: DisplayLinkTarget { [weak self] in self?.follow() }, selector: #selector(DisplayLinkTarget.tick))
        link.preferredFramesPerSecond = 30
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    /// Placed again now: its step or a problem in it changed.
    func placeAgain() {
        lastLayoutInput = nil
        measured = nil
        follow()
    }

    private func follow() {
        guard let host, let window = host.window else { return }
        let waiting = self.waiting()
        if frame.content.isUserInteractionEnabled == waiting {
            frame.content.isUserInteractionEnabled = !waiting
            if waiting { frame.card.endEditing(true) }
        }
        let element = InAppElements.attached(message.elementId(on: stepId()) ?? "")
        // Not gone while the next step waits: the display gives that one time, then ends the
        // tour itself.
        if element == nil, !waiting { return onElementGone() }
        let shows = InAppElements.onScreen(element)
        if shows == isHidden {
            isHidden = !shows
            frame.card.isHidden = isHidden
            frame.overlay.isHidden = isHidden
            lastLayoutInput = nil
            if isHidden { onMove() }
        }
        guard shows, let element else { return }
        let card = frame.card
        let target = element.convert(element.bounds, to: host)
        let layoutInput = TooltipLayoutInput(target: target, host: host.bounds, insets: host.safeAreaInsets, content: frame.scroll.contentSize, traits: card.traitCollection)
        guard layoutInput != lastLayoutInput else { return }
        lastLayoutInput = layoutInput
        let screen = host.bounds.inset(by: host.safeAreaInsets)
        let width = TooltipPlace.width(in: screen)
        // The screen it points at stays in view; its content scrolls inside. The keyboard
        // makes the safe area smaller, but not the share of the screen it may take.
        let most = host.bounds.inset(by: window.safeAreaInsets).height * InAppMessageFrame.shortShare
        let place = TooltipPlace.beside(
            target, preferred: message.step(stepId())?.target?.position ?? message.display.position, rightToLeft: message.rightToLeft,
            size: CGSize(width: width, height: min(height(at: width), most)), screen: screen
        )
        // Not by `frame`, which means nothing while its entrance scales it.
        card.bounds.size = place.frame.size
        card.center = CGPoint(x: place.frame.midX, y: place.frame.midY)
        drawArrow(place.side, target: target.offsetBy(dx: -place.frame.minX, dy: -place.frame.minY))
        frame.light(target)
        onMove()
    }

    /// What its height was measured for, and the height: measured again only when its content
    /// changes, not each time its element moves.
    private var measured: (width: CGFloat, content: CGSize, traits: UITraitCollection, height: CGFloat)?

    private func height(at width: CGFloat) -> CGFloat {
        let content = frame.scroll.contentSize, traits = frame.card.traitCollection
        if let measured, measured.width == width, measured.content == content, measured.traits == traits { return measured.height }
        let height = frame.card.fitted(width: width).height
        measured = (width, content, traits, height)
        return height
    }

    /// The arrow on the card's edge nearest `target`, the element in the card.
    private func drawArrow(_ side: TooltipSide, target: CGRect) {
        let card = frame.card, bounds = card.bounds
        let size: CGFloat = 10
        // Clear of the rounded corners as drawn; in the middle of a side too short for that.
        let corner = max(16, min(card.radius, min(bounds.width, bounds.height) / 2) + size)
        func along(_ target: CGFloat, _ length: CGFloat) -> CGFloat {
            length < corner * 2 ? length / 2 : min(max(target, corner), length - corner)
        }
        let x = along(target.midX, bounds.width), y = along(target.midY, bounds.height)
        // The middle of its base, and which way it points.
        let base: CGPoint, out: CGVector
        switch side {
        case .top: (base, out) = (CGPoint(x: x, y: bounds.maxY), CGVector(dx: 0, dy: size))
        case .bottom: (base, out) = (CGPoint(x: x, y: 0), CGVector(dx: 0, dy: -size))
        case .left: (base, out) = (CGPoint(x: bounds.maxX, y: y), CGVector(dx: size, dy: 0))
        case .right: (base, out) = (CGPoint(x: 0, y: y), CGVector(dx: -size, dy: 0))
        }
        // The card's colour where they meet, just inside its edge.
        arrow.fillColor = card.fillColor(at: CGPoint(x: base.x - out.dx / size, y: base.y - out.dy / size))?.cgColor
        let path = UIBezierPath()
        path.move(to: CGPoint(x: base.x - out.dy, y: base.y - out.dx))
        path.addLine(to: CGPoint(x: base.x + out.dx, y: base.y + out.dy))
        path.addLine(to: CGPoint(x: base.x + out.dy, y: base.y + out.dx))
        path.close()
        arrow.path = path.cgPath
    }
}

/// Where a tooltip was placed from: its element's frame, the screen, its content's size (a
/// tab or a problem shown changes it), and the traits its content is drawn with.
private struct TooltipLayoutInput: Equatable {
    let target: CGRect
    let host: CGRect
    let insets: UIEdgeInsets
    let content: CGSize
    let sizeCategory: UIContentSizeCategory
    let style: UIUserInterfaceStyle

    init(target: CGRect, host: CGRect, insets: UIEdgeInsets, content: CGSize, traits: UITraitCollection) {
        self.target = target
        self.host = host
        self.insets = insets
        self.content = content
        sizeCategory = traits.preferredContentSizeCategory
        style = traits.userInterfaceStyle
    }
}

/// A display link's target, which a link holds strongly.
@MainActor
private final class DisplayLinkTarget: NSObject {
    private let action: () -> Void

    init(_ action: @escaping () -> Void) { self.action = action }

    @objc func tick() { action() }
}
#endif
