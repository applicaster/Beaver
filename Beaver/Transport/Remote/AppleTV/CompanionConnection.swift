//
//  CompanionConnection.swift
//  Beaver
//
//  D104: one TCP connection speaking Companion frames (wire notes §2): a
//  1-byte type, a 3-byte big-endian length, one OPACK dictionary. After
//  pair-verify every frame both ways goes through `HAPPairing.FrameCipher`:
//  the reader switches itself, on the very frame that ends pair-verify.
//  One reader owns the socket, so frames are decrypted in order (the nonce
//  is a counter); callers wait for the frame they want and the rest is
//  dropped. The fake Apple TV in the tests runs the TV's side on it too.
//

import Foundation
import Network
import Synchronization

actor CompanionConnection {
    enum FrameType {
        static let pairSetupStart: UInt8 = 3, pairSetupNext: UInt8 = 4
        static let pairVerifyStart: UInt8 = 5, pairVerifyNext: UInt8 = 6, encrypted: UInt8 = 8
    }

    struct Frame: Sendable {
        let type: UInt8
        let message: OPACK.Value
    }

    enum Failure: Error, Equatable {
        case closed, timedOut, notAuthentic
        /// A header announced more than this many bytes: the connection is closed before the body is read.
        case tooLarge(limit: Int)
        /// Beaver's own message is over `AppleTVRemote.frameLimit`: nothing was sent, the connection is as it was.
        case tooLong
        case unreachable(String)
    }

    /// Frames nobody waited for, kept a little while: a reply may land between a send and the wait for it.
    private static let inboxLimit = 16
    /// Until pair-verify is over, whoever answers is a stranger, and its frames are under 2 KB.
    static let clearFrameLimit = 64 << 10

    private let connection: NWConnection
    /// Each direction has its own copy, as each counts its own frames.
    private var opening: HAPPairing.FrameCipher?, sealing: HAPPairing.FrameCipher?
    /// Takes over `opening` once the peer's next pair-verify frame was read.
    private var expected: HAPPairing.FrameCipher?
    private var inbox: [Frame] = []
    private var waiter: (token: Int, match: @Sendable (Frame) -> Bool, continuation: CheckedContinuation<Frame, any Error>)?
    private var lastToken = 0
    /// Sends the socket hasn't taken yet.
    private var sends: Set<Int> = []
    /// Why the connection ended; nil while it is open.
    private var failure: Failure?

    var isOpen: Bool { failure == nil }

    private init(_ connection: NWConnection) { self.connection = connection }

    /// A connection to the TV, ready by `deadline` or not at all.
    static func open(host: String, port: UInt16, by deadline: ContinuousClock.Instant) async throws(Failure) -> CompanionConnection {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        guard let port = NWEndpoint.Port(rawValue: port) else { throw .unreachable("port 0") }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: NWParameters(tls: nil, tcp: tcp))
        return try await started(connection, by: deadline)
    }

    /// The TV's side of a connection a listener accepted.
    static func accepted(_ connection: NWConnection, by deadline: ContinuousClock.Instant) async throws(Failure) -> CompanionConnection {
        try await started(connection, by: deadline)
    }

    private static func started(_ connection: NWConnection, by deadline: ContinuousClock.Instant) async throws(Failure) -> CompanionConnection {
        // The first of ready, failed and the deadline takes the continuation (as `TVBridge.pong` does). `finish` is a
        // closure and not a local function: a task that captured the function would capture the lock by reference.
        let waiting = Mutex<CheckedContinuation<Result<Void, Failure>, Never>?>(nil)
        let result: Result<Void, Failure> = await withCheckedContinuation { done in
            waiting.withLock { $0 = done }
            let finish: @Sendable (Result<Void, Failure>) -> Void = { result in
                guard let done = waiting.withLock({ $0.take() }) else { return }
                if case .failure = result { connection.cancel() }
                done.resume(returning: result)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.success(()))
                // Refused, no route: Network waits for a better path; the TV won't appear in time.
                case .waiting(let error), .failed(let error): finish(.failure(.unreachable(error.localizedDescription)))
                case .cancelled: finish(.failure(.closed))
                default: break
                }
            }
            connection.start(queue: DispatchQueue(label: "CompanionConnection"))
            Task {
                try? await Task.sleep(until: deadline, clock: .continuous)
                finish(.failure(.timedOut))
            }
        }
        try result.get()
        connection.stateUpdateHandler = nil
        let link = CompanionConnection(connection)
        await link.startReading()
        return link
    }

    /// Called before the frame whose answer ends pair-verify (M3; on the TV's side, M2). The reader switches to `cipher`
    /// right after that answer, so a sealed frame on its heels isn't read as plaintext. Whatever came in the clear is
    /// dropped, now and at the switch: anyone on the path could have planted it to be taken for a reply later.
    func expectSealed(with cipher: HAPPairing.FrameCipher) {
        expected = cipher
        sealing = nil
        inbox = []
    }

    /// Everything sent from now on is sealed: pair-verify's last frame went out, or checked out.
    func startSealing() { sealing = opening }

    func send(_ type: UInt8, _ message: OPACK.Value, by deadline: ContinuousClock.Instant) async throws(Failure) {
        try await write(try frame(type, message), by: deadline)
    }

    /// The frame for `message`, sealed once sealing started; it must be written before the next one is made.
    func frame(_ type: UInt8, _ message: OPACK.Value) throws(Failure) -> Data {
        let payload = OPACK.pack(message)
        guard payload.count + 16 <= AppleTVRemote.frameLimit else { throw .tooLong }
        guard sealing != nil else { return try Self.plainFrame(type, payload) }
        do { return try sealing!.seal(type: type, payload: payload) } catch { throw .tooLong }
    }

    static func plainFrame(_ type: UInt8, _ payload: Data) throws(Failure) -> Data {
        guard payload.count <= 0xFF_FFFF else { throw .tooLong }
        return Data([type, UInt8(payload.count >> 16), UInt8(payload.count >> 8 & 0xFF), UInt8(payload.count & 0xFF)]) + payload
    }

    /// Bytes as they are; tests write broken frames with it. A peer that stopped reading leaves a send waiting: past
    /// `deadline` the connection is closed, which is the only thing that ends it.
    func write(_ bytes: Data, by deadline: ContinuousClock.Instant) async throws(Failure) {
        if let failure { throw failure }
        lastToken += 1
        let token = lastToken
        sends.insert(token)
        let timer = Task { [weak self] in
            try await Task.sleep(until: deadline, clock: .continuous)
            await self?.expireSend(token)
        }
        let connection = connection
        let problem: NWError? = await withCheckedContinuation { done in
            connection.send(content: bytes, completion: .contentProcessed { done.resume(returning: $0) })
        }
        timer.cancel()
        sends.remove(token)
        if problem != nil {
            end(.closed)
            throw failure ?? .closed
        }
    }

    private func expireSend(_ token: Int) {
        if sends.contains(token) { end(.timedOut) }
    }

    /// The next frame `match` takes (one already kept first); `.timedOut` at `deadline`, which leaves the
    /// connection open; the connection's failure once it ends.
    func next(by deadline: ContinuousClock.Instant, where match: @escaping @Sendable (Frame) -> Bool) async throws -> Frame {
        if let i = inbox.firstIndex(where: match) { return inbox.remove(at: i) }
        if let failure { throw failure }
        try Task.checkCancellation()
        lastToken += 1
        let token = lastToken
        let timer = Task { [weak self] in
            try await Task.sleep(until: deadline, clock: .continuous)
            await self?.resume(token, with: .failure(Failure.timedOut))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter = (token, match, $0) }
        } onCancel: {
            Task { await self.resume(token, with: .failure(CancellationError())) }
        }
    }

    func close() { end(.closed) }

    // MARK: - Reading

    private func startReading() {
        Task { await self.readLoop() }
    }

    private func readLoop() async {
        do {
            while failure == nil {
                let header = try await Self.read(connection, 4)
                let length = Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
                let limit = opening == nil ? Self.clearFrameLimit : AppleTVRemote.frameLimit
                guard length <= limit else { throw Failure.tooLarge(limit: limit) }
                let body = length == 0 ? Data() : try await Self.read(connection, length)
                let payload: Data
                if opening != nil {
                    // Not sealed, or not by the TV: nothing after it could be trusted or even decrypted.
                    do { payload = try opening!.open(header: header, body: body) } catch { throw Failure.notAuthentic }
                } else {
                    payload = body
                    if header[0] == FrameType.pairVerifyNext, let expected {
                        opening = expected
                        self.expected = nil
                        inbox = []
                    }
                }
                // Not a dictionary: nothing a TV says, so nothing anyone waits for.
                guard let message = try? OPACK.unpack(payload), message.pairs != nil else { continue }
                deliver(Frame(type: header[0], message: message))
            }
        } catch {
            end(error as? Failure ?? .closed)
        }
    }

    /// Exactly `count` bytes, or the connection is over.
    private static func read(_ connection: NWConnection, _ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { done in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let data, data.count == count { done.resume(returning: data) } else { done.resume(throwing: error ?? Failure.closed) }
            }
        }
    }

    private func deliver(_ frame: Frame) {
        if let waiter, waiter.match(frame) {
            self.waiter = nil
            waiter.continuation.resume(returning: frame)
        } else {
            inbox.append(frame)
            if inbox.count > Self.inboxLimit { inbox.removeFirst() }
        }
    }

    private func resume(_ token: Int, with result: Result<Frame, any Error>) {
        guard let waiter, waiter.token == token else { return }
        self.waiter = nil
        waiter.continuation.resume(with: result)
    }

    private func end(_ reason: Failure) {
        if failure == nil { failure = reason }
        connection.cancel()
        if let waiter {
            self.waiter = nil
            waiter.continuation.resume(throwing: failure ?? reason)
        }
    }
}
