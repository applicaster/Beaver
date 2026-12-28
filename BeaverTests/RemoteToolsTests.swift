import Testing
import Foundation
import Synchronization
@testable import BeaverCore

/// D101: the `remote_*` tools, through Beaver's MCP dispatcher, against a fake LG TV.
@Suite("TV remote tools (D101)")
struct RemoteToolsTests {

    /// The hosts the registry asked for SSAP URLs: which TV a call reached.
    final class Asked: Sendable {
        private let hosts = Mutex<[String]>([])
        func add(_ host: String) { hosts.withLock { $0.append(host) } }
        var all: [String] { hosts.withLock { $0 } }
    }

    struct Fixture {
        let store: LogStore
        let ui: FakeUI
        let device: FakeDevice
        let keys: MemoryRemoteKeyStore
        let remotes: TVRemotes
        let server: MCPServer
        let asked: Asked
        let screenshots: URL

        /// One `tools/call`; the JSON-RPC result.
        func call(_ tool: String, _ arguments: JSON = [:]) async throws -> JSON {
            let body = JSON.object(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                    "params": ["name": .string(tool), "arguments": arguments]]).data()
            let data = try #require(await server.handle(body, client: "claude-code/2.1", protocolVersion: "2025-06-18"))
            return try #require(try JSON.parse(data)["result"])
        }

