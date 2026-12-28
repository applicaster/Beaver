import Testing
import Foundation
import Network
import ImageIO
import CoreGraphics
import Synchronization
@testable import BeaverCore

/// D104: an Android TV or Fire TV over ADB, against `FakeADB` on loopback.
@Suite("Android TV remote")
struct AndroidRemoteTests {

    private static let host = "127.0.0.1"

    private static func remote(_ fake: FakeADB, _ keys: MemoryRemoteKeyStore, ready: Duration = .seconds(5),
                               requestTimeout: Duration = .seconds(5), textLimit: Int = AndroidRemote.textLimit,
                               screenshotLimit: Int = AndroidRemote.screenshotLimit, info: Duration = .seconds(5),
                               idleLimit: Duration = .seconds(60), waits: Duration = .seconds(30)) -> AndroidRemote {
        AndroidRemote(host: host, keys: keys, port: fake.port,
                      timing: RemoteDriver.Timing(ready: ready, info: info, probe: .seconds(3)),
                      requestTimeout: requestTimeout, textLimit: textLimit, screenshotLimit: screenshotLimit,
                      idleLimit: idleLimit, waitsForSignIn: waits)
    }

    /// A registry that has to probe: the fake's driver, and a kind of remote that is never there.
    private static func registry(_ fake: FakeADB, _ keys: MemoryRemoteKeyStore = MemoryRemoteKeyStore(),
                                 waits: Duration = .seconds(30)) -> TVRemotes {
        let nobody = FakeRemoteDriver.Log()
        nobody.update { $0.answers = false }
        return TVRemotes(keys: keys, drivers: [FakeRemoteDriver.driver(id: "adb-nobody", log: nobody),
                                               .androidTV(port: fake.port, waitsForSignIn: waits)],
                         readyTimeout: .seconds(30))
    }

    private static let screencap = "screencap -p 2>/dev/null"

    private static func monkey(_ id: String, _ category: String) -> String {
        "monkey -p \(id) -c android.intent.category.\(category) --pct-syskeys 0 1"
    }

    /// A key store holding a key the fake trusts.
    private static func paired(_ fake: FakeADB, key: ADBKey = ADBTests.key) throws -> MemoryRemoteKeyStore {
        let keys = MemoryRemoteKeyStore()
        fake.trust(try key.publicKey().modulus)
        keys.save(credential(key), for: host)
        return keys
    }

    /// A key store holding a key the TV doesn't know yet. Pairing uses it instead of making one: RSA key generation
    /// takes up to a second of CPU, which starves timing-sensitive tests running alongside.
    private static func unpaired(key: ADBKey = ADBTests.key) -> MemoryRemoteKeyStore {
        let keys = MemoryRemoteKeyStore()
        keys.save(credential(key), for: host)
        return keys
    }

    private static func credential(_ key: ADBKey) -> RemoteCredential {
        RemoteCredential(driver: "androidtv", clientKey: key.der.base64EncodedString())
    }

    private static func deadline(_ duration: Duration) -> ContinuousClock.Instant { .now.advanced(by: duration) }

    private static func storedKey(_ keys: MemoryRemoteKeyStore) throws -> ADBKey {
        let credential = try #require(keys.load(host))
        return try ADBKey(der: try #require(Data(base64Encoded: credential.clientKey)))
    }

    // MARK: - Pairing

    @Test("Pairing shows the dialog once: the key sent is the one stored; later connections sign in without it")
    func pairShowsTheDialogOnce() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.dialog = .acceptAlways(after: .milliseconds(200))
        let keys = Self.unpaired()
        let remote = Self.remote(fake, keys)
        #expect(try await remote.pair(code: nil, until: Self.deadline(.seconds(5))) == .paired(already: false))
        let sent = try #require(fake.publicKeys.first)
        let stored = try Self.storedKey(keys).publicKey().modulus
        #expect(sent.modulus == stored)
        #expect(keys.load(Self.host)?.driver == "androidtv")
        #expect(keys.load(Self.host)?.certSHA256 == nil)
        #expect(sent.label.hasPrefix("beaver@"))
        #expect(sent.label.dropFirst(7).allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        #expect(AndroidRemote.keyLabel.hasPrefix("beaver@") && AndroidRemote.keyLabel.count > 7)

        #expect(try await remote.pair(code: nil, until: Self.deadline(.seconds(5))) == .paired(already: true))
        await remote.disconnect()
        try await remote.press(.ok)
        #expect(fake.publicKeys.count == 1)
        #expect(fake.commands == ["input keyevent 23"])
        #expect(fake.problems.isEmpty)
    }

