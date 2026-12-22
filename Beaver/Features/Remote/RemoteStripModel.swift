//
//  RemoteStripModel.swift
//  Beaver
//
//  D101: what the Log feed's TV remote strip does. Showing it touches no
//  network: its first state comes from the key store. The TV is reached
//  only when the person clicks something, one thing at a time; a click
//  while something is on its way is dropped (D99's rule), and so is one
//  while an agent's sequence holds the TV. Nothing here is journaled or
//  logged: the journal is agents' calls, and typed text is often a password
//  (and a pairing code is a one-time secret). D104: the TV's kind of remote
//  (`RemoteDriver`) decides how it pairs and what the strip offers.
//

import AppKit
import Observation

@MainActor @Observable
final class RemoteStripModel {
    /// An error's line offers Retry, or Pair… when only pairing again gets past it (`RemoteStrip.errorAction`).
    /// `codeEntry`: the TV shows a code for the person to type (a `.code` driver).
    enum State: Equatable { case unpaired, pairing, codeEntry, ready, error(String, RemoteStrip.ErrorAction) }

    /// Nil until the key store has been read.
    private(set) var state: State?
    /// "Screenshot copied", for 2 s.
    private(set) var note: String?
    /// `.pairing` is checking a code the person typed, not waiting on the TV.
    private(set) var checkingCode = false
    let host: String
    let driver: RemoteDriver

    @ObservationIgnored private let remotes: TVRemotes
    /// The click or pairing on its way; nil when idle.
    private var work: Task<Void, Never>?
    @ObservationIgnored private var noteClear: Task<Void, Never>?

    /// Like `remote_pair`'s longest wait: the person walks to the TV.
    static let pairTimeout: Duration = .seconds(50)

    init(remotes: TVRemotes, host: String, driver: RemoteDriver) {
        self.remotes = remotes
        self.host = host
        self.driver = driver
    }

    var sending: Bool { work != nil }

    /// From the key store alone; also the error line's Retry.
    func refresh() async {
        state = await remotes.isPaired(host, driver: driver.id) ? .ready : .unpaired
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

    /// The only path that lets the TV prompt or show a code; the person clicked Pair….
    func pair() {
        guard work == nil else { return }
        pairing(code: nil)
    }

    /// The code the TV shows, typed by the person: it finishes the pairing `pair()` started.
    func pair(code: String) {
        guard work == nil, state == .codeEntry, !code.isEmpty else { return }
        pairing(code: code)
    }

    /// Cancelling the pairing's task takes the TV's call back; a code on the TV is taken off it.
    func cancelPairing() {
        if state == .pairing {
            work?.cancel()
        } else if state == .codeEntry, work == nil {
            work = Task {
                defer { work = nil }
                await remotes.cancelPairing(host)
                await refresh()
            }
        }
    }

    private func pairing(code: String?) {
        state = .pairing
        checkingCode = code != nil
        work = Task {
            defer { work = nil }
            do {
                let outcome = try await remotes.pair(host, driver: driver.id, code: code, timeout: Self.pairTimeout)
                if Task.isCancelled {
                    // Cancelled as the TV answered: a code it shows now finishes nothing.
                    if case .codeNeeded = outcome { await remotes.cancelPairing(host) }
                    await refresh()
                } else if case .codeNeeded = outcome { state = .codeEntry } else { state = .ready }
            } catch {
                if Task.isCancelled { await refresh() } else { state = Self.failed(error) }
            }
        }
    }

    /// The strip went away or shows another TV: nothing it started keeps running.
    func stop() {
        work?.cancel()
        noteClear?.cancel()
        if state == .codeEntry { Task { [remotes, host] in await remotes.cancelPairing(host) } }
    }

    private func perform<T: Sendable>(_ body: @escaping @Sendable (any TVRemote) async throws -> T,
                                      then done: @escaping @MainActor (T) -> Void = { _ in }) {
        guard work == nil, state == .ready else { return }
        work = Task {
            defer { work = nil }
            do {
                let value = try await remotes.withRemote(host, driver: driver.id, wait: false, body)
                // Stopped meanwhile: the strip is gone or shows another TV.
                if !Task.isCancelled { done(value) }
            } catch TVRemoteError.busy {
                // An agent's sequence holds the TV: the click is dropped.
            } catch TVRemoteError.notPaired {
                // The TV no longer knows the key: pairing again gets past it.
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
