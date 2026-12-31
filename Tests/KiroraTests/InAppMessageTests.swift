import CoreGraphics
import Foundation
import Testing
@testable import Kirora

/// A component's JSON.
private func component(_ type: String, _ fields: [String: JSONValue] = [:]) -> JSONValue {
    var json: [String: JSONValue] = ["type": .string(type)]
    json.merge(fields) { $1 }
    return .object(json)
}

private func text(_ words: String, id: String = "t") -> JSONValue {
    component("text", ["id": .string(id), "text": .string(words)])
}

private func button(_ id: String, _ actions: [JSONValue]) -> JSONValue {
    component("button", ["id": .string(id), "text": .string(id), "actions": .array(actions)])
}

private func action(_ type: String, _ fields: [String: JSONValue] = [:]) -> JSONValue {
    var json: [String: JSONValue] = ["type": .string(type)]
    json.merge(fields) { $1 }
    return .object(json)
}

private func column(_ children: [JSONValue]) -> JSONValue {
    component("column", ["children": .array(children)])
}

private func step(_ id: String, _ root: JSONValue, _ fields: [String: JSONValue] = [:]) -> JSONValue {
    var json: [String: JSONValue] = ["id": .string(id), "root": root]
    json.merge(fields) { $1 }
    return .object(json)
}

private func checked(_ raw: JSONValue, html: Bool = false, push: Bool = false) -> InAppCheckResult {
    InAppMessage.check(raw, allowed: InAppAllowed(html: html, push: push))
}

private func message(_ raw: JSONValue, html: Bool = false) throws -> InAppMessage {
    guard case .drawable(let message) = checked(raw, html: html) else {
        Issue.record("not drawable: \(checked(raw, html: html))")
        throw CancellationError()
    }
    return message
}

struct InAppMessageCheckTests {
    @Test func takesTheStartOfTextThatFitsWithoutSplittingACharacter() {
        #expect("abcdef".start(utf16: 4) == "abcd")
        #expect("ab\u{1F600}c".start(utf16: 3) == "ab")
        #expect("ab\u{1F600}c".start(utf16: 4) == "ab\u{1F600}")
        #expect("abc".start(utf16: 0) == "")
        #expect("abc".start(utf16: 9) == "abc")
    }

    @Test func readsADrawableMessage() throws {
        let raw = inAppDelivery("m1", root: column([
            text("Hello"), button("ok", [action("dismiss")]),
        ]), fields: ["extras": .object(["screen": .string("home")])])
        let shown = try message(raw)
        #expect(shown.display.mode == .modal)
        #expect(shown.display.closable)
        #expect(shown.steps.map(\.id) == ["s1"])
        #expect(shown.steps[0].root.all.count == 3)
        #expect(shown.extras == ["screen": "home"])
        // The error colour has its default when the theme leaves it out.
        #expect(shown.theme.colors["error"] != nil)
        // Only an inline message may be shown without its close control.
        #expect(try !message(inAppDelivery("m2", mode: "inline")).display.closable)
        #expect(try message(inAppDelivery("m3", mode: "inline", display: ["dismissible": .bool(true)])).display.closable)
    }

    @Test func readsSemiboldAndATintedImage() throws {
        let words = component("text", ["text": .string("Choose a plan"), "fontWeight": .string("semibold")])
        let icon = component("image", [
            "src": .string("https://cdn.example.com/gift.png"), "width": .int(144), "height": .int(144),
            "tintColor": .string("accent"), "decorative": .bool(true),
        ])
        guard case .drawable(let shown) = checked(inAppDelivery("m", root: column([words, icon]))),
              case .text(let text) = shown.steps[0].root.children[0].kind,
              case .image(let image) = shown.steps[0].root.children[1].kind else {
            Issue.record("not read")
            return
        }
        #expect(text.style.fontWeight == .semibold)
        #expect(image.tintColor == .named("accent"))
        let wrong = component("image", [
            "src": .string("https://cdn.example.com/gift.png"), "width": .int(1), "height": .int(1),
            "tintColor": .string("#12"), "decorative": .bool(true),
        ])
        #expect(checked(inAppDelivery("m", root: column([wrong]))) == .invalid)
    }

    @Test func aBoxOverTheAppKeepsItsLastButtonsInView() throws {
        func root(_ children: [JSONValue], fields: [String: JSONValue] = [:]) throws -> Component {
            var json: [String: JSONValue] = ["children": .array(children), "gap": .int(12), "padding": .array([.int(24), .int(16), .int(20), .int(16)])]
            json.merge(fields) { $1 }
            guard case .drawable(let shown) = checked(inAppDelivery("m", root: component("column", json))) else { throw CancellationError() }
            return shown.steps[0].root
        }
        let buttons = component("row", ["children": .array([button("no", [action("dismiss")]), button("yes", [action("submit")])])])
        let split = try #require(try root([text("Hi"), text("More"), button("go", [action("submit")]), buttons]).lastButtons)
        guard case .column(let rest) = split.rest.kind, case .column(let last) = split.buttons.kind else {
            Issue.record("not columns")
            return
        }
        #expect(rest.children.count == 2 && last.children.count == 2)
        // The gap above them, the root's padding around them.
        #expect(rest.box.padding.bottom == 0 && last.box.padding == Insets(top: 12, end: 16, bottom: 20, start: 16))
        // Nothing to split: no buttons at the end, or only buttons.
        #expect(try root([button("go", [action("submit")]), text("Hi")]).lastButtons == nil)
        #expect(try root([button("go", [action("submit")])]).lastButtons == nil)
        let gradient: JSONValue = .object(["type": .string("linear"), "angle": .int(180), "stops": .array([
            .object(["color": .string("accent"), "at": .int(0)]), .object(["color": .string("background"), "at": .int(100)]),
        ])])
        // The frame draws the fill behind both parts, and neither draws it again.
        let filled = try root([text("Hi"), button("go", [action("submit")])], fields: ["backgroundGradient": gradient, "backgroundColor": .string("#0B7050"), "borderRadius": .int(24), "shadow": .string("large")])
        #expect(filled.rootFill.gradient != nil && filled.rootFill.backgroundColor != nil && filled.rootFill.borderRadius == 24)
        #expect(filled.withoutFrame.rootFill == Box())
        guard case .column(let content) = filled.withoutFrame.kind else { throw CancellationError() }
        #expect(content.box.effects.shadow == .none)
        #expect(filled.withoutFrame.lastButtons != nil)
    }

    @Test func aThemeHoldsAtMost34Colours() {
        func theme(_ extra: Int) -> JSONValue {
            guard case .object(var json) = testTheme, case .object(var colors)? = json["colors"] else { return testTheme }
            let pair: JSONValue = .object(["light": .string("#123456"), "dark": .string("#654321")])
            var index = 0
            while colors.count < extra {
                colors["extra\(index)"] = pair
                index += 1
            }
            json["colors"] = .object(colors)
            return .object(json)
        }
        #expect(checked(inAppDelivery("m", fields: ["theme": theme(34)])) != .invalid)
        #expect(checked(inAppDelivery("m", fields: ["theme": theme(35)])) == .invalid)
    }

    @Test func readsLineThroughAndGivesTheRootsBorderToTheFrame() throws {
        let struck = component("text", ["text": .string("Was 20"), "textDecoration": .string("lineThrough")])
        var root = column([struck])
        if case .object(var json) = root {
            json["borderColor"] = .string("#2447D6")
            json["borderWidth"] = .int(2)
            json["borderStyle"] = .string("dashed")
            root = .object(json)
        }
        guard case .drawable(let shown) = checked(inAppDelivery("m", root: root)),
              case .text(let text) = shown.steps[0].root.children[0].kind else {
            Issue.record("not read")
            return
        }
        #expect(text.style.lineThrough == true && text.style.underline != true)
        // The frame takes all three; the content keeps none of them.
        let border = try #require(shown.steps[0].root.rootBorder)
        #expect(border.effects.borderWidth == 2 && border.effects.dashed && border.borderColor != nil)
        #expect(shown.steps[0].root.withoutFrame.rootBorder == nil)
    }

    @Test func readsProgressTabsScrollingRowsAndOptionDetails() throws {
        func progress(_ fields: [String: JSONValue]) -> InAppCheckResult {
            var json: [String: JSONValue] = ["value": .int(880), "max": .int(1000), "label": .string("Points")]
            json.merge(fields) { $1 }
            return checked(inAppDelivery("m", root: column([component("progress", json)])))
        }
        guard case .drawable(let shown) = progress([:]),
              case .progress(let bar) = shown.steps[0].root.children[0].kind else {
            Issue.record("progress not read")
            return
        }
        #expect(bar.value == 880)
        // The server sends numbers: a number in text is refused, as it refuses it.
        #expect(progress(["value": .string("880")]) == .invalid)
        #expect(bar.height == 8)
        #expect(!bar.isFull)
        guard case .drawable(let over) = progress(["value": .double(1250.5)]), case .progress(let full) = over.steps[0].root.children[0].kind else {
            Issue.record("over max not read")
            return
        }
        #expect(full.fraction == 1 && full.isFull)
        #expect(progress(["value": .int(-1)]) == .invalid)
        #expect(progress(["max": .int(0)]) == .invalid)
        #expect(progress(["height": .int(30)]) == .invalid)

        func tabs(_ count: Int, label: String = "Tab") -> InAppCheckResult {
            let panels = (0..<count).map { _ in JSONValue.object(["label": .string(label), "children": .array([text("Hi")])]) }
            return checked(inAppDelivery("m", root: column([component("tabs", ["tabs": .array(panels)])])))
        }
        #expect(tabs(1) == .invalid)
        #expect(tabs(5) == .invalid)
        #expect(tabs(2, label: String(repeating: "a", count: 41)) == .invalid)
        guard case .drawable = tabs(4) else {
            Issue.record("four tabs refused")
            return
        }

        // Only a row scrolls.
        #expect(checked(inAppDelivery("m", root: component("column", ["scrollable": .bool(true), "children": .array([text("Hi")])]))) == .invalid)
        guard case .drawable(let row) = checked(inAppDelivery("m", root: component("row", ["scrollable": .bool(true), "children": .array([text("Hi")])]))),
              case .row(let container) = row.steps[0].root.kind else {
            Issue.record("scrollable row not read")
            return
        }
        #expect(container.scrollable)

        func detail(_ words: String) -> InAppCheckResult {
            checked(inAppDelivery("m", root: column([component("choicePicker", [
                "questionId": .string("plan"), "label": .string("Plan"),
                "options": .array([
                    .object(["value": .string("plus"), "label": .string("Plus"), "detail": .string(words)]),
                    .object(["value": .string("pro"), "label": .string("Pro")]),
                ]),
            ])])))
        }
        #expect(detail(String(repeating: "a", count: 61)) == .invalid)
        guard case .drawable(let picked) = detail("$96 / year"), case .choicePicker(let picker) = picked.steps[0].root.children[0].kind else {
            Issue.record("detail not read")
            return
        }
        #expect(picker.options[0].detail == "$96 / year")
    }

    @Test func aThemeWithoutItsColoursIsInvalid() {
        var raw = inAppDelivery("m1")
        if case .object(var json) = raw {
            json["theme"] = .object(["colors": .object([:])])
            raw = .object(json)
        }
        #expect(checked(raw) == .invalid)
    }

    @Test func refusesWhatOnlyTheWebDraws() {
        #expect(checked(inAppDelivery("m1", mode: "banner", position: "bottomEnd")) == .unsupported("cornerBanner"))
        #expect(checked(inAppDelivery("m1", display: ["scrollPercent": .int(50)])) == .unsupported("scrollPercent"))
    }

