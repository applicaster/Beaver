//
//  TVRemote.swift
//  Beaver
//
//  D101: a TV driven like its remote. The neutral vocabulary every driver
//  speaks (LG's SSAP now; Samsung and others later), so the tools and the
//  strip never name a vendor's protocol.
//

import Foundation

/// A remote key, by its neutral name (the raw value).
public enum RemoteKey: String, CaseIterable, Sendable {
    case up = "UP", down = "DOWN", left = "LEFT", right = "RIGHT", ok = "OK", back = "BACK"
    case home = "HOME", menu = "MENU", info = "INFO", exit = "EXIT"
    case play = "PLAY", pause = "PAUSE", stop = "STOP", rewind = "REWIND", fastForward = "FASTFORWARD"
    case red = "RED", green = "GREEN", yellow = "YELLOW", blue = "BLUE"
    case digit0 = "0", digit1 = "1", digit2 = "2", digit3 = "3", digit4 = "4"
    case digit5 = "5", digit6 = "6", digit7 = "7", digit8 = "8", digit9 = "9"
    case volumeUp = "VOLUMEUP", volumeDown = "VOLUMEDOWN", mute = "MUTE"
    case channelUp = "CHANNELUP", channelDown = "CHANNELDOWN"

    private static let aliases: [String: RemoteKey] = ["ENTER": .ok, "SELECT": .ok, "RETURN": .back,
                                                       "FF": .fastForward, "REW": .rewind]

    /// Any case; `_` and `-` are ignored ("Fast_Forward", "VOLUME-UP").
    public init?(parsing text: String) {
        let name = text.trimmingCharacters(in: .whitespaces).uppercased().filter { $0 != "_" && $0 != "-" }
        guard let key = RemoteKey(rawValue: name) ?? Self.aliases[name] else { return nil }
        self = key
    }

    /// The valid names, in declaration order.
    public static var names: [String] { allCases.map(\.rawValue) }
}

public enum RemoteCapability: String, Sendable, CaseIterable { case keys, text, apps, screenshot }

public struct RemoteApp: Sendable, Equatable {
    public var id: String
    public var title: String
    public init(id: String, title: String) { self.id = id; self.title = title }
}

public struct RemoteInfo: Sendable, Equatable {
    public var driver: String
    public var host: String
    public var model: String?
    public var osVersion: String?

    public init(driver: String, host: String, model: String?, osVersion: String?) {
        self.driver = driver; self.host = host; self.model = model; self.osVersion = osVersion
    }

    /// How results name the TV: "OLED55C1 at 192.168.1.68".
    public var label: String { "\(model ?? "LG TV") at \(host)" }
}

public struct RemoteImage: Sendable, Equatable {
    public var data: Data
    public var mimeType: String
    public var width: Int
    public var height: Int

    public init(data: Data, mimeType: String, width: Int, height: Int) {
        self.data = data; self.mimeType = mimeType; self.width = width; self.height = height
    }
}

/// Why the TV can't be driven. Texts follow `TVBridgeError`: what happened, then what to check.
public enum TVRemoteError: Error, Equatable, LocalizedError {
    case badHost(String)
    case unreachable(host: String, reason: String)
    /// Nothing at that address speaks the remote's protocol.
    case noRemote(host: String)
    case notPaired(host: String)
    case pairingTimedOut(host: String)
    case pairingDeclined(host: String)
    /// The TV's TLS certificate isn't the one it had when paired; nothing was sent.
    case certificateChanged(host: String)
    /// The TV answered with an error.
    case refused(what: String, text: String)
    case noAnswer(what: String)
    case unsupported(String)
    /// Another sequence holds the TV.
    case busy(host: String)
    /// The TV accepted the pairing, but the key store didn't keep its key.
    case keyNotKept(host: String)

