#if canImport(UIKit) && !os(watchOS)
import UIKit

/// A long list to choose one row from, such as the phone field's countries: with a search
/// field, which a system sheet of 200 buttons doesn't have.
final class InAppListPicker: UITableViewController, UISearchResultsUpdating {
    struct Row {
        let title: String
        /// Also found by this, such as a country's code.
        var keywords = ""
    }

    /// More rows than this are easier to search than to read, as on the web.
    static let searchable = 10

    private let rows: [Row]
    private let chosen: Int?
    private let onChoose: (Int) -> Void
    /// The rows that match the search, as places in `rows`.
    private var found: [Int]

    /// Shows `rows` over `presenter`, in `view`'s light or dark mode, with `chosen` ticked
    /// and in view.
    static func present(_ rows: [Row], title: String?, chosen: Int?, for view: UIView, from presenter: UIViewController, onChoose: @escaping (Int) -> Void) {
        let picker = InAppListPicker(rows, chosen: chosen, onChoose: onChoose)
        picker.title = title
        let screen = UINavigationController(rootViewController: picker)
        InterfaceStyleFollower.keep(screen, like: view)
        presenter.present(screen, animated: true)
    }

    private init(_ rows: [Row], chosen: Int?, onChoose: @escaping (Int) -> Void) {
        self.rows = rows
        self.chosen = chosen
        self.onChoose = onChoose
        found = Array(rows.indices)
        super.init(style: .plain)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "row")
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(cancel))
        let search = UISearchController(searchResultsController: nil)
        search.searchResultsUpdater = self
        search.obscuresBackgroundDuringPresentation = false
        navigationItem.searchController = search
        navigationItem.hidesSearchBarWhenScrolling = false
        definesPresentationContext = true
        if let chosen { tableView.scrollToRow(at: IndexPath(row: chosen, section: 0), at: .middle, animated: false) }
    }

    @objc private func cancel() { dismiss(animated: true) }

    func updateSearchResults(for search: UISearchController) {
        let words = search.searchBar.text?.trimmingCharacters(in: .whitespaces) ?? ""
        found = rows.indices.filter { index in
            words.isEmpty || rows[index].title.localizedStandardContains(words) || rows[index].keywords.localizedStandardContains(words)
        }
        tableView.reloadData()
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { found.count }

    override func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: path)
        cell.textLabel?.text = rows[found[path.row]].title
        cell.textLabel?.numberOfLines = 0
        cell.textLabel?.font = .preferredFont(forTextStyle: .body)
        cell.textLabel?.adjustsFontForContentSizeCategory = true
        cell.accessoryType = found[path.row] == chosen ? .checkmark : .none
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        let row = found[path.row]
        // An active search is presented over this: both go before the choice is made.
        (presentingViewController ?? self).dismiss(animated: true)
        onChoose(row)
    }
}
#endif
