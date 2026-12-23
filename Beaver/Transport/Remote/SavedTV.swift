//
//  SavedTV.swift
//  Beaver
//
//  D105: a TV on Beaver's list. `TVRemotes` keeps the list; the TV's key
//  isn't in it (`RemoteKeyStore`, the Keychain).
//

import Foundation

public struct SavedTV: Codable, Sendable, Equatable, Identifiable {
    /// Normalized (`RemoteHost`); one record per address.
    public internal(set) var host: String
    /// The kind of remote (`RemoteDriver.id`).
    public internal(set) var driver: String
    public internal(set) var name: String?
    /// What the TV calls itself, from the last pairing or status; nil until then, and in a list saved before it was kept.
    public internal(set) var model: String?
    /// The TV's MAC address, `aa:bb:cc:dd:ee:ff`, from this Mac's ARP table: what turns it on (D111). Nil until Beaver has
    /// reached the TV, and in a list saved before it was kept. Never in a tool's result, the journal, a log or an error.
    var mac: String?

    public var id: String { host }
    /// "Living room", else "LG 32SQ780S-WY at 192.168.1.68": what tells two TVs of one kind apart.
    public var title: String { name ?? "\(kind) at \(host)" }

    /// "LG 32SQ780S-WY", or "LG TV" while the model isn't known.
    public var kind: String {
        let kind = RemoteDriver.known(driver)?.name ?? "TV"
        guard let model = product else { return kind }
        if RemoteHost.simulatorUDID(host) != nil { return model }  // "Living Room (tvOS simulator)" is the whole of it (D106)
        let brand = kind.replacingOccurrences(of: " TV", with: "")
        return model.localizedCaseInsensitiveContains(brand) ? model : "\(brand) \(model)"  // "Apple TV 4K" says it itself
    }

    /// `model` as people know it: a list saved earlier has an Apple TV's identifier.
    var product: String? { model.map(AppleTVRemote.product) }

    static let nameLimit = 60

    /// One trimmed line; nil when nothing is left. An IP address isn't a name: it would send keys to another TV than it says.
    /// Nor is a simulator's UDID, on the list or not: a UDID always means that simulator (D106).
    static func cleaned(_ name: String) throws -> String? {
        let line = name.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        // As a tool's `host` would be read: "http://192.168.1.68:3000" is that address too.
        let address = RemoteHost.normalize(line) ?? line
        guard line.count <= nameLimit, !RemoteHost.isIP(address), RemoteHost.simulatorUDID(address) == nil else {
            throw TVRemoteError.badName(line)
        }
        return line.isEmpty ? nil : line
    }

    /// Where the list is kept between launches.
    public struct Storage: Sendable {
        let load: @Sendable () -> Data?
        let save: @Sendable (Data) -> Void

        /// Forgets everything when Beaver quits; the tests' and any registry's that isn't the app's.
        public static let memory = Storage(load: { nil }, save: { _ in })
        public static let userDefaults = Storage(load: { UserDefaults.standard.data(forKey: "savedTVs") },
                                                 save: { UserDefaults.standard.set($0, forKey: "savedTVs") })
    }
}
