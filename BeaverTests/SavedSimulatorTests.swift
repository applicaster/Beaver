import Testing
import Foundation
@testable import BeaverCore

/// D105 and D106 together: a tvOS simulator is on the list of TVs by its UDID, like a TV by its address.
@Suite("A simulator on the list of TVs (D105, D106)")
struct SavedSimulatorTests {
    private static let udid = "4F0B9C2E-6A1D-4E0B-9C2E-6A1D4E0B9C2E", tv = "192.168.1.10"

    /// No TV and no simulator is there: a driver that is asked anything fails the test.
    private static func remotes(_ keys: MemoryRemoteKeyStore = MemoryRemoteKeyStore()) -> TVRemotes {
        TVRemotes(keys: keys, drivers: [
            .lg(urls: { _ in Issue.record("LG was asked"); return [] }),
            .appleTV(resolve: { host, _ in Issue.record("the Apple TV lookup was asked for \(host)"); return nil }),
        ])
    }

    @Test("A simulator takes a name; the name finds its UDID, and its kind is the Apple TV's with nothing probed")
    func named() async throws {
        let remotes = Self.remotes()
        let saved = try await remotes.save(Self.udid, name: "Sim")
        #expect(saved.host == Self.udid.lowercased())
        #expect(saved.driver == "appletv")
        #expect(await remotes.address(ofTV: "sim") == Self.udid.lowercased())
        #expect(await remotes.tvs().map(\.title) == ["Sim"])
        // Its model is the whole of its title: no "Apple" in front of a simulator someone named.
        #expect(SavedTV(host: Self.udid.lowercased(), driver: "appletv", model: "Living Room (tvOS simulator)").kind
                == "Living Room (tvOS simulator)")
        #expect(SavedTV(host: Self.tv, driver: "appletv", model: "Living Room").kind == "Apple Living Room")
        // The UDID decides before the session's platform and the saved kind (D106), in either case.
        #expect(try await remotes.driver(for: Self.udid, platform: "lg_tv", explicit: nil)?.id == "appletv")
        #expect(try await remotes.driver(for: Self.udid.lowercased(), platform: nil, explicit: nil)?.id == "appletv")
    }

    @Test("A simulator is never saved as another kind of TV, and its name is no TV's")
    func kinds() async throws {
        let remotes = Self.remotes()
        await #expect(throws: TVRemoteError.self) { try await remotes.save(Self.udid, name: "Sim", driver: "lg") }
        #expect(await remotes.tvs().isEmpty)
        try await remotes.save(Self.udid, name: "Sim")
        try await remotes.save(Self.tv, name: "Lab", driver: "lg")
        await #expect(throws: TVRemoteError.nameTaken("Sim", host: Self.udid.lowercased())) {
            try await remotes.save(Self.tv, name: "Sim", driver: "lg")
        }
        // A UDID as a TV's name would take `host: "<UDID>"` away from the simulator, on the list or not.
        for udid in [Self.udid, Self.udid.lowercased(), "5F0B9C2E-6A1D-4E0B-9C2E-6A1D4E0B9C2E"] {
            await #expect(throws: TVRemoteError.badName(udid)) { try await remotes.save(Self.tv, name: udid, driver: "lg") }
        }
        #expect(await remotes.tvs().map(\.driver).sorted() == ["appletv", "lg"])
    }

    @Test("Change Address is refused to and from a UDID: a simulator's key stays its own, and no TV becomes one")
    func moved() async throws {
        let keys = MemoryRemoteKeyStore()
        keys.save(RemoteCredential(driver: "appletv", clientKey: "K"), for: Self.udid.lowercased())
        let remotes = Self.remotes(keys)
        try await remotes.save(Self.tv, name: "Lab", driver: "lg")
        await #expect(throws: TVRemoteError.self) { try await remotes.move(Self.udid, to: "192.168.1.11") }
        await #expect(throws: TVRemoteError.self) { try await remotes.move(Self.tv, to: Self.udid.uppercased().replacingOccurrences(of: "4F0B", with: "5F0B")) }
        #expect(keys.hosts() == [Self.udid.lowercased()])
        #expect(await remotes.tvs().map(\.host).sorted() == [Self.tv, Self.udid.lowercased()].sorted())
    }

    @Test("A paired simulator is on the list without a record, and Forget deletes its key (D106 left it in the Keychain)")
    func forgotten() async throws {
        let keys = MemoryRemoteKeyStore()
        keys.save(RemoteCredential(driver: "appletv", clientKey: "K"), for: Self.udid.lowercased())
        let remotes = Self.remotes(keys)
        #expect(await remotes.tvs().map(\.host) == [Self.udid.lowercased()])
        try await remotes.forget(Self.udid)
        #expect(keys.hosts().isEmpty)
        #expect(await remotes.tvs().isEmpty)
    }
}
