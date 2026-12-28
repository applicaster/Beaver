import Testing
import Foundation
import Network
import Security
@testable import BeaverCore

/// D107: the client certificate an Android TV knows Beaver by, made by Beaver and taken by macOS's own TLS.
@Suite("Client identity", .timeLimit(.minutes(1)))
struct ClientIdentityTests {

    @Test("A new identity becomes a sec_identity_t that holds its certificate")
    func secIdentityHoldsTheCertificate() throws {
        let identity = try #require(sec_identity_copy_ref(Self.client.secIdentity())).takeRetainedValue()
        var certificate: SecCertificate?
        #expect(SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess)
        #expect(SecCertificateCopyData(try #require(certificate)) as Data == Self.client.certificateDER)
    }

    @Test("The same key and name make the same certificate, another name another; a name it can't hold is refused")
    func certificateIsDeterministic() throws {
        let key = Self.client.keyDER
        #expect(try ClientIdentity.certificate(for: key, name: "Beaver") == Self.client.certificateDER)
        #expect(try ClientIdentity.certificate(for: key, name: "Beaver 2") != Self.client.certificateDER)
        for name in ["", "Бобёр", String(repeating: "b", count: 65)] {
            #expect(throws: ClientIdentity.Failure.self) { try ClientIdentity.certificate(for: key, name: name) }
        }
    }

    @Test("Security reads the certificate: its name, and the key's own public half")
    func securityReadsTheCertificate() throws {
        let certificate = try #require(SecCertificateCreateWithData(nil, Self.server.certificateDER as CFData))
        #expect(SecCertificateCopySubjectSummary(certificate) as String? == "TV")
        let read = try #require(ClientIdentity.rsaPublicKey(ofCertificate: Self.server.certificateDER))
        #expect(try read == Self.server.publicKey())
        // From the private key, not from the certificate.
        #expect(try read.modulus == ADBKey(der: Self.server.keyDER).publicKey().modulus)
        #expect(read.modulus.count == 256)
        #expect(read.exponent == Data([1, 0, 1]))
    }

