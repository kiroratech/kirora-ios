#if canImport(UIKit) && !os(watchOS)
import UIKit

/// The theme as UIKit draws it: colours that follow dark mode, and fonts that follow the
/// user's text size (format 8).
@MainActor
struct InAppStyle {
    let theme: InAppTheme
    let rightToLeft: Bool

    /// Insets by start and end, placed by the message's direction: content insets don't
    /// flip in a right-to-left language by themselves.
    func insets(top: CGFloat, start: CGFloat, bottom: CGFloat, end: CGFloat) -> UIEdgeInsets {
        rightToLeft
            ? UIEdgeInsets(top: top, left: end, bottom: bottom, right: start)
            : UIEdgeInsets(top: top, left: start, bottom: bottom, right: end)
    }

    func insets(_ padding: Insets) -> UIEdgeInsets {
        insets(top: CGFloat(padding.top), start: CGFloat(padding.start), bottom: CGFloat(padding.bottom), end: CGFloat(padding.end))
    }

    // MARK: Colours

    /// `value`, changing with dark mode; nil for a theme colour the theme doesn't have.
    func color(_ value: ColorValue?) -> UIColor? {
        guard let value else { return nil }
        switch value {
        case .exact(let rgba): return UIColor(rgba)
        case .named(let name):
            guard let pair = theme.colors[name] else { return fallback(name) }
            return UIColor.dynamic(light: pair.light, dark: pair.dark)
        }
    }

    /// The optional theme colours, worked out from the others when the theme leaves them
    /// out, wherever they're named.
    private func fallback(_ name: String) -> UIColor? {
        switch name {
        case "border": return text.withAlphaComponent(0.5)
        case "divider": return text.withAlphaComponent(0.15)
        case "accentSoft": return accent.withAlphaComponent(0.12)
        case "mutedText": return text.withAlphaComponent(0.65)
        default: return nil
        }
    }

    func named(_ name: String) -> UIColor { color(.named(name)) ?? .label }

    var background: UIColor { named("background") }
    var text: UIColor { named("text") }
    var accent: UIColor { named("accent") }
    var buttonText: UIColor { named("buttonText") }
    var error: UIColor { named("error") }
    /// Linked words in text, never a button's (format 8.4).
    var link: UIColor { color(.named("link")) ?? accent }
    /// A divider's line: the theme's `divider`, or the text at 15%. Never a control's edge.
    var divider: UIColor { named("divider") }
    /// A field's edge: the theme's `border`, or the text at half.
    var border: UIColor { named("border") }
    /// A chosen option's fill: the theme's `accentSoft`, or the accent at 12%.
    var accentSoft: UIColor { named("accentSoft") }
    /// The theme's `mutedText`, or the text at 65%.
    var mutedText: UIColor { named("mutedText") }

    // MARK: Fonts

    /// A font of `size` points at the theme's base of 16, scaled with the user's text size.
    func font(size: Double, weight: FontWeight = .regular, family: String? = nil, style: UIFont.TextStyle = .body) -> UIFont {
        let points = CGFloat(size * Double(theme.baseFontSize) / 16)
        let uiWeight: UIFont.Weight
        switch weight {
        case .regular: uiWeight = .regular
        case .medium: uiWeight = .medium
        case .semibold: uiWeight = .semibold
        case .bold: uiWeight = .bold
        }
        let base: UIFont
        switch family ?? theme.fontFamily {
        case "monospace"?:
            base = UIFont.monospacedSystemFont(ofSize: points, weight: uiWeight)
        case let name? where !name.isEmpty:
            // A font the app bundles, by its name; the system's otherwise.
            if let custom = UIFont(name: name, size: points) {
                base = weight == .bold || weight == .semibold ? custom.bold() : custom
            } else {
                base = .systemFont(ofSize: points, weight: uiWeight)
            }
        default:
            base = .systemFont(ofSize: points, weight: uiWeight)
        }
        return UIFontMetrics(forTextStyle: style).scaledFont(for: base)
    }

