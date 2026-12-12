//
//  RemoteStripModel.swift
//  Beaver
//
//  D101: what the Log feed's TV remote strip does. Showing it touches no
//  network: its first state comes from the key store. The TV is reached
//  only when the person clicks something, one thing at a time; a click
//  while something is on its way is dropped (D99's rule), and so is one
//  while an agent's sequence holds the TV. Nothing here is journaled or
//  logged: the journal is agents' calls, and typed text is often a password.
//

import AppKit
import Observation

@MainActor @Observable
final class RemoteStripModel {
    /// An error's line offers Retry, or Pair… when only pairing again gets past it (`RemoteStrip.errorAction`).
    enum State: Equatable { case unpaired, pairing, ready, error(String, RemoteStrip.ErrorAction) }

    /// Nil until the key store has been read.
    private(set) var state: State?
    /// "Screenshot copied", for 2 s.
    private(set) var note: String?
    let host: String

    @ObservationIgnored private let remotes: TVRemotes
    /// The click or pairing on its way; nil when idle.
    private var work: Task<Void, Never>?
    @ObservationIgnored private var noteClear: Task<Void, Never>?

    /// Like `remote_pair`'s longest wait: the person walks to the TV.
    static let pairTimeout: Duration = .seconds(50)

    init(remotes: TVRemotes, host: String) {
        self.remotes = remotes
        self.host = host
    }

    var sending: Bool { work != nil }

    /// From the key store alone; also the error line's Retry.
    func refresh() async {
        state = await remotes.isPaired(host) ? .ready : .unpaired
    }

    func press(_ key: RemoteKey) { perform { try await $0.press(key) } }

    /// Into the field the TV's keyboard is open for, after what it holds.
    /// `sent` runs only once the TV took it: not when dropped, failed or stopped.
    func send(text: String, sent: @escaping @MainActor () -> Void) {
        guard !text.isEmpty else { return }
        perform({ try await $0.type(text, replace: false) }) { sent() }
    }

    func enter() { perform { try await $0.enter() } }

    func screenshot() {
        perform({ try await $0.screenshot() }) { [self] image in
            guard let picture = NSImage(data: image.data) else {
                state = .error("The TV sent a screenshot Beaver can't read. Try again.", .retry)
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([picture])
            note = "Screenshot copied"
            noteClear?.cancel()
            noteClear = Task {
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { note = nil }
            }
        }
    }

    /// The only path that lets the TV prompt; the person clicked Pair….
    func pair() {
        guard work == nil else { return }
        state = .pairing
        work = Task {
            defer { work = nil }
            do {
                _ = try await remotes.pair(host, timeout: Self.pairTimeout)
                state = .ready
            } catch {
                if Task.isCancelled { await refresh() } else { state = Self.failed(error) }
            }
        }
    }

    /// Cancelling the pairing's task takes the TV's call back.
    func cancelPairing() { if state == .pairing { work?.cancel() } }

    /// The strip went away or shows another TV: nothing it started keeps running.
    func stop() {
        work?.cancel()
        noteClear?.cancel()
    }

    private func perform<T: Sendable>(_ body: @escaping @Sendable (any TVRemote) async throws -> T,
                                      then done: @escaping @MainActor (T) -> Void = { _ in }) {
        guard work == nil, state == .ready else { return }
        work = Task {
            defer { work = nil }
            do {
                let value = try await remotes.withRemote(host, wait: false, body)
                // Stopped meanwhile: the strip is gone or shows another TV.
                if !Task.isCancelled { done(value) }
            } catch TVRemoteError.busy {
                // An agent's sequence holds the TV: the click is dropped.
            } catch TVRemoteError.notPaired {
                // The TV no longer knew the key, and it was dropped.
                state = .unpaired
            } catch {
                if !Task.isCancelled { state = Self.failed(error) }
            }
        }
    }

    private static func failed(_ error: any Error) -> State {
        .error(error.localizedDescription, RemoteStrip.errorAction(for: error))
    }
}