    @Test("A TV's certificate may have another RSA size; an EC one and garbage have no RSA key")
    func otherCertificates() throws {
        // LibreSSL: `openssl req -x509 -newkey rsa:1024 -subj /CN=test`, and its `-modulus`.
        let rsa1024 = try #require(Data(base64Encoded: """
            MIIBlDCB/gIJAMhRseVNbF7uMA0GCSqGSIb3DQEBCwUAMA8xDTALBgNVBAMMBHRlc3QwHhcNMjYxMjIzMTY1NDQ0WhcNMzYxMjIwMTY1NDQ0WjAP\
            MQ0wCwYDVQQDDAR0ZXN0MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQC4wShPTNs7HoBPhFmDx6I9o7mRWSA2iNKRONKcBpXC6K6ZYWBjun+d\
            L8TkB3iOnBag8mzuQK6DiCI4jcLcLz5Vdru9TM4sDUYEmbiOTfWdZgZ83Joed4ygkXilW0vbINBb6Mhrz03AkHLKgdegSwVpAdYlJ/NMtdnnxsys\
            N+CQJwIDAQABMA0GCSqGSIb3DQEBCwUAA4GBAC5OHVCgIjvc2UMyK5PWqd/DenPCXZyHAwESa4XMy9RewMtHBQThYkmhu/ErVtev5EJsgCnIugDS\
            sjfeh3JjZhB0NR7Sy3qeRJpky9IgOvfR84cLivr6YiL9qWhDeEPL3Do7FtBj8ZCpYkKxMmTAM9yjjub4FXdubCzyxSFVWqzL
            """))
        let read = try #require(ClientIdentity.rsaPublicKey(ofCertificate: rsa1024))
        #expect(hex(read.modulus) == """
            b8c1284f4cdb3b1e804f845983c7a23da3b99159203688d29138d29c0695c2e8ae99616063ba7f9d2fc4e407788e9c16a0f26cee40ae8388\
            22388dc2dc2f3e5576bbbd4cce2c0d460499b88e4df59d66067cdc9a1e778ca09178a55b4bdb20d05be8c86bcf4dc09072ca81d7a04b0569\
            01d62527f34cb5d9e7c6ccac37e09027
            """)
        #expect(read.exponent == Data([1, 0, 1]))

        // `openssl ecparam -name prime256v1 -genkey`, then `openssl req -x509 -subj /CN=test`.
        let ec = try #require(Data(base64Encoded: """
            MIIBDjCBtAIJAMg6QzSwFqKIMAoGCCqGSM49BAMCMA8xDTALBgNVBAMMBHRlc3QwHhcNMjYxMjIzMTY1NDQ0WhcNMzYxMjIwMTY1NDQ0WjAPMQ0w\
            CwYDVQQDDAR0ZXN0MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEFpRpjqXez026TioL4/AF907FykQ+2i/g96Rd5b4Sxsykc7WduXKo8WESr6IM\
            WCNEYY8Sm29QwLxgGPep0YqM5DAKBggqhkjOPQQDAgNJADBGAiEA3pZuExug/hxcevmZpQp95YPyp9eqUJofHcphS87YP+oCIQDHX3IV149ZyfxY\
            AzN7H/9NjXLlR6OGaeRM7MXbIh0xdg==
            """))
        #expect(SecCertificateCreateWithData(nil, ec as CFData) != nil)
        #expect(ClientIdentity.rsaPublicKey(ofCertificate: ec) == nil)
        #expect(ClientIdentity.rsaPublicKey(ofCertificate: Data("not a certificate".utf8)) == nil)
    }

    @Test("A stored identity comes back the same; another key's certificate and garbage are refused")
    func storedIdentity() throws {
        let (client, server) = (Self.client, Self.server)
        #expect(try ClientIdentity(keyDER: client.keyDER, certificateDER: client.certificateDER) == client)
        let garbage = Data("garbage".utf8)
        for (key, certificate) in [(client.keyDER, server.certificateDER), (client.keyDER, garbage), (garbage, client.certificateDER)] {
            #expect(throws: ClientIdentity.Failure.self) { try ClientIdentity(keyDER: key, certificateDER: certificate) }
        }
    }

    // MARK: TLS

    @Test("A TLS server that demands a client certificate gets Beaver's, byte for byte, and both talk",
          arguments: [tls_protocol_version_t.TLSv12, .TLSv13])
    func mutualTLS(version: tls_protocol_version_t) async throws {
        let server = try await TLSServer(Self.server, version)
        defer { server.listener.cancel() }
        let (serverLeaves, serverLeaf) = AsyncStream<Data>.makeStream()
        let client = try server.connection(from: Self.client, version, sees: serverLeaf)
        let (states, state) = AsyncStream<String>.makeStream()
        client.stateUpdateHandler = { state.yieldOutcome($0) }
        client.start(queue: .global())
        defer { client.cancel() }

        #expect(try await next(of: states, "The client's handshake didn't end") == "ready")
        let accepted = try await next(of: server.connections, "The server got no connection")
        defer { accepted.cancel() }
        #expect(try await next(of: server.outcomes, "The server's handshake didn't end") == "ready")
        #expect(try await next(of: server.clientLeaves, "The server saw no certificate") == Self.client.certificateDER)
        #expect(try await next(of: serverLeaves, "The client saw no certificate") == Self.server.certificateDER)

        client.send(content: Data("ping".utf8), completion: .idempotent)
        #expect(try await accepted.read("The server read nothing") == Data("ping".utf8))
        accepted.send(content: Data("pong".utf8), completion: .idempotent)
        #expect(try await client.read("The client read nothing") == Data("pong".utf8))
    }

    /// The server's word counts: with TLS 1.3 a client is ready before the server has looked at its certificate.
    @Test("The same server refuses a client without a certificate", arguments: [tls_protocol_version_t.TLSv12, .TLSv13])
    func noClientCertificate(version: tls_protocol_version_t) async throws {
        let server = try await TLSServer(Self.server, version)
        defer { server.listener.cancel() }
        let (_, serverLeaf) = AsyncStream<Data>.makeStream()
        let client = try server.connection(from: nil, version, sees: serverLeaf)
        client.start(queue: .global())
        defer { client.cancel() }
        let outcome = try await next(of: server.outcomes, "The server's handshake didn't end")
        #expect(outcome != "ready")
        #expect(outcome.contains("-98"), "Not a TLS error: \(outcome)")
    }

    /// RSA-2048 generation takes a moment: one of each for all the tests.
    private static let client = try! ClientIdentity.generate(), server = try! ClientIdentity.generate(name: "TV")
}

private extension AsyncStream<String>.Continuation {
    /// How a handshake ended: "ready", or the error.
    func yieldOutcome(_ state: NWConnection.State) {
        switch state {
        case .ready: yield("ready")
        case .waiting(let error), .failed(let error): yield("\(error)")
        default: break
        }
    }
}

/// TLS on loopback that demands a client certificate, takes any, and tells what it saw.
private struct TLSServer {
    let listener: NWListener
    let port: NWEndpoint.Port
    let connections: AsyncStream<NWConnection>, outcomes: AsyncStream<String>, clientLeaves: AsyncStream<Data>

    init(_ identity: ClientIdentity, _ version: tls_protocol_version_t) async throws {
        let (connections, connection) = AsyncStream<NWConnection>.makeStream()
        let (outcomes, outcome) = AsyncStream<String>.makeStream()
        let (clientLeaves, clientLeaf) = AsyncStream<Data>.makeStream()
        (self.connections, self.outcomes, self.clientLeaves) = (connections, outcomes, clientLeaves)
        var problem = ""
        // Another run may hold a port of this one's range: the next is tried, as `listeningServer` does.
        for _ in 0..<10 {
            let port = NWEndpoint.Port(rawValue: TestPort.next())!
            let parameters = try Self.parameters(identity, version, port: port, sees: clientLeaf)
            let listener = try NWListener(using: parameters)
            listener.newConnectionHandler = {
                $0.stateUpdateHandler = { outcome.yieldOutcome($0) }
                $0.start(queue: .global())
                connection.yield($0)
            }
            do {
                try await listener.startListening(as: "The TLS server", on: .global())
                (self.listener, self.port) = (listener, port)
                return
            } catch {
                problem = "\(error)"
            }
        }
        throw NeverCame(description: "No port for the TLS server. The last one: \(problem)")
    }

    func connection(from identity: ClientIdentity?, _ version: tls_protocol_version_t,
                    sees leaf: AsyncStream<Data>.Continuation) throws -> NWConnection {
        // A local port of its own: see `connect(toLocalPort:)`.
        NWConnection(host: "127.0.0.1", port: port, using: try Self.parameters(identity, version, port: .any, sees: leaf))
    }

    /// `port`: the local one.
    private static func parameters(_ identity: ClientIdentity?, _ version: tls_protocol_version_t, port: NWEndpoint.Port,
                                   sees leaf: AsyncStream<Data>.Continuation) throws -> NWParameters {
        let tls = NWProtocolTLS.Options(), options = tls.securityProtocolOptions
        if let identity { sec_protocol_options_set_local_identity(options, try identity.secIdentity()) }
        sec_protocol_options_set_min_tls_protocol_version(options, version)
        sec_protocol_options_set_max_tls_protocol_version(options, version)
        sec_protocol_options_set_peer_authentication_required(options, true)
        sec_protocol_options_set_verify_block(options, { _, trust, done in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
            if let first = chain?.first { leaf.yield(SecCertificateCopyData(first) as Data) }
            done(true)
        }, .global())
        let parameters = NWParameters(tls: tls)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        return parameters
    }
}
