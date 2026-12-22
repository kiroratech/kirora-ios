#if canImport(UIKit) && !os(watchOS)
import UIKit

/// Draws a step's components (format 6 and 7) as UIKit views, and the controls of its
/// questions. Every display mode draws its content with this.
@MainActor
final class InAppComponentBuilder {
    let style: InAppStyle
    let message: InAppMessage
    weak var display: InAppDisplay?
    /// The question views of the step drawn last, by question id, to show their problems.
    private(set) var questions: [String: InAppQuestionView] = [:]
    /// HTML documents still loading on this step.
    private(set) var html: [InAppHTMLView] = []
    /// The step's videos, paused when it changes or closes.
    private(set) var videos: [InAppVideoView] = []

    init(style: InAppStyle, message: InAppMessage, display: InAppDisplay) {
        self.style = style
        self.message = message
        self.display = display
    }

    /// Put first in the root column, inside its padding: the step count.
    private var header: UIView?

    /// The step's views, from its root, with `header` first in it.
    func build(_ step: InAppMessage.Step, header: UIView? = nil) -> UIView {
        questions = [:]
        html = []
        videos = []
        header?.removeFromSuperview()
        guard let header else { return view(step.root, parentAxis: .vertical) }
        if case .column = step.root.kind {
            self.header = header
            return view(step.root, parentAxis: .vertical)
        }
        // A root that isn't a column: the header goes above it.
        let holder = UIStackView(arrangedSubviews: [header, view(step.root, parentAxis: .vertical)])
        holder.axis = .vertical
        holder.spacing = 12
        return holder
    }

    // MARK: - Components

    func view(_ component: Component, parentAxis: NSLayoutConstraint.Axis) -> UIView {
        let view: UIView
        switch component.kind {
        case .row(let container): view = self.container(container, axis: .horizontal, id: component.id)
        case .column(let container): view = self.container(container, axis: .vertical, id: component.id)
        case .stack(let stack): view = self.stack(stack)
        case .text(let text): view = self.text(text, componentId: component.id)
        case .image(let image): view = self.image(image, componentId: component.id, parentAxis: parentAxis)
        case .divider(let divider): view = self.divider(divider)
        case .button(let button): view = self.button(button, componentId: component.id, inRow: parentAxis == .horizontal)
        case .choicePicker(let picker): view = question(InAppChoiceView(picker, builder: self))
        case .textField(let field): view = question(InAppTextFieldView(field, builder: self))
        case .checkbox(let box): view = question(InAppCheckboxView(box, builder: self))
        case .html(let document): view = self.htmlView(document, componentId: component.id ?? "html")
        case .video(let video): view = self.video(video, componentId: component.id ?? "video")
        case .list(let list): view = self.list(list)
        case .spacer(let height):
            view = UIView()
            // Along its parent: as wide in a row as it's high in a column.
            (parentAxis == .horizontal ? view.widthAnchor : view.heightAnchor).constraint(equalToConstant: CGFloat(height)).isActive = true
            view.isAccessibilityElement = false
        case .countdown(let countdown): view = InAppCountdownView(countdown, style: style) { [weak self] in self?.display?.countdownEnded() }
        case .progress(let progress): view = InAppProgressView(progress, style: style)
        case .tabs(let tabs): view = self.tabs(tabs)
        }
        return view
    }

    private func question(_ view: InAppQuestionView) -> UIView {
        questions[view.questionId] = view
        return view
    }

    /// A row or column: its children along `axis`, with gap, alignment and box (format 7).
    private func container(_ container: Container, axis: NSLayoutConstraint.Axis, id: String?) -> UIView {
        let box = InAppBoxView()
        box.apply(container.box, style: style)
        // The root column takes the header, before its children are built.
        let header = axis == .vertical ? self.header : nil
        if header != nil { self.header = nil }
        // In a stretching column, a child that fits is as wide as its content, at the
        // column's start, and wraps at the column's width.
        let children = container.children.map { child -> (UIView, Component) in
            (arranged(child), child)
        }
        func arranged(_ child: Component) -> UIView {
            let drawn = view(child, parentAxis: axis)
            if axis == .vertical && container.align == .stretch && !container.scrollable && !fills(child) && !placesItself(child) {
                return InAppFitHolder(drawn)
            }
            // A row's text in a holder: given text itself, a stack holds each to half its
            // width or less, and grows to make that so, which leaves gaps the row didn't ask for.
            if axis == .horizontal, isText(child) {
                drawn.setContentHuggingPriority(.defaultHigh, for: .horizontal)
                (drawn as? InAppTextView)?.keepsLongestWord = true
                return InAppFitHolder(drawn, spans: true)
            }
            return drawn
        }
        let stack = UIStackView(arrangedSubviews: children.map(\.0))
        if let header { stack.insertArrangedSubview(header, at: 0) }
        stack.axis = axis
        stack.spacing = CGFloat(container.gap)
        switch container.align {
        case .start: stack.alignment = axis == .vertical ? .leading : .top
        case .center: stack.alignment = .center
        case .end: stack.alignment = axis == .vertical ? .trailing : .bottom
        case .stretch: stack.alignment = .fill
        }
        switch container.justify {
        case .spaceBetween: stack.distribution = .equalSpacing
        default: stack.distribution = .fill
        }
        if container.scrollable { return scrollingRow(stack, container: container, id: id, box: box) }
        // A column's children stretch unless told otherwise.
        // Pulled weakly to its content's size: more strongly than a stack's stretch, less
        // than words resist.
        func hug(_ dimension: NSLayoutDimension) {
            let hug = dimension.constraint(equalToConstant: 0)
            hug.priority = .defaultLow + 1
            hug.isActive = true
        }
        if axis == .vertical {
            for (child, component) in children {
                // A column's children stretch unless told otherwise.
                if container.align != .stretch, fills(component) {
                    child.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                }
                // Likewise down a column: most children have no height of their own, so
                // each is pulled to its content's, or a column spreading its children
                // (spaceBetween) could stretch one of them instead of the space between.
                // Only a row or column may fill the height.
                switch component.kind {
                case .row(let inner), .column(let inner): if inner.height != .fill { hug(child.heightAnchor) }
                default: hug(child.heightAnchor)
                }
            }
        } else {
            // The children that fill share what's left equally, as the web's flex: 1 does;
            // the rest, text among them, keep to their content.
            var first: UIView?
            for (child, component) in children {
                if flexes(component) {
                    child.setContentHuggingPriority(.defaultLow - 1, for: .horizontal)
                    child.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                    if let first { child.widthAnchor.constraint(equalTo: first.widthAnchor).isActive = true } else { first = child }
                    continue
                }
                child.setContentHuggingPriority(.defaultHigh, for: .horizontal)
                // A box has no width of its own for hugging to keep, so a row or column
                // that fits is pulled to its content's width (the web's max-content).
                switch component.kind {
                case .row, .column: hug(child.widthAnchor)
                default: break
                }
            }
        }
        // Children stay inside rounded corners.
        box.clipsToBounds = container.box.borderRadius > 0 && container.box.effects.shadow == .none
        // A row with a child that fills has no space left over for justify to place: it
        // spans the row, as flex: 1 does.
        let spans = axis == .horizontal && container.children.contains(where: flexes)
        pin(stack, in: box, margins: true, justify: spans ? .spaceBetween : container.justify, axis: axis)
        size(box, width: container.width, height: container.height)
        if let actions = container.actions {
            tappable(box, label: container.label, componentId: id, actions: actions)
        } else {
            box.accessibilityLabel = container.label
        }
        return box
    }

