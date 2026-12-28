import CryptoKit
import Foundation
import Network
import Security
import Synchronization
import Testing
@testable import BeaverCore

/// D107: Beaver as the Google TV phone app, against a TV's remote service on loopback (`FakeGoogleTV`). One test at a
/// time: all of them at once are a burst of TLS handshakes that the timing tests elsewhere felt.
@Suite("Google TV remote", .serialized, .timeLimit(.minutes(2)))
struct GoogleTVRemoteTests {
    private static let host = GoogleTVSetup.host

    private static func thrown(_ body: () async throws -> Void) async -> TVRemoteError? {
        do { try await body(); return nil } catch { return error as? TVRemoteError }
    }

    /// Tries `met` again and again, for what the driver notices by itself.
    private static func eventually(_ what: String, _ met: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: signalTimeout)
        while try await !met() {
            guard ContinuousClock.now < deadline else { throw NeverCame(description: what) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func soon(_ time: Duration = .seconds(30)) -> ContinuousClock.Instant { .now.advanced(by: time) }

    // MARK: Pairing

    @Test("Two calls pair: the TV shows a code, the code stores a credential, and the next key goes to the command port")
    func pairs() async throws {
        let setup = try await GoogleTVSetup.start(paired: false)
        defer { setup.stop() }
        let remote = setup.remote()
        #expect(try await remote.pair(code: nil, until: Self.soon()) == .codeShown)
        #expect(setup.keys.load(Self.host) == nil)
        #expect(setup.tv.seen.clientName == "Beaver")
        #expect(try await remote.pair(code: setup.tv.code, until: Self.soon()) == .paired(already: false))
        #expect(setup.keys.load(Self.host) == setup.tv.credential())
        #expect(setup.tv.seen.commandLinks == 0)
        // Its connection is closed: the TV took the code off.
        #expect(await remote.openPairing() == nil)

        try await remote.press(.ok)
        #expect(try await setup.tv.until("the key") { !$0.keys.isEmpty }.keys == [23])
        #expect(setup.tv.seen.pairingLinks == 1)
        await remote.disconnect()
    }

    @Test("A mistyped code is caught here: the TV hears nothing, and the right one still pairs")
    func mistypedCode() async throws {
        let setup = try await GoogleTVSetup.start(paired: false)
        defer { setup.stop() }
        let remote = setup.remote(), right = setup.tv.code
        #expect(try await remote.pair(code: nil, until: Self.soon()) == .codeShown)
        let otherStart = (right.first == "0" ? "1" : "0") + right.dropFirst()
        for code in [otherStart, "A1", right + "0", "G" + right.dropFirst(), "", "hello!"] {
            #expect(await Self.thrown { _ = try await remote.pair(code: code, until: Self.soon()) } == .codeMistyped(host: Self.host), "\(code)")
        }
        #expect(try await remote.pair(code: right, until: Self.soon()) == .paired(already: false))
        #expect(setup.tv.seen.secrets == 1)
        #expect(setup.tv.seen.pairingLinks == 1)
        await remote.disconnect()
    }

    @Test("A code that could be right and isn't goes to the TV: its refusal is wrongCode and ends the pairing",
          arguments: [false, true])
    func wrongCode(_ closesWithoutAWord: Bool) async throws {
        let setup = try await GoogleTVSetup.start(paired: false)
        defer { setup.stop() }
        if closesWithoutAWord { setup.tv.update { $0.closesAt = .secret } }
        let remote = setup.remote()
        #expect(try await remote.pair(code: nil, until: Self.soon()) == .codeShown)
        let wrong = FakeGoogleTV.code([0x12, 0x34])
        #expect(await Self.thrown { _ = try await remote.pair(code: wrong, until: Self.soon()) } == .wrongCode(host: Self.host))
        #expect(setup.tv.seen.secrets == 1)
        #expect(setup.keys.load(Self.host) == nil)
        #expect(await Self.thrown { _ = try await remote.pair(code: setup.tv.code, until: Self.soon()) } == .noPairingWaiting(host: Self.host))
        await remote.disconnect()
    }

    @Test("A code with no pairing waiting: none started, the TV closed it, or Beaver let it go")
    func noPairingWaiting() async throws {
        let setup = try await GoogleTVSetup.start(paired: false)
        defer { setup.stop() }
        let remote = setup.remote(), none = TVRemoteError.noPairingWaiting(host: Self.host)
        #expect(await Self.thrown { _ = try await remote.pair(code: setup.tv.code, until: Self.soon()) } == none)
        _ = try await remote.pair(code: nil, until: Self.soon())
        setup.tv.dropConnections()
        try await Self.eventually("The driver didn't notice the TV closed the pairing") { await remote.openPairing() == nil }
        #expect(await Self.thrown { _ = try await remote.pair(code: setup.tv.code, until: Self.soon()) } == none)
        _ = try await remote.pair(code: nil, until: Self.soon())
        await remote.disconnect()
        #expect(await Self.thrown { _ = try await remote.pair(code: setup.tv.code, until: Self.soon()) } == none)
        #expect(setup.tv.seen.secrets == 0)
    }

    @Test("A code in lower case with a space pairs, and so does one that came as a number without its zeros")
    func codeForms() async throws {
        let setup = try await GoogleTVSetup.start(paired: false)
        defer { setup.stop() }
        let remote = setup.remote()
        _ = try await remote.pair(code: nil, until: Self.soon())
        let code = setup.tv.code.lowercased()
        #expect(try await remote.pair(code: " \(code.prefix(3)) \(code.suffix(3))", until: Self.soon()) == .paired(already: false))

        // A nonce of digits whose code starts with a zero and has no letter: some 400 of the 10,000 do.
        let nonce = try #require((0..<10_000).lazy.map { n in [UInt8(String(n / 100), radix: 16)!, UInt8(String(n % 100), radix: 16)!] }
            .first { FakeGoogleTV.code($0).wholeMatch(of: /0[0-9]{5}/) != nil })
        setup.tv.update { $0.nonce = nonce; $0.known = [] }
        setup.keys.remove(Self.host)
        await remote.disconnect()
        _ = try await remote.pair(code: nil, until: Self.soon())
        #expect(try await remote.pair(code: String(Int(setup.tv.code)!), until: Self.soon()) == .paired(already: false))
        await remote.disconnect()
    }

    @Test("A TV that still knows Beaver shows no code; one that forgot it is notPaired, and pair pairs it anew")
    func alreadyPairedAndForgotten() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote()
        #expect(try await remote.pair(code: nil, until: Self.soon()) == .paired(already: true))
        #expect(setup.tv.seen.pairingLinks == 0)
        await remote.disconnect()

        setup.tv.update { $0.known = [] }
        #expect(await Self.thrown { try await remote.press(.ok) } == .notPaired(host: Self.host, driver: "googletv"))
        // Kept: a TV may hang up for another reason.
        #expect(setup.keys.load(Self.host) != nil)
        #expect(try await remote.pair(code: nil, until: Self.soon()) == .codeShown)
        #expect(try await remote.pair(code: setup.tv.code, until: Self.soon()) == .paired(already: false))
        try await remote.press(.ok)
        #expect(try await setup.tv.until("the key") { !$0.keys.isEmpty }.keys == [23])
        await remote.disconnect()
    }

    /// With TLS 1.3 Beaver's side of the handshake is done before the TV refuses; with 1.2 the handshake fails.
    @Test("A TV that refuses Beaver's certificate in the TLS handshake is notPaired too", arguments: [tls_protocol_version_t.TLSv12, .TLSv13])
    func refusedInTLS(_ version: tls_protocol_version_t) async throws {
        let setup = try await GoogleTVSetup.start(version: version)
        defer { setup.stop() }
        setup.tv.update { $0.known = []; $0.refusesInTLS = true }
        let remote = setup.remote()
        #expect(await Self.thrown { try await remote.press(.ok) } == .notPaired(host: Self.host, driver: "googletv"))
        setup.tv.update { $0.known = [FakeGoogleTV.client.certificateDER] }
        try await remote.press(.ok)
        _ = try await setup.tv.until("the key") { $0.keys == [23] }
        await remote.disconnect()
    }

