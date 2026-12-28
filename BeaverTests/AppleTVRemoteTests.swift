//
//  AppleTVRemoteTests.swift
//  BeaverTests
//
//  D104 §6: Beaver drives an Apple TV over the Companion link, against `FakeAppleTV`: an `NWListener` on 127.0.0.1
//  that answers pair-setup and pair-verify from the TV's side (`TVSetup` / `TVVerify`, checked against pyatv's
//  vectors in CompanionCodecTests), then the encrypted session. Nothing here browses Bonjour: the fake's `resolve`
//  stands in for the lookup.
//

import CryptoKit
import Foundation
import Network
import Synchronization
import Testing
@testable import BeaverCore

// Pairing runs SRP on both sides (about a second of CPU each in a debug build): one test at a time keeps the timing
// tests elsewhere honest.
@Suite("Apple TV remote", .serialized)
struct AppleTVRemoteTests {
    fileprivate static let host = AppleTVSetup.host

    fileprivate static func error(_ body: () async throws -> Void) async -> (any Error)? {
        do { try await body(); return nil } catch { return error }
    }

    fileprivate static func text(_ error: (any Error)?) -> String { (error as? LocalizedError)?.errorDescription ?? "\(String(describing: error))" }

    /// Deadlines around SRP, a second of CPU a side in a debug build: they only have to end one day.
    fileprivate static var soon: ContinuousClock.Instant { .now.advanced(by: .seconds(30)) }

    // MARK: - Pairing

    @Test("Pairing takes two calls on one socket; the credential holds what the TV exchanged; the code is in no error; \"0427\" sent as 427 pairs")
    func pairInTwoCalls() async throws {
        let setup = try await AppleTVSetup.start(paired: false)
        defer { setup.stop() }
        let remote = setup.remote()
        #expect(try await remote.pair(code: nil, until: Self.soon) == .codeShown)
        #expect(setup.tv.setupStarts == 1)
        #expect(setup.keys.load(Self.host) == nil)
        #expect(try await remote.pair(code: "427", until: Self.soon) == .paired(already: false))
        #expect(setup.tv.connectionCount == 1)

        let stored = try #require(setup.keys.load(Self.host).flatMap(AppleTVRemote.stored))
        #expect(setup.keys.load(Self.host)?.driver == "appletv")
        #expect(stored.tvKey == FakeAppleTV.identity.publicKey)
        #expect(stored.tvId == FakeAppleTV.tvID)
        let mine = try HAPPairing.Identity(seed: stored.seed, pairingID: stored.id)
        #expect(setup.tv.clients == [HAPPairing.Peer(identifier: Data(stored.id.utf8), publicKey: mine.publicKey)])

        // Paired already: a new pairing only verifies, and the TV shows no code.
        #expect(try await remote.pair(code: nil, until: Self.soon) == .paired(already: true))
        #expect(setup.tv.setupStarts == 1)
        await remote.disconnect()
    }

    @Test("Only short digits are padded")
    func codesArePadded() {
        #expect(["7", "427", "0427", "12345", "ab", ""].map(AppleTVRemote.padded) == ["0007", "0427", "0427", "12345", "ab", "0000"])
    }

    @Test("A wrong code is wrongCode and ends the pairing, whatever the TV's words echo; a back-off names its seconds")
    func wrongCode() async throws {
        let setup = try await AppleTVSetup.start(paired: false)
        defer { setup.stop() }
        let remote = setup.remote()
        setup.tv.update { $0.echoInSetupM3 = "9876" }
        #expect(try await remote.pair(code: nil, until: Self.soon) == .codeShown)
        let wrong = await Self.error { _ = try await remote.pair(code: "9876", until: Self.soon) }
        #expect(wrong as? TVRemoteError == .wrongCode(host: Self.host))
        #expect(!Self.text(wrong).contains("9876") && !String(describing: wrong).contains("9876"))
        #expect(setup.keys.load(Self.host) == nil)
        // The attempt used the pairing up: the right code now finds nothing waiting.
        await #expect(throws: TVRemoteError.noPairingWaiting(host: Self.host)) { _ = try await remote.pair(code: "0427", until: Self.soon) }

        setup.tv.update { $0.backOff = 64 }
        let backOff = await Self.error { _ = try await remote.pair(code: nil, until: Self.soon) }
        guard case .refused(_, let why)? = backOff as? TVRemoteError else { Issue.record("\(String(describing: backOff))"); return }
        #expect(why.contains("64 seconds"))
        await #expect(throws: TVRemoteError.noPairingWaiting(host: Self.host)) { _ = try await remote.pair(code: "0427", until: Self.soon) }
    }

    @Test("A TV whose own proof doesn't check out gets no M5, and nothing is stored")
    func badProofInM4() async throws {
        let setup = try await AppleTVSetup.start(paired: false)
        defer { setup.stop() }
        setup.tv.update { $0.badProof = true }
        let remote = setup.remote()
        #expect(try await remote.pair(code: nil, until: Self.soon) == .codeShown)
        let refused = await Self.error { _ = try await remote.pair(code: "0427", until: Self.soon) }
        guard case .refused("pairing", let why)? = refused as? TVRemoteError else { Issue.record("\(String(describing: refused))"); return }
        #expect(why.contains("didn't check out"))
        try await waitFor { setup.tv.closedCount == 1 }
        #expect(setup.tv.setupM5s == 0)
        #expect(setup.keys.load(Self.host) == nil)
    }

    @Test("A code after the TV hung up finds no pairing waiting; one the TV never answers is noAnswer about the code")
    func codeAfterTheSocketClosed() async throws {
        let setup = try await AppleTVSetup.start(paired: false)
        defer { setup.stop() }
        setup.tv.update { $0.hangUpAfterSetupStart = true }
        let remote = setup.remote()
        #expect(try await remote.pair(code: nil, until: Self.soon) == .codeShown)
        try await waitFor { setup.tv.closedCount == 1 }
        // For the close to reach the remote: without it the outcome is the same, at the price of an SRP run.
        try await Task.sleep(for: .milliseconds(100))
        await #expect(throws: TVRemoteError.noPairingWaiting(host: Self.host)) { _ = try await remote.pair(code: "0427", until: Self.soon) }
        // A remote that never started a pairing has nothing waiting either.
        await #expect(throws: TVRemoteError.noPairingWaiting(host: Self.host)) {
            _ = try await setup.remote().pair(code: "0427", until: Self.soon)
        }

