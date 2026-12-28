//
//  SamsungRemote.swift
//  Beaver
//
//  D104: a Samsung Tizen TV's network remote — the `samsung.remote.control`
//  channel SmartThings and samsung-tv-ws-api speak, and the REST calls next
//  to it, all on https/wss port 8002. The TV prompts once and answers with a
//  token that later connections carry. Samsung publishes no reference: the
//  wire is plans/2026-12-12-tv-remote-wire-samsung.md, with its sources.
//

import Foundation
import Synchronization

actor SamsungRemote: RemoteConnection {
    nonisolated let capabilities: Set<RemoteCapability> = [.keys, .text, .apps, .power, .hold]
    nonisolated let keys: [RemoteKey] = RemoteKey.allCases

    struct Endpoints: Sendable { var rest: URL; var channel: URL }

    /// The TV binds its token to this name: another name is another prompt.
    static let clientName = "Beaver"
    /// The info document, an app call's reply, one channel message: what the TV may send, at most.
    static let infoLimit = 256 << 10, replyLimit = 64 << 10, messageLimit = 1 << 20
    /// Apps listed at most: the TV's list is untrusted and unbounded.
    static let appsLimit = 500

    private static let id = "samsung"

    private let host: String
    private let credentials: any RemoteKeyStore
    private let endpoints: Endpoints
    private let timing: RemoteDriver.Timing
    private let requestTimeout: Duration
    private let appsTimeout: Duration
    private let keyGap: Duration
    private let delegate: SessionDelegate
    private let session: URLSession

    private var channel: URLSessionWebSocketTask?
    /// When getting ready must be done in the current hold (`beginHold`); nil for a remote never held.
    private var holdReady: ContinuousClock.Instant?
    /// Events nobody waited for yet, newest last; a few, since the TV's chatter is unbounded.
    private var inbox: [JSON] = []
    private var waiter: (token: Int, events: Set<String>, continuation: CheckedContinuation<JSON, any Error>)?
    private var lastToken = 0
    /// Why the channel closed, when it wasn't just closed: a message over `messageLimit`.
    private var dropReason: TVRemoteError?
    private var keyboard = Keyboard.unknown
    /// `custom.remote.textReceived` went out for the keyboard open now.
    private var textStarted = false
    /// Texts sent into this field that the TV hasn't echoed yet, oldest first; never a password field's.
    private var unechoed: [String] = []
    /// Messages read from the TV: tests wait on it before acting on what the TV said.
    private(set) var received = 0

    /// What the TV's keyboard events said on this connection (design §4.5).
    private enum Keyboard {
        /// No event yet: open before Beaver connected, or a firmware that sends none.
        case unknown
        /// `text` is the field's whole text, nil until an `imeUpdate` said it (and always for a password, or a field
        /// whose `imeStart` Beaver didn't see: `secret` then, since it may be one).
        case open(text: String?, secret: Bool)
        case closed
    }

    init(host: String, keys: any RemoteKeyStore,
         endpoints: @escaping @Sendable (String) -> Endpoints = SamsungRemote.endpoints,
         timing: RemoteDriver.Timing, requestTimeout: Duration = .seconds(10),
         appsTimeout: Duration = .seconds(3), keyGap: Duration = .milliseconds(120)) {
        self.host = host
        credentials = keys
        self.endpoints = endpoints(host)
        self.timing = timing
        self.requestTimeout = requestTimeout
        self.appsTimeout = appsTimeout
        self.keyGap = keyGap
        delegate = SessionDelegate(host: host, keys: keys)
        session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    // MARK: - The pure parts

    /// One port for all of it (design §4.2): the app calls then sit under the same pinned certificate.
    // ponytail: design §8 Samsung 1 — a firmware that serves the app calls only on plain 8001 needs a second base URL.
    static func endpoints(_ host: String) -> Endpoints {
        let bracketed = host.contains(":") ? "[\(host)]" : host
        // A normalized host is letters, digits and ".-:": these parse.
        return Endpoints(rest: URL(string: "https://\(bracketed):8002")!, channel: URL(string: "wss://\(bracketed):8002")!)
    }

    static func channelURL(_ base: URL, token: String?) -> URL {
        var text = base.absoluteString
        if text.hasSuffix("/") { text.removeLast() }
        text += "/api/v2/channels/samsung.remote.control?name=" + encoded(Data(clientName.utf8).base64EncodedString())
        if let token, !token.isEmpty { text += "&token=" + encoded(token) }
        return URL(string: text) ?? base
    }

    /// Strictly percent-encoded: a token with `&`, `=` or `+` stays one parameter.
    private static func encoded(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? ""
    }

    /// The TV ignores a name it doesn't know, saying nothing: these are what the clients in the notes send.
    // ponytail: design §8 Samsung 4 — check KEY_REWIND (not KEY_REW), KEY_BLUE (not KEY_CYAN), KEY_EXIT and KEY_MENU on a TV.
    static func keyName(_ key: RemoteKey) -> String {
        switch key {
        case .up: "KEY_UP"
        case .down: "KEY_DOWN"
        case .left: "KEY_LEFT"
        case .right: "KEY_RIGHT"
        case .ok: "KEY_ENTER"
        case .back: "KEY_RETURN"
        case .home: "KEY_HOME"
        case .menu: "KEY_MENU"
        case .info: "KEY_INFO"
        case .exit: "KEY_EXIT"
        case .play: "KEY_PLAY"
        case .pause: "KEY_PAUSE"
        case .stop: "KEY_STOP"
        case .rewind: "KEY_REWIND"
        case .fastForward: "KEY_FF"
        case .red: "KEY_RED"
        case .green: "KEY_GREEN"
        case .yellow: "KEY_YELLOW"
        case .blue: "KEY_BLUE"
        case .digit0, .digit1, .digit2, .digit3, .digit4, .digit5, .digit6, .digit7, .digit8, .digit9: "KEY_\(key.rawValue)"
        case .volumeUp: "KEY_VOLUP"
        case .volumeDown: "KEY_VOLDOWN"
        case .mute: "KEY_MUTE"
        case .channelUp: "KEY_CHUP"
        case .channelDown: "KEY_CHDOWN"
        case .input: "KEY_SOURCE"
        }
    }

    /// What a key message does: a whole press, or one half of it (D109).
    enum KeyCommand: String { case click = "Click", press = "Press", release = "Release" }

    static func keyMessage(_ key: RemoteKey, _ command: KeyCommand = .click) -> JSON { keyMessage(keyName(key), command) }

    private static func keyMessage(_ name: String, _ command: KeyCommand = .click) -> JSON {
        ["method": "ms.remote.control",
         "params": ["Cmd": .string(command.rawValue), "DataOfCmd": .string(name), "Option": "false", "TypeOfRemote": "SendRemoteKey"]]
    }

    /// The field's whole new text: `SendInputString` replaces what the field holds (design §4.5).
    static func textMessage(_ text: String) -> JSON {
        ["method": "ms.remote.control",
         "params": ["Cmd": .string(Data(text.utf8).base64EncodedString()), "DataOfCmd": "base64", "TypeOfRemote": "SendInputString"]]
    }

    static let enterMessage: JSON = ["method": "ms.remote.control", "params": ["TypeOfRemote": "SendInputEnd"]]

    static func emit(_ event: String, to: String) -> JSON {
        ["method": "ms.channel.emit", "params": ["event": .string(event), "to": .string(to)]]
    }

    /// `ms.channel.connect`'s token: a string, or a number on some firmware.
    static func token(in connect: JSON) -> String? {
        switch connect["data"]?["token"] {
        case .string(let token)?: token.isEmpty ? nil : token
        case let number?: number.int.map(String.init)
        default: nil
        }
    }

    /// What may go into an app call's path: a store id (digits) or a Tizen id (`<package>.<name>`), nothing that
    /// could leave the path (`/`, `?`, `%`, a dot segment).
    static func isAppId(_ id: String) -> Bool {
        (1...128).contains(id.count) && id != "." && id != ".."
            && id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
    }

    /// A failed connection, in the words of the TV kind it was.
    static func connectError(_ error: any Error, host: String) -> any Error {
        switch LGRemote.connectError(error, host: host) {
        case TVRemoteError.noRemote: TVRemoteError.noRemote(host: host, driver: id)
        case let other: other
        }
    }

    // MARK: - TVRemote

    func press(_ key: RemoteKey) async throws {
        try await ensureConnected(by: readyDeadline())
        try await send(Self.keyMessage(key))
        try await settle("the \(key.rawValue) key")
    }

    // ponytail: what a TV does with a `Press` whose channel drops before its `Release` is unknown (D109, "Only a TV can tell").
    func longPress(_ key: RemoteKey, for time: Duration) async throws -> LongPress {
        try await ensureConnected(by: readyDeadline())
        let what = "the \(key.rawValue) key"
        return try await KeyHold.run(what, for: time, gap: keyGap) {
            try await self.send(Self.keyMessage(key, .press))
        } up: {
            try await self.send(Self.keyMessage(key, .release))
            try await self.settle(what)
        }
    }

    /// `KEY_POWER` is a toggle, so the TV's description is read first: one in standby gets nothing, or it would turn on.
    // ponytail: TVs from before 2019 or so name no `PowerState`: one whose remote connects is taken to be on (D108).
    func powerOff() async throws -> Bool {
        guard try await isOn(by: readyDeadline()) != false else { return false }
        try await ensureConnected(by: readyDeadline())
        try await send(Self.keyMessage("KEY_POWER"))
        try await settle("power off")
        return true
    }

    /// From the TV's description: no pairing, and nothing shows on the TV.
    func isOn(by deadline: ContinuousClock.Instant) async throws -> Bool? {
        try await document(by: deadline)["device"]?["PowerState"]?.string.map { $0 != "standby" }
    }

    /// One that names no `PowerState` and answers is shown as on.
    func quietPower(by deadline: ContinuousClock.Instant) async -> TVPower {
        let power = await askPower(by: deadline)
        return power == .unknown ? .answers : power
    }

    /// Waits the key gap after a send (keys sent back to back get lost on the TV), then checks the channel: the TV
    /// acknowledges nothing, so one that dropped meanwhile may or may not have acted on it: `.unconfirmed`.
    private func settle(_ what: String) async throws {
        let sent = channel
        try await Task.sleep(for: keyGap)
        guard let sent, sent === channel else { throw TVRemoteError.unconfirmed(what: what) }
    }

    // ponytail: design §8 Samsung 3 — `SendInputString` replacing the field is seen on a 2021 TV and a 2018 one (Tizen 4,
    // which took a string silently with no keyboard open: D104); the ime events on the 2021 TV only. Check Tizen 6.5.
    @discardableResult
    func type(_ text: String, replace: Bool) async throws -> Bool? {
        try await ensureConnected(by: readyDeadline())
        let whole: String
        switch keyboard {
        case .closed:
            throw TVRemoteError.refused(what: "the text", text: "no keyboard is open on the TV: focus a text field and press OK first")
        case .open(let field?, secret: false) where !replace:
            whole = field + text
        default:
            guard replace else {
                throw TVRemoteError.unsupported(
                    what: "A Samsung TV takes a field's whole text, and Beaver can't see what this field holds, so it can't add to it",
                    instead: "send the whole text: remote_type(text: \"<the whole text>\", replace: true)")
            }
            whole = text
        }
        // Some TVs take text only after this broadcast (samsung-tv-ws-api sends it once per keyboard: `imeStart` resets it).
        if !textStarted {
            try await send(Self.emit("custom.remote.textReceived", to: "broadcast"))
            textStarted = true
        }
        try await send(Self.textMessage(whole))
        // The TV echoes it in an imeUpdate; until then a second call builds on what was sent.
        if case .open(_, let secret) = keyboard {
            keyboard = .open(text: secret ? nil : whole, secret: secret)
            if !secret { unechoed = unechoed.suffix(31) + [whole] }  // Some TV may echo nothing.
        }
        try await settle("the text")
        return nil
    }

    func erase(_ count: Int) async throws {
        try await ensureConnected(by: readyDeadline())
        guard case .open(let field?, secret: false) = keyboard else {
            // No keyboard, or a field Beaver can't see: adding nothing to it fails the same way, in the same words.
            try await type("", replace: false)
            return
        }
        try await type(String(field.dropLast(count)), replace: true)
    }

    func enter() async throws {
        try await ensureConnected(by: readyDeadline())
        try await send(Self.enterMessage)
        try await settle("Enter")
    }

    /// The API answers only "is app X visible", never "which app is in front".
    func foregroundApp() async throws -> String? { nil }

    // ponytail: wire notes (c) — only 2019 and older firmware answers ed.installedApp.get; check on Tizen 4.0.
    func apps() async throws -> [RemoteApp] {
        try await ensureConnected(by: readyDeadline())
        inbox.removeAll { $0["event"]?.string == "ed.installedApp.get" }
        try await send(Self.emit("ed.installedApp.get", to: "host"))
        let reply = try await event(["ed.installedApp.get"], by: .now.advanced(by: min(appsTimeout, requestTimeout)),
                                    orThrow: TVRemoteError.unsupported(
                                        what: "This Samsung TV doesn't list its apps (2020 and newer models)",
                                        instead: "launch by id: the store's numeric id, or the Tizen id <package>.<name> "
                                            + "that `sdb shell 0 applist` prints"))
        return (reply["data"]?["data"]?.array ?? []).prefix(Self.appsLimit).compactMap { app in
            guard let id = app["appId"]?.string else { return nil }
            return RemoteApp(id: TVText.clean(id), title: TVText.clean(app["name"]?.string ?? id))
        }
    }

    @discardableResult
    func launch(_ appId: String) async throws -> LaunchSeen? {
        try await appCall("POST", appId, what: TVRemoteError.launch(of: appId))
        return nil
    }

    func close(_ appId: String) async throws { try await appCall("DELETE", appId, what: "the close of \(appId)") }

    func screenshot() async throws -> RemoteImage {
        throw TVRemoteError.unsupported(what: "A Samsung TV's network remote has no screenshot",
                                        instead: "X-Ray's `ui` toolbox reads the screen in the app (`toolboxes_list`)")
    }

    /// The model from the info document; the document has no Tizen version (the app's session carries it).
    /// A TV that doesn't answer, or is in standby, throws: a paired TV that is off isn't "paired, model unknown".
    /// Its own budget, even after a pairing that took the hold's.
    func info() async throws -> RemoteInfo {
        let deadline = ContinuousClock.now.advanced(by: timing.info)
        let document = try await drivable(document(by: deadline))
        // The document answers anyone: only the channel says whether the TV still knows the token. A channel too slow
        // for the budget leaves the document's answer.
        do {
            try await ensureConnected(by: deadline)
        } catch let error as TVRemoteError {
            switch error {
            case .notPaired, .certificateChanged: throw error
            default: break
            }
        }
        return RemoteInfo(driver: Self.id, host: host, model: document["device"]?["modelName"]?.string.map(TVText.clean),
                          osVersion: nil)
    }

    func disconnect() async { closeChannel() }

    // MARK: - Pairing and probing

    /// Opens the channel, carrying the stored token if there is one, and waits until `deadline` for the TV's verdict:
    /// a person choosing Allow, or the TV knowing the token.
    func pair(code: String?, until deadline: ContinuousClock.Instant) async throws -> PairStep {
        closeChannel()
        let credential = credentials.load(host)
        guard ContinuousClock.now < deadline else { throw TVRemoteError.pairingTimedOut(host: host, driver: Self.id) }
        // A TV in standby, or one too old for tokens, would leave a person waiting for a prompt that never shows.
        _ = try await drivable(document(by: min(readyDeadline(), deadline)))
        try await connect(credential, openBy: min(readyDeadline(), deadline), verdictBy: deadline, pairing: true)
        return .paired(already: credential != nil)
    }

    /// Nil when a Samsung TV answers: one GET of the info document, no channel, nothing shown on the TV. One in standby
    /// or too old is still this kind of TV: pairing it, or its status, says why it can't be driven.
    func probe() async -> TVRemoteError? {
        do {
            _ = try await document(by: readyDeadline())
            return nil
        } catch let error as TVRemoteError {
            return error
        } catch {
            return .unreachable(host: host, reason: error.localizedDescription)
        }
    }

    // MARK: - Connecting

    private var closedError: TVRemoteError { .unreachable(host: host, reason: "the TV closed the connection") }

    func beginHold() { holdReady = ContinuousClock.now.advanced(by: timing.ready) }

    private func readyDeadline() -> ContinuousClock.Instant { holdReady ?? ContinuousClock.now.advanced(by: timing.ready) }

    private func ensureConnected(by deadline: ContinuousClock.Instant) async throws {
        guard channel == nil else { return }
        guard let credential = credentials.load(host) else { throw TVRemoteError.notPaired(host: host, driver: Self.id) }
        // The hold's budget is spent: a channel that dropped stays closed until the next call.
        guard ContinuousClock.now < deadline else { throw closedError }
        try await connect(credential, openBy: deadline, verdictBy: deadline, pairing: false)
    }

    /// Opens the channel and reads the TV's verdict (design §4.4). Pairing, a person may take until `verdictBy`;
    /// otherwise only a token the TV knows connects, and nothing sent asks the TV to prompt.
    // ponytail: design §8 Samsung 2 and 6 — what a TV does with a token it forgot (prompt, unauthorized or silence), and
    // whether Access Notification "Every Time" still lets a stored token through, are unknown: silence names remote_pair.
    private func connect(_ credential: RemoteCredential?, openBy: ContinuousClock.Instant,
                         verdictBy: ContinuousClock.Instant, pairing: Bool) async throws {
        // The token goes only over TLS, to this host, once the certificate rule passed in the handshake (`SessionDelegate`).
        let token = endpoints.channel.scheme == "wss" ? credential?.clientKey : nil
        let left = ContinuousClock.now.duration(to: openBy)
        guard left > .zero else {
            throw pairing ? TVRemoteError.pairingTimedOut(host: host, driver: Self.id) : Self.connectError(URLError(.timedOut), host: host)
        }
        let socket = try await open(Self.channelURL(endpoints.channel, token: token), timeout: left, token: token)
        channel = socket
        inbox = []
        dropReason = nil
        keyboard = .unknown
        textStarted = false
        listen(socket)
        let verdict: JSON
        do {
            verdict = try await event(["ms.channel.connect", "ms.channel.unauthorized", "ms.channel.timeOut", "ms.error"],
                                      by: verdictBy,
                                      orThrow: pairing ? TVRemoteError.pairingTimedOut(host: host, driver: Self.id)
                                                       : TVRemoteError.noAnswer(what: "Beaver's connection (if it shows an "
                                                                                + "Allow prompt, call remote_pair)"))
        } catch {
            closeChannel()
            throw error
        }
        switch verdict["event"]?.string {
        case "ms.channel.connect":
            try store(token: Self.token(in: verdict), over: credential)
        case "ms.channel.unauthorized":
            closeChannel()
            // A denied name stays denied: the token is no use to anyone now.
            credentials.remove(host)
            throw pairing ? TVRemoteError.pairingDeclined(host: host, driver: Self.id) : TVRemoteError.notPaired(host: host, driver: Self.id)
        case "ms.channel.timeOut":
            closeChannel()
            if pairing { throw TVRemoteError.pairingTimedOut(host: host, driver: Self.id) }
            throw TVRemoteError.refused(what: "the connection", text: "the TV closed the connection without asking: "
                                        + "it is asleep, or this Mac is on another subnet than the TV")
        default:
            closeChannel()
            let message = verdict["data"]?["message"]?.string ?? "no reason given"
            // A 2014–2015 TV behind the port: its remote needs an encrypted protocol Beaver doesn't speak.
            if message.contains("ms.remote.control") {
                throw TVRemoteError.unsupported(what: "This Samsung TV (2014–2015) speaks an older, encrypted remote protocol",
                                                instead: "Beaver drives 2018 and newer Samsung TVs; use the TV's own remote")
            }
            // The TV's words, only here: nothing was typed on this channel yet. Later ones could echo typed text,
            // so a drop or an error after this is told in Beaver's words (`dropError`, `settle`).
            throw TVRemoteError.refused(what: "the connection", text: message)
        }
    }

    /// Stores the token the TV answered with (TVs renew them) and, the first time, the certificate's hash.
    // ponytail: design §8 Samsung 5 — the certificate may be one per firmware generation: then the pin tells a
    // different device apart only across generations, and a firmware update reads as certificateChanged.
    private func store(token: String?, over credential: RemoteCredential?) throws {
        let hash = try RemoteTLS.checkCertificate(stored: credential?.certSHA256, presented: delegate.presented, host: host)
        let updated = RemoteCredential(driver: Self.id, clientKey: token ?? credential?.clientKey ?? "",
                                       certSHA256: hash ?? credential?.certSHA256)
        if updated != credential { credentials.save(updated, for: host) }
    }

    /// A WebSocket that opened within `timeout`. The certificate rule runs in the TLS handshake, before the upgrade
    /// request (and the token in its address) is sent. A failure never quotes the address.
    private func open(_ url: URL, timeout: Duration, token: String?) async throws -> URLSessionWebSocketTask {
        _ = delegate.takeRejected()
        let socket = session.webSocketTask(with: url)
        socket.maximumMessageSize = Self.messageLimit
        do {
            try await delegate.open(socket, timeout: timeout)
            return socket
        } catch {
            socket.cancel()
            if delegate.takeRejected() { throw TVRemoteError.certificateChanged(host: host) }
            throw Self.scrubbed(Self.connectError(error, host: host), token: token)
        }
    }

    /// The system's words for a failure are its own: whatever they quote of the address, the token goes.
    static func scrubbed(_ error: any Error, token: String?) -> any Error {
        guard let token, !token.isEmpty, case TVRemoteError.unreachable(let host, let reason)? = error as? TVRemoteError
        else { return error }
        return TVRemoteError.unreachable(host: host, reason: reason.replacingOccurrences(of: token, with: "…")
            .replacingOccurrences(of: encoded(token), with: "…"))
    }

    private var dropError: TVRemoteError { dropReason ?? closedError }

    /// Sent within `requestTimeout`, or the channel is let go: a TV that stops reading would leave the send waiting.
    private func send(_ message: JSON) async throws {
        guard let channel else { throw dropError }
        let text = message.text
        let deadline = ContinuousClock.now.advanced(by: requestTimeout)
        do {
            try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask { try await channel.send(.string(text)); return true }
                group.addTask { try await Task.sleep(until: deadline, clock: .continuous); return false }
                defer { group.cancelAll() }
                guard try await group.next() == true else {
                    // Cancelling the socket is what ends the send: the group waits for it.
                    channel.cancel(with: .goingAway, reason: nil)
                    throw TVRemoteError.noAnswer(what: "Beaver's message")
                }
            }
        } catch let error as TVRemoteError {
            closeChannel()
            throw error
        } catch {
            // Not sent, and never sent again: the caller says what went.
            closeChannel()
            throw dropError
        }
    }

    // MARK: - Events

    /// The next event named in `events` (one already in the inbox first); `timeoutError` at `deadline`, `dropError`
    /// when the channel closes.
    private func event(_ events: Set<String>, by deadline: ContinuousClock.Instant, orThrow timeoutError: any Error) async throws -> JSON {
        if let i = inbox.firstIndex(where: { events.contains($0["event"]?.string ?? "") }) { return inbox.remove(at: i) }
        guard channel != nil else { throw dropError }
        try Task.checkCancellation()
        lastToken += 1
        let token = lastToken
        let timer = Task { [weak self] in
            try await Task.sleep(until: deadline, clock: .continuous)
            await self?.resume(token, with: .failure(timeoutError))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiter = (token, events, continuation)
            }
        } onCancel: {
            Task { await self.resume(token, with: .failure(CancellationError())) }
        }
    }

    private func resume(_ token: Int, with result: Result<JSON, any Error>) {
        guard let waiter, waiter.token == token else { return }
        self.waiter = nil
        waiter.continuation.resume(with: result)
    }

    /// Reads the channel until it closes; `maximumMessageSize` refuses a message over `messageLimit` as it arrives.
    /// The wait holds no reference to the remote: a remote let go invalidates its session, which ends the wait.
    private func listen(_ socket: URLSessionWebSocketTask) {
        Task { [weak self] in
            do {
                while true {
                    let message = try await socket.receive()
                    await self?.deliver(message, from: socket)
                }
            } catch {
                await self?.closed(socket, error)
            }
        }
    }

    private func deliver(_ message: URLSessionWebSocketTask.Message, from socket: URLSessionWebSocketTask) {
        guard socket === channel else { return }
        received += 1
        let data: Data
        switch message {
        case .string(let text): data = Data(text.utf8)
        case .data(let bytes): data = bytes
        @unknown default: return
        }
        guard let message = try? JSON.parse(data), let name = message["event"]?.string else { return }
        switch name {
        case "ms.remote.imeStart":
            keyboard = .open(text: nil, secret: message["data"]?.string == "password")
            textStarted = false
            unechoed = []
        case "ms.remote.imeUpdate":
            // A password field's update is empty: what it holds stays unknown. So does a field whose imeStart came
            // before this connection: it may be a password.
            guard case .open(_, false) = keyboard else { keyboard = .open(text: nil, secret: true); break }
            let text = message["data"]?.string.flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) }
            // Fast typing gets ahead of the echoes: one of a text that a newer one has replaced says nothing new.
            if let text, let i = unechoed.firstIndex(of: text) {
                unechoed.removeFirst(i + 1)
                if !unechoed.isEmpty { break }
            }
            unechoed = []
            keyboard = .open(text: text, secret: false)
        case "ms.remote.imeEnd":
            keyboard = .closed
        default:
            if let waiter, waiter.events.contains(name) {
                self.waiter = nil
                waiter.continuation.resume(returning: message)
            } else {
                inbox.append(message)
                if inbox.count > 16 { inbox.removeFirst() }
            }
        }
    }

    private func closed(_ socket: URLSessionWebSocketTask, _ error: any Error) {
        guard socket === channel else { return }
        if socket.closeCode == .messageTooBig || (error as NSError).code == Int(EMSGSIZE) {
            dropReason = .refused(what: "the TV's message", text: "it is over \(Self.messageLimit >> 20) MB")
        }
        closeChannel()
    }

    /// Whatever waits for an event learns now that none is coming.
    private func closeChannel() {
        channel?.cancel(with: .normalClosure, reason: nil)
        channel = nil
        keyboard = .unknown
        if let waiter {
            self.waiter = nil
            waiter.continuation.resume(throwing: dropError)
        }
    }

    // MARK: - REST

    /// `GET /api/v2/`: a Samsung TV's description, or `noRemote` (design §4.3).
    /// Nothing it names (`uri`, `ip`) is ever used as an address.
    private func document(by deadline: ContinuousClock.Instant) async throws -> JSON {
        let url = endpoints.rest.appendingPathComponent("api/v2/")
        let (data, status) = try await fetch("GET", url, limit: Self.infoLimit, what: "the TV's description", by: deadline)
        guard status == 200, let document = try? JSON.parse(data),
              document["type"]?.string == "Samsung SmartTV" || document["device"]?["type"]?.string == "Samsung SmartTV"
        else { throw TVRemoteError.noRemote(host: host, driver: Self.id) }
        return document
    }

    /// The description of a TV whose remote can be driven now, or why it can't.
    private func drivable(_ document: JSON) throws -> JSON {
        if document["device"]?["PowerState"]?.string == "standby" {
            throw TVRemoteError.unreachable(host: host, reason: "the TV is in standby: its port answers, its remote doesn't")
        }
        guard document["device"]?["TokenAuthSupport"]?.string == "true" else {
            throw TVRemoteError.unsupported(what: "This Samsung TV (a 2016–2017 model) has no paired network remote on port 8002",
                                            instead: "Beaver drives 2018 and newer Samsung TVs; use the TV's own remote")
        }
        return document
    }

    // ponytail: design §8 Samsung 1 — that the app calls answer without a token from this Mac (a sideloaded
    // <package>.<name> id too), and that 401/403 means "not the Developer Mode Host PC IP", are unverified on a TV.
    private func appCall(_ method: String, _ appId: String, what: String) async throws {
        guard Self.isAppId(appId) else {
            throw TVRemoteError.refused(what: "app id \"\(TVText.clean(appId))\"",
                                        text: "a Samsung app id is the store's digits or <package>.<name>, with nothing but "
                                            + "letters, digits, dots, - and _")
        }
        let url = endpoints.rest.appendingPathComponent("api/v2/applications").appendingPathComponent(appId)
        let (_, status) = try await fetch(method, url, limit: Self.replyLimit, what: what, acts: true,
                                          by: .now.advanced(by: requestTimeout))
        switch status {
        case 200...299: return
        case 404: throw TVRemoteError.refused(what: what, text: "no app \(appId) on this TV")
        case 401, 403: throw TVRemoteError.refused(what: what, text: "the TV allows this only from the address in its "
                                                   + "Developer Mode's Host PC IP")
        default: throw TVRemoteError.refused(what: what, text: "HTTP \(status)")
        }
    }

    /// One request and its body: all of it by `deadline`, and refused as soon as the body passes `limit`, counted as it
    /// arrives. A redirect isn't followed (`SessionDelegate`): its status comes back. `acts`: the request does something
    /// on the TV, so once it was written, no answer is `.unconfirmed`; before that it is what it always was.
    private func fetch(_ method: String, _ url: URL, limit: Int, what: String, acts: Bool = false,
                       by deadline: ContinuousClock.Instant) async throws -> (Data, Int) {
        _ = delegate.takeRejected()
        let session = session, written = WrittenRequest()
        let tooBig = TVRemoteError.refused(what: what, text: "its answer is over \(limit >> 10) KB")
        let left = ContinuousClock.now.duration(to: deadline)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: max(0.1, Double(left.components.seconds) + Double(left.components.attoseconds) / 1e18))
        request.httpMethod = method
        do {
            return try await withThrowingTaskGroup(of: (Data, Int)?.self) { group in
                group.addTask { [request] in
                    let (bytes, response) = try await session.bytes(for: request, delegate: written)
                    defer { bytes.task.cancel() }
                    guard response.expectedContentLength <= Int64(limit) else { throw tooBig }
                    var data = Data()
                    for try await byte in bytes {
                        data.append(byte)
                        guard data.count <= limit else { throw tooBig }
                    }
                    return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
                }
                group.addTask {
                    try await Task.sleep(until: deadline, clock: .continuous)
                    return nil
                }
                defer { group.cancelAll() }
                guard let first = try await group.next(), let fetched = first else { throw URLError(.timedOut) }
                return fetched
            }
        } catch let error as TVRemoteError {
            throw error
        } catch {
            if delegate.takeRejected() { throw TVRemoteError.certificateChanged(host: host) }
            if acts, written.value { throw TVRemoteError.unconfirmed(what: what) }
            throw Self.connectError(error, host: host)
        }
    }

    /// Whether a request left this Mac. URLSession's errors don't say (a timeout is one error for a TV that is off and
    /// for one that took the request); its metrics do, and they arrive before the task's error.
    private final class WrittenRequest: NSObject, URLSessionTaskDelegate, Sendable {
        private let written = Mutex(false)
        var value: Bool { written.withLock { $0 } }

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            if metrics.transactionMetrics.contains(where: { $0.requestStartDate != nil }) { written.withLock { $0 = true } }
        }
    }
}

