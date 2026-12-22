#if canImport(UIKit) && !os(watchOS)
import UIKit

/// A question's control with its label and the message saying what holds it back
/// (format 10.2). What the contact enters goes to the display at once, and is drawn again
/// from it when the step is drawn again.
class InAppQuestionView: UIView {
    let questionId: String
    let asked: Asked
    let style: InAppStyle
    /// Not owned: the builder owns its question views.
    private(set) weak var builder: InAppComponentBuilder?
    var display: InAppDisplay? { builder?.display }

    private let stack = UIStackView()
    private let problem = UILabel()
    private let problemFont: UIFont
    /// Holds the problem, in from the start as far as the control's words: the board's 16
    /// point alert icon, 6 from the words.
    private let problemHolder = UIStackView()
    private let problemIcon = UIImageView()
    /// Shows the problem in the error colour while there is one.
    private(set) var hasProblem = false

    init(asked: Asked, builder: InAppComponentBuilder) {
        questionId = asked.questionId
        self.asked = asked
        style = builder.style
        self.builder = builder
        problemFont = builder.style.font(size: 14, style: .footnote)
        super.init(frame: .zero)
        stack.axis = .vertical
        // 6 from the label to the control and from the control to its problem.
        stack.spacing = 6
        addSubview(stack)
        pinEdges(stack, to: self)
        if asked.showLabel {
            let label = UILabel()
            label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
            let attributes = style.attributes(asked.style, size: 16, weight: .semibold, lineHeight: 22.0 / 16, color: style.text)
            let words = NSMutableAttributedString(string: style.words(asked.label, asked.style), attributes: attributes)
            // A required question's mark, in the error colour.
            if asked.required {
                var mark = attributes
                mark[.foregroundColor] = style.error
                words.append(NSAttributedString(string: " *", attributes: mark))
            }
            label.attributedText = words
            label.isAccessibilityElement = false
            stack.addArrangedSubview(label)
        }
        problem.numberOfLines = 0
        problem.adjustsFontForContentSizeCategory = true
        problem.font = problemFont
        problem.textColor = style.error
        problemIcon.image = UIImage(systemName: "exclamationmark.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .regular))
        problemIcon.tintColor = style.error
        problemIcon.contentMode = .scaleAspectFit
        problemIcon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        problemIcon.heightAnchor.constraint(equalToConstant: max(16, problemFont.lineHeight)).isActive = true
        problemIcon.isAccessibilityElement = false
        problemHolder.axis = .horizontal
        problemHolder.alignment = .top
        problemHolder.spacing = 6
        problemHolder.addArrangedSubview(problemIcon)
        problemHolder.addArrangedSubview(problem)
        problemHolder.isLayoutMarginsRelativeArrangement = true
        problemHolder.insetsLayoutMarginsFromSafeArea = false
        problemHolder.isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Adds the control under the label, and the problem under it, `indent` in from the
    /// start (a checkbox's, under its words). `gap`: from the label to the control.
    func add(_ control: UIView, indent: CGFloat = 0, gap: CGFloat = 6, icon: Bool = true) {
        problemIcon.isHidden = !icon
        if let label = stack.arrangedSubviews.last { stack.setCustomSpacing(gap, after: label) }
        stack.addArrangedSubview(control)
        problemHolder.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: indent, bottom: 0, trailing: 0)
        stack.addArrangedSubview(problemHolder)
    }

    /// The name VoiceOver reads for the control: the label, and "required" when it is.
    var spokenLabel: String { asked.required ? "\(asked.label), required" : asked.label }

    func show(problem message: String?) {
        hasProblem = message != nil
        problem.text = message
        problemHolder.isHidden = message == nil
        problemChanged()
    }

    /// Redraws the edges in the error colour, or back.
    func problemChanged() {}

    /// The view VoiceOver moves to when this question holds the step back.
    var focusTarget: UIView { self }

    /// Clears the problem once the contact changes the entry.
    func entered(_ entry: Entry) {
        display?.entered(questionId, entry)
        if hasProblem { show(problem: nil) }
    }
}

// MARK: - Choices

/// A choice question in one of its styles (format 6.8).
final class InAppChoiceView: InAppQuestionView {
    private let picker: ChoicePicker
    private let options: [ChoicePicker.Option]
    private var optionViews: [OptionButton] = []
    private var otherField: InAppTextInput?
    private var dropdown: InAppButton?

    init(_ picker: ChoicePicker, builder: InAppComponentBuilder) {
        self.picker = picker
        options = picker.shuffle ? picker.options.shuffled() : picker.options
        super.init(asked: picker.asked, builder: builder)
        add(controls(), gap: 8)
        refresh()
        // VoiceOver says the question as it moves in to the options; a dropdown says it
        // itself.
        if dropdown == nil {
            accessibilityContainerType = .semanticGroup
            accessibilityLabel = spokenLabel
        }
    }

