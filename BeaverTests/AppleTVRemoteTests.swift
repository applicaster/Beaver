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
    private static let host = AppleTVSetup.host

    private static func error(_ body: () async throws -> Void) async -> (any Error)? {
        do { try await body(); return nil } catch { return error }
    }

    private static func text(_ error: (any Error)?) -> String { (error as? LocalizedError)?.errorDescription ?? "\(String(describing: error))" }

    // MARK: - Pairing

    @Test("Pairing takes two calls on one socket; the credential holds what the TV exchanged; the code is in no error")
    func pairInTwoCalls() async throws {
        let setup = try await AppleTVSetup.start(paired: false)
        defer { setup.stop() }
        let remote = setup.remote()
        #expect(try await remote.pair(code: nil, until: .now.advanced(by: .seconds(5))) == .codeShown)
        #expect(setup.tv.setupStarts == 1)
        #expect(setup.keys.load(Self.host) == nil)
        #expect(try await remote.pair(code: "1234", until: .now.advanced(by: .seconds(5))) == .paired(already: false))
        #expect(setup.tv.connectionCount == 1)

        let stored = try #require(setup.keys.load(Self.host).flatMap(AppleTVRemote.stored))
        #expect(setup.keys.load(Self.host)?.driver == "appletv")
        #expect(stored.tvKey == FakeAppleTV.identity.publicKey)
        #expect(stored.tvId == FakeAppleTV.tvID)
        let mine = try HAPPairing.Identity(seed: stored.seed, pairingID: stored.id)
        #expect(setup.tv.clients == [HAPPairing.Peer(identifier: Data(stored.id.utf8), publicKey: mine.publicKey)])
        #expect(!setup.keys.load(Self.host)!.clientKey.contains("1234"))

        // Paired already: a new pairing only verifies, and the TV shows no code.
        #expect(try await remote.pair(code: nil, until: .now.advanced(by: .seconds(5))) == .paired(already: true))
        #expect(setup.tv.setupStarts == 1)
        await remote.disconnect()
    }

    @Test("A wrong code is wrongCode and ends the pairing; a back-off names its seconds; neither carries the code")
    func wrongCode() async throws {
        let setup = try await AppleTVSetup.start(paired: false)
        defer { setup.stop() }
        let remote = setup.remote()
        #expect(try await remote.pair(code: nil, until: .now.advanced(by: .seconds(5))) == .codeShown)
        let wrong = await Self.error { _ = try await remote.pair(code: "9876", until: .now.advanced(by: .seconds(5))) }
        #expect(wrong as? TVRemoteError == .wrongCode(host: Self.host))
        #expect(!Self.text(wrong).contains("9876"))
        #expect(setup.keys.load(Self.host) == nil)
        // The attempt used the pairing up: the right code now finds nothing waiting.
        await #expect(throws: TVRemoteError.noPairingWaiting(host: Self.host)) {
            _ = try await remote.pair(code: "1234", until: .now.advanced(by: .seconds(5)))
        }

        setup.tv.update { $0.backOff = 64 }
        let backOff = await Self.error { _ = try await remote.pair(code: nil, until: .now.advanced(by: .seconds(5))) }
        guard case .refused(_, let why)? = backOff as? TVRemoteError else { Issue.record("\(String(describing: backOff))"); return }
        #expect(why.contains("64 seconds"))
        await #expect(throws: TVRemoteError.noPairingWaiting(host: Self.host)) {
            _ = try await remote.pair(code: "1234", until: .now.advanced(by: .seconds(5)))
        }
    }

    @Test("The TV's words in a refused pair-setup echo what a test hands it; nothing thrown carries them")
    func pairingErrorsNeverQuoteTheTV() async throws {
        let setup = try await AppleTVSetup.start(paired: false)
        defer { setup.stop() }
        let remote = setup.remote()
        setup.tv.update { $0.echoInSetupM3 = "4321" }
        #expect(try await remote.pair(code: nil, until: .now.advanced(by: .seconds(5))) == .codeShown)
        let refused = await Self.error { _ = try await remote.pair(code: "4321", until: .now.advanced(by: .seconds(5))) }
        guard case .refused? = refused as? TVRemoteError else { Issue.record("\(String(describing: refused))"); return }
        #expect(!Self.text(refused).contains("4321"))
        #expect(!String(describing: refused).contains("4321"))
    }

    @Test("A code after the TV hung up finds no pairing waiting")
    func codeAfterTheSocketClosed() async throws {
        let setup = try await AppleTVSetup.start(paired: false)
        defer { setup.stop() }
        setup.tv.update { $0.hangUpAfterSetupStart = true }
        let remote = setup.remote()
        #expect(try await remote.pair(code: nil, until: .now.advanced(by: .seconds(5))) == .codeShown)
        try await waitFor { setup.tv.closedCount == 1 }
        await #expect(throws: TVRemoteError.noPairingWaiting(host: Self.host)) {
            _ = try await remote.pair(code: "1234", until: .now.advanced(by: .seconds(5)))
        }
        // A remote that never started a pairing has nothing waiting either.
        await #expect(throws: TVRemoteError.noPairingWaiting(host: Self.host)) {
            _ = try await setup.remote().pair(code: "1234", until: .now.advanced(by: .seconds(5)))
        }
    }

    @Test("A TV that lets no new remote in (rpFl & 0x4) is refused before M1")
    func pairingDisabledOnTheTV() async throws {
        let setup = try await AppleTVSetup.start(paired: false)
        defer { setup.stop() }
        setup.tv.update { $0.flags = 0x36786 }
        let refused = await Self.error { _ = try await setup.remote().pair(code: nil, until: .now.advanced(by: .seconds(5))) }
        guard case .refused(_, let why)? = refused as? TVRemoteError else { Issue.record("\(String(describing: refused))"); return }
        #expect(why.contains("Allow Access"))
        #expect(setup.tv.connectionCount == 0)
    }

    @Test("Through the registry, Cancel lets go of the pairing socket: the TV sees it close, and a code finds nothing")
    func cancelPairingClosesTheSocket() async throws {
        let setup = try await AppleTVSetup.start(paired: false)
        defer { setup.stop() }
        let remotes = setup.remotes()
        guard case .codeNeeded(let shown) = try await remotes.pair(Self.host, timeout: .seconds(5)) else {
            Issue.record("expected codeNeeded"); return
        }
        #expect(shown.driver == "appletv")
        await remotes.cancelPairing(Self.host)
        try await waitFor { setup.tv.closedCount == 1 }
        await #expect(throws: TVRemoteError.noPairingWaiting(host: Self.host)) {
            _ = try await remotes.pair(Self.host, code: "1234", timeout: .seconds(5))
        }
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
        let bringUp = ["_systemInfo", "_touchStart", "_sessionStart", "TVRCSessionStart", "_interest", "_hidC", "_hidC"]
        #expect(setup.tv.received.map(\.name) == bringUp + bringUp)
        let ids = setup.tv.received.filter { $0.name == "_systemInfo" }.compactMap { $0.content["_i"]?.string }
        #expect(ids.count == 2 && ids[0] == ids[1])
        #expect(ids.allSatisfy { $0.count == 12 && $0.allSatisfy(\.isHexDigit) && $0 != "cafecafecafe" })
        #expect(setup.tv.received.first?.content["name"] == "Beaver")
        #expect(setup.tv.received.first { $0.name == "TVRCSessionStart" }?.content["ProtocolVersionKey"] == "1.2")
        #expect(setup.tv.received.first { $0.name == "_interest" }?.type == 1)
        let info = try await remote.info()
        #expect(info == RemoteInfo(driver: "appletv", host: Self.host, model: "AppleTV14,1", osVersion: "26.5.0"))
        await remote.disconnect()
    }

    @Test("A TV that no longer knows the pairing (an error in M2 or M4, another identifier) is notPaired; the key is gone")
    func forgottenPairingIsNotPaired() async throws {
        let cases: [(String, @Sendable (inout FakeAppleTV.Script) -> Void)] = [
            ("an error in M2", { $0.verifyM2Error = true }),
            ("an unknown client in M4", { $0.forgetsClients = true }),
            ("another TV identifier", { $0.otherIdentifier = true }),
        ]
        for (name, change) in cases {
            let setup = try await AppleTVSetup.start()
            defer { setup.stop() }
            setup.tv.update(change)
            await #expect(throws: TVRemoteError.notPaired(host: Self.host, driver: "appletv"), "\(name)") {
                try await setup.remote().press(.ok)
            }
            #expect(setup.keys.load(Self.host) == nil, "\(name)")
        }
        // A credential that doesn't decode is no pairing either, and is dropped.
        let keys = MemoryRemoteKeyStore()
        keys.save(RemoteCredential(driver: "appletv", clientKey: "{\"seed\":1}", certSHA256: nil), for: Self.host)
        let remote = AppleTVRemote(host: Self.host, keys: keys, resolve: { _, _ in nil }, timing: AppleTVSetup.timing())
        await #expect(throws: TVRemoteError.notPaired(host: Self.host, driver: "appletv")) { try await remote.press(.ok) }
        #expect(keys.load(Self.host) == nil)
    }

    @Test("A TV that hangs up right after verify is tried once more; twice in a row is notPaired")
    func closeAfterVerifyReconnectsOnce() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        setup.tv.update { $0.closesAfterVerify = 1 }
        try await setup.remote().press(.home)
        #expect(setup.tv.verifies == 2)
        #expect(setup.tv.received.filter { $0.name == "_hidC" }.map { $0.content["_hidC"] } == [7, 7])

        setup.tv.update { $0.closesAfterVerify = 2 }
        await #expect(throws: TVRemoteError.notPaired(host: Self.host, driver: "appletv")) { try await setup.remote().press(.home) }
        #expect(setup.keys.load(Self.host) == nil)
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
        for absent: RemoteKey in [.red, .menu, .exit, .digit0, .digit9, .mute, .stop, .info] { #expect(!remote.keys.contains(absent)) }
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

    @Test("A frame header over the limit closes the connection: a read is refused, a key that went out is unconfirmed; a read never answered is noAnswer")
    func framesAreBounded() async throws {
        #expect(try CompanionConnection.plainFrame(3, Data([0xE1, 0x01])) == Data([3, 0, 0, 2, 0xE1, 0x01]))
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote(requestTimeout: .milliseconds(400))
        let list = "FetchLaunchableApplicationsEvent"
        setup.tv.update { $0.oversized = [list, "_hidC"] }
        let tooBig = await Self.error { _ = try await remote.apps() }
        guard case .refused(_, let why)? = tooBig as? TVRemoteError else { Issue.record("\(String(describing: tooBig))"); return }
        #expect(why.contains("over 1 MB"))
        try await waitFor { setup.tv.closedCount == 1 }
        await #expect(throws: TVRemoteError.unconfirmed(what: "the OK key")) { try await remote.press(.ok) }

        setup.tv.update { $0.oversized = []; $0.silent = [list] }
        await #expect(throws: TVRemoteError.noAnswer(what: "the app list")) { _ = try await remote.apps() }
        #expect(setup.tv.verifies == 3)
        await remote.disconnect()
    }

    // MARK: - Sent, and not confirmed

    @Test("A launch the TV takes and never answers, or drops the connection on, is unconfirmed and was sent once")
    func aLaunchWithoutAnAnswerIsUnconfirmed() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote(requestTimeout: .milliseconds(400))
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
        let remote = setup.remote(requestTimeout: .milliseconds(400))
        @Sendable func states() -> [OPACK.Value?] { setup.tv.received.filter { $0.name == "_hidC" }.map { $0.content["_hBtS"] } }
        setup.tv.update { $0.silent = ["_hidC", "_mcc"] }
        await #expect(throws: TVRemoteError.unconfirmed(what: "the OK key")) { try await remote.press(.ok) }
        try await waitFor { states().count == 2 }
        #expect(states() == [1, 2])
        await #expect(throws: TVRemoteError.unconfirmed(what: "the PLAY key")) { try await remote.press(.play) }
        #expect(setup.tv.received.filter { $0.name == "_mcc" }.count == 1)

        setup.tv.update { $0.silent = []; $0.drops = ["_hidC", "_mcc"] }
        await #expect(throws: TVRemoteError.unconfirmed(what: "the OK key")) { try await remote.press(.ok) }
        #expect(states() == [1, 2, 1])
        await #expect(throws: TVRemoteError.unconfirmed(what: "the PLAY key")) { try await remote.press(.play) }
        #expect(setup.tv.received.filter { $0.name == "_mcc" }.count == 2)
        await remote.disconnect()
    }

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

    @Test("Text the connection drops under while it is being sent is unconfirmed; a text session never answered typed nothing")
    func aTextThatMayHaveArrivedIsUnconfirmed() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote(requestTimeout: .milliseconds(400))
        setup.tv.update { $0.silent = ["_tiStart"] }
        await #expect(throws: TVRemoteError.noAnswer(what: "the text")) { try await remote.type("a", replace: true) }
        #expect(setup.tv.textOperations.isEmpty)
        // More than the sockets hold and than the fake reads: it hangs up while the frame is still going out.
        setup.tv.update { $0.silent = [] }
        await #expect(throws: TVRemoteError.unconfirmed(what: "the text")) {
            try await remote.type(String(repeating: "a", count: 12 << 20), replace: false)
        }
        #expect(setup.tv.received.filter { $0.name == "_tiStart" }.count == 2)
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
        let store = try LogStore(source: .inMemory)
        let server = setup.server(store)
        func call(_ tool: String, _ arguments: JSON) async throws -> JSON {
            let body = JSON.object(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                    "params": ["name": .string(tool), "arguments": arguments]]).data()
            let data = try #require(await server.handle(body, client: "claude-code/2.1", protocolVersion: "2025-06-18"))
            return try #require(try JSON.parse(data)["result"])
        }
        func text(_ result: JSON) -> String { result["content"]?.array?.first?["text"]?.string ?? "" }
        let host: JSON = .string(Self.host)

        let shown = try await call("remote_pair", ["host": host])
        #expect(shown["isError"] == false, "\(text(shown))")
        #expect(shown["structuredContent"]?["outcome"] == "codeNeeded")
        #expect(shown["structuredContent"]?["driver"] == "appletv")
        let paired = try await call("remote_pair", ["host": host, "code": "1234", "driver": "appletv"])
        #expect(paired["isError"] == false, "\(text(paired))")
        #expect(paired["structuredContent"]?["outcome"] == "paired")
        #expect(text(paired).contains("AppleTV14,1 at \(Self.host)"))
        #expect(!paired.text.contains("1234"))

        let status = try await call("remote_status", ["host": host])
        #expect(status["isError"] == false, "\(text(status))")
        #expect(status["structuredContent"]?["capabilities"] == ["keys", "text", "apps"])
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
            #expect(!row.summary.contains(secret) && !row.summary.contains("1234"))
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
        return setup
    }

    static func timing(ready: Duration = .seconds(5)) -> RemoteDriver.Timing {
        RemoteDriver.Timing(ready: ready, info: .seconds(2), probe: .seconds(2))
    }

    var driver: RemoteDriver { .appleTV(resolve: tv.resolve) }

    func remote(ready: Duration = .seconds(5), requestTimeout: Duration = .seconds(5)) -> AppleTVRemote {
        AppleTVRemote(host: Self.host, keys: keys, resolve: tv.resolve, timing: Self.timing(ready: ready), requestTimeout: requestTimeout)
    }

    /// One registry per setup: the tools and the test share the remote it keeps.
    func remotes() -> TVRemotes {
        registry.withLock { kept in
            if let kept { return kept }
            let made = TVRemotes(keys: keys, screenshots: FileManager.default.temporaryDirectory
                .appendingPathComponent("appletv-\(UUID().uuidString)"), drivers: [driver])
            kept = made
            return made
        }
    }

    func server(_ store: LogStore) -> MCPServer {
        MCPServer(tools: BeaverTools.all, context: makeContext(store, fakeUI: FakeUI(), remotes: remotes()),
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
    static let tvID = "5D797FD3-3538-427E-A47B-A32FC6CF3A6A"
    // Fixed seeds keep runs alike; pyatv's fake uses 32×aa too.
    static let identity = try! HAPPairing.Identity(seed: Data(repeating: 0xAA, count: 32), pairingID: tvID)
    static let otherIdentity = try! HAPPairing.Identity(seed: Data(repeating: 0xAA, count: 32), pairingID: "00000000-0000-0000-0000-000000000000")
    /// The client of `pairedCredential()`.
    static let client = try! HAPPairing.Identity(seed: Data(repeating: 0x22, count: 32), pairingID: "6f1c3a52-8d47-4e0b-9b1e-2a3c4d5e6f70")
    /// Notes §7: a `_tiD` with session "0123456789abcdef" and "abc" before the cursor.
    static let startArchive = Data(testHex: """
        62706c6973743030d2010203085424746f7058246f626a65637473d2040506075b73657373696f6e555549445d646f63756d656e74537461746580018002a5090a0b0e1155246e756c6c
        4f101030313233343536373839616263646566d10c0d55646f6353748003d10f105f1012636f6e746578744265666f7265496e707574800453616263080d121b202c3a3c3e444a5d6066
        686b80820000000000000101000000000000001200000000000000000000000000000086
        """)

    struct Script: Sendable {
        var code = "1234"
        /// TXT `rpFl` as Bonjour would report it.
        var flags: UInt64 = 0x36782
        /// Pair-setup M1 is answered with HAP's back-off error and these seconds.
        var backOff: Int?
        /// The socket closes right after pair-setup M2.
        var hangUpAfterSetupStart = false
        /// Pair-setup M3 is answered with an error whose `_em` / `_ed` quote this.
        var echoInSetupM3: String?
        var verifyM2Error = false
        /// Pair-verify M4 refuses every client (the pairing was removed on the TV).
        var forgetsClients = false
        /// Pair-verify M2 names another TV.
        var otherIdentifier = false
        /// The next this many connections close right after pair-verify M4.
        var closesAfterVerify = 0
        /// Once text is inserted, the insert and every later request are answered with errors quoting it.
        var echoTypedText = false
        /// A request's `_c`, by name.
        var replies: [String: OPACK.Value] = [:]
        /// A request answered with these error fields (`_em`, `_ec`, `_ed`), by name.
        var errors: [String: OPACK.Value] = [:]
        /// Requests never answered.
        var silent: Set<String> = []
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
        var setupStarts = 0, verifies = 0, connections = 0, closed = 0
        var links: [CompanionConnection] = []
    }

    private let state = Mutex(State())
    private let listener: NWListener
    let port: UInt16

    func update(_ change: (inout Script) -> Void) { state.withLock { change(&$0.script) } }
    var received: [Received] { state.withLock { $0.received } }
    var clients: [HAPPairing.Peer] { state.withLock { $0.clients } }
    var textOperations: [TextOperation] { state.withLock { $0.textOperations } }
    /// Answers that quoted the typed text (`echoTypedText`) or the string in `echoInSetupM3`.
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
    private static let prepared = tvSetup(Script().code)

    private func handle(_ frame: CompanionConnection.Frame, on link: CompanionConnection,
                        setup: inout TVSetup?, verify: inout TVVerify?) async throws {
        let script = state.withLock { $0.script }
        let pd = frame.message["_pd"]?.data ?? Data()
        switch frame.type {
        case CompanionConnection.FrameType.pairSetupStart:
            state.withLock { $0.setupStarts += 1 }
            if let seconds = script.backOff {
                let m2 = TLV8.encode([(Tag.error, Data([3])), (Tag.backOff, Data([UInt8(seconds)])), (Tag.state, Data([2]))])
                return try await link.send(4, ["_pd": .data(m2)])
            }
            setup = script.code == Script().code ? Self.prepared : Self.tvSetup(script.code)
            try await link.send(4, ["_pd": .data(setup!.m2), "_pwTy": 1])
            if script.hangUpAfterSetupStart { await link.close() }
        case CompanionConnection.FrameType.pairSetupNext:
            guard setup != nil else { throw TVSideError() }
            switch try TLV8.decode(pd)[Tag.state] {
            case Data([3]):
                if let echo = script.echoInSetupM3 {
                    state.withLock { $0.echoes += 1 }
                    let m4 = TLV8.encode([(Tag.error, Data([1])), (Tag.state, Data([4]))])
                    return try await link.send(4, ["_pd": .data(m4), "_em": .string("the code \(echo) is wrong"), "_ed": .string(echo)])
                }
                try await link.send(4, ["_pd": .data(try setup!.m4(answering: pd))])
            case Data([5]):
                let (m6, client) = try setup!.m6(answering: pd)
                state.withLock { $0.clients.append(client) }
                try await link.send(4, ["_pd": .data(m6)])
            default:
                throw TVSideError()
            }
        case CompanionConnection.FrameType.pairVerifyStart:
            state.withLock { $0.verifies += 1 }
            if script.verifyM2Error {
                return try await link.send(6, ["_pd": .data(TLV8.encode([(Tag.error, Data([2])), (Tag.state, Data([2]))]))])
            }
            verify = try TVVerify(answering: pd, ephemeral: .init(), tv: script.otherIdentifier ? Self.otherIdentity : Self.identity)
            try await link.send(6, ["_pd": .data(verify!.m2)])
        case CompanionConnection.FrameType.pairVerifyNext:
            guard let verify else { throw TVSideError() }
            let (m4, cipher) = try verify.m4(answering: pd, clients: script.forgetsClients ? [] : clients)
            try await link.send(6, ["_pd": .data(m4)])
            guard let cipher else { return }
            await link.encrypt(with: cipher)
            let hangUp = state.withLock { s in
                guard s.script.closesAfterVerify > 0 else { return false }
                s.script.closesAfterVerify -= 1
                return true
            }
            if hangUp { await link.close() }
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
                state.withLock { $0.echo = text; $0.echoes += 1 }
                try await link.send(8, ["_t": 3, "_x": xid, "_em": .string("can't insert \(text)"), "_ec": 1, "_ed": .string(text)])
            }
            return
        }
        if script.silent.contains(name) { return }
        if script.oversized.contains(name) {
            let length = AppleTVRemote.frameLimit + 1
            return try await link.write(Data([8, UInt8(length >> 16), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)]))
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
        try await link.send(8, .dictionary(reply))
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
