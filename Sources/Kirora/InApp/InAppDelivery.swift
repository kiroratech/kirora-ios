import Foundation

/// The format version this SDK draws (format 13.1). A delivery of another major version is
/// one it can't read.
let inAppFormat = "1.0"

/// An on-screen message as Kirora sent it (format 4.2), kept whole to draw and to save,
/// with what the SDK reads before drawing it. Inbox messages are ``InboxEntry``.
struct HeldDelivery: Sendable, Equatable {
    /// The delivery as received, saved as it came.
    let raw: JSONValue
    /// What it draws, checked when it arrived.
    let message: InAppMessage

    /// This contact's copy (the format's `deliveryId`, correction 3).
    var messageId: String { message.messageId }
    /// Every copy of one sending: a recall closes those on screen or waiting.
    var dispatchId: String { message.dispatchId }
    var revision: Int { message.revision }
    /// By Kirora's clock.
    var expiresAt: Date { message.expiresAt }

    /// What a delivery from Kirora is.
    enum Received: Equatable {
        case held(HeldDelivery)
        /// Not one this SDK can read, reported `failed` with `invalid` (format 14.2).
        case invalid(messageId: String, revision: Int, dispatchId: String?)
        /// It uses something this SDK can't draw, reported `unsupported` (format 13.3).
        case unsupported(messageId: String, revision: Int, dispatchId: String?, feature: String)
        /// Not even its ids can be read: nothing can be reported.
        case unreadable
    }

    /// Reads and checks an on-screen delivery, with what the app allows.
    static func read(_ raw: JSONValue, allowed: InAppAllowed) -> Received {
        guard let messageId = formatId(raw["messageId"]), let revision = raw["revision"]?.intValue, revision >= 1 else {
            return .unreadable
        }
        let dispatchId = formatId(raw["dispatchId"])
        guard isReadableFormat(raw["format"]), raw["display"]?["mode"]?.stringValue != "inbox" else {
            return .invalid(messageId: messageId, revision: revision, dispatchId: dispatchId)
        }
        switch InAppMessage.check(raw, allowed: allowed) {
        case .drawable(let message):
            return .held(HeldDelivery(raw: raw, message: message))
        case .invalid:
            return .invalid(messageId: messageId, revision: revision, dispatchId: dispatchId)
        case .unsupported(let feature):
            return .unsupported(messageId: messageId, revision: revision, dispatchId: dispatchId, feature: feature)
        }
    }
}

/// An inbox message (format 5.6), as the stream's `inbox` event gives it.
struct InboxEntry: Sendable, Equatable, Codable {
    struct Button: Sendable, Equatable, Codable {
        let title: String
        let url: String
    }

    let messageId: String
    let dispatchId: String
    let revision: Int
    /// By Kirora's clock.
    let expiresAt: Date
    let sentAt: Date
    let language: String
    let direction: String
    let title: String
    let body: String?
    /// A wide picture under the words.
    let imageUrl: String?
    /// A small square image beside the title.
    let iconUrl: String?
    /// The icon's colour and the fill behind it (format 6.21): a hex or a colour every
    /// theme has. Nil: as it is, on the inbox's soft fill.
    var iconColor: String?
    var iconBackgroundColor: String?
    let actionUrl: String?
    let buttons: [Button]
    var read: Bool
    /// The contact may delete it: the workspace allows it and it isn't transactional.
    let deletable: Bool

    /// Words and addresses of an entry together, at most (format 18).
    static let maxBytes = 2048

    /// Reads an `inbox` event's `{ delivery, read, deletable }`; nil when it can't be held.
    static func read(_ event: JSONValue) -> InboxEntry? {
        let delivery = event["delivery"]
        guard let display = delivery?["display"], display["mode"]?.stringValue == "inbox",
              isReadableFormat(delivery?["format"]), let format = delivery?["format"]?.stringValue, isOurMajor(format),
              // None of what only a message on screen has.
              !["steps", "theme", "pageRules", "animation", "trigger"].contains(where: { delivery?[$0] != nil }),
              let messageId = formatId(delivery?["messageId"]),
              let dispatchId = formatId(delivery?["dispatchId"]),
              let revision = delivery?["revision"]?.intValue, revision >= 1,
              let expiresAt = delivery?["expiresAt"]?.stringValue.flatMap(parseServerTime),
              let sentAt = display["sentAt"]?.stringValue.flatMap(parseServerTime),
              let language = formatText(delivery?["language"], 2...35),
              let title = formatText(display["title"], 1...120)
        else { return nil }
        func optional(_ value: JSONValue?, _ read: (JSONValue?) -> String?) -> (ok: Bool, value: String?) {
            guard let value else { return (true, nil) }
            let text = read(value)
            return (text != nil, text)
        }
        let body = optional(display["body"]) { formatText($0, 1...2048) }
        let imageUrl = optional(display["imageUrl"], httpsAddress)
        let iconUrl = optional(display["iconUrl"], httpsAddress)
        let actionUrl = optional(display["actionUrl"]) { formatText($0, 1...2048) }
        let iconColor = optional(display["iconColor"], inboxColor)
        let iconBackgroundColor = optional(display["iconBackgroundColor"], inboxColor)
        guard body.ok, imageUrl.ok, iconUrl.ok, actionUrl.ok, iconColor.ok, iconBackgroundColor.ok else { return nil }
        var buttons: [Button] = []
        if let list = display["buttons"] {
            guard case .array(let items) = list, (1...2).contains(items.count) else { return nil }
            for item in items {
                guard let title = formatText(item["title"], 1...60), let url = formatText(item["url"], 1...2048) else { return nil }
                buttons.append(Button(title: title, url: url))
            }
        }
        let words = [title, body.value, imageUrl.value, iconUrl.value, actionUrl.value].compactMap { $0 }
            + buttons.flatMap { [$0.title, $0.url] }
        guard words.reduce(0, { $0 + $1.utf8.count }) <= maxBytes else { return nil }
        let direction = delivery?["direction"]?.stringValue
        return InboxEntry(
            messageId: messageId, dispatchId: dispatchId, revision: revision,
            expiresAt: expiresAt, sentAt: sentAt, language: language,
            direction: direction == "rtl" ? "rtl" : "ltr",
            title: title, body: body.value, imageUrl: imageUrl.value, iconUrl: iconUrl.value,
            iconColor: iconColor.value, iconBackgroundColor: iconBackgroundColor.value,
            actionUrl: actionUrl.value, buttons: buttons,
            read: event["read"] == .bool(true), deletable: event["deletable"] == .bool(true)
        )
    }
}