        setup.tv.update { $0.hangUpAfterSetupStart = false; $0.silentM3 = true }
        let patient = setup.remote(requestTimeout: .seconds(2))
        #expect(try await patient.pair(code: nil, until: Self.soon) == .codeShown)
        await #expect(throws: TVRemoteError.noAnswer(what: "the code")) { _ = try await patient.pair(code: "0427", until: Self.soon) }
    }

    @Test("A TV that lets no new remote in (rpFl & 0x4) is refused before M1")
    func pairingDisabledOnTheTV() async throws {
        let setup = try await AppleTVSetup.start(paired: false)
        defer { setup.stop() }
        setup.tv.update { $0.flags = 0x36786 }
        let refused = await Self.error { _ = try await setup.remote().pair(code: nil, until: Self.soon) }
        guard case .refused(_, let why)? = refused as? TVRemoteError else { Issue.record("\(String(describing: refused))"); return }
        #expect(why.contains("Allow Access"))
        #expect(setup.tv.connectionCount == 0)
    }

    @Test("Through the registry, Cancel lets go of the pairing socket: the TV sees it close, and a code finds nothing")
    func cancelPairingClosesTheSocket() async throws {
        let setup = try await AppleTVSetup.start(paired: false)
        defer { setup.stop() }
        let remotes = setup.remotes()
        guard case .codeNeeded(let shown) = try await remotes.pair(Self.host, timeout: .seconds(30)) else {
            Issue.record("expected codeNeeded"); return
        }
        #expect(shown.driver == "appletv")
        await remotes.cancelPairing(Self.host)
        try await waitFor { setup.tv.closedCount == 1 }
        await #expect(throws: TVRemoteError.noPairingWaiting(host: Self.host)) {
            _ = try await remotes.pair(Self.host, code: "0427", timeout: .seconds(30))
        }
    }

    @Test("A stored pairing the TV verifies and then falls silent or hangs up on doesn't block a new one, which replaces it",
          arguments: [false, true])
    func aSilentTVCanBePairedAgain(hangsUp: Bool) async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let old = setup.keys.load(Self.host)
        setup.tv.update { if hangsUp { $0.drops = ["_systemInfo"] } else { $0.silent = ["_systemInfo"] } }
        let remote = setup.remote(ready: .seconds(2))
        #expect(try await remote.pair(code: nil, until: Self.soon) == .codeShown)
        // A hang-up is tried once more before the pairing is given up on.
        #expect(setup.tv.verifies == (hangsUp ? 2 : 1))
        #expect(setup.keys.load(Self.host) == old)
        #expect(try await remote.pair(code: "0427", until: Self.soon) == .paired(already: false))
        #expect(setup.keys.load(Self.host) != old)
        setup.tv.update { $0.silent = []; $0.drops = [] }
        try await setup.remote().press(.ok)
        #expect(setup.keys.load(Self.host) != old)
    }

    // MARK: - Verify and the session

    @Test("Every connection verifies and brings the session up in pyatv's order, then the command")
    func verifyEveryConnection() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote()
        try await remote.press(.ok)
        await remote.disconnect()
        try await remote.press(.ok)
        #expect(setup.tv.verifies == 2)
        let bringUp = ["_systemInfo", "_touchStart", "_sessionStart", "TVRCSessionStart", "_tiStart", "_interest", "_hidC", "_hidC"]
        #expect(setup.tv.received.map(\.name) == bringUp + bringUp)
        let ids = setup.tv.received.filter { $0.name == "_systemInfo" }.compactMap { $0.content["_i"]?.string }
        #expect(ids.count == 2 && ids[0] == ids[1])
        #expect(ids.allSatisfy { $0.count == 12 && $0.allSatisfy(\.isHexDigit) && $0 != "cafecafecafe" })
        #expect(setup.tv.received.first?.content["name"] == "Beaver")
        #expect(setup.tv.received.first { $0.name == "TVRCSessionStart" }?.content["ProtocolVersionKey"] == "1.2")
        #expect(setup.tv.received.first { $0.name == "_interest" }?.type == 1)
        let info = try await remote.info()
        #expect(info == RemoteInfo(driver: "appletv", host: Self.host, model: "Apple TV 4K (3rd generation)", osVersion: "26.5.0"))
        await remote.disconnect()
    }

    @Test("A TV that no longer knows the pairing (error 2 in M2 or M4, another identifier or key) is notPaired; the stored one stays")
    func forgottenPairingIsNotPaired() async throws {
        let cases: [(String, @Sendable (inout FakeAppleTV.Script) -> Void)] = [
            ("error 2 in M2", { $0.verifyError = 2 }),
            ("an unknown client in M4", { $0.forgetsClients = true }),
            ("another TV identifier", { $0.tvID = Data("00000000-0000-0000-0000-000000000000".utf8) }),
            ("the right identifier, another key", { $0.otherKey = true }),
        ]
        for (name, change) in cases {
            let setup = try await AppleTVSetup.start()
            defer { setup.stop() }
            setup.tv.update(change)
            await #expect(throws: TVRemoteError.notPaired(host: Self.host, driver: "appletv"), "\(name)") {
                try await setup.remote().press(.ok)
            }
            #expect(setup.tv.verifies == 1, "\(name)")
            #expect(setup.keys.load(Self.host) != nil, "\(name)")
        }
        // A credential that doesn't decode is no pairing either, and is dropped.
        let keys = MemoryRemoteKeyStore()
        keys.save(RemoteCredential(driver: "appletv", clientKey: "{\"seed\":1}", certSHA256: nil), for: Self.host)
        let remote = AppleTVRemote(host: Self.host, keys: keys, resolve: { _, _ in nil }, timing: AppleTVSetup.timing())
        await #expect(throws: TVRemoteError.notPaired(host: Self.host, driver: "appletv")) { try await remote.press(.ok) }
        #expect(keys.load(Self.host) == nil)
    }

    @Test("Another pair-verify error is refused, with its number; the stored pairing stays")
    func busyTVIsRefused() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        for code in [UInt8(7), 3, 6] {
            setup.tv.update { $0.verifyError = code }
            await #expect(throws: TVRemoteError.refused(what: "the connection", text: "the Apple TV answered pair-verify with error \(code)")) {
                try await setup.remote().press(.ok)
            }
        }
        #expect(setup.keys.load(Self.host) != nil)
    }

    @Test("A TV that hangs up is tried once more; twice on Beaver's proof is notPaired, anywhere else a closed connection; the pairing stays")
    func hangUpsAreTriedOnceMore() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        setup.tv.update { $0.closesAfterVerify = 1 }
        try await setup.remote().press(.home)
        #expect(setup.tv.verifies == 2)
        #expect(setup.tv.received.filter { $0.name == "_hidC" }.map { $0.content["_hidC"] } == [7, 7])

        let closed = TVRemoteError.unreachable(host: Self.host, reason: "the Apple TV closed the connection")
        let notPaired = TVRemoteError.notPaired(host: Self.host, driver: "appletv")
        let cases: [(String, @Sendable (inout FakeAppleTV.Script) -> Void, TVRemoteError)] = [
            ("on the proof, twice", { $0.closesAfterVerify = 2 }, notPaired),
            ("before M2, twice", { $0.closesBeforeM2 = 2 }, closed),
            ("before M2, then on the proof", { $0.closesBeforeM2 = 1; $0.closesAfterVerify = 1 }, closed),
            ("after a good _systemInfo", { $0.drops = ["_touchStart"] }, closed),
        ]
        for (name, change, expected) in cases {
            let before = setup.tv.verifies
            setup.tv.update { $0 = FakeAppleTV.Script(); change(&$0) }
            await #expect(throws: expected, "\(name)") { try await setup.remote().press(.home) }
            #expect(setup.tv.verifies == before + 2, "\(name)")
            #expect(setup.keys.load(Self.host) != nil, "\(name)")
        }
    }

    @Test("A frame planted in the clear before M4 is not taken for the next request's reply")
    func plantedFramesAreDropped() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        setup.tv.update { $0.plantsReply = true }
        let remote = setup.remote()
        try await remote.press(.ok)
        #expect(try await remote.info().osVersion == "26.5.0")
        await remote.disconnect()
    }

    @Test("A sealed event in the same write as M4 is decrypted, and the frames after it still check out")
    func anEventOnTheHeelsOfM4() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        setup.tv.update { $0.eventWithM4 = true }
        let remote = setup.remote()
        try await remote.press(.ok)
        #expect(setup.tv.verifies == 1)
        await remote.disconnect()
    }

    @Test("A frame that isn't sealed ends a verified connection")
    func unsealedFramesEndTheConnection() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        setup.tv.update { $0.unsealed = ["FetchLaunchableApplicationsEvent"] }
        let remote = setup.remote()
        let refused = await Self.error { _ = try await remote.apps() }
        guard case .refused(_, let why)? = refused as? TVRemoteError else { Issue.record("\(String(describing: refused))"); return }
        #expect(why.contains("failed its check"))
        try await waitFor { setup.tv.closedCount == 1 }
    }

    @Test("A reply with any of _em, _ec, _ed is an error; the TV's own words aren't quoted")
    func repliesWithEmEcEdAreErrors() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote()
        let replies: [OPACK.Value] = [["_em": "No request handler TVWORDS"], ["_ec": 58822], ["_ed": "TVWORDSDomain"]]
        for reply in replies {
            setup.tv.update { $0.errors["_launchApp"] = reply }
            let refused = await Self.error { try await remote.launch("com.netflix.Netflix") }
            guard case .refused(let what, _)? = refused as? TVRemoteError else { Issue.record("\(reply): \(String(describing: refused))"); continue }
            #expect(what == "the launch of com.netflix.Netflix")
            #expect(!Self.text(refused).contains("TVWORDS"))
            #expect(Self.text(refused).hasSuffix("Open the app with the TV's own remote; if it doesn't open there either, reinstall it."))
        }
        await remote.disconnect()
    }

    // MARK: - Keys, apps, text

    @Test("Each key's HID code down then up; PLAY, PAUSE, REWIND and FASTFORWARD as media commands; no other keys")
    func keys() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote()
        let hid: [(RemoteKey, Int64)] = [(.up, 1), (.down, 2), (.left, 3), (.right, 4), (.back, 5), (.ok, 6), (.home, 7),
                                         (.volumeUp, 8), (.volumeDown, 9), (.channelUp, 15), (.channelDown, 16)]
        for (key, code) in hid {
            try await remote.press(key)
            let sent = setup.tv.received.suffix(2)
            #expect(sent.map(\.name) == ["_hidC", "_hidC"], "\(key)")
            #expect(sent.map { $0.content["_hBtS"] } == [1, 2], "\(key)")
            #expect(sent.map { $0.content["_hidC"]?.int } == [code, code], "\(key)")
        }
        let media: [(RemoteKey, OPACK.Value)] = [(.play, ["_mcc": 1]), (.pause, ["_mcc": 2]), (.rewind, ["_mcc": 7, "_skpS": -10.0]),
                                                 (.fastForward, ["_mcc": 7, "_skpS": 10.0])]
        for (key, command) in media {
            try await remote.press(key)
            #expect(setup.tv.received.last?.name == "_mcc", "\(key)")
            #expect(setup.tv.received.last?.content == command, "\(key)")
        }
        #expect(remote.keys.count == 15)
        #expect(remote.keys == RemoteDriver.appleTV().keys)
        for absent: RemoteKey in [.red, .menu, .exit, .digit0, .digit9, .mute, .stop, .info, .input] { #expect(!remote.keys.contains(absent)) }
        await remote.disconnect()
    }

    @Test("Power off is the Sleep command's release alone; INPUT is no key of an Apple TV's")
    func powerOff() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote()
        #expect(try await remote.powerOff())
        let sent = setup.tv.received.filter { $0.name == "_hidC" }
        #expect(sent.map(\.content) == [["_hBtS": 2, "_hidC": 12]])
        let input = await Self.error { try await remote.press(.input) }
        guard case .unsupported? = input as? TVRemoteError else { Issue.record("\(Self.text(input))"); return }
        #expect(setup.tv.received.filter { $0.name == "_hidC" }.count == 1)
        await remote.disconnect()
    }

    @Test("Apps sorted by title; launch sends _launchApp; _ec 4 is refused; no close, no foreground app, no screenshot")
    func apps() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote()
        #expect(try await remote.apps() == [RemoteApp(id: "com.apple.TVWatchList", title: "Apple TV"),
                                           RemoteApp(id: "com.example.beaver", title: "Árbol"),
                                           RemoteApp(id: "com.netflix.Netflix", title: "Netflix")])
        try await remote.launch("com.netflix.Netflix")
        #expect(setup.tv.received.last?.name == "_launchApp")
        #expect(setup.tv.received.last?.content == ["_bundleID": "com.netflix.Netflix"])

        setup.tv.update { $0.errors["_launchApp"] = ["_ec": 4, "_ed": "FBSOpenApplicationServiceErrorDomain"] }
        let refused = await Self.error { try await remote.launch("com.nope") }
        guard case .refused(_, let why)? = refused as? TVRemoteError else { Issue.record("\(String(describing: refused))"); return }
        #expect(why.contains("4"))

        let close = await Self.error { try await remote.close("com.netflix.Netflix") }
        #expect(Self.text(close).contains("HOME") && Self.text(close).contains("devicectl"))
        guard case .unsupported? = close as? TVRemoteError else { Issue.record("close: \(String(describing: close))"); return }
        #expect(try await remote.foregroundApp() == nil)
        let shot = await Self.error { _ = try await remote.screenshot() }
        guard case .unsupported? = shot as? TVRemoteError else { Issue.record("screenshot: \(String(describing: shot))"); return }
        await remote.disconnect()
    }

    @Test("Text: no focused field is refused; replace clears then inserts; no Enter; the text is in no error")
    func text() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote()
        let secret = "pässwörd 🎉"
        // Nothing to stop: some TVs say so.
        setup.tv.update { $0.errors["_tiStop"] = ["_ec": 4] }

        setup.tv.update { $0.focused = false }
        let unfocused = await Self.error { try await remote.type(secret, replace: false) }
        #expect(unfocused as? TVRemoteError == .refused(what: "the text", text: "no text field has focus on the Apple TV: focus one first"))
        #expect(setup.tv.received.suffix(2).map(\.name) == ["_tiStop", "_tiStart"])

        setup.tv.update { $0.focused = true }
        // Events get no reply: wait until the fake read them.
        try await remote.type(secret, replace: true)
        try await waitFor { setup.tv.textOperations.count == 2 }
        #expect(setup.tv.received.suffix(2).map(\.name) == ["_tiC", "_tiC"])
        #expect(setup.tv.textOperations == [.clear, .insert(secret)])
        #expect(setup.tv.received.suffix(2).allSatisfy { $0.type == 1 && $0.content["_tiV"] == 1 })
        try await remote.type("more", replace: false)
        try await waitFor { setup.tv.textOperations.count == 3 }
        #expect(setup.tv.textOperations.last == .insert("more"))
        #expect(setup.tv.received.last?.name == "_tiC" && setup.tv.received.dropLast().last?.name == "_tiStart")

        let enter = await Self.error { try await remote.enter() }
        guard case .unsupported? = enter as? TVRemoteError else { Issue.record("enter: \(String(describing: enter))"); return }

        // A TV that echoes the typed text in its errors: nothing thrown afterwards on this connection quotes it.
        setup.tv.update { $0.echoTypedText = true }
        try await remote.type(secret, replace: false)
        try await waitFor { setup.tv.textOperations.count == 4 }
        for later in [await Self.error { try await remote.type(secret, replace: true) },
                      await Self.error { try await remote.press(.ok) },
                      await Self.error { _ = try await remote.apps() }] {
            #expect(later != nil)
            #expect(!Self.text(later).contains(secret) && !String(describing: later).contains(secret))
        }
        await remote.disconnect()
    }

    // MARK: - Sent, and not confirmed

    @Test("A cancelled key still sends its up: the TV isn't left holding it")
    func aCancelledKeyIsReleased() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote()
        setup.tv.update { $0.silent = ["_hidC"] }
        let press = Task { try await remote.press(.ok) }
        try await waitFor { setup.tv.received.last?.name == "_hidC" }
        press.cancel()
        _ = await press.result
        try await waitFor { setup.tv.received.filter { $0.name == "_hidC" }.map { $0.content["_hBtS"] } == [1, 2] }
        await remote.disconnect()
    }

    @Test("Nothing advertises an Apple TV remote there: the probe is noRemote, and nothing is sent")
    func noAppleTVThere() async throws {
        let remote = AppleTVRemote(host: Self.host, keys: MemoryRemoteKeyStore(), resolve: { _, _ in nil }, timing: AppleTVSetup.timing())
        #expect(await remote.probe() == .noRemote(host: Self.host, driver: "appletv"))
        await #expect(throws: TVRemoteError.noRemote(host: Self.host, driver: "appletv")) {
            _ = try await remote.pair(code: nil, until: .now.advanced(by: .seconds(2)))
        }
        #expect(TVRemoteError.noRemote(host: Self.host, driver: "appletv").localizedDescription.contains("_companion-link._tcp"))
    }

    @Test("The TV asked for is matched by its Bonjour name or by an address, however that is spelled")
    func matchingAService() {
        func matches(_ wanted: String, resolved: [String] = [], _ addresses: [String]) -> Bool {
            AppleTVRemote.matches(wanted, resolved: resolved, target: "Living-Room.local.", addresses: addresses)
        }
        #expect(matches("living-room", []))
        #expect(matches("living-room.local", []))
        #expect(!matches("living", ["192.168.1.80"]))
        #expect(matches("192.168.1.80", ["fd00::1", "192.168.1.80"]))
        #expect(!matches("192.168.1.8", ["192.168.1.80"]))
        #expect(matches("fd00:0:0:0:0:0:0:1", ["fd00::1"]))
        #expect(matches("fd00::1", ["fd00:0000::0001"]))
        #expect(matches("192.168.1.80", ["::ffff:192.168.1.80"]))
        #expect(!matches("fd00::2", ["fd00::1"]))
        #expect(!matches("192.168.1.80", []))
        // Another name for the TV, by what it resolves to.
        #expect(matches("tv.example.com", resolved: ["10.0.0.7"], ["10.0.0.7"]))
        #expect(!matches("tv.example.com", resolved: [], ["10.0.0.7"]))
    }

    @Test("The strip shows for a tvOS app's session")
    func stripShowsForAppleTV() {
        #expect(RemoteStrip.isShown(enabled: true, isLive: true, platform: "tvOS", host: "192.168.1.80"))
        #expect(RemoteDriver.forPlatform("TVOS")?.id == "appletv")
        #expect(RemoteDriver.all.map(\.id).last == "appletv")
    }

    // MARK: - Through the tools

    @Test("Through the tools: pair in two calls, status, press, type (never shown), launch, close's and screenshot's instead")
    func throughTheTools() async throws {
        let setup = try await AppleTVSetup.start(paired: false)
        defer { setup.stop() }
        // The TV's identifier is opaque: bytes that are no text pair, are stored and verify.
        setup.tv.update { $0.tvID = Data([0xFF, 0xFE, 0x00, 0xC3]) }
        let store = try LogStore(source: .inMemory)
        let server = setup.server(store)
        func call(_ tool: String, _ arguments: JSON) async throws -> JSON { try await Self.call(server, tool, arguments) }
        func text(_ result: JSON) -> String { Self.text(result) }
        let host: JSON = .string(Self.host)

        let shown = try await call("remote_pair", ["host": host])
        #expect(shown["isError"] == false, "\(text(shown))")
        #expect(shown["structuredContent"]?["outcome"] == "codeNeeded")
        #expect(shown["structuredContent"]?["driver"] == "appletv")
        #expect(text(shown).contains("for about 30 seconds"), "\(text(shown))")
        let paired = try await call("remote_pair", ["host": host, "code": "0427", "driver": "appletv"])
        #expect(paired["isError"] == false, "\(text(paired))")
        #expect(paired["structuredContent"]?["outcome"] == "paired")
        #expect(text(paired).contains("Apple TV 4K (3rd generation) at \(Self.host)"))
        #expect(!paired.text.contains("0427"))

        let status = try await call("remote_status", ["host": host])
        #expect(status["isError"] == false, "\(text(status))")
        #expect(status["structuredContent"]?["capabilities"] == ["keys", "text", "apps", "power", "hold"])
        #expect(status["structuredContent"]?["foregroundApp"] == .null)

        let pressed = try await call("remote_press", ["host": host, "keys": ["OK", "BACK"]])
        #expect(pressed["isError"] == false, "\(text(pressed))")
        #expect(setup.tv.received.filter { $0.name == "_hidC" }.suffix(4).map { $0.content["_hidC"]?.int } == [6, 6, 5, 5])

        let secret = "s3cret-tools"
        let typed = try await call("remote_type", ["host": host, "text": .string(secret), "replace": true])
        #expect(typed["isError"] == false, "\(text(typed))")
        try await waitFor { setup.tv.textOperations.count == 2 }
        #expect(setup.tv.textOperations == [.clear, .insert(secret)])
        setup.tv.update { $0.focused = false }
        let unfocused = try await call("remote_type", ["host": host, "text": .string(secret)])
        #expect(unfocused["isError"] == true)
        #expect(text(unfocused).contains("no text field has focus"))
        for result in [typed, unfocused] { #expect(!result.text.contains(secret)) }
        for row in try await store.agentActivity() {
            #expect(!row.summary.contains(secret) && !row.summary.contains("0427"))
            #expect(!(row.error ?? "").contains(secret))
        }

        let launched = try await call("remote_app", ["host": host, "action": "launch", "appId": "com.netflix.Netflix"])
        #expect(launched["isError"] == false, "\(text(launched))")
        // Companion names no foreground app: nothing suggests checking it.
        #expect(!text(launched).contains("foregroundApp"), "\(text(launched))")
        let closed = try await call("remote_app", ["host": host, "action": "close", "appId": "com.netflix.Netflix"])
        #expect(closed["isError"] == true)
        #expect(text(closed).contains("HOME") && text(closed).contains("devicectl"))
        let shot = try await call("remote_screenshot", ["host": host])
        #expect(shot["isError"] == true)
        #expect(text(shot).contains("devicectl"))
        await setup.disconnectAll()
    }

    fileprivate static func call(_ server: MCPServer, _ tool: String, _ arguments: JSON) async throws -> JSON {
        let body = JSON.object(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                "params": ["name": .string(tool), "arguments": arguments]]).data()
        let data = try #require(await server.handle(body, client: "claude-code/2.1", protocolVersion: "2025-06-18"))
        return try #require(try JSON.parse(data)["result"])
    }

    fileprivate static func text(_ result: JSON) -> String { result["content"]?.array?.first?["text"]?.string ?? "" }

    @Test("remote_status asks the TV: one that is gone isn't reachable, one that forgot Beaver isn't paired")
    func statusAsksTheTV() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let server = setup.server(try LogStore(source: .inMemory))
        @Sendable func status() async throws -> JSON? { try await Self.call(server, "remote_status", ["host": .string(Self.host)])["structuredContent"] }
        #expect(try await status()?["osVersion"] == "26.5.0")
        await setup.disconnectAll()
        setup.tv.update { $0.verifyError = 2 }
        let forgotten = try await status()
        #expect(forgotten?["paired"] == false && forgotten?["reachable"] == true)
        #expect(setup.keys.load(Self.host) != nil)

        setup.tv.update { $0.verifyError = nil }
        #expect(try await status()?["paired"] == true)
        setup.stop()
        try await waitFor { (try? await status())??["reachable"] == false }
        #expect(try await status()?["paired"] == true)
    }
}

