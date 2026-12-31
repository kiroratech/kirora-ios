import Foundation
import Testing
@_spi(Wrapper) @testable import Kirora

struct EventStreamParserTests {
    @Test func readsEventsAcrossChunksAndLineEndings() throws {
        var parser = EventStreamParser()
        var events: [StreamEvent] = []
        for chunk in ["event: conn", "ected\r", "\ndata: {\"a\":", "1}\r\n\r\n: ping\n\n", "data: one\ndata: two\r\r", "event: x\n\n"] {
            events += try parser.feed(Data(chunk.utf8))
        }
        // A comment, and an event with no data, send nothing; data lines join with \n.
        #expect(events == [
            StreamEvent(name: "connected", data: "{\"a\":1}"),
            StreamEvent(name: "message", data: "one\ntwo"),
        ])
    }

    @Test func readsTheSameWhicheverWayTheBytesAreSplit() throws {
        let text = "event: a\r\ndata: 1\r\rdata: two\rdata: lines\n\n: ping\r\n\r\nevent: b\ndata: 3\n\n"
        let bytes = Array(text.utf8)
        var whole = EventStreamParser()
        let expected = try whole.feed(Data(bytes))
        #expect(expected.map(\.name) == ["a", "message", "b"])
        for size in 1...7 {
            var parser = EventStreamParser()
            var events: [StreamEvent] = []
            for start in stride(from: 0, to: bytes.count, by: size) {
                events += try parser.feed(Data(bytes[start..<min(start + size, bytes.count)]))
            }
            #expect(events == expected, "in chunks of \(size)")
        }
    }

    @Test func keepsAMultiByteCharacterSplitBetweenChunks() throws {
        var parser = EventStreamParser()
        let bytes = Array("data: café\n\n".utf8)
        let split = bytes.firstIndex(of: 0xC3)! + 1
        var events = try parser.feed(Data(bytes[..<split]))
        events += try parser.feed(Data(bytes[split...]))
        #expect(events == [StreamEvent(name: "message", data: "café")])
    }

    @Test func refusesALineThatNeverEnds() {
        var parser = EventStreamParser()
        #expect(throws: EventStreamParser.LineTooLong.self) {
            _ = try parser.feed(Data(repeating: 0x61, count: EventStreamParser.maxLineBytes + 1))
        }
    }
}

struct InAppStreamTests {
    private func signedIn(_ app: TestApp, _ subject: String = "u1") async throws -> Kirora {
        let kirora = app.start(trackSessions: false)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken(subject))
        return kirora
    }

    @Test func noPresenterNoStream() async throws {
        let app = TestApp()
        let kirora = app.start(trackSessions: false)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        await settle()
        #expect(app.server.streams.isEmpty)
        #expect(kirora.inApp == nil)
    }

    @Test func connectsInTheForegroundWithTheUsualHeaders() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        let kirora = app.start(trackSessions: false)
        try await kirora.identify(userToken("u1"))
        await settle()
        // Not before the app is in the foreground.
        #expect(app.server.streams.isEmpty)
        app.lifecycle.fire(.launched)
        let stream = try #require(await app.server.stream(0))
        let request = stream.request
        #expect(request.method == "POST")
        #expect(request.path == "/client/v1/in-app/connect")
        #expect(request.headers["Kirora-Client-Key"] == "kirora_pk_test")
        #expect(request.headers["Kirora-SDK"] == sdkName)
        #expect(request.headers["Accept"] == "text/event-stream")
        #expect(request.token == userToken("u1"))
        #expect(request.body?["sdk"] == .object([
            "platform": .string("ios"), "sdkVersion": .string(sdkIdentity.current.releaseVersion), "format": .string("1.0"), "placements": .array([]),
            "app": .object(["platform": .string("ios"), "version": .string("2.4.0")]),
        ]))
        #expect(request.body?["stateVersion"] == nil)
    }

    @Test(arguments: [nil, "", " "]) func anAppWithoutAVersionLeavesItOut(version: String?) async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        app.deviceInfo.appVersion = { version }
        _ = try await signedIn(app)
        let stream = try #require(await app.server.stream(0))
        #expect(stream.request.body?["sdk"]?["sdkVersion"] == .string(sdkIdentity.current.releaseVersion))
        #expect(stream.request.body?["sdk"]?["app"] == nil)
    }

    @Test func keepsTheStateVersionOnlyAfterReady() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        let kirora = try await signedIn(app)
        let first = try #require(await app.server.stream(0))
        first.send("connected", connectedEvent())
        first.send("delivery", inAppDelivery("m1"))
        // Cut off before `ready`: the next connect sends no version.
        first.close()
        let second = try #require(await app.server.stream(1))
        #expect(second.request.body?["stateVersion"] == nil)
        second.send("connected", connectedEvent(streamId: "stream_2"))
        second.send("ready", .object(["stateVersion": .int(7)]))
        #expect(await eventually { await kirora.inApp!.inApp.currentStateVersion == 7 })
        second.close()
        let third = try #require(await app.server.stream(2))
        #expect(third.request.body?["stateVersion"] == .int(7))
    }

    @Test func theInboxPanelHearsLoadingFailedAndReady() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        // The first connect fails, as without a network.
        let failures = Locked(1)
        app.server.answer { request in
            guard request.path == "/client/v1/in-app/connect" else { return nil }
            return failures.withLock { left in
                guard left > 0 else { return nil }
                left -= 1
                return FakeAnswer.networkError
            }
        }
        let heard = Locked<[InboxStatus]>([])
        // Listening before the sign-in, so nothing is missed however slow the machine is.
        let kirora = app.start(trackSessions: false)
        let watching = kirora.inAppListeners.watchInboxStatus { status in heard.withLock { $0.append(status) } }
        defer { watching.remove() }
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        #expect(await eventually { heard.current.last == .failed })
        #expect(heard.current == [.off, .loading, .failed])
        // "Try again" connects at once.
        kirora.retryInbox()
        let stream = try #require(await app.server.stream(0))
        // Heard before Kirora answers: on a busy machine the two would arrive as one.
        #expect(await eventually { heard.current.last == .loading })
        stream.send("connected", connectedEvent())
        stream.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { heard.current.last == .ready })
        #expect(heard.current == [.off, .loading, .failed, .loading, .ready])
    }

    /// Without an error: Kirora closed the stream, or it went quiet.
    @Test(arguments: [false, true]) func theInboxFailsToLoadWhenTheStreamEndsBeforeItsReady(quiet: Bool) async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        // The next connect waits for "Try again".
        app.inAppTiming.reconnect = 60
        app.inAppTiming.maxRetry = 60
        if quiet { app.inAppTiming.quiet = 0.2 }
        let heard = Locked<[InboxStatus]>([])
        let kirora = try await signedIn(app)
        let watching = kirora.inAppListeners.watchInboxStatus { status in heard.withLock { $0.append(status) } }
        defer { watching.remove() }
        let first = try #require(await app.server.stream(0))
        first.send("connected", connectedEvent())
        if !quiet { first.close() }
        #expect(await eventually { heard.current.last == .failed })
        kirora.retryInbox()
        let next = try #require(await app.server.stream(1))
        next.send("connected", connectedEvent())
        next.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { heard.current.contains(.ready) })
    }

    @Test func theInboxSaysItsOfflineOnceTheStreamStaysDown() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        app.inAppTiming.offline = 0.2
        // After the first stream, connects fail, as without a network, until let through.
        let down = Locked(false)
        app.server.answer { request in
            guard request.path == "/client/v1/in-app/connect", down.current else { return nil }
            return FakeAnswer.networkError
        }
        let heard = Locked<[InboxStatus]>([])
        let kirora = try await signedIn(app)
        let watching = kirora.inAppListeners.watchInboxStatus { status in heard.withLock { $0.append(status) } }
        defer { watching.remove() }
        let first = try #require(await app.server.stream(0))
        first.send("connected", connectedEvent())
        first.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { heard.current.last == .ready })
        down.withLock { $0 = true }
        first.close()
        #expect(await eventually { heard.current.last == .offline })
        down.withLock { $0 = false }
        let next = try #require(await app.server.stream(1))
        next.send("connected", connectedEvent())
        next.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { heard.current.last == .ready })
    }

    @Test func aRestartSendsTheVersionWithTheMessagesItDescribes() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        var kirora = try await signedIn(app)
        let stream = try #require(await app.server.stream(0))
        // Not confirmed: no stream id yet when it arrives, and the test holds Confirm.
        app.server.answer { $0.path.hasSuffix("/confirm") ? .ok(.object(["decision": .string("notYet"), "retryAt": .string("2027-06-01T00:00:00.000Z")])) : nil }
        stream.send("delivery", inAppDelivery("m1"))
        stream.send("connected", connectedEvent())
        stream.send("ready", .object(["stateVersion": .int(3)]))
        #expect(await eventually { await kirora.inApp!.inApp.currentStateVersion == 3 })
        await kirora.inApp!.run(.background)
        kirora.destroy()
        await settle()

        kirora = try await signedIn(app)
        let next = try #require(await app.server.stream(1))
        #expect(next.request.body?["stateVersion"] == .int(3))
        #expect(await kirora.inApp!.inApp.heldMessageIds == ["m1"])
    }

    @Test func confirmsThenShowsAndNeverShowsAClosedMessageAgain() async throws {
        let app = TestApp()
        let presenter = FakePresenter()
        app.inAppPresenter = presenter
        _ = try await signedIn(app)
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        stream.send("delivery", inAppDelivery("m1"), chunks: 5)
        #expect(await eventually { presenter.shownIds == ["m1"] })
        let confirm = try #require(app.server.requests("POST", "/client/v1/in-app/messages/m1/confirm").first)
        #expect(confirm.body == .object(["revision": .int(1), "streamId": .string("stream_1")]))
        presenter.end("m1", .closed)
        // Sent again (a reconnect's full state): discarded, as it was closed.
        stream.send("delivery", inAppDelivery("m1"))
        await settle()
        #expect(presenter.shownIds == ["m1"])
        #expect(app.server.requests("POST", "/client/v1/in-app/messages/m1/confirm").count == 1)
    }

    @Test func showsOneAtATimeByPriority() async throws {
        let app = TestApp()
        let presenter = FakePresenter()
        app.inAppPresenter = presenter
        _ = try await signedIn(app)
        let stream = try #require(await app.server.stream(0))
        stream.send("delivery", inAppDelivery("low", priority: 300_000_000_000))
        stream.send("delivery", inAppDelivery("high", priority: 100_000_000_000))
        stream.send("connected", connectedEvent())
        #expect(await eventually { presenter.shownIds == ["high"] })
        await settle()
        #expect(presenter.shownIds == ["high"])
        presenter.end("high")
        #expect(await eventually { presenter.shownIds == ["high", "low"] })
    }

    @Test func followsConfirmsAnswers() async throws {
        let app = TestApp()
        let presenter = FakePresenter()
        app.inAppPresenter = presenter
        let kirora = try await signedIn(app)
        app.server.answer { request in
            switch request.path {
            case "/client/v1/in-app/messages/later/confirm":
                return .ok(.object(["decision": .string("notYet"), "retryAt": .string("2027-01-01T00:00:00.300Z"), "serverTime": .string("2027-01-01T00:00:00.000Z")]))
            case "/client/v1/in-app/messages/gone/confirm":
                return .ok(.object(["decision": .string("doNotShow")]))
            case "/client/v1/in-app/messages/revised/confirm":
                return .ok(.object(["decision": .string("showRevised"), "delivery": inAppDelivery("revised", revision: 2)]))
            default:
                return nil
            }
        }
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        stream.send("delivery", inAppDelivery("gone"))
        #expect(await eventually { await kirora.inApp!.inApp.heldMessageIds.isEmpty })
        stream.send("delivery", inAppDelivery("revised"))
        #expect(await eventually { presenter.shown.map(\.revision) == [2] })
        presenter.end("revised")
        stream.send("delivery", inAppDelivery("later"))
        // Asked again only once Kirora's retryAt has passed.
        #expect(await eventually { app.server.requests("POST", "/client/v1/in-app/messages/later/confirm").count == 1 })
        await settle(0.1)
        #expect(app.server.requests("POST", "/client/v1/in-app/messages/later/confirm").count == 1)
        #expect(await eventually { app.server.requests("POST", "/client/v1/in-app/messages/later/confirm").count >= 2 })
    }

    @Test func aRetryAtAlreadyPastStillWaits() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        app.inAppTiming.retry = 0.5
        let kirora = try await signedIn(app)
        defer { withExtendedLifetime(kirora) {} }
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        app.server.answer { $0.path.hasSuffix("/confirm")
            ? .ok(.object(["decision": .string("notYet"), "retryAt": .string("2027-01-01T00:00:00.000Z"), "serverTime": .string("2027-01-01T00:01:00.000Z")])) : nil }
        func asked() -> Int { app.server.requests("POST", "/client/v1/in-app/messages/m1/confirm").count }
        stream.send("delivery", inAppDelivery("m1"))
        #expect(await eventually { asked() == 1 })
        await settle(0.2)
        #expect(asked() == 1)
        #expect(await eventually { asked() == 2 })
    }

    @Test func aRecallTakesDownTheMessageOnScreenButNotItsInboxMessage() async throws {
        let app = TestApp()
        let presenter = FakePresenter()
        app.inAppPresenter = presenter
        let kirora = try await signedIn(app)
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent(unreadCount: 1))
        stream.send("inbox", .object(["delivery": inboxDelivery("i1", dispatchId: "campaign_9"), "read": .bool(false), "deletable": .bool(true)]))
        stream.send("ready", .object(["stateVersion": .int(1)]))
        stream.send("delivery", inAppDelivery("m1", dispatchId: "campaign_9"))
        #expect(await eventually { presenter.shownIds == ["m1"] })
        #expect(await kirora.inApp!.inApp.inbox.entries.keys.sorted() == ["i1"])
        stream.send("recall", .object(["dispatchId": .string("campaign_9")]))
        #expect(await eventually { presenter.removed == ["m1"] })
        await kirora.inApp!.run(.flush)
        #expect(await kirora.inApp!.inApp.inbox.entries.keys.sorted() == ["i1"])
        #expect(await kirora.inApp!.inApp.inbox.unreadCount == 1)
        // It goes when Kirora says so.
        stream.send("inboxState", .object(["messageIds": .array([.string("i1")]), "deleted": .bool(true), "unreadCount": .int(0)]))
        #expect(await eventually { await kirora.inApp!.inApp.inbox.entries.isEmpty })
        #expect(await kirora.inApp!.inApp.inbox.unreadCount == 0)
        // Closed for good: sent again, it isn't shown.
        stream.send("delivery", inAppDelivery("m1", dispatchId: "campaign_9"))
        await settle()
        #expect(presenter.shownIds == ["m1"])
    }

    @Test func aFullConnectReplacesTheInbox() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        let kirora = try await signedIn(app)
        let first = try #require(await app.server.stream(0))
        first.send("connected", connectedEvent(unreadCount: 2))
        first.send("inbox", .object(["delivery": inboxDelivery("old"), "read": .bool(false)]))
        first.send("inbox", .object(["delivery": inboxDelivery("kept"), "read": .bool(false)]))
        first.send("ready", .object(["stateVersion": .int(1)]))
        first.send("inboxState", .object(["messageIds": .array([.string("kept")]), "read": .bool(true), "unreadCount": .int(1)]))
        #expect(await eventually { await kirora.inApp!.inApp.inbox.entries["kept"]?.read == true })
        first.close()
        // Deleted while the device was away: the next full state leaves it out.
        let second = try #require(await app.server.stream(1))
        second.send("connected", connectedEvent(streamId: "stream_2", unreadCount: 0))
        second.send("inbox", .object(["delivery": inboxDelivery("kept"), "read": .bool(true)]))
        second.send("ready", .object(["stateVersion": .int(2)]))
        #expect(await eventually { await kirora.inApp!.inApp.inbox.entries.keys.sorted() == ["kept"] })
        #expect(await kirora.inApp!.inApp.inbox.unreadCount == 0)
    }

    @Test func reportsAnInvalidOrUnsupportedMessage() async throws {
        let app = TestApp()
        let presenter = FakePresenter()
        app.inAppPresenter = presenter
        _ = try await signedIn(app)
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        var broken = inAppDelivery("bad")
        if case .object(var fields) = broken {
            fields["steps"] = .array([])
            broken = .object(fields)
        }
        stream.send("delivery", broken)
        stream.send("delivery", inAppDelivery("corner", mode: "banner", position: "bottomEnd"))
        // The app hasn't set `allowCustomHtml`.
        stream.send("delivery", inAppDelivery("custom", root: .object([
            "type": .string("html"), "id": .string("h"), "html": .string("<p>Hi</p>"), "title": .string("Hi"),
        ])))
        #expect(await eventually { reported(app).count == 3 })
        #expect(reported(app).map { $0["type"] } == [.string("failed"), .string("unsupported"), .string("unsupported")])
        #expect(reported(app)[2]["feature"] == .string("html"))
        #expect(reported(app)[0]["reason"] == .string("invalid"))
        #expect(reported(app)[1]["feature"] == .string("cornerBanner"))
        #expect(presenter.shown.isEmpty)
    }

    @Test func closesInTheBackgroundAndConnectsAgainInTheForeground() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        _ = try await signedIn(app)
        let first = try #require(await app.server.stream(0))
        app.lifecycle.fire(.background)
        #expect(await eventually { first.ended })
        await settle()
        #expect(app.server.streams.count == 1)
        app.lifecycle.fire(.foreground)
        #expect(await app.server.stream(1) != nil)
    }

    @Test func aStreamGoneQuietIsOpenedAgain() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        app.inAppTiming.quiet = 0.6
        _ = try await signedIn(app)
        let first = try #require(await app.server.stream(0))
        first.send("connected", connectedEvent())
        // Pings keep it open.
        for _ in 0..<4 {
            await sleep(seconds: 0.1)
            first.ping()
        }
        #expect(!first.ended)
        #expect(await eventually { first.ended })
        #expect(await app.server.stream(1) != nil)
    }

    @Test func waitsAsKiroraAsksBeforeReconnecting() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        _ = try await signedIn(app)
        let first = try #require(await app.server.stream(0))
        first.send("connected", connectedEvent())
        first.send("reconnect", .object(["delayMs": .int(400)]))
        first.close()
        await settle(0.25)
        #expect(app.server.streams.count == 1)
        #expect(await app.server.stream(1) != nil)
    }

    @Test func stopsWhenInAppIsTurnedOffOrThisSDKIsRefused() async throws {
        for answer in [FakeAnswer.error(403, "IN_APP_DISABLED"), .validationError(fields: ["kirora-sdk"], in: "headers")] {
            let app = TestApp()
            app.inAppPresenter = FakePresenter()
            app.server.answer { $0.path == "/client/v1/in-app/connect" ? answer : nil }
            _ = try await signedIn(app)
            #expect(await eventually { app.server.requests("POST", "/client/v1/in-app/connect").count == 1 })
            await settle(0.3)
            #expect(app.server.requests("POST", "/client/v1/in-app/connect").count == 1)
            // Not even back in the foreground.
            app.lifecycle.fire(.foreground)
            await settle(0.2)
            #expect(app.server.requests("POST", "/client/v1/in-app/connect").count == 1)
        }
    }

    @Test func aRefusedTokenIsRefreshedOnceForTheStream() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        let refused = Locked(false)
        app.server.answer { request in
            guard request.path == "/client/v1/in-app/connect", request.token == userToken("u1") else { return nil }
            refused.withLock { $0 = true }
            return .error(401, "UNAUTHORIZED")
        }
        let kirora = app.start(fetchUserToken: { userToken("u1", issuedAt: 1_799_999_500) }, trackSessions: false)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        let stream = try #require(await app.server.stream(0))
        #expect(refused.current)
        #expect(stream.request.token == userToken("u1", issuedAt: 1_799_999_500))
    }

    /// The old token's refusal comes after the same user signed in again with a new one.
    @Test func aLateRefusalDoesntStopTheNewSignInsStream() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        app.server.answer { request in
            guard request.path == "/client/v1/in-app/connect", request.token == userToken("u1") else { return nil }
            var refused = FakeAnswer.error(401, "UNAUTHORIZED")
            refused.delay = 0.3
            return refused
        }
        let kirora = app.start(trackSessions: false)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        #expect(await eventually { app.server.requests("POST", "/client/v1/in-app/connect").count == 1 })
        try await kirora.identify(userToken("u1", issuedAt: 1_799_999_500))
        let stream = try #require(await app.server.stream(0))
        #expect(stream.request.token == userToken("u1", issuedAt: 1_799_999_500))
    }

    @Test func aTokenThatCouldntBeFetchedIsAskedForAgain() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        app.server.answer { request in
            guard request.path == "/client/v1/in-app/connect", request.token == userToken("u1") else { return nil }
            return .error(401, "UNAUTHORIZED")
        }
        let asked = Locked(0)
        let kirora = app.start(fetchUserToken: {
            if asked.withLock({ $0 += 1; return $0 }) == 1 { throw URLError(.notConnectedToInternet) }
            return userToken("u1", issuedAt: 1_799_999_500)
        }, trackSessions: false)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        let stream = try #require(await app.server.stream(0))
        #expect(stream.request.token == userToken("u1", issuedAt: 1_799_999_500))
        #expect(asked.current >= 2)
    }

    @Test func aRefusalWhoseWordsAreCutOffStillRefreshesTheToken() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        app.server.answer { request in
            guard request.path == "/client/v1/in-app/connect", request.token == userToken("u1") else { return nil }
            var refused = FakeAnswer.error(401, "UNAUTHORIZED")
            refused.cutOff = true
            return refused
        }
        let kirora = app.start(fetchUserToken: { userToken("u1", issuedAt: 1_799_999_500) }, trackSessions: false)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        let stream = try #require(await app.server.stream(0))
        #expect(stream.request.token == userToken("u1", issuedAt: 1_799_999_500))
    }

    @Test func logoutForgetsTheUsersMessagesAndTakesDownWhatsOnScreen() async throws {
        let app = TestApp()
        let presenter = FakePresenter()
        app.inAppPresenter = presenter
        let kirora = try await signedIn(app)
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        stream.send("delivery", inAppDelivery("m1"))
        stream.send("delivery", inAppDelivery("m2", priority: 900_000_000_000))
        stream.send("ready", .object(["stateVersion": .int(4)]))
        #expect(await eventually { presenter.shownIds == ["m1"] })
        #expect(await eventually { await kirora.inApp!.inApp.currentStateVersion == 4 })
        await kirora.logout()
        // Off screen by the time logout() returns.
        #expect(presenter.removed == ["m1"])
        #expect(await eventually { stream.ended })
        #expect(await kirora.inApp!.inApp.heldMessageIds.isEmpty)
        // The next user connects with nothing of the last one's.
        try await kirora.identify(userToken("u2"))
        let next = try #require(await app.server.stream(1))
        #expect(next.request.body?["stateVersion"] == nil)
        #expect(next.request.token == userToken("u2"))
    }
}

