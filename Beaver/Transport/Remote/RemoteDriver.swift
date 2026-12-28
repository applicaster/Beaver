//
//  RemoteDriver.swift
//  Beaver
//
//  D104: one kind of TV remote — LG's SSAP so far; Samsung, Android TV and
//  Apple TV next. `TVRemotes`, the tools and the strip know a kind of remote
//  only through this value, so adding one is a `RemoteConnection` and one
//  more entry in `RemoteDriver.all`.
//

import Foundation
import Synchronization

/// One kind of TV remote. The registry, the tools and the strip know a driver only through this.
public struct RemoteDriver: Sendable {
    public enum Pairing: Sendable { case prompt, code }

    /// The phrases that differ per kind of remote (design §3.6). LG's are what 4.26.0 said.
    public struct Texts: Sendable {
        /// "nothing answers like an LG TV's remote on ports 3001 and 3000" — after "… at <host>: "
        public var noRemote: String
        /// What to check on the TV when nothing answers; may be empty. LG: "on an older TV turn on Settings → Network → LG Connect Apps"
        public var check: String
        /// What a person does at the TV to pair. LG: "a person accepts the prompt on the TV"
        public var pairHow: String
        /// What to choose on the TV, for pairingTimedOut / pairingDeclined. LG: "choose Accept on the TV"
        public var accept: String
        /// The strip's line while a pairing waits on the TV. LG: "Accept the prompt on the TV…"
        public var pairingLine: String
        /// What the TV did, for pairingDeclined — after "The TV at <host> ". A kind whose TVs report something else the
        /// same way says so here.
        public var declined = "declined the pairing"
        /// The TV's setting that lets a magic packet turn it on (D111); empty where none is known.
        public var wakeSetting = ""
        /// What to check on a TV that didn't come on: "check …".
        public var wakeCheck: String {
            (wakeSetting.isEmpty ? "" : "the TV's setting \(wakeSetting) and ") + "that the TV and this Mac are on the same network"
        }
    }

    /// A remote's budgets (D101): getting ready per hold, the best-effort model and OS read, a probe.
    /// The registry probes on a remote made for that alone, whose `ready` is the probe's budget too.
    public struct Timing: Sendable { public var ready: Duration; public var info: Duration; public var probe: Duration }

    /// "lg" | "samsung" | "androidtv" | "googletv" | "appletv": what credentials, `driver` arguments and errors name.
    public let id: String
    /// "LG TV": how results name a TV whose model isn't known.
    public let name: String
    /// The session platforms this kind of TV's apps report, lowercased: ["lg_tv"].
    public let platforms: Set<String>
    public let pairing: Pairing
    public let capabilities: Set<RemoteCapability>
    /// The keys this kind of remote has, in `RemoteKey`'s order.
    public let keys: [RemoteKey]
    /// Whether `foregroundApp()` can say which app is in front: results suggest checking it only then.
    public var knowsForegroundApp = true
    /// Whether `enter()` can work: `remote_type` refuses `submit` and the strip shows no Enter without it.
    public var hasEnter = true
    /// Keys it has and can't hold, though it holds others (D109).
    public var unheldKeys: Set<RemoteKey> = []
    /// Whether letting go ends a long press. Without it the whole length goes out with the press (D109).
    public var endsHolds = true
    /// Whether this kind of remote drives a simulator on this Mac, whose `host` is its UDID (D106). No other driver
    /// is ever pointed at one.
    public var drivesSimulators = false
    /// The kinds that do more on a TV where both answer: probing leaves this one out there (D107).
    public var yieldsTo: Set<String> = []
    /// Whether `wake()` can turn a TV on that still answers (D111). Any kind may be turned on by a magic packet.
    public var hasOwnWake = false
    /// Whether asking quietly if the TV is on (`quietPower`) connects to it when Beaver isn't connected: asked less often
    /// while it gives no answer.
    public var quietCheckConnects = false
    /// Whether a connected remote of this kind can show on the TV: some Google TVs put "Use keyboard on mobile device
    /// screen" in place of their own keyboard while one is connected (D107). A TV nobody chose is then only asked over a
    /// connection Beaver has anyway (D113).
    public var showsWhenConnected = false
    /// A box that turns the TV it is plugged into on and off with it (HDMI-CEC), if that TV's settings let it.
    public var drivesItsScreen = false
    /// What it has over another kind of the same TV that no capability tells: lost when that kind is paired instead.
    public var extras: [String] = []
    public let texts: Texts
    /// A remote for one TV. The key store it gets shows it only this driver's credential.
    let make: @Sendable (_ host: String, _ keys: any RemoteKeyStore, _ timing: Timing) -> any RemoteConnection

    public func canHold(_ key: RemoteKey) -> Bool {
        capabilities.contains(.hold) && keys.contains(key) && !unheldKeys.contains(key)
    }

    /// What this remote does and `other`'s doesn't, in words: a TV's address holds one pairing (D107), so pairing it as
    /// `other` loses these.
    func lost(to other: RemoteDriver) -> [String] {
        let words: [RemoteCapability: String] = [.keys: "keys", .text: "typing", .apps: "launching apps", .screenshot: "screenshots",
                                                 .power: "turning the TV off", .hold: "long presses"]
        let gone = capabilities.subtracting(other.capabilities)
        return RemoteCapability.allCases.filter(gone.contains).compactMap { words[$0] }
            + (endsHolds && !other.endsHolds && capabilities.intersection(other.capabilities).contains(.hold)
                ? ["a long press that holds the key for real"] : [])
            + (platforms.isDisjoint(with: other.platforms) ? [] : extras)
    }