    @Test("A Deny is silence: pairingTimedOut at the deadline, and the stored key stays as it was")
    func denyIsSilence() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.dialog = .never
        let keys = Self.unpaired()
        let started = ContinuousClock.now
        await #expect(throws: TVRemoteError.pairingTimedOut(host: Self.host, driver: "androidtv")) {
            try await Self.remote(fake, keys).pair(code: nil, until: Self.deadline(.seconds(3)))
        }
        let took = started.duration(to: .now)
        #expect(took >= .milliseconds(2900) && took < .seconds(10))
        #expect(fake.publicKeys.count == 1)
        #expect(keys.load(Self.host) == Self.credential(ADBTests.key))
    }

    @Test("A TV that hangs up on its dialog: unreachable, not a pairing nobody accepted")
    func aHangUpOnTheDialog() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.dialog = .close
        await #expect(throws: TVRemoteError.unreachable(host: Self.host, reason: "the TV closed the connection")) {
            try await Self.remote(fake, Self.unpaired()).pair(code: nil, until: Self.deadline(.seconds(5)))
        }
        #expect(fake.publicKeys.count == 1)
    }

    /// A key store slower than the pairing's deadline, like making a key on a busy Mac.
    private struct SlowKeys: RemoteKeyStore {
        let keys: MemoryRemoteKeyStore
        func load(_ host: String) -> RemoteCredential? { Thread.sleep(forTimeInterval: 0.3); return keys.load(host) }
        func save(_ credential: RemoteCredential, for host: String) { keys.save(credential, for: host) }
        func remove(_ host: String) { keys.remove(host) }
        func hosts() -> [String] { keys.hosts() }
    }

    @Test("Having the key ready only past the deadline is pairingTimedOut, not a TV that can't be reached")
    func aLateKeyIsATimeout() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        let remote = AndroidRemote(host: Self.host, keys: SlowKeys(keys: Self.unpaired()), port: fake.port,
                                   timing: RemoteDriver.Timing(ready: .seconds(5), info: .seconds(5), probe: .seconds(3)))
        await #expect(throws: TVRemoteError.pairingTimedOut(host: Self.host, driver: "androidtv")) {
            try await remote.pair(code: nil, until: Self.deadline(.milliseconds(150)))
        }
        #expect(fake.connections == 0)
    }

    @Test("Accepted without Always allow: the next connection is notPaired, the key is dropped, and no public key goes out")
    func acceptedOnceIsForgotten() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.dialog = .accept(after: .milliseconds(100))
        let keys = Self.unpaired()
        let remote = Self.remote(fake, keys)
        #expect(try await remote.pair(code: nil, until: Self.deadline(.seconds(5))) == .paired(already: false))
        // That connection is trusted while it lasts.
        try await remote.press(.ok)
        await remote.disconnect()
        await #expect(throws: TVRemoteError.notPaired(host: Self.host, driver: "androidtv")) { try await remote.press(.ok) }
        #expect(keys.load(Self.host) == nil)
        let second = fake.packets.filter { $0.connection == 2 }
        #expect(second.contains { $0.command == ADBPacket.auth && $0.arg0 == 2 })
        #expect(!second.contains { $0.command == ADBPacket.auth && $0.arg0 == 3 })
        #expect(!second.contains { $0.command == ADBPacket.open })
        // Without a key nothing more reaches the TV.
        await #expect(throws: TVRemoteError.notPaired(host: Self.host, driver: "androidtv")) { try await remote.press(.ok) }
        #expect(fake.connections == 2)
    }

    @Test("Pairing again sends the stored key's public half; with none stored, a new key's")
    func pairingKeepsItsKey() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.dialog = .acceptAlways(after: .milliseconds(50))
        let keys = MemoryRemoteKeyStore()
        let stored = ADBTests.key
        keys.save(Self.credential(stored), for: Self.host)   // a key the TV forgot
        let remote = Self.remote(fake, keys)
        #expect(try await remote.pair(code: nil, until: Self.deadline(.seconds(5))) == .paired(already: false))
        let storedModulus = try stored.publicKey().modulus
        #expect(fake.publicKeys.last?.modulus == storedModulus)
        #expect(keys.load(Self.host) == Self.credential(stored))

        keys.remove(Self.host)
        fake.untrustAll()
        #expect(try await remote.pair(code: nil, until: Self.deadline(.seconds(5))) == .paired(already: false))
        #expect(fake.publicKeys.count == 2)
        #expect(fake.publicKeys.last?.modulus != storedModulus)
        let replaced = try Self.storedKey(keys).publicKey().modulus
        #expect(fake.publicKeys.last?.modulus == replaced)
    }

    @Test("A TV without auth pairs with no dialog; its key is never used")
    func noAuthTVPairsWithoutADialog() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.profile = .noAuth
        let keys = Self.unpaired()
        let remote = Self.remote(fake, keys)
        #expect(try await remote.pair(code: nil, until: Self.deadline(.seconds(5))) == .paired(already: true))
        #expect(keys.load(Self.host) == Self.credential(ADBTests.key))
        try await remote.press(.home)
        #expect(!fake.packets.contains { $0.command == ADBPacket.auth })
        #expect(fake.commands == ["input keyevent 3"])
    }

    @Test("Wireless debugging (STLS) is unsupported from probe, pair and a call, naming what to turn on")
    func wirelessDebuggingIsUnsupported() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.profile = .tls
        let keys = try Self.paired(fake)
        let remote = Self.remote(fake, keys)
        func isWireless(_ error: (any Error)?) -> Bool {
            guard case .unsupported? = error as? TVRemoteError, let text = error?.localizedDescription else { return false }
            return text.contains("Network debugging") && text.contains("adb tcpip 5555")
        }
        #expect(isWireless(await remote.probe()))
        do { _ = try await remote.pair(code: nil, until: Self.deadline(.seconds(5))); Issue.record("paired") } catch { #expect(isWireless(error)) }
        do { try await remote.press(.ok); Issue.record("pressed") } catch { #expect(isWireless(error)) }
        #expect(keys.load(Self.host) != nil)
        #expect(!fake.packets.contains { $0.command != ADBPacket.cnxn })
    }

    @Test("A probe is one CNXN and nothing else, its connection closed once nobody signs in on it; a closed port is noRemote")
    func probeShowsNothing() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        let keys = MemoryRemoteKeyStore()
        #expect(await Self.remote(fake, keys, waits: .milliseconds(200)).probe() == nil)
        try await until { fake.hangUps == 1 }
        #expect(fake.packets.map(\.command) == [ADBPacket.cnxn])
        #expect(fake.publicKeys.isEmpty)
        await fake.stopListening()
        #expect(await Self.remote(fake, keys).probe() == .noRemote(host: Self.host, driver: "androidtv"))
        #expect(TVRemoteError.noRemote(host: Self.host, driver: "androidtv").localizedDescription.contains("port 5555"))
    }

    // MARK: - One connection from the probe to the sign-in

    @Test("Pairing with no driver named signs in on the connection the probe opened: a TV that serves only its first one pairs")
    func pairingUsesTheProbesConnection() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.serves = 1
        fake.dialog = .acceptAlways(after: .milliseconds(50))
        let keys = MemoryRemoteKeyStore()
        let outcome = try await Self.registry(fake, keys).pair(Self.host, timeout: .seconds(60))
        #expect(outcome == .paired(RemoteInfo(driver: "androidtv", host: Self.host, model: "SHIELD Android TV", osVersion: "Android 11")))
        #expect(keys.load(Self.host)?.driver == "androidtv")
        #expect(fake.connections == 1)
        #expect(fake.greetings == 1)
        #expect(fake.publicKeys.count == 1)
        #expect(fake.problems.isEmpty)
    }

    @Test("A probe, then a separate pairing or command within the wait: still the probe's connection")
    func aLaterCallUsesTheProbesConnection() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.serves = 1
        fake.dialog = .acceptAlways(after: .milliseconds(50))
        let remotes = Self.registry(fake, Self.unpaired())
        #expect(await remotes.detect(Self.host).map(\.id) == ["androidtv"])
        guard case .paired = try await remotes.pair(Self.host, driver: "androidtv", timeout: .seconds(30)) else { Issue.record("not paired"); return }
        #expect(fake.connections == 1 && fake.greetings == 1)

        let known = try await FakeADB.start()
        defer { known.stop() }
        known.serves = 1
        let paired = Self.registry(known, try Self.paired(known))
        #expect(await paired.unreachableReason(Self.host) == nil)
        try await paired.withRemote(Self.host) { try await $0.press(.ok) }
        #expect(known.commands == ["input keyevent 23"])
        #expect(known.connections == 1 && known.greetings == 1)
    }

    @Test("A probe nobody follows lets go of its connection after the wait; a later pairing opens a new one")
    func anUnfollowedProbeLetsGo() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.dialog = .acceptAlways(after: .milliseconds(50))
        let remote = Self.remote(fake, Self.unpaired(), waits: .milliseconds(200))
        #expect(await remote.probe() == nil)
        try await until { fake.hangUps == 1 }
        #expect(fake.connections == 1)
        #expect(try await remote.pair(code: nil, until: Self.deadline(.seconds(10))) == .paired(already: false))
        #expect(fake.connections == 2)
    }

    @Test("A second probe while a connection waits opens none, and the first keeps waiting")
    func aSecondProbeOpensNothing() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        let remotes = Self.registry(fake)
        #expect(await remotes.detect(Self.host).map(\.id) == ["androidtv"])
        #expect(await remotes.unreachableReason(Self.host, driver: "androidtv") == nil)
        #expect(fake.connections == 1 && fake.greetings == 1)
        #expect(fake.hangUps == 0)
    }

    @Test("A waiting connection the TV closed meanwhile: pairing signs in on a new one")
    func aStaleWaitingConnection() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.dialog = .acceptAlways(after: .milliseconds(50))
        let remote = Self.remote(fake, Self.unpaired())
        #expect(await remote.probe() == nil)
        fake.dropConnections()
        #expect(try await remote.pair(code: nil, until: Self.deadline(.seconds(10))) == .paired(already: false))
        #expect(fake.connections == 2)
        #expect(fake.publicKeys.count == 1)
    }

    @Test("A TV that hangs up on its dialog on the probe's connection isn't asked again: one public key a call")
    func aHangUpOnTheProbesConnection() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.dialog = .close
        let remote = Self.remote(fake, Self.unpaired())
        #expect(await remote.probe() == nil)
        await #expect(throws: TVRemoteError.unreachable(host: Self.host, reason: "the TV closed the connection")) {
            try await remote.pair(code: nil, until: Self.deadline(.seconds(10)))
        }
        #expect(fake.publicKeys.count == 1)
        #expect(fake.connections == 1)
    }

    @Test("A TV without auth is signed in at once: a probe has nothing to keep waiting, and closes its connection")
    func aNoAuthProbeKeepsNothing() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.profile = .noAuth
        #expect(await Self.remote(fake, Self.unpaired()).probe() == nil)
        try await until { fake.hangUps == 1 }
    }

    @Test("A port that takes the connection and closes it at once says so, from a status, a pairing and a save, whichever kind is named")
    func aPortThatClosesAtOnce() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.serves = 0
        let closed = TVRemoteError.refused(
            what: "the connection", text: "it accepts a connection on port \(fake.port) and closes it at once. On the TV turn Network "
                + "debugging (Fire TV: ADB debugging) off and on, and check that no other computer's adb is connected to it")
        #expect(await Self.remote(fake, Self.unpaired()).probe() == closed)
        let remotes = Self.registry(fake)
        #expect(await remotes.detect(Self.host).isEmpty)
        #expect(await remotes.unreachableReason(Self.host, driver: "androidtv") == closed.localizedDescription)
        #expect(await remotes.unreachableReason(Self.host) == closed.localizedDescription)
        await #expect(throws: closed) { try await Self.registry(fake, Self.unpaired()).pair(Self.host, driver: "androidtv", timeout: .seconds(30)) }
        await #expect(throws: closed) { try await remotes.pair(Self.host, timeout: .seconds(30)) }
        await #expect(throws: closed) { try await remotes.save(Self.host) }
        // A key the TV may still know stays.
        let keys = try Self.paired(fake)
        await #expect(throws: closed) { try await Self.remote(fake, keys).press(.ok) }
        #expect(keys.load(Self.host) != nil)

        let tools = try fake.tools(keys: MemoryRemoteKeyStore())
        defer { tools.cleanUp() }
        for tool in ["remote_status", "remote_pair"] {
            let said = try await tools.call(tool, ["host": "127.0.0.1"]).text
            #expect(said.contains("ADB debugging) off and on, and check that no other computer's adb is connected to it"), "\(said)")
            #expect(!said.contains("nothing answers"), "\(said)")
        }
    }

    // MARK: - The wire on old Android

    @Test("Old Android: checksums on every packet, OPEN ends in NUL with arg1 0, a 300 KB PNG through 4096-byte packets")
    func oldAndroid() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.profile = .old
        let png = pngData(width: 400, height: 260, noise: true)
        #expect(png.count > 300_000)
        fake.reply(Self.screencap, .output(png))
        let keys = try Self.paired(fake)
        let remote = Self.remote(fake, keys)
        try await remote.press(.ok)
        let image = try await remote.screenshot()
        #expect(image == RemoteImage(data: png, mimeType: "image/png", width: 400, height: 260))
        #expect(fake.sentWrites >= png.count / 4096)
        #expect(!fake.packets.isEmpty && fake.packets.allSatisfy(\.checksumOK))
        let opens = fake.packets.filter { $0.command == ADBPacket.open }
        #expect(opens.count == 2 && opens.allSatisfy { $0.payload.last == 0 && $0.arg1 == 0 })
        #expect(fake.commands == ["input keyevent 23", Self.screencap])
        #expect(fake.problems.isEmpty)
    }

    @Test("A command longer than the TV's packets is refused before it is sent; a shorter one goes on the same connection")
    func aCommandOverMaxData() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.profile = .old
        let remote = Self.remote(fake, try Self.paired(fake))
        // 1000 quotes are 4000 bytes in the shell's quoting: with the clear, over Android 5-6's 4096.
        do {
            try await remote.type(String(repeating: "'", count: 1000), replace: true)
            Issue.record("typed")
        } catch {
            guard case .unsupported? = error as? TVRemoteError else { Issue.record("\(error)"); return }
            #expect(error.localizedDescription.contains("at most 4096 bytes"))
            #expect(!error.localizedDescription.contains("'''"))
        }
        #expect(fake.commands.isEmpty)
        try await remote.press(.ok)
        #expect(fake.commands == ["input keyevent 23"])
        #expect(fake.connections == 1)
        #expect(fake.problems.isEmpty)
    }

    @Test("A packet for another stream is ignored: what an earlier command left behind is in no later answer or error")
    func anotherStreamsPacketsAreIgnored() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.reply("input keyevent 23", .stray(Data("Error: s3cret".utf8), then: Data()))
        fake.reply(AndroidRemote.foregroundCommand,
                   .stray(Data("ActivityRecord{1 u0 com.stray.app/.A t1}\n".utf8),
                          then: Data("mResumedActivity: ActivityRecord{2 u0 com.x.y/.Main t2}\n".utf8)))
        let remote = Self.remote(fake, try Self.paired(fake))
        try await remote.press(.ok)
        #expect(try await remote.foregroundApp() == "com.x.y")
        #expect(fake.connections == 1)
    }

    @Test("What isn't ADB ends the connection: a wrong magic mid-command, a sign-in token of the wrong size")
    func malformedPacketsEndTheConnection() async throws {
        func refusal(_ body: () async throws -> Void) async -> String? {
            do { try await body(); return nil } catch {
                guard case .refused(_, let text)? = error as? TVRemoteError else { return "\(error)" }
                return text
            }
        }
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.reply(AndroidRemote.foregroundCommand, .badMagic)
        let remote = Self.remote(fake, try Self.paired(fake))
        #expect(await refusal { _ = try await remote.foregroundApp() }?.contains("wrong magic") == true)
        try await until { fake.hangUps == 1 }
        // The next command signs in on a new connection.
        try await remote.press(.ok)
        #expect(fake.connections == 2)

        await remote.disconnect()
        fake.tokenSize = 19
        #expect(await refusal { try await remote.press(.ok) }?.contains("a sign-in token that isn't 20 bytes") == true)
        try await until { fake.hangUps == 3 }
        #expect(!fake.packets.contains { $0.connection == 3 && $0.command != ADBPacket.cnxn })
        #expect(fake.commands == [AndroidRemote.foregroundCommand, "input keyevent 23"])
    }

    // MARK: - Keys and text

    @Test("Keys are keyevents, one stream each, finished at the TV's CLSE; EXIT has no code")
    func keysAreKeyEvents() async throws {
        let table: [RemoteKey: Int] = [
            .up: 19, .down: 20, .left: 21, .right: 22, .ok: 23, .back: 4, .home: 3, .menu: 82, .info: 165, .play: 126,
            .pause: 127, .stop: 86, .rewind: 89, .fastForward: 90, .red: 183, .green: 184, .yellow: 185, .blue: 186,
            .digit0: 7, .digit1: 8, .digit2: 9, .digit3: 10, .digit4: 11, .digit5: 12, .digit6: 13, .digit7: 14,
            .digit8: 15, .digit9: 16, .volumeUp: 24, .volumeDown: 25, .mute: 164, .channelUp: 166, .channelDown: 167,
            .input: 178,
        ]
        for key in RemoteKey.allCases { #expect(AndroidRemote.keyCode(key) == table[key], "\(key)") }
        #expect(AndroidRemote.keyCode(.exit) == nil)
        #expect(RemoteDriver.androidTV().keys == RemoteKey.allCases.filter { $0 != .exit })

        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.reply("input keyevent 23", .output(Data(), delay: .milliseconds(300)))
        let remote = Self.remote(fake, try Self.paired(fake))
        let started = ContinuousClock.now
        try await remote.press(.ok)
        #expect(started.duration(to: .now) >= .milliseconds(300))
        #expect(fake.commands == ["input keyevent 23"])
        await #expect(throws: TVRemoteError.self) { try await remote.press(.exit) }
        #expect(fake.commands.count == 1)
        try await remote.press(.input)
        // KEYCODE_SLEEP, never KEYCODE_POWER (26): that one would wake a TV that sleeps (D108).
        #expect(try await remote.powerOff())
        #expect(fake.commands.suffix(2) == ["input keyevent 178", "input keyevent 223"])
        // The TV wouldn't open the stream: it ran nothing, and the call says so.
        fake.reply("input keyevent 4", .refuse)
        await #expect(throws: TVRemoteError.refused(what: "the BACK key", text: "the TV wouldn't run it")) {
            try await remote.press(.back)
        }
    }

    @Test("Output is a failure only when it says so: a warning from a key, text or close that worked is no error")
    func onlyErrorsFail() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        let remote = Self.remote(fake, try Self.paired(fake))
        for warning in ["WARNING: linker: libdvm.so has text relocations.\n", "Picked up JAVA_TOOL_OPTIONS\n", " \n"] {
            for command in ["input keyevent 23", "input text 'x'", "am force-stop com.x.y"] { fake.reply(command, .text(warning)) }
            try await remote.press(.ok)
            try await remote.type("x", replace: false)
            try await remote.close("com.x.y")
        }
        for failure in ["Error: Unknown command: keyevnt", "java.lang.SecurityException: no INJECT_EVENTS", "Usage: input <command>",
                        "sh: input: not found", "/system/bin/sh: input: Permission denied", "Killed"] {
            fake.reply("input keyevent 23", .text(failure + "\n"))
            await #expect(throws: TVRemoteError.refused(what: "the OK key", text: failure)) { try await remote.press(.ok) }
            fake.reply("am force-stop com.x.y", .text(failure + "\n"))
            await #expect(throws: TVRemoteError.refused(what: "the close of com.x.y", text: failure)) { try await remote.close("com.x.y") }
        }
    }

    @Test("App ids are checked before a byte is sent; launch tries the TV launcher, then the ordinary one; close force-stops")
    func appIdsAreValidated() async throws {
        let hostile = [
            "com.x; reboot", "com.x$(id)", "com.x\nreboot", "a b", "-p", "com..x", "com", "9com.x",
            String(repeating: "a", count: 112) + "." + String(repeating: "b", count: 111),   // 224
            "com.x`id`", "com.x'", "com.x\"", "com.x\\y", "com.x;", "com.x|sh", "com.x&", "com.x>y", "com.x<y", "com.x\ty",
            "com.x\u{0}", "com.é", "ｃom.x", "com.x\r", ".com.x", "com.x.", "com.x/y", "com.x*", "com.x$y", "com.x{y}",
            "com.x(y)", "com.x!", "~.x", "com.x#", "com.x%s", "com.x=y", "com.x:y", "com.x,y", "com.x-y", "com._x", "com.1x",
            "", ".", "com.x\u{301}", "com.x\u{200B}",
        ]
        for id in hostile { #expect(!AndroidRemote.isAppId(id), "\(id.debugDescription)") }
        #expect(AndroidRemote.isAppId(String(repeating: "a", count: 111) + "." + String(repeating: "b", count: 111)))
        for id in ["com.applicaster.companion", "a.b", "com.x_y.Z9", "tv.twitch.android.app"] {
            #expect(AndroidRemote.isAppId(id), "\(id)")
        }

        let fake = try await FakeADB.start()
        defer { fake.stop() }
        let remote = Self.remote(fake, try Self.paired(fake))
        for id in hostile {
            for call in [{ try await remote.launch(id) }, { try await remote.close(id) }] as [@Sendable () async throws -> Void] {
                do {
                    try await call()
                    Issue.record("\(id.debugDescription) went through")
                } catch {
                    guard case .refused? = error as? TVRemoteError else { Issue.record("\(error)"); continue }
                }
            }
        }
        #expect(fake.connections == 0)
        #expect(fake.commands.isEmpty)

        fake.reply(Self.monkey("com.applicaster.companion", "LEANBACK_LAUNCHER"), .text("Events injected: 1\n"))
        try await remote.launch("com.applicaster.companion")
        #expect(fake.commands == ["monkey -p com.applicaster.companion -c android.intent.category.LEANBACK_LAUNCHER --pct-syskeys 0 1"])

        let leanback = Self.monkey("com.x.y", "LEANBACK_LAUNCHER"), launcher = Self.monkey("com.x.y", "LAUNCHER")
        fake.reply(leanback, .text("** No activities found to run, monkey aborted.\n"))
        fake.reply(launcher, .text("Events injected: 1\n"))
        try await remote.launch("com.x.y")
        #expect(fake.commands.suffix(2) == [leanback, launcher])

        fake.reply(launcher, .text("** No activities found to run, monkey aborted.\n"))
        await #expect(throws: TVRemoteError.refused(what: "the launch of com.x.y",
                                                    text: "Android found nothing to start in it; is it installed?")) {
            try await remote.launch("com.x.y")
        }

        // Any other failure is told in Android's words (without the arguments monkey repeats first), and isn't tried again.
        fake.reply(leanback, .text("  bash arg: -p\n  bash arg: com.x.y\n** SYS_KEYS has no physical keys but with factor 2.0%.\n"))
        let before = fake.commands.count
        await #expect(throws: TVRemoteError.refused(what: "the launch of com.x.y",
                                                    text: "** SYS_KEYS has no physical keys but with factor 2.0%.")) {
            try await remote.launch("com.x.y")
        }
        #expect(fake.commands.count == before + 1)

        try await remote.close("com.x.y")
        #expect(fake.commands.last == "am force-stop com.x.y")
    }

    @Test("Text is single-quoted: nothing in it reaches the shell; %s is split; non-ASCII is refused with a count only")
    func textIsQuoted() throws {
        #expect(try AndroidRemote.textCommand("it's $(reboot) `id` \"x\" \\ ;")
                == #"input text 'it'\''s%s$(reboot)%s`id`%s"x"%s\%s;'"#)
        #expect(try AndroidRemote.textCommand("100%sure") == "input text '100%'; input text 'sure'")
        // A space is `%s`: Android 5-6's `input` script splits its arguments again, and drops what follows a space.
        #expect(try AndroidRemote.textCommand("hi there") == "input text 'hi%sthere'")
        #expect(try AndroidRemote.textCommand("100% sure") == "input text '100%%ssure'")
        #expect(try AndroidRemote.textCommand("% s") == "input text '%%ss'")
        #expect(try AndroidRemote.textCommand("a %s b") == "input text 'a%s%'; input text 's%sb'")
        #expect(try AndroidRemote.textCommand("") == nil)
        let hostile = [
            "'", "''", "'; reboot; '", "\\'", "a'b'c", "$HOME", "${IFS}", "`reboot`", "$(reboot)", "!!", "*", "~", "; rm -rf /",
            "&& reboot", "| sh", "> /sdcard/x", "< /etc/passwd", "# x", "a; b", "%s", "%%s", "%s%s", "s%", "%", "  spaced  ",
            "\\", "\"", "x'\\''y", "-e", "--", "'\"'\"'", "$'\\x41'", "\\n", "a %s b", "'%s'", "%s'", "% s", "%% s", " %s ", "100% sure", String(repeating: "'$", count: 500),
        ]
        for text in hostile {
            let command = try #require(try AndroidRemote.textCommand(text))
            #expect(shellText(command) == text, "\(text.debugDescription) → \(command)")
        }
        for (text, others) in [("é", 1), ("\t", 1), ("\n", 1), ("a\u{0}b", 1), ("🙂", 1), ("ü and é", 2), ("line\r\nnext", 1)] {
            do {
                _ = try AndroidRemote.textCommand(text)
                Issue.record("\(text.debugDescription) wasn't refused")
            } catch let error as TVRemoteError {
                guard case .unsupported = error else { Issue.record("\(error)"); continue }
                let said = error.localizedDescription
                #expect(said.contains("\(others) other character(s)"), "\(said)")
                for character in text where !character.isASCII || character.isNewline || character == "\t" || character == "\0" {
                    #expect(!said.contains(character), "\(text.debugDescription)")
                }
            }
        }
    }

    @Test("replace: the end of the field and 200 backspaces, then the text, in one exec")
    func replaceClearsFirst() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        let remote = Self.remote(fake, try Self.paired(fake))
        let clear = "input keyevent 123" + String(repeating: " 67", count: 200)
        try await remote.type("hi there", replace: true)
        try await remote.type("", replace: true)
        try await remote.type("x", replace: false)
        try await remote.type("", replace: false)
        #expect(fake.commands == [clear + "; input text 'hi%sthere'", clear, "input text 'x'"])
        await #expect(throws: TVRemoteError.self) { try await remote.type("é", replace: false) }
        #expect(fake.commands.count == 3)
        try await remote.erase(2)
        #expect(fake.commands.last == "input keyevent 67 67")
    }

    @Test("Typed text stays out of errors, results and the journal, even when the TV's `input` echoes it")
    func typedTextStaysOutOfErrors() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.echoTypedTextInAnError = true
        let secret = "s3cret it's"
        let typing = try #require(try AndroidRemote.textCommand(secret))
        let quoted = String(typing.dropFirst("input text ".count))   // 's3cret%sit'\''s'
        let leaks = ["s3cret", secret, quoted, "Exception", "IllegalArgument"]
        func isClean(_ error: any Error, _ name: String) {
            switch error as? TVRemoteError {
            case .refused?, .unconfirmed?: break
            default: Issue.record("\(name): \(error)"); return
            }
            for said in [error.localizedDescription, String(describing: error), String(reflecting: error)] {
                for leak in leaks { #expect(!said.contains(leak), "\(name): \(said)") }
            }
        }

        let remote = Self.remote(fake, try fake.pairedKeys())
        for replace in [false, true] {
            do { try await remote.type(secret, replace: replace); Issue.record("typed") } catch { isClean(error, "type") }
        }
        // The same connection goes on: the next calls see only their own command's output.
        try await remote.press(.ok)
        try await remote.enter()
        #expect(fake.connections == 1)
        // An Enter that fails right after the text says so in Beaver's words too.
        fake.reply(AndroidRemote.enterCommand, .text("Error: \(secret)\n"))
        do { try await remote.enter(); Issue.record("entered") } catch { isClean(error, "enter") }

        let tools = try fake.tools()
        defer { tools.cleanUp() }
        let typed = try await tools.call("remote_type", ["host": "127.0.0.1", "text": .string(secret), "submit": true])
        #expect(typed["isError"] == true)
        let pressed = try await tools.call("remote_press", ["host": "127.0.0.1", "keys": ["OK"]])
        #expect(pressed["isError"] == false)
        for leak in leaks {
            #expect(!typed.text.contains(leak))
            #expect(!"\(typed)".contains(leak))
            for row in try await tools.store.agentActivity() {
                #expect(!row.summary.contains(leak))
                #expect(!(row.error ?? "").contains(leak))
            }
        }
        #expect(fake.commands.filter { $0.contains(typing) }.count == 3)
    }

    @Test("Enter is keyevent 66")
    func enterIsKey66() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        let remote = Self.remote(fake, try Self.paired(fake))
        try await remote.enter()
        #expect(fake.commands == ["input keyevent 66"])
    }

    // MARK: - Apps, model, screenshot

    @Test("The foreground app from dumpsys: the SHIELD's lines, Android 12's, none")
    func foregroundApp() async throws {
        let shield = """
                mResumedActivity: ActivityRecord{d2752f3 u0 com.example.launcher/.MainActivity t4696}
              ResumedActivity: ActivityRecord{d2752f3 u0 com.example.launcher/.MainActivity t4696}
            """
        #expect(AndroidRemote.foreground(in: shield) == "com.example.launcher")
        #expect(AndroidRemote.foreground(in: "    topResumedActivity=ActivityRecord{1a2b3c u0 com.x.y/.Main t12}") == "com.x.y")
        #expect(AndroidRemote.foreground(in: "") == nil)
        #expect(AndroidRemote.foreground(in: "mResumedActivity: null") == nil)
        #expect(AndroidRemote.foreground(in: "ActivityRecord{1 u0 com.x;reboot/.A t1}") == nil)

        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.reply(AndroidRemote.foregroundCommand, .text(shield))
        #expect(try await Self.remote(fake, try Self.paired(fake)).foregroundApp() == "com.example.launcher")
        #expect(fake.commands == ["dumpsys activity activities | grep -E 'mResumedActivity|topResumedActivity|ResumedActivity'"])
    }

    @Test("Apps: the TV launcher's activities in order, once each, titled by id; none falls back to pm list packages -3")
    func appsAreListed() async throws {
        let shield = """
            7 activities found:
              Activity #0:
                priority=3 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=false
                com.android.tv.settings/.MainSettings
              Activity #1:
                priority=0 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=true
                com.android.vending/com.google.android.finsky.tvmainactivity.TvMainActivity
              Activity #2:
                com.android.tv.settings/.Other
            """
        #expect(AndroidRemote.launchable(in: shield) == [RemoteApp(id: "com.android.tv.settings", title: "com.android.tv.settings"),
                                                       RemoteApp(id: "com.android.vending", title: "com.android.vending")])
        #expect(AndroidRemote.launchable(in: "No activities found").isEmpty)

        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.reply(AndroidRemote.appsCommand, .text("No activities found\n"))
        fake.reply("pm list packages -3", .text("package:com.a.b\npackage:com.c.d\npackage:bad id\n"))
        let apps = try await Self.remote(fake, try Self.paired(fake)).apps()
        #expect(apps.map(\.id) == ["com.a.b", "com.c.d"])
        #expect(fake.commands == [AndroidRemote.appsCommand, "pm list packages -3"])
    }

    @Test("The model from the CNXN banner, the OS version from getprop")
    func modelAndVersion() async throws {
        let banner = "device::ro.product.name=darcy;ro.product.model=SHIELD Android TV;ro.product.device=darcy;features=shell_v2,cmd"
        #expect(AndroidRemote.model(inBanner: banner) == "SHIELD Android TV")
        #expect(AndroidRemote.model(inBanner: "device::ro.product.name=x;") == nil)
        #expect(AndroidRemote.model(inBanner: "device::ro.product.model=;") == nil)

        let fake = try await FakeADB.start()
        defer { fake.stop() }
        let info = try await Self.remote(fake, try Self.paired(fake)).info()
        #expect(info == RemoteInfo(driver: "androidtv", host: Self.host, model: "SHIELD Android TV", osVersion: "Android 11"))
        #expect(info.label == "SHIELD Android TV at 127.0.0.1")
        #expect(fake.commands == ["getprop ro.build.version.release"])
    }

    @Test("Screenshots: 1280×720 as it is; 4K scaled to 1920 wide as JPEG; not a PNG, or 20000 px, refused")
    func screenshots() throws {
        let small = pngData(width: 1280, height: 720)
        #expect(try AndroidRemote.image(png: small) == RemoteImage(data: small, mimeType: "image/png", width: 1280, height: 720))
        let big = try AndroidRemote.image(png: pngData(width: 3840, height: 2160))
        #expect(big.mimeType == "image/jpeg")
        #expect(big.width == 1920 && big.height == 1080)
        #expect(big.data.starts(with: [0xFF, 0xD8]))
        #expect(throws: TVRemoteError.self) { try AndroidRemote.image(png: jpegData(width: 4, height: 3)) }
        #expect(throws: TVRemoteError.self) { try AndroidRemote.image(png: Data("<html>".utf8)) }
        // A screencap killed mid-write: a good header, no IEND.
        for cut in [small.dropLast(1), small.prefix(small.count / 2), pngData(width: 3840, height: 2160).dropLast(12)] {
            do {
                _ = try AndroidRemote.image(png: Data(cut))
                Issue.record("a picture cut short came back")
            } catch {
                #expect(error.localizedDescription.contains("cut short"), "\(error)")
            }
        }
        // A header claiming 20000 px is refused from the header alone: nothing after it is read.
        var huge = small.prefix(24)
        huge.replaceSubrange(huge.startIndex + 16..<huge.startIndex + 20, with: [0x00, 0x00, 0x4E, 0x20])
        do {
            _ = try AndroidRemote.image(png: huge + Data(repeating: 0, count: 64))
            Issue.record("accepted")
        } catch {
            #expect(error.localizedDescription.contains("20000"))
        }
    }

    // MARK: - Bounds

    @Test("Output is bounded: an endless screenshot or text at its limit (CLSE sent), an oversized header, a silent command")
    func outputIsBounded() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.reply(Self.screencap, .endless(chunk: 64 << 10))
        fake.reply(AndroidRemote.foregroundCommand, .endless(chunk: 16 << 10))
        fake.reply(AndroidRemote.appsCommand, .oversized)
        fake.reply("input keyevent 20", .silent)
        let keys = try Self.paired(fake)
        // 5 s for each: only the size can end these.
        let remote = Self.remote(fake, keys, textLimit: 64 << 10, screenshotLimit: 256 << 10)
        func refusal(_ what: String, _ body: () async throws -> Void) async -> String {
            do { try await body(); return "\(what) came back" } catch {
                guard case .refused(_, let text)? = error as? TVRemoteError else { return "\(what): \(error)" }
                return text
            }
        }
        let picture = await refusal("an endless screenshot") { _ = try await remote.screenshot() }
        #expect(picture.contains("256 KB"), "\(picture)")
        try await until { fake.packets.contains { $0.command == ADBPacket.clse && $0.connection == 1 } }

        let text = await refusal("an endless text") { _ = try await remote.foregroundApp() }
        #expect(text.contains("64 KB"), "\(text)")
        try await until { fake.packets.contains { $0.command == ADBPacket.clse && $0.connection == 2 } }

        let header = await refusal("an oversized packet") { _ = try await remote.apps() }
        #expect(header.contains("over 1 MiB"), "\(header)")
        try await until { fake.hangUps >= 3 }

        let brisk = Self.remote(fake, keys, requestTimeout: .milliseconds(600))
        let started = ContinuousClock.now
        await #expect(throws: TVRemoteError.unconfirmed(what: "the DOWN key")) { try await brisk.press(.down) }
        #expect(started.duration(to: .now) < .seconds(3))
        try await until { fake.packets.contains { $0.command == ADBPacket.clse && $0.connection == 4 } }
        #expect(fake.problems.isEmpty)
    }

    @Test("A drop mid-command fails that call; the next one signs in again and works")
    func aDropMidCommandReconnects() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.reply(Self.screencap, .dropAfter(Data(repeating: 0x89, count: 1000)))
        let remote = Self.remote(fake, try Self.paired(fake))
        await #expect(throws: TVRemoteError.unreachable(host: Self.host, reason: "the TV closed the connection")) {
            try await remote.screenshot()
        }
        try await remote.press(.ok)
        #expect(fake.connections == 2)
        #expect(fake.commands == [Self.screencap, "input keyevent 23"])
    }

    // MARK: - Sent, not confirmed

    @Test("Once the TV may have it, a drop, a timeout or a broken packet is unconfirmed for what acts; reads fail as before")
    func whatActsIsUnconfirmed() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        let keys = try Self.paired(fake)
        let launch = Self.monkey("com.x.y", "LEANBACK_LAUNCHER")
        let acts: [(command: String, what: String, call: @Sendable (AndroidRemote) async throws -> Void)] = [
            ("input keyevent 23", "the OK key", { try await $0.press(.ok) }),
            ("input text 'x'", "the text", { try await $0.type("x", replace: false) }),
            (AndroidRemote.clearCommand, "the text", { try await $0.type("", replace: true) }),
            (AndroidRemote.enterCommand, "Enter", { try await $0.enter() }),
            (launch, "the launch of com.x.y", { try await $0.launch("com.x.y") }),
            ("am force-stop com.x.y", "the close of com.x.y", { try await $0.close("com.x.y") }),
        ]
        for reply in [FakeADB.Reply.dropBeforeOkay, .dropAfter(Data()), .silent, .badMagic, .oversized] {
            for (command, what, call) in acts {
                fake.reply(command, reply)
                let remote = Self.remote(fake, keys, requestTimeout: .milliseconds(300))
                let before = fake.commands.count
                await #expect(throws: TVRemoteError.unconfirmed(what: what), "\(reply)") { try await call(remote) }
                // Never sent twice.
                #expect(fake.commands.dropFirst(before) == [command], "\(reply)")
            }
        }
        fake.reply(AndroidRemote.foregroundCommand, .silent)
        await #expect(throws: TVRemoteError.noAnswer(what: "the foreground app")) {
            try await Self.remote(fake, keys, requestTimeout: .milliseconds(300)).foregroundApp()
        }
    }

    @Test("A text made of several commands that fails partway is unconfirmed: the other parts may be in the field")
    func aTextInPartsIsUnconfirmed() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.echoTypedTextInAnError = true
        let remote = Self.remote(fake, try Self.paired(fake))
        let what = "Android's input command failed"
        await #expect(throws: TVRemoteError.refused(what: "the text", text: what)) { try await remote.type("ab", replace: false) }
        await #expect(throws: TVRemoteError.unconfirmed(what: "the text")) { try await remote.type("ab", replace: true) }
        await #expect(throws: TVRemoteError.unconfirmed(what: "the text")) { try await remote.type("a%sb", replace: false) }
        // The clear alone is one command.
        fake.echoTypedTextInAnError = false
        fake.reply(AndroidRemote.clearCommand, .text("Killed\n"))
        await #expect(throws: TVRemoteError.refused(what: "the text", text: what)) { try await remote.type("", replace: true) }
    }

    @Test("A long text gets longer to be typed: 20 ms a character, 5 ms a clear key, 30 s at most")
    func typingTakesItsTime() async throws {
        #expect(AndroidRemote.typingTimeout(.seconds(10), characters: 0, clearing: false) == .seconds(10))
        #expect(AndroidRemote.typingTimeout(.seconds(10), characters: 100, clearing: false) == .seconds(12))
        #expect(AndroidRemote.typingTimeout(.seconds(10), characters: 100, clearing: true) == .milliseconds(13_005))
        #expect(AndroidRemote.typingTimeout(.seconds(10), characters: 1000, clearing: true) == .seconds(30))

        let fake = try await FakeADB.start()
        defer { fake.stop() }
        let long = String(repeating: "a", count: 200)
        fake.reply("input text '\(long)'", .output(Data(), delay: .milliseconds(900)))
        let remote = Self.remote(fake, try Self.paired(fake), requestTimeout: .milliseconds(400))
        try await remote.type(long, replace: false)
        #expect(fake.commands.count == 1)
    }

    @Test("A kept connection the TV closed while idle: the next key arrives exactly once, on a new one")
    func anIdleConnectionIsCheckedFirst() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        let remote = Self.remote(fake, try Self.paired(fake), idleLimit: .zero)
        try await remote.press(.up)
        #expect(fake.noOps == 0)
        fake.dropConnections()
        try await remote.press(.ok)
        #expect(fake.commands == ["input keyevent 19", "input keyevent 23"])
        #expect(fake.connections == 2)
        // The new connection was just made: nothing to check. The next idle one is, and it's fine.
        #expect(fake.noOps == 0)
        try await remote.press(.down)
        #expect(fake.noOps == 1)
        #expect(fake.connections == 2)
    }

    @Test("A connection in use isn't checked: a sequence costs no extra round trip")
    func aBusyConnectionIsntChecked() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        let remote = Self.remote(fake, try Self.paired(fake))
        for key in [RemoteKey.up, .down, .ok] { try await remote.press(key) }
        #expect(fake.noOps == 0)
        #expect(fake.connections == 1)
    }

    @Test("Checking an idle connection never drops one that is fine, even once the hold's budget for getting ready is spent")
    func anIdleCheckPastTheReadyBudget() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        let remote = Self.remote(fake, try Self.paired(fake), ready: .seconds(1), idleLimit: .zero)
        await remote.beginHold()
        try await remote.press(.up)
        try await Task.sleep(for: .milliseconds(1100))
        try await remote.press(.ok)
        #expect(fake.noOps == 1)
        #expect(fake.connections == 1)
        #expect(fake.commands == ["input keyevent 19", "input keyevent 23"])
    }

    @Test("info's budget covers a reconnect: a kept connection that died, to a TV that now says nothing")
    func infoKeepsItsBudget() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        let remote = Self.remote(fake, try Self.paired(fake), ready: .seconds(10), info: .milliseconds(500), idleLimit: .zero)
        try await remote.press(.ok)
        fake.profile = .mute
        fake.dropConnections()
        let started = ContinuousClock.now
        #expect(try await remote.info().osVersion == nil)
        #expect(started.duration(to: .now) < .seconds(4))
        #expect(fake.connections == 2)
    }

    @Test("The strip shows for Android TV and Fire TV apps, not for a phone")
    func stripShowsForAndroidTV() {
        #expect(RemoteDriver.forPlatform("android_tv")?.id == "androidtv")
        #expect(RemoteStrip.isShown(enabled: true, isLive: true, platform: "android_tv", host: "192.168.1.70"))
        #expect(RemoteStrip.isShown(enabled: true, isLive: true, platform: "amazon_fire_tv", host: "192.168.1.70"))
        #expect(!RemoteStrip.isShown(enabled: true, isLive: true, platform: "android", host: "192.168.1.70"))
    }

    // MARK: - Through the tools

    @Test("Through the tools: pair, status, press, type (the text in no result or journal), app, screenshot")
    func throughTheTools() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.dialog = .acceptAlways(after: .milliseconds(100))
        fake.reply(AndroidRemote.foregroundCommand,
                   .text("    mResumedActivity: ActivityRecord{d2752f3 u0 com.applicaster.companion/.MainActivity t4696}\n"))
        fake.reply(Self.monkey("com.applicaster.companion", "LEANBACK_LAUNCHER"), .text("Events injected: 1\n"))
        let png = pngData(width: 64, height: 36)
        fake.reply(Self.screencap, .output(png))
        let tools = try fake.tools(keys: Self.unpaired())
        defer { tools.cleanUp() }
        let keys = tools.keys, store = tools.store, call = tools.call

        let paired = try await call("remote_pair", ["host": "127.0.0.1"])
        #expect(paired["structuredContent"]?["outcome"] == "paired")
        #expect(paired["structuredContent"]?["driver"] == "androidtv")
        #expect(paired["structuredContent"]?["model"] == "SHIELD Android TV")
        #expect(keys.load(Self.host)?.driver == "androidtv")

        let status = try await call("remote_status", ["host": "127.0.0.1"])
        #expect(status["isError"] == false)
        #expect(status["structuredContent"]?["foregroundApp"] == "com.applicaster.companion")
        #expect(status["structuredContent"]?["osVersion"] == "Android 11")
        #expect(status["structuredContent"]?["keys"] == .array(RemoteKey.names.filter { $0 != "EXIT" }.map(JSON.string)))
        #expect(status["structuredContent"]?["capabilities"] == ["keys", "text", "apps", "screenshot", "power", "hold"])

        let pressed = try await call("remote_press", ["host": "127.0.0.1", "keys": ["DOWN", "OK"], "delayMs": 100])
        #expect(pressed["isError"] == false)
        let exit = try await call("remote_press", ["host": "127.0.0.1", "keys": ["EXIT"]])
        #expect(exit["isError"] == true)

        let typed = try await call("remote_type", ["host": "127.0.0.1", "text": "s3cret pw", "replace": true, "submit": true])
        #expect(typed["isError"] == false)
        #expect(!typed.text.contains("s3cret"))
        let refused = try await call("remote_type", ["host": "127.0.0.1", "text": "s3crét"])
        #expect(refused["isError"] == true)
        #expect(!refused.text.contains("s3cr"))
        for row in try await store.agentActivity() {
            #expect(!row.summary.contains("s3cr"))
            #expect(!(row.error ?? "").contains("s3cr"))
        }

        let launched = try await call("remote_app", ["host": "127.0.0.1", "action": "launch", "appId": "com.applicaster.companion"])
        #expect(launched["isError"] == false)
        let hostile = try await call("remote_app", ["host": "127.0.0.1", "action": "close", "appId": "com.x; reboot"])
        #expect(hostile["isError"] == true)

        let shot = try await call("remote_screenshot", ["host": "127.0.0.1"])
        #expect(shot["isError"] == false)
        #expect(shot["content"]?.array?.last == ["type": "image", "mimeType": "image/png", "data": .string(png.base64EncodedString())])

        let clear = "input keyevent 123" + String(repeating: " 67", count: 200)
        #expect(fake.commands == [
            "getprop ro.build.version.release", "getprop ro.build.version.release", AndroidRemote.foregroundCommand, "dumpsys power",
            "input keyevent 20", "input keyevent 23", clear + "; input text 's3cret%spw'", "input keyevent 66",
            Self.monkey("com.applicaster.companion", "LEANBACK_LAUNCHER"), Self.screencap,
        ])
        #expect(fake.publicKeys.count == 1)
        #expect(fake.problems.isEmpty)
    }

    @Test("Through the tools: a text, an Enter, a key, a launch the TV never confirms isn't \"nothing happened\", and isn't suggested again")
    func unconfirmedThroughTheTools() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        let tools = try fake.tools(requestTimeout: .seconds(1))
        defer { tools.cleanUp() }
        let host: JSON = "127.0.0.1", look = "remote_screenshot(host: \"127.0.0.1\")"
        func failure(_ tool: String, _ arguments: JSON) async throws -> String {
            let result = try await tools.call(tool, arguments)
            #expect(result["isError"] == true)
            return result["content"]?.array?.first?["text"]?.string ?? ""
        }

        fake.reply("input text 's3cret'", .silent)
        let typed = try await failure("remote_type", ["host": host, "text": "s3cret", "submit": true])
        #expect(typed.contains("Beaver sent the text, and the TV didn't confirm it: it may have gone through, wholly or in part. "
            + "Check the TV before sending it again."), "\(typed)")
        #expect(!typed.contains("Nothing was typed") && !typed.contains("remote_type(") && !typed.contains("s3cret"), "\(typed)")
        #expect(typed.contains("Example: \(look)"), "\(typed)")

        fake.reply(AndroidRemote.enterCommand, .silent)
        let entered = try await failure("remote_type", ["host": host, "text": "ok", "submit": true])
        #expect(entered.contains("Sent 2 character(s)") && entered.contains(", and Enter may not have been pressed: "), "\(entered)")
        #expect(entered.contains("Don't type it again.") && !entered.contains("remote_type("), "\(entered)")

        // The stream opens, then the link drops.
        fake.reply("input keyevent 23", .dropAfter(Data()))
        let partly = try await failure("remote_press", ["host": host, "keys": ["UP", "DOWN", "OK", "BACK"], "delayMs": 100])
        #expect(partly.contains("Sent UP, DOWN; OK may not have arrived; the 1 key(s) after it weren't sent: "), "\(partly)")
        #expect(!partly.contains("wasn't sent") && !partly.contains("remote_press("), "\(partly)")
        #expect(partly.contains("Example: \(look)"), "\(partly)")
        let first = try await failure("remote_press", ["host": host, "keys": ["OK"]])
        #expect(first.contains("OK may not have arrived"), "\(first)")
        #expect(!first.contains("Nothing was sent") && !first.contains("remote_press("), "\(first)")
        #expect(fake.commands.filter { $0 == "input keyevent 23" }.count == 2)
        #expect(!fake.commands.contains("input keyevent 4"))

        fake.reply(Self.monkey("com.x.y", "LEANBACK_LAUNCHER"), .silent)
        fake.reply("am force-stop com.x.y", .silent)
        for (action, what) in [("launch", "the launch of com.x.y"), ("close", "the close of com.x.y")] {
            let app = try await failure("remote_app", ["host": host, "action": .string(action), "appId": "com.x.y"])
            #expect(app.contains("Beaver sent \(what), and the TV didn't confirm it"), "\(app)")
            #expect(!app.contains("remote_app("), "\(app)")
            #expect(app.contains("Example: remote_status(host: \"127.0.0.1\")") && app.contains("foregroundApp"), "\(app)")
        }
    }

    @Test("remote_status on a port it can't drive suggests beaver_status, not itself")
    func statusDoesntSuggestItself() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.profile = .tls
        let tools = try fake.tools()
        defer { tools.cleanUp() }
        let status = try await tools.call("remote_status", ["host": "127.0.0.1"])
        #expect(status["isError"] == true)
        #expect(status.text.contains("Wireless debugging"))
        #expect(status.text.contains("Example: beaver_status() for the devices connected"))
        #expect(!status.text.contains("remote_status("))
        let pressed = try await tools.call("remote_press", ["host": "127.0.0.1", "keys": ["OK"]])
        #expect(pressed.text.contains("Example: remote_status("))
    }
}