    public var errorDescription: String? {
        switch self {
        case .badHost(let text):
            "\"\(text)\" isn't a TV address. Give the TV's IP address or host name, e.g. 192.168.1.68, without a port."
        case .unreachable(let host, let reason):
            "Can't reach the TV at \(host) (\(TVText.clean(reason))). Is it on, and on this Mac's network? Check its IP address too."
        case .noRemote(let host):
            "Nothing at \(host) answers like an LG TV's network remote (ports 3001 and 3000). Check the address, "
                + "and on an older TV turn on Settings → Network → LG Connect Apps."
        case .notPaired(let host):
            "Beaver isn't paired with the TV at \(host). Pair it once (a person accepts the prompt on the TV), then try again."
        case .pairingTimedOut(let host):
            "Nobody accepted the pairing prompt on the TV at \(host) in time. Pair again, then choose Accept on the TV."
        case .pairingDeclined(let host):
            "The TV at \(host) declined the pairing. Pair again, and choose Accept on the TV this time."
        case .certificateChanged(let host):
            "The TV at \(host) shows a different certificate than when it was paired, so Beaver sent it nothing. "
                + "If the TV was reset or replaced, pair it again; otherwise check that this address is still your TV."
        // Capped here, not where the TV's text arrives: remote_type scrubs the typed text out of it first.
        case .refused(let what, let text):
            "The TV refused \(what): \(TVText.clean(text)). Check that the TV is on and showing what this needs."
        case .noAnswer(let what):
            "The TV didn't answer \(what) in time. Is it still on and on the network? Try again."
        case .unsupported(let capability):
            "This TV's remote can't do \(capability) in Beaver yet."
        case .busy(let host):
            "The TV at \(host) is busy with another remote sequence. Try again in a moment."
        case .keyNotKept(let host):
            "The TV at \(host) accepted the pairing, but Beaver couldn't keep its key in the Keychain, so it isn't paired. "
                + "Pair again; if this repeats, check Beaver's entries in Keychain Access."
        }
    }
}

/// What a TV said (a model, an app title, an error), made fit for a summary, an error or the journal.
/// The TV's words are untrusted and unbounded: one line, at most 200 characters.
public enum TVText {
    public static let limit = 200

    public static func clean(_ text: String) -> String {
        let line = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).joined(separator: " ")
        return line.count > limit ? line.prefix(limit) + "…" : line
    }
}

/// One TV's remote. Calls aren't concurrent: `TVRemotes` runs one sequence at a time per TV.
/// A driver gets ready for a call (connect, register, open what the call needs) within 10 s in total.
public protocol TVRemote: Sendable {
    var capabilities: Set<RemoteCapability> { get }
    /// Sent, not acknowledged: the TV answers nothing per key.
    func press(_ key: RemoteKey) async throws
    /// Into the field the TV's on-screen keyboard is open for.
    func type(_ text: String, replace: Bool) async throws
    /// The on-screen keyboard's Enter.
    func enter() async throws
    func foregroundApp() async throws -> String?
    func apps() async throws -> [RemoteApp]
    func launch(_ appId: String) async throws
    func close(_ appId: String) async throws
    func screenshot() async throws -> RemoteImage
    func info() async throws -> RemoteInfo
    func disconnect() async
}

/// A TV address: an IP or a host name, no port.
public enum RemoteHost {
    /// Strips a scheme, port, path, an IPv4-mapped prefix (`::ffff:`) and an
    /// interface (`%en0`); lowercases. Nil when what's left isn't a host.
    public static func normalize(_ text: String) -> String? {
        var host = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        if let scheme = host.range(of: "://") { host = host[scheme.upperBound...] }
        if let path = host.firstIndex(where: { "/?#".contains($0) }) { host = host[..<path] }
        if host.hasPrefix("["), let end = host.firstIndex(of: "]") {
            host = host[host.index(after: host.startIndex)..<end]
        } else if host.filter({ $0 == ":" }).count == 1, let colon = host.firstIndex(of: ":") {
            guard host[host.index(after: colon)...].allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            host = host[..<colon]
        }
        if host.hasPrefix("::ffff:"), host.contains(".") { host = host.dropFirst(7) }
        if let zone = host.firstIndex(of: "%") { host = host[..<zone] }
        guard !host.isEmpty, host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-:".contains($0)) })
        else { return nil }
        return String(host)
    }

    /// Loopback, or one of this Mac's own addresses: an app there runs on this Mac, not on a TV.
    public static func isThisMac(_ host: String) -> Bool {
        guard let host = normalize(host) else { return false }
        if host == "localhost" || host == "::1" || host.hasPrefix("127.") { return true }
        return NetworkInterface.listInterfaces().contains { normalize($0.address) == host }
    }
}
