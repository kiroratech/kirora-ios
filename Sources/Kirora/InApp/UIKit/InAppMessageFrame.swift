#if canImport(UIKit) && !os(watchOS)
import UIKit

/// What a message is drawn in, by its display mode (format 5): the cover, the card with its
/// close button and edge, what scrolls inside it, and the last buttons kept in view below.
/// It draws no step itself and decides nothing: see ``InAppMessageController``.
@MainActor
final class InAppMessageFrame {
    /// A banner or tooltip is at most this share of the safe area's height, as on the web.
    static let shortShare: CGFloat = 0.4

    let message: InAppMessage
    let style: InAppStyle
    let overlay = UIView()
    let card = InAppBoxView()
    let scroll = InAppStepScrollView()
    let content = UIStackView()
    /// The step count, which the step's root takes first.
    let progress = UILabel()
    private let close = InAppButton(type: .custom)
    private let closeDisc = UIView()
    /// Behind the close button is the theme's background, not another colour or a gradient.
    private var isCloseOnGradient = false
    private let clip = InAppBoxView()
    private let fade = InAppFadeView()
    /// A box over the app keeps its last buttons in view below the rest, under a rule that
    /// shows while the rest scrolls.
    private let footer = UIStackView()
    private let footerRule = UIView()
    private let footerHolder = UIView()
    private var footerView: UIView?
    private var spotlight: CAShapeLayer?

    var onClose: () -> Void = {}
    var onOutsideTap: () -> Void = {}
    /// The step became taller or shorter: a tab, a problem or the text size changed.
    var onContentResize: () -> Void = {}
    private var contentHeight: CGFloat = 0

    init(_ message: InAppMessage, style: InAppStyle) {
        self.message = message
        self.style = style
    }

    private var mode: InAppMessage.Mode { message.display.mode }

