import Testing
import Foundation
import Synchronization
@testable import BeaverCore

/// D104: the driver seam — which driver drives a TV, pairing with a code, what a driver can't do —
/// through `TVRemotes` and the `remote_*` tools, against scripted in-process drivers (no network).
/// Names and texts are looked up by driver id process-wide (`RemoteDriver.known`): a test that gives a fake its own
/// name or texts gives it an id no other test uses.
@Suite("TV remote drivers (D104)")
struct RemoteDriverTests {

    private static let host = "192.0.2.5"

    private struct Fixture {
        let store: LogStore
        let ui: FakeUI
        let device: FakeDevice
        let keys: MemoryRemoteKeyStore
        let remotes: TVRemotes
        let server: MCPServer

        /// One `tools/call`; the JSON-RPC result.
        func call(_ tool: String, _ arguments: JSON = [:]) async throws -> JSON {
            let body = JSON.object(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                    "params": ["name": .string(tool), "arguments": arguments]]).data()
            let data = try #require(await server.handle(body, client: "claude-code/2.1", protocolVersion: "2025-06-18"))
            return try #require(try JSON.parse(data)["result"])
        }

        /// A live session from a device at `host`; its deviceId.
        func liveDevice(host: String, platform: String) async throws -> JSON {
            let s = try await store.createSession(source: .live)
            try await store.setSessionDeviceInfo(id: s.id, appName: "Alpha", appVersion: "1.0", deviceModel: nil,
                                                 platform: platform, osVersion: nil, appPackage: nil)
            ui.update { $0.liveSessionIds.append(s.id) }
            device.hosts[s.id] = host
            return .string(String(s.id))
        }
    }

    /// `credential`: the driver id whose key is stored for `host`.
    private static func setUp(_ drivers: [RemoteDriver], credential: String? = nil) throws -> Fixture {
        let store = try LogStore(source: .inMemory)
        let ui = FakeUI()
        let device = FakeDevice()
        let keys = MemoryRemoteKeyStore()
        if let credential { keys.save(RemoteCredential(driver: credential, clientKey: "K-\(credential)"), for: host) }
        let remotes = TVRemotes(keys: keys, screenshots: FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-drivers-\(UUID().uuidString)"), drivers: drivers)
        let server = MCPServer(tools: BeaverTools.all,
                               context: makeContext(store, fakeUI: ui, device: device, remotes: remotes),
                               journal: AgentJournal(store: store))
        return Fixture(store: store, ui: ui, device: device, keys: keys, remotes: remotes, server: server)
    }

    private static func text(_ result: JSON) -> String { result["content"]?.array?.first?["text"]?.string ?? "" }

    // MARK: - Which driver

    @Test("The caller's driver beats the session's platform, which beats the stored credential's")
    func explicitBeatsPlatformBeatsCredential() async throws {
        let alpha = FakeRemoteDriver.driver(id: "alpha", platforms: ["alpha_tv"], log: .init())
        let beta = FakeRemoteDriver.driver(id: "beta", platforms: ["beta_tv"], log: .init())
        let f = try Self.setUp([alpha, beta], credential: "alpha")
        #expect(try await f.remotes.driver(for: Self.host, platform: "beta_tv", explicit: "alpha")?.id == "alpha")
        #expect(try await f.remotes.driver(for: Self.host, platform: "BETA_TV", explicit: nil)?.id == "beta")
        #expect(try await f.remotes.driver(for: Self.host, platform: "iOS 18", explicit: nil)?.id == "alpha")
        #expect(try await f.remotes.driver(for: "192.0.2.6", platform: nil, explicit: nil) == nil)
    }

    @Test("An unknown driver id is refused, listing the ids; through a tool, with an example")
    func unknownDriverIdListsTheIds() async throws {
        let gamma = FakeRemoteDriver.driver(id: "gamma", log: .init())
        let delta = FakeRemoteDriver.driver(id: "delta", log: .init())
        let f = try Self.setUp([gamma, delta])
        do {
            _ = try await f.remotes.driver(for: Self.host, platform: nil, explicit: "zz")
            Issue.record("expected an error")
        } catch {
            #expect(error.localizedDescription.contains("\"zz\""))
            #expect(error.localizedDescription.contains("gamma, delta"))
        }
        let status = try await f.call("remote_status", ["host": .string(Self.host), "driver": "zz"])
        #expect(status["isError"] == true)
        #expect(Self.text(status).contains("gamma, delta"))
        #expect(Self.text(status).contains("Example: remote_status(host: \"\(Self.host)\", driver: \"gamma\")"))
    }

    @Test("A credential of another driver is never loaded: notPaired, and remote_pair replaces it")
    func credentialOfAnotherDriverIsNotPaired() async throws {
        let logA = FakeRemoteDriver.Log(), logB = FakeRemoteDriver.Log()
        let a = FakeRemoteDriver.driver(id: "moved-a", platforms: ["a_tv"], log: logA)
        let b = FakeRemoteDriver.driver(id: "moved-b", platforms: ["b_tv"], log: logB)
        let f = try Self.setUp([a, b], credential: "moved-a")
        await #expect(throws: TVRemoteError.notPaired(host: Self.host, driver: "moved-b")) {
            try await f.remotes.withRemote(Self.host, driver: "moved-b") { try await $0.press(.ok) }
        }
        #expect(await !f.remotes.isPaired(Self.host, driver: "moved-b"))
        #expect(await f.remotes.isPaired(Self.host, driver: "moved-a"))

        // The session's platform maps to b: its TV isn't paired, whatever a's key says.
        let device = try await f.liveDevice(host: Self.host, platform: "b_tv")
        let pressed = try await f.call("remote_press", ["deviceId": device, "keys": ["OK"]])
        #expect(pressed["isError"] == true)
        #expect(Self.text(pressed).contains("Example: remote_pair(host: \"\(Self.host)\")"))
        #expect(!logB.calls.contains { $0.hasPrefix("press") })

        // Pairing b starts from scratch (b never sees a's key) and replaces it.
        let paired = try await f.call("remote_pair", ["deviceId": device])
        #expect(paired["structuredContent"]?["outcome"] == "paired")
        #expect(paired["structuredContent"]?["driver"] == "moved-b")
        #expect(logB.calls.contains("pair"))
        #expect(!logB.calls.contains("pair saw a key"))
        #expect(f.keys.load(Self.host)?.driver == "moved-b")
        #expect(logA.calls.isEmpty)
    }

    // MARK: - Probing

    @Test("Probing: the one kind of remote that answers drives the TV")
    func detectFindsTheOneThatAnswers() async throws {
        let logA = FakeRemoteDriver.Log(), logB = FakeRemoteDriver.Log()
        logB.update { $0.answers = false }
        let a = FakeRemoteDriver.driver(id: "one-a", log: logA)
        let b = FakeRemoteDriver.driver(id: "one-b", log: logB)
        let f = try Self.setUp([a, b])
        #expect(await f.remotes.detect(Self.host).map(\.id) == ["one-a"])
        let paired = try await f.call("remote_pair", ["host": .string(Self.host)])
        #expect(paired["isError"] == false)
        #expect(paired["structuredContent"]?["driver"] == "one-a")
        #expect(f.keys.load(Self.host)?.driver == "one-a")
        #expect(!logB.calls.contains { $0.hasPrefix("pair") })
    }

    @Test("Probing: none answers names every kind's ports; several answering says to pass driver, with an example")
    func detectWithNoneAndWithSeveral() async throws {
        let logA = FakeRemoteDriver.Log(), logB = FakeRemoteDriver.Log()
        let a = FakeRemoteDriver.driver(id: "some-a", name: "Alpha TV", log: logA)
        let b = FakeRemoteDriver.driver(id: "some-b", name: "Beta TV", log: logB)
        let f = try Self.setUp([a, b])

        logA.update { $0.answers = false }
        logB.update { $0.answers = false }
        #expect(await f.remotes.detect(Self.host).isEmpty)
        let status = try await f.call("remote_status", ["host": .string(Self.host)])
        #expect(status["isError"] == false)
        #expect(status["structuredContent"]?["reachable"] == false)
        let problem = try #require(status["structuredContent"]?["problem"]?.string)
        #expect(problem.contains(a.texts.noRemote) && problem.contains(b.texts.noRemote))
        let unpaired = try await f.call("remote_pair", ["host": .string(Self.host)])
        #expect(unpaired["isError"] == true)
        #expect(Self.text(unpaired).contains(a.texts.noRemote) && Self.text(unpaired).contains(b.texts.noRemote))
        #expect(Self.text(unpaired).contains("Example: "))

        logA.update { $0.answers = true }
        logB.update { $0.answers = true }
        for tool in ["remote_status", "remote_pair"] {
            let result = try await f.call(tool, ["host": .string(Self.host)])
            #expect(result["isError"] == true, "\(tool)")
            #expect(Self.text(result).contains("Alpha TV") && Self.text(result).contains("Beta TV"), "\(tool)")
            #expect(Self.text(result).contains("Example: \(tool)(host: \"\(Self.host)\", driver: \"some-a\")"), "\(tool)")
        }
        #expect(!(logA.calls + logB.calls).contains { $0.hasPrefix("pair") })
    }

    @Test("A probe that never answers is cut off at the probe's budget: the others still count, and it is let go")
    func probeIsBounded() async throws {
        let stuck = FakeRemoteDriver.Log()
        stuck.update { $0.probeHang = .seconds(5) }
        let remotes = TVRemotes(keys: MemoryRemoteKeyStore(), drivers: [
            FakeRemoteDriver.driver(id: "stuck-a", log: stuck), FakeRemoteDriver.driver(id: "stuck-b", log: .init()),
        ], probeTimeout: .milliseconds(200))
        let start = ContinuousClock.now
        #expect(await remotes.detect(Self.host).map(\.id) == ["stuck-b"])
        #expect(await remotes.unreachableReason(Self.host, driver: "stuck-a") == "it doesn't answer")
        #expect(start.duration(to: .now) < .seconds(4))
        #expect(stuck.calls.filter { $0 == "disconnect" }.count == 2)
    }

    // MARK: - A platform with two kinds of remote (D107)

    /// Two kinds for one platform, `second` yielding to `first`, and a third of another platform.
    private struct TwoKinds {
        let first = FakeRemoteDriver.Log(), second = FakeRemoteDriver.Log(), other = FakeRemoteDriver.Log()
        let remotes: TVRemotes

        init(memory: Duration = TVRemotes.answerMemory) {
            var second = FakeRemoteDriver.driver(id: "two-second", platforms: ["two_tv"], log: second)
            second.yieldsTo = ["two-first"]
            remotes = TVRemotes(keys: MemoryRemoteKeyStore(), drivers: [
                FakeRemoteDriver.driver(id: "two-other", platforms: ["other_tv"], log: other), second,
                FakeRemoteDriver.driver(id: "two-first", platforms: ["two_tv"], log: first),
            ], answerMemory: memory)
        }

        func kind(at host: String = host) async -> String? { await remotes.driver(forSession: "two_tv", at: host)?.id }
        var probes: [Int] { [first, second, other].map { $0.calls.filter { $0 == "probe" }.count } }
    }

    @Test("Only the platform's kinds are probed, once for everyone who asks meanwhile; one still yields to the other")
    func sessionProbesItsOwnKinds() async throws {
        let tv = TwoKinds()
        async let strip = tv.kind(), window = tv.kind(), agent = tv.kind()
        #expect(await [strip, window, agent] == ["two-first", "two-first", "two-first"])
        #expect(await tv.kind() == "two-first")
        #expect(tv.probes == [1, 1, 0])
        #expect(tv.other.calls.isEmpty)

        // Nobody answers: the platform's first in the registry's order, and that is remembered too.
        let silent = TwoKinds()
        for log in [silent.first, silent.second] { log.update { $0.answers = false } }
        #expect(await silent.kind() == "two-second")
        #expect(await silent.kind() == "two-second")
        #expect(silent.probes == [1, 1, 0])
    }

    @Test("What a probe found is asked again once it lapses, or the TV's record or key changed; another TV's change keeps it")
    func sessionAnswerIsForgotten() async throws {
        let short = TwoKinds(memory: .zero)
        _ = await short.kind()
        _ = await short.kind()
        #expect(short.probes == [2, 2, 0])

        let tv = TwoKinds()
        tv.first.update { $0.answers = false }
        #expect(await tv.kind() == "two-second")
        tv.first.update { $0.answers = true }
        try await tv.remotes.save("192.0.2.9", driver: "two-other")
        #expect(await tv.kind() == "two-second")
        #expect(tv.probes == [1, 1, 0])

        // Paired and forgotten: while something is stored it decides, and afterwards the TV is asked again.
        _ = try await tv.remotes.pair(Self.host, driver: "two-second", timeout: .seconds(5))
        #expect(await tv.kind() == "two-second")
        #expect(tv.probes == [1, 1, 0])
        try await tv.remotes.forget(Self.host)
        #expect(await tv.kind() == "two-first")
        #expect(tv.probes == [2, 2, 0])
    }

    // MARK: - Pairing with a code

    @Test("Code pairing: the TV shows a code, a second call finishes it; the code is in no result or journal entry")
    func codePairing() async throws {
        let log = FakeRemoteDriver.Log()
        let tv = FakeRemoteDriver.driver(id: "coded-ok", name: "Coded TV", pairing: .code, log: log)
        let f = try Self.setUp([tv])
        let shown = try await f.call("remote_pair", ["host": .string(Self.host)])
        #expect(shown["isError"] == false)
        #expect(shown["structuredContent"]?["outcome"] == "codeNeeded")
        #expect(Self.text(shown).hasPrefix("The Coded TV at \(Self.host) shows a code"))
        #expect(Self.text(shown).contains("remote_pair(host: \"\(Self.host)\", code: \""))

        // Between the two calls the TV isn't paired.
        let pressed = try await f.call("remote_press", ["host": .string(Self.host), "keys": ["OK"]])
        #expect(pressed["isError"] == true)

        let paired = try await f.call("remote_pair", ["host": .string(Self.host), "code": "1234"])
        #expect(paired["isError"] == false)
        #expect(paired["structuredContent"]?["outcome"] == "paired")
        #expect(log.calls.contains("pair 1234"))
        #expect(f.keys.load(Self.host)?.driver == "coded-ok")
        for result in [shown, paired] { #expect(!result.text.contains("1234")) }
        for row in try await f.store.agentActivity() {
            #expect(!row.summary.contains("1234"))
            #expect(!(row.error ?? "").contains("1234"))
        }
    }

    @Test("Cancelling a code pairing lets go of the TV: the code it showed finishes nothing")
    func cancelPairingLetsGo() async throws {
        let log = FakeRemoteDriver.Log()
        let f = try Self.setUp([FakeRemoteDriver.driver(id: "coded-cancel", pairing: .code, log: log)])
        #expect(try await f.remotes.pair(Self.host, timeout: .seconds(5))
                == .codeNeeded(RemoteInfo(driver: "coded-cancel", host: Self.host, model: nil, osVersion: nil)))
        await f.remotes.cancelPairing(Self.host)
        #expect(log.calls.contains("disconnect"))
        await #expect(throws: TVRemoteError.noPairingWaiting(host: Self.host)) {
            try await f.remotes.pair(Self.host, code: "1234", timeout: .seconds(5))
        }
        #expect(f.keys.load(Self.host) == nil)
    }

    @Test("A code finishes the pairing the kept remote started, whatever a stale credential's driver: Next names it")
    func codeFollowsTheKeptRemote() async throws {
        let lg = FakeRemoteDriver.driver(id: "dhcp-lg", log: .init())
        let atv = FakeRemoteDriver.driver(id: "dhcp-atv", pairing: .code, log: .init())
        // DHCP moved the address: an old TV's key is stored for it, another kind of TV answers there now.
        let f = try Self.setUp([lg, atv], credential: "dhcp-lg")
        let shown = try await f.call("remote_pair", ["host": .string(Self.host), "driver": "dhcp-atv"])
        #expect(shown["structuredContent"]?["outcome"] == "codeNeeded")
        #expect(Self.text(shown).contains(
            "remote_pair(host: \"\(Self.host)\", code: \"<the code on the TV>\", driver: \"dhcp-atv\")"))
        let paired = try await f.call("remote_pair", ["host": .string(Self.host), "code": "1234"])
        #expect(paired["isError"] == false)
        #expect(paired["structuredContent"]?["driver"] == "dhcp-atv")
        #expect(f.keys.load(Self.host)?.driver == "dhcp-atv")
    }

    @Test("A changed certificate drops only the pairing driver's own key")
    func certificateChangedDropsOnlyItsOwnKey() async throws {
        let log = FakeRemoteDriver.Log()
        log.update { $0.certificateChanged = true }
        let f = try Self.setUp([FakeRemoteDriver.driver(id: "cert-a", log: .init()),
                                FakeRemoteDriver.driver(id: "cert-b", log: log)], credential: "cert-a")
        await #expect(throws: TVRemoteError.certificateChanged(host: Self.host)) {
            try await f.remotes.pair(Self.host, driver: "cert-b", timeout: .seconds(5))
        }
        #expect(f.keys.load(Self.host)?.driver == "cert-a")
    }

    @Test("A wrong code ends the pairing: start again; the code isn't echoed")
    func wrongCode() async throws {
        let log = FakeRemoteDriver.Log()
        let f = try Self.setUp([FakeRemoteDriver.driver(id: "coded-wrong", pairing: .code, log: log)])
        _ = try await f.call("remote_pair", ["host": .string(Self.host)])
        let wrong = try await f.call("remote_pair", ["host": .string(Self.host), "code": "9999"])
        #expect(wrong["isError"] == true)
        #expect(!wrong.text.contains("9999"))
        #expect(Self.text(wrong).contains("Example: remote_pair(host: \"\(Self.host)\")"))
        #expect(f.keys.load(Self.host) == nil)
        // The pairing is over: the right code now has nothing to finish.
        let late = try await f.call("remote_pair", ["host": .string(Self.host), "code": "1234"])
        #expect(late["isError"] == true)
        #expect(Self.text(late).contains("waiting for a code"))
    }

    @Test("A code with nothing waiting for it: start again, no hang")
    func codeWithNothingWaiting() async throws {
        let log = FakeRemoteDriver.Log()
        let f = try Self.setUp([FakeRemoteDriver.driver(id: "coded-none", pairing: .code, log: log)])
        await #expect(throws: TVRemoteError.noPairingWaiting(host: Self.host)) {
            try await f.remotes.pair(Self.host, code: "1234", timeout: .seconds(5))
        }
        let result = try await f.call("remote_pair", ["host": .string(Self.host), "code": "1234"])
        #expect(result["isError"] == true)
        #expect(Self.text(result).contains("waiting for a code"))
        #expect(Self.text(result).contains("Example: remote_pair(host: \"\(Self.host)\")"))
        #expect(!result.text.contains("1234"))
    }

    @Test("A code for a driver that pairs with a prompt is refused before anything reaches it")
    func codeForAPromptDriverIsRefused() async throws {
        let log = FakeRemoteDriver.Log()
        let f = try Self.setUp([FakeRemoteDriver.driver(id: "prompted", name: "Prompted TV", log: log)])
        let result = try await f.call("remote_pair", ["host": .string(Self.host), "code": "1234"])
        #expect(result["isError"] == true)
        #expect(Self.text(result).contains("prompt"))
        #expect(Self.text(result).contains("Example: remote_pair(host: \"\(Self.host)\")"))
        #expect(!result.text.contains("1234"))
        #expect(log.calls.isEmpty)
    }

    // MARK: - What a driver can't do

    @Test("unsupported says what to use instead, with an example and no retry")
    func unsupportedSaysWhatInstead() async throws {
        let log = FakeRemoteDriver.Log()
        log.update { $0.noClose = true }
        let tv = FakeRemoteDriver.driver(id: "plain", capabilities: [.keys, .text, .apps], log: log)
        let f = try Self.setUp([tv], credential: "plain")
        let shot = try await f.call("remote_screenshot", ["host": .string(Self.host)])
        #expect(shot["isError"] == true)
        #expect(Self.text(shot).contains(FakeRemoteDriver.instead))
        #expect(Self.text(shot).contains("Example: "))
        #expect(!Self.text(shot).contains("then remote_screenshot"))
        let closed = try await f.call("remote_app", ["host": .string(Self.host), "action": "close", "appId": "com.x"])
        #expect(closed["isError"] == true)
        #expect(Self.text(closed).contains(FakeRemoteDriver.instead))
        #expect(Self.text(closed).contains("Example: "))
        #expect(!Self.text(closed).contains("then remote_app"))
    }

    @Test("A key this kind of remote lacks refuses the whole sequence before any key goes out")
    func unknownKeyForDriverRefusesTheSequence() async throws {
        let log = FakeRemoteDriver.Log()
        let tv = FakeRemoteDriver.driver(id: "nored", name: "Plain TV", keys: RemoteKey.allCases.filter { $0 != .red }, log: log)
        let f = try Self.setUp([tv], credential: "nored")
        let result = try await f.call("remote_press", ["host": .string(Self.host), "keys": ["DOWN", "RED"]])
        #expect(result["isError"] == true)
        #expect(Self.text(result).contains("RED"))
        #expect(Self.text(result).contains("UP, DOWN, LEFT, RIGHT, OK"))
        #expect(Self.text(result).contains("Example: remote_press("))
        #expect(!log.calls.contains { $0.hasPrefix("press") })

        // remote_status lists this remote's keys, not every key Beaver knows.
        let status = try await f.call("remote_status", ["host": .string(Self.host)])
        #expect(status["structuredContent"]?["keys"]?.array?.contains("RED") == false)
    }

    @Test("A sequence that has run past the limit since its first key stops, naming the keys sent")
    func sequenceStopsAt45Seconds() async throws {
        let log = FakeRemoteDriver.Log()
        log.update { $0.pressDelay = .milliseconds(300) }
        let f = try Self.setUp([FakeRemoteDriver.driver(id: "slow", log: log)], credential: "slow")
        // Past 100 ms plus the 1 s grace: 1.3 s have run when the fifth key is due.
        let result = try await RemoteTools.$sequenceLimit.withValue(.milliseconds(100)) {
            try await f.call("remote_press", ["host": .string(Self.host), "keys": .array(Array(repeating: "DOWN", count: 6)),
                                              "delayMs": 100])
        }
        #expect(result["isError"] == true)
        let sent = log.calls.filter { $0.hasPrefix("press") }.count
        #expect(sent >= 1 && sent < 6)
        #expect(Self.text(result).contains("Sent " + Array(repeating: "DOWN", count: sent).joined(separator: ", ") + "; DOWN wasn't sent"))
        #expect(Self.text(result).contains("Example: "))
    }

    @Test("A sequence planned exactly at the limit sends every key: getting ready isn't counted")
    func sequenceAtTheLimitSendsEveryKey() async throws {
        let log = FakeRemoteDriver.Log()
        let f = try Self.setUp([FakeRemoteDriver.driver(id: "on-time", log: log)], credential: "on-time")
        let result = try await RemoteTools.$sequenceLimit.withValue(.milliseconds(300)) {
            try await f.call("remote_press", ["host": .string(Self.host), "keys": ["DOWN", "DOWN", "DOWN", "DOWN"], "delayMs": 100])
        }
        #expect(result["isError"] == false)
        #expect(log.calls.filter { $0.hasPrefix("press") }.count == 4)
    }

    @Test("The logs to collect come out of the keys' time: slow keys stop sooner")
    func sequenceStopLeavesRoomForLogs() async throws {
        let log = FakeRemoteDriver.Log()
        log.update { $0.pressDelay = .milliseconds(200) }
        let f = try Self.setUp([FakeRemoteDriver.driver(id: "slow-logs", log: log)], credential: "slow-logs")
        // 3 s less 2.5 s of logs leaves 0.5 s (+1 s grace) for the keys: 1.6 s have run when the seventh is due.
        let result = try await RemoteTools.$sequenceLimit.withValue(.seconds(3)) {
            try await f.call("remote_press", ["host": .string(Self.host), "keys": .array(Array(repeating: "DOWN", count: 7)),
                                              "delayMs": 100, "collectLogsMs": 2500])
        }
        #expect(result["isError"] == true)
        #expect(log.calls.filter { $0.hasPrefix("press") }.count < 7)
    }

    // MARK: - Words

    @Test("Labels and error texts are the driver's; an unknown driver is just a TV; LG's texts are unchanged")
    func labelsAndTextsArePerDriver() async throws {
        let tv = FakeRemoteDriver.driver(id: "labelled", name: "Labelled TV", log: .init())
        _ = TVRemotes(keys: MemoryRemoteKeyStore(), drivers: [tv])
        #expect(RemoteInfo(driver: "labelled", host: Self.host, model: nil, osVersion: nil).label == "Labelled TV at \(Self.host)")
        #expect(RemoteInfo(driver: "labelled", host: Self.host, model: "X1", osVersion: nil).label == "X1 at \(Self.host)")
        #expect(RemoteInfo(driver: "nope", host: Self.host, model: nil, osVersion: nil).label == "TV at \(Self.host)")
        #expect(TVRemoteError.noRemote(host: Self.host, driver: "labelled").localizedDescription.contains(tv.texts.noRemote))
        #expect(TVRemoteError.notPaired(host: Self.host, driver: "labelled").localizedDescription.contains(tv.texts.pairHow))

        // The default driver is LG, and LG's words are what they were in 4.26.0.
        let h = "192.168.1.68"
        #expect(TVRemoteError.notPaired(host: h).localizedDescription
                == "Beaver isn't paired with the TV at \(h). Pair it once (a person accepts the prompt on the TV), then try again.")
        #expect(TVRemoteError.pairingTimedOut(host: h).localizedDescription
                == "Nobody accepted the pairing prompt on the TV at \(h) in time. Pair again, then choose Accept on the TV.")
        #expect(TVRemoteError.pairingDeclined(host: h).localizedDescription
                == "The TV at \(h) declined the pairing. Pair again, and choose Accept on the TV this time.")
        #expect(TVRemoteError.noRemote(host: h).localizedDescription.contains("LG Connect Apps"))
        #expect(RemoteDriver.named("lg")?.texts.pairingLine == "Accept the prompt on the TV…")
    }

    @Test("The strip shows for every driver's platform, and for nothing else")
    func stripShowsForEveryDriverPlatform() {
        for platform in RemoteDriver.all.flatMap(\.platforms) {
            #expect(RemoteStrip.isShown(enabled: true, isLive: true, platform: platform, host: "192.168.1.68"), "\(platform)")
        }
        #expect(RemoteStrip.isShown(enabled: true, isLive: true, platform: "lg_tv", host: "192.168.1.68"))
        for platform in ["android", "ios", "vidaa"] {
            #expect(!RemoteStrip.isShown(enabled: true, isLive: true, platform: platform, host: "192.168.1.68"), "\(platform)")
        }
        #expect(!RemoteStrip.isShown(enabled: true, isLive: true, platform: nil, host: "192.168.1.68"))
    }

    @Test("remote_status and remote_pair name the driver: structured driver, and \"<name> at <host>\"")
    func statusAndPairNameTheDriver() async throws {
        let f = try Self.setUp([FakeRemoteDriver.driver(id: "named", name: "Named TV", log: .init())], credential: "named")
        let status = try await f.call("remote_status", ["host": .string(Self.host)])
        #expect(status["structuredContent"]?["driver"] == "named")
        #expect(Self.text(status).hasPrefix("Named TV at \(Self.host): paired"))
        let paired = try await f.call("remote_pair", ["host": .string(Self.host)])
        #expect(paired["structuredContent"]?["driver"] == "named")
        #expect(paired["structuredContent"]?["outcome"] == "alreadyPaired")
        #expect(Self.text(paired).hasPrefix("Already paired with Named TV at \(Self.host)."))
    }
}

