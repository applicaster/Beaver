import Darwin
import Foundation
import Synchronization
import Testing
@testable import BeaverCore

/// Where a test's magic packets go: a UDP socket on 127.0.0.1, whose `network` is the only one the registry knows.
final class WakeListener: Sendable {
    static let mac = "02:00:00:00:00:01"
    let port: UInt16
    private let heard = Mutex<[Data]>([])
    private let onPacket = Mutex<@Sendable () -> Void>({})
    private let source: any DispatchSourceRead

    var packets: [Data] { heard.withLock { $0 } }

    init(onPacket react: @escaping @Sendable () -> Void = {}) throws {
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        var bound: UInt16?
        for _ in 0..<5 where bound == nil {
            let port = TestPort.next()
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            if result == 0 { bound = port }
        }
        guard let bound else { close(socket); throw NeverCame(description: "the wake listener has no port") }
        port = bound
        onPacket.withLock { $0 = react }
        source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: DispatchQueue(label: "WakeListener"))
        source.setEventHandler { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 2048)
            let count = recv(socket, &buffer, buffer.count, MSG_DONTWAIT)
            guard count > 0, let self else { return }
            heard.withLock { $0.append(Data(buffer.prefix(count))) }
            onPacket.withLock { $0 }()
        }
        source.setCancelHandler { close(socket) }
        source.activate()
    }

    /// `knowsMAC` false: the ARP table has no entry for the TV.
    func network(knowsMAC: Bool = true) -> LocalNetwork {
        LocalNetwork(mac: { _ in knowsMAC ? Self.mac : nil }, wakeTargets: { [port] _ in [("127.0.0.1", port)] })
    }

    func stop() { source.cancel() }
}

private func until(_ what: String, _ timeout: Duration = signalTimeout, _ condition: @Sendable () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw NeverCame(description: "\(what): not after \(timeout)")
}

/// D111: the TV remote turns a TV on.
@Suite("Turning a TV on (D111)")
struct PowerOnTests {
    private static let host = "127.0.0.1", mac = WakeListener.mac
    private static let quick = TVRemotes.PowerOnTiming(settle: .milliseconds(50), wait: .milliseconds(600), every: .milliseconds(20))
    /// For a TV that does come on: a loaded machine gets its time.
    private static let patient = TVRemotes.PowerOnTiming(settle: .milliseconds(50), wait: .seconds(30), every: .milliseconds(20))
    /// For a test that turns its TV on when it sees the wake: a second one would only race with that.
    private static let oneWake = TVRemotes.PowerOnTiming(settle: .milliseconds(50), wait: .seconds(30), every: .milliseconds(20), wakes: 0)

    /// A list with one TV on it, whose MAC address Beaver learned on another day.
    private static func list(_ driver: String, mac: String? = mac) -> SavedTV.Storage {
        SavedTV.Storage(load: { try? JSONEncoder().encode([SavedTV(host: host, driver: driver, mac: mac)]) }, save: { _ in })
    }

    private static func fake(_ log: FakeRemoteDriver.Log, wakes: Bool = false, paired: Bool = true, mac: String? = mac,
                             network: LocalNetwork = .none, timing: TVRemotes.PowerOnTiming = quick,
                             powerOffMemory: Duration = .seconds(60)) -> TVRemotes {
        let keys = MemoryRemoteKeyStore()
        if paired { keys.save(RemoteCredential(driver: "fake", clientKey: "K"), for: host) }
        return TVRemotes(keys: keys, drivers: [FakeRemoteDriver.driver(id: "fake", wakes: wakes, log: log)],
                         powerOffMemory: powerOffMemory, powerOnTiming: timing, network: network, storage: list("fake", mac: mac))
    }

    private static func sent(_ log: FakeRemoteDriver.Log) -> [String] {
        log.calls.filter { !["hold", "make", "is it on", "disconnect"].contains($0) }
    }

    // MARK: - The network

