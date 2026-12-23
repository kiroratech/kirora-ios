import Foundation

/// An on-screen delivery, checked, with every component this SDK can't draw replaced by
/// its fallback (format 4 to 13). Nothing in it is read as markup: text is drawn as text.
struct InAppMessage: Sendable, Equatable {
    enum Mode: String, Sendable {
        case modal, fullscreen, banner, inline, tooltip

        /// A modal or fullscreen message holds the screen until it closes (format 5.1).
        var interrupts: Bool { self == .modal || self == .fullscreen }
        /// VoiceOver moves into it as it shows, and the system's back goes a step back.
        var takesFocus: Bool { interrupts || self == .tooltip }
        /// A banner or inline message reports `displayed` once a visit (format 15.2).
        var displayedOncePerVisit: Bool { self == .banner || self == .inline }
        /// Why one that expired never showed, if it waits for something on screen and that
        /// never came (format 15.3).
        var missingAnchor: String? {
            switch self {
            case .inline: return "placementMissing"
            case .tooltip: return "elementMissing"
            default: return nil
            }
        }
    }

    enum Motion: String, Sendable {
        case none, fade, slide, scale
    }

    /// How a message of several steps shows where the contact is.
    enum Progress: String, Sendable {
        case none, dots, text
    }

    struct Display: Sendable, Equatable {
        var mode: Mode
        /// modal: `top`, `center` or `bottom`; banner: `top` or `bottom`; tooltip: `auto`,
        /// `top`, `bottom`, `start` or `end`.
        var position: String
        var placementId: String?
        var dismissible = false
        var elementId: String?
        var dismissOnOutsideTap = false
        var maxWidth: Int?
        /// The cover behind a modal (format 5.3): black at half when absent.
        var overlay: RGBA?
        var spotlight: Spotlight?
        /// Seconds.
        var autoDismiss: Double?
        /// Seconds the screen must match first (format 4.5).
        var delay: Double?

        /// It has a close control (format 5.7): every message but a tooltip, which closes
        /// with its own buttons, and an inline one only when it may be dismissed.
        var closable: Bool { mode != .tooltip && (mode != .inline || dismissible) }
    }

    /// A tooltip's dimmed cover, cut out around its element.
    struct Spotlight: Sendable, Equatable {
        var padding: Int
        var borderRadius: Int
        var overlay: RGBA
    }

    struct Step: Sendable, Equatable {
        let id: String
        var root: Component
        /// Where `submit` goes from here; the following step when absent.
        let next: String?
        /// A tour's step: the element it points at, in place of the display's.
        let target: Target?
        /// Shown only on these screens.
        let screens: [ScreenRule]?
        /// Seconds until the message closes by itself on this step, in place of the
        /// display's (correction 25).
        let autoDismiss: Double?
    }

    struct Target: Sendable, Equatable {
        let elementId: String
        let position: String
    }

    let messageId: String
    let dispatchId: String
    let revision: Int
    let priority: Int
    let expiresAt: Date
    let language: String
    let rightToLeft: Bool
    let display: Display
    let theme: InAppTheme
    let steps: [Step]
    let screens: ScreenRules?
    let trigger: Trigger?
    let enter: Motion
    let exit: Motion
    let stepMotion: Motion
    let progress: Progress
    /// Shown only on a device not yet asked for push permission (format 4.6).
    let pushPrimer: Bool
    /// Keys and words for the app's own code, handed to its listeners (format 4.7).
    let extras: [String: String]

    func step(_ id: String) -> Step? { steps.first { $0.id == id } }

    /// It closes by itself, on some step at least.
    var closesByItself: Bool { display.autoDismiss != nil || steps.contains { $0.autoDismiss != nil } }

    /// The element a tooltip points at on step `stepId`.
    func elementId(on stepId: String) -> String? {
        step(stepId)?.target?.elementId ?? display.elementId
    }
}

/// What the app allows a message to use.
struct InAppAllowed: Sendable, Equatable {
    /// The `allowCustomHtml` option.
    var html = false
    /// Push is set up, so a message may ask for its permission (format 9.7).
    var push = false
}

/// A message checked: drawable, invalid, or using something this SDK can't draw.
enum InAppCheckResult: Sendable, Equatable {
    case drawable(InAppMessage)
    case invalid
    case unsupported(String)
}

// MARK: - Components

struct Component: Sendable, Equatable {
    let id: String?
    var kind: Kind

    enum Kind: Sendable, Equatable {
        case row(Container)
        case column(Container)
        case stack(Stack)
        case text(TextComponent)
        case image(ImageComponent)
        case divider(Divider)
        case button(ButtonComponent)
        case choicePicker(ChoicePicker)
        case textField(TextField)
        case checkbox(Checkbox)
        case html(HTMLComponent)
        case video(Video)
        case list(ListComponent)
        case spacer(height: Int)
        case countdown(Countdown)
        case progress(Progress)
        case tabs(Tabs)
    }

    /// The components inside this one, in order: every tab's panel, for tabs.
    var children: [Component] {
        switch kind {
        case .row(let container), .column(let container): return container.children
        case .stack(let stack): return stack.children
        case .tabs(let tabs): return tabs.tabs.flatMap(\.children)
        default: return []
        }
    }

    /// The questions in this component and those inside it, in order (format 10.1), on
    /// every tab's panel.
    var questions: [Question] { questions(showing: nil) }

    /// The questions asked, on the panel each tabs shows (format 6.18): `showing` gives a
    /// tabs' panel by its `index`. Nil: every panel's.
    func questions(showing: ((Int) -> Int)?) -> [Question] {
        switch kind {
        case .choicePicker(let picker): return [.choice(picker)]
        case .textField(let field): return [.text(field)]
        case .checkbox(let box): return [.checkbox(box)]
        case .tabs(let tabs) where showing != nil:
            return tabs.tabs[tabs.showing(showing)].children.flatMap { $0.questions(showing: showing) }
        default: return children.flatMap { $0.questions(showing: showing) }
        }
    }

    /// Every component in this one's tree, this one first.
    var all: [Component] { [self] + children.flatMap(\.all) }
}

enum Size: Sendable, Equatable {
    case fit, fill
    case fixed(Int)
}

/// Inner space, in the format's order.
struct Insets: Sendable, Equatable {
    var top: Int
    var end: Int
    var bottom: Int
    var start: Int

    static let zero = Insets(top: 0, end: 0, bottom: 0, start: 0)
}

enum Shadow: String, Sendable {
    case none, small, medium, large
}

enum FontWeight: String, Sendable {
    /// 400, 500, 600 (format 6.22) and 700.
    case regular, medium, semibold, bold
}

/// How a component's words look (format 8.1): each overrides the variant's or the theme's.
struct TextStyle: Sendable, Equatable {
    var textColor: ColorValue?
    var fontFamily: String?
    var fontSize: Int?
    var fontWeight: FontWeight?
    var lineHeight: Double?
    var letterSpacing: Int?
    var uppercase: Bool?
    var underline: Bool?
    /// Struck through (format 6.20).
    var lineThrough: Bool?
}

/// A box's border, shadow and opacity (format 6.2).
struct Effects: Sendable, Equatable {
    var borderWidth: Int?
    var dashed = false
    var shadow = Shadow.none
    var opacity: Double?
}

struct Gradient: Sendable, Equatable {
    /// Degrees as CSS reads them: 0 towards the top, 90 towards the right.
    let angle: Int
    let stops: [(color: ColorValue, at: Int)]

    static func == (lhs: Gradient, rhs: Gradient) -> Bool {
        lhs.angle == rhs.angle && lhs.stops.map(\.at) == rhs.stops.map(\.at)
            && lhs.stops.map(\.color) == rhs.stops.map(\.color)
    }
}

/// A row's, column's or stack's fill and edge.
struct Box: Sendable, Equatable {
    var padding = Insets.zero
    var backgroundColor: ColorValue?
    var gradient: Gradient?
    var borderColor: ColorValue?
    var borderRadius = 0
    var effects = Effects()
}

struct Container: Sendable, Equatable {
    enum Align: String, Sendable { case start, center, end, stretch }
    enum Justify: String, Sendable { case start, center, end, spaceBetween }