/// A scripted remote, in process: what a driver does is the test's `Log.Script`, and every call lands in `Log.calls`.
final class FakeRemoteDriver: RemoteConnection {
    /// What every remote of one fake driver shares: the script, and the calls made.
    final class Log: Sendable {
        struct Script: Sendable {
            /// Whether a probe finds this kind of remote at the host.
            var answers = true
            /// The code a `.code` TV shows.
            var code = "1234"
            /// A code that can't be one of this TV's: the driver says so by itself, and the pairing goes on waiting.
            var mistyped: String?
            var pressDelay: Duration = .zero
            /// The connection drops while a key is held.
            var losesReleases = false
            /// `close` is something this remote can't do.
            var noClose = false
            /// A key it has and can't act on now (an LG's INPUT with one input).
            var unsupportedKey: RemoteKey?
            /// The TV says it is off already.
            var isOff = false
            /// Asked whether it is on, it answers nothing (gone), or answers and doesn't say.
            var isGone = false, saysNothing = false
            /// How long that question takes.
            var askDelay: Duration = .zero
            /// Its own wake (`wakes`) turns it on.
            var wakeWorks = true
            /// What it says of a text it took: whether its field shows it (nil: this kind never says).
            var typeSays: Bool?
            /// How many wakes it drops first (a box still going to sleep).
            var wakesDropped = 0
            /// It takes a wake and never answers it.
            var wakeLost = false
            /// A probe stuck this long, deaf to cancellation (an `NWConnection` left waiting).
            var probeHang: Duration?
            /// Every pairing meets a certificate other than the one stored.
            var certificateChanged = false
            /// No keyboard is open on the TV.
            var refusesText = false
            /// The TV takes a field's whole text only, and Beaver can't see the field.
            var wholeTextOnly = false
            /// The TV refuses a text with this in it (ADB and anything but ASCII).
            var refusedCharacter: Character?
            /// Adding this goes out and is lost: the TV never confirms it.
            var lostText: String?
        }
        private struct State { var script = Script(); var calls: [String] = []; var field = ""; var texts: [String] = [] }
        private let state = Mutex(State())