    @Test func customHTMLNeedsTheAppsConsent() {
        let raw = inAppDelivery("m1", root: component("html", ["id": .string("h"), "html": .string("<p>Hi</p>"), "title": .string("Hi")]))
        #expect(checked(raw) == .unsupported("html"))
        if case .drawable = checked(raw, html: true) {} else { Issue.record("not drawable with allowCustomHtml") }
    }

    @Test func anUnknownComponentFallsBack() throws {
        let unknown = component("carousel", ["id": .string("c"), "fallback": text("Instead")])
        let message = try message(inAppDelivery("m1", root: column([unknown])))
        guard case .text(let shown) = message.steps[0].root.children[0].kind else {
            Issue.record("no fallback drawn")
            return
        }
        #expect(shown.text == "Instead")
        // Without a fallback, the message can't be drawn here.
        #expect(checked(inAppDelivery("m1", root: column([component("carousel")]))) == .unsupported("carousel"))
    }

    @Test func aPushPromptNeedsPush() {
        let ask = button("ask", [action("requestPushPermission")])
        #expect(checked(inAppDelivery("m1", root: ask)) == .unsupported("requestPushPermission"))
        if case .drawable = checked(inAppDelivery("m1", root: ask), push: true) {} else { Issue.record("not drawable with push") }
    }

    @Test func actionsNeedTheirComponentsId() {
        let raw = inAppDelivery("m1", root: component("button", ["text": .string("Go"), "actions": .array([action("dismiss")])]))
        #expect(checked(raw) == .invalid)
    }

    @Test func readsTheInboxSettings() throws {
        let look = try #require(InboxLook(.object([
            "settings": .object([
                "labels": .object([
                    "title": .object(["en": .string("Messages"), "fr": .string("Boîte")]),
                    "unreadCount": .object(["en": .string("{count} new")]),
                ]), "icon": .string("envelope"),
                "unreadIndicatorColor": .string("nope"), "showUnreadCount": .bool(false),
            ]),
            "theme": testTheme,
        ])))
        #expect(look.icon == "envelope")
        // A colour the theme doesn't have: the accent.
        #expect(look.unreadIndicatorColor == "accent")
        #expect(!look.showUnreadCount)
        #expect(InboxLook.words(.title, look, languages: ["fr-FR"]) == "Boîte")
        #expect(InboxLook.words(.title, look, languages: ["de", "fr"]) == "Boîte")
        // None of the app's languages: Kirora's English, not the SDK's.
        #expect(InboxLook.words(.title, look, languages: ["de"]) == "Messages")
        #expect(InboxLook.words(.offline, look, languages: ["de"]) == InboxLabel.offline.own)
        #expect(InboxLook.words(.title, nil, languages: ["fr"]) == "Inbox")
    }

    /// On a French phone, the inbox is in French only if the app is.
    @Test(arguments: [(nil, "Messages"), (["en"], "Messages"), (["en", "fr"], "Boîte")] as [([String]?, String)])
    func theInboxFollowsTheAppsLanguages(declared: [String]?, title: String) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).bundle")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var info: [String: Any] = ["CFBundleIdentifier": "test.app", "CFBundleDevelopmentRegion": "en"]
        info["CFBundleLocalizations"] = declared
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: folder.appendingPathComponent("Info.plist"))
        let app = try #require(Bundle(url: folder))
        let look = try #require(InboxLook(.object([
            "settings": .object(["labels": .object(["title": .object(["en": .string("Messages"), "fr": .string("Boîte")])])]),
            "theme": testTheme,
        ])))
        #expect(InboxLook.words(.title, look, languages: InboxLook.appLanguages(of: app, userLanguages: ["fr-FR", "en-US"])) == title)
    }

    @Test func checksTheAppsInboxThemeAndKeepsWhatsValid() {
        let theme = CheckedInboxTheme(KiroraInboxTheme(
            colors: [
                "accent": "#f60", "background": .init(light: "#FFFFFF", dark: "#000000ff"),
                "text": "red", "Bad": "#000000", "link": .init(light: "#123456", dark: "#12345"),
            ],
            fontFamily: "  Inter ", baseFontSize: 21, borderRadius: 64, mode: .dark
        ), log: Log(level: .none))
        // Three digits double up; a name or colour that isn't valid is left out.
        #expect(theme.colors["accent"] == InAppTheme.Pair(light: RGBA(hex: "#ff6600")!, dark: RGBA(hex: "#ff6600")!))
        #expect(theme.colors["background"]?.dark == RGBA(hex: "#000000ff"))
        #expect(Set(theme.colors.keys) == ["accent", "background"])
        #expect(theme.fontFamily == "Inter")
        // Out of range: left out; the rest still apply.
        #expect(theme.baseFontSize == nil)
        #expect(theme.borderRadius == 64)
        #expect(theme.mode == .dark)
        #expect(CheckedInboxTheme(KiroraInboxTheme(), log: Log(level: .none)).mode == nil)
    }

    @Test func theAppsInboxThemeWinsOverTheWorkspacesValueByValue() throws {
        let look = try #require(InboxLook(.object(["settings": .object([:]), "theme": testTheme])))
        let themed = look.with(CheckedInboxTheme(KiroraInboxTheme(colors: ["accent": "#000000"], baseFontSize: 18, mode: .light), log: Log(level: .none)))
        #expect(themed.theme.colors["accent"]?.light == RGBA(hex: "#000000"))
        // What it leaves out keeps the workspace's.
        #expect(themed.theme.colors["background"] == look.theme.colors["background"])
        #expect(themed.theme.fontFamily == look.theme.fontFamily)
        #expect(themed.theme.borderRadius == look.theme.borderRadius)
        #expect(themed.theme.baseFontSize == 18)
        #expect(themed.colorScheme == .light)
        #expect(themed.icon == look.icon)
    }

    @Test func measuresContrastAsWCAGDoes() {
        #expect(abs(RGBA(hex: "#000000")!.contrast(with: RGBA(hex: "#FFFFFF")!) - 21) < 0.01)
        #expect(abs(RGBA(hex: "#777777")!.contrast(with: RGBA(hex: "#FFFFFF")!) - 4.48) < 0.01)
    }
}

struct InAppAnswerTests {
    private func field(_ type: String, _ extra: [String: JSONValue] = [:]) throws -> TextField {
        var fields: [String: JSONValue] = ["questionId": .string("q"), "label": .string("Q"), "inputType": .string(type)]
        fields.merge(extra) { $1 }
        let message = try message(inAppDelivery("m1", root: component("textField", fields)))
        guard case .textField(let field) = message.steps[0].root.kind else { throw CancellationError() }
        return field
    }

    @Test func readsNumbersAsTheLanguageWritesThem() {
        #expect(parseNumber("25,000", language: "en") == "25000")
        #expect(parseNumber("1,5", language: "de") == "1.5")
        #expect(parseNumber("−3", language: "en") == "-3")
        #expect(parseNumber("12abc", language: "en") == nil)
        // Typed on another region's keyboard, or not grouped as this language does.
        #expect(parseNumber("3,500", language: "en") == "3500")
        #expect(parseNumber("3,5", language: "en") == "3.5")
        #expect(parseNumber("1234,567", language: "en") == "1234.567")
        #expect(parseNumber("12,34,567.5", language: "en") == "1234567.5")
        #expect(parseNumber("3.5", language: "de") == "3.5")
        #expect(parseNumber("1.234,5", language: "de") == "1234.5")
        #expect(parseNumber("3.5", language: "fr") == "3.5")
        #expect(parseNumber("1 234,5", language: "fr") == "1234.5")
        #expect(parseNumber("-3,5", language: "en") == "-3.5")
        for wrong in ["1,2,3", "12,34.5", "1.2.3", "3,", ",5", "-", "--3", "1,234,5"] {
            #expect(parseNumber(wrong, language: "en") == nil, "\(wrong)")
        }
        // Arabic and Persian keyboards' own digits, whatever the message's language.
        #expect(parseNumber("١٢٣", language: "en") == "123")
        #expect(parseNumber("-۴۵۶.۷", language: "en") == "-456.7")
    }

    @Test func checksEmailAddresses() {
        #expect(isEmailAddress("ada@example.com"))
        #expect(!isEmailAddress("ada@example"))
        #expect(!isEmailAddress("ada @example.com"))
        #expect(!isEmailAddress("@example.com"))
    }

    /// 7 to 15 digits, counted with the country's code, as the number is sent.
    @Test func countsAPhoneNumbersDigitsWithItsCountry() throws {
        let country = TextField.Country(letters: "NG", code: "234")
        let picker = Question.text(try field("phone", ["countryPicker": .bool(true), "countries": .array([.array([.string("NG"), .string("234")])])]))
        #expect(picker.outcome(.text("012 345"), language: "en", country: country) == .answer(.string("+23412345")))
        #expect(picker.outcome(.text("1234567890123"), language: "en", country: country) == .invalid)
        let plain = Question.text(try field("phone"))
        #expect(plain.outcome(.text("012 345"), language: "en") == .invalid)
        #expect(plain.outcome(.text("+1 202 555 0100"), language: "en") == .answer(.string("+12025550100")))
    }

    @Test func putsTheCountryBeforeAPhoneNumber() {
        let nigeria = TextField.Country(letters: "NG", code: "234")
        let italy = TextField.Country(letters: "IT", code: "39")
        #expect(phoneNumber("0803 123 4567", country: nigeria) == "+2348031234567")
        #expect(phoneNumber("06 1234 5678", country: italy) == "+390612345678")
        #expect(phoneNumber("+44 20 7946 0000", country: nigeria) == "+442079460000")
        #expect(phoneNumber("(555) 010-0000", country: nil) == "5550100000")
        // 00 starts an international number, as + does.
        #expect(phoneNumber("00 234 803 555 0100", country: italy) == "+2348035550100")
        #expect(phoneNumber("٠٥٠ ١٢٣ ٤٥٦٧", country: nigeria) == "+234501234567")
        #expect(phoneNumber("۰۹۱۲۳۴۵۶۷۸۹", country: nil) == "09123456789")
    }

    @Test func aRequiredQuestionNeedsAnAnswer() throws {
        let question = Question.text(try field("email", ["required": .bool(true)]))
        #expect(question.problem(question.outcome(nil, language: "en")) == "Answer this question")
        let invalid = question.outcome(.text("nope"), language: "en")
        #expect(invalid == .invalid)
        #expect(question.problem(invalid) == "Enter a valid email address")
        #expect(question.outcome(.text(" ada@example.com "), language: "en") == .answer(.string("ada@example.com")))
    }

    @Test func numbersKeepTheirRangeAndPlaces() throws {
        let question = Question.text(try field("number", ["minValue": .int(1), "maxValue": .int(10)]))
        #expect(question.outcome(.text("7"), language: "en") == .answer(.int(7)))
        #expect(question.outcome(.text("11"), language: "en") == .invalid)
        #expect(question.outcome(.text("2.5"), language: "en") == .invalid)
        // Too long to be a number: it can't be sent, so it's no answer.
        let open = Question.text(try field("number", [:]))
        #expect(open.outcome(.text(String(repeating: "9", count: 400)), language: "en") == .invalid)
    }