// MARK: - Helpers

private struct Timeout: Error { let line: Int }

private func until(_ timeout: Duration = .seconds(10), line: Int = #line, _ condition: @Sendable () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw Timeout(line: line)
}

/// What `input` types for `input text '…'[; input text '…']…` once `sh` has read it, joined; nil if anything in it is
/// outside the quotes (other than `\'`), i.e. if the shell would read any of it as syntax, or if a word has a space
/// (Android 5-6's `input` script splits its arguments again).
private func shellText(_ command: String) -> String? {
    var rest = Substring(command)
    var words: [String] = []
    while true {
        guard rest.hasPrefix("input text ") else { return nil }
        rest = rest.dropFirst(11)
        var word = ""
        while let first = rest.first {
            if first == "'" {
                guard let end = rest.dropFirst().firstIndex(of: "'") else { return nil }
                word += rest[rest.index(after: rest.startIndex)..<end]
                rest = rest[rest.index(after: end)...]
            } else if rest.hasPrefix("\\'") {
                word += "'"
                rest = rest.dropFirst(2)
            } else {
                break
            }
        }
        guard !word.contains(" ") else { return nil }
        words.append(inputText(word))
        if rest.isEmpty { return words.joined() }
        guard rest.hasPrefix("; ") else { return nil }
        rest = rest.dropFirst(2)
    }
}