        init() {}

        var calls: [String] { state.withLock { $0.calls } }
        var script: Script { state.withLock { $0.script } }
        func record(_ call: String) { state.withLock { $0.calls.append(call) } }
        /// The focused field's text, and what it was made of: "+added", "-erased", "=whole".
        var field: String { state.withLock { $0.field } }
        var texts: [String] { state.withLock { $0.texts } }
        func edit(_ step: String, _ change: (inout String) -> Void) { state.withLock { $0.texts.append(step); change(&$0.field) } }
        func update(_ change: (inout Script) -> Void) { state.withLock { change(&$0.script) } }
    }

    static let instead = "Ask the user what the TV shows"

    let capabilities: Set<RemoteCapability>
    let keys: [RemoteKey]
    private let id: String
    private let name: String
    private let pairing: RemoteDriver.Pairing
    private let host: String
    private let store: any RemoteKeyStore
    private let log: Log
    /// A code is showing on the TV, waiting for the second `pair`.
    private let waiting = Mutex(false)

    private init(id: String, name: String, pairing: RemoteDriver.Pairing, capabilities: Set<RemoteCapability>,
                 keys: [RemoteKey], host: String, store: any RemoteKeyStore, log: Log) {
        self.id = id
        self.name = name
        self.pairing = pairing
        self.capabilities = capabilities
        self.keys = keys
        self.host = host
        self.store = store
        self.log = log
    }

