import Foundation

/// How many older inbox entries a page fetches, as the web does.
let inboxPageSize = 50

/// One contact's inbox (format 5.6, template 5.3), kept in step with Kirora over the
/// stream. It holds what Kirora last said, and the changes made here that Kirora hasn't
/// answered yet; what the contact sees is the first with the second made on top. So a
/// refused change is only dropped, and there's nothing to undo.
///
/// Times are Kirora's: `now` is nil until its clock is known, and nothing expires before
/// then, since a device clock running ahead would remove entries still valid.
struct InboxState: Sendable, Equatable {
    /// What's saved with the held deliveries: what Kirora said, since a change it never
    /// answered may never have reached it.
    struct Snapshot: Sendable, Equatable, Codable {
        var entries: [InboxEntry]
        var unreadCount: Int
        /// The workspace's inbox settings and default theme, as `connected` gave them.
        var look: JSONValue?
        /// For the older entries not held.
        var nextCursor: String?
    }

    /// A change the contact or the app makes.
    enum Edit: Sendable, Equatable {
        case read(String, Bool)
        case delete(String)
        case readAll
    }

    private struct Contents: Equatable {
        var entries: [String: InboxEntry] = [:]
        /// The whole inbox's, the older entries not held too.
        var unreadCount = 0
    }

    /// An edit Kirora hasn't answered yet.
    private struct Change: Equatable {
        let number: Int
        let edit: Edit
        /// Something newer said otherwise: it changes nothing any more.
        var overruled = false
        /// Kirora gave a count since that stands once this is answered: a full Connect's,
        /// until its entries say if this is in it, or for `readAll`, one that came with a read.
        var counted = false
        /// For `readAll`: the entries that came, or were made unread, after it.
        var spared = Set<String>()

        /// Whether the count shown leaves this change out. Never for `readAll`: until it's
        /// answered, only the spared are unread.
        var leftOutOfShownCount: Bool { counted && edit != .readAll }

        func make(on contents: inout Contents, keepingCount: Bool) {
            guard !overruled else { return }
            var unread = contents.unreadCount
            switch edit {
            case .read(let messageId, let read):
                guard let entry = contents.entries[messageId], entry.read != read else { return }
                contents.entries[messageId]?.read = read
                unread += read ? -1 : 1
            case .delete(let messageId):
                guard let entry = contents.entries.removeValue(forKey: messageId) else { return }
                if !entry.read { unread -= 1 }
            case .readAll:
                // The older ones not held are read too, so only the spared can be unread.
                unread = 0
                for (messageId, entry) in contents.entries where !entry.read {
                    if spared.contains(messageId) { unread += 1 } else { contents.entries[messageId]?.read = true }
                }
            }
            if !keepingCount { contents.unreadCount = max(0, unread) }
        }
    }

    /// What Kirora said, or accepted, while entries were on their way from it: they may
    /// have been read from its database before.
    private enum InboxUpdate: Equatable {
        case read(String, Bool)
        case deleted(String)
        case readAll(sparing: Set<String>)
    }

    private var server = Contents()
    private var changes: [Change] = []
    private var shown = Contents()
    /// Changes made before a full Connect that Kirora accepted while its entries arrive:
    /// settled once they have, as only they say if the count holds them.
    private var acceptedEarly: [Int] = []

    /// As the contact sees them.
    var entries: [String: InboxEntry] { shown.entries }
    var unreadCount: Int { shown.unreadCount }

    /// Numbers what happens, here or at Kirora, in order: an answer's count holds only if
    /// nothing has happened since it was asked for.
    private var latest = 0
    /// The inbox settings and default theme (`connected`'s `inbox`), cached until either
    /// changes.
    private(set) var look: JSONValue?
    /// After a full Connect, the entries arriving before `ready`, which replace the rest,
    /// and the news since.
    private var incoming: [String: InboxEntry]?
    private var updatesSinceConnect: [InboxUpdate] = []
    /// A full Connect's entries are arriving: they're shown together, at `ready`.
    var receivingAll: Bool { incoming != nil }
    /// `GET /inbox`'s cursor for the older entries not held; nil when there are none.
    /// Connect sends the newest 100 only.
    private(set) var nextCursor: String?
    /// A page is being fetched, and the news since it was asked for.
    private var fetching = false
    private var updatesSinceFetch: [InboxUpdate] = []