    @Test("A TV that closes or goes silent before it shows a code", arguments: [FakeGoogleTV.Stage.request, .options, .configuration])
    func pairingBreaksOff(_ stage: FakeGoogleTV.Stage) async throws {
        let setup = try await GoogleTVSetup.start(paired: false)
        defer { setup.stop() }
        setup.tv.update { $0.closesAt = stage }
        let remote = setup.remote()
        #expect(await Self.thrown { _ = try await remote.pair(code: nil, until: Self.soon()) }
                == .unreachable(host: Self.host, reason: "the TV closed the connection"))
        #expect(await remote.openPairing() == nil)
        guard stage == .configuration else { return }
        setup.tv.update { $0.closesAt = nil; $0.silentAt = stage }
        #expect(await Self.thrown { _ = try await remote.pair(code: nil, until: Self.soon(.seconds(2))) } == .noAnswer(what: "the pairing request"))
        #expect(await remote.openPairing() == nil)
    }

    @Test("A new pairing replaces the one that waited: its code is the one that counts")
    func newerPairing() async throws {
        let setup = try await GoogleTVSetup.start(paired: false)
        defer { setup.stop() }
        let remote = setup.remote()
        _ = try await remote.pair(code: nil, until: Self.soon())
        setup.tv.update { $0.nonce = [0x5C, 0x77] }
        _ = try await remote.pair(code: nil, until: Self.soon())
        _ = try await setup.tv.until("the first pairing's end") { $0.closedPairings == 1 }
        #expect(try await remote.pair(code: setup.tv.code, until: Self.soon()) == .paired(already: false))
        await remote.disconnect()
    }

    // MARK: Connection

    @Test("Beaver answers the TV with the features both have, and sends nothing before the TV is ready")
    func handshake() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        // Voice (8) is the TV's alone; Beaver's volume (64) isn't there.
        setup.tv.update { $0.features = 1 | 2 | 4 | 8 | 32 | 512; $0.starts = false }
        let remote = setup.remote()
        let press = Task { try await remote.press(.home) }
        let seen = try await setup.tv.until("the answer to set_active") { !$0.active.isEmpty }
        #expect(seen.configured == [551] && seen.active == [551])
        // Beaver has answered this ping, so it isn't stuck; no key went out all the same.
        try await setup.tv.sync()
        #expect(setup.tv.seen.keys.isEmpty)
        setup.tv.send(FakeGoogleTV.started)
        try await press.value
        #expect(try await setup.tv.until("the key") { !$0.keys.isEmpty }.keys == [3])
        await remote.disconnect()
    }

    @Test("A TV that never says it is ready runs into the hold's budget")
    func neverReady() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        setup.tv.update { $0.starts = false }
        let remote = setup.remote(ready: .seconds(2))
        #expect(await Self.thrown { try await remote.press(.ok) } == .noAnswer(what: "the connection"))
        #expect(setup.tv.seen.keys.isEmpty)
    }

    @Test("Pings are answered with their own number, also while no call runs")
    func pings() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote()
        try await remote.press(.ok)
        for value in [0, 7, 300] { setup.tv.send(FakeGoogleTV.ping(value)) }
        #expect(try await setup.tv.until("three pongs") { $0.pongs.count == 3 }.pongs == [0, 7, 300])
        await remote.disconnect()
    }

    @Test("A TV that falls silent is let go, and the next call connects again")
    func silence() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote(silence: .milliseconds(200))
        try await remote.press(.ok)
        _ = try await setup.tv.until("the end of the silent connection") { $0.closedCommands == 1 }
        try await remote.press(.back)
        _ = try await setup.tv.until("the second key") { $0.keys == [23, 4] && $0.commandLinks == 2 }
        await remote.disconnect()
    }

    @Test("Another certificate than the one paired is certificateChanged: nothing is sent, and pair starts over")
    func changedCertificate() async throws {
        // This address answers with a certificate that isn't the paired TV's.
        let setup = try await GoogleTVSetup.start(impostor: true)
        defer { setup.stop() }
        setup.keys.save(GoogleTVRemote.credential(FakeGoogleTV.client, tv: FakeGoogleTV.identity.certificateDER), for: Self.host)
        let remote = setup.remote()
        #expect(await Self.thrown { try await remote.press(.ok) } == .certificateChanged(host: Self.host))
        #expect(setup.tv.seen.commandLinks == 0 && setup.tv.seen.commands == 0)

        let remotes = setup.remotes()
        #expect(try await remotes.pair(Self.host, driver: "googletv", timeout: .seconds(30))
                == .codeNeeded(RemoteInfo(driver: "googletv", host: Self.host, model: nil, osVersion: nil)))
        guard case .paired = try await remotes.pair(Self.host, code: setup.tv.code, timeout: .seconds(30)) else {
            Issue.record("not paired")
            return
        }
        #expect(setup.keys.load(Self.host)?.certSHA256 == RemoteTLS.fingerprint(FakeGoogleTV.client.certificateDER))
        await remotes.cancelPairing(Self.host)
    }

    @Test("A dropped connection is made again by the next call; without a credential, or with one that can't be read, it is notPaired")
    func reconnects() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote()
        try await remote.press(.ok)
        setup.tv.dropConnections()
        // A key sent before the driver sees the close is lost: the TV acknowledges none.
        try await Self.eventually("The driver didn't connect again") {
            _ = await Self.thrown { try await remote.press(.back) }
            return setup.tv.seen.keys.contains(4)
        }
        #expect(setup.tv.seen.commandLinks == 2)
        await remote.disconnect()

        let notPaired = TVRemoteError.notPaired(host: Self.host, driver: "googletv")
        setup.keys.save(RemoteCredential(driver: "googletv", clientKey: "junk", certSHA256: "00"), for: Self.host)
        #expect(await Self.thrown { try await remote.press(.ok) } == notPaired)
        #expect(setup.keys.load(Self.host) == nil)
        #expect(await Self.thrown { try await remote.press(.ok) } == notPaired)
        #expect(setup.tv.seen.commandLinks == 2)
    }

    // MARK: Keys

    @Test("Every key goes out as Android's code, pressed and let go; EXIT has none")
    func keys() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote()
        for key in remote.keys { try await remote.press(key) }
        let codes = remote.keys.compactMap(AndroidRemote.keyCode)
        #expect(codes.count == RemoteKey.allCases.count - 1)
        let seen = try await setup.tv.until("every key") { $0.keys.count >= codes.count }
        #expect(seen.keys == codes)
        #expect(Set(seen.directions) == [3])
        #expect(await Self.thrown { try await remote.press(.exit) }
                == .unsupported(what: "Android has no EXIT key", instead: "Press BACK, or HOME to leave the app"))
        try await remote.erase(3)
        try await remote.erase(0)
        try await remote.enter()
        #expect(try await setup.tv.until("Backspaces and Enter") { $0.keys.count >= codes.count + 4 }.keys.suffix(4) == [67, 67, 67, 66])
        await remote.disconnect()
    }

    @Test("A long press is START_LONG, then END_LONG, and a cancelled one ends at once; the next key is a short one")
    func longPress() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote()
        guard case .held(let time) = try await remote.longPress(.ok, for: .milliseconds(500)) else { Issue.record("not held"); return }
        #expect(time >= .milliseconds(500))
        let first = try await setup.tv.until("both halves") { $0.keys.count == 2 }
        #expect(first.keys == [23, 23] && first.directions == [1, 2])

        // A minute: only the cancel can end it in time.
        try await KeyHold.$limits.withValue(.init(longest: .seconds(60))) {
            let press = Task { try await remote.longPress(.right, for: .seconds(60)) }
            _ = try await setup.tv.until("START_LONG") { $0.keys.count == 3 }
            press.cancel()
            _ = try await setup.tv.until("END_LONG") { $0.keys.count == 4 }
            guard case .held = try await press.value else { Issue.record("not held"); return }
        }
        try await remote.press(.ok)
        let all = try await setup.tv.until("the short key") { $0.keys.count == 5 }
        #expect(all.keys == [23, 23, 22, 22, 23] && all.directions == [1, 2, 1, 2, 3] && all.commandLinks == 1)
        #expect(await Self.thrown { _ = try await remote.longPress(.exit, for: .seconds(1)) }
                == .unsupported(what: "Android has no EXIT key", instead: "Press BACK, or HOME to leave the app"))
        await remote.disconnect()
    }

    @Test("A TV gone in the middle of a long press: the key may still be down, and no END_LONG goes out on a new connection")
    func longPressLosesTheTV() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote(), tv = setup.tv
        let failure = await KeyHold.$limits.withValue(.init(wait: { _ in
            _ = try await tv.until("START_LONG") { !$0.keys.isEmpty }
            tv.dropConnections()
        })) { await Self.thrown { _ = try await remote.longPress(.ok, for: .seconds(1)) } }
        #expect(failure == .mayBeDown(what: "the OK key"))
        #expect(tv.seen.keys == [23])
        try await remote.press(.ok)
        let after = try await tv.until("the next key") { $0.keys.count == 2 }
        #expect(after.directions == [1, 3] && after.commandLinks == 2)
        await remote.disconnect()
    }

    @Test("Power off: the sleep key, while the TV says it is on; once it says it isn't, nothing")
    func powerOff() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote()
        #expect(try await remote.powerOff())
        #expect(try await setup.tv.until("the sleep key") { !$0.keys.isEmpty }.keys == [223])
        // It says so again when that changes, on the same connection.
        setup.tv.send(FakeGoogleTV.stopped)
        try await setup.tv.sync()
        #expect(try await !remote.powerOff())
        setup.tv.send(FakeGoogleTV.started)
        try await setup.tv.sync()
        #expect(try await remote.powerOff())
        #expect(try await setup.tv.until("the second sleep key") { $0.keys.count == 2 }.commandLinks == 1)
        await remote.disconnect()

        // Off from the start: it takes commands all the same.
        setup.tv.update { $0.starts = false; $0.afterStart = [FakeGoogleTV.stopped] }
        #expect(try await !remote.powerOff())
        try await remote.press(.home)
        #expect(try await setup.tv.until("Home") { $0.keys.count == 3 }.keys == [223, 223, 3])
        await remote.disconnect()
    }

    @Test("A TV whose service takes no keys, text or links is refused before anything goes out")
    func missingFeatures() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        setup.tv.update { $0.features = 1 }
        let remote = setup.remote()
        for (kind, call) in [("keys", { try await remote.press(.ok) }), ("keys", { try await remote.erase(1) }),
                             ("keys", { try await remote.type("", replace: true) }), ("text", { try await remote.type("hi", replace: false) }),
                             ("app links", { try await remote.launch("com.x.y") })] as [(String, () async throws -> Void)] {
            guard case .refused(_, let text)? = await Self.thrown(call) else { Issue.record("\(kind) not refused"); continue }
            #expect(text.contains("takes no \(kind) ") && text.contains("Android TV Remote Service"))
            #expect(TVText.clean(text) == text, "cut short")
        }
        try await setup.tv.sync()
        #expect(setup.tv.seen.keys.isEmpty && setup.tv.seen.links.isEmpty && setup.tv.seen.edits.isEmpty)
        await remote.disconnect()
    }

    // MARK: Text

    /// `remote.py`: an app message sets both counters, a keyboard's the field's, an edit only those not known yet.
    @Test("Text goes in with the counters the TV gave, by the reference's precedence")
    func counters() async throws {
        let app = FakeGoogleTV.app("com.x.y", counter: 5, field: (7, "")), bare = FakeGoogleTV.app("com.x.y", counter: 0, field: nil)
        let keyboard = FakeGoogleTV.keyboard(9, ""), edit = FakeGoogleTV.edit(3, 4)
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        for (messages, counters, named) in [
            ([app], [5, 7], true), ([keyboard], [0, 9], true), ([edit], [3, 4], true),
            ([edit, app], [5, 7], true), ([app, edit], [5, 7], true), ([app, keyboard], [5, 9], true), ([keyboard, edit], [3, 9], true),
            ([edit, FakeGoogleTV.edit(6, 8)], [6, 8], true),
            // An app without a field: what was known is gone, and an edit fills it in again.
            ([app, bare], [0, 0], false), ([app, bare, edit], [3, 4], true),
            ([], [0, 0], false),
        ] as [([Data], [Int], Bool)] {
            setup.tv.update { $0.beforeStart = messages }
            let before = setup.tv.seen.edits.count
            let remote = setup.remote()
            // Typed all the same when the TV named no field, but nobody can say where it went.
            #expect(await Self.thrown { try await remote.type("a\u{1F600}", replace: false) } == (named ? nil : .unconfirmed(what: "the text")))
            let seen = try await setup.tv.until("the text") { $0.edits.count > before }
            #expect(seen.edits.last == .init(counter: counters[0], field: counters[1], insert: 1, start: 3, end: 3, text: "a\u{1F600}"))
            #expect(seen.keys.isEmpty)
            await remote.disconnect()
        }
    }

    @Test("The app named at once and its field a moment later: the first text on a connection waits for the field")
    func fieldAfterApp() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        setup.tv.update { $0.beforeStart = [FakeGoogleTV.app("com.x.y", counter: 5, field: nil)] }
        let remote = setup.remote(settle: .seconds(1))
        let typing = Task { try await remote.type("hi", replace: false) }
        _ = try await setup.tv.until("the connection") { !$0.active.isEmpty }
        try await Task.sleep(for: .milliseconds(50))
        setup.tv.send(FakeGoogleTV.keyboard(9, ""))
        try await typing.value
        #expect(try await setup.tv.until("the text") { !$0.edits.isEmpty }.edits.map { [$0.counter, $0.field] } == [[5, 9]])
        await remote.disconnect()
    }

    @Test("replace clears as many characters as the TV says the field holds, 200 when it doesn't say or may be wrong by now")
    func replace() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        setup.tv.update { $0.beforeStart = [FakeGoogleTV.app("com.x.y", counter: 5, field: (7, "abcd"))] }
        let remote = setup.remote()
        func cleared(_ count: Int) -> [Int] { [123] + Array(repeating: 67, count: count) }
        try await remote.type("new", replace: true)
        var seen = try await setup.tv.until("the text") { $0.edits.count == 1 }
        #expect(seen.keys == cleared(4))

        // Beaver changed the field and the TV said nothing since.
        try await remote.type("", replace: true)
        seen = try await setup.tv.until("the second clearing") { $0.keys.count >= 206 }
        #expect(seen.keys == cleared(4) + cleared(AndroidRemote.clearCount))
        #expect(seen.edits.count == 1)

        setup.tv.send(FakeGoogleTV.keyboard(7, "xy"))
        try await setup.tv.sync()
        try await remote.type("", replace: true)
        seen = try await setup.tv.until("the third clearing") { $0.keys.count >= 209 }
        #expect(seen.keys.suffix(3) == cleared(2)[...])
        // Nothing to do.
        try await remote.type("", replace: false)
        await remote.disconnect()
    }

    @Test("replace sends no backspaces to a field the TV described as empty; after 200 of them the text waits until the TV is through")
    func replaceWaits() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        setup.tv.update { $0.beforeStart = [FakeGoogleTV.app("com.x.y", counter: 5, field: (7, ""))] }
        let remote = setup.remote(keyTime: .milliseconds(2))
        try await remote.type("new", replace: true)
        var seen = try await setup.tv.until("the text") { $0.edits.count == 1 }
        #expect(seen.keys.isEmpty)

        // Beaver changed the field and the TV said nothing since: 200 backspaces, which a text sent at once would overtake.
        let took = try await ContinuousClock().measure { try await remote.type("more", replace: true) }
        seen = try await setup.tv.until("the second text") { $0.edits.count == 2 }
        #expect(seen.keys.count == 1 + AndroidRemote.clearCount)
        #expect(took >= .milliseconds(2 * AndroidRemote.clearCount), "\(took)")

        // Across calls too: the keys of one, the text of the next.
        try await remote.erase(100)
        let next = try await ContinuousClock().measure { try await remote.type("x", replace: false) }
        #expect(next >= .milliseconds(150), "\(next)")
        await remote.disconnect()

        // Cancelled while the TV works through the keys: the text would overtake them, so none goes out.
        setup.tv.update { $0.beforeStart = [FakeGoogleTV.app("com.x.y", counter: 5, field: nil)] }
        let slow = setup.remote(keyTime: .milliseconds(10))
        let edits = setup.tv.seen.edits.count, keys = setup.tv.seen.keys.count
        let typing = Task { await Self.thrown { try await slow.type("late", replace: true) } }
        _ = try await setup.tv.until("the backspaces") { $0.keys.count > keys }
        typing.cancel()
        #expect(await typing.value == .unconfirmed(what: "the text"))
        try await Task.sleep(for: .milliseconds(100))
        #expect(setup.tv.seen.edits.count == edits)
        await slow.disconnect()
    }

    @Test("After clearing, the text waits for what the TV says of the field: the new counters are used")
    func settles() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        setup.tv.update {
            $0.beforeStart = [FakeGoogleTV.app("com.x.y", counter: 5, field: (7, "a"))]
            $0.onKey = [67: [FakeGoogleTV.app("com.x.y", counter: 6, field: (8, ""))]]
        }
        let remote = setup.remote(settle: .seconds(1))
        try await remote.type("b", replace: true)
        #expect(try await setup.tv.until("the text") { !$0.edits.isEmpty }.edits.map { [$0.counter, $0.field] } == [[6, 8]])
        await remote.disconnect()
    }

    @Test("A connection that dies under the text is unconfirmed, and the text is in no error")
    func textLost() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        setup.tv.update { $0.beforeStart = [FakeGoogleTV.app("com.x.y", counter: 5, field: (7, ""))]; $0.closesOnText = true }
        let remote = setup.remote(settle: .seconds(1))
        #expect(await Self.thrown { try await remote.type("s3cret", replace: false) } == .unconfirmed(what: "the text"))
        let long = await Self.thrown { try await remote.type(String(repeating: "s3cret", count: 4_000), replace: false) }
        #expect(long == .unsupported(what: "The text is too long for a Google TV's remote", instead: "Type it in parts"))
        #expect(setup.tv.seen.edits.count == 1)
        await remote.disconnect()
    }

    @Test("What the TV says of its field after a text decides: it holds the text, it doesn't, or the TV says nothing")
    func typedOrNot() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        setup.tv.update { $0.beforeStart = [FakeGoogleTV.app("com.x.y", counter: 5, field: (7, "old"))] }
        let app = FakeGoogleTV.app("com.x.y", counter: 6, field: (8, "oldhi")), keyboard = FakeGoogleTV.keyboard(8, "oldhi")
        for (said, held) in [
            ([app], true), ([keyboard], true), ([FakeGoogleTV.edit(6, 8, text: "hi")], true),
            // The last word counts.
            ([FakeGoogleTV.keyboard(8, "old"), keyboard], true),
            ([FakeGoogleTV.keyboard(8, "old")], nil), ([keyboard, FakeGoogleTV.keyboard(8, "x")], nil),
            // No text on the wire: nothing said.
            ([], false), ([FakeGoogleTV.keyboard(8, ""), FakeGoogleTV.edit(6, 8)], false),
        ] as [([Data], Bool?)] {
            setup.tv.update { $0.onText = said }
            let remote = setup.remote(settle: .milliseconds(500))
            var result: Bool?
            let error = await Self.thrown { result = try await remote.type("hi", replace: false) }
            #expect(result == held && error == (held == nil ? .unconfirmed(what: "the text") : nil), "\(said.map(hex)): \(String(describing: result))")
            await remote.disconnect()
        }
        // The field held it before, and is as it was: nothing went in.
        setup.tv.update { $0.beforeStart = [keyboard]; $0.onText = [keyboard] }
        let remote = setup.remote(settle: .milliseconds(500))
        #expect(await Self.thrown { try await remote.type("hi", replace: false) } == .unconfirmed(what: "the text"))
        await remote.disconnect()
    }

    @Test("remote_type says typed only when the TV showed the text in its field")
    func toolsType() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        setup.tv.update { $0.beforeStart = [FakeGoogleTV.app("com.x.y", counter: 5, field: (7, ""))]; $0.onText = [FakeGoogleTV.keyboard(7, "s3cret")] }
        let tools = try setup.tools(settle: .milliseconds(500))
        let arguments: JSON = ["host": .string(Self.host), "text": "s3cret", "replace": true]
        let typed = try await tools("remote_type", arguments)
        #expect(typed["structuredContent"]?["confirmedByTV"] == true)
        #expect(Self.text(typed).hasPrefix("Typed 6 character(s) on "), "\(Self.text(typed))")

        setup.tv.update { $0.onText = [] }
        let sent = try await tools("remote_type", arguments)
        #expect(sent["isError"] == false && sent["structuredContent"]?["confirmedByTV"] == false)
        #expect(Self.text(sent).hasPrefix("Sent 6 character(s) to ") && !Self.text(sent).contains("Typed"), "\(Self.text(sent))")
        #expect(Self.text(sent).contains("The TV didn't confirm") && Self.text(sent).contains("another remote"), "\(Self.text(sent))")

        setup.tv.update { $0.onText = [FakeGoogleTV.keyboard(7, "other")] }
        let lost = try await tools("remote_type", arguments)
        #expect(lost["isError"] == true)
        #expect(Self.text(lost).contains(TVRemoteError.unconfirmed(what: "the text").localizedDescription), "\(Self.text(lost))")
        for result in [typed, sent, lost] { #expect(!result.text.contains("s3cret")) }
    }

    // MARK: Apps and info

    @Test("The app in front is the last one the TV named, waited for a moment on a new connection; words that are no package don't count")
    func foregroundApp() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        setup.tv.update { $0.afterStart = [FakeGoogleTV.app("com.x.y", counter: 1, field: nil)] }
        let remote = setup.remote(settle: .seconds(1))
        #expect(try await remote.foregroundApp() == "com.x.y")
        for (said, app) in [("com.x.z", "com.x.z"), ("", "com.x.z"), ("not a package", "com.x.z")] {
            setup.tv.send(FakeGoogleTV.app(said, counter: 1, field: nil))
            try await setup.tv.sync()
            #expect(try await remote.foregroundApp() == app)
        }
        await remote.disconnect()

        setup.tv.update { $0.afterStart = [] }
        let quiet = setup.remote()
        #expect(try await quiet.foregroundApp() == nil)
        await quiet.disconnect()
    }

    @Test("An app starts by its package, a link goes as it is, garbage is refused here")
    func launch() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote()
        try await remote.launch("com.x.y")
        try await remote.launch("https://example.com/show/1")
        #expect(try await setup.tv.until("two links") { $0.links.count == 2 }.links == ["market://launch?id=com.x.y", "https://example.com/show/1"])
        guard case .refused(let what, let text)? = await Self.thrown({ try await remote.launch("no\napp") }) else {
            Issue.record("not refused")
            return
        }
        #expect(what == "\"no app\"" && text.hasSuffix("so Beaver sent nothing"))
        #expect(TVText.clean(text) == text, "cut short")
        try await setup.tv.sync()
        #expect(setup.tv.seen.links.count == 2)
        await remote.disconnect()
    }

    @Test("A launch is confirmed by the app that comes to the front, and by nothing else")
    func launchIsWatched() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        func app(_ package: String) -> Data { FakeGoogleTV.app(package, counter: 1, field: nil) }
        setup.tv.update { $0.beforeStart = [app("com.x.home")] }
        // One that is confirmed doesn't wait for the end of the watch.
        for (id, said, confirmed, front) in [
            ("com.example.app", ["com.x.splash", "com.example.app"], true, "com.example.app"),
            ("com.example.app", [], false, "com.x.home"), ("com.example.app", ["com.x.store"], false, "com.x.store"),
            ("https://example.com/1", ["com.example.app"], true, "com.example.app"), ("https://example.com/1", [], false, "com.x.home"),
            ("https://example.com/1", ["com.x.home"], false, "com.x.home"),
            // In front already: true at once, and `changed` says that no launch was seen.
            ("com.x.home", [], true, "com.x.home"),
        ] as [(String, [String], Bool, String)] {
            setup.tv.update { $0.onLink = said.map(app) }
            let remote = setup.remote(settle: .milliseconds(200), launchWatch: confirmed ? .seconds(60) : .milliseconds(300))
            let seen = try await remote.launch(id)
            #expect(seen?.confirmed == confirmed && seen?.foreground == front && seen?.changed == (front != "com.x.home"), "\(id) \(said): \(String(describing: seen))")
            await remote.disconnect()
        }

        // No app named before the launch: the first one named may have been there all along.
        setup.tv.update { ($0.beforeStart, $0.onLink) = ([], [app("com.x.home")]) }
        let unnamed = setup.remote(settle: .milliseconds(200), launchWatch: .milliseconds(300))
        let late = try await unnamed.launch("https://example.com/1")
        #expect(late?.confirmed == false && late?.changed == false && late?.foreground == "com.x.home", "\(String(describing: late))")
        await unnamed.disconnect()
        setup.tv.update { $0.beforeStart = [app("com.x.home")] }

        let remote = setup.remote(settle: .milliseconds(200), launchWatch: .seconds(60))
        let links = setup.tv.seen.links.count
        // A TV that hangs up during the watch: the watch goes on over a new connection, where the app comes to the front.
        let launching = Task { try await remote.launch("com.example.app") }
        _ = try await setup.tv.until("the link") { $0.links.count > links }
        setup.tv.update { $0.beforeStart = [app("com.example.app")] }
        setup.tv.dropConnections()
        let after = try await launching.value
        #expect(after?.confirmed == true && after?.foreground == "com.example.app", "\(String(describing: after))")
        await remote.disconnect()

        // The same with the old app still in front, or none named on the new connection (a link): not confirmed, with the
        // reason, and never "changed" for an app that wasn't told.
        for (asked, named) in [("com.example.app", "com.x.home"), ("https://example.com/x", nil)] as [(String, String?)] {
            setup.tv.update { $0.beforeStart = [app("com.x.home")] }
            let short = setup.remote(settle: .milliseconds(200), launchWatch: .seconds(2))
            let sent = setup.tv.seen.links.count
            let hung = Task { try await short.launch(asked) }
            _ = try await setup.tv.until("the link") { $0.links.count > sent }
            setup.tv.update { $0.beforeStart = named.map { [app($0)] } ?? [] }
            setup.tv.dropConnections()
            let still = try await hung.value
            #expect(still?.confirmed == false && still?.changed == false && still?.foreground == named
                    && still?.hint.contains("ended the connection") == true, "\(asked): \(String(describing: still))")
            await short.disconnect()
        }

        // Gone for good: unconfirmed.
        setup.tv.update { $0.beforeStart = [app("com.x.home")] }
        let last = setup.remote(ready: .milliseconds(600), settle: .milliseconds(200), launchWatch: .seconds(60))
        let count = setup.tv.seen.links.count
        let lost = Task { await Self.thrown { try await last.launch("com.example.app") } }
        _ = try await setup.tv.until("the link") { $0.links.count > count }
        setup.stop()
        #expect(await lost.value == .unconfirmed(what: "the launch of com.example.app"))
        await last.disconnect()
    }

    @Test("remote_app says Launched only when the TV showed it, else what is in front and what works instead")
    func toolsLaunch() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        func app(_ package: String) -> Data { FakeGoogleTV.app(package, counter: 1, field: nil) }
        setup.tv.update { $0.beforeStart = [app("com.x.home")] }
        let tools = try setup.tools(settle: .milliseconds(200), launchWatch: .milliseconds(300))
        func launch(_ id: String) async throws -> JSON {
            try await tools("remote_app", ["host": .string(Self.host), "action": "launch", "appId": .string(id)])
        }
        let nothing = try await launch("com.example.app"), said = Self.text(nothing)
        #expect(nothing["isError"] == false && nothing["structuredContent"]?["confirmed"] == false)
        #expect(nothing["structuredContent"]?["foreground"] == "com.x.home")
        #expect(!said.contains("Launched") && said.contains("com.x.home is still in front"), "\(said)")
        #expect(said.contains("Play Store") && said.contains("scheme_build") && said.contains("remote_pair(driver: \"androidtv\")"), "\(said)")

        let link = try await launch("https://example.com/1")
        #expect(link["structuredContent"]?["confirmed"] == false && !Self.text(link).contains("Play Store"), "\(Self.text(link))")

        setup.tv.update { $0.onLink = [app("com.example.app")] }
        let launched = try await launch("com.example.app")
        #expect(launched["structuredContent"]?["confirmed"] == true)
        #expect(Self.text(launched).contains("Launched com.example.app on ") && Self.text(launched).contains(": com.example.app is in front."),
                "\(Self.text(launched))")
    }

    @Test("What the service can't do names the remote that can, and touches no network")
    func unsupported() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote()
        for call in [{ _ = try await remote.apps() }, { try await remote.close("com.x.y") }, { _ = try await remote.screenshot() }]
            as [() async throws -> Void] {
            guard case .unsupported(_, let instead)? = await Self.thrown(call) else { Issue.record("supported?"); continue }
            #expect(instead.contains("Network debugging") && instead.contains("remote_pair(driver: \"androidtv\")"))
        }
        #expect(setup.tv.seen.commandLinks == 0)
    }

    @Test("The model is the TV's own word, on one line")
    func info() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        setup.tv.update { $0.model = "Fake\nTV" }
        let remote = setup.remote()
        #expect(try await remote.info() == RemoteInfo(driver: "googletv", host: Self.host, model: "Fake TV", osVersion: nil))
        await remote.disconnect()
    }

    // MARK: Probing

    @Test("A probe looks at the TV's certificate and goes: the TV gets no message and shows nothing")
    func probe() async throws {
        let setup = try await GoogleTVSetup.start(paired: false)
        defer { setup.stop() }
        #expect(await setup.remote().probe() == nil)
        // A whole pairing after it: had the probe's connection said anything, it would be there by now.
        let remote = setup.remote()
        _ = try await remote.pair(code: nil, until: Self.soon())
        #expect(setup.tv.seen.pairingLinks == 1 && setup.tv.seen.pairingMessages == 3)
        await remote.disconnect()
    }

    @Test("No remote service: a closed port, and a port where something else answers")
    func probeFindsNothing() async throws {
        let none = TVRemoteError.noRemote(host: Self.host, driver: "googletv")
        let closed = GoogleTVRemote.Setup(pairingPort: TestPort.next(), port: TestPort.next(), from: GoogleTVSetup.from)
        #expect(await GoogleTVRemote(host: Self.host, keys: MemoryRemoteKeyStore(), timing: GoogleTVSetup.timing(), setup: closed).probe() == none)

        let (server, port) = try await listeningServer()
        let other = GoogleTVRemote.Setup(pairingPort: port, port: port, from: GoogleTVSetup.from)
        let problem = await GoogleTVRemote(host: Self.host, keys: MemoryRemoteKeyStore(), timing: GoogleTVSetup.timing(ready: .seconds(3)), setup: other).probe()
        #expect(problem != nil)
        await server.stop()
    }

    // MARK: Which of the two Android remotes

    @Test("Where both answer, ADB is the one without a driver named, and this one with; where only this one does, it is this one")
    func detection() async throws {
        let setup = try await GoogleTVSetup.start(paired: false)
        let adb = try await FakeADB.start()
        defer { setup.stop(); adb.stop() }
        let both = setup.remotes(with: [.androidTV(port: adb.port)])
        #expect(await both.detect(Self.host).map(\.id) == ["androidtv"])
        #expect(try await both.resolve(Self.host, nil).id == "androidtv")
        #expect(try await both.resolve(Self.host, "googletv").id == "googletv")
        #expect(await both.driver(forSession: "android_tv", at: Self.host)?.id == "androidtv")

        let one = setup.remotes(with: [.androidTV(port: TestPort.next())])
        #expect(await one.detect(Self.host).map(\.id) == ["googletv"])
        #expect(try await one.resolve(Self.host, nil).id == "googletv")
        #expect(await one.driver(forSession: "android_tv", at: Self.host)?.id == "googletv")
        #expect(setup.tv.seen.pairingMessages == 0)
    }

    @Test("Android TV names no remote by itself: the credential does, then the list, then who answers, then ADB")
    func platformRule() async throws {
        let keys = MemoryRemoteKeyStore()
        // Nothing listens on either.
        let closed = GoogleTVRemote.Setup(pairingPort: TestPort.next(), port: TestPort.next(), from: GoogleTVSetup.from)
        let remotes = TVRemotes(keys: keys, drivers: [.lg(urls: { _ in [] }), .androidTV(port: TestPort.next()), .googleTV(closed)])
        func picked(_ platform: String?) async throws -> String? { try await remotes.driver(for: Self.host, platform: platform, explicit: nil)?.id }

        #expect(try await picked("android_tv") == nil)
        #expect(try await picked("lg_tv") == "lg")
        #expect(await remotes.driver(forSession: "android_tv", at: Self.host)?.id == "androidtv")
        #expect(await remotes.driver(forSession: "lg_tv", at: Self.host)?.id == "lg")
        #expect(await remotes.driver(forSession: "ios", at: Self.host) == nil)
        #expect(await remotes.driver(forSession: nil, at: Self.host) == nil)
        for id in ["googletv", "androidtv"] {
            keys.save(RemoteCredential(driver: id, clientKey: "k"), for: Self.host)
            #expect(try await picked("android_tv") == id)
            #expect(try await picked("Android_TV") == id)
            #expect(try await picked(nil) == id)
            #expect(await remotes.driver(forSession: "android_tv", at: Self.host)?.id == id)
        }
        // Another kind's credential says nothing about an Android TV.
        keys.save(RemoteCredential(driver: "lg", clientKey: "k"), for: Self.host)
        #expect(try await picked("android_tv") == nil)
    }

    // MARK: Beaver's tools

    /// Beaver's tools, and an Android TV app's live session from `address`, where only this Google TV answers.
    private struct Tools {
        static let address = "192.0.2.10"
        let setup: GoogleTVSetup, store: LogStore, server: MCPServer, device: JSON
        let adb = FakeRemoteDriver.Log(), lg = RemoteToolsTests.Asked()

        init(_ setup: GoogleTVSetup) async throws {
            self.setup = setup
            store = try LogStore(source: .inMemory)
            adb.update { $0.answers = false }
            // The real ADB driver would go looking for `address` on the network.
            let others = [RemoteDriver.lg(urls: { [lg] in lg.add($0); return [] }),
                          FakeRemoteDriver.driver(id: "google-tools-adb", platforms: ["android_tv"], log: adb)]
            let ui = FakeUI(), devices = FakeDevice()
            let session = try await store.createSession(source: .live)
            try await store.setSessionDeviceInfo(id: session.id, appName: "Alpha", appVersion: "1.0", deviceModel: nil,
                                                 platform: "android_tv", osVersion: nil, appPackage: nil)
            ui.update { $0.liveSessionIds.append(session.id) }
            devices.hosts[session.id] = Self.address
            device = .string(String(session.id))
            server = MCPServer(tools: BeaverTools.all,
                               context: makeContext(store, fakeUI: ui, device: devices, remotes: setup.remotes(with: others, address: GoogleTVSetup.host)),
                               journal: AgentJournal(store: store))
        }

        func call(_ tool: String, _ arguments: [String: JSON] = [:], onDevice: Bool = true) async throws -> JSON {
            let arguments = onDevice ? arguments.merging(["deviceId": device]) { $1 } : arguments
            let body = JSON.object(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                    "params": ["name": .string(tool), "arguments": .object(arguments)]]).data()
            let data = try #require(await server.handle(body, client: "claude-code/2.1", protocolVersion: "2025-06-18"))
            return try #require(try JSON.parse(data)["result"])
        }
    }

    private static func text(_ result: JSON) -> String { result["content"]?.array?.first?["text"]?.string ?? "" }

    @Test("An Android TV app's TV is the kind that answers there, not the LG whose key its address still holds")
    func toolsFollowTheSession() async throws {
        let setup = try await GoogleTVSetup.start(paired: false)
        defer { setup.stop() }
        // DHCP moved the TVs: an LG TV was here.
        setup.keys.save(RemoteCredential(driver: "lg", clientKey: "K1"), for: Tools.address)
        let tools = try await Tools(setup)
        let status = try await tools.call("remote_status")
        #expect(status["structuredContent"]?["driver"] == "googletv", "\(Self.text(status))")
        #expect(status["structuredContent"]?["paired"] == false && status["structuredContent"]?["reachable"] == true)

        let row = try await tools.call("remote_status", onDevice: false)["structuredContent"]?["tvs"]?.array
        #expect(row?.count == 1 && row?.first?["paired"] == false && row?.first?["reachable"] == true, "\(String(describing: row))")

        for host in [["deviceId": tools.device], ["host": .string(Tools.address)]] as [[String: JSON]] {
            let pressed = try await tools.call("remote_press", host.merging(["keys": ["OK"]]) { $1 }, onDevice: false)
            #expect(pressed["isError"] == true)
            #expect(Self.text(pressed).contains(RemoteDriver.googleTV().texts.pairHow), "\(Self.text(pressed))")
        }
        #expect(tools.lg.all.isEmpty)
        #expect(setup.keys.load(Tools.address)?.driver == "lg")

        // Paired, its key goes to it.
        setup.tv.update { $0.known = [FakeGoogleTV.client.certificateDER] }
        setup.keys.save(setup.tv.credential(), for: Tools.address)
        let pressed = try await tools.call("remote_press", ["keys": ["OK"]])
        #expect(pressed["isError"] == false, "\(Self.text(pressed))")
        #expect(try await setup.tv.until("the key") { !$0.keys.isEmpty }.keys == [23])
        #expect(try await tools.call("remote_status")["structuredContent"]?["model"] == "Fake TV")
        #expect(!tools.adb.calls.contains("hold"))
    }

    @Test("remote_pair says which pairing it replaces and what that loses: before a code is typed, and once it is done")
    func toolsReplace() async throws {
        let setup = try await GoogleTVSetup.start(paired: false)
        let adb = try await FakeADB.start()
        defer { setup.stop(); adb.stop() }
        adb.dialog = .acceptAlways(after: .zero)
        let tools = try setup.tools(with: [.androidTV(port: adb.port)])
        func pair(_ more: [String: JSON]) async throws -> JSON {
            try await tools("remote_pair", .object(more.merging(["host": .string(Self.host)]) { $1 }))
        }

        let first = try await pair(["driver": "androidtv"])
        #expect(first["structuredContent"]?["outcome"] == "paired" && first["structuredContent"]?["replaced"] == nil, "\(Self.text(first))")
        #expect(!Self.text(first).contains("replace"))

        let shown = try await pair(["driver": "googletv"]), before = Self.text(shown)
        #expect(shown["structuredContent"]?["willReplace"] == "androidtv" && shown["structuredContent"]?["replaced"] == nil)
        #expect(before.contains("will replace the TV's pairing as Android TV (androidtv)"), "\(before)")
        #expect(before.contains("screenshots") && before.contains("the list of apps") && before.contains("package id"), "\(before)")
        #expect(setup.keys.load(Self.host)?.driver == "androidtv")

        let done = try await pair(["code": .string(setup.tv.code)])
        #expect(done["structuredContent"]?["replaced"] == "androidtv" && Self.text(done).contains("This replaced"), "\(Self.text(done))")

        let back = try await pair(["driver": "androidtv"])
        #expect(back["structuredContent"]?["replaced"] == "googletv", "\(Self.text(back))")
        #expect(Self.text(back).contains("holds the key for real") && Self.text(back).contains("no developer mode"), "\(Self.text(back))")

        let again = try await pair([:])
        #expect(again["structuredContent"]?["outcome"] == "alreadyPaired" && again["structuredContent"]?["replaced"] == nil)
    }

    @Test("The window's quiet power checks as one kind leave a pairing as the other kind waiting for its code")
    func quietCheckKeepsPairing() async throws {
        let setup = try await GoogleTVSetup.start(paired: false)
        let adb = try await FakeADB.start()
        defer { setup.stop(); adb.stop() }
        let remotes = setup.remotes(with: [.androidTV(port: adb.port)])
        _ = try await remotes.pair(Self.host, driver: "googletv", code: nil, timeout: .seconds(10))
        #expect(await remotes.power(of: Self.host, driver: "androidtv") == .unknown)
        // And the list's (D113), whichever kind the TV is saved as.
        for kind in ["androidtv", "googletv"] { #expect(await remotes.listed(Self.host, driver: kind) == .notPaired) }
        #expect(await remotes.power(of: Self.host, driver: "androidtv", keeps: false) == .unknown)
        _ = try await remotes.pair(Self.host, driver: "googletv", code: setup.tv.code, timeout: .seconds(10))
        #expect(setup.keys.load(Self.host)?.driver == "googletv")
    }

    @Test("remote_pair with a 6-character code: a mistyped one leads back to the second call, the right one pairs, neither is said")
    func toolsPair() async throws {
        let setup = try await GoogleTVSetup.start(paired: false)
        defer { setup.stop() }
        setup.tv.update { $0.nonce = [0xBE, 0xDA] }
        let tools = try await Tools(setup), right = setup.tv.code
        let mistyped = String(right.dropLast()) + "G"
        let shown = try await tools.call("remote_pair")
        #expect(shown["structuredContent"]?["outcome"] == "codeNeeded", "\(Self.text(shown))")
        #expect(Self.text(shown).contains("6 characters, 0-9 and A-F"))

        // With the driver, as the example says, and without anything but the address.
        let again = "Example: remote_pair(host: \"\(Tools.address)\", code: \"<the 6 characters>\", driver: \"googletv\")."
        let wrong = [try await tools.call("remote_pair", ["code": .string(mistyped), "driver": "googletv"]),
                     try await tools.call("remote_pair", ["code": .string(mistyped), "host": .string(Tools.address)], onDevice: false)]
        for result in wrong {
            #expect(result["isError"] == true)
            #expect(Self.text(result).contains(again), "\(Self.text(result))")
        }
        let paired = try await tools.call("remote_pair", ["code": .string(right.lowercased())])
        #expect(paired["structuredContent"]?["outcome"] == "paired", "\(Self.text(paired))")
        #expect(setup.tv.seen.pairingMessages == 4 && setup.tv.seen.secrets == 1)
        #expect(setup.keys.load(Tools.address)?.driver == "googletv")

        let rows = try await tools.store.agentActivity()
        #expect(rows.count == 4)
        for said in ([shown, paired] + wrong).map(\.text) + rows.map({ "\($0)" }) {
            for code in [right, mistyped] { #expect(said.range(of: code, options: .caseInsensitive) == nil, "\(said)") }
        }
    }

    @Test("Pairing the other way replaces the credential, in both directions, and commands follow it")
    func otherWayReplaces() async throws {
        let setup = try await GoogleTVSetup.start(paired: false)
        let adb = try await FakeADB.start()
        defer { setup.stop(); adb.stop() }
        adb.dialog = .acceptAlways(after: .zero)
        let remotes = setup.remotes(with: [.androidTV(port: adb.port)])
        _ = try await remotes.pair(Self.host, driver: "androidtv", timeout: .seconds(30))
        #expect(setup.keys.load(Self.host)?.driver == "androidtv")

        _ = try await remotes.pair(Self.host, driver: "googletv", timeout: .seconds(30))
        // Still ADB's until the code is right.
        #expect(setup.keys.load(Self.host)?.driver == "androidtv")
        guard case .paired(let info) = try await remotes.pair(Self.host, code: setup.tv.code, timeout: .seconds(30)) else {
            Issue.record("not paired")
            return
        }
        #expect(info.driver == "googletv" && info.model == "Fake TV")
        #expect(setup.keys.load(Self.host)?.driver == "googletv")
        #expect(await remotes.tv(at: Self.host)?.driver == "googletv")
        try await remotes.withRemote(Self.host) { try await $0.press(.ok) }
        #expect(try await setup.tv.until("the key") { !$0.keys.isEmpty }.keys == [23])

        _ = try await remotes.pair(Self.host, driver: "androidtv", timeout: .seconds(30))
        #expect(setup.keys.load(Self.host)?.driver == "androidtv")
        await remotes.cancelPairing(Self.host)
    }
}

// MARK: - A setup

/// A fake Google TV and Beaver's side of it, paired unless told otherwise.
struct GoogleTVSetup: Sendable {
    static let host = "127.0.0.1"
    /// A local port of the connection's own: `connect(toLocalPort:)` says why.
    static let from = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
    let tv: FakeGoogleTV
    let keys = MemoryRemoteKeyStore()

    /// `impostor`: the TV shows another certificate than `FakeGoogleTV.identity`'s.
    static func start(paired: Bool = true, impostor: Bool = false, version: tls_protocol_version_t? = nil) async throws -> GoogleTVSetup {
        let setup = GoogleTVSetup(tv: try await FakeGoogleTV.start(impostor: impostor, version))
        if paired {
            setup.tv.update { $0.known = [FakeGoogleTV.client.certificateDER] }
            setup.keys.save(setup.tv.credential(), for: host)
        }
        return setup
    }

    static func timing(ready: Duration = .seconds(30)) -> RemoteDriver.Timing { .init(ready: ready, info: .seconds(30), probe: .seconds(30)) }

    /// `address`: where the fake is, for a remote whose host is another.
    func setup(settle: Duration = .milliseconds(20), launchWatch: Duration = .milliseconds(100), silence: Duration = .seconds(60),
               address: String? = nil, keyTime: Duration = .zero) -> GoogleTVRemote.Setup {
        GoogleTVRemote.Setup(pairingPort: tv.pairingPort, port: tv.port, address: address, from: Self.from, settle: settle,
                             launchWatch: launchWatch, keyTime: keyTime, requestTimeout: .seconds(30),
                             silence: silence, identity: { FakeGoogleTV.client })
    }

    func remote(ready: Duration = .seconds(30), settle: Duration = .milliseconds(20), launchWatch: Duration = .milliseconds(100),
                silence: Duration = .seconds(60), keyTime: Duration = .zero) -> GoogleTVRemote {
        GoogleTVRemote(host: Self.host, keys: keys, timing: Self.timing(ready: ready),
                       setup: setup(settle: settle, launchWatch: launchWatch, silence: silence, keyTime: keyTime))
    }

    func remotes(with others: [RemoteDriver] = [], settle: Duration = .milliseconds(20), launchWatch: Duration = .milliseconds(100),
                 address: String? = nil) -> TVRemotes {
        TVRemotes(keys: keys, screenshots: FileManager.default.temporaryDirectory.appendingPathComponent("googletv-\(UUID().uuidString)"),
                  drivers: others + [.googleTV(setup(settle: settle, launchWatch: launchWatch, address: address))], infoTimeout: .seconds(30), readyTimeout: .seconds(30), probeTimeout: .seconds(15))
    }

    /// Beaver's tools in front of it, with no app connected.
    func tools(with others: [RemoteDriver] = [], settle: Duration = .milliseconds(20), launchWatch: Duration = .milliseconds(100)) throws -> (String, JSON) async throws -> JSON {
        let store = try LogStore(source: .inMemory)
        let server = MCPServer(tools: BeaverTools.all, context: makeContext(store, fakeUI: FakeUI(),
                                                                            remotes: remotes(with: others, settle: settle, launchWatch: launchWatch)),
                               journal: AgentJournal(store: store))
        return { tool, arguments in
            let body = JSON.object(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                    "params": ["name": .string(tool), "arguments": arguments]]).data()
            let data = try #require(await server.handle(body, client: "claude-code/2.1", protocolVersion: "2025-06-18"))
            return try #require(try JSON.parse(data)["result"])
        }
    }

    func stop() { tv.stop() }
}