    static func driver(id: String, name: String = "Fake TV", platforms: Set<String> = [],
                       pairing: RemoteDriver.Pairing = .prompt,
                       capabilities: Set<RemoteCapability> = Set(RemoteCapability.allCases),
                       keys: [RemoteKey] = RemoteKey.allCases, hasEnter: Bool = true, wakes: Bool = false,
                       quietCheckConnects: Bool = false, log: Log) -> RemoteDriver {
        RemoteDriver(
            id: id, name: name, platforms: platforms, pairing: pairing, capabilities: capabilities, keys: keys, hasEnter: hasEnter,
            hasOwnWake: wakes, quietCheckConnects: quietCheckConnects,
            texts: .init(noRemote: "nothing answers like a \(name)'s remote on port 9\(id.count)", check: "",
                         pairHow: "a person says yes on the \(name)", accept: "choose Yes on the \(name)",
                         pairingLine: "Say yes on the \(name)…"),
            make: { host, store, _ in
                log.record("make")
                return FakeRemoteDriver(id: id, name: name, pairing: pairing, capabilities: capabilities, keys: keys,
                                        host: host, store: store, log: log)
            })
    }

    // MARK: RemoteConnection

    func beginHold() async { log.record("hold") }

    func probe() async -> TVRemoteError? {
        log.record("probe")
        if let hang = log.script.probeHang { await Task.detached { try? await Task.sleep(for: hang) }.value }
        return log.script.answers ? nil : .noRemote(host: host, driver: id)
    }