    init() {}

    init(_ snapshot: Snapshot) {
        server.entries = Dictionary(snapshot.entries.map { ($0.messageId, $0) }, uniquingKeysWith: { $1 })
        server.unreadCount = snapshot.unreadCount
        look = snapshot.look
        nextCursor = snapshot.nextCursor
        shown = server
    }

    var snapshot: Snapshot {
        Snapshot(entries: Array(server.entries.values), unreadCount: server.unreadCount, look: look, nextCursor: nextCursor)
    }

    /// Older entries exist than those held: `fetchNextInboxPage()` loads them.
    var hasMore: Bool { nextCursor != nil }

    /// The entries not yet expired, newest first.
    func list(now: Date?) -> [InboxEntry] {
        entries.values
            .filter { entry in now.map { entry.expiresAt > $0 } ?? true }
            .sorted { $0.sentAt != $1.sentAt ? $0.sentAt > $1.sentAt : $0.messageId < $1.messageId }
    }

    /// When the next entry expires, by Kirora's clock.
    var nextExpiry: Date? { entries.values.map(\.expiresAt).min() }

    /// Works out what the contact sees, after either part of it changed.
    private mutating func show() {
        shown = server
        for change in changes { change.make(on: &shown, keepingCount: change.leftOutOfShownCount) }
    }

    // MARK: - Changes made here

    /// Makes `edit` here, before Kirora hears. Answers its number, for its answer.
    mutating func make(_ edit: Edit) -> Int {
        latest += 1
        changes.append(Change(number: latest, edit: edit))
        show()
        return latest
    }

    /// Kirora made the change `number`, and has `unreadCount` unread now. That count holds
    /// only if nothing has happened since and no other change is unanswered: otherwise it
    /// may or may not hold them, while the count kept here already does.
    mutating func accepted(_ number: Int, unreadCount count: Int?) {
        guard let index = changes.firstIndex(where: { $0.number == number }) else { return }
        if incoming != nil, changes[index].counted {
            acceptedEarly.append(number)
            return
        }
        let change = changes.remove(at: index)
        if !change.overruled {
            // An older one still unanswered was made before it.
            for earlier in changes.indices.prefix(index) where change.edit.overrules(changes[earlier].edit) {
                changes[earlier].overruled = true
            }
            // Marked unread since: an older `readAll` answered later leaves it so.
            if case .read(let messageId, _) = change.edit {
                for earlier in changes.indices.prefix(index) { changes[earlier].spared.insert(messageId) }
            }
            change.make(on: &server, keepingCount: change.counted)
            switch change.edit {
            case .read(let messageId, let read): note(.read(messageId, read))
            case .delete(let messageId): note(.deleted(messageId))
            case .readAll: note(.readAll(sparing: change.spared))
            }
        }
        if number == latest, changes.isEmpty, let count, count >= 0 { server.unreadCount = count }
        show()
    }

    /// Kirora refused the change `number`, or never heard of it.
    mutating func refused(_ number: Int) {
        changes.removeAll { $0.number == number }
        show()
    }

    // MARK: - Told by Kirora

    /// `connected`: the settings, and unless nothing changed, the unread count. The entries
    /// that follow, up to `ready`, are all there are.
    mutating func connected(_ data: JSONValue, now: Date?) {
        if let look = data["inbox"], look != .null { self.look = look }
        if data["unchanged"] != .bool(true) {
            incoming = [:]
            updatesSinceConnect = []
            // The newest entries only: older ones are fetched again when they're wanted.
            nextCursor = data["inboxNextCursor"]?.stringValue
            if let count = data["unreadCount"]?.intValue {
                setUnreadCount(count, now: now)
                for index in changes.indices { changes[index].counted = true }
            }
        }
        refresh(now: now)
    }