extension InAppStreamTests {
    @Test func aLogoutTakesTheMessageDownBeforeWaitingForItsEvents() async throws {
        let app = TestApp()
        let presenter = FakePresenter()
        app.inAppPresenter = presenter
        let kirora = try await signedIn(app)
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        stream.send("delivery", inAppDelivery("m1"))
        #expect(await eventually { presenter.shownIds == ["m1"] })
        // A slow network: the logout's last send takes a while.
        app.server.answer { $0.path == "/client/v1/events/batch" ? FakeAnswer(status: 200, body: nil, delay: 1) : nil }
        kirora.track("Signed Out")
        let logout = Task { await kirora.logout() }
        #expect(await eventually { presenter.removed == ["m1"] })
        #expect(app.server.completedRequests.filter { $0.path == "/client/v1/events/batch" }.isEmpty)
        await logout.value
    }

    @Test func aLogoutWithNobodySignedInForgetsTheLastUsersMessages() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        var kirora = try await signedIn(app)
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        stream.send("delivery", inAppDelivery("m1", priority: 900_000_000_000))
        stream.send("ready", .object(["stateVersion": .int(3)]))
        #expect(await eventually { await kirora.inApp!.inApp.currentStateVersion == 3 })
        await kirora.inApp!.run(.background)
        kirora.destroy()
        await settle()
        // Relaunched: the app restored its own session and logs out before identify().
        kirora = app.start(trackSessions: false)
        app.lifecycle.fire(.launched)
        await kirora.logout()
        try await kirora.identify(userToken("u1"))
        let next = try #require(await app.server.stream(1))
        #expect(next.request.body?["stateVersion"] == nil)
        #expect(await kirora.inApp!.inApp.heldMessageIds.isEmpty)
    }

    /// B's sign-in is under way as the logout begins, and lands during it: A, whose messages
    /// are still here, goes too.
    @Test func aLogoutDuringAnotherUsersSignInForgetsTheLastUsersMessages() async throws {
        let app = TestApp()
        let presenter = FakePresenter()
        app.inAppPresenter = presenter
        let kirora = app.start(fetchUserToken: {
            try await Task.sleep(nanoseconds: 200_000_000)
            return userToken("B")
        }, trackSessions: false)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("A"))
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        stream.send("delivery", inAppDelivery("m1"))
        #expect(await eventually { presenter.shownIds == ["m1"] })
        let signIn = Task { try? await kirora.identify() }
        await settle(0.05)
        await kirora.logout()
        await signIn.value
        #expect(presenter.onScreen.isEmpty)
        let inApp = kirora.inApp!.inApp
        #expect(await !inApp.hasInbox)
        #expect(await inApp.heldMessageIds.isEmpty)
        #expect(app.server.streams.count == 1)
    }

    @Test func aLogoutDuringASignInAfterARelaunchForgetsWhatWasSaved() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        var kirora = try await signedIn(app)
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        stream.send("delivery", inAppDelivery("m1"))
        stream.send("ready", .object(["stateVersion": .int(3)]))
        #expect(await eventually { await kirora.inApp!.inApp.currentStateVersion == 3 })
        await kirora.inApp!.run(.background)
        await kirora.inApp!.file.writesDone()
        kirora.destroy()
        await settle()
        kirora = app.start(fetchUserToken: {
            try await Task.sleep(nanoseconds: 200_000_000)
            return userToken("u1")
        }, trackSessions: false)
        app.lifecycle.fire(.launched)
        let relaunched = kirora
        let signIn = Task { try? await relaunched.identify() }
        await settle(0.05)
        await kirora.logout()
        await signIn.value
        try await kirora.identify(userToken("u1"))
        let next = try #require(await app.server.stream(1))
        #expect(next.request.body?["stateVersion"] == nil)
        #expect(await kirora.inApp!.inApp.heldMessageIds.isEmpty)
    }

    @Test func aLogoutClosesTheInbox() async throws {
        let app = TestApp()
        let presenter = FakePresenter()
        app.inAppPresenter = presenter
        let kirora = try await signedIn(app)
        kirora.openInbox()
        #expect(await eventually { presenter.inboxOpened.current == 1 })
        await kirora.logout()
        #expect(presenter.inboxOpened.current == 0)
    }

    @Test func aStreamCutOffMidSyncKeepsTheInboxItHad() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        let kirora = try await signedIn(app)
        let first = try #require(await app.server.stream(0))
        first.send("connected", connectedEvent(unreadCount: 1))
        first.send("inbox", .object(["delivery": inboxDelivery("kept"), "read": .bool(false)]))
        first.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { await kirora.inApp!.inApp.inbox.entries.keys.sorted() == ["kept"] })
        first.close()
        // Cut off between connected and ready.
        let second = try #require(await app.server.stream(1))
        second.send("connected", connectedEvent(streamId: "stream_2", unreadCount: 2))
        second.send("inbox", .object(["delivery": inboxDelivery("half"), "read": .bool(false)]))
        await settle()
        second.close()
        // Nothing changed since: a new message joins the inbox at once.
        let third = try #require(await app.server.stream(2))
        third.send("connected", connectedEvent(streamId: "stream_3", unchanged: true))
        third.send("inbox", .object(["delivery": inboxDelivery("live"), "read": .bool(false)]))
        #expect(await eventually { await kirora.inApp!.inApp.inbox.entries.keys.sorted() == ["kept", "live"] })
    }

    @Test func anotherUserSigningInTakesDownTheLastUsersMessage() async throws {
        let app = TestApp()
        let presenter = FakePresenter()
        app.inAppPresenter = presenter
        let kirora = try await signedIn(app)
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        stream.send("delivery", inAppDelivery("m1"))
        #expect(await eventually { presenter.shownIds == ["m1"] })
        try await kirora.identify(userToken("u2"))
        #expect(await eventually { presenter.removed == ["m1"] })
        let next = try #require(await app.server.stream(1))
        #expect(next.request.token == userToken("u2"))
        #expect(stream.ended)
    }
}

struct InAppReportTests {
    private func showing(_ app: TestApp, requireTrackingConsent: Bool = false) async throws -> (Kirora, FakePresenter) {
        let presenter = FakePresenter()
        app.inAppPresenter = presenter
        let kirora = app.start(requireTrackingConsent: requireTrackingConsent, trackSessions: false)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        stream.send("delivery", inAppDelivery("m1"))
        #expect(await eventually { presenter.shownIds == ["m1"] })
        return (kirora, presenter)
    }

    @Test func sendsReportsAndForgetsThoseKiroraAnswered() async throws {
        let app = TestApp()
        let (kirora, presenter) = try await showing(app)
        presenter.report("m1", .displayed)
        presenter.report("m1", .clicked)
        #expect(await eventually { reported(app).count == 2 })
        let report = reported(app)[0]
        #expect(report["type"] == .string("displayed"))
        #expect(report["messageId"] == .string("m1"))
        #expect(report["displayId"] == .string("d1"))
        #expect(report["revision"] == .int(1))
        #expect(report["reportId"]?.stringValue.map(isFormatId) == true)
        #expect(report["occurredAt"]?.stringValue.flatMap(parseServerTime) != nil)
        #expect(await eventually { kirora.inAppReportsWaiting == 0 })
    }

    @Test func aLogoutBeforeIdentifyForgetsTheLastUsersUnsentReports() async throws {
        let app = TestApp()
        app.server.answer { $0.path == "/client/v1/in-app/reports" ? .networkError : nil }
        let (first, presenter) = try await showing(app)
        presenter.report("m1", .displayed)
        #expect(await eventually { first.inAppReportsWaiting == 1 })
        await first.inApp!.run(.background)
        first.destroy()
        await settle()
        // Relaunched: the app restored its own session and logs out before identify().
        app.inAppPresenter = FakePresenter()
        let kirora = app.start(trackSessions: false)
        app.lifecycle.fire(.launched)
        await kirora.logout()
        #expect(kirora.inAppReportsWaiting == 0)
    }

    @Test func resendsAfterAFailureUntilAnswered() async throws {
        let app = TestApp()
        let failures = Locked(2)
        app.server.answer { request in
            guard request.path == "/client/v1/in-app/reports" else { return nil }
            return failures.withLock { left in
                defer { left -= 1 }
                return left > 0 ? .error(503, "UNAVAILABLE") : nil
            }
        }
        let (kirora, presenter) = try await showing(app)
        presenter.report("m1", .displayed)
        #expect(await eventually { app.server.requests("POST", "/client/v1/in-app/reports").count == 3 })
        let ids = app.server.requests("POST", "/client/v1/in-app/reports").compactMap { reportsIn($0).first?["reportId"]?.stringValue }
        #expect(Set(ids).count == 1)
        #expect(await eventually { kirora.inAppReportsWaiting == 0 })
    }

    @Test func aReportTooLargeToSendHoldsBackNoOther() async throws {
        let app = TestApp()
        let allWait = Locked(false)
        let accepted = Locked<[String]>([])
        app.server.answer { request in
            guard request.path == "/client/v1/in-app/reports" else { return nil }
            let types = reportsIn(request).compactMap { $0["type"]?.stringValue }
            if types.contains("clicked") { return .error(413, "PAYLOAD_TOO_LARGE") }
            accepted.withLock { $0 += types }
            // The rest are added meanwhile, so they go in one batch.
            return FakeAnswer(status: 200, body: nil, canAnswer: { allWait.current })
        }
        let (kirora, presenter) = try await showing(app)
        presenter.report("m1", .displayed)
        presenter.report("m1", .clicked)
        presenter.report("m1", .dismissed)
        #expect(await eventually { kirora.inAppReportsWaiting == 3 })
        allWait.withLock { $0 = true }
        #expect(await eventually { kirora.inAppReportsWaiting == 0 })
        #expect(accepted.current == ["displayed", "dismissed"])
    }

    @Test func withoutConsentOnlyWhatTheContactEnteredIsSent() async throws {
        let app = TestApp()
        let (kirora, presenter) = try await showing(app, requireTrackingConsent: true)
        presenter.report("m1", .displayed)
        presenter.report("m1", .clicked)
        presenter.report("m1", .clicked, ownEntry: true)
        presenter.report("m1", .answered)
        presenter.report("m1", .dismissed)
        #expect(await eventually { reported(app).count == 2 })
        await settle()
        #expect(reported(app).map { $0["type"] } == [.string("clicked"), .string("answered")])
        // Nothing seen before consent was kept, so a yes later sends none of it.
        kirora.setTrackingConsent(true)
        await kirora.inApp!.reports.flush()
        #expect(reported(app).count == 2)
    }

    @Test func logoutForgetsUnsentReports() async throws {
        let app = TestApp()
        app.server.answer { $0.path == "/client/v1/in-app/reports" ? .networkError : nil }
        let (kirora, presenter) = try await showing(app)
        presenter.report("m1", .displayed)
        #expect(await eventually { kirora.inAppReportsWaiting == 1 })
        await kirora.logout()
        #expect(kirora.inAppReportsWaiting == 0)
    }
}

/// Every in-app report Kirora received, in order.
private func reported(_ app: TestApp) -> [JSONValue] {
    app.server.requests("POST", "/client/v1/in-app/reports").flatMap(reportsIn)
}

private func reportsIn(_ request: SentRequest) -> [JSONValue] {
    if case .array(let reports)? = request.body?["reports"] { return reports }
    return []
}

/// An inbox message (format 5.6).
private func inboxDelivery(_ messageId: String, dispatchId: String = "campaign_2") -> JSONValue {
    .object([
        "format": .string("1.0"), "messageId": .string(messageId), "dispatchId": .string(dispatchId),
        "revision": .int(1), "priority": .int(200_000_000_000), "expiresAt": .string("2027-02-01T00:00:00Z"),
        "language": .string("en"), "direction": .string("ltr"),
        "display": .object([
            "mode": .string("inbox"), "title": .string("Your order shipped"), "sentAt": .string("2026-12-30T10:00:00Z"),
        ]),
    ])
}

extension Kirora {
    /// In-app reports waiting on the device.
    var inAppReportsWaiting: Int { inApp?.reports.waitingCount ?? 0 }
}

/// When and where messages show, messages asked for, the inbox, and the app's listeners.
struct InAppShowingTests {
    private func signedIn(_ app: TestApp, options: (inout KiroraOptions) -> Void = { _ in }) async throws -> (Kirora, FakeStream) {
        let kirora = app.start(trackSessions: false, options: options)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        return (kirora, stream)
    }

    /// Kirora shows `delivery` when asked for one on demand.
    private func answerShow(_ app: TestApp, _ delivery: JSONValue) {
        app.server.answer { request in
            request.path == "/client/v1/in-app/show"
                ? .ok(.object(["decision": .string("show"), "delivery": delivery]))
                : nil
        }
    }

    private func withPresenter() -> (TestApp, FakePresenter) {
        let app = TestApp()
        let presenter = FakePresenter()
        app.inAppPresenter = presenter
        return (app, presenter)
    }

    @Test func waitsForTheScreenItsRulesName() async throws {
        let (app, presenter) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        stream.send("delivery", inAppDelivery("m1", fields: ["pageRules": .object([
            "include": .array([.object(["platform": .string("ios"), "value": .string("Check*")])]),
        ])]))
        await settle()
        #expect(presenter.shownIds.isEmpty)
        kirora.trackScreenView("Home")
        await settle()
        #expect(presenter.shownIds.isEmpty)
        kirora.trackScreenView("Checkout")
        #expect(await eventually { presenter.shownIds == ["m1"] })
    }

    @Test func waitsWhenTheAppLeavesItsScreenWhileKiroraConfirms() async throws {
        let (app, presenter) = withPresenter()
        app.server.answer { request in
            guard request.path.hasSuffix("/confirm") else { return nil }
            var answer = FakeAnswer.ok(.object(["decision": .string("show")]))
            answer.delay = 0.3
            return answer
        }
        let (kirora, stream) = try await signedIn(app)
        kirora.trackScreenView("Checkout")
        stream.send("delivery", inAppDelivery("m1", fields: ["pageRules": .object([
            "include": .array([.object(["platform": .string("ios"), "value": .string("Check*")])]),
        ])]))
        #expect(await eventually { !app.server.requests("POST", "/client/v1/in-app/messages/m1/confirm").isEmpty })
        kirora.trackScreenView("Home")
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(presenter.shownIds.isEmpty)
        kirora.trackScreenView("Checkout")
        #expect(await eventually { presenter.shownIds == ["m1"] })
    }

    @Test func waitsForItsEventButNotTheMessagesOwn() async throws {
        let (app, presenter) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        stream.send("delivery", inAppDelivery("m1", fields: ["trigger": .object([
            "event": .string("Order Completed"),
            "where": .array([.object(["property": .string("total"), "operator": .string("gte"), "value": .int(50)])]),
        ])]))
        await settle()
        kirora.track("Order Completed", properties: ["total": 20])
        await settle()
        #expect(presenter.shownIds.isEmpty)
        kirora.track("Order Completed", properties: ["total": 75])
        #expect(await eventually { presenter.shownIds == ["m1"] })
    }

    @Test func showsNothingWhilePaused() async throws {
        let (app, presenter) = withPresenter()
        let (kirora, stream) = try await signedIn(app, options: { $0.inApp = KiroraInAppOptions(startPaused: true) })
        stream.send("delivery", inAppDelivery("m1"))
        await settle()
        #expect(presenter.shownIds.isEmpty)
        #expect(app.server.requests("POST", "/client/v1/in-app/messages/m1/confirm").isEmpty)
        kirora.resumeInApp()
        #expect(await eventually { presenter.shownIds == ["m1"] })
    }

    @Test func aMessageWaitsWhileTheInboxIsOpen() async throws {
        let (app, presenter) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        kirora.inApp?.post(.inboxOpen(true))
        stream.send("delivery", inAppDelivery("m1"))
        await settle()
        #expect(presenter.shownIds.isEmpty)
        // Closing the inbox doesn't undo the app's own pause.
        kirora.pauseInApp()
        kirora.inApp?.post(.inboxOpen(false))
        await settle()
        #expect(presenter.shownIds.isEmpty)
        kirora.resumeInApp()
        #expect(await eventually { presenter.shownIds == ["m1"] })
    }

    @Test func aDelayCountsWhileMessagesArePaused() async throws {
        let (app, presenter) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        kirora.pauseInApp()
        stream.send("delivery", inAppDelivery("m1", display: ["delay": .object(["value": .int(1), "unit": .string("seconds")])]))
        // Its second passes while paused: it shows as soon as messages resume.
        try await Task.sleep(nanoseconds: 1_300_000_000)
        #expect(presenter.shownIds.isEmpty)
        kirora.resumeInApp()
        #expect(await eventually(0.6) { presenter.shownIds == ["m1"] })
    }

    @Test func turnedOffMeansNoStream() async throws {
        let (app, _) = withPresenter()
        let kirora = app.start(trackSessions: false, options: { $0.inApp = .off })
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        await settle()
        #expect(app.server.streams.isEmpty)
        #expect(kirora.inApp == nil)
    }

    @Test func oneMessageAtATimeInEachPlace() async throws {
        let (app, presenter) = withPresenter()
        let (_, stream) = try await signedIn(app)
        stream.send("delivery", inAppDelivery("modal1", priority: 100_000_000_000))
        stream.send("delivery", inAppDelivery("modal2", priority: 200_000_000_000))
        stream.send("delivery", inAppDelivery("banner", mode: "banner"))
        #expect(await eventually { Set(presenter.onScreen) == ["modal1", "banner"] })
        presenter.end("modal1")
        #expect(await eventually { Set(presenter.onScreen) == ["modal2", "banner"] })
    }

    @Test func anInlineMessageWaitsForItsPlacementAndSaysSoAtItsEnd() async throws {
        let (app, presenter) = withPresenter()
        let (_, stream) = try await signedIn(app)
        // Expires half a second after Kirora's time at connect.
        stream.send("delivery", inAppDelivery("spot", mode: "inline", expiresAt: "2027-01-01T00:00:00.500Z"))
        #expect(await eventually { reported(app).contains { $0["reason"] == .string("placementMissing") } })
        #expect(presenter.shownIds.isEmpty)

        stream.send("delivery", inAppDelivery("home", mode: "inline"))
        await settle()
        #expect(presenter.shownIds.isEmpty)
        app.inAppScene.setPlacement("home", count: 1)
        #expect(await eventually { presenter.shownIds == ["home"] })
        // Kirora hears of the new placement while connected.
        #expect(await eventually { app.server.requests("PUT", "/client/v1/in-app/sdk-details").last?.body?["placements"] == .array([.string("home")]) })
        #expect(app.server.requests("PUT", "/client/v1/in-app/sdk-details").last?.body?["app"]?["version"] == .string("2.4.0"))
    }

