//
//  CompanionConnection.swift
//  Beaver
//
//  D104: one TCP connection speaking Companion frames (wire notes §2): a
//  1-byte type, a 3-byte big-endian length, one OPACK dictionary. After
//  pair-verify every frame both ways goes through `HAPPairing.FrameCipher`.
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
        /// A header announced more than `AppleTVRemote.frameLimit`: the connection is closed before the body is read.
        case tooLarge
        case unreachable(String)
    }

    /// Frames nobody waited for, kept a little while: a reply may land between a send and the wait for it.
    private static let inboxLimit = 16

    private let connection: NWConnection
    private var cipher: HAPPairing.FrameCipher?
    private var inbox: [Frame] = []
    private var waiter: (token: Int, match: @Sendable (Frame) -> Bool, continuation: CheckedContinuation<Frame, any Error>)?
    private var lastToken = 0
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
        let once = Mutex(false)
        let result: Result<Void, Failure> = await withCheckedContinuation { done in
            @Sendable func finish(_ result: Result<Void, Failure>) {
                guard !once.withLock({ let was = $0; $0 = true; return was }) else { return }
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

    /// Every frame from now on, both ways, is sealed: the first one after pair-verify's M4.
    func encrypt(with cipher: HAPPairing.FrameCipher) { self.cipher = cipher }

    func send(_ type: UInt8, _ message: OPACK.Value) async throws(Failure) {
        let payload = OPACK.pack(message)
        let frame: Data
        if cipher != nil {
            do { frame = try cipher!.seal(type: type, payload: payload) } catch { throw .tooLarge }
        } else {
            frame = try Self.plainFrame(type, payload)
        }
        try await write(frame)
    }

    static func plainFrame(_ type: UInt8, _ payload: Data) throws(Failure) -> Data {
        guard payload.count <= 0xFF_FFFF else { throw .tooLarge }
        return Data([type, UInt8(payload.count >> 16), UInt8(payload.count >> 8 & 0xFF), UInt8(payload.count & 0xFF)]) + payload
    }

    /// Bytes as they are; tests write broken frames with it.
    func write(_ bytes: Data) async throws(Failure) {
        if let failure { throw failure }
        let connection = connection
        let sent: NWError? = await withCheckedContinuation { done in
            connection.send(content: bytes, completion: .contentProcessed { done.resume(returning: $0) })
        }
        if sent != nil {
            end(.closed)
            throw .closed
        }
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
                guard length <= AppleTVRemote.frameLimit else { throw Failure.tooLarge }
                let body = length == 0 ? Data() : try await Self.read(connection, length)
                let payload: Data
                if cipher != nil {
                    do { payload = try cipher!.open(header: header, body: body) } catch { throw Failure.notAuthentic }
                } else {
                    payload = body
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