    /// `ready`: the entries sent at Connect replace those held, so one gone meanwhile isn't
    /// among them. What changed as they arrived still holds.
    mutating func ready(now: Date?) {
        guard let arrived = incoming else { return }
        latest += 1
        // One that wasn't held when everything was marked read may be newer than that.
        spare(arrived.keys.filter { server.entries[$0] == nil })
        server.entries = arrived.compactMapValues { Self.entry($0, after: updatesSinceConnect) }
        for index in changes.indices { changes[index].counted = false }
        endConnect()
        refresh(now: now)
    }

    /// The stream ended before `ready`: the entries that came are dropped, since the next
    /// Connect sends them all again. What's held stays, and expires as usual.
    mutating func cutOff(now: Date?) {
        guard incoming != nil else { return }
        endConnect()
        refresh(now: now)
    }

    private mutating func endConnect() {
        incoming = nil
        updatesSinceConnect = []
        let early = acceptedEarly
        acceptedEarly = []
        for number in early { accepted(number, unreadCount: nil) }
    }

    /// An `inbox` event: an entry at Connect, or a new one later. Answers why it was left out,
    /// or nil.
    @discardableResult
    mutating func receive(_ data: JSONValue, now: Date?) -> InboxEntry.LeftOut? {
        let entry: InboxEntry
        switch Self.read(data) {
        case .success(let read): entry = read
        case .failure(let leftOut): return leftOut
        }
        // One that comes after `ready` has the whole inbox's count beside it.
        let count = data["unreadCount"]?.intValue
        if incoming != nil {
            incoming?[entry.messageId] = entry
            setUnreadCount(count, now: now)
            return nil
        }
        let known = server.entries[entry.messageId]
        if let known, known.revision >= entry.revision {
            setUnreadCount(count, now: now)
            show()
            return nil
        }
        latest += 1
        if known == nil {
            // Counted here only when Kirora sends no count with it.
            if !entry.read { server.unreadCount += 1 }
            spare([entry.messageId])
        }
        server.entries[entry.messageId] = entry
        setUnreadCount(count, now: now)
        refresh(now: now)
        return nil
    }

    /// An `inboxState` event: entries read, unread or deleted, here or on another device.
    mutating func state(_ data: JSONValue, now: Date?) {
        if case .array(let ids)? = data["messageIds"] {
            latest += 1
            for messageId in ids.compactMap(\.stringValue) {
                if data["deleted"] == .bool(true) {
                    server.entries.removeValue(forKey: messageId)
                    note(.deleted(messageId))
                } else if case .bool(let read)? = data["read"] {
                    server.entries[messageId]?.read = read
                    note(.read(messageId, read))
                    // Newer than what was asked for here; one deleted here stays gone.
                    for index in changes.indices {
                        if case .read(messageId, _) = changes[index].edit { changes[index].overruled = true }
                    }
                    spare([messageId])
                }
            }
        }
        if let count = data["unreadCount"]?.intValue {
            setUnreadCount(count, now: now)
            // Perhaps marking all as read itself: then it holds what came since, on any device.
            if data["read"] == .bool(true) {
                for index in changes.indices where changes[index].edit == .readAll { changes[index].counted = true }
            }
        }
        refresh(now: now)
    }

    /// Works out what the contact sees, without the entries expired by now.
    private mutating func refresh(now: Date?) {
        if !expire(now: now) { show() }
    }

    /// Removes the entries expired by Kirora's clock, and those unread from the count, and
    /// says whether any were. Not while a full Connect's entries arrive: the count is already
    /// Kirora's, and the entries held are about to be replaced.
    mutating func expire(now: Date?) -> Bool {
        guard let now, incoming == nil, server.entries.values.contains(where: { $0.expiresAt <= now }) else { return false }
        let unread = server.entries.values.filter { $0.expiresAt <= now && !$0.read }.count
        server.unreadCount = max(0, server.unreadCount - unread)
        server.entries = server.entries.filter { $0.value.expiresAt > now }
        show()
        return true
    }