/// AOSP's `Input.sendText`: `%s` is a space, read left to right.
private func inputText(_ word: String) -> String {
    var out: [Character] = [], escape = false
    for c in word {
        if escape, c == "s" { out[out.count - 1] = " " } else { out.append(c) }
        escape = c == "%"
    }
    return String(out)
}

/// A real PNG; `noise` makes it incompressible (about 4 bytes a pixel).
func pngData(width: Int, height: Int, noise: Bool = false) -> Data {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    if noise, let pixels = context.data?.assumingMemoryBound(to: UInt32.self) {
        var seed: UInt32 = 104
        for i in 0..<(width * height) {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            pixels[i] = seed | 0xFF00_0000
        }
    } else {
        context.setFillColor(red: 0, green: 0.5, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
}

/// adbd on loopback (wire notes §g): the device profiles, sign-in against a set of keys it trusts, the "Allow USB
/// debugging?" dialog as a script, and a table of commands. It checks what Beaver sends the way the strictest adbd
/// would (magic, checksums on old Android, OPEN's NUL and arg1, the key struct's n0inv and R² mod n) and records it.
final class FakeADB: Sendable {
    enum Profile: Sendable {
        /// Android 9+: version 0x01000001, 1 MiB packets, no checksums.
        case modern
        /// Android 5–6: version 0x01000000, 4096-byte packets, checksums both ways, OPEN's last byte overwritten.
        case old
        /// Android 11's Wireless debugging port: STLS.
        case tls
        /// No auth: CNXN at once.
        case noAuth
        /// Takes the connection and says nothing.
        case mute
    }

    enum Dialog: Sendable {
        /// Allows this connection only.
        case accept(after: Duration)
        /// Allows it, with "Always allow from this computer": the key is trusted from then on.
        case acceptAlways(after: Duration)
        /// Nobody answers, or Deny: both are silence.
        case never
        /// The TV closes the connection.
        case close
    }

    enum Reply: Sendable {
        /// OKAY, the bytes in WRTEs (each after Beaver's OKAY for the last), then after `delay` CLSE.
        case output(Data, delay: Duration = .zero)
        /// WRTEs of `chunk` bytes for as long as Beaver takes them.
        case endless(chunk: Int)
        /// OKAY, then nothing.
        case silent
        /// OKAY, one WRTE, then the TCP connection closes.
        case dropAfter(Data)
        /// OKAY, then a header claiming more than ADB's 1 MiB.
        case oversized
        /// CLSE without OKAY: the stream wasn't opened.
        case refuse
        /// The command is taken, and the TCP connection closes before its OKAY.
        case dropBeforeOkay
        /// OKAY, then a header whose magic doesn't match.
        case badMagic
        /// OKAY, a WRTE and a CLSE of another stream, then this one's output.
        case stray(Data, then: Data)

        static func text(_ text: String) -> Reply { .output(Data(text.utf8)) }
    }

    struct Packet: Sendable {
        var command: UInt32, arg0: UInt32, arg1: UInt32
        var payload: Data
        var connection: Int
        var checksumOK: Bool
    }

    struct PublicKey: Sendable { var modulus: Data; var label: String }

    static let banner = "device::ro.product.name=darcy;ro.product.model=SHIELD Android TV;ro.product.device=darcy;features=shell_v2,cmd"

    private struct State {
        var profile = Profile.modern
        var dialog = Dialog.never
        var trusted: [Data] = []
        var replies: [String: Reply] = ["getprop ro.build.version.release": .text("11\n")]
        var echoTypedText = false
        var echoes = 0
        var packets: [Packet] = []
        var commands: [String] = []
        var noOps = 0
        var tokenSize = 20
        var publicKeys: [PublicKey] = []
        var problems: [String] = []
        var connections = 0
        /// Connections it serves: every later one is closed at once, nothing sent.
        var serves = Int.max
        /// Connections that ended without the fake closing them.
        var hangUps = 0
        var sentWrites = 0
        var open: [NWConnection] = []
    }

    /// One connection's state, touched only on the fake's queue.
    private final class Peer: @unchecked Sendable {
        let connection: NWConnection
        let index: Int
        var token = Data()
        var online = false
        var closedByFake = false
        var clientMaxData = 4096
        var lastStream: UInt32 = 100
        /// By Beaver's local id.
        var streams: [UInt32: Stream] = [:]
        init(_ connection: NWConnection, index: Int) { self.connection = connection; self.index = index }
    }

    private struct Stream {
        var device: UInt32
        var chunks: [Data]
        var endless: Int?
        var delay: Duration
    }

    private let state = Mutex(State())
    private let listener: NWListener
    private let queue = DispatchQueue(label: "FakeADB")
    let port: UInt16

    var profile: Profile {
        get { state.withLock { $0.profile } }
        set { state.withLock { $0.profile = newValue } }
    }
    var dialog: Dialog {
        get { state.withLock { $0.dialog } }
        set { state.withLock { $0.dialog = newValue } }
    }
    var serves: Int {
        get { state.withLock { $0.serves } }
        set { state.withLock { $0.serves = newValue } }
    }
    func trust(_ modulus: Data) { state.withLock { $0.trusted.append(modulus) } }
    func untrustAll() { state.withLock { $0.trusted = [] } }
    func reply(_ command: String, _ reply: Reply) { state.withLock { $0.replies[command] = reply } }
    /// A confused `input`: every command with `input text` in it is answered with an error that echoes the command
    /// and the text it types, unquoted. For tests that typed text stays out of results, errors and the journal.
    var echoTypedTextInAnError: Bool {
        get { state.withLock { $0.echoTypedText } }
        set { state.withLock { $0.echoTypedText = newValue } }
    }
    /// Commands answered with such an error.
    var echoes: Int { state.withLock { $0.echoes } }

    var packets: [Packet] { state.withLock { $0.packets } }
    /// The CNXNs Beaver sent.
    var greetings: Int { packets.filter { $0.command == ADBPacket.cnxn }.count }
    /// Without `exec:true`, Beaver's check of a kept connection: `noOps` counts those.
    var commands: [String] { state.withLock { $0.commands } }
    var noOps: Int { state.withLock { $0.noOps } }
    var tokenSize: Int {
        get { state.withLock { $0.tokenSize } }
        set { state.withLock { $0.tokenSize = newValue } }
    }
    var publicKeys: [PublicKey] { state.withLock { $0.publicKeys } }
    var problems: [String] { state.withLock { $0.problems } }
    var connections: Int { state.withLock { $0.connections } }
    var hangUps: Int { state.withLock { $0.hangUps } }
    var sentWrites: Int { state.withLock { $0.sentWrites } }

    private init(listener: NWListener) {
        self.listener = listener
        port = listener.port?.rawValue ?? 0
    }

    static func start() async throws -> FakeADB {
        let parameters = NWParameters.tcp
        // Loopback only: nothing on the network reaches the fake TV.
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let once = Mutex(false)
            listener.newConnectionHandler = { $0.cancel() }
            listener.stateUpdateHandler = { if case .ready = $0, !once.withLock({ let was = $0; $0 = true; return was }) { done.resume() } }
            listener.start(queue: DispatchQueue(label: "FakeADB.start"))
        }
        let fake = FakeADB(listener: listener)
        listener.newConnectionHandler = { [weak fake] in fake?.serve($0) }
        return fake
    }

    func stop() {
        listener.cancel()
        dropConnections()
    }

    /// The TV closes every connection it has; it still takes new ones.
    func dropConnections() {
        for c in state.withLock({ s in defer { s.open = [] }; return s.open }) { c.cancel() }
    }

    /// Returns once the port is closed.
    func stopListening() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { if case .cancelled = $0 { done.resume() } }
            listener.cancel()
        }
    }

    // MARK: Framing

    private func serve(_ c: NWConnection) {
        let (index, served) = state.withLock { s in s.connections += 1; s.open.append(c); return (s.connections, s.connections <= s.serves) }
        let peer = Peer(c, index: index)
        c.stateUpdateHandler = { if case .failed = $0 { c.cancel() } }
        c.start(queue: queue)
        guard served else { return c.cancel() }
        read(peer)
    }

    private func problem(_ text: String) { state.withLock { $0.problems.append(text) } }

    private func read(_ peer: Peer) {
        peer.connection.receive(minimumIncompleteLength: 24, maximumLength: 24) { [weak self] head, _, _, _ in
            guard let self else { return }
            guard let head, head.count == 24 else { return hungUp(peer) }
            let bytes = [UInt8](head)
            let w = (0..<6).map { i in (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[i * 4 + $1]) << (8 * $1) } }
            let limit = profile == .old ? 4096 : ADBPacket.maxPayload
            guard w[5] == ~w[0], Int(w[3]) <= limit else {
                problem("a header with a bad magic or a length of \(w[3])")
                peer.closedByFake = true
                return peer.connection.cancel()
            }
            receive(peer, Int(w[3])) { payload in
                let packet = Packet(command: w[0], arg0: w[1], arg1: w[2], payload: payload, connection: peer.index,
                                    checksumOK: payload.reduce(UInt32(0)) { $0 &+ UInt32($1) } == w[4])
                self.state.withLock { $0.packets.append(packet) }
                if self.profile == .old, !packet.checksumOK { self.problem("a wrong checksum on \(String(format: "%08x", w[0]))") }
                self.handle(packet, peer)
                self.read(peer)
            }
        }
    }

    private func receive(_ peer: Peer, _ count: Int, then: @escaping @Sendable (Data) -> Void) {
        guard count > 0 else { return then(Data()) }
        peer.connection.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] data, _, _, _ in
            guard let data, data.count == count else { self?.hungUp(peer); return }
            then(data)
        }
    }

    private func hungUp(_ peer: Peer) {
        if !peer.closedByFake { state.withLock { $0.hangUps += 1 } }
        peer.closedByFake = true
        peer.connection.cancel()
    }

    private func send(_ peer: Peer, _ command: UInt32, _ arg0: UInt32, _ arg1: UInt32, _ payload: Data = Data(),
                      then: (@Sendable () -> Void)? = nil) {
        let checksum = profile == .old ? payload.reduce(UInt32(0)) { $0 &+ UInt32($1) } : 0
        var data = Data()
        for word in [command, arg0, arg1, UInt32(payload.count), checksum, ~command] {
            withUnsafeBytes(of: word.littleEndian) { data.append(contentsOf: $0) }
        }
        if command == ADBPacket.wrte { state.withLock { $0.sentWrites += 1 } }
        peer.connection.send(content: data + payload, completion: .contentProcessed { _ in then?() })
    }

    // MARK: Sign-in and streams

    private func handle(_ p: Packet, _ peer: Peer) {
        switch p.command {
        case ADBPacket.cnxn:
            peer.clientMaxData = Int(p.arg1)
            switch profile {
            case .tls: send(peer, ADBPacket.stls, 0x01000000, 0)
            case .noAuth: online(peer)
            case .modern, .old: askToken(peer)
            case .mute: break
            }
        case ADBPacket.auth where p.arg0 == 2:
            if state.withLock({ $0.trusted }).contains(where: { verifiesADB(p.payload, token: peer.token, modulus: $0) }) {
                online(peer)
            } else {
                askToken(peer)
            }
        case ADBPacket.auth where p.arg0 == 3:
            guard let key = checkedKey(p.payload) else { return }
            state.withLock { $0.publicKeys.append(key) }
            switch dialog {
            case .accept(let after):
                queue.asyncAfter(deadline: .now() + seconds(after)) { [weak self] in self?.online(peer) }
            case .acceptAlways(let after):
                queue.asyncAfter(deadline: .now() + seconds(after)) { [weak self] in
                    self?.trust(key.modulus)
                    self?.online(peer)
                }
            case .never:
                break
            case .close:
                peer.closedByFake = true
                peer.connection.cancel()
            }
        case ADBPacket.open:
            open(p, peer)
        case ADBPacket.okay:
            push(peer, p.arg0)
        case ADBPacket.clse:
            peer.streams[p.arg0] = nil
        default:
            problem("an unexpected packet \(String(format: "%08x", p.command)) arg0 \(p.arg0)")
        }
    }

    private func askToken(_ peer: Peer) {
        peer.token = Data((0..<tokenSize).map { _ in UInt8.random(in: 0...255) })
        send(peer, ADBPacket.auth, 1, 0, peer.token)
    }

    private func online(_ peer: Peer) {
        peer.online = true
        let old = profile == .old
        send(peer, ADBPacket.cnxn, old ? 0x01000000 : 0x01000001, old ? 4096 : UInt32(ADBPacket.maxPayload), Data((Self.banner + ";").utf8))
    }

    /// The modulus of an `AUTH(RSAPUBLICKEY)` payload, checked as Android 5's mincrypt uses it (n0inv and R² mod n as
    /// given); nil, and a problem, otherwise.
    private func checkedKey(_ payload: Data) -> PublicKey? {
        guard payload.last == 0 else { problem("RSAPUBLICKEY without its NUL"); return nil }
        let parts = String(decoding: payload.dropLast(), as: UTF8.self).split(separator: " ", maxSplits: 1)
        guard parts.count == 2, let data = Data(base64Encoded: String(parts[0])), data.count == 524 else {
            problem("RSAPUBLICKEY isn't base64 of 524 bytes and a label")
            return nil
        }
        let bytes = [UInt8](data)
        func word(_ offset: Int) -> UInt32 { (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[offset + $1]) << (8 * $1) } }
        let n = BigUInt(bytes: bytes[8..<264].reversed()), rr = BigUInt(bytes: bytes[264..<520].reversed())
        guard word(0) == 64, word(520) == 65537 else { problem("the key struct's size or exponent"); return nil }
        guard word(8) &* word(4) == 0xFFFF_FFFF else { problem("the key struct's n0inv"); return nil }
        guard rr == BigUInt(bytes: [1] + [UInt8](repeating: 0, count: 512)) % n else { problem("the key struct's R² mod n"); return nil }
        guard payload.count < 4096 else { problem("RSAPUBLICKEY over 4096 bytes"); return nil }
        return PublicKey(modulus: n.bytes(count: 256), label: String(parts[1]))
    }

    private func open(_ p: Packet, _ peer: Peer) {
        guard peer.online else { return problem("OPEN before CNXN") }
        if p.arg1 != 0 { problem("OPEN with arg1 \(p.arg1)") }
        var payload = p.payload
        if payload.last != 0 { problem("OPEN without its NUL") }
        // Android 5 overwrites the last byte with NUL: a payload without one loses its last character.
        if profile == .old, !payload.isEmpty { payload[payload.endIndex - 1] = 0 }
        let service = String(decoding: payload, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        guard service.hasPrefix("exec:") else {
            problem("the service \(service)")
            return send(peer, ADBPacket.clse, 0, p.arg0)
        }
        let command = String(service.dropFirst(5))
        let reply = state.withLock { s in
            guard command != "true" else { s.noOps += 1; return Reply.output(Data()) }
            s.commands.append(command)
            if s.echoTypedText, command.contains("input text ") {
                s.echoes += 1
                return Self.echo(command)
            }
            return s.replies[command] ?? .output(Data())
        }
        peer.lastStream += 1
        let device = peer.lastStream
        let chunk = min(peer.clientMaxData, profile == .old ? 4096 : ADBPacket.maxPayload)
        switch reply {
        case .refuse:
            send(peer, ADBPacket.clse, 0, p.arg0)
        case .silent:
            send(peer, ADBPacket.okay, device, p.arg0)
        case .oversized:
            send(peer, ADBPacket.okay, device, p.arg0)
            header(peer, [ADBPacket.wrte, device, p.arg0, UInt32(ADBPacket.maxPayload + 1), 0, ~ADBPacket.wrte])
        case .badMagic:
            send(peer, ADBPacket.okay, device, p.arg0)
            header(peer, [ADBPacket.wrte, device, p.arg0, 0, 0, ADBPacket.wrte])
        case .dropBeforeOkay:
            peer.closedByFake = true
            peer.connection.cancel()
        case .stray(let stray, let data):
            send(peer, ADBPacket.okay, device, p.arg0)
            send(peer, ADBPacket.wrte, device + 1000, p.arg0 + 1000, stray)
            send(peer, ADBPacket.clse, device + 1000, p.arg0 + 1000)
            peer.streams[p.arg0] = Stream(device: device, chunks: data.isEmpty ? [] : [data], endless: nil, delay: .zero)
            push(peer, p.arg0)
        case .dropAfter(let data):
            send(peer, ADBPacket.okay, device, p.arg0)
            peer.closedByFake = true
            send(peer, ADBPacket.wrte, device, p.arg0, data) { peer.connection.cancel() }
        case .output(let data, let delay):
            send(peer, ADBPacket.okay, device, p.arg0)
            let chunks = stride(from: 0, to: data.count, by: chunk).map { data.subdata(in: $0..<min($0 + chunk, data.count)) }
            peer.streams[p.arg0] = Stream(device: device, chunks: chunks, endless: nil, delay: delay)
            push(peer, p.arg0)
        case .endless(let size):
            send(peer, ADBPacket.okay, device, p.arg0)
            peer.streams[p.arg0] = Stream(device: device, chunks: [], endless: min(size, chunk), delay: .zero)
            push(peer, p.arg0)
        }
    }

    private func header(_ peer: Peer, _ words: [UInt32]) {
        var header = Data()
        for word in words { withUnsafeBytes(of: word.littleEndian) { header.append(contentsOf: $0) } }
        peer.connection.send(content: header, completion: .idempotent)
    }

    /// The stream's next WRTE, or its CLSE once the output is all sent: called at the start and on each of Beaver's OKAYs.
    private func push(_ peer: Peer, _ local: UInt32) {
        guard var stream = peer.streams[local] else { return }
        if let size = stream.endless {
            return send(peer, ADBPacket.wrte, stream.device, local, Data(repeating: 0x42, count: size))
        }
        guard stream.chunks.isEmpty else {
            let next = stream.chunks.removeFirst()
            peer.streams[local] = stream
            return send(peer, ADBPacket.wrte, stream.device, local, next)
        }
        peer.streams[local] = nil
        queue.asyncAfter(deadline: .now() + seconds(stream.delay)) { [weak self] in
            self?.send(peer, ADBPacket.clse, stream.device, local)
        }
    }

    /// `Error:`, the command, and what each `input text '…'` in it types.
    private static func echo(_ command: String) -> Reply {
        let typed = command.components(separatedBy: "input text ").dropFirst().map { part in
            part.split(separator: ";", maxSplits: 1).first.map(String.init)?.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "'\\''", with: "\u{1}").replacingOccurrences(of: "'", with: "")
                .replacingOccurrences(of: "\u{1}", with: "'").replacingOccurrences(of: "%s", with: " ") ?? ""
        }
        return .text("Error: Exception occurred while executing 'text': \(command)\njava.lang.IllegalArgumentException: \(typed.joined())\n")
    }

    private func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