    func pair(code: String?, until deadline: ContinuousClock.Instant) async throws -> PairStep {
        log.record(code.map { "pair \($0)" } ?? "pair")
        if log.script.certificateChanged { throw TVRemoteError.certificateChanged(host: host) }
        let credential = store.load(host)
        if credential != nil { log.record("pair saw a key") }
        switch (pairing, code) {
        case (.code, nil):
            if credential != nil { return .paired(already: true) }
            waiting.withLock { $0 = true }
            return .codeShown
        case (.code, let code?):
            if code == log.script.mistyped, waiting.withLock({ $0 }) { throw TVRemoteError.codeMistyped(host: host) }
            guard waiting.withLock({ w in defer { w = false }; return w }) else { throw TVRemoteError.noPairingWaiting(host: host) }
            guard code == log.script.code else { throw TVRemoteError.wrongCode(host: host) }
        case (.prompt, _):
            if credential != nil { return .paired(already: true) }
        }
        store.save(RemoteCredential(driver: id, clientKey: "K-\(id)"), for: host)
        return .paired(already: false)
    }

    // MARK: TVRemote

    func press(_ key: RemoteKey) async throws {
        guard store.load(host) != nil else { throw TVRemoteError.notPaired(host: host, driver: id) }
        let delay = log.script.pressDelay
        if delay > .zero { try await Task.sleep(for: delay) }
        if key == log.script.unsupportedKey { throw TVRemoteError.unsupported(what: "The \(name) can't do \(key.rawValue) now", instead: Self.instead) }
        log.record("press \(key.rawValue)")
    }

