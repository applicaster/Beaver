//
//  KeyHold.swift
//  Beaver
//
//  D109: a remote key held down for a time. The one place that limits the
//  time and sees to the release, for every remote that sends a key's down
//  and its up as two messages: a key left down on a TV goes on acting there.
//

import Foundation

enum KeyHold {
    struct Limits: Sendable {
        /// Android's own long press takes 400 to 500 ms: less may read as a short one.
        var shortest = Duration.milliseconds(500)
        var longest = Duration.seconds(5)
        var wait: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    }
    /// Task-local, so a test shortens it for its own calls only.
    @TaskLocal static var limits = Limits()

    static func clamped(_ time: Duration) -> Duration { min(limits.longest, max(limits.shortest, time)) }

    /// Presses, waits and lets go. The wait ends early when the caller is cancelled, or fails: either way the key goes up
    /// now. Both messages go out in tasks of their own: a cancelled send may close the connection, or not go out at all.
    /// A `down` that throws `unconfirmed` or `noAnswer` may have arrived; after any other error nothing is down.
    /// `gap`: what the TV needs between the two messages to see both.
    static func run(_ what: String, for time: Duration, gap: Duration = .zero, down: @escaping @Sendable () async throws -> Void,
                    up: @escaping @Sendable () async throws -> Void) async throws -> LongPress {
        try Task.checkCancellation()
        do {
            try await Task { try await down() }.value
        } catch let error as TVRemoteError {
            switch error {
            case .unconfirmed, .noAnswer: throw TVRemoteError.mayBeDown(what: what)
            default: throw error
            }
        }
        let pressed = ContinuousClock.now
        try? await limits.wait(clamped(time))
        let release = Task {
            try? await Task.sleep(until: pressed.advanced(by: gap), clock: .continuous)
            let held = pressed.duration(to: .now)
            try await up()
            return held
        }
        do { return .held(try await release.value) } catch { throw TVRemoteError.mayBeDown(what: what) }
    }
}
