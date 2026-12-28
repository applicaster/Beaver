import Testing
import Foundation
import Network
import Security
import CryptoKit
import Synchronization
@testable import BeaverCore

/// D104 §4: Beaver drives a Samsung Tizen TV over its remote channel, against a fake TV that speaks real TLS on
/// 127.0.0.1 with a certificate like the TV's (no SAN, chains to nothing), so the production TLS path runs.
@Suite("Samsung remote (D104)")
struct SamsungRemoteTests {

    private static let host = "127.0.0.1"

    private static func remote(_ tv: FakeSamsungTV, keys: MemoryRemoteKeyStore = MemoryRemoteKeyStore(),
                               ready: Duration = .seconds(5), info: Duration = .seconds(5), appsTimeout: Duration = .seconds(3),
                               keyGap: Duration = .milliseconds(120)) -> SamsungRemote {
        SamsungRemote(host: host, keys: keys, endpoints: { _ in tv.endpoints },
                      timing: RemoteDriver.Timing(ready: ready, info: info, probe: .seconds(3)),
                      appsTimeout: appsTimeout, keyGap: keyGap)
    }

    /// A key store holding `token` for the fake TV, pinned to its certificate; the TV knows the token.
    private static func paired(_ tv: FakeSamsungTV, token: String = "T1", known: Bool = true) -> MemoryRemoteKeyStore {
        let keys = MemoryRemoteKeyStore()
        keys.save(RemoteCredential(driver: "samsung", clientKey: token, certSHA256: tv.certificateHash), for: host)
        if known { tv.update { _ = $0.known.insert(token) } }
        return keys
    }

    private static func soon() -> ContinuousClock.Instant { .now.advanced(by: .seconds(5)) }

    private static func error(_ body: () async throws -> Void) async -> (any Error)? {
        do { try await body(); return nil } catch { return error }
    }

    // MARK: - The pure parts

    @Test("Every key has a name; the ones clients disagree on are the reference client's; a key's message is exact")
    func keyTable() {
        for key in RemoteKey.allCases { #expect(SamsungRemote.keyName(key).hasPrefix("KEY_"), "\(key)") }
        #expect(SamsungRemote.keyName(.back) == "KEY_RETURN")
        #expect(SamsungRemote.keyName(.ok) == "KEY_ENTER")
        #expect(SamsungRemote.keyName(.rewind) == "KEY_REWIND")
        #expect(SamsungRemote.keyName(.fastForward) == "KEY_FF")
        #expect(SamsungRemote.keyName(.blue) == "KEY_BLUE")
        #expect(SamsungRemote.keyName(.volumeUp) == "KEY_VOLUP")
        #expect(SamsungRemote.keyName(.channelDown) == "KEY_CHDOWN")
        #expect(SamsungRemote.keyName(.digit7) == "KEY_7")
        #expect(SamsungRemote.keyName(.input) == "KEY_SOURCE")
        #expect(SamsungRemote.keyMessage(.ok).text
                == #"{"method":"ms.remote.control","params":{"Cmd":"Click","DataOfCmd":"KEY_ENTER","Option":"false","TypeOfRemote":"SendRemoteKey"}}"#)
        #expect(RemoteDriver.samsung().keys == RemoteKey.allCases)
    }

    @Test("The channel's address: the name is base64 of Beaver, a token is percent-encoded, no token no parameter")
    func channelAddress() {
        let base = URL(string: "wss://192.168.1.5:8002")!
        let bare = "wss://192.168.1.5:8002/api/v2/channels/samsung.remote.control?name=QmVhdmVy"
        #expect(Data(base64Encoded: "QmVhdmVy") == Data("Beaver".utf8))
        #expect(SamsungRemote.channelURL(base, token: nil).absoluteString == bare)
        #expect(SamsungRemote.channelURL(base, token: "").absoluteString == bare)
        #expect(SamsungRemote.channelURL(base, token: "12345678").absoluteString == bare + "&token=12345678")
        #expect(SamsungRemote.channelURL(base, token: "a b&c+d=/").absoluteString == bare + "&token=a%20b%26c%2Bd%3D%2F")
        #expect(SamsungRemote.endpoints("192.168.1.5").rest.absoluteString == "https://192.168.1.5:8002")
        #expect(SamsungRemote.endpoints("fe80::1").channel.absoluteString == "wss://[fe80::1]:8002")
        #expect(SamsungRemote.token(in: ["event": "ms.channel.connect", "data": ["token": 123456789]]) == "123456789")
        #expect(SamsungRemote.token(in: ["event": "ms.channel.connect", "data": ["id": "x"]]) == nil)
    }

    // MARK: - Probing

    @Test("The probe reads the info document: a Samsung TV (in standby, or too old, too), another host, a huge answer, nothing; pair and info say why standby and old TVs can't be driven")
    func probe() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let remote = Self.remote(tv)
        #expect(await remote.probe() == nil)
        #expect(tv.http == ["GET /api/v2/"])
        #expect(tv.upgrades.isEmpty)

        // Still a Samsung TV: the probe answers; info and pair give the reason.
        tv.update { $0.document = .samsung(power: "standby") }
        #expect(await remote.probe() == nil)
        guard case .unreachable(_, let reason)? = await Self.error({ _ = try await remote.info() }) as? TVRemoteError
        else { Issue.record("expected unreachable"); return }
        #expect(reason.contains("standby"))

        for other in [FakeSamsungTV.Document.json(["type": "Router", "device": ["type": "Router"]]), .html] {
            tv.update { $0.document = other }
            #expect(await remote.probe() == .noRemote(host: Self.host, driver: "samsung"))
        }
        for auth in [nil, "false"] {
            tv.update { $0.document = .samsung(tokenAuth: auth) }
            #expect(await remote.probe() == nil)
            let error = await Self.error { _ = try await remote.pair(code: nil, until: Self.soon()) }
            guard case .unsupported? = error as? TVRemoteError else { Issue.record("expected unsupported for \(auth ?? "nil")"); continue }
        }
        #expect(tv.upgrades.isEmpty)

        // An answer that never ends: refused at the limit, not read to the end (there is none).
        tv.update { $0.document = .huge }
        let started = ContinuousClock.now
        guard case .refused(_, let text)? = await remote.probe() else { Issue.record("expected refused"); return }
        #expect(text.contains("256 KB"))
        #expect(started.duration(to: .now) < .seconds(3))

        // Something else's web server on that port: no TV refused Beaver, so "nothing answers" stays.
        let other = FakeRemoteDriver.Log()
        other.update { $0.answers = false }
        let remotes = TVRemotes(keys: MemoryRemoteKeyStore(), drivers: [
            .samsung(endpoints: { [endpoints = tv.endpoints] _ in endpoints }), FakeRemoteDriver.driver(id: "samsung-nobody", log: other),
        ])
        await #expect(throws: TVRemoteError.noneAnswers(host: Self.host, drivers: ["samsung", "samsung-nobody"])) {
            try await remotes.pair(Self.host, timeout: .seconds(5))
        }