    /// Through the drivers' own `KeyHold`: "down OK", "up OK".
    func longPress(_ key: RemoteKey, for time: Duration) async throws -> LongPress {
        guard store.load(host) != nil else { throw TVRemoteError.notPaired(host: host, driver: id) }
        let connecting = log.script.pressDelay
        if connecting > .zero { try await Task.sleep(for: connecting) }
        return try await KeyHold.run("the \(key.rawValue) key", for: time) { [log] in
            log.record("down \(key.rawValue)")
        } up: { [log] in
            if log.script.losesReleases { throw TVRemoteError.unreachable(host: "", reason: "gone") }
            log.record("up \(key.rawValue)")
        }
    }

    @discardableResult
    func type(_ text: String, replace: Bool) async throws -> Bool? {
        try await edit(allowed: replace)
        if let bad = log.script.refusedCharacter, text.contains(bad) { throw TVRemoteError.refused(what: "the text", text: "ASCII only") }
        log.record("type")
        if text == log.script.lostText { throw TVRemoteError.unconfirmed(what: "the text") }
        log.edit((replace ? "=" : "+") + text) { $0 = replace ? text : $0 + text }
        return log.script.typeSays
    }

    func erase(_ count: Int) async throws {
        try await edit(allowed: false)
        log.record("erase")
        log.edit("-\(count)") { $0 = String($0.dropLast(count)) }
    }

