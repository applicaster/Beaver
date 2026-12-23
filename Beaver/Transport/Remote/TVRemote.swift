//
//  TVRemote.swift
//  Beaver
//
//  D101: a TV driven like its remote. The neutral vocabulary every driver
//  speaks (`RemoteDriver`, D104), so the tools and the strip never name a
//  vendor's protocol.
//

import Foundation
import Network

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
    /// The TV's next source (D108).
    case input = "INPUT"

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

public enum RemoteCapability: String, Sendable, CaseIterable { case keys, text, apps, screenshot, power, hold }

/// What became of a long press (D109).
public enum LongPress: Sendable, Equatable {
    /// The key was down for this long: the time asked for, or less when the call was cancelled.
    case held(Duration)
    /// The TV got one command and picked the length itself; `system` is what it runs ("Android 13").
    case timedByTV(system: String)
}

/// What a TV showed after a launch it answers nothing to (D107).
public struct LaunchSeen: Sendable, Equatable {
    /// The app asked for is in front (`changed` false: it was there already, and no launch was seen); for a link, another
    /// app than before is.
    public var confirmed: Bool
    /// The app in front at the end, as the TV names it, and whether it is another than before.
    public var foreground: String?
    public var changed: Bool
    /// Why it may not have worked, and what to do instead.
    public var hint: String
}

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

    /// How results name the TV: "OLED55C1 at 192.168.1.68", else its kind's name ("LG TV at …"), else "TV at …".
    public var label: String { "\(model.map(AppleTVRemote.product) ?? RemoteDriver.known(driver)?.name ?? "TV") at \(host)" }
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
/// `driver` is the id of the kind of remote whose words (`RemoteDriver.Texts`) a text uses; LG's by default (D104).
public enum TVRemoteError: Error, Equatable, LocalizedError {
    case badHost(String)
    case unreachable(host: String, reason: String)
    /// Nothing at that address speaks the remote's protocol.
    case noRemote(host: String, driver: String = "lg")
    case notPaired(host: String, driver: String = "lg")
    case pairingTimedOut(host: String, driver: String = "lg")
    case pairingDeclined(host: String, driver: String = "lg")
    /// The TV's TLS certificate isn't the one it had when paired; nothing was sent.
    case certificateChanged(host: String)
    /// The TV answered with an error.
    case refused(what: String, text: String)
    case noAnswer(what: String)
    /// It went out, and whether the TV did it is unknown (no answer in time, a dropped connection): never sent again,
    /// and never "nothing happened". `what` is "the OK key", "the text": never the text itself.
    case unconfirmed(what: String)
    /// A long press whose release Beaver couldn't send, or can't tell that it arrived (D109). `what` is "the OK key".
    case mayBeDown(what: String)
    /// The remote can't do this (a whole capability, or part of one): `what` says so, `instead` what to use.
    case unsupported(what: String, instead: String)
    /// The code given isn't the one the TV showed: that pairing is over.
    case wrongCode(host: String)
    /// The code given can't be the one the TV shows. Beaver sent nothing: that pairing still waits for the right one.
    case codeMistyped(host: String, driver: String = "googletv")
    /// A code came, but no pairing waits for one at that TV.
    case noPairingWaiting(host: String)
    /// A `driver` argument no kind of remote has.
    case unknownDriver(String, known: [String])
    /// Probing found no kind of remote at the host; `drivers` are the ids probed.
    case noneAnswers(host: String, drivers: [String])
    /// Probing found more than one kind of remote at the host: the caller says which.
    case severalAnswer(host: String, drivers: [String])
    /// Another sequence holds the TV.
    case busy(host: String)
    /// Beaver has no way to turn the TV on, so nothing was sent (D111): `why` says what to do about it.
    case cantTurnOn(host: String, why: String)
    /// The TV accepted the pairing, but the key store didn't keep its key.
    case keyNotKept(host: String)
    /// D105, the list of TVs: no TV has that address on it.
    case notOnList(host: String)
    /// Another TV on the list has the address.
    case addressTaken(host: String)
    /// A paired TV can't be moved there: its key would leave the local network.
    case notLocal(host: String)
    /// Another TV on the list has the name, or it as its address.
    case nameTaken(String, host: String)
    /// A name that can't be told from an address, or too long.
    case badName(String)

    private static let launchWords = "the launch of "
    /// `what` of an app's launch: a refused one gets advice of its own.
    static func launch(of appId: String) -> String { launchWords + appId }