    /// A scrollable row (format 6.16): its children at their own widths, scrolling
    /// sideways past its end.
    private func scrollingRow(_ stack: UIStackView, container: Container, id: String?, box: InAppBoxView) -> UIView {
        stack.distribution = .fill
        let scroll = InAppScrollingRow()
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = true
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.addSubview(stack)
        pinEdges(stack, to: scroll.contentLayoutGuide)
        NSLayoutConstraint.activate([
            // As tall as its tallest child; never narrower than the row.
            stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
            stack.widthAnchor.constraint(greaterThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor),
        ])
        box.addSubview(scroll)
        pinEdges(scroll, to: box.layoutMarginsGuide)
        size(box, width: container.width, height: container.height)
        box.accessibilityLabel = container.label
        return box
    }

    /// Tabs (format 6.18): a segmented switch over the panel showing.
    private func tabs(_ tabs: Tabs) -> UIView {
        let panels = tabs.tabs.map { tab -> UIView in
            let panel = UIStackView(arrangedSubviews: tab.children.map { view($0, parentAxis: .vertical) })
            panel.axis = .vertical
            panel.spacing = 10
            panel.accessibilityLabel = tab.label
            return panel
        }
        return InAppTabsView(tabs, panels: panels, showing: display?.tab(tabs.index) ?? 0, style: style) { [weak self] panel in
            self?.display?.showTab(tabs.index, panel)
        }
    }

    /// Images and dividers place themselves by their own `align`.
    private func placesItself(_ component: Component) -> Bool {
        switch component.kind {
        case .image, .divider: return true
        default: return false
        }
    }

    /// Whether `component` takes a share of the width its row has left: one that fills, but
    /// not text, which keeps to its words, nor a spacer, which has its own width.
    private func flexes(_ component: Component) -> Bool {
        if case .spacer = component.kind { return false }
        return fills(component) && !isText(component)
    }

    private func isText(_ component: Component) -> Bool {
        if case .text = component.kind { return true }
        return false
    }

    /// Whether `component` fills its column's width (format 7.2).
    private func fills(_ component: Component) -> Bool {
        switch component.kind {
        case .row(let container), .column(let container): return container.width == .fill
        case .button(let button): return button.width == .fill
        case .image(let image): return image.displayWidth == .fill
        case .divider(let divider): return divider.width == .fill
        case .text, .choicePicker, .textField, .checkbox, .html, .list, .countdown, .video, .progress, .tabs, .stack, .spacer: return true
        }
    }

    /// A stack: its children over each other, the first underneath (format 7.4).
    private func stack(_ stack: Stack) -> UIView {
        let box = InAppBoxView()
        box.apply(stack.box, style: style)
        let guide = box.layoutMarginsGuide
        for (index, component) in stack.children.enumerated() {
            let child = view(component, parentAxis: .vertical)
            child.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(child)
            if index == 0 {
                // The first sets the stack's size.
                NSLayoutConstraint.activate([
                    child.topAnchor.constraint(equalTo: guide.topAnchor),
                    child.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
                    child.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
                    child.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
                ])
                continue
            }
            let (horizontal, vertical) = stackAlignment(stack.align)
            var constraints = [
                child.topAnchor.constraint(greaterThanOrEqualTo: guide.topAnchor),
                child.bottomAnchor.constraint(lessThanOrEqualTo: guide.bottomAnchor),
                child.leadingAnchor.constraint(greaterThanOrEqualTo: guide.leadingAnchor),
                child.trailingAnchor.constraint(lessThanOrEqualTo: guide.trailingAnchor),
            ]
            switch horizontal {
            case 0: constraints.append(child.leadingAnchor.constraint(equalTo: guide.leadingAnchor))
            case 1: constraints.append(child.centerXAnchor.constraint(equalTo: guide.centerXAnchor))
            default: constraints.append(child.trailingAnchor.constraint(equalTo: guide.trailingAnchor))
            }
            switch vertical {
            case 0: constraints.append(child.topAnchor.constraint(equalTo: guide.topAnchor))
            case 1: constraints.append(child.centerYAnchor.constraint(equalTo: guide.centerYAnchor))
            default: constraints.append(child.bottomAnchor.constraint(equalTo: guide.bottomAnchor))
            }
            NSLayoutConstraint.activate(constraints)
        }
        return box
    }

    /// 0, 1 or 2 for start, center or end, across and down.
    private func stackAlignment(_ align: String) -> (Int, Int) {
        let across: Int = align.hasSuffix("Start") || align == "start" ? 0 : align.hasSuffix("End") || align == "end" ? 2 : 1
        let down: Int = align.hasPrefix("top") ? 0 : align.hasPrefix("bottom") ? 2 : 1
        return (across, down)
    }

    // MARK: - Text

    private static let variants: [TextComponent.Variant: (size: Double, weight: FontWeight, lineHeight: Double, style: UIFont.TextStyle)] = [
        // The design's type scale: 24/31 bold, 18/23 and 16/22, and 14/20. Its 600 weight
        // is drawn as medium.
        .title: (24, .bold, 31.0 / 24, .title2),
        .heading: (18, .semibold, 23.0 / 18, .headline),
        .body: (16, .regular, 22.0 / 16, .body),
        .caption: (14, .regular, 20.0 / 14, .caption1),
    ]