        let gone = try await FakeSamsungTV.start()
        let endpoints = gone.endpoints
        gone.stop()
        let nobody = SamsungRemote(host: Self.host, keys: MemoryRemoteKeyStore(), endpoints: { _ in endpoints },
                                   timing: RemoteDriver.Timing(ready: .seconds(3), info: .seconds(3), probe: .seconds(3)))
        switch await nobody.probe() {
        case .noRemote(_, let driver)?: #expect(driver == "samsung")
        case .unreachable?: break
        case let other: Issue.record("expected noRemote or unreachable, got \(String(describing: other))")
        }
    }

    // MARK: - Pairing

    @Test("Pairing stores the token and the certificate's pin; a number token is stored as its digits")
    func pairStoresTheTokenAndThePin() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        tv.update { $0.prompt = .connect(token: "T1"); $0.promptDelay = .milliseconds(200) }
        let keys = MemoryRemoteKeyStore()
        #expect(try await Self.remote(tv, keys: keys).pair(code: nil, until: Self.soon()) == .paired(already: false))
        #expect(keys.load(Self.host) == RemoteCredential(driver: "samsung", clientKey: "T1", certSHA256: tv.certificateHash))
        #expect(tv.upgrades == [.init(path: "/api/v2/channels/samsung.remote.control", name: "Beaver", token: nil)])

        tv.update { $0.prompt = .connect(token: .number(123456789)) }
        let numbered = MemoryRemoteKeyStore()
        #expect(try await Self.remote(tv, keys: numbered).pair(code: nil, until: Self.soon()) == .paired(already: false))
        #expect(numbered.load(Self.host)?.clientKey == "123456789")
    }

    @Test("Pairing again with the token the TV knows is already paired; the token travels in the upgrade")
    func pairAgainIsAlready() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let keys = MemoryRemoteKeyStore()
        let remote = Self.remote(tv, keys: keys)
        #expect(try await remote.pair(code: nil, until: Self.soon()) == .paired(already: false))
        #expect(try await remote.pair(code: nil, until: Self.soon()) == .paired(already: true))
        #expect(tv.upgrades.map(\.token) == [nil, "T1"])
    }

    @Test("Deny on the TV is pairingDeclined, and says the prompt may have gone unanswered; nothing is stored")
    func pairDeclined() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        tv.update { $0.prompt = .unauthorized }
        let keys = MemoryRemoteKeyStore()
        await #expect(throws: TVRemoteError.pairingDeclined(host: Self.host, driver: "samsung")) {
            try await Self.remote(tv, keys: keys).pair(code: nil, until: Self.soon())
        }
        #expect(keys.hosts().isEmpty)
        let said = TVRemoteError.pairingDeclined(host: Self.host, driver: "samsung").localizedDescription
        #expect(said.contains("Device Connection Manager"))
        // A 2018 TV answered `unauthorized` to a prompt that was probably never answered (D104).
        #expect(said.hasPrefix("The TV at \(Self.host) declined the pairing, or nobody answered its prompt (some Samsung TVs report both "
                               + "the same way). Pair again, and choose Allow on the TV"))
    }

    @Test("Silence until the deadline, and the TV's own timeOut, are pairingTimedOut")
    func pairTimesOut() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        tv.update { $0.prompt = .silence }
        let keys = MemoryRemoteKeyStore()
        let started = ContinuousClock.now
        await #expect(throws: TVRemoteError.pairingTimedOut(host: Self.host, driver: "samsung")) {
            try await Self.remote(tv, keys: keys).pair(code: nil, until: .now.advanced(by: .milliseconds(1500)))
        }
        #expect(started.duration(to: .now) < .seconds(4))
        tv.update { $0.prompt = .timeOut }
        await #expect(throws: TVRemoteError.pairingTimedOut(host: Self.host, driver: "samsung")) {
            try await Self.remote(tv, keys: keys).pair(code: nil, until: Self.soon())
        }
        #expect(keys.hosts().isEmpty)
    }

    @Test("Events the TV sends before its verdict are skipped")
    func eventsBeforeTheVerdictAreSkipped() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        tv.update {
            $0.before = [["event": "ms.remote.touchEnable"], ["event": "ed.edenTV.update", "data": ["update_type": "ed.edenApp.update"]],
                         ["event": "ms.voiceApp.hide"], ["event": "ms.channel.ready", "data": [:]]]
        }
        let keys = MemoryRemoteKeyStore()
        #expect(try await Self.remote(tv, keys: keys).pair(code: nil, until: Self.soon()) == .paired(already: false))
        #expect(keys.load(Self.host)?.clientKey == "T1")
    }

    // MARK: - Connecting with the token

    @Test("A token the TV forgot: notPaired, the credential is gone, nothing was sent on the channel")
    func forgottenTokenIsNotPaired() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        tv.update { $0.prompt = .unauthorized }
        let keys = Self.paired(tv, token: "OLD", known: false)
        await #expect(throws: TVRemoteError.notPaired(host: Self.host, driver: "samsung")) {
            try await Self.remote(tv, keys: keys).press(.ok)
        }
        #expect(keys.load(Self.host) == nil)
        #expect(tv.upgrades.map(\.token) == ["OLD"])
        #expect(tv.frames.isEmpty)
    }

    @Test("info asks the channel: a known token connects, a refused one is notPaired, a silent channel leaves the model")
    func infoAsksTheChannel() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        #expect(try await Self.remote(tv, keys: Self.paired(tv)).info().model == "QN65S95BAFXZA")
        #expect(tv.upgrades.count == 1)

        tv.update { $0.prompt = .unauthorized }
        let refused = await Self.error { _ = try await Self.remote(tv, keys: Self.paired(tv, token: "OLD", known: false)).info() }
        #expect(refused as? TVRemoteError == .notPaired(host: Self.host, driver: "samsung"))

        tv.update { $0.prompt = .silence }
        let started = ContinuousClock.now
        let silent = Self.remote(tv, keys: Self.paired(tv, token: "OLD2", known: false), info: .seconds(1))
        #expect(try await silent.info().model == "QN65S95BAFXZA")
        #expect(started.duration(to: .now) < .seconds(3))
    }

    @Test("A token the TV renews on connecting is stored over the old one, with the same pin")
    func renewedTokenIsStored() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        tv.update { $0.renew = "T2" }
        let keys = Self.paired(tv, token: "T1")
        try await Self.remote(tv, keys: keys).press(.up)
        #expect(keys.load(Self.host) == RemoteCredential(driver: "samsung", clientKey: "T2", certSHA256: tv.certificateHash))
        try await waitUntil { tv.frames.count == 1 }
        #expect(tv.frames.first?["params"]?["DataOfCmd"] == "KEY_UP")
    }

    @Test("The TV's timeOut to a stored token names sleep and the subnet, and never the token")
    func timeOutWithATokenNamesTheSubnet() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        tv.update { $0.prompt = .timeOut }
        let token = "tok-SECRET-42"
        let keys = Self.paired(tv, token: token, known: false)
        let error = await Self.error { try await Self.remote(tv, keys: keys).press(.ok) }
        guard case .refused? = error as? TVRemoteError else { Issue.record("expected refused, got \(String(describing: error))"); return }
        let text = error?.localizedDescription ?? ""
        #expect(text.contains("subnet"))
        #expect(!text.contains(token))
        #expect(keys.load(Self.host)?.clientKey == token)
    }

    @Test("Silence to a stored token ends at the ready budget, naming remote_pair; the token isn't in any error")
    func silenceWithATokenNamesRemotePair() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        tv.update { $0.prompt = .silence }
        let token = "tok-SECRET-43"
        let keys = Self.paired(tv, token: token, known: false)
        let started = ContinuousClock.now
        let error = await Self.error { try await Self.remote(tv, keys: keys, ready: .seconds(1)).press(.ok) }
        #expect(started.duration(to: .now) < .seconds(4))
        guard case .noAnswer? = error as? TVRemoteError else { Issue.record("expected noAnswer, got \(String(describing: error))"); return }
        #expect(error?.localizedDescription.contains("remote_pair") == true)
        #expect(error?.localizedDescription.contains(token) == false)
    }

    @Test("The system's words for a failed connection lose the token, as sent and percent-encoded")
    func failuresLoseTheToken() {
        let token = "a+b c"
        let error = SamsungRemote.scrubbed(
            TVRemoteError.unreachable(host: Self.host, reason: "failed: wss://127.0.0.1:8002/api?name=QmVhdmVy&token=a%2Bb%20c (a+b c)"),
            token: token)
        guard case .unreachable(_, let reason)? = error as? TVRemoteError else { Issue.record("expected unreachable"); return }
        #expect(!reason.contains(token))
        #expect(!reason.contains("a%2Bb%20c"))
        #expect(reason.contains("token=…"))
    }

    // MARK: - Keys

    @Test("Keys arrive in order; each press takes at least the key gap")
    func keysKeepTheirGap() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let remote = Self.remote(tv, keys: Self.paired(tv), keyGap: .milliseconds(80))
        for key in [RemoteKey.up, .down, .left] {
            let started = ContinuousClock.now
            try await remote.press(key)
            #expect(started.duration(to: .now) >= .milliseconds(80), "\(key)")
        }
        try await waitUntil { tv.frames.count == 3 }
        #expect(tv.frames.map { $0["params"]?["DataOfCmd"]?.string } == ["KEY_UP", "KEY_DOWN", "KEY_LEFT"])
        #expect(tv.frames.first == SamsungRemote.keyMessage(.up))
    }

    @Test("A channel the TV drops right after a key: that key is unconfirmed; the next call connects again")
    func aDroppedChannelLosesTheKey() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        // A wide gap: the drop must arrive inside it, however busy the Mac is.
        let remote = Self.remote(tv, keys: Self.paired(tv), keyGap: .milliseconds(500))
        tv.update { $0.dropOnKey = "KEY_UP" }
        let lost = await Self.error { try await remote.press(.up) }
        #expect(lost as? TVRemoteError == .unconfirmed(what: "the UP key"))
        try await remote.press(.down)
        #expect(tv.upgrades.count == 2)
        try await waitUntil { tv.frames.count == 2 }
        #expect(tv.frames.last == SamsungRemote.keyMessage(.down))
    }

    @Test("A remote let go closes its channel: nothing keeps reading it")
    func aRemoteLetGoClosesItsChannel() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        do {
            let remote = Self.remote(tv, keys: Self.paired(tv))
            try await remote.press(.up)
        }
        try await waitUntil(.seconds(3)) { tv.endedSockets == 1 }
    }

    // MARK: - Power off (D108)

    /// `KEY_POWER` is a toggle: the description is read right before it, and a TV in standby gets nothing.
    @Test("Power off: KEY_POWER once to a TV that is on or names no state; one in standby is off already", arguments: [
        ("on", true), (nil, true), ("standby", false),
    ])
    func powerOff(_ state: String?, _ told: Bool) async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        tv.update { $0.document = .samsung(power: state) }
        let remote = Self.remote(tv, keys: Self.paired(tv))
        #expect(try await remote.powerOff() == told)
        if told { try await waitUntil { !tv.frames.isEmpty } }
        #expect(tv.frames.map { $0["params"]?["DataOfCmd"]?.string } == (told ? ["KEY_POWER"] : []))
        #expect(tv.http == ["GET /api/v2/"])
        await remote.disconnect()
    }

    @Test("After power off the registry lets go of the TV at once, also when the TV hangs up on the key; the next call connects anew")
    func powerOffLetsGo() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let f = try SamsungToolsFixture(tv, powerOffMemory: .zero)
        try await f.remotes.withRemote(Self.host) { try await $0.press(.up) }
        #expect(tv.endedSockets == 0)
        #expect(try await f.remotes.powerOff(Self.host) == .sent)
        try await waitUntil { tv.endedSockets == 1 }
        tv.update { $0.dropOnKey = "KEY_POWER" }
        #expect(try await f.remotes.powerOff(Self.host) == .sent)
        #expect(tv.upgrades.count == 2)
        try await f.remotes.withRemote(Self.host) { try await $0.press(.down) }
        #expect(tv.upgrades.count == 3)
        try await waitUntil { tv.frames.count == 4 }
        #expect(tv.frames.map { $0["params"]?["DataOfCmd"]?.string } == ["KEY_UP", "KEY_POWER", "KEY_POWER", "KEY_DOWN"])
    }

    /// `KEY_POWER` again would turn it back on, and its description may still say that it is on.
    @Test("A second power off soon after the first sends nothing and says so; after a while it is sent")
    func powerOffTwice() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let f = try SamsungToolsFixture(tv, powerOffMemory: .seconds(2))
        let first = SamsungToolsFixture.text(try await f.call("remote_power", ["action": "off"]))
        #expect(first.contains("to turn off (sent;") && !first.contains("session on it ends"), "no app is connected: \(first)")
        let again = try await f.call("remote_power", ["action": "off"]), said = SamsungToolsFixture.text(again)
        #expect(again["isError"] == false && again["structuredContent"]?["outcome"] == "toldJustNow", "\(said)")
        #expect(again["structuredContent"]?["secondsAgo"]?.int.map { (0...2).contains($0) } == true)
        #expect(said.contains(" s ago, so nothing more was sent") && said.contains("could turn it back on"), "\(said)")
        try await waitUntil { tv.frames.count == 1 }
        try await Task.sleep(for: .seconds(2))
        #expect(try await f.remotes.powerOff(Self.host) == .sent)
        try await waitUntil { tv.frames.count == 2 }
    }

    @Test("Through the tools: a TV in standby is off already, and nothing was sent")
    func powerOffInStandby() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        tv.update { $0.document = .samsung(power: "standby") }
        let f = try SamsungToolsFixture(tv)
        let result = try await f.call("remote_power", ["action": "off"])
        #expect(result["isError"] == false, "\(SamsungToolsFixture.text(result))")
        #expect(result["structuredContent"]?["outcome"] == "alreadyOff")
        #expect(result["structuredContent"]?["sessionEnds"] == false)
        #expect(SamsungToolsFixture.text(result).contains("is off already, so nothing was sent"))
        #expect(tv.upgrades.isEmpty)
    }

    // MARK: - Text

    /// A remote connected to `tv` whose OK opens the TV's keyboard with `field` (nil: an imeStart with no imeUpdate);
    /// returns once the remote has read the keyboard's events.
    private static func keyboard(_ tv: FakeSamsungTV, field: String?, secret: Bool = false) async throws -> SamsungRemote {
        tv.update { $0.keyboardOnEnter = (field, secret) }
        let remote = Self.remote(tv, keys: Self.paired(tv), keyGap: .zero)
        try await remote.press(.ok)
        let events = field == nil ? 2 : 3   // the verdict, imeStart, imeUpdate
        try await waitUntil { await remote.received >= events }
        return remote
    }

    private static func sentTexts(_ tv: FakeSamsungTV) -> [String] {
        tv.frames.filter { $0["params"]?["TypeOfRemote"] == "SendInputString" }.compactMap {
            $0["params"]?["Cmd"]?.string.flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) }
        }
    }

    @Test("replace: true sends the text as the field's whole text")
    func textReplaces() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let remote = try await Self.keyboard(tv, field: "ab")
        try await remote.type("xyz", replace: true)
        try await waitUntil { tv.field == "xyz" }
        #expect(Self.sentTexts(tv) == ["xyz"])
        #expect(tv.frames.last == SamsungRemote.textMessage("xyz"))
    }

    @Test("replace: false sends what the field holds plus the text, and builds on what it sent")
    func textAddsToWhatTheFieldHolds() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let remote = try await Self.keyboard(tv, field: "ab")
        try await remote.type("c", replace: false)
        try await remote.type("d", replace: false)
        try await waitUntil { tv.field == "abcd" }
        #expect(Self.sentTexts(tv) == ["abc", "abcd"])
    }

    @Test("erase sends what the field holds without its end; in a password field, or with no keyboard open, it sends nothing")
    func erase() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let remote = try await Self.keyboard(tv, field: "ab")
        try await remote.type("cd", replace: false)
        try await remote.erase(1)
        try await waitUntil { tv.field == "abc" }
        #expect(Self.sentTexts(tv) == ["abcd", "abc"])

        let secret = try await FakeSamsungTV.start()
        defer { secret.stop() }
        let hidden = try await Self.keyboard(secret, field: "", secret: true)
        guard case .unsupported? = await Self.error({ try await hidden.erase(1) }) as? TVRemoteError else {
            Issue.record("expected unsupported"); return
        }
        #expect(Self.sentTexts(secret).isEmpty)
    }

    @Test("Adding to a field Beaver hasn't seen is unsupported, naming replace: true; nothing is sent")
    func addingBlindIsUnsupported() async throws {
        for field in [nil, "ab"] as [String?] {
            let tv = try await FakeSamsungTV.start()
            defer { tv.stop() }
            // nil: the keyboard opened, but no imeUpdate said what it holds. "ab": no event at all reached Beaver.
            let remote: SamsungRemote
            if field == nil {
                remote = try await Self.keyboard(tv, field: nil)
            } else {
                remote = Self.remote(tv, keys: Self.paired(tv))
                try await remote.press(.up)
            }
            let error = await Self.error { try await remote.type("c", replace: false) }
            guard case .unsupported? = error as? TVRemoteError else { Issue.record("expected unsupported"); continue }
            #expect(error?.localizedDescription.contains("replace: true") == true)
            #expect(Self.sentTexts(tv).isEmpty)
        }
    }

    @Test("Letters typed faster than the TV echoes them are all kept")
    func lateEchoes() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let remote = try await Self.keyboard(tv, field: "")
        tv.update { $0.echoDelay = .milliseconds(60) }
        for letter in ["a", "b", "c", "d"] {
            try await remote.type(letter, replace: false)
            try await Task.sleep(for: .milliseconds(40))   // each echo lands after the next letter went
        }
        try await waitUntil { await remote.received >= 7 }  // the four echoes
        #expect(Self.sentTexts(tv) == ["a", "ab", "abc", "abcd"])
        try await remote.erase(1)
        try await waitUntil { Self.sentTexts(tv).count == 5 }
        #expect(Self.sentTexts(tv).last == "abc")
    }

    @Test("Adding to a password field is unsupported; replacing it works")
    func addingToAPasswordIsUnsupported() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let remote = try await Self.keyboard(tv, field: "", secret: true)
        let error = await Self.error { try await remote.type("x", replace: false) }
        guard case .unsupported? = error as? TVRemoteError else { Issue.record("expected unsupported"); return }
        #expect(error?.localizedDescription.contains("replace: true") == true)
        try await remote.type("pw", replace: true)
        try await waitUntil { tv.field == "pw" }
    }

    @Test("After the keyboard closed, text is refused: no keyboard is open")
    func noKeyboardIsRefused() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let remote = try await Self.keyboard(tv, field: "ab")
        try await remote.enter()
        try await waitUntil { await remote.received >= 4 }   // imeEnd
        let error = await Self.error { try await remote.type("x", replace: true) }
        guard case .refused(_, let text)? = error as? TVRemoteError else { Issue.record("expected refused"); return }
        #expect(text.contains("no keyboard is open"))
        #expect(Self.sentTexts(tv).isEmpty)
    }

    @Test("With no keyboard event at all, replacing text is sent (not confirmed)")
    func textWithNoEventsIsSent() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let remote = Self.remote(tv, keys: Self.paired(tv))
        try await remote.type("hi", replace: true)
        try await waitUntil { Self.sentTexts(tv) == ["hi"] }
    }

    @Test("custom.remote.textReceived goes once, before the first text, not before every text")
    func textReceivedGoesOnceBeforeTheFirstText() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let remote = Self.remote(tv, keys: Self.paired(tv))
        try await remote.type("a", replace: true)
        try await remote.type("b", replace: true)
        try await waitUntil { tv.frames.count == 3 }
        #expect(tv.frames[0] == SamsungRemote.emit("custom.remote.textReceived", to: "broadcast"))
        #expect(tv.frames.dropFirst().map { $0["params"]?["TypeOfRemote"] } == ["SendInputString", "SendInputString"])
    }

    @Test("custom.remote.textReceived goes again for each keyboard the TV opens on one channel")
    func textReceivedGoesOncePerKeyboard() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let remote = try await Self.keyboard(tv, field: "ab")   // verdict, imeStart, imeUpdate
        try await remote.type("x", replace: true)               // imeUpdate
        try await remote.enter()                                // imeEnd
        try await remote.press(.ok)                             // imeStart, imeUpdate
        try await waitUntil { await remote.received >= 7 }
        try await remote.type("y", replace: true)
        try await waitUntil { Self.sentTexts(tv) == ["x", "y"] }
        let broadcasts = tv.frames.filter { $0 == SamsungRemote.emit("custom.remote.textReceived", to: "broadcast") }
        #expect(broadcasts.count == 2)
        #expect(tv.upgrades.count == 1)
    }

    @Test("An imeUpdate with no imeStart on this channel isn't taken as the field's text: adding to it is unsupported")
    func anUpdateWithoutAStartIsntTheField() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        // The keyboard opened before Beaver connected; it may be a password field, whose updates are empty.
        tv.update { $0.before = [["event": "ms.remote.imeUpdate", "data": .string(Data("ab".utf8).base64EncodedString())]] }
        let remote = Self.remote(tv, keys: Self.paired(tv))
        try await remote.press(.up)
        try await waitUntil { await remote.received >= 2 }
        let error = await Self.error { try await remote.type("c", replace: false) }
        guard case .unsupported? = error as? TVRemoteError else { Issue.record("expected unsupported, got \(String(describing: error))"); return }
        #expect(Self.sentTexts(tv).isEmpty)
    }

    @Test("Enter is the keyboard's SendInputEnd")
    func enterIsInputEnd() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        try await Self.remote(tv, keys: Self.paired(tv)).enter()
        try await waitUntil { tv.frames.count == 1 }
        #expect(tv.frames[0].text == #"{"method":"ms.remote.control","params":{"TypeOfRemote":"SendInputEnd"}}"#)
    }

    @Test("No error a failing type throws holds the text or its base64")
    func textStaysOutOfErrors() async throws {
        let secret = "s3cr3t-Typed-Text"
        let hidden = [secret, Data(secret.utf8).base64EncodedString()]
        var errors: [any Error] = []
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        // Unsupported (blind add), refused (keyboard closed), not paired, unreachable (the TV is gone).
        let blind = Self.remote(tv, keys: Self.paired(tv))
        errors += [await Self.error { try await blind.type(secret, replace: false) }].compactMap { $0 }
        let closed = try await Self.keyboard(tv, field: "ab")
        try await closed.enter()
        try await waitUntil { await closed.received >= 4 }
        errors += [await Self.error { try await closed.type(secret, replace: true) }].compactMap { $0 }
        errors += [await Self.error { try await Self.remote(tv).type(secret, replace: true) }].compactMap { $0 }
        tv.stop()
        let gone = Self.remote(tv, keys: Self.paired(tv), ready: .seconds(2))
        errors += [await Self.error { try await gone.type(secret, replace: true) }].compactMap { $0 }
        #expect(errors.count == 4)
        for error in errors {
            for text in hidden { #expect(!error.localizedDescription.contains(text), "\(error)") }
        }
    }

    @Test("A TV whose words echo the typed text (an ms.error, a close reason) then drops the channel: neither type's error nor the next call's holds the text, directly or through the tools")
    func theTVsWordsDontCarryTheText() async throws {
        let secret = "s3cret-Echoed"
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let remote = Self.remote(tv, keys: Self.paired(tv), keyGap: .milliseconds(500))
        tv.echoTypedTextInAnError = true
        let typed = await Self.error { try await remote.type(secret, replace: true) }
        #expect(typed != nil)
        #expect(typed?.localizedDescription.contains(secret) == false)
        let pressed = await Self.error { try await remote.press(.ok) }
        #expect(pressed?.localizedDescription.contains(secret) != true)

        let f = try SamsungToolsFixture(tv)
        var results = [try await f.call("remote_type", ["text": .string(secret), "replace": true, "submit": true])]
        results.append(try await f.call("remote_press", ["keys": ["OK"]]))
        results.append(try await f.call("remote_status", [:]))
        for result in results { #expect(!result.text.contains(secret), "\(SamsungToolsFixture.text(result))") }
        for row in try await f.store.agentActivity() {
            #expect(!row.summary.contains(secret))
            #expect(!(row.error ?? "").contains(secret))
        }
    }

    // MARK: - Apps

    @Test("Apps launch with POST and close with DELETE; 404, 401 and a redirect are refused, the redirect not followed")
    func appsLaunchAndClose() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let remote = Self.remote(tv, keys: Self.paired(tv))
        try await remote.launch("3201907018807")
        try await remote.close("AbCdEfGhIj.theApp")
        #expect(tv.http == ["POST /api/v2/applications/3201907018807", "DELETE /api/v2/applications/AbCdEfGhIj.theApp"])
        #expect(tv.upgrades.isEmpty)

        tv.update { $0.appStatus = 404 }
        let missing = await Self.error { try await remote.launch("111299001912") }
        guard case .refused(_, let text)? = missing as? TVRemoteError else { Issue.record("expected refused"); return }
        #expect(text.contains("no app 111299001912"))

        tv.update { $0.appStatus = 401 }
        let foreign = await Self.error { try await remote.close("111299001912") }
        #expect(foreign?.localizedDescription.contains("Host PC IP") == true)

        tv.update { $0.appStatus = 302 }
        let before = tv.http.count
        let moved = await Self.error { try await remote.launch("111299001912") }
        #expect(moved?.localizedDescription.contains("HTTP 302") == true)
        #expect(tv.http.count == before + 1)
    }

    @Test("An app id that could leave its path is refused before anything is sent")
    func appIdsAreChecked() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let remote = Self.remote(tv, keys: Self.paired(tv))
        for id in ["../x", "a/b", "a?b=c", "a b", "", String(repeating: "a", count: 129), "..", "a%2Fb", "é"] {
            await #expect(throws: TVRemoteError.self, "\(id)") { try await remote.launch(id) }
            await #expect(throws: TVRemoteError.self, "\(id)") { try await remote.close(id) }
            #expect(!SamsungRemote.isAppId(id), "\(id)")
        }
        #expect(SamsungRemote.isAppId(String(repeating: "a", count: 128)))
        #expect(tv.http.isEmpty)
    }

    @Test("The app list: the TV's reply, cleaned, at most 500; a TV that says nothing is unsupported after the wait")
    func appsListOrUnsupported() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        tv.update {
            $0.apps = FakeSamsungTV.appsReply([["appId": "111299001912", "app_type": 2, "is_lock": 0, "name": "YouTube",
                                                "icon": "/opt/share/webappservice/apps_icon/FirstScreen/111299001912/250x250.png"]])
        }
        let remote = Self.remote(tv, keys: Self.paired(tv), appsTimeout: .milliseconds(500))
        #expect(try await remote.apps() == [RemoteApp(id: "111299001912", title: "YouTube")])
        #expect(tv.frames.last == SamsungRemote.emit("ed.installedApp.get", to: "host"))

        let many: [JSON] = (0..<600).map { ["appId": .string("\($0)"), "name": "Line\nbreak"] }
        tv.update { $0.apps = FakeSamsungTV.appsReply(many) }
        let listed = try await remote.apps()
        #expect(listed.count == 500)
        #expect(listed.first == RemoteApp(id: "0", title: "Line break"))

        tv.update { $0.apps = nil }
        let started = ContinuousClock.now
        let error = await Self.error { _ = try await remote.apps() }
        guard case .unsupported? = error as? TVRemoteError else { Issue.record("expected unsupported"); return }
        #expect(started.duration(to: .now) >= .milliseconds(500))
        #expect(started.duration(to: .now) < .seconds(3))
    }

    @Test("No screenshot, and no foreground app")
    func screenshotIsUnsupported() async throws {
        let remote = SamsungRemote(host: Self.host, keys: MemoryRemoteKeyStore(),
                                   timing: RemoteDriver.Timing(ready: .seconds(1), info: .seconds(1), probe: .seconds(1)))
        let error = await Self.error { _ = try await remote.screenshot() }
        guard case .unsupported? = error as? TVRemoteError else { Issue.record("expected unsupported"); return }
        #expect(error?.localizedDescription.contains("X-Ray's `ui` toolbox") == true)
    }

    @Test("The foreground app is unknown")
    func foregroundIsUnknown() async throws {
        let remote = SamsungRemote(host: Self.host, keys: MemoryRemoteKeyStore(),
                                   timing: RemoteDriver.Timing(ready: .seconds(1), info: .seconds(1), probe: .seconds(1)))
        #expect(try await remote.foregroundApp() == nil)
    }

    // MARK: - Limits and trust

    @Test("A channel message over the limit, and an app reply over its limit, fail the call at the limit")
    func repliesAreBounded() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let padding = String(repeating: "x", count: SamsungRemote.messageLimit)
        tv.update { $0.apps = FakeSamsungTV.appsReply([["appId": "1", "name": .string(padding)]]) }
        let remote = Self.remote(tv, keys: Self.paired(tv))
        let started = ContinuousClock.now
        let error = await Self.error { _ = try await remote.apps() }
        guard case .refused(_, let text)? = error as? TVRemoteError else { Issue.record("expected refused, got \(String(describing: error))"); return }
        #expect(text.contains("1 MB"))
        #expect(started.duration(to: .now) < .seconds(3))

        tv.update { $0.appBody = Data(repeating: 0x20, count: SamsungRemote.replyLimit + 1) }
        let reply = await Self.error { try await remote.launch("111299001912") }
        guard case .refused(_, let over)? = reply as? TVRemoteError else { Issue.record("expected refused"); return }
        #expect(over.contains("64 KB"))
    }

    @Test("Another certificate at the address: certificateChanged, and no upgrade or request reached it")
    func anotherCertificateSendsNothing() async throws {
        let first = try await FakeSamsungTV.start()
        let pin = first.certificateHash
        first.stop()
        let tv = try await FakeSamsungTV.start(identity: 1)
        defer { tv.stop() }
        #expect(tv.certificateHash != pin)
        let keys = MemoryRemoteKeyStore()
        keys.save(RemoteCredential(driver: "samsung", clientKey: "T1", certSHA256: pin), for: Self.host)
        tv.update { _ = $0.known.insert("T1") }
        let remote = Self.remote(tv, keys: keys)
        await #expect(throws: TVRemoteError.certificateChanged(host: Self.host)) { try await remote.press(.ok) }
        await #expect(throws: TVRemoteError.certificateChanged(host: Self.host)) { try await remote.launch("111299001912") }
        #expect(tv.upgrades.isEmpty)
        #expect(tv.http.isEmpty)
        #expect(keys.load(Self.host)?.certSHA256 == pin)
    }

    @Test("The strip shows for a Samsung TV app's session")
    func stripShowsForSamsung() {
        #expect(RemoteStrip.isShown(enabled: true, isLive: true, platform: "samsung_tv", host: "192.168.1.70"))
        #expect(RemoteDriver.forPlatform("Samsung_TV")?.id == "samsung")
    }

    // MARK: - Sent, not confirmed

    @Test("Through the tools: a text, an Enter, a launch, a close the TV never confirms isn't \"nothing happened\", and isn't suggested again")
    func unconfirmedThroughTheTools() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        // The timeout covers the TLS handshake too, and the drop must arrive inside the key gap: both wide.
        let f = try SamsungToolsFixture(tv, requestTimeout: .seconds(2), keyGap: .milliseconds(500))
        func failure(_ tool: String, _ arguments: JSON) async throws -> String {
            let result = try await f.call(tool, arguments)
            #expect(result["isError"] == true)
            return SamsungToolsFixture.text(result)
        }
        // The app's session is what says whether it came up: a Samsung TV doesn't name its foreground app.
        for (action, what) in [("launch", "the launch of 3201907018807"), ("close", "the close of 3201907018807")] {
            for answer in [FakeSamsungTV.AppAnswer.silence, .drop] {
                tv.update { $0.appAnswer = answer }
                let app = try await failure("remote_app", ["action": .string(action), "appId": "3201907018807"])
                #expect(app.contains("Beaver sent \(what), and the TV didn't confirm it"), "\(answer): \(app)")
                #expect(app.contains("Example: beaver_status()") && !app.contains("remote_app("), "\(answer): \(app)")
            }
        }
        #expect(tv.http.filter { $0.hasPrefix("POST") } == Array(repeating: "POST /api/v2/applications/3201907018807", count: 2))

        tv.update { $0.dropOnInputEnd = true }
        let entered = try await failure("remote_type", ["text": "s3cret", "replace": true, "submit": true])
        #expect(entered.contains(", and Enter may not have been pressed: "), "\(entered)")
        #expect(entered.contains("Don't type it again.") && entered.contains("Example: remote_status("), "\(entered)")
        #expect(!entered.contains("remote_type(") && !entered.contains("remote_press("), "\(entered)")

        tv.echoTypedTextInAnError = true
        let typed = try await failure("remote_type", ["text": "s3cret", "replace": true])
        #expect(typed.contains("Beaver sent the text, and the TV didn't confirm it"), "\(typed)")
        #expect(!typed.contains("Nothing was typed") && !typed.contains("remote_type(") && !typed.contains("s3cret"), "\(typed)")
        #expect(typed.contains("Example: remote_status("), "\(typed)")
    }

    @Test("A launch that never left (TLS never finished, nothing listens) isn't unconfirmed")
    func aLaunchThatNeverLeft() async throws {
        // Takes the TCP connection and never answers the TLS handshake: no request can have been written.
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        let taken = Mutex<[NWConnection]>([])
        listener.newConnectionHandler = { c in taken.withLock { $0.append(c) }; c.start(queue: .global()) }
        listener.start(queue: .global())
        defer {
            listener.cancel()
            taken.withLock { for c in $0 { c.cancel() } }
        }
        try await waitUntil { listener.state == .ready }
        let port = try #require(listener.port).rawValue
        func launch(port: UInt16) async -> (any Error)? {
            let remote = SamsungRemote(host: Self.host, keys: MemoryRemoteKeyStore(), endpoints: { _ in
                SamsungRemote.Endpoints(rest: URL(string: "https://127.0.0.1:\(port)")!, channel: URL(string: "wss://127.0.0.1:\(port)")!)
            }, timing: RemoteDriver.Timing(ready: .seconds(5), info: .seconds(5), probe: .seconds(3)), requestTimeout: .seconds(2))
            return await Self.error { try await remote.launch("3201907018807") }
        }
        let stuck = await launch(port: port)
        #expect(!taken.withLock { $0.isEmpty })
        guard case .unreachable? = stuck as? TVRemoteError else { Issue.record("expected unreachable, got \(String(describing: stuck))"); return }
        // Port 1 on this Mac: refused.
        let refused = await launch(port: 1)
        #expect(refused as? TVRemoteError == .noRemote(host: Self.host, driver: "samsung"))
    }

    @Test("remote_status on a TV too old to drive suggests beaver_status, not itself")
    func statusOfAnOldTVDoesntSuggestItself() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        tv.update { $0.document = .samsung(tokenAuth: nil) }
        let status = SamsungToolsFixture.text(try await SamsungToolsFixture(tv).call("remote_status"))
        #expect(status.contains("2016–2017"), "\(status)")
        #expect(status.contains("Example: beaver_status() for the devices connected") && !status.contains("remote_status("), "\(status)")
    }

    // MARK: - Through the tools

    @Test("Through the tools: pair, status, press, type (never shown), launch, and the screenshot's instead")
    func throughTheTools() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let f = try SamsungToolsFixture(tv, paired: false)
        let (store, keys, call, text) = (f.store, f.keys, f.call, SamsungToolsFixture.text)
        let host: JSON = .string(Self.host)

        let paired = try await call("remote_pair", ["host": host])
        #expect(paired["isError"] == false, "\(text(paired))")
        #expect(paired["structuredContent"]?["outcome"] == "paired")
        #expect(paired["structuredContent"]?["driver"] == "samsung")
        #expect(text(paired).contains("QN65S95BAFXZA at \(Self.host)"))
        #expect(keys.load(Self.host)?.driver == "samsung")

        let status = try await call("remote_status", ["host": host])
        #expect(status["isError"] == false, "\(text(status))")
        #expect(status["structuredContent"]?["driver"] == "samsung")
        #expect(status["structuredContent"]?["capabilities"] == ["keys", "text", "apps", "power", "hold"])
        #expect(status["structuredContent"]?["foregroundApp"] == .null)
        #expect(status["structuredContent"]?["keys"]?.array?.count == RemoteKey.allCases.count)

        let pressed = try await call("remote_press", ["host": host, "keys": ["OK", "BACK"]])
        #expect(pressed["isError"] == false, "\(text(pressed))")
        try await waitUntil { tv.frames.count >= 2 }
        #expect(tv.frames.suffix(2).map { $0["params"]?["DataOfCmd"]?.string } == ["KEY_ENTER", "KEY_RETURN"])

        let secret = "s3cret-tools"
        let typed = try await call("remote_type", ["host": host, "text": .string(secret), "replace": true])
        #expect(typed["isError"] == false, "\(text(typed))")
        try await waitUntil { Self.sentTexts(tv) == [secret] }
        let blind = try await call("remote_type", ["host": host, "text": .string(secret)])
        #expect(blind["isError"] == true)
        #expect(text(blind).contains("replace: true"))
        for result in [typed, blind] {
            #expect(!result.text.contains(secret))
            #expect(!result.text.contains(Data(secret.utf8).base64EncodedString()))
        }
        for row in try await store.agentActivity() {
            #expect(!row.summary.contains(secret))
            #expect(!(row.error ?? "").contains(secret))
        }

        let launched = try await call("remote_app", ["host": host, "action": "launch", "appId": "3201907018807"])
        #expect(launched["isError"] == false, "\(text(launched))")
        #expect(tv.http.contains("POST /api/v2/applications/3201907018807"))

        let shot = try await call("remote_screenshot", ["host": host])
        #expect(shot["isError"] == true)
        #expect(text(shot).contains("X-Ray's `ui` toolbox"))
        #expect(text(shot).contains("Example:"))
    }

    @Test("Through the tools, a refusal in the driver's own words arrives whole: typing \"e\" with no keyboard open")
    func theDriversWordsArriveWhole() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        tv.update { $0.keyboardOnEnter = ("ab", false) }
        let f = try SamsungToolsFixture(tv)
        _ = try await f.call("remote_press", ["keys": ["OK"]])
        let submitted = try await f.call("remote_type", ["text": "x", "replace": true, "submit": true])
        #expect(submitted["isError"] == false, "\(SamsungToolsFixture.text(submitted))")
        try await Task.sleep(for: .milliseconds(100))   // the imeEnd, read well within the key gap Enter waited
        let refused = try await f.call("remote_type", ["text": "e", "replace": true])
        #expect(refused["isError"] == true)
        #expect(SamsungToolsFixture.text(refused).contains("no keyboard is open on the TV: focus a text field and press OK first"))
    }

    @Test("remote_status with apps on a TV that doesn't list them: the status, and why not, with what instead")
    func statusWithoutTheApps() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let f = try SamsungToolsFixture(tv)
        let status = try await f.call("remote_status", ["apps": true])
        let text = SamsungToolsFixture.text(status)
        #expect(status["isError"] == false, "\(text)")
        #expect(status["structuredContent"]?["paired"] == true)
        #expect(status["structuredContent"]?["apps"] == nil)
        #expect(text.contains("Apps: This Samsung TV doesn't list its apps"))
        #expect(text.contains("sdb shell 0 applist"))
        #expect(!text.contains("apps: true"))
    }

    @Test("Pairing a TV too old to pair says why, and doesn't suggest pairing again")
    func pairingAnOldTVDoesntSuggestPairing() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        tv.update { $0.document = .samsung(tokenAuth: nil) }
        let f = try SamsungToolsFixture(tv, paired: false)
        let paired = try await f.call("remote_pair")
        let text = SamsungToolsFixture.text(paired)
        #expect(paired["isError"] == true)
        #expect(text.contains("2016–2017"))
        #expect(!text.contains("remote_pair("))
        #expect(tv.upgrades.isEmpty)
    }

    @Test("No Next line suggests what a Samsung TV can't do: a screenshot, or its foreground app")
    func nextSuggestsOnlyWhatWorks() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let f = try SamsungToolsFixture(tv, paired: false)
        var results = [try await f.call("remote_pair"), try await f.call("remote_status"),
                       try await f.call("remote_press", ["keys": ["OK"]])]
        tv.update { $0.dropOnKey = "KEY_DOWN" }
        let partly = try await f.call("remote_press", ["keys": ["UP", "DOWN"]])
        #expect(SamsungToolsFixture.text(partly).contains("Sent UP; DOWN may not have arrived"))
        results += [partly,
                    try await f.call("remote_type", ["text": "news", "replace": true]),
                    try await f.call("remote_app", ["action": "launch", "appId": "3201907018807"])]
        for result in results {
            let text = SamsungToolsFixture.text(result)
            #expect(!text.contains("remote_screenshot"), "\(text)")
            #expect(!text.contains("foregroundApp"), "\(text)")
            #expect(!text.contains("foreground app and"), "\(text)")
        }
    }
}

