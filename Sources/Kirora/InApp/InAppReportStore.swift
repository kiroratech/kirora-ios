import Foundation

/// The reports waiting to be sent, and their file. One for each file in the process, shared
/// by every client of the workspace: it keeps the whole list in memory and writes it whole,
/// so a client that was destroyed never writes back what a newer one has sent or forgotten.
final class InAppReportStore: @unchecked Sendable {
    struct Waiting: Codable, Equatable, Sendable {
        let owner: String
        let report: InAppReport
        var own: Bool?

        var isTracking: Bool { report.type.isTracking(ownEntry: own == true) }
    }

    /// Most reports kept waiting: beyond this the oldest tracking reports go, but never
    /// what the contact entered.
    static let maxWaiting = 500

    private struct State {
        var loaded = false
        var waiting: [Waiting] = []
        /// Reports were forgotten while the file couldn't be read: nothing in it is kept,
        /// even if it couldn't be deleted.
        var dropsFile = false
        /// How many times tracking consent was withdrawn. A tracking report asked for before
        /// the latest is never kept, and none in the file is, which only holds older ones.
        var withdrawals = 0
        /// Told once a file that couldn't be read can be: the latest client's.
        var recovered: @Sendable () -> Void = {}
    }

    private let file: PersistentFile
    private let state = Locked(State())
    /// Changes to the list, one after another in the order asked for, off the caller's
    /// thread: the first reads the file, and a report may be made on the app's thread.
    private let changes = DispatchQueue(label: "io.kirora.sdk.in-app-reports", qos: .utility)

    private static let shared = SharedPerFile<InAppReportStore>()

    static func shared(file: PersistentFile) -> InAppReportStore {
        shared.instance(for: file.url) { InAppReportStore(file: file) }
    }

    private init(file: PersistentFile) {
        self.file = file
        file.onRecovered { [weak self] data in self?.recover(data) }
    }

    /// Calls `body` when a file that couldn't be read (before the first unlock) can be.
    func onRecovered(_ body: @escaping @Sendable () -> Void) {
        state.withLock { $0.recovered = body }
    }

    /// How many times tracking consent was withdrawn: read before checking it's given, for
    /// ``add(_:withdrawals:added:)``.
    var withdrawals: Int { state.current.withdrawals }

    /// Adds `waiting`, then calls `added`. Returns at once. A tracking report isn't added if
    /// consent was withdrawn since `withdrawals` was read.
    func add(_ waiting: Waiting, withdrawals: Int, added: @escaping @Sendable () -> Void) {
        changes.async {
            self.change { state in
                if state.withdrawals == withdrawals || !waiting.isTracking { state.waiting.append(waiting) }
            }
            added()
        }
    }

    /// Forgets the tracking reports made so far, in memory before this returns, so a consent
    /// given again never sends one; then in the file, off the caller's thread. As
    /// ``forget(where:)``, a file that can't be read is deleted whole.
    func forgetTracking() {
        state.withLock { state in
            state.withdrawals += 1
            state.waiting.removeAll(where: \.isTracking)
        }
        changes.async { [self] in
            loadIfNeeded()
            save()
            deleteIfUnreadable()
        }
    }

    /// Drops the reports too old to send: Kirora remembers which reports it has recorded for
    /// 30 days, so one sent again after that could count twice. It also ends how long a past
    /// user's answers stay on the device. As on the web.
    func removeOld(_ now: Date = Date()) {
        // As text: every time is written alike, and the app's thread may wait for the list.
        let oldest = isoTimestamp(now.addingTimeInterval(-30 * 86_400))
        remove { $0.report.occurredAt < oldest }
    }

    /// The first `count` reports `wanted` picks.
    func first(_ count: Int, where wanted: (Waiting) -> Bool) -> [InAppReport] {
        changes.sync { loadIfNeeded() }
        return state.withLock { state in Array(state.waiting.lazy.filter(wanted).prefix(count).map(\.report)) }
    }

    /// Removes the reports `gone` picks. Waits for the changes before it: never on the
    /// app's thread.
    func remove(where gone: (Waiting) -> Bool) {
        changes.sync { change { $0.waiting.removeAll(where: gone) } }
    }

    /// Forgets the reports `gone` picks. A file that can't be read (before the first unlock)
    /// may hold some, so it's deleted whole: nothing forgotten stays on the device, though
    /// another user's unsent reports go too.
    func forget(where gone: (Waiting) -> Bool) {
        changes.sync {
            change { $0.waiting.removeAll(where: gone) }
            deleteIfUnreadable()
        }
    }

    /// On `changes`.
    private func deleteIfUnreadable() {
        let unreadable = state.withLock { state -> Bool in
            if file.unreadable { state.dropsFile = true }
            return state.dropsFile
        }
        if unreadable { file.deleteIfUnreadable() }
    }

    /// Waits for the changes asked for so far.
    func changesDone() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in changes.async { done.resume() } }
    }

    func writesDone() async { await file.writesDone() }

    /// Waits for what's been changed to be saved, for tests.
    func waitForWrites() {
        changes.sync {}
        file.waitForWrites()
    }

    var count: Int {
        changes.sync { loadIfNeeded() }
        return state.withLock { $0.waiting.count }
    }

    /// Changes the list and saves it. On `changes`.
    private func change(_ update: (inout State) -> Void) {
        loadIfNeeded()
        let changed = state.withLock { state -> Bool in
            let before = state.waiting
            update(&state)
            Self.makeRoom(&state.waiting)
            return state.waiting != before
        }
        if changed { save() }
    }

    /// Drops the oldest tracking reports beyond ``maxWaiting``.
    private static func makeRoom(_ waiting: inout [Waiting]) {
        var excess = waiting.count - maxWaiting
        guard excess > 0 else { return }
        waiting.removeAll { report in
            guard excess > 0, report.isTracking else { return false }
            excess -= 1
            return true
        }
    }

    /// Writes the list soon, as it stands when the write runs: never one from before
    /// something was forgotten.
    private func save() {
        file.write { [self] in
            let waiting = state.withLock { $0.waiting }
            return waiting.isEmpty ? nil : try JSONEncoder().encode(waiting)
        }
    }

    /// The reports in `data`, leaving out any that can't be read.
    private func decode(_ data: Data?) -> [Waiting] {
        guard let data else { return [] }
        guard let entries = try? JSONDecoder().decode([Lenient<Waiting>].self, from: data) else {
            file.noteUnreadable()
            return []
        }
        return entries.compactMap(\.value)
    }

    /// On the file's queue, once a file that couldn't be read can be: its reports come
    /// first, then those made since.
    private func recover(_ data: Data?) {
        let stored = decode(data)
        let recovered = state.withLock { state -> @Sendable () -> Void in
            let kept = state.dropsFile ? [] : Self.kept(stored, state)
            state.dropsFile = false
            state.waiting = kept + state.waiting
            Self.makeRoom(&state.waiting)
            // Under the same lock as any change, so none falls between the two.
            file.markReadable()
            return state.recovered
        }
        save()
        recovered()
    }

    /// On `changes`.
    private func loadIfNeeded() {
        file.retryIfUnreadable()
        guard !state.withLock({ $0.loaded }) else { return }
        let stored = file.readNow(decode)
        state.withLock { state in
            state.loaded = true
            // Anything added before the file was read comes after what it held.
            state.waiting = Self.kept(stored, state) + state.waiting
        }
    }

    /// What the file held, without its tracking reports if consent was withdrawn since.
    private static func kept(_ stored: [Waiting], _ state: State) -> [Waiting] {
        state.withdrawals == 0 ? stored : stored.filter { !$0.isTracking }
    }
}