    private func text(_ text: TextComponent, componentId: String?) -> UIView {
        let variant = Self.variants[text.variant] ?? Self.variants[.body]!
        let color = text.variant == .caption ? style.mutedText : style.text
        let base = style.attributes(text.style, size: variant.size, weight: variant.weight, lineHeight: variant.lineHeight, color: color, align: text.align)
        let view = InAppTextView(style: style)
        view.set(spans(text.spans, text: text.text, base: base, textStyle: text.style), maxLines: text.maxLines) { [weak self] actions in
            self?.display?.activate(componentId ?? "text", actions)
        }
        if text.variant == .title || text.variant == .heading { view.accessibilityTraits.insert(.header) }
        return view
    }

    /// The words as attributed text, with each span's look, and its actions as links.
    func spans(_ spans: [Span]?, text: String?, base: [NSAttributedString.Key: Any], textStyle: TextStyle) -> (NSAttributedString, [[Action]]) {
        guard let spans else { return (NSAttributedString(string: style.words(text ?? "", textStyle), attributes: base), []) }
        let result = NSMutableAttributedString()
        var links: [[Action]] = []
        for span in spans {
            var attributes = base
            if let font = base[.font] as? UIFont {
                var traits = font.fontDescriptor.symbolicTraits
                if span.bold { traits.insert(.traitBold) }
                if span.italic { traits.insert(.traitItalic) }
                if let descriptor = font.fontDescriptor.withSymbolicTraits(traits) {
                    attributes[.font] = UIFont(descriptor: descriptor, size: font.pointSize)
                }
            }
            if let color = style.color(span.textColor) { attributes[.foregroundColor] = color }
            if let actions = span.actions {
                attributes[.link] = URL(string: "kirora-span:\(links.count)")!
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                if span.textColor == nil { attributes[.foregroundColor] = style.accent }
                links.append(actions)
            }
            result.append(NSAttributedString(string: style.words(span.text, textStyle), attributes: attributes))
        }
        return (result, links)
    }

    // MARK: - Images

    private func image(_ image: ImageComponent, componentId: String?, parentAxis: NSLayoutConstraint.Axis) -> UIView {
        let view = InAppImageView(image, style: style) { [weak self] in self?.display?.imageFailed() }
        if let actions = image.actions {
            tappable(view, label: image.alt, componentId: componentId, actions: actions)
            view.accessibilityTraits = [.image, .button]
        }
        guard parentAxis == .vertical, image.displayWidth != .fill else { return view }
        // Placed in its column's width; at the start unless it says otherwise.
        return aligned(view, image.align ?? .start)
    }

    private func divider(_ divider: Divider) -> UIView {
        let line = UIView()
        // The theme's divider colour, or the text at 50% from 2 thick.
        line.backgroundColor = style.color(divider.color) ?? (divider.thickness >= 2 ? style.text.withAlphaComponent(0.5) : style.divider)
        line.heightAnchor.constraint(equalToConstant: CGFloat(divider.thickness)).isActive = true
        line.isAccessibilityElement = false
        guard case .fixed(let width) = divider.width else { return line }
        line.widthAnchor.constraint(equalToConstant: CGFloat(width)).isActive = true
        return aligned(line, divider.align)
    }

    /// `view` placed in its column's width at `align`.
    private func aligned(_ view: UIView, _ align: TextAlign) -> UIView {
        let holder = UIView()
        holder.isAccessibilityElement = false
        view.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(view)
        var constraints = [
            view.topAnchor.constraint(equalTo: holder.topAnchor), view.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
            view.leadingAnchor.constraint(greaterThanOrEqualTo: holder.leadingAnchor),
            view.trailingAnchor.constraint(lessThanOrEqualTo: holder.trailingAnchor),
        ]
        switch align {
        case .start: constraints.append(view.leadingAnchor.constraint(equalTo: holder.leadingAnchor))
        case .center: constraints.append(view.centerXAnchor.constraint(equalTo: holder.centerXAnchor))
        case .end: constraints.append(view.trailingAnchor.constraint(equalTo: holder.trailingAnchor))
        }
        NSLayoutConstraint.activate(constraints)
        return holder
    }

    // MARK: - Buttons

    private func button(_ button: ButtonComponent, componentId: String?, inRow: Bool) -> UIView {
        let view = InAppButton(type: .custom)
        // As tall as its words, never stretched to fill a column's spare height.
        view.setContentHuggingPriority(.defaultHigh, for: .vertical)
        let filled = button.variant == .primary || button.backgroundColor != nil
        let textColor: UIColor = filled ? style.buttonText : style.accent
        // In a row, a button that fits keeps its words on one line, up to the row's whole
        // width, and the text beside it wraps instead; past that, they end in "…". Said in
        // the words' own paragraph style too, as it overrides the label's.
        let oneLine = inRow && button.width == .fit
        let lineBreak: NSLineBreakMode = oneLine ? .byTruncatingTail : .byWordWrapping
        let title = style.attributes(button.style, size: 16, weight: .semibold, lineHeight: 22.0 / 16, color: textColor, align: .center, lineBreak: lineBreak)
        view.setAttributedTitle(NSAttributedString(string: style.words(button.text, button.style), attributes: title), for: .normal)
        view.titleLabel?.numberOfLines = oneLine ? 1 : 0
        view.titleLabel?.lineBreakMode = lineBreak
        if oneLine {
            // Below the text's longest word (999): only once the text can wrap no further
            // does the label shorten.
            view.setContentCompressionResistancePriority(.required - 2, for: .horizontal)
            view.setContentHuggingPriority(.required - 1, for: .horizontal)
        }
        view.titleLabel?.textAlignment = .center
        view.titleLabel?.adjustsFontForContentSizeCategory = true
        // Its own colour before its variant's (format 6.7).
        view.backgroundColor = style.color(button.backgroundColor) ?? (button.variant == .primary ? style.accent : nil)
        view.radius = CGFloat(button.borderRadius ?? style.theme.borderRadius)
        let edge = style.color(button.borderColor) ?? (button.variant == .secondary ? style.accent : nil)
        view.edge = edge
        view.layer.borderWidth = edge == nil ? 0 : CGFloat(button.effects.borderWidth ?? 1)
        let padding = button.padding ?? Insets(top: 0, end: 16, bottom: 0, start: 16)
        view.contentEdgeInsets = style.insets(padding)
        // 48 high, as the design draws buttons; never under the 44 point target (5.7).
        view.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        // Pressed: a filled button darkens, the others take the accent's tint.
        view.pressed = filled ? UIColor.black.withAlphaComponent(0.2) : style.accent.withAlphaComponent(0.16)
        if case .fixed(let width) = button.width { view.widthAnchor.constraint(equalToConstant: CGFloat(width)).isActive = true }
        if let opacity = button.effects.opacity { view.alpha = CGFloat(opacity) }
        view.refreshColors()
        let copies = button.actions.contains { if case .copyText = $0 { return true } else { return false } }
        view.onTap = { [weak self, weak view] in
            if copies { view?.showCopied() }
            self?.display?.activate(componentId ?? "button", button.actions)
        }
        // A link that opens outside the app says so.
        if button.actions.contains(where: { if case .openUrl = $0 { return true } else { return false } }) {
            view.accessibilityTraits = [.button, .link]
        }
        return view
    }

