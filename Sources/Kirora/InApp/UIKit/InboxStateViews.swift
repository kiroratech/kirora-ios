#if canImport(UIKit) && !os(watchOS)
import UIKit

/// What the inbox shows with no messages: that it's loading, empty, or couldn't load. Behind
/// the table, which reaches under the bar and gives it no safe area: `inset` keeps it below.
final class InboxStateView: UIView {
    /// How far below the table's top the bar ends.
    var inset: CGFloat = 0 {
        didSet { if inset != oldValue { top.constant = inset + gap } }
    }
    private let gap: CGFloat
    private var top: NSLayoutConstraint!

    private init(_ content: UIView, gap: CGFloat, sides: CGFloat) {
        self.gap = gap
        super.init(frame: .zero)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        top = content.topAnchor.constraint(equalTo: topAnchor, constant: gap)
        NSLayoutConstraint.activate([
            top,
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: sides),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -sides),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Loading: five rows in the shape of messages, faintly filled (the board).
    static func loading(_ label: String, colors: InboxCell.Colors) -> InboxStateView {
        let rows = UIStackView()
        rows.axis = .vertical
        rows.translatesAutoresizingMaskIntoConstraints = false
        let fill = colors.text.withAlphaComponent(0.07)
        for index in 0..<5 {
            let row = UIView()
            let square = UIView()
            square.backgroundColor = fill
            square.layer.cornerRadius = 10
            square.layer.cornerCurve = .continuous
            var bars: [UIView] = []
            for height in [14.0, 12.0, 12.0] {
                let bar = UIView()
                bar.backgroundColor = fill
                bar.layer.cornerRadius = height / 2
                bar.heightAnchor.constraint(equalToConstant: height).isActive = true
                bars.append(bar)
            }
            for view in [square] + bars {
                view.translatesAutoresizingMaskIntoConstraints = false
                row.addSubview(view)
            }
            // The bars share the room after the square.
            let lane = UILayoutGuide()
            row.addLayoutGuide(lane)
            NSLayoutConstraint.activate([
                lane.leadingAnchor.constraint(equalTo: square.trailingAnchor, constant: 12),
                lane.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -20),
                square.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 20),
                square.topAnchor.constraint(equalTo: row.topAnchor, constant: 18),
                square.widthAnchor.constraint(equalToConstant: 40), square.heightAnchor.constraint(equalToConstant: 40),
                bars[0].topAnchor.constraint(equalTo: row.topAnchor, constant: 18),
                bars[1].topAnchor.constraint(equalTo: bars[0].bottomAnchor, constant: 10),
                bars[2].topAnchor.constraint(equalTo: bars[1].bottomAnchor, constant: 10),
                bars[2].bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -18),
            ] + zip(bars, [0.6, 1, [0.73, 0.47, 0.83, 0.57, 0.67][index]]).flatMap { bar, share in [
                bar.leadingAnchor.constraint(equalTo: lane.leadingAnchor),
                bar.widthAnchor.constraint(equalTo: lane.widthAnchor, multiplier: CGFloat(share)),
            ] })
            let rule = UIView()
            rule.backgroundColor = colors.line
            rule.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(rule)
            NSLayoutConstraint.activate([
                rule.leadingAnchor.constraint(equalTo: row.leadingAnchor), rule.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                rule.bottomAnchor.constraint(equalTo: row.bottomAnchor), rule.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
            ])
            rows.addArrangedSubview(row)
        }
        let view = InboxStateView(rows, gap: 0, sides: 0)
        view.isAccessibilityElement = true
        view.accessibilityLabel = label
        return view
    }

    /// An icon, a heading, a line and a button, centred in a column near the top (the
    /// board), so the table stretching its background doesn't spread them out.
    static func note(icon: String, heading: String, line: String, button: UIView? = nil, colors: InboxCell.Colors) -> InboxStateView {
        let column = UIStackView()
        column.axis = .vertical
        column.alignment = .center
        column.spacing = 10
        column.translatesAutoresizingMaskIntoConstraints = false
        let image = UIImageView(image: UIImage(systemName: icon, withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .regular)))
        image.tintColor = colors.muted
        image.isAccessibilityElement = false
        column.addArrangedSubview(image)
        column.setCustomSpacing(16, after: image)
        let title = colors.label(heading, colors.font(18, .semibold, .headline), colors.text, .center)
        title.accessibilityTraits = .header
        column.addArrangedSubview(title)
        let words = colors.label(line, colors.font(15, .regular, .subheadline), colors.muted, .center)
        column.addArrangedSubview(words)
        if let button {
            column.setCustomSpacing(22, after: words)
            column.addArrangedSubview(button)
        }
        return InboxStateView(column, gap: 150, sides: 40)
    }
}
#endif
