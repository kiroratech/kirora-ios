#if canImport(UIKit) && !os(watchOS)
import UIKit

/// The SDK's inbox panel (template 5.3): the user's messages, newest first, each shown
/// whole, opened with a tap. Full screen in a window of its own, so the app's screens are
/// left as they are. ``KiroraInboxView`` draws the same list in the app's own screen.
@MainActor
final class InboxPanelController: UITableViewController {
    private weak var client: Kirora?
    /// Closes the panel: set by the window it's in.
    var close: () -> Void = {}
    private var listener: KiroraListenerRegistration?
    private var statusListener: KiroraListenerRegistration?
    private(set) var status = InboxStatus.off
    /// What shows while there are no messages: loading, failed or empty.
    private var loading: InboxStateView?
    private var failed: InboxStateView?
    private var empty: InboxStateView?
    private var messages: [KiroraInboxMessage] = []
    /// Icons and pictures that couldn't be loaded, by address: left out until the list is
    /// opened again.
    private var failedImages: Set<String> = []
    /// Our own buttons in the bar, not system items, so they keep the inbox's colours.
    let readAllButton = InAppButton(type: .custom)
    private lazy var readAll = UIBarButtonItem(customView: readAllButton)

    /// In the app's own screen, in a ``KiroraInboxView``: no bar, nothing to close, and it
    /// changes nothing of the app's around it.
    private let embedded: Bool
    /// Told when the look, the status or whether there's something to mark read changes: for
    /// the view it's embedded in.
    var onChange: () -> Void = {}
    /// Something is unread, among older messages not loaded too.
    private(set) var hasUnread = false

    init(_ client: Kirora?, embedded: Bool = false) {
        self.client = client
        self.embedded = embedded
        super.init(style: .plain)
    }

    /// For the look tests: what a preview shows instead of a client's.
    private var previewing: (look: InboxLook?, messages: [KiroraInboxMessage], status: InboxStatus)?