    /// The words of a text, button, label or list, as `style` and the variant set them.
    func attributes(_ style: TextStyle, size: Double, weight: FontWeight, lineHeight: Double, color: UIColor, align: TextAlign = .start) -> [NSAttributedString.Key: Any] {
        let font = self.font(size: Double(style.fontSize ?? Int(size)), weight: style.fontWeight ?? weight, family: style.fontFamily)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = CGFloat(style.lineHeight ?? lineHeight) / 1.2
        paragraph.alignment = nsAlignment(align)
        paragraph.baseWritingDirection = rightToLeft ? .rightToLeft : .leftToRight
        paragraph.lineBreakMode = .byWordWrapping
        var attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: self.color(style.textColor) ?? color, .paragraphStyle: paragraph,
        ]
        if let spacing = style.letterSpacing { attributes[.kern] = CGFloat(spacing) }
        if style.underline == true { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if style.lineThrough == true { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        return attributes
    }

    /// `text` as `style` says: upper case if it asks.
    func words(_ text: String, _ style: TextStyle) -> String {
        style.uppercase == true ? text.uppercased() : text
    }

    func nsAlignment(_ align: TextAlign) -> NSTextAlignment {
        switch align {
        case .start: return .natural
        case .center: return .center
        case .end: return rightToLeft ? .left : .right
        }
    }
}

extension [NSAttributedString.Key: Any] {
    /// For a label that makes its words smaller to fit: their own paragraph style overrides
    /// the label's, and words that wrap aren't made smaller.
    var onOneLine: Self {
        guard let paragraph = (self[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle else { return self }
        paragraph.lineBreakMode = .byTruncatingTail
        return merging([.paragraphStyle: paragraph]) { $1 }
    }
}

extension NSAttributedString {
    /// Half of the height its line height adds to a line, to a whole pixel. UIKit adds it all
    /// above the letters, so words moved up by this much sit in the middle of their line, as
    /// on the web.
    func halfAddedLineHeight(displayScale: CGFloat) -> CGFloat {
        guard length > 0, let font = attribute(.font, at: 0, effectiveRange: nil) as? UIFont,
              let paragraph = attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle, paragraph.lineHeightMultiple > 0 else { return 0 }
        let half = font.lineHeight * (paragraph.lineHeightMultiple - 1) / 2
        let scale = max(displayScale, 1)
        return (half * scale).rounded() / scale
    }
}

extension UIColor {
    convenience init(_ rgba: RGBA) {
        self.init(red: CGFloat(rgba.red), green: CGFloat(rgba.green), blue: CGFloat(rgba.blue), alpha: CGFloat(rgba.alpha))
    }

    static func dynamic(light: RGBA, dark: RGBA) -> UIColor {
        UIColor { traits in UIColor(traits.userInterfaceStyle == .dark ? dark : light) }
    }

    /// This colour and `share` (0 to 1) of `other`, channel by channel, as a gradient mixes them.
    fileprivate func mixed(with other: UIColor, share: CGFloat) -> UIColor {
        var from: (red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) = (0, 0, 0, 0), to = from
        getRed(&from.red, green: &from.green, blue: &from.blue, alpha: &from.alpha)
        other.getRed(&to.red, green: &to.green, blue: &to.blue, alpha: &to.alpha)
        func mix(_ from: CGFloat, _ to: CGFloat) -> CGFloat { from + (to - from) * share }
        return UIColor(red: mix(from.red, to.red), green: mix(from.green, to.green), blue: mix(from.blue, to.blue), alpha: mix(from.alpha, to.alpha))
    }
}

extension UIFont {
    fileprivate func bold() -> UIFont {
        fontDescriptor.withSymbolicTraits(.traitBold).map { UIFont(descriptor: $0, size: pointSize) } ?? self
    }
}

/// A view drawn as a box says (format 6.2): fill or gradient, edge, corners, shadow and
/// opacity. Its colours follow dark mode, as layers' don't by themselves.
@MainActor
class InAppBoxView: UIView {
    private var gradient: CAGradientLayer?
    private var gradientSpec: Gradient?
    private var dashes: CAShapeLayer?
    private var borderColorValue: UIColor?
    private var shadow = Shadow.none
    private var style: InAppStyle?
    /// The style it was drawn in, for what's inside it.
    var boxStyle: InAppStyle? { style }
    /// The edge the box asked for; a dark-mode edge is only added without one.
    private var ownBorderWidth: CGFloat = 0
    /// Whether a raised box takes a faint edge in dark mode.
    var darkEdge = true
    /// The radius asked for; drawn at most half the shorter side, as CSS does, since
    /// continuous corners past that draw a bow tie.
    private(set) var radius: CGFloat = 0
    /// Its size, or light or dark mode, may have changed, and with them its colour at a point.
    var onFillChange: () -> Void = {}

    override init(frame: CGRect) {
        super.init(frame: frame)
        // Its padding is the message's own. An inline message under the app's bars would
        // otherwise grow by their height, and be measured again and again.
        insetsLayoutMarginsFromSafeArea = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func apply(_ box: Box, style: InAppStyle, defaultBorder: UIColor? = nil) {
        self.style = style
        backgroundColor = style.color(box.backgroundColor)
        radius = CGFloat(box.borderRadius)
        layer.cornerRadius = radius
        layer.cornerCurve = .continuous
        applyEffects(box.effects, borderColor: style.color(box.borderColor) ?? defaultBorder)
        gradientSpec = box.gradient
        if box.gradient == nil {
            // The step before this one had one.
            gradient?.removeFromSuperlayer()
            gradient = nil
        } else if gradient == nil {
            let layer = CAGradientLayer()
            self.layer.insertSublayer(layer, at: 0)
            gradient = layer
        }
        layoutMargins = style.insets(box.padding)
        refreshColors()
        // The corners and the gradient follow the size.
        setNeedsLayout()
    }

    func applyEffects(_ effects: Effects, borderColor: UIColor?) {
        let width = CGFloat(effects.borderWidth ?? (borderColor == nil ? 0 : 1))
        borderColorValue = borderColor ?? style?.text
        shadow = effects.shadow
        if effects.dashed, width > 0 {
            let dashes = self.dashes ?? CAShapeLayer()
            dashes.lineWidth = width
            dashes.lineDashPattern = [NSNumber(value: Double(width * 3)), NSNumber(value: Double(width * 2))]
            dashes.fillColor = nil
            if self.dashes == nil { layer.addSublayer(dashes) }
            self.dashes = dashes
            layer.borderWidth = 0
        } else {
            // The step before this one had them.
            dashes?.removeFromSuperlayer()
            dashes = nil
            layer.borderWidth = width
        }
        ownBorderWidth = effects.dashed ? 0 : width
        if let opacity = effects.opacity { alpha = CGFloat(opacity) }
        refreshColors()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        round(layer, radius)
        gradient?.frame = bounds
        placeGradient()
        gradient?.cornerRadius = layer.cornerRadius
        gradient?.cornerCurve = layer.cornerCurve
        dashes?.frame = bounds
        dashes?.path = UIBezierPath(roundedRect: bounds.insetBy(dx: (dashes?.lineWidth ?? 0) / 2, dy: (dashes?.lineWidth ?? 0) / 2), cornerRadius: layer.cornerRadius).cgPath
        if shadow != .none { layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: layer.cornerRadius).cgPath }
        onFillChange()
    }

    /// The colour drawn at `point`: the gradient's there, if it has one, over the plain fill.
    func fillColor(at point: CGPoint) -> UIColor? {
        let fill = backgroundColor?.resolvedColor(with: traitCollection)
        guard let gradient, let stops = gradientSpec?.stops, let style, let first = stops.first, let last = stops.last else { return fill }
        layoutIfNeeded()
        // How far along the gradient's line the point is, from 0 to 100, as its stops are.
        let start = gradient.startPoint
        let line = CGVector(dx: gradient.endPoint.x - start.x, dy: gradient.endPoint.y - start.y)
        let lengthSquared = line.dx * line.dx + line.dy * line.dy
        guard lengthSquared > 0, bounds.width > 0, bounds.height > 0 else { return fill }
        let at = ((point.x / bounds.width - start.x) * line.dx + (point.y / bounds.height - start.y) * line.dy) / lengthSquared * 100
        let next = stops.first { CGFloat($0.at) >= at } ?? last
        let previous = stops.last { CGFloat($0.at) < at } ?? first
        let share = next.at > previous.at ? (at - CGFloat(previous.at)) / CGFloat(next.at - previous.at) : 0
        func resolved(_ color: ColorValue) -> UIColor { (style.color(color) ?? .clear).resolvedColor(with: traitCollection) }
        let color = resolved(previous.color).mixed(with: resolved(next.color), share: share)
        guard let fill else { return color }
        return fill.mixed(with: color.withAlphaComponent(1), share: color.cgColor.alpha)
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        guard traitCollection.hasDifferentColorAppearance(comparedTo: previous) else { return }
        refreshColors()
        onFillChange()
    }

    /// Layers take fixed colours: set again for the current mode.
    private func refreshColors() {
        let traits = traitCollection
        layer.borderColor = borderColorValue?.resolvedColor(with: traits).cgColor
        dashes?.strokeColor = borderColorValue?.resolvedColor(with: traits).cgColor
        if let spec = gradientSpec, let style, let gradient {
            gradient.colors = spec.stops.map { (style.color($0.color) ?? .clear).resolvedColor(with: traits).cgColor }
            gradient.locations = spec.stops.map { NSNumber(value: Double($0.at) / 100) }
        }
        let dark = traits.userInterfaceStyle == .dark
        // In dark mode a raised box has a faint edge, as its shadow hardly shows.
        if shadow != .none, ownBorderWidth == 0, darkEdge, let style {
            layer.borderWidth = dark ? 1 : 0
            layer.borderColor = style.text.withAlphaComponent(0.08).resolvedColor(with: traits).cgColor
        }
        switch shadow {
        case .none: layer.shadowOpacity = 0
        case .small: setShadow(radius: 1, y: 1, opacity: dark ? 0.4 : 0.08)
        case .medium: setShadow(radius: 6, y: 4, opacity: dark ? 0.45 : 0.12)
        case .large: setShadow(radius: 16, y: 12, opacity: dark ? 0.5 : 0.18)
        }
    }

    /// A CSS angle, 0 towards the top and clockwise, whatever the box's shape: the line is
    /// as long as takes the first and last colours to the corners.
    private func placeGradient() {
        guard let gradient, let angle = gradientSpec?.angle, bounds.width > 0, bounds.height > 0 else { return }
        let radians = Double(angle) * .pi / 180
        let (width, height) = (Double(bounds.width), Double(bounds.height))
        let length = abs(width * sin(radians)) + abs(height * cos(radians))
        // The layer draws it in a unit square, then stretches that to the box, which would
        // turn a slanted one: so the line is the one that's right once stretched.
        let across = width * sin(radians) / length, down = -height * cos(radians) / length
        let squared = across * across + down * down
        let dx = across / squared / 2, dy = down / squared / 2
        gradient.startPoint = CGPoint(x: 0.5 - dx, y: 0.5 - dy)
        gradient.endPoint = CGPoint(x: 0.5 + dx, y: 0.5 + dy)
    }

    private func setShadow(radius: CGFloat, y: CGFloat, opacity: Float) {
        layer.shadowColor = traitCollection.userInterfaceStyle == .dark ? UIColor.black.cgColor : UIColor(red: 10 / 255, green: 14 / 255, blue: 24 / 255, alpha: 1).cgColor
        layer.shadowRadius = radius
        layer.shadowOffset = CGSize(width: 0, height: y)
        layer.shadowOpacity = opacity
        layer.masksToBounds = false
    }
}

/// The four edges a view and a layout guide both have.
@MainActor
protocol LayoutEdges {
    var topAnchor: NSLayoutYAxisAnchor { get }
    var bottomAnchor: NSLayoutYAxisAnchor { get }
    var leadingAnchor: NSLayoutXAxisAnchor { get }
    var trailingAnchor: NSLayoutXAxisAnchor { get }
}
extension UIView: LayoutEdges {}
extension UILayoutGuide: LayoutEdges {}

/// Pins `view` to `edges`: another view's, or its safe area's.
@MainActor
func pinEdges(_ view: UIView, to edges: any LayoutEdges) {
    view.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
        view.topAnchor.constraint(equalTo: edges.topAnchor), view.bottomAnchor.constraint(equalTo: edges.bottomAnchor),
        view.leadingAnchor.constraint(equalTo: edges.leadingAnchor), view.trailingAnchor.constraint(equalTo: edges.trailingAnchor),
    ])
}

/// Rounds `layer` by `wanted`, at most half its shorter side, as CSS does. Corners are
/// continuous, as iOS draws them, except on a pill or circle: continuous corners that meet
/// draw a bow tie or an octagon.
func round(_ layer: CALayer, _ wanted: CGFloat) {
    let half = min(layer.bounds.width, layer.bounds.height) / 2
    layer.cornerRadius = min(wanted, half)
    layer.cornerCurve = wanted >= half ? .circular : .continuous
}

extension UIView {
    /// Lays the view and everything in it out from right to left or left to right, whatever
    /// the app's direction: UIKit doesn't pass a forced direction down by itself.
    func direct(rightToLeft: Bool) {
        semanticContentAttribute = rightToLeft ? .forceRightToLeft : .forceLeftToRight
        for view in subviews { view.direct(rightToLeft: rightToLeft) }
    }

