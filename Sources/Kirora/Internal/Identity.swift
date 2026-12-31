import Foundation

/// One signed-in user. A new object each time the user changes, so work started for a user
/// captures it, and `identity.user === user` tells whether that user is still signed in. A
/// refreshed token replaces `token` on the same object.
final class SignedInUser: @unchecked Sendable {
    /// The token, and when it expires (unverified, or nil), read once per token.
    private let current: Locked<(token: String, expiry: Date?)>
    /// Tells users apart, e.g. to own their queued events: the token's `sub`, unverified
    /// (Kirora checks the signature). A token without one can't be told apart from another
    /// user's, so it gets an id of its own, new for each sign-in.
    let subject: String
    /// The token's `sub`, or nil. A refreshed token must have the same, and one without it
    /// is never taken.
    let tokenSubject: String?

    /// Opened once in-app messages know of this sign-in (`Identity.arrived(within:)`).
    let arriving: Gate
    /// How many logouts had begun when identify() was called for them: the next one signs
    /// them out.
    let logoutsBefore: Int

    /// `now`: the device's clock as the token arrives (see ``expiryOf(_:now:)``).
    init(token: String, now: Date = Date(), arriving: Gate = Gate(), logoutsBefore: Int = 0) {
        self.arriving = arriving
        self.logoutsBefore = logoutsBefore
        let claims = claimsOf(token)
        current = Locked((token, expiryOf(claims, now: now)))
        tokenSubject = claims.subject
        subject = tokenSubject ?? "\(unnamedSubjectPrefix)\(newId())"
    }

    var token: String { current.current.token }

    /// A refreshed token, arriving at `now`, replaces this one.
    func replaceToken(_ token: String, now: Date) {
        let expiry = expiryOf(claimsOf(token), now: now)
        current.withLock { $0 = (token, expiry) }
    }

    /// The token and its `exp`, together.
    var tokenAndExpiry: (token: String, expiry: Date?) { current.current }

    private let refusedFlag = Locked(false)
    /// Kirora refused this user's token with nothing to replace it (no `fetchUserToken`):
    /// nothing is sent as them again. The next identify() signs in a new user.
    var tokenRefused: Bool { refusedFlag.current }
    func refuseToken() { refusedFlag.withLock { $0 = true } }
    /// This user, unless their token was refused: nothing goes as them then.
    var unlessRefused: SignedInUser? { tokenRefused ? nil : self }

    private let confirmedFlag = Locked(false)
    /// Kirora has accepted this user's token at least once.
    var confirmed: Bool { confirmedFlag.current }
    func confirm() {
        confirmedFlag.withLock { $0 = true }
        failureReported.withLock { $0 = false }
    }

    /// The app was told this user's token failed, and no request has succeeded since.
    private let failureReported = Locked(false)
    /// True if the app is still to be told of a failure: once per failure, not per retry.
    func claimFailureReport() -> Bool { failureReported.claimOnce() }
}

/// Who is signed in, and every rule for moving from one user to the next:
///
/// - The latest `signIn()` or `end()` wins, whatever order tokens arrive in. `signOut()`
///   only signs out the user it names, so a newer sign-in still wins.
/// - Calls take their order as they're made: a logout signs out whoever an earlier
///   `signIn()` signs in, even later, and never a user from a later one.
/// - Work started for one user never carries on as the next: it captures `user`.
/// - A refused token is refreshed once, shared by every call that was refused.
///
/// The token is kept in memory only.
final class Identity: @unchecked Sendable {
    private struct State {
        var user: SignedInUser?
        /// Counts signIn() and end() calls, so only the latest sets the user.
        var calls = 0
        /// The call that last decided who's signed in: an earlier one can't any more.
        var decidedBy = 0
        /// Calls that sign no one in: a later one was made with no logout between them, or
        /// a logout stopped waiting for them.
        var abandoned: Set<Int> = []
        /// Counts the logouts begun, and how many had as the latest signIn() was called.
        var logouts = 0
        var logoutsBeforeSignIn = 0
        var signingIn: Task<Void, Error>?
        /// The `sub` of the token the latest signIn() was given; nil if it fetches one.
        var signingInSubject: String?
        /// Set once a later signIn() replaces the latest, with no logout between them.
        var isSigningInReplaced: Locked<Bool>?
        /// Opens once the latest sign-in has signed its user in, before the work that follows
        /// it, such as push registration, which may be slow; or once it ended without.
        var arriving: Gate?
        /// Whom the latest sign-in signed in, once it has.
        var arrival: Locked<SignedInUser?>?
        var pendingRefresh: Task<String, Error>?
        /// Refreshes the token shortly before it expires.
        var refreshTimer: Task<Void, Never>?