    private var chosen: [OptionValue] {
        if case .chosen(let values)? = display?.entry(questionId) { return values }
        return []
    }

    private func controls() -> UIView {
        let column = UIStackView()
        column.axis = .vertical
        column.spacing = 8
        switch picker.style {
        case .dropdown:
            let button = InAppButton(type: .custom)
            button.contentHorizontalAlignment = .leading
            // 16 in from the edge, with a chevron at the end.
            button.contentEdgeInsets = style.insets(top: 10, start: 16, bottom: 10, end: 40)
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
            addChevron(to: button, size: 14, inset: 16, style: style)
            button.layer.cornerRadius = CGFloat(style.theme.borderRadius)
            button.layer.borderWidth = 1
            button.edge = style.border
            button.refreshColors()
            button.titleLabel?.numberOfLines = 0
            button.titleLabel?.adjustsFontForContentSizeCategory = true
            button.onTap = { [weak self] in self?.chooseFromList() }
            button.accessibilityHint = nil
            dropdown = button
            column.addArrangedSubview(button)
        case .list:
            for option in options { column.addArrangedSubview(optionButton(option, mark: true)) }
        case .chips:
            let flow = InAppFlowView(spacing: 8)
            for option in options { flow.addSubview(optionButton(option, mark: false)) }
            column.addArrangedSubview(flow)
        case .scale:
            // The numbers wrap, 6 to a row.
            let grid = UIStackView()
            grid.axis = .vertical
            grid.spacing = 4
            for start in stride(from: 0, to: options.count, by: 6) {
                let row = UIStackView()
                row.axis = .horizontal
                row.spacing = 4
                row.distribution = .fillEqually
                for option in options[start..<min(start + 6, options.count)] { row.addArrangedSubview(optionButton(option, mark: false)) }
                // A short last row keeps the cells' width.
                for _ in 0..<(6 - row.arrangedSubviews.count) where options.count > 6 { row.addArrangedSubview(UIView()) }
                grid.addArrangedSubview(row)
            }
            column.addArrangedSubview(grid)
        case .stars, .emoji:
            let row = UIStackView()
            row.axis = .horizontal
            // Stars touch, each a 48 point target.
            row.spacing = picker.style == .stars ? 0 : 4
            row.alignment = .center
            let faces = options.count == 3 ? ["\u{1F61E}", "\u{1F610}", "\u{1F60A}"] : ["\u{1F620}", "\u{1F61E}", "\u{1F610}", "\u{1F642}", "\u{1F604}"]
            for (index, option) in options.enumerated() {
                let button = optionButton(option, mark: false)
                if picker.style == .emoji { button.symbol = index < faces.count ? faces[index] : option.label }
                row.addArrangedSubview(button)
            }
            row.addArrangedSubview(UIView())
            column.addArrangedSubview(row)
        }
        // The end labels show under the options; on a scale they're read before them.
        if picker.style == .scale || picker.style == .stars || picker.style == .emoji, picker.minLabel != nil || picker.maxLabel != nil {
            let ends = scaleEnds()
            column.addArrangedSubview(ends)
            if picker.style == .scale, let grid = column.arrangedSubviews.first { column.accessibilityElements = [ends, grid] }
        }
        if let option = options.first(where: { $0.other != nil }), let other = option.other {
            let field = InAppTextInput(style: style, lines: 1)
            field.placeholder = other.placeholder
            field.maxLength = other.maxLength
            field.accessibilityLabel = other.placeholder ?? option.label
            if case .text(let words)? = display?.entry(other.questionId) { field.text = words }
            field.onChange = { [weak self] words in self?.display?.entered(other.questionId, .text(words)) }
            // Choosing it sent nothing, as it asks for words first: the Done key does.
            if picker.submitOnChoose { field.onDone = { [weak self] in self?.display?.submitOnChoose() } }
            field.isHidden = true
            otherField = field
            column.addArrangedSubview(field)
            // Read last, after the end labels and options.
            if column.accessibilityElements != nil { column.accessibilityElements?.append(field) }
        }
        return column
    }

    /// The end labels of a scale, stars or faces, either side.
    private func scaleEnds() -> UIView {
        let ends = UIStackView()
        ends.axis = .horizontal
        ends.distribution = .equalSpacing
        for words in [picker.minLabel, picker.maxLabel] {
            let label = UILabel()
            label.text = words
            label.font = style.font(size: 14, style: .footnote)
            label.textColor = style.mutedText
            label.adjustsFontForContentSizeCategory = true
            ends.addArrangedSubview(label)
        }
        return ends
    }