// MARK: - The fake Google TV

/// An Android TV's remote service on 127.0.0.1: TLS that demands a client certificate on both ports, the pairing with a
/// code it "shows", and a command port that hangs up on a certificate it doesn't know. It records all it reads.
final class FakeGoogleTV: Sendable {
    /// RSA generation takes a moment: one of each for all the tests. `start` makes them, once and in one task: were every
    /// test to ask for them at once, each would hold a thread the timing tests elsewhere need.
    private static let made = Task.detached { _ = (identity, client) }
    static let identity = try! ClientIdentity.generate(name: "atvremote/fake/fake/Fake TV/00:11:22:33:44:55")
    static let client = try! ClientIdentity.generate()

    enum Stage: Sendable { case request, options, configuration, secret }

    struct Script: Sendable {
        /// The code's last four characters.
        var nonce: [UInt8] = [0xA1, 0x0F]
        /// The pairing message it closes on, or never answers.
        var closesAt: Stage?, silentAt: Stage?
        /// Words in its refusal of a code.
        var refusal: String?
        /// Certificates it paired with.
        var known: Set<Data> = []
        /// An unknown certificate fails the handshake; else the connection is closed right after it.
        var refusesInTLS = false
        var features = 639
        var model = "Fake TV"
        /// Whether it says it is ready, and what it says right before and after that.
        var starts = true
        var beforeStart: [Data] = [], afterStart: [Data] = []
        var onKey: [Int: [Data]] = [:]
        var closesOnText = false
        /// What it says after a launch, and after a text.
        var onLink: [Data] = [], onText: [Data] = []
        /// Says every typed text back, in a field's status, an app's name and an error.
        var echoesText = false
    }