extension FakeADB {
    /// A key store holding, for `host`, a credential whose key this fake already trusts: the TV is paired.
    func pairedKeys(host: String = "127.0.0.1", key: ADBKey = ADBTests.key) throws -> MemoryRemoteKeyStore {
        trust(try key.publicKey().modulus)
        let keys = MemoryRemoteKeyStore()
        keys.save(RemoteCredential(driver: AndroidRemote.id, clientKey: key.der.base64EncodedString()), for: host)
        return keys
    }

    /// Beaver's MCP tools with `.androidTV(port:)` pointed at this fake as the only driver, over `keys`
    /// (`pairedKeys()` by default: paired already). `cleanUp()` removes the screenshots folder.
    func tools(keys: MemoryRemoteKeyStore? = nil, requestTimeout: Duration = .seconds(10)) throws -> Tools {
        let keys = try keys ?? pairedKeys()
        let store = try LogStore(source: .inMemory)
        let screenshots = FileManager.default.temporaryDirectory.appendingPathComponent("android-tools-\(UUID().uuidString)")
        let remotes = TVRemotes(keys: keys, screenshots: screenshots, drivers: [.androidTV(port: port, requestTimeout: requestTimeout)])
        let server = MCPServer(tools: BeaverTools.all, context: makeContext(store, fakeUI: FakeUI(), device: FakeDevice(), remotes: remotes),
                               journal: AgentJournal(store: store))
        return Tools(server: server, store: store, keys: keys, screenshots: screenshots)
    }

    struct Tools: Sendable {
        let server: MCPServer
        /// Holds the journal: `store.agentActivity()`.
        let store: LogStore
        let keys: MemoryRemoteKeyStore
        let screenshots: URL

        /// `tools/call`'s `result`.
        func call(_ tool: String, _ arguments: JSON) async throws -> JSON {
            let body = JSON.object(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                    "params": ["name": .string(tool), "arguments": arguments]]).data()
            let data = try #require(await server.handle(body, client: "claude-code/2.1", protocolVersion: "2025-06-18"))
            return try #require(try JSON.parse(data)["result"])
        }

        func cleanUp() { try? FileManager.default.removeItem(at: screenshots) }
    }
}
