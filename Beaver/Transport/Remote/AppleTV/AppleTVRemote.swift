//
//  AppleTVRemote.swift
//  Beaver
//
//  D104 §6: an Apple TV's network remote — the Companion link the iPhone's
//  Remote app speaks, ported from pyatv 0.18.0. The TV is found over Bonjour
//  on every connect (its port changes), paired once with the 4-digit code it
//  shows, and verified on every connection. The wire is
//  plans/2026-12-12-tv-remote-wire-companion.md. D106: a tvOS simulator on
//  this Mac is one too; its `host` is its UDID and its port comes from the
//  simulator's own process (`Simulators`), never from Bonjour.
//
//  The TV's own words (`_em`, `_ed`) are quoted in one error only, a pairing
//  the TV refused to start: a TV may echo what it was sent, and from then on
//  that can be typed text or the code a person read off the screen. Errors
//  say what Beaver did and the TV's error number.
//

import CryptoKit
import Foundation
import Network
import Synchronization
import dnssd

actor AppleTVRemote: RemoteConnection {
    nonisolated let capabilities: Set<RemoteCapability> = [.keys, .text, .apps, .power, .hold]
    nonisolated let keys: [RemoteKey] = [.up, .down, .left, .right, .ok, .back, .home, .play, .pause, .rewind, .fastForward,
                                         .volumeUp, .volumeDown, .channelUp, .channelDown]

    /// What Bonjour says about the TV. The port is good for one connect: the TV changes it.
    struct Service: Sendable, Equatable {
        var port: UInt16
        var model: String?
        var name: String?
        var flags: UInt64?
        /// Where to connect when it isn't the host asked for: a simulator's loopback (D106). Never Bonjour's word.
        var address: String?
    }

    /// Nil: nothing there. Throws a `TVRemoteError` when the lookup itself knows why (a simulator that isn't booted).
    typealias Resolve = @Sendable (_ host: String, _ within: Duration) async throws -> Service?

    /// One frame from the TV, at most; the length field allows 16 MB.
    static let frameLimit = 1 << 20
    /// Apps listed at most: the TV's list is untrusted.
    static let appsLimit = 500
    /// UTF-16 units one `type` takes: its archive then fits `frameLimit` whatever the text is.
    static let textLimit = frameLimit / 4
    /// What the TV lists Beaver as under Settings → Remotes and Devices.
    static let clientName = "Beaver"

    private static let id = "appletv"

    private let host: String
    private let credentials: any RemoteKeyStore
    private let resolve: Resolve
    private let timing: RemoteDriver.Timing
    private let requestTimeout: Duration
    /// After typing: how long the link must stay up for the text to count as sent.
    private let textGap: Duration

    /// The verified session, once brought up.
    private var link: CompanionConnection?
    /// It left "are you on?" unanswered on a session it had just taken (`isOn`).
    private var silentOnAttention = false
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
        /// Opaque bytes (wire notes §4), not text.
        var tvId: Data
    }

    init(host: String, keys: any RemoteKeyStore, resolve: @escaping Resolve = AppleTVRemote.find,
         timing: RemoteDriver.Timing, requestTimeout: Duration = .seconds(10), textGap: Duration = .milliseconds(200)) {
        self.host = host
        credentials = keys
        self.resolve = resolve
        self.timing = timing
        self.requestTimeout = requestTimeout
        self.textGap = textGap
    }

    // MARK: - The pure parts

    private static let products = [
        "AppleTV5,3": "Apple TV HD",
        "AppleTV6,2": "Apple TV 4K (1st generation)",
        "AppleTV11,1": "Apple TV 4K (2nd generation)",
        "AppleTV14,1": "Apple TV 4K (3rd generation)",
    ]

    /// What the box is sold as; any other model comes back as it is.
    static func product(_ model: String) -> String { products[model] ?? model }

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

    /// " (the TV said: …)" with a refusal's own words, for the one step where nothing secret was sent yet.
    static func words(in reply: OPACK.Value) -> String {
        let said = [reply["_em"], reply["_ed"]].compactMap { $0?.string }.filter { !$0.isEmpty }.joined(separator: ", ")
        return said.isEmpty ? "" : " (the TV said: \(TVText.clean(said).prefix(120)))"
    }

    /// The TV shows four digits; one sent as a number (`code: 427`) lost its zeros.
    static func padded(_ code: String) -> String { padded(code, to: 4) }

    /// The same for a code of another length (a Google TV's has 6 characters).
    static func padded(_ code: String, to length: Int) -> String {
        guard code.count < length, code.allSatisfy({ $0.isASCII && $0.isNumber }) else { return code }
        return String(repeating: "0", count: length - code.count) + code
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
        guard let code = Self.hidCode(key) else { throw noKey(key) }
        let link = try await liveLink()
        // Both halves of the key.
        let deadline = ContinuousClock.now.advanced(by: requestTimeout)
        let up: OPACK.Value = ["_hBtS": 2, "_hidC": .int(code)]
        do {
            try await exchange(link, "_hidC", ["_hBtS": 1, "_hidC": .int(code)], what: what, by: deadline)
        } catch let refused as TVRemoteError {
            throw refused
        } catch {
            // The down may have arrived (a call cancelled meanwhile included): without its up the TV holds the key. The
            // deadline may have passed, so the up gets a moment of its own.
            try? await link.send(CompanionConnection.FrameType.encrypted, message("_hidC", type: 2, up),
                                 by: max(deadline, .now.advanced(by: .seconds(1))))
            throw await gaveUp(error, what: what, acts: true)
        }
        do {
            try await exchange(link, "_hidC", up, what: what, by: deadline)
        } catch {
            // The down went through, so whatever became of the up, "refused" or "not sent" would be wrong.
            let error = await gaveUp(error, what: what, acts: true)
            throw error is TVRemoteError ? TVRemoteError.unconfirmed(what: what) : error
        }
    }

    /// The HID key's two halves with the wait between them. Its down isn't waited for: a TV slow to answer would hold the
    /// key longer than asked, and past a cancel.
    func longPress(_ key: RemoteKey, for time: Duration) async throws -> LongPress {
        guard let code = Self.hidCode(key) else {
            guard Self.mediaCommand(key) != nil else { throw noKey(key) }
            let held = keys.filter { Self.hidCode($0) != nil }.map(\.rawValue)
            throw TVRemoteError.unsupported(what: "An Apple TV takes \(key.rawValue) as a media command, which has no down and up to hold",
                                            instead: "The keys it can hold are " + held.joined(separator: " "))
        }
        try await ensureConnected(by: readyDeadline())
        let what = "the \(key.rawValue) key", link = try await liveLink()
        let down = message("_hidC", type: 2, ["_hBtS": 1, "_hidC": .int(code)])
        let result: Result<LongPress, any Error>
        do {
            result = .success(try await KeyHold.run(what, for: time) {
                do {
                    try await link.send(CompanionConnection.FrameType.encrypted, down, by: .now.advanced(by: self.requestTimeout))
                } catch { throw TVRemoteError.unconfirmed(what: what) }
            } up: {
                do {
                    try await self.exchange(link, "_hidC", ["_hBtS": 2, "_hidC": .int(code)], what: what,
                                            by: .now.advanced(by: self.requestTimeout))
                } catch { throw await self.gaveUp(error, what: what, acts: true) }
            })
        } catch { result = .failure(error) }
        // Answers come in order, so the down's is in by now if there is one: a TV that refused it held nothing.
        if let reply = try? await reply(to: down, on: link, by: .now), let problem = Self.problem(in: reply) {
            throw TVRemoteError.refused(what: what, text: problem)
        }
        return try result.get()
    }

    private func noKey(_ key: RemoteKey) -> TVRemoteError {
        .unsupported(what: "An Apple TV's remote has no \(key.rawValue) key", instead: "its keys are " + keys.map(\.rawValue).joined(separator: " "))
    }

    // ponytail: design §8 Apple TV 5 — the text session (`_tiStart`'s archive, `_tiC` clear then insert) on tvOS 26/27.
    @discardableResult
    func type(_ text: String, replace: Bool) async throws -> Bool? {
        guard text.utf16.count <= Self.textLimit else {
            throw TVRemoteError.unsupported(what: "The text is too long for an Apple TV's remote", instead: "Type it in parts")
        }
        try await ensureConnected(by: readyDeadline())
        // Restarted, so the session in the archive is the field focused now; a TV with none to stop may say so.
        do { try await request("_tiStop", what: "the text") } catch TVRemoteError.refused {}
        let start = try await request("_tiStart", what: "the text")
        guard let archive = start["_tiD"]?.data else {
            throw TVRemoteError.refused(what: "the text", text: "no text field has focus on the Apple TV: focus one first")
        }
        guard let session = try? RTIPayload.sessionUUID(inStart: archive) else {
            throw TVRemoteError.refused(what: "the text", text: "the Apple TV's text session can't be read")
        }
        let link = try await liveLink()
        let unconfirmed = TVRemoteError.unconfirmed(what: "the text")
        // Events: the TV answers none of them, so this is "sent", never "typed".
        for payload in (replace ? [RTIPayload.clear(session: session)] : []) + (text.isEmpty ? [] : [RTIPayload.insert(text, session: session)]) {
            do {
                try await link.send(CompanionConnection.FrameType.encrypted, message("_tiC", type: 1, ["_tiV": 1, "_tiD": .data(payload)]),
                                    by: .now.advanced(by: requestTimeout))
            } catch {
                self.link = nil
                throw unconfirmed
            }
        }
        // A socket the TV has closed takes a write all the same; the close shows a moment later. A call cancelled by now
        // only waits less: the text is out, and a cancellation would read as "nothing was typed".
        try? await Task.sleep(for: textGap)
        guard await link.isOpen else {
            self.link = nil
            throw unconfirmed
        }
        return nil
    }

    /// The text session inserts and clears, nothing in between.
    func erase(_ count: Int) async throws {
        throw TVRemoteError.unsupported(what: "An Apple TV's remote keyboard can't erase single characters",
                                        instead: "send the whole text: remote_type(text: \"<the whole text>\", replace: true)")
    }

    func enter() async throws {
        throw TVRemoteError.unsupported(what: "An Apple TV's remote keyboard has no Enter key",
                                        instead: "move to the on-screen keyboard's Done key with remote_press and press OK")
    }

    /// Companion has no foreground app: pyatv gets it over AirPlay's MRP, a second pairing.
    func foregroundApp() async throws -> String? { nil }

    func apps() async throws -> [RemoteApp] {
        try await ensureConnected(by: readyDeadline())
        let list: OPACK.Value
        do {
            list = try await request("FetchLaunchableApplicationsEvent", what: "the app list")
        } catch TVRemoteError.refused where isSimulator {
            // A simulator refuses the list (-6714 on tvOS 27): not worth a retry, and `simctl` has it.
            throw TVRemoteError.unsupported(what: "A tvOS simulator doesn't list its apps for a remote",
                                            instead: "`xcrun simctl listapps \(host)` lists them")
        }
        let apps = (list.pairs ?? []).compactMap { pair -> RemoteApp? in
            guard let id = pair.key.string else { return nil }
            return RemoteApp(id: TVText.clean(id), title: TVText.clean(pair.value.string ?? id))
        }
        return Array(apps.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }.prefix(Self.appsLimit))
    }

    @discardableResult
    func launch(_ appId: String) async throws -> LaunchSeen? {
        try await ensureConnected(by: readyDeadline())
        try await request("_launchApp", ["_bundleID": .string(appId)], what: TVRemoteError.launch(of: TVText.clean(appId)), acts: true)
        return nil
    }

    func close(_ appId: String) async throws {
        throw TVRemoteError.unsupported(what: "An Apple TV's network remote can't close an app",
                                        instead: "remote_press(keys: [\"HOME\"]) leaves it; " + (isSimulator
                                            ? "`xcrun simctl terminate \(host) \(TVText.clean(appId))` closes it"
                                            : "with Xcode, `xcrun devicectl device process terminate`"))
    }

    func screenshot() async throws -> RemoteImage {
        throw TVRemoteError.unsupported(what: "An Apple TV's network remote has no screenshot",
                                        instead: (isSimulator ? "`xcrun simctl io \(host) screenshot <file>` takes one; "
                                                      : "With Xcode, `xcrun devicectl device capture screenshot --device <udid>`; ")
                                            + "in the app, X-Ray's `ui` toolbox reads the screen (`toolboxes_list`)")
    }

    /// The HID command Sleep, the button's release alone: pyatv 0.18.0's `turn_off` sends no press before it.
    func powerOff() async throws -> Bool {
        try await ensureConnected(by: readyDeadline())
        try await request("_hidC", ["_hBtS": 2, "_hidC": 12], what: "power off", acts: true)
        return true
    }

    /// The HID command Wake, as pyatv's `turn_on` sends it.
    func wake() async throws -> Bool {
        try await ensureConnected(by: readyDeadline())
        try await request("_hidC", ["_hBtS": 2, "_hidC": 13], what: "power on", acts: true)
        return true
    }

    /// Its attention state (pyatv's `SystemStatus`): 1 asleep, 2 screensaver, 3 awake, 4 idle. One that is asleep answers
    /// everything else too (tvOS 27.2.1), so only this says that it is on; newer ones may refuse the question.
    func isOn(by deadline: ContinuousClock.Instant) async throws -> Bool? {
        var kept = link
        while true {
            try await ensureConnected(by: deadline)
            guard !silentOnAttention else { return nil }
            let link = try await liveLink()
            do {
                let reply = try await exchange(link, "FetchAttentionState", by: min(deadline, .now.advanced(by: .seconds(1))))
                return switch reply["state"]?.int { case 1: false; case 2, 3, 4: true; default: nil }
            } catch TVRemoteError.refused {
                return nil
            } catch CompanionConnection.Failure.timedOut where link !== kept {
                // It took the session a moment ago, and leaves this unanswered: asked no more, or every check of the
                // window's would cost the connection.
                silentOnAttention = true
                return nil
            } catch {
                // Silent on a connection kept from before: the TV may be gone. One that is there takes a new one, and is
                // asked on it.
                let failure = await gaveUp(error, what: "whether it is on", acts: false)
                guard kept != nil else { throw failure }
                kept = nil
            }
        }
    }

    /// The model from Bonjour, the OS version from the session. Bonjour's answer outlives the TV, so only a session says
    /// it is there and still knows Beaver; one too slow for the budget leaves Bonjour's model.
    func info() async throws -> RemoteInfo {
        do {
            try await ensureConnected(by: .now.advanced(by: timing.info))
        } catch let error as TVRemoteError {
            switch error {
            case .notPaired, .noRemote, .unreachable: throw error
            default: break
            }
        }
        return RemoteInfo(driver: Self.id, host: host, model: service?.model.map(TVText.clean).map(Self.product), osVersion: osVersion)
    }

    func disconnect() async {
        let open = [link, pairing?.connection]
        link = nil
        pairing = nil
        for connection in open { await connection?.close() }
    }

    // MARK: - Probing and pairing

    func beginHold() { holdReady = ContinuousClock.now.advanced(by: timing.ready) }

    /// The lookup alone: nothing is sent to the TV.
    func probe() async -> TVRemoteError? {
        do {
            guard let found = try await resolve(host, timing.probe) else { return .noRemote(host: host, driver: Self.id) }
            service = found
            return nil
        } catch {
            return error as? TVRemoteError ?? .unreachable(host: host, reason: error.localizedDescription)
        }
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
        func step(_ message: Data) async throws -> Data {
            try Self.tlv(in: try await pairStep(waiting.connection, FrameTypes.setupNext, message,
                                                by: min(deadline, .now.advanced(by: requestTimeout))), what: "pairing")
        }
        do {
            let (m3, srp) = try HAPPairing.setupM3(answering: waiting.m2, code: Self.padded(code), srpKey: Self.randomKey())
            try HAPPairing.checkSetupM4(try await step(m3), srp: srp)
            let identity = try HAPPairing.Identity(seed: Self.randomKey(), pairingID: UUID().uuidString.lowercased())
            let m6 = try await step(try HAPPairing.setupM5(sessionKey: srp.sessionKey, identity: identity, name: Self.clientName))
            let peer = try HAPPairing.setupPeer(answering: m6, sessionKey: srp.sessionKey)
            credentials.save(Self.credential(Stored(seed: identity.seed, id: identity.pairingID, tvKey: peer.publicKey,
                                                    tvId: peer.identifier)), for: host)
            await waiting.connection.close()
            return .paired(already: false)
        } catch {
            await waiting.connection.close()
            throw pairingError(error, codeSent: true)
        }
    }

    private func startPairing(until deadline: ContinuousClock.Instant) async throws -> PairStep {
        await disconnectPairing()
        if credentials.load(host) != nil {
            do {
                try await ensureConnected(by: min(readyDeadline(), deadline))
                return .paired(already: true)
            } catch let error as TVRemoteError {
                switch error {
                // Nothing there to pair with. A TV that answered and then hung up is there.
                case .noRemote: throw error
                case .unreachable where error != closedError: throw error
                // Any other: a TV that forgot Beaver may say so, or only fall silent, hang up or refuse the session. A new
                // pairing gets past all of them, and replaces the stored one only when it succeeds.
                default: break
                }
            }
        }
        // Its own budget: the attempt above may have spent the hold's.
        let ready = min(deadline, .now.advanced(by: timing.ready))
        let found = try await lookUp(by: ready)
        // ponytail: design §8 Apple TV 3 — `rpFl & 0x4` as "Allow Access lets no new remote in" is pyatv's guess from
        // scans; check on a TV with Allow Access set to Only People Sharing This Home.
        if let flags = found.flags, flags & 0x4 != 0 {
            throw TVRemoteError.refused(what: "pairing", text: "the Apple TV lets no new remote pair now: on the TV, set "
                                        + "Settings → AirPlay and HomeKit → Allow Access to Everyone on the Same Network")
        }
        let connection = try await connect(found, by: ready)
        var said = ""
        do {
            let reply = try await pairStep(connection, FrameTypes.setupStart, HAPPairing.setupM1, by: ready)
            // No code exists yet, so the TV's words can't carry one.
            said = Self.words(in: reply)
            let m2 = try Self.tlv(in: reply, what: "pairing", said: said)
            try HAPPairing.checkSetupM2(m2)
            pairing = (connection, m2)
            return .codeShown
        } catch {
            await connection.close()
            throw pairingError(error, codeSent: false, said: said)
        }
    }

    private func disconnectPairing() async {
        let waiting = pairing
        pairing = nil
        await waiting?.connection.close()
    }

    /// What a pairing step's failure tells the caller. `said`: the TV's words, before a code was sent only.
    private func pairingError(_ error: any Error, codeSent: Bool, said: String = "") -> any Error {
        switch error {
        case HAPPairing.Failure.wrongCode:
            TVRemoteError.wrongCode(host: host)
        case HAPPairing.Failure.backOff(let seconds):
            TVRemoteError.refused(what: "pairing", text: "after wrong codes the Apple TV takes no new pairing for \(seconds) "
                                  + "seconds; wait that long, then pair again")
        case HAPPairing.Failure.refused(let code):
            TVRemoteError.refused(what: "pairing", text: "the Apple TV answered with pairing error \(code)\(said); pair again")
        case is HAPPairing.Failure:
            TVRemoteError.refused(what: "pairing", text: "the Apple TV's answer didn't check out, so Beaver kept nothing; pair again")
        case CompanionConnection.Failure.timedOut:
            TVRemoteError.noAnswer(what: codeSent ? "the code" : "the pairing request")
        // Without a code sent, "pair again without one" would be the call just made.
        case CompanionConnection.Failure.closed where codeSent:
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
    /// The "TV" is a tvOS simulator on this Mac (D106): what it can't do, `simctl` can.
    private nonisolated var isSimulator: Bool { RemoteHost.simulatorUDID(host) != nil }
    private var notPaired: TVRemoteError { .notPaired(host: host, driver: Self.id) }

    private func readyDeadline() -> ContinuousClock.Instant { holdReady ?? ContinuousClock.now.advanced(by: timing.ready) }

    /// A verified session with the session brought up (wire notes §5, §6), by `deadline`.
    ///
    /// Nothing here removes the stored pairing, but for one that can't be read: until pair-verify is over, whoever
    /// answers at the address hasn't proven it is the TV, and the real one hangs up for no reason now and then (notes
    /// §8). Neither may cost a person a new code; a new pairing replaces the old one.
    private func ensureConnected(by deadline: ContinuousClock.Instant) async throws {
        if let link, await link.isOpen { return }
        link = nil
        guard let credential = credentials.load(host) else { throw notPaired }
        guard let stored = Self.stored(credential),
              let identity = try? HAPPairing.Identity(seed: stored.seed, pairingID: stored.id) else {
            credentials.remove(host)
            throw notPaired
        }
        let peer = HAPPairing.Peer(identifier: stored.tvId, publicKey: stored.tvKey)
        // ponytail: design §6.3 / §8 Apple TV 4 — a TV that forgot Beaver may hang up on Beaver's proof instead of
        // answering error 2; twice in a row is read as that. Check on a TV after Settings → Remotes and Devices → remove
        // Beaver.
        var hangUpsOnProof = 0
        for _ in 1...2 {
            guard ContinuousClock.now < deadline else { throw closedError }
            let connection = try await connect(try await lookUp(by: deadline), by: deadline)
            // Beaver's proof (M3) went out, and nothing the TV sealed came back yet.
            var proving = false
            do {
                try await verify(connection, identity: identity, peer: peer, proving: &proving, by: deadline)
                try await bringUp(connection, identity: identity, proving: &proving, by: deadline)
                link = connection
                return
            } catch {
                await connection.close()
                switch error {
                case CompanionConnection.Failure.closed: if proving { hangUpsOnProof += 1 }
                case let failure as CompanionConnection.Failure: throw lost(failure, what: "the connection")
                // This TV doesn't know this pairing, or isn't the TV it was made with.
                case HAPPairing.Failure.refused(code: 2), HAPPairing.Failure.otherTV, HAPPairing.Failure.notAuthentic: throw notPaired
                case HAPPairing.Failure.refused(let code): throw verifyRefused(code)
                case HAPPairing.Failure.backOff: throw verifyRefused(3)
                case is HAPPairing.Failure:
                    throw TVRemoteError.refused(what: "the connection", text: "the Apple TV's pair-verify answer is malformed")
                default: throw error
                }
            }
        }
        throw hangUpsOnProof == 2 ? notPaired : closedError
    }

    private func verifyRefused(_ code: Int) -> TVRemoteError {
        .refused(what: "the connection", text: "the Apple TV answered pair-verify with error \(code)")
    }

    private func lookUp(by deadline: ContinuousClock.Instant) async throws -> Service {
        let left = ContinuousClock.now.duration(to: deadline)
        guard left > .zero, let found = try await resolve(host, left) else { throw TVRemoteError.noRemote(host: host, driver: Self.id) }
        service = found
        return found
    }

    /// To the address asked for, on the port Bonjour gave: nothing the TV advertises is used as an address. A
    /// simulator's is this Mac's loopback (`Simulators.companion`).
    private func connect(_ found: Service, by deadline: ContinuousClock.Instant) async throws -> CompanionConnection {
        do {
            return try await CompanionConnection.open(host: found.address ?? host, port: found.port, by: deadline)
        } catch .timedOut {
            throw TVRemoteError.unreachable(host: host, reason: "it doesn't answer")
        } catch {
            throw lost(error, what: "the connection")
        }
    }

    private func verify(_ connection: CompanionConnection, identity: HAPPairing.Identity, peer: HAPPairing.Peer,
                        proving: inout Bool, by deadline: ContinuousClock.Instant) async throws {
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let m2 = try Self.tlv(in: try await pairStep(connection, FrameTypes.verifyStart, HAPPairing.verifyM1(ephemeral: ephemeral),
                                                     by: deadline), what: "the connection")
        let (m3, cipher) = try HAPPairing.verifyM3(answering: m2, ephemeral: ephemeral, identity: identity, peer: peer)
        await connection.expectSealed(with: cipher)
        proving = true
        let m4 = try await pairStep(connection, FrameTypes.verifyNext, m3, by: deadline)
        try HAPPairing.checkVerifyM4(try Self.tlv(in: m4, what: "the connection"))
        await connection.startSealing()
    }

    /// pyatv's order (`api` 135-159). Its `_systemInfo` values but `_i`, `_idsID` and `name`: the ones known to work.
    private func bringUp(_ connection: CompanionConnection, identity: HAPPairing.Identity, proving: inout Bool,
                         by deadline: ContinuousClock.Instant) async throws {
        let system = try await exchange(connection, "_systemInfo", [
            "_bf": 0, "_cf": 512, "_clFl": 128, "_i": .string(Self.clientID(identity)),
            "_idsID": .data(Data(identity.pairingID.utf8)), "_pubID": "FF:70:79:61:74:76", "_sf": 256, "_sv": "170.18",
            "model": "iPhone10,6", "name": .string(Self.clientName),
        ], by: deadline)
        proving = false
        // A version is digits and dots; anything else the TV says there isn't shown.
        osVersion = system["_osV"]?.string.flatMap { $0.count <= 20 && $0.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }) ? $0 : nil }
        // Beaver sends no touches, and keys, text and a launch go without the session: a TV that refuses either (the
        // tvOS 27 simulator refuses both, -6700 and -6712) still takes those. What needs the session says so itself.
        do {
            try await exchange(connection, "_touchStart", ["_height": 1000.0, "_tFl": 0, "_width": 1000.0], by: deadline)
        } catch TVRemoteError.refused {}
        do {
            try await exchange(connection, "_sessionStart", ["_srvT": "com.apple.tvremoteservices", "_sid": .int(.random(in: 1..<(1 << 31)))],
                               by: deadline)
        } catch TVRemoteError.refused {}
        // Older TVs answer it with an error or not at all, as in pyatv; tvOS 26 lists no apps without it.
        do {
            try await exchange(connection, "TVRCSessionStart", ["ProtocolVersionKey": "1.2"], by: min(deadline, .now.advanced(by: .seconds(2))))
        } catch is TVRemoteError {} catch CompanionConnection.Failure.timedOut {}
        // Only typing needs it, and `type` starts its own: a TV that refuses it here still takes keys.
        do { try await exchange(connection, "_tiStart", by: deadline) } catch is TVRemoteError {}
        try await connection.send(CompanionConnection.FrameType.encrypted, message("_interest", type: 1, ["_regEvents": ["_iMC"]]), by: deadline)
    }

    // MARK: - Messages

    private func message(_ name: String, type: Int64, _ content: OPACK.Value) -> OPACK.Value {
        lastXID = lastXID >= 0x7FFF_FFFF ? 1 : lastXID + 1
        return ["_i": .string(name), "_t": .int(type), "_c": content, "_x": .int(lastXID)]
    }

    /// A pairing frame and the TV's answer to it, matched by frame type as pyatv does: one with a `_pd`, or an error.
    private func pairStep(_ connection: CompanionConnection, _ type: UInt8, _ tlv: Data,
                          by deadline: ContinuousClock.Instant) async throws -> OPACK.Value {
        lastXID = lastXID >= 0x7FFF_FFFF ? 1 : lastXID + 1
        var pairs: [OPACK.Value.Pair] = [.init(key: "_pd", value: .data(tlv))]
        switch type {
        case FrameTypes.setupStart, FrameTypes.setupNext: pairs.append(.init(key: "_pwTy", value: 1))
        case FrameTypes.verifyStart: pairs.append(.init(key: "_auTy", value: 4))
        default: break
        }
        pairs.append(.init(key: "_x", value: .int(lastXID)))
        try await connection.send(type, .dictionary(pairs), by: deadline)
        let reply = type == FrameTypes.setupStart || type == FrameTypes.setupNext ? FrameTypes.setupNext : FrameTypes.verifyNext
        return try await connection.next(by: deadline) {
            $0.type == reply && ($0.message["_pd"]?.data != nil || Self.problem(in: $0.message) != nil)
        }.message
    }

    /// The `_pd` of a pairing answer; one with only an error is a refusal.
    private static func tlv(in reply: OPACK.Value, what: String, said: String = "") throws -> Data {
        guard let tlv = reply["_pd"]?.data else {
            throw TVRemoteError.refused(what: what, text: "the Apple TV answered with \(problem(in: reply) ?? "nothing")\(said)")
        }
        return tlv
    }

    /// A request and its reply's `_c`, within `requestTimeout`. Throws `CompanionConnection.Failure` as is (the caller
    /// decides what a hang-up means), and `.refused` for an error reply.
    @discardableResult
    private func exchange(_ connection: CompanionConnection, _ name: String, _ content: OPACK.Value = [:], what: String? = nil,
                          by deadline: ContinuousClock.Instant) async throws -> OPACK.Value {
        let deadline = min(deadline, .now.advanced(by: requestTimeout))
        let sent = message(name, type: 2, content)
        try await connection.send(CompanionConnection.FrameType.encrypted, sent, by: deadline)
        let reply = try await reply(to: sent, on: connection, by: deadline)
        if let problem = Self.problem(in: reply) { throw TVRemoteError.refused(what: what ?? name, text: problem) }
        return reply["_c"] ?? [:]
    }

    private func reply(to sent: OPACK.Value, on connection: CompanionConnection, by deadline: ContinuousClock.Instant) async throws -> OPACK.Value {
        let xid = sent["_x"]?.int
        return try await connection.next(by: deadline) {
            $0.type == CompanionConnection.FrameType.encrypted && $0.message["_x"]?.int == xid && $0.message["_t"]?.int == 3
        }.message
    }

    /// `acts`: the request does something on the TV, so once it was handed to a live connection, no reply that can be
    /// read is `.unconfirmed`. Nothing here sends a request twice.
    @discardableResult
    private func request(_ name: String, _ content: OPACK.Value = [:], what: String, acts: Bool = false) async throws -> OPACK.Value {
        let link = try await liveLink()
        do {
            return try await exchange(link, name, content, what: what, by: .now.advanced(by: requestTimeout))
        } catch {
            throw await gaveUp(error, what: what, acts: acts)
        }
    }

    /// What a failed exchange on the link tells the caller. A link that failed or fell silent is let go: a TV that lost
    /// power answers nothing on it ever, and comes back on another port.
    private func gaveUp(_ error: any Error, what: String, acts: Bool) async -> any Error {
        guard let failure = error as? CompanionConnection.Failure else { return error }
        if failure == .tooLong { return lost(failure, what: what) }
        let dead = link
        link = nil
        await dead?.close()
        return acts ? TVRemoteError.unconfirmed(what: what) : lost(failure, what: what)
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
        case .tooLarge(let limit): .refused(what: what, text: "the Apple TV sent a message over \(limit >> 10) KB, so Beaver closed the connection")
        case .tooLong: .unsupported(what: "The message for \(what) is over \(Self.frameLimit >> 10) KB, so nothing was sent", instead: "Send less at once")
        case .notAuthentic: .refused(what: what, text: "a message from the Apple TV failed its check, so Beaver closed the connection")
        case .closed: closedError
        case .unreachable(let reason): .unreachable(host: host, reason: reason)
        }
    }

    private static func randomKey() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

    // MARK: - Finding the TV

    /// Where the remote of `host` answers. A simulator's UDID is looked up among this Mac's processes (D106), a TV's
    /// address over Bonjour. One of this Mac's own addresses is refused: Bonjour finds a booted simulator there,
    /// whichever answers first, and the code would show on a simulator that may be someone else's.
    static func find(_ host: String, _ within: Duration) async throws(TVRemoteError) -> Service? {
        if let udid = RemoteHost.simulatorUDID(host) { return try Simulators.companion(udid) }
        guard !RemoteHost.isThisMac(host) else {
            throw .unsupported(what: "\(host) is this Mac, where an Apple TV is a tvOS simulator, and several can be booted",
                               instead: "Pass the simulator's UDID as host (`xcrun simctl list devices booted` lists them)")
        }
        return await bonjour(host, within)
    }

    // MARK: - Bonjour

    /// How long a lookup lasts at most: a TV that is there answers in milliseconds.
    static let lookupLimit = Duration.seconds(4)

    /// The Apple TV at `host` (an IP address or a host name) among the `_companion-link._tcp` services: each `AppleTV*`
    /// is resolved as it appears, and the first at that address ends the lookup. A booted tvOS simulator
    /// is one too, at this Mac's addresses, which is why `find` never browses for those.
    // ponytail: design §8 Apple TV 3 — whether a non-sandboxed Beaver needs `NSBonjourServices` to browse; check on a Mac
    // that never granted Local Network.
    static func bonjour(_ host: String, _ within: Duration) async -> Service? {
        enum Event { case seen(Set<NWBrowser.Result>), found(Service) }
        guard let wanted = RemoteHost.normalize(host) else { return nil }
        let deadline = ContinuousClock.now.advanced(by: min(within, lookupLimit))
        // Not a child task: `getaddrinfo` can't be stopped, and a TV found by name needn't wait for it.
        let resolving = Task { address(wanted) == nil ? await addresses(of: wanted, by: deadline) : [] }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_companion-link._tcp", domain: nil), using: .tcp)
        let (events, out) = AsyncStream.makeStream(of: Event.self)
        browser.browseResultsChangedHandler = { results, _ in out.yield(.seen(results)) }
        browser.start(queue: DispatchQueue(label: "AppleTVRemote.browse"))
        let timer = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            out.finish()
        }
        defer {
            browser.cancel()
            timer.cancel()
        }
        return await withTaskGroup(of: Void.self) { group in
            defer { group.cancelAll() }
            var asked: Set<NWEndpoint> = []
            for await event in events {
                switch event {
                case .found(let service): return service
                case .seen(let results):
                    for result in results {
                        guard case .bonjour(let record) = result.metadata, case .service = result.endpoint else { continue }
                        // Bonjour's keys ignore case.
                        let txt = Dictionary(record.dictionary.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
                        guard let model = txt["rpmd"], model.hasPrefix("AppleTV"), asked.insert(result.endpoint).inserted else { continue }
                        group.addTask {
                            guard let service = await service(result.endpoint, model: model, flags: txt["rpfl"], at: wanted,
                                                              resolving, by: deadline) else { return }
                            out.yield(.found(service))
                        }
                    }
                }
            }
            return nil
        }
    }

    /// Whether a service on `target` (the host name Bonjour gave), which has `addresses`, is the TV asked for: by name,
    /// or by address. `resolved`: the addresses of `wanted` when it is a name.
    // ponytail: a link-local IPv6 stays unsupported: `RemoteHost.normalize` drops its interface, without which nothing
    // can connect to it; keep the zone there if a tester ever has no other address.
    static func matches(_ wanted: String, resolved: [String] = [], target: String, addresses: [String]) -> Bool {
        let name = target.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if name == wanted || name == wanted + ".local" { return true }
        let mine = Set(([wanted] + resolved).compactMap(address))
        return addresses.contains { address($0).map(mine.contains) ?? false }
    }

    /// An address's bytes, however it is spelled; an IPv4 one mapped into IPv6 is the IPv4 one. Nil for a name.
    private static func address(_ text: String) -> Data? {
        if let v4 = IPv4Address(text) { return v4.rawValue }
        guard let v6 = IPv6Address(text) else { return nil }
        return v6.asIPv4?.rawValue ?? v6.rawValue
    }

    /// The service at `endpoint` when it is the TV at `wanted`.
    private static func service(_ endpoint: NWEndpoint, model: String, flags: String?, at wanted: String,
                                _ resolving: Task<[String], Never>, by deadline: ContinuousClock.Instant) async -> Service? {
        guard case .service(let name, let type, let domain, let interface) = endpoint else { return nil }
        let index = UInt32(interface?.index ?? 0)
        guard let target = await resolveService(name: name, type: type, domain: domain, interface: index, by: deadline) else { return nil }
        if !matches(wanted, target: target.host, addresses: []) {
            let resolved = await resolving.value
            guard await isAt(target.host, wanted, resolved, interface: index, by: deadline) else { return nil }
        }
        return Service(port: target.port, model: model, name: name,
                       flags: flags.flatMap { UInt64($0.lowercased().replacingOccurrences(of: "0x", with: ""), radix: 16) })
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

    /// Whether one of `target`'s addresses is `wanted`'s.
    private static func isAt(_ target: String, _ wanted: String, _ resolved: [String], interface: UInt32,
                             by deadline: ContinuousClock.Instant) async -> Bool {
        let protocols = DNSServiceProtocol(kDNSServiceProtocol_IPv4 | kDNSServiceProtocol_IPv6)
        return await Lookup<Bool>.run(by: deadline, isWanted: { matches(wanted, resolved: resolved, target: "", addresses: [$0]) }) { lookup, context in
            DNSServiceGetAddrInfo(&lookup.ref, 0, interface, protocols, target, { _, _, _, error, _, address, _, context in
                let lookup = Unmanaged<Lookup<Bool>>.fromOpaque(context!).takeUnretainedValue()
                guard error == kDNSServiceErr_NoError, let address, let text = AppleTVRemote.numeric(address), lookup.isWanted(text) else { return }
                lookup.finish(true)
            }, context)
        } ?? false
    }

    /// The addresses of a host name, by `deadline`; `getaddrinfo` itself may go on past it, on a thread of its own.
    private static func addresses(of name: String, by deadline: ContinuousClock.Instant) async -> [String] {
        let waiting = Mutex<CheckedContinuation<[String], Never>?>(nil)
        return await withCheckedContinuation { done in
            waiting.withLock { $0 = done }
            // A closure, not a local function: see `CompanionConnection.started`.
            let finish: @Sendable ([String]) -> Void = { found in waiting.withLock { $0.take() }?.resume(returning: found) }
            DispatchQueue.global().async {
                var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
                hints.ai_socktype = SOCK_STREAM
                guard getaddrinfo(name, nil, &hints, &list) == 0 else { return finish([]) }
                defer { freeaddrinfo(list) }
                finish(sequence(first: list, next: { $0?.pointee.ai_next }).compactMap { $0?.pointee.ai_addr }.compactMap { numeric($0) })
            }
            Task {
                try? await Task.sleep(until: deadline, clock: .continuous)
                finish([])
            }
        }
    }

    private static func numeric(_ address: UnsafePointer<sockaddr>) -> String? {
        var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let length = socklen_t(address.pointee.sa_family == AF_INET6 ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)
        guard getnameinfo(address, length, &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

/// One DNS-SD query, answered or abandoned at a deadline. Everything about it runs on its own serial queue, so the
/// callback, the deadline and the deallocation never race.
private final class Lookup<T: Sendable>: @unchecked Sendable {
    var ref: DNSServiceRef?
    var cancelled = false
    let isWanted: @Sendable (String) -> Bool
    private let queue = DispatchQueue(label: "AppleTVRemote.lookup")
    private var continuation: CheckedContinuation<T?, Never>?

    private init(_ isWanted: @escaping @Sendable (String) -> Bool) { self.isWanted = isWanted }

    static func run(by deadline: ContinuousClock.Instant, isWanted: @escaping @Sendable (String) -> Bool = { _ in false },
                    start: @escaping @Sendable (Lookup, UnsafeMutableRawPointer) -> DNSServiceErrorType) async -> T? {
        let lookup = Lookup(isWanted)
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
    /// Apple TV, tvOS (D104 §6), and a tvOS simulator on this Mac (D106). `resolve` finds the TV's Companion port:
    /// tests point it at a fake TV.
    static func appleTV(resolve: @escaping AppleTVRemote.Resolve = AppleTVRemote.find,
                        requestTimeout: Duration = .seconds(10)) -> RemoteDriver {
        RemoteDriver(
            id: "appletv", name: "Apple TV", platforms: ["tvos"], pairing: .code,
            capabilities: [.keys, .text, .apps, .power, .hold],
            keys: [.up, .down, .left, .right, .ok, .back, .home, .play, .pause, .rewind, .fastForward,
                   .volumeUp, .volumeDown, .channelUp, .channelDown],
            knowsForegroundApp: false, hasEnter: false, unheldKeys: [.play, .pause, .rewind, .fastForward], drivesSimulators: true,
            hasOwnWake: true, quietCheckConnects: true, drivesItsScreen: true,
            texts: Texts(noRemote: "no Apple TV advertises its remote there (Bonjour _companion-link._tcp)",
                         check: "that the Apple TV is awake and on this Mac's network, and that Beaver may use the local network "
                             + "(System Settings → Privacy & Security → Local Network)",
                         pairHow: "the Apple TV shows a 4-digit code for about 30 seconds, which a person reads",
                         accept: "type the code the Apple TV shows",
                         pairingLine: "Type the code the Apple TV shows (it stays about 30 s)"),
            make: { host, keys, timing in
                AppleTVRemote(host: host, keys: keys, resolve: resolve, timing: timing, requestTimeout: requestTimeout)
            })
    }
}