        /// The latest sign-in hasn't signed its user in yet, or ended.
        var isSignInUnderWay: Bool { arriving.map { !$0.isOpen } ?? false }
        /// The signed-in user, unless a logout has begun since they signed in.
        var capturingUser: SignedInUser? { user.flatMap { $0.logoutsBefore == logouts ? $0 : nil } }
        /// The latest sign-in hasn't settled who's signed in, and may sign in someone other
        /// than `user`.
        func maySignInAnother(than user: SignedInUser) -> Bool {
            isSignInUnderWay && decidedBy < calls && signingInSubject != user.subject
        }

        /// No one is signed in, or signing out; nothing is pending for whoever was.
        mutating func clearUser() {
            user = nil
            // Not one still to come, which a later sign-in is waiting for.
            if arrival?.current != nil { arrival = nil }
            pendingRefresh = nil
            refreshTimer?.cancel()
            refreshTimer = nil
        }
    }

    private let state = Locked(State())
    private let fetchUserToken: (@Sendable () async throws -> String?)?
    private let tokenTimeout: Double
    /// The device's clock, against the token's `exp`.
    private let now: @Sendable () -> Date
    /// The app's `onAuthenticationFailed`.
    private let onAuthenticationFailed: (@MainActor @Sendable (AuthenticationFailureReason) -> Void)?
    /// True while a public method makes the call and throws its failure to the app itself:
    /// then `onAuthenticationFailed` isn't told.
    @TaskLocal static var callerHearsFailures = false

    init(
        fetchUserToken: (@Sendable () async throws -> String?)?, tokenTimeout: Double = 30,
        onAuthenticationFailed: (@MainActor @Sendable (AuthenticationFailureReason) -> Void)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fetchUserToken = fetchUserToken
        self.tokenTimeout = tokenTimeout
        self.onAuthenticationFailed = onAuthenticationFailed
        self.now = now
    }

    var user: SignedInUser? { state.withLock { $0.user } }

    /// The signed-in user, unless Kirora refused their token with nothing to replace it (no
    /// `fetchUserToken`): then nothing goes as them until identify() gives a new one.
    var sendingUser: SignedInUser? { user?.unlessRefused }

    /// `user`'s token failed outside any call the app made: tells `onAuthenticationFailed`,
    /// once per failure (again only after a request succeeds, or a new identify()).
    ///
    /// Not when a public method throws the failure to the app itself
    /// (``callerHearsFailures``): that counts as telling it, so work failing alongside isn't
    /// told again. Waits for a sign-in under way, which may throw the same failure; then
    /// checks, on the main actor just before telling the app, that `user` is still the one
    /// signed in.
    func reportFailure(_ reason: AuthenticationFailureReason, as user: SignedInUser) {
        guard let onAuthenticationFailed, !Task.isCancelled else { return }
        if Self.callerHearsFailures {
            _ = user.claimFailureReport()
            return
        }
        Task.detached {
            await self.settled()
            await MainActor.run {
                guard self.capturingUser === user, user.claimFailureReport() else { return }
                onAuthenticationFailed(reason)
            }
        }
    }

    /// The signed-in user, unless a logout has begun since they signed in: then they're only
    /// signed in to send and detach. Whose a new event is: ``capturingSubject``.
    var capturingUser: SignedInUser? { state.withLock { $0.capturingUser } }

    /// Whom a call the app makes now is about, fixed before this returns: the user of a
    /// sign-in under way, else whoever is signed in, and never one from a later identify().
    /// The task ends once that sign-in has; nil if it signs no one in, nobody is signed in, or
    /// a logout has begun.
    func startFindingUser() -> Task<SignedInUser?, Never> {
        state.withLock { state in
            guard state.logoutsBeforeSignIn == state.logouts else { return Task { nil } }
            let signIn = state.signingIn, signedIn = state.user
            let arrival = state.isSignInUnderWay ? state.arrival : nil
            return Task {
                _ = try? await signIn?.value
                return arrival.map { $0.current } ?? signedIn
            }
        }
    }

