import Testing
import Foundation
import Synchronization
@testable import BeaverCore

/// D106: a tvOS simulator on this Mac is an Apple TV whose address is its UDID. Which simulator an app runs in and
/// where its remote listens come from the process table, played here by a table of a few rows; the remote itself
/// talks to the fake Apple TV (`AppleTVRemoteTests`). No simulator is booted and nothing is browsed.
@Suite("tvOS simulator remote (D106)")
struct SimulatorRemoteTests {
    private static let living = "0e1f2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b"
    private static let other = "9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d"
    private static let phone = "11111111-2222-4333-8444-555555555555"
    private static let beaver: UInt16 = 9080

    // MARK: - The process table

    /// This Mac, as far as `Simulators` reads it.
    private struct Mac {
        var processes: [Simulators.Process] = [.init(pid: 1, parent: 0, name: "launchd")]
        var arguments: [Int32: [String]] = [:]
        var sockets: [Int32: [Simulators.Socket]] = [:]
        var devices: [String: String] = [:]
        var names: [String: String] = [:]

        /// A booted simulator: its `launchd_sim`, and its `rapportd` listening on `ports`.
        mutating func boot(_ udid: String, named name: String, runtime: String, launchd: Int32, rapportd ports: [UInt16]) {
            let folder = "/Users/tester/Library/Developer/CoreSimulator/Devices/\(udid.uppercased())"
            processes.append(.init(pid: launchd, parent: 1, name: "launchd_sim"))
            arguments[launchd] = ["launchd_sim", folder + "/data/var/run/launchd_bootstrap.plist"]
            devices[folder] = runtime
            names[folder] = name
            processes.append(.init(pid: launchd + 1, parent: launchd, name: "rapportd"))
            sockets[launchd + 1] = ports.map { .init(local: $0, listening: true) }
        }

        mutating func run(_ name: String, pid: Int32, under parent: Int32, sockets held: [Simulators.Socket] = []) {
            processes.append(.init(pid: pid, parent: parent, name: name))
            sockets[pid] = held
        }

        var table: Simulators.Table {
            Simulators.Table(processes: { [processes] in processes }, arguments: { [arguments] in arguments[$0] ?? [] },
                             sockets: { [sockets] in sockets[$0] ?? [] },
                             device: { [devices, names] in (names[$0], devices[$0]) })
        }
    }