// Each of these waits out a timeout and none runs SRP: side by side they take one wait, not the sum.
@Suite("Apple TV remote: what the TV doesn't answer")
struct AppleTVRemoteWaitTests {
    @Test("A pairing that can't start says what happened: hung up, silent, refused with the TV's words (cut), too long a frame")
    func pairingThatCantStart() async throws {
        let long = String(repeating: "w", count: 300)
        let cases: [(FakeAppleTV.SetupStart, @Sendable (TVRemoteError) -> Bool)] = [
            (.hangsUp, { if case .unreachable(_, let why) = $0 { why.contains("closed the connection") } else { false } }),
            (.silent, { $0 == .noAnswer(what: "the pairing request") }),
            (.refuses(["_em": .string("No PIN\n" + long), "_ec": 58822]), {
                guard case .refused("pairing", let why) = $0 else { return false }
                return why.contains("58822") && why.contains("(the TV said: No PIN www") && why.count < 250
            }),
            (.oversized, { if case .refused(_, let why) = $0 { why.contains("over 64 KB") } else { false } }),
        ]
        for (start, isRight) in cases {
            let setup = try await AppleTVSetup.start(paired: false)
            defer { setup.stop() }
            setup.tv.update { $0.setupStart = start }
            let began = ContinuousClock.now
            let error = await AppleTVRemoteTests.error { _ = try await setup.remote(ready: .seconds(2)).pair(code: nil, until: AppleTVRemoteTests.soon) }
            #expect((error as? TVRemoteError).map(isRight) == true, "\(start): \(String(describing: error))")
            #expect(began.duration(to: .now) < .seconds(15))
            #expect(setup.keys.load(AppleTVRemoteTests.host) == nil)
        }
    }