    private func optionButton(_ option: ChoicePicker.Option, mark: Bool) -> OptionButton {
        let button = OptionButton(option: option, style: style, mark: mark ? (picker.multiple ? .box : .circle) : nil, kind: picker.style, textStyle: picker.asked.style)
        button.onTap = { [weak self] in self?.toggle(option.value) }
        // Read as "2 of 3".
        button.accessibilityValue = "\(optionViews.count + 1) of \(options.count)"
        optionViews.append(button)
        return button
    }

    private func toggle(_ value: OptionValue) {
        var values = chosen
        if picker.multiple {
            if let index = values.firstIndex(of: value) {
                values.remove(at: index)
            } else if values.count < picker.maxSelections {
                values.append(value)
            } else {
                return
            }
        } else {
            values = [value]
        }
        entered(.chosen(values))
        refresh()
        if picker.submitOnChoose, !picker.multiple, options.first(where: { $0.value == value })?.other == nil {
            display?.submitOnChoose()
        }
    }

    private func refresh() {
        let values = chosen
        let rank = options.firstIndex { $0.value == values.first } ?? -1
        // At the most choices, the rest can't be chosen until one is taken off.
        let full = picker.multiple && values.count >= picker.maxSelections
        for (index, button) in optionViews.enumerated() {
            let picked = values.contains(button.option.value)
            // Stars fill up to the one chosen; only that one is read as chosen.
            button.set(chosen: picker.style == .stars ? index <= rank : picked, problem: hasProblem)
            if picker.style == .stars { button.accessibilityTraits = index == rank ? [.button, .selected] : .button }
            button.isEnabled = !(full && !picked)
            // Once a face is chosen, the others fade back.
            let faded = picker.style == .emoji && !values.isEmpty && !picked
            button.restingAlpha = full && !picked ? 0.45 : faded ? 0.5 : 1
        }
        let otherChosen = options.contains { $0.other != nil && values.contains($0.value) }
        otherField?.isHidden = !otherChosen
        if let dropdown {
            let label = options.first { values.contains($0.value) }?.label
            // The placeholder in the text at 65%.
            let attributes = style.attributes(picker.asked.style, size: 16, weight: .regular, lineHeight: 22.0 / 16, color: label == nil ? style.text.withAlphaComponent(0.65) : style.text)
            dropdown.setAttributedTitle(NSAttributedString(string: label ?? picker.placeholder ?? "Choose an option", attributes: attributes), for: .normal)
            dropdown.accessibilityLabel = spokenLabel
            dropdown.accessibilityValue = label
            dropdown.edge = hasProblem ? style.error : style.border
            dropdown.layer.borderWidth = hasProblem ? 2 : 1
            dropdown.refreshColors()
        }
    }

    override func problemChanged() { refresh() }

    override var focusTarget: UIView { dropdown ?? optionViews.first ?? self }

    /// A dropdown's options, as a sheet from the bottom; a long list with a search field.
    private func chooseFromList() {
        guard let presenter = window?.rootViewController?.topmost else { return }
        if options.count > InAppListPicker.searchable {
            // A question that isn't required is emptied by its first row, its placeholder.
            let empties = !picker.asked.required && !chosen.isEmpty
            let first = empties ? [InAppListPicker.Row(title: picker.placeholder ?? "Choose an option")] : []
            let current = options.firstIndex { chosen.contains($0.value) }.map { $0 + first.count }
            InAppListPicker.present(first + options.map { .init(title: $0.label) }, title: asked.label, chosen: current, from: presenter) { [weak self] row in
                guard let self else { return }
                if empties, row == 0 { return self.empty() }
                self.toggle(self.options[row - first.count].value)
            }
            return
        }
        let sheet = UIAlertController(title: asked.label, message: nil, preferredStyle: .actionSheet)
        for option in options {
            sheet.addAction(UIAlertAction(title: option.label, style: .default) { [weak self] _ in self?.toggle(option.value) })
        }
        // A question that isn't required is emptied again by choosing its placeholder, as
        // on the web.
        if !picker.asked.required, !chosen.isEmpty {
            sheet.addAction(UIAlertAction(title: picker.placeholder ?? "Choose an option", style: .default) { [weak self] _ in
                self?.empty()
            })
        }
        // The system sheet's own way out, in the SDK's English (format 6.1).
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        sheet.popoverPresentationController?.sourceView = dropdown
        sheet.popoverPresentationController?.sourceRect = dropdown?.bounds ?? .zero
        presenter.present(sheet, animated: true)
    }