    /// Its size `width` wide, as tall as what's in it.
    func fitted(width: CGFloat) -> CGSize {
        systemLayoutSizeFitting(
            CGSize(width: width, height: 0), withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
        )
    }
}

extension RGBA {
    /// `color`, already resolved for light or dark mode.
    init(_ color: UIColor) {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        self.init(red: Double(red), green: Double(green), blue: Double(blue), alpha: Double(alpha))
    }
}

extension InboxLook {
    /// The inbox's style: its theme, left to right.
    var style: InAppStyle { InAppStyle(theme: theme, rightToLeft: false) }
}

extension Optional where Wrapped == InboxLook {
    /// Light or dark as the app says; as the device is, without a look.
    var interfaceStyle: UIUserInterfaceStyle { self?.colorScheme.interfaceStyle ?? .unspecified }
}

extension KiroraColorScheme {
    /// For `overrideUserInterfaceStyle`.
    var interfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: return .unspecified
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// Keeps a screen opened from a view, such as a sheet of options, in the view's light or
/// dark mode, whatever sets or changes it. The screen wouldn't follow by itself: it isn't
/// inside the view. Hidden in the view, which has one at most.
final class InterfaceStyleFollower: UIView {
    private weak var screen: UIViewController?

    /// Call before presenting `screen`.
    static func keep(_ screen: UIViewController, like view: UIView) {
        view.subviews.forEach { ($0 as? InterfaceStyleFollower)?.removeFromSuperview() }
        let follower = InterfaceStyleFollower()
        follower.isHidden = true
        follower.screen = screen
        view.addSubview(follower)
        screen.overrideUserInterfaceStyle = view.traitCollection.userInterfaceStyle
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        guard window != nil else { return }
        screen?.overrideUserInterfaceStyle = traitCollection.userInterfaceStyle
    }
}
#endif