/// Beaver's tools driving a `FakeSamsungTV`: the registry has `.samsung(endpoints:)` pointed at `tv`, and with
/// `paired`, the token "T1" is stored (pinned to the fake's certificate) and known to the TV. Every tool, over an
/// in-memory store whose journal a test can read (`store.agentActivity()`). Tests across drivers use it too.
struct SamsungToolsFixture {
    static let host = "127.0.0.1"
    let tv: FakeSamsungTV
    let store: LogStore
    let keys: MemoryRemoteKeyStore
    let remotes: TVRemotes
    let server: MCPServer

    init(_ tv: FakeSamsungTV, paired: Bool = true, requestTimeout: Duration = .seconds(10),
         keyGap: Duration = .milliseconds(120), powerOffMemory: Duration = TVRemotes.powerOffMemory,
         network: LocalNetwork = .none, powerOnTiming: TVRemotes.PowerOnTiming = .init()) throws {
        self.tv = tv
        store = try LogStore(source: .inMemory)
        keys = MemoryRemoteKeyStore()
        if paired {
            keys.save(RemoteCredential(driver: "samsung", clientKey: "T1", certSHA256: tv.certificateHash), for: Self.host)
            tv.update { _ = $0.known.insert("T1") }
        }
        remotes = TVRemotes(keys: keys, screenshots: FileManager.default.temporaryDirectory
            .appendingPathComponent("samsung-\(UUID().uuidString)"), drivers: [.samsung(endpoints: { _ in tv.endpoints },
                                                                                               requestTimeout: requestTimeout, keyGap: keyGap)],
                            powerOffMemory: powerOffMemory, powerOnTiming: powerOnTiming, network: network)
        server = MCPServer(tools: BeaverTools.all, context: makeContext(store, fakeUI: FakeUI(), remotes: remotes),
                           journal: AgentJournal(store: store))
    }

