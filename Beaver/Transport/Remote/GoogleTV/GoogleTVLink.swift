//
//  GoogleTVLink.swift
//  Beaver
//
//  D107: one TLS connection to a TV's remote service, for either of its
//  ports: Beaver's certificate goes out, the TV's is shown to whoever opens
//  the connection before anything is sent, and messages go both ways with a
//  length in front. One reader owns the socket for as long as it is open, so
//  a TV that hangs up between two calls is noticed.
//

import Foundation
import Network
import Security
import Synchronization

actor GoogleTVLink {
    enum Failure: Error, Equatable {
        /// Nothing listens on the port.
        case refused
        /// TCP couldn't connect: why.
        case unreachable(String)
        case timedOut
        /// The TV hung up.
        case closed
        /// What answers doesn't get through a TLS handshake with Beaver.
        case tls
        /// The TV's certificate came, and `accept` didn't want it: nothing was sent.
        case rejected
        case malformed(String)
    }

    /// Messages nobody took yet: a reply may land before the wait for it. A TV that sends more unread isn't one.
    private static let inboxLimit = 64

    /// X.509: the certificate the TV showed on this connection.
    nonisolated let certificate: Data

    private let connection: NWConnection
    private var reader = Protobuf.FrameReader()
    private var inbox: [Data] = []
    private var waiter: (token: Int, continuation: CheckedContinuation<Data, any Error>)?
    private var lastToken = 0
    /// Why the connection ended; nil while it is open.
    private var failure: Failure?

    var isOpen: Bool { failure == nil }

    private init(_ connection: NWConnection, certificate: Data) {
        self.connection = connection
        self.certificate = certificate
    }

    /// A finished handshake by `deadline`. `accept` gets the TV's certificate. With TLS 1.3 the TV may still refuse
    /// Beaver's own after this: only its first message proves it didn't. `local`: a test's own port (`TestWaits.swift`).
    static func open(host: String, port: UInt16, identity: ClientIdentity?, from local: NWEndpoint? = nil,
                     by deadline: ContinuousClock.Instant, accept: @escaping @Sendable (Data) -> Bool) async throws -> GoogleTVLink {
        guard let port = NWEndpoint.Port(rawValue: port) else { throw Failure.unreachable("port 0") }
        let seen = Mutex<(certificate: Data?, rejected: Bool)>((nil, false))
        let tls = NWProtocolTLS.Options(), options = tls.securityProtocolOptions
        if let identity { sec_protocol_options_set_local_identity(options, try identity.secIdentity()) }
        // A resumed session shows no certificate, and each connection's is checked.
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        // The TV's certificate is its own: no trust store and no host name match it (`RemoteTLS`).
        sec_protocol_options_set_verify_block(options, { _, trust, done in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
            let leaf = chain?.first.map { SecCertificateCopyData($0) as Data }
            let accepted = leaf.map(accept) ?? false
            seen.withLock { $0 = (leaf, leaf != nil && !accepted) }
            done(accepted)
        }, .global())
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.requiredLocalEndpoint = local
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
        // The first of ready, failed and the deadline takes the continuation, as in `CompanionConnection.started`.
        let waiting = Mutex<CheckedContinuation<Failure?, Never>?>(nil)
        let problem: Failure? = await withCheckedContinuation { done in
            waiting.withLock { $0 = done }
            let finish: @Sendable (Failure?) -> Void = { problem in
                guard let done = waiting.withLock({ $0.take() }) else { return }
                if problem != nil { connection.cancel() }
                done.resume(returning: problem)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(nil)
                // `.waiting` would retry on its own, for as long as it likes: the deadline is ours.
                case .waiting(let error), .failed(let error): finish(Self.failure(error))
                case .cancelled: finish(.closed)
                default: break
                }
            }
            connection.start(queue: DispatchQueue(label: "GoogleTVLink"))
            Task {
                try? await Task.sleep(until: deadline, clock: .continuous)
                finish(.timedOut)
            }
        }
        let (certificate, rejected) = seen.withLock { $0 }
        if rejected { connection.cancel(); throw Failure.rejected }
        if let problem { throw problem }
        guard let certificate else { connection.cancel(); throw Failure.tls }
        connection.stateUpdateHandler = nil
        let link = GoogleTVLink(connection, certificate: certificate)
        await link.read()
        return link
    }

    private static func failure(_ error: NWError) -> Failure {
        if case .tls = error { return .tls }
        return switch ADBConnection.failure(error) {
        case .refused: .refused
        case .unreachable(let why): .unreachable(why)
        default: .closed
        }
    }

    /// `messages` in one write, so nothing gets between them. Past `deadline` (a TV that stopped reading) the connection
    /// is closed, which is the only thing that ends the wait.
    func send(_ messages: [Data], by deadline: ContinuousClock.Instant) async throws {
        if let failure { throw failure }
        let timer = Task { [weak self] in
            try await Task.sleep(until: deadline, clock: .continuous)
            await self?.expireSend()
        }
        defer { timer.cancel() }
        let connection = connection, bytes = Data(messages.map(Protobuf.framed).joined())
        let sent = await withCheckedContinuation { done in
            connection.send(content: bytes, completion: .contentProcessed { done.resume(returning: $0 == nil) })
        }
        if !sent {
            end(.closed)
            throw failure ?? .closed
        }
    }

    private func expireSend() {
        // The send ended just as the timer fired: the connection is fine.
        if !Task.isCancelled { end(.timedOut) }
    }

    /// The TV's next message, one call at a time. `.timedOut` at `deadline` leaves the connection open; once it has
    /// ended, its failure.
    func next(by deadline: ContinuousClock.Instant) async throws -> Data {
        if !inbox.isEmpty { return inbox.removeFirst() }
        if let failure { throw failure }
        lastToken += 1
        let token = lastToken
        let timer = Task { [weak self] in
            try await Task.sleep(until: deadline, clock: .continuous)
            await self?.giveUp(token, Failure.timedOut)
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter = (token, $0) }
        } onCancel: {
            Task { await self.giveUp(token, CancellationError()) }
        }
    }

    private func giveUp(_ token: Int, _ error: any Error) {
        guard let waiter, waiter.token == token else { return }
        self.waiter = nil
        waiter.continuation.resume(throwing: error)
    }

    func close() { end(.closed) }

    // MARK: - Reading

    private func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, isComplete, error in
            // Holds the link: it lives until its connection ends, which `close` and the TV both do.
            Task { await self.received(data, ended: isComplete || error != nil) }
        }
    }

    private func received(_ data: Data?, ended: Bool) {
        guard failure == nil else { return }
        do {
            reader.append(data ?? Data())
            while let message = try reader.next() {
                if let waiter {
                    self.waiter = nil
                    waiter.continuation.resume(returning: message)
                } else {
                    guard inbox.count < Self.inboxLimit else { throw Protobuf.Malformed(reason: "more messages than Beaver asked for") }
                    inbox.append(message)
                }
            }
        } catch {
            return end(.malformed((error as? Protobuf.Malformed)?.reason ?? "something unreadable"))
        }
        if ended { end(.closed) } else { read() }
    }

    private func end(_ reason: Failure) {
        guard failure == nil else { return }
        failure = reason
        connection.cancel()
        if let waiter { giveUp(waiter.token, reason) }
    }
}
