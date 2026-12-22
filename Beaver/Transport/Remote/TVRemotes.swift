//
//  TVRemotes.swift
//  Beaver
//
//  D101: every TV Beaver drives, by address. `AppEnvironment` owns the one
//  instance the tools and the strip share. Connections are lazy: nothing
//  reaches a TV until a call needs it. D104: it picks the kind of remote
//  (`RemoteDriver`) per TV, and keeps a remote of that kind per address.
//

import Foundation

public actor TVRemotes {
    public enum PairOutcome: Sendable, Equatable {
        case alreadyPaired(RemoteInfo)
        case paired(RemoteInfo)
        /// The TV shows a code (a `.code` driver): `pair` again with it.
        case codeNeeded(RemoteInfo)
    }

    static let keptScreenshots = 20
    // ponytail: a fixed 5 minutes; a setting if testers want a TV kept connected longer.
    static let idleTimeout = Duration.seconds(300)
    /// How long a call waits for a TV another sequence holds before it is `.busy`.
    static let busyWait = Duration.seconds(5)
    /// Each kind of remote's answer to a probe (D101). The registry gives up on a probe 1 s after it.
    static let probeTimeout = Duration.seconds(3)

    /// The kinds of remote this registry drives: `RemoteDriver.all`, or a test's.
    public nonisolated let drivers: [RemoteDriver]
    private let keys: any RemoteKeyStore
    private let screenshots: URL
    private let busyWait: Duration
    private let timing: RemoteDriver.Timing
    /// One connected remote per TV, and which driver's it is.
    private var remotes: [String: (driver: String, remote: any RemoteConnection)] = [:]
    /// TVs a sequence holds, and the sequences waiting for each: resumed
    /// with true when handed the TV, false when their wait ends.
    private var busy: Set<String> = []
    private var queued: [String: [(id: Int, handOver: CheckedContinuation<Bool, Never>)]] = [:]
    private var lastWaiter = 0
    private var idleClose: [String: Task<Void, Never>] = [:]

    /// `screenshots` nil: `<caches>/<bundle id>/tv-screenshots`.
    public init(keys: any RemoteKeyStore, screenshots: URL? = nil) {
        self.init(keys: keys, screenshots: screenshots, drivers: RemoteDriver.all)
    }

    /// Tests, LG alone: `urls` maps a host to its SSAP URL candidates (a fake TV's port); `busyWait` shortens the wait
    /// for a held TV, `infoTimeout` the best-effort model and OS reads, `readyTimeout` a hold's budget for getting ready.
    init(keys: any RemoteKeyStore, screenshots: URL? = nil, urls: @escaping @Sendable (String) -> [URL],
         busyWait: Duration = TVRemotes.busyWait, infoTimeout: Duration = LGRemote.infoTimeout,
         readyTimeout: Duration = LGRemote.readyTimeout) {
        self.init(keys: keys, screenshots: screenshots, drivers: [.lg(urls: urls)], busyWait: busyWait,
                  infoTimeout: infoTimeout, readyTimeout: readyTimeout)
    }

    /// Tests: these drivers and no others. Their names and texts become what errors and labels with their ids say.
    /// `probeTimeout` shortens a probe's budget.
    init(keys: any RemoteKeyStore, screenshots: URL? = nil, drivers: [RemoteDriver],
         busyWait: Duration = TVRemotes.busyWait, infoTimeout: Duration = LGRemote.infoTimeout,
         readyTimeout: Duration = LGRemote.readyTimeout, probeTimeout: Duration = TVRemotes.probeTimeout) {
        RemoteDriver.register(drivers)
        self.drivers = drivers
        self.keys = keys
        self.busyWait = busyWait
        timing = RemoteDriver.Timing(ready: readyTimeout, info: infoTimeout, probe: probeTimeout)
        self.screenshots = screenshots ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.applicaster.LoggerNext")
            .appendingPathComponent("tv-screenshots")
    }

    public func pairedHosts() -> [String] { keys.hosts() }

    // MARK: - Which driver (design §3.2)

    /// Rules 1–3: the caller's `explicit` id, else the session's `platform`, else the stored credential's driver.
    /// Nil when none says (rule 4 is `detect`). Touches no network; an unknown `explicit` id throws, listing the ids.
    /// A simulator's UDID as `host` (D106) is the simulator driver's whatever else says, and no other driver's.
    public func driver(for host: String, platform: String?, explicit: String?) throws -> RemoteDriver? {
        if let explicit = explicit?.trimmingCharacters(in: .whitespaces).lowercased(), !explicit.isEmpty {
            return try registered(explicit, for: host)
        }
        return simulatorDriver(host) ?? RemoteDriver.forPlatform(platform, among: drivers) ?? credentialDriver(host)
    }

    /// Rule 4: the kinds of remote that answer at `host`, probed in parallel (3 s each), in `drivers`' order.
    /// A probe opens a connection and closes it: it never pairs, prompts or shows a code.
    public func detect(_ host: String) async -> [RemoteDriver] {
        guard let host = RemoteHost.normalize(host) else { return [] }
        // A UDID is no network name: a driver that drives no simulator would look it up in DNS.
        let simulator = RemoteHost.simulatorUDID(host) != nil
        let answered = await withTaskGroup(of: (Int, Bool).self) { group in
            for (i, driver) in drivers.enumerated() where !simulator || driver.drivesSimulators {
                group.addTask { (i, await self.probe(host, driver) == nil) }
            }
            var answered: Set<Int> = []
            for await (i, ok) in group where ok { answered.insert(i) }
            return answered
        }
        return drivers.indices.filter(answered.contains).map { drivers[$0] }
    }

    /// The driver `id` names; else the stored credential's, the only one registered, or the one probing finds.
    func resolve(_ host: String, _ id: String?) async throws -> RemoteDriver {
        if let id { return try registered(id, for: host) }
        if let driver = simulatorDriver(host) ?? credentialDriver(host) { return driver }
        if drivers.count == 1 { return drivers[0] }
        let found = await detect(host)
        switch found.count {
        case 1: return found[0]
        case 0: throw TVRemoteError.noneAnswers(host: host, drivers: drivers.map(\.id))
        default: throw TVRemoteError.severalAnswer(host: host, drivers: found.map(\.id))
        }
    }

    // MARK: - Pairing and holding a TV

    /// From the key store alone: touches no network. Paired means a credential of `driver` (nil: of any driver here).
    public func isPaired(_ host: String, driver: String? = nil) -> Bool {
        guard let credential = RemoteHost.normalize(host).flatMap(keys.load) else { return false }
        return driver.map { $0 == credential.driver } ?? drivers.contains { $0.id == credential.driver }
    }

    /// Nil when the TV's remote answers within 3 s; else why not ("it doesn't answer", no Local Network access,
    /// nothing speaking that kind of remote there). Never registers. `driver` nil: see `resolve`.
    public func unreachableReason(_ text: String, driver: String? = nil) async -> String? {
        guard let host = RemoteHost.normalize(text) else { return TVRemoteError.badHost(text).localizedDescription }
        guard let id = driver ?? (simulatorDriver(host) ?? credentialDriver(host))?.id
                ?? (drivers.count == 1 ? drivers[0].id : nil) else {
            // No kind of remote known for it: one that answers is reachable; which one is `resolve`'s to say.
            return await detect(host).isEmpty ? TVRemoteError.noneAnswer(drivers.map(\.id)) : nil
        }
        let picked: RemoteDriver
        do { picked = try registered(id) } catch { return error.localizedDescription }
        switch await probe(host, picked) {
        case nil: return nil
        case .unreachable(_, let reason)?: return reason
        case .noRemote(_, let driver)?: return RemoteDriver.texts(of: driver).noRemote
        case let other?: return other.localizedDescription
        }
    }

    /// The only call that lets the TV prompt or show a code. `timeout` covers the whole
    /// call, waiting for the TV and connecting included; a TV another
    /// sequence holds is `.busy` after `busyWait` (or `timeout`, if shorter).
    /// The model and OS read afterwards are best-effort (`LGRemote.infoTimeout`),
    /// so the call returns by `timeout` plus 5 s, and a stored key is never undone by them.
    /// A TV whose certificate changed is paired from scratch: its old key is
    /// dropped and never shown to the new certificate. A `.code` driver's TV shows a code: `.codeNeeded`, and the
    /// call with `code` finishes on the remote the first one left open. A code for a `.prompt` driver is refused
    /// before anything is sent.
    public func pair(_ host: String, driver: String? = nil, code: String? = nil, timeout: Duration) async throws -> PairOutcome {
        let host = try normalized(host)
        let deadline = ContinuousClock.now.advanced(by: timeout)
        // A code finishes the pairing a remote kept for this TV started: that remote's driver.
        let started = code != nil && driver == nil ? remotes[host]?.driver : nil
        let picked = try await resolve(host, driver ?? started)
        if code != nil, picked.pairing == .prompt {
            throw TVRemoteError.unsupported(what: "The \(picked.name) at \(host) pairs with a prompt on the TV, not a code",
                                            instead: "Pair it without code: \(picked.texts.pairHow)")
        }
        let bare = RemoteInfo(driver: picked.id, host: host, model: nil, osVersion: nil)
        return try await holding(host, wait: true, limit: min(busyWait, timeout)) {
            let remote = await remote(for: host, picked)
            await remote.beginHold()
            let step: PairStep
            do {
                step = try await remote.pair(code: code, until: deadline)
            } catch TVRemoteError.certificateChanged {
                DriverKeys(base: keys, driver: picked.id).remove(host)
                step = try await remote.pair(code: code, until: deadline)
            }
            guard case .paired(let alreadyPaired) = step else { return .codeNeeded(bare) }
            let info = (try? await remote.info()) ?? bare
            // A Keychain that failed to save says nothing, and a reconnect inside `info` drops a key the TV no longer
            // knows: "paired" only once the key can be read back, after both.
            guard keys.load(host)?.driver == picked.id else { throw TVRemoteError.keyNotKept(host: host) }
            return alreadyPaired ? .alreadyPaired(info) : .paired(info)
        }
    }

    /// A code pairing given up (Cancel in the strip, the strip gone): the remote kept for `host` lets go of the TV, so
    /// the TV takes its code off the screen and a code sent later finishes nothing. A TV a sequence holds is left alone.
    public func cancelPairing(_ host: String) async {
        guard let host = RemoteHost.normalize(host), !busy.contains(host),
              let kept = remotes.removeValue(forKey: host) else { return }
        idleClose.removeValue(forKey: host)?.cancel()
        await kept.remote.disconnect()
    }

    /// Holds the TV for the whole body: one sequence at a time per TV. `wait: false` throws `.busy` instead of queueing;
    /// `wait: true` queues for at most 5 s, then throws `.busy`. Getting ready in the body (connecting, any reconnect
    /// after a drop) fits one 10 s budget from when the TV is held; past it, a dropped connection fails the call.
    /// `driver` nil: the stored credential's. Without a credential of that driver it is `.notPaired`, touching no network.
    public func withRemote<T: Sendable>(_ host: String, driver: String? = nil, wait: Bool = true,
                                        _ body: @Sendable (any TVRemote) async throws -> T) async throws -> T {
        let host = try normalized(host)
        let credential = keys.load(host)
        let id = driver ?? credential?.driver ?? (drivers.count == 1 ? drivers[0].id : "")
        // Another driver's credential is never loaded into a remote: the TV at that address may be another kind now.
        guard credential?.driver == id, let picked = drivers.first(where: { $0.id == id }) else {
            throw TVRemoteError.notPaired(host: host, driver: id)
        }
        return try await holding(host, wait: wait) {
            let remote = await remote(for: host, picked)
            await remote.beginHold()
            return try await body(remote)
        }
    }

    /// Writes `<host>-<time>.jpg` into the screenshots folder and keeps the newest 20 there.
    public func saveScreenshot(_ image: RemoteImage, host: String, at date: Date) throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: screenshots, withIntermediateDirectories: true)
        let time = DateFormatter()
        time.locale = Locale(identifier: "en_US_POSIX")
        time.dateFormat = "yyyy-MM-dd-HHmmss-SSS"
        let name = (RemoteHost.normalize(host) ?? "tv").replacingOccurrences(of: ":", with: "_")
        let url = screenshots.appendingPathComponent(
            "\(name)-\(time.string(from: date)).\(image.mimeType == "image/png" ? "png" : "jpg")")
        try image.data.write(to: url, options: .atomic)
        try files.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        let saved = try files.contentsOfDirectory(at: screenshots, includingPropertiesForKeys: [.contentModificationDateKey])
        func modified(_ file: URL) -> Date {
            (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        for old in saved.sorted(by: { modified($0) > modified($1) }).dropFirst(Self.keptScreenshots) {
            try? files.removeItem(at: old)
        }
        return url
    }

    // MARK: - Private

    private func normalized(_ host: String) throws -> String {
        guard let normalized = RemoteHost.normalize(host) else { throw TVRemoteError.badHost(host) }
        return normalized
    }

    private func registered(_ id: String) throws -> RemoteDriver {
        guard let driver = drivers.first(where: { $0.id == id }) else {
            throw TVRemoteError.unknownDriver(id, known: drivers.map(\.id))
        }
        return driver
    }

    /// A driver named for a simulator's UDID must be one that drives simulators.
    private func registered(_ id: String, for host: String) throws -> RemoteDriver {
        let driver = try registered(id)
        guard driver.drivesSimulators || RemoteHost.simulatorUDID(host) == nil else {
            throw TVRemoteError.unsupported(what: "\(host) is a simulator's UDID, and a simulator has no \(driver.name) remote",
                                            instead: "Beaver drives a tvOS simulator as an Apple TV: leave driver out")
        }
        return driver
    }

    /// The driver for a simulator's UDID (D106), decided by the host alone; nil for any other host.
    private func simulatorDriver(_ host: String) -> RemoteDriver? {
        RemoteHost.simulatorUDID(host) == nil ? nil : drivers.first(where: \.drivesSimulators)
    }

    private func credentialDriver(_ host: String) -> RemoteDriver? {
        RemoteHost.normalize(host).flatMap(keys.load).flatMap { credential in drivers.first { $0.id == credential.driver } }
    }

    /// The remote kept for `host` if it is `driver`'s; a kept remote of another driver lets go of the TV first.
    private func remote(for host: String, _ driver: RemoteDriver) async -> any RemoteConnection {
        if let kept = remotes[host] {
            if kept.driver == driver.id { return kept.remote }
            remotes[host] = nil
            await kept.remote.disconnect()
        }
        let remote = driver.make(host, DriverKeys(base: keys, driver: driver.id), timing)
        remotes[host] = (driver.id, remote)
        return remote
    }

    /// A probe on a remote of its own, with the probe's budget: the kept remote's hold budget doesn't apply. The
    /// registry enforces it too (a connection left waiting, a browse that never ends): 1 s past it the TV "doesn't
    /// answer", and the remote is let go without waiting for its probe.
    private nonisolated func probe(_ host: String, _ driver: RemoteDriver) async -> TVRemoteError? {
        let remote = driver.make(host, DriverKeys(base: keys, driver: driver.id),
                                 RemoteDriver.Timing(ready: timing.probe, info: timing.info, probe: timing.probe))
        let silent = TVRemoteError.unreachable(host: host, reason: "it doesn't answer")
        let (answers, answer) = AsyncStream.makeStream(of: TVRemoteError?.self)
        let probing = Task { answer.yield(await remote.probe()) }
        let timer = Task { [budget = timing.probe + .seconds(1)] in
            try? await Task.sleep(for: budget)
            answer.yield(silent)
        }
        var first = answers.makeAsyncIterator()
        let problem = await first.next() ?? silent   // nil: this call was cancelled
        probing.cancel()
        timer.cancel()
        await remote.disconnect()
        return problem
    }

    /// Runs `body` holding the TV. A TV another sequence holds is waited for
    /// at most `limit` (`busyWait` by default), then `.busy`. A caller
    /// cancelled while it waits leaves the queue at once; one cancelled as
    /// it gets the TV passes it on. Neither runs its body.
    private func holding<T: Sendable>(_ host: String, wait: Bool, limit: Duration? = nil,
                                      _ body: () async throws -> T) async throws -> T {
        if busy.contains(host) {
            guard wait else { throw TVRemoteError.busy(host: host) }
            lastWaiter += 1
            let id = lastWaiter
            let timer = Task { [weak self, limit = limit ?? busyWait] in
                try? await Task.sleep(for: limit)
                guard !Task.isCancelled else { return }
                await self?.abandon(host, id)
            }
            defer { timer.cancel() }
            // `release` hands the TV over: it stays busy.
            let handedOver = await withTaskCancellationHandler {
                await withCheckedContinuation { queued[host, default: []].append((id, $0)) }
            } onCancel: {
                Task { await self.abandon(host, id) }
            }
            guard handedOver else {
                try Task.checkCancellation()
                throw TVRemoteError.busy(host: host)
            }
        } else {
            busy.insert(host)
        }
        defer { release(host) }
        // Before the cancellation check: `release` runs even if it throws, and replaces the timer without cancelling it.
        idleClose[host]?.cancel()
        try Task.checkCancellation()
        return try await body()
    }

    /// A waiter whose wait ended (time's up, or cancelled) leaves the queue, never to be handed the TV.
    private func abandon(_ host: String, _ id: Int) {
        guard let index = queued[host]?.firstIndex(where: { $0.id == id }),
              let waiter = queued[host]?.remove(at: index) else { return }
        waiter.handOver.resume(returning: false)
    }

    private func release(_ host: String) {
        if let next = queued[host]?.first {
            queued[host]?.removeFirst()
            next.handOver.resume(returning: true)
            return
        }
        busy.remove(host)
        queued[host] = nil
        idleClose[host] = Task { [weak self] in
            try? await Task.sleep(for: Self.idleTimeout)
            guard !Task.isCancelled else { return }
            await self?.closeIdle(host)
        }
    }

    /// An idle remote lets go of the TV; the next call connects again.
    private func closeIdle(_ host: String) async {
        guard !busy.contains(host), let kept = remotes.removeValue(forKey: host) else { return }
        idleClose[host] = nil
        await kept.remote.disconnect()
    }
}

/// A driver's view of the key store (design §3.2): only its own credential. Another driver's key for the same address
/// is never loaded into, sent by or removed by this driver's remote; saving replaces whatever was there.
private struct DriverKeys: RemoteKeyStore {
    let base: any RemoteKeyStore
    let driver: String

    func load(_ host: String) -> RemoteCredential? { base.load(host).flatMap { $0.driver == driver ? $0 : nil } }
    func save(_ credential: RemoteCredential, for host: String) { base.save(credential, for: host) }
    func remove(_ host: String) { if load(host) != nil { base.remove(host) } }
    func hosts() -> [String] { base.hosts() }
}