    struct Edit: Sendable, Equatable { var counter, field, insert, start, end: Int; var text: String }

    struct Seen: Sendable {
        /// Handshakes finished, and connections ended by Beaver.
        var pairingLinks = 0, commandLinks = 0, closedPairings = 0, closedCommands = 0
        var pairingMessages = 0, secrets = 0, commands = 0
        var clientName: String?
        var configured: [Int] = [], active: [Int] = [], pongs: [Int] = []
        var keys: [Int] = [], directions: [Int] = []
        var links: [String] = [], edits: [Edit] = []
        /// How often it said back what it should have kept quiet about.
        var echoes = 0
    }

    private struct State {
        var script = Script(), seen = Seen()
        var pairings: [ObjectIdentifier: NWConnection] = [:], commands: [ObjectIdentifier: NWConnection] = [:]
        var waiting: [(met: @Sendable (Seen) -> Bool, done: @Sendable (Seen) -> Void)] = []
        var lastPing = 1_000
    }

    private let state = Mutex(State())
    private let identity: ClientIdentity
    private let listeners: [NWListener]
    private let queue: DispatchQueue
    let pairingPort: UInt16, port: UInt16

    var seen: Seen { state.withLock { $0.seen } }
    func update(_ change: (inout Script) -> Void) { state.withLock { change(&$0.script) } }