    public var errorDescription: String? {
        switch self {
        case .badHost(let text):
            "\"\(text)\" isn't a TV address. Give the TV's IP address or host name, e.g. 192.168.1.68, without a port."
        case .unreachable(let host, let reason) where RemoteHost.simulatorUDID(host) != nil:
            "Can't reach the tvOS simulator \(host) (\(TVText.clean(reason))). "
                + "`xcrun simctl list devices booted` lists the simulators that are running, with their UDIDs."
        case .unreachable(let host, let reason):
            "Can't reach the TV at \(host) (\(TVText.clean(reason))). Is it on, and on this Mac's network? Check its IP address too."
        case .noRemote(let host, let driver):
            Self.noRemote(host, RemoteDriver.texts(of: driver).noRemote, check: RemoteDriver.texts(of: driver).check)
        case .notPaired(let host, let driver):
            "Beaver isn't paired with the TV at \(host). Pair it once (\(RemoteDriver.texts(of: driver).pairHow)), then try again."
        case .pairingTimedOut(let host, let driver):
            "Nobody accepted the pairing prompt on the TV at \(host) in time. Pair again, then \(RemoteDriver.texts(of: driver).accept)."
        case .pairingDeclined(let host, let driver):
            "The TV at \(host) \(RemoteDriver.texts(of: driver).declined). "
                + "Pair again, and \(RemoteDriver.texts(of: driver).accept) this time."
        case .certificateChanged(let host):
            "The TV at \(host) shows a different certificate than when it was paired, so Beaver sent it nothing. "
                + "If the TV was reset or replaced, pair it again; otherwise check that this address is still your TV."
        // Capped here, not where the TV's text arrives: the driver scrubs typed text out of it first.
        case .refused(let what, let text) where what.hasPrefix(Self.launchWords):
            "The TV refused \(what): \(TVText.clean(text)). Open the app with the TV's own remote; "
                + "if it doesn't open there either, reinstall it."
        case .refused(let what, let text):
            "The TV refused \(what): \(TVText.clean(text)). Check that the TV is on and showing what this needs."
        case .noAnswer(let what):
            "The TV didn't answer \(what) in time. Is it still on and on the network? Try again."
        case .unconfirmed(let what):
            "Beaver sent \(what), and the TV didn't confirm it: it may have gone through, wholly or in part. "
                + "Check the TV before sending it again."
        case .mayBeDown(let what):
            "Beaver pressed \(what) and lost the TV before it could let go: as far as Beaver knows, the key may still be down. "
                + "Look at the TV; a short press of the same key may release it."
        case .unsupported(let what, let instead):
            [what, instead].map { $0.hasSuffix(".") ? $0 : $0 + "." }.joined(separator: " ")
        case .wrongCode(let host):
            "The TV at \(host) didn't take that code, so the pairing is over. Pair again: the TV shows a new code."
        case .codeMistyped(let host, _):
            "That isn't the code the TV at \(host) shows: it has 6 characters, 0-9 and A-F. "
                + "Beaver sent nothing, so the TV still shows its code: read it again and send it."
        case .noPairingWaiting(let host):
            "No pairing with the TV at \(host) is waiting for a code: none was started, it timed out, Beaver restarted, "
                + "or the TV took its code off the screen. Start again: pair without a code, and the TV shows a new one."
        case .unknownDriver(let id, let known):
            "Beaver has no \"\(TVText.clean(id))\" TV remote. driver is one of: \(known.joined(separator: ", "))."
        case .noneAnswers(let host, let drivers):
            Self.noRemote(host, Self.noneAnswer(drivers), check: "that the TV is on and on this Mac's network")
        case .severalAnswer(let host, let drivers):
            "More than one kind of TV remote answers at \(host): "
                + drivers.map { "\(RemoteDriver.known($0)?.name ?? $0) (\($0))" }.joined(separator: ", ")
                + ". Say which with driver."
        case .busy(let host):
            "The TV at \(host) is busy with another remote sequence. Try again in a moment."
        case .cantTurnOn(let host, let why):
            "Beaver can't turn on the TV at \(host): \(why)."
        case .keyNotKept(let host):
            "Beaver couldn't keep the key for the TV at \(host) in the Keychain, so the TV isn't paired there. "
                + "Try again; if this repeats, check Beaver's entries in Keychain Access."
        case .notOnList(let host):
            "No TV at \(host) is on Beaver's list."
        case .addressTaken(let host):
            "Another TV on Beaver's list is at \(host). Forget that one first, or check the address."
        case .notLocal(let host):
            "\(host) isn't a local IP address or a .local name, so Beaver won't send this TV's key there. "
                + "Use the TV's IP address from its network settings; or forget the TV, add it at \(host) and pair it again."
        case .nameTaken(let name, let host):
            "\"\(TVText.clean(name))\" already means the TV at \(host). Choose another name."
        case .badName(let name):
            "\"\(TVText.clean(name))\" can't be a TV's name: at most \(SavedTV.nameLimit) characters, and not an IP address or a simulator's UDID."
        }
    }

    private static func noRemote(_ host: String, _ phrase: String, check: String) -> String {
        "Beaver found no TV remote at \(host): \(phrase). Check the address" + (check.isEmpty ? "." : ", and \(check).")
    }

    /// Why none of `drivers` answers, naming each kind's ports: "nothing answers like a TV remote Beaver drives (…; …)".
    static func noneAnswer(_ drivers: [String]) -> String {
        "nothing answers like a TV remote Beaver drives ("
            + drivers.map { RemoteDriver.texts(of: $0).noRemote }.joined(separator: "; ") + ")"
    }
}

