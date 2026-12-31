import Foundation

/// What the client tells in-app messages, handled one after another in the order told.
final class InAppController: Sendable {
    enum Command: Sendable {
        case start(SignedInUser)
        /// The user signs out; nil when nobody was signed in to the SDK, which forgets
        /// whatever the last user left saved.
        case signOut(subject: String?)
        /// `subject` signed in as a logout under way signs them out: whoever was signed in
        /// before them goes now, and they never start.
        case leaving(subject: String)
        case foreground
        case background
        case online
        case trackingWithdrawn
        /// The screen, or the placements and elements on it, changed.
        case sceneChanged
        /// The app tracked an event, which may start a message waiting for it (format 4.5).
        case event(String, [String: JSONValue])
        case pause
        case resume
        /// The SDK's inbox opened or closed: messages wait while it's open, as they'd be
        /// drawn behind it.
        case inboxOpen(Bool)
        /// Does nothing: running it waits for the commands posted before it.
        case flush
        case destroy
    }

    let inApp: InApp
    /// The reports waiting to go, sent at once before the app is suspended.
    var reports: InAppReports { inApp.deps.reports }
    /// The held messages' file, whose writes are spaced out.
    var file: PersistentFile { inApp.deps.file }
    private let commands: AsyncStream<(Command, (@Sendable () -> Void)?)>.Continuation
    private let stopObserving: @Sendable () -> Void

    init(_ inApp: InApp) {
        self.inApp = inApp
        let (commands, continuation) = AsyncStream<(Command, (@Sendable () -> Void)?)>.makeStream(bufferingPolicy: .unbounded)
        self.commands = continuation
        stopObserving = inApp.deps.scene.observe { continuation.yield((.sceneChanged, nil)) }
        Task {
            for await (command, done) in commands {
                await inApp.handle(command)
                done?()
            }
        }
    }

    deinit {
        stopObserving()
        commands.finish()
    }

    /// Handles `command` after those told before it.
    func post(_ command: Command) {
        commands.yield((command, nil))
        if case .destroy = command {
            stopObserving()
            commands.finish()
        }
    }

    /// As ``post(_:)``, waiting for it to be handled, until `deadline` at most: posted at
    /// once all the same, so it keeps its place before what's posted after.
    func run(_ command: Command, until deadline: Date = .distantFuture) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            askWithFallback(
                timeout: max(0, deadline.timeIntervalSinceNow),
                answer: { done.resume() },
                ask: { answer in
                    if case .terminated = commands.yield((command, { answer(()) })) { answer(()) }
                },
                fallback: { answer in answer(()) }
            )
        }
    }

    /// Waits for the commands posted before, then for the held messages' file to be
    /// written: before the app is suspended.
    func writesDone() async {
        await run(.flush)
        await file.writesDone()
    }
}
