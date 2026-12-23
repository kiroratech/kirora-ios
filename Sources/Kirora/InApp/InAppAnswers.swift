import Foundation

/// What a control holds: the chosen values, the text, or whether the box is ticked. Kept
/// to draw the control again, apart from the answers that count (format 10.1).
enum Entry: Sendable, Equatable, Codable {
    case chosen([OptionValue])
    case text(String)
    case ticked(Bool)
}

/// What an entry comes to (format 10.1): an answer, nothing, or an entry that isn't valid.
enum Outcome: Sendable, Equatable {
    case answer(JSONValue)
    case empty
    case invalid
}

extension Question {
    /// The outcome of `entry`, reading numbers as `language` writes them. A phone field
    /// with a country picker reads its number with `country` before it.
    func outcome(_ entry: Entry?, language: String, country: TextField.Country? = nil) -> Outcome {
        switch self {
        case .checkbox:
            // A box on the path is always answered, ticked or not.
            if case .ticked(true)? = entry { return .answer(.bool(true)) }
            return .answer(.bool(false))
        case .choice(let picker):
            guard case .chosen(let chosen)? = entry, !chosen.isEmpty else { return .empty }
            if !picker.multiple { return .answer(chosen[0].json) }
            if chosen.count < picker.minSelections { return .invalid }
            // In option order, whatever order they were chosen in.
            return .answer(.array(picker.options.map(\.value).filter(chosen.contains).map(\.json)))
        case .text(let field):
            guard case .text(let typed)? = entry else { return .empty }
            let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { return .empty }
            switch field.inputType {
            case .text:
                // Counted as people see characters, so an emoji is one.
                return text.count < (field.minLength ?? 0) ? .invalid : .answer(.string(text))
            case .email:
                return isEmailAddress(text) ? .answer(.string(text)) : .invalid
            case .phone:
                // Checked as it's sent, with its country's code.
                let number = phoneNumber(text, country: field.countries == nil ? nil : country)
                let digits = number.hasPrefix("+") ? number.dropFirst() : Substring(number)
                guard (7...15).contains(digits.count), digits.allSatisfy(\.isASCIIDigit) else { return .invalid }
                return .answer(.string(number))
            case .number:
                guard let number = parseNumber(text, language: language) else { return .invalid }
                let decimals = number.split(separator: ".").dropFirst().first?.count ?? 0
                // Too long for a number (infinite) can't be sent: not an answer.
                guard let value = Double(number), value.isFinite, decimals <= field.decimalPlaces,
                      value >= (field.minValue ?? -.infinity), value <= (field.maxValue ?? .infinity)
                else { return .invalid }
                if decimals == 0, let whole = Int64(number) { return .answer(.int(whole)) }
                return .answer(.double(value))
            }
        }
    }

    /// The message shown for this question, or nil when it doesn't hold a step back: an
    /// entry that isn't valid, or a required one with nothing entered (format 10.2). Without
    /// the message's own words, English ones (format 6.1), as on the web.
    func problem(_ outcome: Outcome) -> String? {
        let info = self.info
        if outcome == .invalid {
            switch self {
            case .checkbox:
                return nil
            case .choice(let picker):
                return picker.invalidMessage ?? "Choose at least \(picker.minSelections) options"
            case .text(let field):
                if let message = field.invalidMessage { return message }
                switch field.inputType {
                case .text:
                    let count = field.minLength ?? 0
                    return "Enter at least \(count) \(count == 1 ? "character" : "characters")"
                case .email: return "Enter a valid email address"
                case .phone: return "Enter a valid phone number"
                case .number: return "Enter a valid number"
                }
            }
        }
        let missing: Bool
        switch (self, outcome) {
        case (_, .empty): missing = true
        case (.checkbox, .answer(.bool(false))): missing = true
        default: missing = false
        }
        guard info.required, missing else { return nil }
        if case .checkbox = self { return info.requiredMessage ?? "Tick this box to continue" }
        return info.requiredMessage ?? "Answer this question"
    }
}

/// The characters `encodeURIComponent` leaves as they are, so every SDK opens the same link.
private let unencoded = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")

/// `url` with `parameters` added after its own query and before its fragment, encoded as
/// UTF-8 (correction 25). The host and path never change.
func link(_ url: String, adding parameters: [(name: String, value: String)]) -> String {
    guard !parameters.isEmpty else { return url }
    let end = url.firstIndex(of: "#") ?? url.endIndex
    let link = url[..<end]
    let added = parameters.map { "\($0.name)=\($0.value.addingPercentEncoding(withAllowedCharacters: unencoded) ?? "")" }
    let joint = !link.contains("?") ? "?" : link.hasSuffix("?") || link.hasSuffix("&") ? "" : "&"
    return link + joint + added.joined(separator: "&") + url[end...]
}

/// Up to 254 characters, no white space, one @, and a domain of two or more parts.
func isEmailAddress(_ text: String) -> Bool {
    let parts = text.split(separator: "@", omittingEmptySubsequences: false)
    guard text.utf16.count <= 254, !text.contains(where: \.isWhitespace), parts.count == 2, !parts[0].isEmpty else {
        return false
    }
    let domain = parts[1].split(separator: ".", omittingEmptySubsequences: false)
    return domain.count >= 2 && domain.allSatisfy { !$0.isEmpty }
}

/// `text` with Arabic and Persian digits as 0 to 9, as those keyboards type them.
private func plainDigits(_ text: String) -> String {
    String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
        switch scalar.value {
        case 0x660...0x669, 0x6F0...0x6F9: return Unicode.Scalar(UInt8(0x30 + (scalar.value & 15)))
        default: return scalar
        }
    }))
}

