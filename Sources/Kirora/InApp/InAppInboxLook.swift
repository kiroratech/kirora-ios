import Foundation

/// The workspace's inbox settings and default theme (template 5.3), as `connected` gives
/// them, for the SDK's own button and panel.
struct InboxLook: Sendable, Equatable {
    /// Each label's words by language; the SDK's own for one left out.
    var labels: [InboxLabel: [String: String]] = [:]
    /// `bell`, `envelope`, or an https image address.
    var icon: String
    /// The theme colour of the unread mark and count.
    var unreadIndicatorColor: String
    var showUnreadCount: Bool
    var theme: InAppTheme
    /// The app's: its inbox theme's mode, or its `colorScheme`.
    var colorScheme = KiroraColorScheme.system
    /// The app's `language`; nil: the one iOS shows the app in.
    var language: String?

    /// Reads `connected`'s `inbox`; nil when it isn't usable.
    init?(_ raw: JSONValue?) {
        guard case .object(let settings)? = raw?["settings"], let theme = InAppTheme.read(raw?["theme"]) else { return nil }
        func words(_ value: JSONValue?) -> [String: String]? {
            guard case .object(let byLanguage)? = value else { return nil }
            let read = byLanguage.compactMapValues { $0.stringValue.flatMap { (1...200).contains($0.count) ? $0 : nil } }
            return read.isEmpty ? nil : read
        }
        for label in InboxLabel.allCases { labels[label] = words(settings["labels"]?[label.rawValue]) }
        let icon = settings["icon"]?.stringValue ?? "bell"
        self.icon = icon == "bell" || icon == "envelope" || httpsAddress(.string(icon)) != nil ? icon : "bell"
        unreadIndicatorColor = settings["unreadIndicatorColor"]?.stringValue.flatMap { theme.colors[$0] == nil ? nil : $0 } ?? "accent"
        showUnreadCount = settings["showUnreadCount"] != .bool(false)
        self.theme = theme
    }

    /// A label's words in the app's `language`, or the one iOS shows the app in, else Kirora's
    /// English. The SDK's own only until a connect has answered.
    static func words(_ label: InboxLabel, _ look: InboxLook?, languages: [String]? = nil) -> String {
        guard let look, let byLanguage = look.labels[label] else { return label.own }
        return words(in: byLanguage, languages: languages ?? look.languages) ?? label.own
    }

    /// The languages to look for its words in, best first.
    var languages: [String] { language.map { [$0] } ?? Self.appLanguages() }

    /// The languages `app` is shown in, best first: those it declares that suit the user, else its
    /// development region's. So an app only in English has an English inbox on a French phone.
    /// The same answer as `Bundle.preferredLocalizations`, for any `userLanguages`.
    static func appLanguages(of app: Bundle = .main, userLanguages: [String] = Locale.preferredLanguages) -> [String] {
        Bundle.preferredLocalizations(from: app.localizations, forPreferences: userLanguages)
    }

    /// The words for the first of `languages` that `byLanguage` has, by the whole tag or its language
    /// alone, else English, as on the web.
    private static func words(in byLanguage: [String: String], languages: [String]) -> String? {
        for language in languages {
            var parts = language.lowercased().split(separator: "-").map(String.init)
            if let code = parts.first { parts[0] = currentLanguageCodes[code] ?? code }
            let lower = parts.joined(separator: "-"), base = parts.first
            if let key = byLanguage.keys.first(where: { $0.lowercased() == lower }) ?? byLanguage.keys.first(where: { $0.lowercased() == base }) {
                return byLanguage[key]
            }
        }
        return byLanguage["en"]
    }
}

/// Languages whose code has changed, by the old one: Hebrew, Indonesian and Yiddish.
private let currentLanguageCodes = ["iw": "he", "in": "id", "ji": "yi"]

/// Language, script, region, variants, extensions and private use, in BCP 47's order.
private let languageTagPattern = try? NSRegularExpression(
    pattern: "^[a-z]{2,8}(-[a-z]{3}){0,3}(-[a-z]{4})?(-([a-z]{2}|[0-9]{3}))?(-([a-z0-9]{5,8}|[0-9][a-z0-9]{3}))*"
        + "(-[a-wyz0-9](-[a-z0-9]{2,8})+)*(-x(-[a-z0-9]{1,8})+)?\\z",
    options: .caseInsensitive
)

/// Whether `tag` is a well-formed language tag (BCP 47), such as `en` or `pt-BR`; not `pt_BR` or `en-a`.
func isLanguageTag(_ tag: String) -> Bool {
    languageTagPattern?.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)) != nil
}