/// Whether a TV is on, as far as asking quietly tells (D111): `RemoteConnection.quietPower`.
public enum TVPower: Sendable, Equatable {
    /// The TV's own word.
    case on, off
    case noAnswer
    /// Its remote's port answers, and nobody asked it more. Not the TV's word: one in standby may answer too.
    case answers
    /// It answers and doesn't say, or it can't be asked now without showing something on it.
    case unknown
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
    /// The keys this remote has: `press` gets no other.
    var keys: [RemoteKey] { get }
    /// Sent, not acknowledged: the TV answers nothing per key.
    func press(_ key: RemoteKey) async throws
    /// Down, `time`, up (D109), or the TV's own long press. Cancelling lets go at once where the remote can; the key is up
    /// again when this returns or throws, or the error says that it may not be (`mayBeDown`). `KeyHold` limits the time.
    func longPress(_ key: RemoteKey, for time: Duration) async throws -> LongPress
    /// Into the field the TV's on-screen keyboard is open for. True: the TV showed the text in its field; false: it can
    /// say so and didn't (D107); nil: this kind of TV never says.
    @discardableResult
    func type(_ text: String, replace: Bool) async throws -> Bool?
    /// Takes the last `count` characters off that field (D105: the person's Backspace).
    /// `unsupported` when the TV only takes a field's whole text and Beaver can't see what it holds.
    func erase(_ count: Int) async throws
    /// The on-screen keyboard's Enter.
    func enter() async throws
    func foregroundApp() async throws -> String?
    func apps() async throws -> [RemoteApp]
    /// Nil when the TV answers that it took the request, and that is all there is.
    @discardableResult
    func launch(_ appId: String) async throws -> LaunchSeen?
    func close(_ appId: String) async throws
    func screenshot() async throws -> RemoteImage
    /// Tells the TV to turn off, and only that (D108): a command that could turn it on is sent once the TV says it is on.
    /// False: the TV said it is off already, so nothing was sent. `TVRemotes.powerOff` is the way to it.
    func powerOff() async throws -> Bool
    /// Whether the TV is on, as it says itself (D111); nil when it answers and doesn't say. Throws `unreachable` or
    /// `noAnswer` when it doesn't answer. Ends by `deadline` whatever the TV does.
    func isOn(by deadline: ContinuousClock.Instant) async throws -> Bool?
    /// The kind's own command that turns a TV on (`RemoteDriver.hasOwnWake`), which does nothing to one that is on: never
    /// a toggle. False: nothing was sent. `TVRemotes.powerOn` is the way to it.
    func wake() async throws -> Bool
    func info() async throws -> RemoteInfo
    func disconnect() async
}

extension TVRemote {
    /// A remote without the `hold` capability. Repeated short presses are no stand-in: the app sees several of them.
    public func longPress(_ key: RemoteKey, for time: Duration) async throws -> LongPress {
        throw TVRemoteError.unsupported(what: "This TV's remote can't hold a key",
                                        instead: "Don't repeat short presses instead: the app would see each of them, not a long one")
    }

    /// A kind without a wake of its own. `KEY_POWER` and its like are toggles: never a stand-in.
    public func wake() async throws -> Bool {
        throw TVRemoteError.unsupported(what: "This TV's remote has no command that turns it on",
                                        instead: "Turn it on with its own remote")
    }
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

    /// An IP address. `IPv4Address` also reads "5" (0.0.0.5): only four parts are one a person means.
    static func isIP(_ host: String) -> Bool {
        IPv6Address(host) != nil || host.filter { $0 == "." }.count == 3 && IPv4Address(host) != nil
    }

    /// A private, link-local or loopback address, or a `.local` name. Any other name may lead anywhere: even one without a
    /// dot can be a top-level domain with an address, or get a suffix from the network's settings.
    static func isLocal(_ host: String) -> Bool {
        guard let host = normalize(host) else { return false }
        if let v6 = IPv6Address(host) {
            let bytes = [UInt8](v6.rawValue)
            return v6.isLoopback || v6.isLinkLocal || bytes[0] & 0xFE == 0xFC
        }
        guard isIP(host), let v4 = IPv4Address(host).map({ [UInt8]($0.rawValue) }) else { return host.hasSuffix(".local") }
        return switch (v4[0], v4[1]) {
        case (10, _), (127, _), (192, 168), (169, 254), (172, 16...31): true
        default: false
        }
    }

    /// A simulator on this Mac goes by its UDID (D106), the string `xcrun simctl` takes: `host` when it is one,
    /// lowercased. No TV's address or host name has a UUID's shape.
    public static func simulatorUDID(_ host: String) -> String? {
        host.count == 36 ? UUID(uuidString: host)?.uuidString.lowercased() : nil
    }

    /// Loopback, or one of this Mac's own addresses: an app there runs on this Mac, not on a TV.
    public static func isThisMac(_ host: String) -> Bool {
        guard let host = normalize(host) else { return false }
        if host == "localhost" || host == "::1" || host.hasPrefix("127.") { return true }
        return NetworkInterface.listInterfaces().contains { normalize($0.address) == host }
    }
}
