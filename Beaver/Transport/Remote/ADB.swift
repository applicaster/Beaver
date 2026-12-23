//
//  ADB.swift
//  Beaver
//
//  D104: Android's debug bridge over TCP, spoken by Beaver itself: no `adb`
//  binary, and no adb server to collide with one a developer has running.
//  The wire is AOSP's (plans/2026-12-12-tv-remote-wire-adb.md): 24-byte
//  frames, an RSA key the TV trusts once a person allows it, then one
//  `exec:` stream per command.
//

import Foundation
import Network
import Security
import Synchronization

/// One ADB frame: a 24-byte little-endian header, then the payload.
struct ADBPacket: Equatable, Sendable {
    static let cnxn: UInt32 = 0x4e584e43, auth: UInt32 = 0x48545541, open: UInt32 = 0x4e45504f,
               okay: UInt32 = 0x59414b4f, wrte: UInt32 = 0x45545257, clse: UInt32 = 0x45534c43, stls: UInt32 = 0x534c5453
    static let headerSize = 24, maxPayload = 1 << 20

    var command: UInt32, arg0: UInt32, arg1: UInt32, payload: Data

    /// What the TV sent isn't ADB.
    struct Malformed: Error, Equatable { let reason: String }

    /// The checksum always goes out: Android 8 and older drop a packet without it, newer ones ignore it.
    var encoded: Data {
        let checksum = payload.reduce(UInt32(0)) { $0 &+ UInt32($1) }
        var data = Data(capacity: Self.headerSize + payload.count)
        for word in [command, arg0, arg1, UInt32(payload.count), checksum, ~command] {
            withUnsafeBytes(of: word.littleEndian) { data.append(contentsOf: $0) }
        }
        return data + payload
    }

    /// Throws for a short header, a wrong magic or a length over `maxPayload`: the connection can't be trusted past it.
    static func header(_ bytes: Data) throws -> (command: UInt32, arg0: UInt32, arg1: UInt32, length: Int) {
        guard bytes.count >= headerSize else { throw Malformed(reason: "a short header") }
        let base = bytes.startIndex
        func word(_ i: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(bytes[base + i * 4 + $1]) << (8 * $1) } }
        guard word(5) == ~word(0) else { throw Malformed(reason: "a header with a wrong magic") }
        guard Int(word(3)) <= maxPayload else { throw Malformed(reason: "a packet over 1 MiB") }
        return (word(0), word(1), word(2), Int(word(3)))
    }
}

/// Beaver's RSA-2048 key for one TV, in memory only: it lives in the credential (`RemoteKeyStore`), never in a file.
struct ADBKey: Sendable {
    /// PKCS#1 `RSAPrivateKey`.
    let der: Data

    struct Failure: LocalizedError { let errorDescription: String? }