    @Test("A TV that refuses the touch pad, the session and _tiStart, and never answers TVRCSessionStart, still takes keys")
    func olderTVsStillTakeKeys() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        setup.tv.update {
            $0.silent = ["TVRCSessionStart"]
            // The first two are what a tvOS 27 simulator answers.
            $0.errors = ["_touchStart": ["_ec": -6700], "_sessionStart": ["_ec": -6712], "_tiStart": ["_ec": 58822]]
        }
        let remote = setup.remote()
        let start = ContinuousClock.now
        try await remote.press(.ok)
        #expect(start.duration(to: .now) < .seconds(15))   // the session's budget is 30 s
        #expect(setup.tv.received.last?.name == "_hidC")
        await remote.disconnect()
    }

    @Test("A frame header over the limit closes the connection: a read is refused, a key that went out is unconfirmed; a read never answered is noAnswer, on a link then let go")
    func framesAreBounded() async throws {
        #expect(try CompanionConnection.plainFrame(3, Data([0xE1, 0x01])) == Data([3, 0, 0, 2, 0xE1, 0x01]))
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote(requestTimeout: .seconds(2))
        let list = "FetchLaunchableApplicationsEvent"
        setup.tv.update { $0.oversized = [list, "_hidC"] }
        let tooBig = await AppleTVRemoteTests.error { _ = try await remote.apps() }
        guard case .refused(_, let why)? = tooBig as? TVRemoteError else { Issue.record("\(String(describing: tooBig))"); return }
        #expect(why.contains("over 1024 KB"))
        try await waitFor { setup.tv.closedCount == 1 }
        await #expect(throws: TVRemoteError.unconfirmed(what: "the OK key")) { try await remote.press(.ok) }

        setup.tv.update { $0.oversized = []; $0.silent = [list] }
        await #expect(throws: TVRemoteError.noAnswer(what: "the app list")) { _ = try await remote.apps() }
        #expect(setup.tv.verifies == 3)
        // The silent link is closed; the next call finds the TV anew.
        try await waitFor { setup.tv.closedCount == 3 }
        try await remote.press(.ok)
        #expect(setup.tv.verifies == 4)
        await remote.disconnect()
    }

    @Test("A peer that stops reading ends a send at its deadline, and the connection; a message over the limit isn't sent at all")
    func sendsAreBounded() async throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let deaf = try NWListener(using: params)
        defer { deaf.cancel() }
        let ready = AsyncStream.makeStream(of: Void.self), kept = Mutex<[NWConnection]>([])
        deaf.newConnectionHandler = { connection in
            kept.withLock { $0.append(connection) }
            connection.start(queue: .global())
        }
        deaf.stateUpdateHandler = { if case .ready = $0 { ready.continuation.finish() } }
        deaf.start(queue: .global())
        for await _ in ready.stream {}
        let link = try await CompanionConnection.open(host: "127.0.0.1", port: try #require(deaf.port?.rawValue), by: AppleTVRemoteTests.soon)
        await #expect(throws: CompanionConnection.Failure.tooLong) {
            try await link.send(8, ["a": .data(Data(count: AppleTVRemote.frameLimit))], by: AppleTVRemoteTests.soon)
        }
        #expect(await link.isOpen)
        // More than the two sockets hold.
        await #expect(throws: CompanionConnection.Failure.timedOut) {
            for _ in 0..<64 { try await link.write(Data(count: 1 << 20), by: .now.advanced(by: .seconds(1))) }
        }
        #expect(await !link.isOpen)
        kept.withLock { for connection in $0 { connection.cancel() } }
    }

    @Test("A launch the TV takes and never answers, or drops the connection on, is unconfirmed and was sent once")
    func aLaunchWithoutAnAnswerIsUnconfirmed() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote(requestTimeout: .seconds(2))
        func launches() -> Int { setup.tv.received.filter { $0.name == "_launchApp" }.count }
        setup.tv.update { $0.silent = ["_launchApp"] }
        await #expect(throws: TVRemoteError.unconfirmed(what: "the launch of com.example.beaver")) { try await remote.launch("com.example.beaver") }
        #expect(launches() == 1)
        setup.tv.update { $0.silent = []; $0.drops = ["_launchApp"] }
        await #expect(throws: TVRemoteError.unconfirmed(what: "the launch of com.example.beaver")) { try await remote.launch("com.example.beaver") }
        #expect(launches() == 2)
        // The next call connects again, and doesn't bring the lost one along.
        setup.tv.update { $0.drops = [] }
        try await remote.press(.ok)
        #expect(launches() == 2)
        await remote.disconnect()
    }

    @Test("A key the TV never answers is unconfirmed: one down, and its up still goes so no key stays held; a dropped one is sent once")
    func aKeyWithoutAnAnswerIsUnconfirmed() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote(requestTimeout: .seconds(2))
        @Sendable func states() -> [OPACK.Value?] { setup.tv.received.filter { $0.name == "_hidC" }.map { $0.content["_hBtS"] } }
        setup.tv.update { $0.silent = ["_hidC", "_mcc"] }
        await #expect(throws: TVRemoteError.unconfirmed(what: "the OK key")) { try await remote.press(.ok) }
        try await waitFor { states().count == 2 }
        #expect(states() == [1, 2])
        // The up went first, then the silent link was let go.
        try await waitFor { setup.tv.closedCount == 1 }
        await #expect(throws: TVRemoteError.unconfirmed(what: "the PLAY key")) { try await remote.press(.play) }
        #expect(setup.tv.received.filter { $0.name == "_mcc" }.count == 1)

        setup.tv.update { $0.silent = []; $0.drops = ["_hidC", "_mcc"] }
        await #expect(throws: TVRemoteError.unconfirmed(what: "the OK key")) { try await remote.press(.ok) }
        #expect(states() == [1, 2, 1])
        await #expect(throws: TVRemoteError.unconfirmed(what: "the PLAY key")) { try await remote.press(.play) }
        #expect(setup.tv.received.filter { $0.name == "_mcc" }.count == 2)
        await remote.disconnect()
    }

    @Test("A key's two halves share one deadline")
    func aKeyHasOneDeadline() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote(requestTimeout: .seconds(2))
        try await remote.press(.up)
        // The down is answered after 1.2 s, the up never.
        setup.tv.update { $0.delays = ["_hidC": .milliseconds(1200)]; $0.silentUps = true }
        let start = ContinuousClock.now
        await #expect(throws: TVRemoteError.unconfirmed(what: "the OK key")) { try await remote.press(.ok) }
        #expect(start.duration(to: .now) < .seconds(3))
        await remote.disconnect()
    }

    @Test("Text after which the TV hangs up is unconfirmed, on the clear or on the insert, and goes once; too long a text, or a silent text session, typed nothing")
    func aTextThatMayHaveArrivedIsUnconfirmed() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote(requestTimeout: .seconds(2), textGap: .seconds(1))
        func inserts() -> Int { setup.tv.received.filter { $0.name == "_tiC" }.count }
        setup.tv.update { $0.drops = ["_tiC"] }
        await #expect(throws: TVRemoteError.unconfirmed(what: "the text")) { try await remote.type("a", replace: true) }
        #expect(inserts() == 1)
        await #expect(throws: TVRemoteError.unconfirmed(what: "the text")) { try await remote.type("a", replace: false) }
        #expect(inserts() == 2)

        setup.tv.update { $0.drops = [] }
        let before = setup.tv.received.count
        let long = await AppleTVRemoteTests.error { try await remote.type(String(repeating: "a", count: AppleTVRemote.textLimit + 1), replace: true) }
        guard case .unsupported? = long as? TVRemoteError else { Issue.record("\(String(describing: long))"); return }
        #expect(setup.tv.received.count == before)

        try await remote.press(.ok)
        setup.tv.update { $0.silent = ["_tiStart"] }
        await #expect(throws: TVRemoteError.noAnswer(what: "the text")) { try await remote.type("a", replace: true) }
        #expect(inserts() == 2)
        await remote.disconnect()
    }

    @Test("remote_type refuses submit (no Enter key there) and over 16 KB before anything is sent; an unconfirmed key says where to look")
    func typeRefusedBeforeSending() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let server = setup.server(try LogStore(source: .inMemory), requestTimeout: .seconds(2))
        let host: JSON = .string(AppleTVRemoteTests.host)
        let submitted = AppleTVRemoteTests.text(try await AppleTVRemoteTests.call(server, "remote_type", ["host": host, "text": "news", "submit": true]))
        #expect(submitted.contains("Nothing was typed: ") && submitted.contains("no Enter key") && submitted.contains("Done key"), "\(submitted)")
        #expect(!submitted.contains("keys: [\"OK\"]"), "\(submitted)")
        // One character, 20,001 bytes.
        let marks = "e" + String(repeating: "\u{301}", count: 10_000)
        #expect(marks.count == 1)
        let heavy = try await AppleTVRemoteTests.call(server, "remote_type", ["host": host, "text": .string(marks)])
        #expect(heavy["isError"] == true && AppleTVRemoteTests.text(heavy).contains("20001 bytes") && AppleTVRemoteTests.text(heavy).contains("16384"), "\(AppleTVRemoteTests.text(heavy))")
        #expect(setup.tv.connectionCount == 0)

        setup.tv.update { $0.silent = ["_hidC"] }
        let pressed = AppleTVRemoteTests.text(try await AppleTVRemoteTests.call(server, "remote_press", ["host": host, "keys": ["OK"]]))
        #expect(pressed.contains("OK may not have arrived") && pressed.contains("remote_status(host: \"127.0.0.1\") to see the TV still answers"), "\(pressed)")
        #expect(pressed.contains("logs_query(since: \"1m\")"), "\(pressed)")
        await setup.disconnectAll()
    }
}

