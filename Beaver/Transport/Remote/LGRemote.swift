//
//  LGRemote.swift
//  Beaver
//
//  D101: an LG webOS TV's network remote (SSAP), the protocol LG's own
//  phone app and bscpylgtv speak. A port of tester-army's
//  `runner/drivers/lg-ssap.js`, plus text, apps and screenshot. A WebSocket
//  registers with a signed manifest; the TV prompts the first time and
//  answers with a client key that later registrations send instead. Remote
//  buttons go to a second socket, the pointer input socket, as small text
//  frames.
//

import CryptoKit
import Foundation
import ImageIO
import Synchronization

actor LGRemote: TVRemote {
    nonisolated let capabilities: Set<RemoteCapability> = [.keys, .text, .apps, .screenshot]

    static let pointerURI = "ssap://com.webos.service.networkinput/getPointerInputSocket"
    static let screenshotLimit = 10 << 20
    /// Getting ready, all of it: the main socket, registering with the stored
    /// key and, for keys, the key socket. A TV that is off answers nothing, and
    /// the OS would wait ~75 s for TCP; one budget keeps a call under 60 s (D53).
    static let readyTimeout = Duration.seconds(10)
    /// Model and OS version are best-effort: both reads together, at most this.
    static let infoTimeout = Duration.seconds(5)

    private let host: String
    private let keys: any RemoteKeyStore
    private let urls: @Sendable (String) -> [URL]
    /// The budget for getting ready (`readyTimeout`), or for a probe.
    private let connectTimeout: Duration
    private let requestTimeout: Duration
    /// How long a registration with a stored key may take, within the budget.
    private let registerTimeout: Duration
    private let infoTimeout: Duration
    private let delegate: SessionDelegate
    private let session: URLSession

    private var main: URLSessionWebSocketTask?
    private var mainURL: URL?
    /// The candidate that answered last: tried first next time.
    private var preferred: URL?
    private var pointer: URLSessionWebSocketTask?
    /// When getting ready must be done in the current hold, set by `beginHold` and kept until the next one
    /// (`TVRemotes` holds the TV for every call); nil only for a remote never held (a probe, a test).
    private var holdReady: ContinuousClock.Instant?
    private var pending: [String: Pending] = [:]
    private var lastRequest = 0
    private var lastToken = 0

    /// Replies to one id, in order, and who waits for the next one.
    private struct Pending {
        var buffer: [JSON] = []
        var waiter: CheckedContinuation<JSON, any Error>?
        var token = 0
    }

    /// The main socket closed under a call.
    private struct Dropped: Error {}

    init(host: String, keys: any RemoteKeyStore, urls: @escaping @Sendable (String) -> [URL] = { LGRemote.ssapURLs($0) },
         connectTimeout: Duration = LGRemote.readyTimeout, requestTimeout: Duration = .seconds(10),
         registerTimeout: Duration = .seconds(5), infoTimeout: Duration = LGRemote.infoTimeout) {
        self.host = host
        self.keys = keys
        self.urls = urls
        self.connectTimeout = connectTimeout
        self.requestTimeout = requestTimeout
        self.registerTimeout = registerTimeout
        self.infoTimeout = infoTimeout
        delegate = SessionDelegate(host: host, keys: keys)
        session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    // MARK: - The pure parts

    /// 2023+ webOS answers the remote only over TLS on 3001 (plain 3000
    /// resets the handshake); older TVs answer plain on 3000. TLS first.
    // ponytail: §8 item 4 — plain ws on 3000 seen on webOS 4.0; wss past the handshake not yet seen on a 2023+ TV.
    static func ssapURLs(_ host: String) -> [URL] {
        let bracketed = host.contains(":") ? "[\(host)]" : host
        return ["wss://\(bracketed):3001/ssap", "ws://\(bracketed):3000"].compactMap(URL.init(string:))
    }

    /// A TV whose certificate hash is stored is never tried over plain `ws`.
    static func candidates(_ urls: [URL], credential: RemoteCredential?) -> [URL] {
        credential?.certSHA256 == nil ? urls : urls.filter { $0.scheme == "wss" }
    }

    /// The TLS rule (trust on first use): the hash to store with the key,
    /// nil when there's nothing new to store (plain `ws`, or the same
    /// certificate); a different certificate throws before anything is sent.
    // ponytail: §8 item 8 — if LG's certificates aren't stable per TV, drop this rule (and the stored hash).
    static func checkCertificate(stored: String?, presented: String?, host: String) throws -> String? {
        guard let presented else { return nil }
        guard let stored else { return presented }
        guard stored == presented else { throw TVRemoteError.certificateChanged(host: host) }
        return nil
    }

    /// The TV names its own interface in the key socket's address, which may
    /// not be the address we reached it on (a tunnel): the main socket's
    /// scheme, host and port, the TV's path and query.
    static func keySocketURL(_ socketPath: String, main: URL) -> URL? {
        guard var url = URLComponents(string: socketPath),
              let origin = URLComponents(url: main, resolvingAgainstBaseURL: false) else { return nil }
        url.scheme = origin.scheme
        url.percentEncodedHost = origin.percentEncodedHost
        url.port = origin.port
        return url.url
    }

    /// The screenshot's address with the main socket's host; its scheme and port are the TV's
    /// (`http` on a webOS 4.0 TV, §8 item 2; `screenshot` refuses any scheme but http and https).
    static func imageURL(_ imageUri: String, main: URL) -> URL? {
        guard var url = URLComponents(string: imageUri),
              let origin = URLComponents(url: main, resolvingAgainstBaseURL: false) else { return nil }
        url.percentEncodedHost = origin.percentEncodedHost
        return url.url
    }

    /// A failed connection: refused (or not a WebSocket server) is "no remote
    /// there"; a TV that's off, asleep or elsewhere is unreachable.
    static func connectError(_ error: any Error, host: String) -> any Error {
        if error is TVRemoteError { return error }
        if (error as? URLError)?.code == .badServerResponse { return TVRemoteError.noRemote(host: host) }
        switch CDP.discoveryError(error, target: host) {
        case TVBridgeError.noDevTools: return TVRemoteError.noRemote(host: host)
        case TVBridgeError.unreachable(_, let reason): return TVRemoteError.unreachable(host: host, reason: reason)
        case let other: return other
        }
    }

    /// A screenshot answer: an image, 10 MB at most, that ImageIO can measure.
    static func image(_ data: Data, response: URLResponse) throws -> RemoteImage {
        func refused(_ why: String) -> TVRemoteError { .refused(what: "the screenshot", text: why) }
        if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 { throw refused("HTTP \(status)") }
        guard let type = response.mimeType, type.hasPrefix("image/") else {
            throw refused("it sent \(response.mimeType.map(TVText.clean) ?? "no type") instead of a picture")
        }
        guard data.count <= screenshotLimit else { throw refused("the picture is over 10 MB") }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { throw refused("the picture can't be read") }
        return RemoteImage(data: data, mimeType: TVText.clean(type), width: width, height: height)
    }

    // MARK: - TVRemote

    func press(_ key: RemoteKey) async throws {
        let ready = readyDeadline()
        try await ensureConnected(by: ready)
        if pointer == nil { try await openPointer(by: ready) }
        guard let pointer else { throw closedError }
        // LG's names are the neutral ones, except OK. No reply comes back.
        let name = key == .ok ? "ENTER" : key.rawValue
        do {
            try await pointer.send(.string("type:button\nname:\(name)\n\n"))
        } catch {
            // Not sent, and never sent again: the caller says which keys went.
            if self.pointer === pointer { self.pointer = nil }
            throw TVRemoteError.unreachable(host: host, reason: "the TV closed its key socket")
        }
    }

    // §8 item 1, seen on a webOS 4.0 TV: a focused <input> opens the TV's keyboard and the text lands there; with
    // no field focused the TV accepts the text silently, so success means sent, not typed.
    func type(_ text: String, replace: Bool) async throws {
        _ = try await request("ssap://com.webos.service.ime/insertText", ["text": .string(text), "replace": .bool(replace)])
    }

    func enter() async throws {
        _ = try await request("ssap://com.webos.service.ime/sendEnterKey")
    }

    func foregroundApp() async throws -> String? {
        let app = try await request("ssap://com.webos.applicationManager/getForegroundAppInfo")["appId"]?.string.map(TVText.clean)
        return app?.isEmpty == false ? app : nil
    }

    func apps() async throws -> [RemoteApp] {
        let points = try await request("ssap://com.webos.applicationManager/listLaunchPoints")["launchPoints"]?.array
        return (points ?? []).compactMap { point in
            point["id"]?.string.map { RemoteApp(id: TVText.clean($0), title: TVText.clean(point["title"]?.string ?? $0)) }
        }
    }

    func launch(_ appId: String) async throws {
        _ = try await request("ssap://system.launcher/launch", ["id": .string(appId)])
    }

    func close(_ appId: String) async throws {
        _ = try await request("ssap://system.launcher/close", ["id": .string(appId)])
    }

    // §8 item 2, seen on a webOS 4.0 TV: a 1920×1080 JPEG over http, 3–4 s; protected video not tried.
    func screenshot() async throws -> RemoteImage {
        let reply = try await request("ssap://tv/executeOneShot")
        guard let uri = reply["imageUri"]?.string, let mainURL, let url = Self.imageURL(uri, main: mainURL) else {
            throw TVRemoteError.refused(what: "the screenshot", text: "the TV named no picture")
        }
        // The address is the TV's word: never a local file or anything else URLSession would load.
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw TVRemoteError.refused(what: "the screenshot", text: "its picture's address isn't http or https")
        }
        let (data, response) = try await download(url)
        return try Self.image(data, response: response)
    }

    /// The picture at `url`: all of it within `requestTimeout` (a deadline, not an idle timer), and refused as soon
    /// as it passes `screenshotLimit`, counted while it arrives. A redirect isn't followed (`SessionDelegate`).
    private func download(_ url: URL) async throws -> (Data, URLResponse) {
        let session = session, timeout = requestTimeout, limit = Self.screenshotLimit
        let tooBig = TVRemoteError.refused(what: "the screenshot", text: "the picture is over 10 MB")
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: seconds)
        do {
            return try await withThrowingTaskGroup(of: (Data, URLResponse)?.self) { group in
                group.addTask {
                    let (bytes, response) = try await session.bytes(for: request)
                    // Refused early (a redirect, too big): stop the transfer instead of leaving the TV sending.
                    defer { bytes.task.cancel() }
                    // Not a picture (a redirect, an error page): `image` refuses it by its status; nothing to read.
                    if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 { return (Data(), response) }
                    guard response.expectedContentLength <= Int64(limit) else { throw tooBig }
                    var data = Data()
                    for try await byte in bytes {
                        data.append(byte)
                        guard data.count <= limit else { throw tooBig }
                    }
                    return (data, response)
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    return nil
                }
                defer { group.cancelAll() }
                guard let first = try await group.next(), let fetched = first else {
                    throw TVRemoteError.noAnswer(what: "the screenshot")
                }
                return fetched
            }
        } catch let error as TVRemoteError {
            throw error
        } catch {
            if delegate.takeRejected() { throw TVRemoteError.certificateChanged(host: host) }
            throw Self.connectError(error, host: host)
        }
    }

    // ponytail: design §4.3 ⚠ — the field names are bscpylgtv's, unverified on a TV.
    /// Best-effort: connecting (if it must) and both reads together get `infoTimeout`; what didn't arrive is nil.
    func info() async throws -> RemoteInfo {
        let by = ContinuousClock.now.advanced(by: infoTimeout)
        try await ensureConnected(by: min(readyDeadline(), by))
        let system = try await bestEffort("ssap://system/getSystemInfo", by: by)
        let software = try await bestEffort("ssap://com.webos.service.update/getCurrentSWInformation", by: by)
        let version = [software?["major_ver"]?.string, software?["minor_ver"]?.string].compactMap { $0 }.joined(separator: ".")
        let product = software?["product_name"]?.string
        let os = product.map { version.isEmpty ? $0 : "\($0) (\(version))" } ?? (version.isEmpty ? nil : version)
        return RemoteInfo(driver: "lg", host: host, model: system?["modelName"]?.string.map(TVText.clean), osVersion: os.map(TVText.clean))
    }

    func disconnect() async { closeSockets() }

    // MARK: - Pairing and probing

    /// Pairs over a fresh connection, waiting until `deadline` for a person
    /// to accept the prompt: the only path that waits for one. True when the
    /// stored key was accepted without a prompt.
    func pair(until deadline: ContinuousClock.Instant) async throws -> Bool {
        closeSockets()
        let credential = keys.load(host)
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { throw TVRemoteError.pairingTimedOut(host: host) }
        try await openMain(credential, by: min(readyDeadline(), deadline))
        do {
            let prompted = try await register(credential, pairingUntil: deadline)
            return credential != nil && !prompted
        } catch {
            closeSockets()
            throw error is Dropped ? closedError : error
        }
    }

    /// Nil when the TV answers on a remote port (opens a socket and closes it, registers nothing); else why it
    /// doesn't, as `connectError` says it — Beaver's own missing Local Network access included.
    func probe() async -> TVRemoteError? {
        let deadline = readyDeadline()
        var failure: any Error = URLError(.timedOut)
        for url in Self.candidates(urls(host), credential: keys.load(host)) {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { break }
            do {
                try await open(url, timeout: left).cancel(with: .normalClosure, reason: nil)
                return nil
            } catch TVRemoteError.certificateChanged {
                return nil  // It answers; pairing sorts out the rest.
            } catch {
                failure = error
                if (error as? URLError)?.code == .timedOut { break }
            }
        }
        return Self.connectError(failure, host: host) as? TVRemoteError
            ?? .unreachable(host: host, reason: failure.localizedDescription)
    }

    // MARK: - Connecting

    private var closedError: TVRemoteError { .unreachable(host: host, reason: "the TV closed the connection") }

    /// `TVRemotes` got the TV for a sequence: all getting ready in it, any
    /// reconnect after a drop included, shares one budget from now. Once it
    /// has passed, a dropped socket isn't opened again until the next hold.
    func beginHold() { holdReady = ContinuousClock.now.advanced(by: connectTimeout) }

    /// When getting ready must be done by: the hold's budget, or (outside a hold) one from now.
    private func readyDeadline() -> ContinuousClock.Instant { holdReady ?? ContinuousClock.now.advanced(by: connectTimeout) }

    /// Connects and registers with the stored key, by `deadline`; without a key, nothing is sent.
    private func ensureConnected(by deadline: ContinuousClock.Instant) async throws {
        guard main == nil else { return }
        guard let credential = keys.load(host) else { throw TVRemoteError.notPaired(host: host) }
        // The hold's budget is spent: a connection that dropped stays closed until the next call.
        guard ContinuousClock.now < deadline else { throw closedError }
        try await openMain(credential, by: deadline)
        do {
            _ = try await register(credential, pairingUntil: nil,
                                   within: min(registerTimeout, ContinuousClock.now.duration(to: deadline)))
        } catch {
            closeSockets()
            throw error is Dropped ? closedError : error
        }
    }

    /// The first candidate that opens by `deadline`; each gets what is left of it.
    private func openMain(_ credential: RemoteCredential?, by deadline: ContinuousClock.Instant) async throws {
        var candidates = Self.candidates(urls(host), credential: credential)
        if let preferred, let i = candidates.firstIndex(of: preferred) { candidates.insert(candidates.remove(at: i), at: 0) }
        var failure: any Error = TVRemoteError.noRemote(host: host)
        for url in candidates {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { failure = URLError(.timedOut); break }
            do {
                let socket = try await open(url, timeout: left)
                main = socket
                mainURL = url
                preferred = url
                listen(socket)
                return
            } catch let error as TVRemoteError {
                throw error
            } catch {
                failure = error
                // A TV that is off answers on no port: don't wait for the next one too.
                if error is CancellationError || (error as? URLError)?.code == .timedOut { break }
            }
        }
        throw Self.connectError(failure, host: host)
    }

    /// A WebSocket that opened within `timeout`. The certificate rule runs
    /// in the TLS handshake, before the upgrade request is sent.
    private func open(_ url: URL, timeout: Duration) async throws -> URLSessionWebSocketTask {
        _ = delegate.takeRejected()
        let socket = session.webSocketTask(with: url)
        socket.maximumMessageSize = 16 << 20
        do {
            try await delegate.open(socket, timeout: timeout)
            return socket
        } catch {
            socket.cancel()
            if delegate.takeRejected() { throw TVRemoteError.certificateChanged(host: host) }
            throw error
        }
    }

    /// Registers on the open main socket. With `pairingUntil` nil only a
    /// stored key may register, and a prompt means the TV no longer knows it.
    /// Returns whether the TV prompted. `within` bounds a registration with the stored key.
    private func register(_ credential: RemoteCredential?, pairingUntil deadline: ContinuousClock.Instant?,
                          within keyTimeout: Duration? = nil) async throws -> Bool {
        guard let main else { throw Dropped() }
        let id = "register_0"
        pending[id] = Pending()
        defer { pending[id] = nil }
        var payload: [String: JSON] = ["forcePairing": false, "manifest": Self.manifest, "pairingType": "PROMPT"]
        if let key = credential?.clientKey { payload["client-key"] = .string(key) }
        try await send(["type": "register", "id": .string(id), "payload": .object(payload)], on: main)
        var prompted = false
        // One deadline for the whole registration: other frames the TV sends meanwhile don't extend it.
        let by = deadline ?? ContinuousClock.now.advanced(by: keyTimeout ?? registerTimeout)
        while true {
            let reply = try await next(id, within: ContinuousClock.now.duration(to: by),
                                       orThrow: deadline == nil ? TVRemoteError.noAnswer(what: "the registration")
                                                                : TVRemoteError.pairingTimedOut(host: host))
            switch reply["type"]?.string {
            case "registered":
                try store(key: reply["payload"]?["client-key"]?.string, over: credential)
                return prompted
            case "error":
                // ponytail: §8 item 3 — the reply to a declined prompt is unverified on a TV.
                guard deadline == nil else { throw TVRemoteError.pairingDeclined(host: host) }
                throw TVRemoteError.refused(what: "the registration", text: reply["error"]?.string ?? "no reason given")
            case "response" where reply["payload"]?["pairingType"]?.string == "PROMPT":
                guard deadline != nil else {
                    // ponytail: §8 item 3 — a stale key's reply is assumed to be the prompt.
                    // The TV was reset and prompts for a key it no longer knows: let go
                    // at once, so the prompt flashes this once and never again.
                    closeSockets()
                    keys.remove(host)
                    throw TVRemoteError.notPaired(host: host)
                }
                prompted = true
            default:
                continue
            }
        }
    }

    /// Stores the key the TV answered with, and the certificate's hash the first time the key travels over TLS.
    private func store(key: String?, over credential: RemoteCredential?) throws {
        let presented = mainURL?.scheme == "wss" ? delegate.presented : nil
        let hash = try Self.checkCertificate(stored: credential?.certSHA256, presented: presented, host: host)
        guard let key = key ?? credential?.clientKey else {
            throw TVRemoteError.refused(what: "the registration", text: "the TV sent no client key")
        }
        let updated = RemoteCredential(driver: "lg", clientKey: key, certSHA256: hash ?? credential?.certSHA256)
        if updated != credential { keys.save(updated, for: host) }
    }

    /// Part of getting ready: the request and the socket both by `deadline`.
    private func openPointer(by deadline: ContinuousClock.Instant) async throws {
        guard ContinuousClock.now < deadline else {
            throw TVRemoteError.unreachable(host: host, reason: "the TV closed its key socket")
        }
        let reply = try await request(Self.pointerURI, ready: deadline, replyBy: deadline)
        guard let path = reply["socketPath"]?.string, let mainURL, let url = Self.keySocketURL(path, main: mainURL) else {
            throw TVRemoteError.refused(what: "the key socket", text: "the TV named no socket")
        }
        let left = ContinuousClock.now.duration(to: deadline)
        guard left > .zero else { throw Self.connectError(URLError(.timedOut), host: host) }
        do {
            let socket = try await open(url, timeout: left)
            pointer = socket
            listen(socket)
        } catch {
            throw Self.connectError(error, host: host)
        }
    }

    // MARK: - Requests

    /// A request and its reply. A socket the TV closed is opened again once,
    /// with the stored key, and the request sent again. Getting ready, the
    /// reconnect included, fits the hold's budget (and `ready`, if sooner);
    /// the reply waits `requestTimeout`, or until `replyBy` if that is sooner.
    /// The retry is design §4.3's, and it can run a request twice: a socket that drops after the TV acted on
    /// `insertText` or `launch` but before its reply arrived types the text, or launches, again.
    private func request(_ uri: String, _ payload: JSON? = nil, ready: ContinuousClock.Instant? = nil,
                         replyBy: ContinuousClock.Instant? = nil) async throws -> JSON {
        let ready = min(ready ?? readyDeadline(), readyDeadline())
        do {
            return try await requestOnce(uri, payload, ready: ready, replyBy: replyBy)
        } catch is Dropped {
            closeSockets()
            do {
                return try await requestOnce(uri, payload, ready: ready, replyBy: replyBy)
            } catch is Dropped {
                closeSockets()
                throw closedError
            }
        }
    }

    /// Nil when the TV refused it, didn't answer by `by`, or couldn't be reached again.
    private func bestEffort(_ uri: String, by: ContinuousClock.Instant) async throws -> JSON? {
        do { return try await request(uri, ready: by, replyBy: by) } catch is TVRemoteError { return nil }
    }

    private func requestOnce(_ uri: String, _ payload: JSON?, ready: ContinuousClock.Instant,
                             replyBy: ContinuousClock.Instant?) async throws -> JSON {
        try await ensureConnected(by: ready)
        guard let main else { throw Dropped() }
        lastRequest += 1
        let id = "request_\(lastRequest)"
        pending[id] = Pending()
        defer { pending[id] = nil }
        var message: [String: JSON] = ["type": "request", "id": .string(id), "uri": .string(uri)]
        if let payload { message["payload"] = payload }
        try await send(.object(message), on: main)
        let what = uri.replacingOccurrences(of: "ssap://", with: "")
        let within = replyBy.map { min(requestTimeout, ContinuousClock.now.duration(to: $0)) } ?? requestTimeout
        let reply = try await next(id, within: within, orThrow: TVRemoteError.noAnswer(what: what))
        if reply["type"]?.string == "error" {
            throw TVRemoteError.refused(what: what, text: reply["error"]?.string ?? "no reason given")
        }
        let body = reply["payload"] ?? [:]
        if body["returnValue"]?.bool == false {
            throw TVRemoteError.refused(what: what, text: body["errorText"]?.string ?? "no reason given")
        }
        return body
    }

    private func send(_ message: JSON, on socket: URLSessionWebSocketTask) async throws {
        do { try await socket.send(.string(message.text)) } catch { throw Dropped() }
    }

    /// The next reply with `id`; `timeoutError` when none comes in time, `Dropped` when the socket closes.
    private func next(_ id: String, within timeout: Duration, orThrow timeoutError: any Error) async throws -> JSON {
        if let reply = pending[id]?.buffer.first {
            pending[id]?.buffer.removeFirst()
            return reply
        }
        guard main != nil, pending[id] != nil else { throw Dropped() }
        try Task.checkCancellation()
        lastToken += 1
        let token = lastToken
        let timer = Task { [weak self] in
            try await Task.sleep(for: timeout)
            await self?.resume(id, token: token, with: .failure(timeoutError))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard pending[id] != nil else { return continuation.resume(throwing: Dropped()) }
                pending[id]?.waiter = continuation
                pending[id]?.token = token
            }
        } onCancel: {
            Task { await self.resume(id, token: token, with: .failure(CancellationError())) }
        }
    }

    private func resume(_ id: String, token: Int, with result: Result<JSON, any Error>) {
        guard pending[id]?.token == token, let waiter = pending[id]?.waiter else { return }
        pending[id]?.waiter = nil
        waiter.resume(with: result)
    }

    /// Reads a socket until it closes. Only the main socket's frames matter;
    /// the key socket is read to learn that it closed.
    private func listen(_ socket: URLSessionWebSocketTask) {
        Task { [weak self] in
            while let message = try? await socket.receive() {
                await self?.deliver(message, from: socket)
            }
            await self?.closed(socket)
        }
    }

    private func deliver(_ message: URLSessionWebSocketTask.Message, from socket: URLSessionWebSocketTask) {
        guard socket === main else { return }
        let data: Data
        switch message {
        case .string(let text): data = Data(text.utf8)
        case .data(let bytes): data = bytes
        @unknown default: return
        }
        guard let reply = try? JSON.parse(data), let id = reply["id"]?.string, pending[id] != nil else { return }
        if let waiter = pending[id]?.waiter {
            pending[id]?.waiter = nil
            waiter.resume(returning: reply)
        } else {
            pending[id]?.buffer.append(reply)
        }
    }

    private func closed(_ socket: URLSessionWebSocketTask) {
        if socket === main { closeSockets() } else if socket === pointer { pointer = nil }
    }

    /// Whatever waits for an answer learns now that none is coming.
    private func closeSockets() {
        main?.cancel(with: .normalClosure, reason: nil)
        pointer?.cancel(with: .normalClosure, reason: nil)
        main = nil
        pointer = nil
        for (id, entry) in pending {
            guard let waiter = entry.waiter else { continue }
            pending[id]?.waiter = nil
            waiter.resume(throwing: Dropped())
        }
    }

    // MARK: - The manifest

    /// The manifest every SSAP client sends, from bscpylgtv's manifest.py (MIT), as lg-ssap.js has it.
    static let manifest: JSON = [
        "appVersion": "1.1",
        "manifestVersion": 1,
        "permissions": [
            "LAUNCH", "LAUNCH_WEBAPP", "APP_TO_APP", "CLOSE", "TEST_OPEN", "TEST_PROTECTED", "CONTROL_AUDIO", "CONTROL_DISPLAY",
            "CONTROL_INPUT_JOYSTICK", "CONTROL_INPUT_MEDIA_RECORDING", "CONTROL_INPUT_MEDIA_PLAYBACK", "CONTROL_INPUT_TV",
            "CONTROL_POWER", "CONTROL_TV_SCREEN", "READ_APP_STATUS", "READ_CURRENT_CHANNEL", "READ_INPUT_DEVICE_LIST",
            "READ_NETWORK_STATE", "READ_RUNNING_APPS", "READ_TV_CHANNEL_LIST", "WRITE_NOTIFICATION_TOAST", "READ_POWER_STATE",
            "READ_COUNTRY_INFO", "CONTROL_INPUT_TEXT", "CONTROL_MOUSE_AND_KEYBOARD", "READ_INSTALLED_APPS", "READ_SETTINGS",
            "READ_STORAGE_DEVICE_LIST",
        ],
        "signatures": [["signature": .string(signature), "signatureVersion": 1]],
        "signed": [
            "appId": "com.lge.test",
            "created": "20140509",
            "localizedAppNames": ["": "LG Remote App", "ko-KR": "리모컨 앱", "zxx-XX": "ЛГ Rэмotэ AПП"],
            "localizedVendorNames": ["": "LG Electronics"],
            "permissions": [
                "TEST_SECURE", "CONTROL_INPUT_TEXT", "CONTROL_MOUSE_AND_KEYBOARD", "READ_INSTALLED_APPS", "READ_LGE_SDX",
                "READ_NOTIFICATIONS", "SEARCH", "WRITE_SETTINGS", "WRITE_NOTIFICATION_ALERT", "CONTROL_POWER",
                "READ_CURRENT_CHANNEL", "READ_RUNNING_APPS", "READ_UPDATE_INFO", "UPDATE_FROM_REMOTE_APP",
                "READ_LGE_TV_INPUT_EVENTS", "READ_TV_CURRENT_TIME",
            ],
            "serial": "2f930e2d2cfe083771f68e4fe7bb07",
            "vendorId": "com.lge",
        ],
    ]

    private static let signature =
        "eyJhbGdvcml0aG0iOiJSU0EtU0hBMjU2Iiwia2V5SWQiOiJ0ZXN0LXNpZ25pbmctY2VydCIsInNpZ25hdHVyZVZlcnNpb24iOjF9.hrVRgjCwXVvE2OOSpDZ58hR"
        + "+59aFNwYDyjQgKk3auukd7pcegmE2CzPCa0bJ0ZsRAcKkCTJrWo5iDzNhMBWRyaMOv5zWSrthlf7G128qvIlpMT0YNY+n/FaOHE73uLrS/g7swl3/qH/BGFG2Hu4"
        + "RlL48eb3lLKqTt2xKHdCs6Cd4RMfJPYnzgvI4BNrFUKsjkcu+WD4OO2A27Pq1n50cMchmcaXadJhGrOqH5YmHdOCj5NSHzJYrsW0HPlpuAx/ECMeIZYDh6RMqaFM"
        + "2DXzdKX9NmmyqzJ3o/0lkk/N97gfVRLW5hA29yeAwaCViZNCP8iC9aO0q9fQojoa7NQnAtw=="
}