    @Test func aPlacementFoundWhileConnectingIsSentOnceConnected() async throws {
        let (app, _) = withPresenter()
        let (_, stream) = try await signedIn(app)
        #expect(stream.request.body?["sdk"]?["placements"] == .array([]))
        app.inAppScene.setPlacement("home", count: 1)
        await settle(0.2)
        stream.send("connected", connectedEvent())
        #expect(await eventually { app.server.requests("PUT", "/client/v1/in-app/sdk-details").last?.body?["placements"] == .array([.string("home")]) })
    }

    /// Kirora refuses the whole Connect for an id it doesn't take.
    @Test func aPlacementIdKiroraWouldRefuseIsNeverSent() async throws {
        let (app, _) = withPresenter()
        for id in ["", "home banner", "caf\u{e9}", String(repeating: "a", count: 65), "home"] { app.inAppScene.setPlacement(id, count: 1) }
        let (_, stream) = try await signedIn(app)
        #expect(stream.request.body?["sdk"]?["placements"] == .array([.string("home")]))
    }

    @Test func showsACampaignOnDemand() async throws {
        let (app, presenter) = withPresenter()
        app.server.answer { request in
            request.path == "/client/v1/in-app/show"
                ? .ok(.object(["decision": .string("show"), "delivery": inAppDelivery("help"), "serverTime": .string("2027-01-01T00:00:00.000Z")]))
                : nil
        }
        let (kirora, _) = try await signedIn(app)
        #expect(await eventually { await kirora.inApp!.inApp.isStreamOpen })
        try await kirora.showMessage("campaign_help")
        #expect(await eventually { presenter.shownIds == ["help"] })
        let asked = try #require(app.server.requests("POST", "/client/v1/in-app/show").first)
        #expect(asked.body == .object(["campaignId": .string("campaign_help"), "streamId": .string("stream_1")]))
        // Already confirmed: not asked again.
        #expect(app.server.requests("POST", "/client/v1/in-app/messages/help/confirm").isEmpty)
    }

    @Test func askingAgainForAMessageOnScreenDoesntDrawItTwice() async throws {
        let (app, presenter) = withPresenter()
        answerShow(app, inAppDelivery("help"))
        let (kirora, _) = try await signedIn(app)
        #expect(await eventually { await kirora.inApp!.inApp.isStreamOpen })
        try await kirora.showMessage("campaign_help")
        #expect(await eventually { presenter.shownIds == ["help"] })
        // Kirora answers the same message again, as it does for a second tap or a retry.
        try await kirora.showMessage("campaign_help")
        await settle()
        #expect(presenter.shown.count == 1)
    }

    @Test func askingForAMessageBeforeTheStreamConnectsWaitsForIt() async throws {
        let (app, presenter) = withPresenter()
        answerShow(app, inAppDelivery("help"))
        let kirora = app.start(trackSessions: false)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        // Asked for just after sign-in: it waits for the stream, then asks with it.
        let asked = Task { try await kirora.showMessage("campaign_help") }
        let stream = try #require(await app.server.stream(0))
        await settle()
        #expect(!app.server.requests.contains { $0.path == "/client/v1/in-app/show" })
        stream.send("connected", connectedEvent())
        try await asked.value
        let show = try #require(app.server.requests.first { $0.path == "/client/v1/in-app/show" })
        #expect(show.body?["streamId"] == .string("stream_1"))
        #expect(await eventually { presenter.shownIds == ["help"] })
    }

    @Test func askingForAMessageBeforeSignInIsForWhoeverSignsInNext() async throws {
        let (app, presenter) = withPresenter()
        answerShow(app, inAppDelivery("help"))
        let kirora = app.start(trackSessions: false)
        app.lifecycle.fire(.launched)
        // Nobody signed in yet: it waits for the next sign-in, as a link opened before it does.
        let asked = Task { try await kirora.showMessage("campaign_help") }
        await settle()
        try await kirora.identify(userToken("u1"))
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        try await asked.value
        let show = try #require(app.server.requests.first { $0.path == "/client/v1/in-app/show" })
        #expect(show.token == userToken("u1"))
        #expect(await eventually { presenter.shownIds == ["help"] })
    }

    @Test func askingForAMessageWithNoStreamGivesUpQuietly() async throws {
        let (app, presenter) = withPresenter()
        app.inAppTiming.streamWait = 0.3
        answerShow(app, inAppDelivery("help"))
        let kirora = app.start(trackSessions: false)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        // The stream never connects: after the wait, nothing is asked and nothing throws.
        try await kirora.showMessage("campaign_help")
        #expect(!app.server.requests.contains { $0.path == "/client/v1/in-app/show" })
        #expect(presenter.shownIds.isEmpty)
    }

    @Test func askingForAMessageRightAfterAnotherSignInAsksAsThem() async throws {
        let (app, _) = withPresenter()
        answerShow(app, inAppDelivery("help"))
        let (kirora, _) = try await signedIn(app)
        #expect(await eventually { await kirora.inApp!.inApp.isStreamOpen })
        try await kirora.identify(userToken("u2"))
        let asked = Task { try await kirora.showMessage("campaign_help") }
        // Their own stream: the first user's is gone.
        let second = try #require(await app.server.stream(1))
        second.send("connected", connectedEvent(streamId: "stream_2"))
        try await asked.value
        let shows = app.server.requests.filter { $0.path == "/client/v1/in-app/show" }
        #expect(shows.count == 1)
        #expect(shows.first?.token == userToken("u2"))
        #expect(shows.first?.body?["streamId"] == .string("stream_2"))
    }

    @Test func askingForAMessageRightAfterAPauseAsksNothing() async throws {
        let (app, presenter) = withPresenter()
        answerShow(app, inAppDelivery("help"))
        let (kirora, _) = try await signedIn(app)
        #expect(await eventually { await kirora.inApp!.inApp.isStreamOpen })
        // Paused just before: showMessage comes after the pause.
        kirora.pauseInApp()
        try await kirora.showMessage("campaign_help")
        await settle()
        #expect(presenter.shownIds.isEmpty)
        #expect(!app.server.requests.contains { $0.path == "/client/v1/in-app/show" })
    }

    @Test func aMessageAlreadyWaitingShowsWhenAskedFor() async throws {
        let (app, presenter) = withPresenter()
        let waiting = inAppDelivery("help", fields: ["trigger": .object(["event": .string("Help Opened")])])
        answerShow(app, waiting)
        let (kirora, stream) = try await signedIn(app)
        #expect(await eventually { await kirora.inApp!.inApp.isStreamOpen })
        // Held from the stream, waiting for its event, not on screen.
        stream.send("delivery", waiting)
        #expect(await eventually { await kirora.inApp!.inApp.heldMessageIds == ["help"] })
        #expect(presenter.shownIds.isEmpty)
        // Asked for: Kirora answers the same revision, and it shows now.
        try await kirora.showMessage("campaign_help")
        #expect(await eventually { presenter.shownIds == ["help"] })
    }

    @Test func aMessageClosedEarlierShowsAgainWhenAskedFor() async throws {
        let (app, presenter) = withPresenter()
        answerShow(app, inAppDelivery("help"))
        let (kirora, stream) = try await signedIn(app)
        #expect(await eventually { await kirora.inApp!.inApp.isStreamOpen })
        try await kirora.showMessage("campaign_help")
        #expect(await eventually { presenter.onScreen == ["help"] })
        presenter.end("help", .closed)
        await settle()
        // Pressed again: Kirora hasn't heard of the close, and answers the same message.
        try await kirora.showMessage("campaign_help")
        #expect(await eventually { presenter.shown.count == 2 })
        presenter.end("help", .closed)
        await settle()
        // From the stream, a message closed stays closed.
        stream.send("delivery", inAppDelivery("help", revision: 2))
        await settle()
        #expect(presenter.shown.count == 2)
    }

    @Test func aMessageAskedForOnDemandShowsOnAnyScreen() async throws {
        let (app, presenter) = withPresenter()
        let checkoutOnly = inAppDelivery("help", fields: ["pageRules": .object([
            "include": .array([.object(["platform": .string("ios"), "value": .string("Checkout")])]),
        ])])
        answerShow(app, checkoutOnly)
        let (kirora, _) = try await signedIn(app)
        kirora.trackScreenView("Home")
        #expect(await eventually { await kirora.inApp!.inApp.isStreamOpen })
        try await kirora.showMessage("campaign_help")
        #expect(await eventually { presenter.shownIds == ["help"] })
        // Its rules name another screen: on demand, they don't apply.
        #expect(presenter.showing("help")?.fits("s1") == true)
    }

