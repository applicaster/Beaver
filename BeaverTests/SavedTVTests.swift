import Testing
import Foundation
import Synchronization
@testable import BeaverCore

/// D105: the list of TVs `TVRemotes` keeps for the TV Remote window and the tools.
@Suite("Saved TVs (D105)")
struct SavedTVTests {
    private static let a = "192.168.1.10", b = "192.168.1.11"

    /// A key store and a list that outlive a registry, like the Keychain and `UserDefaults`.
    private final class Mac: Sendable {
        let keys = MemoryRemoteKeyStore()
        private let list = Mutex<Data?>(nil)

        /// No TV is there: nothing in these tests may need one.
        func remotes() -> TVRemotes {
            TVRemotes(keys: keys, drivers: [.lg(urls: { _ in [] }), .samsung()], storage: SavedTV.Storage(
                load: { self.list.withLock { $0 } }, save: { data in self.list.withLock { $0 = data } }))
        }

        func pair(_ host: String, _ driver: String = "lg", key: String = "K") {
            keys.save(RemoteCredential(driver: driver, clientKey: key), for: host)
        }
    }

    @Test("The list survives a restart, and holds TVs paired before there was one")
    func persists() async throws {
        let mac = Mac()
        mac.pair(Self.b, "samsung")
        try await mac.remotes().save(Self.a, name: " Living\nroom ", driver: "lg")
        let tvs = await mac.remotes().tvs()
        #expect(tvs.map(\.title) == ["Living room", "Samsung TV at \(Self.b)"])
        #expect(tvs.map(\.driver) == ["lg", "samsung"])
    }