    var children: [Component]
    let gap: Int
    let align: Align
    let justify: Justify
    let width: Size
    let height: Size
    var box: Box
    let actions: [Action]?
    let label: String?
    /// A row whose children keep their own widths and scroll sideways (format 6.16).
    var scrollable = false
    /// Its `width` says `fill`, rather than being left out: over a stack's picture, one left
    /// out is as wide as what it holds.
    var asksToFill = false
}

/// A bar filled `value` out of `max` (format 6.17), such as points towards a reward.
struct Progress: Sendable, Equatable {
    let value: Double
    let max: Double
    /// For screen readers.
    let label: String
    let color: ColorValue?
    let trackColor: ColorValue?
    /// The fill once `value` reaches `max`.
    let fullColor: ColorValue?
    let height: Int

    /// How much is filled, from 0 to 1: a value above `max` fills it.
    var fraction: Double { Swift.min(Swift.max(value / max, 0), 1) }
    var isFull: Bool { value >= max }
}

/// 2 to 4 panels under a segmented switch (format 6.18); the first shows at the start.
struct Tabs: Sendable, Equatable {
    struct Tab: Sendable, Equatable {
        let label: String
        let children: [Component]
    }

    /// Its place among the message's tabs, which keeps which panel shows.
    let index: Int
    let tabs: [Tab]

    /// The panel showing, by `showing`, within range.
    func showing(_ showing: ((Int) -> Int)?) -> Int {
        Swift.min(Swift.max(showing?(index) ?? 0, 0), tabs.count - 1)
    }
}

struct Stack: Sendable, Equatable {
    let children: [Component]
    /// `topStart`, `top`, `topEnd`, `start`, `center`, `end`, `bottomStart`, `bottom` or
    /// `bottomEnd`.
    let align: String
    var box: Box
}

enum TextAlign: String, Sendable {
    case start, center, end
}

struct Span: Sendable, Equatable {
    let text: String
    let bold: Bool
    let italic: Bool
    let textColor: ColorValue?
    let actions: [Action]?
}

struct TextComponent: Sendable, Equatable {
    enum Variant: String, Sendable { case title, heading, body, caption }

    let text: String?
    let spans: [Span]?
    let variant: Variant
    let style: TextStyle
    let align: TextAlign
    let maxLines: Int?
}

struct ImageComponent: Sendable, Equatable {
    let src: URL
    let darkSrc: URL?
    let width: Int
    let height: Int
    let displayWidth: Size
    let displayHeight: Int?
    /// `cover`, or else `contain`.
    let cover: Bool
    let align: TextAlign?
    /// Nil: the theme's corners (the design's image radius).
    let borderRadius: Int?
    let borderColor: ColorValue?
    let effects: Effects
    /// Every visible pixel in this colour, keeping its transparency (format 6.21).
    let tintColor: ColorValue?
    let alt: String?
    let actions: [Action]?
}

struct Divider: Sendable, Equatable {
    let color: ColorValue?
    let thickness: Int
    let width: Size
    let align: TextAlign
}

struct ButtonComponent: Sendable, Equatable {
    enum Variant: String, Sendable { case primary, secondary, link }

    let text: String
    let actions: [Action]
    let variant: Variant
    let borderRadius: Int?
    let width: Size
    let backgroundColor: ColorValue?
    let borderColor: ColorValue?
    let padding: Insets?
    let style: TextStyle
    let effects: Effects
}

/// What every question has (format 6.8, 6.9, 6.12).
struct QuestionInfo: Sendable, Equatable {
    let questionId: String
    /// What its entry is kept under: `questionId`, or one of its own for a choice that shares
    /// its question with another tab's (correction 25).
    let key: String
    let label: String
    /// The label is drawn above the question, with " *" when it's required.
    let showLabel: Bool
    let required: Bool
    let requiredMessage: String?
    let style: TextStyle
}

/// A choice's value: a string or a whole number.
enum OptionValue: Sendable, Hashable, Codable {
    case string(String)
    case int(Int64)

    var json: JSONValue {
        switch self {
        case .string(let value): return .string(value)
        case .int(let value): return .int(value)
        }
    }

    var text: String {
        switch self {
        case .string(let value): return value
        case .int(let value): return String(value)
        }
    }
}

struct ChoicePicker: Sendable, Equatable {
    enum Style: String, Sendable { case list, chips, stars, scale, dropdown, emoji }

    struct Option: Sendable, Equatable {
        let value: OptionValue
        let label: String
        /// Choosing it shows a text field, such as for "Other", answered under its own id.
        let other: OtherOption?
        /// Words at the option's end in the list style, such as "$96 / year" (format 6.19).
        var detail: String?
    }

    struct OtherOption: Sendable, Equatable {
        let questionId: String
        let placeholder: String?
        let maxLength: Int
    }

    let info: QuestionInfo
    let options: [Option]
    let style: Style
    let placeholder: String?
    let multiple: Bool
    let shuffle: Bool
    let minSelections: Int
    let maxSelections: Int
    let invalidMessage: String?
    let minLabel: String?
    let maxLabel: String?
    /// Choosing sends the answers at once: one choice, and nothing else asked on the step.
    let submitOnChoose: Bool
}

struct TextField: Sendable, Equatable {
    enum InputType: String, Sendable { case text, email, phone, number }

    let info: QuestionInfo
    let inputType: InputType
    let placeholder: String?
    let lines: Int
    let maxLength: Int
    let minValue: Double?
    let maxValue: Double?
    let decimalPlaces: Int
    let invalidMessage: String?
    /// `email`, `given-name`, `family-name` or `tel`.
    let autocomplete: String?
    let minLength: Int?
    /// A phone field's country picker: each country's letters and calling code.
    let countries: [Country]?
    let defaultCountry: String?

    struct Country: Sendable, Equatable {
        let letters: String
        let code: String
    }
}

struct Checkbox: Sendable, Equatable {
    let info: QuestionInfo
    /// The label drawn with links, such as to a privacy policy.
    let spans: [Span]?
}

struct HTMLComponent: Sendable, Equatable {
    let html: String
    let title: String
    let height: Int?
}

struct Video: Sendable, Equatable {
    enum Source: Sendable, Equatable {
        case file(URL)
        case youtube(String)
        /// `hash`: what an unlisted video needs besides its id.
        case vimeo(String, hash: String?)
    }

    let source: Source
    let poster: URL
    let label: String
    let width: Int
    let height: Int
    let displayWidth: Size
    /// Nil: the theme's corners.
    let borderRadius: Int?
    let autoplay: Bool
    let loop: Bool
}

struct ListComponent: Sendable, Equatable {
    let numbered: Bool
    let items: [String]
    let style: TextStyle
}

struct Countdown: Sendable, Equatable {
    enum Unit: String, Sendable, CaseIterable { case days, hours, minutes, seconds }

    let endsAt: Date
    /// Largest first.
    let units: [Unit]
    let labels: [Unit: String]
    /// Closes the message at zero, reported as a dismissal; otherwise it hides.
    let dismissAtZero: Bool
    let align: TextAlign
    let style: TextStyle
}

/// A question, whichever control asks it.
enum Question: Sendable, Equatable {
    case choice(ChoicePicker)
    case text(TextField)
    case checkbox(Checkbox)

    var info: QuestionInfo {
        switch self {
        case .choice(let picker): return picker.info
        case .text(let field): return field.info
        case .checkbox(let box): return box.info
        }
    }

    var questionId: String { info.questionId }
    var key: String { info.key }
}

// MARK: - Actions and conditions

/// An answer added to a link as the query parameter `name` (correction 25).
struct AnswerParameter: Sendable, Equatable {
    let name: String
    let questionId: String

    /// 1 to 5 of them as received; nil when any isn't valid.
    static func list(_ value: JSONValue) -> [AnswerParameter]? {
        guard case .array(let items) = value, (1...5).contains(items.count) else { return nil }
        let read = items.compactMap { item -> AnswerParameter? in
            guard let name = item["name"]?.stringValue, (1...100).contains(name.utf8.count),
                  name.utf8.allSatisfy({ $0 == UInt8(ascii: ".") || isFormatIdByte($0) }),
                  let questionId = formatId(item["questionId"]) else { return nil }
            return AnswerParameter(name: name, questionId: questionId)
        }
        return read.count == items.count ? read : nil
    }
}