/// An inbox icon's colour (format 6.21): a hex, or a colour every theme has, as the inbox
/// has no theme of its own to check a name against.
private func inboxColor(_ value: JSONValue?) -> String? {
    guard let text = value?.stringValue else { return nil }
    if text.hasPrefix("#") { return RGBA(hex: text) == nil ? nil : text }
    return ["background", "text", "accent", "buttonText", "error", "accentSoft", "mutedText", "divider"].contains(text) ? text : nil
}

/// A format id (format 2.3): 1 to 64 letters, digits, underscores or hyphens.
func formatId(_ value: JSONValue?) -> String? {
    guard let id = value?.stringValue, isFormatId(id) else { return nil }
    return id
}

func isFormatId(_ id: String) -> Bool {
    (1...64).contains(id.utf8.count) && id.utf8.allSatisfy { byte in
        (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
            || byte == 0x5F || byte == 0x2D
    }
}

/// Whether `format` has the major version this SDK draws, ``inAppFormat``'s.
func isOurMajor(_ format: String) -> Bool {
    format.split(separator: ".").first == inAppFormat.split(separator: ".").first
}

/// A format version this SDK can read: two numbers.
private func isReadableFormat(_ value: JSONValue?) -> Bool {
    guard let format = value?.stringValue else { return false }
    let parts = format.split(separator: ".", omittingEmptySubsequences: false)
    // Another major version is readable, and unsupported: the message's check says so.
    return parts.count == 2 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isASCIIDigit) }
}

/// A string whose length is within `length`, counted as Kirora counts it: in UTF-16 units.
/// The message format's check, shared by messages and inbox entries.
func formatText(_ value: JSONValue?, _ length: ClosedRange<Int>) -> String? {
    guard let text = value?.stringValue, length.contains(text.utf16.count) else { return nil }
    return text
}

/// An `https` address of at most 2048 characters, as the format allows them, written as
/// every iOS version can read it.
func httpsAddress(_ value: JSONValue?) -> String? {
    guard let text = formatText(value, 1...2048), text.lowercased().hasPrefix("https://"), !text.contains(where: \.isWhitespace) else { return nil }
    return lenientURL(text)?.absoluteString
}

/// `text` as a URL, with letters and signs that browsers and Kirora accept, such as `ü` or
/// `|`, percent-encoded, and anything already encoded left as it is. `URL` alone refuses them
/// before iOS 17, and from then on encodes the whole address, `%20` to `%2520` too.
func lenientURL(_ text: String) -> URL? {
    // The host is left to `URL`, which has its own form for other alphabets.
    var pathStart = text.startIndex
    if let scheme = text.range(of: "://") {
        pathStart = text[scheme.upperBound...].firstIndex { "/?#".contains($0) } ?? text.endIndex
    }
    guard let rest = text[pathStart...].addingPercentEncoding(withAllowedCharacters: urlCharacters) else { return nil }
    return URL(string: text[..<pathStart] + rest)
}

/// Every character a URL may hold as it is after its host (RFC 3986), and `%`.
private let urlCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~:/?#@!$&'()*+,;=%")

/// A time as Kirora writes it (ISO 8601 with an offset), with or without fractions of a
/// second.
func parseServerTime(_ value: String) -> Date? {
    if let date = parseIsoTimestamp(value) { return date }
    return wholeSecondsFormatter.withLock { $0.date(from: value) }
}

private let wholeSecondsFormatter: Locked<ISO8601DateFormatter> = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return Locked(formatter)
}()