    /// Every kind of TV Beaver drives.
    public static let all: [RemoteDriver] = [.lg(), .samsung(), .androidTV(), .googleTV(), .appleTV()]

    public static func named(_ id: String) -> RemoteDriver? { all.first { $0.id == id } }

    public static func forPlatform(_ platform: String?) -> RemoteDriver? { forPlatform(platform, among: all) }

    /// The first of `all(for:among:)`: enough to know that there is one.
    static func forPlatform(_ platform: String?, among drivers: [RemoteDriver]) -> RemoteDriver? {
        all(for: platform, among: drivers).first
    }

    /// Android TV has two (D107). Platforms are compared lowercased: a tvOS app's session says "tvOS".
    static func all(for platform: String?, among drivers: [RemoteDriver]) -> [RemoteDriver] {
        guard let platform = platform?.lowercased() else { return [] }
        return drivers.filter { $0.platforms.contains(platform) }
    }

    /// "LG TV", "LG TV and Samsung TV", "LG TV, Samsung TV and Apple TV".
    static func names(_ drivers: [RemoteDriver]) -> String {
        let names = drivers.map(\.name)
        guard names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
    }

    // MARK: - By id

    /// An error and a `RemoteInfo` carry only a driver's id: its name and texts are looked up here, among `all` and
    /// every driver a `TVRemotes` was made with (a test's fakes included).
    private static let registered = Mutex<[String: RemoteDriver]>(
        Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }))

    static func register(_ drivers: [RemoteDriver]) {
        registered.withLock { for driver in drivers { $0[driver.id] = driver } }
    }

    static func known(_ id: String) -> RemoteDriver? { registered.withLock { $0[id] } }

    /// The driver's texts; for an id no driver has (no kind of remote picked yet), words that fit any TV.
    static func texts(of id: String) -> Texts {
        known(id)?.texts ?? Texts(noRemote: "nothing answers like a TV remote Beaver drives", check: "",
                                  pairHow: "a person at the TV allows it", accept: "allow it on the TV",
                                  pairingLine: "Allow the pairing on the TV…")
    }

    // MARK: - LG

    /// LG webOS (D101). `urls` maps a host to its SSAP URL candidates: tests point it at a fake TV.
    static func lg(urls: @escaping @Sendable (String) -> [URL] = { LGRemote.ssapURLs($0) },
                   requestTimeout: Duration = .seconds(10)) -> RemoteDriver {
        RemoteDriver(
            id: "lg", name: "LG TV", platforms: ["lg_tv"], pairing: .prompt,
            capabilities: [.keys, .text, .apps, .screenshot, .power], keys: RemoteKey.allCases,
            texts: Texts(noRemote: "nothing answers like an LG TV's remote on ports 3001 and 3000",
                         check: "on an older TV turn on Settings → Network → LG Connect Apps",
                         pairHow: "a person accepts the prompt on the TV",
                         accept: "choose Accept on the TV",
                         pairingLine: "Accept the prompt on the TV…",
                         wakeSetting: "“Turn on via Wi-Fi” (Mobile TV On)"),
            make: { host, keys, timing in
                LGRemote(host: host, keys: keys, urls: urls, connectTimeout: timing.ready, requestTimeout: requestTimeout,
                         infoTimeout: timing.info)
            })
    }
}

/// What a driver's remote is to the registry: `TVRemote` (what tool bodies and the strip get) plus what only
/// `TVRemotes` calls. `disconnect()` must not block: the registry awaits it while it holds the TV, and right after
/// giving up on a probe that may still be stuck.
protocol RemoteConnection: TVRemote {
    /// The registry got the TV for a sequence: getting ready shares one budget from now (D101).
    func beginHold() async
    /// Nil when this kind of remote answers at the host. Never pairs, prompts or shows a code.
    func probe() async -> TVRemoteError?
    /// Whether the TV is on, asked when nobody clicked anything (D111): it shows nothing on the TV, wakes nothing and
    /// pairs nothing. `unknown` when that can't be had now.
    func quietPower(by deadline: ContinuousClock.Instant) async -> TVPower
    /// The only call that may make the TV prompt or show a code. `code` nil starts a pairing; a `.code` driver
    /// answers `.codeShown` and keeps the half-done pairing for the call that brings the code.
    func pair(code: String?, until deadline: ContinuousClock.Instant) async throws -> PairStep
}

extension RemoteConnection {
    /// For a kind that `isOn` can ask without showing anything on the TV.
    func quietPower(by deadline: ContinuousClock.Instant) async -> TVPower { await askPower(by: deadline) }

    func askPower(by deadline: ContinuousClock.Instant) async -> TVPower {
        do {
            guard let on = try await isOn(by: deadline) else { return .unknown }
            return on ? .on : .off
        } catch {
            switch error as? TVRemoteError { case .unreachable, .noAnswer, .noRemote: return .noAnswer; default: return .unknown }
        }
    }
}

enum PairStep: Sendable, Equatable { case paired(already: Bool), codeShown }