enum Action: Sendable, Equatable {
    case openUrl(String, answers: [AnswerParameter] = [])
    case goToStep(stepId: String, branches: [Branch])
    case submit
    case track(name: String, properties: [String: JSONValue])
    case dismiss
    case requestPushPermission(marketingConsent: Bool)
    case back
    /// Kirora saves it when the click is reported (format 9.9).
    case setAttribute
    case requestReview
    case copyText(String)
    /// Seconds.
    case snooze(Double)
    case showMessage
    case complete
    /// `valueQuestionId`: the question whose answer goes in place of `value` (correction 25).
    case performAction(action: String, value: String?, valueQuestionId: String? = nil)

    struct Branch: Sendable, Equatable {
        let when: Condition
        let stepId: String
    }
}

/// Format 10.3: one comparison, or all or any of 2 to 5.
indirect enum Condition: Sendable, Equatable {
    enum Operator: String, Sendable { case exists, equals, lte, gte, contains }

    case single(questionId: String, operator: Operator, value: JSONValue?)
    case all([Condition])
    case any([Condition])
}

// MARK: - Screens and triggers

/// Format 4.4 on mobile: rules matched against the latest screen name.
struct ScreenRules: Sendable, Equatable {
    let include: [ScreenRule]?
    let exclude: [ScreenRule]?
}

struct ScreenRule: @unchecked Sendable, Equatable {
    let value: String
    let regex: Bool
    /// `value` compiled once, as messages are checked on every screen view; nil for a
    /// plain name, matched whole. Immutable, so safe across threads.
    let pattern: NSRegularExpression?

    /// Nil for a regular expression that can't be compiled, which makes the message
    /// invalid (correction 16).
    init?(value: String, regex: Bool) {
        self.value = value
        self.regex = regex
        let source: String?
        if regex {
            source = value
        } else if value.contains("*") {
            let parts = value.components(separatedBy: "*").map(NSRegularExpression.escapedPattern(for:))
            source = "^\(parts.joined(separator: ".*"))$"
        } else {
            source = nil
        }
        pattern = source.flatMap { try? NSRegularExpression(pattern: $0, options: regex ? [] : [.dotMatchesLineSeparators]) }
        if source != nil, pattern == nil { return nil }
    }

    static func == (a: ScreenRule, b: ScreenRule) -> Bool {
        a.value == b.value && a.regex == b.regex
    }
}

/// Format 4.5: wait for an event the app records.
struct Trigger: Sendable, Equatable {
    struct Rule: Sendable, Equatable {
        enum Operator: String, Sendable { case equals, lte, gte }

        let property: String
        let `operator`: Operator
        let value: JSONValue
    }

    let event: String
    let rules: [Rule]
}

// MARK: - Colours and theme

/// A colour as red, green, blue and alpha, each 0 to 1.
struct RGBA: Sendable, Hashable {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double

    init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    /// `#RRGGBB` or `#RRGGBBAA`.
    init?(hex: String) {
        let digits = Array(hex.utf8)
        guard digits.first == UInt8(ascii: "#"), digits.count == 7 || digits.count == 9,
              digits.dropFirst().allSatisfy({ Character(Unicode.Scalar($0)).isHexDigit }) else { return nil }
        var channels: [Double] = []
        var index = 1
        while index < digits.count {
            guard let pair = UInt8(String(decoding: digits[index..<index + 2], as: UTF8.self), radix: 16) else { return nil }
            channels.append(Double(pair) / 255)
            index += 2
        }
        self.init(red: channels[0], green: channels[1], blue: channels[2], alpha: channels.count > 3 ? channels[3] : 1)
    }

    func with(alpha: Double) -> RGBA { RGBA(red: red, green: green, blue: blue, alpha: alpha) }

    static let black = RGBA(red: 0, green: 0, blue: 0)
}

/// A component's colour: a theme colour's name, which follows dark mode, or an exact one.
enum ColorValue: Sendable, Hashable {
    case named(String)
    case exact(RGBA)
}

/// Format 8.1.
struct InAppTheme: Sendable, Equatable {
    struct Pair: Sendable, Equatable {
        let light: RGBA
        let dark: RGBA
    }

    let colors: [String: Pair]
    let fontFamily: String?
    let baseFontSize: Int
    let borderRadius: Int

    /// `value` in light or dark mode; nil for a name the theme doesn't define.
    func resolve(_ value: ColorValue, dark: Bool) -> RGBA? {
        switch value {
        case .exact(let color): return color
        case .named(let name): return colors[name].map { dark ? $0.dark : $0.light }
        }
    }

    /// A theme colour; black if the theme lacks it, which a checked theme never does.
    func named(_ name: String, dark: Bool) -> RGBA {
        resolve(.named(name), dark: dark) ?? .black
    }
}

// MARK: - Checking

/// A language tag's shape: letters, then hyphenated letters and digits.
private let languageTagShape = try? NSRegularExpression(pattern: "^[A-Za-z]{2,8}(-[A-Za-z0-9]{1,8})*\\z")
/// The server's pattern for a page domain: a host name, or `*.` and a domain.
private let hostName = try? NSRegularExpression(pattern: "^(\\*\\.)?([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\\.)*[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$")

private func isHostName(_ name: String) -> Bool {
    hostName?.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
}

extension InAppMessage {
    /// Most bytes in a delivery, uncompressed (format 18).
    static let maxBytes = 100 * 1024

    /// Checks `raw` as received (format 14.2): within the limits, its format and display
    /// drawable here, every required property present, fallbacks resolved (13.3).
    static func check(_ raw: JSONValue, allowed: InAppAllowed) -> InAppCheckResult {
        // As Kirora counts them: without the backslash JSONEncoder puts before each slash.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        if let data = try? encoder.encode(raw), data.count > maxBytes { return .invalid }
        var parser = MessageParser(allowed: allowed)
        do {
            return .drawable(try parser.message(raw))
        } catch let rejected as RejectedMessage {
            return rejected.feature.map(InAppCheckResult.unsupported) ?? .invalid
        } catch {
            return .invalid
        }
    }
}

/// Why a message can't be drawn: invalid, or (with `feature`) unsupported.
private struct RejectedMessage: Error {
    var feature: String?
}

/// Something this SDK doesn't know: the component that holds it falls back.
private struct UnknownFeature: Error {
    let feature: String
}

private struct MessageParser {
    let allowed: InAppAllowed
    var components = 0
    var images = 0
    var videos = 0
    /// Tabs read so far: each one's index.
    var tabsCount = 0
    /// Steps that actions go to: each must be one of the message's.
    var stepTargets: [String] = []
    /// Each question's uses: more than one only for choices in different tabs of one block.
    var questionUses: [String: [QuestionUse]] = [:]
    /// The questions whose answer a link or app action passes on.
    var passedAnswers: [String] = []
    /// The tabs and panels around the component being read, outermost first.
    var panels: [Panel] = []

    struct Panel: Equatable {
        let tabs: Int
        let index: Int
    }

    struct QuestionUse {
        let panels: [Panel]
        let choice: Choice?

        struct Choice {
            let values: [OptionValue]
            let multiple: Bool
        }
    }

    static let maxSteps = 10
    static let maxComponents = 100
    static let maxDepth = 8
    static let maxImages = 10
    static let maxVideos = 2

    init(allowed: InAppAllowed) {
        self.allowed = allowed
    }