/// A phone number as typed, with the country chosen beside it: the country's code goes
/// before it, without what is dialled only at home. With a + or 00 of its own, it's already
/// whole. Without a country, it's as typed, without spaces and punctuation, and Kirora reads
/// it in the workspace's country.
func phoneNumber(_ typed: String, country: TextField.Country?) -> String {
    let digits = plainDigits(typed).filter { !".()-".contains($0) && !$0.isWhitespace }
    guard let country, !digits.hasPrefix("+"), !digits.isEmpty else { return digits }
    if digits.hasPrefix("00") { return "+\(digits.dropFirst(2))" }
    return "+\(country.code)\(withoutHomePrefix(digits, in: country))"
}

/// `digits` without what is dialled only inside `country`, by the rule every SDK shares
/// ("Reading a typed phone number" in the interface).
private func withoutHomePrefix(_ digits: String, in country: TextField.Country) -> String {
    func without(_ prefix: String, whenLong count: Int? = nil) -> String {
        guard digits.hasPrefix(prefix), count == nil || digits.count == count else { return digits }
        return String(digits.dropFirst(prefix.count))
    }
    switch country.letters {
    // A first 0 is part of the number.
    case "IT", "SM", "VA", "BJ", "CG", "CI", "GA": return digits
    case "HU": return without("06")
    case "RU", "KZ": return without("8", whenLong: 11)
    case "TM": return without("8", whenLong: 9)
    case "BY": return without("80", whenLong: 11)
    case "AR":
        let national = without("0")
        guard national.count == 12 else { return national }
        // A mobile's 15 after the area code is dialled only at home; from abroad, a 9 goes
        // before the area code instead.
        let afterArea = national.dropFirst(3)
        let area = national.hasPrefix("11") ? 2 : afterArea.hasPrefix("15") ? 3 : 4
        let rest = national.dropFirst(area)
        return rest.hasPrefix("15") ? "9\(national.prefix(area))\(rest.dropFirst(2))" : national
    // The US, Canada and every other country whose code is 1.
    case _ where country.code == "1" && digits.count == 11 && digits.hasPrefix("1"): return without("1")
    default: return without("0")
    }
}

/// `text` as a plain decimal number such as `-1234.5`, read by `language`'s separators and
/// never the device's, so every SDK sends the same answer (format 6.9). The grouping one is
/// ignored where it can be grouping, so 25,000 is 25000 in English. A lone comma or dot that
/// can't be is the decimal one of another language, whose keyboard typed it: 3,5 is 3.5.
func parseNumber(_ text: String, language: String) -> String? {
    let formatter = NumberFormatter()
    formatter.locale = Locale(identifier: language)
    formatter.numberStyle = .decimal
    // An ordinary space for a space-like separator, as people type either.
    func plain(_ value: String) -> String { !value.isEmpty && value.allSatisfy(\.isWhitespace) ? " " : value }
    let group = plain(formatter.groupingSeparator ?? ","), decimal = plain(formatter.decimalSeparator ?? ".")
    var typed = String(plainDigits(text).map { $0.isWhitespace ? " " : $0 })
    if typed.hasPrefix("\u{2212}") { typed = "-" + typed.dropFirst() }
    let sign = typed.hasPrefix("-") ? "-" : ""
    typed.removeFirst(sign.count)

    var parts = typed.components(separatedBy: decimal)
    let groups = parts[0].components(separatedBy: group)
    if groups.count > 1, (1...3).contains(groups[0].count), groups.last?.count == 3,
       groups.dropFirst().allSatisfy({ (2...3).contains($0.count) }) {
        parts[0] = groups.joined()
    } else if parts.count == 1, typed.filter({ $0 == "," || $0 == "." }).count == 1 {
        parts = typed.components(separatedBy: CharacterSet(charactersIn: ",."))
    }
    guard parts.count <= 2, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCIIDigit) }) else { return nil }
    return sign + parts.joined(separator: ".")
}

extension Condition {
    /// Whether it holds for `answers`; any comparison with no answer is false (format 10.3).
    func holds(_ answers: [String: JSONValue]) -> Bool {
        switch self {
        case .all(let parts): return parts.allSatisfy { $0.holds(answers) }
        case .any(let parts): return parts.contains { $0.holds(answers) }
        case .single(let questionId, let op, let value):
            guard let answer = answers[questionId] else { return false }
            switch op {
            case .exists: return true
            case .equals: return value.map { sameValue(answer, $0) } ?? false
            case .lte, .gte:
                guard let left = answer.doubleValue, let right = value?.doubleValue else { return false }
                return op == .lte ? left <= right : left >= right
            case .contains:
                guard case .array(let items) = answer, let value else { return false }
                return items.contains { sameValue($0, value) }
            }
        }
    }
}

extension Trigger {
    /// Whether an event's `properties` meet every rule (format 4.5).
    func matches(_ properties: [String: JSONValue]) -> Bool {
        rules.allSatisfy { rule in
            guard let actual = properties[rule.property] else { return false }
            switch rule.operator {
            case .equals: return sameValue(actual, rule.value)
            case .lte, .gte:
                guard let left = actual.doubleValue, let right = rule.value.doubleValue else { return false }
                return rule.operator == .lte ? left <= right : left >= right
            }
        }
    }
}

/// The same type and value, as JavaScript's `===` reads JSON: 2 and 2.0 are one number.
func sameValue(_ one: JSONValue, _ other: JSONValue) -> Bool {
    if let left = one.doubleValue, let right = other.doubleValue { return left == right }
    return one == other
}

extension String {
    /// As much of its start as takes `room` UTF-16 units at most, no character split.
    func start(utf16 room: Int) -> String {
        var used = 0
        return String(prefix { character in
            used += character.utf16.count
            return used <= room
        })
    }
}