    static func generate() throws -> ADBKey {
        // No kSecAttrIsPermanent: the key isn't put in any keychain.
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: 2048]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
              let der = SecKeyCopyExternalRepresentation(key, &error) as Data? else {
            throw Failure(errorDescription: "Beaver couldn't make a key for the TV: \(Self.describe(error))")
        }
        return ADBKey(checked: der)
    }

    init(der: Data) throws {
        _ = try Self.privateKey(der)
        self.der = der
    }

    private init(checked der: Data) { self.der = der }

    /// adbd verifies with `RSA_verify(NID_sha1, token, 20, …)`: the token is a SHA-1 digest already, never hashed again.
    func sign(token: Data) throws -> Data {
        guard token.count == 20 else { throw Failure(errorDescription: "An ADB token is 20 bytes, not \(token.count)") }
        let key = try Self.privateKey(der)
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(key, .rsaSignatureDigestPKCS1v15SHA1, token as CFData, &error) as Data? else {
            throw Failure(errorDescription: "Beaver couldn't sign the TV's token: \(Self.describe(error))")
        }
        return signature
    }

    /// What `AUTH(RSAPUBLICKEY)` carries: base64 of Android's key struct, a space, the label the TV lists, a NUL
    /// (Android 5 ignores a key without it, and the connection then hangs).
    func publicKeyPayload(label: String) throws -> Data {
        let (modulus, exponent) = try publicKey()
        return Data((Self.androidStruct(modulus: modulus, exponent: exponent).base64EncodedString() + " " + label).utf8) + [0]
    }

    /// The public key's modulus (256 bytes, big-endian) and exponent.
    func publicKey() throws -> (modulus: Data, exponent: UInt32) {
        let key = try Self.privateKey(der)
        var error: Unmanaged<CFError>?
        guard let publicKey = SecKeyCopyPublicKey(key),
              let der = SecKeyCopyExternalRepresentation(publicKey, &error) as Data?,
              let (modulus, exponent) = Self.rsaPublicKey(der), modulus.count == 256, exponent.count <= 4 else {
            throw Failure(errorDescription: "Beaver couldn't read its key's public half: \(Self.describe(error))")
        }
        return (modulus, exponent.reduce(0) { $0 << 8 | UInt32($1) })
    }

    /// Android's `RSAPublicKey` (libcrypto_utils/android_pubkey): word count, n0inv, n, R² mod n, e — 524 bytes,
    /// all little-endian. Android 5–6 use n0inv and R² as given, so both must be right.
    static func androidStruct(modulus: Data, exponent: UInt32) -> Data {
        let n = BigUInt(bytes: modulus)
        let words = n.words32(count: 64)
        // n0⁻¹ mod 2³² by Newton's method: x is right in 3 bits to start, and each step doubles that.
        var x = words[0]
        for _ in 0..<5 { x = x &* (2 &- words[0] &* x) }
        let rr = BigUInt(bytes: [1] + [UInt8](repeating: 0, count: 512)) % n   // 2⁴⁰⁹⁶ mod n
        var data = Data(capacity: 524)
        for word in [64, 0 &- x] + words + rr.words32(count: 64) + [exponent] {
            withUnsafeBytes(of: word.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    static func privateKey(_ der: Data) throws -> SecKey {
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                                         kSecAttrKeyClass as String: kSecAttrKeyClassPrivate]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, &error),
              SecKeyGetBlockSize(key) == 256 else {
            throw Failure(errorDescription: "The stored key for the TV isn't an RSA-2048 key: \(describe(error))")
        }
        return key
    }

    /// PKCS#1 `RSAPublicKey ::= SEQUENCE { n INTEGER, e INTEGER }`, the only DER Security hands out here. Any RSA size
    /// (a TV's certificate has its own); both numbers are big-endian, without leading zeros.
    static func rsaPublicKey(_ der: Data) -> (modulus: Data, exponent: Data)? {
        var bytes = [UInt8](der)[...]
        func element(_ tag: UInt8) -> ArraySlice<UInt8>? {
            guard bytes.count >= 2, bytes.removeFirst() == tag else { return nil }
            var length = Int(bytes.removeFirst())
            if length & 0x80 != 0 {
                let count = length & 0x7f
                guard (1...4).contains(count), bytes.count >= count else { return nil }
                length = bytes.prefix(count).reduce(0) { $0 << 8 | Int($1) }
                bytes.removeFirst(count)
            }
            guard bytes.count >= length else { return nil }
            defer { bytes.removeFirst(length) }
            return bytes.prefix(length)
        }
        guard let sequence = element(0x30) else { return nil }
        bytes = sequence
        guard let n = element(0x02)?.drop(while: { $0 == 0 }), !n.isEmpty,
              let e = element(0x02)?.drop(while: { $0 == 0 }), !e.isEmpty else { return nil }
        return (Data(n), Data(e))
    }

    static func describe(_ error: Unmanaged<CFError>?) -> String {
        error.map { ($0.takeRetainedValue() as Error).localizedDescription } ?? "no reason given"
    }
}

