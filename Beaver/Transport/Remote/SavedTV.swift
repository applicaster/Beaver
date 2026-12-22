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

    public var id: String { host }
    /// "Living room", else "LG TV at 192.168.1.68".
    public var title: String { name ?? RemoteInfo(driver: driver, host: host, model: nil, osVersion: nil).label }

    static let nameLimit = 60

    /// One trimmed line; nil when nothing is left. An IP address isn't a name: it would send keys to another TV than it says.
    static func cleaned(_ name: String) throws -> String? {
        let line = name.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        // As a tool's `host` would be read: "http://192.168.1.68:3000" is that address too.
        guard line.count <= nameLimit, !RemoteHost.isIP(RemoteHost.normalize(line) ?? line) else {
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