    @Test func aNewerFormatIsUnsupportedNotInvalid() {
        let allowed = InAppAllowed(html: false, push: false)
        #expect(HeldDelivery.read(inAppDelivery("m1", fields: ["format": .string("2.0")]), allowed: allowed)
            == .unsupported(messageId: "m1", revision: 1, dispatchId: "campaign_1", feature: "format"))
        #expect(HeldDelivery.read(inAppDelivery("m1", fields: ["format": .string("one")]), allowed: allowed)
            == .invalid(messageId: "m1", revision: 1, dispatchId: "campaign_1"))
    }

    @Test func choicesAnswerInOptionOrder() throws {
        let picker = component("choicePicker", [
            "questionId": .string("q"), "label": .string("Pick"), "multiple": .bool(true), "minSelections": .int(2),
            "options": .array(["a", "b", "c"].map { .object(["value": .string($0), "label": .string($0.uppercased())]) }),
        ])
        let message = try message(inAppDelivery("m1", root: picker))
        let question = try #require(message.steps[0].root.questions.first)
        #expect(question.outcome(.chosen([.string("c"), .string("a")]), language: "en") == .answer(.array([.string("a"), .string("c")])))
        let tooFew = question.outcome(.chosen([.string("b")]), language: "en")
        #expect(tooFew == .invalid)
        #expect(question.problem(tooFew) == "Choose at least 2 options")
    }

    @Test func aLanguageIsALanguageTag() {
        func delivery(_ language: String) -> JSONValue {
            inAppDelivery("m1", fields: ["language": .string(language)])
        }
        #expect(checked(delivery("pt-BR")) != .invalid)
        #expect(checked(delivery("zh-Hant-TW")) != .invalid)
        #expect(checked(delivery("\"><script src=//e.io/a></script>")) == .invalid)
        #expect(checked(delivery("en us")) == .invalid)
    }

    @Test func anOptionsValueIsAtMost100Characters() {
        func picker(_ value: String) -> JSONValue {
            inAppDelivery("m1", root: component("choicePicker", [
                "questionId": .string("q"), "label": .string("Pick"),
                "options": .array([value, "b"].map { .object(["value": .string($0), "label": .string("L")]) }),
            ]))
        }
        #expect(checked(picker(String(repeating: "a", count: 100))) != .invalid)
        #expect(checked(picker(String(repeating: "a", count: 101))) == .invalid)
    }

    @Test func conditionsCompareAnswers() {
        let answers: [String: JSONValue] = ["score": .int(9), "tags": .array([.string("fast")]), "name": .string("Ada")]
        #expect(Condition.single(questionId: "score", operator: .gte, value: .double(9)).holds(answers))
        #expect(!Condition.single(questionId: "score", operator: .lte, value: .int(8)).holds(answers))
        #expect(Condition.single(questionId: "tags", operator: .contains, value: .string("fast")).holds(answers))
        #expect(!Condition.single(questionId: "missing", operator: .equals, value: .int(1)).holds(answers))
        #expect(Condition.any([
            .single(questionId: "missing", operator: .exists, value: nil),
            .single(questionId: "name", operator: .equals, value: .string("Ada")),
        ]).holds(answers))
        #expect(!Condition.all([
            .single(questionId: "score", operator: .exists, value: nil),
            .single(questionId: "missing", operator: .exists, value: nil),
        ]).holds(answers))
    }

    @Test func triggersMatchTheEventsProperties() {
        let trigger = Trigger(event: "Order Completed", rules: [
            Trigger.Rule(property: "total", operator: .gte, value: .int(50)),
            Trigger.Rule(property: "currency", operator: .equals, value: .string("NGN")),
        ])
        #expect(trigger.matches(["total": .double(75.5), "currency": .string("NGN")]))
        #expect(!trigger.matches(["total": .int(20), "currency": .string("NGN")]))
        #expect(!trigger.matches(["currency": .string("NGN")]))
    }
}

struct InAppScreenRuleTests {
    @Test func matchesTheScreenTheAppNamed() {
        let rules: ScreenRules? = ScreenRules(
            include: [ScreenRule(value: "Product*", regex: false)!],
            exclude: [ScreenRule(value: "^Product/Hidden$", regex: true)!]
        )
        #expect(rules.match("Product/42"))
        #expect(!rules.match("Product/Hidden"))
        // Rules for another platform don't count, and before any screen, nothing matches.
        #expect(!rules.match("Home"))
        #expect(!rules.match(nil))
        // Without include rules, every screen does but the excluded.
        let onlyExclude: ScreenRules? = ScreenRules(include: nil, exclude: [ScreenRule(value: "Checkout", regex: false)!])
        #expect(onlyExclude.match(nil))
        #expect(!onlyExclude.match("Checkout"))
        // A regular expression that can't be compiled is refused.
        #expect(ScreenRule(value: "(", regex: true) == nil)
    }

    @Test func aStepsOwnScreensTakeThePlaceOfTheMessages() throws {
        let raw = inAppDelivery("m1", fields: [
            "pageRules": .object(["include": .array([.object(["platform": .string("ios"), "value": .string("Home")])])]),
            "steps": .array([step("s1", text("One")), step("s2", text("Two"), ["pageRules": .object(["include": .array([.object(["platform": .string("ios"), "value": .string("Checkout")])])])])]),
        ])
        let tour = try message(raw)
        #expect(tour.fits("s1", on: "Home"))
        #expect(!tour.fits("s1", on: "Checkout"))
        // The second step shows on its own screen, which the message's rules don't name.
        #expect(tour.fits("s2", on: "Checkout"))
        #expect(!tour.fits("s2", on: "Home"))
        // Asked for on demand: the message's screens don't apply; a step's own still do.
        #expect(tour.fits("s1", on: "Checkout", onDemand: true))
        #expect(!tour.fits("s2", on: "Home", onDemand: true))
    }
}

// MARK: - Display

@MainActor
private final class FakeActions: InAppActions {
    var opened: [String] = []
    var tracked: [String] = []
    var performed: [KiroraInAppAction] = []
    var copied: [String] = []
    var handlesActions = false
    var pushAsked: [Bool] = []

    func open(_ url: String) -> LinkResult {
        guard mayOpen(url, linkSchemes: ["exampleapp"]) != nil else { return .refused }
        opened.append(url)
        return .elsewhere
    }

    func track(_ name: String, _ properties: [String: JSONValue]) { tracked.append(name) }
    /// Seconds the system's push prompt stays open.
    var pushPromptOpen: Double = 0
    func requestPushPermission(marketingConsent: Bool) async {
        pushAsked.append(marketingConsent)
        if pushPromptOpen > 0 { await sleep(seconds: pushPromptOpen) }
    }

    func perform(_ action: KiroraInAppAction) -> Bool {
        guard handlesActions else { return false }
        performed.append(action)
        return true
    }

    func copy(_ text: String) { copied.append(text) }
    func requestReview() {}
}

@MainActor
private final class FakeDrawing: InAppDrawing {
    var steps: [String] = []
    var problems: [[String]] = []

    func showStep(_ stepId: String, back: Bool) { steps.append(stepId) }
    func showProblems(_ problems: [(key: String, message: String)]) { self.problems.append(problems.map(\.message)) }
}

@MainActor
private final class DisplayHarness {
    let actions = FakeActions()
    let drawing = FakeDrawing()
    var reports: [NewInAppReport] = []
    var gone: InAppPresentation?
    var followOns: [String] = []
    var display: InAppDisplay!

    var kept: [InAppResume] = []
    var elementPresent = true

    init(
        _ raw: JSONValue, fits: @escaping (String) -> Bool = { _ in true }, resume: InAppResume? = nil,
        displayedBefore: Bool = false, settle: Double = 0
    ) throws {
        let message = try message(raw)
        var hooks = InAppDisplay.Hooks(
            actions: actions, report: { _ in }, gone: { _ in }, followOn: { _ in }
        )
        hooks.fits = fits
        hooks.elementPresent = { [unowned self] _ in self.elementPresent }
        hooks.resume = resume
        hooks.displayedBefore = displayedBefore
        hooks.keep = { [unowned self] in self.kept.append($0) }
        hooks.report = { [unowned self] in self.reports.append($0) }
        hooks.gone = { [unowned self] in self.gone = $0 }
        hooks.followOn = { [unowned self] in self.followOns.append($0) }
        display = InAppDisplay(message, hooks: hooks, timing: DisplayTiming(displayedAfter: 0.05, settle: settle, elementWait: 0.2, elementPoll: 0.05))
        display.start(drawing)
    }

    var types: [InAppReport.Kind] { reports.map(\.type) }
}

@MainActor
struct InAppLinkTests {
    /// The inbox panel closes only for a link that opened in the app.
    @Test func saysWhereALinkOpened() {
        func open(_ link: String, taken: Bool = false, own: Bool = false) -> LinkResult {
            ClientInAppActions(ClientInAppActions.Hooks(
                linkSchemes: ["exampleapp"], handleDeepLink: { _ in taken }, track: { _, _ in },
                requestPush: { false }, recordMarketingConsent: { _ in }, signedIn: { nil },
                log: Log(level: .none), openSystem: { _ in own }
            )).open(link)
        }
        #expect(open("https://example.com", taken: true) == .inApp)
        #expect(open("exampleapp://orders", own: true) == .inApp)
        #expect(open("https://example.com") == .elsewhere)
        #expect(open("otherapp://orders", taken: true) == .refused)
    }

    /// React Native's or Flutter's handler: asked after the app's own, then the system opens it.
    @Test func aWrappersHandlerIsAskedBeforeTheSystem() async {
        let asked = Locked<[String]>([])
        let note: @Sendable (String) -> Void = { who in asked.withLock { $0.append(who) } }
        func open(_ link: String, native: Bool = false, own: Bool = false, takes: Bool?) async -> (LinkResult, Bool) {
            let wrapper: @Sendable (URL) async -> Bool = { _ in
                note("wrapper")
                // No answer: well past the limit.
                if takes == nil { await sleep(seconds: 60) }
                return takes ?? true
            }
            var hooks = ClientInAppActions.Hooks(
                linkSchemes: ["exampleapp"], handleDeepLink: { _ in native }, track: { _, _ in },
                requestPush: { false }, recordMarketingConsent: { _ in }, signedIn: { nil }, log: Log(level: .none)
            )
            hooks.wrapperDeepLink = { wrapper }
            hooks.openSystem = { _ in note("system"); return own }
            let opened = ClientInAppActions(hooks).open(link)
            let inApp = await opened.isInApp
            return (opened, inApp)
        }
        func check(_ result: (LinkResult, Bool), inApp: Bool, asks: [String], line: Int = #line) {
            #expect(result.1 == inApp, "line \(line)")
            #expect(asked.current == asks, "line \(line)")
            asked.withLock { $0 = [] }
        }
        check(await open("https://example.com", takes: true), inApp: true, asks: ["wrapper"])
        check(await open("https://example.com", takes: false), inApp: false, asks: ["wrapper", "system"])
        // One of the app's own, though the handler declined it.
        check(await open("exampleapp://orders", own: true, takes: false), inApp: true, asks: ["wrapper", "system"])
        // No answer in 1.5 seconds: opened as if there were no handler.
        check(await open("https://example.com", takes: nil), inApp: false, asks: ["wrapper", "system"])
        // The app's native handler took it, or it may not be opened.
        check(await open("https://example.com", native: true, takes: true), inApp: true, asks: [])
        let refused = await open("otherapp://orders", takes: true)
        #expect(refused.0 == .refused)
        #expect(asked.current.isEmpty)
    }