    mutating func message(_ raw: JSONValue) throws -> InAppMessage {
        let json = try object(raw)
        let format = try string(json["format"])
        let parts = format.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCIIDigit) }) else { throw invalid }
        guard isOurMajor(format) else { throw RejectedMessage(feature: "format") }
        guard let expiresAt = parseServerTime(try string(json["expiresAt"])) else { throw invalid }

        let display = try object(json["display"])
        let modeName = try string(display["mode"])
        guard let mode = InAppMessage.Mode(rawValue: modeName) else { throw RejectedMessage(feature: modeName) }
        let delay = try display["delay"].map { try duration($0, 0...3600) }
        let scrollPercent = try optionalInteger(display["scrollPercent"], 1...100)
        let exitIntent = display["exitIntent"] == .bool(true)
        let trigger = try json["trigger"].map(eventTrigger)
        // One way of timing, and with a trigger only a delay (format 4.5).
        let timings = [delay != nil, scrollPercent != nil, exitIntent].filter { $0 }.count
        if timings > 1 || (trigger != nil && (scrollPercent != nil || exitIntent)) { throw invalid }
        // Web pages only (format 13.4).
        if scrollPercent != nil { throw RejectedMessage(feature: "scrollPercent") }
        if exitIntent { throw RejectedMessage(feature: "exitIntent") }

        let position: String
        switch mode {
        case .banner:
            guard let value = display["position"] else { throw invalid }
            position = try string(value)
            // A corner banner is the web's (format 5.2, 13.4).
            if ["topStart", "topEnd", "bottomStart", "bottomEnd"].contains(position) {
                throw RejectedMessage(feature: "cornerBanner")
            }
            guard position == "top" || position == "bottom" else { throw RejectedMessage(feature: "banner position") }
        case .tooltip:
            position = try choice(display["position"], ["auto", "top", "bottom", "start", "end"], "auto")
        default:
            position = try choice(display["position"], ["top", "center", "bottom"], "center")
        }

        var shown = InAppMessage.Display(mode: mode, position: position, delay: delay)
        if mode == .inline {
            shown.placementId = try id(display["placementId"])
            shown.dismissible = display["dismissible"] == .bool(true)
        }
        if mode == .tooltip {
            shown.elementId = try id(display["elementId"])
            if let spot = display["spotlight"] {
                let spotlight = try object(spot)
                shown.spotlight = InAppMessage.Spotlight(
                    padding: try optionalInteger(spotlight["padding"], 0...24) ?? 8,
                    borderRadius: try optionalInteger(spotlight["borderRadius"], 0...24) ?? 8,
                    overlay: try overlay(spotlight["overlayColor"], spotlight["overlayOpacity"]) ?? RGBA.black.with(alpha: 0.5)
                )
            }
        }
        if mode == .modal {
            shown.dismissOnOutsideTap = display["dismissOnOutsideTap"] == .bool(true)
            shown.maxWidth = try optionalInteger(display["maxWidth"], 280...960)
            shown.overlay = try overlay(display["overlayColor"], display["overlayOpacity"])
        }
        // Not for fullscreen (format 5.2).
        if let value = display["autoDismiss"], mode != .fullscreen {
            shown.autoDismiss = try duration(value, 3...600)
        }

        let theme = try self.theme(try object(json["theme"]))
        var steps: [InAppMessage.Step] = []
        for raw in try array(json["steps"], 1...Self.maxSteps) {
            let step = try object(raw)
            let root = try resolve(step["root"], depth: 1)
            let questions = root.questions
            // Only a modal or a banner closes by itself, and never on a question (correction 25).
            let closesAfter = mode == .modal || mode == .banner ? try step["autoDismiss"].map { try duration($0, 3...600) } : nil
            if closesAfter != nil, !questions.isEmpty { throw invalid }
            // An answer on choosing stands for the step's submit: never beside another question.
            // One asked in several tabs is one question.
            if Set(questions.map(\.questionId)).count > 1, questions.contains(where: { if case .choice(let picker) = $0 { return picker.submitOnChoose } else { return false } }) {
                throw invalid
            }
            let next = try step["next"].map { try id($0) }
            if let next { stepTargets.append(next) }
            var target: InAppMessage.Target?
            if let aim = step["target"] {
                // Only a tooltip points at an element.
                guard mode == .tooltip else { throw invalid }
                let json = try object(aim)
                target = InAppMessage.Target(
                    elementId: try id(json["elementId"]),
                    position: try choice(json["position"], ["auto", "top", "bottom", "start", "end"], "auto")
                )
            }
            var screens: [ScreenRule]?
            if let pages = step["pageRules"] {
                let json = try object(pages)
                // A step's pages only include, at least one, though maybe none for iOS.
                guard json["exclude"] == nil else { throw invalid }
                _ = try array(json["include"], 1...20)
                screens = try rules(json["include"])
            }
            steps.append(InAppMessage.Step(id: try id(step["id"]), root: root, next: next, target: target, screens: screens, autoDismiss: closesAfter))
        }
        let stepIds = steps.map(\.id)
        guard Set(stepIds).count == stepIds.count, stepTargets.allSatisfy(stepIds.contains) else { throw invalid }
        // Only a choice of one is passed on: never what a contact types (correction 25). A
        // question the message doesn't have adds nothing.
        guard passedAnswers.allSatisfy({ id in
            questionUses[id]?.allSatisfy { $0.choice?.multiple == false } ?? true
        }) else { throw invalid }

        let animation = try json["animation"].map(object) ?? [:]
        let motions = ["none", "fade", "slide", "scale"]
        let enter = try choice(animation["enter"], motions, "fade")
        var screens: ScreenRules?
        if let pageRules = json["pageRules"] {
            let rules = try object(pageRules)
            screens = ScreenRules(include: try self.rules(rules["include"]), exclude: try self.rules(rules["exclude"]))
            // `domains` are web host names, unused in an app, but checked as the server does.
            if let domains = rules["domains"] {
                guard try array(domains, 1...20).allSatisfy({ isHostName(try string($0, 1...253)) }) else { throw invalid }
            }
        }
        return InAppMessage(
            messageId: try id(json["messageId"]),
            dispatchId: try id(json["dispatchId"]),
            revision: try integer(json["revision"], 1...Int.max),
            priority: try integer(json["priority"], 0...Int.max),
            expiresAt: expiresAt,
            language: try languageTag(json["language"]),
            rightToLeft: try choice(json["direction"], ["ltr", "rtl"], "ltr") == "rtl",
            display: shown,
            theme: theme,
            steps: steps,
            screens: screens,
            trigger: trigger,
            enter: InAppMessage.Motion(rawValue: enter) ?? .fade,
            exit: InAppMessage.Motion(rawValue: try choice(animation["exit"], motions, enter)) ?? .fade,
            stepMotion: InAppMessage.Motion(rawValue: try choice(animation["step"], ["none", "fade", "slide"], "none")) ?? .none,
            progress: InAppMessage.Progress(rawValue: try choice(json["progress"], ["none", "dots", "text"], "none")) ?? .none,
            pushPrimer: json["pushPrimer"] == .bool(true),
            extras: try extras(json["extras"])
        )
    }

    fileprivate func theme(_ json: [String: JSONValue]) throws -> InAppTheme {
        var colors: [String: InAppTheme.Pair] = [:]
        for (name, value) in try object(json["colors"]) {
            let pair = try object(value)
            guard isColorName(name), let light = RGBA(hex: try string(pair["light"])), let dark = RGBA(hex: try string(pair["dark"])) else {
                throw invalid
            }
            colors[name] = InAppTheme.Pair(light: light, dark: dark)
        }
        // The four it needs, and at most 34 (format 16).
        guard ["background", "text", "accent", "buttonText"].allSatisfy({ colors[$0] != nil }), colors.count <= 34 else { throw invalid }
        if colors["error"] == nil {
            colors["error"] = InAppTheme.Pair(light: RGBA(hex: "#B42318")!, dark: RGBA(hex: "#FDA29B")!)
        }
        return InAppTheme(
            colors: colors,
            fontFamily: try optionalString(json["fontFamily"], 0...100),
            baseFontSize: try optionalInteger(json["baseFontSize"], 14...18) ?? 16,
            borderRadius: try optionalInteger(json["borderRadius"], 0...64) ?? 8
        )
    }

    /// The rules for iOS or any platform. One for another is left out, whatever it holds: an
    /// `include` with only those is then empty, and names no screen.
    private func rules(_ value: JSONValue?) throws -> [ScreenRule]? {
        guard let value else { return nil }
        return try array(value, 0...20).compactMap { item in
            let rule = try object(item)
            guard ["ios", "any"].contains(try string(rule["platform"])) else { return nil }
            guard let match = try known(rule["match"], ["wildcard", "regex"], "wildcard") else {
                throw RejectedMessage(feature: "page rule match")
            }
            guard let read = ScreenRule(
                value: try string(rule["value"], 1...500),
                regex: match == "regex"
            ) else { throw invalid }
            return read
        }
    }

    private func eventTrigger(_ value: JSONValue) throws -> Trigger {
        let json = try object(value)
        let rules = try json["where"].map { try array($0, 1...5) } ?? []
        return Trigger(
            event: try string(json["event"], 1...100),
            rules: try rules.map { item in
                let rule = try object(item)
                let op = try string(rule["operator"])
                guard let parsed = Trigger.Rule.Operator(rawValue: op) else { throw RejectedMessage(feature: op) }
                guard let value = rule["value"], value.isScalar else { throw invalid }
                if parsed != .equals, value.doubleValue == nil { throw invalid }
                return Trigger.Rule(property: try string(rule["property"], 1...100), operator: parsed, value: value)
            }
        )
    }

    private func extras(_ value: JSONValue?) throws -> [String: String] {
        guard let value else { return [:] }
        let json = try object(value)
        guard json.count <= 20 else { throw invalid }
        var extras: [String: String] = [:]
        for (key, word) in json {
            guard (1...64).contains(key.utf16.count) else { throw invalid }
            extras[key] = try string(word, 0...1000)
        }
        return extras
    }

    // MARK: Components

    /// A component, or its fallback if this SDK can't draw it, which may fall back too.
    mutating func resolve(_ value: JSONValue?, depth: Int) throws -> Component {
        let json = try object(value)
        do {
            return try component(json, depth: depth)
        } catch let unknown as UnknownFeature {
            guard let fallback = json["fallback"] else { throw RejectedMessage(feature: unknown.feature) }
            return try resolve(fallback, depth: depth)
        }
    }

    private mutating func component(_ json: [String: JSONValue], depth: Int) throws -> Component {
        components += 1
        guard depth <= Self.maxDepth, components <= Self.maxComponents else { throw invalid }
        let type = try string(json["type"])
        let componentId = try json["id"].map { try id($0) }
        // Actions need an id on their component (format 6.1).
        func withActions(_ value: JSONValue?) throws -> [Action]? {
            let list = try actions(value)
            if list != nil, componentId == nil { throw invalid }
            return list
        }
        func spans() throws -> [Span]? {
            guard let value = json["spans"] else { return nil }
            return try array(value, 1...20).map { item in
                let span = try object(item)
                return Span(
                    text: try string(span["text"], 1...1000),
                    bold: span["bold"] == .bool(true),
                    italic: span["italic"] == .bool(true),
                    textColor: try colorValue(span["textColor"]),
                    actions: try withActions(span["actions"])
                )
            }
        }
        func children(_ count: ClosedRange<Int>) throws -> [Component] {
            try array(json["children"], count).map { try resolve($0, depth: depth + 1) }
        }
        let kind: Component.Kind
        switch type {
        case "row", "column":
            let list = try withActions(json["actions"])
            let container = Container(
                children: try children(0...30),
                gap: try optionalInteger(json["gap"], 0...64) ?? 0,
                align: Container.Align(rawValue: try choice(json["align"], ["start", "center", "end", "stretch"], "stretch")) ?? .stretch,
                justify: Container.Justify(rawValue: try choice(json["justify"], ["start", "center", "end", "spaceBetween"], "start")) ?? .start,
                width: try size(json["width"]) ?? .fill,
                height: try size(json["height"]) ?? .fit,
                box: try box(json),
                actions: list,
                // Required with actions.
                label: list != nil ? try string(json["label"], 1...200) : try optionalString(json["label"], 0...200)
            )
            if list != nil, container.children.flatMap(\.all).contains(where: \.isInteractive) { throw invalid }
            // Only a row scrolls (format 6.16).
            let scrollable = json["scrollable"] == .bool(true)
            if scrollable, type == "column" { throw invalid }
            var built = container
            built.scrollable = scrollable
            built.asksToFill = json["width"] == .string("fill")
            kind = type == "row" ? .row(built) : .column(built)
        case "stack":
            kind = .stack(Stack(
                children: try children(1...5),
                align: try choice(json["align"], ["topStart", "top", "topEnd", "start", "center", "end", "bottomStart", "bottom", "bottomEnd"], "topStart"),
                box: try box(json)
            ))
        case "text":
            let spans = try spans()
            let text = try optionalString(json["text"], 0...2000)
            // Exactly one of text and spans.
            guard (text == nil) != (spans == nil) else { throw invalid }
            kind = .text(TextComponent(
                text: text, spans: spans,
                variant: TextComponent.Variant(rawValue: try choice(json["variant"], ["title", "heading", "body", "caption"], "body")) ?? .body,
                style: try textStyle(json, maxFontSize: 72),
                align: try textAlign(json["align"]) ?? .start,
                maxLines: try optionalInteger(json["maxLines"], 1...20)
            ))
        case "image":
            images += 1
            guard images <= Self.maxImages else { throw invalid }
            let alt = try optionalString(json["alt"], 0...250)
            let decorative = json["decorative"] == .bool(true)
            // Exactly one of alt and decorative, and a decorative image has no actions.
            guard (alt == nil) == decorative else { throw invalid }
            let list = try withActions(json["actions"])
            if decorative, list != nil { throw invalid }
            kind = .image(ImageComponent(
                src: try https(json["src"]),
                darkSrc: try json["darkSrc"].map(https),
                width: try integer(json["width"], 1...4096),
                height: try integer(json["height"], 1...4096),
                displayWidth: try size(json["displayWidth"]) ?? .fill,
                displayHeight: try optionalInteger(json["displayHeight"], 1...1000),
                cover: try choice(json["fit"], ["cover", "contain"], "cover") == "cover",
                align: try textAlign(json["align"]),
                borderRadius: try optionalInteger(json["borderRadius"], 0...999),
                borderColor: try colorValue(json["borderColor"]),
                effects: try effects(json),
                tintColor: try colorValue(json["tintColor"]),
                alt: alt,
                actions: list
            ))
        case "divider":
            kind = .divider(Divider(
                color: try colorValue(json["color"]),
                thickness: try optionalInteger(json["thickness"], 1...8) ?? 1,
                width: try size(json["width"]) ?? .fill,
                align: try textAlign(json["align"]) ?? .start
            ))
        case "list":
            kind = .list(ListComponent(
                numbered: try choice(json["style"], ["bulleted", "numbered"], "bulleted") == "numbered",
                items: try array(json["items"], 1...50).map { try string($0, 1...500) },
                style: try textStyle(json, maxFontSize: 72)
            ))
        case "spacer":
            kind = .spacer(height: try integer(json["height"], 1...200))
        case "progress":
            // Numbers: the server fills tags at send, so text is refused (format 6.17).
            func number(_ value: JSONValue?) throws -> Double {
                if case .string? = value { throw invalid }
                guard let number = value?.doubleValue, number.isFinite else { throw invalid }
                return number
            }
            let value = try number(json["value"])
            let max = try number(json["max"])
            guard value >= 0, max > 0 else { throw invalid }
            kind = .progress(Progress(
                value: value, max: max,
                label: try string(json["label"], 1...200),
                color: try colorValue(json["color"]),
                trackColor: try colorValue(json["trackColor"]),
                fullColor: try colorValue(json["fullColor"]),
                height: try optionalInteger(json["height"], 4...24) ?? 8
            ))
        case "tabs":
            let index = tabsCount
            tabsCount += 1
            kind = .tabs(Tabs(index: index, tabs: try array(json["tabs"], 2...4).enumerated().map { panel, item in
                panels.append(Panel(tabs: index, index: panel))
                defer { panels.removeLast() }
                let tab = try object(item)
                return Tabs.Tab(
                    label: try string(tab["label"], 1...40),
                    children: try array(tab["children"], 0...30).map { try resolve($0, depth: depth + 1) }
                )
            }))
        case "countdown":
            guard let endsAt = parseServerTime(try string(json["endsAt"], 1...40)) else { throw invalid }
            guard let atZero = try known(json["atZero"], ["hide", "dismiss"], "hide") else {
                throw UnknownFeature(feature: "countdown atZero")
            }
            let labels = try object(json["labels"])
            var named: [Countdown.Unit: String] = [:]
            for unit in Countdown.Unit.allCases { named[unit] = try string(labels[unit.rawValue], 1...30) }
            let units = try json["units"].map { try array($0, 1...4).map { try choice($0, Countdown.Unit.allCases.map(\.rawValue), "seconds") } }
            kind = .countdown(Countdown(
                endsAt: endsAt,
                units: Countdown.Unit.allCases.filter { units?.contains($0.rawValue) ?? true },
                labels: named,
                dismissAtZero: atZero == "dismiss",
                align: try textAlign(json["align"]) ?? .start,
                style: try textStyle(json, maxFontSize: 72)
            ))
        case "video":
            videos += 1
            guard videos <= Self.maxVideos else { throw invalid }
            let source = try videoSource(try https(json["src"]))
            let autoplay = json["autoplay"] == .bool(true)
            let loop = json["loop"] == .bool(true)
            guard componentId != nil else { throw invalid }
            if case .file = source {} else if autoplay || loop { throw invalid }
            kind = .video(Video(
                source: source,
                poster: try https(json["poster"]),
                label: try string(json["label"], 1...250),
                width: try integer(json["width"], 1...4096),
                height: try integer(json["height"], 1...4096),
                displayWidth: try size(json["displayWidth"]) ?? .fill,
                borderRadius: try optionalInteger(json["borderRadius"], 0...999),
                autoplay: autoplay, loop: loop
            ))
        case "button":
            guard let list = try withActions(json["actions"]) else { throw invalid }
            kind = .button(ButtonComponent(
                text: try string(json["text"], 1...60),
                actions: list,
                variant: ButtonComponent.Variant(rawValue: try choice(json["variant"], ["primary", "secondary", "link"], "primary")) ?? .primary,
                borderRadius: try optionalInteger(json["borderRadius"], 0...999),
                width: try size(json["width"]) ?? .fit,
                backgroundColor: try colorValue(json["backgroundColor"]),
                borderColor: try colorValue(json["borderColor"]),
                padding: try json["padding"].map(padding),
                style: try textStyle(json, maxFontSize: 32),
                effects: try effects(json)
            ))
        case "choicePicker":
            kind = .choicePicker(try choicePicker(json))
        case "textField":
            kind = .textField(try textField(json))
        case "checkbox":
            let spans = try spans()
            // Links only, such as to a privacy policy: a tap there never ticks the box.
            if spans?.contains(where: { $0.actions?.contains(where: { if case .openUrl = $0 { return false } else { return true } }) ?? false }) == true {
                throw invalid
            }
            kind = .checkbox(Checkbox(info: try questionInfo(json, maxFontSize: 32), spans: spans))
        case "html":
            // Only where the app allows custom HTML; elsewhere the message isn't shown at
            // all, fallback or not.
            guard allowed.html else { throw RejectedMessage(feature: "html") }
            guard componentId != nil else { throw invalid }
            kind = .html(HTMLComponent(
                html: try string(json["html"], 1...60_000),
                title: try string(json["title"], 1...200),
                height: try optionalInteger(json["height"], 1...2000)
            ))
        default:
            throw UnknownFeature(feature: type)
        }
        return Component(id: componentId, kind: kind)
    }

    /// Notes a use of `questionId`, and gives the key its entry is kept under. An id is used
    /// once, except by choices in different tabs of one block, each with values of its own:
    /// one question, answered by the tab showing (correction 25).
    private mutating func use(_ questionId: String, choice: QuestionUse.Choice? = nil) throws -> String {
        let uses = questionUses[questionId] ?? []
        for use in uses {
            // Where the two part ways: in two panels of the same tabs.
            guard let choice, let other = use.choice,
                  let (mine, theirs) = zip(panels, use.panels).first(where: { $0 != $1 }), mine.tabs == theirs.tabs,
                  !choice.values.contains(where: other.values.contains) else { throw invalid }
        }
        questionUses[questionId] = uses + [QuestionUse(panels: panels, choice: choice)]
        // No question's id has a "#".
        return uses.isEmpty ? questionId : "\(questionId)#\(uses.count)"
    }

    private mutating func questionInfo(_ json: [String: JSONValue], maxFontSize: Int, choice: QuestionUse.Choice? = nil) throws -> QuestionInfo {
        let questionId = try id(json["questionId"])
        return QuestionInfo(
            questionId: questionId,
            key: try use(questionId, choice: choice),
            label: try string(json["label"], 1...300),
            showLabel: json["showLabel"] == .bool(true),
            required: json["required"] == .bool(true),
            requiredMessage: try optionalString(json["requiredMessage"], 0...200),
            style: try textStyle(json, maxFontSize: maxFontSize)
        )
    }

    private mutating func choicePicker(_ json: [String: JSONValue]) throws -> ChoicePicker {
        let styleName = try choice(json["displayStyle"], ["list", "chips", "stars", "scale", "dropdown", "emoji"], "list")
        let style = ChoicePicker.Style(rawValue: styleName) ?? .list
        // Options in a fixed order: never shuffled, and no "Other".
        let ordered = [.stars, .scale, .emoji].contains(style)
        let options = try array(json["options"], 2...(style == .dropdown ? 250 : 20)).map { item -> ChoicePicker.Option in
            let option = try object(item)
            let value: OptionValue
            switch option["value"] {
            case .string?: value = .string(try string(option["value"], 1...100))
            case let number?:
                guard let whole = number.intValue else { throw invalid }
                value = .int(Int64(whole))
            case nil: throw invalid
            }
            var other: ChoicePicker.OtherOption?
            if let text = option["text"] {
                let json = try object(text)
                other = ChoicePicker.OtherOption(
                    questionId: try id(json["questionId"]),
                    placeholder: try optionalString(json["placeholder"], 0...100),
                    maxLength: try optionalInteger(json["maxLength"], 1...1000) ?? 1000
                )
            }
            return ChoicePicker.Option(
                value: value, label: try string(option["label"], 1...100), other: other,
                detail: try optionalString(option["detail"], 0...60)
            )
        }
        // At most one "Other", never among faces, stars or numbers, its id unused.
        let others = options.compactMap(\.other?.questionId)
        if others.count > 1 || (!others.isEmpty && ordered) { throw invalid }
        for other in others { _ = try use(other) }
        let values = options.map(\.value)
        let multiple = json["multiple"] == .bool(true)
        let minSelections = try optionalInteger(json["minSelections"], 1...20)
        let maxSelections = try optionalInteger(json["maxSelections"], 1...20)
        let limits = minSelections != nil || maxSelections != nil
        let atMost = maxSelections ?? options.count
        let ascending = zip(values, values.dropFirst()).allSatisfy { pair in
            if case .int(let first) = pair.0, case .int(let second) = pair.1 { return first < second }
            return false
        } && values.allSatisfy { if case .int = $0 { return true } else { return false } }
        if Set(values).count != values.count
            || (multiple && style != .list && style != .chips)
            || (style == .emoji && options.count != 3 && options.count != 5)
            || (limits && !multiple)
            || (minSelections ?? 1) > atMost
            || atMost > options.count
            || ((style == .stars || style == .scale) && !ascending) {
            throw invalid
        }
        return ChoicePicker(
            info: try questionInfo(json, maxFontSize: 32, choice: QuestionUse.Choice(values: values, multiple: multiple)),
            options: options,
            style: style,
            placeholder: try optionalString(json["placeholder"], 0...100),
            multiple: multiple,
            shuffle: json["shuffleOptions"] == .bool(true) && !ordered,
            minSelections: minSelections ?? 1,
            maxSelections: atMost,
            invalidMessage: try optionalString(json["invalidMessage"], 0...200),
            minLabel: style == .scale ? try optionalString(json["minLabel"], 0...40) : nil,
            maxLabel: style == .scale ? try optionalString(json["maxLabel"], 0...40) : nil,
            submitOnChoose: json["submitOnChoose"] == .bool(true) && !multiple
        )
    }

    private mutating func textField(_ json: [String: JSONValue]) throws -> TextField {
        let inputType = TextField.InputType(rawValue: try choice(json["inputType"], ["text", "email", "phone", "number"], "text")) ?? .text
        let isText = inputType == .text
        let isNumber = inputType == .number
        func limit(_ value: JSONValue?) throws -> Double? {
            guard let value else { return nil }
            guard let number = value.doubleValue else { throw invalid }
            return number
        }
        let minValue = try limit(json["minValue"])
        let maxValue = try limit(json["maxValue"])
        let lines = try optionalInteger(json["lines"], 1...6) ?? 1
        // Only for a phone number, with the countries Kirora lists.
        var countries: [TextField.Country]?
        if json["countryPicker"] == .bool(true) {
            countries = try array(json["countries"], 1...300).map { pair in
                guard case .array(let parts) = pair, parts.count == 2,
                      let letters = parts[0].stringValue, letters.count == 2, letters.allSatisfy({ $0.isASCII && $0.isUppercase }),
                      let code = parts[1].stringValue, (1...4).contains(code.count), code.allSatisfy(\.isASCIIDigit)
                else { throw invalid }
                return TextField.Country(letters: letters, code: code)
            }
        }
        let defaultCountry = try json["defaultCountry"].map { try string($0, 2...2) }
        if (countries != nil && inputType != .phone)
            || (defaultCountry != nil && !(countries?.contains { $0.letters == defaultCountry } ?? false)) {
            throw invalid
        }
        // One this SDK doesn't know is left out; a known one suits the answer.
        let kinds: [String: TextField.InputType] = ["email": .email, "tel": .phone, "given-name": .text, "family-name": .text]
        let autocomplete = json["autocomplete"]?.stringValue.flatMap { kinds[$0] != nil ? $0 : nil }
        if let autocomplete, kinds[autocomplete] != inputType { throw invalid }
        if (!isText && (lines > 1 || json["maxLength"] != nil))
            || (!isNumber && (minValue != nil || maxValue != nil || json["decimalPlaces"] != nil))
            || (minValue ?? -.infinity) > (maxValue ?? .infinity) {
            throw invalid
        }
        return TextField(
            info: try questionInfo(json, maxFontSize: 32),
            inputType: inputType,
            placeholder: try optionalString(json["placeholder"], 0...100),
            lines: lines,
            maxLength: try optionalInteger(json["maxLength"], 1...1000) ?? 500,
            minValue: minValue,
            maxValue: maxValue,
            decimalPlaces: try optionalInteger(json["decimalPlaces"], 0...4) ?? 0,
            invalidMessage: try optionalString(json["invalidMessage"], 0...200),
            autocomplete: autocomplete,
            minLength: isText ? try optionalInteger(json["minLength"], 1...1000) : nil,
            countries: countries,
            defaultCountry: defaultCountry
        )
    }

    /// A YouTube or Vimeo address plays in that service's player; any other is an MP4 file
    /// (format 6.11).
    private func videoSource(_ url: URL) throws -> Video.Source {
        var host = url.host?.lowercased() ?? ""
        for prefix in ["www.", "m."] where host.hasPrefix(prefix) { host.removeFirst(prefix.count) }
        let path = url.path
        var youtube: String?
        if host == "youtu.be" {
            youtube = String(path.dropFirst())
        } else if host == "youtube.com" || host == "youtube-nocookie.com" {
            youtube = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "v" }?.value
            if youtube == nil {
                let parts = path.split(separator: "/")
                if parts.count >= 2, parts[0] == "embed" || parts[0] == "shorts" { youtube = String(parts[1]) }
            }
        }
        if let youtube {
            guard (1...64).contains(youtube.count), youtube.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else {
                throw invalid
            }
            return .youtube(youtube)
        }
        if host == "vimeo.com" || host == "player.vimeo.com" {
            let parts = path.split(separator: "/")
            guard let index = parts.firstIndex(where: { $0.count <= 20 && $0.allSatisfy(\.isASCIIDigit) }) else { throw invalid }
            // `vimeo.com/ID/HASH`, or `?h=HASH`.
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "h" }?.value
            let hash = query ?? parts.dropFirst(index + 1).first.map(String.init)
            let safe = hash.flatMap { hash in
                (1...64).contains(hash.count) && hash.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } ? hash : nil
            }
            return .vimeo(String(parts[index]), hash: safe)
        }
        return .file(url)
    }

    // MARK: Actions and conditions

    private mutating func actions(_ value: JSONValue?) throws -> [Action]? {
        guard let value else { return nil }
        return try array(value, 1...5).map { item in
            let action = try object(item)
            let type = try string(action["type"])
            switch type {
            case "openUrl":
                let url = try string(action["url"], 1...2048)
                guard let raw = action["answerParameters"] else { return .openUrl(url) }
                guard let answers = AnswerParameter.list(raw) else { throw invalid }
                passedAnswers += answers.map(\.questionId)
                return .openUrl(url, answers: answers)
            case "dismiss": return .dismiss
            case "back": return .back
            case "submit": return .submit
            case "requestReview": return .requestReview
            case "complete": return .complete
            case "track":
                var properties: [String: JSONValue] = [:]
                if let raw = action["properties"] { properties = try object(raw) }
                return .track(name: try string(action["name"], 1...100), properties: properties)
            case "goToStep":
                let stepId = try id(action["stepId"])
                let branches = try action["branches"].map {
                    try array($0, 0...5).map { item -> Action.Branch in
                        let branch = try object(item)
                        return Action.Branch(when: try condition(branch["when"]), stepId: try id(branch["stepId"]))
                    }
                } ?? []
                stepTargets.append(stepId)
                stepTargets += branches.map(\.stepId)
                return .goToStep(stepId: stepId, branches: branches)
            case "requestPushPermission":
                // Without push set up, an action this SDK doesn't recognise (format 9.7).
                guard allowed.push else { throw UnknownFeature(feature: type) }
                return .requestPushPermission(marketingConsent: action["marketingConsent"] == .bool(true))
            case "setAttribute":
                guard action["value"]?.isScalar == true else { throw invalid }
                _ = try string(action["name"], 1...100)
                return .setAttribute
            case "copyText":
                return .copyText(try string(action["text"], 1...200))
            case "snooze":
                return .snooze(try duration(action["for"], 3600...(30 * 86400)))
            case "showMessage":
                // Kirora reads which message from its own copy: the SDK names nothing.
                _ = try string(action["templateId"], 36...36)
                if let mode = action["mode"] { _ = try string(mode) }
                return .showMessage
            case "performAction":
                let valueQuestionId = try action["valueQuestionId"].map { try id($0) }
                if let valueQuestionId { passedAnswers.append(valueQuestionId) }
                return .performAction(
                    action: try string(action["action"], 1...100),
                    value: try optionalString(action["value"], 0...1000),
                    valueQuestionId: valueQuestionId
                )
            default:
                throw UnknownFeature(feature: type)
            }
        }
    }

    private func condition(_ value: JSONValue?, inGroup: Bool = false) throws -> Condition {
        let json = try object(value)
        for key in ["all", "any"] {
            guard let list = json[key] else { continue }
            guard !inGroup, json.count == 1 else { throw invalid }
            let parts = try array(list, 2...5).map { try condition($0, inGroup: true) }
            return key == "all" ? .all(parts) : .any(parts)
        }
        // A group from a later minor version: one other word, holding conditions.
        if json.count == 1, let group = json.first, group.key != "operator" {
            switch group.value {
            case .array, .object: throw UnknownFeature(feature: group.key)
            default: break
            }
        }
        let name = try string(json["operator"])
        // An operator from a later minor version (format 13.3).
        guard let op = Condition.Operator(rawValue: name) else { throw UnknownFeature(feature: name) }
        let compared = json["value"]
        if op == .exists ? compared != nil : !(compared?.isScalar ?? false) { throw invalid }
        return .single(questionId: try id(json["questionId"]), operator: op, value: compared)
    }

    // MARK: Styling

    private func box(_ json: [String: JSONValue]) throws -> Box {
        Box(
            padding: try json["padding"].map(padding) ?? .zero,
            backgroundColor: try colorValue(json["backgroundColor"]),
            gradient: try gradient(json["backgroundGradient"]),
            borderColor: try colorValue(json["borderColor"]),
            borderRadius: try optionalInteger(json["borderRadius"], 0...999) ?? 0,
            effects: try effects(json)
        )
    }

    private func effects(_ json: [String: JSONValue]) throws -> Effects {
        Effects(
            borderWidth: try optionalInteger(json["borderWidth"], 0...8),
            dashed: try choice(json["borderStyle"], ["solid", "dashed"], "solid") == "dashed",
            shadow: Shadow(rawValue: try choice(json["shadow"], ["none", "small", "medium", "large"], "none")) ?? .none,
            opacity: try optionalNumber(json["opacity"], 0...1)
        )
    }

    private func textStyle(_ json: [String: JSONValue], maxFontSize: Int) throws -> TextStyle {
        let decoration = try json["textDecoration"].map { try choice($0, ["none", "underline", "lineThrough"], "none") }
        return TextStyle(
            textColor: try colorValue(json["textColor"]),
            fontFamily: try optionalString(json["fontFamily"], 0...100),
            fontSize: try optionalInteger(json["fontSize"], 12...maxFontSize),
            fontWeight: try json["fontWeight"].map { FontWeight(rawValue: try choice($0, ["regular", "medium", "semibold", "bold"], "regular")) ?? .regular },
            lineHeight: try optionalNumber(json["lineHeight"], 1...3),
            letterSpacing: try optionalInteger(json["letterSpacing"], -2...20),
            uppercase: try json["textTransform"].map { try choice($0, ["none", "uppercase"], "none") == "uppercase" },
            underline: decoration.map { $0 == "underline" },
            lineThrough: decoration.map { $0 == "lineThrough" }
        )
    }

    private func gradient(_ value: JSONValue?) throws -> Gradient? {
        guard let value else { return nil }
        let json = try object(value)
        // A kind of gradient from a later minor version: the plain colour under it shows.
        guard json["type"] == .string("linear") else { return nil }
        let stops = try array(json["stops"], 2...5).map { item -> (color: ColorValue, at: Int) in
            let stop = try object(item)
            guard let color = try colorValue(stop["color"]) else { throw invalid }
            return (color, try integer(stop["at"], 0...100))
        }
        return Gradient(angle: try integer(json["angle"], 0...359), stops: stops)
    }

    private func padding(_ value: JSONValue) throws -> Insets {
        if case .array(let sides) = value {
            guard sides.count == 4 else { throw invalid }
            let values = try sides.map { try integer($0, 0...64) }
            return Insets(top: values[0], end: values[1], bottom: values[2], start: values[3])
        }
        let all = try integer(value, 0...64)
        return Insets(top: all, end: all, bottom: all, start: all)
    }

    private func overlay(_ color: JSONValue?, _ opacity: JSONValue?) throws -> RGBA? {
        if color == nil, opacity == nil { return nil }
        guard let base = RGBA(hex: try color.map { try string($0) } ?? "#000000") else { throw invalid }
        return base.with(alpha: try optionalNumber(opacity, 0...1) ?? 0.5)
    }

    private func colorValue(_ value: JSONValue?) throws -> ColorValue? {
        guard let value else { return nil }
        let text = try string(value)
        if text.hasPrefix("#") {
            guard let color = RGBA(hex: text) else { throw invalid }
            return .exact(color)
        }
        guard isColorName(text) else { throw invalid }
        return .named(text)
    }

    private func textAlign(_ value: JSONValue?) throws -> TextAlign? {
        guard let value else { return nil }
        return TextAlign(rawValue: try choice(value, ["start", "center", "end"], "start"))
    }

    // MARK: Primitives

    private var invalid: RejectedMessage { RejectedMessage() }

    private func object(_ value: JSONValue?) throws -> [String: JSONValue] {
        guard case .object(let object)? = value else { throw invalid }
        return object
    }

    private func array(_ value: JSONValue?, _ count: ClosedRange<Int>) throws -> [JSONValue] {
        guard case .array(let items)? = value, count.contains(items.count) else { throw invalid }
        return items
    }

    /// A language tag, such as `en` or `pt-BR` (BCP 47's shape): letters, digits and
    /// hyphens only, as it's written into an HTML document's `lang`.
    private func languageTag(_ value: JSONValue?) throws -> String {
        let tag = try string(value, 2...35)
        guard languageTagShape?.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)) != nil else { throw invalid }
        return tag
    }

    /// Its length counted as JavaScript and Kirora count it, in UTF-16 units.
    private func string(_ value: JSONValue?, _ length: ClosedRange<Int> = 0...Int.max) throws -> String {
        guard let text = formatText(value, length) else { throw invalid }
        return text
    }

    private func optionalString(_ value: JSONValue?, _ length: ClosedRange<Int>) throws -> String? {
        try value.map { try string($0, length) }
    }

    private func integer(_ value: JSONValue?, _ range: ClosedRange<Int>) throws -> Int {
        guard let number = value?.intValue, range.contains(number) else { throw invalid }
        return number
    }

    private func optionalInteger(_ value: JSONValue?, _ range: ClosedRange<Int>) throws -> Int? {
        try value.map { try integer($0, range) }
    }

    private func optionalNumber(_ value: JSONValue?, _ range: ClosedRange<Double>) throws -> Double? {
        guard let value else { return nil }
        guard let number = value.doubleValue, range.contains(number) else { throw invalid }
        return number
    }

    private func id(_ value: JSONValue?) throws -> String {
        guard let id = formatId(value) else { throw invalid }
        return id
    }

    /// An enumerated value with a default, for looks: an unknown one is the default
    /// (format 13.3).
    private func choice(_ value: JSONValue?, _ values: [String], _ fallback: String) throws -> String {
        try known(value, values, fallback) ?? fallback
    }

    /// An enumerated value with a default when it's missing, that decides where or when
    /// something shows, or what it does: nil for an unknown one, which is never guessed at.
    private func known(_ value: JSONValue?, _ values: [String], _ fallback: String) throws -> String? {
        guard let value else { return fallback }
        let text = try string(value)
        return values.contains(text) ? text : nil
    }

    private func size(_ value: JSONValue?) throws -> Size? {
        guard let value else { return nil }
        if value == .string("fit") { return .fit }
        if value == .string("fill") { return .fill }
        return .fixed(try integer(value, 1...1000))
    }

    private func https(_ value: JSONValue?) throws -> URL {
        guard let url = httpsAddress(value).flatMap(URL.init(string:)) else { throw invalid }
        return url
    }

    /// A duration object (`{ value, unit }`) in seconds, within `range`.
    private func duration(_ value: JSONValue?, _ range: ClosedRange<Double>) throws -> Double {
        let json = try object(value)
        let units: [String: Double] = ["seconds": 1, "minutes": 60, "hours": 3600, "days": 86400]
        guard let unit = units[try string(json["unit"])] else { throw invalid }
        let seconds = Double(try integer(json["value"], 0...Int.max)) * unit
        guard range.contains(seconds) else { throw invalid }
        return seconds
    }
}