extension RemoteDriver {
    /// Samsung Tizen, 2018 and newer (D104 §4). `endpoints` maps a host to its base URLs: tests point it at a fake TV.
    static func samsung(endpoints: @escaping @Sendable (String) -> SamsungRemote.Endpoints = SamsungRemote.endpoints,
                        requestTimeout: Duration = .seconds(10), keyGap: Duration = .milliseconds(120)) -> RemoteDriver {
        RemoteDriver(
            id: "samsung", name: "Samsung TV", platforms: ["samsung_tv"], pairing: .prompt,
            capabilities: [.keys, .text, .apps, .power, .hold], keys: RemoteKey.allCases, knowsForegroundApp: false,
            texts: Texts(noRemote: "nothing answers like a Samsung TV's remote on port 8002",
                         check: "that the TV is on (not in standby), a 2018 or newer model, and on this Mac's subnet",
                         pairHow: "a person chooses Allow on the TV",
                         accept: "choose Allow on the TV (a remembered Deny is under Settings → General → External Device "
                             + "Manager → Device Connection Manager → Device List)",
                         pairingLine: "Choose Allow on the TV…",
                         // A 2018 TV answered `unauthorized` some 30 s after a prompt that was probably never answered (D104).
                         declined: "declined the pairing, or nobody answered its prompt (some Samsung TVs report both the same way)",
                         wakeSetting: "“Power On with Mobile”"),
            make: { host, keys, timing in
                SamsungRemote(host: host, keys: keys, endpoints: endpoints, timing: timing, requestTimeout: requestTimeout,
                              keyGap: keyGap)
            })
    }
}