    @Test func theAppsWindowIsKeyBeforeItsCodeRuns() {
        let order = Locked<[String]>([])
        func note(_ what: String) { order.withLock { $0.append(what) } }
        let actions = ClientInAppActions(ClientInAppActions.Hooks(
            linkSchemes: [], handleDeepLink: { _ in note("link"); return true }, handleInAppAction: { _ in note("action") },
            track: { _, _ in }, requestPush: { false }, recordMarketingConsent: { _ in }, signedIn: { nil },
            log: Log(level: .none), giveBackKey: { note("key") }
        ))
        _ = actions.open("https://example.com")
        _ = actions.perform(KiroraInAppAction(action: "openChat", value: nil, messageId: "m1", dispatchId: "campaign_1"))
        #expect(order.current == ["key", "link", "key", "action"])
    }

    @Test func knowsTheAppsOwnSchemes() {
        #expect(hasScheme(URL(string: "ExampleApp://orders")!, in: ["exampleapp"]))
        #expect(!hasScheme(URL(string: "https://example.com")!, in: ["exampleapp"]))
    }
}

struct InAppPushConsentTests {
    @Test func marketingConsentIsRecordedOnlyForTheUserWhoWasAsked() async {
        let first = SignedInUser(token: userToken("u1"))
        let signedIn = Locked<SignedInUser?>(first)
        let recorded = Locked<[String]>([])
        func actions(switching: Bool) -> ClientInAppActions {
            ClientInAppActions(ClientInAppActions.Hooks(
                linkSchemes: [], track: { _, _ in },
                requestPush: {
                    // Someone else signs in while the system's prompt is open.
                    if switching { signedIn.withLock { $0 = SignedInUser(token: userToken("u2")) } }
                    return true
                },
                recordMarketingConsent: { user in recorded.withLock { $0.append(user.subject) } },
                signedIn: { signedIn.current },
                log: Log(level: .none)
            ))
        }
        await actions(switching: false).requestPushPermission(marketingConsent: true)
        // Recorded as the user who was asked, with their token.
        #expect(recorded.current == ["u1"])
        await actions(switching: true).requestPushPermission(marketingConsent: true)
        #expect(recorded.current == ["u1"])
    }
}

@MainActor
struct InAppDisplayTests {
    @Test func aMessageBroughtBackWithAnswersStaysAsEntered() throws {
        let raw = inAppDelivery("m1", fields: ["steps": .array([
            step("s1", column([
                component("textField", ["questionId": .string("email"), "label": .string("Email"), "inputType": .string("email")]),
            ])),
        ])])
        let resume = InAppResume(path: ["s1"], displayId: "d1", locked: 0, completed: false, entries: ["email": .text("a@example.com")])
        let modal = try DisplayHarness(raw, fits: { _ in false }, resume: resume)
        #expect(modal.display.entered)
        modal.display.screenChanged()
        #expect(modal.gone == nil)
    }

    @Test func aMessagePutBackKeepsWhatWasEnteredOnItsStep() throws {
        let screens: JSONValue = .object(["include": .array([.object(["platform": .string("ios"), "value": .string("Home")])])])
        let raw = inAppDelivery("m1", mode: "banner", fields: ["steps": .array([
            step("s1", column([
                component("textField", ["questionId": .string("name"), "label": .string("Name"), "inputType": .string("text")]),
            ]), ["pageRules": screens]),
        ])])
        let harness = try DisplayHarness(raw)
        harness.display.entered("name", .text("Ada"))
        harness.display.remove(.putBack)
        #expect(harness.kept.last?.entries == ["name": .text("Ada")])
    }

    /// One that left the screen part way through goes on as the same display (correction 22).
    @Test(arguments: ["inline", "banner"]) func aMessageThatLeftPartWayThroughGoesOnAsTheSameDisplay(mode: String) throws {
        func raw(revision: Int = 1) -> JSONValue {
            inAppDelivery("m1", revision: revision, mode: mode, fields: ["steps": .array([
                step("s1", column([
                    component("textField", ["questionId": .string("name"), "label": .string("Name"), "inputType": .string("text")]),
                    button("next", [action("goToStep", ["stepId": .string("s2")])]),
                ])),
                step("s2", column([button("send", [action("submit"), action("dismiss")])])),
            ])])
        }
        let first = try DisplayHarness(raw())
        first.display.entered("name", .text("Ada"))
        first.display.activate("next", [.goToStep(stepId: "s2", branches: [])])
        first.display.remove(.putBack)
        let place = try #require(first.kept.last)
        // Shown before in the visit: nothing is reported twice, and the answers so far stay.
        let back = try DisplayHarness(raw(), resume: place, displayedBefore: true)
        #expect(back.display.stepId == "s2")
        #expect(back.reports.isEmpty)
        back.display.activate("send", [.submit, .dismiss])
        #expect(back.types == [.clicked, .completed, .dismissed])
        #expect(back.reports.allSatisfy { $0.displayId == first.reports[0].displayId })
        #expect(back.reports[1].answers == ["name": .string("Ada")])
        // A changed message starts again.
        let revised = try DisplayHarness(raw(revision: 2), resume: place, displayedBefore: true)
        #expect(revised.display.stepId == "s1")
        #expect(!revised.display.entered)
    }

    /// The time before it closes by itself goes on from where it stopped, each time it comes
    /// back; one with nothing entered on its first step keeps nothing, so starts in full.
    @Test func theTimeAMessageClosesInGoesOnWhenItComesBack() throws {
        let raw = inAppDelivery("m1", mode: "banner", display: [
            "autoDismiss": .object(["value": .int(3), "unit": .string("seconds")]),
        ], fields: ["steps": .array([step("s1", text("Hello")), step("s2", text("Next"))])])
        let untouched = try DisplayHarness(raw)
        untouched.display.inView(true)
        untouched.display.remove(.putBack)
        #expect(untouched.kept.isEmpty)
        var resume: InAppResume?, timeLeft = 3.0
        for _ in 1...2 {
            let harness = try DisplayHarness(raw, resume: resume, displayedBefore: resume != nil)
            if resume == nil { harness.display.activate("next", [.goToStep(stepId: "s2", branches: [])]) }
            harness.display.inView(true)
            #expect(harness.display.isCountingDown)
            harness.display.remove(.putBack)
            resume = try #require(harness.kept.last ?? nil)
            let left = try #require(resume?.pausedDisplay?.messageTimeLeft)
            #expect(left < timeLeft)
            timeLeft = left
        }
    }