    private func list(_ list: ListComponent) -> UIView {
        let base = style.attributes(list.style, size: 16, weight: .regular, lineHeight: 22.0 / 16, color: style.text)
        let text = NSMutableAttributedString()
        let font = (base[.font] as? UIFont) ?? .preferredFont(forTextStyle: .body)
        let indent = 24 * font.pointSize / 16
        for (index, item) in list.items.enumerated() {
            let marker = list.numbered ? "\(index + 1)." : "\u{2022}"
            let paragraph = ((base[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            paragraph.tabStops = [NSTextTab(textAlignment: .natural, location: indent)]
            paragraph.headIndent = indent
            paragraph.paragraphSpacing = 8
            var attributes = base
            attributes[.paragraphStyle] = paragraph
            let line = "\(marker)\t\(style.words(item, list.style))" + (index < list.items.count - 1 ? "\n" : "")
            text.append(NSAttributedString(string: line, attributes: attributes))
        }
        let view = InAppTextView(style: style)
        view.set((text, []), maxLines: nil) { _ in }
        return view
    }

    // MARK: - HTML and video

    private func htmlView(_ document: HTMLComponent, componentId: String) -> UIView {
        let view = InAppHTMLView(document, language: message.language) { [weak self] raw, tapped in
            self?.display?.htmlAction(componentId, raw, tapped: tapped)
        }
        html.append(view)
        return view
    }

    private func video(_ video: Video, componentId: String) -> UIView {
        let view = InAppVideoView(video, style: style) { [weak self] started in
            self?.display?.video(componentId, started: started)
        } failed: { [weak self] in
            self?.display?.videoFailed(componentId)
        }
        videos.append(view)
        return view
    }

    // MARK: - Helpers

    /// Makes `view` a button running `actions` when tapped, named `label` for VoiceOver.
    private func tappable(_ view: UIView, label: String?, componentId: String?, actions: [Action]) {
        view.isUserInteractionEnabled = true
        let tap = InAppTap { [weak self] in self?.display?.activate(componentId ?? "container", actions) }
        view.addGestureRecognizer(tap)
        view.isAccessibilityElement = true
        view.accessibilityLabel = label
        view.accessibilityTraits = .button
    }

    /// `child` inside `box`'s margins, along `axis` as `justify` places it.
    private func pin(_ child: UIView, in box: UIView, margins: Bool, justify: Container.Justify, axis: NSLayoutConstraint.Axis) {
        child.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(child)
        let guide = box.layoutMarginsGuide
        var constraints: [NSLayoutConstraint] = []
        if axis == .vertical {
            constraints += [
                child.leadingAnchor.constraint(equalTo: guide.leadingAnchor), child.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            ]
            constraints += main(child.topAnchor, child.bottomAnchor, guide.topAnchor, guide.bottomAnchor, child.centerYAnchor, guide.centerYAnchor, justify)
        } else {
            constraints += [child.topAnchor.constraint(equalTo: guide.topAnchor), child.bottomAnchor.constraint(equalTo: guide.bottomAnchor)]
            constraints += mainX(child, guide, justify)
        }
        NSLayoutConstraint.activate(constraints)
    }

    private func main(_ top: NSLayoutYAxisAnchor, _ bottom: NSLayoutYAxisAnchor, _ outerTop: NSLayoutYAxisAnchor, _ outerBottom: NSLayoutYAxisAnchor, _ center: NSLayoutYAxisAnchor, _ outerCenter: NSLayoutYAxisAnchor, _ justify: Container.Justify) -> [NSLayoutConstraint] {
        switch justify {
        case .start, .spaceBetween:
            let loose = bottom.constraint(equalTo: outerBottom)
            loose.priority = justify == .spaceBetween ? .required : .defaultLow
            return [top.constraint(equalTo: outerTop), bottom.constraint(lessThanOrEqualTo: outerBottom), loose]
        case .center:
            // Held to the top weakly, so a box that fits its content doesn't grow.
            let loose = top.constraint(equalTo: outerTop)
            loose.priority = .defaultLow
            return [center.constraint(equalTo: outerCenter), top.constraint(greaterThanOrEqualTo: outerTop), loose]
        case .end:
            let loose = top.constraint(equalTo: outerTop)
            loose.priority = .defaultLow
            return [bottom.constraint(equalTo: outerBottom), top.constraint(greaterThanOrEqualTo: outerTop), loose]
        }
    }

    private func mainX(_ child: UIView, _ guide: UILayoutGuide, _ justify: Container.Justify) -> [NSLayoutConstraint] {
        switch justify {
        case .start:
            let loose = child.trailingAnchor.constraint(equalTo: guide.trailingAnchor)
            loose.priority = .defaultLow
            return [child.leadingAnchor.constraint(equalTo: guide.leadingAnchor), child.trailingAnchor.constraint(lessThanOrEqualTo: guide.trailingAnchor), loose]
        case .spaceBetween:
            return [child.leadingAnchor.constraint(equalTo: guide.leadingAnchor), child.trailingAnchor.constraint(equalTo: guide.trailingAnchor)]
        case .center:
            // Held to the start weakly, so a box that fits its content doesn't grow.
            let loose = child.leadingAnchor.constraint(equalTo: guide.leadingAnchor)
            loose.priority = .defaultLow
            return [child.centerXAnchor.constraint(equalTo: guide.centerXAnchor), child.leadingAnchor.constraint(greaterThanOrEqualTo: guide.leadingAnchor), loose]
        case .end:
            let loose = child.leadingAnchor.constraint(equalTo: guide.leadingAnchor)
            loose.priority = .defaultLow
            return [child.trailingAnchor.constraint(equalTo: guide.trailingAnchor), child.leadingAnchor.constraint(greaterThanOrEqualTo: guide.leadingAnchor), loose]
        }
    }

    private func size(_ view: UIView, width: Size, height: Size) {
        if case .fixed(let points) = width { view.widthAnchor.constraint(equalToConstant: CGFloat(points)).isActive = true }
        if case .fixed(let points) = height {
            // Exact, unless the user's text size needs more: then it grows, as Braze's
            // messages do, rather than cut the words off.
            view.heightAnchor.constraint(greaterThanOrEqualToConstant: CGFloat(points)).isActive = true
            let exact = view.heightAnchor.constraint(equalToConstant: CGFloat(points))
            exact.priority = .defaultHigh
            exact.isActive = true
        }
    }
}

// MARK: - Views

/// A scrollable row's scroll view: in a right-to-left language it starts at the right end.
final class InAppScrollingRow: UIScrollView {
    private var started = false

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !started, contentSize.width > 0 else { return }
        started = true
        if effectiveUserInterfaceLayoutDirection == .rightToLeft {
            contentOffset.x = max(contentSize.width - bounds.width, 0)
        }
    }
}

/// A bar filled `value` out of `max` (format 6.17), with round ends; read as a progress
/// indicator, its value in percent.
final class InAppProgressView: UIView {
    private let fill = UIView()

    init(_ progress: Progress, style: InAppStyle) {
        super.init(frame: .zero)
        let height = CGFloat(progress.height)
        backgroundColor = style.color(progress.trackColor) ?? style.divider
        layer.cornerRadius = height / 2
        clipsToBounds = true
        let color = style.color(progress.color) ?? style.accent
        fill.backgroundColor = progress.isFull ? style.color(progress.fullColor) ?? color : color
        fill.layer.cornerRadius = height / 2
        fill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(fill)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: height),
            fill.topAnchor.constraint(equalTo: topAnchor),
            fill.bottomAnchor.constraint(equalTo: bottomAnchor),
            fill.leadingAnchor.constraint(equalTo: leadingAnchor),
            fill.widthAnchor.constraint(equalTo: widthAnchor, multiplier: CGFloat(progress.fraction)),
        ])
        fill.isHidden = progress.fraction == 0
        isAccessibilityElement = true
        accessibilityLabel = progress.label
        accessibilityTraits = .updatesFrequently
        accessibilityValue = NumberFormatter.localizedString(from: NSNumber(value: progress.fraction), number: .percent)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// Tabs (format 6.18): a segmented switch, the chosen segment raised on the background
/// colour, above the panel showing. VoiceOver reads the switch as a tab bar.
final class InAppTabsView: UIStackView {
    private let segments: [InAppButton]
    private let panels: [UIView]
    private let style: InAppStyle
    private let onPick: (Int) -> Void

