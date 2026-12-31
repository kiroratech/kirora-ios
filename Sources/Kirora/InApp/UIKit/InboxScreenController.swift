#if canImport(UIKit) && !os(watchOS)
import UIKit

/// The inbox panel's screen: its own bar over the list. Not a navigation bar, whose margins
/// and gaps are the system's and change between iOS versions. It turns only as the app's own
/// screen does.
final class InboxScreenController: UIViewController {
    private let panel: InboxPanelController

    init(_ panel: InboxPanelController) {
        self.panel = panel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Its parent first: the panel sets light or dark mode here as it loads.
        addChild(panel)
        let bar = panel.bar
        for view in [panel.view, bar] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            self.view.addSubview(view)
        }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: view.topAnchor),
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor), bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            panel.view.topAnchor.constraint(equalTo: bar.bottomAnchor), panel.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            panel.view.leadingAnchor.constraint(equalTo: view.leadingAnchor), panel.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        panel.didMove(toParent: self)
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        presentingViewController?.supportedInterfaceOrientations ?? super.supportedInterfaceOrientations
    }

    /// From the bar too, which isn't in the panel's view.
    override func accessibilityPerformEscape() -> Bool { panel.accessibilityPerformEscape() }
}

/// The panel's bar (the inbox board): a back button, the title right after it, and "Mark all
/// as read" at the end, or under them where the two don't fit side by side.
final class InboxBar: UIView {
    private let heading: UILabel
    private let readAll: UIButton
    private let content: UIStackView
    private let rule = UIView()

    init(back: UIButton, heading: UILabel, readAll: UIButton) {
        self.heading = heading
        self.readAll = readAll
        let title = UIStackView(arrangedSubviews: [back, heading])
        title.alignment = .center
        content = UIStackView(arrangedSubviews: [title, readAll])
        content.alignment = .center
        super.init(frame: .zero)
        // The title takes the room left, and wraps when it's wider than the bar.
        heading.setContentHuggingPriority(.init(1), for: .horizontal)
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for view in [content, rule] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            back.widthAnchor.constraint(equalToConstant: 44), back.heightAnchor.constraint(equalToConstant: 44),
            content.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            content.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 6),
            content.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -6),
            rule.leadingAnchor.constraint(equalTo: leadingAnchor), rule.trailingAnchor.constraint(equalTo: trailingAnchor),
            rule.bottomAnchor.constraint(equalTo: bottomAnchor), rule.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Shown while there's something to mark.
    func showReadAll(_ shows: Bool) {
        guard readAll.isHidden == shows else { return }
        readAll.isHidden = !shows
        setNeedsLayout()
    }

    func restyle(_ colors: InboxCell.Colors) {
        backgroundColor = colors.background
        rule.backgroundColor = colors.line
        setNeedsLayout()
    }

    /// Side by side while the title fits on one line beside the button, in any language and at
    /// any text size.
    override func layoutSubviews() {
        let room = safeAreaLayoutGuide.layoutFrame.width - 12
        let fits = 44 + ceil(heading.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)).width) + readAll.intrinsicContentSize.width <= room
        let axis: NSLayoutConstraint.Axis = readAll.isHidden || fits ? .horizontal : .vertical
        if content.axis != axis {
            content.axis = axis
            // One above the other, each has the whole width.
            content.alignment = axis == .horizontal ? .center : .fill
            readAll.contentHorizontalAlignment = axis == .horizontal ? .center : .leading
        }
        // Next to the back button in the bar's own direction, whatever language the title is in.
        heading.textAlignment = effectiveUserInterfaceLayoutDirection == .rightToLeft ? .right : .left
        super.layoutSubviews()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        setNeedsLayout()
    }
}
#endif