    /// The code on the screen.
    var code: String { Self.code(state.withLock { $0.script.nonce }, server: identity) }

    /// The code with these last four characters, for `client`.
    static func code(_ nonce: [UInt8], server: ClientIdentity = identity) -> String {
        hex(proof(nonce, client: client.certificateDER, server: server).prefix(1) + nonce).uppercased()
    }

    private static func proof(_ nonce: [UInt8], client: Data, server: ClientIdentity) -> Data {
        guard let client = ClientIdentity.rsaPublicKey(ofCertificate: client), let server = try? server.publicKey() else { return Data() }
        return Data(SHA256.hash(data: client.modulus + client.exponent + server.modulus + server.exponent + nonce))
    }

    /// What Beaver keeps once paired with this TV.
    func credential() -> RemoteCredential { GoogleTVRemote.credential(Self.client, tv: identity.certificateDER) }

    /// Returns what it has seen once `met`.
    func until(_ what: String, _ met: @escaping @Sendable (Seen) -> Bool) async throws -> Seen {
        try await callback("The fake TV didn't get \(what): \(self.seen)") { done in
            state.withLock { s in
                if met(s.seen) { done(s.seen) } else { s.waiting.append((met, done)) }
            }
        }
    }

    private func record(_ change: (inout Seen) -> Void) {
        state.withLock { s in
            change(&s.seen)
            let seen = s.seen
            s.waiting.removeAll { waiter in
                guard waiter.met(seen) else { return false }
                waiter.done(seen)
                return true
            }
        }
    }