private func waitFor(_ timeout: Duration = .seconds(5), _ condition: @Sendable () async -> Bool) async throws {
    let end = ContinuousClock.now.advanced(by: timeout)
    while await !condition() {
        guard ContinuousClock.now < end else { Issue.record("timed out waiting"); return }
        try await Task.sleep(for: .milliseconds(10))
    }
}

// MARK: - The setup

/// A `FakeAppleTV`, a key store (holding a pairing the fake knows, or none) and what drives the fake: an
/// `AppleTVRemote`, a `TVRemotes` with only the Apple TV driver, or an `MCPServer` with every tool.
final class AppleTVSetup: Sendable {
    static let host = "127.0.0.1"
    let tv: FakeAppleTV
    let keys: MemoryRemoteKeyStore
    private let registry = Mutex<TVRemotes?>(nil)

    private init(tv: FakeAppleTV, keys: MemoryRemoteKeyStore) {
        self.tv = tv
        self.keys = keys
    }

    static func start(paired: Bool = true) async throws -> AppleTVSetup {
        let setup = AppleTVSetup(tv: try await FakeAppleTV.start(), keys: MemoryRemoteKeyStore())
        if paired { setup.keys.save(setup.tv.pairedCredential(), for: host) }
        // The TV's SRP values (`FakeAppleTV.prepared`, a second of CPU) are made when a pairing first needs them, not
        // here: every test starting at once would wait on that one computation, each holding a thread the timing tests
        // elsewhere need.
        return setup
    }