    @Test("A name finds its TV whatever its case, and never means two TVs or an address")
    func names() async throws {
        let remotes = Mac().remotes()
        try await remotes.save(Self.a, name: "Lab", driver: "lg")
        try await remotes.save("tv-two", name: "5", driver: "lg")
        #expect(await remotes.address(ofTV: " lab ") == Self.a)
        await #expect(throws: TVRemoteError.nameTaken("LAB", host: Self.a)) {
            try await remotes.save(Self.b, name: "LAB", driver: "lg")
        }
        // Another TV's address as a name would send this TV's keys there, or the other way round.
        await #expect(throws: TVRemoteError.nameTaken("TV-Two", host: "tv-two")) {
            try await remotes.save(Self.a, name: "TV-Two")
        }
        await #expect(throws: TVRemoteError.nameTaken("lab", host: Self.a)) { try await remotes.save("lab", driver: "lg") }
        // The name as the list keeps it is the one compared.
        await #expect(throws: TVRemoteError.nameTaken("Lab", host: Self.a)) {
            try await remotes.save(Self.b, name: "\nLab ", driver: "lg")
        }
        for name in [Self.b, "::1", "\(Self.b):3000", "http://\(Self.b)/", "[::1]:3000", String(repeating: "x", count: 61)] {
            await #expect(throws: TVRemoteError.badName(name)) { try await remotes.save(Self.a, name: name) }
        }
        #expect(await remotes.tvs().count == 2)
        // Its own name again, then none.
        try await remotes.save(Self.a, name: "lab")
        try await remotes.save(Self.a, name: "")
        #expect(await remotes.name(of: Self.a) == nil)
        #expect(await remotes.tvs().contains { $0.host == Self.a })
    }

    @Test("Another address takes the key along; an address on the list is refused and nothing changes")
    func move() async throws {
        let mac = Mac()
        let remotes = mac.remotes()
        mac.pair(Self.a, key: "K1")
        try await remotes.save(Self.a, name: "Lab")
        mac.pair(Self.b, key: "K2")
        await #expect(throws: TVRemoteError.addressTaken(host: Self.b)) { try await remotes.move(Self.a, to: Self.b) }
        #expect(mac.keys.load(Self.a)?.clientKey == "K1")
        #expect(mac.keys.load(Self.b)?.clientKey == "K2")

        let moved = try await remotes.move(Self.a, to: "http://192.168.1.12:3000/")
        #expect(moved.host == "192.168.1.12")
        #expect(moved.name == "Lab")
        #expect(mac.keys.load("192.168.1.12")?.clientKey == "K1")
        #expect(mac.keys.load(Self.a) == nil)
        #expect(await remotes.tvs().map(\.host).sorted() == [Self.b, "192.168.1.12"])
        await #expect(throws: TVRemoteError.notOnList(host: Self.a)) { try await remotes.move(Self.a, to: "192.168.1.13") }
    }

    @Test("A paired TV's key never moves off the local network")
    func moveStaysLocal() async throws {
        let mac = Mac()
        let remotes = mac.remotes()
        mac.pair(Self.a, key: "K1")
        for host in ["8.8.8.8", "tv.example.com", "2001:4860:4860::8888", "172.32.0.1", "134744072", "0x08080808", "ai", "tv-two"] {
            await #expect(throws: TVRemoteError.notLocal(host: host)) { try await remotes.move(Self.a, to: host) }
        }
        #expect(mac.keys.hosts() == [Self.a])
        for host in ["10.0.0.4", "172.16.0.9", "169.254.3.3", "fe80::1", "fd00::2", "tv.local"] {
            #expect(RemoteHost.isLocal(host), "\(host)")
        }
    }

    @Test("Forget deletes the key and the record, of a TV without a record too")
    func forget() async throws {
        let mac = Mac()
        let remotes = mac.remotes()
        mac.pair(Self.a)
        mac.pair(Self.b)
        try await remotes.save(Self.a, name: "Lab")
        try await remotes.forget(Self.a)
        try await remotes.forget(Self.b)
        #expect(mac.keys.hosts().isEmpty)
        #expect(await mac.remotes().tvs().isEmpty)
        await #expect(throws: TVRemoteError.notOnList(host: Self.a)) { try await remotes.forget(Self.a) }
    }

    @Test("A saved kind of TV is the one paired with: nothing is probed")
    func savedDriver() async throws {
        let remotes = Mac().remotes()
        try await remotes.save(Self.a, driver: "samsung")
        #expect(try await remotes.driver(for: Self.a, platform: nil, explicit: nil)?.id == "samsung")
        #expect(try await remotes.resolve(Self.a, nil).id == "samsung")
        // A connected app still says better what the TV is now.
        #expect(try await remotes.driver(for: Self.a, platform: "lg_tv", explicit: nil)?.id == "lg")
    }

    @Test("A paired TV in use gets a record: should it reject its key, it is still there to pair again")
    func usedTVStays() async throws {
        let log = FakeRemoteDriver.Log(), keys = MemoryRemoteKeyStore()
        keys.save(RemoteCredential(driver: "fake", clientKey: "K"), for: Self.a)
        let remotes = TVRemotes(keys: keys, drivers: [FakeRemoteDriver.driver(id: "fake", log: log)])
        try await remotes.withRemote(Self.a) { try await $0.press(.ok) }
        keys.remove(Self.a)
        #expect(await remotes.tvs().map(\.host) == [Self.a])
    }

    @Test("A list saved before models were kept still loads, names and all")
    func listWithoutModels() async throws {
        let old = #"[{"driver":"lg","host":"192.168.1.10"},{"driver":"samsung","host":"192.168.1.11","name":"Lab"}]"#
        let remotes = TVRemotes(keys: MemoryRemoteKeyStore(), drivers: [.lg(urls: { _ in [] }), .samsung()],
                                storage: SavedTV.Storage(load: { Data(old.utf8) }, save: { _ in }))
        let tvs = await remotes.tvs()
        #expect(tvs.map(\.title) == ["Lab", "LG TV at 192.168.1.10"])
        #expect(tvs.allSatisfy { $0.model == nil })
    }

    @Test("Without a name a TV is called by its model, so two of one kind differ; the model outlives a restart and a move")
    func model() async throws {
        let mac = Mac()
        let remotes = mac.remotes()
        for (host, model) in [(Self.a, "32SQ780S-WY"), (Self.b, "OLED55C1")] {
            try await remotes.save(host, driver: "lg")
            await remotes.keepModel(RemoteInfo(driver: "lg", host: host, model: model, osVersion: nil))
        }
        #expect(await mac.remotes().tvs().map(\.title) == ["LG 32SQ780S-WY at \(Self.a)", "LG OLED55C1 at \(Self.b)"])
        #expect(try await remotes.move(Self.a, to: "192.168.1.12").title == "LG 32SQ780S-WY at 192.168.1.12")
        let named = try await remotes.save(Self.b, name: "Lab")
        #expect(named.title == "Lab")
        #expect(named.kind == "LG OLED55C1")
        // A silent TV takes nothing away, another kind of TV at the address does, and a TV off the list stays off.
        await remotes.keepModel(RemoteInfo(driver: "lg", host: Self.b, model: nil, osVersion: nil))
        #expect(await remotes.tv(at: Self.b)?.model == "OLED55C1")
        #expect(try await remotes.save(Self.b, name: "", driver: "samsung").title == "Samsung TV at \(Self.b)")
        await remotes.keepModel(RemoteInfo(driver: "lg", host: Self.a, model: "32SQ780S-WY", osVersion: nil))
        #expect(await remotes.tv(at: Self.a) == nil)
    }

    @Test("An Apple TV is called by its product name, also one saved with its identifier; other models stay as they are")
    func productNames() {
        func kind(_ model: String) -> String { SavedTV(host: Self.a, driver: "appletv", model: model).kind }
        #expect(kind("AppleTV5,3") == "Apple TV HD")
        #expect(kind("AppleTV6,2") == "Apple TV 4K (1st generation)")
        #expect(kind("AppleTV11,1") == "Apple TV 4K (2nd generation)")
        #expect(kind("AppleTV14,1") == "Apple TV 4K (3rd generation)")
        #expect(kind("Apple TV 4K (3rd generation)") == "Apple TV 4K (3rd generation)")
        #expect(kind("AppleTV99,1") == "AppleTV99,1")
        let simulator = "00000000-0000-0000-0000-000000000001"
        #expect(SavedTV(host: simulator, driver: "appletv", model: "Apple TV 4K (tvOS simulator)").kind == "Apple TV 4K (tvOS simulator)")
        // An app's session names its device by the identifier.
        #expect(RemoteInfo(driver: "appletv", host: Self.a, model: "AppleTV14,1", osVersion: nil).label
            == "Apple TV 4K (3rd generation) at \(Self.a)")
        #expect(SavedTV(host: Self.a, driver: "lg", model: "OLED55C1").kind == "LG OLED55C1")
    }

    @Test("A refused launch says to try the app on the TV; anything else refused keeps its own advice")
    func refusedLaunch() throws {
        let launch = TVRemoteError.refused(what: TVRemoteError.launch(of: "com.example.app"), text: "error 1")
        #expect(launch.localizedDescription == "The TV refused the launch of com.example.app: error 1. "
            + "Open the app with the TV's own remote; if it doesn't open there either, reinstall it.")
        #expect(TVRemoteError.refused(what: "the close of com.example.app", text: "error 1").localizedDescription
            == "The TV refused the close of com.example.app: error 1. Check that the TV is on and showing what this needs.")
    }

    @Test("Pairing keeps the model the TV gives; paired anew by a TV that says none, the old one isn't shown for it")
    func modelFromPairing() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .prompts(thenKey: "K1")
        tv.answer("ssap://system/getSystemInfo", ["modelName": "32SQ780S-WY"])
        let keys = MemoryRemoteKeyStore()
        let remotes = TVRemotes(keys: keys, urls: { _ in [tv.url] }, infoTimeout: .milliseconds(300))
        _ = try await remotes.pair("127.0.0.1", timeout: .seconds(10))
        #expect(await remotes.tvs().map(\.title) == ["LG 32SQ780S-WY at 127.0.0.1"])
        keys.remove("127.0.0.1")
        let log = FakeRemoteDriver.Log()
        let other = TVRemotes(keys: keys, drivers: [FakeRemoteDriver.driver(id: "lg", name: "LG TV", log: log)],
                              storage: SavedTV.Storage(load: { Data(#"[{"driver":"lg","host":"127.0.0.1","model":"32SQ780S-WY"}]"#.utf8) },
                                                       save: { _ in }))
        #expect(await other.tvs().first?.model == "32SQ780S-WY")
        let outcome = try await other.pair("127.0.0.1", timeout: .seconds(5))
        guard case .paired(let info) = outcome else { Issue.record("paired anew"); return }
        #expect(await other.tvs().first?.model == info.model)
    }

    @Test("Everyone watching hears of a save, a forget and a pairing")
    func changes() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .prompts(thenKey: "K1")
        let remotes = TVRemotes(keys: MemoryRemoteKeyStore(), urls: { _ in [tv.url] })
        var changes = remotes.changes().makeAsyncIterator()
        try await remotes.save("127.0.0.1", name: "Fake")
        #expect(await changes.next() != nil)
        _ = try await remotes.pair("127.0.0.1", timeout: .seconds(10))
        #expect(await changes.next() != nil)
        #expect(await remotes.isPaired("127.0.0.1"))
        try await remotes.forget("127.0.0.1")
        #expect(await changes.next() != nil)
        #expect(await remotes.isPaired("127.0.0.1") == false)
    }
}