    /// Whose an inbox change called now is: the user a sign-in under way signs in, or whoever
    /// is signed in; never a later one's. Waits for that sign-in for `seconds` at most, and
    /// not for the push registration that follows. Nil with nobody signed in, or signing out.
    func startFindingInboxUser(within seconds: Double) -> Task<SignedInUser?, Error> {
        state.withLock { state in
            guard state.logoutsBeforeSignIn == state.logouts else { return Task { nil } }
            let signedIn = state.user
            guard state.isSignInUnderWay, let arriving = state.arriving, let arrival = state.arrival else { return Task { signedIn } }
            return Task {
                await arriving.wait(upTo: seconds)
                guard arriving.isOpen else { throw signInTooSlow }
                // One that failed leaves whoever was signed in.
                return arrival.current ?? signedIn
            }
        }
    }

    /// A logout has begun since `user` signed in.
    func isLeaving(_ user: SignedInUser) -> Bool {
        state.withLock { user.logoutsBefore != $0.logouts }
    }

    /// Whose an event tracked now is; nil if it waits for the next sign-in. While an
    /// identify() may still sign someone else in, it waits for whoever that is: if the call
    /// fails, it stays waiting, as it may not be the user's who's still signed in.
    var capturingSubject: String? {
        state.withLock { state in
            guard let user = state.capturingUser, !state.maySignInAnother(than: user) else { return nil }
            return user.subject
        }
    }

    /// A logout as it began.
    struct Logout: Sendable {
        /// Its own among every client's, for the events it marks as dropped.
        let id = newId()
        /// Which it is since launch, from 1.
        let number: Int
        /// Who was signed in.
        let user: SignedInUser?
        /// The latest sign-in, for the logout to wait for, and its call.
        let signIn: Task<Void, Error>?
        let call: Int
        /// That sign-in was called since the logout before, and hadn't signed its user in yet.
        let isSignInUnderWay: Bool
        /// It drops every event waiting for a sign-in: they're those of the user it signs
        /// out. With nobody to sign out, or only someone an earlier logout is signing out, it
        /// drops only those on a signed-in user's visit.
        let dropsAllWaitingEvents: Bool
    }

    /// A logout begins: nothing new joins whoever is signed in, or whoever a sign-in already
    /// under way signs in.
    func beginLogout() -> Logout {
        state.withLock { state in
            let isSignInUnderWay = state.logoutsBeforeSignIn == state.logouts && state.isSignInUnderWay
            let signsOutUser = state.capturingUser != nil
            state.logouts += 1
            return Logout(
                number: state.logouts, user: state.user, signIn: state.signingIn, call: state.calls,
                isSignInUnderWay: isSignInUnderWay, dropsAllWaitingEvents: isSignInUnderWay || signsOutUser
            )
        }
    }

    /// Whom `logout` signs out: the user signed in as it began, or by a sign-in already
    /// under way then, if still signed in.
    func leavingUser(in logout: Logout) -> SignedInUser? {
        user.flatMap { $0.logoutsBefore < logout.number ? $0 : nil }
    }