    /// One `tools/call` at the fake TV's host (unless `arguments` names another); the JSON-RPC result.
    func call(_ tool: String, _ arguments: JSON = [:]) async throws -> JSON {
        var arguments = arguments.object ?? [:]
        if arguments["host"] == nil { arguments["host"] = .string(Self.host) }
        let body = JSON.object(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                "params": ["name": .string(tool), "arguments": .object(arguments)]]).data()
        let data = try #require(await server.handle(body, client: "claude-code/2.1", protocolVersion: "2025-06-18"))
        return try #require(try JSON.parse(data)["result"])
    }

    /// A result's text: summary, body and Next.
    static func text(_ result: JSON) -> String { result["content"]?.array?.first?["text"]?.string ?? "" }
}

private struct Timeout: Error {}

private func waitUntil(_ timeout: Duration = .seconds(10), _ condition: @Sendable () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw Timeout()
}

/// A Samsung TV's port 8002 on loopback: TLS with a certificate like the TV's (no SAN, chains to nothing), the
/// info document and the app calls over HTTP, and the remote channel over a WebSocket — written by hand, so the
/// upgrade's path, name and token are recorded. Scripted per test; records every upgrade, frame and HTTP request.
final class FakeSamsungTV: Sendable {
    enum Document: Sendable {
        case samsung(power: String? = "on", tokenAuth: String? = "true")
        case json(JSON)
        case html
        /// JSON headers, then more than `infoLimit` bytes and no end.
        case huge
    }

