#if canImport(UIKit) && !os(watchOS)
import UIKit

/// One thing the options sheet offers for a message.
typealias InboxOption = (title: String, destructive: Bool, run: () -> Void)

/// One inbox message (the inbox board): the unread dot, its icon, the title with the time
/// beside it, the body, its picture and buttons, and an options button; tinted while unread.
final class InboxCell: UITableViewCell {
    /// The inbox's colours: the workspace's theme, or the system's and the default accent.
    struct Colors {
        let text: UIColor
        let muted: UIColor
        let accent: UIColor
        let buttonText: UIColor
        let background: UIColor
        /// Lines between rows and under the bar.
        let line: UIColor
        /// The unread dot, as the workspace's `unreadIndicatorColor` says.
        let unread: UIColor
        let style: InAppStyle?

        @MainActor
        init(_ look: InboxLook?) {
            let style = look?.style
            self.style = style
            text = style?.text ?? .label
            muted = style?.mutedText ?? .secondaryLabel
            accent = (style ?? InboxLook.own.style).accent
            buttonText = (style ?? InboxLook.own.style).buttonText
            background = style?.background ?? .systemBackground
            line = style?.divider ?? .separator
            unread = look.flatMap { style?.color(.named($0.unreadIndicatorColor)) } ?? accent
        }

        /// The theme's font at `size` (its base of 16), scaled with the user's text size;
        /// the system's before the workspace's look arrives.
        @MainActor
        func font(_ size: Double, _ weight: FontWeight, _ textStyle: UIFont.TextStyle) -> UIFont {
            (style ?? InboxLook.own.style).font(size: size, weight: weight, style: textStyle)
        }

        /// A label of the inbox's own words, that wraps and follows the user's text size.
        @MainActor
        func label(_ words: String, _ font: UIFont, _ color: UIColor, _ alignment: NSTextAlignment = .natural) -> UILabel {
            let label = UILabel()
            label.text = words
            label.font = font
            label.textColor = color
            label.textAlignment = alignment
            label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
            return label
        }
    }