    init(_ tabs: Tabs, panels: [UIView], showing: Int, style: InAppStyle, onPick: @escaping (Int) -> Void) {
        self.panels = panels
        self.style = style
        self.onPick = onPick
        segments = tabs.tabs.map { _ in InAppButton(type: .custom) }
        super.init(frame: .zero)
        axis = .vertical
        spacing = 10

        let track = UIView()
        track.backgroundColor = style.accentSoft
        track.layer.cornerRadius = 10
        if #available(iOS 13.0, *) { track.layer.cornerCurve = .continuous }
        track.accessibilityTraits = .tabBar
        let row = UIStackView(arrangedSubviews: segments)
        row.axis = .horizontal
        row.distribution = .fillEqually
        row.spacing = 0
        row.translatesAutoresizingMaskIntoConstraints = false
        track.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: track.topAnchor, constant: 3),
            row.bottomAnchor.constraint(equalTo: track.bottomAnchor, constant: -3),
            row.leadingAnchor.constraint(equalTo: track.leadingAnchor, constant: 3),
            row.trailingAnchor.constraint(equalTo: track.trailingAnchor, constant: -3),
            track.heightAnchor.constraint(greaterThanOrEqualToConstant: 42),
        ])
        for (index, (segment, tab)) in zip(segments, tabs.tabs).enumerated() {
            segment.accessibilityLabel = tab.label
            segment.titleLabel?.numberOfLines = 0
            segment.titleLabel?.textAlignment = .center
            segment.titleLabel?.adjustsFontForContentSizeCategory = true
            segment.contentEdgeInsets = UIEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
            segment.heightAnchor.constraint(greaterThanOrEqualToConstant: 36).isActive = true
            segment.layer.cornerRadius = 8
            if #available(iOS 13.0, *) { segment.layer.cornerCurve = .continuous }
            segment.layer.shadowColor = UIColor.black.cgColor
            segment.layer.shadowOffset = CGSize(width: 0, height: 1)
            segment.layer.shadowRadius = 2
            segment.onTap = { [weak self] in self?.pick(index, told: true) }
        }
        addArrangedSubview(track)
        for panel in panels { addArrangedSubview(panel) }
        pick(min(max(showing, 0), panels.count - 1), told: false)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func pick(_ chosen: Int, told: Bool) {
        for (index, segment) in segments.enumerated() {
            let on = index == chosen
            let words = segment.accessibilityLabel ?? ""
            let attributes = style.attributes(TextStyle(), size: 14, weight: .semibold, lineHeight: 20.0 / 14, color: on ? style.text : style.mutedText, align: .center)
            segment.setAttributedTitle(NSAttributedString(string: words, attributes: attributes), for: .normal)
            segment.backgroundColor = on ? style.background : nil
            segment.layer.shadowOpacity = on ? 0.12 : 0
            segment.accessibilityTraits = on ? [.button, .selected] : .button
        }
        for (index, panel) in panels.enumerated() { panel.isHidden = index != chosen }
        guard told else { return }
        onPick(chosen)
        UIAccessibility.post(notification: .layoutChanged, argument: nil)
    }
}

/// A tap, without the target-action ceremony; not one that starts where `ignoring` says.
final class InAppTap: UITapGestureRecognizer, UIGestureRecognizerDelegate {
    private let action: @MainActor () -> Void
    private let ignoring: (@MainActor (UITouch) -> Bool)?

    init(ignoring: (@MainActor (UITouch) -> Bool)? = nil, _ action: @escaping @MainActor () -> Void) {
        self.action = action
        self.ignoring = ignoring
        super.init(target: nil, action: nil)
        addTarget(self, action: #selector(fire))
        if ignoring != nil { delegate = self }
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        ignoring?(touch) != true
    }

    @objc private func fire() { MainActor.assumeIsolated { action() } }
}

/// Words, with the spans that have actions as links VoiceOver can find (its links rotor).
final class InAppTextView: UITextView, UITextViewDelegate {
    private var links: [[Action]] = []
    private var onLink: ([Action]) -> Void = { _ in }