/// One TCP connection to a TV's adbd: framing, sign-in, one command at a time. Every wait has a deadline; past it the
/// connection is closed, which is also what ends a read the TV never answers. Every failure leaves it closed: the
/// remote opens a new one.
actor ADBConnection {
    enum Failure: Error, Equatable {
        /// Nothing listens on the port.
        case refused
        /// TCP couldn't connect: why.
        case unreachable(String)
        /// The deadline passed.
        case expired
        /// The TV took the connection and closed it before it answered Beaver's CNXN.
        case hungUp
        /// The TV closed the connection; `sent`: after a command's OPEN went out, so the TV may have run it, or after the
        /// public key did, so the TV may have shown its dialog.
        case closed(sent: Bool)
        /// What the TV sent isn't ADB.
        case malformed(String)
        /// `STLS`: this port is Android 11's Wireless debugging (TLS, paired with a code).
        case tls
        /// The TV doesn't know the key, and no pairing was asked for: it never saw the public key.
        case unknownKey
        /// The TV's dialog wasn't answered by the pairing's deadline.
        case unanswered
        /// The output passed its limit: the stream was closed, and the connection with it.
        case tooBig(limit: Int)
        /// The TV wouldn't open the stream.
        case notRun
    }

    /// What stock adb announces: Android 9+ then skip checksums, older ones clamp it to 0x01000000 and keep them.
    static let version: UInt32 = 0x01000001

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "ADBConnection")
    private var expired = false
    /// The connection is let go of: cancelled, or about to be once a last CLSE is out.
    private var done = false
    private var lastStream: UInt32 = 0
    /// The stream a command runs on, once the TV opened it: a deadline closes it before letting go.
    private var stream: (local: UInt32, remote: UInt32)?
    /// The largest payload the TV takes: 4096 (Android 5–6's) until its CNXN says.
    private(set) var maxData = 4096
    /// The TV's CNXN payload: `device::ro.product.name=…;ro.product.model=…;…`.
    private(set) var banner = ""

    init(host: String, port: UInt16) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 5555,
                                  using: NWParameters(tls: nil, tcp: tcp))
    }

    /// Not while a CLSE is going out: the remote drops a failed connection at once, and that CLSE would be lost.
    deinit { if !done { connection.cancel() } }

    func close() {
        done = true
        connection.cancel()
    }

    /// TCP, by `deadline`.
    func connect(by deadline: ContinuousClock.Instant) async throws {
        let connection = connection, queue = queue
        let resumed = Mutex(false)
        do {
            try await within(deadline) {
                try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
                    connection.stateUpdateHandler = { state in
                        let result: Result<Void, any Error>
                        switch state {
                        case .ready: result = .success(())
                        // `.waiting` would retry on its own, for as long as it likes: the deadline is ours.
                        case .waiting(let error), .failed(let error): result = .failure(Self.failure(error))
                        case .cancelled: result = .failure(Failure.closed(sent: false))
                        default: return
                        }
                        guard resumed.withLock({ was in defer { was = true }; return !was }) else { return }
                        done.resume(with: result)
                    }
                    connection.start(queue: queue)
                }
            }
        } catch Failure.expired {
            throw Failure.unreachable("it doesn't answer")
        } catch {
            connection.cancel()
            throw error
        }
    }

    /// Beaver's CNXN and the TV's first answer: AUTH, CNXN (no auth) or STLS. Shows nothing on the TV.
    func hello(by deadline: ContinuousClock.Instant) async throws -> ADBPacket {
        let answer: ADBPacket
        do {
            answer = try await within(deadline) {
                try await send(ADBPacket(command: ADBPacket.cnxn, arg0: Self.version, arg1: UInt32(ADBPacket.maxPayload),
                                         payload: Data("host::\0".utf8)))
                return try await read()
            }
        } catch Failure.closed {
            throw Failure.hungUp
        }
        switch answer.command {
        case ADBPacket.auth, ADBPacket.cnxn: return answer
        // ponytail: design §5.1 ⚠ — STLS as Wireless debugging's greeting is AOSP's source; check on a Google TV 12+.
        case ADBPacket.stls: close(); throw Failure.tls
        default: close(); throw Failure.malformed("an answer that isn't CNXN, AUTH or STLS")
        }
    }

    /// Signs in with `key`, getting ready by `ready`. A TV that doesn't know the key: with `pairUntil` nil it is
    /// `.unknownKey` and never sees the public key (so no dialog); else it gets the public key, shows its dialog, and
    /// the answer is waited for until `pairUntil`. True when the TV showed its dialog.
    /// `greeting`: what `hello` returned on this connection already; no second CNXN goes out then.
    func signIn(_ key: ADBKey, label: String, greeting: ADBPacket? = nil, by ready: ContinuousClock.Instant,
                pairUntil: ContinuousClock.Instant?) async throws -> Bool {
        var answer = if let greeting { greeting } else { try await hello(by: ready) }
        var shown = false
        if answer.command == ADBPacket.auth {
            let signature = try key.sign(token: try token(in: answer))
            answer = try await within(ready) {
                try await send(ADBPacket(command: ADBPacket.auth, arg0: 2, arg1: 0, payload: signature))
                return try await read()
            }
            if answer.command == ADBPacket.auth {
                // A new token: no key the TV has matches.
                _ = try token(in: answer)
                guard let pairUntil else { close(); throw Failure.unknownKey }
                let publicKey = try key.publicKeyPayload(label: label)
                // ponytail: design §8 item 1 — the dialog for Beaver's key, "Always allow" surviving a reconnect and a
                // Deny being silence are AOSP's source, not yet seen on a TV.
                do {
                    answer = try await within(pairUntil) {
                        try await send(ADBPacket(command: ADBPacket.auth, arg0: 3, arg1: 0, payload: publicKey))
                        // adbd says nothing while its dialog is up, and nothing after a Deny.
                        while true {
                            let packet = try await read()
                            if packet.command == ADBPacket.cnxn { return packet }
                        }
                    }
                } catch Failure.expired {
                    throw Failure.unanswered
                } catch Failure.closed {
                    throw Failure.closed(sent: true)
                }
                shown = true
            }
        }
        // ponytail: design §5.5 ⚠ — a TV that answers CNXN at once (no auth, said of early Fire OS 5) is unverified.
        guard answer.command == ADBPacket.cnxn else { close(); throw Failure.malformed("an answer to sign-in that isn't CNXN") }
        maxData = min(Int(answer.arg1), ADBPacket.maxPayload)
        banner = String(decoding: answer.payload, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        return shown
    }

    /// `command` on an `exec:` stream (raw on every Android from 5: `shell:` is a terminal on 5–6 and breaks a PNG).
    /// Its output, stdout and stderr together, is complete when the TV closes the stream. Past `limit` bytes, or past
    /// `deadline`, the stream is closed and the connection with it.
    func run(_ command: String, limit: Int, by deadline: ContinuousClock.Instant) async throws -> Data {
        lastStream += 1
        let local = lastStream
        var sent = false
        do {
            return try await within(deadline) {
                // The trailing NUL: Android 5 overwrites the last byte with one.
                try await send(ADBPacket(command: ADBPacket.open, arg0: local, arg1: 0, payload: Data("exec:\(command)".utf8) + [0]))
                sent = true
                var output = Data()
                while true {
                    let packet = try await read(limit: min(ADBPacket.maxPayload, limit - output.count), tooBig: limit)
                    // Another stream's packet (one an earlier command left behind) is ignored.
                    guard packet.arg1 == local else { continue }
                    switch packet.command {
                    case ADBPacket.okay:
                        stream = (local, packet.arg0)
                    case ADBPacket.wrte:
                        stream = (local, packet.arg0)
                        output += packet.payload
                        // Without it the TV sends no more on this stream.
                        try await send(ADBPacket(command: ADBPacket.okay, arg0: local, arg1: packet.arg0, payload: Data()))
                    case ADBPacket.clse:
                        defer { stream = nil }
                        guard stream != nil else { throw Failure.notRun }
                        return output
                    default:
                        continue
                    }
                }
            }
        } catch Failure.closed {
            throw Failure.closed(sent: sent)
        }
    }

    // MARK: - Private

    /// The 20 random bytes of `AUTH(TOKEN)`; anything else closes the connection.
    private func token(in packet: ADBPacket) throws -> Data {
        guard packet.arg0 == 1, packet.payload.count == 20 else {
            close()
            throw Failure.malformed("a sign-in token that isn't 20 bytes")
        }
        return packet.payload
    }

    /// Runs `body` by `deadline`. Past it the connection is cancelled (a stream left open told to stop first), which
    /// ends whatever `body` waits for, and the call throws `.expired`. Any failure lets go of the connection.
    private func within<T: Sendable>(_ deadline: ContinuousClock.Instant,
                                     _ body: () async throws -> T) async throws -> T {
        let timer = Task { [weak self] in
            try await Task.sleep(until: deadline, clock: .continuous)
            await self?.expire()
        }
        defer { timer.cancel() }
        do {
            return try await body()
        } catch {
            abandon()
            throw expired ? Failure.expired : error
        }
    }

    private func expire() {
        // `body` returned just as the timer fired: the connection is fine, and kept.
        guard !Task.isCancelled else { return }
        expired = true
        abandon()
    }

    /// Lets go of the connection, telling the TV to stop a stream still open first: `cancel` drops what is still
    /// queued, so it waits for the CLSE to be sent (24 bytes: the socket's buffer always has room).
    private func abandon() {
        guard !done else { return }
        done = true
        let connection = connection
        guard let stream else { return connection.cancel() }
        self.stream = nil
        connection.send(content: ADBPacket(command: ADBPacket.clse, arg0: stream.local, arg1: stream.remote, payload: Data()).encoded,
                        completion: .contentProcessed { _ in connection.cancel() })
    }

    private func send(_ packet: ADBPacket) async throws {
        let connection = connection
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            connection.send(content: packet.encoded, completion: .contentProcessed { error in
                if error == nil { done.resume() } else { done.resume(throwing: Failure.closed(sent: false)) }
            })
        }
    }

    /// The next packet. A payload longer than `limit` is refused from its header, before a byte of it is read
    /// (`tooBig` names the limit the caller set); a malformed header closes the connection.
    private func read(limit: Int = ADBPacket.maxPayload, tooBig: Int = ADBPacket.maxPayload) async throws -> ADBPacket {
        let header: (command: UInt32, arg0: UInt32, arg1: UInt32, length: Int)
        do {
            header = try ADBPacket.header(try await receive(ADBPacket.headerSize))
        } catch let malformed as ADBPacket.Malformed {
            throw Failure.malformed(malformed.reason)
        }
        guard header.length <= limit else { throw Failure.tooBig(limit: tooBig) }
        return ADBPacket(command: header.command, arg0: header.arg0, arg1: header.arg1, payload: try await receive(header.length))
    }

    /// Exactly `count` bytes, or `.closed`.
    private func receive(_ count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        let connection = connection
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Data, any Error>) in
                connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in
                    if let data, data.count == count { done.resume(returning: data) } else { done.resume(throwing: Failure.closed(sent: false)) }
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    /// A connection that didn't open: refused means nothing listens on the port.
    static func failure(_ error: NWError) -> Failure {
        switch error {
        case .posix(.ECONNREFUSED):
            return .refused
        // A closed port refuses; a reset means the TV took the connection first.
        case .posix(.ECONNRESET):
            return .hungUp
        case .posix(.EHOSTUNREACH), .posix(.ENETUNREACH), .posix(.ENETDOWN):
            return .unreachable("no route to it — is it on this Mac's network, and may Beaver use the local network? "
                + "System Settings → Privacy & Security → Local Network")
        default:
            return .unreachable(error.localizedDescription)
        }
    }
}