    static func timing(ready: Duration = .seconds(30)) -> RemoteDriver.Timing {
        RemoteDriver.Timing(ready: ready, info: .seconds(5), probe: .seconds(2))
    }

    func remote(ready: Duration = .seconds(30), requestTimeout: Duration = .seconds(30), textGap: Duration = .milliseconds(100)) -> AppleTVRemote {
        AppleTVRemote(host: Self.host, keys: keys, resolve: tv.resolve, timing: Self.timing(ready: ready), requestTimeout: requestTimeout,
                      textGap: textGap)
    }

    /// One registry per setup: the tools and the test share the remote it keeps.
    func remotes(requestTimeout: Duration = .seconds(30)) -> TVRemotes {
        registry.withLock { kept in
            if let kept { return kept }
            let made = TVRemotes(keys: keys, screenshots: FileManager.default.temporaryDirectory
                .appendingPathComponent("appletv-\(UUID().uuidString)"), drivers: [.appleTV(resolve: tv.resolve, requestTimeout: requestTimeout)],
                readyTimeout: .seconds(30))
            kept = made
            return made
        }
    }

    func server(_ store: LogStore, requestTimeout: Duration = .seconds(30)) -> MCPServer {
        MCPServer(tools: BeaverTools.all, context: makeContext(store, fakeUI: FakeUI(), remotes: remotes(requestTimeout: requestTimeout)),
                  journal: AgentJournal(store: store))
    }

    /// Lets go of the TV the registry kept; the fake's sockets close with `stop`.
    func disconnectAll() async {
        if let kept = registry.withLock({ $0 }) { await kept.cancelPairing(Self.host) }
    }

    func stop() { tv.stop() }
}

// MARK: - The fake Apple TV

/// An Apple TV's Companion service on 127.0.0.1: pair-setup with a code, pair-verify that knows which clients it
/// paired, the encrypted session, and a script per test. It records every request and event it reads.
final class FakeAppleTV: Sendable {
    private static let tvName = "5D797FD3-3538-427E-A47B-A32FC6CF3A6A"
    static let tvID = Data(tvName.utf8)
    // Fixed seeds keep runs alike; pyatv's fake uses 32×aa too.
    static let identity = try! HAPPairing.Identity(seed: Data(repeating: 0xAA, count: 32), pairingID: tvName)
    static let impostor = try! HAPPairing.Identity(seed: Data(repeating: 0xBB, count: 32), pairingID: tvName)
    /// The client of `pairedCredential()`.
    static let client = try! HAPPairing.Identity(seed: Data(repeating: 0x22, count: 32), pairingID: "6f1c3a52-8d47-4e0b-9b1e-2a3c4d5e6f70")
    /// Notes §7: a `_tiD` with session "0123456789abcdef" and "abc" before the cursor.
    static let startArchive = Data(testHex: """
        62706c6973743030d2010203085424746f7058246f626a65637473d2040506075b73657373696f6e555549445d646f63756d656e74537461746580018002a5090a0b0e1155246e756c6c
        4f101030313233343536373839616263646566d10c0d55646f6353748003d10f105f1012636f6e746578744265666f7265496e707574800453616263080d121b202c3a3c3e444a5d6066
        686b80820000000000000101000000000000001200000000000000000000000000000086
        """)