/// The inbox's own words, by their names in `connected`'s `inbox.settings.labels`.
enum InboxLabel: String, CaseIterable, Sendable {
    case title, emptyTitle, emptyText, markAllAsRead, markAsRead, markAsUnread, delete, close
    /// With `{count}`.
    case unreadCount
    /// With `{title}`, the message's: VoiceOver says it of an unread one.
    case unreadMessage
    /// With `{title}`, the message's.
    case messageOptions
    case loading, loadFailedTitle, loadFailedText, tryAgain, offline
    case refresh, cancel, closeOptions, backToApp, changeFailed

    /// The SDK's English, until Kirora's words arrive.
    var own: String {
        switch self {
        case .title: return "Inbox"
        case .emptyTitle: return "No messages yet"
        case .emptyText: return "Messages you receive will appear here."
        case .markAllAsRead: return "Mark all as read"
        case .markAsRead: return "Mark as read"
        case .markAsUnread: return "Mark as unread"
        case .delete: return "Delete"
        case .close: return "Close"
        case .unreadCount: return "{count} unread"
        case .unreadMessage: return "Unread: {title}"
        case .messageOptions: return "Options for {title}"
        case .loading: return "Loading messages"
        case .loadFailedTitle: return "Couldn’t load messages"
        case .loadFailedText: return "Check your connection and try again."
        case .tryAgain: return "Try again"
        case .offline: return "You’re offline. These are your saved messages."
        case .refresh: return "Refresh"
        case .cancel: return "Cancel"
        case .closeOptions: return "Close options"
        case .backToApp: return "Back to the app"
        case .changeFailed: return "Couldn’t save that change. Try again."
        }
    }
}

/// Whether the SDK's inbox panel and list have the list to show: until it does, it shows that it's
/// loading, or that loading failed.
enum InboxStatus: Sendable, Equatable {
    /// `offline`: the list is here, but the stream to Kirora has been down a while, so it
    /// may be out of date.
    /// `off`: nobody is signed in, or in-app messages are off, so there's no inbox.
    case off, loading, ready, failed, offline
}

/// When an inbox message was sent, as the inbox shows it: "Now", "2 min", "5 h",
/// "Yesterday", the weekday within the week, then "2 Dec" (with the year when it isn't
/// this one). In `language`, the message's, by the system's formats, as on the web.
func inboxTime(_ sent: Date, now: Date = Date(), calendar: Calendar = .current, language: String = "en") -> String {
    let english = language.lowercased() == "en" || language.lowercased().hasPrefix("en-")
    let locale = Locale(identifier: english ? "en_GB" : language)
    let seconds = now.timeIntervalSince(sent)
    let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: sent), to: calendar.startOfDay(for: now)).day ?? 0
    // One formatter of each kind, made once: each new one is slow to set up, and the list
    // asks per row.
    return inboxFormatters.withLock { made in
        func relative(_ components: DateComponents) -> String {
            let formatter = made.relative ?? RelativeDateTimeFormatter()
            made.relative = formatter
            formatter.dateTimeStyle = .named
            formatter.locale = locale
            let words = formatter.localizedString(from: components)
            return words.prefix(1).uppercased(with: locale) + words.dropFirst()
        }
        func measure(_ value: Int, _ unit: UnitDuration) -> String {
            if english { return "\(value) \(unit == .minutes ? "min" : "h")" }
            let formatter = made.measure ?? MeasurementFormatter()
            made.measure = formatter
            formatter.locale = locale
            formatter.unitOptions = .providedUnit
            formatter.unitStyle = .medium
            return formatter.string(from: Measurement(value: Double(value), unit: unit))
        }
        if seconds < 60 { return english ? "Now" : relative(DateComponents(second: 0)) }
        if seconds < 3600 { return measure(Int(seconds / 60), .minutes) }
        if days <= 0 { return measure(Int(seconds / 3600), .hours) }
        if days == 1 { return english ? "Yesterday" : relative(DateComponents(day: -1)) }
        let template = days < 7 ? "EEE" : calendar.component(.year, from: sent) == calendar.component(.year, from: now) ? "dMMM" : "dMMMyyyy"
        let formatter = made.date
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter.string(from: sent)
    }
}

private struct InboxFormatters: @unchecked Sendable {
    var date = DateFormatter()
    var relative: RelativeDateTimeFormatter?
    var measure: MeasurementFormatter?
}

private let inboxFormatters = Locked(InboxFormatters())

