import Foundation
import Synchronization
import Testing
@testable import BeaverCore

/// D109: a remote key held down. What each kind of TV is sent, that the key always comes up again, and what an agent is
/// told. Google TV's are in its own serialized suite, the mouse's half in `RemoteStripModelTests`.
@Suite("Long press (D109)")
struct LongPressTests {
    private static let host = "127.0.0.1"
    /// Only a cancel ends a minute's long press in time.
    private static let minute = KeyHold.Limits(longest: .seconds(60))

    private static func error(_ body: () async throws -> Void) async -> TVRemoteError? {
        do { try await body(); return nil } catch { return error as? TVRemoteError }
    }

    private static func until(_ what: String, _ met: @Sendable () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: signalTimeout)
        while !met() {
            guard ContinuousClock.now < deadline else { throw NeverCame(description: what) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: - The hold itself

    private final class Halves: Sendable {
        private let log = Mutex<[String]>([])
        var all: [String] { log.withLock { $0 } }
        func add(_ half: String) { log.withLock { $0.append(half) } }
    }

    private struct Broken: Error {}

    @Test("The time is at most 5 s and at least a long press, whoever asks")
    func theTimeIsLimited() async throws {
        #expect(KeyHold.clamped(.seconds(60)) == .seconds(5))
        #expect(KeyHold.clamped(.milliseconds(1)) == .milliseconds(500))
        #expect(KeyHold.clamped(.seconds(2)) == .seconds(2))
        let asked = Mutex<[Duration]>([]), halves = Halves()
        try await KeyHold.$limits.withValue(.init(wait: { time in asked.withLock { $0.append(time) } })) {
            _ = try await KeyHold.run("the OK key", for: .seconds(60)) { halves.add("down") } up: { halves.add("up") }
        }
        #expect(asked.withLock { $0 } == [.seconds(5)])
        #expect(halves.all == ["down", "up"])
        // The same with a cap short enough to wait for.
        try await KeyHold.$limits.withValue(.init(shortest: .zero, longest: .milliseconds(50))) {
            let result = try await KeyHold.run("the OK key", for: .seconds(60), down: {}, up: {})
            guard case .held(let time) = result else { Issue.record("not held"); return }
            #expect(time >= .milliseconds(50) && time < .seconds(60))
        }
    }

    @Test("A wait that fails still lets go")
    func aFailingWait() async throws {
        let halves = Halves()
        try await KeyHold.$limits.withValue(.init(wait: { _ in throw Broken() })) {
            _ = try await KeyHold.run("the OK key", for: .seconds(1)) { halves.add("down") } up: { halves.add("up") }
        }
        #expect(halves.all == ["down", "up"])
    }

    @Test("Cancelled while the down goes out: the down is whole, and the up follows. Cancelled before it: nothing goes")
    func cancelledEarly() async throws {
        let halves = Halves(), (started, start) = AsyncStream<Void>.makeStream(), (going, go) = AsyncStream<Void>.makeStream()
        let press = Task {
            try await KeyHold.$limits.withValue(Self.minute) {
                try await KeyHold.run("the OK key", for: .seconds(60)) {
                    start.yield()
                    try await next(of: going, "the go")
                    try Task.checkCancellation()
                    halves.add("down")
                } up: {
                    try Task.checkCancellation()
                    halves.add("up")
                }
            }
        }
        try await next(of: started, "the down")
        press.cancel()
        go.yield()
        _ = try await press.value
        #expect(halves.all == ["down", "up"])

        let late = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await KeyHold.run("the OK key", for: .seconds(1)) { halves.add("down") } up: { halves.add("up") }
        }
        await #expect(throws: CancellationError.self) { try await late.value }
        #expect(halves.all.count == 2)
    }

    @Test("A down that failed is no key to let go; one that may have gone out, and an up that didn't, may leave it down")
    func whatFailed() async {
        let refused = TVRemoteError.refused(what: "the OK key", text: "no"), halves = Halves()
        #expect(await Self.error { _ = try await KeyHold.run("the OK key", for: .seconds(1)) { throw refused } up: { halves.add("up") } } == refused)
        for unsure in [TVRemoteError.unconfirmed(what: "the OK key"), .noAnswer(what: "Beaver's message")] {
            #expect(await Self.error { _ = try await KeyHold.run("the OK key", for: .seconds(1)) { throw unsure } up: { halves.add("up") } }
                    == .mayBeDown(what: "the OK key"))
        }
        #expect(halves.all.isEmpty)
        await KeyHold.$limits.withValue(.init(wait: { _ in })) {
            #expect(await Self.error { _ = try await KeyHold.run("the OK key", for: .seconds(1)) {} up: { throw Broken() } }
                    == .mayBeDown(what: "the OK key"))
        }
        #expect(TVRemoteError.mayBeDown(what: "the OK key").localizedDescription.contains("may still be down"))
    }

    // MARK: - Samsung

    @Test("Samsung: Press, the wait, Release; a cancelled one is released at once, and the next key is a Click")
    func samsung() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let f = try SamsungToolsFixture(tv)
        guard case .held(let time) = try await f.remotes.longPress(.ok, on: Self.host, for: .milliseconds(500)) else { Issue.record("not held"); return }
        #expect(time >= .milliseconds(500))
        try await Self.until("both halves") { tv.frames.count == 2 }
        #expect(tv.frames == [SamsungRemote.keyMessage(.ok, .press), SamsungRemote.keyMessage(.ok, .release)])
        #expect(tv.frames.map { $0["params"]?["Cmd"] } == ["Press", "Release"])
        #expect(tv.frames.allSatisfy { $0["params"]?["DataOfCmd"] == "KEY_ENTER" })

        let press = Task {
            try await KeyHold.$limits.withValue(Self.minute) { try await f.remotes.longPress(.up, on: Self.host, for: .seconds(60)) }
        }
        try await Self.until("the Press") { tv.frames.count == 3 }
        press.cancel()
        try await Self.until("the Release") { tv.frames.count == 4 }
        _ = try await press.value
        try await f.remotes.withRemote(Self.host) { try await $0.press(.down) }
        try await Self.until("the Click") { tv.frames.count == 5 }
        #expect(tv.frames.suffix(3) == [SamsungRemote.keyMessage(.up, .press), SamsungRemote.keyMessage(.up, .release), SamsungRemote.keyMessage(.down)])
        #expect(tv.upgrades.count == 1)
    }

    @Test("Samsung: a channel that drops while the key is down may leave it down; the next key connects again")
    func samsungLosesTheTV() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let f = try SamsungToolsFixture(tv)
        tv.update { $0.dropOnKey = "KEY_ENTER" }
        let failure = await KeyHold.$limits.withValue(.init(wait: { _ in
            try await Self.until("the drop") { tv.endedSockets == 1 }
        })) { await Self.error { _ = try await f.remotes.longPress(.ok, on: Self.host, for: .seconds(1)) } }
        #expect(failure == .mayBeDown(what: "the OK key"))
        try await f.remotes.withRemote(Self.host) { try await $0.press(.down) }
        try await Self.until("the next key") { tv.frames.last == SamsungRemote.keyMessage(.down) }
        #expect(tv.upgrades.count == 2)
    }

    // MARK: - Apple TV

    private static func hid(_ tv: FakeAppleTV) -> [OPACK.Value?] { tv.received.filter { $0.name == "_hidC" }.map { $0.content["_hBtS"] } }

    @Test("Apple TV: the HID down, the wait, the up; a cancelled one goes up at once; media commands can't be held")
    func appleTV() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote(), tv = setup.tv
        // The wait is between the two: only the down has arrived when it begins.
        let seen = Mutex<[OPACK.Value?]>([])
        try await KeyHold.$limits.withValue(.init(wait: { _ in
            try await Self.until("the down") { !Self.hid(tv).isEmpty }
            seen.withLock { $0 = Self.hid(tv) }
        })) { _ = try await remote.longPress(.ok, for: .seconds(1)) }
        #expect(seen.withLock { $0 } == [1])
        #expect(Self.hid(tv) == [1, 2])
        #expect(tv.received.filter { $0.name == "_hidC" }.allSatisfy { $0.content["_hidC"] == 6 })

        let press = Task { try await KeyHold.$limits.withValue(Self.minute) { try await remote.longPress(.right, for: .seconds(60)) } }
        try await Self.until("the second down") { Self.hid(tv) == [1, 2, 1] }
        press.cancel()
        try await Self.until("the second up") { Self.hid(tv) == [1, 2, 1, 2] }
        _ = try await press.value

        for key in [RemoteKey.play, .pause, .rewind, .fastForward] {
            guard case .unsupported(let what, let instead)? = await Self.error({ _ = try await remote.longPress(key, for: .seconds(1)) })
            else { Issue.record("\(key)"); continue }
            #expect(what.contains(key.rawValue) && instead.contains("UP DOWN LEFT RIGHT OK"))
        }
        #expect(!tv.received.contains { $0.name == "_mcc" })
        #expect(RemoteDriver.appleTV().unheldKeys == Set(remote.keys.filter { AppleTVRemote.hidCode($0) == nil }))
        try await remote.press(.up)
        #expect(Self.hid(tv) == [1, 2, 1, 2, 1, 2] && tv.connectionCount == 1)
        await remote.disconnect()
    }

    @Test("Apple TV: a down it refuses is refused, not a key left down; one it never answers still gets its up")
    func appleTVAnswers() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote(requestTimeout: .seconds(2)), tv = setup.tv
        await KeyHold.$limits.withValue(.init(wait: { _ in })) {
            tv.update { $0.errors = ["_hidC": ["_ec": 58822]] }
            guard case .refused? = await Self.error({ _ = try await remote.longPress(.ok, for: .seconds(1)) }) else { Issue.record("not refused"); return }
            tv.update { $0.errors = [:]; $0.silent = ["_hidC"] }
            #expect(await Self.error { _ = try await remote.longPress(.ok, for: .seconds(1)) } == .mayBeDown(what: "the OK key"))
            #expect(Self.hid(tv) == [1, 2, 1, 2])
            // It hangs up as the key goes down.
            tv.update { $0.silent = []; $0.drops = ["_hidC"] }
            #expect(await Self.error { _ = try await remote.longPress(.ok, for: .seconds(1)) } == .mayBeDown(what: "the OK key"))
            tv.update { $0.drops = [] }
        }
        try await remote.press(.up)
        #expect(Self.hid(tv).suffix(2) == [1, 2])
        await remote.disconnect()
    }

    // MARK: - ADB

    private static func android(_ fake: FakeADB) throws -> AndroidRemote {
        AndroidRemote(host: host, keys: try fake.pairedKeys(), port: fake.port,
                      timing: RemoteDriver.Timing(ready: .seconds(10), info: .seconds(5), probe: .seconds(3)), idleLimit: .seconds(60))
    }

    @Test("ADB: Android 15 takes the time, older ones a long press whose length is theirs", arguments: [
        ("36", "16", "input keyevent --duration 700 23"), ("35", "15", "input keyevent --duration 700 23"),
        ("34", "14", "input keyevent --longpress 23"), ("28", "9", "input keyevent --longpress 23"),
    ])
    func adb(_ sdk: String, _ release: String, _ command: String) async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.reply("getprop ro.build.version.sdk", .text(sdk + "\n"))
        fake.reply("getprop ro.build.version.release", .text(release + "\n"))
        let result = try await Self.android(fake).longPress(.ok, for: .milliseconds(700))
        #expect(result == (Int(sdk)! >= 35 ? .held(.milliseconds(700)) : .timedByTV(system: "Android \(release)")))
        #expect(fake.commands.filter { $0.hasPrefix("input") } == [command])
    }

    @Test("ADB: a cancelled long press waits for the TV to end it, says the whole time, and keeps the connection")
    func adbCannotBeCutShort() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.reply("getprop ro.build.version.sdk", .text("35\n"))
        let command = "input keyevent --duration 5000 23"
        fake.reply(command, .output(Data(), delay: .milliseconds(400)))
        let remote = try Self.android(fake)
        let press = Task { try await remote.longPress(.ok, for: .seconds(60)) }
        try await Self.until("the command") { fake.commands.last == command }
        press.cancel()
        #expect(try await press.value == .held(.seconds(5)))
        try await remote.press(.ok)
        #expect(fake.commands.last == "input keyevent 23" && fake.connections == 1)

        fake.reply(command, .dropAfter(Data()))
        #expect(await Self.error { _ = try await remote.longPress(.ok, for: .seconds(5)) } == .unconfirmed(what: "the OK key"))
        try await remote.press(.back)
        #expect(!RemoteDriver.androidTV().endsHolds)
    }

    // MARK: - The registry

    private static func fake(_ change: (inout FakeRemoteDriver.Log.Script) -> Void = { _ in }, busyWait: Duration = TVRemotes.busyWait)
        throws -> (log: FakeRemoteDriver.Log, remotes: TVRemotes, server: MCPServer) {
        let log = FakeRemoteDriver.Log(), keys = MemoryRemoteKeyStore()
        log.update(change)
        keys.save(RemoteCredential(driver: "holds", clientKey: "K"), for: host)
        let remotes = TVRemotes(keys: keys, drivers: [FakeRemoteDriver.driver(id: "holds", name: "Holding TV", log: log)], busyWait: busyWait)
        let store = try LogStore(source: .inMemory)
        return (log, remotes, MCPServer(tools: BeaverTools.all, context: makeContext(store, fakeUI: FakeUI(), remotes: remotes),
                                        journal: AgentJournal(store: store)))
    }

    @Test("The TV is held with the key: another call waits, then it is busy; cancelling lets go of both")
    func theTVIsHeld() async throws {
        let f = try Self.fake(busyWait: .milliseconds(100)), log = f.log
        let press = Task {
            try await KeyHold.$limits.withValue(Self.minute) { try await f.remotes.longPress(.ok, on: Self.host, for: .seconds(60)) }
        }
        try await Self.until("the down") { log.calls.last == "down OK" }
        #expect(await Self.error { try await f.remotes.withRemote(Self.host) { try await $0.press(.up) } } == .busy(host: Self.host))
        #expect(await Self.error { _ = try await f.remotes.longPress(.up, on: Self.host, for: .seconds(1), wait: false) } == .busy(host: Self.host))
        press.cancel()
        _ = try await press.value
        try await f.remotes.withRemote(Self.host) { try await $0.press(.up) }
        #expect(log.calls.filter { $0.contains(" ") } == ["down OK", "up OK", "press UP"])
    }

    // MARK: - remote_press(holdMs:)

    private static func call(_ server: MCPServer, _ tool: String, _ arguments: [String: JSON]) async throws -> (text: String, isError: Bool, structured: JSON?) {
        let body = JSON.object(["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": [
            "name": .string(tool), "arguments": .object(arguments.merging(["host": .string(host)]) { a, _ in a })]]).data()
        let data = try #require(await server.handle(body, client: "claude-code/2.1", protocolVersion: "2025-06-18"))
        let result = try #require(try JSON.parse(data)["result"])
        return (result["content"]?.array?.first?["text"]?.string ?? "", result["isError"] == true, result["structuredContent"])
    }

    @Test("holdMs out of range, not a number or with several keys: refused with an example, and nothing is sent", arguments: [
        (["OK"], 499), (["OK"], 5001), (["OK"], "long"), (["OK"], 700.5), (["DOWN", "OK"], 1000), (["OK", "OK"], 1000),
    ] as [(JSON, JSON)])
    func refusedHolds(_ keys: JSON, _ hold: JSON) async throws {
        let f = try Self.fake()
        let result = try await Self.call(f.server, "remote_press", ["keys": keys, "holdMs": hold])
        #expect(result.isError)
        #expect(result.text.contains("Nothing was sent. Example: remote_press(keys: [\"") && result.text.contains("holdMs: 1000)"))
        #expect(f.log.calls.isEmpty)
    }

    @Test("remote_press(holdMs:) says how long; without it a key is a short press; remote_status lists hold")
    func toolHolds() async throws {
        let f = try Self.fake()
        let held = try await Self.call(f.server, "remote_press", ["keys": ["OK"], "holdMs": 500])
        #expect(!held.isError && held.text.hasPrefix("Held OK for 500 ms on Holding TV at \(Self.host)."), "\(held.text)")
        #expect(held.structured?["heldMs"] == 500)
        let short = try await Self.call(f.server, "remote_press", ["keys": ["OK"]])
        #expect(short.text.hasPrefix("Sent OK to ") && short.structured?["heldMs"] == nil)
        #expect(f.log.calls.filter { $0.contains(" ") } == ["down OK", "up OK", "press OK"])
        #expect(RemoteCapability.allCases.last == .hold)
    }

    @Test("A lost release is no \"nothing was sent\": the key may still be down")
    func toolLosesTheRelease() async throws {
        let f = try Self.fake { $0.losesReleases = true }
        let result = try await Self.call(f.server, "remote_press", ["keys": ["OK"], "holdMs": 500])
        #expect(result.isError && result.text.contains("may still be down") && !result.text.contains("Nothing was sent"), "\(result.text)")
        #expect(result.text.contains("Example: remote_screenshot("))
    }

    @Test("An older Android: a long press was sent, the TV picked its length, and which Android it is")
    func toolOnOldAndroid() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.reply("getprop ro.build.version.sdk", .text("30\n"))
        let tools = try fake.tools()
        defer { tools.cleanUp() }
        let result = try await Self.call(tools.server, "remote_press", ["keys": ["OK"], "holdMs": 1000])
        #expect(!result.isError && result.text.hasPrefix("Sent a long press of OK to "), "\(result.text)")
        #expect(result.text.contains("The TV picked its length") && result.text.contains("Android 11"))
        #expect(result.text.contains("may not see a long press at all") && result.text.contains("the googletv kind"), "\(result.text)")
        #expect(!result.text.contains("1000 ms"))
        #expect(result.structured?["timedByTV"] == "Android 11" && result.structured?["heldMs"] == nil)
    }

    @Test("LG can't hold a key: the tool says so and warns off repeated presses; nothing is sent")
    func lgCannot() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let f = try RemoteToolsTests.setUp(tv)
        let result = try await Self.call(f.server, "remote_press", ["keys": ["OK"], "holdMs": 1000])
        #expect(result.isError && result.text.contains("can't hold a key") && result.text.contains("Don't repeat short presses"), "\(result.text)")
        #expect(tv.messages.isEmpty)
        #expect(!RemoteDriver.lg().capabilities.contains(.hold) && !RemoteDriver.lg().canHold(.ok))
    }
}