    /// Two tvOS simulators and an iPhone one, as when other work has its own booted.
    private static func mac() -> Mac {
        var mac = Mac()
        // The same port twice: IPv4 and IPv6.
        mac.boot(living, named: "Living Room", runtime: "com.apple.CoreSimulator.SimRuntime.tvOS-27-0", launchd: 100,
                 rapportd: [59750, 59750])
        mac.boot(other, named: "Someone else's", runtime: "com.apple.CoreSimulator.SimRuntime.tvOS-26-5", launchd: 200,
                 rapportd: [60547, 60547])
        mac.boot(phone, named: "iPhone 17", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", launchd: 300, rapportd: [61000])
        return mac
    }

    @Test("A connection is tied to the simulator whose process holds it: by its port and Beaver's, through a helper process too")
    func ownerOfAConnection() {
        var mac = Self.mac()
        mac.run("MyTVApp", pid: 110, under: 100, sockets: [.init(local: 50001, remote: Self.beaver)])
        mac.run("OtherTVApp", pid: 210, under: 200, sockets: [.init(local: 50002, remote: Self.beaver)])
        // A helper started by the app, and a socket of the app's that goes somewhere else.
        mac.run("Helper", pid: 111, under: 110, sockets: [.init(local: 50003, remote: Self.beaver), .init(local: 50009, remote: 443)])
        // Not a simulator's: a browser, and a proxy the third app talks through.
        mac.run("Browser", pid: 400, under: 1, sockets: [.init(local: 50004, remote: Self.beaver)])
        mac.run("Proxy", pid: 401, under: 1, sockets: [.init(local: 50005, remote: Self.beaver)])
        let table = mac.table
        func owner(_ port: UInt16, _ server: UInt16 = Self.beaver) -> String? {
            Simulators.owner(ofPort: port, connectedTo: server, in: table)?.udid
        }
        #expect(owner(50001) == Self.living)
        #expect(owner(50002) == Self.other)
        #expect(owner(50003) == Self.living)
        #expect(owner(50004) == nil)
        #expect(owner(50005) == nil)
        // The port alone isn't the connection: it has to end at Beaver, and a listening socket isn't one.
        #expect(owner(50009) == nil)
        #expect(owner(50001, 9999) == nil)
        #expect(owner(59750, 0) == nil)
        #expect(Simulators.owner(ofPort: 50001, connectedTo: Self.beaver, in: table)?.name == "Living Room")
    }

    @Test("A session's host: its tvOS simulator's UDID; this Mac's address for an iPhone simulator, a browser or a proxy; a TV's address untouched")
    func hostOfASession() {
        var mac = Self.mac()
        mac.run("MyTVApp", pid: 110, under: 100, sockets: [.init(local: 50001, remote: Self.beaver)])
        mac.run("MyPhoneApp", pid: 310, under: 300, sockets: [.init(local: 50006, remote: Self.beaver)])
        mac.run("Browser", pid: 400, under: 1, sockets: [.init(local: 50004, remote: Self.beaver)])
        let table = mac.table
        func host(_ peer: String, _ port: UInt16?) -> String { Simulators.host(ofPeer: peer, port: port, server: Self.beaver, in: table) }
        #expect(host("127.0.0.1", 50001) == Self.living)
        #expect(host("::1", 50001) == Self.living)
        #expect(host("127.0.0.1", 50006) == "127.0.0.1")
        #expect(host("127.0.0.1", 50004) == "127.0.0.1")
        #expect(host("127.0.0.1", nil) == "127.0.0.1")

        // A device elsewhere is never looked up: the same port number there means nothing here.
        let reads = Mutex(0)
        var counted = table
        counted.processes = { reads.withLock { $0 += 1 }; return table.processes() }
        #expect(Simulators.host(ofPeer: "192.0.2.80", port: 50001, server: Self.beaver, in: counted) == "192.0.2.80")
        #expect(reads.withLock { $0 } == 0)
    }

    @Test("A simulator's remote: its own rapportd's one port, at loopback; not booted, not tvOS, not listening yet and two ports each say so")
    func companionOfASimulator() throws {
        var mac = Self.mac()
        let service = try Simulators.companion(Self.living, in: mac.table)
        #expect(service == AppleTVRemote.Service(port: 59750, model: "Living Room (tvOS simulator)", name: "Living Room",
                                                 flags: nil, address: "127.0.0.1"))
        #expect(try Simulators.companion(Self.other, in: mac.table).port == 60547)

        func problem(_ udid: String) -> String {
            do { _ = try Simulators.companion(udid, in: mac.table); return "" } catch { return error.localizedDescription }
        }
        let gone = "abcdefab-0000-4000-8000-000000000000"
        #expect(problem(gone).contains("Can't reach the tvOS simulator \(gone) (no simulator with that UDID is booted on this Mac)"))
        #expect(problem(gone).contains("xcrun simctl list devices booted") && !problem(gone).contains("network"))
        #expect(problem(Self.phone).contains("isn't a tvOS simulator"))