    private func empty() {
        entered(.chosen([]))
        refresh()
    }
}

/// One option: a row with a mark, a chip, a star, a face or a number.
final class OptionButton: InAppButton {
    enum Mark { case circle, box }

    let option: ChoicePicker.Option
    private let style: InAppStyle
    private let kind: ChoicePicker.Style
    private let textStyle: TextStyle
    private let markView: InAppMarkView?
    private var detailLabel: UILabel?
    var symbol: String? { didSet { set(chosen: isSelected, problem: false) } }

    init(option: ChoicePicker.Option, style: InAppStyle, mark: Mark?, kind: ChoicePicker.Style, textStyle: TextStyle) {
        self.option = option
        self.style = style
        self.kind = kind
        self.textStyle = textStyle
        markView = mark.map { InAppMarkView(style: style, box: $0 == .box) }
        super.init(frame: .zero)
        titleLabel?.numberOfLines = 0
        titleLabel?.adjustsFontForContentSizeCategory = true
        contentHorizontalAlignment = mark == nil ? .center : .leading
        layer.cornerRadius = CGFloat(style.theme.borderRadius)
        switch kind {
        case .stars:
            widthAnchor.constraint(equalToConstant: 48).isActive = true
            heightAnchor.constraint(equalToConstant: 48).isActive = true
        case .scale:
            heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        default:
            heightAnchor.constraint(greaterThanOrEqualToConstant: mark == nil ? 44 : 48).isActive = true
            widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        }
        accessibilityLabel = option.label
        // A drawn mark at the start: a 22 point ring or box.
        if let markView {
            markView.translatesAutoresizingMaskIntoConstraints = false
            markView.isUserInteractionEnabled = false
            addSubview(markView)
            NSLayoutConstraint.activate([
                markView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
                markView.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }
        // Words at the option's end in the list style, such as a price (format 6.19).
        if mark != nil, let detail = option.detail, !detail.isEmpty {
            let label = UILabel()
            label.font = style.font(size: 16)
            label.adjustsFontForContentSizeCategory = true
            label.textColor = style.text
            label.text = detail
            label.textAlignment = .natural
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            label.translatesAutoresizingMaskIntoConstraints = false
            label.isAccessibilityElement = false
            addSubview(label)
            NSLayoutConstraint.activate([
                label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
                label.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
            detailLabel = label
            accessibilityLabel = "\(option.label), \(detail)"
        }
        contentEdgeInsets = insets()
        set(chosen: false, problem: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// 12 by 16 inside; past the mark and 12 more at the start, and clear of the detail at
    /// the end.
    private func insets() -> UIEdgeInsets {
        let start: CGFloat = markView == nil ? (kind == .chips ? 16 : 8) : 16 + 22 + 12
        let end: CGFloat = detailLabel.map { 32 + $0.intrinsicContentSize.width } ?? (kind == .chips ? 16 : markView == nil ? 8 : 16)
        let vertical: CGFloat = kind == .stars ? 0 : 12
        return style.insets(top: vertical, start: start, bottom: vertical, end: end)
    }

    /// The detail's width follows the text size.
    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory { contentEdgeInsets = insets() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // A chip is fully round at any text size.
        if kind == .chips { round(layer, .greatestFiniteMagnitude) }
    }

    func set(chosen: Bool, problem: Bool) {
        isSelected = chosen
        // Chips and scale cells chosen fill with the accent; a listed option keeps its
        // background and takes an accent edge (the questions board).
        let filled = chosen && (kind == .chips || kind == .scale)
        let color = filled ? style.buttonText : style.text
        var title = symbol ?? option.label
        if filled, kind == .chips { title = "\u{2713} " + title }
        let size: Double = kind == .emoji ? 30 : 16
        let attributes = style.attributes(textStyle, size: size, weight: .regular, lineHeight: 22.0 / 16, color: textStyle.textColor != nil && !filled ? style.color(textStyle.textColor) ?? color : color)
        if kind == .stars {
            // A 36 point star: outlined in the border colour, or filled with the accent.
            let configuration = UIImage.SymbolConfiguration(pointSize: 30, weight: .light)
            setImage(UIImage(systemName: chosen ? "star.fill" : "star", withConfiguration: configuration), for: .normal)
            tintColor = chosen ? style.accent : style.border
            setAttributedTitle(nil, for: .normal)
        } else {
            setAttributedTitle(NSAttributedString(string: title, attributes: attributes), for: .normal)
        }
        markView?.set(on: chosen, problem: problem)
        switch kind {
        case .stars:
            backgroundColor = nil
            edge = nil
            layer.borderWidth = 0
        case .emoji:
            // The face chosen on a soft tint, with an accent edge.
            backgroundColor = chosen ? style.accentSoft : nil
            edge = chosen ? style.accent : nil
            layer.borderWidth = chosen ? 1 : 0
        default:
            backgroundColor = filled ? style.accent : nil
            // A problem shows on a listed option's mark, not on its edge.
            edge = chosen ? style.accent : style.border
            layer.borderWidth = 1
        }
        refreshColors()
        accessibilityTraits = chosen ? [.button, .selected] : .button
    }
}

/// A radio ring or a checkbox, drawn: 22 points (a checkbox question's 24), its edge 1.5 in
/// the border colour; on, it fills with the accent and shows a dot or a tick; with a
/// problem, a 2 point error edge.
final class InAppMarkView: UIView {
    private let style: InAppStyle
    private let box: Bool
    private let inner = CAShapeLayer()
    private var on = false
    private var problem = false

    init(style: InAppStyle, box: Bool, size: CGFloat = 22) {
        self.style = style
        self.box = box
        super.init(frame: .zero)
        let scale = size / 22
        layer.cornerRadius = box ? 6 * scale : size / 2
        layer.cornerCurve = box ? .continuous : .circular
        // A tick, 2.6 wide with round ends, or a dot: drawn for 22 points, then scaled.
        if box {
            let path = UIBezierPath()
            path.move(to: CGPoint(x: 6, y: 11.5))
            path.addLine(to: CGPoint(x: 9.5, y: 15))
            path.addLine(to: CGPoint(x: 16, y: 7.5))
            inner.path = path.cgPath
            inner.lineWidth = 2.6
            inner.lineCap = .round
            inner.lineJoin = .round
            inner.fillColor = nil
        } else {
            inner.path = UIBezierPath(ovalIn: CGRect(x: 6, y: 6, width: 10, height: 10)).cgPath
        }
        inner.frame = CGRect(x: 0, y: 0, width: 22, height: 22)
        inner.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        inner.position = CGPoint(x: size / 2, y: size / 2)
        layer.addSublayer(inner)
        widthAnchor.constraint(equalToConstant: size).isActive = true
        heightAnchor.constraint(equalToConstant: size).isActive = true
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func set(on: Bool, problem: Bool) {
        self.on = on
        self.problem = problem
        refresh()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        refresh()
    }

    private func refresh() {
        let traits = traitCollection
        backgroundColor = on ? style.accent : nil
        layer.borderWidth = problem ? 2 : on ? 0 : 1.5
        layer.borderColor = (problem ? style.error : style.border).resolvedColor(with: traits).cgColor
        let white = style.buttonText.resolvedColor(with: traits).cgColor
        inner.isHidden = !on
        if box { inner.strokeColor = white } else { inner.fillColor = white }
    }
}

/// Lays its subviews out in rows, wrapping, as chips do.
final class InAppFlowView: UIView {
    private let spacing: CGFloat

    init(spacing: CGFloat) {
        self.spacing = spacing
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func arrange(width: CGFloat, apply: Bool) -> CGFloat {
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        for view in subviews {
            let size = view.systemLayoutSizeFitting(CGSize(width: width, height: UIView.layoutFittingCompressedSize.height))
            let itemWidth = min(size.width, width)
            if x > 0, x + itemWidth > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            if apply {
                view.translatesAutoresizingMaskIntoConstraints = true
                view.frame = CGRect(x: rtl ? width - x - itemWidth : x, y: y, width: itemWidth, height: size.height)
            }
            x += itemWidth + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return y + rowHeight
    }

    private var laidOutHeight: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        // Asks for a new height only when it changed, so each pass measures once.
        let height = arrange(width: bounds.width, apply: true)
        if height != laidOutHeight {
            laidOutHeight = height
            invalidateIntrinsicContentSize()
        }
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: arrange(width: bounds.width > 0 ? bounds.width : 300, apply: false))
    }
}

// MARK: - Text fields

/// A text question: one line or several, with the keyboard its type needs (format 6.9).
final class InAppTextFieldView: InAppQuestionView {
    private let field: TextField
    private let input: InAppTextInput
    private var countryButton: InAppButton?
    /// The message's language, for the names of countries.
    private let locale: Locale

    init(_ field: TextField, builder: InAppComponentBuilder) {
        self.field = field
        locale = Locale(identifier: builder.message.language)
        input = InAppTextInput(style: builder.style, lines: field.lines)
        super.init(asked: field.asked, builder: builder)
        input.placeholder = field.placeholder
        input.maxLength = field.maxLength
        input.accessibilityLabel = spokenLabel
        switch field.inputType {
        case .email:
            input.keyboard = .emailAddress
            input.contentType = .emailAddress
            input.plainWords = true
        case .phone:
            input.keyboard = .phonePad
            input.contentType = .telephoneNumber
        case .number:
            input.keyboard = field.decimalPlaces > 0 ? .decimalPad : .numberPad
            if (field.minValue ?? 0) < 0 { input.keyboard = .numbersAndPunctuation }
        case .text:
            input.keyboard = .default
        }
        switch field.autocomplete {
        case "email": input.contentType = .emailAddress
        case "given-name": input.contentType = .givenName
        case "family-name": input.contentType = .familyName
        case "tel": input.contentType = .telephoneNumber
        default: break
        }
        if case .text(let typed)? = builder.display?.entry(field.asked.questionId) { input.text = typed }
        input.onChange = { [weak self] typed in self?.entered(.text(typed)) }
        if field.countries != nil {
            // One box: the country code and a chevron, a line, then the number.
            let box = InAppBoxView()
            box.apply(Box(borderRadius: style.theme.borderRadius), style: style)
            box.clipsToBounds = true
            box.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
            let row = UIStackView()
            row.axis = .horizontal
            row.alignment = .fill
            let button = InAppButton(type: .custom)
            button.contentEdgeInsets = style.insets(top: 0, start: 12, bottom: 0, end: 28)
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.onTap = { [weak self] in self?.chooseCountry() }
            button.accessibilityLabel = "Country"
            addChevron(to: button, size: 12, inset: 10, style: style)
            countryButton = button
            let line = UIView()
            line.backgroundColor = style.border
            line.widthAnchor.constraint(equalToConstant: 1).isActive = true
            row.addArrangedSubview(button)
            row.addArrangedSubview(line)
            row.addArrangedSubview(input)
            box.addSubview(row)
            pinEdges(row, to: box)
            input.frameView = box
            add(box)
            showCountry()
        } else {
            add(input)
        }
    }

    private func showCountry() {
        guard let country = display?.country(for: field) else { return }
        let attributes = style.attributes(TextStyle(), size: 16, weight: .regular, lineHeight: 1.3, color: style.text)
        countryButton?.setAttributedTitle(NSAttributedString(string: "\(country.letters) +\(country.code)", attributes: attributes), for: .normal)
        countryButton?.accessibilityValue = "\(name(country)), +\(country.code)"
    }

    private func chooseCountry() {
        guard let presenter = window?.rootViewController?.topmost else { return }
        // By name, in the message's language, as on the web.
        let countries = (field.countries ?? []).map { (country: $0, name: name($0)) }
            .sorted { $0.name.compare($1.name, locale: locale) == .orderedAscending }
        let current = display?.country(for: field)?.letters
        InAppListPicker.present(
            countries.map { .init(title: "\(flag($0.country.letters)) \($0.name) +\($0.country.code)", keywords: $0.country.letters) },
            title: nil, chosen: countries.firstIndex { $0.country.letters == current }, from: presenter
        ) { [weak self] row in
            guard let self else { return }
            self.display?.entered(countryKey(self.questionId), .text(countries[row].country.letters))
            self.showCountry()
        }
    }

    private func name(_ country: TextField.Country) -> String {
        locale.localizedString(forRegionCode: country.letters) ?? country.letters
    }

    override func problemChanged() { input.problem = hasProblem }
    override var focusTarget: UIView { input }
}

/// A field to type in: one line, or several.
final class InAppTextInput: InAppBoxView, UITextFieldDelegate, UITextViewDelegate {
    private let single: UITextField?
    private let multi: UITextView?
    private let placeholderLabel = UILabel()
    private let style: InAppStyle
    var maxLength = 1000
    var onChange: (String) -> Void = { _ in }
    /// The keyboard's Done key, on a field of one line.
    var onDone: () -> Void = {}
    var problem = false { didSet { applyEdge() } }
    private var typing = false
    /// The box around the field and what's beside it (the phone field's), which then
    /// draws the edge in place of the field.
    weak var frameView: InAppBoxView? { didSet { applyEdge() } }
    /// No capitals or corrections, as for an email address.
    var plainWords = false {
        didSet {
            single?.autocapitalizationType = plainWords ? .none : .sentences
            single?.autocorrectionType = plainWords ? .no : .default
            single?.spellCheckingType = plainWords ? .no : .default
        }
    }

    init(style: InAppStyle, lines: Int) {
        self.style = style
        if lines > 1 {
            multi = UITextView()
            single = nil
        } else {
            single = UITextField()
            multi = nil
        }
        super.init(frame: .zero)
        // 16 inside its edge, 12 at the top of several lines.
        apply(Box(padding: Insets(top: lines > 1 ? 12 : 10, end: 16, bottom: lines > 1 ? 12 : 10, start: 16), borderRadius: style.theme.borderRadius), style: style)
        let font = style.font(size: 16)
        let control: UIView
        if let single {
            single.font = font
            single.textColor = style.text
            single.adjustsFontForContentSizeCategory = true
            single.delegate = self
            single.returnKeyType = .done
            single.addTarget(self, action: #selector(changed), for: .editingChanged)
            single.addTarget(self, action: #selector(began), for: .editingDidBegin)
            single.addTarget(self, action: #selector(ended), for: .editingDidEnd)
            single.tintColor = style.accent
            single.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
            control = single
        } else if let multi {
            multi.font = font
            multi.textColor = style.text
            multi.backgroundColor = .clear
            multi.adjustsFontForContentSizeCategory = true
            multi.isScrollEnabled = false
            multi.textContainerInset = .zero
            multi.textContainer.lineFragmentPadding = 0
            multi.delegate = self
            multi.tintColor = style.accent
            // 92 high at least, its lines 22 apart.
            multi.heightAnchor.constraint(greaterThanOrEqualToConstant: max(68, 22 * font.pointSize / 16 * CGFloat(lines))).isActive = true
            control = multi
            placeholderLabel.font = font
            placeholderLabel.textColor = style.text.withAlphaComponent(0.65)
            placeholderLabel.numberOfLines = 0
            placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
            multi.addSubview(placeholderLabel)
            NSLayoutConstraint.activate([
                placeholderLabel.topAnchor.constraint(equalTo: multi.topAnchor),
                placeholderLabel.leadingAnchor.constraint(equalTo: multi.leadingAnchor),
                placeholderLabel.widthAnchor.constraint(equalTo: multi.widthAnchor),
            ])
        } else {
            control = UIView()
        }
        control.translatesAutoresizingMaskIntoConstraints = false
        addSubview(control)
        NSLayoutConstraint.activate([
            control.topAnchor.constraint(equalTo: layoutMarginsGuide.topAnchor),
            control.bottomAnchor.constraint(equalTo: layoutMarginsGuide.bottomAnchor),
            control.leadingAnchor.constraint(equalTo: layoutMarginsGuide.leadingAnchor),
            control.trailingAnchor.constraint(equalTo: layoutMarginsGuide.trailingAnchor),
        ])
        applyEdge()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    var text: String {
        get { single?.text ?? multi?.text ?? "" }
        set {
            single?.text = newValue
            multi?.text = newValue
            placeholderLabel.isHidden = !newValue.isEmpty
        }
    }

    var placeholder: String? {
        didSet {
            single?.attributedPlaceholder = placeholder.map { NSAttributedString(string: $0, attributes: [.foregroundColor: style.text.withAlphaComponent(0.65)]) }
            placeholderLabel.text = placeholder
        }
    }

    var keyboard: UIKeyboardType = .default {
        didSet {
            single?.keyboardType = keyboard
            multi?.keyboardType = keyboard
        }
    }

    var contentType: UITextContentType? {
        didSet {
            single?.textContentType = contentType
            multi?.textContentType = contentType
        }
    }

    override var accessibilityLabel: String? {
        didSet {
            single?.accessibilityLabel = accessibilityLabel
            multi?.accessibilityLabel = accessibilityLabel
        }
    }

    /// 1 in the border colour; 2 in the accent while typing, or in the error colour.
    private func applyEdge() {
        let edge = Effects(borderWidth: problem || typing ? 2 : 1)
        let color = problem ? style.error : typing ? style.accent : style.border
        if let frameView {
            applyEffects(Effects(borderWidth: 0), borderColor: nil)
            frameView.applyEffects(edge, borderColor: color)
        } else {
            applyEffects(edge, borderColor: color)
        }
    }

    @objc private func changed() {
        placeholderLabel.isHidden = !text.isEmpty
        onChange(text)
    }

    @objc private func began() {
        typing = true
        applyEdge()
    }

    @objc private func ended() {
        typing = false
        applyEdge()
    }

    func textViewDidBeginEditing(_ textView: UITextView) { began() }
    func textViewDidEndEditing(_ textView: UITextView) { ended() }

    func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
        fits(string, in: range, of: textField)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        onDone()
        return true
    }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        fits(text, in: range, of: textView)
    }

    func textViewDidChange(_ textView: UITextView) { changed() }

    /// Whether `added` may go in whole: no more than its most characters, counted as the
    /// format counts them. Of longer words pasted or filled in, the part that fits goes in,
    /// as in a browser. Text already too long (a newer revision allows less) can always get
    /// shorter.
    private func fits(_ added: String, in range: NSRange, of control: UITextInput) -> Bool {
        let room = maxLength - (text.utf16.count - range.length)
        guard added.utf16.count > max(room, range.length) else { return true }
        let part = added.start(utf16: room)
        guard !part.isEmpty, let start = control.position(from: control.beginningOfDocument, offset: range.location),
              let end = control.position(from: start, offset: range.length), let place = control.textRange(from: start, to: end)
        else { return false }
        control.replace(place, withText: part)
        changed()
        return false
    }
}

// MARK: - Checkbox

/// A box to tick, with its label, which may hold links (format 6.12).
final class InAppCheckboxView: InAppQuestionView {
    private let button = InAppButton(type: .custom)
    private let mark: InAppMarkView

    init(_ box: Checkbox, builder: InAppComponentBuilder) {
        mark = InAppMarkView(style: builder.style, box: true, size: 24)
        super.init(asked: Asked(
            questionId: box.asked.questionId, label: box.asked.label, showLabel: false, required: box.asked.required,
            requiredMessage: box.asked.requiredMessage, style: box.asked.style
        ), builder: builder)
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = 0
        row.alignment = .top
        // The 24 point box and 12 to the words; the words tick it too, so the row is the
        // target.
        button.widthAnchor.constraint(equalToConstant: 36).isActive = true
        button.heightAnchor.constraint(equalToConstant: 44).isActive = true
        mark.translatesAutoresizingMaskIntoConstraints = false
        mark.isUserInteractionEnabled = false
        button.addSubview(mark)
        mark.leadingAnchor.constraint(equalTo: button.leadingAnchor).isActive = true
        button.onTap = { [weak self] in self?.toggle() }
        button.accessibilityLabel = box.asked.label
        row.addArrangedSubview(button)
        let label = InAppTextView(style: style)
        let base = style.attributes(box.asked.style, size: 16, weight: .regular, lineHeight: 22.0 / 16, color: style.text)
        let words = builder.spans(box.spans, text: box.asked.label + (box.asked.required ? " *" : ""), base: base, textStyle: box.asked.style)
        label.set(words, maxLines: nil) { [weak self] actions in self?.display?.activate(self?.questionId ?? "checkbox", actions) }
        // A tap on the words ticks it, unless it's on a link.
        label.addGestureRecognizer(InAppTap(ignoring: { [weak label] in label?.hasLink(at: $0.location(in: label)) == true }) { [weak self] in
            self?.toggle()
        })
        row.addArrangedSubview(label)
        // The box sits on the first line of the words, not in the middle of its target.
        let firstLine = style.font(size: 16, style: .body).pointSize * 22 / 16
        mark.centerYAnchor.constraint(equalTo: label.topAnchor, constant: firstLine / 2).isActive = true
        // Its problem lines up with the words.
        add(row, indent: 36, icon: false)
        refresh()
    }

    private var ticked: Bool {
        if case .ticked(true)? = display?.entry(questionId) { return true }
        return false
    }

    private func toggle() {
        entered(.ticked(!ticked))
        refresh()
    }

    private func refresh() {
        mark.set(on: ticked, problem: hasProblem)
        button.accessibilityTraits = ticked ? [.button, .selected] : .button
        button.accessibilityValue = ticked ? "Ticked" : "Not ticked"
    }

    override func problemChanged() { refresh() }
    override var focusTarget: UIView { button }
}

/// A chevron pointing down at `button`'s end, `inset` from it, for a control that opens a
/// list.
@MainActor
func addChevron(to button: UIView, size: CGFloat, inset: CGFloat, style: InAppStyle) {
    let chevron = UIImageView(image: UIImage(systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .semibold)))
    chevron.tintColor = style.text.withAlphaComponent(0.65)
    chevron.isAccessibilityElement = false
    chevron.isUserInteractionEnabled = false
    chevron.translatesAutoresizingMaskIntoConstraints = false
    button.addSubview(chevron)
    NSLayoutConstraint.activate([
        chevron.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -inset),
        chevron.centerYAnchor.constraint(equalTo: button.centerYAnchor),
    ])
}

/// A country's flag, from its two letters.
func flag(_ letters: String) -> String {
    String(String.UnicodeScalarView(letters.uppercased().unicodeScalars.compactMap { Unicode.Scalar(127_397 + $0.value) }))
}

extension UIViewController {
    /// The controller showing now, to present a sheet from.
    var topmost: UIViewController {
        var top = self
        while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }
}
#endif