/// Connections a probe opened and the TV answered with AUTH, each waiting for the sign-in that follows: one per TV. A
/// Fire TV was seen to reset every connection after its first was dropped before sign-in (not proven to be why), so a
/// probe doesn't drop its own. The driver owns one (`RemoteDriver.androidTV`): the registry lets go of a probe's remote as
/// soon as the probe answers.
actor ADBWaitingRoom {
    private var waiting: [String: (link: ADBConnection, greeting: ADBPacket)] = [:]

    func has(_ address: String) -> Bool { waiting[address] != nil }

    /// Closed after `limit` if nobody takes it.
    func keep(_ link: ADBConnection, _ greeting: ADBPacket, at address: String, for limit: Duration) async {
        // Two probes ran at once: one connection waits.
        guard waiting[address] == nil else { return await link.close() }
        waiting[address] = (link, greeting)
        Task { [weak link] in
            try? await Task.sleep(for: limit)
            if let link { await drop(link, at: address) }
        }
    }

    func take(_ address: String) -> (link: ADBConnection, greeting: ADBPacket)? { waiting.removeValue(forKey: address) }

    private func drop(_ link: ADBConnection, at address: String) async {
        // Taken, or another one waits by now.
        guard waiting[address]?.link === link else { return }
        waiting[address] = nil
        await link.close()
    }
}