    /// The verdict to a connection without a known token: the "prompt", answered.
    enum Answer: Sendable { case connect(token: JSON?), unauthorized, timeOut, silence, close }

    /// What an app call gets once the TV has all of it: `appStatus` and `appBody`, nothing, or a closed connection.
    enum AppAnswer: Sendable { case reply, silence, drop }

    struct Upgrade: Sendable, Equatable { var path: String; var name: String?; var token: String? }

    struct Script: Sendable {
        var document = Document.samsung()
        /// Tokens the TV knows: a connection carrying one gets `ms.channel.connect` at once.
        var known: Set<String> = []
        var prompt = Answer.connect(token: "T1")
        var promptDelay: Duration = .zero
        /// A new token for a known one, as TVs renew them.
        var renew: String?
        /// Events before the verdict.
        var before: [JSON] = []
        /// The reply to `ed.installedApp.get`; nil: silence, as 2020+ firmware.
        var apps: Data?
        var appStatus = 200
        var appBody = Data("true".utf8)
        var appAnswer = AppAnswer.reply
        /// The TV drops the channel when `SendInputEnd` (Enter) arrives, once.
        var dropOnInputEnd = false
        /// KEY_ENTER focuses a field: the keyboard opens holding this (`text` nil: no imeUpdate).
        var keyboardOnEnter: (text: String?, secret: Bool)?
        /// The TV drops the channel when this key (`KEY_…`) arrives, once.
        var dropOnKey: String?
        /// How late the TV says what its field holds.
        var echoDelay: Duration = .zero
        /// `echoTypedTextInAnError`.
        var echoTypedText = false
    }