    /// Adds the cover and the card to `host`, empty.
    func build(in host: UIView) {
        let display = message.display
        // The cover behind a modal or a tooltip's spotlight; none behind the rest.
        if mode == .modal || (mode == .tooltip && display.spotlight != nil) {
            overlay.backgroundColor = mode == .modal ? UIColor(display.overlay ?? RGBA.black.with(alpha: 0.5)) : .clear
            host.addSubview(overlay)
            pinEdges(overlay, to: host)
            overlay.addGestureRecognizer(InAppTap { [weak self] in self?.onOutsideTap() })
            overlay.isAccessibilityElement = false
        }
        if mode == .tooltip, let spot = display.spotlight {
            let layer = CAShapeLayer()
            layer.fillRule = .evenOdd
            layer.fillColor = UIColor(spot.overlay).cgColor
            overlay.layer.addSublayer(layer)
            spotlight = layer
        }

        // A tooltip's shadow is enough in dark mode.
        card.darkEdge = mode != .tooltip
        card.clipsToBounds = false
        card.onFillChange = { [weak self] in self?.updateCloseColor() }
        card.translatesAutoresizingMaskIntoConstraints = false
        card.accessibilityViewIsModal = mode.interrupts
        // VoiceOver reads the message in its own language.
        card.accessibilityLanguage = message.language
        host.addSubview(card)

        // What scrolls, clipped to the card's corners.
        clip.clipsToBounds = true
        card.addSubview(clip)
        pinEdges(clip, to: card)

        // A banner or an inline card has its close beside the words, a tooltip above them, and
        // the rest over the top corner, with no row of its own.
        let beside = mode == .banner || mode == .inline
        let over = mode.interrupts
        let column = UIStackView()
        column.axis = beside ? .horizontal : .vertical
        column.alignment = beside ? .top : .fill
        clip.addSubview(column)
        // Inside the safe area on every side: in landscape, the sides keep clear of the
        // sensor housing too.
        let edges: any LayoutEdges = mode == .fullscreen ? clip.safeAreaLayoutGuide : clip
        pinEdges(column, to: edges)

        var closeHolder: UIView?
        if display.closable {
            close.setImage(closeCross, for: .normal)
            close.layer.cornerRadius = 10
            // English, as the SDK has no words of the message's own (format 5.7).
            close.accessibilityLabel = "Close"
            close.onTap = { [weak self] in self?.onClose() }
            close.widthAnchor.constraint(equalToConstant: 44).isActive = true
            close.heightAnchor.constraint(equalToConstant: 44).isActive = true
            if over {
                putCloseOver(clip, column: column, edges: edges)
            } else {
                let bar = UIStackView(arrangedSubviews: beside ? [close] : [UIView(), close])
                bar.axis = .horizontal
                bar.isLayoutMarginsRelativeArrangement = true
                bar.insetsLayoutMarginsFromSafeArea = false
                bar.layoutMargins = UIEdgeInsets(top: closeInset, left: closeInset, bottom: beside ? closeInset : 0, right: closeInset)
                if beside { closeHolder = bar } else { column.addArrangedSubview(bar) }
            }
        }

        scroll.alwaysBounceVertical = false
        // The frame is inside the safe area already, or in the app's page.
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.keyboardDismissMode = .interactive
        scroll.onLayout = { [weak self] in self?.scrolled() }
        column.addArrangedSubview(scroll)
        if let closeHolder { column.addArrangedSubview(closeHolder) }
        content.axis = .vertical
        content.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(content)
        // Never wider than the frame; on a full screen at most 560, in the middle.
        let wide = content.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor)
        wide.priority = mode == .fullscreen ? .defaultHigh : .required
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            content.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            content.centerXAnchor.constraint(equalTo: scroll.contentLayoutGuide.centerXAnchor),
            scroll.contentLayoutGuide.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            content.widthAnchor.constraint(lessThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor),
            wide,
        ])
        if mode == .fullscreen { content.widthAnchor.constraint(lessThanOrEqualToConstant: 560).isActive = true }
        // As tall as the content, up to what the frame allows; then it scrolls. Weaker than
        // anything in the content resists being squashed (750, or 749 in a holder), or a
        // label would give up its height rather than the message scroll. A full screen's
        // fills it, its last buttons at the bottom.
        let fit = scroll.heightAnchor.constraint(equalTo: content.heightAnchor)
        fit.priority = mode == .fullscreen ? .defaultLow - 10 : .defaultLow + 10
        fit.isActive = true
        if mode.interrupts {
            footerRule.backgroundColor = style.divider
            footerRule.heightAnchor.constraint(equalToConstant: 1).isActive = true
            footer.axis = .vertical
            footer.addArrangedSubview(footerRule)
            footer.addArrangedSubview(footerHolder)
            footer.setContentHuggingPriority(.required, for: .vertical)
            footer.setContentCompressionResistancePriority(.required, for: .vertical)
            footer.isHidden = true
            column.addArrangedSubview(footer)
            // When it scrolls, the words fade into the background at the bottom.
            fade.isUserInteractionEnabled = false
            fade.translatesAutoresizingMaskIntoConstraints = false
            column.addSubview(fade)
            NSLayoutConstraint.activate([
                fade.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
                fade.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
                fade.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
                fade.heightAnchor.constraint(equalToConstant: 40),
            ])
        }

        // The step count, first in the step, at the start (the steps boards).
        progress.font = style.font(size: 14, weight: .medium, style: .footnote)
        progress.textColor = style.mutedText
        progress.textAlignment = .natural
        progress.adjustsFontForContentSizeCategory = true
        progress.numberOfLines = 0

        place(in: host)
        card.direct(rightToLeft: message.rightToLeft)
    }

    /// The close button over the top corner of what scrolls (correction 24), on a
    /// disc of the card's colour, so it stands out from a picture or words scrolled under it.
    private func putCloseOver(_ clip: UIView, column: UIView, edges: any LayoutEdges) {
        closeDisc.isUserInteractionEnabled = false
        closeDisc.layer.cornerRadius = 16
        clip.addSubview(closeDisc)
        clip.addSubview(close)
        // Read first, as when it had its own row.
        clip.accessibilityElements = [close, column]
        for view in [close, closeDisc] { view.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            close.topAnchor.constraint(equalTo: edges.topAnchor, constant: closeInset),
            close.trailingAnchor.constraint(equalTo: edges.trailingAnchor, constant: -closeInset),
            // A message of one short line is still tall enough for it.
            close.bottomAnchor.constraint(lessThanOrEqualTo: edges.bottomAnchor, constant: -closeInset),
            closeDisc.centerXAnchor.constraint(equalTo: close.centerXAnchor), closeDisc.centerYAnchor.constraint(equalTo: close.centerYAnchor),
            closeDisc.widthAnchor.constraint(equalToConstant: 32), closeDisc.heightAnchor.constraint(equalToConstant: 32),
        ])
    }

    /// The close button's distance from the card's edges.
    private var closeInset: CGFloat { mode == .fullscreen ? 8 : 4 }

    /// The step's first words must keep clear of the close button.
    var closeIsOverContent: Bool { close.superview != nil && mode.interrupts }

    /// Keeps the step clear of all of the close button that can be tapped: what's first ends
    /// before it or starts below it, unless it's a picture, and what follows starts below it.
    func keepClear(_ underClose: InAppComponentBuilder.ContentUnderClose) {
        // From the content's top, which scrolls, not from the button, which doesn't.
        let below = closeInset + 44
        if underClose.place == .below {
            underClose.view.topAnchor.constraint(greaterThanOrEqualTo: content.topAnchor, constant: below).isActive = true
        } else {
            if underClose.place != .under {
                let before = underClose.view.trailingAnchor.constraint(lessThanOrEqualTo: close.leadingAnchor)
                // Above a long word's or a fixed width's priority (999), but below what can't
                // be made narrower, such as a row of fixed widths, which runs under it.
                before.priority = UILayoutPriority(999.5)
                before.isActive = true
            }
            guard underClose.place != .aside else { return }
            underClose.holder.bottomAnchor.constraint(greaterThanOrEqualTo: content.topAnchor, constant: below - underClose.gap).isActive = true
        }
    }

    /// Where the card sits, by mode (format 5.3): sizes, margins and position.
    private func place(in host: UIView) {
        let safe = host.safeAreaLayoutGuide
        var constraints: [NSLayoutConstraint] = []
        func atMost(_ anchor: NSLayoutDimension, _ value: CGFloat) {
            constraints.append(anchor.constraint(lessThanOrEqualToConstant: value))
        }
        switch mode {
        case .modal:
            atMost(card.widthAnchor, CGFloat(message.display.maxWidth ?? 400))
            let wide = card.widthAnchor.constraint(equalTo: safe.widthAnchor, constant: -48)
            wide.priority = .defaultHigh
            constraints += [
                wide, card.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
                card.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: 24),
                // At most 85% of the screen, and inside its safe area.
                card.heightAnchor.constraint(lessThanOrEqualTo: host.heightAnchor, multiplier: 0.85),
                card.topAnchor.constraint(greaterThanOrEqualTo: safe.topAnchor, constant: 8),
                card.bottomAnchor.constraint(lessThanOrEqualTo: safe.bottomAnchor, constant: -8),
            ]
            let position: NSLayoutConstraint
            switch message.display.position {
            case "top": position = card.topAnchor.constraint(equalTo: safe.topAnchor, constant: 24)
            case "bottom": position = card.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -24)
            default: position = card.centerYAnchor.constraint(equalTo: safe.centerYAnchor)
            }
            // Gives way to staying inside the safe area, which the keyboard makes smaller.
            position.priority = .required - 1
            constraints.append(position)
        case .fullscreen, .inline:
            pinEdges(card, to: host)
        case .banner:
            atMost(card.widthAnchor, 600)
            let wide = card.widthAnchor.constraint(equalTo: safe.widthAnchor, constant: -24)
            wide.priority = .defaultHigh
            let edge = message.display.position == "bottom"
                ? card.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -12)
                : card.topAnchor.constraint(equalTo: safe.topAnchor, constant: 12)
            constraints += [
                wide, card.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
                // Of the window's safe area, which the keyboard doesn't make smaller.
                card.heightAnchor.constraint(lessThanOrEqualTo: (host.window ?? host).safeAreaLayoutGuide.heightAnchor, multiplier: Self.shortShare),
                edge,
            ]
        case .tooltip:
            // Positioned beside its element as it moves: see ``InAppTooltipPlacer``.
            atMost(card.widthAnchor, 280)
            card.translatesAutoresizingMaskIntoConstraints = true
        }
        NSLayoutConstraint.activate(constraints)
    }

    /// The message's edge: the root's border when it sets one; otherwise a 1 point edge in
    /// the page (inline), or none. Boxes over the app keep their shadow.
    func setBorder(_ border: Box?) {
        let shadow: Shadow = mode == .inline || mode == .fullscreen ? .none : .large
        if let border {
            card.applyEffects(Effects(borderWidth: border.effects.borderWidth, dashed: border.effects.dashed, shadow: shadow), borderColor: style.color(border.borderColor))
        } else if mode == .inline {
            card.applyEffects(Effects(borderWidth: 1), borderColor: style.text.withAlphaComponent(0.15))
        } else {
            card.applyEffects(Effects(shadow: shadow), borderColor: nil)
        }
    }

    /// The card's colour, gradient and corners: the root's own, or the theme's. Set before
    /// the border, which it clears.
    func setFill(_ root: Box) {
        var box = root
        // A name the theme doesn't have is no colour: never words with nothing behind them.
        if style.color(box.backgroundColor) == nil { box.backgroundColor = .named("background") }
        if mode == .fullscreen { box.borderRadius = 0 } else if box.borderRadius == 0 { box.borderRadius = style.theme.borderRadius }
        card.apply(box, style: style)
        clip.apply(Box(borderRadius: box.borderRadius), style: style)
        // Near enough to a gradient's at the foot, as on the web.
        let background = card.backgroundColor ?? style.background
        fade.colors = background
        closeDisc.backgroundColor = background.withAlphaComponent(0.85)
        // The disc covers a gradient. The card is laid out next, which updates the close's colour.
        isCloseOnGradient = box.gradient != nil && !closeIsOverContent
    }

    /// The close button's colour (correction 24), from what's drawn behind its centre: the
    /// card's gradient there, or the card's colour, which its disc has too. On the theme's
    /// background as shown now, the text at 60%; on anything else, 80% of whichever of the
    /// text and the button text stands out more.
    private func updateCloseColor() {
        let traits = card.traitCollection
        func shown(_ color: UIColor) -> RGBA { RGBA(color.resolvedColor(with: traits)) }
        guard let fill = isCloseOnGradient ? card.fillColor(at: closeCenter) : card.backgroundColor,
              isCloseOnGradient || shown(fill) != shown(style.background) else {
            close.tintColor = style.text.withAlphaComponent(0.6)
            return
        }
        let behind = shown(fill)
        let isTextClearer = shown(style.text).contrast(with: behind) >= shown(style.buttonText).contrast(with: behind)
        close.tintColor = (isTextClearer ? style.text : style.buttonText).withAlphaComponent(0.8)
    }

    /// The close button's centre in the card, for a mode that draws it on the card itself.
    private var closeCenter: CGPoint {
        let fromEdge = closeInset + 44 / 2
        return CGPoint(x: message.rightToLeft ? fromEdge : card.bounds.width - fromEdge, y: fromEdge)
    }

    /// Keeps `buttons` in view below what scrolls; nil for none.
    func setFooter(_ buttons: UIView?) {
        footerView?.removeFromSuperview()
        footerView = buttons
        footer.isHidden = buttons == nil
        guard let buttons else { return }
        buttons.translatesAutoresizingMaskIntoConstraints = false
        footerHolder.addSubview(buttons)
        // As wide as the content: on a full screen at most 560, in the middle.
        let wide = buttons.widthAnchor.constraint(equalTo: footerHolder.widthAnchor)
        wide.priority = .defaultHigh
        NSLayoutConstraint.activate([
            buttons.topAnchor.constraint(equalTo: footerHolder.topAnchor),
            buttons.bottomAnchor.constraint(equalTo: footerHolder.bottomAnchor),
            buttons.centerXAnchor.constraint(equalTo: footerHolder.centerXAnchor),
            buttons.widthAnchor.constraint(lessThanOrEqualTo: footerHolder.widthAnchor),
            buttons.widthAnchor.constraint(lessThanOrEqualToConstant: mode == .fullscreen ? 560 : 10_000),
            wide,
        ])
        buttons.direct(rightToLeft: message.rightToLeft)
    }

    /// The last buttons take more than a third of a card whose words scroll: too much, so
    /// they scroll with the words, as on the web.
    var footerIsTooTall: Bool {
        footerView != nil && scrolls && footer.bounds.height > card.bounds.height / 3
    }

    private var scrolls: Bool { scroll.contentSize.height > scroll.bounds.height + 1 }

    /// The spotlight's hole, around `target` in the host.
    func light(_ target: CGRect) {
        guard let spot = message.display.spotlight, let spotlight else { return }
        let hole = target.insetBy(dx: -CGFloat(spot.padding), dy: -CGFloat(spot.padding))
        let path = UIBezierPath(rect: overlay.bounds)
        path.append(UIBezierPath(roundedRect: hole, cornerRadius: CGFloat(spot.borderRadius)))
        spotlight.frame = overlay.bounds
        spotlight.path = path.cgPath
    }

    /// Laid out or scrolled.
    private func scrolled() {
        updateFade()
        guard scroll.contentSize.height != contentHeight else { return }
        contentHeight = scroll.contentSize.height
        onContentResize()
    }

    /// The fade shows while there's more to scroll to below.
    private func updateFade() {
        guard fade.superview != nil else { return }
        let below = scroll.contentSize.height - scroll.bounds.height - scroll.contentOffset.y
        fade.isHidden = below <= 1
        // The rule over the last buttons only while the rest scrolls; drawn or not, it
        // keeps its place, so showing it never changes what fits.
        footerRule.alpha = scrolls ? 1 : 0
    }

    /// While a step slides, it's kept to the card.
    func clipsSteps(_ clips: Bool) {
        content.clipsToBounds = clips
    }
}