    /// The panel with `messages`, in `status`, without a client: for the look tests.
    static func preview(_ messages: [KiroraInboxMessage], status: InboxStatus = .ready, look: InboxLook? = nil) -> InboxPanelController {
        let panel = InboxPanelController(nil)
        panel.previewing = (look, messages, status)
        return panel
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// The colours, the default theme's where the workspace gave none.
    private(set) var colors = InboxCell.Colors(nil)
    private var text: UIColor { colors.text }
    private var muted: UIColor { colors.muted }
    private var accent: UIColor { colors.accent }

    /// The panel's own bar.
    private func buildBar() {
        // A back chevron, the title at the start, and "Mark all as read" at the end.
        backButton.setImage(UIImage(systemName: "chevron.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold))?.imageFlippedForRightToLeftLayoutDirection(), for: .normal)
        backButton.onTap = { [weak self] in self?.close() }
        backButton.widthAnchor.constraint(equalToConstant: 44).isActive = true
        backButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
        let back = UIBarButtonItem(customView: backButton)
        heading.adjustsFontForContentSizeCategory = true
        heading.accessibilityTraits = .header
        let title = UIBarButtonItem(customView: heading)
        // Plain, as on the boards: no glass capsule behind them on iOS 26. Before they're in
        // the bar, which doesn't look again until something else in it changes.
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            for item in [back, title, readAll] { item.hidesSharedBackground = true }
        }
        #endif
        navigationItem.leftBarButtonItems = [back, title]
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        if !embedded { buildBar() }
        readAllButton.titleLabel?.adjustsFontForContentSizeCategory = true
        readAllButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        readAllButton.onTap = { [weak self] in self?.readAllTapped() }
        tableView.separatorInset = .zero
        tableView.register(InboxCell.self, forCellReuseIdentifier: "message")
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 96
        tryAgain.titleLabel?.adjustsFontForContentSizeCategory = true
        tryAgain.pressed = UIColor.black.withAlphaComponent(0.2)
        tryAgain.radius = 12
        tryAgain.contentEdgeInsets = UIEdgeInsets(top: 10, left: 20, bottom: 10, right: 20)
        tryAgain.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        tryAgain.onTap = { [weak self] in self?.retry() }
        // Pulled down: a list that isn't current connects again; a live one already is.
        if previewing == nil {
            let refresh = UIRefreshControl()
            refresh.addTarget(self, action: #selector(pulled), for: .valueChanged)
            refreshControl = refresh
        }
        restyle()
        if let previewing {
            status = previewing.status
            show(KiroraInboxState(unreadCount: 0, messages: previewing.messages))
        } else {
            listen(to: client)
        }
    }

    /// Shows `client`'s inbox, and hears its changes; with nil, there's no inbox to show.
    func listen(to client: Kirora?) {
        stopListening()
        failedImages = []
        self.client = client
        guard let listeners = client?.inAppListeners else {
            status = .off
            return show(KiroraInboxState(unreadCount: 0, messages: []), afresh: true)
        }
        // As it is now, all at once; then each change.
        status = listeners.status
        pageFailed = false
        show(listeners.inbox, afresh: true)
        listener = listeners.addInbox { [weak self] change in self?.show(change) }
        statusListener = listeners.watchInboxStatus { [weak self] status in self?.show(status) }
    }

    /// Stops hearing changes, and keeps what it shows: off screen, or closing.
    func stopListening() {
        listener?.remove()
        statusListener?.remove()
        listener = nil
        statusListener = nil
    }

    private func show(_ status: InboxStatus) {
        guard status != self.status else { return }
        self.status = status
        // Connected again: what didn't load is tried again.
        if status == .ready { pageFailed = false }
        showBackground()
        if messages.isEmpty { loadMore() }
        if status == .ready || status == .failed { endRefreshing() }
        onChange()
    }

    /// The look the panel is drawn with: the workspace's, with the app's theme over it.
    private var shownLook: InboxLook?
    /// The look to draw now: the preview's, or the client's.
    private var currentLook: InboxLook? { previewing?.look ?? client?.inAppListeners.look }

    /// The inbox's words for the device's language, as Kirora sent them: worked out with the
    /// look, as the list asks for them per row.
    private var labels: [InboxLabel: String] = [:]
    func words(_ label: InboxLabel) -> String { labels[label] ?? label.own }

    /// Colours, fonts and light or dark mode, from the look: when the panel opens, and again
    /// when the look changes while it's open.
    private func restyle() {
        let look = currentLook
        shownLook = look
        labels = Dictionary(uniqueKeysWithValues: InboxLabel.allCases.map { ($0, InboxLook.words($0, look)) })
        colors = InboxCell.Colors(look)
        let mode = look.interfaceStyle
        // The bar around an embedded list is the app's.
        if !embedded { navigationController?.overrideUserInterfaceStyle = mode }
        overrideUserInterfaceStyle = mode
        backButton.tintColor = text
        heading.text = words(.title)
        backButton.accessibilityLabel = words(.backToApp)
        readAllButton.setTitle(words(.markAllAsRead), for: .normal)
        tryAgain.setTitle(words(.tryAgain), for: .normal)
        refreshControl?.accessibilityLabel = words(.refresh)
        heading.font = colors.font(20, .bold, .title3)
        heading.textColor = text
        heading.sizeToFit()
        readAllButton.setTitleColor(colors.link, for: .normal)
        readAllButton.titleLabel?.font = colors.font(15, .semibold, .subheadline)
        let bar = UINavigationBarAppearance()
        bar.configureWithOpaqueBackground()
        bar.backgroundColor = colors.background
        bar.shadowColor = colors.line
        navigationItem.standardAppearance = bar
        navigationItem.scrollEdgeAppearance = bar
        view.backgroundColor = colors.background
        tableView.backgroundColor = colors.background
        tableView.separatorColor = colors.line
        refreshControl?.tintColor = muted
        buildStates(look)
        // Drawn again with the new look.
        tableView.backgroundView = nil
        tableView.tableHeaderView = nil
        showBackground()
        tableView.reloadData()
    }

    private let backButton = InAppButton(type: .custom)
    private let heading = UILabel()

    /// The empty inbox, the loading one, and the one that couldn't load, in the new look.
    private func buildStates(_ look: InboxLook?) {
        empty = .note(icon: look?.icon == "envelope" ? "envelope" : "bell", heading: words(.emptyTitle), line: words(.emptyText), colors: colors)
        loading = .loading(words(.loading), colors: colors)
        tryAgain.titleLabel?.font = colors.font(16, .semibold, .body)
        tryAgain.setTitleColor(colors.buttonText, for: .normal)
        tryAgain.backgroundColor = accent
        tryAgain.focusRing = accent
        failed = .note(icon: "exclamationmark.circle", heading: words(.loadFailedTitle), line: words(.loadFailedText), button: tryAgain, colors: colors)
    }

    /// With no messages: the empty state once the list has arrived, and until then that
    /// it's loading or failed to load.
    private func showBackground() {
        showOfflineNote(status == .offline)
        guard messages.isEmpty else {
            tableView.backgroundView = nil
            return
        }
        let shown: InboxStateView?
        switch status {
        // Every message loaded so far was deleted or expired: older ones are on their way,
        // or couldn't be loaded.
        case .ready where hasMore, .offline where hasMore: shown = pageFailed ? failed : loading
        case .ready, .offline: shown = empty
        case .loading: shown = loading
        // Off: the panel closes at sign-out, so in-app messages were turned off.
        case .failed, .off: shown = failed
        }
        guard tableView.backgroundView !== shown else { return }
        tableView.backgroundView = shown
        view.setNeedsLayout()
        UIAccessibility.post(notification: .layoutChanged, argument: shown)
    }

    private let tryAgain = InAppButton(type: .custom)

    /// "Try again": the inbox, or, once it has arrived, the older messages that didn't load.
    private func retry() {
        guard status == .ready || status == .offline else {
            client?.retryInbox()
            return
        }
        pageFailed = false
        showBackground()
        loadMore()
    }

    /// Above the list while the stream is down: the messages are the ones saved.
    private func showOfflineNote(_ show: Bool) {
        guard show != (tableView.tableHeaderView != nil) else { return }
        guard show else {
            tableView.tableHeaderView = nil
            return
        }
        let note = colors.label(words(.offline), colors.font(14, .regular, .subheadline), text)
        let holder = UIView()
        holder.backgroundColor = text.withAlphaComponent(0.08)
        note.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(note)
        NSLayoutConstraint.activate([
            note.topAnchor.constraint(equalTo: holder.topAnchor, constant: 10),
            note.bottomAnchor.constraint(equalTo: holder.bottomAnchor, constant: -10),
            note.leadingAnchor.constraint(equalTo: holder.layoutMarginsGuide.leadingAnchor),
            note.trailingAnchor.constraint(equalTo: holder.layoutMarginsGuide.trailingAnchor),
        ])
        holder.layoutMargins = UIEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        holder.preservesSuperviewLayoutMargins = false
        holder.frame.size = holder.fitted(width: tableView.bounds.width)
        headerFittedFor = nil
        tableView.tableHeaderView = holder
        UIAccessibility.post(notification: .announcement, argument: words(.offline))
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        (tableView.backgroundView as? InboxStateView)?.inset = tableView.adjustedContentInset.top
        // Fitted again only when the width or the text size changes: a table lays out on
        // every frame it scrolls.
        let fitting = (tableView.bounds.width, traitCollection.preferredContentSizeCategory)
        if let header = tableView.tableHeaderView, headerFittedFor.map({ $0 != fitting }) ?? true {
            headerFittedFor = fitting
            let size = header.fitted(width: fitting.0)
            if header.frame.size != size {
                header.frame.size = size
                tableView.tableHeaderView = header
            }
        }
    }

    /// The width and text size the header was last fitted at; nil for a new header.
    private var headerFittedFor: (CGFloat, UIContentSizeCategory)?

    /// `afresh`: every row is drawn again, so the times are up to date.
    private func show(_ change: KiroraInboxState, afresh: Bool = false) {
        let before = messages
        messages = change.messages
        hasMore = change.hasMore
        if before.isEmpty, !messages.isEmpty { pageFailed = false }
        if currentLook != shownLook {
            // The workspace's look arriving, or the app's theme changing, while open.
            restyle()
        } else if afresh || tableView.window == nil || before.map(\.id) != messages.map(\.id) {
            tableView.reloadData()
        } else {
            // Only the rows that changed, so VoiceOver and an open swipe stay on the rest.
            let changed = messages.indices.filter { messages[$0] != before[$0] }
            if !changed.isEmpty { tableView.reloadRows(at: changed.map { IndexPath(row: $0, section: 0) }, with: .none) }
        }
        showBackground()
        tableView.separatorStyle = messages.isEmpty ? .none : .singleLine
        // "Mark all as read" shows only while there's something to mark.
        hasUnread = change.unreadCount > 0 || messages.contains { !$0.read }
        if !embedded { navigationItem.rightBarButtonItem = hasUnread ? readAll : nil }
        if messages.isEmpty { loadMore() }
        onChange()
    }

    @objc private func pulled() {
        guard status == .offline || status == .failed else {
            // Current already: shown briefly, so the pull isn't lost.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.endRefreshing() }
            return
        }
        client?.refreshInbox()
        // Still offline after a while: the saved list stays, and the spinner goes.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.endRefreshing() }
    }

    private func endRefreshing() {
        guard refreshControl?.isRefreshing == true else { return }
        refreshControl?.endRefreshing()
    }

    /// Read, unread or deleted on every device; a change that fails is undone in the list
    /// already, and the notice says so.
    private func change(_ body: @escaping @Sendable () async throws -> Void) {
        Task { [weak self] in
            do { try await body() } catch { self?.showChangeFailed() }
        }
    }

    private weak var notice: UIView?

    /// A short notice at the top of the list for 5 seconds, read out by VoiceOver, as on
    /// the web. The change itself is already put back.
    private func showChangeFailed() {
        let words = words(.changeFailed)
        UIAccessibility.post(notification: .announcement, argument: words)
        notice?.removeFromSuperview()
        guard let holder = (embedded ? view.superview : navigationController?.view) ?? view else { return }
        let label = colors.label(words, colors.font(15, .regular, .subheadline), colors.background, .center)
        let box = UIView()
        box.backgroundColor = colors.text
        box.layer.cornerRadius = 12
        box.isAccessibilityElement = false
        for view in [box, label] { view.translatesAutoresizingMaskIntoConstraints = false }
        box.addSubview(label)
        holder.addSubview(box)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: 12), label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -12),
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 16), label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -16),
            box.leadingAnchor.constraint(equalTo: holder.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            box.trailingAnchor.constraint(equalTo: holder.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            // Below the panel's bar, or the top of the list in the app's screen.
            box.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
        ])
        notice = box
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak box] in
            UIView.animate(withDuration: 0.25, animations: { box?.alpha = 0 }) { _ in box?.removeFromSuperview() }
        }
    }

    private func readAllTapped() {
        guard let client else { return }
        change { try await client.inboxCall(fromPanel: true) { try await $0.markAllRead() } }
    }

    /// VoiceOver's escape gesture (two fingers in a Z) closes the inbox, as the back button does.
    override func accessibilityPerformEscape() -> Bool {
        if embedded { return false }
        close()
        return true
    }

    // MARK: - The list

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { messages.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "message", for: indexPath) as! InboxCell
        let message = messages[indexPath.row]
        cell.show(
            message, colors: colors, optionsLabel: words(.messageOptions), unreadLabel: words(.unreadMessage),
            actions: options(message), failedImages: failedImages
        ) { [weak self] button in
            self?.open(message, button: button)
        } onOptions: { [weak self, weak cell] in
            self?.showOptions(message, from: cell)
        } onImageFailed: { [weak self] address in
            self?.imageFailed(address, in: message)
        }
        return cell
    }

    /// The row closes the gap its icon or picture left.
    private func imageFailed(_ address: String, in message: KiroraInboxMessage) {
        guard failedImages.insert(address).inserted, let row = messages.firstIndex(where: { $0.id == message.id }) else { return }
        tableView.reloadRows(at: [IndexPath(row: row, section: 0)], with: .none)
    }

    /// Older messages exist than those shown, and whether they're being loaded.
    private var hasMore = false
    private var loadingPage = false

    /// The last page couldn't be loaded, and it isn't tried again yet.
    private var pageFailed = false

    override func scrollViewDidScroll(_ scrollView: UIScrollView) { loadMoreIfNearEnd() }

    /// Near the bottom, the next older messages load.
    private func loadMoreIfNearEnd() {
        let left = tableView.contentSize.height - tableView.contentOffset.y - tableView.bounds.height
        if left < 300 { loadMore() }
    }

    /// Loads the next older messages, with a spinner under the list.
    private func loadMore() {
        guard hasMore, !loadingPage, !pageFailed, status == .ready || status == .offline, let client else { return }
        loadingPage = true
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.color = muted
        spinner.frame.size.height = 56
        spinner.accessibilityLabel = words(.loading)
        spinner.startAnimating()
        tableView.tableFooterView = spinner
        Task { [weak self] in
            // Whether the inbox got further; nil when it failed.
            let gotFurther = try? await client.inboxCall(fromPanel: true) { try await $0.fetchNextInboxPage() }
            // The whole list is arriving again, say: the page waits for it, not asked for over
            // and over meanwhile.
            if gotFurther == false { await sleep(seconds: 1) }
            guard let self else { return }
            self.loadingPage = false
            self.tableView.tableFooterView = nil
            // A page may add little or nothing, so the end can still be near.
            guard gotFurther == nil else {
                if self.listener != nil { self.loadMoreIfNearEnd() }
                return
            }
            // The list stays as it is: scrolling at the end after a moment tries again. With
            // no messages there's nothing to scroll: "Try again" stays until it's tapped, or
            // the inbox connects again.
            self.pageFailed = true
            self.showBackground()
            await sleep(seconds: 2)
            if !self.messages.isEmpty { self.pageFailed = false }
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        open(messages[indexPath.row], button: nil)
    }

    /// Opens a message or one of its buttons. The panel closes if its link opened in the app,
    /// whose screen it would hide, and stays for one in the browser or another app.
    private func open(_ message: KiroraInboxMessage, button: KiroraInboxButtonType?) {
        guard let client else { return }
        Task { [weak self] in
            let openedInApp = await client.openInboxLink(message.messageId, button: button)
            if openedInApp, let self, !self.embedded { self.close() }
        }
    }

    /// What the options sheet offers for `message`: read or unread, and delete when it can be.
    private func options(_ message: KiroraInboxMessage) -> [InboxOption] {
        var options: [InboxOption] = [
            (words(message.read ? .markAsUnread : .markAsRead), false, { [weak self] in
                guard let client = self?.client else { return }
                self?.change { try await client.inboxCall(fromPanel: true) { try await $0.markRead(message.messageId, read: !message.read) } }
            }),
        ]
        if message.deletable {
            options.append((words(.delete), true, { [weak self] in
                guard let client = self?.client else { return }
                self?.change { try await client.inboxCall(fromPanel: true) { try await $0.deleteInboxMessage(message.messageId) } }
            }))
        }
        return options
    }

    private func showOptions(_ message: KiroraInboxMessage, from cell: InboxCell?) {
        let sheet = UIAlertController(title: message.title, message: nil, preferredStyle: .actionSheet)
        for option in options(message) {
            sheet.addAction(UIAlertAction(title: option.title, style: option.destructive ? .destructive : .default) { _ in option.run() })
        }
        sheet.addAction(UIAlertAction(title: words(.cancel), style: .cancel))
        sheet.popoverPresentationController?.sourceView = cell?.optionsButton ?? view
        sheet.popoverPresentationController?.sourceRect = cell?.optionsButton.bounds ?? .zero
        present(sheet, animated: true)
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        let actions = options(messages[indexPath.row]).reversed().map { option in
            let action = UIContextualAction(style: option.destructive ? .destructive : .normal, title: option.title) { _, _, done in
                option.run()
                done(true)
            }
            if !option.destructive { action.backgroundColor = accent }
            return action
        }
        return UISwipeActionsConfiguration(actions: Array(actions))
    }
}
#endif
