//
//  AppleTVRemote.swift
//  Beaver
//
//  D104 §6: an Apple TV's network remote — the Companion link the iPhone's
//  Remote app speaks, ported from pyatv 0.18.0. The TV is found over Bonjour
//  on every connect (its port changes), paired once with the 4-digit code it
//  shows, and verified on every connection. The wire is
//  plans/2026-12-12-tv-remote-wire-companion.md.
//
//  The TV's own words (`_em`, `_ed`) are never quoted in an error: a TV may
//  echo what it was sent, and that can be typed text or what a person read
//  off the screen. Errors say what Beaver did and the TV's error number.
//

import CryptoKit
import Foundation
import Network
import Synchronization
import dnssd

actor AppleTVRemote: RemoteConnection {
    nonisolated let capabilities: Set<RemoteCapability> = [.keys, .text, .apps]
    nonisolated let keys: [RemoteKey] = [.up, .down, .left, .right, .ok, .back, .home, .play, .pause, .rewind, .fastForward,
                                         .volumeUp, .volumeDown, .channelUp, .channelDown]

    /// What Bonjour says about the TV. The port is good for one connect: the TV changes it.
    struct Service: Sendable, Equatable {
        var port: UInt16
        var model: String?
        var name: String?
        var flags: UInt64?
    }

    typealias Resolve = @Sendable (_ host: String, _ within: Duration) async -> Service?

    /// One frame from the TV, at most; the length field allows 16 MB.
    static let frameLimit = 1 << 20
    /// Apps listed at most: the TV's list is untrusted.
    static let appsLimit = 500
    /// What the TV lists Beaver as under Settings → Remotes and Devices.
    static let clientName = "Beaver"

    private static let id = "appletv"

    private let host: String
    private let credentials: any RemoteKeyStore
    private let resolve: Resolve
    private let timing: RemoteDriver.Timing
    private let requestTimeout: Duration

    /// The verified session, once brought up.
    private var link: CompanionConnection?
    /// A pair-setup the TV showed a code for: its socket and the TV's M2, until the call with the code.
    // ponytail: design §8 Apple TV 2 — how long a TV keeps its code up on this socket (one that showed none hung up
    // after ~30 s), and that a wrong code is M4 error 2; check with a stopwatch at the TV.
    private var pairing: (connection: CompanionConnection, m2: Data)?
    private var service: Service?
    private var osVersion: String?
    private var holdReady: ContinuousClock.Instant?
    /// Inside the signed 32-bit range: the TV reads OPACK integers as signed.
    private var lastXID = Int64.random(in: 1...0x3FFF_FFFF)

    /// The credential's `clientKey`: Beaver's identity for this TV and the TV's, all pair-verify needs.
    struct Stored: Codable, Equatable {
        var seed: Data
        var id: String
        var tvKey: Data
        var tvId: String
    }

    init(host: String, keys: any RemoteKeyStore, resolve: @escaping Resolve = AppleTVRemote.bonjour,
         timing: RemoteDriver.Timing, requestTimeout: Duration = .seconds(10)) {
        self.host = host
        credentials = keys
        self.resolve = resolve
        self.timing = timing
        self.requestTimeout = requestTimeout
    }

    // MARK: - The pure parts

    static func hidCode(_ key: RemoteKey) -> Int64? {
        switch key {
        case .up: 1
        case .down: 2
        case .left: 3
        case .right: 4
        case .back: 5
        case .ok: 6
        case .home: 7
        case .volumeUp: 8
        case .volumeDown: 9
        case .channelUp: 15
        case .channelDown: 16
        default: nil
        }
    }

    /// PLAY and PAUSE are the media commands, not the remote's play/pause toggle the neutral keys can't say.
    // ponytail: design §8 Apple TV 3 — REWIND / FASTFORWARD as `_mcc` 7 skipping 10 s (the Siri Remote's left and right
    // clicks) is from pyatv's code, not seen on a TV.
    static func mediaCommand(_ key: RemoteKey) -> OPACK.Value? {
        switch key {
        case .play: ["_mcc": 1]
        case .pause: ["_mcc": 2]
        case .rewind: ["_mcc": 7, "_skpS": -10.0]
        case .fastForward: ["_mcc": 7, "_skpS": 10.0]
        default: nil
        }
    }

    /// A stable 12-hex `_systemInfo._i` per pairing: tvOS 18.4+ hangs up on none or on pyatv's old constant.
    static func clientID(_ identity: HAPPairing.Identity) -> String {
        SHA256.hash(data: identity.seed).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// Nil when the reply isn't an error. Any of `_em`, `_ec`, `_ed` makes one: a refused launch has only `_ec`.
    static func problem(in reply: OPACK.Value) -> String? {
        guard reply["_em"] != nil || reply["_ec"] != nil || reply["_ed"] != nil else { return nil }
        return switch reply["_ec"]?.int {
        case 58822?: "it has no handler for this request (error 58822)"
        case let code?: "error \(code)"
        case nil: "an error without a number"
        }
    }

    static func stored(_ credential: RemoteCredential) -> Stored? {
        try? JSONDecoder().decode(Stored.self, from: Data(credential.clientKey.utf8))
    }

    static func credential(_ stored: Stored) -> RemoteCredential {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        // Data and strings always encode.
        return RemoteCredential(driver: id, clientKey: String(decoding: try! encoder.encode(stored), as: UTF8.self), certSHA256: nil)
    }

    // MARK: - TVRemote

    func press(_ key: RemoteKey) async throws {
        try await ensureConnected(by: readyDeadline())
        let what = "the \(key.rawValue) key"
        if let command = Self.mediaCommand(key) {
            try await request("_mcc", command, what: what, acts: true)
            return
        }
        guard let code = Self.hidCode(key) else {
            throw TVRemoteError.unsupported(what: "An Apple TV's remote has no \(key.rawValue) key",
                                            instead: "its keys are " + keys.map(\.rawValue).joined(separator: " "))
        }
        let up: OPACK.Value = ["_hBtS": 2, "_hidC": .int(code)]
        do {
            try await request("_hidC", ["_hBtS": 1, "_hidC": .int(code)], what: what, acts: true)
        } catch {
            if case .refused? = error as? TVRemoteError { throw error }
            // The down may have arrived (a call cancelled meanwhile included): without its up the TV holds the key.
            try? await link?.send(CompanionConnection.FrameType.encrypted, message("_hidC", type: 2, up))
            throw error
        }
        do {
            try await request("_hidC", up, what: what, acts: true)
        } catch is TVRemoteError {
            // The down went through, so whatever became of the up, "refused" or "not sent" would be wrong.
            throw TVRemoteError.unconfirmed(what: what)
        }
    }

    // ponytail: design §8 Apple TV 5 — the text session (`_tiStart`'s archive, `_tiC` clear then insert) on tvOS 26/27.
    func type(_ text: String, replace: Bool) async throws {
        try await ensureConnected(by: readyDeadline())
        // Restarted, so the session in the archive is the field focused now.
        try await request("_tiStop", what: "the text")
        let start = try await request("_tiStart", what: "the text")
        guard let archive = start["_tiD"]?.data else {
            throw TVRemoteError.refused(what: "the text", text: "no text field has focus on the Apple TV: focus one first")
        }
        guard let session = try? RTIPayload.sessionUUID(inStart: archive) else {
            throw TVRemoteError.refused(what: "the text", text: "the Apple TV's text session can't be read")
        }
        if replace { try await event("_tiC", ["_tiV": 1, "_tiD": .data(RTIPayload.clear(session: session))]) }
        guard !text.isEmpty else { return }
        do {
            try await event("_tiC", ["_tiV": 1, "_tiD": .data(RTIPayload.insert(text, session: session))])
        } catch {
            // The clear went: the field may be empty now.
            throw replace ? TVRemoteError.unconfirmed(what: "the text") : error
        }
    }

    func enter() async throws {
        throw TVRemoteError.unsupported(what: "An Apple TV's remote keyboard has no Enter key",
                                        instead: "move to the on-screen keyboard's Done key with remote_press and press OK")
    }

    /// Companion has no foreground app: pyatv gets it over AirPlay's MRP, a second pairing.
    func foregroundApp() async throws -> String? { nil }

    func apps() async throws -> [RemoteApp] {
        try await ensureConnected(by: readyDeadline())
        let list = try await request("FetchLaunchableApplicationsEvent", what: "the app list")
        let apps = (list.pairs ?? []).compactMap { pair -> RemoteApp? in
            guard let id = pair.key.string else { return nil }
            return RemoteApp(id: TVText.clean(id), title: TVText.clean(pair.value.string ?? id))
        }
        return Array(apps.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }.prefix(Self.appsLimit))
    }

    func launch(_ appId: String) async throws {
        try await ensureConnected(by: readyDeadline())
        try await request("_launchApp", ["_bundleID": .string(appId)], what: "the launch of \(TVText.clean(appId))", acts: true)
    }

    func close(_ appId: String) async throws {
        throw TVRemoteError.unsupported(what: "An Apple TV's network remote can't close an app",
                                        instead: "remote_press(keys: [\"HOME\"]) leaves it; with Xcode, "
                                            + "`xcrun devicectl device process terminate`")
    }

    func screenshot() async throws -> RemoteImage {
        throw TVRemoteError.unsupported(what: "An Apple TV's network remote has no screenshot",
                                        instead: "with Xcode, `xcrun devicectl device capture screenshot --device <udid>`; "
                                            + "in the app, X-Ray's `ui` toolbox reads the screen (`toolboxes_list`)")
    }

    /// The model from Bonjour; the OS version when the last session's `_systemInfo` reply had one.
    func info() async throws -> RemoteInfo {
        if service == nil { service = await resolve(host, timing.info) }
        guard let service else { throw TVRemoteError.noRemote(host: host, driver: Self.id) }
        return RemoteInfo(driver: Self.id, host: host, model: service.model.map(TVText.clean), osVersion: osVersion)
    }

    func disconnect() async {
        let open = [link, pairing?.connection]
        link = nil
        pairing = nil
        for connection in open { await connection?.close() }
    }

    // MARK: - Probing and pairing

    func beginHold() { holdReady = ContinuousClock.now.advanced(by: timing.ready) }

    /// The Bonjour lookup alone: nothing is sent to the TV.
    func probe() async -> TVRemoteError? {
        guard let found = await resolve(host, timing.probe) else { return .noRemote(host: host, driver: Self.id) }
        service = found
        return nil
    }

    /// Without a code: a TV already paired that verifies is `.paired(already: true)`; otherwise pair-setup M1 makes the TV
    /// show its code, and this socket waits for the call with it. With a code: that pairing finishes, or is over.
    func pair(code: String?, until deadline: ContinuousClock.Instant) async throws -> PairStep {
        guard let code else { return try await startPairing(until: deadline) }
        guard let waiting = pairing, await waiting.connection.isOpen else {
            await disconnectPairing()
            throw TVRemoteError.noPairingWaiting(host: host)
        }
        // One attempt per code: whatever happens, the TV shows a new one next time.
        pairing = nil
        do {
            let step = min(deadline, .now.advanced(by: requestTimeout))
            let (m3, srp) = try HAPPairing.setupM3(answering: waiting.m2, code: code, srpKey: Self.randomKey())
            try HAPPairing.checkSetupM4(try await pairStep(waiting.connection, FrameTypes.setupNext, m3, by: step), srp: srp)
            let identity = try HAPPairing.Identity(seed: Self.randomKey(), pairingID: UUID().uuidString.lowercased())
            let m5 = try HAPPairing.setupM5(sessionKey: srp.sessionKey, identity: identity, name: Self.clientName)
            let m6 = try await pairStep(waiting.connection, FrameTypes.setupNext, m5, by: min(deadline, .now.advanced(by: requestTimeout)))
            let peer = try HAPPairing.setupPeer(answering: m6, sessionKey: srp.sessionKey)
            credentials.save(Self.credential(Stored(seed: identity.seed, id: identity.pairingID, tvKey: peer.publicKey,
                                                    tvId: String(decoding: peer.identifier, as: UTF8.self))), for: host)
            await waiting.connection.close()
            return .paired(already: false)
        } catch {
            await waiting.connection.close()
            throw pairingError(error)
        }
    }

    private func startPairing(until deadline: ContinuousClock.Instant) async throws -> PairStep {
        await disconnectPairing()
        let ready = min(readyDeadline(), deadline)
        if credentials.load(host) != nil {
            do {
                try await ensureConnected(by: ready)
                return .paired(already: true)
            } catch TVRemoteError.notPaired {
                // The TV forgot Beaver; the credential is gone: pair anew.
            }
        }
        let found = try await lookUp(by: ready)
        // ponytail: design §8 Apple TV 3 — `rpFl & 0x4` as "Allow Access lets no new remote in" is pyatv's guess from
        // scans; check on a TV with Allow Access set to Only People Sharing This Home.
        if let flags = found.flags, flags & 0x4 != 0 {
            throw TVRemoteError.refused(what: "pairing", text: "the Apple TV lets no new remote pair now: on the TV, set "
                                        + "Settings → AirPlay and HomeKit → Allow Access to Everyone on the Same Network")
        }
        let connection = try await connect(found, by: ready)
        do {
            let m2 = try await pairStep(connection, FrameTypes.setupStart, HAPPairing.setupM1, by: ready)
            try HAPPairing.checkSetupM2(m2)
            pairing = (connection, m2)
            return .codeShown
        } catch {
            await connection.close()
            throw pairingError(error)
        }
    }

    private func disconnectPairing() async {
        let waiting = pairing
        pairing = nil
        await waiting?.connection.close()
    }

    /// What a pairing step's failure tells the caller. Nothing here carries the code or the TV's words.
    private func pairingError(_ error: any Error) -> any Error {
        switch error {
        case HAPPairing.Failure.wrongCode:
            TVRemoteError.wrongCode(host: host)
        case HAPPairing.Failure.backOff(let seconds):
            TVRemoteError.refused(what: "pairing", text: "after wrong codes the Apple TV takes no new pairing for \(seconds) "
                                  + "seconds; wait that long, then pair again")
        case HAPPairing.Failure.refused(let code):
            TVRemoteError.refused(what: "pairing", text: "the Apple TV answered with pairing error \(code); pair again")
        case is HAPPairing.Failure:
            TVRemoteError.refused(what: "pairing", text: "the Apple TV's answer didn't check out, so Beaver kept nothing; pair again")
        case CompanionConnection.Failure.timedOut:
            TVRemoteError.pairingTimedOut(host: host, driver: Self.id)
        case CompanionConnection.Failure.closed:
            TVRemoteError.noPairingWaiting(host: host)
        case let failure as CompanionConnection.Failure:
            lost(failure, what: "pairing")
        default:
            error
        }
    }

    // MARK: - Connecting

    private enum FrameTypes {
        static let setupStart = CompanionConnection.FrameType.pairSetupStart, setupNext = CompanionConnection.FrameType.pairSetupNext
        static let verifyStart = CompanionConnection.FrameType.pairVerifyStart, verifyNext = CompanionConnection.FrameType.pairVerifyNext
    }

    private var closedError: TVRemoteError { .unreachable(host: host, reason: "the Apple TV closed the connection") }
    private var notPaired: TVRemoteError { .notPaired(host: host, driver: Self.id) }

    private func readyDeadline() -> ContinuousClock.Instant { holdReady ?? ContinuousClock.now.advanced(by: timing.ready) }

    /// A verified session with the session brought up (wire notes §5, §6), by `deadline`.
    private func ensureConnected(by deadline: ContinuousClock.Instant) async throws {
        if let link, await link.isOpen { return }
        link = nil
        guard let credential = credentials.load(host) else { throw notPaired }
        guard let stored = Self.stored(credential),
              let identity = try? HAPPairing.Identity(seed: stored.seed, pairingID: stored.id) else {
            credentials.remove(host)
            throw notPaired
        }
        let peer = HAPPairing.Peer(identifier: Data(stored.tvId.utf8), publicKey: stored.tvKey)
        // ponytail: design §6.3 / §8 Apple TV 4 — a TV that forgot Beaver may hang up after verify instead of answering
        // an error; twice in a row is read as that. Check on a TV after Settings → Remotes and Devices → remove Beaver.
        for attempt in 1...2 {
            guard ContinuousClock.now < deadline else { throw closedError }
            let connection = try await connect(try await lookUp(by: deadline), by: deadline)
            do {
                try await verify(connection, identity: identity, peer: peer, by: deadline)
                try await bringUp(connection, identity: identity, by: deadline)
                link = connection
                return
            } catch CompanionConnection.Failure.closed where attempt == 1 {
                continue
            } catch CompanionConnection.Failure.closed {
                credentials.remove(host)
                throw notPaired
            } catch HAPPairing.Failure.malformed {
                await connection.close()
                throw TVRemoteError.refused(what: "the connection", text: "the Apple TV's pair-verify answer is malformed")
            } catch is HAPPairing.Failure {
                // An error in M2 or M4, another TV identifier, a bad signature: this TV doesn't know this pairing.
                await connection.close()
                credentials.remove(host)
                throw notPaired
            } catch let failure as CompanionConnection.Failure {
                await connection.close()
                throw lost(failure, what: "the connection")
            } catch {
                await connection.close()
                throw error
            }
        }
        throw closedError
    }

    private func lookUp(by deadline: ContinuousClock.Instant) async throws -> Service {
        let left = ContinuousClock.now.duration(to: deadline)
        guard left > .zero, let found = await resolve(host, left) else { throw TVRemoteError.noRemote(host: host, driver: Self.id) }
        service = found
        return found
    }

    /// To the address asked for, on the port Bonjour gave: nothing the TV advertises is used as an address.
    private func connect(_ found: Service, by deadline: ContinuousClock.Instant) async throws -> CompanionConnection {
        do {
            return try await CompanionConnection.open(host: host, port: found.port, by: deadline)
        } catch .timedOut {
            throw TVRemoteError.unreachable(host: host, reason: "it doesn't answer")
        } catch {
            throw lost(error, what: "the connection")
        }
    }

    private func verify(_ connection: CompanionConnection, identity: HAPPairing.Identity, peer: HAPPairing.Peer,
                        by deadline: ContinuousClock.Instant) async throws {
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let m2 = try await pairStep(connection, FrameTypes.verifyStart, HAPPairing.verifyM1(ephemeral: ephemeral), by: deadline)
        let (m3, cipher) = try HAPPairing.verifyM3(answering: m2, ephemeral: ephemeral, identity: identity, peer: peer)
        try HAPPairing.checkVerifyM4(try await pairStep(connection, FrameTypes.verifyNext, m3, by: deadline))
        await connection.encrypt(with: cipher)
    }

    /// pyatv's order (`api` 135-159). Its `_systemInfo` values but `_i`, `_idsID` and `name`: the ones known to work.
    private func bringUp(_ connection: CompanionConnection, identity: HAPPairing.Identity, by deadline: ContinuousClock.Instant) async throws {
        let system = try await exchange(connection, "_systemInfo", [
            "_bf": 0, "_cf": 512, "_clFl": 128, "_i": .string(Self.clientID(identity)),
            "_idsID": .data(Data(identity.pairingID.utf8)), "_pubID": "FF:70:79:61:74:76", "_sf": 256, "_sv": "170.18",
            "model": "iPhone10,6", "name": .string(Self.clientName),
        ], by: deadline)
        // A version is digits and dots; anything else the TV says there isn't shown.
        osVersion = system["_osV"]?.string.flatMap { $0.count <= 20 && $0.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }) ? $0 : nil }
        try await exchange(connection, "_touchStart", ["_height": 1000.0, "_tFl": 0, "_width": 1000.0], by: deadline)
        try await exchange(connection, "_sessionStart", ["_srvT": "com.apple.tvremoteservices", "_sid": .int(.random(in: 1..<(1 << 31)))],
                           by: deadline)
        // Older TVs answer it with an error; tvOS 26 lists no apps without it.
        do { try await exchange(connection, "TVRCSessionStart", ["ProtocolVersionKey": "1.2"], by: deadline) } catch is TVRemoteError {}
        try await connection.send(CompanionConnection.FrameType.encrypted, message("_interest", type: 1, ["_regEvents": ["_iMC"]]))
    }

    // MARK: - Messages

    private func message(_ name: String, type: Int64, _ content: OPACK.Value) -> OPACK.Value {
        lastXID = lastXID >= 0x7FFF_FFFF ? 1 : lastXID + 1
        return ["_i": .string(name), "_t": .int(type), "_c": content, "_x": .int(lastXID)]
    }

    /// A pairing frame's `_pd`, and the TV's answer's, matched by frame type as pyatv does.
    private func pairStep(_ connection: CompanionConnection, _ type: UInt8, _ tlv: Data,
                          by deadline: ContinuousClock.Instant) async throws -> Data {
        lastXID = lastXID >= 0x7FFF_FFFF ? 1 : lastXID + 1
        var pairs: [OPACK.Value.Pair] = [.init(key: "_pd", value: .data(tlv))]
        switch type {
        case FrameTypes.setupStart, FrameTypes.setupNext: pairs.append(.init(key: "_pwTy", value: 1))
        case FrameTypes.verifyStart: pairs.append(.init(key: "_auTy", value: 4))
        default: break
        }
        pairs.append(.init(key: "_x", value: .int(lastXID)))
        try await connection.send(type, .dictionary(pairs))
        let reply = type == FrameTypes.setupStart || type == FrameTypes.setupNext ? FrameTypes.setupNext : FrameTypes.verifyNext
        let frame = try await connection.next(by: deadline) { $0.type == reply && $0.message["_pd"]?.data != nil }
        return frame.message["_pd"]?.data ?? Data()
    }

    /// A request and its reply's `_c`. Throws `CompanionConnection.Failure` as is (the caller decides what a hang-up
    /// means), and `.refused` for an error reply.
    @discardableResult
    private func exchange(_ connection: CompanionConnection, _ name: String, _ content: OPACK.Value = [:], what: String? = nil,
                          by deadline: ContinuousClock.Instant) async throws -> OPACK.Value {
        let sent = message(name, type: 2, content)
        let xid = sent["_x"]?.int
        try await connection.send(CompanionConnection.FrameType.encrypted, sent)
        let reply = try await connection.next(by: min(deadline, .now.advanced(by: requestTimeout))) {
            $0.type == CompanionConnection.FrameType.encrypted && $0.message["_x"]?.int == xid && $0.message["_t"]?.int == 3
        }
        if let problem = Self.problem(in: reply.message) { throw TVRemoteError.refused(what: what ?? name, text: problem) }
        return reply.message["_c"] ?? [:]
    }

    /// `acts`: the request does something on the TV, so once it was handed to a live connection, no reply that can be
    /// read is `.unconfirmed`. Nothing here sends a request twice.
    @discardableResult
    private func request(_ name: String, _ content: OPACK.Value = [:], what: String, acts: Bool = false) async throws -> OPACK.Value {
        let link = try await liveLink()
        do {
            return try await exchange(link, name, content, what: what, by: .now.advanced(by: requestTimeout))
        } catch let failure as CompanionConnection.Failure {
            if failure != .timedOut { self.link = nil }
            throw acts ? TVRemoteError.unconfirmed(what: what) : lost(failure, what: what)
        }
    }

    /// Text, handed to a live connection: the TV replies to no event, so this is "sent", never "typed".
    private func event(_ name: String, _ content: OPACK.Value) async throws {
        let link = try await liveLink()
        do {
            try await link.send(CompanionConnection.FrameType.encrypted, message(name, type: 1, content))
        } catch {
            self.link = nil
            throw TVRemoteError.unconfirmed(what: "the text")
        }
    }

    /// The session, or the error for one that dropped before anything of this request went out.
    private func liveLink() async throws -> CompanionConnection {
        guard let link, await link.isOpen else {
            self.link = nil
            throw closedError
        }
        return link
    }

    private func lost(_ failure: CompanionConnection.Failure, what: String) -> TVRemoteError {
        switch failure {
        case .timedOut: .noAnswer(what: what)
        case .tooLarge: .refused(what: what, text: "the Apple TV sent a message over \(Self.frameLimit >> 20) MB, so Beaver closed the connection")
        case .notAuthentic: .refused(what: what, text: "a message from the Apple TV failed its check, so Beaver closed the connection")
        case .closed: closedError
        case .unreachable(let reason): .unreachable(host: host, reason: reason)
        }
    }

    private static func randomKey() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

    // MARK: - Bonjour

    /// The Apple TV at `host` (an IP address or a host name) among the `_companion-link._tcp` services: browse for up to
    /// 2 s, keep the `AppleTV*` models, resolve each and take the one at that address.
    // ponytail: design §8 Apple TV 3 — whether a non-sandboxed Beaver needs `NSBonjourServices` to browse; check on a Mac
    // that never granted Local Network.
    static func bonjour(_ host: String, _ within: Duration) async -> Service? {
        guard let wanted = RemoteHost.normalize(host) else { return nil }
        let deadline = ContinuousClock.now.advanced(by: within)
        let found = await browse(for: min(.seconds(2), within / 2))
        return await withTaskGroup(of: Service?.self) { group in
            for (endpoint, txt) in found {
                guard let model = txt["rpmd"], model.hasPrefix("AppleTV"),
                      case .service(let name, let type, let domain, let interface) = endpoint else { continue }
                group.addTask {
                    guard let target = await resolveService(name: name, type: type, domain: domain,
                                                            interface: UInt32(interface?.index ?? 0), by: deadline),
                          await isAt(target.host, wanted, interface: UInt32(interface?.index ?? 0), by: deadline) else { return nil }
                    return Service(port: target.port, model: model, name: name,
                                   flags: txt["rpfl"].flatMap { UInt64($0.lowercased().replacingOccurrences(of: "0x", with: ""), radix: 16) })
                }
            }
            for await service in group where service != nil {
                group.cancelAll()
                return service
            }
            return nil
        }
    }

    /// Services seen in `window`, each with its TXT keys lowercased (Bonjour's keys ignore case).
    private static func browse(for window: Duration) async -> [(NWEndpoint, [String: String])] {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_companion-link._tcp", domain: nil), using: .tcp)
        browser.start(queue: DispatchQueue(label: "AppleTVRemote.browse"))
        try? await Task.sleep(for: window)
        let results = browser.browseResults
        browser.cancel()
        return results.compactMap { result in
            guard case .bonjour(let txt) = result.metadata else { return nil }
            return (result.endpoint, Dictionary(txt.dictionary.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first }))
        }
    }

    /// A service's host name and port (DNS-SD resolve), by `deadline`.
    private static func resolveService(name: String, type: String, domain: String, interface: UInt32,
                                       by deadline: ContinuousClock.Instant) async -> (host: String, port: UInt16)? {
        await Lookup<(host: String, port: UInt16)>.run(by: deadline) { lookup, context in
            DNSServiceResolve(&lookup.ref, 0, interface, name, type, domain, { _, _, _, error, _, target, port, _, _, context in
                let lookup = Unmanaged<Lookup<(host: String, port: UInt16)>>.fromOpaque(context!).takeUnretainedValue()
                guard error == kDNSServiceErr_NoError, let target else { return lookup.finish(nil) }
                lookup.finish((String(cString: target), UInt16(bigEndian: port)))
            }, context)
        }
    }

    /// Whether `target` (a host name Bonjour gave) is `wanted`: by name, or by one of its addresses.
    private static func isAt(_ target: String, _ wanted: String, interface: UInt32, by deadline: ContinuousClock.Instant) async -> Bool {
        let name = target.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if name == wanted || name == wanted + ".local" { return true }
        let protocols = DNSServiceProtocol(kDNSServiceProtocol_IPv4 | kDNSServiceProtocol_IPv6)
        return await Lookup<String>.run(by: deadline, wanted: wanted) { lookup, context in
            DNSServiceGetAddrInfo(&lookup.ref, 0, interface, protocols, target, { _, _, _, error, _, address, _, context in
                let lookup = Unmanaged<Lookup<String>>.fromOpaque(context!).takeUnretainedValue()
                guard error == kDNSServiceErr_NoError, let address else { return }
                var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let length = socklen_t(address.pointee.sa_family == AF_INET6 ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)
                guard getnameinfo(address, length, &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0,
                      RemoteHost.normalize(String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
                        == lookup.wanted else { return }
                lookup.finish(lookup.wanted)
            }, context)
        } != nil
    }
}

/// One DNS-SD query, answered or abandoned at a deadline. Everything about it runs on its own serial queue, so the
/// callback, the deadline and the deallocation never race.
private final class Lookup<T: Sendable>: @unchecked Sendable {
    var ref: DNSServiceRef?
    var cancelled = false
    let wanted: String
    private let queue = DispatchQueue(label: "AppleTVRemote.lookup")
    private var continuation: CheckedContinuation<T?, Never>?

    private init(wanted: String) { self.wanted = wanted }

    static func run(by deadline: ContinuousClock.Instant, wanted: String = "",
                    start: @escaping @Sendable (Lookup, UnsafeMutableRawPointer) -> DNSServiceErrorType) async -> T? {
        let lookup = Lookup(wanted: wanted)
        let left = ContinuousClock.now.duration(to: deadline)
        guard left > .zero else { return nil }
        // Cancelled once another TV matched: its group waits for every lookup, so each must end now, not at the deadline.
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lookup.queue.async {
                    guard !lookup.cancelled else { return continuation.resume(returning: nil) }
                    lookup.continuation = continuation
                    // Released in `finish`, which runs once.
                    let context = Unmanaged.passRetained(lookup).toOpaque()
                    guard start(lookup, context) == kDNSServiceErr_NoError, let ref = lookup.ref else { return lookup.finish(nil) }
                    DNSServiceSetDispatchQueue(ref, lookup.queue)
                    let (seconds, attoseconds) = left.components
                    lookup.queue.asyncAfter(deadline: .now() + Double(seconds) + Double(attoseconds) / 1e18) { lookup.finish(nil) }
                }
            }
        } onCancel: {
            lookup.queue.async {
                lookup.cancelled = true
                lookup.finish(nil)
            }
        }
    }

    /// On the queue only.
    func finish(_ value: T?) {
        guard let continuation else { return }
        self.continuation = nil
        if let ref { DNSServiceRefDeallocate(ref) }
        ref = nil
        continuation.resume(returning: value)
        Unmanaged.passUnretained(self).release()
    }
}

extension RemoteDriver {
    /// Apple TV, tvOS (D104 §6). `resolve` finds the TV's Companion port: tests point it at a fake TV.
    static func appleTV(resolve: @escaping AppleTVRemote.Resolve = AppleTVRemote.bonjour) -> RemoteDriver {
        RemoteDriver(
            id: "appletv", name: "Apple TV", platforms: ["tvos"], pairing: .code,
            capabilities: [.keys, .text, .apps],
            keys: [.up, .down, .left, .right, .ok, .back, .home, .play, .pause, .rewind, .fastForward,
                   .volumeUp, .volumeDown, .channelUp, .channelDown],
            knowsForegroundApp: false,
            texts: Texts(noRemote: "no Apple TV advertises its remote there (Bonjour _companion-link._tcp)",
                         check: "that the Apple TV is awake and on this Mac's network, and that Beaver may use the local network "
                             + "(System Settings → Privacy & Security → Local Network)",
                         pairHow: "the Apple TV shows a 4-digit code that a person reads",
                         accept: "type the code the Apple TV shows",
                         pairingLine: "Type the code the Apple TV shows"),
            make: { host, keys, timing in AppleTVRemote(host: host, keys: keys, resolve: resolve, timing: timing) })
    }
}