    @Test func theInboxListenersHearTheWorkspacesLookWhenItArrives() async throws {
        let (app, _) = withPresenter()
        let kirora = app.start(trackSessions: false)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        let stream = try #require(await app.server.stream(0))
        let heard = Locked(0)
        let registration = kirora.addInboxListener { _ in heard.withLock { $0 += 1 } }
        defer { registration.remove() }
        #expect(await eventually { heard.current == 1 })
        // No messages either side: only the look is new.
        stream.send("connected", .object([
            "streamId": .string("stream_1"), "serverTime": .string("2027-01-01T00:00:00.000Z"),
            "unchanged": .bool(false), "unreadCount": .int(0),
            "inbox": .object(["settings": .object(["icon": .string("envelope")]), "theme": testTheme]),
        ]))
        stream.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { heard.current >= 2 })
        #expect(kirora.inAppListeners.look?.icon == "envelope")
    }

    @Test func theInboxHearsANewThemeAtOnce() async throws {
        let (app, _) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        stream.send("connected", .object([
            "streamId": .string("stream_1"), "serverTime": .string("2027-01-01T00:00:00.000Z"),
            "unchanged": .bool(false), "unreadCount": .int(0),
            "inbox": .object(["settings": .object([:]), "theme": testTheme]),
        ]))
        stream.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { kirora.inAppListeners.look != nil })
        let heard = Locked(0)
        let registration = kirora.addInboxListener { _ in heard.withLock { $0 += 1 } }
        defer { registration.remove() }
        #expect(await eventually { heard.current == 1 })
        kirora.setInboxTheme(KiroraInboxTheme(colors: ["accent": "#000000"], mode: .dark))
        // The button and an open panel draw again with it.
        #expect(await eventually { heard.current == 2 })
        #expect(kirora.inAppListeners.look?.theme.colors["accent"]?.dark == RGBA(hex: "#000000"))
        #expect(kirora.inAppListeners.look?.colorScheme == .dark)
        // The same theme again changes nothing; none goes back to the workspace's.
        kirora.setInboxTheme(KiroraInboxTheme(colors: ["accent": "#000000"], mode: .dark))
        kirora.setInboxTheme(nil)
        #expect(await eventually { heard.current == 3 })
        #expect(kirora.inAppListeners.look?.colorScheme == .system)
    }

    /// The words come from Kirora, so an app opened offline still needs the last ones.
    @Test func theInboxsWordsAreSavedForTheNextLaunch() async throws {
        let (app, _) = withPresenter()
        let (first, stream) = try await signedIn(app)
        stream.send("connected", .object([
            "streamId": .string("stream_1"), "serverTime": .string("2027-01-01T00:00:00.000Z"),
            "unchanged": .bool(false), "unreadCount": .int(0),
            "inbox": .object(["settings": .object(["labels": .object(["offline": .object(["en": .string("No connection")])])]), "theme": testTheme]),
        ]))
        stream.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { InboxLook.words(.offline, first.inAppListeners.look, languages: ["en"]) == "No connection" })
        await first.inApp?.run(.flush)
        first.destroy()
        app.server.answer { $0.path == "/client/v1/in-app/connect" ? .error(503, "DOWN") : nil }
        let second = app.start(trackSessions: false)
        app.lifecycle.fire(.launched)
        try await second.identify(userToken("u1"))
        #expect(await eventually { InboxLook.words(.offline, second.inAppListeners.look, languages: ["en"]) == "No connection" })
    }

    /// An inbox in the app's screen shows while it's loading, so the theme can't wait.
    @Test func theInboxThemeAppliesBeforeTheWorkspacesLookArrives() {
        let (app, _) = withPresenter()
        let kirora = app.start(trackSessions: false, options: { $0.inboxTheme = KiroraInboxTheme(colors: ["accent": "#0F7B5F"], mode: .dark) })
        let look = kirora.inAppListeners.look
        #expect(look?.colorScheme == .dark)
        #expect(look?.theme.colors["accent"]?.light == RGBA(hex: "#0F7B5F"))
        #expect(look?.theme.colors["background"]?.dark == .black)
        kirora.setInboxTheme(nil)
        #expect(kirora.inAppListeners.look == nil)
    }

    @Test func theInboxFollowsTheColorSchemeUnlessItsThemeHasAMode() async {
        let (app, _) = withPresenter()
        let kirora = app.start(trackSessions: false, options: { $0.colorScheme = .dark })
        func scheme() -> KiroraColorScheme? { kirora.inAppListeners.look?.colorScheme }
        #expect(scheme() == .dark)
        // A theme without a mode leaves it; one with a mode wins, `system` included.
        kirora.setInboxTheme(KiroraInboxTheme(colors: ["accent": "#000000"]))
        #expect(scheme() == .dark)
        kirora.setInboxTheme(KiroraInboxTheme(mode: .system))
        #expect(scheme() == .system)
        kirora.setInboxTheme(KiroraInboxTheme(mode: .light))
        #expect(scheme() == .light)
        kirora.setInboxTheme(nil)
        #expect(scheme() == .dark)
        // The button and an open panel draw again with a new one, once.
        let heard = Locked(0)
        let registration = kirora.addInboxListener { _ in heard.withLock { $0 += 1 } }
        defer { registration.remove() }
        #expect(await eventually { heard.current == 1 })
        kirora.setColorScheme(.light)
        kirora.setColorScheme(.light)
        #expect(await eventually { heard.current == 2 })
        #expect(scheme() == .light)
        // Back to the device's, with nothing else set: no look of the app's.
        kirora.setColorScheme(.system)
        #expect(await eventually { heard.current == 3 })
        #expect(kirora.inAppListeners.look == nil)
    }

    @Test func theInboxsWordsFollowTheAppsLanguage() async throws {
        let (app, _) = withPresenter()
        let (kirora, stream) = try await signedIn(app, options: { $0.language = "fr-CA" })
        stream.send("connected", .object([
            "streamId": .string("stream_1"), "serverTime": .string("2027-01-01T00:00:00.000Z"),
            "unchanged": .bool(false), "unreadCount": .int(0),
            "inbox": .object(["settings": .object(["labels": .object(["title": .object([
                "en": .string("Messages"), "fr": .string("Boîte"), "pt": .string("Caixa"), "pt-BR": .string("Mensagens"),
                "he": .string("הודעות"),
            ])])]), "theme": testTheme]),
        ]))
        stream.send("ready", .object(["stateVersion": .int(1)]))
        func title() -> String { InboxLook.words(.title, kirora.inAppListeners.look) }
        #expect(await eventually { title() == "Boîte" })
        let heard = Locked(0)
        let registration = kirora.addInboxListener { _ in heard.withLock { $0 += 1 } }
        defer { registration.remove() }
        #expect(await eventually { heard.current == 1 })
        // The button and an open panel draw again with a new one, once.
        kirora.setLanguage("pt-BR")
        kirora.setLanguage("pt-BR")
        #expect(await eventually { heard.current == 2 })
        #expect(title() == "Mensagens")
        // No words in it: English, not the phone's next language.
        kirora.setLanguage("ja")
        #expect(title() == "Messages")
        // None, or not a language tag: the language the app is shown in.
        for language in [nil, "", " fr", "pt_BR", "French (France)", "fr-", "f", "en-a", "x-private"] {
            kirora.setLanguage("fr")
            kirora.setLanguage(language)
            #expect(kirora.inAppListeners.look?.language == nil, "\(language ?? "nil")")
        }
        for language in ["fr", "zh-Hant-TW", "es-419", "ar-u-nu-latn"] {
            kirora.setLanguage(language)
            #expect(kirora.inAppListeners.look?.language == language)
        }
        // A code since changed finds the words under the new one.
        kirora.setLanguage("iw-IL")
        #expect(title() == "הודעות")
    }

    @Test func aMessageOnScreenTakesANewColorScheme() async throws {
        let (app, presenter) = withPresenter()
        let (kirora, stream) = try await signedIn(app, options: { $0.colorScheme = .light })
        stream.send("connected", connectedEvent())
        stream.send("delivery", inAppDelivery("m1"))
        #expect(await eventually { presenter.showing("m1") != nil })
        #expect(presenter.showing("m1")?.colorScheme() == .light)
        kirora.setColorScheme(.dark)
        #expect(presenter.showing("m1")?.colorScheme() == .dark)
        #expect(await eventually { presenter.colorSchemeChanges.current == 1 })
        // The same message, still up: neither drawn again nor taken off.
        #expect(presenter.shownIds == ["m1"])
        #expect(presenter.onScreen == ["m1"])
    }

    @Test func theInboxThemeFromTheOptionsApplies() async throws {
        let (app, _) = withPresenter()
        let (kirora, stream) = try await signedIn(app, options: { $0.inboxTheme = KiroraInboxTheme(baseFontSize: 14) })
        stream.send("connected", .object([
            "streamId": .string("stream_1"), "serverTime": .string("2027-01-01T00:00:00.000Z"),
            "unchanged": .bool(false), "unreadCount": .int(0),
            "inbox": .object(["settings": .object([:]), "theme": testTheme]),
        ]))
        #expect(await eventually { kirora.inAppListeners.look?.theme.baseFontSize == 14 })
    }

    @Test func aSavedInboxIsOfflineOnceKiroraRefusesTheToken() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        let (first, stream) = try await signedIn(app)
        stream.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { await first.inApp!.inApp.currentStateVersion == 1 })
        await first.inApp!.run(.background)
        await first.inApp!.file.writesDone()
        first.destroy()
        await settle()
        let refusing = Locked(true)
        app.server.answer { request in
            request.path == "/client/v1/in-app/connect" && refusing.current ? .error(401, "UNAUTHORIZED") : nil
        }
        let heard = Locked<[InboxStatus]>([])
        let kirora = app.start(fetchUserToken: { userToken("u1") }, trackSessions: false)
        let watching = kirora.inAppListeners.watchInboxStatus { status in heard.withLock { $0.append(status) } }
        defer { watching.remove() }
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        #expect(await eventually { heard.current.last == .offline })
        // Still so when the app comes back.
        await kirora.inApp!.run(.background)
        await kirora.inApp!.run(.foreground)
        #expect(heard.current.last == .offline)
        // A pull tries again.
        refusing.withLock { $0 = false }
        let before = app.server.streams.count
        kirora.refreshInbox()
        #expect(await app.server.stream(before) != nil)
    }

    @Test func aRelaunchWithinTheSessionGoesOnFromTheSameStep() async throws {
        let (app, presenter) = withPresenter()
        let survey = inAppDelivery("m1", fields: ["steps": .array(["s1", "s2"].map { id in
            .object([
                "id": .string(id), "root": .object(["type": .string("text"), "id": .string("t"), "text": .string("Hi")]),
                "pageRules": .object(["include": .array([.object(["platform": .string("ios"), "value": .string("Home")])])]),
            ])
        })])
        func launch(_ number: Int) async throws -> Kirora {
            let kirora = app.start(trackSessions: true)
            app.lifecycle.fire(.launched)
            try await kirora.identify(userToken("u1"))
            kirora.trackScreenView("Home")
            let stream = try #require(await app.server.stream(number))
            stream.send("connected", connectedEvent())
            stream.send("delivery", survey)
            return kirora
        }
        let first = try await launch(0)
        #expect(await eventually { presenter.shownIds == ["m1"] })
        let place = InAppResume(path: ["s1", "s2"], displayId: "d1", locked: 1, completed: false, entries: [
            "q": .chosen([.string("a"), .int(2)]), "name": .text("Ada"), "agree": .ticked(true),
        ])
        presenter.showing("m1")?.keep(place)
        await settle()
        await first.inApp!.run(.background)
        await first.inApp!.file.writesDone()
        first.destroy()
        await settle()
        app.clock.advance(5 * 60)
        _ = try await launch(1)
        #expect(await eventually { presenter.shownIds == ["m1", "m1"] })
        #expect(presenter.showing("m1")?.resume == place)
    }

    @Test func aMessageAskedForIsTheNextToShow() async throws {
        let (app, presenter) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        stream.send("delivery", inAppDelivery("a"))
        #expect(await eventually { presenter.shownIds == ["a"] })
        stream.send("delivery", inAppDelivery("b", priority: 1))
        #expect(await eventually { await kirora.inApp!.inApp.heldMessageIds.count == 2 })
        for id in ["c", "d"] {
            answerShow(app, inAppDelivery(id))
            try await kirora.showMessage("campaign_1")
        }
        // The latest first, then the other asked for, then by priority.
        for (last, next) in [("a", "d"), ("d", "c"), ("c", "b")] {
            presenter.end(last)
            #expect(await eventually { presenter.shownIds.last == next })
        }
    }

    @Test func aTourThatEndedForTheVisitStartsAgainWhenAskedFor() async throws {
        let (app, presenter) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        stream.send("delivery", inAppDelivery("m1"))
        #expect(await eventually { presenter.shownIds == ["m1"] })
        presenter.showing("m1")?.keep(.ended(displayId: "d1"))
        await settle()
        presenter.end("m1", .putBack)
        stream.send("delivery", inAppDelivery("other"))
        #expect(await eventually { presenter.shownIds == ["m1", "other"] })
        // Its place is taken: it waits its turn.
        answerShow(app, inAppDelivery("m1"))
        try await kirora.showMessage("campaign_1")
        presenter.end("other")
        #expect(await eventually { presenter.shownIds == ["m1", "other", "m1"] })
        #expect(presenter.showing("m1")?.resume == nil)
    }

    /// One still being drawn, which the presenter can't find yet, is told too.
    @Test func aMessageIsToldToGoAtARecallOrSignOut() async throws {
        let (app, presenter) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        stream.send("delivery", inAppDelivery("m1", dispatchId: "campaign_9"))
        #expect(await eventually { presenter.shownIds == ["m1"] })
        let recalled = try #require(presenter.showing("m1"))
        #expect(recalled.removed.current == nil)
        stream.send("recall", .object(["dispatchId": .string("campaign_9")]))
        #expect(await eventually { recalled.removed.current == .closed })
        stream.send("delivery", inAppDelivery("m2"))
        #expect(await eventually { presenter.shownIds == ["m1", "m2"] })
        let signedOut = try #require(presenter.showing("m2"))
        await kirora.logout()
        #expect(signedOut.removed.current == .putBack)
    }

    @Test func deletingAnInboxMessageKiroraAlreadyDeletedSucceeds() async throws {
        let (app, _) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        stream.send("inbox", inboxEvent("i1"))
        stream.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { await kirora.inApp!.inApp.inbox.entries.count == 1 })
        app.server.answer { $0.method == "DELETE" && $0.path == "/client/v1/inbox/i1" ? .error(404, "NOT_FOUND") : nil }
        try await kirora.deleteInboxMessage("i1")
        #expect(await kirora.inApp!.inApp.inbox.entries.isEmpty)
        #expect(await kirora.inApp!.inApp.inbox.unreadCount == 0)
    }

    @Test func whatWasSavedOutlastsAnEventBeforeSignIn() async throws {
        let (app, _) = withPresenter()
        func launch() -> Kirora {
            let kirora = app.start(trackSessions: true)
            app.lifecycle.fire(.launched)
            return kirora
        }
        let first = launch()
        try await first.identify(userToken("u1"))
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        stream.send("inbox", inboxEvent("i1"))
        stream.send("ready", .object(["stateVersion": .int(7)]))
        #expect(await eventually { await first.inApp!.inApp.currentStateVersion == 7 })
        await first.inApp!.run(.background)
        await first.inApp!.file.writesDone()
        first.destroy()
        await settle()
        for minutes in [5.0, 60.0] {
            app.clock.advance(minutes * 60)
            let kirora = launch()
            // The app tracks before it knows who the user is.
            kirora.track("App Opened")
            kirora.track("Home Viewed")
            await kirora.inApp!.run(.flush)
            await kirora.inApp!.file.writesDone()
            let count = app.server.streams.count
            try await kirora.identify(userToken("u1"))
            let next = try #require(await app.server.stream(count))
            #expect(next.request.body?["stateVersion"] == .int(7), "after \(minutes) minutes")
            await kirora.inApp!.run(.background)
            await kirora.inApp!.file.writesDone()
            kirora.destroy()
            await settle()
        }
    }

    /// As an app does that tells the SDK the user's answer at every launch.
    @Test func consentRefusedBeforeSignInKeepsASnooze() async throws {
        let (app, presenter) = withPresenter()
        let first = app.start(requireTrackingConsent: true, trackSessions: true)
        first.setTrackingConsent(false)
        app.lifecycle.fire(.launched)
        try await first.identify(userToken("u1"))
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        stream.send("delivery", inAppDelivery("m1"))
        #expect(await eventually { presenter.shownIds == ["m1"] })
        presenter.end("m1", .snoozed(3600))
        await settle()
        await first.inApp!.run(.background)
        await first.inApp!.file.writesDone()
        first.destroy()
        await settle()
        let kirora = app.start(requireTrackingConsent: true, trackSessions: true)
        kirora.setTrackingConsent(false)
        app.lifecycle.fire(.launched)
        await kirora.inApp!.run(.flush)
        await kirora.inApp!.file.writesDone()
        try await kirora.identify(userToken("u1"))
        let next = try #require(await app.server.stream(1))
        next.send("connected", connectedEvent())
        next.send("delivery", inAppDelivery("m1"))
        #expect(await eventually { await kirora.inApp!.inApp.heldMessageIds == ["m1"] })
        await settle()
        #expect(presenter.shownIds == ["m1"])
    }

    @Test func aPlaceIsDeletedFromTheDeviceWhenItsVisitEnds() async throws {
        let (app, presenter) = withPresenter()
        let kirora = app.start(trackSessions: true)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        stream.send("delivery", inAppDelivery("m1"))
        #expect(await eventually { presenter.shownIds == ["m1"] })
        presenter.showing("m1")?.keep(InAppResume(path: ["s1"], displayId: "d1", locked: 0, completed: false, entries: ["name": .text("Ada Lovelace")]))
        await settle()
        let file = kirora.inApp!.file
        func saved() async -> String {
            await kirora.inApp!.run(.flush)
            await file.writesDone()
            return file.readNow { $0.map { String(decoding: $0, as: UTF8.self) } ?? "" }
        }
        #expect(await saved().contains("Ada Lovelace"))
        app.clock.advance(31 * 60)
        kirora.track("Back Again")
        #expect(await !saved().contains("Ada Lovelace"))
    }

    @Test func askingForAMessageWaitsNoLongerForASlowSignIn() async throws {
        let (app, presenter) = withPresenter()
        app.inAppTiming.streamWait = 0.3
        let release = Locked(false)
        let kirora = app.start(fetchUserToken: {
            while !release.current { try await Task.sleep(nanoseconds: 10_000_000) }
            return userToken("u1")
        }, trackSessions: false)
        app.lifecycle.fire(.launched)
        let signIn = Task { try? await kirora.identify() }
        await settle(0.05)
        let ended = Locked(false)
        let asked = Task {
            try? await kirora.showMessage("campaign_1")
            ended.withLock { $0 = true }
        }
        // It ends by itself, with the sign-in still waiting.
        #expect(await eventually { ended.current })
        release.withLock { $0 = true }
        await signIn.value
        await asked.value
        #expect(presenter.shownIds.isEmpty)
        #expect(app.server.requests("POST", "/client/v1/in-app/show").isEmpty)
    }

    @Test func destroyingAnOldClientLeavesTheNewOnesElementsWatched() {
        let scene = InAppScene()
        let old = NSObject(), new = NSObject()
        scene.setWanted(true, by: ObjectIdentifier(old))
        scene.setWanted(true, by: ObjectIdentifier(new))
        scene.setWanted(false, by: ObjectIdentifier(old))
        #expect(scene.wantsElements)
        scene.setWanted(false, by: ObjectIdentifier(new))
        #expect(!scene.wantsElements)
    }

    @Test(arguments: [false, true]) func onlyAMessageNeverShownIsReportedExpired(relaunched: Bool) async throws {
        let (app, presenter) = withPresenter()
        let (first, stream) = try await signedIn(app)
        let expiresAt = "2027-01-01T00:00:01.000Z"
        stream.send("delivery", inAppDelivery("seen", expiresAt: expiresAt))
        stream.send("delivery", inAppDelivery("unseen", expiresAt: expiresAt, fields: [
            "pageRules": .object(["include": .array([.object(["platform": .string("ios"), "value": .string("Nowhere")])])]),
        ]))
        stream.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { presenter.shownIds == ["seen"] })
        if relaunched {
            // The app ends while it's on screen.
            await first.inApp!.run(.background)
            await first.inApp!.file.writesDone()
            first.destroy()
            await settle()
            let kirora = app.start(trackSessions: false)
            app.lifecycle.fire(.launched)
            try await kirora.identify(userToken("u1"))
            let next = try #require(await app.server.stream(1))
            next.send("connected", connectedEvent(unchanged: true, serverTime: "2027-01-01T00:00:02.000Z"))
        } else {
            presenter.end("seen", .snoozed(3600))
        }
        #expect(await eventually { reported(app).contains { $0["messageId"] == .string("unseen") && $0["reason"] == .string("expired") } })
        await settle()
        #expect(!reported(app).contains { $0["messageId"] == .string("seen") && $0["type"] == .string("failed") })
    }

    @Test(arguments: [false, true]) func aSnoozeLastsAcrossARelaunch(askedFor: Bool) async throws {
        let (app, presenter) = withPresenter()
        let (first, stream) = try await signedIn(app)
        stream.send("delivery", inAppDelivery("m1"))
        #expect(await eventually { presenter.shownIds == ["m1"] })
        presenter.end("m1", .snoozed(3600))
        await settle()
        await first.inApp!.run(.background)
        await first.inApp!.file.writesDone()
        first.destroy()
        await settle()
        let kirora = app.start(trackSessions: false)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        let next = try #require(await app.server.stream(1))
        next.send("connected", connectedEvent())
        // A newer revision is snoozed too.
        next.send("delivery", inAppDelivery("m1", revision: 2))
        #expect(await eventually { await kirora.inApp!.inApp.heldMessageIds == ["m1"] })
        await settle()
        #expect(presenter.shownIds == ["m1"])
        guard askedFor else { return }
        answerShow(app, inAppDelivery("m1", revision: 2))
        try await kirora.showMessage("campaign_1")
        #expect(await eventually { presenter.shownIds == ["m1", "m1"] })
    }

    @Test func aMessageRecalledWhileKiroraAnswersForItIsNeverShown() async throws {
        let (app, presenter) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        answerShow(app, inAppDelivery("m1", dispatchId: "campaign_9"))
        #expect(await eventually { await kirora.inApp!.inApp.isStreamOpen })
        stream.send("recall", .object(["dispatchId": .string("campaign_9")]))
        await settle()
        try await kirora.showMessage("campaign_9")
        await settle()
        #expect(presenter.shownIds.isEmpty)
        #expect(await kirora.inApp!.inApp.heldMessageIds.isEmpty)
    }

    @Test func withdrawnConsentLeavesNoSessionInTheFile() async throws {
        let (app, presenter) = withPresenter()
        let kirora = app.start(requireTrackingConsent: true, trackSessions: true)
        kirora.setTrackingConsent(true)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        stream.send("delivery", inAppDelivery("b", mode: "banner"))
        #expect(await eventually { presenter.shownIds == ["b"] })
        presenter.showing("b")?.noteDisplayed()
        await settle()
        let file = kirora.inApp!.file
        func saved() async -> String {
            await kirora.inApp!.run(.flush)
            await file.writesDone()
            return file.readNow { $0.map { String(decoding: $0, as: UTF8.self) } ?? "" }
        }
        #expect(await saved().contains("sessionId"))
        kirora.setTrackingConsent(false)
        #expect(await !saved().contains("sessionId"))
        // The visit carries on: it isn't displayed anew.
        presenter.end("b", .putBack)
        #expect(await eventually { presenter.shownIds == ["b", "b"] })
        #expect(presenter.showing("b")?.displayedBefore == true)
    }

    @Test func anInboxTurnedOffIsNeverCalledOffline() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        app.inAppTiming.reconnect = 0.05
        let (kirora, stream) = try await signedIn(app)
        let heard = Locked<[InboxStatus]>([])
        let watching = kirora.inAppListeners.watchInboxStatus { status in heard.withLock { $0.append(status) } }
        defer { watching.remove() }
        stream.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { heard.current.last == .ready })
        app.server.answer { $0.path == "/client/v1/in-app/connect" ? .error(403, "IN_APP_DISABLED") : nil }
        stream.close()
        #expect(await eventually { heard.current.last == .off })
        #expect(!heard.current.contains(.offline))
    }

    @Test func pullingDownAnOfflineInboxConnectsAgainNow() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        app.inAppTiming.offline = 0.2
        // Long waits between tries: only the pull brings the next one sooner.
        app.inAppTiming.reconnect = 30
        app.inAppTiming.maxRetry = 60
        let heard = Locked<[InboxStatus]>([])
        let (kirora, first) = try await signedIn(app)
        let watching = kirora.inAppListeners.watchInboxStatus { status in heard.withLock { $0.append(status) } }
        defer { watching.remove() }
        first.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { heard.current.last == .ready })
        first.close()
        #expect(await eventually { heard.current.last == .offline })
        #expect(app.server.streams.count == 1)
        kirora.refreshInbox()
        #expect(await app.server.stream(1, within: 2) != nil)
    }

    @Test func showsTheNextMessageAMessageAsksFor() async throws {
        let (app, presenter) = withPresenter()
        app.server.answer { request in
            request.path == "/client/v1/in-app/messages/m1/follow-on"
                ? .ok(.object(["decision": .string("show"), "delivery": inAppDelivery("m2")]))
                : nil
        }
        let (_, stream) = try await signedIn(app)
        stream.send("delivery", inAppDelivery("m1"))
        #expect(await eventually { presenter.shownIds == ["m1"] })
        presenter.showing("m1")?.followOn("more")
        presenter.end("m1")
        #expect(await eventually { presenter.shownIds == ["m1", "m2"] })
        let asked = try #require(app.server.requests("POST", "/client/v1/in-app/messages/m1/follow-on").first)
        #expect(asked.body == .object(["componentId": .string("more"), "streamId": .string("stream_1")]))
    }

    @Test func theNextMessageWaitsForADroppedStream() async throws {
        let (app, presenter) = withPresenter()
        app.server.answer { request in
            request.path == "/client/v1/in-app/messages/m1/follow-on"
                ? .ok(.object(["decision": .string("show"), "delivery": inAppDelivery("m2")]))
                : nil
        }
        let (kirora, stream) = try await signedIn(app)
        stream.send("delivery", inAppDelivery("m1"))
        #expect(await eventually { presenter.shownIds == ["m1"] })
        // The network changes as the button is tapped.
        stream.close()
        #expect(await eventually { await !kirora.inApp!.inApp.isStreamOpen })
        presenter.showing("m1")?.followOn("more")
        presenter.end("m1")
        await settle()
        #expect(app.server.requests("POST", "/client/v1/in-app/messages/m1/follow-on").isEmpty)
        let next = try #require(await app.server.stream(1))
        next.send("connected", connectedEvent(streamId: "stream_2"))
        #expect(await eventually { presenter.shownIds == ["m1", "m2"] })
        let asked = try #require(app.server.requests("POST", "/client/v1/in-app/messages/m1/follow-on").first)
        #expect(asked.body?["streamId"] == .string("stream_2"))
    }

    @Test func theAppHearsWhatHappensToMessages() async throws {
        let (app, presenter) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        let heard = Locked<[KiroraInAppEvent]>([])
        kirora.addInAppListener { event in heard.withLock { $0.append(event) } }
        stream.send("delivery", inAppDelivery("m1", fields: ["extras": .object(["coupon": .string("SAVE10")])]))
        #expect(await eventually { presenter.shownIds == ["m1"] })
        presenter.report("m1", .displayed)
        presenter.report("m1", .clicked, componentId: "buy")
        presenter.report("m1", .answered)
        #expect(await eventually { heard.current.count == 2 })
        #expect(heard.current.map(\.kind) == [.shown, .clicked])
        #expect(heard.current[1].componentId == "buy")
        #expect(heard.current[0].extras == ["coupon": "SAVE10"])
    }

    @Test func consentPartWayThroughAVisitDoesntStartANewOne() async throws {
        let (app, presenter) = withPresenter()
        let kirora = app.start(requireTrackingConsent: true, trackSessions: true)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        stream.send("delivery", inAppDelivery("b", mode: "banner"))
        #expect(await eventually { presenter.onScreen == ["b"] })
        presenter.showing("b")?.noteDisplayed()
        await settle()
        // Consent starts a session: the same visit goes on.
        kirora.setTrackingConsent(true)
        kirora.track("Opened Home")
        #expect(await eventually { kirora.getState().sessionId != nil })
        presenter.end("b", .putBack)
        #expect(await eventually { presenter.shown.count == 2 })
        #expect(presenter.showing("b")?.displayedBefore == true)
        // The next session is a new visit.
        app.clock.advance(31 * 60)
        kirora.track("Opened Home")
        presenter.end("b", .putBack)
        #expect(await eventually { presenter.shown.count == 3 })
        #expect(presenter.showing("b")?.displayedBefore == false)
    }

    @Test func withdrawingConsentCarriesTheVisitOn() async throws {
        let (app, presenter) = withPresenter()
        let kirora = app.start(trackSessions: true)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        kirora.track("Opened Home")
        stream.send("delivery", inAppDelivery("b", mode: "banner"))
        #expect(await eventually { presenter.onScreen == ["b"] })
        presenter.showing("b")?.noteDisplayed()
        await settle()
        kirora.setTrackingConsent(false)
        presenter.end("b", .putBack)
        #expect(await eventually { presenter.shown.count == 2 })
        #expect(presenter.showing("b")?.displayedBefore == true)
        // Consent back: a new session, the same visit.
        kirora.setTrackingConsent(true)
        kirora.track("Opened Home")
        #expect(await eventually { kirora.getState().sessionId != nil })
        presenter.end("b", .putBack)
        #expect(await eventually { presenter.shown.count == 3 })
        #expect(presenter.showing("b")?.displayedBefore == true)
    }

    @Test func aRelaunchWithinTheSessionIsTheSameVisit() async throws {
        let (app, presenter) = withPresenter()
        func launch(_ number: Int) async throws -> Kirora {
            let kirora = app.start(trackSessions: true)
            app.lifecycle.fire(.launched)
            try await kirora.identify(userToken("u1"))
            let stream = try #require(await app.server.stream(number))
            stream.send("connected", connectedEvent())
            stream.send("delivery", inAppDelivery("b", mode: "banner"))
            return kirora
        }
        var kirora = try await launch(0)
        #expect(await eventually { presenter.shown.count == 1 })
        #expect(presenter.showing("b")?.displayedBefore == false)
        presenter.showing("b")?.noteDisplayed()
        await settle()
        await kirora.inApp!.run(.background)
        await kirora.inApp!.file.writesDone()
        kirora.destroy()
        await settle()
        // Killed and opened again ten minutes later: the same session.
        app.clock.advance(10 * 60)
        kirora = try await launch(1)
        #expect(await eventually { presenter.shown.count == 2 })
        #expect(presenter.showing("b")?.displayedBefore == true)
        await kirora.inApp!.run(.background)
        await kirora.inApp!.file.writesDone()
        kirora.destroy()
        await settle()
        // After 30 minutes away: a new session, a new visit.
        app.clock.advance(31 * 60)
        kirora = try await launch(2)
        #expect(await eventually { presenter.shown.count == 3 })
        #expect(presenter.showing("b")?.displayedBefore == false)
    }

    @Test func aFiredTriggerLastsForTheVisitAcrossARelaunch() async throws {
        let (app, presenter) = withPresenter()
        let message = inAppDelivery("m1", fields: [
            "trigger": .object(["event": .string("Order Completed")]),
            "pageRules": .object(["include": .array([.object(["platform": .string("ios"), "value": .string("Thanks")])])]),
        ])
        func launch(_ number: Int, deliver: Bool = false) async throws -> Kirora {
            let kirora = app.start(trackSessions: true)
            app.lifecycle.fire(.launched)
            try await kirora.identify(userToken("u1"))
            let stream = try #require(await app.server.stream(number))
            stream.send("connected", connectedEvent(unchanged: !deliver))
            if deliver {
                stream.send("delivery", message)
                stream.send("ready", .object(["stateVersion": .int(1)]))
            }
            return kirora
        }
        func relaunch(_ kirora: Kirora, after minutes: Double, _ number: Int) async throws -> Kirora {
            // As the app's move to the background does: the spaced-out writes land.
            await kirora.inApp!.run(.background)
            await kirora.inApp!.file.writesDone()
            kirora.destroy()
            await settle()
            app.clock.advance(minutes * 60)
            return try await launch(number)
        }
        var kirora = try await launch(0, deliver: true)
        // Only a message already held is triggered.
        #expect(await eventually { await kirora.inApp!.inApp.heldMessageIds == ["m1"] })
        kirora.trackScreenView("Home")
        kirora.track("Order Completed")
        await settle()
        #expect(presenter.shownIds.isEmpty)
        // Relaunched in the same session: its trigger has fired.
        kirora = try await relaunch(kirora, after: 5, 1)
        #expect(await eventually { await kirora.inApp!.inApp.heldMessageIds == ["m1"] })
        kirora.trackScreenView("Thanks")
        #expect(await eventually { presenter.shownIds == ["m1"] })
        presenter.end("m1", .putBack)
        // In a new visit it waits for its event again.
        kirora = try await relaunch(kirora, after: 31, 2)
        #expect(await eventually { await kirora.inApp!.inApp.heldMessageIds == ["m1"] })
        kirora.trackScreenView("Home")
        kirora.trackScreenView("Thanks")
        await settle()
        #expect(presenter.shownIds == ["m1"])
        kirora.track("Order Completed")
        #expect(await eventually { presenter.shownIds == ["m1", "m1"] })
    }

    @Test func aBannerCountsAsDisplayedOnceAVisit() async throws {
        let (app, presenter) = withPresenter()
        let kirora = app.start(trackSessions: true)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        kirora.track("Opened Home")
        stream.send("delivery", inAppDelivery("b", mode: "banner"))
        #expect(await eventually { presenter.onScreen == ["b"] })
        #expect(presenter.showing("b")?.displayedBefore == false)
        presenter.showing("b")?.noteDisplayed()
        await settle()
        // Taken down without being closed, and shown again in the same visit.
        presenter.end("b", .putBack)
        #expect(await eventually { presenter.shown.count == 2 })
        #expect(presenter.showing("b")?.displayedBefore == true)
        // A visit ends after 30 minutes without activity: the next one counts it again.
        app.clock.advance(31 * 60)
        presenter.end("b", .putBack)
        #expect(await eventually { presenter.shown.count == 3 })
        #expect(presenter.showing("b")?.displayedBefore == false)
    }

    private func inboxEvent(_ messageId: String, read: Bool = false, deletable: Bool = true, expiresAt: String = "2027-02-01T00:00:00.000Z") -> JSONValue {
        .object([
            "delivery": .object([
                "format": .string("1.0"), "messageId": .string(messageId), "dispatchId": .string("campaign_1"),
                "revision": .int(1), "expiresAt": .string(expiresAt), "language": .string("en"),
                "display": .object([
                    "mode": .string("inbox"), "sentAt": .string("2026-12-31T00:00:00.000Z"), "title": .string("Hello"),
                    "actionUrl": .string("https://example.com/offer"),
                ]),
            ]),
            "read": .bool(read), "deletable": .bool(deletable),
        ])
    }

    @Test func loadsOlderInboxMessagesPageByPage() async throws {
        let (app, _) = withPresenter()
        let pages = Locked<[SentRequest]>([])
        app.server.answer { request in
            guard request.path == "/client/v1/inbox" else { return nil }
            pages.withLock { $0.append(request) }
            let first = request.query["cursor"] == "c1"
            return FakeAnswer(status: 200, body: .object([
                "data": .array(first ? [self.inboxEvent("old1"), self.inboxEvent("new1")] : [self.inboxEvent("old2", read: true)]),
                "meta": .object(["pagination": .object(["nextCursor": first ? .string("c2") : .null])]),
            ]))
        }
        let (kirora, stream) = try await signedIn(app)
        let heard = Locked<[KiroraInboxState]>([])
        kirora.addInboxListener { change in heard.withLock { $0.append(change) } }
        // The newest only at connect, with the whole inbox's count and a cursor for the rest.
        stream.send("connected", .object([
            "streamId": .string("stream_1"), "serverTime": .string("2027-01-01T00:00:00.000Z"),
            "unchanged": .bool(false), "unreadCount": .int(5), "inboxNextCursor": .string("c1"),
        ]))
        stream.send("inbox", inboxEvent("new1"))
        stream.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { heard.current.last?.messages.map(\.messageId) == ["new1"] && heard.current.last?.hasMore == true })
        try await kirora.fetchNextInboxPage()
        #expect(pages.current.first?.query == ["cursor": "c1", "limit": "50"])
        // Added to those held; one held already isn't taken twice. The count stays Kirora's.
        #expect(await eventually { heard.current.last?.messages.count == 2 })
        #expect(heard.current.last?.unreadCount == 5)
        #expect(heard.current.last?.hasMore == true)
        // While the whole list arrives again, no page is asked for, and the list is told so.
        stream.send("connected", .object([
            "streamId": .string("stream_1"), "serverTime": .string("2027-01-01T00:00:00.000Z"),
            "unchanged": .bool(false), "unreadCount": .int(5), "inboxNextCursor": .string("c2"),
        ]))
        for id in ["new1", "old1"] { stream.send("inbox", inboxEvent(id)) }
        await settle()
        #expect(try await !kirora.inboxCall { try await $0.fetchNextInboxPage() })
        #expect(pages.current.count == 1)
        stream.send("ready", .object(["stateVersion": .int(2)]))
        await settle()
        #expect(try await kirora.inboxCall { try await $0.fetchNextInboxPage() })
        #expect(pages.current.last?.query["cursor"] == "c2")
        #expect(await eventually { heard.current.last?.messages.count == 3 && heard.current.last?.hasMore == false })
        // Nothing older: nothing asked.
        try await kirora.fetchNextInboxPage()
        #expect(pages.current.count == 2)
    }

    @Test func aPageFetchedBeforeADeletionDoesntBringItBack() async throws {
        var inbox = InboxState()
        inbox.connected(.object(["unchanged": .bool(false), "unreadCount": .int(2), "inboxNextCursor": .string("c1")]), now: nil)
        inbox.ready(now: nil)
        let begun = inbox.beginPage()
        let cursor = try #require(begun)
        // While the page is fetched: one of its entries deleted, another read.
        inbox.state(.object(["messageIds": .array([.string("gone")]), "deleted": .bool(true)]), now: nil)
        inbox.state(.object(["messageIds": .array([.string("seen")]), "read": .bool(true)]), now: nil)
        inbox.addPage([inboxEvent("gone"), inboxEvent("seen"), inboxEvent("kept")], next: nil, cursor: cursor, now: nil)
        #expect(Set(inbox.entries.keys) == ["seen", "kept"])
        #expect(inbox.entries["seen"]?.read == true)
        #expect(!inbox.hasMore)
    }

    @Test func aRefusedReadAllPutsTheOlderUnreadOnesBackInTheCount() throws {
        var inbox = InboxState()
        inbox.connected(.object(["unchanged": .bool(false), "unreadCount": .int(5), "inboxNextCursor": .string("c1")]), now: nil)
        inbox.receive(inboxEvent("new1"), now: nil)
        inbox.ready(now: nil)
        let first = inbox.make(.readAll)
        #expect(inbox.unreadCount == 0)
        inbox.refused(first)
        // One held and four older.
        #expect(inbox.unreadCount == 5)
        #expect(inbox.entries["new1"]?.read == false)
        // A count Kirora gave meanwhile already holds them.
        let second = inbox.make(.readAll)
        inbox.state(.object(["unreadCount": .int(6)]), now: nil)
        inbox.refused(second)
        #expect(inbox.unreadCount == 6)
        #expect(inbox.entries["new1"]?.read == false)
    }

    @Test func askingForAMessageAfterLogoutIsForWhoeverSignsInNext() async throws {
        let (app, _) = withPresenter()
        answerShow(app, inAppDelivery("help"))
        let (kirora, _) = try await signedIn(app)
        await kirora.logout()
        let asked = Task { try await kirora.showMessage("campaign_help") }
        await settle()
        try await kirora.identify(userToken("u2"))
        let stream = try #require(await app.server.stream(1))
        stream.send("connected", connectedEvent(streamId: "stream_2"))
        try await asked.value
        let shows = app.server.requests.filter { $0.path == "/client/v1/in-app/show" }
        #expect(shows.map(\.token) == [userToken("u2")])
    }

    @Test func aLateAnswerOrFailureNeverUndoesANewerInboxChange() {
        var inbox = InboxState()
        inbox.connected(.object(["unchanged": .bool(false), "unreadCount": .int(1)]), now: nil)
        inbox.receive(inboxEvent("i1"), now: nil)
        inbox.ready(now: nil)
        // Read, then unread; Kirora's answers come the other way round.
        let read = inbox.make(.read("i1", true))
        let unread = inbox.make(.read("i1", false))
        inbox.accepted(unread, unreadCount: 1)
        #expect(inbox.entries["i1"]?.read == false)
        inbox.accepted(read, unreadCount: 0)
        #expect(inbox.entries["i1"]?.read == false)
        #expect(inbox.unreadCount == 1)
        // The first of two failing after the second was made: the second stands.
        let earlier = inbox.make(.read("i1", true))
        inbox.state(.object(["messageIds": .array([.string("i1")]), "read": .bool(true), "unreadCount": .int(0)]), now: nil)
        inbox.refused(earlier)
        #expect(inbox.entries["i1"]?.read == true)
        #expect(inbox.unreadCount == 0)
    }

    @Test func anAnswerToOneOfTwoInboxChangesDoesntCountTheOtherTwice() async throws {
        let (app, _) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        stream.send("connected", connectedEvent(unreadCount: 2))
        stream.send("inbox", inboxEvent("a"))
        stream.send("inbox", inboxEvent("b"))
        stream.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { kirora.getInboxMessages().count == 2 })
        // Both read at once: Kirora records a, answering with b still unread, then refuses b.
        app.server.answer { request in
            switch request.path {
            case "/client/v1/inbox/a/read":
                return FakeAnswer(status: 200, body: .object(["data": .object(["unreadCount": .int(1)])]), delay: 0.1)
            case "/client/v1/inbox/b/read":
                return FakeAnswer(status: 500, body: nil, delay: 0.3)
            default: return nil
            }
        }
        async let a: Void = kirora.markInboxMessageRead("a")
        await settle(0.03)
        async let b: Void = kirora.markInboxMessageRead("b")
        try await a
        _ = try? await b
        #expect(await kirora.inApp!.inApp.inbox.unreadCount == 1)
        #expect(await kirora.inApp!.inApp.inbox.entries["b"]?.read == false)
    }

    /// A client whose inbox holds "a", unread, and whose inbox changes are answered late.
    private func withInbox(_ answer: @escaping @Sendable (SentRequest) -> FakeAnswer?) async throws -> (TestApp, Kirora, FakeStream) {
        let (app, _) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        stream.send("connected", connectedEvent(unreadCount: 1))
        stream.send("inbox", inboxEvent("a"))
        stream.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { kirora.getInboxMessages().count == 1 })
        app.server.answer(answer)
        return (app, kirora, stream)
    }

    @Test func aRefusedDeleteComesBackThoughTheStreamSpokeOfItMeanwhile() async throws {
        let canRefuse = Locked(false)
        let (app, kirora, stream) = try await withInbox { request in
            request.method == "DELETE" ? FakeAnswer(status: 500, body: nil, canAnswer: { canRefuse.current }) : nil
        }
        async let deleted: Void = kirora.deleteInboxMessage("a")
        let wasAsked = await eventually { !app.server.requests("DELETE", "/client/v1/inbox/a").isEmpty }
        // Read on another device: still gone here while Kirora is asked.
        stream.send("inboxState", .object(["messageIds": .array([.string("a")]), "read": .bool(true), "unreadCount": .int(0)]))
        await settle(0.05)
        #expect(wasAsked && kirora.getInboxMessages().isEmpty)
        canRefuse.withLock { $0 = true }
        _ = try? await deleted
        #expect(await eventually { kirora.getInboxMessages().first?.read == true })
    }

    /// Sent together, the second could reach Kirora first.
    @Test func inboxChangesReachKiroraInTheOrderMade() async throws {
        let (app, kirora, _) = try await withInbox { request in
            guard request.path == "/client/v1/inbox/a/read" else { return nil }
            let read = request.body?["read"] == .bool(true)
            return FakeAnswer(status: 200, body: .object(["data": .object(["unreadCount": .int(read ? 0 : 1)])]), delay: read ? 0.3 : 0)
        }
        func sent() -> [JSONValue?] { app.server.requests("PUT", "/client/v1/inbox/a/read").map { $0.body?["read"] } }
        let read = kirora.startMarkInboxMessageRead("a"), unread = kirora.startMarkInboxMessageRead("a", read: false)
        // Both show at once; only the first has gone.
        #expect(await eventually { await kirora.inApp!.inApp.inbox.entries["a"]?.read == false && sent().count == 1 })
        await settle(0.05)
        #expect(sent() == [.bool(true)])
        try await read.value
        try await unread.value
        #expect(sent() == [.bool(true), .bool(false)])
        #expect(kirora.getInboxMessages().first?.read == false)
    }

    @Test func openingAnInboxMessageMarksItReadInItsPlace() async throws {
        // The first fails: what follows is still sent.
        let (app, kirora, _) = try await withInbox { request in
            guard request.path == "/client/v1/inbox/a/read" else { return nil }
            return request.body?["read"] == .bool(true) ? FakeAnswer(status: 500, body: nil, delay: 0.2) : .ok(.object(["unreadCount": .int(1)]))
        }
        kirora.openInboxMessage("a")
        try await kirora.startMarkInboxMessageRead("a", read: false).value
        #expect(app.server.requests("PUT", "/client/v1/inbox/a/read").map { $0.body?["read"] } == [.bool(true), .bool(false)])
        #expect(kirora.getInboxMessages().first?.read == false)
    }

    @Test func anInboxChangeIsItsUsersThoughTheySignOutNext() async throws {
        let (app, kirora, _) = try await withInbox { $0.method == "DELETE" && $0.path == "/client/v1/inbox/a" ? FakeAnswer(status: 204, body: nil, delay: 0.1) : nil }
        let deleted = kirora.startDeleteInboxMessage("a")
        let leaving = kirora.startLogout()
        // Called after the logout: nobody's.
        let late = kirora.startMarkAllInboxMessagesRead()
        let next = kirora.startIdentify(userToken("u2"))
        await leaving.value
        try await deleted.value
        #expect(app.server.requests("DELETE", "/client/v1/inbox/a").map { subjectOf($0.token ?? "") } == ["u1"])
        await #expect(throws: KiroraError.self) { try await late.value }
        try await next.value
        #expect(app.server.requests("POST", "/client/v1/inbox/read-all").isEmpty)
        // The next user's go as theirs, called while they sign in or after.
        try await kirora.startMarkAllInboxMessagesRead().value
        #expect(app.server.requests("POST", "/client/v1/inbox/read-all").map { subjectOf($0.token ?? "") } == ["u2"])
    }

    @Test func closingTheInboxCancelsAnOpenStillWaiting() async throws {
        let (app, presenter) = withPresenter()
        let arrived = Locked(false)
        let kirora = app.start(fetchUserToken: {
            while !arrived.current { await sleep(seconds: 0.01) }
            return userToken("u1")
        }, trackSessions: false)
        app.lifecycle.fire(.launched)
        let signIn = kirora.startIdentify()
        kirora.openInbox()
        kirora.closeInbox()
        arrived.withLock { $0 = true }
        try await signIn.value
        await settle(0.3)
        #expect(presenter.inboxOpened.current == 0)
        // Only that one: the next opens.
        kirora.openInbox()
        #expect(await eventually { presenter.inboxOpened.current == 1 })
    }

    @Test func aRefusedReadDoesntUndoAReadAllMadeAfterIt() async throws {
        let (app, kirora, _) = try await withInbox { request in
            switch request.path {
            case "/client/v1/inbox/a/read": return FakeAnswer(status: 500, body: nil, delay: 0.3)
            case "/client/v1/inbox/read-all": return FakeAnswer(status: 200, body: .object(["data": .object(["unreadCount": .int(0)])]), delay: 0.1)
            default: return nil
            }
        }
        defer { withExtendedLifetime(app) {} }
        async let read: Void = kirora.markInboxMessageRead("a")
        await settle(0.03)
        try await kirora.markAllInboxMessagesRead()
        _ = try? await read
        await settle()
        #expect(kirora.getInboxMessages().first?.read == true)
        #expect(await kirora.inApp!.inApp.inbox.unreadCount == 0)
    }

    @Test func aRefusedUnreadGoesBackToWhatAnotherDeviceSet() async throws {
        let (app, kirora, stream) = try await withInbox { request in
            guard request.path == "/client/v1/inbox/a/read" else { return nil }
            return FakeAnswer(status: 500, body: nil, delay: 0.3)
        }
        defer { withExtendedLifetime(app) {} }
        // Read here, then read on another device too, then unread here: both of ours fail.
        async let read: Void = kirora.markInboxMessageRead("a")
        await settle(0.03)
        stream.send("inboxState", .object(["messageIds": .array([.string("a")]), "read": .bool(true), "unreadCount": .int(0)]))
        await settle(0.05)
        async let unread: Void = kirora.markInboxMessageRead("a", read: false)
        _ = try? await read
        _ = try? await unread
        await settle()
        #expect(kirora.getInboxMessages().first?.read == true)
        #expect(await kirora.inApp!.inApp.inbox.unreadCount == 0)
    }

    @Test func aStreamThatDropsAsItConnectsIsTriedLessAndLessOften() async throws {
        let app = TestApp()
        app.inAppPresenter = FakePresenter()
        app.inAppTiming.reconnect = 0.1
        app.inAppTiming.maxRetry = 60
        let (_, first) = try await signedIn(app)
        first.close()
        for index in 1...3 {
            let stream = try #require(await app.server.stream(index, within: 3))
            stream.send("connected", connectedEvent(streamId: "stream_\(index + 1)"))
            await settle()
            stream.close()
        }
        // The waits double: 0.1, 0.2, 0.4, then at least 0.8 seconds.
        #expect(await app.server.stream(4, within: 0.5) == nil)
        #expect(await app.server.stream(4, within: 3) != nil)
    }

    /// A reports file locked at launch (before the first unlock) that can be read later: its
    /// reports come back, unless some were forgotten meanwhile: then the whole file goes at
    /// once, so nothing of theirs stays even if the app never runs again.
    @Test(arguments: [false, true]) func lockedReportsAreMergedOnceReadable(signedOut: Bool) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("kirora-reports-\(UUID().uuidString)")
        let url = directory.appendingPathComponent("reports.json")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
            try? FileManager.default.removeItem(at: directory)
        }
        func reports(_ file: PersistentFile) -> InAppReports {
            let identity = Identity(fetchUserToken: nil)
            let api = ClientAPI(clientKey: "kirora_pk_test", apiUrl: "https://api.test.kirora.io", identity: identity, transport: FakeKirora())
            let reports = InAppReports(api: api, identity: identity, file: file, log: Log(level: .none), timing: InAppTiming(), trackingAllowed: { true })
            reports.stop()
            return reports
        }
        func add(_ messageId: String, _ owner: String, to reports: InAppReports) {
            reports.add(InAppReport(NewInAppReport(messageId: messageId, revision: 1, type: .completed)), owner: owner, own: false)
        }
        let before = PersistentFile(url: url, onError: { _ in })
        do {
            let first = reports(before)
            add("mine", "u1", to: first)
            add("theirs", "u2", to: first)
            #expect(first.waitingCount == 2)
            before.waitForWrites()
        }
        // Released, as at a relaunch: the reports are read from the file again.

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        let file = PersistentFile(url: url, onError: { _ in })
        let later = reports(file)
        #expect(later.waitingCount == 0)
        add("new", "u1", to: later)
        if signedOut {
            later.forget(owner: "u2")
            file.waitForWrites()
            let left = String(decoding: try Data(contentsOf: url), as: UTF8.self)
            #expect(left.contains("\"new\"") && !left.contains("\"mine\"") && !left.contains("\"theirs\""))
            return
        }
        #expect(later.waitingCount == 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        file.retryNowIfUnreadable()
        file.waitForWrites()
        #expect(later.waitingCount == 3)
        let saved = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        #expect(saved.contains("\"mine\"") && saved.contains("\"new\"") && saved.contains("\"theirs\""))
    }

    /// Every client of a workspace shares one list, so one that was destroyed doesn't write
    /// back what a newer one has sent; and what's over 30 days old is never sent.
    @Test func reportsAreSharedAndDropAfterThirtyDays() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kirora-reports-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let old = InAppReportStore.shared(file: PersistentFile(url: url, onError: { _ in }))
        let new = InAppReportStore.shared(file: PersistentFile(url: url, onError: { _ in }))
        func waiting(_ messageId: String) -> InAppReportStore.Waiting {
            .init(owner: "u1", report: InAppReport(NewInAppReport(messageId: messageId, revision: 1, type: .completed)), own: false)
        }
        old.add(waiting("sent"), withdrawals: 0) {}
        #expect(new.count == 1)
        new.remove { $0.report.messageId == "sent" }
        old.add(waiting("next"), withdrawals: 0) {}
        #expect(new.first(10) { _ in true }.map(\.messageId) == ["next"])
        new.removeOld(Date().addingTimeInterval(29 * 86_400))
        #expect(old.count == 1)
        new.removeOld(Date().addingTimeInterval(31 * 86_400))
        #expect(old.count == 0)
    }

    @Test func aFullQueueNeverDropsWhatTheContactEntered() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kirora-reports-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = InAppReportStore.shared(file: PersistentFile(url: url) { _ in })
        func add(_ id: String, _ type: InAppReport.Kind, own: Bool = false) {
            store.add(.init(owner: "u1", report: InAppReport(NewInAppReport(messageId: id, revision: 1, type: type)), own: own), withdrawals: 0) {}
        }
        add("answered", .answered)
        add("choice", .clicked, own: true)
        for number in 0..<InAppReportStore.maxWaiting { add("seen\(number)", .displayed) }
        #expect(store.count == InAppReportStore.maxWaiting)
        // The oldest tracking reports made room.
        #expect(store.first(3) { _ in true }.map(\.messageId) == ["answered", "choice", "seen2"])
        for number in 0..<InAppReportStore.maxWaiting { add("done\(number)", .completed) }
        add("seen last", .displayed)
        #expect(store.count == InAppReportStore.maxWaiting + 2)
        #expect(store.first(.max) { $0.isTracking }.isEmpty)
    }

    @Test func inboxButtonsEndAtTheFirstThatMayNotOpen() throws {
        func buttons(_ urls: [String]) throws -> [String]? {
            guard case .object(var event) = inboxEvent("m1"), case .object(var delivery)? = event["delivery"],
                  case .object(var display)? = delivery["display"] else { throw CancellationError() }
            let list: [JSONValue] = urls.map { .object(["title": .string("Go"), "url": .string($0)]) }
            display["buttons"] = .array(list)
            delivery["display"] = .object(display)
            event["delivery"] = .object(delivery)
            return try InboxEntry.read(.object(event)).forApp(linkSchemes: []).buttons?.map(\.url)
        }
        #expect(try buttons(["https://a.com", "https://b.com"]) == ["https://a.com", "https://b.com"])
        #expect(try buttons(["https://a.com", "javascript:x"]) == ["https://a.com"])
        #expect(try buttons(["javascript:x", "https://b.com"]) == nil)
    }

    @Test func aMessageClosedInALockedFileStaysClosedOnceReadable() async throws {
        let (app, presenter) = withPresenter()
        let (first, stream) = try await signedIn(app)
        stream.send("delivery", inAppDelivery("m1"))
        #expect(await eventually { presenter.onScreen == ["m1"] })
        presenter.end("m1", .closed)
        await settle()
        let url = first.inApp!.inApp.deps.file.url
        await first.inApp!.inApp.deps.file.writesDone()
        first.destroy()
        await settle()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }

        let second = app.start(trackSessions: false)
        app.lifecycle.fire(.launched)
        try await second.identify(userToken("u1"))
        let next = try #require(await app.server.stream(1))
        next.send("connected", connectedEvent(streamId: "stream_2"))
        #expect(await eventually { await second.inApp!.inApp.isStreamOpen })
        let file = second.inApp!.inApp.deps.file
        #expect(file.unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        file.retryNowIfUnreadable()
        await settle()
        next.send("delivery", inAppDelivery("m1"))
        await settle()
        #expect(presenter.shown.count == 1)
        #expect(await second.inApp!.inApp.heldMessageIds.isEmpty)
    }

    @Test func theCountFollowsEntriesDeletedElsewhere() {
        var inbox = InboxState()
        inbox.connected(.object(["unchanged": .bool(false), "unreadCount": .int(3), "inboxNextCursor": .string("c1")]), now: nil)
        inbox.receive(inboxEvent("new1"), now: nil)
        inbox.ready(now: nil)
        // An older entry, not held: only Kirora's count says it's gone.
        inbox.state(.object([
            "messageIds": .array([.string("old1")]), "deleted": .bool(true), "read": .bool(true), "unreadCount": .int(2),
        ]), now: nil)
        #expect(inbox.unreadCount == 2)
        // One held.
        inbox.state(.object([
            "messageIds": .array([.string("new1")]), "deleted": .bool(true), "read": .bool(true), "unreadCount": .int(1),
        ]), now: nil)
        #expect(inbox.unreadCount == 1)
        #expect(inbox.entries.isEmpty)
    }

    @Test(arguments: [false, true]) func aLockedInboxFileIsDeletedAtSignOutOrWithdrawnConsent(consent: Bool) async throws {
        let (app, _) = withPresenter()
        let (first, stream) = try await signedIn(app)
        stream.send("inbox", inboxEvent("private"))
        stream.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { first.getInboxMessages().count == 1 })
        let url = first.inApp!.inApp.deps.file.url
        await first.inApp!.inApp.deps.file.writesDone()
        #expect(String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("private"))
        first.destroy()
        await settle()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }

        let second = app.start(trackSessions: false)
        app.lifecycle.fire(.launched)
        if consent { second.setTrackingConsent(false) } else { await second.logout() }
        await second.inApp!.run(.flush)
        await second.inApp!.inApp.deps.file.writesDone()
        // Gone, though it could never be read.
        #expect(!second.inApp!.inApp.deps.file.unreadable)
        let left = (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        #expect(!left.contains("private"))
        #expect(left.isEmpty || FileManager.default.isReadableFile(atPath: url.path))
    }

    /// In-app turned off with reports and an inbox saved: signing out or withdrawing consent
    /// still reaches them, so they aren't sent or shown when it's on again.
    @Test(arguments: [false, true]) func whatInAppLeftIsForgottenWhileItsOff(consent: Bool) async throws {
        let (app, _) = withPresenter()
        app.server.answer { $0.path == "/client/v1/in-app/reports" ? .networkError : nil }
        let (first, stream) = try await signedIn(app)
        stream.send("inbox", inboxEvent("private"))
        stream.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { first.getInboxMessages().count == 1 })
        let reports = first.inApp!.reports
        reports.add(InAppReport(NewInAppReport(messageId: "seen", revision: 1, type: .displayed)), owner: "u1", own: false)
        reports.add(InAppReport(NewInAppReport(messageId: "answered", revision: 1, type: .completed)), owner: "u1", own: false)
        await reports.flush()
        let file = first.inApp!.inApp.deps.file
        await file.writesDone()
        first.destroy()

        let second = app.start(trackSessions: false, options: { $0.inApp = .off })
        if consent { second.setTrackingConsent(false) } else { await second.logout() }
        second.inAppLeftovers!.done()
        let saved = (try? Data(contentsOf: file.url)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        // A withdrawn consent keeps the user's inbox and what they entered.
        #expect(saved.contains("private") == consent)
        if consent { second.setTrackingConsent(true) }

        let third = app.start(trackSessions: false)
        #expect(third.inApp!.reports.waitingCount == (consent ? 1 : 0))
    }

    /// Consent withdrawn and given again at once: what was seen before is never sent, though
    /// what the user entered is.
    @Test func reportsFromBeforeAWithdrawalAreNeverSent() async throws {
        let (app, _) = withPresenter()
        let offline = Locked(true)
        app.server.answer { $0.path == "/client/v1/in-app/reports" && offline.current ? .networkError : nil }
        let (kirora, _) = try await signedIn(app)
        let reports = kirora.inApp!.reports
        func add(_ id: String, _ type: InAppReport.Kind) {
            reports.add(InAppReport(NewInAppReport(messageId: id, revision: 1, type: type)), owner: "u1", own: false)
        }
        // One tried already, and one only just asked for as consent is withdrawn.
        add("seen", .displayed)
        await reports.flush()
        for index in 0..<50 { add("late-\(index)", .displayed) }
        add("answered", .completed)
        kirora.setTrackingConsent(false)
        kirora.setTrackingConsent(true)
        add("after", .displayed)
        // One already on its way as consent was withdrawn still lands, and fails.
        await settle(0.1)
        let before = reported(app).count
        offline.withLock { $0 = false }
        await reports.flush()
        #expect(await eventually { reported(app).dropFirst(before).contains { $0["messageId"] == .string("after") } })
        let sent = Set(reported(app).dropFirst(before).compactMap { $0["messageId"]?.stringValue })
        #expect(sent == ["answered", "after"])
        #expect(await eventually { reports.waitingCount == 0 })
    }

    /// As at a launch: the withdrawal comes before the file has been read.
    @Test func savedReportsAreForgottenThoughNotYetRead() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kirora-reports-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let waiting = [("seen", InAppReport.Kind.displayed), ("answered", .completed)].map { id, type in
            InAppReportStore.Waiting(owner: "u1", report: InAppReport(NewInAppReport(messageId: id, revision: 1, type: type)))
        }
        try JSONEncoder().encode(waiting).write(to: url)
        let store = InAppReportStore.shared(file: PersistentFile(url: url) { _ in })
        store.forgetTracking()
        #expect(store.first(10) { _ in true }.map(\.messageId) == ["answered"])
        store.waitForWrites()
        let saved = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        #expect(saved.contains("answered") && !saved.contains("seen"))
    }

    @Test func anInboxCallRightAfterSignInIsForThatUser() async throws {
        let (app, _) = withPresenter()
        let (kirora, _) = try await signedIn(app)
        for subject in ["u2", "u3", "u4", "u5"] {
            try await kirora.identify(userToken(subject))
            try await kirora.markAllInboxMessagesRead()
            #expect(app.server.requests("POST", "/client/v1/inbox/read-all").last?.token == userToken(subject))
        }
    }

    @Test func anInboxMessageInAnotherMajorFormatIsLeftOut() {
        func event(_ format: String) -> JSONValue {
            guard case .object(var event) = inboxEvent("i1"), case .object(var delivery)? = event["delivery"] else { return .null }
            delivery["format"] = .string(format)
            event["delivery"] = .object(delivery)
            return .object(event)
        }
        #expect((try? InboxEntry.read(event("1.7"))) != nil)
        #expect((try? InboxEntry.read(event("2.0"))) == nil)
    }

    @Test func anInboxMessageLeftOutSaysWhichAndWhy() throws {
        func event(_ messageId: String, _ field: String, _ value: JSONValue) -> JSONValue {
            guard case .object(var event) = inboxEvent(messageId), case .object(var delivery)? = event["delivery"],
                  case .object(var display)? = delivery["display"] else { return .null }
            display[field] = value
            delivery["display"] = .object(display)
            event["delivery"] = .object(delivery)
            return .object(event)
        }
        var inbox = InboxState()
        inbox.connected(.object(["unchanged": .bool(false), "inboxNextCursor": .string("c1")]), now: nil)
        inbox.ready(now: nil)
        #expect(inbox.receive(inboxEvent("a"), now: nil) == nil)
        #expect(inbox.receive(event("b", "title", .string("")), now: nil) == .init(messageId: "b", reason: "title"))
        #expect(inbox.receive(inboxEvent("not an id"), now: nil) == .init(messageId: nil, reason: "messageId"))
        let begun = inbox.beginPage()
        let cursor = try #require(begun)
        // One already held isn't left out.
        let page = [inboxEvent("a"), event("c", "imageUrl", .string("http://x.com")), event("d", "buttons", .array([])), inboxEvent("e")]
        #expect(inbox.addPage(page, next: nil, cursor: cursor, now: nil) == [
            .init(messageId: "c", reason: "imageUrl"), .init(messageId: "d", reason: "buttons"),
        ])
        #expect(inbox.entries.keys.sorted() == ["a", "e"])
    }

    /// What an inbox placed in the app's screen goes by: nothing to draw unless someone is
    /// signed in and in-app messages are on.
    @Test func theInboxSaysWhenThereIsNone() async throws {
        let (app, _) = withPresenter()
        let kirora = app.start(trackSessions: false)
        app.lifecycle.fire(.launched)
        let heard = Locked<[InboxStatus]>([])
        let watching = kirora.inAppListeners.watchInboxStatus { status in heard.withLock { $0.append(status) } }
        defer { watching.remove() }
        #expect(await eventually { heard.current == [.off] })
        try await kirora.identify(userToken("u1"))
        #expect(await eventually { heard.current.last == .loading })
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        stream.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { heard.current.last == .ready })
        await kirora.logout()
        #expect(await eventually { heard.current.last == .off })
        // Turned off for the workspace: none, for the next user too.
        app.server.answer { $0.path == "/client/v1/in-app/connect" ? .error(403, "IN_APP_DISABLED") : nil }
        try await kirora.identify(userToken("u2"))
        #expect(await eventually { heard.current.contains(.loading) && heard.current.last == .off })
        try await kirora.identify(userToken("u3"))
        await settle()
        #expect(heard.current.last == .off)
    }

    @Test func theInboxDoesntOpenWhenTurnedOffForTheWorkspace() async throws {
        let (app, presenter) = withPresenter()
        app.server.answer { $0.path == "/client/v1/in-app/connect" ? .error(403, "IN_APP_DISABLED") : nil }
        let kirora = app.start(trackSessions: false)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        let inApp = try #require(kirora.inApp?.inApp)
        #expect(await eventually { await !inApp.hasInbox })
        kirora.openInbox()
        await settle(0.3)
        #expect(presenter.inboxOpened.current == 0)
    }

    @Test func turnedOffForTheWorkspaceKeepsNothingButAnswers() async throws {
        let (app, _) = withPresenter()
        let (first, stream) = try await signedIn(app)
        stream.send("connected", connectedEvent())
        stream.send("inbox", inboxEvent("a"))
        stream.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { first.getInboxMessages().count == 1 })
        await first.inApp?.run(.flush)
        first.destroy()
        app.server.answer { $0.path == "/client/v1/in-app/connect" ? .error(403, "IN_APP_DISABLED") : nil }
        let second = app.start(trackSessions: false)
        app.lifecycle.fire(.launched)
        try await second.identify(userToken("u1"))
        #expect(await eventually { app.server.requests("POST", "/client/v1/in-app/connect").count == 2 })
        #expect(await eventually { second.getInboxMessages().isEmpty })
        // Not there at the next launch either.
        await second.inApp?.run(.flush)
        second.destroy()
        let third = app.start(trackSessions: false)
        try await third.identify(userToken("u1"))
        await settle(0.3)
        #expect(third.getInboxMessages().isEmpty)
    }

    /// Read on another device while its deletion here is on its way: refused, it comes back.
    @Test func aRefusedDeletionComesBackAsReadElsewhere() {
        var inbox = InboxState()
        inbox.connected(.object(["unchanged": .bool(false), "unreadCount": .int(1)]), now: nil)
        inbox.receive(inboxEvent("a"), now: nil)
        inbox.ready(now: nil)
        let delete = inbox.make(.delete("a"))
        #expect(inbox.entries.isEmpty)
        inbox.state(.object(["messageIds": .array([.string("a")]), "read": .bool(true), "unreadCount": .int(0)]), now: nil)
        #expect(inbox.entries.isEmpty)
        inbox.refused(delete)
        #expect(inbox.entries["a"]?.read == true)
        #expect(inbox.unreadCount == 0)
    }

    @Test(arguments: [false, true])
    func readAndDeletedBothRefusedComesBackUnread(deleteFirst: Bool) {
        var inbox = InboxState()
        inbox.connected(.object(["unchanged": .bool(false), "unreadCount": .int(1)]), now: nil)
        inbox.receive(inboxEvent("a"), now: nil)
        inbox.ready(now: nil)
        let read = inbox.make(.read("a", true)), delete = inbox.make(.delete("a"))
        #expect(inbox.entries.isEmpty && inbox.unreadCount == 0)
        for number in deleteFirst ? [delete, read] : [read, delete] { inbox.refused(number) }
        #expect(inbox.entries["a"]?.read == false)
        #expect(inbox.unreadCount == 1)
    }

    @Test func aNewEntryBringsTheWholeInboxsCount() throws {
        func event(_ id: String, count: Int64?) -> JSONValue {
            guard case .object(var fields) = inboxEvent(id) else { return .null }
            if let count { fields["unreadCount"] = .int(count) }
            return .object(fields)
        }
        var inbox = InboxState()
        inbox.connected(.object(["unchanged": .bool(false), "unreadCount": .int(3)]), now: nil)
        inbox.ready(now: nil)
        inbox.receive(event("a", count: 7), now: nil)
        #expect(inbox.unreadCount == 7)
        // Without one, it's added here.
        inbox.receive(event("b", count: nil), now: nil)
        #expect(inbox.unreadCount == 8)
        // One held already still brings the count.
        inbox.receive(event("b", count: 5), now: nil)
        #expect(inbox.unreadCount == 5 && inbox.entries.count == 2)
    }

    /// An inbox holding `a`, unread, and `b`, read, with `unread` in all.
    private func inboxWithTwo(unread: Int64, expiresAt: String = "2027-02-01T00:00:00.000Z") -> InboxState {
        var inbox = InboxState()
        inbox.connected(.object(["unchanged": .bool(false), "unreadCount": .int(unread)]), now: nil)
        inbox.receive(inboxEvent("a", expiresAt: expiresAt), now: nil)
        inbox.receive(inboxEvent("b", read: true), now: nil)
        inbox.ready(now: nil)
        return inbox
    }

    private func newInboxEvent(_ messageId: String, unreadCount: Int64) -> JSONValue {
        guard case .object(var fields) = inboxEvent(messageId) else { return .null }
        fields["unreadCount"] = .int(unreadCount)
        return .object(fields)
    }

    private struct CountCase: Sendable {
        let edit: InboxState.Edit
        /// Shown once it's made, then once a message counted before it arrives.
        let made: Int, shown: Int
        /// The `inboxState` it brings, but for its count.
        let state: [String: JSONValue]
    }

    private static let countCases = [
        CountCase(edit: .read("a", true), made: 2, shown: 3, state: ["messageIds": .array([.string("a")]), "read": .bool(true)]),
        CountCase(edit: .read("b", false), made: 4, shown: 5, state: ["messageIds": .array([.string("b")]), "read": .bool(false)]),
        CountCase(edit: .delete("a"), made: 2, shown: 3, state: ["messageIds": .array([.string("a")]), "deleted": .bool(true)]),
        CountCase(edit: .readAll, made: 0, shown: 1, state: ["messageIds": .array([.string("a")]), "read": .bool(true)]),
    ]

    @Test(arguments: countCases, [false, true])
    private func aNewMessagesCountDoesntCancelAnUnansweredChange(_ test: CountCase, answerFirst: Bool) {
        var inbox = inboxWithTwo(unread: 3)
        let change = inbox.make(test.edit)
        #expect(inbox.unreadCount == test.made)
        // Counted before Kirora saved the change.
        inbox.receive(newInboxEvent("c", unreadCount: 4), now: nil)
        #expect(inbox.unreadCount == test.shown)
        var state = test.state
        state["unreadCount"] = .int(Int64(test.shown))
        if answerFirst {
            inbox.accepted(change, unreadCount: test.shown)
            #expect(inbox.unreadCount == test.shown)
            inbox.state(.object(state), now: nil)
        } else {
            inbox.state(.object(state), now: nil)
            #expect(inbox.unreadCount == test.shown)
            inbox.accepted(change, unreadCount: test.shown)
        }
        #expect(inbox.unreadCount == test.shown)
    }

    @Test(arguments: countCases)
    private func aRefusedChangeLeavesTheCountANewMessageBrought(_ test: CountCase) {
        var inbox = inboxWithTwo(unread: 3)
        let change = inbox.make(test.edit)
        inbox.receive(newInboxEvent("c", unreadCount: 4), now: nil)
        inbox.refused(change)
        #expect(inbox.unreadCount == 4)
    }

    @Test func anUnreadMessageExpiringDuringAnUnansweredReadIsCountedOnce() throws {
        let later = try #require(ISO8601DateFormatter().date(from: "2027-01-02T00:00:00Z"))
        var inbox = inboxWithTwo(unread: 3, expiresAt: "2027-01-01T00:00:00.000Z")
        let read = inbox.make(.read("a", true))
        let expired = inbox.expire(now: later)
        #expect(expired)
        #expect(inbox.unreadCount == 2)
        inbox.accepted(read, unreadCount: nil)
        #expect(inbox.unreadCount == 2)
        // A count that comes before the expiry is noticed here leaves it out already.
        var other = inboxWithTwo(unread: 3, expiresAt: "2027-01-01T00:00:00.000Z")
        other.receive(newInboxEvent("c", unreadCount: 3), now: later)
        #expect(other.entries["a"] == nil && other.unreadCount == 3)
    }

    @Test func theUnreadCountNeverGoesBelowZeroAndEndsAsKiroras() {
        var inbox = inboxWithTwo(unread: 1)
        let read = inbox.make(.read("a", true))
        // Kirora had saved the read already.
        inbox.state(.object(["messageIds": .array([]), "unreadCount": .int(0)]), now: nil)
        #expect(inbox.unreadCount == 0)
        inbox.accepted(read, unreadCount: 0)
        #expect(inbox.unreadCount == 0)
        inbox.state(.object(["messageIds": .array([.string("a")]), "read": .bool(true), "unreadCount": .int(0)]), now: nil)
        #expect(inbox.unreadCount == 0)
    }

    /// A full Connect's entries say whether its count holds a read still unanswered.
    @Test(arguments: [false, true])
    func aConnectsEntriesSettleAnUnansweredRead(saved: Bool) {
        var inbox = inboxWithTwo(unread: 3)
        let read = inbox.make(.read("a", true))
        inbox.connected(.object(["unchanged": .bool(false), "unreadCount": .int(saved ? 2 : 3)]), now: nil)
        inbox.receive(inboxEvent("a", read: saved), now: nil)
        inbox.receive(inboxEvent("b", read: true), now: nil)
        inbox.ready(now: nil)
        #expect(inbox.unreadCount == 2)
        inbox.accepted(read, unreadCount: 2)
        #expect(inbox.unreadCount == 2)
    }

    enum AnswerTime: CaseIterable { case beforeEntries, afterEntries }

    /// A change made before a full Connect is taken off once, whether or not its count and
    /// entries hold it already, and whether its answer comes before or after them.
    @Test(arguments: [InboxState.Edit.read("a", true), .delete("a"), .readAll], [false, true])
    func aChangeAnsweredAroundAConnectIsTakenOffOnce(_ edit: InboxState.Edit, saved: Bool) {
        for answer in AnswerTime.allCases {
            var inbox = inboxWithTwo(unread: 3)
            let change = inbox.make(edit)
            let expected = edit == .readAll ? 0 : 2
            inbox.connected(.object(["unchanged": .bool(false), "unreadCount": .int(saved ? Int64(expected) : 3)]), now: nil)
            if answer == .beforeEntries { inbox.accepted(change, unreadCount: expected) }
            if !(saved && edit == .delete("a")) { inbox.receive(inboxEvent("a", read: saved), now: nil) }
            inbox.receive(inboxEvent("b", read: true), now: nil)
            inbox.ready(now: nil)
            #expect(inbox.unreadCount == expected)
            if answer == .afterEntries { inbox.accepted(change, unreadCount: expected) }
            #expect(inbox.unreadCount == expected)
            // Never unread again, or back.
            #expect(edit == .delete("a") ? inbox.entries["a"] == nil : inbox.entries["a"]?.read == true)
        }
    }

    /// Deleted while "Mark all as read" is unanswered, and refused: it counts again.
    @Test(arguments: [false, true])
    func aNewMessageWhoseDeletionIsRefusedStillCountsAfterReadAll(refusedFirst: Bool) {
        var inbox = inboxWithTwo(unread: 3)
        let readAll = inbox.make(.readAll)
        inbox.receive(newInboxEvent("c", unreadCount: 4), now: nil)
        let delete = inbox.make(.delete("c"))
        #expect(inbox.unreadCount == 0)
        if refusedFirst { inbox.refused(delete) }
        inbox.accepted(readAll, unreadCount: 1)
        if !refusedFirst { inbox.refused(delete) }
        #expect(inbox.unreadCount == 1)
        #expect(inbox.entries["c"]?.read == false)
    }

    /// Its answer comes first, and the older "Mark all as read"'s after a reconnect.
    @Test func aMessageMarkedUnreadAfterReadAllStaysUnread() {
        var inbox = inboxWithTwo(unread: 1)
        let readAll = inbox.make(.readAll), unread = inbox.make(.read("a", false))
        inbox.accepted(unread, unreadCount: 1)
        inbox.connected(.object(["unchanged": .bool(false), "unreadCount": .int(1)]), now: nil)
        inbox.receive(inboxEvent("a"), now: nil)
        inbox.receive(inboxEvent("b", read: true), now: nil)
        inbox.ready(now: nil)
        inbox.accepted(readAll, unreadCount: 0)
        #expect(inbox.entries["a"]?.read == false)
        #expect(inbox.unreadCount == 1)
    }

    /// Changes, answers, refusals, new messages, expiries and reconnects in random orders, against
    /// a small Kirora: once all is heard, the inbox is as Kirora has it.
    @Test func anyOrderOfInboxEventsEndsAsKiroraHasIt() {
        struct Random: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return z ^ (z >> 31)
            }
        }
        enum Event { case connected(JSONValue), entry(JSONValue), state(JSONValue), ready }
        struct Call { let number: Int, edit: InboxState.Edit, refused: Bool }
        let start = Date(timeIntervalSince1970: 1_798_761_600) // 2027-01-01

        for seed in 1...500 {
            var random = Random(state: UInt64(seed)), now = start, steps: [String] = []
            var kirora: [String: (read: Bool, expires: Date)] = [:], made = 0
            var stream: [Event] = [], sent: [Call] = [], answers: [(Call, Int)] = []
            var inbox = InboxState()

            func count() -> Int { kirora.values.filter { !$0.read && $0.expires > now }.count }
            func event(_ id: String, live: Bool) -> JSONValue {
                let entry = kirora[id]!
                guard case .object(var fields) = inboxEvent(id, read: entry.read, expiresAt: isoTimestamp(entry.expires)) else { return .null }
                if live { fields["unreadCount"] = .int(Int64(count())) }
                return .object(fields)
            }
            func add(live: Bool) {
                made += 1
                kirora["m\(made)"] = (false, now.addingTimeInterval(random.next() % 3 == 0 ? 20 : 1_000_000))
                if live { stream.append(.entry(event("m\(made)", live: true))) }
            }
            func connect() {
                inbox.cutOff(now: now)
                stream = [.connected(.object(["unchanged": .bool(false), "unreadCount": .int(Int64(count()))]))]
                stream += kirora.filter { $0.value.expires > now }.keys.sorted().map { .entry(event($0, live: false)) } + [.ready]
            }
            func handle() {
                let call = sent.removeFirst()
                var ids: [String] = [], change: [String: JSONValue] = [:]
                if !call.refused {
                    switch call.edit {
                    case .read(let id, let read):
                        if kirora[id] != nil { kirora[id]!.read = read; ids = [id]; change = ["read": .bool(read)] }
                    case .delete(let id):
                        if kirora.removeValue(forKey: id) != nil { ids = [id]; change = ["deleted": .bool(true)] }
                    case .readAll:
                        ids = kirora.filter { !$0.value.read }.keys.sorted(); change = ["read": .bool(true)]
                        for id in ids { kirora[id]!.read = true }
                    }
                }
                if !ids.isEmpty {
                    change["messageIds"] = .array(ids.map { .string($0) }); change["unreadCount"] = .int(Int64(count()))
                    stream.append(.state(.object(change)))
                }
                answers.append((call, count()))
            }
            func answer() {
                let (call, unread) = answers.remove(at: Int(random.next() % UInt64(answers.count)))
                if call.refused { inbox.refused(call.number) } else { inbox.accepted(call.number, unreadCount: unread) }
            }
            func hear() {
                switch stream.removeFirst() {
                case .connected(let data): inbox.connected(data, now: now)
                case .entry(let data): inbox.receive(data, now: now)
                case .state(let data): inbox.state(data, now: now)
                case .ready: inbox.ready(now: now)
                }
            }

            for _ in 0..<3 { add(live: false) }
            connect()
            while !stream.isEmpty { hear() }
            for _ in 0..<30 {
                switch random.next() % 12 {
                case 0, 1, 2:
                    let ids = inbox.entries.keys.sorted()
                    guard !ids.isEmpty else { continue }
                    let id = ids[Int(random.next() % UInt64(ids.count))]
                    let edit: InboxState.Edit = [.read(id, true), .read(id, false), .delete(id), .readAll][Int(random.next() % 4)]
                    sent.append(Call(number: inbox.make(edit), edit: edit, refused: random.next() % 5 == 0))
                    steps.append("make \(edit) refused \(sent.last!.refused)")
                case 3, 4: if !sent.isEmpty { handle(); steps.append("saved") }
                case 5, 6: if !answers.isEmpty { answer(); steps.append("answered") }
                case 7, 8, 9: if !stream.isEmpty { steps.append("heard \(stream[0])"); hear() }
                case 10: add(live: true); steps.append("new")
                default:
                    if random.next() % 2 == 0 { connect(); steps.append("reconnect") } else {
                        now += 10; steps.append("10 seconds")
                        // Kirora tells of an unread one that expires; the inbox may notice first.
                        for (id, entry) in kirora.sorted(by: { $0.key < $1.key }) where entry.expires <= now {
                            kirora[id] = nil
                            guard !entry.read else { continue }
                            stream.append(.state(.object(["messageIds": .array([.string(id)]), "deleted": .bool(true), "unreadCount": .int(Int64(count()))])))
                        }
                        if random.next() % 2 == 0 { _ = inbox.expire(now: now) }
                    }
                }
                if inbox.unreadCount < 0 { Issue.record("below zero, seed \(seed)") }
            }
            while !sent.isEmpty { handle() }
            while !stream.isEmpty || !answers.isEmpty {
                if stream.isEmpty || (!answers.isEmpty && random.next() % 2 == 0) { answer() } else { hear() }
            }
            _ = inbox.expire(now: now)
            let expected = kirora.filter { $0.value.expires > now }.mapValues(\.read)
            guard inbox.unreadCount == count(), inbox.entries.mapValues(\.read) == expected else {
                Issue.record("seed \(seed): \(inbox.unreadCount) unread, Kirora has \(count()); \(inbox.entries.mapValues(\.read)), Kirora has \(expected)\n\(steps.map { String($0.prefix(160)) }.joined(separator: "\n"))")
                return
            }
        }
    }

    /// Read here, and too old to be sent again: the new count has it taken off already.
    @Test(arguments: [false, true])
    func aReadOfAMessageAConnectLeavesOutIsTakenOffOnce(answeredFirst: Bool) {
        var inbox = inboxWithTwo(unread: 3)
        let read = inbox.make(.read("a", true))
        inbox.connected(.object(["unchanged": .bool(false), "unreadCount": .int(2)]), now: nil)
        if answeredFirst { inbox.accepted(read, unreadCount: 2) }
        inbox.receive(inboxEvent("b", read: true), now: nil)
        inbox.ready(now: nil)
        if !answeredFirst { inbox.accepted(read, unreadCount: 2) }
        #expect(inbox.unreadCount == 2)
    }

    @Test func aPageFromBeforeAFullConnectIsDropped() throws {
        var inbox = InboxState()
        inbox.connected(.object(["unchanged": .bool(false), "inboxNextCursor": .string("c1")]), now: nil)
        inbox.ready(now: nil)
        let begun = inbox.beginPage()
        let cursor = try #require(begun)
        // A full Connect gave the newest again, with a cursor of its own.
        inbox.connected(.object(["unchanged": .bool(false), "inboxNextCursor": .string("c9")]), now: nil)
        inbox.ready(now: nil)
        inbox.addPage([inboxEvent("old")], next: nil, cursor: cursor, now: nil)
        #expect(inbox.entries.isEmpty)
        #expect(inbox.nextCursor == "c9")
    }

    @Test func aPageLoadingDuringMarkAllAsReadArrivesRead() throws {
        var inbox = InboxState()
        inbox.connected(.object(["unchanged": .bool(false), "inboxNextCursor": .string("c1"), "unreadCount": .int(3)]), now: nil)
        inbox.receive(inboxEvent("new"), now: nil)
        inbox.ready(now: nil)
        let begun = inbox.beginPage()
        let cursor = try #require(begun)
        _ = inbox.make(.readAll)
        inbox.addPage([inboxEvent("old1"), inboxEvent("old2")], next: nil, cursor: cursor, now: nil)
        #expect(Set(inbox.entries.keys) == ["new", "old1", "old2"])
        let allRead = inbox.entries.values.allSatisfy { $0.read }
        #expect(allRead)
        #expect(inbox.unreadCount == 0)
    }

    @Test func aRefusedMarkAllAsReadLeavesALoadingPageUnread() throws {
        var inbox = InboxState()
        inbox.connected(.object(["unchanged": .bool(false), "inboxNextCursor": .string("c1"), "unreadCount": .int(2)]), now: nil)
        inbox.ready(now: nil)
        let begun = inbox.beginPage()
        let cursor = try #require(begun)
        let change = inbox.make(.readAll)
        inbox.refused(change)
        inbox.addPage([inboxEvent("old1"), inboxEvent("old2")], next: nil, cursor: cursor, now: nil)
        let noneRead = inbox.entries.values.allSatisfy { !$0.read }
        #expect(inbox.entries.count == 2)
        #expect(noneRead)
    }

    @Test func aRefusedMarkAllAsReadUndoesAPageThatArrivedMeanwhile() throws {
        var inbox = InboxState()
        inbox.connected(.object(["unchanged": .bool(false), "inboxNextCursor": .string("c1"), "unreadCount": .int(2)]), now: nil)
        inbox.ready(now: nil)
        let begun = inbox.beginPage()
        let cursor = try #require(begun)
        let change = inbox.make(.readAll)
        inbox.addPage([inboxEvent("old1"), inboxEvent("old2")], next: nil, cursor: cursor, now: nil)
        inbox.refused(change)
        let noneRead = inbox.entries.values.allSatisfy { !$0.read }
        #expect(inbox.entries.count == 2)
        #expect(noneRead)
        #expect(inbox.unreadCount == 2)
    }

    @Test func anOlderRefusedReadDoesntUndoANewerOneForTheSameValue() {
        var inbox = InboxState()
        inbox.connected(.object(["unchanged": .bool(false)]), now: nil)
        inbox.receive(inboxEvent("i1"), now: nil)
        inbox.ready(now: nil)
        let first = inbox.make(.read("i1", true))
        let second = inbox.make(.read("i1", true))
        inbox.refused(first)
        inbox.accepted(second, unreadCount: 0)
        #expect(inbox.entries["i1"]?.read == true)
    }

    @Test func twoRefusedReadsForTheSameValueLeaveItUnread() {
        var inbox = InboxState()
        inbox.connected(.object(["unchanged": .bool(false), "unreadCount": .int(1)]), now: nil)
        inbox.receive(inboxEvent("i1"), now: nil)
        inbox.ready(now: nil)
        let first = inbox.make(.read("i1", true))
        let second = inbox.make(.read("i1", true))
        inbox.refused(first)
        inbox.refused(second)
        #expect(inbox.entries["i1"]?.read == false)
        #expect(inbox.unreadCount == 1)
    }

    @Test func aRefusedDeleteDoesntBringBackOneKiroraDeleted() {
        var inbox = InboxState()
        inbox.connected(.object(["unchanged": .bool(false)]), now: nil)
        inbox.receive(inboxEvent("i1"), now: nil)
        inbox.ready(now: nil)
        let change = inbox.make(.delete("i1"))
        inbox.state(.object(["messageIds": .array([.string("i1")]), "deleted": .bool(true), "unreadCount": .int(0)]), now: nil)
        inbox.refused(change)
        #expect(inbox.entries.isEmpty)
    }

    @Test func theAppHearsOfAnInboxMessageThatExpires() async throws {
        let (app, _) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        let heard = Locked<[KiroraInboxState]>([])
        kirora.addInboxListener { change in heard.withLock { $0.append(change) } }
        // A second after Kirora's time now, with no event to say it's gone.
        stream.send("inbox", inboxEvent("i1", expiresAt: "2027-01-01T00:00:01.000Z"))
        stream.send("inbox", inboxEvent("i2"))
        stream.send("ready", .object(["stateVersion": .int(1)]))
        stream.send("inboxState", .object(["unreadCount": .int(2)]))
        #expect(await eventually { heard.current.last?.messages.count == 2 })
        #expect(await eventually { heard.current.last?.messages.map(\.messageId) == ["i2"] && heard.current.last?.unreadCount == 1 })
        #expect(kirora.getInboxMessages().map(\.messageId) == ["i2"])
    }

    @Test func anInboxMessageArrivingLiveExpiresToo() async throws {
        let (app, _) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        let heard = Locked<[KiroraInboxState]>([])
        kirora.addInboxListener { change in heard.withLock { $0.append(change) } }
        stream.send("ready", .object(["stateVersion": .int(1)]))
        stream.send("inboxState", .object(["unreadCount": .int(0)]))
        // After the full list: one that arrives on its own, gone a second from now.
        stream.send("inbox", inboxEvent("i1", expiresAt: "2027-01-01T00:00:01.000Z"))
        #expect(await eventually { heard.current.last?.messages.map(\.messageId) == ["i1"] })
        #expect(await eventually { heard.current.last?.messages.isEmpty == true })
    }

    @Test func goesOnFromTheStepItWasLeftOnWhereThatStepShows() async throws {
        let (app, presenter) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        func step(_ id: String, _ screen: String) -> JSONValue {
            .object([
                "id": .string(id), "root": .object(["type": .string("text"), "id": .string("t\(id)"), "text": .string("Hi")]),
                "pageRules": .object(["include": .array([.object(["platform": .string("ios"), "value": .string(screen)])])]),
            ])
        }
        stream.send("delivery", inAppDelivery("m1", fields: ["steps": .array([step("s1", "Home"), step("s2", "Checkout")])]))
        kirora.trackScreenView("Home")
        #expect(await eventually { presenter.onScreen == ["m1"] })
        // The contact moved on to the second step, which shows on another screen.
        presenter.showing("m1")?.keep(InAppResume(path: ["s1", "s2"], displayId: "d1", locked: 0, completed: false, entries: [:]))
        await settle()
        presenter.end("m1", .putBack)
        await settle()
        #expect(presenter.shown.count == 1)
        kirora.trackScreenView("Checkout")
        #expect(await eventually { presenter.shown.count == 2 })
        #expect(presenter.showing("m1")?.resume?.path == ["s1", "s2"])
    }

    /// The same display coming back: Kirora isn't asked again, and nothing entered is saved.
    @Test func aPausedDisplayComesBackWithoutAnotherConfirm() async throws {
        let (app, presenter) = withPresenter()
        let (kirora, stream) = try await signedIn(app, options: { $0.trackSessions = true })
        stream.send("delivery", inAppDelivery("m1", mode: "banner"))
        #expect(await eventually { presenter.onScreen == ["m1"] })
        var place = InAppResume(path: ["s1"], displayId: "d1", locked: 0, completed: false, entries: ["name": .text("Ada")])
        place.pausedDisplay = .init(revision: 1, tabs: [:], videosReported: [], htmlTracks: 0, isStepShown: true, messageTimeLeft: nil, stepTimeLeft: nil)
        presenter.showing("m1")?.keep(place)
        await settle()
        await kirora.inApp!.file.writesDone()
        let saved = String(decoding: try Data(contentsOf: kirora.inApp!.file.url), as: UTF8.self)
        #expect(saved.contains("m1") && !saved.contains("Ada"))
        presenter.end("m1", .putBack)
        #expect(await eventually { presenter.shown.count == 2 })
        #expect(presenter.showing("m1")?.resume == place)
        #expect(app.server.requests("POST", "/client/v1/in-app/messages/m1/confirm").count == 1)
        // Snoozed, that display is over: the next is asked for as any other.
        presenter.end("m1", .snoozed(0.05))
        #expect(await eventually { presenter.shown.count == 3 })
        #expect(presenter.showing("m1")?.resume == nil)
        #expect(app.server.requests("POST", "/client/v1/in-app/messages/m1/confirm").count == 2)
    }

    /// The visit it was shown in is over by the time it leaves: it starts again.
    @Test func aDisplayFromAnEarlierVisitDoesNotGoOn() async throws {
        let (app, presenter) = withPresenter()
        let (kirora, stream) = try await signedIn(app, options: { $0.trackSessions = true })
        stream.send("delivery", inAppDelivery("m1", mode: "banner"))
        #expect(await eventually { presenter.onScreen == ["m1"] })
        app.clock.advance(31 * 60)
        kirora.track("Back")
        var place = InAppResume(path: ["s1"], displayId: "d1", locked: 0, completed: false, entries: ["name": .text("Ada")])
        place.pausedDisplay = .init(revision: 1, tabs: [:], videosReported: [], htmlTracks: 0, isStepShown: true, messageTimeLeft: nil, stepTimeLeft: nil)
        presenter.showing("m1")?.keep(place)
        await settle()
        presenter.end("m1", .putBack)
        #expect(await eventually { presenter.shown.count == 2 })
        #expect(presenter.showing("m1")?.resume == nil)
        #expect(app.server.requests("POST", "/client/v1/in-app/messages/m1/confirm").count == 2)
    }

    @Test func aRevisionWithoutTheStepItWasLeftOnStartsAgain() async throws {
        let (app, presenter) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        func step(_ id: String) -> JSONValue {
            .object(["id": .string(id), "root": .object(["type": .string("text"), "id": .string("t\(id)"), "text": .string("Hi")])])
        }
        stream.send("delivery", inAppDelivery("m1", fields: ["steps": .array([step("s1"), step("s2")])]))
        kirora.trackScreenView("Home")
        #expect(await eventually { presenter.onScreen == ["m1"] })
        presenter.showing("m1")?.keep(InAppResume(path: ["s1", "s2"], displayId: "d1", locked: 0, completed: false, entries: [:]))
        // Paused, so the first revision doesn't show again before the next one arrives.
        kirora.pauseInApp()
        await settle()
        presenter.end("m1", .putBack)
        // Its second step is gone in the next revision: it starts from its first.
        stream.send("delivery", inAppDelivery("m1", revision: 2, fields: ["steps": .array([step("s1")])]))
        await settle()
        kirora.resumeInApp()
        #expect(await eventually { presenter.shown.count == 2 })
        #expect(presenter.showing("m1")?.resume == nil)
    }

    @Test func aTourWhoseElementNeverCameWaitsForTheNextVisit() async throws {
        let (app, presenter) = withPresenter()
        let kirora = app.start(trackSessions: true)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        kirora.track("Opened Home")
        app.inAppScene.setElements(["save"])
        stream.send("delivery", inAppDelivery("t1", mode: "tooltip"))
        #expect(await eventually { presenter.onScreen == ["t1"] })
        presenter.showing("t1")?.keep(InAppResume(path: [], displayId: "d1", locked: 0, completed: false, entries: [:], ended: true))
        await settle()
        presenter.end("t1", .putBack)
        app.inAppScene.setElements([])
        app.inAppScene.setElements(["save"])
        await settle()
        #expect(presenter.shown.count == 1)
        // A visit ends after 30 minutes without activity: the tour starts again in the next.
        app.clock.advance(31 * 60)
        app.inAppScene.setElements([])
        app.inAppScene.setElements(["save"])
        #expect(await eventually { presenter.shown.count == 2 })
        #expect(presenter.showing("t1")?.resume == nil)
    }

    /// As the display does it: the place is kept, then the message goes, at once.
    @Test func aTourThatJustEndedIsNeverPickedAgain() async throws {
        for _ in 0..<20 {
            let (app, presenter) = withPresenter()
            let (kirora, stream) = try await signedIn(app)
            app.inAppScene.setElements(["save"])
            stream.send("delivery", inAppDelivery("t1", mode: "tooltip"))
            #expect(await eventually { presenter.onScreen == ["t1"] })
            for path in [["s1"], ["s1", "s1"]] {
                presenter.showing("t1")?.keep(InAppResume(path: path, displayId: "d1", locked: 0, completed: false, entries: [:]))
            }
            presenter.showing("t1")?.keep(.ended(displayId: "d1"))
            presenter.end("t1", .putBack)
            await settle(0.05)
            #expect(presenter.shown.count == 1)
            kirora.destroy()
        }
    }

    @Test func aResumedTourStepIsShownWhenItCanBeScrolledTo() async throws {
        let (app, presenter) = withPresenter()
        let (_, stream) = try await signedIn(app)
        // The first step waits until the contact can see its element.
        app.inAppScene.setElements([], reachable: ["save"])
        stream.send("delivery", inAppDelivery("t1", mode: "tooltip"))
        await settle()
        #expect(presenter.shown.isEmpty)
        app.inAppScene.setElements(["save"])
        #expect(await eventually { presenter.onScreen == ["t1"] })
        presenter.showing("t1")?.keep(InAppResume(path: ["s1"], displayId: "d1", locked: 0, completed: false, entries: [:]))
        app.inAppScene.setElements([], reachable: ["save"])
        presenter.end("t1", .putBack)
        #expect(await eventually { presenter.shown.count == 2 })
        // Only as it went on.
        #expect(presenter.scrolledTo.current == ["save"])
    }

    /// A wrapper's scroll takes a while: the app may pause, or move to another screen.
    @Test func aTourIsNotShownIfTheAppPausedWhileItScrolled() async throws {
        let (app, presenter) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        app.inAppScene.setElements(["save"])
        stream.send("delivery", inAppDelivery("t1", mode: "tooltip"))
        #expect(await eventually { presenter.onScreen == ["t1"] })
        presenter.whileScrolling.withLock { $0 = {
            kirora.pauseInApp()
            await kirora.inApp!.run(.flush)
        } }
        presenter.showing("t1")?.keep(InAppResume(path: ["s1"], displayId: "d1", locked: 0, completed: false, entries: [:]))
        presenter.end("t1", .putBack)
        #expect(await eventually { !presenter.scrolledTo.current.isEmpty })
        await settle()
        #expect(presenter.shown.count == 1)
        presenter.whileScrolling.withLock { $0 = nil }
        kirora.resumeInApp()
        #expect(await eventually { presenter.shown.count == 2 })
    }

    @Test func aResumedTourStepWhoseElementNeverComesEndsTheTour() async throws {
        let (app, presenter) = withPresenter()
        app.inAppTiming.elementWait = 0.3
        let kirora = app.start(trackSessions: true)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        app.inAppScene.setElements(["save"])
        stream.send("delivery", inAppDelivery("t1", mode: "tooltip"))
        #expect(await eventually { presenter.onScreen == ["t1"] })
        presenter.showing("t1")?.keep(InAppResume(path: [], displayId: "d1", locked: 0, completed: false, entries: [:]))
        await settle()
        app.inAppScene.setElements([])
        presenter.end("t1", .putBack)
        #expect(await eventually { reported(app).contains { $0["reason"] == .string("elementMissing") && $0["displayId"] == .string("d1") } })
        // Ended for the visit: not shown again when the element comes.
        app.inAppScene.setElements(["save"])
        await settle()
        #expect(presenter.shown.count == 1)
    }

    @Test func aTourWhoseElementNeverCameStaysEndedAfterARestart() async throws {
        let (app, presenter) = withPresenter()
        app.inAppTiming.elementWait = 0.3
        func launch(_ number: Int) async throws -> (Kirora, FakeStream) {
            let kirora = app.start(trackSessions: true)
            app.lifecycle.fire(.launched)
            try await kirora.identify(userToken("u1"))
            let stream = try #require(await app.server.stream(number))
            stream.send("connected", connectedEvent())
            app.inAppScene.setElements(["save"])
            stream.send("delivery", inAppDelivery("t1", mode: "tooltip"))
            return (kirora, stream)
        }
        let (first, _) = try await launch(0)
        #expect(await eventually { presenter.onScreen == ["t1"] })
        presenter.showing("t1")?.keep(InAppResume(path: [], displayId: "d1", locked: 0, completed: false, entries: [:]))
        await settle()
        app.inAppScene.setElements([])
        presenter.end("t1", .putBack)
        #expect(await eventually { reported(app).contains { $0["reason"] == .string("elementMissing") } })
        await first.inApp!.run(.background)
        await first.inApp!.file.writesDone()
        first.destroy()
        await settle()
        app.clock.advance(5 * 60)
        // Its element is there now, but it ended for the visit: only the next message shows.
        let (_, stream) = try await launch(1)
        stream.send("delivery", inAppDelivery("m2"))
        #expect(await eventually { presenter.shownIds.last == "m2" })
        #expect(presenter.shownIds == ["t1", "m2"])
    }

    @Test func leavingTheScreenStartsATourStepsWaitOver() async throws {
        let (app, presenter) = withPresenter()
        app.inAppTiming.elementWait = 0.6
        let (_, stream) = try await signedIn(app)
        app.inAppScene.setScreen("Home")
        app.inAppScene.setElements(["save"])
        stream.send("delivery", inAppDelivery("t1", mode: "tooltip", fields: ["pageRules": .object(["include": .array([.object(["platform": .string("ios"), "value": .string("Home")])])])]))
        #expect(await eventually { presenter.onScreen == ["t1"] })
        presenter.showing("t1")?.keep(InAppResume(path: ["s1"], displayId: "d1", locked: 0, completed: false, entries: [:]))
        app.inAppScene.setElements([])
        presenter.end("t1", .putBack)
        await settle(0.1)
        app.inAppScene.setScreen("Settings")
        await settle(0.7)
        app.inAppScene.setScreen("Home")
        await settle(0.1)
        app.inAppScene.setElements(["save"])
        #expect(await eventually(2) { presenter.shown.count == 2 })
    }

    @Test(arguments: [false, true]) func onlyKirorasOwn400StopsTheStream(kiroras: Bool) async throws {
        let (app, _) = withPresenter()
        let refusing = Locked(true)
        app.server.answer { request in
            guard request.path == "/client/v1/in-app/connect", refusing.current else { return nil }
            return kiroras ? .error(400, "VALIDATION_ERROR") : FakeAnswer(status: 400, body: nil)
        }
        let kirora = app.start(trackSessions: false)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        #expect(await eventually { !app.server.requests("POST", "/client/v1/in-app/connect").isEmpty })
        await settle()
        refusing.withLock { $0 = false }
        #expect(await app.server.stream(0, within: 1) != nil || kiroras)
        if kiroras { #expect(app.server.requests("POST", "/client/v1/in-app/connect").count == 1) }
    }

    @Test func theInboxOpensAfterASignInUnderWay() async throws {
        let (app, presenter) = withPresenter()
        let kirora = app.start(fetchUserToken: {
            try await Task.sleep(nanoseconds: 300_000_000)
            return userToken("u1")
        }, trackSessions: false)
        app.lifecycle.fire(.launched)
        Task { try? await kirora.identify() }
        await settle(0.05)
        kirora.openInbox()
        #expect(await eventually(3) { presenter.inboxOpened.current == 1 })
    }

    @Test func theInboxDoesNotWaitForPushRegistration() async throws {
        let (app, presenter) = withPresenter()
        app.inAppTiming.streamWait = 0.5
        app.server.answer { request in
            guard request.path.contains("push") || request.path.contains("devices") else { return nil }
            return FakeAnswer(status: 0, body: nil, offline: true, delay: 2)
        }
        let kirora = app.start(push: .enabled, trackSessions: false)
        app.lifecycle.fire(.launched)
        let signIn = Task { try? await kirora.identify(userToken("u1")) }
        await settle(0.1)
        kirora.openInbox()
        #expect(await eventually(1) { presenter.inboxOpened.current == 1 })
        // Still registering: the inbox didn't wait for it.
        #expect(app.server.requests.contains { $0.path.contains("push") || $0.path.contains("devices") })
        await signIn.value
    }

    /// Refuses the token of `calls`, with nothing to replace it.
    private func refusing(_ app: TestApp, _ calls: @escaping @Sendable (String) -> Bool) {
        app.server.answer { calls($0.path) ? .error(401, "UNAUTHORIZED") : nil }
    }

    @Test func aTokenFailureAfterAMessageAskedForIsToldToTheApp() async throws {
        let (app, presenter) = withPresenter()
        let reasons = Locked(0)
        let kirora = app.start(onAuthenticationFailed: { _ in reasons.withLock { $0 += 1 } }, trackSessions: false)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        app.server.answer { request in
            if request.path == "/client/v1/in-app/show" { return .ok(.object(["decision": .string("show"), "delivery": inAppDelivery("help")])) }
            return request.path.hasSuffix("/m2/confirm") ? .error(401, "UNAUTHORIZED") : nil
        }
        try await kirora.showMessage("campaign_help")
        #expect(await eventually { presenter.onScreen == ["help"] })
        stream.send("delivery", inAppDelivery("m2"))
        await settle()
        // The next message is confirmed as this one closes, long after the call returned.
        presenter.end("help")
        #expect(await eventually(2) { reasons.current == 1 })
    }

    @Test(arguments: [true, false]) func aTokenFailureInThePanelIsToldToTheApp(fromPanel: Bool) async throws {
        let (app, _) = withPresenter()
        let reasons = Locked(0)
        let kirora = app.start(onAuthenticationFailed: { _ in reasons.withLock { $0 += 1 } }, trackSessions: false)
        app.lifecycle.fire(.launched)
        try await kirora.identify(userToken("u1"))
        refusing(app) { $0.hasSuffix("/inbox/read-all") }
        // The app's own call hears it itself.
        await #expect(throws: (any Error).self) { try await kirora.beginMarkAllInboxMessagesRead(fromPanel: fromPanel).value }
        await settle(0.3)
        #expect(reasons.current == (fromPanel ? 1 : 0))
    }

    @Test func aTourStepsWaitDoesNotCountWhilePaused() async throws {
        let (app, presenter) = withPresenter()
        app.inAppTiming.elementWait = 0.6
        let (kirora, stream) = try await signedIn(app)
        app.inAppScene.setElements(["save"])
        stream.send("delivery", inAppDelivery("t1", mode: "tooltip"))
        #expect(await eventually { presenter.onScreen == ["t1"] })
        presenter.showing("t1")?.keep(InAppResume(path: ["s1"], displayId: "d1", locked: 0, completed: false, entries: [:]))
        app.inAppScene.setElements([])
        presenter.end("t1", .putBack)
        await settle(0.1)
        await kirora.inApp!.run(.pause)
        app.inAppScene.setElements(["other"])
        await settle(0.8)
        await kirora.inApp!.run(.resume)
        await settle(0.1)
        app.inAppScene.setElements(["save"])
        #expect(await eventually(2) { presenter.shown.count == 2 })
    }

    @Test func askingForAMessageGivesUpWhenKiroraIsSlow() async throws {
        let (app, presenter) = withPresenter()
        app.inAppTiming.confirmTimeout = 0.2
        app.server.answer { request in
            guard request.path == "/client/v1/in-app/show" else { return nil }
            var answer = FakeAnswer.ok(.object(["decision": .string("show"), "delivery": inAppDelivery("help")]))
            answer.delay = 0.6
            return answer
        }
        let (kirora, _) = try await signedIn(app)
        #expect(await eventually { await kirora.inApp!.inApp.isStreamOpen })
        await #expect(throws: KiroraError.self) { try await kirora.showMessage("campaign_help") }
        await settle(0.6)
        #expect(presenter.shown.isEmpty)
    }

    @Test func askingForAMessageOnScreenLeavesItAsItIs() async throws {
        let (app, presenter) = withPresenter()
        let home = inAppDelivery("m1", fields: ["pageRules": .object(["include": .array([.object(["platform": .string("ios"), "value": .string("Home")])])])])
        app.server.answer { $0.path == "/client/v1/in-app/show" ? .ok(.object(["decision": .string("show"), "delivery": home])) : nil }
        let (kirora, stream) = try await signedIn(app)
        kirora.trackScreenView("Home")
        stream.send("delivery", home)
        #expect(await eventually { presenter.onScreen == ["m1"] })
        try await kirora.showMessage("campaign_1")
        // It still keeps to its own screens.
        kirora.trackScreenView("Checkout")
        presenter.end("m1", .putBack)
        await settle(0.3)
        #expect(presenter.shown.count == 1)
    }

    @Test func aSlowTokenDoesNotUseUpConfirmsTime() async throws {
        let (app, presenter) = withPresenter()
        app.inAppTiming.confirmTimeout = 0.3
        let asked = Locked(0)
        app.server.answer { request in
            guard request.path.hasSuffix("/confirm"), request.token == userToken("u1") else { return nil }
            return .error(401, "UNAUTHORIZED")
        }
        let kirora = app.start(fetchUserToken: {
            let first = asked.withLock { count -> Bool in count += 1; return count == 1 }
            if first { return userToken("u1") }
            try await Task.sleep(nanoseconds: 700_000_000)
            return userToken("u1", issuedAt: 1_799_999_100)
        }, trackSessions: false)
        app.lifecycle.fire(.launched)
        try await kirora.identify()
        let stream = try #require(await app.server.stream(0))
        stream.send("connected", connectedEvent())
        stream.send("delivery", inAppDelivery("m1"))
        #expect(await eventually { presenter.shownIds == ["m1"] })
        #expect(app.server.requests.filter { $0.path.hasSuffix("/confirm") }.count == 2)
    }

    @Test func aMessageRevisedIntoAnotherPlaceWaitsForIt() async throws {
        let (app, presenter) = withPresenter()
        let (_, stream) = try await signedIn(app)
        app.server.answer { request in
            request.path == "/client/v1/in-app/messages/b1/confirm"
                ? .ok(.object(["decision": .string("showRevised"), "delivery": inAppDelivery("b1", revision: 2)])) : nil
        }
        stream.send("connected", connectedEvent())
        stream.send("delivery", inAppDelivery("m0"))
        #expect(await eventually { presenter.onScreen == ["m0"] })
        // A banner, revised into a modal while one is on screen.
        stream.send("delivery", inAppDelivery("b1", mode: "banner"))
        #expect(await eventually { app.server.requests("POST", "/client/v1/in-app/messages/b1/confirm").count >= 1 })
        await settle(0.3)
        #expect(presenter.onScreen == ["m0"])
        presenter.end("m0")
        #expect(await eventually { presenter.onScreen == ["b1"] })
    }

    @Test func theInboxChangesHereAtOnceAndBackIfKiroraRefuses() async throws {
        let (app, _) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        let heard = Locked<[KiroraInboxState]>([])
        kirora.addInboxListener { change in heard.withLock { $0.append(change) } }
        // After a full connect, the entries that follow are all there are, once `ready`.
        stream.send("inbox", inboxEvent("i1"))
        stream.send("ready", .object(["stateVersion": .int(1)]))
        stream.send("inboxState", .object(["unreadCount": .int(1)]))
        #expect(await eventually { heard.current.last?.unreadCount == 1 && heard.current.last?.messages.count == 1 })
        #expect(kirora.getInboxMessages().map(\.messageId) == ["i1"])

        app.server.answer { $0.method == "PUT" && $0.path == "/client/v1/inbox/i1/read" ? .error(500, "INTERNAL") : nil }
        await #expect(throws: KiroraError.self) { try await kirora.markInboxMessageRead("i1") }
        #expect(kirora.getInboxMessages().first?.read == false)

        app.server.answer { $0.path == "/client/v1/inbox/i1/read" ? .ok(.object(["unreadCount": .int(0)])) : nil }
        try await kirora.markInboxMessageRead("i1")
        #expect(await eventually { kirora.getInboxMessages().first?.read == true })
        let sent = try #require(app.server.requests("PUT", "/client/v1/inbox/i1/read").last)
        #expect(sent.body == .object(["read": .bool(true)]))
        // The first read is the message's open.
        #expect(await eventually { reported(app).contains { $0["type"] == .string("displayed") && $0["messageId"] == .string("i1") } })

        try await kirora.deleteInboxMessage("i1")
        #expect(await eventually { kirora.getInboxMessages().isEmpty })
        #expect(app.server.requests("DELETE", "/client/v1/inbox/i1").count == 1)
    }

    @Test func deletingAMessageNotInThisInboxSendsNothing() async throws {
        let (app, _) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        stream.send("ready", .object(["stateVersion": .int(1)]))
        await settle()
        await #expect(throws: KiroraError.self) { try await kirora.deleteInboxMessage("someone-elses") }
        #expect(app.server.requests("DELETE", "/client/v1/inbox/someone-elses").isEmpty)
    }

    @Test func openingAnInboxMessageReportsTheTap() async throws {
        let (app, _) = withPresenter()
        let (kirora, stream) = try await signedIn(app)
        stream.send("inbox", inboxEvent("i1"))
        stream.send("ready", .object(["stateVersion": .int(1)]))
        #expect(await eventually { kirora.getInboxMessages().count == 1 })
        kirora.openInboxMessage("i1")
        #expect(await eventually { reported(app).contains { $0["type"] == .string("clicked") && $0["messageId"] == .string("i1") } })
        #expect(await eventually { !app.server.requests("PUT", "/client/v1/inbox/i1/read").isEmpty })
    }
}

struct InboxTimeTests {
    @Test func showsHowLongAgoThenTheDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        // Wednesday 16 December 2026, 15:00.
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 15))!
        func ago(_ seconds: TimeInterval) -> String { inboxTime(now.addingTimeInterval(-seconds), now: now, calendar: calendar) }
        #expect(ago(30) == "Now")
        #expect(ago(120) == "2 min")
        #expect(ago(3600) == "1 h")
        #expect(ago(5 * 3600) == "5 h")
        #expect(ago(16 * 3600) == "Yesterday")
        #expect(ago(2 * 86400) == "Mon")
        #expect(ago(14 * 86400) == "2 Dec")
        #expect(ago(400 * 86400) == "11 Nov 2025")
        // In the inbox's language, by the system's formats.
        func french(_ seconds: TimeInterval) -> String { inboxTime(now.addingTimeInterval(-seconds), now: now, calendar: calendar, language: "fr") }
        #expect(french(16 * 3600) == "Hier")
        #expect(french(2 * 86400).lowercased().hasPrefix("lun"))
        #expect(french(14 * 86400).contains("déc"))
        #expect(french(120).contains("2"))
    }
}
