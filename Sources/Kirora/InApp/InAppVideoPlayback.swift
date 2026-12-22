import Foundation

/// When a file video plays, pauses and reports (format 6.11), apart from the player itself.
struct VideoPlayback {
    /// What the player should do now.
    enum Step: Equatable { case play, pause }

    let autoplay: Bool
    private(set) var playing = false
    /// The contact paused it, or it reached its end: it doesn't start again by itself.
    private var waitsForContact = false

    init(autoplay: Bool) {
        self.autoplay = autoplay
    }

    /// The contact started it.
    mutating func played() {
        waitsForContact = false
        playing = true
    }

    /// The contact paused it, or a player that isn't looping reached the end.
    mutating func stopped() {
        waitsForContact = true
        playing = false
    }

    /// The step changed, the message closed or the app went to the background.
    mutating func interrupted() {
        playing = false
    }

    /// Checked as it moves on screen. `visible` is how much of it can be seen, 0 to 1. One
    /// that starts by itself plays only while at least half shows, and not when the contact
    /// asked for less motion or less data (`allowed`). Any other pauses once none shows.
    mutating func seen(_ visible: Double, allowed: @autoclosure () -> Bool) -> Step? {
        if playing {
            guard autoplay ? visible < 0.5 : visible <= 0 else { return nil }
            playing = false
            return .pause
        }
        guard autoplay, !waitsForContact, visible >= 0.5, allowed() else { return nil }
        playing = true
        return .play
    }
}