/// A theme colour's name (format 2.3).
func isColorName(_ name: String) -> Bool {
    let bytes = Array(name.utf8)
    guard let first = bytes.first, (0x61...0x7A).contains(first), bytes.count <= 32 else { return false }
    return bytes.dropFirst().allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) }
}

private extension Component {
    /// It takes taps or entries itself, so it can't sit inside a tappable row or column
    /// (format 6.2).
    var isInteractive: Bool {
        switch kind {
        case .choicePicker, .textField, .checkbox, .video, .html, .button, .tabs: return true
        case .row(let container), .column(let container): return container.actions != nil
        case .image(let image): return image.actions != nil
        case .text(let text): return text.spans?.contains { $0.actions != nil } ?? false
        default: return false
        }
    }
}

extension JSONValue {
    /// A string, number or boolean.
    var isScalar: Bool {
        switch self {
        case .string, .int, .double, .bool: return true
        default: return false
        }
    }
}

extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

extension InAppTheme {
    /// A theme on its own, such as the inbox's default; nil when it isn't one.
    static func read(_ raw: JSONValue?) -> InAppTheme? {
        guard case .object(let json)? = raw else { return nil }
        let parser = MessageParser(allowed: InAppAllowed())
        return try? parser.theme(json)
    }
}

extension InAppMessage {
    /// Where step `stepId` is among the message's: as shown, and as VoiceOver reads it. Nil
    /// when the message has one step or shows no progress.
    func stepCount(_ stepId: String) -> (shown: String, spoken: String)? {
        guard steps.count > 1, progress != .none else { return nil }
        let index = (steps.firstIndex { $0.id == stepId } ?? 0) + 1
        let words = (isEnglish ? "Step " : "") + place(index, of: steps.count)
        guard progress == .dots else { return (words, words) }
        return ((1...steps.count).map { $0 == index ? "\u{25CF}" : "\u{25CB}" }.joined(separator: " "), words)
    }

    /// "2 of 3" in English, or only numbers, as the SDK has no words of the message's own.
    func place(_ index: Int, of count: Int) -> String {
        isEnglish ? "\(index) of \(count)" : "\(index) / \(count)"
    }

    private var isEnglish: Bool { language.lowercased().hasPrefix("en") }
}