    @Test("The magic packet: six FF, the MAC address sixteen times, 102 bytes")
    func packet() throws {
        let packet = try #require(LocalNetwork.magicPacket("02:00:00:0a:0B:1"))
        #expect(packet.count == 102)
        #expect(packet.prefix(6).allSatisfy { $0 == 0xFF })
        for i in 0..<16 { #expect(Array(packet.dropFirst(6 + i * 6).prefix(6)) == [2, 0, 0, 0x0A, 0x0B, 1]) }
        #expect(LocalNetwork.magicPacket("nonsense") == nil)
    }

    @Test("A MAC address has two digits a byte in small letters; what is no TV's address is nil")
    func normalizing() {
        #expect(LocalNetwork.normalizedMAC("2:b:c:d:e:f") == "02:0b:0c:0d:0e:0f")
        #expect(LocalNetwork.normalizedMAC("02:AB:CD:00:00:01") == "02:ab:cd:00:00:01")
        for bad in ["", "(incomplete)", "02:00:00:00:00", "02:00:00:00:00:01:02", "02:00:00:00:00:0g", "02:00:00:00:00:+1",
                    "002:0:0:0:0:1", "02::00:00:00:01", "0:0:0:0:0:0", "ff:ff:ff:ff:ff:ff"] {
            #expect(LocalNetwork.normalizedMAC(bad) == nil, "\(bad)")
        }
    }

    @Test("A subnet holds its addresses but the Mac's own, the network's and the broadcast one", arguments: [
        ("192.168.1.5", "255.255.255.0", "192.168.1.255", "192.168.1.70", "192.168.2.70"),
        ("10.0.5.9", "255.255.252.0", "10.0.7.255", "10.0.6.1", "10.0.8.1"),
    ])
    func subnet(_ own: String, _ mask: String, _ broadcast: String, _ inside: String, _ outside: String) throws {
        func number(_ text: String) throws -> UInt32 { try #require(LocalNetwork.ipv4(text)) }
        let subnet = LocalNetwork.Subnet(address: try number(own), mask: try number(mask))
        #expect(LocalNetwork.text(subnet.broadcast) == broadcast)
        #expect(subnet.holds(try number(inside)))
        for address in [outside, own, broadcast, LocalNetwork.text(subnet.address & subnet.mask)] {
            #expect(!subnet.holds(try number(address)), "\(address)")
        }
    }

    @Test("Packets go to the subnet's broadcast address, the limited one and the TV's own, port 9; nowhere for a TV on no subnet of the Mac's")
    func targets() throws {
        let subnets = [LocalNetwork.Subnet(address: try #require(LocalNetwork.ipv4("10.0.0.2")), mask: 0xFFFF_FF00),
                       LocalNetwork.Subnet(address: try #require(LocalNetwork.ipv4("192.168.1.5")), mask: 0xFFFF_FF00)]
        let targets = LocalNetwork.targets(for: "192.168.1.70", in: subnets)
        #expect(targets.map(\.host) == ["192.168.1.255", "255.255.255.255", "192.168.1.70"] && targets.allSatisfy { $0.port == 9 })
        for host in ["192.168.2.70", "192.168.1.5", "tv.local"] { #expect(LocalNetwork.targets(for: host, in: subnets).isEmpty, "\(host)") }
    }

    /// One `RTM_GET` entry as the kernel writes it; `mac` empty: incomplete.
    private static func entry(_ ip: [UInt8], _ mac: [UInt8], interface: String = "en0") -> [UInt8] {
        let name = Array(interface.utf8)
        var link: [UInt8] = [UInt8(8 + max(12, name.count + mac.count)), UInt8(AF_LINK), 1, 0, 6, UInt8(name.count), UInt8(mac.count), 0]
        link += name + mac
        link += [UInt8](repeating: 0, count: (Int(link[0]) + 3) / 4 * 4 - link.count)
        let body = [16, UInt8(AF_INET), 0, 0] + ip + [UInt8](repeating: 0, count: 8) + link
        let size = MemoryLayout<rt_msghdr>.size + body.count
        return [UInt8(size & 0xFF), UInt8(size >> 8)] + [UInt8](repeating: 0, count: MemoryLayout<rt_msghdr>.size - 2) + body
    }

    @Test("The ARP table: the entry of the address asked for; an incomplete one is none, and a table cut short isn't read past its end")
    func arpTable() throws {
        let table = Self.entry([192, 168, 1, 7], [2, 0, 0, 0, 0, 7]) + Self.entry([192, 168, 1, 8], [])
            + Self.entry([192, 168, 1, 70], [2, 0, 0, 0, 0, 1], interface: "bridge100") + Self.entry([192, 168, 1, 9], [0, 0, 0, 0, 0, 0])
        func mac(_ ip: String, _ table: [UInt8]) throws -> String? { LocalNetwork.mac(of: try #require(LocalNetwork.ipv4(ip)), inTable: table) }
        #expect(try mac("192.168.1.70", table) == "02:00:00:00:00:01")
        #expect(try mac("192.168.1.7", table) == "02:00:00:00:00:07")
        for none in ["192.168.1.8", "192.168.1.9", "192.168.1.10"] { #expect(try mac(none, table) == nil) }
        for length in 0..<table.count { _ = try mac("192.168.1.9", Array(table.prefix(length))) }
    }

    @Test("This Mac's own network has nothing for a name, an IPv6 address, a UDID, or an address no subnet of its holds")
    func notOnTheNetwork() {
        for host in ["tv.local", "fe80::1", "5D797FD3-3538-427E-A47B-A32FC6CF3A6A", "127.0.0.1", "203.0.113.9"] {
            #expect(LocalNetwork.live.mac(host) == nil, "\(host)")
            #expect(LocalNetwork.live.wakeTargets(host).isEmpty, "\(host)")
        }
    }

    @Test("Sending: three rounds to every target; one address that can't be reached doesn't matter, none does")
    func sending() async throws {
        let listener = try WakeListener()
        defer { listener.stop() }
        try await LocalNetwork.wake(Self.mac, to: [("no address", 9), ("127.0.0.1", listener.port)], for: Self.host)
        try await until("three packets") { listener.packets.count == 3 }
        #expect(listener.packets.allSatisfy { $0 == LocalNetwork.magicPacket(Self.mac) })
        do {
            try await LocalNetwork.wake(Self.mac, to: [("no address", 9)], for: Self.host)
            Issue.record("nothing went out")
        } catch {
            #expect(error.localizedDescription.contains("Local Network"), "\(error.localizedDescription)")
            #expect(!error.localizedDescription.contains(Self.mac))
        }
    }

    // MARK: - The MAC address

    @Test("A list saved before the MAC address was kept still loads")
    func oldList() throws {
        let old = Data(#"[{"driver":"lg","host":"192.168.1.70","model":"32SQ780S-WY","name":"Lab"}]"#.utf8)
        #expect(try JSONDecoder().decode([SavedTV].self, from: old) == [SavedTV(host: "192.168.1.70", driver: "lg", name: "Lab", model: "32SQ780S-WY")])
    }

    @Test("The MAC address is learned when the TV answers, once a minute, told to who watches, and only for a TV on the list; it moves with the TV and is forgotten with it")
    func learning() async throws {
        let log = FakeRemoteDriver.Log(), reads = Mutex(0), known = Mutex<String?>(Self.mac)
        let keys = MemoryRemoteKeyStore()
        keys.save(RemoteCredential(driver: "fake", clientKey: "K"), for: Self.host)
        let remotes = TVRemotes(keys: keys, drivers: [FakeRemoteDriver.driver(id: "fake", log: log)], network: LocalNetwork(
            mac: { _ in reads.withLock { $0 += 1 }; return known.withLock { $0 } }, wakeTargets: { _ in [] }))
        #expect(await remotes.unreachableReason(Self.host) == nil)
        #expect(await remotes.tv(at: Self.host) == nil, "only paired: the check added it to the list")
        #expect(reads.withLock { $0 } == 0)

        try await remotes.save(Self.host, name: "Lab")
        var changes = remotes.changes().makeAsyncIterator()
        log.update { $0.unsupportedKey = .ok }
        try? await remotes.withRemote(Self.host) { try await $0.press(.ok) }
        #expect(await remotes.tv(at: Self.host)?.mac == nil, "learned from a call that failed")
        try await remotes.withRemote(Self.host) { try await $0.press(.up) }
        #expect(await remotes.tv(at: Self.host)?.mac == Self.mac)
        #expect(await changes.next() != nil)
        known.withLock { $0 = "02:00:00:00:00:02" }
        try await remotes.withRemote(Self.host) { try await $0.press(.up) }
        #expect(reads.withLock { $0 } == 1, "read on every key")

        #expect(try await remotes.move(Self.host, to: "192.168.1.70").mac == Self.mac)
        try await remotes.forget("192.168.1.70")
        #expect(await remotes.tv(at: "192.168.1.70") == nil)
    }

    // MARK: - Turning it on

    @Test("A Samsung in standby gets magic packets and no KEY_POWER, and is on when it says so; pairing or not")
    func samsung() async throws {
        for paired in [true, false] {
            let tv = try await FakeSamsungTV.start()
            defer { tv.stop() }
            tv.update { $0.document = .samsung(power: "standby") }
            let listener = try WakeListener { tv.update { $0.document = .samsung(power: "on") } }
            defer { listener.stop() }
            let f = try SamsungToolsFixture(tv, paired: paired, network: listener.network(), powerOnTiming: Self.patient)
            if !paired { try await f.remotes.save(Self.host, driver: "samsung") }
            let result = try await f.remotes.powerOn(Self.host)
            guard case .on = result.outcome else { Issue.record("\(result)"); continue }
            #expect(result.packets && !result.command)
            // Three at once, and one more before the question it answers "on" to.
            try await until("four packets") { listener.packets.count == 4 }
            #expect(listener.packets.allSatisfy { $0 == LocalNetwork.magicPacket(Self.mac) })
            #expect(tv.frames.isEmpty && tv.upgrades.isEmpty, "a key was sent, or its channel opened")

            // Already on: nothing more goes out.
            #expect(try await f.remotes.powerOn(Self.host) == .init(outcome: .alreadyOn))
            #expect(listener.packets.count == 4)
        }
    }

    @Test("A TV on the list that was never seen on gets the packets from this Mac's network table, and none without a record")
    func macFromTheTable() async throws {
        let log = FakeRemoteDriver.Log()
        log.update { $0.isGone = true }
        let listener = try WakeListener { log.update { $0.isGone = false } }
        defer { listener.stop() }
        let remotes = Self.fake(log, mac: nil, network: listener.network(), timing: Self.patient)
        #expect(await remotes.tv(at: Self.host)?.mac == nil)
        #expect(await remotes.canTurnOn(Self.host, answering: false))
        let result = try await remotes.powerOn(Self.host)
        guard case .on = result.outcome else { Issue.record("\(result)"); return }
        #expect(result.packets && listener.packets.first?.count == 102)

        // Not on the list and not paired: its address alone gets nothing.
        let other = TVRemotes(keys: MemoryRemoteKeyStore(), drivers: [FakeRemoteDriver.driver(id: "fake", wakes: false, log: log)],
                              powerOnTiming: Self.quick, network: listener.network())
        #expect(await !other.canTurnOn(Self.host, answering: false))
    }

    @Test("No MAC address and no answer: an error that says how Beaver learns it. A TV on another network: that")
    func nothingToSend() async throws {
        let log = FakeRemoteDriver.Log(), listener = try WakeListener()
        defer { listener.stop() }
        log.update { $0.isGone = true }
        for (remotes, says) in [(Self.fake(log, wakes: true, mac: nil, network: listener.network(knowsMAC: false)), "doesn't know its MAC address yet"),
                                (Self.fake(log, wakes: true), "isn't on this Mac's network"),
                                // With no MAC address either: none is ever learned for such an address.
                                (Self.fake(log, wakes: true, mac: nil), "isn't on this Mac's network")] {
            #expect(await !remotes.canTurnOn(Self.host, answering: false))
            do {
                _ = try await remotes.powerOn(Self.host)
                Issue.record("nothing could go out")
            } catch {
                #expect(error.localizedDescription.contains(says), "\(error.localizedDescription)")
                #expect(!error.localizedDescription.contains(Self.mac))
            }
        }
        #expect(listener.packets.isEmpty && Self.sent(log).isEmpty)
    }

    @Test("A TV that never comes on ends in noAnswerYet, within the wait; one that can't be asked, at once")
    func neverComes() async throws {
        let log = FakeRemoteDriver.Log(), listener = try WakeListener()
        defer { listener.stop() }
        log.update { $0.isGone = true }
        let remotes = Self.fake(log, wakes: true, network: listener.network())
        let started = ContinuousClock.now, result = try await remotes.powerOn(Self.host)
        guard case .noAnswerYet(let waited) = result.outcome else { Issue.record("\(result)"); return }
        #expect(waited >= Self.quick.wait && started.duration(to: .now) < .seconds(20))
        #expect(result.packets && !result.command)
        try await until("three packets, and one before each of the first two questions") { listener.packets.count == 5 }
        #expect(Self.sent(log).isEmpty, "a command went to a TV that doesn't answer")

        log.update { ($0.isGone, $0.saysNothing) = (false, true) }
        let blind = Self.fake(log, wakes: true, network: listener.network(), timing: Self.patient)
        #expect(try await blind.powerOn(Self.host) == .init(outcome: .sent, packets: true, command: true))
        #expect(Self.sent(log) == ["wake"])
    }

    @Test("A wake the TV dropped goes out again while the TV says it is off: a few times, and never to one that doesn't say")
    func wakeAgain() async throws {
        let log = FakeRemoteDriver.Log(), remotes = Self.fake(log, wakes: true, timing: Self.patient)
        log.update { ($0.isOff, $0.wakesDropped) = (true, 2) }
        let result = try await remotes.powerOn(Self.host)
        guard case .on = result.outcome else { Issue.record("\(result)"); return }
        #expect(result.command && Self.sent(log) == ["wake", "wake", "wake"], "\(Self.sent(log))")

        // One that stays off gets the first and `wakes` more, in the first half of the wait, then only questions.
        var short = TVRemotes.PowerOnTiming(settle: .milliseconds(50), wait: .seconds(2), every: .milliseconds(20), wakes: 1)
        let deaf = FakeRemoteDriver.Log()
        deaf.update { ($0.isOff, $0.wakeWorks) = (true, false) }
        guard case .noAnswerYet = try await Self.fake(deaf, wakes: true, timing: short).powerOn(Self.host).outcome else {
            Issue.record("it came on"); return
        }
        #expect(Self.sent(deaf) == ["wake", "wake"], "\(Self.sent(deaf))")
        #expect(deaf.calls.filter { $0 == "is it on" }.count > 3, "the wait ended with the wakes")

        // One that leaves a wake unanswered gets no third: each would cost its whole wait.
        let mute = FakeRemoteDriver.Log()
        mute.update { ($0.isOff, $0.wakeLost) = (true, true) }
        short.wakes = 4
        let lost = try await Self.fake(mute, wakes: true, timing: short).powerOn(Self.host)
        #expect(lost.command && Self.sent(mute) == ["wake", "wake"], "\(lost) \(Self.sent(mute))")

        // One that answers and doesn't say what it is: nothing after the first.
        let blind = FakeRemoteDriver.Log(), unsure = Self.fake(blind, wakes: true)
        blind.update { ($0.saysNothing, $0.wakeWorks) = (true, false) }
        #expect(try await unsure.powerOn(Self.host).outcome == .sent)
        #expect(Self.sent(blind) == ["wake"])

        // A kind with no wake of its own gets none, whatever it answers.
        let plain = FakeRemoteDriver.Log(), listener = try WakeListener()
        defer { listener.stop() }
        plain.update { $0.isOff = true }
        guard case .noAnswerYet = try await Self.fake(plain, network: listener.network()).powerOn(Self.host).outcome else {
            Issue.record("it came on"); return
        }
        #expect(Self.sent(plain).isEmpty, "\(Self.sent(plain))")
    }

    @Test("Cancelling ends the wait, and the TV is free again")
    func cancelled() async throws {
        let log = FakeRemoteDriver.Log(), listener = try WakeListener()
        defer { listener.stop() }
        log.update { $0.isGone = true }
        let remotes = Self.fake(log, network: listener.network(), timing: Self.patient)
        let call = Task { try await remotes.powerOn(Self.host) }
        try await until("the packets") { listener.packets.count >= 3 }
        call.cancel()
        let ended = await race(timeout: .seconds(20)) { await call.result }
        guard case .failure(let error)? = ended else { Issue.record("\(String(describing: ended))"); return }
        #expect(error is CancellationError)
        try await remotes.withRemote(Self.host, wait: false) { _ in }
    }

    @Test("The 20 s rule: on works right after off, and the next off goes out; a TV that still says it is on is asked again")
    func afterPowerOff() async throws {
        let log = FakeRemoteDriver.Log(), listener = try WakeListener { log.update { $0.isGone = false } }
        defer { listener.stop() }
        let remotes = Self.fake(log, network: listener.network(), timing: Self.patient)
        #expect(try await remotes.powerOff(Self.host) == .sent)
        log.update { $0.isGone = true }
        guard case .on = try await remotes.powerOn(Self.host).outcome else { Issue.record("not on"); return }
        #expect(try await remotes.powerOff(Self.host) == .sent, "the next power off was held back")

        // It still says it is on, and goes off while Beaver waits.
        let before = log.calls.count
        let slow = Self.fake(log, wakes: true, timing: .init(settle: .milliseconds(300), wait: .seconds(30), every: .milliseconds(20)))
        #expect(try await slow.powerOff(Self.host) == .sent)
        let call = Task { try await slow.powerOn(Self.host) }
        try await until("the first question") { log.calls.dropFirst(before).contains("is it on") }
        log.update { $0.isOff = true }
        guard case .on = try await call.value.outcome else { Issue.record("believed the first answer"); return }
        #expect(Self.sent(log).last == "wake")
    }

    @Test("Android TV over ADB: WAKEUP, never POWER, to one that sleeps; what dumpsys says")
    func androidTV() async throws {
        for (state, on) in [("Awake", true), ("Dreaming", true), ("Asleep", false), ("Dozing", false), ("Other", nil)] as [(String, Bool?)] {
            #expect(AndroidRemote.isAwake(in: "Power Manager State:\n  mWakefulness=\(state)\n  mWakefulnessChanging=false\n") == on)
        }
        #expect(AndroidRemote.isAwake(in: "nothing") == nil)

        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.reply("dumpsys power", .text("  mWakefulness=Asleep\n"))
        let remotes = TVRemotes(keys: try fake.pairedKeys(), drivers: [.androidTV(port: fake.port)], powerOnTiming: Self.oneWake)
        #expect(await remotes.canTurnOn(Self.host))
        #expect(await !remotes.canTurnOn(Self.host, answering: false), "its own wake needs an answer")
        let call = Task { try await remotes.powerOn(Self.host) }
        try await until("WAKEUP") { fake.commands.contains("input keyevent 224") }
        fake.reply("dumpsys power", .text("  mWakefulness=Awake\n"))
        let result = try await call.value
        guard case .on = result.outcome else { Issue.record("\(result)"); return }
        #expect(result.command && !result.packets)
        #expect(fake.commands.filter { $0.hasPrefix("input") } == ["input keyevent 224"])
    }

    @Test("Google TV: WAKEUP, never the power key, which is a toggle; one that says it is on is sent nothing")
    func googleTV() async throws {
        let setup = try await GoogleTVSetup.start()
        defer { setup.stop() }
        setup.tv.update { $0.starts = false; $0.afterStart = [FakeGoogleTV.stopped]; $0.onKey[224] = [FakeGoogleTV.started] }
        let remotes = TVRemotes(keys: setup.keys, drivers: [.googleTV(setup.setup())], readyTimeout: .seconds(30), powerOnTiming: Self.oneWake)
        guard case .on = try await remotes.powerOn(Self.host).outcome else { Issue.record("not on"); return }
        #expect(setup.tv.seen.keys == [224])
        #expect(try await remotes.powerOn(Self.host) == .init(outcome: .alreadyOn))
        #expect(setup.tv.seen.keys == [224])
        await remotes.cancelPairing(Self.host)
    }

    @Test("Apple TV: only its attention state says that it is on, however well it answers; HID Wake turns it on")
    func appleTV() async throws {
        let setup = try await AppleTVSetup.start()
        defer { setup.stop() }
        let remote = setup.remote()
        let soon = { ContinuousClock.now.advanced(by: .seconds(30)) }
        for (state, on) in [(1, false), (2, true), (3, true), (4, true), (9, nil)] as [(Int, Bool?)] {
            setup.tv.update { $0.replies["FetchAttentionState"] = ["state": .int(Int64(state))] }
            #expect(try await remote.isOn(by: soon()) == on, "\(state)")
        }
        setup.tv.update { $0.errors["FetchAttentionState"] = ["_em": "No request handler"] }
        #expect(try await remote.isOn(by: soon()) == nil)
        setup.tv.update { $0.errors = [:]; $0.silent = ["FetchAttentionState"] }
        #expect(try await remote.isOn(by: soon()) == nil)
        #expect(await remote.askPower(by: soon()) == .unknown, "an Apple TV that answers isn't one that is on")
        await remote.disconnect()
        #expect(try await remote.isOn(by: soon()) == nil, "the same on a new connection")
        await remote.disconnect()

        setup.tv.update { $0.silent = []; $0.replies["FetchAttentionState"] = ["state": 1] }
        let remotes = TVRemotes(keys: setup.keys, drivers: [.appleTV(resolve: setup.tv.resolve)], readyTimeout: .seconds(30), powerOnTiming: Self.oneWake)
        let call = Task { try await remotes.powerOn(Self.host) }
        try await until("HID Wake") { setup.tv.received.contains { $0.name == "_hidC" } }
        setup.tv.update { $0.replies["FetchAttentionState"] = ["state": 3] }
        guard case .on = try await call.value.outcome else { Issue.record("not on"); return }
        #expect(setup.tv.received.filter { $0.name == "_hidC" }.map(\.content) == [["_hBtS": 2, "_hidC": 13]])
        await remotes.cancelPairing(Self.host)
    }

    private static func lg(_ tv: FakeLGTV) -> TVRemotes {
        let keys = MemoryRemoteKeyStore()
        keys.save(RemoteCredential(driver: "lg", clientKey: "K1"), for: host)
        return TVRemotes(keys: keys, urls: { _ in [tv.url] })
    }
    private static let powerState = "ssap://com.webos.service.tvpower/power/getPowerState"

    @Test("LG: on unless it names an off state; one that refuses the question says neither", arguments: [
        ("Active", true), ("Screen Off", true), (nil, nil), ("Active Standby", false), ("Suspend", false), ("Power Off", false),
    ] as [(String?, Bool?)])
    func lgStates(_ state: String?, _ on: Bool?) async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        if let state { tv.answer(Self.powerState, ["state": .string(state)]) }
        #expect(try await Self.lg(tv).withRemote(Self.host) { try await $0.isOn(by: .now.advanced(by: .seconds(30))) } == on)
    }

    @Test("An LG that isn't paired gets the packets, and isn't waited for: it can't be asked")
    func unpairedLG() async throws {
        let tv = try await FakeLGTV.start(), listener = try WakeListener()
        defer { tv.stop(); listener.stop() }
        let remotes = TVRemotes(keys: MemoryRemoteKeyStore(), drivers: [.lg(urls: { _ in [tv.url] })], powerOnTiming: Self.patient,
                                network: listener.network(), storage: Self.list("lg"))
        #expect(try await remotes.powerOn(Self.host) == .init(outcome: .sent, packets: true))
        #expect(tv.opened == 0)
    }

    @Test("A connection kept from before the TV went dark doesn't hide that it came on")
    func staleConnection() async throws {
        let tv = try await FakeLGTV.start(), listener = try WakeListener()
        defer { tv.stop(); listener.stop() }
        tv.register = .acceptsKey("K1")
        let keys = MemoryRemoteKeyStore()
        keys.save(RemoteCredential(driver: "lg", clientKey: "K1"), for: Self.host)
        let remotes = TVRemotes(keys: keys, drivers: [.lg(urls: { _ in [tv.url] })], probeTimeout: .milliseconds(500), powerOnTiming: Self.patient,
                                network: listener.network(), storage: Self.list("lg"))
        try await remotes.withRemote(Self.host) { _ = try await $0.info() }
        #expect(tv.opened == 1)
        tv.silence(Self.powerState)
        let call = Task { try await remotes.powerOn(Self.host) }
        try await until("a question on a new connection") { tv.opened > 1 }
        call.cancel()
        _ = await call.result
    }

    // MARK: - The quiet check

    @Test("Quiet, Samsung: its description alone, paired or not")
    func quietSamsung() async throws {
        let tv = try await FakeSamsungTV.start()
        let f = try SamsungToolsFixture(tv, paired: false)
        #expect(await f.remotes.power(of: Self.host, driver: "samsung") == .on)
        tv.update { $0.document = .samsung(power: "standby") }
        #expect(await f.remotes.power(of: Self.host, driver: "samsung") == .off)
        #expect(tv.upgrades.isEmpty)
        tv.stop()
        #expect(await f.remotes.power(of: Self.host, driver: "samsung") == .noAnswer)
    }

    @Test("remote_status says whether the TV is on also where it isn't paired, or can't be driven: a Samsung in standby is off")
    func statusOfOneInStandby() async throws {
        for paired in [true, false] {
            let tv = try await FakeSamsungTV.start()
            defer { tv.stop() }
            let f = try SamsungToolsFixture(tv, paired: paired)
            if !paired {
                try await f.remotes.save(Self.host, driver: "samsung")
                #expect(try await f.call("remote_status")["structuredContent"]?["power"] == "on")
            }
            tv.update { $0.document = .samsung(power: "standby") }
            let status = try await f.call("remote_status")
            #expect(status["structuredContent"]?["power"] == "off", "\(status.text)")
            if !paired { #expect(SamsungToolsFixture.text(status).contains("It says it is off."), "\(status.text)") }
            #expect(tv.frames.isEmpty, "a key was sent")
        }
    }

    @Test("Quiet, LG: asks over a connection it has; without one it only knocks, and never registers")
    func quietLG() async throws {
        let tv = try await FakeLGTV.start()
        tv.register = .acceptsKey("K1")
        tv.answer(Self.powerState, ["state": "Active Standby"])
        let remotes = Self.lg(tv)
        #expect(await remotes.power(of: Self.host, driver: "lg") == .answers)
        #expect(tv.messages.isEmpty, "a TV that forgot Beaver would show its prompt")
        try await remotes.withRemote(Self.host) { _ = try await $0.info() }
        #expect(await remotes.power(of: Self.host, driver: "lg") == .off)
        #expect(tv.registers.count == 1)
        let unpaired = TVRemotes(keys: MemoryRemoteKeyStore(), urls: { _ in [tv.url] }), opened = tv.opened
        #expect(await unpaired.power(of: Self.host, driver: "lg") == .unknown)
        #expect(tv.opened == opened)
        tv.stop()
        try await until("no answer") { await remotes.power(of: Self.host, driver: "lg") == .noAnswer }
        #expect(tv.registers.count == 1)
    }

    @Test("Quiet, ADB: only over a connection that is signed in; without one the TV sees nothing")
    func quietADB() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        fake.reply("dumpsys power", .text("  mWakefulness=Dozing\n"))
        let remotes = TVRemotes(keys: try fake.pairedKeys(), drivers: [.androidTV(port: fake.port)])
        #expect(await remotes.power(of: Self.host, driver: "androidtv") == .unknown)
        #expect(fake.connections == 0)
        try await remotes.withRemote(Self.host) { try await $0.press(.up) }
        #expect(await remotes.power(of: Self.host, driver: "androidtv") == .off)
        #expect(fake.connections == 1)
    }

    @Test("Quiet, Google TV and Apple TV: over the paired connection; unpaired, nothing is asked")
    func quietPairedKinds() async throws {
        let google = try await GoogleTVSetup.start(), apple = try await AppleTVSetup.start()
        defer { google.stop(); apple.stop() }
        google.tv.update { $0.starts = false; $0.afterStart = [FakeGoogleTV.stopped] }
        let googles = google.remotes(), apples = TVRemotes(keys: apple.keys, drivers: [.appleTV(resolve: apple.tv.resolve)], probeTimeout: .seconds(15))
        #expect(await googles.power(of: Self.host, driver: "googletv") == .off)
        #expect(google.tv.seen.keys.isEmpty)
        apple.tv.update { $0.replies["FetchAttentionState"] = ["state": 3] }
        #expect(await apples.power(of: Self.host, driver: "appletv") == .on)
        #expect(!apple.tv.received.contains { $0.name == "_hidC" })
        await googles.cancelPairing(Self.host)
        await apples.cancelPairing(Self.host)

        let links = google.tv.seen.commandLinks, asked = apple.tv.received.count
        google.keys.remove(Self.host)
        apple.keys.remove(Self.host)
        #expect(await googles.power(of: Self.host, driver: "googletv") == .unknown)
        #expect(await apples.power(of: Self.host, driver: "appletv") == .unknown)
        #expect(google.tv.seen.commandLinks == links && apple.tv.received.count == asked)
    }

    @Test("A TV an agent holds isn't asked, and a click waits for the question instead of being dropped")
    func quietAndBusy() async throws {
        let log = FakeRemoteDriver.Log(), remotes = Self.fake(log)
        let answer = try await remotes.withRemote(Self.host) { _ in await remotes.power(of: Self.host, driver: "fake") }
        #expect(answer == nil && !log.calls.contains("is it on"))

        log.update { $0.askDelay = .milliseconds(300) }
        let check = Task { await remotes.power(of: Self.host, driver: "fake") }
        try await until("the question") { log.calls.contains("is it on") }
        try await remotes.withRemote(Self.host, wait: false) { try await $0.press(.ok) }
        #expect(Self.sent(log) == ["press OK"])
        #expect(await check.value == .on)
    }

    // MARK: - The list's question (D113)

    /// A network that holds 192.168.1.x; nothing is ever sent there.
    private static let home = LocalNetwork(mac: { _ in nil }, wakeTargets: { $0.hasPrefix("192.168.1.") ? [("127.0.0.1", 9)] : [] })

    @Test("The list: a TV that isn't paired as its kind, or is in none of this Mac's subnets, is sent nothing; a host name and a simulator are asked")
    func listedWithoutAsking() async {
        let keys = MemoryRemoteKeyStore(), log = FakeRemoteDriver.Log()
        let remotes = TVRemotes(keys: keys, drivers: ["fake", "other"].map { FakeRemoteDriver.driver(id: $0, log: log) }, network: Self.home)
        #expect(await remotes.listed("192.168.1.68", driver: "fake") == .notPaired)
        for host in ["192.168.1.68", "10.0.0.7", "tv.local", "11111111-2222-3333-4444-555555555555"] {
            keys.save(RemoteCredential(driver: "fake", clientKey: "K"), for: RemoteHost.normalize(host)!)
        }
        #expect(await remotes.listed("192.168.1.68", driver: "other") == .notPaired)
        #expect(await remotes.listed("10.0.0.7", driver: "fake") == .otherNetwork)
        #expect(log.calls.isEmpty)
        for host in ["192.168.1.68", "tv.local", "11111111-2222-3333-4444-555555555555"] {
            #expect(await remotes.listed(host, driver: "fake") == .asked(.on), "\(host)")
        }
    }

    @Test("The list keeps nothing: a connection made to ask is closed, one in use closes when it was due to")
    func listedKeepsNothing() async throws {
        let log = FakeRemoteDriver.Log(), remotes = Self.fake(log)
        for _ in 0..<2 { #expect(await remotes.power(of: Self.host, driver: "fake", keeps: false) == .on) }
        #expect(log.calls == ["make", "hold", "is it on", "disconnect", "make", "hold", "is it on", "disconnect"])
        #expect(await remotes.idleAt.isEmpty)

        try await remotes.withRemote(Self.host) { try await $0.press(.ok) }
        let due = try #require(await remotes.idleAt[Self.host]), made = log.calls.filter { $0 == "make" }.count
        #expect(await remotes.power(of: Self.host, driver: "fake", keeps: false) == .on)
        #expect(await remotes.idleAt[Self.host] == due)
        // The chosen TV's own question is a use of it, as it was.
        #expect(await remotes.power(of: Self.host, driver: "fake") == .on)
        #expect(try #require(await remotes.idleAt[Self.host]) > due)
        #expect(log.calls.filter { $0 == "make" }.count == made && log.calls.last == "is it on", "another connection, or this one closed")

        // A kind whose connection may show on the TV (a Google TV's keyboard notice) is only asked over one Beaver has.
        var shown = FakeRemoteDriver.driver(id: "fake", wakes: false, log: log)
        shown.showsWhenConnected = true
        let quiet = TVRemotes(keys: MemoryRemoteKeyStore(), drivers: [shown])
        let before = log.calls.count
        #expect(await quiet.power(of: Self.host, driver: "fake", keeps: false) == .unknown && log.calls.count == before)
        #expect(await quiet.power(of: Self.host, driver: "fake") == .on, "the chosen TV is asked as before")
        #expect(await quiet.power(of: Self.host, driver: "fake", keeps: false) == .on, "over the connection it has")
        #expect(RemoteDriver.all.filter(\.showsWhenConnected).map(\.id) == ["googletv"])
    }

    @Test("The list skips a TV a call holds, and the call goes on; a use that waited for the list's question counts from its own end")
    func listedWhileHeld() async throws {
        let log = FakeRemoteDriver.Log()
        let remotes = Self.fake(log, network: LocalNetwork(mac: { _ in nil }, wakeTargets: { _ in [("127.0.0.1", 9)] }))
        log.update { $0.pressDelay = .milliseconds(300) }
        let press = Task { try await remotes.withRemote(Self.host) { try await $0.press(.ok) } }
        try await until("the key's hold") { log.calls.contains("hold") }
        #expect(await remotes.listed(Self.host, driver: "fake") == .asked(nil))
        try await press.value
        #expect(log.calls == ["make", "hold", "press OK"])

        await remotes.cancelPairing(Self.host)   // lets go of the TV
        log.update { $0.askDelay = .milliseconds(300); $0.pressDelay = .zero }
        let asked = Task { await remotes.listed(Self.host, driver: "fake") }
        try await until("the question") { log.calls.contains("is it on") }
        let start = ContinuousClock.now
        try await remotes.withRemote(Self.host, wait: false) { try await $0.press(.up) }
        #expect(await asked.value == .asked(.on) && log.calls.last == "press UP")
        #expect(try #require(await remotes.idleAt[Self.host]) > start.advanced(by: TVRemotes.idleTimeout))
    }

    @Test("The list's words: what the TV said within the last minute, and nothing it didn't say")
    func listWords() {
        let start = ContinuousClock.now
        func at(_ seconds: Int) -> ContinuousClock.Instant { start.advanced(by: .seconds(seconds)) }
        func word(_ answers: TVRemotes.TVListed..., after last: RemoteStrip.ListEntry? = nil) -> String? {
            RemoteStrip.listWord(answers.reduce(last) { RemoteStrip.listEntry($0, after: $1, at: start) }, at: start)
        }
        #expect(word(.notPaired) == "Not paired" && word(.otherNetwork) == "Other network")
        #expect(word(.asked(.on)) == "On" && word(.asked(.off)) == "Off" && word(.asked(.noAnswer)) == "No answer")
        #expect(word(.asked(.answers)) == "On" && word(.asked(.unknown)) == nil && word(.asked(nil)) == nil)
        #expect(word(.asked(.off), .asked(.answers)) == "Off" && word(.asked(.on), .asked(.unknown)) == nil)
        #expect(word(.notPaired, .asked(.answers)) == "On")

        let off = RemoteStrip.listEntry(nil, after: .asked(.off), at: start)
        #expect(RemoteStrip.listWord(off, at: at(60)) == "Off" && RemoteStrip.listWord(off, at: at(61)) == nil)
        #expect(RemoteStrip.listEntry(off, after: .asked(nil), at: at(30)) == off, "skipped: it goes on ageing")
        #expect(RemoteStrip.listEntry(off, after: .asked(.unknown), at: at(30)) == off, "nothing learned: it goes on ageing")
        let still = RemoteStrip.listEntry(off, after: .asked(.answers), at: at(30))
        #expect(RemoteStrip.listWord(still, at: at(90)) == "Off")
        #expect(RemoteStrip.listWord(RemoteStrip.listEntry(off, after: .asked(.answers), at: at(61)), at: at(61)) == "On", "too old to overrule it")
        #expect(RemoteStrip.listCheck == .seconds(30) && RemoteStrip.listFresh == .seconds(60))
    }

    // MARK: - What the window shows

    @Test("The indicator: the TV's word, no answer, nothing for an unknown; neither that nor a port that answers overrules Off, and a busy TV changes nothing")
    func indicator() {
        for shown in [nil, .on, .off, .noAnswer] as [RemoteStrip.Power?] {
            #expect(RemoteStrip.power(shown, after: .on) == .on)
            #expect(RemoteStrip.power(shown, after: .off) == .off)
            #expect(RemoteStrip.power(shown, after: .noAnswer) == .noAnswer)
            #expect(RemoteStrip.power(shown, after: .unknown) == (shown == .off ? .off : nil))
            #expect(RemoteStrip.power(shown, after: .answers) == (shown == .off ? .off : .on))
            #expect(RemoteStrip.power(shown, after: nil) == shown)
        }
    }

    @Test("Asked every 10 s; every 30 s where asking connects and nothing answered; 3 s after a power off")
    func delays() {
        for driver in RemoteDriver.all {
            for answer in [.on, .off, .answers, .unknown, .noAnswer, nil] as [TVPower?] {
                let slow = ["googletv", "appletv"].contains(driver.id) && answer == .noAnswer
                #expect(RemoteStrip.nextPowerCheck(driver, after: answer) == .seconds(slow ? 30 : 10), "\(driver.id)")
            }
        }
        #expect(RemoteStrip.powerOffSettles == .seconds(3))
    }

    @Test("The power button: its title follows the TV, a click does what it says, and it is disabled where nothing can be done")
    func button() {
        typealias Button = RemoteStrip.PowerButton
        func button(_ power: RemoteStrip.Power?, asked: Bool = true, turningOn: Bool = false, settling: Bool = false,
                    canTurnOn: Bool = true) -> Button {
            RemoteStrip.powerButton(power: power, asked: asked, turningOn: turningOn, settling: settling, canTurnOn: canTurnOn,
                                    tv: "Living Room")
        }
        for power in [nil, .on, .off, .noAnswer] as [RemoteStrip.Power?] {
            for asked in [false, true] {
                for settling in [false, true] {
                    #expect(button(power, asked: asked, turningOn: true, settling: settling)
                        == Button(title: "Power On", action: nil, help: "Turning Living Room on…"))
                }
                #expect(button(power, asked: asked, settling: true)
                    == Button(title: "Power Off", action: nil, help: "Living Room was just told to turn off"))
            }
            #expect(button(power, asked: false) == Button(title: "Power", action: nil, help: "Asking Living Room whether it is on…"))
        }
        for canTurnOn in [false, true] {
            for power in [.on, nil] as [RemoteStrip.Power?] {
                #expect(button(power, canTurnOn: canTurnOn) == Button(title: "Power Off", action: .off, help: "Turn Living Room off"))
            }
        }
        for power in [.off, .noAnswer] as [RemoteStrip.Power] {
            #expect(button(power) == Button(title: "Power On", action: .on, help: "Turn Living Room on"))
            // The keys are disabled, and this one with them: it says where the way on is.
            #expect(RemoteStrip.powerButton(power: power, asked: true, turningOn: false, settling: false, canTurnOn: true,
                                            tv: "Living Room", keysWork: false)
                == Button(title: "Power On", action: nil, help: "To turn Living Room on now: Power On in the ⋯ menu"))
            #expect(button(power, canTurnOn: false) == Button(title: "Power Off", action: nil,
                                                              help: "Beaver can't turn Living Room on: turn it on with its own remote"))
        }
    }

    @Test("The Power question says that nobody turns it back on from here only where that is so")
    func question() {
        #expect(RemoteStrip.powerOffWarning(for: .samsung(), canTurnOn: false)
            == "The app on it disconnects, and Beaver can't turn the TV back on: someone presses its remote.")
        #expect(RemoteStrip.powerOffWarning(for: .samsung(), canTurnOn: true).contains(". Power On turns it back on"))
        #expect(RemoteStrip.powerOffWarning(for: .appleTV(), canTurnOn: true).hasSuffix("The TV it is plugged into may turn off with it."))
        #expect(!RemoteStrip.keyNotes(for: .samsung()).joined().contains("can't turn"))
    }

    @MainActor private static func idle(_ model: RemoteStripModel) async throws {
        for _ in 0..<3000 where model.sending { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!model.sending)
    }

    @Test("The model: turning on shows as its own state, then what happened; the keys work again")
    @MainActor func model() async throws {
        let log = FakeRemoteDriver.Log(), listener = try WakeListener { log.update { $0.isGone = false } }
        defer { listener.stop() }
        log.update { $0.isGone = true }
        let remotes = Self.fake(log, network: listener.network(), timing: Self.patient)
        let model = RemoteStripModel(remotes: remotes, host: Self.host, driver: remotes.drivers[0])
        await model.refresh()
        let asks = model.powerAsks
        model.powerOn()
        #expect(model.state == .turningOn)
        model.press(.ok)
        try await Self.idle(model)
        #expect(model.state == .ready && model.note == "On after 0 s" && model.problem == nil, "\(model.note ?? "")")
        #expect(model.power == .on && model.powerAsks > asks)
        #expect(Self.sent(log).isEmpty, "a key pressed meanwhile")
        model.powerOn()
        try await Self.idle(model)
        #expect(model.note == "The TV is on already")
        model.press(.ok)
        try await Self.idle(model)
        #expect(Self.sent(log) == ["press OK"])

        // After a power off that is still on its way; the off is shown, and not asked about for a while.
        model.powerOff()
        try await Self.idle(model)
        #expect(model.power == .off)
        #expect(model.powerButton("TV").title == "Power Off" && model.powerButton("TV").action == nil, "it was just told")
        let loop = Task { await model.followPower() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.power == .off, "asked at once, a TV that turns off says it is on")
        // Its 3 s over, the button goes by what the TV says.
        try await until("the answer") { await model.powerAsked }
        #expect(model.powerButton("TV").action != nil)
        loop.cancel()
    }

    /// A window's new model for the TV, once it had its first answer.
    @MainActor private static func asked(_ remotes: TVRemotes) async throws -> RemoteStripModel {
        let model = RemoteStripModel(remotes: remotes, host: host, driver: remotes.drivers[0])
        await model.refresh()
        #expect(!model.powerAsked && model.powerButton("TV").title == "Power" && model.powerButton("TV").action == nil)
        let loop = Task { await model.followPower() }
        defer { loop.cancel() }
        try await until("the first answer") { await model.powerAsked }
        return model
    }

    @Test("The model: the power button waits for the TV's first answer, also one that tells nothing; another TV's starts anew")
    @MainActor func modelAsked() async throws {
        let log = FakeRemoteDriver.Log(), remotes = Self.fake(log, wakes: true)
        #expect(try await Self.asked(remotes).powerButton("TV").action == .off)
        // A TV an agent holds isn't asked: nothing is known.
        let held = try await remotes.withRemote(Self.host) { _ in try await Self.asked(remotes) }
        #expect(held.power == nil && held.powerButton("TV").action == .off)

        // Its own wake reaches a TV that is off and answers, and not one that is gone.
        log.update { $0.isOff = true }
        let off = try await Self.asked(remotes)
        #expect(off.power == .off && off.canTurnOn && off.powerButton("TV").action == .on)
        log.update { $0.isGone = true }
        let gone = try await Self.asked(remotes)
        #expect(gone.power == .noAnswer && !gone.canTurnOn && gone.powerButton("TV").action == nil)
    }

    @Test("The model: a TV that doesn't come on names what to check; one it has nothing for says why; an unpaired one can be turned on")
    @MainActor func modelTroubles() async throws {
        let log = FakeRemoteDriver.Log(), listener = try WakeListener()
        defer { listener.stop() }
        log.update { $0.isGone = true }
        let waits = Self.fake(log, paired: false, network: listener.network())
        let model = RemoteStripModel(remotes: waits, host: Self.host, driver: waits.drivers[0])
        await model.refresh()
        #expect(model.state == .unpaired)
        model.powerOn()
        try await Self.idle(model)
        #expect(model.state == .unpaired && !listener.packets.isEmpty)
        #expect(model.problem?.hasPrefix("Sent; no answer yet: check ") == true, "\(model.problem ?? "")")
        #expect(model.power == nil)

        let stuck = Self.fake(log, mac: nil, network: listener.network(knowsMAC: false))
        let other = RemoteStripModel(remotes: stuck, host: Self.host, driver: stuck.drivers[0])
        await other.refresh()
        other.powerOn()
        try await Self.idle(other)
        #expect(other.state == .ready && other.problem?.contains("MAC address") == true, "\(other.problem ?? "")")
        #expect(!other.canTurnOn)

        // Cancel ends the wait; another TV chosen meanwhile leaves this model for good.
        let long = Self.fake(log, network: listener.network(), timing: Self.patient)
        let third = RemoteStripModel(remotes: long, host: Self.host, driver: long.drivers[0])
        await third.refresh()
        third.powerOn()
        third.cancelPowerOn()
        try await Self.idle(third)
        #expect(third.state == .ready && third.problem == nil)
        third.powerOn()
        third.stop()
        try await Self.idle(third)
        #expect(third.state == nil)
    }

    @Test("The model: Power On waits for what is on its way, and the TV that failed it is asked anew")
    @MainActor func modelAfterAKey() async throws {
        let log = FakeRemoteDriver.Log(), remotes = Self.fake(log, wakes: true, timing: Self.patient)
        let model = RemoteStripModel(remotes: remotes, host: Self.host, driver: remotes.drivers[0])
        await model.refresh()
        log.update { $0.pressDelay = .milliseconds(200); $0.isOff = true }
        model.press(.up)
        model.press(.down)
        model.powerOn()
        try await until("the wait's end") { await MainActor.run { !model.sending && model.state == .ready } }
        #expect(Self.sent(log) == ["press UP", "wake"])

        let loop = Task { await model.followPower() }
        try await until("On") { await model.power == .on }
        loop.cancel()
    }

    // MARK: - The tools

    private static func call(_ server: MCPServer, _ tool: String, _ arguments: JSON = [:]) async throws -> JSON {
        let body = JSON.object(["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": .string(tool), "arguments": arguments]]).data()
        let data = try #require(await server.handle(body, client: "claude-code/2.1", protocolVersion: "2025-06-18"))
        return try #require(try JSON.parse(data)["result"])
    }

    @Test("remote_power on: a result and a summary for every outcome, and the MAC address in none of them")
    func tool() async throws {
        let tv = try await FakeSamsungTV.start()
        defer { tv.stop() }
        let comesOn = Mutex(true)
        let listener = try WakeListener { if comesOn.withLock({ $0 }) { tv.update { $0.document = .samsung(power: "on") } } }
        defer { listener.stop() }
        let f = try SamsungToolsFixture(tv, network: listener.network(), powerOnTiming: .init(settle: .milliseconds(50), wait: .seconds(2), every: .milliseconds(20)))
        #expect(RemoteTools.power.inputSchema["properties"]?["action"]?["enum"] == ["off", "on"])

        let status = try await f.call("remote_status")
        #expect(status["structuredContent"]?["power"] == "on" && status["structuredContent"]?["canTurnOn"] == true, "\(status.text)")
        let all = try await Self.call(f.server, "remote_status")
        #expect(all["structuredContent"]?["tvs"]?.array?.first?["power"] == "on")
        #expect(SamsungToolsFixture.text(all).contains("answers, paired, on."), "\(all.text)")
        let already = try await f.call("remote_power", ["action": "on"])
        #expect(already["structuredContent"] == ["action": "on", "host": "127.0.0.1", "outcome": "alreadyOn", "sent": []], "\(already.text)")
        #expect(SamsungToolsFixture.text(already).contains("is on already, so nothing was sent"))

        let off = SamsungToolsFixture.text(try await f.call("remote_power", ["action": "off"]))
        #expect(off.contains(#"remote_power(host: "127.0.0.1", action: "on") can turn it back on, if the TV allows it."#), "\(off)")
        #expect(!off.contains("someone presses"))

        tv.update { $0.document = .samsung(power: "standby") }
        let asleep = try await f.call("remote_status")
        #expect(asleep["structuredContent"]?["reachable"] == false && asleep["structuredContent"]?["canTurnOn"] == true, "\(asleep.text)")
        #expect(asleep.text.contains("standby"), "\(asleep.text)")
        let on = try await f.call("remote_power", ["action": "ON"])
        #expect(on["structuredContent"]?["outcome"] == "on" && on["structuredContent"]?["sent"] == ["magicPacket"], "\(on.text)")
        #expect(on["structuredContent"]?["afterSeconds"]?.int != nil)

        comesOn.withLock { $0 = false }
        tv.update { $0.document = .samsung(power: "standby") }
        let late = try await f.call("remote_power", ["action": "on"]), said = SamsungToolsFixture.text(late)
        #expect(late["isError"] == false && late["structuredContent"]?["outcome"] == "noAnswerYet", "\(said)")
        #expect(said.contains("“Power On with Mobile”") && said.contains("same network") && said.contains("remote_status"), "\(said)")

        let list = try await Self.call(f.server, "remote_status"), row = list["structuredContent"]?["tvs"]?.array?.first
        #expect(row?["canTurnOn"] == true && row?["power"] == "off", "\(list.text)")
        let activity = try await f.store.agentActivity()
        #expect(!activity.isEmpty)
        for text in [status, already, on, late, list].map(\.text) + [off, String(describing: activity)] {
            #expect(!text.contains(Self.mac) && !text.lowercased().contains("\"mac\""))
        }
        #expect(tv.frames.compactMap { $0["params"]?["DataOfCmd"]?.string } == ["KEY_POWER"], "only the power off")
    }

    @Test("A TV that can't be asked is sent, an Apple TV's own TV is named, and one Beaver can turn on says so when it doesn't answer")
    func toolWords() async throws {
        let apple = try await AppleTVSetup.start()
        defer { apple.stop() }
        apple.tv.update { $0.replies["FetchAttentionState"] = ["state": 1] }
        let store = try LogStore(source: .inMemory)
        let server = apple.server(store)
        let asleep = try await Self.call(server, "remote_status", ["host": "127.0.0.1"])
        #expect(asleep["structuredContent"]?["power"] == "off" && asleep.text.contains("it says it is off"), "\(asleep.text)")
        apple.tv.update { $0.errors["FetchAttentionState"] = ["_em": "No request handler"] }
        let status = try await Self.call(server, "remote_status", ["host": "127.0.0.1"])
        #expect(status["structuredContent"]?["power"] == "unknown", "\(status.text)")
        let sent = try await Self.call(server, "remote_power", ["host": "127.0.0.1", "action": "on"])
        #expect(sent["structuredContent"]?["outcome"] == "sent" && sent["structuredContent"]?["sent"] == ["command"], "\(sent.text)")
        #expect(sent.text.contains("The TV it is plugged into may turn on with it."))
        let off = try await Self.call(server, "remote_power", ["host": "127.0.0.1", "action": "off"])
        #expect(off.text.contains("The TV it is plugged into may turn off with it.") && off.text.contains("can turn it back on"), "\(off.text)")
        await apple.disconnectAll()

        let tv = try await FakeSamsungTV.start(), listener = try WakeListener()
        defer { listener.stop() }
        let f = try SamsungToolsFixture(tv, network: listener.network(), powerOnTiming: Self.quick)
        _ = try await f.call("remote_press", ["keys": ["UP"]])
        await f.remotes.cancelPairing(Self.host)
        tv.stop()
        let gone = SamsungToolsFixture.text(try await f.call("remote_press", ["keys": ["UP"]]))
        #expect(gone.contains(#"Beaver can turn it on. Example: remote_power(host: "127.0.0.1", action: "on"), then remote_press"#), "\(gone)")
        let row = try await f.call("remote_status")
        #expect(row["structuredContent"]?["reachable"] == false && row["structuredContent"]?["canTurnOn"] == true, "\(row.text)")
        let lost = try SamsungToolsFixture(tv, powerOnTiming: Self.quick)
        #expect(!SamsungToolsFixture.text(try await lost.call("remote_press", ["keys": ["UP"]])).contains("remote_power"))
        let nothing = try await lost.call("remote_power", ["action": "on"])
        #expect(nothing["isError"] == true && SamsungToolsFixture.text(nothing).contains("The TV wasn't turned on: "), "\(nothing.text)")
    }
}
