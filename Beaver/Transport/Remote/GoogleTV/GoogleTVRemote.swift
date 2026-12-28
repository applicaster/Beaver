//
//  GoogleTVRemote.swift
//  Beaver
//
//  D107: an Android TV or Google TV driven over the Android TV Remote
//  service, protocol v2 — what the Google TV phone app speaks, so nothing
//  has to be turned on at the TV. Ported from tronikos/androidtvremote2
//  0.3.3 (Apache-2.0). Beaver's certificate, one per TV, is what a paired TV
//  knows it by: pairing on port 6467 shows a code, commands go to port 6466.
//  The TV acknowledges no command, so all of them are "sent".
//

import Foundation
import Network

actor GoogleTVRemote: RemoteConnection {
    nonisolated let capabilities: Set<RemoteCapability> = [.keys, .text, .apps, .power, .hold]
    /// The ADB driver's: both send Android's keycodes.
    nonisolated let keys: [RemoteKey] = RemoteKey.allCases.filter { $0 != .exit }

    static let id = "googletv"
    /// The name a TV shows beside the code.
    static let clientName = "Beaver"
    /// UTF-16 units one `type` takes, and backspaces one `replace` sends.
    static let textLimit = 1 << 14
    static let linkLimit = 2000
    private static let moveEnd = 123, delete = 67, enterKey = 66

    /// What a test points elsewhere or shortens.
    struct Setup: Sendable {
        var pairingPort: UInt16 = 6467
        var port: UInt16 = 6466
        /// Where the connections go, for a TV whose `host` isn't this Mac (an app on this Mac has no TV to drive).
        var address: String?
        /// The local endpoint Beaver's connections ask for (`TestWaits.swift`).
        var from: NWEndpoint?
        // ponytail: a guess; a TV that takes longer to tell of its field needs more (D107, "Only a TV can tell").
        /// How long the TV gets to say what follows from what just happened: the focused field once it is ready, the
        /// field's new state after keys, the end of a connection it had closed.
        var settle: Duration = .milliseconds(300)
        /// How long a launch gets to bring another app to the front.
        var launchWatch: Duration = .seconds(4)
        /// How long the TV gets for each key before a text that follows, a guess: a SHIELD was through 200 backspaces in
        /// under 2 s, and lost a text sent 0.3 s after them.
        var keyTime: Duration = .milliseconds(15)
        var requestTimeout: Duration = .seconds(10)
        var silence: Duration = GoogleTVSession.silence
        /// Beaver's identity for a TV being paired. Making one takes up to a second of CPU.
        var identity: @Sendable () throws -> ClientIdentity = { try .generate(name: GoogleTVRemote.clientName) }
    }

    private let host: String
    private let credentials: any RemoteKeyStore
    private let timing: RemoteDriver.Timing
    private let setup: Setup

    private var session: GoogleTVSession?
    /// A pairing the TV shows a code for, until the call that brings it.
    private var pairing: Pairing?
    typealias Pairing = (link: GoogleTVLink, identity: ClientIdentity, server: (modulus: Data, exponent: Data))
    private var holdReady: ContinuousClock.Instant?

    /// The credential's `clientKey`: Beaver's certificate for this TV and its key, in DER.
    struct Stored: Codable, Equatable {
        var key: Data
        var certificate: Data
    }

    init(host: String, keys: any RemoteKeyStore, timing: RemoteDriver.Timing, setup: Setup = Setup()) {
        self.host = host
        credentials = keys
        self.timing = timing
        self.setup = setup
    }

    // MARK: - The pure parts

    /// The code as the TV has it: any case, spaces or dashes in it. One sent as a number (`code: 1234`) lost its zeros.
    static func normalized(_ code: String) -> String {
        let code = code.filter { !$0.isWhitespace && $0 != "-" }.uppercased()
        return code.isEmpty ? code : AppleTVRemote.padded(code, to: 6)
    }

    /// What `launch` sends for an app id or a link; nil for neither.
    static func link(for app: String) -> String? {
        if AndroidRemote.isAppId(app) { return "market://launch?id=\(app)" }
        guard app.utf16.count <= linkLimit, !app.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              app.wholeMatch(of: /[A-Za-z][A-Za-z0-9+.\-]*:.+/) != nil else { return nil }
        return app
    }

    static func credential(_ identity: ClientIdentity, tv certificate: Data) -> RemoteCredential {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        // Data always encodes.
        let stored = try! encoder.encode(Stored(key: identity.keyDER, certificate: identity.certificateDER))
        return RemoteCredential(driver: id, clientKey: String(decoding: stored, as: UTF8.self), certSHA256: RemoteTLS.fingerprint(certificate))
    }

    static func identity(_ credential: RemoteCredential) -> ClientIdentity? {
        guard let stored = try? JSONDecoder().decode(Stored.self, from: Data(credential.clientKey.utf8)) else { return nil }
        return try? ClientIdentity(keyDER: stored.key, certificateDER: stored.certificate)
    }

    // MARK: - TVRemote

    func press(_ key: RemoteKey) async throws {
        guard let code = AndroidRemote.keyCode(key) else {
            throw TVRemoteError.unsupported(what: "Android has no \(key.rawValue) key", instead: "Press BACK, or HOME to leave the app")
        }
        try await act("the \(key.rawValue) key", .key) { try await $0.press([code]) }
    }

    /// Both halves on one connection: an END_LONG on another would end nothing.
    func longPress(_ key: RemoteKey, for time: Duration) async throws -> LongPress {
        guard let code = AndroidRemote.keyCode(key) else {
            throw TVRemoteError.unsupported(what: "Android has no \(key.rawValue) key", instead: "Press BACK, or HOME to leave the app")
        }
        let what = "the \(key.rawValue) key", settle = setup.settle
        let session = try await session(for: what, .key)
        do {
            return try await KeyHold.run(what, for: time) {
                do { try await session.press([code], .startLong) } catch { throw TVRemoteError.unconfirmed(what: what) }
            } up: {
                try await session.press([code], .endLong)
                // A socket the TV has closed takes a write all the same; the close shows a moment later.
                try? await Task.sleep(for: settle)
                guard await session.isOpen else { throw GoogleTVLink.Failure.closed }
            }
        } catch let error as TVRemoteError {
            await closeSession()
            throw error
        }
    }

    // ponytail: a TV whose service ignores the sleep key stays on, and nothing says so; KEYCODE_POWER while it says it is
    // on is the way out (D108).
    func powerOff() async throws -> Bool {
        try await act("power off", .key) { session in
            guard await session.isOn else { return false }
            try await session.press([AndroidRemote.sleepKey])
            // The connection is closed right after: the TV gets a moment to read the key first.
            try? await Task.sleep(for: self.setup.settle)
            return true
        }
    }

    /// What the TV said last: it says so when a connection starts, and when it changes.
    func isOn(by deadline: ContinuousClock.Instant) async throws -> Bool? {
        try await ensureConnected(by: deadline).isOn
    }

    /// `KEYCODE_WAKEUP`, as over ADB, and not the power key the Google TV phone app sends: that one is a toggle, and a TV
    /// that is starting and still says it is off would turn off again. `KEYCODE_SLEEP` turns one off through this service,
    /// and HOME alone woke a SHIELD through it (D111).
    func wake() async throws -> Bool {
        try await act("power on", .key) { try await $0.press([AndroidRemote.wakeKey]) }
        return true
    }

    /// The text goes in at the cursor, through the TV's remote keyboard; clearing the field first is keys, as with ADB.
    @discardableResult
    func type(_ text: String, replace: Bool) async throws -> Bool? {
        guard text.utf16.count <= Self.textLimit else {
            throw TVRemoteError.unsupported(what: "The text is too long for a Google TV's remote", instead: "Type it in parts")
        }
        guard replace || !text.isEmpty else { return nil }
        var needs: GoogleTVWire.Features = []
        if replace { needs.insert(.key) }
        if !text.isEmpty { needs.insert(.ime) }
        // Nil: it may have got lost.
        let held: Bool? = try await act("the text", needs) { session in
            // Its field, not only its app: the two may come apart.
            if await !session.namesField { await self.settleFirst(session) }
            if replace {
                let count = min(await session.backspaces ?? AndroidRemote.clearCount, Self.textLimit)
                if count > 0 {
                    try await session.press([Self.moveEnd] + Array(repeating: Self.delete, count: count))
                    // Once it is through them the TV may tell of the field again, with new counters. A call cancelled
                    // meanwhile only waits less, and then sends no text (`insert`).
                    await session.keysSettle()
                    try? await Task.sleep(for: self.setup.settle)
                }
            }
            guard !text.isEmpty else { return await session.isOpen ? false : nil }
            let named = try await session.insert(text)
            // A socket the TV has closed takes a write all the same; the close shows a moment later. And the TV may tell
            // what the field holds now.
            try? await Task.sleep(for: self.setup.settle)
            guard await session.isOpen else { return nil }
            return switch await session.holds(text, alone: replace) {
            case true?: true
            case false?: nil
            case nil: named ? false : nil
            }
        }
        guard let held else { throw TVRemoteError.unconfirmed(what: "the text") }
        return held
    }

    func erase(_ count: Int) async throws {
        guard count > 0 else { return }
        try await act("Backspace", .key) { try await $0.press(Array(repeating: Self.delete, count: count)) }
    }

    func enter() async throws {
        try await act("Enter", .key) { try await $0.press([Self.enterKey]) }
    }

    func foregroundApp() async throws -> String? {
        let session = try await ensureConnected(by: readyDeadline())
        if await session.app == nil { await settleFirst(session) }
        return await session.app
    }

    /// The TV answers nothing, so what it names in front afterwards is all there is to say. By package it goes through the
    /// Play Store, which opens many apps no more (D107); one that isn't installed opens its store page.
    @discardableResult
    func launch(_ appId: String) async throws -> LaunchSeen? {
        guard let link = Self.link(for: appId) else {
            throw TVRemoteError.refused(what: "\"\(TVText.clean(appId))\"",
                                        text: "that is neither an Android package name (e.g. com.example.app) nor a link "
                                            + "(e.g. https://example.com/show/1), so Beaver sent nothing")
        }
        let before = try await foregroundApp(), what = TVRemoteError.launch(of: TVText.clean(appId))
        return try await act(what, .appLink) { session in
            try await session.launch(link)
            return try await self.watch(session, for: appId, inFront: before)
        }
    }

    private func watch(_ session: GoogleTVSession, for appId: String, inFront before: String?) async throws -> LaunchSeen {
        let package = AndroidRemote.isAppId(appId), end = ContinuousClock.now.advanced(by: setup.launchWatch)
        var session = session, again = false
        func seen(_ app: String?) -> LaunchSeen {
            // With no app named before, one named now may be the one that was there all along; none named (a new connection
            // that hasn't been told yet) is no change either.
            let changed = before != nil && app != nil && app != before
            return LaunchSeen(confirmed: package ? app == appId : changed, foreground: app, changed: changed, hint:
                (again ? "The TV ended the connection during the launch, so the launch may not have reached it: send it once more. "
                    + "If the answer is the same: " : "") + (package
                ? "The Play Store no longer opens many apps by package name. Launch a link the app handles instead (for a Zapp "
                    + "app its own scheme: scheme_build makes one), or pair the TV as Android TV, whose launch by package works: on "
                    + "the TV turn on Developer options → Network debugging, then remote_pair(driver: \"\(AndroidRemote.id)\")"
                : "Maybe no app on the TV handles this link, or the app in front took it"))
        }
        while true {
            let now = seen(await session.app)
            // A call cancelled meanwhile only waits less: the launch is out.
            if now.confirmed || .now >= end || Task.isCancelled { return now }
            // The TV hung up, as a SHIELD seems to on a launch by package it can't make (D107): a new connection is told
            // which app is in front, and the watch goes on there for the time that is left. Once: no new connection, or one
            // that ends too, and the launch stays unconfirmed.
            if await !session.isOpen {
                guard !again else { throw GoogleTVLink.Failure.closed }
                again = true
                session = try await ensureConnected(by: readyDeadline())
                if await session.app == nil { await settleFirst(session) }
                continue
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    func apps() async throws -> [RemoteApp] { throw Self.needsADB("can't list the apps") }
    func close(_ appId: String) async throws {
        throw Self.needsADB("can't close an app", or: "remote_press(keys: [\"HOME\"]) leaves it. ")
    }
    func screenshot() async throws -> RemoteImage { throw Self.needsADB("has no screenshot") }

    private static func needsADB(_ what: String, or first: String = "") -> TVRemoteError {
        .unsupported(what: "A Google TV's remote service \(what)",
                     instead: first + "Beaver's Android TV remote can: on the TV turn on Developer options → Network debugging, "
                         + "then remote_pair(driver: \"\(AndroidRemote.id)\")")
    }

    /// The service gives no Android version (the `app_version` in its greeting is the service's own).
    func info() async throws -> RemoteInfo {
        let session = try await ensureConnected(by: min(readyDeadline(), .now.advanced(by: timing.info)))
        return RemoteInfo(driver: Self.id, host: host, model: await session.model, osVersion: nil)
    }

    func disconnect() async {
        await closePairing()
        await closeSession()
    }

    // MARK: - Probing and pairing

    func beginHold() { holdReady = ContinuousClock.now.advanced(by: timing.ready) }

    /// Half a TLS handshake: the TV shows its certificate, and Beaver goes no further. It sent no message, so nothing
    /// shows on the TV.
    func probe() async -> TVRemoteError? {
        do {
            let link = try await open(setup.pairingPort, nil, by: readyDeadline()) { _ in false }
            await link.close()
            return nil
        } catch GoogleTVLink.Failure.rejected {
            return nil
        } catch GoogleTVLink.Failure.closed {
            return .refused(what: "the connection", text: "it hangs up before its remote service says anything. Restart the TV, then try again")
        } catch {
            return tvError(error, what: "the connection") as? TVRemoteError ?? .unreachable(host: host, reason: error.localizedDescription)
        }
    }

    /// Without a code: a TV that still takes Beaver's certificate is `.paired(already: true)`; else the TV shows a code
    /// and this connection waits for the call with it. A mistyped code leaves it waiting; one the TV got ends it.
    func pair(code: String?, until deadline: ContinuousClock.Instant) async throws -> PairStep {
        guard let code else { return try await startPairing(until: deadline) }
        guard let waiting = await openPairing() else { throw TVRemoteError.noPairingWaiting(host: host) }
        guard let hash = GoogleTVWire.Pairing.hash(code: Self.normalized(code), client: try waiting.identity.publicKey(),
                                                   server: waiting.server) else {
            throw TVRemoteError.codeMistyped(host: host)
        }
        pairing = nil
        do {
            try await step(waiting.link, GoogleTVWire.Pairing.secret(hash), .secretAck, by: min(deadline, .now.advanced(by: setup.requestTimeout)))
        } catch {
            await waiting.link.close()
            throw switch error {
            case is Refusal, GoogleTVLink.Failure.closed: TVRemoteError.wrongCode(host: host)
            default: tvError(error, what: "the code")
            }
        }
        await waiting.link.close()
        credentials.save(Self.credential(waiting.identity, tv: waiting.link.certificate), for: host)
        return .paired(already: false)
    }

    private func startPairing(until deadline: ContinuousClock.Instant) async throws -> PairStep {
        await closePairing()
        if credentials.load(host) != nil {
            do {
                _ = try await ensureConnected(by: min(readyDeadline(), deadline))
                return .paired(already: true)
            } catch TVRemoteError.notPaired {}
        }
        let identity = try setup.identity()
        // Its own budget: the attempt above may have spent the hold's.
        let ready = min(deadline, .now.advanced(by: timing.ready))
        var opened: GoogleTVLink?
        do {
            let link = try await open(setup.pairingPort, identity, by: ready) { _ in true }
            opened = link
            guard let server = ClientIdentity.rsaPublicKey(ofCertificate: link.certificate) else {
                throw TVRemoteError.refused(what: "pairing", text: "its certificate has no RSA key, and the code is checked with one")
            }
            try await step(link, GoogleTVWire.Pairing.request(clientName: Self.clientName), .requestAck, by: ready)
            try await step(link, GoogleTVWire.Pairing.options, .options, by: ready)
            try await step(link, GoogleTVWire.Pairing.configuration, .configurationAck, by: ready)
            pairing = (link, identity, server)
            return .codeShown
        } catch {
            await opened?.close()
            throw tvError(error, what: "the pairing request")
        }
    }

    /// The TV answered a pairing step with a status that isn't OK.
    private struct Refusal: Error { let status: Int }

    /// A pairing message and the one answer that lets it go on.
    private func step(_ link: GoogleTVLink, _ message: Data, _ expected: GoogleTVWire.Pairing.Reply,
                      by deadline: ContinuousClock.Instant) async throws {
        try await link.send([message], by: deadline)
        let reply = try GoogleTVWire.Pairing.reply(try await link.next(by: deadline))
        if case .refused(let status) = reply { throw Refusal(status: status) }
        guard reply == expected else { throw Protobuf.Malformed(reason: "an answer that doesn't belong there") }
    }

    /// The pairing that waits for its code; nil once the TV closed it (it took the code off its screen).
    func openPairing() async -> Pairing? {
        if let waiting = pairing, await waiting.link.isOpen { return waiting }
        await closePairing()
        return nil
    }

    private func closePairing() async {
        let waiting = pairing
        pairing = nil
        await waiting?.link.close()
    }

    // MARK: - Connecting

    private var closedError: TVRemoteError { .unreachable(host: host, reason: "the TV closed the connection") }
    private var notPaired: TVRemoteError { .notPaired(host: host, driver: Self.id) }

    private func readyDeadline() -> ContinuousClock.Instant { holdReady ?? ContinuousClock.now.advanced(by: timing.ready) }

    /// A connection the TV takes commands on. The stored certificate stays whatever happens, but for one that can't be
    /// read: a TV that hung up may have had another reason, and a new pairing replaces it.
    private func ensureConnected(by deadline: ContinuousClock.Instant) async throws -> GoogleTVSession {
        if let session, await session.isOpen { return session }
        session = nil
        guard let credential = credentials.load(host) else { throw notPaired }
        guard let identity = Self.identity(credential), let pinned = credential.certSHA256 else {
            credentials.remove(host)
            throw notPaired
        }
        guard ContinuousClock.now < deadline else { throw closedError }
        let host = host
        let link: GoogleTVLink
        do {
            link = try await open(setup.port, identity, by: deadline) { certificate in
                do {
                    _ = try RemoteTLS.checkCertificate(stored: pinned, presented: RemoteTLS.fingerprint(certificate), host: host)
                    return true
                } catch { return false }
            }
        } catch {
            throw Self.hungUp(error) ? notPaired : tvError(error, what: "the connection")
        }
        let started = GoogleTVSession(link, silence: setup.silence, requestTimeout: setup.requestTimeout, keyTime: setup.keyTime)
        do {
            try await started.start(by: deadline)
        } catch {
            await link.close()
            // TLS was fine, and then the TV hung up without a word: how it turns away a certificate it doesn't know.
            let heard = await started.heard
            throw Self.hungUp(error) && !heard ? notPaired : tvError(error, what: "the connection")
        }
        session = started
        return started
    }

    private static func hungUp(_ error: any Error) -> Bool {
        switch error as? GoogleTVLink.Failure { case .closed, .tls: true; default: false }
    }

    /// `GoogleTVLink.Failure`, but for a deadline: nothing answered.
    private func open(_ port: UInt16, _ identity: ClientIdentity?, by deadline: ContinuousClock.Instant,
                      accept: @escaping @Sendable (Data) -> Bool) async throws -> GoogleTVLink {
        do {
            return try await GoogleTVLink.open(host: setup.address ?? host, port: port, identity: identity, from: setup.from, by: deadline,
                                               accept: accept)
        } catch GoogleTVLink.Failure.timedOut {
            throw TVRemoteError.unreachable(host: host, reason: "it doesn't answer")
        }
    }

    /// The TV says which app is in front and which field has focus right after it is ready: the first call on a
    /// connection gives it a moment to.
    private func settleFirst(_ session: GoogleTVSession) async {
        try? await Task.sleep(until: await session.ready.advanced(by: setup.settle), clock: .continuous)
    }

    /// Sends something on a connection that is ready. Once it may have gone out, a failure is `.unconfirmed`: nothing
    /// here is sent twice.
    @discardableResult
    private func act<T: Sendable>(_ what: String, _ needs: GoogleTVWire.Features,
                                  _ send: (GoogleTVSession) async throws -> T) async throws -> T {
        let session = try await session(for: what, needs)
        do {
            return try await send(session)
        } catch {
            await closeSession()
            throw TVRemoteError.unconfirmed(what: what)
        }
    }

    /// A connection that is ready, to a TV that takes what `what` needs.
    private func session(for what: String, _ needs: GoogleTVWire.Features) async throws -> GoogleTVSession {
        let session = try await ensureConnected(by: readyDeadline())
        let missing = needs.subtracting(await session.features)
        guard missing.isEmpty else {
            let kind = missing.contains(.key) ? "keys" : missing.contains(.ime) ? "text" : "app links"
            // At most `TVText.limit` characters.
            throw TVRemoteError.refused(what: what, text: "its remote service takes no \(kind) from Beaver. Clearing the storage of the "
                + "TV's system app Android TV Remote Service may help; then pair again")
        }
        return session
    }

    private func closeSession() async {
        let open = session
        session = nil
        await open?.close()
    }

    /// What a failure means to the call doing `what`.
    private func tvError(_ error: any Error, what: String) -> any Error {
        switch error {
        // Not TLS on the port: something else listens there.
        case GoogleTVLink.Failure.refused, GoogleTVLink.Failure.tls: TVRemoteError.noRemote(host: host, driver: Self.id)
        case GoogleTVLink.Failure.unreachable(let why): TVRemoteError.unreachable(host: host, reason: why)
        case GoogleTVLink.Failure.timedOut: TVRemoteError.noAnswer(what: what)
        case GoogleTVLink.Failure.closed: closedError
        case GoogleTVLink.Failure.rejected: TVRemoteError.certificateChanged(host: host)
        case GoogleTVLink.Failure.malformed(let reason): unreadable(reason, what)
        case let error as Protobuf.Malformed: unreadable(error.reason, what)
        case let refusal as Refusal: TVRemoteError.refused(what: what, text: "it answered with status \(refusal.status); pair again")
        default: error
        }
    }

    private func unreadable(_ reason: String, _ what: String) -> TVRemoteError {
        .refused(what: what, text: "the TV sent \(reason), so Beaver closed the connection")
    }
}

extension RemoteDriver {
    /// Android TV and Google TV over the TV's own remote service (D107). `setup`: tests point it at a fake TV.
    static func googleTV(_ setup: GoogleTVRemote.Setup = GoogleTVRemote.Setup()) -> RemoteDriver {
        RemoteDriver(
            id: GoogleTVRemote.id, name: "Google TV", platforms: ["android_tv"], pairing: .code,
            capabilities: [.keys, .text, .apps, .power, .hold], keys: RemoteKey.allCases.filter { $0 != .exit },
            yieldsTo: [AndroidRemote.id], hasOwnWake: true, quietCheckConnects: true, showsWhenConnected: true,
            extras: ["typing more than plain ASCII", "working with no developer mode on the TV"],
            texts: Texts(noRemote: "nothing answers like a Google TV's remote service on ports 6467 and 6466",
                         check: "that the TV is awake and runs Android TV or Google TV (nothing has to be turned on in its "
                             + "settings: it is the remote the Google TV phone app uses)",
                         pairHow: "the TV shows a code of 6 characters, 0-9 and A-F, that a person reads",
                         accept: "type the code the TV shows",
                         pairingLine: "Type the code the TV shows",
                         wakeSetting: "“Remote start” or a network standby"),
            make: { host, keys, timing in GoogleTVRemote(host: host, keys: keys, timing: timing, setup: setup) })
    }
}