    private struct State {
        var script = Script()
        var keyboard: (text: String, secret: Bool)?
        var upgrades: [Upgrade] = []
        var frames: [(message: JSON, at: ContinuousClock.Instant)] = []
        var http: [String] = []
        var sockets: [NWConnection] = []
        var connections: [NWConnection] = []
        var ended = 0
        var echoes = 0
    }
    private let state = Mutex(State())
    private let listener: NWListener
    private let queue = DispatchQueue(label: "FakeSamsungTV")
    let port: UInt16
    let certificateHash: String

    var endpoints: SamsungRemote.Endpoints {
        SamsungRemote.Endpoints(rest: URL(string: "https://127.0.0.1:\(port)")!, channel: URL(string: "wss://127.0.0.1:\(port)")!)
    }

    func update(_ change: (inout Script) -> Void) { state.withLock { change(&$0.script) } }
    var upgrades: [Upgrade] { state.withLock { $0.upgrades } }
    var frames: [JSON] { state.withLock { $0.frames.map(\.message) } }
    var frameTimes: [ContinuousClock.Instant] { state.withLock { $0.frames.map(\.at) } }
    var http: [String] { state.withLock { $0.http } }
    /// What the focused field holds.
    var field: String? { state.withLock { $0.keyboard?.text } }
    /// Channels that closed while the TV ran (`stop` closing them doesn't count).
    var endedSockets: Int { state.withLock { $0.ended } }