    init(style: InAppStyle) {
        super.init(frame: .zero, textContainer: nil)
        isEditable = false
        isScrollEnabled = false
        isSelectable = true
        backgroundColor = .clear
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        adjustsFontForContentSizeCategory = true
        delegate = self
        linkTextAttributes = [:]
        setContentCompressionResistancePriority(.required, for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// The width last laid out at: the height is worked out again when it changes.
    private var laidOutWidth: CGFloat = 0

    /// In a row: never narrower than its longest word, as on the web (CSS's min-content),
    /// so a fit button beside it shortens its label rather than squeeze the words out.
    var keepsLongestWord = false {
        didSet { fitLongestWord() }
    }
    private lazy var longestWord: NSLayoutConstraint = {
        let constraint = widthAnchor.constraint(greaterThanOrEqualToConstant: 0)
        constraint.priority = .required - 1
        return constraint
    }()

    private static let words = try? NSRegularExpression(pattern: "\\S+")

    private func fitLongestWord() {
        guard keepsLongestWord else { return }
        let text = attributedText ?? NSAttributedString()
        let matches = Self.words?.matches(in: text.string, range: NSRange(location: 0, length: text.length)) ?? []
        longestWord.constant = matches.map { Self.oneLineWidth(text.attributedSubstring(from: $0.range)) }.max() ?? 0
        longestWord.isActive = true
    }

    private static func oneLineWidth(_ text: NSAttributedString) -> CGFloat {
        ceil(text.boundingRect(
            with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
        ).width)
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        guard previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory else { return }
        invalidateIntrinsicContentSize()
        fitLongestWord()
    }

    /// The last size worked out, and the width it was for: Auto Layout asks many times
    /// each pass, and each answer lays the text out.
    private var measured: (width: CGFloat, size: CGSize)?

    override func invalidateIntrinsicContentSize() {
        measured = nil
        super.invalidateIntrinsicContentSize()
    }

    /// As wide as its words on one line, so a `fit` box around it can size to it, and as
    /// tall as they are at the width it's given. A text view without scrolling has neither
    /// on its own: it wraps to whatever width it had last.
    override var intrinsicContentSize: CGSize {
        if let measured, measured.width == bounds.width { return measured.size }
        let natural = Self.oneLineWidth(attributedText ?? NSAttributedString())
        let width = bounds.width > 0 ? bounds.width : natural
        let size = CGSize(width: natural, height: ceil(sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height))
        measured = (bounds.width, size)
        return size
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width != laidOutWidth else { return }
        laidOutWidth = bounds.width
        invalidateIntrinsicContentSize()
    }

    func set(_ content: (NSAttributedString, [[Action]]), maxLines: Int?, onLink: @escaping ([Action]) -> Void) {
        attributedText = content.0
        links = content.1
        self.onLink = onLink
        textContainer.maximumNumberOfLines = maxLines ?? 0
        textContainer.lineBreakMode = maxLines == nil ? .byWordWrapping : .byTruncatingTail
        // Without links, it reads as plain text, never as an editable field.
        isSelectable = !links.isEmpty
        accessibilityTraits = links.isEmpty ? .staticText : []
        invalidateIntrinsicContentSize()
        fitLongestWord()
    }

    func textView(_ textView: UITextView, shouldInteractWith url: URL, in range: NSRange, interaction: UITextItemInteraction) -> Bool {
        if url.scheme == "kirora-span", let index = Int(url.absoluteString.dropFirst("kirora-span:".count)), index < links.count {
            onLink(links[index])
        }
        return false
    }

    /// Whether a link is at `point`.
    func hasLink(at point: CGPoint) -> Bool {
        guard !links.isEmpty, let range = characterRange(at: point) else { return false }
        let index = offset(from: beginningOfDocument, to: range.start)
        guard index >= 0, index < attributedText.length else { return false }
        return attributedText.attribute(.link, at: index, effectiveRange: nil) != nil
    }

    // No selection handles or menu: only the links respond.
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool { false }
    override var canBecomeFirstResponder: Bool { false }
}

/// A button whose edge follows dark mode, and that darkens while pressed.
class InAppButton: UIButton {
    var edge: UIColor?
    var onTap: () -> Void = {}
    /// Its opacity while it isn't pressed.
    var restingAlpha: CGFloat = 1 {
        didSet { alpha = restingAlpha }
    }
    /// A radius asked for by the message, drawn at most half the shorter side.
    var radius: CGFloat? {
        didSet { setNeedsLayout() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Words that wrap make the button taller, at large text sizes too.
        if let label = titleLabel, label.numberOfLines != 1 {
            let room = max(bounds.width - contentEdgeInsets.left - contentEdgeInsets.right, 0)
            if label.preferredMaxLayoutWidth != room {
                label.preferredMaxLayoutWidth = room
                invalidateIntrinsicContentSize()
            }
        }
        guard let radius else { return }
        round(layer, radius)
        pressedView?.layer.cornerRadius = layer.cornerRadius
        pressedView?.layer.cornerCurve = layer.cornerCurve
    }

    /// As big as its words, wrapped at the width it has: UIButton alone keeps one line's height.
    override var intrinsicContentSize: CGSize {
        guard let label = titleLabel, label.numberOfLines != 1, currentAttributedTitle != nil || currentTitle != nil else {
            return super.intrinsicContentSize
        }
        let room = label.preferredMaxLayoutWidth > 0 ? label.preferredMaxLayoutWidth : .greatestFiniteMagnitude
        let words = label.sizeThatFits(CGSize(width: room, height: .greatestFiniteMagnitude))
        return CGSize(
            width: ceil(words.width) + contentEdgeInsets.left + contentEdgeInsets.right,
            height: ceil(words.height) + contentEdgeInsets.top + contentEdgeInsets.bottom
        )
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        addTarget(self, action: #selector(tapped), for: .touchUpInside)
        layer.cornerCurve = .continuous
        // The design's ring replaces the system's (see didUpdateFocus).
        if #available(iOS 15.0, *) { focusEffect = nil }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func tapped() { onTap() }

    /// The words to put back once the tick has gone.
    private var beforeCopied: NSAttributedString?
    private var copiedTimer: Timer?

    /// A tick beside its words for 2 seconds: it copied something (format 9.12).
    func showCopied() {
        guard let words = beforeCopied ?? currentAttributedTitle, words.length > 0 else { return }
        beforeCopied = words
        let ticked = NSMutableAttributedString(attributedString: words)
        let attributes = words.attributes(at: words.length - 1, effectiveRange: nil)
        let tick = NSTextAttachment()
        tick.image = UIImage(systemName: "checkmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold))?
            .withRenderingMode(.alwaysTemplate)
        ticked.append(NSAttributedString(string: "\u{00A0}\u{00A0}", attributes: attributes))
        let mark = NSMutableAttributedString(attachment: tick)
        mark.addAttributes(attributes, range: NSRange(location: 0, length: mark.length))
        ticked.append(mark)
        // Its words stay its name.
        accessibilityLabel = words.string
        setAttributedTitle(ticked, for: .normal)
        invalidateIntrinsicContentSize()
        UIAccessibility.post(notification: .announcement, argument: "Copied")
        copiedTimer?.invalidate()
        copiedTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.setAttributedTitle(self.beforeCopied, for: .normal)
                self.beforeCopied = nil
                self.invalidateIntrinsicContentSize()
            }
        }
    }

    /// Laid over the button while pressed, under its words; without it, it dims.
    var pressed: UIColor?
    private var pressedView: UIView?

    override var isHighlighted: Bool {
        didSet {
            guard let pressed else {
                alpha = isHighlighted ? 0.75 * restingAlpha : restingAlpha
                return
            }
            if pressedView == nil {
                let view = UIView(frame: bounds)
                view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                view.isUserInteractionEnabled = false
                view.layer.cornerRadius = layer.cornerRadius
                insertSubview(view, at: 0)
                pressedView = view
            }
            pressedView?.backgroundColor = isHighlighted ? pressed : nil
        }
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        refreshColors()
    }

    func refreshColors() {
        layer.borderColor = edge?.resolvedColor(with: traitCollection).cgColor
        ring?.strokeColor = ringColor?.resolvedColor(with: traitCollection).cgColor
    }

    // MARK: Keyboard focus

    /// The focus ring's colour: set, or the accent of the message the button is in.
    var focusRing: UIColor?
    private var ring: CAShapeLayer?

    private var ringColor: UIColor? {
        if let focusRing { return focusRing }
        var view = superview
        while let current = view {
            if let box = current as? InAppBoxView, let style = box.boxStyle { return style.accent }
            view = current.superview
        }
        return nil
    }

    /// A 3 point ring in the accent, 2 points outside the button, while the keyboard is on
    /// it (the design's focus ring), in place of the system's.
    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        guard isFocused else {
            ring?.removeFromSuperlayer()
            return
        }
        guard let color = ringColor else { return }
        let ring = self.ring ?? CAShapeLayer()
        ring.fillColor = nil
        ring.lineWidth = 3
        ring.strokeColor = color.resolvedColor(with: traitCollection).cgColor
        let outside = bounds.insetBy(dx: -3.5, dy: -3.5)
        ring.path = UIBezierPath(roundedRect: outside, cornerRadius: layer.cornerRadius + 3.5).cgPath
        if ring.superlayer == nil { layer.addSublayer(ring) }
        self.ring = ring
    }
}

extension UIImageView {
    /// Sized by the message alone: a loaded picture's own size never stretches it.
    func ignoreItsOwnSize() {
        for axis in [NSLayoutConstraint.Axis.horizontal, .vertical] {
            setContentHuggingPriority(UILayoutPriority(1), for: axis)
            setContentCompressionResistancePriority(UILayoutPriority(1), for: axis)
        }
    }
}

/// An image: its own aspect, its dark mode picture in dark mode, loaded from `https`.
final class InAppImageView: InAppBoxView {
    private let image: ImageComponent
    private let picture = UIImageView()
    private var pictureRadius: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        round(picture.layer, pictureRadius)
    }
    private let failed: () -> Void
    private var loaded: URL?

    init(_ image: ImageComponent, style: InAppStyle, failed: @escaping () -> Void) {
        self.image = image
        self.failed = failed
        super.init(frame: .zero)
        let radius = image.borderRadius ?? style.theme.borderRadius
        apply(Box(borderColor: image.borderColor, borderRadius: radius, effects: image.effects), style: style)
        clipsToBounds = image.effects.shadow == .none
        picture.contentMode = image.cover ? .scaleAspectFill : .scaleAspectFit
        picture.clipsToBounds = true
        pictureRadius = CGFloat(radius)
        picture.ignoreItsOwnSize()
        // Grey while it loads.
        picture.backgroundColor = style.text.withAlphaComponent(0.08)
        addSubview(picture)
        pinEdges(picture, to: self)
        if let height = image.displayHeight {
            heightAnchor.constraint(equalToConstant: CGFloat(height)).isActive = true
        } else {
            heightAnchor.constraint(equalTo: widthAnchor, multiplier: CGFloat(image.height) / CGFloat(max(image.width, 1))).isActive = true
        }
        // Its own width gives way to the message's (as max-width: 100% does), so a wide
        // image shrinks rather than narrowing the message.
        if case .fixed(let width) = image.displayWidth {
            let fixed = widthAnchor.constraint(equalToConstant: CGFloat(width))
            fixed.priority = .defaultHigh - 1
            fixed.isActive = true
        } else if image.displayWidth == .fit {
            let natural = widthAnchor.constraint(equalToConstant: CGFloat(image.width))
            natural.priority = .defaultHigh - 1
            natural.isActive = true
        }
        // Described, or left out of VoiceOver as decoration.
        isAccessibilityElement = image.alt?.isEmpty == false
        accessibilityLabel = image.alt
        accessibilityTraits = .image
        load()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previous) { load() }
    }

    /// The image in its `tintColor`, when it has one: drawn as a template, so every
    /// visible pixel takes the colour and keeps its transparency.
    private func tinted(_ loaded: UIImage) -> UIImage {
        guard let tint = boxStyle?.color(image.tintColor) else { return loaded }
        picture.tintColor = tint
        return loaded.withRenderingMode(.alwaysTemplate)
    }

    /// An image that didn't load: its description in a tinted box.
    private func showFailed() {
        guard let style = boxStyle else { return }
        picture.backgroundColor = style.accentSoft
        guard let alt = image.alt, !alt.isEmpty, failedLabel == nil else { return }
        let label = UILabel()
        failedLabel = label
        label.text = alt
        label.font = style.font(size: 14, style: .footnote)
        label.textColor = style.mutedText
        label.numberOfLines = 0
        label.textAlignment = .center
        label.adjustsFontForContentSizeCategory = true
        label.isAccessibilityElement = false
        label.translatesAutoresizingMaskIntoConstraints = false
        picture.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: picture.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: picture.leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: picture.trailingAnchor, constant: -12),
        ])
    }

    /// Its description, while it stands in for the image.
    private var failedLabel: UILabel?

    private func show(_ loaded: UIImage) {
        failedLabel?.removeFromSuperview()
        failedLabel = nil
        picture.image = tinted(loaded)
        picture.backgroundColor = nil
    }

    private func load() {
        let url = traitCollection.userInterfaceStyle == .dark ? image.darkSrc ?? image.src : image.src
        guard url != loaded else { return }
        loaded = url
        if let cached = InAppImages.shared.cached(url) {
            show(cached)
            return
        }
        Task { [weak self] in
            let loadedImage = await InAppImages.shared.load(url)
            guard let self, self.loaded == url else { return }
            if let loadedImage {
                self.show(loadedImage)
            } else {
                self.showFailed()
                self.failed()
            }
        }
    }
}