/// The app's `inboxTheme`, checked: what it sets wins over the workspace's theme.
struct CheckedInboxTheme: Sendable, Equatable {
    var colors: [String: InAppTheme.Pair] = [:]
    var fontFamily: String?
    var baseFontSize: Int?
    var borderRadius: Int?
    /// nil: as the app's `colorScheme`.
    var mode: KiroraColorScheme?

    /// Leaves out what isn't valid, with an error logged, as the web does.
    init(_ theme: KiroraInboxTheme, log: Log) {
        func drop(_ key: String) { log.error("inboxTheme: \(key) isn't valid, so it's ignored") }
        for (name, color) in theme.colors {
            if isColorName(name), let light = themeHex(color.light), let dark = themeHex(color.dark) {
                colors[name] = InAppTheme.Pair(light: light, dark: dark)
            } else {
                drop("colors.\(name)")
            }
        }
        if let family = theme.fontFamily {
            let trimmed = family.trimmingCharacters(in: .whitespaces)
            if (1...100).contains(trimmed.count) { fontFamily = trimmed } else { drop("fontFamily") }
        }
        if let size = theme.baseFontSize {
            if (12...20).contains(size) { baseFontSize = size } else { drop("baseFontSize") }
        }
        if let radius = theme.borderRadius {
            if (0...64).contains(radius) { borderRadius = radius } else { drop("borderRadius") }
        }
        mode = theme.mode
    }
}

/// `#rgb`, `#rrggbb` or `#rrggbbaa`, as the format checks a theme.
private func themeHex(_ value: String) -> RGBA? {
    let digits = Array(value.dropFirst())
    guard value.hasPrefix("#"), digits.allSatisfy(\.isHexDigit) else { return nil }
    switch digits.count {
    case 3: return RGBA(hex: "#" + digits.map { "\($0)\($0)" }.joined())
    case 6, 8: return RGBA(hex: value)
    default: return nil
    }
}

extension InboxLook {
    /// The SDK's own look, for the app's theme to go over until the workspace's arrives. The
    /// colours are the system's, as the inbox draws without either; its faded ones are
    /// worked out from these.
    static let own: InboxLook = {
        func pair(_ light: RGBA, _ dark: RGBA) -> InAppTheme.Pair { InAppTheme.Pair(light: light, dark: dark) }
        let white = RGBA(red: 1, green: 1, blue: 1)
        // Lighter in dark mode, where the light one is hard to read on black.
        let accent = pair(RGBA(red: 36 / 255, green: 71 / 255, blue: 214 / 255), RGBA(red: 143 / 255, green: 163 / 255, blue: 1))
        return InboxLook(theme: InAppTheme(
            colors: [
                "background": pair(white, .black), "text": pair(.black, white),
                "accent": accent, "buttonText": pair(white, .black),
            ],
            fontFamily: nil, baseFontSize: 16, borderRadius: 12
        ))
    }()

    private init(theme: InAppTheme) {
        icon = "bell"
        unreadIndicatorColor = "accent"
        showUnreadCount = true
        self.theme = theme
    }

    /// With the app's theme over the workspace's.
    func with(_ theme: CheckedInboxTheme) -> InboxLook {
        var look = self
        look.theme = InAppTheme(
            colors: self.theme.colors.merging(theme.colors) { _, app in app },
            fontFamily: theme.fontFamily ?? self.theme.fontFamily,
            baseFontSize: theme.baseFontSize ?? self.theme.baseFontSize,
            borderRadius: theme.borderRadius ?? self.theme.borderRadius
        )
        look.colorScheme = theme.mode ?? colorScheme
        return look
    }

    /// Logs when text on the background is below 4.5:1 in either mode: never refused.
    func warnIfFaint(_ log: Log) {
        guard let text = theme.colors["text"], let background = theme.colors["background"] else { return }
        for (mode, ratio) in [("light", text.light.contrast(with: background.light)), ("dark", text.dark.contrast(with: background.dark))] where ratio < 4.5 {
            log.error("inboxTheme: text on the background is \(String(format: "%.1f", ratio)):1 in \(mode) mode, below 4.5:1")
        }
    }
}

extension RGBA {
    /// WCAG's contrast ratio with `other`, 1 to 21, ignoring transparency.
    func contrast(with other: RGBA) -> Double {
        func luminance(_ color: RGBA) -> Double {
            func linear(_ value: Double) -> Double { value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(color.red) + 0.7152 * linear(color.green) + 0.0722 * linear(color.blue)
        }
        let (a, b) = (luminance(self), luminance(other))
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }
}