    /// A TV whose words echo typed text: every `SendInputString` gets an `ms.error` quoting the text, then a close
    /// frame whose reason quotes it too, and the channel drops. For checking that typed text stays out of errors.
    var echoTypedTextInAnError: Bool {
        get { state.withLock { $0.script.echoTypedText } }
        set { state.withLock { $0.script.echoTypedText = newValue } }
    }
    /// Texts answered with such an error.
    var echoes: Int { state.withLock { $0.echoes } }

    static func appsReply(_ apps: [JSON]) -> Data {
        JSON.object(["event": "ed.installedApp.get", "from": "host", "data": ["data": .array(apps)]]).data()
    }

    private init(listener: NWListener, certificateHash: String) {
        self.listener = listener
        port = listener.port?.rawValue ?? 0
        self.certificateHash = certificateHash
    }

    /// `identity` 0 or 1: two certificates, for the pin.
    static func start(identity: Int = 0) async throws -> FakeSamsungTV {
        let identity = identities[identity]
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, try #require(sec_identity_create(identity)))
        let params = NWParameters(tls: tls)
        // Loopback only: nothing on the network reaches the fake TV.
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let once = Mutex(false)
            listener.newConnectionHandler = { $0.cancel() }
            listener.stateUpdateHandler = { if case .ready = $0, !once.withLock({ let was = $0; $0 = true; return was }) { done.resume() } }
            listener.start(queue: DispatchQueue(label: "FakeSamsungTV.start"))
        }
        var certificate: SecCertificate?
        SecIdentityCopyCertificate(identity, &certificate)
        let der = SecCertificateCopyData(try #require(certificate)) as Data
        let tv = FakeSamsungTV(listener: listener,
                               certificateHash: SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined())
        listener.newConnectionHandler = { [weak tv] in tv?.serve($0) }
        return tv
    }

    func stop() {
        listener.cancel()
        for c in state.withLock({ s in defer { s.connections = []; s.sockets = [] }; return s.connections }) { c.cancel() }
    }

    // MARK: Identities

