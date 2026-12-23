import Foundation
import Testing
@testable import Kirora

// The in-app fixtures the server checks against, copied from the omnichannel repo's
// `test/fixtures/` into `Tests/Fixtures/`. Copy them again when the server adds cases.

private let fixtures = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures")

private func files(_ folder: String) throws -> [URL] {
    try FileManager.default.contentsOfDirectory(at: fixtures.appendingPathComponent(folder), includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "json" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
}

/// One of the server's fixtures, by its path in `Tests/Fixtures/`.
func fixture(_ path: String) throws -> JSONValue { try read(fixtures.appendingPathComponent(path)) }

private func read(_ url: URL) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
}

private func checked(_ raw: JSONValue) -> InAppCheckResult {
    InAppMessage.check(raw, allowed: InAppAllowed(html: true, push: true))
}

/// The outcome in a word or two, for a failure's message.
private func outcome(_ result: InAppCheckResult) -> String {
    switch result {
    case .drawable: return "drawable"
    case .invalid: return "invalid"
    case .unsupported(let feature): return "unsupported (\(feature))"
    }
}

struct InAppFixtureTests {
    @Test func readsEveryTypedPhoneNumber() throws {
        guard case .array(let cases) = try read(fixtures.appendingPathComponent("in-app-phone-numbers/cases.json")) else {
            Issue.record("cases.json isn't a list")
            return
        }
        #expect(!cases.isEmpty)
        for item in cases {
            let country = try #require(item["country"]?.stringValue), typed = try #require(item["typed"]?.stringValue)
            let code = try #require(item["code"]?.stringValue)
            #expect(phoneNumber(typed, country: .init(letters: country, code: code)) == item["answer"]?.stringValue, "\(country) \(typed)")
        }
    }

    /// Every SDK opens the same link for the same answers (correction 25).
    @Test func addsAnswersToEveryLink() throws {
        guard case .array(let cases) = try fixture("in-app-answer-links/cases.json"), !cases.isEmpty else { Issue.record("no cases"); return }
        for item in cases {
            let url = try #require(item["url"]?.stringValue), parameters = try #require(item["answerParameters"].flatMap(AnswerParameter.list))
            let opened = link(url, adding: parameters.compactMap { parameter in
                let answer = item["answers"]?[parameter.questionId]
                return (answer?.stringValue ?? answer?.intValue.map(String.init)).map { (parameter.name, $0) }
            })
            #expect(opened == item["opens"]?.stringValue, "\(item["case"]?.stringValue ?? "")")
            // What the app is handed is that link too, not encoded twice.
            #expect(mayOpen(opened, linkSchemes: ["acme"])?.absoluteString == opened)
        }
    }

    @Test func drawsEveryComponentCase() throws {
        let folder = try files("in-app-conformance")
        #expect(!folder.isEmpty)
        for file in folder {
            guard case .array(let cases) = try read(file) else { Issue.record("\(file.lastPathComponent) isn't a list"); continue }
            for item in cases {
                guard case .object(let fields) = item, case .string(let name)? = fields["case"], let component = fields["component"] else {
                    Issue.record("\(file.lastPathComponent): a case without its name or component")
                    continue
                }
                let raw = inAppDelivery("m", root: .object(["type": .string("column"), "children": .array([component])]))
                guard case .drawable = checked(raw) else {
                    Issue.record("\(file.lastPathComponent) \(name): \(outcome(checked(raw)))")
                    continue
                }
            }
        }
    }

    @Test func readsEveryDelivery() throws {
        // What only a web page draws (format 13.4) comes out unsupported here.
        let webOnly = ["branching-survey.json": "unsupported (cornerBanner)", "tooltip-video.json": "unsupported (scrollPercent)"]
        for file in try files("in-app-format") {
            let raw = try read(file)
            let name = file.lastPathComponent
            if raw["display"]?["mode"]?.stringValue == "inbox" {
                let entry = try? InboxEntry.read(.object(["delivery": raw]))
                #expect(entry != nil, "\(name)")
                #expect(entry?.iconColor == raw["display"]?["iconColor"]?.stringValue)
                #expect(entry?.iconBackgroundColor == raw["display"]?["iconBackgroundColor"]?.stringValue)
                continue
            }
            let result = outcome(checked(raw))
            #expect(result == webOnly[name] ?? "drawable", "\(name): \(result)")
        }
    }

    /// Values from a later format: one that decides what happens needs its component's
    /// fallback, or the message is unsupported; one of looks is left out. Never invalid.
    @Test func handlesValuesItDoesntKnow() throws {
        let file = fixtures.appendingPathComponent("in-app-unknown-values/cases.json")
        guard case .array(let cases) = try read(file), !cases.isEmpty else { Issue.record("no cases"); return }
        for item in cases {
            guard let delivery = item["delivery"], let expected = item["expected"]?.stringValue else {
                Issue.record("a case without its delivery or expected outcome")
                continue
            }
            let result = outcome(checked(delivery))
            #expect(result.hasPrefix(expected == "unsupported" ? "unsupported" : "drawable"), "\(item["case"]?.stringValue ?? ""): \(result)")
        }
    }

    @Test func refusesWhatTheServerRefuses() throws {
        let folder = try files("in-app-format-refused")
        #expect(!folder.isEmpty)
        for file in folder {
            guard case .object(let fields) = try read(file), let delivery = fields["delivery"] else {
                Issue.record("\(file.lastPathComponent) has no delivery")
                continue
            }
            let result = outcome(checked(delivery))
            #expect(result == "invalid", "\(file.lastPathComponent): \(result)")
        }
    }
}