    /// Says something on every command connection.
    func send(_ message: Data) {
        for c in state.withLock({ Array($0.commands.values) }) { Self.send([message], on: c) }
    }

    /// Returns once Beaver has read everything said so far, and the fake everything Beaver sent before that.
    func sync() async throws {
        let ping = state.withLock { s in s.lastPing += 1; return s.lastPing }
        send(Self.ping(ping))
        _ = try await until("an answer to a ping") { $0.pongs.contains(ping) }
    }

    func dropConnections() {
        let open = state.withLock { s in
            defer { (s.pairings, s.commands) = ([:], [:]) }
            return Array(s.pairings.values) + Array(s.commands.values)
        }
        for c in open { c.cancel() }
    }

    func stop() {
        for listener in listeners { listener.cancel() }
        dropConnections()
    }

    // MARK: What it says

    static let started = Protobuf.message { $0.message(40) { $0.number(1, 1) } }
    /// The TV is off: a false is left out on the wire.
    static let stopped = Protobuf.message { $0.message(40) { _ in } }
    static func ping(_ value: Int) -> Data { Protobuf.message { $0.message(8) { $0.number(1, value) } } }
    static func app(_ package: String, counter: Int, field: (counter: Int, text: String)?) -> Data {
        Protobuf.message {
            $0.message(20) {
                $0.message(1) { $0.number(1, counter); $0.string(12, package) }
                if let field { $0.message(2) { status(&$0, field.counter, field.text) } }
            }
        }
    }
    static func keyboard(_ counter: Int, _ text: String) -> Data {
        Protobuf.message { $0.message(22) { $0.message(2) { status(&$0, counter, text) } } }
    }
    static func edit(_ counter: Int, _ field: Int, text: String? = nil) -> Data {
        Protobuf.message {
            $0.message(21) {
                $0.number(1, counter)
                $0.number(2, field)
                if let text { $0.message(3) { $0.message(2) { $0.string(3, text) } } }
            }
        }
    }
    private static func status(_ writer: inout Protobuf.Writer, _ counter: Int, _ text: String) {
        writer.number(1, counter)
        writer.string(2, text)
        writer.number(3, text.utf16.count)
        writer.number(4, text.utf16.count)
    }