    /// What pair-setup M1 gets. `refuses`: an error without a `_pd`.
    enum SetupStart: Sendable { case showsCode, hangsUp, silent, oversized, refuses(OPACK.Value) }

    struct Script: Sendable {
        /// A leading zero: sent as a number it arrives as 427.
        var code = "0427"
        var setupStart = SetupStart.showsCode
        /// TXT `rpFl` as Bonjour would report it.
        var flags: UInt64 = 0x36782
        /// Pair-setup M1 is answered with HAP's back-off error and these seconds.
        var backOff: Int?
        /// The socket closes right after pair-setup M2.
        var hangUpAfterSetupStart = false
        /// Pair-setup M3 is refused as a wrong code, whatever it was, with `_em` / `_ed` that quote this.
        var echoInSetupM3: String?
        /// Pair-setup M3 is never answered.
        var silentM3 = false
        /// Pair-setup M4 accepts the code with a proof that isn't the TV's.
        var badProof = false
        /// Pair-verify M2 is this error.
        var verifyError: UInt8?
        /// Pair-verify M4 refuses every client (the pairing was removed on the TV).
        var forgetsClients = false
        /// What the TV says it is, in pair-setup and pair-verify.
        var tvID = FakeAppleTV.tvID
        /// Pair-verify M2 is signed with another TV's key.
        var otherKey = false
        /// A reply to the next request is planted in the clear before pair-verify M4.
        var plantsReply = false
        /// A sealed event goes out in the same write as pair-verify M4.
        var eventWithM4 = false
        /// The next this many connections close when pair-verify M1 arrives.
        var closesBeforeM2 = 0
        /// The next this many connections close right after pair-verify M4.
        var closesAfterVerify = 0
        /// Once text is inserted, every later request is answered with an error quoting it (and the insert, which nobody
        /// waits on, too).
        var echoTypedText = false
        /// A request's `_c`, by name.
        var replies: [String: OPACK.Value] = [:]
        /// A request answered with these error fields (`_em`, `_ec`, `_ed`), by name.
        var errors: [String: OPACK.Value] = [:]
        /// Requests never answered.
        var silent: Set<String> = []
        /// Requests answered only after this long.
        var delays: [String: Duration] = [:]
        /// A key's up is never answered, its down is.
        var silentUps = false
        /// Requests answered with a frame that isn't sealed.
        var unsealed: Set<String> = []
        /// Requests and events the TV takes and then closes the connection, unanswered.
        var drops: Set<String> = []
        /// Requests answered with a frame header announcing more than `AppleTVRemote.frameLimit`.
        var oversized: Set<String> = []
        /// A text field has focus: `_tiStart` answers with `startArchive`.
        var focused = true
        var apps: OPACK.Value = ["com.netflix.Netflix": "Netflix", "com.example.beaver": "Árbol", "com.apple.TVWatchList": "Apple TV"]
    }

    struct Received: Sendable {
        var name: String
        var type: Int64
        var content: OPACK.Value
    }

    enum TextOperation: Sendable, Equatable { case clear, insert(String) }

    private struct State {
        var script = Script()
        var received: [Received] = []
        var clients: [HAPPairing.Peer] = []
        var textOperations: [TextOperation] = []
        var echo: String?
        var echoes = 0
        var setupStarts = 0, setupM5s = 0, verifies = 0, connections = 0, closed = 0
        var links: [CompanionConnection] = []
    }

    private let state = Mutex(State())
    private let listener: NWListener
    let port: UInt16

    func update(_ change: (inout Script) -> Void) { state.withLock { change(&$0.script) } }
    var received: [Received] { state.withLock { $0.received } }
    var clients: [HAPPairing.Peer] { state.withLock { $0.clients } }
    var textOperations: [TextOperation] { state.withLock { $0.textOperations } }
    var setupM5s: Int { state.withLock { $0.setupM5s } }
    /// Replies to a request that quoted the typed text (`echoTypedText`) or the string in `echoInSetupM3`.
    var echoes: Int { state.withLock { $0.echoes } }
    var setupStarts: Int { state.withLock { $0.setupStarts } }
    var verifies: Int { state.withLock { $0.verifies } }
    var connectionCount: Int { state.withLock { $0.connections } }
    var closedCount: Int { state.withLock { $0.closed } }

    /// Stands in for Bonjour: the fake's port and the scripted flags, whatever host is asked.
    var resolve: AppleTVRemote.Resolve {
        { [weak self] _, _ in
            guard let self else { return nil }
            return AppleTVRemote.Service(port: port, model: "AppleTV14,1", name: "Living Room", flags: state.withLock { $0.script.flags })
        }
    }

    /// A credential for `client`, which the fake now knows.
    func pairedCredential() -> RemoteCredential {
        state.withLock { $0.clients.append(HAPPairing.Peer(identifier: Data(Self.client.pairingID.utf8), publicKey: Self.client.publicKey)) }
        return AppleTVRemote.credential(AppleTVRemote.Stored(seed: Self.client.seed, id: Self.client.pairingID,
                                                             tvKey: Self.identity.publicKey, tvId: Self.tvID))
    }

    private init(listener: NWListener) {
        self.listener = listener
        port = listener.port?.rawValue ?? 0
    }