    private func edit(allowed whole: Bool) async throws {
        let script = log.script
        if script.pressDelay > .zero { try await Task.sleep(for: script.pressDelay) }
        if script.refusesText { throw TVRemoteError.refused(what: "the text", text: "no keyboard is open on the TV") }
        if script.wholeTextOnly, !whole { throw TVRemoteError.unsupported(what: "Only the whole text", instead: Self.instead) }
    }
    func enter() async throws { log.record("enter") }
    func foregroundApp() async throws -> String? { nil }
    func apps() async throws -> [RemoteApp] { [] }
    @discardableResult
    func launch(_ appId: String) async throws -> LaunchSeen? {
        log.record("launch")
        return nil
    }

    func close(_ appId: String) async throws {
        if log.script.noClose { throw TVRemoteError.unsupported(what: "The \(name)'s remote can't close an app", instead: Self.instead) }
        log.record("close")
    }

    func screenshot() async throws -> RemoteImage {
        guard capabilities.contains(.screenshot) else {
            throw TVRemoteError.unsupported(what: "The \(name)'s remote has no screenshot", instead: Self.instead)
        }
        return RemoteImage(data: Data([1]), mimeType: "image/jpeg", width: 1, height: 1)
    }

    func powerOff() async throws -> Bool {
        if log.script.isOff { return false }
        log.record("power off")
        return true
    }

    func isOn(by deadline: ContinuousClock.Instant) async throws -> Bool? {
        log.record("is it on")
        let script = log.script
        if script.askDelay > .zero { try await Task.sleep(for: script.askDelay) }
        if script.isGone { throw TVRemoteError.unreachable(host: host, reason: "it doesn't answer") }
        return script.saysNothing ? nil : !script.isOff
    }

    func wake() async throws -> Bool {
        log.record("wake")
        if log.script.wakeLost { throw TVRemoteError.unconfirmed(what: "power on") }
        log.update {
            if $0.wakesDropped > 0 { $0.wakesDropped -= 1 } else if $0.wakeWorks { $0.isOff = false }
        }
        return true
    }

    func info() async throws -> RemoteInfo { RemoteInfo(driver: id, host: host, model: nil, osVersion: "FakeOS 1") }

    func disconnect() async { log.record("disconnect") }
}