    // MARK: Listening

    private init(_ identity: ClientIdentity, listeners: [NWListener], ports: [UInt16], queue: DispatchQueue) {
        (self.identity, self.listeners, self.queue) = (identity, listeners, queue)
        (pairingPort, port) = (ports[0], ports[1])
    }

    static func start(impostor: Bool, _ version: tls_protocol_version_t?) async throws -> FakeGoogleTV {
        await made.value
        let identity = impostor ? client : identity
        // The verify block belongs to the listener, which is there before the fake is.
        let box = Box()
        let queue = DispatchQueue(label: "FakeGoogleTV")
        var listeners: [NWListener] = [], ports: [UInt16] = []
        var problem = ""
        // Another run may hold a port of this one's range: the next is tried, as `listeningServer` does.
        for _ in 0..<10 where listeners.count < 2 {
            let port = TestPort.next()
            let isPairing = listeners.isEmpty
            let listener = try NWListener(using: try parameters(identity, version, port: port) { leaf in
                isPairing || box.fake.withLock { $0 }?.takes(leaf) != false
            })
            listener.newConnectionHandler = { c in
                guard let fake = box.fake.withLock({ $0 }) else { return c.cancel() }
                fake.serve(c, pairing: isPairing)
            }
            do {
                try await listener.startListening(as: "The fake Google TV", on: queue)
                listeners.append(listener)
                ports.append(port)
            } catch {
                problem = "\(error)"
            }
        }
        guard listeners.count == 2 else { throw NeverCame(description: "No port for the fake Google TV. The last one: \(problem)") }
        let started = FakeGoogleTV(identity, listeners: listeners, ports: ports, queue: queue)
        box.fake.withLock { $0 = started }
        return started
    }