        let booting = "22222222-3333-4444-8555-666666666666", twice = "33333333-4444-4555-8666-777777777777"
        mac.boot(booting, named: "Booting", runtime: "com.apple.CoreSimulator.SimRuntime.tvOS-27-0", launchd: 500, rapportd: [])
        mac.boot(twice, named: "Two ports", runtime: "com.apple.CoreSimulator.SimRuntime.tvOS-27-0", launchd: 600, rapportd: [1, 2])
        #expect(problem(booting).contains("isn't listening yet"))
        #expect(problem(twice).contains("listens on 2 ports"))
    }

    @Test("A launchd_sim whose argument names no device folder is no simulator Beaver can name")
    func unreadableSimulatorsAreSkipped() {
        var mac = Self.mac()
        mac.run("launchd_sim", pid: 700, under: 1)
        mac.arguments[700] = ["launchd_sim", "/somewhere/else/launchd_bootstrap.plist"]
        mac.run("launchd_sim", pid: 800, under: 1)
        let booted = Simulators.booted(among: mac.processes, mac.table)
        #expect(booted.map(\.udid) == [Self.living, Self.other, Self.phone])
        #expect(booted.map(\.isTV) == [true, true, false])
    }

    @Test("This Mac's real table: this process, its arguments, and both ends of a TCP connection it holds; no simulator owns it")
    func theRealTable() throws {
        func loopback(_ port: UInt16) -> sockaddr_in {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
            return address
        }
        func port(of socket: Int32) -> UInt16 {
            var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) } }
            return UInt16(bigEndian: address.sin_port)
        }
        func with(_ address: sockaddr_in, _ call: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
            var address = address
            return withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { call($0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        }
        let listener = socket(AF_INET, SOCK_STREAM, 0), client = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener); close(client) }
        try #require(with(loopback(0)) { bind(listener, $0, $1) } == 0 && listen(listener, 1) == 0)
        let listening = port(of: listener)
        try #require(with(loopback(listening)) { connect(client, $0, $1) } == 0)
        let connected = port(of: client)

        let table = Simulators.Table.live, me = getpid()
        #expect(table.processes().contains { $0.pid == me && $0.parent > 0 && !$0.name.isEmpty })
        #expect(!table.arguments(me).isEmpty)
        let sockets = table.sockets(me)
        #expect(sockets.contains(Simulators.Socket(local: listening, remote: 0, listening: true)))
        #expect(sockets.contains(Simulators.Socket(local: connected, remote: listening, listening: false)))
        #expect(Simulators.owner(ofPort: connected, connectedTo: listening) == nil)
        #expect(Simulators.host(ofPeer: "127.0.0.1", port: connected, server: listening) == "127.0.0.1")
    }

    // MARK: - The address

    @Test("A UDID is a simulator's address in either case; nothing else is. The strip shows for it, not for this Mac's own address")
    func aUDIDIsAnAddress() {
        #expect(RemoteHost.simulatorUDID(Self.living) == Self.living)
        #expect(RemoteHost.normalize(Self.living.uppercased()).flatMap(RemoteHost.simulatorUDID) == Self.living)
        for host in ["192.168.1.80", "living-room.local", "localhost", "fd00::1", "0e1f2a3b4c5d4e6f8a9b0c1d2e3f4a5b", Self.living + "0"] {
            #expect(RemoteHost.simulatorUDID(host) == nil, "\(host)")
        }
        #expect(!RemoteHost.isThisMac(Self.living))
        #expect(RemoteStrip.isShown(enabled: true, isLive: true, platform: "tvOS", host: Self.living))
        #expect(!RemoteStrip.isShown(enabled: true, isLive: true, platform: "tvOS", host: "127.0.0.1"))
        #expect(RemoteDriver.all.filter(\.drivesSimulators).map(\.id) == ["appletv"])
    }

    @Test("The real lookup never browses for this Mac: its own address is refused with the UDID way, and a UDID that isn't booted says so")
    func findOnThisMac() async throws {
        for host in ["127.0.0.1", "localhost", "::1"] {
            let error = await Self.error { _ = try await AppleTVRemote.find(host, .seconds(1)) }
            guard case .unsupported(let what, let instead)? = error as? TVRemoteError else { Issue.record("\(host): \(String(describing: error))"); continue }
            #expect(what.contains(host) && what.contains("tvOS simulator"))
            #expect(instead.contains("UDID") && instead.contains("xcrun simctl list devices booted"))
        }
        // The real process table: no simulator has a UDID made up here.
        let nobody = UUID().uuidString.lowercased()
        let error = await Self.error { _ = try await AppleTVRemote.find(nobody, .seconds(1)) }
        #expect(error as? TVRemoteError == .unreachable(host: nobody, reason: "no simulator with that UDID is booted on this Mac"))
        let remote = AppleTVRemote(host: nobody, keys: MemoryRemoteKeyStore(), timing: AppleTVSetup.timing())
        #expect(await remote.probe() == .unreachable(host: nobody, reason: "no simulator with that UDID is booted on this Mac"))

        // Through the tool: what to pass instead, and no advice to check that a TV is on.
        let store = try LogStore(source: .inMemory)
        let ui = FakeUI(), device = FakeDevice()
        let remotes = TVRemotes(keys: MemoryRemoteKeyStore(), drivers: [.appleTV()])
        let f = Fixture(store: store, ui: ui, device: device, server: MCPServer(
            tools: BeaverTools.all, context: makeContext(store, fakeUI: ui, device: device, remotes: remotes),
            journal: AgentJournal(store: store)))
        let status = try await f.call("remote_status", ["host": "127.0.0.1"])
        #expect(status["structuredContent"]?["reachable"] == false)
        #expect(status.text.contains("Next: for a tvOS simulator pass its UDID as host") && !status.text.contains("ask the user"), "\(status.text)")
    }

    // MARK: - Which driver

    @Test("A UDID is the Apple TV driver's, whatever the platform or a probe would say; no other driver is asked, and naming one is refused")
    func whichDriver() async throws {
        let asked = Mutex<[String]>([])
        let lg = RemoteDriver.lg(urls: { host in asked.withLock { $0.append(host) }; return [] })
        let appleTV = RemoteDriver.appleTV(resolve: { host, _ in
            throw TVRemoteError.unreachable(host: host, reason: "no simulator with that UDID is booted on this Mac")
        })
        let keys = MemoryRemoteKeyStore()
        let remotes = TVRemotes(keys: keys, drivers: [lg, appleTV], probeTimeout: .seconds(1))
        #expect(try await remotes.driver(for: Self.living, platform: nil, explicit: nil)?.id == "appletv")
        #expect(try await remotes.driver(for: Self.living, platform: "lg_tv", explicit: nil)?.id == "appletv")
        #expect(try await remotes.driver(for: Self.living, platform: nil, explicit: "appletv")?.id == "appletv")
        #expect(try await remotes.resolve(Self.living, nil).id == "appletv")
        #expect(await remotes.detect(Self.living).isEmpty)
        #expect(await remotes.unreachableReason(Self.living) == "no simulator with that UDID is booted on this Mac")

        for error in [await Self.error { _ = try await remotes.driver(for: Self.living, platform: nil, explicit: "lg") },
                      await Self.error { _ = try await remotes.resolve(Self.living, "lg") },
                      await Self.error { _ = try await remotes.pair(Self.living, driver: "lg", timeout: .seconds(1)) }] {
            guard case .unsupported(let what, let instead)? = error as? TVRemoteError else { Issue.record("\(String(describing: error))"); continue }
            #expect(what.contains("simulator's UDID") && what.contains("LG TV"))
            #expect(instead.contains("leave driver out"))
        }
        // An address is still everyone's to probe.
        #expect(try await remotes.driver(for: "192.0.2.5", platform: "lg_tv", explicit: nil)?.id == "lg")
        #expect(asked.withLock { $0 }.isEmpty)
    }

    // MARK: - The remote

    @Test("The remote connects where the lookup says, not to the UDID; what a simulator can't do names simctl, the refused app list included")
    func theRemoteOfASimulator() async throws {
        let tv = try await FakeAppleTV.start()
        defer { tv.stop() }
        let keys = MemoryRemoteKeyStore()
        keys.save(tv.pairedCredential(), for: Self.living)
        let remote = AppleTVRemote(host: Self.living, keys: keys, resolve: Self.resolve(tv), timing: AppleTVSetup.timing(),
                                   requestTimeout: .seconds(30))
        try await remote.press(.ok)
        #expect(tv.received.filter { $0.name == "_hidC" }.map { $0.content["_hidC"]?.int } == [6, 6])
        #expect(try await remote.info() == RemoteInfo(driver: "appletv", host: Self.living, model: "Living Room (tvOS simulator)",
                                                      osVersion: "26.5.0"))

        let close = Self.text(await Self.error { try await remote.close("com.example.beaver") })
        #expect(close.contains("`xcrun simctl terminate \(Self.living) com.example.beaver`") && !close.contains("devicectl"))
        let shot = Self.text(await Self.error { _ = try await remote.screenshot() })
        #expect(shot.contains("`xcrun simctl io \(Self.living) screenshot <file>`") && !shot.contains("devicectl"))

        // What a tvOS 27 simulator answers the app list with.
        tv.update { $0.errors["FetchLaunchableApplicationsEvent"] = ["_ec": -6714] }
        let apps = await Self.error { _ = try await remote.apps() }
        guard case .unsupported(_, let instead)? = apps as? TVRemoteError else { Issue.record("\(String(describing: apps))"); return }
        #expect(instead.contains("`xcrun simctl listapps \(Self.living)`"))
        // A TV that refuses its list is still a refusal: it may list them the next time.
        let real = AppleTVRemote(host: "127.0.0.1", keys: Self.paired(tv, "127.0.0.1"), resolve: Self.resolve(tv),
                                 timing: AppleTVSetup.timing(), requestTimeout: .seconds(30))
        let refused = await Self.error { _ = try await real.apps() }
        guard case .refused? = refused as? TVRemoteError else { Issue.record("\(String(describing: refused))"); return }
        await remote.disconnect()
        await real.disconnect()
    }

    // MARK: - Through the tools

    private struct Fixture {
        let store: LogStore
        let ui: FakeUI
        let device: FakeDevice
        let server: MCPServer

        func call(_ tool: String, _ arguments: JSON = [:]) async throws -> JSON {
            let body = JSON.object(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                    "params": ["name": .string(tool), "arguments": arguments]]).data()
            let data = try #require(await server.handle(body, client: "claude-code/2.1", protocolVersion: "2025-06-18"))
            return try #require(try JSON.parse(data)["result"])
        }

        /// A live tvOS app's session whose remote answers at `host`; its deviceId.
        func liveApp(host: String) async throws -> JSON {
            let s = try await store.createSession(source: .live)
            try await store.setSessionDeviceInfo(id: s.id, appName: "Alpha", appVersion: "1.0", deviceModel: nil,
                                                 platform: "tvOS", osVersion: "27.0", appPackage: "com.example.beaver")
            ui.update { $0.liveSessionIds.append(s.id) }
            device.hosts[s.id] = host
            return .string(String(s.id))
        }
    }

    /// Every tool, the real drivers but for the Apple TV's lookup: `living` is the fake, any other UDID isn't booted.
    private static func setUp(_ tv: FakeAppleTV, keys: MemoryRemoteKeyStore = MemoryRemoteKeyStore()) throws -> Fixture {
        let store = try LogStore(source: .inMemory)
        let ui = FakeUI(), device = FakeDevice()
        let remotes = TVRemotes(keys: keys, screenshots: FileManager.default.temporaryDirectory
            .appendingPathComponent("simulator-\(UUID().uuidString)"),
            drivers: [.lg(urls: { _ in [] }), .appleTV(resolve: resolve(tv), requestTimeout: .seconds(30))], readyTimeout: .seconds(30))
        let server = MCPServer(tools: BeaverTools.all, context: makeContext(store, fakeUI: ui, device: device, remotes: remotes),
                               journal: AgentJournal(store: store))
        return Fixture(store: store, ui: ui, device: device, server: server)
    }

    @Test("An app in a simulator is driven by its deviceId: the code's result says where to read it, then status, keys and a launch name the simulator")
    func throughTheTools() async throws {
        let tv = try await FakeAppleTV.start()
        defer { tv.stop() }
        let f = try Self.setUp(tv)
        // What `AppEnvironment.host(of:)` answers for an app in the simulator.
        let app = try await f.liveApp(host: Self.living)

        let unpaired = try await f.call("remote_status", ["deviceId": app])
        #expect(unpaired["structuredContent"]?["host"] == .string(Self.living))
        #expect(unpaired["structuredContent"]?["paired"] == false && unpaired["structuredContent"]?["reachable"] == true)
        #expect(Self.text(unpaired).contains("xcrun simctl io \(Self.living) screenshot <file>"), "\(Self.text(unpaired))")

        let shown = try await f.call("remote_pair", ["deviceId": app])
        #expect(shown["isError"] == false, "\(Self.text(shown))")
        #expect(shown["structuredContent"]?["outcome"] == "codeNeeded")
        #expect(Self.text(shown).contains("on the simulator's screen"))
        #expect(shown.text.contains("xcrun simctl io \(Self.living) screenshot <file>"))
        let paired = try await f.call("remote_pair", ["deviceId": app, "code": "0427"])
        #expect(paired["isError"] == false, "\(Self.text(paired))")
        #expect(Self.text(paired).contains("Living Room (tvOS simulator) at \(Self.living)"))

        tv.update { $0.errors["FetchLaunchableApplicationsEvent"] = ["_ec": -6714] }
        let status = try await f.call("remote_status", ["host": .string(Self.living.uppercased()), "apps": true])
        #expect(status["isError"] == false, "\(Self.text(status))")
        #expect(status["structuredContent"]?["driver"] == "appletv")
        #expect(status.text.contains("xcrun simctl listapps \(Self.living)"))
        // By its UDID the call still knows the app's session.
        #expect(status["structuredContent"]?["sessionId"] != nil)

        let pressed = try await f.call("remote_press", ["keys": ["DOWN", "OK"], "delayMs": 100])
        #expect(pressed["isError"] == false, "\(Self.text(pressed))")
        #expect(pressed["structuredContent"]?["host"] == .string(Self.living))
        #expect(tv.received.filter { $0.name == "_hidC" }.suffix(4).map { $0.content["_hidC"]?.int } == [2, 2, 6, 6])
        let launched = try await f.call("remote_app", ["action": "launch"])
        #expect(launched["isError"] == false, "\(Self.text(launched))")
        #expect(tv.received.last?.content == ["_bundleID": "com.example.beaver"])
        let closed = try await f.call("remote_app", ["action": "close"])
        #expect(closed["isError"] == true && Self.text(closed).contains("xcrun simctl terminate \(Self.living) com.example.beaver"))
        let shot = try await f.call("remote_screenshot")
        #expect(shot["isError"] == true && Self.text(shot).contains("xcrun simctl io \(Self.living) screenshot"))

        let listed = try await f.call("remote_status")
        #expect(Self.text(listed).contains("\(Self.living) — ") && Self.text(listed).contains("answers, paired"), "\(Self.text(listed))")
    }

    @Test("An app on this Mac that no simulator's process connects for: every tool says to pass the UDID, and nothing is guessed or sent")
    func anAppBeaverCantTie() async throws {
        let tv = try await FakeAppleTV.start()
        defer { tv.stop() }
        let f = try Self.setUp(tv, keys: Self.paired(tv, Self.living))
        let app = try await f.liveApp(host: "127.0.0.1")
        let calls: [(String, JSON)] = [
            ("remote_status", ["deviceId": app]), ("remote_pair", [:]), ("remote_press", ["keys": ["ok"]]),
            ("remote_type", ["text": "x"]), ("remote_app", ["action": "launch"]), ("remote_screenshot", [:]), ("remote_power", ["action": "off"]),
        ]
        for (tool, arguments) in calls {
            let result = try await f.call(tool, arguments)
            #expect(result["isError"] == true, "\(tool)")
            #expect(Self.text(result).contains("runs on this Mac, and Beaver can't tell in which simulator"), "\(tool): \(Self.text(result))")
            #expect(Self.text(result).contains("\(tool)(host: \"<the simulator's UDID>\""), "\(tool)")
        }
        #expect(tv.connectionCount == 0)
        // The list asks the paired simulator itself whether it is on (D113), and nothing more.
        let listed = try await f.call("remote_status")
        #expect(Self.text(listed).contains("127.0.0.1 — ") && Self.text(listed).contains("pass the simulator's UDID as host"), "\(Self.text(listed))")
        #expect(!tv.received.contains { ["_hidC", "_launchApp"].contains($0.name) })
    }

    @Test("A simulator that isn't booted: remote_status says so and how to boot it, with no word about the network; another driver for a UDID is refused")
    func aSimulatorThatIsNotBooted() async throws {
        let tv = try await FakeAppleTV.start()
        defer { tv.stop() }
        let f = try Self.setUp(tv)
        let status = try await f.call("remote_status", ["host": .string(Self.other)])
        #expect(status["structuredContent"]?["reachable"] == false)
        #expect(status["structuredContent"]?["driver"] == "appletv")
        #expect(Self.text(status).contains("Can't reach the tvOS simulator \(Self.other) (no simulator with that UDID is booted on this Mac)"))
        #expect(status.text.contains("xcrun simctl boot \(Self.other)") && !status.text.contains("network"), "\(status.text)")

        let wrong = try await f.call("remote_pair", ["host": .string(Self.living), "driver": "lg"])
        #expect(wrong["isError"] == true && Self.text(wrong).contains("a simulator has no LG TV remote"), "\(Self.text(wrong))")
        #expect(tv.connectionCount == 0)
    }

    // MARK: - Helpers

    /// Stands in for `Simulators.companion`: `living` is the fake TV at loopback; any other UDID isn't booted.
    private static func resolve(_ tv: FakeAppleTV) -> AppleTVRemote.Resolve {
        { [port = tv.port] host, _ in
            guard host == living || host == "127.0.0.1" else {
                throw TVRemoteError.unreachable(host: host, reason: "no simulator with that UDID is booted on this Mac")
            }
            return AppleTVRemote.Service(port: port, model: "Living Room (tvOS simulator)", name: "Living Room", flags: nil,
                                         address: "127.0.0.1")
        }
    }

    private static func paired(_ tv: FakeAppleTV, _ host: String) -> MemoryRemoteKeyStore {
        let keys = MemoryRemoteKeyStore()
        keys.save(tv.pairedCredential(), for: host)
        return keys
    }

    private static func error(_ body: @Sendable () async throws -> Void) async -> (any Error)? {
        do { try await body(); return nil } catch { return error }
    }

    private static func text(_ error: (any Error)?) -> String { (error as? LocalizedError)?.errorDescription ?? "\(String(describing: error))" }

    private static func text(_ result: JSON) -> String { result["content"]?.array?.first?["text"]?.string ?? "" }
}