        /// A live session from a device at `host`.
        func liveDevice(host: String, platform: String = "lg_tv", appPackage: String? = nil) async throws -> Int64 {
            let s = try await store.createSession(source: .live)
            try await store.setSessionDeviceInfo(id: s.id, appName: "Alpha", appVersion: "1.0", deviceModel: nil,
                                                 platform: platform, osVersion: nil, appPackage: appPackage)
            ui.update { $0.liveSessionIds.append(s.id) }
            device.hosts[s.id] = host
            return s.id
        }
    }

    /// Every TV address leads to `tv`; `paired` hosts have key K1.
    static func setUp(_ tv: FakeLGTV, paired: [String] = ["127.0.0.1"], busyWait: Duration = TVRemotes.busyWait,
                              readyTimeout: Duration = LGRemote.readyTimeout, screenshots: URL? = nil) throws -> Fixture {
        let store = try LogStore(source: .inMemory)
        let ui = FakeUI()
        let device = FakeDevice()
        let keys = MemoryRemoteKeyStore()
        for host in paired { keys.save(RemoteCredential(driver: "lg", clientKey: "K1"), for: host) }
        let asked = Asked()
        let screenshots = screenshots
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("remote-tools-\(UUID().uuidString)")
        let remotes = TVRemotes(keys: keys, screenshots: screenshots, urls: { asked.add($0); return [tv.url] },
                                busyWait: busyWait, readyTimeout: readyTimeout)
        let server = MCPServer(tools: BeaverTools.all,
                               context: makeContext(store, fakeUI: ui, device: device, remotes: remotes),
                               journal: AgentJournal(store: store))
        return Fixture(store: store, ui: ui, device: device, keys: keys, remotes: remotes, server: server,
                       asked: asked, screenshots: screenshots)
    }

    private static func text(_ result: JSON) -> String { result["content"]?.array?.first?["text"]?.string ?? "" }

    private static func frame(_ name: String) -> String { "type:button\nname:\(name)\n\n" }

    // MARK: - Named TVs (D105)

    @Test("A TV's name works as host in every tool, and results say it")
    func hostByName() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.answer("ssap://com.webos.applicationManager/getForegroundAppInfo", ["appId": "com.apptheapp"])
        let f = try Self.setUp(tv)
        let saved = try await f.call("remote_tv", ["action": "save", "host": "127.0.0.1", "name": "Living room"])
        #expect(Self.text(saved).hasPrefix("Saved Living room (LG TV at 127.0.0.1)."), "\(Self.text(saved))")
        #expect(saved["structuredContent"]?["paired"]?.bool == true)

        let pressed = try await f.call("remote_press", ["host": "living ROOM", "keys": ["OK"]])
        #expect(Self.text(pressed).contains("Sent OK to Living room, "), "\(Self.text(pressed))")
        #expect(f.asked.all.allSatisfy { $0 == "127.0.0.1" })
        let status = try await f.call("remote_status", ["host": "Living room"])
        #expect(status["structuredContent"]?["name"]?.string == "Living room", "\(Self.text(status))")
        #expect(status["structuredContent"]?["host"]?.string == "127.0.0.1")
        let all = try await f.call("remote_status")
        #expect(Self.text(all).contains("Living room (LG TV at 127.0.0.1)"), "\(Self.text(all))")
        #expect(all["structuredContent"]?["tvs"]?.array?.first?["name"]?.string == "Living room")

        // Not on the list, and no address either.
        let unknown = try await f.call("remote_press", ["host": "Meeting room", "keys": ["OK"]])
        #expect(unknown["isError"]?.bool == true)
        #expect(Self.text(unknown).contains("nor the name of a TV on Beaver's list"))
    }

    @Test("remote_pair names the TV, and refuses a taken name before the TV prompts")
    func pairWithName() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .prompts(thenKey: "K2")
        let f = try Self.setUp(tv, paired: [])
        try await f.remotes.save("192.168.1.50", name: "Lab")
        let taken = try await f.call("remote_pair", ["host": "127.0.0.1", "name": "lab"])
        #expect(taken["isError"]?.bool == true)
        #expect(Self.text(taken).contains("already means the TV at 192.168.1.50"), "\(Self.text(taken))")
        #expect(f.asked.all.isEmpty)
        let paired = try await f.call("remote_pair", ["host": "127.0.0.1", "name": "Kitchen"])
        #expect(Self.text(paired).hasPrefix("Paired with Kitchen, "), "\(Self.text(paired))")
        #expect(await f.remotes.address(ofTV: "kitchen") == "127.0.0.1")
    }

    @Test("remote_tv moves and forgets the TV it is given, and never guesses one")
    func changeList() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        let f = try Self.setUp(tv, paired: ["192.168.1.50"])
        _ = try await f.liveDevice(host: "192.168.1.50")
        let noHost = try await f.call("remote_tv", ["action": "forget"])
        #expect(noHost["isError"]?.bool == true)
        let moved = try await f.call("remote_tv", ["action": "move", "host": "192.168.1.50", "newHost": "192.168.1.51"])
        #expect(Self.text(moved).contains("its pairing moved along"), "\(Self.text(moved))")
        #expect(f.keys.hosts() == ["192.168.1.51"])
        let gone = try await f.call("remote_tv", ["action": "forget", "host": "192.168.1.50"])
        #expect(gone["isError"]?.bool == true)
        #expect(f.keys.hosts() == ["192.168.1.51"])
        let forgot = try await f.call("remote_tv", ["action": "forget", "host": "192.168.1.51"])
        #expect(forgot["structuredContent"]?["outcome"]?.string == "forgotten")
        #expect(f.keys.hosts().isEmpty)
        #expect(f.asked.all.isEmpty)
    }

    @Test("A remote_tv call that couldn't go is suggested again whole; a refused move doesn't suggest a save")
    func changeListRetry() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let f = try Self.setUp(tv, paired: ["127.0.0.1", "192.168.1.51"], busyWait: .milliseconds(200))
        let taken = try await f.call("remote_tv", ["action": "move", "host": "127.0.0.1", "newHost": "192.168.1.51"])
        #expect(taken["isError"]?.bool == true)
        #expect(Self.text(taken).contains("Nothing changed. Example: remote_status()"), "\(Self.text(taken))")
        let holder = Task {
            try await f.remotes.withRemote("127.0.0.1") { remote in
                try await remote.press(.up)
                try await Task.sleep(for: .seconds(1))
            }
        }
        try await until { !tv.keyFrames.isEmpty }
        let busy = try await f.call("remote_tv", ["action": "move", "host": "127.0.0.1", "newHost": "192.168.1.52"])
        #expect(Self.text(busy).contains(#"remote_tv(host: "127.0.0.1", action: "move", newHost: "192.168.1.52")"#), "\(Self.text(busy))")
        try await holder.value
    }

    // MARK: - remote_status

    @Test("remote_status's list says which TV each is: its name and the model a pairing or a status gave")
    func statusListNamesModels() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.answer("ssap://system/getSystemInfo", ["modelName": "32SQ780S-WY"])
        tv.answer("ssap://com.webos.applicationManager/getForegroundAppInfo", ["appId": "com.apptheapp"])
        let f = try Self.setUp(tv)
        let before = try await f.call("remote_status")
        #expect(before["structuredContent"]?["tvs"]?.array?.first?["model"] == nil)
        _ = try await f.call("remote_status", ["host": "127.0.0.1"])
        let unnamed = try await f.call("remote_status")
        #expect(unnamed["structuredContent"]?["tvs"]?.array?.first?["model"] == "32SQ780S-WY")
        #expect(Self.text(unnamed).contains("LG 32SQ780S-WY at 127.0.0.1"), "\(Self.text(unnamed))")
        _ = try await f.call("remote_tv", ["action": "save", "host": "127.0.0.1", "name": "Lab"])
        let named = try await f.call("remote_status")
        #expect(named["structuredContent"]?["tvs"]?.array?.first?["name"] == "Lab")
        #expect(Self.text(named).contains("Lab (LG 32SQ780S-WY at 127.0.0.1)"), "\(Self.text(named))")
        // The other tools say it too: a key sent to the wrong LG shows in the answer.
        let pressed = try await f.call("remote_press", ["host": "Lab", "keys": ["up"]])
        #expect(Self.text(pressed).contains("Lab, 32SQ780S-WY at 127.0.0.1"), "\(Self.text(pressed))")
    }

    @Test("remote_status never pairs: an unpaired TV is reachable and not paired, and Next says pair")
    func statusNeverPairs() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let f = try Self.setUp(tv, paired: [])
        let result = try await f.call("remote_status", ["host": "127.0.0.1"])
        #expect(result["isError"] == false)
        #expect(result["structuredContent"]?["reachable"] == true)
        #expect(result["structuredContent"]?["paired"] == false)
        #expect(Self.text(result).contains("remote_pair(host: \"127.0.0.1\")"))
        #expect(tv.registers.isEmpty)
    }

    @Test("remote_status on a paired TV: model, OS, foreground app, capabilities, keys; apps on request")
    func statusDetails() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.answer("ssap://system/getSystemInfo", ["modelName": "OLED55C1"])
        tv.answer("ssap://com.webos.service.update/getCurrentSWInformation",
                  ["product_name": "webOS TV 6.0", "major_ver": "03", "minor_ver": "21"])
        tv.answer("ssap://com.webos.applicationManager/getForegroundAppInfo", ["appId": "com.apptheapp"])
        tv.answer("ssap://com.webos.applicationManager/listLaunchPoints",
                  ["launchPoints": [["id": "com.apptheapp", "title": "The App"], ["id": "youtube.leanback.v4", "title": "YouTube"]]])
        let f = try Self.setUp(tv)
        let result = try await f.call("remote_status", ["host": "127.0.0.1"])
        let s = try #require(result["structuredContent"])
        #expect(s["paired"] == true)
        #expect(s["model"] == "OLED55C1")
        #expect(s["osVersion"] == "webOS TV 6.0 (03.21)")
        #expect(s["foregroundApp"] == "com.apptheapp")
        #expect(s["capabilities"] == ["keys", "text", "apps", "screenshot", "power"])
        #expect(s["keys"] == .array(RemoteKey.names.map(JSON.string)))
        #expect(s["apps"] == nil)
        #expect(Self.text(result).hasPrefix("OLED55C1 at 127.0.0.1"))

        let withApps = try await f.call("remote_status", ["host": "127.0.0.1", "apps": true])
        #expect(withApps["structuredContent"]?["apps"]
                == [["id": "com.apptheapp", "title": "The App"], ["id": "youtube.leanback.v4", "title": "YouTube"]])

        // A session from that TV: the summary names its app, like the other remote tools.
        let session = try await f.liveDevice(host: "127.0.0.1")
        let named = try await f.call("remote_status", ["host": "127.0.0.1"])
        #expect(Self.text(named).hasPrefix("OLED55C1 at 127.0.0.1 (Alpha, session #\(session)): paired"))
    }

    @Test("remote_status without a target: a row per live LG TV device and per paired TV with no device")
    func statusLists() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let f = try Self.setUp(tv, paired: ["127.0.0.1"])
        let lg = try await f.liveDevice(host: "192.0.2.10")
        _ = try await f.liveDevice(host: "192.0.2.20", platform: "ios")
        let result = try await f.call("remote_status")
        #expect(result["isError"] == false)
        let rows = try #require(result["structuredContent"]?["tvs"]?.array)
        #expect(rows.map { $0["host"] } == ["192.0.2.10", "127.0.0.1"])
        #expect(rows.map { $0["paired"] } == [false, true])
        #expect(rows.map { $0["reachable"] } == [true, true])
        #expect(rows.first?["deviceId"] == .string(String(lg)))
        #expect(!f.asked.all.contains("192.0.2.20"))
        #expect(Self.text(result).hasPrefix("2 TV(s) to drive"))
        #expect(tv.registers.isEmpty)

        // apps needs one TV: Next says to pass a host.
        let withApps = try await f.call("remote_status", ["apps": true])
        #expect(Self.text(withApps).contains("remote_status(host: \"192.0.2.10\", apps: true)"))
    }

    @Test("remote_status says why a TV doesn't answer: problem in the result and the rows")
    func statusSaysWhy() async throws {
        let tv = try await FakeLGTV.start()
        let f = try Self.setUp(tv, paired: [])
        tv.stop()  // a closed port
        let result = try await f.call("remote_status", ["host": "127.0.0.1"])
        #expect(result["isError"] == false)
        #expect(result["structuredContent"]?["reachable"] == false)
        let problem = try #require(result["structuredContent"]?["problem"]?.string)
        #expect(Self.text(result).contains(problem))

        f.keys.save(RemoteCredential(driver: "lg", clientKey: "K1"), for: "127.0.0.1")
        let listed = try await f.call("remote_status")
        let row = try #require(listed["structuredContent"]?["tvs"]?.array?.first)
        #expect(row["reachable"] == false)
        #expect(row["problem"]?.string?.isEmpty == false)
    }

    // MARK: - remote_pair

    @Test("remote_pair: paired, then already paired; timeoutMs is clamped to 50000")
    func pair() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .prompts(thenKey: "K1")
        let f = try Self.setUp(tv, paired: [])
        let first = try await f.call("remote_pair", ["host": "127.0.0.1"])
        #expect(first["structuredContent"]?["outcome"] == "paired")
        #expect(Self.text(first).hasPrefix("Paired with LG TV at 127.0.0.1"))
        #expect(f.keys.load("127.0.0.1")?.clientKey == "K1")
        let again = try await f.call("remote_pair", ["host": "127.0.0.1", "timeoutMs": 99999])
        #expect(again["structuredContent"]?["outcome"] == "alreadyPaired")
        #expect(Self.text(again).hasPrefix("Already paired with"))
        #expect(again["structuredContent"]?["timeoutMs"] == 50000)
    }

    // MARK: - remote_press

    @Test("remote_press: a list or one string, aliases, in order; with a session it collects the logs")
    func press() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let f = try Self.setUp(tv)
        let list = try await f.call("remote_press", ["host": "127.0.0.1", "keys": ["down", "DOWN", "ok"], "delayMs": 100])
        #expect(list["isError"] == false)
        #expect(Self.text(list).hasPrefix("Sent DOWN, DOWN, OK to"))
        #expect(list["structuredContent"]?["sent"] == ["DOWN", "DOWN", "OK"])
        _ = try await f.call("remote_press", ["host": "127.0.0.1", "keys": "down down ok", "delayMs": 100])
        try await until { tv.keyFrames.count == 6 }
        #expect(tv.keyFrames == ["DOWN", "DOWN", "ENTER", "DOWN", "DOWN", "ENTER"].map(Self.frame))

        // A live session from that address: afterId, and what it logged after the keys.
        let session = try await f.liveDevice(host: "127.0.0.1")
        try await seed(f.store, session: session, [(.info, "app", "", "before the keys")])
        let before = try #require(try await f.store.latestEventId(sessionId: session))
        let logger = Task {
            try await until { tv.keyFrames.count >= 7 }
            await f.store.append(event("focus moved"), to: session)
        }
        let collected = try await f.call("remote_press", ["host": "127.0.0.1", "keys": ["down"], "collectLogsMs": 1500])
        try await logger.value
        let s = try #require(collected["structuredContent"])
        #expect(s["sessionId"] == JSON(session))
        #expect(s["afterId"] == JSON(before))
        #expect(s["events"]?.array?.map { $0["line"]?.string?.contains("focus moved") } == [true])
        #expect(Self.text(collected).hasPrefix("Sent DOWN to"))
        #expect(Self.text(collected).contains("1 event(s) logged in 1500 ms"))
        #expect(Self.text(collected).contains("logs_wait(sessionId: \(session), afterId: \(before)"))
    }

    @Test("remote_press refuses what can't run, before sending anything: 31 keys, too long, an unknown key")
    func pressLimits() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let f = try Self.setUp(tv)
        let tooMany = try await f.call("remote_press", ["host": "127.0.0.1", "keys": .array(Array(repeating: "UP", count: 31))])
        #expect(tooMany["isError"] == true)
        #expect(Self.text(tooMany).contains("30"))
        let tooLong = try await f.call("remote_press", ["host": "127.0.0.1", "keys": .array(Array(repeating: "UP", count: 20)),
                                                        "delayMs": 3000])
        #expect(tooLong["isError"] == true)
        #expect(Self.text(tooLong).contains("two calls"))
        #expect(Self.text(tooLong).contains("Example: remote_press("))
        let unknown = try await f.call("remote_press", ["host": "127.0.0.1", "keys": ["UP", "JUMP"]])
        #expect(unknown["isError"] == true)
        #expect(Self.text(unknown).contains("JUMP"))
        #expect(Self.text(unknown).contains("UP, DOWN, LEFT, RIGHT, OK"))
        #expect(tv.keyFrames.isEmpty)
        #expect(tv.messages.isEmpty)
    }

    @Test("remote_press failing midway names the keys that went, and the one that didn't")
    func pressFailsMidway() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.dropKeySocket(afterFrames: 2)
        let f = try Self.setUp(tv)
        let result = try await f.call("remote_press", ["host": "127.0.0.1", "keys": ["down", "down", "ok"], "delayMs": 200])
        #expect(result["isError"] == true)
        #expect(Self.text(result).contains("Sent DOWN, DOWN"))
        #expect(Self.text(result).contains("OK wasn't sent"))
        try await Task.sleep(for: .milliseconds(200))
        #expect(tv.keyFrames == ["DOWN", "DOWN"].map(Self.frame))
    }

    @Test("remote_press never outlives its budget: a key socket that drops and isn't named again fails within the hold's ready budget")
    func pressNeverOutlivesItsBudget() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.dropKeySocket(afterFrames: 1, thenSilent: true)
        let f = try Self.setUp(tv, readyTimeout: .seconds(2))
        let started = ContinuousClock.now
        // The second key comes after the hold's 2 s budget: it fails at once.
        let result = try await f.call("remote_press", ["host": "127.0.0.1", "keys": ["down", "down", "ok"], "delayMs": 2500])
        // A budget per key would wait 2 s more for it, 4.5 s in all (and 10 s before budgets were shortened at all).
        #expect(started.duration(to: .now) < .milliseconds(4000))
        #expect(result["isError"] == true)
        #expect(Self.text(result).contains("Sent DOWN; DOWN wasn't sent"))
        try await Task.sleep(for: .milliseconds(200))
        #expect(tv.keyFrames == [Self.frame("DOWN")])
    }

    @Test("remote_press whose call is cancelled mid-sequence sends no further keys, and leaves the TV free")
    func pressStopsWhenCancelled() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let f = try Self.setUp(tv)
        // What the MCP listener does when the agent's client hangs up: it cancels the call's task.
        let call = Task { try await f.call("remote_press", ["host": "127.0.0.1", "keys": ["down", "down", "ok"], "delayMs": 300]) }
        try await until { tv.keyFrames.count == 1 }
        call.cancel()
        _ = try? await call.value
        // Longer than two pauses: a key still on its way would have landed by now.
        try await Task.sleep(for: .milliseconds(800))
        #expect(tv.keyFrames == [Self.frame("DOWN")])
        let next = try await f.call("remote_press", ["host": "127.0.0.1", "keys": ["ok"]])
        #expect(next["isError"] == false)
        try await until { tv.keyFrames.count == 2 }
    }

    // MARK: - remote_type

    @Test("remote_type never shows the text: not in the result, its structured content or the journal")
    func typeHidesText() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.answer("ssap://com.webos.service.ime/insertText", [:])
        tv.answer("ssap://com.webos.service.ime/sendEnterKey", [:])
        let f = try Self.setUp(tv)
        let result = try await f.call("remote_type", ["host": "127.0.0.1", "text": "s3cret", "submit": true])
        #expect(result["isError"] == false)
        let requests = tv.messages.filter { $0["type"] == "request" }.compactMap { $0["uri"]?.string }
        #expect(requests.suffix(2) == ["ssap://com.webos.service.ime/insertText", "ssap://com.webos.service.ime/sendEnterKey"])
        #expect(tv.requests("ssap://com.webos.service.ime/insertText") == [["text": "s3cret", "replace": false]])
        #expect(Self.text(result).contains("Typed 6 character(s)"))
        #expect(!result.text.contains("s3cret"))
        let row = try #require(try await f.store.agentActivity().first)
        #expect(row.tool == "remote_type")
        #expect(!row.summary.contains("s3cret"))
        #expect(!(row.error ?? "").contains("s3cret"))

        // A TV that echoes the text in its error: the caller and the journal still never see it.
        tv.answer("ssap://com.webos.service.ime/insertText", ["returnValue": false, "errorText": "no field for s3cret"])
        let refused = try await f.call("remote_type", ["host": "127.0.0.1", "text": "s3cret"])
        #expect(refused["isError"] == true)
        #expect(Self.text(refused).contains("Nothing was typed: The TV refused com.webos.service.ime/insertText: no field for …"))
        #expect(!refused.text.contains("s3cret"))
        let failedRow = try #require(try await f.store.agentActivity().first)
        #expect(!failedRow.summary.contains("s3cret"))
        #expect(!(failedRow.error ?? "").contains("s3cret"))
    }

    @Test("remote_type's own errors stay whole: typing \"1\" doesn't shred the host or the example")
    func typeErrorsStayWhole() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        let f = try Self.setUp(tv, paired: [])
        let result = try await f.call("remote_type", ["host": "127.0.0.1", "text": "1"])
        #expect(result["isError"] == true)
        #expect(Self.text(result).contains("Example: remote_pair(host: \"127.0.0.1\")"))
        #expect(Self.text(result).contains("Nothing was typed"))
    }

    @Test("remote_type sends newlines and emoji as they are; 1001 characters are refused before anything is sent")
    func typeLimits() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.answer("ssap://com.webos.service.ime/insertText", [:])
        let f = try Self.setUp(tv)
        let text = "line one\nline two 🙂"
        let ok = try await f.call("remote_type", ["host": "127.0.0.1", "text": .string(text)])
        #expect(ok["isError"] == false)
        #expect(tv.requests("ssap://com.webos.service.ime/insertText") == [["text": .string(text), "replace": false]])
        let sent = tv.messages.count
        let long = try await f.call("remote_type", ["host": "127.0.0.1", "text": .string(String(repeating: "x", count: 1001))])
        #expect(long["isError"] == true)
        #expect(Self.text(long).contains("1000"))
        #expect(tv.messages.count == sent)
    }

    // MARK: - remote_app

    @Test("remote_app: the session's app by default, its session ends on close; only host needs appId; unknown actions refused")
    func appDefaults() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.answer("ssap://system.launcher/close", [:])
        let f = try Self.setUp(tv)
        let session = try await f.liveDevice(host: "127.0.0.1", appPackage: "com.apptheapp")
        let closed = try await f.call("remote_app", ["host": "127.0.0.1", "action": "close"])
        #expect(closed["isError"] == false)
        #expect(tv.requests("ssap://system.launcher/close") == [["id": "com.apptheapp"]])
        #expect(Self.text(closed).contains("session #\(session) ends"))

        f.ui.update { $0.liveSessionIds = [] }
        let noApp = try await f.call("remote_app", ["host": "127.0.0.1", "action": "launch"])
        #expect(noApp["isError"] == true)
        #expect(Self.text(noApp).contains("remote_status(host: \"127.0.0.1\", apps: true)"))
        let reboot = try await f.call("remote_app", ["host": "127.0.0.1", "action": "reboot", "appId": "com.x"])
        #expect(reboot["isError"] == true)
        #expect(Self.text(reboot).contains("launch or close"))
        #expect(tv.requests("ssap://system.launcher/launch").isEmpty)
    }

    // MARK: - remote_power (D108)

    @Test("remote_power is destructive, and its action has to be written out")
    func powerNeedsItsAction() async throws {
        #expect(RemoteTools.power.kind == .destructive)
        #expect(RemoteTools.power.listing["annotations"]?["destructiveHint"] == true)
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let f = try Self.setUp(tv)
        for arguments: JSON in [["host": "127.0.0.1"], ["host": "127.0.0.1", "action": "toggle"], ["host": "127.0.0.1", "action": ""]] {
            let result = try await f.call("remote_power", arguments)
            #expect(result["isError"] == true)
            #expect(Self.text(result).contains("Example: remote_power(host: \"192.168.1.68\", action: \"off\")"), "\(Self.text(result))")
        }
        #expect(tv.messages.isEmpty)
    }

    @Test("remote_power: told to turn off, its session ends, nobody turns it back on from here; a refusal is no success")
    func powerOff() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let f = try Self.setUp(tv)
        let refused = try await f.call("remote_power", ["host": "127.0.0.1", "action": "off"])
        #expect(refused["isError"] == true)
        #expect(Self.text(refused).hasPrefix("The TV wasn't turned off: "), "\(Self.text(refused))")

        tv.answer("ssap://system/turnOff", [:])
        let session = try await f.liveDevice(host: "127.0.0.1")
        let result = try await f.call("remote_power", ["host": "127.0.0.1", "action": "OFF"])
        #expect(result["isError"] == false)
        let said = Self.text(result)
        #expect(said.contains("to turn off (sent; a TV confirms nothing)"), "\(said)")
        #expect(said.contains("session #\(session)") && said.contains("The app's session on it ends."), "\(said)")
        #expect(said.contains("Beaver can't turn it back on: someone presses its remote."), "\(said)")
        #expect(said.contains("Next: ") && said.contains("beaver_status()"), "\(said)")
        #expect(result["structuredContent"] == ["action": "off", "host": "127.0.0.1", "outcome": "sent", "sessionEnds": true, "canTurnOn": false,
                                                "sessionId": JSON(session)])
    }

    @Test("POWER in remote_press is refused with the tool to call, for the TV the caller named, and nothing is sent", arguments: ["POWER", "power", "Power_Off"])
    func powerIsNoKey(_ name: String) async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let f = try Self.setUp(tv)
        let named = try await f.call("remote_press", ["host": "127.0.0.1", "keys": ["HOME", .string(name)]])
        #expect(named["isError"] == true)
        #expect(Self.text(named).contains("remote_power(host: \"127.0.0.1\", action: \"off\")"), "\(Self.text(named))")
        // With no host given, an example address would be another TV's.
        let unnamed = try await f.call("remote_press", ["keys": [.string(name)]])
        #expect(Self.text(unnamed).contains("remote_power(action: \"off\")"), "\(Self.text(unnamed))")
        let device = try await f.call("remote_press", ["deviceId": "7", "keys": [.string(name)]])
        #expect(Self.text(device).contains("remote_power(deviceId: \"7\", action: \"off\")"), "\(Self.text(device))")
        #expect(tv.messages.isEmpty && tv.keyFrames.isEmpty)
        #expect(!RemoteKey.names.contains("POWER"))
        #expect(RemoteDriver.all.filter { $0.keys.contains(.input) }.map(\.id) == ["lg", "samsung", "androidtv", "googletv"])
        #expect(RemoteDriver.all.allSatisfy { $0.capabilities.contains(.power) })
    }

    // MARK: - remote_screenshot

    @Test("remote_screenshot: a text block, then the image block; the file is saved")
    func screenshot() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let jpeg = jpegData(width: 4, height: 3)
        tv.image = (jpeg, "image/jpeg")
        tv.answer("ssap://tv/executeOneShot", ["imageUri": .string("http://127.0.0.1:\(tv.httpPort)/shot.jpg")])
        let f = try Self.setUp(tv)
        defer { try? FileManager.default.removeItem(at: f.screenshots) }
        let result = try await f.call("remote_screenshot", ["host": "127.0.0.1"])
        #expect(result["isError"] == false)
        let content = try #require(result["content"]?.array)
        #expect(content.count == 2)
        #expect(content.first?["type"] == "text")
        #expect(content.last == ["type": "image", "mimeType": "image/jpeg", "data": .string(jpeg.base64EncodedString())])
        let s = try #require(result["structuredContent"])
        #expect(s["bytes"] == JSON(jpeg.count))
        #expect(s["width"] == 4)
        #expect(s["height"] == 3)
        let path = try #require(s["path"]?.string)
        #expect(path.hasPrefix(f.screenshots.path))
        #expect(FileManager.default.fileExists(atPath: path))
    }

    @Test("remote_screenshot whose file can't be saved still returns the picture, without a path, and says so")
    func screenshotSurvivesFailedSave() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let jpeg = jpegData(width: 4, height: 3)
        tv.image = (jpeg, "image/jpeg")
        tv.answer("ssap://tv/executeOneShot", ["imageUri": .string("http://127.0.0.1:\(tv.httpPort)/shot.jpg")])
        // The screenshots folder's path is a file: no folder can be made there.
        let blocked = FileManager.default.temporaryDirectory.appendingPathComponent("remote-tools-file-\(UUID().uuidString)")
        try Data().write(to: blocked)
        defer { try? FileManager.default.removeItem(at: blocked) }
        let f = try Self.setUp(tv, screenshots: blocked)
        let result = try await f.call("remote_screenshot", ["host": "127.0.0.1"])
        #expect(result["isError"] == false)
        #expect(result["content"]?.array?.last == ["type": "image", "mimeType": "image/jpeg", "data": .string(jpeg.base64EncodedString())])
        let s = try #require(result["structuredContent"])
        #expect(s["path"] == nil)
        #expect(s["bytes"] == JSON(jpeg.count))
        #expect(s["width"] == 4)
        #expect(Self.text(result).contains("not saved to a file"))
    }

    // MARK: - Which TV

    @Test("host may be a URL: the TV at its address is reached; a host that isn't one is refused with an example")
    func hostArgument() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let f = try Self.setUp(tv, paired: ["192.168.1.68"])
        let result = try await f.call("remote_press", ["host": "http://192.168.1.68:3000", "keys": ["ok"]])
        #expect(result["isError"] == false)
        #expect(f.asked.all.contains("192.168.1.68"))
        try await until { tv.keyFrames.count == 1 }
        #expect(tv.keyFrames == [Self.frame("ENTER")])
        let bad = try await f.call("remote_press", ["host": "!!", "keys": ["ok"]])
        #expect(bad["isError"] == true)
        #expect(Self.text(bad).contains("Example: remote_press(host: \""))
    }

    @Test("A device on this Mac has no TV remote: every remote tool says so, with an example using host")
    func ownAddressIsNotATV() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let f = try Self.setUp(tv)
        let session = try await f.liveDevice(host: "127.0.0.1", appPackage: "com.apptheapp")
        let calls: [(String, JSON)] = [
            ("remote_status", ["deviceId": .string(String(session))]), ("remote_pair", [:]),
            ("remote_press", ["keys": ["ok"]]), ("remote_type", ["text": "x"]),
            ("remote_app", ["action": "launch"]), ("remote_screenshot", [:]), ("remote_power", ["action": "off"]),
        ]
        for (tool, arguments) in calls {
            let result = try await f.call(tool, arguments)
            #expect(result["isError"] == true, "\(tool)")
            #expect(Self.text(result).contains("runs on this Mac"), "\(tool)")
            #expect(Self.text(result).contains("\(tool)(host: \""), "\(tool)")
        }
        #expect(tv.messages.isEmpty)
    }

    @Test("A device whose address Beaver doesn't know: the error and its remote_status row say so, not \"this Mac\"")
    func unknownAddressSaysSo() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        let f = try Self.setUp(tv, paired: [])
        let session = try await f.liveDevice(host: "192.168.1.68")
        f.device.hosts[session] = nil
        let pressed = try await f.call("remote_press", ["deviceId": .string(String(session)), "keys": ["ok"]])
        #expect(pressed["isError"] == true)
        #expect(Self.text(pressed).contains("doesn't know the network address"))
        #expect(Self.text(pressed).contains("Example: remote_press(host: \""))
        #expect(!Self.text(pressed).contains("this Mac"))
        let listed = try await f.call("remote_status")
        #expect(Self.text(listed).hasPrefix("No TV to drive"))
        let row = try #require(listed["structuredContent"]?["tvs"]?.array?.first)
        #expect(row["note"]?.string?.contains("doesn't know its network address") == true)
        #expect(Self.text(listed).contains("doesn't know its network address"))
        #expect(!Self.text(listed).contains("this Mac"))
        #expect(tv.messages.isEmpty)
    }

    @Test("deviceId → the device's peer address → that TV is driven")
    func deviceDrivesItsTV() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let f = try Self.setUp(tv, paired: ["192.0.2.10"])
        let session = try await f.liveDevice(host: "192.0.2.10")
        let result = try await f.call("remote_press", ["deviceId": .string(String(session)), "keys": ["ok"]])
        #expect(result["isError"] == false)
        #expect(result["structuredContent"]?["host"] == "192.0.2.10")
        #expect(result["structuredContent"]?["sessionId"] == JSON(session))
        #expect(f.asked.all.contains("192.0.2.10"))
        try await until { tv.keyFrames.count == 1 }
        #expect(tv.keyFrames == [Self.frame("ENTER")])
    }

    @Test("A device that isn't an LG TV: the error names its platform and suggests host, not pairing its address")
    func otherPlatformsSaySo() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let f = try Self.setUp(tv, paired: ["192.168.1.68"])
        let phone = try await f.liveDevice(host: "192.0.2.30", platform: "iOS 18")
        let pressed = try await f.call("remote_press", ["deviceId": .string(String(phone)), "keys": ["ok"]])
        #expect(pressed["isError"] == true)
        #expect(Self.text(pressed).contains("is iOS 18, which has no TV remote in Beaver"))
        #expect(Self.text(pressed).contains("remote_press(host: \"192.168.1.68\""))
        #expect(!Self.text(pressed).contains("remote_pair(host: \"192.0.2.30\")"))
        let status = try await f.call("remote_status", ["deviceId": .string(String(phone))])
        #expect(Self.text(status).contains("is iOS 18, which has no TV remote in Beaver"))
        #expect(!Self.text(status).contains("remote_pair(host: \"192.0.2.30\")"))

        let bridge = try await f.liveDevice(host: "127.0.0.1", platform: "tv-cdp")
        let viaBridge = try await f.call("remote_press", ["deviceId": .string(String(bridge)), "keys": ["ok"]])
        #expect(viaBridge["isError"] == true)
        #expect(Self.text(viaBridge).contains("is tv-cdp, which has no TV remote in Beaver"))
        #expect(!Self.text(viaBridge).contains("runs on this Mac"))
        #expect(Self.text(viaBridge).contains("remote_press(host: \""))
        #expect(tv.keyFrames.isEmpty)
    }

    @Test("No device and no host: the error names the paired TV in an example call")
    func noDeviceListsPaired() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        let f = try Self.setUp(tv, paired: ["192.168.1.68"])
        let result = try await f.call("remote_press", ["keys": ["ok"]])
        #expect(result["isError"] == true)
        #expect(Self.text(result).contains("remote_press(host: \"192.168.1.68\""))
        #expect(tv.messages.isEmpty)
    }

    @Test("An unpaired TV: remote_press's error says to pair, and nothing was sent")
    func notPairedSaysPair() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let f = try Self.setUp(tv, paired: [])
        let result = try await f.call("remote_press", ["host": "127.0.0.1", "keys": ["ok"]])
        #expect(result["isError"] == true)
        #expect(Self.text(result).contains("Example: remote_pair(host: \"127.0.0.1\")"))
        #expect(Self.text(result).contains("Nothing was sent"))
        #expect(tv.messages.isEmpty)
    }

    @Test("A TV another sequence holds past the wait: busy, call again in a moment; none of the keys went")
    func busySaysRetry() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let f = try Self.setUp(tv, busyWait: .milliseconds(300))
        let holder = Task {
            try await f.remotes.withRemote("127.0.0.1") { remote in
                try await remote.press(.up)
                try await Task.sleep(for: .seconds(3))
            }
        }
        try await until { !tv.keyFrames.isEmpty }
        let result = try await f.call("remote_press", ["host": "127.0.0.1", "keys": ["down"]])
        #expect(result["isError"] == true)
        #expect(Self.text(result).contains("busy"))
        #expect(Self.text(result).contains("again in a moment"))
        #expect(Self.text(result).contains("Example: remote_press(host: \"127.0.0.1\""))
        try await holder.value
        #expect(tv.keyFrames == [Self.frame("UP")])
    }

    @Test("beaver_status rows carry host; an LG TV device adds a remote_status suggestion")
    func statusRowHasHost() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        let f = try Self.setUp(tv, paired: [])
        let session = try await f.liveDevice(host: "192.168.1.68")
        let result = try await f.call("beaver_status")
        #expect(result["structuredContent"]?["devices"]?.array?.first?["host"] == "192.168.1.68")
        #expect(Self.text(result).contains("remote_status(deviceId: \"\(session)\")"))
        #expect(tv.messages.isEmpty)
    }
}

private struct Timeout: Error {}

private func until(_ timeout: Duration = .seconds(10), _ condition: @Sendable () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw Timeout()
}