    /// A step change that finds the app on another screen: the step hadn't been shown.
    @Test func aStepNotYetShownIsViewedWhenItsMessageComesBack() throws {
        let raw = inAppDelivery("m1", mode: "banner", fields: ["steps": .array([
            step("s1", column([button("next", [action("goToStep", ["stepId": .string("s2")])])])), step("s2", text("Thanks")),
        ])])
        let fits = Locked(true)
        let first = try DisplayHarness(raw, fits: { _ in fits.current })
        fits.withLock { $0 = false }
        first.display.activate("next", [.goToStep(stepId: "s2", branches: [])])
        #expect(first.gone == .putBack)
        let back = try DisplayHarness(raw, resume: try #require(first.kept.last ?? nil), displayedBefore: true)
        #expect(back.types == [.stepViewed])
        #expect(back.reports.first?.stepId == "s2")
    }

    /// Back on its first step with nothing entered, it starts again there.
    @Test func aMessageBackOnItsFirstStepKeepsNothing() throws {
        let raw = inAppDelivery("m1", mode: "inline", fields: ["steps": .array([step("s1", text("Hello")), step("s2", text("Next"))])])
        let harness = try DisplayHarness(raw)
        harness.display.activate("next", [.goToStep(stepId: "s2", branches: [])])
        harness.display.activate("back", [.back])
        harness.display.remove(.putBack)
        #expect(harness.kept.isEmpty)
    }

    @Test func aMessageThatLeftWithNothingEnteredOrOfAnotherKindKeepsNothing() throws {
        let field = component("textField", ["questionId": .string("name"), "label": .string("Name"), "inputType": .string("text")])
        let untouched = try DisplayHarness(inAppDelivery("m1", mode: "inline", root: column([field])))
        untouched.display.remove(.putBack)
        #expect(untouched.kept.isEmpty)
        let modal = try DisplayHarness(inAppDelivery("m1", root: column([field])))
        modal.display.entered("name", .text("Ada"))
        modal.display.remove(.putBack)
        #expect(modal.kept.isEmpty)
    }

    @Test func aMessageSnoozedOnAStepWithItsOwnScreensComesBackThere() throws {
        let screens: JSONValue = .object(["include": .array([.object(["platform": .string("ios"), "value": .string("Home")])])])
        let raw = inAppDelivery("m1", mode: "banner", fields: ["steps": .array([
            step("s1", column([button("next", [action("goToStep", ["stepId": .string("s2")])])])),
            step("s2", column([button("later", [action("snooze", ["for": .object(["value": .int(1), "unit": .string("hours")])])])]), ["pageRules": screens]),
        ])])
        let harness = try DisplayHarness(raw)
        harness.display.activate("next", [.goToStep(stepId: "s2", branches: [])])
        harness.display.activate("later", [.snooze(3600)])
        #expect(harness.gone == .snoozed(3600))
        #expect(harness.kept.last?.path.last == "s2")
    }

    @Test func goesBackToWaitingOnAScreenItsRulesDontCover() throws {
        var onItsScreen = true
        let banner = try DisplayHarness(inAppDelivery("b1", mode: "banner"), fits: { _ in onItsScreen })
        banner.display.screenChanged()
        #expect(banner.gone == nil)
        onItsScreen = false
        banner.display.screenChanged()
        #expect(banner.gone == .putBack)
    }

    @Test func aModalTheContactTypedInStaysWhenTheScreenChanges() throws {
        let raw = inAppDelivery("m1", fields: ["steps": .array([
            step("s1", column([
                component("textField", ["questionId": .string("email"), "label": .string("Email"), "inputType": .string("email")]),
            ])),
        ])])
        let modal = try DisplayHarness(raw, fits: { _ in false })
        modal.display.entered("email", .text("a@example.com"))
        modal.display.screenChanged()
        #expect(modal.gone == nil)
    }

    @Test func holdsAStepUntilItsQuestionsAreAnsweredThenCompletes() throws {
        let raw = inAppDelivery("m1", fields: ["steps": .array([
            step("s1", column([
                component("textField", ["questionId": .string("email"), "label": .string("Email"), "inputType": .string("email"), "required": .bool(true)]),
                button("next", [action("submit")]),
            ])),
            step("s2", text("Thanks")),
        ])])
        let harness = try DisplayHarness(raw)
        let display = harness.display!
        display.activate("next", [.submit])
        #expect(harness.drawing.problems == [["Answer this question"]])
        #expect(harness.drawing.steps.isEmpty)
        display.entered("email", .text("ada@example.com"))
        display.activate("next", [.submit])
        #expect(harness.drawing.steps == ["s2"])
        #expect(harness.types == [.displayed, .stepViewed, .clicked, .clicked, .completed, .stepViewed])
        #expect(harness.reports[4].answers == ["email": .string("ada@example.com")])
        // Nothing is asked on the last step: closing it sends no answers again.
        display.close()
        #expect(harness.types.suffix(1) == [.dismissed])
        #expect(harness.gone == .closed)
    }

    /// A message further down a page, which nobody scrolled to, counts no step view either.
    @Test func theFirstStepIsViewedOnlyOnceTheMessageIsDisplayed() async throws {
        let raw = inAppDelivery("m1", fields: ["steps": .array([step("s1", text("Hello")), step("s2", text("Next"))])])
        let harness = try DisplayHarness(raw)
        #expect(harness.types.isEmpty)
        harness.display.inView(true)
        #expect(await eventually { @MainActor in harness.types == [.displayed, .stepViewed] })
        harness.display.activate("next", [.goToStep(stepId: "s2", branches: [])])
        #expect(harness.reports.filter { $0.type == .stepViewed }.map(\.stepId) == ["s1", "s2"])
        // One that goes on from where it was, displayed already, views its step as it shows.
        let place = InAppResume(path: ["s1", "s2"], displayId: "d1", locked: 0, completed: false, entries: [:])
        let resumed = try DisplayHarness(raw, resume: place)
        #expect(resumed.reports.map(\.type) == [.stepViewed])
        #expect(resumed.reports.first?.stepId == "s2")
        // A banner shown again in the visit counts neither again, but its later steps do.
        let again = try DisplayHarness(raw, displayedBefore: true)
        again.display.activate("next", [.goToStep(stepId: "s2", branches: [])])
        #expect(again.types == [.clicked, .stepViewed])
        #expect(again.reports.last?.stepId == "s2")
    }

    /// Kirora closes a survey on this report, not on the click, which may have been refused.
    @Test func aSubmitThatClosesSaysSoOnlyOnceItGoesThrough() throws {
        let raw = inAppDelivery("m1", root: column([
            component("textField", ["questionId": .string("email"), "label": .string("Email"), "inputType": .string("email"), "required": .bool(true)]),
            button("send", [action("submit"), action("dismiss")]),
        ]))
        let harness = try DisplayHarness(raw)
        harness.display.activate("send", [.submit, .dismiss])
        #expect(harness.types == [.displayed, .stepViewed, .clicked])
        #expect(harness.gone == nil)
        harness.display.entered("email", .text("ada@example.com"))
        harness.display.activate("send", [.submit, .dismiss])
        #expect(harness.types.suffix(3) == [.clicked, .completed, .dismissed])
        let closed = try #require(harness.reports.last)
        #expect(closed.reason == "completed")
        // It goes without tracking consent, as the answers do; any other close doesn't.
        #expect(!closed.type.isTracking(ownEntry: closed.ownEntry))
        #expect(InAppReport.Kind.dismissed.isTracking(ownEntry: false))
        #expect(harness.gone == .closed)
    }

    @Test func aSubmitThatShowsTheNextMessageDoesntViewTheNextStep() throws {
        let raw = inAppDelivery("m1", fields: ["steps": .array([
            step("s1", button("send", [action("submit"), .object(["type": .string("showMessage"), "templateId": .string("00000000-0000-4000-8000-000000000000")])])),
            step("s2", text("Thanks")),
        ])])
        let harness = try DisplayHarness(raw)
        harness.display.activate("send", [.submit, .showMessage])
        #expect(harness.types == [.displayed, .stepViewed, .clicked, .completed, .dismissed])
        #expect(harness.gone == .closed)
    }

    @Test func onlyTheQuestionsOnTheTabShowingCount() throws {
        func plan(_ id: String) -> JSONValue {
            component("choicePicker", [
                "questionId": .string(id), "label": .string("Plan"), "required": .bool(true),
                "options": .array([
                    .object(["value": .string("plus"), "label": .string("Plus"), "detail": .string("$10 / month")]),
                    .object(["value": .string("pro"), "label": .string("Pro"), "detail": .string("$20 / month")]),
                ]),
            ])
        }
        let tabs = component("tabs", ["tabs": .array([
            .object(["label": .string("Monthly"), "children": .array([plan("monthly")])]),
            .object(["label": .string("Yearly"), "children": .array([plan("yearly")])]),
        ])])
        let raw = inAppDelivery("m1", fields: ["steps": .array([
            step("s1", column([tabs, button("next", [action("submit")])])),
            step("s2", text("Thanks")),
        ])])
        let harness = try DisplayHarness(raw)
        let display = harness.display!
        #expect(display.tab(0) == 0)
        // The first panel shows: only its question is asked.
        #expect(display.questions("s1").map(\.questionId) == ["monthly"])
        display.entered("monthly", .chosen([.string("plus")]))
        display.showTab(0, 1)
        #expect(display.questions("s1").map(\.questionId) == ["yearly"])
        // Kept for this display only, not with the answers.
        #expect(Set(display.entries.keys) == ["monthly"])
        // The yearly plan is required, and the monthly answer no longer counts.
        display.activate("next", [.submit])
        #expect(harness.drawing.problems == [["Answer this question"]])
        display.entered("yearly", .chosen([.string("plus")]))
        display.activate("next", [.submit])
        #expect(harness.drawing.steps == ["s2"])
        #expect(harness.reports.first { $0.type == .completed }?.answers == ["yearly": .string("plus")])
    }

    /// One question asked in two tabs: each keeps its own choice, and the one showing answers
    /// (correction 25).
    @Test func aQuestionSharedByTabsIsAnsweredByTheTabShowing() throws {
        let raw = try fixture("in-app-format/plan-picker.json")
        let harness = try DisplayHarness(raw)
        harness.actions.handlesActions = true
        let display = harness.display!
        let keys = harness.display.message.steps[0].root.questions.map(\.key)
        #expect(keys == ["plan", "plan#1"])
        display.entered(keys[0], .chosen([.string("pro_monthly")]))
        #expect(display.answers() == ["plan": .string("pro_monthly")])
        display.showTab(0, 1)
        #expect(display.answers().isEmpty)
        let checkout: [Action] = [.submit, .openUrl("https://acme.test/checkout?source=in_app#plans", answers: [AnswerParameter(name: "plan", questionId: "plan")]), .dismiss]
        display.activate("checkout", checkout)
        #expect(harness.drawing.problems == [["Answer this question"]])
        display.entered(keys[1], .chosen([.string("pro_yearly")]))
        display.showTab(0, 0)
        #expect(display.answers() == ["plan": .string("pro_monthly")])
        display.showTab(0, 1)
        display.activate("checkout", checkout)
        #expect(harness.actions.opened == ["https://acme.test/checkout?source=in_app&plan=pro_yearly#plans"])
        #expect(harness.reports.first { $0.type == .completed }?.answers == ["plan": .string("pro_yearly")])
    }

    @Test func anAppActionIsGivenTheAnswerOrItsOwnValue() throws {
        let harness = try DisplayHarness(try fixture("in-app-format/plan-picker.json"))
        harness.actions.handlesActions = true
        let run: [Action] = [.performAction(action: "open_checkout", value: "basic", valueQuestionId: "plan")]
        harness.display.activate("pay", run)
        harness.display.entered("plan", .chosen([.string("plus_monthly")]))
        harness.display.activate("pay", run)
        #expect(harness.actions.performed.map(\.value) == ["basic", "plus_monthly"])
    }

    /// Only the answers on the contact's path are passed on, and a question the message
    /// doesn't have adds nothing (correction 25).
    @Test func aLinkCarriesOnlyTheAnswersOnThePath() throws {
        let stars = component("choicePicker", [
            "questionId": .string("stars"), "label": .string("Stars"),
            "options": .array([1, 2].map { .object(["value": .int($0), "label": .string("\($0)")]) }),
        ])
        let open = action("openUrl", ["url": .string("https://example.com"), "answerParameters": .array(["stars", "gone"].map {
            .object(["name": .string($0), "questionId": .string($0)])
        })])
        let harness = try DisplayHarness(inAppDelivery("m1", fields: ["steps": .array([
            step("s1", button("on", [open])), step("s2", stars),
        ])]))
        let link = Action.openUrl("https://example.com", answers: ["stars", "gone"].map { AnswerParameter(name: $0, questionId: $0) })
        harness.display.activate("on", [.goToStep(stepId: "s2", branches: [])])
        harness.display.entered("stars", .chosen([.int(2)]))
        harness.display.activate("go", [link])
        harness.display.activate("back", [.back, link])
        #expect(harness.actions.opened == ["https://example.com?stars=2", "https://example.com"])
    }

    @Test func aQuestionInTwoTabsMaySendOnChoosing() throws {
        func panel(_ value: String) -> JSONValue {
            .object(["label": .string(value), "children": .array([component("choicePicker", [
                "questionId": .string("plan"), "label": .string("Plan"), "submitOnChoose": .bool(true),
                "options": .array(["plus_", "pro_"].map { .object(["value": .string($0 + value), "label": .string($0)]) }),
            ])])])
        }
        _ = try message(inAppDelivery("m1", root: component("tabs", ["tabs": .array([panel("monthly"), panel("yearly")])])))
    }

    /// Steps "s1", then "s2", which closes by itself after 3 seconds.
    private func thankYou(_ mode: String = "modal", display: [String: JSONValue] = [:]) throws -> DisplayHarness {
        let last = step("s2", text("Thank you"), ["autoDismiss": .object(["value": .int(3), "unit": .string("seconds")])])
        let harness = try DisplayHarness(inAppDelivery("m1", mode: mode, display: display, fields: [
            "steps": .array([step("s1", text("Hello")), last]),
        ]))
        harness.display.inView(true)
        return harness
    }

    @Test func aStepsOwnTimeStartsAsItShowsAndBackCancelsIt() throws {
        let harness = try thankYou()
        let display = harness.display!
        #expect(!display.isCountingDown)
        display.activate("on", [.goToStep(stepId: "s2", branches: [])])
        #expect(display.isCountingDown)
        display.hold(true)
        #expect(!display.isCountingDown)
        display.hold(false)
        #expect(display.isCountingDown)
        #expect(display.systemBack())
        #expect(!display.isCountingDown)
    }

    /// Its answers were sent as it was left, so what the contact does to it is ignored.
    @Test func theStepBeforeTakesNothingWhileTheNextWaitsForItsElement() async throws {
        let home: JSONValue = .object(["include": .array([.object(["platform": .string("ios"), "value": .string("Home")])])])
        let harness = try DisplayHarness(inAppDelivery("m1", mode: "tooltip", fields: [
            "steps": .array([step("s1", text("Hello")), step("s2", text("Next"))].map { step in
                guard case .object(var json) = step else { return step }
                json["pageRules"] = home
                return .object(json)
            }),
        ]))
        let display = harness.display!
        harness.elementPresent = false
        display.activate("on", [.goToStep(stepId: "s2", branches: [])])
        #expect(display.isBetweenSteps)
        #expect(display.shownStepId == "s1")
        // Saved as the wait starts: an app closed during it goes on from the next step.
        #expect(harness.kept.last?.path == ["s1", "s2"])
        display.entered("name", .text("Ada"))
        display.showTab(0, 1)
        display.countdownEnded()
        display.activate("close", [.dismiss])
        #expect(!display.entered)
        #expect(display.tab(0) == 0)
        #expect(!display.isGone)
        harness.elementPresent = true
        #expect(await eventually { @MainActor in harness.drawing.steps == ["s2"] })
        #expect(display.shownStepId == "s2")
        display.entered("name", .text("Ada"))
        #expect(display.entered)
    }

    /// A tour whose steps each hold a box, answered whether it's ticked or not. Only the last
    /// has screens of its own.
    private func tourOfBoxes() throws -> DisplayHarness {
        func box(_ id: String) -> JSONValue {
            component("checkbox", ["id": .string(id), "questionId": .string(id), "label": .string("Agree")])
        }
        let home: JSONValue = .object(["include": .array([.object(["platform": .string("ios"), "value": .string("Home")])])])
        return try DisplayHarness(inAppDelivery("m1", mode: "tooltip", fields: [
            "steps": .array([step("s1", box("a")), step("s2", box("b"), ["pageRules": home])]),
        ]))
    }

    /// Whichever step is waited for: one nobody has seen has no answers, and one gone back to
    /// sent its own as it was left.
    @Test func closingWhileAStepWaitsForItsElementSendsNoMoreAnswers() throws {
        for back in [false, true] {
            let harness = try tourOfBoxes()
            harness.elementPresent = back
            harness.display.activate("on", [.goToStep(stepId: "s2", branches: [])])
            harness.elementPresent = false
            if back { harness.display.activate("back", [.back]) }
            #expect(harness.display.isBetweenSteps)
            harness.display.close()
            #expect(harness.reports.filter { $0.type == .answered }.map(\.stepId) == (back ? ["s1", "s2"] : ["s1"]))
            #expect(harness.gone == .closed)
        }
    }

    @Test func aTourDoesntCloseByItselfWhileAStepWaits() async throws {
        let harness = try DisplayHarness(inAppDelivery("m1", mode: "tooltip", display: [
            "autoDismiss": .object(["value": .int(3), "unit": .string("seconds")]),
        ], fields: ["steps": .array([step("s1", text("Hello")), step("s2", text("Next"))])]))
        let display = harness.display!
        display.inView(true)
        #expect(display.isCountingDown)
        harness.elementPresent = false
        display.activate("on", [.goToStep(stepId: "s2", branches: [])])
        #expect(!display.isCountingDown)
        // Nor does letting go of it start the time again.
        display.hold(false)
        #expect(!display.isCountingDown)
        harness.elementPresent = true
        #expect(await eventually { @MainActor in harness.drawing.steps == ["s2"] })
        #expect(display.isCountingDown)
    }

    /// The step it goes to is on another screen, or the app moves to another one while the
    /// push prompt is open: the actions left still run, then it goes back to waiting.
    @Test(arguments: [false, true]) func aSnoozeIsntLostToAnotherScreen(movedMeanwhile: Bool) async throws {
        for snoozes in [true, false] {
            let away = Locked(!movedMeanwhile)
            let harness = try DisplayHarness(inAppDelivery("m1", fields: [
                "steps": .array([step("s1", text("Hello")), step("s2", text("Next"))]),
            ]), fits: { $0 == "s1" || !away.current })
            harness.actions.pushPromptOpen = 0.1
            harness.display.activate("later", [
                .goToStep(stepId: "s2", branches: []), .requestPushPermission(marketingConsent: false),
            ] + (snoozes ? [.snooze(3600)] : []))
            away.withLock { $0 = true }
            harness.display.screenChanged()
            #expect(harness.gone == nil)
            #expect(await eventually { @MainActor in harness.gone != nil })
            #expect(harness.gone == (snoozes ? .snoozed(3600) : .putBack))
            #expect(harness.drawing.steps == (movedMeanwhile ? ["s2"] : []))
        }
    }

    @Test func aTourSnoozedWhileAStepWaitsComesBackOnThatStep() throws {
        let harness = try tourOfBoxes()
        harness.elementPresent = false
        harness.display.activate("later", [.goToStep(stepId: "s2", branches: []), .snooze(3600)])
        #expect(harness.gone == .snoozed(3600))
        #expect(harness.kept.last?.path == ["s1", "s2"])
    }

    @Test func aPushPromptPausesTheTimeItClosesIn() async throws {
        let harness = try thankYou(display: ["autoDismiss": .object(["value": .int(3), "unit": .string("seconds")])])
        let display = harness.display!
        harness.actions.pushPromptOpen = 0.2
        #expect(display.isCountingDown)
        display.activate("ask", [.requestPushPermission(marketingConsent: false), .track(name: "Asked", properties: [:])])
        #expect(!display.isCountingDown)
        // Nothing else starts it while the prompt is open.
        display.hold(false)
        #expect(!display.isCountingDown)
        #expect(await eventually { @MainActor in harness.actions.tracked == ["Asked"] && display.isCountingDown })
    }

    /// An answered survey isn't stuck on an action the app doesn't take; without a submit
    /// before it, one that fails still stops the list.
    @Test func afterASubmitAFailedActionIsSkipped() throws {
        let failing: [Action] = [
            .performAction(action: "openChat", value: nil), .openUrl("otherapp://x", answers: []),
        ]
        for failed in failing {
            for (end, followOns) in [(Action.dismiss, []), (.showMessage, ["send"])] {
                let harness = try DisplayHarness(inAppDelivery("m1"))
                harness.display.activate("send", [.submit, failed, .track(name: "Sent", properties: [:]), end])
                #expect(harness.actions.tracked == ["Sent"])
                #expect(harness.types.filter { $0 == .completed }.count == 1)
                #expect(harness.reports.last?.type == .dismissed)
                #expect(harness.reports.last?.reason == "completed")
                #expect(harness.gone == .closed)
                #expect(harness.followOns == followOns)
            }
            let stopped = try DisplayHarness(inAppDelivery("m1"))
            stopped.display.activate("send", [failed, .submit, .dismiss])
            #expect(!stopped.types.contains(.completed))
            #expect(!stopped.display.isGone)
        }
    }

    /// The message may close, or the app be closed, before the prompt is answered.
    @Test func aSubmitCompletesBeforeAPushPromptThatEndsTheMessage() async throws {
        let prompt = Action.requestPushPermission(marketingConsent: false)
        for actions in [[.submit, prompt, .dismiss], [.submit, .showMessage, prompt]] as [[Action]] {
            let harness = try DisplayHarness(inAppDelivery("m1"))
            harness.actions.pushPromptOpen = 0.1
            harness.display.activate("send", actions)
            #expect(harness.types.contains(.completed))
            #expect(!harness.types.contains(.dismissed))
            #expect(await eventually { @MainActor in harness.display.isGone })
            #expect(harness.types.filter { $0 == .completed }.count == 1)
            #expect(harness.reports.last?.reason == "completed")
        }
    }

    @Test func aStepsOwnTimeIsForAModalOrABanner() throws {
        let harness = try thankYou("fullscreen")
        let display = harness.display!
        display.activate("on", [.goToStep(stepId: "s2", branches: [])])
        #expect(!display.isCountingDown)
    }

    @Test func closingByItselfOnceAnsweredEndsItAsAnswered() throws {
        let harness = try thankYou()
        harness.display.activate("send", [.submit])
        #expect(harness.types.contains(.completed))
        harness.display.countdownEnded()
        #expect(harness.reports.last?.type == .dismissed)
        #expect(harness.reports.last?.reason == "completed")
        #expect(harness.reports.last?.ownEntry == true)
    }

    @Test func aChoiceThatSubmitsAtOnceCountsAsDisplayedFirst() throws {
        let raw = inAppDelivery("m1", root: component("choicePicker", [
            "questionId": .string("mood"), "label": .string("Mood"), "submitOnChoose": .bool(true),
            "options": .array([
                .object(["value": .string("good"), "label": .string("Good")]),
                .object(["value": .string("bad"), "label": .string("Bad")]),
            ]),
        ]))
        let harness = try DisplayHarness(raw)
        harness.display.entered("mood", .chosen([.string("good")]))
        harness.display.submitOnChoose()
        let types = harness.reports.map(\.type)
        let displayed = try #require(types.firstIndex(of: .displayed))
        let completed = try #require(types.firstIndex(of: .completed))
        #expect(displayed < completed)
        #expect(harness.reports.last?.type == .dismissed)
        #expect(harness.reports.last?.reason == "completed")
        #expect(types.filter { $0 == .displayed }.count == 1)
    }

    /// A second quick tap lands on the next step, which hasn't settled: it submits nothing.
    @Test func aChoiceMadeAsTheStepChangesDoesntSubmit() async throws {
        func choice(_ id: String) -> JSONValue {
            component("choicePicker", [
                "questionId": .string(id), "label": .string("Mood"), "submitOnChoose": .bool(true),
                "options": .array([
                    .object(["value": .string("good"), "label": .string("Good")]),
                    .object(["value": .string("bad"), "label": .string("Bad")]),
                ]),
            ])
        }
        let raw = inAppDelivery("m1", fields: ["steps": .array([step("s1", choice("a")), step("s2", choice("b")), step("s3", text("Thanks"))])])
        let harness = try DisplayHarness(raw, settle: 0.5)
        await settle(0.6)
        harness.display.entered("a", .chosen([.string("good")]))
        harness.display.submitOnChoose()
        #expect(harness.display.stepId == "s2")
        harness.display.entered("b", .chosen([.string("good")]))
        harness.display.submitOnChoose()
        #expect(harness.display.stepId == "s2")
    }

    /// A tap meant for the screen behind lands on the message as it opens.
    @Test func tapsAreIgnoredWhileTheMessageOpens() async throws {
        let raw = inAppDelivery("m1", display: ["dismissOnOutsideTap": .bool(true)], root: button("go", [action("dismiss")]))
        let taps: [(InAppDisplay) -> Void] = [
            { $0.activate("go", [.dismiss]) }, { $0.close() }, { $0.tappedOutside() },
        ]
        for tap in taps {
            let harness = try DisplayHarness(raw, settle: 0.5)
            tap(harness.display)
            #expect(harness.gone == nil)
            #expect(harness.reports.isEmpty)
            await settle(0.6)
            tap(harness.display)
            #expect(harness.gone == .closed)
        }
    }

    /// What custom HTML does by itself as it loads, and VoiceOver's escape, aren't stray taps.
    @Test func escapeAndHTMLsOwnActionsWorkWhileTheMessageOpens() throws {
        let harness = try DisplayHarness(inAppDelivery("m1", root: button("go", [action("dismiss")])), settle: 60)
        harness.display.htmlAction("h", .object(["type": .string("track"), "name": .string("Loaded")]), tapped: false)
        #expect(harness.actions.tracked.count == 1)
        #expect(harness.display.systemBack())
        #expect(harness.gone == .closed)
    }

    @Test func aVideoReportsItsStartAndEndOnceADisplay() throws {
        let harness = try DisplayHarness(inAppDelivery("m1", root: button("go", [action("dismiss")])))
        for _ in 0..<3 {
            harness.display.video("clip", started: true)
            harness.display.video("clip", started: false)
        }
        harness.display.video("other", started: true)
        #expect(harness.reports.map(\.type).filter { $0 == .videoStarted }.count == 2)
        #expect(harness.reports.map(\.type).filter { $0 == .videoCompleted }.count == 1)
    }

    /// Each document measured again whenever its view's height changes, as a web view does.
    @Test func anHTMLDocumentSizedByItsViewStopsGrowing() {
        func settled(_ document: (Double) -> Double) -> Double? {
            var height = HTMLDocumentHeight()
            var view = height.reported(document(0), viewResized: false) ?? 0
            for _ in 0..<50 {
                guard let next = height.reported(document(view), viewResized: true), next != view else { return view }
                view = next
            }
            return nil
        }
        // `100vh` and 24 more, `90vh` of at least 200, and one its view doesn't change.
        #expect(settled { $0 + 24 } == 72)
        #expect(settled { max($0 * 0.9, 200) } == 200)
        #expect(settled { _ in 124 } == 124)
        // The document's own changes are always followed.
        var height = HTMLDocumentHeight()
        #expect([300, 40, 140, 5000].map { height.reported($0, viewResized: false) } == [300, 40, 140, 2000])
    }

    @Test func aVideoPlaysByItselfOnlyWhileHalfOfItShows() {
        var video = VideoPlayback(autoplay: true)
        #expect(video.seen(0.4, allowed: true) == nil)
        #expect(video.seen(0.6, allowed: false) == nil)
        #expect(video.seen(0.6, allowed: true) == .play)
        #expect(video.seen(1, allowed: true) == nil)
        #expect(video.seen(0.4, allowed: true) == .pause)
        #expect(video.seen(0.5, allowed: true) == .play)
        // Back from the background, it plays on; paused by the contact, it waits for them.
        video.interrupted()
        #expect(video.seen(1, allowed: true) == .play)
        video.stopped()
        #expect(video.seen(1, allowed: true) == nil)
        video.played()
        #expect(video.seen(0, allowed: true) == .pause)
        #expect(video.seen(1, allowed: true) == .play)
    }

    @Test func aVideoTheContactStartsPausesOnceNoneOfItShows() {
        var video = VideoPlayback(autoplay: false)
        #expect(video.seen(1, allowed: true) == nil)
        video.played()
        #expect(video.seen(0.1, allowed: true) == nil)
        #expect(video.seen(0, allowed: true) == .pause)
        #expect(video.seen(1, allowed: true) == nil)
    }

    @Test func aLinkThatMayNotOpenStopsTheActionsAfterIt() throws {
        let harness = try DisplayHarness(inAppDelivery("m1", root: button("go", [action("openUrl", ["url": .string("http://example.com")]), action("dismiss")])))
        harness.display.activate("go", [.openUrl("http://example.com"), .dismiss])
        #expect(harness.gone == nil)
        harness.display.activate("go", [.openUrl("exampleapp://cart"), .dismiss])
        #expect(harness.actions.opened == ["exampleapp://cart"])
        #expect(harness.gone == .closed)
    }

    /// Such as a catalog item's card.
    @Test(arguments: ["row", "column"]) func pressingACardOpensItsLinkAndReportsItsClick(type: String) throws {
        let card = component(type, [
            "id": .string("item-1"), "label": .string("Blue shoes"), "children": .array([text("Blue shoes")]),
            "actions": .array([action("openUrl", ["url": .string("https://example.com/shoes")])]),
        ])
        let delivery = inAppDelivery("m1", root: column([card]))
        let read = try #require(message(delivery).steps[0].root.all.first { $0.id == "item-1" })
        let actions: [Action]?
        switch read.kind {
        case .row(let container), .column(let container): actions = container.actions
        default: actions = nil
        }
        let harness = try DisplayHarness(delivery)
        harness.display.activate("item-1", try #require(actions))
        #expect(harness.actions.opened == ["https://example.com/shoes"])
        let clicks = harness.reports.filter { $0.type == .clicked }
        #expect(clicks.map(\.componentId) == ["item-1"])
        #expect(harness.gone == nil)
    }

    @Test func anAppActionNeedsTheAppsHandler() throws {
        let harness = try DisplayHarness(inAppDelivery("m1"))
        let run: [Action] = [.performAction(action: "openChat", value: "billing"), .dismiss]
        harness.display.activate("chat", run)
        #expect(harness.gone == nil)
        harness.actions.handlesActions = true
        harness.display.activate("chat", run)
        #expect(harness.actions.performed == [KiroraInAppAction(action: "openChat", value: "billing", messageId: "m1", dispatchId: "campaign_1")])
        #expect(harness.gone == .closed)
    }

    @Test func anUnlistedVimeoVideoKeepsItsHash() throws {
        func source(_ url: String) throws -> Video.Source? {
            let video = component("video", [
                "id": .string("v"), "src": .string(url), "poster": .string("https://example.com/p.jpg"),
                "label": .string("Tour"), "width": .int(1280), "height": .int(720),
            ])
            guard case .video(let video) = try message(inAppDelivery("m1", root: video)).steps[0].root.kind else { return nil }
            return video.source
        }
        #expect(try source("https://vimeo.com/76979871") == .vimeo("76979871", hash: nil))
        #expect(try source("https://vimeo.com/76979871/8272103f6e") == .vimeo("76979871", hash: "8272103f6e"))
        #expect(try source("https://player.vimeo.com/video/76979871?h=8272103f6e") == .vimeo("76979871", hash: "8272103f6e"))
        #expect(try source("https://vimeo.com/76979871?h=a%26b") == .vimeo("76979871", hash: nil))
    }

    @Test func aChoiceTheMessageNoLongerOffersIsForgotten() throws {
        func picker(_ id: String, multiple: Bool) -> JSONValue {
            component("choicePicker", [
                "questionId": .string(id), "label": .string("Pick"), "required": .bool(true), "multiple": .bool(multiple),
                "options": .array(["a", "b"].map { .object(["value": .string($0), "label": .string($0)]) }),
            ])
        }
        let raw = inAppDelivery("m1", fields: ["steps": .array([step("s1", column([picker("one", multiple: false), picker("many", multiple: true)]))])])
        let resume = InAppResume(path: ["s1"], displayId: "d1", locked: 0, completed: false, entries: [
            "one": .chosen([.string("gone")]), "many": .chosen([.string("gone"), .string("b")]),
            // A question this revision doesn't ask.
            "removed": .text("Ada"),
        ])
        let harness = try DisplayHarness(raw, resume: resume)
        #expect(harness.display.entry("one") == nil)
        #expect(harness.display.entry("many") == .chosen([.string("b")]))
        #expect(harness.display.entry("removed") == nil)
        harness.display.activate("send", [.submit])
        #expect(harness.gone == nil)
        #expect(harness.drawing.problems == [["Answer this question"]])
    }

    @Test func snoozesAndShowsTheNextMessage() throws {
        let snoozed = try DisplayHarness(inAppDelivery("m1"))
        snoozed.display.activate("later", [.snooze(3600)])
        #expect(snoozed.gone == .snoozed(3600))
        #expect(snoozed.reports.last?.type == .dismissed)
        #expect(snoozed.reports.last?.reason == "snoozed")

        let next = try DisplayHarness(inAppDelivery("m2"))
        next.display.activate("more", [.track(name: "Tapped More", properties: [:]), .showMessage])
        #expect(next.actions.tracked == ["Tapped More"])
        #expect(next.gone == .closed)
        #expect(next.followOns == ["more"])
    }

    @Test func goesBackAlongThePath() throws {
        let raw = inAppDelivery("m1", fields: ["steps": .array([
            step("s1", button("on", [action("goToStep", ["stepId": .string("s2")])])),
            step("s2", button("back", [action("back")])),
        ])])
        let harness = try DisplayHarness(raw)
        harness.display.activate("on", [.goToStep(stepId: "s2", branches: [])])
        harness.display.activate("back", [.back])
        #expect(harness.drawing.steps == ["s2", "s1"])
        #expect(harness.display.path == ["s1"])
    }

    @Test func aCountdownThatEndsBeforeTheMessageShowsClosesItAsItShows() throws {
        let message = try message(inAppDelivery("m1"))
        var reports: [NewInAppReport] = []
        var closed: InAppPresentation?
        let display = InAppDisplay(message, hooks: InAppDisplay.Hooks(
            actions: FakeActions(), report: { reports.append($0) }, gone: { closed = $0 }, followOn: { _ in }
        ))
        // Already at zero while the message is drawn, before it shows.
        display.countdownEnded()
        #expect(closed == nil)
        display.start(FakeDrawing())
        #expect(closed == .closed)
        #expect(reports.last?.type == .dismissed)
        #expect(reports.last?.reason == "autoDismiss")
    }

    @Test func anHTMLDocumentMayNotOpenALinkByItself() throws {
        let raw = inAppDelivery("m1", root: component("html", ["id": .string("h"), "html": .string("<p>Hi</p>"), "title": .string("Hi")]))
        let message = try #require({ if case .drawable(let m) = checked(raw, html: true) { return m } else { return nil } }())
        let actions = FakeActions()
        var closed: InAppPresentation?
        let display = InAppDisplay(message, hooks: InAppDisplay.Hooks(actions: actions, report: { _ in }, gone: { closed = $0 }, followOn: { _ in }), timing: DisplayTiming(settle: 0))
        display.start(FakeDrawing())
        let link: JSONValue = .object(["type": .string("openUrl"), "url": .string("https://example.com")])
        display.htmlAction("h", link, tapped: false)
        #expect(actions.opened.isEmpty)
        display.htmlAction("h", link, tapped: true)
        #expect(actions.opened == ["https://example.com"])
        // A question that isn't a choice of one adds nothing.
        display.htmlAction("h", .object([
            "type": .string("openUrl"), "url": .string("https://example.com"),
            "answerParameters": .array([.object(["name": .string("email"), "questionId": .string("email")])]),
        ]), tapped: true)
        #expect(actions.opened == ["https://example.com", "https://example.com"])
        // Submit isn't one a document may ask for.
        display.htmlAction("h", .object(["type": .string("submit")]), tapped: true)
        display.htmlAction("h", .object(["type": .string("dismiss")]), tapped: true)
        #expect(closed == .closed)
    }

    @Test func systemBackGoesToTheStepBeforeThenCloses() throws {
        let raw = inAppDelivery("m1", fields: ["steps": .array([
            step("s1", button("on", [action("goToStep", ["stepId": .string("s2")])])),
            step("s2", text("Two")),
        ])])
        let harness = try DisplayHarness(raw)
        harness.display.activate("on", [.goToStep(stepId: "s2", branches: [])])
        #expect(harness.display.systemBack())
        #expect(harness.display.path == ["s1"])
        #expect(harness.gone == nil)
        #expect(harness.display.systemBack())
        #expect(harness.gone == .closed)
        #expect(harness.types.contains(.dismissed))
    }

    @Test func systemBackClosesATooltipWithNoCloseControl() throws {
        let harness = try DisplayHarness(inAppDelivery("m1", mode: "tooltip", display: [
            "elementId": .string("tip"), "position": .string("top"), "closable": .bool(false),
        ]))
        #expect(harness.display.systemBack())
        #expect(harness.gone == .closed)
    }

    @Test func aTapOutsideClosesATooltipOrAMessageSetTo() throws {
        let tooltip: [String: JSONValue] = ["elementId": .string("tip"), "position": .string("top")]
        let tip = try DisplayHarness(inAppDelivery("m1", mode: "tooltip", display: tooltip))
        tip.display.tappedOutside()
        #expect(tip.gone == .closed)
        let modal = try DisplayHarness(inAppDelivery("m1"))
        modal.display.tappedOutside()
        #expect(modal.gone == nil)
        let entered = try DisplayHarness(inAppDelivery("m1", mode: "tooltip", display: tooltip, root: column([
            component("textField", ["questionId": .string("name"), "label": .string("Name"), "inputType": .string("text")]),
        ])))
        entered.display.entered("name", .text("Ada"))
        entered.display.tappedOutside()
        #expect(entered.gone == nil)
    }

    @Test func aMessageGoesBackToWaitingWhenTheAppLeavesItsScreen() async throws {
        let scene = InAppScene()
        scene.setScreen("Home")
        var gone: InAppPresentation?
        var hooks = InAppDisplay.Hooks(actions: FakeActions(), report: { _ in }, gone: { gone = $0 }, followOn: { _ in })
        hooks.scene = scene
        hooks.fits = { _ in scene.screen != "Checkout" }
        let display = InAppDisplay(try message(inAppDelivery("m1", mode: "banner")), hooks: hooks)
        scene.setScreen("Search")
        await settle(0.05)
        #expect(gone == nil)
        scene.setScreen("Checkout")
        await settle(0.05)
        #expect(gone == .putBack && display.isGone)
    }

    @Test func countsItsSteps() throws {
        let steps: JSONValue = .array([step("s1", text("One")), step("s2", text("Two"))])
        let dots = try message(inAppDelivery("m1", fields: ["steps": steps, "progress": .string("dots")]))
        #expect(dots.stepCount("s2")?.shown == "\u{25CB} \u{25CF}" && dots.stepCount("s2")?.spoken == "Step 2 of 2")
        let french = try message(inAppDelivery("m1", fields: ["steps": steps, "progress": .string("text"), "language": .string("fr")]))
        #expect(french.stepCount("s1")?.shown == "1 / 2")
        #expect(dots.place(2, of: 3) == "2 of 3" && french.place(2, of: 3) == "2 / 3")
        #expect(try message(inAppDelivery("m1", fields: ["progress": .string("dots")])).stepCount("s1") == nil)
    }

    @Test func eachVideoReportsAFailureOnce() throws {
        let harness = try DisplayHarness(inAppDelivery("m1"))
        for id in ["a", "a", "b"] { harness.display.videoFailed(id) }
        #expect(harness.reports.filter { $0.reason == "videoFailed" }.count == 2)
    }

    /// The device can sleep through a timer: the date is checked again on the way back.
    @Test func anExpiredMessageClosesWhenTheAppComesBack() throws {
        var closed: InAppPresentation?
        var hooks = InAppDisplay.Hooks(actions: FakeActions(), report: { _ in }, gone: { closed = $0 }, followOn: { _ in })
        hooks.expiresAt = Date().addingTimeInterval(0.1)
        let display = InAppDisplay(try message(inAppDelivery("m1")), hooks: hooks)
        let drawing = FakeDrawing()
        display.start(drawing)
        display.appVisible(false)
        // Holds the main thread, so its own timer can't close it first.
        Thread.sleep(forTimeInterval: 0.15)
        #expect(closed == nil)
        display.appVisible(true)
        #expect(closed == .closed)
    }

    @Test func anHTMLDocumentTracksAtMostTenEventsADisplay() throws {
        let raw = inAppDelivery("m1", root: component("html", ["id": .string("h"), "html": .string("<p>Hi</p>"), "title": .string("Hi")]))
        let message = try #require({ if case .drawable(let m) = checked(raw, html: true) { return m } else { return nil } }())
        let actions = FakeActions()
        let display = InAppDisplay(message, hooks: InAppDisplay.Hooks(actions: actions, report: { _ in }, gone: { _ in }, followOn: { _ in }))
        display.start(FakeDrawing())
        for index in 1...12 {
            display.htmlAction("h", .object(["type": .string("track"), "name": .string("Step \(index)")]), tapped: false)
        }
        #expect(actions.tracked == (1...10).map { "Step \($0)" })
    }

    /// Rules for another platform are left out, whatever they hold, but a message with only
    /// those still names screens, none of them here.
    @Test func rulesForOtherPlatformsNameNoScreen() throws {
        func screens(_ rules: [JSONValue]) throws -> ScreenRules? {
            try message(inAppDelivery("m1", root: text("Hi"), fields: ["pageRules": .object(["include": .array(rules)])])).screens
        }
        let web: JSONValue = .object(["platform": .string("web"), "value": .string("("), "match": .string("regex")])
        let onlyWeb = try screens([web])
        #expect(!onlyWeb.match("Home") && !onlyWeb.match(nil))
        let both = try screens([web, .object(["platform": .string("ios"), "value": .string("Home")])])
        #expect(both.match("Home") && !both.match("Checkout"))
        // A step with only those shows on no screen here, rather than on the message's.
        let steps: JSONValue = .array([step("s1", text("One"), ["pageRules": .object(["include": .array([web])])])])
        let tour = try message(inAppDelivery("m1", fields: ["steps": steps]))
        #expect(!tour.fits("s1", on: "Home"))
    }

    /// An unknown `atZero` decides what the countdown does, so its fallback is drawn instead.
    @Test func aCountdownWithAnUnknownEndDrawsItsFallback() throws {
        var fields: [String: JSONValue] = [
            "endsAt": .string("2027-01-02T00:00:00Z"), "atZero": .string("explode"),
            "labels": .object(["days": .string("d"), "hours": .string("h"), "minutes": .string("m"), "seconds": .string("s")]),
        ]
        guard case .unsupported = checked(inAppDelivery("m1", root: component("countdown", fields))) else {
            Issue.record("not unsupported")
            return
        }
        fields["fallback"] = text("Ends soon")
        _ = try message(inAppDelivery("m1", root: component("countdown", fields)))
    }

    @Test func halfOfItOrHalfTheScreenIsEnoughInView() {
        let card = CGSize(width: 300, height: 400)
        #expect(enoughInView(CGSize(width: 300, height: 200), of: card, screenHeight: 800))
        #expect(!enoughInView(CGSize(width: 300, height: 190), of: card, screenHeight: 800))
        // More than twice as tall as the screen: half of it never fits.
        let tall = CGSize(width: 300, height: 2000)
        #expect(enoughInView(CGSize(width: 300, height: 400), of: tall, screenHeight: 800))
        #expect(!enoughInView(CGSize(width: 300, height: 390), of: tall, screenHeight: 800))
        #expect(!enoughInView(.zero, of: tall, screenHeight: 0))
    }

    @Test func countsAsDisplayedAfterASecondInView() async throws {
        let harness = try DisplayHarness(inAppDelivery("m1"))
        harness.display.inView(true)
        #expect(!harness.types.contains(.displayed))
        #expect(await eventually { await MainActor.run { harness.types.contains(.displayed) } })
    }

    @Test func checkingTheSameVisibilityAgainDoesNotRestartTheWait() async throws {
        // An inline message is checked twice a second, in view each time.
        let harness = try DisplayHarness(inAppDelivery("m1"))
        for _ in 0..<25 {
            harness.display.inView(true)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(harness.types.contains(.displayed))
    }

    @Test func linksOnlyOpenForHttpsAndTheAppsSchemes() {
        #expect(mayOpen("https://example.com/a", linkSchemes: []) != nil)
        #expect(mayOpen("exampleapp://cart", linkSchemes: ["ExampleApp"]) != nil)
        #expect(mayOpen("http://example.com", linkSchemes: ["http"]) == nil)
        #expect(mayOpen("javascript:alert(1)", linkSchemes: ["javascript"]) == nil)
        #expect(mayOpen("mailto:ada@example.com", linkSchemes: []) == nil)
        #expect(mayOpen("https:///nohost", linkSchemes: []) == nil)
    }
}

struct InAppTooltipSideTests {
    private let screen = CGRect(x: 0, y: 0, width: 390, height: 800)
    private let size = CGSize(width: 280, height: 120)

    private func side(_ preferred: String, _ element: CGRect, rightToLeft: Bool = false) -> TooltipSide {
        TooltipPlace.side(preferred, rightToLeft: rightToLeft, element: element, size: size, screen: screen)
    }

    @Test func usesTheSideItNamesWhereItFits() {
        let middle = CGRect(x: 170, y: 380, width: 50, height: 40)
        #expect(side("top", middle) == .top)
        #expect(side("bottom", middle) == .bottom)
    }

    @Test func aSideFitsWithTheGapAndTheEdgeMargin() {
        // 146 above: the tooltip, the 14 gap and the 12 margin, exactly.
        #expect(side("top", CGRect(x: 170, y: 146, width: 50, height: 40)) == .top)
        // One point short: the side with the most room, below.
        #expect(side("top", CGRect(x: 170, y: 145, width: 50, height: 40)) == .bottom)
    }

    @Test func otherwiseTheSideWithTheMostRoom() {
        // Near the top: no room above, so below.
        let nearTop = CGRect(x: 170, y: 20, width: 50, height: 40)
        #expect(side("top", nearTop) == .bottom)
        // Near the bottom: auto goes above.
        let nearBottom = CGRect(x: 170, y: 720, width: 50, height: 40)
        #expect(side("auto", nearBottom) == .top)
        #expect(side("bottom", nearBottom) == .top)
        // A narrow screen has no room beside, so above or below, wherever there's more.
        let low = CGRect(x: 170, y: 500, width: 50, height: 40)
        #expect(side("end", low) == .top)
    }

    @Test func startAndEndFollowTheLanguage() {
        let wide = CGRect(x: 0, y: 0, width: 1000, height: 400)
        let element = CGRect(x: 475, y: 180, width: 50, height: 40)
        #expect(TooltipPlace.side("start", rightToLeft: false, element: element, size: size, screen: wide) == .left)
        #expect(TooltipPlace.side("start", rightToLeft: true, element: element, size: size, screen: wide) == .right)
        #expect(TooltipPlace.side("end", rightToLeft: false, element: element, size: size, screen: wide) == .right)
    }

    @Test func staysInsideTheScreensMargins() {
        // Beside the left edge: centred on its element would go off screen.
        let corner = TooltipPlace.beside(CGRect(x: 0, y: 380, width: 40, height: 40), preferred: "top", rightToLeft: false, size: size, screen: screen)
        #expect(corner.side == .top && corner.frame == CGRect(x: 12, y: 246, width: 280, height: 120))
        // Never taller than the screen has room for.
        let tall = TooltipPlace.beside(CGRect(x: 170, y: 380, width: 50, height: 40), preferred: "top", rightToLeft: false, size: CGSize(width: 280, height: 2000), screen: screen)
        #expect(tall.frame.minY == 12 && tall.frame.maxY == 788)
        #expect(TooltipPlace.width(in: CGRect(x: 0, y: 0, width: 200, height: 400)) == 176)
    }
}

struct InAppParsingTests {
    @Test func addressesTakeWhatBrowsersDo() {
        #expect(httpsAddress(.string("https://example.com/a?b=c%20d")) == "https://example.com/a?b=c%20d")
        #expect(lenientURL("https://example.com/a|b%20c")?.absoluteString == "https://example.com/a%7Cb%20c")
        #expect(lenientURL("https://example.com/ü?q=%C3%BC#a")?.absoluteString == "https://example.com/%C3%BC?q=%C3%BC#a")
        #expect(lenientURL("mailto:help@example.com")?.absoluteString == "mailto:help@example.com")
        #expect(httpsAddress(.string("https://example.com/a b")) == nil)
        #expect(httpsAddress(.string("http://example.com")) == nil)
    }

    @Test func parsingKeepsTypesAndRefusesDeepNesting() throws {
        let parsed = try JSONValue.parse(Data(#"{"a":[1,1.5,true,null,"x"]}"#.utf8))
        #expect(parsed == .object(["a": .array([.int(1), .double(1.5), .bool(true), .null, .string("x")])]))
        func nested(_ depth: Int) -> Data { Data((String(repeating: "[", count: depth) + String(repeating: "]", count: depth)).utf8) }
        #expect((try? JSONValue.parse(nested(20))) != nil)
        #expect((try? JSONValue.parse(nested(200))) == nil)
    }

    @Test func aScreenPatternTooSlowToTryHoldsTheMessageBack() throws {
        let rule = try #require(ScreenRule(value: "^(a+)+$", regex: true))
        let only: ScreenRules? = ScreenRules(include: [rule], exclude: nil)
        let except: ScreenRules? = ScreenRules(include: nil, exclude: [rule])
        #expect(only.match("aaaa"))
        #expect(except.match("Home"))
        let slow = String(repeating: "a", count: 40) + "!"
        let started = uptime()
        #expect(!only.match(slow))
        #expect(!except.match(slow))
        #expect(uptime() - started < 2)
    }
}