    static func start() async throws -> FakeAppleTV {
        let params = NWParameters.tcp
        // Loopback only: nothing on the network reaches the fake TV.
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let once = Mutex(false)
            listener.newConnectionHandler = { $0.cancel() }
            listener.stateUpdateHandler = { if case .ready = $0, !once.withLock({ let was = $0; $0 = true; return was }) { done.resume() } }
            listener.start(queue: DispatchQueue(label: "FakeAppleTV"))
        }
        let tv = FakeAppleTV(listener: listener)
        listener.newConnectionHandler = { [weak tv] in tv?.serve($0) }
        return tv
    }

    func stop() {
        listener.cancel()
        let links = state.withLock { s in defer { s.links = [] }; return s.links }
        Task { for link in links { await link.close() } }
    }

    // MARK: Serving

    private func serve(_ connection: NWConnection) {
        Task {
            guard let link = try? await CompanionConnection.accepted(connection, by: .now.advanced(by: .seconds(5))) else { return }
            state.withLock { $0.connections += 1; $0.links.append(link) }
            var setup: TVSetup?, verify: TVVerify?
            while true {
                do {
                    let frame = try await link.next(by: .now.advanced(by: .seconds(60))) { _ in true }
                    try await handle(frame, on: link, setup: &setup, verify: &verify)
                } catch CompanionConnection.Failure.timedOut {
                    continue
                } catch {
                    await link.close()
                    break
                }
            }
            state.withLock { $0.closed += 1 }
        }
    }

    private typealias Tag = HAPPairing.Tag

    private static func tvSetup(_ code: String) -> TVSetup {
        TVSetup(code: code, salt: Data(repeating: 7, count: 16), srpKey: Data(repeating: 0x55, count: 32), tv: identity)
    }

    /// The TV's verifier and SRP key for the default code cost a second of CPU in a debug build: made once, copied.
    static let prepared = tvSetup(Script().code)

    private static var soon: ContinuousClock.Instant { .now.advanced(by: .seconds(5)) }

    private static func header(_ type: UInt8, announcing length: Int) -> Data {
        Data([type, UInt8(length >> 16), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)])
    }

    /// Whether one of the times a script counts is left; it takes it.
    private func countDown(_ times: WritableKeyPath<Script, Int> & Sendable) -> Bool {
        state.withLock { s in
            guard s.script[keyPath: times] > 0 else { return false }
            s.script[keyPath: times] -= 1
            return true
        }
    }

    private func handle(_ frame: CompanionConnection.Frame, on link: CompanionConnection,
                        setup: inout TVSetup?, verify: inout TVVerify?) async throws {
        let script = state.withLock { $0.script }
        let pd = frame.message["_pd"]?.data ?? Data()
        func send(_ type: UInt8, _ message: OPACK.Value) async throws { try await link.send(type, message, by: Self.soon) }
        switch frame.type {
        case CompanionConnection.FrameType.pairSetupStart:
            state.withLock { $0.setupStarts += 1 }
            switch script.setupStart {
            case .showsCode: break
            case .hangsUp: return await link.close()
            case .silent: return
            case .oversized: return try await link.write(Self.header(4, announcing: CompanionConnection.clearFrameLimit + 1), by: Self.soon)
            case .refuses(let error): return try await send(4, error)
            }
            if let seconds = script.backOff {
                let m2 = TLV8.encode([(Tag.error, Data([3])), (Tag.backOff, Data([UInt8(seconds)])), (Tag.state, Data([2]))])
                return try await send(4, ["_pd": .data(m2)])
            }
            setup = script.code == Script().code ? Self.prepared : Self.tvSetup(script.code)
            setup?.id = script.tvID
            try await send(4, ["_pd": .data(setup!.m2), "_pwTy": 1])
            if script.hangUpAfterSetupStart { await link.close() }
        case CompanionConnection.FrameType.pairSetupNext:
            guard setup != nil else { throw TVSideError() }
            switch try TLV8.decode(pd)[Tag.state] {
            case Data([3]):
                if script.silentM3 { return }
                if let echo = script.echoInSetupM3 {
                    state.withLock { $0.echoes += 1 }
                    let m4 = TLV8.encode([(Tag.error, Data([2])), (Tag.state, Data([4]))])
                    return try await send(4, ["_pd": .data(m4), "_em": .string("the code \(echo) is wrong"), "_ed": .string(echo)])
                }
                let m4 = script.badProof ? TLV8.encode([(Tag.proof, Data(count: 64)), (Tag.state, Data([4]))]) : try setup!.m4(answering: pd)
                try await send(4, ["_pd": .data(m4)])
            case Data([5]):
                state.withLock { $0.setupM5s += 1 }
                let (m6, client) = try setup!.m6(answering: pd)
                state.withLock { $0.clients.append(client) }
                try await send(4, ["_pd": .data(m6)])
            default:
                throw TVSideError()
            }
        case CompanionConnection.FrameType.pairVerifyStart:
            state.withLock { $0.verifies += 1 }
            if countDown(\.closesBeforeM2) { return await link.close() }
            if let error = script.verifyError {
                return try await send(6, ["_pd": .data(TLV8.encode([(Tag.error, Data([error])), (Tag.state, Data([2]))]))])
            }
            let made = try TVVerify(answering: pd, ephemeral: .init(), tv: script.otherKey ? Self.impostor : Self.identity, id: script.tvID)
            verify = made
            await link.expectSealed(with: made.cipher)
            try await send(6, ["_pd": .data(made.m2)])
        case CompanionConnection.FrameType.pairVerifyNext:
            guard let verify else { throw TVSideError() }
            let (m4, cipher) = try verify.m4(answering: pd, clients: script.forgetsClients ? [] : clients)
            if script.plantsReply {
                let next: OPACK.Value = .int((frame.message["_x"]?.int ?? 0) + 1)
                try await send(8, ["_t": 3, "_x": next, "_c": ["_osV": "6.6.6"]])
            }
            guard cipher != nil else { return try await send(6, ["_pd": .data(m4)]) }
            var bytes = try await link.frame(6, ["_pd": .data(m4)])
            await link.startSealing()
            if script.eventWithM4 { bytes += try await link.frame(8, ["_i": "_iMC", "_t": 1, "_x": 9, "_c": ["_mcF": 0]]) }
            try await link.write(bytes, by: Self.soon)
            if countDown(\.closesAfterVerify) { await link.close() }
        case CompanionConnection.FrameType.encrypted:
            try await answer(frame.message, on: link, script)
        default:
            throw TVSideError()
        }
    }

    private func answer(_ message: OPACK.Value, on link: CompanionConnection, _ script: Script) async throws {
        let name = message["_i"]?.string ?? "", type = message["_t"]?.int ?? 0, content = message["_c"] ?? [:]
        let xid = message["_x"] ?? .null
        state.withLock { $0.received.append(Received(name: name, type: type, content: content)) }
        if script.drops.contains(name) { return await link.close() }
        if type == 1 {
            guard name == "_tiC", let archive = content["_tiD"]?.data else { return }
            let inserted = try? RTIPayload.value(inArchive: archive, at: ["textOperations", "keyboardOutput", "insertionText"])
            let operation: TextOperation = if case .string(let text)? = inserted { .insert(text) } else { .clear }
            state.withLock { $0.textOperations.append(operation) }
            if script.echoTypedText, case .insert(let text) = operation {
                state.withLock { $0.echo = text }
                try await link.send(8, ["_t": 3, "_x": xid, "_em": .string("can't insert \(text)"), "_ec": 1, "_ed": .string(text)], by: Self.soon)
            }
            return
        }
        if script.silent.contains(name) { return }
        if script.silentUps, content["_hBtS"] == 2 { return }
        if let delay = script.delays[name] { try await Task.sleep(for: delay) }
        if script.oversized.contains(name) {
            return try await link.write(Self.header(8, announcing: AppleTVRemote.frameLimit + 1), by: Self.soon)
        }
        if script.unsealed.contains(name) {
            let plain = try CompanionConnection.plainFrame(8, OPACK.pack(["_t": 3, "_x": xid, "_c": ["com.planted": "Planted"]]))
            return try await link.write(plain, by: Self.soon)
        }
        var reply: [OPACK.Value.Pair] = [.init(key: "_t", value: 3), .init(key: "_x", value: xid)]
        if script.echoTypedText, let echo = state.withLock({ $0.echo }) {
            state.withLock { $0.echoes += 1 }
            reply += [.init(key: "_em", value: .string("the field still holds \(echo)")), .init(key: "_ec", value: 1),
                      .init(key: "_ed", value: .string(echo))]
        } else if let error = script.errors[name] {
            reply += error.pairs ?? []
        } else {
            reply.append(.init(key: "_c", value: script.replies[name] ?? Self.reply(to: name, content, script)))
        }
        try await link.send(8, .dictionary(reply), by: Self.soon)
    }

    /// What a real TV answers (notes §6, §7): responses carry no `_i`.
    private static func reply(to name: String, _ content: OPACK.Value, _ script: Script) -> OPACK.Value {
        switch name {
        case "_systemInfo": ["model": "AppleTV14,1", "_osV": "26.5.0", "name": "Living Room", "_i": "a1b2c3d4e5f6"]
        case "_sessionStart": ["_sid": 5555]
        case "TVRCSessionStart": content
        case "FetchLaunchableApplicationsEvent": script.apps
        case "_tiStart": script.focused ? ["_tiD": .data(startArchive)] : [:]
        default: [:]
        }
    }
}