    /// Signs in with `token`, or one from `fetchUserToken`, then runs `onSignedIn`; first
    /// waits for `earlier`, if any. The call takes its place in the order before this
    /// returns. Does nothing if a later signIn() or end() has decided who's signed in
    /// meanwhile.
    func startSignIn(
        token: String?, after earlier: Task<Void, Never>? = nil,
        onSignedIn: @escaping @Sendable () async throws -> Void
    ) -> Task<Void, Error> {
        // Counted and recorded together, so `signingIn` is always the latest call's.
        state.withLock { state -> Task<Void, Error> in
            // The last call's user would only be replaced; one a logout is to sign out still
            // signs in, to send and detach as them.
            if state.logoutsBeforeSignIn == state.logouts {
                state.abandoned.insert(state.calls)
                state.isSigningInReplaced?.withLock { $0 = true }
            }
            let isReplaced = Locked(false)
            state.isSigningInReplaced = isReplaced
            state.calls += 1
            let call = state.calls, logoutsBefore = state.logouts
            state.logoutsBeforeSignIn = logoutsBefore
            state.signingInSubject = token.flatMap(subjectOf)
            let arriving = Gate()
            state.arriving = arriving
            let arrival = Locked<SignedInUser?>(nil)
            state.arrival = arrival
            let task = Task {
                defer { arriving.open() }
                await earlier?.value
                let userToken: String
                if let token {
                    userToken = token
                } else {
                    do {
                        userToken = try await self.fetchToken()
                    } catch {
                        // A later call decides who's signed in: this one just ends.
                        if isReplaced.current { return }
                        throw error
                    }
                }
                let user = self.state.withLock { state -> SignedInUser? in
                    guard call > state.decidedBy, !state.abandoned.contains(call) else { return nil }
                    state.decidedBy = call
                    state.abandoned = state.abandoned.filter { $0 > call }
                    let user = SignedInUser(token: userToken, now: self.now(), arriving: arriving, logoutsBefore: logoutsBefore)
                    state.user = user
                    state.pendingRefresh = nil
                    return state.user
                }
                guard let user else { return }
                arrival.withLock { $0 = user }
                self.scheduleRefresh(for: user, atOnceIfDue: true)
                try await onSignedIn()
            }
            state.signingIn = task
            return task
        }
    }

    /// Signs `user` out, if they're still the one signed in. True if they were.
    @discardableResult
    func signOut(_ user: SignedInUser) -> Bool {
        state.withLock { state in
            guard state.user === user else { return false }
            state.clearUser()
            return true
        }
    }

    /// Signs out whoever is signed in, abandoning any sign-in still waiting for its token.
    func end() {
        state.withLock { state in
            state.calls += 1
            state.decidedBy = state.calls
            state.clearUser()
        }
    }

    /// Abandons the sign-in from `call`, keeping whoever is signed in now: its token, when it
    /// comes, signs no one in. Work it began once signed in carries on.
    func abandonSignIn(_ call: Int) {
        state.withLock { _ = $0.abandoned.insert(call) }
    }

    /// Waits, for `seconds` at most, until the latest sign-in has signed its user in, or ended
    /// without: not for the push registration that follows.
    func arrived(within seconds: Double) async -> Bool {
        guard let arriving = state.withLock({ $0.arriving }) else { return true }
        await arriving.wait(upTo: seconds)
        return arriving.isOpen
    }

    /// Waits for the latest sign-in. Its own caller handles its errors.
    func settled() async {
        let task = state.withLock { $0.signingIn }
        _ = try? await task?.value
    }

    /// A replacement for `user`'s refused token, or nil if they're no longer signed in,
    /// there's no `fetchUserToken`, or it returned a token for someone else: one whose `sub`
    /// differs, or that has none, as it can't be told from another user's. Reuses a token
    /// another call already refreshed. With no `fetchUserToken`, nothing can replace it:
    /// `user` is marked refused, and nothing is sent as them again.
    func refresh(_ user: SignedInUser, refusedToken: String) async throws -> String? {
        // Marked even once signed out, as on web: a detachment retried as them sends nothing.
        guard fetchUserToken != nil else {
            user.refuseToken()
            return nil
        }
        guard self.user === user else { return nil }
        if user.token != refusedToken { return user.token }
        let refresh = state.withLock { state -> Task<String, Error> in
            if let pending = state.pendingRefresh { return pending }
            let task = Task { try await self.fetchToken() }
            state.pendingRefresh = task
            return task
        }
        defer {
            state.withLock { state in
                if state.pendingRefresh == refresh { state.pendingRefresh = nil }
            }
        }
        let token = try await refresh.value
        guard self.user === user, let subject = subjectOf(token), subject == user.tokenSubject else { return nil }
        if user.token != token {
            user.replaceToken(token, now: now())
            scheduleRefresh(for: user, atOnceIfDue: false)
        }
        return token
    }

    /// The app came back to the foreground: a token that expired meanwhile is refreshed now,
    /// and the timer set again, as it may not have run while the app was suspended.
    func appCameToForeground() {
        guard let user else { return }
        scheduleRefresh(for: user, atOnceIfDue: true)
    }