    /// Kirora's count, from an event. It may have been taken before Kirora saved a change made
    /// here, so those unanswered are still made on top. It leaves out what has expired, so
    /// that goes first.
    private mutating func setUnreadCount(_ count: Int?, now: Date?) {
        guard let count, count >= 0 else { return }
        _ = expire(now: now)
        latest += 1
        server.unreadCount = count
    }

    /// `messageIds` are newer than any `readAll` still unanswered, which leaves them as
    /// they are.
    private mutating func spare(_ messageIds: [String]) {
        for index in changes.indices where changes[index].edit == .readAll { changes[index].spared.formUnion(messageIds) }
    }

    /// Keeps `update` for the entries on their way.
    private mutating func note(_ update: InboxUpdate) {
        if fetching { updatesSinceFetch.append(update) }
        guard incoming != nil else { return }
        if case .readAll(let spared) = update {
            // Those held then: any other that comes may be newer.
            updatesSinceConnect += server.entries.keys.filter { !spared.contains($0) }.map { .read($0, true) }
        } else {
            updatesSinceConnect.append(update)
        }
    }

    /// `entry`, read before `updates`, as it is now; nil if it's gone.
    private static func entry(_ entry: InboxEntry, after updates: [InboxUpdate]) -> InboxEntry? {
        var entry = entry
        for update in updates {
            switch update {
            case .read(entry.messageId, let read): entry.read = read
            case .deleted(entry.messageId): return nil
            case .readAll(let spared): if !spared.contains(entry.messageId) { entry.read = true }
            case .read, .deleted: break
            }
        }
        return entry
    }

    // MARK: - Older entries

    /// Starts fetching the next older page: answers its cursor, or nil when there's none,
    /// or a full Connect's entries are arriving.
    mutating func beginPage() -> String? {
        guard let nextCursor, incoming == nil, !fetching else { return nil }
        fetching = true
        return nextCursor
    }

    /// The page fetched with `cursor`: its entries join those held, and `next` is the
    /// cursor after it. The count stays Kirora's, since older entries are already in it.
    /// Dropped if a Connect since gave the newest entries again, with a cursor of its own.
    /// Answers those left out, which can't be held.
    @discardableResult
    mutating func addPage(_ page: [JSONValue], next: String?, cursor: String, now: Date?) -> [InboxEntry.LeftOut] {
        defer { endPage() }
        guard nextCursor == cursor, incoming == nil else { return [] }
        nextCursor = next
        var leftOut: [InboxEntry.LeftOut] = []
        for raw in page {
            switch Self.read(raw) {
            case .success(let entry):
                guard server.entries[entry.messageId] == nil else { continue }
                server.entries[entry.messageId] = Self.entry(entry, after: updatesSinceFetch)
            case .failure(let reason): leftOut.append(reason)
            }
        }
        refresh(now: now)
        return leftOut
    }

    private static func read(_ raw: JSONValue) -> Result<InboxEntry, InboxEntry.LeftOut> {
        do { return .success(try InboxEntry.read(raw)) } catch {
            return .failure(error as? InboxEntry.LeftOut ?? InboxEntry.LeftOut(messageId: nil, reason: "unreadable"))
        }
    }

    /// The page couldn't be fetched, or was added.
    mutating func endPage() {
        fetching = false
        updatesSinceFetch = []
    }
}

private extension InboxState.Edit {
    /// Whether this one, made after `earlier`, leaves nothing of it.
    func overrules(_ earlier: InboxState.Edit) -> Bool {
        switch (self, earlier) {
        case (.read(let mine, _), .read(let theirs, _)): return mine == theirs
        case (.readAll, .read), (.readAll, .readAll): return true
        default: return false
        }
    }
}