    private let dot = UIView()
    /// The icon, 24 points in the middle of a softly filled tile.
    private let icon = UIImageView()
    private let tile = UIView()
    private let titleLabel = UILabel()
    private let timeLabel = UILabel()
    private let titleLine = UIStackView()
    /// The title line and what's below it.
    private let messageColumn = UIStackView()
    private static let iconSize: CGFloat = 24
    private let bodyLabel = UILabel()
    private let picture = UIImageView()
    private let buttons = InAppFlowView(spacing: 8)
    let optionsButton = InAppButton(type: .custom)
    /// The unread dot and the options button, level with the middle of the title's first line.
    private lazy var levelWithTitle = [dot, optionsButton].map { $0.centerYAnchor.constraint(equalTo: titleLabel.firstBaselineAnchor) }
    /// The options button at the row's end, for a message read left to right or right to left.
    private lazy var optionsOnRight = optionsButton.rightAnchor.constraint(equalTo: contentView.rightAnchor, constant: -4)
    private lazy var optionsOnLeft = optionsButton.leftAnchor.constraint(equalTo: contentView.leftAnchor, constant: 4)
    private lazy var pictureRatio = picture.heightAnchor.constraint(equalTo: picture.widthAnchor, multiplier: 0.5)
    private var onButton: (KiroraInboxButtonType) -> Void = { _ in }
    private var onOptions: () -> Void = {}
    private var onImageFailed: (String) -> Void = { _ in }
    private var shownId: String?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        dot.layer.cornerRadius = 4.5
        dot.widthAnchor.constraint(equalToConstant: 9).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 9).isActive = true
        icon.contentMode = .scaleAspectFit
        icon.translatesAutoresizingMaskIntoConstraints = false
        tile.addSubview(icon)
        tile.layer.cornerRadius = 10
        NSLayoutConstraint.activate([
            tile.widthAnchor.constraint(equalToConstant: 40), tile.heightAnchor.constraint(equalToConstant: 40),
            icon.widthAnchor.constraint(equalToConstant: Self.iconSize), icon.heightAnchor.constraint(equalToConstant: Self.iconSize),
            icon.centerXAnchor.constraint(equalTo: tile.centerXAnchor), icon.centerYAnchor.constraint(equalTo: tile.centerYAnchor),
        ])
        for label in [titleLabel, bodyLabel] { label.numberOfLines = 0 }
        for label in [titleLabel, bodyLabel, timeLabel] { label.adjustsFontForContentSizeCategory = true }
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        picture.contentMode = .scaleAspectFill
        picture.clipsToBounds = true
        picture.layer.cornerRadius = 10
        optionsButton.setImage(UIImage(systemName: "ellipsis", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)), for: .normal)
        optionsButton.widthAnchor.constraint(equalToConstant: 44).isActive = true
        optionsButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
        optionsButton.onTap = { [weak self] in self?.onOptions() }
        optionsButton.layer.cornerRadius = 10
        for label in [titleLabel, timeLabel] { titleLine.addArrangedSubview(label) }
        // Only this line leaves room for the options button: what's below has the full width.
        // The button is 44 wide and 4 from the edge, with 4 before it; the row's margin gives 16.
        titleLine.isLayoutMarginsRelativeArrangement = true
        titleLine.insetsLayoutMarginsFromSafeArea = false
        titleLine.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 36)
        arrangeTitle()
        for view in [titleLine, bodyLabel, picture, buttons] { messageColumn.addArrangedSubview(view) }
        messageColumn.axis = .vertical
        messageColumn.spacing = 4
        messageColumn.setCustomSpacing(12, after: bodyLabel)
        messageColumn.setCustomSpacing(12, after: picture)
        // The dot, in a column of its own width.
        let markColumn = UIView()
        dot.translatesAutoresizingMaskIntoConstraints = false
        markColumn.addSubview(dot)
        NSLayoutConstraint.activate([
            dot.topAnchor.constraint(greaterThanOrEqualTo: markColumn.topAnchor),
            dot.leadingAnchor.constraint(equalTo: markColumn.leadingAnchor),
            dot.trailingAnchor.constraint(equalTo: markColumn.trailingAnchor),
            dot.bottomAnchor.constraint(lessThanOrEqualTo: markColumn.bottomAnchor),
        ])
        let content = UIStackView(arrangedSubviews: [tile, messageColumn])
        content.axis = .horizontal
        content.spacing = 12
        content.alignment = .top
        content.isLayoutMarginsRelativeArrangement = true
        content.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 0)
        // The options button is taller than the title's line, so it's placed over the row.
        optionsButton.translatesAutoresizingMaskIntoConstraints = false
        let row = UIStackView(arrangedSubviews: [markColumn, content])
        row.axis = .horizontal
        row.spacing = 4
        row.alignment = .top
        // Margins, not constraints: these turn round with the message's direction.
        row.isLayoutMarginsRelativeArrangement = true
        row.insetsLayoutMarginsFromSafeArea = false
        row.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 16)
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        contentView.addSubview(optionsButton)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 16),
            row.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -16),
            row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
        ] + levelWithTitle)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// The time beside the title, or under it at the largest text sizes, where the two leave
    /// each other no room.
    private func arrangeTitle() {
        let large = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        titleLine.axis = large ? .vertical : .horizontal
        titleLine.spacing = large ? 2 : 8
        titleLine.alignment = large ? .leading : .firstBaseline
    }

    /// Half a capital letter above the baseline, whatever the text size is now.
    override func layoutSubviews() {
        let middle = -titleLabel.font.capHeight / 2
        for constraint in levelWithTitle where constraint.constant != middle { constraint.constant = middle }
        super.layoutSubviews()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory { arrangeTitle() }
    }

    /// Lays the row out in the message's direction, whatever the app's, and has VoiceOver
    /// read it in the message's language.
    private func direct(_ message: KiroraInboxMessage) {
        accessibilityLanguage = message.language
        contentView.direct(rightToLeft: message.rightToLeft)
        (message.rightToLeft ? optionsOnRight : optionsOnLeft).isActive = false
        (message.rightToLeft ? optionsOnLeft : optionsOnRight).isActive = true
        for label in [titleLabel, bodyLabel] { label.textAlignment = message.rightToLeft ? .right : .left }
    }

    /// Laid out at the width it's measured for first, so the buttons wrap as they'll show,
    /// not at a guess, and the row is as tall as what it holds.
    override func systemLayoutSizeFitting(
        _ targetSize: CGSize, withHorizontalFittingPriority horizontal: UILayoutPriority, verticalFittingPriority vertical: UILayoutPriority
    ) -> CGSize {
        bounds.size.width = targetSize.width
        layoutIfNeeded()
        return super.systemLayoutSizeFitting(targetSize, withHorizontalFittingPriority: horizontal, verticalFittingPriority: vertical)
    }

    /// `failedImages`: addresses that couldn't be loaded, left out with no gap.
    func show(
        _ message: KiroraInboxMessage, colors: Colors, optionsLabel: String, unreadLabel: String, actions: [InboxOption], failedImages: Set<String>,
        onButton: @escaping (KiroraInboxButtonType) -> Void, onOptions: @escaping () -> Void, onImageFailed: @escaping (String) -> Void
    ) {
        self.onImageFailed = onImageFailed
        self.onButton = onButton
        self.onOptions = onOptions
        // Unread rows are tinted with the accent.
        backgroundColor = message.read ? colors.background : colors.accent.withAlphaComponent(0.05)
        titleLabel.text = message.title
        // Unread bold, read medium (the board's 700 and 500).
        titleLabel.font = colors.font(16, message.read ? .medium : .bold, .headline)
        bodyLabel.font = colors.font(15, .regular, .subheadline)
        timeLabel.font = colors.font(13, .regular, .footnote)
        titleLabel.textColor = colors.text
        // 22 between lines at 15, as on the board, scaled with the text size.
        let lines = NSMutableParagraphStyle()
        let lineHeight = bodyLabel.font.pointSize * 22 / 15
        lines.minimumLineHeight = lineHeight
        lines.maximumLineHeight = lineHeight
        // An attributed label takes its alignment from its paragraph.
        lines.alignment = message.rightToLeft ? .right : .left
        bodyLabel.attributedText = message.body.map {
            NSAttributedString(string: $0, attributes: [.paragraphStyle: lines, .baselineOffset: (lineHeight - bodyLabel.font.lineHeight) / 4])
        }
        bodyLabel.isHidden = message.body == nil
        // With no body, a picture or button comes next: clear of the options button.
        messageColumn.setCustomSpacing(message.body == nil ? 12 : 4, after: titleLine)
        bodyLabel.textColor = colors.muted
        timeLabel.textColor = colors.muted
        timeLabel.text = inboxTime(message.sentAt, language: message.language)
        dot.backgroundColor = colors.unread
        dot.isHidden = message.read
        optionsButton.tintColor = colors.muted
        optionsButton.focusRing = colors.accent
        // Its own colours (format 6.21), or as it is on a soft fill.
        func color(_ value: String?) -> UIColor? {
            guard let value else { return nil }
            if value.hasPrefix("#") { return RGBA(hex: value).map { UIColor($0) } }
            return colors.style?.named(value)
        }
        tile.backgroundColor = color(message.iconBackgroundColor) ?? colors.text.withAlphaComponent(0.06)
        // In one colour, keeping its transparency, when the message says.
        let tint = color(message.iconColor)
        icon.tintColor = tint
        shownId = message.messageId
        let iconUrl = message.iconUrl.flatMap { failedImages.contains($0) ? nil : $0 }
        load(iconUrl, into: icon, .inside(Self.iconSize), mode: tint == nil ? .automatic : .alwaysTemplate)
        tile.isHidden = iconUrl == nil
        let pictureUrl = message.imageUrl.flatMap { failedImages.contains($0) ? nil : $0 }
        // A row is no wider than the screen, and its picture half as tall as it's wide.
        let width = UIScreen.main.bounds.width
        load(pictureUrl, into: picture, .covering(CGSize(width: width, height: width / 2)))
        pictureRatio.isActive = pictureUrl != nil
        for view in buttons.subviews { view.removeFromSuperview() }
        var custom: [UIAccessibilityCustomAction] = []
        for (index, button) in (message.buttons ?? []).enumerated() {
            let view = InAppButton(type: .custom)
            view.setTitle(button.title, for: .normal)
            view.titleLabel?.font = colors.font(15, .semibold, .subheadline)
            view.titleLabel?.adjustsFontForContentSizeCategory = true
            view.setTitleColor(index == 0 ? colors.buttonText : colors.accent, for: .normal)
            view.backgroundColor = index == 0 ? colors.accent : nil
            view.edge = index == 0 ? nil : colors.accent
            view.layer.borderWidth = index == 0 ? 0 : 1
            view.layer.cornerRadius = 10
            view.contentEdgeInsets = UIEdgeInsets(top: 10, left: 16, bottom: 10, right: 16)
            view.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            view.refreshColors()
            let which: KiroraInboxButtonType = index == 0 ? .primary : .secondary
            view.onTap = { [weak self] in self?.onButton(which) }
            view.focusRing = colors.accent
            buttons.addSubview(view)
            custom.append(UIAccessibilityCustomAction(name: button.title) { [weak self] _ in
                self?.onButton(which)
                return true
            })
        }
        buttons.isHidden = buttons.subviews.isEmpty
        buttons.invalidateIntrinsicContentSize()
        direct(message)
        optionsButton.accessibilityLabel = optionsLabel.replacingOccurrences(of: "{title}", with: message.title)
        // VoiceOver reads the row as one, with its buttons and options as actions.
        for action in actions {
            custom.append(UIAccessibilityCustomAction(name: action.title) { _ in
                action.run()
                return true
            })
        }
        isAccessibilityElement = true
        accessibilityCustomActions = custom
        let title = message.read ? message.title : unreadLabel.replacingOccurrences(of: "{title}", with: message.title)
        accessibilityLabel = [title, message.body, timeLabel.text].compactMap { $0 }.joined(separator: ", ")
        accessibilityTraits = message.actionUrl == nil ? .staticText : .button
    }

    private func load(_ address: String?, into view: UIImageView, _ fit: InAppImages.Fit, mode: UIImage.RenderingMode = .automatic) {
        view.image = nil
        view.isHidden = address == nil
        guard let address, let url = URL(string: address) else { return }
        // Shown at once when it's already loaded, so a redrawn row doesn't flash.
        if let cached = InAppImages.shared.cached(url, fit) {
            view.image = cached.withRenderingMode(mode)
            return
        }
        let shown = shownId
        Task { [weak self, weak view] in
            let image = await InAppImages.shared.load(url, fit)
            guard let self, self.shownId == shown else { return }
            view?.image = image?.withRenderingMode(mode)
            if image == nil { self.onImageFailed(address) }
        }
    }
}
#endif