    /// Fetches `user` a fresh token 60 seconds before theirs expires, as every Kirora SDK
    /// does, so a request is rarely refused for an expired one. With no `fetchUserToken`, or
    /// a token without `exp`, it waits for a refusal instead. `atOnceIfDue`: a token already
    /// that close is refreshed at once; otherwise (one just fetched) it isn't, so a server
    /// that hands out tokens shorter-lived than that isn't asked again and again.
    private func scheduleRefresh(for user: SignedInUser, atOnceIfDue: Bool) {
        let (token, expiry) = user.tokenAndExpiry
        guard fetchUserToken != nil, let expiry else { return }
        let delay = expiry.timeIntervalSince(now()) - tokenRefreshLead
        if delay <= 0, !atOnceIfDue { return }
        // Detached: the timer belongs to no caller, so a method's ``callerHearsFailures``
        // (it may be set when a refresh inside it sets this) never silences its failure.
        let timer = Task.detached { [weak self, weak user] in
            await sleep(seconds: delay)
            guard !Task.isCancelled, let self, let user else { return }
            do {
                _ = try await self.refresh(user, refusedToken: token)
            } catch is UserTokenError where self.now() >= expiry && !Task.isCancelled {
                // Expired, and no fresh one: no request may follow to report it.
                self.reportFailure(.fetchFailed, as: user)
            } catch {
                // Not yet expired: the next refusal asks again, and reports a failure then.
            }
        }
        let current = state.withLock { state -> Bool in
            guard state.user === user else { return false }
            state.refreshTimer?.cancel()
            state.refreshTimer = timer
            return true
        }
        if !current { timer.cancel() }
    }

    private func fetchToken() async throws -> String {
        guard let fetchUserToken else {
            throw KiroraError("pass identify() a user token, or set fetchUserToken")
        }
        let token: String?
        do {
            token = try await withTimeout(seconds: tokenTimeout, fetchUserToken)
        } catch {
            throw UserTokenError(error)
        }
        // No token is a failed fetch, never an empty token sent to Kirora.
        guard let token, !token.isEmpty else { throw UserTokenError(message: "fetchUserToken returned no token") }
        return token
    }
}

/// Starts the subject of a token without `sub`. Prefixed so it can't match a real one.
private let unnamedSubjectPrefix = "kirora:unnamed:"

/// True for the subject of an earlier sign-in with a token naming no one. Nobody can sign
/// in as it again, so whatever it owns can never be sent.
func isUnnamedSubject(_ subject: String) -> Bool {
    subject.hasPrefix(unnamedSubjectPrefix)
}

/// A token is refreshed this long before its `exp`.
let tokenRefreshLead: Double = 60

/// The JWT's `sub`, unverified, or nil.
func subjectOf(_ token: String) -> String? { claimsOf(token).subject }

/// When a token arriving at `now` stops working: its `exp`, by the device's clock.
///
/// One already past it as it arrives, or whose `iat` is more than ``tokenRefreshLead``
/// ahead of `now`, meets a device clock that's off (likelier than a stale token), so its
/// lifetime (`exp` less `iat`) is counted from now instead: otherwise it would never be
/// refreshed ahead, or only late, and requests be refused first. Kirora's 401 still catches
/// one that really has expired. Nil, so it waits for a refusal, if that can't be told.
func expiryOf(_ claims: TokenClaims, now: Date) -> Date? {
    guard let expiry = claims.expiry else { return nil }
    let expiredOnArrival = expiry <= now
    let issuedAhead = claims.issued.map { $0 > now.addingTimeInterval(tokenRefreshLead) } ?? false
    guard expiredOnArrival || issuedAhead else { return expiry }
    guard let issued = claims.issued else { return nil }
    return now.addingTimeInterval(expiry.timeIntervalSince(issued))
}

/// A JWT's claims, unverified (Kirora checks the signature).
struct TokenClaims {
    var subject: String?
    var expiry: Date?
    var issued: Date?
}

/// The JWT's `sub`, `exp` and `iat`, unverified, from one decoding.
func claimsOf(_ token: String) -> TokenClaims {
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count >= 2 else { return TokenClaims() }
    var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
    guard let data = Data(base64Encoded: base64),
          let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return TokenClaims() }
    func time(_ name: String) -> Date? {
        (claims[name] as? NSNumber).map(\.doubleValue).flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil }
    }
    return TokenClaims(
        subject: (claims["sub"] as? String).flatMap { $0.isEmpty ? nil : $0 },
        expiry: time("exp"), issued: time("iat")
    )
}
