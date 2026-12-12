//
//  TVRemotes.swift
//  Beaver
//
//  D101: every TV Beaver drives, by address. `AppEnvironment` owns the one
//  instance the tools and the strip share. Connections are lazy: nothing
//  reaches a TV until a call needs it.
//

import Foundation

public actor TVRemotes {
    public enum PairOutcome: Sendable, Equatable {
        case alreadyPaired(RemoteInfo)
        case paired(RemoteInfo)
    }

    static let keptScreenshots = 20
    // ponytail: a fixed 5 minutes; a setting if testers want a TV kept connected longer.
    static let idleTimeout = Duration.seconds(300)
    /// How long a call waits for a TV another sequence holds before it is `.busy`.
    static let busyWait = Duration.seconds(5)

    private let keys: any RemoteKeyStore
    private let screenshots: URL
    private let urls: @Sendable (String) -> [URL]
    private let busyWait: Duration
    private let infoTimeout: Duration
    private let readyTimeout: Duration
    private var remotes: [String: LGRemote] = [:]
    /// TVs a sequence holds, and the sequences waiting for each: resumed
    /// with true when handed the TV, false when their wait ends.
    private var busy: Set<String> = []
    private var queued: [String: [(id: Int, handOver: CheckedContinuation<Bool, Never>)]] = [:]
    private var lastWaiter = 0
    private var idleClose: [String: Task<Void, Never>] = [:]

    /// `screenshots` nil: `<caches>/<bundle id>/tv-screenshots`.
    public init(keys: any RemoteKeyStore, screenshots: URL? = nil) {
        self.init(keys: keys, screenshots: screenshots, urls: { LGRemote.ssapURLs($0) })
    }

    /// Tests: `urls` maps a host to its SSAP URL candidates (a fake TV's port); `busyWait` shortens the wait for a held TV,
    /// `infoTimeout` the best-effort model and OS reads, `readyTimeout` a hold's budget for getting ready.
    init(keys: any RemoteKeyStore, screenshots: URL? = nil, urls: @escaping @Sendable (String) -> [URL],
         busyWait: Duration = TVRemotes.busyWait, infoTimeout: Duration = LGRemote.infoTimeout,
         readyTimeout: Duration = LGRemote.readyTimeout) {
        self.keys = keys
        self.busyWait = busyWait
        self.infoTimeout = infoTimeout
        self.readyTimeout = readyTimeout
        self.screenshots = screenshots ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.applicaster.LoggerNext")
            .appendingPathComponent("tv-screenshots")
        self.urls = urls
    }

    public func pairedHosts() -> [String] { keys.hosts() }

    /// From the key store alone: touches no network.
    public func isPaired(_ host: String) -> Bool {
        RemoteHost.normalize(host).flatMap(keys.load) != nil
    }

    /// Nil when a socket to the TV's remote opens within 3 s; else why not ("it doesn't answer", no Local Network
    /// access, nothing speaking the remote there). Never registers.
    public func unreachableReason(_ text: String) async -> String? {
        guard let host = RemoteHost.normalize(text) else { return TVRemoteError.badHost(text).localizedDescription }
        switch await LGRemote(host: host, keys: keys, urls: urls, connectTimeout: .seconds(3)).probe() {
        case nil: return nil
        case .unreachable(_, let reason)?: return reason
        case .noRemote?: return "nothing answers like an LG TV's remote on ports 3001 and 3000"
        case let other?: return other.localizedDescription
        }
    }

    /// The only call that lets the TV prompt. `timeout` covers the whole
    /// call, waiting for the TV and connecting included; a TV another
    /// sequence holds is `.busy` after `busyWait` (or `timeout`, if shorter).
    /// The model and OS read afterwards are best-effort (`LGRemote.infoTimeout`),
    /// so the call returns by `timeout` plus 5 s, and a stored key is never undone by them.
    /// A TV whose certificate changed is paired from scratch: its old key is
    /// dropped and never shown to the new certificate.
    public func pair(_ host: String, timeout: Duration) async throws -> PairOutcome {
        let host = try normalized(host)
        let deadline = ContinuousClock.now.advanced(by: timeout)
        return try await holding(host, wait: true, limit: min(busyWait, timeout)) {
            let remote = remote(for: host)
            await remote.beginHold()
            let alreadyPaired: Bool
            do {
                alreadyPaired = try await remote.pair(until: deadline)
            } catch TVRemoteError.certificateChanged {
                keys.remove(host)
                alreadyPaired = try await remote.pair(until: deadline)
            }
            let info = (try? await remote.info()) ?? RemoteInfo(driver: "lg", host: host, model: nil, osVersion: nil)
            // A Keychain that failed to save says nothing, and a reconnect inside `info` drops a key the TV no longer
            // knows: "paired" only once the key can be read back, after both.
            guard keys.load(host) != nil else { throw TVRemoteError.keyNotKept(host: host) }
            return alreadyPaired ? .alreadyPaired(info) : .paired(info)
        }
    }

    /// Holds the TV for the whole body: one sequence at a time per TV. `wait: false` throws `.busy` instead of queueing;
    /// `wait: true` queues for at most 5 s, then throws `.busy`. Getting ready in the body (connecting, any reconnect
    /// after a drop) fits one 10 s budget from when the TV is held; past it, a dropped connection fails the call.
    public func withRemote<T: Sendable>(_ host: String, wait: Bool = true,
                                        _ body: @Sendable (any TVRemote) async throws -> T) async throws -> T {
        let host = try normalized(host)
        guard keys.load(host) != nil else { throw TVRemoteError.notPaired(host: host) }
        return try await holding(host, wait: wait) {
            let remote = remote(for: host)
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

    private func remote(for host: String) -> LGRemote {
        if let remote = remotes[host] { return remote }
        let remote = LGRemote(host: host, keys: keys, urls: urls, connectTimeout: readyTimeout, infoTimeout: infoTimeout)
        remotes[host] = remote
        return remote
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
        guard !busy.contains(host), let remote = remotes.removeValue(forKey: host) else { return }
        idleClose[host] = nil
        await remote.disconnect()
    }
}