    /// Holds the fake for its listeners' blocks, until it stops and they go.
    private final class Box: Sendable { let fake = Mutex<FakeGoogleTV?>(nil) }

    private static func parameters(_ identity: ClientIdentity, _ version: tls_protocol_version_t?, port: UInt16,
                                   takes: @escaping @Sendable (Data) -> Bool) throws -> NWParameters {
        let tls = NWProtocolTLS.Options(), options = tls.securityProtocolOptions
        sec_protocol_options_set_local_identity(options, try identity.secIdentity())
        if let version {
            sec_protocol_options_set_min_tls_protocol_version(options, version)
            sec_protocol_options_set_max_tls_protocol_version(options, version)
        }
        sec_protocol_options_set_peer_authentication_required(options, true)
        sec_protocol_options_set_verify_block(options, { _, trust, done in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
            done(chain?.first.map { takes(SecCertificateCopyData($0) as Data) } ?? false)
        }, .global())
        let parameters = NWParameters(tls: tls)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        return parameters
    }

    private func takes(_ leaf: Data) -> Bool { state.withLock { !$0.script.refusesInTLS || $0.script.known.contains(leaf) } }

    /// The certificate of this very connection's client.
    private static func leaf(of c: NWConnection) -> Data? {
        guard let tls = c.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return nil }
        var leaf: Data?
        sec_protocol_metadata_access_peer_certificate_chain(tls.securityProtocolMetadata) { certificate in
            if leaf == nil { leaf = SecCertificateCopyData(sec_certificate_copy_ref(certificate).takeRetainedValue()) as Data }
        }
        return leaf
    }

    private func serve(_ c: NWConnection, pairing: Bool) {
        c.stateUpdateHandler = { [weak self] in
            guard case .ready = $0, let self else { return }
            guard let leaf = Self.leaf(of: c) else { return c.cancel() }
            let script = state.withLock { s in
                if pairing { s.pairings[ObjectIdentifier(c)] = c } else { s.commands[ObjectIdentifier(c)] = c }
                return s.script
            }
            record { if pairing { $0.pairingLinks += 1 } else { $0.commandLinks += 1 } }
            if !pairing {
                guard script.known.contains(leaf) else { return close(c) }
                Self.send([Protobuf.message {
                    $0.message(1) { $0.number(1, script.features); $0.message(2) { $0.string(1, script.model); $0.string(2, "Fake") } }
                }], on: c)
            }
            read(c, Protobuf.FrameReader()) { [weak self] message in
                if pairing { self?.pairing(message, on: c, from: leaf) } else { self?.command(message, on: c) }
            }
        }
        c.start(queue: queue)
    }

    private func read(_ c: NWConnection, _ reader: Protobuf.FrameReader, _ take: @escaping @Sendable (Protobuf.Message) -> Void) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            var reader = reader
            reader.append(data ?? Data())
            while let message = try? reader.next() { if let message = try? Protobuf.Message(message) { take(message) } }
            guard isComplete || error != nil else { self?.read(c, reader, take); return }
            // Not when the fake itself closed it.
            let was = self?.state.withLock { s in
                (s.pairings.removeValue(forKey: ObjectIdentifier(c)) != nil, s.commands.removeValue(forKey: ObjectIdentifier(c)) != nil)
            }
            if was?.0 == true { self?.record { $0.closedPairings += 1 } }
            if was?.1 == true { self?.record { $0.closedCommands += 1 } }
            c.cancel()
        }
    }

    private static func send(_ messages: [Data], on c: NWConnection) {
        c.send(content: Data(messages.map(Protobuf.framed).joined()), completion: .idempotent)
    }

    private func close(_ c: NWConnection) {
        state.withLock { s in
            s.pairings[ObjectIdentifier(c)] = nil
            s.commands[ObjectIdentifier(c)] = nil
        }
        c.cancel()
    }

    // MARK: Its side of the conversation

    private func pairing(_ message: Protobuf.Message, on c: NWConnection, from leaf: Data) {
        let script = state.withLock { $0.script }
        record { $0.pairingMessages += 1 }
        func answer(_ stage: Stage, status: Int = 200, _ write: (inout Protobuf.Writer) -> Void) {
            if script.closesAt == stage { return close(c) }
            if script.silentAt == stage { return }
            Self.send([Protobuf.message { $0.number(1, 2); $0.number(2, status); write(&$0) }], on: c)
        }
        if let request = try? message.message(10) {
            record { $0.clientName = request.string(2) }
            answer(.request) { $0.message(11) { $0.string(1, "atvremote") } }
        } else if message.has(20) {
            answer(.options) { $0.message(20) { $0.message(2) { $0.number(1, 3); $0.number(2, 6) }; $0.number(3, 2) } }
        } else if message.has(30) {
            answer(.configuration) { $0.message(31) { _ in } }
        } else if let secret = try? message.message(40) {
            record { $0.secrets += 1 }
            let proof = Self.proof(script.nonce, client: leaf, server: identity)
            if secret.bytes(1) == proof {
                state.withLock { _ = $0.script.known.insert(leaf) }
                answer(.secret) { $0.message(41) { $0.bytes(1, proof) } }
            } else {
                if script.refusal != nil { record { $0.echoes += 1 } }
                answer(.secret, status: 402) { if let words = script.refusal { $0.string(99, words) } }
            }
        }
    }

    private func command(_ message: Protobuf.Message, on c: NWConnection) {
        let script = state.withLock { $0.script }
        record { $0.commands += 1 }
        if let configure = try? message.message(1) {
            record { $0.configured.append(configure.number(1)) }
            Self.send([Protobuf.message { $0.message(2) { _ in } }], on: c)
        } else if let active = try? message.message(2) {
            record { $0.active.append(active.number(1)) }
            Self.send(script.beforeStart + (script.starts ? [Self.started] : []) + script.afterStart, on: c)
        } else if let pong = try? message.message(9) {
            record { $0.pongs.append(pong.number(1)) }
        } else if let key = try? message.message(10) {
            record { $0.keys.append(key.number(1)); $0.directions.append(key.number(2)) }
            Self.send(script.onKey[key.number(1)] ?? [], on: c)
        } else if let link = try? message.message(90) {
            record { $0.links.append(link.string(1)) }
            Self.send(script.onLink, on: c)
        } else if let edit = try? message.message(21), let info = try? edit.message(3), let field = try? info.message(2) {
            let text = field.string(3)
            record {
                $0.edits.append(Edit(counter: edit.number(1), field: edit.number(2), insert: info.number(1), start: field.number(1),
                                     end: field.number(2), text: text))
                if script.echoesText { $0.echoes += 1 }
            }
            if script.closesOnText { return close(c) }
            Self.send(script.onText, on: c)
            if script.echoesText {
                Self.send([Self.app(text, counter: 5, field: (7, text)), Protobuf.message { $0.message(3) { $0.string(2, text) } }], on: c)
            }
        }
    }
}