/// What scrolls in a card; says when it's been laid out or scrolled, as its content can
/// change size with no scroll.
final class InAppStepScrollView: UIScrollView {
    var onLayout: () -> Void = {}

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout()
    }
}

/// The background colour fading in over the last 40 points of what scrolls.
final class InAppFadeView: UIView {
    var colors: UIColor = .clear { didSet { refresh() } }
    private let gradient = CAGradientLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.addSublayer(gradient)
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        gradient.frame = bounds
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        refresh()
    }

    private func refresh() {
        let color = colors.resolvedColor(with: traitCollection)
        gradient.colors = [color.withAlphaComponent(0).cgColor, color.cgColor]
    }
}

/// The close button's cross: 10 points, its lines 2 wide with round ends, drawn in the
/// button's tint.
@MainActor
private let closeCross: UIImage = UIGraphicsImageRenderer(size: CGSize(width: 10, height: 10)).image { context in
    let path = UIBezierPath()
    path.move(to: CGPoint(x: 1, y: 1))
    path.addLine(to: CGPoint(x: 9, y: 9))
    path.move(to: CGPoint(x: 9, y: 1))
    path.addLine(to: CGPoint(x: 1, y: 9))
    path.lineWidth = 2
    path.lineCapStyle = .round
    UIColor.black.setStroke()
    path.stroke()
}.withRenderingMode(.alwaysTemplate)
#endif