    /// Two RSA-2048 identities, made once with LibreSSL 3.3.6 (`openssl req -x509 -newkey rsa:2048 -subj
    /// "/C=KR/O=Samsung Electronics/CN=Samsung SmartViewSDK Cert. G2 (test N)"`, then `openssl pkcs12 -export`, password
    /// "beaver"): a v1 certificate with no extensions, so no SAN, like the TV's. Legacy PKCS#12 algorithms (RC2-40,
    /// 3DES): an EC key in the PKCS#12 doesn't import in memory. Imported to memory only: no keychain is touched.
    // A SecIdentity is immutable once made.
    nonisolated(unsafe) private static let identities: [SecIdentity] = [tv1, tv2].map { base64 in
        let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters)!
        var items: CFArray?
        let options: [String: Any] = [kSecImportExportPassphrase as String: "beaver", kSecImportToMemoryOnly as String: true]
        precondition(SecPKCS12Import(data as CFData, options as CFDictionary, &items) == errSecSuccess)
        let first = (items as! [[String: Any]])[0]
        return first[kSecImportItemIdentity as String] as! SecIdentity
    }

    private static let tv1 = """
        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
        """

    private static let tv2 = """
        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
        """

    // MARK: Serving

    private func serve(_ c: NWConnection) {
        state.withLock { $0.connections.append(c) }
        c.stateUpdateHandler = { [weak self] in
            if case .failed = $0 { c.cancel() }
            if case .cancelled = $0 { self?.state.withLock { s in if s.sockets.contains(where: { $0 === c }) { s.ended += 1 } } }
        }
        c.start(queue: queue)
        readHead(c, Data())
    }

    private func readHead(_ c: NWConnection, _ buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, done, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if error == nil, !done, buffer.count < 65_536 { readHead(c, buffer) } else { c.cancel() }
                return
            }
            let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let request = lines[0].split(separator: " ").map(String.init)
            guard request.count >= 2 else { return c.cancel() }
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            if headers["upgrade"]?.lowercased() == "websocket" {
                upgrade(c, target: request[1], key: headers["sec-websocket-key"] ?? "")
            } else {
                answerHTTP(c, method: request[0], target: request[1])
            }
        }
    }

    private func answerHTTP(_ c: NWConnection, method: String, target: String) {
        let script = state.withLock { s in s.http.append("\(method) \(target)"); return s.script }
        func respond(_ status: Int, _ body: Data, type: String = "application/json", extra: String = "") {
            let head = "HTTP/1.1 \(status) X\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n\(extra)Connection: close\r\n\r\n"
            c.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in c.cancel() })
        }
        if method == "GET", target == "/api/v2/" {
            switch script.document {
            case .samsung(let power, let auth):
                var device: [String: JSON] = ["type": "Samsung SmartTV", "modelName": "QN65S95BAFXZA", "name": "[TV] Samsung",
                                              "OS": "Tizen", "ip": "10.0.0.99", "developerIP": "0.0.0.0"]
                if let power { device["PowerState"] = .string(power) }
                if let auth { device["TokenAuthSupport"] = .string(auth) }
                respond(200, JSON.object(["device": .object(device), "type": "Samsung SmartTV", "name": "[TV] Samsung",
                                          "uri": "https://10.0.0.99:8002/api/v2/", "version": "2.0.25"]).data())
            case .json(let document):
                respond(200, document.data())
            case .html:
                respond(200, Data("<html><body>Router login</body></html>".utf8), type: "text/html")
            case .huge:
                c.send(content: Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"pad\":\"".utf8)
                       + Data(repeating: 0x61, count: SamsungRemote.infoLimit + 65_536), completion: .idempotent)
            }
        } else if target.hasPrefix("/api/v2/applications/") {
            if script.appAnswer != .reply {
                if script.appAnswer == .drop { c.cancel() }
            } else if script.appStatus == 302 {
                respond(302, Data(), extra: "Location: https://127.0.0.1:\(port)/api/v2/elsewhere\r\n")
            } else {
                respond(script.appStatus, script.appBody)
            }
        } else {
            respond(404, Data(#"{"code":404,"message":"Not found error.","status":404}"#.utf8))
        }
    }

    private func upgrade(_ c: NWConnection, target: String, key: String) {
        let items = URLComponents(string: "https://tv\(target)")?.queryItems ?? []
        let name = items.first { $0.name == "name" }?.value.flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) }
        let token = items.first { $0.name == "token" }?.value
        let path = String(target.split(separator: "?", maxSplits: 1).first ?? "")
        let (answer, delay, before) = state.withLock { s -> (Answer, Duration, [JSON]) in
            s.upgrades.append(Upgrade(path: path, name: name, token: token))
            s.sockets.append(c)
            if let token, s.script.known.contains(token) {
                let renewed = s.script.renew ?? token
                s.script.known.insert(renewed)
                return (.connect(token: .string(renewed)), .zero, s.script.before)
            }
            return (s.script.prompt, s.script.promptDelay, s.script.before)
        }
        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
        c.send(content: Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n".utf8),
               completion: .idempotent)
        for event in before { send(event, on: c) }
        let seconds = Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.verdict(answer, on: c) }
        readFrame(c)
    }

    private func verdict(_ answer: Answer, on c: NWConnection) {
        switch answer {
        case .connect(let token):
            if let issued = token?.string ?? token?.int.map(String.init) { state.withLock { _ = $0.script.known.insert(issued) } }
            var data: [String: JSON] = ["id": "1231232-c", "clients": [["attributes": ["name": "QmVhdmVy"], "deviceName": "QmVhdmVy",
                                                                       "id": "1231232-c", "isHost": false]]]
            if let token { data["token"] = token }
            send(["event": "ms.channel.connect", "data": .object(data)], on: c)
        case .unauthorized:
            send(["event": "ms.channel.unauthorized", "from": "host"], on: c)
        case .timeOut:
            send(["event": "ms.channel.timeOut"], on: c)
            c.send(content: Self.frame(0x8, Data([0x03, 0xEA])), completion: .contentProcessed { _ in c.cancel() })
        case .silence:
            break
        case .close:
            c.cancel()
        }
    }

    private func handle(_ m: JSON, on c: NWConnection) {
        let params = m["params"]
        switch (m["method"]?.string, params?["TypeOfRemote"]?.string) {
        case ("ms.remote.control", "SendRemoteKey"?):
            let drop = state.withLock { s -> Bool in
                guard let key = params?["DataOfCmd"]?.string, s.script.dropOnKey == key else { return false }
                s.script.dropOnKey = nil
                return true
            }
            if drop { return c.cancel() }
            guard params?["DataOfCmd"] == "KEY_ENTER", let open = state.withLock({ $0.script.keyboardOnEnter }) else { return }
            state.withLock { $0.keyboard = (open.text ?? "", open.secret) }
            send(["event": "ms.remote.imeStart", "data": open.secret ? "password" : "url", "entrylimit": 2048], on: c)
            if let text = open.text { imeUpdate(open.secret ? "" : text, on: c) }
        case ("ms.remote.control", "SendInputString"?):
            let text = params?["Cmd"]?.string.flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
            if state.withLock({ $0.script.echoTypedText }) {
                state.withLock { $0.echoes += 1 }
                send(["event": "ms.error", "data": ["message": .string("unexpected input: \(text)")]], on: c)
                let reason = Data("bad input \(text)".utf8.prefix(120))
                return c.send(content: Self.frame(0x8, Data([0x03, 0xEF]) + reason), completion: .contentProcessed { _ in c.cancel() })
            }
            // SendInputString replaces the field; with no keyboard open it does nothing.
            guard let secret = state.withLock({ s -> Bool? in
                guard let open = s.keyboard else { return nil }
                s.keyboard = (text, open.secret)
                return open.secret
            }) else { return }
            let late = state.withLock { $0.script.echoDelay }.components
            queue.asyncAfter(deadline: .now() + Double(late.seconds) + Double(late.attoseconds) / 1e18) { [weak self] in
                self?.imeUpdate(secret ? "" : text, on: c)
            }
        case ("ms.remote.control", "SendInputEnd"?):
            if state.withLock({ s in defer { s.script.dropOnInputEnd = false }; return s.script.dropOnInputEnd }) { return c.cancel() }
            guard state.withLock({ s in defer { s.keyboard = nil }; return s.keyboard != nil }) else { return }
            send(["event": "ms.remote.imeEnd", "from": "host"], on: c)
        case ("ms.channel.emit", _) where params?["event"] == "ed.installedApp.get":
            if let apps = state.withLock({ $0.script.apps }) { c.send(content: Self.frame(0x1, apps), completion: .idempotent) }
        default:
            break
        }
    }

    private func imeUpdate(_ text: String, on c: NWConnection) {
        send(["event": "ms.remote.imeUpdate", "data": .string(Data(text.utf8).base64EncodedString()), "entrylimit": 2048], on: c)
    }

    // MARK: WebSocket frames (RFC 6455): the client masks, the server doesn't.

    private func send(_ message: JSON, on c: NWConnection) {
        c.send(content: Self.frame(0x1, message.data()), completion: .idempotent)
    }

    private static func frame(_ opcode: UInt8, _ payload: Data) -> Data {
        var frame = Data([0x80 | opcode])
        switch payload.count {
        case ..<126: frame.append(UInt8(payload.count))
        case ...0xFFFF: frame.append(contentsOf: [126, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
        default:
            frame.append(127)
            for shift in stride(from: 56, through: 0, by: -8) { frame.append(UInt8((payload.count >> shift) & 0xFF)) }
        }
        return frame + payload
    }

    /// Exactly `count` bytes, or the connection closes.
    private func read(_ c: NWConnection, _ count: Int, _ then: @escaping @Sendable ([UInt8]) -> Void) {
        guard count > 0 else { return then([]) }
        c.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
            guard let data, data.count == count, error == nil else { return c.cancel() }
            then([UInt8](data))
        }
    }

    private func readFrame(_ c: NWConnection) {
        read(c, 2) { [weak self] head in
            guard let self else { return }
            let opcode = head[0] & 0x0F, masked = head[1] & 0x80 != 0, short = Int(head[1] & 0x7F)
            read(c, short == 126 ? 2 : short == 127 ? 8 : 0) { extended in
                let length = extended.isEmpty ? short : extended.reduce(0) { $0 << 8 | Int($1) }
                self.read(c, masked ? 4 : 0) { mask in
                    self.read(c, length) { payload in
                        let bytes = mask.isEmpty ? payload : payload.enumerated().map { $1 ^ mask[$0 % 4] }
                        self.received(opcode, Data(bytes), on: c)
                    }
                }
            }
        }
    }

    private func received(_ opcode: UInt8, _ payload: Data, on c: NWConnection) {
        switch opcode {
        case 0x1:
            if let m = try? JSON.parse(payload) {
                state.withLock { $0.frames.append((m, .now)) }
                handle(m, on: c)
            }
        case 0x8:
            c.send(content: Self.frame(0x8, Data()), completion: .contentProcessed { _ in c.cancel() })
            return
        case 0x9:
            c.send(content: Self.frame(0xA, payload), completion: .idempotent)
        default:
            break
        }
        readFrame(c)
    }
}
