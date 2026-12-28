//
//  TVRemotes.swift
//  Beaver
//
//  D101: every TV Beaver drives, by address. `AppEnvironment` owns the one
//  instance the tools and the strip share. Connections are lazy: nothing
//  reaches a TV until a call needs it. D104: it picks the kind of remote
//  (`RemoteDriver`) per TV, and keeps a remote of that kind per address.
//  D105: it also keeps the list of TVs (`SavedTV`) the remote's window and
//  the tools show.
//

import Foundation
import Synchronization

public actor TVRemotes {
    public enum PairOutcome: Sendable, Equatable {
        case alreadyPaired(RemoteInfo)
        case paired(RemoteInfo)
        /// The TV shows a code (a `.code` driver): `pair` again with it.
        case codeNeeded(RemoteInfo)
    }

    /// What became of a power off (D108).
    public enum PowerOff: Sendable, Equatable {
        case sent
        /// The TV said it is off, so nothing was sent.
        case alreadyOff
        /// It was told this long ago, so nothing more was sent: a TV that is turning off may be turned back on by it.
        case toldJustNow(ago: Duration)
    }

    /// What became of a power on (D111), and what went out: the magic packet, the kind's own command.
    public struct PowerOn: Sendable, Equatable {
        public enum Outcome: Sendable, Equatable {
            /// The TV says it is on, so nothing was sent.
            case alreadyOn
            case on(after: Duration)
            /// It went out, and this TV can't be asked whether it is on.
            case sent
            /// Not on by the end of the wait.
            case noAnswerYet(waited: Duration)
        }
        public var outcome = Outcome.sent
        public var packets = false, command = false
    }

    /// What the window's list says of a TV that nobody chose (D113).
    public enum TVListed: Sendable, Equatable {
        case notPaired, otherNetwork
        /// Nil: another call holds the TV, so it was skipped this time.
        case asked(TVPower?)
    }

    /// How a power on waits: tests shorten it.
    struct PowerOnTiming: Sendable {
        // ponytail: a guess; a TV that still says it is on this long after it was told to turn off reads as on.
        /// How long a TV told to turn off a moment ago, and still on, gets before it is asked again.
        var settle = Duration.seconds(3)
        /// How long the TV gets to come on, and how often it is asked meanwhile.
        var wait = Duration.seconds(30), every = Duration.seconds(2)
        /// Before how many of those questions the magic packet goes out once more: an LG on Wi-Fi came on only with packets
        /// that went on for a few seconds.
        var repeats = 2
        // ponytail: a guess from one box; more if a TV needs longer than this many questions to finish going to sleep.
        /// After how many of the answers "off" the TV's own wake goes out once more: an Apple TV HD still going to sleep
        /// dropped the first one (2026-12-28).
        var wakes = 4
    }

    static let keptScreenshots = 20
    // ponytail: a fixed 5 minutes; a setting if testers want a TV kept connected longer.
    static let idleTimeout = Duration.seconds(300)
    /// How long a call waits for a TV another sequence holds before it is `.busy`.
    static let busyWait = Duration.seconds(5)
    /// Each kind of remote's answer to a probe (D101). The registry gives up on a probe 1 s after it.
    static let probeTimeout = Duration.seconds(3)
    // ponytail: a TV whose debugging was just turned on reads as the other kind for up to 30 s; `driver:` names it at once.
    /// How long `driver(forSession:at:)` remembers which kind answered at an address.
    static let answerMemory = Duration.seconds(30)
    // ponytail: a guess at how long a TV takes to turn off and say so. One turned on again within it can't be
    // turned off from here until it has passed.
    /// How long after a power off another one isn't sent.
    static let powerOffMemory = Duration.seconds(20)
    // ponytail: a TV that got another network card or address meanwhile is learned up to a minute late.
    /// How often a TV's MAC address is read again, and not on every key press.
    static let macMemory = Duration.seconds(60)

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
    /// Of these, the ones a quiet check holds (`power(of:)`): a click waits for it, and isn't dropped.
    private var checking: Set<String> = []
    private var queued: [String: [(id: Int, handOver: CheckedContinuation<Bool, Never>)]] = [:]
    private var lastWaiter = 0
    private var idleClose: [String: Task<Void, Never>] = [:]
    /// By host, when `idleClose` is due: a question that is no use of the TV leaves it as it was (D113).
    private(set) var idleAt: [String: ContinuousClock.Instant] = [:]
    /// The TVs a person or an agent saved (D105). `tvs()` adds the paired ones without a record.
    private var saved: [SavedTV]
    private let storage: SavedTV.Storage
    /// By host, the kind that answered there (nil: none did) or the probe still finding out: the strip, the window and an
    /// agent ask at the same moment, when an app connects.
    private nonisolated let answers = Mutex<[String: (kind: Task<RemoteDriver?, Never>, until: ContinuousClock.Instant)]>([:])
    private let answerMemory: Duration
    /// By host, when a power off went out last.
    private var toldOff: [String: ContinuousClock.Instant] = [:]
    private let powerOffMemory: Duration
    private let powerOnTiming: PowerOnTiming
    private let network: LocalNetwork
    /// By host, when its MAC address was read last.
    private var macRead: [String: ContinuousClock.Instant] = [:]
    private nonisolated let observers = Mutex<[UUID: AsyncStream<Void>.Continuation]>([:])

    /// `screenshots` nil: `<caches>/<bundle id>/tv-screenshots`. `network` is what turning a TV on needs: `.live` in the app.
    public init(keys: any RemoteKeyStore, screenshots: URL? = nil, network: LocalNetwork = .none, storage: SavedTV.Storage = .memory) {
        self.init(keys: keys, screenshots: screenshots, drivers: RemoteDriver.all, network: network, storage: storage)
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
    /// `probeTimeout` shortens a probe's budget, `answerMemory` how long what it found is remembered, `powerOffMemory` how
    /// long a power off is, `powerOnTiming` the wait for a TV to come on. `network` says a TV's MAC address and where its
    /// magic packets go.
    init(keys: any RemoteKeyStore, screenshots: URL? = nil, drivers: [RemoteDriver],
         busyWait: Duration = TVRemotes.busyWait, infoTimeout: Duration = LGRemote.infoTimeout,
         readyTimeout: Duration = LGRemote.readyTimeout, probeTimeout: Duration = TVRemotes.probeTimeout,
         answerMemory: Duration = TVRemotes.answerMemory, powerOffMemory: Duration = TVRemotes.powerOffMemory,
         powerOnTiming: PowerOnTiming = PowerOnTiming(), network: LocalNetwork = .none,
         storage: SavedTV.Storage = .memory) {
        RemoteDriver.register(drivers)
        self.answerMemory = answerMemory
        self.powerOffMemory = powerOffMemory
        self.powerOnTiming = powerOnTiming
        self.network = network
        self.storage = storage
        saved = storage.load().flatMap { try? JSONDecoder().decode([SavedTV].self, from: $0) } ?? []
        self.drivers = drivers
        self.keys = keys
        self.busyWait = busyWait
        timing = RemoteDriver.Timing(ready: readyTimeout, info: infoTimeout, probe: probeTimeout)
        self.screenshots = screenshots ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.applicaster.LoggerNext")
            .appendingPathComponent("tv-screenshots")
    }

    public func pairedHosts() -> [String] { keys.hosts() }

    // MARK: - The list of TVs (D105)

    /// The saved TVs and every paired one without a record, by title.
    public func tvs() -> [SavedTV] {
        let known = Set(saved.map(\.host))
        let paired = keys.hosts().filter { !known.contains($0) }
            .compactMap { host in credentialDriver(host).map { SavedTV(host: host, driver: $0.id) } }
        return (saved + paired).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// The address of the TV with that name, whatever its case; nil when none has it.
    public func address(ofTV name: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return saved.first { $0.name?.caseInsensitiveCompare(name) == .orderedSame }?.host
    }

    public func name(of host: String) -> String? { tv(at: host)?.name }

    /// The TV's record on the list; nil for one that is only paired.
    public func tv(at host: String) -> SavedTV? { record(RemoteHost.normalize(host) ?? "") }

    /// Keeps the model the TV gave, for the list to say which TV it is. A TV off the list stays off.
    public func keepModel(_ info: RemoteInfo) {
        let model = info.model?.trimmingCharacters(in: .whitespaces)
        guard let model, !model.isEmpty, var tv = record(info.host), tv.driver == info.driver, tv.model != model else { return }
        tv.model = model
        put(tv)
    }

    /// Keeps the MAC address of a TV that was just reached, while this Mac's ARP table has it: what turns the TV on when it
    /// answers nothing (D111). A TV off the list stays off.
    private func learnMAC(_ host: String, now: Bool = false) {
        guard var tv = record(host), now || macRead[host].map({ $0.duration(to: .now) >= Self.macMemory }) ?? true else { return }
        macRead[host] = .now
        guard let mac = network.mac(host), mac != tv.mac else { return }
        tv.mac = mac
        put(tv)
    }

    /// The name as the list keeps it (nil: none). Throws when it can't be the name of the TV at `host`: a name means one
    /// TV, and no address.
    @discardableResult
    public func checkName(_ name: String, for host: String) throws -> String? {
        guard let name = try SavedTV.cleaned(name) else { return nil }
        let host = try normalized(host)
        if let other = address(ofTV: name), other != host { throw TVRemoteError.nameTaken(name, host: other) }
        if let other = RemoteHost.normalize(name), other != host, tvs().contains(where: { $0.host == other }) {
            throw TVRemoteError.nameTaken(name, host: other)
        }
        return name
    }

    /// Another TV whose name reads as the address `host`.
    private func named(like host: String) -> SavedTV? {
        saved.first { $0.host != host && $0.name.flatMap(RemoteHost.normalize) == host }
    }

    /// Adds the TV, or changes what is given of the one at `host`. `name` nil keeps the name, "" removes it. `driver` nil:
    /// the kind it has, else the one that answers there (`resolve`: a probe, never a prompt).
    @discardableResult
    public func save(_ host: String, name: String? = nil, driver: String? = nil) async throws -> SavedTV {
        let host = try normalized(host)
        if let other = named(like: host) { throw TVRemoteError.nameTaken(host, host: other.host) }
        if let name { try checkName(name, for: host) }
        let picked = try await resolve(host, driver)
        // Again: the probe took a while, and another TV may have got the name meanwhile.
        let cleaned = try name.flatMap { try checkName($0, for: host) }
        var tv = record(host) ?? SavedTV(host: host, driver: picked.id)
        if tv.driver != picked.id { (tv.driver, tv.model) = (picked.id, nil) }
        if name != nil { tv.name = cleaned }
        put(tv)
        return tv
    }

    /// The TV has another address now: its record and its key go there, so it isn't paired again. A key never leaves the
    /// local network: an LG TV's goes to whatever answers at its address.
    @discardableResult
    public func move(_ host: String, to newHost: String) async throws -> SavedTV {
        let host = try normalized(host), new = try normalized(newHost)
        guard let tv = tvs().first(where: { $0.host == host }) else { throw TVRemoteError.notOnList(host: host) }
        guard new != host else { return tv }
        // D106: a simulator's key is for that simulator, and a TV's record under a UDID would be driven as an Apple TV.
        guard RemoteHost.simulatorUDID(host) == nil, RemoteHost.simulatorUDID(new) == nil else {
            throw TVRemoteError.unsupported(what: "A tvOS simulator goes by its UDID, which never changes: no address moves to or from one",
                                            instead: "Pair the simulator by its own UDID")
        }
        return try await holding(host, wait: true) {
            // Checked while the TV is held: nothing below waits until all of it is done.
            guard !tvs().contains(where: { $0.host == new }) else { throw TVRemoteError.addressTaken(host: new) }
            if let other = named(like: new), other.host != host { throw TVRemoteError.nameTaken(new, host: other.host) }
            var moved = record(host) ?? tv
            moved.host = new
            if let credential = keys.load(host) {
                guard RemoteHost.isLocal(new) else { throw TVRemoteError.notLocal(host: new) }
                keys.save(credential, for: new)
                guard keys.load(new) == credential else { throw TVRemoteError.keyNotKept(host: new) }
                keys.remove(host)
            }
            saved.removeAll { $0.host == host }
            changed(host)
            put(moved)
            await remotes.removeValue(forKey: host)?.remote.disconnect()
            return moved
        }
    }

    /// Off the list, its key deleted. The TV itself may keep Beaver on its own list of devices.
    public func forget(_ host: String) async throws {
        let host = try normalized(host)
        guard tvs().contains(where: { $0.host == host }) else { throw TVRemoteError.notOnList(host: host) }
        try await holding(host, wait: true) {
            saved.removeAll { $0.host == host }
            keys.remove(host)
            persist(host)
            await remotes.removeValue(forKey: host)?.remote.disconnect()
        }
    }

    /// Yields when the list or a pairing changed, whoever did it: read `tvs()` and `isPaired` again.
    public nonisolated func changes() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            observers.withLock { $0[id] = continuation }
            continuation.onTermination = { [weak self] _ in _ = self?.observers.withLock { $0.removeValue(forKey: id) } }
        }
    }

    /// The credential or the record of the TV at `host` changed: what a probe found there may no longer hold.
    private nonisolated func changed(_ host: String) {
        answers.withLock { $0[host] = nil }
        for observer in observers.withLock({ Array($0.values) }) { observer.yield() }
    }

    private func record(_ host: String) -> SavedTV? { saved.first { $0.host == host } }

    private func put(_ tv: SavedTV) {
        saved.removeAll { $0.host == tv.host }
        saved.append(tv)
        persist(tv.host)
    }

    private func persist(_ host: String) {
        if let data = try? JSONEncoder().encode(saved) { storage.save(data) }
        changed(host)
    }

    /// What a driver's remote sees of the key store.
    private nonisolated func view(of driver: RemoteDriver) -> DriverKeys {
        DriverKeys(base: keys, driver: driver.id) { [weak self] in self?.changed($0) }
    }

    // MARK: - Which driver (design §3.2)

    /// Rules 1–3: the caller's `explicit` id, else the session's `platform`, else the stored credential's driver, else
    /// the kind it was saved as (D105).
    /// A platform with several kinds of remote (Android TV, D107) names none by itself: the credential's or the saved one
    /// does, if it is one of them.
    /// Nil when none says (rule 4 is `detect`). Touches no network; an unknown `explicit` id throws, listing the ids.
    /// A simulator's UDID as `host` (D106) is the simulator driver's whatever else says, and no other driver's.
    public func driver(for host: String, platform: String?, explicit: String?) throws -> RemoteDriver? {
        if let explicit = explicit?.trimmingCharacters(in: .whitespaces).lowercased(), !explicit.isEmpty {
            return try registered(explicit, for: host)
        }
        if let simulator = simulatorDriver(host) { return simulator }
        let kept = [credentialDriver(host), savedDriver(host)].compactMap(\.self)
        let fitting = RemoteDriver.all(for: platform, among: drivers)
        switch fitting.count {
        case 0: return kept.first
        case 1: return fitting[0]
        default: return kept.first { kind in fitting.contains { $0.id == kind.id } }
        }
    }

    /// The kind of remote for the TV a live app's session comes from: `driver(for:platform:explicit:)`, and where that
    /// leaves several, the first of them that answers there (a probe of these alone, never a prompt; remembered for
    /// `answerMemory`). When none does, the platform's first: its errors say what to turn on.
    public func driver(forSession platform: String?, at host: String) async -> RemoteDriver? {
        if let known = try? driver(for: host, platform: platform, explicit: nil) { return known }
        let fitting = RemoteDriver.all(for: platform, among: drivers)
        guard fitting.count > 1, let host = RemoteHost.normalize(host) else { return fitting.first }
        let asked = answers.withLock { answers in
            if let kept = answers[host], kept.until > .now { return kept.kind }
            let kind = Task { await probeAll(host, among: fitting).found.first }
            answers[host] = (kind, .now.advanced(by: answerMemory))
            return kind
        }
        let answered = await asked.value
        // Again: the probe took a while, and the TV may have been paired meanwhile.
        if let known = try? driver(for: host, platform: platform, explicit: nil) { return known }
        return fitting.first { $0.id == answered?.id } ?? fitting[0]
    }

    /// Rule 4: the kinds of remote that answer at `host`, probed in parallel (3 s each), in `drivers`' order, without
    /// one that yields to another found there (`RemoteDriver.yieldsTo`).
    /// A probe never pairs, prompts or shows a code.
    public func detect(_ host: String) async -> [RemoteDriver] { await probeAll(host).found }

    /// `detect`, and what a TV that took a probe's connection and closed it says: when no kind answers, that is why. Only a
    /// refused connection counts: another refusal (Samsung's, of a page too long) may come from something that is no TV.
    /// `kinds` nil: all of them.
    private func probeAll(_ host: String, among kinds: [RemoteDriver]? = nil) async -> (found: [RemoteDriver], refusal: TVRemoteError?) {
        let drivers = kinds ?? drivers
        guard let host = RemoteHost.normalize(host) else { return ([], nil) }
        // A UDID is no network name: a driver that drives no simulator would look it up in DNS.
        let simulator = RemoteHost.simulatorUDID(host) != nil
        return await withTaskGroup(of: (Int, TVRemoteError?).self) { group in
            for (i, driver) in drivers.enumerated() where !simulator || driver.drivesSimulators {
                group.addTask { (i, await self.probe(host, driver)) }
            }
            var answered: Set<Int> = [], refusal: TVRemoteError?
            for await (i, problem) in group {
                if problem == nil { answered.insert(i) }
                if case .refused(what: "the connection", _)? = problem { refusal = problem }
            }
            let found = drivers.indices.filter(answered.contains).map { drivers[$0] }, ids = Set(found.map(\.id))
            return (found.filter { $0.yieldsTo.isDisjoint(with: ids) }, refusal)
        }
    }

    /// The driver `id` names; else the stored credential's, the only one registered, or the one probing finds.
    func resolve(_ host: String, _ id: String?) async throws -> RemoteDriver {
        if let id { return try registered(id, for: host) }
        if let driver = simulatorDriver(host) ?? credentialDriver(host) ?? savedDriver(host) { return driver }
        if drivers.count == 1 { return drivers[0] }
        let (found, refusal) = await probeAll(host)
        switch found.count {
        case 1: return found[0]
        case 0: throw refusal ?? TVRemoteError.noneAnswers(host: host, drivers: drivers.map(\.id))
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
            let (found, refusal) = await probeAll(host)
            guard !found.isEmpty else { return refusal?.localizedDescription ?? TVRemoteError.noneAnswer(drivers.map(\.id)) }
            learnMAC(host)
            return nil
        }
        let picked: RemoteDriver
        do { picked = try registered(id) } catch { return error.localizedDescription }
        switch await probe(host, picked) {
        case nil:
            learnMAC(host)
            return nil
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
                view(of: picked).remove(host)
                step = try await remote.pair(code: code, until: deadline)
            }
            guard case .paired(let alreadyPaired) = step else { return .codeNeeded(bare) }
            let info = (try? await remote.info()) ?? bare
            // A Keychain that failed to save says nothing, and a reconnect inside `info` drops a key the TV no longer
            // knows: "paired" only once the key can be read back, after both.
            guard keys.load(host)?.driver == picked.id else { throw TVRemoteError.keyNotKept(host: host) }
            var tv = record(host) ?? SavedTV(host: host, driver: picked.id)
            // Paired anew, it may be another TV than the one that was at this address.
            if !alreadyPaired || tv.driver != picked.id { (tv.driver, tv.model) = (picked.id, nil) }
            if record(host) != tv { put(tv) }
            keepModel(info)
            learnMAC(host, now: true)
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
        // A TV in use is on the list by its record: should it reject its key, it stays there to be paired again.
        if record(host) == nil { put(SavedTV(host: host, driver: id)) }
        return try await holding(host, wait: wait) {
            let remote = await remote(for: host, picked)
            await remote.beginHold()
            let result = try await body(remote)
            learnMAC(host)
            return result
        }
    }

    /// Holds a key down (D109), and the TV with it: another call waits until the key is up. Cancelling lets go of the key.
    public func longPress(_ key: RemoteKey, on host: String, driver: String? = nil, for time: Duration,
                          wait: Bool = true) async throws -> LongPress {
        try await withRemote(host, driver: driver, wait: wait) { try await $0.longPress(key, for: time) }
    }

    /// Turns the TV off (D108) and lets go of it at once: a kept connection would be the first thing to fail. A TV that
    /// hangs up or falls silent once it was told is told all the same: that is what turning off looks like.
    public func powerOff(_ host: String, driver: String? = nil) async throws -> PowerOff {
        let host = try normalized(host)
        return try await withRemote(host, driver: driver) { remote in
            if let ago = await self.sinceToldOff(host) { return .toldJustNow(ago: ago) }
            var told = true
            do { told = try await remote.powerOff() } catch TVRemoteError.unconfirmed {}
            if told { await self.rememberToldOff(host) }
            await remote.disconnect()
            return told ? .sent : .alreadyOff
        }
    }

    /// Turns the TV on (D111): the kind's own command to one that answers and isn't on, magic packets to one whose MAC
    /// address is known, then a wait for the TV to say it is on. Never a key that toggles the power. Throws when there was
    /// nothing to send. A kind that says without a pairing whether it is on
    /// needs none.
    public func powerOn(_ host: String, driver: String? = nil) async throws -> PowerOn {
        let host = try normalized(host)
        let picked = try await resolve(host, driver)
        return try await holding(host, wait: true) {
            if record(host) == nil, isPaired(host, driver: picked.id) { put(SavedTV(host: host, driver: picked.id)) }
            // Read before the TV is asked: a connection to an address that answers no more can cost the Mac's table its entry.
            let known = wakeMAC(host)
            let remote = await remote(for: host, picked)
            var result = PowerOn(), problem: TVRemoteError?
            do {
                var on = try await isOn(host, remote)
                if on == true, sinceToldOff(host) != nil {
                    try await Task.sleep(for: powerOnTiming.settle)
                    on = try await isOn(host, remote)
                }
                if on == true {
                    toldOff[host] = nil   // Seen on: the next power off goes out.
                    result.outcome = .alreadyOn
                    return result
                }
                if picked.hasOwnWake { result.command = try await remote.wake() }
            } catch TVRemoteError.unconfirmed {
                result.command = true
            } catch let error as TVRemoteError {
                problem = error
            }
            let targets = network.wakeTargets(host), mac = record(host)?.mac ?? known
            if let mac, !targets.isEmpty {
                do {
                    try await LocalNetwork.wake(mac, to: targets, for: host)
                    result.packets = true
                } catch let error as TVRemoteError where result.command { _ = error }   // The command may do it.
            }
            guard result.packets || result.command else { throw cantTurnOn(host, picked, after: problem, reachable: !targets.isEmpty) }

            let start = ContinuousClock.now
            var repeats = powerOnTiming.repeats, wakes = picked.hasOwnWake ? powerOnTiming.wakes : 0
            while true {
                let left = powerOnTiming.wait - start.duration(to: .now)
                guard left > .zero else {
                    result.outcome = .noAnswerYet(waited: start.duration(to: .now))
                    return result
                }
                try await Task.sleep(for: min(powerOnTiming.every, left))
                if repeats > 0, result.packets, let mac {
                    repeats -= 1
                    // The first packets went out: one that doesn't is no news.
                    try? await LocalNetwork.wake(mac, to: targets, for: host, rounds: 1)
                }
                do {
                    switch try await isOn(host, remote) {
                    case true:
                        toldOff[host] = nil
                        result.outcome = .on(after: start.duration(to: .now))
                        return result
                    case false:
                        // It answers and is off: its wake reaches it, and does nothing to a TV that came on meanwhile.
                        // One that fails is no news, and the last: a TV that leaves it unanswered costs that wait once.
                        // In the first half only, so that the wait ends when it says.
                        if wakes > 0, start.duration(to: .now) < powerOnTiming.wait / 2 {
                            wakes -= 1
                            do {
                                if try await remote.wake() { result.command = true }
                            } catch TVRemoteError.unconfirmed {
                                (result.command, wakes) = (true, 0)
                            } catch {
                                wakes = 0
                            }
                        }
                    case nil: return result
                    }
                } catch TVRemoteError.notPaired {
                    return result   // It can't be asked, however long this waits.
                } catch is TVRemoteError {}
            }
        }
    }

    /// One bounded read. A connection it failed on is let go: the TV that comes on answers on a new one.
    private func isOn(_ host: String, _ remote: any RemoteConnection) async throws -> Bool? {
        await remote.beginHold()
        do {
            let on = try await remote.isOn(by: .now.advanced(by: timing.probe))
            learnMAC(host, now: record(host)?.mac == nil)
            return on
        } catch let error as TVRemoteError {
            await remote.disconnect()
            try Task.checkCancellation()
            throw error
        }
    }

    /// Where the magic packets for a TV on the list go: the MAC address kept for it, else what this Mac's ARP table has for
    /// its address right now (a TV paired before D111, never seen on since). That one is only used, and kept once the TV
    /// itself answers (`learnMAC`). A TV neither on the list nor paired gets none: an address alone doesn't make Beaver
    /// wake a device.
    private func wakeMAC(_ host: String) -> String? {
        if let mac = record(host)?.mac { return mac }
        // Paired and not on the list yet: `powerOn` puts it there first.
        return record(host) != nil || credentialDriver(host) != nil ? network.mac(host) : nil
    }

    /// Why nothing went out. `problem`: what the TV, or its kind's own command, failed with.
    private func cantTurnOn(_ host: String, _ driver: RemoteDriver, after problem: TVRemoteError?, reachable: Bool) -> TVRemoteError {
        switch problem {
        case .unreachable?, .noAnswer?, .noRemote?, nil: break
        case let problem?: if driver.hasOwnWake { return problem }
        }
        if RemoteHost.simulatorUDID(host) != nil {
            return .cantTurnOn(host: host, why: "it is a simulator that isn't running: boot it with `xcrun simctl boot \(host)`")
        }
        // Without a MAC address too: one is only ever learned for such an address.
        if !reachable {
            return .cantTurnOn(host: host, why: "it isn't on this Mac's network, and only a TV there, saved by its IPv4 address, can be "
                + "turned on: the packet that wakes it crosses no router or VPN. Connect the Mac to the TV's network, or turn the TV on "
                + "with its own remote")
        }
        return .cantTurnOn(host: host, why: "Beaver doesn't know its MAC address yet, and this Mac's network table has lost it. Turn "
            + "it on with its own remote once: Beaver learns the address the next time it reaches the TV, and can turn it on from then on")
    }

    /// Whether `powerOn` has anything to send: magic packets to a TV on this Mac's network whose MAC address is known, or
    /// the kind's own command, which only a TV that still answers takes (`answering`). From memory: asks no TV.
    public func canTurnOn(_ host: String, driver: String? = nil, answering: Bool = true) -> Bool {
        guard let host = RemoteHost.normalize(host) else { return false }
        if wakeMAC(host) != nil, !network.wakeTargets(host).isEmpty { return true }
        let picked = driver.flatMap { id in drivers.first { $0.id == id } } ?? credentialDriver(host) ?? savedDriver(host)
        return answering && picked?.hasOwnWake == true && isPaired(host, driver: picked?.id)
    }

    /// Whether the TV is on, for the window to show: asked quietly (`RemoteConnection.quietPower`), and never waiting for a
    /// TV another call holds: nil then. It counts as a use of a kept connection, so one stays open while this is asked.
    /// `keeps` false (D113): it doesn't count, and a connection made only to ask is closed right after.
    public func power(of host: String, driver id: String, keeps: Bool = true) async -> TVPower? {
        guard let host = RemoteHost.normalize(host), let driver = drivers.first(where: { $0.id == id }) else { return .unknown }
        return try? await holding(host, wait: false, keeps: keeps) {
            // Another kind's remote is kept there (a pairing waiting for its code, a connection in use): asking as this
            // kind would end it.
            if let kept = remotes[host], kept.driver != driver.id { return .unknown }
            // Whoever watches that TV would see the connection: not for a question nobody at it asked.
            if !keeps, remotes[host] == nil, driver.showsWhenConnected { return .unknown }
            checking.insert(host)
            defer { checking.remove(host) }
            let once = keeps || remotes[host] != nil ? nil : driver.make(host, view(of: driver), timing)
            let remote = if let once { once } else { await remote(for: host, driver) }
            await remote.beginHold()
            let power = await remote.quietPower(by: .now.advanced(by: timing.probe))
            await once?.disconnect()
            // Not on `.answers`: a port that takes a connection isn't known to be the TV's.
            if power == .on || power == .off { learnMAC(host) }
            return power
        }
    }

    /// What the window's list says of the TV (D113): asked as quietly as `power(of:)`, and nothing of it is kept. One that
    /// isn't paired as that kind, or is in none of this Mac's subnets, is sent nothing.
    public func listed(_ host: String, driver id: String) async -> TVListed {
        guard let host = RemoteHost.normalize(host), isPaired(host, driver: id) else { return .notPaired }
        // A TV saved by its host name is asked: only an address says which network it is on.
        if RemoteHost.simulatorUDID(host) == nil, LocalNetwork.ipv4(host) != nil, network.wakeTargets(host).isEmpty { return .otherNetwork }
        return .asked(await power(of: host, driver: id, keeps: false))
    }

    private func rememberToldOff(_ host: String) { toldOff[host] = .now }

    /// How long ago the TV was told to turn off; nil once that is long enough ago to tell it again.
    private func sinceToldOff(_ host: String) -> Duration? {
        toldOff[host].map { $0.duration(to: .now) }.flatMap { $0 < powerOffMemory ? $0 : nil }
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

    /// The kind `host` is paired as; nil when it isn't.
    func credentialDriver(_ host: String) -> RemoteDriver? {
        RemoteHost.normalize(host).flatMap(keys.load).flatMap { credential in drivers.first { $0.id == credential.driver } }
    }

    private func savedDriver(_ host: String) -> RemoteDriver? {
        RemoteHost.normalize(host).flatMap(record).flatMap { tv in drivers.first { $0.id == tv.driver } }
    }

    /// The remote kept for `host` if it is `driver`'s; a kept remote of another driver lets go of the TV first.
    private func remote(for host: String, _ driver: RemoteDriver) async -> any RemoteConnection {
        if let kept = remotes[host] {
            if kept.driver == driver.id { return kept.remote }
            remotes[host] = nil
            await kept.remote.disconnect()
        }
        let remote = driver.make(host, view(of: driver), timing)
        remotes[host] = (driver.id, remote)
        return remote
    }

    /// A probe on a remote of its own, with the probe's budget: the kept remote's hold budget doesn't apply. The
    /// registry enforces it too (a connection left waiting, a browse that never ends): 1 s past it the TV "doesn't
    /// answer", and the remote is let go without waiting for its probe.
    private nonisolated func probe(_ host: String, _ driver: RemoteDriver) async -> TVRemoteError? {
        let remote = driver.make(host, view(of: driver),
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
    /// it gets the TV passes it on. Neither runs its body. `keeps` false: it is no use of the TV, whose connection closes
    /// when it was due to.
    private func holding<T: Sendable>(_ host: String, wait: Bool, limit: Duration? = nil, keeps: Bool = true,
                                      _ body: () async throws -> T) async throws -> T {
        if busy.contains(host) {
            guard wait || checking.contains(host) else { throw TVRemoteError.busy(host: host) }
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
        defer { release(host, keeps: keeps) }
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

    private func release(_ host: String, keeps: Bool) {
        if keeps { idleAt[host] = .now.advanced(by: Self.idleTimeout) }
        if let next = queued[host]?.first {
            queued[host]?.removeFirst()
            next.handOver.resume(returning: true)
            return
        }
        busy.remove(host)
        queued[host] = nil
        guard let due = idleAt[host] else { return }
        idleClose[host] = Task { [weak self] in
            try? await Task.sleep(until: due)
            guard !Task.isCancelled else { return }
            await self?.closeIdle(host)
        }
    }

    /// An idle remote lets go of the TV; the next call connects again.
    private func closeIdle(_ host: String) async {
        guard !busy.contains(host) else { return }
        (idleClose[host], idleAt[host]) = (nil, nil)
        guard let kept = remotes.removeValue(forKey: host) else { return }
        await kept.remote.disconnect()
    }
}

/// A driver's view of the key store (design §3.2): only its own credential. Another driver's key for the same address
/// is never loaded into, sent by or removed by this driver's remote; saving replaces whatever was there.
private struct DriverKeys: RemoteKeyStore {
    let base: any RemoteKeyStore
    let driver: String
    /// Tells `TVRemotes` that the TV at this address was paired, or its key dropped.
    let changed: @Sendable (_ host: String) -> Void

    func load(_ host: String) -> RemoteCredential? { base.load(host).flatMap { $0.driver == driver ? $0 : nil } }
    func save(_ credential: RemoteCredential, for host: String) { base.save(credential, for: host); changed(host) }
    func remove(_ host: String) { if load(host) != nil { base.remove(host); changed(host) } }
    func hosts() -> [String] { base.hosts() }
}
