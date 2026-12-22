//
//  SRPClient.swift
//  Beaver
//
//  D104: SRP-6a for Apple TV pair-setup, byte for byte as srptools 1.0.1
//  computes it for pyatv (`context.py`): RFC 5054's 3072-bit group, g = 5,
//  SHA-512, user "Pair-Setup". Which values are padded to 384 bytes before
//  hashing and which are hashed at their minimal length is where a port
//  breaks (wire notes §4, "SRP-6a exactly as srptools computes it").
//

import CryptoKit
import Foundation

struct SRPClient: Sendable {
    struct BadServerKey: Error {}

    /// RFC 5054 appendix A, 3072-bit group, from srptools' `constants.py` `PRIME_3072`.
    static let prime = BigUInt(hex: """
        FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74
        020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F1437
        4FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED
        EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF05
        98DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB
        9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B
        E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF695581718
        3995497CEA956AE515D2261898FA051015728E5A8AAAC42DAD33170D04507A33
        A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7
        ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864
        D87602733EC86A64521F2B18177B200CBBE117577A615D6C770988C0BAD946E2
        08E24FA074E5AB3143DB5BFCE0FD108E4B82D120A93AD2CAFFFFFFFFFFFFFFFF
        """)!
    static let generator = BigUInt(5)
    /// k = H(N ‖ PAD(g)).
    static let multiplier = BigUInt(bytes: hash(prime.bytes, padded(generator)))

    private let username: String
    /// H(I ‖ ":" ‖ P), so the code itself isn't kept (or shown by a dump of this value).
    private let credentials: Data
    private let a: BigUInt, A: BigUInt
    private(set) var proof = Data(), sessionKey = Data()
    private var serverProof = Data()

    /// `privateKey` is a: 32 random bytes in production.
    init(username: String, password: String, privateKey: Data) {
        self.username = username
        credentials = Self.hash(Data("\(username):\(password)".utf8))
        a = BigUInt(bytes: privateKey)
        A = Self.generator.power(a, modulus: Self.prime)
    }

    /// A, as pyatv sends it in M3: minimal, so 383 bytes about once in 256.
    // ponytail: HAP says 384 bytes; check on a TV that a 383-byte A pairs (pyatv's minimal form is all anyone has tried).
    var publicKey: Data { A.bytes }

    /// Throws for a B that is 0 mod N (srptools' check) or, stricter than srptools, not below N.
    mutating func process(salt: Data, serverPublicKey: Data) throws {
        let N = Self.prime
        // Checked before `padded`, which traps on more than 384 bytes: the TV's value must not take Beaver down.
        guard serverPublicKey.count <= 384 else { throw BadServerKey() }
        let B = BigUInt(bytes: serverPublicKey)
        guard !B.isZero, B < N else { throw BadServerKey() }
        let u = Self.scrambler(A, B)
        let x = BigUInt(bytes: Self.hash(salt, credentials))
        let kv = (Self.multiplier * Self.generator.power(x, modulus: N)) % N
        // (B − k·v) mod N; B < N and kv < N, so the BigUInt subtraction can't go below zero (which would trap).
        let S = ((B + N - kv) % N).power(a + u * x, modulus: N)
        sessionKey = Self.hash(S.bytes)
        proof = Self.clientProof(username: username, salt: salt, A: A, B: B, K: sessionKey)
        serverProof = Self.serverProof(A: A, clientProof: proof, K: sessionKey)
    }

    /// The TV's M2 = H(A ‖ M1 ‖ K); pyatv never checks it. `SymmetricKey` compares in constant time.
    func verify(serverProof: Data) -> Bool {
        !proof.isEmpty && SymmetricKey(data: serverProof) == SymmetricKey(data: self.serverProof)
    }

    // MARK: Shared with the TV's side (the fake Apple TV in tests)

    static func hash(_ parts: Data...) -> Data {
        var hasher = SHA512()
        for part in parts { hasher.update(data: part) }
        return Data(hasher.finalize())
    }

    static func padded(_ value: BigUInt) -> Data { value.bytes(count: 384) }

    /// x = H(s ‖ H(I ‖ ":" ‖ P)), the salt as received.
    static func passwordHash(salt: Data, username: String, password: String) -> BigUInt {
        BigUInt(bytes: hash(salt, hash(Data("\(username):\(password)".utf8))))
    }

    /// u = H(PAD(A) ‖ PAD(B)): the one place A and B are padded.
    static func scrambler(_ A: BigUInt, _ B: BigUInt) -> BigUInt {
        BigUInt(bytes: hash(padded(A), padded(B)))
    }

    /// M1 = H(H(N) xor H(g) ‖ H(I) ‖ s ‖ A ‖ B ‖ K), g hashed as its one byte, A and B minimal.
    static func clientProof(username: String, salt: Data, A: BigUInt, B: BigUInt, K: Data) -> Data {
        let xored = BigUInt(bytes: zip(hash(prime.bytes), hash(generator.bytes)).map { $0 ^ $1 }).bytes
        let user = BigUInt(bytes: hash(Data(username.utf8))).bytes
        return hash(xored, user, salt, A.bytes, B.bytes, K)
    }

    static func serverProof(A: BigUInt, clientProof: Data, K: Data) -> Data {
        hash(A.bytes, clientProof, K)
    }
}