/// The remote's own URLSession delegate. It accepts the TV's certificate
/// (LGE's own chain, CN "LGE TV SSG": it matches no host and no trust store)
/// for this host only — never process-wide — once the certificate rule
/// passes, and tells `open` when a WebSocket opened.
private final class SessionDelegate: NSObject, URLSessionWebSocketDelegate, Sendable {
    private struct State {
        var opening: [Int: CheckedContinuation<Void, any Error>] = [:]
        /// The SHA-256 of the last certificate this host presented.
        var presented: String?
        /// The last handshake was refused by the certificate rule.
        var rejected = false
    }
    private let state = Mutex(State())
    private let host: String
    private let keys: any RemoteKeyStore

    init(host: String, keys: any RemoteKeyStore) {
        self.host = host
        self.keys = keys
    }

    var presented: String? { state.withLock { $0.presented } }

    func takeRejected() -> Bool { state.withLock { s in defer { s.rejected = false }; return s.rejected } }

    /// Starts `task` and returns once its WebSocket is open; throws its error, or `URLError(.timedOut)`.
    func open(_ task: URLSessionWebSocketTask, timeout: Duration) async throws {
        let id = task.taskIdentifier
        let timer = Task { [weak self] in
            try await Task.sleep(for: timeout)
            self?.finish(id, URLError(.timedOut))
            task.cancel()
        }
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                state.withLock { $0.opening[id] = continuation }
                task.resume()
            }
        } onCancel: {
            finish(id, CancellationError())
            task.cancel()
        }
    }

    private func finish(_ id: Int, _ error: (any Error)?) {
        guard let continuation = state.withLock({ $0.opening.removeValue(forKey: id) }) else { return }
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        finish(webSocketTask.taskIdentifier, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        finish(task.taskIdentifier, error ?? URLError(.networkConnectionLost))
    }

    /// Never followed: the TV names its picture's address, and a redirect would take Beaver elsewhere.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust,
              RemoteHost.normalize(space.host) == host,
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first
        else { return completionHandler(.performDefaultHandling, nil) }
        let hash = SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02x", $0) }.joined()
        do {
            _ = try LGRemote.checkCertificate(stored: keys.load(host)?.certSHA256, presented: hash, host: host)
            state.withLock { $0.presented = hash }
            completionHandler(.useCredential, URLCredential(trust: trust))
        } catch {
            state.withLock { $0.rejected = true }
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