/// Days, hours, minutes and seconds to a time, each in its box with its label.
final class InAppCountdownView: UIView {
    private let countdown: Countdown
    private let ended: () -> Void
    private var timer: Timer?
    private let style: InAppStyle
    /// Each unit's number and word, in its box.
    private var units: [(number: UILabel, word: UILabel)] = []
    /// The number 24 on 28, bold, its digits all one width; the word 12 on 16, the text
    /// colour at 75%.
    private let digits: [NSAttributedString.Key: Any]
    private let words: [NSAttributedString.Key: Any]

    /// Each unit in a box filled with `accentSoft`, the number above its word, the boxes
    /// side by side at the component's alignment (the "Live data blocks" board).
    init(_ countdown: Countdown, style: InAppStyle, ended: @escaping () -> Void) {
        self.countdown = countdown
        self.style = style
        self.ended = ended
        var digits = style.attributes(countdown.style, size: 24, weight: .bold, lineHeight: 28.0 / 24, color: style.text, align: .center)
        if let font = digits[.font] as? UIFont {
            let features: [[UIFontDescriptor.FeatureKey: Int]] = [[.featureIdentifier: kNumberSpacingType, .typeIdentifier: kMonospacedNumbersSelector]]
            digits[.font] = UIFont(descriptor: font.fontDescriptor.addingAttributes([.featureSettings: features]), size: font.pointSize)
        }
        self.digits = digits
        let wordColor = (style.color(countdown.style.textColor) ?? style.text).withAlphaComponent(0.75)
        words = style.attributes(TextStyle(), size: 12, weight: .regular, lineHeight: 16.0 / 12, color: wordColor, align: .center)
        super.init(frame: .zero)
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = 8
        row.alignment = .fill
        row.distribution = .fill
        var first: UIView?
        for _ in countdown.units {
            let number = UILabel()
            let word = UILabel()
            for label in [number, word] {
                label.textAlignment = .center
                label.adjustsFontForContentSizeCategory = true
                label.numberOfLines = 1
            }
            let column = UIStackView(arrangedSubviews: [number, word])
            column.axis = .vertical
            column.spacing = 2
            column.alignment = .center
            let box = UIView()
            box.backgroundColor = style.accentSoft
            box.layer.cornerRadius = 10
            box.layer.cornerCurve = .continuous
            column.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(column)
            NSLayoutConstraint.activate([
                column.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
                column.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8),
                column.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 6),
                column.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -6),
                box.widthAnchor.constraint(greaterThanOrEqualToConstant: 56),
            ])
            row.addArrangedSubview(box)
            // The boxes as wide as each other (once both are in the row: before, this throws).
            if let first { box.widthAnchor.constraint(equalTo: first.widthAnchor).isActive = true } else { first = box }
            units.append((number, word))
        }
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        var constraints = [
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
        ]
        switch countdown.align {
        case .start: constraints.append(row.leadingAnchor.constraint(equalTo: leadingAnchor))
        case .center: constraints.append(row.centerXAnchor.constraint(equalTo: centerXAnchor))
        case .end: constraints.append(row.trailingAnchor.constraint(equalTo: trailingAnchor))
        }
        NSLayoutConstraint.activate(constraints)
        isAccessibilityElement = true
        accessibilityTraits = [.staticText, .updatesFrequently]
        tick()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// It reached zero: it ends once, however many times it ticks.
    private var finished = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        timer?.invalidate()
        timer = nil
        guard window != nil, !finished else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        let left = max(0, Int(countdown.endsAt.timeIntervalSinceNow.rounded(.up)))
        if left == 0, !finished {
            finished = true
            timer?.invalidate()
            if countdown.dismissAtZero {
                // Once the step being drawn is finished, so the display can take down
                // all of it. One that ends before the message shows closes as it shows.
                DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.ended() } }
            } else {
                isHidden = true
            }
        }
        var rest = left
        var parts: [(String, String)] = []
        for unit in countdown.units {
            let size: Int
            switch unit {
            case .days: size = 86_400
            case .hours: size = 3600
            case .minutes: size = 60
            case .seconds: size = 1
            }
            let value = rest / size
            rest -= value * size
            parts.append((String(format: "%02d", value), countdown.labels[unit] ?? unit.rawValue))
        }
        for (labels, part) in zip(units, parts) where labels.number.attributedText?.string != part.0 {
            labels.number.attributedText = NSAttributedString(string: part.0, attributes: digits)
            if labels.word.attributedText == nil { labels.word.attributedText = NSAttributedString(string: part.1, attributes: words) }
        }
        accessibilityLabel = parts.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
    }
}
/// Holds a child that fits its content inside a stretching column: at the start, never
/// wider than the column. Or, `spans`, as wide as the holder, to keep text in a row from
/// the stack's own rules for text.
final class InAppFitHolder: UIView {
    init(_ child: UIView, spans: Bool = false) {
        super.init(frame: .zero)
        child.translatesAutoresizingMaskIntoConstraints = false
        addSubview(child)
        NSLayoutConstraint.activate([
            child.topAnchor.constraint(equalTo: topAnchor), child.bottomAnchor.constraint(equalTo: bottomAnchor),
            child.leadingAnchor.constraint(equalTo: leadingAnchor),
            spans ? child.trailingAnchor.constraint(equalTo: trailingAnchor) : child.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}
#endif
